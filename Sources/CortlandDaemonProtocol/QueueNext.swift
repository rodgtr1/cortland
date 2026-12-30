import Foundation

// The next step for a stack's (or a loose item's) accepted work, from its
// integration view (docs/queue.md in the Linux repository, "Integration" and
// "The next step"; src/queuenext.{h,cpp} there). The queue panel's card, the
// item drawer and `cortland-ctl queue integration` all say it through these,
// so they agree. JSON only, so cortland-ctl uses it without the queue's core.
public enum QueueNext {
    private static func str(_ o: [String: JSONValue], _ k: String) -> String { o[k]?.stringValue ?? "" }
    private static func obj(_ o: [String: JSONValue], _ k: String) -> [String: JSONValue] { o[k]?.objectValue ?? [:] }
    private static func short7(_ s: String) -> String { s.isEmpty ? "nothing" : String(s.prefix(7)) }

    /// Where an item's accepted commit is, in words.
    static func whereText(_ inWhere: String, hasPr: Bool) -> String {
        switch inWhere {
        case "merged": return "merged"
        case "other_branch": return "merged into another branch"
        case "on_pr": return "on the PR"
        case "published": return "published, by Cortland's record"
        case "no": return hasPr ? "not on the PR" : "not published"
        case "unknown": return "unknown"
        case "not_accepted": return "not accepted yet"
        default: return inWhere
        }
    }

    /// What happened to checks GitHub cancelled or couldn't start, when none
    /// failed: a headline, and what more there is to say.
    private static func stoppedText(_ stopped: [[String: JSONValue]]) -> (headline: String, note: String) {
        let noRunner = stopped.filter { str($0, "stopped") == "no_runner" }
        let others = stopped.filter { str($0, "stopped") != "no_runner" }.map { str($0, "name") }
        if noRunner.isEmpty {
            return ("CI was cancelled · \(others[0])" + (others.count > 1 ? " +\(others.count - 1)" : ""), "")
        }
        let systems = Set(noRunner.map { str($0, "runner") })
        let system = systems.count == 1 ? systems.first! : ""
        return ("GitHub couldn't find a \(system.isEmpty ? "" : system + " ")runner",
                others.isEmpty ? "Your tests never started. Nothing is wrong with the code."
                    : "Also cancelled: \(others.joined(separator: ", "))")
    }

    /// What a fix's agent is doing, in words, from an integration view's
    /// `fix_agent` or a `queue_activity` event's `agent`: {state, text, tone
    /// (run, needs or sub), since?}, or empty with nothing to say. `commits`:
    /// it has some to accept, so a turn that ended isn't a wait.
    static func fixAgentLine(_ agent: [String: JSONValue], commits: Bool) -> [String: JSONValue] {
        let state = str(agent, "state")
        var out: [String: JSONValue] = ["state": .string(state)]
        switch state {
        case "working":
            let doing = str(agent, "text")
            var text = commits ? "The fix's agent is still working" : "An agent is fixing it"
            if !doing.isEmpty && !(commits && doing == "Working") { text += " · \(doing)" }
            (out["text"], out["tone"]) = (.string(text), .string("run"))
        case "waiting":
            if commits && agent["ended"]?.boolValue == true { return [:] }
            (out["text"], out["tone"]) = (.string("The fix's agent is waiting for you"), .string("needs"))
        default:  // no hook has said, or an older cortlandd
            return ["state": .string("unknown"), "text": .string("An agent is open on this fix"), "tone": .string("sub")]
        }
        if !str(agent, "since").isEmpty { out["since"] = agent["since"] }
        return out
    }

    /// The line under `next` (a `nextStep`); empty for none. `live`: the fix's
    /// agent as cortlandd's last event had it (empty: its pane closed), newer
    /// than `next`; nil when none came.
    public static func agentLine(_ next: [String: JSONValue], live: [String: JSONValue]?) -> [String: JSONValue] {
        guard let said = next["agent"]?.objectValue else { return [:] }
        guard let live else { return said }
        if live.isEmpty { return [:] }
        return fixAgentLine(live, commits: str(next, "status") == "fix_commits" && str(next, "action") != "go_to_agent")
    }

    /// The agent is at the fix, so nothing is the person's to do.
    public static func agentAtWork(_ line: [String: JSONValue], _ next: [String: JSONValue]) -> Bool {
        str(line, "state") == "working" && str(next, "action") == "go_to_agent"
    }

    /// An agent's line with how long that has gone on: "… · Running the checks · 4m".
    public static func agentText(_ line: [String: JSONValue], nowMs: Int64) -> String {
        guard let ms = ownTime(line, nowMs: nowMs), ms >= 60_000 else { return str(line, "text") }
        return "\(str(line, "text")) · \(stepTime(ms))"
    }

