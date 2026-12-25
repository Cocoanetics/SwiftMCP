//
//  OAuthConfiguration+Introspection.swift
//  SwiftMCP
//
//  Asks the issuer whether a token is valid (RFC 7662).
//

#if Server
import SwiftCross

extension OAuthConfiguration {
    /// Validates `token` at the issuer's introspection `endpoint`, keeping the subject the
    /// response names. Checks `active`, `scope` against ``requiredScopes``, and — when
    /// ``expectedAudience`` is set and the response names `aud` — that `aud` includes it.
    /// If the issuer does not tell whether the token is active or names another audience,
    /// the log says why, at most once a minute.
    internal func introspect(_ token: String, at endpoint: URL) async -> TokenValidation {
        let failure: String
        do {
            let (data, response) = try await URLSession.shared.data(
                for: introspectionRequest(for: token, at: endpoint), timeLimit: validationTimeLimit)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if status == 200, let active = json?["active"] as? Bool {
                let granted = Set(((json?["scope"] as? String) ?? "").split(separator: " ").map(String.init))
                guard active && granted.isSuperset(of: requiredScopes) else { return .invalid }
                guard acceptsAudience(in: json) else { return .invalid }
                return TokenValidation(isValid: true, subject: json?["sub"] as? String)
            }
            failure = refusal(status: status, error: json?["error"] as? String)
        } catch {
            // A client that hangs up cancels this too, which says nothing about the issuer.
            guard !Task.isCancelled else { return .invalid }
            // Only the code: the description of the error contains the whole URL.
            let code = (error as? URLError)?.code
            failure = code == .timedOut
                ? "no complete answer within \(validationTimeLimit) seconds"
                : "no answer (URLError \(code.map { "\($0.rawValue)" } ?? "unknown"))"
        }
        introspectionWarnings.log("""
            OAuth refused a token because its introspection at \(issuer.absoluteString.redactedURL) failed: \
            \(failure). This is logged at most once a minute.
            """)
        return .invalid
    }

    /// Whether the `aud` claim in an introspection response permits this server to accept the token.
    ///
    /// When ``expectedAudience`` is set and the response names `aud` (as a string or a list of
    /// strings, RFC 7662 §2.2), it must include ``expectedAudience``. A response without `aud`
    /// or a configuration without an expected audience is accepted. A mismatch logs the expected
    /// audience and the one the issuer gave, never the token, at most once a minute.
    private func acceptsAudience(in json: [String: Any]?) -> Bool {
        guard let expectedAudience, let rawAudience = json?["aud"], !(rawAudience is NSNull) else {
            return true
        }
        let actual = IntrospectedAudience(rawValue: rawAudience)
        guard actual.contains(expectedAudience) else {
            introspectionWarnings.log("""
                OAuth refused a token because its introspection at \(issuer.absoluteString.redactedURL) \
                named another audience: expected \(String(reflecting: expectedAudience)), issuer gave \
                \(actual.description). Set audience on OAuthConfiguration if this issuer uses a \
                different value. This is logged at most once a minute.
                """)
            return false
        }
        return true
    }

    /// The `aud` claim in an RFC 7662 introspection response: a string or a list of strings.
    private enum IntrospectedAudience {
        case single(String)
        case multiple([String])
        case invalid

        init(rawValue: Any) {
            if let single = rawValue as? String {
                self = .single(single)
            } else if let multiple = rawValue as? [String] {
                self = .multiple(multiple)
            } else {
                self = .invalid
            }
        }

        func contains(_ audience: String) -> Bool {
            switch self {
            case .single(let value): value == audience
            case .multiple(let values): values.contains(audience)
            case .invalid: false
            }
        }

        var description: String {
            switch self {
            case .single(let value):
                String(reflecting: value)
            case .multiple(let values):
                "[\(values.map { String(reflecting: $0) }.joined(separator: ", "))]"
            case .invalid:
                "neither a string nor a list of strings"
            }
        }
    }

    /// The error codes that OAuth defines: RFC 6749 §4.1.2.1 and §5.2, RFC 6750 §3.1 and
    /// RFC 7009 §2.2.1.
    ///
    /// The log quotes no others: an issuer can write anything there, even the token or the
    /// secret, in an encoding that a search for them would miss.
    private static let errorCodes: Set<String> = [
        "access_denied", "insufficient_scope", "invalid_client", "invalid_grant", "invalid_request",
        "invalid_scope", "invalid_token", "server_error", "temporarily_unavailable", "unauthorized_client",
        "unsupported_grant_type", "unsupported_response_type", "unsupported_token_type"
    ]

    /// Describes an answer that does not tell whether the token is active.
    private func refusal(status: Int, error: String?) -> String {
        guard status != 200 else { return "HTTP 200 without \"active\"" }
        var text = "HTTP \(status)"
        if let error {
            text += Self.errorCodes.contains(error)
                ? ", error \"\(error)\"" : " with an error that OAuth does not define"
        }
        if status == 401 || error == "invalid_client" {
            text += ". Check clientID and clientSecret of the OAuthConfiguration"
        }
        return text
    }

    /// The introspection request, in which the server authenticates as the client it is at the
    /// issuer: with HTTP Basic, which every issuer that hands out secrets has to support
    /// (RFC 6749 §2.3.1), unless the issuer's metadata names only the form fields.
    private func introspectionRequest(for token: String, at endpoint: URL) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var fields = [("token", token)]
        let methods = introspectionAuthMethods ?? []
        if let clientID, let clientSecret,
           methods.contains("client_secret_basic") || !methods.contains("client_secret_post") {
            let credentials = "\(clientID.formURLEncoded):\(clientSecret.formURLEncoded)"
            request.setValue(
                "Basic \(Data(credentials.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        } else if let clientID {
            fields.append(("client_id", clientID))
            if let clientSecret { fields.append(("client_secret", clientSecret)) }
        }
        request.httpBody = Data(fields.map { "\($0)=\($1.formURLEncoded)" }.joined(separator: "&").utf8)
        return request
    }
}

extension String {
    /// This text as a value in an `application/x-www-form-urlencoded` body or in a query.
    /// Everything but the unreserved characters is encoded: a `+` would arrive as a space, a
    /// `&` ends the value.
    var formURLEncoded: String {
        addingPercentEncoding(withAllowedCharacters: .formUnreserved) ?? ""
    }
}

private extension CharacterSet {
    static let formUnreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}
#endif
