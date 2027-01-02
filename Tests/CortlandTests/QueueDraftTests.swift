import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// A blocked question's card while an agent drafts its answer and once it has:
/// what it says, its buttons, and the answer box in the item's drawer: what
/// it opens with, what it sends, and that what you type stays.
@MainActor
final class QueueDraftTests: XCTestCase {
    private static let pane = "3F2504E0-4F89-41D3-9A0C-0305E82C3301"
    private static let green: [String: Any] = ["state": "in", "by": "claude", "text": "Green, as the spec's mockup shows.",
                                               "why": "The mockup in the spec is green."]

    /// A cortlandd with one blocked question. Its replies come at once, or when
    /// the test says so for the actions in `held`.
    @MainActor
    private final class Daemon {
        var item: [String: Any] = ["id": "q2", "state": "blocked", "blocked_kind": "question", "title": "Restyle the button",
                                   "reason": "Which colour should the button be?", "pane": QueueDraftTests.pane]
        /// More items in the list, by id in queue_show.
        var others: [[String: Any]] = []
        /// Which question it waits on: only queue_show has it.
        var questionAt = "t1"
        var message: [String: Any] = ["ok": true, "result": [:] as [String: Any]]
        var draft: [String: Any]?
        /// The lead's escalation of the question: only queue_show has it.
        var advice: [String: Any]?
        /// The question queue_show has, when it isn't the list's.
        var shownReason: String?
        var ask: [String: Any] = ["ok": true, "result": ["id": "q2", "asked": "claude"]]
        var held: Set<String> = []
        private(set) var waiting: [() -> Void] = []
        private(set) var asked: [[String: Any]] = []

        func asked(_ action: String) -> [[String: Any]] { asked.filter { $0["action"] as? String == action } }
        func release() {
            let all = waiting
            waiting = []
            all.forEach { $0() }
        }

        /// Answers the held request at `i` alone.
        func release(_ i: Int) { waiting.remove(at: i)() }

