import Foundation

/// One piece of information a server needs before it can finish a tool call.
public struct MRTRInputRequest: Sendable, Hashable {
    public let key: String
    public let prompt: String
    public let schema: JSONValue?

    public init(key: String, prompt: String, schema: JSONValue? = nil) {
        self.key = key
        self.prompt = prompt
        self.schema = schema
    }
}

/// The outcome of a single `tools/call` round trip.
public enum ToolCallOutcome: Sendable {
    case result(JSONValue)
    /// `resultType: "input_required"` — the server needs answers and expects the *original*
    /// call to be retried with them attached.
    case inputRequired([MRTRInputRequest])
    /// The call was accepted as a long-running task under the tasks extension.
    case task(MCPTaskHandle)
}

/// Supplies answers for the server's questions. The demo app implements this with a
/// SwiftUI prompt; the tests implement it with a script.
public protocol MRTRInputResponder: Sendable {
    func respond(to requests: [MRTRInputRequest]) async throws -> [String: JSONValue]
}

/// Drives Multi Round-Trip Requests to completion.
///
/// MRTR replaced server-initiated elicitation/sampling, which used to require a held-open
/// bidirectional stream. Over a stateless transport the server cannot push, so the shape
/// inverts: the server answers with `input_required`, and the client re-issues the same
/// call with answers attached.
///
/// Inverting it moves the liveness problem onto the client. A held-open stream had a
/// connection whose death ended the exchange; a retry loop has nothing that ends it. So
/// the loop is written around four invariants rather than a `while true`:
///
/// 1. **Bounded rounds.** A hard ceiling, surfaced as a distinct error. Without it a
///    server that always answers `input_required` is an infinite loop inside the client.
/// 2. **Server progress.** If a round asks only for keys already answered, the server is
///    not advancing — that is a livelock, and it is caught immediately rather than after
///    `maxRounds` pointless round trips.
/// 3. **Responder progress.** If the responder supplies nothing new, stop. This is the
///    "user pressed cancel on the prompt" path, and it must terminate rather than spin.
/// 4. **Monotone accumulation.** Answers accumulate and are never dropped. The naive
///    implementation sends only the newest round's answers, so the server loses everything
///    it already collected — which, over a stateless transport with no session to remember
///    it, means the exchange can never terminate at all.
///
/// The resolver is deliberately generic over the call closure so all four invariants are
/// testable without a transport, a server, or a network.
public struct MRTRResolver: Sendable {
    public let maxRounds: Int

    public init(maxRounds: Int = 8) {
        // A ceiling below 1 would make the first call impossible; clamp rather than trap.
        self.maxRounds = max(1, maxRounds)
    }

    public struct Resolution: Sendable {
        public let outcome: ToolCallOutcome
        public let roundsUsed: Int
        public let collectedInputs: [String: JSONValue]
    }

    public func resolve(
        responder: any MRTRInputResponder,
        call: @Sendable ([String: JSONValue]) async throws -> ToolCallOutcome
    ) async throws -> Resolution {
        var collected: [String: JSONValue] = [:]
        var round = 0

        while round < maxRounds {
            round += 1
            let outcome = try await call(collected)

            guard case .inputRequired(let requests) = outcome else {
                return Resolution(outcome: outcome, roundsUsed: round, collectedInputs: collected)
            }

            // Invariant 2 — the server must ask for something it does not already have.
            let outstanding = requests.filter { collected[$0.key] == nil }
            guard !outstanding.isEmpty else {
                throw MCPClientError.mrtrServerDidNotProgress(requested: requests.map(\.key).sorted())
            }

            let answers = try await responder.respond(to: outstanding)

            // A responder must not be able to smuggle in values for keys the server never
            // asked for — those would be attached to the next request as if the server had
            // solicited them. Filter first, then check, so the error names the real problem.
            let solicited = Set(outstanding.map(\.key))
            let unsolicited = answers.keys.filter { !solicited.contains($0) }
            guard unsolicited.isEmpty else {
                throw MCPClientError.mrtrUnsolicitedInput(unsolicited.sorted())
            }

            // Invariant 3 — the responder must supply at least one new answer.
            guard !answers.isEmpty else {
                throw MCPClientError.mrtrResponderDidNotProgress(outstanding: outstanding.map(\.key).sorted())
            }

            // Invariant 4 — merge, never replace.
            collected.merge(answers) { _, new in new }
        }

        // Invariant 1 — bounded.
        throw MCPClientError.mrtrRoundLimitExceeded(rounds: maxRounds)
    }
}
