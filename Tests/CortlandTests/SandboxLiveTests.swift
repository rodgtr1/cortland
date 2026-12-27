import CortlandCore
import XCTest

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
        try assertWorks("echo x > \"$TMPDIR/t\" && echo x > ~/Library/Caches/c && echo x > ~/.claude/history.jsonl")
        try assertDenied("echo {} > ~/.claude.json")
        try assertWorks("mkdir ~/.cache ~/.pi && echo x > ~/.cache/c && echo x > /dev/null")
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
        mkdir -p projects/p shell-snapshots backups && echo said > projects/p/s.jsonl && echo prompt >> history.jsonl && echo SAVED
        """)
        XCTAssertEqual(output, own + "/.claude\n1\n1\n1\n1\n{}\n1\n{\"saved\":1}\nSAVED\n")
        // Conversations and prompts are the real ones; the rest is the pane's own.
        XCTAssertEqual(fixture.read(home + "/.claude/projects/p/s.jsonl"), "said\n")
        XCTAssertEqual(fixture.read(home + "/.claude/history.jsonl"), "prompt\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/.claude/shell-snapshots"))

        // Unreadable: nothing of it goes in, and the pane says so.
        for broken in [String(real.dropLast(5)), "[\"OTHER-SECRET\"]", ""] {
            let output = try start(broken, in: repo, show).output
            XCTAssertTrue(output.contains("without your settings from ~/.claude.json, which couldn't be read"), output)
            XCTAssertTrue(output.hasSuffix("START\n{}\n"), output)
        }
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

    func testAgentSettingsCannotBeWrittenOrMade() throws {
        try fixture.makeRepository()
        for path in [".mcp.json", ".envrc"] { try assertDenied("echo x > \(path)") }
        for path in [".claude", ".codex", ".gemini", ".agents", ".pi", ".cortland"] { try assertDenied("mkdir \(path)") }
        for path in ["settings.json", "CLAUDE.md"] { try assertDenied("echo x > ~/.claude/\(path)") }
        for path in ["hooks", "skills", "plugins", "shell-snapshots", "session-env"] { try assertDenied("mkdir ~/.claude/\(path)") }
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
