import XCTest
@testable import MCPStatelessClient
@testable import MCPStatelessClientHarness

final class ExtensionNegotiationTests: XCTestCase {

    func testWellKnownIdentifiersParse() {
        // Guards the force-unwrapped constants in ExtensionIdentifier.
        XCTAssertEqual(ExtensionIdentifier.tasks.description, "io.modelcontextprotocol/tasks")
        XCTAssertEqual(ExtensionIdentifier.apps.description, "io.modelcontextprotocol/apps")
        XCTAssertEqual(
            ExtensionIdentifier.enterpriseManagedAuthorization.description,
            "io.modelcontextprotocol/enterprise-managed-authorization"
        )
    }

    func testIdentifierValidationRejectsMalformedInput() {
        XCTAssertNil(ExtensionIdentifier(""))
        XCTAssertNil(ExtensionIdentifier("tasks"))                         // no namespace
        XCTAssertNil(ExtensionIdentifier("io/tasks"))                      // single-label namespace
        XCTAssertNil(ExtensionIdentifier("io.mcp/tasks/extra"))            // two slashes
        XCTAssertNil(ExtensionIdentifier("io..mcp/tasks"))                 // empty label
        XCTAssertNil(ExtensionIdentifier("IO.MCP/tasks"))                  // uppercase
        XCTAssertNil(ExtensionIdentifier("1io.mcp/tasks"))                 // leading digit
        XCTAssertNil(ExtensionIdentifier("io.mcp-/tasks"))                 // trailing hyphen
        XCTAssertNil(ExtensionIdentifier("io.mcp/"))                       // empty name
        XCTAssertNil(ExtensionIdentifier("io.mcp/9tasks"))                 // name leading digit
        XCTAssertNotNil(ExtensionIdentifier("io.mcp/tasks_v2"))
        XCTAssertNotNil(ExtensionIdentifier("com.example.sub/my-thing"))
    }

    func testVersionParsingIsStrict() {
        XCTAssertEqual(ExtensionVersion("1.2"), ExtensionVersion(major: 1, minor: 2))
        XCTAssertNil(ExtensionVersion("1"))
        XCTAssertNil(ExtensionVersion("1.2.3"))
        XCTAssertNil(ExtensionVersion("-1.0"))
        XCTAssertNil(ExtensionVersion("x.y"))
        XCTAssertNil(ExtensionVersion(""))
    }

    private let v1 = ExtensionVersion(major: 1, minor: 0)
    private let v1_1 = ExtensionVersion(major: 1, minor: 1)
    private let v2 = ExtensionVersion(major: 2, minor: 0)

    func testHighestOverlappingVersionWins() throws {
        let report = try ExtensionNegotiator.negotiate(
            offers: [.init(identifier: .tasks, supportedVersions: [v1, v1_1])],
            advertised: [.init(identifier: .tasks, versions: [v1, v1_1, v2])]
        )
        XCTAssertEqual(report.version(of: .tasks), v1_1)
    }

    /// The rejected alternative, made explicit: no implicit cross-major compatibility.
    func testNoOverlapIsDeclinedRatherThanFudgedAcrossAMajorBoundary() throws {
        let report = try ExtensionNegotiator.negotiate(
            offers: [.init(identifier: .tasks, supportedVersions: [v1], requirement: .optional)],
            advertised: [.init(identifier: .tasks, versions: [v2])],
            policy: .lenient
        )
        XCTAssertFalse(report.isAgreed(.tasks))
        guard let decline = report.declined.first, report.declined.count == 1 else {
            return XCTFail("expected exactly one decline, got \(report.declined.count)")
        }
        guard case .noOverlappingVersion(let client, let server) = decline.reason else {
            return XCTFail("expected a version-overlap decline, got \(decline.reason)")
        }
        XCTAssertEqual(client, [v1])
        XCTAssertEqual(server, [v2])
    }

    func testUnadvertisedExtensionIsDeclinedWithAReason() throws {
        let report = try ExtensionNegotiator.negotiate(
            offers: [.init(identifier: .apps, supportedVersions: [v1])],
            advertised: [],
            policy: .lenient
        )
        XCTAssertEqual(report.declined.first?.reason, .notAdvertisedByServer)
    }

    func testStrictPolicyFailsWhenARequiredExtensionIsMissing() {
        XCTAssertThrowsError(try ExtensionNegotiator.negotiate(
            offers: [.init(identifier: .tasks, supportedVersions: [v1], requirement: .required)],
            advertised: [],
            policy: .strict
        )) { error in
            XCTAssertEqual(
                error as? MCPClientError,
                .requiredExtensionUnavailable(["io.modelcontextprotocol/tasks"])
            )
        }
    }

    func testLenientPolicyReportsTheGapInsteadOfThrowing() throws {
        let report = try ExtensionNegotiator.negotiate(
            offers: [.init(identifier: .tasks, supportedVersions: [v1], requirement: .required)],
            advertised: [],
            policy: .lenient
        )
        XCTAssertEqual(report.unsatisfiedRequired, [.tasks])
    }

    func testDuplicateOffersFailLoudlyRatherThanLastWinsSilently() {
        XCTAssertThrowsError(try ExtensionNegotiator.negotiate(
            offers: [
                .init(identifier: .tasks, supportedVersions: [v1]),
                .init(identifier: .tasks, supportedVersions: [v2]),
            ],
            advertised: [.init(identifier: .tasks, versions: [v1, v2])]
        )) { error in
            XCTAssertEqual(
                error as? MCPClientError,
                .duplicateExtensionOffer("io.modelcontextprotocol/tasks")
            )
        }
    }

    func testEmptyInputsProduceAnEmptyReportRatherThanFailing() throws {
        let report = try ExtensionNegotiator.negotiate(offers: [], advertised: [])
        XCTAssertTrue(report.agreed.isEmpty)
        XCTAssertTrue(report.declined.isEmpty)
        XCTAssertTrue(report.unsatisfiedRequired.isEmpty)
    }

    func testAdvertisementWithNoVersionsIsDeclinedNotCrashed() throws {
        let report = try ExtensionNegotiator.negotiate(
            offers: [.init(identifier: .tasks, supportedVersions: [v1])],
            advertised: [.init(identifier: .tasks, versions: [])],
            policy: .lenient
        )
        XCTAssertFalse(report.isAgreed(.tasks))
    }

    func testReportOrderingIsDeterministicRegardlessOfInputOrder() throws {
        let offers: [ExtensionOffer] = [
            .init(identifier: .tasks, supportedVersions: [v1]),
            .init(identifier: .apps, supportedVersions: [v1]),
            .init(identifier: .enterpriseManagedAuthorization, supportedVersions: [v1]),
        ]
        let first = try ExtensionNegotiator.negotiate(offers: offers, advertised: [], policy: .lenient)
        let second = try ExtensionNegotiator.negotiate(offers: offers.reversed(), advertised: [], policy: .lenient)
        XCTAssertEqual(first.declined.map(\.identifier), second.declined.map(\.identifier))
        XCTAssertEqual(first.declined.map(\.identifier), [.apps, .enterpriseManagedAuthorization, .tasks])
    }
}
