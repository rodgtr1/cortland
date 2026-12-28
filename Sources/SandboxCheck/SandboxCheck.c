#include "SandboxCheck.h"

// macOS's own (libsystem_sandbox), in no public header. C, since Swift can't call
// a function with variable arguments.
extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

int cortland_sandbox_may_write(pid_t pid, const char *path) {
    const int filterPath = 1, noReport = 0x40000000;
    return sandbox_check(pid, "file-write-data", filterPath | noReport, path) == 0;
}

int cortland_sandbox_may_look_up(pid_t pid, const char *name) {
    const int filterGlobalName = 2, noReport = 0x40000000;
    return sandbox_check(pid, "mach-lookup", filterGlobalName | noReport, name) == 0;
}
