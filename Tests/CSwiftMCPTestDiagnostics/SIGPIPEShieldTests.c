//
//  SIGPIPEShieldTests.c
//  SwiftMCP
//
//  Runs signal-state checks in a fresh process, before the test runner starts.
//  posix_spawn avoids Swift, Foundation, and C thread-local initialization in
//  the child of a multithreaded fork.
//

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "CSwiftMCPTestDiagnostics.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

#if defined(__linux__) || defined(__ANDROID__) || (defined(__APPLE__) && TARGET_OS_OSX)
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <crt_externs.h>
#include <mach-o/dyld.h>
#else
extern char **environ;
#endif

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

/* 1...5 retain the assertion codes from the original helper. Infrastructure
   errors use 100...105, timeout is 124, and signal exits are 128 + signal. */
enum { setupFailed = 100, spawnFailed, waitFailed, channelFailed, competitorFailed,
       parentStateChanged, timedOut = 124 };

static char **runnerArguments;
static char **runnerEnvironment;
static size_t environmentCount;

#if !defined(__APPLE__)
/* Linux libcs do not share a constructor-argument ABI: musl calls void(void).
   Read the kernel's NUL-delimited argv instead, preserving empty arguments.
   /proc is already required to locate this executable for posix_spawn. */
static char **read_runner_arguments(void) {
    FILE *stream = fopen("/proc/self/cmdline", "r");
    if (stream == NULL) { return NULL; }
    char **arguments = NULL;
    size_t count = 0;
    char *argument = NULL;
    size_t capacity = 0;
    ssize_t length;
    while ((length = getdelim(&argument, &capacity, '\0', stream)) > 0) {
        if (argument[length - 1] != '\0') { break; }
        char **expanded = realloc(arguments, (count + 2) * sizeof(char *));
        if (expanded == NULL) { break; }
        arguments = expanded;
        arguments[count++] = argument;
        arguments[count] = NULL;
        argument = NULL;
        capacity = 0;
    }
    int complete = feof(stream) && !ferror(stream) && length < 0 && count > 0;
    free(argument);
    fclose(stream);
    if (!complete) {
        for (size_t index = 0; index < count; index++) { free(arguments[index]); }
        free(arguments);
        return NULL;
    }
    return arguments;
}
#endif

/* All handshakes and waits have a deadline, including a failed child startup.
   No SIGPIPE is sent: a peer going away must be an error, not a process death. */
static int exchange_byte(int fd, int sending) {
    struct pollfd event = { .fd = fd, .events = sending ? POLLOUT : POLLIN };
    int ready;
    do { ready = poll(&event, 1, 5000); } while (ready < 0 && errno == EINTR);
    if (ready <= 0) { return channelFailed; }
    char byte = 0;
    ssize_t count;
    do {
        count = sending ? send(fd, &byte, 1, 0) : recv(fd, &byte, 1, 0);
    } while (count < 0 && errno == EINTR);
    return count == 1 ? 0 : channelFailed;
}

