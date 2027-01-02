import XCTest
@testable import Cortland
@testable import CortlandCore

/// The workspace's own folders for agy: when ~/.gemini/antigravity-cli has links to
/// the conversations in them, and what they get of the settings and the login. That
/// no link is there while a sandbox runs is in SandboxLiveTests.
@MainActor
final class SandboxAgyTests: XCTestCase {
    private var fixture: SandboxFixture!
    private var home: String { fixture.home }
    private var real: String { home + "/.gemini/antigravity-cli" }
    private var workspace: SandboxFolders.Workspace { .init(home: home, root: fixture.workspace) }
    private var folder: String { SandboxFolders.folder(workspace) }
    private let a = "aaaaaaaa-0000-4000-8000-000000000001", b = "bbbbbbbb-0000-4000-8000-000000000002"

    override func setUp() async throws {
        fixture = try SandboxFixture()
        try fixture.makeFolder(real)
    }
    override func tearDown() async throws { fixture.remove() }

    private func prepare(_ keychain: SandboxAgy.Login = .none, pane: String = "p") throws -> (data: String, notice: String?) {
        let got = SandboxAgy.prepare(workspace, paneID: pane, isUsed: true, keychain: { _ in keychain })
        return (try XCTUnwrap(got.gemini) + "/antigravity-cli", got.notice)
    }
    private func converse(_ id: String, in data: String) throws {
        try fixture.write("db", to: data + "/conversations/\(id).db")
        try fixture.write("{}\n", to: data + "/brain/\(id)/.system_generated/logs/transcript_full.jsonl")
    }
    private func link(_ id: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: real + "/conversations/\(id).db") }
    private func brainLink(_ id: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: real + "/brain/\(id)") }
    private func login(_ token: String) -> Data { Data(#"{"token":{"access_token":"\#(token)","refresh_token":"r"},"auth_method":"consumer"}"#.utf8) }

    // MARK: - Conversations

    func testLinksAreThereOnlyBetweenSandboxes() throws {
        try converse(b, in: real)
        let first = try prepare()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: first.data).sorted(), ["cache"], "none of the ones begun outside")
        try converse(a, in: first.data)
        XCTAssertFalse(SandboxAgy.ended(folder, paneID: "another"), "about to start")
        XCTAssertNil(link(a))
        XCTAssertTrue(SandboxAgy.ended(folder, paneID: "p"))
        XCTAssertEqual(link(a), first.data + "/conversations/\(a).db")
        XCTAssertEqual(brainLink(a), first.data + "/brain/\(a)")
        XCTAssertNil(SandboxAgy.whyNotOutside(a, home: home))

        let second = try prepare()
        XCTAssertEqual(second.data, first.data, "the same, with its conversations")
        XCTAssertNil(link(a))
        XCTAssertNil(brainLink(a))
        XCTAssertTrue(SandboxSessions.exists(real + "/conversations/\(b).db"), "the person's own stays")
        let why = try XCTUnwrap(SandboxAgy.whyNotOutside(a, home: home))
        XCTAssertTrue(why.contains("one is still open") && why.contains(fixture.workspace), why)
        XCTAssertNil(SandboxAgy.whyNotOutside(b, home: home))

        // Never started, or cortlandd wasn't there to see the end.
        utimes(SandboxAgy.slots(in: folder)[0].starting + "/p", [timeval(tv_sec: 1, tv_usec: 0), timeval(tv_sec: 1, tv_usec: 0)])
        SandboxAgy.refresh(home: home)
        XCTAssertNotNil(link(a))
    }

    func testOnlyPlainFilesAreLinked() throws {
        let data = try prepare().data
        for (n, spoil) in [
            { (id: String) in symlink(self.home + "/.ssh/id_test", data + "/brain/\(id)/key"); return () },
            { id in Darwin.link(self.home + "/.ssh/id_test", data + "/brain/\(id)/key"); return () },
            { id in symlink(self.home + "/.ssh/id_test", data + "/conversations/\(id).db-wal"); return () },
            { id in mkfifo(data + "/brain/\(id)/pipe", 0o600); return () },
        ].enumerated() {
            let id = "cccccccc-0000-4000-8000-00000000000\(n)"
            try converse(id, in: data)
            spoil(id)
        }
        try converse(a, in: data)
        try converse(b, in: data)
        try fixture.write("theirs", to: real + "/brain/\(b)/file")
        XCTAssertTrue(SandboxAgy.ended(folder, paneID: "p"))
        XCTAssertNotNil(link(a))
        for n in 0..<4 {
            let id = "cccccccc-0000-4000-8000-00000000000\(n)"
            XCTAssertNil(link(id), id)
            XCTAssertNil(brainLink(id), id)
            XCTAssertTrue(SandboxAgy.whyNotOutside(id, home: home)?.contains("only be resumed in a sandboxed pane") == true)
        }
        XCTAssertNil(link(b), "half of each would mix two conversations")
        XCTAssertEqual(fixture.read(real + "/brain/\(b)/file"), "theirs")
    }

    func testOneOpenOutsideKeepsItsFolder() throws {
        try fixture.makeRepository()
        let c = "cccccccc-0000-4000-8000-000000000003"
        func why(_ id: String) -> String? {
            var config = SandboxConfig()
            config.enabled = true
            return SessionRecord(agent: .agy, cwd: fixture.workspace, repo: "", sessionID: id, resumeID: id, timestamp: nil, title: "", aiTitle: nil,
                                 resumeCommand: "", logPath: "").whyNotResumable(sandbox: config, home: home)
        }
        let first = try prepare(.keychain(login("ONE")))
        try converse(a, in: first.data)
        try converse(c, in: first.data)
        XCTAssertTrue(SandboxAgy.ended(folder, paneID: "p"))
        let open = Process(), pipe = Pipe()
        open.executableURL = URL(fileURLWithPath: "/bin/sh")
        open.arguments = ["-c", "exec 3<\"$1\"; echo open; exec cat", "sh", real + "/conversations/\(a).db"]
        open.standardInput = pipe
        let said = Pipe()
        open.standardOutput = said
        try open.run()
        _ = said.fileHandleForReading.availableData

        let second = try prepare(.refused("x"))
        XCTAssertNotEqual(second.data, first.data)
        XCTAssertTrue(second.notice?.contains("has a conversation of this workspace open") == true)
        XCTAssertNotNil(link(a), "it's still agy's outside")
        XCTAssertEqual(SandboxFolders.read(SandboxAgy.slots(in: folder)[1].note).data, SandboxFolders.read(SandboxAgy.slots(in: folder)[0].note).data)
        XCTAssertTrue(second.notice?.hasPrefix("agy's login couldn't be read from your keychain (x). It uses the copy made of your login earlier.") == true,
                      "a copy in the new folder is still known as one")
        try converse(b, in: second.data)
        // A new pane gets the second folder, shared or not, and never the first's
        // while agy outside has one of them open.
        for ended in [false, true] {
            if ended { XCTAssertTrue(SandboxAgy.ended(folder, paneID: "p")) }
            XCTAssertNil(why(b), "the folder a new pane gets")
            for id in [a, c] {
                let said = try XCTUnwrap(why(id), id)
                XCTAssertTrue(said.contains("Close that agy, then resume this one"), said)
            }
        }
        XCTAssertNotNil(link(a), "asking takes no link away")
        try pipe.fileHandleForWriting.close()
        open.waitUntilExit()
        XCTAssertNil(why(c))
        XCTAssertNil(why(a))

        // Brought into one again.
        let third = try prepare()
        XCTAssertNil(third.notice.flatMap { $0.contains("open") ? $0 : nil })
        XCTAssertEqual(SandboxAgy.conversations(in: SandboxAgy.slots(in: folder)[0]), [a, b, c])
        XCTAssertEqual(third.data, first.data)
        XCTAssertNotNil(fixture.read(third.data + "/brain/\(b)/.system_generated/logs/transcript_full.jsonl"))
    }

    func testAFolderWithConversationsOutlivesItsWorkspace() throws {
        let data = try prepare().data
        try FileManager.default.removeItem(atPath: fixture.workspace)
        try converse(a, in: data)
        XCTAssertTrue(SandboxAgy.ended(folder, paneID: "p"))
        SandboxAgy.refresh(home: home, unusedFor: 0)
        XCTAssertTrue(SandboxSessions.exists(data))
        unlink(data + "/conversations/\(a).db")
        SandboxAgy.refresh(home: home, unusedFor: 0)
        XCTAssertFalse(SandboxSessions.exists(folder))
    }

    // MARK: - Settings and login

    func testSettingsAreLinked() throws {
        try fixture.write("{}", to: real + "/settings.json")
        try fixture.write("{}", to: home + "/.gemini/config/hooks.json")
        try fixture.write("x", to: home + "/.gemini/antigravity/conversations/x")
        try fixture.write("ID", to: real + "/installation_id")
        let data = try prepare().data, gemini = (data as NSString).deletingLastPathComponent
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: data + "/settings.json"), real + "/settings.json")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: gemini + "/config"), home + "/.gemini/config")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: gemini).sorted(), ["antigravity-cli", "config"])
        XCTAssertEqual(fixture.read(data + "/installation_id"), "ID")
    }

    func testTheKeychainsLoginIsCopiedIn() throws {
        let file = "/antigravity-oauth-token"
        var pane = try prepare(.keychain(login("ONE")))
        XCTAssertEqual(fixture.read(pane.data + file).map { Data($0.utf8) }, login("ONE"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: pane.data + file)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(pane.notice, "agy uses a copy of your login from the keychain here.")
        // agy inside renews its own.
        try login("RENEWED").write(to: URL(fileURLWithPath: pane.data + file))
        _ = try prepare(.keychain(login("ONE")))
        XCTAssertTrue(fixture.read(pane.data + file)?.contains("RENEWED") == true)
        _ = try prepare(.keychain(login("TWO")))
        XCTAssertTrue(fixture.read(pane.data + file)?.contains("TWO") == true)
        // Refused: what's there stays, and the pane says so.
        pane = try prepare(.refused("macOS said no"))
        XCTAssertTrue(fixture.read(pane.data + file)?.contains("TWO") == true)
        XCTAssertEqual(pane.notice, "agy's login couldn't be read from your keychain (macOS said no). It uses the copy made of your login earlier.")
        // Signed out outside: the copy goes.
        pane = try prepare(.none)
        XCTAssertNil(fixture.read(pane.data + file))
        XCTAssertEqual(pane.notice, "There's no agy login in your keychain. Sign in to agy once in here, for this project's sandboxed panes.")
        // Signed in in here: it stays in here, for this project.
        try login("INSIDE").write(to: URL(fileURLWithPath: pane.data + file))
        for (keychain, why) in [(SandboxAgy.Login.none, "There's no agy login in your keychain."),
                                (.refused("x"), "agy's login couldn't be read from your keychain (x).")] {
            pane = try prepare(keychain)
            XCTAssertTrue(fixture.read(pane.data + file)?.contains("INSIDE") == true)
            XCTAssertEqual(pane.notice, why + " It uses the sign-in made in this project's sandboxed panes.")
        }
        XCTAssertNil(fixture.read(real + file))
        let other = SandboxAgy.prepare(.init(home: home, root: home + "/other"), paneID: "", isUsed: true, keychain: { _ in .refused("x") })
        XCTAssertEqual(other.notice, "agy's login couldn't be read from your keychain (x). Sign in to agy once in here, for this project's sandboxed panes.")
        XCTAssertNil(fixture.read(try XCTUnwrap(other.gemini) + "/antigravity-cli" + file), "not another project's")
        // Kept in a file, as without a keychain: that one, and nothing to say.
        try login("FILE").write(to: URL(fileURLWithPath: real + file))
        pane = try prepare(.keychain(login("NO")))
        XCTAssertTrue(fixture.read(pane.data + file)?.contains("FILE") == true)
        XCTAssertNil(pane.notice)
        try login("FILE-2").write(to: URL(fileURLWithPath: real + file))
        SandboxAgy.refresh(home: home)
        XCTAssertTrue(fixture.read(pane.data + file)?.contains("FILE-2") == true)
    }

    /// With a keychain of its own in the scratch home, never the person's: macOS's
    /// `security` finds keychains by HOME. Skipped where there can be none.
    func testReadingAKeychain() throws {
        XCTAssertEqual(SandboxAgy.keychainLogin(home: home), .none, "a home without a keychain is not asked for one")
        let keychain = home + "/Library/Keychains/login.keychain-db"
        try fixture.makeFolder((keychain as NSString).deletingLastPathComponent)
        try fixture.makeFolder(home + "/Library/Preferences")
        func security(_ arguments: String...) throws -> (status: Int32, output: String) { try fixture.run(["/usr/bin/security"] + arguments) }
        let made = try security("create-keychain", "-p", "x", keychain)
        try XCTSkipIf(made.status != 0, "no keychain can be made here: \(made.output)")
        // Only this keychain in the list, or the test isn't reading its own.
        _ = try security("list-keychains", "-s", keychain)
        let list = try security("list-keychains").output
        XCTAssertTrue(list.contains(keychain) && !list.contains(NSHomeDirectory() + "/Library/Keychains/"), list)
        XCTAssertEqual(SandboxAgy.keychainLogin(home: home), .none)
        let item = "go-keyring-base64:" + login("FAKE").base64EncodedString()
        XCTAssertEqual(try security("add-generic-password", "-s", "gemini", "-a", "antigravity", "-w", item, keychain).status, 0)
        XCTAssertEqual(SandboxAgy.keychainLogin(home: home), .keychain(login("FAKE")))
        XCTAssertEqual(try security("add-generic-password", "-U", "-s", "gemini", "-a", "antigravity", "-w", "junk", keychain).status, 0)
        XCTAssertEqual(SandboxAgy.keychainLogin(home: home), .refused("it isn't in a form Cortland knows"))
        _ = try security("delete-keychain", keychain)
    }

    /// In a shell, only Cortland's `agy` function gives agy its folder.
    func testAShellWithoutTheIntegrationIsTold() throws {
        try fixture.makeRepository()
        func says(_ command: [String]?, shell: String = "/bin/zsh", on: Bool = true) -> Bool {
            PaneLaunch.build(.init(
                paneID: UUID().uuidString, shell: shell, shellIntegration: on, startDirectory: fixture.workspace, homeDirectory: home, command: command,
                baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + fixture.userFolder + "/T"],
                socketPath: fixture.controlSocket, approvalModeFilePath: home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: fixture.daemonSocket)
            )).args.contains { $0.contains("without Cortland's shell integration") }
        }
        try fixture.write("{}", to: real + "/settings.json")
        XCTAssertTrue(says(nil))
        XCTAssertFalse(says(["agy"]))
        try ShellIntegration.installIntegration(home: home)
        XCTAssertFalse(says(nil))
        XCTAssertFalse(says(nil, shell: "/bin/bash"))
        XCTAssertTrue(says(nil, shell: "/bin/ksh"))
        XCTAssertTrue(says(nil, on: false))
        try fixture.write("source \"$HOME/.config/cortland/shell-integration/cortland.zsh\"\n", to: home + "/.zshrc")
        XCTAssertFalse(says(nil, on: false))
    }

    /// agy is installed but hasn't run yet, so it has no folder.
    func testAgysFirstUseIsExplained() throws {
        try fixture.makeRepository()
        try FileManager.default.removeItem(atPath: home + "/.gemini")
        func notice(_ command: [String]? = nil) -> String {
            PaneLaunch.build(.init(
                paneID: UUID().uuidString, shell: "/bin/zsh", startDirectory: fixture.workspace, homeDirectory: home, command: command,
                baseEnvironment: ["PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + fixture.userFolder + "/T"],
                socketPath: fixture.controlSocket, approvalModeFilePath: home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: fixture.daemonSocket)
            )).args.first { $0.contains("agy login") || $0.contains("shell integration") } ?? ""
        }
        let login = "There's no agy login in your keychain. Sign in to agy once in here, for this project's sandboxed panes."
        for _ in 1...2 { XCTAssertEqual(notice(), "", "nobody without agy hears of it") }
        XCTAssertEqual(Sandbox.contents(of: real), [:], "made, and empty")
        XCTAssertEqual(notice(["/elsewhere/agy"]), login)
        try fixture.write("#!/bin/sh\n", to: home + "/.local/bin/agy")
        chmod(home + "/.local/bin/agy", 0o755)
        XCTAssertEqual(notice(), login + "\n  agy can't start when typed here without Cortland's shell integration, "
            + "which needs bash or zsh, and to be on in Preferences, under Terminal.")
    }

    /// Both shells' function and the shim: the folder first, once, and only in a sandbox.
    func testTheWrappersNameTheFolder() throws {
        let bin = fixture.root + "/bin", dir = fixture.root + "/a b/.gemini"
        try fixture.write("#!/bin/sh\nprintf '[%s]' \"$@\"\n", to: bin + "/agy")
        chmod(bin + "/agy", 0o755)
        try fixture.write(ShellIntegration.zshScript, to: fixture.root + "/i.zsh")
        try fixture.write(ShellIntegration.bashScript, to: fixture.root + "/i.bash")
        try fixture.write(ShellIntegration.agyShim, to: fixture.root + "/shims/agy")
        chmod(fixture.root + "/shims/agy", 0o755)
        func ways(_ rest: String, _ environment: [String]) throws -> [(status: Int32, output: String)] {
            let env = ["/usr/bin/env", "HOME=" + home, "PATH=\(bin):/usr/bin:/bin", "TERM_PROGRAM=Cortland"] + environment
            return try [
                fixture.run(env + ["/bin/zsh", "-f", "-c", "source '\(fixture.root)/i.zsh'; agy \(rest)"]),
                fixture.run(env + ["/bin/bash", "--norc", "-c", "source '\(fixture.root)/i.bash'; agy \(rest)"]),
                fixture.run(env + ["CORTLAND_SHIM_DIR=\(fixture.root)/shims", "/bin/sh", "-c", "'\(fixture.root)/shims/agy' \(rest)"]),
            ]
        }
        let inside = ["CORTLAND_AGY_DIR=" + dir]
        for got in try ways("models", inside) {
            XCTAssertTrue(got.output.contains("[--gemini_dir=\(dir)][--no-server][models]"), got.output)
        }
        for got in try ways("--mode plan x", inside) { XCTAssertEqual(got.output, "[--gemini_dir=\(dir)][--no-server][--mode][plan][x]") }
        for got in try ways("--gemini_dir=/x --no-server --mode plan", inside) { XCTAssertEqual(got.output, "[--gemini_dir=/x][--no-server][--mode][plan]") }
        for got in try ways("models", []) { XCTAssertFalse(got.output.contains("gemini_dir"), got.output) }

        // Outside, one that a sandbox still has is explained; any other is agy's to answer.
        let data = try prepare().data
        try converse(a, in: data)
        for got in try ways("--conversation \(a)", []) {
            XCTAssertEqual(got.status, 1)
            XCTAssertTrue(got.output.contains("belongs to the sandboxed panes of \(fixture.workspace)."), got.output)
        }
        for got in try ways("--conversation=\(b)", []) { XCTAssertTrue(got.output.contains("[--conversation=\(b)]"), got.output) }
        XCTAssertTrue(SandboxAgy.ended(folder, paneID: "p"))
        for got in try ways("--conversation \(a)", []) { XCTAssertTrue(got.output.contains("[\(a)]"), got.output) }
    }

    // MARK: - Session Recall

    func testSessionRecallListsThemOnce() throws {
        let data = try prepare().data
        let line = #"{"step_index":1,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\nInside\n</USER_REQUEST>","created_at":"2026-11-20T10:00:00Z"}"#
        try converse(a, in: data)
        let log = data + "/brain/\(a)/.system_generated/logs/transcript_full.jsonl"
        try fixture.write(line + "\n", to: log)
        try fixture.makeFolder(data + "/brain/\(b)/.system_generated/logs")
        symlink(home + "/.ssh/id_test", data + "/brain/\(b)/.system_generated/logs/transcript_full.jsonl")
        XCTAssertTrue(SandboxAgy.ended(folder, paneID: "p"))
        XCTAssertNotNil(link(a))

        let url = URL(fileURLWithPath: home), roots = SandboxAgy.folders(home: home).map { URL(fileURLWithPath: $0) }
        let records = SessionLogScanner.scan(claudeProjectsRoot: url.appendingPathComponent("no"), codexSessionsRoot: url.appendingPathComponent("no"),
                                             agyRoot: URL(fileURLWithPath: real), agySandboxes: roots)
        XCTAssertEqual(records.map(\.resumeID), [a], "one row, and nothing through a link")
        XCTAssertEqual(records.first?.title, "Inside")
        XCTAssertEqual(records.first?.cwd, fixture.workspace)
        XCTAssertEqual(records.first?.logPath, log)
        XCTAssertNotNil(LiveSessionTitles.canonicalAgentLog(log, agent: .agy, home: url))
    }

    func testWhyASessionCannotBeResumedInANewTab() throws {
        try fixture.makeRepository()
        try converse(a, in: try prepare().data)
        try converse(b, in: real)
        func why(_ agent: SessionAgent, _ id: String, _ cwd: String?, sandboxed: Bool, open: [String] = [], profile: String? = nil) -> String? {
            var config = SandboxConfig()
            config.enabled = sandboxed
            if let profile { config.profiles = [.init(path: profile, extraReadWrite: open)] } else { config.extraReadWrite = open }
            return SessionRecord(agent: agent, cwd: cwd, repo: "", sessionID: id, resumeID: id, timestamp: nil, title: "", aiTitle: nil, resumeCommand: "", logPath: "")
                .whyNotResumable(sandbox: config, home: home)
        }
        let app = fixture.workspace
        XCTAssertNil(why(.agy, a, app, sandboxed: true))
        XCTAssertTrue(why(.agy, a, app, sandboxed: false)?.contains("Close them, then resume it") == true)
        XCTAssertTrue(why(.agy, a, home + "/other", sandboxed: true)?.contains("belongs to the sandboxed panes of") == true)
        XCTAssertTrue(why(.agy, b, app, sandboxed: true)?.contains("begun outside a sandbox") == true)
        XCTAssertNil(why(.agy, b, app, sandboxed: false))
        XCTAssertNil(why(.codex, a, app, sandboxed: true))
        XCTAssertTrue(why(.codex, a, home + "/gone", sandboxed: true)?.contains("which is no project folder now") == true)
        XCTAssertNil(why(.codex, a, home + "/gone", sandboxed: false))
        XCTAssertNil(why(.claude, a, nil, sandboxed: true))
        // The person opened the real folders, for all or for this project.
        let real = ["~/.gemini/antigravity-cli", "~/.codex"]
        XCTAssertNil(why(.agy, b, app, sandboxed: true, open: real))
        XCTAssertNil(why(.agy, b, app, sandboxed: true, open: real, profile: app))
        XCTAssertNotNil(why(.agy, b, app, sandboxed: true, open: real, profile: home + "/other"))
        XCTAssertNil(why(.codex, a, home + "/gone", sandboxed: true, open: real))
        XCTAssertTrue(why(.agy, a, app, sandboxed: true, open: real)?.contains("Your extra_rw setting") == true)
    }
}
