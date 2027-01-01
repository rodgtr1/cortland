import Foundation
import XCTest
@testable import CortlandIPCCore

/// Only a pane's outermost agent reports its state and telemetry
/// (`PaneAgent`): the process-tree rule, then the built helpers run by real
/// processes.
final class PaneAgentTests: XCTestCase {
    private typealias Process = PaneAgent.Process
    private let pane = "11111111-2222-4333-8444-555555555555"

    // MARK: - The rule

    /// `chain`: the hook's parent first, then each one's parent.
    private func isInner(_ chain: [Process]) -> Bool {
        PaneAgent.isInner(hookParent: 100, paneID: pane) { pid in
            let index = Int(pid) - 100
            guard chain.indices.contains(index) else { return nil }
            var process = chain[index]
            process.parent = pid + 1
            return process
        }
    }

    private func plain(group: pid_t = 1) -> Process { Process(parent: 0, group: group) }

    private func agent(_ name: String, group: pid_t = 1, script: Bool = false, pane: String? = nil) -> Process {
        Process(parent: 0, group: group, agent: name, isScript: script, paneID: pane)
    }

    func testAPanesOwnAgentIsNotInner() {
        XCTAssertFalse(isInner([agent("claude"), plain()]))
        XCTAssertFalse(isInner([plain(group: 9), agent("claude"), plain()]), "a hook run under sh -c")
        XCTAssertFalse(isInner([plain()]), "no agent at all")
    }

    func testAnAgentUnderAnotherIsInner() {
        XCTAssertTrue(isInner([agent("agy", group: 2), plain(group: 2), agent("claude"), plain()]))
        XCTAssertTrue(isInner([agent("agy"), agent("claude")]), "a different agent is never a launcher")
        XCTAssertTrue(isInner([agent("claude", group: 2), plain(group: 2), agent("claude")]), "the same agent again")
        XCTAssertTrue(isInner([agent("claude", group: 2), agent("claude")]), "with no shell left between them")
    }

    func testALauncherAndItsProgramAreOneAgent() {
        XCTAssertFalse(isInner([agent("codex"), agent("codex", script: true), plain()]))
        XCTAssertFalse(isInner([agent("codex"), plain(), agent("codex", script: true)]), "a program between them")
        XCTAssertFalse(isInner([agent("claude"), agent("claude")]), "a compiled launcher")
        XCTAssertTrue(isInner([agent("codex", group: 2), agent("codex", group: 2, script: true), plain(group: 2), agent("claude")]),
                      "one agent, but inside another")
    }

    func testTheWalkStopsAtThePane() {
        var cortland = plain()
        cortland.isCortland = true
        XCTAssertFalse(isInner([agent("claude"), plain(), cortland, agent("codex")]))
        XCTAssertFalse(isInner([agent("claude"), plain(), agent("codex", pane: "another-pane")]))
        XCTAssertTrue(isInner([agent("agy"), plain(), agent("claude", pane: pane.uppercased())]))
    }

    func testAgentsAreFoundByProgramOrScriptName() {
        func name(_ path: String, _ arguments: [String]) -> String? {
            PaneAgent.agent(path: path, arguments: arguments).map { $0.name + ($0.isScript ? " script" : "") }
        }
        XCTAssertEqual(name("/Users/me/.local/share/claude/versions/2.1.353", ["claude", "-p", "hi"]), "claude")
        XCTAssertEqual(name("/opt/bin/node", ["node", "--no-warnings", "/opt/lib/codex/bin/codex.js", "exec"]), "codex script")
        XCTAssertEqual(name("/bin/sh", ["/bin/sh", "/opt/bin/agy"]), "agy script")
        XCTAssertEqual(name("/opt/bin/node", ["pi"]), "pi")
        // How Cortland starts a pane's agent: the shell only names it.
        XCTAssertNil(name("/bin/zsh", ["-zsh", "-i", "-c", "exec \"$@\"", "-zsh", "claude"]))
        XCTAssertNil(name("/bin/bash", ["bash", "run.sh", "claude"]))
        XCTAssertNil(name("/usr/bin/vim", ["vim", "claude"]))
    }

    // MARK: - The built helpers

