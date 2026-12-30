import Darwin
import Foundation

// Running a checkout's commands: one after another through `sh -c`, each in
// its own process group with CORTLAND_LOCK_FD (`Verify.LockClock`), a failing
// test replayed alone when its entry says how, output tidied and redacted.
// The window's VerifyModel and cortlandd's HeadlessChecks both run their
// checks through `CheckRunner`; what starts a process is theirs (`Spawner`):
// threads in the window (`CheckProcess`), cortlandd's kqueue loop there.

extension Verify {
    /// One command to start.
    public struct SpawnRequest: Sendable {
        public var command: String
        public var directory: String
        /// Everything it runs with; CORTLAND_LOCK_FD is the spawner's to add.
        public var environment: [String: String]
        public var timeoutSeconds: Int
        public var lockWaitSeconds: Int
        /// The Seatbelt profile it runs under (`Confinement`); nil: unsandboxed.
        public var profile: String?

        /// What to start: `sh -c`, in its sandbox.
        public var argv: [String] {
            (profile.map { [PaneLaunch.sandboxExec, "-p", $0] } ?? []) + ["/bin/sh", "-c", command]
        }

        public init(command: String, directory: String, environment: [String: String], timeoutSeconds: Int,
                    lockWaitSeconds: Int) {
            self.command = command
            self.directory = directory
            self.environment = environment
            self.timeoutSeconds = timeoutSeconds
            self.lockWaitSeconds = lockWaitSeconds
        }
    }

    /// A command waiting for a lock started or stopped.
    public struct LockStatus: Equatable, Sendable {
        public var waiting: Bool
        public var lockName: String
        public var waitedMs: Int

        public init(waiting: Bool, lockName: String, waitedMs: Int) {
            self.waiting = waiting
            self.lockName = lockName
            self.waitedMs = waitedMs
        }
    }

    /// How a command ended: passed, failed (exitCode -1 for a signal or a
    /// start that failed), timedOut or waitTimedOut.
    public struct Ended: Sendable {
        public var state: State
        public var exitCode: Int
        /// Its last `maxOutputBytes`, stdout and stderr together.
        public var output: Data
        public var durationMs: Int
        public var lockWaitMs: Int
        public var lockName: String
        /// All it printed, kept or not, had a tool's own sandbox refused.
        public var nestedSandbox: Bool

        public init(state: State, exitCode: Int, output: Data, durationMs: Int, lockWaitMs: Int = 0, lockName: String = "",
                    nestedSandbox: Bool = false) {
            self.state = state
            self.exitCode = exitCode
            self.output = output
            self.durationMs = durationMs
            self.lockWaitMs = lockWaitMs
            self.lockName = lockName
            self.nestedSandbox = nestedSandbox
        }
    }

    /// Starts a command; `lock` and `done` are called on the caller's loop,
    /// `done` once, unless the returned cancel is called first (which kills
    /// its process group).
    public typealias Spawner = (_ request: SpawnRequest, _ lock: @escaping (LockStatus) -> Void,
                                _ done: @escaping (Ended) -> Void) -> () -> Void

    /// Runs `work` on the caller's loop after what's running now.
    public typealias Later = (@escaping () -> Void) -> Void

    /// A checkout's commands, run once, in order, all of them whatever the
    /// earlier ones did. Single-threaded: everything, callbacks included,
    /// happens on the loop `spawn` and `later` call back on.
    public final class CheckRunner {
        public struct Options {
            public var commands: [Command]
            public var directory: String
            public var environment: [String: String]
            public var timeoutSeconds: Int
            public var lockWaitSeconds: Int
            /// A failure with one test named runs that test again alone
            /// (Command.replay). Off for a base's run, which only compares.
            public var replay: Bool

            public init(commands: [Command], directory: String, environment: [String: String], timeoutSeconds: Int,
                        lockWaitSeconds: Int, replay: Bool = true) {
                self.commands = commands
                self.directory = directory
                self.environment = environment
                self.timeoutSeconds = timeoutSeconds
                self.lockWaitSeconds = lockWaitSeconds
                self.replay = replay
            }
        }

