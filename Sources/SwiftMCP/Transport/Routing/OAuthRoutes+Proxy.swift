#if Server
import SwiftCross
import HTTPTypes

#if canImport(FoundationNetworking)
private enum OAuthForwardingSession {
	/// Process-wide isolated session for forwarded OAuth requests on
	/// swift-corelibs-foundation: releasing a session that still holds a pooled
	/// TLS connection aborts with `_MultiHandle deallocated with non-zero retain
	/// count` under libcurl 8.11+ (swiftlang/swift-corelibs-foundation#5203).
	static let shared = SharedFoundationSessions.makeIsolatedSession(delegate: NoRedirectDelegate())
}
#endif

extension HTTPSSETransport {
	/// Handle OAuth proxy requests: /authorize redirects, /oauth/* proxy, /userinfo, jwks, /u/* redirects.
	func handleOAuthProxy(request: HTTPRouteRequest<Data?>) async throws -> RouteResponse {

		logger.info("Handling OAuth proxy request for \(request.uri.redactedURL)")

		guard let config = oauthConfiguration else {
			logger.error("OAuth not configured")
			let err = JSONRPCMessage.errorResponse(id: nil, error: .init(code: -32603, message: "OAuth not configured"))
			return .json(err, status: .internalServerError)
		}

		guard let sent = Self.components(ofTarget: request.uri) else {
			let err = JSONRPCMessage.errorResponse(id: nil, error: .init(code: -32600, message: "Invalid request target"))
			return .json(err, status: .badRequest)
		}

		// Handle /authorize — redirect to Auth0 authorization endpoint
		if request.path.hasPrefix("/authorize") {
			if let redirectResponse = buildAuthorizeRedirect(config: config, sent: sent) {
				return redirectResponse
			}
		}

		// Determine the target URL based on the request path
		let resolved = resolveProxyTarget(config: config, request: request, sent: sent)
		switch resolved {
		case .target(let targetURL):
			return try await proxyRequestToUpstream(
				request: request,
				config: config,
				targetURL: targetURL.mergingQuery(from: sent)
			)
		case .redirect(let response):
			return response
		case .unknown:
			logger.error("Unknown OAuth proxy path: \(request.uri.redactedURL)")
			let err = JSONRPCMessage.errorResponse(id: nil, error: .init(code: -32601, message: "Unknown OAuth endpoint"))
			return .json(err, status: .notFound)
		}
	}

	/// The path and the query of a request target, encoded as the client sent them.
	///
	/// What a URL cannot contain is encoded here. `URLComponents` would do it as well, but then
	/// it encodes every `%` again, also in what the client had encoded.
	private static func components(ofTarget target: String) -> URLComponents? {
		let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%"))
		return target
			.replacingOccurrences(of: "%(?![0-9A-Fa-f]{2})", with: "%25", options: .regularExpression)
			.addingPercentEncoding(withAllowedCharacters: allowed)
			.flatMap { URLComponents(string: "http://issuer\($0)") }
	}

	/// Build the redirect response for `/authorize` requests, or nil if components cannot be formed.
	/// The endpoint's own query parameters stay and win name collisions with the client's; client
	/// parameters stay encoded as sent, except that `audience` and `scope` are completed.
	private func buildAuthorizeRedirect(config: OAuthConfiguration, sent: URLComponents) -> RouteResponse? {
		guard var components = URLComponents(url: config.authorizationEndpoint, resolvingAgainstBaseURL: true) else {
			return nil
		}
		var decodedItems = components.queryItems ?? []
		var queryItems = components.percentEncodedQueryItems ?? []
		let endpointNames = Set(decodedItems.map(\.name))

		for (decoded, encoded) in zip(sent.queryItems ?? [], sent.percentEncodedQueryItems ?? [])
		where !endpointNames.contains(decoded.name) {
			decodedItems.append(decoded)
			queryItems.append(encoded)
		}

		if let audience = config.audience {
			if !decodedItems.contains(where: { $0.name == "audience" }) {
				decodedItems.append(URLQueryItem(name: "audience", value: audience))
				queryItems.append(URLQueryItem(name: "audience", value: audience.formURLEncoded))
			}
		}

		if !decodedItems.contains(where: { $0.name == "scope" && $0.value?.contains("openid") == true }) {
			let openIDScopes = "openid%20profile%20email"
			if let existingScopeIndex = decodedItems.firstIndex(where: { $0.name == "scope" }) {
				let existingScope = queryItems[existingScopeIndex].value ?? ""
				let newScope = existingScope.isEmpty ? openIDScopes : "\(existingScope)%20\(openIDScopes)"
				queryItems[existingScopeIndex].value = newScope
			} else {
				queryItems.append(URLQueryItem(name: "scope", value: openIDScopes))
			}
			logger.info("Added openid scope to authorization request")
		}

		components.percentEncodedQueryItems = queryItems.isEmpty ? nil : queryItems

		guard let redirectURL = components.url else { return nil }
		logger.info("Redirecting /authorize request to Auth0: \(redirectURL.absoluteString.redactedURL)")
		return RouteResponse(status: .found, headerFields: [.location: redirectURL.absoluteString])
	}

