import CortlandDaemonProtocol
import Foundation

// The landed-work audit (docs/queue.md in the Linux repository, "Landed
// work"; src/queueaudit.{h,cpp} there): whether every accepted revision in a
// stack, a loose item or the whole queue reached origin's default branch, at
// one named commit of it. It goes through the item files themselves, never
// the cards or tracks. Read-only, and about integration history. Pure:
// cortlandd gathers the facts; the words for a terminal are QueueNext.auditText.

public struct QueueAuditFacts {
    public var localDefault = ""
    public var defaultBranch = ""
    public var heads = QueueRemoteHeads()
    public var targetAfter = ""
    public var targetHere = false
    public var shallow = false
    public var queueMoved = false
    public var prs: [String: QueueRemotePr] = [:]
    public var before: [String: String] = [:]
    public var stacks: [QueueStack] = []
    public var errors: [String] = []
    public var now: Int64 = 0
    public var freshMs: Int64 = Queue.integrationFreshMs
    public var contains: QueueContains?
    /// Whether each commit between `base` (may be empty) and `commit` has a
    /// copy, by patch, in the default branch.
    public var copied: ((_ commit: String, _ base: String) -> Bool)?
    public init() {}
}

extension Queue {
    private struct AuditUnit {
        var id = "", title = "", prUrl = "", prBranch = "", published = ""
        var dismissed = false, known = false
    }

    private struct AuditPr {
        var url = "", label = ""
        var units: [String] = []
        var look = QueueRemotePr()
        var problem = ""
        var unanswered = false
        var usable: Bool { problem.isEmpty }
        var merged: Bool { usable && look.state == "MERGED" }
    }

    private static func auditUnitOf(_ it: QueueItem, _ items: [QueueItem]) -> String {
        let u = unitIdOf(it, items)
        return u.isEmpty ? it.id : u
    }

    private static func auditUnits(_ items: [QueueItem], _ stacks: [QueueStack]) -> [String: AuditUnit] {
        var out: [String: AuditUnit] = [:]
        for st in stacks {
            out[st.id] = AuditUnit(id: st.id, title: st.title, prUrl: trimmed(st.prUrl), prBranch: st.prBranch,
                                   published: st.publishedCommit, dismissed: !st.dismissed.isEmpty, known: true)
        }
        for it in items {
            let u = auditUnitOf(it, items)
            if u == it.id {
                out[u] = AuditUnit(id: u, title: it.title, prUrl: trimmed(it.prUrl), prBranch: it.prBranch,
                                   published: it.publishedCommit, dismissed: !it.prDismissed.isEmpty, known: true)
            } else if out[u] == nil {
                out[u] = AuditUnit(id: u)
            }
        }
        return out
    }

    /// The unit an audit of `id` covers; empty: no such stack or item.
    public static func auditUnit(_ id: String, items: [QueueItem], stacks: [QueueStack]) -> String {
        if isStackId(id) {
            if stacks.contains(where: { $0.id == id }) || items.contains(where: { $0.stack == id }) { return id }
            return ""
        }
        if let it = items.first(where: { $0.id == id }) { return auditUnitOf(it, items) }
        return ""
    }

    /// The PR URLs recorded for `unit` (empty: for every unit), each once.
    public static func auditPrUrls(_ unit: String, items: [QueueItem], stacks: [QueueStack]) -> [String] {
        var out: [String] = []
        for u in auditUnits(items, stacks).values where (unit.isEmpty || u.id == unit) && !u.prUrl.isEmpty && !out.contains(u.prUrl) {
            out.append(u.prUrl)
        }
        return out.sorted()
    }

    public static func audit(_ scope: String, items: [QueueItem], facts f: QueueAuditFacts) -> [String: JSONValue] {
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let units = auditUnits(items, f.stacks)
        let def = f.defaultBranch.isEmpty ? f.localDefault : f.defaultBranch
        func has(_ a: String, _ b: String) -> Bool? {
            if a.isEmpty || b.isEmpty { return nil }
            if a == b { return true }
            return f.contains?(a, b) ?? nil
        }
        func s7(_ s: String) -> String { String(s.prefix(7)) }
        func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }

