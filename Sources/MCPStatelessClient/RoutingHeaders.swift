import Foundation

/// Construction and validation of the 2026-07-28 routing headers.
///
/// The 2026-07-28 revision requires `Mcp-Method` and `Mcp-Name` on every Streamable HTTP
/// request. The release notes give two reasons: operationally, "your gateway, rate
/// limiter, or WAF can route and *meter* on those headers instead of parsing JSON bodies"
/// — and, in the summary bullet, that gateways "can route and *authorize* on headers
/// directly."
///
/// Read the second one as a threat model and a duty falls out of it. If the gateway
/// authorizes on the header and the server executes the body, then any client that can
/// emit `Mcp-Name: search` alongside `"name":"delete_everything"` has just walked an
/// unauthorized call straight through the policy layer. The gateway is not being
/// careless; it is doing exactly what the spec invites, and the mismatch is invisible to
/// it by construction.
///
/// A client library is the cheapest place to close that gap, because it is the only
/// component that sees the header and the body at the same time. So this type refuses to
/// produce a request whose headers disagree with its own body — the desync is treated as
/// a programming error to be caught in development, not a runtime condition to report.
public enum MCPRoutingHeaders {
    public static let protocolVersion = "MCP-Protocol-Version"
    public static let method = "Mcp-Method"
    public static let name = "Mcp-Name"
    public static let idempotencyKey = "Idempotency-Key"

    /// Builds the routing headers for a request. The header values are derived *from* the
    /// body rather than passed in alongside it, so the two cannot drift apart at the call
    /// site in the first place. `validate(headers:against:)` then re-checks the invariant
    /// at the transport boundary, which is where a decorator could still have broken it.
    public static func headers(
        for request: JSONRPCRequest,
        protocolVersion version: MCPProtocolVersion
    ) -> [String: String] {
        var headers = [
            protocolVersion: version.description,
            method: request.method,
            "Content-Type": "application/json",
        ]
        if let routedName = request.routedName {
            headers[name] = routedName
        }
        return headers
    }

    /// Enforces that what the gateway will authorize on is what the server will execute.
    public static func validate(headers: [String: String], against request: JSONRPCRequest) throws {
        guard let versionHeader = headers[protocolVersion], !versionHeader.isEmpty else {
            throw MCPClientError.missingRoutingHeader(protocolVersion)
        }
        guard let methodHeader = headers[method] else {
            throw MCPClientError.missingRoutingHeader(self.method)
        }
        guard methodHeader == request.method else {
            throw MCPClientError.routingHeaderDisagreesWithBody(
                header: self.method, headerValue: methodHeader, bodyValue: request.method
            )
        }
        switch (headers[name], request.routedName) {
        case (nil, nil):
            break
        case (let headerValue?, let bodyValue?) where headerValue == bodyValue:
            break
        case (let headerValue?, let bodyValue?):
            throw MCPClientError.routingHeaderDisagreesWithBody(
                header: name, headerValue: headerValue, bodyValue: bodyValue
            )
        case (let headerValue?, nil):
            throw MCPClientError.routingHeaderDisagreesWithBody(
                header: name, headerValue: headerValue, bodyValue: "<absent>"
            )
        case (nil, let bodyValue?):
            _ = bodyValue
            throw MCPClientError.missingRoutingHeader(name)
        }
    }
}