	/// RFC 7591 error response for a registration request failing SEP-837 validation.
	private static func invalidRegistrationResponse(_ error: Error) -> RouteResponse {
		let payload: [String: String] = [
			"error": "invalid_client_metadata",
			"error_description": error.localizedDescription
		]
		let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
		return RouteResponse(status: .badRequest, headerFields: [.contentType: "application/json"], body: body)
	}

	/// Resolution of a request URI to a proxy target or redirect.
	private enum ProxyTargetResolution {
		case target(URL)
		case redirect(RouteResponse)
		case unknown
	}

	/// Map the path of a request to its upstream target URL, still without the client's query, or to a
	/// redirect response.
	private func resolveProxyTarget(
		config: OAuthConfiguration,
		request: HTTPRouteRequest<Data?>,
		sent: URLComponents
	) -> ProxyTargetResolution {
		switch request.path {
		case let path where path.hasPrefix("/oauth/token"):
			return .target(config.tokenEndpoint)
		case let path where path.hasPrefix("/oauth/register"):
			if request.method == .post {
				do {
					try OAuthClientRegistrationValidator.validate(requestBody: request.body ?? nil)
				} catch {
					return .redirect(Self.invalidRegistrationResponse(error))
				}
			}
			let fallback = config.issuer.appendingPathComponent("oidc/register")
			return .target(config.registrationEndpoint ?? fallback)
		case let path where path.hasPrefix("/oauth/"):
			return .target(config.issuer.appending(encodedPath: sent.percentEncodedPath))
		case "/userinfo":
			return .target(config.issuer.appendingPathComponent("userinfo"))
		case "/.well-known/jwks.json":
			return .target(config.jwksEndpoint ?? config.issuer.appendingPathComponent(".well-known/jwks.json"))
		case "/.well-known/openid-configuration":
			return .target(config.issuer.appendingPathComponent(".well-known/openid-configuration"))
		case let path where path.hasPrefix("/u/"):
			let redirectURL = config.issuer.appending(encodedPath: sent.percentEncodedPath)
				.mergingQuery(from: sent).absoluteString
			logger.info("Redirecting Auth0 UI path to Auth0: \(redirectURL.redactedURL)")
			return .redirect(RouteResponse(status: .found, headerFields: [.location: redirectURL]))
		default:
			return .unknown
		}
	}

