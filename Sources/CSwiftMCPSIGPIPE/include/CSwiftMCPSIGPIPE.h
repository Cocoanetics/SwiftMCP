#ifndef CSWIFTMCP_SIGPIPE_H
#define CSWIFTMCP_SIGPIPE_H

/// Sets the process-wide SIGPIPE action to SIG_IGN. Does not change any
/// thread's signal mask. No-op on platforms where the shield is not
/// implemented; those report the signal as already ignored.
void swiftmcp_ignore_sigpipe(void);

/// Blocks SIGPIPE on the calling thread so threads it creates inherit the
/// block. Pair with `swiftmcp_restore_sigpipe_mask`. No-op where the shield
/// is not implemented.
void swiftmcp_block_sigpipe_on_this_thread(void);

/// Undoes one `swiftmcp_block_sigpipe_on_this_thread` on this thread. A thread
/// that already blocked SIGPIPE stays blocked. Threads created while it was
/// blocked keep their own copy of the mask.
void swiftmcp_restore_sigpipe_mask(void);

/// `0` default, `1` ignored, `2` another handler, `-1` if the read failed.
int swiftmcp_sigpipe_state(void);

/// `1` when the calling thread blocks SIGPIPE, `0` when it does not, `-1` on error.
int swiftmcp_sigpipe_is_blocked(void);

#endif
