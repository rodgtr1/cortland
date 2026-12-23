import AppKit
import XCTest
@testable import Cortland
@testable import SwiftTerm

/// `[cursor]`, and `[behavior]` audible_bell, mouse_autohide and allow_hyperlinks,
/// in a real pane.
@MainActor
final class CursorBellPointerLinksTests: XCTestCase {
    private final class Opened: TerminalViewControllerDelegate {
        var links: [String] = []
        func terminalDidUpdateTitle(_ terminal: TerminalViewController, directory: String, branch: String?) {}
        func terminalDidDetectAgentState(_ terminal: TerminalViewController, state: AgentState) {}
        func terminalDidRecoverAgentState(_ terminal: TerminalViewController, state: AgentState) {}
        func terminalDidUpdateCommandStatus(_ terminal: TerminalViewController, status: TerminalCommandStatus?) {}
        func terminalRequestsOpenURL(_ terminal: TerminalViewController, url: URL) { links.append(url.absoluteString) }
        func terminalRequestsOpenFile(_ terminal: TerminalViewController, path: String, line: Int?) { links.append(path) }
    }

    private var window: NSWindow!
    private var controller: TerminalViewController!
    private var view: LocalProcessTerminalView!
    private var beeps = 0
    private var hides = 0

    override func setUp() async throws {
        AudibleBell.lastBeep = nil
        AudibleBell.beep = { [unowned self] in beeps += 1 }
        TerminalViewController.hidePointer = { [unowned self] in hides += 1 }
    }

    override func tearDown() async throws {
        controller?.terminateProcess()
        window?.close()
        (window, controller, view) = (nil, nil, nil)
        AudibleBell.lastBeep = nil
        AudibleBell.beep = { NSSound.beep() }
        TerminalViewController.hidePointer = { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    /// A pane whose program prints nothing, in a window, with the keyboard.
    private func open(_ change: (inout Config) -> Void = { _ in }) throws {
        var config = Config()
        change(&config)
        controller = TerminalViewController(config: config, command: ["/bin/sleep", "1000"])
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.layoutIfNeeded()
        view = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? LocalProcessTerminalView }.first)
        XCTAssertTrue(window.makeFirstResponder(view))
    }

    private func reload(_ change: (inout Config) -> Void) {
        var config = Config()
        change(&config)
        controller.applyConfig(config)
    }

    private func output(_ text: String) { view.dataReceived(slice: Array(text.utf8)[...]) }

    /// The terminal's style, which the drawn cursor must have too.
    private func style(line: UInt = #line) -> CursorStyle {
        let style = view.getTerminal().options.cursorStyle
        XCTAssertEqual(view.caretView.style, style, line: line)
        return style
    }

    private func setCursor(_ shape: String, _ blink: Bool) -> (inout Config) -> Void {
        { $0.cursor.shape = shape; $0.cursor.blink = blink }
    }

    // MARK: - Cursor

    private static let styles: [(String, Bool, CursorStyle)] = [
        ("block", true, .blinkBlock), ("block", false, .steadyBlock),
        ("ibeam", true, .blinkBar), ("ibeam", false, .steadyBar),
        ("underline", true, .blinkUnderline), ("underline", false, .steadyUnderline),
        ("beam", true, .blinkBlock), ("", false, .steadyBlock),
    ]

    func testAPaneStartsWithTheConfiguredCursor() throws {
        for (shape, blink, expected) in Self.styles {
            try open(setCursor(shape, blink))
            XCTAssertEqual(style(), expected, "\(shape), blink \(blink)")
            controller.terminateProcess()
            window.close()
        }
    }

    func testAConfigChangeReachesAnOpenPane() throws {
        try open()
        for (shape, blink, expected) in Self.styles {
            reload(setCursor(shape, blink))
            XCTAssertEqual(style(), expected, "\(shape), blink \(blink)")
        }
    }

