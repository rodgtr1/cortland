import CortlandCore
import CortlandDaemonProtocol
import XCTest

/// How an item's work was verified, as cortlandd says it (cortland-linux's
/// queue_tests, verificationSaysWhoDidWhat and those after it): the same
/// inputs and the same texts.
final class QueueVerificationTests: XCTestCase {
    private typealias Object = [String: JSONValue]

    private struct Case {
        let name: String, item: Object, last: Object, mode: String, summary: String, exceptions: [String]
        let groups: [String]  // "by|mark|text|links", and "|file" for a line with one
        init(_ name: String, _ item: Object, _ last: Object, _ mode: String, _ summary: String, _ exceptions: [String], _ groups: [String]) {
            (self.name, self.item, self.last, self.mode) = (name, item, last, mode)
            (self.summary, self.exceptions, self.groups) = (summary, exceptions, groups)
        }
    }

    private static let head = "5fb73d5c0a1b2c3d4e5f60718293a4b5c6d7e8f9"

    private var cases: [Case] {
        let head = Self.head
        func attempt(_ outcome: String, _ passed: Int, _ failed: Int = 0) -> Object {
            let checks = (0..<(passed + failed)).map { JSONValue.object(["name": .string("c"), "state": .string($0 < passed ? "passed" : "failed")]) }
            return ["outcome": .string(outcome), "checks": .array(checks), "evidence": .object(["revision": .string(head)])]
        }
        let five = attempt("pass", 5)
        let cleared: Object = ["status": .string("pass"), "headline": .string("Checks pass"), "cleared": .bool(true), "current": .bool(true)]
        let files = ["a.txt", "b.txt"].map { JSONValue.object(["name": .string($0), "kind": .string("file")]) }
        let review: Object = ["round": .number(1), "verdict": .string("accept"), "label": .string("approved"), "text": .string("Fine.")]
        let approved: Object = [
            "state": .string("review"), "checks": .string("pass"), "checks_explain": .object(cleared), "verdict": .string("accept"),
            "review_model": .string("gemini-4-neon-medium"), "review_round": .number(1), "review_head": .string(head),
            "reviews": .array([.object(review)]), "report": .string("Done."), "evidence": .array(files),
        ]
        func with(_ more: Object, _ without: [String] = []) -> Object {
            approved.filter { !without.contains($0.key) }.merging(more) { $1 }
        }
        let noReview = ["verdict", "review_model", "review_round", "review_head", "reviews"]
        let ran = "cortland|ok|5 checks passed|checks", said = "reviewer|ok|gemini-4-neon-medium approved 5fb73d5|review"
        let gave = "worker|note|2 files, and its report|evidence,report"
        // What they say they ran: lines of their own, never marked as checked.
        func claim(_ what: String, _ result: String, _ file: String? = nil) -> JSONValue {
            var c: Object = ["what": .string(what), "result": .string(result)]
            if let file { c["file"] = .string(file) }
            return .object(c)
        }
        let workerSays: Object = ["claims": .array([claim("bin/test daemon", "674 passed", "a.txt"), claim("<b>x</b>", "ok", "gone.txt")]),
                                  "not_shown": .array([.string("never seen failing")])]
        func reviewed(_ round: Int, _ verdict: String, _ what: String) -> JSONValue {
            .object(["round": .number(Double(round)), "verdict": .string(verdict), "label": .string("approved"), "by": .string("t.2 reviewer"),
                     "claims": .array([claim(what, "ok")]), "not_shown": .array([.string(what)])])
        }
        // Checks that had nothing to run still passed; the closed line is as long.
        func unchanged(_ n: Int) -> Object {
            var a = five
            a["checks"] = .array((five["checks"]?.arrayValue ?? []).enumerated().map { i, c in
                i < n ? .object((c.objectValue ?? [:]).merging(["unchanged": .bool(true)]) { $1 }) : c
            })
            return a
        }
        let round2 = "reviewer|ok|gemini-4-neon-medium approved 5fb73d5, round 2|review"
        let all = [ran, said, gave], whole = "5 checks passed · reviewed by Neon · 2 files"
        return [
            Case("passed and approved", approved, five, "suggest", whole, [], all),
            Case("checks failed", with(["checks": .string("fail"), "checks_explain": .object([
                "status": .string("fail"), "headline": .string("1 new failure against the base"), "cleared": .bool(false)])], noReview),
                 attempt("fail", 4, 1), "suggest", "2 files", ["1 new failure against the base"],
                 ["cortland|bad|1 of 5 checks didn't pass|checks", gave]),
            Case("a pass that isn't cleared", with(["checks_explain": .object([
                "status": .string("pass"), "headline": .string("Checks passed on an earlier commit"), "cleared": .bool(false), "current": .bool(false)])]),
                 five, "suggest", "reviewed by Neon · 2 files", ["Checks passed on an earlier commit"],
                 ["cortland|note|5 checks passed on 5fb73d5|checks", said, gave]),
            Case("no checks in the repo", with(["checks": .string("none")], ["checks_explain"]), [:], "suggest", "reviewed by Neon · 2 files",
                 ["No checks in this repo"], [said, gave]),
            Case("no reviewer, though one was due", with([:], noReview), five, "suggest", "5 checks passed · 2 files",
                 ["Not reviewed by an agent"], [ran, gave]),
            Case("no reviewer, reviews off", with([:], noReview), five, "off", "5 checks passed · 2 files", [], [ran, gave]),
            Case("no reviewer, and why", with(["reason": .string("no agent review: review_by changed since it started")], noReview), five, "suggest",
                 "5 checks passed · 2 files", ["No agent review: review_by changed since it started"], [ran, gave]),
            Case("a review still running", with(["agent_review": .string("reviewing")], ["verdict", "reviews"]), five, "suggest",
                 "5 checks passed · Neon reviewing\u{2026} · 2 files", [], [ran, "reviewer|note|gemini-4-neon-medium reviewing\u{2026}|", gave]),
            Case("send back", with(["verdict": .string("send_back"), "review_round": .number(2)]), five, "suggest", whole, [],
                 [ran, "reviewer|bad|gemini-4-neon-medium says send 5fb73d5 back, round 2|review", gave]),
            Case("needs you", with(["verdict": .string("needs_you")]), five, "suggest", "5 checks passed · 2 files", [],
                 [ran, "reviewer|ask|gemini-4-neon-medium left 5fb73d5 to you|review", gave]),
            Case("the reviewer couldn't start, then accepted",
                 with(["state": .string("done"), "accepted_by": .string("you"), "verdict": .string("needs_you")], ["review_model"]), five, "suggest",
                 "5 checks passed · 2 files", ["Not reviewed by an agent"], [ran, "reviewer|ask|No agent reviewed it: it's yours|review", gave]),
            Case("weakened tests", with(["weakened_text": .string("Weakened tests: test skipped in a.ts:5")]), five, "suggest", whole,
                 ["Weakened tests: test skipped in a.ts:5"], all),
            Case("commits accepted after the review",
                 with(["state": .string("done"), "accepted_by": .string("you"), "reviewed_commit": .string(head)]), five, "suggest", whole,
                 ["Commits since 5fb73d5 are from a fix, not reviewed"], all),
            Case("uncommitted changes",
                 with(["uncommitted": .array([.string("a.txt"), .string("b.txt")]), "worktree_note": .string(Queue.uncommittedNote)]), five, "suggest",
                 whole, ["Uncommitted, so not on the branch: a.txt, b.txt"], all),
            Case("sent back, at work again",
                 with(["state": .string("running")], ["checks", "checks_explain", "verdict", "review_model", "review_round", "review_head"]), [:],
                 "suggest", "2 files", [], ["reviewer|note|Review 1 · approved|review", gave]),
            // None of the newer fields: only what it says, and no guess.
            Case("an older item", ["state": .string("done"), "checks": .string("pass"), "report": .string("Done.")], [:], "suggest", "Checks passed", [],
                 ["cortland|ok|Checks passed|checks", "worker|note|Its report|report"]),
            Case("both say what they ran",
                 with(["report_claims": .object(workerSays), "reviews": .array([reviewed(1, "accept", "one test")])]), five, "suggest", whole, [],
                 [ran, said, "reviewer|note|one test: ok|", gave, "worker|note|bin/test daemon: 674 passed||a.txt", "worker|note|<b>x</b>: ok|",
                  "not_shown|note|Worker: never seen failing|", "not_shown|note|Reviewer: one test|"]),
            // An earlier round's never count, nor what the lead's entry might hold.
            Case("an earlier review's list", with(["review_round": .number(2), "reviews": .array([reviewed(1, "send_back", "old")])]), five, "suggest",
                 whole, [], [ran, round2, gave]),
            Case("the current one's, after the lead's word on it",
                 with(["review_round": .number(2), "reviews": .array([
                     reviewed(1, "send_back", "old"), reviewed(2, "accept", "new"),
                     .object(["round": .number(2), "verdict": .string(""), "by": .string("lead")])])]), five, "suggest", whole, [],
                 [ran, round2, "reviewer|note|new: ok|", gave, "not_shown|note|Reviewer: new|"]),
            Case("sent back: its review's list is over",
                 with(["state": .string("running"), "reviews": .array([reviewed(1, "send_back", "old")])],
                      ["checks", "checks_explain", "verdict", "review_model", "review_round", "review_head"]), [:], "suggest", "2 files", [],
                 ["reviewer|note|Review 1 · approved|review", gave]),
            Case("1 of 5 checks unchanged", approved, unchanged(1), "suggest", whole, [],
                 ["cortland|ok|5 checks passed, 1 unchanged since last pass|checks", said, gave]),
            Case("4 of 5 checks unchanged", approved, unchanged(4), "suggest", whole, [],
                 ["cortland|ok|5 checks passed, 4 unchanged since last pass|checks", said, gave]),
            Case("5 of 5 checks unchanged", approved, unchanged(5), "suggest", whole, [],
                 ["cortland|ok|5 checks passed, 5 unchanged since last pass|checks", said, gave]),
            Case("not started", ["state": .string("draft")], [:], "suggest", "", [], []),
        ]
    }