        let target = f.heads.ok ? (f.heads.heads[f.defaultBranch] ?? "") : ""
        var evidence = "fresh", problem = ""
        var usable = false
        var next: [JSONValue] = []
        var said: Set<String> = []
        func step(_ text: String, _ command: String = "", _ url: String = "") {
            guard !said.contains(text) else { return }
            said.insert(text)
            var o: [String: JSONValue] = ["text": .string(text)]
            if !command.isEmpty { o["command"] = .string(command) }
            if !url.isEmpty { o["url"] = .string(url) }
            next.append(.object(o))
        }
        let again = "then verify again"
        if !f.heads.asked || !f.heads.ok {
            evidence = "offline"
            problem = "couldn't ask origin: \(f.heads.error.isEmpty ? "it wasn't asked" : f.heads.error)"
            step("Check the connection and the origin remote, \(again)", "git ls-remote origin")
        } else if f.now - f.heads.at > f.freshMs {
            evidence = "stale"
            problem = "origin was last asked \((f.now - f.heads.at) / 60000) min ago"
            step("Verify again")
        } else if f.defaultBranch.isEmpty || !isCommitId(target) {
            evidence = "missing"
            problem = f.defaultBranch.isEmpty ? "origin doesn't say which branch is its default" : "origin has no \(f.defaultBranch)"
            step("Set the default branch on origin, \(again)", "git ls-remote --symref origin HEAD")
        } else if !f.targetHere {
            evidence = "missing"
            problem = "origin's \(def) is at \(s7(target)), which this repository doesn't have yet"
            step("Fetch origin, \(again)", "git fetch origin")
        } else {
            usable = true
            if f.targetAfter.isEmpty {
                evidence = "missing"
                problem = "origin couldn't be asked again, so \(def) may have moved from \(s7(target))"
                step("Verify again")
            } else if f.targetAfter != target {
                evidence = "moved"
                problem = "\(def) moved from \(s7(target)) to \(s7(f.targetAfter)) during the audit"
                step("Fetch origin, \(again)", "git fetch origin")
            }
        }
        if f.queueMoved && evidence == "fresh" {
            evidence = "moved"
            problem = "the queue changed during the audit"
            step("Verify again")
        }

        // The recorded PRs.
        var prs: [AuditPr] = []
        var prAt: [String: Int] = [:]
        for u in units.values.sorted(by: { $0.id < $1.id }) where !u.prUrl.isEmpty {
            let key = normUrl(u.prUrl)
            if prAt[key] == nil {
                prAt[key] = prs.count
                var p = AuditPr()
                p.url = u.prUrl
                let n = prNumber(u.prUrl)
                p.label = n != 0 ? "PR #\(n)" : "the PR \(u.prUrl)"
                p.look = f.prs[u.prUrl] ?? QueueRemotePr()
                let l = p.look
                let settled = l.ok && l.state == "MERGED" && !l.headRefOid.isEmpty && !l.mergeCommit.isEmpty
                if !l.asked { p.problem = "GitHub wasn't asked about \(p.label)" }
                else if !l.ok { p.problem = "couldn't ask GitHub about \(p.label): \(l.error)" }
                else if !settled && f.now - l.at > f.freshMs { p.problem = "GitHub's answer about \(p.label) is out of date" }
                else if normUrl(l.url) != key || l.number != n { p.problem = "GitHub's answer for \(p.label) is another pull request (\(l.url))" }
                else if l.crossRepository { p.problem = "\(p.label)'s head is in another repository" }
                else if l.state == "MERGED" && !settled {
                    p.problem = "\(p.label) was merged, but GitHub didn't say which commit it had or which one merged it"
                }
                p.unanswered = !l.asked || !l.ok || (!settled && f.now - l.at > f.freshMs)
                prs.append(p)
            }
            let i = prAt[key]!
            prs[i].units.append(u.id)
            if prs[i].usable && !u.prBranch.isEmpty && prs[i].look.headRefName != u.prBranch {
                prs[i].problem = "\(prs[i].label)'s head is \(prs[i].look.headRefName), not the recorded \(u.prBranch)"
            }
        }
        prs.sort { a, b in
            let x = prNumber(a.url), y = prNumber(b.url)
            return x != y ? x < y : a.url < b.url
        }
        prAt = [:]
        for i in prs.indices {
            prs[i].units.sort()
            prAt[normUrl(prs[i].url)] = i
        }
        func brings(_ p: AuditPr, _ c: String, _ own: Bool, _ landed: Bool) -> Bool {
            if !p.usable || has(c, p.look.headRefOid) != true { return false }
            if !p.merged { return !landed }
            let before = f.before[p.look.mergeCommit] ?? ""
            return before.isEmpty ? own : !(has(c, before) ?? !own)
        }

