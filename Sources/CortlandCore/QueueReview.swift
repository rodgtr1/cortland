import CortlandDaemonProtocol
import CryptoKit
import Foundation

// The queue's checks and review, phase 3 (docs/queue.md in the Linux
// repository: States, "The runner" (checks, the base, attempts) and "The
// reviewer"; src/queue.{h,cpp} there). Pure: what the runner in cortlandd
// says, keeps and decides; nothing here runs git or a process.

/// How far the reviewer's verdict goes on its own.
public enum QueueReviewMode: String, CaseIterable, Sendable {
    case suggest, send_back, accept, off

    public init?(name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        guard let m = QueueReviewMode(rawValue: n) else { return nil }
        self = m
    }
}

public enum QueueVerdict: String, CaseIterable, Sendable {
    case accept, follow_ups, send_back, needs_you

    public init?(name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        guard let v = QueueVerdict(rawValue: n) else { return nil }
        self = v
    }

    /// As the cards say it: the reviewer's call, kept apart from "accepted".
    public var label: String {
        switch self {
        case .accept: return "approved"
        case .follow_ups: return "approved with follow-ups"
        case .send_back: return "send it back"
        case .needs_you: return "needs you"
        }
    }
}

/// What the runner does with a verdict.
public struct QueueReviewDecision: Equatable, Sendable {
    public enum Action: Sendable { case forYou, sendBack, accept }
    public var action: Action
    /// For you: why it's yours.
    public var why: String

    public init(_ action: Action, _ why: String = "") {
        self.action = action
        self.why = why
    }
}

/// What the checks' results say, split by whose they are (Linux's ChecksOutcome).
public struct QueueChecksOutcome: Equatable, Sendable {
    /// Failed or timed out running: the worker's to fix.
    public var failed: [String] = []
    /// Gave up waiting for a lock: a busy checkout, nobody's to fix.
    public var waited: [String] = []
    /// Failed, then passed alone: a suspected intermittent failure.
    public var intermittent: [String] = []
    /// The failed ones' output: what the worker is shown.
    public var tail = ""

    public var nothingToFix: Bool { failed.isEmpty && (!waited.isEmpty || !intermittent.isEmpty) }
}

/// What a reviewer must leave as it was (Linux's TreeSnap).
public struct QueueTreeSnap: Equatable, Sendable {
    public var head = ""
    public var tree = ""
    /// path → "XY <sha1 of its content>" (and "(HEAD)" → where it points).
    public var files: [String: String] = [:]

    public init(head: String = "", tree: String = "", files: [String: String] = [:]) {
        self.head = head
        self.tree = tree
        self.files = files
    }
}

extension Queue {
    /// Rounds a run's report may come back for uncommitted changes.
    public static let maxCommitRounds = 2
    public static let maxAttempts = 200
    public static let attemptOutputBytes = 16 * 1024

    // MARK: - What the worker is told

    public static func failureMessage(_ detail: String, tail: String) -> String {
        var out = "The checks failed after your report:\n\(detail.trimmingCharacters(in: .whitespacesAndNewlines))"
        let t = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { out += "\n\nLast output:\n\(String(t.suffix(3000)))" }
        out += "\n\nFix it, commit, and report again with cortland-ctl report."
        return out
    }

    public static func uncommittedList(_ files: [String]) -> String {
        let shown = 20
        var out = files.prefix(shown).joined(separator: ", ")
        if files.count > shown { out += " and \(files.count - shown) more" }
        return out
    }

    public static func uncommittedMessage(_ files: [String]) -> String {
        "You left uncommitted changes: \(uncommittedList(files)). Commit them, or delete them if they're scratch, then "
            + "report again with cortland-ctl report."
    }

