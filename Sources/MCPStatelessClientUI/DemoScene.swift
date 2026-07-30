#if canImport(SwiftUI)
import SwiftUI
import Observation
import MCPStatelessClient
import MCPStatelessClientHarness

/// A transcript entry with a stable identity for `ForEach`.
///
/// `public` because `DemoModel.rows` is public and Swift will not let a public property
/// expose an internal type — `private(set)` lowers only the setter, never the getter.
public struct DemoEventRow: Identifiable, Hashable {
    public let id = UUID()
    public let entry: DemoTranscriptEntry

    var symbol: String {
        switch entry.kind {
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
        switch entry.kind {
        case .info: return Color.secondary
        case .wire: return Color.blue
        case .negotiation: return Color.purple
        case .mrtr: return Color.orange
        case .task: return Color.teal
        case .success: return Color.green
        case .failure: return Color.red
        }
    }
}

/// The view's model.
///
/// Deliberately thin. Every decision worth testing — which calls happen, in what order,
/// what the user is told when a poll is discarded — lives in `DemoFlow`, in the
/// platform-agnostic `MCPStatelessClientHarness` module, where it is covered by tests that
/// run anywhere. What is left here is state plumbing and layout.
@MainActor
@Observable
public final class DemoModel {
    public private(set) var rows: [DemoEventRow] = []
    public private(set) var tools: [MCPToolDescriptor] = []
    public private(set) var taskProgress: Double?
    public private(set) var isBusy = false
    /// The tasks extension is only negotiated by `server/discover`, so calling a tool that
    /// returns a task before discovery legitimately fails. Rather than let a first tap
    /// produce a red error line, section 3 stays disabled until discovery has run — the
    /// dependency is real, so the UI states it instead of hiding it.
    public private(set) var hasNegotiated = false

    private let client: MCPStatelessClient
    /// Ordered by construction: `DemoFlow` emits from whatever context it happens to be on,
    /// and appending here is synchronous and lock-guarded, so the UI drains in emission
    /// order instead of racing unstructured tasks against each other.
    private let transcript = TranscriptBuffer()
    private var runningTask: Task<Void, Never>?

    public init() {
        self.client = MCPStatelessClient(
            transport: SimulatedMCPServer(scenario: .demo),
            configuration: MCPClientConfiguration(
                clientName: "MCPStatelessDemo",
                clientVersion: "1.0.0",
                negotiationPolicy: .lenient
            )
        )
        transcript.append(DemoTranscriptEntry(
            kind: .info,
            text: "Ready. Protocol \(MCPProtocolVersion.v2026_07_28) — no handshake, no session id."
        ))
        drain()
    }

    /// A fresh flow per run. `DemoFlow` is a cheap value type; the emit closure writes
    /// straight into the ordered buffer and schedules a drain on the main actor.
    private func makeFlow() -> DemoFlow {
        DemoFlow(client: client) { [weak self, transcript] entry in
            transcript.append(entry)
            Task { @MainActor in self?.drain() }
        }
    }

    private func drain() {
        for entry in transcript.drain() {
            rows.append(DemoEventRow(entry: entry))
            if let progress = entry.progress { taskProgress = progress }
        }
        // The transcript is otherwise unbounded. `dropFirst` is safe for any count.
        if rows.count > 200 { rows = Array(rows.dropFirst(rows.count - 200)) }
    }

    public func clear() { rows.removeAll() }

    public func runDiscovery() {
        guard !isBusy else { return }
        isBusy = true
        taskProgress = nil
        let flow = makeFlow()
        runningTask = Task { [weak self] in
            let report = await flow.discover()
            self?.drain()
            self?.hasNegotiated = report.isAgreed(.tasks)
            self?.isBusy = false
        }
    }

    public func loadTools() {
        guard !isBusy else { return }
        isBusy = true
        taskProgress = nil
        let flow = makeFlow()
        // `Task` created in a `@MainActor` context inherits that isolation, so these
        // assignments are already on the main actor.
        runningTask = Task { [weak self] in
            let tools = await flow.listTools()
            self?.tools = tools
            self?.drain()
            self?.isBusy = false
        }
    }

    public func callEcho() { run { flow in await flow.echo() } }

    public func callDeploy() {
        run { flow in
            await flow.deploy(answers: [
                "environment": .string("staging"),
                "confirmation": .string("staging"),
            ])
        }
    }

    public func callLongRunning() { run { flow in await flow.longRunningTask() } }

    public func cancelRunning() {
        runningTask?.cancel()
        transcript.append(DemoTranscriptEntry(
            kind: .info,
            text: "cancellation requested — tasks/cancel is emitted from a detached task"
        ))
        drain()
    }

    private func run(_ body: @escaping @Sendable (DemoFlow) async -> Void) {
        guard !isBusy else { return }
        isBusy = true
        taskProgress = nil
        let flow = makeFlow()
        runningTask = Task { [weak self] in
            await body(flow)
            self?.drain()
            self?.isBusy = false
        }
    }
}

@MainActor
public struct MCPStatelessDemoView: View {
    @State private var model = DemoModel()

    public init() {}

    public var body: some View {
        NavigationStack {
            List {
                Section("1 · Discovery & extension negotiation") {
                    Button("Run server/discover") { model.runDiscovery() }
                        .disabled(model.isBusy)
                    Text("The handshake is gone. Discovery is optional — skipping it costs extension features, not the ability to call tools.")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }

                Section("2 · Cacheable tool catalog (ttlMs · cacheScope)") {
                    Button("Load tools/list") { model.loadTools() }
                        .disabled(model.isBusy)
                    ForEach(model.tools, id: \.name) { tool in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tool.title).font(.callout.weight(.medium))
                            Text(tool.description).font(.caption).foregroundStyle(Color.secondary)
                        }
                    }
                }

                Section("3 · Call tools") {
                    if !model.hasNegotiated {
                        Text("Run discovery first — the tasks extension is negotiated there, so a long-running call would legitimately fail until it has.")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    Button("echo — one round trip") { model.callEcho() }
                        .disabled(model.isBusy)
                    Button("deploy — Multi Round-Trip Request") { model.callDeploy() }
                        .disabled(model.isBusy || !model.hasNegotiated)
                    Button("index-corpus — long-running task") { model.callLongRunning() }
                        .disabled(model.isBusy || !model.hasNegotiated)
                    if let progress = model.taskProgress {
                        ProgressView(value: progress)
                    }
                    if model.isBusy {
                        Button("Cancel", role: .destructive) { model.cancelRunning() }
                    }
                }

                Section("Transcript") {
                    if model.rows.isEmpty {
                        Text("Nothing yet.").font(.caption).foregroundStyle(Color.secondary)
                    }
                    ForEach(model.rows) { row in
                        Label {
                            Text(row.entry.text)
                                .font(.caption)
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: row.symbol).foregroundStyle(row.tint)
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
