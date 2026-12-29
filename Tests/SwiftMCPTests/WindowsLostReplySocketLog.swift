// Diagnosis for #471. Test-only import hooks; never merge into production.
#if os(Windows) && Server
import Foundation
import WinSDK

// WinSock2.h: FIONREAD = _IOR('f', 127, u_long). Swift cannot import this
// sizeof-based macro. Windows u_long is 4 bytes, including on 64-bit Windows.
let lostReplyFIONREAD: CLong = 0x4004_667F

private typealias EventSelect = @convention(c) (SOCKET, HANDLE?, CLong) -> CInt
private typealias CloseSocket = @convention(c) (SOCKET) -> CInt
private typealias SocketIO = @convention(c) (SOCKET, UnsafeMutablePointer<CChar>?, CInt, CInt) -> CInt
private typealias SocketSend = @convention(c) (SOCKET, UnsafePointer<CChar>?, CInt, CInt) -> CInt
private typealias EnumEvents = @convention(c) (SOCKET, HANDLE?, UnsafeMutablePointer<WSANETWORKEVENTS>?) -> CInt

/// Every request has a unique path, echoed in the response. No production networking is used.
/// The lock protects bookkeeping only: it is never held across an intercepted Winsock call.
final class LostReplySocketLog: @unchecked Sendable {
    private struct Module {
        let name: String
        let base: UnsafeMutableRawPointer

        init?(_ name: String) {
            guard let handle = name.withCString(encodedAs: UTF16.self, { GetModuleHandleW($0) }) else { return nil }
            self.name = name
            base = UnsafeMutableRawPointer(handle)
        }

        func read<Value>(_ offset: Int, as type: Value.Type) -> Value {
            base.loadUnaligned(fromByteOffset: offset, as: type)
        }

        /// Offsets in the 64-bit PE header, after the signature and the file header.
        private var optionalHeader: Int { Int(read(0x3C, as: Int32.self)) + 24 }
        private var size: Int { Int(read(optionalHeader + 56, as: UInt32.self)) }

        func offset(of address: UnsafeMutableRawPointer) -> Int? {
            let offset = address - base
            return offset >= 0 && offset < size ? offset : nil
        }

        /// Replaces the import whose address is `old`. Returns how many it found.
        func replaceImport(_ old: UnsafeMutableRawPointer, with new: UnsafeMutableRawPointer) -> Int {
            var found = 0
            var descriptor = Int(read(optionalHeader + 120, as: UInt32.self))
            guard descriptor != 0 else { return 0 }
            while read(descriptor + 12, as: UInt32.self) != 0 {
                var slot = Int(read(descriptor + 16, as: UInt32.self))
                while let address = read(slot, as: UnsafeMutableRawPointer?.self) {
                    if address == old {
                        let entry = base + slot
                        var protection: DWORD = 0
                        _ = VirtualProtect(entry, 8, DWORD(PAGE_READWRITE), &protection)
                        entry.storeBytes(of: new, as: UnsafeMutableRawPointer.self)
                        _ = VirtualProtect(entry, 8, protection, &protection)
                        found += 1
                    }
                    slot += 8
                }
                descriptor += 20
            }
            return found
        }
    }

    static let shared = LostReplySocketLog()
    private let lock = NSLock()
    private let modules: [Module]
    private let eventSelect: EventSelect
    private let closeSocket: CloseSocket
    private let receive: SocketIO
    private let transmit: SocketSend
    private let enumerate: EnumEvents
    private var histories: [SOCKET: [String]] = [:]
    private var requests: [String: SOCKET] = [:]
    private var received: Set<String> = []
    private var sent: Set<String> = []
    private var readBuffers: [SOCKET: String] = [:]
    private var readReplies: Set<String> = []
    private var active: [SOCKET: String] = [:]
    private var began: [String: TimeInterval] = [:]
    private var probed: Set<String> = []
    private var unread: Set<String> = []
    private let redelivery = LostReplyRedelivery()
    /// Requests whose reply was already waiting when the socket was registered anew.
    private var foundAtRegistration: Set<String> = []

