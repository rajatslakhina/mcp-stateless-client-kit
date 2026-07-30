import XCTest
@testable import MCPStatelessClient
@testable import MCPStatelessClientHarness

final class ListCacheTests: XCTestCase {

    private func makeCache() -> (ListResultCache, VirtualMCPClock) {
        let clock = VirtualMCPClock()
        return (ListResultCache(clock: clock), clock)
    }

    func testHintsDefaultDownwardWhenTheServerSendsNothing() {
        let hints = CacheHints(parsing: .object([:]))
        XCTAssertEqual(hints.scope, .ephemeral)
        XCTAssertEqual(hints.ttlMilliseconds, 0)
    }

    func testHintsDefaultDownwardWhenTheServerSendsGarbage() {
        let hints = CacheHints(parsing: .object([
            "ttlMs": .string("forever"),
            "cacheScope": .string("everyone"),
        ]))
        XCTAssertEqual(hints.scope, .ephemeral)
        XCTAssertEqual(hints.ttlMilliseconds, 0)
    }

    func testNegativeTTLIsClampedNotTrusted() {
        let hints = CacheHints(parsing: .object(["ttlMs": .int(-5_000), "cacheScope": .string("global")]))
        XCTAssertEqual(hints.ttlMilliseconds, 0)
    }

    func testEphemeralIsNeverStored() async {
        let (cache, _) = makeCache()
        await cache.store(.string("x"), for: "tools/list",
                          hints: CacheHints(ttlMilliseconds: 60_000, scope: .ephemeral),
                          principal: .anonymous)
        let count = await cache.count
        XCTAssertEqual(count, 0)
    }

    func testZeroTTLIsNeverStored() async {
        let (cache, _) = makeCache()
        await cache.store(.string("x"), for: "tools/list",
                          hints: CacheHints(ttlMilliseconds: 0, scope: .global),
                          principal: .anonymous)
        let count = await cache.count
        XCTAssertEqual(count, 0)
    }

    /// Half-open expiry, asserted at the exact boundary. Ambiguity here is how a cache
    /// becomes a source of once-a-week mysteries.
    func testExpiryBoundaryIsExactAndHalfOpen() async {
        let (cache, clock) = makeCache()
        let principal = PrincipalFingerprint(hashing: "user-a")
        await cache.store(.string("catalog"), for: "tools/list",
                          hints: CacheHints(ttlMilliseconds: 1_000, scope: .principal),
                          principal: principal)

        clock.advance(by: .milliseconds(999))
        let justBefore = await cache.value(for: "tools/list", scope: .principal, principal: principal)
        XCTAssertEqual(justBefore, .string("catalog"))

        clock.advance(by: .milliseconds(1))  // now exactly at the TTL
        let atBoundary = await cache.value(for: "tools/list", scope: .principal, principal: principal)
        XCTAssertNil(atBoundary)
    }

    /// The cross-tenant disclosure test: one principal's catalog must never be served to
    /// another.
    func testPrincipalScopedEntriesDoNotLeakAcrossPrincipals() async {
        let (cache, _) = makeCache()
        let alice = PrincipalFingerprint(hashing: "alice-token")
        let bob = PrincipalFingerprint(hashing: "bob-token")
        await cache.store(.string("alice-only"), for: "tools/list",
                          hints: CacheHints(ttlMilliseconds: 60_000, scope: .principal),
                          principal: alice)

        let forAlice = await cache.value(for: "tools/list", scope: .principal, principal: alice)
        let forBob = await cache.value(for: "tools/list", scope: .principal, principal: bob)
        XCTAssertEqual(forAlice, .string("alice-only"))
        XCTAssertNil(forBob)
    }

    func testGlobalScopedEntriesAreDeliberatelyShared() async {
        let (cache, _) = makeCache()
        await cache.store(.string("public"), for: "tools/list",
                          hints: CacheHints(ttlMilliseconds: 60_000, scope: .global),
                          principal: PrincipalFingerprint(hashing: "alice"))
        let forBob = await cache.value(for: "tools/list", scope: .global,
                                       principal: PrincipalFingerprint(hashing: "bob"))
        XCTAssertEqual(forBob, .string("public"))
    }

    func testFingerprintIsStableAndDoesNotRetainTheSecret() {
        let a = PrincipalFingerprint(hashing: "super-secret-token")
        let b = PrincipalFingerprint(hashing: "super-secret-token")
        XCTAssertEqual(a, b)
        XCTAssertFalse(a.value.contains("super-secret-token"))
        XCTAssertNotEqual(a, PrincipalFingerprint(hashing: "another-token"))
    }

    func testExpiredEntryIsEvictedOnLookupSoTheCacheDoesNotGrowUnbounded() async {
        let (cache, clock) = makeCache()
        await cache.store(.string("x"), for: "tools/list",
                          hints: CacheHints(ttlMilliseconds: 10, scope: .global),
                          principal: .anonymous)
        clock.advance(by: .seconds(1))
        _ = await cache.value(for: "tools/list", scope: .global, principal: .anonymous)
        let count = await cache.count
        XCTAssertEqual(count, 0)
    }
}
