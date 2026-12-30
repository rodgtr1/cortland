import Foundation
import CryptoKit
import TOMLKit
import CortlandProof

// Per-project checks: after an agent turn that changed files, Cortland runs
// the project's test and lint commands in the repository (or worktree) and
// shows the results in the changes pane, the Changes panel and the Agents panel,
// where failures can go back to the agent.
//
// Where the commands come from:
//   - config.toml `[verify]`: commands, timeout_seconds, lock_wait_seconds,
//     auto_send (panes), headless_auto_send (headless workers, whose checks
//     cortlandd runs), max_auto_rounds. These are the person's own and run without asking.
//   - `.cortland/verify.toml` in the repository, with the same keys at the
//     top level or under `[verify]`. Its `commands` replace the global list
//     for that repository. A file made on this machine runs without asking
//     (see `provenance`); one that came from a remote (a clone, a pull) runs
//     nothing until the person answers a dialog: Allow once, Always allow
//     (for that exact content: any change asks again) or Don't run. Answers
//     live in ~/.config/cortland/verify-trust.json, keyed by the main
//     repository (its worktrees share the answer).
//
// `commands` is a list whose entries are either a shell string, named after
// its first word ("cargo test" is "cargo"), or an inline table naming it:
//   commands = ["cargo test", { name = "lint", run = "cargo clippy -- -D warnings" }]
//
// Each command runs through `sh -c` with the root as its directory, one after
// another, all of them whatever the earlier ones did.
//
// A table entry may also say how to read and replay its failing tests:
//   { name = "app", run = "bin/test app", tests = "qtest",
//     replay = "build/tests/app_tests \"${CORTLAND_REPLAY_TEST##*::}\"" }
// `tests` names the output format its failing tests are read from ("qtest":
// QtTest's "FAIL!  : Class::function(...)" lines; nothing else is read).
// `replay` is a command of the same trusted file: when the run fails with
// exactly one test so named, it runs once more, on its own, with the same
// environment, timeout and lock budget, with the test in
// CORTLAND_REPLAY_TEST. The name is only ever handed over in that variable,
// and only when it is a plain identifier (`safeTestId`). A replay that passes
// marks the failure a suspected intermittent one; the check still failed.
//
// `narrow` (verify.toml only) names folders whose changes one check of the
// repository's own covers, so a queue item that touches nothing else runs
// that check in place of `commands`:
//   narrow = [{ paths = ["docs/site/"], check = "docs/site/check" }]
// See `narrowFor` for what has to be shown first; anything short of it runs
// `commands`.

/// The `[verify]` table as written: config.toml's section, or a repository's
/// verify.toml. A key left out is nil, so a repository's file overrides only
/// what it sets. Decoding never fails over a wrong type: that key reads as
/// unset, so a typo here can't make the whole config.toml unreadable.
public struct VerifyConfig: Codable, Sendable, Equatable {
    /// One `commands` entry: a shell string, or `{ name, run, tests, replay }`.
    public enum Entry: Codable, Sendable, Equatable {
        case command(String)
        case named(name: String?, run: String, tests: String? = nil, replay: String? = nil)
        /// Neither shape; skipped.
        case invalid

        private enum Keys: String, CodingKey { case name, run, tests, replay }

        public init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(), let text = try? single.decode(String.self) {
                self = .command(text)
                return
            }
            if let table = try? decoder.container(keyedBy: Keys.self),
               let run = (try? table.decodeIfPresent(String.self, forKey: .run)) ?? nil {
                let name = (try? table.decodeIfPresent(String.self, forKey: .name)) ?? nil
                let tests = (try? table.decodeIfPresent(String.self, forKey: .tests)) ?? nil
                let replay = (try? table.decodeIfPresent(String.self, forKey: .replay)) ?? nil
                self = .named(name: name, run: run, tests: tests, replay: replay)
                return
            }
            self = .invalid
        }

