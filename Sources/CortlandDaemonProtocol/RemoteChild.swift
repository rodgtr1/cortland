import Darwin
import Dispatch
import Foundation

/// The transport's child process, and this end of its stdin, stdout and
/// stderr. All three are non-blocking.
struct RemoteChild {
    let pid: pid_t
    let stdin: Int32
    let stdout: Int32
    let stderr: Int32

    /// posix_spawn, as `DaemonLauncher.start`: the app is multithreaded. The
    /// child inherits its three pipes and nothing else.
    init(_ arguments: [String]) throws {
        var pipes: [Int32] = []
        var kept = false
        defer { if !kept { pipes.forEach { close($0) } } }
        for _ in 0..<3 {
            var ends: [Int32] = [-1, -1]
            guard pipe(&ends) == 0 else { throw RemoteTransportError("pipe: \(String(cString: strerror(errno)))") }
            pipes += ends
            ends.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        }
        let theirs = [pipes[0], pipes[3], pipes[5]], ours = [pipes[1], pipes[2], pipes[4]]

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for (target, fd) in theirs.enumerated() { posix_spawn_file_actions_adddup2(&actions, fd, Int32(target)) }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var signals = sigset_t()
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attr, &signals)
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attr, &signals)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                              | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawnp(&pid, arguments[0], &actions, &attr, &argv, &envp)
        guard rc == 0 else {
            throw RemoteTransportError("Couldn't start \(arguments[0]): \(String(cString: strerror(rc)))")
        }
        kept = true
        theirs.forEach { close($0) }
        for fd in ours { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        _ = fcntl(ours[0], F_SETNOSIGPIPE, 1)
        self.pid = pid
        (stdin, stdout, stderr) = (ours[0], ours[1], ours[2])
    }

    /// Closes the pipes, then ends the child (SIGKILL half a second after
    /// SIGTERM) and reaps it. Only this waits for `pid`, so until then the
    /// number can't be another process's.
    func end() {
        [stdin, stdout, stderr].forEach { close($0) }
        var status: Int32 = 0
        func isGone() -> Bool {
            let rc = waitpid(pid, &status, WNOHANG)
            return rc == pid || (rc < 0 && errno == ECHILD)
        }
        if isGone() { return }
        kill(pid, SIGTERM)
        let deadline = DispatchTime.now() + 0.5
        while DispatchTime.now() < deadline {
            usleep(10_000)
            if isGone() { return }
        }
        kill(pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
    }
}
