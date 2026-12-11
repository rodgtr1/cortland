import AppKit
import XCTest
import TOMLKit
@testable import Cortland

/// Live reload and Markdown read mode in the editor, driven through the real
/// controller: files change on disk under an FSEvents watcher, and the
/// buffer, bar, and reader respond the way the config says.
@MainActor
final class EditorLiveReloadTests: XCTestCase {
    private let fm = FileManager.default
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = fm.temporaryDirectory.appendingPathComponent("ck-reload-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: tempDir)
    }

    private func makeEditor(liveReload: Bool = true, readMode: Bool = true) -> EditorViewController {
        let editor = EditorViewController()
        _ = editor.view
        var config = Config()
        config.editor?.liveReload = liveReload
        config.editor?.markdownReadMode = readMode
        editor.applyConfig(config)
        return editor
    }

    /// Spins the main run loop until `condition` holds or `timeout` passes.
    private func waitUntil(_ timeout: TimeInterval = 6, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    // MARK: - Config

    func testEditorConfigDefaultsAndOverrides() throws {
        XCTAssertTrue(EditorConfig().liveReload)
        XCTAssertFalse(EditorConfig().markdownReadMode)

        let legacy = try TOMLDecoder().decode(EditorConfig.self, from: try TOMLTable(string: "word_wrap = false"))
        XCTAssertTrue(legacy.liveReload, "a config written before the key existed keeps the default")
        XCTAssertFalse(legacy.markdownReadMode)

        let off = try TOMLDecoder().decode(
            EditorConfig.self,
            from: try TOMLTable(string: "live_reload = false\nmarkdown_read_mode = true")
        )
        XCTAssertFalse(off.liveReload)
        XCTAssertTrue(off.markdownReadMode)
    }

    // MARK: - Images

    private func writeImage(width: Int, height: Int, gray: CGFloat, as type: NSBitmapImageRep.FileType, to url: URL) throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.setColor(NSColor(deviceRed: gray, green: gray, blue: gray, alpha: 1), atX: 0, y: 0)
        try XCTUnwrap(rep.representation(using: type, properties: [:])).write(to: url)
    }

    /// Linux's anImageOpensAsAPicture: the picture with the Changes caption,
    /// past the text size limit, never saved, and refreshed when rewritten.
    func testAnImageOpensAsAPicture() throws {
        let png = tempDir.appendingPathComponent("shot.png")
        try writeImage(width: 40, height: 20, gray: 1, as: .png, to: png)
        let before = try Data(contentsOf: png)
        // A file that won't decode would put up a modal alert instead.
        XCTAssertNotNil(ImagePreview.load(path: png.path))
        let editor = makeEditor()
        editor.openFile(png)
        XCTAssertTrue(editor.isShowingImage)
        let caption = try XCTUnwrap(editor._imageCaption)
        XCTAssertTrue(caption.hasPrefix("PNG · 40×20 · "), caption)
        XCTAssertEqual(editor._textView?.string, "")
        XCTAssertEqual(editor.filePath, png.path)
        XCTAssertFalse(editor.saveFile())
        XCTAssertEqual(try Data(contentsOf: png), before)

        // Rewritten on disk: the new picture.
        try writeImage(width: 60, height: 30, gray: 0, as: .png, to: png)
        XCTAssertTrue(waitUntil { editor._imageCaption?.hasPrefix("PNG · 60×30 · ") == true },
                      editor._imageCaption ?? "no caption")

        // Past the editor's size limit for text.
        let big = tempDir.appendingPathComponent("big.bmp")
        try writeImage(width: 1500, height: 1000, gray: 0.5, as: .bmp, to: big)
        XCTAssertTrue(Limits.isFileTooLarge(path: big.path))
        _ = try XCTUnwrap(ImagePreview.load(path: big.path), "the BMP doesn't decode")
        editor.openFile(big)
        XCTAssertTrue(editor.isShowingImage)
        XCTAssertTrue(editor._imageCaption?.hasPrefix("BMP · 1500×1000 · ") == true, editor._imageCaption ?? "")

        // SVG stays text to edit.
        let svg = tempDir.appendingPathComponent("icon.svg")
        try "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"/>\n".write(to: svg, atomically: true, encoding: .utf8)
        editor.openFile(svg)
        XCTAssertFalse(editor.isShowingImage)
        XCTAssertNil(editor._imageCaption)
        XCTAssertTrue(editor._textView?.string.hasPrefix("<svg") == true)
    }

    // MARK: - Live reload

    func testCleanBufferFollowsTheFile() throws {
        let file = tempDir.appendingPathComponent("notes.txt")
        try "one\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor()
        editor.openFile(file)
        XCTAssertEqual(editor._textView?.string, "one\n")

        try "one\ntwo\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(waitUntil { editor._textView?.string == "one\ntwo\n" }, "buffer never picked up the on-disk change")
        XCTAssertFalse(editor.isModified)
        XCTAssertFalse(editor.isShowingExternalChangeBar)
    }

