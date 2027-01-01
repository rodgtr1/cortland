@testable import CortlandCore
import CortlandDaemonProtocol
import Foundation
import XCTest

/// An item's timeline (QueueTimeline.swift), as cortland-linux's
/// tests/queue_tests.cpp has it, under the same names.
final class QueueTimelineTests: XCTestCase {
    /// A run told as cortlandd keeps it: its journal, its task's log, its
    /// checks and reviews, all at minutes from 10:00.
    private struct Told {
        var r = QueueTimelineRecords()
        var live = QueueTimelineLive()
        var it = QueueItem(id: "qtime")

        static func at(_ min: Double) -> Date { Queue.time("2026-12-01T10:00:00Z")!.addingTimeInterval(min * 60) }
        static func ms(_ min: Double) -> Int64 { Int64((at(min).timeIntervalSince1970 * 1000).rounded()) }
        static func iso(_ min: Double) -> String { Queue.now(ms: true, at: at(min).addingTimeInterval(0.0002)) }

        init() {
            it.state = .running
            it.task = "tabcd"
            it.workerId = "tabcd.1"
            var t = TaskBoard.Task(id: "tabcd", title: "", request: "", leadPane: UUID(), file: "", created: Self.at(0))
            t.queueItem = "qtime"
            r.tasks = [t]
        }

        mutating func mark(_ min: Double, _ state: QueueState, _ more: [String: String] = [:]) {
            if state == .running || state == .checking { it.state = state }
            var line = more.mapValues { JSONValue.string($0) }
            line["at"] = .string(Self.iso(min))
            line["state"] = .string(state.rawValue)
            if line["task"] == nil { line["task"] = .string("tabcd") }
            r.journal.append(line)
        }
        mutating func event(_ min: Double, _ what: String, from: Double? = nil) {
            var line: [String: JSONValue] = ["at": .string(Self.iso(min)), "event": .string(what)]
            if let from { line["from"] = .string(Self.iso(from)) }
            r.journal.append(line)
        }
        mutating func log(_ min: Double, _ from: String, _ to: String, _ kind: String, _ text: String) {
            r.tasks[r.tasks.count - 1].log.append(TaskBoard.Entry(at: Self.at(min), from: from, to: to, kind: kind, text: text))
        }
        mutating func running(_ min: Double, _ worker: String = "tabcd.1") { mark(min, .running, ["worker": worker]) }
        mutating func report(_ min: Double, _ text: String = "Done.\n\nMore.") {
            mark(min, .checking, ["report": Self.iso(min)])
            log(min, "tabcd.1 qtime", "lead", "report", text)
        }
        mutating func checks(_ min: Double, _ outcome: String, _ each: [[String: JSONValue]] = []) {
            r.attempts.append(["at": .string(Self.iso(min)), "outcome": .string(outcome), "wait_ms": .number(0),
                               "checks": .array(each.map { .object($0) })])
        }
        mutating func reviewing(_ min: Double, _ outcome: String = "pass") {
            checks(min, outcome)
            mark(min, .review, ["with": "agent"])
        }
        mutating func sentBack(_ min: Double, _ why: String) {
            log(min, "tabcd.2 reviewer", "lead", "verdict", "Verdict, review 1 (review: accept): send it back.\n\n" + why)
            log(min, "tabcd.2 reviewer", "tabcd.1 qtime", "feedback", why)
            // Its verdict is saved a moment before it goes back.
            mark(min, .review, ["with": "you"])
            running(min + 0.0005)
        }
        mutating func approved(_ min: Double) {
            log(min, "tabcd.2 reviewer", "lead", "verdict", "Verdict, review 1 (review: accept): approved.\n\nLooks right.")
            log(min, "tabcd.2 reviewer", "tabcd.1 qtime", "accepted", "Looks right.")
            mark(min, .review, ["with": "you"])
            mark(min + 0.0005, .done, ["by": "agent"])
            it.state = .done
            it.acceptedBy = "agent"
            it.finished = Self.iso(min)
        }

