import Foundation

public struct MCPToolDescriptor: Sendable, Hashable {
    public let name: String
    public let title: String
    public let description: String

    public init(name: String, title: String, description: String) {
        self.name = name
        self.title = title
        self.description = description
    }
}

public struct MCPClientConfiguration: Sendable {
    public let clientName: String
    public let clientVersion: String
    public let protocolVersion: MCPProtocolVersion
    public let offers: [ExtensionOffer]
    public let negotiationPolicy: ExtensionNegotiationPolicy
    public let mrtrMaxRounds: Int

    public init(
        clientName: String = "MCPStatelessClient",
        clientVersion: String = "1.0.0",
        protocolVersion: MCPProtocolVersion = .v2026_07_28,
        offers: [ExtensionOffer] = MCPClientConfiguration.defaultOffers,
        negotiationPolicy: ExtensionNegotiationPolicy = .lenient,
        mrtrMaxRounds: Int = 8
    ) {
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.protocolVersion = protocolVersion
        self.offers = offers
        self.negotiationPolicy = negotiationPolicy
        self.mrtrMaxRounds = mrtrMaxRounds
    }

    public static let defaultOffers: [ExtensionOffer] = [
        ExtensionOffer(
            identifier: .tasks,
            supportedVersions: [ExtensionVersion(major: 1, minor: 0)],
            requirement: .optional
        ),
        ExtensionOffer(
            identifier: .apps,
            supportedVersions: [ExtensionVersion(major: 1, minor: 0)],
            requirement: .optional
        ),
    ]
}

