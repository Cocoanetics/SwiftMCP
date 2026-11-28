//
//  SIGPIPEShield.swift
//  SwiftMCP
//
//  See CSwiftMCPSIGPIPE. Internal on purpose: this does not grow the public API.
//  The shield is its own C target because the SwiftBuild backend rejects mixed
//  Swift and C sources in one target.
//

#if os(Linux) || os(Android)
import CSwiftMCPSIGPIPE
#endif

/// Keeps a write to a closed socket from killing the process on Linux and Android.
enum POSIXSignalShield {
    /// Sets the process-wide SIGPIPE action to SIG_IGN. Does not change any
    /// thread's mask. No-op off Linux and Android: Darwin sockets NIO opens
    /// suppress SIGPIPE per descriptor.
    static func ignoreSIGPIPE() {
        #if os(Linux) || os(Android)
        swiftmcp_ignore_sigpipe()
        #endif
    }

    /// Blocks SIGPIPE on this thread for `body`, then restores the previous
    /// mask. Threads `body` creates inherit the block and keep it. No-op off
    /// Linux and Android.
    static func withSIGPIPEBlockedForNewThreads<T>(_ body: () -> T) -> T {
        #if os(Linux) || os(Android)
        swiftmcp_block_sigpipe_on_this_thread()
        defer { swiftmcp_restore_sigpipe_mask() }
        #endif
        return body()
    }

    /// `0` default, `1` ignored, `2` another handler, `-1` if the read failed.
    /// Platforms without the shield report `1`.
    static func sigpipeDisposition() -> Int32 {
        #if os(Linux) || os(Android)
        swiftmcp_sigpipe_state()
        #else
        1
        #endif
    }
}
