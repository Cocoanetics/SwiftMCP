//
//  AsyncStream+Cancel.swift
//  SwiftMCP
//
//  Tells the producer of a stream that nobody reads it any more.
//

#if Server
extension AsyncStream where Element: Sendable {
    /// Cancels the stream without taking another element from it.
    ///
    /// A stream made with `init(unfolding:onCancel:)` hears of a cancellation only inside
    /// `next()`. A reader that stops between two elements has to call this, or `onCancel`
    /// never runs. Not for a stream whose reader was cancelled while it waited for an
    /// element: that one knows, and its `onCancel` would run twice.
    func cancel() async {
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            for await _ in self { break }
        }.value
    }
}
#endif
