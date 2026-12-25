#if Server
import SwiftCross
import Crypto
import _CryptoExtras
import X509

/// JWKS cache manager to avoid repeated HTTP requests for the same issuer
/// 
/// This actor provides thread-safe caching of JSON Web Key Sets (JWKS) to improve
/// performance by avoiding redundant HTTP requests when validating multiple JWT tokens
/// from the same issuer.
public actor JWKSCache {
    /// Internal cache storage mapping issuer URLs to cached JWKS and timestamp
    private var cache: [URL: (JSONWebKeySet, Date)] = [:]

    /// How long to keep JWKS in cache before refetching (in seconds)
    private let cacheValidityDuration: TimeInterval

    /// How long an issuer has to deliver its JWKS (in seconds)
    internal let fetchTimeLimit: TimeInterval

    /// Initialize a JWKS cache with custom validity duration
    /// - Parameters:
    ///   - cacheValidityDuration: How long to cache JWKS (default: 1 hour)
    ///   - fetchTimeLimit: How many seconds an issuer has to deliver its JWKS (default: 5)
    public init(cacheValidityDuration: TimeInterval = 3600, fetchTimeLimit: TimeInterval = 5) {
        self.cacheValidityDuration = cacheValidityDuration
        self.fetchTimeLimit = fetchTimeLimit
    }

    /// Shared global JWKS cache instance for use across the application
    /// 
    /// Use this shared instance when you want to share JWKS cache across different
    /// parts of your application to maximize cache efficiency.
    public static let shared = JWKSCache()

    /// Get JWKS for an issuer, using cache if available and valid
    /// 
    /// This method first checks if a valid cached JWKS exists for the issuer.
    /// If found and not expired, it returns the cached version. Otherwise,
    /// it fetches a fresh JWKS from the issuer's `.well-known/jwks.json` endpoint.
    /// 
    /// - Parameter issuer: The JWT issuer URL
    /// - Returns: Cached JWKS or fetches new one
    /// - Throws: JWTError if fetch fails
    /// 
    /// ## Usage Example
    /// ```swift
    /// // Use shared cache (recommended for most cases)
    /// let jwks = try await JWKSCache.shared.getJWKS(for: issuerURL)
    /// 
    /// // Or create a custom cache with different TTL
    /// let cache = JWKSCache(cacheValidityDuration: 1800) // 30 minutes
    /// let jwks = try await cache.getJWKS(for: issuerURL)
    /// ```
    func getJWKS(for issuer: URL, forceRefresh: Bool = false) async throws -> JSONWebKeySet {
        try await cachedKeySet(for: issuer, forceRefresh: forceRefresh, now: Date()) { [fetchTimeLimit] in
            try await JSONWebKeySet(fromIssuer: issuer, timeLimit: fetchTimeLimit)
        }
    }

    /// Get the key set published at a JWKS URL (an authorization server's `jwks_uri`),
    /// using the cache if available and valid.
    ///
    /// - Parameters:
    ///   - jwksURL: The URL of the key set
    ///   - forceRefresh: Refetch even if the cached entry is still valid, as after the
    ///     issuer rotated its keys. Entries fetched within the last minute are kept, so
    ///     tokens naming unknown keys cannot make every request fetch.
    ///   - now: The time to judge the age of cached entries and failures by
    /// - Returns: Cached JWKS or a freshly fetched one
    /// - Throws: JWTError if the fetch fails, or failed a moment ago
    func getJWKS(at jwksURL: URL, forceRefresh: Bool = false, now: Date = Date()) async throws -> JSONWebKeySet {
        try await cachedKeySet(for: jwksURL, forceRefresh: forceRefresh, now: now) { [fetchTimeLimit] in
            try await JSONWebKeySet(fromURL: jwksURL, timeLimit: fetchTimeLimit)
        }
    }

    /// The shortest time between two fetches of one key set that a forced refresh allows.
    private static let minimumRefreshInterval: TimeInterval = 60

    /// When each key set was last fetched or attempted, successful or not.
    private var lastFetchAttempt: [URL: Date] = [:]

    /// How long after a failed fetch no other one starts if no usable key set is cached. Tokens
    /// are refused at once in that time. Otherwise every request would wait for an issuer that
    /// does not answer, and they would pile up.
    private static let pauseAfterFailure: TimeInterval = 5

    /// When the last fetch of each key set failed, if it did.
    private var lastFailure: [URL: Date] = [:]

    /// Fetches under way, which concurrent requests for the same key set join.
    private var inFlightFetches: [URL: Task<JSONWebKeySet, Error>] = [:]

    private func cachedKeySet(
        for key: URL,
        forceRefresh: Bool,
        now: Date,
        fetch: @escaping @Sendable () async throws -> JSONWebKeySet
    ) async throws -> JSONWebKeySet {
        if let (jwks, cachedAt) = cache[key], now.timeIntervalSince(cachedAt) < cacheValidityDuration {
            guard forceRefresh else { return jwks }
            // A failed refresh counts too, so unknown key IDs cannot make every request
            // fetch while the authorization server is down or slow.
            let lastFetch = max(cachedAt, lastFetchAttempt[key] ?? cachedAt)
            if now.timeIntervalSince(lastFetch) < Self.minimumRefreshInterval {
                return jwks
            }
        }

        if let inFlight = inFlightFetches[key] {
            return try await inFlight.value
        }

        if let failure = lastFailure[key], (0..<Self.pauseAfterFailure).contains(now.timeIntervalSince(failure)) {
            throw JWTError.jwksFetchFailed
        }

        lastFetchAttempt[key] = now
        let task = Task { try await fetch() }
        inFlightFetches[key] = task
        defer { inFlightFetches[key] = nil }

        do {
            let jwks = try await task.value
            cache[key] = (jwks, Date())
            lastFailure[key] = nil
            return jwks
        } catch {
            // The last usable key set stays cached.
            lastFailure[key] = Date()
            throw error
        }
    }

    /// Seed the cache with a pre-fetched JWKS for an issuer.
    ///
    /// Stores `jwks` as the cached key set for `issuer` so a subsequent
    /// `getJWKS(for:)` returns it without performing a network fetch (subject to
    /// the normal cache-validity window). This is useful for warming the cache
    /// from a key set obtained out-of-band, and for exercising verification in
    /// tests without depending on a live issuer endpoint.
    ///
    /// - Parameters:
    ///   - jwks: The key set to cache.
    ///   - issuer: The issuer URL to associate the key set with.
    ///   - date: The fetch timestamp to record (defaults to now); the entry
    ///     stays valid for `cacheValidityDuration` after this time.
    func seed(_ jwks: JSONWebKeySet, for issuer: URL, at date: Date = Date()) {
        cache[issuer] = (jwks, date)
    }

    /// Clear all cached JWKS entries
    ///
    /// Use this method to force fresh JWKS fetches on the next request.
    func clearCache() {
        cache.removeAll()
        lastFetchAttempt.removeAll()
        lastFailure.removeAll()
    }

    /// Remove a specific issuer from cache
    /// 
    /// Use this method to force a fresh JWKS fetch for a specific issuer
    /// while keeping other cached entries intact.
    /// 
    /// - Parameter issuer: The issuer to remove from cache
    func removeFromCache(issuer: URL) {
        cache.removeValue(forKey: issuer)
        lastFetchAttempt.removeValue(forKey: issuer)
        lastFailure.removeValue(forKey: issuer)
    }
}