        // Every item, from the files.
        struct Row {
            var it: QueueItem
            var unit = "", status = "", how = "", why = ""
            var prs: [Int] = []
        }
        var rows: [Row] = []
        var unresolved: [JSONValue] = [], excluded: [JSONValue] = [], gaps: [JSONValue] = []
        func gap(_ kind: String, _ text: String) { gaps.append(.object(["kind": .string(kind), "text": .string(text)])) }
        var stackIds: Set<String> = []
        var listedBy: [String: String] = [:]
        for st in f.stacks {
            stackIds.insert(st.id)
            for id in st.items { listedBy[id] = st.id }
        }
        func inScope(_ it: QueueItem) -> Bool { scope.isEmpty || auditUnitOf(it, items) == scope || listedBy[it.id] == scope }
        func describe(_ it: QueueItem) -> [String: JSONValue] {
            var o: [String: JSONValue] = [
                "id": .string(it.id), "title": .string(it.title),
                "kind": .string(it.fixOf.isEmpty ? (it.stack.isEmpty ? "item" : "phase") : "fix"),
                "unit": .string(auditUnitOf(it, items)), "state": .string(it.state.rawValue),
            ]
            if !it.fixOf.isEmpty { o["fix_of"] = .string(it.fixOf) }
            if let of = byId[it.fixOf], of.state == .dropped { o["under_dropped"] = .bool(true) }
            if units[auditUnitOf(it, items)]?.dismissed == true { o["dismissed"] = .bool(true) }
            if !it.acceptedCommit.isEmpty { o["accepted_commit"] = .string(it.acceptedCommit) }
            return o
        }
        var noFile: Set<String> = []
        for it in panelOrder(items) where inScope(it) {
            if !it.stack.isEmpty && !stackIds.contains(it.stack) && !noFile.contains(it.stack) {
                noFile.insert(it.stack)
                gap("missing_unit", "Stack \(it.stack)'s file is missing or unreadable: which items it had, and its PR, can't be told")
            }
            if !it.fixOf.isEmpty && byId[it.fixOf] == nil {
                gap("missing_unit", "\(it.id) fixes \(it.fixOf), whose record is gone: whether that was accepted, and its PR, can't be told")
            } else if unitIdOf(it, items).isEmpty {
                gap("missing_unit", "\(it.id)'s fix_of leads to no stack or loose item")
            }
            if let by = listedBy[it.id], !by.isEmpty, by != it.stack {
                gap("conflict", "Stack \(by) lists \(it.id), which says it's in \(it.stack.isEmpty ? "no stack" : it.stack)")
            }
            if it.state == .dropped {
                var o = describe(it)
                o["line"] = .string("\(it.id) · \(it.title): dropped"
                    + (it.acceptedCommit.isEmpty ? "" : " (it had been accepted at \(s7(it.acceptedCommit)))"))
                excluded.append(.object(o))
            } else if it.state != .done {
                var o = describe(it)
                o["line"] = .string("\(it.id) · \(it.title)\(it.fixOf.isEmpty ? "" : " (fix of \(it.fixOf))"): "
                    + (it.state == .draft ? "a draft, not marked ready" : "not accepted yet (\(it.state.rawValue))"))
                unresolved.append(.object(o))
            } else {
                rows.append(Row(it: it, unit: auditUnitOf(it, items)))
            }
        }
        for st in f.stacks where scope.isEmpty || st.id == scope {
            for id in st.items where byId[id] == nil {
                gap("missing_item", "Stack \(st.id) lists \(id), whose record is gone or unreadable: whether it was accepted can't be told")
            }
        }
        for e in f.errors { gap("unreadable", "Couldn't read \(e)") }
        if !gaps.isEmpty { step("Look at the missing or unreadable records in .cortland/queue, \(again)") }

