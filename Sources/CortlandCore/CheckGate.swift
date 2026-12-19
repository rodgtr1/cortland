import Foundation

// Heavy checks across worktrees (cortland-linux src/queue.h, "Heavy checks
// across worktrees"): a repository's checks (build and test suites) are
// heavy, and its linked worktrees share one machine. cortlandd lets `limit`
// of them run at once per repository (1 by default); the rest wait their
// turn in the order they asked.

/// The repository a checkout belongs to, as one identity for all of its
/// worktrees: the main checkout's root, canonical. A linked worktree's .git
/// file names its gitdir (<main>/.git/worktrees/<name>), whose commondir
/// leads to the main .git. Without git files to read, the path itself
/// (canonical when it exists).
extension CheckGate {
public static func repositoryIdentity(_ checkout: String) -> String {
    let root = Verify.cleanPath(checkout)
    func canonical(_ path: String) -> String {
        let resolved = (path as NSString).resolvingSymlinksInPath
        return FileManager.default.fileExists(atPath: resolved) ? Verify.cleanPath(resolved) : Verify.cleanPath(path)
    }
    let dotGit = (root as NSString).appendingPathComponent(".git")
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory), !isDirectory.boolValue,
          let text = try? String(contentsOfFile: dotGit, encoding: .utf8) else { return canonical(root) }
    let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
    guard line.hasPrefix("gitdir:") else { return canonical(root) }
    var gitdir = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
    if !gitdir.hasPrefix("/") { gitdir = (root as NSString).appendingPathComponent(gitdir) }
    gitdir = Verify.cleanPath(gitdir)
    var common = gitdir
    if let c = try? String(contentsOfFile: (gitdir as NSString).appendingPathComponent("commondir"), encoding: .utf8) {
        let first = c.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if !first.isEmpty {
            common = Verify.cleanPath(first.hasPrefix("/") ? first : (gitdir as NSString).appendingPathComponent(first))
        }
    }
    // A bare or unusual layout: the common git dir is the identity.
    if (common as NSString).lastPathComponent != ".git" { return canonical(common) }
    return canonical((common as NSString).deletingLastPathComponent)
}

/// The checkout `dir` is in: the nearest folder up from it with a .git (a
/// directory, or a linked worktree's file). Reads files only; "" when none.
public static func checkoutOf(_ dir: String) -> String {
    guard !dir.isEmpty else { return "" }
    var d = Verify.cleanPath(dir)
    while true {
        if FileManager.default.fileExists(atPath: (d as NSString).appendingPathComponent(".git")) { return d }
        let up = (d as NSString).deletingLastPathComponent
        if up == d || up.isEmpty { return "" }
        d = up
    }
}
}

/// The permits, by repository. Pure: time comes in as ms; cortlandd owns
/// the clock, the commands and the callers.
///
///  - One writer per worktree: a worktree has at most one ticket at a time,
///    waiting or granted. Asking again for a worktree with a waiting ticket
///    joins that ticket. Asking for one whose ticket is granted joins it too
///    when `joinRunning` (cortland-ctl verify joins checks in progress);
///    otherwise it waits for a fresh ticket, after that run.
///  - Fair: waiting tickets are granted in the order they were made, per
///    repository; a worktree whose earlier ticket still holds a permit is
///    passed over until it lets go (only when limit > 1).
///  - Bounded: a ticket that waits longer than maxWaitMs is given up.
///  - No leaked permits: leave() ends a ticket in any state, once; ending a
///    granted one grants the next. Unknown or ended tickets are ignored.
public struct CheckGate: Sendable {
    public struct Ticket: Equatable, Sendable {
        public var id = 0
        public var repo = ""
        public var worktree = ""
        /// Who asked first (an item id, a pane's name).
        public var label = ""
        public var askedMs = 0
        /// -1: waiting.
        public var grantedMs = -1
        public var granted: Bool { grantedMs >= 0 }
    }

    public struct Enter: Equatable, Sendable {
        public var ticket = 0
        /// Holds a permit now (new, or joined a granted one).
        public var granted = false
        /// An existing ticket.
        public var joined = false
    }

    /// Per repository, since this gate was made.
    public struct Stats: Equatable, Sendable {
        public var active = 0
        public var waiting = 0
        /// Most permits held at once.
        public var peak = 0
        public var granted = 0
        public var expired = 0
        /// Left while waiting.
        public var cancelled = 0
        public var totalWaitMs = 0
        public var longestWaitMs = 0
    }

    public private(set) var limit: Int
    public var maxWaitMs: Int
    private var next = 0
    private var tickets: [Int: Ticket] = [:]
    private var lines: [String: [Int]] = [:]
    private var holders: [String: [Int]] = [:]
    private var stats: [String: Stats] = [:]

    public init(limit: Int = 1, maxWaitMs: Int = 3600 * 1000) {
        self.limit = max(1, limit)
        self.maxWaitMs = maxWaitMs
    }

    public mutating func setLimit(_ n: Int) { limit = max(1, n) }

