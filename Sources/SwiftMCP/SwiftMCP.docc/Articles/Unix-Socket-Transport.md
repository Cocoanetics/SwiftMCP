# Unix-Domain Sockets

Serve a daemon to command-line clients on the same machine over a Unix-domain socket, and know which user is calling.

## Overview

``UnixSocketTransport`` listens on a filesystem path and speaks the same
newline-delimited JSON-RPC as ``TCPBonjourTransport``: one ``Session`` per
connection, notifications and broadcasts over the same connection. It is built
on swift-nio, so one implementation serves macOS and Linux, and it needs neither
Bonjour nor the Network framework.

Two things set it apart from TCP:

- **The file mode decides who may connect.** The socket file is created with
  mode `0600`, so only its owner can connect, unless you ask for another mode
  and group. They are set before the socket listens.
- **The kernel tells the server who did connect.** Each connection's peer user,
  group and (where reported) process ID are read when it is accepted and stored
  on its session as ``Session/peerCredentials``.

## Serving

Run it like the other bundled transports — coupled to a server, or decoupled
and handed to ``MCPServer/serve(over:gracefulShutdownSignals:logger:)``:

```swift
// Server-coupled: run it yourself.
let transport = UnixSocketTransport(server: server, path: socketPath)
try await transport.run()

// Decoupled: next to other transports, with signal handling and ordered shutdown.
let unix = UnixSocketTransport(path: socketPath)
try await server.serve(over: [unix, HTTPSSETransport(host: "127.0.0.1", port: 8080)], logger: log)
```

For a daemon whose clients share a service group rather than a user, widen the
mode and name the group:

```swift
let transport = UnixSocketTransport(server: server, path: "/run/postd/postd.sock",
                                    mode: 0o660, groupID: serviceGroupID)
```

### The socket file

- **At start**, a socket file nobody listens on — left by a server that crashed —
  is removed. If another server is listening on the path, ``UnixSocketTransport/start()``
  throws ``UnixSocketError/addressInUse(path:)`` and leaves it alone; if something
  other than a socket is there, it throws ``UnixSocketError/notASocket(path:)``.
- **At stop**, the socket file is removed, provided it is still the one this
  transport created.
- **Path length** is limited by `sockaddr_un`: 103 bytes on Apple platforms,
  107 on Linux. A longer path fails with
  ``UnixSocketError/pathTooLong(path:length:limit:)``. Keep sockets in a short
  directory: the per-user temporary directory on macOS uses half the budget.
- **Android** builds the transport, but its SELinux policy decides which
  processes may create socket files and where. A process without that right
  gets ``UnixSocketError/operationFailed(operation:path:errno:)`` from `bind()`
  with `EACCES`.

## Authorizing on the caller

Inside a tool call, ``Session/peerCredentials`` names the process at the other
end of the socket. The values come from the kernel (`LOCAL_PEERCRED` and
`LOCAL_PEERPID` on Apple platforms, `SO_PEERCRED` on Linux), so a client cannot
claim to be someone else:

```swift
@MCPTool(description: "Creates an API key")
func createAPIKey(name: String) async throws -> String {
    guard let peer = await Session.current?.peerCredentials, peer.uid == getuid() else {
        throw APIKeyError.notPermitted   // not the daemon's user, over the local socket
    }
    return try keyStore.create(name: name)
}
```

Sessions of every other transport — HTTP, TCP, stdio, in-process — have no peer
credentials, so `nil` always means "did not come over the Unix socket". A Unix
socket connection whose credentials cannot be read is closed rather than served
without them.

## Connecting

The client connects with ``MCPServerConfig/unix(config:)``:

```swift
let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: socketPath)))
await proxy.setMeta(["accessToken": .string(token)])
try await proxy.connect()
```

The connection uses plain POSIX sockets, so it needs neither the `Server` trait
nor swift-nio. Base metadata set with ``MCPServerProxy/setMeta(_:)`` rides along
as it does over TCP: on a legacy-era connection `initialize` stores
`_meta.accessToken` on the session (``Session/accessToken``); on a modern-era
connection, which has no `initialize`, each request carries it in its `_meta`
(`RequestContext.current?.meta?.accessToken`).

Connecting where nothing listens fails with
``UnixSocketError/connectionFailed(path:errno:)`` — `ENOENT` when the socket
file is missing, `ECONNREFUSED` when nobody listens on it, `EACCES` when its
mode keeps the caller out.

## Topics

### Server

- ``UnixSocketTransport``
- ``PeerCredentials``
- ``Session/peerCredentials``

### Client

- ``MCPServerUnixConfig``
- ``MCPServerConfig/unix(config:)``

### Errors

- ``UnixSocketError``
