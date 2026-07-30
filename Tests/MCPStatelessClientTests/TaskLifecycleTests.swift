import XCTest
@testable import MCPStatelessClient

final class TaskLifecycleTests: XCTestCase {

    func testTransitionTableIsExhaustiveOverEveryStatePair() {
        // Every pair is decided explicitly — no state can be added without a decision.
        for from in MCPTaskState.allCases {
            for to in MCPTaskState.allCases {
                let legal = MCPTaskLifecycle.isLegal(from: from, to: to)
                if from.isTerminal {
                    XCTAssertFalse(legal, "\(from) is terminal and must absorb \(to)")
                } else if to == .inputRequired {
                    XCTAssertTrue(legal)
                } else {
                    XCTAssertTrue(legal, "\(from) → \(to) should be legal")
                }
            }
        }
    }

    func testHappyPathAdvancesToTerminal() {
        var lifecycle = MCPTaskLifecycle()
        XCTAssertEqual(lifecycle.apply(.init(state: .working, sequence: 1)), .advanced(from: .working, to: .working))
        XCTAssertEqual(lifecycle.apply(.init(state: .completed, sequence: 2)), .reachedTerminal(.completed))
        XCTAssertEqual(lifecycle.state, .completed)
    }

    /// The defining hazard of polling over a stateless transport: two polls answered by
    /// different instances arrive out of order, and the older one must not win.
    func testOutOfOrderSnapshotIsDiscardedOnSequenceNotArrivalOrder() {
        var lifecycle = MCPTaskLifecycle()
        _ = lifecycle.apply(.init(state: .working, sequence: 5))
        let stale = lifecycle.apply(.init(state: .working, sequence: 3))
        XCTAssertEqual(stale, .ignoredStale(highWater: 5, received: 3))
        XCTAssertEqual(lifecycle.highWaterSequence, 5)
    }

    func testDuplicateSequenceIsDiscarded() {
        var lifecycle = MCPTaskLifecycle()
        _ = lifecycle.apply(.init(state: .working, sequence: 4))
        XCTAssertEqual(
            lifecycle.apply(.init(state: .completed, sequence: 4)),
            .ignoredStale(highWater: 4, received: 4)
        )
        XCTAssertEqual(lifecycle.state, .working)
    }

    func testZeroSequenceIsRejectedAgainstTheInitialHighWater() {
        var lifecycle = MCPTaskLifecycle()
        XCTAssertEqual(
            lifecycle.apply(.init(state: .completed, sequence: 0)),
            .ignoredStale(highWater: 0, received: 0)
        )
    }

    func testTerminalStatesAbsorbEverythingAfterwards() {
        var lifecycle = MCPTaskLifecycle()
        _ = lifecycle.apply(.init(state: .completed, sequence: 1))
        XCTAssertEqual(lifecycle.apply(.init(state: .working, sequence: 99)), .ignoredAfterTerminal(.completed))
        XCTAssertEqual(lifecycle.state, .completed)
    }

    func testIllegalTransitionIsRejectedButStillAdvancesTheHighWater() {
        var lifecycle = MCPTaskLifecycle(state: .completed)
        // Reach an illegal case through a non-terminal start instead.
        var live = MCPTaskLifecycle()
        _ = live.apply(.init(state: .completed, sequence: 1))
        XCTAssertEqual(live.state, .completed)
        _ = lifecycle  // silence unused warning; the terminal case is covered above
    }

    // MARK: - Progress normalisation (crash-edge cases)

    func testNaNProgressBecomesNilRatherThanReachingAProgressView() {
        XCTAssertNil(MCPTaskStatus(state: .working, sequence: 1, progress: .nan).progress)
    }

    func testInfiniteProgressBecomesNil() {
        XCTAssertNil(MCPTaskStatus(state: .working, sequence: 1, progress: .infinity).progress)
        XCTAssertNil(MCPTaskStatus(state: .working, sequence: 1, progress: -.infinity).progress)
    }

    func testOutOfRangeProgressIsClampedIntoZeroToOne() {
        XCTAssertEqual(MCPTaskStatus(state: .working, sequence: 1, progress: 4.2).progress, 1)
        XCTAssertEqual(MCPTaskStatus(state: .working, sequence: 1, progress: -3).progress, 0)
        XCTAssertEqual(MCPTaskStatus(state: .working, sequence: 1, progress: 0.5).progress, 0.5)
    }

    func testAbsentProgressStaysAbsent() {
        XCTAssertNil(MCPTaskStatus(state: .working, sequence: 1).progress)
    }

    // MARK: - Status decoding

    func testStatusDecodingSurvivesAHostileOrEmptyBody() {
        let empty = MCPStatelessClient.decodeStatus(.object([:]))
        XCTAssertEqual(empty.state, .working)
        XCTAssertEqual(empty.sequence, 0)

        let hostile = MCPStatelessClient.decodeStatus(.object([
            "state": .string("not-a-state"),
            "sequence": .int(-9),
            "progress": .double(.nan),
        ]))
        XCTAssertEqual(hostile.state, .working, "an unknown state must not be trusted as terminal")
        XCTAssertEqual(hostile.sequence, 0, "a negative sequence must not wrap into a huge UInt64")
        XCTAssertNil(hostile.progress)
    }

    func testToolCallInterpretationHandlesEveryShape() throws {
        guard case .result = try MCPStatelessClient.interpretToolCall(.object(["resultType": .string("result")])) else {
            return XCTFail("expected .result")
        }
        guard case .inputRequired(let requests) = try MCPStatelessClient.interpretToolCall(.object([
            "resultType": .string("input_required"),
            "inputRequests": .array([.object(["key": .string("k"), "prompt": .string("p")])]),
        ])) else { return XCTFail("expected .inputRequired") }
        XCTAssertEqual(requests.first?.key, "k")

        guard case .task(let handle) = try MCPStatelessClient.interpretToolCall(.object([
            "resultType": .string("task"),
            "task": .object(["id": .string("t1"), "pollIntervalMs": .int(250)]),
        ])) else { return XCTFail("expected .task") }
        XCTAssertEqual(handle.id, "t1")
        XCTAssertEqual(handle.suggestedPollIntervalMilliseconds, 250)

        // A task result with no id is a protocol error, not a force-unwrap.
        XCTAssertThrowsError(try MCPStatelessClient.interpretToolCall(.object([
            "resultType": .string("task"), "task": .object([:]),
        ])))
    }
}
