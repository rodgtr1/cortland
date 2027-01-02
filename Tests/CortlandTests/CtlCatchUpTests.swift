import AppKit
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandTelemetryCore
import Darwin
import Foundation
import XCTest
@testable import Cortland

/// Section 4 of the Linux parity plan: `cortland-ctl status`, `agent-summary`,
/// `attention`, `verify --full`, the `queue` event, Claude's background
/// shells, the older-build message, and `cortland --version`. What runs
/// through cortlandd with a window or none is in DaemonControl2aTests.
final class CtlCatchUpTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-ctl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private static var products: URL { Bundle(for: CtlCatchUpTests.self).bundleURL.deletingLastPathComponent() }

    // MARK: - status: the Waybar line

    func testBarStatusOffWhenCortlandIsntRunning() {
        XCTAssertEqual(
            BarStatus.line(BarStatus.render(summary: ["working": 3], running: false)),
            #"{"alt":"off","approvals":0,"attention":0,"class":"off","done":0,"failed":0,"ready":0,"text":"","tooltip":"Cortland isn't running","working":0}"# + "\n"
        )
    }

    func testBarStatusIdleWithNoAgents() {
        XCTAssertEqual(
            BarStatus.line(BarStatus.render(summary: ["working": 0, "ready": 0, "done": 0, "failed": 0, "approvals": 0, "agents": []], running: true)),
            #"{"alt":"idle","approvals":0,"attention":0,"class":"idle","done":0,"failed":0,"ready":0,"text":"","tooltip":"No agents running","working":0}"# + "\n"
        )
    }

    func testBarStatusNeedsYouFirstThenWorkingThenFinished() {
        let summary: [String: Any] = [
            "working": 2, "ready": 1, "done": 1, "failed": 2, "approvals": 1,
            "agents": [
                ["state": "working", "tab": "api (main)", "since_s": 42],
                ["state": "done", "name": "impl", "tab": "x", "agent": "opus-4.8", "since_s": 3700],
                ["state": "ready", "tab": "", "since_s": 125],
                ["state": "working", "name": "lint", "since_s": 59.9],
            ],
        ]
        let status = BarStatus.render(summary: summary, running: true)
        XCTAssertEqual(status["text"] as? String, "●2 ◐2")
        XCTAssertEqual(status["alt"] as? String, "attention")
        XCTAssertEqual(status["class"] as? String, "attention")
        XCTAssertEqual(status["attention"] as? Int, 2)
        XCTAssertEqual(status["tooltip"] as? String, """
        1 edit waiting for review
        Needs you: Agent · 2m
        Working: api (main) · 42s
        Working: lint · 59s
        Finished: impl (opus-4.8) · 1h 1m
        2 failed commands
        """)
        // Working only, then finished only.
        XCTAssertEqual(BarStatus.render(summary: ["working": 1], running: true)["alt"] as? String, "working")
        XCTAssertEqual(BarStatus.render(summary: ["done": 1], running: true)["alt"] as? String, "done")
        XCTAssertEqual(BarStatus.render(summary: ["approvals": 2], running: true)["tooltip"] as? String,
                       "2 edits waiting for review")
    }

    // MARK: - An older Cortland

    func testStaleServerMessageNamesBothBuilds() {
        XCTAssertEqual(
            StaleServer.error("Unknown command: agent_summary", runningBuild: "0.13.0 (40)", ownBuild: "0.14.0 (41)"),
            "The running Cortland (build 0.13.0 (40)) is older than this cortland-ctl (build 0.14.0 (41)) and doesn't know agent_summary. Restart Cortland (quit it and open it again) to run the version you installed."
        )
        XCTAssertEqual(
            StaleServer.error("Unknown command: focus_attention", runningBuild: "", ownBuild: "0.14.0"),
            "The running Cortland (an older build) is older than this cortland-ctl (build 0.14.0) and doesn't know focus_attention. Restart Cortland (quit it and open it again) to run the version you installed."
        )
        // The same build, an unknown own build, and any other error say nothing.
        XCTAssertNil(StaleServer.error("Unknown command: x", runningBuild: "0.14.0", ownBuild: "0.14.0"))
        XCTAssertNil(StaleServer.error("Unknown command: x", runningBuild: "0.13.0", ownBuild: ""))
        XCTAssertNil(StaleServer.error("Pane not found", runningBuild: "0.13.0", ownBuild: "0.14.0"))
    }

    // MARK: - The queue event

    func testQueueEventShape() throws {
        let at = Date(timeIntervalSince1970: 1_797_021_667.123)
        let plain = ControlEvents.queue(root: "/Users/u/src/app", at: at)
        XCTAssertEqual(plain, [
            "type": .string("queue"),
            "root": .string("/Users/u/src/app"),
            "repo": .string("app"),
            "at": .string("2026-12-11T20:41:07Z"),
        ])
        let needs: [String: JSONValue] = [
            "id": .string("q1a2b"), "title": .string("Parser"), "state": .string("blocked"),
            "kind": .string("question"), "reason": .string("Which file holds the grammar?"),
            "repo": .string("app"), "pane": .string("0b6f3c1e"),
        ]
        let withNeeds = ControlEvents.queue(root: "/Users/u/src/app", needs: needs, at: at)
        XCTAssertEqual(withNeeds["needs"], .object(needs))
        XCTAssertNil(withNeeds["pane_id"])
        // An empty needs is left out.
        XCTAssertNil(ControlEvents.queue(root: "/r", needs: [:], at: at)["needs"])
    }

    func testQueueEventReachesTypeFilteredSubscribersAndNeverPaneFilteredOnes() {
        let queue = ControlEvents.queue(root: "/r/app")
        XCTAssertTrue(ControlEvents.matches(queue, paneFilter: nil, typeFilter: nil))
        XCTAssertTrue(ControlEvents.matches(queue, paneFilter: "", typeFilter: "queue"))
        XCTAssertFalse(ControlEvents.matches(queue, paneFilter: nil, typeFilter: "agent_state"))
        XCTAssertFalse(ControlEvents.matches(queue, paneFilter: "0b6f3c1e", typeFilter: "queue"))
        let state: [String: JSONValue] = ["type": .string("agent_state"), "pane_id": .string("p1")]
        XCTAssertTrue(ControlEvents.matches(state, paneFilter: "p1", typeFilter: "agent_state"))
        XCTAssertFalse(ControlEvents.matches(state, paneFilter: "p2", typeFilter: nil))
        XCTAssertFalse(ControlEvents.matches(state, paneFilter: nil, typeFilter: "queue"))
    }

    // MARK: - Claude's background shells

    func testClaudeStopWithABackgroundShellStaysBusy() {
        let stop: [String: Any] = ["hook_event_name": "Stop", "transcript_path": "/u/.claude/projects/p/s.jsonl"]
        XCTAssertEqual(AgentStatusReport.claudeStatus(requested: .done, payload: stop, hasBackgroundShell: { true }), .busy)
        XCTAssertEqual(AgentStatusReport.claudeStatus(requested: .done, payload: stop, hasBackgroundShell: { false }), .done)
        // Only Claude's Stop is checked: no transcript_path, agy's stop, or another status.
        var asked = false
        let check = { () -> Bool in asked = true; return true }
        XCTAssertEqual(AgentStatusReport.claudeStatus(requested: .done, payload: [:], hasBackgroundShell: check), .done)
        XCTAssertEqual(AgentStatusReport.claudeStatus(
            requested: .done, payload: ["transcript_path": "x", "terminationReason": "COMPLETED"], hasBackgroundShell: check), .done)
        XCTAssertEqual(AgentStatusReport.claudeStatus(requested: .ready, payload: stop, hasBackgroundShell: check), .ready)
        // A turn ended by an API error is done, background shell or not.
        let failure: [String: Any] = ["hook_event_name": "StopFailure", "transcript_path": "/u/.claude/projects/p/s.jsonl",
                                      "error": "server_error"]
        XCTAssertEqual(AgentStatusReport.claudeStatus(requested: .done, payload: failure, hasBackgroundShell: check), .done)
        XCTAssertFalse(asked)
    }

    /// A real process tree: an "agent" whose child shell sources a Claude
    /// shell snapshot, as a background Bash call does, and a hook run under
    /// `sh -c` beneath the agent.
    func testBackgroundShellIsFoundThroughTheHooksShell() throws {
        let snapshot = root.appendingPathComponent("shell-snapshots/snapshot-zsh-1.sh")
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The child: `sh -c 'sleep 30; true' <snapshot>` carries the snapshot
        // in its argv (two commands, so the shell can't exec sleep in its place).
        agent.arguments = ["-c", "/bin/sh -c 'sleep 30; true' '\(snapshot.path)' & exec /bin/sleep 30"]
        try agent.run()
        defer { agent.terminate(); agent.waitUntilExit() }
        try waitUntil("the background shell starts") { ClaudeBackgroundShell.hasSnapshotChild(agent.processIdentifier) }
        // The agent's own name isn't a shell (it exec'd sleep), so a hook's
        // parent that is the agent stops there.
        XCTAssertTrue(ClaudeBackgroundShell.isRunning(hookParent: agent.processIdentifier))

        let quiet = Process()
        quiet.executableURL = URL(fileURLWithPath: "/bin/sh")
        quiet.arguments = ["-c", "/bin/sh -c 'sleep 30; true' plain-argument & exec /bin/sleep 30"]
        try quiet.run()
        defer { quiet.terminate(); quiet.waitUntilExit() }
        usleep(200_000)
        XCTAssertFalse(ClaudeBackgroundShell.hasSnapshotChild(quiet.processIdentifier))
        XCTAssertFalse(ClaudeBackgroundShell.isRunning(hookParent: quiet.processIdentifier))
    }

    /// The built helper, run as Claude runs a Stop hook (no tty, payload on
    /// stdin, under `sh -c`) by an agent with a background shell, reports
    /// `busy` over the socket.
    func testHelperReportsBusyForClaudeStopWithABackgroundShell() throws {
        let server = try FakeControlSocket(path: root.appendingPathComponent("c.sock").path) { _ in nil }
        defer { server.stop() }
        let helper = Self.products.appendingPathComponent("cortland-agent-status").path
        let snapshot = root.appendingPathComponent("shell-snapshots/snapshot-zsh-2.sh").path
        let payload = #"{"hook_event_name":"Stop","transcript_path":"/x/s.jsonl"}"#
        // The "agent": a process that isn't a shell, in a session of its own
        // with no controlling tty (as Claude runs hooks, so the report takes
        // the socket), with a background shell or not, running the Stop hook
        // under `sh -c`.
        let agentScript = root.appendingPathComponent("agent.pl")
        try #"""
        use POSIX;
        POSIX::setsid();
        my ($helper, $snapshot, $payload, $bg) = @ARGV;
        my $pid = 0;
        if ($bg) {
            $pid = fork();
            if ($pid == 0) { exec "/bin/sh", "-c", "sleep 30; true", $snapshot; }
            select(undef, undef, undef, 0.3);
        }
        open(my $hook, "|-", "/bin/sh", "-c", "'$helper' done") or die;
        print $hook $payload;
        close($hook);
        kill 'TERM', $pid if $pid;
        """#.write(to: agentScript, atomically: true, encoding: .utf8)
        func stop(background: Bool) throws {
            let agent = Process()
            agent.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            agent.arguments = [agentScript.path, helper, snapshot, payload, background ? "1" : ""]
            agent.environment = ["CORTLAND_SOCKET_PATH": server.path, "CORTLAND_PANE_ID": "11111111-2222-4333-8444-555555555555",
                                 "PATH": "/usr/bin:/bin"]
            agent.standardInput = FileHandle.nullDevice
            try agent.run()
            agent.waitUntilExit()
        }
        try stop(background: true)
        try stop(background: false)
        try waitUntil("both reports arrive") { server.requests.count == 2 }
        XCTAssertEqual(server.requests.map { $0["status"] as? String }, ["busy", "done"])
    }

    // MARK: - cortland --version

    func testVersionOption() throws {
        XCTAssertNil(VersionOption.answer(["Cortland"]))
        XCTAssertNil(VersionOption.answer(["Cortland", "-NSDocumentRevisionsDebugMode", "YES"]))
        let app = root.appendingPathComponent("Cortland.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let plist: NSDictionary = ["CFBundleShortVersionString": "0.14.0", "CFBundleVersion": "41", "CFBundleIdentifier": "test.cortland.\(UUID())"]
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: app))
        XCTAssertEqual(VersionOption.answer(["Cortland", "--version"], bundle: bundle), "cortland 0.14.0")
        XCTAssertEqual(VersionOption.answer(["cortland", "-v"], bundle: bundle), "cortland 0.14.0")
        let bare = try XCTUnwrap(Bundle(url: root))
        XCTAssertEqual(VersionOption.answer(["cortland", "--version"], bundle: bare), "cortland dev")
    }

    /// The built app answers and exits without starting AppKit: no window
    /// server connection, so it is quick even with no display.
    func testBuiltAppAnswersVersionBeforeAnyWindow() throws {
        let app = Process()
        app.executableURL = Self.products.appendingPathComponent("Cortland")
        app.arguments = ["--version"]
        app.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        app.standardOutput = out
        app.standardError = FileHandle.nullDevice
        let started = Date()
        try app.run()
        app.waitUntilExit()
        XCTAssertEqual(app.terminationStatus, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        let line = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(line, "cortland dev\n")
        // It never got as far as Cortland's own folders.
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Library").path))
    }

    // MARK: - cortland-ctl against a stand-in Cortland

    func testCtlSendsTheLinuxRequestsAndPrintsTheirResults() throws {
        let server = try FakeControlSocket(path: root.appendingPathComponent("c.sock").path) { request in
            switch request["action"] as? String {
            case "agent_summary":
                return ["ok": true, "result": ["agents": [["pane_id": "p1", "state": "ready", "title": "Parser",
                                                           "question": ["text": "Proceed?", "choices": []]]]]]
            case "focus_attention": return ["ok": true, "result": ["pane_id": "p1"]]
            case "verify_run": return ["ok": true, "result": ["root": "/r", "status": "done", "passed": 1, "failed": 0]]
            default: return ["ok": false, "error": "Unknown command: x"]
            }
        }
        defer { server.stop() }

        let summary = try runCtl(["agent-summary"], socket: server.path)
        XCTAssertEqual(summary.code, 0)
        let agents = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(summary.out.utf8)) as? [[String: Any]])
        XCTAssertEqual(agents.first?["title"] as? String, "Parser")
        XCTAssertEqual(try runCtl(["agent-summary", "impl"], socket: server.path).code, 0)
        let tooMany = try runCtl(["agent-summary", "a", "b"], socket: server.path)
        XCTAssertEqual(tooMany.code, 1)
        XCTAssertEqual(tooMany.err, "agent-summary takes at most one pane\n")

        XCTAssertEqual(try runCtl(["attention"], socket: server.path).code, 0)

        let verify = try runCtl(["verify", "--full", "--wait", "--pane", "p1"], socket: server.path)
        XCTAssertEqual(verify.code, 0)
        let full = try runCtl(["verify", "--full"], socket: server.path, extraEnv: ["CORTLAND_PANE_ID": "p9"])
        XCTAssertEqual(full.code, 0)
        XCTAssertEqual(try runCtl(["verify", "--quick"], socket: server.path).err,
                       "verify supports only --pane <pane>, --full and --wait\n")

        let sent = server.requests
        XCTAssertEqual(sent.count, 5)
        XCTAssertEqual(sent[0] as NSDictionary, ["action": "agent_summary"])
        XCTAssertEqual(sent[1] as NSDictionary, ["action": "agent_summary", "pane_id": "impl"])
        XCTAssertEqual(sent[2] as NSDictionary, ["action": "focus_attention"])
        XCTAssertEqual(sent[3] as NSDictionary, ["action": "verify_run", "wait": true, "full": true, "pane_id": "p1"])
        XCTAssertEqual(sent[4] as NSDictionary, ["action": "verify_run", "wait": false, "full": true, "pane_id": "p9"])
    }

    /// Nothing is sent for any of these, whether Cortland runs or not.
    func testCtlHelpPrintsHelpAndSendsNothing() throws {
        let server = try FakeControlSocket(path: root.appendingPathComponent("c.sock").path) { _ in ["ok": true, "result": [:]] }
        defer { server.stop() }
        let usage = try runCtl([], socket: server.path)
        XCTAssertEqual(usage.code, 1)
        XCTAssertTrue(usage.out.hasPrefix("Usage: cortland-ctl <command>\n  ping | "), usage.out)
        let report = "  ask <text | -> | report <text | -> [--claims <file | ->]\n"
        let answer = "  queue answer <id> [--for <key>] <answer | ->\n"
        // What it asks, and what its help starts with after the usage line; nil: all of it.
        let cases: [([String], String?)] = [
            (["--help"], nil), (["-h"], nil), (["help"], nil),
            (["report", "--help"], report), (["ask", "-h"], report),
            (["report", "--claims", "-", "--help"], report),
            (["send", "reviewer", "--help"], "  send <pane> <message> "),
            (["queue", "answer", "--help"], answer),
            (["queue", "answer", "q7k2m", "--for", "k1", "--help"], answer),
            (["queue", "--repo", "/r", "answer", "q7k2m", "-h"], answer),
            (["queue", "verdict", "q7k2m", "accept", "--claims", "-", "--help"], "  queue verdict <id> "),
            (["queue", "add", "--ready", "--title", "T", "-h"], "  queue add \"<spec>\" "),
            (["pane", "split", "-h"], "  pane split <pane> "),
            (["pane", "rename", "p1", "--help"], "  pane rename <pane> "),
            (["task", "note", "t1", "--help"], "  task status [task] | note "),
            (["run", "--help"], "  run [--name n] "),
            (["status", "-h"], "  status [--follow] "),
            (["events", "--help"], "  events [--follow] "),
            (["wait", "event", "--help"], "  wait event "),
            (["proof", "--help"], "  … | proof "),
            (["approval", "--help"], nil),
        ]
        for socket in [server.path, root.appendingPathComponent("none.sock").path] {
            for (args, start) in cases {
                let help = try runCtl(args, socket: socket)
                XCTAssertEqual(help.code, 0, "\(args)")
                XCTAssertEqual(help.err, "", "\(args)")
                guard let start else {
                    XCTAssertEqual(help.out, usage.out, "\(args)")
                    continue
                }
                XCTAssertTrue(help.out.hasPrefix("Usage: cortland-ctl <command>\n" + start), "\(args): \(help.out)")
                XCTAssertLessThan(help.out.count, usage.out.count / 2, "\(args)")
                for line in help.out.split(separator: "\n") { XCTAssertTrue(usage.out.contains(line), "\(line)") }
            }
        }
        // Its description, which it shares with the command listed after it.
        XCTAssertTrue(try runCtl(["queue", "answer", "-h"], socket: server.path).out.contains("--for: the question it's for"))
        XCTAssertEqual(server.requests.count, 0)
    }

    func testCtlStillSendsHelpThatIsntForIt() throws {
        let server = try FakeControlSocket(path: root.appendingPathComponent("c.sock").path) { _ in ["ok": true, "result": [:]] }
        defer { server.stop() }
        let sends: [([String], String, Any)] = [
            (["report", "--help now works"], "text", "--help now works"),
            (["run", "--", "tool", "--help"], "command", ["tool", "--help"]),
            (["run", "--", "--help"], "command", ["--help"]),
            (["task", "spawn", "t1", "--", "codex", "--help"], "command", ["codex", "--help"]),
            (["pane", "split", "p1", "--exec", "tool", "--help"], "command", ["tool", "--help"]),
            (["pane", "send-text", "p1", "--help"], "text", "--help"),
            (["pane", "run", "p1", "--help"], "text", "--help"),
            (["report", "-"], "text", "--help"),
        ]
        for (args, _, _) in sends {
            let ran = try runCtl(args, socket: server.path, extraEnv: ["CORTLAND_PANE_ID": "p9"], stdin: "--help")
            XCTAssertEqual(ran.code, 0, "\(args): \(ran.err)")
            XCTAssertFalse(ran.out.contains("Usage:"), "\(args)")
        }
        let sent = server.requests
        XCTAssertEqual(sent.count, sends.count)
        for (request, (args, key, value)) in zip(sent, sends) {
            XCTAssertEqual(request[key] as? NSObject, value as? NSObject, "\(args)")
        }
    }

    func testCtlAsksForASandbox() throws {
        let server = try FakeControlSocket(path: root.appendingPathComponent("c.sock").path) { _ in ["ok": true, "result": [:]] }
        defer { server.stop() }
        for args in [["split", "p1", "--sandbox"], ["split", "p1", "--no-network"], ["split", "p1"],
                     ["sandbox-info"], ["sandbox-info", "p2"]] {
            let ran = try runCtl(["pane"] + args, socket: server.path, extraEnv: ["CORTLAND_PANE_ID": "p9"])
            XCTAssertEqual(ran.code, 0, ran.err)
        }
        let split: [String: Any] = ["action": "pane_split", "pane_id": "p1", "direction": "right", "focus": true]
        let sent = server.requests
        XCTAssertEqual(sent.count, 5)
        XCTAssertEqual(sent[0] as NSDictionary, split.merging(["sandbox": true]) { $1 } as NSDictionary)
        XCTAssertEqual(sent[1] as NSDictionary, split.merging(["sandbox": true, "sandbox_network": false]) { $1 } as NSDictionary)
        XCTAssertEqual(sent[2] as NSDictionary, split as NSDictionary)
        XCTAssertEqual(sent[3] as NSDictionary, ["action": "pane_sandbox_info", "pane_id": "p9"])
        XCTAssertEqual(sent[4] as NSDictionary, ["action": "pane_sandbox_info", "pane_id": "p2"])
    }

    func testCtlSaysRestartCortlandWhenAnOlderBuildIsRunning() throws {
        let server = try FakeControlSocket(path: root.appendingPathComponent("c.sock").path) { request in
            if request["action"] as? String == "ping" { return ["ok": true, "result": ["build_id": "0.13.0 (40)"]] }
            return ["ok": false, "error": "Unknown command: \(request["action"] as? String ?? "")"]
        }
        defer { server.stop() }
        let stale = try runCtl(["agent-summary"], socket: server.path, extraEnv: ["CORTLAND_DAEMON_BUILD_ID": "0.14.0 (41)"])
        XCTAssertEqual(stale.code, 1)
        XCTAssertEqual(stale.err, "The running Cortland (build 0.13.0 (40)) is older than this cortland-ctl (build 0.14.0 (41)) and doesn't know agent_summary. Restart Cortland (quit it and open it again) to run the version you installed.\n")
        // The same build: the error as it came.
        let same = try runCtl(["attention"], socket: server.path, extraEnv: ["CORTLAND_DAEMON_BUILD_ID": "0.13.0 (40)"])
        XCTAssertEqual(same.err, "Unknown command: focus_attention\n")
    }

    /// After the events stream refuses it, `status --follow` waits about 3 s
    /// before asking again rather than spinning.
    func testStatusFollowBacksOffAfterARefusal() throws {
        let server = try FakeControlSocket(path: root.appendingPathComponent("c.sock").path) { request in
            if request["action"] as? String == "events" { return ["ok": false, "error": "Too many event subscribers"] }
            return ["ok": true, "result": ["working": 1, "ready": 0, "done": 0, "failed": 0, "approvals": 0,
                                           "agents": [["state": "working", "tab": "app", "since_s": 5]]]]
        }
        defer { server.stop() }
        let ctl = Process()
        ctl.executableURL = Self.products.appendingPathComponent("cortland-ctl")
        ctl.arguments = ["status", "--follow"]
        ctl.environment = ["CORTLAND_SOCKET_PATH": server.path, "HOME": root.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        ctl.standardOutput = out
        let lines = LineCollector(out)
        try ctl.run()
        defer { ctl.terminate(); ctl.waitUntilExit() }

        try waitUntil("the first refusal") { server.requests.filter { $0["action"] as? String == "events" }.count == 1 }
        usleep(2_000_000)
        XCTAssertEqual(server.requests.filter { $0["action"] as? String == "events" }.count, 1, "no retry within 2 s")
        try waitUntil("a retry after about 3 s", timeout: 5) {
            server.requests.filter { $0["action"] as? String == "events" }.count == 2
        }
        // Nothing changed, so still one line.
        XCTAssertEqual(lines.lines, [#"{"alt":"working","approvals":0,"attention":0,"class":"working","done":0,"failed":0,"ready":0,"text":"◐1","tooltip":"Working: app · 5s","working":1}"#])
    }

    // MARK: - The window's side

    func testParsesTheNewWindowCommands() throws {
        func parse(_ json: String) throws -> IPCCommandType.ParseResult {
            IPCCommandType.parse(try JSONDecoder().decode(IPCCommand.self, from: Data(json.utf8)))
        }
        guard case .command(.agentSummary(nil)) = try parse(#"{"action":"agent_summary"}"#) else { return XCTFail() }
        guard case .command(.agentSummary(.reference("impl"))) = try parse(#"{"action":"agent_summary","pane_id":"impl"}"#) else { return XCTFail() }
        guard case .invalidArguments = try parse(#"{"action":"agent_summary","pane_id":" "}"#) else { return XCTFail() }
        guard case .command(.focusAttention) = try parse(#"{"action":"focus_attention"}"#) else { return XCTFail() }
    }

    func testResultKeysOnTheWire() throws {
        var result = IPCResult()
        result.buildID = "0.14.0"
        result.paneID = ""
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
        XCTAssertEqual(json as NSDictionary, ["build_id": "0.14.0", "pane_id": ""])
        var agent = IPCAgentInfo(paneID: "p", tabID: "t", tab: "app", agent: nil, state: "ready", sinceS: 1, costUSD: nil, worktree: nil)
        agent.lastMessage = "Done."
        agent.question = IPCAgentQuestion(text: "Proceed?", choices: [.init(key: "1", label: "Yes")])
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as? [String: Any])
        XCTAssertEqual(row["last_message"] as? String, "Done.")
        XCTAssertEqual(row["question"] as? NSDictionary, ["text": "Proceed?", "choices": [["key": "1", "label": "Yes"]]])
        XCTAssertNil(row["title"])
    }

    func testAttentionOrder() {
        let ids = ["a", "b", "c", "d"]
        func next(_ states: [String: AgentState], failed: Set<String> = [], from: String?, bar: Bool = true) -> String? {
            AttentionOrder.next(ids: ids, states: states, failed: failed, from: from, fromBar: bar)
        }
        // Ready first, after the current pane, wrapping.
        XCTAssertEqual(next(["a": .ready, "b": .working, "d": .ready], from: "b"), "d")
        XCTAssertEqual(next(["a": .ready, "b": .working, "d": .ready], from: "d"), "a")
        // From the bar: working before failed and done.
        XCTAssertEqual(next(["b": .done, "c": .working], failed: ["a"], from: "d"), "c")
        // In the window: failed, then done, then working.
        XCTAssertEqual(next(["b": .done, "c": .working], failed: ["a"], from: "d", bar: false), "a")
        // From the bar, the current pane counts when it's the only one working.
        XCTAssertEqual(next(["a": .working, "b": .done], from: "a"), "a")
        XCTAssertEqual(next(["a": .working], from: "a", bar: false), nil)
        XCTAssertNil(next([:], from: "a"))
        XCTAssertNil(AttentionOrder.next(ids: [String](), states: [:], failed: [], from: nil, fromBar: true))
    }

    // MARK: - The question parser (Linux's fixtures)

    func testQuestionParserFixtures() throws {
        let claude = try XCTUnwrap(AgentQuestion.parse("""
        ╭──────────────────────────────────────────────────────────────────╮
        │ Bash command                                                     │
        │                                                                  │
        │   rm -rf build/                                                  │
        │   Remove build directory                                         │
        │                                                                  │
        │ Do you want to proceed?                                          │
        │ ❯ 1. Yes                                                         │
        │   2. Yes, and don't ask again for rm commands in /repo           │
        │   3. No                                                          │
        │                                                                  │
        │ Esc to cancel · Tab to amend                                     │
        ╰──────────────────────────────────────────────────────────────────╯

        """))
        XCTAssertEqual(claude.text, "Do you want to proceed?")
        XCTAssertEqual(claude.detail, "Bash command\n\nrm -rf build/\nRemove build directory")
        XCTAssertEqual(claude.choices, [
            .init(key: "1", label: "Yes"),
            .init(key: "2", label: "Yes, and don't ask again for rm commands in /repo"),
            .init(key: "3", label: "No"),
        ])

        let codex = try XCTUnwrap(AgentQuestion.parse("""
        Would you like to run the following command?

          $ git push origin main

        › 1. Yes, proceed (y)
          2. Yes, and don't ask again for commands that start with `git push` (p)
          3. No, and tell Codex what to do differently (esc)

        Press enter to confirm or esc to cancel

        """))
        XCTAssertEqual(codex.text, "Would you like to run the following command?")
        XCTAssertEqual(codex.detail, "$ git push origin main")
        XCTAssertEqual(codex.choices, [
            .init(key: "1", label: "Yes, proceed (y)"),
            .init(key: "2", label: "Yes, and don't ask again for commands that start with `git push` (p)"),
            .init(key: "3", label: "No, and tell Codex what to do differently (esc)"),
        ])

        let multi = try XCTUnwrap(AgentQuestion.parse("""
        Earlier scrollback that must not leak into detail
        ╭──────────────────────────────────────────────────────────────────╮
        │ Bash command                                                     │
        │                                                                  │
        │                                                                  │
        │   git add -A                                                     │
        │   git commit -m "ship it"                                        │
        │   git push origin main                                           │
        │                                                                  │
        │   Stage, commit, and push all changes                            │
        │                                                                  │
        │ Do you want to proceed?                                          │
        │ ❯ 1. Yes                                                         │
        │   2. No                                                          │
        ╰──────────────────────────────────────────────────────────────────╯

        """))
        XCTAssertEqual(multi.text, "Do you want to proceed?")
        XCTAssertEqual(multi.detail, "Bash command\n\ngit add -A\ngit commit -m \"ship it\"\ngit push origin main\n\nStage, commit, and push all changes")
        XCTAssertEqual(multi.choices.count, 2)

        let noDetail = try XCTUnwrap(AgentQuestion.parse("""
        ╭─────────────────────────╮
        │ Do you want to proceed? │
        │ ❯ 1. Yes                │
        │   2. No                 │
        ╰─────────────────────────╯

        """))
        XCTAssertEqual(noDetail.text, "Do you want to proceed?")
        XCTAssertEqual(noDetail.detail, "")

        // A numbered list in ordinary output, with no choice cursor.
        XCTAssertNil(AgentQuestion.parse("""
        What changed?
        1. Added the parser in src/agentquestion.cpp
        2. Wired agent_summary into src/automation.cpp
        3. Added unit and socket tests

        ❯ \n
        """))
        // A blockquoted list: a cursor on every line.
        XCTAssertNil(AgentQuestion.parse("Notes:\n> 1. First item\n> 2. Second item\n"))
        // Numbers that skip.
        XCTAssertNil(AgentQuestion.parse("Proceed?\n❯ 1. Yes\n  3. No\n"))
        // Choices with nothing asking above them.
        XCTAssertNil(AgentQuestion.parse("❯ 1. Yes\n  2. No\n"))
        // CRLF line ends.
        XCTAssertEqual(AgentQuestion.parse("Proceed?\r\n❯ 1. Yes\r\n  2. No\r\n")?.choices.count, 2)
    }

    // MARK: - Helpers

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return }
            usleep(20_000)
        }
        XCTFail("Timed out waiting for: \(what)")
    }

    private func runCtl(_ args: [String], socket: String, extraEnv: [String: String] = [:], stdin: String = "") throws
        -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = Self.products.appendingPathComponent("cortland-ctl")
        p.arguments = args
        p.environment = ["CORTLAND_SOCKET_PATH": socket, "HOME": root.path, "PATH": "/usr/bin:/bin"]
            .merging(extraEnv) { $1 }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let given = Pipe()
        p.standardInput = given
        try p.run()
        given.fileHandleForWriting.write(Data(stdin.utf8))
        try given.fileHandleForWriting.close()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }
}

/// The window's `agent_summary` with a live pane: a ready agent's question
/// from its screen, its session's title and last reply, its repository.
@MainActor
final class AgentSummaryWindowTests: XCTestCase {
    private final class FakeHost: AutomationHost {
        var tabs: [TabModel]
        let controller = PaneSplitController(config: Config())
        var raised: [(UUID?, Bool)] = []
        init(tabs: [TabModel]) { self.tabs = tabs }
        var automationTabs: [TabModel] { tabs }
        var activeAutomationTabID: UUID? { tabs.first?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) {}
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        func automationRaiseAttention(paneID: UUID?, approvals: Bool) { raised.append((paneID, approvals)) }
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private final class Box: @unchecked Sendable {
        var response: IPCResponse?
    }

    private var root: URL!
    private var terminal: TerminalViewController?

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("summary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        terminal?.terminateProcess()
        try? FileManager.default.removeItem(at: root)
    }

    private func send(_ command: IPCCommandType, to coordinator: AutomationCoordinator) -> IPCResponse? {
        let box = Box()
        let answered = expectation(description: "answered")
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: command, onClientDisconnect: { _ in }) {
            box.response = $0
            answered.fulfill()
        }
        wait(for: [answered], timeout: 10)
        return box.response
    }

    func testAgentSummaryCarriesTitleRepoLastMessageAndQuestion() throws {
        // A repository, a subfolder the pane is in, and the session's log.
        let repo = root.appendingPathComponent("parser-repo")
        let sub = repo.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", repo.path]
        try git.run()
        git.waitUntilExit()
        let log = root.appendingPathComponent("session.jsonl")
        try """
        {"type":"user","message":{"role":"user","content":"Fix the parser"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"  I'll delete the build folder first.  "}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"   "}]}}

        """.write(to: log, atomically: true, encoding: .utf8)

        let prompt = root.appendingPathComponent("prompt.txt")
        try "Bash command\n\n  rm -rf build/\n\nDo you want to proceed?\n\u{276F} 1. Yes\n  2. No\n".write(to: prompt, atomically: true, encoding: .utf8)

        let tab = TabModel()
        tab.title = "parser"
        let pane = PaneModel()
        tab.addPane(pane)
        let idle = PaneModel()
        tab.addPane(idle)
        let host = FakeHost(tabs: [tab])
        let coordinator = AutomationCoordinator(host: host)
        let script = root.appendingPathComponent("agent.sh")
        // After the pane has its size, scrolled to the bottom, where agents
        // draw their prompts (the screen read covers the bottom rows).
        try "#!/bin/sh\nsleep 0.5\nprintf '\\n%.0s' $(seq 1 80)\ncat '\(prompt.path)'\nexec cat\n"
            .write(to: script, atomically: true, encoding: .utf8)
        pane.createTerminalViewController(config: Config(), command: ["/bin/sh", script.path])
        let terminal = try XCTUnwrap(pane.terminalViewController)
        self.terminal = terminal
        // A window gives the terminal its columns: with none it is 2 wide.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = terminal.view
        terminal.view.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let shown = expectation(description: "the prompt is on screen")
        func poll() {
            if terminal.visibleScreenText().contains("2. No") { return shown.fulfill() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
        }
        poll()
        wait(for: [shown], timeout: 10)
        pane.currentDirectory = sub.path
        pane.gitBranch = "fix-parser"
        pane.sessionTitle = "Fix the parser"
        pane.agentState = .ready
        coordinator.paneSessionLog[pane.id] = log.path

        let response = try XCTUnwrap(send(.agentSummary(paneID: nil), to: coordinator))
        XCTAssertTrue(response.ok)
        let agents = try XCTUnwrap(response.result?.agents)
        XCTAssertEqual(agents.count, 1, "the idle pane isn't listed")
        let agent = try XCTUnwrap(agents.first)
        XCTAssertEqual(agent.paneID, pane.id.uuidString.lowercased())
        XCTAssertEqual(agent.state, "ready")
        XCTAssertEqual(agent.title, "Fix the parser")
        XCTAssertEqual(agent.cwd, sub.path)
        XCTAssertEqual(agent.repo, "parser-repo")
        XCTAssertEqual(agent.branch, "fix-parser")
        XCTAssertEqual(agent.lastMessage, "I'll delete the build folder first.")
        XCTAssertEqual(agent.question, IPCAgentQuestion(
            text: "Do you want to proceed?", detail: "Bash command\n\nrm -rf build/",
            choices: [.init(key: "1", label: "Yes"), .init(key: "2", label: "No")]))

        // Named, an idle pane is summarized too; it has no question.
        let one = try XCTUnwrap(send(.agentSummary(paneID: .id(idle.id)), to: coordinator))
        XCTAssertEqual(one.result?.agents?.map(\.state), ["idle"])
        XCTAssertNil(one.result?.agents?.first?.question)
        let missing = try XCTUnwrap(send(.agentSummary(paneID: .id(UUID())), to: coordinator))
        XCTAssertEqual(missing.error, "Pane not found")

        // A working agent has no question even with one on screen.
        pane.agentState = .working
        let working = try XCTUnwrap(send(.agentSummary(paneID: nil), to: coordinator))
        XCTAssertNil(working.result?.agents?.first?.question)
    }

    func testAttentionRaisesTheNextAgentNeedingYou() throws {
        let tab = TabModel()
        tab.title = "app"
        let first = PaneModel(), second = PaneModel(), third = PaneModel()
        tab.addPane(first)
        tab.addPane(second)
        tab.addPane(third)
        tab.activePaneIndex = 0
        let host = FakeHost(tabs: [tab])
        let coordinator = AutomationCoordinator(host: host)

        // Nothing wants you: the window still comes forward, on no pane.
        XCTAssertEqual(send(.focusAttention, to: coordinator)?.result?.paneID, "")
        XCTAssertEqual(host.raised.count, 1)
        XCTAssertNil(host.raised[0].0)

        second.agentState = .working
        third.agentState = .ready
        XCTAssertEqual(send(.focusAttention, to: coordinator)?.result?.paneID, third.id.uuidString.lowercased())
        XCTAssertEqual(host.raised.last?.0, third.id)

        // The focused pane, when it's the one waiting, is raised itself.
        first.agentState = .ready
        XCTAssertEqual(send(.focusAttention, to: coordinator)?.result?.paneID, first.id.uuidString.lowercased())
    }
}

/// Stands in for Cortland's control socket: one JSON request per connection,
/// answered by `reply` (nil: hang up without answering), each request kept.
final class FakeControlSocket: @unchecked Sendable {
    let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var received: [[String: Any]] = []
    private var stopped = false

    var requests: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    init(path: String, reply: @escaping @Sendable ([String: Any]) -> [String: Any]?) throws {
        self.path = path
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            path.utf8CString.withUnsafeBytes { raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(raw.count - 1))) }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let listener = fd
        Thread.detachNewThread { [self] in
            while true {
                var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 100)
                lock.lock()
                let done = stopped
                lock.unlock()
                if done {
                    close(listener)
                    return
                }
                guard ready > 0 else { continue }
                let client = accept(listener, nil, nil)
                if client < 0 { continue }
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while !data.contains(UInt8(ascii: "\n")) {
                    let n = read(client, &buf, buf.count)
                    if n <= 0 { break }
                    data.append(contentsOf: buf[..<n])
                }
                let line = data.prefix { $0 != UInt8(ascii: "\n") }
                if let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                    lock.lock()
                    received.append(request)
                    lock.unlock()
                    if let answer = reply(request), var out = try? JSONSerialization.data(withJSONObject: answer) {
                        out.append(UInt8(ascii: "\n"))
                        _ = out.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                    }
                }
                close(client)
            }
        }
    }

    /// The listener closes within 100 ms.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        unlink(path)
    }
}

/// The lines a process writes to a pipe, as they come.
final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    init(_ pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self, !chunk.isEmpty else { return }
            self.lock.lock()
            self.buffer.append(chunk)
            self.lock.unlock()
        }
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: buffer, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}
