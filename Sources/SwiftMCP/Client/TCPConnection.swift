#if Client
import Foundation

#if canImport(Network)
import Network
import Logging

/// A newline-delimited TCP connection used by MCPServerProxy.
public final actor TCPConnection: StdioConnection {
    private actor OneShot {
        private var hasRun = false

        func run(_ action: () -> Void) {
            guard !hasRun else { return }
            hasRun = true
            action()
        }
    }

    /// One discovered MCP service, decoupled from `NWBrowser.Result`.
    ///
    /// The selection rules are pure over this type so they stay unit-testable —
    /// `NWBrowser.Result` cannot be constructed by a test, so selecting directly
    /// over it would silently delete discovery's only test coverage.
    internal struct DiscoveredService: Sendable, Equatable {
        let instanceName: String
        let endpoint: NWEndpoint
        let txtRecord: BonjourTXTRecord?
        let isLoopback: Bool

        init(instanceName: String, endpoint: NWEndpoint, txtRecord: BonjourTXTRecord? = nil, isLoopback: Bool) {
            self.instanceName = instanceName
            self.endpoint = endpoint
            self.txtRecord = txtRecord
            self.isLoopback = isLoopback
        }

        /// Builds a service from a browse result, or `nil` for non-Bonjour endpoints.
        init?(result: NWBrowser.Result) {
            guard case .service(let name, _, _, _) = result.endpoint else { return nil }
            self.instanceName = name
            self.endpoint = result.endpoint
            if case .bonjour(let record) = result.metadata {
                var entries = [String: String]()
                for key in record.dictionary.keys { entries[key] = record[key] }
                self.txtRecord = entries.isEmpty ? nil : BonjourTXTRecord(entries: entries)
            } else {
                self.txtRecord = nil
            }
            self.isLoopback = result.interfaces.contains { $0.type == .loopback }
        }
    }

    private let config: MCPServerTcpConfig
    private let logger = Logger(label: "com.cocoanetics.SwiftMCP.Client.TCPConnection")
    private let queue = DispatchQueue(label: "com.cocoanetics.SwiftMCP.Client.TCPConnection")

    private var connection: NWConnection?
    private var browser: NWBrowser?

    public init(config: MCPServerTcpConfig) {
        self.config = config
    }

    public func start() async throws {
        guard connection == nil else { return }
        let endpoint = try await resolveEndpoint()
        let parameters = makeParameters()
        let connection = NWConnection(to: endpoint, using: parameters)
        self.connection = connection

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let oneShot = OneShot()
            connection.stateUpdateHandler = { state in
                Task {
                    switch state {
                    case .ready:
                        await oneShot.run {
                            continuation.resume()
                        }
                    case .failed(let error):
                        await oneShot.run {
                            continuation.resume(throwing: error)
                        }
                    case .cancelled:
                        await oneShot.run {
                            continuation.resume(throwing: CancellationError())
                        }
                    default:
                        break
                    }
                }
            }

            connection.start(queue: queue)
        }
    }

    public func lines() async -> AsyncThrowingStream<String, Error> {
        let connection = self.connection
        return AsyncThrowingStream { continuation in
            guard let connection else {
                continuation.finish(throwing: MCPServerProxyError.communicationError("TCP connection not started"))
                return
            }

            // One framer per stream; only the connection's queue touches it.
            Self.receiveNext(connection: connection, framer: LineFramer(), continuation: continuation)
        }
    }

    /// Sends `data`, suspending until the network stack has processed it.
    ///
    /// - Throws: ``MCPServerProxyError/communicationError(_:)`` when the connection is
    ///   not started, or the underlying error when the send completes with a failure,
    ///   so callers awaiting a reply can fail instead of hanging.
    public func write(_ data: Data) async throws {
        guard let connection else {
            throw MCPServerProxyError.communicationError("TCP connection not started")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { [logger] error in
                if let error {
                    logger.error("TCP send failed: \(error)")
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    public func stop() async {
        connection?.cancel()
        connection = nil
        browser?.cancel()
        browser = nil
    }

    private func makeParameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        // Detect half-dead links (peer gone without FIN, sleeping Mac, NAT timeout)
        // proactively instead of only when a later write fails.
        if let tcpOptions = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 30
            tcpOptions.keepaliveInterval = 10
            tcpOptions.keepaliveCount = 3
        }
        if config.preferIPv4,
           let ipOptions = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        return parameters
    }

    private func resolveEndpoint() async throws -> NWEndpoint {
        switch config.endpoint {
        case .direct(let host, let port):
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw MCPServerProxyError.communicationError("Invalid TCP port: \(port)")
            }
            return .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        case .bonjour:
            return try await resolveBonjourEndpoint()
        }
    }

    /// Browses for the configured service and returns its endpoint.
    ///
    /// One browser, not one per service type — there is only one service type now.
    /// The descriptor depends on the scope, because the two cannot be combined:
    /// `.bonjourWithTXTRecord` delivers TXT but cannot see local-only registrations,
    /// while plain `.bonjour` sees them but reports no metadata. That splits along
    /// exactly the right line — the scope that needs TXT for filtering is the one
    /// where TXT works, and the scope where it doesn't is a named lookup that
    /// fast-connects without it.
    private func resolveBonjourEndpoint() async throws -> NWEndpoint {
        let scope = config.scope
        let descriptor: NWBrowser.Descriptor = scope.isLocalOnly
            ? .bonjour(type: MCPBonjour.serviceType, domain: scope.domain)
            : .bonjourWithTXTRecord(type: MCPBonjour.serviceType, domain: scope.domain)
        let browser = NWBrowser(for: descriptor, using: makeParameters())
        self.browser = browser

        let derivedName = config.derivedInstanceName
        let baseName = config.baseInstanceName

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NWEndpoint, Error>) in
            let oneShot = OneShot()
            let finish: @Sendable (Result<NWEndpoint, Error>) -> Void = { result in
                Task {
                    await oneShot.run {
                        Task { await self.finishBonjour(result, continuation: continuation) }
                    }
                }
            }

            browser.browseResultsChangedHandler = { results, _ in
                let services = results.compactMap(DiscoveredService.init(result:))
                do {
                    if let match = try Self.selectService(
                        from: services, derivedName: derivedName, scope: scope
                    ) {
                        finish(.success(match.endpoint))
                    }
                } catch {
                    // Ambiguity is decided the moment the results arrive; there is
                    // nothing to gain by waiting out the timeout to report it.
                    finish(.failure(error))
                }
            }

            browser.stateUpdateHandler = { state in
                guard case .failed(let error) = state else { return }
                finish(.failure(error))
            }

            browser.start(queue: queue)

            if config.timeout > 0 {
                Task {
                    let delay = UInt64(config.timeout * 1_000_000_000)
                    // A cancelled sleep means the browse ended; nothing to time out.
                    do { try await Task.sleep(nanoseconds: delay) } catch { return }
                    finish(.failure(MCPServerProxyError.serviceNotFound(instanceName: baseName)))
                }
            }
        }
    }

    /// Picks the service to connect to, or `nil` to keep browsing.
    ///
    /// Pure over ``DiscoveredService`` so it can be tested without a live network.
    ///
    /// - Throws: ``MCPServerProxyError/ambiguousService(candidates:)`` when a
    ///   *nameless* browse sees more than one candidate. A named lookup cannot be
    ///   ambiguous: mDNS enforces instance-name uniqueness per (type, domain) by
    ///   conflict-renaming, so one exact match is the answer the moment it arrives.
    ///   That is what lets a named lookup connect immediately rather than waiting
    ///   out a settle period.
    internal static func selectService(
        from services: [DiscoveredService],
        derivedName: String?,
        scope: DiscoveryScope
    ) throws -> DiscoveredService? {
        // At local scope, anything not reachable on loopback is not ours.
        let candidates = scope.isLocalOnly ? services.filter(\.isLoopback) : services

        if let derivedName {
            // Every scope derives the advertised name symmetrically, so an exact
            // match is the whole rule. mDNS guarantees instance names are unique
            // per (type, domain) — it renames conflicts — so one match is the
            // answer the moment it arrives, with no settle period to wait out.
            return candidates.first { $0.instanceName.matchesInstanceName(derivedName) }
        }

        // Nameless browse: only unambiguous when exactly one service is in scope.
        guard !candidates.isEmpty else { return nil }
        guard candidates.count == 1 else {
            throw MCPServerProxyError.ambiguousService(
                candidates: candidates.map(\.instanceName).sorted()
            )
        }
        return candidates[0]
    }

    private func finishBonjour(
        _ result: Result<NWEndpoint, Error>,
        continuation: CheckedContinuation<NWEndpoint, Error>
    ) async {
        browser?.cancel()
        browser = nil
        continuation.resume(with: result)
    }

    /// Frames lines inside the receive callbacks and yields them there.
    ///
    /// The callbacks run in order on the connection's serial queue. Hopping each
    /// read into a task before framing it lost that order: a later read could be
    /// framed first, so a reply overtook the progress notification sent before
    /// it, and a line split across reads was spliced with another one.
    private static func receiveNext(
        connection: NWConnection,
        framer: LineFramer,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                framer.append(data)
                for line in framer.extractLines() {
                    continuation.yield(line)
                }
            }

            if let error {
                continuation.finish(throwing: error)
                return
            }

            if isComplete {
                if let remaining = framer.remainder() {
                    continuation.yield(remaining)
                }
                continuation.finish()
                return
            }

            receiveNext(connection: connection, framer: framer, continuation: continuation)
        }
    }
}
#else

/// Stub implementation for platforms without Network framework.
public final actor TCPConnection: StdioConnection {
    public init(config: MCPServerTcpConfig) {
    }

    public func start() async throws {
        throw MCPServerProxyError.unsupportedPlatform("TCP connections require the Network framework.")
    }

    public func lines() async -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(
                throwing: MCPServerProxyError.unsupportedPlatform(
                    "TCP connections require the Network framework."
                )
            )
        }
    }

    public func write(_ data: Data) async throws {
        throw MCPServerProxyError.unsupportedPlatform("TCP connections require the Network framework.")
    }

    public func stop() async {
    }
}
#endif
#endif
