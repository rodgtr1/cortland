import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Darwin
import XCTest
@testable import Cortland

/// What a caller in a sandboxed pane may do, without a cortlandd.
final class SandboxCallerTests: XCTestCase {
    private typealias Sandboxed = PaneLaunch.SandboxState
    private var fixture: SandboxFixture!

    override func setUpWithError() throws { fixture = try SandboxFixture() }
    override func tearDown() { fixture.remove() }

    private func state(_ root: String, network: Bool = true, protected: Bool = true) -> Sandboxed {
        Sandboxed(root: root, allowNetwork: network, gitConfigProtected: protected)
    }

    func testWhoIsRestricted() {
        func standing(_ inPane: Bool?, sandboxed: Bool, selfSandboxed: Bool = false) -> SandboxCaller.Standing {
            SandboxCaller.standing(inPane: inPane, selfSandboxed: selfSandboxed) { sandboxed }
        }
        XCTAssertEqual(standing(true, sandboxed: true), .restricted)
        XCTAssertEqual(standing(false, sandboxed: true), .unrestricted, "Claude Code's own sandbox, in an ordinary pane")
        XCTAssertEqual(standing(false, sandboxed: false), .unrestricted)
        XCTAssertEqual(standing(nil, sandboxed: true), .refused)
        XCTAssertEqual(standing(nil, sandboxed: false), .unrestricted)
        XCTAssertEqual(standing(nil, sandboxed: true, selfSandboxed: true), .unrestricted, "everything looks sandboxed there")
        XCTAssertEqual(standing(true, sandboxed: true, selfSandboxed: true), .restricted)
        XCTAssertTrue(SandboxCaller.isSandboxed(pid: 0), "unknown")
        XCTAssertFalse(SandboxCaller.isSandboxed(pid: 1))
    }

    func testMayDrive() throws {
        let (work, sub, other) = (fixture.workspace, fixture.workspace + "/sub", fixture.workspace + "2")
        XCTAssertFalse(SandboxCaller.mayDrive(state(work), nil), "not sandboxed")
        XCTAssertTrue(SandboxCaller.mayDrive(state(work), state(work)))
        XCTAssertTrue(SandboxCaller.mayDrive(state(work), state(sub)))
        XCTAssertFalse(SandboxCaller.mayDrive(state(sub), state(work)))
        XCTAssertFalse(SandboxCaller.mayDrive(state(work), state(other)), "whole folder names")
        XCTAssertFalse(SandboxCaller.mayDrive(state(work, network: false), state(work)), "offline drives only offline")
        XCTAssertTrue(SandboxCaller.mayDrive(state(work), state(work, network: false)))
        XCTAssertTrue(SandboxCaller.mayDrive(state(work), state("")))
        XCTAssertFalse(SandboxCaller.mayDrive(state(""), state(work)))
    }

    func testHostsLimitWhomItDrivesAndOpens() {
        let work = fixture.workspace
        func limited(_ hosts: [String]?, network: Bool = true) -> Sandboxed {
            Sandboxed(root: work, allowNetwork: network, hosts: hosts, gitConfigProtected: true)
        }
        let mine = limited(["*.a.test", "b.test"])
        XCTAssertTrue(SandboxCaller.mayDrive(mine, mine))
        XCTAssertTrue(SandboxCaller.mayDrive(mine, limited(["x.a.test"])))
        XCTAssertTrue(SandboxCaller.mayDrive(mine, limited([])))
        XCTAssertTrue(SandboxCaller.mayDrive(mine, limited(nil, network: false)))
        XCTAssertFalse(SandboxCaller.mayDrive(mine, limited(nil)), "the whole network")
        XCTAssertFalse(SandboxCaller.mayDrive(mine, limited(["b.test", "c.test"])))
        XCTAssertFalse(SandboxCaller.mayDrive(mine, limited(["b.test:22"])))
        XCTAssertTrue(SandboxCaller.mayDrive(limited(nil), mine))
        XCTAssertFalse(SandboxCaller.mayDrive(limited(nil, network: false), mine))
        XCTAssertEqual(SandboxCaller.sandbox(splitting: limited(nil), for: mine).hosts, mine.hosts)
        XCTAssertEqual(SandboxCaller.sandbox(worktree: work, for: mine).hosts, mine.hosts)
        XCTAssertNil(limited(["a.test"], network: false).hosts, "offline")
    }

    func testFoldersStayInTheWorkspace() throws {
        let (work, home) = (fixture.workspace, fixture.home)
        try fixture.makeFolder(work + "/sub")
        try fixture.makeFolder(home + "/out")
        try FileManager.default.createSymbolicLink(atPath: work + "/link", withDestinationPath: home + "/out")
        func folder(_ requested: String?, fallback: String = "/", _ caller: Sandboxed? = nil) -> String? {
            try? SandboxCaller.directory(for: caller ?? state(work), requested: requested, fallback: fallback, home: home).get()
        }
        XCTAssertEqual(folder(work + "/sub"), work + "/sub")
        XCTAssertNil(folder(work + "/link"))
        XCTAssertNil(folder(work + "/../out"))
        XCTAssertEqual(folder(nil, fallback: work + "/sub"), work + "/sub")
        XCTAssertEqual(folder(nil, fallback: work + "/link"), work)
        XCTAssertEqual(folder(nil, fallback: work, state("")), home)
        XCTAssertNil(folder(work, state("")))
    }

