#if Server
import SwiftCross

/// Configuration for enabling OAuth validation on ``HTTPSSETransport``.
///
/// With it the transport is an OAuth 2.1 protected resource as the MCP
/// authorization specification describes: it serves protected resource metadata
/// (RFC 9728) naming ``issuer`` as its authorization server, answers requests
/// without a valid token with `401` and a `WWW-Authenticate` challenge that points
/// clients to that metadata, and accepts only tokens issued for it.
///
/// What else the transport serves depends on its ``mode``: with ``Mode/proxy`` it
/// also fronts the authorization server, with ``Mode/externalAuthorizationServer``
/// it leaves every authorization server endpoint to ``issuer``.
public struct OAuthConfiguration: Sendable {
    /// How the transport relates to the authorization server.
    public enum Mode: String, Codable, Sendable {
        /// The transport fronts the authorization server (an Auth0 tenant, typically):
        /// besides the protected resource metadata it serves authorization server
        /// metadata and forwards `/authorize`, `/oauth/*` (token and dynamic client
        /// registration), `/userinfo`, `/u/*`, `/.well-known/jwks.json` and
        /// `/.well-known/openid-configuration` to ``OAuthConfiguration/issuer``.
        /// A forwarded request fails if the issuer has not answered it completely
        /// after 30 seconds.
        /// With ``OAuthConfiguration/transparentProxy`` the metadata names the
        /// transport itself as the authorization server.
        case proxy

        /// Any RFC 8414 / OAuth 2.1 authorization server, which clients talk to
        /// directly. The transport is a pure protected resource: it serves only its
        /// protected resource metadata (RFC 9728) naming ``OAuthConfiguration/issuer``,
        /// answers `401` with the bearer challenge, and validates tokens against the
        /// issuer's keys or introspection endpoint. It forwards nothing, unless
        /// ``OAuthConfiguration/mirrorsAuthorizationServerMetadata`` asks it to serve
        /// a copy of the issuer's authorization server metadata.
        case externalAuthorizationServer = "external_authorization_server"
    }

    /// The issuer identifier for the authorization server.
    public let issuer: URL
    /// The OAuth authorization endpoint.
    public let authorizationEndpoint: URL
    /// The OAuth token endpoint.
    public let tokenEndpoint: URL
    /// Optional token introspection endpoint.
    public let introspectionEndpoint: URL?
    /// Optional JWKS endpoint for validating JWTs when no introspection endpoint is available.
    /// Without it the keys are read from `{issuer}/.well-known/jwks.json`.
    public let jwksEndpoint: URL?
    /// Expected audience ("aud" claim) for JWT validation. Defaults to ``resource``.
    public let audience: String?
    /// Optional client identifier for introspection requests.
    public let clientID: String?
    /// Optional client secret for introspection requests.
    public let clientSecret: String?
    /// Optional custom validator closure.
    internal let tokenValidator: (@Sendable (String?) async -> Bool)?
    /// The OAuth dynamic client registration endpoint (optional)
    public let registrationEndpoint: URL?
    /// Whether to enable transparent proxy mode (server acts as OAuth provider).
    /// Only with ``Mode/proxy``; always `false` with ``Mode/externalAuthorizationServer``.
    public let transparentProxy: Bool
    /// Whether the transport fronts the authorization server or leaves it to clients.
    /// Defaults to ``Mode/proxy``, the behaviour of earlier versions.
    public let mode: Mode
    /// With ``Mode/externalAuthorizationServer``, whether the transport also serves the
    /// issuer's authorization server metadata (RFC 8414) at its own
    /// `/.well-known/oauth-authorization-server`, for clients of the 2025-03-26 MCP
    /// authorization spec, which look for it on the MCP host. The copy is the issuer's
    /// own document, so it keeps naming the issuer's endpoints, including its
    /// `registration_endpoint`. It is fetched for each request; an issuer that has not
    /// delivered it completely after 10 seconds is answered for with `502`.
    /// ``Mode/proxy`` always serves its metadata.
    public let mirrorsAuthorizationServerMetadata: Bool
    /// The `typ` header JWT access tokens must carry; `"at+jwt"` rejects ID tokens
    /// presented as access tokens (RFC 9068 §4). Applies to the built-in JWT validation;
    /// `nil` (the default) does not check it.
    public let expectedTokenType: String?
    /// Scopes an access token must grant, read from a JWT's `scope` claim or from the
    /// introspection response. Empty (the default) requires none.
    public let requiredScopes: [String]
    /// The canonical URI of this MCP server as a protected resource (RFC 8707), for
    /// example `https://mcp.example.com/mcp`. Clients request tokens for it, so it is
    /// the `resource` of the protected resource metadata and the audience tokens must
    /// carry. Without it the metadata names the server's base URL as seen by the request.
    public let resource: URL?
    /// The scopes this resource understands, advertised in its metadata and in the
    /// `WWW-Authenticate` challenge. Without them the metadata keeps the OpenID
    /// Connect scopes `openid profile email`, and the challenge names none.
    public let scopesSupported: [String]?
    /// Whether a token that OAuth validation rejects may still be accepted by the
    /// transport's ``HTTPSSETransport/asyncAuthorizationHandler`` (when set) or
    /// ``HTTPSSETransport/authorizationHandler``, so that a server can keep
    /// its own credentials (API keys, per-client tokens) working next to OAuth.
    /// Off by default: the default handler authorizes everything.
    public let fallsBackToAuthorizationHandler: Bool
    /// The JWT validator used when there is neither a custom validator nor an
    /// introspection endpoint. It needs an audience (``audience`` or ``resource``):
    /// without one every token is denied, since a token issued by ``issuer`` for any
    /// other API would otherwise be accepted.
    internal let jwtValidator: JWTTokenValidator?

