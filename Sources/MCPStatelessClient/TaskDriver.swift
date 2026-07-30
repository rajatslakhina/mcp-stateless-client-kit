import Foundation

/// Full-jitter exponential backoff for task polling.
///
/// Full jitter rather than a fixed multiple because the failure this is guarding is
/// correlated: when a server behind a load balancer sheds load, every client that was
/// polling it retries on the same curve and re-creates the spike it was meant to relieve.
/// Randomising the whole interval — not a small band around it — is what actually
/// de-synchronises the herd.
public struct PollBackoffPolicy: Sendable {
    public let base: Duration
    public let maximum: Duration
    public let multiplier: Double

    public init(
        base: Duration = .milliseconds(200),
        maximum: Duration = .seconds(10),
        multiplier: Double = 2.0
    ) {
        self.base = base
        // A maximum below the base is incoherent; clamp instead of trapping so a bad
        // configuration degrades rather than crashes.
        self.maximum = max(base, maximum)
        self.multiplier = max(1.0, multiplier)
    }

    /// - Parameters:
    ///   - attempt: zero-based.
    ///   - serverHintMilliseconds: the server's suggested interval, honoured *but clamped*.
    ///     An unclamped hint is a remote spin control: `0` becomes a busy loop against the
    ///     server and the device battery, and `86_400_000` silently parks the task for a
    ///     day. Neither is a hostile-server hypothetical — both are ordinary bugs on the
    ///     other side of a network boundary.
    ///   - generator: injected so the jitter is reproducible in tests.
    public func delay(
        attempt: Int,
        serverHintMilliseconds: Int?,
        using generator: inout some RandomNumberGenerator
    ) -> Duration {
        if let hint = serverHintMilliseconds {
            return .milliseconds(clampedFrom: hint, into: base...maximum)
        }
        let safeAttempt = max(0, min(attempt, 32))  // pow overflow guard
        let scaled = base.seconds * pow(multiplier, Double(safeAttempt))
        let ceiling = min(scaled, maximum.seconds)
        guard ceiling > 0 else { return base }
        let fraction = Double(generator.next(upperBound: UInt64(10_000))) / 10_000
        let jittered = ceiling * fraction
        // Saturating rather than `Int(_:)`, which traps above `Int.max`. A caller can
        // configure an absurd `maximum`, and a configuration mistake must not terminate
        // the process.
        return .milliseconds(clampedFrom: Duration.seconds(jittered).milliseconds, into: base...maximum)
    }
}

/// A bound on how long the client will chase a task.
public struct PollBudget: Sendable {
    public let maxAttempts: Int
    public let deadline: Duration

    public init(maxAttempts: Int = 50, deadline: Duration = .seconds(120)) {
        self.maxAttempts = max(1, maxAttempts)
        self.deadline = deadline
    }
}

/// What happened when the driver tried to tell the server it was giving up.
public enum CancelEmitOutcome: Sendable, Equatable {
    case notAttempted
    case delivered
    case failed(String)
}

public struct MCPTaskOutcome: Sendable {
    public let status: MCPTaskStatus
    public let attempts: Int
    public let transitions: [MCPTaskTransition]
    /// The status behind each transition, positionally aligned with `transitions`.
    ///
    /// `MCPTaskTransition` deliberately carries only states, so the machine stays
    /// comparable and exhaustively testable. But a caller rendering a progress bar needs
    /// the *payload* of each accepted observation, not just its shape — without this, a
    /// `ProgressView` can only snap from 0 to 1 and the intermediate progress the server
    /// actually reported is thrown away.
    public let observations: [MCPTaskStatus]
    public let cancelEmit: CancelEmitOutcome
}

