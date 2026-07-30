#if canImport(SwiftUI)
import SwiftUI
import MCPStatelessClient

/// One line in the demo's transcript.
public struct DemoEvent: Identifiable, Sendable, Hashable {
    public enum Kind: String, Sendable {
        case info, wire, negotiation, mrtr, task, success, failure
    }

    public let id = UUID()
    public let kind: Kind
    public let text: String

    var symbol: String {
        switch kind {
        case .info: return "info.circle"
        case .wire: return "arrow.left.arrow.right"
        case .negotiation: return "puzzlepiece.extension"
        case .mrtr: return "questionmark.bubble"
        case .task: return "clock.arrow.circlepath"
        case .success: return "checkmark.circle"
        case .failure: return "exclamationmark.triangle"
        }
    }

    var tint: Color {
        switch kind {
        case .info: return .secondary
        case .wire: return .blue
        case .negotiation: return .purple
        case .mrtr: return .orange
        case .task: return .teal
        case .success: return .green
        case .failure: return .red
        }
    }
}

/// A responder that answers the server's MRTR questions from a fixed script and reports
/// each round back to the UI, so the round trips are visible rather than implied.
struct RecordingResponder: MRTRInputResponder {
    let answers: [String: JSONValue]
    let report: @Sendable ([MRTRInputRequest]) -> Void

    func respond(to requests: [MRTRInputRequest]) async throws -> [String: JSONValue] {
        report(requests)
        var reply: [String: JSONValue] = [:]
        for request in requests {
            if let value = answers[request.key] { reply[request.key] = value }
        }
        return reply
    }
}

@MainActor
@Observable
public final class DemoModel {
    public private(set) var events: [DemoEvent] = []
    public private(set) var tools: [MCPToolDescriptor] = []
    public private(set) var agreedExtensions: [String] = []
    public private(set) var declinedExtensions: [String] = []
    public private(set) var taskProgress: Double?
    public private(set) var isBusy = false
    public private(set) var toolsServedFromCache = false

    private var client: MCPStatelessClient
    private let server: SimulatedMCPServer
    private var runningTask: Task<Void, Never>?

    public init() {
        let server = SimulatedMCPServer(
            scenario: .init(
                toolCatalogTTLMilliseconds: 60_000,
                toolCatalogScope: .principal,
                // Every third poll replays a stale snapshot, so the demo visibly discards
                // out-of-order task updates instead of flickering backwards.
                replayStalePollEvery: 3,
                // A deliberately hostile hint: a server asking to be polled every 1 ms.
                // The client clamps it rather than spinning.
                pollIntervalHintMilliseconds: 1,
                taskStepsToCompletion: 5
            )
        )
        self.server = server
        self.client = MCPStatelessClient(
            transport: server,
            configuration: MCPClientConfiguration(
                clientName: "MCPStatelessDemo",
                clientVersion: "1.0.0",
                negotiationPolicy: .lenient
            )
        )
        append(.info, "Ready. Protocol \(MCPProtocolVersion.v2026_07_28) — no handshake, no session id.")
    }

    private func append(_ kind: DemoEvent.Kind, _ text: String) {
        events.append(DemoEvent(kind: kind, text: text))
        // The transcript is unbounded otherwise; trimming keeps the list cheap on a long
        // demo run. `dropFirst` is bounds-safe for any count, including zero.
        if events.count > 200 { events = Array(events.dropFirst(events.count - 200)) }
    }

    public func clear() { events.removeAll() }

    public func runDiscovery() {
        run("server/discover") {
            let report = try await self.client.discover()
            self.agreedExtensions = report.agreedIdentifiers.map { "\($0) v\(report.version(of: $0)?.description ?? "?")" }
            self.declinedExtensions = report.declined.map { "\($0.identifier) — \($0.reason)" }
            self.append(.negotiation, "Negotiated \(self.agreedExtensions.count) extension(s).")
            for line in self.agreedExtensions { self.append(.negotiation, "agreed: \(line)") }
            for line in self.declinedExtensions { self.append(.negotiation, "declined: \(line)") }
        }
    }

    public func loadTools() {
        run("tools/list") {
            let listing = try await self.client.listTools()
            self.tools = listing.tools
            self.toolsServedFromCache = listing.servedFromCache
            self.append(
                listing.servedFromCache ? .success : .wire,
                "tools/list → \(listing.tools.count) tools "
                    + (listing.servedFromCache ? "(served from TTL cache, no request sent)" : "(fetched, now cached)")
            )
        }
    }

    public func callEcho() {
        run("echo") {
            let resolution = try await self.client.callTool(
                name: "echo",
                arguments: ["text": .string("hello from a stateless client")],
                responder: ScriptedInputResponder(answers: [:])
            )
            if case .result(let value) = resolution.outcome {
                let text = value["content"]?[0]?["text"]?.stringValue ?? "<no text>"
                self.append(.success, "echo → \(text)")
            }
        }
    }