    private init() {
        modules = ["dispatch.dll", "FoundationNetworking.dll", "libcurl.dll", "curl.dll"].compactMap(Module.init)
        let winsock = "ws2_32.dll".withCString(encodedAs: UTF16.self) { GetModuleHandleW($0) }
        eventSelect = unsafeBitCast(GetProcAddress(winsock, "WSAEventSelect"), to: EventSelect.self)
        closeSocket = unsafeBitCast(GetProcAddress(winsock, "closesocket"), to: CloseSocket.self)
        receive = unsafeBitCast(GetProcAddress(winsock, "recv"), to: SocketIO.self)
        transmit = unsafeBitCast(GetProcAddress(winsock, "send"), to: SocketSend.self)
        enumerate = unsafeBitCast(GetProcAddress(winsock, "WSAEnumNetworkEvents"), to: EnumEvents.self)
    }

    static func install(redelivers: Bool) -> Bool {
        if redelivers { shared.redelivery.enable() }
        let select: EventSelect = { LostReplySocketLog.shared.select($0, $1, $2) }
        let close: CloseSocket = { LostReplySocketLog.shared.close($0) }
        let recv: SocketIO = { LostReplySocketLog.shared.recv($0, $1, $2, $3) }
        let send: SocketSend = { LostReplySocketLog.shared.send($0, $1, $2, $3) }
        let events: EnumEvents = { LostReplySocketLog.shared.events($0, $1, $2) }
        let replacements: [(String, (UnsafeMutableRawPointer, UnsafeMutableRawPointer))] = [
            ("WSAEventSelect", (unsafeBitCast(shared.eventSelect, to: UnsafeMutableRawPointer.self),
             unsafeBitCast(select, to: UnsafeMutableRawPointer.self))),
            ("closesocket", (unsafeBitCast(shared.closeSocket, to: UnsafeMutableRawPointer.self),
             unsafeBitCast(close, to: UnsafeMutableRawPointer.self))),
            ("recv", (unsafeBitCast(shared.receive, to: UnsafeMutableRawPointer.self),
             unsafeBitCast(recv, to: UnsafeMutableRawPointer.self))),
            ("send", (unsafeBitCast(shared.transmit, to: UnsafeMutableRawPointer.self),
             unsafeBitCast(send, to: UnsafeMutableRawPointer.self))),
            ("WSAEnumNetworkEvents", (unsafeBitCast(shared.enumerate, to: UnsafeMutableRawPointer.self),
             unsafeBitCast(events, to: UnsafeMutableRawPointer.self)))
        ]
        var totals: [String: Int] = [:]
        for module in shared.modules {
            for (name, pair) in replacements {
                let count = module.replaceImport(pair.0, with: pair.1)
                totals[name, default: 0] += count
                lostReplyReport("hooked \(module.name) \(name) \(count)")
            }
        }
        return replacements.allSatisfy { totals[$0.0, default: 0] > 0 }
    }

    private func note(_ socket: SOCKET, _ what: String) {
        var ticks = LARGE_INTEGER()
        _ = QueryPerformanceCounter(&ticks)
        let line = "ticks \(ticks.QuadPart) thread \(GetCurrentThreadId()) socket \(socket) \(what)"
        lock.withLock {
            histories[socket, default: []].append(line)
            if histories[socket, default: []].count > 160 { histories[socket]?.removeFirst(80) }
        }
    }

    private func select(_ socket: SOCKET, _ event: HANDLE?, _ wanted: CLong) -> CInt {
        note(socket, "WSAEventSelect begin mask \(wanted) event \(String(describing: event))")
        let result = eventSelect(socket, event, wanted)
        let error = WSAGetLastError()
        note(socket, "WSAEventSelect return \(result) error \(error)")
        if result == 0 { registered(socket, event, wanted) }
        WSASetLastError(error)
        return result
    }

    private func registered(_ socket: SOCKET, _ event: HANDLE?, _ wanted: CLong) {
        guard let bytes = redelivery.registered(socket, event, wanted) else { return }
        lock.withLock {
            if let identity = active[socket], !readReplies.contains(identity) {
                foundAtRegistration.insert(identity)
            }
        }
        note(socket, "new read registration finds \(bytes) bytes")
    }

    /// Read by `LostReplyResult`, which adds the numbers up.
    func reportRegistrations() {
        let later = lock.withLock { foundAtRegistration.intersection(readReplies).count }
        lostReplyReport("REGISTRATIONS \(redelivery.counts) repliesReadLater \(later)")
    }

