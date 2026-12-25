#if Server
import Foundation

extension HTTPSSETransport {
    /// Broadcast a log message to connected clients.
    /// - Parameters:
    ///   - message: The log message to broadcast.
    ///   - onlyToSessionsThatAsked: When `true`, only sessions whose client asked for
    ///     log messages via `logging/setLevel` (``Session/hasRequestedLogging``) receive
    ///     the broadcast. Defaults to `false`, sending to every session at or above its
    ///     ``Session/minimumLogLevel``.
    public func broadcastLog(_ message: LogMessage, onlyToSessionsThatAsked: Bool = false) async {
        // Send to connected sessions, filtered by their minimumLogLevel (and opt-in when requested)
        await sessionManager.broadcastLog(message, onlyToSessionsThatAsked: onlyToSessionsThatAsked)
    }

    /// Broadcast a tools list-changed notification to all connected clients.
    public func broadcastToolsListChanged() async {
        await sessionManager.broadcastToolsListChanged()
    }

    /// Broadcast a resources list-changed notification to all connected clients.
    public func broadcastResourcesListChanged() async {
        await sessionManager.broadcastResourcesListChanged()
    }

    /// Broadcast a prompts list-changed notification to all connected clients.
    public func broadcastPromptsListChanged() async {
        await sessionManager.broadcastPromptsListChanged()
    }

    /// Broadcast a resource-updated notification to all connected clients.
    /// - Parameter uri: The URI of the resource that was updated.
    public func broadcastResourceUpdated(uri: URL) async {
        await sessionManager.broadcastResourceUpdated(uri: uri)
    }
}
#endif
