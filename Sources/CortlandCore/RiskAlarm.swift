import CortlandDaemonProtocol
import CryptoKit
import Foundation

// The risky change alarm: scans what an agent's turn changed (RiskScan) and
// keeps the warnings until they're ignored or undone. It only warns. The same
// model as Cortland for Linux (`src/riskalarm.cpp` there).

/// What a turn's end is compared with besides its snapshot, taken as the turn
/// starts. Commit ids and hashes, no file's content.
public struct RiskBaseline: Equatable, Sendable {
    /// The turn's snapshot.
    public var commit = ""
    /// How many times HEAD had moved (its reflog's length); -1 when unknown.
    public var headMoves = -1
    public var hasTips = false
    /// Remote-tracking branches and their commits.
    public var tips: [String: String] = [:]
    public var hooks = RiskHooksState()

    public init() {}
}

extension RiskBaseline: Codable {
    enum CodingKeys: String, CodingKey { case commit, headMoves, tips, hooks }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        commit = try c.decodeIfPresent(String.self, forKey: .commit) ?? ""
        headMoves = try c.decodeIfPresent(Int.self, forKey: .headMoves) ?? -1
        if let tips = try c.decodeIfPresent([String: String].self, forKey: .tips) {
            hasTips = true
            self.tips = tips
        }
        hooks = try c.decodeIfPresent(RiskHooksState.self, forKey: .hooks) ?? RiskHooksState()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(commit, forKey: .commit)
        try c.encode(headMoves, forKey: .headMoves)
        if hasTips { try c.encode(tips, forKey: .tips) }
        if hooks.ok { try c.encode(hooks, forKey: .hooks) }
    }
}

/// What a turn that ended did. No root: it wasn't scanned (no snapshot).
public struct RiskTurnScan: Equatable, Sendable {
    public var root = ""
    /// The turn's snapshot commit, and HEAD when it was taken.
    public var commit = ""
    public var head = ""
    public var baseline = RiskBaseline()
    public var findings: [RiskFinding] = []

    public init(root: String = "", commit: String = "", head: String = "", baseline: RiskBaseline = RiskBaseline(), findings: [RiskFinding] = []) {
        self.root = root
        self.commit = commit
        self.head = head
        self.baseline = baseline
        self.findings = findings
    }
}

public struct RiskWarning: Equatable, Sendable {
    public var finding: RiskFinding
    /// The checkout.
    public var root: String
    /// `Verify.mainRepository`, which its ignores are under.
    public var repository: String
    /// The snapshot it was found against.
    public var commit: String
    /// HEAD then.
    public var head: String
    /// `RiskBaseline.headMoves` then.
    public var headMoves: Int
    public var ignored = false

    public init(finding: RiskFinding, root: String, repository: String, commit: String, head: String, headMoves: Int, ignored: Bool = false) {
        self.finding = finding
        self.root = root
        self.repository = repository
        self.commit = commit
        self.head = head
        self.headMoves = headMoves
        self.ignored = ignored
    }

    /// Every category but weakened tests moves its agent up and is in the badge.
    public var countsAsNeedingYou: Bool { RiskTurn.countsAsNeedingYou(finding.category) }
}

extension RiskWarning: Codable {
    enum CodingKeys: String, CodingKey { case root, repository, commit, head, headMoves, ignored }

    /// Fails for a rule this version doesn't know (`RiskFinding`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(finding: try RiskFinding(from: decoder), root: try c.decode(String.self, forKey: .root),
                  repository: try c.decodeIfPresent(String.self, forKey: .repository) ?? "",
                  commit: try c.decodeIfPresent(String.self, forKey: .commit) ?? "",
                  head: try c.decodeIfPresent(String.self, forKey: .head) ?? "",
                  headMoves: try c.decodeIfPresent(Int.self, forKey: .headMoves) ?? -1,
                  ignored: try c.decodeIfPresent(Bool.self, forKey: .ignored) ?? false)
    }

    public func encode(to encoder: Encoder) throws {
        try finding.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(root, forKey: .root)
        try c.encode(repository, forKey: .repository)
        try c.encode(commit, forKey: .commit)
        try c.encode(head, forKey: .head)
        try c.encode(headMoves, forKey: .headMoves)
        if ignored { try c.encode(true, forKey: .ignored) }
    }
}