        private func answer(_ action: String, _ request: [String: Any]) -> [String: Any] {
            switch action {
            case "queue_list":
                return ["ok": true, "result": ["root": "/r/repo", "items": [item] + others, "stacks": [], "proposals": [], "errors": []] as [String: Any]]
            case "queue_status":
                return ["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]]
            case "queue_show":
                if let other = others.first(where: { $0["id"] as? String == request["id"] as? String }) {
                    return ["ok": true, "result": ["item": other]]
                }
                var it = item
                if it["state"] as? String == "blocked" { it["question_at"] = questionAt }
                if let draft { it["draft"] = draft }
                if let advice { it["lead_advice"] = advice }
                if let shownReason { it["reason"] = shownReason }
                return ["ok": true, "result": ["item": it]]
            case "queue_ask_agent": return ask
            case "pane_message": return message
            default: return ["ok": true, "result": [:] as [String: Any]]
            }
        }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? ""
                    // Read when it's asked, as cortlandd would.
                    let r = self.answer(action, request)
                    if self.held.contains(action) { self.waiting.append { reply(r) } } else { reply(r) }
                }
            }
        }
    }

    private var windows: [NSWindow] = []
    /// Kept as long as their panels, whose refreshes still ask them.
    private var daemons: [Daemon] = []
    private var said: [String] = []

    override func tearDown() async throws {
        windows = []
        daemons = []
        setSize(13)
    }

    private func setSize(_ size: Double) {
        var config = Config()
        config.sidebar = SidebarConfig(fontSize: size)
        SidebarText.loadFromConfig(config)
    }

    private func panel(_ d: Daemon, wide: Bool = false, observeEvents: Bool = false,
                       boxes: QueueAnswerBoxes = QueueAnswerBoxes()) -> QueuePanelViewController {
        let m = QueuePanelModel(send: d.send, observeEvents: observeEvents)
        m.debounce = 0
        let vc = QueuePanelViewController(model: m, inTab: wide, boxes: boxes)
        let size = NSSize(width: wide ? 1000 : 320, height: wide ? 460 : 520)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        vc.say = { [weak self] text, _ in self?.said.append(text) }
        vc.askText = { _, _, _ in
            XCTFail("a question is answered in the drawer, not in a dialog")
            return nil
        }
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        settle(vc)
        return vc
    }

    private func settle(_ vc: QueuePanelViewController) {
        for _ in 0..<5 {
            vc.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
    }

    private func labels(_ vc: QueuePanelViewController) -> [String] {
        SidebarPanelFixtures.all(vc.view, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    private func card(_ vc: QueuePanelViewController) -> [String: JSONValue] {
        vc.model.view["needs"]?.arrayValue?.first?.objectValue ?? [:]
    }

    private func buttons(_ vc: QueuePanelViewController) -> [String] {
        vc.needsActions(card(vc)).compactMap { ($0 as? NSButton)?.title }
    }

    private func click(_ vc: QueuePanelViewController, _ title: String) throws {
        try XCTUnwrap(SidebarPanelFixtures.all(vc.view, NSButton.self).first { $0.title == title }, title).performClick(nil)
    }

    /// Clicks Answer… and sends `text` from the box (nil closes the drawer).
    /// What the box opened with.
    private func answer(_ vc: QueuePanelViewController, _ text: String?, button: String = "Answer\u{2026}") throws -> String? {
        try click(vc, button)
        let box = try XCTUnwrap(vc.answerBox)
        XCTAssertTrue(vc.view.window?.firstResponder === box.textView, "the box has the focus")
        let opened = box.text
        if let text {
            type(vc, text)
            try clickInDrawer(vc, "Send answer")
        }
        vc.closeDrawer()
        return opened
    }

    /// Replaces what's in the box, as selecting it all and typing does.
    private func type(_ vc: QueuePanelViewController, _ text: String) {
        guard let view = vc.answerBox?.textView else { return XCTFail("no box") }
        view.insertText(text, replacementRange: NSRange(location: 0, length: (view.string as NSString).length))
    }

    private func inDrawer<T: NSView>(_ vc: QueuePanelViewController, _ kind: T.Type) -> [T] {
        vc.answerBox?.view.superview.map { SidebarPanelFixtures.all($0, kind) } ?? []
    }

    private func drawerLabels(_ vc: QueuePanelViewController) -> [String] { inDrawer(vc, NSTextField.self).map(\.stringValue) }

    /// The drawer's buttons of the answer section.
    private func boxButtons(_ vc: QueuePanelViewController) -> [String] {
        let known = ["Send answer", "Ask an agent", "Put mine back", "Use this draft", "Use this reply", "Edit the advice", "Ask for a draft"]
        return inDrawer(vc, NSButton.self).filter { known.contains($0.title) || $0.identifier?.rawValue == "queueAnswerMore" }.map(\.title)
    }

    private func clickInDrawer(_ vc: QueuePanelViewController, _ title: String) throws {
        try XCTUnwrap(inDrawer(vc, NSButton.self).first { $0.title == title }, title).performClick(nil)
    }

    private let mentions = ["Asked ", "Drafted by ", "Why: ", "says it's yours", "closed with no draft"]
    private func draftLines(_ vc: QueuePanelViewController) -> [String] {
        labels(vc).filter { l in mentions.contains { l.contains($0) } }
    }

    // MARK: - Each state

    func testWithNoDraftTheCardTheBoxAndTheMessageAreAsBefore() throws {
        let d = Daemon()
        for wide in [false, true] {
            let vc = panel(d, wide: wide)
            XCTAssertEqual(draftLines(vc), [])
            XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Ask an agent", "Open", "Retry"])
            XCTAssertEqual(try answer(vc, "Blue."), "")
            XCTAssertEqual(d.asked("pane_message").last as NSDictionary?,
                           ["action": "pane_message", "pane_id": Self.pane, "text": "Blue."] as NSDictionary)
        }
    }

    func testTheClickSaysItAskedBeforeCortlanddAnswersAndASecondClickCant() throws {
        let d = Daemon()
        let vc = panel(d)
        d.held = ["queue_ask_agent"]
        try click(vc, "Ask an agent")
        XCTAssertEqual(d.asked("queue_ask_agent").last as NSDictionary?,
                       ["action": "queue_ask_agent", "id": "q2", "cwd": "/r/repo"] as NSDictionary)
        XCTAssertEqual(draftLines(vc), ["Asked an agent to draft an answer"])
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Open", "Retry"])
        vc.askAgent("q2", another: false)
        XCTAssertEqual(d.asked("queue_ask_agent").count, 1)
        // A refresh meanwhile, read before the ask took, doesn't bring the button back.
        vc.model.refresh()
        XCTAssertEqual(draftLines(vc), ["Asked an agent to draft an answer"])
        d.draft = ["state": "asking", "by": "claude"]
        d.release()
        XCTAssertEqual(draftLines(vc), ["Asked claude to draft an answer"])
        settle(vc)
        XCTAssertEqual(draftLines(vc), ["Asked claude to draft an answer"])
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Open", "Retry"])
        XCTAssertEqual(try answer(vc, nil), "")
        XCTAssertEqual(d.asked("pane_message").count, 0)
        XCTAssertEqual(said, [])
    }

    func testARefreshReadBeforeTheAskDoesntUndoIt() throws {
        let d = Daemon()
        let vc = panel(d)
        d.held = ["queue_show"]
        vc.model.refresh()
        d.draft = ["state": "asking", "by": "claude"]
        try click(vc, "Ask an agent")
        d.held = []
        d.release()
        XCTAssertEqual(draftLines(vc), ["Asked claude to draft an answer"])
        settle(vc)
        XCTAssertEqual(draftLines(vc), ["Asked claude to draft an answer"])
    }

    func testAFailedAskIsSaidAndOfferedAgain() throws {
        let d = Daemon()
        d.ask = ["ok": false, "error": "Couldn't open an agent's pane"]
        let vc = panel(d)
        try click(vc, "Ask an agent")
        settle(vc)
        XCTAssertEqual(said, ["Couldn't open an agent's pane"])
        XCTAssertEqual(draftLines(vc), [])
        XCTAssertTrue(buttons(vc).contains("Ask an agent"))
    }

    func testADraftShowsFillsTheBoxAndIsNamedInTheMessage() throws {
        let d = Daemon()
        d.draft = Self.green
        for wide in [false, true] {
            let vc = panel(d, wide: wide)
            XCTAssertEqual(draftLines(vc), ["Drafted by claude: edit it, then send", "Why: The mockup in the spec is green."])
            XCTAssertTrue(labels(vc).contains("Green, as the spec's mockup shows."))
            XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Get a second opinion", "Open", "Retry"])
            let before = d.asked("pane_message").count
            XCTAssertEqual(try answer(vc, nil), "Green, as the spec's mockup shows.")
            XCTAssertEqual(d.asked("pane_message").count, before, "nothing goes until it's sent")
            XCTAssertEqual(try answer(vc, "Green, but darker."), "Green, as the spec's mockup shows.")
            XCTAssertEqual(d.asked("pane_message").last as NSDictionary?,
                           ["action": "pane_message", "pane_id": Self.pane, "text": "Green, but darker.",
                            "queue_draft": "q2", "queue_draft_by": "claude"] as NSDictionary)
        }
    }

    func testYoursToDecideOpensAnEmptyBox() throws {
        let d = Daemon()
        d.draft = ["state": "in", "by": "lead", "yours": "It's a brand choice."]
        let vc = panel(d)
        XCTAssertEqual(draftLines(vc), ["The lead says it's yours to decide: It's a brand choice."])
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Get a second opinion", "Open", "Retry"])
        XCTAssertEqual(try answer(vc, "Blue."), "")
        XCTAssertEqual(d.asked("pane_message").last as NSDictionary?,
                       ["action": "pane_message", "pane_id": Self.pane, "text": "Blue."] as NSDictionary)
    }

    func testAPaneThatClosedWithNoDraftIsSaidAndCanBeAskedAgain() throws {
        let d = Daemon()
        d.draft = ["state": "gone", "by": "claude"]
        let vc = panel(d)
        XCTAssertEqual(draftLines(vc), ["Claude's pane closed with no draft"])
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Ask an agent", "Open", "Retry"])
        XCTAssertEqual(try answer(vc, nil), "")
    }

    func testAPaneClosingWhileItsAskedRefreshesTheCard() {
        let d = Daemon()
        d.draft = ["state": "asking", "by": "claude"]
        let vc = panel(d, observeEvents: true)
        XCTAssertEqual(draftLines(vc), ["Asked claude to draft an answer"])
        d.draft = ["state": "gone", "by": "claude"]
        NotificationCenter.default.post(name: .workerDeskChanged, object: nil)
        settle(vc)
        XCTAssertEqual(draftLines(vc), ["Claude's pane closed with no draft"])
        let lists = d.asked("queue_list").count
        NotificationCenter.default.post(name: .workerDeskChanged, object: nil)
        settle(vc)
        XCTAssertEqual(d.asked("queue_list").count, lists, "nobody is asked: other panes don't refresh it")
    }

    func testASecondOpinionKeepsTheEarlierDraftUntilItHasItsOwn() throws {
        let d = Daemon()
        d.draft = Self.green
        let vc = panel(d)
        let kept = ["Drafted by claude: edit it, then send", "Why: The mockup in the spec is green."]
        let earlier: [[String: Any]] = [["by": "opus", "text": "Red.", "why": "Older."], Self.green.filter { $0.key != "state" }]
        d.draft = ["state": "asking", "by": "codex", "earlier": earlier]
        d.ask = ["ok": true, "result": ["asked": "codex"]]
        try click(vc, "Get a second opinion")
        XCTAssertEqual(d.asked("queue_ask_agent").last as NSDictionary?,
                       ["action": "queue_ask_agent", "id": "q2", "another": true, "cwd": "/r/repo"] as NSDictionary)
        XCTAssertEqual(draftLines(vc), kept + ["Asked codex to draft an answer"])
        settle(vc)
        XCTAssertEqual(draftLines(vc), kept + ["Asked codex to draft an answer"])
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Open", "Retry"])

        // It ends with no draft: the newest earlier one still fills the box.
        d.draft = ["state": "gone", "by": "codex", "earlier": earlier]
        vc.model.refresh()
        XCTAssertEqual(draftLines(vc), kept + ["Codex's pane closed with no draft"])
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Get a second opinion", "Open", "Retry"])
        XCTAssertEqual(try answer(vc, "Green."), "Green, as the spec's mockup shows.")
        // It asks again (an answered question's box takes no more drafts).
        d.questionAt = "t2"
        XCTAssertEqual(d.asked("pane_message").last?["queue_draft_by"] as? String, "claude")

        // Its own draft is in: that one.
        d.draft = ["state": "in", "by": "codex", "text": "Teal.", "why": "Contrast.", "earlier": earlier]
        vc.model.refresh()
        XCTAssertEqual(draftLines(vc), ["Drafted by codex: edit it, then send", "Why: Contrast."])
        XCTAssertEqual(try answer(vc, "Teal."), "Teal.")
        XCTAssertEqual(d.asked("pane_message").last?["queue_draft_by"] as? String, "codex")
    }

    func testAnOlderQuestionsDraftNeverFillsTheBoxForANewOne() throws {
        let d = Daemon()
        d.draft = Self.green
        let vc = panel(d)
        // cortlandd has no draft for the new question.
        d.item["reason"] = "Which font?"
        d.questionAt = "t2"
        d.draft = nil
        vc.model.refresh()
        XCTAssertEqual(draftLines(vc), [])
        XCTAssertEqual(try answer(vc, nil), "")
        // The question changed between the list and the draft's read: left out
        // of the card. The drawer shows the newer question, with its own draft.
        d.draft = Self.green
        d.questionAt = "t3"
        d.shownReason = "Which size?"
        vc.model.refresh()
        XCTAssertEqual(draftLines(vc), [])
        try click(vc, "Answer\u{2026}")
        XCTAssertTrue(drawerLabels(vc).contains("Which size?"))
        XCTAssertEqual(vc.answerBox?.text, "Green, as the spec's mockup shows.")
    }

    func testOnlyQuestionsThatAreYoursAreLookedUp() {
        let d = Daemon()
        d.item["blocked_kind"] = "prompt"
        _ = panel(d)
        d.item["blocked_kind"] = "question"
        d.item["lead_asked"] = "2026-12-21T10:00:00Z"
        _ = panel(d)
        XCTAssertEqual(d.asked("queue_show").count, 0)
    }

    // MARK: - The box in the drawer

    func testTypedTextFocusSelectionAndUndoSurviveRebuilds() throws {
        let d = Daemon()
        let vc = panel(d)
        try click(vc, "Answer\u{2026}")
        let view = try XCTUnwrap(vc.answerBox?.textView)
        let window = try XCTUnwrap(vc.view.window)
        let long = (1...40).map { "Line \($0) of my answer." }.joined(separator: "\n")
        type(vc, long)
        settle(vc)
        view.setSelectedRange(NSRange(location: 12, length: 5))
        let clip = try XCTUnwrap(view.enclosingScrollView?.contentView)
        clip.scroll(to: NSPoint(x: 0, y: 90))
        // A new width or font lays the lines out anew: AppKit then keeps the line at the top,
        // but moves by up to a line each time, so each is checked from where the last left it.
        var top: CGFloat = 90
        func check(_ what: String, within: CGFloat = 0) {
            settle(vc)
            XCTAssertTrue(vc.answerBox?.textView === view, what)
            XCTAssertTrue(window.firstResponder === view, what)
            XCTAssertEqual(view.string, long, what)
            XCTAssertEqual(view.selectedRange(), NSRange(location: 12, length: 5), what)
            XCTAssertEqual(clip.bounds.minY, top, accuracy: within, what)
            top = clip.bounds.minY
        }
        vc.model.refresh()
        check("a refresh")
        vc.showNotice("Something else happened, said in a line that wraps in the sidebar.", isError: true)
        check("a notice")
        NotificationCenter.default.post(name: .themeDidChange, object: nil)
        check("a theme change")
        window.setContentSize(NSSize(width: 300, height: 500))
        check("a resize", within: 20)
        window.setContentSize(NSSize(width: 1000, height: 500))
        check("a resize to the wide layout", within: 20)
        window.setContentSize(NSSize(width: 320, height: 520))
        check("and back", within: 20)
        XCTAssertTrue(view.undoManager?.canUndo == true)
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "")
        view.undoManager?.redo()
        XCTAssertEqual(view.string, long)
    }

    func testAnInputMethodsHalfTypedTextSurvivesARebuildAndADraft() throws {
        let d = Daemon()
        let vc = panel(d)
        try click(vc, "Answer\u{2026}")
        let view = try XCTUnwrap(vc.answerBox?.textView)
        view.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        d.draft = Self.green
        vc.model.refresh()
        settle(vc)
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.markedRange(), NSRange(location: 0, length: 2))
        XCTAssertEqual(view.string, "ka")
    }

    /// A notice above the box doesn't move it on screen while you type.
    func testTheBoxStaysWhereItIsWhileYouType() throws {
        let d = Daemon()
        d.item["question"] = Array(repeating: "A long question that takes a good many lines to ask.", count: 20).joined(separator: "\n")
        let vc = panel(d)
        try click(vc, "Answer\u{2026}")
        settle(vc)
        let box = try XCTUnwrap(vc.answerBox?.view)
        let send = try XCTUnwrap(inDrawer(vc, NSButton.self).first { $0.title == "Send answer" })
        let shown = try XCTUnwrap(box.enclosingScrollView?.contentView)
        for v in [box, send] {
            XCTAssertTrue(shown.bounds.contains(v.convert(v.bounds, to: shown)), "the box and Send answer are in view")
        }
        let before = box.convert(box.bounds, to: nil).maxY
        vc.showNotice("A notice", isError: true)
        settle(vc)
        XCTAssertEqual(box.convert(box.bounds, to: nil).maxY, before, accuracy: 1)
    }

    func testADraftThatArrivesFillsAnEmptyBoxOnceAndNeverATypedOne() throws {
        let d = Daemon()
        let vc = panel(d)
        vc.openDrawer("q2")
        let box = try XCTUnwrap(vc.answerBox)
        XCTAssertEqual(boxButtons(vc), ["Send answer", "Ask an agent"])
        XCTAssertTrue(drawerLabels(vc).contains("Your answer"))
        d.draft = Self.green
        vc.model.refresh()
        XCTAssertEqual(box.text, "Green, as the spec's mockup shows.")
        XCTAssertTrue(drawerLabels(vc).contains("Drafted by claude: edit it, then send"))
        XCTAssertTrue(drawerLabels(vc).contains("Why: The mockup in the spec is green."))
        XCTAssertEqual(boxButtons(vc), ["Send answer", "\u{22EF}"])
        // Emptied: it doesn't come back by itself, but it's offered.
        type(vc, "")
        vc.model.refresh()
        XCTAssertEqual(box.text, "")
        XCTAssertTrue(drawerLabels(vc).contains("Your answer"))
        XCTAssertTrue(drawerLabels(vc).contains("Draft by claude"))
        // Typed: a new draft is offered, and goes in only when you say so.
        type(vc, "Mine.")
        d.draft = ["state": "in", "by": "codex", "text": "Teal.", "why": "Contrast.", "earlier": [Self.green]]
        vc.model.refresh()
        XCTAssertEqual(box.text, "Mine.")
        XCTAssertTrue(drawerLabels(vc).contains("Draft by codex"))
        XCTAssertEqual(boxButtons(vc), ["Use this draft", "Use this draft", "Send answer", "\u{22EF}"])
        try clickInDrawer(vc, "Use this draft")
        XCTAssertEqual(box.text, "Green, as the spec's mockup shows.")
        XCTAssertTrue(boxButtons(vc).contains("Put mine back"))
        // Another draft over that one: mine still comes back.
        try clickInDrawer(vc, "Use this draft")
        XCTAssertEqual(box.text, "Teal.")
        try clickInDrawer(vc, "Put mine back")
        XCTAssertEqual(box.text, "Mine.")
        XCTAssertFalse(boxButtons(vc).contains("Put mine back"))
        XCTAssertTrue(drawerLabels(vc).contains("Your answer"))
    }

    func testAskingFromTheDrawerWithTheBoxEmptiedLetsTheDraftIn() throws {
        let d = Daemon()
        d.draft = Self.green
        let vc = panel(d)
        vc.openDrawer("q2")
        let box = try XCTUnwrap(vc.answerBox)
        type(vc, "")
        d.held = ["queue_ask_agent"]
        let menu = vc.answerMenu("q2")
        XCTAssertEqual(menu.items.map(\.title), ["Get a second opinion"])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(d.asked("queue_ask_agent").last as NSDictionary?,
                       ["action": "queue_ask_agent", "id": "q2", "another": true, "cwd": "/r/repo"] as NSDictionary)
        XCTAssertTrue(drawerLabels(vc).contains("Asking for a draft\u{2026}"))
        XCTAssertFalse(boxButtons(vc).contains("\u{22EF}"))
        d.draft = ["state": "asking", "by": "claude", "earlier": [Self.green]]
        d.release()
        let working = "Asked claude to draft an answer: it's working on it, and its draft shows here."
        XCTAssertTrue(drawerLabels(vc).contains(working), "\(drawerLabels(vc))")
        settle(vc)
        XCTAssertTrue(drawerLabels(vc).contains(working))
        XCTAssertEqual(box.text, "", "the earlier draft had its turn")
        d.draft = ["state": "gone", "by": "claude", "earlier": [Self.green]]
        vc.model.refresh()
        XCTAssertTrue(drawerLabels(vc).contains("Claude's pane closed before it drafted an answer."))
        XCTAssertTrue(boxButtons(vc).contains("\u{22EF}"))
        d.draft = ["state": "in", "by": "codex", "text": "Teal.", "why": "Contrast.", "earlier": [Self.green]]
        vc.model.refresh()
        XCTAssertEqual(box.text, "Teal.")
    }

    func testAFailedAskInTheDrawerIsSaidByTheBox() throws {
        let d = Daemon()
        d.ask = ["ok": false, "error": "Couldn't open an agent's pane"]
        let vc = panel(d)
        vc.openDrawer("q2")
        try clickInDrawer(vc, "Ask an agent")
        settle(vc)
        XCTAssertTrue(drawerLabels(vc).contains("Couldn't open an agent's pane"))
        XCTAssertTrue(boxButtons(vc).contains("Ask an agent"))
    }

    func testTheSameWordsAskedAgainAreANewQuestion() throws {
        let d = Daemon()
        d.draft = Self.green
        let vc = panel(d)
        vc.openDrawer("q2")
        let box = try XCTUnwrap(vc.answerBox)
        XCTAssertEqual(box.text, "Green, as the spec's mockup shows.")
        // An unedited draft goes with its question.
        d.questionAt = "t2"
        d.draft = nil
        vc.model.refresh()
        XCTAssertEqual(box.text, "")
        XCTAssertTrue(drawerLabels(vc).contains("Your answer"))
        // The same draft, for this one.
        d.draft = Self.green
        vc.model.refresh()
        XCTAssertEqual(box.text, "Green, as the spec's mockup shows.")
        // Edited: it stays, and says it's old. It's no longer the draft's.
        type(vc, "Green, but darker.")
        d.questionAt = "t3"
        d.draft = nil
        vc.model.refresh()
        let old = "You wrote this before the worker's latest question: check it before you send"
        XCTAssertEqual(box.text, "Green, but darker.")
        XCTAssertTrue(drawerLabels(vc).contains(old))
        // Yours under a draft you used, and only the draft is unedited: yours comes back.
        d.draft = Self.green
        vc.model.refresh()
        try clickInDrawer(vc, "Use this draft")
        XCTAssertFalse(drawerLabels(vc).contains(old))
        d.questionAt = "t4"
        d.draft = nil
        vc.model.refresh()
        XCTAssertEqual(box.text, "Green, but darker.")
        XCTAssertTrue(drawerLabels(vc).contains(old))
        try clickInDrawer(vc, "Send answer")
        XCTAssertEqual(d.asked("pane_message").last as NSDictionary?,
                       ["action": "pane_message", "pane_id": Self.pane, "text": "Green, but darker."] as NSDictionary)
        XCTAssertEqual(box.text, "")
    }

    func testEachItemsBoxIsKeptWhileAnotherIsOpenAndTheDrawerIsClosed() throws {
        let d = Daemon()
        d.others = [["id": "q3", "state": "blocked", "blocked_kind": "question", "title": "Other", "reason": "Which font?",
                     "question_at": "t1", "pane": Self.pane]]
        let boxes = QueueAnswerBoxes()
        let vc = panel(d, boxes: boxes)
        vc.openDrawer("q2")
        type(vc, "For q2.")
        vc.openDrawer("q3")
        XCTAssertEqual(vc.answerBox?.text, "")
        type(vc, "For q3.")
        vc.openDrawer("q2")
        XCTAssertEqual(vc.answerBox?.text, "For q2.")
        vc.answerBox?.textView.cancelOperation(nil)
        XCTAssertNil(vc.drawerId, "Esc closes the drawer")
        vc.openDrawer("q3")
        XCTAssertEqual(vc.answerBox?.text, "For q3.")
        // The full tab has the same boxes; the one that opens an item last shows it.
        let tab = panel(d, wide: true, boxes: boxes)
        tab.openDrawer("q3")
        XCTAssertEqual(tab.answerBox?.text, "For q3.")
        XCTAssertNil(vc.drawerId)
        tab.closeDrawer()
        vc.openDrawer("q3")
        XCTAssertEqual(vc.answerBox?.text, "For q3.")
    }

    func testAFailedSendKeepsTheTextAndASecondClickSendsNothingMore() throws {
        let d = Daemon()
        d.draft = Self.green
        let vc = panel(d)
        vc.openDrawer("q2")
        let box = try XCTUnwrap(vc.answerBox)
        type(vc, "")
        try clickInDrawer(vc, "Send answer")
        XCTAssertEqual(d.asked("pane_message").count, 0, "an empty box just takes the focus")
        XCTAssertTrue(vc.view.window?.firstResponder === box.textView)

        try clickInDrawer(vc, "Use this draft")
        type(vc, "  Green, but darker.\n")
        d.message = ["ok": false, "error": "The pane didn't take it"]
        d.held = ["pane_message"]
        try clickInDrawer(vc, "Send answer")
        vc.sendAnswer()
        XCTAssertEqual(d.asked("pane_message").count, 1)
        XCTAssertEqual(box.text, "  Green, but darker.\n", "kept until cortlandd says ok")
        d.release()
        XCTAssertEqual(box.text, "  Green, but darker.\n")
        XCTAssertTrue(drawerLabels(vc).contains("The pane didn't take it"))

        d.message = ["ok": true]
        try clickInDrawer(vc, "Send answer")
        d.release()
        XCTAssertEqual(d.asked("pane_message").count, 2)
        XCTAssertEqual(d.asked("pane_message").last as NSDictionary?,
                       ["action": "pane_message", "pane_id": Self.pane, "text": "Green, but darker.",
                        "queue_draft": "q2", "queue_draft_by": "claude"] as NSDictionary)
        XCTAssertEqual(box.text, "")
        XCTAssertFalse(drawerLabels(vc).contains("The pane didn't take it"))
        // Answered: nothing refills it for this question.
        d.draft = ["state": "in", "by": "codex", "text": "Teal.", "why": "Contrast."]
        vc.model.refresh()
        XCTAssertEqual(box.text, "")
    }

    func testAReplyToAnEarlierSendLeavesTheNewQuestionsDraft() throws {
        let d = Daemon()
        d.draft = Self.green
        let vc = panel(d)
        vc.openDrawer("q2")
        d.held = ["pane_message"]
        try clickInDrawer(vc, "Send answer")
        d.questionAt = "t2"
        vc.model.refresh()
        d.release()
        XCTAssertEqual(vc.answerBox?.text, "Green, as the spec's mockup shows.")
    }

    func testWithNoWorkerPaneItSaysToRetry() throws {
        let d = Daemon()
        d.item["pane"] = nil
        let vc = panel(d)
        vc.openDrawer("q2")
        type(vc, "Blue.")
        try clickInDrawer(vc, "Send answer")
        XCTAssertTrue(drawerLabels(vc).contains("The worker's pane is gone: retry instead."))
        XCTAssertEqual(vc.answerBox?.text, "Blue.")
        XCTAssertEqual(d.asked("pane_message").count, 0)
    }

    func testCommandReturnSendsAndReturnIsANewLine() throws {
        let d = Daemon()
        let vc = panel(d)
        try click(vc, "Answer\u{2026}")
        let view = try XCTUnwrap(vc.answerBox?.textView)
        type(vc, "Blue.")
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, "Blue.\n")
        XCTAssertEqual(d.asked("pane_message").count, 0)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
                                                 context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(try XCTUnwrap(vc.view.window).performKeyEquivalent(with: key))
        XCTAssertEqual(d.asked("pane_message").last?["text"] as? String, "Blue.")
    }

    func testTheDrawerFollowsTheItemAndDropsLateReads() throws {
        let d = Daemon()
        let vc = panel(d)
        vc.openDrawer("q2")
        XCTAssertNotNil(vc.answerBox)
        // Only the drawer reads queue_show now: the lead has the question.
        d.item["lead_asked"] = "2026-12-21T10:00:00Z"
        vc.model.refresh()
        XCTAssertTrue(drawerLabels(vc).contains("THE WORKER ASKS · ON ITS WAY TO THE LEAD"))
        XCTAssertEqual(boxButtons(vc), ["Send answer"])
        d.item["lead_delivered"] = "2026-12-21T10:00:01Z"
        vc.model.refresh()
        XCTAssertTrue(drawerLabels(vc).contains("THE WORKER ASKS · ASKED THE LEAD"))

        // Two reads out, answered newest first: the older one is dropped.
        d.held = ["queue_show"]
        vc.model.refresh()
        d.item["state"] = "running"
        d.item["blocked_kind"] = nil
        vc.model.refresh()
        XCTAssertEqual(d.waiting.count, 2)
        d.release(1)
        XCTAssertNil(vc.answerBox, "it runs again")
        d.release(0)
        XCTAssertNil(vc.answerBox)
        XCTAssertEqual(vc.drawerItem?["state"]?.stringValue, "running")
        // One for an item that isn't shown any more.
        d.others = [["id": "q3", "state": "running", "title": "Other"]]
        vc.model.refresh()
        d.held = []
        vc.openDrawer("q3")
        d.release()
        XCTAssertEqual(vc.drawerItem?["id"]?.stringValue, "q3")
        // Reading an item isn't a change: it doesn't set off another refresh.
        settle(vc)
        let reads = d.asked.count
        settle(vc)
        XCTAssertEqual(d.asked.count, reads)
    }

    func testTheCardsDraftGoesInButNeverOverWhatYouWrote() throws {
        let d = Daemon()
        d.draft = ["state": "in", "by": "codex", "text": "Teal.", "why": "Contrast.", "earlier": [Self.green]]
        let vc = panel(d)
        // The drawer by itself starts from the first; the card's Answer… from the one it shows.
        vc.openDrawer("q2")
        XCTAssertEqual(vc.answerBox?.text, "Green, as the spec's mockup shows.")
        XCTAssertEqual(try answer(vc, nil), "Teal.")
        vc.openDrawer("q2")
        type(vc, "")
        XCTAssertEqual(try answer(vc, nil), "Teal.")
        vc.openDrawer("q2")
        type(vc, "Teal, darker.")
        XCTAssertEqual(try answer(vc, nil), "Teal, darker.")
        vc.openDrawer("q2")
        type(vc, "")
        type(vc, "Mine.")
        XCTAssertEqual(try answer(vc, nil), "Mine.")
    }

    // MARK: - The lead's advice

    private static let adviceText = "Two decisions are yours, as the spec leaves both open:\n1. The format: CSV opens everywhere.\n"
        + "2. Archived projects: the dashboard leaves them out.\n\nI'd go with CSV,\nand leave them out."
    /// `adviceText` as the drawer shows it.
    private static let adviceShown = "Two decisions are yours, as the spec leaves both open:\n1.\tThe format: CSV opens everywhere.\n"
        + "2.\tArchived projects: the dashboard leaves them out.\nI'd go with CSV,\u{2028}and leave them out."
    private static let background = "The dashboard's totals come from `projects_active`.\nExport reads projects."
    private static let backgroundShown = "The dashboard's totals come from projects_active.\u{2028}Export reads projects."
    private static let reply = "1. CSV by default.\n2. Leave archived projects out."
    private static let proposed = "Proposed by the lead, not sent: edit it, then send"
    private static let review = "Review the lead's answer\u{2026}"
    private static let yours = "The decision is yours. The worker hasn't been told any of this: it gets only what you send."

    /// A question the lead passed on, with its escalation as cortlandd logs it.
    private func advised(reply: String? = reply, background: String? = nil) -> Daemon {
        let d = Daemon()
        daemons.append(d)
        let at = "2026-12-15T10:02:00Z"
        d.item["lead_note"] = "The lead escalated: Two decisions are yours, as the spec\u{2026}"
        d.item["answers"] = [["by": "lead", "kind": "answer", "text": "Use the new API.", "at": "2026-12-15T09:00:00Z"],
                             ["by": "lead", "kind": "escalate", "text": Self.adviceText, "at": at]]
        d.advice = ["text": Self.adviceText, "at": at]
        d.advice?["reply"] = reply
        d.advice?["background"] = background
        return d
    }

    func testTheLeadsAdviceShowsWholeAndItsReplyIsInTheBox() throws {
        for wide in [false, true] {
            let d = advised(background: Self.background)
            d.item["question"] = "Which colour should the button be? The spec doesn't say."
            let vc = panel(d, wide: wide)
            vc.openDrawer("q2")
            settle(vc)
            let box = try XCTUnwrap(vc.answerBox)
            let shown = drawerLabels(vc)
            // The question, the advice, that it's yours, the box: in that order.
            let order = ["Which colour should the button be? The spec doesn't say.", "THE LEAD'S ADVICE", Self.adviceShown, Self.yours, Self.proposed]
            XCTAssertEqual(shown.filter(order.contains), order)
            XCTAssertFalse(shown.contains { $0.contains("The lead escalated") }, "the note is the advice, cut")
            XCTAssertTrue(shown.contains("Answered by lead: Use the new API."))
            XCTAssertFalse(shown.contains { $0.hasPrefix("Escalated by lead: ") }, "it's above the box")
            XCTAssertEqual(box.text, Self.reply)
            XCTAssertEqual(boxButtons(vc), ["Send answer", "\u{22EF}"])
            XCTAssertEqual(d.asked("pane_message").count, 0)

            // Edited, it stays through a refresh; emptied, it isn't filled again.
            type(vc, "1. CSV.")
            vc.model.refresh()
            XCTAssertEqual(box.text, "1. CSV.")
            XCTAssertTrue(drawerLabels(vc).contains(Self.proposed))
            type(vc, "")
            vc.model.refresh()
            XCTAssertEqual(box.text, "")
            XCTAssertTrue(drawerLabels(vc).contains("Your answer"))
            XCTAssertTrue(drawerLabels(vc).contains("The lead's proposed reply"))
            XCTAssertTrue(drawerLabels(vc).contains(Self.reply))
            XCTAssertEqual(boxButtons(vc), ["Use this reply", "Send answer", "\u{22EF}"])
            try clickInDrawer(vc, "Use this reply")
            XCTAssertEqual(box.text, Self.reply)
            XCTAssertFalse(drawerLabels(vc).contains("The lead's proposed reply"))

            // Sent once, as the lead's; it doesn't come back.
            type(vc, "1. CSV.\n2. Out.")
            try clickInDrawer(vc, "Send answer")
            vc.model.refresh()
            XCTAssertEqual(d.asked("pane_message") as NSArray,
                           [["action": "pane_message", "pane_id": Self.pane, "text": "1. CSV.\n2. Out.",
                             "queue_draft": "q2", "queue_draft_by": "lead"]] as NSArray)
            XCTAssertEqual(box.text, "")
        }
    }

    func testTheCardsAnswerIsInTheBoxBeforeTheItemIsRead() throws {
        let d = advised()
        let vc = panel(d, wide: true)
        d.held = ["queue_show"]
        try click(vc, Self.review)
        XCTAssertEqual(vc.answerBox?.text, Self.reply)
        XCTAssertTrue(drawerLabels(vc).contains(Self.proposed))
        // What's typed meanwhile stays once it's read.
        type(vc, "1. CSV.")
        d.held = []
        d.release()
        settle(vc)
        XCTAssertEqual(vc.answerBox?.text, "1. CSV.")
    }

    /// With scroll bars that are always shown, one in the box narrowed its text,
    /// so the box changed height, so the bar went again, without end: AppKit
    /// throws from the run loop, which fails this.
    func testTheBoxSettlesWithScrollBarsAlwaysShown() throws {
        let line = "Yes, for this item only, with the scratch folder you proposed, and never while the other checks run. "
        for count in 4...6 {
            let d = advised(reply: String(repeating: line, count: count))
            let vc = panel(d, wide: true)
            vc.openDrawer("q2")
            let box = try XCTUnwrap(vc.answerBox)
            try XCTUnwrap(box.textView.enclosingScrollView).scrollerStyle = .legacy
            for width in stride(from: CGFloat(800), through: 1040, by: 20) {
                vc.view.window?.setContentSize(NSSize(width: width, height: 460))
                vc.model.refresh()
                RunLoop.main.run(until: Date() + 0.005)
            }
            XCTAssertEqual(box.textView.frame.width, box.view.frame.width - 2, accuracy: 0.5, "nothing beside the text")
        }
    }

    func testTheBackgroundIsBehindAToggleClosedForEachQuestion() throws {
        let d = advised(background: Self.background)
        let vc = panel(d)
        try click(vc, Self.review)
        settle(vc)
        XCTAssertFalse(drawerLabels(vc).contains(Self.backgroundShown))
        // Opening it, with the focus in the box, leaves the drawer where it is.
        let clip = try XCTUnwrap(vc.answerBox?.view.enclosingScrollView?.contentView)
        let before = clip.bounds.minY
        try clickInDrawer(vc, "\u{25B8} Show the background")
        settle(vc)
        XCTAssertEqual(clip.bounds.minY, before, accuracy: 1)
        XCTAssertTrue(drawerLabels(vc).contains(Self.backgroundShown))
        vc.model.refresh()
        XCTAssertTrue(drawerLabels(vc).contains(Self.backgroundShown), "a refresh leaves it open")
        try clickInDrawer(vc, "\u{25BE} Hide the background")
        XCTAssertFalse(drawerLabels(vc).contains(Self.backgroundShown))
        try clickInDrawer(vc, "\u{25B8} Show the background")
        d.questionAt = "t2"
        vc.model.refresh()
        XCTAssertFalse(drawerLabels(vc).contains(Self.backgroundShown), "a new question")
        try clickInDrawer(vc, "\u{25B8} Show the background")
        vc.closeDrawer()
        vc.openDrawer("q2")
        XCTAssertFalse(drawerLabels(vc).contains(Self.backgroundShown))
        d.advice?["background"] = nil
        vc.model.refresh()
        XCTAssertFalse(inDrawer(vc, NSButton.self).contains { $0.title.contains("background") })
    }

    func testAdviceWithNoReplyCanBeEditedOrDrafted() throws {
        let d = advised(reply: nil)
        let vc = panel(d)
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Ask an agent", "Open", "Retry"])
        vc.openDrawer("q2")
        let box = try XCTUnwrap(vc.answerBox)
        XCTAssertEqual(box.text, "")
        XCTAssertTrue(drawerLabels(vc).contains(Self.adviceShown))
        XCTAssertEqual(boxButtons(vc), ["Send answer", "Edit the advice", "Ask for a draft", "\u{22EF}"])
        type(vc, "Mine.")
        try clickInDrawer(vc, "Edit the advice")
        XCTAssertEqual(box.text, Self.adviceText, "as the lead wrote it")
        XCTAssertTrue(drawerLabels(vc).contains("From the lead's advice, not sent: edit it into your answer, then send"))
        XCTAssertTrue(drawerLabels(vc).contains(Self.adviceShown))
        XCTAssertEqual(boxButtons(vc), ["Send answer", "Ask for a draft", "Put mine back", "\u{22EF}"])
        d.message = ["ok": false, "error": "The pane didn't take it"]
        try clickInDrawer(vc, "Send answer")
        XCTAssertEqual(d.asked("pane_message").last?["queue_draft_by"] as? String, "lead")
        try clickInDrawer(vc, "Put mine back")
        XCTAssertEqual(box.text, "Mine.")

        // A draft, asked for with the box empty, goes in.
        type(vc, "")
        d.ask = ["ok": true, "result": ["asked": "lead"]]
        d.draft = ["state": "asking", "by": "lead"]
        try clickInDrawer(vc, "Ask for a draft")
        XCTAssertEqual(d.asked("queue_ask_agent").last as NSDictionary?,
                       ["action": "queue_ask_agent", "id": "q2", "cwd": "/r/repo"] as NSDictionary)
        XCTAssertTrue(drawerLabels(vc).contains("Asked the lead to draft an answer: it's working on it, and its draft shows here."))
        XCTAssertEqual(boxButtons(vc), ["Send answer", "Edit the advice"])
        d.draft = ["state": "in", "by": "lead", "text": "CSV.", "why": "As the dashboard counts."]
        vc.model.refresh()
        XCTAssertEqual(box.text, "CSV.")
        XCTAssertTrue(drawerLabels(vc).contains("Drafted by the lead: edit it, then send"))
        XCTAssertEqual(boxButtons(vc), ["Send answer", "\u{22EF}"])
    }

    func testASecondOpinionShowsBesideTheAdviceAndTheReply() throws {
        let d = advised()
        let vc = panel(d)
        vc.openDrawer("q2")
        let box = try XCTUnwrap(vc.answerBox)
        type(vc, "CSV, please.")
        d.draft = ["state": "asking", "by": "codex"]
        d.ask = ["ok": true, "result": ["asked": "codex"]]
        vc.answerMenu("q2").performActionForItem(at: 0)
        XCTAssertEqual(d.asked("queue_ask_agent").last?["another"] as? Bool, true)
        d.draft = ["state": "in", "by": "codex", "text": "XLSX.", "why": "Long ids."]
        vc.model.refresh()
        let shown = drawerLabels(vc)
        for l in [Self.adviceShown, Self.proposed, "Draft by codex", "XLSX."] { XCTAssertTrue(shown.contains(l), l) }
        XCTAssertEqual(box.text, "CSV, please.")
        try clickInDrawer(vc, "Use this draft")
        XCTAssertEqual(box.text, "XLSX.")
        XCTAssertTrue(boxButtons(vc).contains("Use this reply"))
        try clickInDrawer(vc, "Put mine back")
        XCTAssertEqual(box.text, "CSV, please.")
        try clickInDrawer(vc, "Send answer")
        XCTAssertEqual(d.asked("pane_message").last?["queue_draft_by"] as? String, "lead")
    }

    func testAnEarlierQuestionsAdviceNeverShows() throws {
        let d = advised()
        let vc = panel(d)
        vc.openDrawer("q2")
        XCTAssertEqual(vc.answerBox?.text, Self.reply)
        // The same words asked again: cortlandd has no advice on this one.
        d.questionAt = "t2"
        d.advice = nil
        d.item["lead_note"] = "The lead didn't answer within 10m"
        vc.model.refresh()
        XCTAssertEqual(vc.answerBox?.text, "")
        XCTAssertFalse(drawerLabels(vc).contains("THE LEAD'S ADVICE"))
        XCTAssertTrue(drawerLabels(vc).contains("The lead didn't answer within 10m"))
        XCTAssertTrue(drawerLabels(vc).contains { $0.hasPrefix("Escalated by lead: ") }, "the earlier one is history")
        XCTAssertEqual(boxButtons(vc), ["Send answer", "Ask an agent"])
        // Its own, but now the lead has the question again.
        d.advice = ["text": "Yours.", "reply": "Blue.", "at": "t3"]
        d.item["lead_asked"] = "2026-12-21T10:00:00Z"
        vc.model.refresh()
        XCTAssertEqual(vc.answerBox?.text, "")
        XCTAssertFalse(drawerLabels(vc).contains("THE LEAD'S ADVICE"))
    }

    func testTheCardsAnswerOpensWithTheLeadsReply() throws {
        let d = advised()
        let vc = panel(d)
        XCTAssertEqual(buttons(vc), [Self.review, "Open", "Retry"])
        XCTAssertEqual(d.asked("queue_show").count, d.asked("queue_list").count, "one read has the draft and the advice")
        XCTAssertEqual(try answer(vc, nil, button: Self.review), Self.reply)
        vc.openDrawer("q2")
        type(vc, "Mine.")
        XCTAssertEqual(try answer(vc, nil, button: Self.review), "Mine.")
        // Another agent's draft is on the card: Answer… starts from that.
        d.draft = Self.green
        vc.openDrawer("q2")
        type(vc, "")
        vc.closeDrawer()
        vc.model.refresh()
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Get a second opinion", "Open", "Retry"])
        XCTAssertEqual(try answer(vc, nil), "Green, as the spec's mockup shows.")
    }

    func testTheCardSaysTheLeadProposedAnAnswer() throws {
        let heading = "The lead proposes an answer"
        let note = "Lead: The lead escalated: Two decisions are yours, as the spec\u{2026}"
        for wide in [false, true] {
            let d = advised()
            let vc = panel(d, wide: wide)
            XCTAssertTrue(labels(vc).contains(heading))
            XCTAssertTrue(labels(vc).contains(Self.reply))
            XCTAssertFalse(labels(vc).contains { $0.hasPrefix("Lead: ") }, "the lead shows once")
            XCTAssertEqual(buttons(vc), [Self.review, "Open", "Retry"])

            // Advice with no reply, then no advice: the card is as before.
            for advice in [["text": Self.adviceText, "at": "2026-12-15T10:02:00Z"], nil] {
                d.advice = advice
                vc.model.refresh()
                settle(vc)
                XCTAssertFalse(labels(vc).contains(heading))
                XCTAssertTrue(labels(vc).contains(note))
                XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Ask an agent", "Open", "Retry"])
            }
        }
    }

    func testMarkdownKeepsLineBreaksListsAndCode() {
        let shown = QueueUI.markdown("One\ntwo\n\n- a\n  more\n- b\n\n```\nx --y\nz\n```", wide: false).stringValue
        XCTAssertEqual(shown, "One\u{2028}two\n\u{2022}\ta\u{2028}more\n\u{2022}\tb\nx --y\nz")
    }

    func testOtherKindsStillUseTheDialog() throws {
        let d = Daemon()
        for kind in ["limit", "sandbox", "idle", "api_error"] {
            d.item["blocked_kind"] = kind
            let vc = panel(d)
            vc.askText = { _, _, initial in
                XCTAssertEqual(initial, "")
                return "Go on (\(kind))."
            }
            try click(vc, "Answer\u{2026}")
            XCTAssertNil(vc.drawerId)
            XCTAssertEqual(d.asked("pane_message").last?["text"] as? String, "Go on (\(kind)).")
            vc.openDrawer("q2")
            XCTAssertNil(vc.answerBox)
        }
    }

    func testTheBoxGrowsWithItsTextUpToALimit() throws {
        let d = Daemon()
        let vc = panel(d)
        vc.openDrawer("q2")
        settle(vc)
        let box = try XCTUnwrap(vc.answerBox?.view)
        XCTAssertEqual(box.frame.height, 64)
        type(vc, Array(repeating: "Green.", count: 8).joined(separator: "\n"))
        settle(vc)
        XCTAssertGreaterThan(box.frame.height, 8 * 12)
        XCTAssertLessThan(box.frame.height, 220)
        type(vc, Array(repeating: "Green.", count: 80).joined(separator: "\n"))
        settle(vc)
        XCTAssertEqual(box.frame.height, 220)
    }

    func testTheDialogsFieldGrowsToFitItsText() {
        XCTAssertEqual(QueuePanelViewController.answerField("").frame.height, 80)
        let long = Array(repeating: "Use the green from the mockup.", count: 12).joined(separator: "\n")
        let field = QueuePanelViewController.answerField(long)
        XCTAssertEqual(field.stringValue, long)
        XCTAssertTrue(field.isEditable)
        XCTAssertGreaterThan(field.frame.height, 12 * 13)
        XCTAssertEqual(QueuePanelViewController.answerField(long + long + long).frame.height, 400)
    }

    // MARK: - Pictures

    /// The card while asking and with a draft in, in the sidebar and the full
    /// tab: every label is whole at each sidebar text size. At 13 they are
    /// saved as PNGs in the temporary folder.
    func testTheCardRendersInTheSidebarAndTheTab() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-draft")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let states: [(String, [String: Any])] = [
            ("asking", ["state": "asking", "by": "claude"]),
            ("draft", ["state": "in", "by": "claude",
                       "text": "Green. Use the success color from the theme, so it follows light and dark, and keep the label white.",
                       "why": "The spec's mockup is green, and the theme already has that color for finished work."]),
        ]
        for size in [13, 24] as [Double] {
            setSize(size)
            for (name, draft) in states {
                for wide in [false, true] {
                    let d = Daemon()
                    d.draft = draft
                    let vc = panel(d, wide: wide)
                    for label in SidebarPanelFixtures.all(vc.view, NSTextField.self) where !label.isHiddenOrHasHiddenAncestor {
                        let needs = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)).height ?? 0
                        XCTAssertGreaterThanOrEqual(label.frame.height + 1, needs, "\(size): \(label.stringValue)")
                    }
                    guard size == 13 else { continue }
                    try save(vc.view, to: folder.appendingPathComponent("blocked-\(name)-\(wide ? "tab" : "sidebar").png"))
                }
            }
        }
    }

    /// The card with a long reply from the lead: three lines of it at most, its button
    /// inside the panel at each sidebar text size, and saved at 13 and 24.
    func testTheLeadsAnswerOnTheCardRendersInTheSidebarAndTheTab() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-draft")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let long = "1. CSV by default, since it opens everywhere and the export has no formatting to keep.\n"
            + "2. Leave archived projects out, as the dashboard does, so its totals and the export's agree.\n"
            + "3. Name the file after the workspace and the day.\n4. Keep the column order of the table."
        for size in [10, 13, 24] as [Double] {
            setSize(size)
            for wide in [false, true] {
                for state in ["reply", "no-reply", "reply-and-draft"] {
                    let d = advised(reply: state == "no-reply" ? nil : long)
                    if state == "reply-and-draft" { d.draft = Self.green }
                    let vc = panel(d, wide: wide)
                    let body = SidebarPanelFixtures.all(vc.view, NSTextField.self).first { $0.stringValue == long }
                    XCTAssertEqual(body != nil, state == "reply", "a draft takes its place")
                    if let body {
                        let line = NSLayoutManager().defaultLineHeight(for: try XCTUnwrap(body.font))
                        XCTAssertGreaterThan(body.frame.height, line * 1.5)
                        XCTAssertLessThan(body.frame.height, line * 3.5)
                    }
                    let title = state == "reply" ? Self.review : "Answer\u{2026}"
                    let button = try XCTUnwrap(SidebarPanelFixtures.all(vc.view, NSButton.self).first { $0.title == title })
                    let f = button.convert(button.bounds, to: vc.view)
                    XCTAssertTrue(f.minX >= 0 && f.maxX <= vc.view.bounds.width + 0.5, "\(size): \(f)")
                    guard size != 10 else { continue }
                    let name = "blocked-lead-\(state)-\(wide ? "tab" : "sidebar")\(size == 13 ? "" : "-large-text")"
                    try save(vc.view, to: folder.appendingPathComponent(name + ".png"))
                }
            }
        }
    }

    /// The drawer with the box empty, with a draft in it, and with another offered,
    /// as Answer… opens it, narrow and wide: whole at each sidebar text size, and saved at 13.
    func testTheAnswerBoxRendersInTheSidebarAndTheTab() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-draft")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for size in [10, 13, 24] as [Double] {
            setSize(size)
            for wide in [false, true] {
                for state in ["empty", "draft", "second-opinion"] {
                    let d = Daemon()
                    d.item["question"] = "Which colour should the button be? The mockup shows green, but the theme's accent is blue, and "
                        + "both are used for primary actions elsewhere."
                    d.item["lead_note"] = "Not asked the lead: its pane is closed"
                    let first: [String: Any] = ["by": "claude", "at": "t1", "text": "Green. Use the success color from the theme, so it "
                        + "follows light and dark, and keep the label white.", "why": "The spec's mockup is green."]
                    d.draft = state == "empty" ? nil : state == "second-opinion" ? ["state": "in", "by": "codex", "at": "t2", "text": "Blue, as every other primary button.",
                                        "why": "The theme's accent is blue.", "earlier": [first]]
                        : first.merging(["state": "in"]) { $1 }
                    let vc = panel(d, wide: wide)
                    try click(vc, "Answer\u{2026}")
                    settle(vc)
                    let box = try XCTUnwrap(vc.answerBox)
                    XCTAssertEqual(box.text.isEmpty, state == "empty")
                    for label in inDrawer(vc, NSTextField.self) {
                        let needs = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)).height ?? 0
                        XCTAssertGreaterThanOrEqual(label.frame.height + 1, needs, "\(size): \(label.stringValue)")
                    }
                    let doc = try XCTUnwrap(box.view.superview)
                    for v in [box.view] + inDrawer(vc, NSButton.self) {
                        let f = v.convert(v.bounds, to: doc)
                        XCTAssertTrue(f.minX >= 0 && f.maxX <= doc.bounds.width + 0.5, "\(size): \(f) in \(doc.bounds)")
                    }
                    guard size != 10 else { continue }
                    let name = "drawer-\(state)-\(wide ? "wide" : "narrow")\(size == 13 ? "" : "-large-text")"
                    try save(vc.view, to: folder.appendingPathComponent(name + ".png"))
                }
            }
        }
    }

    /// The drawer with the lead's advice, narrow and wide, in a window tall enough for all of it.
    func testTheAdviceRendersInTheSidebarAndTheTab() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-draft")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for size in [10, 13, 24] as [Double] {
            setSize(size)
            for wide in [false, true] {
                for state in ["reply", "background", "only", "second-opinion"] {
                    let d = advised(reply: state == "only" ? nil : Self.reply, background: Self.background)
                    d.item["question"] = "Two product questions before I build the export:\n1. CSV or XLSX?\n2. Do archived projects go in?"
                    if state == "second-opinion" { d.draft = ["state": "in", "by": "codex", "text": "XLSX keeps long ids whole.", "why": "Ids have 18 digits."] }
                    let vc = panel(d, wide: wide)
                    vc.view.window?.setContentSize(NSSize(width: wide ? 1000 : 320, height: size == 24 ? 1700 : 900))
                    vc.openDrawer("q2")
                    if state == "background" { try clickInDrawer(vc, "\u{25B8} Show the background") }
                    settle(vc)
                    for label in inDrawer(vc, NSTextField.self) {
                        let needs = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)).height ?? 0
                        XCTAssertGreaterThanOrEqual(label.frame.height + 1, needs, "\(size): \(label.stringValue)")
                    }
                    let doc = try XCTUnwrap(vc.answerBox?.view.superview)
                    for v in inDrawer(vc, NSButton.self) {
                        let f = v.convert(v.bounds, to: doc)
                        XCTAssertTrue(f.minX >= 0 && f.maxX <= doc.bounds.width + 0.5, "\(size): \(f) in \(doc.bounds)")
                    }
                    guard size != 10 else { continue }
                    let name = "drawer-advice-\(state)-\(wide ? "wide" : "narrow")\(size == 13 ? "" : "-large-text")"
                    try save(vc.view, to: folder.appendingPathComponent(name + ".png"))
                }
            }
        }
    }

    private func save(_ view: NSView, to file: URL) throws {
        // The sidebar's own panel is clear: its container paints behind it.
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
    }
}