        func tell(_ min: Double) -> [String: JSONValue] { Queue.timeline(it, records: r, live: live, now: Self.at(min)) }
        func steps(_ min: Double) -> [[String: JSONValue]] { QueueTimelineTests.steps(tell(min)) }
        func now(_ min: Double) -> [String: JSONValue] { tell(min)["now"]?.objectValue ?? [:] }
        func says(_ min: Double) -> String { Queue.stepLine(now(min), at: Self.at(min)) }
        /// Its steps in words: "done Checks passed <1m".
        func lines(_ min: Double) -> [String] { QueueTimelineTests.lines(tell(min)) }
    }

    private static func steps(_ o: [String: JSONValue]) -> [[String: JSONValue]] {
        (o["steps"]?.arrayValue ?? []).compactMap(\.objectValue)
    }
    private static func lines(_ o: [String: JSONValue]) -> [String] {
        steps(o).map { s in
            "\(s["state"]?.stringValue ?? "") \(s["text"]?.stringValue ?? "")"
                + (s["ms"]?.int64Value.map { " " + Queue.stepTime($0) } ?? "")
        }
    }

    func test_timeline_aCleanRun() {
        var t = Told()
        t.running(0)
        t.report(50, "It works now.\n\n- all of it")
        t.reviewing(50.5)
        t.approved(52)
        XCTAssertEqual(t.lines(90), ["done Worker finished its work 50m", "done Checks passed <1m",
                                     "done Reviewer approved it 1m", "done Accepted"])
        XCTAssertEqual(t.tell(90)["headline"], .string("Accepted · 52m in all"))
        XCTAssertNil(t.tell(90)["now"])
        XCTAssertEqual(t.steps(90)[0]["body"], .string("It works now.\n\n- all of it"))
        XCTAssertEqual(t.steps(90)[2]["body"], .string("Looks right."))
    }

    func test_timeline_threeRoundsSayWhy() {
        var t = Told()
        t.running(0)
        t.report(50)
        t.reviewing(50.5)
        t.sentBack(52, "A question reaches you while the lead is still working. See src/a.cpp:12.\n\nMore.")
        t.report(70)
        t.reviewing(70.5)
        t.sentBack(72, "An update loses track of whether Enter is safe.")
        XCTAssertEqual(t.lines(84), ["done Worker finished its work 50m", "done Checks passed <1m", "failed Reviewer sent it back 1m",
                                     "done Worker fixed it 17m", "done Checks passed <1m", "failed Reviewer sent it back 1m",
                                     "now Worker is fixing it", "next Checks", "next Review"])
        XCTAssertEqual(t.tell(84)["headline"], .string("Fixing what the reviewer found · round 3 · 1h 24m so far"))
        XCTAssertEqual(t.says(84.1), "Fixing what the reviewer found · round 3 · 12m (1h 24m in all)")
        XCTAssertEqual(t.steps(84)[2]["reason"], .string("A question reaches you while the lead is still working."))
        XCTAssertTrue(t.steps(84)[2]["body"]?.stringValue?.contains("src/a.cpp:12") == true)
    }

    // Rounds seconds apart keep their own reasons.
    func test_timeline_quickRoundsKeepTheirReasons() {
        var t = Told()
        t.running(0)
        t.report(0.02, "Report 1")
        t.reviewing(0.03)
        t.sentBack(0.04, "Finding 1.")
        t.report(0.05, "Report 2")
        t.reviewing(0.06)
        t.sentBack(0.07, "Finding 2.")
        let steps = t.steps(1)
        XCTAssertEqual(steps[0]["body"], .string("Report 1"))
        XCTAssertEqual(steps[2]["reason"], .string("Finding 1."))
        XCTAssertEqual(steps[3]["body"], .string("Report 2"))
        XCTAssertEqual(steps[5]["reason"], .string("Finding 2."))
    }