        // Each accepted revision.
        var accepted: [JSONValue] = []
        var counts: [String: Int] = [:]
        var noRecordUnits: Set<String> = []
        var missingPrs: [JSONValue] = []
        for ri in rows.indices {
            let it = rows[ri].it
            let c = it.acceptedCommit
            let u = units[rows[ri].unit] ?? AuditUnit()
            let ownAt = u.prUrl.isEmpty ? -1 : (prAt[normUrl(u.prUrl)] ?? -1)
            func own(_ i: Int) -> Bool { i == ownAt }
            func set(_ status: String, _ why: String, _ how: String = "") {
                rows[ri].status = status
                rows[ri].why = why
                rows[ri].how = how
            }
            let branch = it.branch.isEmpty ? "its branch" : it.branch
            let card = u.dismissed ? " (its Ready for PR card was dismissed)" : " (Open PR, on its card in the Queue panel)"
            let landedHead = usable && ownAt >= 0 && prs[ownAt].merged && has(prs[ownAt].look.mergeCommit, target) == true
                ? prs[ownAt].look.headRefOid : ""
            var tip = it
            var carried: [String] = []
            if usable && isCommitId(c) {
                for x in rows where x.unit == rows[ri].unit && x.it.acceptedCommit != tip.acceptedCommit
                    && has(tip.acceptedCommit, x.it.acceptedCommit) == true {
                    tip = x.it
                }
                for x in rows where x.unit == rows[ri].unit && has(x.it.acceptedCommit, tip.acceptedCommit) == true
                    && has(x.it.acceptedCommit, target) != true && has(x.it.acceptedCommit, landedHead) != true {
                    carried.append(x.it.id)
                }
            }
            let newPr = "Open a PR from \(tip.branch.isEmpty ? branch : tip.branch) at \(s7(tip.acceptedCommit)) onto \(def), and merge it: "
                + "it has \(carried.isEmpty ? it.id : carried.joined(separator: ", "))"

            var forms = [c]
            var via: [Int] = []
            var landed = false, direct = false
            if usable && isCommitId(c) {
                direct = has(c, target) ?? false
                landed = direct
                var grew = !landed
                while grew && !landed {
                    grew = false
                    var i = 0
                    while i < prs.count && !landed {
                        defer { i += 1 }
                        let l = prs[i].look
                        if !prs[i].merged || via.contains(i) { continue }
                        var holds = false
                        for x in forms { holds = holds || has(x, l.headRefOid) == true }
                        if !holds { continue }
                        via.append(i)
                        grew = true
                        if !forms.contains(l.mergeCommit) { forms.append(l.mergeCommit) }
                        landed = has(l.mergeCommit, target) ?? false
                    }
                }
            }
            if isCommitId(c) {
                for i in prs.indices where brings(prs[i], c, own(i), direct) || (!direct && via.contains(i)) { rows[ri].prs.append(i) }
            }
            let p: AuditPr? = ownAt >= 0 ? prs[ownAt] : nil
            var other: AuditPr?
            outer: for i in prs.indices where !prs[i].usable && !own(i) {
                for id in prs[i].units where has(c, units[id]?.published ?? "") == true {
                    other = prs[i]
                    break outer
                }
            }

            if !isCommitId(c) {
                set("unverifiable", "no record of which commit was accepted, so there's nothing to look for")
                step("Check \(it.id)'s work (\(branch)) against \(def) by hand; a retry and a new accept would record its commit")
            } else if !usable {
                set("unknown", "not looked for")
            } else if direct {
                set("landed", u.prUrl.isEmpty ? "in \(def)'s history; no PR is recorded for it" : "in \(def)'s history", "ancestry")
            } else if landed {
                let path = via.map { "\(prs[$0].label) had it and was merged into \(prs[$0].look.baseRefName) as \(s7(prs[$0].look.mergeCommit))" }
                set("landed", "\(path.joined(separator: "; ")), which is in \(def)'s history", "pr")
            } else if has(c, target) == nil {
                set("unknown", "this repository doesn't have \(s7(c)), so it can't be looked for")
                step("Get \(it.id)'s accepted commit back, \(again)", "git fetch origin \(c)")
            } else if f.shallow {
                set("unknown", "not found, but this repository's history is cut short (a shallow clone)")
                step("Fetch the whole history, \(again)", "git fetch --unshallow origin")
            } else if let p, !p.usable {
                let ask = p.unanswered
                set(ask ? "unknown" : "unverifiable", "not in \(def)'s history, and \(p.problem): a squash merge can't be ruled out")
                step(ask ? "See that gh can read \(p.label), \(again)" : "Look at \(p.label) by hand",
                     ask ? "gh pr view \(p.url)" : "", p.url)
            } else if let other {
                set("unknown", "not in \(def)'s history; \(other.problem)")
                step("See that gh can read \(other.label), \(again)", "gh pr view \(other.url)", other.url)
            } else if f.copied?(c, it.baseCommit) == true {
                set("unverifiable", "not in \(def)'s history, but each of its commits has an identical change there: probably rebased or "
                    + "cherry-picked, which nothing ties to the accepted \(s7(c))")
                step("Compare \(it.id)'s accepted commits with their copies in \(def) by hand", "git cherry -v \(target) \(c)")
            } else if let lastVia = via.last {
                let last = prs[lastVia]
                let into = last.look.baseRefName, asCommit = s7(last.look.mergeCommit)
                if into == def {
                    set("unverifiable", "\(last.label) had it and was merged into \(def) as \(asCommit), which isn't in \(def) at \(s7(target)): "
                        + "\(def) may have been rewritten since")
                    step("Find out what became of \(asCommit) (\(last.label)'s merge) in \(def)", "", last.url)
                } else {
                    set("absent", "\(last.label) was merged into \(into), not \(def), and \(def) doesn't have that merge (\(asCommit))")
                    if let h = f.heads.heads[into] {
                        step("Open a PR from \(into) onto \(def), and merge it: it has work that was merged there and not into \(def)",
                             "git log --oneline \(target)..\(h)")
                    } else {
                        step("\(newPr) (origin no longer has \(into))")
                    }
                }
            } else if !rows[ri].prs.isEmpty {
                var on = prs[rows[ri].prs[0]]
                for i in rows[ri].prs where prs[i].look.state == "OPEN" { on = prs[i] }
                let into = on.look.baseRefName
                if on.look.state == "OPEN" {
                    set("absent", "on \(on.label), which is open, not merged")
                    step(into == def ? "Merge \(on.label) into \(def)" : "Merge \(on.label) into \(into), then bring \(into) into \(def)", "", on.url)
                } else {
                    set("absent", "\(on.label) had it and was closed without merging")
                    step("Reopen \(on.label) and merge it, or open a new PR for \(it.id)", "", on.url)
                }
            } else if let p, p.look.state == "MERGED" {
                let head = s7(p.look.headRefOid)
                switch has(p.look.headRefOid, c) {
                case nil:
                    set("unknown", "\(p.label) was merged at \(head), which this repository doesn't have to compare with")
                    step("Get \(p.label)'s head, \(again)", "git fetch origin refs/pull/\(p.look.number)/head", p.url)
                case true?:
                    set("absent", "\(p.label) was merged at \(head), before this was accepted")
                    step(newPr)
                case false?:
                    set("unverifiable", "\(p.label) was merged at \(head), which neither has \(s7(c)) nor comes before it: its branch was "
                        + "rewritten, or went on without this")
                    step("Compare \(it.id)'s accepted commit with what \(p.label) merged, by hand", "git diff \(c) \(p.look.headRefOid)", p.url)
                }
            } else if let p {
                set("absent", p.look.state == "OPEN" ? "not on \(p.label), which is open"
                    : "\(p.label) was closed without merging, and without it")
                if p.look.state == "OPEN" {
                    step("Push to PR for \(rows[ri].unit) (on its card in the Queue panel), then merge \(p.label)", "", p.url)
                } else {
                    step(newPr)
                }
            } else {
                set("no_record", "not in \(def)'s history, and no PR is recorded for it: never published, or squashed or rewritten by hand, "
                    + "which can't be told apart")
                step(newPr + card + "; if it was merged by hand, compare the two", "git log --oneline \(target)..\(tip.acceptedCommit)")
            }
            counts[rows[ri].status, default: 0] += 1

            var o = describe(it)
            o["status"] = .string(rows[ri].status)
            o["why"] = .string(rows[ri].why)
            if !rows[ri].how.isEmpty { o["how"] = .string(rows[ri].how) }
            o["pr_record"] = .string(!u.known ? "unit_missing" : u.prUrl.isEmpty ? "missing" : "recorded")
            o["prs"] = .array(rows[ri].prs.map { .string(prs[$0].url) })
            let fix = it.fixOf.isEmpty ? "" : " (fix of \(it.fixOf)\(o["under_dropped"] != nil ? ", which was dropped" : ""))"
            o["line"] = .string("\(it.id) · \(it.title)\(fix) at \(isCommitId(c) ? s7(c) : "no commit"): \(rows[ri].why)")
            accepted.append(.object(o))
            if u.prUrl.isEmpty && !noRecordUnits.contains(rows[ri].unit) {
                noRecordUnits.insert(rows[ri].unit)
                let ids = rows.filter { $0.unit == rows[ri].unit }.map { $0.it.id }
                missingPrs.append(.object(["unit": .string(rows[ri].unit), "items": .array(ids.map { .string($0) }),
                                           "line": .string("\(rows[ri].unit): no PR recorded (\(ids.joined(separator: ", ")))")]))
            }
        }

