import CortlandDaemonProtocol
import Foundation

// An item's steps in order, each with how long it took: the worker's turns,
// checks, reviews, questions, waits, restarts and stops. cortlandd builds the
// list here, once, from what's on disk, and queue_show returns it as
// `timeline`; queue_list's items carry its current step as `step`.
// As cortland-linux's src/queuetimeline.cpp, in the same words and JSON.
//
// The times come from reports/<id>.timeline.jsonl, a line each time the item
// moves on (saveItem writes it), so they survive a restart. For what happened
// before that file, from the task's log and the kept checks and reviews. A
// time nothing recorded is left out, never guessed.

/// What a timeline is built from.
public struct QueueTimelineRecords: Sendable {
    public var journal: [[String: JSONValue]] = []
    /// loadAttempts
    public var attempts: [[String: JSONValue]] = []
    /// readReviews
    public var reviews: [[String: JSONValue]] = []
    /// Its runs' tasks, oldest first.
    public var tasks: [TaskBoard.Task] = []
    /// The items it's after.
    public var after: [QueueItem] = []

    public init() {}
}

/// What only cortlandd knows, now.
public struct QueueTimelineLive: Sendable {
    /// Its checks wait for a checks slot, or for a window.
    public var waitsForSlot = false
    public var waitsForWindow = false
    /// Since when its worker's own checks wait for a slot, and since when they
    /// run (ms since 1970); 0: they don't.
    public var ownWaitMs: Int64 = 0
    public var ownRunMs: Int64 = 0
    /// How far the checks that run are: {passed, failed, total}, empty when not known.
    public var progress: [String: JSONValue] = [:]
    /// What its worker is doing, {text, since}, its own checks that run too;
    /// empty when its agent doesn't say.
    public var doing: [String: JSONValue] = [:]

    public init() {}
}

extension Queue {
    // MARK: - The journal

    public static func timelinePath(_ dir: String, _ id: String) -> String {
        (dir as NSString).appendingPathComponent("reports/\(id).timeline.jsonl")
    }

    /// Never into a folder that's a link: a repository could plant one.
    private static func appendTimeline(_ dir: String, _ id: String, _ line: [String: JSONValue]) {
        let path = timelinePath(dir, id)
        if TaskBoard.symlinkedFolder(of: URL(fileURLWithPath: path)) == nil { _ = appendLine(path, .object(line)) }
    }

    /// Where the item is now, as a line of its journal has it: {state, with?
    /// (agent, lead, you), kind?, task?, worker?, reviewer?, report?, reason?, by?}.
    static func timelineMark(_ it: QueueItem) -> [String: JSONValue] {
        var m: [String: JSONValue] = ["state": .string(it.state.rawValue)]
        func put(_ k: String, _ v: String) { if !v.isEmpty { m[k] = .string(v) } }
        put("task", it.task)
        put("worker", it.workerId)
        let decides = it.leadAsked.isEmpty ? "you" : "lead"
        switch it.state {
        case .checking: put("report", it.reported)
        case .blocked:
            put("kind", blockedKind(it))
            put("with", decides)
            put("reason", shortReason(it.reason, max: 300))
        case .review:
            if reviewing(it) {
                put("with", "agent")
                put("reviewer", it.reviewer)
                break
            }
            put("with", decides)
            // Not from its checks, its review or a verdict: its worker stopped or went.
            if !it.timedOut.isEmpty
                || (!it.reason.isEmpty && !it.reason.hasPrefix("checks") && !it.reason.hasPrefix("no agent review")) {
                put("kind", "stopped")
                put("reason", shortReason(it.reason, max: 300))
            }
        case .stale: put("reason", shortReason(it.reason, max: 300))
        case .done: put("by", it.acceptedBy)
        default: break
        }
        return m
    }

    public static func loadTimeline(_ dir: String, _ id: String) -> [[String: JSONValue]] { jsonLines(timelinePath(dir, id)) }

    /// Adds a line if the item moved on since the last one (saveItem and
    /// createItem call it). Nothing for a draft that never was anything else.
    static func noteTimeline(_ dir: String, _ it: QueueItem) {
        guard isItemId(it.id) else { return }
        var last = loadTimeline(dir, it.id).last { $0["state"] != nil } ?? [:]
        if last.isEmpty && it.state == .draft { return }
        var mark = timelineMark(it)
        last["at"] = nil
        last["seen"] = nil
        if mark == last { return }
        let t = nowMs()
        // The first line of an item that was under way before it had a
        // journal: it may have been where it is for a while.
        if last.isEmpty && it.state != .ready && !(it.state == .running && abs(t - msOf(it.started)) < 10_000) {
            mark["seen"] = .bool(true)
        }
        mark["at"] = .string(isoOf(t))
        appendTimeline(dir, it.id, mark)
    }

    /// Adds something that happened within a step: "checks_started" (they got
    /// their slot), "checks_held" (no window to run them in), "waited" (its
    /// worker's own checks waited for a slot, from `from` until now or `at`), or
    /// "tests" (its worker ran tests itself, from `from` to `at`; `unknown`:
    /// until when can't be told).
    public static func noteTimelineEvent(_ dir: String, _ id: String, _ event: String, from: Date? = nil, at: Date = Date(),
                                         unknown: Bool = false) {
        guard isItemId(id) else { return }
        var e: [String: JSONValue] = ["event": .string(event), "at": .string(isoOf(ms(at)))]
        if let from { e["from"] = .string(isoOf(ms(from))) }
        if unknown { e["unknown"] = .bool(true) }
        appendTimeline(dir, id, e)
    }

