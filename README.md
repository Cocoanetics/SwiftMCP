# SwiftMCP

A Swift implementation of the MCP (Model Context Protocol) for JSON-RPC over various transports.

## Features

- Multiple transport options
  - Standard I/O (stdio) for command-line usage
  - HTTP+SSE (Server-Sent Events) for web applications
  - TCP+Bonjour for local discovery over raw TCP
  - Unix-domain sockets for a local daemon and its CLI, with the caller's user ID from the kernel
- JSON-RPC 2.0 compliant with OpenAPI generation
- Built-in authorization and optional OAuth validation
- Transparent OAuth proxy mode for MCP and OpenAPI
- Cross-platform compatibility

### Server Features

- **Tools** – expose functions with `@MCPTool`
- **Resources** – publish data with `@MCPResource`
- **Prompts** – build prompts using `@MCPPrompt`
- **Events** – declare webhook events with `@MCPEvent` and publish with `emit` (modern `2026-07-28`)
- **Utilities**
  - Progress notifications via `RequestContext.current`
  - Structured logging streamed through `Session.current`
  - Completion suggestions for parameters (defaults for `Bool` and `CaseIterable`)

### Client Features

- **Roots** – dynamic filesystem roots announced by the client
- **Sampling** – request small previews of client files
- **Events** – `listEvents` / `subscribeEvent` / `unsubscribeEvent` on `MCPServerProxy` (era-gated)

## Installation

CI builds and tests with Swift 6.4 across macOS, iOS, Linux, Windows, and Android.
Apple CI lanes use Xcode 27.1; Linux, Windows, and Android use Swift 6.4.2.

Add SwiftMCP as a dependency in your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Cocoanetics/SwiftMCP.git", branch: "main")
]
```

### Package traits

SwiftMCP exposes its optional feature areas as [SwiftPM package traits](https://docs.swift.org/swiftpm/documentation/packagemanagerdocs/packagetraits/), **all enabled by default** — existing consumers and a plain `swift build` are unaffected. The single `import SwiftMCP` module is unchanged.

| Trait | Enables | Extra dependencies |
| --- | --- | --- |
| `Server` | HTTP/SSE, TCP and Unix-socket server transports | swift-nio, swift-crypto, swift-certificates |
| `Client` | The MCP client (`MCPServerProxy`) | — |
| `OpenAPI` | OpenAPI / AI-plugin manifest models and routes | — |

The tool/schema foundation — `JSONValue`, `JSONSchema`, `MCPToolProviding`, the `@MCPTool` / `@MCPServer` macros, errors — is always-on core and needs no trait.

Disabling `Server` drops swift-nio (and swift-crypto/swift-certificates) entirely, which makes the package **build on Windows** and gives client/tools-only consumers a lighter graph. A consumer that only talks to remote MCP servers selects just what it needs (your manifest must be `swift-tools-version: 6.1` or newer to choose traits):

```swift
.package(
    url: "https://github.com/Cocoanetics/SwiftMCP.git",
    branch: "main",
    traits: ["Client"]   // tool/schema core + client, no swift-nio
)
```

> On Windows, released swift-nio versions up to 2.106.1 can crash a process that runs the `Server` transports. [A patched swift-nio for Windows](docs/windows-swift-nio.md) describes the opt-in workaround.

> AppIntents bridging (`@MCPAppIntentTool`, AppShortcuts discovery) is not a trait: it is already gated by `#if canImport(AppIntents)`, so it is automatically excluded on platforms without AppIntents (Linux, Windows, Android).

## Usage

### Command Line Demo

The included demo application shows how to use SwiftMCP with different transport options:

```bash
# Using stdio transport
SwiftMCPDemo stdio

# Using HTTP+SSE transport
SwiftMCPDemo httpsse --port 8080

# Using HTTP+SSE with authorization
SwiftMCPDemo httpsse --port 8080 --token your-secret-token

# Using HTTP+SSE with OpenAPI support
SwiftMCPDemo httpsse --port 8080 --openapi

# Using HTTP+SSE with authorization and OpenAPI support
SwiftMCPDemo httpsse --port 8080 --token your-secret-token --openapi

# Using HTTP+SSE with OAuth (JSON config)
SwiftMCPDemo httpsse --port 8080 --oauth oauth-config-example.json

# Using TCP+Bonjour transport
SwiftMCPDemo tcp --name "SwiftMCP Demo"

# Using HTTP+SSE plus TCP+Bonjour in parallel
SwiftMCPDemo httpsse --port 8080 --tcp
```