    func testAProgramsOwnCursorAndItsReset() throws {
        try open(setCursor("ibeam", false))
        let own: [CursorStyle] = [.blinkBlock, .steadyBlock, .blinkUnderline, .steadyUnderline, .blinkBar, .steadyBar]
        for (index, expected) in own.enumerated() {
            // SwiftTerm reads the last two as resets too.
            for reset in ["\u{1B}[0 q", "\u{1B}[ q", "\u{1B}[0\r q", "\u{1B}[0\u{18} q"] {
                output("\u{1B}[\(index + 1) q")
                XCTAssertEqual(style(), expected)
                output(reset)
                XCTAssertEqual(style(), .steadyBar)
            }
        }
        // The last one in a read wins, and the text around them is all there.
        output("one\u{1B}[0 qtwo\u{1B}[4 qthree")
        XCTAssertEqual(style(), .steadyUnderline)
        output("\u{1B}[2 qfour\u{1B}[0 qfive")
        XCTAssertEqual(style(), .steadyBar)
        XCTAssertEqual(view.getTerminal().getLine(row: 0)?.translateToString(trimRight: true), "onetwothreefourfive")
    }

    func testAResetSplitAcrossReads() throws {
        try open(setCursor("underline", true))
        let reset = Array("\u{1B}[0 q".utf8)
        for cut in 1..<reset.count {
            output("\u{1B}[2 q")
            XCTAssertEqual(style(), .steadyBlock)
            view.dataReceived(slice: reset[..<cut])
            view.dataReceived(slice: reset[cut...])
            XCTAssertEqual(style(), .blinkUnderline, "cut at \(cut)")
        }
    }

    func testOtherSequencesAreNotAReset() throws {
        try open(setCursor("ibeam", true))
        output("\u{1B}[2 q")
        for other in ["\u{1B}[0q", "\u{1B}[>0q", "\u{1B}[0m q", "\u{1B}[9 q", "\u{1B}[10 q", "[0 q", "\u{1B}[0\u{1A} q"] {
            output(other)
            XCTAssertEqual(style(), .steadyBlock, other.debugDescription)
        }
    }

    func testAConfigChangeWaitsForAProgramsOwnCursor() throws {
        try open()
        output("\u{1B}[2 q")
        reload(setCursor("ibeam", true))
        XCTAssertEqual(style(), .steadyBlock)
        output("\u{1B}[0 q")
        XCTAssertEqual(style(), .blinkBar)
        reload(setCursor("underline", true))
        XCTAssertEqual(style(), .blinkUnderline)
    }

    // MARK: - Bell

    func testTheBellIsQuietUnlessSwitchedOn() throws {
        try open()
        output("\u{07}")
        XCTAssertEqual(beeps, 0)
        reload { $0.behavior.audibleBell = true }
        output("\u{07}")
        XCTAssertEqual(beeps, 1)
        AudibleBell.lastBeep = nil
        reload { $0.behavior.audibleBell = false }
        output("\u{07}")
        XCTAssertEqual(beeps, 1)
    }

    func testTheBellBeepsAtMostEvery250Milliseconds() throws {
        for now in [10, 10.1, 10.249, 10.25, 10.4, 10.5] { AudibleBell.ring(at: now) }
        XCTAssertEqual(beeps, 3, "at 10, 10.25 and 10.5")

        AudibleBell.lastBeep = nil
        beeps = 0
        try open { $0.behavior.audibleBell = true }
        output(String(repeating: "\u{07}", count: 50))
        XCTAssertEqual(beeps, 1)
    }

    // MARK: - Pointer