public enum RiskTurn {
    static let maxWarnings = 500  // kept for one session
    static let maxCommits = 50  // looked at to tell what was pulled

    public static func countsAsNeedingYou(_ c: RiskCategory) -> Bool { c != .weakenedTest }

    // MARK: - Git

    static func lines(_ r: ProcessResult) -> [String] { r.stdout.split(separator: "\n").map(String.init) }
    static func nulSplit(_ r: ProcessResult) -> [String] { r.stdout.split(separator: "\0").map(String.init) }

    static func run(_ git: RiskGit, _ root: String, _ args: [String]) -> ProcessResult? {
        guard let r = git(root, args), !r.timedOut else { return nil }
        return r
    }

    static func ok(_ git: RiskGit, _ root: String, _ args: [String]) -> ProcessResult? {
        guard let r = run(git, root, args), r.succeeded else { return nil }
        return r
    }

    static func currentHead(_ root: String, _ git: RiskGit) -> String {
        ok(git, root, ["rev-parse", "--verify", "-q", "HEAD"]).map { $0.stdout.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    }

    struct Move { let commit: String, subject: String }

    /// A ref's reflog, newest first; nil when it can't be read.
    static func reflog(_ root: String, _ ref: String, _ git: RiskGit) -> [Move]? {
        guard let r = ok(git, root, ["reflog", "show", "--format=%H%x1f%gs", ref, "--"]) else { return nil }
        return lines(r).map { l in
            let parts = l.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false)
            return Move(commit: String(parts[0]), subject: parts.count > 1 ? String(parts[1]) : "")
        }
    }

    static func headMoves(_ root: String, _ git: RiskGit) -> Int {
        // A repository with no commits has no reflog yet.
        if currentHead(root, git).isEmpty { return 0 }
        return reflog(root, "HEAD", git).map(\.count) ?? -1
    }

    static func remoteTips(_ root: String, _ git: RiskGit) -> [String: String]? {
        guard let r = ok(git, root, ["for-each-ref", "--format=%(refname) %(objectname)", "refs/remotes"]) else { return nil }
        var out: [String: String] = [:]
        for l in lines(r) {
            let parts = l.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2 { out[parts[0]] = parts[1] }
        }
        return out
    }

    struct Blob { let mode: String, id: String }

    /// Whether a file on disk is exactly this blob.
    static func sameAs(_ file: String, _ blob: Blob) -> Bool {
        let fm = FileManager.default
        guard (try? fm.destinationOfSymbolicLink(atPath: file)) == nil, blob.mode.hasPrefix("100") else { return false }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: file, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        if fm.isExecutableFile(atPath: file) != (blob.mode == "100755") { return false }
        guard let data = fm.contents(atPath: file) else { return false }
        let header = Data("blob \(data.count)\0".utf8)
        let digest: String = blob.id.count == 64
            ? RiskScan.hex(SHA256.hash(data: header + data))
            : RiskScan.hex(Insecure.SHA1.hash(data: header + data))
        return digest == blob.id
    }

    // MARK: - The start of a turn

    /// Blocks on git: call it off the main thread.
    public static func captureBaseline(root: String, git: RiskGit = RiskGitRunner.live) -> RiskBaseline {
        var b = RiskBaseline()
        b.hooks = RiskScan.captureHooks(root: root, git: git)
        b.headMoves = headMoves(root, git)
        if let tips = remoteTips(root, git) {
            b.hasTips = true
            b.tips = tips
        }
        return b
    }

    // MARK: - The end of a turn

