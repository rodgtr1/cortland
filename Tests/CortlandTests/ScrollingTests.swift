import AppKit
import XCTest
@testable import Cortland
@testable import SwiftTerm

/// `[behavior]` scroll_on_output and scroll_on_keystroke, in a real pane.
@MainActor
final class ScrollingTests: XCTestCase {
    private var window: NSWindow!
    private var controller: TerminalViewController!
    private var view: LocalProcessTerminalView!
    /// The number of the next line to print.
    private var next = 0

    override func tearDown() async throws {
        controller?.terminateProcess()
        window?.close()
        (window, controller, view) = (nil, nil, nil)
    }

    /// A pane whose program prints nothing, with 100 numbered lines of output.
    private func open(onOutput: Bool = false, onKeystroke: Bool = true, scrollback: Int = 10_000) throws {
        var config = Config()
        config.behavior.scrollOnOutput = onOutput
        config.behavior.scrollOnKeystroke = onKeystroke
        config.behavior.scrollbackLines = scrollback
        controller = TerminalViewController(config: config, command: ["/bin/sleep", "1000"])
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.layoutIfNeeded()
        view = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? LocalProcessTerminalView }.first)
        XCTAssertTrue(window.makeFirstResponder(view))
        next = 0
        printLines(100)
    }

    private var terminal: Terminal { view.getTerminal() }
    private var isAtBottom: Bool { terminal.buffer.yDisp == terminal.buffer.yBase }
    /// The text of the view's top row.
    private var top: String { text(terminal.displayBuffer.yDisp) }

    private func text(_ row: Int) -> String {
        terminal.displayBuffer.lines[row].translateToString(trimRight: true)
    }

    private func output(_ text: String) { view.dataReceived(slice: Array(text.utf8)[...]) }

    private func printLines(_ count: Int) {
        output((next..<next + count).map { "line \($0)\r\n" }.joined())
        next += count
    }

    /// Sends a key through the app, so that it's the current event as for a real one.
    private func press(_ characters: String, code: UInt16 = 0, _ modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        NSApplication.shared.postEvent(event, atStart: true)
        let next = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date() + 5, inMode: .default, dequeue: true))
        XCTAssertTrue(NSApp.currentEvent === next)
        view.keyDown(with: next)
    }

    // MARK: - Output

    func testOutputLeavesTheViewWhereItIsWhenScrolledUp() throws {
        try open()
        view.scrollUp(lines: 20)
        let reading = top
        for _ in 0..<5 { printLines(30) }
        output("no new line")
        XCTAssertEqual(top, reading)
        XCTAssertFalse(isAtBottom)
        let scroller = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScroller }.first)
        XCTAssertEqual(scroller.doubleValue, view.scrollPosition)

        view.scrollDown(lines: 1000)
        XCTAssertTrue(isAtBottom)
        printLines(5)
        XCTAssertTrue(isAtBottom, "followed again")
    }

    /// Scrolled up a little, the view shows the top of the live screen further
    /// down, so what changed there must be redrawn further down too.
    func testAChangeInViewIsRedrawnWhileScrolledUp() throws {
        try open()
        view.scrollUp(lines: 3)
        terminal.clearUpdateRange()
        output("\u{1B}[Hchanged")
        XCTAssertEqual(text(terminal.buffer.yDisp + 3).prefix(7), "changed")
        let redrawn = try XCTUnwrap(terminal.getUpdateRange())
        XCTAssertTrue((redrawn.startY...redrawn.endY).contains(3))
    }

    func testOutputJumpsToTheBottomWithScrollOnOutput() throws {
        try open(onOutput: true)
        view.scrollUp(lines: 20)
        printLines(1)
        XCTAssertTrue(isAtBottom)
        view.scrollUp(lines: 20)
        output("no new line")
        XCTAssertTrue(isAtBottom)
    }

    func testOutputIsFollowedAtTheBottom() throws {
        for onOutput in [false, true] {
            for onKeystroke in [false, true] {
                try open(onOutput: onOutput, onKeystroke: onKeystroke, scrollback: 200)
                for _ in 0..<20 {
                    printLines(37)
                    XCTAssertTrue(isAtBottom)
                }
                try press("a")
                XCTAssertTrue(isAtBottom)
                try closePane()
            }
        }
    }

    private func closePane() throws {
        controller.terminateProcess()
        window.close()
    }

    func testAConfigChangeReachesAnOpenPane() throws {
        try open()
        var config = Config()
        config.behavior.scrollOnOutput = true
        controller.applyConfig(config)
        view.scrollUp(lines: 20)
        printLines(1)
        XCTAssertTrue(isAtBottom)
        config.behavior.scrollOnOutput = false
        config.behavior.scrollOnKeystroke = false
        controller.applyConfig(config)
        view.scrollUp(lines: 20)
        let reading = top
        printLines(1)
        try press("a")
        XCTAssertEqual(top, reading)
    }

    // MARK: - A full scrollback

    func testAFullScrollbackKeepsTheTextUntilItIsDropped() throws {
        try open(scrollback: 200)
        printLines(500)
        view.scrollUp(lines: 50)
        let reading = top
        let row = terminal.buffer.yDisp
        printLines(100)
        XCTAssertEqual(top, reading)
        XCTAssertEqual(terminal.buffer.yDisp, row - 100, "the text moved up as old lines dropped off")

        // Now drop it too: the view shows the oldest there is.
        printLines(100)
        XCTAssertEqual(terminal.buffer.yDisp, 0)
        XCTAssertNotEqual(top, reading)
        printLines(1)
        XCTAssertEqual(terminal.buffer.yDisp, 0)
        XCTAssertFalse(isAtBottom)
    }

    func testTheScrollbackFillingUpInOneRead() throws {
        try open(scrollback: 200)
        view.scrollUp(lines: 20)
        let reading = top
        printLines(150)
        XCTAssertEqual(top, reading)
    }

    // MARK: - Clearing

    func testClearingTheScrollbackGoesToTheBottom() throws {
        for scrollback in [200, 10_000] {
            for clear in ["\u{1B}[3J", "\u{1B}[3J\u{1B}[H\u{1B}[2J", "\u{1B}c"] {
                try open(scrollback: scrollback)
                printLines(300)
                view.scrollUp(lines: 30)
                // In one read with what follows, as `clear` and a prompt can be.
                output(clear + "a\r\nb\r\n" + String(repeating: "c\r\n", count: 50))
                XCTAssertTrue(isAtBottom, clear.debugDescription)
                printLines(300)
                XCTAssertTrue(isAtBottom, clear.debugDescription)

                view.scrollUp(lines: 30)
                output(clear)
                XCTAssertTrue(isAtBottom, clear.debugDescription)
                printLines(300)
                XCTAssertTrue(isAtBottom, clear.debugDescription)

                view.scrollUp(lines: 30)
                let reading = top
                printLines(10)
                XCTAssertEqual(top, reading, "holds again")
                try closePane()
            }
        }
    }

    // MARK: - The alternate screen

    func testAFullScreenProgramLeavesThePlaceAlone() throws {
        for scrollback in [200, 10_000] {
            try open(scrollback: scrollback)
            printLines(300)
            view.scrollUp(lines: 30)
            let reading = top
            output("before\r\n\u{1B}[?1049h\u{1B}[2J" + String(repeating: "full screen\r\n", count: 80))
            XCTAssertEqual(terminal.buffer.yDisp, 0)
            XCTAssertEqual(top, "full screen")
            output("more\r\n")
            XCTAssertEqual(terminal.buffer.yDisp, 0)
            // It ends in the same read as the prompt after it.
            output("\u{1B}[?1049l$ \r\n$ \r\n")
            XCTAssertEqual(top, reading)
            try closePane()
        }
    }

    func testAFullScreenProgramFromTheBottom() throws {
        try open()
        output("\u{1B}[?1049h" + String(repeating: "full screen\r\n", count: 80))
        try press("a")
        output("\u{1B}[?1049l$ \r\n")
        XCTAssertTrue(isAtBottom)
        printLines(5)
        XCTAssertTrue(isAtBottom)
    }

    // MARK: - Keys

    func testTypingJumpsToTheBottom() throws {
        try open()
        // Near the bottom SwiftTerm doesn't scroll, since the cursor is in view.
        for lines in [3, 60] {
            view.scrollUp(lines: lines)
            try press("a")
            XCTAssertTrue(isAtBottom, "\(lines) up")
        }
    }

    func testTypingStaysPutWithoutScrollOnKeystroke() throws {
        try open(onKeystroke: false)
        var sent: [UInt8] = []
        controller.onTypingStateChanged = { _, _, _ in sent.append(0) }
        for lines in [3, 60] {
            view.scrollDown(lines: 1000)
            view.scrollUp(lines: lines)
            let reading = top
            // Typed text, a control key, and Return.
            try press("a")
            try press("\u{03}", code: 8, .control)
            try press("\r", code: 36)
            XCTAssertEqual(top, reading, "\(lines) up")
            view.insertText("dictated", replacementRange: NSRange(location: NSNotFound, length: 0))
            controller.send(text: "from another pane")
            printLines(3)
            XCTAssertEqual(top, reading, "\(lines) up")
        }
        XCTAssertEqual(sent.count, 8, "the keys were sent")
    }

    func testScrollingToTheBottomThenTypingStaysAtTheBottom() throws {
        try open(onKeystroke: false)
        view.scrollUp(lines: 60)
        view.scrollDown(lines: 1000)
        try press("a")
        XCTAssertTrue(isAtBottom)
        view.scrollUp(lines: 60)
        view.scrollDown(lines: 1000)
        controller.send(text: "b")
        XCTAssertTrue(isAtBottom)
    }

    func testAnswersToAProgramDoNotScroll() throws {
        try open()
        view.scrollUp(lines: 60)
        let reading = top
        output("\u{1B}[6n\u{1B}[c")
        XCTAssertEqual(top, reading)
    }

    // MARK: - What goes on around it

    func testAFrameHeldBackKeepsThePlace() throws {
        try open(scrollback: 200)
        printLines(300)
        view.scrollUp(lines: 30)
        let reading = top
        output("\u{1B}[?2026h")
        printLines(10)
        XCTAssertEqual(top, reading, "in the copy shown")
        output("\u{1B}[?2026l")
        XCTAssertEqual(top, reading, "in the frame")

        // Going to the bottom meanwhile means the bottom of the new frame.
        output("\u{1B}[?2026h")
        printLines(10)
        view.scrollDown(lines: 1000)
        output("\u{1B}[?2026l")
        XCTAssertTrue(isAtBottom)
        printLines(3)
        XCTAssertTrue(isAtBottom)
    }

    func testFindHoldsItsMatchInView() throws {
        try open()
        XCTAssertTrue(view.findPrevious("line 12"))
        let reading = top
        XCTAssertFalse(isAtBottom)
        printLines(30)
        XCTAssertEqual(top, reading)
    }

    func testASelectionOutlivesOutputWhileScrolledUp() throws {
        try open()
        view.allowMouseReporting = false
        view.scrollUp(lines: 30)
        let row = terminal.buffer.yDisp
        view.selection.setSelection(start: Position(col: 0, row: row), end: Position(col: 7, row: row))
        let selected = try XCTUnwrap(view.getSelection())
        printLines(30)
        XCTAssertEqual(view.getSelection(), selected)
    }

    func testResizing() throws {
        try open(scrollback: 200)
        printLines(300)
        for size in [NSSize(width: 500, height: 300), NSSize(width: 1000, height: 700), NSSize(width: 900, height: 200)] {
            window.setContentSize(size)
            window.layoutIfNeeded()
            XCTAssertTrue(isAtBottom)
            printLines(40)
            XCTAssertTrue(isAtBottom, "\(size)")
            view.scrollUp(lines: 30)
            let reading = top
            printLines(40)
            XCTAssertEqual(top, reading, "\(size)")
            view.scrollDown(lines: 1000)
        }
    }

    /// Reading a pane, and working out its agent's state, must not depend on
    /// where the person has scrolled to.
    func testTheLiveScreenIsReadWhileScrolledUp() throws {
        for scrollback in [200, 10_000] {
            try open(scrollback: scrollback)
            printLines(300)
            view.scrollUp(lines: 60)
            printLines(40)
            output("a prompt")
            XCTAssertTrue(controller.visibleScreenText().hasSuffix("line \(next - 1)\na prompt"))
            view.scrollUp(lines: 100_000)
            printLines(1)
            XCTAssertTrue(controller.visibleScreenText().hasSuffix("line \(next - 1)\n"))
            try closePane()
        }
    }

    func testRowsMatchSwiftTerms() throws {
        try open(scrollback: 200)
        for step in 0..<200 {
            switch step % 7 {
            case 0: view.scrollUp(lines: step)
            case 3: view.scrollDown(lines: step / 2)
            case 5 where step % 5 == 0: output("\u{1B}[3J")
            default: printLines(step % 23)
            }
            var rows = ScrollbackRows()
            rows.update(from: terminal)
            XCTAssertEqual(rows.dropped, terminal.buffer.linesTop)
            XCTAssertEqual(rows.liveTop(of: terminal), terminal.buffer.yBase)
            XCTAssertEqual(rows.isScrolledUp(terminal), !isAtBottom)
        }
    }
}
