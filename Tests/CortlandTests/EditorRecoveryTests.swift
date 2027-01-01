import AppKit
import XCTest
@testable import Cortland

/// Unsaved edits kept for a crash, and offered when the file is opened again.
/// Named after Linux's tests in editor_tests.cpp and cortland_tests.cpp.
@MainActor
final class EditorRecoveryTests: XCTestCase {
    private let fm = FileManager.default
    private var tempDir: URL!
    private var file: URL!
    private var previousFolder: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        tempDir = fm.temporaryDirectory.appendingPathComponent("ck-recovery-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        file = tempDir.appendingPathComponent("a.txt")
        try write("old\n")
        previousFolder = EditorRecovery.folder
        EditorRecovery.folder = tempDir.appendingPathComponent("recovery")
    }

    override func tearDown() async throws {
        EditorRecovery.flush()
        EditorRecovery.folder = previousFolder
        windows = []
        try? fm.removeItem(at: tempDir)
    }

    // MARK: - Helpers

    private func write(_ text: String) throws {
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    private func onDisk() throws -> String { try String(contentsOf: file, encoding: .utf8) }

    /// In a window that's never shown: the undo manager is the window's.
    private func open(_ url: URL? = nil, delay: TimeInterval = 0.02, liveReload: Bool = true,
                      readMode: Bool = false) -> EditorViewController {
        let editor = EditorViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = editor
        windows.append(window)
        var config = Config()
        config.editor?.liveReload = liveReload
        config.editor?.markdownReadMode = readMode
        editor.applyConfig(config)
        editor._recoveryDelay = delay
        editor.openFile(url ?? file)
        return editor
    }

    private func type(_ text: String, in editor: EditorViewController) {
        editor._textView?.insertText(text, replacementRange: NSRange(location: 0, length: 0))
    }

    /// An editor that goes before the delay, with no question asked.
    private func leave(_ text: String) {
        let editor = open(delay: 60)
        type(text, in: editor)
        editor.shutdown()
    }

    private func copies() -> [String] {
        EditorRecovery.flush()
        return ((try? fm.contentsOfDirectory(atPath: EditorRecovery.folder.path)) ?? []).sorted()
    }

    private func copyURL(_ name: String) -> URL { EditorRecovery.folder.appendingPathComponent(name) }

    private func read(_ name: String) throws -> EditorRecovery.Copy {
        try JSONDecoder().decode(EditorRecovery.Copy.self, from: Data(contentsOf: copyURL(name)))
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            pause(0.01)
        }
        return condition()
    }

