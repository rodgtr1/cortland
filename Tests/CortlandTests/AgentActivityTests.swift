@testable import Cortland
@testable import CortlandIPCCore
import CortlandCore
import CortlandDaemonProtocol
import Foundation
import XCTest

/// What an agent is doing (AgentActivity.swift), as cortland-linux's
/// tests/queue_tests.cpp has it, under the same names.
final class AgentActivityTests: XCTestCase {
    private typealias Report = AgentActivity.Report
    private typealias Tracker = AgentActivity.Tracker

    func test_activity_commandsBecomeAFewPhrases() {
        let known: [(AgentActivity.Kind, [String])] = [
            (.tests, ["make test", "make -C build check", "npm test", "npm run test:unit -- --watch=false", "yarn test", "pytest -x tests/a.py",
                      "python3 -m pytest", "cargo test --all", "cargo nextest run", "go test ./...", "ctest --output-on-failure",
                      "bin/test daemon", "./run-tests.sh", "build/tests/queue_tests", "timeout 10m bin/test app 2>&1 | tail -20",
                      "cd web && CI=1 npx vitest run", "bash -c 'cd x && make test'", "bash tests/run_tests.sh",
                      "cortland-ctl verify --wait", "./gradlew :app:test", "make && make test", "set -e\nmake test",
                      "env -u FOO mvn -q verify", "if ! make test; then echo no; fi",
                      // This one's own.
                      "swift test", "swift test --filter QueueTests", "cd app && swift test 2>&1 | tail", "caffeinate -i swift test",
                      "xcrun swift test", ".cortland/test", ".cortland/test BundledSkillsTests", "timeout 10m .cortland/test > out.txt 2>&1",
                      "xcodebuild test -scheme App", "xcodebuild -scheme App -destination 'platform=macOS' test",
                      "xcodebuild test-without-building -xctestrun a.xctestrun"]),
            (.build, ["make", "make -j8", "make -j 8 all", "bin/build", "cmake --build build", "cargo build --release", "npm run build",
                      "go build ./...", "docker build .",
                      "swift build", "swift build -c release 2>&1 | tail -5", "xcodebuild", "xcodebuild -scheme test build",
                      "xcodebuild build-for-testing -scheme App"]),
            (.command, ["ls -la", "git commit -m 'make test'", "git commit -m \"fix; npm test\"", "echo make test", "grep -rn 'npm test' docs",
                        "make install", "make deploy TEST=make", "npm install", "npm run deploy", "test -f a.txt", "cat tests/a.py",
                        "rm -rf tests", "cat > a.sh <<'X'\nmake test\nX", "# make test\nls", "frobnicate --all", "", "'unclosed",
                        "python3 scripts/seed.py", "cargo run", "sudo", "swift run", "swift package resolve", "bash -c", "\\", "env"]),
        ]
        for (kind, commands) in known {
            for command in commands { XCTAssertEqual(AgentActivity.commandKind(command), kind, command) }
        }
        XCTAssertEqual(AgentActivity.Kind.allCases.map(\.phrase), ["Running tests", "Building", "Reading the code", "Editing files",
                                                                   "Running a command", "Using a tool", "Thinking"])
        // A command nobody knows, and one that holds a secret, are a kind and no more.
        for (command, kind) in [("frobnicate hunter2", "command"), ("TOKEN=hunter2 swift test --key hunter2", "tests")] {
            let sent = from(["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": ["command": command]])?.json
            XCTAssertEqual(sent as? [String: String], ["event": "start", "kind": kind])
        }
    }