        // PR coverage, apart from what landed.
        var prsOut: [JSONValue] = []
        for i in prs.indices {
            let p = prs[i]
            let covers = rows.filter { $0.prs.contains(i) }.map { $0.it.id }
            let recorded = scope.isEmpty || p.units.contains(scope)
            if !recorded && covers.isEmpty { continue }
            var o: [String: JSONValue] = ["url": .string(p.url), "units": .array(p.units.map { .string($0) }),
                                          "covers": .array(covers.map { .string($0) })]
            let n = prNumber(p.url)
            if n != 0 { o["number"] = .number(Double(n)) }
            if p.look.ok {
                o["state"] = .string(p.look.state)
                o["base"] = .string(p.look.baseRefName)
                o["head"] = .string(p.look.headRefOid)
                if !p.look.mergeCommit.isEmpty { o["merge_commit"] = .string(p.look.mergeCommit) }
            }
            var line: String
            if !p.usable {
                o["problem"] = .string(p.problem)
                line = p.problem
            } else {
                let what = p.merged ? "merged into \(p.look.baseRefName)" : "\(p.look.state.lowercased()), onto \(p.look.baseRefName)"
                line = "\(p.label), \(what); has \(covers.isEmpty ? "none of the accepted work" : covers.joined(separator: ", "))"
            }
            o["line"] = .string(line)
            prsOut.append(.object(o))
        }

