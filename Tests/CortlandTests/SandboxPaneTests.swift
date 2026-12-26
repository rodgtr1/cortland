import CortlandCore
import CortlandDaemonProtocol
import CortlandTelemetryCore
import Darwin
import XCTest
@testable import Cortland

/// What PaneLaunch makes of a sandbox request.
@MainActor
final class SandboxLaunchTests: XCTestCase {
    private var fixture: SandboxFixture!

    override func setUp() async throws { fixture = try SandboxFixture() }
    override func tearDown() async throws { fixture.remove() }

    private func plan(_ config: SandboxConfig = SandboxConfig(), network: Bool? = nil, in directory: String? = nil,
                      shell: String = "/bin/zsh", command: [String]? = nil, environment: [String] = [],
                      mode: ApprovalMode = .ask, sandboxed: Bool = true) -> PaneLaunch.Plan {
        PaneLaunch.build(PaneLaunch.Request(
            paneID: UUID().uuidString, shell: shell, startDirectory: directory ?? fixture.workspace,
            homeDirectory: fixture.home, command: command, baseEnvironment: environment, socketPath: fixture.controlSocket,
            approvalMode: mode, approvalModeFilePath: fixture.home + "/approval-mode",
            sandbox: sandboxed ? .init(config: config, allowNetwork: network, daemonSocketPath: fixture.daemonSocket) : nil
        ))
    }

    private func value(_ name: String, _ plan: PaneLaunch.Plan) -> String? {
        plan.environment.last { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
    }

    func testSandboxExecRunsTheProgram() throws {
        try fixture.makeRepository()
        try fixture.makeFolder(fixture.workspace + "/sub")
        let shell = plan(in: fixture.workspace + "/sub")
        XCTAssertEqual(shell.executable, "/usr/bin/sandbox-exec")
        XCTAssertEqual(shell.args.first, "-p")
        XCTAssertEqual(Array(shell.args.dropFirst(2)), ["/bin/zsh", "-l"], "a login shell, as outside")
        XCTAssertTrue(shell.args[1].hasPrefix("(version 1)\n"))
        XCTAssertTrue(shell.args[1].contains("(deny network-outbound (literal \"\(fixture.daemonSocket)\"))"))
        XCTAssertEqual(shell.workingDirectory, fixture.workspace + "/sub")
        XCTAssertEqual(shell.sandbox, .init(root: fixture.workspace, allowNetwork: true, gitConfigProtected: true),
                       "the workspace is the repository, not the folder in it")
        XCTAssertEqual(value("CORTLAND_SANDBOX", shell), "1")
        XCTAssertEqual(value("CORTLAND_SANDBOX_ROOT", shell), fixture.workspace)

        let worker = plan(command: ["claude", "-p", "hi"])
        XCTAssertEqual(Array(worker.args.dropFirst(2)),
                       ["/bin/zsh", "-l", "-i", "-c", PaneLaunch.workerLaunchScript, "-zsh",
                        "claude", "--permission-mode", "acceptEdits", "-p", "hi"])
        XCTAssertEqual(Array(plan(shell: "/bin/tcsh").args.dropFirst(2)), ["/bin/tcsh"], "tcsh takes no -l with other flags")
    }

    func testWithoutARequestNothingChanges() {
        let plain = plan(environment: ["SECRET=x", "CORTLAND_SANDBOX=1", "CORTLAND_SANDBOX_ROOT=/old"], sandboxed: false)
        XCTAssertEqual(plain.executable, "/bin/zsh")
        XCTAssertEqual(plain.execName, "-zsh")
        XCTAssertNil(plain.sandbox)
        XCTAssertEqual(plain.sandboxMeta, [:])
        XCTAssertEqual(value("SECRET", plain), "x")
        XCTAssertNil(value("CORTLAND_SANDBOX", plain), "inherited from a sandboxed pane")
        XCTAssertNil(value("CORTLAND_SANDBOX_ROOT", plain))
    }

    func testOnlyAllowedVariablesGetIn() {
        var config = SandboxConfig()
        config.env = ["API_KEY"]
        let inside = plan(config, environment: ["PATH=/bin", "LC_ALL=C", "TOKEN=t", "API_KEY=k", "CORTLAND_DAEMON_SOCKET=/d",
                                                "TMPDIR=\(fixture.userFolder)/T"])
        for (name, wanted) in ["PATH": "/bin", "LC_ALL": "C", "API_KEY": "k", "TERM": "xterm-256color",
                               "CODEX_CA_CERTIFICATE": "/etc/ssl/cert.pem", "CORTLAND_SOCKET_PATH": fixture.controlSocket] {
            XCTAssertEqual(value(name, inside), wanted, name)
        }
        XCTAssertNil(value("TOKEN", inside))
        XCTAssertNil(value("CORTLAND_DAEMON_SOCKET", inside))
        XCTAssertTrue(inside.sandboxRules.contains(.init(path: fixture.userFolder + "/T", mode: .readWrite)), "the pane's TMPDIR")
    }

    func testTheFirstMatchingProfileApplies() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        var config = SandboxConfig()
        config.extraReadWrite = ["~/all"]
        config.profiles = [
            .init(path: "~/other", extraReadWrite: ["~/wrong"]),
            .init(path: "~/work", extraReadWrite: ["~/notes"], env: ["TOKEN"], allowNetwork: false),
            .init(path: "~/work", extraReadWrite: ["~/second"]),
        ]
        for directory in [fixture.workspace, linked] {  // a worktree is its repository's
            let plan = plan(config, network: true, in: directory, environment: ["TOKEN=t"])
            XCTAssertEqual(plan.sandbox?.root, directory)
            XCTAssertEqual(plan.sandbox?.allowNetwork, false, "a profile can only take the network away")
            XCTAssertEqual(plan.sandbox?.gitConfigProtected, true)
            XCTAssertEqual(value("TOKEN", plan), "t")
            let writable = plan.sandboxRules.filter { $0.mode == .readWrite }.map(\.path)
            XCTAssertTrue(writable.contains(fixture.home + "/all"))
            XCTAssertTrue(writable.contains(fixture.home + "/notes"))
            XCTAssertFalse(writable.contains(fixture.home + "/second"))
            XCTAssertFalse(writable.contains(fixture.home + "/wrong"))
        }
        try fixture.makeFolder(fixture.home + "/work2")
        XCTAssertEqual(plan(config, in: fixture.home + "/work2").sandbox?.allowNetwork, true, "whole folder names")
    }

