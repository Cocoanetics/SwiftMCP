#if Server
import Foundation

#if canImport(Network)

extension TCPBonjourTransport {
    /// Broadcasts a log message to connected sessions.
    /// - Parameters:
    ///   - message: The log message to broadcast.
    ///   - onlyToSessionsThatAsked: When `true`, only sessions whose client asked for
    ///     log messages via `logging/setLevel` (``Session/hasRequestedLogging``) receive
    ///     the broadcast. Defaults to `false`, sending to every session at or above its
    ///     ``Session/minimumLogLevel``.
    public func broadcastLog(_ message: LogMessage, onlyToSessionsThatAsked: Bool = false) async {
        await sessionManager.broadcastLog(message, onlyToSessionsThatAsked: onlyToSessionsThatAsked)
    }

    /// Broadcasts a tools list-changed notification to all connected sessions.
    public func broadcastToolsListChanged() async {
        await sessionManager.broadcastToolsListChanged()
    }

    /// Broadcasts a resources list-changed notification to all connected sessions.
    public func broadcastResourcesListChanged() async {
        await sessionManager.broadcastResourcesListChanged()
    }

    /// Broadcasts a prompts list-changed notification to all connected sessions.
    public func broadcastPromptsListChanged() async {
        await sessionManager.broadcastPromptsListChanged()
    }

    /// Broadcasts a resource-updated notification to all connected sessions.
    /// - Parameter uri: The URI of the resource that was updated.
    public func broadcastResourceUpdated(uri: URL) async {
        await sessionManager.broadcastResourceUpdated(uri: uri)
    }
}
#endif
#endif
