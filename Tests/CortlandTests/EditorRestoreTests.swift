import AppKit
import XCTest
@testable import Cortland

/// Saving a window's editor panes and restoring them in the next one, with
/// cortlandd off and a temporary session.json.
extension DaemonReattachTests {
    private func write(_ name: String, _ text: String = "hello") throws -> URL {
        let file = root.appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func editorPane(_ file: URL) -> PaneModel {
        let pane = PaneModel()
        pane.createEditorViewController(for: file)
        return pane
    }

    private func layout(_ window: Window) -> PaneLayout? {
        window.tabs.activeTab.flatMap { window.tabs.splitController(forTab: $0.id)?.layout?.rounded }
    }

    /// A window with a terminal and `file` in an editor under it, saved and gone.
    private func saveTerminalOverEditor(_ file: URL) throws -> (ids: [UUID], layout: PaneLayout?) {
        var window: Window? = launch()
        let tab = try XCTUnwrap(window?.tabs.activeTab)
        let controller = try XCTUnwrap(window?.tabs.splitController(forTab: tab.id))
        XCTAssertNotNil(controller.splitPane(direction: .vertical, pane: editorPane(file)))
        pause(0.1)
        window?.tabs.saveSession()
        let saved = (tab.panes.map(\.id), window.flatMap(layout))
        window?.panes.forEach { $0.shutdown() }
        // Its panes' ids are free again, as after a restart.
        window?.panes.forEach { $0.detach() }
        windows = []
        window = nil
        return saved
    }

    func testAnEditorBesideATerminalIsRestored() throws {
        DaemonPty.launcher = nil
        let file = try write("a.txt")
        let saved = try saveTerminalOverEditor(file)
        XCTAssertEqual(savedPanes().last, SessionPaneState(
            type: "editor", cwd: nil, url: file.path, id: saved.ids[1].uuidString.lowercased()))

        let window = launch()
        pause(0.1)
        XCTAssertEqual(window.tabs.tabs.count, 1)
        XCTAssertEqual(window.panes.map(\.paneType), [.terminal, .editor])
        XCTAssertEqual(window.panes.map(\.id), saved.ids)
        XCTAssertEqual(window.tabs.activeTab?.activePaneIndex, 1)
        let editor = try XCTUnwrap(window.panes[1].editorViewController)
        XCTAssertEqual(editor.filePath, file.path)
        XCTAssertEqual(editor._textView?.string, "hello")
        XCTAssertNil(editor._failureText)
        guard case .split(.column, let children, _)? = layout(window) else {
            return XCTFail("\(String(describing: layout(window)))")
        }
        XCTAssertEqual(children, saved.ids.map { .pane($0.uuidString.lowercased()) })
        XCTAssertEqual(layout(window), saved.layout)
    }

    /// The pane says why, stays saved, and can't write an empty file there.
    func testAMissingFileComesBackAsAnEditorThatSaysWhy() throws {
        DaemonPty.launcher = nil
        let file = try write("a.txt")
        let saved = try saveTerminalOverEditor(file)
        try FileManager.default.removeItem(at: file)

        let window = launch()
        XCTAssertEqual(window.panes.map(\.id), saved.ids)
        let editor = try XCTUnwrap(window.panes[1].editorViewController)
        XCTAssertEqual(editor._failureText, "This file no longer exists:\n\(file.path)")
        XCTAssertEqual(window.panes[1].title, "a.txt")
        XCTAssertFalse(editor.saveFile())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let before = savedPanes()
        window.tabs.saveSession()
        XCTAssertEqual(savedPanes().last?.url, file.path)
        XCTAssertEqual(savedPanes().map(\.id), before.map(\.id))
    }

    func testAFileThatCannotBeOpenedSaysWhy() throws {
        let file = try write("a.zip")
        let pane = PaneModel()
        pane.createEditorViewController(for: file, restoring: true)
        XCTAssertEqual(pane.editorViewController?._failureText, "Cannot open binary file\n\(file.path)")
    }

    /// Between a tab that isn't saved and a terminal's, the active one.
    func testATabWithOnlyAnEditorIsRestored() throws {
        DaemonPty.launcher = nil
        let file = try write("a.txt")
        var window: Window? = launch()
        let changes = PaneModel()
        changes.createUncommittedChangesViewController(repositoryPath: root.path)
        for pane in [changes, editorPane(file)] {
            let tab = TabModel(createInitialPane: false)
            tab.panes = [pane]
            XCTAssertEqual(window?.tabs.installTab(tab), true)
        }
        window?.tabs.saveSession()
        window?.panes.forEach { $0.shutdown() }
        windows = []
        window = nil

        let restored = launch()
        XCTAssertEqual(restored.tabs.tabs.map { $0.panes.map(\.paneType) }, [[.terminal], [.editor]])
        XCTAssertEqual(restored.tabs.activeTabIndex, 1)
        XCTAssertEqual(restored.panes.last?.editorViewController?.filePath, file.path)
    }
}