    public func callDeploy() {
        run("deploy") {
            let responder = RecordingResponder(
                answers: ["environment": .string("staging"), "confirmation": .string("staging")]
            ) { requests in
                Task { @MainActor in
                    for request in requests {
                        self.append(.mrtr, "server asked for '\(request.key)' — \(request.prompt)")
                    }
                }
            }
            let resolution = try await self.client.callTool(
                name: "deploy", arguments: [:], responder: responder
            )
            self.append(.mrtr, "MRTR resolved in \(resolution.roundsUsed) round(s); "
                + "answers carried forward: \(resolution.collectedInputs.keys.sorted().joined(separator: ", "))")
            if case .task(let handle) = resolution.outcome {
                try await self.drive(handle)
            }
        }
    }

    public func callLongRunning() {
        run("index-corpus") {
            let resolution = try await self.client.callTool(
                name: "index-corpus",
                arguments: [:],
                responder: ScriptedInputResponder(answers: [:])
            )
            guard case .task(let handle) = resolution.outcome else {
                self.append(.failure, "expected a task handle")
                return
            }
            try await self.drive(handle)
        }
    }

    private func drive(_ handle: MCPTaskHandle) async throws {
        append(.task, "task \(handle.id) accepted — polling with clamped, jittered backoff")
        taskProgress = 0
        let driver = await client.makeTaskDriver(
            backoff: PollBackoffPolicy(base: .milliseconds(250), maximum: .seconds(2)),
            budget: PollBudget(maxAttempts: 30, deadline: .seconds(30)),
            generator: SeededRandomNumberGenerator(seed: 42)
        )
        let outcome = try await driver.drive(handle)
        for transition in outcome.transitions {
            switch transition {
            case .advanced(let from, let to):
                append(.task, "\(from.rawValue) → \(to.rawValue)")
            case .reachedTerminal(let state):
                append(.success, "terminal: \(state.rawValue)")
            case .ignoredStale(let highWater, let received):
                append(.info, "discarded out-of-order poll (seq \(received) ≤ high-water \(highWater))")
            case .rejectedIllegal(let from, let to):
                append(.failure, "refused illegal transition \(from.rawValue) → \(to.rawValue)")
            case .ignoredAfterTerminal(let state):
                append(.info, "ignored update after terminal \(state.rawValue)")
            }
            taskProgress = outcome.status.progress
        }
        taskProgress = outcome.status.progress ?? 1
        append(.success, "task finished in \(outcome.attempts) poll(s)")
    }

    public func cancelRunning() {
        runningTask?.cancel()
        append(.info, "cancellation requested — client will emit tasks/cancel from a detached task")
    }

    private func run(_ label: String, _ body: @escaping @Sendable () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        append(.wire, "→ \(label)")
        runningTask = Task { @MainActor in
            do {
                try await body()
            } catch let error as MCPClientError {
                append(.failure, "\(error)")
            } catch {
                append(.failure, String(describing: error))
            }
            isBusy = false
        }
    }

    public var requestsSentDescription: String {
        get async { "\(await client.requestsSent) request(s) sent" }
    }
}

public struct MCPStatelessDemoView: View {
    @State private var model = DemoModel()

    public init() {}

    public var body: some View {
        NavigationStack {
            List {
                Section("1 · Discovery & extension negotiation") {
                    Button("Run server/discover") { model.runDiscovery() }
                        .disabled(model.isBusy)
                    if !model.agreedExtensions.isEmpty {
                        ForEach(model.agreedExtensions, id: \.self) { line in
                            Label(line, systemImage: "checkmark.seal")
                                .font(.caption)
                        }
                    }
                    if !model.declinedExtensions.isEmpty {
                        ForEach(model.declinedExtensions, id: \.self) { line in
                            Label(line, systemImage: "xmark.seal")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("2 · Cacheable tool catalog (ttlMs / cacheScope)") {
                    Button("Load tools/list") { model.loadTools() }
                        .disabled(model.isBusy)
                    ForEach(model.tools, id: \.name) { tool in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tool.title).font(.callout.weight(.medium))
                            Text(tool.description).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !model.tools.isEmpty {
                        Text(model.toolsServedFromCache ? "served from cache" : "fetched from server")
                            .font(.caption2)
                            .foregroundStyle(model.toolsServedFromCache ? .green : .blue)
                    }
                }

                Section("3 · Call tools") {
                    Button("echo — single round trip") { model.callEcho() }
                        .disabled(model.isBusy)
                    Button("deploy — Multi Round-Trip Request") { model.callDeploy() }
                        .disabled(model.isBusy)
                    Button("index-corpus — long-running task") { model.callLongRunning() }
                        .disabled(model.isBusy)
                    if let progress = model.taskProgress {
                        ProgressView(value: progress)
                    }
                    if model.isBusy {
                        Button("Cancel", role: .destructive) { model.cancelRunning() }
                    }
                }

                Section("Transcript") {
                    if model.events.isEmpty {
                        Text("Nothing yet.").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(model.events) { event in
                        Label {
                            Text(event.text)
                                .font(.caption)
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: event.symbol).foregroundStyle(event.tint)
                        }
                    }
                }
            }
            .navigationTitle("MCP 2026-07-28")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear") { model.clear() }
                }
            }
        }
    }
}

#Preview {
    MCPStatelessDemoView()
}
#endif
