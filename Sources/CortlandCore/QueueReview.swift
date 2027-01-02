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

extension Queue {
    /// The feedback the item's lead proposed when it escalated the verdict
    /// that's yours now; empty for none, or while undelivered feedback waits.
    public static func leadSendBackText(_ item: [String: JSONValue]) -> String {
        guard (item["unsent_feedback"]?.stringValue ?? "").isEmpty, item["state"]?.stringValue == "review",
              QueueVerdict(name: item["verdict"]?.stringValue ?? "") == .send_back,
              let last = item["reviews"]?.arrayValue?.last?.objectValue, last["action"]?.stringValue == "lead_escalated",
              last["round"]?.intValue == item["review_round"]?.intValue else { return "" }
        return last["reply"]?.stringValue ?? ""
    }

    /// What Send back's box starts with, from an item as queue_show (or the
    /// list) gives it: feedback that couldn't be delivered, else what the lead
    /// proposes, else the text of a send_back verdict, else nothing.
    public static func sendBackText(_ item: [String: JSONValue]) -> String {
        if let unsent = item["unsent_feedback"]?.stringValue, !unsent.isEmpty { return unsent }
        let verdict = QueueVerdict(name: item["verdict"]?.stringValue ?? "")
        guard item["state"]?.stringValue == "review", verdict == .send_back else { return "" }
        let proposed = leadSendBackText(item)
        if !proposed.isEmpty { return proposed }
        // The review has the whole text; the item's verdict_text is cut.
        if let last = item["reviews"]?.arrayValue?.compactMap(\.objectValue).last(where: { leadReviewText($0).isEmpty }),
           QueueVerdict(name: last["verdict"]?.stringValue ?? "") == verdict,
           last["round"]?.intValue == item["review_round"]?.intValue,
           let text = last["text"]?.stringValue, !text.isEmpty {
            return text
        }
        return item["verdict_text"]?.stringValue ?? ""
    }

    /// Whether the verdict makes Send back the main button, in Accept's place.
    public static func sendBackIsPrimary(_ verdict: String) -> Bool { QueueVerdict(name: verdict) == .send_back }

    /// The buttons of an item in review that can be the filled one.
    public enum ReviewButton: Sendable { case resume, recheck, sendBack, update, accept }