    public static func checksOutcome(_ checks: [Verify.CheckJSON]) -> QueueChecksOutcome {
        var out = QueueChecksOutcome()
        for c in checks where c.state != "passed" {
            let why = c.reason ?? ""
            if c.state == "wait_timed_out" {
                out.waited.append("\(c.name): \(why.isEmpty ? "gave up waiting for a lock" : why)")
                continue
            }
            if c.intermittent == true {
                out.intermittent.append("\(c.name): failed (exit \(c.exitCode)), but \(c.replay?.test ?? "") passed when run "
                    + "again alone: a suspected intermittent failure, not a pass")
                continue
            }
            var line = "\(c.name): \(c.state) (exit \(c.exitCode))"
            if !why.isEmpty { line += ", " + why }
            out.failed.append(line)
            out.tail += String(c.outputTail.suffix(1500)) + "\n"
        }
        return out
    }

    /// What the worker is shown of the regressions: each regressed check's
    /// output, or, mixed with other failures, only the lines naming its new
    /// failures (and a location line under each).
    public static func regressionTail(_ itemChecks: [Verify.CheckJSON], _ c: BaseComparison) -> String {
        var out = ""
        for check in itemChecks {
            var mine: [String] = [], others: [String] = []
            for f in c.failures where f.check == check.name {
                if f.kind == "regression" { mine.append(f.test) } else { others.append(f.test) }
            }
            if mine.isEmpty { continue }
            if others.isEmpty {
                out += String(check.outputTail.suffix(1500)) + "\n"
                continue
            }
            let lines = check.outputTail.components(separatedBy: "\n")
            var kept: [String] = []
            var i = 0
            while i < lines.count {
                if mine.contains(where: { !$0.isEmpty && lines[i].contains($0 + "(") }) {
                    kept.append(lines[i])
                    if i + 1 < lines.count, lines[i + 1].trimmingCharacters(in: .whitespaces).hasPrefix("Loc:") {
                        i += 1
                        kept.append(lines[i])
                    }
                }
                i += 1
            }
            out += String(kept.joined(separator: "\n").suffix(1500)) + "\n"
        }
        return out
    }

    // MARK: - Files beside the report

    private static func reportsSibling(_ dir: String, _ id: String, _ suffix: String) -> String {
        ((reportPath(dir, id) as NSString).deletingPathExtension) + suffix
    }

    public static func attemptsPath(_ dir: String, _ id: String) -> String { reportsSibling(dir, id, ".attempts.jsonl") }
    public static func baseUpdatesPath(_ dir: String, _ id: String) -> String { reportsSibling(dir, id, ".base-updates.jsonl") }
    public static func reviewsPath(_ dir: String, _ id: String) -> String { reportsSibling(dir, id, ".reviews.json") }
    public static func reviewStatePath(_ dir: String, _ id: String) -> String { reportsSibling(dir, id, ".review-state.json") }
    public static func checksResultsPath(_ dir: String, _ id: String) -> String { reportsSibling(dir, id, ".checks.json") }
    public static func unsentFeedbackPath(_ dir: String, _ id: String) -> String { reportsSibling(dir, id, ".unsent.md") }
    public static func baselineRunsDir(_ dir: String) -> String { (dir as NSString).appendingPathComponent("baseline-runs") }
    public static func baselineCachePath(_ dir: String, _ key: String) -> String {
        (dir as NSString).appendingPathComponent("reports/baselines/\(key).json")
    }

    public static func encodeLine(_ v: JSONValue) -> Data? {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? e.encode(v)
    }

    static func jsonLines(_ path: String) -> [[String: JSONValue]] {
        guard let data = FileManager.default.contents(atPath: path) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap {
            (try? JSONDecoder().decode(JSONValue.self, from: Data($0)))?.objectValue
        }
    }