static int roundtrip(int coordinationFD) {
    struct sigaction previous;
    memset(&previous, 0, sizeof(previous));
    if (sigaction(SIGPIPE, NULL, &previous) != 0) {
        return -1;
    }
    sigset_t previousMask;
    if (pthread_sigmask(SIG_SETMASK, NULL, &previousMask) != 0) {
        return -1;
    }
    /* Explicitly exercise the initially-unblocked case, regardless of the
       runner's inherited mask, then the initially-blocked case below. */
    sigset_t force;
    sigemptyset(&force);
    sigaddset(&force, SIGPIPE);
    if (pthread_sigmask(SIG_UNBLOCK, &force, NULL) != 0) {
        return setupFailed;
    }

    int result = 0;
    swiftmcp_ignore_sigpipe();
    if (coordinationFD >= 0 &&
        (exchange_byte(coordinationFD, 1) != 0 || exchange_byte(coordinationFD, 0) != 0)) {
        result = channelFailed;
    } else if (swiftmcp_sigpipe_state() != 1) {
        result = 1;
    } else if (swiftmcp_sigpipe_is_blocked() != 0) {
        result = 2;
    } else {
        swiftmcp_block_sigpipe_on_this_thread();
        int nowBlocked = swiftmcp_sigpipe_is_blocked();
        swiftmcp_restore_sigpipe_mask();
        if (nowBlocked != 1) {
            result = 3;
        } else if (swiftmcp_sigpipe_is_blocked() != 0) {
            result = 4;
        } else {
            if (pthread_sigmask(SIG_BLOCK, &force, NULL) != 0) {
                result = -1;
            } else {
                swiftmcp_ignore_sigpipe();
                if (swiftmcp_sigpipe_state() != 1 || swiftmcp_sigpipe_is_blocked() != 1) {
                    result = 5;
                }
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

static int run_isolated(const char *mode, int coordinationFD) {
    char executable[PATH_MAX];
#if defined(__APPLE__)
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size) != 0) { return setupFailed; }
#else
    ssize_t size = readlink("/proc/self/exe", executable, sizeof(executable) - 1);
    if (size < 0 || size == sizeof(executable) - 1) { return setupFailed; }
    executable[size] = '\0';
#endif
    if (runnerArguments == NULL || runnerEnvironment == NULL) { return setupFailed; }

    /* Preserve the startup environment (notably Android's LD_LIBRARY_PATH)
       and reuse the runner's arguments so macOS loads this test bundle too.
       The constructor exits before either test framework starts a suite. */
    char marker[128] = "SWIFTMCP_SIGPIPE_TEST_CHILD=";
    if (strlen(marker) + strlen(mode) >= sizeof(marker)) { return setupFailed; }
    strcat(marker, mode);
    char **environment = calloc(environmentCount + 2, sizeof(char *));
    if (environment == NULL) { return setupFailed; }
    memcpy(environment, runnerEnvironment, environmentCount * sizeof(char *));
    environment[environmentCount] = marker;
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        free(environment);
        return setupFailed;
    }
    int error = 0;
    if (coordinationFD >= 0) {
        error = posix_spawn_file_actions_adddup2(&actions, coordinationFD, 3);
    }
    posix_spawnattr_t attributes;
    if (posix_spawnattr_init(&attributes) != 0) {
        posix_spawn_file_actions_destroy(&actions);
        free(environment);
        return setupFailed;
    }
    /* A top-level helper owns a process group; nested helpers inherit it so
       timeout cleanup also kills any descendants still doing a handshake. */
    int ownsGroup = getenv("SWIFTMCP_SIGPIPE_TEST_CHILD") == NULL;
    if (ownsGroup && (posix_spawnattr_setpgroup(&attributes, 0) != 0 ||
        posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP) != 0)) {
        error = setupFailed;
    }
    pid_t child = -1;
    if (error == 0) {
        error = posix_spawn(&child, executable, &actions, &attributes, runnerArguments, environment);
    }
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    free(environment);
    if (error != 0) { return spawnFailed; }

    struct timespec start, now;
    if (clock_gettime(CLOCK_MONOTONIC, &start) != 0) {
        error = waitFailed;
    }
    int status = 0;
    while (error == 0) {
        pid_t waited = waitpid(child, &status, WNOHANG);
        if (waited == child) {
            if (WIFEXITED(status)) { return WEXITSTATUS(status); }
            return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : waitFailed;
        }
        if (waited < 0 && errno != EINTR) { return waitFailed; }
        if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
            error = waitFailed;
        } else if (now.tv_sec - start.tv_sec >= 15) {
            error = timedOut;
        } else {
            struct timespec pause = { .tv_nsec = 10000000 };
            (void)nanosleep(&pause, NULL);
        }
    }
    (void)kill(ownsGroup ? -child : child, SIGKILL);
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    return error;
}

static void *restore_default(void *context) {
    int fd = *(int *)context;
    int result = exchange_byte(fd, 0);
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = SIG_DFL;
    sigemptyset(&action.sa_mask);
    if (result == 0 && sigaction(SIGPIPE, &action, NULL) != 0) { result = competitorFailed; }
    if (result == 0) { result = exchange_byte(fd, 1); }
    return (void *)(intptr_t)result;
}

