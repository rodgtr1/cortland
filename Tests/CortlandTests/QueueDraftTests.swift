import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// A blocked question's card while an agent drafts its answer and once it has:
/// what it says, its buttons, what Answer… opens with and what it sends.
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
        var draft: [String: Any]?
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

        private func answer(_ action: String) -> [String: Any] {
            switch action {
            case "queue_list":
                return ["ok": true, "result": ["root": "/r/repo", "items": [item], "stacks": [], "proposals": [], "errors": []] as [String: Any]]
            case "queue_status":
                return ["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]]
            case "queue_show":
                var it = item
                if let draft { it["draft"] = draft }
                if let shownReason { it["reason"] = shownReason }
                return ["ok": true, "result": ["item": it]]
            case "queue_ask_agent": return ask
            default: return ["ok": true, "result": [:] as [String: Any]]
            }
        }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? ""
                    // Read when it's asked, as cortlandd would.
                    let r = self.answer(action)
                    if self.held.contains(action) { self.waiting.append { reply(r) } } else { reply(r) }
                }
            }
        }
    }

    private var windows: [NSWindow] = []
    private var said: [String] = []

    override func tearDown() async throws {
        windows = []
        setSize(13)
    }

    private func setSize(_ size: Double) {
        var config = Config()
        config.sidebar = SidebarConfig(fontSize: size)
        SidebarText.loadFromConfig(config)
    }

    private func panel(_ d: Daemon, wide: Bool = false, observeEvents: Bool = false) -> QueuePanelViewController {
        let m = QueuePanelModel(send: d.send, observeEvents: observeEvents)
        m.debounce = 0
        let vc = QueuePanelViewController(model: m, inTab: wide)
        let size = NSSize(width: wide ? 1000 : 320, height: wide ? 460 : 520)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        vc.say = { [weak self] text, _ in self?.said.append(text) }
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

    /// Clicks Answer… and sends `text` (nil cancels). What the box opened with.
    private func answer(_ vc: QueuePanelViewController, _ text: String?) throws -> String? {
        var opened: String?
        vc.askText = { _, _, initial in
            opened = initial
            return text
        }
        try click(vc, "Answer\u{2026}")
        return opened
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
            XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Ask an agent", "Go to pane", "Retry"])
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
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Go to pane", "Retry"])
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
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Go to pane", "Retry"])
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
            XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Get a second opinion", "Go to pane", "Retry"])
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
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Get a second opinion", "Go to pane", "Retry"])
        XCTAssertEqual(try answer(vc, "Blue."), "")
        XCTAssertEqual(d.asked("pane_message").last as NSDictionary?,
                       ["action": "pane_message", "pane_id": Self.pane, "text": "Blue."] as NSDictionary)
    }

    func testAPaneThatClosedWithNoDraftIsSaidAndCanBeAskedAgain() throws {
        let d = Daemon()
        d.draft = ["state": "gone", "by": "claude"]
        let vc = panel(d)
        XCTAssertEqual(draftLines(vc), ["Claude's pane closed with no draft"])
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Ask an agent", "Go to pane", "Retry"])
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
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Go to pane", "Retry"])

        // It ends with no draft: the newest earlier one still fills the box.
        d.draft = ["state": "gone", "by": "codex", "earlier": earlier]
        vc.model.refresh()
        XCTAssertEqual(draftLines(vc), kept + ["Codex's pane closed with no draft"])
        XCTAssertEqual(buttons(vc), ["Answer\u{2026}", "Get a second opinion", "Go to pane", "Retry"])
        XCTAssertEqual(try answer(vc, "Green."), "Green, as the spec's mockup shows.")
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
        d.draft = nil
        vc.model.refresh()
        XCTAssertEqual(draftLines(vc), [])
        XCTAssertEqual(try answer(vc, nil), "")
        // The question changed between the list and the draft's read: left out.
        d.draft = Self.green
        d.shownReason = "Which size?"
        vc.model.refresh()
        XCTAssertEqual(draftLines(vc), [])
        XCTAssertEqual(try answer(vc, nil), "")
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

    func testTheBoxGrowsToFitADraft() {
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
