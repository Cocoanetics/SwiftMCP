import Foundation
import SwiftMCP

/// The minimal case from #360: no tools, resources or prompts.
@MCPServer(name: "empty", version: "0.1.0")
public actor EmptyServer {
    public init() {}
}

/// Exercises every kind of member the nested `Client` generates a call for.
@MCPServer(name: "full", version: "0.1.0")
public actor FullServer {
    public init() {}

    /// Adds two numbers.
    /// - Parameter first: The first number.
    /// - Parameter second: The second number.
    @MCPTool
    public func add(first: Int, second: Int) -> Int {
        first + second
    }

    /// Formats a date.
    /// - Parameter date: The date to format.
    /// - Parameter id: An optional identifier.
    @MCPTool
    public func stamp(date: Date, id: UUID? = nil) async throws -> String {
        "\(date) \(id?.uuidString ?? "-")"
    }

    /// Logs without returning anything.
    @MCPTool
    public func ping() {}

    /// Returns raw bytes.
    @MCPTool
    public func bytes() -> Data {
        Data()
    }

    /// A configuration value.
    /// - Parameter name: The configuration key.
    @MCPResource("config://app/{name}")
    public func config(name: String) -> String {
        name
    }

    /// An asynchronous configuration value.
    /// - Parameter name: The configuration key.
    @MCPResource("settings://app/{name}")
    public func setting(name: String) async throws -> String {
        name
    }

    /// Greets someone.
    /// - Parameter name: Who to greet.
    @MCPPrompt
    public func greet(name: String) -> String {
        "Hello, \(name)!"
    }
}
