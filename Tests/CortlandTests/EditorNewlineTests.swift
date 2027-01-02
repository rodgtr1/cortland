import XCTest
@testable import Cortland

/// Return in the built-in editor: Linux's `newlineKeepsIndentation`, and more.
@MainActor
final class EditorNewlineTests: XCTestCase {
    private var window: NSWindow!
    private var view: CodeTextView!

    override func setUp() async throws {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled],
                          backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        view = CodeTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        view.isRichText = false
        view.allowsUndo = true
        window.contentView?.addSubview(view)
    }

    override func tearDown() async throws {
        window.close()
        window = nil
        view = nil
    }

    private func pressReturn(in text: String, at location: Int, selecting length: Int = 0) {
        view.string = text
        view.setSelectedRange(NSRange(location: location, length: length))
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    }

    private func assertReturn(in text: String, at location: Int, selecting length: Int = 0, gives wanted: String,
                              cursor: Int, line: UInt = #line) {
        pressReturn(in: text, at: location, selecting: length)
        XCTAssertEqual(view.string, wanted, line: line)
        XCTAssertEqual(view.selectedRange(), NSRange(location: cursor, length: 0), line: line)
    }

    func testReturnKeepsTheIndent() {
        assertReturn(in: "    if x:\n", at: 9, gives: "    if x:\n    \n", cursor: 14)
        assertReturn(in: "x", at: 1, gives: "x\n", cursor: 2)
        assertReturn(in: "", at: 0, gives: "\n", cursor: 1)
        assertReturn(in: "\t  a", at: 4, gives: "\t  a\n\t  ", cursor: 8)
        assertReturn(in: "  a {", at: 5, gives: "  a {\n  ", cursor: 8)
        assertReturn(in: "    a\nb", at: 7, gives: "    a\nb\n", cursor: 8)
        assertReturn(in: "    a\n", at: 6, gives: "    a\n\n", cursor: 7)
    }

    func testOnlyTheIndentBeforeTheCursorCounts() {
        assertReturn(in: "    x", at: 0, gives: "\n    x", cursor: 1)
        assertReturn(in: "    x", at: 2, gives: "  \n    x", cursor: 5)
    }

    func testASelectionIsReplaced() {
        assertReturn(in: "  abcd", at: 3, selecting: 2, gives: "  a\n  d", cursor: 6)
        assertReturn(in: "  ab\n\tcd", at: 3, selecting: 4, gives: "  a\n  d", cursor: 6)
    }

    /// The new line ends as it did before: only the indent is added.
    func testAFileWithCRLFKeepsItsOwn() {
        assertReturn(in: "  a\r\n  b\r\n", at: 8, gives: "  a\r\n  b\n  \r\n", cursor: 11)
    }

    func testItIsOneUndoStep() throws {
        pressReturn(in: "  abcd", at: 3, selecting: 2)
        let undo = try XCTUnwrap(view.undoManager)
        RunLoop.main.run(until: Date() + 0.05)
        undo.undo()
        XCTAssertEqual(view.string, "  abcd")
        XCTAssertFalse(undo.canUndo)
        undo.redo()
        XCTAssertEqual(view.string, "  a\n  d")
    }
}