    /// Reads them. `known`: tasks in memory, newer than their files. `deep`: an
    /// older item's earlier runs are looked for in the tasks folder too.
    public static func timelineRecords(_ dir: String, _ it: QueueItem, items: [QueueItem],
                                       known: [String: TaskBoard.Task], deep: Bool) -> QueueTimelineRecords {
        var r = QueueTimelineRecords()
        r.journal = loadTimeline(dir, it.id)
        r.attempts = loadAttempts(dir, it.id)
        r.reviews = readReviews(dir, it.id).compactMap(\.objectValue)
        r.after = items.filter { it.after.contains($0.id) }

        let root = ((dir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let folder = TaskBoard.tasksDirectory(repositoryRoot: root, directory: root)
        var ids: [String] = []
        let states = r.journal.filter { $0["state"] != nil }
        for e in states {
            let t = str(e, "task")
            if !t.isEmpty && !ids.contains(t) { ids.append(t) }
        }
        if !it.task.isEmpty && !ids.contains(it.task) { ids.append(it.task) }
        // The journal has it from the start, or not.
        let covered = states.first.map { $0["seen"]?.boolValue != true } ?? false
        func file(_ id: String) -> TaskBoard.Task? {
            TaskBoard.loadFullTask(fromFile: folder.appendingPathComponent(id + ".md").path, expectedID: id)
        }
        if deep && !covered && !ids.isEmpty {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            for name in names where name.hasSuffix(".md") {
                let id = String(name.dropLast(3))
                if TaskBoard.isTaskID(id), !ids.contains(id), file(id)?.queueItem == it.id { ids.append(id) }
            }
        }
        for id in ids where TaskBoard.isTaskID(id) {
            if let t = known[id] {
                r.tasks.append(t)
            } else if let t = file(id), t.queueItem.isEmpty || t.queueItem == it.id {
                r.tasks.append(t)
            }
        }
        r.tasks.sort { $0.created < $1.created }
        return r
    }

    // MARK: - The timeline

    /// {headline, round, began?, ended?, total_ms?, now?, steps: [step...]}, or
    /// empty for an item that never started and waits for nothing.
    ///
    /// `now`, the current step (none once it's done or dropped):
    ///   {text, round, since?, less_ms?, began?, progress?}: it has gone on for
    ///   now - since - less_ms, and the whole item for now - began. `progress`,
    ///   {passed, failed, total}, while checks run and that's known.
    /// A step: {key, state, text, ms?, at?, reason?, body?, checks?, who?}
    ///   state   done, failed (sent back, failed, stopped), wait, now or next
    ///   ms      how long it took; absent when that wasn't recorded
    ///   since, less_ms   on the step going on now, as in `now`
    ///   worker  true on the one going on now when its worker is at it; `doing`,
    ///           {text, since}, is then what it's doing, if its agent says, or
    ///           its own checks while they run
    ///   tests_ms  how much of a worker's turn it ran tests, from a minute on;
    ///           absent when that isn't known
    ///   reason  why, in a line; body: the whole text (feedback, report,
    ///           question and answer), Markdown
    ///   checks  [{name, state, ms?}]
    /// or a fold of earlier ones: {key, state: "fold", text, ms?, steps}.
    public static func timeline(_ it: QueueItem, records: QueueTimelineRecords, live: QueueTimelineLive,
                                now: Date = Date()) -> [String: JSONValue] {
        var b = TimelineBuilder(it, records, live, nowMs: ms(now))
        return b.build()
    }

    // MARK: - Its words

    /// The step going on while checks run, whoever started them.
    public static let checksRunText = "Running the checks"

    /// The first sentence of a text, without its markup, in one line of at
    /// most `max` characters.
    static func firstSentence(_ text: String, max: Int = 180) -> String {
        func has(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
        let heading = #"^\s*#"#, bullet = #"^\s*(?:[-*+]|\d+[.)])\s+"#
        var fenced = false
        var para = ""
        for raw in text.components(separatedBy: "\n") {
            if has(raw, #"^\s*(```|~~~)"#) {
                fenced.toggle()
                if !para.isEmpty { break }
                continue
            }
            if fenced { continue }
            // A paragraph's lines belong together; what follows it doesn't.
            if !para.isEmpty && (has(raw, bullet) || trimmed(raw).isEmpty || has(raw, heading)) { break }
            if has(raw, heading) { continue }
            var line = raw
            for (pattern, with) in [(bullet, ""), (#"^\s*>\s?"#, ""), (#"\[([^\]]*)\]\([^)]*\)"#, "$1"), (#"\*\*|__|`+"#, "")] {
                line = line.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
            }
            line = simplified(line)
            if !line.isEmpty { para += (para.isEmpty ? "" : " ") + line }
        }
        // A capital, a quote or the end after it: not "e.g. this" or "daemon.cpp".
        if let end = para.range(of: #"(?<!\be\.g)(?<!\bi\.e)(?<!\bvs)[.!?]["')\]”’]?(?=\s+[^a-z\s]|\s*$)"#,
                                options: .regularExpression) {
            para = String(para[..<end.upperBound])
        }
        return shortReason(para, max: max)
    }

    /// A step's time: "<1m", "12m", "1h 05m".
    public static func stepTime(_ ms: Int64) -> String {
        let mins = Swift.max(0, ms) / 60_000
        if mins < 1 { return "<1m" }
        return mins < 60 ? "\(mins)m" : "\(mins / 60)h \(mins % 60 < 10 ? "0" : "")\(mins % 60)m"
    }

    /// How long a step of the timeline took, or the one going on now has gone
    /// on; empty when that isn't known.
    public static func stepTime(of step: [String: JSONValue], at: Date = Date()) -> String {
        guard str(step, "state") == "now" else { return step["ms"]?.int64Value.map(stepTime) ?? "" }
        let since = msOf(str(step, "since"))
        return since == 0 ? "" : stepTime(ms(at) - since - (step["less_ms"]?.int64Value ?? 0))
    }

    /// Under the step going on now, what its worker is doing, "Running tests ·
    /// 6m", or how far its checks are: "3 of 5 passed · 1 failed", or for its
    /// worker's own, "Running the checks · 3 of 5 passed · 4m". Empty when none
    /// run, or that isn't known. `now`: the timeline's. Under a finished turn,
    /// how much of it ran tests: "22m of it running tests".
    public static func stepProgress(_ step: [String: JSONValue], now: [String: JSONValue], at: Date = Date()) -> String {
        if let tests = step["tests_ms"]?.int64Value { return "\(stepTime(tests)) of it running tests" }
        guard str(step, "state") == "now" else { return "" }
        var parts: [String] = []
        let doing = step["doing"]?.objectValue ?? [:]
        if !str(doing, "text").isEmpty { parts.append(str(doing, "text")) }
        // Not of checks that ended before what it does now.
        if parts.isEmpty || parts == [checksRunText], let p = now["progress"]?.objectValue, let total = p["total"]?.intValue, total > 0 {
            parts.append("\(p["passed"]?.intValue ?? 0) of \(total) passed")
            if let failed = p["failed"]?.intValue, failed > 0 { parts.append("\(failed) failed") }
        }
        let since = msOf(str(doing, "since"))
        if since != 0 && ms(at) - since >= 60_000 { parts.append(stepTime(ms(at) - since)) }
        return parts.joined(separator: " · ")
    }

    private static func stepName(_ now: [String: JSONValue]) -> String {
        let round = now["round"]?.intValue ?? 1
        return round > 1 ? "\(str(now, "text")) · round \(round)" : str(now, "text")
    }

    /// The current step (`now`, or queue_list's `step`) in a line: "Being
    /// reviewed · round 2 · 3m (50m in all)".
    public static func stepLine(_ now: [String: JSONValue], at: Date = Date()) -> String {
        if now.isEmpty { return "" }
        let t = ms(at), since = msOf(str(now, "since")), began = msOf(str(now, "began"))
        let own = since == 0 ? nil : Swift.max(0, t - since - (now["less_ms"]?.int64Value ?? 0))
        var out = stepName(now)
        if let own { out += " · " + stepTime(own) }
        // The first step's own time is all there is.
        if began != 0 && own.map(stepTime) != stepTime(t - began) {
            out += own == nil ? " · \(stepTime(t - began)) in all" : " (\(stepTime(t - began)) in all)"
        }
        return out
    }

    /// The current step (`now`) with the whole item's time: "Being reviewed · round 2 · 50m so far".
    static func stepHeadline(_ now: [String: JSONValue], _ nowMs: Int64) -> String {
        let began = msOf(str(now, "began"))
        return stepName(now) + (began == 0 ? "" : " · \(stepTime(nowMs - began)) so far")
    }

    // MARK: - Times, in ms since 1970; 0 for one that isn't known

    private static let withMs = utcFormatter("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'")
    private static let withoutMs = utcFormatter("yyyy-MM-dd'T'HH:mm:ss'Z'")

    fileprivate static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    fileprivate static func nowMs() -> Int64 { ms(Date()) }
    fileprivate static func msOf(_ iso: String) -> Int64 {
        guard !iso.isEmpty, let d = withMs.date(from: iso) ?? withoutMs.date(from: iso) else { return 0 }
        return ms(d)
    }
    /// The formatter cuts what's under a ms, which a Double can leave it just short of.
    fileprivate static func isoOf(_ ms: Int64) -> String {
        withMs.string(from: Date(timeIntervalSince1970: Double(ms) / 1000 + 0.0002))
    }

    fileprivate static func str(_ o: [String: JSONValue], _ k: String) -> String { o[k]?.stringValue ?? "" }
}

// MARK: - Building it

private let minute: Int64 = 60_000
/// Past this, earlier rounds fold.
private let maxSteps = 8
/// One round alone: its earlier steps fold.
private let maxRoundSteps = 12
/// Records of one moment are written one after the other, some to the second.
private let slack: Int64 = 2500

private enum Phase { case ready, running, checking, agent, decide, ask, stuck, stopped, stale, done, dropped, draft }

/// The item from `from` on; 0 when nothing recorded when that was.
private struct Mark {
    var from: Int64 = 0
    var phase = Phase.draft
    var with = "", kind = "", task = "", worker = "", reviewer = "", report = "", reason = "", by = ""
    /// When the next one began; 0: not known, or it goes on.
    var to: Int64 = 0

    init(_ from: Int64, _ phase: Phase, with: String = "", task: String = "") {
        self.from = from
        self.phase = phase
        self.with = with
        self.task = task
    }

    /// A line of the journal.
    init?(_ e: [String: JSONValue]) {
        guard let state = QueueState(name: Queue.str(e, "state")) else { return nil }
        from = Queue.msOf(Queue.str(e, "at"))
        with = Queue.str(e, "with")
        kind = Queue.str(e, "kind")
        task = Queue.str(e, "task")
        worker = Queue.str(e, "worker")
        reviewer = Queue.str(e, "reviewer")
        report = Queue.str(e, "report")
        reason = Queue.str(e, "reason")
        by = Queue.str(e, "by")
        switch state {
        case .draft: phase = .draft
        case .ready: phase = .ready
        case .running: phase = .running
        case .checking: phase = .checking
        case .blocked: phase = kind == "question" ? .ask : .stuck
        case .review: phase = with == "agent" ? .agent : kind == "stopped" ? .stopped : .decide
        case .stale: phase = .stale
        case .done: phase = .done
        case .dropped: phase = .dropped
        }
    }

    func sameStep(_ m: Mark) -> Bool {
        func differ(_ x: String, _ y: String) -> Bool { !x.isEmpty && !y.isEmpty && x != y }
        if phase != m.phase || with != m.with || kind != m.kind || differ(task, m.task) { return false }
        switch phase {
        case .running: return !differ(worker, m.worker)
        case .agent: return !differ(reviewer, m.reviewer)
        case .checking: return !differ(report, m.report)
        case .ask: return !differ(reason, m.reason)
        default: return true
        }
    }
}

/// Marks in the order they come, one per step.
private struct Marks {
    var list: [Mark] = []
    var phase: Phase { list.last?.phase ?? .draft }
    var last: Mark {
        get { list[list.count - 1] }
        set { list[list.count - 1] = newValue }
    }

    mutating func add(_ m: Mark) {
        guard !list.isEmpty, last.sameStep(m) else { return list.append(m) }
        if last.worker.isEmpty { last.worker = m.worker }
        if last.reviewer.isEmpty { last.reviewer = m.reviewer }
        if last.reason.isEmpty { last.reason = m.reason }
    }

    /// What a task's log says happened, for before there was a journal, up to `until`.
    mutating func addLog(_ t: TaskBoard.Task, id: String, attempts: [[String: JSONValue]], now: QueueState, until: Int64) {
        struct Event {
            var at: Int64
            var entry: TaskBoard.Entry?
            /// Of a check run that ended.
            var outcome = ""
        }
        let from = Queue.ms(t.created)
        var events = t.log.map { Event(at: Queue.ms($0.at), entry: $0) }
        for a in attempts {
            let at = Queue.msOf(Queue.str(a, "at"))
            if at >= from { events.append(Event(at: at, entry: nil, outcome: Queue.str(a, "outcome"))) }
        }
        events.sort { $0.at < $1.at }

        func mark(_ at: Int64, _ p: Phase, _ with: String = "") -> Mark { Mark(at, p, with: with, task: t.id) }
        func isWorker(_ label: String) -> Bool { label.hasSuffix(" " + id) }
        add(mark(from, .running))
        for (i, ev) in events.enumerated() {
            if until != 0 && ev.at > until { break }
            let cur = phase
            guard let e = ev.entry else {
                if cur != .checking { continue }
                // Back to its worker by itself, or yours: what came next says.
                var back = ev.outcome == "fail"
                if back {
                    let next = events[(i + 1)...].lazy.compactMap { $0.entry?.kind }
                        .first { ["checks", "report", "question", "feedback", "accepted"].contains($0) }
                    if let next { back = next != "feedback" && next != "accepted" } else { back = now == .running }
                }
                add(back ? mark(ev.at, .running) : mark(ev.at, .decide, "you"))
                continue
            }
            switch e.kind {
            case "report" where isWorker(e.from):
                // Came back uncommitted: its turn went on.
                if events[(i + 1)...].lazy.compactMap({ $0.entry }).first?.kind == "uncommitted" { continue }
                if cur != .running { add(mark(0, .running)) }
                var m = mark(ev.at, .checking)
                m.report = Queue.isoOf(ev.at)
                add(m)
            case "review" where e.text.hasPrefix("Checks passed: review"):
                // From when the checks ended, if they said.
                if cur == .decide, last.from != 0, ev.at - last.from < 5 * minute {
                    last = mark(last.from, .agent)
                } else {
                    add(mark(ev.at, .agent))
                }
            case "review" where e.text.hasPrefix("Review stopped"):
                if cur == .agent { add(mark(ev.at, .decide, "you")) }
            case "verdict": add(mark(ev.at, .decide, "you"))
            case "note" where e.text.hasPrefix("The verdict went to the stack's lead"):
                if cur == .decide { last.with = "lead" }
            case "note" where e.text.hasPrefix("The question went to the stack's lead"):
                if cur == .ask { last.with = "lead" }
            case "escalate" where cur == .ask || cur == .decide:
                var m = mark(ev.at, cur, "you")
                m.kind = last.kind
                add(m)
            case "question" where isWorker(e.from):
                var m = mark(ev.at, .ask, "you")
                m.kind = "question"
                m.reason = Queue.shortReason(e.text, max: 300)
                add(m)
            case "answer", "message", "overrule":
                if isWorker(e.to) && (cur == .ask || cur == .stuck) { add(mark(ev.at, .running)) }
            case "feedback":
                if cur == .stopped { continue }  // for once it's resumed
                settle(t.id)
                add(mark(ev.at, .running))
            case "stopped", "exit":
                if e.kind == "exit" && cur != .running { continue }
                var m = mark(ev.at, .stopped, "you")
                m.kind = "stopped"
                m.reason = "worker exited"
                if e.kind == "stopped" { m.reason = e.text.range(of: ": ").map { String(e.text[$0.upperBound...]) } ?? e.text }
                add(m)
            case "resume":
                var m = mark(ev.at, .running)
                m.worker = String(e.to.prefix { $0 != " " })
                if cur == .running, last.worker.isEmpty { last.worker = "earlier" }
                add(m)
            case "stale": add(mark(ev.at, .stale, "you"))
            case "accepted":
                settle(t.id)
                var m = mark(ev.at, .done)
                m.by = e.from == "you" || e.from == "lead" ? e.from : "agent"
                add(m)
            default: break
            }
        }
    }

    /// Checks nothing kept the end of: it isn't known when it was yours.
    private mutating func settle(_ task: String) {
        if phase == .checking { add(Mark(0, .decide, with: "you", task: task)) }
    }

    /// Its task's file gone: what the kept checks and reviews, and the item itself, say.
    mutating func addKept(_ it: QueueItem, _ r: QueueTimelineRecords) {
        var events: [Mark] = []
        func add(_ at: Int64, _ p: Phase, _ with: String = "") {
            if at != 0 { events.append(Mark(at, p, with: with)) }
        }
        let ended = r.attempts.map { Queue.msOf(Queue.str($0, "at")) }
        for (i, a) in r.attempts.enumerated() {
            let at = ended[i], report = Queue.msOf(Queue.str(a, "report"))
            if report != 0 && report <= at { add(report, .checking) }
            // A review that ended before the next checks was of this pass.
            var reviewed = false
            for e in r.reviews {
                let t = Queue.msOf(Queue.str(e, "at"))
                if t + slack >= at && Queue.str(e, "by") != "lead" && Queue.str(e, "action") != "fix_accepted" {
                    reviewed = !ended.contains { $0 > at && $0 <= t }
                    break
                }
            }
            let passed = ["pass", "none"].contains(Queue.str(a, "outcome"))
            if passed && (reviewed || (Queue.reviewing(it) && i == r.attempts.count - 1)) { add(at, .agent) }
            else { add(at, .decide, "you") }
        }
        for e in r.reviews {
            let at = Queue.msOf(Queue.str(e, "at"))
            switch Queue.str(e, "action") {
            case "sent_back", "lead_sent_back": add(at, .running)
            case "for_lead": add(at, .decide, "lead")
            case "for_you", "lead_escalated", "stopped": add(at, .decide, "you")
            default: break
            }
        }
        events.sort { $0.from < $1.from }
        // `started` is its first start, unless it was resumed: then it's too late.
        var first = Mark(Queue.msOf(it.started), .running)
        if let e = events.first, e.from < first.from { first.from = 0 }
        if first.from != 0 || !events.isEmpty { self.add(first) }
        for e in events {
            // Sent back at some point nothing recorded.
            if e.phase == .checking && phase != .running { self.add(Mark(0, .running)) }
            self.add(e)
        }
        if events.isEmpty && !it.reported.isEmpty {
            self.add(Mark(Queue.msOf(it.reported), .checking))
            let at = Queue.msOf(it.checked)
            if at != 0 { self.add(Mark(at, .decide, with: "you")) }
        }
    }

    /// The whole of it, in order: the journal, and before its first line the logs.
    static func of(_ it: QueueItem, _ r: QueueTimelineRecords) -> [Mark] {
        var out = Marks()
        let lines = r.journal.filter { $0["state"] != nil }
        let covered = lines.first.map { $0["seen"]?.boolValue != true } ?? false
        let journalFrom = lines.first.map { Queue.msOf(Queue.str($0, "at")) } ?? 0
        if !covered {
            for (i, t) in r.tasks.enumerated() {
                if journalFrom != 0 && Queue.ms(t.created) > journalFrom { continue }
                // Another run: retried, when isn't known.
                if !out.list.isEmpty && out.phase != .done { out.add(Mark(0, .ready)) }
                out.addLog(t, id: it.id, attempts: r.attempts, now: i == r.tasks.count - 1 ? it.state : .review,
                           until: journalFrom == 0 ? 0 : journalFrom + slack)
            }
            if r.tasks.isEmpty { out.addKept(it, r) }
            if journalFrom != 0 {
                while let m = out.list.last, m.from > journalFrom + slack { out.list.removeLast() }
            }
        }
        var first = !covered
        for e in lines {
            guard var m = Mark(e) else { continue }
            if first {
                first = false
                m.from = 0  // it may have begun before
                if !out.list.isEmpty && out.phase == m.phase { continue }
                if m.phase == .done || m.phase == .dropped { m.from = Queue.msOf(it.finished) }
            }
            if m.phase == .draft && out.list.isEmpty { continue }
            out.add(m)
        }
        // Where it is now, whatever the records say of how it got there.
        if it.state != .draft || !out.list.isEmpty, var now = Mark(Queue.timelineMark(it)) {
            now.from = it.state == .done || it.state == .dropped ? Queue.msOf(it.finished) : 0
            if out.list.isEmpty || out.phase != now.phase
                || ((now.phase == .decide || now.phase == .ask) && out.last.with != now.with) {
                // Never before what came last.
                if let l = out.list.last, now.from < l.from { now.from = 0 }
                out.add(now)
            }
        }
        for i in out.list.indices.dropLast() { out.list[i].to = out.list[i + 1].from }
        return out.list
    }
}

private struct TimelineBuilder {
    private struct Step {
        var o: [String: JSONValue]
        /// Which round it belongs to, counted over every run.
        var group = 0
        var from: Int64 = 0, to: Int64 = 0
    }
    private enum Fix { case first, reviewer, lead, you, checks }

    private let it: QueueItem
    private let r: QueueTimelineRecords
    private let live: QueueTimelineLive
    private let nowMs: Int64
    private let marks: [Mark]

    private var steps: [Step] = []
    private var round = 1, group = 0
    private var fix = Fix.first
    /// This turn of the worker's had an earlier part.
    private var began = false
    private var checksNone = false
    /// Of the review just ended.
    private var verdictText = ""
    private var nowText = ""
    private var since: Int64 = 0, less: Int64 = 0
    /// Of the checks that run now.
    private var progress: [String: JSONValue] = [:]

    init(_ it: QueueItem, _ r: QueueTimelineRecords, _ live: QueueTimelineLive, nowMs: Int64) {
        self.it = it
        self.r = r
        self.live = live
        self.nowMs = nowMs
        marks = Marks.of(it, r)
    }

    // MARK: Steps

    private mutating func add(_ state: String, _ text: String, _ from: Int64, _ to: Int64, less: Int64 = 0) {
        var s = Step(o: ["state": .string(state), "text": .string(text)], group: group, from: from, to: to)
        if from != 0 { s.o["at"] = .string(Queue.isoOf(from)) }
        if from != 0 && to != 0 && to >= from { s.o["ms"] = .number(Double(max(0, to - from - less))) }
        steps.append(s)
    }

    /// One with no time of its own: something that happened at `at`.
    private mutating func note(_ state: String, _ text: String, _ at: Int64) {
        add(state, text, at, 0)
        steps[steps.count - 1].to = at
    }

    private mutating func current(_ words: String, _ text: String, _ since: Int64, less: Int64 = 0) {
        add("now", text, since, 0)
        nowText = words
        self.since = since
        self.less = less
        if since != 0 { put("since", .string(Queue.isoOf(since))) }
        if less != 0 { put("less_ms", .number(Double(less))) }
    }

    /// Of the step just added.
    private mutating func put(_ k: String, _ v: JSONValue) { steps[steps.count - 1].o[k] = v }

    /// Why, on the step just added: its first sentence, and all of it.
    private mutating func say(_ text: String, whole: String = "") {
        let first = Queue.firstSentence(text)
        if !first.isEmpty { put("reason", .string(first)) }
        let body = Queue.trimmed(whole.isEmpty ? text : whole)
        if !body.isEmpty { put("body", .string(body)) }
    }

    // MARK: Records

    /// The entry of the logs nearest to `when` that `takes` takes, between two
    /// times: quick rounds have more than one there.
    private func entry(_ when: Int64, _ from: Int64, _ to: Int64, _ takes: (TaskBoard.Entry) -> Bool) -> TaskBoard.Entry? {
        var found: TaskBoard.Entry?
        var off: Int64 = 0
        for t in r.tasks {
            for e in t.log {
                let at = Queue.ms(e.at)
                if at < from || at > to || !takes(e) || (found != nil && abs(at - when) > off) { continue }
                found = e
                off = abs(at - when)
            }
        }
        return found
    }

    private func isWorker(_ label: String) -> Bool { label.hasSuffix(" " + it.id) }
    private func next(_ i: Int) -> Mark? { i + 1 < marks.count ? marks[i + 1] : nil }

    /// How long the worker's own checks waited for a slot within it; two at
    /// once count once.
    private func ownWaits(_ from: Int64, _ to: Int64) -> Int64 {
        from == 0 ? 0 : length(spans("waited", from, to))
    }

    /// How long it ran tests within it, those waits left out; 0 when that
    /// isn't known for all of them.
    private func ownTests(_ from: Int64, _ to: Int64) -> Int64 {
        if from == 0 || to == 0 { return 0 }
        let unknown = r.journal.contains {
            Queue.str($0, "event") == "tests" && $0["unknown"]?.boolValue == true
                && (from...max(from, to)).contains(Queue.msOf(Queue.str($0, "from")))
        }
        if unknown { return 0 }
        let waits = spans("waited", from, to)
        return length(spans("tests", from, to) + waits) - length(waits)
    }

    private func spans(_ event: String, _ from: Int64, _ to: Int64) -> [(Int64, Int64)] {
        r.journal.filter { Queue.str($0, "event") == event }.compactMap { e in
            let a = max(from, Queue.msOf(Queue.str(e, "from"))), b = min(to, Queue.msOf(Queue.str(e, "at")))
            return b > a ? (a, b) : nil
        }
    }

    /// Two at once count once.
    private func length(_ spans: [(Int64, Int64)]) -> Int64 {
        var sum: Int64 = 0, upTo: Int64 = 0
        for (a, b) in spans.sorted(by: { $0 < $1 }) {
            sum += max(0, b - max(a, upTo))
            upTo = max(upTo, b)
        }
        return sum
    }

    // MARK: Each phase

    private mutating func ready(_ i: Int) {
        let m = marks[i]
        if i > 0 && marks[i - 1].phase != .draft {
            group += 1
            round = 1
            fix = .first
            began = false
            note("done", "You retried it", m.from)
        }
        // For what it's after: until the last of them was done.
        var last = ""
        var until: Int64 = 0
        var open = false
        for x in r.after {
            let checks = it.afterMode == .checks
            let at = Queue.msOf(checks && !x.checked.isEmpty ? x.checked : x.finished)
            let over = x.state == .done || x.state == .dropped || (checks && x.state == .review && x.checks == "pass")
            if !over { open = true }
            if !over || at >= until { last = x.title.isEmpty ? x.id : x.title }
            until = max(until, at)
            if !over { break }
        }
        if last.isEmpty { return }
        last = Queue.shortReason(last, max: 80)
        guard let n = next(i) else {
            if open { current("Waiting for \(last)", "Waiting for \(last)", m.from) }
            return
        }
        if m.from == 0 || n.from == 0 { return }
        until = min(until, n.from)
        if until - m.from >= minute { add("wait", "Waited for \(last)", m.from, until) }
    }

    private mutating func running(_ i: Int) {
        let m = marks[i]
        switch i > 0 ? marks[i - 1].phase : nil {
        case .running: note("failed", "Its worker stopped and was started again", m.from)
        case .stopped:
            note("done", "You resumed it", m.from)
            if let e = entry(m.from, m.from - 20_000, m.from + 20_000, { $0.kind == "feedback" && isWorker($0.to) }) { say(e.text) }
        case .checking:
            fix = .checks
            began = false
        default: break
        }
        let fixing = fix != .first
        guard let n = next(i) else { return runningNow(m, fixing: fixing) }
        let waited = n.from == 0 ? 0 : ownWaits(m.from, n.from)
        if waited >= minute { add("wait", "Waited for a checks slot", m.from, m.from + waited) }
        let reported = n.phase == .checking
        let text: String
        if reported && !began { text = fixing ? "Worker fixed it" : "Worker finished its work" }
        else if reported { text = fixing ? "Worker finished the fix" : "Worker finished its work" }
        else if !began { text = fixing ? "Worker started on the fix" : "Worker started work" }
        else { text = "Worker carried on" }
        add("done", text, m.from, m.to, less: waited >= minute ? waited : 0)
        let tests = ownTests(m.from, m.to)
        if tests >= minute { put("tests_ms", .number(Double(tests))) }
        began = !reported
        if reported && m.to != 0,
           let e = entry(m.to, (m.from == 0 ? m.to : m.from) - slack, m.to + slack, { $0.kind == "report" && isWorker($0.from) }) {
            put("body", .string(Queue.trimmed(e.text)))
        }
    }

    private mutating func runningNow(_ m: Mark, fixing: Bool) {
        let waited = ownWaits(m.from, nowMs)
        if waited >= minute { add("wait", "Waited for a checks slot", m.from, m.from + waited) }
        if live.ownWaitMs != 0 && live.ownRunMs == 0 {
            // Its worker's own checks: what it did until then is the worker's.
            let since = max(m.from, live.ownWaitMs)
            add("done", fixing ? "Worker started on the fix" : "Worker started work", m.from, since, less: waited)
            return current("Waiting for a checks slot", "Waiting for a checks slot", since)
        }
        let words: String
        switch fix {
        case .first: words = "Working"
        case .reviewer: words = "Fixing what the reviewer found"
        case .lead: words = "Fixing what the lead sent back"
        case .you: words = "Fixing what you sent back"
        case .checks: words = "Fixing the failed checks"
        }
        current(words, fixing ? "Worker is fixing it" : "Worker is working on it", m.from, less: waited)
        put("worker", .bool(true))
        if live.ownRunMs != 0 {
            // Its own checks are part of its turn: the words and the time are
            // theirs while they run, the step stays the worker's.
            nowText = Queue.checksRunText
            since = live.ownRunMs
            less = 0
            progress = live.progress
            put("doing", .object(["text": .string(nowText), "since": .string(Queue.isoOf(since))]))
        } else if !live.doing.isEmpty {
            put("doing", .object(live.doing))
        }
    }

    private mutating func checking(_ i: Int) {
        let m = marks[i]
        let n = next(i)
        var started: Int64 = 0
        var held = false
        let end = n.map { $0.from == 0 ? m.from : $0.from } ?? nowMs
        if m.from != 0 {
            for e in r.journal {
                let at = Queue.msOf(Queue.str(e, "at"))
                if at < m.from || at > end { continue }
                if Queue.str(e, "event") == "checks_held" { held = true }
                if Queue.str(e, "event") == "checks_started" && (started == 0 || held) { started = at }
            }
        }
        let waitText = held || live.waitsForWindow ? "for a window to run its checks in" : "for a checks slot"
        guard let n else {
            if live.waitsForSlot || live.waitsForWindow {
                // Once they had started, this is a later wait (their base's run,
                // or again after a restart): since when isn't recorded.
                return current("Waiting " + waitText, "Waiting " + waitText, started == 0 || held ? m.from : 0)
            }
            if started - m.from >= minute { add("wait", "Waited " + waitText, m.from, started) } else { started = m.from }
            current(Queue.checksRunText, Queue.checksRunText, started)
            progress = live.progress
            return
        }
        var attempt: [String: JSONValue] = [:]
        if m.from != 0 && n.from != 0 {
            attempt = r.attempts.last {
                let at = Queue.msOf(Queue.str($0, "at"))
                return at >= m.from - slack && at <= n.from + slack
            } ?? [:]
        }
        let waited = started != 0 ? started - m.from : attempt["wait_ms"]?.int64Value ?? 0
        let longWait = m.from != 0 && waited >= minute
        if longWait { add("wait", "Waited " + waitText, m.from, m.from + waited) }
        let outcome = Queue.str(attempt, "outcome")
        checksNone = outcome == "none"
        if checksNone { return }

        var failed: [String] = []
        var each: [JSONValue] = []
        for c in (attempt["checks"]?.arrayValue ?? []).compactMap(\.objectValue) {
            var one: [String: JSONValue] = ["name": .string(Queue.str(c, "name")), "state": .string(Queue.str(c, "state"))]
            if let d = c["duration_ms"] { one["ms"] = d }
            each.append(.object(one))
            if Queue.str(c, "state") != "passed" { failed.append(Queue.str(c, "name")) }
        }
        let names = failed.isEmpty ? "" : ": " + failed.joined(separator: ", ")
        // It went on to a review, or back to its worker: that says enough when
        // no attempt was kept.
        let ok = outcome == "pass" || (outcome.isEmpty && n.phase == .agent)
        let text: String
        switch outcome {
        case _ where ok: text = "Checks passed"
        case "not_new": text = "Checks failed, but not because of this work" + names
        case "intermittent": text = "Checks failed, then passed when run again" + names
        case "waited": text = "Checks gave up waiting" + names
        case "stale": text = "Checks don't count: the code changed while they ran"
        case "couldnt_run": text = "Checks couldn't run"
        case "" where n.phase != .running: text = "Checks ended, with no result kept"
        default: text = "Checks failed" + names
        }
        add(ok ? "done" : "failed", text, m.from, m.to, less: longWait ? waited : 0)
        if !each.isEmpty { put("checks", .array(each)) }
        if outcome == "couldnt_run" { say(Queue.str(attempt, "error")) }
    }

    private mutating func agent(_ i: Int) {
        let m = marks[i]
        verdictText = ""
        guard let n = next(i) else { return current("Being reviewed", "Reviewer is looking at it", m.from) }
        if n.phase == .agent { return add("failed", "Its reviewer stopped, and another started", m.from, m.to) }
        // Its verdict: the task's log has it for every run, reviews.json for this one.
        var verdict: QueueVerdict?
        var text = ""
        if m.to != 0 {
            let from = (m.from == 0 ? m.to - slack : m.from) - slack, to = m.to + slack
            if let e = entry(m.to, from, to, { $0.kind == "verdict" }) {
                let head = e.text.prefix { $0 != "\n" }
                if let gap = e.text.range(of: "\n\n") { text = Queue.trimmed(String(e.text[gap.upperBound...])) }
                verdict = QueueVerdict.allCases.first { head.contains("): \($0.label).") }
            }
            if verdict == nil {
                var off = Int64.max
                for e in r.reviews {
                    let at = Queue.msOf(Queue.str(e, "at"))
                    guard at >= from, at <= to, Queue.str(e, "by") != "lead", let v = QueueVerdict(name: Queue.str(e, "verdict")),
                          abs(at - m.to) <= off else { continue }
                    off = abs(at - m.to)
                    verdict = v
                    text = Queue.str(e, "text")
                }
            }
        }
        switch verdict {
        case .send_back:
            add("failed", "Reviewer sent it back", m.from, m.to)
            say(text)
        case .accept, .follow_ups:
            add("done", verdict == .accept ? "Reviewer approved it" : "Reviewer approved it, with follow-ups", m.from, m.to)
            if !text.isEmpty { put("body", .string(text)) }
        case .needs_you:
            add("done", "Reviewer left it to you", m.from, m.to)
            say(text)
        case nil:
            add("failed", n.phase == .running ? "Reviewer sent it back" : "Review ended without a verdict", m.from, m.to)
        }
        verdictText = text
        if n.phase == .running { startRound(.reviewer) }
    }

    private mutating func startRound(_ why: Fix) {
        fix = why
        began = false
        round += 1
        group += 1
    }

    /// How long something waited for you, when that's a minute or more.
    private mutating func waitForYou(_ m: Mark, _ what: String = "") {
        if m.from != 0 && m.to != 0 && m.to - m.from >= minute {
            add("wait", "Waited for you" + (what.isEmpty ? "" : ": " + what), m.from, m.to)
        }
    }

    private mutating func waitForLead(_ m: Mark) {
        if m.from != 0 && m.to - m.from >= minute { add("wait", "Waited for the lead", m.from, m.to) }
    }

    private mutating func sentBack(_ m: Mark) {
        let e = m.to == 0 ? nil : entry(m.to, m.to - 20_000, m.to + 20_000) { $0.kind == "feedback" && isWorker($0.to) }
        let from = e?.from ?? m.with
        if from.hasSuffix(" reviewer") { return startRound(.reviewer) }  // its verdict's step says so
        let lead = from == "lead" || (e != nil && from != "you" && m.with == "lead")
        var why = lead ? Fix.lead : .you
        note("failed", lead ? "The lead sent it back" : "You sent it back", m.to)
        if let e {
            // The reviewer's own words passed on: its step has them, and what's
            // being fixed is what the reviewer found.
            if Queue.simplified(e.text) != Queue.simplified(verdictText) { say(e.text) }
            else if !verdictText.isEmpty { why = .reviewer }
        }
        startRound(why)
    }

    private mutating func decide(_ i: Int) {
        let m = marks[i]
        let lead = m.with == "lead"
        guard let n = next(i) else {
            let text = lead ? "Waiting for the lead to decide" : "Waiting for you to decide"
            return current(text, text, m.from)
        }
        // Its verdict was acted on at once: never yours, only on its way.
        if i > 0, marks[i - 1].phase == .agent, n.phase != .decide, m.from != 0, m.to != 0, m.to - m.from < minute,
           entry(m.to, m.to - slack, m.to + 20_000, {
               ($0.kind == "feedback" || $0.kind == "accepted") && $0.from.hasSuffix(" reviewer")
           }) != nil {
            if n.phase == .running { sentBack(m) }
            return
        }
        if n.phase == .decide {
            guard lead else { return }
            let e = m.to == 0 ? nil : entry(m.to, m.to - slack, m.to + slack) {
                $0.kind == "escalate" || ($0.kind == "note" && $0.from == "Cortland" && $0.to == "you")
            }
            // It's saved as yours for a moment too as the lead sends it back,
            // or as you act on it first: the log then has no word of the lead
            // leaving it to you.
            if e == nil && !r.tasks.isEmpty { return waitForLead(m) }
            add("done", "The lead left it to you", m.from, m.to)
            if let e, e.kind == "escalate" { say(e.text) }
            return
        }
        if lead { waitForLead(m) } else { waitForYou(m) }
        if n.phase == .running { sentBack(m) }
        else if n.phase == .checking { note("done", "You ran the checks again", m.to) }
    }

    private mutating func ask(_ i: Int) {
        let m = marks[i]
        let lead = m.with == "lead"
        var question = m.reason
        // Asked before it went from the lead to you, maybe.
        if m.from != 0, let e = entry(m.from, 0, m.from + slack, { $0.kind == "question" && isWorker($0.from) }) { question = e.text }
        guard let n = next(i) else {
            let text = lead ? "Waiting for the lead's answer" : "Waiting for your answer"
            current(text, text, m.from)
            return say(question)
        }
        if n.phase == .ask && n.with != m.with {
            add("done", lead ? "The lead left a question to you" : "A question went to the lead", m.from, m.to)
            return say(question)
        }
        if n.phase != .running {
            add("failed", "Its worker's question wasn't answered", m.from, m.to)
            return say(question)
        }
        let a = m.to == 0 ? nil : entry(m.to, m.to - slack, m.to + slack) {
            isWorker($0.to) && ["answer", "message", "overrule"].contains($0.kind)
        }
        let byLead = a.map { $0.from == "lead" } ?? lead
        add("done", byLead ? "The lead answered a question" : "You answered a question", m.from, m.to)
        put("who", .string(byLead ? "lead" : "you"))
        say(question, whole: a.map { Queue.trimmed(question) + "\n\n**Answer:** " + Queue.trimmed($0.text) } ?? question)
    }

    /// What blocks its worker, other than a question.
    private mutating func stuck(_ i: Int) {
        let m = marks[i]
        let what: String
        switch m.kind {
        case "prompt": what = "a prompt in its pane"
        case "sandbox": what = "something its sandbox denied"
        case "limit": what = "a usage limit"
        case "api_error": what = "an API error"
        case "login": what = "a login"
        case "idle": what = "its worker, idle without a report"
        default: what = "its worker"
        }
        if next(i) != nil { waitForYou(m, what) } else { current("Waiting for you: " + what, "Waiting for you: " + what, m.from) }
    }

    /// It stopped, or its base changed: yours to say what's next.
    private mutating func halted(_ i: Int, _ text: String, why: String) {
        note("failed", text, marks[i].from)
        say(why)
        if next(i) != nil { waitForYou(marks[i]) }
        else { current("Waiting for you to decide", "Waiting for you to decide", marks[i].from) }
    }

    // MARK: All of it

    private mutating func upcoming() {
        guard let p = marks.last?.phase else { return }
        let work = [.running, .ask, .stuck, .stopped].contains(p)
        if work && !checksNone { add("next", "Checks", 0, 0) }
        if work || p == .checking { add("next", "Review", 0, 0) }
    }

    private func folded() -> [JSONValue] {
        var out: [JSONValue] = []
        let shown = steps.filter { $0.o["state"] != .string("next") }.count
        // The oldest rounds, as many as it takes; never the one it's in.
        let last = steps.last?.group ?? 0
        var cut = 0
        while shown - cut > maxSteps && cut < steps.count && steps[cut].group < last {
            let g = steps[cut].group
            while cut < steps.count && steps[cut].group == g { cut += 1 }
        }
        func fold(_ from: Int, _ to: Int, _ text: String) {
            var o: [String: JSONValue] = ["key": .string("fold:\(from)"), "state": .string("fold"), "text": .string(text),
                                          "steps": .array(steps[from..<to].map { .object($0.o) })]
            let a = steps[from].from, b = steps[to - 1].to
            if a != 0 && b != 0 && b >= a { o["ms"] = .number(Double(b - a)) }
            out.append(.object(o))
        }
        if cut > 0 {
            let rounds = Set(steps[..<cut].map(\.group)).count
            fold(0, cut, rounds == 1 ? "1 earlier round" : "\(rounds) earlier rounds")
        }
        // One round that goes on and on (many questions, say).
        if shown - cut > maxRoundSteps {
            let to = shown - maxSteps
            fold(cut, to, "\(to - cut) earlier steps" + (cut > 0 ? " of this round" : ""))
            cut = to
        }
        return out + steps[cut...].map { .object($0.o) }
    }

    mutating func build() -> [String: JSONValue] {
        var ended: Int64 = 0
        let start = marks.first { $0.phase == .running }?.from ?? 0
        for (i, m) in marks.enumerated() {
            switch m.phase {
            case .draft: break
            case .ready: ready(i)
            case .running: running(i)
            case .checking: checking(i)
            case .agent: agent(i)
            case .decide: decide(i)
            case .ask: ask(i)
            case .stuck: stuck(i)
            case .stopped: halted(i, "Its worker stopped", why: m.reason.prefix(1).uppercased() + m.reason.dropFirst())
            case .stale: halted(i, "What it's built on changed", why: m.reason)
            case .done:
                let by = m.by.isEmpty ? it.acceptedBy : m.by
                note("done", by == "you" ? "You accepted it" : by == "lead" ? "The lead accepted it" : "Accepted", m.from)
                ended = m.from
            case .dropped:
                note("failed", "Dropped", m.from)
                ended = m.from
            }
        }
        if steps.isEmpty { return [:] }
        upcoming()
        // The same from one look to the next, so what's open stays open.
        var keys: Set<String> = []
        for i in steps.indices {
            let base = "\(steps[i].from):\(Queue.str(steps[i].o, "text"))"
            var key = base, k = 2
            while keys.contains(key) {
                key = "\(base):\(k)"
                k += 1
            }
            keys.insert(key)
            steps[i].o["key"] = .string(key)
        }

        var out: [String: JSONValue] = ["round": .number(Double(round)), "steps": .array(folded())]
        if start != 0 { out["began"] = .string(Queue.isoOf(start)) }
        if !nowText.isEmpty {
            var now: [String: JSONValue] = ["text": .string(nowText), "round": .number(Double(round))]
            if since != 0 { now["since"] = .string(Queue.isoOf(since)) }
            if less != 0 { now["less_ms"] = .number(Double(less)) }
            if start != 0 { now["began"] = .string(Queue.isoOf(start)) }
            if !progress.isEmpty { now["progress"] = .object(progress) }
            out["now"] = .object(now)
            out["headline"] = .string(Queue.stepHeadline(now, nowMs))
            if start != 0 { out["total_ms"] = .number(Double(nowMs - start)) }
            return out
        }
        var headline = it.state == .dropped ? "Dropped" : "Accepted"
        if it.state != .done && it.state != .dropped { headline = Queue.str(steps[steps.count - 1].o, "text") }
        if round > 1 { headline += " · \(round) rounds" }
        if ended != 0 { out["ended"] = .string(Queue.isoOf(ended)) }
        if start != 0 && ended >= start {
            out["total_ms"] = .number(Double(ended - start))
            headline += " · \(Queue.stepTime(ended - start)) in all"
        }
        out["headline"] = .string(headline)
        return out
    }
}