	/// Build the upstream URLRequest from the original request and target URL.
	private func makeProxyRequest(
		from request: HTTPRouteRequest<Data?>,
		config: OAuthConfiguration,
		targetURL: URL
	) -> URLRequest {
		var proxyRequest = URLRequest(url: targetURL)
		proxyRequest.httpMethod = request.method.rawValue
		logger.info("Proxying to: \(targetURL.absoluteString.redactedURL)")

		// Copy headers, excluding hop-by-hop and forwarding headers, and the client's session here,
		// which is none of the issuer's business
		for field in request.headerFields where field.name != .mcpSessionID {
			let lowercaseName = field.name.canonicalName
			if lowercaseName != "host" &&
			   lowercaseName != "content-length" &&
			   lowercaseName != "connection" &&
			   !lowercaseName.hasPrefix("x-forwarded") {
				proxyRequest.setValue(field.value, forHTTPHeaderField: field.name.rawName)
			}
		}

		if request.uri.hasPrefix("/authorize") || request.uri.hasPrefix("/u/login") {
			proxyRequest.setValue(config.issuer.absoluteString, forHTTPHeaderField: "Referer")
			logger.info("Set Referer header to: \(config.issuer.absoluteString.redactedURL)")
		}

		if let requestBody = request.body {
			proxyRequest.httpBody = requestBody
		}
		#if canImport(FoundationNetworking)
		// Avoid reusing HTTP/1.1 connections for single-use codes and refresh tokens.
		proxyRequest.setValue("close", forHTTPHeaderField: "Connection")
		#endif
		return proxyRequest
	}

	/// Forward the proxy request to upstream and convert the response back to a RouteResponse.
	private func proxyRequestToUpstream(
		request: HTTPRouteRequest<Data?>,
		config: OAuthConfiguration,
		targetURL: URL
	) async throws -> RouteResponse {
		let proxyRequest = makeProxyRequest(from: request, config: config, targetURL: targetURL)

		do {
			// libcurl's sigpipe_restore writes back the disposition it saved.
			// Set SIG_IGN first. This does not block SIGPIPE on this thread.
			POSIXSignalShield.ignoreSIGPIPE()
			#if canImport(FoundationNetworking)
			// Reuse one isolated, never-invalidated session for the process:
			// releasing a session with a pooled TLS connection aborts on
			// libcurl 8.11+. Forwarded HTTP/1.1 requests ask the issuer to
			// close the connection so later token requests use a fresh socket.
			let (data, response) = try await OAuthForwardingSession.shared.data(
				for: proxyRequest, timeLimit: IssuerTimeLimit.forwarding)
			#else
			// A session of its own, because a token request on a connection that the issuer is just
			// closing would fail. An ephemeral one, so that no cookie and no cached response of one
			// client gets to another. It keeps its delegate until it is invalidated.
			let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
			let (data, response) = try await session.data(
				for: proxyRequest, timeLimit: IssuerTimeLimit.forwarding, thenInvalidate: true)
			#endif

			guard let httpResponse = response as? HTTPURLResponse else {
				let err = JSONRPCMessage.errorResponse(
					id: nil,
					error: .init(code: -32603, message: "Invalid response from auth server")
				)
				return .json(err, status: .internalServerError)
			}

			var responseFields = HTTPFields()

			// Handle token response: validate and store access token in session
			if request.uri.hasPrefix("/oauth/token") {
				if let sessionUUID = await storeAccessTokenIfValid(request: request, config: config, data: data) {
					responseFields[.mcpSessionID] = sessionUUID.uuidString
					logger.info("Stored validated access token in session \(sessionUUID.abbreviated)")
				}
			}

			responseFields.append(contentsOf: copyUpstreamHeaders(from: httpResponse, config: config))
			responseFields[.contentLength] = "\(data.count)"

			return RouteResponse(
				status: HTTPResponse.Status(code: httpResponse.statusCode),
				headerFields: responseFields,
				body: data
			)
		} catch {
			let err = JSONRPCMessage.errorResponse(
				id: nil,
				error: .init(code: -32603, message: "Failed to proxy request to OAuth server: \(error.localizedDescription)")
			)
			return .json(err, status: .internalServerError)
		}
	}

