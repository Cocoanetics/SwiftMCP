import Foundation

/// Why ``MCPResourceProviding/callResourceTyped(_:arguments:)`` cannot return the result of
/// a resource that exists. The calls that serialize the result still work for it.
public enum MCPTypedResourceError: LocalizedError, Equatable {
    /// The function returns a type that is not `Sendable`, which only a module in the Swift 5
    /// language mode can declare. The function was not called.
    case unsupportedResult(resource: String, type: String)

    /// The resource comes from an ``MCPExtensionContribution`` without a
    /// ``MCPExtensionContribution/typedResourceDispatcher``.
    case dispatchUnavailable(resource: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedResult(let resource, let type):
            return "Resource function '\(resource)' returns '\(type)', which is not Sendable"
        case .dispatchUnavailable(let resource):
            return "Resource function '\(resource)' was registered without a typed dispatcher"
        }
    }
}
