import Logging

extension Session {
    internal var resourceSubscriptionCount: Int {
        subscribedResourceURIs.union(lineListen?.filter.resourceSubscriptions ?? []).count
    }

    internal func clearResourceSubscriptions() {
        subscribedResourceURIs.removeAll()
        lineListen = nil
    }

    internal func logSubscriptions(_ action: String) {
        Logger(label: "com.cocoanetics.SwiftMCP.Session").info(
            "\(action) session=\(id.abbreviated) subscriptions=\(resourceSubscriptionCount)")
    }
}
