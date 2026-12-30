import Foundation
import CryptoKit

// What a check run can say beyond pass or fail, as cortland-linux's
// src/verify.{h,cpp} has it: lock waits that don't count against the timeout,
// a failing test replayed alone (a suspected intermittent failure), what a
// run's results are for (its provenance), which `narrow` check covers a
// change, and the JSON cortland-ctl verify prints for all of it.

extension Verify {
    // MARK: - Lock waits

    /// Waiting for a lock, told rather than guessed: each command runs with
    /// CORTLAND_LOCK_FD naming the write end of a pipe. A command that waits
    /// for a lock another process holds writes "waiting <lock>\n" there
    /// before it blocks and "acquired <lock>\n" once it has it. While anything
    /// waits, the command's timeout stands still; the waits together may last
    /// lockWaitSeconds, after which the command is stopped as waitTimedOut.
    /// Nothing it prints is read for this, and a command that writes nothing
    /// is timed as it always was.
    public static let lockFdVariable = "CORTLAND_LOCK_FD"
    /// The test a replay runs (Command.replay), and nothing else.
    public static let replayTestVariable = "CORTLAND_REPLAY_TEST"

    public struct LockEvent: Equatable, Sendable {
        public enum Kind: Sendable { case none, waiting, acquired }
        public var kind: Kind = .none
        public var lock = ""

        public init(kind: Kind = .none, lock: String = "") {
            self.kind = kind
            self.lock = lock
        }
    }

    /// One line written to the pipe; `.none` for anything else.
    public static func parseLockLine(_ raw: String) -> LockEvent {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let space = line.firstIndex(of: " ")
        let word = space.map { String(line[..<$0]) } ?? line
        let kind: LockEvent.Kind
        switch word {
        case "waiting": kind = .waiting
        case "acquired": kind = .acquired
        default: return LockEvent()
        }
        let lock = space.map { String(String(line[line.index(after: $0)...]).trimmingCharacters(in: .whitespaces).prefix(200)) } ?? ""
        return LockEvent(kind: kind, lock: lock)
    }

    /// A command's two budgets: `timeoutSeconds` of running, and
    /// `lockWaitSeconds` of waiting for locks it says it waits on. Times are
    /// milliseconds on the caller's monotonic clock. The caller arms one timer
    /// at `deadline` and, when it fires, stops the command as `expiry` says.
    public struct LockClock: Sendable {
        public enum Expiry: Sendable { case run, wait }

        private var runLeftMs: Int
        private let waitBudgetMs: Int
        private var runResumedAt: Int
        private var waitStartedAt = 0
        private var waitedTotalMs = 0
        private var waits = 0
        public private(set) var lockName = ""

        public init(timeoutSeconds: Int, lockWaitSeconds: Int, now: Int) {
            runLeftMs = timeoutSeconds * 1000
            waitBudgetMs = max(1, lockWaitSeconds) * 1000
            runResumedAt = now
        }

        /// Waiting for a lock now.
        public var waiting: Bool { waits > 0 }

        /// How long it has waited for locks, in all, so far.
        public func waitedMs(now: Int) -> Int { waitedTotalMs + (waits > 0 ? max(0, now - waitStartedAt) : 0) }

        /// When a budget runs out, and which.
        public var deadline: (at: Int, expiry: Expiry) {
            if waits > 0 { return (waitStartedAt + max(0, waitBudgetMs - waitedTotalMs), .wait) }
            return (runResumedAt + max(0, runLeftMs), .run)
        }

        /// Takes a line's event; true when waiting started or ended (the
        /// timer is to be armed again).
        @discardableResult
        public mutating func apply(_ e: LockEvent, now: Int) -> Bool {
            switch e.kind {
            case .none:
                return false
            case .waiting:
                if !e.lock.isEmpty { lockName = e.lock }
                waits += 1
                if waits > 1 { return false }
                // The run's clock stops; the wait's starts, with what's left of its budget.
                runLeftMs = max(0, runLeftMs - (now - runResumedAt))
                waitStartedAt = now
                return true
            case .acquired:
                if waits == 0 { return false }
                waits -= 1
                if waits > 0 { return false }
                waitedTotalMs += max(0, now - waitStartedAt)
                runResumedAt = now
                return true
            }
        }

