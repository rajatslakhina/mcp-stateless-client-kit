import Foundation

/// A reverse-DNS extension identifier, e.g. `io.modelcontextprotocol/tasks`.
///
/// The 2026-07-28 revision replaced informal convention with a governed extension system,
/// which means identifiers are now load-bearing: they decide whether a capability is
/// available at all. Parsing is therefore strict and failable rather than "split on the
/// slash and hope" — an identifier is attacker-influenced input that ends up as a
/// dictionary key and a `_meta` value.
public struct ExtensionIdentifier: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let namespace: String
    public let name: String

    public init?(_ raw: String) {
        let halves = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        let namespace = String(halves[0])
        let name = String(halves[1])
        guard Self.isValidNamespace(namespace), Self.isValidName(name) else { return nil }
        self.namespace = namespace
        self.name = name
    }

    private static func isValidNamespace(_ value: String) -> Bool {
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        // Reverse-DNS means at least two labels; a bare `tasks` namespace is not a namespace.
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy(isValidLabel)
    }

    private static func isValidLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty, label.count <= 63 else { return false }
        guard let first = label.first, let last = label.last else { return false }
        guard first.isLowercaseASCIILetter, last != "-" else { return false }
        return label.allSatisfy { $0.isLowercaseASCIILetter || $0.isASCIIDigit || $0 == "-" }
    }

    private static func isValidName(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128 else { return false }
        guard let first = value.first, first.isLowercaseASCIILetter else { return false }
        return value.allSatisfy { $0.isLowercaseASCIILetter || $0.isASCIIDigit || $0 == "-" || $0 == "_" }
    }

    public var description: String { "\(namespace)/\(name)" }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.description < rhs.description }

    // Extensions named in the 2026-07-28 release. Force-unwrapped because the literals are
    // compile-time constants that `ExtensionNegotiationTests.testWellKnownIdentifiersParse`
    // proves parse — if a typo were ever introduced, that test fails before anyone ships.
    public static let tasks = ExtensionIdentifier("io.modelcontextprotocol/tasks")!
    public static let apps = ExtensionIdentifier("io.modelcontextprotocol/apps")!
    public static let enterpriseManagedAuthorization =
        ExtensionIdentifier("io.modelcontextprotocol/enterprise-managed-authorization")!
}

private extension Character {
    var isLowercaseASCIILetter: Bool { self >= "a" && self <= "z" }
    var isASCIIDigit: Bool { self >= "0" && self <= "9" }
}

/// An extension version. Extensions version independently of the protocol revision, so
/// this is deliberately its own type rather than an `MCPProtocolVersion`.
public struct ExtensionVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    public init?(_ raw: String) {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1]),
              major >= 0, minor >= 0
        else { return nil }
        self.major = major
        self.minor = minor
    }

    public var description: String { "\(major).\(minor)" }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
    }
}

public enum ExtensionRequirement: Sendable, Hashable {
    /// The client cannot function without it; failing negotiation is correct.
    case required
    /// The client degrades gracefully without it.
    case optional
}

/// What the client is willing to speak for one extension.
public struct ExtensionOffer: Sendable, Hashable {
    public let identifier: ExtensionIdentifier
    public let supportedVersions: Set<ExtensionVersion>
    public let requirement: ExtensionRequirement

    public init(
        identifier: ExtensionIdentifier,
        supportedVersions: Set<ExtensionVersion>,
        requirement: ExtensionRequirement = .optional
    ) {
        self.identifier = identifier
        self.supportedVersions = supportedVersions
        self.requirement = requirement
    }
}

/// What a server advertises, as returned from `server/discover`.
public struct ExtensionAdvertisement: Sendable, Hashable {
    public let identifier: ExtensionIdentifier
    public let versions: Set<ExtensionVersion>

    public init(identifier: ExtensionIdentifier, versions: Set<ExtensionVersion>) {
        self.identifier = identifier
        self.versions = versions
    }
}

public enum ExtensionDeclineReason: Sendable, Hashable, CustomStringConvertible {
    case notAdvertisedByServer
    case noOverlappingVersion(clientSupports: [ExtensionVersion], serverSupports: [ExtensionVersion])

    public var description: String {
        switch self {
        case .notAdvertisedByServer:
            return "server did not advertise it"
        case .noOverlappingVersion(let client, let server):
            return "no shared version (client \(client.map(\.description).joined(separator: ",")) "
                + "vs server \(server.map(\.description).joined(separator: ",")))"
        }
    }
}

