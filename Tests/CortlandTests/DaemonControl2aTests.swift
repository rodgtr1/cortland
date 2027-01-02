import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandProof
import CortlandTelemetryCore
import Darwin
import Foundation
import XCTest
@testable import Cortland

final class DaemonControl2aTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var daemon: Process?
    private var openFds: [Int32] = []
    private var readBuffers: [Int32: Data] = [:]

    private static var cortlanddBinary: URL {
        Bundle(for: DaemonControl2aTests.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("cortlandd")
    }

    private static var cortlandCtlBinary: URL {
        Bundle(for: DaemonControl2aTests.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("cortland-ctl")
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland2a-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config.toml").path
        try "[approval]\nmode = \"ask\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        for fd in openFds where fd >= 0 { Darwin.close(fd) }
        openFds = []
        readBuffers.removeAll()
        if let daemon, daemon.isRunning {
            daemon.terminate()
            daemon.waitUntilExit()
        }
        daemon = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private func startDaemon(idleTimeoutMs: Int = 30_000, extraArgs: [String] = []) throws {
        let p = Process()
        p.executableURL = Self.cortlanddBinary
        p.arguments = [
            "--socket", socketPath,
            "--control-socket", controlSocketPath,
            "--config", configPath,
            "--idle-timeout", "\(idleTimeoutMs)",
        ] + extraArgs
        // Never inherit CORTLAND_SOCKET_PATH or real HOME.
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        daemon = p
        try waitUntil("daemon and control socket listen") {
            DaemonSocket.isControlSocketAlive(self.socketPath) &&
            DaemonSocket.isControlSocketAlive(self.controlSocketPath)
        }
    }

    private func waitUntil(_ desc: String, timeout: TimeInterval = 5, _ cond: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try cond() { return }
            usleep(20_000)
        }
        XCTFail("Timed out waiting for: \(desc)")
    }

    private func sendControl(_ request: [String: Any], timeout: TimeInterval = 5) throws -> [String: Any] {
        let fd = try DaemonSocket.connect(controlSocketPath)
        defer {
            readBuffers.removeValue(forKey: fd)
            Darwin.close(fd)
        }
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(UInt8(ascii: "\n"))
        writeAll(data, to: fd)
        shutdown(fd, SHUT_WR)
        let line = readLine(from: fd, timeout: timeout)
        guard let line,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private func openControlRaw(_ request: [String: Any], halfClose: Bool = false) throws -> Int32 {
        let fd = try DaemonSocket.connect(controlSocketPath)
        openFds.append(fd)
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(UInt8(ascii: "\n"))
        writeAll(data, to: fd)
        if halfClose { shutdown(fd, SHUT_WR) }
        return fd
    }

    private func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n > 0 { sent += n }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
        }
    }

    private func readLine(from fd: Int32, timeout: TimeInterval = 5) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        var buf = readBuffers[fd] ?? Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        while true {
            if let nl = buf.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buf[..<nl])
                let rest = buf.index(after: nl)
                if rest < buf.endIndex {
                    readBuffers[fd] = Data(buf[rest...])
                } else {
                    readBuffers.removeValue(forKey: fd)
                }
                return line
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let rem = Int32(max(1, Int(remaining * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, rem)
            if rc < 0 && errno == EINTR { continue }
            if rc <= 0 { break }
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n > 0 {
                buf.append(contentsOf: tmp[..<n])
            } else {
                break
            }
        }
        readBuffers.removeValue(forKey: fd)
        return buf.isEmpty ? nil : buf
    }

    private func sendDaemonMessage(_ msg: DaemonMessage, to fd: Int32) throws {
        writeAll(try msg.encoded(), to: fd)
    }

    private func readDaemonMessage(from fd: Int32, decoder: inout DaemonFrameDecoder, timeout: TimeInterval = 5) throws -> DaemonMessage? {
        let deadline = Date().addingTimeInterval(timeout)
        var tmp = [UInt8](repeating: 0, count: 16 * 1024)
        while Date() < deadline {
            if let frame = try decoder.next() {
                return try DaemonMessage(frame: frame)
            }
            let rem = Int32(max(1, Int(deadline.timeIntervalSinceNow * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, rem)
            if rc < 0 && errno == EINTR { continue }
            if rc <= 0 { break }
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n > 0 {
                decoder.append(Data(tmp[..<n]))
            } else {
                break
            }
        }
        return nil
    }

    private func spawnDaemonSession(
        paneId: String,
        tabId: String = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
        tabTitle: String = "repo (main)",
        program: String = "/bin/sh",
        args: [String] = ["-c", "exec sleep 30"],
        cwd: String? = nil
    ) throws -> String {
        let fd = try DaemonSocket.connect(socketPath)
        defer { Darwin.close(fd) }
        var dec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: fd)
        guard case .helloAck(let ack)? = try readDaemonMessage(from: fd, decoder: &dec), ack.ok else {
            throw NSError(domain: "test", code: 1)
        }
        let req = SpawnRequest(
            sessionId: nil,
            program: program,
            args: args,
            cwd: cwd ?? root.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "TERM=xterm"],
            replaceEnv: true,
            cols: 80,
            rows: 24,
            meta: [
                "paneId": .string(paneId),
                "tabId": .string(tabId),
                "tabTitle": .string(tabTitle),
            ]
        )
        try sendDaemonMessage(.spawn(req), to: fd)
        guard case .spawned(let spawned)? = try readDaemonMessage(from: fd, decoder: &dec),
              spawned.ok, let sid = spawned.sessionId else {
            throw NSError(domain: "test", code: 2)
        }
        return sid
    }

    // MARK: - 1. Protocol frame round-trips

    func testStep2aFrameRoundTrips() throws {
        XCTAssertEqual(DaemonProtocol.protocolVersion, 2)

        let agentState = AgentStateSnapshot(
            state: "working",
            changedAtMs: 1_796_234_400_000,
            hookAuthoritative: true,
            staleHelper: false,
            name: "impl",
            tabId: "tab-1",
            tabTitle: "cortland (main)",
            telemetry: ["model": .string("claude-opus-4-8"), "inputTokens": .number(100)],
            turn: ["state": .string("working"), "startedAtMs": .number(1_796_234_400_000)]
        )

        let messages: [DaemonMessage] = [
            .attached(AttachedReply(ok: true, sessionId: "s1", pid: 42, exited: false, exitCode: 0, replayBytes: 12, cols: 80, rows: 24, agentState: agentState)),
            .sessionList(SessionList(sessions: [
                SessionInfo(sessionId: "s1", pid: 42, attached: false, exited: false, exitCode: -1, replayBytes: 0, busy: true, cwd: "/tmp", meta: ["paneId": .string("p1")], agentState: agentState)
            ])),
            .windowAttach(WindowAttachRequest(controlSocketPath: "/tmp/c.sock", configPath: "/tmp/cfg.toml", sessionAutoApprove: true)),
            .windowAttachAck(WindowAttachAck(ok: true, ownsControlSocket: true, controlSocketPath: "/tmp/c.sock", snapshot: ["sessionAutoApprove": .bool(true)])),
            .stateEvent(["kind": .string("session_opened"), "sessionId": .string("s1"), "paneId": .string("p1")]),
            .windowUpdate(["kind": .string("focus"), "paneId": .string("p1")]),
            .forwardRequest(ForwardRequestMessage(reqId: 7, restricted: false, peerPid: 1234, callerPane: "p1", request: ["action": .string("new_tab")])),
            .forwardResponse(ForwardResponseMessage(reqId: 7, response: ["ok": .bool(true)])),
        ]

        var wire = Data()
        for msg in messages {
            wire.append(try msg.encoded())
        }
        var decoder = DaemonFrameDecoder()
        decoder.append(wire)
        let decoded = try decoder.drain().map { try DaemonMessage(frame: $0) }
        XCTAssertEqual(decoded, messages)
    }

    // MARK: - 2. Headless hooks and direct commands with no window

    func testHeadlessHooksAndDirectCommandsWithNoWindow() throws {
        try startDaemon()

        let paneId = "11111111-2222-4333-8444-555555555555"
        let outFile = root.appendingPathComponent("pty.out").path
        let sid = try spawnDaemonSession(
            paneId: paneId,
            program: "/bin/sh",
            args: ["-c", "cat >> '\(outFile)'"]
        )
        XCTAssertFalse(sid.isEmpty)

        // Hook via control socket updates state.
        let statusResp = try sendControl([
            "action": "agent_status",
            "pane_id": paneId,
            "status": "busy",
            "protocol_version": 2,
        ])
        XCTAssertEqual(statusResp["ok"] as? Bool, true)

        // pane_list and agent_list work with no window attached.
        let paneList = try sendControl(["action": "pane_list"])
        XCTAssertEqual(paneList["ok"] as? Bool, true)
        let panes = (paneList["result"] as? [String: Any])?["panes"] as? [[String: Any]] ?? []
        XCTAssertEqual(panes.count, 1)
        XCTAssertEqual(panes.first?["pane_id"] as? String, paneId)
        XCTAssertEqual(panes.first?["agent_status"] as? String, "working")

        let agentList = try sendControl(["action": "agent_list"])
        let agents = (agentList["result"] as? [String: Any])?["agents"] as? [[String: Any]] ?? []
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents.first?["state"] as? String, "working")

        // pane_send_text, pane_run, pane_send_key write to PTY.
        XCTAssertEqual(try sendControl(["action": "pane_send_text", "pane_id": paneId, "text": "HELLO_TEXT\n"])["ok"] as? Bool, true)
        XCTAssertEqual(try sendControl(["action": "pane_run", "pane_id": paneId, "text": "HELLO_RUN"])["ok"] as? Bool, true)
        XCTAssertEqual(try sendControl(["action": "pane_send_key", "pane_id": paneId, "key": "enter"])["ok"] as? Bool, true)

        try waitUntil("PTY received text and run") {
            let content = (try? String(contentsOfFile: outFile, encoding: .utf8)) ?? ""
            return content.contains("HELLO_TEXT") && content.contains("HELLO_RUN")
        }

        // events stream receives hello + backlog + live agent_state.
        let evFd = try openControlRaw(["action": "events", "backlog": true], halfClose: false)
        let helloLine = try XCTUnwrap(readLine(from: evFd))
        let helloObj = try XCTUnwrap(JSONSerialization.jsonObject(with: helloLine) as? [String: Any])
        XCTAssertEqual(helloObj["type"] as? String, "hello")
        // Times say they're UTC.
        XCTAssertTrue(try XCTUnwrap(helloObj["at"] as? String).hasSuffix("Z"))
        let backlogLine = try XCTUnwrap(readLine(from: evFd))
        let backlogObj = try XCTUnwrap(JSONSerialization.jsonObject(with: backlogLine) as? [String: Any])
        XCTAssertEqual(backlogObj["type"] as? String, "agent_state")
        XCTAssertEqual(backlogObj["state"] as? String, "working")

        // wait_agent_status blocks until hook flips state to done.
        let waitFd = try openControlRaw([
            "action": "wait_agent_status",
            "pane_id": paneId,
            "status": "done",
            "timeout_ms": 3000,
        ], halfClose: true)
        usleep(50_000)
        XCTAssertEqual(try sendControl(["action": "agent_status", "pane_id": paneId, "status": "done", "protocol_version": 2])["ok"] as? Bool, true)
        let waitLine = try XCTUnwrap(readLine(from: waitFd))
        let waitObj = try XCTUnwrap(JSONSerialization.jsonObject(with: waitLine) as? [String: Any])
        XCTAssertEqual(waitObj["ok"] as? Bool, true)
        XCTAssertEqual((waitObj["result"] as? [String: Any])?["matched"] as? Bool, true)

        // Live event arrived on events stream.
        let liveLine = try XCTUnwrap(readLine(from: evFd))
        let liveObj = try XCTUnwrap(JSONSerialization.jsonObject(with: liveLine) as? [String: Any])
        XCTAssertEqual(liveObj["state"] as? String, "done")

        // Approval list / accept / reject (including via cortland-ctl) with no window.
        let targetFile = root.appendingPathComponent("a.txt").path
        let diff1 = try openControlRaw([
            "action": "show_diff",
            "pane_id": paneId,
            "path": targetFile,
            "old": "old1\n",
            "new": "new1\n",
        ], halfClose: false)
        let diff2 = try openControlRaw([
            "action": "show_diff",
            "pane_id": paneId,
            "path": targetFile,
            "old": "old2\n",
            "new": "new2\n",
        ], halfClose: false)

        var approvalIds: [Int] = []
        try waitUntil("2 approvals parked") {
            let list = try self.sendControl(["action": "approval_list"])
            let items = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            approvalIds = items.compactMap { $0["id"] as? Int }
            return approvalIds.count == 2
        }

        // Accept first via cortland-ctl, reject second via cortland-ctl.
        XCTAssertEqual(try runCortlandCtl(["approval", "accept", "\(approvalIds[0])"]).exitCode, 0)
        let reply1 = try XCTUnwrap(readLine(from: diff1).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(reply1["ok"] as? Bool, true)
        XCTAssertEqual(reply1["accepted"] as? Bool, true)

        XCTAssertEqual(try runCortlandCtl(["approval", "reject", "\(approvalIds[1])"]).exitCode, 0)
        let reply2 = try XCTUnwrap(readLine(from: diff2).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(reply2["ok"] as? Bool, true)
        XCTAssertEqual(reply2["accepted"] as? Bool, false)
    }

    func testOscAgentStatusInOutputUpdatesDaemonState() throws {
        try startDaemon()

        let paneId = "55555555-6666-4777-8888-999999999999"
        let gate = root.appendingPathComponent("go").path
        let script = """
            printf '\\033]666;vte.ext.cortland.agent=bu'; sleep 0.15; \
            printf 'sy\\033\\\\'; \
            while [ ! -e '\(gate)' ]; do sleep 0.05; done; \
            printf '\\033]666;vte.ext.cortland.agent=done\\033\\\\'; exec sleep 30
            """
        _ = try spawnDaemonSession(paneId: paneId, program: "/bin/sh", args: ["-c", script])

        func stateOfPane() throws -> String {
            let list = try sendControl(["action": "agent_list"])
            let agents = (list["result"] as? [String: Any])?["agents"] as? [[String: Any]] ?? []
            return agents.first(where: { $0["pane_id"] as? String == paneId })?["state"] as? String ?? "idle"
        }

        try waitUntil("OSC 666 split sequence transitions to working") {
            try stateOfPane() == "working"
        }
        try Data().write(to: URL(fileURLWithPath: gate))
        try waitUntil("OSC 666 transitions to done") {
            try stateOfPane() == "done"
        }
    }

    // MARK: - 3. Parked approval survives detach and is never accepted on disconnect or daemon exit

    @MainActor
    func testParkedApprovalSurvivesDetachAndNeverAcceptedOnDisconnectOrDaemonExit() throws {
        try startDaemon()

        let paneId = "22222222-3333-4444-8555-666666666666"
        _ = try spawnDaemonSession(paneId: paneId)

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, timeout: 2.0))

        let fileA = root.appendingPathComponent("a.swift").path
        let fileB = root.appendingPathComponent("b.swift").path
        let diffA = try openControlRaw([
            "action": "show_diff",
            "pane_id": paneId,
            "path": fileA,
            "old": "a\n",
            "new": "b\n",
        ], halfClose: false)
        let diffB = try openControlRaw([
            "action": "show_diff",
            "pane_id": paneId,
            "path": fileB,
            "old": "c\n",
            "new": "d\n",
        ], halfClose: false)

        try waitUntil("2 approvals parked") {
            let list = try self.sendControl(["action": "approval_list"])
            let items = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            return items.count == 2
        }

        // Window detaches: both parked approvals must survive!
        win.detach()
        usleep(100_000)
        let afterDetach = try sendControl(["action": "approval_list"])
        let afterDetachItems = (afterDetach["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
        XCTAssertEqual(afterDetachItems.count, 2)

        // Hook client B disconnects: withdrawn (never accepted).
        Darwin.close(diffB)
        openFds.removeAll { $0 == diffB }
        try waitUntil("disconnected hook withdrawn") {
            let list = try self.sendControl(["action": "approval_list"])
            let items = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            return items.count == 1
        }

        // Daemon exits via SIGTERM while diffA is still parked: must NEVER accept!
        daemon?.terminate()
        daemon?.waitUntilExit()
        if let replyData = readLine(from: diffA, timeout: 2),
           let replyObj = try? JSONSerialization.jsonObject(with: replyData) as? [String: Any] {
            XCTAssertNotEqual(replyObj["accepted"] as? Bool, true, "Daemon exit must never accept a parked approval")
        }
    }

    // MARK: - 4. Reattach restores state, telemetry, and approvals

    @MainActor
    func testReattachRestoresStateTelemetryAndApprovals() throws {
        try startDaemon()

        let paneId = "33333333-4444-4555-8666-777777777777"
        let sid = try spawnDaemonSession(paneId: paneId)

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path)
        let win1 = DaemonControlClient()
        XCTAssertTrue(win1.attach(launcher: launcher, controlSocketPath: controlSocketPath, timeout: 2.0))

        XCTAssertEqual(try sendControl(["action": "agent_status", "pane_id": paneId, "status": "ready", "protocol_version": 2])["ok"] as? Bool, true)
        let telemetryJSON = "{\"model\":\"claude-opus-4-8\",\"inputTokens\":1000,\"outputTokens\":200,\"cacheReadTokens\":0,\"cacheCreation5mTokens\":0,\"cacheCreation1hTokens\":0,\"assistantResponses\":1,\"userPrompts\":1,\"contextTokens\":1200}"
        XCTAssertEqual(try sendControl(["action": "report_telemetry", "pane_id": paneId, "telemetry": telemetryJSON, "agent": "claude"])["ok"] as? Bool, true)

        let targetFile = root.appendingPathComponent("edit.swift").path
        _ = try openControlRaw([
            "action": "show_diff",
            "pane_id": paneId,
            "path": targetFile,
            "old": "x\n",
            "new": "y\n",
        ], halfClose: false)

        try waitUntil("approval parked") {
            let list = try self.sendControl(["action": "approval_list"])
            return ((list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []).count == 1
        }

        win1.detach()

        // While detached, hook flips state to busy -> working.
        XCTAssertEqual(try sendControl(["action": "agent_status", "pane_id": paneId, "status": "busy", "protocol_version": 2])["ok"] as? Bool, true)

        // Window 2 reattaches and immediately sees working state, telemetry, and parked approval.
        let win2 = DaemonControlClient()
        XCTAssertTrue(win2.attach(launcher: launcher, controlSocketPath: controlSocketPath, timeout: 2.0))
        defer { win2.detach() }

        let sessions = win2.snapshot["sessions"]?.objectValue
        let sessSnap = sessions?[sid]?.objectValue
        XCTAssertEqual(sessSnap?["state"]?.stringValue, "working")
        XCTAssertEqual(sessSnap?["hookAuthoritative"]?.boolValue, true)
        XCTAssertEqual(sessSnap?["telemetry"]?.objectValue?["model"]?.stringValue, "claude-opus-4-8")
        let approvals = win2.snapshot["approvals"]?.arrayValue ?? []
        XCTAssertEqual(approvals.count, 1)
        XCTAssertEqual(approvals.first?.objectValue?["path"]?.stringValue, ApprovalPolicy.canonical(targetFile))
        XCTAssertEqual(approvals.first?.objectValue?["reason"]?.stringValue, "ask_mode", "the card says why")

        // PTY Attach also carries agentState on Attached (0x06).
        let ptyFd = try DaemonSocket.connect(socketPath)
        defer { Darwin.close(ptyFd) }
        var dec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: ptyFd)
        _ = try readDaemonMessage(from: ptyFd, decoder: &dec)
        try sendDaemonMessage(.attach(AttachRequest(sessionId: sid, cols: 80, rows: 24)), to: ptyFd)
        guard case .attached(let attached)? = try readDaemonMessage(from: ptyFd, decoder: &dec) else {
            return XCTFail("Expected Attached reply")
        }
        XCTAssertEqual(attached.agentState?.state, "working")
        XCTAssertEqual(attached.agentState?.hookAuthoritative, true)
    }

    // MARK: - 5. Forwarding and no_window on detach and mid-request window death

    @MainActor
    func testForwardingAndNoWindowOnDetachAndMidRequestDeath() throws {
        try startDaemon()

        // Detached: forwarded command returns no_window: true.
        let detachedResp = try sendControl(["action": "new_tab"])
        XCTAssertEqual(detachedResp["ok"] as? Bool, false)
        XCTAssertEqual(detachedResp["error"] as? String, "No window attached")
        XCTAssertEqual(detachedResp["no_window"] as? Bool, true)

        // Attached: ForwardRequest -> ForwardResponse round-trips.
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, timeout: 2.0))

        var shouldRespond = true
        let gotMidRequest = expectation(description: "window received mid-request")
        win.onForwardRequest = { [weak win] req in
            if shouldRespond {
                win?.sendForwardResponse(reqId: req.reqId, response: ["ok": .bool(true), "result": .object(["text": .string("forwarded-ok")])])
            } else {
                gotMidRequest.fulfill()
            }
        }

        let fwdExpectation = expectation(description: "forwarded reply arrived")
        var fwdReply: [String: Any] = [:]
        DispatchQueue.global().async {
            fwdReply = (try? self.sendControl(["action": "new_tab"])) ?? [:]
            fwdExpectation.fulfill()
        }
        wait(for: [fwdExpectation], timeout: 3.0)
        XCTAssertEqual(fwdReply["ok"] as? Bool, true)
        XCTAssertEqual((fwdReply["result"] as? [String: Any])?["text"] as? String, "forwarded-ok")

        // Window dies mid-request: waiting control client gets no_window: true.
        shouldRespond = false
        let deathExpectation = expectation(description: "mid-request death reply")
        var deathReply: [String: Any] = [:]
        DispatchQueue.global().async {
            deathReply = (try? self.sendControl(["action": "new_tab"])) ?? [:]
            deathExpectation.fulfill()
        }
        wait(for: [gotMidRequest], timeout: 3.0)
        win.detach()
        wait(for: [deathExpectation], timeout: 3.0)
        XCTAssertEqual(deathReply["ok"] as? Bool, false)
        XCTAssertEqual(deathReply["error"] as? String, "No window attached")
        XCTAssertEqual(deathReply["no_window"] as? Bool, true)
    }

    // MARK: - 6. session_opened and session_exited StateEvents

    @MainActor
    func testSessionOpenedAndSessionExitedStateEvents() throws {
        try startDaemon()

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, timeout: 2.0))
        defer { win.detach() }

        let openedExp = expectation(description: "session_opened")
        let exitedExp = expectation(description: "session_exited")
        var openedSid: String?
        var exitCode: Int?

        win.onStateEvent = { ev in
            switch ev["kind"]?.stringValue {
            case "session_opened":
                openedSid = ev["sessionId"]?.stringValue
                openedExp.fulfill()
            case "session_exited":
                exitCode = ev["exitCode"]?.intValue
                exitedExp.fulfill()
            default:
                break
            }
        }

        let paneId = "44444444-5555-4666-8777-888888888888"
        let sid = try spawnDaemonSession(paneId: paneId, program: "/bin/sh", args: ["-c", "exit 7"])
        wait(for: [openedExp, exitedExp], timeout: 5.0)
        XCTAssertEqual(openedSid, sid)
        XCTAssertEqual(exitCode, 7)
    }

    // MARK: - 7. Fallback: old daemon, no daemon, silent daemon

    @MainActor
    func testFallbackOldDaemonNoDaemonAndSilentDaemon() throws {
        // (a) No daemon (missing socket + nonexistent binary).
        let missingLauncher = DaemonLauncher(
            socketPath: root.appendingPathComponent("missing.sock").path,
            binaryPath: root.appendingPathComponent("no-such-binary").path
        )
        let clientNoDaemon = DaemonControlClient()
        let t0 = Date()
        XCTAssertFalse(clientNoDaemon.attach(launcher: missingLauncher, timeout: 0.5))
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)

        // (b) Old Step-1 v2 daemon: answers HelloAck(v2), rejects WindowAttach with Error("unknown frame type").
        let oldSock = root.appendingPathComponent("old.sock").path
        let oldListen = try bindTestSocket(at: oldSock)
        defer { Darwin.close(oldListen) }
        DispatchQueue.global().async {
            let cfd = accept(oldListen, nil, nil)
            guard cfd >= 0 else { return }
            defer { Darwin.close(cfd) }
            var dec = DaemonFrameDecoder()
            _ = try? self.readDaemonMessage(from: cfd, decoder: &dec, timeout: 2)
            try? self.sendDaemonMessage(.helloAck(HelloAck(serverVersion: 2, ok: true, text: "old")), to: cfd)
            _ = try? self.readDaemonMessage(from: cfd, decoder: &dec, timeout: 2)
            try? self.sendDaemonMessage(.error("unknown frame type"), to: cfd)
            usleep(500_000)
        }
        let oldClient = DaemonControlClient()
        let t1 = Date()
        XCTAssertFalse(oldClient.attach(
            launcher: DaemonLauncher(socketPath: oldSock, binaryPath: "/nonexistent"),
            timeout: 2.0
        ))
        XCTAssertLessThan(Date().timeIntervalSince(t1), 1.0)
        XCTAssertTrue(oldClient.lastError?.contains("unknown frame type") == true)

        // (c) Silent daemon: accepts connection and never writes back -> bounded timeout.
        let silentSock = root.appendingPathComponent("silent.sock").path
        let silentListen = try bindTestSocket(at: silentSock)
        defer { Darwin.close(silentListen) }
        DispatchQueue.global().async {
            let cfd = accept(silentListen, nil, nil)
            guard cfd >= 0 else { return }
            usleep(1_000_000)
            Darwin.close(cfd)
        }
        let silentClient = DaemonControlClient()
        let t2 = Date()
        XCTAssertFalse(silentClient.attach(
            launcher: DaemonLauncher(socketPath: silentSock, binaryPath: "/nonexistent"),
            timeout: 0.35
        ))
        let elapsed = Date().timeIntervalSince(t2)
        XCTAssertGreaterThanOrEqual(elapsed, 0.25)
        XCTAssertLessThan(elapsed, 1.5)
    }

    // MARK: - 8. Window never unlinks a control socket cortlandd owns

    func testWindowNeverUnlinksDaemonOwnedControlSocket() throws {
        try startDaemon()

        let ipc = IPCServer(socketURL: URL(fileURLWithPath: controlSocketPath))
        XCTAssertFalse(ipc.start(), "IPCServer must refuse to take over a live cortlandd control socket")
        XCTAssertFalse(ipc.listening)
        ipc.stop()

        // cortlandd's control socket must still exist and answer ping!
        XCTAssertTrue(FileManager.default.fileExists(atPath: controlSocketPath))
        let ping = try sendControl(["action": "ping"])
        XCTAssertEqual(ping["ok"] as? Bool, true)
    }

    // MARK: - 9. Idle exit rules

    func testIdleExitRules() throws {
        // Part A: control-socket subscriber (events) does NOT keep cortlandd alive.
        try startDaemon(idleTimeoutMs: 250)
        let evFd = try openControlRaw(["action": "events", "backlog": true], halfClose: false)
        _ = readLine(from: evFd, timeout: 2)
        try waitUntil("cortlandd idle-exits despite open events subscriber", timeout: 3.0) {
            self.daemon?.isRunning == false
        }
        daemon = nil

        // Part B: a parked approval DOES keep cortlandd alive past idle timeout;
        // once resolved, cortlandd idle-exits.
        try startDaemon(idleTimeoutMs: 250)
        let targetFile = root.appendingPathComponent("idle.txt").path
        let diffFd = try openControlRaw([
            "action": "show_diff",
            "path": targetFile,
            "old": "1\n",
            "new": "2\n",
        ], halfClose: false)
        var approvalId = 0
        try waitUntil("approval parked") {
            let list = try self.sendControl(["action": "approval_list"])
            let items = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            approvalId = items.first?["id"] as? Int ?? 0
            return approvalId > 0
        }
        // Wait longer than idleTimeoutMs (250ms): daemon MUST stay alive.
        usleep(450_000)
        XCTAssertEqual(daemon?.isRunning, true, "Parked approval must keep cortlandd alive")

        // Resolve approval -> daemon now idle-exits.
        XCTAssertEqual(try sendControl(["action": "approval_resolve", "id": approvalId, "accepted": false])["ok"] as? Bool, true)
        _ = readLine(from: diffFd, timeout: 2)
        try waitUntil("cortlandd idle-exits after parked approval resolved", timeout: 3.0) {
            self.daemon?.isRunning == false
        }
    }

    // MARK: - Window-side integration tests (Review items 1-9)

    @MainActor
    private final class TestWindowHost: AutomationHost {
        var automationTabs: [TabModel]
        var activeAutomationTabID: UUID? { automationTabs.first?.id }
        let controller: PaneSplitController
        var telemetryRates: [String: TelemetryRate] = TelemetryRates.defaults
        var shouldAutoApproveEdits = false
        var approvalConfig = ApprovalConfig()
        var automationWindow: NSWindow? = nil

        init(tab: TabModel, controller: PaneSplitController) {
            self.automationTabs = [tab]
            self.controller = controller
        }

        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) {}
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    @MainActor
    private func makeWindowCoordinator(panes: [PaneModel]) -> (TestWindowHost, AutomationCoordinator, TabModel, PaneSplitController) {
        let controller = PaneSplitController(config: Config())
        _ = controller.view
        let tab = TabModel()
        tab.title = "test-tab"
        tab.panes = panes
        tab.activePaneIndex = 0
        controller.rebuildSplitView(for: tab)
        let host = TestWindowHost(tab: tab, controller: controller)
        let coordinator = AutomationCoordinator(host: host)
        return (host, coordinator, tab, controller)
    }

    @MainActor
    private func pumpMainRunLoop(seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    func testWindowApprovalModeReloadAndCorruptConfigFailsToAsk() throws {
        try "[approval]\nmode = \"auto\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()

        let pane = PaneModel()
        let (_, coordinator, _, _) = makeWindowCoordinator(panes: [pane])
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }

        // The pane's project: HOME is `root`, which is never one.
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let paneId = pane.id.uuidString.lowercased()
        _ = try spawnDaemonSession(paneId: paneId, cwd: project.path)
        let targetFile = project.appendingPathComponent("mode.txt").path
        // Starts in auto mode -> accepted silently.
        let r1 = try sendControl(["action": "show_diff", "pane_id": paneId, "path": targetFile, "old": "a\n", "new": "b\n"])
        XCTAssertEqual(r1["ok"] as? Bool, true)
        XCTAssertEqual(r1["accepted"] as? Bool, true)

        // Switch config to ask and notify daemon -> next show_diff must park!
        try "[approval]\nmode = \"ask\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        coordinator.notifyDaemonConfigReload()
        pumpMainRunLoop(seconds: 0.1)

        let parkedFd = try openControlRaw(["action": "show_diff", "pane_id": paneId, "path": targetFile, "old": "a\n", "new": "c\n"], halfClose: false)
        var parkedId = 0
        try waitUntil("edit parks after switching auto to ask") {
            let list = try self.sendControl(["action": "approval_list"])
            let items = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            parkedId = items.first?["id"] as? Int ?? 0
            return parkedId > 0
        }
        XCTAssertEqual(try sendControl(["action": "approval_resolve", "id": parkedId, "accepted": false])["ok"] as? Bool, true)
        _ = readLine(from: parkedFd, timeout: 2)

        // Toggle session auto-approve on -> accepted silently; toggle off -> parks again.
        coordinator.notifyDaemonSessionAutoApprove(true)
        pumpMainRunLoop(seconds: 0.1)
        let r2 = try sendControl(["action": "show_diff", "pane_id": paneId, "path": targetFile, "old": "a\n", "new": "d\n"])
        XCTAssertEqual(r2["accepted"] as? Bool, true)

        coordinator.notifyDaemonSessionAutoApprove(false)
        pumpMainRunLoop(seconds: 0.1)

        // Corrupt config.toml and reattach -> WindowAttach reloads config and fails closed to Ask!
        try "[approval\nnot valid toml = = =".write(toFile: configPath, atomically: true, encoding: .utf8)
        coordinator.detachDaemonControlClient()
        let win2 = DaemonControlClient()
        XCTAssertTrue(win2.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        defer { win2.detach() }

        let corruptFd = try openControlRaw(["action": "show_diff", "pane_id": paneId, "path": targetFile, "old": "a\n", "new": "e\n"], halfClose: false)
        try waitUntil("corrupt config fails closed to Ask and parks") {
            let list = try self.sendControl(["action": "approval_list"])
            let items = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            return items.count == 1
        }
        Darwin.close(corruptFd)
        openFds.removeAll { $0 == corruptFd }
    }

    @MainActor
    func testWindowAttachedForwardsPaneCommandsAndResolvesWorkerIds() throws {
        try startDaemon()

        let termPane = PaneModel()
        let editorPane = PaneModel()
        let editorURL = root.appendingPathComponent("notes.txt")
        try "hello\n".write(to: editorURL, atomically: true, encoding: .utf8)
        let editorVC = EditorViewController()
        editorPane.paneType = .editor
        editorPane.editorViewController = editorVC

        let (host, coordinator, _, _) = makeWindowCoordinator(panes: [termPane, editorPane])
        defer { _ = host }
        // Register termPane as worker t1abc.1 in the window's WorkerDesk.
        let task = TaskBoard.Task(
            id: "t1abc",
            title: "t",
            request: "r",
            leadPane: UUID(),
            file: root.appendingPathComponent("t1abc.md").path,
            created: Date(),
            workers: [
                TaskBoard.Worker(id: "t1abc.1", paneID: termPane.id, role: "impl", part: "p", doneWhen: "d", command: "sh", status: "working")
            ]
        )
        coordinator.desk.tasks["t1abc"] = task
        _ = try spawnDaemonSession(paneId: termPane.id.uuidString.lowercased())

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }
        pumpMainRunLoop(seconds: 0.1)

        // With window attached, pane_list is forwarded to the window and includes editor panes!
        let listExp = expectation(description: "pane_list")
        var paneListResp: [String: Any] = [:]
        DispatchQueue.global().async {
            paneListResp = (try? self.sendControl(["action": "pane_list"])) ?? [:]
            listExp.fulfill()
        }
        wait(for: [listExp], timeout: 3.0)
        let panes = (paneListResp["result"] as? [String: Any])?["panes"] as? [[String: Any]] ?? []
        XCTAssertEqual(panes.count, 2)
        XCTAssertTrue(panes.contains { ($0["type"] as? String) == "editor" })

        // Worker id t1abc.1 resolves in pane_current (forwarded to window).
        let curExp = expectation(description: "pane_current by worker id")
        var curResp: [String: Any] = [:]
        DispatchQueue.global().async {
            curResp = (try? self.sendControl(["action": "pane_current", "pane_id": "t1abc.1"])) ?? [:]
            curExp.fulfill()
        }
        wait(for: [curExp], timeout: 3.0)
        XCTAssertEqual(curResp["ok"] as? Bool, true)
        XCTAssertEqual((curResp["result"] as? [String: Any])?["pane"].flatMap { ($0 as? [String: Any])?["pane_id"] as? String },
                       termPane.id.uuidString.lowercased())

        // approval_list --pane t1abc.1 resolves worker id in cortlandd (via synced pane_meta).
        let targetFile = root.appendingPathComponent("worker.txt").path
        _ = try openControlRaw([
            "action": "show_diff",
            "pane_id": termPane.id.uuidString.lowercased(),
            "path": targetFile,
            "old": "1\n",
            "new": "2\n",
        ], halfClose: false)
        try waitUntil("approval_list resolves worker id t1abc.1") {
            let resp = try self.sendControl(["action": "approval_list", "pane_id": "t1abc.1"])
            let items = (resp["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            return items.count == 1
        }
    }

    @MainActor
    func testWindowReceivesRawHookTokenGatedAndStaleHelperNotice() throws {
        try startDaemon()

        let pane = PaneModel()
        let vc = TerminalViewController(config: Config())
        pane.terminalViewController = vc
        let (_, coordinator, _, _) = makeWindowCoordinator(panes: [pane])
        _ = try spawnDaemonSession(paneId: pane.id.uuidString.lowercased())

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }

        // First hook: busy (protocol_version 2).
        XCTAssertEqual(try sendControl([
            "action": "agent_status",
            "pane_id": pane.id.uuidString.lowercased(),
            "status": "busy",
            "protocol_version": 2,
        ])["ok"] as? Bool, true)

        // Second hook while already working: gated with stale protocol_version 1.
        // State stays "working", yet StateEvent must still be pushed with raw token "gated"
        // and staleHelper: true!
        let sawGated = expectation(description: "received gated StateEvent")
        let origHandler = win.onStateEvent
        win.onStateEvent = { ev in
            origHandler?(ev)
            if ev["kind"]?.stringValue == "agent_state",
               ev["token"]?.stringValue == "gated",
               ev["staleHelper"]?.boolValue == true {
                sawGated.fulfill()
            }
        }

        XCTAssertEqual(try sendControl([
            "action": "agent_status",
            "pane_id": pane.id.uuidString.lowercased(),
            "status": "gated",
            "protocol_version": 1,
        ])["ok"] as? Bool, true)

        wait(for: [sawGated], timeout: 3.0)
    }

    @MainActor
    func testWindowCommandFinishedResetsHookAuthoritativeStateInDaemon() throws {
        try startDaemon()

        let pane = PaneModel()
        let (_, coordinator, _, _) = makeWindowCoordinator(panes: [pane])
        let sid = try spawnDaemonSession(paneId: pane.id.uuidString.lowercased())

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}

        // Hook puts daemon session into hook-authoritative working state.
        XCTAssertEqual(try sendControl([
            "action": "agent_status",
            "pane_id": pane.id.uuidString.lowercased(),
            "status": "busy",
            "protocol_version": 2,
        ])["ok"] as? Bool, true)

        // Shell command finishes (OSC 133 D) -> window sends command_finished to daemon.
        NotificationCenter.default.post(
            name: .paneCommandStatusChanged,
            object: pane,
            userInfo: ["status": TerminalCommandStatus(exitCode: 0, duration: 1.0)]
        )
        pumpMainRunLoop(seconds: 0.15)
        coordinator.detachDaemonControlClient()

        // Reattach and verify daemon reset state to idle and cleared hookAuthoritative!
        let win2 = DaemonControlClient()
        XCTAssertTrue(win2.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        defer { win2.detach() }
        let sessSnap = win2.snapshot["sessions"]?.objectValue?[sid]?.objectValue
        XCTAssertEqual(sessSnap?["state"]?.stringValue, "idle")
        XCTAssertEqual(sessSnap?["hookAuthoritative"]?.boolValue, false)
    }

    @MainActor
    func testWindowCommandEventReachesControlSocketEventsSubscribers() throws {
        try startDaemon()

        let pane = PaneModel()
        let (host, coordinator, _, _) = makeWindowCoordinator(panes: [pane])
        defer { _ = host }
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }

        // Subscribe on cortlandd's control socket (EventBroadcaster.shared has 0 subscribers).
        let evFd = try openControlRaw(["action": "events", "type": "command", "backlog": false], halfClose: false)
        _ = try XCTUnwrap(readLine(from: evFd, timeout: 2)) // hello

        NotificationCenter.default.post(
            name: .paneCommandStatusChanged,
            object: pane,
            userInfo: ["status": TerminalCommandStatus(exitCode: 42, duration: 0.5)]
        )
        pumpMainRunLoop(seconds: 0.1)

        let line = try XCTUnwrap(readLine(from: evFd, timeout: 3))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        XCTAssertEqual(obj["type"] as? String, "command")
        XCTAssertEqual(obj["pane_id"] as? String, pane.id.uuidString.lowercased())
        XCTAssertEqual(obj["exit_code"] as? Int, 42)
    }

    // MARK: - Auto modes stay inside the pane's project

    /// Whether an edit to `path` waits as a card (it's then approved) rather
    /// than being allowed at once.
    private func editAsks(_ path: String, pane: String?) throws -> Bool {
        var request: [String: Any] = ["action": "show_diff", "path": path, "old": "1\n", "new": "2\n"]
        if let pane { request["pane_id"] = pane }
        let fd = try openControlRaw(request)
        defer {
            Darwin.close(fd)
            openFds.removeAll { $0 == fd }
        }
        var asked = false
        var line: Data?
        try waitUntil("an answer or a card for \(path)") {
            line = self.readLine(from: fd, timeout: 0.05)
            if line != nil { return true }
            let list = try self.sendControl(["action": "approval_list"])
            let cards = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            guard let id = cards.first?["id"] as? Int else { return false }
            asked = true
            XCTAssertEqual(try self.sendControl(["action": "approval_resolve", "id": id, "accepted": true])["ok"] as? Bool, true)
            line = self.readLine(from: fd)
            return true
        }
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(line)) as? [String: Any])
        XCTAssertEqual(reply["accepted"] as? Bool, true, path)
        return asked
    }

    /// A main checkout with a linked worktree inside it, and a folder with no
    /// repository, each with a pane; and a pane in the home folder (`root`).
    private func makeProjectPanes() throws -> (main: String, tree: String, plain: String, home: String) {
        for folder in ["repo/.git", "repo/src", "repo/trees/feat/src", "repo-two", "plain", "plain-two"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try "gitdir: \(root.path)/repo/.git/worktrees/feat\n".write(
            toFile: root.path + "/repo/trees/feat/.git", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root.path + "/repo/out", withDestinationPath: "../plain-two")
        let panes = (0..<4).map { _ in UUID().uuidString.lowercased() }
        for (pane, folder) in zip(panes, ["repo/src", "repo/trees/feat/src", "plain", ""]) {
            _ = try spawnDaemonSession(paneId: pane, cwd: root.appendingPathComponent(folder).path)
        }
        return (panes[0], panes[1], panes[2], panes[3])
    }

    @MainActor
    func testTheWindowHearsWhyAnEditWaits() throws {
        try "[approval]\nmode = \"auto\"\nalways_ask = [\".env\"]\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()
        let panes = try makeProjectPanes()
        for (path, pane) in [("/plain/a.txt", panes.main), ("/new.txt", panes.home), ("/repo/.env", panes.main)] {
            _ = try openControlRaw(["action": "show_diff", "pane_id": pane, "path": root.path + path, "old": "a\n", "new": "b\n"],
                                   halfClose: false)
        }
        try waitUntil("3 approvals parked") {
            let list = try self.sendControl(["action": "approval_list"])
            return ((list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []).count == 3
        }
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path),
                                 controlSocketPath: controlSocketPath, timeout: 2.0))
        defer { win.detach() }
        var reasons: [String: ApprovalPolicy.AskReason] = [:]
        for card in (win.snapshot["approvals"]?.arrayValue ?? []).compactMap(\.objectValue) {
            let name = try XCTUnwrap(card["name"]?.stringValue)
            reasons[name] = ApprovalPolicy.AskReason(code: card["reason"]?.stringValue, projectName: card["project"]?.stringValue)
        }
        XCTAssertEqual(reasons, ["a.txt": .outsideProject("repo"), "new.txt": .noProject, ".env": .alwaysAsk])
    }

    func testAutoModesAskOutsideThePanesProject() throws {
        for mode in ["auto", "review"] {
            try "[approval]\nmode = \"\(mode)\"\nauto_allow = [\"\(root.path)/notes/**\"]\nalways_ask = [\".env\"]\n"
                .write(toFile: configPath, atomically: true, encoding: .utf8)
            try startDaemon()
            let panes = try makeProjectPanes()
            func asks(_ path: String, _ pane: String?) throws -> Bool { try editAsks(root.path + path, pane: pane) }

            XCTAssertFalse(try asks("/repo/new.txt", panes.main), mode)
            XCTAssertTrue(try asks("/.zshrc", panes.main), mode)
            XCTAssertTrue(try asks("/repo-two/new.txt", panes.main), mode)
            XCTAssertTrue(try asks("/repo/src/../../plain/new.txt", panes.main), mode)
            XCTAssertTrue(try asks("/repo/out/new.txt", panes.main), "\(mode): a link out of the project")
            XCTAssertTrue(try asks("/repo/.env", panes.main), "\(mode): always_ask")
            XCTAssertFalse(try asks("/notes/new.txt", panes.main), "\(mode): auto_allow")
            // A linked worktree's project is the worktree.
            XCTAssertFalse(try asks("/repo/trees/feat/new.txt", panes.tree), mode)
            XCTAssertTrue(try asks("/repo/new.txt", panes.tree), "\(mode): the main checkout")
            // No repository: the pane's folder.
            XCTAssertFalse(try asks("/plain/new.txt", panes.plain), mode)
            XCTAssertTrue(try asks("/plain-two/new.txt", panes.plain), mode)
            // The home folder is no project, and neither is no pane or a gone one.
            XCTAssertTrue(try asks("/new.txt", panes.home), mode)
            XCTAssertTrue(try asks("/repo/new.txt", nil), mode)
            XCTAssertTrue(try asks("/repo/new.txt", UUID().uuidString.lowercased()), mode)

            daemon?.terminate()
            daemon?.waitUntilExit()
            try FileManager.default.removeItem(at: root.appendingPathComponent("repo"))
        }
    }

    func testProofFolderIsAllowedInAskModeAndTheProjectStillAsks() throws {
        try "[approval]\nmode = \"ask\"\nalways_ask = [\"*.json\"]\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()
        let panes = try makeProjectPanes()
        let folder = try XCTUnwrap(ProofFolder.path(paneID: panes.main))
        XCTAssertFalse(try editAsks(folder + "/proof.json", pane: panes.main))
        XCTAssertFalse(try editAsks(folder + "/notes.txt", pane: panes.main))
        XCTAssertTrue(try editAsks(root.path + "/repo/proof.json", pane: panes.main))
        XCTAssertTrue(try editAsks(folder + "/proof.json", pane: panes.tree), "another pane's folder")
    }

    func testFullAccessAllowsEditsAnywhere() throws {
        try "[approval]\nmode = \"bypass\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()
        let panes = try makeProjectPanes()
        XCTAssertFalse(try editAsks(root.path + "/.zshrc", pane: panes.main))
        XCTAssertFalse(try editAsks(root.path + "/.zshrc", pane: nil))
    }

    @MainActor
    func testAutoApproveToggleAsksOutsideThePanesProject() throws {
        try startDaemon()
        let panes = try makeProjectPanes()
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(
            launcher: DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                     controlSocketPath: controlSocketPath, configPath: configPath),
            controlSocketPath: controlSocketPath, configPath: configPath, sessionAutoApprove: true, timeout: 2.0))
        defer { win.detach() }
        XCTAssertFalse(try editAsks(root.path + "/repo/new.txt", pane: panes.main))
        XCTAssertTrue(try editAsks(root.path + "/repo-two/new.txt", pane: panes.main))
    }

    func testRememberedFolderOutsideTheProjectReleasesOnlyWhatItCovers() throws {
        try "[approval]\nmode = \"auto\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()
        let pane = try makeProjectPanes().main
        func cards() throws -> [[String: Any]] {
            let list = try self.sendControl(["action": "approval_list"])
            return (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
        }
        var fds: [Int32] = []
        for (n, path) in ["/plain/a.txt", "/plain/b.txt", "/repo-two/c.txt"].enumerated() {
            fds.append(try openControlRaw(["action": "show_diff", "pane_id": pane, "path": root.path + path,
                                           "old": "1\n", "new": "2\n"]))
            try waitUntil("\(path) waits") { try cards().count == n + 1 }
        }
        let first = try XCTUnwrap(cards().first { ($0["path"] as? String)?.hasSuffix("a.txt") == true }?["id"] as? Int)
        XCTAssertEqual(try sendControl(["action": "approval_resolve", "id": first, "accepted": true,
                                        "remember": "folder"])["ok"] as? Bool, true)
        for fd in fds.prefix(2) {
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(readLine(from: fd))) as? [String: Any])
            XCTAssertEqual(reply["accepted"] as? Bool, true)
        }
        XCTAssertEqual(try cards().compactMap { ($0["path"] as? String).map { ($0 as NSString).lastPathComponent } }, ["c.txt"])
        XCTAssertEqual(try sendControl(["action": "show_diff", "pane_id": pane, "path": root.path + "/plain/d.txt",
                                        "old": "1\n", "new": "2\n"])["accepted"] as? Bool, true)
    }

    func testWorktreeAutoApproveAndUnscopedSessionGrants() throws {
        try "[approval]\nmode = \"ask\"\nworktree_auto_approve = true\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()

        // Create a linked-worktree directory (.git file pointing to .../worktrees/feat).
        let wtDir = root.appendingPathComponent("wt-feat")
        try FileManager.default.createDirectory(at: wtDir, withIntermediateDirectories: true)
        try "gitdir: /tmp/fake-repo/.git/worktrees/feat\n".write(
            toFile: wtDir.appendingPathComponent(".git").path,
            atomically: true,
            encoding: .utf8
        )

        let paneId = "66666666-7777-4888-8999-aaaaaaaaaaaa"
        let fd = try DaemonSocket.connect(socketPath)
        defer { Darwin.close(fd) }
        var dec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: fd)
        _ = try readDaemonMessage(from: fd, decoder: &dec)
        try sendDaemonMessage(.spawn(SpawnRequest(
            program: "/bin/sh",
            args: ["-c", "exec sleep 30"],
            cwd: wtDir.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)"],
            replaceEnv: true,
            cols: 80,
            rows: 24,
            meta: ["paneId": .string(paneId), "cwd": .string(wtDir.path)]
        )), to: fd)
        _ = try readDaemonMessage(from: fd, decoder: &dec)

        // Inside linked worktree -> auto-approved.
        let insideResp = try sendControl([
            "action": "show_diff",
            "pane_id": paneId,
            "path": wtDir.appendingPathComponent("a.swift").path,
            "old": "1\n",
            "new": "2\n",
        ])
        XCTAssertEqual(insideResp["accepted"] as? Bool, true)

        // Outside linked worktree + unscoped: parks, and remember="file" grants next edit!
        let outsideFile = root.appendingPathComponent("outside.swift").path
        let unscopedFd = try openControlRaw([
            "action": "show_diff",
            "path": outsideFile,
            "old": "1\n",
            "new": "2\n",
        ], halfClose: false)
        var aid = 0
        try waitUntil("unscoped outside edit parks") {
            let list = try self.sendControl(["action": "approval_list"])
            let items = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
            aid = items.first?["id"] as? Int ?? 0
            return aid > 0
        }
        XCTAssertEqual(try sendControl(["action": "approval_resolve", "id": aid, "accepted": true, "remember": "file"])["ok"] as? Bool, true)
        _ = readLine(from: unscopedFd, timeout: 2)

        // Second unscoped edit to same file is now auto-approved by the unscoped session grant.
        let secondResp = try sendControl([
            "action": "show_diff",
            "path": outsideFile,
            "old": "2\n",
            "new": "3\n",
        ])
        XCTAssertEqual(secondResp["accepted"] as? Bool, true)
    }

    @MainActor
    func testDaemonRetriesControlSocketBindOnWindowAttach() throws {
        // 1. Live in-process IPCServer holds controlSocketPath first.
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: controlSocketPath).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let inProcess = IPCServer(socketURL: URL(fileURLWithPath: controlSocketPath))
        XCTAssertTrue(inProcess.start())

        // 2. Start cortlandd with --control-socket -> must NOT steal live socket.
        let p = Process()
        p.executableURL = Self.cortlanddBinary
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath, "--idle-timeout", "30000"]
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        daemon = p
        try waitUntil("daemon socket listens") { DaemonSocket.isControlSocketAlive(self.socketPath) }

        // First WindowAttach sees ownsControlSocket == false.
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win1 = DaemonControlClient()
        XCTAssertFalse(win1.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))

        // 3. In-process IPCServer stops (old window quits).
        inProcess.stop()

        // 4. Next WindowAttach causes cortlandd to retry binding controlSocketPath and succeed!
        let win2 = DaemonControlClient()
        XCTAssertTrue(win2.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        defer { win2.detach() }
        XCTAssertTrue(win2.ownsControlSocket)
        XCTAssertEqual(try sendControl(["action": "ping"])["ok"] as? Bool, true)
    }

    @MainActor
    func testBoundedDiffAndTelemetryResetClearsLogPath() throws {
        // Item 8: large dissimilar diff stays fast (bounded O(N) path).
        let oldBig = (0..<5_000).map { "old-line-\($0)" }.joined(separator: "\n")
        let newBig = (0..<5_000).map { "new-line-\($0)" }.joined(separator: "\n")
        let t0 = Date()
        let diff = TextDiff.diff(old: oldBig, new: newBig)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
        XCTAssertEqual(diff.added, 5_000)
        XCTAssertEqual(diff.removed, 5_000)

        // Item 9: reset_telemetry via StateEvent clears paneSessionLog and paneTelemetry.
        try startDaemon()
        let pane = PaneModel()
        let (_, coordinator, _, _) = makeWindowCoordinator(panes: [pane])
        _ = try spawnDaemonSession(paneId: pane.id.uuidString.lowercased())

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }

        let telJSON = "{\"model\":\"claude-opus-4-8\",\"inputTokens\":100,\"outputTokens\":50,\"cacheReadTokens\":0,\"cacheCreation5mTokens\":0,\"cacheCreation1hTokens\":0,\"assistantResponses\":1,\"userPrompts\":1,\"contextTokens\":150}"
        coordinator.paneSessionLog[pane.id] = "/tmp/fake-session.jsonl"
        XCTAssertEqual(try sendControl([
            "action": "report_telemetry",
            "pane_id": pane.id.uuidString.lowercased(),
            "telemetry": telJSON,
            "agent": "claude",
        ])["ok"] as? Bool, true)
        pumpMainRunLoop(seconds: 0.15)
        XCTAssertNotNil(coordinator.paneTelemetry[pane.id])

        XCTAssertEqual(try sendControl([
            "action": "reset_telemetry",
            "pane_id": pane.id.uuidString.lowercased(),
        ])["ok"] as? Bool, true)
        pumpMainRunLoop(seconds: 0.15)
        XCTAssertNil(coordinator.paneTelemetry[pane.id])
        XCTAssertNil(coordinator.paneSessionLog[pane.id])
    }

    // MARK: - Round 2 review tests

    @MainActor
    func testApprovalCardUUIDStableAcrossPushesAndResolveWorks() throws {
        try startDaemon()

        let pane = PaneModel()
        let (host, coordinator, _, _) = makeWindowCoordinator(panes: [pane])
        defer { _ = host }
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }

        let file1 = root.appendingPathComponent("first.swift").path
        let file2 = root.appendingPathComponent("second.swift").path

        let diff1 = try openControlRaw(["action": "show_diff", "path": file1, "old": "a\n", "new": "b\n"], halfClose: false)
        try waitUntil("first approval arrives in ApprovalQueue") {
            self.pumpMainRunLoop(seconds: 0.02)
            return ApprovalQueue.shared.pending.count == 1
        }
        let firstOriginalID = ApprovalQueue.shared.pending[0].id

        let diff2 = try openControlRaw(["action": "show_diff", "path": file2, "old": "c\n", "new": "d\n"], halfClose: false)
        try waitUntil("second approval arrives in ApprovalQueue") {
            self.pumpMainRunLoop(seconds: 0.02)
            return ApprovalQueue.shared.pending.count == 2
        }
        XCTAssertEqual(ApprovalQueue.shared.pending[0].id, firstOriginalID, "First card UUID must stay stable across pushes")

        // Resolving with the original UUID reaches cortlandd and unblocks diff1.
        ApprovalQueue.shared.resolve(id: firstOriginalID, outcome: ApprovalOutcome(accepted: true, remember: .none))
        pumpMainRunLoop(seconds: 0.1)
        let reply1 = try XCTUnwrap(readLine(from: diff1, timeout: 3).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(reply1["ok"] as? Bool, true)
        XCTAssertEqual(reply1["accepted"] as? Bool, true)

        Darwin.close(diff2)
        openFds.removeAll { $0 == diff2 }
    }

    func testWorktreeAutoApproveParksAfterSessionLeavesWorktree() throws {
        try "[approval]\nmode = \"ask\"\nworktree_auto_approve = true\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()

        let wtDir = root.appendingPathComponent("wt-live")
        try FileManager.default.createDirectory(at: wtDir, withIntermediateDirectories: true)
        try "gitdir: /tmp/fake-repo/.git/worktrees/live\n".write(
            toFile: wtDir.appendingPathComponent(".git").path,
            atomically: true,
            encoding: .utf8
        )

        let paneId = "77777777-8888-4999-8aaa-bbbbbbbbbbbb"
        let fd = try DaemonSocket.connect(socketPath)
        defer { Darwin.close(fd) }
        var dec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: fd)
        _ = try readDaemonMessage(from: fd, decoder: &dec)
        try sendDaemonMessage(.spawn(SpawnRequest(
            program: "/bin/sh",
            args: [],
            cwd: wtDir.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)"],
            replaceEnv: true,
            cols: 80,
            rows: 24,
            meta: ["paneId": .string(paneId), "cwd": .string(wtDir.path)]
        )), to: fd)
        _ = try readDaemonMessage(from: fd, decoder: &dec)

        let wtFile = wtDir.appendingPathComponent("edit.swift").path
        // While shell's live cwd is inside wtDir, edit auto-approves.
        let r1 = try sendControl(["action": "show_diff", "pane_id": paneId, "path": wtFile, "old": "1\n", "new": "2\n"])
        XCTAssertEqual(r1["accepted"] as? Bool, true)

        // Move the shell out of wtDir into root.
        XCTAssertEqual(try sendControl(["action": "pane_send_text", "pane_id": paneId, "text": "cd '\(root.path)'\n"])["ok"] as? Bool, true)
        let canonicalRoot = ApprovalPolicy.canonical(root.path)
        try waitUntil("session live cwd moved out of worktree") {
            let list = try self.sendControl(["action": "pane_list"])
            let panes = (list["result"] as? [String: Any])?["panes"] as? [[String: Any]] ?? []
            guard let cwd = panes.first(where: { $0["pane_id"] as? String == paneId })?["cwd"] as? String else { return false }
            return ApprovalPolicy.canonical(cwd) == canonicalRoot
        }

        // Now that the session left wtDir, an edit inside wtDir must park.
        let parkedFd = try openControlRaw(["action": "show_diff", "pane_id": paneId, "path": wtFile, "old": "2\n", "new": "3\n"], halfClose: false)
        try waitUntil("edit inside worktree parks after session left worktree") {
            let list = try self.sendControl(["action": "approval_list"])
            return ((list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []).count == 1
        }
        Darwin.close(parkedFd)
        openFds.removeAll { $0 == parkedFd }
    }

    @MainActor
    func testGatedEscalationAndInProcessPaneEventsReachControlSocket() throws {
        try startDaemon()

        let inProcessPane = PaneModel()
        let (host, coordinator, _, _) = makeWindowCoordinator(panes: [inProcessPane])
        defer { _ = host }

        let daemonPaneId = "88888888-9999-4aaa-8bbb-cccccccccccc"
        let daemonSid = try spawnDaemonSession(paneId: daemonPaneId)
        let normalHookPaneId = "99999999-aaaa-4bbb-8ccc-dddddddddddd"
        let normalSid = try spawnDaemonSession(paneId: normalHookPaneId)

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }

        let evFd = try openControlRaw(["action": "events", "type": "agent_state", "backlog": false], halfClose: false)
        _ = try XCTUnwrap(readLine(from: evFd, timeout: 2)) // hello

        // 1. Gated hook sets session to working + gated.
        XCTAssertEqual(try sendControl(["action": "agent_status", "pane_id": daemonPaneId, "status": "gated", "protocol_version": 2])["ok"] as? Bool, true)
        let workingLine = try XCTUnwrap(readLine(from: evFd, timeout: 2))
        let workingObj = try XCTUnwrap(JSONSerialization.jsonObject(with: workingLine) as? [String: Any])
        XCTAssertEqual(workingObj["pane_id"] as? String, daemonPaneId)
        XCTAssertEqual(workingObj["state"] as? String, "working")

        // 2. Normal hook-authoritative session: general heuristic_state and gated_escalation must NOT override hooks!
        XCTAssertEqual(try sendControl(["action": "agent_status", "pane_id": normalHookPaneId, "status": "busy", "protocol_version": 2])["ok"] as? Bool, true)
        _ = try XCTUnwrap(readLine(from: evFd, timeout: 2)) // normal working
        win.sendWindowUpdate(["kind": .string("heuristic_state"), "paneId": .string(normalHookPaneId), "state": .string("ready")])
        win.sendWindowUpdate(["kind": .string("gated_escalation"), "paneId": .string(normalHookPaneId)])
        pumpMainRunLoop(seconds: 0.1)

        // 3. Gated session escalates -> moves to ready in daemon and emits agent_state to events subscribers!
        win.sendWindowUpdate(["kind": .string("gated_escalation"), "paneId": .string(daemonPaneId)])
        let readyLine = try XCTUnwrap(readLine(from: evFd, timeout: 2))
        let readyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: readyLine) as? [String: Any])
        XCTAssertEqual(readyObj["pane_id"] as? String, daemonPaneId)
        XCTAssertEqual(readyObj["state"] as? String, "ready")

        // 4. In-process pane (no daemon session) emits agent_state to control-socket subscribers once!
        inProcessPane.agentState = .working
        NotificationCenter.default.post(name: .paneAgentStateChanged, object: inProcessPane)
        pumpMainRunLoop(seconds: 0.1)
        let inProcLine = try XCTUnwrap(readLine(from: evFd, timeout: 2))
        let inProcObj = try XCTUnwrap(JSONSerialization.jsonObject(with: inProcLine) as? [String: Any])
        XCTAssertEqual(inProcObj["pane_id"] as? String, inProcessPane.id.uuidString.lowercased())
        XCTAssertEqual(inProcObj["state"] as? String, "working")

        // Verify daemon persisted ready for gated session and still working for non-gated session.
        coordinator.detachDaemonControlClient()
        let win2 = DaemonControlClient()
        XCTAssertTrue(win2.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        defer { win2.detach() }
        XCTAssertEqual(win2.snapshot["sessions"]?.objectValue?[daemonSid]?.objectValue?["state"]?.stringValue, "ready")
        XCTAssertEqual(win2.snapshot["sessions"]?.objectValue?[normalSid]?.objectValue?["state"]?.stringValue, "working")
    }

    @MainActor
    func testControlCharacterBodiesOverWireTruncateInsteadOfDroppingFrame() throws {
        try startDaemon()

        let pane = PaneModel()
        let (host, coordinator, _, _) = makeWindowCoordinator(panes: [pane])
        defer { _ = host }
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }

        // 1.5 MiB of 0x01 control chars in old and 1.5 MiB in new:
        // raw = 3 MiB, JSON-escaped (\u0001 = 6 bytes each) = 18 MiB > maxFrameSize (16 MiB).
        // Send two separate 1.2 MiB approvals (each < 16 MiB control request cap) whose
        // combined JSON-escaped snapshot exceeds 12 MiB (and 16 MiB).
        let ctrlBody = String(repeating: "\u{0001}", count: 1_200_000)
        let file1 = root.appendingPathComponent("ctrl1.bin").path
        let file2 = root.appendingPathComponent("ctrl2.bin").path
        let diff1 = try openControlRaw(["action": "show_diff", "path": file1, "old": ctrlBody, "new": "x"], halfClose: false)
        let diff2 = try openControlRaw(["action": "show_diff", "path": file2, "old": ctrlBody, "new": "y"], halfClose: false)

        // Both cards must arrive in the window with truncated: true and empty bodies (never dropped!).
        try waitUntil("both oversized control-char approvals arrive truncated") {
            self.pumpMainRunLoop(seconds: 0.05)
            return ApprovalQueue.shared.pending.count == 2
        }
        XCTAssertTrue(ApprovalQueue.shared.pending.allSatisfy { $0.isTruncated && $0.old.isEmpty && $0.new.isEmpty })

        // Reattach WindowAttachAck must also succeed without exceeding maxFrameSize!
        coordinator.detachDaemonControlClient()
        let win2 = DaemonControlClient()
        XCTAssertTrue(win2.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        defer { win2.detach() }
        let snapApprovals = win2.snapshot["approvals"]?.arrayValue ?? []
        XCTAssertEqual(snapApprovals.count, 2)
        XCTAssertEqual(snapApprovals.first?.objectValue?["truncated"]?.boolValue, true)

        Darwin.close(diff1)
        Darwin.close(diff2)
        openFds.removeAll { $0 == diff1 || $0 == diff2 }
    }

    // MARK: - Local test utilities

    private func bindTestSocket(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let rc = DaemonSocket.withAddress(path) { Darwin.bind(fd, $0, $1) }
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(Darwin.listen(fd, 8), 0)
        return fd
    }

    private func runCortlandCtl(_ args: [String]) throws -> (exitCode: Int32, stdout: String) {
        let p = Process()
        p.executableURL = Self.cortlandCtlBinary
        p.arguments = args
        p.environment = [
            "CORTLAND_SOCKET_PATH": controlSocketPath,
            "HOME": root.path,
            "PATH": "/usr/bin:/bin",
        ]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, out)
    }
}

