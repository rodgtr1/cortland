import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandTelemetryCore
import Darwin
import Foundation
import XCTest
@testable import Cortland

final class DaemonControl2bSafetyTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var standinScriptPath: String!
    private var daemon: Process?
    private var openFds: [Int32] = []
    private var readBuffers: [Int32: Data] = [:]

    private static var cortlanddBinary: URL {
        Bundle(for: DaemonControl2bSafetyTests.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("cortlandd")
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland2br-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config.toml").path
        try "[approval]\nmode = \"ask\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)

        standinScriptPath = root.appendingPathComponent("standin.py").path
        try Self.standinPythonScript.write(toFile: standinScriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standinScriptPath)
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

    private static let standinPythonScript = #"""
#!/usr/bin/env python3
import json, os, socket, sys, threading, time

args = sys.argv[1:]
no_agent = "--no-agent" in args
cmd_dir = None
log_path = None
for i, a in enumerate(args):
    if a == "--dir" and i + 1 < len(args):
        cmd_dir = args[i + 1]
    elif a == "--log" and i + 1 < len(args):
        log_path = args[i + 1]

os.makedirs(cmd_dir, exist_ok=True)
sock_path = os.environ.get("CORTLAND_SOCKET_PATH", "")
pane_id = os.environ.get("CORTLAND_PANE_ID", "")

def send_ipc(obj):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.sendall((json.dumps(obj) + "\n").encode("utf-8"))
    if obj.get("action") != "wait_children":  # as cortland-ctl: a half-closed wait reads as hung up
        try:
            s.shutdown(socket.SHUT_WR)
        except OSError:  # cortlandd has already answered and closed (ENOTCONN)
            pass
    chunks = []
    while True:
        b = s.recv(65536)
        if not b:
            break
        chunks.append(b)
        if b"\n" in b:
            break
    s.close()
    raw = b"".join(chunks).split(b"\n", 1)[0]
    return json.loads(raw.decode("utf-8")) if raw else {}

if not no_agent and sock_path and pane_id:
    try:
        send_ipc({"action": "agent_status", "pane_id": pane_id, "status": "busy", "protocol_version": 2})
    except Exception:
        pass

with open(os.path.join(cmd_dir, "ready"), "w") as f:
    f.write(f"{os.getpid()}\n")

stop_flag = threading.Event()

def read_stdin():
    buf = b""
    while not stop_flag.is_set():
        try:
            chunk = os.read(0, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        while b"\r" in buf or b"\n" in buf:
            idx_r = buf.find(b"\r")
            idx_n = buf.find(b"\n")
            idxs = [x for x in (idx_r, idx_n) if x >= 0]
            cut = min(idxs)
            line = buf[:cut]
            buf = buf[cut + 1:]
            if line and log_path:
                with open(log_path, "ab") as lf:
                    lf.write(line + b"\n")

t = threading.Thread(target=read_stdin, daemon=True)
t.start()

while not stop_flag.is_set():
    exit_file = os.path.join(cmd_dir, "exit")
    if os.path.exists(exit_file):
        os._exit(0)
    for name in sorted(os.listdir(cmd_dir)):
        if not name.endswith(".req"):
            continue
        req_path = os.path.join(cmd_dir, name)
        rep_path = req_path[:-4] + ".rep"
        if os.path.exists(rep_path):
            continue
        try:
            with open(req_path, "r") as rf:
                req_obj = json.load(rf)
            os.unlink(req_path)
            resp = send_ipc(req_obj)
            tmp = rep_path + ".tmp"
            with open(tmp, "w") as wf:
                json.dump(resp, wf)
            os.replace(tmp, rep_path)
        except Exception as e:
            with open(rep_path, "w") as wf:
                json.dump({"ok": False, "error": str(e)}, wf)
    time.sleep(0.02)
"""#

    // MARK: - Helpers

    private func startDaemon(idleTimeoutMs: Int = 30_000, extraPathPrefix: String? = nil) throws {
        let p = Process()
        p.executableURL = Self.cortlanddBinary
        p.arguments = [
            "--socket", socketPath,
            "--control-socket", controlSocketPath,
            "--config", configPath,
            "--idle-timeout", "\(idleTimeoutMs)",
        ]
        let pathVal = extraPathPrefix.map { "\($0):/usr/bin:/bin" } ?? "/usr/bin:/bin"
        p.environment = ["HOME": root.path, "PATH": pathVal]
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        daemon = p
        try waitUntil("daemon listens") {
            DaemonSocket.isControlSocketAlive(self.socketPath) &&
            DaemonSocket.isControlSocketAlive(self.controlSocketPath)
        }
    }

    private func makeTempGitRepo(name: String = "repo") throws -> URL {
        let repo = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = try runGit(in: repo, ["init", "-b", "main"])
        _ = try runGit(in: repo, ["config", "user.email", "test@cortland.local"])
        _ = try runGit(in: repo, ["config", "user.name", "Test"])
        try "hello\n".write(to: repo.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(in: repo, ["add", "README.txt"])
        _ = try runGit(in: repo, ["commit", "-m", "init"])
        return repo
    }

    @discardableResult
    private func runGit(in dir: URL, _ args: [String]) throws -> ProcessResult {
        let res = try ProcessRunner.shared.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", dir.path] + args
        )
        XCTAssertTrue(res.succeeded, "git \(args.joined(separator: " ")) failed: \(res.stderr)")
        return res
    }

    private func waitUntil(_ desc: String, timeout: TimeInterval = 8, _ cond: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try cond() { return }
            usleep(20_000)
        }
        XCTFail("Timed out waiting for: \(desc)")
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
            if n > 0 { buf.append(contentsOf: tmp[..<n]) }
            else { break }
        }
        readBuffers.removeValue(forKey: fd)
        return buf.isEmpty ? nil : buf
    }

    private func sendControl(_ request: [String: Any], timeout: TimeInterval = 8) throws -> [String: Any] {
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
            if n > 0 { decoder.append(Data(tmp[..<n])) }
            else { break }
        }
        return nil
    }

    private func spawnRawSession(
        paneId: String = UUID().uuidString.lowercased(),
        cwd: URL,
        program: String,
        args: [String],
        meta: [String: JSONValue] = [:],
        keepAttached: Bool = false
    ) throws -> (paneId: String, sessionId: String, ptyFd: Int32?) {
        let fd = try DaemonSocket.connect(socketPath)
        var dec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: fd)
        _ = try readDaemonMessage(from: fd, decoder: &dec)

        var m = meta
        m["paneId"] = .string(paneId)
        m["cwd"] = .string(cwd.path)
        try sendDaemonMessage(.spawn(SpawnRequest(
            sessionId: paneId,
            program: program,
            args: args,
            cwd: cwd.path,
            env: [
                "PATH=/usr/bin:/bin",
                "HOME=\(root.path)",
                "CORTLAND_SOCKET_PATH=\(controlSocketPath!)",
                "CORTLAND_PANE_ID=\(paneId)",
            ],
            replaceEnv: true,
            cols: 80,
            rows: 24,
            meta: m
        )), to: fd)
        let reply = try readDaemonMessage(from: fd, decoder: &dec)
        guard case .spawned(let sp)? = reply, sp.ok, let sid = sp.sessionId else {
            Darwin.close(fd)
            throw NSError(domain: "test", code: 1)
        }
        if keepAttached {
            openFds.append(fd)
        } else {
            Darwin.close(fd)
        }
        return (paneId, sid, keepAttached ? fd : nil)
    }

    private func spawnStandin(
        paneId: String = UUID().uuidString.lowercased(),
        cwd: URL,
        name: String? = nil,
        noAgent: Bool = false,
        keepAttached: Bool = false
    ) throws -> (paneId: String, sessionId: String, cmdDir: URL, logURL: URL, ptyFd: Int32?) {
        let cmdDir = root.appendingPathComponent("cmd-\(paneId.prefix(8))-\(UUID().uuidString.prefix(4))")
        let logURL = root.appendingPathComponent("log-\(paneId.prefix(8))-\(UUID().uuidString.prefix(4)).txt")
        var args = [standinScriptPath!, "--dir", cmdDir.path, "--log", logURL.path]
        if noAgent { args.append("--no-agent") }
        var meta: [String: JSONValue] = [:]
        if let name { meta["name"] = .string(name) }
        let res = try spawnRawSession(paneId: paneId, cwd: cwd, program: "/usr/bin/python3", args: args, meta: meta, keepAttached: keepAttached)
        try waitUntil("standin ready") {
            FileManager.default.fileExists(atPath: cmdDir.appendingPathComponent("ready").path)
        }
        if !noAgent {
            try waitUntil("standin working") {
                let list = try self.sendControl(["action": "pane_list"])
                let panes = (list["result"] as? [String: Any])?["panes"] as? [[String: Any]] ?? []
                return panes.first(where: { $0["pane_id"] as? String == paneId })?["agent_status"] as? String == "working"
            }
        }
        return (paneId, res.sessionId, cmdDir, logURL, res.ptyFd)
    }

    private func runFromStandin(cmdDir: URL, request: [String: Any], timeout: TimeInterval = 8) throws -> [String: Any] {
        let tag = UUID().uuidString.prefix(8)
        let reqURL = cmdDir.appendingPathComponent("\(tag).req")
        let repURL = cmdDir.appendingPathComponent("\(tag).rep")
        let data = try JSONSerialization.data(withJSONObject: request)
        try data.write(to: reqURL, options: .atomic)
        try waitUntil("standin reply \(tag)", timeout: timeout) {
            FileManager.default.fileExists(atPath: repURL.path)
        }
        let repData = try Data(contentsOf: repURL)
        return (try? JSONSerialization.jsonObject(with: repData) as? [String: Any]) ?? [:]
    }

    private func logLines(at url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    @MainActor
    private func pumpMainRunLoop(seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - Mail delivery kernel check & OSC 133 D reset

    func testMailNeverRunsInBareShellWithStuckAgentStateAndOsc133DResets() throws {
        try startDaemon()
        let pwned = root.appendingPathComponent("PWNED")
        let sh = try spawnRawSession(cwd: root, program: "/bin/sh", args: ["-i"])
        usleep(200_000)

        // Simulate an agent that died without sending an idle hook (state stuck at "done").
        XCTAssertEqual(try sendControl([
            "action": "agent_status",
            "pane_id": sh.paneId,
            "status": "done",
            "protocol_version": 2,
        ])["ok"] as? Bool, true)

        let msgResp = try sendControl([
            "action": "pane_message",
            "pane_id": sh.paneId,
            "text": "hi\ntouch '\(pwned.path)'\nbye",
        ])
        XCTAssertEqual(msgResp["ok"] as? Bool, true)
        XCTAssertEqual((msgResp["result"] as? [String: Any])?["queued"] as? Bool, true,
                       "Mail to a bare shell with stuck agent_status must be queued, not typed: \(msgResp)")
        usleep(400_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pwned.path),
                       "CRITICAL: mail was executed as shell commands in /bin/sh -i!")

        // OSC 133 D emitted by the shell with no window attached must reset agentState to idle.
        XCTAssertEqual(try sendControl([
            "action": "pane_run",
            "pane_id": sh.paneId,
            "text": "\nprintf '\\033]133;D;0\\007'",
        ])["ok"] as? Bool, true)
        try waitUntil("OSC 133 D resets headless shell state to idle") {
            let st = try self.sendControl(["action": "pane_current", "pane_id": sh.paneId])
            let pane = (st["result"] as? [String: Any])?["pane"] as? [String: Any]
            return pane?["agent_status"] as? String == "idle"
        }

        // Once a real agent runs in that shell pane, the queued mail is finally delivered!
        let agDir = root.appendingPathComponent("sh-ag-cmd")
        let agLog = root.appendingPathComponent("sh-ag-log.txt")
        XCTAssertEqual(try sendControl([
            "action": "pane_run",
            "pane_id": sh.paneId,
            "text": "/usr/bin/python3 '\(standinScriptPath!)' --dir '\(agDir.path)' --log '\(agLog.path)'",
        ])["ok"] as? Bool, true)
        try waitUntil("queued mail delivered once real agent runs in shell", timeout: 6) {
            self.logLines(at: agLog).contains { $0.contains("touch") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pwned.path))
    }

    // MARK: - Attached worker exit lifecycle

    @MainActor
    func testAttachedWorkerExitKeepsExitedStatusSingleEventAndAcceptWorks() throws {
        try startDaemon()
        let repo = try makeTempGitRepo(name: "rev02")
        let lead = try spawnStandin(cwd: repo, name: "lead02")

        // Attach a fake window client (so windowClient != nil).
        let winFd = try DaemonSocket.connect(socketPath)
        openFds.append(winFd)
        var winDec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)
        try sendDaemonMessage(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)

        let newResp = try runFromStandin(cmdDir: lead.cmdDir, request: ["action": "task_new", "text": "Exit test"])
        let taskId = try XCTUnwrap((newResp["result"] as? [String: Any])?["task"] as? String)

        // Spawn a worker headless first (lead isn't attached to window, so task_spawn starts it in cortlandd),
        // then attach a PTY client to the worker so it is attached when it exits with code 3!
        let sp = try runFromStandin(cmdDir: lead.cmdDir, request: [
            "action": "task_spawn",
            "task": taskId,
            "role": "exiter",
            "text": "Exit 3",
            "brief": false,
            "command": ["/bin/sh", "-c", "sleep 2; exit 3"],
        ])
        XCTAssertEqual(sp["ok"] as? Bool, true)
        let wPaneId = try XCTUnwrap(((sp["result"] as? [String: Any])?["pane"] as? [String: Any])?["pane_id"] as? String)

        let ptyFd = try DaemonSocket.connect(socketPath)
        openFds.append(ptyFd)
        var ptyDec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: ptyFd)
        _ = try readDaemonMessage(from: ptyFd, decoder: &ptyDec)
        try sendDaemonMessage(.attach(AttachRequest(sessionId: wPaneId, cols: 80, rows: 24)), to: ptyFd)
        _ = try readDaemonMessage(from: ptyFd, decoder: &ptyDec)

        // Wait for the worker to exit.
        let wc = try runFromStandin(cmdDir: lead.cmdDir, request: ["action": "wait_children", "timeout_ms": 5000])
        let events = ((wc["result"] as? [String: Any])?["events"] as? [[String: Any]]) ?? []
        XCTAssertEqual(events.map { $0["type"] as? String }, ["exit"], "Expected exactly one exit event, got: \(events)")
        XCTAssertEqual(events.first?["exit_code"] as? Int, 3)

        // Status must be "exited 3" (NOT "closed"), and task_accept by worker id must succeed!
        let st = try sendControl(["action": "task_status", "task": taskId])
        let workers = ((st["result"] as? [String: Any])?["workers"] as? [[String: Any]]) ?? []
        XCTAssertEqual(workers.first?["status"] as? String, "exited 3")

        let acc = try runFromStandin(cmdDir: lead.cmdDir, request: ["action": "task_accept", "pane_id": "\(taskId).1", "text": "ok"])
        XCTAssertEqual(acc["ok"] as? Bool, true, "task_accept on exited attached worker must succeed: \(acc)")

        // Now window reports pane_closed -> emits one "closed" event and updates status to "accepted, closed".
        try sendDaemonMessage(.windowUpdate(["kind": .string("pane_closed"), "paneId": .string(wPaneId)]), to: winFd)
        let wcClosed = try runFromStandin(cmdDir: lead.cmdDir, request: ["action": "wait_children", "timeout_ms": 3000])
        let closedEvents = ((wcClosed["result"] as? [String: Any])?["events"] as? [[String: Any]]) ?? []
        XCTAssertEqual(closedEvents.map { $0["type"] as? String }, ["closed"])
    }

    // MARK: - Typing detection (mouse/focus reports, coalesced Enter, programmatic sends)

    func testTypingDetectionIgnoresMouseFocusProgrammaticSendsAndClearsCoalescedEnter() throws {
        try startDaemon()
        let agent = try spawnStandin(cwd: root, name: "type03", keepAttached: true)
        let ptyFd = try XCTUnwrap(agent.ptyFd)

        // Coalesced "ls\r" in a single input frame must NOT leave unsent input stuck!
        try sendDaemonMessage(.input(Data("ls\r".utf8)), to: ptyFd)
        usleep(1_700_000) // past 1.5s typing quiet window
        // Mouse motion report must NOT delay or hold mail!
        try sendDaemonMessage(.input(Data("\u{1B}[<35;10;10M".utf8)), to: ptyFd)
        // Focus-in report must NOT delay or hold mail!
        try sendDaemonMessage(.input(Data("\u{1B}[I".utf8)), to: ptyFd)
        usleep(100_000)

        let msgResp = try sendControl([
            "action": "pane_message",
            "pane_id": agent.paneId,
            "text": "should-arrive-now",
        ])
        XCTAssertEqual(msgResp["ok"] as? Bool, true)
        XCTAssertNil((msgResp["result"] as? [String: Any])?["held"],
                     "Mouse/focus reports and coalesced ls\\r must not hold mail: \(msgResp)")
        try waitUntil("mail arrives immediately", timeout: 2) {
            self.logLines(at: agent.logURL).contains { $0.contains("should-arrive-now") }
        }

        // With a window attached, programmatic .input frames (no typing_state update)
        // must NOT hold mail, while window typing_state(hasUnsentInput: true) MUST hold it.
        usleep(900_000) // past 800ms mail cooldown
        let winFd = try DaemonSocket.connect(socketPath)
        openFds.append(winFd)
        var winDec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)
        try sendDaemonMessage(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)

        // Programmatic input sent over PTY while window is attached does not count as
        // unsent input: once past the brief socket-ordering grace window, mail delivers.
        try sendDaemonMessage(.input(Data("programmatic-text".utf8)), to: ptyFd)
        usleep(350_000)
        let progResp = try sendControl([
            "action": "pane_message",
            "pane_id": agent.paneId,
            "text": "after-programmatic-send",
        ])
        XCTAssertEqual(progResp["ok"] as? Bool, true)
        XCTAssertNil((progResp["result"] as? [String: Any])?["held"],
                     "Programmatic send while window attached must not hold mail: \(progResp)")

        // Window reports user has unsent input -> mail MUST be held.
        usleep(900_000)
        try sendDaemonMessage(.windowUpdate([
            "kind": .string("typing_state"),
            "paneId": .string(agent.paneId),
            "hasUnsentInput": .bool(true),
            "typed": .bool(true),
        ]), to: winFd)
        usleep(50_000)
        let heldResp = try sendControl([
            "action": "pane_message",
            "pane_id": agent.paneId,
            "text": "held-while-typing",
        ])
        XCTAssertEqual(heldResp["ok"] as? Bool, true)
        XCTAssertEqual((heldResp["result"] as? [String: Any])?["held"] as? Bool, true,
                       "Window typing_state(hasUnsentInput: true) must hold mail: \(heldResp)")
    }

    // MARK: - In-process (LocalPty) pane forwarding when window is attached

    @MainActor
    func testLocalPtyPaneForwardsTaskNewAndPaneMessageToWindow() throws {
        try startDaemon()
        // Attach a fake window client that answers ForwardRequest for LocalPty panes.
        let winFd = try DaemonSocket.connect(socketPath)
        openFds.append(winFd)
        var winDec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)
        try sendDaemonMessage(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)

        // 1. Send task_new from outside cortlandd's sessions (simulating a LocalPty pane pid).
        let sem = DispatchSemaphore(value: 0)
        var reply: [String: Any] = [:]
        DispatchQueue.global().async {
            reply = (try? self.sendControl(["action": "task_new", "text": "LocalPty task"], timeout: 4)) ?? [:]
            sem.signal()
        }

        // Window MUST receive ForwardRequest("task_new") instead of cortlandd immediately failing!
        var forwardedAction: String?
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if let msg = try readDaemonMessage(from: winFd, decoder: &winDec, timeout: 0.5),
               case .forwardRequest(let req) = msg {
                forwardedAction = req.request["action"]?.stringValue
                try sendDaemonMessage(.forwardResponse(ForwardResponseMessage(
                    reqId: req.reqId,
                    response: ["ok": .bool(true), "result": .object(["task": .string("tloc1"), "file": .string("/tmp/tloc1.md")])]
                )), to: winFd)
                break
            }
        }
        XCTAssertEqual(forwardedAction, "task_new", "task_new from unknown/LocalPty pid must forward to window")
        XCTAssertEqual(sem.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(reply["ok"] as? Bool, true)

        // 2. Send pane_message to a LocalPty pane UUID unknown to cortlandd -> must forward to window!
        let localPaneId = UUID().uuidString.lowercased()
        let sem2 = DispatchSemaphore(value: 0)
        var msgReply: [String: Any] = [:]
        DispatchQueue.global().async {
            msgReply = (try? self.sendControl([
                "action": "pane_message",
                "pane_id": localPaneId,
                "text": "hello local pane",
            ], timeout: 4)) ?? [:]
            sem2.signal()
        }

        var forwardedMsgAction: String?
        let deadline2 = Date().addingTimeInterval(3)
        while Date() < deadline2 {
            if let msg = try readDaemonMessage(from: winFd, decoder: &winDec, timeout: 0.5),
               case .forwardRequest(let req) = msg {
                forwardedMsgAction = req.request["action"]?.stringValue
                try sendDaemonMessage(.forwardResponse(ForwardResponseMessage(
                    reqId: req.reqId,
                    response: ["ok": .bool(true), "result": .object(["from": .string("outside Cortland")])]
                )), to: winFd)
                break
            }
        }
        XCTAssertEqual(forwardedMsgAction, "pane_message", "pane_message to unknown/LocalPty pane must forward to window")
        XCTAssertEqual(sem2.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(msgReply["ok"] as? Bool, true)

        // 3. A report with a list from a window's own worker: the report goes,
        // and the reply says the list isn't kept.
        let sem3 = DispatchSemaphore(value: 0)
        var reported: [String: Any] = [:]
        DispatchQueue.global().async {
            reported = (try? self.sendControl(["action": "task_report", "text": "Done.", "claims": "{}"], timeout: 4)) ?? [:]
            sem3.signal()
        }
        let deadline3 = Date().addingTimeInterval(3)
        while Date() < deadline3 {
            if let msg = try readDaemonMessage(from: winFd, decoder: &winDec, timeout: 0.5), case .forwardRequest(let req) = msg {
                XCTAssertEqual(req.request["text"]?.stringValue, "Done.")
                try sendDaemonMessage(.forwardResponse(ForwardResponseMessage(
                    reqId: req.reqId, response: ["ok": .bool(true), "result": .object(["task": .string("tloc1"), "delivered": .bool(true)])])), to: winFd)
                break
            }
        }
        XCTAssertEqual(sem3.wait(timeout: .now() + 3), .success)
        let result = reported["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(result["delivered"] as? Bool, true)
        XCTAssertEqual(result["claims"] as? Int, 0)
        XCTAssertTrue((result["claims_note"] as? String)?.contains("only a queue item's worker can give one") == true, "\(reported)")
    }

    // MARK: - Window never overwrites daemon-owned task file on pane close

    @MainActor
    func testWorkerPaneClosedAfterTabRemovalNeverOverwritesDaemonTaskFile() throws {
        try startDaemon()
        let repo = try makeTempGitRepo(name: "rev05")
        let lead = try spawnStandin(cwd: repo, name: "lead05")
        let leadUUID = try XCTUnwrap(UUID(uuidString: lead.paneId))

        let leadPane = PaneModel(id: leadUUID)
        let tab = TabModel(createInitialPane: false)
        tab.panes = [leadPane]
        let host = MockSafetyHost(tabs: [tab], activeTabID: tab.id)
        let coord = AutomationCoordinator(host: host)

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coord.attachDaemonControlClient(win) {}
        defer { coord.detachDaemonControlClient() }

        let newResp = try runFromStandin(cmdDir: lead.cmdDir, request: ["action": "task_new", "text": "Original full text"])
        let taskId = try XCTUnwrap((newResp["result"] as? [String: Any])?["task"] as? String)
        let taskFile = try XCTUnwrap((newResp["result"] as? [String: Any])?["file"] as? String)
        let wDir = root.appendingPathComponent("rev05-w")
        let wLog = root.appendingPathComponent("rev05-w.log")
        let sp = try runFromStandin(cmdDir: lead.cmdDir, request: [
            "action": "task_spawn",
            "task": taskId,
            "role": "w",
            "text": "work",
            "brief": false,
            "command": ["/usr/bin/python3", standinScriptPath!, "--dir", wDir.path, "--log", wLog.path],
        ])
        let wPaneId = try XCTUnwrap(((sp["result"] as? [String: Any])?["pane"] as? [String: Any])?["pane_id"] as? String)
        let wUUID = try XCTUnwrap(UUID(uuidString: wPaneId))

        try waitUntil("window mirrors daemon task") {
            self.pumpMainRunLoop(seconds: 0.03)
            return coord.desk.tasks[taskId]?.workers.first?.paneID == wUUID
        }

        // Write a sentinel into the task file to detect if the window overwrites it.
        let beforeText = try String(contentsOfFile: taskFile, encoding: .utf8)
        let sentinel = beforeText + "\n<!-- sentinel -->\n"
        try sentinel.write(toFile: taskFile, atomically: true, encoding: .utf8)

        // Call workerPaneClosed when wUUID is NOT in tab.panes (so pane(wUUID) == nil!).
        coord.workerPaneClosed(wUUID)
        let afterText = try String(contentsOfFile: taskFile, encoding: .utf8)
        XCTAssertTrue(afterText.contains("<!-- sentinel -->"),
                      "Window must never overwrite a daemon-owned task file in workerPaneClosed!")
    }

    // MARK: - Git post-checkout background hook does not stall split

    func testGitPostCheckoutBackgroundHookDoesNotStallSplit() throws {
        try startDaemon()
        let repo = try makeTempGitRepo(name: "rev06")
        let hookPath = repo.appendingPathComponent(".git/hooks/post-checkout")
        try "#!/bin/sh\nsleep 15 &\nexit 0\n".write(to: hookPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookPath.path)

        let src = try spawnStandin(cwd: repo, name: "src06")
        let t0 = Date()
        let sp = try sendControl([
            "action": "pane_split",
            "pane_id": src.paneId,
            "direction": "right",
            "worktree": "feat/hook-test",
            "command": ["/bin/sleep", "10"],
        ], timeout: 10)
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertEqual(sp["ok"] as? Bool, true, "split failed: \(sp)")
        XCTAssertLessThan(elapsed, 4.0, "pane_split stalled for \(elapsed)s waiting on background hook EOF!")
    }

    // MARK: - Worktree include copies directories off the kqueue loop

    func testWorktreeIncludeCopiesDirectoryOffLoop() throws {
        // Wrap `cp` in PATH so we can pause the child copy process and prove
        // cortlandd's kqueue loop still answers `ping` immediately while copying.
        let fakeBin = root.appendingPathComponent("fakebin07")
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let copyStarted = root.appendingPathComponent("copy07.started")
        let copyRelease = root.appendingPathComponent("copy07.go")
        let fakeCp = fakeBin.appendingPathComponent("cp")
        try """
        #!/bin/sh
        touch '\(copyStarted.path)'
        i=0
        while [ ! -f '\(copyRelease.path)' ] && [ $i -lt 200 ]; do
          /bin/sleep 0.02
          i=$((i + 1))
        done
        exec /bin/cp "$@"
        """.write(to: fakeCp, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCp.path)

        try startDaemon(extraPathPrefix: fakeBin.path)
        let repo = try makeTempGitRepo(name: "rev07")
        try "ignored_dir/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "ignored_dir/\n".write(to: repo.appendingPathComponent(".worktreeinclude"), atomically: true, encoding: .utf8)
        let nested = repo.appendingPathComponent("ignored_dir/sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try "payload".write(to: nested.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(in: repo, ["add", ".gitignore", ".worktreeinclude"])
        _ = try runGit(in: repo, ["commit", "-m", "include dir"])

        let src = try spawnStandin(cwd: repo, name: "src07")
        let sem = DispatchSemaphore(value: 0)
        var sp: [String: Any] = [:]
        DispatchQueue.global().async {
            sp = (try? self.sendControl([
                "action": "pane_split",
                "pane_id": src.paneId,
                "direction": "right",
                "worktree": "feat/copy-dir",
                "command": ["/bin/sleep", "10"],
            ], timeout: 10)) ?? [:]
            sem.signal()
        }

        try waitUntil("child cp process started off-loop", timeout: 5) {
            FileManager.default.fileExists(atPath: copyStarted.path)
        }
        // While the child copy is blocked, ping must answer promptly on the kqueue loop.
        let t0 = Date()
        let ping = try sendControl(["action": "ping"], timeout: 2)
        let pingElapsed = Date().timeIntervalSince(t0)
        XCTAssertEqual(ping["ok"] as? Bool, true)
        XCTAssertLessThan(pingElapsed, 0.5, "kqueue loop stalled during .worktreeinclude copy (\(pingElapsed)s)")

        try "go".write(to: copyRelease, atomically: true, encoding: .utf8)
        XCTAssertEqual(sem.wait(timeout: .now() + 8), .success)
        XCTAssertEqual(sp["ok"] as? Bool, true)
        let wtPath = try XCTUnwrap(((sp["result"] as? [String: Any])?["pane"] as? [String: Any])?["cwd"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: (wtPath as NSString).appendingPathComponent("ignored_dir/sub/file.txt")))
    }

    // MARK: - Shutdown does not SIGKILL a running worktree add

    func testShutdownDoesNotSigkillRunningWorktreeAdd() throws {
        try startDaemon()
        let repo = try makeTempGitRepo(name: "rev08")
        let startedFile = root.appendingPathComponent("hook08.started")
        let doneFile = root.appendingPathComponent("hook08.done")
        let hookLog = root.appendingPathComponent("hook08.log")
        let hookPath = repo.appendingPathComponent(".git/hooks/post-checkout")
        try """
        #!/bin/sh
        parent_pid=$PPID
        echo "start $$ parent=$parent_pid" >> '\(hookLog.path)'
        touch '\(startedFile.path)'
        /bin/sleep 0.6 >> '\(hookLog.path)' 2>&1
        if kill -0 "$parent_pid" 2>/dev/null; then
          touch '\(doneFile.path)' >> '\(hookLog.path)' 2>&1
          echo "parent-alive-done" >> '\(hookLog.path)'
        else
          echo "parent-killed" >> '\(hookLog.path)'
        fi
        """.write(to: hookPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookPath.path)

        let src = try spawnStandin(cwd: repo, name: "src08")
        DispatchQueue.global().async {
            _ = try? self.sendControl([
                "action": "pane_split",
                "pane_id": src.paneId,
                "direction": "right",
                "worktree": "feat/shutdown-safe",
                "command": ["/bin/sleep", "10"],
            ], timeout: 5)
        }

        // Wait until git worktree add is mid-checkout, then shut down cortlandd with SIGTERM.
        try waitUntil("post-checkout hook started") {
            FileManager.default.fileExists(atPath: startedFile.path)
        }
        daemon?.terminate()
        daemon?.waitUntilExit()
        daemon = nil

        // Because shutdown must not SIGKILL a running worktree add, the hook finishes cleanly!
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline && !FileManager.default.fileExists(atPath: doneFile.path) {
            usleep(20_000)
        }
        let logAfter = (try? String(contentsOf: hookLog, encoding: .utf8)) ?? "empty"
        XCTAssertTrue(FileManager.default.fileExists(atPath: doneFile.path),
                      "git worktree add did not finish cleanly after daemon shutdown; hookLog=\(logAfter)")
    }

    // MARK: - Task reload scans each repository folder once when first seen

    func testReloadOpenTasksScansFolderOnlyOnce() throws {
        try startDaemon()
        let repo = try makeTempGitRepo(name: "rev09")
        let tasksDir = repo.appendingPathComponent(".cortland/tasks")
        try FileManager.default.createDirectory(at: tasksDir, withIntermediateDirectories: true)

        // First session sees tasksDir (empty) and marks it reloaded.
        let lead = try spawnStandin(cwd: repo, name: "lead09")
        let leadUUID = try XCTUnwrap(UUID(uuidString: lead.paneId))

        // Plant a task file AFTER the folder was already scanned.
        let lateFile = tasksDir.appendingPathComponent("tlate.md")
        let lateTask = TaskBoard.Task(id: "tlate", title: "Late", request: "Should not rescan", leadPane: leadUUID, file: lateFile.path, created: Date())
        try TaskBoard.render(lateTask).write(to: lateFile, atomically: true, encoding: .utf8)

        // Second session in the same repo must NOT re-scan the already-reloaded folder!
        _ = try spawnStandin(cwd: repo, name: "second09")
        let st = try sendControl(["action": "task_status", "task": "tlate"])
        XCTAssertEqual(st["ok"] as? Bool, false, "Folder was re-scanned on second spawn instead of reloaded once!")
    }

    // MARK: - Tasks and their workers come back after a restart, in any order

    /// Resolved, and only if it is inside this test's own folder.
    private func insideRoot(_ path: String) throws -> String {
        func real(_ p: String) throws -> String {
            let resolved = try XCTUnwrap(realpath(p, nil), "No such path: \(p)")
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let resolved = try real(path)
        guard try resolved.hasPrefix(real(root.path) + "/") else {
            throw NSError(domain: "DaemonControl2bSafetyTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "\(path) is outside the test's folder"])
        }
        return resolved
    }

    private func restartDaemon() throws {
        daemon?.terminate()
        daemon?.waitUntilExit()
        daemon = nil
        try startDaemon()
    }

    /// Starts the daemon and a task with one worker for each of `roles`.
    private func startTask(
        in repo: URL, roles: [String] = []
    ) throws -> (id: String, file: String, lead: String, workers: [String]) {
        try startDaemon()
        let lead = try spawnStandin(cwd: repo)
        let made = try runFromStandin(cmdDir: lead.cmdDir, request: ["action": "task_new", "text": "Survive", "name": "Original"])
        let result = try XCTUnwrap(made["result"] as? [String: Any], "\(made)")
        let id = try XCTUnwrap(result["task"] as? String)
        let file = try insideRoot(XCTUnwrap(result["file"] as? String))
        let workers = try roles.map { role in
            let sp = try runFromStandin(cmdDir: lead.cmdDir, request: [
                "action": "task_spawn", "task": id, "role": role, "text": "Wait", "brief": false,
                "command": ["/bin/sleep", "60"],
            ])
            return try XCTUnwrap(((sp["result"] as? [String: Any])?["pane"] as? [String: Any])?["pane_id"] as? String, "\(sp)")
        }
        return (id, file, lead.paneId, workers)
    }

    /// The task's status, or nil when cortlandd has no such task.
    private func taskStatus(_ id: String) throws -> [String: Any]? {
        let reply = try sendControl(["action": "task_status", "task": id])
        if reply["ok"] as? Bool == true { return reply["result"] as? [String: Any] }
        XCTAssertEqual(reply["error"] as? String, "No task \(id)")
        return nil
    }

    private func workerRow(_ id: String, _ index: Int = 0) throws -> [String: Any] {
        let rows = try XCTUnwrap(taskStatus(id)?["workers"] as? [[String: Any]])
        return try XCTUnwrap(rows.indices.contains(index) ? rows[index] : nil)
    }

    private func paneInfo(_ paneId: String) throws -> [String: Any] {
        let reply = try sendControl(["action": "pane_current", "pane_id": paneId])
        return try XCTUnwrap((reply["result"] as? [String: Any])?["pane"] as? [String: Any], "\(reply)")
    }

    private func assertLinked(
        _ worker: (paneId: String, sessionId: String, cmdDir: URL, logURL: URL, ptyFd: Int32?), task: String, lead: String
    ) throws {
        let info = try paneInfo(worker.paneId)
        XCTAssertEqual(info["parent"] as? String, lead)
        XCTAssertEqual(info["task"] as? String, task)
        let row = try workerRow(task)
        XCTAssertEqual(row["pane_id"] as? String, worker.paneId)
        XCTAssertEqual(row["running"] as? Bool, true)
        XCTAssertEqual(row["status"] as? String, "working")
        for action in ["task_ask", "task_report"] {
            let reply = try runFromStandin(cmdDir: worker.cmdDir, request: ["action": action, "text": "Hello"])
            XCTAssertEqual(reply["ok"] as? Bool, true, "\(action): \(reply)")
        }
    }

    private func assertNotLinked(_ paneId: String) throws {
        let info = try paneInfo(paneId)
        XCTAssertNil(info["parent"])
        XCTAssertNil(info["task"])
    }

    func testTaskReturnsWhenAnotherPaneStartsBeforeItsLead() throws {
        let repo = try makeTempGitRepo()
        let task = try startTask(in: repo)
        try restartDaemon()
        _ = try spawnStandin(cwd: repo)
        XCTAssertNil(try taskStatus(task.id), "Its lead is not back yet")
        _ = try spawnStandin(paneId: task.lead, cwd: repo)
        XCTAssertEqual(try taskStatus(task.id)?["lead"] as? String, task.lead)
    }

    func testWorkerReturningAfterItsLeadIsLinkedAgain() throws {
        let repo = try makeTempGitRepo()
        let task = try startTask(in: repo, roles: ["late"])
        try restartDaemon()
        _ = try spawnStandin(paneId: task.lead, cwd: repo)

        let row = try workerRow(task.id)
        XCTAssertEqual(row["pane_id"] as? String, "", "A worker that is not back has no pane")
        XCTAssertNil(row["running"])
        _ = try spawnStandin(cwd: repo)
        XCTAssertNil(try workerRow(task.id)["running"])

        // The task file, rewritten while the worker is away, still knows its pane.
        XCTAssertEqual(try sendControl(["action": "task_note", "task": task.id, "text": "Rewrite the file"])["ok"] as? Bool, true)
        try restartDaemon()
        XCTAssertTrue(try String(contentsOfFile: task.file, encoding: .utf8).contains("Rewrite the file"))
        _ = try spawnStandin(paneId: task.lead, cwd: repo)

        let worker = try spawnStandin(paneId: task.workers[0], cwd: repo)
        try assertLinked(worker, task: task.id, lead: task.lead)
    }

    func testWorkerReturningBeforeItsLeadIsLinkedAgain() throws {
        let repo = try makeTempGitRepo()
        let task = try startTask(in: repo, roles: ["early"])
        try restartDaemon()
        let worker = try spawnStandin(paneId: task.workers[0], cwd: repo)
        XCTAssertNil(try taskStatus(task.id), "Its lead is not back yet")
        try assertNotLinked(worker.paneId)
        _ = try spawnStandin(paneId: task.lead, cwd: repo)
        try assertLinked(worker, task: task.id, lead: task.lead)
    }

    func testTaskFinishedOnDiskBeforeItsLeadReturnsStaysGone() throws {
        let repo = try makeTempGitRepo()
        let task = try startTask(in: repo)
        try restartDaemon()
        _ = try spawnStandin(cwd: repo)

        var finished = try XCTUnwrap(TaskBoard.loadFullTask(fromFile: task.file, expectedID: task.id))
        finished.done = true
        try TaskBoard.render(finished).write(toFile: task.file, atomically: true, encoding: .utf8)

        _ = try spawnStandin(paneId: task.lead, cwd: repo)
        XCTAssertNil(try taskStatus(task.id))
        _ = try spawnStandin(cwd: repo)
        XCTAssertNil(try taskStatus(task.id))
    }

    func testTaskChangedOnDiskBeforeItsLeadReturnsIsNotStale() throws {
        let repo = try makeTempGitRepo()
        let task = try startTask(in: repo)
        try restartDaemon()
        _ = try spawnStandin(cwd: repo)

        var changed = try XCTUnwrap(TaskBoard.loadFullTask(fromFile: task.file, expectedID: task.id))
        changed.title = "Changed"
        try TaskBoard.render(changed).write(toFile: task.file, atomically: true, encoding: .utf8)

        _ = try spawnStandin(paneId: task.lead, cwd: repo)
        XCTAssertEqual(try taskStatus(task.id)?["title"] as? String, "Changed")
    }

    func testAcceptedOrClosedWorkersAreNotRevived() throws {
        let repo = try makeTempGitRepo()
        let task = try startTask(in: repo, roles: ["accepted", "closed", "away"])
        XCTAssertEqual(try sendControl(["action": "task_accept", "pane_id": "\(task.id).1"])["ok"] as? Bool, true)
        XCTAssertEqual(try sendControl(["action": "task_close", "pane_id": "\(task.id).2", "force": true])["ok"] as? Bool, true)
        try waitUntil("worker closed") { try self.workerRow(task.id, 1)["status"] as? String == "closed" }

        try restartDaemon()
        _ = try spawnStandin(paneId: task.workers[0], cwd: repo)  // before the lead, the others after
        _ = try spawnStandin(paneId: task.lead, cwd: repo)
        XCTAssertEqual(try sendControl(["action": "task_close", "pane_id": "\(task.id).3"])["ok"] as? Bool, true)
        for pane in task.workers.dropFirst() { _ = try spawnStandin(paneId: pane, cwd: repo) }

        for (index, status) in ["accepted", "closed", "closed"].enumerated() {
            try assertNotLinked(task.workers[index])
            let row = try workerRow(task.id, index)
            XCTAssertEqual(row["status"] as? String, status)
            XCTAssertNil(row["running"])
        }
    }

    func testWaitingTaskClaimsOnlyPanesInItsOwnRepository() throws {
        let repo = try makeTempGitRepo()
        let other = try makeTempGitRepo(name: "other")
        let task = try startTask(in: repo, roles: ["worker"])

        try restartDaemon()
        _ = try spawnStandin(cwd: repo)
        _ = try spawnStandin(paneId: task.lead, cwd: other)
        XCTAssertNil(try taskStatus(task.id), "A lead in another repository must not be claimed")

        try restartDaemon()
        _ = try spawnStandin(paneId: task.lead, cwd: repo)
        _ = try spawnStandin(paneId: task.workers[0], cwd: other)
        XCTAssertNil(try workerRow(task.id)["running"])
        try assertNotLinked(task.workers[0])
    }

    // MARK: - Compact task sync and disk-backed takeover / adopt_tasks

    @MainActor
    func testCompactPushAndWindowTakeoverPreservesFullDiskTask() throws {
        try startDaemon()
        let repo = try makeTempGitRepo(name: "rev10")
        let lead = try spawnStandin(cwd: repo, name: "lead10")
        let leadUUID = try XCTUnwrap(UUID(uuidString: lead.paneId))

        let longRequest = String(repeating: "R", count: 6000) + "END_OF_REQUEST"
        let newResp = try runFromStandin(cmdDir: lead.cmdDir, request: ["action": "task_new", "text": longRequest])
        let taskId = try XCTUnwrap((newResp["result"] as? [String: Any])?["task"] as? String)
        let taskFile = try XCTUnwrap((newResp["result"] as? [String: Any])?["file"] as? String)
        XCTAssertEqual(try sendControl(["action": "task_note", "task": taskId, "text": "KEEP_THIS_NOTE_1"])["ok"] as? Bool, true)
        XCTAssertEqual(try sendControl(["action": "task_note", "task": taskId, "text": "KEEP_THIS_NOTE_2"])["ok"] as? Bool, true)

        // Attach real window: window mirror MUST receive compact form (log empty for notes, request <= 4096).
        let leadPane = PaneModel(id: leadUUID)
        let tab = TabModel(createInitialPane: false)
        tab.panes = [leadPane]
        let host = MockSafetyHost(tabs: [tab], activeTabID: tab.id)
        let coord = AutomationCoordinator(host: host)

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coord.attachDaemonControlClient(win) {}
        defer { coord.detachDaemonControlClient() }

        let mirrored = try XCTUnwrap(coord.desk.tasks[taskId])
        XCTAssertLessThanOrEqual(mirrored.request.count, 4096, "Window mirror must always receive compact request")
        XCTAssertTrue(mirrored.log.isEmpty, "Window mirror must not receive full task notes log")

        // Live pushTaskChange after adding another note while attached MUST also stay compact.
        XCTAssertEqual(try sendControl(["action": "task_note", "task": taskId, "text": "KEEP_THIS_NOTE_3"])["ok"] as? Bool, true)
        pumpMainRunLoop(seconds: 0.15)
        let afterLivePush = try XCTUnwrap(coord.desk.tasks[taskId])
        XCTAssertLessThanOrEqual(afterLivePush.request.count, 4096, "Live pushTaskChange must send compact request")
        XCTAssertTrue(afterLivePush.log.isEmpty, "Live pushTaskChange must not send notes log")

        // Kill daemon so window takes over! Window must hydrate full task from disk before any save.
        daemon?.terminate()
        daemon?.waitUntilExit()
        daemon = nil
        try waitUntil("window detached after daemon exit") {
            self.pumpMainRunLoop(seconds: 0.05)
            return !coord.daemonOwnsTasks
        }

        let afterTakeover = try XCTUnwrap(coord.desk.tasks[taskId])
        XCTAssertTrue(afterTakeover.request.hasSuffix("END_OF_REQUEST"),
                      "Window takeover must reload full request from disk so nothing is lost")
        XCTAssertTrue(afterTakeover.log.contains { $0.text.contains("KEEP_THIS_NOTE_1") },
                      "Window takeover must reload full log from disk so nothing is lost")
        XCTAssertTrue(afterTakeover.log.contains { $0.text.contains("KEEP_THIS_NOTE_3") },
                      "Window takeover must reload latest note from disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: taskFile))

        // Restart daemon and send adopt_tasks with a compact mirror: daemon must read
        // the hidden block from disk so full request/log are preserved!
        try startDaemon()
        let winFd = try DaemonSocket.connect(socketPath)
        openFds.append(winFd)
        var winDec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)
        try sendDaemonMessage(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)

        let compactTask = TaskBoard.Task(
            id: taskId,
            title: afterTakeover.title,
            request: String(longRequest.prefix(100)),
            leadPane: leadUUID,
            file: taskFile,
            created: afterTakeover.created,
            workers: afterTakeover.workers,
            log: [],
            summary: "",
            done: false,
            nextWorker: afterTakeover.nextWorker
        )
        let compactData = try XCTUnwrap(TaskBoard.encodeJSON(compactTask))
        let compactJSON = try JSONDecoder().decode(JSONValue.self, from: compactData)
        try sendDaemonMessage(.windowUpdate([
            "kind": .string("adopt_tasks"),
            "tasks": .array([compactJSON]),
            "parentOf": .object([:]),
        ]), to: winFd)
        usleep(100_000)
        // Trigger a save on the adopted task via task_note and verify full request + old notes remain on disk.
        XCTAssertEqual(try sendControl(["action": "task_note", "task": taskId, "text": "AFTER_ADOPT_NOTE"])["ok"] as? Bool, true)
        usleep(400_000)
        let reloaded = try XCTUnwrap(TaskBoard.loadFullTask(fromFile: taskFile, expectedID: taskId))
        XCTAssertTrue(reloaded.request.hasSuffix("END_OF_REQUEST"),
                      "adopt_tasks must load full request from disk rather than overwriting with compact mirror")
        XCTAssertTrue(reloaded.log.contains { $0.text.contains("KEEP_THIS_NOTE_1") })
        XCTAssertTrue(reloaded.log.contains { $0.text.contains("AFTER_ADOPT_NOTE") })
    }

    // MARK: - Per-pane mail outbox cap

    func testMailOutboxIsBoundedPerPaneAndRefusesWithError() throws {
        try startDaemon()
        let nonAgent = try spawnStandin(cwd: root, name: "q11", noAgent: true)
        let payload = String(repeating: "X", count: 8000)
        var refused = false
        for i in 0..<80 {
            let resp = try sendControl([
                "action": "pane_message",
                "pane_id": nonAgent.paneId,
                "text": "msg-\(i)-\(payload)",
            ])
            if resp["ok"] as? Bool == false {
                refused = true
                break
            }
        }
        XCTAssertTrue(refused, "mailOutbox must be bounded per pane and refuse with an error instead of growing unbounded")
    }

    // MARK: - Window disconnect resets sessionAutoApprove

    @MainActor
    func testSessionAutoApproveResetsOnWindowDisconnect() throws {
        // Config is "ask". Attach window with sessionAutoApprove = true, then detach.
        try startDaemon()
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(
            launcher: launcher,
            controlSocketPath: controlSocketPath,
            configPath: configPath,
            sessionAutoApprove: true,
            timeout: 2.0
        ))
        win.detach()
        usleep(150_000)

        // Spawn a windowless fake "claude" -> must NOT get --permission-mode acceptEdits!
        let binDir = root.appendingPathComponent("fakebin12")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let fakeClaude = binDir.appendingPathComponent("claude")
        let dumpPath = root.appendingPathComponent("dump12.json").path
        try """
        #!/usr/bin/env python3
        import json, sys
        with open("\(dumpPath)", "w") as f:
            json.dump({"argv": sys.argv[1:]}, f)
        """.write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let src = try spawnStandin(cwd: root, name: "src12")
        let sp = try sendControl([
            "action": "pane_split",
            "pane_id": src.paneId,
            "direction": "right",
            "command": [fakeClaude.path, "-p", "hi"],
        ])
        XCTAssertEqual(sp["ok"] as? Bool, true)
        try waitUntil("fake claude dumped argv") {
            FileManager.default.fileExists(atPath: dumpPath)
        }
        let dumped = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dumpPath))) as? [String: Any])
        let argv = try XCTUnwrap(dumped["argv"] as? [String])
        XCTAssertFalse(argv.contains("acceptEdits"),
                       "sessionAutoApprove must reset when window disconnects so windowless worker uses config mode 'ask', got: \(argv)")
    }

    // MARK: - Draft preserved across window quit, crash, and real-window reopen

    @MainActor
    func testDraftPreservedAcrossWindowQuitCrashAndReopen() throws {
        try startDaemon()
        let agent = try spawnStandin(cwd: root, name: "draft1", keepAttached: true)
        let ptyFd = try XCTUnwrap(agent.ptyFd)
        let agentUUID = try XCTUnwrap(UUID(uuidString: agent.paneId))

        // 1. Attach window, report unsent draft, type draft bytes, then close BOTH
        // sockets (simulating app quit / crash).
        let winFd = try DaemonSocket.connect(socketPath)
        var winDec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)
        try sendDaemonMessage(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)

        try sendDaemonMessage(.windowUpdate([
            "kind": .string("typing_state"),
            "paneId": .string(agent.paneId),
            "hasUnsentInput": .bool(true),
            "typed": .bool(true),
        ]), to: winFd)
        try sendDaemonMessage(.input(Data("MY-HALF-TYPED-DRAFT ".utf8)), to: ptyFd)
        usleep(100_000)

        // Close both sockets (window quit).
        Darwin.close(winFd)
        Darwin.close(ptyFd)
        openFds.removeAll { $0 == ptyFd }

        // Wait 1.8s (past the 1.5s typing quiet window) and send mail: MUST stay held!
        usleep(1_800_000)
        let msgResp = try sendControl([
            "action": "pane_message",
            "pane_id": agent.paneId,
            "text": "worker mail",
        ])
        XCTAssertEqual(msgResp["ok"] as? Bool, true)
        XCTAssertEqual((msgResp["result"] as? [String: Any])?["held"] as? Bool, true,
                       "Draft must keep mail held after window quits: \(msgResp)")
        usleep(400_000)
        XCTAssertTrue(logLines(at: agent.logURL).isEmpty,
                      "Draft was submitted with mail after window quit! log=\(logLines(at: agent.logURL))")

        // 2. Reopen through the REAL window side (AutomationCoordinator + DaemonControlClient
        // + TerminalViewController): must inherit hasUnsentInput and show held notice!
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        do {
            let pane = PaneModel(id: agentUUID)
            let tab = TabModel(createInitialPane: false)
            tab.panes = [pane]
            pane.createTerminalViewController(config: Config(), command: ["/bin/sleep", "30"])
            let vc = try XCTUnwrap(pane.terminalViewController)
            let splitCtrl = PaneSplitController(config: Config())
            let host = MockSafetyHost(tabs: [tab], activeTabID: tab.id, controllers: [tab.id: splitCtrl])
            let coord = AutomationCoordinator(host: host)

            let win = DaemonControlClient()
            XCTAssertTrue(win.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
            coord.attachDaemonControlClient(win) {}
            pumpMainRunLoop(seconds: 0.15)

            XCTAssertTrue(vc.hasUnsentInput, "Reopened TerminalViewController must start with cortlandd's unsent draft state")
            XCTAssertEqual(vc.noticeText, WorkerDesk.heldNotice, "Reopened window must show held mail notice")

            // Typing one character and deleting it must NOT report the old draft as gone!
            vc.handleTerminalInput(ArraySlice("x".utf8), programmatic: false)
            vc.handleTerminalInput(ArraySlice([0x7F]), programmatic: false)
            pumpMainRunLoop(seconds: 0.15)
            XCTAssertTrue(vc.hasUnsentInput, "Typing + backspace on a recovered draft must not clear it")

            // A programmatic send must NOT report the old draft as gone either!
            vc.handleTerminalInput(ArraySlice("prog".utf8), programmatic: true)
            pumpMainRunLoop(seconds: 0.15)
            XCTAssertTrue(vc.hasUnsentInput, "Programmatic send must not clear a recovered draft")
            XCTAssertTrue(logLines(at: agent.logURL).isEmpty, "Mail must stay held until draft is sent or cleared")

            // Simulate abrupt crash of reopened window: detach without clearing draft -> mail stays held!
            coord.detachDaemonControlClient()
            _ = (host, splitCtrl)
        }
        usleep(700_000)
        XCTAssertTrue(logLines(at: agent.logURL).isEmpty, "Mail must stay held across reopened window crash")

        // 3. Reopen again and press Esc (0x1B) to clear the draft -> mail is finally delivered!
        let pane2 = PaneModel(id: agentUUID)
        let tab2 = TabModel(createInitialPane: false)
        tab2.panes = [pane2]
        pane2.createTerminalViewController(config: Config(), command: ["/bin/sleep", "30"])
        let vc2 = try XCTUnwrap(pane2.terminalViewController)
        let splitCtrl2 = PaneSplitController(config: Config())
        let host2 = MockSafetyHost(tabs: [tab2], activeTabID: tab2.id, controllers: [tab2.id: splitCtrl2])
        let coord2 = AutomationCoordinator(host: host2)
        let win2 = DaemonControlClient()
        XCTAssertTrue(win2.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        coord2.attachDaemonControlClient(win2) {}
        defer { coord2.detachDaemonControlClient() }
        pumpMainRunLoop(seconds: 0.15)
        XCTAssertTrue(vc2.hasUnsentInput, "Reopened window must again inherit unsent draft")

        vc2.handleTerminalInput(ArraySlice([0x1B]), programmatic: false)
        XCTAssertFalse(vc2.hasUnsentInput, "Esc must clear recovered draft")
        try waitUntil("queued mail delivered once draft is cleared with Esc", timeout: 5) {
            self.pumpMainRunLoop(seconds: 0.05)
            return self.logLines(at: agent.logURL).contains { $0.contains("worker mail") }
        }

        // 4. Shell OSC 133 D ends any draft in a shell pane.
        coord2.detachDaemonControlClient()
        usleep(100_000)
        let sh = try spawnRawSession(cwd: root, program: "/bin/sh", args: ["-i"], keepAttached: true)
        let shPty = try XCTUnwrap(sh.ptyFd)
        usleep(150_000)
        try sendDaemonMessage(.input(Data("half-typed".utf8)), to: shPty)
        usleep(100_000)
        XCTAssertEqual(try sendControl([
            "action": "pane_run",
            "pane_id": sh.paneId,
            "text": "\nprintf '\\033]133;D;0\\007'",
        ])["ok"] as? Bool, true)
        usleep(250_000)
        let checkWin = DaemonControlClient()
        XCTAssertTrue(checkWin.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2.0))
        defer { checkWin.detach() }
        let snapSessions = checkWin.snapshot["sessions"]?.objectValue ?? [:]
        let shEntry = snapSessions.values.first { $0.objectValue?["paneId"]?.stringValue == sh.paneId }?.objectValue
        XCTAssertNil(shEntry?["hasUnsentInput"]?.boolValue, "OSC 133 D must end the draft")
        _ = (host2, splitCtrl2)
    }

    // MARK: - Input frame arriving before typing_state still holds mail

    func testInputFrameBeforeTypingStateStillHoldsMail() throws {
        try startDaemon()
        let agent = try spawnStandin(cwd: root, name: "order2", keepAttached: true)
        let ptyFd = try XCTUnwrap(agent.ptyFd)

        let winFd = try DaemonSocket.connect(socketPath)
        openFds.append(winFd)
        var winDec = DaemonFrameDecoder()
        try sendDaemonMessage(.hello(version: DaemonProtocol.protocolVersion), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)
        try sendDaemonMessage(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)), to: winFd)
        _ = try readDaemonMessage(from: winFd, decoder: &winDec)

        // 1. Keystroke arrives on the PTY socket BEFORE typing_state arrives on the window socket.
        try sendDaemonMessage(.input(Data("a".utf8)), to: ptyFd)
        usleep(20_000)

        // 2. Mail arrives in between: MUST be held, not typed ahead of typing_state!
        let msgResp = try sendControl([
            "action": "pane_message",
            "pane_id": agent.paneId,
            "text": "must-not-slip-in",
        ])
        XCTAssertEqual(msgResp["ok"] as? Bool, true)
        XCTAssertEqual((msgResp["result"] as? [String: Any])?["held"] as? Bool, true,
                       "Mail arriving after .input and before typing_state must be held: \(msgResp)")

        // 3. 100 ms later, typing_state lands -> mail remains held past the retry cooldown.
        usleep(100_000)
        try sendDaemonMessage(.windowUpdate([
            "kind": .string("typing_state"),
            "paneId": .string(agent.paneId),
            "hasUnsentInput": .bool(true),
            "typed": .bool(true),
        ]), to: winFd)
        usleep(700_000)
        XCTAssertTrue(logLines(at: agent.logURL).isEmpty,
                      "Mail slipped in before typing_state landed: \(logLines(at: agent.logURL))")

        // 4. Clearing the draft delivers the held mail.
        try sendDaemonMessage(.windowUpdate([
            "kind": .string("typing_state"),
            "paneId": .string(agent.paneId),
            "hasUnsentInput": .bool(false),
            "typed": .bool(false),
        ]), to: winFd)
        try waitUntil("mail delivered after draft cleared", timeout: 4) {
            self.logLines(at: agent.logURL).contains { $0.contains("must-not-slip-in") }
        }
    }

    // MARK: - Approval mode file restored on quit and shim cannot widen windowless worker

    @MainActor
    func testApprovalModeFileRestoredOnQuitAndShimCannotWidenWindowlessWorker() throws {
        // 1. App quit restores the approval-mode file back to the config's own mode,
        // keeping persistMode's fail-closed symlink replacement behavior.
        let quitModeFile = root.appendingPathComponent("quit-approval-mode")
        try "auto\n".write(to: quitModeFile, atomically: true, encoding: .utf8)
        let savedMode = AgentApprovalState.mode
        defer { AgentApprovalState.mode = savedMode }
        AgentApprovalState.mode = .auto
        AgentApprovalState.restoreConfigMode("ask", to: quitModeFile)
        XCTAssertEqual(AgentApprovalState.mode, .ask)
        XCTAssertEqual(try String(contentsOf: quitModeFile, encoding: .utf8), "ask\n")

        let decoy = root.appendingPathComponent("decoy-mode")
        try "bypass\n".write(to: decoy, atomically: true, encoding: .utf8)
        let symlinkFile = root.appendingPathComponent("symlink-approval-mode")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: decoy)
        AgentApprovalState.restoreConfigMode("ask", to: symlinkFile)
        var st = stat()
        XCTAssertEqual(lstat(symlinkFile.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(try String(contentsOf: symlinkFile, encoding: .utf8), "ask\n")
        XCTAssertEqual(try String(contentsOf: decoy, encoding: .utf8), "bypass\n")

        // 2. Real ShellIntegration.claudeShim in a temp shimDir: even if a crashed app
        // left "auto" in the approval-mode file, a windowless worker in config mode "ask"
        // launched via bare "claude" must NOT get --permission-mode acceptEdits!
        try startDaemon()
        let shimDir = root.appendingPathComponent("shims")
        let realBinDir = root.appendingPathComponent("realbin")
        try FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realBinDir, withIntermediateDirectories: true)

        let shimClaude = shimDir.appendingPathComponent("claude")
        try ShellIntegration.claudeShim.write(to: shimClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shimClaude.path)

        let dumpPath = root.appendingPathComponent("shim-dump.json").path
        let realClaude = realBinDir.appendingPathComponent("claude")
        try """
        #!/usr/bin/env python3
        import json, sys
        with open("\(dumpPath)", "w") as f:
            json.dump({"argv": sys.argv[1:]}, f)
        """.write(to: realClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realClaude.path)

        let modeFile = root.appendingPathComponent("approval-mode")
        try "auto\n".write(to: modeFile, atomically: true, encoding: .utf8)

        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.cortlanddBinary.path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        let win = DaemonControlClient()
        XCTAssertTrue(win.attach(
            launcher: launcher,
            controlSocketPath: controlSocketPath,
            configPath: configPath,
            sessionAutoApprove: true,
            windowEnv: ["PATH=\(realBinDir.path):/usr/bin:/bin", "HOME=\(root.path)"],
            approvalModeFilePath: modeFile.path,
            shimDirectoryPath: shimDir.path,
            timeout: 2.0
        ))
        // Simulate crash (disconnect without app quit cleanup) and leave stale "auto" on disk.
        win.detach()
        usleep(150_000)
        try "auto\n".write(to: modeFile, atomically: true, encoding: .utf8)

        let src = try spawnStandin(cwd: root, name: "shim-src")
        let sp = try sendControl([
            "action": "pane_split",
            "pane_id": src.paneId,
            "direction": "right",
            // Wrapped, so the flag can only come from the shim, which reads the file.
            "command": ["sh", "-c", "exec claude -p hi"],
        ])
        XCTAssertEqual(sp["ok"] as? Bool, true)
        try waitUntil("shimmed fake claude dumped argv") {
            FileManager.default.fileExists(atPath: dumpPath)
        }
        let dumped = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dumpPath))) as? [String: Any])
        let argv = try XCTUnwrap(dumped["argv"] as? [String])
        XCTAssertEqual(argv, ["--permission-mode", "default", "-p", "hi"],
                       "Real claudeShim must not add acceptEdits from stale approval-mode file, got: \(argv)")
        XCTAssertEqual(try String(contentsOf: modeFile, encoding: .utf8), "ask\n")

        // 3. Even if the stale mode file is unwritable ("bypass" in a read-only dir),
        // cortlandd fails closed so the real shim still does not widen the worker!
        let roDir = root.appendingPathComponent("ro-mode-dir")
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }
        let roFile = roDir.appendingPathComponent("approval-mode")
        try "bypass\n".write(to: roFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: roFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)

        let win2 = DaemonControlClient()
        XCTAssertTrue(win2.attach(
            launcher: launcher,
            controlSocketPath: controlSocketPath,
            configPath: configPath,
            sessionAutoApprove: false,
            windowEnv: ["PATH=\(realBinDir.path):/usr/bin:/bin", "HOME=\(root.path)"],
            approvalModeFilePath: roFile.path,
            shimDirectoryPath: shimDir.path,
            timeout: 2.0
        ))
        win2.detach()
        usleep(150_000)

        try? FileManager.default.removeItem(atPath: dumpPath)
        let sp2 = try sendControl([
            "action": "pane_split",
            "pane_id": src.paneId,
            "direction": "right",
            "command": ["sh", "-c", "exec claude -p ro"],
        ])
        XCTAssertEqual(sp2["ok"] as? Bool, true)
        try waitUntil("shimmed fake claude dumped argv for read-only mode file") {
            FileManager.default.fileExists(atPath: dumpPath)
        }
        let dumped2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dumpPath))) as? [String: Any])
        let argv2 = try XCTUnwrap(dumped2["argv"] as? [String])
        XCTAssertEqual(argv2, ["--permission-mode", "default", "-p", "ro"],
                       "Unwritable stale mode file must fail closed to ask through real claudeShim, got: \(argv2)")
    }
}

@MainActor
private final class MockSafetyHost: AutomationHost {
    var automationTabs: [TabModel]
    var activeAutomationTabID: UUID?
    var controllers: [UUID: PaneSplitController]
    var telemetryRates: [String: TelemetryRate] = TelemetryRates.defaults
    var approvalConfig = ApprovalConfig()
    var shouldAutoApproveEdits = false
    var automationWindow: NSWindow? = nil

    init(tabs: [TabModel], activeTabID: UUID?, controllers: [UUID: PaneSplitController] = [:]) {
        self.automationTabs = tabs
        self.activeAutomationTabID = activeTabID
        self.controllers = controllers
    }

    func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controllers[tabID] }
    func automationCreateNewTab(workingDirectory: String?) -> Bool { false }
    func automationOpenFile(_ url: URL) {}
    func automationSetActiveTabAgentState(_ state: AgentState) {}
    func workingDirectory(forPane paneID: UUID?) -> String? { nil }
}
