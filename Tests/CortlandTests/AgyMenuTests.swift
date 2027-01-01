import AppKit
import CortlandCore
import XCTest
@testable import Cortland

/// agy's menus as 1.6.4 draws them, which no hook reports.
enum AgyMenu {
    private static let foot = "\n  ↑/↓ Navigate\n\nesc to cancel      auto · Gemini Neon · high · ⚑ 1 needs you"
    static let read = "File access\n────\nRead: /r.worktrees/a/.git\n\nAllow access to this file?\n"
        + "> 1. Yes, allow access\n  2. No, deny access\n" + foot
    static let fourChoices = "Requesting permission for:\n   touch a\n\nRun this command?\n> 1. Yes, run command\n"
        + "  2. Yes, and always allow in this conversation\n  3. Yes, and always allow\n  4. No, cancel\n" + foot
    static let all: [(name: String, text: String)] = [
        ("read", read),
        ("second choice", "Allow access to this file?\n  1. Yes, allow access\n> 2. No, deny access\n" + foot),
        ("command", fourChoices),
        ("create", "Allow creation of this file?\n> 1. Yes, allow creation\n  2. No, deny creation\n" + foot),
        ("question", "Question 1/1: Tea or coffee?\n> 1. Tea\n  2. Coffee\n" + foot),
    ]
    static let gone = "● Ran (touch a)\n? for shortcuts"
}