        public let options: Options
        public private(set) var checks: [CheckResult]
        /// The command running now (or last); -1 before the first.
        public private(set) var index = -1
        public private(set) var finished = false
        public private(set) var cancelled = false
        /// Something in `checks` changed.
        public var onChange: (() -> Void)?
        /// Every command ran (not called after `cancel`).
        public var onFinish: (() -> Void)?

        private let spawn: Spawner
        private let later: Later
        private var stopJob: (() -> Void)?
        private var started = false

        public init(_ options: Options, spawn: @escaping Spawner, later: @escaping Later) {
            self.options = options
            self.spawn = spawn
            self.later = later
            checks = options.commands.map { CheckResult(name: $0.name, command: $0.command) }
        }

        /// A command is running (or its replay).
        public var running: Bool { stopJob != nil }

        public func start() {
            guard !started else { return }
            started = true
            startNext()
        }

        /// Stops it: what's running is killed, what hasn't ended is cancelled.
        public func cancel() {
            guard !cancelled, !finished else { return }
            cancelled = true
            stopJob?()
            stopJob = nil
            for i in checks.indices {
                if !checks[i].state.isSettled {
                    checks[i].state = .cancelled
                    checks[i].waiting = false
                }
                if checks[i].replayState == .running { checks[i].replayState = .cancelled }
            }
        }

        private func startNext() {
            guard !cancelled, !finished, stopJob == nil else { return }
            let i = index + 1
            if i >= options.commands.count {
                finished = true
                onFinish?()
                return
            }
            index = i
            checks[i].state = .running
            let request = SpawnRequest(command: options.commands[i].command, directory: options.directory,
                                       environment: options.environment, timeoutSeconds: options.timeoutSeconds,
                                       lockWaitSeconds: options.lockWaitSeconds)
            stopJob = spawn(request, { [weak self] status in
                guard let self, !self.cancelled, self.index == i, self.stopJob != nil else { return }
                self.checks[i].waiting = status.waiting
                self.checks[i].lockName = status.lockName
                self.checks[i].lockWaitMs = status.waitedMs
                self.onChange?()
            }, { [weak self] ended in
                guard let self, !self.cancelled, self.index == i else { return }
                self.stopJob = nil
                self.commandEnded(i, ended)
            })
            onChange?()
        }

        private func commandEnded(_ i: Int, _ ended: Ended) {
            let command = options.commands[i]
            var c = checks[i]
            c.state = ended.state
            c.exitCode = ended.exitCode
            c.waiting = false
            c.durationMs = ended.durationMs
            c.lockWaitMs = ended.lockWaitMs
            c.lockName = ended.lockName
            c.outputTail = redact(tidyOutput(ended.output), environment: options.environment)
            c.unchanged = ended.state == .passed && saysUnchanged(c.outputTail)
            // The failing tests, from all the output kept.
            if ended.state == .failed && !command.tests.isEmpty {
                c.tests = failingTests(stripAnsi(String(decoding: ended.output, as: UTF8.self)), format: command.tests)
            }
            c.nestedSandbox = ended.state != .passed && ended.nestedSandbox
            c.reason = endReason(c, timeoutSeconds: options.timeoutSeconds, lockWaitSeconds: options.lockWaitSeconds)
            checks[i] = c
            // A failure with one test named may be an intermittent one: that
            // test runs once more, alone, before the next command.
            if options.replay && ended.state != .passed {
                checks[i].replayNote = replayUnavailable(command, c)
                if checks[i].replayNote.isEmpty, let test = c.tests.first, startReplay(i, test: test) { return }
            }
            onChange?()
            later { [weak self] in self?.startNext() }
        }

        private func startReplay(_ i: Int, test: String) -> Bool {
            let command = options.commands[i]
            // Never a name from the output in a command line: only in the
            // variable, and only a plain identifier.
            guard safeTestId(test), !command.replay.isEmpty else { return false }
            checks[i].replayTest = test
            checks[i].replayState = .running
            var env = options.environment
            env[replayTestVariable] = test
            let request = SpawnRequest(command: command.replay, directory: options.directory, environment: env,
                                       timeoutSeconds: options.timeoutSeconds, lockWaitSeconds: options.lockWaitSeconds)
            stopJob = spawn(request, { _ in }, { [weak self] ended in
                guard let self, !self.cancelled, self.index == i else { return }
                self.stopJob = nil
                self.checks[i].replayState = ended.state
                self.checks[i].replayExitCode = ended.exitCode
                self.checks[i].replayDurationMs = ended.durationMs
                self.checks[i].replayTail = redact(tidyOutput(ended.output), environment: self.options.environment)
                self.onChange?()
                self.later { [weak self] in self?.startNext() }
            })
            onChange?()
            return true
        }
    }