        // What it comes to.
        let n = rows.count
        let inCount = counts["landed"] ?? 0, absent = counts["absent"] ?? 0
        let unsure = n - inCount - absent
        let fresh = evidence == "fresh"
        let at = "\(def) at \(target.isEmpty ? "an unknown commit" : s7(target))"
        let all = n == 1 ? "The one accepted item" : "All \(n) accepted items"
        var outcome: String, headline: String
        if !fresh {
            outcome = "unverified"
            headline = "Can't verify: \(problem)"
        } else if absent != 0 {
            outcome = "outstanding"
            headline = "\(absent) of \(n) accepted \(absent == 1 ? "items isn't" : "items aren't") in \(at)"
            if n == 1 { headline = "The one accepted item isn't in \(at)" }
            if unsure != 0 { headline += "; \(unsure) more can't be verified" }
        } else if unsure != 0 || !gaps.isEmpty {
            outcome = "unverified"
            headline = unsure != 0 ? "\(unsure) of \(n) accepted items can't be verified in \(at)"
                : "Can't verify everything: \(count(gaps.count, "record is", "records are")) missing or unreadable"
        } else if n == 0 {
            outcome = "nothing_accepted"
            headline = "Nothing is accepted yet"
        } else if !unresolved.isEmpty {
            outcome = "landed_open"
            headline = "\(all) reached \(at); \(count(unresolved.count, "item is", "items are")) unresolved"
        } else {
            outcome = "all_clear"
            headline = "\(all) reached \(at)"
        }
        if !unresolved.isEmpty { step("Finish or drop what's unresolved, \(again)") }
        var tone = outcome == "all_clear" ? "done" : outcome == "nothing_accepted" ? "sub" : "blocked"
        if outcome == "landed_open" { tone = "needs" }

