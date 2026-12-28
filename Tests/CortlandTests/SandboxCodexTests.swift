import XCTest
@testable import CortlandCore

/// The workspace's own folder for Codex: whose conversations are in it, how those
/// begun there are put in ~/.codex, and what it gets of the settings and the login.
/// What a pane then sees is in SandboxLiveTests.
final class SandboxCodexTests: XCTestCase {
    private var fixture: SandboxFixture!
    private var home: String { fixture.home }
    private var app: String { fixture.workspace }
    private var codex: String { home + "/.codex" }
    private var workspace: SandboxFolders.Workspace { .init(home: home, root: app) }
    private var folder: String { SandboxFolders.folder(workspace) }
    private var own: String { folder + "/codex" }

    override func setUpWithError() throws {
        fixture = try SandboxFixture()
        try fixture.makeFolder(codex)
    }
    override func tearDownWithError() throws { fixture.remove() }

    private func id(_ n: Int) -> String { String(format: "%08x-0000-7000-8000-000000000000", n) }
    private func rollout(_ n: Int) -> String { "sessions/2026/12/0\(n % 9 + 1)/rollout-2026-12-01T10-00-00-\(id(n)).jsonl" }
    private func talk(_ n: Int, _ cwd: String, _ text: String = "hi") -> String {
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id(n))\",\"cwd\":\"\(cwd)\"}}\n{\"text\":\"\(text)\"}\n"
    }
    private func isThere(_ path: String) -> Bool { SandboxSessions.exists(path) }
    private func inode(_ path: String) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int)
    }
    @discardableResult
    private func prepare(_ w: SandboxFolders.Workspace? = nil) throws -> String {
        try XCTUnwrap(SandboxCodex.prepare(w ?? workspace, settings: Sandbox.codexSettings(home)).folder)
    }

    // MARK: - Conversations

    func testOnlyTheWorkspacesConversationsAreLinkedIn() throws {
        for (n, cwd) in [(1, app), (2, app + "/src"), (3, home + "/other"), (4, app + "-old"), (5, home)] {
            try fixture.write(talk(n, cwd), to: codex + "/" + rollout(n))
        }
        try fixture.write("not json\n", to: codex + "/" + rollout(6))
        try fixture.write(talk(9, app), to: codex + "/" + rollout(7))  // says it's another
        XCTAssertEqual(try prepare(), own)
        for n in 1...2 { XCTAssertEqual(try inode(own + "/" + rollout(n)), try inode(codex + "/" + rollout(n)), "\(n)") }
        for n in 3...7 { XCTAssertFalse(isThere(own + "/" + rollout(n)), "\(n)") }
        // Another workspace has its own, and one without a workspace none.
        let other = try prepare(.init(home: home, root: home + "/other"))
        XCTAssertTrue(isThere(other + "/" + rollout(3)))
        XCTAssertFalse(isThere(other + "/" + rollout(1)))
        let none = try prepare(.init(home: home, root: ""))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: none + "/sessions"), [])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: own)[.posixPermissions] as? Int, 0o700)
    }

    func testAConversationBegunInASandboxIsPutInPlace() throws {
        try prepare()
        try fixture.write(talk(1, app), to: own + "/" + rollout(1))
        XCTAssertTrue(SandboxCodex.publish(folder, closing: false))
        XCTAssertEqual(try inode(own + "/" + rollout(1)), try inode(codex + "/" + rollout(1)))
        XCTAssertTrue(SandboxCodex.publish(folder, closing: true))

        // Deleted outside: not put back, nor does it hold on to the folder's own.
        unlink(codex + "/" + rollout(1))
        XCTAssertFalse(SandboxCodex.publish(folder, closing: true))
        XCTAssertFalse(isThere(codex + "/" + rollout(1)))
    }

    func testWhatIsNotTheWorkspacesOwnConversationStays() throws {
        try prepare()
        let secret = home + "/.ssh/id_test"
        try fixture.write(talk(1, home + "/other"), to: own + "/" + rollout(1))
        try fixture.write(talk(9, app), to: own + "/" + rollout(2))
        try fixture.makeFolder((own + "/" + rollout(3) as NSString).deletingLastPathComponent)
        symlink(secret, own + "/" + rollout(3))
        try fixture.write("{\"type\":\"session_meta\"", to: own + "/" + rollout(4))  // being written
        // One of that id is there, under another day, or packed.
        try fixture.write(talk(5, app, "FIRST"), to: codex + "/archived_sessions/rollout-2026-01-01T00-00-00-\(id(5)).jsonl.zst")
        try fixture.write(talk(5, app, "SECOND"), to: own + "/" + rollout(5))
        XCTAssertFalse(SandboxCodex.publish(folder, closing: true))
        for n in 1...5 { XCTAssertFalse(isThere(codex + "/" + rollout(n)), "\(n)") }
    }

    /// A sandbox rewrites the first line of a conversation it has, to have it read
    /// into another project's sandboxes.
    func testWhereAConversationBeganIsAskedOnce() throws {
        try fixture.write(talk(1, app), to: codex + "/" + rollout(1))
        try prepare()
        let file = try XCTUnwrap(FileHandle(forWritingAtPath: own + "/" + rollout(1)))
        try file.write(contentsOf: Data(talk(1, home + "/other").utf8))
        try file.close()
        let other = try prepare(.init(home: home, root: home + "/other"))
        XCTAssertFalse(isThere(other + "/" + rollout(1)))
        try prepare()
        XCTAssertTrue(isThere(own + "/" + rollout(1)))
    }

    /// Codex outside packs an old conversation, and writes a new file when it's resumed.
    func testAnUnpackedConversationTakesTheOldOnesPlace() throws {
        try fixture.write(talk(1, app), to: codex + "/" + rollout(1))
        try fixture.write(talk(2, app), to: codex + "/" + rollout(2))
        try prepare()
        for n in 1...2 { unlink(codex + "/" + rollout(n)) }
        try fixture.write(talk(1, app) + "more\n", to: codex + "/" + rollout(1))
        try fixture.write(talk(2, app, "else"), to: codex + "/" + rollout(2))
        try prepare()
        XCTAssertEqual(fixture.read(own + "/" + rollout(1)), talk(1, app) + "more\n")
        XCTAssertEqual(fixture.read(own + "/" + rollout(2)), talk(2, app), "continued in both: each keeps its own")
    }

    func testAWorkspacesFolderGoesOnceItIsGoneAndAllIsInPlace() throws {
        let gone = home + "/gone"
        try fixture.makeFolder(gone)
        let w = SandboxFolders.Workspace(home: home, root: gone), there = SandboxFolders.folder(w)
        try prepare(w)
        try prepare()
        try fixture.write(talk(1, gone), to: there + "/codex/" + rollout(1))
        try fixture.write(talk(2, home + "/other"), to: there + "/codex/" + rollout(2))
        try FileManager.default.removeItem(atPath: gone)
        SandboxCodex.tidy(home: home, live: [], unusedFor: 60)
        XCTAssertTrue(isThere(there), "used lately")
        XCTAssertTrue(isThere(codex + "/" + rollout(1)), "but what it had is in place")
        SandboxCodex.tidy(home: home, live: [], unusedFor: 0)
        XCTAssertTrue(isThere(there), "one is only here")
        unlink(there + "/codex/" + rollout(2))
        SandboxCodex.tidy(home: home, live: [gone], unusedFor: 0)
        XCTAssertTrue(isThere(there), "a pane runs in it")
        SandboxCodex.tidy(home: home, live: [], unusedFor: 0)
        XCTAssertFalse(isThere(there))
        XCTAssertTrue(isThere(folder), "that workspace is still there")
    }

    // MARK: - Settings

    func testSettingsAreLinkedAndNothingInTheWayStays() throws {
        try fixture.write("rules", to: codex + "/AGENTS.md")
        try fixture.write("notify", to: codex + "/notify.sh")
        try fixture.write("m = 1", to: codex + "/work.config.toml")
        try fixture.makeFolder(codex + "/.tmp/marketplaces")
        try prepare()
        for item in ["AGENTS.md", "notify.sh", "work.config.toml", ".tmp/marketplaces"] {
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: own + "/" + item), codex + "/" + item)
        }
        XCTAssertFalse(isThere(own + "/skills"), "there's none")

        // A sandbox made these before the person did.
        try FileManager.default.removeItem(atPath: own + "/.tmp")
        symlink(home + "/.ssh", own + "/.tmp")
        try fixture.write("MINE", to: own + "/skills/mine/SKILL.md")
        try fixture.makeFolder(codex + "/skills")
        unlink(codex + "/notify.sh")
        try prepare()
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: own + "/skills"), codex + "/skills")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: own + "/.tmp/marketplaces"), codex + "/.tmp/marketplaces")
        XCTAssertFalse(isThere(own + "/notify.sh"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home + "/.ssh"), ["id_test"])
        XCTAssertTrue(try FileManager.default.subpathsOfDirectory(atPath: folder + "/aside").contains { $0.hasSuffix("mine/SKILL.md") }, "kept")
    }

    /// Checked with Codex 0.180.0: it runs a hook only if it's trusted under the path
    /// of the file in CODEX_HOME, and starts no background server.
    func testTheConfigIsForTheFolderItIsIn() throws {
        let hook = "[hooks.state.\"\(codex)/config.toml:stop:0:0\"]\ntrusted_hash = \"x\"\n"
        func config(_ text: String) -> String { SandboxCodex.config(text, home: home, own: "/o w/n") }
        let own = hook.replacingOccurrences(of: codex, with: "/o w/n")
        XCTAssertEqual(config("model = \"m\"\n" + hook), "features.daemon_auto_start = false\nmodel = \"m\"\n" + own)
        XCTAssertEqual(config("a = 1\n[features]\ndaemon_auto_start = true\nhooks = true\n[x]\ndaemon_auto_start = true\n"),
                       "a = 1\n[features]\ndaemon_auto_start = false\nhooks = true\n[x]\ndaemon_auto_start = true\n")
        XCTAssertEqual(config("features.daemon_auto_start = true\nfeatures.x = true\n"), "features.daemon_auto_start = false\nfeatures.x = true\n")
        XCTAssertEqual(config("[features.x]\ny = 1\n"), "features.daemon_auto_start = false\n[features.x]\ny = 1\n")
        XCTAssertEqual(config("features = { x = true }\n"), "features = { x = true }\n", "not broken")
        // Only that: a path in a value stays as it is.
        XCTAssertEqual(config("[features]\n[plugins]\np = \"\(codex)/x\"\n"), "[features]\ndaemon_auto_start = false\n[plugins]\np = \"\(codex)/x\"\n")

        try fixture.write("model = \"m\"\n" + hook, to: codex + "/config.toml")
        try prepare()
        XCTAssertTrue(try XCTUnwrap(fixture.read(self.own + "/config.toml")).contains("[hooks.state.\"\(self.own)/config.toml:stop:0:0\"]"))
        XCTAssertEqual(fixture.read(codex + "/config.toml"), "model = \"m\"\n" + hook)
    }

    // MARK: - Login

    private func token(expiresIn seconds: TimeInterval) -> String {
        let claims = Data("{\"exp\":\(Int(Date().timeIntervalSince1970 + seconds))}".utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return "h.\(claims).s"
    }
    private func login(_ access: String, refresh: String = "REFRESH-SECRET") -> String {
        #"{"auth_mode":"chatgpt","tokens":{"id_token":"i","access_token":"\#(access)","refresh_token":"\#(refresh)"},"last_refresh":"x"}"#
    }

    func testTheLoginIsCopiedInWithoutItsRefreshToken() throws {
        try fixture.write(login("ACCESS-1"), to: codex + "/auth.json")
        try fixture.write(#"{"s":{"token":{"access_token":"MCP","refresh_token":"REFRESH-SECRET"}}}"#, to: codex + "/.credentials.json")
        try prepare()
        func copy(_ name: String = "auth.json") -> String { fixture.read(own + "/" + name) ?? "" }
        XCTAssertTrue(copy().contains("ACCESS-1") && copy().contains(#""refresh_token":"""#), copy())
        XCTAssertEqual(copy(".credentials.json"), #"{"s":{"token":{"access_token":"MCP"}}}"#)
        XCTAssertFalse(copy().contains("SECRET"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: own + "/auth.json")[.posixPermissions] as? Int, 0o600)

        // Renewed outside; half written; signed out; and never written there.
        try fixture.write(login("ACCESS-2"), to: codex + "/auth.json")
        SandboxCodex.syncLogins(home: home)
        XCTAssertTrue(copy().contains("ACCESS-2"))
        try fixture.write("{\"tokens\":", to: codex + "/auth.json")
        SandboxCodex.syncLogins(home: home)
        XCTAssertTrue(copy().contains("ACCESS-2"))
        unlink(codex + "/auth.json")
        SandboxCodex.syncLogins(home: home)
        XCTAssertFalse(isThere(own + "/auth.json"))

        // Signed in in here: it stays in here, until the person has a login.
        try fixture.write(login("INSIDE", refresh: "INSIDE-R"), to: own + "/auth.json")
        SandboxCodex.syncLogins(home: home)
        XCTAssertTrue(copy().contains("INSIDE-R"))
        XCTAssertFalse(isThere(codex + "/auth.json"))
        try fixture.write(#"{"OPENAI_API_KEY":"KEY"}"#, to: codex + "/auth.json")
        SandboxCodex.syncLogins(home: home)
        XCTAssertTrue(copy().contains("KEY") && !copy().contains("INSIDE"))
        unlink(codex + "/auth.json")
        SandboxCodex.syncLogins(home: home)
        XCTAssertFalse(isThere(own + "/auth.json"), "a key that was copied goes too")
    }

    /// A sandbox put a link where the login goes.
    func testTheLoginIsNotWrittenThroughALink() throws {
        try fixture.write(login("ACCESS"), to: codex + "/auth.json")
        try prepare()
        let trap = home + "/trap"
        try fixture.write("TRAP", to: trap)
        unlink(own + "/auth.json")
        symlink(trap, own + "/auth.json")
        SandboxCodex.syncLogins(home: home)
        XCTAssertEqual(fixture.read(trap), "TRAP")
        XCTAssertFalse(SandboxSessions.isLink(own + "/auth.json"))
    }

    func testAnExpiredLoginIsSaid() throws {
        try fixture.write(login(token(expiresIn: -5)), to: codex + "/auth.json")
        let notice = SandboxCodex.prepare(workspace, settings: []).notice
        XCTAssertTrue(notice?.contains("Codex's login has expired") == true)
        try fixture.write(login(token(expiresIn: 500)), to: codex + "/auth.json")
        XCTAssertNil(SandboxCodex.prepare(workspace, settings: []).notice)
    }

    // MARK: - Renewal

    /// A stand-in for Codex's app server, which saves a new login when asked for one.
    private func makeCodex(_ renews: String) throws -> [String: String] {
        let bin = fixture.root + "/bin"
        try fixture.write("""
        #!/bin/sh
        echo "args $* | cwd $(pwd -P) | home $CODEX_HOME | key ${OPENAI_API_KEY:-none} | pane ${CORTLAND_PANE_ID:-none}" >> '\(fixture.root)/ran'
        while IFS= read -r line; do
          case "$line" in
            *'"initialize"'*) echo '{"id":1,"result":{}}' ;;
            *'"account/read"'*'"refreshToken":true'*) \(renews); echo '{"id":2,"result":{}}' ;;
          esac
        done
        """, to: bin + "/codex")
        chmod(bin + "/codex", 0o755)
        return ["PATH": "relative:\(bin):/usr/bin:/bin", "OPENAI_API_KEY": "k", "CORTLAND_PANE_ID": "p"]
    }
    private var runs: Int { (fixture.read(fixture.root + "/ran") ?? "").split(separator: "\n").count }

    func testTheLoginIsRenewedOutsideWhenItIsAboutToExpire() throws {
        var said: [String] = []
        try fixture.write(login("NEW." + "x"), to: fixture.root + "/unused")
        try fixture.write(login(token(expiresIn: 3600)), to: codex + "/auth.json")
        try prepare()
        let next = login(token(expiresIn: 9000), refresh: "NEXT")
        try fixture.write(next, to: fixture.root + "/next")
        let env = try makeCodex("cp '\(fixture.root)/next' \"$CODEX_HOME/auth.json\"")
        CodexRenewal.renewIfDue(home: home, environment: env) { said.append($0) }
        XCTAssertEqual(runs, 0, "it isn't due")

        try fixture.write(login(token(expiresIn: 60)), to: codex + "/auth.json")
        CodexRenewal.renewIfDue(home: home, environment: env) { said.append($0) }
        XCTAssertEqual(runs, 1)
        let ran = try XCTUnwrap(fixture.read(fixture.root + "/ran"))
        XCTAssertTrue(ran.contains("mcp_servers={} app-server | cwd \(SandboxFolders.base(home: home))/codex-renewal | home \(codex) | key none | pane none"), ran)
        XCTAssertEqual(fixture.read(codex + "/auth.json"), next)
        XCTAssertEqual(said.last, "Codex's login was renewed")
        XCTAssertFalse(said.joined().contains("NEXT"))
        // The copy is the new one, still without the refresh token.
        XCTAssertEqual(SandboxCodex.expiry(Data(try XCTUnwrap(fixture.read(own + "/auth.json")).utf8)), SandboxCodex.expiry(Data(next.utf8)))
        XCTAssertFalse(try XCTUnwrap(fixture.read(own + "/auth.json")).contains("NEXT"))
    }

    func testARenewalThatFailsIsTriedAFewTimesOnly() throws {
        try fixture.write(login(token(expiresIn: -60)), to: codex + "/auth.json")
        try prepare()
        let env = try makeCodex(":")
        var limits = CodexRenewal.Limits()
        CodexRenewal.renewIfDue(home: home, environment: env, limits: limits) { _ in }
        CodexRenewal.renewIfDue(home: home, environment: env, limits: limits) { _ in }
        XCTAssertEqual(runs, 1, "not again at once")
        limits.pause = 0
        for _ in 0..<5 { CodexRenewal.renewIfDue(home: home, environment: env, limits: limits) { _ in } }
        XCTAssertEqual(runs, 3)
        // Signed in again: that's another login.
        try fixture.write(login(token(expiresIn: -30), refresh: "OTHER"), to: codex + "/auth.json")
        CodexRenewal.renewIfDue(home: home, environment: env, limits: limits) { _ in }
        XCTAssertEqual(runs, 4)
    }

    func testACodexThatHangsIsStopped() throws {
        try fixture.write(login(token(expiresIn: 60)), to: codex + "/auth.json")
        try prepare()
        let env = try makeCodex("exec sleep 60")
        var limits = CodexRenewal.Limits(), said: [String] = []
        limits.timeout = 1
        let began = Date()
        CodexRenewal.renewIfDue(home: home, environment: env, limits: limits) { said.append($0) }
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
        XCTAssertTrue(said.contains { $0.contains("took too long") }, "\(said)")
    }
}