    static let movedOnly = Rx(
        "^(?:checkout|reset|clone):|^(?:pull|merge)\\b.*: Fast-forward$|^(?:pull|rebase)[^:]*\\((?:start|finish|abort)\\):"
    )

    /// The files among `changed` that the turn pulled rather than wrote:
    /// changed by a remote-tracking tip that a fetch brought (or that was there
    /// when the turn began) and that HEAD came to contain during the turn, and
    /// still as they are there. Not what the turn committed or pushed itself.
    /// When unsure, not pulled. It goes by git's reflogs, which an agent can
    /// write, so it's no proof: keys are looked for in these files too.
    public static func pulledFiles(root: String, headBefore: String, before: RiskBaseline, changed: [String],
                                   git: RiskGit = RiskGitRunner.live) -> Set<String> {
        guard before.hasTips, before.headMoves >= 0, !changed.isEmpty, !headBefore.isEmpty else { return [] }
        let head = currentHead(root, git)
        guard !head.isEmpty, head != headBefore else { return [] }

        // Remote tips: those there at the start, plus what a fetch moved one to
        // since. Where a push moved one is the agent's own work.
        guard let tipsNow = remoteTips(root, git) else { return [] }
        var fetched = Set(before.tips.values), own: Set<String> = []
        for (ref, now) in tipsNow {
            let was = before.tips[ref] ?? ""
            if now == was { continue }
            guard let moves = reflog(root, ref, git) else { continue }
            for m in moves {
                if m.commit == was { break }
                if m.subject.hasPrefix("fetch") || m.subject.hasPrefix("pull") {
                    fetched.insert(m.commit)
                } else if m.subject.hasPrefix("update by push") {
                    own.insert(m.commit)
                }
            }
        }

        // Commits made here during the turn: everywhere HEAD went that isn't
        // just a move to a commit that existed.
        guard let headLog = reflog(root, "HEAD", git), headLog.count > before.headMoves else { return [] }
        for m in headLog.prefix(headLog.count - before.headMoves) where !movedOnly.matches(m.subject) { own.insert(m.commit) }
        if own.count > maxCommits { return [] }

        // Which of the tips HEAD came to contain.
        guard let fresh = ok(git, root, ["rev-list", head, "^" + headBefore]) else { return [] }
        fetched.subtract(own)
        fetched.formIntersection(lines(fresh))
        if fetched.isEmpty || fetched.count > maxCommits { return [] }

        // A file the turn's own commits touched isn't pulled, even when what
        // was pulled agrees: it came back (a squashed pull request).
        var candidates = Set(changed)
        for c in own {
            guard let touched = ok(git, root, ["diff-tree", "-r", "-c", "-z", "--root", "--no-renames", "--no-commit-id", "--name-only", c])
            else { return [] }
            for p in nulSplit(touched) { candidates.remove(p) }
        }

        var out: Set<String> = []
        for tip in fetched {
            // Nor does a tip count that has the turn's own commits in it.
            let hasOwn = own.contains { c in
                guard let r = run(git, root, ["merge-base", "--is-ancestor", c, tip]) else { return true }
                return r.terminationStatus != 1
            }
            if hasOwn { continue }
            // What it changed since the histories parted.
            guard let base = ok(git, root, ["merge-base", headBefore, tip]),
                  let diff = ok(git, root, ["diff-tree", "-r", "-z", "--no-renames", "--name-only",
                                            base.stdout.trimmingCharacters(in: .whitespacesAndNewlines), tip]),
                  let tree = ok(git, root, ["ls-tree", "-r", "-z", "--full-tree", tip]) else { continue }
            var blobs: [String: Blob] = [:]
            for entry in tree.stdout.split(separator: "\0") {
                guard let tab = entry.firstIndex(of: "\t") else { continue }
                let fields = entry[..<tab].split(separator: " ")
                if fields.count == 3 { blobs[String(entry[entry.index(after: tab)...])] = Blob(mode: String(fields[0]), id: String(fields[2])) }
            }
            for path in nulSplit(diff) where candidates.contains(path) {
                let file = (root as NSString).appendingPathComponent(path)
                let same: Bool
                if let blob = blobs[path] {
                    same = sameAs(file, blob)
                } else {
                    same = !FileManager.default.fileExists(atPath: file) && (try? FileManager.default.destinationOfSymbolicLink(atPath: file)) == nil
                }
                if same { out.insert(path) }
            }
        }
        return out
    }

