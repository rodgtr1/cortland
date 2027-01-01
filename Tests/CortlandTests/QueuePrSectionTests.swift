import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland
@testable import CortlandCore

/// The drawer's PR section, and the merge check in it and on the card. Each
/// look is saved as a PNG in the temporary folder. cortlandd is a fake request
/// function throughout; the merge checks are as `Queue.candidateView` makes them.
@MainActor
final class QueuePrSectionTests: XCTestCase {
    private typealias Object = [String: JSONValue]

    @MainActor
    private final class Daemon {
        /// The stack s2222's, as queue_list and queue_show give it; nil for none.
        var integration: Object?
        var item: Object = ["id": .string("q1"), "state": .string("done"), "title": .string("Read tokens"), "stack": .string("s2222")]
        var gh = true
        var root = "/r/repo"
        /// The list has the stack's card.
        var hasCard = true
        /// Answers by action; `hold` keeps an action's answer until `answer`.
        var replies: [String: [String: Any]] = [:]
        var hold = ""
        private(set) var held: [([String: Any]?) -> Void] = []
        private(set) var asked: [[String: Any]] = []

        func asked(_ action: String) -> [[String: Any]] { asked.filter { $0["action"] as? String == action } }
        func answer(_ reply: [String: Any]) { held.removeFirst()(reply) }

