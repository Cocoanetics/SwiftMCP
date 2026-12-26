import SwiftCross

extension URLSessionConfiguration {
    /// On Windows, lets no request wait for a free connection; elsewhere, does nothing.
    ///
    /// A waiting request gets the connection of one that has just ended. libdispatch then may
    /// still be taking down the event source the ended request had on the socket. If the answer
    /// arrives in that moment, Windows reports it to the old source, and to no other until
    /// somebody reads: the new source never fires, and the request fails after its timeout
    /// although the answer is there (#457). libdispatch would have to ask for waiting data when
    /// it registers a source; in December 2026 it did not yet, not on its main branch either.
    func avoidWaitingForConnections() {
        #if os(Windows)
        // For libcurl, 0 is no limit.
        httpMaximumConnectionsPerHost = 0
        #endif
    }
}
