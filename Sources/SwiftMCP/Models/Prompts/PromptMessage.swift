import Foundation

public struct PromptMessage: Codable, Sendable {
    public enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    public struct Content: Codable, Sendable {
        // swiftlint:disable:next nesting
        public enum ContentType: String, Codable, Sendable {
            case text
            case image
            case audio
            case resource
        }

        public var type: ContentType
        public var text: String?
        public var data: Data?
        public var mimeType: String?
        public var resource: GenericResourceContent?

        public init(text: String) {
            self.type = .text
            self.text = text
        }

        public init(imageData: Data, mimeType: String) {
            self.type = .image
            self.data = imageData
            self.mimeType = mimeType
        }

        public init(audioData: Data, mimeType: String) {
            self.type = .audio
            self.data = audioData
            self.mimeType = mimeType
        }

        public init(resource: GenericResourceContent) {
            self.type = .resource
            self.resource = resource
        }
    }

    public var role: Role
    public var content: Content

    public init(role: Role, content: Content) {
        self.role = role
        self.content = content
    }

    /// Converts any result to an array of PromptMessage, similar to fastmcp Message logic
    public static func fromResult(_ result: Any) -> [PromptMessage] {
        var result = result
        var mirror = Mirror(reflecting: result)
        while mirror.displayStyle == .optional {
            guard let wrapped = mirror.children.first?.value else { return [] }
            result = wrapped
            mirror = Mirror(reflecting: result)
        }

        if let message = result as? PromptMessage {
            return [message]
        } else if let messages = result as? [PromptMessage] {
            return messages
        } else if type(of: result) == [PromptMessage?].self, let messages = result as? [PromptMessage?] {
            // The cast alone also takes any other array that holds nothing but `nil`.
            return messages.compactMap { $0 }
        } else if let str = result as? String {
            return [PromptMessage(role: .user, content: .init(text: str))]
        } else if let encodable = result as? Encodable {
            let encoder = JSONCoding.makeWireEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let jsonValue = try? JSONValue(encoding: encodable),
               let data = try? encoder.encode(jsonValue),
               let json = String(data: data, encoding: .utf8) {
                return [PromptMessage(role: .user, content: .init(text: json))]
            }
        }
        // Fallback: use String(describing:)
        let text = String(describing: result)
        return [PromptMessage(role: .user, content: .init(text: text))]
    }
}
