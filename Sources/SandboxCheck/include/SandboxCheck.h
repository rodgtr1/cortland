#pragma once
#include <sys/types.h>

/// Whether process `pid`, a sandboxed one, may write to the folder at `path`,
/// which must exist. 0 for a process that has ended.
int cortland_sandbox_may_write(pid_t pid, const char *path);
