import XCTest
@testable import Cortland
@testable import CortlandIPCCore

/// agy (Antigravity CLI) as a fourth agent: the hook set in
/// `~/.gemini/config/hooks.json`, how its payloads map onto statuses, its edit
/// gate, its approval flags, and handoff picking it. Every file test runs in a
/// temp home; the real `~/.gemini` is never touched.
@MainActor
final class AgyIntegrationTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var home: URL!
    private var helpers: URL!
    private var bundledSkill: URL!

    private var hooksURL: URL { home.appendingPathComponent(".gemini/config/hooks.json") }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        helpers = root.appendingPathComponent("Cortland.app/Contents/MacOS")
        bundledSkill = root.appendingPathComponent("Cortland.app/Contents/Resources/skills/cortland-panes")
        try fm.createDirectory(at: helpers, withIntermediateDirectories: true)
        for helper in ["cortland-agent-status", "cortland-telemetry"] {
            let url = helpers.appendingPathComponent(helper)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try fm.createDirectory(at: bundledSkill.appendingPathComponent("agents"), withIntermediateDirectories: true)
        try Data("# SKILL\n".utf8).write(to: bundledSkill.appendingPathComponent("SKILL.md"))
        try Data("name: skill\n".utf8).write(to: bundledSkill.appendingPathComponent("agents/openai.yaml"))
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private func install() throws {
        try AgentIntegrationInstaller.install(.agy, home: home, helperDirectory: helpers, bundledSkill: bundledSkill)
    }

    private func hooksFile() throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any])
    }

    private func commands(_ handlers: Any?) -> [String] {
        (handlers as? [[String: Any]] ?? []).flatMap { entry -> [String] in
            if let nested = entry["hooks"] as? [[String: Any]] { return nested.compactMap { $0["command"] as? String } }
            return [entry["command"] as? String].compactMap { $0 }
        }
    }

    // MARK: - Hook install

    func testDetectedOnlyByTheAntigravityDirectory() throws {
        // ~/.gemini alone could be the retired Gemini CLI.
        try fm.createDirectory(at: home.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        XCTAssertEqual(
            "\(AgentIntegrationInstaller.status(of: .agy, home: home, helperDirectory: helpers))",
            "\(AgentIntegrationInstaller.Status.notDetected)"
        )
        try fm.createDirectory(
            at: home.appendingPathComponent(".gemini/antigravity-cli"), withIntermediateDirectories: true
        )
        XCTAssertEqual(
            "\(AgentIntegrationInstaller.status(of: .agy, home: home, helperDirectory: helpers))",
            "\(AgentIntegrationInstaller.Status.available)"
        )
    }

    func testInstallWritesTheCortlandSetAndTheSkill() throws {
        try fm.createDirectory(
            at: home.appendingPathComponent(".gemini/antigravity-cli"), withIntermediateDirectories: true
        )
        try install()

        let set = try XCTUnwrap(hooksFile()["cortland"] as? [String: Any])
        let status = helpers.appendingPathComponent("cortland-agent-status").path
        let telemetry = helpers.appendingPathComponent("cortland-telemetry").path + " agy"
        XCTAssertEqual(commands(set["SessionStart"]), [telemetry])
        XCTAssertEqual(commands(set["PreInvocation"]), ["\(status) busy"])
        XCTAssertEqual(commands(set["PostToolUse"]), ["\(status) busy"])
        XCTAssertEqual(commands(set["Stop"]), ["\(status) done", telemetry])
        XCTAssertNil(set["PostInvocation"])

        let preToolUse = try XCTUnwrap(set["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(preToolUse.count, 2)
        XCTAssertEqual(preToolUse[0]["matcher"] as? String, "*")
        XCTAssertEqual(commands([preToolUse[0]]), ["\(status) busy"])
        XCTAssertEqual(preToolUse[1]["matcher"] as? String, "write_file|edit_file")
        let gate = try XCTUnwrap((preToolUse[1]["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(gate["command"] as? String, "\(status) edit-gate")
        XCTAssertEqual(gate["timeout"] as? Int, 600)

        XCTAssertTrue(fm.fileExists(
            atPath: home.appendingPathComponent(".gemini/config/skills/cortland-panes/SKILL.md").path
        ))
        XCTAssertTrue(AgentIntegrationInstaller.integrationInstalled(.agy, home: home))
        XCTAssertEqual(
            "\(AgentIntegrationInstaller.status(of: .agy, home: home, helperDirectory: helpers))",
            "\(AgentIntegrationInstaller.Status.installed)"
        )
    }

    func testInstallMergesIntoAnExistingFileLeavingOtherSetsAlone() throws {
        try fm.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {
          "mine": {"Stop": [{"type": "command", "command": "/usr/local/bin/notify"}]},
          "cortland": {"Stop": [{"type": "command", "command": "/old/cortland-agent-status done"}]}
        }
        """.utf8).write(to: hooksURL)

        try install()
        try install()   // idempotent

        let file = try hooksFile()
        XCTAssertEqual(Set(file.keys), ["mine", "cortland"])
        XCTAssertEqual(commands((file["mine"] as? [String: Any])?["Stop"]), ["/usr/local/bin/notify"])
        // Cortland's own set is rewritten whole, so the stale path is gone.
        let stop = commands((file["cortland"] as? [String: Any])?["Stop"])
        XCTAssertEqual(stop.count, 2)
        XCTAssertFalse(stop.contains("/old/cortland-agent-status done"))
    }

    func testInstallLeavesAFileThatIsNotAnObjectAlone() throws {
        try fm.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[1, 2]".utf8).write(to: hooksURL)
        XCTAssertThrowsError(try install())
        XCTAssertEqual(try String(contentsOf: hooksURL, encoding: .utf8), "[1, 2]")
    }

    func testInstallLeavesAnUnreadableFileAlone() throws {
        try fm.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let mine = #"{"mine": {"Stop": [{"type": "command", "command": "/usr/local/bin/notify"}]}}"#
        try Data(mine.utf8).write(to: hooksURL)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: hooksURL.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: hooksURL.path) }
        XCTAssertThrowsError(try install())
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: hooksURL.path)
        XCTAssertEqual(try String(contentsOf: hooksURL, encoding: .utf8), mine)
    }

    func testAnotherSetNamingTheHelperIsNotAnInstall() throws {
        try fm.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"mine": {"Stop": [{"type": "command", "command": "cortland-agent-status done"}]}}"#.utf8)
            .write(to: hooksURL)
        XCTAssertFalse(AgentIntegrationInstaller.integrationInstalled(.agy, home: home))
    }

    func testReconcileAddsTheEditGateToAnOlderSet() throws {
        try fm.createDirectory(
            at: home.appendingPathComponent(".gemini/antigravity-cli"), withIntermediateDirectories: true
        )
        try fm.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"cortland": {"Stop": [{"type": "command", "command": "/x/cortland-agent-status done"}]}}"#.utf8)
            .write(to: hooksURL)
        let outcomes = AgentIntegrationInstaller.reconcile(
            home: home, helperDirectory: helpers, agents: [.agy], bundledSkill: bundledSkill
        )
        XCTAssertEqual(outcomes[.agy], .reconciled)
        let set = try XCTUnwrap(hooksFile()["cortland"] as? [String: Any])
        XCTAssertTrue(commands(set["PreToolUse"]).contains { $0.hasSuffix(" edit-gate") })
    }

    // MARK: - Status mapping

    private func agyStatus(_ requested: AgentStatusReport.Status, _ payload: [String: Any]) -> AgentStatusReport.Status {
        AgentStatusReport.agyStatus(requested: requested, payload: payload)
    }

    func testInvocationAndToolEndEventsStayBusy() {
        XCTAssertEqual(agyStatus(.busy, ["hookEventName": "PreInvocation"]), .busy)
        XCTAssertEqual(agyStatus(.busy, ["hookEventName": "PostToolUse", "toolCall": ["name": "run_command"]]), .busy)
    }

    /// It may ask for a permission next, and no hook says so.
    func testAToolStartingIsGated() {
        XCTAssertEqual(agyStatus(.busy, ["hookEventName": "PreToolUse", "toolCall": ["name": "run_command"]]), .gated)
        XCTAssertEqual(agyStatus(.busy, ["hookEventName": "PreToolUse"]), .gated)
        XCTAssertEqual(agyStatus(.busy, ["hook_event_name": "PreToolUse", "tool_name": "Bash"]), .busy, "Claude's")
    }

    func testAskQuestionReportsReady() {
        XCTAssertEqual(agyStatus(.busy, ["hookEventName": "PreToolUse", "toolCall": ["name": "ask_question"]]), .ready)
    }

    func testAnsweredQuestionGoesBackToBusy() {
        XCTAssertEqual(agyStatus(.busy, ["hookEventName": "PostToolUse", "toolCall": ["name": "ask_question"]]), .busy)
    }

    func testStopIsDoneWhenFullyIdle() {
        XCTAssertEqual(agyStatus(.done, ["terminationReason": "COMPLETED", "fullyIdle": true]), .done)
    }

    func testStopWithBackgroundWorkStaysBusy() {
        XCTAssertEqual(agyStatus(.done, ["terminationReason": "COMPLETED", "fullyIdle": false]), .busy)
        // Background work outranks an error: agy stops again when it ends.
        XCTAssertEqual(agyStatus(.done, ["terminationReason": "ERROR", "fullyIdle": false]), .busy)
    }

    func testStopOnAnErrorOrALimitReportsReady() {
        XCTAssertEqual(agyStatus(.done, ["terminationReason": "ERROR", "fullyIdle": true]), .ready)
        XCTAssertEqual(agyStatus(.done, ["terminationReason": "MAX_STEPS"]), .ready)
        XCTAssertEqual(agyStatus(.done, ["terminationReason": "MAX_TOKENS", "fullyIdle": true]), .ready)
    }

    func testOtherAgentsPayloadsAreUnchanged() {
        // Claude Code's Stop and Notification carry neither agy field.
        XCTAssertEqual(agyStatus(.done, ["hook_event_name": "Stop"]), .done)
        XCTAssertEqual(agyStatus(.ready, ["message": "Claude needs your permission"]), .ready)
        XCTAssertEqual(agyStatus(.busy, ["tool_name": "ask_question"]), .busy)
        // fullyIdle without a terminationReason isn't agy's Stop.
        XCTAssertEqual(agyStatus(.done, ["fullyIdle": false]), .done)
    }

    // MARK: - Edit gate

    private func agyPayload(_ name: String, _ args: [String: Any], cwd: String? = nil) -> Data {
        var json: [String: Any] = [
            "hookEventName": "PreToolUse",
            "conversationId": "c1",
            "toolCall": ["name": name, "args": args]
        ]
        if let cwd { json["cwd"] = cwd }
        return try! JSONSerialization.data(withJSONObject: json)
    }

    func testAgyEditFileMapsOntoEdit() {
        let data = agyPayload("edit_file", ["Path": "/repo/a.txt", "Target": "one", "Replacement": "two"])
        let proposal = EditGate.proposal(fromHookPayload: data, readFile: { $0 == "/repo/a.txt" ? Data("one one\n".utf8) : nil })
        XCTAssertEqual(proposal, EditGate.Proposal(path: "/repo/a.txt", old: "one one\n", new: "two one\n"))
        XCTAssertTrue(EditGate.isAgyPayload(data))
    }

    func testAgyEditFileAllowMultipleReplacesEvery() {
        let data = agyPayload("edit_file", ["Path": "/repo/a.txt", "Target": "one", "Replacement": "two", "AllowMultiple": true])
        let proposal = EditGate.proposal(fromHookPayload: data, readFile: { _ in Data("one one\n".utf8) })
        XCTAssertEqual(proposal?.new, "two two\n")
    }

    func testAgyWriteFileJoinsARelativePathToCwd() {
        let data = agyPayload("write_file", ["Path": "new.txt", "Content": "hi\n"], cwd: "/repo")
        let proposal = EditGate.proposal(fromHookPayload: data, readFile: { _ in nil })
        XCTAssertEqual(proposal, EditGate.Proposal(path: "/repo/new.txt", old: "", new: "hi\n"))
    }

    func testAgyWriteOverAnExistingFileNeedsOverwrite() {
        let existing: (String) -> Data? = { _ in Data("old\n".utf8) }
        let without = agyPayload("write_file", ["Path": "/repo/a.txt", "Content": "new\n"])
        XCTAssertNil(EditGate.proposal(fromHookPayload: without, readFile: existing))
        let with = agyPayload("write_file", ["Path": "/repo/a.txt", "Content": "new\n", "Overwrite": true])
        XCTAssertEqual(EditGate.proposal(fromHookPayload: with, readFile: existing)?.new, "new\n")
    }

    func testAgyOtherToolsFailOpen() {
        XCTAssertNil(EditGate.proposal(
            fromHookPayload: agyPayload("run_command", ["CommandLine": "ls"]), readFile: { _ in nil }
        ))
    }

    func testClaudePayloadIsNotAgy() throws {
        let claude = try JSONSerialization.data(withJSONObject: ["tool_name": "Write", "tool_input": [:]])
        XCTAssertFalse(EditGate.isAgyPayload(claude))
    }

    func testAgyDecisionIsABareDecision() throws {
        func parse(_ json: String) throws -> [String: Any] {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
        let allow = try parse(EditGate.decisionJSON(accepted: true, path: "/repo/a.txt", agy: true))
        XCTAssertEqual(allow["decision"] as? String, "allow")
        XCTAssertEqual(allow["reason"] as? String, "Approved in Cortland")
        XCTAssertNil(allow["hookSpecificOutput"])

        let deny = try parse(EditGate.decisionJSON(accepted: false, path: "/repo/a.txt", agy: true))
        XCTAssertEqual(deny["decision"] as? String, "deny")
        XCTAssertEqual(
            deny["reason"] as? String,
            "The user rejected this edit to a.txt in Cortland's review panel. Ask the user how to proceed "
                + "instead of retrying the same edit."
        )
    }

    // MARK: - Approval modes

    func testApprovalFlagsFollowTheProtocolTable() {
        XCTAssertEqual(AgentIntegrationInstaller.agyApprovalFlags(forApprovalMode: "ask"), ["--settings", #"{"agentMode":""}"#])
        XCTAssertEqual(AgentIntegrationInstaller.agyApprovalFlags(forApprovalMode: "auto"), ["--mode", "accept-edits"])
        XCTAssertEqual(AgentIntegrationInstaller.agyApprovalFlags(forApprovalMode: "review"), ["--mode", "auto"])
        XCTAssertEqual(AgentIntegrationInstaller.agyApprovalFlags(forApprovalMode: "bypass"), ["--dangerously-skip-permissions"])
    }

    func testWorkerFlagsGoAfterTheProgram() {
        let flags = AgentIntegrationInstaller.agyApprovalFlags(forApprovalMode: "review")
        XCTAssertEqual(
            AgentIntegrationInstaller.applyingAgyApprovalFlags(["/opt/bin/agy", "fix it"], flags: flags),
            ["/opt/bin/agy", "--mode", "auto", "fix it"]
        )
        XCTAssertEqual(AgentIntegrationInstaller.applyingAgyApprovalFlags(["claude", "x"], flags: flags), ["claude", "x"])
    }

    func testACallersOwnModeFlagWins() {
        let flags = AgentIntegrationInstaller.agyApprovalFlags(forApprovalMode: "bypass")
        for own in [["--mode", "auto"], ["--mode=accept-edits"], ["--settings", "{}"], ["--settings={}"],
                    ["--dangerously-skip-permissions"]] {
            let command = ["agy"] + own + ["go"]
            XCTAssertEqual(AgentIntegrationInstaller.applyingAgyApprovalFlags(command, flags: flags), command)
        }
    }

    func testShellWrappersAndShimMatchTheMapping() {
        for script in [ShellIntegration.zshScript, ShellIntegration.bashScript] {
            XCTAssertTrue(script.contains("function agy {"))
            XCTAssertTrue(script.contains(#"*) command agy --settings '{"agentMode":""}' "$@" ;;"#))
            XCTAssertTrue(script.contains(#"review) command agy --mode auto "$@" ;;"#))
        }
        XCTAssertTrue(ShellIntegration.agyShim.contains(#"auto) exec agy --mode accept-edits "$@" ;;"#))
        XCTAssertTrue(ShellIntegration.agyShim.contains(
            "--mode|--mode=*|--dangerously-skip-permissions|--settings|--settings=*) exec agy"
        ))
    }

    func testShimsIncludeAgy() throws {
        let dir = root.appendingPathComponent("shims")
        try ShellIntegration.installShims(at: dir)
        XCTAssertTrue(fm.isExecutableFile(atPath: dir.appendingPathComponent("agy").path))
    }

    // MARK: - Handoff

    func testHandoffPrefersTheForegroundProgram() {
        XCTAssertEqual(SessionHandoff.agent(forModel: "claude-opus-5", program: "agy"), .agy)
        XCTAssertEqual(SessionHandoff.agent(forModel: "gemini-4-neon", program: "codex"), .codex)
        XCTAssertEqual(SessionHandoff.agent(forModel: "gemini-4-neon"), .agy)
        XCTAssertEqual(SessionHandoff.agent(forModel: "gpt-5.3", program: "zsh"), .codex)
        XCTAssertEqual(SessionHandoff.continuationArgv(agent: .agy, path: "/p.md").first, "agy")
    }

    func testHandoffPrefersTheReportedAgent() {
        // agy under node with a Claude model: only the hook report gets it right.
        XCTAssertEqual(SessionHandoff.agent(reported: .agy, forModel: "claude-opus-5", program: "node"), .agy)
        XCTAssertEqual(SessionHandoff.agent(reported: .agy, forModel: "gpt-5.3", program: "bun"), .agy)
        XCTAssertEqual(SessionHandoff.agent(reported: .codex, forModel: "claude-opus-5", program: "claude"), .codex)
        XCTAssertEqual(SessionHandoff.agent(reported: nil, forModel: "claude-opus-5", program: "agy"), .agy)
    }
}
