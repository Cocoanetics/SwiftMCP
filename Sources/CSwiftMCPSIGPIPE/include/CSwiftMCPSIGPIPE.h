#ifndef CSWIFTMCP_SIGPIPE_H
#define CSWIFTMCP_SIGPIPE_H

/// Blocks SIGPIPE on the calling thread and ignores it process-wide.
/// No-op on platforms where the shield is not implemented; those report the
/// signal as already ignored and blocked.
void swiftmcp_ignore_sigpipe(void);

/// `0` default, `1` ignored, `2` another handler, `-1` if the read failed.
int swiftmcp_sigpipe_state(void);

/// `1` when the calling thread blocks SIGPIPE, `0` when it does not, `-1` on error.
int swiftmcp_sigpipe_is_blocked(void);

#endif