    /// Scans a turn that ended: its changes since its snapshot (`commit`,
    /// taken with HEAD at `head`), and its hooks against the baseline. Blocks
    /// on git: call it off the main thread.
    public static func scanTurn(root: String, commit: String, head: String, baseline: RiskBaseline, changes: [RiskChange],
                                git: RiskGit = RiskGitRunner.live) -> RiskTurnScan {
        var out = RiskTurnScan(root: root, commit: commit, head: head, baseline: baseline)
        // Another turn's says nothing about this one.
        if baseline.commit != commit { out.baseline = RiskBaseline() }
        out.baseline.commit = commit
        var hooks: [RiskFinding] = []
        if out.baseline.hooks.ok { hooks = RiskScan.compareHooks(out.baseline.hooks, RiskScan.captureHooks(root: root, git: git)) }
        var found = RiskScan.scan(changes).findings
        if found.isEmpty && hooks.isEmpty { return out }
        let pulled = pulledFiles(root: root, headBefore: head, before: out.baseline, changed: changes.map(\.path), git: git)
        if !pulled.isEmpty {
            found = RiskScan.scan(changes, options: .init(isPulled: { pulled.contains($0) })).findings
            hooks.removeAll { pulled.contains($0.path) }
        }
        out.findings = RiskScan.merged(found, hooks)
        return out
    }

    // MARK: - Looking again

    /// Two findings about the same thing as a whole file.
    static func sameThing(_ a: RiskFinding, _ b: RiskFinding) -> Bool {
        // Two warnings share .git/config.
        a.rule == b.rule && a.path == b.path && (a.rule != "git-hook-config" || a.message == b.message)
    }

    /// Looks again at warnings found against one snapshot in one checkout:
    /// each one's finding as it is now, or nil when it was undone. Nil for the
    /// whole when that can't be told. `changesSince` is the checkout's changes
    /// since a snapshot commit. Blocks on git: call it off the main thread.
    public static func lookAgain(_ warnings: [RiskWarning], hooksBefore: RiskHooksState,
                                 changesSince: (_ commit: String, _ root: String) -> [RiskChange]?,
                                 git: RiskGit = RiskGitRunner.live) -> [RiskFinding?]? {
        guard let first = warnings.first else { return [] }
        let root = first.root
        guard let changes = changesSince(first.commit, root) else { return nil }
        let scanned = RiskScan.scan(changes)
        var now = scanned.findings
        let complete = scanned.complete
        let hooksNow = hooksBefore.ok ? RiskScan.captureHooks(root: root, git: git) : RiskHooksState()
        let hooksKnown = hooksBefore.ok && hooksNow.ok
        if hooksKnown { now = RiskScan.merged(now, RiskScan.compareHooks(hooksBefore, hooksNow)) }
        var byFingerprint: [String: RiskFinding] = [:]
        for f in now where byFingerprint[f.fingerprint] == nil { byFingerprint[f.fingerprint] = f }
        var taken = Set(warnings.map(\.finding.fingerprint).filter { byFingerprint[$0] != nil })
        var headStayed: Bool?

        var out: [RiskFinding?] = []
        for w in warnings {
            let f = w.finding
            var finding: RiskFinding? = f
            if let there = byFingerprint[f.fingerprint] {
                finding = there
            } else if f.category == .secret {
                // Once HEAD moved it may be in a commit, and taking it out of
                // the file doesn't take it back.
                if headStayed == nil {
                    headStayed = w.headMoves >= 0 && currentHead(root, git) == w.head && headMoves(root, git) == w.headMoves
                }
                if headStayed == true && complete { finding = nil }
            } else if let other = now.first(where: { sameThing($0, f) && !taken.contains($0.fingerprint) }) {
                finding = other
                taken.insert(other.fingerprint)
            } else if complete && (f.category != .gitHook || hooksKnown) {
                finding = nil
            }
            out.append(finding)
        }
        return out
    }
}

