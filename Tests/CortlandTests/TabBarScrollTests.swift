import XCTest
import AppKit
@testable import Cortland

/// The tab strip when there are more tabs than fit: it scrolls, shows the
/// active tab, and clicks and drags work on what's under the pointer.
@MainActor
final class TabBarScrollTests: XCTestCase {
    /// Keeps the tabs as the app does, and tells the bar of each change.
    private final class Host: TabBarDelegate {
        var tabs: [TabModel] = []
        var active = 0
        var closed: [Int] = []
        var moves: [[Int]] = []
        let bar: TabBarView

        init(_ bar: TabBarView) { self.bar = bar }

        func update() { bar.updateTabs(tabs, activeIndex: active) }

        func tabBar(_ tabBar: TabBarView, didSelectTab index: Int) { active = index; update() }
        func tabBar(_ tabBar: TabBarView, didCloseTab index: Int) { closed.append(index) }
        func tabBar(_ tabBar: TabBarView, didMoveTab fromIndex: Int, to toIndex: Int) {
            moves.append([fromIndex, toIndex])
            let shown = tabs[active]
            tabs.insert(tabs.remove(at: fromIndex), at: toIndex)
            active = tabs.firstIndex { $0 === shown }!
            update()
        }
        func tabBar(_ tabBar: TabBarView, didRenameTab index: Int, to title: String?) {}
        func tabBar(_ tabBar: TabBarView, didRequestFreshSessionForTab index: Int) {}
        func tabBar(_ tabBar: TabBarView, didRequestRenamePaneForTab index: Int) {}
        var tabBarOffersSandbox: Bool { false }
        func tabBar(_ tabBar: TabBarView, didRequest sandboxed: SandboxedOpen, forTab index: Int) {}
    }

    private var windows: [NSWindow] = []

    override func tearDown() {
        windows.forEach { $0.close() }
        windows = []
        super.tearDown()
    }

