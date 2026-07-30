import Foundation

public struct HTTPRequestEnvelope: Sendable, Hashable {
    public let path: String
    public var headers: [String: String]
    public let body: Data

    public init(path: String, headers: [String: String], body: Data) {
        self.path = path
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponseEnvelope: Sendable, Hashable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// The transport seam.
///
/// Under the stateless core this is genuinely just request/response — no stream to hold
/// open, no session to resume, no ordering guarantee between calls. Modelling it as one
/// function is not a simplification for the demo; it is what the protocol now is, and it
/// is why "any request can land on any instance behind a plain round-robin load balancer"
/// is testable rather than aspirational.
public protocol MCPTransport: Sendable {
    func send(_ request: HTTPRequestEnvelope) async throws -> HTTPResponseEnvelope
}

/// Attaches credentials, and replays exactly once on `401`.
///
/// Replay-once is the whole design. A retry loop keyed on "did we get a 401" against a
/// server that always answers 401 is an unbounded loop; a single flag makes the worst case
/// two requests and turns a persistent rejection into a distinct, reportable error rather
/// than a hang.
///
/// The idempotency key is generated once per logical request and reused across the replay,
/// because the first attempt may well have been executed before the token check failed.
public struct AuthenticatingTransport: MCPTransport {
    private let base: any MCPTransport
    private let refresher: SingleFlightTokenRefresher
    private let issuer: IssuerIdentifier

    public init(base: any MCPTransport, refresher: SingleFlightTokenRefresher, issuer: IssuerIdentifier) {
        self.base = base
        self.refresher = refresher
        self.issuer = issuer
    }

    public func send(_ request: HTTPRequestEnvelope) async throws -> HTTPResponseEnvelope {
        var credential = try await refresher.credential()
        try MCPAuthorization.assertBinding(of: credential, to: issuer)

        var attempt = request
        if attempt.headers[MCPRoutingHeaders.idempotencyKey] == nil {
            attempt.headers[MCPRoutingHeaders.idempotencyKey] = UUID().uuidString
        }
        attempt.headers["Authorization"] = "Bearer \(credential.accessToken)"

        let response = try await base.send(attempt)
        guard response.status == 401 else { return response }

        credential = try await refresher.refresh(replacingGeneration: credential.generation)
        try MCPAuthorization.assertBinding(of: credential, to: issuer)

        var replay = attempt  // same idempotency key, deliberately
        replay.headers["Authorization"] = "Bearer \(credential.accessToken)"
        let retried = try await base.send(replay)
        guard retried.status != 401 else {
            throw MCPClientError.unauthorizedAfterRefresh
        }
        return retried
    }
}
