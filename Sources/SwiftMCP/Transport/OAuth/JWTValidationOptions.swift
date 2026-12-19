#if Server
import Foundation

/// Validation options for JWT tokens
/// 
/// This structure defines the validation criteria that will be applied when
/// validating JWT tokens. It includes standard JWT claims validation such as
/// issuer, audience, and timing checks.
public struct JWTValidationOptions: Sendable {
    /// The expected issuer of the JWT token
    /// 
    /// This should match the `iss` claim in the JWT payload. If provided,
    /// the validation will fail if the token's issuer doesn't match this value.
    /// 
    /// Example: `"https://dev-8ygj6eppnvjz8bm6.us.auth0.com/"`
    public let expectedIssuer: String?

    /// The expected audience of the JWT token
    /// 
    /// This should match the `aud` claim in the JWT payload. If provided,
    /// the validation will fail if the token's audience doesn't match this value.
    /// 
    /// Example: `"https://api.example.com"`
    public let expectedAudience: String?

    /// The expected authorized party (client ID) of the JWT token
    /// 
    /// This should match the `azp` claim in the JWT payload. If provided,
    /// the validation will fail if the token's authorized party doesn't match this value.
    /// 
    /// Example: `"n4vmrjiAhmoE1P1JvjvF1iU8m1RTq3yi"`
    public let expectedAuthorizedParty: String?

    /// Clock skew tolerance in seconds for timing validations
    /// 
    /// This value is used to allow for small differences between the server's
    /// clock and the JWT issuer's clock when validating `exp` (expiration)
    /// and `nbf` (not before) claims.
    /// 
    /// Default: 60 seconds
    public let allowedClockSkew: TimeInterval

    /// The expected token type in the JWT header
    ///
    /// This should match the `typ` header parameter. If provided, the validation
    /// fails if the token's type differs. The comparison ignores case and an
    /// `application/` prefix, so `"at+jwt"` also accepts `"application/at+jwt"`
    /// (RFC 7515 §4.1.9).
    ///
    /// A resource server should set this to `"at+jwt"` so that an ID token from
    /// the same issuer and audience is not accepted as an access token (RFC 9068 §4).
    public let expectedType: String?

    /// The scopes the JWT must grant
    ///
    /// Each of these must appear in the space-separated `scope` claim of the JWT
    /// payload. Empty (the default) requires no scope.
    ///
    /// Example: `["mcp"]`
    public let requiredScopes: [String]

    /// Initialize JWT validation options
    /// - Parameters:
    ///   - expectedIssuer: The expected issuer (optional)
    ///   - expectedAudience: The expected audience (optional)
    ///   - expectedAuthorizedParty: The expected authorized party (optional)
    ///   - allowedClockSkew: Clock skew tolerance in seconds (default: 60)
    ///   - expectedType: The expected `typ` header, e.g. `"at+jwt"` (optional)
    ///   - requiredScopes: Scopes the `scope` claim must contain (default: none)
    public init(
        expectedIssuer: String? = nil,
        expectedAudience: String? = nil,
        expectedAuthorizedParty: String? = nil,
        allowedClockSkew: TimeInterval = 60,
        expectedType: String? = nil,
        requiredScopes: [String] = []
    ) {
        self.expectedIssuer = expectedIssuer
        self.expectedAudience = expectedAudience
        self.expectedAuthorizedParty = expectedAuthorizedParty
        self.allowedClockSkew = allowedClockSkew
        self.expectedType = expectedType
        self.requiredScopes = requiredScopes
    }
}

extension JWTValidationOptions {
    /// Whether a `typ` header value names the same media type as `expected`,
    /// ignoring case and an `application/` prefix on either side.
    static func type(_ actual: String, matches expected: String) -> Bool {
        func normalized(_ value: String) -> String {
            let lowercased = value.lowercased()
            let prefix = "application/"
            return lowercased.hasPrefix(prefix) ? String(lowercased.dropFirst(prefix.count)) : lowercased
        }
        return normalized(actual) == normalized(expected)
    }
}
#endif
