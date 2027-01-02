import CortlandDaemonProtocol
import CryptoKit
import Darwin
import Foundation

// The queue (docs/queue.md in the Linux repository, the spec): a
// per-repository backlog of specs that Cortland runs one task each. This is
// the pure core, ported from the Linux app's src/queue.{h,cpp}: item and
// stack files, ids, the state machine, the dependency and ready rules, and
// the trust gate. Nothing here touches git or the config; whether the repo
// has checks comes in as an input. File format and actions stay identical
// across both apps.

public enum QueueState: String, CaseIterable, Sendable {
    case draft, ready, running, checking, review, blocked, stale, done, dropped

    public init?(name: String) {
        self.init(rawValue: name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

/// When an item with `after` starts: once you accept every item it's after
/// (accept), once each passes its checks (checks), or once each is accepted
/// and its accepted commit is in the default branch (merged).
public enum QueueAfterMode: String, CaseIterable, Sendable {
    case accept, checks, merged
}

/// What happens to an item; each is an arrow in queue.md's States diagram.
public enum QueueEvent: CaseIterable, Sendable {
    case markReady          // draft → ready
    case start              // ready → running (slot free, deps met)
    case report             // running → checking (worker reports)
    case checksPass         // checking → review
    case checksFail         // checking → running (one automatic round), then → review
    case accept             // review → done
    case sendBack           // review → running (your feedback)
    case retry              // review | blocked | stale → ready
    case ask                // running → blocked (worker asks / stuck at a prompt)
    case answer             // blocked → running
    case exit               // running → review (worker exits)
    case timeout            // running → review (times out)
    case dependencyChanged  // started → stale (a dependency was retried or dropped)
    case drop               // any → dropped
    case resume             // review | blocked → running (its gone worker resumed)
    case recheck            // review → checking
    case unready            // ready → draft (Move to draft)

    public var name: String {
        switch self {
        case .markReady: return "ready"
        case .start: return "start"
        case .report: return "report"
        case .checksPass: return "pass checks"
        case .checksFail: return "fail checks"
        case .accept: return "accept"
        case .sendBack: return "send back"
        case .retry: return "retry"
        case .ask: return "block"
        case .answer: return "answer"
        case .exit: return "exit"
        case .timeout: return "time out"
        case .dependencyChanged: return "go stale"
        case .drop: return "drop"
        case .resume: return "resume"
        case .recheck: return "recheck"
        case .unready: return "move to draft"
        }
    }
}

/// One field of the front matter as it was in the file: its key and its full
/// text (the "key: value" line plus any indented lines under it), kept so a
/// rewrite leaves unknown and unchanged fields exactly as they were. A
/// comment or stray line has an empty key.
public struct QueueField: Equatable, Sendable {
    public var key: String
    public var raw: String
    public init(key: String, raw: String) {
        self.key = key
        self.raw = raw
    }
}

public struct QueueItem: Equatable, Sendable {
    public var id = ""  // from the file name, "q7k2m"
    public var title = ""
    public var state: QueueState = .draft
    public var worker = ""
    public var after: [String] = []
    public var afterMode: QueueAfterMode = .accept
    /// The files and folders it plans to change, repository-relative. Empty:
    /// not known, which never means "none". Advice only.
    public var paths: [String] = []
    /// The failing tests a fix is for, as its finder gave them.
    public var tests: [String] = []
    public var stack = ""
    public var doneWhen = "verify"
    public var timeout = ""
    public var budgetUsd = ""
    public var order: Int?  // panel order, written by drag to reorder (queue order)
    public var sandbox = true
    public var created = ""
    // Added by Cortland as the item runs.
    public var task = ""
    public var workerId = ""
    public var branch = ""
    public var base = ""
    public var baseCommit = ""
    public var worktree = ""
    /// Whether an agent whose work is on its branch ran in a sandbox: "true",
    /// "false", or "" for a run from before this was kept.
    public var ranSandboxed = ""
    public var started = ""
    public var reported = ""
    public var checks = ""  // "pass" | "fail" | "none" | "" (not run yet)
    public var checked = ""
    public var checksDetail = ""
    public var finished = ""
    public var worktreeNote = ""
    public var reason = ""  // why it's blocked, stale, or in review without passing
    public var autoRounds = 0
    public var commitRounds = 0
    public var uncommitted: [String] = []
    public var commitNote = ""
    public var fixes: [String] = []
    public var fixOf = ""
    /// Paths you allowed this item's sandbox to write.
    public var sandboxAllow: [String] = []
    /// The agent review: who reviews (review_by) and how far its verdict goes
    /// (review: suggest | send_back | accept | off).
    public var reviewBy = ""
    public var review = ""
    /// "allow", or empty: an agent's accept is held for you while the change
    /// weakens tests.
    public var weakenedTests = ""
    /// Added by Cortland as a report goes to review: the commit it scanned for
    /// weakened tests, what it found ("; " between them), and why it couldn't
    /// scan all of it. Cleared when the review is over.
    public var weakenedScanned = ""
    public var weakenedFound = ""
    public var weakenedNote = ""
    /// report_claims: the list its worker gave with the report (parseClaims), as
    /// compact JSON; cleared when that report no longer stands.
    public var reportClaims = ""
    public var reviewer = ""
    public var reviewModel = ""
    public var reviewPending = ""
    public var reviewStarted = ""
    public var reviewRound = 0
    public var verdict = ""
    public var verdictText = ""
    /// What the reviewer itself said, which `verdict` isn't once Cortland left
    /// the item to you instead; "none": no reviewer gave one. Empty with a
    /// verdict: from before this was kept.
    public var verdictGiven = ""
    /// Why its verdict didn't count: tests_removed, tests_unchecked,
    /// files_changed or other_checkout (Queue.heldBecause).
    public var verdictHeld = ""
    public var followups: [String] = []
    public var reviewHead = ""
    public var reviewTree = ""
    public var acceptedBy = ""
    public var acceptedCommit = ""
    public var prDismissed = ""
    public var prDismissedCommit = ""
    public var prUrl = ""
    public var prBranch = ""
    public var prPushed = ""
    public var publishedCommit = ""
    public var publishedAt = ""
    /// The planning agent's pane that answers the worker's questions first
    /// (a pane id or name; "none": no lead).
    public var lead = ""
    public var leadConversation = ""
    public var leadWorkspace = ""
    /// The conversation it was planned in: the first lead's, kept once the lead
    /// changed. Empty until then: `leadConversation` is it (`discussionOf`).
    public var leadDiscussion = ""
    public var leadAsked = ""
    public var leadNote = ""
    public var leadDelivered = ""
    public var unsent = ""
    public var unsentPane = ""
    public var unsentNote = ""
    public var workerConversation = ""
    public var workerWorkspace = ""
    public var reviewerConversation = ""
    public var reviewerWorkspace = ""
    public var autoResumes = 0
    public var reviewRestarted = false
    public var runningSince = ""
    public var ranSecs = 0
    public var checksWaitMs = 0
    public var timedOut = ""
    public var mergeTarget = ""
    public var prRepair = ""
    /// When you started a fix on its branch, at the accepted commit: what's
    /// committed there since is yours to accept with Update PR.
    public var fixStarted = ""
    /// The commit accepted before you first accepted a fix's commits on top
    /// of it: nobody reviewed what's between it and `acceptedCommit`.
    public var reviewedCommit = ""

    public var body = ""  // the spec, verbatim
    public var fields: [QueueField] = []  // front matter as parsed, in file order

    public init(id: String = "") { self.id = id }
}

public struct QueueStack: Equatable, Sendable {
    public var id = ""  // "s9qd2"
    public var title = ""
    public var items: [String] = []  // in order
    public var dismissed = ""
    public var prUrl = ""
    public var prBranch = ""
    public var prPushed = ""
    public var publishedCommit = ""
    public var publishedAt = ""
    public var lead = ""
    public var leadConversation = ""
    public var leadWorkspace = ""
    public var leadDiscussion = ""
    public var body = ""  // text above the first phase in the stack file
    public var fields: [QueueField] = []

    public init(id: String = "") { self.id = id }
}

public struct QueueTransition: Equatable, Sendable {
    public var state: QueueState?  // nil: the event isn't allowed here
    public var error = ""
    public var ok: Bool { state != nil }
}

public struct QueueParsedStack: Sendable {
    public var stack: QueueStack
    public var items: [QueueItem]
}

public enum Queue {
    /// How many automatic rounds a failed check gets before the item goes to
    /// review marked failing.
    public static let maxAutoRounds = 1
    /// `lead: none`: no lead.
    public static let noLead = "none"

    // MARK: - States

    public static func holdsSlot(_ s: QueueState) -> Bool { s == .running || s == .checking || s == .blocked }

    /// Started on its branch, so a changed dependency leaves it stale.
    public static func started(_ s: QueueState) -> Bool {
        s == .running || s == .checking || s == .blocked || s == .review
    }

    /// The state machine. `autoRoundsUsed` only matters for checksFail.
    public static func next(_ s: QueueState, _ e: QueueEvent, autoRoundsUsed: Int = 0) -> QueueTransition {
        func to(_ t: QueueState) -> QueueTransition { QueueTransition(state: t) }
        switch e {
        case .markReady: if s == .draft { return to(.ready) }
        case .start: if s == .ready { return to(.running) }
        case .report: if s == .running { return to(.checking) }
        case .checksPass: if s == .checking { return to(.review) }
        case .checksFail: if s == .checking { return to(autoRoundsUsed < maxAutoRounds ? .running : .review) }
        case .accept: if s == .review { return to(.done) }
        case .sendBack: if s == .review { return to(.running) }
        case .retry: if s == .review || s == .blocked || s == .stale { return to(.ready) }
        case .ask: if s == .running { return to(.blocked) }
        case .answer: if s == .blocked { return to(.running) }
        case .exit, .timeout: if s == .running { return to(.review) }
        case .dependencyChanged: if started(s) { return to(.stale) }
        case .drop:
            if s != .dropped { return to(.dropped) }
            return QueueTransition(state: nil, error: "already dropped")
        case .resume: if s == .review || s == .blocked { return to(.running) }
        case .recheck: if s == .review { return to(.checking) }
        case .unready: if s == .ready { return to(.draft) }
        }
        return QueueTransition(state: nil, error: "can't \(e.name) an item that's \(s.rawValue)")
    }

    static func clockText(_ date: Date) -> String {
        utcFormatter("yyyy-MM-dd'T'HH:mm:ss'Z'").string(from: date)
    }

    public static func clockTime(_ s: String) -> Date? {
        if let d = utcFormatter("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").date(from: s) { return d }
        return utcFormatter("yyyy-MM-dd'T'HH:mm:ss'Z'").date(from: s)
    }

    static func utcFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        return f
    }

    /// Now in UTC, as the queue writes times: with milliseconds or without.
    public static func now(ms: Bool = false, at date: Date = Date()) -> String {
        utcFormatter(ms ? "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'" : "yyyy-MM-dd'T'HH:mm:ss'Z'").string(from: date)
    }

    /// How long this run has been running at `now`: ran_secs plus the current stretch.
    public static func runSeconds(_ it: QueueItem, now: Date) -> Int {
        var secs = it.ranSecs
        var since = clockTime(it.runningSince)
        if since == nil, it.runningSince.isEmpty, it.ranSecs == 0, it.state == .running { since = clockTime(it.started) }
        if let since, it.state == .running { secs += max(0, Int(now.timeIntervalSince(since))) }
        return secs
    }

    /// Leaves the worker's wait for its turn to run heavy checks (`from` to
    /// `to`) out of this run's running time: the current stretch starts that
    /// much later. Only what's in the current stretch, as blocked time is out already.
    public static func skipCheckWait(_ it: inout QueueItem, from: Date, to: Date) {
        guard it.state == .running else { return }
        var since = clockTime(it.runningSince)
        if since == nil, it.runningSince.isEmpty, it.ranSecs == 0 { since = clockTime(it.started) }
        guard let since else { return }
        let waited = to.timeIntervalSince(max(from, since))
        guard waited > 0 else { return }
        it.runningSince = now(ms: true, at: since + waited)
    }

    /// Moves the item along `event`, keeping its fields in step (Linux's queue::apply).
    @discardableResult
    public static func apply(_ it: inout QueueItem, _ e: QueueEvent, error: inout String, reason: String = "",
                             now when: Date = Date()) -> Bool {
        let t = next(it.state, e, autoRoundsUsed: it.autoRounds)
        guard let to = t.state else {
            error = t.error
            return false
        }
        let from = it.state
        if from == .running && to != .running {
            it.ranSecs = runSeconds(it, now: when)
            it.runningSince = ""
        }
        it.state = to
        // An unsent message matters only while the item waits on it: a question
        // until it's answered (or the item leaves blocked another way), any
        // other until the item moves on.
        if from == .blocked { clearUnsentQuestion(&it) }
        if e == .start || e == .report || e == .accept || e == .drop { clearUnsent(&it) }
        if e == .start || e == .sendBack || e == .resume || e == .retry {
            it.ranSecs = 0
            it.runningSince = ""
            it.timedOut = ""
        }
        if it.state == .running && from != .running { it.runningSince = clockText(when) }
        func clearReview() {
            it.reviewer = ""
            it.reviewModel = ""
            it.reviewPending = ""
            it.reviewStarted = ""
            it.verdict = ""
            it.verdictText = ""
            it.verdictGiven = ""
            it.verdictHeld = ""
            it.followups = []
            it.reviewHead = ""
            it.reviewTree = ""
            recordWeakened(&it, QueueWeakenedScan())
            it.reviewerConversation = ""
            it.reviewerWorkspace = ""
            it.reviewRestarted = false
        }
        switch e {
        case .checksPass:
            it.checks = "pass"
            it.reason = ""
            it.reviewRestarted = false
        case .checksFail:
            it.checks = "fail"
            if it.state == .running {
                it.autoRounds += 1
                it.reportClaims = ""
            } else {
                it.reason = reason.isEmpty ? "checks failed" : reason
            }
        case .sendBack, .resume:
            it.leadAsked = ""
            it.leadNote = ""
            it.leadDelivered = ""
            it.checks = ""
            it.reason = ""
            it.autoRounds = 0
            it.reportClaims = ""  // the next report's its own
            clearReview()
        case .accept:
            it.leadAsked = ""
            it.leadNote = ""
            it.leadDelivered = ""
        case .recheck:
            it.leadAsked = ""
            it.leadNote = ""
            it.leadDelivered = ""
            it.reason = ""
            it.autoRounds = maxAutoRounds
            clearReview()
        case .retry:
            it.task = ""
            it.workerId = ""
            it.branch = ""
            it.base = ""
            it.baseCommit = ""
            it.worktree = ""
            it.ranSandboxed = ""
            it.started = ""
            it.reported = ""
            it.reportClaims = ""
            it.checks = ""
            it.checksDetail = ""
            it.checked = ""
            it.finished = ""
            it.worktreeNote = ""
            it.reason = ""
            it.autoRounds = 0
            it.commitRounds = 0
            it.uncommitted = []
            it.commitNote = ""
            clearReview()
            it.reviewRound = 0
            it.acceptedBy = ""
            it.acceptedCommit = ""
            it.fixStarted = ""
            it.reviewedCommit = ""
            it.leadAsked = ""
            it.leadNote = ""
            it.leadDelivered = ""
            clearUnsent(&it)
            it.workerConversation = ""
            it.workerWorkspace = ""
            it.autoResumes = 0
            it.checksWaitMs = 0
        case .ask:
            it.reason = reason
            it.leadAsked = ""
            it.leadNote = ""
            it.leadDelivered = ""
        case .answer, .start:
            it.reason = ""
            it.leadAsked = ""
            it.leadNote = ""
            it.leadDelivered = ""
        case .exit: it.reason = reason.isEmpty ? "worker exited" : reason
        case .timeout: it.reason = reason.isEmpty ? "timed out" : reason
        case .dependencyChanged: it.reason = reason.isEmpty ? "base changed" : reason
        case .unready: it.reason = ""
        default: break
        }
        return true
    }

    @discardableResult
    public static func apply(_ it: inout QueueItem, _ e: QueueEvent, reason: String = "", now: Date = Date()) -> Bool {
        var error = ""
        return apply(&it, e, error: &error, reason: reason, now: now)
    }

    // MARK: - Ids and paths

    private static let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")

    static func newId(prefix: String, taken: (String) -> Bool, random: (Int) -> Int) -> String {
        for _ in 0..<1000 {
            let id = prefix + String((0..<4).map { _ in alphabet[random(alphabet.count) % alphabet.count] })
            if !taken(id) { return id }
        }
        return ""
    }

    /// "q" plus four characters from the task id alphabet, retried until
    /// `taken` says it's free; empty when none was.
    public static func newItemId(taken: (String) -> Bool,
                                 random: (Int) -> Int = { Int.random(in: 0..<$0) }) -> String {
        newId(prefix: "q", taken: taken, random: random)
    }

    public static func newStackId(taken: (String) -> Bool,
                                  random: (Int) -> Int = { Int.random(in: 0..<$0) }) -> String {
        newId(prefix: "s", taken: taken, random: random)
    }

    public static func isItemId(_ s: String) -> Bool { s.range(of: "^q[a-z2-9]{4}$", options: .regularExpression) != nil }
    public static func isStackId(_ s: String) -> Bool { s.range(of: "^s[a-z2-9]{4}$", options: .regularExpression) != nil }

    public static func queueDir(_ repoRoot: String) -> String { (repoRoot as NSString).appendingPathComponent(".cortland/queue") }
    public static func itemPath(_ dir: String, _ id: String) -> String { (dir as NSString).appendingPathComponent(id + ".md") }
    public static func stackPath(_ dir: String, _ id: String) -> String {
        (dir as NSString).appendingPathComponent("stacks/" + id + ".md")
    }

    // MARK: - Front matter

    private static let itemKeys = [
        "title", "state", "worker", "after", "after_mode", "stack", "done_when", "timeout", "budget_usd", "order",
        "sandbox", "created", "task", "worker_id", "branch", "base", "worktree", "started", "reported", "checks",
        "reason", "auto_rounds", "fixes", "fix_of", "checked", "checks_detail", "finished", "worktree_note",
        "sandbox_allow", "review_by", "review", "weakened_tests", "reviewer", "weakened_scanned", "weakened_found",
        "weakened_note", "report_claims", "review_model", "review_pending", "review_started",
        "review_round", "verdict", "verdict_text", "verdict_given", "verdict_held", "followups", "review_head", "review_tree", "accepted_by",
        "accepted_commit", "pr_dismissed", "pr_dismissed_commit", "pr_url", "pr_branch", "pr_pushed",
        "published_commit", "published_at", "lead", "lead_conversation", "lead_workspace", "lead_discussion", "lead_asked", "lead_note",
        "lead_delivered", "unsent", "unsent_pane", "unsent_note", "worker_conversation", "worker_workspace",
        "reviewer_conversation", "reviewer_workspace", "auto_resumes", "review_restarted", "commit_rounds",
        "uncommitted", "commit_note", "running_since", "ran_secs", "timed_out", "checks_wait_ms", "base_commit",
        "paths", "tests", "merge_target", "pr_repair", "fix_started", "reviewed_commit", "ran_sandboxed",
    ]
    private static let stackKeys = [
        "title", "items", "dismissed", "pr_url", "pr_branch", "pr_pushed", "published_commit", "published_at", "lead",
        "lead_conversation", "lead_workspace", "lead_discussion",
    ]
    /// What a phase of a stack plan may set under its heading.
    private static let phaseKeys = ["worker", "done_when", "after_mode", "timeout", "budget_usd", "sandbox", "review_by",
                                    "review", "weakened_tests", "paths"]

    /// The item's plain text fields, by front matter key.
    private static func stringFields() -> [String: WritableKeyPath<QueueItem, String>] {
        [
            "title": \.title, "worker": \.worker, "stack": \.stack, "timeout": \.timeout, "budget_usd": \.budgetUsd,
            "created": \.created, "task": \.task, "worker_id": \.workerId, "branch": \.branch, "base": \.base,
            "base_commit": \.baseCommit, "worktree": \.worktree, "ran_sandboxed": \.ranSandboxed, "started": \.started, "reported": \.reported,
            "checks": \.checks, "reason": \.reason, "commit_note": \.commitNote, "fix_of": \.fixOf,
            "merge_target": \.mergeTarget, "pr_repair": \.prRepair, "fix_started": \.fixStarted,
            "reviewed_commit": \.reviewedCommit, "checked": \.checked,
            "checks_detail": \.checksDetail, "finished": \.finished, "worktree_note": \.worktreeNote,
            "review_by": \.reviewBy, "reviewer": \.reviewer, "review_model": \.reviewModel,
            "weakened_tests": \.weakenedTests, "weakened_scanned": \.weakenedScanned,
            "weakened_found": \.weakenedFound, "weakened_note": \.weakenedNote,
            "report_claims": \.reportClaims,
            "review_pending": \.reviewPending, "review_started": \.reviewStarted, "verdict": \.verdict,
            "verdict_text": \.verdictText, "verdict_given": \.verdictGiven, "verdict_held": \.verdictHeld, "review_head": \.reviewHead, "review_tree": \.reviewTree,
            "accepted_by": \.acceptedBy, "pr_dismissed": \.prDismissed, "pr_dismissed_commit": \.prDismissedCommit,
            "pr_url": \.prUrl, "pr_branch": \.prBranch, "pr_pushed": \.prPushed, "accepted_commit": \.acceptedCommit,
            "published_commit": \.publishedCommit, "published_at": \.publishedAt, "lead": \.lead,
            "lead_conversation": \.leadConversation, "lead_workspace": \.leadWorkspace,
            "lead_discussion": \.leadDiscussion, "lead_asked": \.leadAsked,
            "lead_note": \.leadNote, "lead_delivered": \.leadDelivered, "unsent": \.unsent,
            "unsent_pane": \.unsentPane, "unsent_note": \.unsentNote, "worker_conversation": \.workerConversation,
            "worker_workspace": \.workerWorkspace, "reviewer_conversation": \.reviewerConversation,
            "reviewer_workspace": \.reviewerWorkspace, "running_since": \.runningSince, "timed_out": \.timedOut,
        ]
    }

    private static func listFields() -> [String: WritableKeyPath<QueueItem, [String]>] {
        ["after": \.after, "tests": \.tests, "uncommitted": \.uncommitted, "fixes": \.fixes,
         "sandbox_allow": \.sandboxAllow, "followups": \.followups]
    }

    /// Counts, written only when not 0.
    private static func countFields() -> [String: WritableKeyPath<QueueItem, Int>] {
        ["auto_rounds": \.autoRounds, "commit_rounds": \.commitRounds, "review_round": \.reviewRound,
         "auto_resumes": \.autoResumes, "ran_secs": \.ranSecs, "checks_wait_ms": \.checksWaitMs]
    }

    /// "key:" at the start of a line: the key, or nil.
    static func lineKey(_ line: String) -> String? {
        let chars = Array(line)
        guard let first = chars.first, first == "_" || (first.isASCII && first.isLetter) else { return nil }
        var i = 1
        while i < chars.count, chars[i].isASCII, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "-" {
            i += 1
        }
        guard i < chars.count, chars[i] == ":" else { return nil }
        if i + 1 < chars.count, !chars[i + 1].isWhitespace { return nil }
        return String(chars[..<i])
    }

    static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Qt's simplified(): trimmed, and every run of whitespace one space.
    public static func simplified(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func unquote(_ value: String) -> String {
        let v = trimmed(value)
        if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") {
            var out = ""
            let inner = Array(v.dropFirst().dropLast())
            var i = 0
            while i < inner.count {
                if inner[i] == "\\", i + 1 < inner.count { i += 1 }
                out.append(inner[i])
                i += 1
            }
            return out
        }
        if v.count >= 2, v.hasPrefix("'"), v.hasSuffix("'") {
            return String(v.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return v
    }

    private static func removeComment(_ s: String) -> String {
        s.replacingOccurrences(of: "(^|\\s+)#(\\s.*)?$", with: "", options: .regularExpression)
    }

    /// Where the quoted text that opens at `from` ends, just past its closing
    /// quote; nil when `from` isn't a quote or it never closes.
    private static func quotedEnd(_ v: [Unicode.Scalar], _ from: Int) -> Int? {
        guard from < v.count, v[from] == "\"" || v[from] == "'" else { return nil }
        let q = v[from]
        var i = from + 1
        while i < v.count {
            if q == "\"" && v[i] == "\\" {
                i += 2
                continue
            }
            if v[i] != q {
                i += 1
                continue
            }
            if q == "'" && i + 1 < v.count && v[i + 1] == q {
                i += 2
                continue
            }
            return i + 1
        }
        return nil
    }

    /// The first place in a list at or after `from` where `found` holds, outside
    /// its quoted entries (a quote only opens one at the entry's start); its
    /// count when there's none.
    private static func findUnquoted(_ v: [Unicode.Scalar], from: Int, where found: (Int) -> Bool) -> Int {
        var entryStart = true
        var i = from
        while i < v.count {
            if entryStart, let end = quotedEnd(v, i) {
                i = end
                if i >= v.count { break }
            }
            if found(i) { return i }
            entryStart = v[i] == "," || (entryStart && v[i].properties.isWhitespace)
            i += 1
        }
        return v.count
    }

    private static func text<S: Sequence>(_ scalars: S) -> String where S.Element == Unicode.Scalar {
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars)
        return String(out)
    }

    /// The value of a field's text: what follows "key:" with a trailing " # …"
    /// comment removed, and an indented "- x" list under the key read as [x, …].
    static func valueOf(_ raw: String) -> String {
        let lines = raw.components(separatedBy: "\n")
        let first = lines[0]
        var v = first.firstIndex(of: ":").map { trimmed(String(first[first.index(after: $0)...])) } ?? ""
        if v.hasPrefix("\"") || v.hasPrefix("'") {
            // A quoted value ends at its closing quote; a comment may follow.
            let chars = Array(v.unicodeScalars)
            if let end = quotedEnd(chars, 0) { v = text(chars[..<end]) }
        } else if v.hasPrefix("[") {
            // A list: a '#' inside a quoted entry isn't a comment.
            let chars = Array(v.unicodeScalars)
            let end = findUnquoted(chars, from: 1) { i in
                chars[i] == "#" && chars[i - 1].properties.isWhitespace
                    && (i + 1 == chars.count || chars[i + 1].properties.isWhitespace)
            }
            v = text(chars[..<end])
        } else {
            v = removeComment(v)
        }
        if v.isEmpty && lines.count > 1 {
            var entries: [String] = []
            for line in lines.dropFirst() {
                let l = trimmed(line)
                guard l.hasPrefix("- ") else { continue }
                var entry = trimmed(String(l.dropFirst(2)))
                if !entry.hasPrefix("\"") && !entry.hasPrefix("'") { entry = removeComment(entry) }
                entries.append(entry)
            }
            if !entries.isEmpty { return "[" + entries.joined(separator: ", ") + "]" }
        }
        return trimmed(v)
    }

    static func listOf(_ value: String) -> [String] {
        var v = trimmed(value)
        if v.hasPrefix("[") && v.hasSuffix("]") && v.count >= 2 { v = String(v.dropFirst().dropLast()) }
        let chars = Array(v.unicodeScalars)
        var out: [String] = []
        var from = 0
        while from <= chars.count {
            // A comma inside a quoted entry is part of it.
            let end = findUnquoted(chars, from: from) { chars[$0] == "," }
            let entry = unquote(text(chars[from..<end]))
            if !entry.isEmpty { out.append(entry) }
            from = end + 1
        }
        return out
    }

    static func formatString(_ input: String) -> String {
        let s = input.replacingOccurrences(of: "\n", with: " ")
        if s.isEmpty { return s }
        let risky = "(^[\\[\\]{}#&*!|>'\"%@,`-])|(:\\s)|(:$)|(\\s#)|(^\\s)|(\\s$)"
        guard s.range(of: risky, options: .regularExpression) != nil else { return s }
        return quoted(s)
    }

    private static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func formatList(_ l: [String]) -> String {
        if l.isEmpty { return "" }
        let parts = l.map { s in
            let entry = formatString(s)
            // A comma would end the entry, unless it's quoted.
            let bare = entry.unicodeScalars.contains(",") && !entry.hasPrefix("\"")
            return bare ? quoted(entry) : entry
        }
        return "[" + parts.joined(separator: ", ") + "]"
    }

    static func isFalse(_ v: String) -> Bool { ["false", "no", "off", "0"].contains(trimmed(v).lowercased()) }

    struct FrontMatterError: Error { let message: String }

    /// Splits "---\n<fields>---\n<body>". No front matter: no fields, all body.
    static func splitFrontMatter(_ text: String) -> Result<(fields: [QueueField], body: String), FrontMatterError> {
        guard text.hasPrefix("---\n") || text == "---" else { return .success(([], text)) }
        var fields: [QueueField] = []
        // By lines after the opening "---".
        let rest = text == "---" ? "" : String(text.dropFirst(4))
        var remaining = Substring(rest)
        while true {
            let line: Substring
            let last: Bool
            if let nl = remaining.firstIndex(of: "\n") {
                line = remaining[..<nl]
                remaining = remaining[remaining.index(after: nl)...]
                last = false
            } else {
                line = remaining
                remaining = ""
                last = true
            }
            var l = String(line)
            if l.hasSuffix("\r") { l.removeLast() }
            if l == "---" { return .success((fields, last ? "" : String(remaining))) }
            if let key = lineKey(l) {
                fields.append(QueueField(key: key, raw: l))
            } else if let prev = fields.last, !prev.key.isEmpty, l.isEmpty || l.first!.isWhitespace {
                fields[fields.count - 1].raw += "\n" + l
            } else {
                fields.append(QueueField(key: "", raw: l))  // a comment or stray line, kept as it was
            }
            if last { break }
        }
        return .failure(FrontMatterError(message: "front matter has no closing ---"))
    }

    /// Front matter for `keys`: lines from the file stay as they were while
    /// their value hasn't changed (comments and all), changed ones are
    /// rewritten in place, cleared ones go, unknown ones stay, and new ones
    /// follow in `keys` order.
    static func renderFrontMatter(keys: [String], fields: [QueueField], current: (String) -> String,
                                  normalize: (String, String) -> String) -> String {
        var out = "---\n"
        var written: Set<String> = []
        for f in fields {
            if f.key.isEmpty || !keys.contains(f.key) {
                out += f.raw + "\n"
                continue
            }
            if written.contains(f.key) { continue }
            written.insert(f.key)
            let now = current(f.key)
            if normalize(f.key, f.raw) == now {
                out += f.raw + "\n"
            } else if !now.isEmpty {
                out += f.key + ": " + now + "\n"
            }
        }
        for key in keys where !written.contains(key) {
            let now = current(key)
            if !now.isEmpty { out += key + ": " + now + "\n" }
        }
        return out + "---\n"
    }

    public static func reviewModeName(_ name: String) -> String? {
        let n = trimmed(name).lowercased().replacingOccurrences(of: "-", with: "_")
        return ["suggest", "send_back", "accept", "off"].contains(n) ? n : nil
    }

    /// Sets one field from its value; false with `error` for a bad state,
    /// after_mode, review or weakened_tests.
    static func setItemField(_ it: inout QueueItem, _ key: String, _ value: String, error: inout String) -> Bool {
        let v = unquote(value)
        switch key {
        case "state":
            if v.isEmpty {
                it.state = .draft
            } else if let s = QueueState(name: v) {
                it.state = s
            } else {
                error = "unknown state '\(v)'"
                return false
            }
        case "after_mode":
            guard let m = v.isEmpty ? .accept : QueueAfterMode(rawValue: v) else {
                error = "after_mode is accept, checks or merged, not '\(v)'"
                return false
            }
            it.afterMode = m
        case "paths":
            // One that can't be used stays as written: the item's paths are
            // then unknown, and adding it says why (plannedPathsError).
            var out: [String] = []
            for p in listOf(value) {
                let path = plannedPath(p).path ?? p
                if !out.contains(path) { out.append(path) }
            }
            it.paths = out
        case "done_when": it.doneWhen = v.isEmpty ? "verify" : v
        case "order": it.order = Int(v)
        case "sandbox": it.sandbox = !isFalse(v)
        case "review":
            if !v.isEmpty && reviewModeName(v) == nil {
                error = "review is suggest, send_back, accept or off, not '\(v)'"
                return false
            }
            it.review = v.isEmpty ? "" : reviewModeName(v)!
        case "weakened_tests":
            let allow = trimmed(v).lowercased()
            if !allow.isEmpty && allow != "allow" {
                error = "weakened_tests is allow, or left out, not '\(v)'"
                return false
            }
            it.weakenedTests = allow
        case "review_restarted": it.reviewRestarted = v == "true"
        default:
            if let kp = stringFields()[key] {
                it[keyPath: kp] = v
            } else if let kp = listFields()[key] {
                it[keyPath: kp] = listOf(value)
            } else if let kp = countFields()[key] {
                it[keyPath: kp] = max(0, Int(v) ?? 0)
            }
        }
        return true
    }

    static func itemField(_ it: QueueItem, _ key: String) -> String {
        switch key {
        case "state": return it.state.rawValue
        case "after_mode": return it.afterMode == .accept ? "" : it.afterMode.rawValue
        case "paths": return formatList(it.paths)
        case "done_when": return it.doneWhen == "verify" ? "" : formatString(it.doneWhen)
        case "order": return it.order.map(String.init) ?? ""
        case "sandbox": return it.sandbox ? "" : "false"
        case "review_restarted": return it.reviewRestarted ? "true" : ""
        case "review": return formatString(it.review)
        default:
            if let kp = stringFields()[key] { return formatString(it[keyPath: kp]) }
            if let kp = listFields()[key] { return formatList(it[keyPath: kp]) }
            if let kp = countFields()[key] { return it[keyPath: kp] == 0 ? "" : String(it[keyPath: kp]) }
            return ""
        }
    }

    static func normalizeItemField(_ key: String, _ raw: String) -> String {
        var tmp = QueueItem()
        var error = ""
        guard setItemField(&tmp, key, valueOf(raw), error: &error) else { return "\u{1}invalid" }
        return itemField(tmp, key)
    }

    // MARK: - Files' text

    /// An item file: front matter between "---" lines, then the spec
    /// verbatim. A file without front matter is all spec, and a draft. Fails
    /// on a bad state, after_mode, review or weakened_tests, or front matter
    /// that never closes.
    public static func parseItem(_ text: String, id: String) -> Result<QueueItem, QueueError> {
        var it = QueueItem(id: id)
        switch splitFrontMatter(text) {
        case .failure(let e): return .failure(QueueError(e.message))
        case .success(let split):
            it.fields = split.fields
            it.body = split.body
        }
        var error = ""
        for f in it.fields where itemKeys.contains(f.key) {
            if !setItemField(&it, f.key, valueOf(f.raw), error: &error) { return .failure(QueueError(error)) }
        }
        return .success(it)
    }

    public static func renderItem(_ it: QueueItem) -> String {
        renderFrontMatter(keys: itemKeys, fields: it.fields, current: { itemField(it, $0) },
                          normalize: normalizeItemField) + it.body
    }

    private static func stackStrings() -> [String: WritableKeyPath<QueueStack, String>] {
        ["title": \.title, "dismissed": \.dismissed, "pr_url": \.prUrl, "pr_branch": \.prBranch,
         "pr_pushed": \.prPushed, "published_commit": \.publishedCommit, "published_at": \.publishedAt,
         "lead": \.lead, "lead_conversation": \.leadConversation, "lead_workspace": \.leadWorkspace,
         "lead_discussion": \.leadDiscussion]
    }

    public static func parseStackFile(_ text: String, id: String) -> Result<QueueStack, QueueError> {
        var st = QueueStack(id: id)
        switch splitFrontMatter(text) {
        case .failure(let e): return .failure(QueueError(e.message))
        case .success(let split):
            st.fields = split.fields
            st.body = split.body
        }
        let strings = stackStrings()
        for f in st.fields {
            if f.key == "items" {
                st.items = listOf(valueOf(f.raw))
            } else if let kp = strings[f.key] {
                st[keyPath: kp] = unquote(valueOf(f.raw))
            }
        }
        return .success(st)
    }

    public static func renderStack(_ st: QueueStack) -> String {
        let strings = stackStrings()
        func current(_ s: QueueStack, _ k: String) -> String {
            if k == "items" { return formatList(s.items) }
            return strings[k].map { formatString(s[keyPath: $0]) } ?? ""
        }
        func normalize(_ k: String, _ raw: String) -> String {
            var tmp = QueueStack()
            if let kp = strings[k] { tmp[keyPath: kp] = unquote(valueOf(raw)) } else { tmp.items = listOf(valueOf(raw)) }
            return current(tmp, k)
        }
        return renderFrontMatter(keys: stackKeys, fields: st.fields, current: { current(st, $0) },
                                 normalize: normalize) + st.body
    }

    /// Whether `text` is a `stack: true` plan.
    public static func isStackPlan(_ text: String) -> Bool {
        guard case .success(let split) = splitFrontMatter(text) else { return false }
        for f in split.fields where f.key == "stack" { return unquote(valueOf(f.raw)).lowercased() == "true" }
        return false
    }

    static func trimBlankLines(_ lines: [String]) -> String {
        var from = 0, to = lines.count
        while from < to && trimmed(lines[from]).isEmpty { from += 1 }
        while to > from && trimmed(lines[to - 1]).isEmpty { to -= 1 }
        if from == to { return "" }
        return lines[from..<to].joined(separator: "\n") + "\n"
    }

    /// A `stack: true` plan: one item per "##" section (outside code fences),
    /// titled by its heading, each after the one before. The first phase is
    /// after whatever the plan's own `after` names. The plan's other fields
    /// are every phase's defaults; a phase overrides worker, done_when,
    /// after_mode, paths, timeout, budget_usd, sandbox, review_by, review or
    /// weakened_tests with "key: value" lines right under its heading.
    public static func parseStackPlan(_ text: String, taken: (String) -> Bool,
                                      random: (Int) -> Int = { Int.random(in: 0..<$0) }) -> Result<QueueParsedStack, QueueError> {
        let plan: QueueItem
        switch parseItem(text, id: "") {
        case .failure(let e): return .failure(e)
        case .success(let p): plan = p
        }
        var preamble: [String] = []
        var sections: [(title: String, lines: [String])] = []
        var fenced = false
        for line in plan.body.components(separatedBy: "\n") {
            let t = trimmed(line)
            if t.hasPrefix("```") || t.hasPrefix("~~~") { fenced.toggle() }
            if !fenced && line.hasPrefix("## ") {
                var title = trimmed(String(line.dropFirst(3)))
                while title.hasSuffix("#") { title.removeLast() }
                sections.append((trimmed(title), []))
                continue
            }
            if sections.isEmpty { preamble.append(line) } else { sections[sections.count - 1].lines.append(line) }
        }
        if sections.isEmpty { return .failure(QueueError("a stack: true file needs one \"## \" section per phase")) }

        var made: Set<String> = []
        let isTaken = { (id: String) in made.contains(id) || taken(id) }
        var stack = QueueStack(id: newStackId(taken: isTaken, random: random))
        made.insert(stack.id)
        stack.title = plan.title
        stack.lead = plan.lead
        stack.leadConversation = plan.leadConversation
        stack.leadWorkspace = plan.leadWorkspace
        stack.body = trimBlankLines(preamble)

        var templ = plan
        templ.fields = plan.fields.filter { !$0.key.isEmpty && $0.key != "title" && $0.key != "stack" && $0.key != "after" }

        var items: [QueueItem] = []
        var previous = plan.after
        var error = ""
        for sec in sections {
            var it = templ
            it.id = newItemId(taken: isTaken, random: random)
            made.insert(it.id)
            it.title = sec.title
            it.stack = stack.id
            it.after = previous
            var i = 0
            while i < sec.lines.count && trimmed(sec.lines[i]).isEmpty { i += 1 }
            while i < sec.lines.count {
                guard let key = lineKey(sec.lines[i]), phaseKeys.contains(key) else { break }
                var raw = sec.lines[i]
                if key == "paths" && valueOf(raw).isEmpty {
                    while i + 1 < sec.lines.count && trimmed(sec.lines[i + 1]).hasPrefix("- ") {
                        i += 1
                        raw += "\n" + sec.lines[i]
                    }
                }
                if !setItemField(&it, key, valueOf(raw), error: &error) { return .failure(QueueError(error)) }
                i += 1
            }
            it.body = trimBlankLines(Array(sec.lines[i...]))
            stack.items.append(it.id)
            previous = [it.id]
            items.append(it)
        }
        return .success(QueueParsedStack(stack: stack, items: items))
    }

    // MARK: - Planned paths

    /// A planned path from the repository's top folder, cleaned; nil with
    /// why when it can't be one.
    public static func plannedPath(_ raw: String) -> (path: String?, why: String) {
        let p = trimmed(raw)
        if p.isEmpty { return (nil, "is empty") }
        if p.hasPrefix("/") || p == "~" || p.hasPrefix("~/") {
            return (nil, "is absolute: write it from the repository's top folder")
        }
        if p.contains("\"") { return (nil, "has a quote or a comma in it: name its folder instead") }
        if p.contains("*") || p.contains("?") {
            return (nil, "has a wildcard: name the file, or the folder for everything in it")
        }
        let clean = cleanPath(p)
        if clean == ".." || clean.hasPrefix("../") { return (nil, "is outside the repository") }
        if clean == "." { return (nil, "is the whole repository: name files or folders in it") }
        return (clean, "")
    }

    public static func plannedPathsError(_ item: QueueItem) -> String {
        for p in item.paths {
            let r = plannedPath(p)
            if r.path == nil { return "planned path '\(p)' \(r.why)" }
        }
        return ""
    }

    /// Qt's QDir::cleanPath: no "." parts, ".." resolved where it can be, no
    /// doubled or trailing "/".
    public static func cleanPath(_ path: String) -> String {
        if path.isEmpty { return path }
        let absolute = path.hasPrefix("/")
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == "..", let last = parts.last, last != ".." {
                parts.removeLast()
                continue
            }
            if part == "..", absolute { continue }
            parts.append(String(part))
        }
        let joined = parts.joined(separator: "/")
        if absolute { return "/" + joined }
        return joined.isEmpty ? "." : joined
    }

    // MARK: - The agent's limits and the trust gate

    /// An item an agent's pane adds: nothing in its front matter may widen
    /// what runs. Its sandbox stays on with no extra mounts, its worker and
    /// reviewer are [queue]'s, its review is suggest or send_back at most,
    /// weakened tests aren't allowed, and the fields Cortland sets as it runs are cleared. Returns the front
    /// matter keys it dropped or changed, for a note.
    public static func limitAgentItem(_ it: inout QueueItem) -> [String] {
        var dropped: [String] = []
        func drop(_ key: String, _ had: Bool) { if had { dropped.append(key) } }
        drop("worker", !it.worker.isEmpty)
        it.worker = ""
        drop("review_by", !it.reviewBy.isEmpty)
        it.reviewBy = ""
        let review = trimmed(it.review).lowercased()
        if !review.isEmpty && review != "suggest" && review != "send_back" {
            dropped.append("review")
            it.review = ""
        }
        drop("weakened_tests", !it.weakenedTests.isEmpty)
        it.weakenedTests = ""
        drop("sandbox", !it.sandbox)
        it.sandbox = true
        drop("sandbox_allow", !it.sandboxAllow.isEmpty)
        it.sandboxAllow = []
        let runtime = !it.task.isEmpty || !it.workerId.isEmpty || !it.branch.isEmpty || !it.base.isEmpty
            || !it.baseCommit.isEmpty || !it.worktree.isEmpty || !it.started.isEmpty || !it.reported.isEmpty
            || !it.ranSandboxed.isEmpty
            || !it.checks.isEmpty || !it.checksDetail.isEmpty || !it.checked.isEmpty || !it.finished.isEmpty
            || !it.worktreeNote.isEmpty || !it.reason.isEmpty || it.autoRounds != 0 || it.commitRounds != 0
            || !it.uncommitted.isEmpty || !it.commitNote.isEmpty || !it.reviewer.isEmpty || !it.reviewModel.isEmpty
            || !it.weakenedScanned.isEmpty || !it.weakenedFound.isEmpty || !it.weakenedNote.isEmpty
            || !it.reportClaims.isEmpty
            || !it.reviewPending.isEmpty || !it.reviewStarted.isEmpty || it.reviewRound != 0 || !it.verdict.isEmpty
            || !it.verdictText.isEmpty || !it.verdictGiven.isEmpty || !it.verdictHeld.isEmpty || !it.followups.isEmpty || !it.reviewHead.isEmpty || !it.reviewTree.isEmpty
            || !it.acceptedBy.isEmpty || !it.acceptedCommit.isEmpty || !it.leadAsked.isEmpty || !it.leadNote.isEmpty
            || !it.leadDelivered.isEmpty || !it.unsent.isEmpty || !it.fixes.isEmpty || !it.fixOf.isEmpty
            || !it.mergeTarget.isEmpty || !it.prRepair.isEmpty || !it.fixStarted.isEmpty || !it.reviewedCommit.isEmpty
            || !it.workerConversation.isEmpty
            || !it.workerWorkspace.isEmpty || !it.reviewerConversation.isEmpty || !it.reviewerWorkspace.isEmpty
            || it.autoResumes != 0 || it.reviewRestarted || !it.runningSince.isEmpty || it.ranSecs != 0
            || !it.timedOut.isEmpty || it.checksWaitMs != 0
        if runtime { dropped.append("Cortland's run fields") }
        let state = it.state
        it.state = .review  // any state Retry leaves from
        apply(&it, .retry)
        it.state = state
        it.fixes = []
        it.fixOf = ""
        it.mergeTarget = ""
        it.prRepair = ""
        drop("pr_url", !it.prUrl.isEmpty)
        it.prUrl = ""
        drop("pr_branch", !it.prBranch.isEmpty)
        it.prBranch = ""
        drop("pr_pushed", !it.prPushed.isEmpty)
        it.prPushed = ""
        drop("published_commit", !it.publishedCommit.isEmpty)
        it.publishedCommit = ""
        drop("published_at", !it.publishedAt.isEmpty)
        it.publishedAt = ""
        return dropped
    }

    /// The fields that widen what runs beyond the defaults (what
    /// limitAgentItem drops), in the front matter's spelling; empty: nothing
    /// to trust.
    public static func privilegedFields(_ it: QueueItem) -> [String] {
        var out: [String] = []
        if !trimmed(it.worker).isEmpty { out.append("worker") }
        if !trimmed(it.reviewBy).isEmpty { out.append("review_by") }
        let review = trimmed(it.review).lowercased()
        if review == "accept" || review == "off" { out.append("review") }
        if allowsWeakenedTests(it) { out.append("weakened_tests") }
        if !it.sandbox { out.append("sandbox") }
        if !it.sandboxAllow.isEmpty { out.append("sandbox_allow") }
        return out
    }

    /// A sha256 (hex) of those fields, normalized: what the person approved.
    /// The same bytes as the Linux app's (Qt's compact JSON, keys sorted).
    public static func privilegedHash(_ it: QueueItem) -> String {
        let allow = Array(Set(it.sandboxAllow.map { cleanPath(trimmed($0)) })).sorted()
        let json = "{\"review\":\(jsonString(trimmed(it.review).lowercased()))"
            + ",\"review_by\":\(jsonString(trimmed(it.reviewBy)))"
            + ",\"sandbox\":\(it.sandbox ? "true" : "false")"
            + ",\"sandbox_allow\":[\(allow.map(jsonString).joined(separator: ","))]"
            // Only when set, so what was approved before there was such a field still is.
            + (allowsWeakenedTests(it) ? ",\"weakened_tests\":\"allow\"" : "")
            + ",\"worker\":\(jsonString(trimmed(it.worker)))}"
        return SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A JSON string as Qt writes it.
    static func jsonString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{8}": out += "\\b"
            case "\u{c}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    /// Whether the item may run as it is: true when it has no privileged
    /// fields, or the person approved them as they are now. Otherwise false,
    /// with `why` naming the fields that need approving.
    public static func privilegedTrusted(_ store: QueueTrustStore, root: String, item: QueueItem) -> (ok: Bool, why: String) {
        let fields = privilegedFields(item)
        if fields.isEmpty || store.isTrusted(root: root, id: item.id, hash: privilegedHash(item)) { return (true, "") }
        let one = fields.count == 1
        return (false, "needs your approval to run: \(fields.joined(separator: ", ")) \(one ? "is" : "are") set in the item "
            + "file, not approved by you (it may have come with a clone, pull or edit). Check \(one ? "it" : "them") "
            + "in its details, then Mark ready")
    }

    /// The trust gate at the launch boundary: a ready item whose privileged
    /// fields aren't what you approved (one that came ready from a pull, or
    /// was edited since) goes back to a draft instead of starting, its reason
    /// naming the fields. Returns why, or "" when it may run (nothing changed).
    @discardableResult
    public static func holdUntrusted(_ item: inout QueueItem, store: QueueTrustStore, root: String) -> String {
        let check = privilegedTrusted(store, root: root, item: item)
        if check.ok { return "" }
        if item.state == .ready {
            item.state = .draft
            item.reason = "couldn't start: \(check.why)"
        }
        return check.why
    }

    // MARK: - Rules

    /// Ready rule: an item can be marked ready only from draft, and in a repo
    /// with no checks only if its done_when is a sentence (not "verify").
    public static func canMarkReady(_ it: QueueItem, repoHasChecks: Bool) -> (ok: Bool, why: String) {
        let t = next(it.state, .markReady)
        if !t.ok { return (false, t.error) }
        if !repoHasChecks {
            let dw = trimmed(it.doneWhen)
            let sentence = dw.lowercased() != "verify" && dw.split(whereSeparator: { $0.isWhitespace }).count >= 2
            if !sentence {
                return (false, "this repo has no checks, so its done_when must be a sentence saying what done looks "
                    + "like, for the worker to report against (or set up checks in .cortland/verify.toml)")
            }
        }
        return (true, "")
    }

    /// Move to draft: a ready item that has never started may go back to
    /// draft. Empty when it may; otherwise why not.
    public static func unreadyBlocker(_ it: QueueItem) -> String {
        if !next(it.state, .unready).ok {
            return "\(it.id) is \(it.state.rawValue): only a ready item that hasn't started moves back to draft"
        }
        var ran: [String] = []
        if !it.task.isEmpty { ran.append("task \(it.task)") }
        if !it.workerId.isEmpty { ran.append("worker \(it.workerId)") }
        if !it.branch.isEmpty { ran.append("branch \(it.branch)") }
        if !it.worktree.isEmpty { ran.append("worktree \(it.worktree)") }
        if !it.started.isEmpty { ran.append("started \(it.started)") }
        if !it.reported.isEmpty { ran.append("reported \(it.reported)") }
        if !ran.isEmpty {
            return "\(it.id) has started (\(ran.joined(separator: ", "))): it stays as it is; drop it, or wait for its review"
        }
        return ""
    }

    public typealias Lookup = (String) -> QueueItem?

    /// The cycle `item` waits on, as [qa, qb, qa], through the `after` of
    /// items not started yet (draft, ready, stale). Empty: none.
    public static func dependencyCycle(_ it: QueueItem, lookup: Lookup) -> [String] {
        var path: [String] = []
        var cycle: [String] = []
        var seen: Set<String> = []
        func visit(_ at: QueueItem) -> Bool {
            path.append(at.id)
            seen.insert(at.id)
            for id in at.after {
                if let i = path.firstIndex(of: id) {
                    cycle = Array(path[i...]) + [id]
                    return true
                }
                if seen.contains(id) { continue }
                if let d = lookup(id), d.state == .draft || d.state == .ready || d.state == .stale, visit(d) { return true }
            }
            path.removeLast()
            return false
        }
        _ = visit(it)
        return cycle
    }

    /// Whether a done dependency's accepted commit is in the default branch,
    /// and if not, why. What an after_mode: merged item waits on.
    public struct Landing: Sendable {
        public var landed: Bool
        public var why: String
        public init(landed: Bool = false, why: String = "") {
            self.landed = landed
            self.why = why
        }
    }

    /// Dependency rule: accept mode needs every item it's after done; checks
    /// mode needs each done or in review with passing checks; merged mode
    /// needs each done and `landed` (without `landed`, nothing has: it fails
    /// closed). `why` names first what never clears by itself.
    public static func depsMet(_ it: QueueItem, lookup: Lookup,
                               landed: ((QueueItem) -> Landing)? = nil) -> (met: Bool, why: String) {
        let merged = it.afterMode == .merged
        var stuck: [String] = [], waits: [String] = []
        for id in it.after {
            guard let d = lookup(id) else {
                stuck.append("\(id) not found")
                continue
            }
            if d.state == .dropped {
                stuck.append("\(id) was dropped")
            } else if d.state == .done && merged {
                let l = landed?(d) ?? Landing()
                if !l.landed { waits.append(l.why.isEmpty ? "can't tell whether \(id)'s accepted commit is merged" : l.why) }
            } else if d.state == .done {
                continue
            } else if it.afterMode == .checks && d.state == .review && d.checks == "pass" {
                continue
            } else if it.afterMode == .checks {
                waits.append("waits for \(id) to pass its checks")
            } else if merged {
                waits.append("waits for \(id) to be accepted, then merged")
            } else {
                waits.append("waits for \(id) to be accepted")
            }
        }
        if stuck.isEmpty && waits.isEmpty { return (true, "") }
        if !stuck.isEmpty { return (false, stuck.joined(separator: "; ")) }
        let cycle = dependencyCycle(it, lookup: lookup)
        if !cycle.isEmpty { return (false, "a cycle in after, so it never starts: " + cycle.joined(separator: " → ")) }
        return (false, merged ? waits.joined(separator: "; ") : waits[0])
    }

    /// Items in panel order: by `order` (unordered last), then `created`, then id.
    public static func panelOrder(_ items: [QueueItem]) -> [QueueItem] {
        items.enumerated().sorted { a, b in
            let oa = a.element.order ?? Int.max, ob = b.element.order ?? Int.max
            if oa != ob { return oa < ob }
            if a.element.created != b.element.created { return a.element.created < b.element.created }
            if a.element.id != b.element.id { return a.element.id < b.element.id }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Drag to reorder: each named item's order becomes its place (from 1).
    /// The ids whose order changed.
    public static func applyOrder(_ items: inout [QueueItem], ids: [String]) -> [String] {
        var changed: [String] = []
        for (i, id) in ids.enumerated() {
            guard let at = items.firstIndex(where: { $0.id == id }) else { continue }
            if items[at].order != i + 1 {
                items[at].order = i + 1
                changed.append(id)
            }
        }
        return changed
    }

    public static func leadOf(_ it: QueueItem) -> String {
        let l = trimmed(it.lead)
        return l.lowercased() == noLead ? "" : l
    }

    /// What an agent's pane may ask of the queue: add drafts, propose plans,
    /// and read.
    public static func agentMay(_ action: String) -> Bool {
        ["queue_add", "queue_propose", "queue_list", "queue_show", "queue_status", "queue_audit"].contains(action)
    }

    // MARK: - New items

    /// The template "+ Add" (queue new) opens.
    public static func newItemTemplate(repoName: String) -> String {
        "---\n"
            + "title: \n"
            + "worker: \n"
            + "done_when: verify\n"
            + "paths: \n"
            + "---\n"
            + "<!-- A new item for \(repoName)'s queue. Give it a title above, write the spec here and save:\n"
            + "     Cortland adds it as a draft. -->\n"
            + "\n"
            + "What to build:\n"
            + "\n"
            + "Files it may touch:\n"
            + "\n"
            + "What not to touch:\n"
            + "\n"
            + "How to tell it's done:\n"
            + "\n"
            + "If stuck:\n"
    }

    private static let specHeadings = ["What to build:", "Files it may touch:", "What not to touch:",
                                       "How to tell it's done:", "If stuck:"]

    /// A title from a spec: its first line that says something, at most 80 characters.
    public static func titleFromSpec(_ body: String) -> String {
        for raw in body.components(separatedBy: "\n") {
            var line = simplified(raw)
            for h in specHeadings where line.hasPrefix(h) { line = trimmed(String(line.dropFirst(h.count))) }
            if line.hasPrefix("<!--") || line.isEmpty { continue }
            return String(line.prefix(80))
        }
        return ""
    }

    /// A fix item's spec in a line, for its row in the panel (queue_list's
    /// `fix_summary`): its first sentence of prose, without markup, cut at a
    /// word. Linux's queue::fixSummary.
    public static func fixSummary(_ body: String) -> String {
        func has(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
        let marker = "^\\s*(?:[-*+>]|\\d+[.)])\\s+"
        let text = body.replacingOccurrences(of: "<!--[\\s\\S]*?(-->|$)", with: "", options: .regularExpression)
        // Its first paragraph or list item, hard-wrapped lines joined.
        var line = "", code = false
        for raw in text.components(separatedBy: "\n") {
            let fenced = has(raw, "^\\s*(```|~~~)")
            if fenced { code.toggle() }
            if fenced || code || trimmed(raw).isEmpty || has(raw, "^\\s*#{1,6}\\s") || (!line.isEmpty && has(raw, marker)) {
                if !line.isEmpty { break }
                continue
            }
            var l = raw.replacingOccurrences(of: marker, with: "", options: .regularExpression)
                .replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "**", with: "")
            l = simplified(l)
            for h in specHeadings where l.hasPrefix(h) {
                l = line.isEmpty ? String(l.dropFirst(h.count)) : ""  // else the template's next part
            }
            if line.isEmpty { l = withoutFix(l).title } else if l.isEmpty { break }
            line = trimmed(line + " " + l)
        }
        // Its first sentence, unless that's only an "e.g." or the like.
        let from = line.index(line.startIndex, offsetBy: min(20, line.count))
        if let r = line.range(of: "[.!?](?=\\s)", options: .regularExpression, range: from..<line.endIndex) {
            line = String(line[..<r.lowerBound])
        }
        if line.hasSuffix(".") { line.removeLast() }
        let most = 100
        guard line.count > most else { return line }
        line = String(line.prefix(most))
        if let sp = line.lastIndex(of: " "), line.distance(from: line.startIndex, to: sp) > most / 2 {
            line = String(line[..<sp])
        }
        return line + "\u{2026}"
    }

    public static func templateFileName(_ n: Int) -> String { n <= 1 ? "new-item.md" : "new-item-\(n).md" }

    // MARK: - JSON

    /// The item as queue_list and queue_show give it (Linux's queue::toJson).
    public static func toJSON(_ it: QueueItem, body: Bool = false) -> [String: JSONValue] {
        var o: [String: JSONValue] = ["id": .string(it.id), "title": .string(it.title), "state": .string(it.state.rawValue)]
        func put(_ k: String, _ v: String) { if !v.isEmpty { o[k] = .string(v) } }
        func list(_ k: String, _ v: [String]) { if !v.isEmpty { o[k] = .array(v.map { .string($0) }) } }
        func count(_ k: String, _ v: Int) { if v != 0 { o[k] = .number(Double(v)) } }
        put("worker", it.worker)
        list("after", it.after)
        if it.afterMode != .accept { o["after_mode"] = .string(it.afterMode.rawValue) }
        list("paths", it.paths)
        list("tests", it.tests)
        put("stack", it.stack)
        if it.doneWhen != "verify" { o["done_when"] = .string(it.doneWhen) }
        if let order = it.order { o["order"] = .number(Double(order)) }
        if !it.sandbox { o["sandbox"] = .bool(false) }
        list("sandbox_allow", it.sandboxAllow)
        put("timeout", it.timeout)
        put("budget_usd", it.budgetUsd)
        put("created", it.created)
        put("task", it.task)
        put("worker_id", it.workerId)
        put("branch", it.branch)
        put("base", it.base)
        put("base_commit", it.baseCommit)
        put("worktree", it.worktree)
        put("started", it.started)
        put("reported", it.reported)
        put("checks", it.checks)
        put("checked", it.checked)
        put("checks_detail", it.checksDetail)
        put("reason", it.reason)
        put("finished", it.finished)
        put("worktree_note", it.worktreeNote)
        count("auto_rounds", it.autoRounds)
        count("commit_rounds", it.commitRounds)
        list("uncommitted", it.uncommitted)
        put("commit_note", it.commitNote)
        list("fixes", it.fixes)
        put("fix_of", it.fixOf)
        if it.state == .blocked { put("blocked_kind", blockedKind(it)) }
        put("merge_target", it.mergeTarget)
        put("pr_repair", it.prRepair)
        put("fix_started", it.fixStarted)
        put("reviewed_commit", it.reviewedCommit)
        put("review_head", it.reviewHead)
        if !it.fixOf.isEmpty { put("fix_summary", fixSummary(it.body)) }
        put("review_by", it.reviewBy)
        put("review", it.review)
        put("weakened_tests", it.weakenedTests)
        put("weakened_text", weakenedText(it))
        put("reviewer", it.reviewer)
        put("review_model", it.reviewModel)
        put("review_pending", it.reviewPending)
        put("review_started", it.reviewStarted)
        count("review_round", it.reviewRound)
        put("verdict", it.verdict)
        put("verdict_label", verdictLabel(it.verdict))
        put("verdict_text", it.verdictText)
        put("verdict_given", it.verdictGiven)
        put("verdict_held", it.verdictHeld)
        list("followups", it.followups)
        put("accepted_by", it.acceptedBy)
        put("accepted_commit", it.acceptedCommit)
        put("pr_url", it.prUrl)
        put("published_commit", it.publishedCommit)
        put("published_at", it.publishedAt)
        put("lead", leadOf(it))
        if !leadOf(it).isEmpty { put("lead_conversation", it.leadConversation) }
        if it.state == .blocked || (it.state == .review && QueueVerdict(name: it.verdict) == .send_back) {
            put("lead_asked", it.leadAsked)
            put("lead_note", it.leadNote)
            if !it.leadAsked.isEmpty { put("lead_delivered", it.leadDelivered) }
        }
        put("unsent", it.unsent)
        if !it.unsent.isEmpty {
            put("unsent_pane", it.unsentPane)
            put("unsent_note", it.unsentNote)
            put("unsent_stage", unsentStage(it.unsentNote))
        }
        put("worker_conversation", it.workerConversation)
        put("worker_workspace", it.workerWorkspace)
        put("reviewer_conversation", it.reviewerConversation)
        put("reviewer_workspace", it.reviewerWorkspace)
        count("auto_resumes", it.autoResumes)
        if it.reviewRestarted { o["review_restarted"] = .bool(true) }
        put("running_since", it.runningSince)
        count("ran_secs", it.ranSecs)
        count("checks_wait_ms", it.checksWaitMs)
        put("timed_out", it.timedOut)
        if reviewing(it) { o["agent_review"] = .string("reviewing") }
        if body { o["spec"] = .string(it.body) }
        return o
    }

    // MARK: - Files

    /// Created only if no file is there yet (O_EXCL), with its folder; no
    /// .gitignore: the queue folder is meant to be committable.
    public static func createItem(_ dir: String, _ it: QueueItem) -> Result<Void, QueueError> {
        let made = createNew(itemPath(dir, it.id), renderItem(it))
        if case .success = made { noteTimeline(dir, it) }
        return made
    }

    /// Replaced atomically: a failed write (a full disk) leaves the old file.
    public static func saveItem(_ dir: String, _ it: QueueItem) -> Result<Void, QueueError> {
        let saved = save(itemPath(dir, it.id), renderItem(it))
        if case .success = saved { noteTimeline(dir, it) }
        return saved
    }

    public static func createStack(_ dir: String, _ st: QueueStack) -> Result<Void, QueueError> {
        createNew(stackPath(dir, st.id), renderStack(st))
    }

    public static func saveStack(_ dir: String, _ st: QueueStack) -> Result<Void, QueueError> {
        save(stackPath(dir, st.id), renderStack(st))
    }

    /// A file made only if none is there yet (O_EXCL), with its folder.
    public static func createNew(_ path: String, _ contents: String) -> Result<Void, QueueError> {
        let url = URL(fileURLWithPath: path)
        if let link = TaskBoard.symlinkedFolder(of: url) { return .failure(QueueError("Couldn't write \(link)")) }
        let folder = url.deletingLastPathComponent().path
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(QueueError("Couldn't write \(folder)"))
        }
        if let link = TaskBoard.symlinkedFolder(of: url) { return .failure(QueueError("Couldn't write \(link)")) }
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else {
            return .failure(QueueError(errno == EEXIST ? "\(path) already exists" : "Couldn't write \(path)"))
        }
        let bytes = Array(contents.utf8)
        var offset = 0
        var failed = false
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, bytes.count - offset) }
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                failed = true
                break
            }
        }
        if close(fd) != 0 { failed = true }
        if failed {
            unlink(path)
            return .failure(QueueError("Couldn't write \(path)"))
        }
        return .success(())
    }

