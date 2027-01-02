import AppKit
import CortlandCore
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// Dragging a stack or a loose item to change the queue's order, in the sidebar,
/// in the full tab and on the page of every repository. cortlandd is a fake request function throughout.
/// Each look is saved as a PNG in the temporary folder.
@MainActor
final class QueueDragTests: XCTestCase {
    private typealias Object = [String: Any]
    private static let web = "/r/web", api = "/r/api"

    @MainActor
    private final class Daemon {
        /// Each repository's items, in cortlandd's order, and its stacks.
        var items: [String: [Object]] = [:]
        var stacks: [String: [Object]] = [:]
        var error = ""
        /// Keeps queue_order's answers until `answer`.
        var holds = false
        private var held: [() -> Void] = []
        private(set) var orders: [Object] = []
        var ids: [[String]] { orders.map { $0["ids"] as? [String] ?? [] } }
        func answer() { held.removeFirst()() }

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    let cwd = request["cwd"] as? String ?? ""
                    switch request["action"] as? String ?? "" {
                    case "queue_overview":
                        reply(["ok": true, "result": ["needs_you": 0, "repos": self.items.keys.sorted().map { ["root": $0, "needs_you": 0] }] as Object])
                    case "queue_list":
                        reply(["ok": true, "result": ["root": cwd, "items": self.items[cwd] ?? [], "stacks": self.stacks[cwd] ?? [],
                                                      "proposals": [], "errors": []] as Object])
                    case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                    case "queue_show":
                        let item = self.items[cwd]?.first { $0["id"] as? String == request["id"] as? String }
                        reply(item.map { ["ok": true, "result": ["item": $0]] } ?? ["ok": false, "error": "No queue item"])
                    case "queue_order":
                        self.orders.append(request)
                        let answer = {
                            guard self.error.isEmpty else { return reply(["ok": false, "error": self.error]) }
                            let ids = request["ids"] as? [String] ?? [], all = self.items[cwd] ?? []
                            func named(_ id: String) -> Object? { all.first { $0["id"] as? String == id } }
                            self.items[cwd] = ids.compactMap(named) + all.filter { !ids.contains($0["id"] as? String ?? "") }
                            reply(["ok": true, "result": ["order": ids]])
                        }
                        if self.holds { self.held.append(answer) } else { answer() }
                    default: reply(["ok": true, "result": [:] as Object])
                    }
                }
            }
        }
    }

    private var windows: [NSWindow] = []
    private var keep: [AnyObject] = []
    private var pressed: NSView?
    private let foldFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-folds-\(UUID().uuidString).json")
    private let buttonIsDown = QueueDragRow.buttonIsDown

    override func setUp() async throws {
        _ = NSApplication.shared
        QueueDragRow.buttonIsDown = { true }
    }

    override func tearDown() async throws {
        QueueDragRow.buttonIsDown = buttonIsDown
        keep.forEach { ($0 as? QueuePageViewController)?.setActive(false) }
        windows.forEach { $0.orderOut(nil) }
        (windows, keep) = ([], [])
        try? FileManager.default.removeItem(at: foldFile)
    }

    // MARK: - Sample work

    private func item(_ id: String, _ title: String, _ state: String = "ready", stack: String = "", _ more: Object = [:]) -> Object {
        var o: Object = ["id": id, "title": title, "state": state]
        if !stack.isEmpty { o["stack"] = stack }
        return o.merging(more) { $1 }
    }

    /// Two stacks and three loose items, one with a fix.
    private func daemon() -> Daemon {
        let d = Daemon()
        d.items[Self.web] = [
            item("qa1", "Read the file", "done", stack: "sa"), item("qa2", "Show a preview", stack: "sa"), item("qa3", "Undo", stack: "sa"),
            item("qb1", "Index the text", stack: "sb"), item("qb2", "Search box", stack: "sb"),
            item("qx", "Dark mode"), item("qy", "Sign-in message"), item("qyf", "Typo in the message", ["fix_of": "qy"]),
            item("qz", "Rate limits", "draft"),
            item("qold", "Cover", "done", ["finished": "2026-12-22T10:00:00Z"]),
        ]
        d.stacks[Self.web] = [["id": "sa", "title": "Import from CSV", "items": ["qa1", "qa2", "qa3"]],
                              ["id": "sb", "title": "Search", "items": ["qb1", "qb2"]]]
        keep.append(d)
        return d
    }
    private func item(_ id: String, _ title: String, _ more: Object) -> Object { item(id, title, "ready", more) }

    private let first = ["qa1", "qa2", "qa3", "qb1", "qb2", "qx", "qy", "qyf", "qz"]
    private let swapped = ["qb1", "qb2", "qa1", "qa2", "qa3", "qx", "qy", "qyf", "qz"]

    // MARK: - Helpers

    private func show(_ vc: NSViewController, _ size: NSSize) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        window.orderFrontUnseen()
        windows.append(window)
        keep.append(vc)
    }

    private func panel(_ d: Daemon, wide: Bool = false, height: CGFloat = 760) -> QueuePanelViewController {
        let m = QueuePanelModel(send: d.send, observeEvents: false)
        m.debounce = 0
        m.active = true
        let vc = QueuePanelViewController(model: m, inTab: wide, boxes: QueueAnswerBoxes())
        show(vc, NSSize(width: wide ? 1000 : 340, height: height))
        m.follow(directory: Self.web, paneId: "")
        settle(vc.view)
        return vc
    }

    private func page(_ d: Daemon, width: CGFloat) -> QueuePageViewController {
        d.items[Self.api] = [item("qr", "Export as CSV"), item("qs", "Request log")]
        let page = QueuePageViewController(directory: Self.web, send: d.send, foldFile: foldFile)
        page.overview.debounce = 0
        page.setActive(true)
        show(page, NSSize(width: width, height: 1100))
        settle(page.view)
        for repo in page.repos { repo.panel.model.debounce = 0 }
        settle(page.view)
        return page
    }

    private func settle(_ view: NSView, _ turns: Int = 10) {
        for _ in 0..<turns {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.01)
        }
    }

    private func all<T: NSView>(_ v: NSView, _ type: T.Type) -> [T] { SidebarPanelFixtures.all(v, type).filter { !$0.isHiddenOrHasHiddenAncestor } }
    private func rows(_ v: NSView) -> [QueueDragRow] {
        all(v, QueueDragRow.self).sorted { a, b in
            let p = a.convert(a.bounds, to: nil), q = b.convert(b.bounds, to: nil)
            return abs(p.maxY - q.maxY) > 2 ? p.maxY > q.maxY : p.minX < q.minX
        }
    }
    private func row(_ v: NSView, _ key: String, line: UInt = #line) throws -> QueueDragRow {
        try XCTUnwrap(all(v, QueueDragRow.self).first { $0.key == key }, key, line: line)
    }
    private func marks(_ v: NSView) -> (picture: NSView?, line: NSView?) {
        func named(_ id: String) -> NSView? { SidebarPanelFixtures.all(v, NSView.self).first { $0.identifier?.rawValue == id } }
        return (named("queueDragged"), named("queueDropLine"))
    }

    private func event(_ type: NSEvent.EventType, _ at: NSPoint, _ window: NSWindow, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks,
                                         pressure: type == .leftMouseUp ? 0 : 1))
    }
    private func middle(_ v: NSView) -> NSPoint { v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil) }
    /// On its title: for a track, its header.
    private func grip(_ row: QueueDragRow) throws -> NSPoint {
        let title = all(row, QueueActionButton.self).first { !$0.isBordered } ?? all(row, NSTextField.self).first
        return try middle(XCTUnwrap(title))
    }
    /// A point over the top edge of `row`, or under its bottom one.
    private func above(_ row: NSView) -> NSPoint {
        let r = row.convert(row.bounds, to: nil)
        return NSPoint(x: r.midX, y: r.maxY - 2)
    }
    private func under(_ row: NSView) -> NSPoint {
        let r = row.convert(row.bounds, to: nil)
        return NSPoint(x: r.midX, y: r.minY - 30)
    }

    /// What the press landed on gets the rest of it, as in a window that's in use
    /// (this one never is, and would take the first click for itself).
    private func press(_ v: NSView, at p: NSPoint) throws {
        let window = try XCTUnwrap(v.window), content = try XCTUnwrap(window.contentView)
        let hit = try XCTUnwrap(content.hitTest(XCTUnwrap(content.superview).convert(p, from: nil)))
        pressed = hit
        hit.mouseDown(with: try event(.leftMouseDown, p, window))
    }
    private func drag(_ v: NSView, from: NSPoint, to: NSPoint) throws {
        let window = try XCTUnwrap(v.window)
        for i in 1...10 {
            let t = CGFloat(i) / 10
            pressed?.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), window))
        }
    }
    private func release(_ v: NSView, at p: NSPoint) throws {
        pressed?.mouseUp(with: try event(.leftMouseUp, p, XCTUnwrap(v.window)))
        pressed = nil
    }
    private func move(_ v: NSView, from: NSPoint, to: NSPoint) throws {
        try press(v, at: from)
        try drag(v, from: from, to: to)
        try release(v, at: to)
        settle(v)
    }
    private func escape(_ window: NSWindow) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                       context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)))
    }

    private func save(_ view: NSView, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-drag")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    // MARK: - 1. A stack

    func testTheSecondStackAboveTheFirstSendsEveryIdInTheNewOrder() throws {
        for wide in [false, true] {
            let d = daemon(), vc = panel(d, wide: wide)
            XCTAssertEqual(rows(vc.view).map(\.key), ["s:sa", "s:sb", "q:qx", "q:qy", "q:qz"])
            let from = try grip(row(vc.view, "s:sb")), to = try above(row(vc.view, "s:sa"))
            try press(vc.view, at: from)
            try drag(vc.view, from: from, to: to)
            let shown = marks(vc.view)
            XCTAssertNotNil(shown.picture)
            XCTAssertEqual(shown.line?.isHidden, false)
            XCTAssertTrue(NSCursor.current === NSCursor.closedHand)
            // The sidebar behind the panel isn't here.
            if !wide { vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor }
            try save(vc.view, "stack-\(wide ? "tab" : "sidebar")")
            try release(vc.view, at: to)
            settle(vc.view)
            XCTAssertEqual(d.ids, [swapped])
            XCTAssertEqual(d.orders.first?["cwd"] as? String, Self.web)
            XCTAssertEqual(rows(vc.view).map(\.key), ["s:sb", "s:sa", "q:qx", "q:qy", "q:qz"])
            XCTAssertNil(marks(vc.view).picture)
            XCTAssertNil(marks(vc.view).line)
            XCTAssertNil(vc.drawerId)
        }
    }

    /// As queueCompactTrackDragFromDotReorders on Linux.
    func testADragFromADotMovesItsStack() throws {
        for wide in [false, true] {
            let d = daemon(), vc = panel(d, wide: wide)
            let dot = try XCTUnwrap(all(row(vc.view, "s:sa"), QueueDotView.self).first)
            try move(vc.view, from: middle(dot), to: under(row(vc.view, "s:sb")))
            XCTAssertEqual(d.ids, [swapped])
            settle(vc.view)
            XCTAssertNil(vc.drawerId, "the dot wasn't clicked")
        }
    }

    // MARK: - 2. Among its kind

    func testALooseItemStaysAmongTheLooseItems() throws {
        let d = daemon(), vc = panel(d)
        // Over the stacks: first of its kind, with its fix.
        try move(vc.view, from: grip(row(vc.view, "q:qy")), to: above(row(vc.view, "s:sa")))
        XCTAssertEqual(d.ids.last, ["qa1", "qa2", "qa3", "qb1", "qb2", "qy", "qyf", "qx", "qz"])
        // Past the end: last of its kind.
        try move(vc.view, from: grip(row(vc.view, "q:qy")), to: NSPoint(x: 100, y: 2))
        XCTAssertEqual(d.ids.last, ["qa1", "qa2", "qa3", "qb1", "qb2", "qx", "qz", "qy", "qyf"])
        // A stack let go past the loose items is the last stack.
        try move(vc.view, from: grip(row(vc.view, "s:sa")), to: NSPoint(x: 100, y: 2))
        XCTAssertEqual(d.ids.last, ["qb1", "qb2", "qa1", "qa2", "qa3", "qx", "qz", "qy", "qyf"])
        XCTAssertEqual(d.orders.count, 3)
    }

    /// Side by side in the full tab: it lands by where the pointer is on the line.
    func testALooseItemMovesAlongItsLineInTheFullTab() throws {
        let d = daemon(), vc = panel(d, wide: true)
        let from = try grip(row(vc.view, "q:qx")), y = try row(vc.view, "q:qz")
        let end = y.convert(NSPoint(x: y.bounds.maxX - 4, y: y.bounds.midY), to: nil)
        try press(vc.view, at: from)
        try drag(vc.view, from: from, to: end)
        try save(vc.view, "loose-tab")
        try release(vc.view, at: end)
        settle(vc.view)
        XCTAssertEqual(d.ids, [["qa1", "qa2", "qa3", "qb1", "qb2", "qy", "qyf", "qz", "qx"]])
    }

    func testTheOrderAmongMixedUnits() {
        func unit(_ kind: String, _ id: String, _ items: [String]) -> JSONValue {
            .object([kind: .string(id), "items": .array(items.map { .string($0) })])
        }
        let view: QueuePanel.Object = ["units": .array([unit("item", "q1", ["q1"]), unit("stack", "s1", ["q2", "q3"]),
                                                        unit("item", "q4", ["q4", "q5"]), unit("stack", "s2", ["q6"])])]
        func moved(_ key: String, _ before: String) -> [String]? { QueuePanel.movedOrder(view, moving: key, before: before) }
        XCTAssertEqual(moved("q:q4", "q:q1"), ["q4", "q5", "q1", "q2", "q3", "q6"])
        XCTAssertEqual(moved("q:q1", ""), ["q2", "q3", "q4", "q5", "q1", "q6"])
        XCTAssertEqual(moved("s:s2", "s:s1"), ["q1", "q6", "q2", "q3", "q4", "q5"])
        XCTAssertNil(moved("q:q1", "q:q4"), "it's there already")
        XCTAssertNil(moved("s:s2", ""))
        XCTAssertNil(moved("q:q4", "s:s1"), "not among the stacks")
        XCTAssertNil(moved("q:gone", ""))
    }

    // MARK: - 3. Nothing to send

    func testLetGoInPlaceAndEscapeSendNothing() throws {
        for wide in [false, true] {
            let d = daemon(), vc = panel(d, wide: wide)
            for key in ["s:sa", "q:qx"] {
                let from = try grip(row(vc.view, key)), away = NSPoint(x: from.x, y: from.y - 9)
                try press(vc.view, at: from)
                try drag(vc.view, from: from, to: away)
                XCTAssertNotNil(marks(vc.view).picture)
                XCTAssertEqual(marks(vc.view).line?.isHidden, true)
                try release(vc.view, at: away)
                settle(vc.view)

                let end = NSPoint(x: from.x, y: 2), window = try XCTUnwrap(vc.view.window)
                try press(vc.view, at: from)
                try drag(vc.view, from: from, to: end)
                try escape(window)
                XCTAssertNil(marks(vc.view).picture)
                XCTAssertNil(marks(vc.view).line)
                XCTAssertFalse(vc.model.held)
                try drag(vc.view, from: end, to: from)
                XCTAssertNil(marks(vc.view).picture, "it doesn't start again")
                try release(vc.view, at: from)
            }
            settle(vc.view, 80)
            XCTAssertEqual(d.orders.count, 0)
            XCTAssertNil(vc.drawerId)
            XCTAssertEqual(rows(vc.view).map(\.key), ["s:sa", "s:sb", "q:qx", "q:qy", "q:qz"])
        }
    }

    func testAPressThatHardlyMovesIsAClick() throws {
        XCTAssertGreaterThan(QueueDragRow.dragDistance, 1)
        for wide in [false, true] {
            let d = daemon(), vc = panel(d, wide: wide)
            func click(_ p: NSPoint) throws {
                let near = NSPoint(x: p.x, y: p.y - QueueDragRow.dragDistance + 1)
                try press(vc.view, at: p)
                try drag(vc.view, from: p, to: near)
                XCTAssertNil(marks(vc.view).picture)
                try release(vc.view, at: near)
                settle(vc.view, 5)
            }
            try click(middle(XCTUnwrap(all(row(vc.view, "s:sa"), QueueDotView.self)[1])))
            XCTAssertEqual(vc.drawerId, "qa2")
            vc.closeDrawer()
            settle(vc.view)
            try click(grip(row(vc.view, "q:qx")))
            // A loose item's click waits out a double click.
            settle(vc.view, Int(NSEvent.doubleClickInterval * 100) + 20)
            XCTAssertEqual(vc.drawerId, "qx")
            vc.closeDrawer()
            settle(vc.view)
            if !wide {
                let before = all(vc.view, QueueClickRow.self).count
                try click(grip(row(vc.view, "s:sa")))
                XCTAssertEqual(all(vc.view, QueueClickRow.self).count, before + 3, "its title opens the track")
                try click(grip(row(vc.view, "s:sa")))
                XCTAssertEqual(all(vc.view, QueueClickRow.self).count, before)
            }
            XCTAssertEqual(d.orders.count, 0)
        }
    }

    /// The hand is over what drags, and not over a row's buttons or an open drawer.
    func testButtonsKeepTheirClicksAndAreNotUnderTheHand() throws {
        for wide in [false, true] {
            let d = daemon(), vc = panel(d, wide: wide)
            let draft = try row(vc.view, "q:qz"), ready = try XCTUnwrap(all(draft, QueueActionButton.self).first { $0.title == "Mark ready" })
            let parent = try XCTUnwrap(draft.superview)
            func hit(_ v: NSView) -> NSView? { draft.hitTest(parent.convert(middle(v), from: nil)) }
            XCTAssertTrue(hit(ready) === ready)
            let title = try XCTUnwrap(all(draft, NSTextField.self).first)
            XCTAssertTrue(hit(title) === draft)
            func hand(_ row: QueueDragRow, _ v: NSView) -> Bool { row.handleRects.contains { $0.contains(row.convert(middle(v), from: nil)) } }
            XCTAssertTrue(hand(draft, title))
            XCTAssertFalse(hand(draft, ready))
            vc.openDrawer("qx")
            settle(vc.view)
            let now = try row(vc.view, "q:qz"), cover = try XCTUnwrap(vc.queueCovers.first)
            let over = cover.convert(cover.bounds, to: now)
            XCTAssertFalse(now.handleRects.contains { $0.intersects(over.insetBy(dx: 1, dy: 1)) })
        }
    }

    // MARK: - 4. On the full page

    func testPageDragsWithinOneRepository() throws {
        for width: CGFloat in [1000, 420] {
            let d = daemon(), page = page(d, width: width)
            XCTAssertEqual(page.repos.map(\.root), [Self.web, Self.api])
            // Past every other repository.
            let bottom = NSPoint(x: 395, y: 2)
            try move(page.view, from: grip(row(page.view, "q:qx")), to: bottom)
            XCTAssertEqual(d.orders.map { $0["cwd"] as? String }, [Self.web])
            XCTAssertEqual(d.ids.last, ["qa1", "qa2", "qa3", "qb1", "qb2", "qy", "qyf", "qz", "qx"])
            // And the other one's goes to it, from over the first.
            try move(page.view, from: grip(row(page.view, "q:qs")), to: NSPoint(x: 10, y: 1000))
            XCTAssertEqual(d.orders.last?["cwd"] as? String, Self.api)
            XCTAssertEqual(d.ids.last, ["qs", "qr"])
            XCTAssertEqual(d.orders.count, 2)
        }
    }

    /// Folded to a short row for each piece of work, the same.
    func testAFoldedRepositorysRowsDragToo() throws {
        let d = daemon(), page = page(d, width: 1000)
        page.repos[0].panel.onFold?()
        settle(page.view)
        // A draft alone has no row there, and stays before what's let go last.
        XCTAssertEqual(rows(page.view).prefix(4).map(\.key), ["s:sa", "s:sb", "q:qx", "q:qy"])
        try move(page.view, from: grip(row(page.view, "s:sb")), to: above(row(page.view, "s:sa")))
        XCTAssertEqual(d.ids.last, swapped)
        try move(page.view, from: grip(row(page.view, "q:qx")), to: NSPoint(x: 100, y: 2))
        XCTAssertEqual(d.ids.last, ["qb1", "qb2", "qa1", "qa2", "qa3", "qy", "qyf", "qz", "qx"])
        let p = try grip(row(page.view, "q:qy"))
        try press(page.view, at: p)
        try release(page.view, at: p)
        settle(page.view)
        XCTAssertEqual(page.repos[0].panel.drawerId, "qy")
    }

    // MARK: - 5. An update during a drag

    func testAnUpdateDuringADragWaitsUntilItsOver() throws {
        let d = daemon(), vc = panel(d)
        vc.model.holdLimit = 0.1
        let mine = try row(vc.view, "s:sb"), from = try grip(mine), to = try above(row(vc.view, "s:sa"))
        try press(vc.view, at: from)
        try drag(vc.view, from: from, to: NSPoint(x: from.x, y: from.y + 8))
        d.items[Self.web]![5]["title"] = "Darker mode"
        vc.model.refresh()
        vc.showNotice("Something was done.", isError: false)
        settle(vc.view, 30)  // longer than a press holds
        XCTAssertTrue(vc.model.held)
        XCTAssertTrue(try row(vc.view, "s:sb") === mine)
        XCTAssertNotNil(marks(vc.view).picture)
        XCTAssertFalse(all(vc.view, NSTextField.self).contains { $0.stringValue == "Darker mode" })
        try drag(vc.view, from: from, to: to)
        try release(vc.view, at: to)
        settle(vc.view)
        XCTAssertEqual(d.ids, [swapped])
        XCTAssertTrue(all(vc.view, NSTextField.self).contains { $0.stringValue == "Darker mode" })
        XCTAssertEqual(rows(vc.view).map(\.key).prefix(2), ["s:sb", "s:sa"])
    }

    func testOnThePageToo() throws {
        let d = daemon(), page = page(d, width: 1000)
        for m in page.repos.map(\.panel.model) { m.holdLimit = 0.1 }
        page.overview.holdLimit = 0.1
        let mine = try row(page.view, "s:sb"), from = try grip(mine), to = try above(row(page.view, "s:sa"))
        try press(page.view, at: from)
        try drag(page.view, from: from, to: to)
        d.items[Self.api]![0]["title"] = "Export as TSV"
        NotificationCenter.default.post(name: .queueChanged, object: nil as String?)
        page.repos.forEach { $0.panel.model.refresh() }
        settle(page.view, 30)
        XCTAssertTrue(try row(page.view, "s:sb") === mine)
        XCTAssertFalse(all(page.view, NSTextField.self).contains { $0.stringValue == "Export as TSV" })
        try release(page.view, at: to)
        settle(page.view)
        XCTAssertEqual(d.ids, [swapped])
        XCTAssertTrue(all(page.view, NSTextField.self).contains { $0.stringValue == "Export as TSV" })
    }

    /// Another app can take the release.
    func testADragWhoseReleaseNeverComesEnds() throws {
        let d = daemon(), vc = panel(d)
        let from = try grip(row(vc.view, "s:sb"))
        try press(vc.view, at: from)
        try drag(vc.view, from: from, to: above(row(vc.view, "s:sa")))
        QueueDragRow.buttonIsDown = { false }
        let end = Date() + 10
        while vc.model.held, Date() < end { settle(vc.view, 5) }
        XCTAssertFalse(vc.model.held)
        XCTAssertNil(marks(vc.view).picture)
        XCTAssertEqual(d.orders.count, 0)
    }

    // MARK: - The order shown

    func testTheNewOrderShowsAtOnceAndAFailureGoesBack() throws {
        let d = daemon(), vc = panel(d)
        d.holds = true
        d.error = "No queue item qb1"
        try move(vc.view, from: grip(row(vc.view, "s:sb")), to: above(row(vc.view, "s:sa")))
        XCTAssertEqual(rows(vc.view).map(\.key).prefix(2), ["s:sb", "s:sa"])
        // A list read before cortlandd answers doesn't undo it.
        vc.model.refresh()
        settle(vc.view)
        XCTAssertEqual(rows(vc.view).map(\.key).prefix(2), ["s:sb", "s:sa"])
        d.answer()
        settle(vc.view)
        XCTAssertEqual(vc.notice, "No queue item qb1")
        XCTAssertEqual(rows(vc.view).map(\.key).prefix(2), ["s:sa", "s:sb"])
    }

    func testHeldNearTheBottomItScrolls() throws {
        let d = daemon()
        d.items[Self.web]! += (0..<20).map { item("qm\($0)", "More \($0)") }
        let vc = panel(d, height: 400)
        let scroll = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? NSScrollView }.first), clip = scroll.contentView
        let most = try XCTUnwrap(scroll.documentView).frame.height - clip.bounds.height
        XCTAssertGreaterThan(most, 100)
        let from = try grip(row(vc.view, "s:sa")), low = NSPoint(x: from.x, y: 6)
        try press(vc.view, at: from)
        try drag(vc.view, from: from, to: low)
        let end = Date() + 10
        while clip.bounds.minY < most - 1, Date() < end { settle(vc.view, 5) }
        XCTAssertEqual(clip.bounds.minY, most, accuracy: 1)
        let high = NSPoint(x: from.x, y: 394)
        try drag(vc.view, from: low, to: high)
        while clip.bounds.minY > 0, Date() < end { settle(vc.view, 5) }
        XCTAssertEqual(clip.bounds.minY, 0)
        try escape(XCTUnwrap(vc.view.window))
        try release(vc.view, at: high)
    }

    // MARK: - 6. VoiceOver

    func testMoveUpAndMoveDownSendTheSame() throws {
        for wide in [false, true] {
            let d = daemon(), vc = panel(d, wide: wide)
            func act(_ key: String, _ name: String) throws -> Bool {
                let all = SidebarPanelFixtures.all(try row(vc.view, key), NSView.self).compactMap { $0.accessibilityCustomActions() }.filter { !$0.isEmpty }
                XCTAssertEqual(all.map { $0.map(\.name) }, [["Move up", "Move down"]])
                let done = try XCTUnwrap(all.first?.first { $0.name == name }?.handler)()
                settle(vc.view)
                return done
            }
            XCTAssertTrue(try act("s:sb", "Move up"))
            XCTAssertEqual(d.ids, [swapped])
            XCTAssertTrue(try act("s:sb", "Move down"))
            XCTAssertEqual(d.ids.last, first)
            XCTAssertTrue(try act("q:qx", "Move down"))
            XCTAssertEqual(d.ids.last, ["qa1", "qa2", "qa3", "qb1", "qb2", "qy", "qyf", "qx", "qz"])
            XCTAssertFalse(try act("s:sa", "Move up"), "it's first")
            XCTAssertFalse(try act("q:qz", "Move down"), "it's last")
            XCTAssertEqual(d.orders.count, 3)
        }
    }
}
