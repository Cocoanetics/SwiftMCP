#ifndef CSWIFTMCP_TEST_DIAGNOSTICS_H
#define CSWIFTMCP_TEST_DIAGNOSTICS_H

/// Checks that ignoring SIGPIPE does not change this thread's mask, that the
/// temporary block is undone, and that a thread which already blocked SIGPIPE
/// stays blocked. Restores the disposition and the mask. Returns 0 on success.
int swiftmcp_test_sigpipe_roundtrip(void);

#endif
