import XCTest
@testable import Cortland

/// The file tree must follow the disk: a file an agent or a sync job creates
/// shows up without the user touching anything. Drives the real controller
/// and its FSEvents stream against a temp folder.
@MainActor
final class FileTreeLiveRefreshTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("filetree-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot.appendingPathComponent("notes"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: tempRoot.appendingPathComponent("README.md").path, contents: Data("x".utf8))
        FileManager.default.createFile(atPath: tempRoot.appendingPathComponent("notes/a.md").path, contents: Data("x".utf8))
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    private func pump(until condition: () -> Bool, timeout: TimeInterval = 6) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    private func outlineView(in controller: FileTreeViewController) -> NSOutlineView? {
        func find(_ view: NSView) -> NSOutlineView? {
            if let outline = view as? NSOutlineView { return outline }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        return find(controller.view)
    }

    private func rowNames(_ outline: NSOutlineView) -> [String] {
        (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? FileTreeNode)?.name }
    }

    private func loadedTree(for path: String) -> (FileTreeViewController, NSOutlineView, FileTreeNode)? {
        let controller = FileTreeViewController()
        controller.loadFileTree(for: path)
        _ = controller.view
        guard let outline = outlineView(in: controller) else { XCTFail("no outline"); return nil }
        pump(until: { outline.numberOfRows > 0 })
        guard let root = outline.item(atRow: 0) as? FileTreeNode else { XCTFail("no root"); return nil }
        outline.expandItem(root)
        pump(until: { root.isLoaded && outline.isItemExpanded(root) })
        return (controller, outline, root)
    }

    func testNewFileAtRootAppearsOnItsOwn() throws {
        guard let (controller, outline, _) = loadedTree(for: tempRoot.path) else { return }
        withExtendedLifetime(controller) {
            XCTAssertEqual(rowNames(outline).filter { $0 != tempRoot.lastPathComponent }, ["notes", "README.md"])

            FileManager.default.createFile(atPath: tempRoot.appendingPathComponent("new.md").path, contents: Data("y".utf8))
            pump(until: { rowNames(outline).contains("new.md") })
            XCTAssertTrue(rowNames(outline).contains("new.md"), "rows: \(rowNames(outline))")
        }
    }

    func testNewFileInExpandedFolderAppearsOnItsOwn() throws {
        guard let (controller, outline, root) = loadedTree(for: tempRoot.path) else { return }
        withExtendedLifetime(controller) {
            guard let notes = root.children.first(where: { $0.name == "notes" }) else { XCTFail("no notes"); return }
            outline.expandItem(notes)
            pump(until: { notes.isLoaded && outline.isItemExpanded(notes) })
            XCTAssertTrue(rowNames(outline).contains("a.md"))

            FileManager.default.createFile(atPath: tempRoot.appendingPathComponent("notes/b.md").path, contents: Data("y".utf8))
            pump(until: { rowNames(outline).contains("b.md") })
            XCTAssertTrue(rowNames(outline).contains("b.md"), "rows: \(rowNames(outline))")
            XCTAssertTrue(outline.isItemExpanded(outline.item(atRow: outline.row(forItem: notes) >= 0 ? outline.row(forItem: notes) : 0)!), "notes collapsed on refresh")
        }
    }

    func testFileCreatedWhileAnotherRootWasShownAppearsOnReturn() throws {
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("filetree-other-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other) }

        guard let (controller, outline, _) = loadedTree(for: tempRoot.path) else { return }
        withExtendedLifetime(controller) {
            controller.loadFileTree(for: other.path)
            pump(until: { (outline.item(atRow: 0) as? FileTreeNode)?.name == other.lastPathComponent })

            FileManager.default.createFile(atPath: tempRoot.appendingPathComponent("later.md").path, contents: Data("y".utf8))
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))

            controller.loadFileTree(for: tempRoot.path)
            pump(until: { rowNames(outline).contains("later.md") })
            XCTAssertTrue(rowNames(outline).contains("later.md"), "rows: \(rowNames(outline))")
        }
    }
}

