import Foundation

/// The JSON of tools that were listed before, so that `tools/list` does not
/// convert an unchanged tool to JSON again.
///
/// The key is the typed ``MCPTool`` itself, which every request builds from the
/// metadata its own server and caller have at that moment. What a request gets
/// is therefore always the JSON of its own, current tools: one that is not equal
/// to a tool listed before, if only in the cases of an enum parameter, is
/// converted anew. Nothing has to be invalidated, whether or not a server
/// announces that its tools changed.
///
/// Tools are kept rather than whole lists because callers may see different
/// selections of them. Those with and those without `outputSchema` are simply
/// different tools here.
actor EncodedToolCache {
    /// The cache of this process. It cannot belong to a server, which may be a
    /// value that lives for a single request.
    static let shared = EncodedToolCache()

    /// A tool, compared by everything it holds and hashed by what tells most
    /// tools apart.
    private struct Key: Hashable {
        let tool: MCPTool

        func hash(into hasher: inout Hasher) {
            hasher.combine(tool.name)
            hasher.combine(tool.description)
        }
    }

    private var encodedTools: [Key: JSONValue] = [:]
    private let encode: @Sendable (MCPTool) throws -> JSONValue

    /// - Parameter encode: Converts one tool to JSON.
    init(encode: @escaping @Sendable (MCPTool) throws -> JSONValue = { try JSONValue(encoding: $0) }) {
        self.encode = encode
    }

    /// The JSON array of `tools`, in their order.
    func json(for tools: [MCPTool]) throws -> JSONValue {
        // Tools that never come back, such as one with the time in its description,
        // must not pile up. Starting over costs the others one more conversion; the
        // room for several lists like this one keeps that from happening while
        // clients of different abilities take turns.
        let capacity = max(1_000, 4 * tools.count)
        return .array(try tools.map { tool in
            let key = Key(tool: tool)
            if let encoded = encodedTools[key] {
                return encoded
            }
            let encoded = try encode(tool)
            if encodedTools.count >= capacity {
                encodedTools.removeAll()
            }
            encodedTools[key] = encoded
            return encoded
        })
    }
}
