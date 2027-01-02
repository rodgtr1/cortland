import CortlandCore
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// A folded repository's rows, as cortland-linux's tests/queue_tests.cpp has
/// them, under the same names.
@MainActor
final class QueueFoldedRowsTests: XCTestCase {
    private typealias Object = [String: Any]

    private func folded(_ items: [Object], _ stacks: [Object] = []) -> (rows: [QueuePanel.FoldedRow], drafts: Int) {
        QueuePanel.foldedRows(view(items, stacks))
    }
    private func view(_ items: [Object], _ stacks: [Object] = []) -> QueuePanel.Object {
        QueuePanel.view(items: items.map { .object(QueuePanelModel.json($0)) }, stacks: stacks.map { .object(QueuePanelModel.json($0)) }, nowMs: 0)
    }

    /// Which of the five steps each state is at, for a loose item and for a
    /// stack's phase after an accepted one.
    func test_workStep_ofEachState() throws {
        let lead = "2026-12-30T10:00:00Z"
        let cases: [(name: String, says: Object, step: QueuePanel.WorkStep?, role: String, dot: String)] = [
            ("draft", ["state": "draft"], nil, "draft", "dashed"),
            ("ready", ["state": "ready"], nil, "waiting", "ring"),
            ("waiting", ["state": "ready", "waiting": "waits for qbase"], nil, "waiting", "ring"),
            ("running", ["state": "running"], .work, "running", "filled"),
            ("running its own checks", ["state": "running", "step": ["text": "Working · running its checks", "round": 1] as Object], .work, "running", "filled"),
            ("question", ["state": "blocked", "blocked_kind": "question"], .work, "blocked", "halo"),
            ("question with its lead", ["state": "blocked", "blocked_kind": "question", "lead_asked": lead], .work, "blocked", "halo"),
            ("usage limit", ["state": "blocked", "blocked_kind": "limit"], .work, "blocked", "halo"),
            ("checking", ["state": "checking"], .checks, "running", "filled"),
            ("agent's review", ["state": "review", "checks": "pass", "agent_review": "reviewing"], .review, "review", "filled"),
            // Its dot is the station's here, which Linux fills.
            ("verdict with its lead", ["state": "review", "checks": "pass", "verdict": "send_back", "lead_asked": lead], .review, "review", "halo"),
            ("your review", ["state": "review", "checks": "pass", "verdict": "accept"], .accept, "review", "halo"),
            ("your review, no reviewer", ["state": "review", "checks": "pass", "reason": "no agent review: its CLI is missing"],
             .accept, "review", "halo"),
            ("your review, no checks", ["state": "review", "checks": "none"], .accept, "review", "halo"),
            ("your review, checks failed", ["state": "review", "checks": "fail", "reason": "checks failed"], .accept, "review", "halo"),
            ("sent back", ["state": "running", "review_round": 2, "step": ["text": "Fixing what the reviewer found", "round": 3] as Object],
             .work, "running", "filled"),
            ("checks failed, at it again", ["state": "running", "checks": "fail", "auto_rounds": 1], .work, "running", "filled"),
            ("base changed", ["state": "stale", "checks": "pass", "reason": "base changed: qbase was retried or dropped"],
             .work, "stale", "halo"),
            ("time limit", ["state": "review", "timed_out": "3h", "reason": "timed out after 3h"], .work, "review", "halo"),
            ("its worker exited", ["state": "review", "reason": "worker exited without reporting"], .work, "review", "halo"),
        ]
        for c in cases {
            var says = c.says
            says["id"] = "qitem"
            says["title"] = "The item"
            XCTAssertEqual(QueuePanel.workStep(QueuePanelModel.json(says)), c.step, c.name)

            // Loose: a draft is only counted.
            let isDraft = c.name == "draft", open = view([says]), loose = QueuePanel.foldedRows(open)
            XCTAssertEqual(loose.drafts, isDraft ? 1 : 0, c.name)
            XCTAssertEqual(loose.rows.count, isDraft ? 0 : 1, c.name)
            if let r = loose.rows.first {
                XCTAssertEqual(r.id, "qitem")
                XCTAssertEqual(r.item, "qitem")
                XCTAssertEqual(r.step, c.step, c.name)
                XCTAssertEqual(r.role, c.role, c.name)
                XCTAssertEqual(r.dot, c.dot, c.name)
                XCTAssertEqual(r.status, open["loose"]?.arrayValue?.first?.objectValue?["status"]?.stringValue, "the station's own words")
                XCTAssertEqual(r.place, "")
            }

            // The second of three phases, the first accepted: a row, a draft too.
            says["stack"] = "sabcd"
            let track = view([["id": "qone1", "title": "One", "state": "done", "stack": "sabcd"], says,
                              ["id": "qthr1", "title": "Three", "state": "draft", "stack": "sabcd"]],
                             [["id": "sabcd", "title": "Search sort", "items": ["qone1", "qitem", "qthr1"]]])
            let (rows, drafts) = QueuePanel.foldedRows(track)
            XCTAssertEqual(drafts, 0, c.name)
            XCTAssertEqual(rows.count, 1, c.name)
            let r = try XCTUnwrap(rows.first)
            XCTAssertEqual(r.title, "Search sort")
            XCTAssertEqual(r.place, "2 of 3", c.name)
            XCTAssertEqual(r.item, "qitem", c.name)
            XCTAssertEqual(r.step, c.step, c.name)
            XCTAssertEqual(r.role, c.role, c.name)
            XCTAssertEqual(r.dot, c.dot, c.name)
            let stations = track["tracks"]?.arrayValue?.first?.objectValue?["stations"]?.arrayValue
            XCTAssertEqual(r.status, stations?[1].objectValue?["status"]?.stringValue, c.name)
        }
    }