    func test_timeline_failedChecksGoBack() {
        var t = Told()
        t.running(0)
        t.report(10)
        t.checks(13, "fail", [["name": .string("build"), "state": .string("passed"), "duration_ms": .number(60000)],
                              ["name": .string("daemon"), "state": .string("failed"), "duration_ms": .number(120000)]])
        t.running(13)
        XCTAssertEqual(t.lines(20), ["done Worker finished its work 10m", "failed Checks failed: daemon 3m",
                                     "now Worker is fixing it", "next Checks", "next Review"])
        XCTAssertEqual(t.now(20)["text"], .string("Fixing the failed checks"))
        XCTAssertEqual(t.now(20)["round"], .number(1))  // no review sent it back
        XCTAssertEqual(t.steps(20)[1]["checks"], .array([
            .object(["name": .string("build"), "state": .string("passed"), "ms": .number(60000)]),
            .object(["name": .string("daemon"), "state": .string("failed"), "ms": .number(120000)]),
        ]))
    }

    func test_timeline_aQuestionAnswered() {
        var t = Told()
        t.running(0)
        t.mark(12, .blocked, ["kind": "question", "with": "lead", "reason": "Which one? I see"])
        t.log(12, "tabcd.1 qtime", "lead", "question", "Which one? I see two.")
        t.log(15, "lead", "tabcd.1 qtime", "answer", "The first.")
        t.running(15)
        t.report(40)
        XCTAssertEqual(t.lines(40.5), ["done Worker started work 12m", "done The lead answered a question 3m",
                                       "done Worker finished its work 25m", "now Running the checks", "next Review"])
        let q = t.steps(41)[1]
        XCTAssertEqual(q["reason"], .string("Which one?"))
        XCTAssertEqual(q["body"], .string("Which one? I see two.\n\n**Answer:** The first."))
        XCTAssertEqual(q["who"], .string("lead"))

        // One that's yours, not answered yet.
        var y = Told()
        y.running(0)
        y.mark(12, .blocked, ["kind": "question", "with": "you", "reason": "Which?"])
        y.it.state = .blocked
        y.it.reason = "Which?"
        XCTAssertEqual(y.lines(20)[1], "now Waiting for your answer")
        XCTAssertEqual(y.tell(20)["headline"], .string("Waiting for your answer · 20m so far"))
    }

