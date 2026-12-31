import AppKit
import CortlandCore
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// The drawer's steps and folded rows, and the rows' and headline's words for
/// an item's step (cortland-linux's queueDrawerShowsTheTimeline). cortlandd is
/// a fake request function; the time is fixed. Each drawer is saved as drawn
/// in cortland-queue-drawer under the temporary folder.
@MainActor
final class QueueDrawerTimelineTests: XCTestCase {
    private typealias Object = [String: JSONValue]

    @MainActor
    private final class Daemon {
        var items: [[String: Any]] = []
        var stacks: [[String: Any]] = []
        var shown: [String: Any] = [:]
        private(set) var asked: [[String: Any]] = []

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    switch request["action"] as? String ?? "" {
                    case "queue_list":
                        reply(["ok": true, "result": ["root": "/r/repo", "items": self.items, "stacks": self.stacks,
                                                      "proposals": [] as [Any], "errors": [] as [Any]] as [String: Any]])
                    case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                    case "queue_show": reply(["ok": true, "result": ["item": self.shown]])
                    default: reply(["ok": true, "result": [:] as [String: Any]])
                    }
                }
            }
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_798_570_000)
    private var windows: [NSWindow] = []
    private var daemons: [Daemon] = []

    override func tearDown() async throws {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        daemons = []
        QueueStepMark.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    }

    // MARK: - An item

    private func ago(_ minutes: Double) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Self.now.addingTimeInterval(-minutes * 60))
    }

    private func step(_ state: String, _ text: String, _ minutes: Double? = nil, _ more: [String: Any] = [:]) -> [String: Any] {
        var o: [String: Any] = ["key": "\(minutes ?? -1):\(text):\(more["reason"] ?? "")", "state": state, "text": text]
        if let minutes { o["ms"] = minutes * 60_000 }
        return o.merging(more) { $1 }
    }

    private let feedback = "An update loses track of whether Enter is safe.\n\nSee **src/a.cpp**: the flag is read before it's set."

    /// Two rounds back, being fixed: the steps of a running item.
    private var runningSteps: [[String: Any]] {
        [step("fold", "1 earlier round", 52, ["steps": [
            step("done", "Worker finished its work", 50, ["body": "Report 1"]), step("done", "Checks passed", 0.4),
            step("failed", "Reviewer sent it back", 1, ["reason": "A question reaches you while the lead is still working."])]]),
         step("done", "Worker fixed it", 18, ["body": "It keeps the flag now.\n\n- `a.cpp`: set first"]),
         step("failed", "Checks failed: daemon", 0.3, ["checks": [["name": "build", "state": "passed", "ms": 61_000],
                                                                  ["name": "daemon", "state": "failed", "ms": 5000]]]),
         step("wait", "Waited for a checks slot", 4),
         step("failed", "Reviewer sent it back", 1, ["reason": "An update loses track of whether Enter is safe.", "body": feedback]),
         step("done", "Its checks ran with no time kept"),
         step("now", "Worker is fixing it", nil, ["since": ago(12), "worker": true]),
         step("next", "Checks"), step("next", "Review")]
    }

    private var fixing: [String: Any] {
        ["text": "Fixing what the reviewer found", "round": 3, "since": ago(12), "began": ago(139)]
    }

    private var texts: [String: Any] {
        ["spec": "Keep the **box** while the drawer is rebuilt.\n\n## Done when\n\nThe box keeps its focus.\n\n## Notes\n\nNone.",
         "report": "What came of it.", "checks": "pass", "checks_results": [["name": "app", "state": "passed"]],
         "evidence": [["path": "/tmp/log.txt", "name": "log.txt", "kind": "text"]],
         "verdict_label": "send it back", "verdict": "send_back", "verdict_text": feedback, "review_model": "opus", "review_round": 2]
    }

    private var running: (list: [String: Any], show: [String: Any]) {
        let item: [String: Any] = ["id": "q8abc", "title": "Make the answer box keep its place", "state": "running", "step": fixing,
                                   "worker": "claude --model opus", "branch": "queue/q8abc", "base": "main"]
        let told: [String: Any] = ["headline": "x", "steps": runningSteps, "now": fixing]
        return (item, item.merging(texts) { $1 }.merging(["timeline": told]) { $1 })
    }

    private func panel(_ d: Daemon, wide: Bool, height: CGFloat = 900) -> QueuePanelViewController {
        daemons.append(d)
        let m = QueuePanelModel(send: d.send, observeEvents: false)
        m.debounce = 0
        m.now = { Self.now }
        let vc = QueuePanelViewController(model: m, inTab: wide, boxes: QueueAnswerBoxes())
        let size = NSSize(width: wide ? 1000 : 320, height: height)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        layOut(vc)
        return vc
    }

    private func open(_ item: (list: [String: Any], show: [String: Any]), wide: Bool, height: CGFloat = 900) -> (QueuePanelViewController, Daemon) {
        let d = Daemon()
        d.items = [item.list]
        d.shown = item.show
        let vc = panel(d, wide: wide, height: height)
        vc.openDrawer(item.list["id"] as? String ?? "")
        layOut(vc)
        return (vc, d)
    }

    // MARK: - Looking at it

    private func layOut(_ vc: NSViewController) { for _ in 0..<3 { vc.view.layoutSubtreeIfNeeded() } }

    private func drawer(_ vc: QueuePanelViewController) -> NSView { vc.view.subviews.last! }

    private func named(_ v: NSView, _ id: String) -> NSView? {
        SidebarPanelFixtures.all(v, NSView.self).first { $0.identifier?.rawValue == id }
    }

    private func labels(_ v: NSView) -> [String] { SidebarPanelFixtures.all(v, NSTextField.self).map(\.stringValue).filter { !$0.isEmpty } }

    private func rows(_ vc: QueuePanelViewController) -> [NSView] {
        SidebarPanelFixtures.all(drawer(vc), NSView.self).filter {
            $0.identifier?.rawValue.hasPrefix("queueStep-") == true
        }
    }

    private func row(_ vc: QueuePanelViewController, _ text: String, _ i: Int = 0) throws -> NSView {
        let found = rows(vc).filter { labels($0).first == text }
        return try XCTUnwrap(found.indices.contains(i) ? found[i] : nil, "\(text) in \(rows(vc).map(labels))")
    }

    private func folds(_ vc: QueuePanelViewController) -> [QueueFoldRow] { SidebarPanelFixtures.all(drawer(vc), QueueFoldRow.self) }

    private func fold(_ vc: QueuePanelViewController, _ title: String) throws -> QueueFoldRow {
        try XCTUnwrap(folds(vc).first { labels($0).first == title }, title)
    }

    /// A click on the row's own first line, sent to what the window finds
    /// there: the window itself gives an app that isn't active no first click.
    private func click(_ v: NSView, during: () -> Void = {}) throws {
        let target = try XCTUnwrap(SidebarPanelFixtures.all(v, QueuePressView.self).first)
        target.scrollToVisible(target.bounds)
        let window = try XCTUnwrap(v.window)
        let label = try XCTUnwrap(SidebarPanelFixtures.all(target, NSTextField.self).first)
        let at = label.convert(NSPoint(x: 4, y: label.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let hit = try XCTUnwrap(window.contentView?.superview?.hitTest(at))
        XCTAssertTrue(hit.isDescendant(of: target), "\(hit)")
        hit.mouseDown(with: try event(.leftMouseDown))
        during()
        hit.mouseUp(with: try event(.leftMouseUp))
    }

    /// From the top of the drawer's content, growing down.
    private func top(_ v: NSView, _ vc: QueuePanelViewController) throws -> CGFloat {
        let document = try XCTUnwrap(v.enclosingScrollView?.documentView)
        return v.convert(v.bounds, to: document).minY
    }

    private func snapshot(_ vc: QueuePanelViewController, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-drawer")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        layOut(vc)
        vc.view.wantsLayer = true
        vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds))
        vc.view.effectiveAppearance.performAsCurrentDrawingAppearance { vc.view.cacheDisplay(in: vc.view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name).png"))
    }

    // MARK: - A running item

    func testARunningItemsStepsAndRowsAtBothWidths() throws {
        for wide in [false, true] {
            let (vc, _) = open(running, wide: wide, height: 1100)
            let headline = try XCTUnwrap(named(drawer(vc), "queueDrawerHeadline") as? NSTextField)
            XCTAssertEqual(headline.stringValue, "Fixing what the reviewer found · round 3 · 2h 19m so far")
            XCTAssertEqual(headline.textColor, QueueDotView.color(role: "running"))
            XCTAssertFalse(labels(drawer(vc)).contains("Status"), "the headline is in its place")

            XCTAssertEqual(rows(vc).map(labels), [
                ["1 earlier round", "52m"], ["Worker fixed it", "18m"], ["Checks failed: daemon", "<1m"], ["Waited for a checks slot", "4m"],
                ["Reviewer sent it back", "An update loses track of whether Enter is safe.", "1m"],
                ["Its checks ran with no time kept"], ["Worker is fixing it", "12m"], ["Checks"], ["Review"],
            ])
            let marks = SidebarPanelFixtures.all(try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueSteps")), QueueStepMark.self)
            XCTAssertEqual(marks.map(\.kind), [.fold(open: false), .done, .failed, .wait, .failed, .done,
                                               .now(QueueDotView.color(role: "running")), .next, .next])
            // One column, 12 points from the text, a line from each mark to the next and none after the last.
            let steps = try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueSteps"))
            XCTAssertEqual(Set(marks.map { $0.convert($0.bounds, to: steps).minX }), [0])
            XCTAssertTrue(marks.allSatisfy { $0.frame.size == NSSize(width: 20, height: 20) })
            let lines = steps.subviews.filter { $0.identifier?.rawValue == "queueStepLine" }
            XCTAssertEqual(lines.count, marks.count - 1)
            XCTAssertTrue(lines.allSatisfy { $0.frame.width == 2 && $0.frame.midX == 10 && $0.frame.height > 5 }, "\(lines.map(\.frame))")
            let first = try XCTUnwrap(SidebarPanelFixtures.all(rows(vc)[1], NSTextField.self).first)
            let text = first.alignmentRect(forFrame: first.convert(first.bounds, to: steps))
            XCTAssertEqual(text.minX, 32, accuracy: 0.5)
            let mark = marks[1].convert(marks[1].bounds, to: steps)
            XCTAssertEqual(mark.midY, text.midY, accuracy: 2, "level with the first line")
            // The one going on now is bold, those to come dimmed.
            func style(_ i: Int) -> NSTextField { SidebarPanelFixtures.all(rows(vc)[i], NSTextField.self)[0] }
            XCTAssertEqual(style(6).font, QueueTextStyle.body.font(wide: wide, weight: .semibold))
            XCTAssertEqual(style(1).font, QueueTextStyle.body.font(wide: wide))
            XCTAssertEqual(style(7).textColor, AppTheme.mutedText)
            let time = try XCTUnwrap(named(rows(vc)[1], "queueStepTime") as? NSTextField)
            XCTAssertEqual(time.alignmentRect(forFrame: time.convert(time.bounds, to: steps)).maxX, steps.bounds.maxX, accuracy: 0.5)
            XCTAssertEqual(time.textColor, AppTheme.secondaryText)

            // The long text under them, in order and closed; then the fields, then the buttons.
            XCTAssertEqual(folds(vc).map { labels($0) }, [["Original request"], ["Done when"], ["How this was verified"]])
            let more = try XCTUnwrap(SidebarPanelFixtures.all(drawer(vc), NSButton.self).first { $0.title == "\u{22EF}" })
            let field = try XCTUnwrap(SidebarPanelFixtures.all(drawer(vc), NSTextField.self).first { $0.stringValue == "Worker" })
            let order = try [headline, steps, folds(vc)[0], folds(vc)[2], field, more].map { try top($0, vc) }
            XCTAssertEqual(order, order.sorted(), "wide \(wide)")
            XCTAssertFalse(labels(drawer(vc)).contains { $0.contains("What came of it.") })
            try snapshot(vc, "running-\(wide ? "tab" : "sidebar")")
        }
    }

    func testAStepOpensOnAClickAndStaysOpenAfterARefresh() throws {
        for wide in [false, true] {
            let (vc, d) = open(running, wide: wide, height: 700)
            let reason = "An update loses track of whether Enter is safe."
            let sentBack = try row(vc, "Reviewer sent it back")
            let was = sentBack.frame.height
            let gap = try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueSteps")).frame.height
            try click(sentBack)
            layOut(vc)
            // The whole feedback in place of the short reason, and the line as tall as it.
            let opened = try row(vc, "Reviewer sent it back")
            XCTAssertNil(named(opened, "queueStepReason"))
            XCTAssertTrue(labels(opened).contains { $0.hasPrefix(reason) && $0.contains("See src/a.cpp") }, "\(labels(opened))")
            XCTAssertGreaterThan(opened.frame.height, was)
            let steps = try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueSteps"))
            let line = steps.subviews.filter { $0.identifier?.rawValue == "queueStepLine" }[4]
            XCTAssertGreaterThan(line.frame.height, opened.frame.height - 20)
            XCTAssertGreaterThan(steps.frame.height, gap)

            try click(try row(vc, "Checks failed: daemon"))
            layOut(vc)
            XCTAssertEqual(labels(try row(vc, "Checks failed: daemon")), ["Checks failed: daemon", "<1m", "build", "1m 1s", "daemon", "5s"])
            try click(try row(vc, "Worker fixed it"))
            layOut(vc)
            XCTAssertTrue(labels(try row(vc, "Worker fixed it")).contains { $0.contains("It keeps the flag now.") })
            try click(try row(vc, "1 earlier round"))
            layOut(vc)
            XCTAssertEqual(rows(vc).prefix(5).map { labels($0)[0] },
                           ["1 earlier round", "Worker finished its work", "Checks passed", "Reviewer sent it back", "Worker fixed it"])
            // Nothing more to say: a click does nothing.
            XCTAssertEqual(SidebarPanelFixtures.all(try row(vc, "Checks"), QueuePressView.self).first?.accessibilityRole(), .staticText)
            try click(try fold(vc, "How this was verified"))
            layOut(vc)
            for link in ["Read report", "Output"] {
                try XCTUnwrap(SidebarPanelFixtures.all(drawer(vc), NSButton.self).first { $0.title == link }).performClick(nil)
                layOut(vc)
            }
            XCTAssertTrue(labels(try fold(vc, "How this was verified")).contains("What came of it."))
            XCTAssertEqual(labels(try XCTUnwrap(named(drawer(vc), "queueVerified-cortland"))), ["Cortland ran", "\u{2713}", "Checks passed", "app · passed"])
            try snapshot(vc, "opened-\(wide ? "tab" : "sidebar")")

            // A refresh, one that lands during a press, and the clock keep what's open and where it's scrolled.
            let scroll = try XCTUnwrap(try row(vc, "Worker fixed it").enclosingScrollView)
            let open = labels(drawer(vc)), y = scroll.contentView.bounds.minY
            XCTAssertGreaterThan(y, 0)
            let old = try fold(vc, "How this was verified")
            vc.model.refresh()
            layOut(vc)
            XCTAssertNil(old.window, "rebuilt")
            XCTAssertEqual(labels(drawer(vc)), open)
            XCTAssertEqual(scroll.contentView.bounds.minY, y, accuracy: 0.5)
            vc.model.tickClock()
            XCTAssertEqual(labels(drawer(vc)), open)
            XCTAssertEqual(scroll.contentView.bounds.minY, y, accuracy: 0.5)

            let pressed = try fold(vc, "How this was verified")
            try click(pressed) {
                XCTAssertTrue(vc.model.held)
                vc.model.refresh()
                XCTAssertNotNil(pressed.window, "a refresh waits for the press")
            }
            RunLoop.main.run(until: Date() + 0.05)
            XCTAssertFalse(vc.model.held)
            XCTAssertFalse(labels(drawer(vc)).contains("What came of it."), "closed by the click")

            // Another item starts closed and at the top; so does this one again.
            d.items.append(["id": "q9abc", "title": "Other", "state": "draft"])
            vc.model.refresh()
            vc.openDrawer("q9abc")
            layOut(vc)
            XCTAssertEqual(scroll.contentView.bounds.minY, 0)
            vc.openDrawer("q8abc")
            layOut(vc)
            XCTAssertNotNil(named(try row(vc, "Reviewer sent it back"), "queueStepReason"))
        }
    }

    func testTheStepGoingOnTicksAndSaysHowFarItsChecksAre() throws {
        var item = running
        item.list["state"] = "blocked"
        item.list["blocked_kind"] = "limit"
        let (vc, d) = open(item, wide: false)
        let asked = d.asked.count
        vc.model.now = { Self.now.addingTimeInterval(180) }
        vc.model.tickClock()
        XCTAssertEqual(d.asked.count, asked)
        XCTAssertEqual(labels(try row(vc, "Worker is fixing it")), ["Worker is fixing it", "15m"], "a wait's too, not only a running item's")

        // The queue's own checks, then the worker's.
        func said(_ step: [String: Any], _ now: [String: Any]) -> String {
            Queue.stepProgress(QueuePanelModel.json(step), now: QueuePanelModel.json(now), at: Self.now)
        }
        let some: [String: Any] = ["progress": ["passed": 3, "failed": 0, "total": 5]]
        let one: [String: Any] = ["progress": ["passed": 3, "failed": 1, "total": 5]]
        let checks = step("now", "Running the checks")
        XCTAssertEqual(said(checks, some), "3 of 5 passed")
        XCTAssertEqual(said(checks, one), "3 of 5 passed · 1 failed")
        XCTAssertEqual(said(checks, [:]), "")
        XCTAssertEqual(said(step("done", "Checks passed", 1), some), "")
        let own = step("now", "Worker is fixing it", nil, ["doing": ["text": "Running the checks", "since": ago(4)]])
        XCTAssertEqual(said(own, some), "Running the checks · 3 of 5 passed · 4m")
        XCTAssertEqual(said(step("now", "x", nil, ["doing": ["text": "Running the checks", "since": ago(0.5)]]), [:]), "Running the checks")
        item.show["timeline"] = ["steps": [own], "now": some]
        d.shown = item.show
        vc.model.now = { Self.now }
        vc.model.refresh()
        XCTAssertEqual(labels(try row(vc, "Worker is fixing it")), ["Worker is fixing it", "Running the checks · 3 of 5 passed · 4m"])
    }

    /// Under the step going on, what the worker is doing: live, else as the
    /// detail has it, and never on a step that isn't the worker's. A finished
    /// turn keeps how long it ran tests.
    func testTheDrawerSaysWhatTheWorkerDoes() throws {
        for wide in [false, true] {
            var item = running
            func show(_ now: [String: Any]) {
                item.show["timeline"] = ["now": fixing, "steps": [step("done", "Worker finished its work", 50, ["tests_ms": 22 * 60_000]),
                                                                  step("failed", "Reviewer sent it back", 1, ["reason": "It loses the flag."]),
                                                                  now, step("next", "Checks"), step("next", "Review")] as [Any]]
            }
            let working = step("now", "Worker is fixing it", nil, ["since": ago(12), "worker": true,
                                                                   "doing": ["text": "Running tests", "since": ago(6.5)]])
            show(working)
            let (vc, d) = open(item, wide: wide)
            func said() throws -> [String] { try labels(row(vc, "Worker is fixing it")).filter { !$0.isEmpty } }
            func live(_ text: String?, _ minutes: Double = 0, id: String = "q8abc", root: String = "/r/repo") {
                vc.model.doingEvent(root: root, id: id, doing: text.map { ["text": .string($0), "since": .string(ago(minutes))] } ?? [:])
                layOut(vc)
            }
            XCTAssertEqual(try said(), ["Worker is fixing it", "Running tests · 6m", "12m"])
            XCTAssertEqual(labels(try row(vc, "Worker finished its work")), ["Worker finished its work", "22m of it running tests", "50m"])
            try snapshot(vc, "running-tests-\(wide ? "tab" : "sidebar")")

            let asked = d.asked.count, shown = try row(vc, "Worker is fixing it"), tall = shown.frame.height
            live("Thinking", 0.1)
            XCTAssertEqual(try said(), ["Worker is fixing it", "Thinking", "12m"], "no minutes yet")
            live(nil)
            XCTAssertLessThan(shown.frame.height, tall, "no empty line")
            XCTAssertEqual(SidebarPanelFixtures.all(shown, NSTextField.self).filter { !$0.isHidden && $0.stringValue.contains("Thinking") }, [])
            live("Building", 2.2)
            XCTAssertEqual(try said(), ["Worker is fixing it", "Building · 2m", "12m"])
            XCTAssertEqual(shown.frame.height, tall, accuracy: 0.5)
            live("Editing files", id: "qother")
            live("Editing files", root: "/r/other")
            XCTAssertEqual(try said(), ["Worker is fixing it", "Building · 2m", "12m"])
            XCTAssertNotNil(shown.window, "the drawer wasn't rebuilt")
            XCTAssertEqual(d.asked.count, asked, "nothing was asked of cortlandd")
            XCTAssertTrue(try XCTUnwrap(SidebarPanelFixtures.all(shown, QueuePressView.self).first).accessibilityLabel()?
                .contains("Building · 2m") == true)

            // The clock and a refresh keep the live one: it's newer than the detail's.
            vc.model.now = { Self.now.addingTimeInterval(180) }
            vc.model.tickClock()
            XCTAssertEqual(try said(), ["Worker is fixing it", "Building · 5m", "15m"])
            vc.model.now = { Self.now }
            live(nil)
            vc.model.refresh()
            layOut(vc)
            XCTAssertEqual(try said(), ["Worker is fixing it", "12m"], "not the detail's old one")

            // Not on a step that isn't the worker's.
            live("Running tests", 6)
            show(step("now", "Waiting for a checks slot", nil, ["since": ago(1)]))
            d.shown = item.show
            vc.model.refresh()
            layOut(vc)
            XCTAssertEqual(labels(try row(vc, "Waiting for a checks slot")), ["Waiting for a checks slot", "1m"])

            // cortlandd stops: neither the live one nor the detail's stays.
            show(working)
            d.shown = item.show
            vc.model.refresh()
            layOut(vc)
            XCTAssertEqual(try said(), ["Worker is fixing it", "Running tests · 6m", "12m"])
            vc.model.doingLost()
            XCTAssertEqual(try said(), ["Worker is fixing it", "12m"])
            vc.model.tickClock()
            XCTAssertEqual(try said(), ["Worker is fixing it", "12m"])
        }
    }

    func testTheRingPulsesOnlyWhileItShowsAndWithoutReduceMotion() throws {
        QueueStepMark.reduceMotion = { false }
        let (vc, _) = open(running, wide: true)
        func mark() throws -> QueueStepMark {
            try XCTUnwrap(SidebarPanelFixtures.all(vc.view, QueueStepMark.self).first { if case .now = $0.kind { true } else { false } })
        }
        let shown = try mark()
        XCTAssertTrue(shown.isPulsing)
        XCTAssertEqual(SidebarPanelFixtures.all(vc.view, QueueStepMark.self).filter(\.isPulsing).count, 1)
        vc.view.isHidden = true
        XCTAssertFalse(shown.isPulsing)
        vc.view.isHidden = false
        XCTAssertTrue(shown.isPulsing)
        vc.closeDrawer()
        XCTAssertFalse(shown.isPulsing, "the drawer isn't showing")
        QueueStepMark.reduceMotion = { true }
        vc.openDrawer("q8abc")
        XCTAssertFalse(try mark().isPulsing)
    }

    // MARK: - What needs the person

    func testAnItemThatNeedsAnAnswerHasItsBoxAboveTheSteps() throws {
        var item = running
        let waits: [String: Any] = ["text": "Waiting for your answer", "round": 1, "since": ago(3), "began": ago(53)]
        item.list.merge(["state": "blocked", "blocked_kind": "question", "reason": "Should Esc clear it?", "step": waits,
                         "pane": UUID().uuidString.lowercased()]) { $1 }
        item.show = item.list.merging(["spec": "Do it.", "question": "Should Esc **clear** the box, or only close the drawer?", "question_at": "1",
                                       "timeline": ["now": waits, "steps": [
                                           step("done", "Worker started work", 50),
                                           step("now", "Waiting for your answer", nil, ["since": ago(3), "reason": "Should Esc clear it?"]),
                                           step("next", "Checks"), step("next", "Review")]] as [String: Any]]) { $1 }
        for wide in [false, true] {
            let (vc, _) = open(item, wide: wide)
            let headline = try XCTUnwrap(named(drawer(vc), "queueDrawerHeadline") as? NSTextField)
            XCTAssertEqual(headline.stringValue, "Waiting for your answer · 53m so far")
            XCTAssertEqual(headline.textColor, QueueDotView.color(role: "blocked"))
            let box = try XCTUnwrap(vc.answerBox).view
            let retry = try XCTUnwrap(SidebarPanelFixtures.all(drawer(vc), NSButton.self).first { $0.title == "Retry" })
            let order = try [headline, box, rows(vc)[0], folds(vc)[0], retry].map { try top($0, vc) }
            XCTAssertEqual(order, order.sorted())
            try snapshot(vc, "needs-answer-\(wide ? "tab" : "sidebar")")
        }
    }

    func testAReviewToDecideHasItsVerdictAndButtonsAboveTheSteps() throws {
        var item = running
        let decide: [String: Any] = ["text": "Waiting for you to decide", "round": 2, "since": ago(5), "began": ago(80)]
        item.list.merge(["state": "review", "step": decide, "checks": "pass", "verdict": "accept", "verdict_label": "approved",
                         "weakened_text": "Weakened tests: test skipped: a.py:12"]) { $1 }
        item.show = item.show.merging(item.list) { $1 }.merging(["verdict_text": "Looks **right**.", "timeline": [
            "now": decide, "steps": [step("done", "Worker finished its work", 50), step("done", "Reviewer approved it", 2),
                                     step("now", "Waiting for you to decide", nil, ["since": ago(5)])]] as [String: Any]]) { $1 }
        func buttons(_ vc: QueuePanelViewController, _ title: String) -> [NSButton] {
            SidebarPanelFixtures.all(drawer(vc), NSButton.self).filter { $0.title == title }
        }
        for wide in [false, true] {
            let (vc, _) = open(item, wide: wide)
            let verdict = try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueDrawerAsk"))
            XCTAssertEqual(labels(verdict), ["Is this OK to accept?", "The work is finished and the reviewer approved it. "
                + "Look over the changes, then accept it or say what to change.", "Read the full review"])
            let warning = try XCTUnwrap(SidebarPanelFixtures.all(drawer(vc), NSTextField.self).first { $0.stringValue.contains("a.py:12") })
            for title in ["Accept", "Send back\u{2026}", "Drop", "\u{22EF}"] { XCTAssertEqual(buttons(vc, title).count, 1, title) }
            let order = try [verdict, warning, buttons(vc, "Accept")[0], rows(vc)[0], folds(vc)[0]].map { try top($0, vc) }
            XCTAssertEqual(order, order.sorted())
            try snapshot(vc, "to-review-\(wide ? "tab" : "sidebar")")
        }
        // Its reviewer or its lead has it: the buttons are the last thing.
        for (key, value) in [("agent_review", "reviewing"), ("lead_asked", "2026-12-29T18:57:53Z")] {
            var other = item
            other.list[key] = value
            other.show[key] = value
            let (vc, _) = open(other, wide: true)
            XCTAssertNil(named(drawer(vc), "queueFullWidth-queueDrawerAsk"), key)
            XCTAssertGreaterThan(try top(buttons(vc, "Accept")[0], vc), try top(folds(vc)[0], vc), key)
        }
        // Stuck on something else: why, and its buttons, above the steps too.
        var stuck = item
        for key in ["state": "blocked", "blocked_kind": "limit", "reason": "Usage limit until 5pm"] {
            stuck.list[key.key] = key.value
            stuck.show[key.key] = key.value
        }
        let (vc, _) = open(stuck, wide: false)
        XCTAssertTrue(labels(drawer(vc)).contains("THE WORKER HIT A USAGE LIMIT"))
        XCTAssertLessThan(try top(buttons(vc, "Retry")[0], vc), try top(rows(vc)[0], vc))
    }

    func testAFinishedItemSaysWhatCameOfIt() throws {
        let item: [String: Any] = ["id": "q8abc", "title": "Make the answer box keep its place", "state": "done", "finished": "2026-12-29T18:00:00Z",
                                   "branch": "queue/q8abc", "base": "main", "accepted_by": "you"]
        let show = item.merging(texts) { $1 }.merging(["verdict": "accept", "verdict_label": "approved", "timeline": [
            "headline": "Accepted · 2 rounds · 1h 14m in all",
            "steps": [step("done", "Worker finished its work", 50), step("done", "Checks passed", 0.5),
                      step("failed", "Reviewer sent it back", 1, ["reason": "A question reaches you while the lead is still working."]),
                      step("done", "Worker fixed it", 18), step("done", "Checks passed", 0.5), step("done", "Reviewer approved it", 2),
                      step("wait", "Waited for you", 2), step("done", "You accepted it")]] as [String: Any]]) { $1 }
        for wide in [false, true] {
            let d = Daemon()
            d.items = [item]
            d.shown = show
            let vc = panel(d, wide: wide)
            vc.openDrawer("q8abc", readOnly: true)
            layOut(vc)
            let headline = try XCTUnwrap(named(drawer(vc), "queueDrawerHeadline") as? NSTextField)
            XCTAssertEqual(headline.stringValue, "Accepted · 2 rounds · 1h 14m in all")
            XCTAssertEqual(headline.textColor, QueueDotView.color(role: "done"))
            XCTAssertEqual(rows(vc).count, 8)
            XCTAssertNil(named(drawer(vc), "queueFullWidth-queueDrawerVerdict"), "nothing to decide")
            XCTAssertTrue(labels(drawer(vc)).contains("Accepted by"))
            try snapshot(vc, "finished-\(wide ? "tab" : "sidebar")")
        }
    }

    func testACardsEvidenceButtonOpensItsRowAndScrollsToIt() throws {
        for wide in [false, true] {
            let d = Daemon()
            d.items = [["id": "q8abc", "state": "done", "title": "One", "stack": "s1abc"]]
            d.stacks = [["id": "s1abc", "title": "Parser", "items": ["q8abc"],
                         "ready": ["branch": "queue/s1", "commit": "abc", "base": "main", "phases": [["id": "q8abc", "evidence": 1]], "evidence": 1]]]
            d.shown = running.show.merging(["state": "done"]) { $1 }
            let vc = panel(d, wide: wide, height: 260)
            func evidence() throws {
                try XCTUnwrap(SidebarPanelFixtures.all(vc.content, NSButton.self).first { $0.title == "Evidence" }).performClick(nil)
                layOut(vc)
            }
            try evidence()
            func files() -> [String] {
                named(drawer(vc), "queueVerifiedContent-evidence").map { SidebarPanelFixtures.all($0, NSButton.self).map(\.title) } ?? []
            }
            let row = try fold(vc, "How this was verified")
            XCTAssertEqual(files(), ["log.txt"], "open")
            let scroll = try XCTUnwrap(row.enclosingScrollView)
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 100)
            XCTAssertTrue(scroll.contentView.bounds.intersects(row.convert(row.bounds, to: scroll.contentView)))
            XCTAssertFalse(labels(drawer(vc)).contains("What came of it."), "only that one")
            // Closed by hand, the button opens it again.
            try click(row)
            layOut(vc)
            XCTAssertEqual(files(), [])
            try evidence()
            XCTAssertEqual(files(), ["log.txt"])
        }
    }

    func testWithoutAStepTheDrawerKeepsTodaysWords() throws {
        var item = running
        item.list["step"] = nil
        item.list["started"] = ago(76)
        item.list["review_round"] = 2
        item.show["timeline"] = nil
        item.show["step"] = nil
        let (vc, _) = open(item, wide: false)
        XCTAssertEqual((named(drawer(vc), "queueDrawerHeadline") as? NSTextField)?.stringValue, "Revising (round 3) · 1h 16m")
        XCTAssertTrue(labels(vc.content).contains("q8abc · Revising (round 3) · 1h 16m"))
        XCTAssertNil(named(drawer(vc), "queueFullWidth-queueSteps"))
        XCTAssertEqual(folds(vc).count, 3)
    }

    // MARK: - The words

    private func station(_ item: [String: Any]) -> Object {
        let o = item.merging(["id": "q8abc", "title": "T"]) { $1 }
        let v = QueuePanel.view(items: [.object(QueuePanelModel.json(o))], stacks: [], nowMs: Int64(Self.now.timeIntervalSince1970 * 1000))
        return v["loose"]?.arrayValue?.first?.objectValue ?? [:]
    }

    func testEachStatesWords() {
        func step(_ text: String, round: Int = 1) -> [String: Any] { ["text": text, "round": round, "since": ago(2), "began": ago(76)] }
        let times = "2m (1h 16m in all)", decide = "Waiting for you to decide"
        let cases: [([String: Any], String)] = [
            (["state": "running", "step": step("Fixing what the reviewer found", round: 3)], "Fixing what the reviewer found · round 3 · \(times)"),
            (["state": "running", "step": step("Working"), "shells": 1, "auto_resumes": 1],
             "Working · \(times) · waiting on 1 background shell · Recovered once"),
            (["state": "running", "step": step("Working"), "shells": 2, "auto_resumes": 3],
             "Working · \(times) · waiting on 2 background shells · Recovered 3 times"),
            (["state": "checking", "step": step("Running the checks")], "Running the checks · \(times)"),
            (["state": "checking", "step": step("Waiting for a checks slot"), "waiting": "waits: 2 of 5 in line"],
             "Waiting for a checks slot · \(times) · 2 of 5 in line"),
            (["state": "review", "agent_review": "reviewing", "step": step("Being reviewed", round: 2)], "Being reviewed · round 2 · \(times)"),
            (["state": "review", "lead_asked": "x", "verdict": "send_back", "step": step("Waiting for the lead to decide")],
             "Waiting for the lead to decide · \(times)"),
            (["state": "review", "timed_out": "1h", "step": step(decide)], "\(decide) · \(times) · timed out after 1h"),
            (["state": "review", "verdict": "accept", "checks": "pass", "step": step(decide)], "\(decide) · \(times) · agent: approved"),
            (["state": "review", "checks": "pass", "step": step(decide)], "\(decide) · \(times) · checks pass"),
            (["state": "review", "checks": "fail", "step": step(decide)], "\(decide) · \(times) · checks failing"),
            (["state": "review", "checks": "none", "step": step(decide)], "\(decide) · \(times) · no checks"),
            (["state": "review", "reason": "worker exited", "step": step(decide)], "\(decide) · \(times) · worker exited"),
            (["state": "blocked", "blocked_kind": "question", "step": step("Waiting for your answer")], "Waiting for your answer · \(times)"),
            (["state": "blocked", "blocked_kind": "question", "lead_asked": "x", "step": step("Waiting for the lead's answer")],
             "Waiting for the lead's answer · \(times) · on its way to the lead"),
            (["state": "blocked", "blocked_kind": "question", "lead_asked": "x", "lead_delivered": "y", "step": step("Waiting for the lead's answer")],
             "Waiting for the lead's answer · \(times)"),
            (["state": "stale", "step": step(decide)], "\(decide) · \(times) · base changed"),
        ]
        for (item, words) in cases {
            let s = station(item), text = (item["step"] as? [String: Any])?["text"] as? String ?? ""
            XCTAssertEqual(s["status"]?.stringValue, words)
            XCTAssertEqual(s["brief"]?.stringValue, text)
            // Yours to decide: how long it has waited for you.
            let yours = s["ask"] != nil
            XCTAssertEqual(yours, ["agent: approved", "checks pass", "no checks"].contains { words.hasSuffix($0) }, words)
            XCTAssertEqual(s["headline"]?.stringValue, yours ? "Waiting for you · 2m" : words.replacingOccurrences(of: times, with: "1h 16m so far"))
        }
        // A step says nothing of an item that isn't under way.
        for state in ["draft", "ready"] {
            let s = station(["state": state, "step": step("Working")])
            XCTAssertEqual(s["status"]?.stringValue, state.capitalized)
            XCTAssertNil(s["brief"])
            XCTAssertNil(s["headline"])
        }
    }

    func testTheSidebarsRowHasTheStepAloneAndTheRestAsItsTooltip() throws {
        let whole = "q8abc · Fixing what the reviewer found · round 3 · 12m (2h 19m in all)"
        let d = Daemon()
        d.items = [running.list]
        let narrow = panel(d, wide: false)
        let row = try XCTUnwrap(named(narrow.content, "queueStation-q8abc"))
        let line = try XCTUnwrap(SidebarPanelFixtures.all(row, NSTextField.self).last)
        XCTAssertEqual(line.stringValue, "q8abc · Fixing what the reviewer found")
        XCTAssertEqual(line.toolTip, whole)
        let wide = panel(d, wide: true)
        XCTAssertTrue(labels(try XCTUnwrap(named(wide.content, "queueStation-q8abc"))).contains(whole))
    }

    func testDoneWhenIsItsPartOfTheSpecElseItsField() {
        XCTAssertEqual(QueuePanel.doneWhen(spec: "Do.\n\n## Done when\n\nIt works.\n\n### All of\n- a\n\n## Notes\nx", field: "verify"),
                       "It works.\n\n### All of\n- a")
        XCTAssertEqual(QueuePanel.doneWhen(spec: "```\n# Done when\n```\nDo.", field: "The page loads."), "The page loads.")
        XCTAssertEqual(QueuePanel.doneWhen(spec: "Do.", field: ""), "The repository's checks pass.")
    }
}