When using HTTP+SSE transport with the `--token` option, clients must include an Authorization header with their requests:

```bash
Authorization: Bearer your-secret-token
```

## OpenAPI support

The `--openapi` option enables OpenAPI endpoints for AI plugin integration. When this option is used, the server will provide an OpenAPI specification at `/openapi.json` and an AI plugin manifest at `/.well-known/ai-plugin.json`. This allows for easy integration with AI models and other tools that support OpenAPI.

## OAuth support

MCP OAuth conformance helpers (`OAuthConformanceError`, `OAuthAuthorizationResponse`, `OAuthClientRegistrationValidator`,
`OAuthClientCredentialStore`, `ClientIDMetadataDocument`): authorization-response `iss` validation (RFC 9207 / SEP-2468),
mandatory `application_type` on dynamic client registration (SEP-837, enforced by the proxy's `/oauth/register`),
issuer-bound client credentials that force re-registration when the issuer changes (SEP-2352), and Client ID Metadata
Documents. Dynamic client registration is deprecated in favor of CIMD; it remains available as a fallback.

When `HTTPSSETransport` is configured with ``OAuthConfiguration``, the transport
is an OAuth protected resource as the MCP authorization specification describes,
and validates incoming bearer tokens through the configured OAuth provider.
Validation can use an introspection endpoint or, when introspection is not
available, check JWTs against the provider's JWKS (`jwks_uri`, else
`{issuer}/.well-known/jwks.json`). The transport serves metadata at
`/.well-known/oauth-authorization-server` and, per RFC 9728,
`/.well-known/oauth-protected-resource` (also under the resource's path, e.g.
`/.well-known/oauth-protected-resource/mcp`), naming the issuer in
`authorization_servers`. Requests without a valid token are answered `401` with
`WWW-Authenticate: Bearer resource_metadata="…"`, which leads clients to that
metadata and on to the provider.

```swift
transport.oauthConfiguration = OAuthConfiguration(
    issuer: URL(string: "https://auth.example.com")!,
    authorizationEndpoint: URL(string: "https://auth.example.com/oauth/authorize")!,
    tokenEndpoint: URL(string: "https://auth.example.com/oauth/token")!,
    resource: URL(string: "https://mcp.example.com/mcp")!,  // tokens must be issued for it
    scopesSupported: ["mcp"]
)
```

`resource` is the server's canonical URL. Tokens must carry it as their audience (or
`audience`, when set), so one issued for another server is refused. Without either,
JWT validation denies every token. An introspected token is accepted if the provider
calls it active, it grants the `requiredScopes`, and any `aud` the provider returns
(a string or a list) includes `audience` (falling back to `resource`); responses
without `aud`, or configurations without `audience` and `resource`, are accepted. If
your provider puts another value in `aud` (such as a client ID), set `audience` to
that value — both `.proxy` and `.externalAuthorizationServer` modes enforce this
check, and a mismatch logs the expected and returned audiences at most once a minute.
With `fallsBackToAuthorizationHandler: true`, a token the provider does not vouch for
may still be accepted by `authorizationHandler` (or `asyncAuthorizationHandler`,
when set), for servers that keep their own
credentials next to OAuth. Enable it only together with a handler that checks
those credentials: the default handler authorizes every request.

Most providers answer an introspection request only for a client of theirs. Pass its
`clientID` and `clientSecret`: they are sent with HTTP Basic authentication, or as
form fields if the `introspection_endpoint_auth_methods_supported` of the provider's
metadata, passed as `introspectionAuthMethods`, name only `client_secret_post`. If the
provider does not introspect a token, for example because the secret is wrong, a warning
in the log says why, at most once a minute.

`OAuthConfiguration` can also read the endpoints from the OpenID Connect configuration
that the provider publishes. It is `nil` if the provider does not deliver one:

