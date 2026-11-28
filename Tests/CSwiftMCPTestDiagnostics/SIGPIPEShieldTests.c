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
void swiftmcp_block_sigpipe_on_this_thread(void);
void swiftmcp_restore_sigpipe_mask(void);
int swiftmcp_sigpipe_state(void);
int swiftmcp_sigpipe_is_blocked(void);

static void restore_sigpipe(const struct sigaction *previous, const sigset_t *previousMask) {
    /* Hold SIGPIPE across the disposition restore so a pending signal is not
       delivered as the default action, then put the original mask back. */
    sigset_t hold;
    sigemptyset(&hold);
    sigaddset(&hold, SIGPIPE);
    (void)pthread_sigmask(SIG_BLOCK, &hold, NULL);
    (void)sigaction(SIGPIPE, previous, NULL);
    (void)pthread_sigmask(SIG_SETMASK, previousMask, NULL);
}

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
    int wasBlocked = sigismember(&previousMask, SIGPIPE);
    if (wasBlocked < 0) {
        return -1;
    }

    int result = 0;
    swiftmcp_ignore_sigpipe();
    if (swiftmcp_sigpipe_state() != 1) {
        result = 1;
    } else if (swiftmcp_sigpipe_is_blocked() != wasBlocked) {
        result = 2;
    } else {
        swiftmcp_block_sigpipe_on_this_thread();
        int nowBlocked = swiftmcp_sigpipe_is_blocked();
        swiftmcp_restore_sigpipe_mask();
        if (nowBlocked != 1) {
            result = 3;
        } else if (swiftmcp_sigpipe_is_blocked() != wasBlocked) {
            result = 4;
        } else {
            sigset_t force;
            sigemptyset(&force);
            sigaddset(&force, SIGPIPE);
            if (pthread_sigmask(SIG_BLOCK, &force, NULL) != 0) {
                result = -1;
            } else {
                swiftmcp_block_sigpipe_on_this_thread();
                swiftmcp_restore_sigpipe_mask();
                if (swiftmcp_sigpipe_is_blocked() != 1) {
                    result = 5;
                }
            }
        }
    }

    restore_sigpipe(&previous, &previousMask);
    return result;
}

#else

int swiftmcp_test_sigpipe_roundtrip(void) { return 0; }

#endif