/// The client.
///
/// It is an `actor` for one reason: the negotiation report, the list cache and the request
/// counter are shared mutable state that concurrent tool calls all touch. Everything with
/// interesting *logic* — negotiation, MRTR, the task state machine — lives in value types
/// outside it, so this layer stays small enough to read in one sitting and the hard parts
/// stay testable without concurrency.
public actor MCPStatelessClient {
    private let transport: any MCPTransport
    private let configuration: MCPClientConfiguration
    private let clock: any MCPClock
    private let cache: ListResultCache
    private let principal: PrincipalFingerprint
    private var nextRequestID = 1

    public private(set) var negotiation: ExtensionNegotiationReport = .empty
    public private(set) var requestsSent = 0

    public init(
        transport: any MCPTransport,
        configuration: MCPClientConfiguration = MCPClientConfiguration(),
        clock: any MCPClock = SystemMCPClock(),
        principal: PrincipalFingerprint = .anonymous
    ) {
        self.transport = transport
        self.configuration = configuration
        self.clock = clock
        self.principal = principal
        self.cache = ListResultCache(clock: clock)
    }

    // MARK: - Discovery

    /// Calls the optional `server/discover` RPC and negotiates extensions.
    ///
    /// "Optional" is doing real work in that sentence. The handshake is gone, so discovery
    /// is a convenience, not a prerequisite — a client that skips it must still be able to
    /// call tools. That is why nothing here mutates a "connected" flag that other methods
    /// gate on: skipping discovery costs you extension features, not the ability to work.
    @discardableResult
    public func discover() async throws -> ExtensionNegotiationReport {
        let result = try await send(method: "server/discover", params: [:], routedName: nil)

        if let advertisedVersion = result["protocolVersion"]?.stringValue {
            guard let parsed = MCPProtocolVersion(advertisedVersion) else {
                throw MCPClientError.unsupportedProtocolVersion(advertisedVersion)
            }
            guard parsed.usesStatelessCore else {
                // Older revisions are not "an older dialect of the same protocol" — they
                // require an initialize handshake and a session header this client
                // deliberately does not implement. Refusing beats half-speaking it.
                throw MCPClientError.serverRequiresStatefulCore(parsed)
            }
        }

        var advertisements: [ExtensionAdvertisement] = []
        if let extensions = result["extensions"]?.objectValue {
            for (rawIdentifier, value) in extensions {
                // An unparseable identifier is skipped, not fatal: a governed extension
                // system means servers will advertise things this client has never heard
                // of, and that is the normal case, not an error.
                guard let identifier = ExtensionIdentifier(rawIdentifier) else { continue }
                let versions = (value["versions"]?.arrayValue ?? [])
                    .compactMap { $0.stringValue }
                    .compactMap(ExtensionVersion.init)
                guard !versions.isEmpty else { continue }
                advertisements.append(ExtensionAdvertisement(identifier: identifier, versions: Set(versions)))
            }
        }

        negotiation = try ExtensionNegotiator.negotiate(
            offers: configuration.offers,
            advertised: advertisements,
            policy: configuration.negotiationPolicy
        )
        return negotiation
    }

    // MARK: - Tools

    public func listTools() async throws -> (tools: [MCPToolDescriptor], servedFromCache: Bool) {
        // Both scopes are probed: a server may have declared the catalog `global` on one
        // call and `principal` on another, and a hit under either is legitimately ours.
        let principalHit = await cache.value(for: "tools/list", scope: .principal, principal: principal)
        let globalHit = principalHit == nil
            ? await cache.value(for: "tools/list", scope: .global, principal: principal)
            : nil
        if let cached = principalHit ?? globalHit {
            return (Self.decodeTools(from: cached), true)
        }
        let result = try await send(method: "tools/list", params: [:], routedName: nil)
        let hints = CacheHints(parsing: result)
        await cache.store(result, for: "tools/list", hints: hints, principal: principal)
        return (Self.decodeTools(from: result), false)
    }

    private static func decodeTools(from result: JSONValue) -> [MCPToolDescriptor] {
        // Deterministic order: the spec asks for it so that upstream prompt caches stay
        // stable, and re-sorting here means a server that forgets cannot destabilise us.
        (result["tools"]?.arrayValue ?? []).compactMap { entry in
            guard let name = entry["name"]?.stringValue else { return nil }
            return MCPToolDescriptor(
                name: name,
                title: entry["title"]?.stringValue ?? name,
                description: entry["description"]?.stringValue ?? ""
            )
        }
        .sorted { $0.name < $1.name }
    }

    /// Calls a tool, resolving any MRTR rounds, and returns the immediate outcome.
    public func callTool(
        name: String,
        arguments: [String: JSONValue],
        responder: any MRTRInputResponder
    ) async throws -> MRTRResolver.Resolution {
        let resolver = MRTRResolver(maxRounds: configuration.mrtrMaxRounds)
        return try await resolver.resolve(responder: responder) { collected in
            var params: [String: JSONValue] = [
                "name": .string(name),
                "arguments": .object(arguments),
            ]
            if !collected.isEmpty {
                params["inputResponses"] = .object(collected)
            }
            let result = try await self.send(method: "tools/call", params: params, routedName: name)
            return try Self.interpretToolCall(result)
        }
    }

    static func interpretToolCall(_ result: JSONValue) throws -> ToolCallOutcome {
        switch result["resultType"]?.stringValue {
        case "input_required":
            let requests = (result["inputRequests"]?.arrayValue ?? []).compactMap { entry -> MRTRInputRequest? in
                guard let key = entry["key"]?.stringValue else { return nil }
                return MRTRInputRequest(
                    key: key,
                    prompt: entry["prompt"]?.stringValue ?? key,
                    schema: entry["schema"]
                )
            }
            return .inputRequired(requests)
        case "task":
            guard let id = result["task"]?["id"]?.stringValue else {
                throw MCPClientError.malformedResponseBody("task result without an id")
            }
            return .task(MCPTaskHandle(
                id: id,
                suggestedPollIntervalMilliseconds: result["task"]?["pollIntervalMs"]?.intValue
            ))
        default:
            return .result(result)
        }
    }

    // MARK: - Tasks

    /// Fetches one task status. Gated on the tasks extension having been negotiated —
    /// calling it otherwise is a typed error rather than a confusing 404 from the server.
    public func taskStatus(_ handle: MCPTaskHandle) async throws -> MCPTaskStatus {
        try requireTasksExtension()
        // No routed name. `Mcp-Name` carries a *tool* name, and a gateway authorizing on
        // it (this library's own argument, above) must not be handed an opaque task id
        // where it expects one. Task methods route on `Mcp-Method` alone.
        let result = try await send(
            method: "tasks/get",
            params: ["taskId": .string(handle.id)],
            routedName: nil
        )
        return Self.decodeStatus(result)
    }

    public func cancelTask(_ handle: MCPTaskHandle) async throws {
        try requireTasksExtension()
        _ = try await send(method: "tasks/cancel", params: ["taskId": .string(handle.id)], routedName: nil)
    }

    private func requireTasksExtension() throws {
        guard negotiation.isAgreed(.tasks) else {
            throw MCPClientError.extensionNotNegotiated(ExtensionIdentifier.tasks.description)
        }
    }

    static func decodeStatus(_ result: JSONValue) -> MCPTaskStatus {
        let state = result["state"]?.stringValue.flatMap(MCPTaskState.init(rawValue:)) ?? .working
        // A negative sequence is nonsense; `intValue` already rejects NaN and overflow, and
        // `UInt64(exactly:)` rejects the negative case without trapping.
        let sequence = result["sequence"]?.intValue.flatMap { UInt64(exactly: $0) } ?? 0
        return MCPTaskStatus(
            state: state,
            sequence: sequence,
            progress: result["progress"].flatMap { value in
                if case .double(let d) = value { return d }
                if case .int(let i) = value { return Double(i) }
                return nil
            },
            pollIntervalMilliseconds: result["pollIntervalMs"]?.intValue,
            result: result["result"],
            failureReason: result["failureReason"]?.stringValue
        )
    }

    /// Builds a driver bound to this client. The driver holds only closures, so it never
    /// needs to know what a transport is.
    public func makeTaskDriver(
        clock overrideClock: (any MCPClock)? = nil,
        backoff: PollBackoffPolicy = PollBackoffPolicy(),
        budget: PollBudget = PollBudget(),
        generator: any RandomNumberGenerator & Sendable = SystemRandomNumberGenerator()
    ) -> MCPTaskDriver {
        MCPTaskDriver(
            clock: overrideClock ?? clock,
            backoff: backoff,
            budget: budget,
            generator: generator,
            poll: { [weak self] handle in
                guard let self else { throw MCPClientError.taskCancelled }
                return try await self.taskStatus(handle)
            },
            cancel: { [weak self] handle in
                guard let self else { return }
                try await self.cancelTask(handle)
            }
        )
    }

    /// Issues an arbitrary method. `internal` and named for what it is: the only reason it
    /// exists is so the JSON-RPC error path can be tested without a public escape hatch
    /// that consumers would inevitably reach for.
    func callRawForTesting(method: String) async throws -> JSONValue {
        try await send(method: method, params: [:], routedName: nil)
    }

    // MARK: - Wire

    private func send(method: String, params: [String: JSONValue], routedName: String?) async throws -> JSONValue {
        var body = params
        body["_meta"] = MCPMeta(
            clientName: configuration.clientName,
            clientVersion: configuration.clientVersion,
            activeExtensions: negotiation.agreedIdentifiers.map(\.description)
        ).jsonValue
        if let routedName { body["name"] = .string(routedName) }

        let id = RequestID.number(nextRequestID)
        nextRequestID += 1
        let request = JSONRPCRequest(id: id, method: method, params: .object(body))

        let headers = MCPRoutingHeaders.headers(for: request, protocolVersion: configuration.protocolVersion)
        try MCPRoutingHeaders.validate(headers: headers, against: request)

        let encoded = try JSONEncoder().encode(request)
        requestsSent += 1
        let response = try await transport.send(
            HTTPRequestEnvelope(path: "/mcp", headers: headers, body: encoded)
        )
        guard (200..<300).contains(response.status) else {
            throw MCPClientError.httpStatus(response.status)
        }

        let decoded = try JSONRPCResponse(decoding: response.body)
        guard decoded.id == id else {
            throw MCPClientError.responseIDMismatch(sent: id.description, received: decoded.id.description)
        }
        switch decoded.payload {
        case .result(let value):
            return value
        case .failure(let failure):
            throw MCPClientError.serverError(code: failure.code, message: failure.message)
        }
    }
}