```swift
transport.oauthConfiguration = await OAuthConfiguration(
    issuer: URL(string: "https://auth.example.com")!,
    audience: "https://mcp.example.com/mcp"
)
```

If the provider publishes an introspection endpoint, what you pass decides how a token is
validated:

| You pass | JWT signed with RS256 | Any other token |
| --- | --- | --- |
| `clientID`, with or without `clientSecret` | introspection | introspection |
| `audience`, but no `clientID` | the provider's keys | introspection |
| neither | introspection | introspection |

The keys do not tell that a token was revoked, so such a JWT is accepted until it expires.
A server that has to notice it names the `introspectionEndpoint` itself, as in the
initializer with all endpoints: every token is then introspected.

A provider that stalls does not hold up a request for long. If its signing keys,
introspection answer or user info are not there completely after 5 seconds, they
count as unavailable, and a token that cannot be validated without them is
refused. For a provider that regularly needs longer, raise `validationTimeLimit`.
Missing user info is fetched again with a later request, at most once a minute. A
request the transport forwards to the provider (see `mode`) fails after 30 seconds.

`mode` decides what else the transport serves. `.proxy`, the default, keeps the
behaviour of earlier versions: the transport fronts the provider (Auth0) and
forwards `/authorize`, `/oauth/*` (token and dynamic client registration),
`/userinfo`, `/u/*`, `/.well-known/jwks.json` and
`/.well-known/openid-configuration` to it. With `.externalAuthorizationServer`,
for any RFC 8414 / OAuth 2.1 provider, the transport is a pure protected
resource: it serves only the protected resource metadata and forwards nothing.
`mirrorsAuthorizationServerMetadata: true` additionally serves a copy of the
issuer's `/.well-known/oauth-authorization-server` document on the MCP host, for
clients of the 2025-03-26 spec; it keeps naming the issuer's own endpoints. An
issuer that has not delivered it completely after 10 seconds is reported to the
client as `502 Bad Gateway`.
`expectedTokenType: "at+jwt"` and `requiredScopes` tighten token validation in
either mode.

```swift
transport.oauthConfiguration = OAuthConfiguration(
    issuer: URL(string: "https://auth.example.com")!,
    authorizationEndpoint: URL(string: "https://auth.example.com/authorize")!,
    tokenEndpoint: URL(string: "https://auth.example.com/token")!,
    resource: URL(string: "https://mcp.example.com/mcp")!,
    scopesSupported: ["mcp"],
    mode: .externalAuthorizationServer,
    mirrorsAuthorizationServerMetadata: true,
    expectedTokenType: "at+jwt",
    requiredScopes: ["mcp"]
)
```

## Progress, Logging, Roots and Sampling

SwiftMCP can send progress updates while a tool is running, stream structured
log messages to connected clients, handle dynamic filesystem roots announced
by the client and request small data samples for preview. See the demo server for
simple implementations of these features. The <doc:ServerCapabilities> and <doc:Sampling>
articles describe the APIs in detail.

## Protocol Revisions

SwiftMCP serves both MCP eras side by side:

- **Legacy** (`2025-03-26`, `2025-06-18`, `2025-11-25`): sessions opened with
  the `initialize` handshake.
- **Modern** (`2026-07-28`): stateless requests that carry the version,
  identity and capabilities in `_meta`, discovered through `server/discover`.

Servers advertise `2026-07-28` by default: `server/discover` and the `-32022`
unsupported-version error list `MCPProtocolVersion.supported`, newest first.
Legacy `initialize` only negotiates the legacy revisions, so a client that
proposes `2026-07-28` (or anything unknown) there still gets `2025-11-25`.

The client recognizes canonical `-32022` version errors and draft `-32004`
errors carrying `supported` and `requested` version data. It retries discovery
once with a mutually supported modern revision, or reports a typed
`unsupportedProtocolVersion` error, without falling back to `initialize`.
See [version negotiation](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning).

To stay legacy-only, opt out on the server. `server/discover` then answers
`-32601`, which discover-first clients treat as "fall back to `initialize`":

```swift
@MCPServer
actor MyServer {
    nonisolated var advertisesModernEra: Bool { false }
}
```

On the client, `MCPServerProxy.eraPreference` picks the era: `.auto` (the
default: probe `server/discover`, fall back to `initialize`), `.legacy`
(`initialize` only, no probe) or `.modern` (modern only).

