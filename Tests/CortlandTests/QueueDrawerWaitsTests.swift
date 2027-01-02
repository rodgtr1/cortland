import AppKit
import CortlandCore
import XCTest
@testable import Cortland

/// The drawer while something else comes first: the agent's review, which only
/// Decide without the reviewer cuts short, and a message of Cortland's that may
/// sit unsent in a pane. cortlandd is a fake request function throughout.
@MainActor
final class QueueDrawerWaitsTests: XCTestCase {
    @MainActor
    private final class Daemon {
        var item: [String: Any] = [:]
        var replies: [String: [String: Any]] = [:]
        /// What `look` says the box's number is.
        var seen = "1:s:1"
        private(set) var asked: [[String: Any]] = []

        func asked(_ action: String) -> [[String: Any]] { asked.filter { $0["action"] as? String == action } }
        var looks: Int { asked("queue_unsent_clear").filter { $0["look"] as? Bool == true }.count }
        var confirms: [String?] { asked("queue_unsent_clear").filter { $0["look"] == nil }.map { $0["seen"] as? String } }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? ""
                    if action == "queue_unsent_clear", request["look"] as? Bool == true {
                        return reply(["ok": true, "result": ["id": "q1", "seen": self.seen, "draft": true] as [String: Any]])
                    }
                    switch action {
                    case "queue_list":
                        reply(["ok": true, "result": ["root": "/r/repo", "items": [self.item], "stacks": [], "proposals": [],
                                                      "errors": []] as [String: Any]])
                    case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                    case "queue_show": reply(["ok": true, "result": ["item": self.item]])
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
    private var keep: [AnyObject] = []

    override func tearDown() async throws {
        windows = []
        keep = []
    }

    private func panel(_ d: Daemon, wide: Bool = false) -> (QueuePanelViewController, Spy) {
        _ = NSApplication.shared
        let m = QueuePanelModel(send: d.send, observeEvents: false)
        m.debounce = 0
        let vc = QueuePanelViewController(model: m, inTab: wide, boxes: QueueAnswerBoxes())
        let size = NSSize(width: wide ? 1000 : 360, height: 640)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let spy = Spy()
        vc.delegate = spy
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        keep += [d, spy]
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        settle(vc)
        return (vc, spy)
    }

    private func settle(_ vc: QueuePanelViewController) {
        for _ in 0..<5 {
            vc.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
    }

    private func reload(_ vc: QueuePanelViewController) {
        vc.model.refresh()
        settle(vc)
    }

    /// The drawer is the last of the panel's views.
    private func buttons(_ v: NSView?, _ title: String) -> [QueueActionButton] {
        v.map { SidebarPanelFixtures.all($0, QueueActionButton.self) }?
            .filter { $0.title == title && !$0.isHiddenOrHasHiddenAncestor } ?? []
    }

    private func labels(_ v: NSView) -> [String] {
        SidebarPanelFixtures.all(v, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    private func save(_ view: NSView, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-drawer-waits")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    // MARK: - The bar

    func test_drawerWaitsForTheReviewer() throws {
        let d = Daemon()
        d.item = ["id": "q1", "state": "review", "title": "Add search", "agent_review": "reviewing", "reviewer": "claude",
                  "worktree": NSTemporaryDirectory(), "base": "main"]
        d.replies["queue_lead_panes"] = ["ok": true, "result": ["panes": [["pane": "p2", "label": "Plan"]]]]
        let (vc, _) = panel(d)
        var opened: [NSMenu] = []
        vc.popUp = { menu, _ in opened.append(menu) }
        func titles() -> [String] { vc.drawerActions(vc.drawerItem ?? [:]).map(\.title) }
        func more() throws -> QueueActionButton { try XCTUnwrap(buttons(vc.view.subviews.last, "\u{22EF}").first) }
        vc.openDrawer("q1")
        settle(vc)

        XCTAssertEqual(titles(), ["Retry", "Drop", "Open diff"])
        for gone in ["Accept", "Send back\u{2026}", "Recheck", "Update"] {
            XCTAssertTrue(buttons(vc.view, gone).isEmpty, gone)
        }
        XCTAssertEqual(try more().toolTip, "The agent is reviewing it: its verdict comes first")
        try save(vc.view, "reviewing")

        try more().performClick(nil)
        XCTAssertEqual(opened.last?.items.map(\.title), ["Decide without the reviewer", "Change lead", "Add fix"])
        XCTAssertNotNil(opened.last?.items[1].submenu)
        XCTAssertEqual(opened.last?.items.first?.toolTip,
                       "Stops the reviewer (its pane closes), then Accept and Send back are yours")

        // The leads can't be read: that's said, and it can still be stopped.
        d.replies["queue_lead_panes"] = ["ok": false, "error": "No window attached"]
        try more().performClick(nil)
        settle(vc)
        XCTAssertEqual(vc.notice, "No window attached")
        XCTAssertEqual(opened.count, 2)
        let menu = try XCTUnwrap(opened.last)
        XCTAssertEqual(menu.items.map(\.title), ["Decide without the reviewer", "Change lead", "Add fix"])
        XCTAssertNil(menu.items[1].submenu)

        // A refusal is said; then it's stopped, and that's said.
        d.replies["queue_decide"] = ["ok": false, "error": "q1 isn't under agent review"]
        menu.performActionForItem(at: 0)
        XCTAssertEqual(vc.notice, "q1 isn't under agent review")
        d.replies["queue_decide"] = nil
        d.item["agent_review"] = "stopped"
        menu.performActionForItem(at: 0)
        XCTAssertEqual(d.asked("queue_decide").last as NSDictionary?, ["action": "queue_decide", "id": "q1", "cwd": "/r/repo"])
        XCTAssertEqual(vc.notice, "Stopped the reviewer: q1 is yours to decide.")

        // Stopped, or with a verdict: as before, and with no leads only Add fix can be picked.
        for verdict in ["", "accept"] {
            d.item["agent_review"] = verdict.isEmpty ? "stopped" : "done"
            d.item["verdict"] = verdict
            reload(vc)
            XCTAssertEqual(titles(), ["Accept", "Send back\u{2026}", "Retry", "Drop", "Open diff"], verdict)
            XCTAssertEqual(try more().toolTip, "More actions (Change lead\u{2026}, Add fix)", verdict)
            d.replies["queue_lead_panes"] = ["ok": false, "error": "No window attached"]
            try more().performClick(nil)
            XCTAssertEqual(opened.last?.items.map(\.title), ["Change lead", "Add fix"], verdict)
            XCTAssertNil(opened.last?.items.first?.submenu, verdict)
            d.replies["queue_lead_panes"] = ["ok": true, "result": ["panes": [] as [Any]]]
            try more().performClick(nil)
            XCTAssertEqual(opened.last?.items.map(\.title), ["Change lead", "Add fix"], verdict)
            XCTAssertNotNil(opened.last?.items.first?.submenu, verdict)
        }
        // The card has no Decide.
        let card = try XCTUnwrap(vc.model.view["needs"]?.arrayValue?.first?.objectValue)
        XCTAssertFalse(vc.needsActions(card).contains { ($0 as? NSButton)?.title == "Decide" })
    }

    func test_unsentBoxSaysWhatItNeeds() throws {
        let pane = UUID()
        let heldNote = "Waiting to type the lead's answer to the worker into pane abc: its input box may hold text nobody sent. "
            + "It hasn't been typed yet."
        let unconfirmedNote = "Cortland couldn't confirm the feedback to the worker was sent: the agent didn't start on it after Enter."
        let held = "The message isn't in the pane. Cortland goes by the keys pressed there, not by what the box shows, so the box can look "
            + "empty while Cortland still counts text in it. If there's text, send or clear it. If it's empty, say so: Cortland then types "
            + "the message, once, when the agent is at its prompt."
        let unconfirmed = "The box may look empty: the agent may have taken the message late, or someone cleared it. Check the agent's "
            + "conversation for it. Cortland never types it again, so if it didn't arrive, send it yourself. Saying the box is empty only "
            + "clears this note and lets later messages through."
        // cortlandd says the stage; from an older one, the note does.
        let cases: [(name: String, stage: String?, note: String, state: String, isHeld: Bool)] = [
            ("held", "held", heldNote, "running", true),
            ("unconfirmed", "unconfirmed", unconfirmedNote, "running", false),
            ("held-old", nil, heldNote, "review", true),
            ("unconfirmed-old", nil, unconfirmedNote, "blocked", false),
            ("stage-wins", "unconfirmed", heldNote, "running", false),
        ]
        for c in cases {
            let d = Daemon()
            d.item = ["id": "q1", "state": c.state, "title": "Add search", "unsent": "answer",
                      "unsent_pane": pane.uuidString.lowercased(), "unsent_note": c.note]
            d.item["unsent_stage"] = c.stage
            // An item the agent reviews has the same card.
            if c.state == "review" { d.item["agent_review"] = "reviewing" }
            let (vc, spy) = panel(d)

            if c.state != "blocked" {
                let card = try XCTUnwrap(vc.model.view["needs"]?.arrayValue?.first?.objectValue)
                XCTAssertEqual(card["kind"]?.stringValue, "Unsent", c.name)
                let actions = vc.needsActions(card).compactMap { $0 as? NSButton }
                XCTAssertEqual(actions.map(\.title), ["Go to pane"], c.name)
                actions.first?.performClick(nil)
                XCTAssertEqual(spy.panes, [pane], c.name)
                XCTAssertEqual(d.looks, 0, c.name)
                try save(vc.view, "card-\(c.name)")
                try XCTUnwrap(buttons(vc.content, "Add search").first).performClick(nil)
            } else {
                vc.openDrawer("q1")
            }
            settle(vc)
            XCTAssertEqual(vc.drawerId, "q1", c.name)
            let shown = labels(vc.view)
            XCTAssertEqual(shown.contains("Cortland hasn't typed its message yet"), c.isHeld, c.name)
            XCTAssertEqual(shown.contains("Cortland's message may be unsent"), !c.isHeld, c.name)
            XCTAssertEqual(shown.contains(held), c.isHeld, c.name)
            XCTAssertEqual(shown.contains(unconfirmed), !c.isHeld, c.name)
            XCTAssertTrue(shown.contains(c.note), c.name)
            try save(vc.view, "drawer-\(c.name)")

            // It looked as it appeared, once however often it's drawn again.
            reload(vc)
            XCTAssertEqual(d.looks, 1, c.name)
            func press(_ title: String) throws {
                let b = try XCTUnwrap(buttons(vc.view.subviews.last, title).first, "\(c.name): \(title)")
                XCTAssertEqual(b.isPrimary, title == "Go to pane", c.name)
                b.performClick(nil)
                settle(vc)
            }
            // Text since: refused, said, and looked at again.
            let refusal = "Text may have come into pane abc's input box since you looked at it. Look again, then say it's empty."
            d.replies["queue_unsent_clear"] = ["ok": false, "error": refusal]
            d.seen = "1:s:2"
            try press("Its input box is empty")
            XCTAssertEqual(d.confirms, ["1:s:1"], c.name)
            XCTAssertEqual(vc.notice, refusal, c.name)
            XCTAssertEqual(d.looks, 2, c.name)
            if c.name == "held" { try save(vc.view, "drawer-refused") }

            d.seen = "1:s:3"
            spy.panes = []
            try press("Go to pane")
            XCTAssertEqual(spy.panes, [pane], c.name)
            XCTAssertEqual(d.looks, 3, c.name)
            d.replies["queue_unsent_clear"] = nil
            for key in ["unsent", "unsent_pane", "unsent_note", "unsent_stage"] { d.item[key] = nil }
            try press("Its input box is empty")
            XCTAssertEqual(d.confirms, ["1:s:1", "1:s:3"], c.name)
            reload(vc)
            XCTAssertTrue(buttons(vc.view, "Its input box is empty").isEmpty, c.name)
        }
    }
}
