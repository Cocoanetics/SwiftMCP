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

    /// A throwing reminder, if there is one.
    /// - Parameter topic: The topic to look up
    @MCPPrompt
    func throwingReminder(topic: String) throws -> String? {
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

    @Test("A throwing prompt preserves its value")
    func throwingValue() async throws {
        let messages = try await OptionalPromptServer().callPrompt("throwingReminder", arguments: ["topic": "known"])

        #expect(messages.count == 1)
        #expect(messages.first?.role == .user)
        #expect(messages.first?.content.text == "Hello")
    }

    @Test("Nothing to say returns no messages", arguments: [
        "reminder", "throwingReminder", "message", "messages", "agenda"
    ])
    func missingValue(prompt: String) async throws {
        let messages = try await OptionalPromptServer().callPrompt(prompt, arguments: ["topic": "unknown"])

        #expect(messages.isEmpty)
    }
}

@Suite("Prompt result conversion", .tags(.prompt, .unit))
struct PromptResultConversionTests {
    struct PlainValue: CustomStringConvertible {
        var description: String { "plain value" }
    }

    @Test("Nested Optional nil returns no messages")
    func nestedNil() {
        let value: String?? = .some(nil)
        #expect(PromptMessage.fromResult(value as Any).isEmpty)
    }

    @Test("A nil non-Encodable value returns no messages")
    func nonEncodableNil() {
        let value: PlainValue? = nil
        #expect(PromptMessage.fromResult(value as Any).isEmpty)
    }

    @Test("Optional message arrays omit nil elements")
    func optionalMessages() {
        let values: [PromptMessage?] = [
            nil,
            PromptMessage(role: .assistant, content: .init(text: "Hello")),
            nil,
            PromptMessage(role: .user, content: .init(text: "Goodbye")),
            nil
        ]
        let messages = PromptMessage.fromResult(values)
        #expect(messages.map(\.role) == [.assistant, .user])
        #expect(messages.map(\.content.text) == ["Hello", "Goodbye"])
    }

    @Test("An array containing only nil messages returns no messages")
    func allNilMessages() {
        let values: [PromptMessage?] = [nil, nil]
        #expect(PromptMessage.fromResult(values).isEmpty)
    }

    @Test("Other Optional arrays keep their JSON rendering", arguments: [
        (["Hello", nil], "[\n  \"Hello\",\n  null\n]"), ([nil, nil], "[\n  null,\n  null\n]")
    ] as [([String?], String)])
    func optionalStrings(values: [String?], json: String) {
        let messages = PromptMessage.fromResult(values)
        #expect(messages.count == 1)
        #expect(messages.first?.role == .user)
        #expect(messages.first?.content.text == json)
    }

    @Test("Nested Optional values are converted like plain values")
    func nestedValue() {
        let value: String?? = .some(.some("Hello"))
        let messages = PromptMessage.fromResult(value as Any)
        #expect(messages.count == 1)
        #expect(messages.first?.role == .user)
        #expect(messages.first?.content.text == "Hello")
    }

    @Test("An Optional non-Encodable value uses its plain description")
    func nonEncodableValue() {
        let value: PlainValue? = PlainValue()
        let messages = PromptMessage.fromResult(value as Any)
        #expect(messages.count == 1)
        #expect(messages.first?.content.text == "plain value")
    }
}