    private func texts(_ v: JSONValue?) -> [String]? { v?.arrayValue?.compactMap(\.stringValue) }

    func test_verificationSaysWhoDidWhat() {
        XCTAssertEqual(cases.count, 24)
        for c in cases {
            let v = Queue.verification(c.item, last: c.last, reviewMode: c.mode, whole: true)
            XCTAssertEqual(v["summary"]?.stringValue, c.summary, c.name)
            XCTAssertEqual(texts(v["exceptions"]), c.exceptions, c.name)
            let groups = (v["groups"]?.arrayValue ?? []).compactMap(\.objectValue).flatMap { g in
                (g["lines"]?.arrayValue ?? []).compactMap(\.objectValue).map { l in
                    [g["by"]?.stringValue ?? "", l["mark"]?.stringValue ?? "", l["text"]?.stringValue ?? "",
                     (texts(l["open"]) ?? []).joined(separator: ",")].joined(separator: "|") + (l["file"]?.stringValue.map { "|" + $0 } ?? "")
                }
            }
            XCTAssertEqual(groups, c.groups, c.name)
            // The list's: the same, without what only the evidence folder knows.
            let listed = c.item.filter { !["report", "evidence", "reviews", "report_claims"].contains($0.key) }
            let l = Queue.verification(listed, last: c.last, reviewMode: c.mode, whole: false)
            XCTAssertEqual(l.keys.sorted(), ["exceptions", "summary"], c.name)
            XCTAssertEqual(l["exceptions"], v["exceptions"], c.name)
            XCTAssertEqual(l["summary"]?.stringValue,
                           c.summary.replacingOccurrences(of: " · 2 files", with: "").replacingOccurrences(of: "2 files", with: ""), c.name)
        }
        // A worktree left with changes, also with its filters after the note.
        for note in [Queue.uncommittedNote, Queue.uncommittedNote + ". Its filters: lfs"] {
            let v = Queue.verification(["state": .string("done"), "worktree_note": .string(note)], last: [:], reviewMode: "", whole: false)
            XCTAssertEqual(texts(v["exceptions"]), ["Uncommitted changes left in its worktree"], note)
        }
    }