    private func close(_ socket: SOCKET) -> CInt {
        note(socket, "closesocket begin")
        // Before the call: afterwards the number may already belong to a new socket.
        redelivery.closing(socket)
        let result = closeSocket(socket)
        let error = WSAGetLastError()
        note(socket, "closesocket return \(result) error \(error)")
        lock.withLock { active.removeValue(forKey: socket); readBuffers.removeValue(forKey: socket) }
        WSASetLastError(error)
        return result
    }

    private func events(_ socket: SOCKET, _ event: HANDLE?, _ output: UnsafeMutablePointer<WSANETWORKEVENTS>?) -> CInt {
        note(socket, "WSAEnumNetworkEvents begin")
        let result = enumerate(socket, event, output)
        let error = WSAGetLastError()
        note(socket, "WSAEnumNetworkEvents return \(result) error \(error) mask \(output?.pointee.lNetworkEvents ?? 0)")
        if result == 0, let output, redelivery.redeliver(socket, event, output) {
            note(socket, "FD_READ redelivered")
        }
        WSASetLastError(error)
        return result
    }

    private func send(_ socket: SOCKET, _ buffer: UnsafePointer<CChar>?, _ count: CInt, _ flags: CInt) -> CInt {
        note(socket, "send begin count \(count)")
        let result = transmit(socket, buffer, count, flags)
        let error = WSAGetLastError()
        note(socket, "send return \(result) error \(error)")
        if result > 0, let buffer {
            let text = String(bytes: UnsafeRawBufferPointer(start: buffer, count: Int(result)), encoding: .utf8) ?? ""
            if text.hasPrefix("GET /"), let path = text.split(separator: " ").dropFirst().first {
                let identity = String(path.dropFirst())
                lock.withLock {
                    requests[identity] = socket
                    active[socket] = identity
                    began[identity] = ProcessInfo.processInfo.systemUptime
                    readBuffers[socket] = ""
                }
                note(socket, "request \(identity) \(ports(socket))")
            }
        }
        WSASetLastError(error)
        return result
    }

    private func recv(_ socket: SOCKET, _ buffer: UnsafeMutablePointer<CChar>?, _ count: CInt, _ flags: CInt) -> CInt {
        note(socket, "recv begin count \(count) flags \(flags)")
        let result = receive(socket, buffer, count, flags)
        let error = WSAGetLastError()
        note(socket, "recv return \(result) error \(error)")
        if result > 0, flags & MSG_PEEK == 0, let buffer {
            let text = String(bytes: UnsafeRawBufferPointer(start: buffer, count: Int(result)), encoding: .utf8) ?? ""
            lock.withLock {
                readBuffers[socket, default: ""] += text
                if let identity = active[socket], readBuffers[socket, default: ""].hasSuffix("\r\n\r\n" + identity) {
                    readReplies.insert(identity)
                }
            }
        }
        WSASetLastError(error)
        return result
    }

    func server(_ identity: String, socket: SOCKET, fullySent: Bool) {
        lock.withLock {
            received.insert(identity)
            if fullySent { sent.insert(identity) }
        }
        note(socket, "server \(identity) \(fullySent ? "whole reply sent" : "received") \(ports(socket))")
    }

    /// Sample before URLSession's timeout closes the socket. FIONREAD does not consume data
    /// or re-enable FD_READ. There can still be a concurrent close; retain its return/error.
    func probeUnread() {
        let now = ProcessInfo.processInfo.systemUptime
        let candidates = lock.withLock {
            active.compactMap { socket, identity -> (SOCKET, String)? in
                guard now - began[identity, default: now] > 2,
                      !readReplies.contains(identity), probed.insert(identity).inserted else { return nil }
                return (socket, identity)
            }
        }
        for (socket, identity) in candidates {
            var bytes: u_long = 0
            let result = ioctlsocket(socket, lostReplyFIONREAD, &bytes)
            if result == 0, bytes > 0 { _ = lock.withLock { unread.insert(identity) } }
            note(socket, "pre-timeout \(identity) FIONREAD result \(result) bytes \(bytes) error \(WSAGetLastError())")
        }
    }

