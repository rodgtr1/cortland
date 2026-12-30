import AppKit
import CortlandCore
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// The queue panel says who leads each stack: the lead's pane and state, or
/// that questions come to you, in the full tab, the sidebar and the drawer.
/// cortlandd is a fake request function throughout.
@MainActor
final class QueueLeadLineTests: XCTestCase {
    @MainActor
    private final class Daemon {
        var lead: [String: Any]?
        var stackDone = false
        var looseLead: [String: Any]?
        /// Answers the queue_new_lead that waits.
        var newLead: (([String: Any]) -> Void)?
        private(set) var asked: [[String: Any]] = []

        func asked(_ action: String) -> [[String: Any]] { asked.filter { $0["action"] as? String == action } }

        private var items: [[String: Any]] {
            [["id": "q1", "state": "done", "title": "Index", "stack": "s1"],
             ["id": "q2", "state": stackDone ? "done" : "running", "title": "Query", "stack": "s1", "lead": "x"],
             ["id": "q3", "state": "draft", "title": "Loose one"]]
        }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    switch request["action"] as? String ?? "" {
                    case "queue_list":
                        var stack: [String: Any] = ["id": "s1", "title": "Search", "items": ["q1", "q2"]]
                        if let lead = self.lead { stack["lead_pane"] = lead }
                        reply(["ok": true, "result": ["root": "/r/repo", "items": self.items, "stacks": [stack],
                                                      "proposals": [], "errors": []] as [String: Any]])
                    case "queue_status":
                        reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                    case "queue_show":
                        var item = self.items.first { $0["id"] as? String == request["id"] as? String } ?? [:]
                        if let lead = item["stack"] == nil ? self.looseLead : self.lead { item["lead_pane"] = lead }
                        reply(["ok": true, "result": ["item": item]])
                    case "queue_lead_panes":
                        reply(["ok": true, "result": ["panes": [["pane": QueueLeadLineTests.other, "label": "Plan again"]]]])
                    case "queue_new_lead":
                        self.newLead = { reply($0) }
                    default:
                        reply(["ok": true, "result": [:] as [String: Any]])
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

    private nonisolated static let other = "99999999-2222-4333-8444-555555555555"
    private let paneID = UUID()
    private var windows: [NSWindow] = []
    private var keep: [AnyObject] = []

    override func tearDown() async throws {
        windows = []
        keep = []
        setSize(13)
    }

    private func setSize(_ size: Double) {
        var config = Config()
        config.sidebar = SidebarConfig(fontSize: size)
        SidebarText.loadFromConfig(config)
    }

    private func lead(open: Bool = true, agent: Bool = true, label: String = "Plan search work") -> [String: Any] {
        ["pane": paneID.uuidString.lowercased(), "label": label, "open": open, "agent": agent]
    }

    private func panel(_ d: Daemon, wide: Bool, state: @escaping (UUID) -> AgentState? = { _ in .working })
        -> (QueuePanelViewController, Spy) {
        let m = QueuePanelModel(send: d.send, observeEvents: false)
        m.debounce = 0
        let vc = QueuePanelViewController(model: m, inTab: wide)
        let size = NSSize(width: wide ? SidebarText.size(1000) : 320, height: wide ? 420 : 520)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        vc.paneState = state
        let spy = Spy()
        vc.delegate = spy
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        keep += [d, spy]
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        settle(vc)
        return (vc, spy)
    }

    private func settle(_ vc: QueuePanelViewController) {
        for _ in 0..<5 {
            vc.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
    }

    private func labels(_ v: NSView) -> [String] {
        SidebarPanelFixtures.all(v, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    private func lines(_ vc: QueuePanelViewController) -> [QueueLeadLine] {
        SidebarPanelFixtures.all(vc.view, QueueLeadLine.self).filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func expand(_ vc: QueuePanelViewController) throws {
        try XCTUnwrap(SidebarPanelFixtures.all(vc.content, NSButton.self).first { $0.title.hasSuffix(" Search") }).performClick(nil)
        settle(vc)
    }

    private func click(_ v: NSView) throws {
        let at = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
        let hit = try XCTUnwrap(v.window?.contentView?.hitTest(v.window!.contentView!.superview!.convert(at, from: nil)))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: 0,
                                                     windowNumber: v.window!.windowNumber, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: 1))
            if type == .leftMouseDown { hit.mouseDown(with: e) } else { hit.mouseUp(with: e) }
        }
    }

    func testAnOpenLeadShowsItsLabelAndStateAndAClickGoesToIt() throws {
        for wide in [true, false] {
            let d = Daemon()
            d.lead = lead()
            let (vc, spy) = panel(d, wide: wide)
            if !wide { try expand(vc) }
            let line = try XCTUnwrap(lines(vc).first)
            XCTAssertEqual(labels(line), ["Lead:", "\u{25CF}", "Plan search work", "· working"])
            XCTAssertEqual(line.toolTip, "Go to the lead: this stack's workers ask it first")
            try click(line)
            XCTAssertEqual(spy.panes, [paneID])
            XCTAssertFalse(vc.model.held)
        }
    }

    func testTheStateFollowsThePaneWithoutReadingTheQueueAgain() throws {
        let d = Daemon()
        let pane = PaneModel(id: paneID)
        XCTAssertEqual(pane.id, paneID)
        d.lead = lead()
        let (vc, _) = panel(d, wide: true, state: { PaneModel.agentState(of: $0) })
        let line = try XCTUnwrap(lines(vc).first)
        let asked = d.asked.count
        for (state, word, color) in [(AgentState.working, "working", AppTheme.warning), (.ready, "needs input", AppTheme.success),
                                     (.done, "done", AppTheme.accent), (.idle, "idle", AppTheme.mutedText)] {
            pane.agentState = state
            NotificationCenter.default.post(name: .paneAgentStateChanged, object: pane, userInfo: ["agentState": state])
            XCTAssertEqual(labels(line).last, "· " + word)
            XCTAssertEqual(SidebarPanelFixtures.all(line, NSTextField.self)[1].textColor, color)
        }
        XCTAssertEqual(d.asked.count, asked)
        XCTAssertTrue(lines(vc).first === line, "updated in place")
    }

    func testAMovedLeadIsShownAsThePaneItIsInNow() throws {
        let d = Daemon()
        d.lead = lead(label: "#482").merging(["moved": true]) { $1 }
        let (vc, spy) = panel(d, wide: true)
        let line = try XCTUnwrap(lines(vc).first)
        XCTAssertTrue(labels(line).contains("#482"))
        try click(line)
        XCTAssertEqual(spy.panes, [paneID])
    }

    func testAClosedLeadSaysQuestionsComeToYouAndChangeLeadSetsAnother() throws {
        for wide in [true, false] {
            let d = Daemon()
            d.lead = lead(open: false, agent: false)
            let (vc, _) = panel(d, wide: wide)
            if !wide { try expand(vc) }
            XCTAssertTrue(lines(vc).isEmpty)
            let said = try XCTUnwrap(SidebarPanelFixtures.all(vc.content, NSTextField.self)
                .first { $0.stringValue == "Lead closed · questions come to you" })
            XCTAssertEqual(said.textColor, AppTheme.warning)
            var opened: [(menu: NSMenu, anchor: NSView)] = []
            vc.popUp = { opened.append(($0, $1)) }
            let change = try XCTUnwrap(SidebarPanelFixtures.all(vc.content, NSButton.self).first { $0.title == "Change lead\u{2026}" })
            change.performClick(nil)
            let menu = try XCTUnwrap(opened.first?.menu)
            XCTAssertTrue(opened.first?.anchor === change)
            let pick = try XCTUnwrap(menu.items.firstIndex { $0.title == "Plan again" })
            menu.performActionForItem(at: pick)
            XCTAssertEqual(d.asked("queue_set_lead").map { $0 as NSDictionary },
                           [["action": "queue_set_lead", "id": "s1", "pane": Self.other, "cwd": "/r/repo"]])
        }
    }

    func testAnOpenPaneWithNoAgentSaysSo() {
        let d = Daemon()
        d.lead = lead(agent: false)
        let (vc, _) = panel(d, wide: true)
        XCTAssertTrue(lines(vc).isEmpty)
        XCTAssertTrue(labels(vc.view).contains("No agent in the lead's pane · questions come to you"))
        XCTAssertTrue(SidebarPanelFixtures.all(vc.content, NSButton.self).contains { $0.title == "Change lead\u{2026}" })
    }

    func testNoLineWithNoLeadOrOnceTheStackIsFinished() throws {
        for finished in [false, true] {
            for wide in [true, false] {
                let d = Daemon()
                d.stackDone = finished
                // cortlandd leaves it out of a finished stack; the panel shows no track for one either.
                d.lead = finished ? lead() : nil
                let (vc, _) = panel(d, wide: wide)
                if !wide && !finished { try expand(vc) }
                XCTAssertTrue(lines(vc).isEmpty)
                XCTAssertFalse(labels(vc.view).contains { $0.contains("questions come to you") })
                XCTAssertFalse(SidebarPanelFixtures.all(vc.content, NSButton.self).contains { $0.title == "Change lead\u{2026}" })
            }
        }
    }

    func testTheSidebarShowsItOnlyOnAnExpandedStackAboveItsPhases() throws {
        let d = Daemon()
        d.lead = lead()
        let (vc, _) = panel(d, wide: false)
        XCTAssertTrue(lines(vc).isEmpty, "collapsed")
        try expand(vc)
        let line = try XCTUnwrap(lines(vc).first)
        let phase = try XCTUnwrap(SidebarPanelFixtures.all(vc.content, QueueClickRow.self)
            .first { $0.identifier?.rawValue == "queueStation-q1" })
        let stack = try XCTUnwrap(phase.superview as? NSStackView)
        let at = try XCTUnwrap(stack.arrangedSubviews.firstIndex { line.isDescendant(of: $0) })
        XCTAssertTrue(stack.arrangedSubviews[at + 1] === phase)
        try expand(vc)
        XCTAssertTrue(lines(vc).isEmpty, "collapsed again")
    }

    func testTheDrawerNamesTheLeadOfALooseItemTooAndOfAFinishedOne() throws {
        let d = Daemon()
        d.looseLead = lead()
        let (vc, spy) = panel(d, wide: true)
        XCTAssertTrue(lines(vc).isEmpty, "nothing in the list for a loose item")
        vc.openDrawer("q3")
        settle(vc)
        XCTAssertEqual(lines(vc).count, 1)
        try click(try XCTUnwrap(lines(vc).first))
        XCTAssertEqual(spy.panes, [paneID])

        d.looseLead = lead(open: false, agent: false)
        vc.openDrawer("q3")
        settle(vc)
        XCTAssertTrue(labels(vc.view).contains("Lead closed · questions come to you"))
        var opened: [NSMenu] = []
        vc.popUp = { menu, _ in opened.append(menu) }
        try XCTUnwrap(SidebarPanelFixtures.all(vc.view, NSButton.self).first { $0.title == "Change lead\u{2026}" }).performClick(nil)
        XCTAssertEqual(opened.first?.items.first?.title, "Lead: worker's questions go to it first")

        // A finished item asks nothing any more, and its lead can't change.
        d.lead = lead(open: false, agent: false)
        vc.openDrawer("q1", readOnly: true)
        settle(vc)
        let shown = labels(try XCTUnwrap(vc.view.subviews.last))
        XCTAssertTrue(shown.contains("Lead closed"))
        XCTAssertFalse(shown.contains { $0.contains("questions come to you") })
    }

    /// New lead, on the stack and in the drawer: each line on the way, the
    /// button only where there's one to start, and one request for two clicks.
    /// Each line is saved as a picture under the temporary folder.
    func test_leadLineStartsANewLead() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-new-lead")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (wide, inDrawer) in [(true, false), (false, false), (true, true), (false, true)] {
            let what = "\(wide ? "tab" : "sidebar")\(inDrawer ? "-drawer" : "")"
            let d = Daemon()
            let closed = lead(open: false, agent: false).merging(["new_lead": true]) { $1 }
            d.lead = closed
            var state = AgentState.working
            let (vc, spy) = panel(d, wide: wide, state: { _ in state })
            var now = Date(timeIntervalSince1970: 1_798_000_000)
            vc.model.now = { now }
            if inDrawer { vc.openDrawer("q2") } else if !wide { try expand(vc) }
            settle(vc)
            func shown() -> [String] { labels(inDrawer ? vc.view.subviews.last! : vc.content) }
            func buttons(_ title: String) -> [NSButton] {
                SidebarPanelFixtures.all(inDrawer ? vc.view.subviews.last! : vc.content, NSButton.self)
                    .filter { $0.title == title && !$0.isHiddenOrHasHiddenAncestor }
            }
            func check(_ line: String, button: Bool, _ name: String, at: UInt = #line) throws {
                settle(vc)
                XCTAssertTrue(shown().contains(line), "\(what): \(line) not in \(shown())", line: at)
                XCTAssertEqual(buttons("New lead").count, button ? 1 : 0, "\(what): \(line)", line: at)
                XCTAssertTrue(buttons("Change lead\u{2026}").isEmpty, what, line: at)
                if !line.hasPrefix("Lead closed") {
                    XCTAssertFalse(labels(vc.view).contains { $0.hasPrefix("Lead closed") }, "the stack and the drawer agree: \(what)", line: at)
                }
                try save(vc.view, to: folder.appendingPathComponent("\(what)-\(name).png"))
            }
            func reload() { vc.model.refresh() }
            func starting(_ discussion: Bool, _ items: Int) -> [String: Any] {
                let since = ISO8601DateFormatter().string(from: now)
                return lead(label: "Claude").merging(["starting": ["step": "reading", "discussion": discussion, "items": items,
                                                                  "since": since] as [String: Any]]) { $1 }
            }

            d.lead = lead(agent: false).merging(["new_lead": true]) { $1 }
            reload()
            try check("No agent in the lead's pane · questions come to you", button: true, "no-agent")
            d.lead = closed
            reload()
            try check("Lead closed · questions come to you", button: true, "closed")
            let button = try XCTUnwrap(buttons("New lead").first)
            XCTAssertEqual(button.toolTip, "Starts an agent that reads the original discussion and these items, then leads them")

            // At once, before cortlandd answers; a second click does nothing.
            button.performClick(nil)
            try check("New lead · gathering the discussion…", button: false, "gathering")
            button.performClick(nil)
            XCTAssertEqual(d.asked("queue_new_lead").map { $0 as NSDictionary },
                           [["action": "queue_new_lead", "id": inDrawer ? "q2" : "s1", "cwd": "/r/repo"]])
            XCTAssertTrue(d.asked("queue_lead_panes").isEmpty)
            reload()
            try check("New lead · gathering the discussion…", button: false, "gathering")

            try XCTUnwrap(d.newLead)(["ok": false, "error": "Couldn't open an agent's pane: no room"])
            try check("Couldn't start a new lead: Couldn't open an agent's pane: no room", button: true, "failed")
            try XCTUnwrap(buttons("New lead").first).performClick(nil)
            try check("New lead · gathering the discussion…", button: false, "gathering")

            // Its pane is open: the line counts up by itself, and a click goes there.
            d.lead = starting(true, 3)
            try XCTUnwrap(d.newLead)(["ok": true, "result": [:] as [String: Any]])
            try check("New lead · reading the discussion and 3 items · 0s", button: false, "reading-0s")
            now += 20
            let asked = d.asked.count
            RunLoop.main.run(until: Date() + 1.1)
            try check("New lead · reading the discussion and 3 items · 20s", button: false, "reading")
            XCTAssertEqual(d.asked.count, asked, "without reading the queue again")
            let line = try XCTUnwrap(SidebarPanelFixtures.all(inDrawer ? vc.view.subviews.last! : vc.content, QueueNewLeadLine.self).first)
            let dot = try XCTUnwrap(SidebarPanelFixtures.all(line, QueueDotView.self).first)
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { XCTAssertNotNil(dot.layer?.animation(forKey: "pulse")) }
            try click(dot)
            XCTAssertEqual(spy.panes, [paneID])

            // It needs you: its state says so.
            state = .ready
            reload()
            settle(vc)
            XCTAssertFalse(shown().contains { $0.hasPrefix("New lead") }, "\(what): \(shown())")
            try check("· needs input", button: false, "needs-you")
            state = .working

            d.lead = starting(false, 3)
            now += 20
            reload()
            try check("New lead · reading 3 items · 20s", button: false, "reading-no-discussion")
            d.lead = starting(true, 1)
            reload()
            try check("New lead · reading the discussion and 1 item · 0s", button: false, "reading-one-item")

            // Its first turn ended; then it closed.
            d.lead = lead(label: "Claude")
            state = .idle
            reload()
            try check("· idle", button: false, "leads")
            d.lead = closed
            reload()
            try check("Lead closed · questions come to you", button: true, "closed-again")
        }

        // Change lead stays in the drawer's ⋯ menu.
        let d = Daemon()
        d.lead = lead(open: false, agent: false).merging(["new_lead": true]) { $1 }
        let (vc, _) = panel(d, wide: true)
        vc.openDrawer("q2")
        settle(vc)
        var opened: [NSMenu] = []
        vc.popUp = { menu, _ in opened.append(menu) }
        try XCTUnwrap(SidebarPanelFixtures.all(vc.view, NSButton.self).first { $0.identifier?.rawValue == "queueDrawerMore" }).performClick(nil)
        settle(vc)
        XCTAssertEqual(opened.first?.items.map(\.title), ["Change lead"])
    }

