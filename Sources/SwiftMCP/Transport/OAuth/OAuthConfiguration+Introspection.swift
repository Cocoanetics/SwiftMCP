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
    /// response names. If the issuer does not tell whether the token is active, the log says why.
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
