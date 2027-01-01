import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland
@testable import CortlandCore

/// A fix's commits on a pull request's branch: how the queue keeps them, the
/// next step and the card, Fix with an agent included. Starting one, and accepting what it commits, are in
/// QueuePublishDaemonTests.
@MainActor
final class QueueStartFixTests: XCTestCase {
    private let accepted = String(repeating: "a", count: 40), tip = String(repeating: "b", count: 40)

    private func item() -> QueueItem {
        var it = QueueItem(id: "q2222")
        it.title = "Parse the header"
        it.state = .done
        it.branch = "queue/q2222"
        it.acceptedCommit = accepted
        it.fixStarted = "2026-12-21T10:00:00Z"
        it.prUrl = "https://github.com/o/r/pull/7"
        it.prBranch = it.branch
        it.publishedCommit = accepted
        return it
    }

    private func view(remote: String, commits: Int = 1, contains: Bool? = true, checked: Bool = true) throws -> [String: JSONValue] {
        let it = item()
        let u = try XCTUnwrap(Queue.looseUnit(it, items: [it], defaultBranch: "main"))
        var f = QueueIntegrationFacts()
        f.defaultBranch = "main"
        f.onto.onto = "main"
        f.now = 1_000_000
        (f.pr.asked, f.pr.at, f.pr.url, f.pr.number) = (checked, f.now, it.prUrl, 7)
        (f.heads.asked, f.heads.at) = (checked, f.now)
        f.pr.ok = true
        f.pr.state = "OPEN"
        f.pr.headRefName = it.branch
        f.pr.headRefOid = remote
        f.pr.baseRefName = "main"
        f.heads.ok = true
        f.heads.heads = [it.branch: remote]
        f.contains = { a, b in a == b ? true : contains }
        (f.fixTip, f.fixCommits) = (tip, commits)
        if commits == 0 { f.contains = { a, b in a == b || a == remote } }  // origin's is an ancestor of what's accepted
        return Queue.integration(u, items: [it], facts: f)
    }

