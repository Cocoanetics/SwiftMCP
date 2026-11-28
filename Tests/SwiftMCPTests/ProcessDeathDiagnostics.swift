//
//  ProcessDeathDiagnostics.swift
//  SwiftMCP
//
//  Evidence for #281: on the Android emulator the Swift Testing process ends
//  with no failure, no crash record in logcat and no summary. Debuggerd logs
//  every signal that dumps (SIGSEGV, SIGABRT, the trap of a Swift runtime
//  error), so what is left is a signal that terminates quietly, an `exit()`, or
//  the kernel's SIGKILL. This reports each of those on stderr, the only channel
//  that survives the emulator's teardown, and does nothing on other platforms.
//

#if Server
import Foundation
#if os(Android)
import Android
#endif

enum ProcessDeathDiagnostics {
    #if os(Android)
    private static let installed: Bool = {
        startDeathDiagnostics()
        return true
    }()

    /// Installs the reporting once per process; later calls do nothing.
    static func install() { _ = installed }

    /// A line marking how far a test got.
    static func checkpoint(_ message: String) { emitDiagnostic("checkpoint: \(message)") }
    #else
    static func install() {}
    static func checkpoint(_ message: String) {}
    #endif
}

#if os(Android)
/// Signals whose default action ends the process without debuggerd noticing.
private let quietlyFatalSignals: [Int32] = [
    SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGUSR1, SIGUSR2, SIGALRM, SIGXCPU, SIGXFSZ, SIGVTALRM, SIGPROF
]

private func emitDiagnostic(_ line: String) {
    let millis = Int(ProcessInfo.processInfo.systemUptime * 1000)
    "[death-diag +\(millis)ms] \(line)\n".withCString { _ = write(2, $0, strlen($0)) }
}

/// The handlers' message, as a literal in the binary's constant data: a
/// handler reads no heap storage and allocates nothing, it only calls `write`.
private func signalMessage(_ sig: Int32) -> StaticString {
    switch sig {
    case SIGHUP: return "[death-diag] received SIGHUP\n"
    case SIGINT: return "[death-diag] received SIGINT\n"
    case SIGQUIT: return "[death-diag] received SIGQUIT\n"
    case SIGTERM: return "[death-diag] received SIGTERM\n"
    case SIGXCPU: return "[death-diag] received SIGXCPU\n"
    case SIGPIPE: return "[death-diag] received SIGPIPE\n"
    default: return "[death-diag] received SIGUSR1/2, SIGALRM, SIGXFSZ, SIGVTALRM or SIGPROF\n"
    }
}

private func writeSignalMessage(_ sig: Int32) {
    let message = signalMessage(sig)
    _ = write(2, message.utf8Start, message.utf8CodeUnitCount)
}

private func reportSignalAndDie(_ sig: Int32) {
    writeSignalMessage(sig)
    _ = signal(sig, SIG_DFL)
    _ = raise(sig)
}

/// Reports a SIGPIPE and returns, so the write fails with EPIPE as it would
/// with SIGPIPE ignored.
private func reportSIGPIPE(_ sig: Int32) {
    writeSignalMessage(sig)
}

private func readProcFile(_ path: String) -> String {
    guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
    defer { try? handle.close() }
    return String(bytes: handle.readDataToEndOfFile(), encoding: .utf8) ?? ""
}

private func procFields(_ path: String, _ keys: [String]) -> String {
    readProcFile(path).split(separator: "\n")
        .filter { line in keys.contains { line.hasPrefix($0 + ":") } }
        .map { $0.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ") }
        .joined(separator: ", ")
}

private func startDeathDiagnostics() {
    for sig in quietlyFatalSignals {
        _ = signal(sig, reportSignalAndDie)
    }
    _ = atexit {
        "[death-diag] exit() called\n".withCString { _ = write(2, $0, strlen($0)) }
    }
    let oomAdjust = readProcFile("/proc/self/oom_score_adj").trimmingCharacters(in: .whitespacesAndNewlines)
    emitDiagnostic("installed; oom_score_adj=\(oomAdjust)")

    let ownPipeHandler: sighandler_t = reportSIGPIPE
    let ownPipeHandlerAddress = unsafeBitCast(ownPipeHandler, to: Int.self)
    let monitor = Thread {
        var lastPipeState = ""
        while true {
            // Swapping in the reporting handler also reads the disposition
            // that was in place: NIO ignores SIGPIPE once, process-wide, and a
            // later save/restore elsewhere can put the default back.
            let previous = unsafeBitCast(signal(SIGPIPE, reportSIGPIPE), to: Int.self)
            let pipeState = previous == 0 ? "SIG_DFL" : previous == 1 ? "SIG_IGN"
                : previous == ownPipeHandlerAddress ? lastPipeState : "handler \(previous)"
            if pipeState != lastPipeState {
                emitDiagnostic("SIGPIPE disposition was \(pipeState)")
                lastPipeState = pipeState
            }
            let fds = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count) ?? -1
            let process = procFields("/proc/self/status", ["VmRSS", "VmHWM", "Threads"])
            let system = procFields("/proc/meminfo", ["MemFree", "MemAvailable"])
            emitDiagnostic("\(process), fds: \(fds), \(system)")
            usleep(250_000)
        }
    }
    monitor.start()
}
#endif
#endif
