#if Server
import Foundation

extension HTTPSSETransport {
    /// Result of an authorization check.
    public enum AuthorizationResult: Sendable {
        case authorized
        case unauthorized(String)
        case jweNotSupported(String)
    }

    /// A function type that handles authorization of requests.
    public typealias AuthorizationHandler = @Sendable (String?) -> AuthorizationResult

    /// An asynchronous ``AuthorizationHandler``, for checks that need to await, such as
    /// validating a JWT against its issuer's key set with ``JWTTokenValidator``.
    public typealias AsyncAuthorizationHandler = @Sendable (String?) async -> AuthorizationResult

    /// Perform authorization using either the OAuth configuration or the
    /// server's own handler: ``asyncAuthorizationHandler`` when set, else
    /// ``authorizationHandler``.
    func authorize(_ token: String?, sessionID: UUID?) async -> AuthorizationResult {
        // Check for JWE tokens first (5 segments: header.encrypted_key.iv.ciphertext.tag)
        if let jweResult = checkJWERejection(token: token) {
            return jweResult
        }

        // 1. If we have a session ID, check token against session-stored value
        if let id = sessionID, let session = await sessionManager.existingSession(id: id) {
            return await authorizeForExistingSession(token: token, sessionID: id, session: session)
        }

        // 2. If we don't have a sessionID, see if we can locate a session by token.
        if let token, sessionID == nil {
            if await sessionManager.session(forToken: token) != nil {
                return .authorized
            }
        }

        // 3. For tokens without session context, validate them
        if let token {
            let isValid = await validateNewToken(token)
            return isValid ? .authorized : .unauthorized("Invalid token - token exchange required")
        }

        // 4. If OAuth is configured, require authentication
        if oauthConfiguration != nil {
            guard let token = token, !token.isEmpty else {
                return .unauthorized("Authentication required")
            }
            return .unauthorized("Invalid token - token exchange required")
        }

        // 5. Otherwise use legacy handler (for unauthenticated mode)
        return await runAuthorizationHandler(token)
    }

    /// Checks for JWE tokens (5 segments) and returns rejection result if not in proxy mode.
    private func checkJWERejection(token: String?) -> AuthorizationResult? {
        guard let token else { return nil }
        let segments = token.split(separator: ".")
        guard segments.count == 5 else { return nil }

        // JWE token detected - only allow in proxy mode
        if let oauthConfiguration, oauthConfiguration.transparentProxy {
            // In proxy mode, we can handle JWE tokens by proxying them
            return nil
        }

        // In non-proxy mode, JWE tokens are not supported
        let audience = oauthConfiguration?.audience ?? "your-api"
        return .jweNotSupported(
            "Encrypted (JWE) tokens are not supported. "
                + "Use a signed JWT (JWS) with audience=\(audience)"
        )
    }

    /// Authorizes a request against an already-known session.
    private func authorizeForExistingSession(
        token: String?,
        sessionID: UUID,
        session: Session
    ) async -> AuthorizationResult {
        if let stored = await session.accessToken {
            if stored == token, (await session.accessTokenExpiry ?? Date.distantFuture) > Date() {
                await fetchMissingUserInfo(of: session)
                return .authorized
            }

            // A client that refreshed its token keeps its session: validate the new
            // token like a first one and rebind it, as long as the principal is unchanged.
            guard let token,
                  let acceptance = await acceptNewToken(token),
                  await keepsPrincipal(of: session, stored: stored, presented: token, acceptedBy: acceptance) else {
                return .unauthorized("Invalid or expired token")
            }

            await bind(token, acceptedBy: acceptance, to: session)
            return .authorized
        }

        if let token {
            // First time we see a token for this session - validate it before accepting
            if let acceptance = await acceptNewToken(token) {
                await bind(token, acceptedBy: acceptance, to: session)
                await fetchUserInfo(for: sessionID, acceptedBy: acceptance)
                return .authorized
            } else {
                return .unauthorized("Invalid token - token exchange required")
            }
        }

        // No token provided for this session
        // If OAuth is configured, require authentication
        if oauthConfiguration != nil {
            return .unauthorized("Authentication required")
        }
        // Otherwise use legacy handler (for unauthenticated mode)
        return await runAuthorizationHandler(token)
    }

    /// Who accepted a token presented to the transport.
    internal enum TokenAcceptance: Sendable, Equatable {
        /// OAuth validation, or the transparent proxy that issued it; with the subject
        /// validation named, such as the `sub` of an introspection response.
        case oauth(subject: String?)
        /// The server's own authorization handler. Such a credential is the server's
        /// own and is never sent to the issuer.
        case authorizationHandler
    }

    /// Binds a validated token to a session, with the subject its validation named.
    internal func bind(_ token: String, acceptedBy acceptance: TokenAcceptance, to session: Session) async {
        await session.setAccessToken(token)
        await session.setAccessTokenExpiry(sessionTokenExpiry(for: token))
        if case .oauth(let subject) = acceptance {
            await session.setAccessTokenSubject(subject)
            await session.continueUserInfoRetry(with: token)
        } else {
            await session.setAccessTokenSubject(nil)
        }
    }