extension FileTreeLiveRefreshTests {
    /// Re-expanding a folder re-reads it: the rescan lands within a few
    /// milliseconds, well ahead of the watcher's 0.75s leading-edge refresh,
    /// so a row appearing inside the window below is the expand's doing.
    func testReexpandingALoadedFolderRescansIt() throws {
        guard let (controller, outline, root) = loadedTree(for: tempRoot.path) else { return }
        withExtendedLifetime(controller) {
            guard let notes = root.children.first(where: { $0.name == "notes" }) else { XCTFail("no notes"); return }
            outline.expandItem(notes)
            pump(until: { notes.isLoaded && outline.isItemExpanded(notes) })
            outline.collapseItem(notes)
            XCTAssertTrue(notes.isLoaded, "collapsing must keep the cached children for this test to mean anything")

            FileManager.default.createFile(atPath: tempRoot.appendingPathComponent("notes/c.md").path, contents: Data("y".utf8))
            outline.expandItem(notes)
            pump(until: { rowNames(outline).contains("c.md") }, timeout: 0.5)
            XCTAssertTrue(rowNames(outline).contains("c.md"), "rows: \(rowNames(outline))")
        }
    }
}

// MARK: - The menu and the keys

extension FileTreeLiveRefreshTests {
    private final class Opened: FileTreeDelegate {
        var files: [String] = []
        var terminals: [String] = []
        var hiddenToggles = 0
        func fileTree(_ fileTree: FileTreeViewController, didSelectFile url: URL) {}
        func fileTree(_ fileTree: FileTreeViewController, didOpenFile url: URL) { files.append(url.lastPathComponent) }
        func fileTree(_ fileTree: FileTreeViewController, didRequestTerminalIn directory: String) { terminals.append(directory) }
        func fileTreeDidToggleHiddenFiles(_ fileTree: FileTreeViewController) { hiddenToggles += 1 }
    }

