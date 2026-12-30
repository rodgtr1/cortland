import CortlandDaemonProtocol
import Foundation

// The queue panel's tracks view (docs/queue.md in the Linux repository,
// "Queue panel: the tracks view"; queue::panelView in src/queue.cpp there),
// shaped from what queue_list returns: `items` in panel order and their
// `stacks`. Returns
//   needs:  Stack ready / Ready for PR cards (role stack_ready), then held
//           stacks (stack_held, each draft fix to Mark ready or drop), then
//           review, blocked and stale items as cards, then unsent messages
//   tracks: one per stack with an open item {stack, title, done, total,
//           fixes_done, fixes_total, progress, worker, stations, lead_pane?}
//   loose:  items in no stack, as stations, each with its fixes (depth);
//           an accepted one too while it waits for its base to have a PR
//   units:  the draggable rows in display order
//   past:   finished runs, newest first
//   counts: {review, reviewing, blocked, stale, running, checking, open,
//           startable, stack_ready, pr_open, stack_held, with_lead, unsent, past}
// A station is its item plus label, status, brief (its step alone, for a
// narrow row) and headline (the drawer's: its step with the whole item's
// time), both only when queue_list gave its `step`, pr_label ("PR #7", when its stack or
// it has a PR), role (done | review | blocked |
// stale | running | waiting | draft) and dot (filled | halo | ring | dashed).
public enum QueuePanel {
    public typealias Object = [String: JSONValue]

    // MARK: - Small helpers

    /// "14m", "1h 05m" from seconds.
    public static func minutesText(_ secs: Int) -> String {
        let mins = max(0, secs / 60)
        if mins < 60 { return "\(mins)m" }
        return "\(mins / 60)h " + String(format: "%02d", mins % 60) + "m"
    }

    /// "14m", "1h 05m" from an ISO time to `nowMs`; empty for no time.
    public static func elapsedText(_ isoStart: String, nowMs: Int64) -> String {
        guard let start = Queue.clockTime(isoStart) else { return "" }
        return minutesText(Int((Double(nowMs) / 1000 - start.timeIntervalSince1970).rounded(.down)))
    }

    static func capitalized(_ s: String) -> String { s.isEmpty ? s : s.prefix(1).uppercased() + s.dropFirst() }

    /// The badge's count: Needs you's cards (items in review, blocked or
    /// stale, stacks ready for their PR), plus plans agents proposed.
    public static func attention(counts: Object, proposals: Int) -> Int {
        proposals + ["review", "blocked", "stale", "stack_ready"].reduce(0) { $0 + (counts[$1]?.intValue ?? 0) }
    }

