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
    /// Blocks SIGPIPE on this thread and ignores it for the process.
    /// Threads created afterwards inherit the block. No-op elsewhere: Darwin
    /// sockets NIO opens suppress SIGPIPE per descriptor.
    static func ignoreSIGPIPEOnThisThread() {
        #if os(Linux) || os(Android)
        swiftmcp_ignore_sigpipe()
        #endif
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