    private func permissions(_ url: URL) throws -> Int? {
        try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    private func answer(_ response: NSApplication.ModalResponse, closing editor: EditorViewController) throws -> Bool {
        let confirmation = try XCTUnwrap(CloseConfirmation.quit(busyPaneCount: 0, modifiedFileNames: [editor.fileName]))
        return MainWindowController.runConfirmation(confirmation, dirtyEditors: [editor]) { _ in response }
    }

    // MARK: - Tests

    func testUnsavedEditsAreWrittenForRecovery() throws {
        XCTAssertEqual(EditorViewController()._recoveryDelay, 2)
        let editor = open(delay: 0.05)
        pause(0.2)
        XCTAssertEqual(copies(), [], "nothing is unsaved")

        type("né\"w ", in: editor)
        XCTAssertEqual(copies(), [], "not before the delay")
        XCTAssertTrue(waitUntil { self.copies().count == 1 })
        let name = try XCTUnwrap(copies().first)
        XCTAssertEqual(try permissions(copyURL(name)), 0o600)
        XCTAssertEqual(try permissions(EditorRecovery.folder), 0o700)
        let copy = try read(name)
        XCTAssertEqual(copy.version, 1)
        XCTAssertEqual(copy.path, EditorRecovery.realPath(of: file))
        XCTAssertEqual(copy.text, "né\"w old\n")
        XCTAssertEqual(copy.base, EditorViewController.modificationDate(of: file))
        XCTAssertLessThan(abs(copy.savedAt.timeIntervalSinceNow), 60)

        // Written as typing goes on, not only once it pauses; the same file.
        let slow = open(tempDir.appendingPathComponent("a.txt"), delay: 0.3)
        var written = false
        let deadline = Date().addingTimeInterval(10)
        while !written, Date() < deadline {
            type("x", in: slow)
            pause(0.01)
            written = try copies().contains { try read($0).text.hasPrefix("x") }
        }
        XCTAssertTrue(written, "steady typing was never written")
        XCTAssertEqual(copies().count, 2, "each editor has one of its own")
        XCTAssertTrue(copies().contains(name))
        XCTAssertEqual(try onDisk(), "old\n")
    }

    func testSavingReloadingAndDiscardingClearRecovery() throws {
        let editor = open()
        func dirty() {
            type("x", in: editor)
            XCTAssertTrue(waitUntil { self.copies().count == 1 })
        }
        dirty()
        XCTAssertTrue(editor.saveFile())
        XCTAssertEqual(copies(), [])
        dirty()
        editor.reloadFromDisk()
        XCTAssertEqual(copies(), [])

        // Cancel keeps the copy.
        dirty()
        XCTAssertFalse(try answer(.alertSecondButtonReturn, closing: editor))
        XCTAssertEqual(copies().count, 1)
        // Closing without saving; later edits (the close was cancelled) are kept again.
        XCTAssertTrue(try answer(.alertThirdButtonReturn, closing: editor))
        XCTAssertTrue(editor.isModified)
        pause(0.1)
        XCTAssertEqual(copies(), [])
        dirty()
        XCTAssertEqual(try read(XCTUnwrap(copies().first)).text, editor._textView?.string)

        // Nor does the editor going, or quitting, write what was discarded.
        type("y", in: editor)
        XCTAssertTrue(try answer(.alertThirdButtonReturn, closing: editor))
        editor.keepUnsavedEdits()
        editor.shutdown()
        XCTAssertEqual(copies(), [])
        XCTAssertNil(open()._recoveryQuestion)
    }

    func testReopeningOffersRecovery() throws {
        let link = tempDir.appendingPathComponent("link.txt")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        let first = open()
        type("new ", in: first)
        XCTAssertTrue(waitUntil { self.copies().count == 1 })
        // Still open there: not for another editor to take.
        XCTAssertNil(open()._recoveryQuestion)

        // As if its process had been killed: under a pid that is now another program's.
        let name = try XCTUnwrap(copies().first)
        let parts = name.split(separator: "-")
        XCTAssertEqual(parts.count, 3)
        try fm.moveItem(at: copyURL(name), to: copyURL("\(parts[0])-\(getppid()).1.2-1.json"))
        first.discardUnsavedEdits()

        // Found through a link to the file too; the file itself is untouched.
        let editor = open(link)
        let savedAt = try read(XCTUnwrap(copies().first)).savedAt
        XCTAssertEqual(editor._recoveryQuestion, "Recover unsaved edits from "
            + DateFormatter.localizedString(from: savedAt, dateStyle: .short, timeStyle: .short) + "?")
        XCTAssertEqual(editor._textView?.string, "old\n")
        XCTAssertFalse(editor.isModified)

        // Typing, saving and reloading before the answer don't lose it.
        type("typed ", in: editor)
        XCTAssertTrue(waitUntil { self.copies().count == 2 })
        XCTAssertTrue(editor.saveFile())
        XCTAssertNotNil(editor._recoveryQuestion)
        editor.reloadFromDisk()
        XCTAssertEqual(copies().count, 1)
        XCTAssertNotNil(editor._recoveryQuestion)
        pause(0.05)

        editor.recoverTapped()
        XCTAssertTrue(editor.isModified)
        XCTAssertNil(editor._recoveryQuestion)
        XCTAssertEqual(editor._textView?.string, "new old\n")
        XCTAssertEqual(try onDisk(), "typed old\n")
        // This editor's own now: a crash here loses nothing either.
        XCTAssertEqual(copies().count, 1)
        XCTAssertTrue(try XCTUnwrap(copies().first).contains("-\(getpid())."))
        XCTAssertEqual(try read(XCTUnwrap(copies().first)).text, "new old\n")
        // One undo step.
        pause(0.05)
        let undo = try XCTUnwrap(editor._textView?.undoManager)
        undo.undo()
        XCTAssertEqual(editor._textView?.string, "typed old\n")
        XCTAssertFalse(undo.canUndo)
    }

    /// The file changed after the crash: saving what's recovered asks first.
    func testRecoveringOverAChangedFileAsks() throws {
        for liveReload in [true, false] {
            try write("old\n")
            leave("mine ")
            XCTAssertEqual(copies().count, 1)
            try write("someone else's\n")
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)

            let editor = open(liveReload: liveReload)
            XCTAssertEqual(editor._textView?.string, "someone else's\n")
            editor.recoverTapped()
            XCTAssertEqual(editor._textView?.string, "mine old\n")
            XCTAssertEqual(editor.isShowingExternalChangeBar, liveReload)

            var asked: [String] = []
            editor._answerExternalChange = { asked.append($0.messageText); return .alertSecondButtonReturn }
            XCTAssertFalse(editor.saveFile())
            XCTAssertEqual(try onDisk(), "someone else's\n")
            XCTAssertEqual(copies().count, 1)
            editor._answerExternalChange = { asked.append($0.buttons[0].title); return .alertFirstButtonReturn }
            XCTAssertTrue(editor.saveFile())
            XCTAssertEqual(asked, ["a.txt changed on disk", "Overwrite"])
            XCTAssertEqual(try onDisk(), "mine old\n")
            XCTAssertEqual(copies(), [])
            XCTAssertFalse(editor.isShowingExternalChangeBar)
            editor.shutdown()
        }
    }

