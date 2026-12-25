//
//  URLSession+Uncached.swift
//  SwiftMCP
//
//  A session whose answers come from the server, never from the HTTP cache.
//

#if Server
import SwiftCross

extension URLSession {
    /// Like `shared`, but without an HTTP cache.
    ///
    /// The `cachePolicy` of a request is not enough: as of Swift 6.4, FoundationNetworking
    /// ignores it and answers from the session's cache.
    static let uncached: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
}
#endif