    func test_activity_theRepositorysChecksAreTests() throws {
        let root = NSTemporaryDirectory() + "activity-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        func put(_ name: String, _ text: String) throws {
            let path = root + "/" + name
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }
        try put("repo/.cortland/verify.toml", """
        # commands = ["tools/old"]
        commands = [
          { name = "Lint", run = "tools/lint --all && tools/spell" },
          'tools/it "a b"',  # "tools/no"
        ]
        [proof]
        serve = "tools/serve"
        """)
        try put("home/.config/cortland/config.toml", """
        shell = "tools/shell"
        [verify]
        commands = ["tools/mine"]
        [queue]
        worker = "tools/worker"
        """)
        try put("wt/.git", "gitdir: \(root)/repo/.git/worktrees/wt\n")
        try put("repo/.git/HEAD", "")
        try put("repo/src/deep/a", "")
        for at in ["repo", "repo/src/deep", "wt"] {
            let checks = AgentActivity.configuredChecks(directory: root + "/" + at, home: root + "/home")
            for command in ["cd x; timeout 5m tools/lint --all && tools/spell | tail", "tools/it 'a b'", "tools/mine"] {
                XCTAssertEqual(AgentActivity.commandKind(command, checks: checks), .tests, "\(at): \(command)")
            }
            for command in ["tools/lint", "tools/old", "tools/no", "tools/serve", "tools/shell", "tools/worker", "tools/it a b"] {
                XCTAssertEqual(AgentActivity.commandKind(command, checks: checks), .command, "\(at): \(command)")
            }
        }
        XCTAssertEqual(AgentActivity.configuredChecks(directory: "", home: ""), [])
        // By the hook, which reads them itself.
        let sent = AgentActivity.report(payload: ["hook_event_name": "PreToolUse", "tool_name": "Bash", "cwd": root + "/wt",
                                                  "tool_input": ["command": "tools/it 'a b'"]], busy: true, home: "")
        XCTAssertEqual(sent, Report(.start, .tests))
        // A check that only builds is a build.
        XCTAssertEqual(AgentActivity.commandKind("swift build", checks: ["swift build"]), .build)
    }

    private func from(_ payload: [String: Any], busy: Bool = true) -> Report? {
        AgentActivity.report(payload: payload, busy: busy, home: "")
    }

    private func from(_ json: String, busy: Bool = true, line: UInt = #line) throws -> Report? {
        from(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], line: line), busy: busy)
    }

    /// What each agent's hook sends, and what leaves it: a kind and opaque ids,
    /// never the command, a path or a secret.
    func test_activity_fromEachAgentsPayload() throws {
        // Claude Code.
        XCTAssertEqual(try from(#"{"session_id":"s","cwd":"/r","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"make test","description":"Run make test"},"tool_use_id":"toolu_1"}"#),
                       Report(.start, .tests, id: "toolu_1"))
        XCTAssertEqual(try from(#"{"cwd":"/r","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"make test"},"tool_response":{"stdout":"ok"},"tool_use_id":"toolu_1","duration_ms":2024}"#),
                       Report(.end, .tests, id: "toolu_1", ms: 2024))
        XCTAssertEqual(try from(#"{"cwd":"/r","hook_event_name":"PostToolUseFailure","tool_name":"Bash","tool_input":{"command":"false"},"error":"Exit code 1","tool_use_id":"t"}"#),
                       Report(.end, .command, id: "t"))
        for background in [#""tool_input":{"command":"npm test"},"tool_response":{"backgroundTaskId":"b1"}"#,
                           #""tool_input":{"command":"npm test","run_in_background":true}"#] {
            XCTAssertEqual(try from(#"{"cwd":"/r","hook_event_name":"PostToolUse","tool_name":"Bash",\#(background),"tool_use_id":"t"}"#),
                           Report(.end, .tests, id: "t", background: true))
        }
        XCTAssertEqual(try from(#"{"cwd":"/r","hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/r/hunter2.txt"},"tool_use_id":"t","agent_id":"a7"}"#),
                       Report(.start, .read, id: "t", agent: "a7"))
        XCTAssertEqual(try from(#"{"cwd":"/r","hook_event_name":"PreToolUse","tool_name":"Edit","tool_input":{"file_path":"/r/a"}}"#), Report(.start, .edit))
        XCTAssertEqual(try from(#"{"cwd":"/r","hook_event_name":"PreToolUse","tool_name":"mcp__x__y","tool_input":{}}"#), Report(.start, .tool))
        XCTAssertNil(try from(#"{"cwd":"/r","hook_event_name":"PreToolUse","tool_name":"Agent","tool_input":{"prompt":"make test"}}"#))
        XCTAssertEqual(try from(#"{"cwd":"/r","hook_event_name":"UserPromptSubmit","prompt":"make test"}"#), Report(.turn))
        let stop = #"{"cwd":"/r","hook_event_name":"Stop","background_tasks":[{"id":"b","type":"shell","status":"running","command":"sleep 3"},{"id":"c","type":"shell","status":"running","command":"bin/test"}]}"#
        XCTAssertEqual(try from(stop), Report(.wait, .tests))
        XCTAssertNil(try from(stop, busy: false))
        // Codex says a tool starts, and Cortland hears no end, so nothing is sent.
        XCTAssertNil(try from(#"{"cwd":"/r","hook_event_name":"PreToolUse","model":"m","session_id":"s","tool_input":{"command":"cargo test"},"tool_name":"Bash","tool_use_id":"call_1","turn_id":"u"}"#))
        XCTAssertNil(try from(#"{"cwd":"/r","hook_event_name":"UserPromptSubmit","model":"m","session_id":"s","prompt":"make test","turn_id":"u"}"#))
        // Antigravity.
        XCTAssertEqual(try from(#"{"conversationId":"v","rootConversationId":"v","hookEventName":"PreToolUse","cwd":"/r","stepIdx":3,"toolCall":{"id":"k","name":"run_command","args":{"CommandLine":"npm test","WaitMsBeforeAsync":5000}}}"#),
                       Report(.start, .tests, id: "k"))
        XCTAssertEqual(try from(#"{"conversationId":"w","rootConversationId":"v","hookEventName":"PostToolUse","cwd":"/r","toolCall":{"id":"k","name":"run_command","args":{"CommandLine":"npm test","WaitMsBeforeAsync":5000}},"result":"x"}"#),
                       Report(.end, .tests, id: "k", agent: "w", asyncMs: 5000))
        XCTAssertEqual(try from(#"{"hookEventName":"PreToolUse","toolCall":{"name":"read_file","args":{"Path":"/r/a"}}}"#), Report(.start, .read))
        XCTAssertEqual(try from(#"{"hookEventName":"PreInvocation","conversationId":"v"}"#), Report(.turn))
        XCTAssertEqual(try from(#"{"hookEventName":"Stop","fullyIdle":false}"#), Report(.wait))
        // Pi's, and others that say nothing of it.
        for payload in ["{}", #"{"message":"hi"}"#, #"{"hook_event_name":"PreToolUse"}"#, #"{"hook_event_name":"Notification"}"#] {
            XCTAssertNil(try from(payload), payload)
        }

        // A secret in the command, the path, the text or a check goes nowhere.
        for payload in [#"{"cwd":"/r/hunter2","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"TOKEN=hunter2 make test --key hunter2","description":"hunter2"},"tool_use_id":"t"}"#,
                        #"{"cwd":"/r","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"curl -H 'Authorization: hunter2' x"},"tool_response":{"stdout":"hunter2"},"tool_use_id":"t"}"#,
                        #"{"cwd":"/r","hook_event_name":"PreToolUse","tool_name":"Write","tool_input":{"file_path":"/hunter2","content":"hunter2"},"tool_use_id":"t"}"#,
                        #"{"cwd":"/r","hook_event_name":"UserPromptSubmit","prompt":"hunter2"}"#,
                        #"{"hookEventName":"PreToolUse","cwd":"/r","toolCall":{"id":"k","name":"run_command","args":{"CommandLine":"deploy hunter2"}}}"#] {
            let report = try XCTUnwrap(from(payload))
            let sent = try JSONSerialization.data(withJSONObject: AgentStatusReport.ipcCommand(status: .busy, paneID: "p", activity: report))
            XCTAssertFalse(String(decoding: sent, as: UTF8.self).contains("hunter2"), payload)
        }
    }

    /// An extra field: the version stays, so no helper turns stale, and the
    /// window doesn't count a status the terminal had.
    func testTheActivityIsAnExtraFieldAndAStatusCountsOnce() throws {
        XCTAssertEqual(AgentStatusReport.protocolVersion, 2)
        let pane = UUID().uuidString
        func command(told: Bool) throws -> IPCCommandType? {
            let sent = AgentStatusReport.ipcCommand(status: .busy, paneID: pane, activity: Report(.start, .tests, id: "t"), told: told)
            return IPCCommandType.from(try JSONDecoder().decode(IPCCommand.self, from: JSONSerialization.data(withJSONObject: sent)))
        }
        guard case .agentStatus = try command(told: false) else { return XCTFail("a status") }
        guard case .ping = try command(told: true) else { return XCTFail("counted twice") }
        XCTAssertEqual(Set(AgentStatusReport.ipcCommand(status: .busy, paneID: pane).keys), ["action", "pane_id", "status", "protocol_version"])
    }

    /// The line follows the tools, and goes when that can't be told.
    func test_activity_neverShowsAnOldOne() {
        func run(_ from: Int64, _ to: Int64?) -> [Tracker.TestRun] { [.init(from: from, to: to)] }
        var t = Tracker()
        XCTAssertNil(t.doing)  // nothing sent
        XCTAssertEqual(t.take(Report(.turn), nowMs: 1000), [])
        XCTAssertEqual(t.doing?.kind, .thinking)
        XCTAssertEqual(t.take(Report(.start, .tests, id: "a"), nowMs: 2000), [])
        XCTAssertEqual(t.doing, .init(kind: .tests, since: 2000))
        XCTAssertEqual(t.take(Report(.end, .tests, id: "a"), nowMs: 62_000), run(2000, 62_000))
        XCTAssertEqual(t.doing, .init(kind: .thinking, since: 62_000))

        // A missed end: the next tool takes its place, and it isn't back after.
        _ = t.take(Report(.start, .tests, id: "b"), nowMs: 70_000)
        _ = t.take(Report(.start, .read, id: "c"), nowMs: 80_000)
        XCTAssertEqual(t.doing?.kind, .read)
        _ = t.take(Report(.end, .read, id: "c"), nowMs: 81_000)
        XCTAssertNil(t.doing)  // b may run still, or not
        _ = t.take(Report(.start, .edit, id: "d"), nowMs: 82_000)
        _ = t.take(Report(.end, .edit, id: "d"), nowMs: 83_000)
        XCTAssertEqual(t.doing?.kind, .thinking)
        XCTAssertEqual(t.ended(), run(70_000, nil))  // for how long, nobody knows
        XCTAssertNil(t.doing)

        // The turn ends with one open; the next prompt clears it too.
        _ = t.take(Report(.start, .tests, id: "e"), nowMs: 90_000)
        XCTAssertEqual(t.take(Report(.turn), nowMs: 95_000), run(90_000, nil))
        XCTAssertEqual(t.doing?.kind, .thinking)

        // It asks the person: no line, till the next word. Its own count of
        // the time leaves the wait out.
        _ = t.take(Report(.start, .tests, id: "f"), nowMs: 100_000)
        t.asked()
        XCTAssertNil(t.doing)
        XCTAssertEqual(t.take(Report(.end, .tests, id: "f", ms: 5000), nowMs: 200_000), run(195_000, 200_000))
        _ = t.take(Report(.start, .tests, id: "g"), nowMs: 210_000)
        t.asked()
        XCTAssertEqual(t.take(Report(.end, .tests, id: "g"), nowMs: 220_000), run(210_000, nil))

        // In the background: over for the agent only.
        _ = t.take(Report(.start, .tests, id: "h"), nowMs: 230_000)
        XCTAssertEqual(t.take(Report(.end, .tests, id: "h", background: true, ms: 2), nowMs: 231_000), run(230_000, nil))
        _ = t.take(Report(.wait, .tests), nowMs: 240_000)
        XCTAssertEqual(t.doing?.kind, .tests)
        _ = t.take(Report(.wait), nowMs: 241_000)
        XCTAssertNil(t.doing)
        _ = t.take(Report(.start, .tests, id: "i"), nowMs: 250_000)
        XCTAssertEqual(t.take(Report(.end, .tests, id: "i", asyncMs: 5000), nowMs: 260_000), run(250_000, nil))
        // An end whose start never came.
        XCTAssertEqual(t.take(Report(.end, .tests, id: "zz"), nowMs: 270_000), run(270_000, nil))

        // Two at once, and a subagent's: the newer is shown, and the agent's own goes on.
        var two = Tracker()
        _ = two.take(Report(.start, .tests, id: "a"), nowMs: 1000)
        _ = two.take(Report(.start, .read, id: "b", agent: "sub"), nowMs: 2000)
        _ = two.take(Report(.end, .tests, id: "a"), nowMs: 3000)
        XCTAssertEqual(two.doing?.kind, .read)
        XCTAssertEqual(two.take(Report(.turn, agent: "sub"), nowMs: 4000), [])

        // Nonsense changes nothing.
        var odd = Tracker()
        XCTAssertEqual(odd.take(Report(.start), nowMs: 1), [])
        XCTAssertEqual(odd.take(Report(.end), nowMs: 1), [])
        XCTAssertNil(odd.doing)
    }

    /// Its two lines, wherever they're said: each of the table's, with and
    /// without a title, and the time from a minute on.
    func test_activity_saysWhatAnAgentIsFor() {
        let now: Int64 = 1_798_000_000_000
        func doing(_ text: String, _ seconds: Int64) -> [String: JSONValue] {
            ["text": .string(text), "since": .string(Queue.now(ms: true, at: Date(timeIntervalSince1970: Double(now / 1000 - seconds))))]
        }
        XCTAssertEqual(QueueNext.doingText([:], nowMs: now), "")
        XCTAssertEqual(QueueNext.doingText(["text": .string("Running tests")], nowMs: now), "Running tests")
        for (seconds, text) in [(0, "Running tests"), (59, "Running tests"), (60, "Running tests · 1m"), (6 * 60 + 30, "Running tests · 6m"),
                                (72 * 60, "Running tests · 1h 12m"), (-5, "Running tests")] as [(Int64, String)] {
            XCTAssertEqual(QueueNext.doingText(doing("Running tests", seconds), nowMs: now), text, "\(seconds) s")
        }

        func says(_ what: String, _ id: String, _ title: String = "", more: Int = 0, worker: [String: JSONValue] = [:]) -> String {
            var on: [String: JSONValue] = ["as": .string(what), "id": .string(id)]
            if !title.isEmpty { on["title"] = .string(title) }
            if more > 0 { on["more"] = .number(Double(more)) }
            var work: [String: JSONValue] = ["for": .object(on)]
            if !worker.isEmpty { work["worker"] = .object(worker) }
            return QueueNext.workForText(work, nowMs: now)
        }
        XCTAssertEqual(says("fixing", "sswvc", "Import from CSV"), "Fixing sswvc · Import from CSV")
        XCTAssertEqual(says("working", "qczcd", "Stop the timeout"), "Working on qczcd · Stop the timeout")
        XCTAssertEqual(says("reviewing", "qczcd", "Stop the timeout"), "Reviewing qczcd · Stop the timeout")
        XCTAssertEqual(says("leads", "qczcd", "Stop the timeout"), "Leads qczcd · Stop the timeout")
        XCTAssertEqual(says("leads", "qczcd", "Stop the timeout", more: 2), "Leads qczcd and 2 more · Stop the timeout")
        let tests = doing("Running tests", 6 * 60)
        XCTAssertEqual(says("leads", "qczcd", "Stop the timeout", worker: tests), "Leads qczcd · its worker is running tests · 6m")
        XCTAssertEqual(says("leads", "qczcd", "Stop the timeout", more: 2, worker: doing("Building", 5)),
                       "Leads qczcd and 2 more · its worker is building")
        // With no title, or one that's its id.
        XCTAssertEqual(says("fixing", "sswvc"), "Fixing sswvc")
        XCTAssertEqual(says("working", "qczcd", "qczcd"), "Working on qczcd")
        XCTAssertEqual(says("leads", "qczcd", more: 1), "Leads qczcd and 1 more")
        // Nothing known, or something newer than this.
        XCTAssertEqual(QueueNext.workForText([:], nowMs: now), "")
        XCTAssertEqual(says("watching", "qczcd", "Stop the timeout"), "")
        XCTAssertEqual(says("working", "", "Stop the timeout"), "")

        // Only these two are on a queue item's row.
        XCTAssertEqual(AgentActivity.Kind.allCases.filter(\.onRows), [.tests, .build])
    }
}
