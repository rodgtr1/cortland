import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import Darwin
import Foundation
import XCTest
@testable import Cortland

/// cortlandd scans the turns of the workers it runs with no pane for risky
/// changes (DaemonRisk.swift): the real binary, with stand-in agents whose
/// turns the test drives. The rig is HeadlessChecksDaemonTests'.
final class HeadlessRiskDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var standinPath: String!
    private var processes: [Process] = []
    private var openFds: [Int32] = []
    private var decoders: [Int32: DaemonFrameDecoder] = [:]
    /// All each window was told.
    private var heard: [Int32: [[String: JSONValue]]] = [:]

    private static let stripe = "possible Stripe key in "

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortlandrisk-\(UUID().uuidString.prefix(8))")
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
        for p in processes where p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        processes = []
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

    private func configure(alarm: Bool = true) throws {
        try "[approval]\nmode = \"ask\"\n[alarm]\nenabled = \(alarm)\n".write(toFile: configPath, atomically: true, encoding: .utf8)
    }

    private var log: URL { root.appendingPathComponent("daemon.log") }
    /// Every git cortlandd runs is written here as it starts and ends.
    private var gitTrace: URL { root.appendingPathComponent("git.trace") }

    /// With `takeover`, a new build takes over from the one running.
    private func startDaemon(alarm: Bool = true, takeover: Bool = false, extraArgs: [String] = []) throws {
        try configure(alarm: alarm)
        let old = processes.last
        let p = Process()
        p.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd")
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath]
            + (takeover ? ["--takeover"] : []) + extraArgs
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "CORTLAND_DAEMON_BUILD_ID": "build\(processes.count)",
                         "GIT_TRACE2_EVENT": gitTrace.path]
        p.currentDirectoryURL = root
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        p.standardError = handle
        try p.run()
        processes.append(p)
        if takeover { try waitUntil("the old cortlandd hands over") { old?.isRunning == false } }
        try waitUntil("cortlandd listens") {
            DaemonSocket.isControlSocketAlive(self.socketPath) && DaemonSocket.isControlSocketAlive(self.controlSocketPath)
        }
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

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, line: UInt = #line,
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
        decoders[fd] = nil
        heard[fd] = nil
        write(try DaemonMessage.hello(version: DaemonProtocol.protocolVersion).encoded(), to: fd)
        _ = try message(fd, timeout: 5)
        return fd
    }

    private func close(_ fd: Int32) {
        Darwin.close(fd)
        openFds.removeAll { $0 == fd }
        decoders[fd] = nil
    }

    private func attachWindow(headlessChecks: Bool = true) throws -> (fd: Int32, ack: WindowAttachAck) {
        let fd = try connect()
        write(try DaemonMessage.windowAttach(WindowAttachRequest(
            controlSocketPath: controlSocketPath, configPath: configPath, headlessChecks: headlessChecks)).encoded(), to: fd)
        guard case .windowAttachAck(let ack)? = try message(fd, timeout: 5), ack.ok else {
            throw NSError(domain: "HeadlessRiskDaemonTests", code: 1)
        }
        return (fd, ack)
    }

    private func update(_ window: Int32, _ update: [String: JSONValue]) throws {
        write(try DaemonMessage.windowUpdate(update).encoded(), to: window)
    }

    /// Reads what the window is told until `done`, or for `timeout`.
    @discardableResult
    private func listen(_ window: Int32, timeout: TimeInterval = 15, until done: () throws -> Bool = { false }) throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try done() { return true }
            if case .stateEvent(let ev)? = try message(window, timeout: min(0.1, max(0.01, deadline.timeIntervalSinceNow))) {
                heard[window, default: []].append(ev)
            }
        }
        return try done()
    }

    private func events(_ window: Int32, _ kind: String, _ agent: Agent? = nil) -> [[String: JSONValue]] {
        (heard[window] ?? []).filter {
            $0["kind"]?.stringValue == kind && (agent == nil || $0["sessionId"]?.stringValue == agent?.session)
        }
    }

    private func messages(_ risk: [String: JSONValue]?) -> [String] {
        (risk?["warnings"]?.arrayValue ?? []).compactMap(\.objectValue)
            .filter { $0["ignored"]?.boolValue != true }.compactMap { $0["message"]?.stringValue }.sorted()
    }

    /// The warnings the window was last told of.
    private func told(_ window: Int32, _ agent: Agent) -> [String] {
        messages(events(window, "risk_warnings", agent).last?["risk"]?.objectValue)
    }

    private func waitTold(_ window: Int32, _ agent: Agent, _ wanted: [String], line: UInt = #line) throws {
        XCTAssertTrue(try listen(window) { told(window, agent) == wanted.sorted() },
                      "told \(told(window, agent)), not \(wanted)", line: line)
    }

    private func entry(_ agent: Agent, _ ack: WindowAttachAck) -> [String: JSONValue]? {
        ack.snapshot?["sessions"]?.objectValue?[agent.session]?.objectValue
    }

    /// What a window that opens now is told of `agent`.
    private func entry(_ agent: Agent) throws -> [String: JSONValue]? {
        let window = try attachWindow()
        defer { close(window.fd) }
        return entry(agent, window.ack)
    }

    private func waitListed(_ agent: Agent, _ wanted: [String], line: UInt = #line) throws {
        var last: [String] = []
        try waitUntil("\(wanted)", line: line) {
            last = self.messages(try self.entry(agent)?["risk"]?.objectValue)
            return last == wanted.sorted()
        }
        XCTAssertEqual(last, wanted.sorted(), line: line)
    }

    private struct Agent {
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
            throw NSError(domain: "HeadlessRiskDaemonTests", code: 2)
        }
        // Detached, as a pane whose window has gone.
        Darwin.close(fd)
        openFds.removeAll { $0 == fd }
        decoders[fd] = nil
        let lead = Agent(pane: pane, session: sid, dir: dir, log: log)
        try waitUntil("the lead starts") { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ready").path) }
        let made = try run(lead, ["action": "task_new", "text": "Risky changes"])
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

    private func startWorker(in repo: URL) throws -> Agent {
        let (lead, task) = try startLead(in: repo)
        return try startWorker(lead: lead, task: task)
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

    /// The snapshots taken in `repo`: cortlandd's own, or a window's.
    private func snapshots(_ repo: URL, _ prefix: String = TurnSnapshots.daemonRefPrefix) throws -> Int {
        try git(repo, ["for-each-ref", "--format=%(refname)", prefix]).split(separator: "\n").count
    }

    /// Whether the git that ends a turn's baseline (`RiskTurn.captureBaseline`
    /// reads the remote branches last) has ended since the last snapshot in `repo`.
    private func baselineTaken(in repo: URL) throws -> Bool {
        var reading: Set<String> = []
        var taken = false
        for line in try String(contentsOf: gitTrace, encoding: .utf8).split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let sid = event["sid"] as? String else { continue }
            if event["event"] as? String == "atexit", reading.contains(sid) { taken = true }
            guard event["event"] as? String == "start", let argv = event["argv"] as? [String],
                  argv.contains(where: { $0.hasSuffix(repo.path) }) else { continue }
            if argv.contains("update-ref"), argv.last == "" {
                reading = []
                taken = false
            } else if argv.contains("for-each-ref"), argv.last == "refs/remotes" {
                reading.insert(sid)
            }
        }
        return taken
    }

    /// The agent works, and cortlandd has its snapshot and baseline.
    private func begin(_ agent: Agent, in repo: URL, line: UInt = #line) throws {
        let before = try snapshots(repo)
        try status(agent, "busy")
        try waitUntil("the turn's snapshot", line: line) { try self.snapshots(repo) > before }
        // Hooks are compared with the baseline, which more git takes after the snapshot.
        try waitUntil("the turn's baseline", line: line) { try self.baselineTaken(in: repo) }
        usleep(200_000)  // cortlandd reads that git's answer
    }

    private func turn(_ agent: Agent, in repo: URL, line: UInt = #line, _ edit: () throws -> Void) throws {
        try begin(agent, in: repo, line: line)
        try edit()
        try status(agent, "done")
    }

    private func put(_ text: String, _ path: String, in repo: URL) throws {
        try text.write(to: repo.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }

    /// Built here, so this file holds nothing that looks like a key.
    private var key: String { RiskScanTests.fakeKey("sk_live_", 24) }

    private func attach(_ agent: Agent, keepHeadless: Bool) throws -> Int32 {
        try attached(agent, keepHeadless: keepHeadless).fd
    }

    /// Also the turn under way that the answer carries.
    private func attached(_ agent: Agent, keepHeadless: Bool = false) throws -> (fd: Int32, turn: [String: JSONValue]?) {
        let fd = try connect()
        write(try DaemonMessage.attach(AttachRequest(sessionId: agent.session, cols: 80, rows: 24,
                                                     keepHeadless: keepHeadless ? true : nil)).encoded(), to: fd)
        guard case .attached(let reply)? = try message(fd, timeout: 5) else {
            throw NSError(domain: "HeadlessRiskDaemonTests", code: 3)
        }
        XCTAssertTrue(reply.ok)
        usleep(300_000)
        return (fd, reply.agentState?.turn)
    }

    private func end(_ agent: Agent) throws {
        try "".write(to: agent.dir.appendingPathComponent("exit"), atomically: true, encoding: .utf8)
    }

    private func sessionIDs() throws -> [String] {
        let fd = try connect()
        defer { close(fd) }
        write(try DaemonMessage.list.encoded(), to: fd)
        while let m = try message(fd, timeout: 5) {
            if case .sessionList(let list) = m { return list.sessions.map(\.sessionId) }
        }
        return []
    }

    /// Asks to ignore the first warning the window knows; the answer's error.
    private func ignoreFirst(_ window: Int32, _ agent: Agent, known: [String: JSONValue]?, scope: String = "warning",
                             request: Int = 1) throws -> String? {
        let id = try XCTUnwrap(known?["warnings"]?.arrayValue?.first?.objectValue?["fingerprint"]?.stringValue)
        try update(window, ["kind": .string("risk_ignore"), "request": .number(Double(request)),
                            "sessionId": .string(agent.session), "id": .string(id), "scope": .string(scope)])
        return try answer(window, request)
    }

    private func answer(_ window: Int32, _ request: Int) throws -> String? {
        let find = { self.events(window, "risk_answer").first { $0["request"]?.intValue == request } }
        XCTAssertTrue(try listen(window) { find() != nil }, "no answer to \(request)")
        return find()?["error"]?.stringValue
    }

    // MARK: - Tests

    func testRiskHeadlessEndToEnd() throws {
        try startDaemon()
        let repo = try makeRepo()
        let worker = try startWorker(in: repo)
        try turn(worker, in: repo) { try put("ordinary\n", "code.txt", in: repo) }
        usleep(800_000)
        XCTAssertEqual(messages(try entry(worker)?["risk"]?.objectValue), [])
        // It hasn't reported, and is scanned all the same.
        try turn(worker, in: repo) { try put("x\nconst k = '\(key)'\n", "pay.ts", in: repo) }
        let stripe = Self.stripe + "pay.ts:2"
        try waitListed(worker, [stripe])
        try turn(worker, in: repo) { try put("later\n", "code.txt", in: repo) }
        usleep(800_000)
        try waitListed(worker, [stripe])

        // Taken over mid-turn: the hooks it's compared with go along. The turn changes only a hook.
        try begin(worker, in: repo)
        try startDaemon(takeover: true)
        try waitListed(worker, [stripe])
        try put("#!/bin/sh\n", ".git/hooks/pre-push", in: repo)
        try status(worker, "done")
        let hook = "git hook added: pre-push"
        try waitListed(worker, [stripe, hook])

        // Its turn ends with its program, which the warnings outlive.
        try begin(worker, in: repo)
        try put("x\n", "Jenkinsfile", in: repo)
        try end(worker)
        let ci = "CI file added: Jenkinsfile"
        try waitListed(worker, [stripe, hook, ci])
        let window = try attachWindow()
        XCTAssertTrue(window.ack.capabilities?.contains("risk_alarm") == true)
        let known = entry(worker, window.ack)
        XCTAssertEqual(known?["kept"]?.boolValue, true)
        XCTAssertNil(try ignoreFirst(window.fd, worker, known: known?["risk"]?.objectValue))
        XCTAssertTrue(try listen(window.fd) { told(window.fd, worker).count == 2 })
        close(window.fd)
        XCTAssertEqual(messages(try entry(worker)?["risk"]?.objectValue).count, 2)

        // Nowhere does the key appear.
        let told = String(decoding: try JSONEncoder().encode(heard.values.flatMap { $0 } + [known ?? [:]]), as: UTF8.self)
        XCTAssertTrue(told.contains(stripe))
        XCTAssertFalse(told.contains(key))
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        var looked = 0
        while let file = files?.nextObject() as? URL {
            guard !file.path.contains("/repo/"), let data = try? Data(contentsOf: file) else { continue }
            looked += 1
            XCTAssertNil(data.range(of: Data(key.utf8)), file.path)
        }
        XCTAssertGreaterThan(looked, 2)
    }

    func testRiskScansOnceWithAWindow() throws {
        try startDaemon()
        let repo = try makeRepo()
        let window = try attachWindow()
        let worker = try startWorker(in: repo)
        try turn(worker, in: repo) { try put("x\n", "Jenkinsfile", in: repo) }
        let one = "CI file added: Jenkinsfile", two = "CI file added: .gitlab-ci.yml"
        try waitTold(window.fd, worker, [one])
        // The agent view shows it: still cortlandd's.
        let view = try attach(worker, keepHeadless: true)
        try turn(worker, in: repo) { try put("x\n", ".gitlab-ci.yml", in: repo) }
        try waitTold(window.fd, worker, [one, two])
        XCTAssertEqual(try snapshots(repo), 2)
        XCTAssertEqual(try snapshots(repo, TurnSnapshots.windowRefPrefix), 0, "the window's are its own")

        // Undone: gone once the panel opens.
        try FileManager.default.removeItem(at: repo.appendingPathComponent("Jenkinsfile"))
        try update(window.fd, ["kind": .string("risk_recheck"), "sessionId": .string(worker.session)])
        try waitTold(window.fd, worker, [two])

        // Kept as a tab: the window's from here on.
        close(view)
        let tab = try attach(worker, keepHeadless: false)
        let events = events(window.fd, "risk_warnings", worker).count
        try status(worker, "busy")
        usleep(800_000)
        try put("x\n", "azure-pipelines.yml", in: repo)
        try status(worker, "done")
        try listen(window.fd, timeout: 1.5)
        XCTAssertEqual(try snapshots(repo), 2)
        XCTAssertEqual(self.events(window.fd, "risk_warnings", worker).count, events)
        close(tab)
        // Its warnings are still kept for the window.
        try waitListed(worker, [two])
    }

    /// Kept as a tab in the middle of a turn that has changed a hook, before
    /// and after cortlandd has its snapshot: the window scans it, from its start.
    @MainActor
    func testRiskKeptAsATabInTheMiddleOfATurn() throws {
        try startDaemon()
        let repo = try makeRepo()
        let (lead, task) = try startLead(in: repo)
        for early in [false, true] {
            let worker = try startWorker(lead: lead, task: task)
            let window = try Window(self)
            let hook = early ? "pre-commit" : "pre-push"
            if early {
                try status(worker, "busy")
            } else {
                try begin(worker, in: repo)
                try put("#!/bin/sh\n", ".git/hooks/" + hook, in: repo)
            }
            window.here = [try XCTUnwrap(UUID(uuidString: worker.pane))]
            let tab = try attached(worker)
            window.headless.remove(paneID: try XCTUnwrap(UUID(uuidString: worker.pane)))
            window.center.keptHere(try XCTUnwrap(UUID(uuidString: worker.pane)))
            XCTAssertTrue(try listen(window) { !events(window.fd, "turn_released", worker).isEmpty })
            if early { try put("#!/bin/sh\n", ".git/hooks/" + hook, in: repo) }
            XCTAssertEqual(tab.turn?["state"]?.stringValue, "working")
            if !early { XCTAssertEqual(tab.turn?["baseline"], events(window.fd, "turn_released", worker).last?["baseline"]) }
            let taken = try snapshots(repo)
            try status(worker, "done")
            try listen(window, timeout: 1)
            XCTAssertTrue(events(window.fd, "risk_warnings", worker).isEmpty, "cortlandd scanned it too")
            XCTAssertEqual(try endTakenUp(worker, of: window, in: repo), ["git hook added: " + hook])
            XCTAssertEqual(try snapshots(repo), taken)
            window.center.disconnect()
            close(tab.fd)
            close(window.fd)
            try waitListed(worker, ["git hook added: " + hook])
        }
    }

    // MARK: - Panes with no window

    /// The window scans a turn it took up in the middle, as MainWindowController does.
    @MainActor
    private func endTakenUp(_ agent: Agent, of window: Window, in repo: URL, line: UInt = #line) throws -> [String] {
        let pane = try XCTUnwrap(UUID(uuidString: agent.pane))
        let baseline = try XCTUnwrap(RiskBaselines.shared.takeUp(paneID: pane), line: line)
        window.center.turnEnded(paneID: pane, scan: RiskBaselines.shared.scanTurn(root: repo.path, from: baseline))
        try listen(window, timeout: 0.5)
        return shown(window, agent)
    }

    /// A window's snapshot of a turn that begins, and what it tells cortlandd.
    @MainActor
    private func beginInWindow(_ agent: Agent, of window: Window, in repo: URL) throws {
        let pane = try XCTUnwrap(UUID(uuidString: agent.pane))
        let startedAt = Date()
        let snapshot = try TurnSnapshots(refPrefix: TurnSnapshots.windowRefPrefix)
            .takeSnapshot(paneID: pane, repositoryRoot: repo.path, isSessionStart: false)
        let baseline = try XCTUnwrap(RiskBaselines.shared.capture(paneID: pane, workingDirectory: repo.path, snapshot: snapshot))
        window.center.turnStarted(paneID: pane, at: startedAt, baseline: baseline)
        try listen(window, timeout: 0.3)
    }

    /// Whichever way the window comes and goes.
    @MainActor
    func testRiskPaneWithNoWindow() throws {
        try startDaemon()
        let repo = try makeRepo()
        let lead = try startLead(in: repo).agent
        let ci = "CI file added: Jenkinsfile", push = "git hook added: pre-push", commit = "git hook added: pre-commit"

        // Begun and ended alone; the window hears of it.
        let window = try Window(self)
        try turn(lead, in: repo) { try put("x\n", "Jenkinsfile", in: repo) }
        XCTAssertTrue(try listen(window) { shown(window, lead) == [ci] }, "\(shown(window, lead))")
        XCTAssertEqual(try snapshots(repo), 1)

        // Begun in the window, which closes: the hook shows its baseline came along.
        let tab = try attached(lead)
        XCTAssertNil(tab.turn)
        try status(lead, "busy")
        try beginInWindow(lead, of: window, in: repo)
        try put("#!/bin/sh\n", ".git/hooks/pre-push", in: repo)
        window.center.disconnect()
        close(tab.fd)
        close(window.fd)
        usleep(200_000)
        try status(lead, "done")
        try waitListed(lead, [ci, push])
        XCTAssertEqual(try snapshots(repo), 1, "the window took it")

        // Begun alone, through an upgrade, and ended in a window opened meanwhile.
        let before = Int64(Date().timeIntervalSince1970 * 1000)
        try begin(lead, in: repo)
        let after = Int64(Date().timeIntervalSince1970 * 1000)
        try put("#!/bin/sh\n", ".git/hooks/pre-commit", in: repo)
        try startDaemon(takeover: true)
        let again = try Window(self)
        let pane = try XCTUnwrap(UUID(uuidString: lead.pane))
        again.here = [pane]
        let back = try attached(lead)
        XCTAssertEqual(back.turn?["state"]?.stringValue, "working")
        let startedAt = try XCTUnwrap(back.turn?["startedAtMs"]?.int64Value)
        XCTAssertTrue((before...after).contains(startedAt))
        again.center.turnGoesOn(paneID: pane, baseline: back.turn?["baseline"])
        try status(lead, "done")
        try listen(again, timeout: 1)
        XCTAssertTrue(events(again.fd, "risk_warnings", lead).isEmpty, "cortlandd scanned it too")
        XCTAssertEqual(try endTakenUp(lead, of: again, in: repo), [ci, commit, push])
        again.center.disconnect()
        close(back.fd)
        close(again.fd)
        try waitListed(lead, [ci, commit, push])
    }

    /// A turn that ends just as the window attaches is cortlandd's still, and
    /// one that ends with its program too.
    @MainActor
    func testRiskEndedAsTheWindowAttaches() throws {
        try startDaemon()
        let repo = try makeRepo()
        let lead = try startLead(in: repo).agent
        let window = try Window(self)
        try begin(lead, in: repo)
        try put("x\n", "Jenkinsfile", in: repo)
        try status(lead, "done")
        let tab = try attached(lead)
        XCTAssertNil(tab.turn)
        XCTAssertTrue(try listen(window) { shown(window, lead) == ["CI file added: Jenkinsfile"] })
        try listen(window, timeout: 0.5)
        XCTAssertEqual(events(window.fd, "risk_warnings", lead).count, 1)
        window.center.disconnect()
        close(tab.fd)
        close(window.fd)
        try waitListed(lead, ["CI file added: Jenkinsfile"])

        try begin(lead, in: repo)
        try put("x\n", ".gitlab-ci.yml", in: repo)
        try end(lead)
        try waitListed(lead, ["CI file added: .gitlab-ci.yml", "CI file added: Jenkinsfile"])
    }

    /// A window's word on a turn that's over says nothing of the next one.
    @MainActor
    func testRiskTurnThatIsOverIsIgnored() throws {
        try startDaemon()
        let repo = try makeRepo()
        let lead = try startLead(in: repo).agent
        let window = try Window(self)
        var baseline = RiskBaseline()
        baseline.commit = "0123456789"
        let pane = try XCTUnwrap(UUID(uuidString: lead.pane))
        var tab = try attached(lead)
        try status(lead, "busy")
        let startedAt = Date()
        window.center.turnStarted(paneID: pane, at: startedAt, baseline: baseline)
        usleep(200_000)
        close(tab.fd)
        tab = try attached(lead)
        XCTAssertEqual(tab.turn?["baseline"]?.objectValue?["commit"]?.stringValue, "0123456789")
        try status(lead, "done")
        for next in ["done", "busy"] {
            try status(lead, next)
            window.center.turnStarted(paneID: pane, at: startedAt, baseline: baseline)
            usleep(200_000)
            close(tab.fd)
            tab = try attached(lead)
            XCTAssertNil(tab.turn, next)
        }
        close(tab.fd)
    }

    /// Of a pane's warnings, cortlandd looks again at those where it scanned
    /// the pane, and not in a checkout that only the window named.
    @MainActor
    func testRiskPaneRecheckedWhereCortlanddScannedIt() throws {
        try startDaemon()
        let repo = try makeRepo(), other = try makeRepo("other")
        let lead = try startLead(in: repo).agent
        let window = try Window(self)
        for checkout in [repo, other] {
            try turn(lead, of: window, in: checkout) { try put("x\n", "Jenkinsfile", in: checkout) }
            try FileManager.default.removeItem(at: checkout.appendingPathComponent("Jenkinsfile"))
        }
        // Its second look runs git in the background.
        XCTAssertTrue(try listen(window) { shown(window, lead).count == 1 })
        window.center.disconnect()
        close(window.fd)
        let roots = { try (self.entry(lead)?["risk"]?.objectValue?["warnings"]?.arrayValue ?? [])
            .compactMap { ($0.objectValue?["root"]?.stringValue as NSString?)?.lastPathComponent }.sorted() }
        XCTAssertEqual(try roots(), ["other"], "the window looked again at its own")
        // Another in the repository cortlandd is about to scan.
        let again = try Window(self)
        try turn(lead, of: again, in: repo) { try put("x\n", ".gitlab-ci.yml", in: repo) }
        try FileManager.default.removeItem(at: repo.appendingPathComponent(".gitlab-ci.yml"))
        again.center.disconnect()
        close(again.fd)
        let kept = try roots()
        XCTAssertTrue(kept.contains("repo"))
        try turn(lead, in: repo) { try put("plain\n", "a.txt", in: repo) }
        try waitUntil("it looks again") { try !roots().contains("repo") }
        XCTAssertEqual(try roots(), kept.filter { $0 != "repo" })
    }

    // MARK: - A window's own panes

    /// A window as the app has it: `RiskCenter`, connected to the real cortlandd.
    @MainActor
    private final class Window {
        let center: RiskCenter
        let fd: Int32
        var headless = HeadlessWorkers()
        var here: Set<UUID> = []
        var sent: [String] = []
        var taken = 0

        init(_ test: HeadlessRiskDaemonTests) throws {
            center = RiskCenter(store: RiskIgnoreStore(path: test.root.appendingPathComponent(".config/cortland/risk-ignores.json").path))
            let window = try test.attachWindow()
            fd = window.fd
            center.connect { [unowned self, unowned test] in
                self.sent.append($0["kind"]?.stringValue ?? "")
                try? test.update(self.fd, $0)
            }
            let sessions = window.ack.snapshot?["sessions"]?.objectValue ?? [:]
            headless.load(sessions: sessions)
            center.load(sessions: sessions, headless: headless)
        }
    }

    /// Hands the window what cortlandd tells it until `done`, or for `timeout`.
    @MainActor
    @discardableResult
    private func listen(_ window: Window, timeout: TimeInterval = 15, until done: () throws -> Bool = { false }) throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            try listen(window.fd, timeout: 0.05)
            let told = heard[window.fd] ?? []
            for event in told[window.taken...] {
                _ = window.headless.apply(event, here: window.here)
                window.center.apply(event, headless: window.headless, here: window.here)
            }
            window.taken = told.count
            RunLoop.main.run(until: Date() + 0.02)
            if try done() { return true }
        } while Date() < deadline
        return false
    }

    @MainActor
    private func shown(_ window: Window, _ agent: Agent) -> [String] {
        window.center.warnings(paneID: UUID(uuidString: agent.pane)!).map(\.finding.message).sorted()
    }

    /// A turn in one of the window's panes, scanned by the window.
    @MainActor
    private func turn(_ agent: Agent, of window: Window, in repo: URL, _ edit: () throws -> Void) throws {
        let pane = try XCTUnwrap(UUID(uuidString: agent.pane))
        let service = TurnSnapshots(refPrefix: TurnSnapshots.windowRefPrefix)
        let snapshot = try service.takeSnapshot(paneID: pane, repositoryRoot: repo.path, isSessionStart: false)
        var baseline = RiskTurn.captureBaseline(root: repo.path)
        baseline.commit = snapshot.commit
        try edit()
        window.center.turnEnded(paneID: pane, scan: RiskTurn.scanTurn(
            root: repo.path, commit: snapshot.commit, head: snapshot.head ?? "", baseline: baseline,
            changes: try service.changesSinceSnapshot(commit: snapshot.commit, repositoryRoot: repo.path)))
        try listen(window, timeout: 0.5)
    }

    @MainActor
    func testRiskPaneSurvivesTheWindow() throws {
        try startDaemon()
        let repo = try makeRepo()
        let lead = try startLead(in: repo).agent
        let warning = [Self.stripe + "pay.ts:1"]

        let window = try Window(self)
        var tab = try attach(lead, keepHeadless: false)
        try turn(lead, of: window, in: repo) { try put("const k = '\(key)'\n", "pay.ts", in: repo) }
        XCTAssertEqual(shown(window, lead), warning)
        XCTAssertTrue(events(window.fd, "risk_warnings", lead).isEmpty, "not sent back")
        // Cortland quits, and is updated.
        window.center.disconnect()
        close(tab)
        close(window.fd)
        try startDaemon(takeover: true)

        let again = try Window(self)
        XCTAssertEqual(shown(again, lead), warning)
        tab = try attach(lead, keepHeadless: false)
        XCTAssertEqual(shown(again, lead), warning)
        XCTAssertEqual(try snapshots(repo), 0, "cortlandd scanned nothing of it")
        // Undone, it goes, from cortlandd too.
        try turn(lead, of: again, in: repo) {
            try FileManager.default.removeItem(at: repo.appendingPathComponent("pay.ts"))
        }
        XCTAssertTrue(try listen(again) { shown(again, lead).isEmpty }, "\(shown(again, lead))")
        try listen(again, timeout: 0.3)
        close(tab)
        close(again.fd)
        try waitListed(lead, [])
    }

    @MainActor
    func testRiskIgnoredOnAnExitedPane() throws {
        try startDaemon()
        let repo = try makeRepo()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)
        let warning = ["CI file added: Jenkinsfile"]
        let window = try Window(self)
        window.here = [try XCTUnwrap(UUID(uuidString: lead.pane))]
        let tab = try attach(lead, keepHeadless: false)
        // Each has a warning of its own about the same file.
        try begin(worker, in: repo)
        try turn(lead, of: window, in: repo) { try put("x\n", "Jenkinsfile", in: repo) }
        try status(worker, "done")
        XCTAssertTrue(try listen(window) { shown(window, worker) == warning })

        try end(lead)
        XCTAssertTrue(try listen(window) { !events(window.fd, "session_closed", lead).isEmpty })
        XCTAssertFalse(try sessionIDs().contains(lead.session))
        XCTAssertEqual(shown(window, lead), warning, "the pane is still open")

        let pane = try XCTUnwrap(UUID(uuidString: lead.pane))
        let id = try XCTUnwrap(window.center.warnings(paneID: pane).first?.finding.fingerprint)
        window.sent = []
        var answers: [String?] = []
        window.center.ignore(paneID: pane, fingerprint: id, scope: .file) { answers.append($0) }
        XCTAssertEqual(answers, [nil])
        XCTAssertEqual(shown(window, lead), [])
        XCTAssertEqual(window.sent.last, "risk_ignores_changed")
        XCTAssertFalse(window.sent.contains("risk_ignore"))
        XCTAssertEqual(window.center.ignored().list.count, 1)
        // cortlandd reads the file again.
        try waitTold(window.fd, worker, [])
        // One that fails says so.
        window.center.ignore(paneID: pane, fingerprint: "gone", scope: .warning) { answers.append($0) }
        XCTAssertEqual(answers.count, 2)
        XCTAssertNotNil(answers.last ?? nil)
        close(tab)
    }

    /// cortlandd looks at nothing in a checkout only a window named; the
    /// window does.
    @MainActor
    func testRiskRecheckedWhereCortlanddScanned() throws {
        try startDaemon()
        let repo = try makeRepo()
        let lead = try startLead(in: repo).agent
        let warning = ["CI file added: Jenkinsfile"]
        let window = try Window(self)
        try turn(lead, of: window, in: repo) { try put("x\n", "Jenkinsfile", in: repo) }
        XCTAssertEqual(shown(window, lead), warning)
        try FileManager.default.removeItem(at: repo.appendingPathComponent("Jenkinsfile"))
        try update(window.fd, ["kind": .string("risk_recheck"), "sessionId": .string(lead.session)])
        try listen(window, timeout: 1)
        window.center.disconnect()
        close(window.fd)
        XCTAssertEqual(messages(try entry(lead)?["risk"]?.objectValue), warning)

        let again = try Window(self)
        XCTAssertEqual(shown(again, lead), warning)
        again.center.recheck(paneID: try XCTUnwrap(UUID(uuidString: lead.pane)))
        XCTAssertTrue(try listen(again) { shown(again, lead).isEmpty })
        XCTAssertFalse(again.sent.contains("risk_recheck"))
        try listen(again, timeout: 0.3)
        close(again.fd)
        try waitListed(lead, [])
    }

    /// No window speaks for a session cortlandd scans, shown or ended.
    func testRiskIsNotTakenForAWorkerCortlanddScans() throws {
        try startDaemon()
        let repo = try makeRepo()
        let worker = try startWorker(in: repo)
        try turn(worker, in: repo) { try put("x\n", "Jenkinsfile", in: repo) }
        try waitListed(worker, ["CI file added: Jenkinsfile"])
        let window = try attachWindow()
        let nothing: [String: JSONValue] = ["kind": .string("risk_warnings"), "sessionId": .string(worker.session),
                                            "paneId": .string(worker.pane), "risk": .object([:])]
        try update(window.fd, nothing)
        let view = try attach(worker, keepHeadless: true)
        try update(window.fd, nothing)
        try listen(window.fd, timeout: 0.3)
        close(view)
        try end(worker)
        XCTAssertTrue(try listen(window.fd) { !events(window.fd, "session_exited", worker).isEmpty })
        try update(window.fd, nothing)
        try listen(window.fd, timeout: 0.3)
        close(window.fd)
        try waitListed(worker, ["CI file added: Jenkinsfile"])
    }

    func testRiskAlarmOff() throws {
        try startDaemon(alarm: false)
        let repo = try makeRepo()
        let window = try attachWindow()
        let worker = try startWorker(in: repo)
        try status(worker, "busy")
        usleep(800_000)
        try put("x\n", "Jenkinsfile", in: repo)
        try status(worker, "done")
        try listen(window.fd, timeout: 1)
        // Nor a pane with nothing attached.
        let lead = try startLead(in: repo).agent
        try status(lead, "busy")
        usleep(800_000)
        try status(lead, "done")
        XCTAssertEqual(try snapshots(repo), 0)
        XCTAssertEqual(told(window.fd, worker), [])

        try configure(alarm: true)
        try update(window.fd, ["kind": .string("config_reload")])
        try listen(window.fd, timeout: 0.3)
        try turn(worker, in: repo) { try put("x\n", ".gitlab-ci.yml", in: repo) }
        try waitTold(window.fd, worker, ["CI file added: .gitlab-ci.yml"])

        try configure(alarm: false)
        try update(window.fd, ["kind": .string("config_reload")])
        XCTAssertTrue(try listen(window.fd) {
            events(window.fd, "risk_warnings", worker).last?["risk"]?.objectValue?["off"]?.boolValue == true
        }, "told it's off")
    }

    func testRiskNoIgnoreForAgents() throws {
        try startDaemon()
        let repo = try makeRepo()
        let (lead, task) = try startLead(in: repo)
        let worker = try startWorker(lead: lead, task: task)
        try turn(worker, in: repo) { try put("x\n", "Jenkinsfile", in: repo) }
        try waitListed(worker, ["CI file added: Jenkinsfile"])
        let warning = try XCTUnwrap(try entry(worker)?["risk"]?.objectValue?["warnings"]?.arrayValue?.first?.objectValue)
        for agent in [lead, worker] {
            for action in ["risk_ignore", "risk_unignore", "risk_warnings", "risk_ignores", "risk_recheck", "risk_ignores_changed"] {
                let reply = try run(agent, ["action": action, "session_id": worker.session, "sessionId": worker.session,
                                            "pane_id": worker.pane, "scope": "project",
                                            "id": warning["fingerprint"]?.stringValue ?? ""])
                XCTAssertNotEqual(reply["ok"] as? Bool, true, "\(action): \(reply)")
            }
        }
        // An ended worker's stay when its lead closes it.
        try end(worker)
        try waitUntil("it ends") { try self.entry(worker)?["kept"]?.boolValue == true }
        _ = try run(lead, ["action": "task_close", "pane_id": worker.pane])
        _ = try run(lead, ["action": "task_done", "task": task, "force": true])
        try waitListed(worker, ["CI file added: Jenkinsfile"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".config/cortland/risk-ignores.json").path))
    }

    func testRiskOutlivesAWorkerThatWasShown() throws {
        try startDaemon()
        let repo = try makeRepo()
        let window = try attachWindow()
        let worker = try startWorker(in: repo)
        let view = try attach(worker, keepHeadless: true)
        try begin(worker, in: repo)
        try put("x\n", "Jenkinsfile", in: repo)
        // It ends in the agent view, its last turn not scanned yet.
        try end(worker)
        try waitTold(window.fd, worker, ["CI file added: Jenkinsfile"])
        XCTAssertEqual(events(window.fd, "session_exited", worker).map { $0["kept"]?.boolValue }, [true])
        XCTAssertTrue(events(window.fd, "session_closed", worker).isEmpty)
        close(view)
        XCTAssertTrue(try sessionIDs().contains(worker.session))
        // Looked at again: still there.
        close(try attach(worker, keepHeadless: true))
        XCTAssertTrue(try sessionIDs().contains(worker.session))
        // Ignored, and looked at already: it goes.
        XCTAssertNil(try ignoreFirst(window.fd, worker, known: events(window.fd, "risk_warnings", worker).last?["risk"]?.objectValue))
        XCTAssertTrue(try listen(window.fd) { !events(window.fd, "session_closed", worker).isEmpty })
        XCTAssertFalse(try sessionIDs().contains(worker.session))
    }

    func testRiskKeepsNoWorkerWithoutWarnings() throws {
        try startDaemon()
        let repo = try makeRepo()
        let window = try attachWindow()
        // Between turns: its row goes at once.
        let idle = try startWorker(in: repo)
        try turn(idle, in: repo) { try put("plain\n", "a.txt", in: repo) }
        try listen(window.fd, timeout: 1)
        try end(idle)
        XCTAssertTrue(try listen(window.fd) { !events(window.fd, "session_exited", idle).isEmpty })
        XCTAssertNil(events(window.fd, "session_exited", idle).last?["kept"])
        // In the middle of one, its row goes once that's scanned.
        let busy = try startWorker(in: repo)
        try begin(busy, in: repo)
        try put("plain\n", "b.txt", in: repo)
        try end(busy)
        XCTAssertTrue(try listen(window.fd) { events(window.fd, "session_exited", busy).last.map { $0["kept"] == nil } == true })
        // In the agent view: the session goes too.
        let shown = try startWorker(in: repo)
        let view = try attach(shown, keepHeadless: true)
        try begin(shown, in: repo)
        try put("plain\n", "c.txt", in: repo)
        try end(shown)
        XCTAssertTrue(try listen(window.fd) { !events(window.fd, "session_closed", shown).isEmpty })
        XCTAssertFalse(try sessionIDs().contains(shown.session))
        close(view)
    }

    func testRiskWithAnOlderPeer() throws {
        try startDaemon()
        let repo = try makeRepo()
        // A window from before this: told all the same, and nothing breaks. It
        // scans what its agent view shows, as it did.
        let window = try attachWindow(headlessChecks: false)
        let worker = try startWorker(in: repo)
        try turn(worker, in: repo) { try put("x\n", "Jenkinsfile", in: repo) }
        try waitTold(window.fd, worker, ["CI file added: Jenkinsfile"])
        let view = try attach(worker, keepHeadless: true)
        try status(worker, "busy")
        usleep(800_000)
        try status(worker, "done")
        XCTAssertEqual(try snapshots(repo), 1)
        close(view)
        // What it can't make sense of is refused, and changes nothing.
        try update(window.fd, ["kind": .string("risk_ignore"), "request": .number(7), "sessionId": .string(worker.session),
                               "id": .string("x"), "scope": .string("everything")])
        XCTAssertNotNil(try answer(window.fd, 7))
        try update(window.fd, ["kind": .string("risk_ignore"), "request": .number(8), "scope": .string("warning")])
        XCTAssertNotNil(try answer(window.fd, 8))
        try update(window.fd, ["kind": .string("risk_recheck")])
        try waitListed(worker, ["CI file added: Jenkinsfile"])
    }

    /// The file can't be read: the answer says so, and the warning stays.
    func testAnIgnoreThatCannotBeSavedSaysSo() throws {
        try startDaemon()
        let repo = try makeRepo()
        let window = try attachWindow()
        let worker = try startWorker(in: repo)
        try turn(worker, in: repo) { try put("x\n", "Jenkinsfile", in: repo) }
        try waitTold(window.fd, worker, ["CI file added: Jenkinsfile"])
        let known = events(window.fd, "risk_warnings", worker).last?["risk"]?.objectValue
        let ignores = root.appendingPathComponent(".config/cortland/risk-ignores.json")
        try FileManager.default.createDirectory(at: ignores.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{ broken".write(to: ignores, atomically: true, encoding: .utf8)
        XCTAssertNotNil(try ignoreFirst(window.fd, worker, known: known))
        XCTAssertEqual(told(window.fd, worker), ["CI file added: Jenkinsfile"])
        // The window ignores and restores in the file itself: filtered again.
        try FileManager.default.removeItem(at: ignores)
        XCTAssertNil(try ignoreFirst(window.fd, worker, known: known, request: 2))
        try waitTold(window.fd, worker, [])
        try FileManager.default.removeItem(at: ignores)
        try update(window.fd, ["kind": .string("risk_ignores_changed")])
        try waitTold(window.fd, worker, ["CI file added: Jenkinsfile"])
    }

    func testASandboxedWorkersCheckoutIsScannedWithoutRunningItsPrograms() throws {
        XCTAssertEqual(try whatAScanRuns(sandboxed: true), [])
    }

    /// The trap works: unsandboxed, git runs the filter as it would anywhere.
    func testAnUnsandboxedWorkersFilterRuns() throws {
        XCTAssertTrue(try whatAScanRuns(sandboxed: false).contains("filter"))
    }

    private func whatAScanRuns(sandboxed: Bool) throws -> Set<String> {
        try startDaemon()
        let repo = root.appendingPathComponent("repo")
        let trap = try GitTrap(in: root.path)
        try trap.makeRepository(at: repo.path)
        if sandboxed { try GitTrap.noteSandboxed(repo.path, home: root.path) }
        let window = try attachWindow()
        let worker = try startWorker(in: repo)
        trap.touch(repo.path)
        _ = trap.sprung()
        try turn(worker, in: repo) {
            try put("x\n", "Jenkinsfile", in: repo)
            trap.touch(repo.path)
        }
        try waitTold(window.fd, worker, ["CI file added: Jenkinsfile"])
        return trap.sprung()
    }
}
