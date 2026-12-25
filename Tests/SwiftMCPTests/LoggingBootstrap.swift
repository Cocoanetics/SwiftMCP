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
            var output = StreamLogHandler.standardError(label: label)
            output.logLevel = .critical
            return RecordedLogHandler(label: label, output: output)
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

/// Everything the process logs while the recording runs, at any level and by any test. For
/// loggers that no task-local capture reaches, because they are created on an event loop.
final class TestLogRecording: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var running: [TestLogRecording] = []
    private var lines: [String] = []

    fileprivate static var isRunning: Bool { lock.withLock { !running.isEmpty } }

    fileprivate static func append(_ line: String) {
        lock.withLock {
            for recording in running { recording.lines.append(line) }
        }
    }

    /// The lines that are logged while `body` runs, with their metadata.
    static func record(_ body: () async throws -> Void) async rethrows -> [String] {
        TestLoggingBootstrap.install()
        let recording = TestLogRecording()
        lock.withLock { running.append(recording) }
        defer { lock.withLock { running.removeAll { $0 === recording } } }
        try await body()
        return lock.withLock { recording.lines }
    }
}

/// Writes critical messages to standard error, and all messages to the recordings that run.
private struct RecordedLogHandler: LogHandler {
    let label: String
    var output: StreamLogHandler

    var logLevel: Logger.Level {
        get { TestLogRecording.isRunning ? .trace : output.logLevel }
        set { output.logLevel = newValue }
    }

    var metadata: Logger.Metadata {
        get { output.metadata }
        set { output.metadata = newValue }
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { output[metadataKey: key] }
        set { output[metadataKey: key] = newValue }
    }

    func log(event: LogEvent) {
        let details = metadata.merging(event.metadata ?? [:]) { $1 }
        TestLogRecording.append("\(event.level) \(label): \(event.message) \(details)")
        if event.level >= output.logLevel { output.log(event: event) }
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