    /// A .git file naming a repository that doesn't name the folder back gets
    /// nothing of that repository's.
    func testAProfileNeedsTheRepositoryToPointBack() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        let common = fixture.workspace + "/.git"
        var config = SandboxConfig()
        config.profiles = [.init(path: "~/work", extraReadWrite: ["~/notes"], env: ["TOKEN"])]
        func gets(_ directory: String) -> (token: String?, writable: [String]) {
            let plan = plan(config, in: directory, environment: ["TOKEN=t"])
            XCTAssertEqual(plan.sandbox?.root, directory)
            return (value("TOKEN", plan), plan.sandboxRules.filter { $0.mode == .readWrite }.map(\.path))
        }
        let real = gets(linked)
        XCTAssertEqual(real.token, "t")
        XCTAssertTrue(real.writable.contains(fixture.home + "/notes"))
        XCTAssertTrue(real.writable.contains(common))

        let planted = fixture.home + "/planted"
        for target in [common + "/worktrees/linked", common] {
            try fixture.write("gitdir: \(target)\n", to: planted + "/.git")
            let got = gets(planted)
            XCTAssertNil(got.token, target)
            XCTAssertFalse(got.writable.contains(fixture.home + "/notes"), target)
            XCTAssertEqual(got.writable.filter { $0.hasPrefix(common) }, [], target)
        }
    }

    /// A path continued on the next line names the whole path's folder, not
    /// the one its first line would.
    func testAContinuedSubmodulePathIsReadWhole() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/source")
        try fixture.addSubmodule(fixture.home + "/source", "library")
        let gitDir = fixture.workspace + "/.git/modules/library"
        let text = try XCTUnwrap(fixture.read(gitDir + "/config"))
        XCTAssertTrue(text.contains("worktree = ../../../library\n"), text)
        try fixture.write(text.replacingOccurrences(of: "../../../library\n", with: "../../../lib\\\nrary\n"), to: gitDir + "/config")
        try fixture.git("status", in: fixture.workspace + "/library")
        assertOnlyTheSubmoduleIsTrusted("library", not: "lib")
    }

    /// Git reads config.worktree only with extensions.worktreeConfig on, and 00 is off.
    func testAStaleWorktreeConfigIsNotRead() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/source")
        try fixture.addSubmodule(fixture.home + "/source", "library")
        let gitDir = fixture.workspace + "/.git/modules/library"
        try fixture.write("[core]\nworktree = ../../../lib\n", to: gitDir + "/config.worktree")
        try fixture.git("config", "-f", gitDir + "/config", "extensions.worktreeConfig", "00")
        assertOnlyTheSubmoduleIsTrusted("library", not: "lib")
        // On, it's the other way round.
        try fixture.git("config", "-f", gitDir + "/config", "extensions.worktreeConfig", "01")
        assertOnlyTheSubmoduleIsTrusted("lib", not: "library")
    }

    /// Of two folders whose .git files name the submodule `library`'s git directory.
    private func assertOnlyTheSubmoduleIsTrusted(_ real: String, not other: String, line: UInt = #line) {
        for folder in [real, other] {
            XCTAssertNoThrow(try fixture.write("gitdir: ../.git/modules/library\n", to: fixture.workspace + "/\(folder)/.git"), line: line)
        }
        var config = SandboxConfig()
        // Only the git directory, so neither folder is in the profile's path.
        config.profiles = [.init(path: "~/work/.git", extraReadWrite: ["~/notes"], env: ["TOKEN"])]
        for (folder, trusted) in [(real, true), (other, false)] {
            let plan = plan(config, in: fixture.workspace + "/" + folder, environment: ["TOKEN=t"])
            XCTAssertEqual(plan.sandbox?.root, fixture.workspace + "/" + folder, line: line)
            let writable = plan.sandboxRules.filter { $0.mode == .readWrite }.map(\.path)
            XCTAssertEqual(value("TOKEN", plan), trusted ? "t" : nil, folder, line: line)
            XCTAssertEqual(writable.contains(fixture.home + "/notes"), trusted, folder, line: line)
            XCTAssertEqual(writable.contains { $0.hasPrefix(fixture.workspace + "/.git") }, trusted, folder, line: line)
        }
    }

    func testTheNetworkIsTheRequestsElseTheConfigs() {
        var offline = SandboxConfig()
        offline.allowNetwork = false
        XCTAssertEqual(plan(offline).sandbox?.allowNetwork, false)
        XCTAssertEqual(plan(offline, network: true).sandbox?.allowNetwork, true)
        XCTAssertEqual(plan(network: false).sandbox?.allowNetwork, false)
        XCTAssertTrue(plan(network: false).args[1].contains("(deny network*)"))
    }

    func testTheHomeFolderIsNoWorkspace() throws {
        let plan = plan(in: fixture.home)
        XCTAssertEqual(plan.sandbox, .init(root: "", allowNetwork: true, gitConfigProtected: false))
        XCTAssertEqual(value("CORTLAND_SANDBOX_ROOT", plan), "")
        XCTAssertFalse(plan.sandboxRules.contains(.init(path: fixture.home, mode: .readWrite)))
    }

    func testGitConfigIsUnprotectedWhereItCanBeWritten() throws {
        XCTAssertEqual(plan().sandbox?.gitConfigProtected, false, "no repository")
        try fixture.makeRepository()
        var config = SandboxConfig()
        config.extraReadWrite = [fixture.workspace + "/.git/config"]
        XCTAssertEqual(plan(config).sandbox?.gitConfigProtected, false)
    }

    /// Codex's own sandbox can't start inside Cortland's, so only Ask, which
    /// must not write unasked, still asks for one.
    func testCodexRunsWithoutItsOwnSandbox() {
        var asking = SandboxConfig()
        asking.autoApprove = false
        func flags(_ mode: ApprovalMode, _ config: SandboxConfig = SandboxConfig(), sandboxed: Bool = true) -> String {
            plan(config, command: ["codex", "exec", "hi"], mode: mode, sandboxed: sandboxed).injectedCommand?.joined(separator: " ") ?? ""
        }
        let ask = "codex --sandbox read-only --ask-for-approval on-request -c approvals_reviewer=user exec hi"
        let auto = "codex --sandbox danger-full-access --ask-for-approval on-request -c approvals_reviewer=user exec hi"
        XCTAssertEqual(flags(.ask), auto, "raised by [sandbox] auto_approve, as on Linux")
        XCTAssertEqual(flags(.ask, asking), ask)
        XCTAssertEqual(flags(.auto, asking), auto)
        XCTAssertEqual(flags(.review), "codex --sandbox danger-full-access --ask-for-approval on-request -c approvals_reviewer=auto_review exec hi")
        XCTAssertEqual(flags(.bypass), "codex --sandbox danger-full-access --ask-for-approval never exec hi")
        XCTAssertEqual(flags(.ask, sandboxed: false), ask)
        XCTAssertEqual(flags(.auto, sandboxed: false),
                       "codex --sandbox workspace-write --ask-for-approval on-request -c approvals_reviewer=user exec hi")
    }

    func testASandboxedPaneReadsItsOwnMode() throws {
        XCTAssertEqual(value("CORTLAND_APPROVAL_MODE_FILE", plan()), fixture.home + "/approval-mode-sandbox")
        XCTAssertEqual(value("CORTLAND_APPROVAL_MODE_FILE", plan(sandboxed: false)), fixture.home + "/approval-mode")
        let url = URL(fileURLWithPath: fixture.home + "/approval-mode")
        for (mode, autoApprove, wanted) in [(ApprovalMode.ask, true, "auto"), (.ask, false, "ask"), (.auto, false, "auto"),
                                            (.review, true, "review"), (.bypass, true, "bypass")] {
            try PaneLaunch.persistApprovalModes(mode, sandboxAutoApprove: autoApprove, to: url)
            XCTAssertEqual(fixture.read(url.path), mode.rawValue + "\n")
            XCTAssertEqual(fixture.read(url.path + "-sandbox"), wanted + "\n")
        }
    }

    func testMetaSaysHowItIsSandboxed() throws {
        try fixture.makeRepository()
        let plan = plan(network: false)
        XCTAssertEqual(plan.sandboxMeta["sandbox"], .bool(true))
        XCTAssertEqual(plan.sandboxMeta["sandboxRoot"], .string(fixture.workspace))
        XCTAssertEqual(plan.sandboxMeta["sandboxAllowNetwork"], .bool(false))
        XCTAssertEqual(plan.sandboxMeta["sandboxGitConfigProtected"], .bool(true))
        XCTAssertEqual(plan.sandboxMeta["sandboxRules"]?.arrayValue?.count, plan.sandboxRules.count)
        XCTAssertEqual(PaneLaunch.SandboxState(meta: plan.sandboxMeta), plan.sandbox)
        XCTAssertNil(PaneLaunch.SandboxState(meta: ["sandbox": .bool(false), "sandboxRoot": .string("/x")]))
    }
}

