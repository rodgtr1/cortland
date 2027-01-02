import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland
@testable import CortlandCore

/// What a card and the drawer offer: one proposed answer, why a button is off,
/// one filled button, and a Drop that asks twice. Each look is saved as a PNG
/// in the temporary folder. cortlandd is a fake request function throughout.
@MainActor
final class QueueButtonsTests: XCTestCase {
    private typealias Object = [String: Any]

    @MainActor
    private final class Daemon {
        var items: [Object] = []
        var stacks: [Object] = []
        var gh = true
        /// What queue_show adds to an item, as only it has some things.
        var more: Object = [:]
        var replies: [String: Object] = [:]
        private(set) var asked: [Object] = []

        func asked(_ action: String) -> [Object] { asked.filter { $0["action"] as? String == action } }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? ""
                    switch action {
                    case "queue_list":
                        reply(["ok": true, "result": ["root": "/r/repo", "items": self.items, "stacks": self.stacks,
                                                      "proposals": [], "errors": []] as Object])
                    case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": self.gh]])
                    case "queue_show":
                        let item = self.items.first { $0["id"] as? String == request["id"] as? String } ?? [:]
                        reply(["ok": true, "result": ["item": item.merging(self.more) { $1 }]])
                    default: reply(self.replies[action] ?? ["ok": true, "result": [:] as Object])
                    }
                }
            }
        }
    }

    private final class Spy: QueuePanelDelegate {
        var tabs: [[UUID]] = []
        func queuePanel(openFile path: String) {}
        func queuePanel(openDiff worktree: String, base: String) {}
        func queuePanel(goToPane paneID: UUID) {}
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) {}
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool {
            tabs.append(panes)
            return true
        }
    }

    private var windows: [NSWindow] = []
    private var daemons: [Daemon] = []
    private let back = "Send back\u{2026}"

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
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-buttons")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        settle(vc)
        let view = vc.view
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name).png"))
    }

    // MARK: - One proposed answer

    func testACardShowsTheDraftOrTheLeadsReplyNeverBoth() throws {
        let proposed = "The lead proposes an answer", reply = "CSV by default.", note = "Lead: The lead escalated: two are yours"
        for wide in [false, true] {
            let d = Daemon()
            d.items = [["id": "q1", "state": "blocked", "blocked_kind": "question", "title": "Export projects", "question_at": "t1",
                        "question": "Which format?", "reason": "Which format?", "pane": UUID().uuidString,
                        "lead_note": "The lead escalated: two are yours"]]
            d.more = ["lead_advice": ["text": "Yours to pick.", "reply": reply, "at": "t2"]]
            let vc = panel(d, wide: wide)
            XCTAssertTrue(labels(vc.content).contains(proposed))
            XCTAssertTrue(labels(vc.content).contains(reply))

            d.more["draft"] = ["state": "in", "by": "codex", "text": "XLSX.", "why": "Long ids."]
            refresh(vc)
            let shown = labels(vc.content)
            XCTAssertTrue(shown.contains("Drafted by codex: edit it, then send"))
            XCTAssertTrue(shown.contains("XLSX."))
            for gone in [proposed, reply, note] { XCTAssertFalse(shown.contains(gone), gone) }
            try save(vc, "draft-alone-\(wide ? "tab" : "sidebar")")

            // One that says it's yours is no draft: the lead's reply stays.
            d.more["draft"] = ["state": "in", "by": "codex", "yours": "A matter of taste."]
            refresh(vc)
            XCTAssertTrue(labels(vc.content).contains(proposed))
        }
    }

    // MARK: - Why a button is off

    private func ready(_ integration: Object) -> [Object] {
        [["id": "s1", "title": "Parser", "items": ["q1"],
          "ready": ["branch": "queue/s1", "commit": "abc", "base": "main", "phases": [["id": "q1"]]],
          "integration": ["unit": "s1", "title": "Parser", "accepted": ["commit": "abc"]].merging(integration) { $1 }]]
    }

    private static let notOpen: Object = ["status": "not_published", "next_action": "open_pr"]

    func testADisabledOpenPrSaysWhy() throws {
        let why = "Open PR needs the GitHub CLI (gh) on cortlandd's PATH"
        for wide in [false, true] {
            let d = Daemon()
            d.items = [["id": "q1", "state": "done", "title": "One", "stack": "s1"]]
            d.stacks = ready(Self.notOpen)
            d.gh = false
            let vc = panel(d, wide: wide)
            let open = try XCTUnwrap(button(vc.content, "Open PR")), line = try XCTUnwrap(label(vc.content, why))
            XCTAssertFalse(open.isEnabled)
            XCTAssertEqual(line.textColor, AppTheme.primaryText)
            XCTAssertGreaterThan(top(line), top(open), "above the buttons")
            try save(vc, "open-pr-off-\(wide ? "tab" : "sidebar")")

            // One that failed while nobody watched: cortlandd kept why.
            d.gh = true
            d.stacks = ready(Self.notOpen.merging(["publish_error": "rejected"]) { $1 })
            refresh(vc)
            XCTAssertNil(label(vc.content, why))
            XCTAssertEqual(label(vc.content, "The last try failed: rejected")?.textColor, AppTheme.warning)
            XCTAssertEqual(button(vc.content, "Open PR")?.isEnabled, true)
        }
    }

    func testAFailedPublishStaysOnItsCardAndInItsDrawer() throws {
        let error = "Couldn't push queue/s1: rejected", said = "The last try failed: \(error)"
        let d = Daemon()
        d.items = [["id": "q1", "state": "done", "title": "One", "stack": "s1"]]
        d.stacks = ready(Self.notOpen)
        let vc = panel(d)
        d.replies["queue_stack_pr"] = ["ok": false, "error": error]
        func fail() throws {
            try XCTUnwrap(button(vc.content, "Open PR")).performClick(nil)
            vc.say("Something else", false)
            refresh(vc)
            XCTAssertNotNil(label(vc.content, said), "not only the passing notice")
        }
        try fail()
        let line = try XCTUnwrap(label(vc.content, said))
        XCTAssertEqual(line.textColor, AppTheme.warning)
        XCTAssertGreaterThan(top(line), top(try XCTUnwrap(button(vc.content, "Open PR"))))
        try save(vc, "open-pr-failed")
        // cortlandd says it too by then: once is enough.
        d.stacks = ready(Self.notOpen.merging(["publish_error": error]) { $1 })
        refresh(vc)
        XCTAssertEqual(labels(vc.content).filter { $0.contains(error) }, [said])
        vc.openDrawer("q1")
        settle(vc)
        XCTAssertNotNil(label(drawer(vc), said))
        try save(vc, "open-pr-failed-drawer")
        vc.closeDrawer()
        d.stacks = ready(Self.notOpen)

        // Trying again takes it away at once, and its success for good.
        d.replies["queue_stack_pr"] = ["ok": true, "result": ["branch": "queue/s1"]]
        try XCTUnwrap(button(vc.content, "Open PR")).performClick(nil)
        refresh(vc)
        XCTAssertNil(label(vc.content, said))

        // So do its PR, an agent at the fix, and another next step.
        let pr: Object = ["url": "https://github.com/o/r/pull/7", "number": 7]
        let conflict: Object = ["state": "conflict", "action": "start_fix", "label": "Fix with an agent", "headline": "Conflict with main"]
        let open: Object = ["status": "published", "next_action": "none", "pr": pr]
        let atIt = Self.notOpen.merging(["candidate": conflict, "fix_pane": UUID().uuidString]) { $1 }
        let other = Self.notOpen.merging(["candidate": conflict]) { $1 }
        for after in [open, atIt, other] {
            d.stacks = ready(Self.notOpen)
            refresh(vc)
            d.replies["queue_stack_pr"] = ["ok": false, "error": error]
            try fail()
            d.stacks = ready(after)
            refresh(vc)
            XCTAssertNil(label(vc.content, said), "\(after)")
            d.stacks = ready(Self.notOpen)
            refresh(vc)
            XCTAssertNil(label(vc.content, said), "it doesn't come back")
        }
    }

    func testAFixThatCouldntStartStaysOnItsCard() throws {
        let said = "The last try failed: No window attached"
        let checks: [Object] = [["name": "build", "state": "fail"]]
        let failing: Object = ["status": "published", "next_action": "none",
                               "pr": ["url": "https://github.com/o/r/pull/7", "number": 7, "head": "abc", "ci": ["state": "fail", "checks": checks]] as Object]
        let d = Daemon()
        d.items = [["id": "q1", "state": "done", "title": "One", "stack": "s1"]]
        d.stacks = ready(failing)
        let vc = panel(d)
        d.replies["queue_start_fix"] = ["ok": false, "error": "No window attached"]
        try XCTUnwrap(button(vc.content, "Fix with an agent")).performClick(nil)
        refresh(vc)
        XCTAssertNotNil(label(vc.content, said))
        d.stacks = ready(failing.merging(["fix_pane": UUID().uuidString]) { $1 })
        refresh(vc)
        XCTAssertNotNil(button(vc.content, "Go to agent"))
        XCTAssertNil(label(vc.content, said))
    }

    // MARK: - Which button is filled

    private static let recheck: Object = ["action": "recheck", "label": "Recheck", "enabled": true]
    private static let safe: Object = ["safe": true]

    func testTheFilledButtonOfAReview() throws {
        func explain(_ status: String, next: Object = ["action": "review"], current: Bool? = nil) -> Object {
            let safe = next["action"] as? String == "recheck"
            var e: Object = ["status": status, "headline": "Checks couldn't run", "reason": "No window attached.", "next": next, "recheck": ["safe": safe]]
            e["current"] = current
            return e
        }
        var cases: [(name: String, item: Object, filled: [String], first: [String])] = []
        func add(_ name: String, _ item: Object, _ filled: [String], _ first: [String]) { cases.append((name, item, filled, first)) }
        add("timed out", ["timed_out": "1h", "resumable": true, "verdict": "send_back", "checks_explain": explain("couldnt_run", next: Self.recheck)],
            ["Resume"], ["Resume", "Accept", back, "Recheck"])
        add("recheck", ["checks": "fail", "verdict": "send_back", "checks_explain": explain("couldnt_run", next: Self.recheck)],
            ["Recheck"], ["Recheck", "Accept", back])
        add("recheck, moved on", ["checks": "pass", "checks_explain": explain("pass", next: Self.recheck, current: false)],
            ["Recheck"], ["Recheck", "Accept", back])
        add("sent back", ["checks": "fail", "verdict": "send_back", "checks_explain": explain("waited")], [back], ["Accept", back])
        add("yours", ["checks": "pass", "verdict": "needs_you", "checks_explain": explain("pass", current: true)], [], ["Accept", back])
        add("couldn't run", ["checks": "fail", "checks_explain": explain("couldnt_run")], [], ["Accept", back])
        add("waited", ["checks": "fail", "verdict": "accept", "checks_explain": explain("waited")], [], ["Accept", back])
        add("stale", ["checks": "fail", "checks_explain": explain("stale")], [], ["Accept", back])
        add("moved on", ["checks": "pass", "verdict": "accept", "checks_explain": explain("pass", current: false)], [], ["Accept", back])
        add("approved", ["checks": "pass", "verdict": "accept", "checks_explain": explain("pass", current: true)], ["Accept"], ["Accept", back])
        add("no checks", ["checks": "none", "checks_explain": explain("none")], ["Accept"], ["Accept", back])
        add("fails on the base", ["checks": "fail", "checks_explain": explain("not_new")], ["Accept"], ["Accept", back])
        for wide in [false, true] {
            for (name, item, filled, first) in cases {
                let d = Daemon()
                d.items = [["id": "q1", "state": "review", "title": "Export"].merging(item) { $1 }]
                let vc = panel(d, wide: wide)
                let onCard = buttons(vc.content).filter { ["Resume", "Recheck", "Accept", back].contains($0.title) }
                XCTAssertEqual(onCard.map(\.title), first, name)
                XCTAssertEqual(onCard.filter(\.isPrimary).map(\.title), filled, name)
                vc.openDrawer("q1")
                settle(vc)
                let inDrawer = buttons(drawer(vc))
                XCTAssertEqual(inDrawer.filter(\.isPrimary).map(\.title), filled, "\(name), in the drawer")
                XCTAssertEqual(inDrawer.map(\.title).filter(first.contains), first, "\(name), in the drawer")
                if ["recheck", "yours"].contains(name) { try save(vc, "review-\(name)-\(wide ? "tab" : "sidebar")") }
            }
        }
    }

    func testRecheckSaysTheChecksRunAgain() throws {
        let d = Daemon()
        d.items = [["id": "q1", "state": "review", "title": "Export", "checks": "fail",
                    "checks_explain": ["status": "couldnt_run", "next": Self.recheck, "recheck": Self.safe] as Object]]
        let vc = panel(d)
        try XCTUnwrap(button(vc.content, "Recheck")).performClick(nil)
        XCTAssertEqual(d.asked("queue_recheck") as NSArray, [["action": "queue_recheck", "id": "q1", "cwd": "/r/repo"]] as NSArray)
        XCTAssertEqual(vc.notice, "q1's checks run again.")
        d.replies["queue_recheck"] = ["ok": false, "error": "q1's worktree is gone"]
        vc.openDrawer("q1")
        try XCTUnwrap(button(drawer(vc), "Recheck")).performClick(nil)
        XCTAssertEqual(d.asked("queue_recheck").count, 2)
        XCTAssertEqual(vc.notice, "q1's worktree is gone")
    }

    func testTheDrawerOffersRecheckAndUpdateOnlyWhenTheyApply() throws {
        let label = "Update onto main and recheck", head = String(repeating: "a", count: 40), onto = String(repeating: "b", count: 40)
        func drawn(_ checks: String, _ explain: Object) -> (QueuePanelViewController, Daemon, [String]) {
            let d = Daemon()
            d.items = [["id": "q1", "state": "review", "title": "Export", "checks": checks, "checks_explain": explain]]
            let vc = panel(d, wide: true)
            XCTAssertNil(button(vc.content, "Recheck"), "not the next step")
            vc.openDrawer("q1")
            settle(vc)
            return (vc, d, buttons(drawer(vc)).map(\.title))
        }
        let pass = drawn("pass", ["status": "pass", "current": true, "recheck": Self.safe, "update": ["offered": false]])
        XCTAssertFalse(pass.2.contains { $0 == "Recheck" || $0.hasPrefix("Update") }, "\(pass.2)")
        XCTAssertFalse(drawn("fail", ["status": "fail", "recheck": ["safe": false, "why": "its worktree is gone"]]).2.contains("Recheck"))
        XCTAssertTrue(drawn("fail", ["status": "fail", "recheck": Self.safe]).2.contains("Recheck"))
        XCTAssertTrue(drawn("pass", ["status": "pass", "current": false, "recheck": Self.safe]).2.contains("Recheck"))

        var update: Object = ["offered": true, "enabled": true, "label": label, "expect_head": head, "expect_onto": onto]
        func explain() -> Object { ["status": "not_new", "recheck": Self.safe, "update": update, "next": ["action": "update_recheck"]] }
        let (vc, d, titles) = drawn("fail", explain())
        XCTAssertEqual(Array(titles.filter { [label, "Accept", back, "Recheck"].contains($0) }), [label, "Accept", back, "Recheck"])
        XCTAssertEqual(buttons(drawer(vc)).filter(\.isPrimary).map(\.title), [label], "in place of Accept")
        try save(vc, "update-and-recheck")
        try XCTUnwrap(button(drawer(vc), label)).performClick(nil)
        XCTAssertEqual(d.asked("queue_update_base") as NSArray,
                       [["action": "queue_update_base", "id": "q1", "expect_head": head, "expect_onto": onto, "cwd": "/r/repo"]] as NSArray)

        update["enabled"] = false
        update["why_not"] = "it has a PR"
        update["label"] = nil
        let off = try XCTUnwrap(button(drawer(drawn("fail", explain()).0), "Update and recheck"))
        XCTAssertFalse(off.isEnabled)
        XCTAssertEqual(off.toolTip, "it has a PR")
    }

    // MARK: - A worker at a menu

    func testAWorkerAtAPromptIsOpenedNotAnswered() throws {
        let pane = UUID(), says = "Answer it in the worker's pane: an approval or a menu takes a key there."
        for wide in [false, true] {
            let d = Daemon()
            d.items = [["id": "q1", "state": "blocked", "blocked_kind": "prompt", "title": "Export", "pane": pane.uuidString,
                        "reason": "It asks to run npm install"]]
            let vc = panel(d, wide: wide), spy = Spy()
            vc.delegate = spy
            let shown = buttons(vc.content).filter { ["Answer\u{2026}", "Ask an agent", "Open", "Retry"].contains($0.title) }
            XCTAssertEqual(shown.map(\.title), ["Open", "Retry"])
            XCTAssertEqual(shown.map(\.isPrimary), [true, false])
            XCTAssertGreaterThan(top(try XCTUnwrap(label(vc.content, says))), top(shown[0]))
            try save(vc, "prompt-\(wide ? "tab" : "sidebar")")
            shown[0].performClick(nil)
            XCTAssertEqual(spy.tabs, [[pane]])

            d.items[0]["blocked_kind"] = "limit"
            refresh(vc)
            XCTAssertEqual(button(vc.content, "Answer\u{2026}")?.isPrimary, true)
            XCTAssertNil(label(vc.content, says))
        }
    }

    // MARK: - Drop asks twice

    private let again = "Click again to drop", notDropped = "Not dropped"

    private func drop(_ v: NSView) throws -> QueueActionButton {
        try XCTUnwrap(buttons(v).first { ["Drop", again, notDropped].contains($0.title) })
    }

    private func stale() -> Daemon {
        let d = Daemon()
        d.items = [["id": "q1", "state": "stale", "title": "Export"], ["id": "q2", "state": "stale", "title": "Import"]]
        return d
    }

    /// A stack held by a draft fix.
    private func held() -> Daemon {
        let d = Daemon()
        d.items = [["id": "q1", "state": "done", "title": "One", "stack": "s1"],
                   ["id": "q2", "state": "draft", "title": "Fix", "stack": "s1", "fix_of": "q1"]]
        d.stacks = [["id": "s1", "title": "Parser", "items": ["q1", "q2"],
                     "held": ["phases": [["id": "q1"]], "open_fixes": 1,
                              "fixes": [["id": "q2", "title": "Fix", "fix_of": "q1", "pending": true]]] as Object]]
        return d
    }

    func testDropTakesTwoClicksInTheDrawer() throws {
        for wide in [false, true] {
            let d = stale()
            let vc = panel(d, wide: wide)
            XCTAssertNil(button(vc.content, "Drop"), "not on a stale item's card")
            vc.openDrawer("q1")
            settle(vc)
            let first = try drop(drawer(vc)), at = first.convert(first.bounds, to: nil)
            XCTAssertEqual(first.title, "Drop")
            XCTAssertFalse(first.isPrimary)
            XCTAssertEqual(first.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, AppTheme.error)
            try save(vc, "drop-\(wide ? "tab" : "sidebar")")
            first.performClick(nil)
            settle(vc)
            XCTAssertEqual(d.asked("queue_drop").count, 0, "one click sends nothing")
            let armed = try drop(drawer(vc))
            XCTAssertEqual(armed.title, again)
            XCTAssertTrue(armed.isPrimary)
            XCTAssertEqual(armed.bezelColor, AppTheme.error, "filled red")
            XCTAssertEqual(armed.convert(armed.bounds, to: nil), at, "nothing moves under the pointer")
            try save(vc, "drop-armed-\(wide ? "tab" : "sidebar")")

            // A refresh between the clicks builds it anew, still armed.
            d.items[0]["title"] = "Export it"
            refresh(vc)
            let second = try drop(drawer(vc))
            XCTAssertFalse(second === armed)
            XCTAssertEqual(second.title, again)
            second.performClick(nil)
            XCTAssertEqual(d.asked("queue_drop") as NSArray, [["action": "queue_drop", "id": "q1", "cwd": "/r/repo"]] as NSArray)
            XCTAssertNil(vc.drawerId, "it worked")
        }
    }

    func testDropLeftAloneIsDisarmed() throws {
        XCTAssertEqual(QueuePanelViewController().dropWait, 5)
        let d = stale()
        let vc = panel(d)
        vc.dropWait = 0.3
        vc.dropLapsedTime = 0.3
        vc.openDrawer("q1")
        settle(vc)
        let width = try drop(drawer(vc)).frame.width
        try drop(drawer(vc)).performClick(nil)
        waitUntil("it says so") { (try? self.drop(self.drawer(vc)).title) == self.notDropped }
        settle(vc)
        XCTAssertEqual(try drop(drawer(vc)).frame.width, width)
        waitUntil("then it's as before") { (try? self.drop(self.drawer(vc)).title) == "Drop" }
        try drop(drawer(vc)).performClick(nil)
        XCTAssertEqual(try drop(drawer(vc)).title, again)
        XCTAssertEqual(d.asked("queue_drop").count, 0)
        // Another item, or the drawer closed: disarmed.
        vc.openDrawer("q2")
        XCTAssertEqual(try drop(drawer(vc)).title, "Drop")
        vc.openDrawer("q1")
        XCTAssertEqual(try drop(drawer(vc)).title, "Drop")
        try drop(drawer(vc)).performClick(nil)
        vc.closeDrawer()
        vc.openDrawer("q1")
        XCTAssertEqual(try drop(drawer(vc)).title, "Drop")
    }

    func testARefusedDropIsSaid() throws {
        for (error, says) in [("it's running", "Couldn't drop q1: it's running"), ("", "Couldn't drop q1.")] {
            let d = stale()
            d.replies["queue_drop"] = ["ok": false, "error": error]
            let vc = panel(d)
            vc.openDrawer("q1")
            for _ in 0..<2 { try drop(drawer(vc)).performClick(nil) }
            XCTAssertEqual(d.asked("queue_drop").count, 1)
            XCTAssertEqual(vc.notice, says)
            XCTAssertEqual(vc.drawerId, "q1")
            XCTAssertEqual(try drop(drawer(vc)).title, "Drop")
        }
    }

    func testDropTakesTwoClicksOnAHeldStacksCard() throws {
        for wide in [false, true] {
            let d = held()
            let vc = panel(d, wide: wide)
            XCTAssertNil(button(vc.content, "Evidence"))
            let first = try drop(vc.content)
            let at = first.convert(first.bounds, to: nil)
            first.performClick(nil)
            refresh(vc)
            XCTAssertEqual(d.asked("queue_drop").count, 0)
            let armed = try drop(vc.content)
            XCTAssertEqual(armed.title, again)
            XCTAssertEqual(armed.convert(armed.bounds, to: nil), at)
            try save(vc, "held-drop-armed-\(wide ? "tab" : "sidebar")")
            // The drawer's is its own, and closing that leaves the card's.
            vc.openDrawer("q2")
            XCTAssertEqual(try drop(drawer(vc)).title, "Drop")
            vc.closeDrawer()
            try drop(vc.content).performClick(nil)
            XCTAssertEqual(d.asked("queue_drop") as NSArray, [["action": "queue_drop", "id": "q2", "cwd": "/r/repo"]] as NSArray)
        }
    }

    /// A real press through the window, let go 0.1 s later.
    private func click(_ b: NSView, count: Int = 1) throws {
        let window = try XCTUnwrap(b.window), at = b.convert(NSPoint(x: b.bounds.midX, y: b.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                                             pressure: type == .leftMouseDown ? 1 : 0))
        }
        let up = try event(.leftMouseUp)
        if count == 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { NSApp.postEvent(up, atStart: false) } }
            window.sendEvent(try event(.leftMouseDown))
        } else {
            // Ignored, so nothing tracks it until it's let go.
            window.sendEvent(try event(.leftMouseDown))
            window.sendEvent(up)
        }
    }

    func testADoubleClickOnDropOnlyArmsIt() throws {
        _ = NSApplication.shared
        for (d, inDrawer) in [(stale(), true), (held(), false)] {
            let vc = panel(d)
            windows.last?.orderFrontUnseen()
            if inDrawer { vc.openDrawer("q1") }
            settle(vc)
            func place() -> NSView { inDrawer ? drawer(vc) : vc.content }
            try click(try drop(place()))
            settle(vc)
            XCTAssertEqual(try drop(place()).title, again)
            try click(try drop(place()), count: 2)
            settle(vc)
            XCTAssertEqual(d.asked("queue_drop").count, 0)
            XCTAssertEqual(try drop(place()).title, again)
            XCTAssertFalse(vc.model.held)
            XCTAssertEqual(vc.drawerId, inDrawer ? "q1" : nil, "nor does it open what's under it")
            // A click of its own drops it.
            try click(try drop(place()))
            XCTAssertEqual(d.asked("queue_drop").count, 1)
        }
    }
}
