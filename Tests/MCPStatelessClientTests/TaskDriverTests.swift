import XCTest
@testable import MCPStatelessClient
@testable import MCPStatelessClientHarness

private actor PollScript {
    private var statuses: [MCPTaskStatus]
    private(set) var pollCount = 0
    private(set) var cancelled: [String] = []

    init(_ statuses: [MCPTaskStatus]) { self.statuses = statuses }

    func next() -> MCPTaskStatus {
        pollCount += 1
        // Bounds-checked: running off the end repeats the last entry rather than trapping.
        guard !statuses.isEmpty else { return MCPTaskStatus(state: .working, sequence: UInt64(pollCount)) }
        let index = min(pollCount - 1, statuses.count - 1)
        return statuses[index]
    }

    func recordCancel(_ id: String) { cancelled.append(id) }
}

final class TaskDriverTests: XCTestCase {

    private func driver(
        script: PollScript,
        clock: VirtualMCPClock = VirtualMCPClock(),
        backoff: PollBackoffPolicy = PollBackoffPolicy(base: .milliseconds(10), maximum: .milliseconds(100)),
        budget: PollBudget = PollBudget(maxAttempts: 20, deadline: .seconds(60))
    ) -> MCPTaskDriver {
        MCPTaskDriver(
            clock: clock,
            backoff: backoff,
            budget: budget,
            generator: SeededRandomNumberGenerator(seed: 7),
            poll: { _ in await script.next() },
            cancel: { handle in await script.recordCancel(handle.id) }
        )
    }

    func testDrivesToCompletion() async throws {
        let script = PollScript([
            .init(state: .working, sequence: 1, progress: 0.3),
            .init(state: .working, sequence: 2, progress: 0.6),
            .init(state: .completed, sequence: 3, progress: 1.0),
        ])
        let outcome = try await driver(script: script).drive(MCPTaskHandle(id: "t"))
        XCTAssertEqual(outcome.status.state, .completed)
        XCTAssertEqual(outcome.attempts, 3)
        XCTAssertEqual(outcome.cancelEmit, .notAttempted)
    }

    func testStaleReplaysAreDiscardedAndTheDriveStillTerminates() async throws {
        // Sequence goes 1, 1 (replay), 2, 1 (replay), 3 — exactly what a round-robin load
        // balancer produces when a slower instance answers late.
        let script = PollScript([
            .init(state: .working, sequence: 1),
            .init(state: .working, sequence: 1),
            .init(state: .working, sequence: 2),
            .init(state: .working, sequence: 1),
            .init(state: .completed, sequence: 3),
        ])
        let outcome = try await driver(script: script).drive(MCPTaskHandle(id: "t"))
        XCTAssertEqual(outcome.status.state, .completed)
        let staleCount = outcome.transitions.filter {
            if case .ignoredStale = $0 { return true }
            return false
        }.count
        // Trace: seq 1 advances (high-water 1); seq 1 is a duplicate and is discarded;
        // seq 2 advances (high-water 2); seq 1 is a genuine reorder and is discarded;
        // seq 3 completes. Two observations are discarded, and neither ever moves the
        // task backwards.
        XCTAssertEqual(staleCount, 2, "one duplicate and one true reorder must both be discarded")
    }

