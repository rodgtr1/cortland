import CortlandDaemonProtocol
import Foundation

// How an item's work was verified (cortland-linux's queueverification.cpp):
// what Cortland ran, what the reviewer said, what the worker reported, and
// what needs a look before it's accepted. cortlandd builds it once, from what
// the item already has, and puts it on queue_list's and queue_show's items as
// `verification`. Pure: no git and no files.

private typealias Object = [String: JSONValue]

private func str(_ o: Object, _ key: String) -> String { o[key]?.stringValue ?? "" }

private func plural(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }

private func decided(_ item: Object) -> Bool { str(item, "agent_review") != "reviewing" && !str(item, "verdict").isEmpty }

/// A pass or failure being run again: its last result isn't news.
private func underWay(_ explain: Object) -> Bool { ["running", "waiting"].contains(str(explain, "status")) }

extension Queue {
    /// `item`: the item as queue_list gives it (toJSON, with checks_explain when
    /// it's known); as queue_show does (`whole`), also its report, reviews and evidence.
    /// `last`: its last kept check attempt, empty for none.
    /// `reviewMode`: how it's reviewed (QueueReviewMode), empty when that isn't
    /// known, and then nothing is said of a review it didn't get.
    ///
    /// {summary, exceptions: [text]}, and `whole` also groups: [{by: cortland |
    /// reviewer | worker | not_shown, lines: [{mark: ok | bad | ask | note, text,
    /// open?: [checks | review | evidence | report], file?: an evidence file's
    /// name}]}]. What the worker and the reviewer say they ran (parseClaims) are
    /// lines of their own groups, always a note; what they say they didn't show
    /// is the group not_shown. The summary ("5 checks passed ·
    /// reviewed by Neon · 2 files") has the files only when `whole`, as counting
    /// them reads the evidence folder, and never says what an exception says.
    public static func verification(_ item: [String: JSONValue], last: [String: JSONValue], reviewMode: String,
                                    whole: Bool) -> [String: JSONValue] {
        let verdict = decided(item) ? str(item, "verdict") : ""
        let model = modelName(str(item, "review_model"))
        let checks = str(item, "checks"), unclear = checksException(item)

        var says: [String] = []
        if !checks.isEmpty && unclear.isEmpty { says.append(checksText(item, last)) }
        if str(item, "agent_review") == "reviewing" {
            says.append(reviewing(item, model))
        } else if !verdict.isEmpty && verdict != "needs_you" {
            // needs_you: it left the call to you, or no agent got to it.
            says.append(model.isEmpty ? "reviewed by an agent" : "reviewed by \(model)")
        }
        let evidence = whole ? evidenceText(item["evidence"]?.arrayValue ?? []) : ""
        says.append(evidence)
        var out: Object = ["summary": .string(says.filter { !$0.isEmpty }.joined(separator: " · ")),
                           "exceptions": .array(exceptions(of: item, reviewMode).map { .string($0) })]
        if !whole { return out }

        var groups: [JSONValue] = []
        func group(_ by: String, _ line: Object, _ more: [Object] = []) {
            let lines = (str(line, "text").isEmpty ? [] : [line]) + more
            if !lines.isEmpty { groups.append(.object(["by": .string(by), "lines": .array(lines.map { .object($0) })])) }
        }
        let files = item["evidence"]?.arrayValue ?? []
        let review = reviewNow(item), worker = item["report_claims"]?.objectValue ?? [:]
        let explain = item["checks_explain"]?.objectValue ?? [:]
        if checks != "none" && (!checks.isEmpty || !explain.isEmpty) {
            let passed = checks == "pass" && unclear.isEmpty && !underWay(explain)
            group("cortland", line(passed ? "ok" : checks == "fail" && !unclear.isEmpty ? "bad" : "note",
                                   checksText(item, last) + unchangedText(item, last), ["checks"]))
        }
        group("reviewer", reviewerLine(item), claimLines(review, files))
        let report = !str(item, "report").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let open = (evidence.isEmpty ? [] : ["evidence"]) + (report ? ["report"] : [])
        if !open.isEmpty {
            group("worker", line("note", evidence.isEmpty ? "Its report" : report ? "\(evidence), and its report" : evidence, open),
                  claimLines(worker, files))
        } else if ["review", "done"].contains(str(item, "state")) {
            group("worker", line("note", "No report"))
        }
        group("not_shown", [:], [("Worker", worker), ("Reviewer", review)].flatMap { who, from in
            (from["not_shown"]?.arrayValue ?? []).compactMap(\.stringValue).map { line("note", "\(who): \($0)") }
        })
        out["groups"] = .array(groups)
        return out
    }

