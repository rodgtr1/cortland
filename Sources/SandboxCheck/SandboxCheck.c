#include "SandboxCheck.h"

// macOS's own (libsystem_sandbox), in no public header. C, since Swift can't call
// a function with variable arguments.
extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

int cortland_sandbox_may_write(pid_t pid, const char *path) {
    const int filterPath = 1, noReport = 0x40000000;
    return sandbox_check(pid, "file-write-data", filterPath | noReport, path) == 0;
}