/// Warnings found against one snapshot in one checkout, to look at again off
/// the main thread (`RiskTurn.lookAgain`), then hand back to the alarm.
public struct RiskRecheck: Sendable {
    public let key: String
    public let warnings: [RiskWarning]
    public let hooks: RiskHooksState
    /// Each warning's finding now, nil when undone; nil for not known.
    public var now: [RiskFinding?]?

    public mutating func run(changesSince: (_ commit: String, _ root: String) -> [RiskChange]?, git: RiskGit = RiskGitRunner.live) {
        now = RiskTurn.lookAgain(warnings, hooksBefore: hooks, changesSince: changesSince, git: git)
    }
}

/// The warnings of each session (a pane, by key), until they're ignored or
/// undone. Not thread-safe: use it from one thread (the app's main one).
public final class RiskAlarm {
    public struct Session: Equatable {
        public var warnings: [RiskWarning] = []
        /// The hooks at the start of turns that warnings about hooks come from.
        public var hooks: [String: RiskHooksState] = [:]
        /// Its last turn's snapshot.
        public var lastCommit = ""
        /// cortlandd, which scans it, has the alarm off.
        public var off = false
    }

    public let store: RiskIgnoreStore
    /// `[alarm] enabled`. Off, nothing is shown; what's known is kept.
    public private(set) var enabled = true
    /// A session's warnings changed.
    public var onChange: ((String) -> Void)?
    private var sessions: [String: Session] = [:]

    public init(store: RiskIgnoreStore = RiskIgnoreStore()) {
        self.store = store
    }

    public func setEnabled(_ on: Bool) {
        guard enabled != on else { return }
        enabled = on
        for key in keys { onChange?(key) }
    }

    public var keys: [String] { Array(sessions.keys) }
    public func knows(_ key: String) -> Bool { sessions[key] != nil }
    public func forget(_ key: String) { sessions[key] = nil }

    // MARK: - Between cortlandd and the window

    /// A session as cortlandd tells the window and the next cortlandd:
    /// `{warnings, turn, hooks?, off?}`, rules, paths and hashes only. Nil
    /// when nothing is known of it.
    public func save(_ key: String) -> [String: JSONValue]? {
        guard let s = sessions[key] else { return nil }
        var out: [String: JSONValue] = ["warnings": .array(s.warnings.map(RiskJSON.encode)), "turn": .string(s.lastCommit)]
        if !s.hooks.isEmpty { out["hooks"] = .object(s.hooks.mapValues(RiskJSON.encode)) }
        if !enabled || s.off { out["off"] = .bool(true) }
        return out
    }

    /// Replaces what's known of a session with what `save` gave.
    /// `[alarm] enabled` here still counts; `off` is the other side's.
    public func restore(_ key: String, _ saved: [String: JSONValue], othersOff: Bool = false) {
        var s = Self.session(saved)
        s.off = othersOff && saved["off"]?.boolValue == true
        mark(&s)
        Self.tidy(&s)
        sessions[key] = s
        onChange?(key)
    }

