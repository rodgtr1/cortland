import Foundation
import Darwin

/// One check command: `/bin/sh -c command` in its own process group, stdin
/// from /dev/null, stdout and stderr together into one pipe. Killing it kills
/// the group, so a timeout or a restart also stops whatever the command
/// started (a test runner's workers, a dev server).
nonisolated final class VerifyProcess: @unchecked Sendable {
    let pid: pid_t
    private let outputFD: Int32
    private let lock = NSLock()
    private var output = Data()

    struct SpawnError: Error, CustomStringConvertible { let description: String }

    /// Starts the command; throws when it can't be spawned.
    init(command: String, directory: String, environment: [String: String]) throws {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw SpawnError(description: String(cString: strerror(errno))) }
        // Close-on-exec on both ends until the child's dup2, so no other
        // process the app starts meanwhile holds the pipe open.
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
        posix_spawn_file_actions_adddup2(&actions, fds[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Its own process group; no descriptor of the app's but 0-2; default
        // signal handling and an empty mask (the app ignores SIGPIPE).
        posix_spawnattr_setpgroup(&attributes, 0)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        )

        let argv = ["/bin/sh", "-c", command]
        let envp = environment.map { "\($0.key)=\($0.value)" }
        var child: pid_t = 0
        let status = Self.withCStrings(argv) { cArgv in
            Self.withCStrings(envp) { cEnvp in
                posix_spawn(&child, "/bin/sh", &actions, &attributes, cArgv, cEnvp)
            }
        }
        close(fds[1])
        guard status == 0 else {
            close(fds[0])
            throw SpawnError(description: String(cString: strerror(status)))
        }
        pid = child
        outputFD = fds[0]
    }

    /// Reads the output and waits for the command on background threads,
    /// then calls `onExit` (on a background thread) with its exit code (-1
    /// when a signal ended it) and the last `Verify.maxOutputBytes` of output.
    /// Whatever it left running in its group is killed first.
    func start(onExit: @escaping @Sendable (_ exitCode: Int, _ output: Data) -> Void) {
        let drained = DispatchSemaphore(value: 0)
        let fd = outputFD
        DispatchQueue.global(qos: .utility).async { [self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { break }
                lock.lock()
                output.append(contentsOf: buffer[0..<count])
                if output.count > Verify.maxOutputBytes {
                    output = output.suffix(Verify.maxOutputBytes)
                }
                lock.unlock()
            }
            close(fd)
            drained.signal()
        }
        let pid = self.pid
        DispatchQueue.global(qos: .utility).async { [self] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            // Kill what it left behind in its group, so the pipe closes.
            killpg(pid, SIGKILL)
            _ = drained.wait(timeout: .now() + 2)
            let exited = status & 0x7f == 0
            let code = exited ? Int((status >> 8) & 0xff) : -1
            lock.lock()
            let data = output
            lock.unlock()
            onExit(code, data)
        }
    }

    /// Kills the whole group.
    func kill() {
        killpg(pid, SIGKILL)
    }

    private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer { for p in pointers { free(p) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
