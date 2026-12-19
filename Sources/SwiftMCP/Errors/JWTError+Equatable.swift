import Foundation

extension JWTError: Equatable {
    public static func == (lhs: JWTError, rhs: JWTError) -> Bool {
        switch (lhs, rhs) {
        case (.invalidFormat, .invalidFormat),
             (.invalidBase64, .invalidBase64),
             (.invalidJSON, .invalidJSON),
             (.unsupportedAlgorithm, .unsupportedAlgorithm),
             (.signatureVerificationFailed, .signatureVerificationFailed),
             (.jwksFetchFailed, .jwksFetchFailed),
             (.keyNotFound, .keyNotFound),
             (.expired, .expired),
             (.notYetValid, .notYetValid),
             (.jweNotSupported, .jweNotSupported):
            return true
        case (.invalidIssuer(let lExpected, let lActual), .invalidIssuer(let rExpected, let rActual)):
            return lExpected == rExpected && lActual == rActual
        case (.invalidAudience(let lExpected, let lActual), .invalidAudience(let rExpected, let rActual)):
            return lExpected == rExpected && lActual == rActual
        case (.invalidAuthorizedParty(let lExpected, let lActual), .invalidAuthorizedParty(let rExpected, let rActual)):
            return lExpected == rExpected && lActual == rActual
        case (.invalidType(let lExpected, let lActual), .invalidType(let rExpected, let rActual)):
            return lExpected == rExpected && lActual == rActual
        case (.missingScopes(let lRequired, let lActual), .missingScopes(let rRequired, let rActual)):
            return lRequired == rRequired && lActual == rActual
        default:
            return false
        }
    }
}
