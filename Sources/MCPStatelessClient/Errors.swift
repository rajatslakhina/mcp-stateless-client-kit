import Foundation

/// Every failure this client can surface, as one closed enum.
///
/// The point of a closed enum here is that a caller writing `switch` gets a compiler
/// error when a new failure mode is added, rather than silently falling into a
/// `default:` that reports "something went wrong".
public enum MCPClientError: Error, Sendable, Equatable {
    // Wire
    case malformedResponseBody(String)
    case responseIsNeitherResultNorError
    case responseIsBothResultAndError
    case unexpectedJSONRPCVersion(String)
    case responseIDMismatch(sent: String, received: String)
    case serverError(code: Int, message: String)
    case httpStatus(Int)

    // Routing headers
    case missingRoutingHeader(String)
    case routingHeaderDisagreesWithBody(header: String, headerValue: String, bodyValue: String)

    // Protocol version
    case unsupportedProtocolVersion(String)
    case serverRequiresStatefulCore(MCPProtocolVersion)

    // Extensions
    case requiredExtensionUnavailable([String])
    case duplicateExtensionOffer(String)
    case extensionNotNegotiated(String)

    // MRTR
    case mrtrRoundLimitExceeded(rounds: Int)
    case mrtrServerDidNotProgress(requested: [String])
    case mrtrResponderDidNotProgress(outstanding: [String])
    case mrtrUnsolicitedInput([String])

    // Tasks
    case taskPollBudgetExhausted(attempts: Int)
    case taskFailed(reason: String)
    case taskCancelled
    case illegalTaskTransition(from: String, to: String)

    // Auth
    case issuerMismatch(expected: String, received: String)
    case credentialNotBoundToIssuer(expected: String, credential: String)
    case tokenRefreshFailed(String)
    case unauthorizedAfterRefresh
}
