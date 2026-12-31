import CortlandCore
import CortlandDaemonProtocol
import Foundation
import XCTest

/// What the person is asked of an item in review that's theirs to decide
/// (cortland-linux's queue_tests, reviewAskSaysWhatToDo and those after it).
final class QueueReviewAskTests: XCTestCase {
    private typealias Object = [String: JSONValue]

    private static func json(_ o: [String: Any]) -> Object {
        (try? JSONDecoder().decode(Object.self, from: JSONSerialization.data(withJSONObject: o))) ?? [:]
    }

    private struct Case {
        let name: String, more: [String: String]
        var pictures = 0
        /// Empty: nothing is asked.
        var kind = "", headline = "", todo = "", said = "", why = ""
    }

    func test_reviewAskSaysWhatToDo() {
        let right = "Does this look right to you?", ok = "Is this OK to accept?"
        let look = "The work is finished and the reviewer approved it. Look at the pictures, then accept it or say what to change."
        let over = "The work is finished and the reviewer approved it. Look over the changes, then accept it or say what to change."
        let plain = "The work is finished. Look it over, then accept it or say what to change."
        let decide = "The work is finished, but the reviewer wants you to decide:"
        let removed = "Why you: it removes some of the project's automatic tests, so an agent can't accept it alone."
        func left(_ given: String, _ held: String = "") -> [String: String] {
            ["verdict": "needs_you", "verdict_text": "Its words.", "verdict_given": given, "verdict_held": held].filter { !$0.value.isEmpty }
        }
        let cases = [
            Case(name: "approved, pictures", more: ["verdict": "accept"], pictures: 4, kind: "approved", headline: right, todo: look),
            Case(name: "approved", more: ["verdict": "accept"], kind: "approved", headline: ok, todo: over),
            Case(name: "approved with follow-ups", more: ["verdict": "follow_ups"], kind: "approved", headline: ok, todo: over),
            Case(name: "tests removed, pictures", more: left("accept", "tests_removed"), pictures: 4, kind: "approved", headline: right, todo: look, why: removed),
            Case(name: "tests removed", more: left("follow_ups", "tests_removed"), kind: "approved", headline: ok, todo: over, why: removed),
            Case(name: "tests unchecked", more: left("accept", "tests_unchecked"), kind: "approved", headline: ok, todo: over,
                 why: "Why you: Cortland couldn't check whether it removes tests, so an agent can't accept it alone."),
            Case(name: "files changed", more: left("accept", "files_changed"), kind: "approved", headline: ok, todo: over,
                 why: "Why you: its files changed while it was being reviewed, so an agent can't accept it alone."),
            Case(name: "another checkout", more: left("accept", "other_checkout"), pictures: 1, kind: "approved", headline: right, todo: look,
                 why: "Why you: its folder was switched to another version of the code during the review, so an agent can't accept it alone."),
            Case(name: "left to you", more: left("needs_you"), kind: "asks", headline: ok, todo: decide, said: "Its words."),
            Case(name: "left to you, files changed", more: left("needs_you", "files_changed"), pictures: 2, kind: "asks", headline: right, todo: decide,
                 said: "Its words."),
            Case(name: "send back", more: ["verdict": "send_back", "verdict_text": "Fix it."], pictures: 4, kind: "send_back", headline: "Agent says send it back"),
            Case(name: "send back, files changed", more: left("send_back", "files_changed"), kind: "send_back", headline: "Agent says send it back"),
            Case(name: "no reviewer", more: [:], kind: "unreviewed", headline: ok, todo: plain),
            Case(name: "no checks, no reviewer", more: ["checks": "none"], pictures: 3, kind: "unreviewed", headline: right, todo: plain),
            Case(name: "its reviewer couldn't start", more: left("none"), kind: "unreviewed", headline: ok, todo: plain),
            Case(name: "from before", more: left(""), kind: "before", headline: ok, todo: plain),
            Case(name: "being reviewed", more: ["agent_review": "reviewing"]),
            Case(name: "its lead has it", more: ["verdict": "send_back", "lead_asked": "2026-12-27T10:00:00Z"]),
            Case(name: "checks failed", more: ["checks": "fail"]),
            Case(name: "stopped at its limit", more: ["checks": "", "timed_out": "2h"]),
            Case(name: "no report", more: ["checks": ""]),
            Case(name: "accepted", more: ["state": "done", "verdict": "accept"]),
        ]
        func str(_ o: Object, _ k: String) -> String { o[k]?.stringValue ?? "" }
        for c in cases {
            var item = Self.json(["id": "qone1", "state": "review", "checks": "pass", "review_round": 2])
            for (k, v) in c.more { item[k] = .string(v) }
            let ask = Queue.reviewAsk(item, reviews: [], pictures: c.pictures), asked = !ask.isEmpty
            XCTAssertEqual([str(ask, "kind"), str(ask, "headline"), str(ask, "todo"), str(ask, "said"), str(ask, "why")],
                           [c.kind, c.headline, c.todo, c.said, c.why], c.name)
            XCTAssertEqual(ask["pictures"]?.intValue ?? 0, c.kind.isEmpty || c.kind == "send_back" ? 0 : c.pictures, c.name)
            // Words nobody new to the queue would know.
            for k in ["headline", "todo", "why", "more"] {
                XCTAssertNil(str(ask, k).range(of: #"verdict|assertion|weaken|acted on|sign-?off|\bspec\b|the bar"#, options: [.regularExpression, .caseInsensitive]),
                             "\(c.name): \(str(ask, k))")
            }
            let kept = str(item, "verdict_text")
            XCTAssertEqual(str(ask, "full"), asked ? kept : "", c.name)
            XCTAssertEqual(str(ask, "more"), !asked || kept.isEmpty ? "" : c.kind == "unreviewed" ? "Read why no agent reviewed it" : "Read the full review", c.name)

            // The item's line, or its whole text once the reviews have this round's.
            if str(item, "verdict").isEmpty || !asked { continue }
            func entry(_ round: Int, _ text: String) -> JSONValue {
                .object(Self.json(["round": round, "verdict": str(item, "verdict"), "text": text, "said": "Its own."]))
            }
            let lead = JSONValue.object(Self.json(["round": 2, "by": "lead", "text": "The lead's."]))
            let whole = Queue.reviewAsk(item, reviews: [entry(1, "Old."), entry(2, "All.\n\nOf it."), lead], pictures: c.pictures)
            XCTAssertEqual(str(whole, "full"), "All.\n\nOf it.", c.name)
            XCTAssertEqual(str(whole, "said"), c.kind == "asks" ? "Its own." : "", c.name)
            XCTAssertEqual(str(Queue.reviewAsk(item, reviews: [entry(1, "Old.")], pictures: c.pictures), "full"), kept, c.name)
        }
    }

    /// The lead's note is kept cut short; the ask has all of it.
    func test_reviewAskHasTheLeadsWholeNote() {
        let text = (1...120).map { "Point \($0): the cache wasn't in the plan." }.joined(separator: "\n")
        let short = Queue.shortReason(text, max: Queue.leadNoteMax)
        XCTAssertNotEqual(short, text)
        let reviews = [JSONValue.object(Self.json(["round": 1, "by": "lead", "action": "lead_escalated", "text": text]))]
        // As it was cut, and as the item keeps it, on one line.
        for kept in [short, short.replacingOccurrences(of: "\n", with: " ")] {
            let item = Self.json(["state": "review", "checks": "pass", "verdict": "send_back", "lead_note": "The lead escalated: " + kept])
            XCTAssertEqual(Queue.reviewAsk(item, reviews: reviews, pictures: 0)["lead"]?.stringValue, "The lead escalated: " + text)
        }
        let other = Self.json(["state": "review", "checks": "pass", "verdict": "send_back", "lead_note": "Not asked the lead: its pane is closed"])
        XCTAssertEqual(Queue.reviewAsk(other, reviews: reviews, pictures: 0)["lead"], other["lead_note"])
    }

    /// Why a review didn't count is kept on the item, and goes with that review.
    func test_heldFieldsAreTheItems() throws {
        var it = try Queue.parseItem("---\ntitle: X\nstate: review\n---\nDo it.\n", id: "q7k2m").get()
        XCTAssertEqual(Queue.heldBecause(it, changed: false, files: []), "tests_unchecked")
        Queue.recordWeakened(&it, QueueWeakenedScan(head: "abc", found: ["3 fewer assertions in a.swift"], note: "too big"))
        XCTAssertEqual(Queue.heldBecause(it, changed: false, files: []), "tests_removed")
        XCTAssertEqual(Queue.heldBecause(it, changed: true, files: ["a.txt"]), "files_changed")
        XCTAssertEqual(Queue.heldBecause(it, changed: true, files: ["a.txt", QueueTreeSnap.otherCheckout]), "other_checkout")
        it.verdict = "needs_you"
        it.verdictGiven = "accept"
        it.verdictHeld = "tests_removed"
        let back = try Queue.parseItem(Queue.renderItem(it), id: it.id).get()
        XCTAssertEqual([back.verdictGiven, back.verdictHeld], ["accept", "tests_removed"])
        XCTAssertEqual(Queue.toJSON(back)["verdict_held"]?.stringValue, "tests_removed")
        for event in [QueueEvent.sendBack, .recheck, .retry] {
            var next = back
            XCTAssertTrue(Queue.apply(&next, event), "\(event)")
            XCTAssertEqual(next.verdictGiven + next.verdictHeld, "", "\(event)")
        }
    }

    /// The status under the title: how long it has waited for you, not the
    /// whole run's time.
    func test_aReviewWaitsForYou() {
        let now = Int64((ISO8601DateFormatter().date(from: "2026-12-30T12:00:00Z")!.timeIntervalSince1970) * 1000)
        var item = Self.json(["id": "qone1", "title": "One", "state": "review", "checks": "pass", "verdict": "accept",
                            "step": ["text": "Waiting for you to decide", "round": 2, "since": "2026-12-30T11:48:00Z", "began": "2026-12-30T09:00:00Z"]])
        func card() -> Object { QueuePanel.view(items: [.object(item)], stacks: [], nowMs: now)["needs"]?.arrayValue?.first?.objectValue ?? [:] }
        XCTAssertEqual(card()["headline"]?.stringValue, "Waiting for you · 12m")
        XCTAssertEqual(card()["ask"]?.objectValue?["kind"]?.stringValue, "approved", "an older cortlandd's says it too")
        item["ask"] = .object(Self.json(["kind": "asks", "headline": "cortlandd's"]))
        XCTAssertEqual(card()["ask"], item["ask"])
        item["step"] = nil
        XCTAssertEqual(card()["headline"]?.stringValue, "Waiting for you")
    }
}
