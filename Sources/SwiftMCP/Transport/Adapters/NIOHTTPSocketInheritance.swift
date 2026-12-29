//
//  NIOHTTPSocketInheritance.swift
//  SwiftMCP
//
//  Keeps the server's sockets out of the processes this one starts (#491).
//
//  Winsock sockets are inheritable, swift-nio leaves them so, and Foundation's
//  `Process` lets a child inherit every such handle. The child then holds the
//  socket too, and closing it here ends nothing: the port keeps accepting
//  connections, and clients see no end of theirs, until the child exits. The
//  other platforms need nothing here.
//

#if Server
import NIOCore
import NIOPosix
#if os(Windows)
import WinSDK
#endif

extension NIOHTTPServerAdapter {
    /// Binds a listener that no child process inherits.
    static func bindListener(with bootstrap: ServerBootstrap, host: String, port: Int) async throws -> Channel {
        #if os(Windows)
        let address = try SocketAddress.makeAddressResolvingHost(host, port: port)
        let listener = try makePrivateSocket(for: address)
        try startListening(on: listener, at: address)
        return try await bootstrap.withBoundSocket(listener).get()
        #else
        return try await bootstrap.bind(host: host, port: port).get()
        #endif
    }

    /// Turns off inheritance for a connection swift-nio accepted. Has to run on its event loop.
    ///
    /// swift-nio makes this socket, so a child that starts between the accept and this call could
    /// still inherit the connection, but never the port.
    static func keepSocketFromChildProcesses(_ channel: Channel) {
        #if os(Windows)
        _ = try? channel.pipeline.syncOperations.withUnsafeTransportIfAvailable(of: NIOBSDSocket.Handle.self) {
            SetHandleInformation(HANDLE(bitPattern: UInt($0)), DWORD(HANDLE_FLAG_INHERIT), 0)
        }
        #endif
    }

    #if os(Windows)
    /// Opens a TCP socket that is not inheritable from the start. Clearing the flag of an existing
    /// socket is too late for a child process that starts in between.
    static func makePrivateSocket(for address: SocketAddress) throws -> NIOBSDSocket.Handle {
        let flags = DWORD(WSA_FLAG_OVERLAPPED) | DWORD(WSA_FLAG_NO_HANDLE_INHERIT)
        let opened = WSASocketW(address.protocol.rawValue, SOCK_STREAM, 0, nil, 0, flags)
        guard opened != INVALID_SOCKET else {
            throw IOError(winsock: WSAGetLastError(), reason: "socket")
        }
        return opened
    }

    /// Binds the socket and listens, with the settings swift-nio gives its own listeners.
    /// Closes the socket if that fails.
    static func startListening(on listener: NIOBSDSocket.Handle, at address: SocketAddress) throws {
        func check(_ result: Int32, _ reason: String) throws {
            guard result != 0 else { return }
            let error = IOError(winsock: WSAGetLastError(), reason: reason)
            closesocket(listener)
            throw error
        }
        if address.protocol == .inet6 {
            // An IPv6 wildcard serves IPv4 clients too.
            let dualStack = withUnsafeBytes(of: Int32(0)) {
                setsockopt(listener, IPPROTO_IPV6.rawValue, IPV6_V6ONLY,
                           $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
            }
            try check(dualStack, "setsockopt")
        }
        try check(address.withSockAddr { WinSDK.bind(listener, $0, Int32($1)) }, "bind")
        // swift-nio calls `listen` again with its own default; Winsock keeps the first backlog.
        try check(WinSDK.listen(listener, 256), "listen")
    }
    #endif
}
#endif