// MARK: - Section 4: status, agent-summary, attention, ping's build

extension DaemonControl2aTests {
    private func runCtlFull(_ args: [String]) throws -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = Self.cortlandCtlBinary
        p.arguments = args
        p.environment = ["CORTLAND_SOCKET_PATH": controlSocketPath, "HOME": root.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    func testCtlStatusAgentSummaryAttentionAndPingWithNoWindow() throws {
        // Not running: the bar's "off" line, and success.
        let off = try runCtlFull(["status"])
        XCTAssertEqual(off.code, 0)
        XCTAssertEqual(off.out, #"{"alt":"off","approvals":0,"attention":0,"class":"off","done":0,"failed":0,"ready":0,"text":"","tooltip":"Cortland isn't running","working":0}"# + "\n")

        try startDaemon()
        XCTAssertEqual(try runCtlFull(["status"]).out,
                       #"{"alt":"idle","approvals":0,"attention":0,"class":"idle","done":0,"failed":0,"ready":0,"text":"","tooltip":"No agents running","working":0}"# + "\n")

        let paneId = "11111111-2222-4333-8444-555555555555"
        _ = try spawnDaemonSession(paneId: paneId)
        XCTAssertEqual(try sendControl(["action": "agent_status", "pane_id": paneId, "status": "busy", "protocol_version": 2])["ok"] as? Bool, true)

        let working = try runCtlFull(["status"])
        let line = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(working.out.utf8)) as? [String: Any])
        XCTAssertEqual(line["alt"] as? String, "working")
        XCTAssertEqual(line["text"] as? String, "◐1")
        XCTAssertEqual(line["working"] as? Int, 1)
        XCTAssertTrue((line["tooltip"] as? String ?? "").hasPrefix("Working: repo (main) · "), "\(line)")

        // agent-summary: agent_list's fields and the directory.
        let summary = try runCtlFull(["agent-summary"])
        XCTAssertEqual(summary.code, 0, summary.err)
        let agents = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(summary.out.utf8)) as? [[String: Any]])
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents.first?["pane_id"] as? String, paneId)
        XCTAssertEqual(agents.first?["state"] as? String, "working")
        XCTAssertEqual(agents.first?["tab"] as? String, "repo (main)")
        XCTAssertEqual((agents.first?["cwd"] as? String).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       root.resolvingSymlinksInPath().path)
        let one = try runCtlFull(["agent-summary", paneId])
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(one.out.utf8)) as? [[String: Any]])?.count, 1)
        let missing = try runCtlFull(["agent-summary", "00000000-0000-4000-8000-000000000000"])
        XCTAssertEqual(missing.code, 1)
        XCTAssertEqual(missing.err, "Pane not found\n")

        // attention needs a window.
        let attention = try runCtlFull(["attention"])
        XCTAssertEqual(attention.code, 1)
        XCTAssertEqual(attention.err, "No window attached\n")

        // ping names the build.
        let ping = try sendControl(["action": "ping"])
        XCTAssertFalse(((ping["result"] as? [String: Any])?["build_id"] as? String ?? "").isEmpty, "\(ping)")
    }

    /// `status --follow` says "off" while Cortland isn't running, keeps
    /// trying, and prints a line when it starts and when an agent changes.
    func testCtlStatusFollowPrintsALinePerChange() throws {
        let ctl = Process()
        ctl.executableURL = Self.cortlandCtlBinary
        ctl.arguments = ["status", "--follow"]
        ctl.environment = ["CORTLAND_SOCKET_PATH": controlSocketPath, "HOME": root.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        ctl.standardOutput = out
        let lines = LineCollector(out)
        try ctl.run()
        defer { ctl.terminate(); ctl.waitUntilExit() }

        try waitUntil("the off line") { lines.lines.count == 1 }
        XCTAssertTrue(lines.lines[0].contains(#""alt":"off""#))

        try startDaemon()
        try waitUntil("the idle line once cortlandd answers", timeout: 8) { lines.lines.count == 2 }
        XCTAssertTrue(lines.lines[1].contains(#""alt":"idle""#))

        let paneId = "11111111-2222-4333-8444-555555555555"
        _ = try spawnDaemonSession(paneId: paneId)
        usleep(300_000)
        XCTAssertEqual(try sendControl(["action": "agent_status", "pane_id": paneId, "status": "ready", "protocol_version": 2])["ok"] as? Bool, true)
        try waitUntil("a line for the agent that needs you", timeout: 3) { lines.lines.count == 3 }
        XCTAssertTrue(lines.lines[2].contains(#""alt":"attention""#), lines.lines[2])
        XCTAssertTrue(lines.lines[2].contains(#""text":"●1""#), lines.lines[2])
    }

    /// With a window attached, cortlandd hands agent_summary and
    /// focus_attention to it, so the summary has what the window knows.
    @MainActor
    func testWindowAnswersAgentSummaryAndAttentionThroughDaemon() throws {
        try startDaemon()
        let pane = PaneModel()
        pane.sessionTitle = "Ship the parser"
        pane.agentState = .ready
        let (host, coordinator, _, _) = makeWindowCoordinator(panes: [pane])
        defer { _ = host }
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coordinator.attachDaemonControlClient(win) {}
        defer { coordinator.detachDaemonControlClient() }
        pumpMainRunLoop(seconds: 0.1)

        func ask(_ request: [String: Any]) -> [String: Any] {
            let done = expectation(description: "\(request)")
            nonisolated(unsafe) var reply: [String: Any] = [:]
            DispatchQueue.global().async {
                reply = (try? self.sendControl(request)) ?? [:]
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
            return reply
        }
        let summary = ask(["action": "agent_summary"])
        let agents = (summary["result"] as? [String: Any])?["agents"] as? [[String: Any]] ?? []
        XCTAssertEqual(agents.count, 1, "\(summary)")
        XCTAssertEqual(agents.first?["title"] as? String, "Ship the parser")
        XCTAssertEqual(agents.first?["state"] as? String, "ready")

        let attention = ask(["action": "focus_attention"])
        XCTAssertEqual(attention["ok"] as? Bool, true, "\(attention)")
        XCTAssertEqual((attention["result"] as? [String: Any])?["pane_id"] as? String, pane.id.uuidString.lowercased())

        let ping = ask(["action": "ping"])
        XCTAssertNotNil((ping["result"] as? [String: Any])?["build_id"] as? String)
    }
}

// MARK: - [shell] and [diff] in config.toml

extension DaemonControl2aTests {
    /// Starts cortlandd with `config` and `home/myshell`, a stand-in shell that
    /// writes its folder and arguments, one per line, to `out`.
    private func startDaemonWithShell(_ config: String) throws {
        let shell = root.appendingPathComponent("myshell")
        try """
        #!/bin/sh
        { pwd -P; printf '%s\\n' "$@"; } > "$HOME/out.part"
        mv "$HOME/out.part" "$HOME/out"
        exec sleep 30

        """.write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        try config.write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()
    }

    /// What the stand-in shell of a pane split from `source` was given.
    private func shellOutput(source: String, command: [String]? = nil, cwd: String? = nil) throws -> [String] {
        let out = root.appendingPathComponent("out").path
        try? FileManager.default.removeItem(atPath: out)
        var request: [String: Any] = ["action": "pane_split", "pane_id": source, "direction": "right"]
        request["command"] = command
        request["cwd"] = cwd
        let reply = try sendControl(request)
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
        try waitUntil("the shell wrote what it was given") { FileManager.default.fileExists(atPath: out) }
        return try String(contentsOfFile: out, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func testAPaneCortlanddStartsRunsTheConfiguredShell() throws {
        try startDaemonWithShell("""
        [shell]
        program = "~/myshell"
        args = ["--one", "two words"]
        """)
        let source = "33333333-4444-4555-8666-777777777701"
        _ = try spawnDaemonSession(paneId: source)
        let folder = "/private" + root.path
        XCTAssertEqual(try shellOutput(source: source), [folder, "--one", "two words"])
        XCTAssertEqual(try shellOutput(source: source, command: ["echo", "hi"]),
                       [folder, "-i", "-c", PaneLaunch.workerLaunchScript, "-myshell", "echo", "hi"])
    }

    func testAPaneCortlanddStartsWithNoFolderStartsInTheDefaultOne() throws {
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try startDaemonWithShell("[shell]\nprogram = \"~/myshell\"\ndefault_cwd = \"~/work\"\n")
        // It was started in no folder, and the process leading its foreground job
        // is gone, so there's none to take from it.
        let source = "33333333-4444-4555-8666-777777777702"
        _ = try spawnDaemonSession(paneId: source, args: ["-c", "set -m; true | { sleep 0.3; touch \"$HOME/ready\"; exec sleep 30; }"],
                                   cwd: "")
        try waitUntil("only the job's second process is left") {
            FileManager.default.fileExists(atPath: self.root.appendingPathComponent("ready").path)
        }
        XCTAssertEqual(try shellOutput(source: source), ["/private" + work.path])
        XCTAssertEqual(try shellOutput(source: source, cwd: root.path), ["/private" + root.path])
    }

    func testAPaneCortlanddStartsWithAMissingShellGetsTheLoginShell() throws {
        try "[shell]\nprogram = \"/no/such/shell\"\nargs = [\"--no-such-option\"]\n"
            .write(toFile: configPath, atomically: true, encoding: .utf8)
        try startDaemon()
        let source = "33333333-4444-4555-8666-777777777703"
        _ = try spawnDaemonSession(paneId: source)
        let reply = try sendControl(["action": "pane_split", "pane_id": source, "direction": "right"])
        let pane = try XCTUnwrap(((reply["result"] as? [String: Any])?["pane"] as? [String: Any])?["pane_id"] as? String)
        let marker = root.appendingPathComponent("ran").path
        _ = try sendControl(["action": "pane_run", "pane_id": pane, "text": "touch \(marker)"])
        try waitUntil("the login shell runs a command", timeout: 15) { FileManager.default.fileExists(atPath: marker) }
        let log = try String(contentsOfFile: root.path + "/Library/Logs/Cortland/cortlandd.log", encoding: .utf8)
        XCTAssertTrue(log.contains("\"/no/such/shell\" isn't an executable file"), log)
    }

    @MainActor
    func testAPaneCortlanddStartsLoadsTheShellIntegration() throws {
        try ShellIntegration.installIntegration(home: root.path)
        try "echo \"$options[login] ${+functions[codex]} ${ZDOTDIR-unset}\" > ~/loaded\n"
            .write(to: root.appendingPathComponent(".zlogin"), atomically: true, encoding: .utf8)
        let loaded = root.appendingPathComponent("loaded").path
        let source = "33333333-4444-4555-8666-777777777704"
        for (setting, wanted) in [("", "on 1 unset\n"), ("integration = false\n", "on 0 unset\n")] {
            try "[shell]\nprogram = \"/bin/zsh\"\n\(setting)".write(toFile: configPath, atomically: true, encoding: .utf8)
            try startDaemon()
            _ = try spawnDaemonSession(paneId: source)
            try? FileManager.default.removeItem(atPath: loaded)
            let reply = try sendControl(["action": "pane_split", "pane_id": source, "direction": "right"])
            XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
            try waitUntil("zsh has started: \(setting)", timeout: 15) { (try? String(contentsOfFile: loaded, encoding: .utf8)) == wanted }
            daemon?.terminate()
            daemon?.waitUntilExit()
        }
    }

    // MARK: - Text typed as a paste

    /// A session whose program turned bracketed paste on (or not), reads keys
    /// raw, and logs each read as a line of JSON.
    private func spawnPasteReader(paneId: String, bracketed: Bool) throws -> () -> [String] {
        let script = root.appendingPathComponent("reader.py")
        let log = root.appendingPathComponent("\(paneId).log")
        try """
        import json, os, sys, tty
        tty.setraw(0)
        log = open(sys.argv[1], "a")
        os.write(1, sys.argv[2].encode().decode("unicode_escape").encode())
        print(json.dumps("ready"), file=log, flush=True)
        while True:
            print(json.dumps(os.read(0, 4096).decode()), file=log, flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        _ = try spawnDaemonSession(paneId: paneId, program: "/usr/bin/python3",
                                   args: [script.path, log.path, bracketed ? "\\x1b[?1049;2004hready" : "ready"])
        func reads() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) as? String
            }
        }
        try waitUntil("the program reads", timeout: 15) { reads() == ["ready"] }
        XCTAssertEqual((try sendControl(["action": "wait_output", "pane_id": paneId, "match": "ready"])["result"]
            as? [String: Any])?["matched"] as? Bool, true)
        return { Array(reads().dropFirst()) }
    }

    func testPaneRunPastesWhenTheProgramAskedThenPressesEnterOnItsOwn() throws {
        try startDaemon()
        let asked = "33333333-4444-4555-8666-777777777704", plain = "33333333-4444-4555-8666-777777777705"
        for (pane, bracketed, typed) in [(asked, true, "\u{1B}[200~hi there\u{1B}[201~"), (plain, false, "hi there")] {
            let reads = try spawnPasteReader(paneId: pane, bracketed: bracketed)
            XCTAssertEqual(try sendControl(["action": "pane_run", "pane_id": pane, "text": "hi there"])["ok"] as? Bool, true)
            try waitUntil("the text, then Enter") { reads() == [typed, "\r"] }
            XCTAssertEqual(reads(), [typed, "\r"])
            // pane_send_text types exactly what it's given.
            _ = try sendControl(["action": "pane_send_text", "pane_id": pane, "text": "as is"])
            try waitUntil("the text alone") { reads().last == "as is" }
        }
    }

    func testAgentMailIsPastedWhenTheAgentAsked() throws {
        try startDaemon()
        let pane = "33333333-4444-4555-8666-777777777706"
        let reads = try spawnPasteReader(paneId: pane, bracketed: true)
        _ = try sendControl(["action": "agent_status", "pane_id": pane, "status": "busy", "protocol_version": 2])
        XCTAssertEqual(try sendControl(["action": "pane_message", "pane_id": pane, "text": "one\ntwo"])["ok"] as? Bool, true)
        try waitUntil("the mail, then Enter") { reads().count == 2 }
        let typed = reads()
        XCTAssertTrue(typed.first?.hasPrefix("\u{1B}[200~<cortland") == true, "\(typed)")
        XCTAssertTrue(typed.first?.hasSuffix("one\ntwo</cortland>\u{1B}[201~") == true, "\(typed)")
        XCTAssertEqual(typed.last, "\r")
    }

    func testContextLinesInCortlanddsApprovalList() throws {
        let old = (1...41).map { "line \($0)\n" }.joined()
        let new = old.replacingOccurrences(of: "line 21\n", with: "changed\n")
        for (config, expected) in [("", 6), ("context_lines = 0", 0), ("context_lines = 3", 6),
                                   ("context_lines = 10", 20), ("context_lines = -1", 0)] {
            try "[diff]\n\(config)\n".write(toFile: configPath, atomically: true, encoding: .utf8)
            try startDaemon()
            _ = try openControlRaw(["action": "show_diff", "path": root.appendingPathComponent("a.txt").path,
                                    "old": old, "new": new])
            var lines: [[String: Any]] = []
            try waitUntil("the edit waits") {
                let list = try self.sendControl(["action": "approval_list"])
                let cards = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
                lines = cards.first?["lines"] as? [[String: Any]] ?? []
                return !cards.isEmpty
            }
            XCTAssertEqual(lines.filter { $0["kind"] as? String == "ctx" }.count, expected, config)
            daemon?.terminate()
            daemon?.waitUntilExit()
        }
    }
}