    func test_modelNameIsItsShortOne() {
        for (model, name) in [("gemini-4-neon-medium", "Neon"), ("claude-opus-5-5", "Opus"), ("opus", "Opus"), ("codex", "Codex"),
                              ("gpt-6", "gpt-6"), ("", "")] {
            XCTAssertEqual(Queue.modelName(model), name, model)
        }
    }

    /// A stack's phases have their exceptions; one every phase has is said
    /// once, of the stack.
    func test_stackPhasesHaveTheirExceptions() {
        var items = ["qaaaa", "qbbbb"].map { id -> QueueItem in
            var it = QueueItem(id: id)
            it.title = "Phase 1: x"
            it.state = .done
            it.checks = "none"
            it.acceptedBy = "you"
            it.verdict = "accept"
            return it
        }
        items[1].reviewedCommit = Self.head
        var r = QueueStackReady()
        r.phases = ["qaaaa", "qbbbb"]
        func phase(_ j: Object, _ n: Int) -> [String]? { texts(j["phases"]?.arrayValue?[n].objectValue?["exceptions"]) }
        var j = Queue.stackReadyJSON(r, items: items, reviewMode: "suggest")
        XCTAssertEqual(texts(j["exceptions"]), ["No checks in this repo"])
        XCTAssertNil(phase(j, 0))
        XCTAssertEqual(phase(j, 1), ["Commits since 5fb73d5 are from a fix, not reviewed"])
        // A review that was due: as the item says, else the repository.
        items[0].checks = "pass"
        items[1].checks = "pass"
        items[0].verdict = ""
        XCTAssertEqual(phase(Queue.stackReadyJSON(r, items: items, reviewMode: "suggest"), 0), ["Not reviewed by an agent"])
        XCTAssertNil(phase(Queue.stackReadyJSON(r, items: items, reviewMode: "off"), 0))
        XCTAssertNil(phase(Queue.stackReadyJSON(r, items: items), 0))
        // Alone, its own.
        r.phases = ["qbbbb"]
        items[1].checks = "none"
        j = Queue.stackReadyJSON(r, items: items, reviewMode: "suggest")
        XCTAssertNil(j["exceptions"])
        XCTAssertEqual(phase(j, 0)?.count, 2)
    }
}
