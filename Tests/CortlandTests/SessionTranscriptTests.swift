import XCTest
@testable import Cortland

/// Covers the read-only Session Recall preview extractor (`SessionTranscript`):
/// ordered, role-tagged turns with case + line breaks preserved, tool COMMANDS
/// kept but tool OUTPUTS excluded, and injected wrapper turns skipped. Fixtures
/// are inline jsonl written to temp files (matching `SessionRecallDeepSearchTests`).
final class SessionTranscriptTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-transcript-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func writeLog(_ jsonl: String, name: String = "log.jsonl") throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try jsonl.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - 1. Claude: user + assistant + tool_use, order/roles/case/output

    func testClaudeUserAssistantAndToolCommandInOrder() throws {
        let jsonl = """
        {"type":"user","message":{"role":"user","content":[{"type":"text","text":"Investigate the CamelCase\\nBug please"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"On it."}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","input":{"command":"npm install ARMADILLO"}}]}}
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":[{"type":"text","text":"stdout DROPTHIS dump"}]}]}}
        """
        let turns = SessionTranscript.turns(at: try writeLog(jsonl))

        XCTAssertEqual(turns.count, 3, "user + assistant + tool; tool_result contributes no turn")
        XCTAssertEqual(turns[0].role, .user)
        XCTAssertEqual(turns[1].role, .assistant)
        XCTAssertEqual(turns[2].role, .tool)

        // Case and internal line breaks preserved (not lowercased/flattened).
        XCTAssertEqual(turns[0].text, "Investigate the CamelCase\nBug please")
        XCTAssertEqual(turns[2].text, "npm install ARMADILLO", "tool turn shows the command")

        let blob = turns.map(\.text).joined(separator: "\n")
        XCTAssertFalse(blob.contains("DROPTHIS"), "tool_result output must be absent")
    }

    // MARK: - 2. Codex: user_message + agent_message + function_call

    func testCodexUserAgentAndFunctionCall() throws {
        let jsonl = """
        {"type":"event_msg","payload":{"type":"user_message","message":"Codex Side NARWHAL"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"Reply OKAPI"}}
        {"type":"response_item","payload":{"type":"function_call","name":"shell","arguments":"{\\"command\\":[\\"bash\\",\\"-lc\\",\\"grep KEEPCMD src\\"]}"}}
        {"type":"response_item","payload":{"type":"function_call_output","output":"matched DROPOUT everywhere"}}
        """
        let turns = SessionTranscript.turns(at: try writeLog(jsonl, name: "codex.jsonl"))

        XCTAssertEqual(turns.count, 3, "user + agent + function_call; output contributes no turn")
        XCTAssertEqual(turns[0].role, .user)
        XCTAssertEqual(turns[1].role, .assistant)
        XCTAssertEqual(turns[2].role, .tool)

        XCTAssertEqual(turns[0].text, "Codex Side NARWHAL", "case preserved")
        XCTAssertEqual(turns[1].text, "Reply OKAPI")
        XCTAssertTrue(turns[2].text.contains("shell"), "function-call name kept")
        XCTAssertTrue(turns[2].text.contains("KEEPCMD"), "function-call command kept")

        let blob = turns.map(\.text).joined(separator: "\n")
        XCTAssertFalse(blob.contains("DROPOUT"), "function-call output must be absent")
    }

    // MARK: - 3. Wrapper first user turn is skipped; real prompt is turn 1

    func testWrapperFirstUserTurnIsSkipped() throws {
        let jsonl = """
        {"type":"user","message":{"role":"user","content":[{"type":"text","text":"<command-message>injected wrapper</command-message>"}]}}
        {"type":"user","message":{"role":"user","content":[{"type":"text","text":"the REAL prompt"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}
        """
        let turns = SessionTranscript.turns(at: try writeLog(jsonl, name: "wrapper.jsonl"))

        XCTAssertEqual(turns.count, 2, "the wrapper user turn is dropped")
        XCTAssertEqual(turns[0].role, .user)
        XCTAssertEqual(turns[0].text, "the REAL prompt", "transcript starts at the real conversation")
    }

    // MARK: - 4. Malformed line skipped; empty/unreadable file → empty

    func testMalformedLineSkippedAndValidKept() throws {
        let jsonl = """
        {"type":"user","message":{"role":"user","content":[{"type":"text","text":"kept one"}]}}
        {this is not valid json at all
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"kept two"}]}}
        """
        let turns = SessionTranscript.turns(at: try writeLog(jsonl, name: "malformed.jsonl"))

        XCTAssertEqual(turns.map(\.text), ["kept one", "kept two"], "only the malformed line is dropped")
    }

    func testEmptyAndUnreadableFilesYieldNoTurns() throws {
        let empty = try writeLog("", name: "empty.jsonl")
        XCTAssertTrue(SessionTranscript.turns(at: empty).isEmpty)

        let missing = tempDir.appendingPathComponent("does-not-exist.jsonl")
        XCTAssertTrue(SessionTranscript.turns(at: missing).isEmpty)
    }

    /// What a new lead reads: all that was said, with what the preview leaves
    /// out, and no tool calls, output or subagents.
    func test_leadDiscussionHasWhatALeadNeeds() throws {
        func jsonl(_ records: [[String: Any]]) throws -> String {
            try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        }
        func user(_ text: String, _ more: [String: Any] = [:]) -> [String: Any] {
            ["type": "user", "timestamp": "2026-12-28T21:04:05.000Z", "message": ["role": "user", "content": text]].merging(more) { $1 }
        }
        func agent(_ part: [String: Any]) -> [String: Any] {
            ["type": "assistant", "message": ["role": "assistant", "content": [part]]]
        }
        func queued(_ prompt: Any) -> [String: Any] {
            ["type": "attachment", "timestamp": "2026-12-28T21:06:00.000Z",
             "attachment": ["type": "queued_command", "prompt": prompt]]
        }
        let question = "<cortland from=\"tk1.1\" kind=\"question\">\nMerge from the card?\n</cortland>"
        let pasted = "<pasted_content id=\"1\">\nthe old spec\n</pasted_content> do this"
        let log = try writeLog(jsonl([
            user("Plan the search work"), agent(["type": "text", "text": "Which index?"]), queued("Mid-turn: keep it local"),
            queued([["type": "text", "text": "and small"]]), queued("<task-notification>shell done</task-notification>"),
            agent(["type": "tool_use", "input": ["command": "grep TOOLCALL"]]),
            ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "content": "TOOLOUTPUT"]]]],
            user(question), user(pasted), user("<system-reminder>REMINDER</system-reminder>"),
            user("SUBAGENT", ["isSidechain": true]), user("INJECTED", ["isMeta": true]),
        ]))
        let turns = SessionTranscript.discussion(at: log)
        XCTAssertEqual(turns.map(\.text), ["Plan the search work", "Which index?", "Mid-turn: keep it local", "and small", question, pasted])
        XCTAssertEqual(turns.map(\.role), [.user, .assistant, .user, .user, .user, .user])
        let text = SessionTranscript.discussionText(turns, agent: .claude)
        XCTAssertTrue(text.hasPrefix("## The person · 2026-12-28 21:04 UTC\n\nPlan the search work\n\n## Claude\n\nWhich index?\n\n"), text)
        XCTAssertTrue(text.contains("## Cortland · 2026-12-28 21:04 UTC\n\n" + question), text)
        for out in ["TOOLCALL", "TOOLOUTPUT", "SUBAGENT", "REMINDER", "INJECTED", "shell done"] {
            XCTAssertFalse(text.contains(out), out)
        }
        let shown = SessionTranscript.turns(at: log).map(\.text)
        XCTAssertFalse(shown.contains(question) || shown.contains(pasted) || shown.contains("and small"), "the preview is as it was")

        // Codex: each prompt once, though it's logged on two channels.
        func item(_ type: String, _ payload: [String: Any]) -> [String: Any] { ["type": type, "payload": payload] }
        func said(_ role: String, _ text: String) -> [String: Any] {
            item("response_item", ["type": "message", "role": role, "content": [["type": "input_text", "text": text]]])
        }
        let codex = try writeLog(jsonl([
            said("developer", "SETUP"), said("user", "Plan it"), item("event_msg", ["type": "user_message", "message": "Plan it"]),
            item("event_msg", ["type": "agent_message", "message": "Planned"]),
            item("response_item", ["type": "function_call", "name": "shell", "arguments": "TOOLCALL"]),
            item("response_item", ["type": "function_call_output", "output": "TOOLOUTPUT"]),
        ]), name: "codex-lead.jsonl")
        XCTAssertEqual(SessionTranscript.discussionText(SessionTranscript.discussion(at: codex), agent: .codex),
                       "## The person\n\nPlan it\n\n## Codex\n\nPlanned\n\n")

        // The cut: the start and the end, saying how much went.
        XCTAssertEqual(SessionTranscript.cutMiddle("abcdef", first: 2, last: 4), "abcdef")
        XCTAssertEqual(SessionTranscript.cutMiddle("ab" + String(repeating: "x", count: 500) + "cdef", first: 2, last: 4),
                       "ab\n\n[… 500 characters left out here …]\n\ncdef")
    }
}