    func test_timeline_waitsAreTheirOwn() {
        // Its checks waited 9 minutes for a slot, then ran for 2.
        var t = Told()
        t.running(0)
        t.report(10)
        t.it.reported = Told.iso(10)
        t.live.waitsForSlot = true
        XCTAssertEqual(t.lines(15), ["done Worker finished its work 10m", "now Waiting for a checks slot", "next Review"])
        t.live.waitsForSlot = false
        t.event(19, "checks_started")
        XCTAssertEqual(t.lines(20), ["done Worker finished its work 10m", "wait Waited for a checks slot 9m",
                                     "now Running the checks", "next Review"])
        // In line again once they had run (their base's run): since when isn't recorded.
        t.live.waitsForSlot = true
        XCTAssertEqual(t.now(20)["text"], .string("Waiting for a checks slot"))
        XCTAssertNil(t.now(20)["since"])
        t.live.waitsForSlot = false
        t.reviewing(21)
        t.it.state = .review
        t.it.reviewStarted = Told.iso(21)
        XCTAssertEqual(Array(t.lines(21.5).dropFirst()), ["wait Waited for a checks slot 9m", "done Checks passed 2m",
                                                          "now Reviewer is looking at it"])

        // No window to run them in, for 20 minutes.
        var v = Told()
        v.running(0)
        v.report(10)
        v.event(10.01, "checks_started")
        v.event(10.02, "checks_held")
        v.live.waitsForWindow = true
        XCTAssertEqual(v.says(27), "Waiting for a window to run its checks in · 17m (27m in all)")
        v.live.waitsForWindow = false
        v.event(30, "checks_started")
        XCTAssertEqual(Array(v.lines(33).dropFirst()), ["wait Waited for a window to run its checks in 20m",
                                                        "now Running the checks", "next Review"])
        XCTAssertEqual(v.says(33), "Running the checks · 3m (33m in all)")

        // The worker's own checks: not its time either. Two at once count once.
        var w = Told()
        w.running(0)
        w.event(20, "waited", from: 12)
        w.event(20, "waited", from: 14)
        w.report(30)
        XCTAssertEqual(Array(w.lines(30.5).prefix(2)), ["wait Waited for a checks slot 8m", "done Worker finished its work 22m"])
        // Under a minute, it's no step.
        var s = Told()
        s.running(0)
        s.event(12.5, "waited", from: 12)
        s.report(30)
        XCTAssertEqual(s.lines(30.5)[0], "done Worker finished its work 30m")
        // Going on now.
        var g = Told()
        g.running(0)
        g.live.ownWaitMs = Told.ms(12)
        XCTAssertEqual(Array(g.lines(15).prefix(2)), ["done Worker started work 12m", "now Waiting for a checks slot"])
        XCTAssertEqual(g.says(15), "Waiting for a checks slot · 3m (15m in all)")

        // For the item it's after, and for you.
        var a = Told()
        a.mark(-30, .ready)
        a.it.after = ["qprev"]
        var prev = QueueItem(id: "qprev")
        prev.state = .done
        prev.title = "Phase 1"
        prev.finished = Told.iso(-5)
        a.r.after = [prev]
        a.running(0)
        a.report(10)
        a.checks(10.5, "pass")
        a.mark(10.5, .review, ["with": "you"])
        a.log(40, "you", "tabcd.1 qtime", "feedback", "Use the other colour. Please.")
        a.running(40)
        XCTAssertEqual(Array(a.lines(41).prefix(6)), [
            "wait Waited for Phase 1 25m", "done Worker finished its work 10m", "done Checks passed <1m",
            "wait Waited for you 29m", "failed You sent it back", "now Worker is fixing it"])
        XCTAssertEqual(a.now(41)["text"], .string("Fixing what you sent back"))
        XCTAssertEqual(a.steps(41)[4]["reason"], .string("Use the other colour."))
    }

    /// The lead decides, leaves it to you, or you act first: the item is
    /// saved as yours for a moment each time.
    func test_timeline_theLeadDecidesOrLeavesItToYou() {
        var t = Told()
        t.running(0)
        t.report(10)
        t.reviewing(11)
        t.log(12, "tabcd.2 reviewer", "lead", "verdict", "Verdict, review 2 (review: accept): send it back.\n\nIt forgets.")
        t.mark(12, .review, ["with": "lead"])
        var left = t, you = t
        let before = ["done Worker finished its work 10m", "done Checks passed 1m", "failed Reviewer sent it back 1m"]

        t.mark(17, .review, ["with": "you"])
        t.log(17, "lead", "tabcd.1 qtime", "feedback", "Only the empty case.")
        t.running(17.001)
        XCTAssertEqual(Array(t.lines(20).prefix(6)), before + ["wait Waited for the lead 5m", "failed The lead sent it back",
                                                               "now Worker is fixing it"])
        XCTAssertEqual(t.steps(20)[4]["reason"], .string("Only the empty case."))

        you.mark(17, .review, ["with": "you"])
        you.log(17, "you", "tabcd.1 qtime", "feedback", "Leave it.")
        you.running(17.001)
        XCTAssertEqual(Array(you.lines(20).prefix(6)), before + ["wait Waited for the lead 5m", "failed You sent it back",
                                                                 "now Worker is fixing it"])

        left.it.state = .review
        left.it.verdict = "send_back"
        left.mark(17, .review, ["with": "you"])
        left.log(17, "lead", "you", "escalate", "Is this in scope? I can't tell.")
        XCTAssertEqual(left.lines(20), before + ["done The lead left it to you 5m", "now Waiting for you to decide"])
        XCTAssertEqual(left.steps(20)[3]["reason"], .string("Is this in scope?"))
    }