    /// Accepted work is at PR: ready for one, with one open, waiting for its
    /// base's, or held by an open fix. Merged or dismissed, it's gone.
    func test_foldedRows_acceptedWork() throws {
        for loose in [true, false] {
            let id = loose ? "qdone" : "sdone"
            var it: Object = ["id": "qdone", "title": "Rate limits", "state": "done", "checks": "pass"]
            if !loose { it["stack"] = id }
            var integ: Object = ["unit": id, "kind": loose ? "loose" : "stack", "title": "Rate limits", "status": "not_published",
                                 "next_action": "open_pr", "accepted": ["commit": "f00dfeed"], "base": ["onto": "main"]]
            var ready: Object = ["branch": "queue/qdone", "base": "main", "exists": true, "phases": [["id": "qdone", "label": "Rate limits"]]]
            func rows() -> [QueuePanel.FoldedRow] {
                folded([it], [["id": id, "title": "Rate limits", "items": ["qdone"], "loose": loose,
                               "integration": integ, "ready": ready]]).rows
            }
            XCTAssertEqual(rows().count, 1)
            var r = try XCTUnwrap(rows().first)
            XCTAssertEqual([r.id, r.title, r.dot, r.status], [id, "Rate limits", "halo", loose ? "Ready for PR" : "Stack ready"])
            XCTAssertEqual(r.step, .pr)

            let unpublished = integ
            integ["status"] = "published"
            integ["next_action"] = "none"
            integ["pr"] = ["url": "https://example.invalid/pull/9", "number": 9, "state": "OPEN"]
            XCTAssertEqual(rows().count, 1)
            r = try XCTUnwrap(rows().first)
            XCTAssertEqual([r.role, r.dot, r.status], ["done", "filled", "PR #9 open"])
            XCTAssertEqual(r.step, .pr)

            integ["status"] = "merged"
            XCTAssertTrue(rows().isEmpty)
            integ = unpublished
            ready["dismissed"] = true
            XCTAssertTrue(rows().isEmpty)
        }
        // It waits for its base's PR: under Loose items, accepted.
        let waits = folded([["id": "qwait", "title": "Rate limits", "state": "done"]], [[
            "id": "qwait", "title": "Rate limits", "items": ["qwait"], "loose": true, "ready": ["base": "", "phases": [["id": "qwait"]]],
            "integration": ["status": "waiting", "next_action": "wait", "base": ["waits": "Waits for PR #8"]],
        ]]).rows
        XCTAssertEqual(waits.map(\.step), [.pr])
        XCTAssertEqual(waits.first?.status, "Accepted · waits for PR #8")
        // Accepted, with a fix still open under it.
        let fixed = folded([["id": "qdone", "title": "Rate limits", "state": "done"],
                            ["id": "qfix1", "title": "Fix", "state": "running", "fix_of": "qdone"]]).rows
        XCTAssertEqual(fixed.map(\.step), [.pr])
        XCTAssertEqual(fixed.first?.fixes, "1 fix open")
        // The same for a stack that has a card for its PR: the card's words.
        let held = folded([["id": "qdone", "title": "One", "state": "done", "stack": "sdone"],
                           ["id": "qfix1", "title": "Fix", "state": "draft", "fix_of": "qdone", "stack": "sdone"]],
                          [["id": "sdone", "title": "Limits", "items": ["qdone", "qfix1"],
                            "held": ["phases": [["id": "qdone"]], "open_fixes": 1, "fixes": [["id": "qfix1", "pending": true]]]]])
        XCTAssertEqual(held.rows.map(\.status), ["Stack not ready"])
        XCTAssertEqual(held.rows.first?.step, .pr)
        XCTAssertEqual(held.rows.first?.item, "qdone")
        XCTAssertEqual(held.drafts, 0)
    }

