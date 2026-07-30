import Foundation
import MCPStatelessClient

/// An ordered, thread-safe sink for transcript entries.
///
/// This exists because of a real bug, worth recording. The first version emitted with
/// `Task { await collector.append(entry) }`, and unstructured tasks carry no ordering
/// guarantee — so the transcript came out *shuffled*, and a README quoting it printed a
/// discarded poll one line before it actually happened. The emitted order was correct; the
/// observation of it was not.
///
/// The fix is that appending is synchronous and lock-guarded, so entries land in emission
/// order by construction, and the UI *drains* rather than races. `NSLock` and not an actor
/// precisely because an actor would reintroduce the suspension point that caused this.
public final class TranscriptBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [DemoTranscriptEntry] = []
    private var recorded: [DemoTranscriptEntry] = []

    public init() {}

    /// The retained history is bounded. An unbounded transcript in a long-running demo is
    /// a slow leak, and the cap is high enough that no test or demo run reaches it.
    public static let historyLimit = 5_000

    public func append(_ entry: DemoTranscriptEntry) {
        lock.lock(); defer { lock.unlock() }
        pending.append(entry)
        recorded.append(entry)
        if recorded.count > Self.historyLimit {
            recorded.removeFirst(recorded.count - Self.historyLimit)
        }
    }

    /// Everything appended since the last drain, in order.
    public func drain() -> [DemoTranscriptEntry] {
        lock.lock(); defer { lock.unlock() }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        return batch
    }

    /// Everything ever appended, in order.
    public var entries: [DemoTranscriptEntry] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    /// An emit closure bound to this buffer.
    public var emit: DemoFlow.Emit {
        { [self] entry in self.append(entry) }
    }
}

/// One line of the demo's transcript.
public struct DemoTranscriptEntry: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        case info, wire, negotiation, mrtr, task, success, failure
    }

    public let kind: Kind
    public let text: String
    /// Task progress, when this entry reports it. Already normalised into `0...1`.
    public let progress: Double?

    public init(kind: Kind, text: String, progress: Double? = nil) {
        self.kind = kind
        self.text = text
        self.progress = progress
    }
}

/// The demo's orchestration, with no SwiftUI dependency.
///
/// This lives in the platform-agnostic `MCPStatelessClientHarness` module on purpose. A SwiftUI view cannot be compiled
/// or tested on Linux, so anything that matters and lives inside one is, in practice,
/// unverified. Pulling the *sequence* out — which calls happen, in what order, what the
/// user is told when a poll is discarded or a round trip repeats — leaves the view as
/// nothing but layout, and puts the part worth getting right under test.
///
/// The escaping `emit` closure rather than a return value is what keeps the transcript
/// live: the UI appends as events happen instead of waiting for the flow to finish. One
/// honest caveat — the per-poll lines are emitted from `MCPTaskOutcome` after the driver
/// returns, so that stretch arrives as a batch rather than tick by tick.
public struct DemoFlow: Sendable {
    public typealias Emit = @Sendable (DemoTranscriptEntry) -> Void

    private let client: MCPStatelessClient
    private let emit: Emit

    public init(client: MCPStatelessClient, emit: @escaping Emit) {
        self.client = client
        self.emit = emit
    }

    private func say(_ kind: DemoTranscriptEntry.Kind, _ text: String, progress: Double? = nil) {
        emit(DemoTranscriptEntry(kind: kind, text: text, progress: progress))
    }

    private func report(_ error: any Error) {
        if let clientError = error as? MCPClientError {
            say(.failure, "\(clientError)")
        } else {
            say(.failure, String(describing: error))
        }
    }

    // MARK: - Steps

    /// `server/discover` plus extension negotiation. Never throws: a demo that dies on the
    /// first failure teaches nothing about how failures are surfaced.
    @discardableResult
    public func discover() async -> ExtensionNegotiationReport {
        say(.wire, "→ server/discover (optional under the stateless core)")
        do {
            let report = try await client.discover()
            say(.negotiation, "negotiated \(report.agreed.count) extension(s)")
            for identifier in report.agreedIdentifiers {
                let version = report.version(of: identifier)?.description ?? "?"
                say(.negotiation, "agreed: \(identifier) v\(version)")
            }
            for entry in report.declined {
                say(.info, "declined: \(entry.identifier) — \(entry.reason)")
            }
            return report
        } catch {
            report(error)
            return .empty
        }
    }

    public func listTools() async -> [MCPToolDescriptor] {
        say(.wire, "→ tools/list")
        do {
            let listing = try await client.listTools()
            say(
                listing.servedFromCache ? .success : .wire,
                listing.servedFromCache
                    ? "served from the TTL cache — no request left the device"
                    : "fetched \(listing.tools.count) tools and cached them per ttlMs/cacheScope"
            )
            return listing.tools
        } catch {
            report(error)
            return []
        }
    }

