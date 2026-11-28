//
//  SIGPIPEShieldTests.c
//  SwiftMCP
//
//  Restores the disposition and the calling thread's mask after the shield
//  test so the rest of the suite keeps the SIGPIPE state it started with.
//

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "CSwiftMCPTestDiagnostics.h"

#if defined(__linux__) || defined(__ANDROID__) || defined(__APPLE__)
#include <pthread.h>
#include <signal.h>
#include <string.h>

void swiftmcp_ignore_sigpipe(void);
int swiftmcp_sigpipe_state(void);
int swiftmcp_sigpipe_is_blocked(void);

int swiftmcp_test_sigpipe_roundtrip(void) {
    struct sigaction previous;
    memset(&previous, 0, sizeof(previous));
    if (sigaction(SIGPIPE, NULL, &previous) != 0) {
        return -1;
    }
    sigset_t previousMask;
    if (pthread_sigmask(SIG_SETMASK, NULL, &previousMask) != 0) {
        return -1;
    }

    swiftmcp_ignore_sigpipe();
    int ignored = swiftmcp_sigpipe_state() == 1;
    int blocked = swiftmcp_sigpipe_is_blocked() == 1;

    /* Restore while SIGPIPE is still blocked, so a pending SIGPIPE is not
       delivered as the default action on the way out. */
    (void)sigaction(SIGPIPE, &previous, NULL);
    (void)pthread_sigmask(SIG_SETMASK, &previousMask, NULL);
    if (!ignored) {
        return 1;
    }
    if (!blocked) {
        return 2;
    }
    return 0;
}

#else

int swiftmcp_test_sigpipe_roundtrip(void) { return 0; }

#endif