        public func encode(to encoder: Encoder) throws {
            switch self {
            case .command(let text):
                var single = encoder.singleValueContainer()
                try single.encode(text)
            case .named(let name, let run, let tests, let replay):
                var table = encoder.container(keyedBy: Keys.self)
                try table.encodeIfPresent(name, forKey: .name)
                try table.encode(run, forKey: .run)
                try table.encodeIfPresent(tests, forKey: .tests)
                try table.encodeIfPresent(replay, forKey: .replay)
            case .invalid:
                var single = encoder.singleValueContainer()
                try single.encode("")
            }
        }
    }

    /// One `narrow` entry: `{ paths, check, name? }`. Anything else reads as
    /// empty, and `parseNarrow` leaves it out.
    public struct NarrowEntry: Codable, Sendable, Equatable {
        public var paths: [String]?
        public var check: String?
        public var name: String?

        public init(paths: [String]? = nil, check: String? = nil, name: String? = nil) {
            self.paths = paths
            self.check = check
            self.name = name
        }

        private enum Keys: String, CodingKey { case paths, check, name }

        public init(from decoder: Decoder) throws {
            guard let table = try? decoder.container(keyedBy: Keys.self) else { return }
            paths = (try? table.decodeIfPresent([String].self, forKey: .paths)) ?? nil
            check = (try? table.decodeIfPresent(String.self, forKey: .check)) ?? nil
            name = (try? table.decodeIfPresent(String.self, forKey: .name)) ?? nil
        }

        public func encode(to encoder: Encoder) throws {
            var table = encoder.container(keyedBy: Keys.self)
            try table.encodeIfPresent(paths, forKey: .paths)
            try table.encodeIfPresent(check, forKey: .check)
            try table.encodeIfPresent(name, forKey: .name)
        }
    }

    public var commands: [Entry]?
    public var timeoutSeconds: Int?
    public var lockWaitSeconds: Int?
    public var autoSend: Bool?
    public var headlessAutoSend: Bool?
    public var maxAutoRounds: Int?
    /// Read from a repository's verify.toml only (`parseRepoFile`).
    public var narrow: [NarrowEntry]?

    enum CodingKeys: String, CodingKey {
        case commands
        case timeoutSeconds = "timeout_seconds"
        case lockWaitSeconds = "lock_wait_seconds"
        case autoSend = "auto_send"
        case headlessAutoSend = "headless_auto_send"
        case maxAutoRounds = "max_auto_rounds"
        case narrow
    }

    public init(commands: [Entry]? = nil, timeoutSeconds: Int? = nil, autoSend: Bool? = nil,
                headlessAutoSend: Bool? = nil, maxAutoRounds: Int? = nil, lockWaitSeconds: Int? = nil,
                narrow: [NarrowEntry]? = nil) {
        self.commands = commands
        self.timeoutSeconds = timeoutSeconds
        self.autoSend = autoSend
        self.headlessAutoSend = headlessAutoSend
        self.maxAutoRounds = maxAutoRounds
        self.lockWaitSeconds = lockWaitSeconds
        self.narrow = narrow
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        /// Inside config.toml a decimal is read without its fraction, like
        /// `Config`'s other keys. Decoded on its own (verify.toml, cortlandd),
        /// it's the wrong type.
        func integer(_ key: CodingKeys) -> Int? {
            if decoder.codingPath.isEmpty { return try? container.decode(Int.self, forKey: key) }
            return container.configValue(Int.self, forKey: key)
        }
        // Present but not a list: set, and empty (nothing runs).
        if container.contains(.commands) {
            commands = container.configSection([Entry].self, forKey: .commands, expected: "an array") ?? []
        }
        timeoutSeconds = integer(.timeoutSeconds)
        lockWaitSeconds = integer(.lockWaitSeconds)
        if container.contains(.narrow) {
            narrow = container.configSection([NarrowEntry].self, forKey: .narrow, expected: "an array") ?? []
        }
        autoSend = container.configValue(Bool.self, forKey: .autoSend)
        headlessAutoSend = container.configValue(Bool.self, forKey: .headlessAutoSend)
        maxAutoRounds = integer(.maxAutoRounds)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(commands?.filter { $0 != .invalid }, forKey: .commands)
        try container.encodeIfPresent(timeoutSeconds, forKey: .timeoutSeconds)
        try container.encodeIfPresent(lockWaitSeconds, forKey: .lockWaitSeconds)
        try container.encodeIfPresent(narrow, forKey: .narrow)
        try container.encodeIfPresent(autoSend, forKey: .autoSend)
        try container.encodeIfPresent(headlessAutoSend, forKey: .headlessAutoSend)
        try container.encodeIfPresent(maxAutoRounds, forKey: .maxAutoRounds)
    }
}

public enum Verify {
    public struct Command: Equatable, Sendable {
        public var name: String
        public var command: String
        /// The format failing tests are read in ("qtest"); empty: none.
        public var tests: String
        /// Runs one failing test alone (CORTLAND_REPLAY_TEST); empty: no replay.
        public var replay: String

        public init(name: String, command: String, tests: String = "", replay: String = "") {
            self.name = name
            self.command = command
            self.tests = tests
            self.replay = replay
        }
    }

    /// One `narrow` entry: a change wholly inside `paths` is covered by `check`.
    public struct NarrowRule: Equatable, Sendable {
        /// The check's, as a command is named (its file name by default).
        public var name: String
        /// Folders from the repository's root, each ending in "/".
        public var paths: [String]
        /// An executable file of the repository, from its root.
        public var check: String

        public init(name: String, paths: [String], check: String) {
            self.name = name
            self.paths = paths
            self.check = check
        }

        public var command: Command { Command(name: name, command: "./" + check) }
    }

    public struct Settings: Equatable, Sendable {
        public var commands: [Command] = []
        /// From the repository's verify.toml, never config.toml.
        public var narrow: [NarrowRule] = []
        public var timeoutSeconds = Verify.defaultTimeoutSeconds
        /// How long a command may wait, in all, for a lock it says it waits
        /// on (CORTLAND_LOCK_FD): that time doesn't count against timeoutSeconds.
        public var lockWaitSeconds = Verify.defaultLockWaitSeconds
        /// Panes: hand failures to the agent without asking.
        public var autoSend = false
        /// Headless workers, whose checks cortlandd runs (`auto_send` doesn't
        /// apply to them).
        public var headlessAutoSend = true
        public var maxAutoRounds = 2
        /// The source set `commands` (possibly empty).
        public var hasCommands = false

        public init() {}
    }