    func test_timeline_restartsAndStops() {
        var t = Told()
        t.running(0)
        t.running(20, "tabcd.3")  // resumed by itself
        t.mark(60, .review, ["with": "you", "kind": "stopped", "reason": "timed out after 1h"])
        t.mark(90, .running, ["worker": "tabcd.4"])
        t.report(100)
        XCTAssertEqual(Array(t.lines(100.5).prefix(7)), [
            "done Worker started work 20m", "failed Its worker stopped and was started again",
            "done Worker carried on 40m", "failed Its worker stopped", "wait Waited for you 30m",
            "done You resumed it", "done Worker finished its work 10m"])
        XCTAssertEqual(t.steps(100.5)[3]["reason"], .string("Timed out after 1h"))
    }

    /// What a restart leaves is what's on disk, written as the item moves on.
    func test_timeline_isKeptAsTheItemMoves() throws {
        let root = NSTemporaryDirectory() + "cortland-timeline-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let q = Queue.queueDir(root)
        var it = QueueItem(id: "qkept")
        it.title = "Kept"
        try Queue.createItem(q, it).get()
        XCTAssertFalse(FileManager.default.fileExists(atPath: Queue.timelinePath(q, it.id)))  // a draft hasn't done anything
        XCTAssertTrue(Queue.apply(&it, .markReady))
        try Queue.saveItem(q, it).get()
        XCTAssertTrue(Queue.apply(&it, .start))
        it.task = "tkept"
        it.workerId = "tkept.1"
        it.started = Queue.now()
        try Queue.saveItem(q, it).get()
        it.title = "Renamed"
        try Queue.saveItem(q, it).get()  // no step
        XCTAssertTrue(Queue.apply(&it, .ask, reason: "Which one?"))
        try Queue.saveItem(q, it).get()
        let lines = Queue.loadTimeline(q, it.id)
        XCTAssertEqual(lines.map { $0["state"] }, [.string("ready"), .string("running"), .string("blocked")])
        XCTAssertEqual(lines[1]["worker"], .string("tkept.1"))
        XCTAssertEqual(lines[2]["kind"], .string("question"))
        for l in lines { XCTAssertTrue(l["seen"] == nil && l["at"]?.stringValue?.isEmpty == false) }
        let back = try Queue.loadItem(q, it.id).get()
        let tl = Queue.timeline(back, records: Queue.timelineRecords(q, back, items: [], known: [:], deep: true), live: .init())
        XCTAssertEqual(Array(Self.lines(tl).prefix(2)), ["done Worker started work <1m", "now Waiting for your answer"])

        // Under way before it had a journal: when that step began isn't known.
        var old = QueueItem(id: "qpqdr")
        old.state = .review
        old.task = "tgone"
        try Queue.saveItem(q, old).get()
        XCTAssertEqual(Queue.loadTimeline(q, old.id).first?["seen"], .bool(true))

        // No agent may review it: yours, and its worker didn't stop.
        old.reason = "no agent review: review_by changed"
        XCTAssertNil(Queue.timelineMark(old)["kind"])
        old.reason = "the worker ended"
        XCTAssertEqual(Queue.timelineMark(old)["kind"], .string("stopped"))
    }

    func test_timeline_longHistoriesFold() {
        var t = Told()
        var m = 0.0
        t.running(0)
        for _ in 0..<5 {
            t.report(m + 10)
            t.reviewing(m + 11)
            t.sentBack(m + 12, "Still wrong.")
            m += 12
        }
        XCTAssertEqual(t.lines(m + 3), [
            "fold 3 earlier rounds 36m", "done Worker fixed it 9m", "done Checks passed 1m", "failed Reviewer sent it back 1m",
            "done Worker fixed it 9m", "done Checks passed 1m", "failed Reviewer sent it back 1m",
            "now Worker is fixing it", "next Checks", "next Review"])
        XCTAssertEqual(Self.steps(t.steps(m + 3)[0]).count, 9)
        XCTAssertEqual(t.tell(m + 3)["round"], .number(6))
        // One round with a lot in it: its earlier steps.
        var q = Told()
        q.running(0)
        for i in 0..<10 {
            q.mark(Double(i * 4 + 2), .blocked, ["kind": "question", "with": "you", "reason": "\(i)"])
            q.running(Double(i * 4 + 4))
        }
        XCTAssertEqual(q.lines(50).first, "fold 13 earlier steps 26m")
        XCTAssertEqual(q.lines(50).count, 1 + 8 + 2)
    }

