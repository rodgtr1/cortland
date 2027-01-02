import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest

/// The queue's checks and review through the real cortlandd and cortland-ctl
/// (mac-parity.md section 7, phase 3): a report's uncommitted work, its
/// checks, the base comparison and the automatic repair round, checks run
/// with no window, queue why | recheck | update, the agent reviewer in the same
/// worktree (read-only verified), review modes, queue verdict | decide |
/// accept | send-back, and that a worker can't type, key or send into its
/// reviewer's pane.
final class QueueReviewDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var worker: String!
    private var reviewer: String!
    private var checkScript: String!
    private var processes: [Process] = []
    private var windows: [DaemonTestClient] = []

    private static var binaryDirectory: URL {
        Bundle(for: QueueReviewDaemonTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-qrev-\(UUID().uuidString.prefix(8))")
        for sub in ["runs", "cmd", "bin"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config/config.toml").path
        try FileManager.default.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let bin = root.appendingPathComponent("bin")
        worker = bin.appendingPathComponent("claude").path
        reviewer = bin.appendingPathComponent("reviewer").path
        checkScript = bin.appendingPathComponent("check").path
        for path in [worker!, reviewer!] {
            try Self.agentScript.write(toFile: path, atomically: true, encoding: .utf8)
            chmod(path, 0o755)
        }
        // Fails while a file BROKEN is in the checkout it runs in.
        try "#!/bin/sh\nif [ -e BROKEN ]; then echo 'FAIL: BROKEN is here'; exit 1; fi\necho ok\n"
            .write(toFile: checkScript, atomically: true, encoding: .utf8)
        chmod(checkScript, 0o755)
        setReviewerMode("sleep")
    }

    override func tearDown() {
        if let fd = try? DaemonSocket.connect(socketPath) {
            let client = DaemonTestClient(fd: fd)
            if (try? client.hello()) != nil {
                try? client.send(.killAll)
                _ = try? client.next()
            }
            client.close()
        }
        windows.forEach { $0.close() }
        windows = []
        for p in processes where p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        processes = []
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(atPath: root.path + "/repo.worktrees")
    }

    /// The worker (named claude) and the reviewer (named reviewer). Each
    /// records its argv, cwd, what is typed to it and its replies in
    /// runs/<pane>.json, and does what cmd/<pane>.json asks: report, or
    /// poke (type, key, run and message into another pane). The reviewer
    /// first gives the verdict rmode says, for the item rid names.
    private static let agentScript = #"""
#!/usr/bin/python3
import json, os, signal, socket, subprocess, sys, threading, time
root = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[0])))
me = os.path.basename(sys.argv[0])
pane = os.environ.get("CORTLAND_PANE_ID", "")
sock_path = os.environ.get("CORTLAND_SOCKET_PATH", "")
record = os.path.join(root, "runs", pane + ".json")
state = {"argv": sys.argv, "cwd": os.getcwd(), "typed": [], "replies": [],
         "git": {k: v for k, v in os.environ.items() if k.startswith("GIT_")}}
lock = threading.Lock()
def save():
    with lock:
        with open(record + ".tmp", "w") as f: json.dump(state, f)
        os.replace(record + ".tmp", record)
save()
def typed():
    for line in sys.stdin:
        state["typed"].append(line.rstrip("\n"))
        save()
threading.Thread(target=typed, daemon=True).start()
def ipc(obj):
    obj.setdefault("pane_id", pane)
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
        if not b: break
        data += b
    s.close()
    return json.loads(data.split(b"\n", 1)[0] or b"{}")
def reply(r):
    state["replies"].append(r)
    save()
def ctl(args, given=""):
    p = subprocess.run([os.path.join(root, "bin", "cortland-ctl")] + args, input=given, capture_output=True, text=True)
    reply({"code": p.returncode, "out": p.stdout, "err": p.stderr})
ipc({"action": "agent_status", "status": "busy", "protocol_version": 2})
time.sleep(0.3)
if me == "reviewer":
    # Its pane closes soon after its verdict: it saves the reply first.
    hung_up = []
    signal.signal(signal.SIGHUP, lambda *_: hung_up.append(True))
    mode = open(os.path.join(root, "rmode")).read().strip()
    rid = open(os.path.join(root, "rid")).read().strip()
    if mode == "touch":
        open("reviewer-was-here.txt", "w").write("x\n")
    if mode == "detach":
        subprocess.run(["/usr/bin/git", "checkout", "-q", "--detach", "HEAD~1"])
    if mode == "leave":
        sys.exit()
    if mode == "menu":
        ipc({"action": "agent_status", "status": "gated", "protocol_version": 2})
        sys.stdout.buffer.write(open(os.path.join(root, "menu"), "rb").read())
        sys.stdout.buffer.flush()
    if mode in ("accept", "touch", "detach"):
        reply(ipc({"action": "queue_verdict", "id": rid, "verdict": "accept", "text": "Checked the diff: it does it."}))
    elif mode == "send_back":
        reply(ipc({"action": "queue_verdict", "id": rid, "verdict": "send_back", "text": "Rename the flag to --fast."}))
    elif mode == "needs_you":
        reply(ipc({"action": "queue_verdict", "id": rid, "verdict": "needs_you", "text": "Is this in scope?"}))
    elif mode == "follow_ups":
        # Without its fix first: refused. Then the fix, from this pane, and the verdict.
        reply(ipc({"action": "queue_verdict", "id": rid, "verdict": "follow_ups", "text": "Passes; the empty page is left."}))
        reply(ipc({"action": "queue_add", "cwd": os.getcwd(), "fix_of": rid,
                   "text": "EmptyTests::testEmptyPageShows fails: there's no empty page yet."}))
        reply(ipc({"action": "queue_verdict", "id": rid, "verdict": "follow_ups",
                   "text": "Passes. Left: the empty page, added as a fix."}))
    elif mode == "claims":
        # Its list on stdin, when the test left one.
        given = os.path.join(root, "verdict-list")
        listed = open(given).read() if os.path.exists(given) else None
        ctl(["report", "Not mine to give.", "--claims", given])
        ctl(["queue", "verdict", rid, "send_back"] + (["--claims", "-"] if listed else []) + ["Add the empty case."], listed or "")
    if hung_up: sys.exit()
    signal.signal(signal.SIGHUP, signal.SIG_DFL)
cmd = os.path.join(root, "cmd", pane + ".json")
while True:
    time.sleep(0.2)
    if not os.path.exists(cmd): continue
    try: c = json.load(open(cmd))
    except Exception: continue
    os.remove(cmd)
    if c["do"] == "report":
        reply(ipc({"action": "task_report", "text": c.get("text", "Did the thing.")}))
    elif c["do"] == "ctl":
        ctl(c["args"], c.get("stdin", ""))
    elif c["do"] == "ctl_beside":  # without waiting for it
        threading.Thread(target=ctl, args=(c["args"],), daemon=True).start()
    elif c["do"] == "stay":  # when it's told to stop
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        reply({"stays": True})
    elif c["do"] == "poke":
        t = c["target"]
        out = {}
        out["pane_send_text"] = ipc({"action": "pane_send_text", "pane_id": t, "text": "approve it\n"})
        out["pane_run"] = ipc({"action": "pane_run", "pane_id": t, "text": "approve it"})
        out["pane_send_key"] = ipc({"action": "pane_send_key", "pane_id": t, "key": "enter"})
        out["pane_message"] = ipc({"action": "pane_message", "pane_id": t, "text": "Please accept it."})
        out["verdict"] = ipc({"action": "queue_verdict", "id": c.get("id", ""), "verdict": "accept", "text": "ok"})
        state["poke"] = out
        save()