    /// What the person is asked of an item in review that's theirs to decide, in
    /// words for someone who has never seen the queue; empty while it isn't
    /// theirs (an agent or its lead has it), or its work isn't finished
    /// (stopped, or its checks failed with no review). `reviews`: its review
    /// history, for the reviewer's whole text; `pictures`: how many its worker left.
    ///
    /// {kind, headline, todo?, said?, why?, pictures?, full?, more?, lead?}:
    ///   kind  approved, asks (the reviewer left it to the person), send_back,
    ///         unreviewed, or before (from before verdict_given was kept)
    ///   todo  what to do; send_back has none, its feedback is `full`
    ///   said  asks: the reviewer's own words, after `todo`
    ///   why   "Why you: …", only when an approval was kept from counting
    ///   full  the review's whole text, and `more`, what opens it
    ///   lead  what its lead said of the review, whole
    public static func reviewAsk(_ item: [String: JSONValue], reviews: [JSONValue], pictures: Int) -> [String: JSONValue] {
        guard str(item, "state") == "review", str(item, "agent_review") != "reviewing", str(item, "lead_asked").isEmpty,
              str(item, "timed_out").isEmpty else { return [:] }
        let verdict = str(item, "verdict"), checks = str(item, "checks")
        if verdict.isEmpty && checks != "none" && (checks != "pass" || !checksException(item).isEmpty) { return [:] }

        // The reviewer's words: this round's entry, else the line the item keeps.
        var full = str(item, "verdict_text"), own = full
        if let last = reviews.compactMap(\.objectValue).last(where: { !str($0, "verdict").isEmpty && str($0, "by") != "lead" }),
           str(last, "verdict") == verdict, last["round"]?.intValue ?? 1 == max(1, item["review_round"]?.intValue ?? 0) {
            full = trimmed(str(last, "text"))
            own = last["said"]?.stringValue.map(trimmed) ?? full
        }

        let left = verdict == "needs_you", given = left ? str(item, "verdict_given") : verdict
        let kind: String
        switch given {
        case "send_back": kind = "send_back"
        case "needs_you": kind = "asks"
        case "accept", "follow_ups": kind = "approved"
        default: kind = verdict.isEmpty || given == "none" ? "unreviewed" : "before"
        }
        var out: Object = ["kind": .string(kind)]
        func put(_ key: String, _ text: String) { if !text.isEmpty { out[key] = .string(text) } }
        put("full", full)
        put("lead", wholeLeadNote(str(item, "lead_note"), reviews))
        if !full.isEmpty { put("more", kind == "unreviewed" ? "Read why no agent reviewed it" : "Read the full review") }
        if kind == "send_back" {
            put("headline", "Agent says send it back")
            return out
        }
        if pictures > 0 { out["pictures"] = .number(Double(pictures)) }
        put("headline", pictures > 0 ? "Does this look right to you?" : "Is this OK to accept?")
        switch kind {
        case "approved":
            put("todo", "The work is finished and the reviewer approved it. "
                + "\(pictures > 0 ? "Look at the pictures" : "Look over the changes"), then accept it or say what to change.")
            if left { put("why", whyYours(str(item, "verdict_held"))) }
        case "asks":
            put("todo", "The work is finished, but the reviewer wants you to decide:")
            put("said", own)
        default:
            put("todo", "The work is finished. Look it over, then accept it or say what to change.")
        }
        return out
    }

    /// Why an approval didn't count, by verdict_held.
    private static func whyYours(_ held: String) -> String {
        let why = ["tests_removed": "it removes some of the project's automatic tests",
                   "tests_unchecked": "Cortland couldn't check whether it removes tests",
                   "files_changed": "its files changed while it was being reviewed",
                   "other_checkout": "its folder was switched to another version of the code during the review"][held]
        return why.map { "Why you: \($0), so an agent can't accept it alone." } ?? ""
    }