    func testFailedTaskSurfacesTheServerReason() async {
        let script = PollScript([.init(state: .failed, sequence: 1, failureReason: "disk full")])
        do {
            _ = try await driver(script: script).drive(MCPTaskHandle(id: "t"))
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .taskFailed(reason: "disk full"))
        }
    }

    func testServerCancellationSurfacesAsCancelled() async {
        let script = PollScript([.init(state: .cancelled, sequence: 1)])
        do {
            _ = try await driver(script: script).drive(MCPTaskHandle(id: "t"))
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .taskCancelled)
        }
    }

    func testAttemptBudgetIsEnforced() async {
        let script = PollScript([])  // never terminates
        do {
            _ = try await driver(
                script: script,
                budget: PollBudget(maxAttempts: 5, deadline: .seconds(600))
            ).drive(MCPTaskHandle(id: "t"))
            XCTFail("expected budget exhaustion")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .taskPollBudgetExhausted(attempts: 5))
        }
    }

    func testWallClockDeadlineIsEnforcedIndependentlyOfAttempts() async {
        let clock = VirtualMCPClock()
        let script = PollScript([])
        do {
            _ = try await driver(
                script: script,
                clock: clock,
                backoff: PollBackoffPolicy(base: .seconds(1), maximum: .seconds(1)),
                budget: PollBudget(maxAttempts: 10_000, deadline: .seconds(3))
            ).drive(MCPTaskHandle(id: "t"))
            XCTFail("expected deadline exhaustion")
        } catch {
            guard case .taskPollBudgetExhausted(let attempts) = (error as? MCPClientError) else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertLessThan(attempts, 10_000, "the deadline, not the attempt count, must stop it")
        }
    }

    /// Cancelling a task the server cannot observe leaves it running until it ages out.
    /// The client owes it a `tasks/cancel` — emitted from a detached task, because the
    /// obvious implementation is itself cancelled before it can send.
    func testCancellationEmitsTasksCancelDespiteTheEnclosingTaskBeingCancelled() async throws {
        let script = PollScript([])  // never terminates
        let clock = VirtualMCPClock()
        let subject = driver(script: script, clock: clock, budget: PollBudget(maxAttempts: 10_000, deadline: .seconds(9_999)))

        let running = Task { try await subject.drive(MCPTaskHandle(id: "abandoned")) }
        // Let it get properly under way before cancelling.
        while await script.pollCount < 2 { await Task.yield() }
        running.cancel()

        let outcome = try await running.value
        XCTAssertEqual(outcome.cancelEmit, .delivered)
        let cancelled = await script.cancelled
        XCTAssertEqual(cancelled, ["abandoned"], "the server must be told the task was abandoned")
    }

    // MARK: - Backoff

    func testHostilePollHintOfZeroIsClampedUpToTheBaseInterval() {
        var generator = SeededRandomNumberGenerator(seed: 1)
        let policy = PollBackoffPolicy(base: .milliseconds(200), maximum: .seconds(10))
        let delay = policy.delay(attempt: 0, serverHintMilliseconds: 0, using: &generator)
        XCTAssertGreaterThanOrEqual(delay, .milliseconds(200), "a 0 ms hint must not become a busy loop")
    }

    func testHostilePollHintOfADayIsClampedDownToTheMaximum() {
        var generator = SeededRandomNumberGenerator(seed: 1)
        let policy = PollBackoffPolicy(base: .milliseconds(200), maximum: .seconds(10))
        let delay = policy.delay(attempt: 0, serverHintMilliseconds: 86_400_000, using: &generator)
        XCTAssertLessThanOrEqual(delay, .seconds(10), "a 24-hour hint must not park the task for a day")
    }

    func testNegativePollHintIsClampedRatherThanProducingANegativeDuration() {
        var generator = SeededRandomNumberGenerator(seed: 1)
        let policy = PollBackoffPolicy(base: .milliseconds(200), maximum: .seconds(10))
        let delay = policy.delay(attempt: 0, serverHintMilliseconds: -5_000, using: &generator)
        XCTAssertGreaterThanOrEqual(delay, .milliseconds(200))
    }

    func testBackoffNeverExceedsTheCeilingEvenAtAbsurdAttemptCounts() {
        var generator = SeededRandomNumberGenerator(seed: 3)
        let policy = PollBackoffPolicy(base: .milliseconds(100), maximum: .seconds(5), multiplier: 2)
        for attempt in [0, 1, 5, 50, 5_000, Int.max] {
            let delay = policy.delay(attempt: attempt, serverHintMilliseconds: nil, using: &generator)
            XCTAssertGreaterThan(delay, .zero)
            XCTAssertLessThanOrEqual(delay, .seconds(5), "attempt \(attempt) overflowed the ceiling")
        }
    }

    func testFullJitterActuallyVariesTheDelay() {
        var generator = SeededRandomNumberGenerator(seed: 99)
        let policy = PollBackoffPolicy(base: .milliseconds(100), maximum: .seconds(30))
        let samples = (0..<12).map { _ in policy.delay(attempt: 6, serverHintMilliseconds: nil, using: &generator) }
        XCTAssertGreaterThan(Set(samples.map(\.milliseconds)).count, 1, "a fixed delay re-creates the thundering herd")
    }

    func testIncoherentBackoffConfigurationIsClampedNotTrapped() {
        let policy = PollBackoffPolicy(base: .seconds(5), maximum: .seconds(1), multiplier: 0.1)
        XCTAssertEqual(policy.maximum, .seconds(5))
        XCTAssertEqual(policy.multiplier, 1.0)
        XCTAssertEqual(PollBudget(maxAttempts: -3, deadline: .seconds(1)).maxAttempts, 1)
    }
}