        var ev: [String: JSONValue] = ["state": .string(evidence)]
        if !problem.isEmpty { ev["problem"] = .string(problem) }
        if f.heads.asked { ev["checked_at"] = .string(isoAt(f.heads.at)) }
        var t: [String: JSONValue] = ["branch": .string(def)]
        if !target.isEmpty { t["commit"] = .string(target) }
        if !f.defaultBranch.isEmpty && f.defaultBranch != f.localDefault { t["local_default"] = .string(f.localDefault) }
        func num(_ x: Int) -> JSONValue { .number(Double(x)) }
        let cs: [String: JSONValue] = [
            "accepted": num(n), "landed": num(inCount), "absent": num(absent), "no_record": num(counts["no_record"] ?? 0),
            "unverifiable": num(counts["unverifiable"] ?? 0), "unknown": num(counts["unknown"] ?? 0),
            "unresolved": num(unresolved.count), "excluded": num(excluded.count),
        ]
        let su = units[scope] ?? AuditUnit()
        let scopeObj: [String: JSONValue] = scope.isEmpty ? ["kind": .string("repository")]
            : ["kind": .string(isStackId(scope) ? "stack" : "item"), "id": .string(scope), "title": .string(su.title)]
        return [
            "scope": .object(scopeObj), "outcome": .string(outcome), "all_clear": .bool(outcome == "all_clear"),
            "headline": .string(headline), "tone": .string(tone), "target": .object(t), "evidence": .object(ev),
            "counts": .object(cs), "accepted": .array(accepted), "unresolved": .array(unresolved), "excluded": .array(excluded),
            "gaps": .array(gaps), "prs": .array(prsOut), "missing_prs": .array(missingPrs), "next": .array(next),
            "note": .string("About integration history: whether each accepted commit reached \(def), not whether something reverted it "
                + "since. Runs removed from Past runs aren't in the queue's files any more, so they aren't here."),
        ]
    }
}