    // MARK: - A run on a base commit

    public enum BaselineOutcome: Sendable {
        case ran(BaselineResult)
        /// It couldn't run, or was stopped: why.
        case failed(String)
    }

    /// A checkout's checks, run once more in `directory`, a disposable
    /// worktree of a queue item's pinned base commit, to tell a new failure
    /// from one the base has too. Its first `through` commands run, as the
    /// checkout's checks would (environment, timeout, lock budget); nothing
    /// is replayed. The evidence's `config` covers every command the checkout
    /// runs (`commands`), as its own run's evidence does: what the item's
    /// result is compared with. Its commit and cleanliness are read as it
    /// starts and again as it ends (`inputsChanged`).
    public final class BaselineRun {
        public let directory: String
        private let commands: [Command]
        private let through: Int
        private let timeoutSeconds: Int
        private let lockWaitSeconds: Int
        private let environment: [String: String]
        private let sandboxed: Bool
        private let spawn: Spawner
        private let git: GitEnvStep
        private let later: Later
        private var runner: CheckRunner?
        private var evidence = Evidence()
        private var clean = false
        private var done: ((BaselineOutcome) -> Void)?

        public init(directory: String, commands: [Command], through: Int, timeoutSeconds: Int, lockWaitSeconds: Int,
                    environment: [String: String], sandboxed: Bool = false, spawn: @escaping Spawner,
                    git: @escaping GitEnvStep, later: @escaping Later) {
            self.directory = directory
            self.commands = commands
            self.through = through
            self.timeoutSeconds = timeoutSeconds
            self.lockWaitSeconds = lockWaitSeconds
            self.environment = environment
            self.sandboxed = sandboxed
            self.spawn = spawn
            self.git = git
            self.later = later
        }

        public var running: Bool { done != nil }

        public func start(_ done: @escaping (BaselineOutcome) -> Void) {
            guard self.done == nil else { return }
            self.done = done
            guard !commands.isEmpty else { return end(.failed("there are no checks to run")) }
            evidence = Evidence.starting(commands, timeoutSeconds: timeoutSeconds, lockWaitSeconds: lockWaitSeconds,
                                         environment: environment)
            evidence.sandboxed = sandboxed
            identity { [weak self] revision, clean in
                guard let self, self.done != nil else { return }
                self.evidence.revision = revision
                self.clean = clean
                self.evidence.clean = clean
                let n = min(max(self.through, 1), self.commands.count)
                let runner = CheckRunner(
                    CheckRunner.Options(commands: Array(self.commands.prefix(n)), directory: self.directory,
                                        environment: self.environment, timeoutSeconds: self.timeoutSeconds,
                                        lockWaitSeconds: self.lockWaitSeconds, replay: false),
                    spawn: self.spawn, later: self.later)
                runner.onFinish = { [weak self] in self?.finished() }
                self.runner = runner
                runner.start()
            }
        }

        /// Stops it; `done` gets `why`.
        public func stop(_ why: String) {
            guard done != nil else { return }
            runner?.cancel()
            end(.failed(why))
        }

        private func identity(_ next: @escaping (String, Bool) -> Void) {
            headRevision(git: git) { [git] revision in
                cleanCheckout(git: git) { clean in next(revision, clean) }
            }
        }

        private func finished() {
            identity { [weak self] revision, clean in
                guard let self, self.done != nil, let runner = self.runner else { return }
                self.evidence.revisionAfter = revision
                self.evidence.inputsChanged = revision != self.evidence.revision || clean != self.clean
                self.evidence.cleanAfter = clean
                var result = BaselineResult()
                result.checks = runner.checks.map(CheckJSON.init)
                result.passed = runner.checks.filter { $0.state == .passed }.count
                result.failed = runner.checks.filter { $0.state.isFailure }.count
                result.evidence = self.evidence
                self.end(.ran(result))
            }
        }

