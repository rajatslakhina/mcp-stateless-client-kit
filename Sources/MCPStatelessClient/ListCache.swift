import Foundation

/// The cache scope a server attaches to a cacheable list response.
public enum CacheScope: String, Sendable, Codable, Hashable {
    /// Identical for every caller. Safe to share across principals.
    case global
    /// Depends on who is asking. Must never be served to a different principal.
    case principal
    /// Explicitly not cacheable.
    case ephemeral
}

/// The `ttlMs` / `cacheScope` hints the 2026-07-28 revision added to `tools/list`,
/// `prompts/list`, `resources/list` and `resources/read`.
public struct CacheHints: Sendable, Hashable {
    public let ttlMilliseconds: Int
    public let scope: CacheScope

    public init(ttlMilliseconds: Int, scope: CacheScope) {
        self.ttlMilliseconds = ttlMilliseconds
        self.scope = scope
    }

    public static let notCacheable = CacheHints(ttlMilliseconds: 0, scope: .ephemeral)

    /// Parses hints from a result object, defaulting to not-cacheable.
    ///
    /// Defaulting *down* matters: a missing or unparseable hint must never be read as
    /// "cache this forever, for everyone". The failure mode of over-caching a
    /// principal-scoped catalog is a cross-tenant disclosure; the failure mode of
    /// under-caching is a redundant request.
    public init(parsing result: JSONValue) {
        let ttl = result["ttlMs"]?.intValue ?? 0
        let scope = result["cacheScope"]?.stringValue.flatMap(CacheScope.init(rawValue:)) ?? .ephemeral
        self.init(ttlMilliseconds: max(0, ttl), scope: scope)
    }
}

/// A stable, non-reversible fingerprint of the calling principal.
///
/// The cache key for a `principal`-scoped entry has to distinguish callers, and the
/// obvious way to do that — key on the access token — writes a bearer credential into a
/// cache key, where it survives in memory long after the token itself was rotated. FNV-1a
/// over the token gives a stable key without retaining the secret.
public struct PrincipalFingerprint: Sendable, Hashable, CustomStringConvertible {
    public let value: String

    public init(hashing secret: String) {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in secret.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        self.value = String(hash, radix: 16)
    }

    public static let anonymous = PrincipalFingerprint(hashing: "")

    public var description: String { value }
}

/// A TTL cache for cacheable list results that is scope-aware by construction.
public actor ListResultCache {
    private struct Key: Hashable {
        let method: String
        let principal: String?
    }

    private struct Entry {
        let value: JSONValue
        let expiresAt: Date
    }

    private let clock: any MCPClock
    private var storage: [Key: Entry] = [:]
    public private(set) var hitCount = 0
    public private(set) var missCount = 0

    public init(clock: any MCPClock = SystemMCPClock()) {
        self.clock = clock
    }

    private func key(method: String, scope: CacheScope, principal: PrincipalFingerprint) -> Key {
        // A `global` entry is deliberately keyed without the principal so it is shared;
        // anything else is partitioned by principal so it cannot leak sideways.
        Key(method: method, principal: scope == .global ? nil : principal.value)
    }

    public func store(_ value: JSONValue, for method: String, hints: CacheHints, principal: PrincipalFingerprint) {
        guard hints.scope != .ephemeral, hints.ttlMilliseconds > 0 else { return }
        let entry = Entry(
            value: value,
            expiresAt: clock.now.addingTimeInterval(Double(hints.ttlMilliseconds) / 1000)
        )
        storage[key(method: method, scope: hints.scope, principal: principal)] = entry
    }

    /// Looks up a cached value. Expiry is half-open: an entry stored with a 1000 ms TTL is
    /// a hit at 999 ms and a miss at exactly 1000 ms. Picking one and testing the exact
    /// boundary is the difference between a cache and a source of once-a-week mysteries.
    public func value(for method: String, scope: CacheScope, principal: PrincipalFingerprint) -> JSONValue? {
        let lookupKey = key(method: method, scope: scope, principal: principal)
        guard let entry = storage[lookupKey] else {
            missCount += 1
            return nil
        }
        guard clock.now < entry.expiresAt else {
            storage.removeValue(forKey: lookupKey)
            missCount += 1
            return nil
        }
        hitCount += 1
        return entry.value
    }

    public func invalidateAll() {
        storage.removeAll()
    }

    public var count: Int { storage.count }
}
