#if Server
import SwiftCross
import HTTPTypes

/// OAuth route handlers: protected resource metadata, and per ``OAuthConfiguration/Mode``
/// either authorization server metadata and the transparent proxy to Auth0 endpoints, or
/// at most a mirror of an external issuer's metadata.
extension HTTPSSETransport {

	/// Returns the OAuth routes for the configured ``OAuthConfiguration/mode`` if
	/// `oauthConfiguration` is set, otherwise an empty array.
	func oauthRoutes() -> [HTTPRoute] {
		guard let config = oauthConfiguration else { return [] }

		let protectedResourceRoutes = [
			// GET /.well-known/oauth-protected-resource
			HTTPRoute(.get, "/.well-known/oauth-protected-resource", calling: HTTPSSETransport.handleOAuthProtectedResource),

			// GET /.well-known/oauth-protected-resource/<resource path> (RFC 9728 §3.1)
			HTTPRoute(.get, "/.well-known/oauth-protected-resource/*", calling: HTTPSSETransport.handleOAuthProtectedResource)
		]

		switch config.mode {
		case .externalAuthorizationServer:
			guard config.mirrorsAuthorizationServerMetadata else {
				return protectedResourceRoutes
			}
			// GET /.well-known/oauth-authorization-server — the issuer's own document
			return protectedResourceRoutes + [
				HTTPRoute(method: .get, pathPattern: "/.well-known/oauth-authorization-server",
					handler: { transport, request in
						try await transport.handleMirroredAuthorizationServerMetadata(request: request)
					})
			]
		case .proxy:
			return proxyRoutes(protectedResourceRoutes: protectedResourceRoutes)
		}
	}

	/// The routes of ``OAuthConfiguration/Mode/proxy``: metadata, and the authorization
	/// server's endpoints forwarded to the issuer.
	private func proxyRoutes(protectedResourceRoutes: [HTTPRoute]) -> [HTTPRoute] {
		return [
			// GET /.well-known/oauth-authorization-server
			HTTPRoute(.get, "/.well-known/oauth-authorization-server", calling: HTTPSSETransport.handleOAuthAuthorizationServer)
		] + protectedResourceRoutes + [
			// GET /.well-known/openid-configuration — local or proxy
			HTTPRoute(method: .get, pathPattern: "/.well-known/openid-configuration",
				handler: { transport, request in
					if let config = transport.oauthConfiguration, config.transparentProxy {
						return try await transport.handleOAuthProxy(request: request)
					} else {
						return try await transport.handleOAuthAuthorizationServer(request: request)
					}
				}),

			// ANY /authorize — redirect to Auth0
			HTTPRoute(method: nil, pathPattern: "/authorize", handler: { transport, request in
				try await transport.handleOAuthProxy(request: request)
			}),

			// ANY /oauth/* — proxy to Auth0
			HTTPRoute(method: nil, pathPattern: "/oauth/*", handler: { transport, request in
				try await transport.handleOAuthProxy(request: request)
			}),

			// ANY /userinfo
			HTTPRoute(method: nil, pathPattern: "/userinfo", handler: { transport, request in
				try await transport.handleOAuthProxy(request: request)
			}),

			// ANY /.well-known/jwks.json
			HTTPRoute(method: nil, pathPattern: "/.well-known/jwks.json", handler: { transport, request in
				try await transport.handleOAuthProxy(request: request)
			}),

			// ANY /u/* — Auth0 login UI
			HTTPRoute(method: nil, pathPattern: "/u/*", handler: { transport, request in
				try await transport.handleOAuthProxy(request: request)
			})
		]
	}

	// MARK: - Handler Implementations

	/// Serve the OAuth authorization server metadata.
	func handleOAuthAuthorizationServer(request: HTTPRouteRequest<Data?>) async throws -> RouteResponse {

		guard let config = oauthConfiguration else {
			return RouteResponse(status: .notFound)
		}

		let metadata: OAuthConfiguration.AuthorizationServerMetadata

		if config.transparentProxy {
			let serverBaseURL = getBaseURL(from: request)
			metadata = config.proxyAuthorizationServerMetadata(serverBaseURL: serverBaseURL)
		} else {
			metadata = config.authorizationServerMetadata()
		}

		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

		do {
			let data = try encoder.encode(metadata)
			return RouteResponse(status: .ok, headerFields: [.contentType: "application/json"], body: data)
		} catch {
			logger.error("Failed to encode OAuth metadata: \(error)")
			return RouteResponse(status: .internalServerError)
		}
	}