        private func plain(_ o: Object) -> Any {
            try! JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONValue.object(o)))
        }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? ""
                    if action == self.hold { return self.held.append { reply($0) } }
                    switch action {
                    case "queue_list":
                        var stack: Object = ["id": .string("s2222"), "title": .string("Parser"), "items": .array([.string("q1")])]
                        if self.hasCard {
                            stack["ready"] = .object(["branch": .string("queue/q1"), "commit": .string(accepted), "base": .string("main"),
                                                      "phases": .array([.object(["id": .string("q1")])])])
                        }
                        stack["integration"] = self.integration.map(JSONValue.object)
                        reply(["ok": true, "result": ["root": self.root, "items": self.root == "/r/repo" ? [self.plain(self.item)] : [],
                                                      "stacks": self.root == "/r/repo" ? [self.plain(stack)] : [],
                                                      "proposals": [], "errors": []] as [String: Any]])
                    case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": self.gh]])
                    case "queue_show":
                        var item = self.item
                        item["integration"] = self.integration.map(JSONValue.object)
                        reply(["ok": true, "result": ["item": self.plain(item)]])
                    default: reply(self.replies[action] ?? ["ok": true, "result": [:] as [String: Any]])
                    }
                }
            }
        }
    }

    private final class Spy: QueuePanelDelegate {
        var panes: [UUID] = []
        func queuePanel(openFile path: String) {}
        func queuePanel(openDiff worktree: String, base: String) {}
        func queuePanel(goToPane paneID: UUID) { panes.append(paneID) }
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) {}
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool { true }
    }

    private var windows: [NSWindow] = []
    private var daemons: [Daemon] = []

    override func tearDown() async throws {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        daemons = []
    }

    private func panel(_ d: Daemon, wide: Bool = false) -> QueuePanelViewController {
        daemons.append(d)
        let m = QueuePanelModel(send: d.send, observeEvents: false)
        m.debounce = 0
        m.active = true
        let vc = QueuePanelViewController(model: m, inTab: wide, boxes: QueueAnswerBoxes())
        let size = NSSize(width: wide ? 1000 : 320, height: 560)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        m.follow(directory: "/r/repo", paneId: "")
        refresh(vc)
        return vc
    }

    private func refresh(_ vc: QueuePanelViewController) {
        vc.model.refresh()
        settle(vc)
    }

    private func settle(_ vc: QueuePanelViewController) {
        for _ in 0..<3 {
            vc.view.layoutSubtreeIfNeeded()
            pump(0.02)
        }
    }

    private func pump(_ time: TimeInterval) { RunLoop.main.run(until: Date() + time) }

    private func waitUntil(_ what: String, _ done: () -> Bool) {
        let end = Date() + 5
        while !done(), Date() < end { pump(0.01) }
        XCTAssertTrue(done(), what)
    }

    private func drawer(_ vc: QueuePanelViewController) -> NSView { vc.view.subviews.last! }

    private func buttons(_ v: NSView) -> [QueueActionButton] {
        SidebarPanelFixtures.all(v, QueueActionButton.self).filter { $0.isBordered && !$0.isHiddenOrHasHiddenAncestor }
    }

    private func button(_ v: NSView, _ title: String) -> QueueActionButton? { buttons(v).first { $0.title == title } }

    private func labels(_ v: NSView) -> [String] {
        SidebarPanelFixtures.all(v, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    private func label(_ v: NSView, _ text: String) -> NSTextField? {
        SidebarPanelFixtures.all(v, NSTextField.self).first { $0.stringValue == text && !$0.isHiddenOrHasHiddenAncestor }
    }

    /// Where a view's top is, in the window: higher up is more.
    private func top(_ v: NSView) -> CGFloat { v.convert(v.bounds, to: nil).maxY }

    private func save(_ vc: QueuePanelViewController, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-pr-section")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        settle(vc)
        let view = vc.view
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name).png"))
    }

    private func open(_ vc: QueuePanelViewController, readOnly: Bool = false) -> NSView {
        vc.openDrawer("q1", readOnly: readOnly)
        settle(vc)
        return drawer(vc)
    }

    /// A click, as the mouse makes one, on the text that says `text`.
    private func press(_ v: NSView, _ text: String) throws {
        let at = try XCTUnwrap(label(v, text), text)
        let link = try XCTUnwrap(sequence(first: at as NSView, next: \.superview).first { $0 is QueuePressView }, "\(text) is no link")
        XCTAssertTrue(link.accessibilityPerformPress())
    }

    private func json(_ text: String) throws -> Object { try JSONDecoder().decode(Object.self, from: Data(text.utf8)) }

    /// The merge check as cortlandd says it, after `change`.
    private func candidate(_ change: (inout QueueCandidateFacts) -> Void = { _ in }) -> JSONValue {
        var f = QueueCandidateFacts()
        (f.branch, f.head, f.branchTip, f.targetBranch, f.target) = ("queue/q1", accepted, accepted, "main", target)
        (f.targetHere, f.fresh, f.trial.ok, f.trial.clean) = (true, true, true, true)
        change(&f)
        return .object(Queue.candidateView(f))
    }

    private func conflict(_ f: inout QueueCandidateFacts) {
        f.trial.clean = false
        f.trial.files = ["src/Parser.swift", "docs/queue.md"].map {
            .object(["path": .string($0), "why": .string("both changed the same lines")])
        }
    }

    private func last(_ outcome: String) -> Object {
        ["head": .string(accepted), "target": .string(target), "outcome": .string(outcome), "why": .string("tests didn't pass"),
         "at": .string("2026-12-30T10:00:00Z"),
         "checks": .array([.object(["name": .string("tests"), "state": .string("failed"), "reason": .string("2 failed")])])]
    }

    private func running(_ state: String, since: Date? = nil) -> Object {
        var r: Object = ["head": .string(accepted), "target": .string(target), "state": .string(state), "step": .string("build"),
                         "step_index": .number(1), "steps": .number(3)]
        if let since { r["started"] = .string(ISO8601DateFormatter().string(from: since)) }
        return r
    }

    /// Accepted, with no PR yet.
    private func notOpen(_ merge: JSONValue? = nil) -> Object {
        var v: Object = ["unit": .string("s2222"), "kind": .string("stack"), "title": .string("Parser"), "status": .string("not_published"),
                         "next_action": .string("open_pr"), "reason": .string("queue/q1 isn't on a PR yet: Open PR publishes it onto main"),
                         "accepted": .object(["item": .string("q1"), "branch": .string("queue/q1"), "commit": .string(accepted)]),
                         "base": .object(["branch": .string("main"), "onto": .string("main")])]
        v["candidate"] = merge
        return v
    }

    /// Its PR is open, with everything accepted and these checks on GitHub.
    private func published(ci: String = "pass", _ checks: String = "[]", github: String = "CLEAN", merge: JSONValue? = nil) throws -> Object {
        var v = notOpen(merge)
        v["status"] = .string("published")
        v["next_action"] = .string("none")
        v["reason"] = .string("PR #9 has every accepted commit")
        v["pr"] = .object(try json("""
            {"url": "https://github.com/o/r/pull/9", "number": 9, "branch": "queue/s1", "base": "main", "state": "OPEN", "head": "\(accepted)",
             "merge_state": "\(github)", "ci": {"state": "\(ci)", "checks": \(checks)}}
            """))
        return v
    }

    // MARK: - Why a PR isn't ready

    func testAFailingPrNamesEachCheckAndWhatRemains() throws {
        let checks = """
            [{"name": "build", "state": "fail", "summary": "failed after 3m", "url": "https://github.com/o/r/runs/1"},
             {"name": "lint", "state": "pass", "summary": "passed"}, {"name": "deploy", "state": "pending", "summary": "running"}]
            """
        for wide in [false, true] {
            let d = Daemon()
            d.integration = try published(ci: "fail", checks)
            d.integration?["outstanding"] = .array([
                .object(["id": .string("q2"), "kind": .string("phase"), "title": .string("Write tokens"), "in": .string("not_accepted")]),
                .object(["id": .string("q3"), "kind": .string("fix"), "title": .string("Empty file"), "in": .string("no")])])
            let vc = panel(d, wide: wide)
            var opened: [String] = []
            vc.openURL = { opened.append($0.absoluteString) }
            XCTAssertFalse(labels(vc.content).contains { $0.contains("lint") || $0.contains("Write tokens") }, "not on the card")
            let drawer = open(vc)
            let inOrder = ["STACK PR · PARSER", "PR #9 · queue/s1 · onto main", "CI failed · build", "PR #9 has every accepted commit",
                           "\u{2022} q2 · Write tokens: not accepted yet", "\u{2022} q3 · Empty file (fix): not on the PR", "GitHub checks",
                           "\u{2022} build: failed after 3m", "\u{2022} lint: passed", "\u{2022} deploy: running"]
            let shown = try inOrder.map { try XCTUnwrap(label(drawer, $0), $0) }
            XCTAssertEqual(shown.map(top), shown.map(top).sorted(by: >), "top to bottom")
            XCTAssertEqual(shown[2].textColor, AppTheme.warning)
            XCTAssertEqual(shown[4...5].map(\.textColor), [AppTheme.secondaryText, AppTheme.warning])
            XCTAssertEqual(shown[7...9].map(\.textColor), [AppTheme.warning, AppTheme.primaryText, AppTheme.secondaryText])
            XCTAssertNil(label(drawer, "PR"), "no field of its own among the details")
            try press(drawer, "\u{2022} build: failed after 3m")
            try press(drawer, "PR #9 · queue/s1 · onto main")
            XCTAssertEqual(opened, ["https://github.com/o/r/runs/1", "https://github.com/o/r/pull/9"])
            XCTAssertFalse(sequence(first: shown[8] as NSView, next: \.superview).contains { $0 is QueuePressView }, "no url, no link")
            try save(vc, "failing-pr-drawer-\(wide ? "tab" : "sidebar")")
        }
    }

    func testTheSectionIsAboveTheStepsOnlyWhenTheNextStepIsYours() throws {
        let steps = "queueFullWidth-queueSteps"
        func isAbove(_ integration: Object, gh: Bool = true) throws -> Bool {
            let d = Daemon()
            d.gh = gh
            d.integration = integration
            d.item["timeline"] = .object(try json(#"{"steps": [{"key": "work", "name": "Work", "state": "done"}]}"#))
            let drawer = open(panel(d))
            let line = try XCTUnwrap(SidebarPanelFixtures.all(drawer, NSView.self).first { $0.identifier?.rawValue == steps })
            return top(try XCTUnwrap(label(drawer, "STACK PR · PARSER"))) > top(line)
        }
        XCTAssertTrue(try isAbove(notOpen()))
        XCTAssertFalse(try isAbove(notOpen(), gh: false), "Open PR is off")
        XCTAssertFalse(try isAbove(published()), "only View PR")
    }

    // MARK: - The same step as the card

    func testTheDrawersStepIsTheCards() throws {
        let failed = #"[{"name": "build", "state": "fail", "summary": "failed"}]"#
        let stopped = #"[{"name": "build", "state": "fail", "summary": "cancelled", "stopped": "cancelled"}]"#
        var fix = try published()
        fix["status"] = .string("fix_commits")
        fix["next_action"] = .string("push_to_pr")
        fix["fix"] = .object(["tip": .string(String(repeating: "c", count: 40)), "text": .string("1 new commit from your fix")])
        let cases: [(name: String, view: Object, buttons: [String], action: String)] = [
            ("open", notOpen(), ["Open PR"], "queue_stack_pr"),
            ("fix", try published(ci: "fail", failed), ["Fix with an agent", "Re-run CI"], "queue_start_fix"),
            ("fix commits", fix, ["Update PR"], "queue_stack_pr"),
            ("stopped", try published(ci: "fail", stopped), ["Re-run CI"], "queue_rerun_ci"),
            ("behind", try published(ci: "fail", stopped, github: "BEHIND"), ["Re-run CI", "Update branch"], "queue_rerun_ci"),
        ]
        for (name, view, titles, action) in cases {
            var sent: [[String: Any]] = []
            for inDrawer in [false, true] {
                let d = Daemon()
                d.integration = view
                let vc = panel(d)
                let at = inDrawer ? open(vc) : vc.content
                let steps = buttons(at).filter { titles.contains($0.title) }
                XCTAssertEqual(steps.map(\.title), titles, name)
                XCTAssertEqual(steps.filter(\.isPrimary).map(\.title), [titles[0]], name)
                steps[0].performClick(nil)
                sent += d.asked(action)
                if name == "behind" {
                    steps[1].performClick(nil)
                    XCTAssertEqual(d.asked("queue_update_branch") as NSArray,
                                   [["action": "queue_update_branch", "id": "s2222", "cwd": "/r/repo"]] as NSArray)
                }
            }
            XCTAssertEqual(sent.count, 2, name)
            XCTAssertEqual(sent[0] as NSDictionary, sent[1] as NSDictionary, name)
            XCTAssertEqual(sent[0]["id"] as? String, "s2222", name)
        }
    }

    func testThePreviewOfAnUpdateIsInTheSection() throws {
        let d = Daemon(), theirs = String(repeating: "d", count: 40)
        var view = try published()
        view["status"] = .string("outstanding")
        view["next_action"] = .string("push_to_pr")
        view["external_push"] = .bool(true)
        d.integration = view
        let vc = panel(d)
        d.replies["queue_stack_pr"] = ["ok": true, "result": ["remote_head": theirs, "commit": accepted, "pr_branch": "queue/s1"]]
        try XCTUnwrap(button(open(vc), "Preview update")).performClick(nil)
        let at = drawer(vc), note = try XCTUnwrap(label(at, "Update PR would move queue/s1 from ddddddd to aaaaaaa."))
        XCTAssertLessThan(top(note), top(try XCTUnwrap(label(at, "STACK PR · PARSER"))))
        XCTAssertEqual(buttons(at).map(\.title).filter { ["Update PR", "Cancel", "Preview update"].contains($0) }, ["Update PR", "Cancel"])
        try save(vc, "preview-drawer")
        try XCTUnwrap(button(at, "Update PR")).performClick(nil)
        XCTAssertEqual(d.asked("queue_stack_pr").last?["expect_remote"] as? String, theirs)
    }

    /// The panel can follow another repository while the drawer stays.
    func testTheDrawersButtonsAskItsOwnRepository() throws {
        let d = Daemon()
        d.integration = notOpen(candidate())
        let vc = panel(d)
        _ = open(vc)
        d.root = "/r/other"
        vc.model.follow(directory: "/r/other", paneId: "")
        refresh(vc)
        XCTAssertEqual(vc.model.root, "/r/other")
        try XCTUnwrap(button(drawer(vc), "Check with main")).performClick(nil)
        try XCTUnwrap(button(drawer(vc), "Open PR")).performClick(nil)
        for action in ["queue_merge_check", "queue_stack_pr"] {
            XCTAssertEqual(d.asked(action).map { $0["cwd"] as? String }, ["/r/repo"], action)
        }
    }

    /// An item under review has its own filled button: the PR's next step isn't a second one.
    func testOneButtonIsFilledBesideAReview() throws {
        let d = Daemon()
        d.item["state"] = .string("review")
        d.item["checks"] = .string("pass")
        d.integration = notOpen()
        d.hasCard = false
        let drawer = open(panel(d))
        XCTAssertNotNil(button(drawer, "Open PR"))
        XCTAssertEqual(buttons(drawer).filter(\.isPrimary).map(\.title), ["Accept"])
    }

    // MARK: - A conflict

    func testAConflictHasOneFixAndTheDrawerListsItsFiles() throws {
        let files = ["\u{2022} src/Parser.swift: both changed the same lines", "\u{2022} docs/queue.md: both changed the same lines"]
        for wide in [false, true] {
            for isOpen in [false, true] {
                let d = Daemon()
                d.integration = isOpen ? try published(merge: candidate(conflict)) : notOpen(candidate(conflict))
                let vc = panel(d, wide: wide)
                let line = try XCTUnwrap(label(vc.content, "Conflict with main · 2 files"))
                XCTAssertEqual(line.toolTip, files.joined(separator: "\n"))
                XCTAssertEqual(line.maximumNumberOfLines == 1 || line.lineBreakMode == .byTruncatingTail, true, "one line")
                XCTAssertFalse(labels(vc.content).contains { $0.contains("Parser.swift") })
                XCTAssertEqual(buttons(vc.content).filter { $0.title == "Fix with an agent" }.count, 1)
                try save(vc, "conflict-card-\(isOpen ? "open-" : "")\(wide ? "tab" : "sidebar")")
                let drawer = open(vc)
                XCTAssertEqual(buttons(drawer).filter { $0.title == "Fix with an agent" }.count, 1)
                XCTAssertEqual(labels(drawer).filter { $0 == "Conflict with main · 2 files" }.count, 1, "said once")
                for f in files { XCTAssertEqual(label(drawer, f)?.textColor, AppTheme.warning) }
                try save(vc, "conflict-drawer-\(isOpen ? "open-" : "")\(wide ? "tab" : "sidebar")")

                // With its agent open, the way there is the one button.
                let pane = UUID(), spy = Spy()
                vc.delegate = spy
                d.integration?["fix_pane"] = .string(pane.uuidString)
                refresh(vc)
                for at in [vc.content, self.drawer(vc)] {
                    XCTAssertNil(button(at, "Fix with an agent"))
                    try XCTUnwrap(button(at, "Go to agent")).performClick(nil)
                }
                XCTAssertEqual(spy.panes, [pane, pane])
            }
        }
    }

    // MARK: - The merge check

    func testTimesOfAMergeCheck() {
        func text(_ secs: Int64, _ expected: String = "The last check took about 6 min.") -> String {
            QueueNext.mergeProgress(["state": .string("checking"), "started": .string("1970-01-02T00:00:00Z"), "expected": .string(expected)],
                                    nowMs: (86_400 + secs) * 1000)
        }
        XCTAssertEqual(text(40), "40s so far · the last check took about 6 min.")
        XCTAssertEqual(text(160), "2m 40s so far · the last check took about 6 min.")
        XCTAssertEqual(text(3900, ""), "1h 5m so far")
        XCTAssertEqual(QueueNext.mergeProgress(["state": .string("waiting"), "expected": .string("It builds.")], nowMs: 0), "It builds.")
        XCTAssertEqual(QueueNext.mergeProgress(["state": .string("failed"), "expected": .string("It builds.")], nowMs: 0), "")
    }

    func testAMergeCheckStartsShowsItsStepAndStops() throws {
        let expected = "t builds and tests from scratch, which can take several minutes."
        for wide in [false, true] {
            let d = Daemon()
            d.integration = notOpen(candidate())
            let vc = panel(d, wide: wide)
            XCTAssertNil(button(vc.content, "Check with main"), "the drawer's alone")
            var drawer = open(vc)
            let check = try XCTUnwrap(button(drawer, "Check with main"))
            XCTAssertFalse(check.isPrimary)
            XCTAssertEqual(check.toolTip, "Run the checks on the accepted commit and main combined, in a checkout of their own. "
                + "Moves no branch, and pushes and merges nothing.")
            try save(vc, "merge-not-checked-drawer-\(wide ? "tab" : "sidebar")")

            // Off until cortlandd answers.
            d.hold = "queue_merge_check"
            check.performClick(nil)
            XCTAssertEqual(button(self.drawer(vc), "Check with main")?.isEnabled, false)
            button(self.drawer(vc), "Check with main")?.performClick(nil)
            XCTAssertEqual(d.asked("queue_merge_check") as NSArray, [["action": "queue_merge_check", "id": "s2222", "cwd": "/r/repo"]] as NSArray)
            d.answer(["ok": true, "result": ["started": true]])
            XCTAssertEqual(vc.notice, "Checking it with main. Nothing is pushed or merged.")
            XCTAssertEqual(button(self.drawer(vc), "Check with main")?.isEnabled, true)

            // Nothing to start: where it stands. Refused: in cortlandd's words.
            button(self.drawer(vc), "Check with main")?.performClick(nil)
            d.answer(["ok": true, "result": ["started": false, "candidate": ["headline": "Ready to merge into main"]] as [String: Any]])
            XCTAssertEqual(vc.notice, "Ready to merge into main")
            button(self.drawer(vc), "Check with main")?.performClick(nil)
            d.answer(["ok": false, "error": "Nothing was checked: origin is away"])
            XCTAssertEqual(vc.notice, "Nothing was checked: origin is away")
            vc.say("", false)

            // It waits, with no clock.
            d.integration = notOpen(candidate { $0.running = self.running("waiting") })
            refresh(vc)
            for at in [vc.content, self.drawer(vc)] {
                XCTAssertNotNil(label(at, "Waiting to be checked with main"))
                XCTAssertNotNil(label(at, "I" + expected))
            }

            // It runs: its step and its time, which moves on with no rebuild and no request.
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            vc.model.now = { now }
            d.integration = notOpen(candidate { $0.running = self.running("checking", since: now.addingTimeInterval(-160)) })
            refresh(vc)
            drawer = self.drawer(vc)
            for at in [vc.content, drawer] {
                XCTAssertNotNil(label(at, "Checking with main · build (1 of 3)"))
                XCTAssertNotNil(label(at, "2m 40s so far · i" + expected))
                XCTAssertEqual(button(at, "Stop checking")?.isPrimary, false)
            }
            try save(vc, "merge-checking-drawer-\(wide ? "tab" : "sidebar")")
            let line = try XCTUnwrap(SidebarPanelFixtures.all(drawer, QueueMergeProgress.self).first), before = d.asked.count
            now += 5
            waitUntil("the time moves on") { line.text == "2m 45s so far · i" + expected }
            XCTAssertNotNil(line.window, "the same line")
            XCTAssertEqual(d.asked.count, before)

            button(drawer, "Stop checking")?.performClick(nil)
            XCTAssertEqual(d.asked("queue_merge_check").last.map { $0 as NSDictionary },
                           ["action": "queue_merge_check", "id": "s2222", "cancel": true, "cwd": "/r/repo"] as NSDictionary)
            XCTAssertEqual(button(self.drawer(vc), "Stop checking")?.isEnabled, false)
            d.answer(["ok": true, "result": ["cancelled": true]])
            vc.closeDrawer()
            try save(vc, "merge-checking-card-\(wide ? "tab" : "sidebar")")
        }
    }

    func testTheDrawerSaysWhatFailedCombined() throws {
        let d = Daemon()
        d.integration = notOpen(candidate { $0.last = self.last("failed") })
        let vc = panel(d), drawer = open(vc)
        XCTAssertNotNil(label(drawer, "Merges cleanly, but fails its checks with main"))
        XCTAssertEqual(label(drawer, "\u{2022} tests: 2 failed")?.textColor, AppTheme.warning)
        XCTAssertNotNil(button(drawer, "Check again"))
        try save(vc, "merge-failed-drawer")
        // Unknown: Refresh, as the next step's is.
        d.integration = notOpen(candidate { $0.target = "" })
        refresh(vc)
        try XCTUnwrap(button(self.drawer(vc), "Refresh")).performClick(nil)
        XCTAssertEqual(d.asked("queue_list").filter { $0["refresh"] as? Bool == true }.map { $0["stack"] as? String }, ["s2222"])
    }

    func testTheCardHasTheMergeCheckOnlyWhenItMatters() throws {
        let cases: [(name: String, merge: JSONValue, closed: Bool, open: Bool)] = [
            ("not checked", candidate(), false, false),
            ("passed", candidate { $0.last = self.last("passed") }, false, false),
            ("passed, not fresh", candidate { $0.last = self.last("passed"); $0.fresh = false }, false, false),
            ("waiting", candidate { $0.running = self.running("waiting") }, true, false),
            ("checking", candidate { $0.running = self.running("checking") }, true, false),
            ("failed", candidate { $0.last = self.last("failed") }, true, true),
            ("unfinished", candidate { $0.last = self.last("error") }, true, false),
            ("unknown", candidate { $0.target = "" }, true, false),
        ]
        for wide in [false, true] {
            for (name, merge, closed, isOpen) in cases {
                let said = try XCTUnwrap(merge.objectValue?["headline"]?.stringValue)
                for (view, shows) in [(notOpen(merge), closed), (try published(merge: merge), isOpen)] {
                    let d = Daemon()
                    d.integration = view
                    let vc = panel(d, wide: wide), shown = labels(vc.content)
                    XCTAssertEqual(shown.contains(said), shows, name)
                    if let title = merge.objectValue?["label"]?.stringValue {
                        XCTAssertEqual(button(vc.content, title) != nil, shows, name)
                        XCTAssertNotEqual(button(vc.content, title)?.isPrimary, true, name)
                    }
                    XCTAssertFalse(shown.contains { $0.contains("2 failed") }, "no checks")
                }
            }
        }
    }

    func testASidebarCardHasTheReasonOnlyWithNoButton() throws {
        let why = "Phase 2 was accepted after the PR was opened"
        var missing = try published()
        missing["status"] = .string("outstanding")
        missing["next_action"] = .string("push_to_pr")
        missing["reason"] = .string(why)
        missing["outstanding"] = .array([.object(["id": .string("q2"), "title": .string("Write tokens"), "in": .string("no")])])
        var waits = missing
        waits["next_action"] = .string("wait")
        for wide in [false, true] {
            for (view, hasButton) in [(missing, true), (waits, false)] {
                let d = Daemon()
                d.integration = view
                let vc = panel(d, wide: wide), shown = labels(vc.content)
                XCTAssertEqual(button(vc.content, "Update PR") != nil, hasButton)
                XCTAssertEqual(shown.contains(why), wide || !hasButton)
                XCTAssertFalse(shown.contains { $0.contains("Write tokens") })
                try save(vc, "reason-\(hasButton ? "button" : "none")-\(wide ? "tab" : "sidebar")")
            }
            // With the PR open: the headline and its buttons.
            let d = Daemon()
            d.integration = try published()
            XCTAssertFalse(labels(panel(d, wide: wide).content).contains("PR #9 has every accepted commit"))
        }
    }

    // MARK: - None, and read only

    func testNoIntegrationNoSectionAndReadOnlyNoButtons() throws {
        let d = Daemon()
        d.item["pr_url"] = .string("https://github.com/o/r/pull/9")
        var vc = panel(d), drawer = open(vc)
        XCTAssertFalse(labels(drawer).contains { $0.contains("PR") || $0.contains("pull/9") })

        d.integration = notOpen(candidate { $0.last = self.last("failed") })
        d.hasCard = false
        vc = panel(d)
        drawer = open(vc, readOnly: true)
        for text in ["STACK PR · PARSER", "queue/q1 · onto main", "Not on a PR yet · onto main", "\u{2022} tests: 2 failed"] {
            XCTAssertNotNil(label(drawer, text), text)
        }
        XCTAssertEqual(buttons(drawer).map(\.title), ["\u{2190} Back", "\u{2715}"])
        try save(vc, "read-only-drawer")

        d.item["stack"] = nil
        d.integration?["kind"] = .string("loose")
        XCTAssertNotNil(label(open(panel(d)), "PR"), "a loose item's")
    }
}

private let accepted = String(repeating: "a", count: 40), target = String(repeating: "b", count: 40)
