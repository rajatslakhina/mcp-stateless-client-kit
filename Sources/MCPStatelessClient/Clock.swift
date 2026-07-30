import Foundation

/// The client's only source of time and delay.
///
/// Everything that waits — cache TTLs, poll backoff, budget deadlines — goes through this
/// seam. That is what makes the retry and expiry tests deterministic and instant instead
/// of a suite that sleeps for real seconds and still flakes on a loaded CI box.
public protocol MCPClock: Sendable {
    var now: Date { get }
    func sleep(for duration: Duration) async throws
}

public struct SystemMCPClock: MCPClock {
    public init() {}
    public var now: Date { Date() }
    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// A virtual clock: `sleep` advances time instead of spending it, and every sleep is
/// recorded so tests can assert on the *shape* of a backoff curve, not just its outcome.
public final class VirtualMCPClock: MCPClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var recorded: [Duration] = []

    public init(start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        self.current = start
    }

    public var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    public var recordedSleeps: [Duration] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    public func sleep(for duration: Duration) async throws {
        // Honour cooperative cancellation exactly as a real clock would, so cancellation
        // tests exercise the same code path in both.
        try Task.checkCancellation()
        // The mutation is factored into a synchronous method deliberately: `NSLock.lock()`
        // is `noasync`, because holding a lock across a suspension point is how an actor
        // deadlocks. Keeping the critical section in non-async code makes that impossible
        // by construction rather than by convention.
        recordAndAdvance(duration)
    }

    private func recordAndAdvance(_ duration: Duration) {
        lock.lock(); defer { lock.unlock() }
        recorded.append(duration)
        current = current.addingTimeInterval(duration.seconds)
    }

    public func advance(by duration: Duration) {
        lock.lock(); defer { lock.unlock() }
        current = current.addingTimeInterval(duration.seconds)
    }
}

/// Deliberately `internal`. Adding members to a stdlib type from a library is a decision
/// every consumer inherits whether they wanted it or not, and `Duration.milliseconds` as a
/// *property* would sit one autocomplete away from `Duration.milliseconds(_:)` in every
/// file that imports this package. These exist for this package's own arithmetic.
extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    /// Saturating rather than trapping: `Int(_:)` on a Double beyond `Int.max` is a crash,
    /// and a duration large enough to overflow is a configuration bug, not a reason to
    /// terminate the process.
    var milliseconds: Int {
        let scaled = (seconds * 1000).rounded()
        guard scaled.isFinite else { return .max }
        if scaled >= Double(Int.max) { return .max }
        if scaled <= Double(Int.min) { return .min }
        return Int(scaled)
    }

    static func milliseconds(clampedFrom value: Int, into range: ClosedRange<Duration>) -> Duration {
        let candidate = Duration.milliseconds(max(0, value))
        return min(max(candidate, range.lowerBound), range.upperBound)
    }
}
