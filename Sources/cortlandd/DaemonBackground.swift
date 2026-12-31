import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation

// Work off cortlandd's loop (the Linux cortlandd's inBackground): git and gh
// that ask origin or GitHub, which can take seconds, run on a thread, and
// what they found comes back to the loop to be acted on. Publishing, the
// integration view, merge checks and the landed-work audit use it
// (DaemonIntegration.swift, DaemonPublish.swift).

/// What background work hands back to the loop: a closure each, run there,
/// woken by an EVFILT_USER event.
final class BackgroundInbox: @unchecked Sendable {
    static let ident: UInt = 0xC0_4417
    private let lock = NSLock()
    private var due: [() -> Void] = []
    fileprivate var kq: Int32 = -1
    fileprivate var registered = false
    let queue = DispatchQueue(label: "cortlandd.background", qos: .utility, attributes: .concurrent)
    /// Open PR and Update PR under way: a cortlandd that's quitting or has
    /// handed over waits for them, so git is never cut off mid-push.
    let publishing = DispatchGroup()

    func deliver(_ work: @escaping () -> Void) {
        lock.lock()
        due.append(work)
        let fd = kq
        lock.unlock()
        var event = kevent(ident: Self.ident, filter: Int16(EVFILT_USER), flags: 0, fflags: UInt32(NOTE_TRIGGER),
                           data: 0, udata: nil)
        _ = kevent(fd, &event, 1, nil, 0, nil)
    }

    func take() -> [() -> Void] {
        lock.lock()
        defer { lock.unlock() }
        let out = due
        due = []
        return out
    }
}

private final class BackgroundJob<T>: @unchecked Sendable {
    let work: () -> T
    let done: (T) -> Void
    var result: T?
    init(_ work: @escaping () -> T, _ done: @escaping (T) -> Void) {
        self.work = work
        self.done = done
    }
}

extension DaemonServer {
    /// Runs `work` on a thread, then `done` with its result on the loop.
    /// `queue` keeps work that mustn't overlap in order; it has to be serial.
    func inBackground<T>(on queue: DispatchQueue? = nil, _ work: @escaping () -> T, _ done: @escaping (T) -> Void) {
        let inbox = background
        if !inbox.registered {
            inbox.kq = kq
            _ = change(BackgroundInbox.ident, EVFILT_USER, EV_ADD | EV_CLEAR)
            inbox.registered = true
        }
        let job = BackgroundJob(work, done)
        (queue ?? inbox.queue).async {
            job.result = job.work()
            inbox.deliver {
                if let result = job.result { job.done(result) }
            }
        }
    }

    /// What background work delivered: run on the loop.
    func runBackgroundDone() {
        for work in background.take() { work() }
    }
}

/// One git or gh run, as background work sees it.
struct BGRun {
    var ok = false
    var out = ""
    var err = ""
    /// Its exit code; -1 when it didn't run, crashed or timed out.
    var code: Int32 = -1
    /// It printed more than `headBytes`, and was stopped there.
    var cut = false
}