    func testDiscardingFoundEditsKeepsTheFile() throws {
        // Both are left before either is offered, as by two panes.
        let editors = ["first ", "second "].map { text in
            let editor = open(delay: 60)
            type(text, in: editor)
            return editor
        }
        for editor in editors {
            editor.shutdown()
            pause(0.02) // a later time
        }
        XCTAssertEqual(copies().count, 2)
        // One that's damaged is skipped.
        let damaged = try XCTUnwrap(copies().first).split(separator: "-")[0] + "-1.1.1-9.json"
        try Data("{".utf8).write(to: copyURL(String(damaged)))

        let editor = open()
        XCTAssertNotNil(editor._recoveryQuestion)
        // The newest first, then the other.
        editor.discardRecoveryTapped()
        let left = copies().filter { $0 != damaged }
        XCTAssertEqual(try left.map { try read($0).text }, ["first old\n"])
        XCTAssertNotNil(editor._recoveryQuestion)
        editor.discardRecoveryTapped()
        XCTAssertEqual(copies(), [String(damaged)])
        XCTAssertNil(editor._recoveryQuestion)
        XCTAssertFalse(editor.isModified)
        XCTAssertEqual(editor._textView?.string, "old\n")
        XCTAssertEqual(try onDisk(), "old\n")
        try fm.removeItem(at: copyURL(String(damaged)))

        // Edits the file has by now aren't offered, and go.
        leave("saved ")
        XCTAssertEqual(copies().count, 1)
        try write("saved old\n")
        XCTAssertNil(open()._recoveryQuestion)
        XCTAssertEqual(copies(), [])

        // An accent composed differently is a different text.
        try write("caf\u{e9}\n")
        leave("x")
        let name = try XCTUnwrap(copies().first)
        let copy = try read(name)
        let other = EditorRecovery.Copy(path: copy.path, base: copy.base, savedAt: copy.savedAt, text: "cafe\u{301}\n")
        XCTAssertTrue(EditorRecovery.writeNow(other, to: copyURL(name)))
        XCTAssertNotNil(open()._recoveryQuestion)
    }

    /// A file that can't be written isn't offered its edits, but keeps them.
    func testReadOnlyFilesKeepButDontOfferRecovery() throws {
        try XCTSkipIf(geteuid() == 0, "root can write any file")
        leave("new ")
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        let editor = open()
        XCTAssertNil(editor._recoveryQuestion)
        XCTAssertEqual(copies().count, 1)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        editor.reloadFromDisk()
        XCTAssertNotNil(editor._recoveryQuestion)
    }

    /// In read mode the bar shows too, and Recover redraws the reader.
    func testRecoveringInReadModeRedrawsTheReader() throws {
        file = tempDir.appendingPathComponent("a.md")
        try write("old\n")
        leave("new ")
        let editor = open(readMode: true)
        XCTAssertTrue(editor.isReadMode)
        XCTAssertNotNil(editor._recoveryQuestion)
        XCTAssertEqual(editor._readerText?.string, "old")
        editor.recoverTapped()
        XCTAssertEqual(editor._readerText?.string, "new old")
    }

    /// The bar alone, then below the "changed on disk" bar, saved as images
    /// under the temporary folder.
    func testTheRecoveryBarIsBelowTheChangeBar() throws {
        let folder = fm.temporaryDirectory.appendingPathComponent("cortland-recovery-bar")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        leave("new ")
        let editor = open()
        func bar(_ title: String) throws -> NSRect {
            func find(_ view: NSView) -> NSButton? {
                (view as? NSButton).flatMap { $0.title == title ? $0 : nil }
                    ?? view.subviews.lazy.compactMap(find).first
            }
            let button = try XCTUnwrap(find(editor.view))
            XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
            return try XCTUnwrap(button.superview).frame
        }
        func save(_ name: String) throws {
            editor.view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(editor.view.bitmapImageRepForCachingDisplay(in: editor.view.bounds))
            editor.view.cacheDisplay(in: editor.view.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: folder.appendingPathComponent(name + ".png"))
        }
        try save("recovery-bar")
        XCTAssertEqual(try bar("Recover").height, 32)
        XCTAssertEqual(try bar("Recover").maxY, editor.view.bounds.maxY)

        type("typed ", in: editor)
        try write("theirs\n")
        XCTAssertTrue(waitUntil { editor.isShowingExternalChangeBar })
        try save("both-bars")
        XCTAssertEqual(try bar("Recover").maxY, try bar("Reload").minY)
    }