    /// Whole and inside the panel at each sidebar text size, the label cut and
    /// the state not; saved under the temporary folder.
    func testItFitsAtEveryTextSize() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-lead")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let states: [(String, [String: Any])] = [
            ("open", lead()), ("long", lead(label: "Plan search work across every workspace and archive")),
            ("closed", lead(open: false, agent: false)), ("no-agent", lead(agent: false)),
        ]
        for size in [10, 13, 24] as [Double] {
            setSize(size)
            for wide in [true, false] {
                for (name, lead) in states {
                    let d = Daemon()
                    d.lead = lead
                    let (vc, _) = panel(d, wide: wide, state: { _ in .ready })
                    if !wide { try expand(vc) }
                    let what = "\(name) \(size) wide: \(wide)"
                    if let line = lines(vc).first {
                        let parts = SidebarPanelFixtures.all(line, NSTextField.self)
                        let state = try XCTUnwrap(parts.last)
                        XCTAssertGreaterThanOrEqual(state.frame.width + 0.5, state.intrinsicContentSize.width, what)
                        XCTAssertGreaterThan(parts[2].frame.width, 20, what)
                        if name == "long" { XCTAssertLessThan(parts[2].frame.width, parts[2].intrinsicContentSize.width, what) }
                        let f = line.convert(line.bounds, to: vc.view)
                        XCTAssertLessThanOrEqual(f.maxX, wide ? 24 + SidebarText.size(210) + 0.5 : 320 - 12 + 0.5, what)
                    } else {
                        let row = try XCTUnwrap(SidebarPanelFixtures.all(vc.content, QueueTextWithButton.self).first, what)
                        for v in row.subviews {
                            XCTAssertTrue(row.bounds.insetBy(dx: -0.5, dy: -0.5).contains(v.alignmentRect(forFrame: v.frame)),
                                          "\(what): \(v.frame) in \(row.bounds)")
                        }
                        let text = try XCTUnwrap(row.subviews.first as? NSTextField)
                        let needs = text.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: text.bounds.width, height: 10_000)).height ?? 0
                        XCTAssertGreaterThanOrEqual(text.frame.height + 1, needs, what)
                    }
                    try save(vc.view, to: folder.appendingPathComponent("\(wide ? "tab" : "sidebar")-\(name)-\(Int(size)).png"))
                    vc.openDrawer("q2")
                    settle(vc)
                    try save(vc.view, to: folder.appendingPathComponent("drawer-\(wide ? "tab" : "sidebar")-\(name)-\(Int(size)).png"))
                }
            }
        }
    }

    private func save(_ view: NSView, to file: URL) throws {
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
    }
}