/// git and gh, blocking: for background work only (never on the loop).
enum BGProcess {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var data = Data()
        /// How much there is now.
        func append(_ d: Data, keep: Int) -> Int {
            lock.lock()
            defer { lock.unlock() }
            data.append(d)
            if keep > 0 && data.count > 2 * keep { data = data.suffix(keep) }
            return data.count
        }
        var value: Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    /// `keepBytes`: only the last so many (up to twice that) of a long output.
    /// `headBytes`: only the first so many: past them it's stopped, so an
    /// output of any size isn't held in memory.
    static func run(_ executable: String, _ args: [String], dir: String, env: [String: String], timeoutMs: Int,
                    keepBytes: Int = 0, headBytes: Int = 0, timedOut: String) -> BGRun {
        let task = Process()
        var program = (executable: executable, arguments: args), env = env
        if executable == SandboxedGit.executable {
            program = SandboxedGit.command(args, directory: dir)
            SandboxedGit.readRealCommits(&env)
        }
        task.executableURL = URL(fileURLWithPath: program.executable)
        task.arguments = program.arguments
        if !dir.isEmpty { task.currentDirectoryURL = URL(fileURLWithPath: dir) }
        task.environment = env
        let out = Pipe(), err = Pipe()
        task.standardOutput = out
        task.standardError = err
        task.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in exited.signal() }
        do { try task.run() } catch { return BGRun(ok: false, out: "", err: "\(error)", code: -1) }
        let outBox = Box(), errBox = Box()
        let reads = DispatchGroup()
        for (pipe, box, keep, head) in [(out, outBox, keepBytes, headBytes), (err, errBox, 0, 0)] {
            reads.enter()
            DispatchQueue.global(qos: .utility).async {
                let h = pipe.fileHandleForReading
                while true {
                    let d = h.availableData
                    if d.isEmpty { break }
                    if box.append(d, keep: keep) > head && head > 0 {
                        task.terminate()
                        break
                    }
                }
                reads.leave()
            }
        }
        if exited.wait(timeout: .now() + .milliseconds(timeoutMs)) == .timedOut {
            task.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut {
                kill(task.processIdentifier, SIGKILL)
                exited.wait()
            }
            _ = reads.wait(timeout: .now() + 2)
            return BGRun(ok: false, out: "", err: timedOut, code: -1)
        }
        _ = reads.wait(timeout: .now() + 5)
        let normal = task.terminationReason == .exit
        var o = outBox.value
        if headBytes > 0 && o.count > headBytes {
            return BGRun(ok: true, out: String(decoding: o.prefix(headBytes), as: UTF8.self), code: 0, cut: true)
        }
        if keepBytes > 0 && o.count > keepBytes { o = o.suffix(keepBytes) }
        return BGRun(ok: normal && task.terminationStatus == 0, out: String(decoding: o, as: UTF8.self),
                     err: String(decoding: errBox.value, as: UTF8.self), code: normal ? task.terminationStatus : -1)
    }

    /// git in `dir`, with no prompt, no optional locks and no fsmonitor a
    /// repository's config chose.
    static func git(_ dir: String, _ args: [String], env more: [String: String] = [:], timeoutMs: Int = 60_000,
                    headBytes: Int = 0) -> BGRun {
        var env = ProcessInfo.processInfo.environment.merging(more) { $1 }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        return run("/usr/bin/git", ["-c", "core.fsmonitor=false"] + args, dir: dir, env: env, timeoutMs: timeoutMs,
                   headBytes: headBytes, timedOut: "git \(args.first ?? "") timed out after \(durationText(timeoutMs))")
    }

    /// "30 minutes", "60 s", "500 ms".
    private static func durationText(_ ms: Int) -> String {
        if ms >= 120_000 && ms % 60_000 == 0 { return "\(ms / 60_000) minutes" }
        if ms >= 1000 && ms % 1000 == 0 { return "\(ms / 1000) s" }
        return "\(ms) ms"
    }

    /// The GitHub CLI on `env`'s PATH; empty when there's none.
    static func ghPath(_ env: [String: String]) -> String {
        for d in (env["PATH"] ?? "").split(separator: ":") {
            let p = String(d) + "/gh"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        // macOS GUI launches inherit launchd's minimal PATH without Homebrew.
        for fallback in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"] {
            if FileManager.default.isExecutableFile(atPath: fallback) { return fallback }
        }
        return ""
    }

    /// gh, with no prompts, colour or update notices; not ok when there's no gh.
    static func gh(_ dir: String, _ args: [String], env base: [String: String], timeoutMs: Int = 60_000,
                   keepBytes: Int = 0) -> BGRun {
        let program = ghPath(base)
        if program.isEmpty { return BGRun(ok: false, out: "", err: "no gh", code: -1) }
        var env = base
        for k in ["GH_PROMPT_DISABLED", "GH_NO_UPDATE_NOTIFIER", "NO_COLOR"] { env[k] = "1" }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env = SandboxedGit.environment(env, directory: dir)
        return run(program, args, dir: dir, env: env, timeoutMs: timeoutMs, keepBytes: keepBytes, timedOut: "gh timed out")
    }
}