To steer the revision itself, set `preferredProtocolVersion`. A legacy revision
is proposed in `initialize` without a probe (the server may still answer with
an older one; `negotiatedProtocolVersion` holds the result). A modern revision
is selected from `server/discover`, with `.auto` still falling back to
`initialize`. `connect()` throws if the two settings contradict each other.

```swift
let proxy = MCPServerProxy(config: config)
await proxy.setPreferredProtocolVersion("2025-06-18")
try await proxy.connect()
```

Server pushes work in both eras. On a modern connection the proxy holds one
`subscriptions/listen` request open — a long-lived SSE stream over HTTP, the
connection itself over stdio and TCP — whose filter follows the registered
list-changed handlers and `subscribeResource(uri:)`. `subscribeResource` and
`unsubscribeResource` update that filter and return once the server has
acknowledged it.

### Migrating

- **Servers** need no changes. Opt out with `advertisesModernEra == false` if
  a host must keep seeing a legacy-only server.
- **Clients** probe `server/discover` before `initialize`. A legacy server
  answers with an error and the client falls back, but a stdio server that
  ignores unknown methods costs `eraProbeTimeout` (3 s) and a respawn. Set
  `eraPreference = .legacy` for such servers, and for code that depends on
  legacy session state (`sessionID`, `negotiatedProtocolVersion`, `logging/setLevel`).
- The modern era has no `ping`. A dual-era server still answers a legacy
  `ping` at any time, even before `initialize`. On a modern connection
  `MCPServerProxy.ping()` sends that legacy ping when `server/discover` listed
  a legacy revision, and a `server/discover` round trip otherwise.
- `MCPProtocolVersion.supported` now includes `2026-07-28`. Code that used it
  as "what `initialize` negotiates" should use
  `MCPProtocolVersion.legacySupported` instead.

## Custom Server Implementation

To implement your own MCP server:

1. Attach the `@MCPServer` macro to a reference type like class or actor
2. Define your tools using `@MCPTool` attribute
3. Choose and configure a transport (stdio, HTTP+SSE, or TCP+Bonjour)

Example:

```swift
@MCPServer
class MyServer {
    @MCPTool
    func add(a: Int, b: Int) -> Int {
        return a + b
    }
}

// Using HTTP+SSE transport with authorization
let server = MyServer()
let transport = HTTPSSETransport(server: server, port: 8080)

// Optional: Add authorization
transport.authorizationHandler = { token in
    guard let token = token, token == "your-secret-token" else {
        return .unauthorized("Invalid token")
    }
    return .authorized
}

// Or authorize asynchronously, e.g. to verify JWTs against the issuer's keys
// without the OAuth routes; when set, it replaces `authorizationHandler`
let validator = JWTTokenValidator(
    expectedIssuer: "https://example.com",
    expectedAudience: "https://mcp.example.com/mcp",
    expectedType: "at+jwt"
)
transport.asyncAuthorizationHandler = { token in
    await validator.validate(token) ? .authorized : .unauthorized("Invalid token")
}

// Or configure OAuth validation
transport.oauthConfiguration = OAuthConfiguration(
    issuer: URL(string: "https://example.com")!,
    authorizationEndpoint: URL(string: "https://example.com/authorize")!,
    tokenEndpoint: URL(string: "https://example.com/oauth/token")!,
    introspectionEndpoint: URL(string: "https://example.com/oauth/introspect")!,
    jwksEndpoint: URL(string: "https://example.com/.well-known/jwks.json")!,
    audience: "your-api-identifier",
    clientID: "client",
    clientSecret: "secret"
)

try transport.run()
```

To serve TCP+Bonjour instead:

```swift
let server = MyServer()
let tcpTransport = TCPBonjourTransport(server: server)
try await tcpTransport.run()
```

Or a Unix-domain socket, for a daemon and its command-line tool on one machine
(macOS and Linux). The socket file is created with mode `0600` (pass `mode:` and
`groupID:` for a service group), a stale one is replaced, a live one is refused,
and stopping removes it. Each session carries the kernel-reported identity of the
process that connected:

