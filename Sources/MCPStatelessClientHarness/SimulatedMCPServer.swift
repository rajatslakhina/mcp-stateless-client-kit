import Foundation
import MCPStatelessClient

/// A deterministic, in-process MCP server speaking the 2026-07-28 stateless core.
///
/// It exists so that the client's hardest properties are *tested* rather than asserted in
/// a README: reordered task polls, a 401 storm, a server that re-asks for answers it
/// already has, a hostile poll-interval hint, and a load balancer that never sends two
/// consecutive requests to the same instance.
///
/// It also enforces the stateless contract from the other side. Every request must be
/// independently serviceable — carrying its own protocol version, routing headers and
/// `_meta` identity — and any request that is not is rejected with a protocol error. That
/// turns "this client is genuinely stateless" from a claim into a test that fails when it
/// stops being true. The demo app uses the same server, so the app runs with no network.
public actor SimulatedMCPServer: MCPTransport {
    public struct Scenario: Sendable {
        public var protocolVersion: MCPProtocolVersion
        public var advertisedExtensions: [ExtensionIdentifier: [ExtensionVersion]]
        public var toolCatalogTTLMilliseconds: Int
        public var toolCatalogScope: CacheScope
        /// The first N requests answer `401`, to exercise single-flight refresh.
        public var unauthorizedRequestBudget: Int
        /// Every Nth `tasks/get` replays an already-seen snapshot out of order. `0` disables.
        public var replayStalePollEvery: Int
        /// A deliberately hostile poll-interval hint, in milliseconds. `nil` sends none.
        public var pollIntervalHintMilliseconds: Int?
        /// How many polls a long-running task needs before it completes.
        public var taskStepsToCompletion: Int
        /// If true, the `deploy` tool keeps re-asking for inputs it already has.
        public var mrtrRepeatsAnsweredQuestions: Bool

        public init(
            protocolVersion: MCPProtocolVersion = .v2026_07_28,
            advertisedExtensions: [ExtensionIdentifier: [ExtensionVersion]] = [
                .tasks: [ExtensionVersion(major: 1, minor: 0)],
                .apps: [ExtensionVersion(major: 1, minor: 0)],
            ],
            toolCatalogTTLMilliseconds: Int = 60_000,
            toolCatalogScope: CacheScope = .principal,
            unauthorizedRequestBudget: Int = 0,
            replayStalePollEvery: Int = 0,
            pollIntervalHintMilliseconds: Int? = nil,
            taskStepsToCompletion: Int = 3,
            mrtrRepeatsAnsweredQuestions: Bool = false
        ) {
            self.protocolVersion = protocolVersion
            self.advertisedExtensions = advertisedExtensions
            self.toolCatalogTTLMilliseconds = toolCatalogTTLMilliseconds
            self.toolCatalogScope = toolCatalogScope
            self.unauthorizedRequestBudget = unauthorizedRequestBudget
            self.replayStalePollEvery = replayStalePollEvery
            self.pollIntervalHintMilliseconds = pollIntervalHintMilliseconds
            self.taskStepsToCompletion = taskStepsToCompletion
            self.mrtrRepeatsAnsweredQuestions = mrtrRepeatsAnsweredQuestions
        }
    }

    private struct IncomingRequest: Decodable {
        let jsonrpc: String
        let id: RequestID
        let method: String
        let params: JSONValue
    }

    private struct TaskRecord {
        var stepsRemaining: Int
        var sequence: UInt64
        var state: MCPTaskState
        var lastSnapshot: JSONValue?
    }

    private var scenario: Scenario
    private var tasks: [String: TaskRecord] = [:]
    private var nextTaskNumber = 1
    private var unauthorizedRemaining: Int
    private var pollCount = 0

    public private(set) var requestLog: [String] = []
    /// Which simulated instance answered each request, in order.
    public private(set) var instanceLog: [Int] = []
    /// Per task id, the set of instances that answered a `tasks/get` for it.
    public private(set) var instancesPollingTask: [String: Set<Int>] = [:]
    private var nextInstance = 0
    public private(set) var rejectedForMissingSelfDescription = 0
    public private(set) var sawLegacySessionHeader = false

    public init(scenario: Scenario = Scenario()) {
        self.scenario = scenario
        self.unauthorizedRemaining = scenario.unauthorizedRequestBudget
    }

    public var handledRequestCount: Int { requestLog.count }

    /// Simulated instances behind a round-robin balancer.
    public static let instanceCount = 3

    public var instancesServed: Set<Int> { Set(instanceLog) }

    public func send(_ request: HTTPRequestEnvelope) async throws -> HTTPResponseEnvelope {
        // Round-robin over EVERY request, including ones that fail before reaching a
        // handler — a balancer does not know or care what the response will be.
        let instance = nextInstance
        nextInstance = (nextInstance + 1) % Self.instanceCount
        instanceLog.append(instance)

        if request.headers["Mcp-Session-Id"] != nil {
            // The header was retired in 2026-07-28. Seeing one means the client is still
            // speaking the stateful core; the test suite asserts this never fires.
            sawLegacySessionHeader = true
        }

        guard let versionHeader = request.headers[MCPRoutingHeaders.protocolVersion],
              MCPProtocolVersion(versionHeader) != nil,
              request.headers[MCPRoutingHeaders.method] != nil
        else {
            rejectedForMissingSelfDescription += 1
            return HTTPResponseEnvelope(status: 400, body: Data("missing routing headers".utf8))
        }

        let incoming: IncomingRequest
        do {
            incoming = try JSONDecoder().decode(IncomingRequest.self, from: request.body)
        } catch {
            return HTTPResponseEnvelope(status: 400, body: Data("unparseable body".utf8))
        }

        // Self-description: under a stateless core the identity that used to arrive once
        // during `initialize` must accompany every single request.
        guard incoming.params["_meta"]?[MCPMeta.clientInfoKey]?["name"]?.stringValue != nil else {
            rejectedForMissingSelfDescription += 1
            return HTTPResponseEnvelope(status: 400, body: Data("request is not self-describing".utf8))
        }

        // The gateway authorizes on headers; the server executes the body. If they
        // disagree, the safe answer is to refuse, not to pick one.
        if let headerName = request.headers[MCPRoutingHeaders.name],
           let bodyName = incoming.params["name"]?.stringValue,
           headerName != bodyName {
            return HTTPResponseEnvelope(status: 400, body: Data("Mcp-Name disagrees with body".utf8))
        }

        if unauthorizedRemaining > 0 {
            unauthorizedRemaining -= 1
            return HTTPResponseEnvelope(status: 401, body: Data("token expired".utf8))
        }

        requestLog.append(incoming.method)

        let result: JSONValue
        switch incoming.method {
        case "server/discover": result = discoverResult()
        case "tools/list": result = toolsListResult()
        case "tools/call": result = toolsCallResult(params: incoming.params)
        case "tasks/get":
            if let id = incoming.params["taskId"]?.stringValue {
                instancesPollingTask[id, default: []].insert(instance)
            }
            result = tasksGetResult(params: incoming.params)
        case "tasks/cancel": result = tasksCancelResult(params: incoming.params)
        default:
            return try encode(id: incoming.id, error: JSONRPCErrorObject(
                code: -32601, message: "method not found: \(incoming.method)", data: nil
            ))
        }
        return try encode(id: incoming.id, result: result)
    }

    // MARK: - Handlers

    private func discoverResult() -> JSONValue {
        var extensions: [String: JSONValue] = [:]
        for (identifier, versions) in scenario.advertisedExtensions {
            extensions[identifier.description] = .object([
                "versions": .array(versions.sorted().map { .string($0.description) })
            ])
        }
        return .object([
            "protocolVersion": .string(scenario.protocolVersion.description),
            "extensions": .object(extensions),
            "serverInfo": .object(["name": .string("simulated-mcp-server"), "version": .string("1.0.0")]),
        ])
    }

    private func toolsListResult() -> JSONValue {
        .object([
            "ttlMs": .int(scenario.toolCatalogTTLMilliseconds),
            "cacheScope": .string(scenario.toolCatalogScope.rawValue),
            "tools": .array([
                .object([
                    "name": .string("echo"),
                    "title": .string("Echo"),
                    "description": .string("Returns its argument unchanged. Completes in one round trip."),
                ]),
                .object([
                    "name": .string("deploy"),
                    "title": .string("Deploy"),
                    "description": .string("Needs confirmation before it runs — demonstrates MRTR."),
                ]),
                .object([
                    "name": .string("index-corpus"),
                    "title": .string("Index Corpus"),
                    "description": .string("Long-running. Returns a task handle to poll."),
                ]),
            ]),
        ])
    }

    private func toolsCallResult(params: JSONValue) -> JSONValue {
        let name = params["name"]?.stringValue ?? ""
        let answered = params["inputResponses"]?.objectValue ?? [:]

        switch name {
        case "deploy":
            if scenario.mrtrRepeatsAnsweredQuestions {
                // A non-progressing server: it asks for `environment` forever, even after
                // being told. The client must detect this rather than loop.
                return inputRequired(key: "environment", prompt: "Which environment?")
            }
            if answered["environment"] == nil {
                return inputRequired(key: "environment", prompt: "Which environment?")
            }
            if answered["confirmation"] == nil {
                return inputRequired(key: "confirmation", prompt: "Type the environment name to confirm.")
            }
            return startTask(label: "deploy")

        case "index-corpus":
            return startTask(label: "index")

        default:
            return .object([
                "resultType": .string("result"),
                "content": .array([.object([
                    "type": .string("text"),
                    "text": .string("echo: \(params["arguments"]?["text"]?.stringValue ?? "")"),
                ])]),
            ])
        }
    }

    private func inputRequired(key: String, prompt: String) -> JSONValue {
        .object([
            "resultType": .string("input_required"),
            "inputRequests": .array([.object([
                "key": .string(key),
                "prompt": .string(prompt),
            ])]),
        ])
    }

    private func startTask(label: String) -> JSONValue {
        let id = "task-\(label)-\(nextTaskNumber)"
        nextTaskNumber += 1
        tasks[id] = TaskRecord(
            stepsRemaining: max(1, scenario.taskStepsToCompletion),
            sequence: 0,
            state: .working,
            lastSnapshot: nil
        )
        var task: [String: JSONValue] = ["id": .string(id)]
        if let hint = scenario.pollIntervalHintMilliseconds {
            task["pollIntervalMs"] = .int(hint)
        }
        return .object(["resultType": .string("task"), "task": .object(task)])
    }

    private func tasksGetResult(params: JSONValue) -> JSONValue {
        guard let id = params["taskId"]?.stringValue, var record = tasks[id] else {
            return .object(["state": .string("failed"), "sequence": .int(1), "failureReason": .string("unknown task")])
        }
        pollCount += 1

        // Out-of-order delivery: replay the previous snapshot as if a slower instance
        // answered late. The client must discard it on sequence, not on arrival order.
        if scenario.replayStalePollEvery > 0,
           pollCount % scenario.replayStalePollEvery == 0,
           let stale = record.lastSnapshot {
            return stale
        }

        record.stepsRemaining -= 1
        record.sequence += 1
        if record.stepsRemaining <= 0 {
            record.state = .completed
        }
        tasks[id] = record

        var snapshot: [String: JSONValue] = [
            "state": .string(record.state.rawValue),
            "sequence": .int(Int(record.sequence)),
            "progress": .double(progressFraction(for: record)),
        ]
        if let hint = scenario.pollIntervalHintMilliseconds {
            snapshot["pollIntervalMs"] = .int(hint)
        }
        if record.state == .completed {
            snapshot["result"] = .object([
                "content": .array([.object([
                    "type": .string("text"),
                    "text": .string("finished \(id)"),
                ])])
            ])
        }
        let value = JSONValue.object(snapshot)
        tasks[id]?.lastSnapshot = value
        return value
    }

    private func progressFraction(for record: TaskRecord) -> Double {
        let total = Double(max(1, scenario.taskStepsToCompletion))
        let done = total - Double(max(0, record.stepsRemaining))
        return min(max(done / total, 0), 1)
    }

    private func tasksCancelResult(params: JSONValue) -> JSONValue {
        guard let id = params["taskId"]?.stringValue, var record = tasks[id] else {
            return .object(["cancelled": .bool(false)])
        }
        record.state = .cancelled
        record.sequence += 1
        tasks[id] = record
        return .object(["cancelled": .bool(true), "sequence": .int(Int(record.sequence))])
    }

    // MARK: - Encoding

    private struct OutgoingResponse: Encodable {
        let jsonrpc = "2.0"
        let id: RequestID
        let result: JSONValue?
        let error: JSONRPCErrorObject?
    }

    private func encode(id: RequestID, result: JSONValue) throws -> HTTPResponseEnvelope {
        let data = try JSONEncoder().encode(OutgoingResponse(id: id, result: result, error: nil))
        return HTTPResponseEnvelope(status: 200, body: data)
    }

    private func encode(id: RequestID, error: JSONRPCErrorObject) throws -> HTTPResponseEnvelope {
        let data = try JSONEncoder().encode(OutgoingResponse(id: id, result: nil, error: error))
        return HTTPResponseEnvelope(status: 200, body: data)
    }
}

/// A responder that answers from a fixed script — used by tests and by the demo's
/// "auto-confirm" mode.
public struct ScriptedInputResponder: MRTRInputResponder {
    private let answers: [String: JSONValue]
    private let withholding: Set<String>

    public init(answers: [String: JSONValue], withholding: Set<String> = []) {
        self.answers = answers
        self.withholding = withholding
    }

    public func respond(to requests: [MRTRInputRequest]) async throws -> [String: JSONValue] {
        var reply: [String: JSONValue] = [:]
        for request in requests where !withholding.contains(request.key) {
            if let value = answers[request.key] {
                reply[request.key] = value
            }
        }
        return reply
    }
}

/// A test double that mints predictable credentials and counts how often it was asked.
public actor CountingTokenMinter: TokenMinter {
    private let issuer: IssuerIdentifier
    private var generation: UInt64 = 0
    public private(set) var invocations = 0

    public init(issuer: IssuerIdentifier) {
        self.issuer = issuer
    }

    public func mint(replacing previous: BoundCredential?) async throws -> BoundCredential {
        invocations += 1
        generation += 1
        return BoundCredential(
            issuer: issuer,
            accessToken: "token-\(generation)",
            expiresAt: nil,
            generation: generation
        )
    }
}
