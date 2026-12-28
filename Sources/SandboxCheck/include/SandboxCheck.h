#pragma once
#include <sys/types.h>

/// Whether process `pid`, a sandboxed one, may write to the folder at `path`,
/// which must exist. 0 for a process that has ended.
int cortland_sandbox_may_write(pid_t pid, const char *path);

/// Whether process `pid` may look up the Mach service `name`, which needn't
/// exist. 1 for one with no sandbox, 0 for one that has ended.
int cortland_sandbox_may_look_up(pid_t pid, const char *name);
