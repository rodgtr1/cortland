import CortlandDaemonProtocol
import Darwin
import XCTest
@testable import Cortland
@testable import CortlandCore
@testable import cortlandd

/// New bash and zsh panes load the shell integration by themselves. Each test
/// that starts a shell starts the real one, on a terminal and by the name and
/// arguments PaneLaunch gives it, in a home of its own.
@MainActor
final class ShellIntegrationLoadTests: XCTestCase {
    private var root = ""
    private var home: String { root + "/home" }
    private var modeFile: String { root + "/approval-mode" }
    private let oldLine = #"[[ "$TERM_PROGRAM" == "Cortland" ]] && source "$HOME/.config/cortland/shell-integration/cortland.zsh""#

    override func setUp() async throws {
        root = "/private/tmp/cortland-si-\(UUID().uuidString.prefix(8))"
        try write("ask\n", to: modeFile)
        for agent in ["claude", "codex"] {
            try write("#!/bin/sh\nprintf '\(agent)'\nprintf ' <%s>' \"$@\"\necho\n", to: home + "/bin/\(agent)")
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/bin/\(agent)")
        }
        try ShellIntegration.installIntegration(home: home)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: root) }

    private func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func read(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }

    private func plan(_ shell: String, _ arguments: [String] = [], integration: Bool = true, command: [String]? = nil,
                      environment: [String] = []) -> PaneLaunch.Plan {
        PaneLaunch.build(.init(
            paneID: "p", shell: shell, shellArguments: arguments, shellIntegration: integration, startDirectory: home, homeDirectory: home,
            command: command, baseEnvironment: ["HOME=" + home, "PATH=/usr/bin:/bin", "BASH_SILENCE_DEPRECATION_WARNING=1"],
            extraEnvironment: environment, socketPath: root + "/s", approvalModeFilePath: modeFile
        ))
    }

    /// Starts `plan`'s shell, types each of `lines` at a prompt of its own, then
    /// ends it. Returns what came out after the startup and after each line.
    @discardableResult
    private func run(_ plan: PaneLaunch.Plan, _ lines: [String] = [], line: UInt = #line) throws -> [String] {
        let child = try PtySpawn.start(SpawnRequest(
            sessionId: nil, program: plan.executable, args: plan.args, cwd: plan.workingDirectory, env: plan.environment,
            replaceEnv: true, cols: 200, rows: 24, meta: [:], argv0: plan.execName
        ))
        var ended = false
        defer {
            if !ended { kill(child.pid, SIGKILL) }
            waitpid(child.pid, nil, 0)
            close(child.master)
        }
        /// Until `mark` comes out, and no more follows for a moment; or the shell ends.
        func output(until mark: String?) throws -> String {
            var data = Data(), quiet = 0
            let deadline = Date() + 20
            while Date() < deadline {
                var buffer = [UInt8](repeating: 0, count: 65536)
                let n = Darwin.read(child.master, &buffer, buffer.count)
                if n > 0 {
                    data.append(contentsOf: buffer[..<n])
                    quiet = 0
                    continue
                }
                if n == 0 || (errno != EAGAIN && errno != EINTR) {
                    ended = true
                    break
                }
                quiet += 1
                if let mark, quiet > 15, String(decoding: data, as: UTF8.self).contains(mark) { break }
                usleep(20_000)
            }
            let text = String(decoding: data, as: UTF8.self)
            if let mark { XCTAssertTrue(text.contains(mark), "no \(mark) in: \(text)", line: line) }
            return text
        }
        func type(_ text: String) { _ = (text + "\r").withCString { Darwin.write(child.master, $0, strlen($0)) } }

        // The echo of what's typed has $((…)), not its result.
        type("echo started-$((40 + 2))")
        var outputs = [try output(until: "started-42")]
        for text in lines where !ended {
            type(text)
            type("echo next-$((40 + 2))")
            outputs.append(try output(until: "next-42"))
        }
        type("exit")
        _ = try output(until: nil)
        return outputs
    }

    private func count(_ text: String, in output: String) -> Int { output.components(separatedBy: text).count - 1 }

    // MARK: - zsh

    func testZshReadsThePersonsFilesOnceWithTheirZDOTDIR() throws {
        let record = #"echo "${(%):-%N} ${ZDOTDIR-unset} ${CORTLAND_USER_ZDOTDIR-gone} ${HISTFILE-none} $options[login]" >> "$HOME/log""#
        func files(in folder: String, except: [String] = []) throws {
            for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] where !except.contains(name) { try write(record + "\n", to: folder + "/" + name) }
        }
        let atStart = "echo \"ready ${ZDOTDIR-unset} ${CORTLAND_USER_ZDOTDIR-gone} $HISTFILE $(export | grep -c '^ZDOTDIR=') ${+functions[codex]}\" >> ~/log"
        let dots = home + "/dots"
        for way in ["unset", "environment", ".zshenv"] {
            for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] { try? FileManager.default.removeItem(atPath: home + "/" + file) }
            try? FileManager.default.removeItem(atPath: dots)
            var environment: [String] = []
            switch way {
            case "unset": try files(in: home)
            case "environment":
                try files(in: dots)
                environment = ["ZDOTDIR=" + dots]
            default:
                try files(in: dots, except: [".zshenv"])
                try write("\(record)\nZDOTDIR=$HOME/dots\n", to: home + "/.zshenv")
            }
            func log(_ integration: Bool) throws -> [String] {
                try? FileManager.default.removeItem(atPath: home + "/log")
                let plan = plan("/bin/zsh", integration: integration, environment: environment)
                XCTAssertEqual(plan.environment.contains { $0.hasPrefix("CORTLAND_USER_ZDOTDIR=") }, integration)
                try run(plan, [atStart])
                return read(home + "/log").split(separator: "\n").map(String.init)
            }
            let loaded = try log(true), today = try log(false)
            XCTAssertEqual(loaded.count, 5, "\(way): \(loaded)")
            let folder = way == "unset" ? home : dots
            XCTAssertEqual(loaded.prefix(4).map { ($0.components(separatedBy: " ")[0] as NSString).lastPathComponent },
                           [".zshenv", ".zprofile", ".zshrc", ".zlogin"], way)
            XCTAssertEqual(loaded.last, "ready \(way == "unset" ? "unset" : dots) gone \(folder)/.zsh_history \(way == "environment" ? 1 : 0) 1", way)
            XCTAssertEqual(Array(loaded.dropLast()), Array(today.dropLast()), "\(way): each as without it")
            XCTAssertEqual(loaded.last?.dropLast(), today.last?.dropLast(), way)
            XCTAssertEqual(today.last?.last, "0", "the control: no integration")
        }
    }

    func testTheOldLineInZshrcDoesNothingMore() throws {
        func marks(_ zshrc: String) throws -> [Int] {
            try write(zshrc, to: home + "/.zshrc")
            let outputs = try run(plan("/bin/zsh"), ["true"])
            XCTAssertEqual(read(home + "/.zshrc"), zshrc)
            // Two commands, so two prompts: "true" and the harness's echo.
            return ["\u{1b}]133;A", "\u{1b}]133;C", "\u{1b}]133;D;0", "\u{1b}]7;"].map { count($0, in: outputs[1]) }
        }
        XCTAssertEqual(try marks("PS1='$ '\n"), [2, 2, 2, 2])
        XCTAssertEqual(try marks("PS1='$ '\n\n# Cortland shell integration\n\(oldLine)\n"), [2, 2, 2, 2])
    }

    // MARK: - bash

    func testBashReadsALoginShellsFiles() throws {
        let profiles = [".bash_profile", ".bash_login", ".profile"]
        // Only /etc/profile puts /usr/sbin on PATH, and has /etc/bashrc set PS1.
        for name in profiles { try write("case $PATH in */usr/sbin*) echo \"\(name) $PS1\" >> ~/log ;; esac\n", to: home + "/" + name) }
        try write("echo bashrc >> ~/log\n", to: home + "/.bashrc")
        for name in profiles {
            func log(_ integration: Bool) throws -> String {
                try? FileManager.default.removeItem(atPath: home + "/log")
                try run(plan("/bin/bash", integration: integration), ["echo \"$(type -t codex)\" >> ~/log"])
                return read(home + "/log")
            }
            let once = "\(name) \\h:\\W \\u\\$ \n"
            XCTAssertEqual(try log(true), once + "function\n")
            XCTAssertEqual(try log(false), once + "\n", "the control: a login bash, without it")
            try FileManager.default.removeItem(atPath: home + "/" + name)
        }
        try run(plan("/bin/bash"), ["echo \"none $(type -t codex)\" >> ~/log2"])
        XCTAssertEqual(read(home + "/log2"), "none function\n")
    }

    func testBashKeepsThePersonsPromptCommandAndMarksCommands() throws {
        // It ends in a comment, and sees the command's exit status. Bash 3.2 has no
        // DEBUG trap for a command in ( ), so one that isn't.
        try write("PS1='$ '\nPROMPT_COMMAND='echo \"mine=$?\" # shown'\n", to: home + "/.bash_profile")
        let outputs = try run(plan("/bin/bash"), ["sh -c 'exit 3'", ""])
        XCTAssertTrue(outputs[1].contains("mine=3"), outputs[1])
        let commands = Data("echo next-$((40 + 2))".utf8).base64EncodedString()
        XCTAssertEqual(count("\u{1b}]133;C;\(commands)", in: outputs[1]), 1, outputs[1])
        XCTAssertEqual(count("\u{1b}]133;C;", in: outputs[1]), 2, "theirs isn't a command: \(outputs[1])")
        XCTAssertEqual(count("\u{1b}]133;D;3", in: outputs[1]), 1)
        XCTAssertEqual(count("\u{1b}]133;D;", in: outputs[1]), 2)
        // Return alone is a prompt and no command.
        XCTAssertEqual(count("\u{1b}]133;A", in: outputs[2]), 2, outputs[2])
        XCTAssertEqual(count("\u{1b}]133;C;", in: outputs[2]), 1, outputs[2])
        XCTAssertEqual(count("\u{1b}]7;", in: outputs[2]), 2)
    }

    func testBashKeepsThePersonsDebugTrap() throws {
        // In a file theirs sources, as from .bash_profile to .bashrc.
        try write("PS1='$ '\n. ~/.bashrc\n", to: home + "/.bash_profile")
        try write("PATH=\"$HOME/bin:$PATH\"\nPROMPT_COMMAND='echo mine'\ntrap 'TRAPPED=\"$BASH_COMMAND\"' DEBUG\n", to: home + "/.bashrc")
        let outputs = try run(plan("/bin/bash"), ["true trapped; echo \"[$TRAPPED]\"", "trap -p DEBUG", "cd /; codex"])
        XCTAssertTrue(outputs[1].contains("[echo \"[$TRAPPED]\"]"), outputs[1])
        XCTAssertEqual(count("mine\r\n", in: outputs[1]), 2, outputs[1])
        XCTAssertTrue(outputs[2].contains("trap -- 'TRAPPED=\"$BASH_COMMAND\"' DEBUG"), outputs[2])
        XCTAssertEqual(count("\u{1b}]133;C", in: outputs.joined()), 0, "macOS's bash can't mark them then")
        XCTAssertTrue(outputs[3].contains("\u{1b}]7;file://") && outputs[3].contains("/\u{1b}\\"), outputs[3])
        XCTAssertTrue(outputs[3].contains("codex <--sandbox> <read-only>"), outputs[3])
    }

    /// bash 4.4 and later, which macOS doesn't have: skipped without one on PATH or from Homebrew.
    func testANewerBashMarksCommandsBesideThePersonsDebugTrap() throws {
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        let newer = folders.map { $0 + "/bash" }.first { bash in
            guard FileManager.default.isExecutableFile(atPath: bash) else { return false }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: bash)
            process.arguments = ["-c", "(( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 404 ))"]
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        guard let bash = newer else { throw XCTSkip("no bash 4.4 or later on this Mac") }
        for prompt in ["PROMPT_COMMAND='echo mine'", "PROMPT_COMMAND=('echo mine' 'echo two')"] {
            try write("PS1='$ '\nHISTFILE=\nPATH=\"$HOME/bin:$PATH\"\n\(prompt)\ntrap 'TRAPPED=\"$BASH_COMMAND\"' DEBUG\n", to: home + "/.bash_profile")
            let outputs = try run(plan(bash), ["(exit 3)", "trap -p DEBUG", "codex"])
            XCTAssertEqual(count("\u{1b}]133;C;\(Data("(exit 3)".utf8).base64EncodedString())", in: outputs[1]), 1, outputs[1])
            XCTAssertEqual(count("\u{1b}]133;C;", in: outputs[1]), 2, outputs[1])
            XCTAssertEqual(count("\u{1b}]133;D;3", in: outputs[1]), 1, outputs[1])
            XCTAssertEqual(count("mine\r\n", in: outputs[1]), 2, outputs[1])
            XCTAssertEqual(count("two\r\n", in: outputs[1]), prompt.contains("two") ? 2 : 0, outputs[1])
            XCTAssertTrue(outputs[2].contains("trap -- 'TRAPPED=\"$BASH_COMMAND\"' DEBUG"), outputs[2])
            XCTAssertTrue(outputs[3].contains("codex <--sandbox> <read-only>"), outputs[3])
        }
    }

    // MARK: - Agents

    private let personsFile = ["/bin/zsh": ".zshrc", "/bin/bash": ".bash_profile"]

    func testATypedAgentGetsTheLiveMode() throws {
        for (shell, file) in personsFile {
            try write("PS1='$ '\nPATH=\"$HOME/bin:$PATH\"\n", to: home + "/" + file)
            try write("ask\n", to: modeFile)
            let outputs = try run(plan(shell), ["claude a; codex b", "echo review > '\(modeFile)'", "claude a; codex b"])
            XCTAssertTrue(outputs[1].contains("claude <--permission-mode> <default> <a>"), outputs[1])
            XCTAssertTrue(outputs[1].contains("codex <--sandbox> <read-only> <--ask-for-approval> <on-request> <-c> <approvals_reviewer=user> <b>"), outputs[1])
            XCTAssertTrue(outputs[3].contains("claude <--permission-mode> <auto> <a>"), outputs[3])
            XCTAssertTrue(outputs[3].contains("<workspace-write> <--ask-for-approval> <on-request> <-c> <approvals_reviewer=auto_review> <b>"), outputs[3])
        }
    }

    func testAnAliasForAnAgentWinsAndBreaksNothing() throws {
        for (shell, file) in personsFile {
            let line = shell == "/bin/zsh" ? oldLine : ""
            try write("PS1='$ '\nPATH=\"$HOME/bin:$PATH\"\nalias claude=\"$HOME/bin/claude aliased\"\n\(line)\n", to: home + "/" + file)
            // In a zsh started inside, only the old line loads it, and after the alias.
            let outputs = try run(plan(shell), ["claude a; codex b"] + (line.isEmpty ? [] : ["zsh", "echo \"level $SHLVL\"; claude a; codex b", "exit"]))
            for output in [outputs[1]] + (line.isEmpty ? [] : [outputs[3]]) {
                XCTAssertTrue(output.contains("claude <aliased> <a>"), output)
                XCTAssertTrue(output.contains("codex <--sandbox> <read-only>"), output)
            }
            for word in ["error", "not found", "no such"] { XCTAssertFalse(outputs.joined().lowercased().contains(word), outputs.joined()) }
        }
    }

    // MARK: - When

    /// `plan` is what a pane was given before there was anything to load.
    private func assertAsBefore(_ plan: PaneLaunch.Plan, _ shell: String, _ arguments: [String], _ what: String, line: UInt = #line) {
        XCTAssertEqual(plan.executable, shell, what, line: line)
        XCTAssertEqual(plan.args, arguments, what, line: line)
        XCTAssertEqual(plan.execName, "-" + (shell as NSString).lastPathComponent, what, line: line)
        XCTAssertEqual(plan.environment.filter { $0.contains("ZDOTDIR") }, ["ZDOTDIR=/theirs"], what, line: line)
        XCTAssertFalse(plan.environment.contains { $0.contains("shell-integration") }, what, line: line)
    }

    func testWhatLoadsIt() {
        let folder = home + "/.config/cortland/shell-integration"
        let outside = plan("/bin/zsh", integration: false, environment: ["ZDOTDIR=/theirs"]).environment
        for arguments in [[], ["-l"], ["--login"], ["-i"], ["-l", "-i"]] {
            let zsh = plan("/bin/zsh", arguments, environment: ["ZDOTDIR=/theirs"])
            XCTAssertEqual(zsh.args, arguments)
            XCTAssertEqual(zsh.execName, "-zsh")
            XCTAssertEqual(Set(zsh.environment), Set(outside).subtracting(["ZDOTDIR=/theirs"])
                .union(["ZDOTDIR=\(folder)/zsh", "CORTLAND_USER_ZDOTDIR=/theirs"]))
            XCTAssertEqual(zsh.environment.count, outside.count + 1)

            let bash = plan("/bin/bash", arguments, environment: ["ZDOTDIR=/theirs"])
            XCTAssertEqual(bash.args, ["--rcfile", folder + "/bashrc"] + (arguments.contains("-i") ? ["-i"] : []))
            XCTAssertEqual(bash.execName, "bash")
            XCTAssertEqual(bash.environment, outside)
        }
        XCTAssertTrue(plan("/bin/zsh").environment.contains("CORTLAND_USER_ZDOTDIR="))
    }

    func testWhatStartsAsBefore() throws {
        let theirs = ["ZDOTDIR=/theirs"]
        for shell in ["/bin/zsh", "/bin/bash"] {
            assertAsBefore(plan(shell, integration: false, environment: theirs), shell, [], "off")
            for arguments in [["-f"], ["-l", "-f"], ["--rcfile", "x"], ["-c", "true"]] {
                assertAsBefore(plan(shell, arguments, environment: theirs), shell, arguments, "\(arguments)")
            }
        }
        for shell in ["/opt/homebrew/bin/fish", "/opt/homebrew/bin/nu", "/bin/ksh", "/bin/sh", "/bin/tcsh"] {
            assertAsBefore(plan(shell, ["-l"], environment: theirs), shell, ["-l"], shell)
        }
        for (shell, files) in [("/bin/zsh", ["zsh/.zshenv", "cortland.zsh"]), ("/bin/bash", ["bashrc", "cortland.bash"])] {
            for file in files {
                try ShellIntegration.installIntegration(home: home)
                try FileManager.default.removeItem(atPath: home + "/.config/cortland/shell-integration/" + file)
                assertAsBefore(plan(shell, environment: theirs), shell, [], "no \(file)")
            }
        }
    }

    func testACommandCortlandStartsDoesNotChange() throws {
        for shell in ["/bin/zsh", "/bin/bash"] {
            for command in [["claude", "go"], ["sh", "-c", "exec codex"]] {
                try ShellIntegration.installIntegration(home: home)
                let now = plan(shell, command: command, environment: ["ZDOTDIR=/theirs"])
                XCTAssertEqual(now, plan(shell, integration: false, command: command, environment: ["ZDOTDIR=/theirs"]))
                try FileManager.default.removeItem(atPath: home + "/.config/cortland/shell-integration")
                XCTAssertEqual(now, plan(shell, command: command, environment: ["ZDOTDIR=/theirs"]), "as with nothing to load")
                XCTAssertEqual(Array(now.args.prefix(4)), ["-i", "-c", PaneLaunch.workerLaunchScript, now.execName])
                XCTAssertEqual(now.environment.filter { $0.contains("ZDOTDIR") }, ["ZDOTDIR=/theirs"])
            }
        }
    }

    func testASandboxedBashIsNotGivenTheLoginFlag() {
        func inside(_ shell: String, _ integration: Bool) -> PaneLaunch.Plan {
            PaneLaunch.build(.init(
                paneID: "p", shell: shell, shellIntegration: integration, startDirectory: home, homeDirectory: home,
                baseEnvironment: ["HOME=" + home, "PATH=/usr/bin:/bin", "TMPDIR=\(root)/T"], socketPath: root + "/s", approvalModeFilePath: modeFile,
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: root + "/d")
            ))
        }
        let folder = home + "/.config/cortland/shell-integration"
        XCTAssertEqual(inside("/bin/bash", true).args.suffix(3), ["/bin/bash", "--rcfile", folder + "/bashrc"])
        XCTAssertEqual(inside("/bin/bash", false).args.suffix(2), ["/bin/bash", "-l"])
        XCTAssertEqual(inside("/bin/zsh", true).args.suffix(2), ["/bin/zsh", "-l"])
        XCTAssertTrue(inside("/bin/zsh", true).environment.contains("ZDOTDIR=\(folder)/zsh"))
    }

    /// The system's folders are first after /etc/zprofile, so the script waits for the first prompt.
    func testTheSandboxShimsAreFirstOnPathOnce() throws {
        for (shell, file) in personsFile {
            try write("PS1='$ '\n", to: home + "/" + file)
            let outputs = try run(plan(shell, environment: ["CORTLAND_SANDBOX_SHIM_DIR=/shims"]), ["echo \"[$PATH]\"", "echo \"[$PATH]\""])
            for output in outputs.dropFirst() {
                XCTAssertTrue(output.contains("[/shims:/"), output)
                XCTAssertFalse(output.contains("[/shims:/shims"), output)
            }
        }
    }
}
