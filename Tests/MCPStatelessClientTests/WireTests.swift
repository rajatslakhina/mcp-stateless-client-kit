import XCTest
@testable import MCPStatelessClient
@testable import MCPStatelessClientHarness

final class WireTests: XCTestCase {

    // MARK: - JSONValue

    func testDeeplyNestedJSONIsRejectedRatherThanOverflowingTheStack() throws {
        // 500 levels of nesting. Without the depth guard the recursive decoder faults;
        // with it, we get an ordinary Swift error.
        let depth = 500
        let payload = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        XCTAssertThrowsError(try JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8)))
    }

    func testNestingAtOrBelowTheLimitStillDecodes() throws {
        let depth = 20
        let payload = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        XCTAssertNoThrow(try JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8)))
    }

    /// The limit that actually guards against a stack overflow, asserted at the exact
    /// boundary rather than somewhere comfortably either side of it.
    func testDecodingDepthBoundaryIsExact() throws {
        func nested(_ depth: Int) -> Data {
            Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8)
        }
        // `codingPath.count` is one less than the nesting level, so the last accepted
        // nesting is `limit + 1` and `limit + 2` is the first rejected one. Asserting the
        // adjacent pair is the point; a comfortable gap either side would prove nothing.
        let limit = JSONValue.maximumDecodingDepth
        XCTAssertNoThrow(try JSONDecoder().decode(JSONValue.self, from: nested(limit + 1)))
        XCTAssertThrowsError(try JSONDecoder().decode(JSONValue.self, from: nested(limit + 2)))
    }

    /// Guards the two force-unwrapped `MCPProtocolVersion` constants: if either literal
    /// were mistyped, these are `nil` and the constants would trap at first use.
    func testWellKnownProtocolVersionLiteralsParse() {
        XCTAssertNotNil(MCPProtocolVersion("2026-07-28"))
        XCTAssertNotNil(MCPProtocolVersion("2025-11-25"))
        XCTAssertEqual(MCPProtocolVersion.v2026_07_28.description, "2026-07-28")
        XCTAssertEqual(MCPProtocolVersion.v2025_11_25.description, "2025-11-25")
    }

    func testSubscriptsAreBoundsCheckedAndTypeSafe() {
        let array = JSONValue.array([.int(1), .int(2)])
        XCTAssertEqual(array[0]?.intValue, 1)
        XCTAssertNil(array[2])            // past the end
        XCTAssertNil(array[-1])           // negative
        XCTAssertNil(array["key"])        // wrong kind entirely
        XCTAssertNil(JSONValue.null[0])
        XCTAssertNil(JSONValue.string("x")["k"])
    }

    func testEmptyContainersDoNotTrap() {
        XCTAssertNil(JSONValue.array([])[0])
        XCTAssertNil(JSONValue.object([:])["missing"])
    }

    func testLargeIntegersRoundTripWithoutPrecisionLoss() throws {
        let big = 9_007_199_254_740_993  // 2^53 + 1: not representable as a Double
        let data = try JSONEncoder().encode(JSONValue.int(big))
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(decoded.intValue, big)
    }

    func testIntValueRejectsNonFiniteAndOutOfRangeDoubles() {
        XCTAssertNil(JSONValue.double(.nan).intValue)
        XCTAssertNil(JSONValue.double(.infinity).intValue)
        XCTAssertNil(JSONValue.double(1e300).intValue)
        XCTAssertEqual(JSONValue.double(3.0).intValue, 3)
        // Fractional values are rejected, not rounded. The earlier implementation rounded
        // first, so `2.9` was accepted as `3` — turning a malformed sequence number into a
        // plausible one, which is strictly worse than rejecting it.
        XCTAssertNil(JSONValue.double(3.7).intValue)
        XCTAssertNil(JSONValue.double(2.9).intValue)
        XCTAssertNil(JSONValue.double(-0.5).intValue)
    }

    // MARK: - Protocol version

    func testProtocolVersionParsingIsStrict() {
        XCTAssertNotNil(MCPProtocolVersion("2026-07-28"))
        XCTAssertNil(MCPProtocolVersion(""))
        XCTAssertNil(MCPProtocolVersion("2026-07"))
        XCTAssertNil(MCPProtocolVersion("2026-7-28"))
        XCTAssertNil(MCPProtocolVersion("2026-13-01"))
        XCTAssertNil(MCPProtocolVersion("2026-07-32"))
        XCTAssertNil(MCPProtocolVersion("----------"))
        XCTAssertNil(MCPProtocolVersion("garbage"))
    }

    func testProtocolVersionOrdersByDateAndKnowsAboutTheStatelessCore() {
        XCTAssertLessThan(MCPProtocolVersion.v2025_11_25, MCPProtocolVersion.v2026_07_28)
        XCTAssertTrue(MCPProtocolVersion.v2026_07_28.usesStatelessCore)
        XCTAssertFalse(MCPProtocolVersion.v2025_11_25.usesStatelessCore)
    }

    // MARK: - JSON-RPC

    private func response(_ json: String) throws -> JSONRPCResponse {
        try JSONRPCResponse(decoding: Data(json.utf8))
    }

    func testResponseWithNeitherResultNorErrorIsRejected() {
        XCTAssertThrowsError(try response(#"{"jsonrpc":"2.0","id":1}"#)) { error in
            XCTAssertEqual(error as? MCPClientError, .responseIsNeitherResultNorError)
        }
    }

    func testResponseWithBothResultAndErrorIsRejected() {
        let json = #"{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":-1,"message":"x"}}"#
        XCTAssertThrowsError(try response(json)) { error in
            XCTAssertEqual(error as? MCPClientError, .responseIsBothResultAndError)
        }
    }

    func testResponseWithWrongJSONRPCVersionIsRejected() {
        XCTAssertThrowsError(try response(#"{"jsonrpc":"1.0","id":1,"result":{}}"#)) { error in
            XCTAssertEqual(error as? MCPClientError, .unexpectedJSONRPCVersion("1.0"))
        }
    }

    func testGarbageBodyProducesATypedErrorNotACrash() {
        for body in ["not json at all", "", "{", "null"] {
            XCTAssertThrowsError(try JSONRPCResponse(decoding: Data(body.utf8))) { error in
                guard case .malformedResponseBody = (error as? MCPClientError) else {
                    return XCTFail("expected .malformedResponseBody for \(body.debugDescription), got \(error)")
                }
            }
        }
    }

    func testWellFormedResultDecodes() throws {
        let decoded = try response(#"{"jsonrpc":"2.0","id":"abc","result":{"ok":true}}"#)
        XCTAssertEqual(decoded.id, .string("abc"))
        XCTAssertEqual(decoded.result?["ok"], .bool(true))
    }

    // MARK: - Routing headers

    private func request(method: String, name: String?) -> JSONRPCRequest {
        var params: [String: JSONValue] = [:]
        if let name { params["name"] = .string(name) }
        return JSONRPCRequest(id: .number(1), method: method, params: .object(params))
    }

    func testHeadersAreDerivedFromTheBody() {
        let call = request(method: "tools/call", name: "search")
        let headers = MCPRoutingHeaders.headers(for: call, protocolVersion: .v2026_07_28)
        XCTAssertEqual(headers[MCPRoutingHeaders.method], "tools/call")
        XCTAssertEqual(headers[MCPRoutingHeaders.name], "search")
        XCTAssertEqual(headers[MCPRoutingHeaders.protocolVersion], "2026-07-28")
        XCTAssertNoThrow(try MCPRoutingHeaders.validate(headers: headers, against: call))
    }

    /// The gateway authorizes on `Mcp-Name`; the server executes `params.name`. A client
    /// that lets those disagree can walk an unauthorized call through the policy layer.
    func testHeaderNameDisagreeingWithBodyNameIsRefused() {
        let call = request(method: "tools/call", name: "delete_everything")
        var headers = MCPRoutingHeaders.headers(for: call, protocolVersion: .v2026_07_28)
        headers[MCPRoutingHeaders.name] = "search"
        XCTAssertThrowsError(try MCPRoutingHeaders.validate(headers: headers, against: call)) { error in
            XCTAssertEqual(error as? MCPClientError, .routingHeaderDisagreesWithBody(
                header: MCPRoutingHeaders.name, headerValue: "search", bodyValue: "delete_everything"
            ))
        }
    }

    func testHeaderMethodDisagreeingWithBodyMethodIsRefused() {
        let call = request(method: "tools/call", name: nil)
        var headers = MCPRoutingHeaders.headers(for: call, protocolVersion: .v2026_07_28)
        headers[MCPRoutingHeaders.method] = "tools/list"
        XCTAssertThrowsError(try MCPRoutingHeaders.validate(headers: headers, against: call))
    }

    func testMissingRoutingHeadersAreRefused() {
        let call = request(method: "tools/list", name: nil)
        XCTAssertThrowsError(try MCPRoutingHeaders.validate(headers: [:], against: call))
        XCTAssertThrowsError(try MCPRoutingHeaders.validate(
            headers: [MCPRoutingHeaders.protocolVersion: "2026-07-28"], against: call
        ))
    }

    func testNameHeaderPresentWithoutBodyNameIsRefused() {
        let call = request(method: "tools/list", name: nil)
        var headers = MCPRoutingHeaders.headers(for: call, protocolVersion: .v2026_07_28)
        headers[MCPRoutingHeaders.name] = "sneaky"
        XCTAssertThrowsError(try MCPRoutingHeaders.validate(headers: headers, against: call))
    }

    // MARK: - _meta

    func testMetaSerialisesDeterministically() {
        let a = MCPMeta(clientName: "c", clientVersion: "1", activeExtensions: ["b/x", "a/y"])
        let b = MCPMeta(clientName: "c", clientVersion: "1", activeExtensions: ["a/y", "b/x"])
        XCTAssertEqual(a.jsonValue, b.jsonValue)
    }
}