    /// What an item is done when, as its drawer says it: that part of its
    /// spec, else its `done_when`, else that its checks pass.
    public static func doneWhen(spec: String, field: String) -> String {
        var level = 0
        var fenced = false
        var out: [String] = []
        for line in spec.components(separatedBy: "\n") {
            if line.range(of: #"^\s*(```|~~~)"#, options: .regularExpression) != nil { fenced.toggle() }
            let heading = fenced ? 0 : line.range(of: #"^#{1,6}(?=\s)"#, options: .regularExpression).map { line[$0].count } ?? 0
            if level > 0 {
                if heading > 0 && heading <= level { break }
                out.append(line)
            } else if heading > 0, line.range(of: #"^#+\s+(done when|how to tell it['’]?s done|definition of done)\b"#,
                                              options: [.regularExpression, .caseInsensitive]) != nil {
                level = heading
            }
        }
        let section = out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !section.isEmpty { return section }
        let field = field.trimmingCharacters(in: .whitespacesAndNewlines)
        return field.isEmpty || field.lowercased() == "verify" ? "The repository's checks pass." : field
    }

    // MARK: - The view

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    public static func view(items: [JSONValue], stacks: [JSONValue], nowMs: Int64, defaultWorker: String = "",
                            runnerOn: Bool = true, gh: Bool = true) -> Object {
        var byId: [String: Object] = [:]
        var order: [String] = []
        for v in items {
            guard let o = v.objectValue, let id = o["id"]?.stringValue, !id.isEmpty else { continue }
            if byId[id] == nil { order.append(id) }
            byId[id] = o
        }
        var stackById: [String: Object] = [:]
        var stackOrder: [String] = []
        for v in stacks {
            guard let st = v.objectValue else { continue }
            let id = st["id"]?.stringValue ?? ""
            if stackById[id] == nil { stackOrder.append(id) }
            stackById[id] = st
        }
        func str(_ o: Object?, _ k: String) -> String { o?[k]?.stringValue ?? "" }
        func stackTitle(_ sid: String) -> String {
            let t = str(stackById[sid], "title")
            return t.isEmpty ? sid : t
        }
        // "PR #7" for a stack's PR (or a loose item's, whose unit is its id), else empty.
        func prLabel(_ unit: String) -> String {
            let st = stackById[unit]
            let url = str(st, "pr_url").isEmpty ? str(byId[unit], "pr_url") : str(st, "pr_url")
            let n = st?["integration"]?.objectValue?["pr"]?.objectValue?["number"]?.intValue
                ?? st?["ready"]?.objectValue?["pr_number"]?.intValue
                ?? st?["held"]?.objectValue?["pr_number"]?.intValue
                ?? Queue.prNumber(url)
            return n > 0 ? "PR #\(n)" : ""
        }
        func isDropped(_ id: String) -> Bool { str(byId[id], "state") == "dropped" }
        // A stack's items as stackReady has them: those it lists, then others naming it.
        func membersOf(_ sid: String) -> [String] {
            var ids: [String] = []
            for v in stackById[sid]?["items"]?.arrayValue ?? [] {
                let id = v.stringValue ?? ""
                if str(byId[id], "stack") == sid && !ids.contains(id) { ids.append(id) }
            }
            for id in order where str(byId[id], "stack") == sid && !ids.contains(id) { ids.append(id) }
            return ids
        }
        // A fix is one whose owner is in its stack, dropped or not.
        func isStackFix(_ id: String) -> Bool {
            let o = byId[id]
            let sid = str(o, "stack"), f = str(o, "fix_of")
            return !sid.isEmpty && !f.isEmpty && str(byId[f], "stack") == sid
        }

        struct Tree {
            var roots: [String] = []
            var parent: [String: String] = [:]
            var kids: [String: [String]] = [:]
            /// What hangs under `id`, each right after what it fixes, with its depth.
            func under(_ id: String) -> [(String, Int)] {
                var out: [(String, Int)] = []
                var todo: [(String, Int)] = []
                func push(_ at: String, _ depth: Int) {
                    for f in (kids[at] ?? []).reversed() { todo.append((f, depth)) }
                }
                push(id, 1)
                while let next = todo.popLast() {
                    out.append(next)
                    push(next.0, next.1 + 1)
                }
                return out
            }
        }
        func treeOf(_ sid: String, withDropped: Bool) -> Tree {
            var t = Tree()
            var members = membersOf(sid)
            if !withDropped { members.removeAll(where: isDropped) }
            for id in members where isStackFix(id) {
                var seen: Set<String> = [id]
                var at = str(byId[id], "fix_of")
                while !withDropped && isDropped(at) && isStackFix(at) && !seen.contains(at) {
                    seen.insert(at)
                    at = str(byId[at], "fix_of")
                }
                if members.contains(at) && !seen.contains(at) { t.parent[id] = at }
            }
            // A circle is cut at its first item.
            for id in members {
                var seen: Set<String> = []
                var at = t.parent[id] ?? ""
                while !at.isEmpty && at != id && !seen.contains(at) {
                    seen.insert(at)
                    at = t.parent[at] ?? ""
                }
                if at == id { t.parent.removeValue(forKey: id) }
            }
            for id in members where t.parent[id] == nil { t.roots.append(id) }
            for id in withDropped ? members : order {
                if let p = t.parent[id], members.contains(id) { t.kids[p, default: []].append(id) }
            }
            return t
        }
        var treeById: [String: Tree] = [:]
        var numberOf: [String: Int] = [:]
        var fixedPhase: [String: Int] = [:]
        for sid in stackOrder {
            let t = treeOf(sid, withDropped: false)
            var n = 0
            for id in t.roots where !isStackFix(id) {
                n += 1
                numberOf[id] = n
                for (fid, _) in t.under(id) { fixedPhase[fid] = n }
            }
            treeById[sid] = t
        }
        // A fix's name in its row: "Fix: <owner's title>" says nothing of the fix.
        func fixLabel(_ id: String) -> String {
            let o = byId[id]
            let title = str(o, "title"), ownerId = str(o, "fix_of")
            let owner = byId[ownerId]
            let (bare, n) = Queue.withoutFix(title)
            let generated = n > 1 || (n == 1 && (bare == str(owner, "title") || bare == ownerId))
            if title.isEmpty || generated {
                let s = str(o, "fix_summary")
                if !s.isEmpty { return s }
            }
            if title.isEmpty { return id }
            if n <= 1 { return title }
            if owner == nil { return "Fix: \(bare)" }
            let of = str(owner, "fix_summary")
            return "Fix for \(ownerId): \(of.isEmpty ? bare : of)"
        }
        func shortName(_ id: String) -> String {
            guard let o = byId[id] else { return id }
            if isStackFix(id) {
                if isDropped(id) { return "the dropped fix \(id)" }
                if let n = fixedPhase[id] { return "the phase \(n) fix \(id)" }
                return "the fix \(id)"
            }
            if !str(o, "stack").isEmpty && isDropped(id) { return "the dropped phase \(id)" }
            if let n = numberOf[id], !str(o, "stack").isEmpty { return "phase \(n)" }
            return str(o, "fix_of").isEmpty ? str(o, "title") : fixLabel(id)
        }
        // When a draft fix of a stack runs.
        func timingOf(_ id: String) -> String {
            let o = byId[id]
            guard str(o, "state") == "draft", isStackFix(id) else { return "" }
            func stateOf(_ x: String) -> QueueState? { byId[x].map { QueueState(rawValue: str($0, "state")) ?? .draft } }
            var after = (o?["after"]?.arrayValue ?? []).compactMap(\.stringValue)
            let listed = (stackById[str(o, "stack")]?["items"]?.arrayValue ?? []).compactMap(\.stringValue)
            var before = ""
            if let owner = listed.firstIndex(of: str(o, "fix_of")), let from = listed.firstIndex(of: id), from > owner {
                let slot = Queue.fixSlot(listed, owner: owner, from: from, after: after, stateOf: stateOf,
                                         isFix: { !str(byId[$0], "fix_of").isEmpty })
                if let target = slot.target { before = listed[target] }
                after = slot.after
            }
            let checksDo = str(o, "after_mode") == "checks"
            var waits: [String] = []
            for a in after {
                guard let d = byId[a] else { return "Can't start: \(a) isn't in the queue" }
                let st = stateOf(a) ?? .draft
                if st == .dropped { return "Can't start: \(a) was dropped" }
                if st == .done || (checksDo && st == .review && str(d, "checks") == "pass") { continue }
                waits.append("\(shortName(a)) (\(st == .review ? "in review" : st.rawValue))")
            }
            let wait = "aits for " + waits.joined(separator: " and ")
            if before.isEmpty { return waits.isEmpty ? "Can run once marked ready" : "W" + wait }
            return "Once marked ready, " + (waits.isEmpty ? "" : "w" + wait + ", then ") + "runs before " + shortName(before)
        }
        func workerOf(_ o: Object?) -> String {
            let w = str(o, "worker")
            return Queue.shortWorker(w.isEmpty ? defaultWorker : w)
        }
        func role(_ o: Object?) -> String {
            switch str(o, "state") {
            case "done": return "done"
            case "review": return "review"
            case "blocked": return "blocked"
            case "stale": return "stale"
            case "running", "checking": return "running"
            case "draft": return "draft"
            default: return "waiting"
            }
        }
        func dotOf(_ r: String) -> String {
            switch r {
            case "done", "running": return "filled"
            case "review", "blocked", "stale": return "halo"
            case "draft": return "dashed"
            default: return "ring"
            }
        }
        // Its current step in its timeline's words (QueueTimeline.swift); what
        // only its state says follows its times. `soFar`: with the whole item's
        // time. No step (an older cortlandd): its state's own words.
        func statusOf(_ o: Object, soFar: Bool = false) -> String {
            let st = str(o, "state")
            let now = o["step"]?.objectValue ?? [:]
            let step = now.isEmpty ? "" : soFar ? Queue.stepHeadline(now, nowMs)
                : Queue.stepLine(now, at: Date(timeIntervalSince1970: Double(nowMs) / 1000))
            let fixOf = str(o, "fix_of")
            switch st {
            case "running":
                var e = ""
                let since = Queue.clockTime(str(o, "running_since"))
                let ran = o["ran_secs"]?.intValue ?? 0
                if since != nil || ran > 0 {
                    let now = Double(nowMs) / 1000
                    e = minutesText(ran + (since.map { max(0, Int(now - $0.timeIntervalSince1970)) } ?? 0))
                }
                if e.isEmpty { e = elapsedText(str(o, "started"), nowMs: nowMs) }
                let round = o["review_round"]?.intValue ?? 0
                let verb = round > 0 ? "Revising (round \(round + 1))" : "Running"
                var out = !step.isEmpty ? step : e.isEmpty ? verb : "\(verb) · \(e)"
                let shells = o["shells"]?.intValue ?? 0
                if shells > 0 {
                    out += shells == 1 ? " · waiting on 1 background shell" : " · waiting on \(shells) background shells"
                }
                let n = o["auto_resumes"]?.intValue ?? 0
                if n > 0 { out += n == 1 ? " · Recovered once" : n == 2 ? " · Recovered twice" : " · Recovered \(n) times" }
                return out
            case "checking":
                let waiting = str(o, "waiting")
                let line = waiting.range(of: "\\d+ of \\d+ in line", options: .regularExpression).map { String(waiting[$0]) }
                if !step.isEmpty { return line.map { "\(step) · \($0)" } ?? step }
                if waiting.isEmpty { return "Checking" }
                if o["waits_for_window"]?.boolValue == true { return "Checking · waiting for a window" }
                if let line { return "Checking · waiting its turn, \(line)" }
                return "Checking · waiting its turn"
            case "review":
                let checks = str(o, "checks")
                if str(o, "agent_review") == "reviewing" { return step.isEmpty ? "Agent reviewing\u{2026}" : step }
                if !str(o, "lead_asked").isEmpty { return step.isEmpty ? "With its lead" : step }
                let limit = str(o, "timed_out")
                if !limit.isEmpty { return step.isEmpty ? "Timed out after \(limit)" : "\(step) · timed out after \(limit)" }
                let what = step.isEmpty ? "Review" : step
                let v = Queue.verdictLabel(str(o, "verdict"))
                if !v.isEmpty { return "\(what) · agent: \(v)" }
                if checks == "pass" { return "\(what) · checks pass" }
                if checks == "fail" { return "\(what) · checks failing" }
                if checks == "none" { return "\(what) · no checks" }
                let reason = str(o, "reason")
                return reason.isEmpty ? what : "\(what) · \(reason)"
            case "blocked":
                if !step.isEmpty {
                    let onItsWay = !str(o, "lead_asked").isEmpty && str(o, "lead_delivered").isEmpty
                    return onItsWay ? "\(step) · on its way to the lead" : step
                }
                switch str(o, "blocked_kind") {
                case "prompt": return "Blocked · at a prompt"
                case "sandbox": return "Blocked · sandbox denied"
                case "limit": return "Blocked · usage limit"
                case "idle": return "Blocked · idle without reporting"
                case "api_error": return "Blocked · API error"
                case "login": return "Blocked · not logged in"
                default: break
                }
                if !str(o, "lead_asked").isEmpty {
                    return str(o, "lead_delivered").isEmpty ? "Blocked · on its way to the lead" : "Blocked · asked the lead"
                }
                return "Blocked · asks you"
            case "stale": return (step.isEmpty ? "Stale" : step) + " · base changed"
            case "done": return "Done"
            case "dropped": return "Dropped"
            case "draft": return fixOf.isEmpty ? "Draft" : "Draft · fix for \(shortName(fixOf))"
            default:
                let waiting = str(o, "waiting")
                if waiting.isEmpty { return runnerOn ? "Ready" : "Waiting for the runner" }
                // Ids named as the panel names them (an id in a branch's name stays).
                var out = ""
                var last = waiting.startIndex
                let re = try? NSRegularExpression(pattern: "(?<!/)\\bq[a-z0-9]{4}\\b")
                let ns = waiting as NSString
                for m in re?.matches(in: waiting, range: NSRange(location: 0, length: ns.length)) ?? [] {
                    guard let r = Range(m.range, in: waiting) else { continue }
                    out += waiting[last..<r.lowerBound] + shortName(String(waiting[r]))
                    last = r.upperBound
                }
                out += waiting[last...]
                return capitalized(out)
            }
        }
        func agentReviewing(_ o: Object?) -> Bool { str(o, "state") == "review" && str(o, "agent_review") == "reviewing" }
        func station(_ id: String) -> Object {
            var s = byId[id] ?? [:]
            let r = role(s)
            s["role"] = .string(r)
            s["dot"] = .string(agentReviewing(s) ? "filled" : dotOf(r))
            s["status"] = .string(statusOf(s))
            if let step = s["step"]?.objectValue, ["running", "checking", "review", "blocked", "stale"].contains(str(s, "state")) {
                s["brief"] = .string(str(step, "text"))
                s["headline"] = .string(statusOf(s, soFar: true))
            }
            s["where"] = .string(str(s, "stack").isEmpty ? "Loose item" : stackTitle(str(s, "stack")))
            s["worker_short"] = .string(workerOf(s))
            let pr = prLabel(str(s, "stack").isEmpty ? id : str(s, "stack"))
            if !pr.isEmpty { s["pr_label"] = .string(pr) }
            var label = str(s, "title")
            if let n = numberOf[id], !str(s, "stack").isEmpty { label = "\(n) · \(Queue.withoutPhase(label))" }
            if !str(s, "fix_of").isEmpty && numberOf[id] == nil {
                label = fixLabel(id)
                s["fix_label"] = .string(label)
                let t = timingOf(id)
                if !t.isEmpty { s["timing"] = .string(t) }
            }
            s["label"] = .string(label)
            return s
        }
        // An item's own card: its id and PR before where it is, as a long stack title can be cut.
        func itemCard(_ id: String) -> Object {
            var card = station(id)
            let parts = [id, str(card, "pr_label"), str(card, "where")]
            card["where"] = .string(parts.filter { !$0.isEmpty }.joined(separator: " · "))
            return card
        }
        func withFixLabels(_ card: Object) -> Object {
            var card = card
            var fixes: [JSONValue] = []
            for v in card["fixes"]?.arrayValue ?? [] {
                var f = v.objectValue ?? [:]
                if byId[str(f, "id")] != nil { f["fix_label"] = .string(fixLabel(str(f, "id"))) }
                fixes.append(.object(f))
            }
            if !fixes.isEmpty { card["fixes"] = .array(fixes) }
            return card
        }

        var counts: [String: Int] = [:]
        for k in ["review", "blocked", "stale", "running", "checking", "open", "startable", "stack_ready", "pr_open",
                  "stack_held", "with_lead", "reviewing", "unsent"] { counts[k] = 0 }
        var needs: [Object] = []
        for id in order {
            let o = byId[id]!
            let r = role(o)
            let st = str(o, "state")
            if st == "running" || st == "checking" { counts[st, default: 0] += 1 }
            if r != "done" && st != "dropped" { counts["open", default: 0] += 1 }
            if st == "ready" && (o["startable"]?.boolValue ?? str(o, "waiting").isEmpty) { counts["startable", default: 0] += 1 }
            let unsent = !str(o, "unsent").isEmpty && r != "done" && st != "dropped"
            let waitsOnYou = r == "review" || r == "blocked" || r == "stale"
            let reviewing = waitsOnYou && agentReviewing(o)
            let withLead = waitsOnYou && !reviewing && r != "stale" && !str(o, "lead_asked").isEmpty
            if reviewing { counts["reviewing", default: 0] += 1 }
            if withLead { counts["with_lead", default: 0] += 1 }
            let ownCard = waitsOnYou && !reviewing && !withLead
            if unsent && !ownCard {
                counts["unsent", default: 0] += 1
                var card = itemCard(id)
                card["kind"] = .string("Unsent")
                card["meta"] = .string(str(o, "unsent_note"))
                card["unsent_pane"] = .string(str(o, "unsent_pane"))
                needs.append(card)
                continue
            }
            if !ownCard { continue }
            counts[r, default: 0] += 1
            var card = itemCard(id)
            card["kind"] = .string(capitalized(r))
            var meta = ""
            if r == "review" {
                var parts: [String] = []
                let checks = str(o, "checks")
                let explain = o["checks_explain"]?.objectValue ?? [:]
                let explained = (checks == "fail" || checks == "pass") && !explain.isEmpty
                    && explain["cleared"]?.boolValue != true && !(explain["headline"]?.stringValue ?? "").isEmpty
                parts.append(explained ? explain["headline"]?.stringValue ?? ""
                    : checks == "pass" ? "Checks pass" : checks == "fail" ? "Checks failing"
                    : checks == "none" ? "No checks" : str(o, "reason"))
                if explained { card["checks_explain"] = .object(explain) }
                let verdict = Queue.verdictLabel(str(o, "verdict"))
                if !verdict.isEmpty {
                    if checks == "pass" && !explained { parts[0] = "Checks passed" }
                    let model = str(o, "review_model")
                    parts.append(model.isEmpty ? "reviewed by agent: \(verdict)" : "reviewed by agent (\(model)): \(verdict)")
                    card["signoff"] = .string(str(o, "verdict_text"))
                    card["verdict"] = .string(str(o, "verdict"))
                }
                if !str(o, "lead_note").isEmpty { card["lead_note"] = .string(str(o, "lead_note")) }
                // On its own line: a held accept's text has it too, but that text can be cut.
                if !str(o, "weakened_text").isEmpty { card["weakened"] = .string(str(o, "weakened_text")) }
                if !str(o, "diff").isEmpty { parts.append(str(o, "diff")) }
                parts.append(workerOf(o))
                meta = parts.filter { !$0.isEmpty }.joined(separator: " · ")
            } else {
                meta = str(o, "reason")
                if !str(o, "lead_note").isEmpty { card["lead_note"] = .string(str(o, "lead_note")) }
                if meta.isEmpty && r == "stale" { meta = "Its base changed: retry or drop it." }
            }
            card["meta"] = .string(meta)
            if unsent {
                card["unsent_note"] = .string(str(o, "unsent_note"))
                card["unsent_pane"] = .string(str(o, "unsent_pane"))
            }
            needs.append(card)
        }
        // Accepted loose items that can't have a PR until their base can, and what
        // each waits for: nothing for you to do, so a station and no card.
        var waitsForBase: [String: String] = [:]
        // A stack whose phases are all accepted: one card for its PR.
        var sortedNeeds: [JSONValue] = []
        for v in stacks {
            guard let st = v.objectValue else { continue }
            let ready = withFixLabels(st["ready"]?.objectValue ?? [:])
            if ready.isEmpty || ready["dismissed"]?.boolValue == true || ready["merged"]?.boolValue == true { continue }
            let sid = str(st, "id")
            let loose = st["loose"]?.boolValue == true
            let phases = ready["phases"]?.arrayValue?.count ?? 0
            let fixes = ready["fixes"]?.arrayValue?.count ?? 0
            let open = ready["open_fixes"]?.intValue ?? 0
            var parts = [loose ? "Accepted" : phases == 1 ? "1 phase accepted" : "\(phases) phases accepted"]
            if fixes > 0 { parts.append((fixes == 1 ? "1 fix" : "\(fixes) fixes") + (open > 0 ? " (\(open) open)" : "")) }
            let ev = ready["evidence"]?.intValue ?? 0
            if ev > 0 { parts.append(ev == 1 ? "1 evidence file" : "\(ev) evidence files") }
            let uncommitted = ready["uncommitted"]?.arrayValue ?? []
            var left: [JSONValue] = []
            for u in uncommitted {
                let uid = u.objectValue?["id"]?.stringValue ?? ""
                if byId[uid] != nil { left.append(.object(station(uid))) }
            }
            if !uncommitted.isEmpty { parts.append("\(uncommitted.count) with uncommitted changes") }
            let integ = st["integration"]?.objectValue ?? [:]
            if str(integ, "status") == "merged" { continue }
            let next = integ.isEmpty ? [:] : QueueNext.nextStep(integ, gh: gh)
            if loose && str(next, "status") == "waiting" && (integ["pr"]?.objectValue ?? [:]).isEmpty {
                waitsForBase[sid] = str(integ["base"]?.objectValue, "waits")
                continue
            }
            let onPr = str(next, "status") == "published"
            // The card's first line has the PR's number, so the meta line leaves it out.
            let pr = prLabel(sid)
            if !next.isEmpty {
                let headline = str(next, "headline")
                parts.append(pr.isEmpty || !headline.hasPrefix(pr + " ") ? headline : "PR" + headline.dropFirst(pr.count))
            } else if !str(ready, "pr_url").isEmpty {
                parts.append(ready["pr_current"]?.boolValue == true ? "PR opened" : "PR opened, branch changed since")
            }
            let onto = str(next, "onto").isEmpty ? str(ready, "base") : str(next, "onto")
            var card: Object = [
                "id": .string(sid), "stack": .string(sid), "title": .string(stackTitle(sid)), "role": .string("stack_ready"),
                "kind": .string(onPr ? "\(pr.isEmpty ? "PR" : pr) open" : loose ? "Ready for PR" : "Stack ready"), "loose": .bool(loose),
                "where": .string("\(sid) · " + (onPr ? "onto \(onto)" : "\(pr.isEmpty ? "one PR" : pr) onto \(str(ready, "base"))")),
                "meta": .string(parts.joined(separator: " · ")), "ready": .object(ready), "items": .array(left),
            ]
            if !next.isEmpty {
                card["integration"] = .object(integ)
                card["next"] = .object(next)
            }
            // The latest phase an agent approved: its verdict, cut to three
            // lines, in the review card's callout.
            let approved = (ready["phases"]?.arrayValue ?? []).compactMap(\.objectValue).last {
                QueueVerdict(name: str($0, "verdict")) == .accept
                    && !str($0, "verdict_text").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if let approved {
                let lines = str(approved, "verdict_text").split(whereSeparator: \.isNewline).filter {
                    !$0.trimmingCharacters(in: .whitespaces).isEmpty
                }
                card["signoff"] = .string(lines.prefix(3).joined(separator: "\n"))
                card["verdict"] = .string(QueueVerdict.accept.rawValue)
            }
            sortedNeeds.append(.object(card))
            counts[onPr ? "pr_open" : "stack_ready", default: 0] += 1
        }
        // Held by a draft fix nobody marked ready: one card naming each draft.
        for v in stacks {
            guard let st = v.objectValue else { continue }
            let held = withFixLabels(st["held"]?.objectValue ?? [:])
            if held.isEmpty { continue }
            let sid = str(st, "id")
            var drafts: [JSONValue] = []
            for fv in held["fixes"]?.arrayValue ?? [] {
                let f = fv.objectValue ?? [:]
                guard f["pending"]?.boolValue == true else { continue }
                let fid = str(f, "id")
                var d: Object = ["id": .string(fid), "title": .string(str(f, "title")), "fix_label": .string(str(f, "fix_label")),
                                 "timing": .string(timingOf(fid)), "fix_of": .string(str(f, "fix_of")),
                                 "reason": .string(str(f, "reason")), "from_review": .bool(f["from_review"]?.boolValue == true)]
                if byId[fid] != nil { d["station"] = .object(station(fid)) }
                drafts.append(.object(d))
            }
            if drafts.isEmpty { continue }
            let phases = held["phases"]?.arrayValue?.count ?? 0
            let fixes = held["fixes"]?.arrayValue?.count ?? 0
            let open = held["open_fixes"]?.intValue ?? 0
            let loose = st["loose"]?.boolValue == true
            var parts = [loose ? "Accepted" : phases == 1 ? "1 phase accepted" : "\(phases) phases accepted"]
            parts.append("\(fixes - open) of \(fixes) \(fixes == 1 ? "fix" : "fixes") accepted")
            let ev = held["evidence"]?.intValue ?? 0
            if ev > 0 { parts.append(ev == 1 ? "1 evidence file" : "\(ev) evidence files") }
            let prState = str(st["integration"]?.objectValue?["pr"]?.objectValue, "state")
            if !str(held, "pr_url").isEmpty && (prState.isEmpty || prState == "OPEN") {
                parts.append("its PR stays as it is until then")
            }
            let pr = prLabel(sid)
            let waits = drafts.count == 1 ? "a draft fix waits for you" : "\(drafts.count) draft fixes wait for you"
            sortedNeeds.append(.object([
                "id": .string(sid), "stack": .string(sid), "title": .string(stackTitle(sid)), "role": .string("stack_held"),
                "kind": .string(loose ? "Not ready for PR" : "Stack not ready"), "loose": .bool(loose),
                "pr_state": .string(prState),
                "where": .string([sid, pr, waits].filter { !$0.isEmpty }.joined(separator: " · ")),
                "meta": .string(parts.joined(separator: " · ")), "held": .object(held), "drafts": .array(drafts),
            ]))
            counts["stack_held", default: 0] += drafts.count
        }
        for want in ["review", "blocked", "stale"] {
            for c in needs where str(c, "role") == want && str(c, "kind") != "Unsent" { sortedNeeds.append(.object(c)) }
        }
        for c in needs where str(c, "kind") == "Unsent" { sortedNeeds.append(.object(c)) }

        // Loose items as trees.
        func looseOwner(_ id: String) -> String {
            let o = byId[id]
            let f = str(o, "fix_of")
            guard !f.isEmpty, let owner = byId[f], str(o, "stack").isEmpty, str(owner, "stack").isEmpty,
                  str(o, "state") != "dropped", str(owner, "state") != "dropped" else { return "" }
            return f
        }
        var looseFixesOf: [String: [String]] = [:]
        for id in order {
            let f = looseOwner(id)
            if !f.isEmpty { looseFixesOf[f, default: []].append(id) }
        }
        func fixesItself(_ id: String) -> Bool {
            var seen: Set<String> = []
            var at = looseOwner(id)
            while !at.isEmpty && !seen.contains(at) {
                if at == id { return true }
                seen.insert(at)
                at = looseOwner(at)
            }
            return false
        }
        var placedLoose: Set<String> = []
        var tracks: [JSONValue] = [], loose: [JSONValue] = [], units: [JSONValue] = []
        var seenStacks: Set<String> = []
        for id in order {
            let o = byId[id]
            let sid = str(o, "stack")
            if sid.isEmpty {
                if placedLoose.contains(id) || (!looseOwner(id).isEmpty && !fixesItself(id)) { continue }
                var tree: [(String, Int)] = []
                var todo: [(String, Int)] = [(id, 0)]
                var inTree: Set<String> = []
                var anyOpen = false
                while let (at, depth) = todo.popLast() {
                    if inTree.contains(at) { continue }
                    inTree.insert(at)
                    tree.append((at, depth))
                    let st = str(byId[at], "state")
                    if st != "done" && st != "dropped" { anyOpen = true }
                    for f in (looseFixesOf[at] ?? []).reversed() { todo.append((f, depth + 1)) }
                }
                let waits = waitsForBase[id]
                if !anyOpen && waits == nil { continue }
                placedLoose.formUnion(inTree)
                var fixes: [JSONValue] = []
                var ids: [String] = []
                for (at, depth) in tree {
                    ids.append(at)
                    if depth == 0 { continue }
                    var f = station(at)
                    f["depth"] = .number(Double(depth))
                    fixes.append(.object(f))
                }
                var s = station(id)
                if let waits {
                    s["role"] = .string("waiting")
                    s["dot"] = .string(dotOf("waiting"))
                    s["status"] = .string("Accepted · " + (waits.isEmpty ? "waits for its base" : waits.prefix(1).lowercased() + waits.dropFirst()))
                }
                s["fixes"] = .array(fixes)
                loose.append(.object(s))
                units.append(.object(["item": .string(id), "items": .array(ids.map { .string($0) })]))
                continue
            }
            if seenStacks.contains(sid) { continue }
            seenStacks.insert(sid)
            let tree = treeById[sid] ?? treeOf(sid, withDropped: false)
            let listed = membersOf(sid)
            var stations: [JSONValue] = []
            var phases = 0, phasesDone = 0, fixCount = 0, fixesDone = 0
            var all: [String] = []
            func count(_ at: String) {
                all.append(at)
                let done = str(byId[at], "state") == "done"
                if isStackFix(at) {
                    fixCount += 1
                    if done { fixesDone += 1 }
                } else {
                    phases += 1
                    if done { phasesDone += 1 }
                }
            }
            func runsBefore(_ fid: String) -> String {
                guard let i = listed.firstIndex(of: fid) else { return "" }
                for j in (i + 1)..<max(i + 1, listed.count) {
                    let ns = str(byId[listed[j]], "state")
                    if ns != "dropped" && ns != "done" { return shortName(listed[j]) }
                }
                return ""
            }
            for mid in tree.roots {
                var s = station(mid)
                count(mid)
                if isStackFix(mid) { s["is_fix"] = .bool(true) } else if let n = numberOf[mid] { s["number"] = .number(Double(n)) }
                var fixes: [JSONValue] = []
                for (fid, depth) in tree.under(mid) {
                    var fs = station(fid)
                    let of = str(fs, "fix_of")
                    fs["depth"] = .number(Double(depth))
                    fs["fix_for"] = .string(shortName(of))
                    if tree.parent[fid] != of { fs["moved_up"] = .bool(true) }
                    let b = runsBefore(fid)
                    if !b.isEmpty { fs["runs_before"] = .string(b) }
                    fixes.append(.object(fs))
                    count(fid)
                }
                s["fixes"] = .array(fixes)
                stations.append(.object(s))
            }
            let total = phases + fixCount, done = phasesDone + fixesDone
            if done == total { continue }
            let first = tree.roots.first.flatMap { byId[$0] }
            var track: Object = [
                "stack": .string(sid), "title": .string(stackTitle(sid)), "done": .number(Double(phasesDone)),
                "total": .number(Double(phases)), "fixes_done": .number(Double(fixesDone)),
                "fixes_total": .number(Double(fixCount)), "progress": .number(Double(done) / Double(total)),
                "worker": .string(workerOf(first)), "stations": .array(stations),
            ]
            if let lead = stackById[sid]?["lead_pane"] { track["lead_pane"] = lead }
            tracks.append(.object(track))
            units.append(.object(["stack": .string(sid), "items": .array(all.map { .string($0) })]))
        }

        // Past runs, newest first.
        func over(_ o: Object?) -> Bool { ["done", "dropped"].contains(str(o, "state")) }
        func pastStation(_ id: String) -> Object {
            var s = station(id)
            if str(s, "state") == "dropped" {
                s["role"] = .string("dropped")
                s["dot"] = .string("ring")
            }
            return s
        }
        var past: [Object] = []
        var pastStacks: Set<String> = []
        for id in order {
            let o = byId[id]
            let sid = str(o, "stack")
            if sid.isEmpty {
                if !over(o) || placedLoose.contains(id) { continue }
                past.append(["kind": .string("item"), "id": .string(id), "title": .string(str(o, "title")),
                             "finished": .string(str(o, "finished")), "branch": .string(str(o, "branch")),
                             "pr": .string(str(o, "pr_url").isEmpty ? str(o, "pr") : str(o, "pr_url")),
                             "stations": .array([.object(pastStation(id))])])
                continue
            }
            if pastStacks.contains(sid) { continue }
            pastStacks.insert(sid)
            let members = membersOf(sid)
            if !members.allSatisfy({ over(byId[$0]) }) { continue }
            var stations: [JSONValue] = []
            var done = 0, dropped = 0
            var finished = "", branch = ""
            for mid in members {
                let m = byId[mid]
                let f = str(m, "finished")
                if let b = Queue.clockTime(f), Queue.clockTime(finished).map({ b > $0 }) ?? true { finished = f }
                if str(m, "state") == "done" && !str(m, "branch").isEmpty { branch = str(m, "branch") }
            }
            let tree = treeOf(sid, withDropped: true)
            for mid in tree.roots {
                var s = pastStation(mid)
                if isStackFix(mid) { s["is_fix"] = .bool(true) } else if str(s, "state") == "done" { done += 1 } else { dropped += 1 }
                var fixes: [JSONValue] = []
                for (fid, depth) in tree.under(mid) {
                    var f = pastStation(fid)
                    f["depth"] = .number(Double(depth))
                    fixes.append(.object(f))
                }
                s["fixes"] = .array(fixes)
                stations.append(.object(s))
            }
            let st = stackById[sid]
            let readyBranch = str(st?["ready"]?.objectValue, "branch")
            past.append(["kind": .string("stack"), "stack": .string(sid), "id": .string(sid), "title": .string(stackTitle(sid)),
                         "finished": .string(finished), "done": .number(Double(done)), "dropped": .number(Double(dropped)),
                         "total": .number(Double(stations.count)),
                         "branch": .string(readyBranch.isEmpty ? branch : readyBranch),
                         "pr": .string(str(st, "pr_url").isEmpty ? str(st, "pr") : str(st, "pr_url")),
                         "stations": .array(stations)])
        }
        // Newest first; runs without a time last, in panel order (a stable sort).
        // Each time is read once: reading one makes a date formatter, too slow per comparison.
        past = past.enumerated().map { (offset: $0.offset, element: $0.element, at: Queue.clockTime(str($0.element, "finished"))) }
            .sorted { a, b in
                switch (a.at, b.at) {
                case let (x?, y?): return x != y ? x > y : a.offset < b.offset
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): return a.offset < b.offset
                }
            }.map(\.element)
        counts["past"] = past.count
        return [
            "needs": .array(sortedNeeds), "tracks": .array(tracks), "loose": .array(loose), "units": .array(units),
            "counts": .object(counts.mapValues { .number(Double($0)) }), "past": .array(past.map { .object($0) }),
        ]
    }
}