    /// Adds the warnings `save` gave to those found here.
    public func merge(_ key: String, _ saved: [String: JSONValue]) {
        let theirs = Self.session(saved)
        var s = sessions[key] ?? Session(lastCommit: theirs.lastCommit)
        for w in theirs.warnings where !s.warnings.contains(where: { $0.root == w.root && $0.finding.fingerprint == w.finding.fingerprint }) {
            s.warnings.append(w)
        }
        s.hooks.merge(theirs.hooks) { mine, _ in mine }
        mark(&s)
        Self.tidy(&s)
        guard sessions[key] != s else { return }
        sessions[key] = s
        onChange?(key)
    }

    private static func session(_ saved: [String: JSONValue]) -> Session {
        Session(warnings: (saved["warnings"]?.arrayValue ?? []).compactMap { RiskJSON.decode(RiskWarning.self, $0) },
                hooks: (saved["hooks"]?.objectValue ?? [:]).compactMapValues { RiskJSON.decode(RiskHooksState.self, $0) },
                lastCommit: saved["turn"]?.stringValue ?? "")
    }

    /// Adds what a turn did. Then look again at the older warnings
    /// (`rechecks(for:except:)`).
    public func turnEnded(key: String, scan: RiskTurnScan) {
        guard enabled, !scan.root.isEmpty else { return }
        var s = sessions[key] ?? Session()
        let before = s
        s.lastCommit = scan.commit
        s.off = false
        mark(&s)
        for f in scan.findings {
            if s.warnings.contains(where: { $0.root == scan.root && $0.finding.fingerprint == f.fingerprint }) { continue }
            // A file warned about as a whole has one warning, however often it
            // changes. Looking at it again compares it with the first turn.
            let same = f.line > 0 ? nil : s.warnings.firstIndex { w in
                !w.ignored && w.root == scan.root && w.commit != scan.commit && w.finding.line == 0 && RiskTurn.sameThing(w.finding, f)
            }
            if let same {
                s.warnings[same].finding = f
            } else {
                s.warnings.append(RiskWarning(finding: f, root: scan.root, repository: Verify.mainRepository(scan.root),
                                              commit: scan.commit, head: scan.head, headMoves: scan.baseline.headMoves))
            }
        }
        if scan.baseline.hooks.ok { s.hooks[scan.commit] = scan.baseline.hooks }
        mark(&s)
        Self.tidy(&s)
        if !s.warnings.isEmpty || sessions[key] != nil {
            sessions[key] = s
            if s.warnings != before.warnings || s.lastCommit != before.lastCommit { onChange?(key) }
        }
    }

    /// The groups of a session's warnings to look at again: by snapshot and
    /// checkout, leaving out ignored ones (they stay as they were ignored, in
    /// case that's undone) and `except`'s (the turn that just found them).
    public func rechecks(for key: String, except: String = "") -> [RiskRecheck] {
        guard enabled, let s = sessions[key] else { return [] }
        var groups: [RiskRecheck] = []
        for w in s.warnings where !w.ignored && w.commit != except {
            if let i = groups.firstIndex(where: { $0.warnings[0].commit == w.commit && $0.warnings[0].root == w.root }) {
                groups[i] = RiskRecheck(key: key, warnings: groups[i].warnings + [w], hooks: groups[i].hooks, now: nil)
            } else {
                groups.append(RiskRecheck(key: key, warnings: [w], hooks: s.hooks[w.commit] ?? RiskHooksState(), now: nil))
            }
        }
        return groups
    }

    /// Takes what looking again found: undone warnings go, moved ones follow.
    public func apply(_ done: [RiskRecheck]) {
        var changedKeys: Set<String> = []
        for g in done {
            guard var s = sessions[g.key], let now = g.now, now.count == g.warnings.count else { continue }
            var any = false
            for (was, isNow) in zip(g.warnings, now) {
                // Unless it changed or was ignored meanwhile.
                guard let at = s.warnings.firstIndex(of: was), isNow != was.finding else { continue }
                any = true
                if let isNow { s.warnings[at].finding = isNow } else { s.warnings.remove(at: at) }
            }
            guard any else { continue }
            mark(&s)
            Self.tidy(&s)
            sessions[g.key] = s
            changedKeys.insert(g.key)
        }
        for key in changedKeys { onChange?(key) }
    }

