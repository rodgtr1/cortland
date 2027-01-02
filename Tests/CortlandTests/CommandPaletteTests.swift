import XCTest
@testable import Cortland
@testable import CortlandCore

/// The command palette's entries, and what the sandboxed ones and Save File do in a window.
@MainActor
final class CommandPaletteTests: XCTestCase {
    private var fixture: SandboxFixture!
    private var tabHost: WindowTabs!
    private var controller: MainWindowController!

    override func setUp() async throws {
        fixture = try SandboxFixture()
        DaemonPty.launcher = nil
    }

    override func tearDown() async throws {
        RemoteWindow.current = nil
        controller?.tabController.tabs.flatMap(\.panes).forEach { $0.shutdown() }
        controller = nil
        tabHost = nil
        fixture.remove()
    }

    private final class WindowTabs: TabHost {
        let tabContentView = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        var tabConfig = Config()
        func reloadTabBar() {}
        func syncSidebarToActiveTab() {}
        func refreshAgentsBadge() {}
        func updateSidebarDirectory(_ path: String) {}
        func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool { true }
    }

    /// Kept, as the window does: its entries hold it weakly.
    private var registry: PaletteCommandRegistry!

    private func actions(_ host: PaletteCommandHost) -> [PaletteAction] {
        registry = PaletteCommandRegistry(host: host)
        return registry.paletteActions()
    }

    private func goRemote() {
        RemoteWindow.current = RemoteWindow(host: RemoteHost(name: "box", host: "alice@box"))
    }

    /// The real window's controller, without its window, over tabs of its own.
    /// Its one tab runs a command in the workspace.
    private func openWindow(sandboxEnabled: Bool = false, _ sandbox: PaneSandboxChoice = PaneSandboxChoice(sandboxed: false)) throws {
        controller?.tabController.tabs.flatMap(\.panes).forEach { $0.shutdown() }
        tabHost = WindowTabs()
        var settings = SandboxConfig()
        settings.enabled = sandboxEnabled
        tabHost.tabConfig.sandbox = settings
        controller = MainWindowController(window: nil)
        controller.config = tabHost.tabConfig
        controller.tabBarView = TabBarView()
        controller.tabController = TabController(host: tabHost)
        controller.tabController.createNewTab(workingDirectory: fixture.workspace, command: ["/bin/sleep", "60"], sandbox: sandbox)
        _ = try self.sandbox(of: XCTUnwrap(activePane))
    }

    private var activePane: PaneModel? { controller.tabController.currentSplitController?.activePane }

    private func sandbox(of pane: PaneModel) throws -> PaneLaunch.SandboxState? {
        tabHost.tabContentView.layoutSubtreeIfNeeded()
        let terminal = try XCTUnwrap(pane.terminalViewController)
        terminal.loadViewIfNeeded()
        terminal.view.layoutSubtreeIfNeeded()
        return terminal.sandbox
    }

    private func choose(_ title: String) throws {
        try XCTUnwrap(actions(controller).first { $0.title == title }, title).handler()
    }

    // MARK: - The list

    func testTheEntriesTitlesPlacesAndShortcuts() throws {
        let host = PaletteHost()
        host.canSaveFile = true
        let all = actions(host)
        let titles = all.map(\.title)
        XCTAssertEqual(Set(titles).count, titles.count, "no title twice")

        let runs: [[(String, String?, String)]] = [
            [("Split Pane Vertically", "⇧⌘D", "rectangle.split.1x2"),
             ("New Sandboxed Pane", nil, "rectangle.split.2x1"),
             ("New Sandboxed Tab", nil, "plus.rectangle"),
             ("Close Pane", "⇧⌘W", "xmark.rectangle"),
             ("Find in Terminal", "⌘F", "magnifyingglass")],
            [("Recall Session", "⌃⇧S", "clock.arrow.circlepath"),
             ("Go to Agent Needing You", "⇧⌘J", "bell"),
             ("Toggle Sidebar", "⌘B", "sidebar.left")],
            [("Show Search Panel", "⇧⌘F", "magnifyingglass.circle"),
             ("Show Agents Panel", "⇧⌘A", "sparkles"),
             ("Refresh File Tree", "Re-read the files panel from disk", "arrow.clockwise")],
            [("Save File", "⌘S", "square.and.arrow.down"),
             ("Format Document", "⇧⌥F", "text.alignleft")]
        ]
        for run in runs {
            let start = try XCTUnwrap(titles.firstIndex(of: run[0].0), run[0].0)
            let found = all[start...].prefix(run.count)
            XCTAssertEqual(found.map(\.title), run.map(\.0))
            XCTAssertEqual(found.map(\.subtitle), run.map(\.1))
            XCTAssertEqual(found.map(\.symbolName), run.map(\.2))
            for action in found {
                XCTAssertNotNil(NSImage(systemSymbolName: action.symbolName, accessibilityDescription: nil), action.symbolName)
            }
        }
        XCTAssertFalse(titles.contains { $0.contains("Offline") }, "in the tab menu only")

        for title in ["New Sandboxed Pane", "New Sandboxed Tab", "Close Pane", "Go to Agent Needing You", "Show Agents Panel", "Save File"] {
            all.first { $0.title == title }?.handler()
        }
        XCTAssertEqual(host.did, ["sandboxed split", "sandboxed tab", "close pane", "attention", "show agents", "save"])
    }

