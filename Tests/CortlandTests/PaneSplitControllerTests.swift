import XCTest
import AppKit
@testable import Cortland

/// Split/close/layout invariants for `PaneSplitController` — the pane tree MCP
/// pane_split/pane_close depend on, previously zero-coverage. The private
/// `panes`/`activePaneIndex`/`paneContainers` are asserted through the public
/// surface (`paneCount`, `activePane`, `activePaneID`) and delegate callbacks.
///
/// Panes are seeded with *editor* view controllers so setup spawns no shells;
/// only `splitPane` itself creates a terminal, and every such pane is shut down
/// in tearDown so no login shell leaks past the test.
@MainActor
final class PaneSplitControllerTests: XCTestCase {
    private var tempDir: URL!
    private var controller: PaneSplitController!
    private var spawnedPanes: [PaneModel] = []

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sk-pane-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        controller = PaneSplitController(config: Config())
        _ = controller.view // force loadView so rootSplitView exists
    }

    override func tearDownWithError() throws {
        for pane in spawnedPanes { pane.shutdown() } // terminate any real shells
        spawnedPanes.removeAll()
        controller = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// A shell-free editor pane backed by a real temp file.
    private func makeEditorPane() -> PaneModel {
        let url = tempDir.appendingPathComponent("f-\(UUID().uuidString).txt")
        try? Data("hello\n".utf8).write(to: url)
        let pane = PaneModel()
        pane.createEditorViewController(for: url)
        return pane
    }

    /// A tab of `count` editor panes, installed via rebuildSplitView.
    @discardableResult
    private func installTab(paneCount count: Int, active: Int = 0) -> TabModel {
        let tab = TabModel()
        tab.panes = (0..<count).map { _ in makeEditorPane() }
        tab.activePaneIndex = active
        controller.rebuildSplitView(for: tab)
        return tab
    }

    /// Split and remember the (terminal) pane so tearDown can kill its shell.
    private func split(_ direction: SplitDirection, targetPaneID: UUID? = nil, focus: Bool = true) -> PaneModel? {
        let pane = controller.splitPane(direction: direction, targetPaneID: targetPaneID, focus: focus)
        if let pane { spawnedPanes.append(pane) }
        return pane
    }

    // MARK: - rebuild

    func testRebuildInstallsAllPanesAndFocusesActive() {
        let tab = installTab(paneCount: 3, active: 1)
        XCTAssertEqual(controller.paneCount, 3)
        XCTAssertEqual(controller.activePaneID, tab.panes[1].id)
        XCTAssertNotNil(controller.activePane)
    }

    // MARK: - split

    func testSplitGrowsCountAndActivatesNewPane() {
        installTab(paneCount: 1)
        let new = split(.horizontal)
        XCTAssertNotNil(new)
        XCTAssertEqual(controller.paneCount, 2)
        XCTAssertEqual(controller.activePaneID, new?.id, "a focused split activates the new pane")
    }

    func testPaneHeadersTakeTheNewThemesColors() throws {
        installTab(paneCount: 1)
        XCTAssertNotNil(split(.horizontal))
        func headers(in view: NSView) -> [PaneHeaderView] {
            view.subviews.flatMap { ($0 as? PaneHeaderView).map { [$0] } ?? headers(in: $0) }
        }
        let header = try XCTUnwrap(headers(in: controller.view).first { !$0.isHidden })
        header.layer?.backgroundColor = NSColor.red.cgColor   // a stale theme's color
        NotificationCenter.default.post(name: .themeDidChange, object: nil)
        XCTAssertEqual(header.layer?.backgroundColor, Theme.shared.palette.mantle.cgColor)
    }

    func testSplitWithFocusFalseKeepsActivePane() {
        let tab = installTab(paneCount: 1)
        let before = tab.panes[0].id
        let new = split(.vertical, focus: false)
        XCTAssertNotNil(new)
        XCTAssertEqual(controller.paneCount, 2)
        XCTAssertEqual(controller.activePaneID, before, "focus:false must not steal activation")
    }

    func testSplitRespectsMaxPanesPerTab() {
        installTab(paneCount: Limits.maxPanesPerTab)
        let overflow = split(.horizontal)
        XCTAssertNil(overflow, "splitting past maxPanesPerTab returns nil")
        XCTAssertEqual(controller.paneCount, Limits.maxPanesPerTab, "no pane added past the cap")
    }

    func testMaxPanesPerTabIsSixteen() {
        XCTAssertEqual(Limits.maxPanesPerTab, 16)
    }

    func testSplitRefusedBelowMinimumPaneSize() {
        func keeps(_ direction: SplitDirection, target: CGSize, parent: CGSize,
                   parentIsVertical: Bool, siblings: Int) -> Bool {
            PaneSplitController.splitKeepsMinimumSize(
                direction: direction, targetSize: target, parentSize: parent,
                parentIsVertical: parentIsVertical, siblingCount: siblings, dividerThickness: 1
            )
        }
        // Left/right joins a side-by-side parent: 3 panes share 361 pt.
        XCTAssertTrue(keeps(.horizontal, target: CGSize(width: 180, height: 400),
                            parent: CGSize(width: 362, height: 400), parentIsVertical: true, siblings: 2))
        XCTAssertFalse(keeps(.horizontal, target: CGSize(width: 180, height: 400),
                             parent: CGSize(width: 350, height: 400), parentIsVertical: true, siblings: 2))
        // Top/bottom nests: the target's height is halved.
        XCTAssertTrue(keeps(.vertical, target: CGSize(width: 400, height: 121),
                            parent: CGSize(width: 400, height: 121), parentIsVertical: true, siblings: 1))
        XCTAssertFalse(keeps(.vertical, target: CGSize(width: 400, height: 110),
                             parent: CGSize(width: 400, height: 110), parentIsVertical: true, siblings: 1))
        // Left/right in a stacked parent nests: the target's width is halved.
        XCTAssertFalse(keeps(.horizontal, target: CGSize(width: 230, height: 400),
                             parent: CGSize(width: 230, height: 800), parentIsVertical: false, siblings: 2))
        // Not laid out yet: allowed, as Linux's canSplitIn.
        XCTAssertTrue(keeps(.horizontal, target: .zero, parent: .zero, parentIsVertical: true, siblings: 1))
    }

    func testSplitWithUnknownTargetReturnsNil() {
        installTab(paneCount: 1)
        let result = split(.horizontal, targetPaneID: UUID())
        XCTAssertNil(result)
        XCTAssertEqual(controller.paneCount, 1, "an unknown target must not spawn a pane")
    }

    // MARK: - close

    func testClosePaneRemovesAndNeverDropsToZero() {
        installTab(paneCount: 2)
        controller.closePane(index: 1)
        XCTAssertEqual(controller.paneCount, 1)
        controller.closePane(index: 0) // guarded: never drops the last pane
        XCTAssertEqual(controller.paneCount, 1)
        XCTAssertNotNil(controller.activePane)
    }

    func testCloseActivePaneReturnsFalseAtSinglePane() {
        installTab(paneCount: 1)
        XCTAssertFalse(controller.closeActivePane())
        XCTAssertEqual(controller.paneCount, 1)

        installTab(paneCount: 2)
        XCTAssertTrue(controller.closeActivePane())
        XCTAssertEqual(controller.paneCount, 1)
    }

    func testCloseKeepsActiveIndexInBounds() {
        let tab = installTab(paneCount: 3)
        let survivor = tab.panes[1].id
        controller.setActivePane(index: 2)
        controller.closePane(index: 2) // closing the last/active pane
        XCTAssertEqual(controller.paneCount, 2)
        XCTAssertNotNil(controller.activePane, "active index must stay in bounds after closing the last pane")
        XCTAssertEqual(controller.activePaneID, survivor)
    }

    func testClosePaneByUnknownIDReturnsFalse() {
        installTab(paneCount: 2)
        XCTAssertFalse(controller.closePane(id: UUID()))
        XCTAssertEqual(controller.paneCount, 2)
    }

    // MARK: - focus

    func testSetActivePaneRejectsOutOfBounds() {
        let tab = installTab(paneCount: 2, active: 0)
        controller.setActivePane(index: 99)
        XCTAssertEqual(controller.activePaneID, tab.panes[0].id, "out-of-bounds index is ignored")
    }

    func testFocusNextAndPreviousWrapAround() {
        let tab = installTab(paneCount: 3)
        controller.setActivePane(index: 2)
        controller.focusNextPane()
        XCTAssertEqual(controller.activePaneID, tab.panes[0].id, "next wraps from last to first")
        controller.focusPreviousPane()
        XCTAssertEqual(controller.activePaneID, tab.panes[2].id, "previous wraps from first to last")
    }

    func testFocusIsNoOpWithSinglePane() {
        let tab = installTab(paneCount: 1)
        controller.focusNextPane()
        controller.focusPreviousPane()
        XCTAssertEqual(controller.activePaneID, tab.panes[0].id)
    }

    // MARK: - restored layout

    private func restoreTab(_ panes: [PaneModel], _ tree: PaneLayout) {
        let tab = TabModel(createInitialPane: false)
        tab.panes = panes
        tab.restoredLayout = tree
        controller.rebuildSplitView(for: tab)
    }

    private func leaf(_ pane: PaneModel) -> PaneLayout { .pane(pane.id.uuidString.lowercased()) }

    private func nested(_ a: PaneModel, _ b: PaneModel, _ c: PaneModel) -> PaneLayout {
        .split(.row, children: [leaf(a), .split(.column, children: [leaf(b), leaf(c)], sizes: [0.25, 0.75])],
               sizes: [0.7, 0.3])
    }

    private func layOut(_ width: CGFloat = 1000, _ height: CGFloat = 800) {
        controller.view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        controller.view.layoutSubtreeIfNeeded()
    }

    /// Runs what the controller left for the main queue.
    private func settle() {
        RunLoop.main.run(until: Date() + 0.05)
        controller.view.layoutSubtreeIfNeeded()
    }

    /// The pane's container in the controller's view, y from the top.
    private func frame(_ pane: PaneModel) throws -> NSRect {
        let container = try XCTUnwrap(pane.view?.superview)
        let frame = container.convert(container.bounds, to: controller.view)
        return NSRect(x: frame.minX, y: controller.view.bounds.height - frame.maxY, width: frame.width, height: frame.height)
    }

    private func assertFrame(_ pane: PaneModel, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
                             line: UInt = #line) throws {
        let actual = try frame(pane)
        for (a, b) in [(actual.minX, x), (actual.minY, y), (actual.width, width), (actual.height, height)] {
            XCTAssertEqual(a, b, accuracy: 2, "\(actual)", line: line)
        }
    }

    /// Same splits, with sizes within half a percent.
    private func assertLayout(_ expected: PaneLayout, line: UInt = #line) {
        func check(_ actual: PaneLayout?, _ expected: PaneLayout) {
            guard case .split(let direction, let children, let sizes)? = actual,
                  case .split(let wanted, let wantedChildren, let wantedSizes) = expected,
                  children.count == wantedChildren.count else {
                return XCTAssertEqual(actual, expected, line: line)
            }
            XCTAssertEqual(direction, wanted, line: line)
            for (a, b) in zip(sizes, wantedSizes) { XCTAssertEqual(a, b, accuracy: 0.005, line: line) }
            for (a, b) in zip(children, wantedChildren) { check(a, b) }
        }
        check(controller.layout, expected)
    }

    private func splitView(holding pane: PaneModel) throws -> NSSplitView {
        try XCTUnwrap(pane.view?.superview?.superview as? NSSplitView)
    }

    func testRestoredLayoutInASizedView() throws {
        let (a, b, c) = (makeEditorPane(), makeEditorPane(), makeEditorPane())
        layOut()
        // The tab's order isn't the tree's.
        restoreTab([c, a, b], nested(a, b, c))
        settle()
        try assertFrame(a, 0, 0, 699, 800)
        try assertFrame(b, 700, 0, 300, 200)
        try assertFrame(c, 700, 201, 300, 599)
        assertLayout(nested(a, b, c))
        controller.setActivePane(index: 0)
        XCTAssertEqual(controller.activePaneID, c.id)
    }

    func testRestoredLayoutWaitsForASize() throws {
        let (a, b, c) = (makeEditorPane(), makeEditorPane(), makeEditorPane())
        restoreTab([a, b, c], nested(a, b, c))
        XCTAssertEqual(controller.layout, nested(a, b, c))
        settle()
        XCTAssertEqual(controller.layout, nested(a, b, c), "still none")
        layOut()
        // In that very layout, so nothing jumps.
        try assertFrame(a, 0, 0, 699, 800)
        try assertFrame(b, 700, 0, 300, 200)
        try assertFrame(c, 700, 201, 300, 599)
        settle()
        try assertFrame(a, 0, 0, 699, 800)
        try assertFrame(b, 700, 0, 300, 200)
        assertLayout(nested(a, b, c))
    }

    func testRestoredLayoutStackedAtTheTop() throws {
        let (a, b, c) = (makeEditorPane(), makeEditorPane(), makeEditorPane())
        let tree = PaneLayout.split(.column, children: [
            .split(.row, children: [leaf(a), leaf(b)], sizes: [0.2, 0.8]), leaf(c)
        ], sizes: [0.6, 0.4])
        restoreTab([a, b, c], tree)
        XCTAssertEqual(controller.layout, tree)
        layOut()
        settle()
        try assertFrame(a, 0, 0, 200, 479)
        try assertFrame(b, 201, 0, 799, 479)
        try assertFrame(c, 0, 480, 1000, 320)
        assertLayout(tree)
    }

    func testRestoredSizesOfManyPanes() throws {
        let panes = (0..<4).map { _ in makeEditorPane() }
        for sizes in [[0.61, 0.13, 0.13, 0.13], [0.13, 0.13, 0.13, 0.61]] {
            controller = PaneSplitController(config: Config())
            _ = controller.view
            let tree = PaneLayout.split(.row, children: panes.map(leaf), sizes: sizes)
            restoreTab(panes, tree)
            layOut()
            settle()
            assertLayout(tree)
        }
    }

    func testRestoredSizesAreAppliedOnce() throws {
        let (a, b, c) = (makeEditorPane(), makeEditorPane(), makeEditorPane())
        restoreTab([a, b, c], nested(a, b, c))
        layOut()
        settle()
        try splitView(holding: a).setPosition(400, ofDividerAt: 0)
        try splitView(holding: b).setPosition(500, ofDividerAt: 0)
        controller.view.needsLayout = true
        settle()
        try assertFrame(a, 0, 0, 400, 800)
        try assertFrame(b, 401, 0, 599, 500)
        // Shown again, as by a tab switch.
        let parent = NSView(frame: controller.view.frame)
        parent.addSubview(controller.view)
        parent.layoutSubtreeIfNeeded()
        controller.view.removeFromSuperview()
        parent.addSubview(controller.view)
        parent.layoutSubtreeIfNeeded()
        settle()
        try assertFrame(a, 0, 0, 400, 800)
        try assertFrame(b, 401, 0, 599, 500)
    }

    func testRestoredLayoutTakesTheTabsPanes() throws {
        let (a, b, c, new) = (makeEditorPane(), makeEditorPane(), makeEditorPane(), makeEditorPane())
        restoreTab([a, b, new], nested(a, b, c))
        let tree = PaneLayout.split(.row, children: [leaf(a), leaf(b), leaf(new)], sizes: PaneLayout.evenSizes(3))
        XCTAssertEqual(controller.layout, tree)
        layOut()
        settle()
        assertLayout(tree)
        XCTAssertEqual(controller.paneCount, 3)
    }

    func testRestoredSizesKeepTheMinimum() throws {
        let (a, b, c) = (makeEditorPane(), makeEditorPane(), makeEditorPane())
        restoreTab([a, b, c], .split(.row, children: [leaf(a), leaf(b), leaf(c)], sizes: [0.48, 0.02, 0.5]))
        layOut(600)
        settle()
        XCTAssertGreaterThanOrEqual(try frame(b).width, 99)
        XCTAssertGreaterThanOrEqual(try frame(a).width, 200)
        XCTAssertGreaterThanOrEqual(try frame(c).width, 200)
        XCTAssertEqual(SplitLayoutManager.lengths([0.5, 0.02, 0.48], total: 150, minimum: 100), [50, 50, 50])
        XCTAssertEqual(SplitLayoutManager.lengths([1, 0], total: 500, minimum: 100), [400, 100])
    }

    func testChangesBeforeTheFirstSizeHold() throws {
        let (a, b, c, d) = (makeEditorPane(), makeEditorPane(), makeEditorPane(), makeEditorPane())
        // A close scales the others up, or unwraps the split.
        restoreTab([a, b, c, d], .split(.row, children: [
            leaf(a), .split(.column, children: [leaf(b), leaf(c)], sizes: [0.25, 0.75]), leaf(d)
        ], sizes: [0.5, 0.3, 0.2]))
        XCTAssertTrue(controller.closePane(id: b.id))
        XCTAssertTrue(controller.closePane(id: a.id))
        let closed = PaneLayout.split(.row, children: [leaf(c), leaf(d)], sizes: [0.6, 0.4])
        assertLayout(closed)
        // An added pane evens the root, as it does later.
        controller.addPane(a)
        // A split evens the split it adds to.
        let new = try XCTUnwrap(split(.vertical, targetPaneID: d.id))
        let tree = PaneLayout.split(.row, children: [
            leaf(c), .split(.column, children: [leaf(d), leaf(new)], sizes: [0.5, 0.5]), leaf(a)
        ], sizes: PaneLayout.evenSizes(3))
        assertLayout(tree)
        layOut()
        settle()
        assertLayout(tree)
    }

    // MARK: - delegate

    func testDelegateReceivesAddActivateAndCloseCallbacks() {
        let recorder = RecordingDelegate()
        controller.delegate = recorder
        installTab(paneCount: 1)

        _ = split(.horizontal)
        XCTAssertEqual(recorder.added, 1, "split fires didAddPane")
        XCTAssertGreaterThanOrEqual(recorder.activated, 1, "focused split fires didActivatePane")

        controller.closePane(index: 1)
        XCTAssertEqual(recorder.closed, 1, "close fires didClosePane")
    }
}

private final class RecordingDelegate: PaneSplitControllerDelegate {
    var added = 0
    var activated = 0
    var closed = 0
    func paneSplitController(_ controller: PaneSplitController, didAddPane pane: PaneModel, at index: Int) { added += 1 }
    func paneSplitController(_ controller: PaneSplitController, didActivatePane pane: PaneModel, at index: Int) { activated += 1 }
    func paneSplitController(_ controller: PaneSplitController, didClosePane pane: PaneModel, at index: Int) { closed += 1 }
}