    private func strip(_ count: Int, active: Int = 0, width: CGFloat = 1400) -> Host {
        _ = NSApplication.shared
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: width, height: 36))
        let window = NSWindow(contentRect: bar.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = bar
        windows.append(window)
        let host = Host(bar)
        bar.delegate = host
        host.tabs = (1...count).map { tab("tab \($0)") }
        host.active = active
        host.update()
        bar.layoutSubtreeIfNeeded()
        return host
    }

    private func tab(_ title: String) -> TabModel {
        let tab = TabModel()
        tab.title = title
        return tab
    }

    private func resize(_ host: Host, to width: CGFloat) {
        host.bar.window?.setContentSize(NSSize(width: width, height: 36))
        host.bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bar.bounds.width, width)
    }

    // MARK: - What's in the strip

    /// The tabs' buttons and their ×, in the order of the tabs.
    private func buttons(_ host: Host) -> [NSButton] {
        SidebarPanelFixtures.all(host.bar, NSButton.self).filter { $0.title != "×" }.sorted { $0.tag < $1.tag }
    }

    private func closeButton(_ host: Host, _ index: Int) -> NSButton? {
        SidebarPanelFixtures.all(host.bar, NSButton.self).first { $0.title == "×" && $0.tag == index }
    }

    private func frame(_ host: Host, _ index: Int) -> NSRect {
        let button = buttons(host)[index]
        return button.convert(button.bounds, to: host.bar)
    }

    private func isWhole(_ host: Host, _ index: Int) -> Bool {
        let frame = frame(host, index)
        return frame.minX >= -0.5 && frame.maxX <= host.bar.bounds.width + 0.5
    }

    /// Whether the strip's left and right sides fade.
    private func fades(_ host: Host) -> [Bool] {
        let shown = host.bar.subviews.filter { $0.identifier?.rawValue == "tabStripFade" && !$0.isHidden }
        for fade in shown { XCTAssertEqual(fade.frame.width, 24) }
        return [shown.contains { $0.frame.minX == 0 }, shown.contains { $0.frame.maxX == host.bar.bounds.width }]
    }

    // MARK: - The mouse

    private func hit(_ host: Host, _ point: NSPoint) throws -> NSView {
        let root = try XCTUnwrap(host.bar.superview)
        return try XCTUnwrap(host.bar.hitTest(host.bar.convert(point, to: root)), "\(point)")
    }

    private func mouse(_ host: Host, _ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: host.bar.convert(point, to: nil), modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.bar.window?.windowNumber ?? 0,
                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func click(_ host: Host, _ point: NSPoint) throws {
        let up = try mouse(host, .leftMouseUp, point), down = try mouse(host, .leftMouseDown, point)
        let target = try hit(host, point)
        NSApp.postEvent(up, atStart: false)
        target.mouseDown(with: down)
    }

    /// Presses at the first point, goes through the others, and lets go after
    /// holding at the last for `hold` seconds. `during` runs while it's held.
    private func drag(_ host: Host, _ points: [NSPoint], hold: TimeInterval = 0, during: @escaping @MainActor () -> Void = {}) throws {
        let down = try mouse(host, .leftMouseDown, points[0]), up = try mouse(host, .leftMouseUp, points.last!)
        for point in points.dropFirst() { NSApp.postEvent(try mouse(host, .leftMouseDragged, point), atStart: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + hold / 2) { MainActor.assumeIsolated { during() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { MainActor.assumeIsolated { NSApp.postEvent(up, atStart: false) } }
        try hit(host, points[0]).mouseDown(with: down)
    }

    /// Two fingers on a trackpad, in points: below zero goes on to later tabs.
    private func wheel(_ host: Host, x: Int32 = 0, y: Int32 = 0) throws {
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
        try hit(host, NSPoint(x: 700, y: 16)).scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
    }

    private func middle(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }

    // MARK: - 1. Scrolling

    func testEveryTabCanBeScrolledToAndClicked() throws {
        let host = strip(20)
        for index in 0..<20 {
            try wheel(host, y: 5000)
            XCTAssertEqual(frame(host, 0).minX, 0, "it stops at the first tab")
            var turns = 0
            while !isWhole(host, index), turns < 100 {
                try wheel(host, y: -50)
                turns += 1
            }
            XCTAssertTrue(isWhole(host, index), "tab \(index)")
            let close = try XCTUnwrap(closeButton(host, index))
            XCTAssertTrue(try hit(host, middle(close.convert(close.bounds, to: host.bar))) === close)
            XCTAssertTrue(buttons(host)[index].toolTip?.hasPrefix("tab \(index + 1)") == true)
            try click(host, middle(frame(host, index)))
            XCTAssertEqual(host.active, index)
        }
        try wheel(host, x: -5000)
        XCTAssertEqual(frame(host, 19).maxX, 1400, accuracy: 0.5, "it stops at the last tab")
        try wheel(host, x: 100)
        XCTAssertEqual(frame(host, 19).maxX, 1500, accuracy: 0.5, "a horizontal wheel scrolls too")
        XCTAssertEqual(frame(host, 5).width, 120)
        // Nothing of a tab shows or takes a click outside the strip.
        XCTAssertTrue(host.bar.clipsToBounds)
        XCTAssertNil(host.bar.hitTest(NSPoint(x: 1450, y: 16)))
        XCTAssertNil(host.bar.hitTest(NSPoint(x: -10, y: 16)))
    }

    func testTheRightClickMenuIsForTheTabUnderThePointer() throws {
        final class Bar: TabBarView {
            var asked: [Int] = []
            // Empty, so nothing opens.
            override func menu(forTab index: Int) -> NSMenu { asked.append(index); return NSMenu() }
        }
        let bar = Bar(frame: NSRect(x: 0, y: 0, width: 1400, height: 36))
        bar.updateTabs((1...20).map { tab("tab \($0)") }, activeIndex: 19)
        let host = Host(bar)
        let window = NSWindow(contentRect: bar.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = bar
        windows.append(window)
        bar.rightMouseDown(with: try mouse(host, .rightMouseDown, middle(frame(host, 17))))
        XCTAssertEqual(bar.asked, [17])
    }

    func testAWheelDoesNothingWhenTheTabsFit() throws {
        for count in [1, 5, 11] {
            let host = strip(count)
            let before = buttons(host).map(\.frame)
            try wheel(host, y: -300)
            try wheel(host, x: -300)
            XCTAssertEqual(buttons(host).map(\.frame), before)
            XCTAssertEqual(before[0].minX, 0)
            XCTAssertEqual(before[0].width, min(200, 1400 / CGFloat(count)), accuracy: 0.01)
            XCTAssertEqual(fades(host), [false, false])
        }
    }

    // MARK: - 2. The active tab

    func testTheActiveTabIsShownWhole() throws {
        let host = strip(20)
        host.active = 19
        host.update()
        XCTAssertTrue(isWhole(host, 19))
        // One already in view moves nothing.
        let before = frame(host, 0)
        host.active = 15
        host.update()
        XCTAssertEqual(frame(host, 0), before)
        host.active = 0
        host.update()
        XCTAssertTrue(isWhole(host, 0))

        // A tab opened past the edge, and the one shown once it closes.
        host.tabs.append(tab("new"))
        host.active = 20
        host.update()
        XCTAssertTrue(isWhole(host, 20))
        host.tabs.removeLast()
        host.active = 2
        host.update()
        XCTAssertTrue(isWhole(host, 2))
        // In the middle, neither of its ends is under a fade.
        host.active = 14
        host.update()
        XCTAssertEqual(fades(host), [true, true])
        XCTAssertEqual(frame(host, 14).maxX, 1400 - 24, accuracy: 0.5)
    }

    func testTheActiveTabIsShownOnceTheStripHasAWidth() {
        let host = strip(20, active: 12, width: 0)
        resize(host, to: 1400)
        XCTAssertTrue(isWhole(host, 12))
        // And as the window narrows, as it was in view.
        resize(host, to: 700)
        XCTAssertTrue(isWhole(host, 12))
    }

    // MARK: - 3. Scrolled away

    func testOtherUpdatesLeaveAScrolledStripWhereItIs() throws {
        let host = strip(20)
        try wheel(host, y: -600)
        let before = buttons(host)
        let frames = before.map(\.frame)
        XCTAssertEqual(frame(host, 0).minX, -600)
        host.tabs[0].title = "another title"
        host.update()
        host.tabs[0].agentState = .working
        host.update()
        host.tabs[7].agentState = .done
        host.update()
        host.bar.needsLayout = true
        host.bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(buttons(host).map(\.frame), frames)
        XCTAssertTrue(zip(buttons(host), before).allSatisfy { $0 === $1 }, "the same buttons")
        XCTAssertTrue(buttons(host)[0].attributedTitle.string.contains("another title"))
        host.tabs[0].agentState = .idle
        // Nor does a narrower window bring back a tab scrolled away from.
        resize(host, to: 1300)
        XCTAssertEqual(frame(host, 0).minX, -600)
    }

    // MARK: - 4. No empty space

    func testClosingTabsOrWideningLeavesNoEmptySpace() throws {
        var host = strip(20, active: 10)
        try wheel(host, y: -5000)
        for count in stride(from: 19, through: 12, by: -1) {
            host.tabs.removeLast()
            host.update()
            XCTAssertEqual(frame(host, count - 1).maxX, 1400, accuracy: 0.5, "\(count) tabs")
        }
        host.tabs.removeLast()
        host.update()
        XCTAssertEqual(frame(host, 0).minX, 0, "they all fit")

        host = strip(20, active: 19)
        for width in [1500, 1900, 2400] as [CGFloat] {
            resize(host, to: width)
            XCTAssertEqual(frame(host, 19).maxX, width, accuracy: 0.5)
        }
        resize(host, to: 2500)
        XCTAssertEqual(frame(host, 0).minX, 0, "they all fit")
    }

    // MARK: - 5. Dragging

    func testADragInAScrolledStripLandsWhereItsLetGo() throws {
        let host = strip(20, active: 19)
        let moved = host.tabs[12], from = middle(frame(host, 12)), to = middle(frame(host, 15))
        try drag(host, [from, NSPoint(x: from.x + 40, y: 16), to])
        XCTAssertEqual(host.moves, [[12, 15]])
        XCTAssertTrue(host.tabs[15] === moved)
        XCTAssertEqual(frame(host, 19).maxX, 1400, accuracy: 0.5, "the strip stays")
        XCTAssertEqual(frame(host, 15).midX, to.x, accuracy: 0.5)
        // Each × is still over its tab.
        for index in 10..<20 {
            let close = try XCTUnwrap(closeButton(host, index))
            XCTAssertTrue(try hit(host, middle(close.frame)) === close, "× \(index)")
        }
    }

    func testADragHeldAtTheEdgeGoesFromOneEndToTheOther() throws {
        let host = strip(20)
        let moved = host.tabs[0]
        var edges: [Bool] = []
        try drag(host, [middle(frame(host, 0)), NSPoint(x: 700, y: 16), NSPoint(x: 1390, y: 16)], hold: 2) {
            // An agent's update doesn't stop it.
            host.tabs[4].title = "busy"
            host.update()
            edges = self.fades(host)
        }
        XCTAssertEqual(edges[0], true, "it has scrolled")
        XCTAssertEqual(host.moves, [[0, 19]])
        XCTAssertTrue(host.tabs[19] === moved)
        XCTAssertEqual(host.active, 19)
        XCTAssertTrue(isWhole(host, 19))

        try drag(host, [middle(frame(host, 19)), NSPoint(x: 700, y: 16), NSPoint(x: 10, y: 16)], hold: 2)
        XCTAssertEqual(host.moves.last, [19, 0])
        XCTAssertTrue(host.tabs[0] === moved)
        XCTAssertTrue(isWhole(host, 0))
    }

    func testADragHeldAwayFromTheEdgeDoesNotScroll() throws {
        let host = strip(20)
        try drag(host, [middle(frame(host, 2)), NSPoint(x: 700, y: 16), NSPoint(x: 1370, y: 16)], hold: 0.3)
        XCTAssertEqual(frame(host, 0).minX, 0)
        XCTAssertEqual(host.moves, [[2, 11]])
        // Nor at an edge with nothing beyond it.
        try drag(host, [middle(frame(host, 2)), NSPoint(x: 5, y: 16)], hold: 0.3)
        XCTAssertEqual(frame(host, 0).minX, 0)
        XCTAssertEqual(host.moves.last, [2, 0])
    }

    // MARK: - 6. The fades

    func testOnlyASideWithTabsBeyondItFades() throws {
        let host = strip(20)
        XCTAssertEqual(fades(host), [false, true])
        try wheel(host, y: -500)
        XCTAssertEqual(fades(host), [true, true])
        // They take no clicks: what's under them does.
        for x in [10, 1390] as [CGFloat] {
            let under = try XCTUnwrap(buttons(host).first { $0.frame.contains(NSPoint(x: x, y: 16)) })
            let hit = try hit(host, NSPoint(x: x, y: 16)) as? NSButton
            XCTAssertEqual(hit?.tag, under.tag)
        }
        try snapshot(host, "20-tabs-middle")
        try wheel(host, y: -5000)
        XCTAssertEqual(fades(host), [true, false])
        resize(host, to: 2500)
        XCTAssertEqual(fades(host), [false, false])
    }

    private func snapshot(_ host: Host, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-tab-strip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rep = try XCTUnwrap(host.bar.bitmapImageRepForCachingDisplay(in: host.bar.bounds))
        host.bar.effectiveAppearance.performAsCurrentDrawingAppearance { host.bar.cacheDisplay(in: host.bar.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name).png"))
    }
}
