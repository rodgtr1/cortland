import XCTest
@testable import Cortland

/// Covers the correctness-critical `SessionRecord.resumeArgv`: the bare ARGV
/// used to launch a resume in a new tab. The verb differs by agent, and it must
/// carry no `cd` prefix (that lives in `resumeCommand`, for clipboard use).
final class SessionRecallResumeArgvTests: XCTestCase {
    private func record(agent: SessionAgent, resumeID: String) -> SessionRecord {
        SessionRecord(
            agent: agent,
            cwd: "/Users/dev/repo",
            repo: "repo",
            sessionID: "session-\(resumeID)",
            resumeID: resumeID,
            timestamp: nil,
            title: "a session",
            aiTitle: nil,
            resumeCommand: "cd /Users/dev/repo && placeholder",
            logPath: "/tmp/log.jsonl"
        )
    }

    func testClaudeResumeArgv() {
        let argv = record(agent: .claude, resumeID: "abc-123").resumeArgv
        XCTAssertEqual(argv, ["claude", "--resume", "abc-123"])
    }

    func testCodexResumeArgv() {
        let argv = record(agent: .codex, resumeID: "def-456").resumeArgv
        XCTAssertEqual(argv, ["codex", "resume", "def-456"])
    }

    func testResumeArgvCarriesNoCdPrefix() {
        // The argv must never contain a shell `cd`; the cwd is supplied out of
        // band via the new tab's working directory.
        let argv = record(agent: .claude, resumeID: "x").resumeArgv
        XCTAssertFalse(argv.contains(where: { $0.contains("cd ") }))
    }

    func testClaudeBackgroundSessionIsAttached() async throws {
        let json = """
        [{"id": "a1b2", "kind": "background", "sessionId": "session-back", "state": "running"},
         {"kind": "interactive", "pid": 1, "sessionId": "session-open", "status": "idle"},
         {"id": "-rf", "kind": "background", "sessionId": "session-dash"},
         {"id": "", "kind": "background", "sessionId": "session-noid"},
         {"id": "c3d4", "kind": "background", "sessionId": ""}]
        """
        func attach(_ sessionID: String, _ json: String) -> [String]? {
            SessionRecord.claudeAttachArgv(agentsJSON: json, sessionID: sessionID)
        }
        XCTAssertEqual(attach("session-back", json), ["claude", "attach", "a1b2"])
        for other in ["session-open", "session-unlisted", "session-dash", "session-noid", ""] {
            XCTAssertNil(attach(other, json), other)
        }
        XCTAssertNil(attach("session-back", "Not logged in"))

        // The same through a `claude` that's run, and one that can't say is resumed.
        let bin = FileManager.default.temporaryDirectory.appendingPathComponent("sk-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bin) }
        try json.write(to: bin.appendingPathComponent("agents.json"), atomically: true, encoding: .utf8)
        let list = "cat '\(bin.path)/agents.json'"
        let resume = ["claude", "--resume", "back"], path = [bin.path, "/usr/bin", "/bin"]
        for (script, wanted) in [
            ("[ \"$*\" = 'agents --json' ] && \(list)", ["claude", "attach", "a1b2"]),
            ("\(list); exit 1", resume),
            ("echo 'Not logged in'", resume),
            ("sleep 8; \(list)", resume),
        ] {
            let stub = bin.appendingPathComponent("claude")
            try "#!/bin/sh\n\(script)\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            let started = Date()
            let argv = await record(agent: .claude, resumeID: "back").claudeLaunchArgv(sandbox: nil, searchPath: { path })
            XCTAssertEqual(argv, wanted, script)
            XCTAssertLessThan(Date().timeIntervalSince(started), 5, script)
        }
        // A sandboxed tab's Claude doesn't know of it: resumed, without asking.
        let ran = bin.path + "/ran"
        try "#!/bin/sh\ntouch '\(ran)'\n\(list)\n".write(to: bin.appendingPathComponent("claude"), atomically: true, encoding: .utf8)
        var sandbox = SandboxConfig()
        for enabled in [true, false] {
            sandbox.enabled = enabled
            let argv = await record(agent: .claude, resumeID: "back").claudeLaunchArgv(sandbox: sandbox, searchPath: { path })
            XCTAssertEqual(argv, enabled ? resume : ["claude", "attach", "a1b2"])
            XCTAssertEqual(FileManager.default.fileExists(atPath: ran), !enabled)
        }
        let missing = await record(agent: .claude, resumeID: "back").claudeLaunchArgv(sandbox: nil, searchPath: { ["/nowhere"] })
        XCTAssertEqual(missing, resume)
    }
}
