//
//  SIGPIPEShield.c
//  SwiftMCP
//
//  Linux and Android have no per-socket SO_NOSIGPIPE, and NIO's writev cannot
//  pass MSG_NOSIGNAL. NIO ignores SIGPIPE once (signal(SIGPIPE, SIG_IGN)) and
//  never installs that ignore again.
//
//  FoundationNetworking's URLSession is libcurl. The HTTP easy handle sets
//  CURLOPT_NOSIGNAL, but the multi-handle admin handle does not. That handle
//  runs sigpipe_ignore / sigpipe_restore (libcurl lib/sigpipe.h): it snapshots
//  the current disposition and writes it back when the transfer ends. A
//  transfer that started at SIG_DFL puts SIG_DFL back, and the next NIO writev
//  to a closed socket kills the process. SIGPIPE does not dump, so the Android
//  test run ends with no crash line. This package never sets SIG_DFL.
//  MCPWebhookTransport posts through URLSession and has no raw socket write.
//
//  Blocking SIGPIPE on the caller makes threads it creates inherit the mask,
//  so their writev returns EPIPE even after a later sigpipe_restore. Ignoring
//  it process-wide, including from a constructor, makes the first libcurl
//  snapshot SIG_IGN. Both are libc calls and safe to run from a constructor.
//

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "CSwiftMCPSIGPIPE.h"

#if defined(__linux__) || defined(__ANDROID__) || defined(__APPLE__)
#include <pthread.h>
#include <signal.h>
#include <string.h>

void swiftmcp_ignore_sigpipe(void) {
    sigset_t blocked;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGPIPE);
    (void)pthread_sigmask(SIG_BLOCK, &blocked, NULL);

    struct sigaction ignored;
    memset(&ignored, 0, sizeof(ignored));
    ignored.sa_handler = SIG_IGN;
    sigemptyset(&ignored.sa_mask);
    ignored.sa_flags = SA_RESTART;
    (void)sigaction(SIGPIPE, &ignored, NULL);
}

int swiftmcp_sigpipe_state(void) {
    struct sigaction current;
    memset(&current, 0, sizeof(current));
    if (sigaction(SIGPIPE, NULL, &current) != 0) {
        return -1;
    }
    if ((current.sa_flags & SA_SIGINFO) != 0) {
        return 2;
    }
    if (current.sa_handler == SIG_DFL) {
        return 0;
    }
    if (current.sa_handler == SIG_IGN) {
        return 1;
    }
    return 2;
}

int swiftmcp_sigpipe_is_blocked(void) {
    sigset_t current;
    if (pthread_sigmask(SIG_SETMASK, NULL, &current) != 0) {
        return -1;
    }
    int member = sigismember(&current, SIGPIPE);
    if (member < 0) {
        return -1;
    }
    return member;
}

#if defined(__linux__) || defined(__ANDROID__)
/* 101 is the earliest priority available to user code, so this runs before
   other constructors can snapshot SIG_DFL for a later restore. */
__attribute__((constructor(101), used))
static void swiftmcp_shield_sigpipe_at_load(void) {
    swiftmcp_ignore_sigpipe();
}
#endif

#else

void swiftmcp_ignore_sigpipe(void) {}

int swiftmcp_sigpipe_state(void) { return 1; }

int swiftmcp_sigpipe_is_blocked(void) { return 1; }

#endif
