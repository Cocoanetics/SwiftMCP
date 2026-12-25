#if Server
import Foundation
import HTTPTypes

/// Legacy SSE protocol routes (`/sse`, `/messages/:sessionID`).
///
/// - Note: The HTTP+SSE transport (`2024-11-05`) is deprecated in favor of
///   Streamable HTTP (`/mcp`); these routes remain for legacy clients only.
extension HTTPSSETransport {

	/// Returns the legacy SSE protocol routes.
	func legacySSERoutes() -> [HTTPRoute] {
		[
			// GET /sse — SSE connection (legacy protocol)
			HTTPRoute(.get, "/sse", calling: HTTPSSETransport.handleSSE),

			// Non-GET on /sse → 405
			HTTPRoute(method: nil, pathPattern: "/sse",
				handler: { (_: HTTPSSETransport, _: HTTPRouteRequest<Data?>) in RouteResponse(status: .methodNotAllowed) }),

			// POST /messages/:sessionID — legacy message endpoint
			HTTPRoute(.post, "/messages/:sessionID", calling: HTTPSSETransport.handleMessages),

			// Non-POST on /messages/* → 405
			HTTPRoute(method: nil, pathPattern: "/messages/:sessionID",
				handler: { (_: HTTPSSETransport, _: HTTPRouteRequest<Data?>) in RouteResponse(status: .methodNotAllowed) })
		]
	}

	// MARK: - Handler Implementations

	/// Handle POST /messages/:sessionID — legacy message endpoint.
	func handleMessages(request: HTTPRouteRequest<Data?>) async throws -> RouteResponse {

		// Extract client ID from URL path
		guard let components = URLComponents(string: request.uri),
			  let idString = components.path.components(separatedBy: "/").last,
			  let sessionID = UUID(uuidString: idString),
			  components.path.hasPrefix("/messages/") else {
			logger.warning("Invalid message endpoint URL format: \(request.uri.redactedURL)")
			return RouteResponse(status: .badRequest)
		}

		guard let session = await sessionManager.existingSession(id: sessionID) else {
			logger.warning("Rejected message for unknown legacy SSE session \(sessionID.abbreviated)")
			return textResponse(status: .notFound, body: "Unknown session. Connect to /sse first.")
		}

		// Check authorization
		if let authError = await authorizeRequest(request, token: request.bearerToken, authSessionID: sessionID) {
			return authError
		}

		guard let body = request.body else {
			return RouteResponse(status: .badRequest)
		}

		do {
			let messages = try JSONRPCMessage.decodeMessages(from: body)
			if await sessionNeedsInitialize(session), !SessionInitializationGate.batchStartsWithPreInitMethod(messages) {
				logger.warning("Rejected legacy SSE request for uninitialized session \(sessionID.abbreviated)")
				return textResponse(
					status: .badRequest,
					body: "Session not initialized. Send initialize first.",
					sessionID: sessionID
				)
			}

			// Gate batches by the negotiated version, exactly as `/mcp` does — so a
			// revision that removed batching is rejected on this endpoint too.
			if let batchError = await batchingRejectionResponse(
				body: body,
				request: request,
				messages: messages,
				sessionID: sessionID
			) {
				logger.warning("Rejected legacy SSE batch on a no-batching protocol version (\(sessionID.abbreviated))")
				return batchError
			}

			// Its client disconnected since the request was admitted: as had it come after.
			guard await dispatchLegacyMessages(messages, session: session, origin: origin(of: request)) else {
				return textResponse(status: .notFound, body: "Unknown session. Connect to /sse first.")
			}
		} catch {
			logger.error("Failed to decode JSON-RPC message in SSE context: \(error)")
		}

		return RouteResponse(status: .accepted)
	}

	/// Dispatch decoded legacy-SSE messages. Replies are delivered asynchronously
	/// on the session's general SSE stream (the POST itself returns `202`).
	///
	/// The general stream is bound as the outbound scope for the duration of
	/// dispatch, so a tool's mid-call notifications land there too. Dispatch goes
	/// through the connected ``MCPDispatcher`` (decoupled mode) or the transport's
	/// own server (server-coupled mode) via ``processInbound(_:origin:)``.
	///
	/// Returns whether they ran: none does for a client disconnected since the request was
	/// admitted, checked as the work begins.
	private func dispatchLegacyMessages(
		_ messages: [JSONRPCMessage],
		session: Session,
		origin: HTTPRequestOrigin
	) async -> Bool {
		await session.recordReceivedMessage()
		let generalStreamContext = await sessionManager.primaryGeneralStreamID(for: session.id)
			.map { OutboundStreamContext(streamID: $0, kind: .general) }

		guard let responses = await session.workUnlessDisconnected(onStream: generalStreamContext, { _ in
			await self.processInbound(messages, origin: origin)
		}) else {
			return false
		}

		if let generalStreamID = generalStreamContext?.streamID {
			for response in responses {
				_ = try? await self.sendJSONRPC(response, to: generalStreamID)
			}
		}
		return true
	}

	// MARK: - Helpers

	/// Construct the endpoint URL for the legacy SSE protocol.
	func endpointUrl(from request: HTTPRouteRequest<Data?>, sessionID: UUID) -> URL? {
		var components = URLComponents()

		if let host = request.header("Host") {
			components.host = host
		} else if let remoteAddress = request.header("X-Forwarded-Host") {
			components.host = remoteAddress
		} else {
			components.host = self.host
		}

		if let proto = request.header("X-Forwarded-Proto") {
			components.scheme = proto
		} else {
			components.scheme = "http"
		}

		if let port = request.header("X-Forwarded-Port") {
			components.port = Int(port)
		} else if let host = components.host, host.contains(":") {
			let parts = host.split(separator: ":")
			components.host = String(parts[0])
			components.port = Int(parts[1])
		} else {
			components.port = self.port
		}

		components.path = "/messages/\(sessionID.uuidString)"

		if components.port == 80, components.scheme == "http" {
			components.port = nil
		} else if components.port == 443, components.scheme == "https" {
			components.port = nil
		}

		return components.url
	}
}
#endif
