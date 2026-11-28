#ifndef CSWIFTMCP_TEST_DIAGNOSTICS_H
#define CSWIFTMCP_TEST_DIAGNOSTICS_H

/// Calls the shield, checks SIGPIPE is ignored and blocked, then restores the
/// disposition and this thread's mask. Returns 0 on success.
int swiftmcp_test_sigpipe_roundtrip(void);

#endif