    /// The exception about its checks (failed, not cleared, none in the
    /// repository); empty without one. It's the first of `exceptions`.
    public static func checksException(_ item: [String: JSONValue]) -> String {
        let checks = str(item, "checks"), explain = item["checks_explain"]?.objectValue ?? [:], headline = str(explain, "headline")
        if checks == "none" { return "No checks in this repo" }
        if underWay(explain) { return "" }
        if checks == "fail" { return headline.isEmpty ? "Checks failed" : headline }
        // A pass from before attempts were kept isn't known to be an old one.
        if checks == "pass" && !explain.isEmpty && explain["cleared"]?.boolValue != true
            && (str(explain, "status") != "pass" || explain["current"]?.boolValue == false) { return headline }
        return ""
    }

    /// A reviewer's model by its short name: "gemini-4-neon-medium" is Neon,
    /// "claude-opus-5-5" is Opus; one without a name stays as it is ("gpt-6").
    public static func modelName(_ model: String) -> String {
        let plain = ["claude", "gemini", "gpt", "low", "medium", "high", "latest", "preview"]
        for word in model.split(separator: "-") where !plain.contains(String(word)) && word.allSatisfy(\.isLetter) {
            return word.prefix(1).uppercased() + word.dropFirst()
        }
        return model
    }

    /// What the last run of the checks came to, counted. An exception says
    /// what's wrong with it, so this doesn't.
    private static func checksText(_ item: Object, _ last: Object) -> String {
        let explain = item["checks_explain"]?.objectValue ?? [:], checks = str(item, "checks")
        if checks.isEmpty || underWay(explain) { return str(explain, "headline") }
        let ran = last["checks"]?.arrayValue ?? []
        if checks == "pass" {
            let passed = ran.isEmpty || str(last, "outcome") != "pass" ? "Checks passed" : "\(plural(ran.count, "check", "checks")) passed"
            let on = str(last["evidence"]?.objectValue ?? [:], "revision").prefix(7)
            return checksException(item).isEmpty || on.isEmpty ? passed : "\(passed) on \(on)"
        }
        let bad = ran.filter { !["", "passed"].contains(str($0.objectValue ?? [:], "state")) }.count
        return bad == 0 ? "Its last run" : "\(bad) of \(plural(ran.count, "check", "checks")) didn't pass"
    }

    /// How many of a pass's checks said they had nothing to run
    /// (Verify.unchangedMarker): ", 4 unchanged since last pass"; empty for none.
    private static func unchangedText(_ item: Object, _ last: Object) -> String {
        guard str(item, "checks") == "pass", str(last, "outcome") == "pass", !underWay(item["checks_explain"]?.objectValue ?? [:]) else { return "" }
        let n = (last["checks"]?.arrayValue ?? []).filter { $0.objectValue?["unchanged"]?.boolValue == true }.count
        return n == 0 ? "" : ", \(n) unchanged since last pass"
    }

    /// The current review's entry in the item's reviews, [:] for none: an earlier
    /// round's isn't it, nor what the lead said of it.
    private static func reviewNow(_ item: Object) -> Object {
        guard decided(item) else { return [:] }
        let last = (item["reviews"]?.arrayValue ?? []).compactMap(\.objectValue)
            .last { !str($0, "verdict").isEmpty && str($0, "by") != "lead" } ?? [:]
        return last["round"]?.intValue ?? 1 == max(1, item["review_round"]?.intValue ?? 0) ? last : [:]
    }

    /// What `from` (report_claims, or a review) says was run or looked at, a line
    /// each: never marked as checked. `file` only while it's in the evidence.
    private static func claimLines(_ from: Object, _ evidence: [JSONValue]) -> [Object] {
        (from["claims"]?.arrayValue ?? []).compactMap(\.objectValue).map { c in
            var l = line("note", "\(str(c, "what")): \(str(c, "result"))")
            if let file = c["file"], evidence.contains(where: { $0.objectValue?["name"] == file }) { l["file"] = file }
            return l
        }
    }

