import CortlandIPCCore
import XCTest
@testable import Cortland

/// Claude Code's folder trust prompt, as it draws it in a new folder (2.1.340,
/// 120 columns): the words are placed with cursor moves (CSI n G), not
/// spaces, and it comes before Claude's hooks start, so no agent state
/// reports it.
enum ClaudeTrustPrompt {
    static let output =
        "\u{1B}[2GQuick\u{1B}[8Gsafety\u{1B}[15Gcheck:\u{1B}[22GIs\u{1B}[25Gthis\u{1B}[30Ga\u{1B}[32Gproject\u{1B}[40Gyou\u{1B}[44Gcreated\u{1B}[52Gor\u{1B}[55Gone\u{1B}[59Gyou\u{1B}[63Gtrust?\u{1B}[70G(Like\u{1B}[76Gyour\u{1B}[81Gown\u{1B}[85Gcode,\u{1B}[91Ga\u{1B}[93Gwell-known\u{1B}[104Gopen\u{1B}[109Gsource\r\r\n" +
        "\u{1B}[2Gproject,\u{1B}[11Gor\u{1B}[14Gwork\u{1B}[19Gfrom\u{1B}[24Gyour\u{1B}[29Gteam).\u{1B}[36GIf\u{1B}[39Gnot,\u{1B}[44Gtake\u{1B}[49Ga\u{1B}[51Gmoment\u{1B}[58Gto\u{1B}[61Greview\u{1B}[68Gwhat's\u{1B}[75Gin\u{1B}[78Gthis\u{1B}[83Gfolder\u{1B}[90Gfirst.\r\r\n" +
        "\r\r\n" +
        "\u{1B}[2GClaude\u{1B}[9GCode'll\u{1B}[17Gbe\u{1B}[20Gable\u{1B}[25Gto\u{1B}[28Gread,\u{1B}[34Gedit,\u{1B}[40Gand\u{1B}[44Gexecute\u{1B}[52Gfiles\u{1B}[58Ghere.\r\r\n" +
        "\r\r\n" +
        "\u{1B}[2G\u{1B}]8;id=zaxmda;https://code.claude.com/docs/en/security\u{7}\u{1B}[38;2;153;153;153mSecurity guide\u{1B}[39m\u{1B}]8;;\u{7}\r\r\n" +
        "\r\r\n" +
        "\u{1B}[2G\u{1B}[38;2;177;185;249m❯\u{1B}[4GNo,\u{1B}[8Gexit\u{1B}[39m\r\r\n" +
        "\u{1B}[4GYes,\u{1B}[9GI\u{1B}[11Gtrust\u{1B}[17Gthis\u{1B}[22Gfolder\r\r\n" +
        "\r\r\n" +
        "\u{1B}[2G\u{1B}[38;2;153;153;153mEnter\u{1B}[8Gto\u{1B}[11Gconfirm\u{1B}[19G·\u{1B}[21GEsc\u{1B}[25Gto\u{1B}[28Gcancel\u{1B}[39m\r\r\n"
}

/// A question an agent asks before its hooks report (the trust prompt) needs
/// the person, in a pane and in a headless worker (cortlandd's side is in
/// HeadlessChecksDaemonTests).
@MainActor
final class PromptBeforeHooksTests: XCTestCase {
    func testTheTrustPromptIsAPrompt() {
        let normalized = TerminalText.normalize(ClaudeTrustPrompt.output)
        XCTAssertFalse(normalized.contains("is this a project"), "the words have no spaces between them")
        XCTAssertEqual(AgentPromptMarkers.matching(in: normalized), ["is this a project you created or one you trust?"])
        XCTAssertEqual(AgentPromptMarkers.matching(in: "do you trust the files in this folder?"),
                       ["do you trust the files in this folder?"])
        XCTAssertTrue(AgentPromptMarkers.matching(in: "a project you created yourself").isEmpty)
    }

    func testAPaneAtTheTrustPromptNeedsYou() {
        let detector = AgentStateDetector()
        detector.processHeuristics(chunk: ClaudeTrustPrompt.output)
        XCTAssertEqual(detector.state, .ready)
    }

    func testAskAndReportSayTheyWereSent() {
        XCTAssertEqual(TaskMessageReply.lines(command: "report", result: ["task": "t1", "delivered": true]).out,
                       "Sent to the lead.")
        let asked = TaskMessageReply.lines(command: "ask", result: ["task": "t1", "delivered": true])
        XCTAssertEqual(asked.out, "Sent to the lead. The answer arrives in your input.")
        XCTAssertNil(asked.err)
        // Queued for a lead with no agent taking messages yet: it arrives later.
        let queued = TaskMessageReply.lines(command: "report", result: ["delivered": false, "queued": true])
        XCTAssertEqual(queued.out, "Queued for the lead: it arrives once an agent there can take it.")
        XCTAssertNil(queued.err)
        XCTAssertEqual(TaskMessageReply.lines(command: "ask", result: ["delivered": false, "queued": true]).out,
                       "Queued for the lead: it arrives once an agent there can take it. The answer arrives in your input.")
        // The lead's pane is gone: saved, with a warning.
        let gone = TaskMessageReply.lines(command: "ask", result: ["delivered": false])
        XCTAssertEqual(gone.out, "Saved in the task file.")
        XCTAssertEqual(gone.err, "warning: the lead's pane isn't taking messages; the question is only in the task file")
    }
}
