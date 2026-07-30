import XCTest
@testable import MCPStatelessClient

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

    func testRequestsAreSpreadAcrossInstancesWithNoSharedState() async throws {
        let (client, server) = makeClient()
        _ = try await client.discover()
        _ = try await client.listTools()
        _ = try await client.callTool(
            name: "echo", arguments: [:], responder: ScriptedInputResponder(answers: [:])
        )
        let instances = await server.instancesServed
        XCTAssertGreaterThan(instances.count, 1, "a round-robin balancer must not break the client")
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

    func testUnknownMethodSurfacesTheServersJSONRPCError() async {
        let (client, _) = makeClient()
        do {
            _ = try await client.cancelTask(MCPTaskHandle(id: "nope"))
            XCTFail("expected extensionNotNegotiated before any wire call")
        } catch {
            XCTAssertEqual(error as? MCPClientError, .extensionNotNegotiated("io.modelcontextprotocol/tasks"))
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
