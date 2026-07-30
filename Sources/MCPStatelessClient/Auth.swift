import Foundation

/// An OAuth issuer identity.
public struct IssuerIdentifier: Sendable, Hashable, CustomStringConvertible {
    public let value: String

    /// Issuer identifiers must be `https` URLs with no query or fragment (RFC 8414).
    /// Validated rather than assumed, because the whole point of RFC 9207 `iss` checking
    /// is that this value decides which server we hand an authorization code to.
    public init?(_ raw: String) {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty,
              url.query == nil, url.fragment == nil
        else { return nil }
        self.value = raw
    }

    public var description: String { value }
}

/// An access token bound to the issuer that minted it.
///
/// SEP-2352 forbids reusing client credentials across authorization servers, and RFC 9207
/// exists because an attacker who can steer the authorization response can otherwise get a
/// code redeemed at the wrong server. Both of those are enforceable in the type system:
/// make it impossible to hold a token without also holding the issuer it belongs to, and
/// the "which server does this token go to" question stops being a runtime lookup.
public struct BoundCredential: Sendable, Hashable {
    public let issuer: IssuerIdentifier
    public let accessToken: String
    public let expiresAt: Date?
    /// Monotonically increasing per refresh. Used to detect a 401 raised against a token
    /// that has *already* been replaced, which must not trigger a second refresh.
    public let generation: UInt64

    public init(issuer: IssuerIdentifier, accessToken: String, expiresAt: Date? = nil, generation: UInt64) {
        self.issuer = issuer
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.generation = generation
    }

    public func isExpired(at instant: Date) -> Bool {
        guard let expiresAt else { return false }
        return instant >= expiresAt
    }

    public var fingerprint: PrincipalFingerprint {
        PrincipalFingerprint(hashing: "\(issuer.value)|\(accessToken)")
    }
}

public enum MCPAuthorization {
    /// RFC 9207 issuer validation, performed *before* a code is redeemed.
    public static func validateAuthorizationResponse(
        expectedIssuer: IssuerIdentifier,
        receivedIssuerParameter: String?
    ) throws {
        guard let received = receivedIssuerParameter, !received.isEmpty else {
            throw MCPClientError.issuerMismatch(expected: expectedIssuer.value, received: "<absent>")
        }
        guard received == expectedIssuer.value else {
            throw MCPClientError.issuerMismatch(expected: expectedIssuer.value, received: received)
        }
    }

    /// Refuses to send a credential to a server other than the one that minted it.
    public static func assertBinding(of credential: BoundCredential, to issuer: IssuerIdentifier) throws {
        guard credential.issuer == issuer else {
            throw MCPClientError.credentialNotBoundToIssuer(
                expected: issuer.value, credential: credential.issuer.value
            )
        }
    }
}

/// Mints refreshed credentials. Injected so tests can count invocations exactly.
public protocol TokenMinter: Sendable {
    func mint(replacing previous: BoundCredential?) async throws -> BoundCredential
}

/// Collapses concurrent token refreshes into exactly one.
///
/// The scenario is ordinary and the bug is subtle. Twenty requests go out with the same
/// expired token, twenty 401s come back at once, and twenty refresh calls follow — which
/// most authorization servers treat as abuse, and which invalidates nineteen of the
/// refresh tokens it just issued if rotation is on.
///
/// The naive fix is `if isRefreshing { await ... }` inside an actor, and it does not work.
/// Actors are re-entrant: every `await` is a suspension point at which another caller can
/// enter and observe state from before the awaited work finished. So the in-flight work is
/// stored as a `Task` and awaited by everyone, which is the only formulation where the
/// "at most one" property survives re-entrancy.
///
/// The second half is the generation guard. A 401 is evidence that *some* token was
/// rejected, not that the *current* one was. Without comparing generations, the twenty
/// 401s from the old token each trigger a refresh of the new one, and the herd simply
/// moves one step later.
public actor SingleFlightTokenRefresher {
    private let minter: any TokenMinter
    private var current: BoundCredential?
    private var inFlight: Task<BoundCredential, any Error>?
    public private(set) var mintCount = 0

    public init(minter: any TokenMinter, initial: BoundCredential? = nil) {
        self.minter = minter
        self.current = initial
    }

    public var currentCredential: BoundCredential? { current }

    /// Returns a usable credential, minting one if none is held.
    public func credential() async throws -> BoundCredential {
        if let current { return current }
        return try await refresh(replacingGeneration: nil)
    }

    /// Refreshes the credential, unless it has already been replaced since the caller
    /// observed it.
    ///
    /// - Parameter replacingGeneration: the generation the caller's failed request used.
    ///   `nil` forces a mint (first acquisition).
    @discardableResult
    public func refresh(replacingGeneration: UInt64?) async throws -> BoundCredential {
        if let replacingGeneration, let current, current.generation > replacingGeneration {
            // Someone else already refreshed past the token that failed. Reuse theirs.
            return current
        }
        if let inFlight {
            return try await inFlight.value
        }

        let previous = current
        let task = Task<BoundCredential, any Error> { [minter] in
            try await minter.mint(replacing: previous)
        }
        inFlight = task
        defer { inFlight = nil }

        do {
            let credential = try await task.value
            mintCount += 1
            current = credential
            return credential
        } catch {
            // The failure is shared with every waiter — they awaited the same task — so
            // nobody is left holding a stale credential believing a refresh succeeded.
            throw MCPClientError.tokenRefreshFailed(String(describing: error))
        }
    }
}
