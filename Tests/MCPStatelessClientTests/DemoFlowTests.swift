import XCTest
@testable import MCPStatelessClient
@testable import MCPStatelessClientHarness

/// The demo's orchestration is tested here rather than trusted, because the SwiftUI layer
/// it drives cannot be compiled on this platform. What is left in the view is layout.
final class DemoFlowTests: XCTestCase {

    private func makeFlow(
        scenario: SimulatedMCPServer.Scenario = .demo
    ) -> (flow: DemoFlow, transcript: TranscriptBuffer, server: SimulatedMCPServer) {
        let transcript = TranscriptBuffer()
        let server = SimulatedMCPServer(scenario: scenario)
        let client = MCPStatelessClient(
            transport: server,
            configuration: MCPClientConfiguration(clientName: "MCPStatelessDemo", negotiationPolicy: .lenient),
            clock: VirtualMCPClock(),
            principal: PrincipalFingerprint(hashing: "demo")
        )
        let flow = DemoFlow(client: client, emit: transcript.emit)
        return (flow, transcript, server)
    }

    func testDiscoveryNarratesTheNegotiatedExtensions() async {
        let (flow, transcript, _) = makeFlow()
        let report = await flow.discover()
        XCTAssertTrue(report.isAgreed(.tasks))
        let texts = transcript.entries.map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("agreed: io.modelcontextprotocol/tasks") })
    }

    func testSecondListToolsIsNarratedAsACacheHit() async {
        let (flow, transcript, _) = makeFlow()
        await flow.discover()
        _ = await flow.listTools()
        _ = await flow.listTools()
        let texts = transcript.entries.map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("served from the TTL cache") })
    }

    func testEchoNarratesTheServerResponse() async {
        let (flow, transcript, _) = makeFlow()
        await flow.discover()
        await flow.echo(text: "ping")
        let texts = transcript.entries.map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("echo → echo: ping") })
    }

    func testDeployNarratesEveryMRTRRoundAndThenDrivesTheTask() async {
        let (flow, transcript, _) = makeFlow()
        await flow.discover()
        await flow.deploy(answers: [
            "environment": .string("staging"),
            "confirmation": .string("staging"),
        ])
        let texts = transcript.entries.map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("server asked for 'environment'") })
        XCTAssertTrue(texts.contains { $0.contains("server asked for 'confirmation'") })
        XCTAssertTrue(texts.contains { $0.contains("MRTR resolved in 3 round(s)") })
        XCTAssertTrue(texts.contains { $0.contains("terminal: completed") })
    }

    /// The adversarial scenario exists so the demo *shows* a discarded poll. If that stops
    /// happening, the demo silently stops demonstrating its most interesting property.
    func testTheDemoScenarioActuallyProducesADiscardedOutOfOrderPoll() async {
        let (flow, transcript, _) = makeFlow()
        await flow.discover()
        await flow.longRunningTask()
        let texts = transcript.entries.map(\.text)
        XCTAssertTrue(
            texts.contains { $0.contains("discarded an out-of-order poll") },
            "the demo must visibly discard a reordered poll"
        )
        XCTAssertTrue(texts.contains { $0.contains("task finished in") })
    }

    /// A failing step must be narrated, not thrown into the void — the UI has no `catch`.
    func testAFailureIsNarratedRatherThanThrown() async {
        let (flow, transcript, _) = makeFlow(scenario: .init(mrtrRepeatsAnsweredQuestions: true))
        await flow.discover()
        await flow.deploy(answers: ["environment": .string("staging")])
        let failed = transcript.entries.contains { $0.kind == .failure }
        XCTAssertTrue(failed)
        let texts = transcript.entries.map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("mrtrServerDidNotProgress") })
    }

    func testDiscoveryFailureAgainstAStatefulServerIsNarratedAndReturnsAnEmptyReport() async {
        let (flow, transcript, _) = makeFlow(scenario: .init(protocolVersion: .v2025_11_25))
        let report = await flow.discover()
        XCTAssertEqual(report, .empty)
        let failed = transcript.entries.contains { $0.kind == .failure }
        XCTAssertTrue(failed)
    }

    func testProgressValuesEmittedAreAlwaysInsideZeroToOne() async {
        let (flow, transcript, _) = makeFlow()
        await flow.discover()
        await flow.longRunningTask()
        let values = transcript.entries.compactMap(\.progress)
        // Without this, the test still passes if progress emission regresses to always-nil.
        XCTAssertFalse(values.isEmpty, "the flow must actually emit progress")
        for progress in values {
            XCTAssertTrue(progress.isFinite)
            XCTAssertGreaterThanOrEqual(progress, 0)
            XCTAssertLessThanOrEqual(progress, 1)
        }
    }

    /// Runs the exact sequence the demo app's buttons run and prints the transcript.
    ///
    /// This doubles as documentation: the transcript pasted into the demo repo's README is
    /// this test's output, so the README cannot drift from what the code actually does.
    func testFullDemoTranscriptIsProducedInOrder() async {
        let (flow, transcript, _) = makeFlow()
        await flow.discover()
        _ = await flow.listTools()
        _ = await flow.listTools()
        await flow.echo()
        await flow.deploy(answers: [
            "environment": .string("staging"),
            "confirmation": .string("staging"),
        ])

        let entries = transcript.entries
        XCTAssertFalse(entries.isEmpty)
        print("----- BEGIN DEMO TRANSCRIPT -----")
        for entry in entries {
            print("[\(entry.kind.rawValue)] \(entry.text)")
        }
        print("----- END DEMO TRANSCRIPT -----")

        // Ordering is part of the contract: discovery is narrated before the tool call it
        // enables, and the MRTR rounds are narrated before the task they produce.
        let texts = entries.map(\.text)
        guard let negotiated = texts.firstIndex(where: { $0.contains("agreed:") }),
              let mrtr = texts.firstIndex(where: { $0.contains("MRTR resolved") }),
              let terminal = texts.firstIndex(where: { $0.contains("terminal: completed") })
        else { return XCTFail("transcript is missing a required milestone") }
        XCTAssertLessThan(negotiated, mrtr)
        XCTAssertLessThan(mrtr, terminal)
    }

    /// The transcript order is now a property, not a hope. The earlier version emitted via
    /// unstructured `Task`s, which reorder — and it produced a shuffled transcript that
    /// showed a discarded poll one line before it happened.
    func testTranscriptOrderMatchesTheServersActualPollSequence() async {
        let (flow, transcript, _) = makeFlow()
        await flow.discover()
        await flow.longRunningTask()

        let kinds = transcript.entries.map(\.text)
        guard let accepted = kinds.firstIndex(where: { $0.contains("accepted —") }) else {
            return XCTFail("no task acceptance line")
        }
        let afterAcceptance = Array(kinds.dropFirst(accepted + 1))
        // `.demo` replays a stale snapshot on every third poll, so the first discard can
        // only be the third poll: advance, advance, discard.
        let shape = afterAcceptance.prefix(3).map { line -> String in
            if line.contains("discarded an out-of-order poll") { return "stale" }
            if line.contains("→") { return "advance" }
            return "other"
        }
        XCTAssertEqual(Array(shape), ["advance", "advance", "stale"])
    }
}
