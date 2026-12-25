#if Server
import SwiftCross

public extension OAuthConfiguration {
    /// Reads the endpoints from the issuer's OpenID Connect configuration. Fails if the issuer
    /// has not delivered a usable one after 10 seconds.
    ///
    /// If the issuer has an introspection endpoint, tokens are introspected there. The exception
    /// is a JWT signed with RS256 if you pass an `audience` but no `clientID`: it is checked with
    /// the issuer's keys, because most issuers answer an introspection only for a client of theirs
    /// (RFC 7662 §2.1). The keys do not tell that a token was revoked, so it is accepted until it
    /// expires. To have every token introspected, pass the `introspectionEndpoint` yourself.
    ///
    /// Without an introspection endpoint, only a JWT that was issued for `audience` is accepted.
    init?(issuer: URL,
          audience: String? = nil,
          clientID: String? = nil,
          clientSecret: String? = nil,
          transparentProxy: Bool = false,
          validationTimeLimit: TimeInterval = 5) async {
        let configURL = issuer.appendingPathComponent(".well-known/openid-configuration")

        do {
            let (data, response) = try await URLSession.uncached.data(
                for: URLRequest(url: configURL), timeLimit: IssuerTimeLimit.discovery)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return nil
            }

            let config = try JSONDecoder().decode(OIDCWellKnownConfiguration.self, from: data)

            self.init(
                issuer: config.issuer,
                authorizationEndpoint: config.authorization_endpoint,
                tokenEndpoint: config.token_endpoint,
                introspectionEndpoint: config.introspection_endpoint,
                jwksEndpoint: config.jwks_uri,
                audience: audience,
                clientID: clientID,
                clientSecret: clientSecret,
                registrationEndpoint: config.registration_endpoint,
                transparentProxy: transparentProxy,
                introspectionAuthMethods: config.introspection_endpoint_auth_methods_supported,
                validationTimeLimit: validationTimeLimit
            )
            if clientID == nil { checkJWTsWithIssuerKeys() }
        } catch {
            return nil
        }
    }
}
#endif
