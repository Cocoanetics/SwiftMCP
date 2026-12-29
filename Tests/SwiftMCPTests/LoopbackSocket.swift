//
//  LoopbackSocket.swift
//  SwiftMCP
//
//  The blocking TCP calls of the test servers and clients that work without
//  swift-nio. Winsock spells most of them differently from POSIX; the
//  differences stay in this file.
//

#if Server
import Foundation

#if canImport(Glibc)
import Glibc
private let streamSocket = Int32(SOCK_STREAM.rawValue) // An enum case on glibc only.
#elseif canImport(Musl)
import Musl
private let streamSocket = SOCK_STREAM
#elseif canImport(Android)
import Android
private let streamSocket = SOCK_STREAM
#elseif canImport(Bionic)
import Bionic
private let streamSocket = SOCK_STREAM
#elseif os(Windows)
import WinSDK
private let streamSocket = SOCK_STREAM
#else
import Darwin
private let streamSocket = SOCK_STREAM
#endif

#if os(Windows)
typealias LoopbackSocket = SOCKET
private typealias AddressLength = Int32
#else
typealias LoopbackSocket = Int32
private typealias AddressLength = socklen_t
#endif

// Every failure here is `EIO`: on Windows `POSIXError` has no socket codes.

/// Opens a TCP socket that is neither bound nor connected.
func openStreamSocket() throws -> LoopbackSocket {
    #if os(Windows)
    guard winsockStartup == 0 else { throw POSIXError(.EIO) }
    let opened = socket(AF_INET, streamSocket, 0)
    guard opened != INVALID_SOCKET else { throw POSIXError(.EIO) }
    #else
    let opened = socket(AF_INET, streamSocket, 0)
    guard opened >= 0 else { throw POSIXError(.EIO) }
    #endif
    return opened
}

func closeSocket(_ socket: LoopbackSocket) {
    #if os(Windows)
    closesocket(socket)
    #else
    close(socket)
    #endif
}

/// Ends both directions of a connection. A thread that waits for its next bytes returns.
func shutDownSocket(_ socket: LoopbackSocket) {
    #if os(Windows)
    shutdown(socket, SD_BOTH)
    #else
    shutdown(socket, Int32(SHUT_RDWR))
    #endif
}

/// Binds a TCP socket to an ephemeral port on 127.0.0.1, without `SO_REUSEADDR`,
/// so the kernel never hands out a port another socket still holds.
func bindLoopbackSocket() throws -> (socket: LoopbackSocket, port: Int) {
    let opened = try openStreamSocket()
    let bound = withLoopbackAddress(port: 0) { bind(opened, $0, $1) }
    guard bound == 0, let port = boundPort(of: opened) else {
        closeSocket(opened)
        throw POSIXError(.EIO)
    }
    return (opened, port)
}

/// One blocking connect to 127.0.0.1:`port`; `true` when a listener completed the handshake.
///
/// The system can pick `port` itself as the client's own port once no listener has it. TCP then
/// connects the socket to itself, which is not a listener's answer.
func connectToLoopback(_ socket: LoopbackSocket, port: Int) -> Bool {
    #if os(Windows)
    failFastWhenRefused(socket)
    #endif
    guard withLoopbackAddress(port: port, { connect(socket, $0, $1) }) == 0 else { return false }
    return boundPort(of: socket) != port
}

/// Waits for the next connection; `nil` when `accept` failed.
func acceptConnection(on listener: LoopbackSocket) -> LoopbackSocket? {
    let connection = accept(listener, nil, nil)
    #if os(Windows)
    return connection == INVALID_SOCKET ? nil : connection
    #else
    return connection < 0 ? nil : connection
    #endif
}

/// Waits for bytes and returns how many arrived: 0 at the end of the stream, negative on an error.
func receiveBytes(from socket: LoopbackSocket, into buffer: inout [UInt8]) -> Int {
    buffer.withUnsafeMutableBytes {
        #if os(Windows)
        Int(recv(socket, $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count), 0))
        #else
        read(socket, $0.baseAddress, $0.count)
        #endif
    }
}

/// Sends all bytes; `false` when the connection ended before that.
@discardableResult
func sendBytes(_ bytes: [UInt8], to socket: LoopbackSocket) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let count = bytes[offset...].withUnsafeBytes {
            #if os(Windows)
            Int(send(socket, $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count), 0))
            #else
            write(socket, $0.baseAddress, $0.count)
            #endif
        }
        guard count > 0 else { return false }
        offset += count
    }
    return true
}

/// Closes the port of a listener whose connections another thread accepts.
///
/// The descriptor's number stays taken until that thread closes it. If it became free here, the
/// next server could get it, and the thread, on its way back to `accept`, would take that server's clients.
///
/// Windows can't swap the socket behind a number. There a last connection wakes the thread,
/// which closes the port itself, so the caller has to have told it to end.
func stopListening(on listener: LoopbackSocket) {
    guard let placeholder = try? openStreamSocket() else { return }
    #if os(Windows)
    if let port = boundPort(of: listener) { _ = connectToLoopback(placeholder, port: port) }
    #else
    shutDownSocket(listener) // Ends a waiting `accept` on Linux.
    dup2(placeholder, listener) // And on Apple platforms.
    #endif
    closeSocket(placeholder)
}

#if os(Windows)
/// Lets a connection attempt end with the first refusal. Windows otherwise repeats it for about
/// two seconds before it reports that a port is closed. Without effect if Windows refuses the setting.
private func failFastWhenRefused(_ socket: LoopbackSocket) {
    // SIO_TCP_INITIAL_RTO and its TCP_INITIAL_RTO_PARAMETERS: a 16-bit round-trip time, the number
    // of repetitions and a byte of padding. 0xFFFF is TCP_INITIAL_RTO_UNSPECIFIED_RTT (leaving the
    // initial RTT at Windows' default for live listeners) and 0xFE is
    // TCP_INITIAL_RTO_NO_SYN_RETRANSMISSIONS. Swift imports none of them. libuv sets the same
    // values for loopback connections.
    let setInitialRetransmission: DWORD = 0x9800_0011
    var parameters: [UInt8] = [0xFF, 0xFF, 0xFE, 0]
    var returned: DWORD = 0
    _ = WSAIoctl(socket, setInitialRetransmission, &parameters, DWORD(parameters.count), nil, 0, &returned, nil, nil)
}

/// Makes a listener leave connection attempts unanswered until it accepts them.
/// Has to be called before `listen`.
func holdConnectionAttempts(of listener: LoopbackSocket) -> Bool {
    withUnsafeBytes(of: Int32(1)) {
        setsockopt(listener, SOL_SOCKET, SO_CONDITIONAL_ACCEPT,
                   $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
    } == 0
}
#endif

private func withLoopbackAddress(port: Int, _ body: (UnsafePointer<sockaddr>, AddressLength) -> Int32) -> Int32 {
    var address = sockaddr_in()
    #if os(Windows)
    address.sin_family = ADDRESS_FAMILY(AF_INET)
    #else
    address.sin_family = sa_family_t(AF_INET)
    #endif
    address.sin_port = UInt16(port).bigEndian
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, AddressLength(MemoryLayout<sockaddr_in>.size))
        }
    }
}

private func boundPort(of socket: LoopbackSocket) -> Int? {
    var address = sockaddr_in()
    var length = AddressLength(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
    }
    return result == 0 ? Int(UInt16(bigEndian: address.sin_port)) : nil
}
#endif