static int competing_restore(int isolated) {
    int channel[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, channel) != 0) { return setupFailed; }
    for (int index = 0; index < 2; index++) {
        if (fcntl(channel[index], F_SETFD, FD_CLOEXEC) != 0) {
            close(channel[0]); close(channel[1]);
            return setupFailed;
        }
    }
    /* Block only in this isolated coordinator. Its competitor inherits the
       block, so failed socket handshakes cannot deliver a fatal SIGPIPE. */
    sigset_t blocked;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGPIPE);
    if (pthread_sigmask(SIG_BLOCK, &blocked, NULL) != 0) {
        close(channel[0]); close(channel[1]);
        return setupFailed;
    }
    pthread_t competitor;
    if (pthread_create(&competitor, NULL, restore_default, &channel[0]) != 0) {
        close(channel[0]); close(channel[1]);
        return setupFailed;
    }
    /* Ordering: roundtrip installs SIG_IGN, competitor restores SIG_DFL,
       roundtrip inspects its disposition. The shared-process baseline must
       return 1; isolation must pass and leave the coordinator at SIG_DFL. */
    int result = isolated ? run_isolated("coordinated", channel[1]) : roundtrip(channel[1]);
    void *competitorResult = NULL;
    if (pthread_join(competitor, &competitorResult) != 0 || competitorResult != NULL) {
        result = competitorFailed;
    } else if (isolated && result == 0 &&
               (swiftmcp_sigpipe_state() != 0 || swiftmcp_sigpipe_is_blocked() != 1)) {
        result = parentStateChanged;
    }
    close(channel[0]); close(channel[1]);
    return result;
}

/* A fresh exec is essential: the production shield uses C thread-local
   storage, whose first access can allocate on Darwin. No test or runtime code
   is called between fork and exec (posix_spawn owns that transition). */
__attribute__((constructor))
static void sigpipe_test_child(void) {
#if defined(__APPLE__)
    runnerArguments = *_NSGetArgv();
    char **envp = *_NSGetEnviron();
#else
    runnerArguments = read_runner_arguments();
    char **envp = environ;
#endif
    const char *mode = getenv("SWIFTMCP_SIGPIPE_TEST_CHILD");
    if (runnerArguments == NULL || envp == NULL) {
        if (mode != NULL) { _exit(setupFailed); }
        return;
    }
    /* Snapshot before suites can mutate the environment. Never set/unset a
       process-wide marker in the parent; each spawn receives its own vector. */
    size_t count = 0;
    while (envp[count] != NULL) { count++; }
    runnerEnvironment = calloc(count + 1, sizeof(char *));
    if (runnerEnvironment == NULL) {
        if (mode != NULL) { _exit(setupFailed); }
        return;
    }
    for (size_t index = 0; index < count; index++) {
        if (strncmp(envp[index], "SWIFTMCP_SIGPIPE_TEST_CHILD=", 26) == 0) { continue; }
        char *entry = strdup(envp[index]);
        if (entry == NULL) {
            if (mode != NULL) { _exit(setupFailed); }
            for (size_t saved = 0; saved < environmentCount; saved++) { free(runnerEnvironment[saved]); }
            free(runnerEnvironment);
            runnerEnvironment = NULL;
            return;
        }
        runnerEnvironment[environmentCount++] = entry;
    }
    if (mode == NULL) { return; }
    int result = setupFailed;
    if (strcmp(mode, "roundtrip") == 0) { result = roundtrip(-1); }
    else if (strcmp(mode, "coordinated") == 0) { result = roundtrip(3); }
    else if (strcmp(mode, "shared") == 0) { result = competing_restore(0); }
    else if (strcmp(mode, "isolated") == 0) { result = competing_restore(1); }
    _exit(result < 0 ? setupFailed : result);
}

int swiftmcp_test_sigpipe_roundtrip(void) { return run_isolated("roundtrip", -1); }

int swiftmcp_test_sigpipe_competing_restore(int isolated) {
    return run_isolated(isolated ? "isolated" : "shared", -1);
}

#else

int swiftmcp_test_sigpipe_roundtrip(void) { return 0; }
int swiftmcp_test_sigpipe_competing_restore(int isolated) { (void)isolated; return 0; }

#endif