```swift
let unixTransport = UnixSocketTransport(server: server, path: socketPath)
try await unixTransport.run()

// in a tool:
guard let peer = await Session.current?.peerCredentials, peer.uid == getuid() else {
    throw PermissionDenied()   // nil for every other transport
}
```

See the *Unix-Domain Sockets* article in the documentation for details.

Over HTTP a tool can look at the request its call arrived in, for example to log
the real client behind nginx:

```swift
// in a tool:
let context = RequestContext.current
if let peer = context?.peerAddress, ["127.0.0.1", "::1"].contains(peer),
   let forwarded = context?.httpHeader("X-Forwarded-For") {
    // nginx on this machine appended the last address; the client may have sent the others
    logger.info("Called from \(forwarded)")
}
```

Any client can send `X-Forwarded-For`, so believe it only when `peerAddress`, the
other end of the TCP connection, is a proxy you trust, and use it for logging, not
for authorization. `httpHeaders` contains the header fields that describe the
client and its way through proxies. `Authorization`, `Cookie` and the session ID
are never included, and any further field only when you name it in the transport's
`exposedRequestHeaders`. Both properties belong to the one request, not to its
session, and are `nil` for every other transport. A tool called through the OpenAPI
endpoints runs without a `RequestContext`.

The library writes its log through [swift-log](https://github.com/apple/swift-log).
At `trace` that log contains whole messages: the arguments and results of tools, and
over HTTP the bodies of your own routes, unless they are longer than 1 MB. Treat it as
confidential. At every level the library leaves out the secrets it knows:

- of the URL of a request, and of a URL in a header, everything from the `?` or `#` on,
  and a user name and password
- the bodies at the OAuth endpoints, and the access token a client can send in `_meta`
- the values of `Authorization`, `Proxy-Authorization`, `Cookie` and `Set-Cookie`, and
  of headers with `api-key`, `apikey`, `token`, `secret` or `password` in their name
- of a session ID, all but the first eight characters, which find the lines of a session

If your clients authenticate with another header, name it in the transport's
`redactedLogHeaders`, before the server starts or while it runs. That changes only the
log: a tool can still read the header if it is in `exposedRequestHeaders` as well.

## Typed Client Proxy

SwiftMCP can generate a typed client proxy for any server. This proxy mirrors the
`@MCPTool`, `@MCPResource`, and `@MCPPrompt` signatures and forwards calls through
`MCPServerProxy`. Enable it with `generateClient: true` on the server macro.

```swift
@MCPServer(generateClient: true)
actor Calculator {
    @MCPTool
    func add(a: Int, b: Int) -> Int {
        a + b
    }
}

let url = URL(string: "http://localhost:8080/mcp")!
let config = MCPServerConfig.sse(config: MCPServerSseConfig(url: url))
let proxy = MCPServerProxy(config: config)
try await proxy.connect()

let client = Calculator.Client(proxy: proxy)
let result = try await client.add(a: 2, b: 3)
```

For TCP+Bonjour discovery:

```swift
let config = MCPServerConfig.tcp(config: MCPServerTcpConfig(instanceName: "SwiftMCP Demo"))
let proxy = MCPServerProxy(config: config)
try await proxy.connect()
```

### Discovery scope

Every MCP service advertises on the single service type `_mcp._tcp`. Identity lives
in the Bonjour **instance name**, and how far that name reaches is one decision:

| scope | reach | advertised name for base `Post` |
|---|---|---|
| `.localUser` *(default)* | loopback, name qualified by user | `Post (oliver)` |
| `.localMachine` | loopback, bare name | `Post` |
| `.localNetwork` | the attached link, bare name | `Post` |

Only `.localUser` decorates the name, and only because the decoration is derivable
on *both* sides — client and server are the same user on the same machine. Nothing
qualifies by host: DNS-SD already resolves a service to its target host, and a
hostname changes when the machine is renamed. Two machines advertising the same
name are separated by mDNS, which renames the second to `Post (2)`.

The scope drives binding, advertising, **and** browsing together, so a service can
never be advertised more widely than it is served. Client and server pass the same
*base* name and let the scope derive the rest:

```swift
// server
let transport = TCPBonjourTransport(server: server)               // .localUser
// client
let config = MCPServerTcpConfig(instanceName: server.serverName)  // .localUser
```

`.localUser` is the default because instance names are machine-wide: two accounts
running the same server would otherwise collide, and the second user's client would
silently connect to the first user's process. It prevents that mis-binding — it is
not an access boundary, since a loopback socket is visible to every account on the
machine. Authenticate if you need one.

`.localNetwork` is opt-in — the TCP transport has no authorization hook, so anything
reachable there is reachable unauthenticated unless you add your own layer.

When discovery isn't an option, connect directly and skip it:

```swift
let config = MCPServerTcpConfig(host: "127.0.0.1", port: 8181)
```

To a server on a Unix-domain socket (POSIX sockets, no `Server` trait needed):

```swift
let config = MCPServerConfig.unix(config: MCPServerUnixConfig(path: socketPath))
```

Notes:
- Client generation is opt-in (`generateClient` defaults to `false`).
- Client methods always `throw` to surface transport or server errors.
- Prefer the Streamable HTTP `/mcp` endpoint for new clients. The legacy `/sse` endpoint remains available for backwards compatibility.

## MCP Events

On a modern (`2026-07-28`) connection, servers can advertise application events
and deliver them to webhook subscribers. Declare a type with `@MCPEvent`
(optional `name:` for dotted wire names such as `ci.failed`), publish with
`emit`, and use the era-gated client helpers:

```swift
let events = try await proxy.listEvents()
let delivery = EventsWebhookDelivery(
    url: "https://receiver.example.com/hook",
    secret: WebhookSigner.generateSecret()
)
let subscription = try await proxy.subscribeEvent(name: "ci.failed", delivery: delivery)
try await proxy.unsubscribeEvent(
    name: "ci.failed",
    delivery: EventsWebhookDelivery(url: delivery.url)
)
```

Subscribe requires an authenticated principal (for example
`await proxy.setMeta(["accessToken": .string("…")])`). The demo server exposes `ci.failed`
and an `emitCIFailed` tool. For ChatGPT Work interop, see
[`docs/chatgpt-work-events-runbook.md`](docs/chatgpt-work-events-runbook.md).
Events are not a replacement for protocol notifications — see the DocC article
*Events vs. subscriptions/listen*.

## Session invalidation

For session-based Streamable HTTP (`/mcp`), install an
`MCPServerProxySessionInvalidationHandler` to learn when the server has ended the
session. This also works with a generated `Server.Client(proxy:)`: the connection
owner receives the event even when a tool caller or the idle general notification
stream discovers it first.

```swift
actor ConnectionOwner: MCPServerProxySessionInvalidationHandler {
    func mcpServerProxySessionInvalidated(_ proxy: MCPServerProxy) async {
        do {
            try await proxy.connect()
        } catch {
            // Update the app's connection UI or schedule a later retry.
        }
    }
}

await proxy.setSessionInvalidationHandler(connectionOwner)
if await proxy.isSessionInvalidated {
    // Handle a session that ended before the handler was installed.
}
```

The proxy records `isSessionInvalidated` before scheduling the handler in its own
task, once per established connection. The handler may immediately call `connect()`;
reconnecting resets the state and replays recorded resource subscriptions. Installing
a handler does not replay a past event. Coordinate late-state handling and reconnects
in your connection owner if it also handles callbacks.

A session-bearing POST's HTTP 404 or a fresh general stream GET's HTTP 404 ends the
session. A rejected stream resume point is retried without its cursor first. Tool
callers still receive `MCPServerProxyError.sessionInvalidated`. Local `disconnect()`,
responses from a previous connection, and failed `connect()` attempts do not invoke
the handler; failed connects throw normally. TCP, Unix sockets, stdio, the older
`/sse` transport, and sessionless modern HTTP do not emit this session event.

## Client Notification Handlers

`MCPServerProxy` can also surface typed JSON-RPC notifications from the server.
Use `setNotificationHandler(_:as:handler:)` for custom app/domain events and
use `setLogNotificationHandler(_:)` / `setProgressNotificationHandler(_:)` for
the built-in convenience paths.

```swift
struct RunStatusUpdate: Codable, Sendable {
    let runID: String
    let status: String
}

await proxy.setNotificationHandler("notifications/runStatusChanged", as: RunStatusUpdate.self) { update in
    print("Run \(update.runID) is now \(update.status)")
}
```

## SwiftMCPUtility Proxy Generation

Use `SwiftMCPUtility generate-proxy` to create a client proxy for any MCP server,
including non-SwiftMCP servers. The generated proxy calls `MCPServerProxy` under
the hood, generates typed tool methods from MCP tool schemas, and adds first-class
resource/prompt convenience APIs when the server advertises those capabilities.
Input parameters are inferred from the server's tool schemas, and only string
formats such as `date-time`, `uri`, `uuid`, and `byte` can be mapped to native
types (`Date`, `URL`, `UUID`, `Data`).

```bash
SwiftMCPUtility generate-proxy --sse http://localhost:8080/mcp -o ToolsProxy.swift
```

All generated methods are `async throws` so transport and server errors are surfaced.

### OpenAPI Return Types

If the MCP server exposes an OpenAPI JSON document, pass its URL (or file path)
to `--openapi` to enrich return types. The generator overlays OpenAPI response
schemas onto the MCP tool list, produces Codable structs/enums for structured
responses, and uses those types in the proxy's return signatures.

```bash
SwiftMCPUtility generate-proxy \
  --sse http://localhost:8080/mcp \
  --openapi http://localhost:8080/openapi.json \
  -o ToolsProxy.swift
```

The generated Codable types can be used as-is or replaced with your own models
later if you have local definitions.

## Documentation Extraction

The `@MCPServer` and `@MCPTool` macros extract documentation comments to describe class, parameters and return value.

## Macros Functionality

The macros in this repository provide functionality for defining and exposing tools and servers in the SwiftMCP framework. Here are the main functionalities of the macros:

* `@MCPServer`: This macro is used to define a class or actor as an MCP server. It extracts the server description from documentation comments (or the optional `description:` override). An example of its usage can be seen in the `Demos/SwiftMCPDemo/Calculator.swift` file, where the `Calculator` actor is annotated with `@MCPServer(name: "SwiftMCP Demo")`.
* `@MCPTool`: This macro is used to define functions within an MCP server that can be called as tools. It also extracts documentation comments to describe the function, parameters, and return values. Examples of its usage can be seen in the `Demos/SwiftMCPDemo/Calculator.swift` file, where various functions such as `add`, `subtract`, `testArray`, `multiply`, `divide`, `greet`, `ping`, and `noop` are annotated with `@MCPTool`.
* `@MCPResource`: This macro is used to expose read-only data through URI templates. Resources allow clients to access data using structured URIs with path and query parameters. The macro automatically generates the necessary infrastructure to match URIs against templates and extract parameters.

### Using @MCPResource

The `@MCPResource` macro allows you to expose functions as resources that can be accessed via URI patterns:

```swift
@MCPServer(name: "ResourceServer")
actor ResourceServer {
    /// Get user profile by ID
    @MCPResource("users://{user_id}/profile")
    func getUserProfile(user_id: Int) -> String {
        return "Profile for user \(user_id)"
    }
    
    /// Search users with pagination
    @MCPResource("users://search?q={query}&page={page}", mimeType: "application/json")
    func searchUsers(query: String, page: Int = 1) -> String {
        return """
        {"query": "\(query)", "page": \(page), "results": [...]}
        """
    }
}
```

Key features:
- **URI Templates**: Define patterns with placeholders in curly braces `{param}`
- **Path Parameters**: Extract values from the URI path (e.g., `/users/{id}`)
- **Query Parameters**: Extract values from query strings (e.g., `?page={page}`)
- **Optional Parameters**: Support default values for optional parameters
- **MIME Types**: Optionally specify content type with `mimeType` parameter
- **Type Safety**: Parameters are automatically converted to the correct Swift types

The server automatically provides:
- Resource discovery through `mcpResourceTemplates`
- URI matching and parameter extraction
- Type conversion and validation
- Error handling for missing or invalid parameters

These macros help in automatically generating the necessary metadata and documentation for the MCP server and its tools, making it easier to expose them for JSON-RPC communication and integration with AI models.

## License

This project is licensed under the BSD 2-clause License - see the LICENSE file for details. 
