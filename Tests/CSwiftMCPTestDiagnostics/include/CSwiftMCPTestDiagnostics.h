#ifndef CSWIFTMCP_TEST_DIAGNOSTICS_H
#define CSWIFTMCP_TEST_DIAGNOSTICS_H

/// Checks that ignoring SIGPIPE does not change this thread's mask, that the
/// temporary block is undone, and that a thread which already blocked SIGPIPE
/// stays blocked. Runs in a fresh process; the runner's signal state is untouched.
/// Returns 0 on success, 1...5 for assertion failures, 100...105 for harness
/// failures, 124 for timeout, or 128 + signal for a child killed by a signal.
int swiftmcp_test_sigpipe_roundtrip(void);

/// Coordinates a SIG_DFL restore between the ignore and inspection. Deliberate
/// signal changes run only in child processes. With isolation disabled, returns
/// 1 (the historical failure); with isolation enabled, returns 0 on success.
int swiftmcp_test_sigpipe_competing_restore(int isolated);

#endif