    /// The phase a stack is at: the first that waits for you, else the first
    /// open. A stack of nothing but drafts is one draft.
    func test_foldedRows_stacksAndDrafts() {
        func stack(_ states: String..., more: [Int: Object] = [:]) -> (rows: [QueuePanel.FoldedRow], drafts: Int) {
            let ids = ["qaaaa", "qbbbb", "qcccc"]
            return folded(zip(ids, states).enumerated().map { i, it in
                (more[i] ?? [:]).merging(["id": it.0, "title": it.0, "state": it.1, "stack": "sabcd"]) { $1 }
            }, [["id": "sabcd", "title": "S", "items": ["qaaaa", "qbbbb", "qcccc"]]])
        }
        XCTAssertEqual(stack("done", "running", "ready").rows.map(\.place), ["2 of 3"])
        XCTAssertEqual(stack("running", "blocked", "ready").rows.map(\.place), ["2 of 3"])
        XCTAssertEqual(stack("ready", "draft", "draft").rows.map(\.place), ["1 of 3"])
        // One that's with its reviewer doesn't wait for you: a question after it does.
        let reviewing: [Int: Object] = [0: ["agent_review": "reviewing", "checks": "pass"]]
        XCTAssertEqual(stack("review", "blocked", "ready", more: reviewing).rows.map(\.place), ["2 of 3"])
        XCTAssertEqual(stack("review", "ready", "ready", more: reviewing).rows.map(\.place), ["1 of 3"])
        XCTAssertTrue(stack("draft", "draft", "draft").rows.isEmpty)
        XCTAssertEqual(stack("draft", "draft", "draft").drafts, 1)
        XCTAssertTrue(stack("done", "done", "done").rows.isEmpty)
        // A draft with a fix at work isn't only a draft.
        let fixed = folded([["id": "qdraf", "state": "draft"], ["id": "qfix1", "state": "running", "fix_of": "qdraf"]])
        XCTAssertEqual(fixed.rows.count, 1)
        XCTAssertEqual(fixed.drafts, 0)
    }

    func test_foldedRows_fixesInOneLine() {
        func line(_ fixes: Object...) -> String? {
            folded([["id": "qmain", "title": "Main", "state": "running"]] + fixes.enumerated().map { i, f in
                f.merging(["id": "qfix\(i)", "title": "Fix", "fix_of": "qmain"]) { $1 }
            }).rows.first?.fixes
        }
        XCTAssertEqual(line(), "")
        XCTAssertEqual(line(["state": "running"]), "1 fix open")
        XCTAssertEqual(line(["state": "running"], ["state": "draft"], ["state": "blocked"]), "3 fixes open · 1 needs you")
        XCTAssertEqual(line(["state": "blocked"]), "1 fix needs you")
        XCTAssertEqual(line(["state": "blocked", "lead_asked": "2026-12-30T10:00:00Z"]), "1 fix open")
        XCTAssertEqual(line(["state": "done"], ["state": "done"]), "2 fixes done")
    }

    func test_foldStore_keepsEachRepository() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-folds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("state/queue-folded.json")
        XCTAssertEqual(QueueFoldStore.load(from: file), [])
        QueueFoldStore.set(["/a", "/b"], folded: true, in: file)
        QueueFoldStore.set(["/c"], folded: true, in: file)
        QueueFoldStore.set(["/a"], folded: false, in: file)
        XCTAssertEqual(QueueFoldStore.load(from: file), ["/b", "/c"])
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(QueueFoldStore.load(from: file), [])
        QueueFoldStore.set(["/a"], folded: true, in: file)
        XCTAssertEqual(QueueFoldStore.load(from: file), ["/a"])
        XCTAssertEqual(QueueFoldStore.defaultFileURL.deletingLastPathComponent(), SessionStore.defaultFileURL.deletingLastPathComponent())
        XCTAssertEqual(QueueFoldStore.defaultFileURL.lastPathComponent, "queue-folded.json")
    }
}
