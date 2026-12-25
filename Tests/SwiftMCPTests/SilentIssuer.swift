//
//  SilentIssuer.swift
//  SwiftMCP
//
//  An authorization server for tests that read the log. An `HTTPSSETransport` in its place
//  would write its side of the exchanges to the same log as the server that is tested.
//

#if Server
import Foundation
@testable import SwiftMCP

/// An authorization server on the loopback interface that signs its tokens and logs nothing.
final class SilentIssuer: Sendable {
    /// The tokens of the first token request, and the access token of a refresh.
    struct Tokens: Sendable {
        let access: String, refreshed: String, refresh: String, identity: String
        var all: [String] { [access, refreshed, refresh, identity] }
    }

    private struct Answer: Sendable {
        var status = 200
        var headers = ["Content-Type": "application/json"]
        var body = Data()
    }

    let url: URL
    let tokens: Tokens
    private let receiver: LocalWebhookReceiver

    /// - Parameters:
    ///   - clientSecret: What it answers a registration with.
    ///   - ticket: What it adds to the redirect from `/oauth/resume`.
    ///   - email: What it knows about the user.
    init(clientSecret: String, ticket: String, email: String) throws {
        // The tokens and the answers contain the issuer's URL, which is known once it listens.
        let answers = HTTPTransportBox<[String: Answer]>([:])
        let answer: @Sendable (ReceivedWebhook) -> Answer = { request in
            answers.value[Self.endpoint(of: request)] ?? Answer(status: 404)
        }
        let receiver = try LocalWebhookReceiver(
            acceptsSubpaths: true,
            responseBody: { answer($0).body },
            handler: { _, request in (answer(request).status, answer(request).headers) })
        let url = URL(string: "http://127.0.0.1:\(receiver.port)\(receiver.path)")!

        let signer = try OAuthResourceServerTests.Signer()
        // Each expires at another time, because equal claims would have equal signatures.
        func token(validFor hours: Double) throws -> String {
            try signer.token(issuer: url.absoluteString, expires: Date().addingTimeInterval(hours * 3600))
        }
        let tokens = Tokens(
            access: try token(validFor: 1), refreshed: try token(validFor: 2),
            refresh: try token(validFor: 3), identity: try token(validFor: 4))

        func grant(_ accessToken: String) throws -> Answer {
            Answer(body: try JSONEncoder().encode([
                "access_token": accessToken, "refresh_token": tokens.refresh, "id_token": tokens.identity,
                "token_type": "Bearer"
            ]))
        }
        answers.value = [
            "/jwks": Answer(body: try JSONEncoder().encode(signer.keySet)),
            "/register": Answer(status: 201, body: try JSONEncoder().encode([
                "client_id": "client", "client_secret": clientSecret
            ])),
            "/token authorization_code": try grant(tokens.access),
            "/token refresh_token": try grant(tokens.refreshed),
            "/userinfo": Answer(body: try JSONEncoder().encode(["sub": "owner", "email": email])),
            "/oauth/resume": Answer(status: 302, headers: ["Location": "/login?ticket=\(ticket)"])
        ]
        self.receiver = receiver
        self.url = url
        self.tokens = tokens
    }

    /// The configuration of a server that forwards the sign-in to this issuer.
    var configuration: OAuthConfiguration {
        OAuthConfiguration(
            issuer: url,
            authorizationEndpoint: url.appendingPathComponent("authorize"),
            tokenEndpoint: url.appendingPathComponent("token"),
            jwksEndpoint: url.appendingPathComponent("jwks"),
            registrationEndpoint: url.appendingPathComponent("register"),
            transparentProxy: true,
            resource: OAuthResourceServerTests.resource)
    }

    /// The requests that reached `endpoint`: its path, for a token request followed by the grant type.
    func requests(at endpoint: String) -> [ReceivedWebhook] {
        receiver.requests.filter { Self.endpoint(of: $0) == endpoint }
    }

    func stop() { receiver.stop() }

    /// The path of `request` below that of the issuer, which is `/hook/` and an ID.
    private static func endpoint(of request: ReceivedWebhook) -> String {
        let path = HTTPSSETransport.parseURI(request.target).path
        let endpoint = path.split(separator: "/").dropFirst(2).reduce(into: "") { $0 += "/\($1)" }
        guard endpoint == "/token" else { return endpoint }
        let body = String(bytes: request.body, encoding: .utf8) ?? ""
        let form = HTTPSSETransport.parseURI("?\(body)").queryParams
        return "\(endpoint) \(form.first { $0.0 == "grant_type" }?.1 ?? "")"
    }
}
#endif
