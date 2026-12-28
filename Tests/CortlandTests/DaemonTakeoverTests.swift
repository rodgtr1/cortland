@testable import Cortland
import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest

/// `cortlandd --takeover`: a new build adopts every session of the running one.
/// Runs real cortlandd binaries on a temporary socket, telling builds apart with
/// CORTLAND_DAEMON_BUILD_ID.
final class DaemonTakeoverTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var processes: [Process] = []
    private var clients: [DaemonTestClient] = []
    private var rawFds: [Int32] = []

    private static var binaryDirectory: URL {
        Bundle(for: DaemonTakeoverTests.self).bundleURL.deletingLastPathComponent()
    }
    private static var binary: URL { binaryDirectory.appendingPathComponent("cortlandd") }
    private static var ctl: URL { binaryDirectory.appendingPathComponent("cortland-ctl") }

    override func setUpWithError() throws {
        // Straight under /tmp: the per-user temporary directory nearly fills sun_path.
        root = URL(fileURLWithPath: "/tmp/cortlandd-takeover-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config.toml").path
        try "[approval]\nmode = \"ask\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        // Whichever daemon serves the socket now ends its sessions and exits.
        if let fd = try? DaemonSocket.connect(socketPath) {
            let daemon = peerPid(fd)
            let client = DaemonTestClient(fd: fd)
            if (try? client.hello()) != nil {
                try? client.send(.killAll)
                _ = try? client.next()
            }
            client.close()
            if daemon > 0, daemon != getpid() { kill(daemon, SIGTERM) }
        }
        clients.forEach { $0.close() }
        clients = []
        rawFds.forEach { Darwin.close($0) }
        rawFds = []
        for process in processes where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        processes = []
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private func environment(build: String) -> [String: String] {
        ["HOME": root.path, "PATH": "/usr/bin:/bin", "CORTLAND_DAEMON_BUILD_ID": build]
    }

    private func arguments(takeover: Bool) -> [String] {
        ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath]
            + (takeover ? ["--takeover"] : [])
    }

    /// Starts cortlandd as `build`; with `takeover`, it takes over from the one running.
    @discardableResult
    private func startDaemon(build: String, takeover: Bool = false) throws -> Process {
        let process = Process()
        process.executableURL = Self.binary
        process.arguments = arguments(takeover: takeover)
        process.environment = environment(build: build)
        process.currentDirectoryURL = root
        process.standardError = FileHandle.nullDevice
        try process.run()
        processes.append(process)
        return process
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(20_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    /// The build answering on the socket, or nil.
    private func runningBuild() -> String? {
        guard let fd = try? DaemonSocket.connect(socketPath) else { return nil }
        let client = DaemonTestClient(fd: fd)
        defer { client.close() }
        guard (try? client.send(.hello(version: DaemonProtocol.protocolVersion))) != nil,
              case .helloAck(let ack)? = try? client.next() else { return nil }
        return ack.text
    }

    private func waitForBuild(_ build: String) throws {
        try waitUntil("build \(build) answers") {
            self.runningBuild() == build && DaemonSocket.isControlSocketAlive(self.controlSocketPath)
        }
    }

    private func peerPid(_ fd: Int32) -> pid_t {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 ? pid : 0
    }

    private func waitForExit(_ process: Process, timeout: TimeInterval = 10) throws {
        try waitUntil("cortlandd \(process.processIdentifier) exits", timeout: timeout) { !process.isRunning }
    }

    private func client() throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        clients.append(client)
        try client.hello()
        return client
    }

    private func spawn(_ client: DaemonTestClient, id: String, program: String = "/bin/sh", args: [String] = [],
                       env: [String] = [], meta: [String: JSONValue]? = nil) throws -> SpawnedReply {
        try client.send(.spawn(SpawnRequest(
            sessionId: id, program: program, args: args, cwd: root.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "PS1=ready$ ", "TERM=xterm"] + env,
            replaceEnv: true, cols: 80, rows: 24, meta: meta
        )))
        let reply = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        XCTAssertTrue(reply.ok, "spawn \(id): \(reply.error ?? "")")
        return reply
    }

    private func attach(_ client: DaemonTestClient, _ id: String) throws -> (reply: AttachedReply, replay: Data) {
        try client.send(.attach(AttachRequest(sessionId: id, cols: 80, rows: 24)))
        let reply = try client.next { if case .attached(let reply) = $0 { return reply } else { return nil } }
        var replay = Data()
        while true {
            switch try client.next() {
            case .output(let bytes): replay.append(bytes)
            case .replayDone: return (reply, replay)
            case let other: throw DaemonTestError("unexpected during replay: \(other)")
            }
        }
    }

    private func list(_ client: DaemonTestClient) throws -> [SessionInfo] {
        try client.send(.list)
        return try client.next { if case .sessionList(let list) = $0 { return list.sessions } else { return nil } }
    }

    /// The connection ends, after whatever output was still on its way.
    private func closedAfterOutput(_ client: DaemonTestClient) throws -> Bool {
        for _ in 0..<1000 where try client.isClosedByServer() { return true }
        return false
    }

    private func type(_ text: String, _ client: DaemonTestClient) throws {
        try client.send(.input(Data(text.utf8)))
    }

    // Control socket: one JSON line each way.

    private func openControl(_ request: [String: Any]) throws -> Int32 {
        let fd = try DaemonSocket.connect(controlSocketPath)
        rawFds.append(fd)
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(UInt8(ascii: "\n"))
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        return fd
    }

    private func readReply(_ fd: Int32, timeout: TimeInterval = 5) -> [String: Any]? {
        let deadline = Date() + timeout
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                return try? JSONSerialization.jsonObject(with: buffer[..<newline]) as? [String: Any]
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(max(1, deadline.timeIntervalSinceNow * 1000))) > 0 else { continue }
            let n = Darwin.read(fd, &chunk, chunk.count)
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[..<n])
        }
        return buffer.isEmpty ? nil : try? JSONSerialization.jsonObject(with: buffer) as? [String: Any]
    }

    private func control(_ request: [String: Any]) throws -> [String: Any] {
        let fd = try openControl(request)
        shutdown(fd, SHUT_WR)
        return readReply(fd) ?? [:]
    }

    private func approvals() throws -> [[String: Any]] {
        ((try control(["action": "approval_list"])["result"] as? [String: Any])?["approvals"] as? [[String: Any]]) ?? []
    }

    // MARK: - Sessions

    func testALiveSessionKeepsRunningWithItsReplayAndTakesInputAfterwards() throws {
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let first = try client()
        let spawned = try spawn(first, id: "live", meta: ["paneId": .string("11111111-2222-4333-8444-555555555555"),
                                                         "name": .string("worker")])
        let pid = pid_t(try XCTUnwrap(spawned.pid))
        try first.output(containing: "ready$ ")
        try type("echo before-$((20+1))\n", first)
        try first.output(containing: "before-21")

        let new = try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        try waitForExit(old)
        XCTAssertEqual(old.terminationStatus, 0, "the old daemon exits cleanly")
        XCTAssertTrue(new.isRunning)
        XCTAssertTrue(try closedAfterOutput(first), "the old daemon lets its clients go, to reconnect")
        XCTAssertEqual(kill(pid, 0), 0, "the program was never signalled")

        let second = try client()
        let info = try XCTUnwrap(try list(second).first { $0.sessionId == "live" })
        XCTAssertEqual(info.pid, Int(pid))
        XCTAssertFalse(info.exited)
        XCTAssertFalse(info.attached)
        XCTAssertEqual(info.meta?["name"]?.stringValue, "worker")
        XCTAssertEqual(info.meta?["paneId"]?.stringValue, "11111111-2222-4333-8444-555555555555")

        let attached = try attach(second, "live")
        XCTAssertTrue(attached.reply.ok)
        XCTAssertEqual(attached.reply.pid, Int(pid))
        XCTAssertNotNil(String(decoding: attached.replay, as: UTF8.self).range(of: "before-21"),
                        "the replay came across")

        // The same shell, through the new daemon's master.
        try type("echo after-$((40+2)) $$\n", second)
        let text = try second.output(containing: "after-42 \(pid)")
        XCTAssertNotNil(text.range(of: "after-42 \(pid)"))

        // Its exit is still seen, though it is not the new daemon's child.
        try type("exit 3\n", second)
        let code = try second.next { if case .exited(let code) = $0 { return code } else { return nil } }
        XCTAssertEqual(code, -1, "an adopted program's exit code can't be read, as on Linux")
    }

    /// What a sandboxed pane may do is decided from its session's meta. Its
    /// program isn't really sandboxed here (SandboxDaemonLiveTests' is).
    func testASandboxedSessionIsStillSandboxedAfterwards() throws {
        let pane = "11111111-2222-4333-8444-555555555555", plain = "21111111-2222-4333-8444-555555555555"
        // Its Claude Code folder, which goes when it ends.
        let claude = root.path + "/Library/Application Support/Cortland/sandbox/31111111-2222-4333-8444-555555555555"
        try FileManager.default.createDirectory(atPath: claude + "/.claude", withIntermediateDirectories: true)
        let rules: JSONValue = .array([("/", "ro"), ("/secret", "deny"), (claude, "rw"), (root.path + "/work", "rw")].map {
            .object(["path": .string($0.0), "mode": .string($0.1)])
        })
        try startDaemon(build: "old")
        try waitForBuild("old")
        let first = try client()
        // Saves its state as it's hung up, as Claude Code does.
        let saves = "trap 'mkdir -p \"\(claude)/.claude\" && echo x > \"\(claude)/.claude/f\"; echo x > saved; exit' HUP; while :; do sleep 0.1; done"
        _ = try spawn(first, id: pane, args: ["-c", saves], meta: [
            "paneId": .string(pane), "sandbox": .bool(true), "sandboxRoot": .string(root.path + "/work"),
            "sandboxAllowNetwork": .bool(false), "sandboxGitConfigProtected": .bool(true), "sandboxRules": rules,
        ])
        _ = try spawn(try client(), id: plain, meta: ["paneId": .string(plain)])

        func result(_ request: [String: Any]) throws -> [String: Any] {
            try XCTUnwrap(try control(request)["result"] as? [String: Any])
        }
        func check(_ when: String) throws {
            let info = try result(["action": "pane_sandbox_info", "pane_id": pane])
            XCTAssertEqual(info as NSDictionary, [
                "pane_id": pane, "sandboxed": true, "network": false, "network_mode": "offline", "root": root.path + "/work",
                "mounts": [["path": "/", "mode": "ro"], ["path": "/secret", "mode": "none"], ["path": claude, "mode": "rw"],
                           ["path": root.path + "/work", "mode": "rw"]],
            ], when)
            XCTAssertEqual(try result(["action": "pane_sandbox_info", "pane_id": plain]) as NSDictionary,
                           ["pane_id": plain, "sandboxed": false], when)
            for id in [pane, plain] {
                _ = try control(["action": "agent_status", "pane_id": id, "status": "busy", "protocol_version": 2])
            }
            for (action, key) in [("pane_list", "panes"), ("agent_list", "agents")] {
                let rows = try XCTUnwrap(try result(["action": action])[key] as? [[String: Any]])
                let row = try XCTUnwrap(rows.first { $0["pane_id"] as? String == pane }, "\(when): \(action)")
                XCTAssertEqual(row["sandboxed"] as? Bool, true, "\(when): \(action)")
                XCTAssertEqual(row["sandbox_root"] as? String, root.path + "/work", "\(when): \(action)")
                let other = try XCTUnwrap(rows.first { $0["pane_id"] as? String == plain }, "\(when): \(action)")
                XCTAssertEqual(other["sandboxed"] as? Bool, false, "\(when): \(action)")
                XCTAssertNil(other["sandbox_root"], "\(when): \(action)")
            }
            // Its workspace needs no review; the rest of the disk, and other panes, do.
            func edit(_ path: String, _ id: String) throws -> Int32 {
                try openControl(["action": "show_diff", "pane_id": id, "path": path, "old": "a", "new": "b"])
            }
            XCTAssertEqual(readReply(try edit(root.path + "/work/a", pane))?["accepted"] as? Bool, true, when)
            let before = try approvals().count
            _ = try edit(root.path + "/b", pane)
            _ = try edit(root.path + "/work/a", plain)
            try waitUntil("both wait for review (\(when))") { try self.approvals().count == before + 2 }
        }
        // Its workspace is noted, for git run there outside the sandbox (SandboxedGit).
        let work = root.appendingPathComponent("work"), list = root.path + "/.config/cortland/sandboxed-checkouts.json"
        func noted() -> [String]? {
            FileManager.default.contents(atPath: list)
                .flatMap { try? JSONDecoder().decode([String: [String: Bool]].self, from: $0) }.map { Array($0.keys) }
        }
        try check("before")
        XCTAssertEqual(noted(), [Sandbox.realPath(work.path)])
        try FileManager.default.removeItem(atPath: list)
        try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        try check("after")
        XCTAssertEqual(noted(), [Sandbox.realPath(work.path)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: claude), "kept through a takeover")
        try client().send(.killAll)
        try waitUntil("it saved its state") { FileManager.default.fileExists(atPath: self.root.path + "/saved") }
        try waitUntil("its Claude Code folder is gone") { !FileManager.default.fileExists(atPath: claude) }
    }

    /// Recorded, told to the window, and carried on counting by the next cortlandd.
    func testWhatASandboxRefusedOutlivesATakeover() throws {
        func configure(_ hosts: String) throws {
            try "[approval]\nmode = \"ask\"\n[sandbox]\nallow_hosts = \(hosts)\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        }
        try configure(#"["a.test"]"#)
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let window = try client()
        try window.send(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)))
        _ = try window.next { if case .windowAttachAck = $0 { return true } else { return nil } }

        // Asks its proxy for each host written to `ask`.
        let pane = "11111111-2222-4333-8444-555555555555", ask = root.path + "/ask"
        let asks = "while :; do if [ -e '\(ask)' ]; then h=$(cat '\(ask)'); rm '\(ask)'; "
            + "curl -sS -m 5 \"https://$h/private?token=x\" 2>&1; fi; sleep 0.1; done"
        _ = try spawn(try client(), id: pane, args: ["-c", asks], env: ["https_proxy=http://127.0.0.1:CORTLAND_PROXY_PORT"], meta: [
            "paneId": .string(pane), "sandbox": .bool(true), "sandboxRoot": .string(root.path), "sandboxAllowNetwork": .bool(true),
            "sandboxHosts": .array([.string("a.test")]), "sandboxProxyName": .string("app.cortland.proxy.test"),
        ])
        func info() throws -> [String: Any] {
            try XCTUnwrap(try control(["action": "pane_sandbox_info", "pane_id": pane])["result"] as? [String: Any])
        }
        func refused() throws -> [NSDictionary] { (try info()["refused_hosts"] as? [NSDictionary]) ?? [] }
        func request(_ host: String, times: Int, line: UInt = #line) throws {
            try host.write(toFile: ask, atomically: true, encoding: .utf8)
            try waitUntil("\(host) is refused \(times) times (line \(line))") {
                try refused().first.map { $0["host"] as? String == host.split(separator: ":").first.map(String.init) && $0["count"] as? Int == times } == true
            }
        }
        XCTAssertNil(try info()["refused_hosts"])
        XCTAssertEqual(try info()["network_mode"] as? String, "listed")
        try request("b.test", times: 1)
        let event = try window.next { message -> [String: JSONValue]? in
            if case .stateEvent(let e) = message, e["kind"]?.stringValue == "refused_hosts" { return e }
            return nil
        }
        XCTAssertEqual(event["paneId"]?.stringValue, pane)
        XCTAssertEqual(event["refused_hosts"]?.arrayValue?.first?.objectValue?["host"]?.stringValue, "b.test")
        try request("b.test", times: 2)
        try request("c.test:8443", times: 1)
        let c: NSDictionary = ["host": "c.test", "port": 8443, "count": 1, "config_table": "[sandbox]",
                               "config_line": #"allow_hosts = ["a.test", "c.test:8443"]"#]
        XCTAssertEqual(try refused(), [c, ["host": "b.test", "port": 443, "count": 2, "config_table": "[sandbox]",
                                           "config_line": #"allow_hosts = ["a.test", "b.test"]"#]])

        // The next one reads config.toml as it is by then.
        try configure(#"["a.test", "b.test"]"#)
        try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        try waitForExit(old)
        let after = try refused()
        XCTAssertEqual(after.map { $0["host"] as? String }, ["c.test", "b.test"])
        XCTAssertEqual(after.last?["note"] as? String, "config.toml allows it now: panes started from here on can reach it.")
        XCTAssertNil(after.last?["config_line"])
        try request("b.test", times: 3)
        let next = try client()
        try next.send(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)))
        let snapshot = try next.next { message -> [String: JSONValue]? in
            if case .windowAttachAck(let ack) = message { return ack.snapshot } else { return nil }
        }
        let entry = snapshot["sessions"]?.objectValue?[pane]?.objectValue
        XCTAssertEqual(entry?["refused_hosts"]?.arrayValue?.count, 2)
    }

    /// The window would run git in its checkout as in any other.
    func testASandboxedProgramDoesntStartWhenItsCheckoutCantBeNoted() throws {
        try startDaemon(build: "one")
        try waitForBuild("one")
        let config = root.path + "/.config/cortland", list = config + "/sandboxed-checkouts.json"
        try FileManager.default.createDirectory(atPath: config, withIntermediateDirectories: true)
        func start(_ id: String, sandboxed: Bool) throws -> SpawnedReply {
            let client = try client()
            try client.send(.spawn(SpawnRequest(
                sessionId: id, program: "/bin/sh", args: ["-c", "touch '\(root.path)/\(id)'; sleep 30"], cwd: root.path,
                env: ["PATH=/usr/bin:/bin"], replaceEnv: true, cols: 80, rows: 24,
                meta: ["paneId": .string(id), "sandbox": .bool(sandboxed), "sandboxRoot": .string(root.path)])))
            return try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        }
        func refused(_ id: String) throws {
            let reply = try start(id, sandboxed: true)
            XCTAssertFalse(reply.ok, id)
            XCTAssertTrue(reply.error?.contains(list) == true, reply.error ?? "")
        }
        chmod(config, 0o500)
        try refused("unwritable")
        chmod(config, 0o700)
        try "not json".write(toFile: list, atomically: true, encoding: .utf8)
        try refused("unreadable")
        XCTAssertTrue(try start("plain", sandboxed: false).ok)
        try FileManager.default.removeItem(atPath: list)
        XCTAssertTrue(try start("noted", sandboxed: true).ok)
        try waitUntil("both that started ran") {
            ["plain", "noted"].allSatisfy { FileManager.default.fileExists(atPath: self.root.path + "/" + $0) }
        }
        for id in ["unwritable", "unreadable"] { XCTAssertFalse(FileManager.default.fileExists(atPath: root.path + "/" + id), id) }
    }

    func testSandboxAutoApproveCanBeTurnedOff() throws {
        try "[approval]\nmode = \"ask\"\n[sandbox]\nauto_approve = false\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon(build: "one")
        try waitForBuild("one")
        let pane = "11111111-2222-4333-8444-555555555555"
        _ = try spawn(try client(), id: pane, meta: ["paneId": .string(pane), "sandbox": .bool(true), "sandboxRoot": .string(root.path)])
        _ = try openControl(["action": "show_diff", "pane_id": pane, "path": root.path + "/a", "old": "a", "new": "b"])
        try waitUntil("it waits for review") { try self.approvals().count == 1 }
    }

    func testOutputWrittenWhileNobodyIsAttachedIsKeptAcrossTheTakeover() throws {
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let first = try client()
        // Writes a line every 50 ms, through the takeover.
        _ = try spawn(first, id: "ticker", args: ["-c", "i=0; while :; do i=$((i+1)); echo tick-$i; sleep 0.05; done"])
        try first.output(containing: "tick-3")
        first.close()

        _ = try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        try waitForExit(old)

        // At least 4 more ticks (of 9 bytes at most), however slow the machine.
        let second = try client()
        func kept() throws -> Int { try XCTUnwrap(try list(second).first { $0.sessionId == "ticker" }).replayBytes }
        let adopted = try kept()
        try waitUntil("the new daemon keeps more ticks") { try kept() >= adopted + 36 }
        let attached = try attach(second, "ticker")
        let replay = String(decoding: attached.replay, as: UTF8.self)
        XCTAssertNotNil(replay.range(of: "tick-1\r\n"), "the old daemon's replay is there")
        // Ticks numbered on, with none lost in the switch.
        let ticks = replay.components(separatedBy: "\r\n").compactMap { line -> Int? in
            line.hasPrefix("tick-") ? Int(line.dropFirst(5)) : nil
        }
        XCTAssertGreaterThan(ticks.count, 6)
        XCTAssertEqual(ticks, Array(1...(ticks.last ?? 0)), "every tick, in order, across the takeover")
        let last = ticks.last ?? 0
        try second.output(containing: "tick-\(last + 2)\r\n")
    }

    func testAnExitedSessionIsKeptWithItsCode() throws {
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let first = try client()
        _ = try spawn(first, id: "gone", args: ["-c", "sleep 0.3; echo last-words; exit 7"])
        first.close()
        let observer = try client()
        try waitUntil("it exits detached") { try self.list(observer).first { $0.sessionId == "gone" }?.exited == true }

        _ = try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        try waitForExit(old)

        let second = try client()
        let info = try XCTUnwrap(try list(second).first { $0.sessionId == "gone" })
        XCTAssertTrue(info.exited)
        XCTAssertEqual(info.exitCode, 7)
        let attached = try attach(second, "gone")
        XCTAssertEqual(attached.reply.exited, true)
        XCTAssertEqual(attached.reply.exitCode, 7)
        XCTAssertNotNil(String(decoding: attached.replay, as: UTF8.self).range(of: "last-words"))
        let code = try second.next { if case .exited(let code) = $0 { return code } else { return nil } }
        XCTAssertEqual(code, 7)
    }

    func testAgentStateComesAcross() throws {
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let first = try client()
        // OSC 666: the agent says it is working.
        _ = try spawn(first, id: "agent", args: ["-c", "printf '\\033]666;vte.ext.cortland.agent=busy\\007'; exec sleep 60"],
                      meta: ["paneId": .string("22222222-3333-4444-8555-666666666666")])
        try waitUntil("the agent is working") {
            try self.list(first).first { $0.sessionId == "agent" }?.agentState?.state == "working"
        }
        _ = try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        try waitForExit(old)
        let state = try XCTUnwrap(try list(try client()).first { $0.sessionId == "agent" }?.agentState)
        XCTAssertEqual(state.state, "working")
    }

    // MARK: - Tasks and approvals

    @MainActor
    func testAPendingApprovalIsAnsweredByTheNewDaemonOnTheHooksOwnConnection() throws {
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let pane = "33333333-4444-4555-8666-777777777777"
        _ = try spawn(try client(), id: "edits", args: ["-c", "exec sleep 60"], meta: ["paneId": .string(pane)])

        let file = root.appendingPathComponent("a.swift").path
        let hook = try openControl(["action": "show_diff", "pane_id": pane, "path": file, "old": "a\n", "new": "b\n"])
        var before: [[String: Any]] = []
        try waitUntil("the approval is pending") {
            before = try self.approvals()
            return before.count == 1
        }
        let id = try XCTUnwrap(before.first?["id"] as? Int)

        _ = try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        try waitForExit(old)
        XCTAssertNil(readReply(hook, timeout: 0.3), "the old daemon leaves the hook waiting")

        let after = try approvals()
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?["id"] as? Int, id)
        XCTAssertEqual(after.first?["path"] as? String, ApprovalPolicy.canonical(file))
        XCTAssertEqual(try list(try client()).first { $0.sessionId == "edits" }?.agentState?.state, "ready",
                       "the pane still waits on it")
        let window = DaemonControlClient()
        XCTAssertTrue(window.attach(launcher: DaemonLauncher(socketPath: socketPath, binaryPath: "/usr/bin/false"),
                                    controlSocketPath: controlSocketPath, timeout: 2.0))
        XCTAssertEqual(window.snapshot["approvals"]?.arrayValue?.first?.objectValue?["reason"]?.stringValue, "ask_mode",
                       "and its card still says why")
        window.detach()

        XCTAssertEqual(try control(["action": "approval_resolve", "id": id, "accepted": true])["ok"] as? Bool, true)
        let answer = try XCTUnwrap(readReply(hook), "the hook hears from the new daemon")
        XCTAssertEqual(answer["accepted"] as? Bool, true)
        XCTAssertTrue(try approvals().isEmpty)

        // A new approval doesn't reuse the id.
        _ = try openControl(["action": "show_diff", "pane_id": pane, "path": file, "old": "b\n", "new": "c\n"])
        try waitUntil("a second approval is pending") { try self.approvals().count == 1 }
        XCTAssertGreaterThan(try XCTUnwrap(try approvals().first?["id"] as? Int), id)
    }

    func testATaskComesAcrossInTheHandoffNotFromItsFile() throws {
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let lead = "44444444-5555-4666-8777-888888888888"
        let out = root.appendingPathComponent("task-new.txt").path
        let script = "'\(Self.ctl.path)' task new 'Carry this across' --title Carry > '\(out)' 2>&1; exec sleep 60"
        _ = try spawn(try client(), id: "lead", args: ["-c", script],
                      env: ["CORTLAND_SOCKET_PATH=\(controlSocketPath!)", "CORTLAND_PANE_ID=\(lead)"],
                      meta: ["paneId": .string(lead)])
        let tasksDir = root.appendingPathComponent(".cortland/tasks")
        var taskId = ""
        try waitUntil("the task is made") {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: tasksDir.path)) ?? []
            taskId = files.first { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) } ?? ""
            return !taskId.isEmpty
        }
        let status = try control(["action": "task_status", "task": taskId])
        XCTAssertEqual(status["ok"] as? Bool, true, "\(status)")
        // Without its file, only the handoff can carry it.
        try FileManager.default.removeItem(at: tasksDir)

        _ = try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        try waitForExit(old)

        let after = try control(["action": "task_status", "task": taskId])
        XCTAssertEqual(after["ok"] as? Bool, true, "\(after)")
        let text = String(decoding: try JSONSerialization.data(withJSONObject: after), as: UTF8.self)
        XCTAssertTrue(text.contains("Carry this across") || text.contains("Carry"), text)
        XCTAssertTrue(text.lowercased().contains(lead), "the lead is the same pane: \(text)")
    }

    // MARK: - Failure safety and no-ops

    func testTakingOverTheSameBuildChangesNothing() throws {
        let old = try startDaemon(build: "same")
        try waitForBuild("same")
        let first = try client()
        _ = try spawn(first, id: "s", args: ["-c", "exec sleep 60"])
        let second = try startDaemon(build: "same", takeover: true)
        try waitForExit(second)
        XCTAssertEqual(second.terminationStatus, 0)
        XCTAssertTrue(old.isRunning)
        XCTAssertNotNil(try list(first).first { $0.sessionId == "s" }, "the first connection is still served")
    }

    func testWithNothingRunningItJustListens() throws {
        let process = try startDaemon(build: "new", takeover: true)
        try waitForBuild("new")
        XCTAssertTrue(process.isRunning)
        XCTAssertTrue(try list(try client()).isEmpty)
    }

    func testAHandoffAbandonedBeforeTheCommitLosesNothing() throws {
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let first = try client()
        _ = try spawn(first, id: "s", args: ["-c", "exec sleep 60"])
        first.close()

        // A takeover that hangs up after HandoffEnd, never committing.
        let fd = try DaemonSocket.connect(socketPath)
        let handoff = DaemonTestClient(fd: fd)
        try handoff.hello()
        try HandoffIO.writeFrame(fd, .request, json: ["buildId": .string("never")])
        var frame = try HandoffIO.readFrame(fd)
        XCTAssertEqual(frame.type, HandoffFrame.begin.rawValue)
        XCTAssertEqual(HandoffIO.json(frame)["sessionCount"]?.intValue, 1)
        frame = try HandoffIO.readFrame(fd)
        XCTAssertEqual(frame.type, HandoffFrame.session.rawValue)
        let fds = try HandoffIO.receiveFds(fd, count: HandoffIO.json(frame)["fdCount"]?.intValue ?? 0)
        XCTAssertEqual(fds.count, 1, "the PTY master came with it")
        fds.forEach { Darwin.close($0) }
        handoff.close()

        usleep(200_000)
        XCTAssertTrue(old.isRunning)
        XCTAssertEqual(runningBuild(), "old")
        let info = try XCTUnwrap(try list(try client()).first { $0.sessionId == "s" })
        XCTAssertFalse(info.exited)
        XCTAssertEqual(kill(pid_t(info.pid), 0), 0)
    }

    // MARK: - The launcher

    func testTheLauncherReplacesADifferentBuildLive() throws {
        let old = try startDaemon(build: "old")
        try waitForBuild("old")
        let first = try client()
        let pid = try XCTUnwrap(try spawn(first, id: "s", args: ["-c", "exec sleep 60"]).pid)

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.binary.path,
                                      environment: environment(build: "new"),
                                      controlSocketPath: controlSocketPath, configPath: configPath, buildId: "new")
        XCTAssertEqual(launcher.upgradeIfStale(), .upgraded(from: "old"))
        try waitForExit(old)
        XCTAssertEqual(old.terminationStatus, 0)
        XCTAssertEqual(runningBuild(), "new")
        XCTAssertEqual(launcher.upgradeIfStale(), .current, "checked once per process")
        XCTAssertNil(launcher.unreplacedDaemon(), "replaced: nothing to tell the person")

        let connection = try launcher.connect()
        XCTAssertNil(connection.startedPid)
        let client = DaemonTestClient(fd: connection.fd)
        clients.append(client)
        try client.hello()
        XCTAssertEqual(try list(client).first { $0.sessionId == "s" }?.pid, pid)
    }

    func testTheLauncherGivesUpAtOnceOnADaemonThatCannotHandOver() throws {
        let directory = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        chmod(directory, 0o700)
        // A build from before takeovers: it knows no HandoffRequest.
        let listener = try TestListener(socketPath) { fd in
            let client = DaemonTestClient(fd: fd)
            while let message = try? client.next() {
                if case .hello = message {
                    try? client.send(.helloAck(HelloAck(serverVersion: 2, ok: true, text: "ancient")))
                } else {
                    try? client.send(.error("unknown frame type"))
                }
            }
            client.close()
        }
        defer { listener.stop() }
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.binary.path,
                                      environment: environment(build: "new"), buildId: "new")
        let start = Date()
        guard case .failed = launcher.upgradeIfStale() else { return XCTFail("expected the takeover to fail") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "it doesn't wait out the timeout")
        XCTAssertEqual(runningBuild(), "ancient", "the old daemon is left serving")
        // Told, not silently attached to: the launch asks, and says why.
        guard case .failed(let why)? = launcher.unreplacedDaemon() else { return XCTFail("the failed takeover is kept") }
        XCTAssertTrue(why.contains("ancient"), why)
        let notice = try XCTUnwrap(TabController.unreplacedDaemonNoticeText(.failed(why)))
        XCTAssertTrue(notice.contains("older cortlandd")
                      && notice.contains("Quit Cortland and choose Quit and End Sessions to finish the update"), notice)
        XCTAssertFalse(notice.contains("End All Sessions"), "ending sessions with a window attached doesn't finish it")
    }

    func testTheLauncherKeepsALegacyDaemonForTheNotice() throws {
        let directory = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        chmod(directory, 0o700)
        // A protocol v1 daemon: it refuses this build's hello and can't hand over.
        let listener = try TestListener(socketPath) { fd in
            let client = DaemonTestClient(fd: fd)
            if case .hello? = try? client.next() {
                try? client.send(.helloAck(HelloAck(serverVersion: 1, ok: false, text: "protocol mismatch")))
            }
            client.close()
        }
        defer { listener.stop() }
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.binary.path,
                                      environment: environment(build: "new"), buildId: "new")
        // Asked before any connect: it makes the check itself.
        XCTAssertEqual(launcher.unreplacedDaemon(), .legacy)
        XCTAssertEqual(launcher.upgradeIfStale(), .current, "checked once per process")
        XCTAssertEqual(launcher.unreplacedDaemon(), .legacy)
        let notice = try XCTUnwrap(TabController.unreplacedDaemonNoticeText(.legacy))
        XCTAssertTrue(notice.hasPrefix("An older cortlandd from a previous install is still running."), notice)
        XCTAssertNil(TabController.unreplacedDaemonNoticeText(.upgraded(from: "old")))
        XCTAssertNil(TabController.unreplacedDaemonNoticeText(.notRunning))
    }

    func testTheLauncherLeavesTheSameBuildAlone() throws {
        let old = try startDaemon(build: "same")
        try waitForBuild("same")
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.binary.path,
                                      environment: environment(build: "same"), buildId: "same")
        XCTAssertEqual(launcher.upgradeIfStale(), .current)
        XCTAssertTrue(old.isRunning)
    }
}