/// Polls a task to a terminal state.
///
/// Two pieces of it are worth defending in review.
///
/// **Stale-poll rejection.** All ordering decisions are delegated to `MCPTaskLifecycle`,
/// which discards observations below its high-water sequence. Over a stateless transport
/// this is not defensive programming — reordering is the expected case, because
/// consecutive polls are answered by different instances.
///
/// **Cancellation across a stateless boundary.** When the surrounding structured task is
/// cancelled, the server has no idea: there is no connection whose teardown it can
/// observe, so an abandoned task keeps consuming server resources until it finishes or
/// ages out. The client owes it a `tasks/cancel`. But that call is itself async, inside a
/// task that is already cancelled, so it would be cancelled before it left. `Task.detached`
/// is the escape hatch — detached tasks do not inherit cancellation — and the result is
/// reported as `CancelEmitOutcome` rather than swallowed, because "we told the server" and
/// "we hoped we told the server" are different operational facts.
public actor MCPTaskDriver {
    public typealias Poll = @Sendable (MCPTaskHandle) async throws -> MCPTaskStatus
    public typealias Cancel = @Sendable (MCPTaskHandle) async throws -> Void

    private let clock: any MCPClock
    private let backoff: PollBackoffPolicy
    private let budget: PollBudget
    private let poll: Poll
    private let cancel: Cancel
    private var generator: any RandomNumberGenerator & Sendable

    public init(
        clock: any MCPClock = SystemMCPClock(),
        backoff: PollBackoffPolicy = PollBackoffPolicy(),
        budget: PollBudget = PollBudget(),
        generator: any RandomNumberGenerator & Sendable = SystemRandomNumberGenerator(),
        poll: @escaping Poll,
        cancel: @escaping Cancel
    ) {
        self.clock = clock
        self.backoff = backoff
        self.budget = budget
        self.generator = generator
        self.poll = poll
        self.cancel = cancel
    }

    public func drive(_ handle: MCPTaskHandle) async throws -> MCPTaskOutcome {
        var lifecycle = MCPTaskLifecycle()
        var transitions: [MCPTaskTransition] = []
        var observations: [MCPTaskStatus] = []
        var attempts = 0
        let startedAt = clock.now
        let deadlineInstant = startedAt.addingTimeInterval(budget.deadline.seconds)

        while attempts < budget.maxAttempts {
            if Task.isCancelled {
                let emit = await emitCancel(for: handle)
                return MCPTaskOutcome(
                    status: lifecycle.latest ?? MCPTaskStatus(state: .cancelled, sequence: lifecycle.highWaterSequence),
                    attempts: attempts,
                    transitions: transitions,
                    observations: observations,
                    cancelEmit: emit
                )
            }

            attempts += 1
            let status = try await poll(handle)
            let transition = lifecycle.apply(status)
            transitions.append(transition)
            observations.append(status)

            if case .reachedTerminal(let terminal) = transition {
                switch terminal {
                case .completed:
                    return MCPTaskOutcome(
                        status: status, attempts: attempts, transitions: transitions,
                        observations: observations, cancelEmit: .notAttempted
                    )
                case .failed:
                    throw MCPClientError.taskFailed(reason: status.failureReason ?? "unspecified")
                case .cancelled:
                    throw MCPClientError.taskCancelled
                case .working, .inputRequired:
                    break  // unreachable: `isTerminal` is false for these
                }
            }

            if clock.now >= deadlineInstant {
                throw MCPClientError.taskPollBudgetExhausted(attempts: attempts)
            }

            let hint = status.pollIntervalMilliseconds ?? handle.suggestedPollIntervalMilliseconds
            let delay = backoff.delay(attempt: attempts - 1, serverHintMilliseconds: hint, using: &generator)
            do {
                try await clock.sleep(for: delay)
            } catch is CancellationError {
                let emit = await emitCancel(for: handle)
                return MCPTaskOutcome(
                    status: lifecycle.latest ?? status,
                    attempts: attempts,
                    transitions: transitions,
                    observations: observations,
                    cancelEmit: emit
                )
            }
        }

        throw MCPClientError.taskPollBudgetExhausted(attempts: attempts)
    }

    private func emitCancel(for handle: MCPTaskHandle) async -> CancelEmitOutcome {
        let cancel = self.cancel
        // Detached so the emit is not itself cancelled by the cancellation that caused it.
        let detached = Task.detached { () -> CancelEmitOutcome in
            do {
                try await cancel(handle)
                return .delivered
            } catch {
                return .failed(String(describing: error))
            }
        }
        return await detached.value
    }
}

/// A seeded, reproducible generator so jitter is assertable in tests.
public struct SeededRandomNumberGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        // splitmix64 rejects a zero state poorly; nudge it rather than trapping.
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
