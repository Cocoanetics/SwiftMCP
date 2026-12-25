import Foundation

/// A resource's URI, in the form subscriptions and updates are compared in.
///
/// One resource has several spellings: a client may subscribe to `file:///tmp/Müller.txt` as it
/// is, while a `URL` percent-encodes the ü, and one made from a file path decomposes it first.
/// Decoded, Swift compares all of them equal. The parts between the slashes are decoded one by
/// one, so that an encoded slash remains different from one that separates.
struct ResourceURI: Hashable, Sendable {
    /// The URI as it was sent.
    let text: String

    /// The URI's parts between its slashes, decoded.
    private let parts: [String]

    init(_ text: String) {
        self.text = text
        parts = text.split(separator: "/", omittingEmptySubsequences: false).map { part in
            String(part).removingPercentEncoding ?? String(part)
        }
    }

    /// Whether this resource lies below `parent`, as `file:///project/a.swift` does below
    /// `file:///project/`.
    func isSubResource(of parent: ResourceURI) -> Bool {
        let folder = parent.parts.last == "" ? parent.parts.dropLast() : parent.parts[...]
        return parts.count > folder.count && parts.starts(with: folder)
    }

    static func == (lhs: ResourceURI, rhs: ResourceURI) -> Bool {
        lhs.parts == rhs.parts
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(parts)
    }
}

extension Set<ResourceURI> {
    /// Whether whoever subscribed to these resources is to hear of an update of `resource`: it is
    /// one of them, or a sub-resource of one.
    func cover(_ resource: ResourceURI) -> Bool {
        contains(resource) || contains { resource.isSubResource(of: $0) }
    }
}
