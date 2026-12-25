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
    ///
    /// - Parameter now: The system's uptime, which decides whether a warning is due
    internal func introspect(
        _ token: String, at endpoint: URL, now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) async -> TokenValidation {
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
            failure = refusal(status: status, error: json?["error"] as? String, token: token)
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
            """, now: now)
        return .invalid
    }

    /// Describes an answer that does not tell whether the token is active.
    private func refusal(status: Int, error: String?, token: String) -> String {
        guard status != 200 else { return "HTTP 200 without \"active\"" }
        var text = "HTTP \(status)"
        if let error = error.flatMap({ loggable($0, token: token) }) { text += ", error \"\(error)\"" }
        if status == 401 || error == "invalid_client" {
            text += ". Check clientID and clientSecret of the OAuthConfiguration"
        }
        return text
    }

    /// The issuer's `error` value as the log shows it: short and on one line. `nil` if the token
    /// or the secret can be read from it.
    private func loggable(_ error: String, token: String) -> String? {
        let invisible = CharacterSet.controlCharacters.union(.newlines)
        let line = String(String.UnicodeScalarView(error.unicodeScalars.filter { !invisible.contains($0) }))
        let secrets = [token, clientSecret, basicCredentials].compactMap { $0 }
        return secrets.contains(where: line.reveals) ? nil : String(line.prefix(100))
    }

    /// What HTTP Basic sends in Base64 (RFC 6749 §2.3.1), `nil` without a client ID and secret.
    private var basicCredentials: String? {
        guard let clientID, let clientSecret else { return nil }
        return "\(clientID.formURLEncoded):\(clientSecret.formURLEncoded)"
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
        if let basicCredentials,
           methods.contains("client_secret_basic") || !methods.contains("client_secret_post") {
            request.setValue(
                "Basic \(Data(basicCredentials.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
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

private extension String {
    /// Whether `secret` can be read from this text, where it can also be percent-encoded or in
    /// Base64.
    func reveals(_ secret: String) -> Bool {
        // Of the last bytes the Base64 depends on what follows them, so only whole groups count.
        let bytes = Data(secret.utf8)
        let base64 = bytes.prefix(bytes.count / 3 * 3).base64EncodedString()
        return [self, removingPercentEncoding ?? self].contains { text in
            text.contains(secret) || (!base64.isEmpty && text
                .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/").contains(base64))
        }
    }
}

private extension CharacterSet {
    static let formUnreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}
#endif