    /// "3 screenshots", "1 screenshot and 2 files", "2 files"; empty without any.
    private static func evidenceText(_ evidence: [JSONValue]) -> String {
        let shots = evidence.filter { $0.objectValue?["kind"]?.stringValue == "image" }.count, files = evidence.count - shots
        return [shots == 0 ? "" : plural(shots, "screenshot", "screenshots"), files == 0 ? "" : plural(files, "file", "files")]
            .filter { !$0.isEmpty }.joined(separator: " and ")
    }

    private static func line(_ mark: String, _ text: String, _ open: [String] = []) -> Object {
        var o: Object = ["mark": .string(mark), "text": .string(text)]
        if !open.isEmpty { o["open"] = .array(open.map { .string($0) }) }
        return o
    }

    /// A review was due and no agent gave one. While it's yours to review, a
    /// reviewer that couldn't start says so itself, in the verdict's text.
    private static func missedReview(_ item: Object, _ reviewMode: String) -> Bool {
        let state = str(item, "state"), verdict = str(item, "verdict"), done = state == "done"
        if reviewMode.isEmpty || reviewMode == "off" || str(item, "agent_review") == "reviewing" { return false }
        // Only checked work is reviewed; and one finished before Cortland kept
        // who accepted it doesn't say what was due.
        if !["pass", "none"].contains(str(item, "checks")) { return false }
        if done ? str(item, "accepted_by").isEmpty : state != "review" { return false }
        return verdict.isEmpty || (done && verdict == "needs_you" && str(item, "review_model").isEmpty)
    }

    private static func exceptions(of item: Object, _ reviewMode: String) -> [String] {
        var out = [checksException(item), str(item, "weakened_text")]
        // Why it got none, when Cortland said ("no agent review: …").
        let reason = str(item, "reason")
        if str(item, "state") == "review" && !decided(item) && reason.hasPrefix("no agent review: ") {
            out.append("N" + reason.dropFirst())
        } else if missedReview(item, reviewMode) {
            out.append("Not reviewed by an agent")
        }
        let reviewed = str(item, "reviewed_commit")
        if !reviewed.isEmpty { out.append("Commits since \(reviewed.prefix(7)) are from a fix, not reviewed") }
        let files = (item["uncommitted"]?.arrayValue ?? []).compactMap(\.stringValue)
        if !files.isEmpty {
            out.append("Uncommitted, so not on the branch: \(files.joined(separator: ", "))")
        } else if str(item, "worktree_note").hasPrefix(uncommittedNote) {
            out.append("Uncommitted changes left in its worktree")
        }
        return out.filter { !$0.isEmpty }
    }

    private static func reviewing(_ item: Object, _ model: String) -> String {
        if item["waits_for_window"]?.boolValue == true { return "review waits for a window" }
        return model.isEmpty ? "agent reviewing\u{2026}" : "\(model) reviewing\u{2026}"
    }

    /// The review in a line: "gemini-4-neon-medium approved 5fb73d5, round 2".
    private static func reviewerLine(_ item: Object) -> Object {
        let model = str(item, "review_model")
        if str(item, "agent_review") == "reviewing" {
            let text = reviewing(item, model)
            return line("note", model.isEmpty ? text.prefix(1).uppercased() + text.dropFirst() : text)
        }
        guard decided(item) else {
            // Earlier reviews, of work that went back or is checked again.
            guard let r = item["reviews"]?.arrayValue?.last?.objectValue else { return [:] }
            let by = str(r, "review_model"), said = str(r, "label")
            return line("note", "Review \(r["round"]?.intValue ?? 1)" + (by.isEmpty ? "" : " (\(by))") + (said.isEmpty ? "" : " · \(said)"),
                        ["review"])
        }
        let head = str(item, "review_head").prefix(7), round = item["review_round"]?.intValue ?? 0
        let who = model.isEmpty ? "An agent" : model, what = head.isEmpty ? "it" : String(head)
        let after = round > 1 ? ", round \(round)" : ""
        switch str(item, "verdict") {
        case "accept": return line("ok", "\(who) approved \(what)\(after)", ["review"])
        case "follow_ups": return line("ok", "\(who) approved \(what) with follow-ups\(after)", ["review"])
        case "send_back": return line("bad", "\(who) says send \(what) back\(after)", ["review"])
        default:
            return line("ask", model.isEmpty ? "No agent reviewed it: it's yours" : "\(who) left \(what) to you\(after)", ["review"])
        }
    }
}
