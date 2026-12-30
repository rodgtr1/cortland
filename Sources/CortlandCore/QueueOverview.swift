import CortlandDaemonProtocol
import Foundation

// One repository in queue_overview (docs/queue.md in the Linux repository,
// "Every repository"; src/queueoverview.{h,cpp} there): what's open there and
// what needs the person, from its queue's files alone. No git and no network:
// what those know of accepted work comes in as `facts`, as cortlandd last
// looked. Reads files, so off cortlandd's loop.

/// A stack, or a loose item with its fixes, whose accepted work goes out as one PR.
public struct QueueOverviewUnit: Sendable {
    public var id: String
    public var title: String
    public var loose: Bool
    public var prUrl: String
    public var ready: QueueStackReady
    /// A stack's, in order.
    public var phases: [String] = []
    /// A stack's items, as its file lists them.
    var items: [String] = []

    /// What its facts are for: the branch, the accepted commit, the PR and
    /// what's on it, and whether all of it is accepted. Facts with another key
    /// say nothing of it as it is now.
    public var key: String {
        [ready.branch, ready.commit, prUrl, ready.publishedCommit, ready.ready ? "ready" : ""].joined(separator: "\n")
    }
}

public struct QueueOverviewIn {
    public var items: [QueueItem] = []
    /// Items that couldn't be read.
    public var errors: [String] = []
    /// By unit (Queue.overviewFact).
    public var facts: [String: JSONValue] = [:]
    /// What an open item's worker is at (its timeline's `now`), or empty.
    public var step: (QueueItem) -> [String: JSONValue] = { _ in [:] }
    /// The PR as last known, {url, number, state?, checks?, checked_at?}, or empty.
    public var pr: (_ url: String) -> [String: JSONValue] = { _ in [:] }
    public var nowMs: Int64 = 0
    public init() {}
}

public struct QueueOverviewRepo: Sendable {
    /// {needs_you, items, ready?, prs?, proposals?, errors?} (docs/protocol.md there, queue_overview).
    public var json: [String: JSONValue] = [:]
    /// It belongs on the list: something is open (a PR too), or needs the person.
    public var open = false
    /// Accepted units, or ones with a PR, with no facts as they are now: not counted until looked at.
    public var unknown: [String] = []
    public init() {}
}

extension Queue {
    public static func overviewUnits(_ dir: String, _ items: [QueueItem]) -> [QueueOverviewUnit] {
        var out: [QueueOverviewUnit] = []
        var seen: Set<String> = []
        for it in items {
            if !it.stack.isEmpty {
                guard seen.insert(it.stack).inserted, case .success(let st) = loadStack(dir, it.stack) else { continue }
                // The default branch only names what a PR would go onto, which isn't said here.
                out.append(QueueOverviewUnit(id: st.id, title: st.title, loose: false, prUrl: st.prUrl,
                                             ready: stackReady(st, items: items, defaultBranch: ""),
                                             phases: stackUnit(st, items: items, defaultBranch: "")?.phases ?? [],
                                             items: st.items))
            } else if it.fixOf.isEmpty && it.state != .dropped {
                out.append(QueueOverviewUnit(id: it.id, title: it.title, loose: true, prUrl: it.prUrl,
                                             ready: looseReady(it, items: items, defaultBranch: "")))
            }
        }
        return out
    }

    /// What's known of a unit: {key, gone? (merged, or its branch is gone: no
    /// card), merged?, status, next_action, waits?, pr?: {url, number?, state?,
    /// checks?}, view?, at?, known?: {view, at?}, error?}. `view`: its
    /// integration view; `settled`: a loose one with no card.
    ///
    /// The view is kept for its next step, unless it's merged. When an open PR's
    /// only says to ask again (origin or GitHub can't be asked, or wasn't yet),
    /// `known` is the last one that said more, from `was` (the unit's fact
    /// before), and when that was so; what it counts as stays too. `seenMs`:
    /// when origin and GitHub last both answered, 0 for never.
    public static func overviewFact(_ unit: QueueOverviewUnit, view: [String: JSONValue], merged: Bool, settled: Bool,
                                    was: [String: JSONValue] = [:], seenMs: Int64 = 0) -> [String: JSONValue] {
        var f: [String: JSONValue] = ["key": .string(unit.key)]
        if settled { f["gone"] = .bool(true) }
        if merged { f["merged"] = .bool(true) }
        for k in ["status", "next_action"] { if let v = text(view, k) { f[k] = .string(v) } }
        if let waits = text(view["base"]?.objectValue, "waits") { f["waits"] = .string(waits) }
        if let pr = view["pr"]?.objectValue, let url = text(pr, "url") {
            var p: [String: JSONValue] = ["url": .string(url)]
            p["number"] = pr["number"]
            p["state"] = pr["state"]
            if let ci = text(pr["ci"]?.objectValue, "state") { p["checks"] = .string(ci) }
            f["pr"] = .object(p)
        }
        if settled || merged || view.isEmpty { return f }
        // Not what changes with each look, nor what a next step doesn't go by.
        let kept = JSONValue.object(view.filter { !["items", "evidence"].contains($0.key) })
        if unit.prUrl.isEmpty {
            f["view"] = kept
            return f
        }
        let before = was["key"] == f["key"] ? was : [:]
        if text(f["pr"]?.objectValue, "state") == nil, text(before["pr"]?.objectValue, "url") == unit.prUrl { f["pr"] = before["pr"] }
        let asking = asksAgain(view)
        if asking && before["status"] != nil {
            for k in ["status", "next_action", "waits"] { f[k] = before[k] }
        }
        if text(view, "status") == "merged" { return f }
        f["view"] = kept
        if !isOpenPr(f["pr"]?.objectValue ?? [:]) { return f }
        // ISO times: the later is the greater.
        let seen = seenMs > 0 ? now(at: Date(timeIntervalSince1970: Double(seenMs) / 1000)) : ""
        func latest(_ o: [String: JSONValue]) -> JSONValue? {
            let at = max(seen, text(o, "at") ?? "")
            return at.isEmpty ? nil : .string(at)
        }
        if !asking {
            f["at"] = latest(before)
            return f
        }
        f["error"] = text(view["evidence"]?.objectValue, "error").map { .string($0) }
        var known = before["known"]?.objectValue ?? [:]
        if let last = before["view"]?.objectValue, !asksAgain(last) {
            known = ["view": .object(last)]
            known["at"] = before["at"]
        }
        if !known.isEmpty {
            known["at"] = latest(known)
            f["known"] = .object(known)
        }
        return f
    }

