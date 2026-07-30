import XCTest
@testable import MCPStatelessClient

final class MRTRTests: XCTestCase {

    /// Records what each round was asked to send, so "answers accumulate" is asserted on
    /// the actual payloads rather than inferred from the outcome.
    private actor Counter {
        private(set) var value = 0
        @discardableResult func increment() -> Int { value += 1; return value }
    }

    private actor CallRecorder {
        private(set) var payloads: [[String: JSONValue]] = []
        func record(_ payload: [String: JSONValue]) { payloads.append(payload) }
    }

    func testMultiRoundExchangeCompletesAndCarriesAnswersForward() async throws {
        let recorder = CallRecorder()
        let responder = ScriptedInputResponder(answers: [
            "environment": .string("staging"),
            "confirmation": .string("yes"),
        ])

        let resolution = try await MRTRResolver(maxRounds: 8).resolve(responder: responder) { collected in
            await recorder.record(collected)
            if collected["environment"] == nil {
                return .inputRequired([MRTRInputRequest(key: "environment", prompt: "which?")])
            }
            if collected["confirmation"] == nil {
                return .inputRequired([MRTRInputRequest(key: "confirmation", prompt: "sure?")])
            }
            return .result(.string("deployed"))
        }

        XCTAssertEqual(resolution.roundsUsed, 3)
        XCTAssertEqual(resolution.collectedInputs.keys.sorted(), ["confirmation", "environment"])

        // Invariant 4: the final request carried BOTH answers. The naive implementation
        // sends only the newest round's answer, and over a stateless transport — where the
        // server kept no session to remember the earlier one — the exchange never ends.
        let payloads = await recorder.payloads
        XCTAssertEqual(payloads.count, 3)
        XCTAssertEqual(payloads[0].keys.sorted(), [])
        XCTAssertEqual(payloads[1].keys.sorted(), ["environment"])
        XCTAssertEqual(payloads[2].keys.sorted(), ["confirmation", "environment"])
    }

    func testSingleRoundCallReturnsImmediately() async throws {
        let resolution = try await MRTRResolver().resolve(
            responder: ScriptedInputResponder(answers: [:])
        ) { _ in .result(.string("ok")) }
        XCTAssertEqual(resolution.roundsUsed, 1)
        guard case .result(let value) = resolution.outcome else { return XCTFail("expected a result") }
        XCTAssertEqual(value, .string("ok"))
    }

    /// Invariant 1: a server that always answers `input_required` is an infinite loop
    /// inside the client unless the loop is bounded.
    func testEndlesslyDemandingServerHitsTheRoundCeiling() async {
        let responder = ScriptedInputResponder(answers: [:])
        let resolver = MRTRResolver(maxRounds: 4)
        let counter = Counter()
        do {
            _ = try await resolver.resolve(responder: responder) { _ in
                let n = await counter.increment()
                return .inputRequired([MRTRInputRequest(key: "key-\(n)", prompt: "?")])
            }
            XCTFail("expected the round ceiling to fire")
        } catch {
            // The responder has no answers, so it stops on invariant 3 first — which is
            // itself the correct, terminating behaviour. Either way it must not spin.
            XCTAssertTrue(
                error as? MCPClientError == .mrtrResponderDidNotProgress(outstanding: ["key-1"])
                    || error as? MCPClientError == .mrtrRoundLimitExceeded(rounds: 4)
            )
            let observed = await counter.value
            XCTAssertLessThanOrEqual(observed, 4)
        }
    }

    func testRoundCeilingFiresWhenTheResponderKeepsAnswering() async {
        // An answering responder plus a server that keeps inventing new questions: only
        // the ceiling can stop this.
        struct AlwaysAnswers: MRTRInputResponder {
            func respond(to requests: [MRTRInputRequest]) async throws -> [String: JSONValue] {
                Dictionary(uniqueKeysWithValues: requests.map { ($0.key, JSONValue.bool(true)) })
            }
        }
        let rounds = Counter()
        do {
            _ = try await MRTRResolver(maxRounds: 3).resolve(responder: AlwaysAnswers()) { _ in
                let n = await rounds.increment()
                return .inputRequired([MRTRInputRequest(key: "q\(n)", prompt: "?")])
            }
            XCTFail("expected the round ceiling to fire")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .mrtrRoundLimitExceeded(rounds: 3))
        }
    }

    /// Invariant 2: caught on the *first* repeat, not after `maxRounds` wasted round trips.
    func testServerReAskingForAnsweredKeysIsCaughtImmediately() async {
        let responder = ScriptedInputResponder(answers: ["environment": .string("prod")])
        let calls = Counter()
        do {
            _ = try await MRTRResolver(maxRounds: 10).resolve(responder: responder) { _ in
                await calls.increment()
                return .inputRequired([MRTRInputRequest(key: "environment", prompt: "again?")])
            }
            XCTFail("expected a non-progress failure")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .mrtrServerDidNotProgress(requested: ["environment"]))
            let observed = await calls.value
            XCTAssertEqual(observed, 2, "should stop on the first repeat, not burn the whole budget")
        }
    }

    /// Invariant 3: the "user dismissed the prompt" path terminates.
    func testResponderSupplyingNothingTerminates() async {
        let responder = ScriptedInputResponder(answers: ["k": .string("v")], withholding: ["k"])
        do {
            _ = try await MRTRResolver().resolve(responder: responder) { _ in
                .inputRequired([MRTRInputRequest(key: "k", prompt: "?")])
            }
            XCTFail("expected a responder non-progress failure")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .mrtrResponderDidNotProgress(outstanding: ["k"]))
        }
    }

    func testResponderCannotSmuggleInUnsolicitedAnswers() async {
        struct Smuggler: MRTRInputResponder {
            func respond(to requests: [MRTRInputRequest]) async throws -> [String: JSONValue] {
                ["asked": .string("fine"), "not-asked": .string("injected")]
            }
        }
        do {
            _ = try await MRTRResolver().resolve(responder: Smuggler()) { _ in
                .inputRequired([MRTRInputRequest(key: "asked", prompt: "?")])
            }
            XCTFail("expected unsolicited input to be rejected")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .mrtrUnsolicitedInput(["not-asked"]))
        }
    }

    func testEmptyInputRequestListIsTreatedAsNonProgressRatherThanCrashing() async {
        do {
            _ = try await MRTRResolver().resolve(
                responder: ScriptedInputResponder(answers: [:])
            ) { _ in .inputRequired([]) }
            XCTFail("expected a non-progress failure")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .mrtrServerDidNotProgress(requested: []))
        }
    }

    func testZeroOrNegativeMaxRoundsIsClampedRatherThanTrapping() async throws {
        let resolver = MRTRResolver(maxRounds: -5)
        XCTAssertEqual(resolver.maxRounds, 1)
        let resolution = try await resolver.resolve(
            responder: ScriptedInputResponder(answers: [:])
        ) { _ in .result(.null) }
        XCTAssertEqual(resolution.roundsUsed, 1)
    }
}