    /// {status, headline, tone, reason, pr?, onto?, remains, action, label,
    /// enabled, note?, problem?, view_url?, expect_commit?, expect_base?, ci?,
    /// merge?, also?, update?, agent?}. `action` is the one thing to do, never
    /// more; `update` offers Update branch beside it. `agent`: what its fix's
    /// open agent is doing (`fixAgentLine`), while there's something to fix or
    /// commits to accept; empty when it has no line.
    public static func nextStep(_ v: [String: JSONValue], gh: Bool = true) -> [String: JSONValue] {
        let status = str(v, "status")
        let next = str(v, "next_action")
        let pr = obj(v, "pr")
        let base = obj(v, "base")
        let hasPr = !str(pr, "url").isEmpty
        let number = pr["number"]?.intValue ?? 0
        let prLabel = number != 0 ? "PR #\(number)" : "the PR"
        var out: [String: JSONValue] = ["status": .string(status), "reason": .string(str(v, "reason"))]
        if hasPr {
            var p: [String: JSONValue] = ["label": .string(number != 0 ? "PR #\(number)" : "PR"), "url": .string(str(pr, "url"))]
            if !str(pr, "branch").isEmpty { p["branch"] = .string(str(pr, "branch")) }
            if !str(pr, "base").isEmpty { p["onto"] = .string(str(pr, "base")) }
            if !str(pr, "state").isEmpty { p["state"] = .string(str(pr, "state")) }
            out["pr"] = .object(p)
        }
        let onto = hasPr && !str(pr, "base").isEmpty ? str(pr, "base") : str(base, "onto")
        if !onto.isEmpty { out["onto"] = .string(onto) }

        var remains: [JSONValue] = []
        var missing = 0
        for x in v["outstanding"]?.arrayValue ?? [] {
            let o = x.objectValue ?? [:]
            let kind = str(o, "kind") == "fix" ? "fix" : "phase"
            var r: [String: JSONValue] = ["id": .string(str(o, "id")), "kind": .string(kind), "title": .string(str(o, "title")),
                                          "in": .string(str(o, "in"))]
            if !str(o, "why").isEmpty { r["why"] = .string(str(o, "why")) }
            var line = str(o, "title").isEmpty ? str(o, "id") : "\(str(o, "id")) · \(str(o, "title"))"
            if kind == "fix" { line += " (fix)" }
            let elsewhere = str(o, "in") == "other_branch"
            if !elsewhere { missing += 1 }
            line += ": " + ((elsewhere || str(o, "in") == "not_accepted") && !str(o, "why").isEmpty
                ? str(o, "why") : whereText(str(o, "in"), hasPr: hasPr))
            r["line"] = .string(line)
            remains.append(.object(r))
        }
        out["remains"] = .array(remains)
        func accepted(_ n: Int) -> String { n == 1 ? "1 accepted item" : "\(n) accepted items" }

        var headline = "", tone = "", action = "", label = "", note = ""
        var enabled = false
        var rerunProblem = "", ciFailed = false
        switch status {
        case "in_progress":
            headline = "In progress"
            tone = "sub"
        case "waiting":
            headline = hasPr
                ? "\(prLabel) was merged into \(str(pr, "base").isEmpty ? "an unknown branch" : str(pr, "base")), not \(str(obj(v, "target"), "branch"))"
                : "Waiting for its base"
            tone = "blocked"
        case "not_published":
            headline = onto.isEmpty ? "Not on a PR yet" : "Not on a PR yet · onto \(onto)"
            tone = "needs"
        case "published":
            headline = "\(prLabel) has everything accepted"
            tone = "done"
        case "outstanding":
            headline = next == "open_new_pr" ? "\(prLabel) merged without \(accepted(missing))" : "\(prLabel) is missing \(accepted(missing))"
            tone = next == "open_new_pr" ? "blocked" : "needs"
        case "fix_commits":
            headline = str(obj(v, "fix"), "text")
            tone = "needs"
        case "merged":
            headline = "Merged"
            tone = "done"
        case "closed":
            headline = "\(prLabel) was closed without merging"
            tone = "blocked"
        case "diverged":
            headline = "\(hasPr ? prLabel : "Its branch") changed outside Cortland"
            tone = "blocked"
        default:
            headline = next == "retry" ? "No record of what was accepted"
                : next == "refresh" ? "Unknown until checked" : "Unknown: this repository can't tell"
            tone = "blocked"
        }

        switch next {
        case "open_pr":
            action = "open_pr"
            label = "Open PR"
            enabled = gh
        case "push_to_pr":
            let foreign = v["external_push"]?.boolValue ?? false
            action = foreign ? "preview_push" : "push_to_pr"
            label = foreign ? "Preview update" : "Update PR"
            enabled = gh
            if foreign { note = "Someone else pushed to \(prLabel)'s branch: preview what's there before updating it" }
        case "refresh":
            action = "refresh"
            label = "Refresh"
            enabled = true
        case "none":
            action = hasPr ? "view_pr" : "none"
            if hasPr {
                label = "View PR"
                enabled = true
            }
        case "wait":
            action = "wait"
        case "open_new_pr":
            action = "open_new_pr"
            note = "\(prLabel) is merged: Update PR can't add to it, and Cortland doesn't open a second PR for the same "
                + "work. Open a new PR for what remains yourself."
        case "retry":
            action = "retry"
            note = "Retry the item named, then accept it again: nothing is published without a recorded commit"
        case "resolve":
            action = "resolve"
            note = "Cortland won't update it: look at \(hasPr ? prLabel : "the branch") and origin yourself, then refresh"
        default:
            action = "none"
        }
        let merge = obj(v, "candidate")
        if str(merge, "action") == "start_fix" && ["open_pr", "push_to_pr", "preview_push"].contains(action) {
            headline = str(merge, "headline")
            tone = "blocked"
            action = "start_fix"
            label = str(merge, "label")
            enabled = true
            note = ""
        }
        if status == "published" {
            let into = onto.isEmpty ? str(obj(v, "target"), "branch") : onto
            let head = str(pr, "head"), tried = str(merge, "state")
            let current = !head.isEmpty && (head == str(obj(v, "accepted"), "commit") || head == str(v, "updated_head"))
            let ci = current ? obj(pr, "ci") : [:]
            if !ci.isEmpty { out["ci"] = .object(ci) }
            let ciState = str(ci, "state"), github = str(pr, "merge_state")
            let conflict = tried == "conflict"
                || ((merge.isEmpty || tried == "unknown") && current && str(pr, "mergeable") == "CONFLICTING")
            if conflict {
                headline = tried == "conflict" ? str(merge, "headline") : "Conflict with \(into)"
                tone = "blocked"
                action = "start_fix"
                label = "Fix with an agent"
            } else if ciState == "fail" {
                let failing = (ci["checks"]?.arrayValue ?? []).compactMap { $0.objectValue }.filter { str($0, "state") == "fail" }
                // Those GitHub cancelled or couldn't start say nothing of the code: one that failed comes first.
                let stopped = failing.filter { !str($0, "stopped").isEmpty }
                let failed = failing.filter { str($0, "stopped").isEmpty }.map { str($0, "name") }
                tone = "blocked"
                enabled = gh
                rerunProblem = failing.map { str($0, "rerun_error") }.first { !$0.isEmpty } ?? ""
                if failed.isEmpty && !stopped.isEmpty {
                    (headline, note) = stoppedText(stopped)
                    action = "rerun_ci"
                    label = "Re-run CI"
                } else {
                    headline = "CI failed · \(failed.first ?? "")"
                    if failed.count > 1 { headline += " +\(failed.count - 1)" }
                    action = "start_fix"
                    label = "Fix with an agent"
                    ciFailed = true
                    if github == "BEHIND" {
                        note = "\(into) has moved since this run and may have fixed it already: try updating \(prLabel)'s branch "
                            + "from \(into) first"
                    }
                }
            } else if ciState == "pending" {
                headline = "CI running"
                tone = "run"
            } else if ciState == "pass" {
                let why = github == "BLOCKED" ? "GitHub blocks the merge"
                    : github == "BEHIND" ? "Behind \(into)" : github == "DRAFT" ? "Draft" : "Ready to merge"
                headline = "All checks passed · \(why)"
            }
        }
        if action == "start_fix" && !str(v, "fix_pane").isEmpty {
            action = "go_to_agent"
            label = "Go to agent"
            enabled = true
            out["pane"] = .string(str(v, "fix_pane"))
        }
        if !str(v, "fix_pane").isEmpty && (action == "go_to_agent" || status == "fix_commits") {
            out["agent"] = .object(fixAgentLine(obj(v, "fix_agent"), commits: action != "go_to_agent"))
        }
        // A conflict needs no gh to be fixed.
        if (["open_pr", "push_to_pr", "preview_push", "rerun_ci"].contains(action) || (action == "start_fix" && !enabled)) && !gh {
            note = (action == "rerun_ci" && !note.isEmpty ? note + " " : "") + "\(label) needs the GitHub CLI (gh) on cortlandd's PATH"
        }
        if v["publishing"]?.boolValue == true {
            action = "publishing"
            label = hasPr ? "Updating PR\u{2026}" : "Opening PR\u{2026}"
            enabled = false
            note = "Cortland is pushing the branch and asking GitHub. This shows the PR when it's done"
        } else if enabled && action != "view_pr" && !str(v, "publish_error").isEmpty {
            out["problem"] = .string("The last try failed: \(str(v, "publish_error"))")
        }
        if action == "rerun_ci" { out["problem"] = rerunProblem.isEmpty ? nil : .string("Re-run CI failed: \(rerunProblem)") }
        // A check that failed may only be flaky: the person chooses, and the fix comes first.
        if ciFailed && action == "start_fix" {
            var also: [String: JSONValue] = ["action": .string("rerun_ci"), "label": .string("Re-run CI"), "enabled": .bool(gh)]
            if !rerunProblem.isEmpty { also["problem"] = .string("Re-run CI failed: \(rerunProblem)") }
            out["also"] = .object(also)
        }
        // Not while an agent works on a fix: that couldn't be pushed over GitHub's merge.
        if status == "published" && str(pr, "merge_state") == "BEHIND" && gh && str(v, "fix_pane").isEmpty && action != "publishing" {
            let updating = pr["updating"]?.boolValue == true, refused = str(pr, "update_error")
            var update: [String: JSONValue] = ["action": .string("update_branch"), "enabled": .bool(!updating),
                                               "label": .string(updating ? "Updating branch\u{2026}" : "Update branch")]
            if !refused.isEmpty { update["problem"] = .string("Update branch failed: \(refused)") }
            out["update"] = .object(update)
        }
        if ["open_pr", "push_to_pr", "preview_push"].contains(action) {
            // A fix's commits: the tip it's shown with is what gets accepted.
            let commit = status == "fix_commits" ? str(obj(v, "fix"), "tip") : str(obj(v, "accepted"), "commit")
            if !commit.isEmpty { out["expect_commit"] = .string(commit) }
            if !onto.isEmpty { out["expect_base"] = .string(onto) }
        }
        if hasPr && (action == "view_pr" || status == "published" || status == "merged") { out["view_url"] = .string(str(pr, "url")) }
        if !merge.isEmpty { out["merge"] = .object(merge) }
        out["headline"] = .string(headline)
        out["tone"] = .string(tone)
        out["action"] = .string(action)
        out["label"] = .string(label)
        out["enabled"] = .bool(enabled)
        if !note.isEmpty { out["note"] = .string(note) }
        return out
    }