    public init(
        issuer: URL,
        authorizationEndpoint: URL,
        tokenEndpoint: URL,
        introspectionEndpoint: URL? = nil,
        jwksEndpoint: URL? = nil,
        audience: String? = nil,
        clientID: String? = nil,
        clientSecret: String? = nil,
        registrationEndpoint: URL? = nil,
        transparentProxy: Bool = false,
        resource: URL? = nil,
        scopesSupported: [String]? = nil,
        fallsBackToAuthorizationHandler: Bool = false,
        mode: Mode = .proxy,
        mirrorsAuthorizationServerMetadata: Bool = false,
        expectedTokenType: String? = nil,
        requiredScopes: [String] = [],
        tokenValidator: (@Sendable (String?) async -> Bool)? = nil
    ) {
        self.issuer = issuer
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.introspectionEndpoint = introspectionEndpoint
        self.jwksEndpoint = jwksEndpoint
        self.audience = audience
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.registrationEndpoint = registrationEndpoint
        self.transparentProxy = mode == .proxy && transparentProxy
        self.mode = mode
        self.mirrorsAuthorizationServerMetadata = mirrorsAuthorizationServerMetadata
        self.expectedTokenType = expectedTokenType
        self.requiredScopes = requiredScopes
        self.resource = resource
        self.scopesSupported = scopesSupported
        self.fallsBackToAuthorizationHandler = fallsBackToAuthorizationHandler
        self.tokenValidator = tokenValidator
        if tokenValidator == nil, introspectionEndpoint == nil,
           let expectedAudience = audience ?? resource?.absoluteString {
            self.jwtValidator = JWTTokenValidator(
                expectedIssuer: issuer.absoluteString,
                expectedAudience: expectedAudience,
                expectedType: expectedTokenType,
                requiredScopes: requiredScopes,
                jwksURL: jwksEndpoint
            )
        } else {
            self.jwtValidator = nil
        }
    }

    /// The audience tokens must carry: ``audience``, else ``resource``.
    public var expectedAudience: String? {
        audience ?? resource?.absoluteString
    }

    /// Validate the provided bearer token either using the custom validator,
    /// introspection, or by checking JWT claims against the issuer's JWKS. A token is
    /// refused if the issuer has not answered completely after 5 seconds.
    public func validate(token: String?) async -> Bool {
        await validation(of: token).isValid
    }

    /// The outcome of ``validate(token:)``, with the token's subject when validation
    /// learnt it: the `sub` of an introspection response.
    internal struct TokenValidation: Sendable {
        let isValid: Bool
        let subject: String?

