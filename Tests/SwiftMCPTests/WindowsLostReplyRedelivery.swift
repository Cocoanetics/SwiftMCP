// Diagnosis for #471. Test-only; never merge into production.
#if os(Windows) && Server
import Foundation
import WinSDK

/// WinSock2.h: FD_READ = 1 << FD_READ_BIT, which is 0.
private let lostReplyFDRead: CLong = 1

/// The control for #471: is the lost notification the cause of the lost reply?
///
/// Always looks for bytes that a new read registration finds waiting. Only when enabled does it
/// also signal the registration's event, so that Dispatch asks for the socket's events and is told
/// FD_READ. That is the one difference between the two arms. It imitates, from outside Dispatch,
/// what swift-corelibs-libdispatch pull request 984 does for a new registration.
final class LostReplyRedelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var isEnabled = false
    /// The event handle of each socket whose current registration includes FD_READ.
    private var readRegistered: [SOCKET: HANDLE] = [:]
    /// New read registrations that found bytes and have had no FD_READ since, by event handle.
    private var waiting: [SOCKET: HANDLE] = [:]
    private var registrationsWithBytes = 0
    private var reportedByWinsock = 0
    private var redelivered = 0

    func enable() {
        lock.withLock { isEnabled = true }
    }

    var counts: String {
        lock.withLock {
            "withBytes \(registrationsWithBytes) reportedByWinsock \(reportedByWinsock) redelivered \(redelivered)"
        }
    }

    /// After a successful WSAEventSelect. Returns how many bytes a new read registration found, if any.
    ///
    /// Another event handle means another Dispatch muxnote, so a new reader, even without a
    /// removal in between. The same handle with FD_READ again is left alone: its source may have fired.
    func registered(_ socket: SOCKET, _ event: HANDLE?, _ wanted: CLong) -> u_long? {
        let isNewReader = lock.withLock {
            guard wanted & lostReplyFDRead != 0, let event else {
                waiting.removeValue(forKey: socket)
                readRegistered.removeValue(forKey: socket)
                return false
            }
            guard readRegistered.updateValue(event, forKey: socket) != event else { return false }
            waiting.removeValue(forKey: socket)
            return true
        }
        guard isNewReader, let event else { return nil }
        let bytes = unreadBytes(socket)
        guard bytes > 0 else { return nil }
        let signals = lock.withLock {
            waiting[socket] = event
            registrationsWithBytes += 1
            return isEnabled
        }
        if signals { _ = SetEvent(event) }
        return bytes
    }

    /// After a successful WSAEnumNetworkEvents. Returns whether it added FD_READ to the events.
    func redeliver(_ socket: SOCKET, _ event: HANDLE?, _ output: UnsafeMutablePointer<WSANETWORKEVENTS>) -> Bool {
        let isReported = output.pointee.lNetworkEvents & lostReplyFDRead != 0
        let adds = lock.withLock {
            // Another handle belongs to an earlier registration of this socket.
            guard let expected = waiting[socket], expected == event else { return false }
            if isReported { reportedByWinsock += 1 }
            guard isReported || isEnabled else { return false }
            waiting.removeValue(forKey: socket)
            return !isReported
        }
        guard adds, unreadBytes(socket) > 0 else { return false }
        output.pointee.lNetworkEvents |= lostReplyFDRead
        lock.withLock { redelivered += 1 }
        return true
    }

    /// Before closesocket: afterwards the number may already belong to a new socket.
    func closing(_ socket: SOCKET) {
        lock.withLock {
            readRegistered.removeValue(forKey: socket)
            waiting.removeValue(forKey: socket)
        }
    }

    private func unreadBytes(_ socket: SOCKET) -> u_long {
        var bytes: u_long = 0
        return ioctlsocket(socket, lostReplyFIONREAD, &bytes) == 0 ? bytes : 0
    }
}
#endif
