import Foundation

/// Whether the session knows what its client subscribed to. SwiftMCP's own dispatch records it, but
/// a server with its own ``MCPServer/handleMessage(_:)`` can answer the requests for it itself, as a
/// relay to another server does. Then only that server knows, so what it sends is not held back.
extension Session {
    /// The requests with which a client says which resource updates it wants.
    private static let subscriptionRequests: Set<String> = [
        "resources/subscribe", ModernRequestMethods.subscriptionsListen
    ]

    /// Whether SwiftMCP's own dispatch answers this client, and got each of its subscription
    /// requests. Before the first of them, the client asked for nothing.
    var knowsSubscriptions: Bool {
        subscriptionsKeptByServer == 0
    }

    /// Whether the client is subscribed to `resource` itself.
    func isSubscribed(to resource: ResourceURI) -> Bool {
        subscribedResourceURIs.contains(resource)
            || lineListen?.filter.resourceSubscriptions.contains(resource) == true
    }

    /// The server is about to get `message`. A subscription request counts as kept from SwiftMCP's
    /// own dispatch until that gets it too.
    func serverWillReceive(_ message: JSONRPCMessage) {
        if case .request(let request) = message, Self.subscriptionRequests.contains(request.method) {
            subscriptionsKeptByServer = (subscriptionsKeptByServer ?? 0) + 1
        }
    }

    /// SwiftMCP's own dispatch is about to answer `request`.
    func dispatchWillAnswer(_ request: JSONRPCMessage.JSONRPCRequestData) async {
        #if Server
        // Over HTTP a modern request has this session to itself: the client listens on another one.
        if Self.currentStreamContext?.kind == .request, await RequestContext.current?.modernProfile != nil {
            return
        }
        #endif
        let kept = subscriptionsKeptByServer ?? 0
        subscriptionsKeptByServer = Self.subscriptionRequests.contains(request.method) ? max(0, kept - 1) : kept
    }
}
