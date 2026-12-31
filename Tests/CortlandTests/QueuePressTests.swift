import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// The queue panel's buttons respond on the first click: a press holds back
/// what refreshes bring, refreshes are shown in order, and a click says it's
/// at work. cortlandd is a fake request function throughout.
@MainActor
final class QueuePressTests: XCTestCase {
    /// Answers at once from `replies`, or for the actions in `held`, when the test says so.
    @MainActor
    private final class Daemon {
        var items: [[String: Any]] = []
        var stacks: [[String: Any]] = []
        var proposals: [[String: Any]] = []
        var replies: [String: [String: Any]] = [:]
        var held: Set<String> = []
        private(set) var waiting: [(action: String, answer: () -> Void)] = []
        private(set) var asked: [[String: Any]] = []

        func count(_ action: String) -> Int { asked.filter { $0["action"] as? String == action }.count }

        /// Answers the held request at `i` among the action's.
        func release(_ action: String, _ i: Int = 0) {
            let at = waiting.indices.filter { waiting[$0].action == action }[i]
            waiting.remove(at: at).answer()
        }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? ""
                    let answer: [String: Any]
                    // Read when it's asked, as cortlandd would.
                    switch action {
                    case "queue_list":
                        answer = ["ok": true, "result": ["root": "/r/repo", "items": self.items, "stacks": self.stacks,
                                                         "proposals": self.proposals, "errors": []] as [String: Any]]
                    case "queue_status":
                        answer = ["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]]
                    case "queue_show":
                        let item = self.items.first { $0["id"] as? String == request["id"] as? String } ?? [:]
                        answer = ["ok": true, "result": ["item": item]]
                    default:
                        answer = self.replies[action] ?? ["ok": true, "result": [:] as [String: Any]]
                    }
                    if self.held.contains(action) { self.waiting.append((action, { reply(answer) })) } else { reply(answer) }
                }
            }
        }
    }

    private var windows: [NSWindow] = []
    private var daemons: [Daemon] = []

    override func tearDown() async throws {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        daemons = []
    }

    private func draft(_ title: String, state: String = "draft") -> [String: Any] {
        var it: [String: Any] = ["id": "q1", "state": state, "title": title]
        if state == "ready" { it["unready"] = true }
        return it
    }

    private func model(_ d: Daemon) -> QueuePanelModel {
        daemons.append(d)
        let m = QueuePanelModel(send: d.send, observeEvents: false)
        m.debounce = 0
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        pump { !m.isSwitching }
        return m
    }

    private func panel(_ d: Daemon, wide: Bool = false) -> QueuePanelViewController {
        let vc = QueuePanelViewController(model: model(d), inTab: wide, boxes: QueueAnswerBoxes())
        let size = NSSize(width: wide ? 1000 : 320, height: 520)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        layOut(vc)
        return vc
    }

    private func layOut(_ vc: QueuePanelViewController) {
        for _ in 0..<3 { vc.view.layoutSubtreeIfNeeded() }
    }

    private func pump(_ time: TimeInterval = 0.05) { RunLoop.main.run(until: Date() + time) }

    /// As above, then until `done`, for 5 seconds at most: on a busy Mac what's
    /// queued on the main thread can take longer than a fixed wait.
    private func pump(until done: () -> Bool) {
        pump()
        let end = Date() + 5
        while !done(), Date() < end { pump(0.01) }
    }

    private func title(_ m: QueuePanelModel) -> String? { m.itemsById["q1"]?["title"]?.stringValue }

    private func buttons(_ v: NSView, _ title: String) -> [QueueActionButton] {
        SidebarPanelFixtures.all(v, QueueActionButton.self).filter { $0.title == title && !$0.isHiddenOrHasHiddenAncestor }
    }

    private func labels(_ v: NSView) -> [String] { SidebarPanelFixtures.all(v, NSTextField.self).map(\.stringValue) }

    // MARK: - Holding

    func testARefreshDuringAPressIsShownAfterTheReleaseAndTheNewestIs() {
        let d = Daemon()
        d.items = [draft("One")]
        let m = model(d)
        XCTAssertEqual(title(m), "One")
        var changes = 0
        m.onChange = { changes += 1 }
        m.setHeld(true)
        for name in ["Two", "Three"] {
            d.items = [draft(name)]
            m.refresh()
            pump()
        }
        XCTAssertEqual(title(m), "One")
        XCTAssertEqual(changes, 0)
        m.setHeld(false)
        XCTAssertEqual(title(m), "One", "the click is still being delivered")
        pump { title(m) == "Three" }
        XCTAssertEqual(title(m), "Three")
        XCTAssertEqual(changes, 1, "only the newest is shown")
    }

    func testAHoldEndsByItself() {
        let d = Daemon()
        d.items = [draft("One")]
        let m = model(d)
        XCTAssertEqual(m.holdLimit, 5)
        let start = Date()
        m.setHeld(true)
        d.items = [draft("Two")]
        m.refresh()
        pump(4.5)
        XCTAssertTrue(m.held)
        XCTAssertEqual(title(m), "One")
        while title(m) == "One", Date().timeIntervalSince(start) < 8 { pump() }
        XCTAssertFalse(m.held)
        XCTAssertEqual(title(m), "Two")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 5)
    }

    func testAnEarlierPressesLimitDoesntEndALaterPress() {
        let m = model(Daemon())
        m.holdLimit = 0.2
        m.setHeld(true)
        pump(0.1)
        m.setHeld(false)
        m.setHeld(true)
        pump(0.15)
        XCTAssertTrue(m.held)
        pump(0.15)
        XCTAssertFalse(m.held)
    }

    // MARK: - In order

    func testAnOlderReplyIsShownUntilANewerOneIs() {
        let d = Daemon()
        d.items = [draft("Zero")]
        let m = model(d)
        XCTAssertEqual(m.slowRefresh, 3)
        m.slowRefresh = 0.05
        d.held = ["queue_list"]
        for name in ["One", "Two", "Three"] {
            d.items = [draft(name)]
            m.refresh()
            pump(0.1)
        }
        XCTAssertEqual(d.waiting.count, 3, "a slow refresh doesn't stop another beside it")
        d.release("queue_list", 0)
        XCTAssertEqual(title(m), "One", "older than the newest request, newer than what's shown")
        d.release("queue_list", 1)
        XCTAssertEqual(title(m), "Three")
        d.release("queue_list", 0)
        XCTAssertEqual(title(m), "Three", "an older one never replaces a newer")
    }

    func testAStreamOfChangesIsOneRefreshAtATimeAndEachIsShown() {
        let d = Daemon()
        d.items = [draft("Zero")]
        let m = model(d)
        d.held = ["queue_list"]
        let before = d.count("queue_list")
        d.items = [draft("One")]
        m.refresh()
        d.items = [draft("Two")]
        m.refresh()
        m.refresh()
        XCTAssertEqual(d.count("queue_list"), before + 1)
        d.release("queue_list")
        XCTAssertEqual(title(m), "One")
        XCTAssertEqual(d.count("queue_list"), before + 2, "another right after it")
        d.release("queue_list")
        XCTAssertEqual(title(m), "Two")
        XCTAssertEqual(d.count("queue_list"), before + 2)
    }

    func testAReplyAboutAnotherFolderIsNotShown() {
        let d = Daemon()
        d.items = [draft("One")]
        let m = model(d)
        d.held = ["queue_list"]
        d.items = [draft("Two")]
        m.refresh()
        m.follow(directory: "/r/other", paneId: "")
        d.release("queue_list")
        XCTAssertEqual(title(m), "One")
    }

    // MARK: - Mark ready and Move to draft

    func testMarkReadySaysSoUntilTheListShowsIt() throws {
        for wide in [false, true] {
            let d = Daemon()
            d.items = [draft("One")]
            let vc = panel(d, wide: wide)
            d.held = ["queue_ready", "queue_list"]
            let before = try XCTUnwrap(buttons(vc.view, "Mark ready").first)
            before.performClick(nil)
            layOut(vc)
            var b = try XCTUnwrap(buttons(vc.view, "Marking\u{2026}").first)
            XCTAssertFalse(b.isEnabled)
            XCTAssertGreaterThanOrEqual(b.frame.width, before.frame.width - 0.5, "a second click lands on it")
            XCTAssertEqual(buttons(vc.view, "Mark ready").count, 0)
            try snapshot(vc, "marking-\(wide ? "tab" : "sidebar")")
            b.performClick(nil)
            vc.act("queue_ready", "q1")
            XCTAssertEqual(d.count("queue_ready"), 1)
            // cortlandd took it; a list read before that still has the draft.
            vc.model.refresh()
            d.items = [draft("One", state: "ready")]
            d.release("queue_ready")
            d.release("queue_list", 0)
            b = try XCTUnwrap(buttons(vc.view, "Marking\u{2026}").first, "until the list confirms it")
            XCTAssertFalse(b.isEnabled)
            d.release("queue_list", 0)
            XCTAssertEqual(buttons(vc.view, "Marking\u{2026}").count, 0)
            XCTAssertEqual(buttons(vc.view, "Move to draft").first?.isEnabled, true)

            d.held = ["queue_unready"]
            buttons(vc.view, "Move to draft").first?.performClick(nil)
            XCTAssertEqual(buttons(vc.view, "Moving\u{2026}").first?.isEnabled, false)
            d.items = [draft("One")]
            d.release("queue_unready")
            XCTAssertEqual(buttons(vc.view, "Mark ready").first?.isEnabled, true)
        }
    }

    func testAFailedMarkReadyComesBackWithTheError() throws {
        let d = Daemon()
        d.items = [draft("One")]
        d.replies["queue_ready"] = ["ok": false, "error": "It has no spec"]
        let vc = panel(d)
        d.held = ["queue_ready"]
        buttons(vc.view, "Mark ready").first?.performClick(nil)
        XCTAssertEqual(buttons(vc.view, "Marking\u{2026}").first?.isEnabled, false)
        d.release("queue_ready")
        XCTAssertEqual(buttons(vc.view, "Mark ready").first?.isEnabled, true)
        XCTAssertEqual(vc.notice, "It has no spec")
        buttons(vc.view, "Mark ready").first?.performClick(nil)
        XCTAssertEqual(d.count("queue_ready"), 2, "it can be tried again")
    }

    func testTheTracksMarkReadyAndTheDrawersSaySoToo() throws {
        for wide in [false, true] {
            let d = Daemon()
            d.items = [["id": "q1", "state": "draft", "title": "One", "stack": "s1"],
                       ["id": "q2", "state": "draft", "title": "Two", "stack": "s1"]]
            d.stacks = [["id": "s1", "title": "Parser", "items": ["q1", "q2"]]]
            let vc = panel(d, wide: wide)
            vc.openDrawer("q1")
            let drawer = { vc.view.subviews.last! }
            XCTAssertEqual(buttons(drawer(), "Mark ready").count, 1)
            d.held = ["queue_ready", "queue_show"]
            let track = try XCTUnwrap(buttons(vc.content, wide ? "Mark track ready" : "Mark ready").first)
            track.performClick(nil)
            XCTAssertEqual(d.asked.last?["id"] as? String, "s1")
            // The full tab also has a button on each station.
            XCTAssertEqual(buttons(vc.content, "Marking\u{2026}").count, wide ? 3 : 1)
            XCTAssertEqual(buttons(drawer(), "Marking\u{2026}").first?.isEnabled, false)
            for i in d.items.indices { d.items[i]["state"] = "ready" }
            d.release("queue_ready")
            XCTAssertEqual(buttons(vc.view, "Marking\u{2026}").count, 0)
            XCTAssertEqual(buttons(drawer(), "Mark ready").count, 0, "the drawer has the list's state before its own read is back")
        }
    }

    func testAHeldStacksDraftSaysSo() throws {
        let d = Daemon()
        d.items = [["id": "q1", "state": "done", "title": "One", "stack": "s1", "branch": "queue/q1"],
                   ["id": "q2", "state": "draft", "title": "Fix", "stack": "s1", "fix_of": "q1"]]
        d.stacks = [["id": "s1", "title": "Parser", "items": ["q1", "q2"],
                     "held": ["phases": [["id": "q1"]], "open_fixes": 1,
                              "fixes": [["id": "q2", "title": "Fix", "fix_of": "q1", "pending": true]]]]]
        let vc = panel(d)
        let needs = (vc.model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(needs.map { $0["role"]?.stringValue }, ["stack_held"])
        d.held = ["queue_ready"]
        // Needs you comes first, so its card's button does.
        try XCTUnwrap(buttons(vc.content, "Mark ready").first).performClick(nil)
        XCTAssertEqual(d.asked.last?["id"] as? String, "q2")
        XCTAssertEqual(buttons(vc.content, "Marking\u{2026}").first?.isEnabled, false)
        XCTAssertEqual(buttons(vc.content, "Drop").first?.isEnabled, true)
        try snapshot(vc, "marking-held-stack")
    }

    // MARK: - Any other button

    func testASecondClickWaitsForTheFirstsReply() throws {
        let d = Daemon()
        d.items = [["id": "q1", "state": "review", "title": "One"], ["id": "q2", "state": "review", "title": "Two"]]
        let vc = panel(d)
        d.held = ["queue_accept"]
        let accept = buttons(vc.content, "Accept")
        XCTAssertEqual(accept.count, 2)
        accept[0].performClick(nil)
        accept[0].performClick(nil)
        XCTAssertEqual(d.count("queue_accept"), 1)
        accept[1].performClick(nil)
        XCTAssertEqual(d.count("queue_accept"), 2, "another item's button isn't held up")
        d.release("queue_accept")
        accept[0].performClick(nil)
        XCTAssertEqual(d.count("queue_accept"), 3)
    }

    // MARK: - A real press

    private func mouse(_ type: NSEvent.EventType, _ v: NSView, clicks: Int = 1) throws -> NSEvent {
        let at = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: v.window?.windowNumber ?? 0, context: nil, eventNumber: 0,
                                                clickCount: clicks, pressure: type == .leftMouseDown ? 1 : 0))
    }

    /// Mouse down on `b` through its window, `during` while it's held, then mouse up.
    private func press(_ b: NSView, clicks: Int = 1, during: @escaping @MainActor () -> Void) throws {
        let window = try XCTUnwrap(b.window)
        let down = try mouse(.leftMouseDown, b, clicks: clicks), up = try mouse(.leftMouseUp, b, clicks: clicks)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { during() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { NSApp.postEvent(up, atStart: false) } }
        window.sendEvent(down)
    }

    func testAPressSurvivesARefreshAndADrawersRead() throws {
        _ = NSApplication.shared
        let d = Daemon()
        d.items = [["id": "q1", "state": "review", "title": "One"]]
        let vc = panel(d)
        windows.last?.orderFrontUnseen()
        vc.openDrawer("q1")
        layOut(vc)
        let accept = try XCTUnwrap(buttons(vc.view.subviews.last!, "Accept").first)
        var heldDuring = false, inWindow = false
        try press(accept) {
            d.items = [["id": "q1", "state": "review", "title": "Two"]]
            vc.model.refresh()
            vc.say("Something else", true)
            heldDuring = vc.model.held
            inWindow = accept.window != nil
        }
        XCTAssertTrue(heldDuring, "the refresh landed mid-press")
        XCTAssertTrue(inWindow, "the button being pressed stays")
        XCTAssertEqual(d.count("queue_accept"), 1, "the click is taken")
        XCTAssertFalse(vc.model.held)
        pump { labels(vc.view.subviews.last!).contains("Two") }
        XCTAssertNil(accept.window)
        XCTAssertEqual(title(vc.model), "Two")
        XCTAssertTrue(labels(vc.view.subviews.last!).contains("Two"), "the drawer's read is shown too")
    }

    func testTheDrawersMoreMenuOpensOnceWhenARefreshLandsMidPress() throws {
        _ = NSApplication.shared
        let d = Daemon()
        d.items = [["id": "q1", "state": "review", "title": "One"], ["id": "q2", "state": "review", "title": "Other"]]
        let vc = panel(d)
        windows.last?.orderFrontUnseen()
        var opened: [(menu: NSMenu, anchor: NSView)] = []
        vc.popUp = { opened.append(($0, $1)) }
        vc.openDrawer("q1")
        layOut(vc)
        d.held = ["queue_lead_panes"]
        let more = try XCTUnwrap(buttons(vc.view.subviews.last!, "\u{22EF}").first)
        try press(more) {
            d.items[0]["title"] = "Two"
            vc.model.refresh()
        }
        pump { more.window == nil }
        XCTAssertNil(more.window, "the refresh was shown before the panes came")
        XCTAssertEqual(d.count("queue_lead_panes"), 1)
        XCTAssertEqual(opened.count, 0)
        d.release("queue_lead_panes")
        pump()
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened.first?.menu.items.map(\.title), ["Change lead"])
        let anchor = try XCTUnwrap(opened.first?.anchor)
        XCTAssertFalse(anchor === more)
        XCTAssertGreaterThan(anchor.bounds.height, 0)

        // The drawer shows another item by then: no menu.
        buttons(vc.view.subviews.last!, "\u{22EF}").first?.performClick(nil)
        XCTAssertEqual(d.count("queue_lead_panes"), 2)
        vc.openDrawer("q2")
        d.release("queue_lead_panes")
        XCTAssertEqual(opened.count, 1)
    }

    func testEvidenceClickedAgainWaitsForItsReadAndRefreshesStillRead() throws {
        let d = Daemon()
        d.items = [["id": "q1", "state": "done", "title": "One", "stack": "s1"],
                   ["id": "q2", "state": "draft", "title": "Fix", "stack": "s1", "fix_of": "q1"]]
        d.stacks = [["id": "s1", "title": "Parser", "items": ["q1", "q2"],
                     "held": ["phases": [["id": "q1", "evidence": 1]], "open_fixes": 1, "evidence": 1,
                              "fixes": [["id": "q2", "title": "Fix", "fix_of": "q1", "pending": true]]]]]
        let vc = panel(d, wide: true)
        d.held = ["queue_show"]
        func click() throws { try XCTUnwrap(buttons(vc.content, "Evidence").first).performClick(nil) }
        try click()
        try click()
        XCTAssertEqual(vc.drawerId, "q1")
        XCTAssertEqual(d.count("queue_show"), 1)
        vc.model.refresh()
        XCTAssertEqual(d.count("queue_show"), 2, "a refresh reads the open drawer's item all the same")
        try click()
        XCTAssertEqual(d.count("queue_show"), 2)
        d.release("queue_show", 0)
        try click()
        XCTAssertEqual(d.count("queue_show"), 3, "the click's own read is back")
        // Closed and opened again is a new click.
        vc.closeDrawer()
        try click()
        XCTAssertEqual(d.count("queue_show"), 4)
    }

    func testTheSecondClickOfADoubleClickOnMarkReadyDoesNothing() throws {
        _ = NSApplication.shared
        for wide in [false, true] {
            let d = Daemon()
            d.items = [draft("One")]
            let vc = panel(d, wide: wide)
            windows.last?.orderFrontUnseen()
            d.held = ["queue_ready"]
            try press(try XCTUnwrap(buttons(vc.view, "Mark ready").first)) {}
            layOut(vc)
            let busy = try XCTUnwrap(buttons(vc.view, "Marking\u{2026}").first)
            let window = try XCTUnwrap(busy.window)
            window.sendEvent(try mouse(.leftMouseDown, busy, clicks: 2))
            window.sendEvent(try mouse(.leftMouseUp, busy, clicks: 2))
            pump(NSEvent.doubleClickInterval + 0.2)
            XCTAssertEqual(d.count("queue_ready"), 1)
            XCTAssertNil(vc.drawerId)
            XCTAssertEqual(vc.notice, "", "it doesn't open the item under it")
        }
    }

    func testAChoiceOnAProposedPlanSurvivesARefreshToo() throws {
        let d = Daemon()
        d.proposals = [["id": "paaaa", "title": "Plan", "phases": [["label": "1"]], "hands_off": "check",
                        "modes": [["key": "check", "label": "Check"], ["key": "overnight", "label": "Overnight"]]]]
        let vc = panel(d)
        let pill = try XCTUnwrap(SidebarPanelFixtures.all(vc.view, QueuePillButton.self).first { $0.text == "Overnight" })
        pill.mouseDown(with: try mouse(.leftMouseDown, pill))
        vc.model.refresh()
        pump()
        XCTAssertNotNil(pill.window)
        pill.mouseUp(with: try mouse(.leftMouseUp, pill))
        XCTAssertFalse(vc.model.held)
        XCTAssertEqual(vc.proposalAddRequest("paaaa")["mode"] as? String, "overnight")
    }

    /// The panel as drawn, saved in the temporary folder.
    private func snapshot(_ vc: QueuePanelViewController, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-press")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        layOut(vc)
        // The sidebar's own panel is clear: its container paints behind it.
        vc.view.wantsLayer = true
        vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds))
        vc.view.effectiveAppearance.performAsCurrentDrawingAppearance { vc.view.cacheDisplay(in: vc.view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name).png"))
    }
}