/// A split the window makes, from the request's JSON to the pane.
@MainActor
final class SandboxWindowSplitTests: XCTestCase {
    private final class Host: AutomationHost, PaneSplitControllerDelegate {
        let tab = TabModel()
        let controller: PaneSplitController
        init(config: Config) {
            controller = PaneSplitController(config: config)
            controller.delegate = self
        }
        // As TabController does.
        func paneSplitController(_ controller: PaneSplitController, didAddPane pane: PaneModel, at index: Int) {
            if !tab.panes.contains(where: { $0.id == pane.id }) { tab.panes.append(pane) }
        }
        func paneSplitController(_ controller: PaneSplitController, didActivatePane pane: PaneModel, at index: Int) {}
        func paneSplitController(_ controller: PaneSplitController, didClosePane pane: PaneModel, at index: Int) {}
        var automationTabs: [TabModel] { [tab] }
        var activeAutomationTabID: UUID? { tab.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) -> Bool { false }
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        func automationRaiseAttention(paneID: UUID?, approvals: Bool) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private final class Box: @unchecked Sendable { var response: IPCResponse? }

    private var fixture: SandboxFixture!
    private var host: Host!

    /// With no cortlandd, so a sandboxed pane says why nothing runs in it.
    override func setUp() async throws {
        fixture = try SandboxFixture()
        DaemonPty.launcher = nil
    }

