import XCTest
@testable import Cortland

/// Session Recall for Pi: sessions under a temp `~/.pi/agent/sessions`, laid
/// out the way Pi writes them. The real `~/.pi` is never touched.
final class PiSessionRecallTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private var piRoot: URL { home.appendingPathComponent(".pi/agent/sessions") }

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent("pi-recall-\(UUID().uuidString)")
        try fm.createDirectory(at: piRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: home)
    }

    @discardableResult
    private func writeSession(_ name: String, _ lines: [String]) throws -> URL {
        let dir = piRoot.appendingPathComponent("--work-app--")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    private let lines = [
        #"{"type":"session","version":3,"id":"01a2-b3c4","timestamp":"2026-12-03T16:23:41.172Z","cwd":"/work/app"}"#,
        #"{"type":"model_change","id":"m1","parentId":null,"timestamp":"2026-12-03T16:23:41.236Z","provider":"anthropic","modelId":"claude-opus-5-5"}"#,
        #"{"type":"message","id":"s1","parentId":"m1","timestamp":"2026-12-03T16:23:53.549Z","message":{"role":"system","content":"","sections":{"preamble":"You are a coding assistant"}}}"#,
        #"{"type":"message","id":"u1","parentId":"s1","timestamp":"2026-12-03T16:23:54.000Z","message":{"role":"user","content":[{"type":"text","text":"why does   the\napp crash"},{"type":"image","data":"AAAA"}]}}"#,
        #"{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-12-03T16:23:55.000Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"secret plan"},{"type":"text","text":"Checking crash logs."},{"type":"toolCall","id":"t1","name":"bash","arguments":{"command":"ls ~/Library/Logs/DiagnosticReports"}}]}}"#,
        #"{"type":"message","id":"r1","parentId":"a1","timestamp":"2026-12-03T16:23:56.000Z","message":{"role":"toolResult","toolCallId":"t1","toolName":"bash","content":[{"type":"text","text":"xctest-2026.ips"}]}}"#,
        #"{"type":"session_info","id":"i1","parentId":"r1","timestamp":"2026-12-03T16:24:00.000Z","name":"Old name"}"#,
        #"{"type":"session_info","id":"i2","parentId":"i1","timestamp":"2026-12-03T16:25:00.000Z","name":"Crash   hunt"}"#,
    ]

    func testRecordFromSession() throws {
        let url = try writeSession("2026-12-03T16-23-41-172Z_01a2-b3c4.jsonl", lines)
        let record = try XCTUnwrap(SessionLogScanner.parsePiSession(at: url))
        XCTAssertEqual(record.agent, .pi)
        XCTAssertEqual(record.cwd, "/work/app")
        XCTAssertEqual(record.repo, "app")
        XCTAssertEqual(record.sessionID, "01a2-b3c4")
        XCTAssertEqual(record.resumeID, "01a2-b3c4")
        XCTAssertEqual(record.title, "why does the app crash")
        XCTAssertEqual(record.aiTitle, "Crash hunt")
        XCTAssertEqual(try XCTUnwrap(record.timestamp).timeIntervalSince1970, 1_796_315_021.172, accuracy: 0.001)
        XCTAssertEqual(record.resumeCommand, "cd /work/app && pi --session 01a2-b3c4")
        XCTAssertEqual(record.resumeArgv, ["pi", "--session", "01a2-b3c4"])
    }

    func testIdFallsBackToFilename() throws {
        let url = try writeSession("2026-12-03T16-23-41-172Z_ffee-0011.jsonl", Array(lines.dropFirst()))
        let record = try XCTUnwrap(SessionLogScanner.parsePiSession(at: url))
        XCTAssertEqual(record.resumeID, "ffee-0011")
        XCTAssertNil(record.cwd)
    }

    func testPreviewAndSearchSkipToolOutputAndThinking() throws {
        let url = try writeSession("2026-12-03T16-23-41-172Z_01a2-b3c4.jsonl", lines)
        let turns = SessionTranscript.turns(at: url)
        XCTAssertEqual(turns.map(\.text), [
            "why does   the\napp crash", "Checking crash logs.", "ls ~/Library/Logs/DiagnosticReports",
        ])
        XCTAssertEqual(SessionBodyText.extractLines(at: url), [
            "why does the app crash", "checking crash logs.", "ls ~/library/logs/diagnosticreports",
        ])
    }

    func testScanAndCacheFindPiSessions() throws {
        try writeSession("2026-12-03T16-23-41-172Z_01a2-b3c4.jsonl", lines)
        let records = SessionLogScanner.scan(
            claudeProjectsRoot: home.appendingPathComponent("none"),
            codexSessionsRoot: home.appendingPathComponent("none"),
            piSessionsRoot: piRoot
        )
        XCTAssertEqual(records.map(\.agent), [.pi])

        let cached = SessionRecallCache.refresh(
            claudeProjectsRoot: home.appendingPathComponent("none"),
            codexSessionsRoot: home.appendingPathComponent("none"),
            piSessionsRoot: piRoot,
            cacheURL: home.appendingPathComponent("cache.json")
        )
        XCTAssertEqual(cached.map(\.resumeID), ["01a2-b3c4"])
    }
}