    public mutating func enter(repo: String, worktree: String, label: String, joinRunning: Bool, nowMs: Int) -> Enter {
        let have = ticketFor(worktree: worktree)
        if have != 0, let t = tickets[have], !t.granted || joinRunning {
            return Enter(ticket: have, granted: t.granted, joined: true)
        }
        next += 1
        let t = Ticket(id: next, repo: repo, worktree: worktree, label: label, askedMs: nowMs)
        tickets[t.id] = t
        lines[repo, default: []].append(t.id)
        stats[repo, default: Stats()].waiting += 1
        _ = grant(repo: repo, nowMs: nowMs)
        return Enter(ticket: t.id, granted: tickets[t.id]?.granted ?? false, joined: false)
    }

    private mutating func grant(repo: String, nowMs: Int) -> [Int] {
        var out: [Int] = []
        var line = lines[repo] ?? []
        var held = holders[repo] ?? []
        var st = stats[repo] ?? Stats()
        var i = 0
        while i < line.count && held.count < limit {
            let id = line[i]
            guard var t = tickets[id] else {
                line.remove(at: i)
                continue
            }
            // Its worktree's earlier ticket still runs.
            if held.contains(where: { tickets[$0]?.worktree == t.worktree }) {
                i += 1
                continue
            }
            line.remove(at: i)
            t.grantedMs = nowMs
            tickets[id] = t
            held.append(id)
            st.waiting -= 1
            st.granted += 1
            let waited = max(0, nowMs - t.askedMs)
            st.totalWaitMs += waited
            st.longestWaitMs = max(st.longestWaitMs, waited)
            st.active = held.count
            st.peak = max(st.peak, st.active)
            out.append(id)
        }
        lines[repo] = line
        holders[repo] = held
        stats[repo] = st
        return out
    }

    /// Ends a ticket (a granted one's checks ended, or a waiting one's
    /// callers went). The tickets granted because of it, in order.
    public mutating func leave(_ id: Int, nowMs: Int) -> [Int] {
        guard let t = tickets.removeValue(forKey: id) else { return [] }
        if t.granted {
            holders[t.repo]?.removeAll { $0 == id }
            stats[t.repo, default: Stats()].active = holders[t.repo]?.count ?? 0
        } else {
            lines[t.repo]?.removeAll { $0 == id }
            stats[t.repo, default: Stats()].waiting -= 1
            stats[t.repo, default: Stats()].cancelled += 1
        }
        return grant(repo: t.repo, nowMs: nowMs)
    }

    /// Gives up tickets that have waited past maxWaitMs (`expired`, in order)
    /// and grants what that frees (returned).
    public mutating func expire(nowMs: Int, expired: inout [Int]) -> [Int] {
        var granted: [Int] = []
        guard maxWaitMs > 0 else { return granted }
        for repo in lines.keys.sorted() {
            for id in lines[repo] ?? [] {
                guard let t = tickets[id], nowMs - t.askedMs >= maxWaitMs else { continue }
                expired.append(id)
                tickets[id] = nil
                lines[repo]?.removeAll { $0 == id }
                stats[repo, default: Stats()].waiting -= 1
                stats[repo, default: Stats()].expired += 1
            }
            granted += grant(repo: repo, nowMs: nowMs)
        }
        return granted
    }

    /// A raised limit: grants what it lets through.
    public mutating func regrant(nowMs: Int) -> [Int] {
        lines.keys.sorted().flatMap { grant(repo: $0, nowMs: nowMs) }
    }

    public func ticket(_ id: Int) -> Ticket? { tickets[id] }

    /// A worktree's ticket (0 for none): the newest, so a fresh one waits
    /// behind a granted one of the same worktree.
    public func ticketFor(worktree: String) -> Int {
        tickets.values.filter { $0.worktree == worktree }.map(\.id).max() ?? 0
    }

    /// 1-based place in its repository's line; 0 unless waiting.
    public func position(_ id: Int) -> Int {
        guard let t = tickets[id], !t.granted else { return 0 }
        return (lines[t.repo]?.firstIndex(of: id) ?? -1) + 1
    }

    /// Why a waiting ticket waits: who holds the permit and where it stands
    /// in line. "" unless it waits.
    public func reason(_ id: Int, nowMs: Int) -> String {
        guard let t = tickets[id], !t.granted else { return "" }
        let held = holders[t.repo] ?? []
        let names = held.compactMap { tickets[$0] }.map { $0.label.isEmpty ? ($0.worktree as NSString).lastPathComponent : $0.label }
        let who = names.isEmpty ? "another worktree" : names.joined(separator: ", ")
        let secs = max(0, (nowMs - t.askedMs) / 1000)
        var text = "waiting for heavy checks: \(held.count) of \(limit) at once in \((t.repo as NSString).lastPathComponent) "
            + "running (\(who)); \(position(id)) of \(lines[t.repo]?.count ?? 0) in line, \(secs)s so far"
        if maxWaitMs > 0 { text += ", gives up after \(maxWaitMs / 1000)s" }
        return text
    }

    /// When the next waiting ticket gives up (ms), or nil when nothing waits.
    public var nextDeadline: Int? {
        guard maxWaitMs > 0 else { return nil }
        return lines.values.compactMap { $0.first.flatMap { tickets[$0] }.map { $0.askedMs + maxWaitMs } }.min()
    }

    public func stats(repo: String) -> Stats { stats[repo] ?? Stats() }
    public var repos: [String] { stats.keys.sorted() }

    /// Granted first, then waiting in order.
    public func tickets(repo: String) -> [Ticket] {
        ((holders[repo] ?? []) + (lines[repo] ?? [])).compactMap { tickets[$0] }
    }
}