        /// It ended: a wait it never ended is over with it.
        public mutating func finish(now: Int) {
            if waits > 0 {
                waitedTotalMs += max(0, now - waitStartedAt)
                waits = 0
            }
        }
    }

    /// Splits complete lines off `buffer` (what the pipe gave so far) and
    /// returns their events; a buffer growing past 4 KiB without a newline
    /// isn't the protocol and is dropped.
    public static func takeLockLines(_ buffer: inout Data) -> [LockEvent] {
        var out: [LockEvent] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer = Data(buffer[buffer.index(after: nl)...])
            out.append(parseLockLine(line))
        }
        if buffer.count > 4096 { buffer = Data() }
        return out
    }

    // MARK: - How a check ended

    /// How a check ended, as evidence: "passed", "exit" (a non-zero exit
    /// code), "crashed" (a signal, or it couldn't start), "timeout",
    /// "wait_timeout", "cancelled"; empty while it hasn't ended.
    public static func exitKind(_ s: State, exitCode: Int) -> String {
        switch s {
        case .passed: return "passed"
        case .failed: return exitCode >= 0 ? "exit" : "crashed"
        case .timedOut: return "timeout"
        case .waitTimedOut: return "wait_timeout"
        case .cancelled: return "cancelled"
        default: return ""
        }
    }

    /// Failed, and its one failing test passed when replayed alone: a
    /// suspected intermittent failure. Evidence of that, never a pass.
    public static func intermittent(_ c: CheckResult) -> Bool {
        c.state == .failed && !c.replayTest.isEmpty && c.replayState == .passed
    }

    /// Whether it goes to an agent to fix: it failed or ran too long, and
    /// isn't a suspected intermittent failure (nor a wait that gave up).
    public static func repairable(_ c: CheckResult) -> Bool {
        c.state.isRepairable && !intermittent(c)
    }

    private static func seconds(_ ms: Int) -> String { String((ms + 500) / 1000) }

    /// How a check ended, in words, when that takes more than its state: a
    /// timeout's budget and what of it was waiting, a wait that gave up.
    public static func endReason(_ c: CheckResult, timeoutSeconds: Int, lockWaitSeconds: Int) -> String {
        let lock = c.lockName.isEmpty ? "a lock" : c.lockName
        switch c.state {
        case .waitTimedOut:
            return "gave up after waiting \(seconds(c.lockWaitMs)) s for \(lock), which something else held "
                + "(lock_wait_seconds = \(lockWaitSeconds)); it had run \(seconds(max(0, c.durationMs - c.lockWaitMs))) s"
        case .timedOut:
            if c.lockWaitMs < 1000 { return "timed out after \(timeoutSeconds) s" }
            return "timed out after \(timeoutSeconds) s running, besides \(seconds(c.lockWaitMs)) s waiting for \(lock)"
        default:
            if c.lockWaitMs < 1000 { return "" }
            return "waited \(seconds(c.lockWaitMs)) s for \(lock) first"
        }
    }

    // MARK: - Failing tests and their replay

    /// A test name that can be handed to a replay: letters, digits and _, in
    /// parts joined by "::", at most 200 characters.
    public static func safeTestId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 200 else { return false }
        return id.range(of: "^[A-Za-z_][A-Za-z0-9_]*(::[A-Za-z_][A-Za-z0-9_]*)*$", options: .regularExpression) != nil
    }

    private static let qtestFail = try! NSRegularExpression(
        pattern: "^FAIL!\\s+:\\s+([A-Za-z_][A-Za-z0-9_]*)::([A-Za-z_][A-Za-z0-9_]*)\\(", options: [.anchorsMatchLines])

    /// The failing tests named in a command's output, in a known `format`
    /// ("qtest"), in order and once each; empty for an unknown format. Only
    /// safe identifiers are returned.
    public static func failingTests(_ output: String, format: String) -> [String] {
        guard format == "qtest" else { return [] }
        // QtTest: "FAIL!  : DaemonTests::queueDecideThenSendBack() Compared ..."
        // (a data row: "...::name(row) ..."). Only the class and function.
        var out: [String] = []
        let ns = output as NSString
        for m in qtestFail.matches(in: output, range: NSRange(location: 0, length: ns.length)) {
            let id = ns.substring(with: m.range(at: 1)) + "::" + ns.substring(with: m.range(at: 2))
            if safeTestId(id) && !out.contains(id) { out.append(id) }
            if out.count >= 50 { break }
        }
        return out
    }

    /// Why a failed check can't be replayed; empty when it can (exactly one
    /// safe failing test, a replay command, a plain failure: not a timeout or
    /// a crash).
    public static func replayUnavailable(_ command: Command, _ c: CheckResult) -> String {
        switch c.state {
        case .passed: return ""
        case .timedOut: return "it timed out: a replay is only for a test that failed"
        case .waitTimedOut: return "it gave up waiting for a lock: nothing ran to replay"
        case .cancelled: return "it was stopped"
        case .failed: break
        default: return "it hasn't ended"
        }
        if c.exitCode < 0 { return "it crashed or couldn't start: a replay is only for a test that failed" }
        if command.tests.isEmpty { return "its failing tests can't be read: its entry in the checks sets no `tests` format" }
        if command.tests != "qtest" { return "its `tests` format \"\(command.tests)\" isn't one Cortland reads (qtest)" }
        if c.tests.isEmpty { return "no failing test could be read from its output" }
        if c.tests.count > 1 { return "\(c.tests.count) tests failed: a replay is for one suspected intermittent test" }
        if command.replay.isEmpty { return "its entry in the checks sets no `replay` command" }
        return ""
    }

    // MARK: - Fingerprints and redaction

    private static func secretName(_ name: String) -> Bool {
        name.range(of: "(TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE|API_?KEY|PRIVATE_?KEY|ACCESS_?KEY|CREDENTIAL|AUTH|COOKIE|SESSION)",
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let secretPairs = try! NSRegularExpression(
        pattern: "((?:password|passwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key)[\"']?\\s*[:=]\\s*)[\"']?[^\\s\"']+",
        options: [.caseInsensitive])
    private static let authorization = try! NSRegularExpression(pattern: "(Authorization:\\s*\\w+\\s+)\\S+", options: [.caseInsensitive])

    /// Output with secrets masked: values of the environment's variables
    /// whose names say they're secret (TOKEN, SECRET, PASSWORD, KEY, ...),
    /// and "password=...", "Authorization: ..." and the like.
    public static func redact(_ text: String, environment: [String: String]) -> String {
        var out = text
        let values = environment.filter { secretName($0.key) && $0.value.count >= 6 }.map(\.value)
            .sorted { $0.count > $1.count }  // longest first, so one that contains another goes whole
        for v in values { out = out.replacingOccurrences(of: v, with: "[redacted]") }
        for re in [secretPairs, authorization] {
            out = re.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length),
                                              withTemplate: "$1[redacted]")
        }
        return out
    }

    /// What in the environment can change a check's result; never a secret's name.
    public static let environmentFingerprintKeys = [
        "PATH", "LANG", "LC_ALL", "LC_CTYPE", "TZ", "SHELL", "CC", "CXX", "CFLAGS", "CXXFLAGS", "LDFLAGS", "MAKEFLAGS",
        "QMAKESPEC", "QT_QPA_PLATFORM", "QT_QPA_PLATFORMTHEME", "NO_COLOR", "CORTLAND_VERIFY", "CI",
    ]

    /// A sha256 over the values of `environmentFingerprintKeys`, and which of
    /// them were set. No value is kept, so a secret in one is never recorded.
    public static func environmentFingerprint(_ env: [String: String]) -> (fingerprint: String, keys: [String]) {
        var h = SHA256()
        var set: [String] = []
        for k in environmentFingerprintKeys {
            guard let v = env[k] else { continue }
            set.append(k)
            h.update(data: Data((k + "=" + v).utf8))
            h.update(data: Data([0]))
        }
        return (h.finalize().map { String(format: "%02x", $0) }.joined(), set)
    }

    /// A fingerprint of what the checks run: each command (name, run, tests,
    /// replay), the timeout and the lock budget.
    public static func configFingerprint(_ commands: [Command], timeoutSeconds: Int, lockWaitSeconds: Int) -> String {
        var h = SHA256()
        for c in commands {
            for part in [c.name, c.command, c.tests, c.replay] {
                h.update(data: Data(part.utf8))
                h.update(data: Data([0]))
            }
        }
        h.update(data: Data("timeout=\(timeoutSeconds);lock_wait=\(lockWaitSeconds)".utf8))
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Narrowing

    /// Whether one `narrow` check covers everything a checkout changed.
    public struct Narrowed: Equatable, Sendable {
        public var ok = false
        /// Not ok: what wasn't shown.
        public var why = ""
        public var rule = NarrowRule(name: "", paths: [], check: "")
        public var base = ""
        public var head = ""
        /// Changed since the base.
        public var files = 0

        public init() {}

        /// As evidence has it (`Evidence.narrow`).
        public var json: NarrowJSON {
            NarrowJSON(base: base, head: head, check: rule.check, paths: rule.paths, files: files)
        }
    }

    /// `evidence.narrow`: the check that ran instead of the commands, and the
    /// commits and number of changed files it was decided on.
    public struct NarrowJSON: Codable, Equatable, Sendable {
        public var base: String
        public var head: String
        public var check: String
        public var paths: [String]
        public var files: Int

        public init(base: String, head: String, check: String, paths: [String], files: Int) {
            self.base = base
            self.head = head
            self.check = check
            self.paths = paths
            self.files = files
        }
    }

    /// Looks at all that differs from the commit `base` (a full id) in
    /// `root`: committed, staged, unstaged and untracked, a rename as both its
    /// paths. Ok only when every path is in one rule's folders and that
    /// rule's check is an executable file of `base` that the change leaves
    /// alone. Not ok whenever that can't be shown: no base or HEAD not made
    /// from it, nothing changed, a link or a nested repository in the change,
    /// index entries git was told to overlook, a git call that failed, or
    /// `fileRoot` (where the verify.toml was read) being this checkout
    /// without the file being the base's own. One git command at a time
    /// (`git -C root`, run by the caller), so cortlandd runs it on its loop.
    /// `sandboxed`: a sandboxed agent works in `root` (`Confinement`), so any
    /// nested repository there is enough to refuse it, changed or not.
    public static func narrowFor(_ root: String, base: String, rules: [NarrowRule], fileRoot: String, sandboxed: Bool,
                                 git: @escaping GitEnvStep, done: @escaping (Narrowed) -> Void) {
        var n = Narrowed()
        n.base = base
        let no = { (why: String) in
            n.why = why
            done(n)
        }
        if rules.isEmpty { return no("its verify.toml narrows nothing") }
        guard base.range(of: "^([0-9a-f]{40}|[0-9a-f]{64})$", options: .regularExpression) != nil else {
            return no("there's no pinned base commit")
        }
        // A replacement ref can't stand in for the base; fsmonitor and the
        // untracked cache never decide what changed.
        let env = ["GIT_NO_REPLACE_OBJECTS": "1"]
        let run = { (args: [String], next: @escaping (ProcessResult?) -> Void) in
            git(["-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false"] + args, env, next)
        }
        let unread = "git couldn't say what changed"

        run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]) { head in
            guard let head, head.succeeded else { return no(unread) }
            n.head = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            run(["merge-base", "--is-ancestor", base, n.head]) { ancestor in
                guard ancestor?.succeeded == true else { return no("its branch isn't made from the pinned base commit") }
                // Entries marked assume-unchanged (lower case) or skip-worktree
                // (S) hide their edits from a diff, and unmerged ones (M) have
                // no one content. In a sandboxed agent's checkout, a nested
                // repository (mode 160000) is refused before a diff looks at
                // the files: looking inside it would run its own config, which
                // that agent can write.
                run(["ls-files", "-s", "-v", "-z"]) { index in
                    guard let index, index.succeeded else { return no(unread) }
                    for entry in index.stdout.split(separator: "\0") {  // "<tag> <mode> <id> <stage>\t<path>"
                        if entry.first != "H" { return no("its index has entries a diff doesn't show") }
                        if sandboxed, entry.dropFirst(2).hasPrefix("160000 ") { return no("its index has a nested repository") }
                    }
                    let diff = ["--raw", "-z", "--no-renames", "--no-ext-diff", "--no-relative", "--ignore-submodules=none"]
                    let sides: [[String]] = [
                        ["diff"] + diff + [base, n.head, "--"],  // committed
                        ["diff", "--cached"] + diff + [base, "--"],  // staged
                        ["diff"] + diff + [base, "--"],  // in the files
                    ]
                    var changed = Set<String>()
                    func side(_ i: Int) {
                        guard i < sides.count else { return untracked() }
                        run(sides[i]) { r in
                            guard let r, r.succeeded else { return no(unread) }
                            // ":<old mode> <new mode> <old id> <new id> <letter>", then its path.
                            var fields = r.stdout.components(separatedBy: "\0")
                            if fields.last == "" { fields.removeLast() }
                            if fields.count % 2 != 0 { return no(unread) }
                            for j in stride(from: 0, to: fields.count, by: 2) {
                                let meta = fields[j].split(separator: " ", omittingEmptySubsequences: false)
                                guard meta.count == 5, meta[0].hasPrefix(":") else { return no(unread) }
                                let path = fields[j + 1]
                                for mode in [meta[0].dropFirst(), meta[1]]
                                where mode != "000000" && mode != "100644" && mode != "100755" {
                                    return no("\(path) is a link or a nested repository")
                                }
                                changed.insert(path)
                            }
                            side(i + 1)
                        }
                    }
                    // Only the repository's own .gitignore files count: what the
                    // person's excludes or .git/info/exclude hide is a change.
                    func untracked() {
                        run(["ls-files", "--others", "-z", "--exclude-per-directory=.gitignore"]) { r in
                            guard let r, r.succeeded else { return no(unread) }
                            for entry in r.stdout.split(separator: "\0") {
                                let path = String(entry)
                                let full = (root as NSString).appendingPathComponent(path)
                                let isLink = ((try? FileManager.default.attributesOfItem(atPath: full))?[.type] as? FileAttributeType)
                                    == .typeSymbolicLink
                                if path.hasSuffix("/") || isLink { return no("\(path) is a link or a nested repository") }
                                changed.insert(path)
                            }
                            decide()
                        }
                    }
                    // What the base has at a path: "<mode> blob <id>\t<path>".
                    func inBase(_ path: String, executable: Bool, _ next: @escaping (Bool) -> Void) {
                        run(["ls-tree", "-z", "--full-tree", base, "--", path]) { r in
                            guard let r, r.succeeded else { return next(false) }
                            next(r.stdout.hasPrefix("100755 blob ") || (!executable && r.stdout.hasPrefix("100644 blob ")))
                        }
                    }
                    func decide() {
                        if changed.isEmpty { return no("nothing changed since the pinned base commit") }
                        n.files = changed.count
                        let config = ".cortland/verify.toml"
                        let ownFile = cleanPath(fileRoot) == cleanPath(root)
                        let checkConfig = { (next: @escaping () -> Void) in
                            if changed.contains(config) { return no("its verify.toml isn't the pinned base's") }
                            guard ownFile else { return next() }
                            inBase(config, executable: false) { has in
                                has ? next() : no("its verify.toml isn't the pinned base's")
                            }
                        }
                        checkConfig {
                            var why = ""
                            let sorted = changed.sorted()
                            func rule(_ i: Int) {
                                guard i < rules.count else { return no(why) }
                                let r = rules[i]
                                if let outside = sorted.first(where: { path in !r.paths.contains { path.hasPrefix($0) } }) {
                                    if why.isEmpty { why = "\(outside) is outside \(r.paths.joined(separator: ", "))" }
                                    return rule(i + 1)
                                }
                                if changed.contains(r.check) {
                                    why = "it changes \(r.check) itself"
                                    return rule(i + 1)
                                }
                                inBase(r.check, executable: true) { executable in
                                    guard executable else {
                                        why = "\(r.check) isn't an executable file of the pinned base commit"
                                        return rule(i + 1)
                                    }
                                    n.rule = r
                                    n.ok = true
                                    done(n)
                                }
                            }
                            rule(0)
                        }
                    }
                    side(0)
                }
            }
        }
    }

    /// `narrowFor`, each git command run in turn here; blocks, so never on
    /// the main thread.
    public static func narrowFor(_ root: String, base: String, rules: [NarrowRule], fileRoot: String, sandboxed: Bool,
                                 runner: ProcessRunning = ProcessRunner.shared) -> Narrowed {
        var out = Narrowed()
        narrowFor(root, base: base, rules: rules, fileRoot: fileRoot, sandboxed: sandboxed,
                  git: syncGit(root, runner: runner, timeout: 30)) { out = $0 }
        return out
    }

    /// A `GitEnvStep` that runs each command at once, blocking.
    public static func syncGit(_ root: String, runner: ProcessRunning = ProcessRunner.shared, timeout: TimeInterval = 60) -> GitEnvStep {
        { args, env, next in
            next(try? runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["-C", root] + args,
                currentDirectoryURL: URL(fileURLWithPath: root),
                environment: env.merging(["GIT_OPTIONAL_LOCKS": "0"]) { a, _ in a },
                timeout: timeout
            ))
        }
    }

    // MARK: - Provenance of a run

    /// The commit checked out in `root`; "" when there's none or no git.
    public static func headRevision(git: @escaping GitEnvStep, done: @escaping (String) -> Void) {
        git(["rev-parse", "--verify", "-q", "HEAD"], [:]) { r in
            done(r?.succeeded == true ? r!.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "")
        }
    }

    /// No changes in the checkout, untracked files included (ignored ones,
    /// such as build output, don't count). False when git can't say.
    public static func cleanCheckout(git: @escaping GitEnvStep, done: @escaping (Bool) -> Void) {
        git(["-c", "core.fsmonitor=false", "status", "--porcelain", "--untracked-files=normal",
             "--ignore-submodules=dirty"], [:]) { r in
            guard let r, r.succeeded else { return done(false) }
            done(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    /// What a run's results are for, kept with them: the commit checked out
    /// and the working tree (a git tree id of every file, uncommitted ones
    /// included) when the run started and when it ended, and fingerprints of
    /// the commands and the environment. Empty revision or tree: unknown.
    /// Encodes as cortland-ctl verify prints it (`evidence`).
    public struct Evidence: Codable, Equatable, Sendable {
        public var revision = ""
        public var tree = ""
        public var revisionAfter = ""
        public var treeAfter = ""
        /// The revision or tree at the end isn't what it was at the start:
        /// the results are for neither, and are stale. Never a pass.
        public var inputsChanged = false
        public var config = ""
        public var environment = ""
        public var environmentKeys: [String] = []
        public var startedMs: Int64 = 0
        /// Only a `narrow` check ran; nil: every command.
        public var narrow: NarrowJSON?
        /// A base run's (`BaselineRun`): no changes as it started and ended,
        /// and whether it ran in a sandbox. Nil for a checkout's own run.
        public var clean: Bool?
        public var cleanAfter: Bool?
        public var sandboxed: Bool?

        public init() {}

        enum CodingKeys: String, CodingKey {
            case revision, tree, config, environment, narrow, clean, sandboxed
            case revisionAfter = "revision_after"
            case treeAfter = "tree_after"
            case inputsChanged = "inputs_changed"
            case environmentKeys = "environment_keys"
            case startedMs = "started_ms"
            case cleanAfter = "clean_after"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            revision = try c.decodeIfPresent(String.self, forKey: .revision) ?? ""
            tree = try c.decodeIfPresent(String.self, forKey: .tree) ?? ""
            revisionAfter = try c.decodeIfPresent(String.self, forKey: .revisionAfter) ?? ""
            treeAfter = try c.decodeIfPresent(String.self, forKey: .treeAfter) ?? ""
            inputsChanged = try c.decodeIfPresent(Bool.self, forKey: .inputsChanged) ?? false
            config = try c.decodeIfPresent(String.self, forKey: .config) ?? ""
            environment = try c.decodeIfPresent(String.self, forKey: .environment) ?? ""
            environmentKeys = try c.decodeIfPresent([String].self, forKey: .environmentKeys) ?? []
            startedMs = try c.decodeIfPresent(Int64.self, forKey: .startedMs) ?? 0
            narrow = try c.decodeIfPresent(NarrowJSON.self, forKey: .narrow)
            clean = try c.decodeIfPresent(Bool.self, forKey: .clean)
            cleanAfter = try c.decodeIfPresent(Bool.self, forKey: .cleanAfter)
            sandboxed = try c.decodeIfPresent(Bool.self, forKey: .sandboxed)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(revision, forKey: .revision)
            try c.encode(tree, forKey: .tree)
            try c.encode(config, forKey: .config)
            try c.encode(environment, forKey: .environment)
            try c.encode(environmentKeys, forKey: .environmentKeys)
            try c.encode(startedMs, forKey: .startedMs)
            if !revisionAfter.isEmpty { try c.encode(revisionAfter, forKey: .revisionAfter) }
            if !treeAfter.isEmpty { try c.encode(treeAfter, forKey: .treeAfter) }
            if inputsChanged { try c.encode(true, forKey: .inputsChanged) }
            try c.encodeIfPresent(narrow, forKey: .narrow)
            try c.encodeIfPresent(clean, forKey: .clean)
            try c.encodeIfPresent(cleanAfter, forKey: .cleanAfter)
            try c.encodeIfPresent(sandboxed, forKey: .sandboxed)
        }

        /// The fingerprints for a run of `commands` in `environment`, started now.
        public static func starting(_ commands: [Command], timeoutSeconds: Int, lockWaitSeconds: Int,
                                    environment: [String: String]) -> Evidence {
            var e = Evidence()
            e.config = configFingerprint(commands, timeoutSeconds: timeoutSeconds, lockWaitSeconds: lockWaitSeconds)
            let env = environmentFingerprint(environment)
            e.environment = env.fingerprint
            e.environmentKeys = env.keys
            e.startedMs = Int64(Date().timeIntervalSince1970 * 1000)
            return e
        }

        /// The tree and commit at the end: anything but what they were at
        /// the start makes the run stale. Unknown at the start: nothing to compare.
        public mutating func ended(tree: String, revision: String) {
            treeAfter = tree
            revisionAfter = revision
            inputsChanged = tree != self.tree || revision != self.revision
        }
    }

    // MARK: - JSON

    /// A check as cortland-ctl verify prints it (`checks[]`). Lock fields
    /// only when it waited; replay fields only when there was or couldn't be
    /// one; `intermittent`, `nested_sandbox` and `unchanged` only when true.
    public struct CheckJSON: Codable, Equatable, Sendable {
        public struct Replay: Codable, Equatable, Sendable {
            public var test: String
            public var state: String
            public var exitCode: Int
            public var durationMs: Int
            public var outputTail: String

            public init(test: String, state: String, exitCode: Int, durationMs: Int, outputTail: String) {
                self.test = test
                self.state = state
                self.exitCode = exitCode
                self.durationMs = durationMs
                self.outputTail = outputTail
            }

            enum CodingKeys: String, CodingKey {
                case test, state
                case exitCode = "exit_code"
                case durationMs = "duration_ms"
                case outputTail = "output_tail"
            }
        }

        public var name: String
        public var command: String
        /// passed, failed, timed_out, wait_timed_out, cancelled, ...
        public var state: String
        public var exitCode: Int
        public var durationMs: Int
        public var outputTail: String
        public var lockWaitMs: Int?
        public var runMs: Int?
        public var lock: String?
        public var reason: String?
        public var exitKind: String?
        public var tests: [String]?
        public var replay: Replay?
        public var replayUnavailable: String?
        public var intermittent: Bool?
        public var nestedSandbox: Bool?
        /// It passed with nothing to run.
        public var unchanged: Bool?

        enum CodingKeys: String, CodingKey {
            case name, command, state, lock, reason, tests, replay, intermittent, unchanged
            case exitCode = "exit_code"
            case durationMs = "duration_ms"
            case outputTail = "output_tail"
            case lockWaitMs = "lock_wait_ms"
            case runMs = "run_ms"
            case exitKind = "exit_kind"
            case replayUnavailable = "replay_unavailable"
            case nestedSandbox = "nested_sandbox"
        }

        public init(name: String, command: String, state: String, exitCode: Int, durationMs: Int, outputTail: String) {
            self.name = name
            self.command = command
            self.state = state
            self.exitCode = exitCode
            self.durationMs = durationMs
            self.outputTail = outputTail
        }

        public init(_ c: CheckResult) {
            self.init(name: c.name, command: c.command, state: c.state.jsonName, exitCode: c.exitCode,
                      durationMs: c.durationMs, outputTail: c.outputTail)
            // Time spent waiting for a lock, apart from time spent running.
            if c.lockWaitMs > 0 {
                lockWaitMs = c.lockWaitMs
                runMs = max(0, c.durationMs - c.lockWaitMs)
                lock = c.lockName
            }
            if !c.reason.isEmpty { reason = c.reason }
            let kind = Verify.exitKind(c.state, exitCode: c.exitCode)
            if !kind.isEmpty { exitKind = kind }
            if !c.tests.isEmpty { tests = c.tests }
            if !c.replayTest.isEmpty {
                replay = Replay(test: c.replayTest, state: c.replayState.jsonName, exitCode: c.replayExitCode,
                                durationMs: c.replayDurationMs, outputTail: c.replayTail)
            }
            if !c.replayNote.isEmpty { replayUnavailable = c.replayNote }
            // Evidence of an intermittent failure: it still failed (state).
            if Verify.intermittent(c) { intermittent = true }
            if c.nestedSandbox { nestedSandbox = true }
            if c.unchanged { unchanged = true }
        }
    }

    /// A run of the checks on a base commit (`BaselineRun`), as
    /// verify_baseline answers it: {status, passed, failed, checks, evidence}.
    public struct BaselineResult: Codable, Equatable, Sendable {
        public var status = "done"
        public var passed = 0
        public var failed = 0
        public var checks: [CheckJSON] = []
        public var evidence = Evidence()

        public init() {}
    }
}
