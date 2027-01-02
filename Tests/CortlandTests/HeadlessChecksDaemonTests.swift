import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import Darwin
import Foundation
import XCTest

/// cortlandd runs the project's checks for the task workers it runs with no
/// pane (docs/cortlandd.md, "Checks for Headless Workers"): the real binary,
/// with stand-in agents whose turns the test drives. Also a headless worker
/// that asks something before its hooks start.
final class HeadlessChecksDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var standinPath: String!
    private var daemon: Process?
    private var openFds: [Int32] = []
    private var decoders: [Int32: DaemonFrameDecoder] = [:]
    /// Each window's headless_checks and checks_released events so far.
    private var heard: [Int32: [[String: JSONValue]]] = [:]

    private static var cortlanddBinary: URL {
        Bundle(for: HeadlessChecksDaemonTests.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("cortlandd")
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortlandhc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config.toml").path
        standinPath = root.appendingPathComponent("standin.py").path
        try Self.standin.write(toFile: standinPath, atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        for fd in openFds where fd >= 0 { Darwin.close(fd) }
        openFds = []
        if let daemon, daemon.isRunning {
            daemon.terminate()
            daemon.waitUntilExit()
        }
        daemon = nil
        try? FileManager.default.removeItem(at: root)
    }

    /// A stand-in agent: runs control requests dropped in its folder from its
    /// own pid, logs what it's sent (mail) and exits when told to. Its turns
    /// are reported for it with agent_status.
    private static let standin = #"""
import json, os, socket, sys, threading, time
cmd_dir, log_path = sys.argv[1], sys.argv[2]
os.makedirs(cmd_dir, exist_ok=True)
sock_path = os.environ.get("CORTLAND_SOCKET_PATH", "")

def send_ipc(obj):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.sendall((json.dumps(obj) + "\n").encode())
    try:
        s.shutdown(socket.SHUT_WR)
    except OSError:  # cortlandd has already answered and closed (ENOTCONN)
        pass
    data = b""
    while b"\n" not in data:
        b = s.recv(65536)
        if not b:
            break
        data += b
    s.close()
    raw = data.split(b"\n", 1)[0]
    return json.loads(raw) if raw else {}

def read_stdin():
    while True:
        try:
            chunk = os.read(0, 4096)
        except OSError:
            return
        if not chunk:
            return
        with open(log_path, "ab") as f:
            f.write(chunk)

threading.Thread(target=read_stdin, daemon=True).start()
with open(os.path.join(cmd_dir, "ready"), "w") as f:
    f.write(str(os.getpid()))
while True:
    if os.path.exists(os.path.join(cmd_dir, "exit")):
        os._exit(0)
    for name in sorted(os.listdir(cmd_dir)):
        if not name.endswith(".req"):
            continue
        req = os.path.join(cmd_dir, name)
        rep = req[:-4] + ".rep"
        try:
            with open(req) as f:
                obj = json.load(f)
            os.unlink(req)
            resp = send_ipc(obj)
        except Exception as e:
            resp = {"ok": False, "error": str(e)}
        with open(rep + ".tmp", "w") as f:
            json.dump(resp, f)
        os.replace(rep + ".tmp", rep)
    time.sleep(0.02)
"""#

    // MARK: - Helpers

    private func startDaemon(config: String, idleTimeoutMs: Int = 30_000, extraArgs: [String] = []) throws {
        try ("[approval]\nmode = \"ask\"\n" + config).write(toFile: configPath, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = Self.cortlanddBinary
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath,
                       "--idle-timeout", "\(idleTimeoutMs)"] + extraArgs
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        daemon = p
        try waitUntil("cortlandd listens") {
            DaemonSocket.isControlSocketAlive(self.socketPath) && DaemonSocket.isControlSocketAlive(self.controlSocketPath)
        }
    }

    /// A [verify] table whose one check counts its runs in `runs` (outside the
    /// repository, so running it changes nothing there), prints "BOOM", and
    /// passes only once `pass` exists.
    private func verifyTable(_ extra: String = "", sleep: Double = 0) -> String {
        "[verify]\ncommands = [{ name = \"t\", run = \"\(checkCommand(sleep: sleep))\" }]\n" + extra
    }

    /// Checks as verifyTable's, each running until `checksRelease` exists (20 s at most).
    private func heldVerifyTable() -> String {
        let hold = "i=0; while [ ! -e \(checksRelease.path) ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i+1)); done"
        return "[verify]\ncommands = [{ name = \"t\", run = \"\(checkCommand(waiting: hold))\" }]\n"
    }

    private var checksRelease: URL { root.appendingPathComponent("checks-release") }

    private func checkCommand(sleep: Double = 0) -> String { checkCommand(waiting: "sleep \(sleep)") }

    private func checkCommand(waiting: String) -> String {
        let runs = root.appendingPathComponent("runs").path
        let pass = root.appendingPathComponent("pass").path
        return "echo run >> \(runs); \(waiting); test -f \(pass) || { echo BOOM; exit 1; }"
    }

    private var runs: Int {
        ((try? String(contentsOf: root.appendingPathComponent("runs"), encoding: .utf8)) ?? "")
            .split(separator: "\n").count
    }

    private func makeRepo(_ name: String = "repo") throws -> URL {
        let repo = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, ["init", "-q", "-b", "main"])
        try git(repo, ["config", "user.email", "test@cortland.local"])
        try git(repo, ["config", "user.name", "Test"])
        try "hello\n".write(to: repo.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        try git(repo, ["add", "-A"])
        try git(repo, ["commit", "-q", "-m", "init"])
        return repo
    }

    @discardableResult
    private func git(_ dir: URL, _ args: [String]) throws -> String {
        let res = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                                               arguments: ["-C", dir.path] + args)
        XCTAssertTrue(res.succeeded, "git \(args) failed: \(res.stderr)")
        return res.stdout
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, line: UInt = #line,
                           _ condition: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return }
            usleep(20_000)
        }
        XCTFail("Timed out waiting for: \(what)", line: line)
    }

    private func write(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n > 0 { sent += n } else if n < 0 && errno == EINTR { continue } else { break }
            }
        }
    }

    private func sendControl(_ request: [String: Any], timeout: TimeInterval = 10) throws -> [String: Any] {
        let fd = try DaemonSocket.connect(controlSocketPath)
        defer { Darwin.close(fd) }
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(UInt8(ascii: "\n"))
        write(data, to: fd)
        shutdown(fd, SHUT_WR)
        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(timeout)
        while !buf.contains(UInt8(ascii: "\n")), Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 100) > 0 else { continue }
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n <= 0 { break }
            buf.append(contentsOf: tmp[..<n])
        }
        let line = buf.split(separator: UInt8(ascii: "\n")).first ?? Data()
        return (try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]) ?? [:]
    }

    private func message(_ fd: Int32, timeout: TimeInterval) throws -> DaemonMessage? {
        var dec = decoders[fd] ?? DaemonFrameDecoder()
        defer { decoders[fd] = dec }
        let deadline = Date().addingTimeInterval(timeout)
        var tmp = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            if let frame = try dec.next() { return try DaemonMessage(frame: frame) }
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, Int32(max(1, left * 1000)))
            if rc < 0 && errno == EINTR { continue }
            if rc <= 0 { return nil }
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n <= 0 { return nil }
            dec.append(Data(tmp[..<n]))
        }
    }

    private func connect() throws -> Int32 {
        let fd = try DaemonSocket.connect(socketPath)
        openFds.append(fd)
        write(try DaemonMessage.hello(version: DaemonProtocol.protocolVersion).encoded(), to: fd)
        _ = try message(fd, timeout: 5)
        return fd
    }

    /// A window that leaves headless sessions' checks to cortlandd, as Cortland's does.
    private func attachWindow(headlessChecks: Bool = true) throws -> (fd: Int32, ack: WindowAttachAck) {
        let fd = try connect()
        write(try DaemonMessage.windowAttach(WindowAttachRequest(
            controlSocketPath: controlSocketPath, configPath: configPath, headlessChecks: headlessChecks)).encoded(), to: fd)
        guard case .windowAttachAck(let ack)? = try message(fd, timeout: 5), ack.ok else {
            throw NSError(domain: "HeadlessChecksDaemonTests", code: 1)
        }
        return (fd, ack)
    }

    /// Reads the window's messages until `pane`'s checks are in `state`
    /// ("" for none), and returns them.
    @discardableResult
    private func waitForChecks(_ window: Int32, _ pane: String, _ state: String, timeout: TimeInterval = 15,
                               line: UInt = #line) throws -> [String: JSONValue] {
        if let last = checksEvents(window, pane).last, last["state"]?.stringValue ?? "" == state { return last }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let m = try message(window, timeout: deadline.timeIntervalSinceNow) else { continue }
            guard case .stateEvent(let ev) = m else { continue }
            let kind = ev["kind"]?.stringValue ?? ""
            guard kind == "headless_checks" || kind == "checks_released" else { continue }
            heard[window, default: []].append(ev)
            if kind == "headless_checks", ev["paneId"]?.stringValue == pane,
               ev["checks"]?.objectValue?["state"]?.stringValue ?? "" == state {
                return ev["checks"]?.objectValue ?? [:]
            }
        }
        XCTFail("\(pane.prefix(8)) never got checks \(state): \(checksEvents(window, pane).map { $0["state"] ?? .null })",
                line: line)
        return [:]
    }

    /// Reads whatever the window is sent for `seconds`.
    private func drain(_ window: Int32, _ seconds: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            guard let m = try message(window, timeout: deadline.timeIntervalSinceNow),
                  case .stateEvent(let ev) = m else { continue }
            let kind = ev["kind"]?.stringValue ?? ""
            if kind == "headless_checks" || kind == "checks_released" { heard[window, default: []].append(ev) }
        }
    }

    private func checksEvents(_ window: Int32, _ pane: String) -> [[String: JSONValue]] {
        (heard[window] ?? []).filter { $0["kind"]?.stringValue == "headless_checks" && $0["paneId"]?.stringValue == pane }
            .map { $0["checks"]?.objectValue ?? [:] }
    }

    struct Agent {
        let pane: String
        let session: String
        let dir: URL
        let log: URL
    }

    /// A lead in a pane of its own (a session cortlandd doesn't check), in `cwd`.
    private func startLead(in cwd: URL) throws -> (agent: Agent, task: String) {
        let pane = UUID().uuidString.lowercased()
        let dir = root.appendingPathComponent("lead-\(pane.prefix(6))")
        let log = root.appendingPathComponent("lead-\(pane.prefix(6)).log")
        let fd = try connect()
        write(try DaemonMessage.spawn(SpawnRequest(
            sessionId: pane, program: "/usr/bin/python3", args: [standinPath, dir.path, log.path], cwd: cwd.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "CORTLAND_SOCKET_PATH=\(controlSocketPath!)",
                  "CORTLAND_PANE_ID=\(pane)"],
            replaceEnv: true, cols: 80, rows: 24, meta: ["paneId": .string(pane), "cwd": .string(cwd.path)]
        )).encoded(), to: fd)
        guard case .spawned(let sp)? = try message(fd, timeout: 5), sp.ok, let sid = sp.sessionId else {
            throw NSError(domain: "HeadlessChecksDaemonTests", code: 2)
        }
        // Detached, as a pane whose window has gone.
        Darwin.close(fd)
        openFds.removeAll { $0 == fd }
        decoders[fd] = nil
        let lead = Agent(pane: pane, session: sid, dir: dir, log: log)
        try waitUntil("the lead starts") { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ready").path) }
        let made = try run(lead, ["action": "task_new", "text": "Checks for headless workers"])
        let task = try XCTUnwrap((made["result"] as? [String: Any])?["task"] as? String, "\(made)")
        return (lead, task)
    }

    /// A task's worker with no pane, in the lead's directory.
    private func startWorker(lead: Agent, task: String) throws -> Agent {
        let tag = UUID().uuidString.prefix(6)
        let dir = root.appendingPathComponent("worker-\(tag)")
        let log = root.appendingPathComponent("worker-\(tag).log")
        let reply = try run(lead, [
            "action": "task_spawn", "task": task, "role": "impl", "text": "Part", "brief": false, "headless": true,
            "command": ["/usr/bin/python3", standinPath!, dir.path, log.path],
        ])
        let pane = try XCTUnwrap((reply["result"] as? [String: Any])?["pane"] as? [String: Any], "\(reply)")
        let worker = Agent(pane: try XCTUnwrap(pane["pane_id"] as? String), session: try XCTUnwrap(pane["session_id"] as? String),
                           dir: dir, log: log)
        try waitUntil("the worker starts") { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ready").path) }
        return worker
    }

    /// Sends a control request from inside the agent's own process.
    @discardableResult
    private func run(_ agent: Agent, _ request: [String: Any]) throws -> [String: Any] {
        let tag = UUID().uuidString.prefix(8)
        let req = agent.dir.appendingPathComponent("\(tag).req")
        let rep = agent.dir.appendingPathComponent("\(tag).rep")
        try JSONSerialization.data(withJSONObject: request).write(to: req, options: .atomic)
        try waitUntil("a reply to \(request["action"] ?? "")") { FileManager.default.fileExists(atPath: rep.path) }
        return (try? JSONSerialization.jsonObject(with: Data(contentsOf: rep)) as? [String: Any]) ?? [:]
    }

    private func status(_ agent: Agent, _ status: String) throws {
        let reply = try sendControl(["action": "agent_status", "pane_id": agent.pane, "status": status, "protocol_version": 2])
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
    }

    /// One turn of the agent's: working, `edit` (a file changed in `repo`, or
    /// nothing), done.
    private func turn(_ agent: Agent, in repo: URL, edit: Bool = true) throws {
        try status(agent, "busy")
        usleep(700_000)  // cortlandd notes the working tree as the turn starts
        if edit {
            let file = repo.appendingPathComponent("work-\(agent.pane.prefix(6)).txt")
            let before = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try (before + "edit\n").write(to: file, atomically: true, encoding: .utf8)
        }
        try status(agent, "done")
    }

    private func report(_ agent: Agent) throws {
        let reply = try run(agent, ["action": "task_report", "text": "Done"])
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
    }

    /// How many failures the agent was sent.
    private func mailCount(_ agent: Agent) -> Int {
        let text = (try? String(contentsOf: agent.log, encoding: .utf8)) ?? ""
        return text.components(separatedBy: "kind=\"checks\"").count - 1
    }

    /// A task's worker with no pane that shows Claude's folder trust prompt
    /// and then waits there, as Claude does before any of its hooks run. It
    /// logs what it's typed.
    private func startAskingWorker(lead: Agent, task: String) throws -> Agent {
        let tag = UUID().uuidString.prefix(6)
        let dir = root.appendingPathComponent("asker-\(tag)")
        let log = root.appendingPathComponent("asker-\(tag).log")
        let prompt = root.appendingPathComponent("trust-prompt.txt")
        let script = root.appendingPathComponent("asker.py")
        try ClaudeTrustPrompt.output.write(to: prompt, atomically: true, encoding: .utf8)
        try """
        import os, sys, tty
        tty.setraw(0)
        sys.stdout.write(open(sys.argv[1]).read())
        sys.stdout.flush()
        while True:
            b = os.read(0, 4096)
            if not b:
                break
            with open(sys.argv[2], "ab") as f:
                f.write(b)
        """.write(to: script, atomically: true, encoding: .utf8)
        let reply = try run(lead, [
            "action": "task_spawn", "task": task, "role": "impl", "text": "Part", "brief": false, "headless": true,
            "command": ["/usr/bin/python3", script.path, prompt.path, log.path],
        ])
        let pane = try XCTUnwrap((reply["result"] as? [String: Any])?["pane"] as? [String: Any], "\(reply)")
        return Agent(pane: try XCTUnwrap(pane["pane_id"] as? String), session: try XCTUnwrap(pane["session_id"] as? String),
                     dir: dir, log: log)
    }

    private func agentStatus(_ worker: Agent, task: String) throws -> String {
        let reply = try sendControl(["action": "task_status", "task": task])
        let workers = (reply["result"] as? [String: Any])?["workers"] as? [[String: Any]] ?? []
        return workers.first { $0["pane_id"] as? String == worker.pane }?["agent_status"] as? String ?? ""
    }

    private func typed(_ agent: Agent) -> String {
        (try? String(contentsOf: agent.log, encoding: .utf8)) ?? ""
    }

    // MARK: - Tests

    func testAHeadlessWorkerAtClaudesTrustPromptNeedsYouAndMailWaitsForTheAnswer() throws {
        try startDaemon(config: "")
        let repo = try makeRepo()
        let (lead, task) = try startLead(in: repo)
        let worker = try startAskingWorker(lead: lead, task: task)

        // No hook has reported, but the screen asks: it needs you.
        try waitUntil("the worker needs you") { try agentStatus(worker, task: task) == "ready" }

        // A message from the lead waits: typing it in would answer the prompt.
        let sent = try run(lead, ["action": "pane_message", "pane_id": worker.pane, "text": "hello from the lead"])
        XCTAssertEqual(sent["ok"] as? Bool, true, "\(sent)")
        usleep(1_000_000)
        XCTAssertFalse(typed(worker).contains("hello"), typed(worker))

        // Answered: back to idle until its hooks report, and the message still waits.
        let key = try sendControl(["action": "pane_send_key", "pane_id": worker.pane, "key": "enter"])
        XCTAssertEqual(key["ok"] as? Bool, true, "\(key)")
        try waitUntil("the answer is typed") { typed(worker) == "\r" }
        XCTAssertEqual(try agentStatus(worker, task: task), "idle")
        usleep(500_000)
        XCTAssertFalse(typed(worker).contains("hello"), typed(worker))

        // Its hooks start: the message goes in.
        try status(worker, "busy")
        try waitUntil("the message is delivered") { typed(worker).contains("hello from the lead") }
        XCTAssertEqual(try agentStatus(worker, task: task), "working")
    }

    func testChecksRunWhenAHeadlessWorkerReportsWithNoWindow() throws {
        try startDaemon(config: verifyTable())
        let repo = try makeRepo()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)

        // A turn that changes files, before it reports: the checks wait.
        try turn(worker, in: repo)
        usleep(1_500_000)
        XCTAssertEqual(runs, 0, "a worker that hasn't reported isn't checked")

        // It reports with its turn already over: they run, and the failure goes back to it.
        try report(worker)
        try waitUntil("the checks run") { runs == 1 }
        try waitUntil("the failure goes back to the worker") { mailCount(worker) >= 1 }
        let log = try String(contentsOf: worker.log, encoding: .utf8)
        XCTAssertTrue(log.contains("kind=\"checks\""), log)

        // A window that attaches later finds the result on its row.
        let window = try attachWindow()
        XCTAssertTrue(window.ack.capabilities?.contains("headless_checks") == true)
        let entry = window.ack.snapshot?["sessions"]?.objectValue?[worker.session]?.objectValue
        XCTAssertEqual(entry?["checks"]?.objectValue?["state"]?.stringValue, "fixing", "\(String(describing: entry))")
        XCTAssertEqual(runs, 1)
    }

    func testASandboxedWorkersTurnRunsNothingFromItsCheckout() throws {
        XCTAssertEqual(try whatATurnRuns(sandboxed: true), [])
    }

    func testAnUnsandboxedWorkersTurnRunsGitAsBefore() throws {
        let ran = try whatATurnRuns(sandboxed: false)
        // These calls turn fsmonitor off everywhere, so only the filter is left to run.
        XCTAssertEqual(ran, ["filter"])
    }

    /// Two turns of a worker that isn't the queue's, one that changes a file
    /// and one that doesn't, with a `GitTrap` nested in its checkout.
    private func whatATurnRuns(sandboxed: Bool) throws -> Set<String> {
        try startDaemon(config: verifyTable())
        let repo = try makeRepo()
        let trap = try GitTrap(in: root.path)
        try trap.makeRepository(at: repo.path + "/nested")
        try git(repo, ["add", "nested"])
        try git(repo, ["commit", "-q", "-m", "a nested repository"])
        if sandboxed { try GitTrap.noteSandboxed(repo.path, home: root.path) }
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)
        try report(worker)
        trap.touch(repo.path + "/nested")
        _ = trap.sprung()
        try turn(worker, in: repo)
        try waitUntil("the checks run") { runs == 1 }
        try waitUntil("the failure goes back to the worker") { mailCount(worker) == 1 }
        trap.touch(repo.path + "/nested")
        try turn(worker, in: repo, edit: false)
        usleep(1_500_000)
        XCTAssertEqual(runs, 1, "a turn that changes nothing isn't checked")
        return trap.sprung()
    }

    func testChecksRunWithAWindowAndFailuresGoBackUntilMaxAutoRounds() throws {
        try startDaemon(config: verifyTable("max_auto_rounds = 2\n"))
        let repo = try makeRepo()
        let window = try attachWindow()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)

        // Reported first, then the turn ends: checked at once.
        try status(worker, "busy")
        usleep(700_000)
        try "x\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try report(worker)
        try status(worker, "done")
        try waitForChecks(window.fd, worker.pane, "running")
        let first = try waitForChecks(window.fd, worker.pane, "fixing")
        XCTAssertEqual(first["tries"]?.intValue, 1)
        XCTAssertEqual(first["trigger"]?.stringValue, "turn")
        try waitUntil("the first failure is sent") { mailCount(worker) == 1 }

        // Its fix fails too: sent again.
        try turn(worker, in: repo)
        try waitForChecks(window.fd, worker.pane, "running")
        XCTAssertEqual(try waitForChecks(window.fd, worker.pane, "fixing")["tries"]?.intValue, 2)
        try waitUntil("the second failure is sent") { mailCount(worker) == 2 }

        // Two rounds were allowed: the third isn't sent.
        try turn(worker, in: repo)
        try waitForChecks(window.fd, worker.pane, "running")
        XCTAssertEqual(try waitForChecks(window.fd, worker.pane, "failed")["tries"]?.intValue, 3)
        usleep(500_000)
        XCTAssertEqual(mailCount(worker), 2)
        XCTAssertEqual(runs, 3)

        // A turn that changes nothing isn't checked.
        try turn(worker, in: repo, edit: false)
        usleep(1_000_000)
        XCTAssertEqual(runs, 3)

        // Fixed: passed.
        try "".write(to: root.appendingPathComponent("pass"), atomically: true, encoding: .utf8)
        try turn(worker, in: repo)
        try waitForChecks(window.fd, worker.pane, "passed")
        XCTAssertEqual(runs, 4)
    }

    func testHeadlessAutoSendOffSendsNothing() throws {
        // auto_send is for panes; headless workers have their own switch.
        try startDaemon(config: verifyTable("auto_send = true\nheadless_auto_send = false\n"))
        let repo = try makeRepo()
        let window = try attachWindow()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)
        try turn(worker, in: repo)
        try report(worker)
        try waitForChecks(window.fd, worker.pane, "failed")
        usleep(500_000)
        XCTAssertEqual(mailCount(worker), 0)
        XCTAssertEqual(runs, 1)
    }

    func testASharedCheckoutGetsOneRunAndTheFailureGoesToOneWorker() throws {
        try startDaemon(config: verifyTable(sleep: 2))
        let repo = try makeRepo()
        let window = try attachWindow()
        let (lead, task) = try startLead(in: repo)
        let a = try startWorker(lead: lead, task: task)
        let b = try startWorker(lead: lead, task: task)

        try turn(a, in: repo)
        try turn(b, in: repo)
        try report(a)
        try waitForChecks(window.fd, a.pane, "running")
        // B reports while that run, which has its work in it, is going.
        try report(b)
        try waitForChecks(window.fd, b.pane, "running")
        try waitForChecks(window.fd, a.pane, "fixing")
        try waitForChecks(window.fd, b.pane, "failed")
        try waitUntil("A is sent the failure") { mailCount(a) == 1 }
        usleep(500_000)
        XCTAssertEqual(mailCount(b), 0, "one worker fixes it")
        XCTAssertEqual(runs, 1)
    }

    func testAFetchedVerifyTomlWaitsForApprovalAndDontRunDropsWhatWasDue() throws {
        try startDaemon(config: "")
        // A verify.toml that came with a clone.
        let origin = try makeRepo("origin")
        try FileManager.default.createDirectory(at: origin.appendingPathComponent(".cortland"), withIntermediateDirectories: true)
        try "commands = [{ name = \"t\", run = \"\(checkCommand())\" }]\n"
            .write(to: origin.appendingPathComponent(".cortland/verify.toml"), atomically: true, encoding: .utf8)
        try git(origin, ["add", "-A"])
        try git(origin, ["commit", "-q", "-m", "checks"])
        try git(root, ["clone", "-q", origin.path, "clone"])
        let clone = root.appendingPathComponent("clone")
        let window = try attachWindow()
        let (lead, task) = try startLead(in: clone)
        let worker = try startWorker(lead: lead, task: task)

        try turn(worker, in: clone)
        try report(worker)
        let waiting = try waitForChecks(window.fd, worker.pane, "approval")
        usleep(500_000)
        XCTAssertEqual(runs, 0)

        // An answer saved elsewhere grants nothing until a window says so.
        let resolved = try XCTUnwrap(waiting["root"]?.stringValue)
        let trust = Verify.TrustStore(path: root.appendingPathComponent(".config/cortland/verify-trust.json").path)
        let hash = Verify.readRepoFile(resolved).hash
        try trust.allow(repository: Verify.mainRepository(resolved), hash: hash)
        write(try DaemonMessage.windowUpdate(["kind": .string("verify_answered")]).encoded(), to: window.fd)
        try waitForChecks(window.fd, worker.pane, "fixing")
        XCTAssertEqual(runs, 1)

        // A changed file asks again; Don't run drops what was due, with no "stopped".
        try "commands = [{ name = \"t\", run = \"\(checkCommand()) # v2\" }]\n"
            .write(to: origin.appendingPathComponent(".cortland/verify.toml"), atomically: true, encoding: .utf8)
        try git(origin, ["commit", "-q", "-am", "checks v2"])
        try git(clone, ["pull", "-q", "--ff-only"])
        try turn(worker, in: clone)
        try waitForChecks(window.fd, worker.pane, "approval")
        try trust.deny(repository: Verify.mainRepository(resolved), hash: Verify.readRepoFile(resolved).hash)
        write(try DaemonMessage.windowUpdate(["kind": .string("verify_answered")]).encoded(), to: window.fd)
        // What's shown is the last result it had, before the file changed.
        try waitForChecks(window.fd, worker.pane, "fixing")
        try "".write(to: worker.dir.appendingPathComponent("exit"), atomically: true, encoding: .utf8)
        try drain(window.fd, 1.5)
        XCTAssertFalse(checksEvents(window.fd, worker.pane).contains { $0["state"]?.stringValue == "stopped" })
        XCTAssertEqual(runs, 1)
    }

    func testTheAgentViewLeavesChecksHereAndKeepAsTabHandsThemOver() throws {
        try startDaemon(config: verifyTable())
        let repo = try makeRepo()
        let window = try attachWindow()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)

        // The agent view shows it: cortlandd still checks it.
        let view = try connect()
        write(try DaemonMessage.attach(AttachRequest(sessionId: worker.session, cols: 80, rows: 24,
                                                     keepHeadless: true)).encoded(), to: view)
        usleep(300_000)
        try turn(worker, in: repo)
        try report(worker)
        try waitForChecks(window.fd, worker.pane, "fixing")
        XCTAssertEqual(runs, 1)

        // A turn held for its next report, then Keep as tab: what's known and
        // what's due go to the window, and cortlandd runs nothing more.
        try run(lead, ["action": "pane_message", "pane_id": worker.pane, "text": "more"])
        try waitUntil("the lead's message puts it back to work") {
            let reply = try self.sendControl(["action": "task_status", "task": task])
            let workers = (reply["result"] as? [String: Any])?["workers"] as? [[String: Any]] ?? []
            return workers.first?["status"] as? String == "working"
        }
        try turn(worker, in: repo)
        usleep(500_000)
        XCTAssertEqual(runs, 1, "held until it reports")
        let tab = try connect()
        write(try DaemonMessage.attach(AttachRequest(sessionId: worker.session, cols: 80, rows: 24)).encoded(), to: tab)
        var released: [String: JSONValue]?
        let deadline = Date().addingTimeInterval(5)
        while released == nil, Date() < deadline {
            guard let m = try message(window.fd, timeout: 1), case .stateEvent(let ev) = m,
                  ev["kind"]?.stringValue == "checks_released" else { continue }
            XCTAssertEqual(ev["paneId"]?.stringValue, worker.pane)
            released = ev["checks"]?.objectValue
        }
        let handed = try XCTUnwrap(released, "Keep as tab hands the checks over")
        XCTAssertEqual(handed["due"]?.boolValue, true)
        XCTAssertEqual(handed["held"]?.boolValue, true)
        XCTAssertEqual(handed["passed"]?.boolValue, false)
        XCTAssertEqual(handed["rounds"]?.intValue, 1)
        XCTAssertFalse((handed["root"]?.stringValue ?? "").isEmpty)
        try report(worker)
        try turn(worker, in: repo)
        usleep(1_500_000)
        XCTAssertEqual(runs, 1, "the window checks it now")
        XCTAssertEqual(mailCount(worker), 1)
    }

    /// The ids of the sessions cortlandd runs.
    private func sessionIDs() throws -> [String] {
        let fd = try connect()
        write(try DaemonMessage.list.encoded(), to: fd)
        while let m = try message(fd, timeout: 5) {
            if case .sessionList(let list) = m { return list.sessions.map(\.sessionId) }
        }
        return []
    }

    func testTaskDoneEndsAHeadlessWorkerTheAgentViewShows() throws {
        try startDaemon(config: "")
        let repo = try makeRepo()
        _ = try attachWindow()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)

        // The agent view shows it: a window is attached, but no pane holds it.
        let view = try connect()
        write(try DaemonMessage.attach(AttachRequest(sessionId: worker.session, cols: 80, rows: 24,
                                                     keepHeadless: true)).encoded(), to: view)
        usleep(300_000)
        XCTAssertTrue(try sessionIDs().contains(worker.session))

        let accepted = try run(lead, ["action": "task_accept", "pane_id": worker.pane, "text": "Thanks"])
        XCTAssertEqual(accepted["ok"] as? Bool, true, "\(accepted)")
        let done = try run(lead, ["action": "task_done", "task": task, "force": false])
        XCTAssertEqual(done["ok"] as? Bool, true, "\(done)")
        try waitUntil("task done ends the headless worker") { try !self.sessionIDs().contains(worker.session) }
    }

    func testVerifyOnAHeadlessWorkerWithNoWindow() throws {
        try startDaemon(config: verifyTable(sleep: 1))
        let repo = try makeRepo()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)

        let failed = try sendControl(["action": "verify_run", "pane_id": worker.pane, "wait": true], timeout: 20)
        XCTAssertEqual(failed["ok"] as? Bool, true, "\(failed)")
        let result = try XCTUnwrap(failed["result"] as? [String: Any])
        XCTAssertEqual(result["status"] as? String, "done")
        XCTAssertEqual(result["failed"] as? Int, 1)
        let check = try XCTUnwrap((result["checks"] as? [[String: Any]])?.first)
        XCTAssertEqual(check["name"] as? String, "t")
        XCTAssertEqual(check["state"] as? String, "failed")
        XCTAssertEqual(check["exit_code"] as? Int, 1)
        XCTAssertTrue((check["output_tail"] as? String ?? "").contains("BOOM"))
        XCTAssertEqual(mailCount(worker), 0, "asked for: nothing is sent")

        // From the worker itself, with no pane named; without --wait it only starts.
        try "".write(to: root.appendingPathComponent("pass"), atomically: true, encoding: .utf8)
        let started = try run(worker, ["action": "verify_run"])
        XCTAssertEqual((started["result"] as? [String: Any])?["status"] as? String, "running", "\(started)")
        let passed = try run(worker, ["action": "verify_run", "wait": true])
        XCTAssertEqual((passed["result"] as? [String: Any])?["passed"] as? Int, 1, "\(passed)")
        XCTAssertEqual(runs, 2, "the second joined the run under way")
    }

    func testVerifyOnAHeadlessWorkerReusesAPassOnAnUnchangedTree() throws {
        try startDaemon(config: verifyTable())
        let repo = try makeRepo()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)
        try "".write(to: root.appendingPathComponent("pass"), atomically: true, encoding: .utf8)

        let first = try XCTUnwrap(try run(worker, ["action": "verify_run", "wait": true])["result"] as? [String: Any])
        XCTAssertEqual(first["passed"] as? Int, 1, "\(first)")
        XCTAssertNil(first["reused"])
        XCTAssertEqual(runs, 1)

        // Nothing changed: the pass is the answer, with or without --wait.
        let again = try XCTUnwrap(try run(worker, ["action": "verify_run", "wait": true])["result"] as? [String: Any])
        XCTAssertEqual(again["reused"] as? Bool, true, "\(again)")
        XCTAssertEqual(again["status"] as? String, "done")
        XCTAssertEqual(again["passed"] as? Int, 1)
        XCTAssertEqual((again["checks"] as? [[String: Any]])?.first?["state"] as? String, "passed")
        let noWait = try XCTUnwrap(try run(worker, ["action": "verify_run"])["result"] as? [String: Any])
        XCTAssertEqual(noWait["reused"] as? Bool, true, "\(noWait)")
        XCTAssertEqual(runs, 1)

        // The worker edits, checks its work, ends its turn and reports: the
        // checks for that turn are the ones it just ran.
        try status(worker, "busy")
        usleep(700_000)
        try "edit\n".write(to: repo.appendingPathComponent("work.txt"), atomically: true, encoding: .utf8)
        let checked = try XCTUnwrap(try run(worker, ["action": "verify_run", "wait": true])["result"] as? [String: Any])
        XCTAssertNil(checked["reused"], "\(checked)")
        XCTAssertEqual(runs, 2)
        try status(worker, "done")
        try report(worker)
        usleep(1_500_000)
        XCTAssertEqual(runs, 2, "the report's checks reused the pass")
        XCTAssertEqual(mailCount(worker), 0)

        // A changed file runs them.
        try "more\n".write(to: repo.appendingPathComponent("work.txt"), atomically: true, encoding: .utf8)
        let changed = try XCTUnwrap(try run(worker, ["action": "verify_run", "wait": true])["result"] as? [String: Any])
        XCTAssertNil(changed["reused"], "\(changed)")
        XCTAssertEqual(runs, 3)

        // A failure isn't reused: the same files run again.
        try FileManager.default.removeItem(at: root.appendingPathComponent("pass"))
        try "fail\n".write(to: repo.appendingPathComponent("work.txt"), atomically: true, encoding: .utf8)
        let failed = try XCTUnwrap(try run(worker, ["action": "verify_run", "wait": true])["result"] as? [String: Any])
        XCTAssertEqual(failed["failed"] as? Int, 1, "\(failed)")
        try "".write(to: root.appendingPathComponent("pass"), atomically: true, encoding: .utf8)
        let rerun = try XCTUnwrap(try run(worker, ["action": "verify_run", "wait": true])["result"] as? [String: Any])
        XCTAssertNil(rerun["reused"], "\(rerun)")
        XCTAssertEqual(rerun["passed"] as? Int, 1)
        XCTAssertEqual(runs, 5)
    }

    /// Drops a control request in the agent's folder; `answer` waits for its reply.
    private func post(_ agent: Agent, _ request: [String: Any]) throws -> URL {
        let tag = UUID().uuidString.prefix(8)
        try JSONSerialization.data(withJSONObject: request).write(to: agent.dir.appendingPathComponent("\(tag).req"),
                                                                  options: .atomic)
        return agent.dir.appendingPathComponent("\(tag).rep")
    }

    private func answer(_ rep: URL, timeout: TimeInterval = 30) throws -> [String: Any] {
        try waitUntil("a reply", timeout: timeout) { FileManager.default.fileExists(atPath: rep.path) }
        return (try? JSONSerialization.jsonObject(with: Data(contentsOf: rep)) as? [String: Any]) ?? [:]
    }

    func testALockWaitDoesNotCountAgainstAHeadlessChecksTimeout() throws {
        // 1 s to run: the first waits 2 s for a lock, then passes; the second
        // waits longer than lock_wait_seconds and gives up.
        try startDaemon(config: """
        [verify]
        timeout_seconds = 1
        lock_wait_seconds = 3
        commands = [
          { name = "build", run = '''echo "waiting build" >&$CORTLAND_LOCK_FD; sleep 2; echo acquired >&$CORTLAND_LOCK_FD''' },
          { name = "db", run = '''echo "waiting db" >&$CORTLAND_LOCK_FD; sleep 20''' },
        ]
        """)
        let repo = try makeRepo()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)
        let reply = try sendControl(["action": "verify_run", "pane_id": worker.pane, "wait": true], timeout: 30)
        let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
        let checks = try XCTUnwrap(result["checks"] as? [[String: Any]])
        XCTAssertEqual(checks.map { $0["state"] as? String }, ["passed", "wait_timed_out"], "\(checks)")
        XCTAssertEqual(checks[0]["lock"] as? String, "build")
        XCTAssertGreaterThanOrEqual(checks[0]["lock_wait_ms"] as? Int ?? 0, 1500)
        XCTAssertLessThan(checks[0]["run_ms"] as? Int ?? 9999, 1000)
        XCTAssertEqual(checks[1]["exit_kind"] as? String, "wait_timeout")
        XCTAssertTrue((checks[1]["reason"] as? String ?? "").hasPrefix("gave up after waiting 3 s for db"), "\(checks[1])")
        XCTAssertEqual(result["failed"] as? Int, 1)
        XCTAssertNotNil(result["checks_wait_ms"])
        let evidence = try XCTUnwrap(result["evidence"] as? [String: Any])
        XCTAssertEqual(evidence["revision"] as? String,
                       try git(repo, ["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(evidence["tree"] as? String, evidence["tree_after"] as? String)
        XCTAssertNil(evidence["inputs_changed"])
    }

    func testHeavyChecksInWorktreesOfOneRepositoryTakeTurns() throws {
        try startDaemon(config: "[queue]\nheavy_checks = 1\n" + heldVerifyTable())
        try "".write(to: root.appendingPathComponent("pass"), atomically: true, encoding: .utf8)
        let repo = try makeRepo()
        let tree = root.appendingPathComponent("wt")
        try git(repo, ["worktree", "add", "-q", "--detach", tree.path])
        let (leadA, taskA) = try startLead(in: repo)
        let (leadB, taskB) = try startLead(in: tree)
        let a = try startWorker(lead: leadA, task: taskA)
        let b = try startWorker(lead: leadB, task: taskB)

        let first = try post(a, ["action": "verify_run", "wait": true])
        try waitUntil("A's checks start") { self.runs == 1 }
        let second = try post(b, ["action": "verify_run", "wait": true])
        usleep(300_000)
        // Without --wait: told at once that it waits, and why.
        let told = try XCTUnwrap(try sendControl(["action": "verify_run", "pane_id": b.pane])["result"] as? [String: Any])
        XCTAssertEqual(told["status"] as? String, "waiting", "\(told)")
        XCTAssertTrue((told["reason"] as? String ?? "").hasPrefix("waiting for heavy checks: 1 of 1 at once in repo running"),
                      "\(told)")
        XCTAssertEqual(runs, 1, "B's checks haven't started")
        usleep(1_600_000)  // the wait B reports below, 1.5 s or more, is already counting
        XCTAssertEqual(runs, 1, "B's checks haven't started")
        try "".write(to: checksRelease, atomically: true, encoding: .utf8)

        let ra = try XCTUnwrap(try answer(first)["result"] as? [String: Any])
        let rb = try XCTUnwrap(try answer(second)["result"] as? [String: Any])
        XCTAssertEqual(ra["passed"] as? Int, 1, "\(ra)")
        XCTAssertEqual(rb["passed"] as? Int, 1, "\(rb)")
        XCTAssertLessThan(ra["checks_wait_ms"] as? Int ?? -1, 1000)
        XCTAssertGreaterThanOrEqual(rb["checks_wait_ms"] as? Int ?? 0, 1500, "B waited for A's run")
        XCTAssertEqual(runs, 2, "B's waiting calls shared one run")

        // Another repository doesn't wait for this one's permit.
        let other = try makeRepo("other")
        let (leadC, taskC) = try startLead(in: other)
        let c = try startWorker(lead: leadC, task: taskC)
        try FileManager.default.removeItem(at: checksRelease)
        try "x\n".write(to: repo.appendingPathComponent("changed.txt"), atomically: true, encoding: .utf8)
        let busy = try post(a, ["action": "verify_run", "wait": true, "full": true])
        try waitUntil("A's checks start again") { self.runs == 3 }
        let free = try XCTUnwrap(try sendControl(["action": "verify_run", "pane_id": c.pane])["result"] as? [String: Any])
        XCTAssertEqual(free["status"] as? String, "running", "\(free)")
        try "".write(to: checksRelease, atomically: true, encoding: .utf8)
        _ = try answer(busy)
    }

    func testAWaitForTheHeavyCheckPermitGivesUpAfterCheckWait() throws {
        try startDaemon(config: "[queue]\nheavy_checks = 1\ncheck_wait = \"1s\"\n" + verifyTable(sleep: 4))
        let repo = try makeRepo()
        let tree = root.appendingPathComponent("wt")
        try git(repo, ["worktree", "add", "-q", "--detach", tree.path])
        let (leadA, taskA) = try startLead(in: repo)
        let (leadB, taskB) = try startLead(in: tree)
        let a = try startWorker(lead: leadA, task: taskA)
        let b = try startWorker(lead: leadB, task: taskB)
        let first = try post(a, ["action": "verify_run", "wait": true])
        try waitUntil("A's checks start") { self.runs == 1 }
        let started = Date()
        let gaveUp = try run(b, ["action": "verify_run", "wait": true])
        XCTAssertEqual(gaveUp["ok"] as? Bool, false, "\(gaveUp)")
        XCTAssertEqual(gaveUp["error"] as? String, "gave up after waiting 1s for repo's heavy checks (check_wait)")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.5)
        _ = try answer(first)
        XCTAssertEqual(runs, 1, "B's checks never ran")
    }

    func testChecksKeepCortlanddUpAndStopWhenTheSessionEnds() throws {
        // Before cortlandd starts: git can take longer than its idle timeout here.
        let repo = try makeRepo()
        try startDaemon(config: "[verify]\ncommands = [{ name = \"slow\", run = \"echo $$ > \(root.path)/check.pid; exec sleep 30\" }]\n",
                        idleTimeoutMs: 300, extraArgs: ["--exited-ttl", "0"])
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)
        try turn(worker, in: repo)
        try report(worker)
        let pidFile = root.appendingPathComponent("check.pid")
        try waitUntil("the check starts") { FileManager.default.fileExists(atPath: pidFile.path) }
        usleep(200_000)
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0, "running")

        // The lead goes; the check goes on, and so does cortlandd.
        try "".write(to: lead.dir.appendingPathComponent("exit"), atomically: true, encoding: .utf8)
        usleep(1_500_000)
        XCTAssertTrue(daemon?.isRunning == true)
        XCTAssertEqual(kill(pid, 0), 0, "still running")

        // The worker ends: its check is killed, and cortlandd can go.
        try "".write(to: worker.dir.appendingPathComponent("exit"), atomically: true, encoding: .utf8)
        try waitUntil("the check is killed") { kill(pid, 0) != 0 && errno == ESRCH }
        try waitUntil("cortlandd exits once idle", timeout: 15) { self.daemon?.isRunning == false }
    }
}