    private var root: URL!
    private var server: FakeControlSocket!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-pane-agent-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        server = try FakeControlSocket(path: root.appendingPathComponent("c.sock").path) { request in
            // A report's sender doesn't wait for an answer.
            let isReport = ["agent_status", "report_telemetry", "reset_telemetry"].contains(request["action"] as? String)
            return isReport ? nil : ["ok": true, "accepted": true]
        }
    }

    override func tearDown() {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    /// Runs a hook under `agents` (outermost first), each a script of that
    /// name that runs the next as a child. With `ownGroup`, each starts the
    /// next in a process group of its own, as an agent's tools do. Returns
    /// what the hook printed.
    @discardableResult
    private func runHook(_ helper: String, _ arguments: String, payload: String, under agents: [String],
                         ownGroup: Bool = true) throws -> String {
        let products = Bundle(for: PaneAgentTests.self).bundleURL.deletingLastPathComponent()
        let payloadFile = root.appendingPathComponent("payload.json")
        try payload.write(to: payloadFile, atomically: true, encoding: .utf8)
        var next = "'\(products.appendingPathComponent(helper).path)' \(arguments) < '\(payloadFile.path)'"
        for (depth, agent) in agents.enumerated().reversed() {
            let dir = root.appendingPathComponent("\(depth)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let script = dir.appendingPathComponent(agent)
            // Two commands, so the shell stays as the parent.
            try "#!/bin/sh\n\(next)\n:\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            next = (ownGroup ? "/usr/bin/perl -e 'setpgrp(0, 0); exec @ARGV' " : "") + "'\(script.path)'"
        }
        // No controlling terminal, as Claude runs hooks, so a report takes the socket.
        let process = Foundation.Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "use POSIX; POSIX::setsid(); exec '/bin/sh', '-c', $ARGV[0]", next + "\n:"]
        process.environment = ["CORTLAND_SOCKET_PATH": server.path, "CORTLAND_PANE_ID": pane, "PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: printed, as: UTF8.self)
    }

    private func requests(_ count: Int) -> [[String: Any]] {
        let deadline = Date() + 3
        while server.requests.count < count, Date() < deadline { usleep(20_000) }
        usleep(200_000)  // and no more than that
        return server.requests
    }

    func testOnlyTheOutermostAgentsStatusIsSent() throws {
        for status in ["busy", "done"] {
            try runHook("cortland-agent-status", status, payload: "{}", under: ["claude", "agy"])
            try runHook("cortland-agent-status", status, payload: "{}", under: ["claude", "claude"])
        }
        XCTAssertEqual(requests(0).count, 0)
        try runHook("cortland-agent-status", "busy", payload: "{}", under: ["claude"])
        XCTAssertEqual(requests(1).map { $0["status"] as? String }, ["busy"])
    }

    func testAnAgyToolIsGatedAndStillSaysWhatItDoes() throws {
        try runHook("cortland-agent-status", "busy",
                    payload: #"{"hookEventName":"PreToolUse","toolCall":{"id":"c1","name":"read_file"}}"#, under: ["agy"])
        let sent = try XCTUnwrap(requests(1).first)
        XCTAssertEqual(sent["status"] as? String, "gated")
        XCTAssertEqual((sent["activity"] as? [String: Any])?["kind"] as? String, "read", "\(sent)")
    }

    func testALaunchersProgramStillReports() throws {
        try runHook("cortland-agent-status", "done", payload: "{}", under: ["codex", "codex"], ownGroup: false)
        XCTAssertEqual(requests(1).map { $0["status"] as? String }, ["done"])
    }

    func testOnlyTheOutermostAgentsTelemetryIsSent() throws {
        let transcript = root.appendingPathComponent("s.jsonl")
        try (#"{"type":"assistant","message":{"id":"m1","model":"claude-opus-5-5","role":"assistant","usage":{"input_tokens":10,"output_tokens":5}}}"# + "\n")
            .write(to: transcript, atomically: true, encoding: .utf8)
        let stop = #"{"hook_event_name":"Stop","transcript_path":"\#(transcript.path)"}"#
        let start = #"{"hook_event_name":"SessionStart"}"#
        for payload in [stop, start] {
            try runHook("cortland-telemetry", "", payload: payload, under: ["agy", "claude"])
        }
        XCTAssertEqual(requests(0).count, 0)
        for payload in [stop, start] {
            try runHook("cortland-telemetry", "", payload: payload, under: ["claude"])
        }
        XCTAssertEqual(requests(2).map { $0["action"] as? String }, ["report_telemetry", "reset_telemetry"])
    }

    func testAnInnerAgentsEditsStillGoToReview() throws {
        let file = root.appendingPathComponent("a.txt")
        try "old\n".write(to: file, atomically: true, encoding: .utf8)
        let payload = #"{"hook_event_name":"PreToolUse","tool_name":"Edit","cwd":"\#(root.path)","tool_input":{"file_path":"\#(file.path)","old_string":"old","new_string":"new"}}"#
        let printed = try runHook("cortland-agent-status", "edit-gate", payload: payload, under: ["claude", "claude"])
        XCTAssertEqual(requests(1).count, 1)
        XCTAssertTrue(printed.contains("allow"), printed)
    }
}
