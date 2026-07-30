import XCTest
@testable import MCPStatelessClient
@testable import MCPStatelessClientHarness

private actor FlakyMinter: TokenMinter {
    private var generation: UInt64 = 0
    private(set) var invocations = 0
    private let failFirst: Int

    init(failFirst: Int = 0) { self.failFirst = failFirst }

    struct Boom: Error {}

    func mint(replacing previous: BoundCredential?) async throws -> BoundCredential {
        invocations += 1
        // A real refresh is a network round trip; yielding models the suspension point at
        // which actor re-entrancy lets another caller in.
        await Task.yield()
        if invocations <= failFirst { throw Boom() }
        generation += 1
        guard let issuer = IssuerIdentifier("https://auth.example.com") else {
            throw Boom()  // unreachable: the literal is a valid https URL
        }
        return BoundCredential(issuer: issuer, accessToken: "t-\(generation)", generation: generation)
    }
}

final class AuthTests: XCTestCase {

    private var issuer: IssuerIdentifier {
        // Force-unwrap avoided: every test that needs it goes through this guard.
        guard let issuer = IssuerIdentifier("https://auth.example.com") else {
            fatalError("test fixture URL is invalid")  // a test-only precondition
        }
        return issuer
    }

    func testIssuerIdentifierRejectsAnythingNotAnHTTPSOrigin() {
        XCTAssertNotNil(IssuerIdentifier("https://auth.example.com"))
        XCTAssertNil(IssuerIdentifier("http://auth.example.com"))     // not TLS
        XCTAssertNil(IssuerIdentifier("https://auth.example.com?x=1")) // query
        XCTAssertNil(IssuerIdentifier("https://auth.example.com#f"))   // fragment
        XCTAssertNil(IssuerIdentifier("auth.example.com"))             // no scheme
        XCTAssertNil(IssuerIdentifier(""))
    }

    // RFC 9207: validate `iss` before redeeming a code, or an attacker who can steer the
    // authorization response gets the code redeemed at a server of their choosing.
    func testAuthorizationResponseWithoutIssParameterIsRefused() {
        XCTAssertThrowsError(try MCPAuthorization.validateAuthorizationResponse(
            expectedIssuer: issuer, receivedIssuerParameter: nil
        ))
        XCTAssertThrowsError(try MCPAuthorization.validateAuthorizationResponse(
            expectedIssuer: issuer, receivedIssuerParameter: ""
        ))
    }

    func testAuthorizationResponseFromTheWrongIssuerIsRefused() {
        XCTAssertThrowsError(try MCPAuthorization.validateAuthorizationResponse(
            expectedIssuer: issuer, receivedIssuerParameter: "https://evil.example.com"
        )) { error in
            XCTAssertEqual(error as? MCPClientError, .issuerMismatch(
                expected: "https://auth.example.com", received: "https://evil.example.com"
            ))
        }
    }

    func testMatchingIssuerPasses() {
        XCTAssertNoThrow(try MCPAuthorization.validateAuthorizationResponse(
            expectedIssuer: issuer, receivedIssuerParameter: "https://auth.example.com"
        ))
    }

    // SEP-2352: credentials are bound to the issuer that minted them.
    func testCredentialMintedByOneIssuerIsNotSentToAnother() throws {
        guard let other = IssuerIdentifier("https://other.example.com") else { return XCTFail("fixture") }
        let credential = BoundCredential(issuer: issuer, accessToken: "t", generation: 1)
        XCTAssertNoThrow(try MCPAuthorization.assertBinding(of: credential, to: issuer))
        XCTAssertThrowsError(try MCPAuthorization.assertBinding(of: credential, to: other))
    }

    func testExpiryBoundaryIsInclusive() {
        let now = Date(timeIntervalSince1970: 1_000)
        let credential = BoundCredential(issuer: issuer, accessToken: "t", expiresAt: now, generation: 1)
        XCTAssertTrue(credential.isExpired(at: now))
        XCTAssertFalse(credential.isExpired(at: now.addingTimeInterval(-0.001)))
        XCTAssertFalse(BoundCredential(issuer: issuer, accessToken: "t", generation: 1).isExpired(at: now))
    }

