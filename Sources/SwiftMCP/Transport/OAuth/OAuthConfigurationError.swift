#if Server
import Foundation

/// Configuration structure that can be loaded from JSON files
public struct JSONOAuthConfiguration: Codable, Sendable {
    /// The issuer identifier for the authorization server.
    public let issuer: String
    /// The OAuth authorization endpoint.
    public let authorizationEndpoint: String
    /// The OAuth token endpoint.
    public let tokenEndpoint: String
    /// Optional token introspection endpoint.
    public let introspectionEndpoint: String?
    /// Optional JWKS endpoint for validating JWTs when no introspection endpoint is available.
    public let jwksEndpoint: String?
    /// Expected audience ("aud" claim) for JWT and introspection validation.
    public let audience: String?
    /// Optional client identifier for introspection requests.
    public let clientID: String?
    /// Optional client secret for introspection requests.
    public let clientSecret: String?
    /// How a client can authenticate at the introspection endpoint;
    /// see ``OAuthConfiguration/introspectionAuthMethods``.
    public let introspectionAuthMethods: [String]?
    /// The OAuth dynamic client registration endpoint (optional)
    public let registrationEndpoint: String?
    /// Whether to enable transparent proxy mode (server acts as OAuth provider)
    public let transparentProxy: Bool?
    /// The canonical URI of this MCP server as a protected resource; also the
    /// expected audience when `audience` is not set.
    public let resource: String?
    /// The scopes the protected resource advertises.
    public let scopesSupported: [String]?
    /// `"proxy"` (the default) or `"external_authorization_server"`; see ``OAuthConfiguration/Mode``.
    public let mode: OAuthConfiguration.Mode?
    /// Whether an external authorization server's metadata is mirrored on the MCP host.
    public let mirrorsAuthorizationServerMetadata: Bool?
    /// The `typ` header JWT access tokens must carry, e.g. `"at+jwt"`.
    public let expectedTokenType: String?
    /// Scopes an access token must grant.
    public let requiredScopes: [String]?
    /// How many seconds the issuer has for an answer that the validation of a token waits for.
    public let validationTimeLimit: TimeInterval?

    internal enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case introspectionEndpoint = "introspection_endpoint"
        case jwksEndpoint = "jwks_uri"
        case audience
        case clientID = "client_id"
        case clientSecret = "client_secret"
        case introspectionAuthMethods = "introspection_endpoint_auth_methods_supported"
        case registrationEndpoint = "registration_endpoint"
        case transparentProxy = "transparent_proxy"
        case resource
        case scopesSupported = "scopes_supported"
        case mode
        case mirrorsAuthorizationServerMetadata = "mirror_authorization_server_metadata"
        case expectedTokenType = "expected_token_type"
        case requiredScopes = "required_scopes"
        case validationTimeLimit = "validation_time_limit"
    }

    /// Convert to OAuthConfiguration
    public func toOAuthConfiguration() throws -> OAuthConfiguration {
        let issuerURL = try parseRequiredURL(issuer, label: "issuer")
        let authURL = try parseRequiredURL(authorizationEndpoint, label: "authorization_endpoint")
        let tokenURL = try parseRequiredURL(tokenEndpoint, label: "token_endpoint")

        let introspectionURL = try parseOptionalURL(introspectionEndpoint, label: "introspection_endpoint")
        let jwksURL = try parseOptionalURL(jwksEndpoint, label: "jwks_uri")
        let registrationURL = try parseOptionalURL(registrationEndpoint, label: "registration_endpoint")
        let resourceURL = try parseOptionalURL(resource, label: "resource")

        // Without an introspection endpoint OAuthConfiguration validates JWTs itself,
        // and denies every token when neither audience nor resource is set.
        return OAuthConfiguration(
            issuer: issuerURL,
            authorizationEndpoint: authURL,
            tokenEndpoint: tokenURL,
            introspectionEndpoint: introspectionURL,
            jwksEndpoint: jwksURL,
            audience: audience,
            clientID: clientID,
            clientSecret: clientSecret,
            registrationEndpoint: registrationURL,
            transparentProxy: transparentProxy ?? false,
            resource: resourceURL,
            scopesSupported: scopesSupported,
            mode: mode ?? .proxy,
            mirrorsAuthorizationServerMetadata: mirrorsAuthorizationServerMetadata ?? false,
            expectedTokenType: expectedTokenType,
            requiredScopes: requiredScopes ?? [],
            introspectionAuthMethods: introspectionAuthMethods,
            validationTimeLimit: validationTimeLimit ?? 5
        )
    }

    /// Parse a required URL string, throwing on failure.
    private func parseRequiredURL(_ value: String, label: String) throws -> URL {
        guard let url = URL(string: value) else {
            throw OAuthConfigurationError.invalidURL("\(label): \(value)")
        }
        return url
    }

    /// Parse an optional URL string, throwing only if a non-nil value is invalid.
    private func parseOptionalURL(_ value: String?, label: String) throws -> URL? {
        guard let value else { return nil }
        guard let url = URL(string: value) else {
            throw OAuthConfigurationError.invalidURL("\(label): \(value)")
        }
        return url
    }

    /// Load configuration from a JSON file
    public static func load(from filePath: String) throws -> JSONOAuthConfiguration {
        let url = URL(fileURLWithPath: filePath)
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        return try decoder.decode(JSONOAuthConfiguration.self, from: data)
    }
}
#endif