    /// A finished run, retried once: both runs' steps, the first's from its task.
    func test_timeline_aPastRun() {
        var t = Told()
        t.running(0)
        t.mark(20, .stale)
        t.mark(30, .ready, ["task": ""])
        t.mark(31, .running, ["task": "tnext", "worker": "tnext.1"])
        t.mark(41, .checking, ["task": "tnext"])
        t.checks(42, "none")
        t.mark(42, .review, ["with": "you"])
        t.mark(50, .done, ["by": "you"])
        t.it.state = .done
        t.it.acceptedBy = "you"
        t.it.finished = Told.iso(50)
        XCTAssertEqual(t.lines(5000), [
            "done Worker started work 20m", "failed What it's built on changed", "wait Waited for you 10m",
            "done You retried it", "done Worker finished its work 10m", "wait Waited for you 8m", "done You accepted it"])
        XCTAssertEqual(t.tell(5000)["headline"], .string("Accepted · 50m in all"))
    }

    /// From before the journal: its task's log and its checks, and nothing
    /// made up where they say nothing.
    func test_timeline_anOlderItemWithGaps() {
        var t = Told()
        t.log(30, "tabcd.1 qtime", "lead", "report", "One.")
        t.log(31, "Cortland", "", "review", "Checks passed: review 1 of qtime by an agent (codex, review: suggest).")
        t.log(33, "tabcd.2 reviewer", "lead", "verdict", "Verdict, review 1 (review: suggest): send it back.\n\nIt forgets.")
        t.log(33, "Cortland", "", "review", "For you: the reviewer would send it back; its feedback is in Send back.")
        t.log(53, "you", "tabcd.1 qtime", "feedback", "It forgets.")
        t.log(60, "tabcd.1 qtime", "lead", "report", "Two.")
        // No word of when its checks ended.
        t.log(90, "you", "tabcd.1 qtime", "accepted", "Accepted.")
        t.it.state = .done
        t.it.acceptedBy = "you"
        t.it.finished = Told.iso(90)
        XCTAssertEqual(t.lines(500), [
            "done Worker finished its work 30m", "done Checks passed 1m", "failed Reviewer sent it back 2m",
            "wait Waited for you 20m", "failed You sent it back", "done Worker fixed it 7m",
            "failed Checks ended, with no result kept", "done You accepted it"])
        XCTAssertEqual(t.tell(500)["headline"], .string("Accepted · 2 rounds · 1h 30m in all"))

        // The journal starts part way: the log up to there, then the journal.
        var j = Told()
        j.log(30, "tabcd.1 qtime", "lead", "report", "One.")
        j.checks(31, "pass")
        j.mark(45, .review, ["with": "you"])
        j.r.journal[0]["seen"] = .bool(true)
        j.running(50)
        j.log(50, "you", "tabcd.1 qtime", "feedback", "Again.")
        XCTAssertEqual(Array(j.lines(55).prefix(5)), [
            "done Worker finished its work 30m", "done Checks passed 1m", "wait Waited for you 19m",
            "failed You sent it back", "now Worker is fixing it"])

        // Its task file gone: the item's own times, and its kept checks. When
        // it was sent back isn't kept, so neither turn after it has a time.
        var g = Told()
        g.r.tasks = []
        g.it.started = Told.iso(0)
        g.r.attempts = [(31.0, 30.0), (81, 80)].map {
            ["at": .string(Told.iso($0.0)), "report": .string(Told.iso($0.1)), "outcome": .string("pass")]
        }
        g.it.state = .done
        g.it.finished = Told.iso(100)
        XCTAssertEqual(g.lines(500), [
            "done Worker finished its work 30m", "done Checks passed 1m", "failed You sent it back",
            "done Worker fixed it", "done Checks passed 1m", "wait Waited for you 19m", "done Accepted"])
        // Nothing but the state it's in.
        var n = Told()
        n.r.tasks = []
        XCTAssertEqual(n.lines(5), ["now Worker is working on it", "next Checks", "next Review"])
        XCTAssertEqual(n.tell(5)["headline"], .string("Working"))
        var none = QueueItem(id: "qnone")
        XCTAssertTrue(Queue.timeline(none, records: .init(), live: .init()).isEmpty)
        none.state = .ready
        XCTAssertTrue(Queue.timeline(none, records: .init(), live: .init()).isEmpty)
    }

