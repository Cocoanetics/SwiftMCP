#if Client && (os(Windows) || os(macOS))
import Foundation
#if os(Windows)
import WinSDK
private typealias DiagnosticSocket = SOCKET
#else
import Darwin
private typealias DiagnosticSocket = Int32
#endif

/// Temporary diagnostic endpoint. Reads complete Content-Length requests, keeps
/// surplus bytes for the next request, and finishes every write before reading again.
final class WindowsMCPDataRequestTestServer: @unchecked Sendable {
    private let lock = NSLock()
    private let listener: DiagnosticSocket
    private var connections: Set<DiagnosticSocket> = []
    private var stopped = false
    private var count = 0
    private let workers = DispatchGroup()
    let url: URL

    var requestCount: Int { lock.withLock { count } }

    init() throws {
        #if os(Windows)
        var startup = WSADATA()
        guard WSAStartup(0x0202, &startup) == 0 else { throw URLError(.cannotConnectToHost) }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener != INVALID_SOCKET else { throw URLError(.cannotConnectToHost) }
        #else
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw URLError(.cannotConnectToHost) }
        var one: Int32 = 1
        _ = setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        #endif
        var address = sockaddr_in()
        #if os(Windows)
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        address.sin_addr.S_un.S_addr = UInt32(0x7f00_0001).bigEndian
        var length = Int32(MemoryLayout<sockaddr_in>.size)
        #else
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        #endif
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard bound, listen(listener, 64) == 0 else {
            Self.close(listener)
            throw URLError(.cannotConnectToHost)
        }
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/messages")!
        self.listener = listener
        workers.enter()
        Thread.detachNewThread { [self] in acceptRequests() }
    }

    private func acceptRequests() {
            defer { workers.leave() }
            while !lock.withLock({ stopped }) {
                let connection = accept(listener, nil, nil)
                #if os(Windows)
                guard connection != INVALID_SOCKET else { return }
                #else
                guard connection >= 0 else { return }
                #endif
                let accepted = lock.withLock {
                    guard !stopped, connections.count < 64 else { return false }
                    connections.insert(connection)
                    workers.enter()
                    return true
                }
                guard accepted else { Self.close(connection); continue }
                Thread.detachNewThread { [self] in
                    serve(connection)
                    lock.withLock {
                        connections.remove(connection)
                        Self.close(connection)
                    }
                    workers.leave()
                }
            }
    }

    func stop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            Self.shutdown(listener)
            Self.close(listener)
            for connection in connections { Self.shutdown(connection) }
        }
        _ = workers.wait(timeout: .now() + 2)
    }

    private func serve(_ connection: DiagnosticSocket) {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let separator = Data("\r\n\r\n".utf8)
        while true {
            if let split = pending.range(of: separator) {
                guard let head = String(data: pending[..<split.lowerBound], encoding: .utf8) else { return }
                let fields = head.components(separatedBy: "\r\n").dropFirst()
                guard !fields.contains(where: { $0.lowercased().hasPrefix("transfer-encoding:") }) else { return }
                let size = fields.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                guard size >= 0, size <= 1_048_576 else { return }
                let end = split.upperBound + size
                if pending.count >= end {
                    let body = pending.subdata(in: split.upperBound..<end)
                    guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
                    pending.removeSubrange(..<end)
                    lock.withLock { count += 1 }
                    guard let reply = response(for: object), write(reply, to: connection) else { return }
                    continue
                }
            }
            guard pending.count <= 1_100_000 else { return }
            let received = buffer.withUnsafeMutableBytes { bytes in
                #if os(Windows)
                Int(recv(connection, bytes.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(bytes.count), 0))
                #else
                recv(connection, bytes.baseAddress!, bytes.count, 0)
                #endif
            }
            guard received > 0 else { return }
            pending.append(contentsOf: buffer[..<received])
        }
    }

    private func response(for object: [String: Any]) -> Data? {
        var reply = Data()
        if let id = object["id"], object["method"] != nil {
            guard let encoded = try? JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": id, "result": [String: String]()
            ]) else { return nil }
            reply = encoded
        }
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(reply.count)\r\n\r\n"
        return Data(head.utf8) + reply
    }

    private func write(_ data: Data, to connection: DiagnosticSocket) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                #if os(Windows)
                let sent = Int(send(connection, bytes.baseAddress!.advanced(by: offset)
                    .assumingMemoryBound(to: CChar.self), Int32(bytes.count - offset), 0))
                #else
                let sent = send(connection, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                #endif
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }

    private static func shutdown(_ socket: DiagnosticSocket) {
        #if os(Windows)
        _ = WinSDK.shutdown(socket, SD_BOTH)
        #else
        _ = Darwin.shutdown(socket, SHUT_RDWR)
        #endif
    }

    private static func close(_ socket: DiagnosticSocket) {
        #if os(Windows)
        _ = closesocket(socket)
        #else
        _ = Darwin.close(socket)
        #endif
    }
}
#endif
