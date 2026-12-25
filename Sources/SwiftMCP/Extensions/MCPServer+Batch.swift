import Foundation

public extension MCPServer {
    /// Processes a batch of JSON-RPC messages sequentially.
    /// - Parameter messages: The messages to handle.
    /// - Returns: An array of response messages.
    func processBatch(_ messages: [JSONRPCMessage]) async -> [JSONRPCMessage] {
        var responses: [JSONRPCMessage] = []
        for message in messages {
            await Session.current?.serverWillReceive(message)
            if let response = await handleMessage(message) {
                responses.append(response)
            }
        }
        return responses
    }

    /// The parameter no longer does anything: a response with an empty result is an answer too,
    /// to a `ping` for example, and is handled like any other.
    @available(*, deprecated, renamed: "processBatch(_:)")
    func processBatch(_ messages: [JSONRPCMessage], ignoringEmptyResponses: Bool) async -> [JSONRPCMessage] {
        await processBatch(messages)
    }
}