    // MARK: - Through the window

    /// Answers every close as the window does, with a button chosen here.
    private final class Host: TabHost {
        let tabContentView = NSView()
        var tabConfig = Config()
        var response = NSApplication.ModalResponse.alertThirdButtonReturn
        func reloadTabBar() {}
        func syncSidebarToActiveTab() {}
        func refreshAgentsBadge() {}
        func updateSidebarDirectory(_ path: String) {}
        func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool {
            let editors = panes.compactMap(\.editorViewController).filter(\.isModified)
            guard let confirmation = CloseConfirmation.close(
                target: target, terminalPaneCount: 0, busyPaneCount: 0,
                modifiedFileNames: editors.map(\.fileName), confirmSessionClose: true
            ) else { return true }
            return MainWindowController.runConfirmation(confirmation, dirtyEditors: editors) { _ in response }
        }
    }

    private func pane() -> PaneModel {
        let pane = PaneModel()
        pane.createEditorViewController(for: file)
        pane.editorViewController?._recoveryDelay = 60
        return pane
    }

    func testUnsavedEditsAreOfferedAgain() throws {
        let host = Host()
        let tabs = TabController(host: host, sessionFile: tempDir.appendingPathComponent("session.json"))
        func addTab(_ panes: [PaneModel]) throws -> PaneSplitController {
            let tab = TabModel(createInitialPane: false)
            tab.panes = panes
            tabs.installTab(tab)
            return try XCTUnwrap(tabs.splitController(forTab: tab.id))
        }
        let other = tempDir.appendingPathComponent("other.txt")
        try "other\n".write(to: other, atomically: true, encoding: .utf8)
        let clean = PaneModel()
        clean.createEditorViewController(for: other)
        let split = try addTab([clean])

        // Goes without a question, before the delay: its last edits are written as it does.
        let gone = pane()
        XCTAssertNotNil(split.splitPane(direction: .horizontal, pane: gone))
        type("new ", in: try XCTUnwrap(gone.editorViewController))
        XCTAssertTrue(split.closePane(id: gone.id))
        XCTAssertEqual(copies().count, 1)

        // Closed by hand without saving: gone.
        let recovered = pane()
        XCTAssertNotNil(split.splitPane(direction: .horizontal, pane: recovered))
        let editor = try XCTUnwrap(recovered.editorViewController)
        XCTAssertNotNil(editor._recoveryQuestion)
        editor.recoverTapped()
        XCTAssertEqual(editor._textView?.string, "new old\n")
        XCTAssertEqual(copies().count, 1)
        XCTAssertTrue(host.confirmMouseClose(target: "pane", panes: [recovered]))
        XCTAssertTrue(split.closePane(id: recovered.id))
        XCTAssertEqual(copies(), [])

        // Its tab too.
        let inTab = pane()
        _ = try addTab([inTab])
        type("tab ", in: try XCTUnwrap(inTab.editorViewController))
        XCTAssertTrue(host.confirmMouseClose(target: "tab", panes: [inTab]))
        tabs.closeTab(index: 1)
        XCTAssertEqual(tabs.tabs.count, 1)
        XCTAssertEqual(copies(), [])

        // Quitting without a question keeps the last edits; quitting without saving, nothing.
        let last = pane()
        XCTAssertNotNil(split.splitPane(direction: .horizontal, pane: last))
        let lastEditor = try XCTUnwrap(last.editorViewController)
        type("quit ", in: lastEditor)
        tabs.keepUnsavedEdits()
        XCTAssertEqual(try copies().map { try read($0).text }, ["quit old\n"])
        type("more ", in: lastEditor)
        XCTAssertTrue(try answer(.alertThirdButtonReturn, closing: lastEditor))
        tabs.keepUnsavedEdits()
        XCTAssertEqual(copies(), [])
        XCTAssertEqual(try onDisk(), "old\n")
    }
}
