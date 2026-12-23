import Foundation
import Logging

enum TestLoggingBootstrap {
    /// Bound only while creating the proxy, so each handler keeps its own capture
    /// even when other tests create or use proxies concurrently.
    @TaskLocal static var proxyLogCapture: TestLogCapture?
    @TaskLocal static var sessionManagerLogCapture: TestLogCapture?

    private static let once: Void = {
        LoggingSystem.bootstrap { label in
            if label == "com.cocoanetics.SwiftMCP.MCPServerProxy", let capture = proxyLogCapture {
                return CapturingLogHandler(capture: capture)
            }
            if label == "com.cocoanetics.SwiftMCP.SessionManager", let capture = sessionManagerLogCapture {
                return CapturingLogHandler(capture: capture)
            }
            var handler = StreamLogHandler.standardError(label: label)
            handler.logLevel = .critical
            return handler
        }
    }()

    static func install() {
        _ = once
    }
}

final class TestLogCapture: @unchecked Sendable {
    struct Entry: Sendable {
        let level: Logger.Level
        let message: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    var connectionSummaries: [Entry] {
        lock.withLock {
            entries.filter { $0.message.hasPrefix("Connected to MCP server:") }
        }
    }

    var streamReclaims: [Entry] {
        lock.withLock { entries.filter { $0.message.hasPrefix("Reclaiming SSE stream ") } }
    }

    func record(level: Logger.Level, message: Logger.Message) {
        lock.withLock {
            entries.append(Entry(level: level, message: message.description))
        }
    }
}

private struct CapturingLogHandler: LogHandler {
    let capture: TestLogCapture
    var logLevel: Logger.Level = .info
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        capture.record(level: event.level, message: event.message)
    }
}
