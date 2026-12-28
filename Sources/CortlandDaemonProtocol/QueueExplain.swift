import Foundation

// What an item's checks came to, why, and what to do next (docs/queue.md in
// the Linux repository, "Why checks failed"; src/queueexplain.{h,cpp} there).
// cortlandd works it out once, from the item, its last kept check attempt and
// what git says now, and puts it on queue_show's (and queue_list's) items as
// `checks_explain`; `cortland-ctl queue why` says it from that object. JSON
// only, so cortland-ctl uses it without the queue's core.
public enum QueueExplain {
    private static func str(_ o: [String: JSONValue], _ key: String) -> String { o[key]?.stringValue ?? "" }
    private static func shortSha(_ sha: String) -> String { String(sha.prefix(12)) }
    private static func plural(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }
    private static let classes = ["regression", "baseline", "intermittent", "environment", "unknown"]

    private static func classLabel(_ kind: String) -> String {
        switch kind {
        case "regression": return "new: passes on the base"
        case "baseline": return "fails on the base too"
        case "intermittent": return "suspected intermittent: passed alone"
        case "environment": return "couldn't finish: not the code"
        default: return "unknown"
        }
    }

    private static func failuresOf(_ last: [String: JSONValue]) -> [JSONValue] {
        var out: [JSONValue] = []
        func add(_ check: String, _ test: String, _ kind: String, _ why: String) {
            var f: [String: JSONValue] = ["check": .string(check), "class": .string(kind),
                                          "label": .string(classLabel(kind)), "why": .string(why)]
            if !test.isEmpty { f["test"] = .string(test) }
            out.append(.object(f))
        }
        let verdicts = last["baseline"]?.objectValue?["failures"]?.arrayValue ?? []
        if !verdicts.isEmpty {
            for v in verdicts {
                let f = v.objectValue ?? [:]
                add(str(f, "check"), str(f, "test"), str(f, "class"), str(f, "why"))
            }
            return out
        }
        for v in last["checks"]?.arrayValue ?? [] {
            let c = v.objectValue ?? [:]
            let state = str(c, "state")
            if state.isEmpty || state == "passed" { continue }
            let name = str(c, "name")
            if c["intermittent"]?.boolValue == true {
                let test = c["replay"]?.objectValue?["test"]?.stringValue ?? ""
                add(name, test, "intermittent", "\(test.isEmpty ? name : test) failed in the run and passed when run again alone")
            } else if state == "wait_timed_out" || str(c, "exit_kind") == "cancelled" {
                add(name, "", "environment", str(c, "reason").isEmpty ? "it never finished" : str(c, "reason"))
            } else {
                let tests = c["tests"]?.arrayValue ?? []
                if tests.isEmpty { add(name, "", "unknown", "not compared with the base") }
                for t in tests { add(name, t.stringValue ?? "", "unknown", "not compared with the base") }
            }
        }
        return out
    }

    private static func timingOf(_ last: [String: JSONValue]) -> [String: JSONValue] {
        let wait = Int64(last["wait_ms"]?.doubleValue ?? 0)
        var lock: Int64 = 0, run: Int64 = 0
        var locks: [String] = []
        for v in last["checks"]?.arrayValue ?? [] {
            let c = v.objectValue ?? [:]
            let l = Int64(c["lock_wait_ms"]?.doubleValue ?? 0)
            let d = Int64(c["duration_ms"]?.doubleValue ?? 0)
            lock += l
            run += c["run_ms"] != nil ? Int64(c["run_ms"]?.doubleValue ?? 0) : max(0, d - l)
            if l > 0, !str(c, "lock").isEmpty, !locks.contains(str(c, "lock")) { locks.append(str(c, "lock")) }
        }
        var parts = ["waited \(durationText(wait)) for its turn"]
        if lock > 0 { parts.append("\(durationText(lock)) for \(locks.isEmpty ? "a lock" : locks.joined(separator: ", "))") }
        parts.append("ran \(durationText(run))")
        return ["wait_ms": .number(Double(wait)), "lock_wait_ms": .number(Double(lock)), "run_ms": .number(Double(run)),
                "text": .string(parts.joined(separator: " · "))]
    }