/// An agy pane at a menu needs the person (cortlandd's side is in
/// AgyMenuDaemonTests).
@MainActor
final class AgyMenuTests: XCTestCase {
    private func spin(_ interval: TimeInterval = 0.2) { RunLoop.main.run(until: Date() + interval) }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 10) {
        let deadline = Date() + timeout
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
    }

    private func detector(_ screen: @escaping () -> String) -> AgentStateDetector {
        let detector = AgentStateDetector(doneQuietPeriod: 60, blockedPollInterval: 0.05)
        detector.readVisibleScreen = screen
        return detector
    }

    func testAMenuNeedsThePerson() {
        for menu in AgyMenu.all {
            // On screen before the watch began, as with tools run side by side.
            var screen = menu.text
            let detector = detector { screen }
            detector.handleStatusToken("gated")
            XCTAssertEqual(detector.state, .working, menu.name)
            spin(until: { detector.state == .ready })
            XCTAssertEqual(detector.state, .ready, menu.name)
            XCTAssertTrue(detector.lastTransitionWasGatedEscalation, menu.name)
            // Another tool ending or starting meanwhile leaves it waiting.
            detector.handleStatusToken("busy")
            XCTAssertEqual(detector.state, .ready, menu.name)
            detector.handleStatusToken("gated")
            XCTAssertEqual(detector.state, .ready, menu.name)
            // Answered; the same tool's next menu is seen too.
            detector.handleUserInput(bytes: [0x0D][...])
            XCTAssertEqual(detector.state, .working, menu.name)
            spin(until: { detector.state == .ready })
            XCTAssertEqual(detector.state, .ready, menu.name)
            detector.handleUserInput(bytes: [0x31][...])
            screen = AgyMenu.gone
            spin()
            XCTAssertEqual(detector.state, .working, menu.name)
            detector.handleStatusToken("done")
            XCTAssertEqual(detector.state, .done, menu.name)
            screen = menu.text
            spin()
            XCTAssertEqual(detector.state, .done, menu.name)
        }
    }

    func testAMenuNeedsItsWholeLayout() {
        for text in ["> 1. Yes\n  2. No\nesc to cancel", "1. First\n2. Second\n? for shortcuts",
                     "↑/↓ Navigate\nesc to cancel", "↑/↓ Navigate\n1. Yes",
                     "see ↑/↓ Navigate\nand esc to cancel\n1. Yes", "⣾ Working  esc to cancel"] {
            XCTAssertEqual(AgentPromptMarkers.lineAnchored(in: text.lowercased()), [], text)
        }
        let boxed = AgyMenu.read.split(separator: "\n", omittingEmptySubsequences: false).map { "│ \($0)" }.joined(separator: "\n")
        XCTAssertEqual(AgentPromptMarkers.lineAnchored(in: boxed.lowercased()), [AgentPromptMarkers.agyMenu])
    }

    func testAgysTrustPromptIsAPrompt() {
        XCTAssertEqual(AgentPromptMarkers.matching(in: "do you trust the contents of this project?"),
                       ["do you trust the contents of this project?"])
    }

    /// A question agy's hook reported itself, with another tool still to ask.
    func testTheWatchGoesOnAfterAQuestionIsAnswered() {
        var screen = AgyMenu.all[4].text
        let detector = detector { screen }
        detector.handleStatusToken("gated")
        detector.handleStatusToken("ready")
        detector.handleUserInput(bytes: [0x0D][...])
        screen = AgyMenu.gone
        detector.handleStatusToken("busy")
        spin()
        XCTAssertEqual(detector.state, .working)
        screen = AgyMenu.read
        spin(until: { detector.state == .ready })
        XCTAssertEqual(detector.state, .ready)
    }

    /// cortlandd saw the menu go before this pane drew that.
    func testWhatCortlanddTookIsTaken() {
        let detector = detector { AgyMenu.read }
        detector.handleStatusReport(.ready, gated: true)
        detector.handleStatusToken("busy")
        XCTAssertEqual(detector.state, .ready)
        detector.handleStatusToken("busy", decided: true)
        XCTAssertEqual(detector.state, .working)
        // And looks again.
        spin(until: { detector.state == .ready })
        XCTAssertEqual(detector.state, .ready)
    }

    /// A window attaches to a gated session, before or after the menu was seen.
    func testAPaneTakesUpTheWatch() {
        for state in [AgentState.working, .ready] {
            let detector = detector { AgyMenu.read }
            detector.recover(state, hookAuthoritative: true, gated: true)
            spin(until: { detector.state == .ready })
            XCTAssertEqual(detector.state, .ready)
            detector.handleUserInput(bytes: [0x0D][...])
            XCTAssertEqual(detector.state, .working)
            spin(until: { detector.state == .ready })
            XCTAssertEqual(detector.state, .ready, "the next menu")
        }
        let detector = detector { AgyMenu.read }
        detector.recover(.working, hookAuthoritative: true)
        spin()
        XCTAssertEqual(detector.state, .working, "not gated: its hooks say")
    }

    /// The pane's own read of its screen: a four-choice menu drawn near the
    /// top of a tall pane, its gaps made by cursor moves, its footer gray and
    /// the cursor left on it.
    func testAPaneSeesAMenuAboveBlankRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agymenu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var drawn = ""
        for line in AgyMenu.fourChoices.components(separatedBy: "\n") {
            let indent = line.prefix { $0 == " " }.count
            if indent > 0 { drawn += "\u{1B}[\(indent)C" }
            drawn += (line.hasPrefix("esc") ? "\u{1B}[90m" : "") + line.dropFirst(indent) + "\u{1B}[0m\r\n"
        }
        let menu = root.appendingPathComponent("menu.txt")
        try ("\u{1B}[2J\u{1B}[H" + drawn + "\u{1B}[1A").write(to: menu, atomically: true, encoding: .utf8)
        let script = root.appendingPathComponent("agent.sh")
        try "#!/bin/sh\nsleep 0.5\ncat '\(menu.path)'\nexec sleep 60\n".write(to: script, atomically: true, encoding: .utf8)

        let pane = PaneModel()
        pane.createTerminalViewController(config: Config(), command: ["/bin/sh", script.path])
        let terminal = try XCTUnwrap(pane.terminalViewController)
        defer { terminal.terminateProcess() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = terminal.view
        defer { window.contentView = nil }
        terminal.view.layoutSubtreeIfNeeded()
        terminal.applyAgentStatusReport(token: "gated")
        spin(until: { pane.agentState == .working })
        spin(until: { pane.agentState == .ready })
        XCTAssertEqual(pane.agentState, .ready)
        XCTAssertTrue(terminal.isAtAgyMenu)
    }
}
