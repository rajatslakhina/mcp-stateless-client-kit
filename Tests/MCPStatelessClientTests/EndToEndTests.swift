import XCTest
@testable import MCPStatelessClient
@testable import MCPStatelessClientHarness

/// End-to-end runs of the client against the simulated 2026-07-28 server.
final class EndToEndTests: XCTestCase {

    private func makeClient(
        scenario: SimulatedMCPServer.Scenario = .init(),
        clock: any MCPClock = VirtualMCPClock()
    ) -> (MCPStatelessClient, SimulatedMCPServer) {
        let server = SimulatedMCPServer(scenario: scenario)
        let client = MCPStatelessClient(
            transport: server,
            configuration: MCPClientConfiguration(negotiationPolicy: .lenient),
            clock: clock,
            principal: PrincipalFingerprint(hashing: "test-principal")
        )
        return (client, server)
    }

    func testDiscoveryNegotiatesTheTasksExtension() async throws {
        let (client, _) = makeClient()
        let report = try await client.discover()
        XCTAssertTrue(report.isAgreed(.tasks))
        XCTAssertEqual(report.version(of: .tasks), ExtensionVersion(major: 1, minor: 0))
    }

    /// The client is not merely "not stateful" — the simulated server rejects any request
    /// that is not independently serviceable, so this asserts the property rather than
    /// describing it.
    func testEveryRequestIsSelfDescribingAndNoSessionHeaderIsEverSent() async throws {
        let (client, server) = makeClient()
        _ = try await client.discover()
        _ = try await client.listTools()
        _ = try await client.callTool(
            name: "echo", arguments: ["text": .string("hi")],
            responder: ScriptedInputResponder(answers: [:])
        )

        let rejected = await server.rejectedForMissingSelfDescription
        let sawSession = await server.sawLegacySessionHeader
        let handled = await server.handledRequestCount
        XCTAssertEqual(rejected, 0)
        XCTAssertFalse(sawSession, "Mcp-Session-Id was retired in 2026-07-28")
        XCTAssertEqual(handled, 3)
    }

    /// The load-balancer property, asserted where it can actually fail: a *single task* is
    /// started on one simulated instance and polled to completion across several others.
    /// An earlier version of this test asserted only that more than one instance had been
    /// used, which is true by arithmetic after two requests no matter what the client does.
    func testOneTaskIsPolledToCompletionAcrossMultipleInstances() async throws {
        let clock = VirtualMCPClock()
        let (client, server) = makeClient(
            scenario: .init(pollIntervalHintMilliseconds: 1, taskStepsToCompletion: 6),
            clock: clock
        )
        _ = try await client.discover()
        let resolution = try await client.callTool(
            name: "index-corpus", arguments: [:],
            responder: ScriptedInputResponder(answers: [:])
        )
        guard case .task(let handle) = resolution.outcome else { return XCTFail("expected a task") }

        let driver = await client.makeTaskDriver(
            backoff: PollBackoffPolicy(base: .milliseconds(10), maximum: .milliseconds(50)),
            budget: PollBudget(maxAttempts: 40, deadline: .seconds(60)),
            generator: SeededRandomNumberGenerator(seed: 5)
        )
        let outcome = try await driver.drive(handle)
        XCTAssertEqual(outcome.status.state, .completed)

        let pollers = await server.instancesPollingTask[handle.id] ?? []
        XCTAssertGreaterThanOrEqual(
            pollers.count, 2,
            "the task must survive being polled by instances that never saw it start"
        )
        let instanceLog = await server.instanceLog
        XCTAssertEqual(Set(instanceLog).count, SimulatedMCPServer.instanceCount)
    }

    func testToolCatalogIsServedFromTheTTLCacheOnTheSecondCall() async throws {
        let (client, server) = makeClient(scenario: .init(toolCatalogTTLMilliseconds: 60_000, toolCatalogScope: .principal))
        _ = try await client.discover()

        let first = try await client.listTools()
        XCTAssertFalse(first.servedFromCache)
        XCTAssertEqual(first.tools.map(\.name), ["deploy", "echo", "index-corpus"], "deterministic order")

        let second = try await client.listTools()
        XCTAssertTrue(second.servedFromCache)

        let handled = await server.requestLog
        XCTAssertEqual(handled.filter { $0 == "tools/list" }.count, 1, "the cached call must not hit the wire")
    }

