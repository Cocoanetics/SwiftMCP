//
//  WindowsSocketOrderLog.swift
//  SwiftMCP
//
//  Diagnosis for #465, not to be merged: the order in which FoundationNetworking closes
//  a socket and Dispatch removes its registration, and the server for the workload.
//

#if os(Windows) && Server
import Foundation
import WinSDK

private typealias EventSelect = @convention(c) (SOCKET, WSAEVENT?, CLong) -> CInt
private typealias CloseSocket = @convention(c) (SOCKET) -> CInt

/// Notes every `WSAEventSelect` of Dispatch and every `closesocket` of FoundationNetworking.
///
/// It replaces the two imports in those DLLs. It reports a socket that is closed while Dispatch
/// has it registered, and the socket's history once a registration fails because it is gone.
final class SocketOrderLog: @unchecked Sendable {
    private struct Event {
        let ticks: Int64
        let thread: DWORD
        let socket: SOCKET
        let what: String
        let error: CInt
        /// The innermost return address in one of the modules.
        let caller: UnsafeMutableRawPointer?
    }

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

    static let shared = SocketOrderLog()

    private let lock = NSLock()
    private var events: [Event] = []
    private var registered: Set<SOCKET> = []
    private let modules: [Module]
    private let eventSelect: EventSelect
    private let closeSocket: CloseSocket

    private init() {
        modules = ["dispatch.dll", "FoundationNetworking.dll"].compactMap(Module.init)
        let winsock = "ws2_32.dll".withCString(encodedAs: UTF16.self) { GetModuleHandleW($0) }
        eventSelect = unsafeBitCast(GetProcAddress(winsock, "WSAEventSelect"), to: EventSelect.self)
        closeSocket = unsafeBitCast(GetProcAddress(winsock, "closesocket"), to: CloseSocket.self)
        events.reserveCapacity(1 << 16)
    }

    static func install() {
        let select: EventSelect = { SocketOrderLog.shared.select($0, $1, $2) }
        let close: CloseSocket = { SocketOrderLog.shared.close($0) }
        let log = shared
        for module in log.modules {
            let selects = module.replaceImport(
                unsafeBitCast(log.eventSelect, to: UnsafeMutableRawPointer.self),
                with: unsafeBitCast(select, to: UnsafeMutableRawPointer.self)
            )
            let closes = module.replaceImport(
                unsafeBitCast(log.closeSocket, to: UnsafeMutableRawPointer.self),
                with: unsafeBitCast(close, to: UnsafeMutableRawPointer.self)
            )
            report("hooked \(module.name): WSAEventSelect \(selects), closesocket \(closes)")
        }
    }

    private func select(_ socket: SOCKET, _ event: WSAEVENT?, _ wanted: CLong) -> CInt {
        let result = eventSelect(socket, event, wanted)
        let error = result == 0 ? 0 : WSAGetLastError()
        note(socket, wanted == 0 ? "unselect" : "select \(wanted)", error)
        lock.withLock {
            guard result == 0 else { return }
            if wanted == 0 { registered.remove(socket) } else { registered.insert(socket) }
        }
        if error == WSAENOTSOCK { reportHistory(of: socket) }
        WSASetLastError(error)
        return result
    }

    private func close(_ socket: SOCKET) -> CInt {
        // Noted before the call: afterwards somebody else may already have the same number.
        note(socket, "close", 0)
        if lock.withLock({ registered.remove(socket) }) != nil { report("EARLY close of socket \(socket)") }
        return closeSocket(socket)
    }

    private func note(_ socket: SOCKET, _ what: String, _ error: CInt) {
        var now = LARGE_INTEGER()
        _ = QueryPerformanceCounter(&now)
        // The first frames are this log's own.
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 12)
        _ = RtlCaptureStackBackTrace(0, DWORD(frames.count), &frames, nil)
        let caller = frames.lazy.compactMap { $0 }.first { address in
            self.modules.contains { $0.offset(of: address) != nil }
        }
        let event = Event(
            ticks: now.QuadPart, thread: GetCurrentThreadId(),
            socket: socket, what: what, error: error, caller: caller
        )
        lock.withLock { events.append(event) }
    }

    private func reportHistory(of socket: SOCKET) {
        var frequency = LARGE_INTEGER()
        _ = QueryPerformanceFrequency(&frequency)
        for event in lock.withLock({ events.filter { $0.socket == socket }.suffix(4) }).reversed() {
            let time = String(format: "%.3f", Double(event.ticks) * 1000 / Double(frequency.QuadPart))
            report("HISTORY socket \(socket) \(time) ms thread \(event.thread) \(event.what)"
                + " error \(event.error) from \(place(event.caller))")
        }
    }

    private func place(_ address: UnsafeMutableRawPointer?) -> String {
        guard let address else { return "elsewhere" }
        for module in modules {
            if let offset = module.offset(of: address) { return "\(module.name)+0x\(String(offset, radix: 16))" }
        }
        return "elsewhere"
    }
}

/// Answers every request at once, on connections that stay open. Returns its port.
func startCloseOrderServer() -> UInt16 {
    precondition(winsockStartup == 0)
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
            Thread.detachNewThread { answer(connection) }
        }
    }
    return UInt16(bigEndian: address.sin_port)
}

private func answer(_ connection: SOCKET) {
    let noDelay: Int32 = 1
    _ = withUnsafeBytes(of: noDelay) {
        setsockopt(connection, Int32(IPPROTO_TCP.rawValue), TCP_NODELAY,
                   $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
    }
    let reply = Array("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Type: text/plain\r\n\r\nok".utf8)
        .map { CChar(bitPattern: $0) }
    var buffer = [CChar](repeating: 0, count: 8192)
    while recv(connection, &buffer, Int32(buffer.count), 0) > 0 {
        _ = send(connection, reply, Int32(reply.count), 0)
    }
    closesocket(connection)
}
#endif