    /// How long a turn ran tests: two at once count once, a wait for a slot not
    /// at all, and nothing is said when any of them isn't known.
    func test_timeline_keepsTheTimeTestsRan() {
        func tests(_ t: Told, _ i: Int = 0) -> Double? { t.steps(90)[i]["tests_ms"]?.doubleValue.map { $0 / 60_000 } }
        var t = Told()
        t.running(0)
        t.event(20, "tests", from: 5)
        t.event(22, "tests", from: 10)
        t.event(45, "tests", from: 40)
        t.report(50)
        t.reviewing(50.5)
        t.approved(52)
        XCTAssertEqual(t.lines(90).first, "done Worker finished its work 50m")
        XCTAssertEqual(tests(t), 22)
        XCTAssertEqual(Queue.stepProgress(t.steps(90)[0], now: [:]), "22m of it running tests")
        var waited = t
        waited.event(12, "waited", from: 6)
        XCTAssertEqual(tests(waited, 1), 16)
        var unknown = t
        unknown.event(48, "tests", from: 30)
        unknown.r.journal[unknown.r.journal.count - 1]["unknown"] = .bool(true)
        XCTAssertNil(tests(unknown))
        var brief = Told()
        brief.running(0)
        brief.event(5.9, "tests", from: 5)
        brief.report(50)
        XCTAssertNil(tests(brief), "under a minute")

        var none = Told()  // its agent never said
        none.running(0)
        XCTAssertNil(none.steps(5)[0]["doing"])
        none.report(50)
        XCTAssertNil(none.steps(51)[0]["tests_ms"])

        // Now: on the worker's own step, and not while its checks wait.
        var now = Told()
        now.running(0)
        now.live.doing = ["text": .string("Running tests"), "since": .string(Told.iso(4))]
        XCTAssertEqual(now.steps(10)[0]["worker"], .bool(true))
        XCTAssertEqual(now.steps(10)[0]["doing"], .object(now.live.doing))
        XCTAssertEqual(Queue.stepProgress(now.steps(10)[0], now: [:], at: Told.at(10)), "Running tests · 6m")
        now.live.ownWaitMs = Told.ms(8)
        XCTAssertEqual(now.steps(10)[1]["text"], .string("Waiting for a checks slot"))
        XCTAssertTrue(now.steps(10)[1]["doing"] == nil && now.steps(10)[1]["worker"] == nil)
    }

