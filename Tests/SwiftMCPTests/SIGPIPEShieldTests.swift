//
//  SIGPIPEShieldTests.swift
//  SwiftMCP
//
//  The shield is exercised here on Darwin too: the C implementation is
//  compiled for Apple so this host can run it. The round trip restores the
//  previous disposition and this thread's mask before it returns.
//

#if canImport(Darwin) || os(Linux) || os(Android)
import CSwiftMCPTestDiagnostics
import Testing

@Suite("SIGPIPE shield", .serialized)
struct SIGPIPEShieldTests {
    @Test("Ignoring SIGPIPE blocks it on this thread and sets SIG_IGN")
    func ignoreBlocksAndIgnores() {
        #expect(swiftmcp_test_sigpipe_roundtrip() == 0)
    }
}
#endif