    public static let defaultTimeoutSeconds = 600
    public static let defaultLockWaitSeconds = 1800
    public static let tailLines = 200
    public static let promptLines = 150
    /// Output kept per command while it runs (the tail is cut from this).
    public static let maxOutputBytes = 512 * 1024

    // MARK: - Settings

    /// The commands list: strings and {name, run} tables; duplicate names get
    /// " 2", " 3". Entries that are neither, or are empty, are skipped.
    public static func parseCommands(_ entries: [VerifyConfig.Entry]) -> [Command] {
        var out: [Command] = []
        var seen: [String: Int] = [:]
        for entry in entries {
            var command = ""
            var name = ""
            var tests = ""
            var replay = ""
            switch entry {
            case .command(let text):
                command = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .named(let given, let run, let format, let replayCommand):
                command = run.trimmingCharacters(in: .whitespacesAndNewlines)
                name = (given ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                tests = (format ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                replay = (replayCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            case .invalid:
                continue
            }
            if command.isEmpty { continue }
            if name.isEmpty { name = firstWord(command) }
            // A path as the first word names it by the file: ./scripts/check.sh is check.sh.
            if name.contains("/") { name = String(name.split(separator: "/", omittingEmptySubsequences: false).last ?? "") }
            let n = (seen[name] ?? 0) + 1
            seen[name] = n
            if n > 1 { name += " \(n)" }
            out.append(Command(name: name, command: command, tests: tests, replay: replay))
        }
        return out
    }

    /// The `narrow` list. An entry that isn't {paths, check} in plain relative
    /// paths (no "..", globs or shell characters) is left out, so it narrows nothing.
    public static func parseNarrow(_ entries: [VerifyConfig.NarrowEntry]) -> [NarrowRule] {
        // Plain names only: the check goes into a command line as it is, and
        // a path is compared with git's, not matched.
        func plain(_ part: Substring) -> Bool {
            guard let first = part.unicodeScalars.first else { return false }
            func allowed(_ c: Unicode.Scalar, extra: String) -> Bool {
                c.isASCII && (CharacterSet.alphanumerics.contains(c) || c == "_" || extra.unicodeScalars.contains(c))
            }
            return allowed(first, extra: "") && part.unicodeScalars.allSatisfy { allowed($0, extra: ".+-") }
        }
        func valid(_ path: String) -> Bool {
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy(plain)
        }
        var out: [NarrowRule] = []
        for entry in entries {
            let check = entry.check ?? ""
            var name = (entry.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { name = String(check.split(separator: "/", omittingEmptySubsequences: false).last ?? "") }
            var ok = valid(check)
            var paths: [String] = []
            for raw in entry.paths ?? [] {
                var path = raw
                if path.hasSuffix("/") { path.removeLast() }
                ok = ok && valid(path)
                paths.append(path + "/")
            }
            if ok && !paths.isEmpty { out.append(NarrowRule(name: name, paths: paths, check: check)) }
        }
        return out
    }

    private static func firstWord(_ text: String) -> String {
        String(text.split(whereSeparator: { $0.isWhitespace }).first ?? "")
    }

    /// Settings from a `[verify]` table (or a verify.toml's top level).
    public static func settings(from table: VerifyConfig) -> Settings {
        var s = Settings()
        if let commands = table.commands {
            s.hasCommands = true
            s.commands = parseCommands(commands)
        }
        if let t = table.timeoutSeconds, t > 0 { s.timeoutSeconds = min(t, 24 * 3600) }
        if let w = table.lockWaitSeconds, w > 0 { s.lockWaitSeconds = min(w, 24 * 3600) }
        if let a = table.autoSend { s.autoSend = a }
        if let a = table.headlessAutoSend { s.headlessAutoSend = a }
        if let r = table.maxAutoRounds, r >= 0 { s.maxAutoRounds = min(r, 20) }
        return s
    }

    /// The repository's verify settings beat the global ones key by key; its
    /// commands replace the global list.
    public static func merge(global: Settings, repo: Settings, repoTable: VerifyConfig) -> Settings {
        var s = global
        s.narrow = repo.narrow
        if repo.hasCommands {
            s.commands = repo.commands
            s.hasCommands = true
        }
        if repoTable.timeoutSeconds != nil { s.timeoutSeconds = repo.timeoutSeconds }
        if repoTable.lockWaitSeconds != nil { s.lockWaitSeconds = repo.lockWaitSeconds }
        if repoTable.autoSend != nil { s.autoSend = repo.autoSend }
        if repoTable.headlessAutoSend != nil { s.headlessAutoSend = repo.headlessAutoSend }
        if repoTable.maxAutoRounds != nil { s.maxAutoRounds = repo.maxAutoRounds }
        return s
    }

    // MARK: - The repository's file

    /// `.cortland/verify.toml` under a root.
    public struct RepoFile: Sendable {
        public var exists = false
        public var content = Data()
        /// sha256 of content, hex.
        public var hash = ""
        /// A parse error; nothing from the file is used then.
        public var error = ""
        /// The [verify] table, or the top level.
        public var table = VerifyConfig()
        public var settings = Settings()
        /// `[proof]`: which changed files call for a full proof card, and how
        /// Cortland runs a proof's commands and starts its site (CortlandProof).
        public var proof = Proof.Config()

        public init() {}
    }

    /// config.toml, whose [verify] table holds the person's own checks.
    public static let globalConfigPath = NSString(string: "~/.config/cortland/config.toml").expandingTildeInPath

    public static func repoFilePath(_ root: String) -> String {
        (root as NSString).appendingPathComponent(".cortland/verify.toml")
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func parseRepoFile(_ content: Data) -> RepoFile {
        var f = RepoFile()
        f.exists = true
        f.content = content
        f.hash = sha256(content)
        guard let text = String(data: content, encoding: .utf8) else {
            f.error = "not UTF-8 text"
            return f
        }
        let top: TOMLTable
        do {
            top = try TOMLTable(string: text)
        } catch let error as TOMLParseError {
            f.error = "line \(error.source.begin.line): \(error.description)"
            return f
        } catch {
            f.error = "\(error)"
            return f
        }
        let source = top["verify"]?.table ?? top
        f.table = (try? TOMLDecoder().decode(VerifyConfig.self, from: source)) ?? VerifyConfig()
        f.settings = settings(from: f.table)
        f.settings.narrow = parseNarrow(f.table.narrow ?? [])
        if let proof = top["proof"]?.table { f.proof = Proof.configFrom(plainTable(proof)) }
        return f
    }

    /// A TOML table as Swift values (String, Int, Double, Bool, [Any]), for
    /// Proof.configFrom.
    static func plainTable(_ table: TOMLTable) -> [String: Any] {
        func plain(_ v: TOMLValueConvertible) -> Any? {
            if let s = v.string { return s }
            if let b = v.bool { return b }
            if let i = v.int { return i }
            if let d = v.double { return d }
            if let a = v.array { return a.compactMap { plain($0) } }
            return nil
        }
        var out: [String: Any] = [:]
        for (key, value) in table { if let p = plain(value) { out[key] = p } }
        return out
    }

    /// The `[proof]` settings a checkout uses: its verify.toml's, or the main
    /// checkout's for a worktree without one; the defaults when there's none
    /// or it doesn't parse.
    public static func proofConfig(_ root: String) -> Proof.Config {
        guard !root.isEmpty else { return Proof.Config() }
        let f = readRepoFile(repoFileRoot(root, repository: mainRepository(root)))
        return f.error.isEmpty ? f.proof : Proof.Config()
    }

    public static func readRepoFile(_ root: String) -> RepoFile {
        guard !root.isEmpty, let handle = FileHandle(forReadingAtPath: repoFilePath(root)) else { return RepoFile() }
        defer { try? handle.close() }
        // A verify.toml is a few lines; anything huge isn't one.
        let data = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
        return parseRepoFile(data)
    }

    public static func cleanPath(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        var p = (path as NSString).standardizingPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// The main repository a worktree belongs to (its .git file's gitdir, up
    /// to the `.git` directory's parent); the root itself otherwise.
    public static func mainRepository(_ root: String) -> String {
        let clean = cleanPath(root)
        let dotGit = (root as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory), !isDirectory.boolValue,
              let text = try? String(contentsOfFile: dotGit, encoding: .utf8) else { return clean }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        guard line.hasPrefix("gitdir:") else { return clean }
        var gitdir = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        if !gitdir.hasPrefix("/") { gitdir = (root as NSString).appendingPathComponent(gitdir) }
        gitdir = cleanPath(gitdir)
        // <main>/.git/worktrees/<name>
        guard let at = gitdir.range(of: "/.git/worktrees/", options: .backwards) else { return clean }
        return String(gitdir[..<at.lowerBound])
    }

    /// The checkout whose `.cortland/verify.toml` `root` uses: its own, or the
    /// main checkout's (`repository`) for a worktree without one (an ignored
    /// `.cortland` isn't checked out into a new worktree). A dangling symlink
    /// still counts as the worktree's own.
    public static func repoFileRoot(_ root: String, repository: String) -> String {
        let ownPath = repoFilePath(root)
        let ownExists = FileManager.default.fileExists(atPath: ownPath)
        // attributesOfItem does not follow symlinks, so a dangling symlink succeeds here.
        let ownIsSymlink = ((try? FileManager.default.attributesOfItem(atPath: ownPath))?[.type] as? FileAttributeType) == .typeSymbolicLink
        if ownExists || ownIsSymlink || !FileManager.default.fileExists(atPath: repoFilePath(repository)) {
            return root
        }
        return repository
    }

    // MARK: - Provenance

    /// Where a repository's verify.toml content came from.
    ///
    /// Only a file that arrived from somewhere else is asked about. One made
    /// on this machine is trusted without asking: not tracked by git
    /// (untracked or ignored), tracked with uncommitted edits (the
    /// working-tree content is local), or tracked with its latest commit on
    /// no remote-tracking ref and made here by `git commit` (a reflog says
    /// so). Asked: its latest commit is on a remote ref, so it came with a
    /// clone, pull or fetch; or no reflog shows it committed here (fetched
    /// or pulled straight onto a local branch, or git can't say).
    /// Commit authors aren't consulted (anyone can write any name in one).
    public struct Provenance: Equatable, Sendable {
        /// Came from a remote: ask.
        public var fetched = false
        /// Where from, for the dialog ("github.com/o/r"); may be empty.
        public var remote = ""
        /// "no git", "untracked", "modified", "local commit", "remote commit",
        /// "not committed here", "unknown"
        public var why = ""

        public init(fetched: Bool = false, remote: String = "", why: String = "") {
            self.fetched = fetched
            self.remote = remote
            self.why = why
        }
    }

    /// A remote URL as host/owner/repo (scp-like, ssh:// and https:// forms);
    /// a local path as itself.
    public static func describeRemote(_ urlIn: String) -> String {
        let url = urlIn.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty { return "" }
        var host = ""
        var path = ""
        if url.contains("://") {
            guard let u = URLComponents(string: url) else { return url }
            if u.scheme == "file" { return cleanPath(u.path) }
            host = u.host ?? ""
            path = u.path
        } else {
            // scp-like: [user@]host:path, where the colon comes before any slash.
            let colon = url.firstIndex(of: ":")
            let slash = url.firstIndex(of: "/")
            if let colon, colon > url.startIndex, slash == nil || colon < slash! {
                host = String(url[..<colon].split(separator: "@", omittingEmptySubsequences: false).last ?? "")
                path = String(url[url.index(after: colon)...])
            } else {
                return cleanPath(url)  // a local path
            }
        }
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        if host.isEmpty { return path }
        return path.isEmpty ? host : host + "/" + path
    }

    public static func provenance(_ root: String, runner: ProcessRunning = ProcessRunner.shared) -> Provenance {
        var out = Provenance()
        // Each step's git runs at once here, so `done` has been called on return.
        provenance(root, git: { args, next in
            next(try? runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["-C", root] + args,
                currentDirectoryURL: URL(fileURLWithPath: root),
                environment: ["GIT_OPTIONAL_LOCKS": "0"],
                timeout: 5
            ))
        }, done: { out = $0 })
        return out
    }

    /// Runs one git command (`git -C root <args>`, GIT_OPTIONAL_LOCKS=0, a
    /// few seconds at most) and calls back with its result, nil when it
    /// couldn't run.
    public typealias GitStep = (_ args: [String], _ next: @escaping (ProcessResult?) -> Void) -> Void

    /// `provenance`, one git command at a time: cortlandd runs them on its
    /// event loop, the window on a background queue. `done` gets the answer.
    public static func provenance(_ root: String, git: @escaping GitStep, done: @escaping (Provenance) -> Void) {
        let rel = ".cortland/verify.toml"
        // When git can't tell, ask: never trust by accident.
        let unsure = { done(Provenance(fetched: true, why: "unknown")) }
        git(["rev-parse", "--is-inside-work-tree"]) { inside in
            guard let inside else { return unsure() }
            // Not a repository: nothing was fetched.
            if inside.terminationStatus == 128 { return done(Provenance(why: "no git")) }
            guard inside.succeeded else { return unsure() }
            // Not tracked (untracked or ignored): made on this machine.
            git(["ls-files", "--error-unmatch", "--", rel]) { tracked in
                guard let tracked else { return unsure() }
                if tracked.terminationStatus == 1 { return done(Provenance(why: "untracked")) }
                guard tracked.succeeded else { return unsure() }
                // Tracked with edits not committed (in the index or the working
                // tree): what's there now was written here.
                git(["diff", "--quiet", "HEAD", "--", rel]) { diff in
                    guard let diff else { return unsure() }
                    if diff.terminationStatus == 1 { return done(Provenance(why: "modified")) }
                    if diff.terminationStatus != 0 {
                        // No HEAD yet: staged in a new repository.
                        return git(["rev-parse", "--verify", "--quiet", "HEAD"]) { head in
                            if let head, head.terminationStatus == 1 { return done(Provenance(why: "modified")) }
                            unsure()
                        }
                    }
                    git(["log", "-1", "--format=%H", "--", rel]) { log in
                        guard let log, log.succeeded else { return unsure() }
                        let commit = log.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                        if commit.isEmpty { return unsure() }
                        // On a remote-tracking ref: it came with a clone, pull or fetch.
                        git(["for-each-ref", "--contains", commit, "--format=%(refname)", "refs/remotes"]) { refs in
                            guard let refs, refs.succeeded else { return unsure() }
                            let names = refs.stdout.split(whereSeparator: \.isNewline).map(String.init)
                            // On no remote-tracking ref proves nothing: `git fetch
                            // <url> pull/N/head:pr` and `git pull <url>` put a
                            // commit straight on a local branch. Trusted only when
                            // a reflog shows it was made here.
                            if names.isEmpty {
                                return git(["reflog", "show", "--all", "--format=%H %gs"]) { reflog in
                                    guard let reflog, reflog.succeeded else { return unsure() }
                                    done(madeHere(commit, reflog: reflog.stdout)
                                        ? Provenance(why: "local commit")
                                        : Provenance(fetched: true, why: "not committed here"))
                                }
                            }
                            // refs/remotes/<remote>/<branch>: the remote's URL, preferring origin.
                            func remoteName(_ ref: String) -> String {
                                let parts = ref.split(separator: "/", omittingEmptySubsequences: false)
                                return parts.count > 2 ? String(parts[2]) : ""
                            }
                            var remote = remoteName(names[0])
                            if names.contains(where: { remoteName($0) == "origin" }) { remote = "origin" }
                            git(["remote", "get-url", remote]) { url in
                                var p = Provenance(fetched: true, why: "remote commit")
                                if let url, url.succeeded { p.remote = describeRemote(url.stdout) }
                                done(p)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Whether `reflog` (`git reflog show --all --format="%H %gs"`) shows
    /// `commit` made by `git commit` here: a plain commit, an amend, or the
    /// first commit. A fetch, pull, clone, cherry-pick or rebase doesn't count.
    public static func madeHere(_ commit: String, reflog: String) -> Bool {
        let prefix = commit + " "
        return reflog.split(whereSeparator: \.isNewline).contains { line in
            guard line.hasPrefix(prefix) else { return false }
            let subject = line.dropFirst(prefix.count)
            return subject.hasPrefix("commit: ") || subject.hasPrefix("commit (amend): ")
                || subject.hasPrefix("commit (initial): ")
        }
    }

    // MARK: - Trust

    /// The answers about verify.toml content, by main repository: one per
    /// repository (a new answer replaces the old one), for that content's hash.
    public struct TrustStore: Sendable {
        public enum Answer: Equatable, Sendable { case none, allowed, denied }

        public let path: String

        /// Empty: ~/.config/cortland/verify-trust.json.
        public init(path: String = "") {
            self.path = path.isEmpty ? Self.defaultPath : path
        }

        public static var defaultPath: String {
            (NSHomeDirectory() as NSString).appendingPathComponent(".config/cortland/verify-trust.json")
        }

        /// {repository: {"allowed": hash} | {"denied": hash}}; a plain string
        /// is an allowed hash (the Linux app's first format).
        private func load() -> [String: [String: String]] {
            guard let data = FileManager.default.contents(atPath: path),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
            var out: [String: [String: String]] = [:]
            for (key, value) in object {
                if let hash = value as? String {
                    out[key] = ["allowed": hash]
                } else if let table = value as? [String: Any] {
                    out[key] = table.compactMapValues { $0 as? String }
                }
            }
            return out
        }

        public func answer(repository: String, hash: String) -> Answer {
            guard !repository.isEmpty, !hash.isEmpty else { return .none }
            let m = load()[Verify.cleanPath(repository)] ?? [:]
            if m["allowed"] == hash { return .allowed }
            if m["denied"] == hash { return .denied }
            return .none
        }

        public func isAllowed(repository: String, hash: String) -> Bool {
            answer(repository: repository, hash: hash) == .allowed
        }

        /// Records the answer; the error says why it couldn't be written.
        public func allow(repository: String, hash: String) throws { try record(repository, hash, key: "allowed") }
        public func deny(repository: String, hash: String) throws { try record(repository, hash, key: "denied") }

        public struct SaveError: Error, CustomStringConvertible { public let description: String }

        private func record(_ repository: String, _ hash: String, key: String) throws {
            guard !repository.isEmpty, !hash.isEmpty else { throw SaveError(description: "nothing to record") }
            var all = load()
            all[Verify.cleanPath(repository)] = [key: hash]
            let directory = (path as NSString).deletingLastPathComponent
            do {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            } catch {
                throw SaveError(description: "couldn't create the folder \(directory)")
            }
            do {
                let data = try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys])
                try AtomicFile.replace(URL(fileURLWithPath: path), with: data, permissions: 0o600)
            } catch {
                throw SaveError(description: "couldn't write \(path): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Output

    /// Terminal output made readable: ANSI/OSC escapes and control
    /// characters other than tab and newline removed.
    public static func stripAnsi(_ text: String) -> String {
        // CSI (colours, cursor moves), OSC (titles, hyperlinks) ended by BEL
        // or ST, charset selection, other two-character escapes, then any
        // control character left but tab and newline.
        let patterns = [
            "\u{1b}\\[[0-?]*[ -/]*[@-~]",
            "\u{1b}\\][^\u{07}\u{1b}]*(?:\u{07}|\u{1b}\\\\)?",
            "\u{1b}[()*+][0-9A-Za-z]",
            "\u{1b}[@-Z\\\\-_=>78]?",
            "[\\x00-\\x08\\x0b\\x0c\\x0e-\\x1f\\x7f]",
        ]
        var s = text
        for pattern in patterns {
            s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return s
    }

    /// UTF-8, escapes removed, a line rewritten with \r keeps its last
    /// version, the last `maxLines` lines with blank lines at either end dropped.
    public static func tidyOutput(_ raw: Data, maxLines: Int = Verify.tailLines) -> String {
        let text = String(decoding: raw, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        var out: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var kept = String(line)
            if kept.contains("\r") {
                // A progress line rewritten in place: what was last drawn.
                let parts = kept.split(separator: "\r", omittingEmptySubsequences: false).map(String.init)
                kept = parts.last(where: { !stripAnsi($0).trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
            }
            kept = stripAnsi(kept)
            while kept.hasSuffix(" ") || kept.hasSuffix("\t") { kept.removeLast() }
            out.append(kept)
        }
        while out.last?.isEmpty == true { out.removeLast() }
        while out.first?.isEmpty == true { out.removeFirst() }
        if maxLines > 0 && out.count > maxLines { out = Array(out.suffix(maxLines)) }
        return out.joined(separator: "\n")
    }

    /// A check that passed without running anything, because nothing it covers
    /// has changed since it last passed, says so with this as the last line it
    /// prints. Last, so that a check which goes on to run something after such
    /// a step isn't taken for one.
    public static let unchangedMarker = "cortland-check: unchanged since last pass"

    /// Whether `output` (tidied) ends with that line, blank lines aside.
    static func saysUnchanged(_ output: String) -> Bool {
        output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last?
            .trimmingCharacters(in: .whitespaces) == unchangedMarker
    }

    // MARK: - Results

    /// timedOut: it ran past timeoutSeconds (time it spent waiting for a
    /// lock not counted). waitTimedOut: it waited for a lock past
    /// lockWaitSeconds and was stopped: a busy checkout, not something in the
    /// change to fix.
    public enum State: String, Sendable {
        case queued, running, passed, failed
        case timedOut
        case cancelled
        case waitTimedOut

        /// Didn't pass: failed, timed out, or gave up waiting for a lock.
        public var isFailure: Bool { isRepairable || self == .waitTimedOut }
        /// Says something about the code: failed or ran too long. Waiting too
        /// long for a lock doesn't, so it isn't handed to an agent to fix.
        public var isRepairable: Bool { self == .failed || self == .timedOut }
        public var isSettled: Bool { self != .queued && self != .running }
        /// As cortland-ctl verify prints it: timed_out, wait_timed_out, ...
        public var jsonName: String {
            switch self {
            case .timedOut: return "timed_out"
            case .waitTimedOut: return "wait_timed_out"
            default: return rawValue
            }
        }
    }

    public struct CheckResult: Equatable, Sendable {
        public var name: String
        public var command: String
        public var state: State = .queued
        public var exitCode = -1
        /// From start to end, waits included.
        public var durationMs = 0
        public var outputTail = ""
        /// Of durationMs, how long it waited for a lock.
        public var lockWaitMs = 0
        /// The lock it waited for last ("build/.lock").
        public var lockName = ""
        /// Running, and waiting for lockName now.
        public var waiting = false
        /// How it ended, when that needs saying (`endReason`).
        public var reason = ""
        /// It passed, and said it had nothing to run (`unchangedMarker`).
        public var unchanged = false
        /// Failing tests read from its output (Command.tests); safe
        /// identifiers only.
        public var tests: [String] = []
        /// It failed, and a tool in it couldn't start its own sandbox
        /// (`Queue.nestedSandboxReason`): whether or not that output was kept.
        public var nestedSandbox = false
        /// The replay of one failing test (Command.replay): the test, and how
        /// it ended (queued: none ran; running: running now).
        public var replayTest = ""
        public var replayState: State = .queued
        public var replayExitCode = -1
        public var replayDurationMs = 0
        public var replayTail = ""
        /// Why it failed and wasn't replayed (`replayUnavailable`).
        public var replayNote = ""

        public init(name: String, command: String, state: State = .queued, exitCode: Int = -1, durationMs: Int = 0,
                    outputTail: String = "") {
            self.name = name
            self.command = command
            self.state = state
            self.exitCode = exitCode
            self.durationMs = durationMs
            self.outputTail = outputTail
        }
    }

    /// The prompt that hands failures to an agent: each failed or timed-out
    /// command with its exit code and the tail of its output, at most
    /// `maxLines` lines of output across all of them. Empty when none failed.
    public static func failurePrompt(_ checks: [CheckResult], timeoutSeconds: Int, maxLines: Int = Verify.promptLines) -> String {
        // A wait for a lock that gave up, and a suspected intermittent
        // failure, aren't the agent's to fix.
        let failed = checks.filter { repairable($0) }
        if failed.isEmpty { return "" }
        let each = max(1, maxLines / failed.count)
        var p: [String] = [
            failed.count == 1
                ? "This project's check failed after your changes. Please fix it:"
                : "\(failed.count) of this project's checks failed after your changes. Please fix them:"
        ]
        for c in failed {
            p.append("")
            let how = c.state == .timedOut ? "timed out after \(timeoutSeconds) s" : "exit code \(c.exitCode)"
            p.append("\(c.name): `\(c.command)` (\(how))")
            var lines = c.outputTail.isEmpty ? [] : c.outputTail.components(separatedBy: "\n")
            let cut = lines.count > each
            if cut { lines = Array(lines.suffix(each)) }
            if lines.isEmpty {
                p.append("(no output)")
                continue
            }
            p.append(cut ? "Last \(each) lines of its output:" : "Its output:")
            p.append("```")
            p.append(contentsOf: lines)
            p.append("```")
        }
        p.append("")
        p.append("Run the failing commands yourself to check your fix.")
        return p.joined(separator: "\n")
    }

    /// Whether a run whose checks failed is handed to the agent on its own,
    /// given how many consecutive automatic rounds that agent has had.
    public static func shouldAutoSend(_ s: Settings, roundsSoFar: Int) -> Bool {
        s.autoSend && roundsSoFar < s.maxAutoRounds
    }

    // MARK: - Reusing a passing run

    /// The last run in a checkout, when all of its checks passed: the
    /// commands it ran, the working tree as it began (`treeFingerprint`),
    /// and its results. A run of the same commands on the same tree would
    /// test the same files, so it isn't run again: this is its answer.
    public struct PassedRun: Equatable, Sendable {
        public var tree: String
        public var commands: [Command]
        public var checks: [CheckResult]
        /// What it ran on and with (`Evidence`).
        public var evidence: Evidence

        /// The record of a finished run, nil unless every check passed, its
        /// tree is known, and its files didn't change while it ran.
        public init?(tree: String?, commands: [Command], checks: [CheckResult], evidence: Evidence = Evidence()) {
            guard let tree, !tree.isEmpty, !checks.isEmpty, checks.allSatisfy({ $0.state == .passed }),
                  !evidence.inputsChanged else {
                return nil
            }
            self.tree = tree
            self.commands = commands
            self.checks = checks
            self.evidence = evidence
        }

        /// Whether a run of `commands` on `tree` would test what this one
        /// did: the same files, commands and limits (`config`), environment
        /// and commit.
        public func covers(commands other: [Command], tree now: String?, evidence e: Evidence? = nil) -> Bool {
            guard let now, !now.isEmpty, now == tree, other == commands else { return false }
            guard let e else { return true }
            return e.config == evidence.config && e.environment == evidence.environment && e.revision == evidence.revision
        }
    }

    /// Runs `git -C root <args>` with `environment` added to git's own (and
    /// GIT_OPTIONAL_LOCKS=0), and calls back with its result, nil when it
    /// couldn't run.
    public typealias GitEnvStep = (_ args: [String], _ environment: [String: String],
                                   _ next: @escaping (ProcessResult?) -> Void) -> Void

    /// The working tree of `root` as a tree id: every file but ignored ones,
    /// staged into a copy of the index (so the real one is never touched or
    /// locked) and written. Two trees differ only if files differ. nil when
    /// git can't tell (not a repository, or it failed). One git command at a
    /// time: cortlandd runs them on its event loop, the window on a
    /// background queue.
    public static func treeFingerprint(_ root: String, git gitStep: @escaping GitEnvStep, done: @escaping (String?) -> Void) {
        // core.fsmonitor names a program git runs: never one a repository's
        // config chose (as Linux's git::runGit).
        let git: GitEnvStep = { args, env, next in gitStep(["-c", "core.fsmonitor=false"] + args, env, next) }
        git(["rev-parse", "--git-path", "index"], [:]) { located in
            guard let located, located.succeeded else { return done(nil) }
            var index = located.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !index.hasPrefix("/") { index = (root as NSString).appendingPathComponent(index) }
            let copy = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("cortland-tree-\(UUID().uuidString.prefix(12)).index")
            // A new repository has none yet: git starts an empty one.
            try? FileManager.default.copyItem(atPath: index, toPath: copy)
            let env = ["GIT_INDEX_FILE": copy]
            let finish = { (tree: String?) in
                try? FileManager.default.removeItem(atPath: copy)
                done(tree)
            }
            // The copy keeps skip-worktree and assume-unchanged bits, and
            // `add -A` skips those entries, so an edit to one wouldn't change
            // the tree. Clear them in the copy only.
            git(["ls-files", "-v", "-z"], env) { listed in
                guard let listed, listed.succeeded else { return finish(nil) }
                let flagged = skipOrAssumeUnchangedPaths(listed.stdout)
                // update-index applies only the first of these flags per call,
                // so each runs on its own; a path without that bit is left as it is.
                var clears: [[String]] = []
                for flag in ["--no-skip-worktree", "--no-assume-unchanged"] {
                    for start in stride(from: 0, to: flagged.count, by: 300) {
                        clears.append(["update-index", flag, "--"] + flagged[start..<min(start + 300, flagged.count)])
                    }
                }
                func clear(_ remaining: ArraySlice<[String]>) {
                    guard let args = remaining.first else {
                        git(["add", "-A", "--", "."], env) { added in
                            guard let added, added.succeeded else { return finish(nil) }
                            git(["write-tree"], env) { written in
                                let tree = written?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                finish(written?.succeeded == true && !tree.isEmpty ? tree : nil)
                            }
                        }
                        return
                    }
                    git(args, env) { done in
                        guard let done, done.succeeded else { return finish(nil) }
                        clear(remaining.dropFirst())
                    }
                }
                clear(clears[...])
            }
        }
    }

    /// Paths from `git ls-files -v -z` output marked skip-worktree (`S`/`s`)
    /// or assume-unchanged (a lowercase tag).
    static func skipOrAssumeUnchangedPaths(_ lsFilesOutput: String) -> [String] {
        lsFilesOutput.split(separator: "\0").compactMap { entry in
            guard entry.count > 2, let tag = entry.first else { return nil }
            guard tag.isLowercase || tag == "S" else { return nil }
            return String(entry.dropFirst(2))
        }
    }

    /// `treeFingerprint`, each git command run in turn here; blocks, so
    /// never on the main thread.
    public static func treeFingerprint(_ root: String, runner: ProcessRunning = ProcessRunner.shared) -> String? {
        var out: String?
        // Each step's git runs at once here, so `done` has been called on return.
        treeFingerprint(root, git: { args, env, next in
            next(try? runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["-C", root] + args,
                currentDirectoryURL: URL(fileURLWithPath: root),
                environment: env.merging(["GIT_OPTIONAL_LOCKS": "0"]) { a, _ in a },
                timeout: 60
            ))
        }, done: { out = $0 })
        return out
    }
}