    func testANonCacheableCatalogIsRefetchedEveryTime() async throws {
        let (client, server) = makeClient(scenario: .init(toolCatalogTTLMilliseconds: 0, toolCatalogScope: .ephemeral))
        _ = try await client.discover()
        _ = try await client.listTools()
        _ = try await client.listTools()
        let handled = await server.requestLog
        XCTAssertEqual(handled.filter { $0 == "tools/list" }.count, 2)
    }

    func testEchoCompletesInOneRoundTrip() async throws {
        let (client, _) = makeClient()
        _ = try await client.discover()
        let resolution = try await client.callTool(
            name: "echo", arguments: ["text": .string("hello")],
            responder: ScriptedInputResponder(answers: [:])
        )
        XCTAssertEqual(resolution.roundsUsed, 1)
        guard case .result(let value) = resolution.outcome else { return XCTFail("expected a result") }
        XCTAssertEqual(value["content"]?[0]?["text"]?.stringValue, "echo: hello")
    }

    func testMRTRDeployTakesThreeRoundsAndEndsInATask() async throws {
        let (client, _) = makeClient()
        _ = try await client.discover()
        let resolution = try await client.callTool(
            name: "deploy",
            arguments: [:],
            responder: ScriptedInputResponder(answers: [
                "environment": .string("staging"),
                "confirmation": .string("staging"),
            ])
        )
        XCTAssertEqual(resolution.roundsUsed, 3)
        XCTAssertEqual(resolution.collectedInputs.keys.sorted(), ["confirmation", "environment"])
        guard case .task = resolution.outcome else { return XCTFail("expected a task handle") }
    }