    /// The view as text for a terminal: a heading line, then PR, accepted,
    /// published, what remains, why, next and evidence, one per line.
    public static func integrationText(_ v: [String: JSONValue], gh: Bool = true) -> String {
        let n = nextStep(v, gh: gh)
        let kind = str(v, "kind") == "loose" ? "item" : "stack"
        var out = "\(str(v, "title")) (\(kind) \(str(v, "unit"))): \(str(n, "headline"))\n"
        func line(_ key: String, _ text: String) {
            guard !text.isEmpty else { return }
            let k = key.isEmpty ? "" : key + ":"
            out += "  \(k.padding(toLength: max(10, k.count), withPad: " ", startingAt: 0)) \(text)\n"
        }
        line("Status", str(v, "status"))
        let pr = obj(v, "pr")
        if !str(pr, "url").isEmpty {
            var bits: [String] = []
            if !str(pr, "branch").isEmpty { bits.append("head \(str(pr, "branch"))") }
            if !str(pr, "base").isEmpty { bits.append("onto \(str(pr, "base"))") }
            if !str(pr, "state").isEmpty { bits.append(str(pr, "state").lowercased()) }
            let number = pr["number"]?.intValue ?? 0
            line("PR", "\(number != 0 ? "#\(number) " : "")\(str(pr, "url"))\(bits.isEmpty ? "" : " (\(bits.joined(separator: ", ")))")")
        } else if !str(n, "onto").isEmpty {
            line("PR", "none yet; Open PR goes onto \(str(n, "onto"))")
        } else if !str(obj(v, "base"), "waits").isEmpty {
            line("PR", "none yet: \(str(obj(v, "base"), "waits"))")
        }
        let a = obj(v, "accepted")
        if !a.isEmpty { line("Accepted", "\(str(a, "branch")) at \(short7(str(a, "commit"))) (\(str(a, "item")))") }
        let p = obj(v, "published")
        if !p.isEmpty {
            line("Published", str(p, "at").isEmpty ? short7(str(p, "commit")) : "\(short7(str(p, "commit"))) at \(str(p, "at"))")
        }
        if v["remote_head"] != nil {
            line("Origin", "\(str(pr, "branch")) is at \(short7(str(v, "remote_head")))"
                + (v["external_push"]?.boolValue == true ? " (pushed from elsewhere)" : ""))
        }
        let remains = n["remains"]?.arrayValue ?? []
        for (i, r) in remains.enumerated() { line(i == 0 ? "Remains" : "", str(r.objectValue ?? [:], "line")) }
        if remains.isEmpty { line("Remains", "nothing") }
        line("Why", str(v, "reason"))
        let ci = obj(n, "ci")["checks"]?.arrayValue ?? []
        for (i, c) in ci.enumerated() {
            let o = c.objectValue ?? [:]
            line(i == 0 ? "CI" : "", "- \(str(o, "name")): \(str(o, "summary"))")
        }
        let m = obj(v, "candidate")
        if !m.isEmpty {
            line("Merge", str(m, "headline"))
            for f in m["files"]?.arrayValue ?? [] { line("", "- " + str(f.objectValue ?? [:], "line")) }
            for c in m["checks"]?.arrayValue ?? [] {
                let o = c.objectValue ?? [:]
                let reason = str(o, "reason")
                line("", "- \(str(o, "name")): \(reason.isEmpty ? str(o, "state") : reason)")
            }
            line("", str(m, "reason"))
            line("", str(m, "expected"))
            line("", str(m, "note"))
            let unit = str(v, "unit"), act = str(m, "action")
            switch act {
            case "check": line("", "\(str(m, "label")): cortland-ctl queue check-merge \(unit)")
            case "cancel": line("", "\(str(m, "label")): cortland-ctl queue check-merge \(unit) --cancel")
            case "refresh": line("", "Refresh: cortland-ctl queue integration \(unit) --refresh")
            case "start_fix": line("", "\(str(m, "label")): from its card in the Queue panel")
            default: break
            }
        }
        let action = str(n, "action")
        let nextText: String
        switch action {
        case "open_pr", "push_to_pr", "preview_push":
            nextText = "\(str(n, "label")), from its card in the Queue panel (cortland-ctl doesn't publish)"
        case "start_fix" where n["also"] != nil:
            nextText = "Fix with an agent or Re-run CI, from its card in the Queue panel (nothing is pushed)"
        case "start_fix": nextText = "Fix with an agent, from its card in the Queue panel (nothing is pushed)"
        case "go_to_agent": nextText = "Go to agent, from its card in the Queue panel: its fix is under way in pane \(str(n, "pane"))"
        case "rerun_ci": nextText = "Re-run CI, from its card in the Queue panel (cortland-ctl doesn't re-run it)"
        case "refresh": nextText = "Refresh: cortland-ctl queue integration \(str(v, "unit")) --refresh"
        case "view_pr": nextText = "nothing to do (View PR: \(str(pr, "url")))"
        case "publishing": nextText = "wait: its PR is being opened or updated now"
        case "wait": nextText = "wait: \(str(v, "reason"))"
        case "none": nextText = "nothing to do"
        case "open_new_pr": nextText = "a new PR for what remains, by hand (nothing is pushed)"
        case "retry": nextText = "retry the item named, then accept it again (nothing is pushed)"
        default: nextText = "resolve it by hand (nothing is pushed)"
        }
        line("Next", nextText)
        line("", str(n, "note"))
        line("", str(n, "problem"))
        line("", str(obj(n, "also"), "problem"))
        line("", str(obj(n, "update"), "problem"))
        let ev = obj(v, "evidence")
        if !ev.isEmpty {
            var e = str(ev, "state")
            if let age = ev["age_secs"]?.doubleValue {
                e += ", checked \(Int64(age)) s ago"
            } else if e == "missing" {
                e += ", not checked yet"
            }
            if !str(ev, "error").isEmpty { e += ": " + str(ev, "error") }
            line("Evidence", e)
        }
        return out
    }

    /// The landed-work audit as text for a terminal.
    public static func auditText(_ a: [String: JSONValue]) -> String {
        var out = ""
        let scope = obj(a, "scope")
        let id = str(scope, "id")
        out += "\(id.isEmpty ? "Whole queue" : "\(str(scope, "title")) (\(str(scope, "kind")) \(id))"): \(str(a, "headline"))\n"
        let target = obj(a, "target"), ev = obj(a, "evidence")
        out += "  Target:   origin's \(str(target, "branch")) at \(str(target, "commit").isEmpty ? "an unknown commit" : str(target, "commit"))\n"
        out += "  Evidence: \(str(ev, "state"))\(str(ev, "checked_at").isEmpty ? "" : ", checked " + str(ev, "checked_at"))\n"
        func section(_ title: String, _ lines: [String]) {
            guard !lines.isEmpty else { return }
            out += "\n\(title) (\(lines.count))\n"
            for l in lines { out += "  \(l)\n" }
        }
        func lines(_ key: String, _ field: String = "line", _ status: String = "") -> [String] {
            (a[key]?.arrayValue ?? []).compactMap { v -> String? in
                let o = v.objectValue ?? [:]
                return status.isEmpty || str(o, "status") == status ? str(o, field) : nil
            }
        }
        section("Not landed", lines("accepted", "line", "absent"))
        section("Not found, no PR recorded", lines("accepted", "line", "no_record"))
        section("Can't be verified", lines("accepted", "line", "unverifiable"))
        section("Unknown", lines("accepted", "line", "unknown"))
        section("Records missing", lines("gaps", "text"))
        section("Unresolved", lines("unresolved"))
        section("Landed", lines("accepted", "line", "landed"))
        section("Left out", lines("excluded"))
        section("PRs (having a commit isn't landing it)", lines("prs"))
        section("No PR recorded", lines("missing_prs"))
        var next: [String] = []
        for v in a["next"]?.arrayValue ?? [] {
            let o = v.objectValue ?? [:]
            var t = str(o, "text")
            if !str(o, "url").isEmpty { t += "\n      " + str(o, "url") }
            if !str(o, "command").isEmpty { t += "\n      $ " + str(o, "command") }
            next.append(t)
        }
        section("Next, yours to do", next)
        out += "\n\(str(a, "note"))\n"
        return out
    }

    // MARK: - A timeline's current step

    /// "<1m", "50m", "2h 19m".
    public static func stepTime(_ ms: Int64) -> String {
        let mins = max(0, ms) / 60_000
        if mins < 1 { return "<1m" }
        return mins < 60 ? "\(mins)m" : "\(mins / 60)h \(mins % 60 < 10 ? "0" : "")\(mins % 60)m"
    }

    /// What an agent is doing, wherever it's said, from {text, since}:
    /// "Running tests · 6m", the time from a minute on. Empty for nothing.
    public static func doingText(_ doing: [String: JSONValue], nowMs: Int64) -> String {
        let text = str(doing, "text")
        guard !text.isEmpty, let ms = ownTime(doing, nowMs: nowMs), ms >= 60_000 else { return text }
        return "\(text) · \(stepTime(ms))"
    }

    /// What a pane's agent is for, from cortlandd's `agent_work` for it:
    /// "Fixing sswvc · <title>", "Working on …", "Reviewing …" or "Leads …", or
    /// for a lead whose turn is over while its worker is at it "Leads qczcd ·
    /// its worker is running tests · 6m". Empty when Cortland doesn't know.
    public static func workForText(_ work: [String: JSONValue], nowMs: Int64) -> String {
        let on = obj(work, "for"), id = str(on, "id"), title = str(on, "title")
        let does = ["fixing": "Fixing", "working": "Working on", "reviewing": "Reviewing", "leads": "Leads"][str(on, "as")]
        guard let does, !id.isEmpty else { return "" }
        var out = "\(does) \(id)"
        if let more = on["more"]?.intValue, more > 0 { out += " and \(more) more" }
        let doing = doingText(obj(work, "worker"), nowMs: nowMs)
        if !doing.isEmpty { return "\(out) · its worker is \(doing.prefix(1).lowercased())\(doing.dropFirst())" }
        return title.isEmpty || title == id ? out : "\(out) · \(title)"
    }

    private static func utc(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        return f
    }
    private static let withMs = utc("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'")
    private static let withoutMs = utc("yyyy-MM-dd'T'HH:mm:ss'Z'")

    /// In ms since 1970; 0 for a time that isn't known.
    private static func msOf(_ iso: String) -> Int64 {
        guard !iso.isEmpty, let d = withMs.date(from: iso) ?? withoutMs.date(from: iso) else { return 0 }
        return Int64((d.timeIntervalSince1970 * 1000).rounded())
    }

    private static func stepName(_ now: [String: JSONValue]) -> String {
        let round = now["round"]?.intValue ?? 1
        return round > 1 ? "\(str(now, "text")) · round \(round)" : str(now, "text")
    }

    /// How long the step itself has gone on; nil when that isn't known.
    private static func ownTime(_ now: [String: JSONValue], nowMs: Int64) -> Int64? {
        let since = msOf(str(now, "since"))
        return since == 0 ? nil : max(0, nowMs - since - (now["less_ms"]?.int64Value ?? 0))
    }

    /// The step going on `now` (a timeline's, or queue_list's `step`) in a
    /// line: "Being reviewed · round 2 · 3m (50m in all)".
    public static func stepLine(_ now: [String: JSONValue], nowMs: Int64) -> String {
        if now.isEmpty { return "" }
        let began = msOf(str(now, "began")), own = ownTime(now, nowMs: nowMs)
        var out = stepName(now)
        if let own { out += " · " + stepTime(own) }
        // The first step's own time is all there is.
        if began != 0 && own.map(stepTime) != stepTime(nowMs - began) {
            out += own == nil ? " · \(stepTime(nowMs - began)) in all" : " (\(stepTime(nowMs - began)) in all)"
        }
        return out
    }

    /// The same with the whole item's time: "Being reviewed · round 2 · 50m so far".
    public static func stepHeadline(_ now: [String: JSONValue], nowMs: Int64) -> String {
        let began = msOf(str(now, "began"))
        return stepName(now) + (began == 0 ? "" : " · \(stepTime(nowMs - began)) so far")
    }

    // MARK: - Every repository

    /// queue_overview's answer as text for a terminal: each repository, then
    /// what needs the person and what's at work.
    public static func overviewText(_ overview: [String: JSONValue], nowMs: Int64) -> String {
        func objects(_ o: [String: JSONValue], _ k: String) -> [[String: JSONValue]] {
            (o[k]?.arrayValue ?? []).compactMap(\.objectValue)
        }
        func prText(_ o: [String: JSONValue]) -> String {
            let pr = obj(o, "pr")
            if pr.isEmpty { return "" }
            let n = pr["number"]?.intValue ?? 0
            return n != 0 ? " · PR #\(n)" : " · PR \(str(pr, "url"))"
        }
        let repos = objects(overview, "repos")
        if repos.isEmpty { return "Nothing is open in any repository's queue.\n" }
        return repos.map { repo in
            let runner = obj(repo, "runner"), paused = str(runner, "paused_why")
            let needs = repo["needs_you"]?.intValue ?? 0
            let state = !paused.isEmpty ? "paused" : runner["running"]?.boolValue == true ? "on" : "off"
            var out = "\(str(repo, "label")) · runner \(state)"
                + (needs == 0 ? "" : needs == 1 ? " · 1 needs you" : " · \(needs) need you") + "\n  \(str(repo, "root"))\n"
            if !paused.isEmpty { out += "  Paused: \(paused)\n" }
            for p in objects(repo, "proposals") {
                out += "  \(str(p, "id"))  \(str(p, "title"))\n         Needs you: a proposed plan to look at\n"
            }
            var needing = Set(objects(repo, "ready").map { str($0, "id") })
            for p in objects(repo, "prs") {
                let e = prEntry(p, gh: overview["gh"]?.boolValue ?? true, nowMs: nowMs)
                out += "  \(e.id)  \(e.title)\n         \(needing.remove(e.id) == nil ? "" : "Needs you: ")\(e.status)"
                    + (e.checked.isEmpty ? "" : " · \(e.checked)") + "\n"
            }
            for r in objects(repo, "ready") where needing.contains(str(r, "id")) {
                let status = r["integration"] == nil ? str(r, "text") : readyEntry(r, gh: overview["gh"]?.boolValue ?? true).status
                out += "  \(str(r, "id"))  \(str(r, "title"))\(prText(r))\n         Needs you: \(status)\n"
            }
            for it in objects(repo, "items") {
                out += "  \(str(it, "id"))  \(str(it, "title"))"
                let stack = obj(it, "stack"), phase = obj(it, "phase")
                if !stack.isEmpty {
                    out += " · \(str(stack, "title"))"
                    if !phase.isEmpty { out += ", phase \(phase["number"]?.intValue ?? 0) of \(phase["total"]?.intValue ?? 0)" }
                }
                let step = stepLine(obj(it, "step"), nowMs: nowMs), state = str(it, "state")
                out += prText(it) + "\n         " + (step.isEmpty ? state.prefix(1).uppercased() + state.dropFirst() : step) + "\n"
                let need = obj(it, "needs")
                if !need.isEmpty { out += "         Needs you: \(str(need, "text").isEmpty ? str(need, "kind") : str(need, "text"))\n" }
            }
            for e in repo["errors"]?.arrayValue ?? [] { out += "  Can't be read: \(e.stringValue ?? "")\n" }
            return out
        }.joined(separator: "\n")
    }

    /// One piece of work in the queue panel's All list: an item, a stack at
    /// one of its phases, accepted work, an open PR, or a proposed plan.
    public struct OverviewEntry: Equatable, Sendable {
        public enum Role: Sendable { case needs, blocked, running, done, sub }
        public enum Action: Sendable { case answer, review, plan, pr }
        /// The item's, the unit's of accepted work or a PR, or the plan's.
        public var id: String
        public var title: String
        public var status: String
        public var role: Role
        /// What it needs from the person; nil when nothing.
        public var action: Action?
        /// "2 of 5" for a stack's.
        public var count = ""
        /// Its stack's title.
        public var stack = ""
        /// Accepted work's next step, on a PR or not, as its card has it
        /// (`nextStep`); empty with no button there. `url`: its open PR's page.
        public var next: [String: JSONValue] = [:]
        public var url = ""
        /// "Last checked 2h ago": `status` is from then, as the PR can't be asked about now.
        public var checked = ""
        /// More about accepted work, for a tooltip.
        public var tip = ""
    }

    public struct OverviewRepo: Equatable, Sendable {
        public var root: String
        public var label: String
        public var entries: [OverviewEntry]
        /// "3 waiting · 1 draft": the items no entry stands for; empty for none.
        public var idle: String
    }

    /// "less than a minute ago", "12m ago", "3h ago", "2 days ago".
    private static func agoText(_ ms: Int64) -> String {
        let mins = max(0, ms) / 60_000
        if mins < 1 { return "less than a minute ago" }
        if mins < 60 { return "\(mins)m ago" }
        return mins < 48 * 60 ? "\(mins / 60)h ago" : "\(mins / (24 * 60)) days ago"
    }

    private static let roles: [String: OverviewEntry.Role] = ["needs": .needs, "blocked": .blocked, "done": .done, "sub": .sub]

    /// An entry's next step, without what the drawer has.
    private static func entryStep(_ next: [String: JSONValue]) -> [String: JSONValue] {
        next.filter { !["merge", "remains", "ci"].contains($0.key) }
    }

    /// Accepted work that waits for its PR, or needs the person on it
    /// (queue_overview's `ready`), as its entry: its card's headline and next step.
    private static func readyEntry(_ r: [String: JSONValue], gh: Bool) -> OverviewEntry {
        var e = OverviewEntry(id: str(r, "id"), title: str(r, "title"),
                              status: r["pr"] != nil ? "Accepted, and its PR needs you" : "Accepted, ready for a PR",
                              role: .needs, action: .review)
        let integration = obj(r, "integration")
        if integration.isEmpty { return e }  // not looked at yet, or an older cortlandd
        let next = nextStep(integration, gh: gh), merge = obj(next, "merge")
        if str(next, "status") != "not_published" {
            e.status = str(next, "headline")
        } else if str(merge, "state") == "conflict" {
            e.status = str(merge, "headline")
        }
        e.role = roles[str(next, "tone")] ?? .running
        e.tip = [str(next, "reason"), str(next, "note")].filter { !$0.isEmpty }.joined(separator: "\n")
        // With no button on its card, Review opens it.
        if !str(next, "label").isEmpty { e.next = entryStep(next) }
        return e
    }

    /// An open PR (queue_overview's `prs`) as its entry: its card's headline
    /// and next step. While it can't be asked about, the headline it last had.
    private static func prEntry(_ p: [String: JSONValue], gh: Bool, nowMs: Int64) -> OverviewEntry {
        let pr = obj(p, "pr"), known = obj(p, "known")
        let number = pr["number"]?.intValue ?? 0
        let label = number != 0 ? "PR #\(number)" : "PR"
        let next = nextStep(obj(p, "integration"), gh: gh)
        let said = known.isEmpty ? next : nextStep(obj(known, "integration"), gh: gh)
        // The title has the number, as a card's first line does.
        var status = str(said, "headline")
        if number != 0, status.hasPrefix(label + " ") { status = "PR" + status.dropFirst(label.count) }
        let error = str(p, "error")
        let tip = [error.isEmpty ? str(next, "reason") : "Couldn't be checked: \(error)", str(next, "note")]
        var e = OverviewEntry(id: str(p, "id"), title: "\(label) · \(str(p, "title"))", status: status,
                              role: roles[str(said, "tone")] ?? .running, action: .pr)
        e.next = entryStep(next)
        e.url = str(pr, "url")
        e.tip = tip.filter { !$0.isEmpty }.joined(separator: "\n")
        if !known.isEmpty {
            let at = msOf(str(known, "at"))
            e.checked = at == 0 ? "Not checked lately" : "Last checked \(agoText(nowMs - at))"
        }
        return e
    }

    /// An open item in its one line: what the person has to do, else its step.
    private static func entryStatus(_ item: [String: JSONValue], nowMs: Int64) -> String {
        let needs = obj(item, "needs")
        if !needs.isEmpty {
            switch str(needs, "kind") {
            case "review": return "Needs your review"
            case "stale": return "Its base changed"
            case "prompt": return "Stopped at a prompt"
            case "sandbox": return "The sandbox denied something"
            case "limit": return "Stopped by a usage limit"
            case "api_error": return "Stopped by an API error"
            case "login": return "Not logged in"
            case "idle": return "Went idle without reporting"
            default: return "Needs your answer"
            }
        }
        if item["unsent"] != nil { return "A message to its agent wasn't confirmed" }
        let step = obj(item, "step")
        if !str(step, "text").isEmpty {
            // A round says more than its time, and there's one line.
            guard (step["round"]?.intValue ?? 1) <= 1, let own = ownTime(step, nowMs: nowMs) else { return stepName(step) }
            return "\(stepName(step)) · \(stepTime(own))"
        }
        switch str(item, "state") {
        case "checking": return "Running the checks"
        case "review": return "Being reviewed"
        case "blocked": return "With its lead"
        default: return "Working"
        }
    }

    /// queue_overview's answer as the queue panel's All list, in its order. A
    /// stack is one entry, at the phase that needs the person, else the one at work.
    public static func overviewList(_ overview: [String: JSONValue], nowMs: Int64) -> [OverviewRepo] {
        func objects(_ o: [String: JSONValue], _ k: String) -> [[String: JSONValue]] {
            (o[k]?.arrayValue ?? []).compactMap(\.objectValue)
        }
        func moves(_ it: [String: JSONValue]) -> Bool {
            it["needs"] != nil || it["unsent"] != nil || !["draft", "ready"].contains(str(it, "state"))
        }
        return objects(overview, "repos").map { repo in
            var entries = objects(repo, "proposals").map {
                OverviewEntry(id: str($0, "id"), title: str($0, "title"), status: "A proposed plan", role: .needs, action: .plan)
            }
            let gh = overview["gh"]?.boolValue ?? true
            let prs = objects(repo, "prs").map { prEntry($0, gh: gh, nowMs: nowMs) }
            let items = objects(repo, "items")
            // Each stack's entry: its first item that needs the person, else its first at work.
            var shown: [String: String] = [:]
            for needing in [true, false] {
                for it in items where moves(it) && (!needing || it["needs"] != nil) {
                    let stack = str(obj(it, "stack"), "id")
                    if !stack.isEmpty && shown[stack] == nil { shown[stack] = str(it, "id") }
                }
            }
            for r in objects(repo, "ready") where shown[str(r, "id")] == nil && !prs.contains(where: { $0.id == str(r, "id") }) {
                entries.append(readyEntry(r, gh: gh))
            }
            entries += prs
            var waiting = 0, drafts = 0
            for it in items {
                let id = str(it, "id"), stack = obj(it, "stack")
                if let entry = shown[str(stack, "id")], entry != id { continue }  // it stands for this one
                guard moves(it) else {
                    if str(it, "state") == "draft" { drafts += 1 } else { waiting += 1 }
                    continue
                }
                let needs = it["needs"] != nil, blocked = needs && str(it, "state") == "blocked"
                var e = OverviewEntry(id: id, title: str(it, "title"), status: entryStatus(it, nowMs: nowMs),
                                      role: blocked || (!needs && it["unsent"] != nil) ? .blocked : needs ? .needs : .running,
                                      action: blocked ? .answer : needs ? .review : nil)
                let phase = obj(it, "phase")
                if !phase.isEmpty { e.count = "\(phase["number"]?.intValue ?? 0) of \(phase["total"]?.intValue ?? 0)" }
                e.stack = str(stack, "title")
                entries.append(e)
            }
            let idle = [waiting == 0 ? "" : "\(waiting) waiting", drafts == 0 ? "" : drafts == 1 ? "1 draft" : "\(drafts) drafts"]
            return OverviewRepo(root: str(repo, "root"), label: str(repo, "label"), entries: entries,
                                idle: idle.filter { !$0.isEmpty }.joined(separator: " · "))
        }
    }
}