        private func end(_ outcome: BaselineOutcome) {
            guard let done else { return }
            self.done = nil
            done(outcome)
        }
    }

    // MARK: - Processes on threads

    /// Milliseconds on a clock that keeps counting while the Mac sleeps.
    public static func monotonicMs() -> Int {
        Int(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
    }

    /// A `Spawner` for a process with threads (the window, tests): each
    /// command is `/bin/sh -c` in its own process group, stdin from
    /// /dev/null, stdout and stderr into one pipe, with CORTLAND_LOCK_FD.
    /// Callbacks come on `queue`, which is the caller's loop.
    public static func threadSpawner(queue: DispatchQueue = .main) -> Spawner {
        { request, lock, done in
            let job = CheckProcess(queue: queue)
            job.start(request, lock: lock, done: done)
            return { job.cancel() }
        }
    }
}

/// One command, as `Verify.threadSpawner` runs it. Its state is touched only
/// on `queue`; the output and the exit are waited for on threads of their own.
final class CheckProcess: @unchecked Sendable {
    private let queue: DispatchQueue
    private var pid: pid_t = 0
    private var clock: Verify.LockClock?
    private var startedAt = 0
    private var timer: DispatchSourceTimer?
    private var lockSource: DispatchSourceRead?
    private var lockRead: Int32 = -1
    private var lockBuffer = Data()
    private var timedOut = false
    private var waitExpired = false
    private var cancelled = false
    private var ended = false
    private var lockCallback: ((Verify.LockStatus) -> Void)?
    private var doneCallback: ((Verify.Ended) -> Void)?

    private let outputLock = NSLock()
    private var output = Data()
    private var nestedSandbox = Queue.NestedSandboxScan()

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func start(_ request: Verify.SpawnRequest, lock: @escaping (Verify.LockStatus) -> Void,
               done: @escaping (Verify.Ended) -> Void) {
        lockCallback = lock
        doneCallback = done
        startedAt = Verify.monotonicMs()
        var env = request.environment
        var outFds: [Int32] = [-1, -1]
        guard pipe(&outFds) == 0 else { return failToStart(String(cString: strerror(errno))) }
        _ = fcntl(outFds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outFds[1], F_SETFD, FD_CLOEXEC)
        // The pipe a cooperating command says it waits on: the read end here,
        // the write end in the command only.
        var lockFds: [Int32] = [-1, -1]
        var writeEnd: Int32 = -1
        if pipe(&lockFds) == 0 {
            lockRead = lockFds[0]
            _ = fcntl(lockRead, F_SETFD, FD_CLOEXEC)
            _ = fcntl(lockRead, F_SETFL, fcntl(lockRead, F_GETFL) | O_NONBLOCK)
            // Never below 10: a lock helper may take fd 9 (exec 9>).
            writeEnd = fcntl(lockFds[1], F_DUPFD_CLOEXEC, 10)
            close(lockFds[1])
            if writeEnd >= 0 { env[Verify.lockFdVariable] = String(writeEnd) }
        }
        if writeEnd < 0 { env[Verify.lockFdVariable] = nil }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outFds[1], 1)
        posix_spawn_file_actions_adddup2(&actions, outFds[1], 2)
        if writeEnd >= 0 { posix_spawn_file_actions_addinherit_np(&actions, writeEnd) }
        posix_spawn_file_actions_addchdir_np(&actions, request.directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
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
        let argv = request.argv
        let envp = env.map { "\($0.key)=\($0.value)" }
        var child: pid_t = 0
        let status = Self.withCStrings(argv) { cArgv in
            Self.withCStrings(envp) { cEnvp in posix_spawn(&child, argv[0], &actions, &attributes, cArgv, cEnvp) }
        }
        close(outFds[1])
        // The command has its copy; with this one closed, the pipe ends when it does.
        if writeEnd >= 0 { close(writeEnd) }
        guard status == 0 else {
            close(outFds[0])
            return failToStart(String(cString: strerror(status)))
        }
        pid = child
        clock = Verify.LockClock(timeoutSeconds: request.timeoutSeconds, lockWaitSeconds: request.lockWaitSeconds,
                                 now: startedAt)
        if lockRead >= 0 {
            let source = DispatchSource.makeReadSource(fileDescriptor: lockRead, queue: queue)
            source.setEventHandler { [weak self] in self?.readLock() }
            let fd = lockRead
            source.setCancelHandler { close(fd) }
            source.resume()
            lockSource = source
        }
        arm()

        let fd = outFds[0]
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async { [self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { break }
                outputLock.lock()
                output.append(contentsOf: buffer[0..<count])
                nestedSandbox.read(buffer[0..<count])
                if output.count > Verify.maxOutputBytes { output = output.suffix(Verify.maxOutputBytes) }
                outputLock.unlock()
            }
            close(fd)
            drained.signal()
        }
        let pid = child
        DispatchQueue.global(qos: .utility).async { [self] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            // What it left behind in its group goes with it, so the pipe closes.
            killpg(pid, SIGKILL)
            _ = drained.wait(timeout: .now() + 2)
            let exited = status & 0x7f == 0
            let code = exited ? Int((status >> 8) & 0xff) : -1
            queue.async { [self] in finish(exitCode: code) }
        }
    }

