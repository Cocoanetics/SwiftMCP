#if Server
import Foundation

// MARK: - Convenience Token Validator

/// A lightweight JWT token validator for use with OAuthConfiguration
/// 
/// This validator provides a simple interface for validating JWT tokens in OAuth
/// configurations. It handles both claims validation and signature verification
/// with built-in JWKS caching for performance.
public struct JWTTokenValidator: Sendable {
    /// The validation options to apply to JWT tokens
    internal let options: JWTValidationOptions

    /// The JWKS cache used for signature verification
    internal let jwksCache: JWKSCache

    /// Where the issuer publishes its keys; `nil` reads `{issuer}/.well-known/jwks.json`.
    internal let jwksURL: URL?

    /// Initialize a JWT token validator
    /// 
    /// This initializer creates a validator with the specified validation criteria.
    /// The validator will check JWT claims against these options and verify
    /// signatures using JWKS from the expected issuer.
    /// 
    /// - Parameters:
    ///   - expectedIssuer: The expected issuer (e.g., "https://dev-8ygj6eppnvjz8bm6.us.auth0.com/")
    ///   - expectedAudience: The expected audience
    ///     (e.g., "https://dev-8ygj6eppnvjz8bm6.us.auth0.com/api/v2/")
    ///   - expectedAuthorizedParty: The expected authorized party / client ID
    ///     (e.g., "n4vmrjiAhmoE1P1JvjvF1iU8m1RTq3yi")
    ///   - expectedType: The expected `typ` header; pass `"at+jwt"` to reject ID tokens
    ///     presented as access tokens (RFC 9068 §4) (default: not checked)
    ///   - requiredScopes: Scopes the `scope` claim must contain, e.g. `["mcp"]` (default: none)
    ///   - jwksURL: Where the issuer publishes its keys, its `jwks_uri`
    ///     (default: `{expectedIssuer}/.well-known/jwks.json`)
    ///   - allowedClockSkew: Clock skew tolerance in seconds (default: 60)
    ///   - cacheValidityDuration: How long to cache JWKS (default: 1 hour)
    ///   - jwksTimeLimit: How many seconds the issuer has to deliver its keys (default: 5)
    public init(
        expectedIssuer: String? = nil,
        expectedAudience: String? = nil,
        expectedAuthorizedParty: String? = nil,
        expectedType: String? = nil,
        requiredScopes: [String] = [],
        jwksURL: URL? = nil,
        allowedClockSkew: TimeInterval = 60,
        cacheValidityDuration: TimeInterval = 3600,
        jwksTimeLimit: TimeInterval = 5
    ) {
        self.options = JWTValidationOptions(
            expectedIssuer: expectedIssuer,
            expectedAudience: expectedAudience,
            expectedAuthorizedParty: expectedAuthorizedParty,
            allowedClockSkew: allowedClockSkew,
            expectedType: expectedType,
            requiredScopes: requiredScopes
        )
        self.jwksCache = JWKSCache(cacheValidityDuration: cacheValidityDuration, fetchTimeLimit: jwksTimeLimit)
        self.jwksURL = jwksURL
    }

    /// Validate a JWT token string (for use with OAuthConfiguration)
    /// 
    /// This method performs comprehensive JWT validation including:
    /// 1. Claims validation (issuer, audience, timing, token type, scopes, etc.)
    /// 2. Signature verification using JWKS (if issuer is specified)
    /// 
    /// The validation uses cached JWKS when possible to improve performance. When it has to
    /// fetch them and the issuer does not deliver them within the time limit, the token is
    /// invalid, and so is every other one that needs them in the next 5 seconds.
    /// 
    /// - Parameter token: The JWT token to validate
    /// - Returns: true if the token is valid, false otherwise
    public func validate(_ token: String?) async -> Bool {
        guard let token = token else { return false }
        do {
            let jwt = try JSONWebToken(token: token)

            // First validate claims
            try jwt.validateClaims(options: options)

            // Then verify signature if we have an expected issuer
            if let expectedIssuer = options.expectedIssuer,
               let issuerURL = URL(string: expectedIssuer) {
                do {
                    return try jwt.verifySignature(using: try await keySet(issuer: issuerURL, forceRefresh: false))
                } catch JWTError.keyNotFound {
                    // The issuer may have rotated its keys since they were cached.
                    return try jwt.verifySignature(using: try await keySet(issuer: issuerURL, forceRefresh: true))
                }
            }

            // If no issuer expected, just claims validation is sufficient
            return true
        } catch {
            return false
        }
    }

    /// Whether `token` is a JWT that ``validate(_:)`` can accept if its claims and its signature
    /// are right: signed with RS256, with a `typ` and the ID of the key. It refuses all others.
    internal func canVerify(_ token: String) -> Bool {
        guard let header = try? JSONWebToken(token: token).header else { return false }
        return header.alg == "RS256" && header.kid != nil
    }

    private func keySet(issuer: URL, forceRefresh: Bool) async throws -> JSONWebKeySet {
        if let jwksURL {
            return try await jwksCache.getJWKS(at: jwksURL, forceRefresh: forceRefresh)
        }
        return try await jwksCache.getJWKS(for: issuer, forceRefresh: forceRefresh)
    }
}
#endif