    func testDiffsOnlyOfItsOwnFiles() throws {
        let (work, home) = (fixture.workspace, fixture.home)
        let pane = UUID().uuidString
        try fixture.makeFolder(work + "/sub")
        try fixture.makeFolder(home + "/out/deep")
        try FileManager.default.createSymbolicLink(atPath: work + "/link", withDestinationPath: home + "/out/deep")
        func may(_ path: String, own: Bool = true) -> Bool {
            SandboxCaller.mayShow(path, from: state(work), paneID: pane, ownPane: own)
        }
        XCTAssertTrue(may(work + "/new.txt"))
        XCTAssertTrue(may(work + "/sub/../new.txt"))
        XCTAssertFalse(may(home + "/.ssh/config"))
        XCTAssertFalse(may(work + "/link/x"), "through a link")
        XCTAssertFalse(may(work + "/link/../x"), "out of the link's folder, whatever it reads like")
        XCTAssertFalse(may(work + "/../out/x"))
        let proof = try XCTUnwrap(ProofFolder.path(paneID: pane))
        XCTAssertTrue(may(proof + "/shot.json"))
        XCTAssertFalse(may(proof + "/shot.json", own: false))
        XCTAssertFalse(may(proof), "the folder itself")
    }

    func testANewPaneNeverExceedsItsCallersSandbox() throws {
        try fixture.makeRepository()
        try fixture.makeFolder(fixture.workspace + "/nested/.git")
        func plan(within: Sandboxed, network: Bool? = nil) -> Sandboxed? {
            PaneLaunch.build(PaneLaunch.Request(
                paneID: UUID().uuidString, shell: "/bin/zsh", startDirectory: fixture.workspace + "/nested",
                homeDirectory: fixture.home, baseEnvironment: [], socketPath: fixture.controlSocket, approvalMode: .ask,
                approvalModeFilePath: fixture.home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), allowNetwork: network, daemonSocketPath: fixture.daemonSocket, within: within)
            )).sandbox?.withoutRules
        }
        XCTAssertEqual(plan(within: state(fixture.workspace)), state(fixture.workspace), "not the nested repository")
        XCTAssertEqual(plan(within: state(fixture.workspace, network: false), network: true)?.allowNetwork, false)
        XCTAssertEqual(plan(within: state(fixture.workspace, protected: false))?.gitConfigProtected, false,
                       "a repository the sandbox made for itself")
        XCTAssertEqual(plan(within: state(""))?.workspace, nil)
    }

    /// The folder was checked when the pane was asked for; its caller may have
    /// changed it since.
    func testItsFolderIsCheckedAgainAsItStarts() throws {
        let work = fixture.workspace
        for folder in ["/sub", "/gone", "/swapped"] { try fixture.makeFolder(work + folder) }
        try fixture.makeFolder(fixture.home + "/out")
        func plan(_ folder: String, within root: String) -> PaneLaunch.Plan {
            PaneLaunch.build(PaneLaunch.Request(
                paneID: UUID().uuidString, shell: "/bin/zsh", startDirectory: folder, homeDirectory: fixture.home,
                baseEnvironment: [], socketPath: fixture.controlSocket, approvalMode: .ask,
                approvalModeFilePath: fixture.home + "/approval-mode",
                sandbox: .init(config: SandboxConfig(), daemonSocketPath: fixture.daemonSocket, within: state(root))
            ))
        }
        XCTAssertEqual(plan(work + "/sub", within: work).workingDirectory, work + "/sub")
        XCTAssertEqual(plan(work, within: work + "/sub").workingDirectory, work + "/sub", "above its workspace")
        try FileManager.default.removeItem(atPath: work + "/gone")
        XCTAssertEqual(plan(work + "/gone", within: work).workingDirectory, work)
        try FileManager.default.removeItem(atPath: work + "/swapped")
        try FileManager.default.createSymbolicLink(atPath: work + "/swapped", withDestinationPath: fixture.home + "/out")
        XCTAssertEqual(plan(work + "/swapped", within: work).workingDirectory, work)

        // The workspace itself, which a pane in the folder above could swap.
        let swapped = plan(work + "/swapped", within: work + "/swapped")
        XCTAssertEqual(swapped.sandbox?.workspace, nil, "never what the link points to")
        XCTAssertEqual(swapped.workingDirectory, fixture.home)
    }

    func testTheRepositoryOfASandboxedPane() throws {
        XCTAssertThrowsError(try Queue.sandboxedRoot(fixture.workspace).get(), "no repository")
        try fixture.makeRepository()
        XCTAssertEqual(try Queue.sandboxedRoot(fixture.workspace).get(), fixture.workspace)
        let linked = try fixture.makeWorktree()
        XCTAssertEqual(try Queue.sandboxedRoot(linked).get(), fixture.workspace)

        // One that says it's a worktree of a repository that doesn't know it.
        let forged = fixture.home + "/forged"
        try fixture.makeFolder(forged)
        try fixture.write(try XCTUnwrap(fixture.read(linked + "/.git")), to: forged + "/.git")
        XCTAssertThrowsError(try Queue.sandboxedRoot(forged).get())
        // And a link in its own workspace.
        let pointed = fixture.home + "/pointed"
        try fixture.makeFolder(pointed)
        try FileManager.default.createSymbolicLink(atPath: pointed + "/.git", withDestinationPath: fixture.workspace + "/.git")
        XCTAssertThrowsError(try Queue.sandboxedRoot(pointed).get())
    }

    func testAWorktreeOnlyWhereCortlandMakesIt() {
        XCTAssertEqual(SandboxCaller.sandbox(worktree: "/tmp", for: state(fixture.workspace)), state("/private/tmp"), "no link")
        let expected = WorktreeCore.worktreePath(forBranch: "b", repoRoot: fixture.workspace)
        XCTAssertNil(SandboxCaller.worktreeRefusal(branch: "b", path: expected, repository: fixture.workspace))
        XCTAssertNotNil(SandboxCaller.worktreeRefusal(branch: "b", path: fixture.home, repository: fixture.workspace))
        XCTAssertThrowsError(try SandboxCaller.worktreeRepository(for: state(fixture.workspace, protected: false)).get())
        XCTAssertThrowsError(try SandboxCaller.worktreeRepository(beside: state("")).get())
    }

    func testAnOfflineSubscriberHearsOnlyItsPanes() {
        var event = CortlandEvent(type: "agent_state")
        event.paneID = "a"
        XCTAssertTrue(EventFilter(panes: ["a"]).matches(event))
        XCTAssertFalse(EventFilter(panes: ["b"]).matches(event))
        XCTAssertFalse(EventFilter(panes: ["a"]).matches(CortlandEvent(type: "diff")), "no pane: not its business")
    }
}