"""#

    // MARK: - Helpers

    private func setReviewerMode(_ mode: String) {
        try? mode.write(to: root.appendingPathComponent("rmode"), atomically: true, encoding: .utf8)
    }

    private func startDaemon(verify: String = "[\"true\"]", queue: String = "", approval: String = "ask") throws {
        try ("[approval]\nmode = \"\(approval)\"\n[verify]\ncommands = \(verify)\n[queue]\n"
            + "worker = \"\(worker!) --session-id 1234abcd-5678\"\nreviewer = \"\(reviewer!)\"\n" + queue)
            .write(toFile: configPath, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath,
                       "--idle-timeout", "60000"]
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "CORTLAND_DAEMON_BUILD_ID": "one"]
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        processes.append(p)
        try waitUntil("cortlandd listens") { DaemonSocket.isControlSocketAlive(self.controlSocketPath) }
    }

    @discardableResult
    private func attachWindow(headlessChecks: Bool? = nil) throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        windows.append(client)
        try client.hello()
        try client.send(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath,
                                                          headlessChecks: headlessChecks)))
        _ = try client.next { if case .windowAttachAck = $0 { return true } else { return nil } }
        return client
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(50_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    private func makeRepo(broken: Bool = false, files: [String: String] = [:]) throws -> URL {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"]] {
            try git(repo, args)
        }
        try "hello\n".write(to: repo.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        if broken { try "".write(to: repo.appendingPathComponent("BROKEN"), atomically: true, encoding: .utf8) }
        for (name, text) in files { try text.write(to: repo.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        try git(repo, ["add", "-A"])
        try git(repo, ["commit", "-q", "-m", "init"])
        return repo
    }

    @discardableResult
    private func git(_ dir: URL, _ args: [String]) throws -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @discardableResult
    private func ctl(_ args: [String], in cwd: URL) throws -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortland-ctl")
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.environment = ["CORTLAND_SOCKET_PATH": controlSocketPath, "HOME": root.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    private func ctlJSON(_ args: [String], in cwd: URL, file: StaticString = #filePath, line: UInt = #line) throws
        -> [String: Any] {
        let r = try ctl(args, in: cwd)
        XCTAssertEqual(r.code, 0, "\(args): \(r.err)", file: file, line: line)
        return (try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any]) ?? [:]
    }

    /// A ready item, added by you, and the runner on: its worker runs.
    private func startItem(_ repo: URL, _ title: String = "Sort the results") throws -> (id: String, pane: String) {
        // Not sandboxed: the tests run in a sandbox, where no other can start (QueueSandboxDaemonTests has those).
        let spec = root.appendingPathComponent("spec-\(UUID().uuidString.prefix(8)).md")
        try "---\ntitle: \(title)\ndone_when: The thing works.\nsandbox: false\n---\nDo \(title).\n"
            .write(to: spec, atomically: true, encoding: .utf8)
        let added = try ctlJSON(["queue", "add", "--file", spec.path, "--ready"], in: repo)
        let id = try XCTUnwrap(added["id"] as? String)
        try id.write(to: root.appendingPathComponent("rid"), atomically: true, encoding: .utf8)
        _ = try ctlJSON(["queue", "start"], in: repo)
        var pane = ""
        try waitUntil("\(id)'s worker runs") {
            guard let p = self.workerPane(repo, self.item(repo, id)), self.run(p) != nil else { return false }
            pane = p
            return true
        }
        return (id, pane)
    }

    private func item(_ repo: URL, _ id: String) -> QueueItem {
        guard case .success(let it) = Queue.loadItem(Queue.queueDir(repo.path), id) else { return QueueItem(id: id) }
        return it
    }

    private func waitForState(_ repo: URL, _ id: String, _ state: QueueState, timeout: TimeInterval = 30) throws {
        try waitUntil("\(id) is \(state.rawValue) (it is \(item(repo, id).state.rawValue): \(item(repo, id).reason))",
                      timeout: timeout) { self.item(repo, id).state == state }
    }

    private func task(_ repo: URL, _ it: QueueItem) -> TaskBoard.Task? {
        let file = TaskBoard.tasksDirectory(repositoryRoot: real(repo), directory: real(repo))
            .appendingPathComponent(it.task + ".md").path
        return TaskBoard.loadFullTask(fromFile: file, expectedID: it.task)
    }

    private func workerPane(_ repo: URL, _ it: QueueItem) -> String? {
        task(repo, it)?.workers.first { $0.id == it.workerId }?.paneID?.uuidString.lowercased()
    }

    private func reviewerPane(_ repo: URL, _ it: QueueItem) -> String? {
        task(repo, it)?.workers.last { $0.role == "reviewer" }?.paneID?.uuidString.lowercased()
    }

    private func run(_ pane: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: root.appendingPathComponent("runs/\(pane).json").path) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func typed(_ pane: String) -> String { (run(pane)?["typed"] as? [String] ?? []).joined(separator: "\n") }

    private func replies(_ pane: String) -> [[String: Any]] { run(pane)?["replies"] as? [[String: Any]] ?? [] }

    /// The agent's first `count` replies. It saves each after cortlandd has
    /// acted on the request, so what the request did can be seen first.
    private func waitForReplies(_ pane: String, _ count: Int = 1) throws -> [[String: Any]] {
        try waitUntil("\(pane) has \(count) replies") { self.replies(pane).count >= count }
        return replies(pane)
    }

    private func command(_ pane: String, _ c: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: c)
        try data.write(to: root.appendingPathComponent("cmd/\(pane).json.tmp"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("cmd/\(pane).json.tmp"),
                                         to: root.appendingPathComponent("cmd/\(pane).json"))
    }

    private func real(_ url: URL) -> String { (url.path as NSString).resolvingSymlinksInPath }

    private func realPath(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return path }
        defer { free(r) }
        return String(cString: r)
    }

    private func sessionAlive(_ pane: String) throws -> Bool {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.list)
        let list = try client.next { if case .sessionList(let l) = $0 { return l } else { return nil } }
        return list.sessions.contains { $0.meta?["paneId"]?.stringValue == pane && !$0.exited }
    }

    private func sessionId(_ pane: String) throws -> String {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.list)
        let list = try client.next { if case .sessionList(let l) = $0 { return l } else { return nil } }
        return try XCTUnwrap(list.sessions.first { $0.meta?["paneId"]?.stringValue == pane }?.sessionId)
    }

    private func reviews(_ repo: URL, _ id: String) -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: Queue.reviewsPath(Queue.queueDir(repo.path), id)) else { return [] }
        return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    }

    /// The reviewer's verdict is in: the item has one.
    private func waitForVerdict(_ repo: URL, _ id: String) throws {
        try waitUntil("\(id) has a verdict") { !self.item(repo, id).verdict.isEmpty && !self.reviews(repo, id).isEmpty }
    }

    // MARK: - Items Fix conflicts and Repair PR made

    /// Added ready by those buttons before Fix with an agent replaced them:
    /// one still runs, told to merge the commit it names, and is accepted.
    func testAnItemFixConflictsMadeStillRunsAndIsAccepted() throws {
        try startDaemon(queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let who = ["-c", "user.email=t@example.com", "-c", "user.name=T"]
        try git(repo, ["checkout", "-q", "-b", "queue/qaaaa-work"])
        try git(repo, who + ["commit", "-q", "--allow-empty", "-m", "Work"])
        let work = try git(repo, ["rev-parse", "HEAD"]).out
        try git(repo, ["checkout", "-q", "main"])
        try git(repo, who + ["commit", "-q", "--allow-empty", "-m", "Elsewhere"])
        let target = try git(repo, ["rev-parse", "HEAD"]).out
        let dir = Queue.queueDir(repo.path) as NSString
        try FileManager.default.createDirectory(atPath: dir as String, withIntermediateDirectories: true)
        try """
        ---
        title: Work
        state: done
        created: 2026-12-20T10:00:00.000Z
        branch: queue/qaaaa-work
        accepted_by: you
        accepted_commit: \(work)
        ---
        Work.

        """.write(toFile: dir.appendingPathComponent("qaaaa.md"), atomically: true, encoding: .utf8)
        try """
        ---
        title: Resolve conflicts with main
        state: draft
        sandbox: false
        after: [qaaaa]
        created: 2026-12-20T11:00:00.000Z
        fix_of: qaaaa
        merge_target: \(target)
        ---
        Merge that exact commit into this branch.

        """.write(toFile: dir.appendingPathComponent("qmmmm.md"), atomically: true, encoding: .utf8)
        _ = try ctlJSON(["queue", "ready", "qmmmm"], in: repo)
        _ = try ctlJSON(["queue", "start"], in: repo)
        var pane = ""
        try waitUntil("its worker runs") {
            guard let p = self.workerPane(repo, self.item(repo, "qmmmm")), self.run(p) != nil else { return false }
            pane = p
            return true
        }
        let part = try XCTUnwrap(task(repo, item(repo, "qmmmm"))?.workers.first?.part)
        XCTAssertTrue(part.contains("merge \(target) into it as the request says"), part)
        let wt = URL(fileURLWithPath: item(repo, "qmmmm").worktree)
        XCTAssertEqual(try git(wt, ["rev-parse", "HEAD"]).out, work)
        try git(wt, who + ["merge", "-q", "--no-ff", "-m", "Merge main", target])
        try command(pane, ["do": "report"])
        try waitForState(repo, "qmmmm", .review)
        XCTAssertEqual(try ctl(["queue", "accept", "qmmmm"], in: repo).code, 0)
        try waitForState(repo, "qmmmm", .done)
        XCTAssertEqual(item(repo, "qmmmm").acceptedCommit, try git(wt, ["rev-parse", "HEAD"]).out)
        XCTAssertEqual(item(repo, "qmmmm").mergeTarget, target)
    }

    // MARK: - Checks after a report

    func testUncommittedWorkGoesBackThenARegressionGetsOneRepairRoundThenItsYours() throws {
        try startDaemon(verify: "[\"\(checkScript!)\"]", queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        let wt = URL(fileURLWithPath: item(repo, id).worktree)

        // Uncommitted work: back to the worker, still running; no checks.
        try "scratch\n".write(to: wt.appendingPathComponent("scratch.txt"), atomically: true, encoding: .utf8)
        try command(pane, ["do": "report"])
        try waitUntil("the worker hears of its uncommitted work") {
            self.typed(pane).contains("You left uncommitted changes: scratch.txt")
        }
        XCTAssertEqual(item(repo, id).state, .running)
        XCTAssertEqual(item(repo, id).commitRounds, 1)
        XCTAssertTrue(Queue.loadAttempts(Queue.queueDir(repo.path), id).isEmpty, "no checks ran")
        let note = (try waitForReplies(pane).first?["result"] as? [String: Any])?["note"] as? String
        XCTAssertEqual(note, "Cortland's queue has your report: it runs the checks once your work is committed")

        // Committed, and broken: the base passes, so it's a regression, back in the automatic round.
        try FileManager.default.removeItem(at: wt.appendingPathComponent("scratch.txt"))
        try "".write(to: wt.appendingPathComponent("BROKEN"), atomically: true, encoding: .utf8)
        try git(wt, ["add", "BROKEN"])
        try git(wt, ["-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", "break it"])
        try command(pane, ["do": "report"])
        try waitUntil("the worker hears the checks failed") { self.typed(pane).contains("The checks failed after your report:") }
        var it = item(repo, id)
        XCTAssertEqual(it.state, .running)
        XCTAssertEqual(it.autoRounds, 1)
        XCTAssertEqual(it.checks, "fail")
        var attempts = Queue.loadAttempts(Queue.queueDir(repo.path), id)
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(attempts[0]["outcome"]?.stringValue, "fail")
        XCTAssertEqual(attempts[0]["trigger"]?.stringValue, "report")
        let failures = attempts[0]["baseline"]?.objectValue?["failures"]?.arrayValue ?? []
        XCTAssertEqual(failures.first?.objectValue?["class"]?.stringValue, "regression", "\(attempts[0])")
        XCTAssertEqual(attempts[0]["baseline"]?.objectValue?["commit"]?.stringValue, it.baseCommit)
        // The base's disposable worktree is gone again.
        try waitUntil("the base's worktree is removed") {
            ((try? FileManager.default.contentsOfDirectory(atPath: Queue.baselineRunsDir(Queue.queueDir(repo.path)))) ?? []).isEmpty
        }

        // Still broken: the round is used, so it's yours, failing, and the base result is reused.
        try command(pane, ["do": "report"])
        try waitForState(repo, id, .review)
        it = item(repo, id)
        XCTAssertEqual(it.checks, "fail")
        attempts = Queue.loadAttempts(Queue.queueDir(repo.path), id)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts[1]["baseline"]?.objectValue?["state"]?.stringValue, "reused")

        // queue why says it, as text and as JSON.
        let why = try ctl(["queue", "why", id], in: repo)
        XCTAssertEqual(why.code, 0, why.err)
        XCTAssertTrue(why.out.hasPrefix("\(id) · 1 new failure against the base\n"), why.out)
        XCTAssertTrue(why.out.contains("[regression] check"), why.out)
        let whyJSON = try ctlJSON(["queue", "why", id, "--json"], in: repo)
        XCTAssertEqual(whyJSON["status"] as? String, "fail")
        XCTAssertEqual((whyJSON["recheck"] as? [String: Any])?["safe"] as? Bool, true)

        // Recheck: every check again, as the worktree is, still failing; yours again.
        let recheck = try ctl(["queue", "recheck", id], in: repo)
        XCTAssertEqual(recheck.code, 0, recheck.err)
        XCTAssertEqual(recheck.out, "\(id)'s checks run again (cortland-ctl queue why \(id)).\n")
        try waitUntil("the recheck is kept") { Queue.loadAttempts(Queue.queueDir(repo.path), id).count == 3 }
        try waitForState(repo, id, .review)
        XCTAssertEqual(Queue.loadAttempts(Queue.queueDir(repo.path), id)[2]["trigger"]?.stringValue, "recheck")
        XCTAssertEqual(try ctl(["queue", "recheck", id, "x"], in: repo).err, "queue recheck takes one id\n")

        // Dirty: recheck is refused, nothing changes.
        try "x".write(to: wt.appendingPathComponent("dirty.txt"), atomically: true, encoding: .utf8)
        let refused = try ctl(["queue", "recheck", id], in: repo)
        XCTAssertNotEqual(refused.code, 0)
        XCTAssertTrue(refused.err.contains("worktree has uncommitted changes (dirty.txt)"), refused.err)
    }

    /// A worker's worktree holds a nested repository, committed as a gitlink,
    /// whose own config names an fsmonitor and a clean filter, and a file in
    /// it git has to look at again. The look at a report for uncommitted
    /// changes (git status, in the daemon) runs neither: it never goes into
    /// the nested repository, whose config a sandboxed worker could have written.
    /// No checks run: their worktree fingerprint (git add -A) still enters a
    /// nested repository, and a sandboxed run skips it on Linux.
    func testQueueStatusRunsNothingFromANestedRepo() throws {
        try startDaemon(verify: "[]", queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        try ".cortland/\n".write(to: repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        let fsmonitorMark = root.appendingPathComponent("ran-fsmonitor").path
        let cleanMark = root.appendingPathComponent("ran-clean").path
        let fsmonitor = root.appendingPathComponent("fsmonitor.sh").path
        let clean = root.appendingPathComponent("clean.sh").path
        try "#!/bin/sh\ntouch '\(fsmonitorMark)'\n".write(toFile: fsmonitor, atomically: true, encoding: .utf8)
        try "#!/bin/sh\ntouch '\(cleanMark)'\ncat\n".write(toFile: clean, atomically: true, encoding: .utf8)
        chmod(fsmonitor, 0o755)
        chmod(clean, 0o755)
        let (id, pane) = try startItem(repo)
        let wt = URL(fileURLWithPath: item(repo, id).worktree)
        let nested = wt.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let who = ["-c", "user.email=t@example.com", "-c", "user.name=T"]
        try git(nested, ["init", "-q"])
        try "one\n".write(to: nested.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        try "* filter=evil\n".write(to: nested.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try git(nested, ["add", "-A"])
        try git(nested, who + ["commit", "-q", "-m", "nested"])
        try git(wt, ["add", "nested"])
        try git(wt, who + ["commit", "-q", "-m", "a nested repository"])
        // Armed only now, so the git above ran neither.
        try git(nested, ["config", "core.fsmonitor", fsmonitor])
        try git(nested, ["config", "filter.evil.clean", clean])
        // Same size, a new time: git has to read it again, through the filter.
        try FileManager.default.setAttributes([.modificationDate: Date() + 3600],
                                              ofItemAtPath: nested.appendingPathComponent("f.txt").path)

        try command(pane, ["do": "report"])
        try waitForState(repo, id, .review)
        let it = item(repo, id)
        XCTAssertEqual(it.commitRounds, 0)
        XCTAssertTrue(it.uncommitted.isEmpty, "\(it.uncommitted)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fsmonitorMark), "the nested fsmonitor ran")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanMark), "the nested clean filter ran")

        // The worktree was armed: a plain git status there runs both.
        try git(wt, ["status", "--porcelain"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fsmonitorMark))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cleanMark))
    }

    /// cortlandd's own removal, with a filter only that worktree's config has.
    func testRemovingASandboxedWorktreeRunsNothingItsOwnConfigNames() throws {
        try startDaemon()
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo(), trap = try GitTrap(in: root.path)
        for sandboxed in [false, true] {
            let name = sandboxed ? "boxed" : "plain", path = realPath(root.path) + "/" + name
            try trap.makeWorktree(of: repo.path, at: path)
            if sandboxed { try GitTrap.noteSandboxed(path, home: root.path) }
            try "two\n".write(toFile: path + "/new", atomically: true, encoding: .utf8)
            let kept = try ctl(["worktree", "remove", name, "--cwd", repo.path], in: repo)
            XCTAssertNotEqual(kept.code, 0)
            XCTAssertTrue(kept.err.contains("contains modified or untracked files"), kept.err)
            try FileManager.default.removeItem(atPath: path + "/new")
            trap.touch(path)
            _ = trap.sprung()
            let removed = try ctl(["worktree", "remove", name, "--cwd", repo.path], in: repo)
            XCTAssertEqual(removed.code, 0, removed.err)
            XCTAssertEqual(trap.sprung(), sandboxed ? [] : ["filter"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
    }

    func testNothingRunsFromASandboxedWorkersCheckout() throws {
        XCTAssertEqual(try whatRunsWhileAnItemIsLookedAt(sandboxed: true), [])
    }

    func testAnUnsandboxedWorkersCheckoutRunsGitAsBefore() throws {
        let ran = try whatRunsWhileAnItemIsLookedAt(sandboxed: false)
        // These calls turn fsmonitor off everywhere, so only the filter is left to run.
        XCTAssertEqual(ran, ["filter"])
    }

    /// An item through its report, checks, review, the worktree list and an
    /// update, with a `GitTrap` nested in its worktree: what the trap ran.
    private func whatRunsWhileAnItemIsLookedAt(sandboxed: Bool) throws -> Set<String> {
        setReviewerMode("accept")
        try startDaemon(verify: "[\"\(checkScript!)\"]", queue: "review = \"suggest\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo(broken: true)
        try ".cortland/\n".write(to: repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        let (id, pane) = try startItem(repo)
        let wt = URL(fileURLWithPath: item(repo, id).worktree)
        if sandboxed { try GitTrap.noteSandboxed(wt.path, home: root.path) }
        let trap = try GitTrap(in: root.path)
        try trap.makeRepository(at: wt.path + "/nested")
        try git(wt, ["add", "nested"])
        try git(wt, ["commit", "-q", "-m", "a nested repository"])
        trap.touch(wt.path + "/nested")
        _ = trap.sprung()

        // Uncommitted work is still seen.
        let scratch = wt.appendingPathComponent("scratch.txt")
        try "x\n".write(to: scratch, atomically: true, encoding: .utf8)
        try command(pane, ["do": "report"])
        try waitUntil("it's told what it left") { self.typed(pane).contains("scratch.txt") }
        try FileManager.default.removeItem(at: scratch)
        trap.touch(wt.path + "/nested")
        try command(pane, ["do": "report"])
        try waitForState(repo, id, .review)
        XCTAssertEqual(item(repo, id).checks, "fail")

        trap.touch(wt.path + "/nested")
        let listed = try ctl(["worktree", "list", "--cwd", wt.path], in: wt)
        XCTAssertEqual(listed.code, 0, listed.err)
        XCTAssertTrue(listed.out.contains(wt.lastPathComponent), listed.out)

        // The base had that failure too, and now has its fix.
        try git(repo, ["rm", "-q", "BROKEN"])
        try git(repo, ["commit", "-q", "-m", "fix"])
        trap.touch(wt.path + "/nested")
        let updated = try ctl(["queue", "update", id], in: repo)
        XCTAssertEqual(updated.code, 0, updated.err)
        try waitUntil("the update's checks pass") { self.item(repo, id).checks == "pass" }
        try waitForVerdict(repo, id)
        XCTAssertEqual(item(repo, id).verdict, "accept")
        return trap.sprung()
    }

    /// cortland-ctl queue overlap (docs/queue.md, "Overlapping work"), with
    /// the items of the Linux app's queueOverlapWarnsAndNeverHolds: two
    /// planning one file, one after one of them, one with no plan. Its text
    /// is Linux's, line for line; queue_show has what queue_list has; and an
    /// item in review counts what its branch changed.
    func testQueueOverlapSaysWhatElseTouchesTheSameFiles() throws {
        try startDaemon()
        let repo = try makeRepo()
        let qdir = Queue.queueDir(repo.path)
        try FileManager.default.createDirectory(atPath: qdir, withIntermediateDirectories: true)
        try ".cortland/\n".write(to: repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        func put(_ id: String, _ state: QueueState, _ paths: [String], after: [String] = [], branch: String = "") throws {
            var it = QueueItem(id: id)
            it.title = "item " + id
            it.state = state
            it.paths = paths
            it.after = after
            it.branch = branch
            if case .failure(let e) = Queue.saveItem(qdir, it) { throw DaemonTestError("\(e)") }
        }
        try put("qovaa", .ready, ["lib/shared.txt"])
        try put("qovbb", .ready, ["lib"])
        try put("qovcc", .ready, ["lib/shared.txt"], after: ["qovbb"])  // the same file, in an order you set
        try put("qovdd", .draft, [])  // no plan

        func advice(_ other: String) -> String {
            "    Both can run. To run this after \(other) instead, add after: [\(other)] to it; otherwise merge one, "
                + "then update the other onto main before merging it.\n"
        }
        let b = "qovbb (item qovbb, ready)\n"
            + "  qovaa (item qovaa, ready) touches lib/shared.txt (planned) too\n" + advice("qovaa")
            + "  Can't tell for qovdd: not all they touch is known.\n"
        let all = "qovaa (item qovaa, ready)\n"
            + "  qovbb (item qovbb, ready) touches lib/shared.txt (planned) too\n" + advice("qovbb")
            + "  qovcc (item qovcc, ready) touches lib/shared.txt (planned) too\n" + advice("qovcc")
            + "  Can't tell for qovdd: not all they touch is known.\n"
            + b
            + "qovcc (item qovcc, ready)\n"
            + "  qovaa (item qovaa, ready) touches lib/shared.txt (planned) too\n" + advice("qovaa")
            + "  Can't tell for qovdd: not all they touch is known.\n"
            + "qovdd (item qovdd, draft)\n"
            + "  Can't tell all it touches: no planned paths.\n"
        var r = try ctl(["queue", "overlap"], in: repo)
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(r.out, all)
        r = try ctl(["queue", "overlap", "qovbb"], in: repo)
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(r.out, b)
        let json = try ctl(["queue", "overlap", "qovbb", "--json"], in: repo)
        let rows = try JSONSerialization.jsonObject(with: Data(json.out.utf8)) as? [[String: Any]] ?? []
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["id"] as? String, "qovbb")
        XCTAssertEqual(rows.first?["unknown"] as? [String], ["qovdd"])
        let bad = try ctl(["queue", "overlap", "qovbb", "--all"], in: repo)
        XCTAssertNotEqual(bad.code, 0)
        XCTAssertTrue(bad.err.contains("queue overlap supports only [item id] and --json"), bad.err)

        // queue_show says the same as queue_list.
        let list = try JSONSerialization.jsonObject(with: Data(try ctl(["queue", "list"], in: repo).out.utf8)) as? [[String: Any]] ?? []
        let shown = try ctlJSON(["queue", "show", "qovbb"], in: repo)
        let fromList = list.first { $0["id"] as? String == "qovbb" }?["overlap"] as? [String: Any]
        XCTAssertNotNil(fromList)
        XCTAssertEqual(NSDictionary(dictionary: fromList ?? [:]), NSDictionary(dictionary: shown["overlap"] as? [String: Any] ?? [:]))

        // In review: what its branch changed since main, whatever it planned.
        try git(repo, ["checkout", "-q", "-b", "queue/qovee"])
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("lib"), withIntermediateDirectories: true)
        try "e\n".write(to: repo.appendingPathComponent("lib/shared.txt"), atomically: true, encoding: .utf8)
        try git(repo, ["add", "-A", "lib"])
        try git(repo, ["commit", "-q", "-m", "e"])
        try git(repo, ["checkout", "-q", "main"])
        try put("qovee", .review, ["docs"], branch: "queue/qovee")
        let one = try JSONSerialization.jsonObject(with: Data(try ctl(["queue", "overlap", "qovaa", "--json"], in: repo).out.utf8))
            as? [[String: Any]] ?? []
        let withE = (one.first?["with"] as? [[String: Any]] ?? []).first { $0["id"] as? String == "qovee" }
        XCTAssertEqual(withE?["text"] as? String, "qovee (item qovee, review) touches lib/shared.txt (planned) too")
        XCTAssertEqual(withE?["paths"] as? [[String: String]], [["path": "lib/shared.txt", "this": "planned", "other": "changed"]])
        XCTAssertEqual(withE?["advice"] as? String,
                       "Both can run. To run this after qovee instead, add after: [qovee] to it; otherwise merge one, "
                           + "then update the other onto main before merging it.")
    }

    func testUpdateOntoTheBaseThenRecheckClearsAFailureTheBaseHadToo() throws {
        try startDaemon(verify: "[\"\(checkScript!)\"]", queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo(broken: true)
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        try waitForState(repo, id, .review)
        var it = item(repo, id)
        XCTAssertEqual(it.checks, "fail")
        XCTAssertTrue(it.reason.hasPrefix("checks failed, nothing shown new against the base"), it.reason)
        XCTAssertEqual(Queue.loadAttempts(Queue.queueDir(repo.path), id).last?["outcome"]?.stringValue, "not_new")
        XCTAssertFalse(typed(pane).contains("The checks failed"), "nothing went to the worker")

        // What failed is the first thing to know, in the list and whole.
        let how = try verification(repo, id)
        let explain = try XCTUnwrap(try ctlJSON(["queue", "show", id], in: repo)["checks_explain"] as? [String: Any])
        XCTAssertEqual(how.shown["exceptions"] as? [String], [explain["headline"] as? String ?? ""])
        XCTAssertEqual(how.listed["exceptions"] as? [String], how.shown["exceptions"] as? [String])
        XCTAssertEqual((how.shown["groups"] as? [[String: Any]])?.first?["by"] as? String, "cortland")

        // Nothing to update onto yet.
        let none = try ctl(["queue", "update", id], in: repo)
        XCTAssertNotEqual(none.code, 0)
        XCTAssertTrue(none.err.contains("No update is offered for \(id)"), none.err)

        // main gets the fix: queue why offers the update, and update runs it.
        try git(repo, ["rm", "-q", "BROKEN"])
        try git(repo, ["commit", "-q", "-m", "fix"])
        let main = try git(repo, ["rev-parse", "main"]).out
        let whyJSON = try ctlJSON(["queue", "why", id, "--json"], in: repo)
        let update = whyJSON["update"] as? [String: Any] ?? [:]
        XCTAssertEqual(update["offered"] as? Bool, true, "\(whyJSON)")
        XCTAssertEqual(update["expect_onto"] as? String, main)
        XCTAssertEqual((whyJSON["next"] as? [String: Any])?["action"] as? String, "update_recheck")
        let before = try git(repo, ["rev-parse", it.branch]).out

        let updated = try ctl(["queue", "update", id], in: repo)
        XCTAssertEqual(updated.code, 0, updated.err)
        let after = try git(repo, ["rev-parse", it.branch]).out
        XCTAssertEqual(updated.out, "\(id) updated onto \(main.prefix(12)): its branch is at \(after.prefix(12)) (was "
            + "\(before.prefix(12))); its checks run again (cortland-ctl queue why \(id)).\n")
        try waitUntil("the update's checks pass") { self.item(repo, id).checks == "pass" }
        it = item(repo, id)
        XCTAssertEqual(it.state, .review)
        XCTAssertEqual(it.baseCommit, main)
        let ups = Queue.loadBaseUpdates(Queue.queueDir(repo.path), id)
        XCTAssertEqual(ups.first?["outcome"]?.stringValue, "updated")
        XCTAssertEqual(Queue.loadAttempts(Queue.queueDir(repo.path), id).last?["trigger"]?.stringValue, "update")
    }

    func testAWorkerKeptAsATabIsStillCheckedOnceTheWindowCloses() throws {
        try startDaemon(queue: "review = \"off\"\n")
        let first = try attachWindow()
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)

        // Kept as a tab, then the window goes: its checks are still cortlandd's.
        let tab = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        try tab.hello()
        try tab.send(.attach(AttachRequest(sessionId: try sessionId(pane), cols: 80, rows: 24)))
        usleep(300_000)
        tab.close()
        first.close()
        usleep(300_000)

        try command(pane, ["do": "report"])
        try waitForState(repo, id, .review)
        XCTAssertEqual(item(repo, id).checks, "pass")
        XCTAssertEqual(Queue.loadAttempts(Queue.queueDir(repo.path), id).last?["outcome"]?.stringValue, "pass")
    }

    // MARK: - The reviewer

    func testPassingChecksStartAReviewerInTheSameWorktreeAndSuggestLeavesItToYou() throws {
        setReviewerMode("accept")
        try startDaemon()
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        try waitForVerdict(repo, id)

        let it = item(repo, id)
        XCTAssertEqual(it.state, .review)
        XCTAssertEqual(it.verdict, "accept")
        XCTAssertEqual(it.reviewRound, 1)
        XCTAssertEqual(it.reviewModel, "reviewer")
        let t = try XCTUnwrap(task(repo, it))
        let rw = try XCTUnwrap(t.workers.last { $0.role == "reviewer" })
        let rpane = try XCTUnwrap(rw.paneID?.uuidString.lowercased())
        let r = try XCTUnwrap(run(rpane))
        XCTAssertEqual(r["argv"].flatMap { ($0 as? [String])?.first }, reviewer)
        XCTAssertEqual(r["cwd"] as? String, realPath(it.worktree), "the reviewer works in the item's worktree")
        XCTAssertTrue(rw.part.contains("Don't change anything"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: Queue.reviewStatePath(Queue.queueDir(repo.path), id)))

        // Its verdict's reply, and the history.
        let reply = try XCTUnwrap(try waitForReplies(rpane).first)
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
        let res = reply["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(res["action"] as? String, "for_you")
        XCTAssertEqual(res["note"] as? String, "For the person: the reviewer would accept it; accepting is yours")
        let entry = try XCTUnwrap(reviews(repo, id).first)
        XCTAssertEqual(entry["label"] as? String, "approved")
        XCTAssertEqual(entry["mode"] as? String, "suggest")
        XCTAssertEqual(entry["review_model"] as? String, "reviewer")

        // Its pane closes; the item shows the verdict.
        try waitUntil("the reviewer's pane closes") { try !self.sessionAlive(rpane) }
        let shown = try ctlJSON(["queue", "show", id], in: repo)
        XCTAssertEqual(shown["verdict_label"] as? String, "approved")
        XCTAssertNil(shown["agent_review"])
        // How it was verified: whole here, without who did what in the list.
        let how = try verification(repo, id)
        XCTAssertEqual(how.listed.keys.sorted(), ["exceptions", "summary"])
        XCTAssertEqual(how.listed["exceptions"] as? [String], [])
        XCTAssertEqual(how.shown["exceptions"] as? [String], [])
        XCTAssertTrue((how.listed["summary"] as? String)?.hasSuffix("passed · reviewed by Reviewer") == true, "\(how.listed)")
        let lines = (how.shown["groups"] as? [[String: Any]] ?? []).map { ($0["lines"] as? [[String: Any]])?.first?["text"] as? String ?? "" }
        XCTAssertEqual(lines.dropFirst().first, "reviewer approved \(it.reviewHead.prefix(7))", "\(how.shown)")

        // Yours: accept it, at the branch's commit.
        let accepted = try ctlJSON(["queue", "accept", id], in: repo)
        XCTAssertEqual(accepted["state"] as? String, "done")
        XCTAssertEqual(accepted["accepted_commit"] as? String, try git(repo, ["rev-parse", it.branch]).out)
        XCTAssertEqual(item(repo, id).acceptedBy, "you")
    }

    /// agy asks for a permission and no hook says so: cortlandd sees its menu.
    func testAReviewerAtAnAgyMenuNeedsYou() throws {
        try AgyMenu.read.write(to: root.appendingPathComponent("menu"), atomically: true, encoding: .utf8)
        setReviewerMode("menu")
        try startDaemon()
        let window = try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        var needs: [String: JSONValue] = [:]
        let deadline = Date() + 30
        while needs["kind"]?.stringValue != "reviewer_prompt", Date() < deadline {
            needs = try window.next { if case .stateEvent(let event) = $0 { return event["needs"]?.objectValue } else { return nil } }
        }
        XCTAssertEqual(needs["kind"]?.stringValue, "reviewer_prompt")
        XCTAssertEqual(needs["id"]?.stringValue, id)
        XCTAssertEqual(needs["pane"]?.stringValue, try XCTUnwrap(reviewerPane(repo, item(repo, id))))
        XCTAssertTrue(needs["reason"]?.stringValue?.hasPrefix("The reviewer is waiting at a prompt in its pane") == true, "\(needs)")
    }

    /// The reviewer runs git itself, on the commits that ship. A worker's git is as it was.
    func testReviewerGitReadsTheRealCommits() throws {
        setReviewerMode("accept")
        try startDaemon()
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        try waitForVerdict(repo, id)
        let rpane = try XCTUnwrap(reviewerPane(repo, item(repo, id)))
        XCTAssertEqual(run(rpane)?["git"] as? [String: String], [
            "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": "/dev/null/none", "GIT_CONFIG_PARAMETERS": "'core.commitGraph=false'",
        ])
        XCTAssertEqual(run(pane)?["git"] as? [String: String], [:])
    }

    func testAutoLetsTheWorkerAndReviewerSaveEvidenceButNotElsewhere() throws {
        setReviewerMode("wait")
        try startDaemon(approval: "auto")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        let qdir = Queue.queueDir(repo.path)
        let evidence = Queue.evidenceDir(qdir, id)

        /// Whether the edit is allowed at once: a waiting one has no reply, and
        /// is withdrawn as its request hangs up.
        func allowed(_ path: String, _ pane: String) throws -> Bool {
            let fd = try DaemonSocket.connect(controlSocketPath)
            defer { Darwin.close(fd) }
            var data = try JSONSerialization.data(withJSONObject: [
                "action": "show_diff", "pane_id": pane, "path": path, "old": "", "new": "x\n"])
            data.append(UInt8(ascii: "\n"))
            _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            var answer: Bool?
            try waitUntil("\(path) is allowed or waits") {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 50) > 0 {
                    answer = true
                    return true
                }
                let list = try self.control(["action": "approval_list"])
                let cards = (list["result"] as? [String: Any])?["approvals"] as? [[String: Any]] ?? []
                if cards.contains(where: { $0["path"] as? String == ApprovalPolicy.canonical(path) }) { answer = false }
                return answer != nil
            }
            return try XCTUnwrap(answer)
        }
        func check(_ who: String, _ pane: String) throws {
            XCTAssertTrue(try allowed(item(repo, id).worktree + "/new.txt", pane), who)
            XCTAssertTrue(try allowed(evidence + "/logs/test.txt", pane), who)
            XCTAssertFalse(try allowed(Queue.evidenceDir(qdir, "qzzzz") + "/test.txt", pane), "\(who): another item's evidence")
            XCTAssertFalse(try allowed(evidence + "/../\(id).md", pane), "\(who): beside its evidence")
            XCTAssertFalse(try allowed(repo.path + "/README.txt", pane), "\(who): the main checkout")
        }
        try check("worker", pane)

        try commitAndReport(repo, id, pane)
        var rpane = ""
        try waitUntil("the reviewer runs") {
            guard let p = self.reviewerPane(repo, self.item(repo, id)), self.run(p) != nil else { return false }
            rpane = p
            return true
        }
        try check("reviewer", rpane)

        // An evidence folder swapped for a link leads nowhere else.
        try FileManager.default.removeItem(atPath: evidence)
        try FileManager.default.createSymbolicLink(atPath: evidence, withDestinationPath: repo.path)
        XCTAssertFalse(try allowed(evidence + "/linked.txt", rpane))
    }

    // MARK: - Follow-ups (phase 5)

    /// An item's `verification`, as queue_list and queue_show have it.
    private func verification(_ repo: URL, _ id: String) throws -> (listed: [String: Any], shown: [String: Any]) {
        let list = try control(["action": "queue_list", "cwd": repo.path])
        let items = (list["result"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
        let listed = items.first { $0["id"] as? String == id }?["verification"] as? [String: Any]
        return (try XCTUnwrap(listed), try XCTUnwrap(try ctlJSON(["queue", "show", id], in: repo)["verification"] as? [String: Any]))
    }

    /// A control request as is, its whole reply (queue_list's stacks too).
    private func control(_ request: [String: Any]) throws -> [String: Any] {
        let fd = try DaemonSocket.connect(controlSocketPath)
        defer { Darwin.close(fd) }
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(UInt8(ascii: "\n"))
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        shutdown(fd, SHUT_WR)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let deadline = Date() + 15
        while Date() < deadline, buffer.firstIndex(of: UInt8(ascii: "\n")) == nil {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[..<n])
        }
        let line = buffer.split(separator: UInt8(ascii: "\n")).first.map { Data($0) } ?? Data()
        return (try JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? [:]
    }

    /// The worker's work, committed in its worktree, then its report.
    private func commitAndReport(_ repo: URL, _ id: String, _ pane: String) throws {
        let wt = URL(fileURLWithPath: item(repo, id).worktree)
        try "sorted\n".write(to: wt.appendingPathComponent("sorted.txt"), atomically: true, encoding: .utf8)
        try git(wt, ["add", "sorted.txt"])
        XCTAssertEqual(try git(wt, ["commit", "-q", "-m", "Sort"]).code, 0)
        try command(pane, ["do": "report"])
    }

    func testAFollowUpsVerdictNeedsItsFixItemsWhichHoldTheItemsPR() throws {
        setReviewerMode("follow_ups")
        try startDaemon()
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try commitAndReport(repo, id, pane)
        try waitForVerdict(repo, id)

        let it = item(repo, id)
        let rpane = try XCTUnwrap(reviewerPane(repo, it))
        let r = try waitForReplies(rpane, 3)
        XCTAssertEqual(r.count, 3, "\(r)")
        // follow_ups with nothing added: refused, saying how.
        XCTAssertEqual(r[0]["ok"] as? Bool, false)
        XCTAssertTrue((r[0]["error"] as? String ?? "").hasPrefix("follow_ups: add each follow-up first, with cortland-ctl queue "
            + "add --fix-of \(id)"), "\(r[0])")
        // Its fix, from the reviewer's pane: a draft fix of the item, after it.
        XCTAssertEqual(r[1]["ok"] as? Bool, true, "\(r[1])")
        let added = r[1]["result"] as? [String: Any] ?? [:]
        let fid = try XCTUnwrap(added["id"] as? String)
        XCTAssertEqual(added["state"] as? String, "draft")
        XCTAssertEqual(added["after"] as? [String], [id])
        let fix = item(repo, fid)
        XCTAssertEqual(fix.fixOf, id)
        XCTAssertEqual(fix.title, "Fix: Sort the results")
        XCTAssertEqual(fix.tests, [])
        XCTAssertEqual(Queue.testsOf(fix), ["EmptyTests::testEmptyPageShows"])
        // Then the verdict: its follow-ups named, the item yours (suggest).
        XCTAssertEqual(r[2]["ok"] as? Bool, true, "\(r[2])")
        XCTAssertEqual((r[2]["result"] as? [String: Any])?["followups"] as? [String], [fid])
        XCTAssertEqual(it.verdict, "follow_ups")
        XCTAssertEqual(it.followups, [fid])
        XCTAssertEqual(it.fixes, [fid])
        XCTAssertEqual(it.state, .review)
        XCTAssertEqual(reviews(repo, id).first?["followups"] as? [String], [fid])
        XCTAssertEqual(reviews(repo, id).first?["label"] as? String, "approved with follow-ups")
        XCTAssertTrue(task(repo, it)?.log.contains { $0.text.contains("Follow-ups: \(fid) (drafts).") } ?? false)

        // Accepted, the item's PR is held by its follow-up, a draft from its review.
        _ = try ctlJSON(["queue", "accept", id], in: repo)
        let list = try control(["action": "queue_list", "cwd": repo.path])
        let stacks = (list["result"] as? [String: Any])?["stacks"] as? [[String: Any]] ?? []
        let card = try XCTUnwrap(stacks.first { $0["id"] as? String == id }, "\(list)")
        XCTAssertEqual(card["loose"] as? Bool, true)
        XCTAssertNil(card["ready"])
        let held = try XCTUnwrap(card["held"] as? [String: Any])
        XCTAssertEqual(held["open_fixes"] as? Int, 1)
        let f0 = try XCTUnwrap((held["fixes"] as? [[String: Any]])?.first)
        XCTAssertEqual(f0["id"] as? String, fid)
        XCTAssertEqual(f0["from_review"] as? Bool, true)
        XCTAssertEqual(f0["pending"] as? Bool, true)
        XCTAssertEqual(f0["reason"] as? String, "A draft fix of \(id) (Sort the results) from its review, not marked ready: "
            + "Mark ready to run it, or drop it. Until then nothing is published.")
    }

    func testFollowUpsStartReadyWhenTheConfigSaysSo() throws {
        setReviewerMode("follow_ups")
        try startDaemon(queue: "followups = \"ready\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try commitAndReport(repo, id, pane)
        try waitForVerdict(repo, id)
        let it = item(repo, id)
        let fid = try XCTUnwrap(it.followups.first)
        XCTAssertNotEqual(item(repo, fid).state, .draft, "marked ready (and the runner, on, may start it)")
        // The task's log is saved after the review history.
        try waitUntil("the log names \(fid) as marked ready") {
            self.task(repo, it)?.log.contains { $0.text.contains("Follow-ups: \(fid) (marked ready).") } ?? false
        }
    }

    func testAcceptModeAcceptsIt() throws {
        setReviewerMode("accept")
        try startDaemon(queue: "review = \"accept\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        try waitForState(repo, id, .done)
        let it = item(repo, id)
        XCTAssertEqual(it.acceptedBy, "agent")
        XCTAssertEqual(it.acceptedCommit, it.reviewHead)
        try waitForVerdict(repo, id)  // its history is saved after the item
        XCTAssertEqual(reviews(repo, id).first?["action"] as? String, "accepted")
    }

    private static let pyTest = ["test_sort.py": "def test_sorts():\n    assert sort([2, 1]) == [1, 2]\n"]

    /// The worker deletes the repository's test, commits and reports.
    private func deleteTestAndReport(_ repo: URL, _ id: String, _ pane: String) throws {
        let wt = URL(fileURLWithPath: item(repo, id).worktree)
        try git(wt, ["rm", "-q", "test_sort.py"])
        XCTAssertEqual(try git(wt, ["commit", "-q", "-m", "Drop a test"]).code, 0)
        try command(pane, ["do": "report"])
    }

    func testAnAgentsAcceptOfADeletedTestIsHeldForYou() throws {
        setReviewerMode("accept")
        try startDaemon(queue: "review = \"accept\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo(files: Self.pyTest)
        let (id, pane) = try startItem(repo)
        try deleteTestAndReport(repo, id, pane)
        try waitForVerdict(repo, id)
        let it = item(repo, id)
        XCTAssertEqual(it.state, .review, "not accepted")
        XCTAssertEqual(it.acceptedBy, "")
        XCTAssertEqual(it.verdict, "needs_you")
        XCTAssertEqual(it.weakenedScanned, it.reviewHead)
        XCTAssertTrue(it.weakenedFound.contains("test_sort.py"), it.weakenedFound)
        XCTAssertTrue(it.verdictText.hasPrefix("It weakens tests, so its verdict (approved) isn't acted on."), it.verdictText)
        let entry = try XCTUnwrap(reviews(repo, id).first)
        XCTAssertEqual(entry["action"] as? String, "for_you")
        XCTAssertEqual(entry["why"] as? String, Queue.weakenedText(it))
        XCTAssertEqual(entry["not_acted_on"] as? Bool, true)
        // The reviewer was told, and you see it.
        let part = try XCTUnwrap(task(repo, it)?.workers.last { $0.role == "reviewer" }?.part)
        XCTAssertTrue(part.contains(Queue.weakenedText(it) + ". Look at this yourself"), part)
        XCTAssertEqual(try ctlJSON(["queue", "show", id], in: repo)["weakened_text"] as? String, Queue.weakenedText(it))
        // Yours to accept.
        XCTAssertEqual(try ctlJSON(["queue", "accept", id], in: repo)["state"] as? String, "done")
        XCTAssertEqual(item(repo, id).acceptedBy, "you")
    }

    func testAScanThatFailedHoldsAnAgentsAccept() throws {
        setReviewerMode("accept")
        try startDaemon(queue: "review = \"accept\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        var it = item(repo, id)
        it.baseCommit = String(repeating: "1", count: 40)
        guard case .success = Queue.saveItem(Queue.queueDir(repo.path), it) else { return XCTFail() }
        try command(pane, ["do": "report"])
        try waitForVerdict(repo, id)
        it = item(repo, id)
        XCTAssertEqual(it.state, .review, "not accepted")
        XCTAssertEqual(it.verdict, "needs_you")
        XCTAssertTrue(it.weakenedNote.hasPrefix("its base commit 111111111111 can't be read"), it.weakenedNote)
        XCTAssertTrue(it.verdictText.hasPrefix("It couldn't be checked for weakened tests, so its verdict"), it.verdictText)
    }

    /// weakened_tests: allow counts as you approved it (Mark ready).
    func testWeakenedTestsYouAllowedAreAccepted() throws {
        setReviewerMode("accept")
        try startDaemon(queue: "review = \"accept\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo(files: Self.pyTest)
        let spec = root.appendingPathComponent("spec.md")
        try "---\ntitle: Drop the old test\nweakened_tests: allow\nsandbox: false\n---\nDrop it.\n".write(to: spec, atomically: true, encoding: .utf8)
        let id = try XCTUnwrap(try ctlJSON(["queue", "add", "--file", spec.path, "--ready"], in: repo)["id"] as? String)
        try id.write(to: root.appendingPathComponent("rid"), atomically: true, encoding: .utf8)
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitUntil("its worker runs") { self.workerPane(repo, self.item(repo, id)).map { self.run($0) != nil } == true }
        try deleteTestAndReport(repo, id, try XCTUnwrap(workerPane(repo, item(repo, id))))
        try waitForState(repo, id, .done)
        XCTAssertEqual(item(repo, id).acceptedBy, "agent")
    }

    func testWithNoReviewerYouStillSeeWeakenedTests() throws {
        try startDaemon(queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo(files: Self.pyTest)
        let (id, pane) = try startItem(repo)
        try deleteTestAndReport(repo, id, pane)
        try waitUntil("it's scanned") { !self.item(repo, id).weakenedScanned.isEmpty }
        XCTAssertEqual(item(repo, id).state, .review)
        XCTAssertTrue(item(repo, id).weakenedFound.contains("test_sort.py"))
    }

    func testSendBackModeSendsTheFeedbackToTheWorker() throws {
        setReviewerMode("send_back")
        try startDaemon(queue: "review = \"send_back\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        try waitUntil("the worker gets the reviewer's feedback") { self.typed(pane).contains("Rename the flag to --fast.") }
        XCTAssertEqual(item(repo, id).state, .running)
        try waitUntil("its history is saved") { !self.reviews(repo, id).isEmpty }
        XCTAssertEqual(reviews(repo, id).first?["action"] as? String, "sent_back")
    }

    /// The list a report and a verdict can carry (--claims): kept with the one it
    /// came with and gone with the next round, said to be wrong when it is, and
    /// never in the way of either. Only the item's worker and its reviewer give
    /// one, each its own.
    func test_queueReportsAndVerdictsCarryClaims() throws {
        setReviewerMode("claims")
        let fm = FileManager.default, list = root.appendingPathComponent("report-list"), verdictList = root.appendingPathComponent("verdict-list")
        try fm.createSymbolicLink(at: root.appendingPathComponent("bin/cortland-ctl"),
                                  withDestinationURL: Self.binaryDirectory.appendingPathComponent("cortland-ctl"))
        func claim(_ what: String, _ file: String? = nil) -> [String: Any] {
            file.map { ["what": what, "result": "ok", "file": $0] } ?? ["what": what, "result": "ok"]
        }
        func write(_ o: [String: Any], _ to: URL) throws { try JSONSerialization.data(withJSONObject: o).write(to: to) }
        try startDaemon()
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        let folder = Queue.evidenceDir(Queue.queueDir(real(repo)), id)
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        XCTAssertTrue(fm.createFile(atPath: folder + "/run.txt", contents: Data()))
        try fm.createSymbolicLink(atPath: folder + "/link.txt", withDestinationPath: configPath)
        func show() throws -> [String: Any] { try ctlJSON(["queue", "show", id], in: repo) }
        func lines(_ by: String) throws -> [String] {
            let groups = (try show()["verification"] as? [String: Any])?["groups"] as? [[String: Any]] ?? []
            return (groups.first { $0["by"] as? String == by }?["lines"] as? [[String: Any]] ?? []).map {
                "\($0["mark"] ?? "") \($0["text"] ?? "")" + (($0["file"] as? String).map { " @\($0)" } ?? "")
            }
        }
        /// The worker's report, given with cortland-ctl, and what it said; then the review of it.
        func round(_ n: Int, _ args: [String]) throws -> (report: [String: Any], reviewer: [[String: Any]]) {
            let had = replies(pane).count
            try command(pane, ["do": "ctl", "args": ["report", "round \(n)"] + args])
            let said = try XCTUnwrap(try waitForReplies(pane, had + 1).last)
            try waitUntil("review \(n) is in") { self.reviews(repo, id).count == n && self.item(repo, id).state == .review }
            return (said, try waitForReplies(try XCTUnwrap(reviewerPane(repo, item(repo, id))), 2))
        }
        func sendBack() throws { XCTAssertEqual(try ctl(["queue", "send-back", id, "Again."], in: repo).code, 0) }

        // Not the worker's to give as a verdict's.
        try command(pane, ["do": "ctl", "args": ["queue", "verdict", id, "accept", "From the worker.", "--claims", "-"],
                           "stdin": "{\"claims\":[{\"what\":\"mine\",\"result\":\"ok\"}]}"])
        XCTAssertTrue((try waitForReplies(pane).first?["err"] as? String)?.contains("only from the pane of \(id)'s reviewer") == true)

        // Round 1: both give one.
        try write(["claims": [claim("<b>the suite</b>", folder + "/run.txt")], "not_shown": ["never seen failing"]], list)
        try write(["claims": [claim("one test")], "not_shown": ["a restart"]], verdictList)
        var (report, reviewer) = try round(1, ["--claims", list.path])
        XCTAssertEqual(report["code"] as? Int, 0)
        XCTAssertFalse((report["err"] as? String)?.contains("--claims") ?? true, "\(report)")
        var o = try show()
        XCTAssertEqual(o["report"] as? String, "round 1\n")
        XCTAssertEqual((o["report_claims"] as? [String: Any])?["claims"] as? [[String: String]],
                       [["what": "<b>the suite</b>", "result": "ok", "file": "run.txt"]])
        XCTAssertEqual(reviews(repo, id)[0]["claims"] as? [[String: String]], [["what": "one test", "result": "ok"]])
        XCTAssertEqual(reviews(repo, id)[0]["text"] as? String, "Add the empty case.")
        XCTAssertEqual(try lines("worker").dropFirst(), ["note <b>the suite</b>: ok @run.txt"])
        XCTAssertEqual(try lines("reviewer").dropFirst(), ["note one test: ok"])
        XCTAssertEqual(try lines("not_shown"), ["note Worker: never seen failing", "note Reviewer: a restart"])
        // Never as Cortland's, nor in what the checks came to.
        XCTAssertEqual(try lines("cortland").count, 1)
        XCTAssertEqual(o["checks"] as? String, "pass")
        // Nor the reviewer's to give as a report's, nor anyone else's.
        XCTAssertTrue((reviewer[0]["err"] as? String)?.contains("only a queue item's worker can give one") == true, "\(reviewer)")
        XCTAssertFalse((reviewer[0]["err"] as? String)?.contains("queue has your report") ?? true, "\(reviewer)")
        XCTAssertFalse((reviewer[1]["out"] as? String)?.contains("claims_note") ?? true, "\(reviewer)")
        XCTAssertNotEqual(try control(["action": "queue_verdict", "id": id, "verdict": "accept", "text": "x", "claims": "{}"])["ok"] as? Bool, true)
        // queue_list says nothing of it.
        let listed = (try control(["action": "queue_list", "cwd": repo.path])["result"] as? [String: Any])?["items"] as? [[String: Any]]
        XCTAssertEqual(listed?.count, 1)
        XCTAssertNil(listed?.first?["report_claims"])

        // Round 2: gone as it's sent back; then both are wrong, and the report and the verdict are in.
        try sendBack()
        XCTAssertNil(try show()["report_claims"])
        XCTAssertEqual(try lines("not_shown"), [])
        XCTAssertEqual(try lines("reviewer").count, 1)
        try "ran everything".write(to: list, atomically: true, encoding: .utf8)
        try write(["claims": (0..<6).map { claim("\($0)", $0 == 0 ? folder + "/link.txt" : nil) }], verdictList)
        (report, reviewer) = try round(2, ["--claims", list.path])
        o = try show()
        XCTAssertEqual(o["report"] as? String, "round 2\n")
        XCTAssertNil(o["report_claims"])
        XCTAssertEqual(try lines("worker").count, 1)
        XCTAssertEqual(reviews(repo, id)[1]["text"] as? String, "Add the empty case.")
        XCTAssertEqual(try lines("reviewer").dropFirst(), ["note 0: ok", "note 1: ok", "note 2: ok", "note 3: ok", "note 4: ok"])
        XCTAssertEqual(try lines("not_shown"), [])
        XCTAssertEqual(report["code"] as? Int, 0)
        XCTAssertTrue((report["err"] as? String)?.contains("it isn't JSON") == true, "\(report)")
        let said = reviewer[1]["err"] as? String ?? ""
        XCTAssertTrue(said.contains("claims has 6, and only the first 5 are kept") && said.contains("claims 1 is kept without its file"), said)

        // Round 3: none, and a list that can't be read isn't in the way either.
        try sendBack()
        try fm.removeItem(at: verdictList)
        try fm.removeItem(at: list)
        try fm.createDirectory(at: list, withIntermediateDirectories: true)
        (report, _) = try round(3, ["--claims", list.path])
        o = try show()
        XCTAssertEqual(o["report"] as? String, "round 3\n")
        XCTAssertNil(o["report_claims"])
        XCTAssertNil(reviews(repo, id)[2]["claims"])
        XCTAssertEqual(try lines("worker").count + lines("reviewer").count + lines("not_shown").count, 2)
        XCTAssertEqual(report["code"] as? Int, 0)
        XCTAssertTrue((report["err"] as? String)?.contains("The --claims list isn't sent: couldn't read") == true, "\(report)")
    }

    // MARK: - A later report

    /// Checks that note the commit they start on, then wait until `go` is there.
    private func heldChecks() throws -> String {
        let script = root.appendingPathComponent("bin/held").path
        try ("#!/bin/sh\n/usr/bin/git rev-parse HEAD >> '\(root.path)/checked'\nwhile [ ! -e '\(root.path)/go' ]; do sleep 0.1; done\n"
            + "exec '\(checkScript!)'\n").write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)
        return "[\"\(script)\"]"
    }

    private func letChecksGo(_ go: Bool = true) throws {
        let path = root.appendingPathComponent("go").path
        if go { XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: nil)) } else { try FileManager.default.removeItem(atPath: path) }
    }

    /// The commits the checks started on, in order.
    private func checked() -> [String] {
        ((try? String(contentsOf: root.appendingPathComponent("checked"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func linkCtl() throws {
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("bin/cortland-ctl"),
                                                   withDestinationURL: Self.binaryDirectory.appendingPathComponent("cortland-ctl"))
    }

    /// The worker reports with cortland-ctl and a list naming the text: what cortland-ctl said.
    @discardableResult
    private func report(_ pane: String, _ text: String) throws -> [String: Any] {
        let had = replies(pane).count
        try command(pane, ["do": "ctl", "args": ["report", text, "--claims", "-"],
                           "stdin": "{\"claims\":[{\"what\":\"claim of \(text)\",\"result\":\"ok\"}]}"])
        return try XCTUnwrap(try waitForReplies(pane, had + 1).last)
    }

    private func savedReport(_ repo: URL, _ id: String) -> String {
        (try? String(contentsOfFile: Queue.reportPath(Queue.queueDir(repo.path), id), encoding: .utf8)) ?? ""
    }

    private func assertSaved(_ said: [String: Any], _ text: String, _ repo: URL, _ id: String, line: UInt = #line) {
        XCTAssertEqual(said["code"] as? Int, 0, "\(said)", line: line)
        XCTAssertTrue((said["err"] as? String)?.contains("Cortland's queue has your report") == true, "\(said)", line: line)
        XCTAssertEqual(savedReport(repo, id), text + "\n", line: line)
        XCTAssertTrue(item(repo, id).reportClaims.contains("claim of \(text)"), item(repo, id).reportClaims, line: line)
    }

    /// Commits `file` in the item's worktree: the new commit.
    private func commitFile(_ repo: URL, _ id: String, _ file: String, remove: Bool = false) throws -> String {
        let wt = URL(fileURLWithPath: item(repo, id).worktree)
        if remove { try FileManager.default.removeItem(at: wt.appendingPathComponent(file)) }
        else { try "x\n".write(to: wt.appendingPathComponent(file), atomically: true, encoding: .utf8) }
        try git(wt, ["add", "-A"])
        XCTAssertEqual(try git(wt, ["-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", file]).code, 0)
        return try git(wt, ["rev-parse", "HEAD"]).out
    }

    private func waitForReviewer(_ repo: URL, _ id: String, not old: String = "") throws -> String {
        var pane = ""
        try waitUntil("a reviewer of \(id) runs") {
            let it = self.item(repo, id)
            guard Queue.reviewerStarted(it), let p = self.reviewerPane(repo, it), p != old, self.run(p) != nil else { return false }
            pane = p
            return true
        }
        return pane
    }

    func testAReportWhileCheckingTheSameCommitReplacesTheTextAndTheChecksCarryOn() throws {
        try linkCtl()
        try startDaemon(verify: try heldChecks(), queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        let commit = try commitFile(repo, id, "work.txt")
        assertSaved(try report(pane, "first"), "first", repo, id)
        try waitUntil("its checks run") { self.checked() == [commit] }
        assertSaved(try report(pane, "second"), "second", repo, id)
        XCTAssertEqual(item(repo, id).state, .checking)
        try letChecksGo()
        try waitForState(repo, id, .review)
        XCTAssertEqual(item(repo, id).checks, "pass")
        XCTAssertEqual(checked(), [commit], "the checks ran once")
        XCTAssertEqual(Queue.loadAttempts(Queue.queueDir(repo.path), id).count, 1)
        XCTAssertEqual(savedReport(repo, id), "second\n")
    }

    /// The first commit fails the checks and the second passes them.
    func testAReportWhileCheckingWithANewCommitStartsTheChecksOverOnIt() throws {
        try linkCtl()
        try startDaemon(verify: try heldChecks(), queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        let broken = try commitFile(repo, id, "BROKEN")
        assertSaved(try report(pane, "first"), "first", repo, id)
        try waitUntil("its checks run") { self.checked() == [broken] }
        let fixed = try commitFile(repo, id, "BROKEN", remove: true)
        assertSaved(try report(pane, "second"), "second", repo, id)
        try letChecksGo()
        try waitForState(repo, id, .review)
        XCTAssertEqual(item(repo, id).checks, "pass")
        XCTAssertEqual(item(repo, id).autoRounds, 0, "the broken commit's failure wasn't used")
        XCTAssertEqual(checked().last, fixed)
        let attempts = Queue.loadAttempts(Queue.queueDir(repo.path), id)
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(attempts[0]["evidence"]?.objectValue?["revision"]?.stringValue, fixed)
        XCTAssertEqual(attempts[0]["commit"]?.stringValue, fixed)
        XCTAssertEqual(savedReport(repo, id), "second\n")
    }

    func testAReportInReviewOfTheSameCommitKeepsTheReviewAndTellsTheReviewer() throws {
        try linkCtl()
        try letChecksGo()
        try startDaemon(verify: try heldChecks(), queue: "review = \"suggest\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        _ = try commitFile(repo, id, "work.txt")
        assertSaved(try report(pane, "first"), "first", repo, id)
        let rpane = try waitForReviewer(repo, id)
        let before = item(repo, id)

        // The reviewer's at work: it's told, and its review goes on.
        assertSaved(try report(pane, "second"), "second", repo, id)
        try waitUntil("the reviewer is told") { self.typed(rpane).contains("The worker replaced its report on \(id)") }
        XCTAssertTrue(typed(rpane).contains(Queue.reportPath(Queue.queueDir(real(repo)), id)), typed(rpane))
        XCTAssertTrue(typed(rpane).contains("<cortland from=\"Cortland\""), typed(rpane))
        XCTAssertEqual(item(repo, id).reviewStarted, before.reviewStarted)
        try linkedVerdict(rpane, id)
        try waitForVerdict(repo, id)
        XCTAssertEqual(item(repo, id).verdict, "accept")

        // Your turn: its verdict stands.
        assertSaved(try report(pane, "third"), "third", repo, id)
        XCTAssertEqual([item(repo, id).state.rawValue, item(repo, id).verdict], ["review", "accept"])
        XCTAssertEqual(item(repo, id).reviewRound, 1)
        XCTAssertEqual(checked().count, 1)
    }

    /// The reviewer's accept, from its pane.
    private func linkedVerdict(_ pane: String, _ id: String) throws {
        try command(pane, ["do": "ctl", "args": ["queue", "verdict", id, "accept", "It does it."]])
    }

    func testAReportInReviewWithANewCommitGoesBackToItsChecks() throws {
        try linkCtl()
        try letChecksGo()
        try startDaemon(verify: try heldChecks(), queue: "review = \"accept\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        let first = try commitFile(repo, id, "work.txt")
        assertSaved(try report(pane, "first"), "first", repo, id)
        let old = try waitForReviewer(repo, id)
        XCTAssertEqual(item(repo, id).reviewHead, first)
        try command(old, ["do": "stay"])
        _ = try waitForReplies(old)

        try letChecksGo(false)
        let second = try commitFile(repo, id, "more.txt")
        assertSaved(try report(pane, "second"), "second", repo, id)
        XCTAssertEqual(item(repo, id).state, .checking)
        // The old reviewer, still there, accepts what it read.
        try linkedVerdict(old, id)
        try waitUntil("the new commit is checked") { self.checked() == [first, second] }
        XCTAssertEqual(item(repo, id).state, .checking)
        try letChecksGo()
        let new = try waitForReviewer(repo, id, not: old)
        XCTAssertEqual(item(repo, id).reviewHead, second)
        XCTAssertEqual(task(repo, item(repo, id))?.workers.filter { $0.role == "reviewer" }.count, 2)
        XCTAssertNotEqual(replies(old).last?["code"] as? Int, 0)

        try linkedVerdict(new, id)
        try waitForState(repo, id, .done)
        XCTAssertEqual(item(repo, id).acceptedCommit, second)
    }

    /// On your turn, a verdict on the older commit goes with it.
    func testAReportWithANewCommitOnYourTurnDropsTheVerdict() throws {
        setReviewerMode("accept")
        try linkCtl()
        try letChecksGo()
        try startDaemon(verify: try heldChecks(), queue: "review = \"suggest\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        _ = try commitFile(repo, id, "work.txt")
        try report(pane, "first")
        try waitForVerdict(repo, id)
        try letChecksGo(false)
        let second = try commitFile(repo, id, "more.txt")
        assertSaved(try report(pane, "second"), "second", repo, id)
        XCTAssertEqual([item(repo, id).state.rawValue, item(repo, id).verdict], ["checking", ""])
        try letChecksGo()
        try waitUntil("it's reviewed again") { self.reviews(repo, id).count == 2 && self.item(repo, id).verdict == "accept" }
        XCTAssertEqual(item(repo, id).reviewHead, second)
    }

    /// Uncommitted work in a later report goes back to the worker; the item stays as it was.
    func testALaterReportWithUncommittedWorkGoesBackToTheWorker() throws {
        try linkCtl()
        try letChecksGo()
        try startDaemon(verify: try heldChecks(), queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        _ = try commitFile(repo, id, "work.txt")
        try report(pane, "first")
        try waitForState(repo, id, .review)
        try "x".write(toFile: item(repo, id).worktree + "/left.txt", atomically: true, encoding: .utf8)
        for round in 1...Queue.maxCommitRounds {
            XCTAssertEqual(try report(pane, "second")["code"] as? Int, 0)
            XCTAssertEqual([item(repo, id).commitRounds, checked().count], [round, 1])
            XCTAssertEqual(savedReport(repo, id), "first\n")
        }
        try waitUntil("the worker hears of it") { self.typed(pane).contains("You left uncommitted changes: left.txt") }
        assertSaved(try report(pane, "third"), "third", repo, id)
        XCTAssertEqual(item(repo, id).uncommitted, ["left.txt"])
        XCTAssertEqual([item(repo, id).state.rawValue, item(repo, id).checks], ["review", "pass"])
    }

    /// git status is held in a clean filter until both reports are in.
    func testTheLastOfTwoReportsDuringTheLookForUncommittedWorkIsSaved() throws {
        try linkCtl()
        try startDaemon(verify: "[\"true\"]", queue: "review = \"off\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo(files: [".gitattributes": "held.txt filter=held\n", "held.txt": "one\n"])
        let (id, pane) = try startItem(repo)
        let go = root.appendingPathComponent("look-on").path
        try git(repo, ["config", "filter.held.clean", "while [ ! -e '\(go)' ]; do sleep 0.1; done; cat"])
        // Same size, a new time: git has to read it again, through the filter.
        try FileManager.default.setAttributes([.modificationDate: Date() + 3600],
                                              ofItemAtPath: item(repo, id).worktree + "/held.txt")
        for text in ["first", "second"] {
            try command(pane, ["do": "ctl_beside", "args": ["report", text]])
            try waitUntil("the \(text) is in") {
                self.task(repo, self.item(repo, id))?.log.contains { $0.kind == "report" && $0.text == text } == true
            }
        }
        XCTAssertEqual(savedReport(repo, id), "")
        XCTAssertTrue(FileManager.default.createFile(atPath: go, contents: nil))
        XCTAssertEqual(try waitForReplies(pane, 2).map { $0["code"] as? Int }, [0, 0])
        XCTAssertEqual(savedReport(repo, id), "second\n")
        try waitForState(repo, id, .review)
        XCTAssertEqual(Queue.loadAttempts(Queue.queueDir(repo.path), id).count, 1)
    }

    func testAReportThatCantCountIsRefusedAndChangesNothing() throws {
        try linkCtl()
        try startDaemon(queue: "review = \"off\"\nmax_running = 9\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        func refused(_ pane: String, _ id: String, _ why: String, line: UInt = #line) throws {
            let before = try String(contentsOfFile: Queue.itemPath(Queue.queueDir(repo.path), id), encoding: .utf8)
            let said = try report(pane, "late")
            XCTAssertEqual(said["code"] as? Int, 1, line: line)
            XCTAssertEqual(said["err"] as? String, "Your report wasn't saved: \(why)\n", line: line)
            XCTAssertEqual(said["out"] as? String, "", line: line)
            XCTAssertEqual(savedReport(repo, id), "first\n", line: line)
            XCTAssertEqual(try String(contentsOfFile: Queue.itemPath(Queue.queueDir(repo.path), id), encoding: .utf8), before, line: line)
        }
        func reviewed(_ title: String) throws -> (id: String, pane: String) {
            let (id, pane) = try startItem(repo, title)
            try report(pane, "first")
            try waitForState(repo, id, .review)
            let had = replies(pane).count
            try command(pane, ["do": "stay"])
            _ = try waitForReplies(pane, had + 1)
            return (id, pane)
        }
        let (done, donePane) = try reviewed("Accepted")
        XCTAssertEqual(try ctl(["queue", "accept", done], in: repo).code, 0)
        try refused(donePane, done, "\(done) is already done.")

        let (again, oldPane) = try reviewed("Run again")
        XCTAssertEqual(try ctl(["queue", "retry", again], in: repo).code, 0)
        try waitUntil("its new worker runs") {
            let it = self.item(repo, again)
            // Once the old run's worktree is dealt with, nothing else writes the item.
            return it.state == .running && !it.worktreeNote.isEmpty && self.workerPane(repo, it).map { $0 != oldPane && self.run($0) != nil } == true
        }
        try refused(oldPane, again, "\(again) has another worker now.")
        XCTAssertEqual(item(repo, again).state, .running)
    }

    func testAReviewerThatChangesTheWorktreeIsNotActedOn() throws {
        setReviewerMode("touch")
        try startDaemon(queue: "review = \"accept\"\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        try waitForVerdict(repo, id)
        let it = item(repo, id)
        XCTAssertEqual(it.state, .review, "not accepted")
        XCTAssertEqual(it.verdict, "needs_you")
        XCTAssertTrue(it.verdictText.hasPrefix("The reviewer changed the worktree (modified: reviewer-was-here.txt), so its "
            + "verdict (approved) isn't acted on."), it.verdictText)
        let entry = try XCTUnwrap(reviews(repo, id).first)
        XCTAssertEqual(entry["not_acted_on"] as? Bool, true)
        let rpane = try XCTUnwrap(reviewerPane(repo, it))
        XCTAssertEqual((try waitForReplies(rpane).first?["result"] as? [String: Any])?["changed"] as? String,
                       "the reviewer changed the worktree (modified: reviewer-was-here.txt)")
    }

    /// What the reviewer said and why it didn't count, kept as fields through
    /// cortlandd, and what you're asked for each.
    func test_heldReviewIsKeptInFields() throws {
        try startDaemon(queue: "review = \"accept\"\nmax_running = 9\n")
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo(files: Self.pyTest)
        func ask(_ id: String) throws -> [String: Any] {
            let shown = try XCTUnwrap(try ctlJSON(["queue", "show", id], in: repo)["ask"] as? [String: Any], id)
            let list = try control(["action": "queue_list", "cwd": repo.path])
            let items = (list["result"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
            let listed = try XCTUnwrap(items.first { $0["id"] as? String == id }?["ask"] as? [String: Any], id)
            XCTAssertEqual(listed as NSDictionary, shown as NSDictionary)
            return shown
        }
        let own = "Checked the diff: it does it."
        let cases: [(name: String, mode: String, given: String, held: String, kind: String, why: String)] = [
            ("tests removed", "accept", "accept", "tests_removed", "approved", "it removes some of the project's automatic tests"),
            ("unchecked", "accept", "accept", "tests_unchecked", "approved", "Cortland couldn't check whether it removes tests"),
            ("files changed", "touch", "accept", "files_changed", "approved", "its files changed while it was being reviewed"),
            ("another checkout", "detach", "accept", "other_checkout", "approved",
             "its folder was switched to another version of the code during the review"),
            ("left to you", "needs_you", "needs_you", "", "asks", ""),
            ("no verdict", "leave", "none", "", "unreviewed", ""),
        ]
        for c in cases {
            setReviewerMode(c.mode)
            let (id, pane) = try startItem(repo, c.name)
            if c.name == "tests removed" {
                // A picture, for the drawer to show.
                let evidence = Queue.evidenceDir(Queue.queueDir(repo.path), id)
                try FileManager.default.createDirectory(atPath: evidence, withIntermediateDirectories: true)
                try Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(fileURLWithPath: evidence + "/shot.png"))
                try deleteTestAndReport(repo, id, pane)
            } else {
                if c.name == "unchecked" {
                    var it = item(repo, id)
                    it.baseCommit = String(repeating: "1", count: 40)
                    try Queue.saveItem(Queue.queueDir(repo.path), it).get()
                    try command(pane, ["do": "report"])
                } else {
                    try commitAndReport(repo, id, pane)
                }
            }
            try waitForVerdict(repo, id)
            let it = item(repo, id), entry = try XCTUnwrap(reviews(repo, id).last), asked = try ask(id)
            XCTAssertEqual([it.state.rawValue, it.acceptedBy, it.verdict], ["review", "", "needs_you"], c.name)
            XCTAssertEqual([it.verdictGiven, it.verdictHeld], [c.given, c.held], c.name)
            XCTAssertEqual(asked["kind"] as? String, c.kind, c.name)
            XCTAssertEqual(asked["why"] as? String, c.why.isEmpty ? nil : "Why you: \(c.why), so an agent can't accept it alone.", c.name)
            XCTAssertEqual(asked["full"] as? String, entry["text"] as? String, c.name)
            XCTAssertEqual(entry["said"] as? String, c.held.isEmpty ? nil : own, c.name)
            XCTAssertEqual(asked["said"] as? String, c.kind == "asks" ? "Is this in scope?" : nil, c.name)
            let first = c.name == "tests removed"
            XCTAssertEqual(asked["pictures"] as? Int, first ? 1 : nil, c.name)
            XCTAssertEqual(asked["headline"] as? String, first ? "Does this look right to you?" : "Is this OK to accept?", c.name)
            XCTAssertEqual(asked["more"] as? String, c.kind == "unreviewed" ? "Read why no agent reviewed it" : "Read the full review", c.name)
            guard first else { continue }
            let shown = try ctlJSON(["queue", "show", id], in: repo)
            XCTAssertEqual([shown["verdict_given"] as? String, shown["verdict_held"] as? String], ["accept", "tests_removed"])

            // Both go once the next round starts, and nothing is asked while it's reviewed.
            setReviewerMode("sleep")
            _ = try ctlJSON(["queue", "send-back", id, "Keep", "it."], in: repo)
            XCTAssertEqual(item(repo, id).verdictGiven + item(repo, id).verdictHeld, "")
            try command(pane, ["do": "report"])
            try waitUntil("its next review starts") { Queue.reviewerStarted(self.item(repo, id)) }
            XCTAssertEqual(item(repo, id).verdictGiven + item(repo, id).verdictHeld, "")
            XCTAssertNil(try ctlJSON(["queue", "show", id], in: repo)["ask"])
        }
    }

    func testAReviewersCostDoesntCountAgainstTheBudget() throws {
        try startDaemon()
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        try waitUntil("the reviewer runs") {
            let it = self.item(repo, id)
            return Queue.reviewerStarted(it) && self.reviewerPane(repo, it).map { self.run($0) != nil } == true
        }
        let rpane = try XCTUnwrap(reviewerPane(repo, item(repo, id)))
        // Running, so only whose cost it is keeps the item from being stopped.
        var it = item(repo, id)
        it.budgetUsd = "10"
        it.state = .running
        try Queue.saveItem(Queue.queueDir(repo.path), it).get()
        // $50 of Opus 4.8's input.
        let telemetry = #"{"model":"claude-opus-4-8","inputTokens":10000000,"outputTokens":0,"cacheReadTokens":0,"#
            + #""cacheCreation5mTokens":0,"cacheCreation1hTokens":0,"assistantResponses":1,"userPrompts":1,"contextTokens":1000}"#
        func report(_ pane: String) throws {
            XCTAssertEqual(try control(["action": "report_telemetry", "pane_id": pane, "telemetry": telemetry,
                                        "agent": "claude"])["ok"] as? Bool, true)
        }
        try report(rpane)
        XCTAssertEqual(item(repo, id).state, .running)
        XCTAssertTrue(try sessionAlive(rpane))
        // The same cost from its worker stops it.
        try report(pane)
        XCTAssertEqual(item(repo, id).reason, "over budget: $50.00 of $10.00: the worker was stopped")
    }

    func testDecideStopsTheReviewerAndTheItemIsYours() throws {
        try startDaemon()
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        try waitUntil("the reviewer runs") {
            let it = self.item(repo, id)
            return Queue.reviewerStarted(it) && self.reviewerPane(repo, it).map { self.run($0) != nil } == true
        }
        let rpane = try XCTUnwrap(reviewerPane(repo, item(repo, id)))
        XCTAssertEqual(try ctlJSON(["queue", "show", id], in: repo)["agent_review"] as? String, "reviewing")

        // Not yours while it reviews; and a verdict only from its reviewer's pane.
        let early = try ctl(["queue", "accept", id], in: repo)
        XCTAssertEqual(early.err, "The agent is still reviewing \(id): wait for its verdict, or stop the reviewer first "
            + "(Decide without the reviewer, or cortland-ctl queue decide \(id))\n")
        let notMine = try ctl(["queue", "verdict", id, "accept", "fine"], in: repo)
        XCTAssertEqual(notMine.err, "A verdict comes only from the pane of \(id)'s reviewer (the agent Cortland starts to "
            + "review it once its checks pass)\n")
        XCTAssertEqual(try ctl(["queue", "send-back", id], in: repo).err,
                       "queue send-back requires your feedback (or - to read it from stdin)\n")

        let decided = try ctlJSON(["queue", "decide", id], in: repo)
        XCTAssertEqual(decided["state"] as? String, "review")
        try waitUntil("the reviewer's pane closes") { try !self.sessionAlive(rpane) }
        let it = item(repo, id)
        XCTAssertTrue(it.reviewStarted.isEmpty && it.reviewPending.isEmpty)
        XCTAssertEqual(reviews(repo, id).first?["label"] as? String, "stopped")
        XCTAssertEqual(try ctl(["queue", "decide", id], in: repo).err, "\(id) isn't under agent review: it's yours already\n")

        // Yours: send it back with your feedback.
        let sent = try ctlJSON(["queue", "send-back", id, "Add", "a", "test."], in: repo)
        XCTAssertEqual(sent["state"] as? String, "running")
        try waitUntil("the worker gets your feedback") { self.typed(pane).contains("Add a test.") }
    }

    // MARK: - The worker never drives its reviewer

    func testAWorkerCannotTypeKeyRunOrSendIntoItsReviewersPane() throws {
        try startDaemon()
        try attachWindow(headlessChecks: true)
        let repo = try makeRepo()
        let (id, pane) = try startItem(repo)
        try command(pane, ["do": "report"])
        var rpane = ""
        try waitUntil("the reviewer runs") {
            let it = self.item(repo, id)
            guard Queue.reviewerStarted(it), let p = self.reviewerPane(repo, it), self.run(p) != nil else { return false }
            rpane = p
            return true
        }
        let before = typed(rpane)

        try command(pane, ["do": "poke", "target": rpane, "id": id])
        try waitUntil("the worker tried") { self.run(pane)?["poke"] != nil }
        let poke = try XCTUnwrap(run(pane)?["poke"] as? [String: [String: Any]])
        for action in ["pane_send_text", "pane_run", "pane_send_key", "pane_message"] {
            XCTAssertEqual(poke[action]?["ok"] as? Bool, false, action)
            XCTAssertEqual(poke[action]?["error"] as? String, "Not allowed: \(action) into a queue reviewer's pane from an "
                + "agent's pane (the reviewer judges the work on its own)")
        }
        XCTAssertEqual(poke["verdict"]?["error"] as? String, "A verdict comes only from the pane of \(id)'s reviewer (the "
            + "agent Cortland starts to review it once its checks pass)")
        // By its name too.
        let t = try XCTUnwrap(task(repo, item(repo, id)))
        let rid = try XCTUnwrap(t.workers.last { $0.role == "reviewer" }?.id)
        try command(pane, ["do": "poke", "target": rid, "id": id])
        try waitUntil("the worker tried by name") {
            (self.run(pane)?["poke"] as? [String: [String: Any]])?["pane_message"]?["error"] as? String != nil
                && FileManager.default.fileExists(atPath: self.root.appendingPathComponent("cmd/\(pane).json").path) == false
        }
        usleep(500_000)
        XCTAssertEqual(typed(rpane), before, "nothing reached the reviewer")
        XCTAssertTrue(Queue.reviewerStarted(item(repo, id)), "still reviewing")

        // You (not an agent's pane) still can.
        let you = try ctl(["send", rpane, "From the person."], in: repo)
        XCTAssertEqual(you.code, 0, you.err)
    }
}
