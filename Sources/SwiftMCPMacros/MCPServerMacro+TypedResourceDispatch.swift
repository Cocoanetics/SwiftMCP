//
//  MCPServerMacro+TypedResourceDispatch.swift
//  SwiftMCPMacros
//
//  Generates `callResourceTyped`, which returns a resource function's own
//  result, and the argument handling it shares with `callResourceAsFunction`.
//

import Foundation

extension MCPServerMacro {
    static func makeInternalCallResourceTypedMethod(mcpResources: [String]) -> String {
        let switchCases = mcpResources.map { funcName in
            """
                  case "\(funcName)":
                     return try await __mcpResourceTypedCall_\(funcName)(enrichedArguments)

            """
        }.joined()

        return """
/// Internal helper method that calls a resource function and returns its own result
/// - Parameters:
///   - name: The name of the resource function to call
///   - enrichedArguments: Pre-enriched arguments to pass to the resource function
/// - Returns: The result of the resource function, not serialized
/// - Throws: An error if the resource function doesn't exist or has no typed result
internal func __callResourceFunctionTyped(
   _ name: String,
   enrichedArguments: JSONDictionary
) async throws -> any Sendable {
   switch name {
\(switchCases)      default:
         for contribution in __mcpExtensionContributions
         where contribution.resourceMetadata.contains(where: { $0.functionMetadata.name == name }) {
            guard let dispatcher = contribution.typedResourceDispatcher else {
               throw MCPTypedResourceError.dispatchUnavailable(resource: name)
            }
            return try await dispatcher(name, self, enrichedArguments)
         }
         throw MCPResourceError.notFound(uri: "function://\\(name)")
   }
}
"""
    }

    /// The lookup and argument handling that both calls by function name share.
    static func makePrepareResourceCallMethod() -> String {
        return """
/// Internal helper method that finds a resource function by name and completes its arguments
/// - Parameters:
///   - name: The name of the resource function
///   - arguments: The arguments the caller passed
/// - Returns: The metadata of the resource and the arguments with default values added
/// - Throws: An error if the resource function doesn't exist or an argument is missing
internal func __prepareResourceFunctionCall(
   _ name: String,
   arguments: JSONDictionary
) throws -> (metadata: MCPResourceMetadata, enrichedArguments: JSONDictionary) {
   guard let metadata = mcpResourceMetadata.first(where: { $0.functionMetadata.name == name }) else {
      throw MCPResourceError.notFound(uri: "function://\\(name)")
   }
   return (metadata, try metadata.enrichArguments(arguments))
}
"""
    }

    static func makeCallResourceTypedMethod() -> String {
        return """
/// Calls a resource function by name and returns its own result, without serializing it
/// - Parameters:
///   - name: The name of the resource function to call
///   - arguments: The arguments to pass to the resource function
/// - Returns: The result of the resource function; cast it to the function's return type
/// - Throws: An error if the resource function doesn't exist, fails or has no typed result
public func callResourceTyped(
   _ name: String,
   arguments: JSONDictionary
) async throws -> any Sendable {
   let call = try __prepareResourceFunctionCall(name, arguments: arguments)
   return try await __callResourceFunctionTyped(name, enrichedArguments: call.enrichedArguments)
}
"""
    }
}
