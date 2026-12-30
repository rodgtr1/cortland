import CortlandCore
import Darwin
import Foundation

/// A single in-flight subprocess (`/usr/bin/git` or `.worktreeinclude` copy)
/// driven entirely by `cortlandd`'s single-threaded kqueue loop via `posix_spawn`
/// and non-blocking pipes. Keeping `cortlandd` single-threaded preserves
/// `PtySpawn`'s `forkpty` safety.
final class AsyncGitJob {
    let id: Int
    let pid: pid_t
    let isMutatingWorktree: Bool
    var stdoutFd: Int32
    var stderrFd: Int32
    var stdout = Data()
    var stderr = Data()
    var exited = false
    /// Said to have exited, but not reaped yet: tried again shortly.
    var exitSeen = false
    var exitedAt: Int? = nil
    var exitCode: Int32 = -1
    var deadlineAt: Int
    var sigtermSentAt: Int? = nil
    var timedOut = false
    /// A check command's lock pipe (CORTLAND_LOCK_FD), its read end; -1 for none.
    var lockFd: Int32 = -1
    var lockBuffer = Data()
    /// Its run and wait budgets, while it says it waits (`Verify.LockClock`).
    var lockClock: Verify.LockClock?
    /// The deadline is the waits' budget, not the run's.
    var deadlineIsWait = false
    /// It waited for a lock past its budget and was stopped.
    var waitExpired = false
    /// It started or stopped waiting for a lock.
    var onLock: ((Verify.LockStatus) -> Void)?
    /// In a process group of its own, signalled as a whole (a check command
    /// and whatever it started).
    var ownGroup = false
    /// Output past the limit drops its oldest bytes rather than the newest.
    var keepTail = false
    var maxOutputBytes = 0
    /// Of all the output, with `keepTail`.
    var nestedSandbox = Queue.NestedSandboxScan()
    /// Cancelled: killed, and its completion never called.
    var cancelled = false
    let completion: (ProcessResult) -> Void

    init(
        id: Int,
        pid: pid_t,
        isMutatingWorktree: Bool,
        stdoutFd: Int32,
        stderrFd: Int32,
        deadlineAt: Int,
        completion: @escaping (ProcessResult) -> Void
    ) {
        self.id = id
        self.pid = pid
        self.isMutatingWorktree = isMutatingWorktree
        self.stdoutFd = stdoutFd
        self.stderrFd = stderrFd
        self.deadlineAt = deadlineAt
        self.completion = completion
    }
}

extension DaemonServer {
    private static let maxGitOutputBytes = 8 * 1024 * 1024
    private static let defaultGitTimeoutMs = 120_000
    private static let postExitDrainGraceMs = 50
    private static let sigtermGraceMs = 2_000