    @discardableResult
    public static func writeData(_ path: String, _ data: Data) -> Bool {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        return (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }

    static func appendLine(_ path: String, _ v: JSONValue) -> String {
        guard var line = encodeLine(v) else { return "couldn't encode it" }
        line.append(UInt8(ascii: "\n"))
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) {
            return writeData(path, line) ? "" : "couldn't write \(path)"
        }
        guard let h = FileHandle(forWritingAtPath: path) else { return "couldn't open \(path)" }
        defer { try? h.close() }
        do {
            try h.seekToEnd()
            try h.write(contentsOf: line)
        } catch { return error.localizedDescription }
        return ""
    }

    // MARK: - Check attempts

    /// One attempt from the checks' answer (verify_run's {ok, error, result}).
    /// `outcome`: pass, fail, not_new, unknown, intermittent, waited, stale,
    /// couldnt_run, none.
    public static func checkAttempt(_ it: QueueItem, response: [String: JSONValue], waitedMs: Int,
                                    outcome: String) -> [String: JSONValue] {
        var a: [String: JSONValue] = [
            "at": .string(now(ms: true)), "outcome": .string(outcome), "report": .string(it.reported),
            "branch": .string(it.branch), "base": .string(it.base), "base_commit": .string(it.baseCommit),
            "worktree": .string(it.worktree), "wait_ms": .number(Double(waitedMs)),
        ]
        guard response["ok"]?.boolValue == true else {
            a["error"] = .string(String((response["error"]?.stringValue ?? "").prefix(attemptOutputBytes)))
            return a
        }
        let res = response["result"]?.objectValue ?? [:]
        if let e = res["evidence"] { a["evidence"] = e }
        if res["reused"]?.boolValue == true { a["reused"] = .bool(true) }
        func bound(_ o: [String: JSONValue]) -> [String: JSONValue] {
            var o = o
            let tail = o["output_tail"]?.stringValue ?? ""
            let bytes = Data(tail.utf8)
            if bytes.count > attemptOutputBytes {
                o["output_tail"] = .string(String(decoding: bytes.suffix(attemptOutputBytes), as: UTF8.self))
                o["output_cut"] = .bool(true)
            }
            return o
        }
        a["checks"] = .array((res["checks"]?.arrayValue ?? []).map { v in
            var c = bound(v.objectValue ?? [:])
            if let r = c["replay"]?.objectValue { c["replay"] = .object(bound(r)) }
            return .object(c)
        })
        return a
    }

    public static func loadAttempts(_ dir: String, _ id: String) -> [[String: JSONValue]] {
        jsonLines(attemptsPath(dir, id))
    }

    /// The last attempt ([:] for none) and how many are kept.
    public static func lastAttempt(_ dir: String, _ id: String) -> (last: [String: JSONValue], count: Int) {
        let all = loadAttempts(dir, id)
        return (all.last ?? [:], all.count)
    }

    /// Adds it as the next attempt (its "n"); past maxAttempts the oldest
    /// after the first go. "" or why it couldn't be written.
    @discardableResult
    public static func appendAttempt(_ dir: String, _ id: String, _ attempt: [String: JSONValue]) -> String {
        let path = attemptsPath(dir, id)
        var have = loadAttempts(dir, id)
        var a = attempt
        a["n"] = .number(Double((have.last?["n"]?.intValue ?? 0) + 1))
        if have.count < maxAttempts { return appendLine(path, .object(a)) }
        have.append(a)
        while have.count > maxAttempts { have.remove(at: 1) }
        var data = Data()
        for o in have {
            guard let line = encodeLine(.object(o)) else { continue }
            data.append(line)
            data.append(UInt8(ascii: "\n"))
        }
        return writeData(path, data) ? "" : "couldn't write \(path)"
    }

    @discardableResult
    public static func appendBaseUpdate(_ dir: String, _ id: String, _ entry: [String: JSONValue]) -> String {
        var e = entry
        if e["at"] == nil { e["at"] = .string(now(ms: true)) }
        return appendLine(baseUpdatesPath(dir, id), .object(e))
    }

    public static func loadBaseUpdates(_ dir: String, _ id: String) -> [[String: JSONValue]] {
        jsonLines(baseUpdatesPath(dir, id))
    }

