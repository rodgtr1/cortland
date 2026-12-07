import Foundation
import CryptoKit
import TOMLKit

// Per-project checks: after an agent turn that changed files, Cortland runs
// the project's test and lint commands in the repository (or worktree) and
// shows the results in the changes pane, the Changes panel and the Agents panel,
// where failures can go back to the agent.
//
// Where the commands come from:
//   - config.toml `[verify]`: commands, timeout_seconds, auto_send,
//     max_auto_rounds. These are the person's own and run without asking.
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

/// The `[verify]` table as written: config.toml's section, or a repository's
/// verify.toml. A key left out is nil, so a repository's file overrides only
/// what it sets. Decoding never fails over a wrong type: that key reads as
/// unset, so a typo here can't make the whole config.toml unreadable.
nonisolated public struct VerifyConfig: Codable, Sendable, Equatable {
    /// One `commands` entry: a shell string, or `{ name, run }`.
    public enum Entry: Codable, Sendable, Equatable {
        case command(String)
        case named(name: String?, run: String)
        /// Neither shape; skipped.
        case invalid

        private enum Keys: String, CodingKey { case name, run }

        public init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(), let text = try? single.decode(String.self) {
                self = .command(text)
                return
            }
            if let table = try? decoder.container(keyedBy: Keys.self),
               let run = (try? table.decodeIfPresent(String.self, forKey: .run)) ?? nil {
                let name = (try? table.decodeIfPresent(String.self, forKey: .name)) ?? nil
                self = .named(name: name, run: run)
                return
            }
            self = .invalid
        }

        public func encode(to encoder: Encoder) throws {
            switch self {
            case .command(let text):
                var single = encoder.singleValueContainer()
                try single.encode(text)
            case .named(let name, let run):
                var table = encoder.container(keyedBy: Keys.self)
                try table.encodeIfPresent(name, forKey: .name)
                try table.encode(run, forKey: .run)
            case .invalid:
                var single = encoder.singleValueContainer()
                try single.encode("")
            }
        }
    }

    public var commands: [Entry]?
    public var timeoutSeconds: Int?
    public var autoSend: Bool?
    public var maxAutoRounds: Int?

    enum CodingKeys: String, CodingKey {
        case commands
        case timeoutSeconds = "timeout_seconds"
        case autoSend = "auto_send"
        case maxAutoRounds = "max_auto_rounds"
    }

    public init(commands: [Entry]? = nil, timeoutSeconds: Int? = nil, autoSend: Bool? = nil, maxAutoRounds: Int? = nil) {
        self.commands = commands
        self.timeoutSeconds = timeoutSeconds
        self.autoSend = autoSend
        self.maxAutoRounds = maxAutoRounds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Present but not a list: set, and empty (nothing runs).
        if container.contains(.commands) {
            commands = (try? container.decode([Entry].self, forKey: .commands)) ?? []
        }
        timeoutSeconds = (try? container.decodeIfPresent(Int.self, forKey: .timeoutSeconds)) ?? nil
        autoSend = (try? container.decodeIfPresent(Bool.self, forKey: .autoSend)) ?? nil
        maxAutoRounds = (try? container.decodeIfPresent(Int.self, forKey: .maxAutoRounds)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(commands?.filter { $0 != .invalid }, forKey: .commands)
        try container.encodeIfPresent(timeoutSeconds, forKey: .timeoutSeconds)
        try container.encodeIfPresent(autoSend, forKey: .autoSend)
        try container.encodeIfPresent(maxAutoRounds, forKey: .maxAutoRounds)
    }
}