    func testTheItemKeepsItsFixUntilItsRetried() throws {
        var it = item()
        Queue.acceptFix(&it, tip: tip)
        let dir = NSTemporaryDirectory() + "cortland-startfix-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        guard case .success = Queue.saveItem(dir, it), case .success(let read) = Queue.loadItem(dir, it.id) else {
            return XCTFail("couldn't save it and read it again")
        }
        XCTAssertEqual([read.fixStarted, read.reviewedCommit, read.acceptedCommit], [it.fixStarted, accepted, tip])
        it.state = .review
        XCTAssertTrue(Queue.apply(&it, .retry))
        XCTAssertEqual([it.fixStarted, it.reviewedCommit], ["", ""])
    }

    func testTheNextStepIsUpdatePrWithTheTipShown() throws {
        for (n, says) in [(1, "1 new commit from your fix"), (3, "3 new commits from your fix")] {
            let next = QueueNext.nextStep(try view(remote: accepted, commits: n), gh: true)
            XCTAssertEqual(next["headline"]?.stringValue, says)
            XCTAssertEqual(next["action"]?.stringValue, "push_to_pr")
            XCTAssertEqual(next["expect_commit"]?.stringValue, tip)
        }
        // Pushed, but not recorded (Cortland stopped in between): still offered.
        XCTAssertEqual(try view(remote: tip)["status"]?.stringValue, "fix_commits")
        // Not asked lately: the commits are said all the same, with no Refresh.
        let unasked = QueueNext.nextStep(try view(remote: accepted, checked: false), gh: true)
        XCTAssertEqual(unasked["headline"]?.stringValue, "1 new commit from your fix")
        XCTAssertEqual(unasked["action"]?.stringValue, "push_to_pr")
        // Origin's branch has commits the fix lacks, or ones not known here.
        let other = String(repeating: "c", count: 40)
        XCTAssertEqual(try view(remote: other, contains: false)["status"]?.stringValue, "diverged")
        XCTAssertEqual(try view(remote: other, contains: nil)["status"]?.stringValue, "unknown")
    }

    func testOnlyAFixsBriefStartsAFix() {
        func brief(ci: Bool) -> String {
            Queue.fixBrief(unit: "q2222", title: "T", prUrl: "", branch: "b", commit: accepted, target: "main", targetCommit: tip,
                           files: ["a.txt"], failed: [], hasCI: ci, hasChecks: true)
        }
        XCTAssertTrue(Queue.startsFix(["claude", brief(ci: true)]))
        XCTAssertTrue(Queue.startsFix(["claude", brief(ci: true)], unit: "q2222"))
        XCTAssertFalse(Queue.startsFix(["claude", brief(ci: true)], unit: "q3333"))
        XCTAssertFalse(Queue.startsFix(["claude", "Fix the header with me: it's wrong"]))
        XCTAssertTrue(brief(ci: true).contains("run only the tests that matter"))
        XCTAssertTrue(brief(ci: false).contains("cortland-ctl verify --wait"))
    }

    /// As the phone starts one: `new_tab`'s `exec`, with the brief in quotes.
    func testACommandLineWithAFixsBriefStartsAFix() {
        func line(_ line: String) -> [String] { ["/bin/sh", "-c", line] }
        let fix = "cd '/r/w' && exec 'claude' '--model' 'opus' 'Fix q2222 with me: \"It'\\''s \"T\"\".\n\nMore.'"
        XCTAssertTrue(Queue.startsFix(line(fix)))
        XCTAssertTrue(Queue.startsFix(line(fix), unit: "q2222"))
        XCTAssertFalse(Queue.startsFix(line(fix), unit: "q3333"), "another unit's")
        for other in ["grep -rn Fix q2222 with me: .", "echo \"Fix q2222 with me: it\"", "claude 'See Fix q2222 with me: it'",
                      "claude 'Fix the header with me: it'", "claude 'Fix q1111 with me: it'"] {
            XCTAssertFalse(Queue.startsFix(line(other)), other)
            XCTAssertFalse(Queue.startsFix(line(other), unit: "q2222"), other)
        }
        // No other way to run it.
        for argv in [["/bin/zsh", "-c", fix], ["/bin/sh", "-lc", fix], ["/bin/sh", "-c", fix, "x"], [fix]] {
            XCTAssertFalse(Queue.startsFix(argv), argv[0])
        }
    }

    /// The card, in the sidebar and the full tab, each saved as a PNG in the temporary folder.
    func testTheCardSaysSoAndUpdatePrSendsTheTip() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-startfix")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for wide in [false, true] {
            var asked: [[String: Any]] = []
            let vc = try panel(try view(remote: accepted), wide: wide) { asked.append($0) }
            let labels = SidebarPanelFixtures.all(vc.view, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertTrue(labels.contains { $0.stringValue.contains("1 new commit from your fix") }, "\(labels.map(\.stringValue))")
            let update = try XCTUnwrap(SidebarPanelFixtures.all(vc.view, NSButton.self).first { $0.title == "Update PR" })
            try save(vc.view, to: folder.appendingPathComponent("fix-commits-\(wide ? "tab" : "sidebar").png"))
            update.performClick(nil)
            let sent = try XCTUnwrap(asked.first { $0["action"] as? String == "queue_stack_pr" })
            XCTAssertEqual(sent["expect_commit"] as? String, tip)
            // Accepted: its details say what nobody reviewed.
            vc.openDrawer("q2222")
            vc.view.layoutSubtreeIfNeeded()
            let details = SidebarPanelFixtures.all(vc.view, NSTextField.self).map(\.stringValue)
            XCTAssertTrue(details.contains("Commits since aaaaaaa are from a fix, not reviewed"), "\(details)")
            try save(vc.view, to: folder.appendingPathComponent("fix-accepted-details-\(wide ? "tab" : "sidebar").png"))
        }
    }

    // MARK: - Fix with an agent

    /// A PR with everything accepted, in conflict with main or with a failed check.
    private func broken(conflict: Bool, fixPane: String = "") throws -> [String: JSONValue] {
        var v = try view(remote: accepted, commits: 0)
        if conflict {
            var c = QueueCandidateFacts()
            (c.branch, c.head, c.branchTip) = ("queue/q2222", accepted, accepted)
            (c.targetBranch, c.target, c.targetHere) = ("main", String(repeating: "d", count: 40), true)
            c.trial.ok = true
            c.trial.files = [.object(["path": .string("a.txt"), "why": .string("both changed the same lines")])]
            v["candidate"] = .object(Queue.candidateView(c))
        } else {
            var pr = v["pr"]?.objectValue ?? [:]
            pr["head"] = .string(accepted)
            pr["ci"] = .object(["state": .string("fail"), "checks": .array([
                .object(["name": .string("build-and-test"), "state": .string("fail"), "summary": .string("failed")])])])
            v["pr"] = .object(pr)
        }
        if !fixPane.isEmpty { v["fix_pane"] = .string(fixPane) }
        return v
    }

    func testTheNextStepIsFixWithAnAgentThenItsPane() throws {
        for (conflict, headline) in [(true, "Conflict with main · 1 file"), (false, "CI failed · build-and-test")] {
            var next = QueueNext.nextStep(try broken(conflict: conflict))
            XCTAssertEqual(next["headline"]?.stringValue, headline)
            XCTAssertEqual(next["action"]?.stringValue, "start_fix")
            XCTAssertEqual(next["label"]?.stringValue, "Fix with an agent")
            XCTAssertEqual(next["enabled"]?.boolValue, true)
            // Only GitHub's checks need gh.
            XCTAssertEqual(QueueNext.nextStep(try broken(conflict: conflict), gh: false)["enabled"]?.boolValue, conflict)
            let open = try broken(conflict: conflict, fixPane: "p1")
            next = QueueNext.nextStep(open)
            XCTAssertEqual(next["headline"]?.stringValue, headline)
            XCTAssertEqual(next["action"]?.stringValue, "go_to_agent")
            XCTAssertEqual(next["label"]?.stringValue, "Go to agent")
            XCTAssertEqual(next["pane"]?.stringValue, "p1")
            XCTAssertTrue(QueueNext.integrationText(open).contains("Next:      Go to agent, from its card"))
        }
        // Before there's a PR, the card says the conflict too.
        var v = try broken(conflict: true)
        (v["status"], v["next_action"], v["pr"]) = (.string("not_published"), .string("open_pr"), nil)
        XCTAssertEqual(QueueNext.nextStep(v)["headline"]?.stringValue, "Conflict with main · 1 file")
        XCTAssertEqual(QueueNext.nextStep(v)["action"]?.stringValue, "start_fix")
        // Commits ready win over its open pane.
        var ready = try view(remote: accepted)
        ready["fix_pane"] = .string("p1")
        XCTAssertEqual(QueueNext.nextStep(ready)["label"]?.stringValue, "Update PR")
    }

    /// Each line under what's to fix and with commits to accept, and none when
    /// nothing needs fixing.
    func test_nextStepSaysWhatAFixsAgentIsDoing() throws {
        let at = "2026-12-29T10:00:00.000Z"
        func working(_ text: String) -> JSONValue { .object(["state": .string("working"), "text": .string(text), "since": .string(at)]) }
        let asked: JSONValue = .object(["state": .string("waiting"), "since": .string(at)])
        let ended: JSONValue = .object(["state": .string("waiting"), "since": .string(at), "ended": .bool(true)])
        let unknown: JSONValue = .object(["state": .string("unknown")])
        let open = "An agent is open on this fix", waits = "The fix's agent is waiting for you"
        func line(_ v: [String: JSONValue], _ agent: JSONValue?) -> [String]? {
            var v = v
            v["fix_agent"] = agent
            guard let o = QueueNext.nextStep(v)["agent"]?.objectValue else { return nil }
            return ["text", "tone", "since"].map { o[$0]?.stringValue ?? "" }
        }
        for conflict in [true, false] {
            let v = try broken(conflict: conflict, fixPane: "p1")
            for text in ["Working", "Running tests", "Running the checks", "Waiting for a checks slot"] {
                XCTAssertEqual(line(v, working(text)), ["An agent is fixing it · \(text)", "run", at])
            }
            XCTAssertEqual(line(v, asked), [waits, "needs", at])
            XCTAssertEqual(line(v, ended), [waits, "needs", at])
            XCTAssertEqual(line(v, unknown), [open, "sub", ""])
            XCTAssertEqual(line(v, nil), [open, "sub", ""], "an older cortlandd")
            XCTAssertNil(line(try broken(conflict: conflict), nil), "its pane closed")
        }
        var ready = try view(remote: accepted)
        XCTAssertNil(line(ready, nil))
        ready["fix_pane"] = .string("p1")
        XCTAssertEqual(line(ready, working("Working")), ["The fix's agent is still working", "run", at])
        XCTAssertEqual(line(ready, working("Running tests")), ["The fix's agent is still working · Running tests", "run", at])
        XCTAssertEqual(line(ready, asked), [waits, "needs", at])
        XCTAssertEqual(line(ready, ended), ["", "", ""])
        XCTAssertEqual(line(ready, unknown), [open, "sub", ""])
        // Nothing left to fix, and nothing to accept.
        var fine = try broken(conflict: false, fixPane: "p1")
        fine["pr"] = .object((fine["pr"]?.objectValue ?? [:]).merging(["ci": .object(["state": .string("pass"), "checks": .array([])])]) { $1 })
        XCTAssertNil(line(fine, working("Working")))

        // What came since is newer than the step it's under, and its time goes on.
        let fixing = QueueNext.nextStep(try broken(conflict: true, fixPane: "p1")), commits = QueueNext.nextStep(ready)
        XCTAssertEqual(QueueNext.agentLine(fixing, live: nil)["text"], .string(open))
        XCTAssertEqual(QueueNext.agentLine(fixing, live: ended.objectValue)["text"], .string(waits))
        XCTAssertEqual(QueueNext.agentLine(fixing, live: [:]), [:])
        XCTAssertEqual(QueueNext.agentLine(commits, live: ended.objectValue), [:])
        let now = QueueNext.agentLine(fixing, live: working("Running tests").objectValue)
        XCTAssertTrue(QueueNext.agentAtWork(now, fixing))
        XCTAssertFalse(QueueNext.agentAtWork(QueueNext.agentLine(commits, live: working("Working").objectValue), commits))
        let since = Int64(ISO8601DateFormatter().date(from: "2026-12-29T10:00:00Z")!.timeIntervalSince1970 * 1000)
        XCTAssertEqual(QueueNext.agentText(now, nowMs: since + 59_000), "An agent is fixing it · Running tests")
        XCTAssertEqual(QueueNext.agentText(now, nowMs: since + 245_000), "An agent is fixing it · Running tests · 4m")
    }

    private final class Spy: QueuePanelDelegate {
        var panes: [UUID] = []
        var agents: [(directory: String, argv: [String], title: String)] = []
        func queuePanel(openFile path: String) {}
        func queuePanel(openDiff worktree: String, base: String) {}
        func queuePanel(goToPane paneID: UUID) { panes.append(paneID) }
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) { agents.append((directory, argv, title)) }
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool { false }
    }

    private func button(_ vc: NSViewController, _ title: String) -> NSButton? {
        SidebarPanelFixtures.all(vc.view, NSButton.self).first { $0.title == title }
    }

    /// The card for a conflict and for a failed check, each saved as a PNG in
    /// the temporary folder; the click opens the agent, or goes to its pane.
    func testTheCardOpensTheAgentOrGoesToIt() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-startfix")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pane = UUID()
        for (name, conflict, headline) in [("conflict", true, "Conflict with main · 1 file"),
                                           ("failed-check", false, "CI failed · build-and-test")] {
            for wide in [false, true] {
                var asked: [[String: Any]] = []
                let spy = Spy()
                startReply = ["ok": true, "result": ["existing": false, "worktree": "/r/wt", "argv": ["claude", "Fix it"]] as [String: Any]]
                let vc = try panel(try broken(conflict: conflict), wide: wide) { asked.append($0) }
                vc.delegate = spy
                let labels = SidebarPanelFixtures.all(vc.view, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }
                XCTAssertTrue(labels.contains { $0.stringValue.contains(headline) }, "\(labels.map(\.stringValue))")
                for old in ["Fix conflicts", "Repair PR", "Go to agent"] { XCTAssertNil(button(vc, old)) }
                XCTAssertEqual(button(vc, "Re-run CI") == nil, conflict, "only for a failed check")
                try save(vc.view, to: folder.appendingPathComponent("\(name)-\(wide ? "tab" : "sidebar").png"))
                try XCTUnwrap(button(vc, "Fix with an agent")).performClick(nil)
                XCTAssertEqual(asked.last { $0["action"] as? String == "queue_start_fix" }?["id"] as? String, "q2222")
                XCTAssertEqual(spy.agents.map(\.directory), ["/r/wt"])
                XCTAssertEqual(spy.agents.first?.argv, ["claude", "Fix it"])
                XCTAssertEqual(spy.agents.first?.title, "Fix · Parse the header")
                XCTAssertEqual(spy.panes, [])

                // Open already, though the card hadn't heard: its pane.
                startReply = ["ok": true, "result": ["existing": true, "pane": pane.uuidString.lowercased()] as [String: Any]]
                vc.startFix("q2222", title: "Parse the header")
                XCTAssertEqual(spy.panes, [pane])
                XCTAssertEqual(spy.agents.count, 1)
                // Refused: said, and offered again.
                startReply = ["ok": false, "error": "Nothing was started: no"]
                vc.startFix("q2222", title: "Parse the header")
                XCTAssertEqual(vc.notice, "Nothing was started: no")
                XCTAssertEqual(button(vc, "Fix with an agent")?.isEnabled, true)
                // Not answered yet: a second click asks nothing.
                startReply = nil
                vc.startFix("q2222", title: "Parse the header")
                XCTAssertEqual(button(vc, "Fix with an agent")?.isEnabled, false)
                let before = asked.count
                vc.startFix("q2222", title: "Parse the header")
                XCTAssertEqual(asked.count, before)
            }
        }
        for wide in [false, true] {
            var asked: [[String: Any]] = []
            let spy = Spy()
            let vc = try panel(try broken(conflict: false, fixPane: pane.uuidString.lowercased()), wide: wide) { asked.append($0) }
            vc.delegate = spy
            XCTAssertNil(button(vc, "Fix with an agent"))
            XCTAssertNil(button(vc, "Re-run CI"))
            try save(vc.view, to: folder.appendingPathComponent("go-to-agent-\(wide ? "tab" : "sidebar").png"))
            try XCTUnwrap(button(vc, "Go to agent")).performClick(nil)
            XCTAssertEqual(spy.panes, [pane])
            XCTAssertFalse(asked.contains { $0["action"] as? String == "queue_start_fix" })
        }
    }

    // MARK: - Preview update

    /// The PR's branch on origin was pushed to by someone else, and the
    /// accepted commit has it. Each card is saved as a PNG in the temporary folder.
    func testPreviewUpdateThenUpdatePrSendsWhatItShowed() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-preview")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let theirs = String(repeating: "c", count: 40)
        let note = "origin's queue/q2222 is at ccccccc, not aaaaaaa where Cortland published it: someone else pushed to it"
        for wide in [false, true] {
            var asked: [[String: Any]] = []
            let vc = try panel(try view(remote: theirs, commits: 0), wide: wide) { asked.append($0) }
            func pushes() -> [[String: Any]] { asked.filter { $0["action"] as? String == "queue_stack_pr" } }
            func says(_ text: String) -> Bool {
                SidebarPanelFixtures.all(vc.view, NSTextField.self).contains { $0.stringValue.contains(text) }
            }
            func snap(_ name: String) throws {
                vc.view.layoutSubtreeIfNeeded()
                try save(vc.view, to: folder.appendingPathComponent("\(name)-\(wide ? "tab" : "sidebar").png"))
            }
            try snap("before")

            // Refused: the card says why, and offers it again.
            prReply = ["ok": false, "error": "Can't update PR #7: it's merged, not open"]
            try XCTUnwrap(button(vc, "Preview update")).performClick(nil)
            XCTAssertTrue(says("it's merged, not open"))
            XCTAssertNil(button(vc, "Update PR"))
            try snap("failed")

            // The preview, asked once while it's under way.
            prReply = nil
            try XCTUnwrap(button(vc, "Preview update")).performClick(nil)
            XCTAssertFalse(says("it's merged, not open"))
            XCTAssertEqual(button(vc, "Preview update")?.isEnabled, false)
            XCTAssertEqual(pushes().last?["preview"] as? Bool, true)
            XCTAssertEqual(pushes().last?["expect_commit"] as? String, accepted)
            XCTAssertEqual(pushes().last?["expect_base"] as? String, "main")
            XCTAssertNil(pushes().last?["expect_remote"])
            let found: [String: Any] = ["preview": true, "pushed": false, "pr_branch": "queue/q2222", "remote_head": theirs,
                                        "commit": accepted]
            prAnswer?(["ok": true, "result": found.merging(["foreign_note": note]) { $1 }])
            XCTAssertTrue(says(note))
            XCTAssertNil(button(vc, "Preview update"))
            try snap("previewed")

            // Cancel drops it; with no foreign_note, the card says what would move.
            try XCTUnwrap(button(vc, "Cancel")).performClick(nil)
            XCTAssertFalse(says(note))
            prReply = ["ok": true, "result": found]
            try XCTUnwrap(button(vc, "Preview update")).performClick(nil)
            XCTAssertTrue(says("Update PR would move queue/q2222 from ccccccc to aaaaaaa."))
            XCTAssertTrue(pushes().allSatisfy { $0["preview"] as? Bool == true }, "nothing but previews so far")

            // Update PR sends what it showed, and the preview is over.
            prReply = nil
            try XCTUnwrap(button(vc, "Update PR")).performClick(nil)
            let sent = try XCTUnwrap(pushes().last)
            XCTAssertNil(sent["preview"])
            XCTAssertEqual(sent["expect_remote"] as? String, theirs)
            XCTAssertEqual(sent["expect_commit"] as? String, accepted)
            XCTAssertEqual(sent["expect_base"] as? String, "main")
            XCTAssertNil(button(vc, "Update PR"))
        }
    }

    func testAPreviewIsOverOnceItsCardIsHeldOrHasAnotherCommit() throws {
        let theirs = String(repeating: "c", count: 40)
        let shown = try view(remote: theirs, commits: 0)
        var held = shown, other = shown
        held["held"] = .bool(true)
        other["accepted"] = .object((shown["accepted"]?.objectValue ?? [:]).merging(["commit": .string(tip)]) { $1 })
        for (now, stays) in [(shown, true), (other, false), (held, false)] {
            let vc = try panel(shown, wide: false) { _ in }
            prReply = ["ok": true, "result": ["remote_head": theirs, "commit": accepted, "pr_branch": "queue/q2222"]]
            try XCTUnwrap(button(vc, "Preview update")).performClick(nil)
            XCTAssertNotNil(button(vc, "Update PR"))
            stackNow = try stack(now, held: now["held"] != nil)
            vc.model.refresh()
            XCTAssertEqual(button(vc, "Update PR") != nil, stays)
            // Back as it was: a preview that's over doesn't return.
            stackNow = try stack(shown)
            vc.model.refresh()
            XCTAssertEqual(button(vc, "Update PR") != nil, stays)
        }
    }

    /// What cortlandd answers queue_stack_pr with; nil for not yet (`prAnswer` does, later).
    private var prReply: [String: Any]?
    private var prAnswer: (([String: Any]) -> Void)?
    /// The card's stack, as queue_list has it.
    private var stackNow: Any = [:] as [String: Any]

    /// What cortlandd answers queue_start_fix with; nil for not yet.
    private var startReply: [String: Any]?

    private func save(_ view: NSView, to file: URL) throws {
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
    }

    private var windows: [NSWindow] = []

    private func stack(_ integration: [String: JSONValue], held: Bool = false) throws -> Any {
        var stack: [String: JSONValue] = [
            "id": .string("q2222"), "title": .string("Parse the header"), "loose": .bool(true), "integration": .object(integration),
            "ready": .object(["branch": .string("queue/q2222"), "commit": .string(accepted), "base": .string("main"),
                              "phases": .array([.object(["id": .string("q2222"), "title": .string("Parse the header")])])]),
        ]
        if held { stack["held"] = stack.removeValue(forKey: "ready") }
        return try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONValue.object(stack)))
    }

    private func panel(_ integration: [String: JSONValue], wide: Bool, asked: @escaping ([String: Any]) -> Void) throws
        -> QueuePanelViewController {
        stackNow = try stack(integration)
        let row: [String: Any] = ["id": "q2222", "state": "done", "title": "Parse the header"]
        let details: [String: Any] = ["id": "q2222", "state": "done", "title": "Parse the header", "branch": "queue/q2222", "base": "main",
                                      "accepted_by": "you", "reviewed_commit": accepted, "pr_url": "https://github.com/o/r/pull/7"]
        let model = QueuePanelModel(send: { [unowned self] request, reply in
            MainActor.assumeIsolated {
                asked(request)
                switch request["action"] as? String {
                case "queue_list":
                    reply(["ok": true, "result": ["root": "/r/repo", "items": [row], "stacks": [self.stackNow], "proposals": [],
                                                  "errors": []] as [String: Any]])
                case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                case "queue_start_fix": if let r = self.startReply { reply(r) }
                case "queue_stack_pr": if let r = self.prReply { reply(r) } else { self.prAnswer = reply }
                case "queue_show": reply(["ok": true, "result": ["item": details]])
                default: reply(["ok": true, "result": [:] as [String: Any]])
                }
            }
        }, observeEvents: false)
        model.debounce = 0
        let vc = QueuePanelViewController(model: model, inTab: wide)
        let size = NSSize(width: wide ? 1000 : 320, height: wide ? 460 : 520)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        model.active = true
        model.follow(directory: "/r/repo", paneId: "")
        model.refresh()
        for _ in 0..<5 {
            vc.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
        return vc
    }
}