    /// Fetches the session's user info from the issuer, for a token OAuth accepted only:
    /// a credential the server's own handler accepted stays on the server.
    internal func fetchUserInfo(for sessionID: UUID, acceptedBy acceptance: TokenAcceptance) async {
        guard case .oauth = acceptance, let oauthConfiguration else {
            return
        }
        await sessionManager.fetchAndStoreUserInfo(for: sessionID, oauthConfiguration: oauthConfiguration)
    }

    /// Fetches user info that was not there in time when the session's token was bound.
    private func fetchMissingUserInfo(of session: Session) async {
        guard let oauthConfiguration else { return }
        await sessionManager.fetchMissingUserInfo(of: session, oauthConfiguration: oauthConfiguration)
    }

    /// Whether a token presented on a session speaks for the same subject as the token the
    /// session holds. The stored subject is its JWT `sub`, else the subject its validation
    /// named, else the session's user info. The presented one is its JWT `sub`, else, for a
    /// token OAuth accepted, the subject its validation named, else what the issuer's userinfo
    /// endpoint returns for it (in ``OAuthConfiguration/Mode/proxy`` only). A token the
    /// server's own handler accepted is never sent to the issuer. When either subject cannot
    /// be established the replacement is refused. The same token presented again, after its
    /// binding expired, keeps the principal by definition.
    internal func keepsPrincipal(
        of session: Session,
        stored: String,
        presented: String,
        acceptedBy acceptance: TokenAcceptance
    ) async -> Bool {
        if stored == presented {
            return true
        }
        guard let storedSubject = await storedSubject(of: session, token: stored),
              let presentedSubject = await subject(of: presented, acceptedBy: acceptance) else {
            return false
        }
        return storedSubject == presentedSubject
    }

    private func storedSubject(of session: Session, token: String) async -> String? {
        if let subject = (try? JSONWebToken(token: token))?.payload.sub {
            return subject
        }
        if let subject = await session.accessTokenSubject {
            return subject
        }
        await fetchMissingUserInfo(of: session)
        return await session.userInfo?.sub
    }

    private func subject(of token: String, acceptedBy acceptance: TokenAcceptance) async -> String? {
        if let subject = (try? JSONWebToken(token: token))?.payload.sub {
            return subject
        }
        guard case .oauth(let subject) = acceptance else {
            return nil
        }
        if let subject {
            return subject
        }
        return await oauthConfiguration?.fetchUserInfo(token: token)?.sub
    }

    /// How long a session may keep using a token it validated: until the token's own
    /// `exp` when it is a JWT that names one, else for 24 hours.
    internal func sessionTokenExpiry(for token: String, now: Date = Date()) -> Date {
        if let jwt = try? JSONWebToken(token: token), let expiry = jwt.payload.exp {
            return expiry
        }
        return now.addingTimeInterval(24 * 60 * 60)
    }

    /// The server's own verdict on a token: ``asyncAuthorizationHandler`` when set,
    /// else ``authorizationHandler``.
    internal func runAuthorizationHandler(_ token: String?) async -> AuthorizationResult {
        if let asyncAuthorizationHandler {
            return await asyncAuthorizationHandler(token)
        }
        return authorizationHandler(token)
    }

    /// Validate a new token using OAuth configuration or authorization handler
    internal func validateNewToken(_ token: String) async -> Bool {
        await acceptNewToken(token) != nil
    }

    /// Validates a new token like ``validateNewToken(_:)``, telling who accepted it;
    /// `nil` when nobody did.
    internal func acceptNewToken(_ token: String) async -> TokenAcceptance? {
        // If we have OAuth configuration, use its validation
        if let oauthConfiguration {
            // In transparent proxy mode, only accept tokens that are already stored in a session
            // This ensures we only trust tokens that came through our proxy
            if oauthConfiguration.transparentProxy {
                // Check if this token is already stored in any session
                if let session = await sessionManager.session(forToken: token) {
                    return .oauth(subject: await session.accessTokenSubject)
                }
            }

            // Try OAuth validation for non-proxy mode
            let validation = await oauthConfiguration.validation(of: token)
            if validation.isValid {
                return .oauth(subject: validation.subject)
            }

            // The server's own credentials, when it keeps them next to OAuth.
            if oauthConfiguration.fallsBackToAuthorizationHandler,
               case .authorized = await runAuthorizationHandler(token) {
                return .authorizationHandler
            }

            return nil
        }

        // Fallback to authorization handler
        switch await runAuthorizationHandler(token) {
        case .authorized:
            return .authorizationHandler
        case .unauthorized:
            return nil
        case .jweNotSupported:
            return nil
        }
    }
}
#endif
