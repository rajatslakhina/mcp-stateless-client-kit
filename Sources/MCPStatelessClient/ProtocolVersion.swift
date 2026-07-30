import Foundation

/// An MCP protocol version, which the specification models as a release date rather than
/// a semantic version.
///
/// Parsing is strict and failable. A version string arrives from a remote server, so
/// "trust it and split on dashes" is how you get an index-out-of-range crash in a client
/// that is otherwise fine.
public struct MCPProtocolVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    public init?(_ raw: String) {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day)
        else { return nil }
        self.year = year
        self.month = month
        self.day = day
    }

    public var description: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    /// The stateless-core revision this client implements.
    public static let v2026_07_28 = MCPProtocolVersion("2026-07-28")!  // safe: `WireTests.testWellKnownProtocolVersionLiteralsParse` proves this literal parses
    /// The last stateful revision, retained only so a client can recognise and refuse it.
    public static let v2025_11_25 = MCPProtocolVersion("2025-11-25")!  // safe: `WireTests.testWellKnownProtocolVersionLiteralsParse` proves this literal parses

    /// The revision at which `initialize`/`initialized` and `Mcp-Session-Id` were retired.
    /// Anything older speaks a fundamentally different lifecycle and is not merely "older".
    public static let statelessCoreIntroduced = v2026_07_28

    public var usesStatelessCore: Bool { self >= Self.statelessCoreIntroduced }
}