    /// The whole point of the refresher: twenty simultaneous 401s must produce one refresh,
    /// not twenty. Actor re-entrancy is why the naive `isRefreshing` flag does not work.
    func testConcurrentRefreshesCollapseIntoExactlyOneMint() async throws {
        let minter = FlakyMinter()
        let refresher = SingleFlightTokenRefresher(
            minter: minter,
            initial: BoundCredential(issuer: issuer, accessToken: "stale", generation: 0)
        )

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { _ = try? await refresher.refresh(replacingGeneration: 0) }
            }
        }

        let invocations = await minter.invocations
        XCTAssertEqual(invocations, 1, "twenty concurrent 401s must not become twenty refreshes")
        let current = await refresher.currentCredential
        XCTAssertEqual(current?.accessToken, "t-1")
    }

    /// A 401 raised against an already-superseded token must not trigger another refresh —
    /// otherwise the herd just moves one step later.
    func testStaleGenerationDoesNotTriggerASecondRefresh() async throws {
        let minter = FlakyMinter()
        let refresher = SingleFlightTokenRefresher(
            minter: minter,
            initial: BoundCredential(issuer: issuer, accessToken: "gen0", generation: 0)
        )
        _ = try await refresher.refresh(replacingGeneration: 0)   // now at generation 1
        _ = try await refresher.refresh(replacingGeneration: 0)   // late 401 from the old token
        _ = try await refresher.refresh(replacingGeneration: 0)

        let invocations = await minter.invocations
        XCTAssertEqual(invocations, 1)
    }

    func testARefreshAgainstTheCurrentGenerationDoesProceed() async throws {
        let minter = FlakyMinter()
        let refresher = SingleFlightTokenRefresher(
            minter: minter,
            initial: BoundCredential(issuer: issuer, accessToken: "gen0", generation: 0)
        )
        _ = try await refresher.refresh(replacingGeneration: 0)  // → generation 1
        _ = try await refresher.refresh(replacingGeneration: 1)  // genuinely stale again
        let invocations = await minter.invocations
        XCTAssertEqual(invocations, 2)
    }

    func testRefreshFailureIsSharedWithEveryWaiterAndTypedAsRefreshFailed() async {
        let minter = FlakyMinter(failFirst: 1)
        let refresher = SingleFlightTokenRefresher(
            minter: minter,
            initial: BoundCredential(issuer: issuer, accessToken: "stale", generation: 0)
        )
        do {
            _ = try await refresher.refresh(replacingGeneration: 0)
            XCTFail("expected the refresh to fail")
        } catch {
            guard case .tokenRefreshFailed = (error as? MCPClientError) else {
                return XCTFail("wrong error: \(error)")
            }
        }
        // Nobody is left believing a refresh succeeded.
        let current = await refresher.currentCredential
        XCTAssertEqual(current?.accessToken, "stale")
    }

    func testCredentialIsMintedOnDemandWhenNoneIsHeld() async throws {
        let minter = FlakyMinter()
        let refresher = SingleFlightTokenRefresher(minter: minter)
        let credential = try await refresher.credential()
        XCTAssertEqual(credential.accessToken, "t-1")
        let again = try await refresher.credential()
        XCTAssertEqual(again.accessToken, "t-1", "a held credential is reused, not re-minted")
        let invocations = await minter.invocations
        XCTAssertEqual(invocations, 1)
    }

    func testFingerprintDistinguishesPrincipalsWithoutExposingTheToken() {
        let a = BoundCredential(issuer: issuer, accessToken: "aaa", generation: 1).fingerprint
        let b = BoundCredential(issuer: issuer, accessToken: "bbb", generation: 1).fingerprint
        XCTAssertNotEqual(a, b)
        XCTAssertFalse(a.value.contains("aaa"))
    }
}

// MARK: - Transport-level auth

private struct CountingTransport: MCPTransport {
    let inner: SimulatedMCPServer
    let recorder: RequestRecorder

    func send(_ request: HTTPRequestEnvelope) async throws -> HTTPResponseEnvelope {
        await recorder.record(request.headers[MCPRoutingHeaders.idempotencyKey] ?? "<none>")
        return try await inner.send(request)
    }
}

private actor RequestRecorder {
    private(set) var idempotencyKeys: [String] = []
    func record(_ key: String) { idempotencyKeys.append(key) }
}

final class AuthenticatingTransportTests: XCTestCase {

    func testA401IsRetriedExactlyOnceWithTheSameIdempotencyKey() async throws {
        guard let issuer = IssuerIdentifier("https://auth.example.com") else { return XCTFail("fixture") }
        let server = SimulatedMCPServer(scenario: .init(unauthorizedRequestBudget: 1))
        let recorder = RequestRecorder()
        let minter = CountingTokenMinter(issuer: issuer)
        let transport = AuthenticatingTransport(
            base: CountingTransport(inner: server, recorder: recorder),
            refresher: SingleFlightTokenRefresher(minter: minter),
            issuer: issuer
        )
        let client = MCPStatelessClient(transport: transport)
        _ = try await client.discover()

        let keys = await recorder.idempotencyKeys
        XCTAssertEqual(keys.count, 2, "one rejected attempt plus exactly one replay")
        XCTAssertEqual(keys[0], keys[1], "the replay must reuse the key — the first attempt may have executed")
    }

    func testAPersistent401BecomesATypedErrorRatherThanAnUnboundedRetryLoop() async {
        guard let issuer = IssuerIdentifier("https://auth.example.com") else { return XCTFail("fixture") }
        let server = SimulatedMCPServer(scenario: .init(unauthorizedRequestBudget: 99))
        let transport = AuthenticatingTransport(
            base: server,
            refresher: SingleFlightTokenRefresher(minter: CountingTokenMinter(issuer: issuer)),
            issuer: issuer
        )
        let client = MCPStatelessClient(transport: transport)
        do {
            _ = try await client.discover()
            XCTFail("expected unauthorizedAfterRefresh")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .unauthorizedAfterRefresh)
        }
    }

    func testTransportRefusesToSendACredentialToTheWrongIssuer() async {
        guard let minting = IssuerIdentifier("https://auth.example.com"),
              let target = IssuerIdentifier("https://other.example.com") else { return XCTFail("fixture") }
        let transport = AuthenticatingTransport(
            base: SimulatedMCPServer(),
            refresher: SingleFlightTokenRefresher(minter: CountingTokenMinter(issuer: minting)),
            issuer: target
        )
        do {
            _ = try await transport.send(HTTPRequestEnvelope(path: "/mcp", headers: [:], body: Data()))
            XCTFail("expected an issuer-binding failure")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .credentialNotBoundToIssuer(
                expected: "https://other.example.com", credential: "https://auth.example.com"
            ))
        }
    }
}