    // MARK: - Base results kept for reuse

    /// The kept result for `key` that ran at least `through` checks.
    public static func loadBaseline(_ dir: String, key: String, through: Int) -> Verify.BaselineResult? {
        guard key.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              let data = FileManager.default.contents(atPath: baselineCachePath(dir, key)),
              let o = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue,
              o["key"]?.stringValue == key, (o["through"]?.intValue ?? 0) >= through,
              let result = o["result"], let encoded = encodeLine(result) else { return nil }
        return try? JSONDecoder().decode(Verify.BaselineResult.self, from: encoded)
    }

    @discardableResult
    public static func saveBaseline(_ dir: String, key: String, through: Int, result: Verify.BaselineResult) -> Bool {
        guard let r = try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(result)),
              let data = encodeLine(.object(["key": .string(key), "through": .number(Double(through)),
                                             "at": .string(now(ms: true)), "result": r])) else { return false }
        return writeData(baselineCachePath(dir, key), data)
    }

    // MARK: - Reviews

    public static func readReviews(_ dir: String, _ id: String) -> [JSONValue] {
        guard let data = FileManager.default.contents(atPath: reviewsPath(dir, id)) else { return [] }
        return (try? JSONDecoder().decode([JSONValue].self, from: data)) ?? []
    }

    @discardableResult
    public static func writeReviews(_ dir: String, _ id: String, _ reviews: [JSONValue]) -> Bool {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? e.encode(reviews) else { return false }
        return writeData(reviewsPath(dir, id), data)
    }

    // MARK: - The reviewer

    /// The item's review:, else `configured` ([queue] review), else suggest.
    public static func reviewModeOf(_ it: QueueItem, configured: String) -> QueueReviewMode {
        QueueReviewMode(name: it.review) ?? QueueReviewMode(name: configured) ?? .suggest
    }

    public static func verdictLabel(_ name: String) -> String { QueueVerdict(name: name)?.label ?? "" }

    /// `round` is the review that gave the verdict; a send back goes by
    /// itself only while round <= maxRounds. needs_you is always yours.
    public static func decideReview(_ v: QueueVerdict, mode: QueueReviewMode, round: Int, maxRounds: Int) -> QueueReviewDecision {
        switch v {
        case .needs_you:
            return QueueReviewDecision(.forYou, "the reviewer leaves this one to you")
        case .accept, .follow_ups:
            if mode == .accept { return QueueReviewDecision(.accept) }
            return QueueReviewDecision(.forYou, "the reviewer would accept it; accepting is yours")
        case .send_back:
            if mode == .suggest || mode == .off {
                return QueueReviewDecision(.forYou, "the reviewer would send it back; its feedback is in Send back")
            }
            if round <= maxRounds { return QueueReviewDecision(.sendBack) }
            return QueueReviewDecision(.forYou, maxRounds == 1 ? "sent back once already; the next round is yours"
                : "sent back \(maxRounds) times already; the next round is yours")
        }
    }

    /// Its reviewer is at work: reviewing, and spawned, so a verdict can come.
    public static func reviewerStarted(_ it: QueueItem) -> Bool {
        it.state == .review && !it.reviewStarted.isEmpty && it.verdict.isEmpty
    }

    /// The command's short name: its --model, else its program.
    public static func shortWorker(_ command: String) -> String {
        let words = command.split(separator: " ").map(String.init)
        var i = 0
        while i + 1 < words.count {
            if words[i] == "--model" || words[i] == "-m" { return words[i + 1] }
            i += 1
        }
        if let w = words.first(where: { $0.hasPrefix("--model=") }) { return String(w.dropFirst(8)) }
        return words.first.map { ($0 as NSString).lastPathComponent } ?? ""
    }

    /// A reviewer at least as capable as the worker, from another family when
    /// one is installed; never a smaller model of the worker's family.
    public static func defaultReviewer(_ workerCommand: String, installed: ((String) -> Bool)? = nil) -> String {
        let opus = "claude --model opus"
        let neon = "agy --model gemini-4-neon-medium -i"
        let codex = "codex"
        let argv = splitCommand(workerCommand.trimmingCharacters(in: .whitespacesAndNewlines))
        let program = argv.first.map { ($0 as NSString).lastPathComponent } ?? ""
        func has(_ p: String) -> Bool { installed?(p) ?? false }
        if program == "codex" { return has("claude") || !has("agy") ? opus : neon }
        if program == "agy" || program == "gemini" { return has("claude") || !has("codex") ? opus : codex }
        if has("agy") { return neon }
        if has("codex") { return codex }
        return opus
    }

    /// The reviewer's command: the item's review_by, else [queue] reviewer,
    /// else defaultReviewer of the worker's command. As argv.
    public static func reviewerArgv(_ it: QueueItem, configured: String, workerCommand: String,
                                    installed: ((String) -> Bool)? = nil) -> [String] {
        var cmd = it.reviewBy.trimmingCharacters(in: .whitespacesAndNewlines)
        if cmd.isEmpty { cmd = configured.trimmingCharacters(in: .whitespacesAndNewlines) }
        if cmd.isEmpty {
            let w = it.worker.trimmingCharacters(in: .whitespacesAndNewlines)
            cmd = defaultReviewer(w.isEmpty ? workerCommand : w, installed: installed)
        }
        return splitCommand(cmd)
    }

    public static func reviewerModel(_ argv: [String]) -> String { shortWorker(argv.joined(separator: " ")) }

    static func fixOrigin(_ it: QueueItem) -> String {
        guard !it.fixOf.isEmpty else { return "" }
        return "This item is itself a fix of \(it.fixOf). Read the original task with cortland-ctl queue show \(it.fixOf) "
            + "(its \"spec\"; if it has a \"fix_of\" too, follow that back to the first item).\n"
    }

    /// The reviewer's part (its brief).
    public static func reviewerPart(_ it: QueueItem, checks: String, evidence: String = "") -> String {
        let base = it.base.isEmpty ? "<base>" : it.base
        let branch = it.branch.isEmpty ? "HEAD" : it.branch
        var part = "Review queue item \(it.id), as the request above describes it: you are its reviewer, not its "
            + "worker. A worker did it on branch \(branch), started from \(base); this worktree is that branch.\n"
            + "Read the change itself: git diff \(base)...\(branch) (and git log \(base)..\(branch)), and the code around it. "
            + "Judge it against the spec above and what it's done when. Don't go by the worker's report "
            + "or its commit messages: check the work, with fresh eyes.\n"
        let c = checks.trimmingCharacters(in: .whitespacesAndNewlines)
        part += "Checks: \(c.isEmpty ? "none ran" : c)\n"
        if !evidence.isEmpty {
            part += "Evidence: the worker's screenshots, recordings and other evidence are in \(evidence) (you can "
                + "read it, not change it). For a change to the interface, look at them: they're how you see it.\n"
        }
        part += fixOrigin(it)
        let id = it.id
        part += "Don't change anything: no edits, commits, checkouts, merges or pushes. You may run read-only "
            + "commands and the tests, leaving no new files. Cortland records the branch and the worktree as your "
            + "review starts: if either has changed when you give your verdict, it isn't acted on and goes to the "
            + "person.\n"
            + "Keep the bar high for real bugs: always flag a regression this change introduced, or a requirement of the "
            + "spec it misses, however many fixes came before.\n"
            + "Before you add a fix item, check for drift, above all when this item is itself a fix or the stack already "
            + "has follow-ups: pause and compare what you found with the original task's intent. If it's an edge case "
            + "that was there before this work, or a cleanup beside the original goal, don't chain another fix onto the "
            + "stack, where it holds up the PR. It's no reason to send the work back either: if nothing else is left, "
            + "give accept. Note it briefly in the sign-off, so the person can decide whether to queue it separately.\n"
            + "Give exactly one verdict, with cortland-ctl queue verdict \(id) <verdict> \"<text>\":\n"
            + "- accept: it does what the spec asks. The text is a short sign-off: what you checked and why it passes.\n"
            + "- follow_ups: it passes, but something the original task needs is left. First add each as a fix item, "
            + "cortland-ctl queue add --fix-of \(id) --test <each failing test> \"<what's left, where, how to tell it's fixed>\", then give "
            + "follow_ups with a sign-off that names them. It's compared with the queue and the default branch first: "
            + "if it isn't added because it may be known, compare the failing tests and causes, not titles, then do as "
            + "it says. Write each in plain English: what goes wrong, and when. No labels or code phrases. "
            + "When all that's left is known already, give accept, naming what has it.\n"
            + "- send_back: it doesn't do what the spec asks yet. The text is your feedback to the worker: what's "
            + "wrong, where, and what done looks like.\n"
            + "- needs_you: only for what isn't yours to decide or judge: a change of scope, a product choice, "
            + "something you can't judge; and a change to the interface you can't see (no screenshots of it"
            + (evidence.isEmpty ? "" : " in \(evidence)") + "). The "
            + "text says what the person must decide.\n"
            + "The verdict ends your review (your pane closes): don't report with cortland-ctl report, and don't ask "
            + "questions (a question is a needs_you)."
        return part
    }

    public static func reviewerDoneWhen(_ it: QueueItem) -> String {
        "You gave one verdict for \(it.id) with cortland-ctl queue verdict."
    }

    /// Whether the reviewer changed what it reviews; "" when nothing did.
    public static func reviewerChange(headBefore: String, headNow: String, treeBefore: String, treeNow: String,
                                      newCommits: Int, files: [String]) -> String {
        let moved = !headBefore.isEmpty && headNow != headBefore
        let touched = !treeBefore.isEmpty && treeNow != treeBefore
        if !moved && !touched { return "" }
        var what: [String] = []
        if moved {
            if newCommits > 0 { what.append(newCommits == 1 ? "1 new commit" : "\(newCommits) new commits") }
            else { what.append("the branch moved") }
        }
        if touched {
            if files.isEmpty {
                what.append("changes in the worktree")
            } else {
                var shown = Array(files.prefix(5))
                if files.count > 5 { shown.append("\(files.count - 5) more") }
                what.append("modified: " + shown.joined(separator: ", "))
            }
        }
        return "the reviewer changed the worktree (\(what.joined(separator: "; ")))"
    }

    /// The fix items the reviewer added in this review: `it`'s fixes created
    /// since its review started.
    public static func followupsOf(_ it: QueueItem, lookup: (String) -> QueueItem?) -> [String] {
        guard !it.reviewStarted.isEmpty, let since = clockTime(it.reviewStarted) else { return [] }
        return it.fixes.filter { id in
            guard let f = lookup(id), let made = clockTime(f.created) else { return false }
            return made >= since
        }
    }

    /// The worktree's state as a short hash ("clean" for none), from its files.
    public static func treeHash(_ files: [String: String]) -> String {
        guard !files.isEmpty else { return "clean" }
        guard let data = encodeLine(.object(files.mapValues { .string($0) })) else { return "clean" }
        return Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    /// `git status --porcelain=v1 -z --untracked-files=all` as [(XY, path)].
    public static func porcelainEntries(_ out: String) -> [(xy: String, path: String)] {
        let entries = out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var res: [(String, String)] = []
        var i = 0
        while i < entries.count {
            let e = entries[i]
            if e.count >= 4 {
                let xy = String(e.prefix(2))
                if xy.contains("R") || xy.contains("C") { i += 1 }  // its old path follows
                res.append((xy, String(e.dropFirst(3))))
            }
            i += 1
        }
        return res
    }
}
