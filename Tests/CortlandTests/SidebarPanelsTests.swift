import Cocoa
import XCTest
@testable import Cortland

/// The sidebar's panels and the icons that open them: the built-in ones, and no others.
@MainActor
final class SidebarPanelsTests: XCTestCase {
    private var folder: URL!
    private var container: SidebarContainerView!
    private var window: NSWindow!

    override func setUp() async throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sidebar-panels-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "hello".write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        container = SidebarContainerView(frame: NSRect(x: 48, y: 0, width: 272, height: 480))
        container.queueModel.send = { [folder] _, done in
            done(["ok": true, "result": ["root": folder!.path, "items": [], "stacks": [], "errors": []] as [String: Any]])
        }
        // Or it asks the Cortland that's running.
        container.queueOverview.send = { _, done in
            done(["ok": true, "result": ["needs_you": 0, "repos": []] as [String: Any]])
        }
        container.updateFileTree(path: folder.path)
    }

    override func tearDown() async throws {
        container.setVisible(false)
        container = nil
        window = nil
        try FileManager.default.removeItem(at: folder)
    }

    /// A window's wiring between the icons and the panels.
    private final class Rail: ActivityBarDelegate {
        let container: SidebarContainerView
        init(_ container: SidebarContainerView) { self.container = container }
        func activityBar(_ activityBar: ActivityBarView, didSelectPanel panel: SidebarPanel) { container.showPanel(panel) }
        func activityBarDidToggleSidebar(_ activityBar: ActivityBarView) { container.toggleVisibility() }
    }

    private func titles() -> [String] { SidebarPanelFixtures.all(container, NSTextField.self).map(\.stringValue) }

    func testEveryPanelOpensHidesAndComesBack() throws {
        let bar = ActivityBarView(frame: NSRect(x: 0, y: 0, width: 48, height: 480)), rail = Rail(container)
        bar.delegate = rail
        let icons = SidebarPanelFixtures.all(bar, NSButton.self)
        XCTAssertEqual(icons.map { $0.toolTip?.components(separatedBy: " ").first }, SidebarPanel.allCases.map(\.rawValue))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView?.addSubview(bar)
        window.contentView?.addSubview(container)
        self.window = window
        let shots = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-sidebar-panels")
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)

        container.setQueueEnabled(true)
        container.setVisible(true)
        // Files shows first, so it's opened last.
        for panel in SidebarPanel.allCases.dropFirst() + [.files] {
            let icon = icons[try XCTUnwrap(SidebarPanel.allCases.firstIndex(of: panel))]
            icon.performClick(nil)
            XCTAssertEqual(container.currentPanel, panel)
            XCTAssertTrue(container.visible)
            XCTAssertTrue(container._instantiatedPanels.contains(panel))
            XCTAssertTrue(titles().contains(panel.rawValue.uppercased()))

            RunLoop.main.run(until: Date() + 0.2)
            let view = try XCTUnwrap(window.contentView)
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: shots.appendingPathComponent("\(panel.rawValue).png"))

            icon.performClick(nil)
            XCTAssertFalse(container.visible, panel.rawValue)
            icon.performClick(nil)
            XCTAssertTrue(container.visible, panel.rawValue)
            XCTAssertEqual(container.currentPanel, panel)
        }
    }

    func testTheQueuePanelRefreshesOnlyWhileItShows() {
        container.setQueueEnabled(true)
        container.setVisible(true)
        container.showPanel(.queue)
        XCTAssertTrue(container.queueModel.active)

        container.showPanel(.search)
        XCTAssertFalse(container.queueModel.active, "another panel shows")
        container.showPanel(.queue)
        XCTAssertTrue(container.queueModel.active)

        container.setVisible(false)
        XCTAssertFalse(container.queueModel.active, "the sidebar is hidden")
        container.setVisible(true)
        XCTAssertTrue(container.queueModel.active)

        container.setQueueEnabled(false)
        XCTAssertFalse(container.queueModel.active, "the queue is off")
        XCTAssertEqual(container.currentPanel, .agents)
    }

    func testPreferencesTabs() throws {
        let preferences = PreferencesWindowController(config: Config())
        defer { preferences.close() }
        let tabs = try XCTUnwrap(preferences.window?.contentViewController as? NSTabViewController)
        XCTAssertEqual(tabs.tabViewItems.map(\.label), ["General", "Terminal", "Editor", "Agents", "Approvals", "Notifications",
                                                        "Remote", "About"])
        // The window's frame draws its toolbar, so the tabs are in the picture.
        let window = try XCTUnwrap(preferences.window)
        window.layoutIfNeeded()
        let frame = try XCTUnwrap(window.contentView?.superview)
        let rep = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.effectiveAppearance.performAsCurrentDrawingAppearance { frame.cacheDisplay(in: frame.bounds, to: rep) }
        let shots = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-sidebar-panels")
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: shots.appendingPathComponent("Preferences.png"))
    }
}
