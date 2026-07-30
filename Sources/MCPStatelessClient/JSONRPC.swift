import Foundation

/// A JSON-RPC 2.0 request id.
public enum RequestID: Sendable, Hashable, Codable, CustomStringConvertible {
    case number(Int)
    case string(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .number(value)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    public var description: String {
        switch self {
        case .number(let value): return String(value)
        case .string(let value): return value
        }
    }
}

/// A JSON-RPC 2.0 request.
///
/// Under the 2026-07-28 stateless core there is no handshake and no session id, so every
/// request must be self-describing: the protocol version, client identity and client
/// capabilities travel in `_meta` on each individual call. `MCPMeta` is therefore not
/// optional decoration — it is the thing that replaced the session.
public struct JSONRPCRequest: Sendable, Encodable {
    public let jsonrpc = "2.0"
    public let id: RequestID
    public let method: String
    public let params: JSONValue

    public init(id: RequestID, method: String, params: JSONValue) {
        self.id = id
        self.method = method
        self.params = params
    }

    enum CodingKeys: String, CodingKey { case jsonrpc, id, method, params }

    /// The value of `params.name`, when the method carries one. This is what the
    /// `Mcp-Name` routing header must agree with.
    public var routedName: String? { params["name"]?.stringValue }
}

/// A JSON-RPC 2.0 error object.
public struct JSONRPCErrorObject: Sendable, Codable, Equatable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

/// A decoded JSON-RPC 2.0 response.
///
/// JSON-RPC 2.0 requires exactly one of `result` / `error`. Real servers get this wrong,
/// and the usual client bug is `if let error { ... } else { use result! }`, which turns a
/// malformed "neither" response into a force-unwrap crash. Decoding rejects both the
/// "neither" and "both" shapes up front so no downstream code has to defend against them.
public struct JSONRPCResponse: Sendable {
    public let id: RequestID
    public let payload: Payload

    public enum Payload: Sendable {
        case result(JSONValue)
        case failure(JSONRPCErrorObject)
    }

    public var result: JSONValue? {
        if case .result(let value) = payload { return value }
        return nil
    }

    private struct Raw: Decodable {
        let jsonrpc: String
        let id: RequestID
        let result: JSONValue?
        let error: JSONRPCErrorObject?
    }

    public init(decoding data: Data) throws {
        let raw: Raw
        do {
            raw = try JSONDecoder().decode(Raw.self, from: data)
        } catch {
            throw MCPClientError.malformedResponseBody(String(describing: error))
        }
        guard raw.jsonrpc == "2.0" else {
            throw MCPClientError.unexpectedJSONRPCVersion(raw.jsonrpc)
        }
        switch (raw.result, raw.error) {
        case (nil, nil):
            throw MCPClientError.responseIsNeitherResultNorError
        case (.some, .some):
            throw MCPClientError.responseIsBothResultAndError
        case (.some(let value), nil):
            self.id = raw.id
            self.payload = .result(value)
        case (nil, .some(let failure)):
            self.id = raw.id
            self.payload = .failure(failure)
        }
    }
}

/// The per-request `_meta` block that replaced the retired `initialize` handshake.
public struct MCPMeta: Sendable, Equatable {
    public static let clientInfoKey = "io.modelcontextprotocol/clientInfo"
    public static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"

    public let clientName: String
    public let clientVersion: String
    /// Negotiated extension identifiers, advertised on every request because the server
    /// keeps no memory of us between calls.
    public let activeExtensions: [String]

    public init(clientName: String, clientVersion: String, activeExtensions: [String]) {
        self.clientName = clientName
        self.clientVersion = clientVersion
        // Sorted so that two structurally identical requests serialise to identical bytes.
        // That is what makes an idempotency key over the body meaningful, and it keeps
        // upstream prompt caches stable — the spec asks for deterministic ordering for
        // exactly this reason.
        self.activeExtensions = activeExtensions.sorted()
    }

    public var jsonValue: JSONValue {
        .object([
            Self.clientInfoKey: .object([
                "name": .string(clientName),
                "version": .string(clientVersion),
            ]),
            Self.capabilitiesKey: .object([
                "extensions": .array(activeExtensions.map { .string($0) })
            ]),
        ])
    }
}
