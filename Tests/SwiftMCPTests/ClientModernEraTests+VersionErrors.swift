#if Client
import Testing
import Foundation
@testable import SwiftMCP

extension ClientModernEraTests {
    private final class ProbeAttempt: @unchecked Sendable {
        private let lock = NSLock()
        private var first = true

        func takeFirst() -> Bool {
            lock.withLock {
                defer { first = false }
                return first
            }
        }
    }

    @Test("Recognized version errors offering only legacy revisions cannot downgrade",
          arguments: [-32022, -32004], [MCPClientEraPreference.auto, .modern])
    func unsupportedProbeVersion(code: Int, preference: MCPClientEraPreference) async throws {
        let supported = [MCPProtocolVersion.latest]
        let fake = FakeLineServer { message in
            guard case .request(let request) = message else { return nil }
            if request.method == "initialize" {
                return FakeLineServer.ok(request, FakeLineServer.initializeResult)
            }
            return FakeLineServer.fail(request, code, data: .object([
                "supported": .array(supported.map { .string($0) }),
                "requested": .string(MCPProtocolVersion.modern)
            ]))
        }
        let proxy = await makeModernProxy(fake, preference: preference)
        do {
            try await proxy.establishConnection(clientName: "t", clientVersion: "1")
            Issue.record("expected unsupportedProtocolVersion")
        } catch MCPServerProxyError.unsupportedProtocolVersion(let versions) {
            #expect(versions == supported)
        }
        #expect(fake.requests("initialize").isEmpty)
        #expect(fake.requests("server/discover").count == 1)
        #expect(await proxy.negotiatedEra == nil)
        await proxy.disconnect()
    }

    @Test("A version error retries discovery with a supported modern version",
          arguments: [-32022, -32004], [MCPClientEraPreference.auto, .modern])
    func retryModernProbe(code: Int, preference: MCPClientEraPreference) async throws {
        let attempt = ProbeAttempt()
        let fake = FakeLineServer { message in
            guard case .request(let request) = message else { return nil }
            if request.method == "server/discover", !attempt.takeFirst() {
                return FakeLineServer.ok(request, FakeLineServer.discoverResult([MCPProtocolVersion.modern]))
            }
            return FakeLineServer.fail(request, code, data: .object([
                "supported": .array([.string(MCPProtocolVersion.modern)]),
                "requested": .string(MCPProtocolVersion.modern)
            ]))
        }
        let proxy = await makeModernProxy(fake, preference: preference)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")
        #expect(await proxy.negotiatedEra == .modern)
        #expect(await proxy.modernProtocolVersion == MCPProtocolVersion.modern)
        #expect(await proxy.serverName == "Fake")
        #expect(fake.requests("initialize").isEmpty)
        let probes = fake.requests("server/discover")
        #expect(probes.count == 2)
        #expect(Set(probes.map(\.id)).count == 2)
        #expect(probes.allSatisfy {
            $0.params?["_meta"]?[MCPMetaKey.protocolVersion]?.stringValue == MCPProtocolVersion.modern
        })
        await proxy.disconnect()
    }

    @Test("A repeated version rejection terminates without a legacy handshake",
          arguments: [-32022, -32004], [MCPClientEraPreference.auto, .modern])
    func repeatedVersionRejection(code: Int, preference: MCPClientEraPreference) async throws {
        let fake = FakeLineServer { message in
            guard case .request(let request) = message else { return nil }
            return FakeLineServer.fail(request, code, data: .object([
                "supported": .array([.string(MCPProtocolVersion.modern)]),
                "requested": .string(MCPProtocolVersion.modern)
            ]))
        }
        let proxy = await makeModernProxy(fake, preference: preference)
        do {
            try await proxy.establishConnection(clientName: "t", clientVersion: "1")
            Issue.record("expected unsupportedProtocolVersion")
        } catch MCPServerProxyError.unsupportedProtocolVersion(let supported) {
            #expect(supported == [MCPProtocolVersion.modern])
        }
        #expect(fake.requests("server/discover").count == 2)
        #expect(fake.requests("initialize").isEmpty)
        await proxy.disconnect()
    }

    @Test("A legacy error after a recognized modern rejection cannot downgrade",
          arguments: [MCPClientEraPreference.auto, .modern])
    func retryCannotDowngrade(preference: MCPClientEraPreference) async throws {
        let attempt = ProbeAttempt()
        let fake = FakeLineServer { message in
            guard case .request(let request) = message else { return nil }
            if !attempt.takeFirst() {
                return FakeLineServer.fail(request, -32601)
            }
            return FakeLineServer.fail(request, -32022, data: .object([
                "supported": .array([.string(MCPProtocolVersion.modern)]),
                "requested": .string(MCPProtocolVersion.modern)
            ]))
        }
        let proxy = await makeModernProxy(fake, preference: preference)
        await #expect(throws: MCPServerProxyError.self) {
            try await proxy.establishConnection(clientName: "t", clientVersion: "1")
        }
        #expect(fake.requests("server/discover").count == 2)
        #expect(fake.requests("initialize").isEmpty)
        await proxy.disconnect()
    }

    @Test("Implementation-defined -32004 without version data still permits legacy fallback")
    func bareDraftCodeIsNotModern() async throws {
        let fake = FakeLineServer { message in
            guard case .request(let request) = message else { return nil }
            return request.method == "initialize"
                ? FakeLineServer.ok(request, FakeLineServer.initializeResult)
                : FakeLineServer.fail(request, -32004)
        }
        let proxy = await makeModernProxy(fake, preference: .auto)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")
        #expect(await proxy.negotiatedEra == .legacy)
        #expect(fake.requests("initialize").count == 1)
        await proxy.disconnect()
    }

    @Test("Modern tool calls preserve canonical and draft version errors", arguments: [-32022, -32004])
    func toolCallVersionError(code: Int) async throws {
        let fake = makeModernServer { request in
            FakeLineServer.fail(request, code, data: .object([
                "supported": .array([.string("2099-01-01")]),
                "requested": .string(MCPProtocolVersion.modern)
            ]))
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")
        do {
            _ = try await proxy.callTool("x")
            Issue.record("expected unsupportedProtocolVersion")
        } catch MCPServerProxyError.unsupportedProtocolVersion(let supported) {
            #expect(supported == ["2099-01-01"])
        }
        #expect(await proxy.negotiatedEra == .modern)
        #expect(fake.requests("initialize").isEmpty)
        await proxy.disconnect()
    }
}
#endif