    /// Conservative classification: enumeration proves Winsock observed an event, not that
    /// a Swift Dispatch handler ran. A successful send means accepted by TCP, not delivered.
    func lost(_ identity: String) {
        let snapshot = lock.withLock { (requests[identity], received.contains(identity),
                                       sent.contains(identity), readReplies.contains(identity)) }
        var classification = "unclassified"
        if lock.withLock({ unread.contains(identity) }), snapshot.2 {
            classification = lock.withLock({ foundAtRegistration.contains(identity) })
                ? "reply was waiting at a new read registration and stayed unread"
                : "unclassified: reply in socket, event delivery needs trace review"
        }
        if snapshot.3 { classification = "read by curl import but not completed" }
        if snapshot.1 && !snapshot.2 { classification = "reply not fully sent at timeout" }
        lostReplyReport("LOST \(identity) class=\(classification)"
            + " serverReceived=\(snapshot.1) serverSent=\(snapshot.2)")
        if let socket = snapshot.0 {
            var bytes: u_long = 0
            let result = ioctlsocket(socket, lostReplyFIONREAD, &bytes)
            lostReplyReport("TRACE \(identity) FIONREAD result \(result) bytes \(bytes) error \(WSAGetLastError())"
                + "; socket may already be closed or reused")
            for line in lock.withLock({ histories[socket, default: []] }) {
                lostReplyReport("TRACE \(identity) \(line)")
            }
        }
        // Include server histories by identity, even in the unhooked control.
        let serverLines = lock.withLock {
            histories.values.flatMap { $0 }.filter { $0.contains("server " + identity + " ") }
        }
        for line in serverLines {
            lostReplyReport("TRACE \(identity) \(line)")
        }
    }
}

private func ports(_ socket: SOCKET) -> String {
    func port(_ peer: Bool) -> UInt16 {
        var address = sockaddr_in()
        var length = Int32(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                peer ? getpeername(socket, $0, &length) : getsockname(socket, $0, &length)
            }
        }
        return result == 0 ? UInt16(bigEndian: address.sin_port) : 0
    }
    return "localPort \(port(false)) peerPort \(port(true))"
}

/// HTTP/1.1 framing is deliberate: recv boundaries are not request boundaries.
private func answerLostReply(_ connection: SOCKET) {
    defer { _ = closesocket(connection) }
    let noDelay: Int32 = 1
    _ = withUnsafeBytes(of: noDelay) {
        setsockopt(connection, Int32(IPPROTO_TCP.rawValue), TCP_NODELAY,
                   $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
    }
    var buffer = [CChar](repeating: 0, count: 8192)
    var pending = ""
    while true {
        let count = recv(connection, &buffer, Int32(buffer.count), 0)
        guard count > 0 else { return }
        pending += String(bytes: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, encoding: .utf8) ?? ""
        while let end = pending.range(of: "\r\n\r\n") {
            let header = String(pending[..<end.lowerBound])
            pending.removeSubrange(..<end.upperBound)
            guard let path = header.split(separator: " ").dropFirst().first else { return }
            let identity = String(path.dropFirst())
            LostReplySocketLog.shared.server(identity, socket: connection, fullySent: false)
            let reply = Array("HTTP/1.1 200 OK\r\nContent-Length: \(identity.utf8.count)\r\n\r\n\(identity)".utf8)
            var offset = 0
            while offset < reply.count {
                let sent = reply.withUnsafeBytes {
                    send(connection, $0.baseAddress!.advanced(by: offset).assumingMemoryBound(to: CChar.self),
                         Int32(reply.count - offset), 0)
                }
                guard sent > 0 else { return }
                offset += Int(sent)
            }
            LostReplySocketLog.shared.server(identity, socket: connection, fullySent: true)
        }
    }
}

func startLostReplyServer() -> UInt16 {
    var startup = WSADATA()
    precondition(WSAStartup(WORD(0x0202), &startup) == 0)
    var frequency = LARGE_INTEGER()
    _ = QueryPerformanceFrequency(&frequency)
    lostReplyReport("QPC ticksPerSecond \(frequency.QuadPart); histories retain last 160 events per socket")
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = ADDRESS_FAMILY(AF_INET)
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
    var length = Int32(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            precondition(bind(listener, $0, length) == 0)
            precondition(getsockname(listener, $0, &length) == 0)
        }
    }
    precondition(listen(listener, 200) == 0)
    Thread.detachNewThread {
        while true {
            let connection = accept(listener, nil, nil)
            guard connection != INVALID_SOCKET else { return }
            Thread.detachNewThread { answerLostReply(connection) }
        }
    }
    return UInt16(bigEndian: address.sin_port)
}

#endif
