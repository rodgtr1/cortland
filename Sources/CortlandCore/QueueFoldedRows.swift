import CortlandDaemonProtocol
import Foundation

// A folded repository on the full-width queue page (docs/queue.md in the Linux
// repository, "A folded repository"; queue::workStep and queue::foldedRows in
// src/queue.cpp there).
extension QueuePanel {
    /// How far an item is, of the five steps a folded repository's rows show.
    public enum WorkStep: Int, CaseIterable, Sendable {
        /// The worker's turn, first or sent back, a question of its included.
        case work
        case checks
        /// The reviewer agent's, or its verdict with the lead.
        case review
        /// Waits for your decision.
        case accept
        /// Accepted, with a PR or without.
        case pr

        public var name: String {
            switch self {
            case .work: return "Work"
            case .checks: return "Checks"
            case .review: return "Review"
            case .accept: return "Accept"
            case .pr: return "PR"
            }
        }
    }

    /// The step an item (as queue_list says it, or a station) is at now, nil for
    /// one that hasn't started: the ones before it are done. By its state, never
    /// its status words. One whose run was cut short goes back to Work, where
    /// Resume or Retry takes it up again.
    public static func workStep(_ item: Object) -> WorkStep? {
        func str(_ k: String) -> String { item[k]?.stringValue ?? "" }
        switch QueueState(rawValue: str("state")) {
        case .running, .blocked, .stale: return .work
        case .checking: return .checks
        case .done: return .pr
        case .review: break
        case .draft, .ready, .dropped, nil: return nil
        }
        if str("agent_review") == "reviewing" || !str("lead_asked").isEmpty { return .review }
        if !str("timed_out").isEmpty { return .work }
        // Its worker went without a report: nothing was checked, and the reason
        // isn't the checks' ("checks failed", "checks couldn't run: …").
        let reason = str("reason")
        if !["pass", "none"].contains(str("checks")), !reason.isEmpty, !reason.hasPrefix("checks") { return .work }
        return .accept
    }

    /// One piece of work in a folded repository.
    public struct FoldedRow: Equatable, Sendable {
        /// The stack's, the loose item's, or the accepted work's.
        public var id: String
        public var title: String
        /// "2 of 3", for a stack at one of its phases.
        public var place = ""
        /// The phase a stack is at, by its name.
        public var phase = ""
        public var step: WorkStep?
        public var role: String
        public var dot: String
        public var status: String
        /// Its fixes in one line; empty with none.
        public var fixes = ""
        /// The item whose drawer a click opens; nil for accepted work that only its card has.
        public var item: String?
    }

    /// A folded repository's rows, from its `view`: the stacks, the loose items,
    /// then accepted work that only a card has. `drafts`: how many have nothing
    /// but drafts, which get no row.
    public static func foldedRows(_ view: Object) -> (rows: [FoldedRow], drafts: Int) {
        func str(_ o: Object, _ k: String) -> String { o[k]?.stringValue ?? "" }
        func list(_ o: Object, _ k: String) -> [Object] { (o[k]?.arrayValue ?? []).compactMap(\.objectValue) }
        var cards: [String: Object] = [:]
        let accepted = list(view, "needs").filter { ["stack_ready", "stack_held"].contains(str($0, "role")) }
        for card in accepted { cards[str(card, "id")] = card }
        // An open PR with everything accepted waits for nobody here.
        func asCard(_ row: inout FoldedRow, _ card: Object) {
            let onPr = str(card["next"]?.objectValue ?? [:], "status") == "published"
            (row.role, row.dot, row.status) = (onPr ? "done" : str(card, "role"), onPr ? "filled" : "halo", str(card, "kind"))
        }

        var rows: [FoldedRow] = []
        var drafts = 0
        var shown: Set<String> = []
        func add(_ id: String, title: String, stations: [Object], total: Int? = nil) {
            guard let last = stations.last else { return }
            shown.insert(id)
            let fixes = stations.flatMap { list($0, "fixes") }
            if (stations + fixes).allSatisfy({ str($0, "state") == "draft" }) {
                drafts += 1
                return
            }
            let at = stations.first(where: isYours) ?? stations.first { str($0, "role") != "done" } ?? last
            var row = FoldedRow(id: id, title: title, step: workStep(at), role: str(at, "role"), dot: str(at, "dot"),
                                status: str(at, "status"), fixes: fixLine(fixes), item: str(at, "id"))
            if let total {
                row.phase = str(at, "label")
                if let n = at["number"]?.intValue { row.place = "\(n) of \(total)" }
            }
            // All accepted, with a fix still open under it.
            if str(at, "role") == "done", let card = cards[id] { asCard(&row, card) }
            rows.append(row)
        }
        for t in list(view, "tracks") {
            add(str(t, "stack"), title: str(t, "title"), stations: list(t, "stations"), total: t["total"]?.intValue ?? 0)
        }
        for s in list(view, "loose") {
            add(str(s, "id"), title: str(s, "label").isEmpty ? str(s, "id") : str(s, "label"), stations: [s])
        }
        for card in accepted where !shown.contains(str(card, "id")) {
            var row = FoldedRow(id: str(card, "id"), title: str(card, "title"), step: .pr, role: "", dot: "", status: "")
            asCard(&row, card)
            rows.append(row)
        }
        return (rows, drafts)
    }

    /// It waits for you, as Needs you has it: not while its agent review or its lead has it.
    private static func isYours(_ station: Object) -> Bool {
        func str(_ k: String) -> String { station[k]?.stringValue ?? "" }
        switch str("role") {
        case "stale": return true
        case "review", "blocked": return str("agent_review") != "reviewing" && str("lead_asked").isEmpty
        default: return false
        }
    }

    /// "1 fix open", "3 fixes open · 1 needs you", "2 fixes need you", "1 fix done".
    static func fixLine(_ fixes: [Object]) -> String {
        func count(_ n: Int, _ one: String, _ more: String) -> String { n == 1 ? "1 \(one)" : "\(n) \(more)" }
        guard !fixes.isEmpty else { return "" }
        let open = fixes.filter { !["done", "dropped"].contains($0["state"]?.stringValue ?? "") }
        let yours = open.filter(isYours).count
        if open.isEmpty { return count(fixes.count, "fix done", "fixes done") }
        if yours == open.count { return count(yours, "fix needs you", "fixes need you") }
        return count(open.count, "fix open", "fixes open") + (yours == 0 ? "" : " · " + count(yours, "needs you", "need you"))
    }
}