    private static func labelsOf(_ failures: [JSONValue], _ kind: String) -> String {
        failures.compactMap(\.objectValue).filter { str($0, "class") == kind }
            .map { str($0, "test").isEmpty ? str($0, "check") : str($0, "check") + ": " + str($0, "test") }
            .joined(separator: ", ")
    }

    /// "2m 5s", "51s", "350ms".
    public static func durationText(_ ms: Int64) -> String {
        if ms < 1000 { return "\(max(0, ms))ms" }
        let s = ms / 1000
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    private static func upper(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    /// `item`: the item as queue_show gives it (plus `waiting`,
    /// `waits_for_window`). `last`: its last check attempt ([:] for none);
    /// `attempts`: how many are kept. `facts`: head, worktree (bool), dirty
    /// ([paths]), worker_pane (bool), upstream {branch, commit, ahead,
    /// contains_base}, builds_on ([ids]), updating (bool); a key left out
    /// is unknown.
    public static func checksExplain(item: [String: JSONValue], last: [String: JSONValue], attempts: Int,
                                     facts: [String: JSONValue]) -> [String: JSONValue] {
        let state = str(item, "state")
        let checks = str(item, "checks")
        let reviewing = str(item, "agent_review") == "reviewing"
        let baseCommit = str(item, "base_commit")
        var out: [String: JSONValue] = [:]
        var next: [String: JSONValue] = ["action": .string("none"), "enabled": .bool(true)]
        func say(_ status: String, _ tone: String, _ headline: String, _ reason: String) {
            out["status"] = .string(status)
            out["tone"] = .string(tone)
            out["headline"] = .string(headline)
            out["reason"] = .string(reason)
        }
        func setNext(_ action: String, _ text: String, _ label: String = "") {
            next = ["action": .string(action), "text": .string(text), "enabled": .bool(true)]
            if !label.isEmpty { next["label"] = .string(label) }
        }

        let evidence = last["evidence"]?.objectValue ?? [:]
        let revision = str(evidence, "revision")
        let head = str(facts, "head")
        var current: Bool?
        if !last.isEmpty && !head.isEmpty && !revision.isEmpty { current = revision == head }
        let outcome = str(last, "outcome")

        let worktree = facts["worktree"]?.boolValue ?? true
        let dirty = facts["dirty"]?.arrayValue ?? []
        let workerPane = facts["worker_pane"]?.boolValue ?? true
        let updating = facts["updating"]?.boolValue ?? false

        var failures = failuresOf(last)
        var counts: [String: Int] = Dictionary(uniqueKeysWithValues: classes.map { ($0, 0) })
        for v in failures { counts[str(v.objectValue ?? [:], "class"), default: 0] += 1 }
        func dirtyText() -> String {
            (dirty.first?.stringValue ?? "") + (dirty.count > 1 ? " and \(dirty.count - 1) more" : "")
        }

        var recheckWhy = ""
        if state != "review" { recheckWhy = "only for an item in review" }
        else if reviewing { recheckWhy = "the agent is reviewing it" }
        else if updating { recheckWhy = "an update onto its base is under way" }
        else if !worktree { recheckWhy = "its worktree is gone" }
        else if !workerPane { recheckWhy = "its worker's pane is gone, and the checks run there: resume it first" }
        else if !dirty.isEmpty {
            recheckWhy = "its worktree has uncommitted changes (\(dirtyText())): a result wouldn't stand for its commit"
        } else if checks == "pass" && (current ?? true) { recheckWhy = "its checks pass for its commit" }
        else if checks.isEmpty || checks == "none" { recheckWhy = "nothing to check again" }
        var recheck: [String: JSONValue] = ["safe": .bool(recheckWhy.isEmpty)]
        if !recheckWhy.isEmpty { recheck["why"] = .string(recheckWhy) }
        let recheckSafe = recheckWhy.isEmpty

        var update: [String: JSONValue] = ["offered": .bool(false)]
        let up = facts["upstream"]?.objectValue ?? [:]
        let ahead = up["ahead"]?.intValue ?? -1
        let baseFailures = (counts["baseline"] ?? 0) > 0 || outcome == "not_new" || outcome == "unknown"
        if state == "review", checks == "fail", baseFailures, !baseCommit.isEmpty, !up.isEmpty, ahead > 0,
           up["contains_base"]?.boolValue == true {
            let branch = str(up, "branch")
            update = ["offered": .bool(true), "branch": .string(branch), "from": .string(baseCommit),
                      "onto": .string(str(up, "commit")), "ahead": .number(Double(ahead)), "expect_head": .string(head),
                      "expect_onto": .string(str(up, "commit")), "label": .string("Update onto \(branch) and recheck")]
            var whyNot = ""
            let builds = facts["builds_on"]?.arrayValue ?? []
            if reviewing { whyNot = "the agent is reviewing it" }
            else if updating { whyNot = "an update is under way" }
            else if !str(item, "pr_url").isEmpty { whyNot = "it has a PR: update the PR's branch there, not under it" }
            else if !builds.isEmpty {
                whyNot = "\(builds.first?.stringValue ?? "") started on its branch already: updating it would leave "
                    + "\(builds.count == 1 ? "it" : "them") behind"
            } else if !worktree { whyNot = "its worktree is gone" }
            else if !dirty.isEmpty {
                whyNot = "its worktree has uncommitted changes (\(dirtyText())): commit or remove them first; Cortland "
                    + "never discards them"
            } else if !workerPane { whyNot = "its worker's pane is gone, and the checks run there: resume it first" }
            else if head.isEmpty { whyNot = "its branch's commit isn't known" }
            update["enabled"] = .bool(whyNot.isEmpty)
            if !whyNot.isEmpty { update["why_not"] = .string(whyNot) }
        }
        let offered = update["offered"]?.boolValue == true

        let baseText = baseCommit.isEmpty ? "(none pinned)" : shortSha(baseCommit)
        let upNote = offered
            ? " \(str(up, "branch")) has \(plural(ahead, "new commit", "new commits")) since the pinned base; one may fix what fails there."
            : ""

        if state == "checking" {
            let waiting = str(item, "waiting")
            if item["waits_for_window"]?.boolValue == true {
                say("waiting", "sub", "Checks wait for a window", "No Cortland window is open to run them.")
                setNext("wait", "They start by themselves once a Cortland window is open.")
            } else if !waiting.isEmpty {
                say("waiting", "sub", "Checks wait their turn", upper(waiting) + ".")
                setNext("wait", "Nothing to do: they start when the checks before them end.")
            } else {
                say("running", "sub", "Checks running",
                    "The checks run on the reported work (and, if they fail, on the pinned base \(baseText) to tell what's new).")
                setNext("wait", "Nothing to do yet.")
            }
            failures = []
        } else if checks == "none" {
            say("none", "sub", "No checks in this repo", "The repository has no checks: the review reads the report alone.")
        } else if checks.isEmpty {
            say("unchecked", "sub", last.isEmpty ? "Not checked yet" : "Not checked since it went back to the worker",
                last.isEmpty ? "The checks run when the worker reports."
                    : "The checks run again when the worker reports; attempt \(last["n"]?.intValue ?? attempts) (\(outcome)) was before that.")
            failures = []
            if state == "running" { setNext("wait", "The worker is at work.") }
        } else if last.isEmpty {
            let pass = checks == "pass"
            say(checks, pass ? "done" : "danger", pass ? "Checks pass" : "Checks failed",
                pass ? "All checks passed." : (str(item, "checks_detail").isEmpty ? "Checks failed." : str(item, "checks_detail")))
            if !pass && recheckSafe {
                setNext("recheck", "Run the checks again: no attempt of them is kept to explain it.", "Recheck")
            }
        } else if outcome == "pass" {
            if current ?? true {
                say("pass", "done", "Checks pass", "Every check passed on \(shortSha(revision)), the branch as it is.")
                out["cleared"] = .bool(true)
            } else {
                say("pass", "needs", "Checks passed on an earlier commit",
                    "They passed on \(shortSha(revision)); the branch is at \(shortSha(head)) now, which wasn't checked.")
                if recheckSafe { setNext("recheck", "Check the branch as it is now.", "Recheck") }
                else { setNext("review", "Look at what changed since.") }
            }
        } else if outcome == "fail" {
            // Checks whose tool couldn't start its own sandbox were kept from the worker.
            let nested = last["nested_sandbox"]?.objectValue ?? [:]
            let heldChecks = (nested["checks"]?.arrayValue ?? []).compactMap(\.stringValue)
            let heldWhy = str(nested, "why")
            if !heldChecks.isEmpty {
                failures = failures.map { v in
                    var f = v.objectValue ?? [:]
                    guard heldChecks.contains(str(f, "check")) else { return v }
                    f["why"] = .string("kept for you, not sent: \(heldWhy)")
                    return .object(f)
                }
            }
            let sent = failures.filter { !heldChecks.contains(str($0.objectValue ?? [:], "check")) }
            let fresh = labelsOf(sent, "regression")
            let n = sent.filter { str($0.objectValue ?? [:], "class") == "regression" }.count
            let rest = sent.count - n
            let heldText = heldChecks.joined(separator: ", ")
            say("fail", "danger", "\(plural(n, "new failure", "new failures")) against the base"
                    + (heldChecks.isEmpty ? "" : ", and a tool couldn't start its own sandbox"),
                "\(fresh) \(n == 1 ? "fails" : "fail") here and \(n == 1 ? "passes" : "pass") on the pinned base \(baseText)."
                    + (rest > 0 ? " \(plural(rest, "other failure", "other failures")) kept for review, not sent." : "")
                    + (heldChecks.isEmpty ? "" : " Not sent, for your decision: \(heldText). \(heldWhy)"))
            let yours = heldChecks.isEmpty ? "" : " Yours (\(heldText)): turn that tool's sandbox off, or retry it unsandboxed."
            if state == "running" {
                setNext("worker", (heldChecks.isEmpty ? "The worker has the new failures (its automatic round)."
                    : "The worker has \(fresh) (its automatic round).") + yours)
            } else {
                setNext("review", "The automatic round is used: send it back with what to fix, or retry or drop it." + yours)
            }
        } else if outcome == "nested_sandbox" {
            say(outcome, "needs", "Checks failed: a tool couldn't start its own sandbox",
                str(item, "reason") + " Nothing went to the worker.")
            setNext("review", "Yours: turn that tool's sandbox off, or retry it unsandboxed.")
        } else if outcome == "not_new" || outcome == "unknown" {
            let old = labelsOf(failures, "baseline")
            let unknown = labelsOf(failures, "unknown")
            let why = last["baseline"]?.objectValue?["why"]?.stringValue ?? ""
            var parts: [String] = []
            if !old.isEmpty { parts.append("\(old) fails on the pinned base \(baseText) too, so it isn't this change's.") }
            if !unknown.isEmpty { parts.append("\(unknown) couldn't be compared\(why.isEmpty ? "" : ": " + why).") }
            let flaky = labelsOf(failures, "intermittent")
            if !flaky.isEmpty { parts.append("\(flaky) passed when run again alone.") }
            let env = labelsOf(failures, "environment")
            if !env.isEmpty { parts.append("\(env) never finished.") }
            parts.append("Nothing went to the worker.")
            say(outcome, "needs", outcome == "not_new" ? "Checks failed: nothing new against the base"
                : "Checks failed: can't tell what's new", parts.joined(separator: " ") + upNote)
            if offered {
                setNext("update_recheck", "Update the branch onto \(str(up, "branch")) (\(shortSha(str(up, "commit")))) and run the "
                    + "checks again; a conflict or uncommitted change stops it with nothing changed.", str(update, "label"))
                if update["enabled"]?.boolValue != true {
                    next["enabled"] = .bool(false)
                    next["why_not"] = .string(str(update, "why_not"))
                }
            } else {
                setNext("review", "Yours: accept it knowing these fail, send it back, or retry it. It isn't green.")
            }
        } else if ["intermittent", "waited", "stale", "couldnt_run"].contains(outcome) {
            var headline = "", reason = ""
            if outcome == "intermittent" {
                headline = "Checks failed: suspected intermittent"
                reason = "\(labelsOf(failures, "intermittent")) failed in the full run and passed when run again alone: evidence "
                    + "of a flaky test, never a pass. Nothing went to the worker."
            } else if outcome == "waited" {
                headline = "Checks couldn't finish: the checkout was busy"
                let first = failures.first?.objectValue ?? [:]
                reason = "\(labelsOf(failures, "environment").isEmpty ? "A lock wait gave up" : str(first, "why")). Not the "
                    + "code: nothing went to the worker."
            } else if outcome == "stale" {
                headline = "Checks' result is stale"
                reason = "The worktree changed while they ran (\(shortSha(revision)) to \(shortSha(str(evidence, "revision_after")))): "
                    + "the result is for neither, so it wasn't used."
                failures = []
            } else {
                headline = "Checks couldn't run"
                reason = "\(str(last, "error").isEmpty ? str(item, "checks_detail") : str(last, "error")). Not the worker's to fix."
                failures = []
            }
            say(outcome, outcome == "intermittent" ? "needs" : "blocked", headline, reason)
            if recheckSafe {
                setNext("recheck", "Run every check again; only a full pass of the branch as it is clears this.", "Recheck")
            } else {
                setNext("review", "Yours: \(recheckWhy.isEmpty ? "decide" : "no recheck now, " + recheckWhy).")
            }
        } else {
            say(outcome.isEmpty ? checks : outcome, "sub", "Checks: \(outcome)", str(item, "checks_detail"))
        }
        if out["cleared"] == nil { out["cleared"] = .bool(false) }
        if str(next, "text").isEmpty && str(next, "action") == "none" { next["text"] = .string("Nothing to do here.") }

        out["next"] = .object(next)
        out["failures"] = .array(failures)
        out["counts"] = .object(counts.mapValues { .number(Double($0)) })
        out["recheck"] = .object(recheck)
        out["update"] = .object(update)
        if let current { out["current"] = .bool(current) }
        if !last.isEmpty && state != "checking" {
            out["timing"] = .object(timingOf(last))
            var a: [String: JSONValue] = ["n": .number(Double(last["n"]?.intValue ?? attempts)),
                                          "of": .number(Double(attempts)), "at": .string(str(last, "at")),
                                          "outcome": .string(outcome)]
            if !str(last, "trigger").isEmpty { a["trigger"] = .string(str(last, "trigger")) }
            if !revision.isEmpty { a["revision"] = .string(revision) }
            if !str(last, "base_commit").isEmpty { a["base_commit"] = .string(str(last, "base_commit")) }
            out["attempt"] = .object(a)
        }
        return out
    }

    /// The explanation as text for a terminal (cortland-ctl queue why).
    public static func checksExplainText(id: String, _ e: [String: JSONValue]) -> String {
        var t = "\(id) · \(str(e, "headline"))\n"
        func line(_ label: String, _ text: String) {
            guard !text.isEmpty else { return }
            t += "  " + (label + ":").padding(toLength: max(9, label.count + 1), withPad: " ", startingAt: 0) + " " + text + "\n"
        }
        line("why", str(e, "reason"))
        line("time", e["timing"]?.objectValue?["text"]?.stringValue ?? "")
        let failures = e["failures"]?.arrayValue ?? []
        if !failures.isEmpty {
            t += "  failures:\n"
            for v in failures {
                let f = v.objectValue ?? [:]
                let what = str(f, "test").isEmpty ? str(f, "check") : str(f, "check") + ": " + str(f, "test")
                // As Linux's cortland-ctl prints it (src/queueexplain.cpp).
                t += "    [\(str(f, "class"))] \(what) \u{2014} \(str(f, "why").isEmpty ? str(f, "label") : str(f, "why"))\n"
            }
        }
        let a = e["attempt"]?.objectValue ?? [:]
        if !a.isEmpty {
            var at = "\(a["n"]?.intValue ?? 0) of \(a["of"]?.intValue ?? 0), \(str(a, "outcome"))"
            if !str(a, "trigger").isEmpty { at += " (\(str(a, "trigger")))" }
            if !str(a, "revision").isEmpty { at += ", commit \(shortSha(str(a, "revision")))" }
            if !str(a, "base_commit").isEmpty { at += ", base \(shortSha(str(a, "base_commit")))" }
            if e["current"]?.boolValue == false { at += " (not the branch now)" }
            line("attempt", at + " · every attempt: queue show " + id)
        }
        let n = e["next"]?.objectValue ?? [:]
        var nextText = str(n, "text")
        if !str(n, "label").isEmpty { nextText = str(n, "label") + ": " + nextText }
        if n["enabled"]?.boolValue == false { nextText += " Not now: \(str(n, "why_not"))." }
        else if str(n, "action") == "recheck" { nextText += " (cortland-ctl queue recheck \(id))" }
        else if str(n, "action") == "update_recheck" { nextText += " (cortland-ctl queue update \(id))" }
        line("next", nextText)
        return t
    }
}
