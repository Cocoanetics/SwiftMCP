/// Support for the code that `@MCPResource` generates. Public only because that code is
/// compiled in the module that uses the macro; do not call it yourself.
///
/// `Sendable` cannot be tested at run time, so the compiler chooses between the two
/// functions where the result type is known.
public enum MCPResourceResultErasure {
    /// For macro expansions only: how a `Sendable` result leaves the resource's isolation.
    public static func erasure<Result: Sendable>(
        of type: Result.Type,
        resource: String
    ) throws -> (Result) -> any Sendable {
        { $0 }
    }

    /// For macro expansions only: refuses a result that is not `Sendable`.
    public static func erasure<Result>(
        of type: Result.Type,
        resource: String
    ) throws -> (Result) -> any Sendable {
        throw MCPTypedResourceError.unsupportedResult(resource: resource, type: String(describing: type))
    }
}
