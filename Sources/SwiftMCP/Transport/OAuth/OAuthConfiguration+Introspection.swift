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
    /// response names.
    internal func introspect(_ token: String, at endpoint: URL) async -> TokenValidation {
        do {
            let (data, response) = try await URLSession.shared.data(
                for: introspectionRequest(for: token, at: endpoint), timeLimit: validationTimeLimit)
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
