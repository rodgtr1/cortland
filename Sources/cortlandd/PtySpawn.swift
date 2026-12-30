import CortlandDaemonProtocol
import Darwin

/// Starts a session's child on a new pseudo-terminal.
enum PtySpawn {
    struct Child {
        let pid: pid_t
        /// Non-blocking, close-on-exec.
        let master: Int32
    }

    struct Failure: Error {
        let code: Int32
    }

    static func start(_ request: SpawnRequest) throws(Failure) -> Child {
        let env = environment(request)
        let program = request.program.isEmpty
            ? getenv("SHELL").map { String(cString: $0) } ?? "/bin/sh"
            : request.program
        let executable = resolve(program, path: value("PATH", in: env))

        // Everything the child needs is built before forking: between fork and
        // exec it may only make async-signal-safe calls.
        let cArgv = cStrings([request.argv0 ?? program] + request.args)
        let cEnv = cStrings(env)
        let cExecutable = strdup(executable)!
        let cCwd = strdup(request.cwd)!
        let cHome = strdup(value("HOME", in: env) ?? "")!
        defer {
            for list in [cArgv, cEnv] {
                var p = list
                while let string = p.pointee {
                    free(string)
                    p += 1
                }
                list.deallocate()
            }
            free(cExecutable)
            free(cCwd)
            free(cHome)
        }
        var size = winsize(TerminalSize(cols: request.cols, rows: request.rows,
                                        pixelWidth: request.pixelWidth, pixelHeight: request.pixelHeight))
        var master: Int32 = -1
        // Not posix_spawn: on macOS its file actions can open the slave but not
        // make it the controlling terminal, without which there is no job control
        // or Ctrl-C. Forking is safe here because the child makes only
        // async-signal-safe calls: background work has threads of its own.
        let descriptors = getdtablesize()
        let pid = forkpty(&master, nil, nil, &size)
        if pid == 0 {
            // A pipe another thread is making may not be close-on-exec yet. Held
            // here, it would never end for whoever reads it.
            var fd: Int32 = 3
            while fd < descriptors {
                close(fd)
                fd += 1
            }
            // A directory that is gone falls back to home.
            if cCwd.pointee != 0, chdir(cCwd) != 0 { chdir(cHome) }
            // The signals the daemon ignores, which would otherwise be inherited.
            signal(SIGPIPE, SIG_DFL)
            signal(SIGHUP, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
            signal(SIGINT, SIG_DFL)
            execve(cExecutable, cArgv, cEnv)
            _exit(127)
        }
        guard pid > 0 else { throw Failure(code: errno) }
        // Every descriptor the daemon opens is close-on-exec, so no session's
        // child inherits another's terminal.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        return Child(pid: pid, master: master)
    }

    /// A NULL-terminated array of C strings.
    private static func cStrings(_ strings: [String]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        let list = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: strings.count + 1)
        for (index, string) in strings.enumerated() { (list + index).initialize(to: strdup(string)) }
        (list + strings.count).initialize(to: nil)
        return list
    }

    static func winsize(_ size: TerminalSize) -> Darwin.winsize {
        func clamp(_ v: Int) -> UInt16 { UInt16(min(max(v, 0), 65535)) }
        return Darwin.winsize(ws_row: clamp(size.rows), ws_col: clamp(size.cols),
                              ws_xpixel: clamp(size.pixelWidth), ws_ypixel: clamp(size.pixelHeight))
    }

    /// With `replaceEnv`, exactly the request's `NAME=value` entries. Otherwise the
    /// daemon's environment, TERM and COLORTERM, then the request's entries (a bare
    /// `NAME` unsets); a later entry wins.
    private static func environment(_ request: SpawnRequest) -> [String] {
        if request.replaceEnv == true { return request.env.filter { $0.contains("=") } }
        var env: [String] = []
        var p = environ
        while let entry = p.pointee {
            env.append(String(cString: entry))
            p += 1
        }
        for entry in ["TERM=xterm-256color", "COLORTERM=truecolor"] + request.env {
            let name = entry.prefix(while: { $0 != "=" })
            if name.isEmpty { continue }
            env.removeAll { $0.hasPrefix(name + "=") }
            if entry.contains("=") { env.append(entry) }
        }
        return env
    }

    private static func value(_ name: String, in env: [String]) -> String? {
        env.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
    }

    /// `program` as the child's PATH finds it; unchanged when it has a slash or isn't found.
    private static func resolve(_ program: String, path: String?) -> String {
        if program.contains("/") { return program }
        for dir in (path ?? "/usr/local/bin:/usr/bin:/bin").split(separator: ":", omittingEmptySubsequences: false) {
            let candidate = (dir.isEmpty ? "." : dir) + "/" + program
            var st = stat()
            if access(candidate, X_OK) == 0, stat(candidate, &st) == 0, st.st_mode & S_IFMT == S_IFREG { return candidate }
        }
        return program
    }
}