    /// Working, Running the checks, Being reviewed: whoever runs the checks, in
    /// a first turn and in a later round, and how far they are.
    func test_timeline_checksHaveTheirOwnWords() {
        let far: [String: JSONValue] = ["passed": .number(3), "failed": .number(1), "total": .number(5)]
        func step(_ t: Told, _ min: Double) -> [String: JSONValue] { t.steps(min).first { $0["state"] == .string("now") } ?? [:] }
        var t = Told()
        t.running(0)
        XCTAssertEqual(t.says(12), "Working · 12m")
        XCTAssertNil(t.now(12)["progress"])
        // Its worker's own: the words and the time are the run's, the step is
        // still its turn's.
        t.live.ownRunMs = Told.ms(12)
        t.live.progress = far
        XCTAssertEqual(t.says(16), "Working · running its checks · 4m (16m in all)")
        XCTAssertEqual(t.tell(16)["headline"], .string("Working · running its checks · 16m so far"))
        XCTAssertEqual(t.now(16)["progress"], .object(far))
        XCTAssertEqual(t.lines(16), ["now Worker is working on it", "next Checks", "next Review"])
        XCTAssertEqual(step(t, 16)["since"], .string(Told.iso(0)))
        XCTAssertEqual(step(t, 16)["doing"], .object(["text": .string("Running the checks"), "since": .string(Told.iso(12))]))
        // Not known how far: nothing said of it.
        t.live.progress = [:]
        XCTAssertNil(t.now(16)["progress"])
        // It ended: back to what they were, from when they were.
        t.live.ownRunMs = 0
        XCTAssertEqual(t.says(20), "Working · 20m")
        XCTAssertNil(step(t, 20)["doing"])

        // The queue's own.
        t.report(30)
        t.event(30, "checks_started")
        t.live.progress = far
        XCTAssertEqual(t.says(34), "Running the checks · 4m (34m in all)")
        XCTAssertEqual(t.now(34)["progress"], .object(far))
        XCTAssertTrue(step(t, 34)["doing"] == nil && step(t, 34)["worker"] == nil)
        t.live = QueueTimelineLive()
        t.reviewing(35)
        t.it.state = .review
        t.it.reviewStarted = Told.iso(35)
        XCTAssertEqual(t.says(37), "Being reviewed · 2m (37m in all)")

        // Round 2: what's being fixed, but for as long as its checks run.
        t.sentBack(40, "Not yet.")
        t.it.reviewStarted = ""
        XCTAssertEqual(t.says(72), "Fixing what the reviewer found · round 2 · 31m (1h 12m in all)")
        t.live.ownRunMs = Told.ms(72)
        XCTAssertEqual(t.says(76), "Working · running its checks · round 2 · 4m (1h 16m in all)")
        XCTAssertEqual(t.tell(76)["headline"], .string("Working · running its checks · round 2 · 1h 16m so far"))
        XCTAssertTrue(t.lines(76).contains("now Worker is fixing it"))
        t.live.ownRunMs = 0
        XCTAssertEqual(t.says(80), "Fixing what the reviewer found · round 2 · 39m (1h 20m in all)")
        t.report(81)
        XCTAssertEqual(t.says(85), "Running the checks · round 2 · 4m (1h 25m in all)")
    }

    func test_timeline_firstSentenceIsPlain() {
        XCTAssertEqual(Queue.firstSentence("## Why\n\n- **Enter** is `lost` when you type. It's in\na.cpp"), "Enter is lost when you type.")
        XCTAssertEqual(Queue.firstSentence("In src/a.cpp:12 a value, e.g. this one, goes\nmissing. Then more."),
                       "In src/a.cpp:12 a value, e.g. this one, goes missing.")
        XCTAssertEqual(Queue.firstSentence("```\ncode\n```\n[A link](http://x) breaks!"), "A link breaks!")
        XCTAssertEqual(Queue.firstSentence("No end\n\nNext"), "No end")
        XCTAssertLessThanOrEqual(Queue.firstSentence(String(repeating: "word ", count: 100)).count, 180)
        XCTAssertEqual(Queue.firstSentence(""), "")
    }

    /// Tests or a build its worker runs directly: the words and the time are
    /// the run's while it lasts, the step is still its turn's.
    func test_timeline_aWorkersOwnTestsAreOnItsRow() {
        var t = Told()
        t.running(0)
        t.live.doing = ["text": .string("Running tests"), "since": .string(Told.iso(12))]
        XCTAssertEqual(t.says(16), "Working · 16m", "not what changes too often")
        t.live.doingOnRow = true
        XCTAssertEqual(t.says(16), "Running tests · 4m (16m in all)")
        XCTAssertEqual(t.lines(16), ["now Worker is working on it", "next Checks", "next Review"])
        // Its own checks through Cortland beat them.
        t.live.ownRunMs = Told.ms(14)
        XCTAssertEqual(t.says(16), "Working · running its checks · 2m (16m in all)")
        t.live = QueueTimelineLive()
        XCTAssertEqual(t.says(20), "Working · 20m")
    }
}
