//
//  SIGPIPEShieldTests.swift
//  SwiftMCP
//
//  The shield is exercised here on Darwin too: the C implementation is
//  compiled for Apple so this host can run it. Signal changes run in fresh
//  processes, isolated from all other suites (not just this serialized suite).
//

// iOS-family test hosts cannot launch subprocesses.
#if os(macOS) || os(Linux) || os(Android)
import CSwiftMCPTestDiagnostics
import Testing

@Suite("SIGPIPE shield", .serialized)
struct SIGPIPEShieldTests {
    @Test("SIG_IGN does not block SIGPIPE, and the temporary block is restored")
    func ignoreDoesNotBlockAndMaskRestores() {
        let result = swiftmcp_test_sigpipe_roundtrip()
        #expect(result == 0, "SIGPIPE round trip returned \(result)")
    }

    @Test("A competing SIG_DFL restore breaks the shared check but not the isolated check")
    func competingDispositionRestoreIsIsolated() {
        let sharedResult = swiftmcp_test_sigpipe_competing_restore(0)
        #expect(sharedResult == 1, "Shared-process baseline returned \(sharedResult)")

        let isolatedResult = swiftmcp_test_sigpipe_competing_restore(1)
        #expect(isolatedResult == 0, "Isolated round trip returned \(isolatedResult)")
    }
}
#endif
