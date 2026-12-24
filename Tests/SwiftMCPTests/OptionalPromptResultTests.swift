import Testing
@testable import SwiftMCP

/// A server whose prompts may have nothing to say.
@MCPServer(name: "OptionalPromptServer", version: "1.0")
actor OptionalPromptServer {
    struct Agenda: Codable, Sendable {
        let topic: String
    }

    /// The text of a reminder, if there is one.
    /// - Parameter topic: The topic to look up
    @MCPPrompt
    func reminder(topic: String) -> String? {
        topic == "known" ? "Hello" : nil
    }

    /// A single message, if there is one.
    /// - Parameter topic: The topic to look up
    @MCPPrompt
    func message(topic: String) async -> PromptMessage? {
        topic == "known" ? PromptMessage(role: .assistant, content: .init(text: "Hello")) : nil
    }

    /// All messages, if there are any.
    /// - Parameter topic: The topic to look up
    @MCPPrompt
    func messages(topic: String) async throws -> [PromptMessage]? {
        topic == "known" ? [PromptMessage(role: .assistant, content: .init(text: "Hello"))] : nil
    }

    /// The agenda, if there is one.
    /// - Parameter topic: The topic to look up
    @MCPPrompt
    func agenda(topic: String) -> Agenda? {
        topic == "known" ? Agenda(topic: "a") : nil
    }
}

/// What a client gets from a prompt whose function returns an Optional.
@Suite("Optional prompt results", .tags(.prompt, .unit))
struct OptionalPromptResultTests {
    @Test("A value is returned as if the function were not Optional", arguments: [
        ("reminder", PromptMessage.Role.user, "Hello"),
        ("message", .assistant, "Hello"),
        ("messages", .assistant, "Hello"),
        ("agenda", .user, "{\n  \"topic\" : \"a\"\n}")
    ])
    func value(prompt: String, role: PromptMessage.Role, text: String) async throws {
        let messages = try await OptionalPromptServer().callPrompt(prompt, arguments: ["topic": "known"])

        #expect(messages.count == 1)
        #expect(messages.first?.role == role)
        #expect(messages.first?.content.text == text)
    }

    @Test("Nothing to say reads as JSON null", arguments: ["reminder", "message", "messages", "agenda"])
    func missingValue(prompt: String) async throws {
        let messages = try await OptionalPromptServer().callPrompt(prompt, arguments: ["topic": "unknown"])

        #expect(messages.count == 1)
        #expect(messages.first?.role == .user)
        #expect(messages.first?.content.text == "null")
    }
}