    /// The tree in a window, with `notes` open: rows are the root, notes, a.md and README.md.
    private func hostedTree() throws -> (FileTreeViewController, NSOutlineView, Opened, NSWindow) {
        let (controller, outline, root) = try XCTUnwrap(loadedTree(for: tempRoot.path))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 240, height: 300))
        let notes = try XCTUnwrap(root.children.first { $0.name == "notes" })
        outline.expandItem(notes)
        pump(until: { notes.isLoaded && outline.numberOfRows == 4 })
        // The icon reloads that opening queued.
        RunLoop.main.run(until: Date() + 0.2)
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(rowNames(outline), [tempRoot.lastPathComponent, "notes", "a.md", "README.md"])
        let opened = Opened()
        controller.delegate = opened
        return (controller, outline, opened, window)
    }

    /// The menu of a right click on `row`, or below the rows.
    private func menu(_ outline: NSOutlineView, row: Int?) throws -> NSMenu {
        let menu = try XCTUnwrap(SidebarPanelFixtures.rightClick(outline, row: row))
        XCTAssertEqual(outline.clickedRow, row ?? -1)
        return menu
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }

    /// The temporary folder goes by /var and /private/var.
    private func plain(_ path: String) -> String {
        path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    }

    private func choose(_ title: String, in menu: NSMenu) throws {
        let index = menu.indexOfItem(withTitle: title)
        XCTAssertGreaterThanOrEqual(index, 0, title)
        menu.performActionForItem(at: index)
    }

    func testMenuOnAFileAFolderAndBelowTheRows() throws {
        let (controller, outline, opened, window) = try hostedTree()
        try withExtendedLifetime((controller, window)) {
            let file = try menu(outline, row: 2)
            XCTAssertEqual(titles(file), ["Open in Editor", "Open Terminal Here", "Show in Finder", "-",
                                          "Copy Path", "Copy Relative Path", "-", "Show Hidden Files", "Refresh"])
            XCTAssertEqual(outline.selectedRow, 2, "a right click selects the row")
            try SidebarPanelFixtures.picture(controller.view, "Files")
            try choose("Open in Editor", in: file)
            XCTAssertEqual(opened.files, ["a.md"])
            try choose("Open Terminal Here", in: file)

            let folder = try menu(outline, row: 1)
            XCTAssertEqual(titles(folder), ["Open Terminal Here", "Show in Finder", "-",
                                            "Copy Path", "Copy Relative Path", "-", "Show Hidden Files", "Refresh"])
            XCTAssertEqual(outline.selectedRow, 1)
            try choose("Open Terminal Here", in: folder)

            let below = try menu(outline, row: nil)
            XCTAssertEqual(titles(below), ["Open Terminal Here", "Show in Finder", "-", "Show Hidden Files", "Refresh"])
            try choose("Open Terminal Here", in: below)
            let root = plain(try XCTUnwrap(outline.item(atRow: 0) as? FileTreeNode).path)
            XCTAssertEqual(opened.terminals.map(plain), [root + "/notes", root + "/notes", root])
        }
    }

    func testShowHiddenFilesIsCheckedWhileOn() throws {
        let (controller, outline, opened, window) = try hostedTree()
        try withExtendedLifetime((controller, window)) {
            let off = try menu(outline, row: nil)
            XCTAssertEqual(off.item(withTitle: "Show Hidden Files")?.state, .off)
            try choose("Show Hidden Files", in: off)
            XCTAssertEqual(opened.hiddenToggles, 1, "the window flips it, and saves it")
            controller.setShowHidden(true)
            XCTAssertEqual(try menu(outline, row: nil).item(withTitle: "Show Hidden Files")?.state, .on)
        }
    }

    func testCopyPathAndRelativePath() throws {
        let (controller, outline, _, window) = try hostedTree()
        try withExtendedLifetime(window) {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            controller.pasteboard = pasteboard
            let root = plain(try XCTUnwrap(outline.item(atRow: 0) as? FileTreeNode).path)
            for (row, relative) in [(2, "notes/a.md"), (1, "notes")] {
                let menu = try menu(outline, row: row)
                try choose("Copy Path", in: menu)
                XCTAssertEqual(pasteboard.string(forType: .string).map(plain), root + "/" + relative)
                try choose("Copy Relative Path", in: menu)
                XCTAssertEqual(pasteboard.string(forType: .string), relative)
            }
            try choose("Copy Relative Path", in: try menu(outline, row: 0))
            XCTAssertEqual(pasteboard.string(forType: .string), ".")
        }
    }

    func testReturnOpensAFileAndOpensAndClosesAFolder() throws {
        let (controller, outline, opened, window) = try hostedTree()
        try withExtendedLifetime((controller, window)) {
            outline.deselectAll(nil)
            try SidebarPanelFixtures.press(36, in: outline)
            XCTAssertEqual(opened.files, [], "nothing selected")

            outline.selectRowIndexes([2], byExtendingSelection: false)
            try SidebarPanelFixtures.press(36, in: outline)
            try SidebarPanelFixtures.press(76, in: outline)
            XCTAssertEqual(opened.files, ["a.md", "a.md"])

            outline.selectRowIndexes([1], byExtendingSelection: false)
            let notes = try XCTUnwrap(outline.item(atRow: 1))
            try SidebarPanelFixtures.press(36, in: outline)
            XCTAssertFalse(outline.isItemExpanded(notes))
            try SidebarPanelFixtures.press(36, in: outline)
            XCTAssertTrue(outline.isItemExpanded(notes))
            XCTAssertEqual(opened.files.count, 2, "a folder isn't opened as a file")
            // The icon reloads that closing and opening queued.
            RunLoop.main.run(until: Date() + 0.2)
        }
    }
}
