import CortlandCore
import Foundation
import XCTest

/// Text typed as a paste (cortland-linux tests/daemon_tests.cpp and
/// tests/cortland_tests.cpp).
final class BracketedPasteTests: XCTestCase {
    private func enabled(after output: String) -> Bool {
        var tracker = BracketedPasteTracker()
        tracker.feed(Data(output.utf8))
        return tracker.enabled
    }

    func testBracketedPasteTrackerFollowsMode2004() {
        var t = BracketedPasteTracker()
        XCTAssertFalse(t.enabled)
        t.feed(Data("hello\u{1B}[?2004h> ".utf8))
        XCTAssertTrue(t.enabled)
        t.feed(Data("\u{1B}[?2004l".utf8))
        XCTAssertFalse(t.enabled)
        // Split across reads, and in a list with other modes.
        t.feed(Data("out\u{1B}".utf8))
        t.feed(Data("[?1049;20".utf8))
        XCTAssertFalse(t.enabled)
        t.feed(Data("04hrest".utf8))
        XCTAssertTrue(t.enabled)
        // Other modes leave it alone; 12004 isn't 2004.
        t.feed(Data("\u{1B}[?25l\u{1B}[?12004l\u{1B}[2004l".utf8))
        XCTAssertTrue(t.enabled)
    }

    func testEncodePasteBracketsWhenAsked() {
        XCTAssertEqual(TerminalPaste.encode("hi there", bracketed: true), Data("\u{1B}[200~hi there\u{1B}[201~".utf8))
        XCTAssertEqual(TerminalPaste.encode("hi there", bracketed: false), Data("hi there".utf8))
        XCTAssertTrue(TerminalPaste.encode("", bracketed: true).isEmpty)
        // Text can't end the paste early.
        XCTAssertEqual(TerminalPaste.encode("a\u{1B}[201~b", bracketed: true), Data("\u{1B}[200~a[201~b\u{1B}[201~".utf8))
    }

    func testAgentMailPastesWhenAsked() {
        let envelope = AgentMail.wrap(from: "w", "line one\nline two")
        XCTAssertEqual(TerminalPaste.encode(envelope, bracketed: false), Data(envelope.utf8))
        let pasted = String(decoding: TerminalPaste.encode(envelope, bracketed: true), as: UTF8.self)
        XCTAssertTrue(pasted.hasPrefix("\u{1B}[200~"))
        XCTAssertTrue(pasted.hasSuffix("\u{1B}[201~"))
        XCTAssertFalse(pasted.contains("\r"))
        XCTAssertFalse(enabled(after: "plain output"))
        XCTAssertTrue(enabled(after: "x\u{1B}[?2004hprompt"))
        XCTAssertFalse(enabled(after: "x\u{1B}[?2004hrun\u{1B}[?2004l"))
        XCTAssertTrue(enabled(after: "\u{1B}[?2004l\u{1B}[?2004h"))
    }
}