    func testDirtyBufferKeepsEditsAndShowsTheBar() throws {
        let file = tempDir.appendingPathComponent("draft.txt")
        try "base\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor()
        editor.openFile(file)
        let textView = try XCTUnwrap(editor._textView)
        textView.insertText("mine ", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.isModified)

        try "theirs\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(waitUntil { editor.isShowingExternalChangeBar }, "the bar never appeared")
        XCTAssertEqual(textView.string, "mine base\n", "unsaved edits were discarded")
        XCTAssertTrue(editor.isModified)

        // Reload is the explicit way to take the disk version.
        editor.reloadFromDisk()
        XCTAssertEqual(textView.string, "theirs\n")
        XCTAssertFalse(editor.isModified)
        XCTAssertFalse(editor.isShowingExternalChangeBar)
    }

    func testLiveReloadOffLeavesTheBufferAlone() throws {
        let file = tempDir.appendingPathComponent("static.txt")
        try "one\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor(liveReload: false)
        editor.openFile(file)

        try "two\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertFalse(waitUntil(1.5) { editor._textView?.string == "two\n" })
        XCTAssertEqual(editor._textView?.string, "one\n")
        XCTAssertFalse(editor.isShowingExternalChangeBar)
    }

    func testOwnSaveDoesNotTriggerAReload() throws {
        let file = tempDir.appendingPathComponent("saved.txt")
        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor()
        editor.openFile(file)
        let textView = try XCTUnwrap(editor._textView)
        textView.insertText("b", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.saveFile())

        // Give the watcher time to fire for our own write; nothing should change.
        XCTAssertFalse(waitUntil(1.5) { editor.isShowingExternalChangeBar || textView.string != "ba\n" })
        XCTAssertEqual(textView.string, "ba\n")
        XCTAssertFalse(editor.isModified)
    }

    // MARK: - Read mode

    func testMarkdownOpensRenderedAndTogglesToTheEditor() throws {
        let file = tempDir.appendingPathComponent("note.md")
        try "# Hello\n\nSome **bold** text.\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor()
        editor.openFile(file)

        XCTAssertTrue(editor.isReadMode)
        XCTAssertTrue(editor.canUseReadMode)
        XCTAssertEqual(editor._readerText?.string, "Hello\nSome bold text.")

        editor.toggleReadMode()
        XCTAssertFalse(editor.isReadMode)
        XCTAssertNil(editor._readerText)
        XCTAssertEqual(editor._textView?.string, "# Hello\n\nSome **bold** text.\n")

        // Unsaved edits show when switching back to read.
        let end = ((editor._textView?.string ?? "") as NSString).length
        editor._textView?.insertText("\nMore.\n", replacementRange: NSRange(location: end, length: 0))
        editor.toggleReadMode()
        XCTAssertTrue(editor.isReadMode)
        XCTAssertEqual(editor._readerText?.string, "Hello\nSome bold text.\nMore.")
    }

    func testReadModeFollowsLiveReload() throws {
        let file = tempDir.appendingPathComponent("live.md")
        try "# Log\n".write(to: file, atomically: true, encoding: .utf8)
        let editor = makeEditor()
        editor.openFile(file)
        XCTAssertEqual(editor._readerText?.string, "Log")

        try "# Log\n\n- first entry\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(waitUntil { editor._readerText?.string == "Log\n•\tfirst entry" }, "reader did not re-render")
        XCTAssertTrue(editor.isReadMode)
    }

    func testNonMarkdownAndDefaultMarkdownOpenInTheEditor() throws {
        let swift = tempDir.appendingPathComponent("a.swift")
        try "let a = 1\n".write(to: swift, atomically: true, encoding: .utf8)
        let editor = makeEditor()
        editor.openFile(swift)
        XCTAssertFalse(editor.isReadMode)
        XCTAssertFalse(editor.canUseReadMode)
        editor.toggleReadMode()
        XCTAssertFalse(editor.isReadMode, "a source file must never hide behind the reader")

        let md = tempDir.appendingPathComponent("b.md")
        try "# B\n".write(to: md, atomically: true, encoding: .utf8)
        let disabled = makeEditor(readMode: false)
        disabled.openFile(md)
        XCTAssertFalse(disabled.isReadMode)
        XCTAssertTrue(disabled.canUseReadMode)
        disabled.toggleReadMode()
        XCTAssertTrue(disabled.isReadMode, "the toggle works even when Markdown opens in the editor")
    }

    func testNavigateToLineLeavesReadMode() throws {
        let md = tempDir.appendingPathComponent("d.md")
        try "# D\n\nline three\n".write(to: md, atomically: true, encoding: .utf8)
        let editor = makeEditor()
        editor.openFile(md)
        XCTAssertTrue(editor.isReadMode)
        editor.navigateToLine(3)
        XCTAssertFalse(editor.isReadMode)
    }
}
