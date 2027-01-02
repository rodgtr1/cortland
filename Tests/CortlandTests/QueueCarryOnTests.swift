import AppKit
import CortlandCore
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// What gets stopped or misled work going again from the drawer: Resume,
/// Overrule… and Add fix. Each look is saved as a PNG in the temporary folder.
/// cortlandd is a fake request function throughout.
@MainActor
final class QueueCarryOnTests: XCTestCase {
    @MainActor
    private final class Daemon {
        var items: [[String: Any]] = []
        var replies: [String: [String: Any]] = [:]
        /// Keeps this action's answers until `answer`.
        var hold = ""
        private var held: [([String: Any]?) -> Void] = []
        private(set) var asked: [[String: Any]] = []

        func asked(_ action: String) -> [[String: Any]] { asked.filter { $0["action"] as? String == action } }
        func answer(_ reply: [String: Any]) { held.removeFirst()(reply) }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? ""
                    if action == self.hold { return self.held.append { reply($0) } }
                    switch action {
                    case "queue_list":
                        // The answers are queue_show's alone.
                        let listed = self.items.map { $0.filter { $0.key != "answers" } }
                        reply(["ok": true, "result": ["root": request["cwd"] as? String ?? "", "items": listed, "stacks": [],
                                                      "proposals": [], "errors": []] as [String: Any]])
                    case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                    case "queue_show":
                        let item = self.items.first { $0["id"] as? String == request["id"] as? String }
                        reply(item.map { ["ok": true, "result": ["item": $0]] } ?? ["ok": false, "error": "No queue item"])
                    default: reply(self.replies[action] ?? ["ok": true, "result": [:] as [String: Any]])
                    }
                }
            }
        }
    }

    private final class Spy: QueuePanelDelegate {
        var files: [String] = []
        func queuePanel(openFile path: String) { files.append(path) }
        func queuePanel(openDiff worktree: String, base: String) {}
        func queuePanel(goToPane paneID: UUID) {}
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) {}
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool { true }
    }

    private var windows: [NSWindow] = []
    private var keep: [AnyObject] = []
    private let pane = "1eca7ec9-6065-4c99-ba7b-4eeab1301071"
    private let overrule = "Overrule\u{2026}"

    override func tearDown() async throws {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        keep = []
    }

    private func panel(_ d: Daemon, boxes: QueueAnswerBoxes = QueueAnswerBoxes()) -> (QueuePanelViewController, Spy) {
        _ = NSApplication.shared
        let m = QueuePanelModel(send: d.send, observeEvents: false)
        m.debounce = 0
        m.active = true
        let vc = QueuePanelViewController(model: m, boxes: boxes), spy = Spy()
        vc.delegate = spy
        let size = NSSize(width: 360, height: 640)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        keep += [d, spy]
        m.follow(directory: "/r/repo", paneId: "")
        refresh(vc)
        return (vc, spy)
    }

    private func refresh(_ vc: QueuePanelViewController) {
        vc.model.refresh()
        settle(vc)
    }

    private func settle(_ vc: QueuePanelViewController) {
        for _ in 0..<4 {
            vc.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
    }

    private func open(_ vc: QueuePanelViewController, _ id: String) {
        vc.openDrawer(id)
        settle(vc)
    }

    private func drawer(_ vc: QueuePanelViewController) -> NSView { vc.view.subviews.last! }

    private func buttons(_ vc: QueuePanelViewController) -> [QueueActionButton] {
        SidebarPanelFixtures.all(drawer(vc), QueueActionButton.self).filter { $0.isBordered && !$0.isHiddenOrHasHiddenAncestor }
    }

    private func button(_ vc: QueuePanelViewController, _ title: String) -> QueueActionButton? { buttons(vc).first { $0.title == title } }

    private func click(_ vc: QueuePanelViewController, _ title: String, line: UInt = #line) throws {
        try XCTUnwrap(button(vc, title), title, line: line).performClick(nil)
        settle(vc)
    }

    private func labels(_ vc: QueuePanelViewController) -> [NSTextField] {
        SidebarPanelFixtures.all(drawer(vc), NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func save(_ vc: QueuePanelViewController, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-carry-on")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let view = drawer(vc)
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    // MARK: - Resume

    /// Linux's queueDrawerResumeWhenTheWorkerIsGone, its table.
    func testTheDrawerHasResumeWhenTheWorkerIsGone() throws {
        struct Case { var state: String, resumable: Bool, pane: Bool, shown: Bool, timedOut = false, filled = false }
        for c in [Case(state: "review", resumable: true, pane: false, shown: true),
                  Case(state: "blocked", resumable: true, pane: false, shown: true, filled: true),
                  Case(state: "review", resumable: false, pane: false, shown: false),
                  Case(state: "blocked", resumable: false, pane: false, shown: false),
                  Case(state: "review", resumable: true, pane: true, shown: false),
                  Case(state: "running", resumable: true, pane: false, shown: false),
                  Case(state: "review", resumable: true, pane: true, shown: true, timedOut: true, filled: true),
                  Case(state: "review", resumable: false, pane: true, shown: false, timedOut: true)] {
            let what = "\(c)"
            let d = Daemon()
            var it: [String: Any] = ["id": "q3", "state": c.state, "title": "Parse", "reason": "the worker's session is gone",
                                     "checks": "pass"]
            if c.resumable { it["resumable"] = true } else { it["resume_note"] = "retry it instead" }
            if c.pane { it["pane"] = pane }
            if c.timedOut { it["timed_out"] = "3h" }
            d.items = [it]
            let (vc, _) = panel(d)
            open(vc, "q3")
            XCTAssertEqual(buttons(vc).filter { $0.title == "Resume" }.count, c.shown ? 1 : 0, what)
            XCTAssertEqual(button(vc, "Drop") != nil, c.state != "running", what)
            guard c.shown else { continue }
            let resume = try XCTUnwrap(button(vc, "Resume"))
            XCTAssertEqual(resume.isPrimary, c.filled, what)
            XCTAssertEqual(button(vc, "Retry")?.isPrimary, false, what)
            XCTAssertEqual(resume.toolTip, c.timedOut
                ? "Stopped at its time limit: carry on in its own conversation, worktree and sandbox, with a new limit"
                : "Its worker's session ended: start it again in its own conversation, worktree and sandbox", what)
            try save(vc, "resume-\(c.state)\(c.timedOut ? "-timed-out" : "")")
            d.hold = "queue_resume"
            try click(vc, "Resume")
            XCTAssertEqual(vc.notice, "Resuming q3's worker\u{2026}")
            XCTAssertEqual(d.asked("queue_resume") as NSArray, [["action": "queue_resume", "id": "q3", "cwd": "/r/repo"]])
            d.answer(["ok": true, "result": ["id": "q3", "state": "running", "resumed": true]])
            XCTAssertEqual(vc.notice, "Resumed q3's worker in its conversation.")
        }
    }

    /// Resume is the one filled button where there's no pane to answer in.
    func testABlockedItemWithNoPaneHasOnlyResumeFilled() throws {
        for more in [["blocked_kind": "question", "question": "Which?", "question_at": "a"],
                     ["blocked_kind": "sandbox", "question": "sandbox denied: /opt/x"],
                     ["blocked_kind": "sandbox", "denied_host": "example.com:443"], ["blocked_kind": "login"]] {
            for resumable in [true, false] {
                let d = Daemon()
                d.items = [["id": "q3", "state": "blocked", "title": "Parse", "reason": "Which?", "resumable": resumable]
                    .merging(more) { $1 }]
                let (vc, _) = panel(d)
                let card = try XCTUnwrap(vc.model.view["needs"]?.arrayValue?.first?.objectValue)
                let onCard = vc.needsActions(card).compactMap { $0 as? QueueActionButton }
                XCTAssertEqual(onCard.map(\.title), resumable ? ["Resume", "Retry"] : ["Retry"], "\(more)")
                XCTAssertEqual(onCard.map(\.isPrimary), resumable ? [true, false] : [true], "\(more)")
                open(vc, "q3")
                let filled = buttons(vc).filter(\.isPrimary).map(\.title)
                if resumable { XCTAssertEqual(filled, ["Resume"], "\(more)") } else { XCTAssertFalse(filled.contains("Resume"), "\(more)") }
            }
        }
    }

    // MARK: - Overrule…

    private func answered(_ id: String = "q5", state: String = "running") -> [String: Any] {
        ["id": id, "state": state, "title": "Phase 2", "pane": pane, "answers": [
            ["by": "Cortland", "kind": "fallback", "text": "Not asked the lead: its pane is closed"],
            ["by": "lead", "kind": "answer", "question": "Merge phase 1 from the card?",
             "text": "No: the queue never merges; your branch stacks on phase 1's."],
        ] as [[String: Any]]]
    }

    /// Linux's queueOverruleOnlyWhileItWorks.
    func testOverruleShowsOnlyWhileItWorksOnALeadsAnswer() throws {
        let yours: [[String: Any]] = [["by": "you", "kind": "answer", "text": "Blue."], ["by": "lead", "kind": "escalate", "text": "Yours."]]
        for state in ["running", "blocked", "checking", "review", "done"] {
            let d = Daemon()
            var mine = answered("q6", state: state)
            mine["answers"] = yours
            d.items = [answered(state: state), mine]
            let (vc, _) = panel(d)
            open(vc, "q5")
            XCTAssertTrue(labels(vc).contains { $0.stringValue.hasPrefix("Answered by lead: ") }, state)
            XCTAssertEqual(button(vc, overrule) != nil, ["running", "blocked"].contains(state), state)
            open(vc, "q6")
            XCTAssertTrue(labels(vc).contains { $0.stringValue == "Answered by you: Blue." }, state)
            XCTAssertNil(button(vc, overrule), "\(state): no answer of the lead's")
            vc.openDrawer("q5", readOnly: true)
            settle(vc)
            XCTAssertNil(button(vc, overrule), "\(state), read only")
        }
    }

    /// Linux's queueDrawerShowsTheLeadsAnswers, and what's sent.
    func testTheAnswersSayWhoseTheyAreAndACorrectionIsSent() throws {
        let d = Daemon()
        var it = answered()
        it["answers"] = (it["answers"] as! [[String: Any]]) + [
            ["by": "you", "kind": "answer", "text": "Blue."],
            ["by": "you", "kind": "answer", "drafted_by": "claude", "text": "Green."],
            ["by": "lead", "kind": "escalate", "question": String(repeating: "A long question. ", count: 40), "text": "It's yours to decide."],
            ["by": "you", "kind": "overrule", "text": "Stack on main."],
        ]
        d.items = [it]
        let (vc, _) = panel(d)
        open(vc, "q5")
        let said = labels(vc)
        for text in ["Answered by lead: No: the queue never merges; your branch stacks on phase 1's.", "Asked: Merge phase 1 from the card?",
                     "Answered by you: Blue.", "Answered by you, drafted by claude: Green.", "Escalated by lead: It's yours to decide.",
                     "Overruled by you: Stack on main."] {
            XCTAssertTrue(said.contains { $0.stringValue == text }, text)
        }
        XCTAssertFalse(said.contains { $0.stringValue.contains("Not asked the lead") }, "a fallback isn't an answer")
        func isBold(_ prefix: String) throws -> Bool {
            let font = try XCTUnwrap(said.first { $0.stringValue.hasPrefix(prefix) }?.font)
            return font == NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        }
        XCTAssertTrue(try isBold("Overruled by you"))
        XCTAssertFalse(try isBold("Answered by lead"))
        for asked in said.filter({ $0.stringValue.hasPrefix("Asked: ") }) {
            XCTAssertEqual(asked.maximumNumberOfLines, 3)
            XCTAssertEqual(asked.textColor, AppTheme.secondaryText)
        }
        try save(vc, "answers")

        try click(vc, overrule)
        XCTAssertNil(button(vc, overrule), "the box is in its place")
        let box = try XCTUnwrap(vc.correctionBox)
        XCTAssertEqual(box.textView.placeholder, "Your correction: the worker gets it as overruling the lead\u{2026}")
        XCTAssertTrue(vc.view.window?.firstResponder === box.textView, "with the cursor in it")
        XCTAssertEqual(button(vc, "Send correction")?.isPrimary, true)
        try save(vc, "overrule-empty")

        // Empty: nothing is sent, and the cursor is there.
        box.textView.insertText("  \n", replacementRange: NSRange(location: NSNotFound, length: 0))
        vc.view.window?.makeFirstResponder(nil)
        try click(vc, "Send correction")
        XCTAssertTrue(d.asked("queue_overrule").isEmpty)
        XCTAssertTrue(vc.view.window?.firstResponder === box.textView)

        box.textView.insertText("Merge it yourself first, then rebase. ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try save(vc, "overrule-typed")
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(box.textView.performKeyEquivalent(with: key))
        settle(vc)
        XCTAssertEqual(d.asked("queue_overrule") as NSArray, [["action": "queue_overrule", "id": "q5", "cwd": "/r/repo",
                                                               "text": "Merge it yourself first, then rebase."]])
        XCTAssertEqual(vc.notice, "Sent to the worker as a correction.")
        XCTAssertNil(vc.correctionBox)
        XCTAssertNotNil(button(vc, overrule))

        // Cancel drops the text.
        try click(vc, overrule)
        vc.correctionBox?.textView.insertText("No", replacementRange: NSRange(location: NSNotFound, length: 0))
        try click(vc, "Cancel")
        XCTAssertNil(vc.correctionBox)
        try click(vc, overrule)
        XCTAssertEqual(vc.correctionBox?.text, "")
        XCTAssertEqual(d.asked("queue_overrule").count, 1)
    }

    func testAHalfTypedCorrectionStays() throws {
        let d = Daemon(), boxes = QueueAnswerBoxes()
        d.items = [answered(), answered("q6")]
        let (vc, _) = panel(d, boxes: boxes)
        open(vc, "q5")
        try click(vc, overrule)
        let box = try XCTUnwrap(vc.correctionBox)
        box.textView.insertText("Merge it", replacementRange: NSRange(location: NSNotFound, length: 0))
        box.textView.setSelectedRange(NSRange(location: 5, length: 0))

        // A rebuild: the same box, with its cursor.
        d.items[0]["title"] = "Phase two"
        refresh(vc)
        XCTAssertTrue(labels(vc).contains { $0.stringValue == "Phase two" })
        XCTAssertTrue(vc.correctionBox === box)
        XCTAssertTrue(vc.view.window?.firstResponder === box.textView)
        XCTAssertEqual(box.textView.selectedRange().location, 5)

        // Another item, which has none, and back.
        open(vc, "q6")
        XCTAssertNil(vc.correctionBox)
        XCTAssertNil(box.view.superview)
        XCTAssertNotNil(button(vc, overrule))
        open(vc, "q5")
        XCTAssertEqual(vc.correctionBox?.text, "Merge it")

        // The same id in another repository has its own.
        vc.model.follow(directory: "/r/other", paneId: "")
        refresh(vc)
        open(vc, "q5")
        XCTAssertNil(vc.correctionBox)
        vc.model.follow(directory: "/r/repo", paneId: "")
        refresh(vc)
        open(vc, "q5")
        XCTAssertEqual(vc.correctionBox?.text, "Merge it")

        // A failed send: the box, its text and why.
        d.hold = "queue_overrule"
        try click(vc, "Send correction")
        XCTAssertEqual(button(vc, "Send correction")?.isEnabled, false)
        d.answer(["ok": false, "error": "q5's worker isn't running: retry it"])
        settle(vc)
        XCTAssertEqual(vc.notice, "q5's worker isn't running: retry it")
        XCTAssertEqual(vc.correctionBox?.text, "Merge it")
        XCTAssertEqual(button(vc, "Send correction")?.isEnabled, true)
        try save(vc, "overrule-failed")

        // The same drawer in another panel: the box stays where you type, until you press Overrule… there.
        let (other, _) = panel(d, boxes: boxes)
        open(other, "q5")
        refresh(other)
        XCTAssertNil(other.correctionBox)
        XCTAssertTrue(vc.correctionBox === box)
        try click(other, overrule)
        XCTAssertEqual(other.correctionBox?.text, "Merge it")
        XCTAssertNil(vc.correctionBox)
        XCTAssertNotNil(button(vc, overrule))
        XCTAssertTrue(box.view.window === other.view.window)
    }

    // MARK: - Add fix

    func testAddFixIsInTheMenuInReviewAndDone() throws {
        for state in ["draft", "ready", "running", "checking", "blocked", "stale", "review", "done", "dropped"] {
            let d = Daemon()
            d.items = [["id": "q7", "state": state, "title": "Read tokens"]]
            let (vc, spy) = panel(d)
            var opened: [NSMenu] = []
            vc.popUp = { menu, _ in opened.append(menu) }
            open(vc, "q7")
            let takesFix = ["review", "done"].contains(state)
            if state == "dropped" {
                XCTAssertNil(button(vc, "\u{22EF}"))
                continue
            }
            // The lead's panes aren't read yet.
            d.hold = "queue_lead_panes"
            try click(vc, "\u{22EF}")
            XCTAssertEqual(opened.count, takesFix ? 1 : 0, "\(state): Add fix doesn't wait for them")
            XCTAssertEqual(d.asked("queue_lead_panes").count, state == "done" ? 0 : 1, state)
            if state == "review" { XCTAssertNil(opened.first?.items.first?.submenu) }
            if state != "done" { d.answer(["ok": true, "result": ["panes": [["pane": "p2", "label": "Plan"]]]]) }
            XCTAssertEqual(opened.count, 1, state)
            let menu = try XCTUnwrap(opened.first)
            XCTAssertEqual(menu.items.map(\.title), state == "done" ? ["Add fix"] : takesFix ? ["Change lead", "Add fix"] : ["Change lead"], state)
            if state != "done" { XCTAssertNotNil(menu.items.first?.submenu, state) }
            guard takesFix else { continue }

            // An error is said, and nothing opens.
            let fix = menu.items.count - 1
            d.replies["queue_add"] = ["ok": false, "error": "No queue item q7"]
            menu.performActionForItem(at: fix)
            XCTAssertEqual(vc.notice, "No queue item q7")
            XCTAssertEqual(vc.drawerId, "q7")
            XCTAssertEqual(spy.files, [])

            d.items.append(["id": "q8", "state": "draft", "title": "Fix: Read tokens", "fix_of": "q7"])
            d.replies["queue_add"] = ["ok": true, "result": ["id": "q8", "state": "draft", "file": "/r/repo/.cortland/queue/q8.md"]]
            menu.performActionForItem(at: fix)
            settle(vc)
            XCTAssertEqual(d.asked("queue_add").last as NSDictionary?,
                           ["action": "queue_add", "fix_of": "q7", "cwd": "/r/repo",
                            "text": "Describe the bug found in q7 (Read tokens) and how to tell it's fixed."])
            XCTAssertEqual(vc.drawerId, "q8")
            XCTAssertEqual(vc.drawerItem?["title"]?.stringValue, "Fix: Read tokens")
            XCTAssertEqual(spy.files, ["/r/repo/.cortland/queue/q8.md"])

            vc.openDrawer("q7", readOnly: true)
            settle(vc)
            XCTAssertNil(button(vc, "\u{22EF}"), "\(state), read only")
        }
    }
}