    /// The filled button of an item in review, on its card and in its drawer;
    /// nil for none, where the call is the person's or nothing says whether the
    /// work passes its checks.
    public static func mainReviewButton(_ item: [String: JSONValue]) -> ReviewButton? {
        let explain = item["checks_explain"]?.objectValue ?? [:]
        let status = explain["status"]?.stringValue ?? "", next = explain["next"]?.objectValue?["action"]?.stringValue ?? ""
        let verdict = item["verdict"]?.stringValue ?? ""
        if !(item["timed_out"]?.stringValue ?? "").isEmpty { return .resume }
        if next == "recheck" { return .recheck }
        if sendBackIsPrimary(verdict) { return .sendBack }
        let unchecked = ["couldnt_run", "waited", "stale"].contains(status)
            || (status == "pass" && explain["current"]?.boolValue == false)
        if unchecked || QueueVerdict(name: verdict) == .needs_you { return nil }
        return next == "update_recheck" ? .update : .accept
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
    /// The file a worktree on another checkout than its branch counts as.
    public static let otherCheckout = "(HEAD)"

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

/// The tests a change weakens, from `base` to the commit `head`, by
/// RiskScan's rules. `note`: why not all of it was scanned.
public struct QueueWeakenedScan: Equatable, Sendable {
    public var base: String
    public var head: String
    public var found: [String]
    public var note: String

    public init(base: String = "", head: String = "", found: [String] = [], note: String = "") {
        self.base = base
        self.head = head
        self.found = found
        self.note = note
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

    /// `filters`: why some may not be changed (`SandboxedGit.filterNote`).
    public static func uncommittedMessage(_ files: [String], filters: String = "") -> String {
        "You left uncommitted changes: \(uncommittedList(files)). Commit them, or delete them if they're scratch, then "
            + "report again with cortland-ctl report." + (filters.isEmpty ? "" : " \(filters): if that's all it is, just report again.")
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
        lastAttempts.value(attemptsPath(dir, id)) {
            let all = loadAttempts(dir, id)
            return (all.last ?? [:], all.count)
        } ?? ([:], 0)
    }

    private static let lastAttempts = FileCache<(last: [String: JSONValue], count: Int)>()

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
    /// itself only while round <= maxRounds. needs_you is always yours, and
    /// so is an accept with something in `held` (weakenedHold).
    public static func decideReview(_ v: QueueVerdict, mode: QueueReviewMode, round: Int, maxRounds: Int,
                                    held: String = "") -> QueueReviewDecision {
        switch v {
        case .needs_you:
            return QueueReviewDecision(.forYou, "the reviewer leaves this one to you")
        case .accept, .follow_ups:
            if mode == .accept { return held.isEmpty ? QueueReviewDecision(.accept) : QueueReviewDecision(.forYou, held) }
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

    // MARK: - Weakened tests

    /// The tests `head` weakens since `base`: the change read with git, and
    /// RiskScan's weakened-test rules over all of it. Blocks on git: call it
    /// off cortlandd's loop.
    public static func scanWeakened(_ root: String, base: String, head: String,
                                    git: RiskGit = RiskGitRunner.live) -> QueueWeakenedScan {
        var s = QueueWeakenedScan(base: base, head: head)
        func failed(_ why: String) -> QueueWeakenedScan {
            s.note = why
            return s
        }
        if head.isEmpty { return failed("its branch has no commit to read") }
        if base.isEmpty { return failed("no base commit was pinned when its branch was made") }
        func why(_ r: ProcessResult?) -> String {
            let line = r?.stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return line.isEmpty ? "git failed" : line
        }
        let from = git(root, ["rev-parse", "--verify", "--end-of-options", base + "^{commit}"])
        guard let from, from.succeeded else {
            return failed("its base commit \(base.prefix(12)) can't be read (\(why(from)))")
        }
        // In the main checkout, whose .gitattributes the worker's branch can't
        // change: its own could call a test file binary and hide what changed.
        let args = ["diff-tree", "-r", "--no-renames", "--no-color", "--no-ext-diff", "--no-textconv"]
        let commits = [trimmed(from.stdout), head]
        let names = git(root, args + ["--name-status", "-z"] + commits)
        guard let names, names.succeeded else {
            return failed("its changes since \(base.prefix(12)) can't be read (\(why(names)))")
        }
        let patch = git(root, ["-c", "core.quotePath=false"] + args + ["-p", "-U3", "--src-prefix=a/", "--dst-prefix=b/"] + commits)
        guard let patch, patch.succeeded else {
            return failed("its changes since \(base.prefix(12)) can't be read (\(why(patch)))")
        }
        let diffs = patchesByHeader(patch.stdout)
        let fields = names.stdout.split(separator: "\0").map(String.init)
        var changes: [RiskChange] = []
        for i in stride(from: 0, to: fields.count - 1, by: 2) {
            let path = fields[i + 1]
            changes.append(RiskChange(path: path, status: fields[i] == "D" ? .deleted : fields[i] == "A" ? .added : .modified,
                                      diff: diffs["diff --git a/\(path) b/\(path)"] ?? ""))
        }
        var notes: [String] = []
        // Code git shows no lines of (a NUL byte makes it "binary") can't be read.
        if let c = changes.first(where: { c in
            c.status != .deleted && RiskScan.isCodeFile(c.path)
                && (c.diff.isEmpty || (c.diff.contains("\nBinary files ") && !c.diff.contains("\n@@ ")))
        }) { notes.append("git doesn't show what changed in \(c.path)") }
        let scan = RiskScan.scan(changes)
        if !scan.complete { notes.append("the change is too big to scan all of it") }
        s.note = notes.joined(separator: "; ")
        s.found = scan.findings.filter { $0.category == .weakenedTest }
            .map { weakenedLabel($0.message, path: $0.path, line: $0.line) }
        return s
    }

    /// A patch's files, by their "diff --git" line. By bytes: a Character can
    /// hold a file's "\r\n", which isn't a "\n".
    private static func patchesByHeader(_ patch: String) -> [String: String] {
        var out: [String: String] = [:]
        var header = ""
        var section: [UInt8] = []
        func close() {
            if !header.isEmpty { out[header, default: ""] += String(decoding: section, as: UTF8.self) }
            section = []
        }
        let mark = Array("diff --git ".utf8)
        for line in patch.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            if line.starts(with: mark) {
                close()
                header = String(decoding: line, as: UTF8.self)
            }
            section += line
            section.append(0x0A)
        }
        close()
        return out
    }

    /// One found, for a list: "test skipped in a.test.ts:3 (web/a.test.ts:3)".
    /// The message names the file alone; its folder too, when it's in one.
    static func weakenedLabel(_ message: String, path: String, line: Int) -> String {
        let at = line > 0 ? "\(path):\(line)" : path
        return simplified(message.hasSuffix(at) ? message : "\(message) (\(at))")
    }

    /// Keeps a scan on the item.
    public static func recordWeakened(_ it: inout QueueItem, _ scan: QueueWeakenedScan) {
        let most = 50
        var shown = Array(scan.found.prefix(most))
        if scan.found.count > most { shown.append("and \(scan.found.count - most) more") }
        it.weakenedScanned = scan.head
        it.weakenedFound = shown.joined(separator: "; ")
        it.weakenedNote = simplified(scan.note)
    }

    /// What the scan found, or why it couldn't look, as the panel, the brief
    /// and the person's notice say it; empty: nothing to say.
    public static func weakenedText(_ it: QueueItem) -> String {
        var parts: [String] = []
        if !it.weakenedFound.isEmpty { parts.append("Weakened tests: \(it.weakenedFound)") }
        if !it.weakenedNote.isEmpty { parts.append("Couldn't check all of it for weakened tests: \(it.weakenedNote)") }
        return parts.joined(separator: ". ")
    }

    public static func allowsWeakenedTests(_ it: QueueItem) -> Bool { trimmed(it.weakenedTests).lowercased() == "allow" }

    /// Why an agent's accept of `commit` is the person's instead: weakened
    /// tests, or no finished scan of that commit. Empty: nothing holds it.
    /// Doesn't look at weakened_tests: allow, which counts only as the person
    /// approved it.
    public static func weakenedHold(_ it: QueueItem, commit: String) -> String {
        let text = weakenedText(it)
        if !text.isEmpty { return text }
        if commit.isEmpty || it.weakenedScanned != commit {
            return "Couldn't check it for weakened tests: the commit reviewed wasn't scanned"
        }
        return ""
    }

    /// Why a verdict is held, as verdict_held keeps it: the `files` the reviewer
    /// changed (`changed`), else what the scan for weakened tests came to.
    public static func heldBecause(_ it: QueueItem, changed: Bool, files: [String]) -> String {
        if changed { return files.contains(QueueTreeSnap.otherCheckout) ? "other_checkout" : "files_changed" }
        return it.weakenedFound.isEmpty ? "tests_unchecked" : "tests_removed"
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
        var part = "Review queue item \(it.id), as the request above describes it: you are its reviewer. A "
            + "worker did it on branch \(branch), started from \(base); this worktree is that branch.\n"
            + "Read the change itself: git diff \(base)...\(branch) (and git log \(base)..\(branch)), and the code around it. "
            + "Judge it against the spec above and what it's done when. Don't go by the worker's report, "
            + "its list or its commit messages: check the work.\n"
            + "Ask what happens right after the changed step, and when it's quick with what's built, try the situation the person described, through to the end, not only the part that changed (leave no files or processes behind, and never touch the person's running Cortland). List what you tried, or that you only read it: trying nothing is no reason for send_back or needs_you.\n"
        let c = checks.trimmingCharacters(in: .whitespacesAndNewlines)
        part += "Checks: \(c.isEmpty ? "none ran" : c)\n"
        if !evidence.isEmpty {
            part += "Evidence: the worker's screenshots, recordings and other evidence are in \(evidence) (you can "
                + "read it, not change it). For a change to the interface, look at them.\n"
        }
        let weakened = weakenedText(it)
        if !weakened.isEmpty {
            part += weakened + ". " + (allowsWeakenedTests(it)
                ? "The spec allows weakened tests (weakened_tests: allow): check that these are what it asks for.\n"
                : "Look at this yourself, and say in your text whether the spec calls for it. Cortland doesn't accept the "
                    + "item on your accept or follow_ups while this stands: it goes to the person with your sign-off. Give "
                    + "send_back when the worker should put it right.\n")
        } else if !it.weakenedScanned.isEmpty {
            part += "Weakened tests (deleted, skipped, fewer assertions): Cortland's scan found none.\n"
        }
        part += fixOrigin(it)
        let id = it.id
        part += "Don't change anything: no edits, commits, checkouts, merges or pushes. You may run read-only "
            + "commands and the tests, leaving no new files. If the branch or the worktree has changed when you give "
            + "your verdict, it isn't acted on and goes to the person.\n"
            + "Keep the bar high for real bugs: always flag a regression this change introduced, or a requirement of the "
            + "spec it misses, however many fixes came before.\n"
            + "Before you add a fix item, check for drift, above all when this item is itself a fix or the stack already "
            + "has follow-ups: compare what you found with the original task's intent. If it's an edge case that was there "
            + "before this work, or a cleanup beside the goal, don't chain another fix onto the stack, nor send the work "
            + "back for it: if nothing else is left, give accept. Note it briefly in the sign-off.\n"
            + "Give exactly one verdict, with cortland-ctl queue verdict \(id) <verdict> \"<text>\" --claims -. What you ran "
            + "or looked at goes in the list on stdin, not in the text too: \(claimsForm).\n"
            + "- accept: it does what the spec asks. The text is a sign-off of at most two sentences: what you judged, "
            + "and any concern.\n"
            + "- follow_ups: it passes, but something the original task needs is left. First add each as a fix item, "
            + "cortland-ctl queue add --fix-of \(id) --test <each failing test> \"<what's left, where, how to tell it's fixed>\", then give "
            + "follow_ups, its sign-off naming them. It's compared with the queue and the default branch first: "
            + "if it isn't added because it may be known, compare the failing tests and causes, not titles: "
            + "--distinct \"<why, naming each item>\" for another problem, --uncertain \"<what you saw>\" when "
            + "you can't tell, and the rest alone when part is known. Related fixes small enough to review in one sitting "
            + "are one item. Write each in plain English: what goes wrong, and when. No labels or code phrases. "
            + "When all that's left is known already, give accept, naming what has it: follow_ups needs an item you added. "
            + "Never leave a finding out: each is added or in your sign-off.\n"
            + "- send_back: it doesn't do what the spec asks yet. The text is your feedback to the worker: what's "
            + "wrong, where, and what done looks like. Its first sentence stands alone, as the item's timeline shows it "
            + "as why it went back: short and plain, what goes wrong for whoever uses it, for someone who hasn't read "
            + "the code (no file names, functions or line numbers: they come after it).\n"
            + "- needs_you: only for what isn't yours to decide or judge: a change of scope, a product choice, "
            + "something you can't judge; and a change to the interface you can't see (no screenshots of it"
            + (evidence.isEmpty ? "" : " in \(evidence)") + "). The "
            + "text says what the person must decide.\n"
            + "The verdict closes your pane: don't report with cortland-ctl report, and don't ask "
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
