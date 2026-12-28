# Resources

Expose read-only data through URI templates using the ``MCPResource`` macro.

## Overview

Resources allow a server to publish structured data that clients can query by URI.
Functions annotated with ``MCPResource`` describe the URI pattern and return either
plain values or ``MCPResourceContent`` such as files.

```swift
@MCPServer
actor ResourceServer {
    /// Returns information about the server
    @MCPResource("server://info")
    func info() -> String {
        "Demo server info"
    }
}
```

The macro validates that parameters match the URI placeholders and generates discovery
metadata. Parameters in the template correspond to function arguments and SwiftMCP automatically converts them from their URI representation to the declared Swift types.

Servers can also provide dynamic resources by implementing ``MCPResourceProviding``.
The demo server, for example, returns a list of files from the Downloads folder
via its ``mcpResources`` property:

```swift
extension DemoServer: MCPResourceProviding {
    var mcpResources: [any MCPResource] {
        get async { await getDynamicFileResources() }
    }
}
```

`resources/list` returns those together with every resource that takes no parameters,
taken from ``MCPResourceProviding/mcpResourceMetadata``. A server that wraps another one
and forwards that metadata lists the same resources, minus any it filters out.

Clients can list available resources from ``MCPServer.mcpResourceTemplates``.

### Calling a Resource from Swift

Code that has the server, such as one that wraps it, can call a resource function by name
with ``MCPResourceProviding/callResourceTyped(_:arguments:)``. It adds default values to the
arguments and returns the function's own result, without serializing it:

```swift
let result = try await server.callResourceTyped("history", arguments: ["days": 7])
guard let history = result as? History else { return }
```

- The name is that of the Swift function, not the `name:` given to ``MCPResource`` and not a URI.
- The result type must be `Sendable`, but not `Encodable`. A module in the Swift 5 language mode
  can declare a resource with another result type; for that one the call throws
  ``MCPTypedResourceError/unsupportedResult(resource:type:)`` and does not run the function.
- An Optional stays an Optional: `result as? History?` tells a `nil` result from a failed cast.
- A function without a result returns `()`.
- Resources of an `@MCPExtension` are included once it is registered. An
  ``MCPExtensionContribution`` made by hand needs a
  ``MCPExtensionContribution/typedResourceDispatcher``; without one the call throws
  ``MCPTypedResourceError/dispatchUnavailable(resource:)``.

``MCPResourceProviding/callResourceAsFunction(_:arguments:)``, which serves the OpenAPI endpoint,
returns the text of the first serialized content instead, or an empty string if there is none.

### Completions

When the server conforms to ``MCPCompletionProviding`` it can offer completion
suggestions for resource parameters. By default ``Bool`` and ``CaseIterable`` enum
parameters receive sensible completions.