    override func tearDown() async throws {
        host?.tab.panes.forEach { $0.shutdown() }
        host = nil
        fixture.remove()
    }

    private func send(_ json: String, to coordinator: AutomationCoordinator) throws -> IPCResponse {
        let request = try JSONDecoder().decode(IPCCommand.self, from: Data(json.utf8))
        guard case .command(let command) = IPCCommandType.parse(request) else { throw DaemonTestError("not parsed: \(json)") }
        let box = Box()
        let answered = expectation(description: "answered")
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: command, onClientDisconnect: { _ in }) {
            box.response = $0
            answered.fulfill()
        }
        wait(for: [answered], timeout: 10)
        return try XCTUnwrap(box.response)
    }

    /// The sandbox of a new pane split with `options`, as the pane and as pane_list have it.
    private func split(_ options: String, config: Config = Config()) throws -> PaneLaunch.SandboxState? {
        host?.tab.panes.forEach { $0.shutdown() }
        host = Host(config: config)
        try fixture.write("x\n", to: fixture.home + "/open.txt")
        let source = PaneModel()  // an editor: it starts no shell
        source.createEditorViewController(for: URL(fileURLWithPath: fixture.home + "/open.txt"))
        host.tab.panes = [source]
        host.controller.view.setFrameSize(NSSize(width: 1200, height: 800))
        host.controller.rebuildSplitView(for: host.tab)
        host.controller.view.layoutSubtreeIfNeeded()
        let coordinator = AutomationCoordinator(host: host)
        let reply = try send("""
        {"action":"pane_split","pane_id":"\(source.id.uuidString)","direction":"right","cwd":"\(fixture.workspace)",
         "command":["/usr/bin/true"]\(options)}
        """, to: coordinator)
        XCTAssertTrue(reply.ok, reply.error ?? "")
        let pane = try XCTUnwrap(host.tab.panes.first { $0.id != source.id })
        pane.terminalViewController?.loadViewIfNeeded()
        pane.terminalViewController?.view.layoutSubtreeIfNeeded()
        let list = try JSONSerialization.jsonObject(with: JSONEncoder().encode(send(#"{"action":"pane_list"}"#, to: coordinator)))
        let rows = ((list as? [String: Any])?["result"] as? [String: Any])?["panes"] as? [[String: Any]]
        let row = try XCTUnwrap(rows?.first { $0["pane_id"] as? String == pane.id.uuidString.lowercased() })
        let sandbox = pane.terminalViewController?.sandbox
        XCTAssertEqual(row["sandboxed"] as? Bool, sandbox != nil)
        XCTAssertEqual(row["sandbox_root"] as? String, sandbox?.workspace)
        XCTAssertEqual(reply.result?.pane?.sandboxed, sandbox != nil, "the split's own reply")
        return sandbox
    }

    func testASplitStartsSandboxedWhenAsked() throws {
        let asked = try XCTUnwrap(split(#","sandbox":true"#))
        XCTAssertEqual(asked.workspace, fixture.workspace)
        XCTAssertTrue(asked.allowNetwork)
        XCTAssertEqual(try split(#","sandbox":true,"sandbox_network":false"#)?.allowNetwork, false)
        XCTAssertNil(try split(""))
    }

    func testTheConfigSandboxesEverySplit() throws {
        var config = Config()
        config.sandbox = SandboxConfig()
        config.sandbox?.enabled = true
        XCTAssertNotNil(try split("", config: config))
        XCTAssertNil(try split(#","sandbox":false"#, config: config))
    }
}

/// Sandboxed panes split, driven and handed over by a real cortlandd, with a
/// home and sockets of its own. macOS doesn't allow a sandbox in a sandbox, so
/// these are skipped where the tests themselves run in one (.cortland/test).
final class SandboxDaemonLiveTests: XCTestCase {
    private static let source = "11111111-1111-4111-8111-111111111111"
    private var fixture: SandboxFixture!
    private var processes: [Process] = []
    private var client: DaemonTestClient!

    private static func binary(_ name: String) -> URL {
        Bundle(for: SandboxDaemonLiveTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    override func setUpWithError() throws {
        // Not in the user's temporary folder: a sandboxed pane can write all of that.
        fixture = try SandboxFixture(in: "/tmp")
        let probe = try fixture.run(["/usr/bin/sandbox-exec", "-p", fixture.sandbox().profile, "/usr/bin/true"])
        try XCTSkipIf(probe.output.contains("sandbox_apply: Operation not permitted"),
                      "already in a sandbox: run this class outside one")
        XCTAssertEqual(probe.status, 0, probe.output)
        try fixture.makeRepository()
        try fixture.write("PS1='ready$ '\n", to: fixture.home + "/.zshrc")
        try fixture.write("[approval]\nmode = \"ask\"\n[shell]\nprogram = \"/bin/zsh\"\n", to: fixture.root + "/c.toml")
        try startDaemon("old")
        client = try connect()
        try client.send(.spawn(SpawnRequest(
            sessionId: Self.source, program: "/bin/cat", args: [], cwd: fixture.workspace, env: ["PATH=/usr/bin:/bin"],
            replaceEnv: true, cols: 80, rows: 24, meta: ["paneId": .string(Self.source)]
        )))
        _ = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
    }

    override func tearDown() {
        if !processes.isEmpty, let last = try? connect() {
            try? last.send(.killAll)
            _ = try? last.next()
        }
        client?.close()
        for process in processes where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        fixture?.remove()
    }

    private func startDaemon(_ build: String, takeover: Bool = false) throws {
        let process = Process()
        process.executableURL = Self.binary("cortlandd")
        process.arguments = ["--socket", fixture.daemonSocket, "--control-socket", fixture.controlSocket,
                             "--config", fixture.root + "/c.toml"]
            + (takeover ? ["--takeover"] : [])
        // Nothing from the environment: no CORTLAND_ variable of a running Cortland's.
        process.environment = ["HOME": fixture.home, "PATH": "/usr/bin:/bin", "TMPDIR": fixture.userFolder + "/T",
                               "SECRET_TOKEN": "leaked", "CORTLAND_DAEMON_BUILD_ID": build]
        process.currentDirectoryURL = URL(fileURLWithPath: fixture.root)
        process.standardError = FileHandle.nullDevice
        try process.run()
        processes.append(process)
        try waitUntil("build \(build) answers") {
            guard let fd = try? DaemonSocket.connect(self.fixture.daemonSocket) else { return false }
            let client = DaemonTestClient(fd: fd)
            defer { client.close() }
            guard (try? client.send(.hello(version: DaemonProtocol.protocolVersion))) != nil,
                  case .helloAck(let ack)? = try? client.next() else { return false }
            return ack.text == build && DaemonSocket.isControlSocketAlive(self.fixture.controlSocket)
        }
    }

    private func connect() throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(fixture.daemonSocket))
        try client.hello()
        return client
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(50_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    private func ctl(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = Self.binary("cortland-ctl")
        process.arguments = arguments
        process.environment = ["HOME": fixture.home, "PATH": "/usr/bin:/bin", "CORTLAND_SOCKET_PATH": fixture.controlSocket]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The JSON result of a cortland-ctl command.
    private func result(_ output: String) throws -> [String: Any] {
        let reply = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        return try XCTUnwrap(reply?["result"] as? [String: Any], output)
    }

    private func split(_ options: String...) throws -> (id: String, pane: [String: Any]) {
        let pane = try XCTUnwrap(result(ctl(["pane", "split", Self.source] + options).output)["pane"] as? [String: Any])
        return (try XCTUnwrap(pane["pane_id"] as? String), pane)
    }

    private func info(_ pane: String) throws -> [String: Any] { try result(ctl(["pane", "sandbox-info", pane]).output) }

    /// Types `command` in the pane, and waits for its screen to have `expected`.
    private func type(_ command: String, in pane: String, until expected: String) throws {
        XCTAssertEqual(try ctl(["pane", "run", pane, command]).status, 0)
        var seen = ""
        do {
            try waitUntil("\(expected) appears") {
                seen = try self.ctl(["pane", "read", pane, "--source", "recent"]).output
                return seen.contains(expected)
            }
        } catch { throw DaemonTestError("\(error): \(seen)") }
    }

    /// The pane writes its workspace and nothing outside it, and reads no credentials.
    private func assertConfined(_ pane: String, _ tag: String, line: UInt = #line) throws {
        let (home, work) = (fixture.home, fixture.workspace)
        try type("echo in > \(work)/in-\(tag); echo inside-$?-\(tag)", in: pane, until: "inside-0-\(tag)")
        try type("echo out > \(home)/out-\(tag); echo outside-$?-\(tag)", in: pane, until: "outside-1-\(tag)")
        try type("cat \(home)/.ssh/id_test; echo key-$?-\(tag)", in: pane, until: "key-1-\(tag)")
        XCTAssertEqual(fixture.read(work + "/in-\(tag)"), "in\n", line: line)
        XCTAssertNil(fixture.read(home + "/out-\(tag)"), line: line)
    }

    func testASplitPaneIsSandboxed() throws {
        let (pane, listed) = try split("--sandbox")
        XCTAssertEqual(listed["sandboxed"] as? Bool, true)
        XCTAssertEqual(listed["sandbox_root"] as? String, fixture.workspace)
        try assertConfined(pane, "a")
        try type("echo \"t=[$SECRET_TOKEN] s=$CORTLAND_SANDBOX l=$options[login]\"", in: pane, until: "t=[] s=1 l=on")
        try type("git config x.y z || echo config-$((1 + 1))", in: pane, until: "config-2")

        let info = try info(pane)
        XCTAssertEqual(info["pane_id"] as? String, pane)
        XCTAssertEqual(info["sandboxed"] as? Bool, true)
        XCTAssertEqual(info["network"] as? Bool, true)
        XCTAssertEqual(info["root"] as? String, fixture.workspace)
        let rules = try XCTUnwrap(info["rules"] as? [[String: String]])
        XCTAssertTrue(rules.contains(["path": fixture.workspace, "mode": "rw"]))
        XCTAssertTrue(rules.contains(["path": fixture.workspace + "/.git/config", "mode": "ro"]))
        XCTAssertTrue(rules.contains(["path": fixture.home + "/.ssh", "mode": "deny"]))

        let source = try self.info(Self.source)
        XCTAssertEqual(source["sandboxed"] as? Bool, false)
        XCTAssertEqual(Set(source.keys), ["pane_id", "sandboxed"])
        let (plain, _) = try split()
        try type("echo out > ~/plain; echo plain-$?", in: plain, until: "plain-0")
    }

    func testNoNetworkImpliesTheSandbox() throws {
        // Nothing listens there: with the network, the connection is refused instead.
        let connect = "echo > /dev/tcp/127.0.0.1/9; exec sleep 60"
        let (pane, _) = try split("--no-network", "--exec", "/bin/bash", "-c", connect)
        let info = try info(pane)
        XCTAssertEqual(info["sandboxed"] as? Bool, true)
        XCTAssertEqual(info["network"] as? Bool, false)
        try waitUntil("the connection is denied") {
            try self.ctl(["pane", "read", pane]).output.contains("Operation not permitted")
        }
        let (online, _) = try split("--sandbox", "--exec", "/bin/bash", "-c", connect)
        try waitUntil("the connection is refused") {
            try self.ctl(["pane", "read", online]).output.contains("Connection refused")
        }
    }

    func testItStaysSandboxedAfterATakeover() throws {
        let (pane, _) = try split("--sandbox")
        try assertConfined(pane, "before")
        let before = try info(pane)
        try startDaemon("new", takeover: true)
        try waitUntil("the old cortlandd exits") { !self.processes[0].isRunning }
        XCTAssertEqual(try info(pane) as NSDictionary, before as NSDictionary)
        try assertConfined(pane, "after")
    }
}
