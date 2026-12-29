import SwiftCross

extension URLSession {
    /// On affected Windows toolchains, use SwiftCross's origin-aware pool while
    /// collecting the entire body. Its pool creates another session when all
    /// places are occupied; an open event stream must never queue a POST.
    func swiftMCPData(for request: URLRequest) async throws -> (Data, URLResponse) {
        #if os(Windows) && compiler(<6.5)
        if delegate == nil {
            return try await collectedStreamingData(for: request)
        }
        #if Server
        // Forwarding needs only redirect refusal. Do not opt arbitrary session
        // delegates into an API that does not forward authentication or data callbacks.
        if let redirectDelegate = delegate as? NoRedirectDelegate {
            return try await collectedStreamingData(for: request, delegate: redirectDelegate)
        }
        #endif
        #endif
        return try await data(for: request)
    }

    /// Kept separate so body collection and cancellation can be tested on the
    /// host too. Production callers select it only through `swiftMCPData`.
    func collectedStreamingData(
        for request: URLRequest,
        delegate: (any URLSessionTaskDelegate)? = nil,
        didReceiveBody: (@Sendable () -> Void)? = nil
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let (bytes, response) = try await bytes(for: request, delegate: delegate)
        defer { bytes.task.cancel() }
        var body = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            // The internal observer lets cancellation tests wait for actual
            // consumption rather than merely the server accepting a request.
            if body.isEmpty { didReceiveBody?() }
            body.append(byte)
        }
        try Task.checkCancellation()
        return (body, response)
    }
}
