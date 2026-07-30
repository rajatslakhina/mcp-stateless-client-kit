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

public extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    var milliseconds: Int {
        Int((seconds * 1000).rounded())
    }

    static func milliseconds(clampedFrom value: Int, into range: ClosedRange<Duration>) -> Duration {
        let candidate = Duration.milliseconds(max(0, value))
        return min(max(candidate, range.lowerBound), range.upperBound)
    }
}