	/// Decode the upstream token response, validate the token, and persist it in a session. Returns the session ID.
	private func storeAccessTokenIfValid(
		request: HTTPRouteRequest<Data?>,
		config: OAuthConfiguration,
		data: Data
	) async -> UUID? {
		let sessionUUID: UUID
		if let sessionIDHeader = request.sessionID,
		   let existingSessionUUID = UUID(uuidString: sessionIDHeader) {
			sessionUUID = existingSessionUUID
		} else {
			sessionUUID = UUID()
		}

		guard let tokenResponse = try? JSONDecoder().decode(OAuthTokenResponse.self, from: data),
			  tokenResponse.tokenType.lowercased() == "bearer",
			  await config.validate(token: tokenResponse.accessToken) else {
			return nil
		}

		let expiresIn = tokenResponse.expiresIn ?? (24 * 60 * 60)

		await sessionManager.session(id: sessionUUID).work { session in
			await session.setAccessToken(tokenResponse.accessToken)
			await session.setAccessTokenExpiry(Date().addingTimeInterval(TimeInterval(expiresIn)))
			await session.setIDToken(tokenResponse.idToken)
		}

		if let oauthConfiguration {
			await sessionManager.fetchAndStoreUserInfo(for: sessionUUID, oauthConfiguration: oauthConfiguration)
		}
		return sessionUUID
	}

	/// Copy upstream response headers, filtering hop-by-hop and converting relative Location values.
	private func copyUpstreamHeaders(
		from httpResponse: HTTPURLResponse,
		config: OAuthConfiguration
	) -> HTTPFields {
		let headersToExclude = [
			"transfer-encoding", "connection", "content-encoding",
			"access-control-allow-origin", "access-control-allow-methods",
			"access-control-allow-headers", "access-control-expose-headers",
			"access-control-max-age"
		]

		var responseFields = HTTPFields()
		httpResponse.allHeaderFields.forEach { key, value in
			guard let keyString = key as? String, let valueString = value as? String,
				  !headersToExclude.contains(keyString.lowercased()),
				  let fieldName = HTTPField.Name(keyString) else {
				return
			}
			if fieldName == .location,
			   valueString.hasPrefix("/"),
			   let scheme = config.issuer.scheme,
			   let origin = config.issuer.originString {
				// "//host/path" names a host of its own and takes only the scheme from the issuer.
				let absoluteURL = valueString.hasPrefix("//") ? "\(scheme):\(valueString)" : origin + valueString
				responseFields.append(HTTPField(name: fieldName, value: absoluteURL))
				logger.info("""
					Converted relative Location header '\(valueString.redactedURL)' to absolute: '\(absoluteURL.redactedURL)'
					""")
			} else {
				responseFields.append(HTTPField(name: fieldName, value: valueString))
			}
		}
		return responseFields
	}
}

private extension URL {
	/// This URL with `path` behind its own. `path` is percent-encoded and begins with a slash.
	func appending(encodedPath path: String) -> URL {
		guard var components = URLComponents(url: self, resolvingAgainstBaseURL: true) else { return self }
		var ownPath = components.percentEncodedPath
		while ownPath.hasSuffix("/") { ownPath.removeLast() }
		components.percentEncodedPath = ownPath + path
		return components.url ?? self
	}

	/// This URL with `sent`'s query parameters appended behind its own. Parameters already
	/// present on this URL keep their values, and all values remain percent-encoded as sent
	/// so `%2B` is not turned into `+`.
	func mergingQuery(from sent: URLComponents) -> URL {
		guard var components = URLComponents(url: self, resolvingAgainstBaseURL: true) else { return self }
		let ownDecoded = components.queryItems ?? []
		let ownEncoded = components.percentEncodedQueryItems ?? []
		if ownEncoded.isEmpty {
			components.percentEncodedQuery = sent.percentEncodedQuery
			return components.url ?? self
		}
		let ownNames = Set(ownDecoded.map(\.name))
		var merged = ownEncoded
		for (decoded, encoded) in zip(sent.queryItems ?? [], sent.percentEncodedQueryItems ?? [])
		where !ownNames.contains(decoded.name) {
			merged.append(encoded)
		}
		components.percentEncodedQueryItems = merged
		return components.url ?? self
	}

	/// Scheme, host, and port of this URL, without userinfo, path, query, or fragment.
	var originString: String? {
		guard var components = URLComponents(url: self, resolvingAgainstBaseURL: true),
			  components.scheme != nil,
			  components.host != nil else {
			return nil
		}
		components.user = nil
		components.password = nil
		components.path = ""
		components.query = nil
		components.fragment = nil
		return components.string
	}
}
#endif