    func testANonProgressingServerIsDetectedEndToEnd() async throws {
        let (client, _) = makeClient(scenario: .init(mrtrRepeatsAnsweredQuestions: true))
        _ = try await client.discover()
        do {
            _ = try await client.callTool(
                name: "deploy", arguments: [:],
                responder: ScriptedInputResponder(answers: ["environment": .string("staging")])
            )
            XCTFail("expected a non-progress failure")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .mrtrServerDidNotProgress(requested: ["environment"]))
        }
    }

    func testLongRunningTaskIsDrivenToCompletionThroughReorderedPolls() async throws {
        let clock = VirtualMCPClock()
        let (client, _) = makeClient(
            scenario: .init(replayStalePollEvery: 2, pollIntervalHintMilliseconds: 1, taskStepsToCompletion: 4),
            clock: clock
        )
        _ = try await client.discover()
        let resolution = try await client.callTool(
            name: "index-corpus", arguments: [:],
            responder: ScriptedInputResponder(answers: [:])
        )
        guard case .task(let handle) = resolution.outcome else { return XCTFail("expected a task") }

        let driver = await client.makeTaskDriver(
            backoff: PollBackoffPolicy(base: .milliseconds(50), maximum: .milliseconds(500)),
            budget: PollBudget(maxAttempts: 40, deadline: .seconds(60)),
            generator: SeededRandomNumberGenerator(seed: 11)
        )
        let outcome = try await driver.drive(handle)

        XCTAssertEqual(outcome.status.state, .completed)
        XCTAssertTrue(outcome.transitions.contains { if case .ignoredStale = $0 { return true }; return false },
                      "the reordered polls must have been observed and discarded")
        // Every recorded sleep respected the clamp despite the server asking for 1 ms.
        for sleep in clock.recordedSleeps {
            XCTAssertGreaterThanOrEqual(sleep, .milliseconds(50))
            XCTAssertLessThanOrEqual(sleep, .milliseconds(500))
        }
    }

    /// A client that skipped discovery has no negotiated tasks extension, so a task call is
    /// a typed error rather than a confusing server-side 404.
    func testTaskCallsWithoutNegotiationAreRefusedWithATypedError() async {
        let (client, _) = makeClient()
        do {
            _ = try await client.taskStatus(MCPTaskHandle(id: "t1"))
            XCTFail("expected extensionNotNegotiated")
        } catch {
            XCTAssertEqual(
                error as? MCPClientError,
                .extensionNotNegotiated("io.modelcontextprotocol/tasks")
            )
        }
    }

    /// Discovery is optional under the stateless core, so skipping it must not break the
    /// client — it costs extension features, not the ability to call tools.
    func testToolsCanBeCalledWithoutDiscovery() async throws {
        let (client, _) = makeClient()
        let listing = try await client.listTools()
        XCTAssertEqual(listing.tools.count, 3)
        let resolution = try await client.callTool(
            name: "echo", arguments: ["text": .string("no handshake")],
            responder: ScriptedInputResponder(answers: [:])
        )
        guard case .result = resolution.outcome else { return XCTFail("expected a result") }
    }

    func testAServerStillSpeakingTheStatefulCoreIsRefusedRatherThanHalfSpoken() async {
        let (client, _) = makeClient(scenario: .init(protocolVersion: .v2025_11_25))
        do {
            _ = try await client.discover()
            XCTFail("expected the stateful core to be refused")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .serverRequiresStatefulCore(.v2025_11_25))
        }
    }

    func testUnknownExtensionsAdvertisedByTheServerAreIgnoredNotFatal() async throws {
        guard let exotic = ExtensionIdentifier("com.vendor.private/thing") else { return XCTFail("fixture") }
        let (client, _) = makeClient(scenario: .init(advertisedExtensions: [
            .tasks: [ExtensionVersion(major: 1, minor: 0)],
            exotic: [ExtensionVersion(major: 9, minor: 9)],
        ]))
        let report = try await client.discover()
        XCTAssertTrue(report.isAgreed(.tasks))
        XCTAssertFalse(report.isAgreed(exotic), "we never offered it, so it is simply not ours")
    }

    // MARK: - Error paths
    //
    // These exist because an earlier test named
    // `testUnknownMethodSurfacesTheServersJSONRPCError` asserted the opposite of its name —
    // it checked that the call was refused *before* reaching the wire — leaving four
    // `MCPClientError` cases with no coverage at all.

    func testAJSONRPCErrorObjectFromTheServerSurfacesAsServerError() async throws {
        let (client, _) = makeClient()
        _ = try await client.discover()
        do {
            _ = try await client.callRawForTesting(method: "no/such/method")
            XCTFail("expected a server error")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .serverError(code: -32601, message: "method not found: no/such/method"))
        }
    }

    func testANonSuccessHTTPStatusSurfacesAsHTTPStatus() async {
        // A persistent 401 with no refresher in front of it is a plain non-2xx response.
        let (client, _) = makeClient(scenario: .init(unauthorizedRequestBudget: 5))
        do {
            _ = try await client.discover()
            XCTFail("expected an HTTP status error")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .httpStatus(401))
        }
    }

    /// Under a stateless transport, responses come back from arbitrary instances — "the
    /// reply I got is for the request I sent" is load-bearing, not a formality.
    func testAMismatchedResponseIDIsRejected() async {
        struct WrongIDTransport: MCPTransport {
            func send(_ request: HTTPRequestEnvelope) async throws -> HTTPResponseEnvelope {
                HTTPResponseEnvelope(
                    status: 200,
                    body: Data(#"{"jsonrpc":"2.0","id":9999,"result":{}}"#.utf8)
                )
            }
        }
        let client = MCPStatelessClient(transport: WrongIDTransport())
        do {
            _ = try await client.discover()
            XCTFail("expected a response-id mismatch")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .responseIDMismatch(sent: "1", received: "9999"))
        }
    }

    func testAnUnparseableProtocolVersionFromTheServerIsRejected() async {
        struct BadVersionTransport: MCPTransport {
            func send(_ request: HTTPRequestEnvelope) async throws -> HTTPResponseEnvelope {
                HTTPResponseEnvelope(
                    status: 200,
                    body: Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"tomorrow"}}"#.utf8)
                )
            }
        }
        let client = MCPStatelessClient(transport: BadVersionTransport())
        do {
            _ = try await client.discover()
            XCTFail("expected an unsupported protocol version")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .unsupportedProtocolVersion("tomorrow"))
        }
    }

    func testRequestCounterMatchesWhatTheServerActuallySaw() async throws {
        let (client, server) = makeClient()
        _ = try await client.discover()
        _ = try await client.listTools()
        let sent = await client.requestsSent
        let handled = await server.handledRequestCount
        XCTAssertEqual(sent, handled)
    }
}
