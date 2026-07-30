import Foundation

/// A handle to a long-running task, as returned by `tools/call` under the
/// `io.modelcontextprotocol/tasks` extension.
public struct MCPTaskHandle: Sendable, Hashable {
    public let id: String
    /// The server's suggested poll interval. A hint, never obeyed unclamped — see
    /// `PollBackoffPolicy`.
    public let suggestedPollIntervalMilliseconds: Int?

    public init(id: String, suggestedPollIntervalMilliseconds: Int? = nil) {
        self.id = id
        self.suggestedPollIntervalMilliseconds = suggestedPollIntervalMilliseconds
    }
}

public enum MCPTaskState: String, Sendable, Codable, Hashable, CaseIterable {
    case working
    case inputRequired
    case completed
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .working, .inputRequired: return false
        case .completed, .failed, .cancelled: return true
        }
    }
}

/// One observation of a task's status, as returned by `tasks/get`.
public struct MCPTaskStatus: Sendable, Hashable {
    public let state: MCPTaskState
    /// A server-assigned, strictly increasing sequence number.
    ///
    /// This is the load-bearing field. Polling over a *stateless* transport means requests
    /// are round-robined across instances and retried freely, so two polls can be answered
    /// out of order and an older snapshot can arrive after a newer one. Without a sequence
    /// to order them, a completed task visibly reverts to `working`.
    public let sequence: UInt64
    public let progress: Double?
    public let pollIntervalMilliseconds: Int?
    public let result: JSONValue?
    public let failureReason: String?

    public init(
        state: MCPTaskState,
        sequence: UInt64,
        progress: Double? = nil,
        pollIntervalMilliseconds: Int? = nil,
        result: JSONValue? = nil,
        failureReason: String? = nil
    ) {
        self.state = state
        self.sequence = sequence
        // Progress comes off the wire as a JSON number, so it can be NaN, infinite, or
        // wildly out of range. Any of those reaching a SwiftUI `ProgressView` is an
        // immediate crash, so it is normalised here — at the boundary — rather than at
        // each of the several places that will eventually read it.
        if let progress, progress.isFinite {
            self.progress = min(max(progress, 0), 1)
        } else {
            self.progress = nil
        }
        self.pollIntervalMilliseconds = pollIntervalMilliseconds
        self.result = result
        self.failureReason = failureReason
    }
}

public enum MCPTaskTransition: Sendable, Equatable {
    case advanced(from: MCPTaskState, to: MCPTaskState)
    case reachedTerminal(MCPTaskState)
    /// An out-of-order or duplicate observation, correctly ignored.
    case ignoredStale(highWater: UInt64, received: UInt64)
    /// A newer observation describing an illegal transition — reported, never applied.
    case rejectedIllegal(from: MCPTaskState, to: MCPTaskState)
    /// Any observation arriving after a terminal state. Terminal states absorb.
    case ignoredAfterTerminal(MCPTaskState)
}

/// The task state machine, as a value type.
///
/// A value type rather than an actor on purpose: the whole thing is a pure function of
/// (current state, observation), so it can be exhaustively tested without concurrency, and
/// the concurrency lives one layer up in `MCPTaskDriver` where it belongs.
public struct MCPTaskLifecycle: Sendable, Equatable {
    public private(set) var state: MCPTaskState
    public private(set) var highWaterSequence: UInt64
    public private(set) var latest: MCPTaskStatus?

    public init(state: MCPTaskState = .working, initialSequence: UInt64 = 0) {
        self.state = state
        self.highWaterSequence = initialSequence
        self.latest = nil
    }

    /// The complete transition table. Written out rather than inferred so that adding a
    /// state forces a decision here instead of quietly inheriting someone's default.
    public static func isLegal(from: MCPTaskState, to: MCPTaskState) -> Bool {
        switch from {
        case .working:
            return to == .working || to == .inputRequired || to.isTerminal
        case .inputRequired:
            // A task cannot go back to needing input once it is already waiting on it;
            // it either resumes work or ends.
            return to == .working || to.isTerminal || to == .inputRequired
        case .completed, .failed, .cancelled:
            return false
        }
    }

    @discardableResult
    public mutating func apply(_ status: MCPTaskStatus) -> MCPTaskTransition {
        if state.isTerminal {
            return .ignoredAfterTerminal(state)
        }
        guard status.sequence > highWaterSequence else {
            return .ignoredStale(highWater: highWaterSequence, received: status.sequence)
        }
        guard Self.isLegal(from: state, to: status.state) else {
            // The sequence still advances: this observation *is* newer, we simply refuse
            // its state. Not advancing would leave the client re-rejecting the same
            // stale-looking snapshot forever.
            highWaterSequence = status.sequence
            return .rejectedIllegal(from: state, to: status.state)
        }

        let previous = state
        state = status.state
        highWaterSequence = status.sequence
        latest = status
        return status.state.isTerminal ? .reachedTerminal(status.state) : .advanced(from: previous, to: status.state)
    }
}