    func testARemoteWindowHasThoseThatWorkThere() {
        goRemote()
        let host = PaletteHost()
        host.canSaveFile = true
        let titles = actions(host).map(\.title)
        XCTAssertEqual(Set(titles).count, titles.count, "no title twice")
        for title in ["Close Pane", "Go to Agent Needing You", "Show Agents Panel"] {
            XCTAssertTrue(titles.contains(title), title)
        }
        for title in ["New Sandboxed Pane", "New Sandboxed Tab", "Save File", "Show Files Panel"] {
            XCTAssertFalse(titles.contains(title), title)
        }
    }

    // MARK: - Sandboxed panes

    func testTheSandboxEntriesOpenSandboxedPanesWithTheSandboxOnOrOff() throws {
        for enabled in [true, false] {
            try openWindow(sandboxEnabled: enabled)
            XCTAssertEqual(controller.tabBarOffersSandbox, enabled)
            let first = try XCTUnwrap(activePane)
            XCTAssertNil(try sandbox(of: first))

            try choose("New Sandboxed Pane")
            XCTAssertEqual(controller.tabController.tabs.count, 1)
            let panes = try XCTUnwrap(controller.tabController.activeTab?.panes)
            XCTAssertEqual(panes.count, 2)
            let split = try XCTUnwrap(sandbox(of: XCTUnwrap(panes.first { $0 !== first })))
            XCTAssertTrue(split.allowNetwork)

            try choose("New Sandboxed Tab")
            XCTAssertEqual(controller.tabController.tabs.count, 2)
            XCTAssertNotNil(try sandbox(of: XCTUnwrap(activePane)))
        }
    }

    func testFromASandboxedOfflinePaneWhatOpensIsOfflineToo() throws {
        for title in ["New Sandboxed Tab", "New Sandboxed Pane"] {
            try openWindow(PaneSandboxChoice(sandboxed: true, allowNetwork: false))
            let source = try XCTUnwrap(activePane)
            let limits = try XCTUnwrap(sandbox(of: source))
            XCTAssertFalse(limits.allowNetwork)

            try choose(title)
            let all = controller.tabController.tabs.flatMap(\.panes)
            XCTAssertEqual(all.count, 2, title)
            let opened = try XCTUnwrap(sandbox(of: XCTUnwrap(all.first { $0 !== source })), title)
            XCTAssertFalse(opened.allowNetwork, title)
            XCTAssertEqual(opened.workspace, limits.workspace, title)
        }
    }

    // MARK: - Save File

    func testSaveFileIsThereOnlyWithAnEditorPaneToSave() throws {
        try openWindow()
        func offered() -> Bool { actions(controller).contains { $0.title == "Save File" } }
        XCTAssertFalse(offered(), "a terminal")

        let file = URL(fileURLWithPath: fixture.home + "/open.txt")
        try fixture.write("x\n", to: file.path)
        let editor = PaneModel()
        editor.createEditorViewController(for: file)
        let split = try XCTUnwrap(controller.tabController.currentSplitController)
        XCTAssertNotNil(split.splitPane(direction: .horizontal, pane: editor))
        XCTAssertTrue(activePane === editor)
        XCTAssertTrue(offered())

        editor.editorViewController?._textView?.insertText("new ", replacementRange: NSRange(location: 0, length: 0))
        try choose("Save File")
        XCTAssertEqual(fixture.read(file.path), "new x\n")

        split.focusNextPane()
        XCTAssertFalse(activePane === editor)
        XCTAssertFalse(offered(), "the editor is beside the pane in use")
    }
}