nonisolated enum Verify {
    struct Command: Equatable, Sendable {
        var name: String
        var command: String
    }

    struct Settings: Equatable, Sendable {
        var commands: [Command] = []
        var timeoutSeconds = Verify.defaultTimeoutSeconds
        var autoSend = false
        var maxAutoRounds = 2
        /// The source set `commands` (possibly empty).
        var hasCommands = false
    }

    static let defaultTimeoutSeconds = 600
    static let tailLines = 200
    static let promptLines = 150
    /// Output kept per command while it runs (the tail is cut from this).
    static let maxOutputBytes = 512 * 1024

    // MARK: - Settings

    /// The commands list: strings and {name, run} tables; duplicate names get
    /// " 2", " 3". Entries that are neither, or are empty, are skipped.
    static func parseCommands(_ entries: [VerifyConfig.Entry]) -> [Command] {
        var out: [Command] = []
        var seen: [String: Int] = [:]
        for entry in entries {
            var command = ""
            var name = ""
            switch entry {
            case .command(let text):
                command = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .named(let given, let run):
                command = run.trimmingCharacters(in: .whitespacesAndNewlines)
                name = (given ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
            out.append(Command(name: name, command: command))
        }
        return out
    }

    private static func firstWord(_ text: String) -> String {
        String(text.split(whereSeparator: { $0.isWhitespace }).first ?? "")
    }

    /// Settings from a `[verify]` table (or a verify.toml's top level).
    static func settings(from table: VerifyConfig) -> Settings {
        var s = Settings()
        if let commands = table.commands {
            s.hasCommands = true
            s.commands = parseCommands(commands)
        }
        if let t = table.timeoutSeconds, t > 0 { s.timeoutSeconds = min(t, 24 * 3600) }
        if let a = table.autoSend { s.autoSend = a }
        if let r = table.maxAutoRounds, r >= 0 { s.maxAutoRounds = min(r, 20) }
        return s
    }

    /// The repository's verify settings beat the global ones key by key; its
    /// commands replace the global list.
    static func merge(global: Settings, repo: Settings, repoTable: VerifyConfig) -> Settings {
        var s = global
        if repo.hasCommands {
            s.commands = repo.commands
            s.hasCommands = true
        }
        if repoTable.timeoutSeconds != nil { s.timeoutSeconds = repo.timeoutSeconds }
        if repoTable.autoSend != nil { s.autoSend = repo.autoSend }
        if repoTable.maxAutoRounds != nil { s.maxAutoRounds = repo.maxAutoRounds }
        return s
    }

    // MARK: - The repository's file

    /// `.cortland/verify.toml` under a root.
    struct RepoFile: Sendable {
        var exists = false
        var content = Data()
        /// sha256 of content, hex.
        var hash = ""
        /// A parse error; nothing from the file is used then.
        var error = ""
        /// The [verify] table, or the top level.
        var table = VerifyConfig()
        var settings = Settings()
    }

    /// config.toml, whose [verify] table holds the person's own checks.
    static let globalConfigPath = NSString(string: "~/.config/cortland/config.toml").expandingTildeInPath

    static func repoFilePath(_ root: String) -> String {
        (root as NSString).appendingPathComponent(".cortland/verify.toml")
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func parseRepoFile(_ content: Data) -> RepoFile {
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
        return f
    }

    static func readRepoFile(_ root: String) -> RepoFile {
        guard !root.isEmpty, let handle = FileHandle(forReadingAtPath: repoFilePath(root)) else { return RepoFile() }
        defer { try? handle.close() }
        // A verify.toml is a few lines; anything huge isn't one.
        let data = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
        return parseRepoFile(data)
    }

    static func cleanPath(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        var p = (path as NSString).standardizingPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// The main repository a worktree belongs to (its .git file's gitdir, up
    /// to the `.git` directory's parent); the root itself otherwise.
    static func mainRepository(_ root: String) -> String {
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
    static func repoFileRoot(_ root: String, repository: String) -> String {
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
    /// no remote-tracking ref (made here, not fetched). Asked: its latest
    /// commit is on a remote ref, so it came with a clone, pull or fetch.
    /// Commit authors aren't consulted (anyone can write any name in one).
    struct Provenance: Equatable, Sendable {
        /// Came from a remote: ask.
        var fetched = false
        /// Where from, for the dialog ("github.com/o/r"); may be empty.
        var remote = ""
        /// "no git", "untracked", "modified", "local commit", "remote commit", "unknown"
        var why = ""
    }

    /// A remote URL as host/owner/repo (scp-like, ssh:// and https:// forms);
    /// a local path as itself.
    static func describeRemote(_ urlIn: String) -> String {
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

    static func provenance(_ root: String, runner: ProcessRunning = ProcessRunner.shared) -> Provenance {
        var p = Provenance()
        let rel = ".cortland/verify.toml"
        func git(_ args: [String]) -> ProcessResult? {
            try? runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["-C", root] + args,
                currentDirectoryURL: URL(fileURLWithPath: root),
                environment: ["GIT_OPTIONAL_LOCKS": "0"],
                timeout: 5
            )
        }
        // When git can't tell, ask: never trust by accident.
        func unsure() -> Provenance {
            p.fetched = true
            p.why = "unknown"
            return p
        }

        guard let inside = git(["rev-parse", "--is-inside-work-tree"]) else { return unsure() }
        if inside.terminationStatus == 128 {
            p.why = "no git"  // not a repository: nothing was fetched
            return p
        }
        guard inside.succeeded else { return unsure() }
        // Not tracked (untracked or ignored): made on this machine.
        guard let tracked = git(["ls-files", "--error-unmatch", "--", rel]) else { return unsure() }
        if tracked.terminationStatus == 1 {
            p.why = "untracked"
            return p
        }
        guard tracked.succeeded else { return unsure() }
        // Tracked with edits not committed (in the index or the working tree):
        // what's there now was written here.
        guard let diff = git(["diff", "--quiet", "HEAD", "--", rel]) else { return unsure() }
        if diff.terminationStatus == 1 {
            p.why = "modified"
            return p
        }
        if diff.terminationStatus != 0 {
            // No HEAD yet: staged in a new repository.
            if let head = git(["rev-parse", "--verify", "--quiet", "HEAD"]), head.terminationStatus == 1 {
                p.why = "modified"
                return p
            }
            return unsure()
        }
        guard let log = git(["log", "-1", "--format=%H", "--", rel]), log.succeeded else { return unsure() }
        let commit = log.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if commit.isEmpty { return unsure() }
        // On a remote-tracking ref: it came with a clone, pull or fetch.
        guard let refs = git(["for-each-ref", "--contains", commit, "--format=%(refname)", "refs/remotes"]),
              refs.succeeded else { return unsure() }
        let names = refs.stdout.split(whereSeparator: \.isNewline).map(String.init)
        if names.isEmpty {
            p.why = "local commit"
            return p
        }
        p.fetched = true
        p.why = "remote commit"
        // refs/remotes/<remote>/<branch>: the remote's URL, preferring origin.
        func remoteName(_ ref: String) -> String {
            let parts = ref.split(separator: "/", omittingEmptySubsequences: false)
            return parts.count > 2 ? String(parts[2]) : ""
        }
        var remote = remoteName(names[0])
        if names.contains(where: { remoteName($0) == "origin" }) { remote = "origin" }
        if let url = git(["remote", "get-url", remote]), url.succeeded {
            p.remote = describeRemote(url.stdout)
        }
        return p
    }

    // MARK: - Trust

    /// The answers about verify.toml content, by main repository: one per
    /// repository (a new answer replaces the old one), for that content's hash.
    struct TrustStore: Sendable {
        enum Answer: Equatable, Sendable { case none, allowed, denied }

        let path: String

        /// Empty: ~/.config/cortland/verify-trust.json.
        init(path: String = "") {
            self.path = path.isEmpty ? Self.defaultPath : path
        }

        static var defaultPath: String {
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

        func answer(repository: String, hash: String) -> Answer {
            guard !repository.isEmpty, !hash.isEmpty else { return .none }
            let m = load()[Verify.cleanPath(repository)] ?? [:]
            if m["allowed"] == hash { return .allowed }
            if m["denied"] == hash { return .denied }
            return .none
        }

        func isAllowed(repository: String, hash: String) -> Bool {
            answer(repository: repository, hash: hash) == .allowed
        }

        /// Records the answer; the error says why it couldn't be written.
        func allow(repository: String, hash: String) throws { try record(repository, hash, key: "allowed") }
        func deny(repository: String, hash: String) throws { try record(repository, hash, key: "denied") }

        struct SaveError: Error, CustomStringConvertible { let description: String }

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
    static func stripAnsi(_ text: String) -> String {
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
    static func tidyOutput(_ raw: Data, maxLines: Int = Verify.tailLines) -> String {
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

    // MARK: - Results

    enum State: String, Sendable {
        case queued, running, passed, failed
        case timedOut
        case cancelled

        var isFailure: Bool { self == .failed || self == .timedOut }
        var isSettled: Bool { self != .queued && self != .running }
    }

    struct CheckResult: Equatable, Sendable {
        var name: String
        var command: String
        var state: State = .queued
        var exitCode = -1
        var durationMs = 0
        var outputTail = ""
    }

    /// The prompt that hands failures to an agent: each failed or timed-out
    /// command with its exit code and the tail of its output, at most
    /// `maxLines` lines of output across all of them. Empty when none failed.
    static func failurePrompt(_ checks: [CheckResult], timeoutSeconds: Int, maxLines: Int = Verify.promptLines) -> String {
        let failed = checks.filter { $0.state.isFailure }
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
    static func shouldAutoSend(_ s: Settings, roundsSoFar: Int) -> Bool {
        s.autoSend && roundsSoFar < s.maxAutoRounds
    }
}