/// The full, ordered outcome of negotiation — including what was *refused and why*.
///
/// The declined list exists because "the feature silently isn't there" is the single most
/// expensive failure mode in capability negotiation. Every entry is sorted so the report
/// is stable enough to diff between runs and paste into a bug report.
public struct ExtensionNegotiationReport: Sendable, Equatable {
    public let agreed: [ExtensionIdentifier: ExtensionVersion]
    public let declined: [(identifier: ExtensionIdentifier, reason: ExtensionDeclineReason)]
    public let unsatisfiedRequired: [ExtensionIdentifier]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agreed == rhs.agreed
            && lhs.unsatisfiedRequired == rhs.unsatisfiedRequired
            && lhs.declined.count == rhs.declined.count
            && zip(lhs.declined, rhs.declined).allSatisfy { $0.identifier == $1.identifier && $0.reason == $1.reason }
    }

    public var agreedIdentifiers: [ExtensionIdentifier] { agreed.keys.sorted() }

    public func version(of identifier: ExtensionIdentifier) -> ExtensionVersion? { agreed[identifier] }

    public func isAgreed(_ identifier: ExtensionIdentifier) -> Bool { agreed[identifier] != nil }

    public static let empty = ExtensionNegotiationReport(agreed: [:], declined: [], unsatisfiedRequired: [])
}

public enum ExtensionNegotiationPolicy: Sendable {
    /// Throw if any `.required` offer went unsatisfied. Correct for a client whose core
    /// feature depends on an extension.
    case strict
    /// Report unsatisfied requirements but continue. Correct for a client that can run
    /// degraded and wants to surface the gap in its UI.
    case lenient
}

public enum ExtensionNegotiator {
    /// Pure, deterministic negotiation.
    ///
    /// The one decision worth defending: version selection takes the **highest exactly
    /// matching** version and never assumes compatibility across a major boundary. The
    /// tempting alternative — "server offers 2.0, I know 1.x, close enough" — is how a
    /// client ends up sending 1.x-shaped payloads to a 2.x endpoint and getting behaviour
    /// that is wrong rather than absent. Absent is recoverable; wrong is not.
    public static func negotiate(
        offers: [ExtensionOffer],
        advertised: [ExtensionAdvertisement],
        policy: ExtensionNegotiationPolicy = .strict
    ) throws -> ExtensionNegotiationReport {
        var seen = Set<ExtensionIdentifier>()
        for offer in offers {
            // Two offers for the same identifier have no defensible resolution: last-wins
            // silently discards whichever the caller meant. Fail loudly at the seam.
            guard seen.insert(offer.identifier).inserted else {
                throw MCPClientError.duplicateExtensionOffer(offer.identifier.description)
            }
        }

        var advertisedByID = [ExtensionIdentifier: Set<ExtensionVersion>]()
        for advertisement in advertised {
            advertisedByID[advertisement.identifier, default: []].formUnion(advertisement.versions)
        }

        var agreed = [ExtensionIdentifier: ExtensionVersion]()
        var declined = [(identifier: ExtensionIdentifier, reason: ExtensionDeclineReason)]()
        var unsatisfiedRequired = [ExtensionIdentifier]()

        for offer in offers.sorted(by: { $0.identifier < $1.identifier }) {
            guard let serverVersions = advertisedByID[offer.identifier] else {
                declined.append((offer.identifier, .notAdvertisedByServer))
                if offer.requirement == .required { unsatisfiedRequired.append(offer.identifier) }
                continue
            }
            let overlap = offer.supportedVersions.intersection(serverVersions)
            guard let best = overlap.max() else {
                declined.append((offer.identifier, .noOverlappingVersion(
                    clientSupports: offer.supportedVersions.sorted(),
                    serverSupports: serverVersions.sorted()
                )))
                if offer.requirement == .required { unsatisfiedRequired.append(offer.identifier) }
                continue
            }
            agreed[offer.identifier] = best
        }

        let report = ExtensionNegotiationReport(
            agreed: agreed,
            declined: declined,
            unsatisfiedRequired: unsatisfiedRequired.sorted()
        )
        if policy == .strict, !report.unsatisfiedRequired.isEmpty {
            throw MCPClientError.requiredExtensionUnavailable(report.unsatisfiedRequired.map(\.description))
        }
        return report
    }
}
