import XCTest
@testable import Cortland
import CortlandIPCCore

/// The worker shims exist for one failure mode: a pane launched as
/// `--exec sh -c 'exec claude …'` hides the agent program from the argv
/// injection in TerminalViewController, and the inner non-interactive sh never
/// defines the shell-integration wrapper, so the worker silently lost the
/// pane's approval mode. The launch script prepends the shim directory to
/// PATH, so whichever process finally resolves `claude`/`codex` still applies
/// the live mode. These tests run the real scripts end-to-end against stub
/// binaries.
@MainActor
final class WorkerShimTests: XCTestCase {
    private let fm = FileManager.default

    private struct Fixture {
        let root: URL
        let shims: URL
        let bin: URL
        let modeFile: URL
    }

    private func makeFixture(mode: String?) throws -> Fixture {
        let root = fm.temporaryDirectory.appendingPathComponent("sk-shim-\(UUID().uuidString)")
        let shims = root.appendingPathComponent("shims")
        let bin = root.appendingPathComponent("bin")
        let modeFile = root.appendingPathComponent("approval-mode")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try ShellIntegration.installShims(at: shims)
        for stub in ["claude", "codex"] {
            let url = bin.appendingPathComponent(stub)
            try """
            #!/bin/sh
            printf '\(stub.uppercased())'
            for arg in "$@"; do printf ' <%s>' "$arg"; done
            printf '\\n'
            """.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        if let mode {
            try (mode + "\n").write(to: modeFile, atomically: true, encoding: .utf8)
        }
        return Fixture(root: root, shims: shims, bin: bin, modeFile: modeFile)
    }

    /// Runs the exact worker launch script the app uses, handing it `command`
    /// as the positional argv — the same shape TerminalViewController passes.
    private func runWorker(_ command: [String], fixture: Fixture, sandboxed: Bool = false,
                           environmentMode: String = "ask") throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", TerminalViewController.workerLaunchScript, "sh"] + command
        var environment = ProcessInfo.processInfo.environment
        environment["CORTLAND_SHIM_DIR"] = fixture.shims.path
        environment["CORTLAND_APPROVAL_MODE"] = environmentMode
        environment["CORTLAND_SANDBOX"] = sandboxed ? "1" : nil
        environment["CORTLAND_APPROVAL_MODE_FILE"] = fixture.modeFile.path
        environment["PATH"] = "\(fixture.bin.path):/usr/bin:/bin"
        process.environment = environment
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let error = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, "worker launch failed: \(error)")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testShimsParse() throws {
        for script in [ShellIntegration.claudeShim, ShellIntegration.codexShim] {
            let url = fm.temporaryDirectory
                .appendingPathComponent("sk-shim-parse-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: url) }
            try script.write(to: url, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-n", url.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "shim must parse as POSIX sh")
        }
    }

    func testInstallShimsWritesExecutableFiles() throws {
        let dir = fm.temporaryDirectory.appendingPathComponent("sk-shim-inst-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        try ShellIntegration.installShims(at: dir)
        for name in ["claude", "codex"] {
            let path = dir.appendingPathComponent(name).path
            XCTAssertTrue(fm.isExecutableFile(atPath: path), "\(name) shim must be executable")
        }
    }

    /// The regression case itself: a `sh -c 'exec claude …'` wrapper must still
    /// pick up the live mode (review → Claude's `auto`).
    func testWrappedClaudeLaunchGetsLiveMode() throws {
        let fixture = try makeFixture(mode: "review")
        defer { try? fm.removeItem(at: fixture.root) }
        let output = try runWorker(
            ["sh", "-c", "exec claude --model opus -- packet"],
            fixture: fixture
        )
        XCTAssertEqual(output, "CLAUDE <--permission-mode> <auto> <--model> <opus> <--> <packet>")
    }

    func testDirectClaudeLaunchGetsLiveMode() throws {
        let fixture = try makeFixture(mode: "auto")
        defer { try? fm.removeItem(at: fixture.root) }
        let output = try runWorker(["claude", "--model", "opus"], fixture: fixture)
        XCTAssertEqual(output, "CLAUDE <--permission-mode> <acceptEdits> <--model> <opus>")
    }

    func testExplicitPermissionModeWins() throws {
        let fixture = try makeFixture(mode: "review")
        defer { try? fm.removeItem(at: fixture.root) }
        let output = try runWorker(
            ["sh", "-c", "exec claude --permission-mode plan"],
            fixture: fixture
        )
        XCTAssertEqual(output, "CLAUDE <--permission-mode> <plan>")
    }

    /// What the stub `claude` gets from each way of starting it, by name. Each is
    /// alone: typed in a shell there's no shim on PATH to add what the wrapper left
    /// out, and a pane's command is what PaneLaunch makes of it.
    private func startsOfClaude(_ arguments: [String], mode: String?, fixture: Fixture) throws -> [String: String] {
        let quoted = arguments.map { "'\($0)'" }.joined(separator: " ")
        var starts = ["shim": try runWorker(["sh", "-c", "exec claude \(quoted)"], fixture: fixture)]
        for (shell, script) in [("zsh", ShellIntegration.zshScript), ("bash", ShellIntegration.bashScript)] {
            let file = fixture.root.appendingPathComponent(shell).path
            try script.write(toFile: file, atomically: true, encoding: .utf8)
            let typed = "PATH='\(fixture.bin.path):/usr/bin:/bin'; TERM_PROGRAM=Cortland; . '\(file)'; claude \(quoted)"
            starts[shell] = try runWorker(["/bin/\(shell)", "-c", typed], fixture: fixture)
        }
        let plan = PaneLaunch.build(PaneLaunch.Request(
            paneID: UUID().uuidString, shell: "/bin/zsh", startDirectory: fixture.root.path,
            homeDirectory: fixture.root.path, command: ["claude"] + arguments, baseEnvironment: [],
            socketPath: fixture.root.path + "/s", approvalMode: ApprovalMode(configValue: mode ?? "ask"),
            approvalModeFilePath: fixture.modeFile.path
        ))
        let injected = try XCTUnwrap(plan.injectedCommand)
        XCTAssertEqual(injected.first, "claude")
        starts["pane"] = printed(Array(injected.dropFirst()))
        starts["pane, run"] = try runWorker(injected, fixture: fixture)
        return starts
    }

    /// What the stub `claude` prints for `arguments`.
    private func printed(_ arguments: [String]) -> String {
        (["CLAUDE"] + arguments.map { "<\($0)>" }).joined(separator: " ")
    }

    func testAskStartsClaudeInDefaultMode() throws {
        for mode in ["ask", nil, "sometimes"] {
            let fixture = try makeFixture(mode: mode)
            defer { try? fm.removeItem(at: fixture.root) }
            for arguments in [["--model", "opus", "fix it"], []] {
                for (way, output) in try startsOfClaude(arguments, mode: mode, fixture: fixture) {
                    XCTAssertEqual(output, printed(["--permission-mode", "default"] + arguments), "\(way), mode \(mode ?? "missing")")
                }
            }
        }
    }

    /// From the mode file, and from the environment variable when there's no file.
    func testClaudeAutoIsAskInEveryWrapperAndShim() throws {
        let codexAsk = AgentIntegrationInstaller.codexApprovalFlags(forApprovalMode: "ask")
        let wanted = [
            "claude": printed(["--permission-mode", "default", "x"]),
            "codex": "CODEX " + (codexAsk + ["x"]).map { "<\($0)>" }.joined(separator: " ")
        ]
        // The other source says review, so reading the wrong one shows too.
        for (file, variable) in [("claude-auto", "review"), (nil, "claude-auto")] {
            let fixture = try makeFixture(mode: file)
            defer { try? fm.removeItem(at: fixture.root) }
            for (agent, output) in wanted {
                XCTAssertEqual(
                    try runWorker(["sh", "-c", "exec \(agent) x"], fixture: fixture, environmentMode: variable),
                    output, "\(agent) shim, file \(file ?? "missing")"
                )
                for (shell, script) in [("zsh", ShellIntegration.zshScript), ("bash", ShellIntegration.bashScript)] {
                    let path = fixture.root.appendingPathComponent(shell).path
                    try script.write(toFile: path, atomically: true, encoding: .utf8)
                    // Without the shims on PATH, so only the wrapper adds flags.
                    let typed = "PATH='\(fixture.bin.path):/usr/bin:/bin'; TERM_PROGRAM=Cortland; . '\(path)'; \(agent) x"
                    let printed = try runWorker(["/bin/\(shell)", "-c", typed], fixture: fixture, environmentMode: variable)
                    XCTAssertTrue(printed.hasSuffix(output), "\(agent) in \(shell), file \(file ?? "missing"): \(printed)")
                }
            }
        }
    }

    func testBackgroundCommandsGetNoFlag() throws {
        for (mode, flag) in [("ask", "default"), ("auto", "acceptEdits"), ("review", "auto"), ("bypass", "bypassPermissions")] {
            let fixture = try makeFixture(mode: mode)
            defer { try? fm.removeItem(at: fixture.root) }
            for command in ["attach", "logs", "stop", "kill", "rm", "respawn"] {
                for (way, output) in try startsOfClaude([command, "a1b2"], mode: mode, fixture: fixture) {
                    XCTAssertEqual(output, printed([command, "a1b2"]), "\(way), \(mode)")
                }
            }
            for (way, output) in try startsOfClaude(["-p", "stop"], mode: mode, fixture: fixture) {
                XCTAssertEqual(output, printed(["--permission-mode", flag, "-p", "stop"]), "\(way), \(mode)")
            }
        }
    }

    func testAnExplicitPermissionModeWins() throws {
        let fixture = try makeFixture(mode: "ask")
        defer { try? fm.removeItem(at: fixture.root) }
        for arguments in [["--permission-mode", "plan"], ["--permission-mode=plan"]] {
            for (way, output) in try startsOfClaude(arguments, mode: "ask", fixture: fixture) {
                XCTAssertEqual(output, printed(arguments), way)
            }
        }
    }

    /// The shim and the shells' wrappers, as PaneLaunch's own flags.
    func testCodexInASandboxedPaneGoesWithoutItsOwnSandbox() throws {
        for mode in ["ask", "auto", "review", "bypass"] {
            let fixture = try makeFixture(mode: mode)
            defer { try? fm.removeItem(at: fixture.root) }
            for sandboxed in [true, false] {
                let wanted = "CODEX " + (PaneLaunch.codexApprovalFlags(forApprovalMode: mode, sandboxed: sandboxed) + ["exec"])
                    .map { "<\($0)>" }.joined(separator: " ")
                XCTAssertEqual(try runWorker(["sh", "-c", "exec codex exec"], fixture: fixture, sandboxed: sandboxed), wanted)
                for (shell, script) in [("zsh", ShellIntegration.zshScript), ("bash", ShellIntegration.bashScript)] {
                    let file = fixture.root.appendingPathComponent(shell).path
                    try script.write(toFile: file, atomically: true, encoding: .utf8)
                    let typed = "TERM_PROGRAM=Cortland; . '\(file)'; codex exec"
                    let output = try runWorker(["/bin/\(shell)", "-c", typed], fixture: fixture, sandboxed: sandboxed)
                    XCTAssertTrue(output.hasSuffix(wanted), "\(shell) \(mode): \(output)")
                }
            }
        }
    }

    /// Switching to Ask reaches sandboxed panes even when the other panes' file can't be saved.
    func testAFailedSaveLeavesNoOldModeForSandboxedPanes() throws {
        let fixture = try makeFixture(mode: nil)
        let ordinary = fixture.root.appendingPathComponent("approval-mode")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ordinary.path)
            try? fm.removeItem(at: fixture.root)
        }
        try "bypass\n".write(toFile: ordinary.path + "-sandbox", atomically: true, encoding: .utf8)
        // A folder with something in it, and read-only: saving would remove it otherwise.
        try fm.createDirectory(at: ordinary, withIntermediateDirectories: true)
        try "x".write(to: ordinary.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: ordinary.path)

        XCTAssertThrowsError(try PaneLaunch.persistApprovalModes(.ask, sandboxAutoApprove: false, to: ordinary))

        let sandboxed = Fixture(root: fixture.root, shims: fixture.shims, bin: fixture.bin,
                                modeFile: URL(fileURLWithPath: ordinary.path + "-sandbox"))
        let ask = "CODEX " + (PaneLaunch.codexApprovalFlags(forApprovalMode: "ask", sandboxed: true) + ["exec"])
            .map { "<\($0)>" }.joined(separator: " ")
        XCTAssertEqual(try runWorker(["sh", "-c", "exec codex exec"], fixture: sandboxed, sandboxed: true), ask)
        XCTAssertEqual(try runWorker(["sh", "-c", "exec claude"], fixture: sandboxed, sandboxed: true),
                       "CLAUDE <--permission-mode> <default>")
        let wrapper = fixture.root.appendingPathComponent("zsh").path
        try ShellIntegration.zshScript.write(toFile: wrapper, atomically: true, encoding: .utf8)
        let typed = try runWorker(["/bin/zsh", "-c", "TERM_PROGRAM=Cortland; . '\(wrapper)'; codex exec"],
                                  fixture: sandboxed, sandboxed: true)
        XCTAssertTrue(typed.hasSuffix(ask), typed)
    }

    func testWrappedCodexLaunchGetsLiveMode() throws {
        let fixture = try makeFixture(mode: "review")
        defer { try? fm.removeItem(at: fixture.root) }
        let output = try runWorker(
            ["sh", "-c", "exec codex exec prompt"],
            fixture: fixture
        )
        XCTAssertEqual(
            output,
            "CODEX <--sandbox> <workspace-write> <--ask-for-approval> <on-request> "
                + "<-c> <approvals_reviewer=auto_review> <exec> <prompt>"
        )
    }

    /// Replaces a stub with one reporting the reviewer stamped on its
    /// environment — what Codex's status hooks inherit and read — instead of its
    /// argv. Reads it through the constant the helper reads, so a rename that
    /// misses the shim fails here rather than in a live pane.
    private func stubReportingReviewer(at url: URL) throws {
        try """
        #!/bin/sh
        printf '%s\n' "${\(AgentStatusReport.activeApprovalReviewerEnvVar):-unset}"
        """.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// The wrapper-hidden launch is exactly the case the shim exists for, so the
    /// reviewer stamp has to survive it too: under `auto_review` the hook fires
    /// for requests the human never sees, and the environment is the only thing
    /// that says so.
    func testWrappedCodexLaunchStampsTheLiveReviewer() throws {
        for (mode, expected) in [
            ("review", "auto_review"),
            ("auto", "user"),
            ("bypass", "user"),
            ("ask", "user")
        ] {
            let fixture = try makeFixture(mode: mode)
            defer { try? fm.removeItem(at: fixture.root) }
            try stubReportingReviewer(at: fixture.bin.appendingPathComponent("codex"))
            let output = try runWorker(["sh", "-c", "exec codex exec prompt"], fixture: fixture)
            XCTAssertEqual(output, expected, "mode \(mode)")
        }
    }

    /// A caller's own approval flags win, so Cortland did not pick the reviewer
    /// and must not name one: unset leaves the helper reporting `ready` as it
    /// always has.
    func testCodexCallerOverrideIsNotStamped() throws {
        let fixture = try makeFixture(mode: "review")
        defer { try? fm.removeItem(at: fixture.root) }
        try stubReportingReviewer(at: fixture.bin.appendingPathComponent("codex"))
        let output = try runWorker(["sh", "-c", "exec codex -a=never exec prompt"], fixture: fixture)
        XCTAssertEqual(output, "unset")
    }

    /// A caller who names their own reviewer has taken approval control, so the
    /// shim must pass the launch through whole: injecting a second, conflicting
    /// `approvals_reviewer` would leave the stamp naming whichever value lost.
    func testCodexCallerReviewerOverrideIsNotStamped() throws {
        for launch in [
            "exec codex -c approvals_reviewer=user exec prompt",
            "exec codex --config approvals_reviewer=user exec prompt",
            "exec codex -c=approvals_reviewer=user exec prompt",
            "exec codex --config=approvals_reviewer=user exec prompt"
        ] {
            let fixture = try makeFixture(mode: "review")
            defer { try? fm.removeItem(at: fixture.root) }
            try stubReportingReviewer(at: fixture.bin.appendingPathComponent("codex"))
            let output = try runWorker(["sh", "-c", launch], fixture: fixture)
            XCTAssertEqual(output, "unset", launch)
        }
    }

    /// Only a `-c`/`--config` makes codex read `approvals_reviewer=…` as config.
    /// A prompt that merely talks about the setting is a prompt, so the shim owes
    /// it the pane's mode like any other launch.
    func testCodexReviewerInPromptTextIsNotAnOverride() throws {
        let launch = "exec codex exec 'approvals_reviewer=auto_review behaves incorrectly'"
        let fixture = try makeFixture(mode: "review")
        defer { try? fm.removeItem(at: fixture.root) }
        let argv = try runWorker(["sh", "-c", launch], fixture: fixture)
        XCTAssertEqual(
            argv,
            "CODEX <--sandbox> <workspace-write> <--ask-for-approval> <on-request> "
                + "<-c> <approvals_reviewer=auto_review> <exec> "
                + "<approvals_reviewer=auto_review behaves incorrectly>"
        )

        let stamped = try makeFixture(mode: "review")
        defer { try? fm.removeItem(at: stamped.root) }
        try stubReportingReviewer(at: stamped.bin.appendingPathComponent("codex"))
        XCTAssertEqual(try runWorker(["sh", "-c", launch], fixture: stamped), "auto_review")
    }

    func testCodexExplicitOverrideWins() throws {
        let fixture = try makeFixture(mode: "bypass")
        defer { try? fm.removeItem(at: fixture.root) }
        let output = try runWorker(
            ["sh", "-c", "exec codex -a=never exec prompt"],
            fixture: fixture
        )
        XCTAssertEqual(output, "CODEX <-a=never> <exec> <prompt>")
    }

    /// Missing mode file must fail closed to the env fallback (`ask`): `default`
    /// for claude, read-only sandbox for codex.
    func testMissingModeFileFailsClosed() throws {
        let fixture = try makeFixture(mode: nil)
        defer { try? fm.removeItem(at: fixture.root) }
        let claude = try runWorker(["sh", "-c", "exec claude -r"], fixture: fixture)
        XCTAssertEqual(claude, "CLAUDE <--permission-mode> <default> <-r>")
        let codex = try runWorker(["sh", "-c", "exec codex exec prompt"], fixture: fixture)
        XCTAssertEqual(
            codex,
            "CODEX <--sandbox> <read-only> <--ask-for-approval> <on-request> "
                + "<-c> <approvals_reviewer=user> <exec> <prompt>"
        )
    }

    func testTheSwiftShimTurnsOffOnlySwiftPMsSandbox() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("sk-swift-shim-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        try ShellIntegration.installSandboxShims(home: root)
        let shims = PaneLaunch.sandboxShimDirectoryPath(home: root)
        try fm.createDirectory(atPath: root + "/bin", withIntermediateDirectories: true)
        try "#!/bin/sh\nprintf '<%s>' \"$@\"\necho \" $PATH\"\nexit 3\n".write(toFile: root + "/bin/swift", atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root + "/bin/swift")
        // Twice on PATH, as in a worker whose shell has the integration.
        let path = "\(shims):\(shims):\(root)/bin:/usr/bin:/bin"
        func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: shims + "/swift")
            process.arguments = arguments
            process.environment = ["PATH": path]
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        for (arguments, wanted) in [
            (["build", "-c", "a b"], "<build><--disable-sandbox><-c><a b>"),
            (["test"], "<test><--disable-sandbox>"), (["run", "x"], "<run><--disable-sandbox><x>"),
            (["package", "resolve"], "<package><--disable-sandbox><resolve>"),
            (["package", "--version"], "<package><--version>"),
            (["--version"], "<--version>"), (["format", "build"], "<format><build>"), (["main.swift"], "<main.swift>"),
        ] {
            let got = try run(arguments)
            XCTAssertEqual(got.output, "\(wanted) \(path)\n")
            XCTAssertEqual(got.status, 3)
        }
    }

    func testTheOpenShimOpensOnlyWebLinks() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("sk-open-shim-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        try ShellIntegration.installSandboxShims(home: root)
        try fm.createDirectory(atPath: root + "/bin", withIntermediateDirectories: true)
        try "#!/bin/sh\nprintf '<%s>' \"$@\"\nexit 3\n".write(toFile: root + "/bin/cortland-ctl", atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root + "/bin/cortland-ctl")
        func run(_ arguments: [String], bin: String = "/bin") throws -> (status: Int32, output: String, error: String) {
            let process = Process(), pipe = Pipe(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: PaneLaunch.sandboxShimDirectoryPath(home: root) + "/open")
            process.arguments = arguments
            process.environment = ["PATH": "\(PaneLaunch.sandboxShimDirectoryPath(home: root)):\(root)\(bin):/usr/bin:/bin"]
            process.standardOutput = pipe
            process.standardError = errors
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile(), said = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self), String(decoding: said, as: UTF8.self))
        }
        let link = "https://example.com/a?b=c&d=$(x) y"
        for arguments in [[link], ["-g", link], ["-u", link], ["-g", "-u", link]] {
            let got = try run(arguments)
            XCTAssertEqual(got.output, "<open-url><\(link)>", "\(arguments)")
            XCTAssertEqual(got.status, 3, "cortland-ctl's own")
        }
        XCTAssertEqual(try run(["HTTP://example.com"]).output, "<open-url><HTTP://example.com>")
        for arguments in [["/etc/hosts"], ["file.txt"], ["."], ["-a", "Terminal"], [], ["-g"], ["-g", "/etc/hosts"], ["-a", "Safari", link],
                          [link, link], ["file:///etc/hosts"], ["mailto:a@example.com"], ["-R", link]] {
            let got = try run(arguments)
            XCTAssertEqual(got.status, 1, "\(arguments)")
            XCTAssertEqual(got.output, "")
            XCTAssertEqual(got.error, "open: a sandboxed pane can open only web links (http and https). "
                + "Open anything else from an ordinary pane.\n")
        }
        XCTAssertEqual(try run([link], bin: "/none").status, 127)
    }

    /// A pane without a shim dir (unset/empty env) must still exec the argv.
    func testLaunchScriptWorksWithoutShimDir() throws {
        let fixture = try makeFixture(mode: "review")
        defer { try? fm.removeItem(at: fixture.root) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", TerminalViewController.workerLaunchScript, "sh", "claude", "--model", "opus"]
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "CORTLAND_SHIM_DIR")
        environment["PATH"] = "\(fixture.bin.path):/usr/bin:/bin"
        process.environment = environment
        let stdout = Pipe()
        process.standardOutput = stdout
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(output.trimmingCharacters(in: .whitespacesAndNewlines), "CLAUDE <--model> <opus>")
    }
}
