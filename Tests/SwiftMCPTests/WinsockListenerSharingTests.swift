//
//  WinsockListenerSharingTests.swift
//  SwiftMCP
//
//  The Winsock rules `NIOHTTPServerAdapter` relies on when it leaves
//  `SO_REUSEADDR` off its Windows listeners. They need no swift-nio, so they run
//  in the part of the Windows CI job that has to pass, which the server tests
//  don't reach (#429). Once they do, `HTTPTransportBindFailureTests` covers the
//  same rules through the adapter.
//

#if os(Windows)
import Testing
import WinSDK

@Suite("Winsock listener sharing", .serialized)
struct WinsockListenerSharingTests {

    @Test("Beside its own wildcard listener a process can bind the loopback addresses, and then holds them")
    func loopbackAddressesAreHeldBesideWildcard() throws {
        let wildcard = try openListener(host: "::", port: 0)
        defer { closesocket(wildcard) }
        let port = try boundPort(of: wildcard)
        let ipv4Loopback = try openListener(host: "127.0.0.1", port: port)
        defer { closesocket(ipv4Loopback) }
        let ipv6Loopback = try openListener(host: "::1", port: port)
        defer { closesocket(ipv6Loopback) }

        for host in ["::", "127.0.0.1", "::1"] {
            #expect(throws: WinsockError(code: WSAEADDRINUSE), "\(host)") {
                try openListener(host: host, port: port)
            }
        }
        // Nor can a process that asks to share them.
        for host in ["127.0.0.1", "::1"] {
            #expect(throws: WinsockError(code: WSAEACCES), "\(host)") {
                try openListener(host: host, port: port, reuseAddress: true)
            }
        }
    }

    @Test("A loopback address that another listener took first is reported as in use")
    func takenLoopbackAddressIsInUse() throws {
        let wildcard = try openListener(host: "::", port: 0)
        defer { closesocket(wildcard) }
        let port = try boundPort(of: wildcard)
        let shadow = try openListener(host: "127.0.0.1", port: port, reuseAddress: true)
        defer { closesocket(shadow) }

        #expect(throws: WinsockError(code: WSAEADDRINUSE)) {
            try openListener(host: "127.0.0.1", port: port)
        }
    }
}

/// The error code of a failed Winsock call.
private struct WinsockError: Error, Equatable {
    let code: Int32
}

/// Winsock has to be started once per process; it stays up until the process ends.
private let winsockStartup: Int32 = {
    var data = WSADATA()
    return WSAStartup(0x0202, &data)
}()

/// Listens on `host:port` the way swift-nio does: an IPv6 socket accepts IPv4 too.
private func openListener(host: String, port: UInt16, reuseAddress: Bool = false) throws -> SOCKET {
    try #require(winsockStartup == 0)
    let isIPv6 = host.contains(":")
    let listener = socket(isIPv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    guard listener != INVALID_SOCKET else { throw WinsockError(code: WSAGetLastError()) }
    do {
        if isIPv6 {
            try check(setOption(IPV6_V6ONLY, level: IPPROTO_IPV6.rawValue, to: 0, of: listener))
        }
        if reuseAddress {
            try check(setOption(SO_REUSEADDR, level: SOL_SOCKET, to: 1, of: listener))
        }
        try check(isIPv6 ? bindIPv6(listener, host: host, port: port) : bindIPv4(listener, host: host, port: port))
        try check(listen(listener, 1))
        return listener
    } catch {
        closesocket(listener)
        throw error
    }
}

private func bindIPv4(_ listener: SOCKET, host: String, port: UInt16) -> Int32 {
    var address = sockaddr_in()
    address.sin_family = ADDRESS_FAMILY(AF_INET)
    address.sin_port = port.bigEndian
    inet_pton(AF_INET, host, &address.sin_addr)
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, Int32(MemoryLayout<sockaddr_in>.size))
        }
    }
}

private func bindIPv6(_ listener: SOCKET, host: String, port: UInt16) -> Int32 {
    var address = sockaddr_in6()
    address.sin6_family = ADDRESS_FAMILY(AF_INET6)
    address.sin6_port = port.bigEndian
    inet_pton(AF_INET6, host, &address.sin6_addr)
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, Int32(MemoryLayout<sockaddr_in6>.size))
        }
    }
}

private func setOption(_ option: Int32, level: Int32, to value: Int32, of listener: SOCKET) -> Int32 {
    withUnsafeBytes(of: value) {
        setsockopt(listener, level, option, $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
    }
}

/// The port of an IPv6 listener.
private func boundPort(of listener: SOCKET) throws -> UInt16 {
    var address = sockaddr_in6()
    var length = Int32(MemoryLayout<sockaddr_in6>.size)
    let result = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
    }
    try check(result)
    return UInt16(bigEndian: address.sin6_port)
}

private func check(_ result: Int32) throws {
    guard result == 0 else { throw WinsockError(code: WSAGetLastError()) }
}
#endif
