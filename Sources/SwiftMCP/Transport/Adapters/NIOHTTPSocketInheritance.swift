#if Server
import NIOCore
import NIOPosix
#if os(Windows)
import WinSDK
#endif

extension NIOHTTPServerAdapter {
    /// Keeps the listener out of child processes. The initializer runs before the bind, so a child
    /// that starts at any time after that doesn't hold the port.
    static func withPrivateListener(_ bootstrap: ServerBootstrap) -> ServerBootstrap {
        bootstrap.serverChannelInitializer { channel in
            keepSocketFromChildProcesses(channel)
            return channel.eventLoop.makeSucceededVoidFuture()
        }
    }

    /// Keeps a channel's socket out of the processes this one starts. Has to run on its event loop.
    ///
    /// Winsock sockets are inheritable, swift-nio leaves them so, and Foundation's `Process` lets a
    /// child inherit every such handle. The child then holds the socket too, and closing it here ends
    /// nothing: the port keeps accepting connections, and clients see no end of theirs, until the
    /// child exits (#491). Does nothing on other platforms.
    static func keepSocketFromChildProcesses(_ channel: Channel) {
        #if os(Windows)
        _ = try? channel.pipeline.syncOperations.withUnsafeTransportIfAvailable(of: NIOBSDSocket.Handle.self) {
            SetHandleInformation(HANDLE(bitPattern: UInt($0)), DWORD(HANDLE_FLAG_INHERIT), 0)
        }
        #endif
    }
}
#endif