    public func echo(text: String = "hello from a stateless client") async {
        say(.wire, "→ tools/call name=echo (Mcp-Name header derived from the body)")
        do {
            let resolution = try await client.callTool(
                name: "echo",
                arguments: ["text": .string(text)],
                responder: ScriptedInputResponder(answers: [:])
            )
            if case .result(let value) = resolution.outcome {
                say(.success, "echo → \(value["content"]?[0]?["text"]?.stringValue ?? "<no text>")")
            } else {
                say(.info, "echo returned a non-result outcome")
            }
        } catch {
            report(error)
        }
    }

    /// A Multi Round-Trip Request that ends in a long-running task.
    public func deploy(answers: [String: JSONValue]) async {
        say(.wire, "→ tools/call name=deploy")
        let responder = TranscribingResponder(answers: answers, emit: emit)
        do {
            let resolution = try await client.callTool(
                name: "deploy", arguments: [:], responder: responder
            )
            say(.mrtr, "MRTR resolved in \(resolution.roundsUsed) round(s); answers carried forward: "
                + resolution.collectedInputs.keys.sorted().joined(separator: ", "))
            if case .task(let handle) = resolution.outcome {
                await drive(handle)
            }
        } catch {
            report(error)
        }
    }

    public func longRunningTask() async {
        say(.wire, "→ tools/call name=index-corpus")
        do {
            let resolution = try await client.callTool(
                name: "index-corpus", arguments: [:],
                responder: ScriptedInputResponder(answers: [:])
            )
            guard case .task(let handle) = resolution.outcome else {
                say(.failure, "expected a task handle")
                return
            }
            await drive(handle)
        } catch {
            report(error)
        }
    }

    public func drive(_ handle: MCPTaskHandle) async {
        say(.task, "task \(handle.id) accepted — polling with a clamped, jittered backoff", progress: 0)
        let driver = await client.makeTaskDriver(
            backoff: PollBackoffPolicy(base: .milliseconds(250), maximum: .seconds(2)),
            budget: PollBudget(maxAttempts: 30, deadline: .seconds(30)),
            generator: SeededRandomNumberGenerator(seed: 42)
        )
        do {
            let outcome = try await driver.drive(handle)
            for (index, transition) in outcome.transitions.enumerated() {
                // Positionally aligned with `transitions`, but read defensively: an
                // index into a parallel array is exactly the shape that becomes a crash
                // when one of them changes.
                let observed = index < outcome.observations.count ? outcome.observations[index] : nil
                switch transition {
                case .advanced(let from, let to):
                    say(.task, "\(from.rawValue) → \(to.rawValue)", progress: observed?.progress)
                case .reachedTerminal(let state):
                    say(.success, "terminal: \(state.rawValue)", progress: 1)
                case .ignoredStale(let highWater, let received):
                    say(.info, "discarded an out-of-order poll (seq \(received) ≤ high-water \(highWater))")
                case .ignoredAfterTerminal(let state):
                    say(.info, "ignored an update arriving after terminal \(state.rawValue)")
                }
            }
            say(.success, "task finished in \(outcome.attempts) poll(s)", progress: 1)
            if outcome.cancelEmit != .notAttempted {
                say(.info, "tasks/cancel emit: \(outcome.cancelEmit)")
            }
        } catch {
            report(error)
        }
    }
}

/// Answers the server's MRTR questions from a script and narrates each round.
struct TranscribingResponder: MRTRInputResponder {
    let answers: [String: JSONValue]
    let emit: DemoFlow.Emit

    func respond(to requests: [MRTRInputRequest]) async throws -> [String: JSONValue] {
        var reply: [String: JSONValue] = [:]
        for request in requests {
            emit(DemoTranscriptEntry(kind: .mrtr, text: "server asked for '\(request.key)' — \(request.prompt)"))
            if let value = answers[request.key] { reply[request.key] = value }
        }
        return reply
    }
}

/// The scenario the demo app runs against, kept next to the flow so the app and the tests
/// exercise byte-identical server behaviour.
public extension SimulatedMCPServer.Scenario {
    /// Deliberately adversarial: every third poll replays a stale snapshot, and the server
    /// asks to be polled every millisecond. Both are things the client must survive
    /// visibly rather than quietly.
    static var demo: SimulatedMCPServer.Scenario {
        .init(
            toolCatalogTTLMilliseconds: 60_000,
            toolCatalogScope: .principal,
            replayStalePollEvery: 3,
            pollIntervalHintMilliseconds: 1,
            taskStepsToCompletion: 5
        )
    }
}
