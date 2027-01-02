import XCTest
@testable import Cortland
@testable import CortlandCore

/// Commands run under the real profile with sandbox-exec, in a temporary home.
/// macOS doesn't allow a sandbox in a sandbox, so these are skipped where the
/// tests themselves run in one (.cortland/test and CI's Test step).
final class SandboxLiveTests: XCTestCase {
    private var fixture: SandboxFixture!

    override func setUpWithError() throws {
        fixture = try SandboxFixture()
        let probe = try fixture.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny file-write* (literal \"/x\"))", "/usr/bin/true"])
        try XCTSkipIf(probe.output.contains("sandbox_apply: Operation not permitted"),
                      "already in a sandbox: run this class outside one")
        XCTAssertEqual(probe.status, 0, probe.output)
    }

    override func tearDownWithError() throws { fixture.remove() }

    /// `script`'s status and output, run by sh in the sandbox.
    private func sh(_ script: String, _ sandbox: Sandbox? = nil, in folder: String? = nil) throws -> (status: Int32, output: String) {
        try fixture.run(["/usr/bin/sandbox-exec", "-p", (sandbox ?? fixture.sandbox()).profile, "/bin/sh", "-c", script], in: folder)
    }

    private func assertWorks(_ script: String, _ sandbox: Sandbox? = nil, in folder: String? = nil, line: UInt = #line) throws {
        let result = try sh(script, sandbox, in: folder)
        XCTAssertEqual(result.status, 0, "\(script): \(result.output)", line: line)
    }

    /// Fails because the sandbox denied it, not for some other reason.
    private func assertDenied(_ script: String, _ sandbox: Sandbox? = nil, in folder: String? = nil, line: UInt = #line) throws {
        let result = try sh(script, sandbox, in: folder)
        XCTAssertNotEqual(result.status, 0, script, line: line)
        XCTAssertTrue(result.output.contains("Operation not permitted"), "\(script): \(result.output)", line: line)
    }

    func testWritesOnlyWhatIsOpen() throws {
        try fixture.makeRepository()
        let home = fixture.home
        try fixture.makeFolder(home + "/Library/Caches")
        try fixture.makeFolder(home + "/notes")
        try assertWorks("echo two > file.txt && mkdir sub && echo x > sub/new && rm -r sub")
        XCTAssertEqual(fixture.read(fixture.workspace + "/file.txt"), "two\n")
        try assertWorks("echo x > \"$TMPDIR/t\" && echo x > ~/Library/Caches/c && echo x > ~/.claude/stats-cache.json")
        try assertDenied("echo {} > ~/.claude.json")
        try assertWorks("mkdir ~/.cache && echo x > ~/.cache/c && echo x > /dev/null")
        try assertDenied("mkdir ~/.codex")
        try assertDenied("mkdir -p ~/.gemini/antigravity-cli")
        try assertDenied("echo x > ~/outside")
        try assertDenied("echo x > ~/notes/n")
        try assertDenied("echo x > ~/.zshrc")
        XCTAssertNil(fixture.read(home + "/outside"))
        let extra = fixture.sandbox(rw: ["~/notes"])
        try assertWorks("echo x > ~/notes/n", extra)
    }

    func testCredentialsCannotBeRead() throws {
        try assertDenied("cat ~/.ssh/id_test")
        try assertDenied("ls ~/.ssh")
        try assertDenied("ln ~/.ssh/id_test ./copy")
        try assertDenied("echo x > ~/.netrc")
        let extra = fixture.sandbox(ro: ["~/.ssh"])
        try assertWorks("cat ~/.ssh/id_test", extra)
        try assertDenied("echo x > ~/.ssh/config", extra)
    }

    /// A new lead's folder is opened to its own pane: to read, and no other's.
    func test_newLeadsFilesAreReadOnlyInItsSandbox() throws {
        let leads = Queue.newLeadsDir(home: fixture.home, controlSocket: fixture.controlSocket)
        for lead in ["mine", "other"] {
            for file in ["brief.md", "discussion.md"] { try fixture.write(lead + "\n", to: "\(leads)/\(lead)/\(file)") }
        }
        let sandbox = fixture.sandbox(ro: [leads + "/mine"])
        for file in ["brief.md", "discussion.md"] {
            try assertWorks("cat '\(leads)/mine/\(file)'", sandbox)
            try assertDenied("echo x > '\(leads)/mine/\(file)'", sandbox)
            try assertDenied("cat '\(leads)/other/\(file)'", sandbox)
        }
        try assertDenied("echo x > '\(leads)/mine/new'", sandbox)
        try assertDenied("ls '\(leads)'", sandbox)
        try assertDenied("cat '\(leads)/mine/brief.md'")
    }

    /// Logins saved in tools' folders can't be read by any path, while the
    /// settings beside them can, in the same sandbox.
    func testSavedLoginsCannotBeRead() throws {
        let home = fixture.home, node = ".nvm/versions/node/v24"
        // Each login, and a file beside it that must stay readable.
        let files = [
            (".cargo/credentials.toml", ".cargo/config.toml"), (".cargo/credentials", ".cargo/config.toml"),
            (".config/git/credentials", ".config/git/config"),
            (".config/mise/github_tokens.toml", ".config/mise/config.toml"), (".config/mise/gitlab_tokens.toml", ".config/mise/config.toml"),
            (".config/mise/forgejo_tokens.toml", ".config/mise/config.toml"), (".config/mise/age.txt", ".config/mise/config.toml"),
            (".asdf/installs/rust/1.90/credentials.toml", ".asdf/installs/rust/1.90/config.toml"),
            (".asdf/installs/rust/1.90/credentials", ".asdf/installs/rust/1.90/config.toml"),
            (".npm-global/etc/npmrc", ".npm-global/lib/x"), (node + "/etc/npmrc", node + "/bin/node"),
            (".local/share/mise/installs/node/24/etc/npmrc", ".local/share/mise/installs/node/24/bin/node"),
            (".local/share/fnm/node-versions/v24/installation/etc/npmrc", ".local/share/fnm/node-versions/v24/installation/bin/node"),
            (".fnm/node-versions/v24/installation/etc/npmrc", ".fnm/node-versions/v24/installation/bin/node"),
            ("Library/Application Support/fnm/node-versions/v24/installation/etc/npmrc",
             "Library/Application Support/fnm/node-versions/v24/installation/bin/node"),
            (".volta/tools/image/node/24/etc/npmrc", ".volta/tools/image/node/24/bin/node"),
            (".asdf/installs/nodejs/24/etc/npmrc", ".asdf/installs/nodejs/24/bin/node"),
            (".local/share/pnpm/nodejs/24/etc/npmrc", ".local/share/pnpm/nodejs/24/bin/node"),
            ("Library/pnpm/nodejs/24/etc/npmrc", "Library/pnpm/nodejs/24/bin/node"),
        ]
        for (login, settings) in files {
            try fixture.write("LOGIN-SECRET\n", to: home + "/" + login)
            try fixture.write("SETTINGS\n", to: home + "/" + settings)
        }
        func assertHidden(_ sandbox: Sandbox, line: UInt = #line) throws {
            let script = files.map { "cat ~/'\($0)' 2>&1 | grep -o 'Operation not permitted'; cat ~/'\($1)'" }.joined(separator: "\n")
            XCTAssertEqual(try sh(script, sandbox).output.split(separator: "\n"),
                           files.flatMap { _ in ["Operation not permitted", "SETTINGS"] }, line: line)
            // Everything that can be read, so also by another name.
            let all = try sh("grep -rs LOGIN-SECRET \"$HOME\"; grep -rs -m1 SETTINGS ~/.cargo; echo RAN", sandbox).output
            XCTAssertTrue(all.contains("config.toml:SETTINGS") && all.hasSuffix("RAN\n"), all, line: line)
            XCTAssertFalse(all.contains("LOGIN-SECRET"), all, line: line)
        }
        let plain = fixture.sandbox()
        try assertHidden(plain)
        // One saved again, as git and cargo do it: a new file put in its place.
        for login in [".config/git/credentials", ".cargo/credentials.toml"] {
            try fixture.run(["/bin/rm", home + "/" + login])
            XCTAssertNotEqual(try sh("cat ~/\(login)", plain).status, 0)
            try fixture.write("LOGIN-SECRET\n", to: home + "/" + login)
        }
        try assertHidden(plain)
        // The folder around one doesn't open it, nor does a workspace that holds it.
        try assertHidden(fixture.sandbox(rw: ["~/.cargo", "~/.config"], ro: ["~/.nvm", "~/.local"]))
        try assertHidden(fixture.sandbox(home + "/.config"))
        try assertWorks("echo x > ~/.cargo/new", fixture.sandbox(rw: ["~/.cargo"]))
        try assertDenied("mv ~/.cargo/credentials.toml ~/.cargo/c", fixture.sandbox(rw: ["~/.cargo"]))
        // Naming the file does, and only it.
        for (login, _) in files {
            let named = fixture.sandbox(ro: ["~/" + login])
            XCTAssertEqual(try sh("cat ~/'\(login)'", named).output, "LOGIN-SECRET\n", login)
            try assertDenied("echo x >> ~/'\(login)'", named)
            try assertDenied("cat ~/\(login == files[0].0 ? files[1].0 : files[0].0)", named)
        }
        try assertWorks("echo LOGIN-SECRET > ~/.cargo/credentials", fixture.sandbox(rw: ["~/.cargo/credentials"]))

        // As dotfile managers have them: a link to the file, and to its folder.
        let kept = fixture.home + "/dotfiles"
        try fixture.makeFolder(kept)
        for name in [".cargo/credentials.toml", ".config/git"] {
            let target = kept + "/" + (name as NSString).lastPathComponent
            try FileManager.default.moveItem(atPath: home + "/" + name, toPath: target)
            try FileManager.default.createSymbolicLink(atPath: home + "/" + name, withDestinationPath: target)
        }
        for sandbox in [fixture.sandbox(), fixture.sandbox(kept), fixture.sandbox(ro: ["~/dotfiles"])] {
            try assertHidden(sandbox)
            try assertDenied("cat ~/dotfiles/credentials.toml", sandbox)
            try assertDenied("cat ~/dotfiles/git/credentials", sandbox)
        }
        for login in [".cargo/credentials.toml", ".config/git/credentials"] {
            for named in [fixture.sandbox(ro: ["~/" + login]), fixture.sandbox(rw: ["~/" + login])] {
                XCTAssertEqual(try sh("cat ~/\(login)", named).output, "LOGIN-SECRET\n", login)
            }
        }
    }

    /// As a pane is really started: Claude Code's state has this project and
    /// the person's own MCP servers, and no other project.
    func testClaudeStateHasOnlyThisProject() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        let home = fixture.home, repo = fixture.workspace, other = home + "/OTHER-PROJECT"
        let state = home + "/.claude.json", backup = home + "/.claude/backups/.claude.json.backup.1"
        func server(_ secret: String) -> [String: Any] { ["s": ["command": "x", "env": ["TOKEN": secret]]] }
        let real = String(decoding: try JSONSerialization.data(withJSONObject: [
            "numStartups": 7, "mcpServers": server("USER-LEVEL"),
            "githubRepoPaths": ["me/mine": [repo, other], "me/other": [other]], "otherHostRepoPaths": ["me/other": other],
            "projects": [
                repo: ["mcpServers": server("MINE"), "hasTrustDialogAccepted": true],
                repo + "/src": ["note": "SUBFOLDER"], repo + "-2": ["mcpServers": server("OTHER-SECRET")],
                other: ["mcpServers": server("OTHER-SECRET"), "hasTrustDialogAccepted": true],
                home: ["mcpServers": server("OTHER-SECRET"), "hasTrustDialogAccepted": true],
            ],
        ] as [String: Any]), as: UTF8.self)
        try fixture.makeFolder(repo + "/src")
        try fixture.write("{}\n", to: home + "/.claude/settings.json")

        func start(_ content: String, in folder: String, _ script: String) throws -> (output: String, folder: String) {
            try fixture.write(content, to: state)
            try fixture.write(content, to: backup)
            let plan = PaneLaunch.build(.init(
                paneID: UUID().uuidString, shell: "/bin/sh", startDirectory: folder, homeDirectory: home,
                command: ["/bin/sh", "-c", script],
                baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + fixture.userFolder + "/T"],
                socketPath: fixture.controlSocket, approvalModeFilePath: home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: fixture.daemonSocket)))
            let result = try fixture.run(["/usr/bin/env", "-i"] + plan.environment + [plan.executable] + plan.args, in: folder)
            XCTAssertEqual(fixture.read(state), content, "never the real file")
            XCTAssertEqual(fixture.read(backup), content)
            return (result.output, try XCTUnwrap(Sandbox.claudeFolder(in: plan.sandboxRules)))
        }
        let show = "echo START; cat \"$CLAUDE_CONFIG_DIR/.claude.json\""
        for folder in [repo, repo + "/src", linked] {
            let (output, own) = try start(real, in: folder, show)
            XCTAssertFalse(output.contains("OTHER"), output)
            let json = try XCTUnwrap(output.range(of: "START\n")).upperBound
            let got = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output[json...].utf8)) as? [String: Any])
            XCTAssertEqual(got["numStartups"] as? Int, 7)
            XCTAssertEqual(got["mcpServers"] as? NSDictionary, server("USER-LEVEL") as NSDictionary)
            let kept = try XCTUnwrap(got["projects"] as? [String: NSDictionary])
            XCTAssertEqual(kept[repo], ["mcpServers": server("MINE"), "hasTrustDialogAccepted": true] as NSDictionary, folder)
            XCTAssertEqual(kept[home], ["hasTrustDialogAccepted": true], "of a folder around it, only that it's trusted")
            XCTAssertEqual(Set(kept.keys), Set([repo, home] + (folder == linked ? [] : [repo + "/src"])))
            XCTAssertEqual(got["githubRepoPaths"] as? NSDictionary, ["me/mine": [repo]])
            XCTAssertNil(got["otherHostRepoPaths"])
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: own + "/.claude/.claude.json")[.posixPermissions] as? Int, 0o600)
        }
        // The home folder is no workspace: no project's settings.
        let atHome = try start(real, in: home, show).output
        XCTAssertTrue(atHome.contains("USER-LEVEL"), atHome)
        XCTAssertFalse(atHome.contains("MINE") || atHome.contains("SUBFOLDER"), atHome)

        // Beside the copy: the real files, their backups and another pane's
        // folder are out of reach, and settings are read but not replaced.
        let (_, elsewhere) = try start(real, in: repo, "true")
        let (output, own) = try start(real, in: repo, """
        cd "$CLAUDE_CONFIG_DIR" && /bin/pwd -P
        for f in "$HOME/.claude.json" "$HOME/.claude/backups/.claude.json.backup.1" '\(elsewhere)/.claude/.claude.json'; do
          cat "$f" 2>&1 | grep -c 'Operation not permitted'; done
        ls '\((elsewhere as NSString).deletingLastPathComponent)' 2>&1 | grep -c 'Operation not permitted'
        cat settings.json
        rm settings.json 2>&1 | grep -c 'Operation not permitted'
        echo '{"saved":1}' > new && mv new .claude.json && cat .claude.json
        mkdir -p shell-snapshots backups && echo x > shell-snapshots/s && echo prompt >> history.jsonl && echo SAVED
        """)
        XCTAssertEqual(output, own + "/.claude\n1\n1\n1\n1\n{}\n1\n{\"saved\":1}\nSAVED\n")
        // These are the pane's own.
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/.claude/history.jsonl"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/.claude/shell-snapshots"))

        // Unreadable: nothing of it goes in, and the pane says so.
        for broken in [String(real.dropLast(5)), "[\"OTHER-SECRET\"]", ""] {
            let output = try start(broken, in: repo, show).output
            XCTAssertTrue(output.contains("without your settings from ~/.claude.json, which couldn't be read"), output)
            XCTAssertTrue(output.hasSuffix("START\n{}\n"), output)
        }
    }

    /// As panes are really started, in two projects and a linked worktree: each has
    /// its own Claude Code and Pi conversations and prompts, and no other project's.
    func testConversationsAreOnlyThisProjects() throws {
        let home = fixture.home, app = fixture.workspace, other = home + "/other"
        try fixture.makeRepository()
        let tree = try fixture.makeWorktree()
        for folder in [app + "/src", app + "/new", app + "/old", app + "-old", app + "/x", app + ".x", other, home + "/.pi/agent"] {
            try fixture.makeFolder(folder)
        }
        typealias Agent = SandboxSessions.Agent
        func file(_ agent: Agent, _ cwd: String, _ id: String) -> String {
            home + "/" + agent.store + "/" + agent.name(cwd) + "/" + id + ".jsonl"
        }
        func line(_ cwd: String, _ text: String) -> String { "{\"cwd\":\"\(cwd)\",\"text\":\"\(text)\"}\n" }
        for (cwd, text) in [(app, "MINE-ROOT"), (app + "/src", "MINE-SRC"), (tree, "TREE"), (other, "OTHER"), (app + "-old", "SIMILAR"),
                            (home + "/work_b", "GONE")] {  // no longer on disk
            for agent in Agent.allCases { try fixture.write(line(cwd, text), to: file(agent, cwd, text)) }
        }
        // app.x has the name of app/x: one folder for both.
        XCTAssertEqual(Agent.claude.name(app + ".x"), Agent.claude.name(app + "/x"))
        try fixture.write(line(app + ".x", "DOT"), to: file(.claude, app + ".x", "dot"))
        // A path with the very name of the workspace's shares its folder.
        let twin = (home as NSString).deletingLastPathComponent + "/home-work"
        XCTAssertEqual(Agent.claude.name(twin), Agent.claude.name(app))
        try fixture.write(line(twin, "TWIN"), to: file(.claude, twin, "twin"))
        let twinResult = (file(.claude, twin, "twin") as NSString).deletingPathExtension + "/tool-results/1.txt"
        try fixture.write("TWIN", to: twinResult)
        let memory = home + "/.claude/projects/" + Agent.claude.name(app) + "/memory/MEMORY.md"
        try fixture.write("MEMORY-MAIN\n", to: memory)
        let history = [("OTHER-PROMPT", other), ("MY-PROMPT", app), ("SIMILAR-PROMPT", app + "-old"), ("TREE-PROMPT", tree)]
            .map { "{\"display\":\"\($0)\",\"project\":\"\($1)\"}\n" }.joined()
        try fixture.write(history, to: home + "/.claude/history.jsonl")
        for item in ["file-history/s", "paste-cache", "plans", "tasks/s", "sessions", "jobs"] {
            try fixture.write("STATE-OF-ALL\n", to: home + "/.claude/" + item + "/f")
        }

        var config = SandboxConfig()
        func pane(_ folder: String, _ script: String) throws -> (status: Int32, output: String) {
            let plan = PaneLaunch.build(.init(
                paneID: UUID().uuidString, shell: "/bin/sh", startDirectory: folder, homeDirectory: home,
                command: ["/bin/sh", "-c", script],
                baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + fixture.userFolder + "/T"],
                socketPath: fixture.controlSocket, approvalModeFilePath: home + "/approval-mode",
                sandbox: .init(config: config, daemonSocketPath: fixture.daemonSocket)))
            let result = try fixture.run(["/usr/bin/env", "-i"] + plan.environment + [plan.executable] + plan.args, in: folder)
            Sandbox.removeClaudeFolder(in: plan.sandboxRules)  // what cortlandd does when it ends
            return result
        }
        // Through the agents' folders and by the real paths.
        let everything = """
        for d in "$CLAUDE_CONFIG_DIR" "$PI_CODING_AGENT_DIR" ~/.claude ~/.pi; do ls -RAL "$d"; find -L "$d" -type f -exec cat {} +; done 2>/dev/null; true
        """
        let words = ["MINE-ROOT", "MINE-SRC", "TREE", "OTHER", "SIMILAR", "GONE", "DOT", "TWIN", "MEMORY-MAIN", "MY-PROMPT",
                     "OTHER-PROMPT", "SIMILAR-PROMPT", "TREE-PROMPT", "STATE-OF-ALL"]
        func seen(_ folder: String) throws -> Set<String> {
            let output = try pane(folder, everything).output
            if folder != other, config.extraReadOnly.isEmpty, config.extraReadWrite.isEmpty {
                XCTAssertFalse(output.contains(Agent.claude.name(other)), "not even its name: \(output)")
            }
            return Set(words.filter { word in output.contains(word + "\"") || output.contains(word + "\n") })
        }
        XCTAssertEqual(try seen(app), ["MINE-ROOT", "MINE-SRC", "MEMORY-MAIN", "MY-PROMPT"])
        XCTAssertEqual(try seen(app + "/src"), ["MINE-ROOT", "MINE-SRC", "MEMORY-MAIN", "MY-PROMPT"])
        XCTAssertEqual(try seen(other), ["OTHER", "OTHER-PROMPT"])
        // A worktree: its own, and of the main checkout only Claude Code's memory.
        XCTAssertEqual(try seen(tree), ["TREE", "TREE-PROMPT", "MEMORY-MAIN"])
        XCTAssertEqual(try seen(home), [], "no workspace, so no project's")
        XCTAssertEqual(try pane(tree, "echo KEPT >> '\(memory)'").status, 0)
        XCTAssertEqual(fixture.read(memory), "MEMORY-MAIN\nKEPT\n")

        // By name, the others can't be read, written, replaced or listed.
        for path in [file(.claude, other, "OTHER"), file(.pi, other, "OTHER"), file(.claude, app + "-old", "SIMILAR"),
                     file(.claude, app + ".x", "dot"), file(.claude, twin, "twin"), twinResult, home + "/.claude/plans/f",
                     home + "/.claude/history.jsonl"] {
            for script in ["cat '\(path)'", "echo x >> '\(path)'", "rm '\(path)'", "ln '\(path)' ./copy"] {
                let result = try pane(app, script)
                XCTAssertNotEqual(result.status, 0, script)
                XCTAssertTrue(result.output.contains("Operation not permitted"), "\(script): \(result.output)")
            }
        }
        XCTAssertTrue(try pane(app, "ls ~/.claude/projects; ls ~/.pi/agent/sessions").output.components(separatedBy: "not permitted").count == 3)
        XCTAssertNotEqual(try pane(app, "ln -s ~/other ~/.claude/projects/planted").status, 0)
        XCTAssertEqual(fixture.read(home + "/.claude/history.jsonl"), history)

        // An addition is in the real file. Claude Code's folder is shared with the twin,
        // so a pane can't read that by the real path.
        XCTAssertTrue(try pane(app, "cat '\(file(.claude, app, "MINE-ROOT"))'").output.contains("Operation not permitted"))
        for agent in Agent.allCases {
            let folder = agent == .claude ? "\"$CLAUDE_CONFIG_DIR\"/projects/" : "\"$PI_CODING_AGENT_DIR\"/sessions/"
            XCTAssertEqual(try pane(app, "echo MORE >> \(folder)'\(agent.name(app))/MINE-ROOT.jsonl'").output, "")
            XCTAssertEqual(fixture.read(file(agent, app, "MINE-ROOT")), line(app, "MINE-ROOT") + "MORE\n")
            // One begun in a folder without any yet: there once the pane has ended, and in the next pane.
            let begin = "mkdir -p \(folder)'\(agent.name(app + "/new"))' && echo '\(line(app + "/new", "LATER").dropLast())' > \(folder)'\(agent.name(app + "/new"))/later.jsonl'"
            XCTAssertEqual(try pane(app, begin).output, "")
            XCTAssertEqual(fixture.read(file(agent, app + "/new", "later")), line(app + "/new", "LATER"))
            XCTAssertEqual(try pane(app, "cat \(folder)'\(agent.name(app + "/new"))/later.jsonl'").output, line(app + "/new", "LATER"))
        }

        // The person's extras open what's hidden, in the agents' folders too.
        config.extraReadOnly = [(file(.claude, other, "OTHER") as NSString).deletingLastPathComponent, "~/.claude/plans"]
        XCTAssertEqual(try pane(app, "cd \"$CLAUDE_CONFIG_DIR\" && cat 'projects/\(Agent.claude.name(other))/OTHER.jsonl' plans/f").output,
                       line(other, "OTHER") + "STATE-OF-ALL\n")
        XCTAssertNotEqual(try pane(app, "echo x >> '\(file(.claude, other, "OTHER"))'").status, 0)
        XCTAssertEqual(try seen(app), ["MINE-ROOT", "MINE-SRC", "MEMORY-MAIN", "MY-PROMPT", "OTHER", "STATE-OF-ALL"])
        config.extraReadOnly = ["~/.claude"]
        XCTAssertEqual(try seen(app), ["MINE-ROOT", "MINE-SRC", "MEMORY-MAIN", "MY-PROMPT"], "not enough")
        config.extraReadOnly = []
        config.extraReadWrite = ["~/.claude/projects", "~/.claude/history.jsonl"]
        XCTAssertEqual(try seen(app).subtracting(["STATE-OF-ALL"]), Set(words).subtracting(["STATE-OF-ALL"]))
        XCTAssertEqual(try pane(app, "cd \"$CLAUDE_CONFIG_DIR\" && echo MORE >> 'projects/\(Agent.claude.name(other))/OTHER.jsonl'").status, 0)
        XCTAssertEqual(fixture.read(file(.claude, other, "OTHER")), line(other, "OTHER") + "MORE\n")
    }

    /// A project whose path gives the workspace's name shares its folder. None of its
    /// conversations can be read or listed, also when the pane was there first, and
    /// the pane's own go on in the real folder.
    func testAProjectWithTheSameFolderNameIsHidden() throws {
        typealias Agent = SandboxSessions.Agent
        let home = fixture.home, app = home + "/w/app", twin = home + "/w-app", files = FileManager.default
        try fixture.makeFolder(app)
        func line(_ cwd: String, _ text: String) -> String { "{\"cwd\":\"\(cwd)\",\"text\":\"\(text)\"}\n" }

        /// Runs `first` in a pane, then `during` out here while that runs, then `then` in it.
        func pane(_ first: String, _ then: String, during: () throws -> Void = {}) throws -> String {
            let ready = app + "/ready", go = app + "/go"
            let wait = "n=0; while [ ! -e go ] && [ $n -lt 300 ]; do sleep 0.1; n=$((n+1)); done; [ -e go ] || echo TIMED-OUT"
            let plan = PaneLaunch.build(.init(
                paneID: UUID().uuidString, shell: "/bin/sh", startDirectory: app, homeDirectory: home,
                command: ["/bin/sh", "-c", "\(first); touch ready; \(wait); \(then)"],
                baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + fixture.userFolder + "/T"],
                socketPath: fixture.controlSocket, approvalModeFilePath: home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: fixture.daemonSocket)))
            let process = Process(), log = fixture.root + "/output"
            XCTAssertTrue(files.createFile(atPath: log, contents: nil))
            let output = try XCTUnwrap(FileHandle(forWritingAtPath: log))
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["-i"] + plan.environment + [plan.executable] + plan.args
            process.currentDirectoryURL = URL(fileURLWithPath: app)
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let deadline = Date().addingTimeInterval(20)
            while !files.fileExists(atPath: ready), process.isRunning, Date() < deadline { usleep(20_000) }
            XCTAssertTrue(files.fileExists(atPath: ready), fixture.read(log) ?? "")
            try during()
            try fixture.write("", to: go)
            process.waitUntilExit()
            for file in [ready, go] { try files.removeItem(atPath: file) }
            Sandbox.removeClaudeFolder(in: plan.sandboxRules)  // what cortlandd does when it ends
            return fixture.read(log) ?? ""
        }
        let everything = """
        for d in "$CLAUDE_CONFIG_DIR" "$PI_CODING_AGENT_DIR" ~/.claude ~/.pi; do ls -RAL "$d"; find -L "$d" -type f -exec cat {} +; done 2>/dev/null; true
        """

        for agent in Agent.allCases {
            XCTAssertEqual(agent.name(twin), agent.name(app))
            let shared = home + "/" + agent.store + "/" + agent.name(app), theirs = shared + "/theirs.jsonl"
            let own = (agent == .claude ? "\"$CLAUDE_CONFIG_DIR\"/projects/" : "\"$PI_CODING_AGENT_DIR\"/sessions/") + agent.name(app)
            try fixture.makeFolder(home + "/" + agent.folder)
            try fixture.write(line(app, "MINE"), to: shared + "/mine.jsonl")
            try fixture.write("MINE-RESULT\n", to: shared + "/mine/tool-results/1.txt")

            for (what, talk) in [("later", line(twin, "SECRET")), ("no cwd", "{\"text\":\"SECRET\"}\n"), ("inside", line(twin + "/old", "SECRET"))] {
                // For "inside", only its conversation tells of the other project.
                if what != "inside" { try fixture.makeFolder(twin) }
                func write() throws {
                    try fixture.write(talk, to: theirs)
                    try fixture.write("SECRET\n", to: shared + "/theirs/tool-results/1.txt")
                }
                if what != "later" { try write() }
                let output = try pane("true", everything) { if what == "later" { try write() } }
                XCTAssertTrue(output.contains("\"MINE\"") && output.contains("MINE-RESULT\n"), "\(agent) \(what): \(output)")
                XCTAssertFalse(output.contains("SECRET") || output.contains("theirs"), "\(agent) \(what): \(output)")
                // By name, and the folder's list.
                let named = ["cat '\(theirs)'", "cat '\(shared)/theirs/tool-results/1.txt'", "ls '\(shared)'", "echo x >> '\(theirs)'", "rm '\(theirs)'"]
                for script in named {
                    let output = try pane("true", script)
                    XCTAssertTrue(output.contains("Operation not permitted"), "\(agent) \(what), \(script): \(output)")
                }
                XCTAssertTrue(try pane("true", "cat \(own)/theirs.jsonl").contains("No such file"))
                XCTAssertEqual(fixture.read(theirs), talk)
                try files.removeItem(atPath: theirs)
                try files.removeItem(atPath: shared + "/theirs")
                try? files.removeItem(atPath: twin)
            }

            // Its own are resumed, and begun.
            try fixture.makeFolder(twin)
            let memory = agent == .claude ? "echo KEPT >> \(own)/memory/MEMORY.md; " : ""
            if agent == .claude { try fixture.write("MEMORY\n", to: shared + "/memory/MEMORY.md") }
            let resume = memory + "echo ADDED >> \(own)/mine.jsonl; echo RESULT-2 > \(own)/mine/tool-results/2.txt; "
                + "printf '%s' '\(line(app, "NEW"))' > \(own)/new.jsonl"
            let output = try pane(resume, everything) {
                XCTAssertEqual(fixture.read(shared + "/mine.jsonl"), line(app, "MINE") + "ADDED\n", "while the pane runs")
            }
            XCTAssertTrue(agent == .pi || output.contains("MEMORY\nKEPT\n"), output)
            XCTAssertEqual(fixture.read(shared + "/new.jsonl"), line(app, "NEW"))
            XCTAssertEqual(fixture.read(shared + "/mine/tool-results/2.txt"), "RESULT-2\n")
            if agent == .claude { XCTAssertEqual(fixture.read(shared + "/memory/MEMORY.md"), "MEMORY\nKEPT\n") }
            let next = try pane("true", "cat \(own)/*.jsonl \(own)/mine/tool-results/*")
            XCTAssertEqual(next, line(app, "MINE") + "ADDED\n" + line(app, "NEW") + "MINE-RESULT\nRESULT-2\n")
            try files.removeItem(atPath: twin)
        }
    }

    /// Panes in two projects, both open before either agent has ever been used:
    /// what one then begins, the other can't read or change.
    func testConversationsAreOnlyThisProjectsFromTheFirst() throws {
        let home = fixture.home, app = fixture.workspace, other = home + "/other"
        try FileManager.default.removeItem(atPath: home + "/.claude")
        try fixture.makeFolder(other)
        func open(_ folder: String) -> PaneLaunch.Plan {
            PaneLaunch.build(.init(
                paneID: UUID().uuidString, shell: "/bin/sh", startDirectory: folder, homeDirectory: home,
                command: ["/bin/sh", "-c", "eval \"$SCRIPT\""],
                baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + fixture.userFolder + "/T"],
                socketPath: fixture.controlSocket, approvalModeFilePath: home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: fixture.daemonSocket)))
        }
        func run(_ script: String, _ pane: PaneLaunch.Plan) throws -> (status: Int32, output: String) {
            try fixture.run(["/usr/bin/env", "-i"] + pane.environment + ["SCRIPT=" + script, pane.executable] + pane.args,
                            in: pane.workingDirectory)
        }
        let first = open(app), second = open(other)
        // Nor can the second lead what the first begins into its own workspace, by a
        // link where an agent's folder will be, or by a folder that holds one.
        let trap = other + "/trap"
        try fixture.makeFolder(trap)
        for script in [
            "ln -s '\(trap)' ~/.claude", "ln -s '\(trap)' ~/.pi", "mkdir ~/.claude", "mkdir -p ~/.pi/agent",
            "mkdir ~/.pi; ln -s '\(trap)' ~/.pi/agent", "mkdir ~/.pi; ln -s '\(trap)' link; mv link ~/.pi/agent",
            "mkdir pi; ln -s '\(trap)' pi/agent; mv pi ~/.pi", "mkdir claude; ln -s '\(trap)' claude/projects; mv claude ~/.claude",
        ] {
            let result = try run(script, second)
            XCTAssertNotEqual(result.status, 0, script)
            XCTAssertTrue(result.output.contains("Operation not permitted"), "\(script): \(result.output)")
        }
        // With ~/.pi there and nothing in it.
        try fixture.makeFolder(home + "/.pi")
        for script in ["ln -s '\(trap)' ~/.pi/agent", "ln -s '\(trap)' ~/.pi/AGENT", "ln -s '\(trap)' link2; mv link2 ~/.pi/agent",
                       "mkdir agent; ln -s '\(trap)' agent/sessions; mv agent ~/.pi/agent", "rmdir ~/.pi"] {
            let result = try run(script, second)
            XCTAssertNotEqual(result.status, 0, script)
            XCTAssertTrue(result.output.contains("Operation not permitted"), "\(script): \(result.output)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home + "/.pi"), [])
        for (agent, folder) in [(SandboxSessions.Agent.claude, "\"$CLAUDE_CONFIG_DIR\"/projects"), (.pi, "\"$PI_CODING_AGENT_DIR\"/sessions")] {
            let file = folder + "/" + agent.name(app) + "/a.jsonl", real = home + "/" + agent.store + "/" + agent.name(app) + "/a.jsonl"
            XCTAssertEqual(try run("mkdir -p \(folder)/\(agent.name(app)) && echo '{\"cwd\":\"\(app)\"}' > \(file)", first).output, "")
            // The first pane has reported it, so it's in the real place.
            let own = try XCTUnwrap(Sandbox.claudeFolder(in: first.sandboxRules)) + "/" + agent.store + "/" + agent.name(app) + "/a.jsonl"
            XCTAssertEqual(Sandbox.realTranscript(own, in: first.sandboxRules), real)
            for path in [real, own] {
                for script in ["cat '\(path)'", "echo x >> '\(path)'", "rm '\(path)'"] {
                    let result = try run(script, second)
                    XCTAssertNotEqual(result.status, 0, script)
                    XCTAssertTrue(result.output.contains("Operation not permitted"), "\(script): \(result.output)")
                }
            }
            // Resumed where it began, and in a later pane, it's the same file.
            XCTAssertEqual(try run("echo again >> \(file)", first).output, "")
            let later = open(app)
            XCTAssertEqual(try run("echo later >> \(file); cat \(file)", later).output, "{\"cwd\":\"\(app)\"}\nagain\nlater\n")
            XCTAssertEqual(try run("cat \(file)", first).output, "{\"cwd\":\"\(app)\"}\nagain\nlater\n")
            Sandbox.removeClaudeFolder(in: later.sandboxRules)
            XCTAssertEqual(Sandbox.realPath(real), real, "through no link")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trap), [])
    }

    /// Claude Code's first use, in a pane started before there's a ~/.claude: its
    /// conversation and prompt are in the real place once the pane's folder is gone,
    /// and the conversation goes on in the next pane.
    func testTheFirstConversationAndPromptOutlastThePane() throws {
        let home = fixture.home, app = fixture.workspace
        try FileManager.default.removeItem(atPath: home + "/.claude")
        func pane(_ script: String) throws -> (output: String, rules: [Sandbox.Rule]) {
            let plan = PaneLaunch.build(.init(
                paneID: UUID().uuidString, shell: "/bin/sh", startDirectory: app, homeDirectory: home,
                command: ["/bin/sh", "-c", script],
                baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + fixture.userFolder + "/T"],
                socketPath: fixture.controlSocket, approvalModeFilePath: home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: fixture.daemonSocket)))
            let result = try fixture.run(["/usr/bin/env", "-i"] + plan.environment + [plan.executable] + plan.args, in: app)
            return (result.output, plan.sandboxRules)
        }
        let name = SandboxSessions.Agent.claude.name(app), id = "0f9a3c1e-first"
        let talk = "{\"cwd\":\"\(app)\",\"sessionId\":\"\(id)\"}\n"
        let prompt = "{\"display\":\"FIRST-PROMPT\",\"project\":\"\(app)\",\"sessionId\":\"\(id)\"}\n"
        let transcript = "projects/\(name)/\(id).jsonl"
        let first = try pane("""
        cd "$CLAUDE_CONFIG_DIR" && mkdir -p 'projects/\(name)' && printf '%s\\n' '\(talk.dropLast())' > '\(transcript)' \
          && printf '%s\\n' '\(prompt.dropLast())' >> history.jsonl && echo WRITTEN
        """)
        XCTAssertEqual(first.output, "WRITTEN\n")
        let own = try XCTUnwrap(Sandbox.claudeFolder(in: first.rules))
        Sandbox.removeClaudeFolder(in: first.rules)  // what cortlandd does when the pane's program ends
        XCTAssertFalse(FileManager.default.fileExists(atPath: own), "its folder is gone")

        // Where Claude Code outside looks, to resume it or show the prompt.
        XCTAssertEqual(fixture.read(home + "/.claude/" + transcript), talk)
        XCTAssertEqual(fixture.read(home + "/.claude/history.jsonl"), prompt)
        XCTAssertEqual(Sandbox.realPath(home + "/.claude/" + transcript), home + "/.claude/" + transcript, "through no link")
        // Resumed in a later pane: the same file, with the prompt among this workspace's.
        let later = try pane("""
        cd "$CLAUDE_CONFIG_DIR" && echo '{"resumed":1}' >> '\(transcript)' && cat '\(transcript)' history.jsonl
        """)
        XCTAssertEqual(later.output, talk + "{\"resumed\":1}\n" + prompt)
        Sandbox.removeClaudeFolder(in: later.rules)
        XCTAssertEqual(fixture.read(home + "/.claude/" + transcript), talk + "{\"resumed\":1}\n")
        XCTAssertEqual(fixture.read(home + "/.claude/history.jsonl"), prompt)
    }

    /// Claude Code's memory of the main checkout, first written in a linked worktree's
    /// pane before there's a ~/.claude: there for the main checkout, and for the
    /// worktree's next pane, as one file.
    func testAWorktreesFirstMemoryIsTheMainCheckouts() throws {
        let home = fixture.home, app = fixture.workspace
        try FileManager.default.removeItem(atPath: home + "/.claude")
        try fixture.makeRepository()
        let tree = try fixture.makeWorktree()
        func pane(_ folder: String, _ script: String) throws -> String {
            let plan = PaneLaunch.build(.init(
                paneID: UUID().uuidString, shell: "/bin/sh", startDirectory: folder, homeDirectory: home,
                command: ["/bin/sh", "-c", script],
                baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + fixture.userFolder + "/T"],
                socketPath: fixture.controlSocket, approvalModeFilePath: home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: fixture.daemonSocket)))
            let result = try fixture.run(["/usr/bin/env", "-i"] + plan.environment + [plan.executable] + plan.args, in: folder)
            Sandbox.removeClaudeFolder(in: plan.sandboxRules)  // what cortlandd does when it ends
            return result.output
        }
        let main = SandboxSessions.Agent.claude.name(app)
        let memory = "projects/\(main)/memory/MEMORY.md", real = home + "/.claude/" + memory
        XCTAssertEqual(try pane(tree, """
        cd "$CLAUDE_CONFIG_DIR" && mkdir -p 'projects/\(main)/memory' && echo FIRST > '\(memory)' && echo WRITTEN
        """), "WRITTEN\n")
        XCTAssertEqual(fixture.read(real), "FIRST\n")
        XCTAssertEqual(Sandbox.realPath(real), real, "through no link")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/.claude/projects/" + SandboxSessions.Agent.claude.name(tree) + "/memory"))
        let first = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: real)[.systemFileNumber] as? Int)

        // The main checkout's pane, and the worktree's next one, read and add to it.
        XCTAssertEqual(try pane(app, "cd \"$CLAUDE_CONFIG_DIR\" && echo MAIN >> '\(memory)' && cat '\(memory)'"), "FIRST\nMAIN\n")
        XCTAssertEqual(try pane(app, "cd \"$CLAUDE_CONFIG_DIR\" && mkdir -p 'projects/\(main)' && echo '{\"cwd\":\"\(app)\"}' > 'projects/\(main)/talk.jsonl'"), "")
        XCTAssertEqual(try pane(tree, "cd \"$CLAUDE_CONFIG_DIR\" && echo TREE >> '\(memory)' && cat '\(memory)' && ls -A 'projects/\(main)'"),
                       "FIRST\nMAIN\nTREE\nmemory\n", "not the main checkout's conversations")
        XCTAssertEqual(fixture.read(real), "FIRST\nMAIN\nTREE\n")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: real)[.systemFileNumber] as? Int, first, "the same file")
    }

    func testALinkDoesNotOpenACredential() throws {
        try FileManager.default.createSymbolicLink(atPath: fixture.workspace + "/.envrc",
                                                   withDestinationPath: fixture.home + "/.ssh/id_test")
        try assertDenied("cat .envrc")
        try assertDenied("cat ~/.ssh/id_test")
        let exempt = fixture.sandbox(ro: ["~/.ssh/id_test"])
        for path in [".envrc", "~/.ssh/id_test"] {
            let result = try sh("cat \(path)", exempt)
            XCTAssertEqual(result.output, "secret\n", path)
        }
        try assertDenied("echo x > .envrc", exempt)
        try assertDenied("ls ~/.ssh", exempt)
    }

    /// Repositories deep down, in build output, bare or behind a link.
    func testNestedGitConfigAndHooksCannotBeWritten() throws {
        try fixture.makeRepository()
        let work = fixture.workspace
        try fixture.makeRepository(work + "/.build/checkouts/Dep")
        try fixture.makeRepository(work + "/node_modules/a/b/c/d/e/f")
        try fixture.git("clone", "-q", "--bare", work + "/.build/checkouts/Dep", work + "/.build/repositories/Dep-1")
        try fixture.makeFolder(work + "/linked")
        try FileManager.default.createSymbolicLink(atPath: work + "/linked/.git", withDestinationPath: "../.build/checkouts/Dep/.git")
        for path in [".build/checkouts/Dep/.git", "node_modules/a/b/c/d/e/f/.git", ".build/repositories/Dep-1"] {
            try assertDenied("echo x >> \(path)/config")
            try assertDenied("echo x > \(path)/hooks/pre-commit")
            try fixture.run(["/bin/rm", "-r", "\(work)/\(path)/hooks", "\(work)/\(path)/config"])
            try assertDenied("mkdir \(path)/hooks")
            try assertDenied("echo x > \(path)/config")
        }
        try assertDenied("mv .build moved")
        try assertDenied("rm linked/.git")
        try assertWorks("echo x > .build/output && echo two > file.txt && git commit -qam two")
    }

    /// Only repositories there when the profile is made are protected: ones made
    /// later work as anywhere, their config and hooks included (see `Sandbox`).
    func testRepositoriesMadeLaterWork() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/lib")
        for name in ["HEAD", "objects", "refs"] { try fixture.write("", to: fixture.workspace + "/odd/" + name) }
        try fixture.makeRepository(fixture.workspace + "/odd/deep/tool")
        let sandbox = fixture.sandbox()
        try assertWorks("git clone -q ~/lib .build/checkouts/lib && git -C .build/checkouts/lib config a.b c", sandbox)
        try assertWorks("git init -q new && cd new && echo x > f && git add f && git commit -qm f && echo x > .git/hooks/pre-commit", sandbox)
        // Those there from the start stay protected, below a folder like a bare one too.
        for path in [".git", "odd/deep/tool/.git"] {
            try assertDenied("echo x >> \(path)/config", sandbox)
            try assertDenied("echo x > \(path)/hooks/pre-commit", sandbox)
        }
        try assertWorks("echo two > file.txt && git commit -qm two file.txt", sandbox)
    }

    /// A pane's own terminal and ones made inside work; another pane's doesn't.
    func testTerminals() throws {
        var main: Int32 = -1, other: Int32 = -1
        XCTAssertEqual(openpty(&main, &other, nil, nil, nil), 0)
        defer { close(main); close(other) }
        let otherPath = String(cString: try XCTUnwrap(ttyname(other)))
        XCTAssertTrue(otherPath.hasPrefix("/dev/ttys"), otherPath)
        try assertDenied("echo x > \(otherPath)")
        try assertWorks("echo x > /dev/null && echo x > /dev/stdout && echo x > /dev/stderr && echo x | tee /dev/fd/1")

        // As a pane is: the program starts in a terminal made outside.
        let profile = fixture.sandbox().profile
        let pane = try fixture.run(["/usr/bin/script", "-q", "/dev/null", "/usr/bin/sandbox-exec", "-p", profile,
                                    "/bin/zsh", "-fic", "echo typed > /dev/tty; [[ -o zle ]] && echo editing; stty -a > /dev/null && echo sized"])
        for word in ["typed", "editing", "sized"] { XCTAssertTrue(pane.output.contains(word), pane.output) }
        // One made inside, opened by name.
        let inner = try sh("/usr/bin/script -q /dev/null /bin/sh -c 'echo inner > \"$(tty)\"'")
        XCTAssertTrue(inner.output.contains("inner"), inner.output)
        XCTAssertFalse(inner.output.contains("not permitted"), inner.output)
    }

    /// A linked worktree keeps its submodules' git directories in its own.
    func testALinkedWorktreesSubmodules() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.home + "/lib")
        let linked = try fixture.makeWorktree()
        try fixture.git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", fixture.home + "/lib", "lib", in: linked)
        try fixture.git("commit", "-qm", "lib", in: linked)
        let module = fixture.workspace + "/.git/worktrees/linked/modules/lib"
        XCTAssertNotNil(fixture.read(module + "/config"))
        let sandbox = fixture.sandbox(linked)
        try assertDenied("echo x >> '\(module)/config'", sandbox, in: linked)
        try assertDenied("echo x > '\(module)/hooks/pre-commit'", sandbox, in: linked)
        try assertDenied("mv '\(module)' '\(module)2'", sandbox, in: linked)
        try assertWorks("cd lib && echo two > file.txt && git commit -qam two", sandbox, in: linked)
        try assertWorks("git commit -qam 'move lib'", sandbox, in: linked)
        try fixture.run(["/bin/rm", "-r", module + "/hooks", module + "/config"])
        try assertDenied("mkdir '\(module)/hooks'", sandbox, in: linked)
        try assertDenied("echo x > '\(module)/config'", sandbox, in: linked)
    }

    func testGitConfigAndHooksCannotBeWritten() throws {
        try fixture.makeRepository()
        try fixture.makeRepository(fixture.workspace + "/vendor/tool")
        let config = fixture.read(fixture.workspace + "/.git/config")
        let hooks = fixture.workspace + "/.git/hooks"
        try assertDenied("echo x >> .git/config")
        try assertDenied("echo x > .git/hooks/pre-commit")
        try assertDenied("git config core.fsmonitor ./evil")
        try assertDenied("echo x >> vendor/tool/.git/config")
        // Around them: under other names, or with their folder moved away.
        try assertDenied("ln .git/config copy")
        try assertDenied("mv .git moved")
        try assertDenied("mv vendor moved")
        try assertDenied("echo x > .GIT/Hooks/pre-commit")
        // Missing, they can't be made.
        try fixture.run(["/bin/rm", "-r", hooks])
        try fixture.run(["/bin/rm", fixture.workspace + "/vendor/tool/.git/config"])
        try assertDenied("mkdir .git/hooks")
        try assertDenied("mkdir .git/HOOKS")
        try assertDenied("ln -s ../sub .git/hooks")
        try assertDenied("mkdir sub && mv sub .git/hooks")
        try assertDenied("echo x > vendor/tool/.git/config")
        try assertDenied("echo x > .git/config.worktree")
        XCTAssertEqual(fixture.read(fixture.workspace + "/.git/config"), config)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hooks))
    }

    func testARepositoryCanBeMadeWhereThereIsNone() throws {
        try assertWorks("git init -q && echo x > f && git add f && git commit -qm f")
    }

    // MARK: - Codex and agy

    private func pane(_ folder: String, config: SandboxConfig = SandboxConfig(), id: String = UUID().uuidString) -> PaneLaunch.Plan {
        PaneLaunch.build(.init(
            paneID: id, shell: "/bin/sh", startDirectory: folder, homeDirectory: fixture.home,
            command: ["/bin/sh", "-c", "eval \"$SCRIPT\""],
            baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + fixture.home, "TMPDIR=" + fixture.userFolder + "/T"],
            socketPath: fixture.controlSocket, approvalModeFilePath: fixture.home + "/approval-mode",
            sandbox: .init(config: config, daemonSocketPath: fixture.daemonSocket)))
    }
    private func arguments(_ script: String, _ pane: PaneLaunch.Plan) -> [String] {
        ["/usr/bin/env", "-i"] + pane.environment + ["SCRIPT=" + script, pane.executable] + pane.args
    }
    private func run(_ script: String, _ pane: PaneLaunch.Plan) throws -> (status: Int32, output: String) {
        try fixture.run(arguments(script, pane), in: pane.workingDirectory)
    }
    private func assertDenied(_ script: String, _ pane: PaneLaunch.Plan, line: UInt = #line) throws {
        let result = try run(script, pane)
        XCTAssertNotEqual(result.status, 0, script, line: line)
        XCTAssertTrue(result.output.contains("Operation not permitted"), "\(script): \(result.output)", line: line)
    }
    private func value(_ name: String, _ pane: PaneLaunch.Plan) throws -> String {
        try XCTUnwrap(pane.environment.last { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }, name)
    }

    func testCodexConversationsAreOnlyThisProjects() throws {
        let home = fixture.home, app = fixture.workspace, other = home + "/other", codex = home + "/.codex"
        try fixture.makeRepository()
        try fixture.makeRepository(other)
        func file(_ n: Int) -> String { "sessions/2026/12/01/rollout-2026-12-01T10-00-00-0000000\(n)-0000-7000-8000-000000000000.jsonl" }
        func talk(_ n: Int, _ cwd: String) -> String {
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"0000000\(n)-0000-7000-8000-000000000000\",\"cwd\":\"\(cwd)\"}}\n"
        }
        try fixture.write(talk(1, app), to: codex + "/" + file(1))
        try fixture.write(talk(2, other), to: codex + "/" + file(2))
        try fixture.write("OTHER-PROMPT\n", to: codex + "/history.jsonl")
        try fixture.write("DB", to: codex + "/state_5.sqlite")
        try fixture.write("model = \"m\"\n", to: codex + "/config.toml")
        try fixture.write("RULES", to: codex + "/AGENTS.md")
        try fixture.write("SKILL", to: codex + "/skills/s/SKILL.md")
        try fixture.write(#"{"tokens":{"id_token":"i","access_token":"ACCESS","refresh_token":"REFRESH"}}"#, to: codex + "/auth.json")

        let mine = pane(app, id: "mine"), theirs = pane(other)
        XCTAssertFalse(mine.args.contains { $0.hasPrefix("printf ") }, "nothing to say")
        XCTAssertEqual(try run("cd \"$CODEX_HOME\" && find sessions -type f", mine).output, file(1) + "\n")
        XCTAssertEqual(try run("cd \"$CODEX_HOME\" && find sessions -type f", theirs).output, file(2) + "\n")
        // By no other path either: the real folder, nor the other project's.
        let theirFolder = try value("CODEX_HOME", theirs)
        for path in [file(2), "history.jsonl", "state_5.sqlite", "auth.json"] {
            for script in ["cat ~/.codex/\(path)", "ln ~/.codex/\(path) \"$CODEX_HOME/got\"", "echo x >> ~/.codex/\(path)"] { try assertDenied(script, mine) }
        }
        for script in ["ls ~/.codex/sessions", "ls ~/.codex", "ls '\(theirFolder)'", "cat '\(theirFolder)/\(file(2))'",
                       "ls '\((theirFolder as NSString).deletingLastPathComponent)'", "ls '\(SandboxFolders.base(home: home))'"] { try assertDenied(script, mine) }
        // Settings can be read by either path, and written by none.
        XCTAssertEqual(try run("cat \"$CODEX_HOME/AGENTS.md\" ~/.codex/AGENTS.md \"$CODEX_HOME/skills/s/SKILL.md\"", mine).output, "RULESRULESSKILL")
        for script in ["echo x > \"$CODEX_HOME/config.toml\"", "rm \"$CODEX_HOME/config.toml\"", "echo x > \"$CODEX_HOME/AGENTS.md\"",
                       "rm \"$CODEX_HOME/AGENTS.md\"", "echo x > \"$CODEX_HOME/skills/s/SKILL.md\"", "echo x > ~/.codex/config.toml",
                       "mkdir \"$CODEX_HOME/hooks\"", "echo x > \"$CODEX_HOME/hooks.json\"", "mkdir \"$CODEX_HOME/app-server-control\"",
                       "mv \"$CODEX_HOME\" \"$TMPDIR/x\""] { try assertDenied(script, mine) }
        let login = try run("cat \"$CODEX_HOME/auth.json\"", mine).output
        XCTAssertTrue(login.contains("ACCESS") && !login.contains("REFRESH"), login)

        // Continued inside, it's continued outside; and one begun inside is put there.
        XCTAssertEqual(try run("echo inside >> \"$CODEX_HOME/\(file(1))\"", mine).output, "")
        XCTAssertEqual(fixture.read(codex + "/" + file(1)), talk(1, app) + "inside\n")
        XCTAssertEqual(try run("printf '%s\\n' '\(talk(3, app).dropLast())' > \"$CODEX_HOME/\(file(3))\"", mine).output, "")
        let own = try value("CODEX_HOME", mine) + "/" + file(3)
        XCTAssertEqual(Sandbox.realTranscript(own, in: mine.sandboxRules), codex + "/" + file(3), "once reported")
        XCTAssertTrue(Sandbox.ended(mine.sandboxRules, paneID: "mine"))
        XCTAssertEqual(try run("cat \"$CODEX_HOME/\(file(3))\"", pane(app)).output, talk(3, app))
        XCTAssertEqual(try run("ls \"$CODEX_HOME/sessions/2026/12/01\" | wc -l | tr -d ' '", pane(other)).output, "1\n")

        // The person's own choice opens the real one.
        var config = SandboxConfig()
        config.extraReadWrite = ["~/.codex"]
        let opened = pane(app, config: config)
        XCTAssertFalse(opened.environment.contains { $0.hasPrefix("CODEX_HOME=") })
        XCTAssertEqual(try run("cat ~/.codex/history.jsonl", opened).output, "OTHER-PROMPT\n")
    }

    func testALinkDoesNotOpenAnAgentsLogin() throws {
        try fixture.makeRepository()
        try fixture.write("SECRET", to: fixture.home + "/.codex/auth.json")
        try fixture.write("SECRET", to: fixture.home + "/.gemini/antigravity-cli/conversations/x.db")
        symlink(fixture.home + "/.codex/auth.json", fixture.workspace + "/.envrc")
        symlink(fixture.home + "/.gemini/antigravity-cli/conversations", fixture.workspace + "/.claude")
        symlink(fixture.home + "/.ssh", fixture.home + "/.codex/skills")
        for script in ["cat .envrc", "ls .claude/", "ls ~/.codex/skills/", "ls \"$CODEX_HOME/skills/\""] { try assertDenied(script, pane(fixture.workspace)) }
    }

    /// Someone's dotfiles: what's private in an agent's folder is a link to somewhere
    /// else in home. No pane reads it there either, and each resumes its own.
    func testPrivateFoldersThatAreLinksAreHiddenWhereTheyLead() throws {
        let home = fixture.home, app = fixture.workspace, other = home + "/other", dots = home + "/dots"
        let codex = home + "/.codex", agy = home + "/.gemini/antigravity-cli"
        try fixture.makeRepository()
        try fixture.makeRepository(other)
        func file(_ n: Int) -> String { "2026/12/01/rollout-2026-12-01T10-00-00-0000000\(n)-0000-7000-8000-000000000000.jsonl" }
        for (n, cwd) in [(1, app), (2, other)] {
            try fixture.write("{\"type\":\"session_meta\",\"payload\":{\"id\":\"0000000\(n)-0000-7000-8000-000000000000\",\"cwd\":\"\(cwd)\"}}\n",
                              to: dots + "/codex/talks/" + file(n))
        }
        try fixture.write(#"{"tokens":{"id_token":"i","access_token":"ACCESS","refresh_token":"REFRESH"}}"#, to: dots + "/codex/login.json")
        try fixture.write("PROMPT", to: dots + "/codex/history")
        try fixture.write("DB", to: dots + "/codex/state")
        try fixture.write("RULES", to: dots + "/codex/AGENTS.md")
        try fixture.write("{}", to: dots + "/agy/settings.json")
        // The rest of what they keep of every project's conversations.
        let kept = [codex: ["session_index.jsonl", ".codex-global-state.json", "history.jsonl.bak"],
                    agy: ["jetbox_summaries_proto.pb", "conversation_summaries.db", "history.jsonl"]]
        let theirs = "bbbbbbbb-0000-4000-8000-000000000002"
        try fixture.write("THEIRS", to: dots + "/agy/talks/\(theirs).db")
        try fixture.write("THEIRS", to: dots + "/agy/brains/\(theirs)/log")
        try fixture.write(#"{"token":{"access_token":"AGY","refresh_token":"R"}}"#, to: dots + "/agy/login")
        // agy's cache: what it last had open, and every project's conversation titles.
        try fixture.write("THEIRS", to: dots + "/agy/cache/last_conversations.json")
        try fixture.write("THEIRS", to: dots + "/agy/cache/conversation_metadata.json")
        try fixture.write("ONBOARDED", to: dots + "/agy/cache/onboarding.json")
        for folder in [codex, agy] { try fixture.makeFolder(folder) }
        for (folder, names) in kept {
            for name in names {
                try fixture.write("SECRET", to: dots + "/kept/" + name)
                XCTAssertEqual(symlink(dots + "/kept/" + name, folder + "/" + name), 0)
            }
        }
        for (link, target) in [
            (codex + "/sessions", "codex/talks"), (codex + "/auth.json", "codex/login.json"), (codex + "/history.jsonl", "codex/history"),
            (codex + "/state_5.sqlite", "codex/state"), (codex + "/AGENTS.md", "codex/AGENTS.md"),
            (agy + "/conversations", "agy/talks"), (agy + "/brain", "agy/brains"), (agy + "/antigravity-oauth-token", "agy/login"),
            (agy + "/settings.json", "agy/settings.json"), (agy + "/cache", "agy/cache"),
        ] { XCTAssertEqual(symlink(dots + "/" + target, link), 0) }

        let mine = pane(app, id: "mine")
        for path in ["codex/talks/" + file(2), "codex/talks/" + file(1), "codex/login.json", "codex/history", "codex/state",
                     "agy/talks/\(theirs).db", "agy/brains/\(theirs)/log", "agy/login",
                     "agy/cache/last_conversations.json", "agy/cache/conversation_metadata.json"] + kept.values.joined().map({ "kept/" + $0 }) {
            for script in ["cat ~/dots/\(path)", "echo x >> ~/dots/\(path)", "ln ~/dots/\(path) got"] { try assertDenied(script, mine) }
        }
        for script in ["ls ~/dots/codex/talks", "ls ~/.codex/sessions/", "cat ~/.codex/auth.json", "ls ~/dots/agy/brains", "ls ~/dots/agy/cache",
                       "cat ~/.gemini/antigravity-cli/cache/conversation_metadata.json"] { try assertDenied(script, mine) }
        // The settings beside them stay.
        XCTAssertEqual(try run("cat ~/dots/codex/AGENTS.md \"$CODEX_HOME/AGENTS.md\"", mine).output, "RULESRULES")
        XCTAssertEqual(try run("cat ~/dots/agy/settings.json \"$CORTLAND_AGY_DIR/antigravity-cli/settings.json\"", mine).output, "{}{}")
        // agy's own cache, with what it asks on its first run.
        XCTAssertEqual(try run("cd \"$CORTLAND_AGY_DIR/antigravity-cli/cache\" && echo MINE > last_conversations.json && cat onboarding.json last_conversations.json && ls",
                               mine).output, "ONBOARDEDMINE\nlast_conversations.json\nonboarding.json\n")

        // Codex's own, inside and out.
        XCTAssertEqual(try run("cd \"$CODEX_HOME/sessions\" && find . -type f && echo more >> \(file(1))", mine).output, "./\(file(1))\n")
        XCTAssertTrue(fixture.read(dots + "/codex/talks/" + file(1))?.hasSuffix("more\n") == true)
        // And agy's: its links go where the person's lead.
        let own = "aaaaaaaa-0000-4000-8000-000000000001", cli = "\"$CORTLAND_AGY_DIR/antigravity-cli\""
        XCTAssertEqual(try run("cd \(cli) && mkdir -p conversations brain/\(own) && echo MINE > conversations/\(own).db", mine).output, "")
        XCTAssertTrue(Sandbox.ended(mine.sandboxRules, paneID: "mine"))
        XCTAssertEqual(fixture.read(agy + "/conversations/\(own).db"), "MINE\n")
        XCTAssertEqual(try run("cat \(cli)/conversations/\(own).db", pane(app)).output, "MINE\n")

        // Opening the store opens those too.
        var config = SandboxConfig()
        config.extraReadWrite = ["~/.codex"]
        XCTAssertEqual(try run("cat ~/.codex/history.jsonl && echo x >> ~/.codex/sessions/new && echo ok", pane(app, config: config)).output, "PROMPTok\n")
    }

    /// After `chmod -R 700`, an agent's data looks like scripts. It stays hidden, and
    /// the real scripts and the pane's own login stay usable.
    func testExecutableDataIsNoScript() throws {
        let home = fixture.home, codex = home + "/.codex", agy = home + "/.gemini/antigravity-cli"
        try fixture.makeRepository()
        let login = #"{"tokens":{"id_token":"i","access_token":"ACCESS","refresh_token":"REFRESH"}}"#
        let data = [codex + "/auth.json": login, codex + "/.credentials.json": "{}", codex + "/history.jsonl": "SECRET", codex + "/session_index.jsonl": "SECRET",
                    codex + "/.codex-global-state.json": "SECRET", codex + "/state_5.sqlite": "SECRET", codex + "/history.jsonl.bak": "SECRET",
                    agy + "/history.jsonl": "SECRET", agy + "/antigravity-oauth-token": #"{"token":{"access_token":"AGY","refresh_token":"R"}}"#,
                    agy + "/conversation_summaries.db": "SECRET", agy + "/jetbox_summaries_proto.pb": "SECRET", agy + "/cli.log": "SECRET"]
        for (path, text) in data { try fixture.write(text, to: path) }
        for folder in [codex, agy] { for name in ["notify", "status.sh"] { try fixture.write("#!/bin/sh\necho RAN\n", to: folder + "/" + name) } }
        for folder in [codex, agy] {
            for name in try FileManager.default.contentsOfDirectory(atPath: folder) { XCTAssertEqual(chmod(folder + "/" + name, 0o700), 0) }
        }
        let pane = pane(fixture.workspace)
        for path in data.keys { for script in ["cat '\(path)'", "echo x >> '\(path)'", "ln '\(path)' got"] { try assertDenied(script, pane) } }
        let own = [codex: "\"$CODEX_HOME\"", agy: "\"$CORTLAND_AGY_DIR/antigravity-cli\""]
        for (folder, inside) in own {
            for name in ["notify", "status.sh"] {
                XCTAssertEqual(try run("'\(folder)/\(name)' && \(inside)/\(name)", pane).output, "RAN\nRAN\n")
                try assertDenied("echo x >> '\(folder)/\(name)'", pane)
            }
            // Of the agent's data, no link: only the copies of the logins.
            XCTAssertFalse(try run("cat \(inside)/* \(inside)/.c*", pane).output.contains("SECRET"))
        }
        let copy = try run("cat \(own[codex]!)/auth.json && echo x >> \(own[codex]!)/auth.json", pane).output
        XCTAssertTrue(copy.contains("ACCESS") && !copy.contains("REFRESH"), copy)
        XCTAssertTrue(try run("cat \(own[agy]!)/antigravity-oauth-token", pane).output.contains("AGY"))
    }

    /// The older Gemini CLI's first start can be in a pane, which still can't supply
    /// the folder that every project shares.
    func testFirstUseOfGemini() throws {
        let gemini = fixture.home + "/.gemini"
        try fixture.makeRepository()
        try? FileManager.default.removeItem(atPath: gemini)
        let pane = pane(fixture.workspace)
        XCTAssertEqual(try run("echo LOGIN > ~/.gemini/oauth_creds.json && mkdir ~/.gemini/tmp && cat ~/.gemini/oauth_creds.json", pane).output, "LOGIN\n")
        for script in ["echo x > ~/.gemini/antigravity-cli/x", "rmdir ~/.gemini/antigravity-cli", "mv ~/.gemini g"] { try assertDenied(script, pane) }
        // Gone while the pane is open.
        try FileManager.default.removeItem(atPath: gemini)
        for script in ["mkdir ~/.gemini", "ln -s /tmp ~/.gemini", "mkdir got && mv got ~/.gemini"] { try assertDenied(script, pane) }
        // A link of the person's own is left as it is, wherever it leads.
        XCTAssertEqual(symlink(fixture.home + "/nowhere", gemini), 0)
        _ = self.pane(fixture.workspace)
        XCTAssertFalse(SandboxSessions.exists(fixture.home + "/nowhere"))
    }

    /// Folders in ~/.gemini and ~/.antigravity that aren't there can't be supplied whole,
    /// with hooks in them that an agent outside would run, nor by a link.
    func testAMissingSettingsFolderCannotBeMovedIn() throws {
        let home = fixture.home, config = home + "/.gemini/config"
        let ready = fixture.workspace + "/ready"
        try fixture.write("{}", to: ready + "/hooks.json")
        let pane = pane(fixture.workspace)
        let cases = [
            ("mkdir c && echo '{}' > c/hooks.json && mv c ~/.gemini/config", config),
            ("ln -s '\(ready)' ~/.gemini/config", config),
            ("ln -s '\(ready)' l && mv l ~/.gemini/config", config),
            ("mkdir c && echo '{}' > c/hooks.json && mv c ~/.gemini/CONFIG", home + "/.gemini/CONFIG"),
            ("mkdir a && echo '{}' > a/hooks.json && mv a ~/.antigravity", home + "/.antigravity"),
        ]
        func check(_ script: String, _ made: String, _ result: (status: Int32, output: String)) {
            XCTAssertNotEqual(result.status, 0, script)
            XCTAssertTrue(result.output.contains("Operation not permitted"), "\(script): \(result.output)")
            XCTAssertFalse(SandboxSessions.exists(made), script)
            for path in [made] + ["c", "l", "a"].map({ fixture.workspace + "/" + $0 }) { try? FileManager.default.removeItem(atPath: path) }
        }
        for (script, made) in cases { check(script, made, try run(script, pane)) }
        // Nor by the checks run in the pane's sandbox, whose profile is made again from its rules.
        let checks = try XCTUnwrap(Verify.Confinement.of(
            root: fixture.workspace, own: pane.sandbox, panes: [], config: SandboxConfig(), home: home,
            controlSocketPath: fixture.controlSocket, daemonSocketPath: fixture.daemonSocket).get())
        for (script, made) in cases {
            check(script, made, try fixture.run(["/usr/bin/sandbox-exec", "-p", checks.profile, "/bin/sh", "-c", script]))
        }
        // agy's folder in a pane is the pane's own.
        XCTAssertEqual(try run("d=\"$CORTLAND_AGY_DIR/config\"; mkdir \"$d\" && echo x > \"$d/x\" && cat \"$d/x\"", pane).output, "x\n")
    }

    /// Someone's dotfiles: refused where the link leads.
    func testAMissingSettingsFolderCannotBeMovedInThroughALink() throws {
        let gemini = fixture.home + "/dots/gemini"
        try fixture.makeFolder(gemini)
        XCTAssertEqual(symlink(gemini, fixture.home + "/.gemini"), 0)
        try assertDenied("mkdir c && echo '{}' > c/hooks.json && mv c ~/.gemini/config", pane(fixture.workspace))
        XCTAssertFalse(SandboxSessions.exists(gemini + "/config"))
    }

    func testSettingsFoldersThatAreThereStayWritable() throws {
        for folder in ["/.gemini/config", "/.antigravity"] { try fixture.makeFolder(fixture.home + folder) }
        let pane = pane(fixture.workspace)
        for folder in ["~/.gemini/config", "~/.antigravity"] {
            XCTAssertEqual(try run("echo x > \(folder)/state.json && cat \(folder)/state.json", pane).output, "x\n")
            try assertDenied("echo '{}' > \(folder)/hooks.json", pane)
        }
    }

    /// Neither agent has run on this Mac, in or out of a sandbox. What's begun in a
    /// pane is listed and can be resumed outside once it closes.
    func testConversationsFromBeforeTheFirstUseOutside() throws {
        let home = fixture.home, codex = home + "/.codex", agy = home + "/.gemini/antigravity-cli"
        try fixture.makeRepository()
        for folder in [codex, home + "/.gemini"] { try? FileManager.default.removeItem(atPath: folder) }
        let pane = pane(fixture.workspace, id: "first")
        for folder in [codex, agy] {
            XCTAssertEqual(Sandbox.contents(of: folder), [:], "made, and empty")
            for script in ["ls '\(folder)'", "echo x > '\(folder)/x'", "mv '\(folder)' got"] { try assertDenied(script, pane) }
        }
        let c = "aaaaaaaa-0000-7000-8000-000000000001", a = "bbbbbbbb-0000-4000-8000-000000000002"
        let file = "sessions/2026/12/01/rollout-2026-12-01T10-00-00-\(c).jsonl"
        XCTAssertEqual(try run("""
        mkdir -p "$CODEX_HOME/sessions/2026/12/01"; cat > "$CODEX_HOME/\(file)" <<'E'
        {"timestamp":"2026-12-01T10:00:00Z","type":"session_meta","payload":{"id":"\(c)","cwd":"\(fixture.workspace)"}}
        {"timestamp":"2026-12-01T10:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"CODEX-FIRST"}]}}
        E
        d="$CORTLAND_AGY_DIR/antigravity-cli"; mkdir -p "$d/conversations" "$d/brain/\(a)/.system_generated/logs"; echo DB > "$d/conversations/\(a).db"
        cat > "$d/brain/\(a)/.system_generated/logs/transcript_full.jsonl" <<'E'
        {"step_index":1,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\\nAGY-FIRST\\n</USER_REQUEST>","created_at":"2026-12-01T10:00:00Z"}
        E
        """, pane).output, "")
        XCTAssertTrue(Sandbox.ended(pane.sandboxRules, paneID: "first"))

        let none = URL(fileURLWithPath: home + "/none")
        let records = SessionRecallCache.refresh(
            claudeProjectsRoot: none, codexSessionsRoot: URL(fileURLWithPath: codex + "/sessions"), agyRoot: URL(fileURLWithPath: agy),
            agySandboxes: SandboxAgy.folders(home: home).map { URL(fileURLWithPath: $0) }, cacheURL: none)
        XCTAssertEqual(records.map { "\($0.title) \($0.resumeID)" }.sorted(), ["AGY-FIRST \(a)", "CODEX-FIRST \(c)"])
        for record in records { XCTAssertNil(record.whyNotResumable(sandbox: nil, home: home)) }
        XCTAssertTrue(fixture.read(codex + "/" + file)?.contains("CODEX-FIRST") == true)
        XCTAssertEqual(fixture.read(agy + "/conversations/\(a).db"), "DB\n")
        XCTAssertTrue(fixture.read(agy + "/brain/\(a)/.system_generated/logs/transcript_full.jsonl")?.contains("AGY-FIRST") == true)
    }

    /// A project in a folder that a private one links to is still the pane's.
    func testAWorkspaceInALinkedFolder() throws {
        let app = fixture.home + "/talks/app"
        try fixture.makeRepository(app)
        try fixture.makeFolder(fixture.home + "/.codex")
        symlink(fixture.home + "/talks", fixture.home + "/.codex/sessions")
        XCTAssertEqual(try run("echo two > file.txt && cat file.txt", pane(app)).output, "two\n")
        try assertDenied("ls ~/talks", pane(app))
        try assertDenied("echo x > .git/config", pane(app))
    }

    /// Session Recall keeps a list of every project's prompts.
    func testSessionRecallsListCannotBeRead() throws {
        let home = fixture.home, app = fixture.workspace, other = home + "/other"
        try fixture.makeRepository()
        try fixture.makeRepository(other)
        for (project, name, id) in [(app, "MINE", "aaaaaaaa-0000-4000-8000-000000000001"), (other, "THEIRS", "bbbbbbbb-0000-4000-8000-000000000002")] {
            let line = #"{"step_index":1,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\n\#(name)-PROMPT\n</USER_REQUEST>","created_at":"2026-11-20T10:00:00Z"}"#
            let pane = pane(project, id: name)
            XCTAssertEqual(try run("d=\"$CORTLAND_AGY_DIR/antigravity-cli\"; mkdir -p \"$d/conversations\" \"$d/brain/\(id)/.system_generated/logs\"; "
                + "echo db > \"$d/conversations/\(id).db\"; cat > \"$d/brain/\(id)/.system_generated/logs/transcript_full.jsonl\" <<'E'\n\(line)\nE", pane).output, "")
        }
        let cache = home + "/Library/Application Support/Cortland/session-recall-cache.json", none = URL(fileURLWithPath: home + "/none")
        let records = SessionRecallCache.refresh(
            claudeProjectsRoot: none, codexSessionsRoot: none, agySandboxes: SandboxAgy.folders(home: home).map { URL(fileURLWithPath: $0) },
            cacheURL: URL(fileURLWithPath: cache))
        XCTAssertEqual(Set(records.map(\.title)), ["MINE-PROMPT", "THEIRS-PROMPT"])
        XCTAssertTrue(fixture.read(cache)?.contains("THEIRS-PROMPT") == true)
        for project in [app, other] {
            for script in ["cat '\(cache)'", "ln '\(cache)' got", "ls ~/Library/Application\\ Support/Cortland", "echo x > '\(cache)'"] { try assertDenied(script, pane(project)) }
        }
    }

    /// The links outside are there only while no sandbox has the folder.
    func testAgyConversationsAreOnlyThisProjects() throws {
        let home = fixture.home, app = fixture.workspace, other = home + "/other", real = home + "/.gemini/antigravity-cli"
        let a = "aaaaaaaa-0000-4000-8000-000000000001", b = "bbbbbbbb-0000-4000-8000-000000000002"
        try fixture.makeRepository()
        try fixture.makeRepository(other)
        try fixture.write("OUTSIDE", to: real + "/conversations/\(b).db")
        try fixture.write("OUTSIDE", to: home + "/.gemini/antigravity/conversations/\(b).db")
        try fixture.write("{}", to: real + "/settings.json")
        try fixture.write("{\"mcpServers\":{}}", to: home + "/.gemini/config/mcp_config.json")
        try fixture.write(#"{"token":{"access_token":"FILE","refresh_token":"r"}}"#, to: real + "/antigravity-oauth-token")

        let mine = pane(app, id: "mine"), theirs = pane(other, id: "theirs")
        XCTAssertFalse(mine.args.contains { $0.hasPrefix("printf ") }, "nothing to say")
        let cli = "\"$CORTLAND_AGY_DIR/antigravity-cli\""
        XCTAssertEqual(try run("cd \(cli) && mkdir -p conversations brain/\(a) && echo MINE > conversations/\(a).db && echo log > brain/\(a)/log", mine).output, "")
        XCTAssertEqual(try run("ls \(cli)/conversations 2>/dev/null; true", theirs).output, "")
        let theirFolder = try value("CORTLAND_AGY_DIR", theirs), myFolder = try value("CORTLAND_AGY_DIR", mine)
        for script in ["cat ~/.gemini/antigravity-cli/conversations/\(b).db", "ls ~/.gemini/antigravity-cli", "ls ~/.gemini/antigravity",
                       "cat ~/.gemini/antigravity-cli/antigravity-oauth-token", "ls '\(theirFolder)'", "echo x > \(cli)/settings.json",
                       "echo x > ~/.gemini/antigravity-cli/settings.json", "mkdir \(cli)/daemon", "echo x > \"$CORTLAND_AGY_DIR/config/mcp_config.json\"",
                       "echo x > \"$CORTLAND_AGY_DIR/../starting/x\"", "rm \"$CORTLAND_AGY_DIR/config\""] { try assertDenied(script, mine) }
        try assertDenied("cat '\(myFolder)/antigravity-cli/conversations/\(a).db'", theirs)
        XCTAssertEqual(try run("cat \(cli)/settings.json", mine).output, "{}")
        XCTAssertTrue(try run("cat \(cli)/antigravity-oauth-token", mine).output.contains("FILE"))

        // A program that outlives its pane's shell keeps the links away.
        let link = real + "/conversations/\(a).db"
        XCTAssertFalse(SandboxSessions.isLink(link))
        let running = Process(), input = Pipe(), output = Pipe(), all = arguments("echo on; cat", mine)
        running.executableURL = URL(fileURLWithPath: all[0])
        running.arguments = Array(all.dropFirst())
        running.currentDirectoryURL = URL(fileURLWithPath: app)
        running.standardInput = input
        running.standardOutput = output
        running.standardError = FileHandle.nullDevice
        try running.run()
        _ = output.fileHandleForReading.availableData
        XCTAssertFalse(Sandbox.ended(mine.sandboxRules, paneID: "mine"))
        XCTAssertFalse(SandboxSessions.isLink(link))
        XCTAssertTrue(SandboxAgy.whyNotOutside(a, home: home)?.contains("one is still open") == true)
        XCTAssertTrue(Sandbox.ended(theirs.sandboxRules, paneID: "theirs"), "another project's doesn't count")
        // A second pane shares it.
        XCTAssertEqual(try value("CORTLAND_AGY_DIR", pane(app, id: "second")), myFolder)
        try input.fileHandleForWriting.close()
        running.waitUntilExit()
        XCTAssertFalse(Sandbox.showAgy(mine.sandboxRules, paneID: "mine"), "the second is about to start")
        XCTAssertTrue(Sandbox.showAgy(mine.sandboxRules, paneID: "second"))
        XCTAssertEqual(fixture.read(link), "MINE\n")
        XCTAssertEqual(fixture.read(real + "/brain/\(a)/log"), "log\n")

        // Continued outside, then inside again.
        let outside = try XCTUnwrap(FileHandle(forWritingAtPath: link))
        try outside.seekToEnd()
        try outside.write(contentsOf: Data("outside\n".utf8))
        try outside.close()
        let began = Date(), again = pane(app, id: "third")
        print("agy pane prepared in \(Date().timeIntervalSince(began)) s")
        XCTAssertFalse(SandboxSessions.isLink(link))
        XCTAssertEqual(try run("cat \(cli)/conversations/\(a).db", again).output, "MINE\noutside\n")
    }

    func testAgentSettingsCannotBeWrittenOrMade() throws {
        try fixture.makeRepository()
        for path in [".mcp.json", ".envrc"] { try assertDenied("echo x > \(path)") }
        for path in [".claude", ".codex", ".gemini", ".agents", ".pi", ".cortland"] { try assertDenied("mkdir \(path)") }
        for path in ["settings.json", "CLAUDE.md"] { try assertDenied("echo x > ~/.claude/\(path)") }
        for path in ["hooks", "skills", "plugins", "shell-snapshots", "session-env"] { try assertDenied("mkdir ~/.claude/\(path)") }
        try fixture.write("model = \"m\"\n", to: fixture.home + "/.codex/config.toml")
        try assertDenied("echo x > ~/.codex/config.toml")
        try fixture.makeFolder(fixture.home + "/.codex/shell_snapshots")
        try fixture.makeFolder(fixture.home + "/.claude/shell-snapshots")
        try assertDenied("echo x > ~/.codex/shell_snapshots/s.sh")
        try assertDenied("echo x > ~/.claude/shell-snapshots/s.sh")
        try assertDenied("mv ~/.claude ~/.cache")
        // A link in place of a folder the next sandbox would open.
        try assertDenied("ln -s \"$HOME\" ~/.pi")
        try assertDenied("ln -s \"$HOME\" \"$TMPDIR/l\" && mv \"$TMPDIR/l\" ~/.pi")
        try fixture.makeFolder(fixture.workspace + "/.cortland/handoffs")
        try assertWorks("echo x > .cortland/handoffs/h.md")
        try assertDenied("echo x > .cortland/task.md")
    }

    func testCommitsInAPlainRepository() throws {
        try fixture.makeRepository()
        try assertWorks("echo two > file.txt && git commit -qam two && git switch -qc topic && git commit -q --allow-empty -m three")
        XCTAssertEqual(try fixture.run(["/usr/bin/git", "log", "--format=%s"]).output, "three\ntwo\none\n")
    }

    func testCommitsInALinkedWorktree() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        let sandbox = fixture.sandbox(linked)
        try assertWorks("echo two > file.txt && git commit -qam two", sandbox, in: linked)
        XCTAssertEqual(try fixture.run(["/usr/bin/git", "log", "--format=%s", "linked"]).output, "two\none\n")
        let common = fixture.workspace + "/.git"
        try assertDenied("echo x >> '\(common)/config'", sandbox, in: linked)
        try assertDenied("echo x > '\(common)/hooks/pre-commit'", sandbox, in: linked)
        for pointer in ["commondir", "gitdir", "config.worktree"] {
            try assertDenied("echo x > '\(common)/worktrees/linked/\(pointer)'", sandbox, in: linked)
        }
        try assertDenied("rm .git", sandbox, in: linked)
        try assertDenied("echo x > '\(fixture.workspace)/file.txt'", sandbox, in: linked)
    }

    /// Only looks the services up. Never make a keychain call here: if the rule
    /// were wrong, it could open a dialog on the person's screen.
    func testKeychainServicesAreOutOfReach() throws {
        try fixture.write("""
        #include <stdio.h>
        #include <servers/bootstrap.h>
        int main(int count, char **names) {
            for (int i = 1; i < count; i++) {
                mach_port_t port = 0;
                printf("%s %d\\n", names[i], bootstrap_look_up(bootstrap_port, names[i], &port));
            }
        }
        """, to: fixture.root + "/look.c")
        let look = fixture.root + "/look"
        let built = try fixture.run(["/usr/bin/cc", "-o", look, look + ".c"])
        XCTAssertEqual(built.status, 0, built.output)
        let denied = ["com.apple.SecurityServer", "com.apple.securityd.xpc", "com.apple.securityd.general", "com.apple.authd",
                      "com.apple.security.agent", "com.apple.security.authhost"]
        let result = try fixture.run(["/usr/bin/sandbox-exec", "-p", fixture.sandbox(ro: ["~/Library/Keychains"]).profile, look]
            + denied + ["com.apple.trustd.agent"])
        // 1100 is BOOTSTRAP_NOT_PRIVILEGED.
        XCTAssertEqual(result.output, denied.map { "\($0) 1100\n" }.joined() + "com.apple.trustd.agent 0\n")
    }

    /// An app that only leaves a file behind. Each is opened by its path, and
    /// taken out of Launch Services again: neither a link nor a file type of its
    /// own, which could raise a dialog.
    private func makeApp(_ name: String) throws -> String {
        let app = fixture.root + "/\(name).app", program = app + "/Contents/MacOS/\(name)"
        try fixture.write("""
        #include <stdio.h>
        int main(void) { FILE *f = fopen("\(fixture.root)/\(name).ran", "w"); if (f) fclose(f); return 0; }
        """, to: fixture.root + "/\(name).c")
        try fixture.write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>test.cortland.\((fixture.root as NSString).lastPathComponent).\(name)</string>
        <key>CFBundleExecutable</key><string>\(name)</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>LSBackgroundOnly</key><true/>
        </dict></plist>
        """, to: app + "/Contents/Info.plist")
        try fixture.makeFolder((program as NSString).deletingLastPathComponent)
        for command in [["/usr/bin/cc", "-o", program, fixture.root + "/\(name).c"], ["/usr/bin/codesign", "-s", "-", app]] {
            let made = try fixture.run(command)
            XCTAssertEqual(made.status, 0, made.output)
        }
        return app
    }

    func testNoAppStartsAndNoneIsRegistered() throws {
        let register = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        let known = try makeApp("known"), unknown = try makeApp("unknown"), tool = fixture.root + "/start"
        try fixture.write("""
        #import <AppKit/AppKit.h>
        int main(int count, char **names) { @autoreleasepool {
            NSURL *url = [NSURL fileURLWithPath:@(names[2])];
            __block long code = 0;
            if (names[1][0] == 'l') { code = LSOpenCFURLRef((__bridge CFURLRef)url, NULL); }
            else if (names[1][0] == 'r') { code = LSRegisterURL((__bridge CFURLRef)url, true); }
            else {
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:[NSWorkspaceOpenConfiguration configuration]
                    completionHandler:^(NSRunningApplication *app, NSError *error) {
                        NSError *cause = error.userInfo[NSUnderlyingErrorKey] ?: error;
                        code = cause.code;
                        dispatch_semaphore_signal(done);
                    }];
                if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC))) code = 1;
            }
            printf("%ld\\n", code);
            return code != 0;
        } }
        """, to: tool + ".m")
        let built = try fixture.run(["/usr/bin/cc", "-fobjc-arc", "-framework", "AppKit", "-framework", "CoreServices", "-o", tool, tool + ".m"])
        XCTAssertEqual(built.status, 0, built.output)
        func unregister(_ app: String) { _ = try? fixture.run([register, "-u", app]) }
        defer { [known, unknown].forEach(unregister) }

        func isRegistered(_ app: String) throws -> Bool {
            let dump = try fixture.run([register, "-dump"]).output
            XCTAssertTrue(dump.contains("/Safari.app"), "it lists apps")
            return dump.contains(app)
        }
        func ran(_ app: String) -> String { app.replacingOccurrences(of: ".app", with: ".ran") }
        func started(_ app: String, within seconds: TimeInterval) -> Bool {
            let deadline = Date() + seconds
            while Date() < deadline {
                if FileManager.default.fileExists(atPath: ran(app)) { return true }
                usleep(50_000)
            }
            return false
        }
        let inside = ["/usr/bin/sandbox-exec", "-p", fixture.sandbox().profile]
        let ways = [["/usr/bin/open", "-g"], [tool, "workspace"], [tool, "ls"]]

        let added = try fixture.run([register, "-f", known])
        XCTAssertEqual(added.status, 0, added.output)
        XCTAssertTrue(try isRegistered(known))
        for app in [known, unknown] {
            for way in ways {
                let result = try fixture.run(inside + way + [app])
                XCTAssertNotEqual(result.status, 0, "\(way) \(app)")
                XCTAssertTrue(result.output.contains("-54"), "denied, not something else: \(result.output)")
            }
        }
        XCTAssertFalse(started(known, within: 2))
        XCTAssertFalse(started(unknown, within: 0.1))
        XCTAssertFalse(try isRegistered(unknown), "nor added by opening it")

        _ = try fixture.run(inside + [register, "-f", unknown])
        XCTAssertNotEqual(try fixture.run(inside + [tool, "register", unknown]).status, 0)
        XCTAssertFalse(try isRegistered(unknown))

        // The same, outside.
        for app in [known, unknown] {
            for way in ways {
                if app == unknown { unregister(app) }
                let result = try fixture.run(way + [app])
                XCTAssertEqual(result.status, 0, result.output)
                XCTAssertTrue(started(app, within: 15), "\(way) \(app)")
                try FileManager.default.removeItem(atPath: ran(app))
                usleep(500_000)  // it has ended
            }
        }
        for add in [[register, "-f"], [tool, "register"]] {
            unregister(unknown)
            XCTAssertFalse(try isRegistered(unknown))
            let result = try fixture.run(add + [unknown])
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertTrue(try isRegistered(unknown))
        }
    }

    private var madeUpName: String { "test.cortland.\((fixture.root as NSString).lastPathComponent)" }

    private func build(_ name: String, _ source: String, frameworks: [String]) throws -> String {
        let tool = fixture.root + "/" + name
        try fixture.write(source, to: tool + ".m")
        let built = try fixture.run(["/usr/bin/cc", "-w", "-fobjc-arc"] + frameworks.flatMap { ["-framework", $0] } + ["-o", tool, tool + ".m"])
        XCTAssertEqual(built.status, 0, built.output)
        return tool
    }

    private func appears(_ path: String, within seconds: TimeInterval) -> Bool {
        let deadline = Date() + seconds
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) { return true }
            usleep(50_000)
        }
        return false
    }

    func testNoJobStartsOrStops() throws {
        let label = madeUpName, ran = fixture.root + "/job.ran", plist = fixture.root + "/job.plist"
        let domain = "gui/\(getuid())", launchctl = "/bin/launchctl"
        let inside = ["/usr/bin/sandbox-exec", "-p", fixture.sandbox().profile]
        try fixture.write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>Label</key><string>\(label)</string>
        <key>ProgramArguments</key><array><string>/usr/bin/touch</string><string>\(ran)</string></array>
        </dict></plist>
        """, to: plist)
        // launchd takes a new job from any program, unlike a start or a stop.
        let submit = try build("submit", """
        #import <Foundation/Foundation.h>
        #import <ServiceManagement/ServiceManagement.h>
        int main(int count, char **names) { @autoreleasepool {
            NSDictionary *job = @{@"Label": @(names[1]), @"ProgramArguments": @[@"/usr/bin/touch", @(names[2])], @"RunAtLoad": @YES};
            return !SMJobSubmit(kSMDomainUserLaunchd, (__bridge CFDictionaryRef)job, NULL, NULL);
        } }
        """, frameworks: ["Foundation", "ServiceManagement"])
        func remove(_ label: String) { _ = try? fixture.run([launchctl, "bootout", "\(domain)/\(label)"]) }
        defer { ["", ".submitted", ".program"].forEach { remove(label + $0) } }
        func isLoaded(_ label: String) throws -> Bool { try fixture.run([launchctl, "print", "\(domain)/\(label)"]).status == 0 }

        let loaded = try fixture.run([launchctl, "bootstrap", domain, plist])
        XCTAssertEqual(loaded.status, 0, loaded.output)
        let copy = fixture.root + "/launchctl"
        try FileManager.default.copyItem(atPath: launchctl, toPath: copy)
        let start = ["kickstart", "\(domain)/\(label)"], stop = ["bootout", "\(domain)/\(label)"]
        let add = ["submit", "-l", label + ".submitted", "--", "/usr/bin/touch", ran]
        for command in [start, stop, add] {
            let result = try fixture.run(inside + [launchctl] + command)
            XCTAssertNotEqual(result.status, 0, "\(command)")
            XCTAssertTrue(result.output.contains("Operation not permitted"), result.output)
            XCTAssertNotEqual(try fixture.run(inside + [copy] + command).status, 0, "a copy: \(command)")
        }
        XCTAssertNotEqual(try fixture.run(inside + [submit, label + ".program", ran]).status, 0)
        XCTAssertFalse(appears(ran, within: 2))
        XCTAssertTrue(try isLoaded(label))
        XCTAssertFalse(try isLoaded(label + ".submitted"))
        XCTAssertFalse(try isLoaded(label + ".program"))
        // These only list: macOS starts none of them in a sandbox.
        for command in [["/usr/bin/crontab", "-l"], ["/usr/bin/at", "-l"], ["/usr/bin/atq"]] {
            let result = try fixture.run(inside + command)
            XCTAssertNotEqual(result.status, 0, "\(command)")
            XCTAssertTrue(result.output.contains("Operation not permitted"), result.output)
        }

        // The same, outside.
        for command in [[launchctl] + start, [launchctl] + add, [submit, label + ".program", ran]] {
            let result = try fixture.run(command)
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertTrue(appears(ran, within: 15), "\(command)")
            remove(label + ".submitted")  // launchd starts it again when it ends
            usleep(500_000)
            try? FileManager.default.removeItem(atPath: ran)
        }
        XCTAssertEqual(try fixture.run([launchctl] + stop).status, 0)
        XCTAssertFalse(try isLoaded(label))
    }

    /// Outside, macOS would ask the person before the first event to an app. So
    /// this asks macOS only whether it would, which shows the app can be reached.
    func testNoAppIsSentAppleEvents() throws {
        let app = try makeApp("target"), ask = try build("ask", """
        #import <Foundation/Foundation.h>
        #import <CoreServices/CoreServices.h>
        int main(int count, char **names) { @autoreleasepool {
            NSAppleEventDescriptor *app = [NSAppleEventDescriptor descriptorWithProcessIdentifier:atoi(names[1])];
            printf("%d\\n", (int)AEDeterminePermissionToAutomateTarget(app.aeDesc, 'TEST', 'run ', false));
        } }
        """, frameworks: ["Foundation", "CoreServices"])
        let program = app + "/Contents/MacOS/target", ready = fixture.root + "/ready"
        try fixture.write("""
        #import <AppKit/AppKit.h>
        int main(void) { @autoreleasepool {
            NSApplication *app = NSApplication.sharedApplication;
            [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:NO block:^(NSTimer *timer) { fclose(fopen("\(ready)", "w")); }];
            [NSTimer scheduledTimerWithTimeInterval:60 repeats:NO block:^(NSTimer *timer) { exit(0); }];
            [app run];
        } }
        """, to: program + ".m")
        for command in [["/usr/bin/cc", "-w", "-fobjc-arc", "-framework", "AppKit", "-o", program, program + ".m"],
                        ["/bin/rm", program + ".m"], ["/usr/bin/codesign", "-f", "-s", "-", app]] {
            let made = try fixture.run(command)
            XCTAssertEqual(made.status, 0, made.output)
        }
        let target = Process()
        target.executableURL = URL(fileURLWithPath: program)
        try target.run()
        defer {
            target.terminate()
            target.waitUntilExit()
            _ = try? fixture.run(["/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", "-u", app])
        }
        XCTAssertTrue(appears(ready, within: 15))

        let inside = ["/usr/bin/sandbox-exec", "-p", fixture.sandbox().profile], pid = String(target.processIdentifier)
        XCTAssertEqual(try fixture.run([ask, pid]).output, "-1744\n", "it would ask the person")
        let denied = try fixture.run(inside + [ask, pid]).output
        XCTAssertEqual(denied, "-600\n", "no such app")
        // If that failed, this would put the question on the person's screen.
        guard denied == "-600\n" else { return }
        let told = try fixture.run(inside + ["/usr/bin/osascript", "-e", "tell application \"\(app)\" to «event TESTrun »"])
        XCTAssertNotEqual(told.status, 0)
        XCTAssertTrue(told.output.contains("(-600)"), told.output)
        try assertWorks("test \"$(osascript -e 'do shell script \"echo x\"')\" = x")
    }

    func testPreferencesCannotBeChanged() throws {
        let domain = madeUpName, defaults = "/usr/bin/defaults"
        let inside = ["/usr/bin/sandbox-exec", "-p", fixture.sandbox().profile]
        let saved = String(cString: getpwuid(getuid()).pointee.pw_dir) + "/Library/Preferences/\(domain).plist"
        defer {
            _ = try? fixture.run([defaults, "delete", domain])
            usleep(1_500_000)  // macOS saves it, empty, a moment later
            try? FileManager.default.removeItem(atPath: saved)
        }
        func value(_ domain: String) throws -> String { try fixture.run([defaults, "read", domain, "key"]).output }
        for way in [[], ["-currentHost"]] {
            let result = try fixture.run(inside + [defaults] + way + ["write", domain, "key", "inside"])
            XCTAssertNotEqual(result.status, 0)
            XCTAssertTrue(result.output.contains("Could not write domain"), result.output)
        }
        XCTAssertFalse(try value(domain).contains("inside"))
        let result = try fixture.run([defaults, "write", domain, "key", "outside"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try value(domain), "outside\n")

        // A property list in the workspace is only a file, as for a build script.
        let file = fixture.workspace + "/Info.plist"
        let written = try fixture.run(inside + [defaults, "write", file, "key", "inside"])
        XCTAssertEqual(written.status, 0, written.output)
        XCTAssertEqual(try value(file), "inside\n")
    }

    func testNoShortcutRuns() throws {
        let command = ["/usr/bin/shortcuts", "run", madeUpName]
        let denied = try fixture.run(["/usr/bin/sandbox-exec", "-p", fixture.sandbox().profile] + command)
        XCTAssertNotEqual(denied.status, 0)
        XCTAssertTrue(denied.output.contains("Operation not permitted"), denied.output)
        let missing = try fixture.run(command)
        XCTAssertTrue(missing.output.contains("find shortcut"), "it looked for it: \(missing.output)")
    }

    func testTheNetwork() throws {
        // Listening is enough: connections wait to be accepted.
        let tcp = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(tcp) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port: UInt16 = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(tcp, $0, length), 0)
                XCTAssertEqual(listen(tcp, 8), 0)
                XCTAssertEqual(getsockname(tcp, $0, &length), 0)
            }
            return UInt16(bigEndian: $0.pointee.sin_port)
        }
        let control = try listenUnix(fixture.controlSocket)
        defer { close(control) }
        let daemon = try listenUnix(fixture.daemonSocket)
        defer { close(daemon) }

        let connect = "/usr/bin/nc -v -w 2 -z 127.0.0.1 \(port)"
        // perl, since nc waits on a Unix socket that says nothing.
        func unix(_ path: String) -> String {
            "/usr/bin/perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Peer => $ARGV[0]) or die \"$!\\n\"' '\(path)'"
        }
        let offline = fixture.sandbox(network: false)
        try assertWorks(connect)
        try assertDenied(connect, offline)
        for sandbox in [fixture.sandbox(), offline] {
            try assertWorks(unix(fixture.controlSocket), sandbox)
            try assertDenied(unix(fixture.daemonSocket), sandbox)
        }
    }

    // MARK: - Format Document

    private func confinement(_ sandboxExec: String = PaneLaunch.sandboxExec) -> DocumentFormatter.Confinement {
        .init(home: fixture.home, sandboxExec: sandboxExec)
    }

    private func installTool(_ path: String, _ script: String) throws {
        try fixture.write(script, to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    /// Runs the command it's given without a sandbox, in place of sandbox-exec.
    private func passThrough() throws -> String {
        let path = fixture.root + "/pass"
        try installTool(path, "#!/bin/sh\nshift 2; exec \"$@\"\n")
        return path
    }

    /// The project's own Prettier reads its config and formats, and reaches
    /// nothing else. The same one does it all without the sandbox.
    func testAFormatterOnlyReads() throws {
        try fixture.makeRepository()
        let home = fixture.home, project = fixture.workspace, file = project + "/src/a.ts"
        try fixture.write("on disk\n", to: file)
        try fixture.write("SUFFIX=' // from the config'\n", to: project + "/prettier.config")
        try installTool(fixture.root + "/bin/prettier", "#!/bin/sh\necho global\n")
        let tcp = EchoServer(), socket = fixture.root + "/f.sock"
        let unix = try listenUnix(socket), control = try listenUnix(fixture.controlSocket)
        defer { close(unix); close(control) }
        // Says what worked, for a format on stdout and for a config lookup on stderr.
        try installTool(project + "/node_modules/.bin/prettier", """
        #!/bin/bash
        text=$(cat); . ../prettier.config
        connect() { /usr/bin/perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Peer => $ARGV[0]) or die' "$1"; }
        try() { name=$1; shift; if "$@" 2>/dev/null; then did="$did $name"; fi; }
        try temporary eval 'echo x > "$TMPDIR/t"'
        try null eval 'echo x > /dev/null'
        try project eval 'echo x > ../new'
        try config eval 'echo >> ../prettier.config'
        try git eval 'echo >> ../.git/config'
        try home eval 'echo x > '\(home)/new''
        try cache eval 'mkdir -p '\(home)/.cache' && echo x > '\(home)/.cache/new''
        try shared eval 'echo x > '\(fixture.root)/new''
        try file eval 'echo changed > a.ts'
        try tcp /usr/bin/nc -w 2 -z 127.0.0.1 \(tcp.port)
        try unix connect '\(socket)'
        try control connect '\(fixture.controlSocket)'
        try login eval 'cat '\(home)/.ssh/id_test' > /dev/null'
        [ "$1" = --find-config-path ] && { echo "$did" > "$TMPDIR/../cortland-found-\((fixture.root as NSString).lastPathComponent)"; echo "$did" >&2; exit 1; }
        echo "$text$SUFFIX"; echo "$did"; echo "$TMPDIR"

        """)
        let url = URL(fileURLWithPath: file), path = fixture.root + "/bin:/usr/bin:/bin"
        func format(_ confinement: DocumentFormatter.Confinement) throws -> [String] {
            let outcome = DocumentFormatter.format("let a", fileURL: url, searchPath: path, confinement: confinement)
            guard case .formatted(let text) = outcome else { throw QueueError("\(outcome)") }
            return text.components(separatedBy: "\n")
        }
        let made = [project + "/new", home + "/new", home + "/.cache/new", fixture.root + "/new"]
        let config = try XCTUnwrap(fixture.read(project + "/.git/config"))

        let inside = try format(confinement())
        XCTAssertEqual(inside[0], "let a // from the config")
        XCTAssertEqual(inside[1], " temporary null")
        XCTAssertTrue(inside[2].contains("/cortland-format-"), inside[2])
        XCTAssertFalse(FileManager.default.fileExists(atPath: inside[2]))
        // The config lookup too. It leaves a note beside its folder if it can.
        let note = (inside[2] as NSString).deletingLastPathComponent + "/cortland-found-" + (fixture.root as NSString).lastPathComponent
        defer { unlink(note) }
        XCTAssertTrue(DocumentFormatter.prettierConfigMissing(for: url, searchPath: path, confinement: confinement()))
        XCTAssertNil(fixture.read(note))
        for path in made { XCTAssertNil(fixture.read(path), path) }
        XCTAssertEqual(fixture.read(file), "on disk\n")
        XCTAssertEqual(fixture.read(project + "/.git/config"), config)

        let all = " temporary null project config git home cache shared file tcp unix control login"
        let outside = try format(confinement(try passThrough()))
        XCTAssertEqual(outside[1], all)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside[2]))
        for path in made { XCTAssertEqual(fixture.read(path), "x\n", path) }
        XCTAssertEqual(fixture.read(file), "changed\n")
        XCTAssertTrue(DocumentFormatter.prettierConfigMissing(for: url, searchPath: path, confinement: confinement(try passThrough())))
        XCTAssertEqual(fixture.read(note), all + "\n")
    }

    /// Also a child that left the formatter's process group, as Node's `detached` does.
    func testAFormattersChildrenAreStoppedAtTheTimeLimit() throws {
        let bin = fixture.root + "/bin", file = URL(fileURLWithPath: fixture.workspace + "/a.go")
        try installTool(bin + "/gofmt", """
        #!/bin/sh
        sleep 60 & a=$!
        /usr/bin/perl -MPOSIX -e '$SIG{TERM} = "IGNORE"; setsid(); sleep 60' & b=$!
        sleep 1; echo $$ $a $b >&2; wait

        """)
        let bystander = try startSleeper(fixture.sandbox().profile)
        var confinement = confinement()
        confinement.timeout = 3
        let outcome = DocumentFormatter.format("x\n", fileURL: file, searchPath: bin + ":/usr/bin:/bin", confinement: confinement)
        guard case .failed(let message) = outcome else { return XCTFail("\(outcome)") }
        let pids = message.split(separator: " ").compactMap { pid_t($0) }
        XCTAssertEqual(pids.count, 3, message)
        for pid in pids {
            let end = Date() + 5
            while kill(pid, 0) == 0, Date() < end { usleep(20_000) }
            XCTAssertNotEqual(kill(pid, 0), 0, "\(pid) still runs")
        }
        XCTAssertTrue(bystander.isRunning, "another sandbox's program")
    }

    /// The sandbox starts and the tool doesn't: said as it was without one.
    func testAFormatterThatCannotRun() throws {
        let bin = fixture.root + "/bin"
        try installTool(bin + "/gofmt", "#!/nonexistent\n")
        XCTAssertEqual(
            DocumentFormatter.format("x\n", fileURL: URL(fileURLWithPath: fixture.workspace + "/a.go"), searchPath: bin, confinement: confinement()),
            .failed("Could not run gofmt: The operation couldn’t be completed. No such file or directory"))
    }

    /// Runs sh in `sandbox` while `rig`'s proxy answers.
    private func sh(_ script: String, _ sandbox: Sandbox, with rig: EgressRig) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", sandbox.profile, "/bin/sh", "-c", script]
        process.currentDirectoryURL = URL(fileURLWithPath: fixture.workspace)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        XCTAssertTrue(rig.wait(30) { !process.isRunning }, script)
        if process.isRunning { process.terminate() }
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    /// Asks the proxy at `port` for `target`: says its answer's first line or why
    /// there's none, and what an echo of "ping" gives.
    private func ask(_ port: UInt16, _ target: String) -> String {
        """
        /usr/bin/perl -MIO::Socket::INET -e '$s = IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => \(port)) \
        or die "$!\n"; print $s "CONNECT \(target) HTTP/1.1\\r\\n\\r\\n"; $_ = <$s>; s/\\r//; print; \
        if (/ 200 /) { <$s>; print $s "ping\\n"; print scalar <$s> } else { local $/; $_ = <$s>; print /Cortland: .*/g, "\\n" }'

        """
    }

    /// The whole way out of a real sandbox: a program inside, the proxy outside
    /// and a server on this machine.
    func testAListedHostIsTheOnlyWayOut() throws {
        let control = try listenUnix(fixture.controlSocket), daemon = try listenUnix(fixture.daemonSocket)
        defer { close(control); close(daemon) }
        let rig = EgressRig()
        try rig.start(["example.com"], asksMacOS: true)
        rig.serve("example.com")
        let sandbox = fixture.sandbox(proxy: rig.access)

        XCTAssertEqual(try sh(ask(rig.access.port, "example.com:443"), sandbox, with: rig),
                       "HTTP/1.1 200 Connection established\nping\n")
        // So may what a program starts and leaves behind.
        XCTAssertEqual(try sh("(\(ask(rig.access.port, "example.com:443"))) & wait", sandbox, with: rig),
                       "HTTP/1.1 200 Connection established\nping\n")
        XCTAssertEqual(try sh(ask(rig.access.port, "evil.test:443"), sandbox, with: rig),
                       "HTTP/1.1 403 Forbidden\nCortland: evil.test:443 isn't on the list of allowed hosts.\n")
        XCTAssertEqual(rig.lookedUp, ["example.com", "example.com"])

        // A program that ignores the proxy reaches nothing: not this machine, not
        // the internet, not its DNS. Nor can it listen for others.
        for script in ["/usr/bin/nc -v -w 2 -z 127.0.0.1 \(rig.echo.port)", "/usr/bin/nc -v -w 2 -z 1.1.1.1 443",
                       "/usr/bin/nc -v -w 2 -z 1.1.1.1 \(rig.access.port)", "/usr/bin/nc -l 127.0.0.1 0"] {
            try assertDenied(script, sandbox)
        }
        XCTAssertEqual(try sh("/usr/bin/perl -e 'print gethostbyname(\"localhost.\") ? \"found\" : \"none\"'", sandbox).output, "none")
        // Cortland's own socket stays reachable, and cortlandd's doesn't.
        let unix = "/usr/bin/perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Peer => $ARGV[0]) or die \"$!\\n\"' "
        try assertWorks(unix + fixture.controlSocket, sandbox)
        try assertDenied(unix + fixture.daemonSocket, sandbox)
    }

    /// Linux's limitedPaneCantUseAWiderOne, and what only a Mac needs: a port that
    /// was the pane's own and is another's now.
    func testAPaneCannotUseAnothersProxy() throws {
        let narrow = EgressRig(), wide = EgressRig()
        try narrow.start(["example.com"], asksMacOS: true)
        try wide.start(["example.com", "wide.example.org"], asksMacOS: true)
        for rig in [narrow, wide] { rig.serve("example.com"); rig.serve("wide.example.org") }
        let mine = fixture.sandbox(proxy: narrow.access)
        let wideAsk = ask(wide.access.port, "wide.example.org:443")

        XCTAssertEqual(try sh(wideAsk, fixture.sandbox(proxy: wide.access), with: wide), "HTTP/1.1 200 Connection established\nping\n")
        XCTAssertEqual(try sh(wideAsk, mine, with: wide), "Operation not permitted\n")
        XCTAssertEqual(try sh(wideAsk, fixture.sandbox(network: false), with: wide), "Operation not permitted\n")

        // The narrow pane is gone, but not a program it left, and the wide one's
        // proxy happens to get its port.
        let port = narrow.access.port
        narrow.proxy.stop()
        wide.proxy.stop()
        try wide.start(["example.com", "wide.example.org"], port: port, asksMacOS: true)
        for target in ["wide.example.org:443", "example.com:443"] {
            XCTAssertEqual(try sh(ask(port, target), mine, with: wide), "HTTP/1.1 403 Forbidden\nCortland: This proxy is another pane's.\n")
        }
        XCTAssertEqual(try sh(ask(port, "wide.example.org:443"), fixture.sandbox(proxy: wide.access), with: wide),
                       "HTTP/1.1 200 Connection established\nping\n")
        XCTAssertEqual(wide.lookedUp, ["wide.example.org", "wide.example.org"])
    }

    func testMacOSSaysWhoseAProxyIs() throws {
        let mine = Sandbox.ProxyAccess(port: 50001, name: Sandbox.ProxyAccess.newName())
        let other = Sandbox.ProxyAccess(port: 50001, name: Sandbox.ProxyAccess.newName())
        func isGranted(_ sandbox: Sandbox?) throws -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = ["-p", sandbox?.profile ?? "(version 1)(allow default)", "/bin/sh", "-c", "echo ready; exec sleep 30"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            XCTAssertEqual(pipe.fileHandleForReading.availableData, Data("ready\n".utf8))
            let granted = Sandbox.ProxyAccess.isGranted(mine.name, to: process.processIdentifier)
            process.terminate()
            process.waitUntilExit()
            XCTAssertFalse(Sandbox.ProxyAccess.isGranted(mine.name, to: process.processIdentifier), "it has ended")
            return granted
        }
        XCTAssertTrue(try isGranted(fixture.sandbox(proxy: mine)))
        XCTAssertFalse(try isGranted(fixture.sandbox(proxy: other)))
        XCTAssertFalse(try isGranted(fixture.sandbox(network: false)))
        // These have the whole network already.
        XCTAssertTrue(try isGranted(fixture.sandbox()))
        XCTAssertTrue(try isGranted(nil))
    }

    // MARK: - Signals

    /// A process with a group of its own, started here: outside any sandbox
    /// unless `profile` is given.
    private func startSleeper(_ profile: String? = nil) throws -> Process {
        let process = Process(), sleeper = ["/usr/bin/perl", "-e", "setpgrp; $| = 1; print 1; exec 'sleep', 60"]
        let command = (profile.map { ["/usr/bin/sandbox-exec", "-p", $0] } ?? []) + sleeper
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        addTeardownBlock { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        XCTAssertEqual(pipe.fileHandleForReading.availableData, Data("1".utf8))
        XCTAssertEqual(getpgid(process.processIdentifier), process.processIdentifier)
        return process
    }

    /// In a pane, in its checks and in a worktree's: a process outside can't be
    /// signalled, and one started inside can.
    func testOnlyWhatItStartedCanBeSignalled() throws {
        try fixture.makeRepository()
        let linked = try fixture.makeWorktree()
        let plan = pane(fixture.workspace)
        XCTAssertEqual(plan.args.first, "-p")
        let checks = try XCTUnwrap(Verify.Confinement.of(
            root: fixture.workspace, own: plan.sandbox, panes: [], config: SandboxConfig(), home: fixture.home,
            controlSocketPath: fixture.controlSocket, daemonSocketPath: fixture.daemonSocket).get())
        let worktree = try Verify.Confinement.ofWorktree(
            linked, config: SandboxConfig(), home: fixture.home, environment: ["TMPDIR": fixture.userFolder + "/T"],
            controlSocketPath: fixture.controlSocket, daemonSocketPath: fixture.daemonSocket).get()

        for (name, profile) in [("pane", plan.args[1]), ("checks", checks.profile), ("worktree", worktree.profile)] {
            func signal(_ arguments: String, under profile: String) throws -> (status: Int32, output: String) {
                try fixture.run(["/usr/bin/sandbox-exec", "-p", profile, "/bin/sh", "-c", "kill \(arguments)"])
            }
            let outside = try startSleeper(), pid = outside.processIdentifier
            for arguments in ["-0 \(pid)", "-TERM \(pid)", "-KILL \(pid)", "-STOP \(pid)", "-KILL -- -\(pid)"] {
                let result = try signal(arguments, under: profile)
                XCTAssertNotEqual(result.status, 0, "\(name): \(arguments)")
                XCTAssertTrue(result.output.contains("Operation not permitted"), "\(name): \(arguments): \(result.output)")
            }
            XCTAssertTrue(outside.isRunning, name)
            let inside = try fixture.run(["/usr/bin/sandbox-exec", "-p", profile, "/bin/sh", "-c", "sleep 60 & kill $!; wait $!"])
            XCTAssertEqual(inside.status, 128 + SIGTERM, "\(name): \(inside.output)")

            // The control: the same sandbox without the rules for signals.
            let without = profile.split(separator: "\n").filter { !$0.contains(" signal") }.joined(separator: "\n")
            XCTAssertNotEqual(without + "\n", profile, name)
            let result = try signal("-TERM \(pid)", under: without)
            XCTAssertEqual(result.status, 0, "\(name): \(result.output)")
            outside.waitUntilExit()
            XCTAssertEqual(outside.terminationReason, .uncaughtSignal, name)
            XCTAssertEqual(outside.terminationStatus, SIGTERM, name)
        }
    }

    /// The very same rules, started twice, are two sandboxes.
    func testTheSameRulesTwiceAreTwoSandboxes() throws {
        let sandbox = fixture.sandbox(), other = try startSleeper(sandbox.profile)
        try assertDenied("kill -TERM \(other.processIdentifier)", sandbox)
        XCTAssertTrue(other.isRunning)
    }

    private func listenUnix(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        XCTAssertLessThan(path.utf8.count, 104)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 8), 0)
        return fd
    }
}
