import Foundation

/// The Agents inbox's ordering rules: one row per agent pane, sorted by what
/// needs the person, a task's workers grouped under their lead. The same rules
/// as Cortland for Linux (`src/agentinbox.h` there). Pure, so tests cover them.
nonisolated enum AgentInbox {
    /// Most urgent first.
    enum Bucket: Int, Comparable {
        /// The agent stopped for input.
        case asking
        /// An edit of its waits for review.
        case approval
        /// A command failed unseen.
        case failed
        /// It finished its turn.
        case done
        case working
        /// No state reported yet, or the agent left.
        case quiet

        static func < (lhs: Bucket, rhs: Bucket) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    static func bucket(state: AgentState, approvalWaiting: Bool, commandFailed: Bool) -> Bucket {
        if state == .ready { return .asking }
        if approvalWaiting { return .approval }
        if commandFailed { return .failed }
        switch state {
        case .done: return .done
        case .working: return .working
        case .idle, .ready: return .quiet
        }
    }

    /// What `sort` reads from a row, and the place it gives it.
    protocol Sortable {
        var paneID: UUID { get }
        /// The lead's pane, for a task's worker.
        var parentPane: UUID? { get }
        var bucket: Bucket { get }
        /// When the row entered its bucket; the longest waiting sorts first.
        var since: Date { get }
        /// 0 for a group's top row, 1 under it.
        var depth: Int { get set }
        /// Members under a top row.
        var children: Int { get set }
        /// The group's last member.
        var groupLast: Bool { get set }
    }

    /// Sorts by bucket, then the longest waiting first; rows that tie keep
    /// their order. A row whose `parentPane` names a listed row joins that
    /// row's group, under the top of the chain: a group ranks by its most
    /// urgent row and keeps together, its top row first, then its members
    /// sorted. A worker whose lead isn't listed stands alone.
    static func sort<Row: Sortable>(_ rows: [Row]) -> [Row] {
        func before(_ x: Row, _ y: Row) -> Bool {
            x.bucket != y.bucket ? x.bucket < y.bucket : x.since < y.since
        }
        var at: [UUID: Int] = [:]
        for (i, row) in rows.enumerated() where at[row.paneID] == nil { at[row.paneID] = i }

        // Each row's group: the top of its chain of listed leads.
        var rootOf: [Int] = []
        for i in rows.indices {
            var seen: Set<Int> = [i]
            var r = i
            while let parent = rows[r].parentPane, let p = at[parent] {
                // A loop of leads has no top: each of its rows stands alone.
                if seen.contains(p) { r = i; break }
                seen.insert(p)
                r = p
            }
            rootOf.append(r)
        }

        var groups: [SortGroup] = []
        var groupAt: [Int: Int] = [:]
        for i in rows.indices {
            let r = rootOf[i]
            if groupAt[r] == nil {
                groupAt[r] = groups.count
                groups.append(SortGroup(root: r, members: [], best: r))
            }
            let g = groupAt[r]!
            if i != r { groups[g].members.append(i) }
            if before(rows[i], rows[groups[g].best]) { groups[g].best = i }
        }
        // Swift's sort is stable, so ties keep their order.
        groups.sort { before(rows[$0.best], rows[$1.best]) }

        var out: [Row] = []
        out.reserveCapacity(rows.count)
        for group in groups {
            let members = group.members.sorted { before(rows[$0], rows[$1]) }
            var root = rows[group.root]
            root.depth = 0
            root.children = members.count
            root.groupLast = false
            out.append(root)
            for (k, index) in members.enumerated() {
                var member = rows[index]
                member.depth = 1
                member.children = 0
                member.groupLast = k == members.count - 1
                out.append(member)
            }
        }
        return out
    }

    /// A group of rows while sorting: its top row, its members, and its
    /// most urgent row.
    private struct SortGroup { let root: Int; var members: [Int]; var best: Int }

    /// A finished headless worker's bucket once its checks count: it needs
    /// the person when they failed or can't run (failed), or wait for an
    /// answer about a fetched verify.toml (approval). Not while it's working
    /// or asking, and a failure not while its checkout `beingFixed`.
    static func withChecks(_ b: Bucket, checks: HeadlessChecksState?, beingFixed: Set<String>) -> Bucket {
        guard b == .done || b == .quiet, let checks else { return b }
        switch checks.state {
        case "approval": return .approval
        case "error": return .failed
        case "failed": return beingFixed.contains(checks.root) ? b : .failed
        default: return b
        }
    }

    /// Checkouts whose failing checks a worker was sent, or that are being
    /// checked again: the others there don't need anyone yet.
    static func checkoutsBeingFixed(_ workers: [HeadlessWorker]) -> Set<String> {
        Set(workers.compactMap { w in
            guard let checks = w.checks, checks.state == "fixing" || checks.state == "running" else { return nil }
            return checks.root
        })
    }

    /// How many headless workers need the person, for their checks or for a
    /// risky change warning that counts (`risky`).
    static func headlessNeedsYou(_ workers: [HeadlessWorker], risky: Set<UUID> = []) -> Int {
        let fixing = checkoutsBeingFixed(workers)
        return workers.filter { w in
            let b = withRisk(withChecks(bucket(state: w.state, approvalWaiting: false, commandFailed: false),
                                        checks: w.checks, beingFixed: fixing),
                             counts: risky.contains(w.paneID))
            return b == .failed || b == .approval
        }.count
    }

    /// A finished agent's bucket once its risky change warnings count
    /// (`RiskWarning.countsAsNeedingYou`): it moves up to failed. As Linux's
    /// `agentinbox::withRisk`.
    static func withRisk(_ b: Bucket, counts: Bool) -> Bucket {
        counts && (b == .done || b == .quiet) ? .failed : b
    }

    /// How many panes need the person: asking, a command failed, or a risky
    /// change warning that counts (`risky`). A pane held by an edit waiting
    /// for review counts through that edit instead.
    @MainActor static func needsYou(panes: [PaneModel], held: Set<UUID>, risky: Set<UUID> = []) -> Int {
        panes.filter { pane in
            guard pane.paneType == .terminal, !held.contains(pane.id) else { return false }
            let b = withRisk(bucket(state: pane.agentState, approvalWaiting: false, commandFailed: pane.failedCommandAttention),
                             counts: risky.contains(pane.id))
            return b == .asking || b == .failed
        }.count
    }
}