    static func save(_ path: String, _ contents: String) -> Result<Void, QueueError> {
        switch TaskBoard.save(contents, to: URL(fileURLWithPath: path)) {
        case .success: return .success(())
        case .failure(let e): return .failure(QueueError(e.message))
        }
    }

    static func read(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Every <id>.md in the folder that parses, by file name; the others go to
    /// `errors` as "file: why".
    public static func loadItems(_ dir: String, errors: inout [String]) -> [QueueItem] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
        var out: [QueueItem] = []
        for name in names where name.hasSuffix(".md") {
            let id = String(name.dropLast(3))
            guard isItemId(id) else { continue }
            let path = (dir as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard let parsed = readItem(path, id: id) else {
                errors.append("\(name): can't read")
                continue
            }
            switch parsed {
            case .success(let it): out.append(it)
            case .failure(let e): errors.append("\(name): \(e.message)")
            }
        }
        return out
    }

    public static func loadItems(_ dir: String) -> [QueueItem] {
        var errors: [String] = []
        return loadItems(dir, errors: &errors)
    }

    public static func loadItem(_ dir: String, _ id: String) -> Result<QueueItem, QueueError> {
        guard isItemId(id) else { return .failure(QueueError("'\(id)' isn't a queue item id")) }
        return readItem(itemPath(dir, id), id: id) ?? .failure(QueueError("No queue item \(id)"))
    }

    private static let parsedItems = FileCache<Result<QueueItem, QueueError>>()

    /// The item in the file, parsed again only once the file changes; nil when it can't be read.
    private static func readItem(_ path: String, id: String) -> Result<QueueItem, QueueError>? {
        parsedItems.value(path) { read(path).map { parseItem($0, id: id) } }
    }

    public static func loadStack(_ dir: String, _ id: String) -> Result<QueueStack, QueueError> {
        guard isStackId(id), let text = read(stackPath(dir, id)) else { return .failure(QueueError("No stack \(id)")) }
        return parseStackFile(text, id: id)
    }
}

public struct QueueError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// What the person approved, per main checkout and item id: the hash of its
/// privileged fields when they marked it ready, added it ready, allowed a
/// path or retried it. One per item (a new approval replaces the old one), in
/// queue-trust.json (written atomically, 0600): {root: {id: hash}}.
public struct QueueTrustStore: Sendable {
    public let path: String