    /// Spawns `executable` asynchronously on the kqueue loop without creating
    /// any threads. `completion` is always invoked on the kqueue loop.
    /// `directory`: where it runs (cortlandd's own by default). `environment`:
    /// "KEY=VALUE" entries, cortlandd's own when nil. `ownGroup`: a process
    /// group of its own, killed as a whole on timeout or cancel, and anything
    /// left in it once it exits. `mergeOutput`: stderr into stdout, in order.
    /// `keepTail`: the last `maxOutputBytes` of output rather than the first.
    /// Returns the job's id, for `cancelProcessAsync`; 0 when it never started.
    @discardableResult
    func runProcessAsync(
        executable: String,
        arguments: [String],
        isMutatingWorktree: Bool = false,
        timeoutMs: Int = defaultGitTimeoutMs,
        directory: String? = nil,
        environment: [String]? = nil,
        ownGroup: Bool = false,
        mergeOutput: Bool = false,
        keepTail: Bool = false,
        maxOutputBytes: Int = maxGitOutputBytes,
        inheritFd: Int32 = -1,
        completion: @escaping (ProcessResult) -> Void
    ) -> Int {
        var executable = executable, arguments = arguments, environment = environment
        if executable == SandboxedGit.executable {
            (executable, arguments) = SandboxedGit.command(arguments, directory: directory)
            var env = ProcessInfo.processInfo.environment
            if let environment {
                // Of a name that's there twice, the first counts, as for git.
                env = Dictionary(environment.compactMap { entry in
                    entry.firstIndex(of: "=").map { (String(entry[..<$0]), String(entry[entry.index(after: $0)...])) }
                }, uniquingKeysWith: { first, _ in first })
            }
            SandboxedGit.readRealCommits(&env)
            environment = env.map { "\($0.key)=\($0.value)" }
        }
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else {
            completion(ProcessResult(terminationStatus: -1, stdout: "", stderr: "pipe() failed: \(describe(errno))"))
            return 0
        }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0]); close(outPipe[1])
            completion(ProcessResult(terminationStatus: -1, stdout: "", stderr: "pipe() failed: \(describe(errno))"))
            return 0
        }

        setNonBlockingCloseOnExec(outPipe[0])
        setNonBlockingCloseOnExec(errPipe[0])

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, mergeOutput ? outPipe[1] : errPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, outPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[1])
        if let directory, !directory.isEmpty { posix_spawn_file_actions_addchdir_np(&fileActions, directory) }
        // A descriptor the child keeps across exec (a check's lock pipe).
        if inheritFd >= 0 { posix_spawn_file_actions_addinherit_np(&fileActions, inheritFd) }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var sigDefault = sigset_t()
        sigemptyset(&sigDefault)
        sigaddset(&sigDefault, SIGPIPE)
        sigaddset(&sigDefault, SIGHUP)
        sigaddset(&sigDefault, SIGTERM)
        sigaddset(&sigDefault, SIGINT)
        posix_spawnattr_setsigdefault(&attr, &sigDefault)
        var spawnFlags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
        if isMutatingWorktree || ownGroup {
            posix_spawnattr_setpgroup(&attr, 0)
            spawnFlags |= Int16(POSIX_SPAWN_SETPGROUP)
        }
        posix_spawnattr_setflags(&attr, spawnFlags)

        let fullArgs = [executable] + arguments
        let cArgv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: fullArgs.count + 1)
        for (idx, arg) in fullArgs.enumerated() {
            (cArgv + idx).initialize(to: strdup(arg))
        }
        (cArgv + fullArgs.count).initialize(to: nil)
        defer {
            for idx in 0..<fullArgs.count {
                if let ptr = (cArgv + idx).pointee { free(ptr) }
            }
            cArgv.deallocate()
        }

        var pid: pid_t = 0
        var rc: Int32
        if let environment {
            let cEnv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: environment.count + 1)
            for (idx, entry) in environment.enumerated() { (cEnv + idx).initialize(to: strdup(entry)) }
            (cEnv + environment.count).initialize(to: nil)
            rc = posix_spawn(&pid, executable, &fileActions, &attr, cArgv, cEnv)
            for idx in 0..<environment.count { if let ptr = (cEnv + idx).pointee { free(ptr) } }
            cEnv.deallocate()
        } else {
            rc = posix_spawn(&pid, executable, &fileActions, &attr, cArgv, environ)
        }
        close(outPipe[1])
        close(errPipe[1])

        guard rc == 0, pid > 0 else {
            close(outPipe[0])
            close(errPipe[0])
            completion(ProcessResult(terminationStatus: -1, stdout: "", stderr: "posix_spawn failed: \(describe(rc))"))
            return 0
        }

        let jobId = nextAsyncGitJobId
        nextAsyncGitJobId += 1
        let job = AsyncGitJob(
            id: jobId,
            pid: pid,
            isMutatingWorktree: isMutatingWorktree,
            stdoutFd: outPipe[0],
            stderrFd: errPipe[0],
            deadlineAt: now() + max(timeoutMs, 100),
            completion: completion
        )
        job.ownGroup = ownGroup
        job.keepTail = keepTail
        job.maxOutputBytes = maxOutputBytes
        asyncGitJobs[jobId] = job
        watch(outPipe[0], EVFILT_READ)
        watch(errPipe[0], EVFILT_READ)
        if !watchProcessExit(pid) {
            job.exitSeen = true
            reapGitJob(job)
            finishGitJobIfReady(job)
        }
        return jobId
    }

    /// Kills a job started by `runProcessAsync` (its whole group, if it has
    /// one); its completion is never called.
    func cancelProcessAsync(_ id: Int) {
        guard let job = asyncGitJobs[id], !job.cancelled else { return }
        job.cancelled = true
        if !job.exited { kill(job.ownGroup ? -job.pid : job.pid, SIGKILL) }
        finishGitJobIfReady(job)
    }

    /// Jobs whose completion is still to come.
    var liveProcessJobs: Int { asyncGitJobs.values.filter { !$0.cancelled }.count }

    func runGitAsync(
        arguments: [String],
        currentDirectory: String? = nil,
        isMutatingWorktree: Bool = false,
        timeoutMs: Int = defaultGitTimeoutMs,
        completion: @escaping (ProcessResult) -> Void
    ) {
        // core.fsmonitor names a program git runs: never one a repository's
        // config chose.
        var gitArgs: [String] = ["-c", "core.fsmonitor=false"]
        if let dir = currentDirectory, !dir.isEmpty {
            gitArgs.append(contentsOf: ["-C", dir])
        }
        gitArgs.append(contentsOf: arguments)
        runProcessAsync(
            executable: SandboxedGit.executable,
            arguments: gitArgs,
            isMutatingWorktree: isMutatingWorktree,
            timeoutMs: timeoutMs,
            completion: completion
        )
    }

    func handleGitPipeReadable(_ fd: Int32) -> Bool {
        if let job = asyncGitJobs.values.first(where: { $0.lockFd == fd }) {
            drainLock(job)
            return true
        }
        guard let job = asyncGitJobs.values.first(where: { $0.stdoutFd == fd || $0.stderrFd == fd }) else {
            return false
        }
        drainGitPipe(job, isStdout: job.stdoutFd == fd)
        finishGitJobIfReady(job)
        return true
    }

    private func drainGitPipe(_ job: AsyncGitJob, isStdout: Bool) {
        let fd = isStdout ? job.stdoutFd : job.stderrFd
        guard fd >= 0 else { return }
        while true {
            let n = Darwin.read(fd, &readBuffer, readBuffer.count)
            if n > 0 {
                if job.keepTail {
                    // The newest output counts: a failing test prints its error last.
                    job.stdout.append(contentsOf: readBuffer[..<n])
                    job.nestedSandbox.read(readBuffer[..<n])
                    if job.stdout.count > job.maxOutputBytes { job.stdout = Data(job.stdout.suffix(job.maxOutputBytes)) }
                } else if isStdout {
                    if job.stdout.count < Self.maxGitOutputBytes {
                        let take = min(n, Self.maxGitOutputBytes - job.stdout.count)
                        job.stdout.append(contentsOf: readBuffer[..<take])
                    }
                } else {
                    if job.stderr.count < Self.maxGitOutputBytes {
                        let take = min(n, Self.maxGitOutputBytes - job.stderr.count)
                        job.stderr.append(contentsOf: readBuffer[..<take])
                    }
                }
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { break }
            // EOF or error: close this pipe end.
            closeGitPipe(job, isStdout: isStdout)
            break
        }
    }

    /// A check command, as `Verify.Spawner` starts it: `sh -c` in its own
    /// process group, stdout and stderr together, its last
    /// `Verify.maxOutputBytes`, with CORTLAND_LOCK_FD naming a pipe whose
    /// "waiting"/"acquired" lines stop and restart its timeout. Returns the
    /// job's id, for `cancelProcessAsync`.
    @discardableResult
    func runCheckAsync(_ request: Verify.SpawnRequest, lock: @escaping (Verify.LockStatus) -> Void,
                       done: @escaping (Verify.Ended) -> Void) -> Int {
        var env = request.environment
        var fds: [Int32] = [-1, -1]
        var writeEnd: Int32 = -1
        var readEnd: Int32 = -1
        if pipe(&fds) == 0 {
            readEnd = fds[0]
            setNonBlockingCloseOnExec(readEnd)
            // Never below 10: a lock helper may take fd 9 (exec 9>).
            writeEnd = fcntl(fds[1], F_DUPFD_CLOEXEC, 10)
            close(fds[1])
        }
        if writeEnd >= 0 {
            env[Verify.lockFdVariable] = String(writeEnd)
        } else {
            env[Verify.lockFdVariable] = nil
            if readEnd >= 0 { close(readEnd) }
            readEnd = -1
        }
        let started = now()
        final class Box { var job: AsyncGitJob? }
        let box = Box()
        let id = runProcessAsync(
            executable: request.argv[0], arguments: Array(request.argv.dropFirst()), timeoutMs: request.timeoutSeconds * 1000,
            directory: request.directory, environment: env.map { "\($0.key)=\($0.value)" }, ownGroup: true,
            mergeOutput: true, keepTail: true, maxOutputBytes: Verify.maxOutputBytes, inheritFd: writeEnd
        ) { [weak self] result in
            let job = box.job
            box.job = nil
            let t = self?.now() ?? started
            job?.lockClock?.finish(now: t)
            // A command that couldn't start says why where its output goes.
            var output = result.stdout
            if result.terminationStatus == -1, !result.timedOut, output.isEmpty { output = result.stderr }
            let state: Verify.State = job?.waitExpired == true ? .waitTimedOut
                : result.timedOut ? .timedOut : result.terminationStatus == 0 ? .passed : .failed
            done(Verify.Ended(state: state, exitCode: Int(result.terminationStatus), output: Data(output.utf8),
                              durationMs: t - started, lockWaitMs: job?.lockClock?.waitedMs(now: t) ?? 0,
                              lockName: job?.lockClock?.lockName ?? "", nestedSandbox: job?.nestedSandbox.found ?? false))
        }
        // The command has its copy; with this one closed, the pipe ends when it does.
        if writeEnd >= 0 { close(writeEnd) }
        guard id != 0, let job = asyncGitJobs[id] else {
            if readEnd >= 0 { close(readEnd) }
            return id
        }
        box.job = job
        job.lockClock = Verify.LockClock(timeoutSeconds: request.timeoutSeconds, lockWaitSeconds: request.lockWaitSeconds,
                                         now: started)
        job.onLock = lock
        if readEnd >= 0 {
            job.lockFd = readEnd
            watch(readEnd, EVFILT_READ)
        }
        return id
    }

    /// Reads what a check wrote to its lock pipe and moves its deadline.
    private func drainLock(_ job: AsyncGitJob) {
        guard job.lockFd >= 0 else { return }
        var eof = false
        while true {
            let n = Darwin.read(job.lockFd, &readBuffer, readBuffer.count)
            if n > 0 {
                job.lockBuffer.append(contentsOf: readBuffer[..<n])
                continue
            }
            if n < 0, errno == EINTR { continue }
            eof = n == 0
            break
        }
        for event in Verify.takeLockLines(&job.lockBuffer) where !job.cancelled {
            let t = now()
            guard job.lockClock?.apply(event, now: t) == true, let clock = job.lockClock else { continue }
            let deadline = clock.deadline
            job.deadlineAt = deadline.at
            job.deadlineIsWait = deadline.expiry == .wait
            job.onLock?(Verify.LockStatus(waiting: clock.waiting, lockName: clock.lockName, waitedMs: clock.waitedMs(now: t)))
        }
        if eof { closeLock(job) }
    }

    private func closeLock(_ job: AsyncGitJob) {
        guard job.lockFd >= 0 else { return }
        unwatch(job.lockFd, EVFILT_READ)
        close(job.lockFd)
        job.lockFd = -1
    }

    private func closeGitPipe(_ job: AsyncGitJob, isStdout: Bool) {
        let fd = isStdout ? job.stdoutFd : job.stderrFd
        guard fd >= 0 else { return }
        unwatch(fd, EVFILT_READ)
        close(fd)
        if isStdout { job.stdoutFd = -1 } else { job.stderrFd = -1 }
    }

    func handleGitChildExited(_ pid: pid_t) -> Bool {
        guard let job = asyncGitJobs.values.first(where: { $0.pid == pid }) else {
            return false
        }
        // NOTE_EXIT can arrive just before the child can be waited for, and
        // only once: handleGitTimers tries again.
        job.exitSeen = true
        reapGitJob(job)
        finishGitJobIfReady(job)
        return true
    }

    func handleGitTimers() {
        guard !asyncGitJobs.isEmpty else { return }
        let t = now()
        for job in Array(asyncGitJobs.values) {
            if !job.exited {
                reapGitJob(job)
            }
            if !job.exited {
                if let termAt = job.sigtermSentAt {
                    if t >= termAt + Self.sigtermGraceMs {
                        kill(job.ownGroup ? -job.pid : job.pid, SIGKILL)
                        reapGitJob(job)
                    }
                } else if t >= job.deadlineAt {
                    if job.deadlineIsWait { job.waitExpired = true }
                    job.timedOut = true
                    job.sigtermSentAt = t
                    kill(job.ownGroup ? -job.pid : job.pid, SIGTERM)
                }
            }
            // Once the child has exited, drain after a short grace so a hook
            // that backgrounded a process holding stdout/stderr open cannot stall us.
            if job.exited, let exitedAt = job.exitedAt, t >= exitedAt + Self.postExitDrainGraceMs {
                drainGitPipe(job, isStdout: true)
                drainGitPipe(job, isStdout: false)
                closeGitPipe(job, isStdout: true)
                closeGitPipe(job, isStdout: false)
            }
            finishGitJobIfReady(job)
        }
    }

    func nextGitTimeout() -> Int? {
        guard !asyncGitJobs.isEmpty else { return nil }
        let t = now()
        var waits: [Int] = []
        for job in asyncGitJobs.values {
            if job.exited {
                if let exitedAt = job.exitedAt {
                    waits.append(exitedAt + Self.postExitDrainGraceMs - t)
                }
            } else if job.exitSeen {
                waits.append(10)
            } else if let termAt = job.sigtermSentAt {
                waits.append(termAt + Self.sigtermGraceMs - t)
            } else {
                waits.append(job.deadlineAt - t)
            }
        }
        return waits.min().map { max($0, 0) }
    }

    func cancelAllGitJobs() {
        let jobs = Array(asyncGitJobs.values)
        asyncGitJobs.removeAll()
        var mutating: [AsyncGitJob] = []
        for job in jobs {
            closeLock(job)
            if job.isMutatingWorktree && !job.exited {
                mutating.append(job)
                continue
            }
            closeGitPipe(job, isStdout: true)
            closeGitPipe(job, isStdout: false)
            if !job.exited {
                kill(job.pid, SIGTERM)
                var status: Int32 = 0
                _ = waitpid(job.pid, &status, WNOHANG)
            }
        }
        // Never SIGKILL a running worktree add or remove on shutdown: drain its
        // pipes and give it a grace window to finish cleanly.
        let deadline = now() + Self.sigtermGraceMs
        while !mutating.isEmpty && now() < deadline {
            for idx in mutating.indices.reversed() {
                let job = mutating[idx]
                drainGitPipe(job, isStdout: true)
                drainGitPipe(job, isStdout: false)
                reapGitJob(job)
                if job.exited {
                    closeGitPipe(job, isStdout: true)
                    closeGitPipe(job, isStdout: false)
                    mutating.remove(at: idx)
                }
            }
            if !mutating.isEmpty { usleep(10_000) }
        }
        for job in mutating {
            closeGitPipe(job, isStdout: true)
            closeGitPipe(job, isStdout: false)
        }
    }

    private func reapGitJob(_ job: AsyncGitJob) {
        guard !job.exited else { return }
        var status: Int32 = 0
        let reaped = waitpid(job.pid, &status, WNOHANG)
        guard reaped == job.pid || (reaped < 0 && errno == ECHILD) else { return }
        job.exited = true
        job.exitedAt = now()
        // What it left running in its group would hold the pipe open.
        if job.ownGroup { killpg(job.pid, SIGKILL) }
        if reaped == job.pid && (status & 0x7F) == 0 {
            job.exitCode = (status >> 8) & 0xFF
        } else {
            job.exitCode = -1
        }
        drainGitPipe(job, isStdout: true)
        drainGitPipe(job, isStdout: false)
    }

    private func finishGitJobIfReady(_ job: AsyncGitJob) {
        guard job.exited, job.stdoutFd < 0, job.stderrFd < 0 else { return }
        // The last lines it wrote, then the pipe goes with it.
        drainLock(job)
        closeLock(job)
        guard asyncGitJobs.removeValue(forKey: job.id) != nil, !job.cancelled else { return }
        let stdout = String(decoding: job.stdout, as: UTF8.self)
        let stderr = job.timedOut
            ? "git timed out"
            : String(decoding: job.stderr, as: UTF8.self)
        let code = job.timedOut ? -1 : job.exitCode
        var result = ProcessResult(terminationStatus: code, stdout: stdout, stderr: stderr)
        result.timedOut = job.timedOut
        job.completion(result)
    }

    // MARK: - Async worktree workflows (single-threaded, non-blocking)

    func findRepositoryRootAsync(from path: String, then completion: @escaping (String?) -> Void) {
        guard !path.isEmpty else { return completion(nil) }  // git -C "" is cortlandd's own folder
        runGitAsync(arguments: ["-C", path, "rev-parse", "--show-toplevel"]) { result in
            guard result.succeeded else { completion(nil); return }
            let root = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            completion(root.isEmpty ? nil : URL(fileURLWithPath: root).standardizedFileURL.path)
        }
    }

    func listWorktreesAsync(
        directory: String,
        then completion: @escaping (Result<[GitWorktree], WorktreeError>) -> Void
    ) {
        findRepositoryRootAsync(from: directory) { [weak self] repoRoot in
            guard let self else { return }
            guard let repoRoot else {
                completion(.failure(.notAGitRepository))
                return
            }
            self.runGitAsync(arguments: ["worktree", "list", "--porcelain"], currentDirectory: repoRoot) { res in
                guard res.succeeded else {
                    completion(.success([]))
                    return
                }
                completion(.success(WorktreeCore.parseWorktrees(porcelain: res.stdout)))
            }
        }
    }

    /// - Parameter sandboxWritable: a sandboxed agent can write the files at
    ///   `directory`. No hook runs, and nothing `.worktreeinclude` names is
    ///   copied, since a link there could lead out of the sandbox.
    /// - Parameter agentBranch: an agent may have written the branch. Nothing
    ///   it supplies runs (`AgentWorktree`), nor is written through a link it has.
    func ensureWorktreeAsync(
        forBranch branch: String,
        directory: String,
        sandboxWritable: Bool = false,
        agentBranch: Bool = false,
        then completion: @escaping (Result<String, WorktreeError>) -> Void
    ) {
        guard WorktreeCore.isValidBranchName(branch) else {
            completion(.failure(.gitFailed("invalid branch name: \(branch)")))
            return
        }
        findRepositoryRootAsync(from: directory) { [weak self] repoRoot in
            guard let self else { return }
            guard let repoRoot else {
                completion(.failure(.notAGitRepository))
                return
            }
            self.runGitAsync(arguments: ["worktree", "list", "--porcelain"], currentDirectory: repoRoot) { [weak self] listing in
                guard let self else { return }
                if listing.succeeded,
                   let existing = WorktreeCore.worktreePath(forBranch: branch, inPorcelain: listing.stdout) {
                    completion(.success(existing))
                    return
                }
                let path = WorktreeCore.worktreePath(forBranch: branch, repoRoot: repoRoot)
                self.runGitAsync(
                    arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"],
                    currentDirectory: repoRoot
                ) { [weak self] verify in
                    guard let self else { return }
                    let add: ([String]) -> Void = { [weak self] options in
                        guard let self else { return }
                        try? FileManager.default.createDirectory(
                            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        self.runGitAsync(
                            arguments: options + (verify.succeeded
                                ? ["worktree", "add", path, branch]
                                : ["worktree", "add", "-b", branch, path]),
                            currentDirectory: repoRoot,
                            isMutatingWorktree: true
                        ) { [weak self] addRes in
                            guard let self else { return }
                            guard addRes.succeeded else {
                                let msg = addRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                                completion(.failure(.gitFailed(msg.isEmpty ? "git worktree add failed" : msg)))
                                return
                            }
                            if sandboxWritable { return completion(.success(path)) }
                            self.copyWorktreeIncludedFilesAsync(repoRoot: repoRoot, into: path, skipLinks: agentBranch) {
                                completion(.success(path))
                            }
                        }
                    }
                    guard agentBranch else { return add(sandboxWritable ? ["-c", "core.hooksPath=/dev/null"] : []) }
                    self.inBackground({
                        AgentWorktree.addOptions(root: repoRoot, path: path, branch: branch,
                                                 commit: verify.succeeded ? "refs/heads/\(branch)" : "HEAD")
                    }) { options in
                        switch options {
                        case .success(let options): add(options)
                        case .failure(let refusal): completion(.failure(.gitFailed(refusal.why)))
                        }
                    }
                }
            }
        }
    }

    /// `skipLinks`: a file whose place in the worktree is a link, or is through one, isn't copied.
    private func copyWorktreeIncludedFilesAsync(repoRoot: String, into worktreePath: String, skipLinks: Bool, then completion: @escaping () -> Void) {
        let includeFile = URL(fileURLWithPath: repoRoot).appendingPathComponent(".worktreeinclude").path
        guard FileManager.default.fileExists(atPath: includeFile) else {
            completion()
            return
        }
        runGitAsync(
            arguments: ["ls-files", "-z", "--others", "--ignored", "--exclude-from=\(includeFile)"],
            currentDirectory: repoRoot
        ) { [weak self] matchedRes in
            guard let self else { return }
            let matched = matchedRes.succeeded
                ? matchedRes.stdout.components(separatedBy: "\0").filter { !$0.isEmpty }
                : []
            guard !matched.isEmpty else {
                completion()
                return
            }
            self.runGitAsync(
                arguments: ["ls-files", "-z", "--others", "--ignored", "--exclude-standard"],
                currentDirectory: repoRoot
            ) { [weak self] ignoredRes in
                guard let self else { return }
                let gitignored = Set(
                    ignoredRes.succeeded
                        ? ignoredRes.stdout.components(separatedBy: "\0").filter { !$0.isEmpty }
                        : []
                )
                let toCopy = matched.filter { gitignored.contains($0) }
                guard !toCopy.isEmpty else {
                    completion()
                    return
                }
                self.copyRelativePathsOffLoop(
                    paths: toCopy,
                    offset: 0,
                    repoRoot: repoRoot,
                    worktreePath: worktreePath,
                    skipLinks: skipLinks,
                    then: completion
                )
            }
        }
    }

    /// Copies `.worktreeinclude` entries in a child `/bin/sh` process off the
    /// kqueue loop so large directories like `node_modules` never stall terminals.
    private func copyRelativePathsOffLoop(
        paths: [String],
        offset: Int,
        repoRoot: String,
        worktreePath: String,
        skipLinks: Bool,
        then completion: @escaping () -> Void
    ) {
        guard offset < paths.count else {
            completion()
            return
        }
        let batchSize = 100
        let end = min(offset + batchSize, paths.count)
        let batch = Array(paths[offset..<end])
        let script = #"""
src="$1"; dst="$2"; skip="$3"; shift 3
through_link() {
  left="${1%/}" at="$dst"
  while :; do
    at="$at/${left%%/*}"
    [ -L "$at" ] && return 0
    case "$left" in */*) left="${left#*/}" ;; *) return 1 ;; esac
  done
}
for rel in "$@"; do
  [ -n "$skip" ] && through_link "$rel" && continue
  [ -e "$dst/$rel" ] && continue
  mkdir -p "$(dirname "$dst/$rel")" 2>/dev/null || true
  cp -pR "$src/$rel" "$dst/$rel" 2>/dev/null || true
done
"""#
        runProcessAsync(
            executable: "/bin/sh",
            arguments: ["-c", script, "cortland-copy", repoRoot, worktreePath, skipLinks ? "1" : ""] + batch
        ) { [weak self] _ in
            guard let self else { return }
            self.copyRelativePathsOffLoop(
                paths: paths,
                offset: end,
                repoRoot: repoRoot,
                worktreePath: worktreePath,
                skipLinks: skipLinks,
                then: completion
            )
        }
    }

    func removeWorktreeAsync(
        forBranch branch: String,
        directory: String,
        force: Bool,
        then completion: @escaping (Result<String, WorktreeError>) -> Void
    ) {
        guard WorktreeCore.isValidBranchName(branch) else {
            completion(.failure(.gitFailed("invalid branch name: \(branch)")))
            return
        }
        findRepositoryRootAsync(from: directory) { [weak self] repoRoot in
            guard let self else { return }
            guard let repoRoot else {
                completion(.failure(.notAGitRepository))
                return
            }
            self.runGitAsync(arguments: ["worktree", "list", "--porcelain"], currentDirectory: repoRoot) { [weak self] listing in
                guard let self else { return }
                guard listing.succeeded else {
                    completion(.failure(.noWorktreeForBranch(branch)))
                    return
                }
                let parsed = WorktreeCore.parseWorktrees(porcelain: listing.stdout)
                guard let target = parsed.first(where: { $0.branch == branch }) else {
                    completion(.failure(.noWorktreeForBranch(branch)))
                    return
                }
                let primaryRoot = parsed.first?.path ?? repoRoot
                let cleanTarget = WorktreeCore.cleanPath(target.path)
                if let primary = parsed.first, WorktreeCore.cleanPath(primary.path) == cleanTarget || target.isBare {
                    completion(.failure(.gitFailed("'\(target.path)' is a main working tree")))
                    return
                }
                // Recheck right before removing with a fresh listing from the primary root.
                self.runGitAsync(arguments: ["worktree", "list", "--porcelain"], currentDirectory: primaryRoot) { [weak self] recheck in
                    guard let self else { return }
                    guard recheck.succeeded else {
                        completion(.failure(.gitFailed("'\(branch)' is no longer checked out in \(target.path).")))
                        return
                    }
                    let latest = WorktreeCore.parseWorktrees(porcelain: recheck.stdout)
                    guard let confirmed = latest.first(where: {
                        WorktreeCore.cleanPath($0.path) == cleanTarget && $0.branch == branch
                    }) else {
                        completion(.failure(.gitFailed("'\(branch)' is no longer checked out in \(target.path).")))
                        return
                    }
                    if let primary = latest.first, WorktreeCore.cleanPath(primary.path) == cleanTarget || confirmed.isBare {
                        completion(.failure(.gitFailed("'\(target.path)' is a main working tree")))
                        return
                    }
                    var args = ["worktree", "remove"]
                    if force { args.append("--force") }
                    args.append(target.path)
                    self.runGitAsync(
                        arguments: args,
                        currentDirectory: primaryRoot,
                        isMutatingWorktree: true
                    ) { rmRes in
                        guard rmRes.succeeded else {
                            let msg = rmRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                            completion(.failure(.gitFailed(msg.isEmpty ? "git worktree remove failed" : msg)))
                            return
                        }
                        completion(.success(target.path))
                    }
                }
            }
        }
    }

    func pruneWorktreesAsync(
        directory: String,
        then completion: @escaping (Result<String, WorktreeError>) -> Void
    ) {
        findRepositoryRootAsync(from: directory) { [weak self] repoRoot in
            guard let self else { return }
            guard let repoRoot else {
                completion(.failure(.notAGitRepository))
                return
            }
            self.runGitAsync(arguments: ["worktree", "prune", "-v"], currentDirectory: repoRoot) { res in
                guard res.succeeded else {
                    let msg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    completion(.failure(.gitFailed(msg.isEmpty ? "git worktree prune failed" : msg)))
                    return
                }
                completion(.success(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
    }
}