	/// Serve a copy of the issuer's authorization server metadata (RFC 8414 §3), fetched
	/// from `{issuer origin}/.well-known/oauth-authorization-server{issuer path}`.
	///
	/// A client is waiting for this answer, so an issuer that has not delivered the
	/// whole document within `timeLimit` seconds counts as unavailable.
	func handleMirroredAuthorizationServerMetadata(
		request: HTTPRouteRequest<Data?>,
		timeLimit: TimeInterval = 10
	) async throws -> RouteResponse {

		guard let config = oauthConfiguration,
		      let metadataURL = config.authorizationServerMetadataURL else {
			return RouteResponse(status: .notFound)
		}

		var upstreamRequest = URLRequest(url: metadataURL)
		upstreamRequest.setValue("application/json", forHTTPHeaderField: "Accept")

		do {
			// libcurl's sigpipe_restore writes back the disposition it saved.
			// Set SIG_IGN first. This does not block SIGPIPE on this thread.
			POSIXSignalShield.ignoreSIGPIPE()
			let (data, response) = try await URLSession.shared.data(for: upstreamRequest, timeLimit: timeLimit)
			guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
				logger.error("Issuer metadata at \(metadataURL.absoluteString) was not available")
				return RouteResponse(status: .badGateway)
			}
			return RouteResponse(status: .ok, headerFields: [.contentType: "application/json"], body: data)
		} catch {
			logger.error("Failed to fetch issuer metadata from \(metadataURL.absoluteString): \(error)")
			return RouteResponse(status: .badGateway)
		}
	}

	/// Serve the protected resource metadata.
	func handleOAuthProtectedResource(request: HTTPRouteRequest<Data?>) async throws -> RouteResponse {

		guard let config = oauthConfiguration else {
			return RouteResponse(status: .notFound)
		}

		let resourceBaseURL = protectedResourceBaseURL(from: request)

		let metadata: OAuthConfiguration.ProtectedResourceMetadata

		if config.transparentProxy {
			metadata = config.proxyProtectedResourceMetadata(serverBaseURL: resourceBaseURL)
		} else {
			metadata = config.protectedResourceMetadata(resourceBaseURL: resourceBaseURL)
		}

		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

		do {
			let data = try encoder.encode(metadata)
			return RouteResponse(status: .ok, headerFields: [.contentType: "application/json"], body: data)
		} catch {
			logger.error("Failed to encode OAuth metadata: \(error)")
			return RouteResponse(status: .internalServerError)
		}
	}

	/// Build the resource base URL by honoring `X-Forwarded-*` headers when present.
	internal func protectedResourceBaseURL(from request: HTTPRouteRequest<Data?>) -> String {
		let host: String
		if let forwardedHost = request.header("X-Forwarded-Host") {
			host = forwardedHost
		} else if let hostHeader = request.header("Host") {
			host = hostHeader
		} else {
			host = self.host
		}

		let scheme = request.header("X-Forwarded-Proto") ?? "http"

		let port: Int
		if let forwardedPort = request.header("X-Forwarded-Port"), let parsedPort = Int(forwardedPort) {
			port = parsedPort
		} else {
			port = self.port
		}

		var resourceBaseURL = "\(scheme)://\(host)"

		if !(scheme == "http" && port == 80) && !(scheme == "https" && port == 443) {
			if !host.contains(":") {
				resourceBaseURL += ":\(port)"
			}
		}
		return resourceBaseURL
	}

	// MARK: - Challenge

	/// The URL of this server's protected resource metadata: under the configured
	/// ``OAuthConfiguration/resource``'s origin, with its path appended (RFC 9728 §3.1),
	/// else under the base URL the request reached.
	internal func protectedResourceMetadataURL(from request: HTTPRouteRequest<Data?>) -> String {
		let wellKnown = "/.well-known/oauth-protected-resource"
		guard let resource = oauthConfiguration?.resource,
		      var origin = URLComponents(url: resource, resolvingAgainstBaseURL: false) else {
			return protectedResourceBaseURL(from: request) + wellKnown
		}
		let path = origin.path == "/" ? "" : origin.path
		origin.path = ""
		origin.query = nil
		origin.fragment = nil
		return (origin.string ?? "") + wellKnown + path
	}

	/// The `WWW-Authenticate` challenge for a request refused for want of a valid token
	/// (RFC 6750 §3, RFC 9728 §5.1), naming the protected resource metadata. `nil`
	/// when OAuth is not configured.
	internal func bearerChallenge(for request: HTTPRouteRequest<Data?>, tokenPresented: Bool) -> String? {
		guard let oauthConfiguration else {
			return nil
		}
		var parameters = [#"resource_metadata="\#(protectedResourceMetadataURL(from: request))""#]
		if let scopes = oauthConfiguration.scopesSupported, !scopes.isEmpty {
			parameters.append(#"scope="\#(scopes.joined(separator: " "))""#)
		}
		if tokenPresented {
			parameters.append(#"error="invalid_token""#)
		}
		return "Bearer " + parameters.joined(separator: ", ")
	}

	/// Adds the bearer challenge to a `401` response — the ``bearerChallengeProvider``'s,
	/// else the one OAuth configuration derives — readable by browser clients.
	internal func withBearerChallenge(
		_ response: RouteResponse,
		request: HTTPRouteRequest<Data?>,
		token: String?
	) -> RouteResponse {
		guard response.status == .unauthorized else {
			return response
		}
		let tokenPresented = token?.isEmpty == false
		let challenge = if let bearerChallengeProvider {
			bearerChallengeProvider(request, tokenPresented)
		} else {
			bearerChallenge(for: request, tokenPresented: tokenPresented)
		}
		guard let challenge else {
			return response
		}
		var response = response
		response.headerFields[.wwwAuthenticate] = challenge
		// Browser clients must be able to read the challenge to find the metadata.
		response.headerFields[.accessControlExposeHeaders] = HTTPField.Name.corsExposedResponseHeaders
		return response
	}

	// MARK: - Helpers

	/// Extract the base URL (scheme + host) from the request headers.
	internal func getBaseURL(from request: HTTPRouteRequest<Data?>) -> String {
		let host: String

		if let forwardedHost = request.header("X-Forwarded-Host") {
			host = forwardedHost
		} else if let hostHeader = request.header("Host") {
			host = hostHeader
		} else {
			host = self.host
		}

		let scheme: String

		if let forwardedProto = request.header("X-Forwarded-Proto") {
			scheme = forwardedProto
		} else {
			scheme = "http"
		}

		return "\(scheme)://\(host)"
	}
}
#endif