    func cancel() {
        guard !ended else { return }
        cancelled = true
        ended = true
        if pid > 0 { killpg(pid, SIGKILL) }
        closeLock()
        timer?.cancel()
        timer = nil
    }

    private func failToStart(_ why: String) {
        ended = true
        closeLock()
        queue.async { [self] in
            doneCallback?(Verify.Ended(state: .failed, exitCode: -1, output: Data("Couldn't start: \(why)".utf8), durationMs: 0))
        }
    }

    private func arm() {
        timer?.cancel()
        guard let clock, !ended else { return }
        let deadline = clock.deadline
        let t = DispatchSource.makeTimerSource(queue: queue)
        let delay = max(0, deadline.at - Verify.monotonicMs())
        t.schedule(deadline: .now() + .milliseconds(delay), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in
            guard let self, !self.ended else { return }
            if deadline.expiry == .wait { self.waitExpired = true } else { self.timedOut = true }
            killpg(self.pid, SIGKILL)
        }
        t.resume()
        timer = t
    }

    private func readLock() {
        guard lockRead >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 512)
        var eof = false
        while true {
            let n = read(lockRead, &buf, buf.count)
            if n > 0 {
                lockBuffer.append(contentsOf: buf[0..<n])
                continue
            }
            if n < 0 && errno == EINTR { continue }
            eof = n == 0
            break
        }
        for event in Verify.takeLockLines(&lockBuffer) where !ended {
            let now = Verify.monotonicMs()
            guard clock?.apply(event, now: now) == true, let c = clock else { continue }
            arm()
            lockCallback?(Verify.LockStatus(waiting: c.waiting, lockName: c.lockName, waitedMs: c.waitedMs(now: now)))
        }
        if eof { closeLock() }
    }

    private func closeLock() {
        if let source = lockSource {
            source.cancel()  // its cancel handler closes the descriptor
        } else if lockRead >= 0 {
            close(lockRead)
        }
        lockSource = nil
        lockRead = -1
    }

    private func finish(exitCode: Int) {
        readLock()
        guard !ended else { return }
        ended = true
        timer?.cancel()
        timer = nil
        closeLock()
        let now = Verify.monotonicMs()
        clock?.finish(now: now)
        let state: Verify.State = waitExpired ? .waitTimedOut : timedOut ? .timedOut : exitCode == 0 ? .passed : .failed
        outputLock.lock()
        let data = output
        let nested = nestedSandbox.found
        outputLock.unlock()
        doneCallback?(Verify.Ended(state: state, exitCode: (timedOut || waitExpired) ? -1 : exitCode, output: data,
                                   durationMs: now - startedAt, lockWaitMs: clock?.waitedMs(now: now) ?? 0,
                                   lockName: clock?.lockName ?? "", nestedSandbox: nested))
    }

    private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer { for p in pointers { free(p) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
