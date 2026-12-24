//
//  HTTPTransportAdditionalHostsTests.swift
//  SwiftMCP
//
//  On Darwin another local process can bind `127.0.0.1:<port>` with
//  `SO_REUSEADDR` beside a dual-stack `[::]:<port>` listener and then receives
//  every IPv4 loopback connection, bearer token included. `additionalHosts`
//  lets the transport hold the loopback addresses itself.
//

#if Server && canImport(Darwin)
import Darwin
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("HTTP transport additional hosts", .serialized)
struct HTTPTransportAdditionalHostsTests {

    private func makeTransport(port: Int) -> HTTPSSETransport {
        let transport = HTTPSSETransport(host: "::", port: port)
        transport.additionalHosts = ["127.0.0.1", "::1"]
        transport.addRoute(.get, "/probe", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, body: Data("transport".utf8))
        })
        return transport
    }

    @Test("Held loopback addresses cannot be shadowed and still serve clients")
    func loopbackAddressesAreHeld() async throws {
        let transport = makeTransport(port: 0)
        try await transport.start()
        do {
            for host in ["127.0.0.1", "::1"] {
                #expect(shadowBind(host: host, port: transport.port) == EADDRINUSE, "\(host)")
            }
            for host in ["127.0.0.1", "[::1]"] {
                let url = try #require(URL(string: "http://\(host):\(transport.port)/probe"))
                let (data, response) = try await URLSession.shared.data(from: url)
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
                #expect(String(bytes: data, encoding: .utf8) == "transport")
            }
            try await transport.stop()
        } catch {
            try? await transport.stop()
            throw error
        }
    }

    @Test("A shadowing listener that bound first fails start() and releases the port")
    func earlierShadowFailsStart() async throws {
        let shadow = try #require(ShadowListener(host: "127.0.0.1"))
        let transport = makeTransport(port: shadow.port)
        do {
            try await transport.start()
            Issue.record("start() succeeded beside a shadowing listener")
        } catch let TransportError.bindingFailed(message) {
            // The wildcard bound; the held loopback address is what failed.
            #expect(message.contains("in use on 127.0.0.1"), "\(message)")
        }
        close(shadow.descriptor)

        // Every listener the failed start bound is closed again: a leaked
        // `[::]` or `::1` socket would make this restart fail with EADDRINUSE.
        try await transport.start()
        #expect(transport.port == shadow.port)
        try await transport.stop()
    }

    @Test(
        "Port 0 moves to another port when a loopback address is taken on the first one",
        arguments: ["127.0.0.1", "::1"]
    )
    func takenEphemeralPortIsReplaced(takenHost: String) async throws {
        let transport = makeTransport(port: 0)
        let adapter = NIOHTTPServerAdapter(engine: transport, logger: transport.logger)
        let shadow = HTTPTransportBox<ShadowListener?>(nil)
        defer { if let shadow = shadow.value { close(shadow.descriptor) } }
        let port = try await adapter.start(primaryHostBound: { port in
            // The wildcard has the port the kernel picked; take the loopback address on it.
            if shadow.value == nil { shadow.value = ShadowListener(host: takenHost, port: port) }
        })
        do {
            let takenPort = try #require(shadow.value?.port)
            #expect(port != takenPort)
            for host in ["::", "127.0.0.1", "::1"] {
                #expect(shadowBind(host: host, port: port) == EADDRINUSE, "\(host)")
            }
            // The hosts bound before the taken one have let go of the first port.
            for host in ["::", "127.0.0.1"] where host != takenHost {
                #expect(shadowBind(host: host, port: takenPort) == 0, "\(host)")
            }
            try await adapter.shutdown()
        } catch {
            try? await adapter.shutdown()
            throw error
        }
    }

    @Test("A start whose every port is taken fails after a bounded number of ports and releases them")
    func takenPortsRunOut() async throws {
        let explicit = try #require(ShadowListener(host: "127.0.0.1"))
        defer { close(explicit.descriptor) }
        // An explicit port is never exchanged for another one.
        for (port, attempts) in [(0, NIOHTTPServerAdapter.ephemeralPortAttempts), (explicit.port, 1)] {
            let transport = makeTransport(port: port)
            let adapter = NIOHTTPServerAdapter(engine: transport, logger: transport.logger)
            let triedPorts = HTTPTransportBox<[Int]>([])
            let shadows = HTTPTransportBox<[ShadowListener]>([])
            defer { for shadow in shadows.value { close(shadow.descriptor) } }
            do {
                _ = try await adapter.start(primaryHostBound: { port in
                    triedPorts.modify { $0.append(port) }
                    guard let shadow = ShadowListener(host: "127.0.0.1", port: port) else { return }
                    shadows.modify { $0.append(shadow) }
                })
                Issue.record("start() succeeded although 127.0.0.1 was taken on every port")
                try await adapter.shutdown()
            } catch let TransportError.bindingFailed(message) {
                #expect(message.contains("in use on 127.0.0.1"), "\(message)")
            }
            #expect(triedPorts.value.count == attempts)
            for port in triedPorts.value {
                #expect(shadowBind(host: "::", port: port) == 0, "\(port)")
            }
        }
    }
}

/// A listening socket bound the way a shadowing process would bind it.
private struct ShadowListener {
    let descriptor: Int32
    let port: Int

    init?(host: String, port: Int = 0) {
        let descriptor = makeSocket(host: host, port: port)
        guard descriptor >= 0 else { return nil }
        guard listen(descriptor, 1) == 0, let bound = boundPort(of: descriptor) else {
            close(descriptor)
            return nil
        }
        self.descriptor = descriptor
        self.port = bound
    }
}

/// Binds `host:port` with `SO_REUSEADDR` and returns `0`, or the bind's errno.
private func shadowBind(host: String, port: Int) -> Int32 {
    let descriptor = makeSocket(host: host, port: port)
    guard descriptor >= 0 else { return -descriptor }
    close(descriptor)
    return 0
}

/// A bound `SO_REUSEADDR` socket, or the negated errno of the failed step.
private func makeSocket(host: String, port: Int) -> Int32 {
    let isIPv6 = host.contains(":")
    let descriptor = socket(isIPv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return -errno }
    var one: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    let result: Int32
    if isIPv6 {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(UInt16(port).bigEndian)
        inet_pton(AF_INET6, host, &address.sin6_addr)
        result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
    } else {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        inet_pton(AF_INET, host, &address.sin_addr)
        result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
    guard result == 0 else {
        let failure = errno
        close(descriptor)
        return -failure
    }
    return descriptor
}

private func boundPort(of descriptor: Int32) -> Int? {
    var storage = sockaddr_storage()
    var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
    let result = withUnsafeMutablePointer(to: &storage) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
    }
    guard result == 0 else { return nil }
    return withUnsafePointer(to: &storage) {
        $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { Int(UInt16(bigEndian: $0.pointee.sin_port)) }
    }
}
#endif