/// JSON Web Key Set (JWKS) for signature verification according to RFC 7517
/// 
/// A JWKS is a set of keys containing the public keys that should be used to verify
/// any JWT issued by the authorization server. This structure represents the response
/// from a `.well-known/jwks.json` endpoint.
public struct JSONWebKeySet: Codable, Sendable {
    /// Array of JSON Web Keys in this set
    public let keys: [JSONWebKey]

    /// Initialize a JSON Web Key Set
    /// - Parameter keys: Array of JSON Web Keys
    public init(keys: [JSONWebKey]) {
        self.keys = keys
    }

    /// Get a public key by key ID
    /// 
    /// This method searches through the JWKS to find a key with the specified `kid`
    /// and creates an RSA public key from it. It supports both X.509 certificate-based
    /// and raw RSA parameter-based keys.
    /// 
    /// - Parameter kid: The key ID to look up
    /// - Returns: RSA public key if found and valid, nil otherwise
    public func key(kid: String) -> _RSA.Signing.PublicKey? {
        guard let jwk = keys.first(where: { $0.kid == kid }) else {
            return nil
        }

        return try? jwk.createRSAPublicKey()
    }

    /// Initialize JSONWebKeySet by fetching from an issuer
    /// 
    /// This initializer fetches the JWKS from the issuer's `.well-known/jwks.json`
    /// endpoint. It constructs the URL by appending `.well-known/jwks.json` to the
    /// issuer URL and performs an HTTP GET request.
    /// 
    /// - Parameters:
    ///   - issuer: The JWT issuer URL
    ///   - timeLimit: How many seconds the issuer has to deliver the complete key set
    /// - Throws: JWTError if fetch fails
    public init(fromIssuer issuer: URL, timeLimit: TimeInterval = 5) async throws {
        try await self.init(fromURL: issuer.appendingPathComponent(".well-known/jwks.json"), timeLimit: timeLimit)
    }

    /// Initialize JSONWebKeySet by fetching it from a JWKS URL, such as an
    /// authorization server's `jwks_uri`.
    ///
    /// - Parameters:
    ///   - url: The URL of the key set
    ///   - timeLimit: How many seconds the server has to deliver the complete key set
    /// - Throws: JWTError if fetch fails
    public init(fromURL url: URL, timeLimit: TimeInterval = 5) async throws {
        // JWKSCache controls freshness; the HTTP cache must not hide a key rotation.
        let (data, response) = try await URLSession.uncached.data(for: URLRequest(url: url), timeLimit: timeLimit)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw JWTError.jwksFetchFailed
        }

        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let jwks = try decoder.decode(JSONWebKeySet.self, from: data)
            self = jwks
        } catch {
            throw JWTError.jwksFetchFailed
        }
    }
}
#endif