    /// Types a key the way the app gets it, so it is `NSApp.currentEvent`.
    private func type(_ characters: String, keyCode: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
        NSApplication.shared.postEvent(event, atStart: true)
        let next = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date() + 5, inMode: .default, dequeue: true))
        XCTAssertEqual(NSApp.currentEvent?.type, .keyDown)
        try XCTUnwrap(window.firstResponder).keyDown(with: next)
    }

    func testTypingHidesThePointer() throws {
        try open()
        try type("a")
        XCTAssertEqual(hides, 1)
        try type("\r", keyCode: 36)
        XCTAssertEqual(hides, 2)
        try type("c", keyCode: 8, .control)
        XCTAssertEqual(hides, 3)

        reload { $0.behavior.mouseAutohide = false }
        try type("a")
        XCTAssertEqual(hides, 3)
        reload { $0.behavior.mouseAutohide = true }
        try type("a")
        XCTAssertEqual(hides, 4)
    }

    func testWhatIsNotTypedInThePaneLeavesThePointer() throws {
        try open()
        // The last event is still a key typed here when the rest arrives.
        try type("a")
        hides = 0

        controller.send(text: "from Cortland\r")
        XCTAssertTrue(controller.send(key: "enter"))
        output("\u{1B}[6n")  // the terminal answers this
        XCTAssertEqual(hides, 0)

        // A shortcut that sends something: ⌘← goes to the start of the line.
        try type("\u{F702}", keyCode: 123, [.command, .function, .numericPad])
        XCTAssertEqual(hides, 0)

        // The keyboard is elsewhere.
        window.makeFirstResponder(nil)
        view.send(txt: "x")
        XCTAssertEqual(hides, 0)
    }

    // MARK: - Links

    private static let web = "https://example.com/a"
    private static let osc8 = "https://example.com/hidden"

    /// Row 0 has a web link, row 1 an OSC 8 link, row 2 a file's path.
    private func showLinks() throws -> String {
        let file = NSTemporaryDirectory() + "cortland-link-\(UUID().uuidString.prefix(8)).txt"
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: file) }
        output("\(Self.web)\r\n\u{1B}]8;;\(Self.osc8)\u{1B}\\click here\u{1B}]8;;\u{1B}\\\r\n\(file)\r\n")
        return URL(fileURLWithPath: file).standardizedFileURL.path
    }

    private func event(_ type: NSEvent.EventType, row: Int, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        let cell = view.cellDimension!
        let point = NSPoint(x: cell.width * 3.5, y: view.bounds.height - cell.height * (CGFloat(row) + 0.5))
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func commandKey(_ down: Bool) throws {
        view.flagsChanged(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: down ? .command : [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 55)))
    }

    /// ⌘-clicks a row, first through Cortland and then, if it lets the click
    /// go on, through SwiftTerm.
    private func commandClick(row: Int) throws {
        view.mouseDown(with: try event(.leftMouseDown, row: row))
        if let up = controller.handleTerminalMouseUp(try event(.leftMouseUp, row: row), wasDrag: false) {
            view.mouseUp(with: up)
        }
    }

    /// Whether anything in the row is underlined, or an address shown, with the
    /// pointer there. A row's own cells aren't underlined.
    private func isMarked(row: Int) throws -> Bool {
        view.mouseMoved(with: try event(.mouseMoved, row: row))
        let line = try XCTUnwrap(view.getTerminal().getLine(row: row))
        return view.urlPreview != nil
            || (0..<10).contains { view.shouldUnderlineLink(row: row, column: $0, width: 1, cell: line[$0]) }
    }

    func testLinksOpenAndAreUnderlinedByDefault() throws {
        try open()
        let opened = Opened()
        controller.delegate = opened
        let file = try showLinks()
        for row in 0..<3 { try commandClick(row: row) }
        XCTAssertEqual(opened.links, [Self.web, Self.osc8, file])

        try commandKey(true)
        for row in 0..<3 { XCTAssertTrue(try isMarked(row: row), "row \(row)") }
        try commandKey(false)
    }

    func testLinksOff() throws {
        try open { $0.behavior.allowHyperlinks = false }
        let opened = Opened()
        controller.delegate = opened
        _ = try showLinks()
        for row in 0..<3 {
            try commandClick(row: row)
            // SwiftTerm on its own, as after a ⌘-drag.
            view.mouseUp(with: try event(.leftMouseUp, row: row))
        }
        XCTAssertEqual(opened.links, [])

        try commandKey(true)
        for row in 0..<3 { XCTAssertFalse(try isMarked(row: row), "row \(row)") }
        try commandKey(false)
    }

    func testSwitchingLinksOffAndOnInAnOpenPane() throws {
        try open()
        let opened = Opened()
        controller.delegate = opened
        _ = try showLinks()
        try commandKey(true)
        XCTAssertTrue(try isMarked(row: 0))

        // With ⌘ still down.
        reload { $0.behavior.allowHyperlinks = false }
        for row in 0..<3 {
            XCTAssertFalse(try isMarked(row: row), "row \(row)")
            try commandClick(row: row)
        }
        XCTAssertEqual(opened.links, [])
        try commandKey(false)

        reload { $0.behavior.allowHyperlinks = true }
        try commandClick(row: 0)
        XCTAssertEqual(opened.links, [Self.web])
        try commandKey(true)
        XCTAssertTrue(try isMarked(row: 0))
    }
}
