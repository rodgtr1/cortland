import CortlandDaemonProtocol
import CortlandTelemetryCore
import Darwin
import XCTest
@testable import Cortland
@testable import CortlandCore

/// What PaneLaunch makes of a sandbox request.
@MainActor
final class SandboxLaunchTests: XCTestCase {
    private var fixture: SandboxFixture!

    override func setUp() async throws { fixture = try SandboxFixture() }
    override func tearDown() async throws { fixture.remove() }

    private func plan(_ config: SandboxConfig = SandboxConfig(), network: Bool? = nil, in directory: String? = nil,
                      shell: String = "/bin/zsh", command: [String]? = nil, environment: [String] = [],
                      mode: ApprovalMode = .ask, sandboxed: Bool = true, within: PaneLaunch.SandboxState? = nil) -> PaneLaunch.Plan {
        PaneLaunch.build(PaneLaunch.Request(
            paneID: UUID().uuidString, shell: shell, startDirectory: directory ?? fixture.workspace,
            homeDirectory: fixture.home, command: command, baseEnvironment: environment, socketPath: fixture.controlSocket,
            approvalMode: mode, approvalModeFilePath: fixture.home + "/approval-mode",
            sandbox: sandboxed ? .init(config: config, allowNetwork: network, daemonSocketPath: fixture.daemonSocket, within: within) : nil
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
        XCTAssertEqual(shell.sandbox?.withoutRules, .init(root: fixture.workspace, allowNetwork: true, gitConfigProtected: true),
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
        let plain = plan(environment: ["SECRET=x", "PATH=/bin", "CORTLAND_SANDBOX=1", "CORTLAND_SANDBOX_ROOT=/old",
                                       "CORTLAND_SANDBOX_SHIM_DIR=/old"], sandboxed: false)
        XCTAssertEqual(plain.executable, "/bin/zsh")
        XCTAssertEqual(plain.execName, "-zsh")
        XCTAssertNil(plain.sandbox)
        XCTAssertEqual(plain.sandboxMeta, [:])
        XCTAssertEqual(value("SECRET", plain), "x")
        XCTAssertNil(value("CORTLAND_SANDBOX", plain), "inherited from a sandboxed pane")
        XCTAssertNil(value("CORTLAND_SANDBOX_ROOT", plain))
        XCTAssertNil(value("CORTLAND_SANDBOX_SHIM_DIR", plain))
        XCTAssertEqual(value("PATH", plain), "/bin")
    }

    func testOnlyAllowedVariablesGetIn() {
        var config = SandboxConfig()
        config.env = ["API_KEY"]
        let inside = plan(config, environment: ["PATH=/bin", "LC_ALL=C", "TOKEN=t", "API_KEY=k", "CORTLAND_DAEMON_SOCKET=/d",
                                                "TMPDIR=\(fixture.userFolder)/T"])
        let shims = fixture.home + "/.config/cortland/sandbox-shims"
        for (name, wanted) in ["PATH": shims + ":/bin", "CORTLAND_SANDBOX_SHIM_DIR": shims, "LC_ALL": "C", "API_KEY": "k", "TERM": "xterm-256color",
                               "CODEX_CA_CERTIFICATE": "/etc/ssl/cert.pem", "CORTLAND_SOCKET_PATH": fixture.controlSocket] {
            XCTAssertEqual(value(name, inside), wanted, name)
        }
        XCTAssertNil(value("TOKEN", inside))
        XCTAssertNil(value("CORTLAND_DAEMON_SOCKET", inside))
        XCTAssertEqual(value("BROWSER", inside), shims + "/open")
        XCTAssertEqual(value("BROWSER", plan(config, environment: ["BROWSER=firefox"])), shims + "/open", "not passed in")
        config.env = ["BROWSER"]
        XCTAssertEqual(value("BROWSER", plan(config, environment: ["BROWSER=firefox"])), "firefox", "the person's own")
        XCTAssertNil(value("BROWSER", plan(config, environment: [], sandboxed: false)))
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
        XCTAssertEqual(plan.sandbox?.withoutRules, .init(root: "", allowNetwork: true, gitConfigProtected: false))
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

    /// Claude Code's own folder for the pane, and the login it shares.
    func testClaudeCodeGetsAFolderOfItsOwn() throws {
        let real = fixture.home + "/.claude"
        for name in ["settings.json", ".credentials.json"] { try fixture.write("{}", to: real + "/" + name) }
        try fixture.makeFolder(real + "/backups")
        let first = plan(), second = plan()
        let folder = try XCTUnwrap(Sandbox.claudeFolder(in: first.sandboxRules))
        XCTAssertNotEqual(folder, Sandbox.claudeFolder(in: second.sandboxRules))
        XCTAssertEqual(value("CLAUDE_CONFIG_DIR", first), folder + "/.claude")
        XCTAssertEqual(value("CLAUDE_SECURESTORAGE_CONFIG_DIR", first), real)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder + "/.claude").sorted(),
                       ["history.jsonl", "projects", "settings.json"], "no copy of a file that isn't there")
        XCTAssertNil(value("CLAUDE_CONFIG_DIR", plan(sandboxed: false)))

        // Its checks use it too; a folder the person chose stays theirs.
        let confinement = try XCTUnwrap(Verify.Confinement.of(
            root: fixture.workspace, own: first.sandbox, panes: [], config: SandboxConfig(), home: fixture.home,
            controlSocketPath: fixture.controlSocket, daemonSocketPath: fixture.daemonSocket).get())
        XCTAssertEqual(confinement.environment(["PATH": "/bin"])["CLAUDE_CONFIG_DIR"], folder + "/.claude")
        var config = SandboxConfig()
        config.env = ["CLAUDE_CONFIG_DIR"]
        let chosen = plan(config, environment: ["CLAUDE_CONFIG_DIR=/theirs"])
        XCTAssertEqual(value("CLAUDE_CONFIG_DIR", chosen), "/theirs")
        XCTAssertNil(value("CLAUDE_SECURESTORAGE_CONFIG_DIR", chosen))

        Sandbox.removeClaudeFolder(in: first.sandboxRules)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        XCTAssertEqual(fixture.read(real + "/settings.json"), "{}", "only the link to it")
        // A folder that isn't one of these is never deleted.
        XCTAssertNil(Sandbox.claudeFolder(in: [.init(path: fixture.workspace, mode: .readWrite)]))
    }

    /// Left by a Mac that went down: from before it last started.
    func testOldClaudeFoldersAreRemoved() throws {
        let folder = try XCTUnwrap(Sandbox.claudeFolder(in: plan().sandboxRules))
        _ = plan()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder), "another pane's")
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: folder)
        _ = plan()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
    }

    func testAListOfHostsIsAllItReaches() throws {
        var config = SandboxConfig()
        config.env = ["HTTPS_PROXY"]
        config.allowHosts = ["a.test", "10.0.0.1"]
        config.profiles = [.init(path: fixture.workspace, allowHosts: ["b.test:8443"])]
        try fixture.makeRepository()
        var limited = plan(config, environment: ["HTTPS_PROXY=http://10.0.0.9:3128"])
        XCTAssertEqual(limited.sandbox?.hosts, ["a.test", "10.0.0.1", "b.test:8443"])
        XCTAssertEqual(limited.sandbox?.networkMode, "listed")
        XCTAssertTrue(limited.args.contains { $0.contains(#"In allow_hosts in config.toml, these allow nothing: "10.0.0.1": "#) })
        XCTAssertEqual(limited.environment.filter { $0.hasPrefix("HTTPS_PROXY=") }.count, 1)
        XCTAssertEqual(PaneLaunch.SandboxState(meta: limited.sandboxMeta), limited.sandbox)
        let name = try XCTUnwrap(limited.proxyName)
        XCTAssertEqual(limited.sandboxMeta["sandboxProxyName"], .string(name))
        XCTAssertNotEqual(plan(config).proxyName, name, "each its own")

        // cortlandd says the port, once it has one.
        XCTAssertTrue(limited.args[1].contains("localhost:CORTLAND_PROXY_PORT"))
        var arguments = limited.args, environment = limited.environment
        Sandbox.ProxyAccess(port: 50123, name: name).setPort(in: &arguments, &environment)
        XCTAssertFalse((arguments + environment).contains { $0.contains("CORTLAND_PROXY_PORT") })
        XCTAssertTrue(arguments[1].contains(#"(deny network*)"# + "\n" + #"(allow network-outbound (remote ip "localhost:50123"))"#))
        XCTAssertEqual(Array(arguments.dropFirst(2)), Array(limited.args.dropFirst(2)))
        for variable in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] {
            XCTAssertTrue(environment.contains("\(variable)=http://127.0.0.1:50123"), variable)
        }

        // An empty list allows nothing, and is still a list.
        config.allowHosts = []
        config.profiles = nil
        limited = plan(config)
        XCTAssertEqual(limited.sandbox?.hosts, [])
        XCTAssertNotNil(limited.proxyName)

        // Offline wins, wherever it's said.
        config.allowHosts = ["a.test"]
        for offline in [plan(config, network: false), plan({ var c = config; c.allowNetwork = false; return c }()),
                        plan({ var c = config; c.profiles = [.init(path: fixture.workspace, allowNetwork: false)]; return c }())] {
            XCTAssertEqual(offline.sandbox?.networkMode, "offline")
            XCTAssertNil(offline.sandbox?.hosts)
            XCTAssertNil(offline.proxyName)
            XCTAssertNil(value("HTTPS_PROXY", offline))
        }
        XCTAssertEqual(plan(config, network: true).sandbox?.hosts, ["a.test"], "asking for the network doesn't lift it")
        XCTAssertNil(plan().sandbox?.hosts)
        XCTAssertFalse(plan().args[1].contains("(deny network*)"))
    }

    func testAPaneNeverGetsMoreHostsThanTheOneItComesFrom() throws {
        try fixture.makeRepository()
        let within = PaneLaunch.SandboxState(root: fixture.workspace, allowNetwork: true, hosts: ["*.a.test"], gitConfigProtected: true)
        var config = SandboxConfig()
        XCTAssertEqual(plan(config, network: true, within: within).sandbox?.hosts, ["*.a.test"])
        config.allowHosts = ["a.test"]
        XCTAssertEqual(plan(config, within: within).sandbox?.hosts, ["*.a.test"])
        config.allowHosts = ["x.a.test"]
        XCTAssertEqual(plan(config, within: within).sandbox?.hosts, ["x.a.test"])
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
        func paneSplitController(_ controller: PaneSplitController, didClosePane pane: PaneModel, at index: Int) {
            tab.panes.removeAll { $0.id == pane.id }
        }
        var automationTabs: [TabModel] { [tab] }
        var activeAutomationTabID: UUID? { tab.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) {}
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

    private func send(_ json: String, to coordinator: AutomationCoordinator,
                      from caller: SandboxedCaller? = nil) throws -> IPCResponse {
        let request = try JSONDecoder().decode(IPCCommand.self, from: Data(json.utf8))
        guard case .command(let command) = IPCCommandType.parse(request) else { throw DaemonTestError("not parsed: \(json)") }
        let box = Box()
        let answered = expectation(description: "answered")
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: command, fromProcess: 0, sandboxedCaller: caller,
                              onClientDisconnect: { _ in }) {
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

    /// The window's real tabs, for what cortlandd opens in it.
    private final class TabsHost: AutomationHost, TabHost {
        lazy var tabController = TabController(host: self)
        let tabContentView = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let tabConfig = Config()
        func reloadTabBar() {}
        func syncSidebarToActiveTab() {}
        func refreshAgentsBadge() {}
        func updateSidebarDirectory(_ path: String) {}
        func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool { true }

        var automationTabs: [TabModel] { tabController.tabs }
        var activeAutomationTabID: UUID? { tabController.activeTab?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { tabController.splitController(forTab: tabID) }
        // As MainWindowController does.
        func automationCreateNewTab(workingDirectory: String?) { tabController.createNewTab(workingDirectory: workingDirectory) }
        func automationCreateNewTab(workingDirectory: String?, command: [String]?, sandbox: PaneSandboxChoice) {
            tabController.createNewTab(workingDirectory: workingDirectory, command: command, sandbox: sandbox)
        }
        func automationOpenBackgroundTab(title: String, workingDirectory: String, command: [String],
                                         sandbox: PaneSandboxChoice) -> (TabModel, PaneModel)? {
            tabController.openBackgroundTab(title: title, workingDirectory: workingDirectory, command: command, sandbox: sandbox)
        }
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    /// A queue's new lead: a tab "Lead" behind the one in front, where its agent
    /// starts, with its files opened to it. Nobody but cortlandd opens either.
    func test_onlyCortlanddOpensExtraPaths() throws {
        let tabs = TabsHost()
        let coordinator = AutomationCoordinator(host: tabs)
        let client = DaemonControlClient()
        coordinator.attachDaemonControlClient(client) {}
        defer {
            coordinator.detachDaemonControlClient()
            tabs.tabController.tabs.flatMap(\.panes).forEach { $0.shutdown() }
        }
        tabs.tabController.createNewTab(workingDirectory: fixture.workspace, command: ["/bin/sleep", "60"])
        let front = try XCTUnwrap(tabs.tabController.activeTab), pane = try XCTUnwrap(front.panes.first)
        let files = Sandbox.realPath(fixture.home) + "/files", started = fixture.workspace + "/started"
        try fixture.write("brief\n", to: files + "/brief.md")
        func ask(peerPid: Int64 = 0, restricted: Bool = false, _ more: [String: JSONValue]) {
            client.onForwardRequest?(ForwardRequestMessage(reqId: 1, restricted: restricted, peerPid: peerPid, request: [
                "action": .string("pane_split"), "direction": .string("right"), "new_tab_title": .string("Lead"),
                "cwd": .string(fixture.workspace), "sandbox_ro": .array([.string(files)]),
                "command": .array([.string("/usr/bin/touch"), .string(started)]),
            ].merging(more) { $1 }))
            RunLoop.main.run(until: Date() + 0.1)
        }
        func opensFiles(_ pane: PaneModel) -> Bool {
            pane.terminalViewController?.sandbox?.rules.contains { $0.path == files } == true
        }

        ask([:])
        XCTAssertEqual(tabs.tabController.tabs.count, 2)
        let lead = try XCTUnwrap(tabs.tabController.tabs.last)
        XCTAssertEqual(lead.customTitle, "Lead")
        XCTAssertTrue(tabs.tabController.activeTab === front, "in the background")
        let deadline = Date() + 15
        while !FileManager.default.fileExists(atPath: started), Date() < deadline { RunLoop.main.run(until: Date() + 0.05) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started), "its program starts though its tab was never in front")
        XCTAssertNil(lead.panes.first?.terminalViewController?.sandbox)

        ask(["sandbox": .bool(true)])
        XCTAssertEqual(tabs.tabController.tabs.count, 3)
        let boxed = try XCTUnwrap(tabs.tabController.tabs.first { $0.panes.first?.terminalViewController?.sandbox != nil }?.panes.first)
        XCTAssertEqual(boxed.terminalViewController?.sandbox?.workspace, Sandbox.realPath(fixture.workspace))
        XCTAssertEqual(boxed.terminalViewController?.sandbox?.rules.first { $0.path == files }?.mode, .readOnly)

        // Anyone else's request is a plain split, or nothing.
        for (pid, restricted) in [(Int64(getpid()), false), (Int64(getpid()), true), (0, true)] {
            for named in [true, false] {
                ask(peerPid: pid, restricted: restricted,
                    ["sandbox": .bool(true)].merging(named ? ["pane_id": .string(pane.id.uuidString)] : [:]) { $1 })
            }
        }
        XCTAssertEqual(tabs.tabController.tabs.count, 3)
        let all = tabs.tabController.tabs.flatMap(\.panes)
        all.forEach { $0.terminalViewController?.loadViewIfNeeded() }
        XCTAssertGreaterThan(front.panes.count, 1, "a program's own split opens")
        XCTAssertEqual(all.filter(opensFiles).map(\.id), [boxed.id])
    }

    /// `new_tab` as cortlandd forwards it: its command line runs in the new tab,
    /// and in the caller's own sandbox when it has one.
    func testANewTabRunsItsCommandLine() throws {
        try fixture.makeRepository()
        let tabs = TabsHost()
        let coordinator = AutomationCoordinator(host: tabs)
        let client = DaemonControlClient()
        coordinator.attachDaemonControlClient(client) {}
        defer {
            coordinator.detachDaemonControlClient()
            tabs.tabController.tabs.flatMap(\.panes).forEach { $0.shutdown() }
        }
        func ask(_ fields: [String: JSONValue], from caller: UUID? = nil) {
            client.onForwardRequest?(ForwardRequestMessage(
                reqId: 1, restricted: caller != nil, peerPid: 1, callerPane: caller?.uuidString,
                request: fields.merging(["action": .string("new_tab"), "cwd": .string(fixture.workspace)]) { old, _ in old }))
            RunLoop.main.run(until: Date() + 0.1)
        }
        func terminal() throws -> TerminalViewController {
            let terminal = try XCTUnwrap(tabs.tabController.activeTab?.panes.first?.terminalViewController)
            terminal.loadViewIfNeeded()
            terminal.view.layoutSubtreeIfNeeded()
            return terminal
        }

        // What it was given and where it ran, from the program itself.
        let brief = String(repeating: "It's broken:\n\tsee \"greet.txt\" and $HOME.\n", count: 150) + "End"
        let quoted = "'" + brief.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        ask(["exec": .string("pwd -P > where; printf %s \(quoted) > got.tmp; mv got.tmp got; exec sleep 60")])
        XCTAssertEqual(tabs.tabController.tabs.count, 1)
        XCTAssertTrue(try terminal().startedWithCommand)
        let deadline = Date() + 15
        while fixture.read(fixture.workspace + "/got") == nil, Date() < deadline { RunLoop.main.run(until: Date() + 0.05) }
        XCTAssertEqual(fixture.read(fixture.workspace + "/got"), brief)
        XCTAssertEqual(fixture.read(fixture.workspace + "/where"), Sandbox.realPath(fixture.workspace) + "\n")

        for shell: [String: JSONValue] in [[:], ["exec": .string("")]] {
            ask(shell)
            XCTAssertFalse(try terminal().startedWithCommand)
        }
        XCTAssertEqual(tabs.tabController.tabs.count, 3)

        ask(["exec": .string(String(repeating: "x", count: 32_769))])
        XCTAssertEqual(tabs.tabController.tabs.count, 3, "too long")

        // From a sandboxed pane.
        tabs.tabController.createNewTab(workingDirectory: fixture.workspace, command: ["/bin/sleep", "60"],
                                        sandbox: PaneSandboxChoice(sandboxed: true, allowNetwork: false))
        let sandbox = try XCTUnwrap(terminal().sandbox)
        let caller = try XCTUnwrap(tabs.tabController.activeTab?.panes.first).id
        ask(["exec": .string("exec sleep 60")], from: caller)
        XCTAssertEqual(tabs.tabController.tabs.count, 5)
        XCTAssertNotEqual(tabs.tabController.activeTab?.panes.first?.id, caller)
        XCTAssertTrue(try terminal().startedWithCommand)
        XCTAssertEqual(try terminal().sandbox?.withoutRules, sandbox.withoutRules)
        ask(["exec": .string("exec sleep 60"), "cwd": .string(fixture.home)], from: caller)
        XCTAssertEqual(tabs.tabController.tabs.count, 5, "outside its workspace")
    }

    func testASplitStartsSandboxedWhenAsked() throws {
        let asked = try XCTUnwrap(split(#","sandbox":true"#))
        XCTAssertEqual(asked.workspace, fixture.workspace)
        XCTAssertTrue(asked.allowNetwork)
        XCTAssertEqual(try split(#","sandbox":true,"sandbox_network":false"#)?.allowNetwork, false)
        XCTAssertNil(try split(""))
    }

    /// What the window lets a caller in a sandboxed pane do.
    func testASandboxedCallerIsRestrictedHereToo() throws {
        try fixture.makeRepository()
        XCTAssertNotNil(try split(#","sandbox":true,"sandbox_network":false"#))
        let (plain, boxed) = (host.tab.panes[0], try XCTUnwrap(host.tab.panes.last))
        let sandbox = try XCTUnwrap(boxed.terminalViewController?.sandbox)
        let caller = SandboxedCaller(paneID: boxed.id, sandbox: sandbox)
        let coordinator = AutomationCoordinator(host: host)
        func error(_ json: String) throws -> String? { try send(json, to: coordinator, from: caller).error }
        func named(_ action: String, _ pane: PaneModel, _ more: String = "") -> String {
            #"{"action":"\#(action)","pane_id":"\#(pane.id.uuidString)","text":"x","direction":"right"\#(more)}"#
        }

        for action in ["pane_send_text", "pane_run", "pane_read", "pane_close", "pane_focus", "pane_split", "pane_message"] {
            XCTAssertEqual(try error(named(action, plain)), SandboxCaller.paneRefusal, action)
        }
        XCTAssertEqual(try error(#"{"action":"approval_resolve","id":1,"accepted":true}"#), SandboxCaller.refusal("approval_resolve"))
        XCTAssertEqual(try error(#"{"action":"focus_attention"}"#), SandboxCaller.refusal("focus_attention"))
        XCTAssertEqual(try error(named("verify_run", plain)), SandboxCaller.paneRefusal)
        XCTAssertEqual(try error(#"{"action":"task_status","task":"tzzzz"}"#), "No task tzzzz")
        XCTAssertNotNil(try error(named("pane_split", boxed, #","cwd":"\#(fixture.home)""#)))
        let listed = try send(#"{"action":"pane_list"}"#, to: coordinator, from: caller).result?.panes
        XCTAssertEqual(listed?.map(\.paneID), [boxed.id.uuidString.lowercased()])

        // A nested repository, which the sandbox could have made, and more than it has.
        try fixture.makeFolder(fixture.workspace + "/nested/.git")
        let more = #","cwd":"\#(fixture.workspace)/nested","command":["/usr/bin/true"],"sandbox":false,"sandbox_network":true"#
        XCTAssertNil(try error(named("pane_split", boxed, more)))
        let new = try XCTUnwrap(host.tab.panes.first { $0.id != plain.id && $0.id != boxed.id })
        new.terminalViewController?.loadViewIfNeeded()
        new.terminalViewController?.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(new.terminalViewController?.sandbox?.withoutRules, sandbox.withoutRules)

        // cortlandd says who asks: a pane this window doesn't know gets nothing.
        for (pane, known) in [(boxed.id.uuidString, true), (plain.id.uuidString, false), (UUID().uuidString, false)] {
            let message = ForwardRequestMessage(reqId: 1, restricted: true, peerPid: 1, callerPane: pane, request: [:])
            if case .success(let found) = coordinator.sandboxedCaller(forwarded: message) {
                XCTAssertTrue(known && found?.paneID == boxed.id)
            } else { XCTAssertFalse(known) }
        }

        // Its checks' sandbox outlives it.
        boxed.shutdown()
        host.tab.panes.removeAll { $0.id == boxed.id }
        XCTAssertEqual(TerminalViewController.sandboxes[boxed.id], sandbox)
        XCTAssertNil(TerminalViewController.sandboxes[plain.id])
    }

    /// Panes in its workspace are its to see, but not the tasks they're on.
    func testAPanesTaskIsKnownOnlyToThoseOnItHereToo() throws {
        try fixture.makeRepository()
        XCTAssertNotNil(try split(#","sandbox":true"#))
        let coordinator = AutomationCoordinator(host: host)
        let source = try XCTUnwrap(host.tab.panes.last).id.uuidString
        for _ in 0..<2 {
            XCTAssertNil(try self.send(#"{"action":"pane_split","pane_id":"\#(source)","direction":"down","sandbox":true}"#, to: coordinator).error)
        }
        for pane in host.tab.panes {
            pane.terminalViewController?.loadViewIfNeeded()
            pane.terminalViewController?.view.layoutSubtreeIfNeeded()
        }
        let panes = host.tab.panes.filter { $0.terminalViewController?.sandbox != nil }
        XCTAssertEqual(panes.count, 3)
        let (boxed, lead, helper) = (panes[0], panes[1], panes[2])
        coordinator.desk.tasks["tk3f9"] = TaskBoard.Task(
            id: "tk3f9", title: "Rename", request: "Rename it", leadPane: lead.id, file: "", created: Date(),
            workers: [.init(id: "tk3f9.1", paneID: helper.id, role: "impl", part: "it", doneWhen: "", command: "claude", status: "working")])
        coordinator.desk.parentOf[helper.id] = lead.id
        func send(_ json: String, _ pane: PaneModel?) throws -> IPCResponse {
            try self.send(json, to: coordinator, from: try pane.map {
                SandboxedCaller(paneID: $0.id, sandbox: try XCTUnwrap($0.terminalViewController?.sandbox))
            })
        }
        func details(_ caller: PaneModel?, _ target: PaneModel) throws -> [[String?]] {
            let id = target.id.uuidString.lowercased()
            let listed = try send(#"{"action":"pane_list"}"#, caller).result?.panes?.first { $0.paneID == id }
            let answers = try ["pane_current", "pane_rename"].map {
                try send(#"{"action":"\#($0)","pane_id":"\#(id)","name":""}"#, caller).result?.pane
            }
            return try ([listed] + answers).map {
                let info = try XCTUnwrap($0, "still listed")
                return [info.task, info.worker, info.role, info.taskStatus, info.leads]
            }
        }
        let leads: [String?] = [nil, nil, nil, nil, "tk3f9"], works: [String?] = ["tk3f9", "tk3f9.1", "impl", "working", nil]
        let nothing = [String?](repeating: nil, count: 5)
        for caller in [lead, helper, nil] {
            XCTAssertEqual(try details(caller, lead), [leads, leads, leads])
            XCTAssertEqual(try details(caller, helper), [works, works, works])
            XCTAssertNil(try send(#"{"action":"pane_current","pane_id":"tk3f9.1"}"#, caller).error)
        }
        XCTAssertEqual(try details(boxed, lead), [nothing, nothing, nothing])
        XCTAssertEqual(try details(boxed, helper), [nothing, nothing, nothing])
        XCTAssertNotNil(try send(#"{"action":"pane_current","pane_id":"tk3f9.1"}"#, boxed).error)
        XCTAssertEqual(try send(#"{"action":"wait_children","pane_id":"\#(lead.id.uuidString)","timeout_ms":1}"#, boxed).error,
                       SandboxCaller.childrenRefusal)
    }

    /// Asked for by a pane in the folder above, before it changes that folder.
    func testASplitTakesTheWorkspaceOfThePaneItSplitsHereToo() throws {
        try fixture.makeRepository()
        let sub = fixture.workspace + "/sub"
        try fixture.makeRepository(sub)
        XCTAssertNotNil(try split(#","sandbox":true"#))
        let coordinator = AutomationCoordinator(host: host)
        let outer = try XCTUnwrap(host.tab.panes.last)
        func open(_ source: PaneModel, _ folder: String, from caller: SandboxedCaller?, _ more: String = "") throws -> PaneModel {
            let known = Set(host.tab.panes.map(\.id))
            XCTAssertNil(try send(#"{"action":"pane_split","pane_id":"\#(source.id.uuidString)","direction":"down","sandbox":true,"cwd":"\#(folder)"\#(more)}"#,
                                  to: coordinator, from: caller).error)
            return try XCTUnwrap(host.tab.panes.first { !known.contains($0.id) })
        }
        func start(_ pane: PaneModel) -> PaneLaunch.SandboxState? {
            pane.terminalViewController?.loadViewIfNeeded()
            pane.terminalViewController?.view.layoutSubtreeIfNeeded()
            return pane.terminalViewController?.sandbox
        }
        let inner = try open(outer, sub, from: nil, #","sandbox_network":false"#)
        XCTAssertEqual(start(inner)?.workspace, sub)

        let sandbox = try XCTUnwrap(outer.terminalViewController?.sandbox)
        var offline = sandbox
        offline.allowNetwork = false
        let new = start(try open(inner, fixture.workspace, from: SandboxedCaller(paneID: outer.id, sandbox: offline), #","sandbox_network":true"#))
        XCTAssertEqual(new?.workspace, sub, "whatever folder it asks for")
        XCTAssertEqual(new?.allowNetwork, false, "offline as its caller is")
    }

    func testALeadEndsOnlyWorkersItMayDriveHereToo() throws {
        try fixture.makeRepository()
        let sibling = try fixture.makeWorktree()
        XCTAssertNotNil(try split(#","sandbox":true"#))
        let coordinator = AutomationCoordinator(host: host)
        let lead = try XCTUnwrap(host.tab.panes.last)
        func open(in folder: String) throws -> PaneModel {
            let known = Set(host.tab.panes.map(\.id))
            XCTAssertNil(try send(#"{"action":"pane_split","pane_id":"\#(lead.id.uuidString)","direction":"down","sandbox":true,"cwd":"\#(folder)"}"#,
                                  to: coordinator).error)
            let pane = try XCTUnwrap(host.tab.panes.first { !known.contains($0.id) })
            pane.terminalViewController?.loadViewIfNeeded()
            pane.terminalViewController?.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(pane.terminalViewController?.sandbox?.workspace, folder)
            return pane
        }
        let (far, near, last) = (try open(in: sibling), try open(in: fixture.workspace), try open(in: fixture.workspace))
        coordinator.desk.tasks["tk3f9"] = TaskBoard.Task(
            id: "tk3f9", title: "Rename", request: "r", leadPane: lead.id, file: fixture.home + "/tk3f9.md", created: Date(),
            workers: [far, near, last].enumerated().map { index, pane in
                .init(id: "tk3f9.\(index + 1)", paneID: pane.id, role: "", part: "it", doneWhen: "", command: "claude", status: "reported")
            })
        let caller = SandboxedCaller(paneID: lead.id, sandbox: try XCTUnwrap(lead.terminalViewController?.sandbox))
        func error(_ action: String, _ pane: PaneModel) throws -> String? {
            try send(#"{"action":"\#(action)","pane_id":"\#(pane.id.uuidString)","task":"tk3f9","force":true}"#, to: coordinator, from: caller).error
        }
        for action in ["task_accept", "task_close"] {
            XCTAssertEqual(try error(action, far), SandboxCaller.paneRefusal, action)
            XCTAssertNil(try error(action, near), action)
        }
        XCTAssertEqual(host.tab.panes.map(\.id).filter { [far.id, near.id, last.id].contains($0) }.count, 2)
        XCTAssertNil(try error("task_done", last))
        XCTAssertTrue(host.tab.panes.contains { $0.id == far.id }, "not its to close")
        XCTAssertFalse(host.tab.panes.contains { $0.id == last.id })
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
        try startSource()
    }

    private func startSource() throws {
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

    private func info(_ pane: String) throws -> [String: Any] {
        let output = try ctl(["pane", "sandbox-info", pane]).output
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any], output)
    }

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
        XCTAssertEqual(info["network_mode"] as? String, "open")
        XCTAssertEqual(info["root"] as? String, fixture.workspace)
        XCTAssertEqual(Set(info.keys), ["pane_id", "sandboxed", "network", "network_mode", "root", "mounts"])
        let mounts = try XCTUnwrap(info["mounts"] as? [[String: String]])
        XCTAssertTrue(mounts.contains(["path": "/", "mode": "ro"]))
        XCTAssertTrue(mounts.contains(["path": fixture.workspace, "mode": "rw"]))
        XCTAssertTrue(mounts.contains(["path": fixture.workspace + "/.git/config", "mode": "ro"]))
        XCTAssertTrue(mounts.contains(["path": fixture.home + "/.ssh", "mode": "none"]))
        XCTAssertEqual(Set(mounts.compactMap { $0["mode"] }), ["rw", "ro", "none"])

        XCTAssertEqual(try self.info(Self.source) as NSDictionary, ["pane_id": Self.source, "sandboxed": false])
        let (plain, _) = try split()
        try type("echo out > ~/plain; echo plain-$?", in: plain, until: "plain-0")
    }

    /// SwiftPM's own sandbox can't start in the pane's; the control is the
    /// same build without the shim.
    @MainActor
    func testSwiftBuildsInASandboxedPane() throws {
        try fixture.makeSwiftPackage(fixture.workspace + "/tiny")
        try ShellIntegration.installSandboxShims(home: fixture.home)
        try ShellIntegration.installIntegration(home: fixture.home)
        let out = fixture.workspace + "/out"
        func build(_ swift: String, _ tag: String, in pane: String) throws -> String {
            _ = try ctl(["pane", "run", pane, "cd \(fixture.workspace)/tiny; rm -rf .build; { whence -p swift; \(swift) build; "
                + "echo status=$?; } > \(out)-\(tag) 2>&1; mv \(out)-\(tag) \(out)-\(tag).done"])
            try waitUntil("\(tag) ends: \(fixture.read(out + "-" + tag) ?? "")", timeout: 90) {
                self.fixture.read("\(out)-\(tag).done") != nil
            }
            return fixture.read("\(out)-\(tag).done") ?? ""
        }
        let (pane, _) = try split("--sandbox")
        let built = try build("swift", "shim", in: pane)
        XCTAssertTrue(built.hasPrefix(PaneLaunch.sandboxShimDirectoryPath(home: fixture.home) + "/swift\n"), built)
        XCTAssertTrue(built.hasSuffix("status=0\n"), built)
        let control = try build("/usr/bin/swift", "control", in: pane)
        XCTAssertTrue(control.contains("sandbox_apply: Operation not permitted"), control)
        XCTAssertFalse(control.hasSuffix("status=0\n"), control)

        let (plain, _) = try split()
        let outside = try build("swift", "plain", in: plain)
        XCTAssertTrue(outside.hasPrefix("/usr/bin/swift\n"), outside)
        XCTAssertTrue(outside.hasSuffix("status=0\n"), outside)
    }

    @MainActor
    func testASandboxedBashLoadsTheShellIntegration() throws {
        try ShellIntegration.installSandboxShims(home: fixture.home)
        try ShellIntegration.installIntegration(home: fixture.home)
        try fixture.write("PS1='ready$ '\nPROFILE=read\n", to: fixture.home + "/.bash_profile")
        try fixture.write("[approval]\nmode = \"ask\"\n[shell]\nprogram = \"/bin/bash\"\n", to: fixture.root + "/c.toml")
        try restartDaemon()
        let (pane, _) = try split("--sandbox")
        try type("type -p swift; echo \"$PROFILE $(type -t codex) s=$CORTLAND_SANDBOX\"", in: pane, until: "read function s=1")
        let screen = try ctl(["pane", "read", pane, "--source", "recent"]).output
        XCTAssertTrue(screen.contains("/sandbox-shims/swift"), screen)
    }

    /// From a program sandboxed in no pane, and from panes, by who they are.
    /// With no window, a link that's allowed still opens nothing.
    @MainActor
    func testLinksFromASandbox() throws {
        let link = "https://example.com/"
        let ctl = Self.binary("cortland-ctl").path
        let stray = try fixture.run(["/usr/bin/sandbox-exec", "-p", fixture.sandbox().profile, "/usr/bin/env",
                                     "CORTLAND_SOCKET_PATH=\(fixture.controlSocket)", ctl, "open-url", link])
        XCTAssertNotEqual(stray.status, 0)
        XCTAssertTrue(stray.output.contains(SandboxCaller.unknownPane("open_url")), stray.output)

        try ShellIntegration.installSandboxShims(home: fixture.home)
        let path = "PATH=\(PaneLaunch.sandboxShimDirectoryPath(home: fixture.home)):\((ctl as NSString).deletingLastPathComponent):$PATH"
        let (boxed, _) = try split("--sandbox")
        try type("\(path) open \(link)", in: boxed, until: "Cortland has no window open.")
        let (offline, _) = try split("--no-network")
        try type("\(path) open \(link)", in: offline, until: "Not allowed from an offline pane: open_url")
    }

    func testNoNetworkImpliesTheSandbox() throws {
        // Nothing listens there: with the network, the connection is refused instead.
        let connect = "echo > /dev/tcp/127.0.0.1/9; exec sleep 60"
        let (pane, _) = try split("--no-network", "--exec", "/bin/bash", "-c", connect)
        let info = try info(pane)
        XCTAssertEqual(info["sandboxed"] as? Bool, true)
        XCTAssertEqual(info["network"] as? Bool, false)
        XCTAssertEqual(info["network_mode"] as? String, "offline")
        try waitUntil("the connection is denied") {
            try self.ctl(["pane", "read", pane]).output.contains("Operation not permitted")
        }
        let (online, _) = try split("--sandbox", "--exec", "/bin/bash", "-c", connect)
        try waitUntil("the connection is refused") {
            try self.ctl(["pane", "read", online]).output.contains("Connection refused")
        }
    }

    // MARK: - Listed hosts

    private func configure(_ hosts: String, checks: String = "") throws {
        try fixture.write("[approval]\nmode = \"ask\"\n[shell]\nprogram = \"/bin/zsh\"\n[sandbox]\nallow_hosts = \(hosts)\n\(checks)",
                          to: fixture.root + "/c.toml")
    }

    /// Restarted without its panes, to read config.toml again.
    private func restartDaemon() throws {
        let process = processes.removeLast()
        process.terminate()
        process.waitUntilExit()
        client.close()
        try startDaemon("old")
        client = try connect()
        try startSource()
    }

    /// Reaches example.com and nothing else: on the internet, since the proxy
    /// connects to no other address.
    private func assertOnlyExampleCom(_ pane: String, _ tag: String) throws {
        let curl = "curl -sS -m 20 -o /dev/null -w '%{http_connect}/%{http_code}-\(tag)\\n' "
        try type(curl + "https://example.com", in: pane, until: "200/200-\(tag)")
        try type(curl + "https://www.iana.org", in: pane, until: "403/000-\(tag)")
        try type(curl + "https://example.com:8443", in: pane, until: "403/000-\(tag)")
        try type("curl -sS -m 5 --noproxy '*' https://1.1.1.1; echo direct-$?-\(tag)", in: pane, until: "direct-7-\(tag)")
    }

    private func proxyPort(_ pane: String) throws -> String {
        let file = fixture.workspace + "/" + UUID().uuidString
        try type("echo $HTTPS_PROXY > \(file); echo wrote-$?", in: pane, until: "wrote-0")
        return try XCTUnwrap(fixture.read(file)?.trimmingCharacters(in: .newlines).split(separator: ":").last.map(String.init))
    }

    func testALimitedPaneReachesOnlyItsHostsAcrossATakeover() throws {
        let check = "curl -sS -m 20 -o /dev/null -w '%{http_connect}' "
        try configure(#"["example.com"]"#, checks: """
        [verify]
        commands = [
          { name = "listed", run = "\(check) https://example.com" },
          { name = "unlisted", run = "\(check) https://www.iana.org" },
          { name = "direct", run = "\(check) --noproxy '*' https://1.1.1.1" },
        ]
        """)
        try restartDaemon()
        let (pane, _) = try split("--sandbox")
        var info = try info(pane)
        XCTAssertEqual(info["network"] as? Bool, true)
        XCTAssertEqual(info["network_mode"] as? String, "listed")
        XCTAssertEqual(info["allow_hosts"] as? [String], ["example.com"])
        try assertOnlyExampleCom(pane, "before")
        let port = try proxyPort(pane)
        info = try self.info(pane)
        let refused = try XCTUnwrap(info["refused_hosts"] as? [[String: Any]], "\(info)")
        XCTAssertEqual(refused.map { "\($0["host"] ?? ""):\($0["port"] ?? "")" }, ["example.com:8443", "www.iana.org:443"])
        XCTAssertEqual(refused.last?["config_line"] as? String, #"allow_hosts = ["example.com", "www.iana.org"]"#)

        func assertChecks(line: UInt = #line) throws {
            let reply = try ctl(["verify", "--pane", pane, "--wait"]).output
            let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any], reply)
            let checks = try XCTUnwrap(((answer["result"] as? [String: Any]) ?? answer)["checks"] as? [[String: Any]], reply)
            XCTAssertEqual(checks.map { $0["state"] as? String }, ["passed", "failed", "failed"], reply, line: line)
            XCTAssertTrue((checks[1]["output"] as? String ?? reply).contains("403"), reply, line: line)
            XCTAssertTrue(reply.contains("Cortland: its sandbox refused www.iana.org (allow_hosts in config.toml)."), reply, line: line)
        }
        try assertChecks()

        // A wider list now is for later panes only.
        try configure(#"["example.com", "www.iana.org"]"#, checks: """
        [verify]
        commands = [
          { name = "listed", run = "\(check) https://example.com" },
          { name = "unlisted", run = "\(check) https://www.iana.org" },
          { name = "direct", run = "\(check) --noproxy '*' https://1.1.1.1" },
        ]
        """)
        try startDaemon("new", takeover: true)
        try waitUntil("the old cortlandd exits") { !self.processes[0].isRunning }
        info = try self.info(pane)
        XCTAssertEqual(info["allow_hosts"] as? [String], ["example.com"])
        XCTAssertEqual(try proxyPort(pane), port)
        try assertOnlyExampleCom(pane, "after")
        try assertChecks()
        let (wider, _) = try split("--sandbox")
        XCTAssertEqual(try self.info(wider)["allow_hosts"] as? [String], ["example.com", "www.iana.org"])

        // Its proxy goes with it.
        XCTAssertEqual(try ctl(["pane", "close", pane]).status, 0)
        try waitUntil("its port is closed") {
            try self.fixture.run(["/usr/bin/nc", "-z", "-w", "1", "127.0.0.1", port]).status != 0
        }
    }

    func testALimitedPaneCannotUseAWiderOne() throws {
        try configure(#"["example.com", "www.iana.org"]"#)
        try restartDaemon()
        let (wide, _) = try split("--sandbox")
        let port = try proxyPort(wide)
        try configure(#"["example.com"]"#)
        try startDaemon("new", takeover: true)
        try waitUntil("the old cortlandd exits") { !self.processes[0].isRunning }
        let (narrow, _) = try split("--sandbox")
        let curl = "curl -sS -m 20 -o /dev/null -w '%{http_connect}/%{http_code}\\n' https://www.iana.org"
        try type(curl, in: wide, until: "200/200")
        try type("\(curl) -x http://127.0.0.1:\(port); echo curl-$?", in: narrow, until: "curl-7")

        let run = try ask(narrow, ["action": "pane_run", "pane_id": wide, "command": curl])
        XCTAssertTrue(run.contains(SandboxCaller.paneRefusal), run)
        // Nor can it open one: not wider than itself, whatever config.toml says by then.
        try configure(#"["example.com", "www.iana.org"]"#)
        try startDaemon("newest", takeover: true)
        try waitUntil("the second cortlandd exits") { !self.processes[1].isRunning }
        let reply = try ask(narrow, ["action": "pane_split", "pane_id": narrow, "direction": "right", "headless": true,
                                     "sandbox": false, "sandbox_network": true])
        let new = try XCTUnwrap((result(reply)["pane"] as? [String: Any])?["pane_id"] as? String, reply)
        XCTAssertEqual(try info(new)["allow_hosts"] as? [String], ["example.com"])
        try type(curl, in: new, until: "403/000")
    }

    func testALimitedPaneNeedsItsProxy() throws {
        try client.send(.spawn(SpawnRequest(
            program: "/usr/bin/touch", args: [fixture.workspace + "/ran"], cwd: fixture.workspace, replaceEnv: true, cols: 80, rows: 24,
            meta: ["sandbox": .bool(true), "sandboxAllowNetwork": .bool(true), "sandboxHosts": .array([.string("example.com")])]
        )))
        let reply = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.error, "the proxy for its allow_hosts couldn't start: it has no name")
        XCTAssertNil(fixture.read(fixture.workspace + "/ran"))
        // Nor does one whose profile was never told its proxy's port, as by an older cortlandd.
        var config = SandboxConfig()
        config.allowHosts = ["example.com"]
        let plan = PaneLaunch.build(.init(
            paneID: UUID().uuidString, startDirectory: fixture.workspace, homeDirectory: fixture.home,
            command: ["/usr/bin/touch", fixture.workspace + "/ran"], socketPath: fixture.controlSocket, approvalMode: .ask,
            approvalModeFilePath: fixture.home + "/approval-mode",
            sandbox: .init(config: config, daemonSocketPath: fixture.daemonSocket)))
        XCTAssertNotEqual(try fixture.run([plan.executable] + plan.args).status, 0)
        XCTAssertNil(fixture.read(fixture.workspace + "/ran"))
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

    /// Begun in a folder without conversations when the pane started: put in the
    /// real place once the agent says where it is, and when the pane ends.
    func testAPanesLaterConversationsAreKept() throws {
        let (pane, _) = try split("--sandbox")
        let projects = fixture.home + "/.claude/projects/"
        func begin(_ folder: String, _ id: String) throws -> String {
            let name = String((fixture.workspace + "/" + folder).map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
            try type("d=\"$CLAUDE_CONFIG_DIR/projects/\(name)\"; mkdir -p $d; echo '{\"cwd\":\"\(fixture.workspace)/\(folder)\"}' > $d/\(id).jsonl; echo \(id)-$?",
                     in: pane, until: "\(id)-0")
            return projects + name + "/\(id).jsonl"
        }
        let first = try begin("one", "first")
        XCTAssertNil(fixture.read(first))
        let helper = Self.binary("cortland-telemetry").path
        try type("echo '{\"hook_event_name\":\"SessionStart\",\"transcript_path\":\"'$d'/first.jsonl\"}' | '\(helper)'", in: pane, until: "ready$")
        try waitUntil("the reported one is in place") { self.fixture.read(first) != nil }
        try type("echo more >> $d/first.jsonl; echo more-$?", in: pane, until: "more-0")
        XCTAssertEqual(fixture.read(first)?.hasSuffix("more\n"), true, "the same file")

        let last = try begin("two", "last")
        XCTAssertNil(fixture.read(last))
        XCTAssertEqual(try ctl(["pane", "run", pane, "exit"]).status, 0)
        try waitUntil("the last one is in place") { self.fixture.read(last) != nil }
        try waitUntil("the pane's folder is gone") {
            try FileManager.default.contentsOfDirectory(atPath: self.fixture.home + "/Library/Application Support/Cortland/sandbox").isEmpty
        }
    }

    // MARK: - Signals

    private func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

    /// The process id written to `name` in the workspace, stopped when the test
    /// ends if it's still there.
    private func pid(_ name: String) throws -> pid_t {
        var pid: pid_t?
        try waitUntil("\(name) has a process id") {
            pid = self.fixture.read(self.fixture.workspace + "/" + name).flatMap { $0.hasSuffix("\n") ? pid_t($0.dropLast()) : nil }
            return pid != nil
        }
        let found = try XCTUnwrap(pid)
        addTeardownBlock { kill(found, SIGKILL) }
        return found
    }

    /// A program that hangups and requests to end don't stop, with its id in `name`.
    private func stubborn(_ name: String) -> String {
        #"/usr/bin/perl -e '$SIG{HUP} = $SIG{TERM} = "IGNORE"; open F, ">", "\#(name)"; print F "$$\n"; close F; sleep 60 while 1'"#
    }

    func testOrdinarySignalsWorkInASandboxedPane() throws {
        let (pane, _) = try split("--sandbox")
        func key(_ text: String) throws { XCTAssertEqual(try ctl(["pane", "send-text", pane, text]).status, 0) }
        /// Runs a program in front, and returns once it is.
        func inFront(_ name: String) throws -> pid_t {
            XCTAssertEqual(try ctl(["pane", "run", pane, "sh -c 'echo $$ > \(name); exec sleep 300'"]).status, 0)
            return try pid(name)
        }
        let interrupted = try inFront("interrupted")
        try key("\u{03}")
        try waitUntil("Ctrl-C ends it") { self.isGone(interrupted) }
        try type("echo int-$?", in: pane, until: "int-130")

        // Stopped, brought back, stopped again and killed.
        let stopped = try inFront("stopped")
        try key("\u{1A}")
        try type("jobs | grep -c suspended; echo listed-$?", in: pane, until: "listed-0")
        XCTAssertEqual(try ctl(["pane", "run", pane, "fg"]).status, 0)
        try waitUntil("fg continues it") { try self.fixture.run(["/bin/ps", "-o", "stat=", "-p", "\(stopped)"]).output.contains("+") }
        try key("\u{1A}")
        try type("kill %1; echo kill-$?", in: pane, until: "kill-0")
        try waitUntil("kill %1 ends it") { self.isGone(stopped) }
        try type("sleep 300 & echo $! > job; kill %1; wait $!; echo job-$?", in: pane, until: "job-143")

        // Not every macOS has one.
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/timeout") {
            try type("timeout 1 sleep 300; echo timeout-$?", in: pane, until: "timeout-124")
        }

        // A server, stopped by its id from a later command.
        try fixture.write("""
        import os, socket, time
        s = socket.create_server(("127.0.0.1", 0))
        open("port", "w").write("%d\\n" % s.getsockname()[1])
        open("server", "w").write("%d\\n" % os.getpid())
        while True: s.accept()[0].close()
        """, to: fixture.workspace + "/server.py")
        XCTAssertEqual(try ctl(["pane", "run", pane, "/usr/bin/python3 server.py &"]).status, 0)
        let server = try pid("server")
        let port = try XCTUnwrap(fixture.read(fixture.workspace + "/port")).trimmingCharacters(in: .newlines)
        func answers() throws -> Bool { try fixture.run(["/usr/bin/nc", "-z", "-w", "1", "127.0.0.1", port]).status == 0 }
        XCTAssertTrue(try answers())
        try type("sh -c 'kill $(cat server)'; echo server-$?", in: pane, until: "server-0")
        try waitUntil("the server is gone") { self.isGone(server) }
        XCTAssertFalse(try answers())

        // One whose parent has ended is launchd's child, and still this sandbox's.
        try type("sh -c '(sleep 300 & echo $! > orphan)'; echo left-$?", in: pane, until: "left-0")
        let orphan = try pid("orphan")
        try waitUntil("its parent has ended") {
            try self.fixture.run(["/bin/ps", "-o", "ppid=", "-p", "\(orphan)"]).output.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        }
        try type("sh -c 'kill $(cat orphan)'; echo orphan-$?", in: pane, until: "orphan-0")
        try waitUntil("it is gone") { self.isGone(orphan) }
    }

    func testAPaneCannotSignalAnotherInTheSameFolder() throws {
        let (one, _) = try split("--sandbox"), (two, _) = try split("--sandbox")
        XCTAssertEqual(try info(one)["root"] as? String, try info(two)["root"] as? String)
        try type("sleep 300 & echo $! > theirs; echo started-$?", in: two, until: "started-0")
        let theirs = try pid("theirs")
        try type("kill $(cat theirs); echo kill-$?", in: one, until: "kill-1")
        XCTAssertTrue(try ctl(["pane", "read", one, "--source", "recent"]).output.contains("operation not permitted"))
        XCTAssertFalse(isGone(theirs))
        try type("kill $(cat theirs); echo kill-$?", in: two, until: "kill-0")
        try waitUntil("its own pane ends it") { self.isGone(theirs) }
    }

    /// The shell, a job of its own in the background, and a program in front that
    /// ignores the hangup.
    func testClosingASandboxedPaneEndsWhatRanInIt() throws {
        let (pane, _) = try split("--sandbox")
        try type("echo $$ > shell; sleep 300 & echo $! > job; echo started-$?", in: pane, until: "started-0")
        XCTAssertEqual(try ctl(["pane", "run", pane, stubborn("front")]).status, 0)
        let all = try [pid("shell"), pid("job"), pid("front")]
        XCTAssertFalse(all.contains(where: isGone))
        XCTAssertEqual(try ctl(["pane", "close", pane]).status, 0)
        try waitUntil("they are gone") { all.allSatisfy(self.isGone) }
    }

    func testClosingASandboxedWorkerEndsIt() throws {
        try fixture.write("[approval]\nmode = \"ask\"\n[shell]\nprogram = \"/bin/zsh\"\n[sandbox]\nenabled = true\n",
                          to: fixture.root + "/c.toml")
        try restartDaemon()
        let (lead, _) = try split()
        let made = try result(ask(lead, ["action": "task_new", "text": "Wait"]))
        let task = try XCTUnwrap(made["task"] as? String, "\(made)")
        let reply = try ask(lead, [
            "action": "task_spawn", "task": task, "text": "Wait", "brief": false, "headless": true,
            "command": ["/bin/sh", "-c", "cd '\(fixture.workspace)'; sleep 300 & echo $! > straggler; " + stubborn("worker") + "; :"],
        ])
        let spawned = try result(reply)
        let all = try [pid("straggler"), pid("worker")]
        let panes = try result(ctl(["pane", "list"]).output)["panes"] as? [[String: Any]] ?? []
        let worker = try XCTUnwrap(panes.first { $0["worker"] as? String == "\(task).1" }, "\(spawned) \(panes)")
        XCTAssertEqual(worker["sandboxed"] as? Bool, true)
        let closed = try ask(lead, ["action": "task_close", "pane_id": "\(task).1", "force": true])
        XCTAssertTrue(closed.contains("\"ok\":true"), closed)
        try waitUntil("they are gone") { all.allSatisfy(self.isGone) }
    }

    /// One check passes and leaves a program behind; the other hangs until its time is up.
    func testASandboxedPanesChecksEndWithTheirStragglers() throws {
        try fixture.write(stubborn("left") + " &\nwhile [ ! -s left ]; do sleep 0.1; done\n", to: fixture.workspace + "/leaves.sh")
        try fixture.write(stubborn("behind") + " &\n" + stubborn("hung") + "\n", to: fixture.workspace + "/hangs.sh")
        try fixture.write("""
        [approval]
        mode = "ask"
        [shell]
        program = "/bin/zsh"
        [verify]
        timeout_seconds = 5
        commands = [{ name = "leaves", run = "sh leaves.sh" }, { name = "hangs", run = "sh hangs.sh" }]

        """, to: fixture.root + "/c.toml")
        try restartDaemon()
        let (pane, _) = try split("--sandbox")
        let reply = try ctl(["verify", "--pane", pane, "--wait"]).output
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any], reply)
        let checks = try XCTUnwrap(((answer["result"] as? [String: Any]) ?? answer)["checks"] as? [[String: Any]], reply)
        XCTAssertEqual(checks.map { $0["state"] as? String }, ["passed", "timed_out"], reply)
        let all = try [pid("left"), pid("behind"), pid("hung")]
        try waitUntil("they are gone") { all.allSatisfy(self.isGone) }
    }

    // MARK: - Callers inside

    /// Sends the request in a file to a socket, and writes the reply beside
    /// it. `detached`: from a process that has left its pane's.
    private static let sender = #"""
import os, socket, sys, time
path, request = sys.argv[1], sys.argv[2]
if len(sys.argv) > 3:
    if os.fork(): os._exit(0)
    os.setsid()
    if os.fork(): os._exit(0)
    time.sleep(0.5)
try:
    s = socket.socket(socket.AF_UNIX)
    s.connect(path)
    s.sendall(open(request, "rb").read() + b"\n")
    reply = b""
    while not reply.endswith(b"\n"):
        chunk = s.recv(65536)
        if not chunk: break
        reply += chunk
except OSError as e: reply = str(e).encode()
with open(request + ".tmp", "wb") as f: f.write(reply)
os.rename(request + ".tmp", request + ".rep")
"""#

    /// The reply to `request`, sent by a program run in the sandboxed `pane`.
    private func ask(_ pane: String, _ request: [String: Any], socket: String? = nil, detached: Bool = false) throws -> String {
        let file = fixture.workspace + "/" + UUID().uuidString
        try fixture.write(Self.sender, to: fixture.workspace + "/send.py")
        try JSONSerialization.data(withJSONObject: request).write(to: URL(fileURLWithPath: file))
        XCTAssertEqual(try ctl(["pane", "run", pane, "/usr/bin/python3 \(fixture.workspace)/send.py "
            + "\(socket ?? fixture.controlSocket) \(file)" + (detached ? " detached" : "")]).status, 0)
        try waitUntil("\(request) is answered") { self.fixture.read(file + ".rep") != nil }
        return fixture.read(file + ".rep") ?? ""
    }

    private func assertHeldToItsSandbox(_ pane: String, line: UInt = #line) throws {
        let drive = try ask(pane, ["action": "pane_send_text", "pane_id": Self.source, "text": "x"])
        XCTAssertTrue(drive.contains(SandboxCaller.paneRefusal), drive, line: line)
        let resolve = try ask(pane, ["action": "approval_resolve", "id": 1, "accepted": true])
        XCTAssertTrue(resolve.contains(SandboxCaller.refusal("approval_resolve")), resolve, line: line)
        let list = try ask(pane, ["action": "pane_list"])
        XCTAssertTrue(list.contains(pane) && !list.contains(Self.source), list, line: line)
        let detached = try ask(pane, ["action": "pane_list"], detached: true)
        XCTAssertTrue(detached.contains(SandboxCaller.unknownPane("pane_list")), detached, line: line)
        let direct = try ask(pane, ["action": "ping"], socket: fixture.daemonSocket)
        XCTAssertTrue(direct.contains("Operation not permitted"), direct, line: line)
    }

    func testACallerInsideIsHeldToItsSandboxAcrossATakeover() throws {
        let (pane, _) = try split("--sandbox")
        try assertHeldToItsSandbox(pane)
        try startDaemon("new", takeover: true)
        try waitUntil("the old cortlandd exits") { !self.processes[0].isRunning }
        try assertHeldToItsSandbox(pane)
    }

    func testASplitFromInsideIgnoresEnv() throws {
        let (pane, _) = try split("--no-network")
        let out = fixture.workspace + "/child.env"
        let reply = try ask(pane, [
            "action": "pane_split", "pane_id": pane, "direction": "right", "headless": true, "sandbox": false, "sandbox_network": true,
            "env": ["SPLIT_CANARY=from-the-sandbox"], "sandbox_rw": [fixture.home],
            "command": ["/bin/sh", "-c", "env > '\(out).tmp'; mv '\(out).tmp' '\(out)'; exec sleep 60"],
        ])
        let new = try XCTUnwrap(result(reply)["pane"] as? [String: Any])
        let info = try info(try XCTUnwrap(new["pane_id"] as? String))
        XCTAssertEqual(info["sandboxed"] as? Bool, true)
        XCTAssertEqual(info["network"] as? Bool, false, "offline, as it is")
        XCTAssertEqual(info["root"] as? String, fixture.workspace)
        let mounts = try XCTUnwrap(info["mounts"] as? [[String: String]])
        XCTAssertFalse(mounts.contains(["path": fixture.home, "mode": "rw"]))
        try waitUntil("it writes its environment") { self.fixture.read(out) != nil }
        let env = try XCTUnwrap(fixture.read(out))
        XCTAssertTrue(env.contains("CORTLAND_SANDBOX_ROOT=\(fixture.workspace)\n"), env)
        XCTAssertFalse(env.contains("SPLIT_CANARY"), env)
    }

    func testASplitOfAnInnerPaneFromInside() throws {
        let sub = fixture.workspace + "/sub"
        try fixture.makeRepository(sub)
        let (outer, _) = try split("--no-network")
        let (inner, _) = try split("--no-network", "--cwd", sub)
        XCTAssertEqual(try info(inner)["root"] as? String, sub)
        let reply = try ask(outer, ["action": "pane_split", "pane_id": inner, "direction": "right", "headless": true,
                                    "cwd": fixture.workspace, "sandbox_network": true])
        let new = try XCTUnwrap((result(reply)["pane"] as? [String: Any])?["pane_id"] as? String)
        XCTAssertEqual(try info(new)["root"] as? String, sub)
        XCTAssertEqual(try info(new)["network"] as? Bool, false)
        try type("echo in > in; echo inside-$?; pwd", in: new, until: "inside-0")
        XCTAssertNotNil(fixture.read(sub + "/in"), "it starts in its workspace")
        try type("echo out > \(fixture.workspace)/out; echo outside-$?", in: new, until: "outside-1")
    }

    func testAWorktreeSplitFromInside() throws {
        let (pane, _) = try split("--sandbox")
        let reply = try ask(pane, ["action": "pane_split", "pane_id": pane, "direction": "right", "worktree": "side"])
        let new = try XCTUnwrap(result(reply)["pane"] as? [String: Any], reply)
        let root = try XCTUnwrap(new["sandbox_root"] as? String)
        XCTAssertEqual(root, WorktreeCore.worktreePath(forBranch: "side", repoRoot: fixture.workspace))
        let id = try XCTUnwrap(new["pane_id"] as? String)
        try type("echo in > \(root)/in; echo inside-$?", in: id, until: "inside-0")
        try type("echo out > \(fixture.home)/out; echo outside-$?", in: id, until: "outside-1")
    }

    func testAStatusHookInsideIsHeard() throws {
        let (pane, _) = try split("--sandbox")
        // With no terminal, as Claude Code runs it, so it goes by the socket.
        // It ends as soon as it has reported.
        try fixture.write("""
        import subprocess, sys
        sys.exit(subprocess.call(["\(Self.binary("cortland-agent-status").path)", "busy"], stdin=subprocess.DEVNULL, start_new_session=True))
        """, to: fixture.workspace + "/hook.py")
        try type("CORTLAND_PANE_ID=\(pane) /usr/bin/python3 hook.py; echo hook-$?", in: pane, until: "hook-0")
        try waitUntil("the pane is working") { try self.ctl(["pane", "list"]).output.contains("working") }
    }
}