        static let invalid = TokenValidation(isValid: false, subject: nil)
    }

    /// Validates a token like ``validate(token:)``, keeping the subject an introspection
    /// response names, since an opaque token has no other subject the server can read.
    internal func validation(of token: String?) async -> TokenValidation {
        guard let token else { return .invalid }

        if let tokenValidator {
            return TokenValidation(isValid: await tokenValidator(token), subject: nil)
        }

        if let introspectionEndpoint {
            var request = URLRequest(url: introspectionEndpoint)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("token=\(token)".utf8)

            do {
                let (data, response) = try await URLSession.shared.data(
                    for: request, timeLimit: IssuerTimeLimit.validation)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return .invalid }
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let active = json["active"] as? Bool else {
                    return .invalid
                }
                let granted = Set(((json["scope"] as? String) ?? "").split(separator: " ").map(String.init))
                guard active && granted.isSuperset(of: requiredScopes) else { return .invalid }
                return TokenValidation(isValid: true, subject: json["sub"] as? String)
            } catch {
                return .invalid
            }
        }

        // No introspection and no custom validator: check the JWT against the issuer's keys,
        // or deny it when no audience is configured to bind it to this server.
        return TokenValidation(isValid: await jwtValidator?.validate(token) ?? false, subject: nil)
    }

    /// Fetch user information from the OAuth provider using the access token.
    ///
    /// Only with ``Mode/proxy``, whose issuer is an OpenID Connect provider serving
    /// `{issuer}/userinfo`. With ``Mode/externalAuthorizationServer`` the issuer may be a
    /// pure OAuth authorization server without one, so this returns `nil` without a request.
    /// - Parameter token: The access token to use for the request
    /// - Returns: User information as a UserInfo struct, or nil in external mode, if the request
    ///   fails, or if it is not complete after 5 seconds
    public func fetchUserInfo(token: String) async -> UserInfo? {
        // A pure OAuth resource server does not assume an OIDC userinfo endpoint.
        guard mode == .proxy else { return nil }
        // Construct the userinfo endpoint URL (standard OIDC endpoint)
        let userinfoURL = issuer.appendingPathComponent("userinfo")

        var request = URLRequest(url: userinfoURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        // print("[OAuthConfiguration] Fetching user info from: \(userinfoURL.absoluteString)")

        do {
            let (data, response) = try await URLSession.shared.data(
                for: request, timeLimit: IssuerTimeLimit.validation)
            guard let http = response as? HTTPURLResponse else {
                // print("[OAuthConfiguration] Invalid response type for userinfo request")
                return nil
            }

            // print("[OAuthConfiguration] Userinfo response status: \(http.statusCode)")

            if http.statusCode != 200 {
                // Could log error response here if needed
                return nil
            }

            // Decode the JSON response into UserInfo struct
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let userInfo = try decoder.decode(UserInfo.self, from: data)
            // print("[OAuthConfiguration] Successfully fetched user info for user: \(userInfo.sub)")
            return userInfo
        } catch {
            // print("[OAuthConfiguration] Error fetching user info: \(error)")
            return nil
        }
    }

    // MARK: - Metadata helpers

    // swiftlint:disable identifier_name
    // Field names match RFC 8414 / OAuth 2.0 Protected Resource Metadata JSON wire format.

    /// Metadata for the `/.well-known/oauth-authorization-server` endpoint.
    public struct AuthorizationServerMetadata: Encodable {
        public let issuer: String
        public let authorization_endpoint: String
        public let token_endpoint: String
        public let introspection_endpoint: String?
        public let jwks_uri: String?
        public let response_types_supported: [String]
        public let grant_types_supported: [String]
        public let scopes_supported: [String]
        public let registration_endpoint: String?
        public let code_challenge_methods_supported: [String]?
    }

    /// Metadata for the `/.well-known/oauth-protected-resource` endpoint (RFC 9728).
    ///
    /// `issuer`, `token_endpoint` and `jwks_uri` are not RFC 9728 fields; they stay for
    /// clients that read them from here.
    public struct ProtectedResourceMetadata: Encodable {
        public let resource: String
        public let authorization_servers: [String]
        public let bearer_methods_supported: [String]
        public let issuer: String
        public let token_endpoint: String
        public let jwks_uri: String?
        public let scopes_supported: [String]
    }

    // swiftlint:enable identifier_name

    public func authorizationServerMetadata() -> AuthorizationServerMetadata {
        let regEndpoint = registrationEndpoint?.absoluteString
        // Ensure authorization_endpoint ends with /authorize
        let authEndpoint: String
        if authorizationEndpoint.path.hasSuffix("/authorize") {
            authEndpoint = authorizationEndpoint.absoluteString
        } else {
            authEndpoint = issuer.appendingPathComponent("authorize").absoluteString
        }
        let meta = AuthorizationServerMetadata(
            issuer: issuer.absoluteString,
            authorization_endpoint: authEndpoint,
            token_endpoint: tokenEndpoint.absoluteString,
            introspection_endpoint: introspectionEndpoint?.absoluteString,
            jwks_uri: (jwksEndpoint ?? issuer.appendingPathComponent(".well-known/jwks.json")).absoluteString,
            response_types_supported: ["code", "token"],
            grant_types_supported: ["authorization_code", "client_credentials", "refresh_token"],
            scopes_supported: advertisedScopes,
            registration_endpoint: regEndpoint,
            code_challenge_methods_supported: ["S256"]
        )
        return meta
    }

    /// Where ``issuer`` publishes its authorization server metadata (RFC 8414 §3.1): the
    /// well-known path inserted between the issuer's origin and its path.
    internal var authorizationServerMetadataURL: URL? {
        guard var components = URLComponents(url: issuer, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "/.well-known/oauth-authorization-server" + path
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// The scopes the metadata advertises: ``scopesSupported``, else the OpenID Connect ones.
    internal var advertisedScopes: [String] {
        scopesSupported ?? ["openid", "profile", "email"]
    }

    /// The protected resource metadata. `resourceBaseURL` is the server's base URL as the
    /// request saw it; it names the resource when ``resource`` is not configured.
    public func protectedResourceMetadata(resourceBaseURL: String? = nil) -> ProtectedResourceMetadata {
        ProtectedResourceMetadata(
            resource: resource?.absoluteString ?? resourceBaseURL ?? issuer.absoluteString,
            authorization_servers: [issuer.absoluteString],
            bearer_methods_supported: ["header"],
            issuer: issuer.absoluteString,
            token_endpoint: tokenEndpoint.absoluteString,
            jwks_uri: (jwksEndpoint ?? issuer.appendingPathComponent(".well-known/jwks.json")).absoluteString,
            scopes_supported: advertisedScopes
        )
    }

    // MARK: - Transparent Proxy Metadata

    /// Generate metadata for transparent proxy mode where the server acts as the OAuth provider
    public func proxyAuthorizationServerMetadata(serverBaseURL: String) -> AuthorizationServerMetadata {
        AuthorizationServerMetadata(
            issuer: serverBaseURL,
            authorization_endpoint: "\(serverBaseURL)/authorize",
            token_endpoint: "\(serverBaseURL)/oauth/token",
            introspection_endpoint: nil, // Not proxying introspection for now
            jwks_uri: "\(serverBaseURL)/.well-known/jwks.json",
            response_types_supported: ["code", "token"],
            grant_types_supported: ["authorization_code", "client_credentials", "refresh_token"],
            scopes_supported: advertisedScopes,
            registration_endpoint: "\(serverBaseURL)/oauth/register", // Proxy dynamic client registration
            code_challenge_methods_supported: ["S256"]
        )
    }

    /// Generate metadata for transparent proxy mode where the server acts as the OAuth provider
    public func proxyProtectedResourceMetadata(serverBaseURL: String) -> ProtectedResourceMetadata {
        ProtectedResourceMetadata(
            resource: resource?.absoluteString ?? serverBaseURL,
            authorization_servers: [serverBaseURL],
            bearer_methods_supported: ["header"],
            issuer: serverBaseURL,
            token_endpoint: "\(serverBaseURL)/oauth/token",
            jwks_uri: "\(serverBaseURL)/.well-known/jwks.json",
            scopes_supported: advertisedScopes
        )
    }
}
#endif