    /// Open, or not known to be anything else.
    private static func isOpenPr(_ pr: [String: JSONValue]) -> Bool {
        !pr.isEmpty && ["", "OPEN"].contains(text(pr, "state") ?? "")
    }

    private static func asksAgain(_ view: [String: JSONValue]) -> Bool { text(view, "next_action") == "refresh" }

    /// nil when it's missing or empty.
    private static func text(_ o: [String: JSONValue]?, _ k: String) -> String? {
        o?[k]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
    }

    public static func overviewRepo(_ dir: String, _ known: QueueOverviewIn) -> QueueOverviewRepo {
        var out = QueueOverviewRepo()
        let units = overviewUnits(dir, known.items)
        let unitById = Dictionary(units.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // Its PR: what's known now, else what was when cortlandd last looked.
        func prOf(_ u: QueueOverviewUnit) -> [String: JSONValue] {
            if u.prUrl.isEmpty { return [:] }
            var pr = known.pr(u.prUrl)
            if pr.isEmpty { pr = known.facts[u.id]?.objectValue?["pr"]?.objectValue ?? [:] }
            if text(pr, "url") != u.prUrl { pr = ["url": .string(u.prUrl)] }
            let n = prNumber(u.prUrl)
            if (pr["number"]?.intValue ?? 0) == 0, n != 0 { pr["number"] = .number(Double(n)) }
            return pr
        }
        // One that merged or was closed isn't shown.
        func openPr(_ u: QueueOverviewUnit?) -> JSONValue? {
            guard let u else { return nil }
            let pr = prOf(u)
            return isOpenPr(pr) ? .object(pr) : nil
        }

        // The stacks as queue_list gives them, for the panel's view to count:
        // accepted work with what git and GitHub last said of it.
        var stacks: [JSONValue] = []
        for u in units {
            var st: [String: JSONValue] = ["id": .string(u.id), "title": .string(u.title)]
            if u.loose { st["loose"] = .bool(true) } else { st["items"] = .array(u.items.map { .string($0) }) }
            if u.ready.ready && !u.ready.dismissed {
                let fact = known.facts[u.id]?.objectValue ?? [:]
                if fact["key"]?.stringValue != u.key {
                    out.unknown.append(u.id)
                } else if fact["gone"]?.boolValue != true {
                    var ready = stackReadyJSON(u.ready, items: known.items)
                    ready["merged"] = .bool(fact["merged"]?.boolValue == true)
                    st["ready"] = .object(ready)
                    let pr = prOf(u)
                    if var status = text(fact, "status") {
                        // Closed since cortlandd looked: it needs the person again.
                        if status == "published" && text(pr, "state") == "CLOSED" { status = "closed" }
                        st["integration"] = .object([
                            "status": .string(status), "next_action": .string(text(fact, "next_action") ?? ""), "pr": .object(pr),
                            "base": .object(["waits": .string(text(fact, "waits") ?? "")]),
                        ])
                    }
                }
            }
            if !u.loose || st["ready"] != nil { stacks.append(.object(st)) }
        }

        // Each open PR, with the view its next step comes from. Not one whose
        // card you closed: nobody follows it any more.
        var prs: [JSONValue] = []
        for u in units where !u.prUrl.isEmpty && !(u.ready.ready && u.ready.dismissed) {
            let fact = known.facts[u.id]?.objectValue ?? [:]
            if fact["key"]?.stringValue != u.key {
                if !out.unknown.contains(u.id) { out.unknown.append(u.id) }
                continue
            }
            guard let view = fact["view"], let pr = openPr(u) else { continue }
            var o: [String: JSONValue] = ["id": .string(u.id), "title": .string(u.title), "loose": .bool(u.loose), "pr": pr,
                                          "integration": view]
            if let last = fact["known"]?.objectValue, let view = last["view"] {
                var said: [String: JSONValue] = ["integration": view]
                said["at"] = last["at"]
                o["known"] = .object(said)
            }
            o["error"] = fact["error"]
            prs.append(.object(o))
        }

        let ordered = panelOrder(known.items)
        let view = QueuePanel.view(items: ordered.map { .object(toJSON($0)) }, stacks: stacks, nowMs: known.nowMs)
        let proposals: [JSONValue] = loadProposals(dir).compactMap { p in
            guard case .success(let preview) = proposalPreview(p) else { return nil }
            return .object(["id": .string(p.id), "title": preview["title"] ?? .string("")])
        }

        // What each needs, as its card says it.
        var needs: [String: JSONValue] = [:]
        var ready: [JSONValue] = []
        for card in (view["needs"]?.arrayValue ?? []).compactMap(\.objectValue) {
            let role = text(card, "role") ?? "", id = text(card, "id") ?? "", meta = JSONValue.string(text(card, "meta") ?? "")
            if role == "stack_ready" {
                if text(card["next"]?.objectValue, "status") == "published" { continue }  // its PR is open
                var r: [String: JSONValue] = ["id": .string(id), "title": .string(text(card, "title") ?? ""),
                                              "loose": .bool(card["loose"]?.boolValue == true), "text": meta]
                if let pr = openPr(unitById[id]) {
                    r["pr"] = pr
                } else if let said = known.facts[id]?.objectValue?["view"]?.objectValue,
                          text(said["pr"]?.objectValue, "state") == unitById[id].flatMap({ text(prOf($0), "state") }) {
                    // Not a view from before its PR was closed.
                    r["integration"] = .object(said)
                }
                ready.append(.object(r))
            } else if role != "stack_held" && text(card, "kind") != "Unsent" {
                let kind = role == "blocked" ? text(card, "blocked_kind") ?? role : role
                needs[id] = .object(["kind": .string(kind), "text": meta])
            }
        }

        let byId = Dictionary(known.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var open: [JSONValue] = []
        for it in ordered where it.state != .done && it.state != .dropped {
            var o: [String: JSONValue] = ["id": .string(it.id), "title": .string(it.title), "state": .string(it.state.rawValue)]
            let unit = unitById[unitIdOf(it, known.items)]
            if !it.stack.isEmpty {
                let title = unit?.title ?? ""
                o["stack"] = .object(["id": .string(it.stack), "title": .string(title.isEmpty ? it.stack : title)])
                // A fix is at the phase it fixes, however deep.
                let phases = unit?.phases ?? []
                var at = it.id
                var seen: Set<String> = []
                while !phases.contains(at), seen.insert(at).inserted, let next = byId[at]?.fixOf { at = next }
                if let n = phases.firstIndex(of: at) {
                    o["phase"] = .object(["number": .number(Double(n + 1)), "total": .number(Double(phases.count))])
                }
            }
            if !it.fixOf.isEmpty { o["fix_of"] = .string(it.fixOf) }
            if !it.task.isEmpty {
                let step = known.step(it)
                if !step.isEmpty { o["step"] = .object(step) }
            }
            o["needs"] = needs[it.id]
            if !it.unsent.isEmpty { o["unsent"] = .string(it.unsentNote) }
            o["pr"] = openPr(unit)
            open.append(.object(o))
        }

        let count = QueuePanel.attention(counts: view["counts"]?.objectValue ?? [:], proposals: proposals.count)
        out.open = !open.isEmpty || !prs.isEmpty || count > 0
        out.json = ["needs_you": .number(Double(count)), "items": .array(open)]
        if !ready.isEmpty { out.json["ready"] = .array(ready) }
        if !prs.isEmpty { out.json["prs"] = .array(prs) }
        if !proposals.isEmpty { out.json["proposals"] = .array(proposals) }
        if !known.errors.isEmpty { out.json["errors"] = .array(known.errors.map { .string($0) }) }
        return out
    }

    /// A name for each repository: its folder's, with as many of the folders
    /// above it as it takes to tell it from the others ("work/api", "home/api").
    public static func repoLabels(_ roots: [String]) -> [String: String] {
        let parts = Dictionary(roots.map { ($0, cleanPath($0).split(separator: "/")) }, uniquingKeysWith: { a, _ in a })
        return parts.reduce(into: [:]) { out, one in
            let (root, mine) = one
            let same = parts.filter { $0.key != root }.map { zip(mine.reversed(), $0.value.reversed()).prefix { $0 == $1 }.count }
            let n = (same.max() ?? 0) + 1
            out[root] = n > mine.count ? root : mine.suffix(n).joined(separator: "/")
        }
    }
}