/// A real cortlandd whose panes are only recorded as sandboxed, so these run
/// inside a sandbox too. Each pane sends the requests it's given from its own
/// process, which is how cortlandd knows who asks.
final class SandboxedCallerDaemonTests: XCTestCase {
    private static let relay = #"""
import json, os, socket, sys, time
folder, path = sys.argv[1], sys.argv[2]
while True:
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".req"): continue
        with open(os.path.join(folder, name), "rb") as f: line = f.read()
        os.unlink(os.path.join(folder, name))
        s = socket.socket(socket.AF_UNIX)
        s.connect(path)
        s.sendall(line + b"\n")
        reply = b""
        lines = 0
        s.settimeout(3)
        try:
            while True:
                chunk = s.recv(65536)
                if not chunk: break
                reply += chunk
                if b'"action":"events"' not in line and reply.endswith(b"\n"): break
        except socket.timeout: pass
        s.close()
        out = os.path.join(folder, name[:-4])
        with open(out + ".tmp", "wb") as f: f.write(reply)
        os.rename(out + ".tmp", out + ".rep")
    time.sleep(0.02)
"""#
    private var fixture: SandboxFixture!
    private var processes: [Process] = []
    private var client: DaemonTestClient!
    private var next = 0

    private var boxed = "", mate = "", offline = "", elsewhere = "", plain = ""

    override func setUpWithError() throws {
        fixture = try SandboxFixture(in: "/tmp")
        try fixture.makeRepository()
        try fixture.makeFolder(fixture.home + "/other")
        try fixture.write(Self.relay, to: fixture.root + "/relay.py")
        try fixture.write("[approval]\nmode = \"ask\"\n[queue]\nenabled = true\n", to: fixture.root + "/c.toml")
        try startDaemon("old")
        client = try connect()
        plain = try pane(sandboxRoot: nil)
        boxed = try pane(sandboxRoot: fixture.workspace)
        mate = try pane(sandboxRoot: fixture.workspace)
        offline = try pane(sandboxRoot: fixture.workspace, network: false)
        elsewhere = try pane(sandboxRoot: fixture.home + "/other")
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
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd")
        process.arguments = ["--socket", fixture.daemonSocket, "--control-socket", fixture.controlSocket,
                             "--config", fixture.root + "/c.toml"] + (takeover ? ["--takeover"] : [])
        process.environment = ["HOME": fixture.home, "PATH": "/usr/bin:/bin", "CORTLAND_DAEMON_BUILD_ID": build]
        process.currentDirectoryURL = URL(fileURLWithPath: fixture.root)
        process.standardError = FileHandle.nullDevice
        try process.run()
        processes.append(process)
        try waitUntil("build \(build) answers") {
            guard let client = try? self.connect(expecting: build) else { return false }
            client.close()
            return DaemonSocket.isControlSocketAlive(self.fixture.controlSocket)
        }
    }

    private func connect(expecting build: String? = nil) throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(fixture.daemonSocket))
        try client.send(.hello(version: DaemonProtocol.protocolVersion))
        guard case .helloAck(let ack) = try client.next(), build == nil || ack.text == build else {
            client.close()
            throw DaemonTestError("another build")
        }
        return client
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(20_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    private func pane(sandboxRoot: String?, network: Bool = true, hosts: [String]? = nil) throws -> String {
        let id = UUID().uuidString.lowercased()
        try fixture.makeFolder(fixture.root + "/" + id)
        var meta: [String: JSONValue] = ["paneId": .string(id)]
        if let sandboxRoot {
            meta.merge(["sandbox": .bool(true), "sandboxRoot": .string(sandboxRoot), "sandboxAllowNetwork": .bool(network),
                        "sandboxGitConfigProtected": .bool(true),
                        "sandboxRules": .array([(sandboxRoot, "rw"), (sandboxRoot + "/.git/config", "ro")].map {
                            .object(["path": .string($0.0), "mode": .string($0.1)])
                        })]) { $1 }
            if let hosts {
                meta["sandboxHosts"] = .array(hosts.map(JSONValue.string))
                meta["sandboxProxyName"] = .string(Sandbox.ProxyAccess.newName())
            }
        }
        try client.send(.spawn(SpawnRequest(
            sessionId: id, program: "/usr/bin/python3",
            args: [fixture.root + "/relay.py", fixture.root + "/" + id, fixture.controlSocket],
            cwd: sandboxRoot ?? fixture.workspace, env: ["PATH=/usr/bin:/bin"], replaceEnv: true, cols: 80, rows: 24, meta: meta
        )))
        _ = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        return id
    }

    /// The reply to `request`, sent from `pane`'s own process.
    private func ask(_ pane: String, _ request: [String: Any]) throws -> [String: Any] {
        let text = try askRaw(pane, request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], text)
    }

    private func askRaw(_ pane: String, _ request: [String: Any]) throws -> String {
        next += 1
        let file = fixture.root + "/\(pane)/\(String(format: "%04d", next))"
        let line = try JSONSerialization.data(withJSONObject: request, options: .withoutEscapingSlashes)
        try line.write(to: URL(fileURLWithPath: file + ".tmp"))
        rename(file + ".tmp", file + ".req")
        try waitUntil("\(request) is answered") { FileManager.default.fileExists(atPath: file + ".rep") }
        return fixture.read(file + ".rep") ?? ""
    }

    private func error(_ pane: String, _ request: [String: Any]) throws -> String {
        let reply = try ask(pane, request)
        return reply["ok"] as? Bool == true ? "" : reply["error"] as? String ?? "?"
    }

    private func listed(_ pane: String) throws -> Set<String> {
        let result = try ask(pane, ["action": "pane_list"])["result"] as? [String: Any]
        return Set((result?["panes"] as? [[String: Any]] ?? []).compactMap { $0["pane_id"] as? String })
    }

    private func assertRestricted(line: UInt = #line) throws {
        XCTAssertEqual(try error(boxed, ["action": "pane_send_text", "pane_id": plain, "text": "x"]), SandboxCaller.paneRefusal, line: line)
        XCTAssertEqual(try error(boxed, ["action": "approval_resolve", "id": 1, "accepted": true]),
                       SandboxCaller.refusal("approval_resolve"), line: line)
        XCTAssertEqual(try listed(boxed), [boxed, mate, offline], line: line)
        XCTAssertEqual(try listed(plain), [plain, boxed, mate, offline, elsewhere], line: line)
    }

    func testASandboxedCallerIsRestricted() throws {
        try assertRestricted()
        for action in SandboxCaller.refusedActions {
            XCTAssertEqual(try error(boxed, ["action": action]), SandboxCaller.refusal(action))
        }
        XCTAssertEqual(try error(boxed, ["action": "verify_run", "pane_id": plain]), SandboxCaller.paneRefusal)
        XCTAssertEqual(try error(boxed, ["action": "verify_run", "wait": true]), "No window attached", "its own go to the window that runs them")
        XCTAssertEqual(try error(plain, ["action": "approval_list"]), "", "an ordinary pane isn't")
    }

    /// Extensions are gone, and their commands with them: unknown to any pane.
    func testExtensionCommandsAreUnknown() throws {
        for action in ["validate", "install", "update"].map({ "extension_" + $0 }) {
            for pane in [plain, boxed] {
                XCTAssertEqual(try error(pane, ["action": action, "path": "/tmp", "url": "https://example.invalid/x", "id": "x"]),
                               "Unknown command: \(action)")
            }
        }
        let ctl = Process(), err = Pipe()
        ctl.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortland-ctl")
        ctl.arguments = ["extension", "install", "x"]
        ctl.environment = ["CORTLAND_SOCKET_PATH": fixture.controlSocket, "HOME": fixture.home, "PATH": "/usr/bin:/bin"]
        ctl.standardError = err
        try ctl.run()
        let said = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ctl.waitUntilExit()
        XCTAssertEqual(ctl.terminationStatus, 1)
        XCTAssertTrue(said.contains("Unknown command: extension"), said)
    }

    func testItStaysRestrictedAfterATakeover() throws {
        try assertRestricted()
        client.close()
        try startDaemon("new", takeover: true)
        try waitUntil("the old cortlandd exits") { !self.processes[0].isRunning }
        client = try connect()
        try assertRestricted()
    }

    func testItDrivesOnlyPanesConfinedAsTightly() throws {
        for action in ["pane_send_text", "pane_run", "pane_send_key", "pane_read", "pane_rename", "pane_close", "pane_focus",
                       "wait_output", "wait_children", "agent_status", "reset_telemetry", "pane_split"] {
            for target in [plain, elsewhere] {
                XCTAssertEqual(try error(boxed, ["action": action, "pane_id": target, "text": "x", "key": "enter", "name": "n",
                                                 "match": "x", "status": "busy", "direction": "right"]),
                               SandboxCaller.paneRefusal, action)
            }
        }
        XCTAssertEqual(try error(boxed, ["action": "pane_send_text", "pane_id": mate, "text": "x"]), "")
        XCTAssertEqual(try error(offline, ["action": "pane_send_text", "pane_id": mate, "text": "x"]), SandboxCaller.paneRefusal)
        XCTAssertEqual(try error(plain, ["action": "pane_rename", "pane_id": plain, "name": "secret"]), "")
        XCTAssertFalse(try error(boxed, ["action": "pane_run", "pane_id": "secret", "text": "x"]).isEmpty, "nor by name")
        XCTAssertEqual(try error(boxed, ["action": "pane_rename", "pane_id": boxed, "name": "mine"]), "")
        XCTAssertEqual(try error(boxed, ["action": "pane_message", "pane_id": plain, "text": "x"]), SandboxCaller.paneRefusal)

        let current = try ask(boxed, ["action": "pane_current"])["result"] as? [String: Any]
        XCTAssertEqual((current?["pane"] as? [String: Any])?["pane_id"] as? String, boxed, "itself, not the focused pane")
    }

    /// Its hooks say what it does, and only it: not for a pane it may drive.
    func testOnlyItsOwnHooksSayWhatItDoes() throws {
        func say(_ caller: String, _ target: String, _ more: [String: Any] = [:]) throws -> String {
            let request: [String: Any] = ["action": "agent_status", "pane_id": target, "status": "busy", "protocol_version": 2]
            return try error(caller, request.merging(more) { $1 })
        }
        let activity: [String: Any] = ["activity": ["event": "start", "kind": "tests"]]
        for more in [activity, activity.merging(["activity_only": true]) { $1 }] {
            XCTAssertEqual(try say(boxed, boxed, more), "")
            XCTAssertEqual(try say(boxed, mate, more), SandboxCaller.paneRefusal)
            XCTAssertEqual(try say(boxed, plain, more), SandboxCaller.paneRefusal)
        }
        XCTAssertEqual(try say(boxed, mate), "", "its state is, as before")
    }

    func testASplitTakesTheWorkspaceOfThePaneItSplits() throws {
        let sub = fixture.workspace + "/sub"
        try fixture.makeFolder(sub)
        let inner = try pane(sandboxRoot: sub)
        // In a sandbox the new pane's program may not start, but its session says how it would.
        func split(_ source: String, _ more: [String: Any] = [:]) throws -> [String: Any] {
            let request: [String: Any] = ["action": "pane_split", "pane_id": source, "direction": "right"]
            let reply = try ask(boxed, request.merging(more) { $1 })
            return try XCTUnwrap((reply["result"] as? [String: Any])?["pane"] as? [String: Any], "\(reply)")
        }
        XCTAssertEqual(try split(inner)["sandbox_root"] as? String, sub)
        XCTAssertEqual(try split(inner, ["cwd": fixture.workspace])["sandbox_root"] as? String, sub, "whatever folder it asks for")
        XCTAssertEqual(try split(boxed, ["cwd": sub])["sandbox_root"] as? String, fixture.workspace)
        XCTAssertEqual(try error(inner, ["action": "pane_split", "pane_id": boxed, "direction": "right"]), SandboxCaller.paneRefusal)
    }

    func testDiffsAndFolders() throws {
        func show(_ path: String, pane: String?) throws -> String {
            var request: [String: Any] = ["action": "show_diff", "path": path, "old": "", "new": ""]
            request["pane_id"] = pane
            return try error(boxed, request)
        }
        XCTAssertTrue(try show(fixture.home + "/.ssh/id_test", pane: boxed).contains("only to files in its own workspace"))
        XCTAssertEqual(try show(fixture.workspace + "/a", pane: nil), SandboxCaller.paneRefusal)
        XCTAssertEqual(try show(fixture.workspace + "/a", pane: plain), SandboxCaller.paneRefusal)
        XCTAssertEqual(try show(fixture.workspace + "/a", pane: boxed), "No window attached", "allowed as far as the window")
        XCTAssertTrue(try error(boxed, ["action": "new_tab", "cwd": fixture.home]).contains("only inside its own workspace"))
        XCTAssertTrue(try error(boxed, ["action": "pane_split", "pane_id": boxed, "direction": "right", "cwd": fixture.home])
            .contains("only inside its own workspace"))
    }

    /// Links by who asks, and as far as the window.
    func testLinksGoWhereThePaneMay() throws {
        func open(_ pane: String, _ link: String) throws -> String { try error(pane, ["action": "open_url", "url": link]) }
        let limited = try pane(sandboxRoot: fixture.workspace, hosts: ["example.com"])
        for pane in [plain, boxed, limited] { XCTAssertEqual(try open(pane, "https://example.com/"), WebLink.noWindow) }
        XCTAssertEqual(try open(offline, "https://example.com/"), "Not allowed from an offline pane: open_url")
        for (link, named) in [("https://other.test/", "other.test:443"), ("https://example.com:8443/", "example.com:8443")] {
            let refusal = try open(limited, link)
            XCTAssertTrue(refusal.contains("\(named) isn't one"), refusal)
        }
        XCTAssertEqual(try open(boxed, "file:///etc/hosts"), WebLink.refusal)
        XCTAssertEqual(try error(plain, ["action": "open_url"]), "Invalid arguments for command: open_url")
    }

    /// cortlandd hands a new tab's command line to the window as it came.
    @MainActor
    func testANewTabsCommandLineReachesTheWindow() throws {
        let window = DaemonControlClient()
        let launcher = DaemonLauncher(socketPath: fixture.daemonSocket, binaryPath: "/usr/bin/false")
        XCTAssertTrue(window.attach(launcher: launcher, controlSocketPath: fixture.controlSocket, timeout: 2))
        defer { window.detach() }
        var asked: [ForwardRequestMessage] = []
        window.onForwardRequest = { [weak window] in
            asked.append($0)
            window?.sendForwardResponse(reqId: $0.reqId, response: ["ok": .bool(true)])
        }
        let exec = "exec 'claude' '" + String(repeating: #"it'\''s "this"\#n\#n"#, count: 400) + "'"
        /// Off the main thread, where the window answers.
        func open(_ pane: String, in folder: String) -> String {
            let answered = expectation(description: "answered")
            nonisolated(unsafe) var reply = "?"
            nonisolated(unsafe) let test = self
            DispatchQueue.global().async {
                reply = (try? test.error(pane, ["action": "new_tab", "cwd": folder, "exec": exec])) ?? "no answer"
                answered.fulfill()
            }
            wait(for: [answered], timeout: 20)
            return reply
        }
        for pane in [plain, boxed] {
            XCTAssertEqual(open(pane, in: fixture.workspace), "")
            XCTAssertEqual(asked.last?.request["exec"]?.stringValue, exec)
            XCTAssertEqual(asked.last?.restricted, pane == boxed)
        }
        XCTAssertTrue(open(boxed, in: fixture.home).contains("only inside its own workspace"))
        XCTAssertEqual(asked.count, 2)
    }

    func testEventsAreOnlyOfItsPanes() throws {
        for pane in [plain, boxed] {
            XCTAssertEqual(try error(pane, ["action": "agent_status", "pane_id": pane, "status": "busy", "protocol_version": 2]), "")
        }
        let heard = try askRaw(boxed, ["action": "events"])
        XCTAssertTrue(heard.contains("hello") && heard.contains(boxed), heard)
        XCTAssertFalse(heard.contains(plain), heard)
        XCTAssertTrue(try askRaw(plain, ["action": "events"]).contains(boxed))
    }

    func testOnlyItsOwnTasks() throws {
        func start(_ pane: String) throws -> String {
            let reply = try ask(pane, ["action": "task_new", "text": "do it"])
            let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
            XCTAssertTrue((result["file"] as? String ?? "").contains("/home/work/.cortland/tasks/"))
            return try XCTUnwrap(result["task"] as? String)
        }
        let (theirs, own) = (try start(plain), try start(boxed))
        for action in ["task_status", "task_note", "task_done"] {
            XCTAssertEqual(try error(boxed, ["action": action, "task": theirs, "text": "x"]), "No task \(theirs)", action)
        }
        XCTAssertEqual(try error(boxed, ["action": "task_status", "task": own]), "")
        XCTAssertEqual(try error(plain, ["action": "task_status", "task": own]), "")
        XCTAssertEqual(try error(boxed, ["action": "task_note", "task": own, "text": "x"]), "")
        XCTAssertEqual(try error(boxed, ["action": "task_proof", "proof": ["summary": "s", "parts": [
            ["asked": "a", "kind": "command", "run": "touch \(fixture.home)/escaped"]]]]), SandboxCaller.proofRefusal)
    }

    /// Panes in its workspace are its to see, but not the tasks they're on.
    func testAPanesTaskIsKnownOnlyToThoseOnIt() throws {
        let helper = try pane(sandboxRoot: fixture.workspace)
        let task = TaskBoard.Task(
            id: "tk3f9", title: "Rename", request: "Rename it", leadPane: try XCTUnwrap(UUID(uuidString: mate)),
            file: fixture.workspace + "/.cortland/tasks/tk3f9.md", created: Date(),
            workers: [.init(id: "tk3f9.1", paneID: UUID(uuidString: helper), role: "impl", part: "it", doneWhen: "done",
                            command: "claude", status: "working")],
            nextWorker: 2)
        // Moved into place whole: cortlandd reads a tasks folder once, and may
        // still be looking for them after it answers the last spawn.
        try fixture.makeFolder(fixture.root + "/ready/tasks")
        try fixture.write(TaskBoard.render(task), to: fixture.root + "/ready/tasks/tk3f9.md")
        XCTAssertEqual(rename(fixture.root + "/ready", fixture.workspace + "/.cortland"), 0)
        _ = try pane(sandboxRoot: fixture.workspace)  // cortlandd reads the task files as a pane starts

        let fields = ["task", "worker", "role", "task_status", "leads"]
        func details(_ caller: String, _ target: String) throws -> [[String: String]] {
            let list = try ask(caller, ["action": "pane_list"])["result"] as? [String: Any]
            let current = try ask(caller, ["action": "pane_current", "pane_id": target])["result"] as? [String: Any]
            let listed = (list?["panes"] as? [[String: Any]])?.first { $0["pane_id"] as? String == target }
            return try [listed, current?["pane"] as? [String: Any]].map { info in
                try XCTUnwrap(info, "still listed").filter { fields.contains($0.key) }.compactMapValues { $0 as? String }
            }
        }
        let lead = ["leads": "tk3f9"]
        let worker = ["task": "tk3f9", "worker": "tk3f9.1", "role": "impl", "task_status": "working"]
        try waitUntil("the task is read") { try details(self.plain, helper) == [worker, worker] }
        for caller in [mate, helper, plain] {
            XCTAssertEqual(try details(caller, mate), [lead, lead])
            XCTAssertEqual(try details(caller, helper), [worker, worker])
            XCTAssertEqual(try error(caller, ["action": "pane_current", "pane_id": "tk3f9.1"]), "")
        }
        XCTAssertEqual(try details(boxed, mate), [[:], [:]])
        XCTAssertEqual(try details(boxed, helper), [[:], [:]])
        XCTAssertNotEqual(try error(boxed, ["action": "pane_current", "pane_id": "tk3f9.1"]), "")
        XCTAssertNotEqual(try error(boxed, ["action": "pane_send_text", "pane_id": "tk3f9.1", "text": "x"]), "")
        let renamed = try ask(boxed, ["action": "pane_rename", "pane_id": mate, "name": "m"])["result"] as? [String: Any]
        XCTAssertNil(try XCTUnwrap(renamed?["pane"] as? [String: Any])["leads"])
        // The workers' news is their lead's.
        XCTAssertEqual(try error(boxed, ["action": "wait_children", "pane_id": mate, "timeout_ms": 1]), SandboxCaller.childrenRefusal)
        XCTAssertEqual(try error(mate, ["action": "wait_children", "pane_id": mate, "timeout_ms": 1]), "")

        // With a task of its own as well.
        let own = try XCTUnwrap((try ask(boxed, ["action": "task_new", "text": "do it"])["result"] as? [String: Any])?["task"] as? String)
        XCTAssertEqual(try details(boxed, boxed), [["leads": own], ["leads": own]])
        XCTAssertEqual(try details(mate, boxed), [[:], [:]])
        XCTAssertEqual(try details(boxed, mate), [[:], [:]])
    }

    /// Gives cortlandd `task`, as a window that had it would, then leaves.
    private func adopt(_ task: TaskBoard.Task, lead: String) throws {
        let window = try connect()
        defer { window.close() }
        let parents = task.workers.compactMap(\.paneID).map { ($0.uuidString.lowercased(), lead) }
        try window.send(.windowAttach(WindowAttachRequest(
            initialTasks: [JSONDecoder().decode(JSONValue.self, from: XCTUnwrap(TaskBoard.encodeJSON(task)))],
            initialParentOf: Dictionary(uniqueKeysWithValues: parents)
        )))
        _ = try window.next { if case .windowAttachAck(let ack) = $0 { return ack } else { return nil } }
    }

    private func worker(_ id: String, _ pane: String, role: String) -> TaskBoard.Worker {
        .init(id: id, paneID: UUID(uuidString: pane), role: role, part: "it", doneWhen: "", command: "claude", status: "waiting on lead")
    }

    /// Idle, so by its state alone it could be the person's shell.
    func testAnIdleSandboxedPaneIsntThePersonToTheQueue() throws {
        let (blocked, reviewer) = (try pane(sandboxRoot: fixture.workspace), try pane(sandboxRoot: fixture.workspace))
        var item = QueueItem()
        (item.id, item.title, item.state, item.reason) = ("qaaaa", "t", .blocked, "Which one?")
        (item.task, item.workerId) = ("tqqqq", "tqqqq.1")
        let folder = Queue.queueDir(fixture.workspace)
        try fixture.makeFolder(folder)
        try Queue.saveItem(folder, item).get()
        var task = TaskBoard.Task(
            id: "tqqqq", title: "Queue", request: "r", leadPane: UUID(), file: fixture.workspace + "/.cortland/tasks/tqqqq.md",
            created: Date(), workers: [worker("tqqqq.1", blocked, role: "qaaaa"), worker("tqqqq.2", reviewer, role: "reviewer")], nextWorker: 3)
        (task.queueItem, task.queueRoot) = ("qaaaa", fixture.workspace)
        try adopt(task, lead: TaskBoard.queueLeadPrefix + fixture.workspace)

        let before = fixture.read(Queue.itemPath(folder, "qaaaa"))
        XCTAssertEqual(try error(boxed, ["action": "pane_message", "pane_id": blocked, "text": "The first"]), "")
        XCTAssertEqual(fixture.read(Queue.itemPath(folder, "qaaaa")), before, "not an answer")
        for (action, more) in [("pane_send_text", ["text": "x"]), ("pane_run", ["text": "x"]), ("pane_send_key", ["key": "enter"]),
                               ("pane_message", ["text": "x"])] {
            let request = ["action": action, "pane_id": reviewer].merging(more) { $1 }
            XCTAssertTrue(try error(boxed, request).contains("into a queue reviewer's pane"), action)
            XCTAssertEqual(try error(plain, request), "", action)
        }
        // Not that it's the queue's, either.
        let back: [String: Any] = ["action": "task_send_back", "text": "x"]
        for target in [blocked, mate] {
            XCTAssertEqual(try error(boxed, back.merging(["pane_id": target]) { $1 }), "That pane isn't a task's worker")
        }
        XCTAssertTrue(try error(plain, back.merging(["pane_id": blocked]) { $1 }).contains("The queue sends back its own items"))

        XCTAssertEqual(try error(plain, ["action": "pane_message", "pane_id": blocked, "text": "The first"]), "")
        XCTAssertEqual(try Queue.loadItem(folder, "qaaaa").get().state, .running, "the person's is one")
    }

    func testALeadEndsOnlyWorkersItMayDrive() throws {
        try fixture.makeFolder(fixture.home + "/sibling")
        let far = try pane(sandboxRoot: fixture.home + "/sibling")
        let (near, last) = (try pane(sandboxRoot: fixture.workspace), try pane(sandboxRoot: fixture.workspace))
        try adopt(TaskBoard.Task(
            id: "tk3f9", title: "Rename", request: "r", leadPane: try XCTUnwrap(UUID(uuidString: boxed)),
            file: fixture.workspace + "/.cortland/tasks/tk3f9.md", created: Date(),
            workers: [worker("tk3f9.1", far, role: "far"), worker("tk3f9.2", near, role: "near"), worker("tk3f9.3", last, role: "last")],
            nextWorker: 4), lead: boxed)
        for action in ["task_accept", "task_close"] {
            for name in [far, "tk3f9.1"] {
                XCTAssertEqual(try error(boxed, ["action": action, "pane_id": name, "force": true]), SandboxCaller.paneRefusal, action)
            }
            XCTAssertEqual(try error(boxed, ["action": action, "pane_id": near, "force": true]), "", action)
        }
        XCTAssertEqual(try error(boxed, ["action": "task_send_back", "pane_id": far, "text": "x"]), SandboxCaller.paneRefusal)
        XCTAssertEqual(try error(boxed, ["action": "task_send_back", "pane_id": last, "text": "x"]), "")
        try waitUntil("the near one closes") { try !self.listed(self.plain).contains(near) }
        XCTAssertTrue(try listed(plain).isSuperset(of: [far, last]))

        // The task ends, but not the pane it may not close.
        XCTAssertEqual(try error(boxed, ["action": "task_done", "task": "tk3f9", "force": true]), "")
        try waitUntil("the last one closes") { try !self.listed(self.plain).contains(last) }
        XCTAssertTrue(try listed(plain).contains(far))
    }

    func testTheQueueIsItsOwnRepositorysToReadAndPropose() throws {
        XCTAssertTrue(try error(boxed, ["action": "queue_start", "id": "qaaaa"]).contains("Not from an agent's pane"))
        XCTAssertEqual(try error(boxed, ["action": "queue_list"]), "")
        XCTAssertEqual(try error(boxed, ["action": "queue_list", "repo": fixture.workspace]), "")
        XCTAssertTrue(try error(boxed, ["action": "queue_list", "repo": fixture.home + "/other"])
            .contains("can only use its own repository's queue"))
        XCTAssertTrue(try error(elsewhere, ["action": "queue_list", "cwd": fixture.workspace]).contains("No queue for this sandboxed pane"))
        let add: [String: Any] = ["action": "queue_add", "text": "---\ntitle: t\nlead: \(plain)\n---\nDo it"]
        XCTAssertTrue(try error(boxed, add).contains("a stack's lead is that pane or none"))
        XCTAssertEqual(try error(plain, add), "")
        XCTAssertEqual(try error(boxed, ["action": "queue_add", "text": "---\ntitle: t\nlead: none\n---\nDo it"]), "")
    }

    /// queue_item_diff and queue_evidence_read are the person's.
    func test_queueItemReadsAreNotForAgents() throws {
        let (agent, member) = (try pane(sandboxRoot: nil), try pane(sandboxRoot: nil))
        XCTAssertEqual(try error(agent, ["action": "agent_status", "pane_id": agent, "status": "busy", "protocol_version": 2]), "")
        var item = QueueItem()
        (item.id, item.title, item.state, item.task, item.workerId) = ("qaaaa", "t", .running, "tqqqq", "tqqqq.1")
        let folder = Queue.queueDir(fixture.workspace)
        try fixture.makeFolder(folder)
        try Queue.saveItem(folder, item).get()
        try fixture.write("log", to: Queue.evidenceDir(folder, "qaaaa") + "/a.txt")
        var task = TaskBoard.Task(
            id: "tqqqq", title: "Queue", request: "r", leadPane: UUID(), file: fixture.workspace + "/.cortland/tasks/tqqqq.md",
            created: Date(), workers: [worker("tqqqq.1", member, role: "qaaaa")], nextWorker: 2)
        (task.queueItem, task.queueRoot) = ("qaaaa", fixture.workspace)
        try adopt(task, lead: TaskBoard.queueLeadPrefix + fixture.workspace)

        for action in ["queue_item_diff", "queue_evidence_read"] {
            let request: [String: Any] = ["action": action, "id": "qaaaa", "name": "a.txt", "cwd": fixture.workspace]
            for (who, caller) in [("an agent's", agent), ("a queue worker's", member), ("a sandboxed one", boxed)] {
                XCTAssertTrue(try error(caller, request).hasPrefix("Not from an agent's pane"), "\(action) from \(who)")
            }
            XCTAssertFalse(try error(plain, request).contains("agent's pane"), "the person's own shell may")
        }
        XCTAssertEqual(try error(plain, ["action": "queue_evidence_read", "id": "qaaaa", "name": "a.txt", "cwd": fixture.workspace]), "")
    }

    /// A plan's `lead:` may be a name, which another pane can have by the time it's added.
    func testAClosedProposersPlanHasNoLead() throws {
        func rename(_ pane: String, _ name: String) throws {
            XCTAssertEqual(try error(pane, ["action": "pane_rename", "pane_id": pane, "name": name]), "")
        }
        func propose(_ pane: String, stack: Bool) throws -> String {
            let plan = stack ? "---\ntitle: t\nstack: true\nlead: planner\n---\n\n## Phase 1: a\nDo a.\n\n## Phase 2: b\nDo b.\n"
                : "---\ntitle: t\nlead: planner\n---\nDo it\n"
            let reply = try ask(pane, ["action": "queue_propose", "text": plan, "cwd": fixture.workspace])
            return try XCTUnwrap((reply["result"] as? [String: Any])?["proposal"] as? String, "\(reply)")
        }
        func add(_ proposal: String) throws -> [String: Any] {
            let reply = try ask(plain, ["action": "queue_proposal_add", "id": proposal, "cwd": fixture.workspace])
            return try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
        }
        for root in [fixture.workspace, nil] {
            for stack in [false, true] {
                let what = "\(root == nil ? "unsandboxed" : "sandboxed"), \(stack ? "a stack" : "one item")"
                let proposer = try pane(sandboxRoot: root)
                // An agent's pane, whose proposals are its own.
                XCTAssertEqual(try error(proposer, ["action": "agent_status", "pane_id": proposer, "status": "busy", "protocol_version": 2]), "")
                try rename(proposer, "planner")
                XCTAssertEqual(try add(try propose(proposer, stack: stack))["lead"] as? String, proposer, "still open: \(what)")

                let proposal = try propose(proposer, stack: stack)
                if root != nil {
                    // Open, but the name is another's: still only itself or none.
                    try rename(proposer, "")
                    try rename(mate, "planner")
                    XCTAssertTrue(try error(plain, ["action": "queue_proposal_add", "id": proposal, "cwd": fixture.workspace])
                        .contains("a stack's lead is that pane or none"), what)
                    try rename(mate, "")
                }
                XCTAssertEqual(try error(plain, ["action": "pane_close", "pane_id": proposer]), "")
                try waitUntil("it closes") { try !self.listed(self.plain).contains(proposer) }
                try rename(mate, "planner")
                let added = try add(proposal)
                XCTAssertNil(added["lead"], what)
                for id in try added["items"] as? [String] ?? [XCTUnwrap(added["id"] as? String)] {
                    let item = try Queue.loadItem(Queue.queueDir(fixture.workspace), id).get()
                    XCTAssertEqual(item.lead, "", what)
                    XCTAssertEqual(item.leadConversation, "", what)
                }
                try rename(mate, "")
            }
        }
    }

    func testWorktreesOnlyOfItsProtectedRepository() throws {
        XCTAssertEqual(try error(boxed, ["action": "worktree_list", "cwd": fixture.home + "/other"]), "", "its own, whatever it says")
        try fixture.write("#!/bin/sh\ntouch '\(fixture.home)/hooked'\n", to: fixture.workspace + "/.git/hooks/post-checkout")
        chmod(fixture.workspace + "/.git/hooks/post-checkout", 0o755)
        // Sandboxed, so here (perhaps in a sandbox) the pane itself may not
        // start; the worktree is made first.
        let split: [String: Any] = ["action": "pane_split", "pane_id": boxed, "direction": "right", "worktree": "side"]
        _ = try ask(boxed, split)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: WorktreeCore.worktreePath(forBranch: "side", repoRoot: fixture.workspace) + "/.git"))
        XCTAssertNil(fixture.read(fixture.home + "/hooked"), "no hook runs outside the sandbox")

        // A branch git says is somewhere else.
        _ = try fixture.run(["/usr/bin/git", "-C", fixture.workspace, "worktree", "add", "-b", "far", fixture.home + "/far"])
        XCTAssertTrue(try error(boxed, ["action": "pane_split", "pane_id": boxed, "direction": "right", "worktree": "far"])
            .contains("outside where a sandboxed pane may open a worktree"))
    }
}