    /// Empty: ~/.config/cortland/queue-trust.json, beside verify-trust.json.
    public init(path: String = "") {
        self.path = path.isEmpty ? Self.defaultPath : path
    }

    public static var defaultPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".config/cortland/queue-trust.json")
    }

    private func load() -> [String: [String: String]] {
        guard let data = FileManager.default.contents(atPath: path),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return object.compactMapValues { ($0 as? [String: Any])?.compactMapValues { $0 as? String } }
    }

    public func isTrusted(root: String, id: String, hash: String) -> Bool {
        guard !root.isEmpty, !id.isEmpty, !hash.isEmpty else { return false }
        return load()[Queue.cleanPath(root)]?[id] == hash
    }

    /// The item's current privileged fields, approved.
    public func trust(root: String, item: QueueItem) -> Result<Void, QueueError> {
        guard !root.isEmpty, !item.id.isEmpty else { return .failure(QueueError("nothing to record")) }
        var all = load()
        let key = Queue.cleanPath(root)
        let hash = Queue.privilegedHash(item)
        if all[key]?[item.id] == hash { return .success(()) }
        all[key, default: [:]][item.id] = hash
        let directory = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            return .failure(QueueError("couldn't create the folder \(directory)"))
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys])
            try AtomicFile.replace(URL(fileURLWithPath: path), with: data, permissions: 0o600)
        } catch {
            return .failure(QueueError("couldn't write \(path): \(error.localizedDescription)"))
        }
        return .success(())
    }
}