    /// Not ignored, most serious first.
    public func shown(_ key: String) -> [RiskWarning] {
        guard enabled, let s = sessions[key], !s.off else { return [] }
        func seriousness(_ w: RiskWarning) -> Int {
            switch w.finding.category {
            case .secret: return 0
            case .gitHook: return 1
            case .installScript: return 2
            case .ci: return 3
            case .weakenedTest: return 4
            }
        }
        return s.warnings.filter { !$0.ignored }.enumerated().sorted { a, b in
            let x = seriousness(a.element), y = seriousness(b.element)
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
    }

    /// Found in the session's last turn.
    public func fromLastTurn(_ key: String, _ w: RiskWarning) -> Bool {
        guard let s = sessions[key] else { return false }
        return !w.commit.isEmpty && s.lastCommit == w.commit
    }

    /// Ignores a shown warning, by fingerprint, at `scope`. Throws, keeping
    /// the warning, when that can't be saved or it's no longer shown.
    public func ignore(key: String, fingerprint: String, scope: RiskScope) throws(RiskIgnoreStore.Failure) {
        let w = try warning(key: key, fingerprint: fingerprint)
        try store.add(repository: w.repository, finding: w.finding, scope: scope)
        refilter()
    }

    /// The shown warning with this fingerprint.
    public func warning(key: String, fingerprint: String) throws(RiskIgnoreStore.Failure) -> RiskWarning {
        guard let w = shown(key).first(where: { $0.finding.fingerprint == fingerprint }) else {
            throw .message("That warning has changed or is gone.")
        }
        return w
    }

    public func removeIgnore(repository: String, id: String) throws(RiskIgnoreStore.Failure) {
        try store.remove(repository: repository, id: id)
        refilter()
    }

    /// Every ignore, newest first, or why they can't be read.
    public func ignores() -> (list: [(repository: String, ignore: RiskIgnore)], error: String?) {
        do {
            return (try store.all(), nil)
        } catch let failure {
            return ([], failure.description)
        }
    }

    /// The ignore list changed somewhere else.
    public func refilter() {
        for key in keys {
            guard var s = sessions[key] else { continue }
            if mark(&s) {
                sessions[key] = s
                onChange?(key)
            }
        }
    }

    /// Marks what's ignored; true when that changed anything.
    @discardableResult
    private func mark(_ s: inout Session) -> Bool {
        var byRepository: [String: [RiskFinding]] = [:]
        for w in s.warnings { byRepository[w.repository, default: []].append(w.finding) }
        var left: [String: Set<String>] = [:]
        for (repository, findings) in byRepository {
            left[repository] = Set(store.filter(repository: repository, findings).map(\.fingerprint))
        }
        var any = false
        for i in s.warnings.indices {
            let ignored = !(left[s.warnings[i].repository]?.contains(s.warnings[i].finding.fingerprint) ?? false)
            if ignored != s.warnings[i].ignored { any = true }
            s.warnings[i].ignored = ignored
        }
        return any
    }

    private static func tidy(_ s: inout Session) {
        while s.warnings.count > RiskTurn.maxWarnings {
            if let ignored = s.warnings.firstIndex(where: \.ignored) { s.warnings.remove(at: ignored) } else { s.warnings.removeLast() }
        }
        let used = Set(s.warnings.filter { $0.finding.category == .gitHook }.map(\.commit))
        s.hooks = s.hooks.filter { used.contains($0.key) }
    }
}

/// Codable values as the protocol's JSON.
public enum RiskJSON {
    public static func encode(_ value: some Encodable) -> JSONValue {
        (try? JSONEncoder().encode(value)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } ?? .null
    }

    public static func decode<T: Decodable>(_ type: T.Type, _ json: JSONValue) -> T? {
        (try? JSONEncoder().encode(json)).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
