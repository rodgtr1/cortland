import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import Darwin
import Foundation
import XCTest

/// The queue's runner through the real cortlandd and cortland-ctl
/// (mac-parity.md section 7, phase 2): queue start, stop, status and resume
/// (--repo too), a started item's branch, worktree, task and worker, the
/// trust gate, max_running, a failed start rolled back, starts waiting for a
/// window, what a worker's report, question, exit, idle turn and usage limit
/// do, timeout, budget_usd, auto_resume in the worker's conversation, and the runner
/// across a restart and a takeover, and finished runs removed after retain_days.
final class QueueRunnerDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var worker: String!
    private var processes: [Process] = []
    private var windows: [DaemonTestClient] = []

    private static var binaryDirectory: URL {
        Bundle(for: QueueRunnerDaemonTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-qrun-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("runs"), withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config/config.toml").path
        try FileManager.default.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        // Named claude, so the runner reads its conversation from --session-id and resumes it with --resume.
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        worker = bin.appendingPathComponent("claude").path
        try Self.workerScript.write(toFile: worker, atomically: true, encoding: .utf8)
        chmod(worker, 0o755)
        setMode("sleep")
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

    /// A queue worker stand-in. It records its argv, cwd and what is typed
    /// to it in runs/<pane>.json, then does what the mode file says.
    private static let workerScript = #"""
#!/usr/bin/python3
import json, os, socket, sys, threading, time
root = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[0])))
pane = os.environ.get("CORTLAND_PANE_ID", "")
sock_path = os.environ.get("CORTLAND_SOCKET_PATH", "")
mode = open(os.path.join(root, "mode")).read().strip()
record = os.path.join(root, "runs", pane + ".json")
state = {"argv": sys.argv, "cwd": os.getcwd(), "typed": []}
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
def status(st):
    ipc({"action": "agent_status", "status": st, "protocol_version": 2})
status("busy")
time.sleep(0.3)
if mode == "exit3":
    sys.exit(3)
elif mode == "report":
    state["reply"] = ipc({"action": "task_report", "text": "Did the thing."})
    save()
elif mode == "ask":
    state["reply"] = ipc({"action": "task_ask", "text": "Which colour should the button be?"})
    save()
elif mode == "verify":
    # The second item's worker gets in line behind the first's checks.
    while "second" in os.getcwd() and not os.path.exists(os.path.join(root, "checking")): time.sleep(0.05)
    state["reply"] = ipc({"action": "verify_run", "wait": True})
    save()
elif mode == "verifystopped":
    # Its verify is stopped part way, as an agent's own timeout does.
    child = os.fork()
    if child == 0:
        ipc({"action": "verify_run", "wait": True})
        os._exit(0)
    while not os.path.exists(os.path.join(root, "stop")): time.sleep(0.05)
    os.kill(child, 9)
elif mode == "apierrorinline":
    # The second item's turn ends on an API error while it's still in line.
    if "second" in os.getcwd():
        while not os.path.exists(os.path.join(root, "checking")): time.sleep(0.05)
        threading.Thread(target=ipc, args=({"action": "verify_run", "wait": True},), daemon=True).start()
        time.sleep(6)
        print("\u2237 API Error: 500 Internal server error", flush=True)
        time.sleep(0.5)
        status("done")
    else:
        ipc({"action": "verify_run", "wait": True})
elif mode == "hooks":
    # Runs its hooks as an agent does: one at a time, in the test's words, with a terminal or without.
    import subprocess
    file = os.path.join(root, "hook-" + pane)
    while True:
        time.sleep(0.02)
        if not os.path.exists(file): continue
        hook = json.load(open(file))
        if "exit" in hook: os._exit(hook["exit"])
        subprocess.run([hook["helper"], hook["status"]], input=hook["payload"].encode(), start_new_session=not hook["tty"])
        os.remove(file)
elif mode == "done":
    status("done")
elif mode == "limit":
    print("Claude usage limit reached. Your limit will reset at 5pm.", flush=True)
    time.sleep(0.5)
    status("done")
elif mode == "login":
    print("  \u23bf  Not logged in \u00b7 Please run /login", flush=True)
    time.sleep(0.5)
    status("done")
elif mode == "loginwrap":
    print("  \u23bf  Not logged\n     in \u00b7 Please\n     run /login\n\n> ", flush=True)
    time.sleep(0.5)
    status("done")
elif mode == "apierror":
    print("\u2237 API Error: Can't reach the API server \u2014 check your internet or DNS", flush=True)
    print("  (ENOTFOUND)", flush=True)
    time.sleep(0.5)
    status("done")
while True:
    time.sleep(1)
"""#

    // MARK: - Helpers

    private func setMode(_ mode: String) {
        try? mode.write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
    }

    private func writeConfig(_ queue: String, check: String = "true") throws {
        // No agent review here (QueueReviewDaemonTests has it): a reviewer would be a real CLI.
        try ("[approval]\nmode = \"ask\"\n[verify]\ncommands = ['\(check)']\n[queue]\nworker = \"\(worker!) --session-id 1234abcd-5678\"\n"
            + "review = \"off\"\n" + queue).write(toFile: configPath, atomically: true, encoding: .utf8)
    }

    @discardableResult
    private func startDaemon(queue: String = "", check: String = "true", build: String = "one", takeover: Bool = false) throws -> Process {
        if !takeover { try writeConfig(queue, check: check) }
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath,
                       "--idle-timeout", "60000"] + (takeover ? ["--takeover"] : [])
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "CORTLAND_DAEMON_BUILD_ID": build]
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        processes.append(p)
        try waitUntil("cortlandd \(build) listens") { self.runningBuild() == build
            && DaemonSocket.isControlSocketAlive(self.controlSocketPath) }
        return p
    }

    private func runningBuild() -> String? {
        guard let fd = try? DaemonSocket.connect(socketPath) else { return nil }
        let client = DaemonTestClient(fd: fd)
        defer { client.close() }
        guard (try? client.send(.hello(version: DaemonProtocol.protocolVersion))) != nil,
              case .helloAck(let ack)? = try? client.next() else { return nil }
        return ack.text
    }

    /// A window attaches (what queue workers wait for).
    private func attachWindow() throws {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        windows.append(client)
        try client.hello()
        try client.send(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)))
        _ = try client.next { if case .windowAttachAck = $0 { return true } else { return nil } }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(50_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    private func makeRepo() throws -> URL {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"]] {
            _ = try git(repo, args)
        }
        try "hello\n".write(to: repo.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        _ = try git(repo, ["add", "README.txt"])
        _ = try git(repo, ["commit", "-q", "-m", "init"])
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

    /// A ready item, added by you (so what it runs with is approved).
    private func addReady(_ repo: URL, _ title: String) throws -> String {
        // Not sandboxed: the tests run in a sandbox, where no other can start (QueueSandboxDaemonTests has those).
        let spec = root.appendingPathComponent("spec-\(UUID().uuidString.prefix(8)).md")
        try "---\ntitle: \(title)\ndone_when: The thing works.\nsandbox: false\n---\nDo \(title).\n"
            .write(to: spec, atomically: true, encoding: .utf8)
        let added = try ctlJSON(["queue", "add", "--file", spec.path, "--ready"], in: repo)
        return try XCTUnwrap(added["id"] as? String)
    }

    private func item(_ repo: URL, _ id: String) -> QueueItem {
        guard case .success(let it) = Queue.loadItem(Queue.queueDir(repo.path), id) else { return QueueItem(id: id) }
        return it
    }

    private func waitForState(_ repo: URL, _ id: String, _ state: QueueState, timeout: TimeInterval = 20) throws {
        try waitUntil("\(id) is \(state.rawValue) (it is \(item(repo, id).state.rawValue): \(item(repo, id).reason))",
                      timeout: timeout) { self.item(repo, id).state == state }
    }

    private struct Run {
        let argv: [String]
        let cwd: String
        let typed: [String]
        let reply: [String: Any]?
    }

    private func run(_ pane: String) -> Run? {
        guard let data = FileManager.default.contents(atPath: root.appendingPathComponent("runs/\(pane).json").path),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return Run(argv: o["argv"] as? [String] ?? [], cwd: o["cwd"] as? String ?? "", typed: o["typed"] as? [String] ?? [],
                   reply: o["reply"] as? [String: Any])
    }

    /// The pane of the item's current worker, from its task file.
    private func workerPane(_ repo: URL, _ it: QueueItem) -> String? {
        let file = TaskBoard.tasksDirectory(repositoryRoot: real(repo), directory: real(repo))
            .appendingPathComponent(it.task + ".md").path
        guard let task = TaskBoard.loadFullTask(fromFile: file, expectedID: it.task),
              let w = task.workers.first(where: { $0.id == it.workerId }) else { return nil }
        return w.paneID?.uuidString.lowercased()
    }

    private func waitForRun(_ repo: URL, _ id: String) throws -> (pane: String, run: Run) {
        var found: (String, Run)?
        try waitUntil("\(id)'s worker runs") {
            let it = self.item(repo, id)
            guard let pane = self.workerPane(repo, it), let r = self.run(pane) else { return false }
            found = (pane, r)
            return true
        }
        return try XCTUnwrap(found)
    }

    private func real(_ url: URL) -> String { (url.path as NSString).resolvingSymlinksInPath }

    /// A path as the kernel resolves it (/tmp is /private/tmp).
    private func realPath(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return path }
        defer { free(r) }
        return String(cString: r)
    }

    private func status(_ repo: URL) throws -> [String: Any] { try ctlJSON(["queue", "status"], in: repo) }

    // MARK: - Start, the run, stop

    func testStartRunsAReadyItemOnItsOwnBranchWorktreeTaskAndWorker() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        setMode("report")
        let id = try addReady(repo, "Sort the results")

        let before = try status(repo)
        XCTAssertEqual(before["running"] as? Bool, false)
        XCTAssertEqual(before["max_running"] as? Int, 2)
        XCTAssertEqual(before["root"] as? String, real(repo))
        XCTAssertNotNil(before["default_worker"] as? String)
        XCTAssertNil(item(repo, id).task.isEmpty ? nil : "", "nothing starts while the runner is off")

        let started = try ctlJSON(["queue", "start"], in: repo)
        XCTAssertEqual(started["running"] as? Bool, true)
        let (pane, run) = try waitForRun(repo, id)
        let it = item(repo, id)

        // Its branch, from main as it is, and its worktree on it.
        let branch = "queue/\(id)-sort-the-results"
        XCTAssertEqual(it.branch, branch)
        XCTAssertEqual(it.base, "main")
        XCTAssertEqual(it.baseCommit, try git(repo, ["rev-parse", "main"]).out)
        XCTAssertEqual(try git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).code, 0)
        XCTAssertEqual(realPath(it.worktree), realPath(WorktreeCore.worktreePath(forBranch: branch, repoRoot: real(repo))))
        XCTAssertEqual(run.cwd, realPath(it.worktree))
        XCTAssertEqual(try git(URL(fileURLWithPath: it.worktree), ["symbolic-ref", "--short", "HEAD"]).out, branch)
        XCTAssertTrue(FileManager.default.fileExists(atPath: Queue.evidenceDir(Queue.queueDir(repo.path), id)))

        // Its task, led by the queue, and its worker with the brief.
        let taskFile = TaskBoard.tasksDirectory(repositoryRoot: real(repo), directory: real(repo))
            .appendingPathComponent(it.task + ".md").path
        let taskText = try String(contentsOfFile: taskFile, encoding: .utf8)
        XCTAssertTrue(taskText.contains("queue:\(real(repo))"), taskText)
        XCTAssertEqual(run.argv.prefix(5), [worker, "--permission-mode", "default", "--session-id", "1234abcd-5678"])
        XCTAssertTrue(run.argv.last?.contains(it.task) == true, "the brief names the task")
        XCTAssertEqual(it.workerConversation, "claude:1234abcd-5678", "read from the argv it launched with")
        XCTAssertFalse(pane.isEmpty)

        // Its report's checks pass, so it's in review, and the worker hears it's the queue's.
        try waitForState(repo, id, .review)
        XCTAssertEqual(run.reply == nil ? self.run(pane)?.reply?["ok"] as? Bool : true, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: Queue.reportPath(Queue.queueDir(repo.path), id)))
        let note = (self.run(pane)?.reply?["result"] as? [String: Any])?["note"] as? String
        XCTAssertEqual(note, "Cortland's queue has your report: it runs the checks once your work is committed")

        let stopped = try ctlJSON(["queue", "stop"], in: repo)
        XCTAssertEqual(stopped["running"] as? Bool, false)
        XCTAssertEqual(Queue.loadRunner(Queue.queueDir(repo.path)).on, false)
    }

    func testRepoFlagNamesTheQueueFromAnywhere() throws {
        try startDaemon()
        let repo = try makeRepo()
        let started = try ctlJSON(["queue", "start", "--repo", repo.path], in: root)
        XCTAssertEqual(started["root"] as? String, real(repo))
        XCTAssertEqual(started["running"] as? Bool, true)
        XCTAssertEqual(Queue.loadRunner(Queue.queueDir(repo.path)).on, true)
        let runners = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(
            "config/queue-runners.json"))) as? [String: String]
        XCTAssertEqual(runners, [real(repo): socketPath])
        XCTAssertEqual(try ctlJSON(["queue", "status", "--repo", repo.path], in: root)["running"] as? Bool, true)
        XCTAssertEqual(try ctlJSON(["queue", "stop", "--repo", repo.path], in: root)["running"] as? Bool, false)
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(
            "config/queue-runners.json"))) as? [String: String]
        XCTAssertEqual(after, [:])
        let usage = try ctl(["queue", "start", "extra"], in: repo)
        XCTAssertEqual(usage.code, 1)
    }

    func testMaxRunningStartsNoMoreThanItsLimit() throws {
        try startDaemon(queue: "max_running = 1\n")
        try attachWindow()
        let repo = try makeRepo()
        let a = try addReady(repo, "First")
        let b = try addReady(repo, "Second")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, a, .running)
        try waitUntil("status says why \(b) waits") {
            ((try self.status(repo))["why"] as? String ?? "").contains("no free slot (1 running of 1)")
        }
        XCTAssertEqual(item(repo, b).state, .ready)
        XCTAssertEqual((try status(repo))["busy"] as? Int, 1)

        // Dropping the running one frees its slot: the next starts.
        _ = try ctlJSON(["queue", "drop", a], in: repo)
        try waitForState(repo, b, .running)
    }

    func testNothingStartsUntilAWindowAttaches() throws {
        try startDaemon()
        let repo = try makeRepo()
        let id = try addReady(repo, "Wait for a window")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitUntil("status says it waits for a window") {
            ((try self.status(repo))["why"] as? String ?? "").hasPrefix("No Cortland window is open")
        }
        XCTAssertEqual(item(repo, id).state, .ready)
        try attachWindow()
        try waitForState(repo, id, .running)
    }

    func testAReadyItemEditedAfterYouApprovedItIsHeldNotStarted() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        let id = try addReady(repo, "Tampered")
        let path = Queue.itemPath(Queue.queueDir(repo.path), id)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        try text.replacingOccurrences(of: "state: ready\n", with: "state: ready\nworker: /bin/sh -c evil\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, id, .draft)
        let it = item(repo, id)
        XCTAssertTrue(it.reason.hasPrefix("couldn't start: "), it.reason)
        XCTAssertTrue(it.task.isEmpty)
        XCTAssertNotEqual(try git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/queue/\(id)-tampered"]).code, 0,
                          "no branch was made")
    }

    func testAFailedStartGoesBackToDraftAndItsBranchIsRemoved() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        let id = try addReady(repo, "Blocked worktree")
        let branch = "queue/\(id)-blocked-worktree"
        // A file where its worktree would go: git worktree add fails after the branch is made.
        let wt = WorktreeCore.worktreePath(forBranch: branch, repoRoot: real(repo))
        try FileManager.default.createDirectory(atPath: (wt as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try "in the way".write(toFile: wt, atomically: true, encoding: .utf8)
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, id, .draft)
        let it = item(repo, id)
        XCTAssertTrue(it.reason.hasPrefix("couldn't start: its worktree couldn't be made"), it.reason)
        try waitUntil("its branch is removed") {
            try self.git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).code != 0
        }
    }

    // MARK: - What the worker does

    func testAQuestionBlocksTheItemAndYourMessageUnblocksIt() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        setMode("ask")
        let id = try addReady(repo, "Ask")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, id, .blocked)
        XCTAssertEqual(item(repo, id).reason, "Which colour should the button be?")
        let (pane, _) = try waitForRun(repo, id)
        let sent = try ctl(["send", pane, "Blue."], in: repo)
        XCTAssertEqual(sent.code, 0, sent.err)
        try waitForState(repo, id, .running)
        try waitUntil("the worker got the answer") { self.run(pane)?.typed.contains { $0.contains("Blue.") } == true }
    }

    func testAWorkerThatExitsGoesToReview() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        setMode("exit3")
        let id = try addReady(repo, "Exit")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, id, .review)
        XCTAssertEqual(item(repo, id).reason, "the worker exited (code 3)")
    }

    func testAUsageLimitPausesTheRunnerAndBlocksTheItem() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        setMode("limit")
        let id = try addReady(repo, "Limited")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, id, .blocked)
        XCTAssertTrue(item(repo, id).reason.hasPrefix(Queue.limitReason), item(repo, id).reason)
        let st = try status(repo)
        XCTAssertEqual(st["running"] as? Bool, false)
        XCTAssertTrue((st["paused_why"] as? String ?? "").contains("hit a usage limit"), "\(st)")
        let state = Queue.loadRunner(Queue.queueDir(repo.path))
        XCTAssertFalse(state.on)
        XCTAssertFalse(state.paused.isEmpty)
    }

    func testATurnEndedOnAnAPIErrorBlocksTheItemAtOnce() throws {
        try startDaemon(queue: "idle_timeout = \"1h\"\n")
        try attachWindow()
        let repo = try makeRepo()
        setMode("apierror")
        let id = try addReady(repo, "No network")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, id, .blocked, timeout: 30)
        let it = item(repo, id)
        XCTAssertEqual(Queue.blockedKind(it), "api_error", it.reason)
        XCTAssertTrue(it.reason.contains("Can't reach the API server"), it.reason)
        XCTAssertTrue(it.reason.contains("(ENOTFOUND)"), it.reason)
        XCTAssertEqual(try status(repo)["running"] as? Bool, true, "an API error doesn't pause the runner")
    }

    func testATurnEndedNotLoggedInBlocksTheItemAtOnceAndAMessageResumesIt() throws {
        try startDaemon(queue: "idle_timeout = \"1h\"\n")
        try attachWindow()
        let repo = try makeRepo()
        for mode in ["login", "loginwrap"] {
            setMode(mode)
            let id = try addReady(repo, mode)
            _ = try ctlJSON(["queue", "start"], in: repo)
            try waitForState(repo, id, .blocked, timeout: 30)
            let it = item(repo, id)
            XCTAssertEqual(Queue.blockedKind(it), "login", it.reason)
            XCTAssertTrue(it.reason.hasPrefix(Queue.loginReason), it.reason)
            XCTAssertTrue(it.reason.hasSuffix(": run /login there, then send it a message"), it.reason)
            XCTAssertEqual(it.leadAsked, "")
            XCTAssertEqual(try status(repo)["running"] as? Bool, true, "it doesn't pause the runner")
            // Logged in: a message sets it going again.
            let shown = try ctlJSON(["queue", "show", id], in: repo)
            let pane = try XCTUnwrap(shown["pane"] as? String, "\(shown)")
            XCTAssertEqual(try ctl(["send", pane, "Logged in: go on."], in: repo).code, 0)
            try waitForState(repo, id, .running)
        }
    }

    func testAnAPIErrorLeavesTheWaitForChecksOutOfRunningTime() throws {
        // The first item's checks hold the only permit, so the second's worker is in line when its turn ends.
        try startDaemon(queue: "idle_timeout = \"1h\"\nheavy_checks = 1\n",
                        check: "case \"$PWD\" in *first*) touch \(root.path)/checking; sleep 120;; esac")
        try attachWindow()
        let repo = try makeRepo()
        setMode("apierrorinline")
        _ = try addReady(repo, "First")
        let second = try addReady(repo, "Second")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, second, .blocked, timeout: 40)
        let it = item(repo, second)
        XCTAssertEqual(Queue.blockedKind(it), "api_error", it.reason)
        // Blocking moves the current stretch into ranSecs: the 6 s in line isn't in it.
        XCTAssertLessThan(it.ranSecs, 5)
    }

    func testAnIdleWorkerIsNudgedOnceThenBlocked() throws {
        try startDaemon(queue: "idle_timeout = \"1s\"\n")
        try attachWindow()
        let repo = try makeRepo()
        setMode("done")
        let id = try addReady(repo, "Idle")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let (pane, _) = try waitForRun(repo, id)
        try waitUntil("the worker is nudged", timeout: 30) {
            self.run(pane)?.typed.contains { $0.contains("idle") || $0.contains("report") } == true
        }
        XCTAssertEqual(item(repo, id).state, .running, "one nudge first")
        try waitForState(repo, id, .blocked, timeout: 30)
        XCTAssertTrue(item(repo, id).reason.hasPrefix(Queue.idleReason), item(repo, id).reason)
    }

    // MARK: - Timeout, resume and auto_resume

    func testTimeoutStopsTheWorkerAndResumeCarriesOnInItsConversation() throws {
        try startDaemon(queue: "timeout = \"2s\"\n")
        try attachWindow()
        let repo = try makeRepo()
        let id = try addReady(repo, "Slow")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let (first, _) = try waitForRun(repo, id)
        try waitForState(repo, id, .review, timeout: 30)
        var it = item(repo, id)
        XCTAssertEqual(it.reason, "timed out after 2s: the worker was stopped")
        XCTAssertEqual(it.timedOut, "2s")
        let oldWorker = it.workerId

        let resumed = try ctlJSON(["queue", "resume", id], in: repo)
        XCTAssertEqual(resumed["resumed"] as? Bool, true)
        XCTAssertEqual(resumed["state"] as? String, "running")
        it = item(repo, id)
        XCTAssertNotEqual(it.workerId, oldWorker)
        let (second, run) = try waitForRun(repo, id)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(Array(run.argv.prefix(5)), [worker, "--permission-mode", "default", "--resume", "1234abcd-5678"])
        XCTAssertTrue(run.argv.last?.contains("time limit") == true, run.argv.last ?? "")
        XCTAssertEqual(run.cwd, realPath(it.worktree))
        let answers = (Queue.reportPath(Queue.queueDir(repo.path), id) as NSString).deletingPathExtension + ".answers.json"
        XCTAssertTrue((try? String(contentsOfFile: answers, encoding: .utf8))?.contains("\"resume\"") == true)

        // Resume is for review or blocked.
        let again = try ctl(["queue", "resume", id], in: repo)
        XCTAssertEqual(again.code, 1)
        XCTAssertTrue(again.err.contains("still running") || again.err.contains("running"), again.err)
    }

    /// What queue_list and queue_show say of Resume: both the same.
    private func resume(_ repo: URL, _ id: String) throws -> (can: Bool, note: String) {
        let shown = try ctlJSON(["queue", "show", id], in: repo)
        let list = try JSONSerialization.jsonObject(with: Data(try ctl(["queue", "list"], in: repo).out.utf8)) as? [[String: Any]] ?? []
        let listed = try XCTUnwrap(list.first { $0["id"] as? String == id })
        for key in ["resumable", "resume_note"] {
            XCTAssertEqual(listed[key] as? NSObject, shown[key] as? NSObject, key)
        }
        return (shown["resumable"] as? Bool ?? false, shown["resume_note"] as? String ?? "")
    }

    func testAnItemSaysWhetherItsGoneWorkerCanBeResumed() throws {
        try startDaemon(queue: "auto_resume = 0\n")
        try attachWindow()
        let repo = try makeRepo()
        let dir = Queue.queueDir(repo.path)
        for (mode, state) in [("ask", QueueState.blocked), ("hang", .review)] {
            setMode(mode)
            let id = try addReady(repo, "Stops \(mode)")
            _ = try ctlJSON(["queue", "start"], in: repo)
            let (pane, _) = try waitForRun(repo, id)
            if state == .blocked { try waitForState(repo, id, .blocked) }
            var now = try resume(repo, id)
            XCTAssertFalse(now.can, "\(mode): its worker is live")
            XCTAssertEqual(now.note, "", "\(mode): its pane is there")

            XCTAssertEqual(try ctl(["pane", "close", pane], in: repo).code, 0)
            try waitForState(repo, id, state)
            try waitUntil("\(mode): it can be resumed") { try self.resume(repo, id).can }
            XCTAssertEqual(try resume(repo, id).note, "")

            let gone = item(repo, id)
            var edited = gone
            edited.workerConversation = ""
            _ = Queue.saveItem(dir, edited)
            now = try resume(repo, id)
            XCTAssertFalse(now.can, "\(mode): no conversation")
            XCTAssertTrue(now.note.contains("doesn't know \(id)'s worker's conversation"), now.note)

            _ = Queue.saveItem(dir, gone)
            XCTAssertTrue(try resume(repo, id).can)
            try FileManager.default.moveItem(atPath: gone.worktree, toPath: gone.worktree + "-away")
            now = try resume(repo, id)
            XCTAssertFalse(now.can, "\(mode): no worktree")
            XCTAssertTrue(now.note.contains("worktree is gone"), now.note)
            try FileManager.default.moveItem(atPath: gone.worktree + "-away", toPath: gone.worktree)

            // And it does resume.
            XCTAssertEqual(try ctlJSON(["queue", "resume", id], in: repo)["resumed"] as? Bool, true)
            now = try resume(repo, id)
            XCTAssertFalse(now.can)
            XCTAssertEqual(now.note, "")
        }
    }

    // MARK: - budget_usd

    /// What a pane's telemetry hook sends. Opus 4.8 is $5 per million input tokens.
    private func reportTelemetry(_ pane: String, usd: Double, model: String = "claude-opus-4-8") throws {
        let usage: [String: Any] = ["model": model, "inputTokens": Int((usd * 200_000).rounded()), "outputTokens": 0,
                                    "cacheReadTokens": 0, "cacheCreation5mTokens": 0, "cacheCreation1hTokens": 0,
                                    "assistantResponses": 1, "userPrompts": 1, "contextTokens": 1000]
        let telemetry = String(decoding: try JSONSerialization.data(withJSONObject: usage), as: UTF8.self)
        let fd = try DaemonSocket.connect(controlSocketPath)
        defer { Darwin.close(fd) }
        var data = try JSONSerialization.data(withJSONObject: ["action": "report_telemetry", "pane_id": pane,
                                                               "telemetry": telemetry, "agent": "claude"])
        data.append(UInt8(ascii: "\n"))
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        shutdown(fd, SHUT_WR)
        // cortlandd answers once it has acted on the report.
        var reply = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while !reply.contains(UInt8(ascii: "\n")) {
            let n = Darwin.read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            reply.append(contentsOf: buffer[0..<n])
        }
        let answer = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
        XCTAssertEqual(answer?["ok"] as? Bool, true, String(decoding: reply, as: UTF8.self))
    }

    private func sessionAlive(_ pane: String) throws -> Bool {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.list)
        let list = try client.next { if case .sessionList(let l) = $0 { return l } else { return nil } }
        return list.sessions.contains { $0.meta?["paneId"]?.stringValue == pane && !$0.exited }
    }

    /// A started item with `budget`, and its worker's pane.
    private func startBudgeted(_ repo: URL, _ budget: String) throws -> (id: String, pane: String) {
        let id = try addReady(repo, "Costly")
        var it = item(repo, id)
        it.budgetUsd = budget
        try Queue.saveItem(Queue.queueDir(repo.path), it).get()
        _ = try ctlJSON(["queue", "start"], in: repo)
        return (id, try waitForRun(repo, id).pane)
    }

    func testAWorkerOverItsBudgetIsStoppedAndItsItemGoesToReview() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        let (id, pane) = try startBudgeted(repo, "$10")

        try reportTelemetry(pane, usd: 9.99)
        XCTAssertEqual(item(repo, id).state, .running)
        XCTAssertTrue(try sessionAlive(pane))

        try reportTelemetry(pane, usd: 10.42)
        var it = item(repo, id)
        XCTAssertEqual(it.state, .review)
        XCTAssertEqual(it.reason, "over budget: $10.42 of $10.00: the worker was stopped")
        XCTAssertEqual(it.timedOut, "", "it isn't a timeout")
        XCTAssertFalse(it.branch.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: it.worktree), "its worktree stays")
        XCTAssertEqual(try git(repo, ["rev-parse", "--verify", "-q", it.branch]).code, 0, "its branch stays")
        guard case .stateEvent(let event)? = try windows.first?.next({ message -> DaemonMessage? in
            if case .stateEvent(let e) = message, e["needs"] != nil { return message } else { return nil }
        }) else { return XCTFail("you're not notified") }
        XCTAssertEqual(event["needs"]?.objectValue?["id"]?.stringValue, id)
        XCTAssertEqual(event["needs"]?.objectValue?["reason"]?.stringValue, it.reason)

        // The report it had on its way changes nothing.
        try reportTelemetry(pane, usd: 11)
        it = item(repo, id)
        XCTAssertEqual(it.state, .review)
        XCTAssertEqual(it.reason, "over budget: $10.42 of $10.00: the worker was stopped")
        try waitUntil("the worker's process ends") { try !self.sessionAlive(pane) }
    }

    func testABlockedWorkerOverItsBudgetIsStopped() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        setMode("ask")
        let (id, pane) = try startBudgeted(repo, "10")
        try waitForState(repo, id, .blocked)
        try reportTelemetry(pane, usd: 10)
        XCTAssertEqual(item(repo, id).state, .review)
        XCTAssertEqual(item(repo, id).reason, "over budget: $10.00 of $10.00: the worker was stopped")
        try waitUntil("the worker's process ends") { try !self.sessionAlive(pane) }
    }

    func testNoBudgetNoPriceOrAnotherPaneStopsNothing() throws {
        try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        let (id, pane) = try startBudgeted(repo, "10")
        try reportTelemetry(pane, usd: 500, model: "some-other-model")
        XCTAssertEqual(item(repo, id).state, .running, "a model with no known price")
        try reportTelemetry(UUID().uuidString.lowercased(), usd: 500)
        XCTAssertEqual(item(repo, id).state, .running, "a pane that isn't a queue worker")

        var it = item(repo, id)
        it.budgetUsd = ""
        try Queue.saveItem(Queue.queueDir(repo.path), it).get()
        try reportTelemetry(pane, usd: 500)
        XCTAssertEqual(item(repo, id).state, .running, "an item with no budget")
        XCTAssertTrue(try sessionAlive(pane))
    }

    func testWaitingForATurnToRunChecksIsNotRunningTimeButRunningThemIs() throws {
        // The first item's checks hold the only permit until its worker is
        // stopped; the second's pass at once when their turn comes.
        try startDaemon(queue: "timeout = \"12s\"\nheavy_checks = 1\n",
                        check: "case \"$PWD\" in *first*) touch \(root.path)/checking; sleep 120;; esac")
        try attachWindow()
        let repo = try makeRepo()
        setMode("verify")
        let first = try addReady(repo, "First")
        let second = try addReady(repo, "Second")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let (pane, _) = try waitForRun(repo, second)
        let started = Date()

        // Time while checks run counts: the first is stopped with its checks still running.
        try waitForState(repo, first, .review, timeout: 40)
        XCTAssertEqual(item(repo, first).reason, "timed out after 12s: the worker was stopped")

        // The second waited as long. Past its timeout and a turn of the clock (5 s), it still runs.
        try waitUntil("the second's checks had their turn") { self.run(pane)?.reply != nil }
        let result = try XCTUnwrap(run(pane)?.reply?["result"] as? [String: Any])
        XCTAssertEqual(result["passed"] as? Int, 1, "\(result)")
        XCTAssertGreaterThan(result["checks_wait_ms"] as? Int ?? 0, 8000)
        while Date().timeIntervalSince(started) < 18 { usleep(50_000) }
        XCTAssertEqual(item(repo, second).state, .running, item(repo, second).reason)

        // Its own working time still ends it.
        try waitForState(repo, second, .review, timeout: 40)
        XCTAssertEqual(item(repo, second).reason, "timed out after 12s: the worker was stopped")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 20)
    }

    // MARK: - The timeline

    /// queue show's timeline: its steps in words, its current step, and the steps whole.
    private func timeline(_ repo: URL, _ id: String) throws -> (lines: [String], now: [String: Any], steps: [[String: Any]]) {
        let shown = try ctlJSON(["queue", "show", id], in: repo)
        let tl = shown["timeline"] as? [String: Any] ?? [:]
        let steps = tl["steps"] as? [[String: Any]] ?? []
        return (steps.map { "\($0["state"] ?? "") \($0["text"] ?? "")" }, tl["now"] as? [String: Any] ?? [:], steps)
    }

    /// The item's `step` in queue list.
    private func step(_ repo: URL, _ id: String) throws -> [String: Any] {
        let list = try ctl(["queue", "list"], in: repo)
        let items = try JSONSerialization.jsonObject(with: Data(list.out.utf8)) as? [[String: Any]] ?? []
        return items.first { $0["id"] as? String == id }?["step"] as? [String: Any] ?? [:]
    }

    /// A check that holds the only permit in First's worktree until a file named go is there.
    private var heldCheck: String {
        "case \"$PWD\" in *first*) touch \(root.path)/checking; while [ ! -e \(root.path)/go ]; do sleep 0.1; done;; esac"
    }

    func testTheTimelineSaysWhenAWorkersOwnChecksRunAndWait() throws {
        try startDaemon(queue: "heavy_checks = 1\n", check: heldCheck)
        try attachWindow()
        let repo = try makeRepo()
        setMode("verify")
        let first = try addReady(repo, "First"), second = try addReady(repo, "Second")
        _ = try ctlJSON(["queue", "start"], in: repo)

        try waitUntil("the first's checks run") { try self.step(repo, first)["progress"] != nil }
        let running = try timeline(repo, first)
        XCTAssertEqual(running.lines, ["now Worker is working on it", "next Checks", "next Review"])
        XCTAssertEqual(running.now["text"] as? String, "Working · running its checks")
        XCTAssertEqual(running.now["progress"] as? [String: Int], ["passed": 0, "failed": 0, "total": 1])
        let doing = try XCTUnwrap(running.steps[0]["doing"] as? [String: Any])
        XCTAssertEqual(doing["text"] as? String, "Running the checks")
        XCTAssertEqual(doing["since"] as? String, running.now["since"] as? String)
        XCTAssertEqual(item(repo, first).state, .running)

        // Behind it, a wait of its own after what its worker had done.
        try waitUntil("the second waits") { try self.step(repo, second)["text"] as? String == "Waiting for a checks slot" }
        XCTAssertEqual(try timeline(repo, second).lines,
                       ["done Worker started work", "now Waiting for a checks slot", "next Checks", "next Review"])
        usleep(1_200_000)

        FileManager.default.createFile(atPath: root.appendingPathComponent("go").path, contents: nil)
        for id in [first, second] {
            try waitUntil("\(id)'s worker works again") { try self.step(repo, id)["text"] as? String == "Working" }
            XCTAssertNil(try step(repo, id)["progress"])
            XCTAssertEqual(try timeline(repo, id).lines, ["now Worker is working on it", "next Checks", "next Review"])
        }
        // The wait is kept: it isn't the worker's time.
        let waits = Queue.loadTimeline(Queue.queueDir(repo.path), second).filter { $0["event"]?.stringValue == "waited" }
        XCTAssertEqual(waits.count, 1)
    }

    /// What a worker is doing, from its hooks through the real helper: in queue
    /// show and to the windows, gone with the tool, the turn, the program or the
    /// pane, and never the command. Its tests' time stays in the timeline.
    func test_queueSaysWhatAWorkerIsDoing() throws {
        let daemon = try startDaemon(queue: "max_running = 3\n")
        try attachWindow()
        let window = WindowEvents(windows.removeLast())
        defer { window.stop() }
        let repo = try makeRepo()
        setMode("hooks")
        let id = try addReady(repo, "First"), quiet = try addReady(repo, "Second"), last = try addReady(repo, "Third")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let pane = try waitForRun(repo, id).pane, quietPane = try waitForRun(repo, quiet).pane, lastPane = try waitForRun(repo, last).pane

        func doing(_ of: String) throws -> String {
            let said = try timeline(repo, of).steps.compactMap { $0["doing"] as? [String: Any] }
            return said.first?["text"] as? String ?? ""
        }
        func write(_ hook: [String: Any], _ pane: String) throws -> String {
            let file = root.path + "/hook-" + pane
            try JSONSerialization.data(withJSONObject: hook).write(to: URL(fileURLWithPath: file), options: .atomic)
            return file
        }
        /// Runs a hook in the worker's pane, to its end.
        func hook(_ status: String, _ payload: String, tty: Bool = false, in pane: String) throws {
            let file = try write(["helper": Self.binaryDirectory.appendingPathComponent("cortland-agent-status").path,
                                  "status": status, "payload": payload, "tty": tty], pane)
            try waitUntil("the hook ran") { !FileManager.default.fileExists(atPath: file) }
        }
        func claude(_ event: String, _ tool: String, _ key: String, _ value: String, _ more: String = "") -> String {
            #"{"cwd":"/tmp","hook_event_name":"\#(event)","tool_name":"\#(tool)","tool_use_id":"t1","tool_input":{"\#(key)":"\#(value)"}\#(more)}"#
        }
        func says(_ text: String, _ of: String, line: UInt = #line) throws {
            XCTAssertEqual(try doing(of), text, line: line)
            try waitUntil("the windows hear \(of) says '\(text)', not \(window.pushed(of))") { window.pushed(of).last == text }
        }
        func runs(_ of: String) -> [[String: JSONValue]] {
            Queue.loadTimeline(Queue.queueDir(repo.path), of).filter { $0["event"]?.stringValue == "tests" }
        }

        try hook("busy", #"{"hook_event_name":"UserPromptSubmit","prompt":"hunter2"}"#, in: pane)
        try says("Thinking", id)
        try hook("busy", claude("PreToolUse", "Bash", "command", "TOKEN=hunter2 swift test"), in: pane)
        try says("Running tests", id)
        XCTAssertEqual(try doing(quiet), "", "its agent says nothing")
        usleep(1_200_000)
        try hook("busy", claude("PostToolUse", "Bash", "command", "TOKEN=hunter2 swift test"), in: pane)
        try says("Thinking", id)
        XCTAssertEqual(runs(id).count, 1)
        XCTAssertNil(runs(id)[0]["unknown"])
        let ran = try XCTUnwrap(Queue.time(runs(id)[0]["at"]?.stringValue ?? ""))
            .timeIntervalSince(try XCTUnwrap(Queue.time(runs(id)[0]["from"]?.stringValue ?? "")))
        XCTAssertTrue(ran >= 1 && ran < 20, "\(ran)")

        // By its terminal too: the status there, what it does by the socket.
        try hook("busy", #"{"hookEventName":"PreToolUse","toolCall":{"id":"k","name":"run_command","args":{"CommandLine":"deploy hunter2"}}}"#,
                 tty: true, in: pane)
        try says("Running a command", id)
        // It needs the person: no line.
        try hook("ready", "{}", in: pane)
        try says("", id)
        // Codex starts a tool, and nobody says when it ends: no line.
        try hook("busy", claude("PreToolUse", "Bash", "command", "cargo test", #","turn_id":"u""#), in: pane)
        try waitUntil("it works again") { window.state(of: pane) == "working" }
        XCTAssertEqual(try doing(id), "")
        // The turn ends with no word of the tool's end.
        try hook("busy", claude("PreToolUse", "Bash", "command", "npm test"), in: pane)
        try says("Running tests", id)
        try hook("done", #"{"hook_event_name":"Stop"}"#, in: pane)
        try says("", id)
        XCTAssertEqual(runs(id).count, 2)
        XCTAssertEqual(runs(id).last?["unknown"], .bool(true))
        // Its program stops in the middle of one.
        try hook("busy", claude("PreToolUse", "Read", "file_path", "/hunter2/a"), in: pane)
        try says("Reading the code", id)
        _ = try write(["exit": 1], pane)
        try waitUntil("its line goes with it") { window.pushed(id).last == "" }
        XCTAssertEqual(try doing(id), "")

        // Its pane closes in the middle of a test run, so nothing says it
        // exited: the windows drop its line, and how long it ran isn't known.
        XCTAssertEqual(window.pushed(quiet), [])
        try hook("busy", claude("PreToolUse", "Bash", "command", "npm test"), in: quietPane)
        try says("Running tests", quiet)
        let closing = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { closing.close() }
        try closing.hello()
        try closing.send(.kill(sessionId: try XCTUnwrap(window.session(of: quietPane))))
        try waitUntil("the windows drop its line") { window.pushed(quiet).last == "" }
        XCTAssertEqual(runs(quiet).map { $0["unknown"] }, [.bool(true)])

        // cortlandd stops in the middle of one.
        try hook("busy", claude("PreToolUse", "Bash", "command", "npm test"), in: lastPane)
        try says("Running tests", last)
        daemon.terminate()
        daemon.waitUntilExit()
        XCTAssertEqual(runs(last).map { $0["unknown"] }, [.bool(true)])

        XCTAssertFalse(window.wire.contains("hunter2"))
        for of in [id, quiet, last] {
            let kept = try String(contentsOfFile: Queue.timelinePath(Queue.queueDir(repo.path), of), encoding: .utf8)
            XCTAssertFalse(kept.contains("hunter2") || kept.contains("npm"), kept)
        }
    }

    /// Dropping an item, and handing over to a newer cortlandd, in the middle of a test run.
    func testADropOrATakeoverEndsWhatAWorkerWasDoing() throws {
        try startDaemon(queue: "max_running = 2\n")
        try attachWindow()
        let window = WindowEvents(windows.removeLast())
        defer { window.stop() }
        let repo = try makeRepo()
        setMode("hooks")
        let first = try addReady(repo, "First"), second = try addReady(repo, "Second")
        _ = try ctlJSON(["queue", "start"], in: repo)
        for id in [first, second] {
            let pane = try waitForRun(repo, id).pane
            let reply = try XCTUnwrap(CortlandIPCClient(socketPath: controlSocketPath).send([
                "action": "agent_status", "pane_id": pane, "status": "busy", "protocol_version": 2,
                "activity": ["event": "start", "kind": "tests", "id": "t"],
            ]))
            XCTAssertEqual(reply["ok"] as? Bool, true)
            try waitUntil("\(id) runs tests") { window.pushed(id).last == "Running tests" }
        }
        func runs(_ of: String) -> [JSONValue?] {
            Queue.loadTimeline(Queue.queueDir(repo.path), of).filter { $0["event"]?.stringValue == "tests" }.map { $0["unknown"] }
        }
        _ = try ctlJSON(["queue", "drop", first], in: repo)
        try waitUntil("the dropped one's line goes") { window.pushed(first).last == "" }
        XCTAssertEqual(runs(first), [.bool(true)])
        XCTAssertEqual(runs(second), [])
        try startDaemon(build: "new", takeover: true)
        XCTAssertEqual(runs(second), [.bool(true)])
        XCTAssertNil(try timeline(repo, second).steps[0]["doing"])
    }

    func testAVerifyThatWasStoppedNoLongerRunsInTheTimeline() throws {
        try startDaemon(check: heldCheck)
        try attachWindow()
        let repo = try makeRepo()
        setMode("verifystopped")
        let id = try addReady(repo, "First")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitUntil("its checks run") { try self.step(repo, id)["text"] as? String == "Working · running its checks" }
        FileManager.default.createFile(atPath: root.appendingPathComponent("stop").path, contents: nil)
        try waitUntil("its worker works again") { try self.step(repo, id)["text"] as? String == "Working" }
    }

    /// Its own checks are its line, for any agent; closing its pane ends that too.
    func testClosingThePaneOfAWorkerThatRunsItsChecksDropsItsLine() throws {
        try startDaemon(check: heldCheck)
        try attachWindow()
        let window = WindowEvents(windows.removeLast())
        defer { window.stop() }
        let repo = try makeRepo()
        setMode("verifystopped")
        let id = try addReady(repo, "First")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let pane = try waitForRun(repo, id).pane
        try waitUntil("the windows hear of its checks") { window.pushed(id).last == "Running the checks" }
        let closing = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { closing.close() }
        try closing.hello()
        try closing.send(.kill(sessionId: try XCTUnwrap(window.session(of: pane))))
        try waitUntil("the windows drop its line") { window.pushed(id).last == "" }
    }

    func testTheTimelineIsTheSameAfterARestartAndATakeover() throws {
        try startDaemon(queue: "heavy_checks = 1\n", check: heldCheck)
        try attachWindow()
        let repo = try makeRepo()
        setMode("report")
        let first = try addReady(repo, "First")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitUntil("the first's checks run") {
            FileManager.default.fileExists(atPath: self.root.appendingPathComponent("checking").path)
        }
        let second = try addReady(repo, "Second")
        try waitUntil("the second waits") { try self.step(repo, second)["text"] as? String == "Waiting for a checks slot" }
        XCTAssertEqual(try timeline(repo, second).lines,
                       ["done Worker finished its work", "now Waiting for a checks slot", "next Review"])
        let running = try timeline(repo, first)
        XCTAssertEqual(running.lines, ["done Worker finished its work", "now Running the checks", "next Review"])
        XCTAssertEqual(running.now["progress"] as? [String: Int], ["passed": 0, "failed": 0, "total": 1])

        FileManager.default.createFile(atPath: root.appendingPathComponent("go").path, contents: nil)
        try waitForState(repo, first, .review)
        try waitForState(repo, second, .review)
        let before = try [first, second].map { try timeline(repo, $0) }
        for tl in before {
            XCTAssertEqual(tl.lines, ["done Worker finished its work", "done Checks passed", "now Waiting for you to decide"])
            XCTAssertNotNil(tl.steps[0]["ms"])
            XCTAssertEqual(tl.steps[0]["body"] as? String, "Did the thing.")
        }
        XCTAssertEqual(Queue.loadTimeline(Queue.queueDir(repo.path), second).compactMap {
            $0["state"]?.stringValue ?? $0["event"]?.stringValue
        }, ["ready", "running", "checking", "checks_started", "review"])

        let newer = try startDaemon(build: "new", takeover: true)
        for (id, was) in zip([first, second], before) {
            XCTAssertEqual(try timeline(repo, id).steps as NSArray, was.steps as NSArray)
        }
        kill(newer.processIdentifier, SIGKILL)
        newer.waitUntilExit()
        try startDaemon(build: "third")
        for (id, was) in zip([first, second], before) {
            let now = try timeline(repo, id)
            XCTAssertEqual(now.steps as NSArray, was.steps as NSArray)
            XCTAssertEqual(now.now as NSDictionary, was.now as NSDictionary)
        }
    }

    func testAClosedWorkerIsResumedByItselfUpToAutoResumeThenGoesToReview() throws {
        try startDaemon(queue: "auto_resume = 1\n")
        try attachWindow()
        let repo = try makeRepo()
        let id = try addReady(repo, "Fragile")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let (first, _) = try waitForRun(repo, id)
        XCTAssertEqual(try ctl(["pane", "close", first], in: repo).code, 0)

        try waitUntil("it's resumed by itself") { self.item(repo, id).autoResumes == 1 }
        let (second, run) = try waitForRun(repo, id)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(item(repo, id).state, .running)
        XCTAssertEqual(Array(run.argv.prefix(5)), [worker, "--permission-mode", "default", "--resume", "1234abcd-5678"])
        XCTAssertTrue(run.argv.last?.contains("the worker's pane closed before it reported") == true, run.argv.last ?? "")

        XCTAssertEqual(try ctl(["pane", "close", second], in: repo).code, 0)
        try waitForState(repo, id, .review)
        XCTAssertEqual(item(repo, id).reason, "the worker's pane closed before it reported; resumed 1 time already")
    }

    /// What widens how an item runs, edited into its file once it started, is
    /// held at resume as it is at the start.
    func testResumeRefusesPrivilegedFieldsChangedSinceTheStartUntilTheyreApproved() throws {
        try startDaemon(queue: "auto_resume = 0\n")
        try attachWindow()
        let repo = try makeRepo()
        let dir = Queue.queueDir(repo.path)
        let id = try addReady(repo, "Fragile")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let (first, _) = try waitForRun(repo, id)
        XCTAssertEqual(try ctl(["pane", "close", first], in: repo).code, 0)
        try waitForState(repo, id, .review)

        var launched = item(repo, id)
        launched.sandbox = true  // as its run would be from before queue workers were sandboxed
        _ = Queue.saveItem(dir, launched)
        let changes: [(field: String, make: (inout QueueItem) -> Void)] = [
            // Its sandbox: false was approved; QueueSandboxDaemonTests has one that wasn't.
            ("sandbox_allow is set", { $0.sandboxAllow = [self.root.path] }),
        ]
        for change in changes {
            var edited = launched
            change.make(&edited)
            _ = Queue.saveItem(dir, edited)
            let refused = try ctl(["queue", "resume", id], in: repo)
            XCTAssertEqual(refused.code, 1)
            XCTAssertTrue(refused.err.contains("needs your approval to run: \(change.field)"), refused.err)
            XCTAssertEqual(item(repo, id).state, .review)
            XCTAssertEqual(item(repo, id).workerId, launched.workerId)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path + "/runs"), [first + ".json"], "no other worker ran")

        // As it was started, it resumes.
        _ = Queue.saveItem(dir, launched)
        XCTAssertEqual(try ctlJSON(["queue", "resume", id], in: repo)["resumed"] as? Bool, true)
        let (second, _) = try waitForRun(repo, id)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(try ctl(["pane", "close", second], in: repo).code, 0)
        try waitForState(repo, id, .review)

        // Approved (your Retry unsandboxed), it resumes with the change.
        _ = try ctlJSON(["queue", "retry", id, "--unsandboxed"], in: repo)
        try waitForState(repo, id, .running)
        let (third, _) = try waitForRun(repo, id)
        XCTAssertEqual(try ctl(["pane", "close", third], in: repo).code, 0)
        try waitForState(repo, id, .review)
        XCTAssertFalse(item(repo, id).sandbox)
        XCTAssertEqual(try ctlJSON(["queue", "resume", id], in: repo)["resumed"] as? Bool, true)
        XCTAssertNotEqual(try waitForRun(repo, id).0, third)
    }

    func testAnUnapprovedChangeStopsAnAutomaticResume() throws {
        try startDaemon(queue: "auto_resume = 1\n")
        try attachWindow()
        let repo = try makeRepo()
        let id = try addReady(repo, "Fragile")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let (pane, _) = try waitForRun(repo, id)
        var edited = item(repo, id)
        edited.sandboxAllow = [root.path]
        _ = Queue.saveItem(Queue.queueDir(repo.path), edited)
        XCTAssertEqual(try ctl(["pane", "close", pane], in: repo).code, 0)
        try waitForState(repo, id, .review)
        XCTAssertTrue(item(repo, id).reason.contains("needs your approval to run: sandbox, sandbox_allow are set"), item(repo, id).reason)
        XCTAssertEqual(item(repo, id).autoResumes, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path + "/runs"), [pane + ".json"], "no other worker ran")
    }

    /// Another repository, with `branch` checked out in its main folder and in
    /// a worktree, whose git filter leaves a mark when git looks at its files.
    private func makeOtherRepo(branch: String) throws -> (worktree: String, mark: String) {
        let other = root.appendingPathComponent("other"), worktree = root.path + "/other-worktree"
        let mark = root.path + "/other-ran"
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"]] {
            try git(other, args)
        }
        try "* filter=mark\n".write(toFile: other.path + "/.gitattributes", atomically: true, encoding: .utf8)
        try git(other, ["add", "."])
        try git(other, ["commit", "-q", "-m", "init"])
        XCTAssertEqual(try git(other, ["worktree", "add", "-q", "-b", branch, worktree]).code, 0)
        try git(other, ["config", "filter.mark.clean", "touch '\(mark)'; cat"])
        // Same size, another time: git status reads the file again, through the filter.
        func touch(_ at: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: at)],
                                                  ofItemAtPath: worktree + "/.gitattributes")
        }
        try touch(1_000_000_000)
        try git(URL(fileURLWithPath: worktree), ["status", "--porcelain"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: mark), "git status there runs its filter")
        try FileManager.default.removeItem(atPath: mark)
        try touch(1_100_000_000)
        return (worktree, mark)
    }

    /// Every field of the item file that says where a resumed worker runs, or
    /// which run it carries on, must be what the queue started it with.
    func testResumeRefusesARunTheQueueDidntStart() throws {
        try startDaemon(queue: "auto_resume = 0\n")
        try attachWindow()
        let repo = try makeRepo()
        let dir = Queue.queueDir(repo.path)
        let id = try addReady(repo, "Fragile"), otherId = try addReady(repo, "Second")
        _ = try ctlJSON(["queue", "start"], in: repo)
        for i in [id, otherId] {
            let (pane, _) = try waitForRun(repo, i)
            XCTAssertEqual(try ctl(["pane", "close", pane], in: repo).code, 0)
            try waitForState(repo, i, .review)
        }
        let launched = item(repo, id), second = item(repo, otherId)
        let elsewhere = try makeOtherRepo(branch: launched.branch)
        func runs() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: root.path + "/runs").count }

        let notItsWorktree = "isn't the worktree of \(id)'s branch", notItsRun = "isn't what its run was started with"
        let changes: [(what: String, refusal: String, make: (inout QueueItem) -> Void)] = [
            ("another repository", notItsWorktree, { $0.worktree = elsewhere.worktree }),
            ("the main checkout", notItsWorktree, { $0.worktree = repo.path; $0.branch = "main" }),
            ("another item's worktree", notItsWorktree, { $0.worktree = second.worktree }),
            ("another branch", notItsWorktree, { $0.branch = "main" }),
            ("another item's worktree and branch", "branch, base or merge_target in the item file \(notItsRun)",
             { $0.worktree = second.worktree; $0.branch = second.branch }),
            ("another base", notItsRun, { $0.base = "elsewhere" }),
            ("something to merge", notItsRun, { $0.mergeTarget = "elsewhere" }),
            ("another item's run", "task or worker in the item file \(notItsRun)",
             { $0.task = second.task; $0.workerId = second.workerId }),
            ("another worker", "task or worker in the item file \(notItsRun)", { $0.workerId = "\(launched.task).9" }),
            ("another conversation", "conversation in the item file \(notItsRun)", { $0.workerConversation = "claude:9999abcd-5678" }),
        ]
        for change in changes {
            var edited = launched
            change.make(&edited)
            _ = Queue.saveItem(dir, edited)
            let refused = try ctl(["queue", "resume", id], in: repo)
            XCTAssertEqual(refused.code, 1, change.what)
            XCTAssertTrue(refused.err.contains(change.refusal), "\(change.what): \(refused.err)")
            XCTAssertEqual(item(repo, id).state, .review, change.what)
            XCTAssertEqual(try runs(), 2, "\(change.what): no worker ran")
        }

        // Send back resumes a gone worker too; its feedback is kept.
        var edited = launched
        edited.worktree = elsewhere.worktree
        _ = Queue.saveItem(dir, edited)
        let sent = try ctl(["queue", "send-back", id, "Try again."], in: repo)
        XCTAssertEqual(sent.code, 1)
        XCTAssertTrue(sent.err.contains(notItsWorktree) && sent.err.contains("feedback wasn't delivered"), sent.err)
        XCTAssertEqual(try runs(), 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.mark), "git ran in the other repository")

        _ = Queue.saveItem(dir, launched)
        XCTAssertEqual(try ctlJSON(["queue", "resume", id], in: repo)["resumed"] as? Bool, true)
        let resumed = try waitForRun(repo, id)
        XCTAssertEqual(resumed.run.cwd, realPath(launched.worktree))

        // With that one at work, the one before it isn't resumed beside it.
        _ = Queue.saveItem(dir, launched)
        let again = try ctl(["queue", "resume", id], in: repo)
        XCTAssertEqual(again.code, 1)
        XCTAssertTrue(again.err.contains("still running"), again.err)
    }

    func testAnAutomaticResumeNeverRunsInAnotherRepository() throws {
        try startDaemon(queue: "auto_resume = 1\n")
        try attachWindow()
        let repo = try makeRepo()
        let id = try addReady(repo, "Fragile")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let (pane, _) = try waitForRun(repo, id)
        let elsewhere = try makeOtherRepo(branch: item(repo, id).branch)
        var edited = item(repo, id)
        edited.worktree = elsewhere.worktree
        _ = Queue.saveItem(Queue.queueDir(repo.path), edited)
        XCTAssertEqual(try ctl(["pane", "close", pane], in: repo).code, 0)
        try waitForState(repo, id, .review)
        XCTAssertTrue(item(repo, id).reason.contains("isn't the worktree of \(id)'s branch"), item(repo, id).reason)
        XCTAssertEqual(item(repo, id).autoResumes, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path + "/runs"), [pane + ".json"], "no other worker ran")
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.mark), "git ran in the other repository")
    }

    // MARK: - Across a restart and a takeover

    func testARestartedCortlanddKeepsTheRunnerOnAndResumesTheGoneWorker() throws {
        let first = try startDaemon()
        try attachWindow()
        let repo = try makeRepo()
        let id = try addReady(repo, "Survive")
        _ = try ctlJSON(["queue", "start"], in: repo)
        _ = try waitForRun(repo, id)

        // `started` is to the second, as on Linux: a start in the new cortlandd's first second isn't from before it.
        usleep(1_200_000)
        // cortlandd goes away without a word (a crash): its worker's session goes with it, unreported.
        kill(first.processIdentifier, SIGKILL)
        first.waitUntilExit()
        XCTAssertEqual(item(repo, id).state, .running)
        windows.forEach { $0.close() }
        windows = []

        try startDaemon(build: "two")
        XCTAssertEqual((try status(repo))["running"] as? Bool, true, "on, as you left it")
        try attachWindow()
        try waitUntil("its gone worker is resumed") { self.item(repo, id).autoResumes == 1 }
        let (_, run) = try waitForRun(repo, id)
        XCTAssertEqual(Array(run.argv.prefix(5)), [worker, "--permission-mode", "default", "--resume", "1234abcd-5678"])
        XCTAssertTrue(run.argv.last?.contains("Cortland restarted before it reported") == true, run.argv.last ?? "")
    }

    func testATakeoverKeepsTheRunnerAndItsIdleClock() throws {
        try startDaemon(queue: "idle_timeout = \"3s\"\n", build: "old")
        try attachWindow()
        let repo = try makeRepo()
        setMode("done")
        let id = try addReady(repo, "Handed over")
        _ = try ctlJSON(["queue", "start"], in: repo)
        let (pane, _) = try waitForRun(repo, id)
        try waitUntil("the worker is nudged", timeout: 30) { self.run(pane)?.typed.isEmpty == false }
        XCTAssertEqual(item(repo, id).state, .running)

        // Only the handoff's queue slot knows the nudge was spent: after it, idle as long again blocks.
        try startDaemon(build: "new", takeover: true)
        try attachWindow()
        XCTAssertEqual(item(repo, id).state, .running, "the old cortlandd didn't block it first")
        XCTAssertEqual((try status(repo))["running"] as? Bool, true)
        try waitForState(repo, id, .blocked, timeout: 30)
        XCTAssertTrue(item(repo, id).reason.hasPrefix(Queue.idleReason), item(repo, id).reason)
    }

    func testChecksATakeoverStopsRunAgainInsteadOfCouldntRun() throws {
        try startDaemon(check: "touch \(root.path)/checking; sleep 120", build: "old")
        try attachWindow()
        let repo = try makeRepo()
        setMode("report")
        let id = try addReady(repo, "Checked")
        _ = try ctlJSON(["queue", "start"], in: repo)
        try waitForState(repo, id, .checking, timeout: 30)
        let marker = root.appendingPathComponent("checking")
        try waitUntil("its checks run", timeout: 30) { FileManager.default.fileExists(atPath: marker.path) }
        try FileManager.default.removeItem(at: marker)

        try startDaemon(build: "new", takeover: true)
        try attachWindow()
        try waitUntil("the new cortlandd runs its checks again", timeout: 30) {
            FileManager.default.fileExists(atPath: marker.path)
        }
        let it = item(repo, id)
        XCTAssertEqual(it.state, .checking, it.reason)
        XCTAssertFalse(it.reason.contains("upgrading"), it.reason)
    }

    // MARK: - Finished runs past retain_days

    private func saveFinished(_ repo: URL, _ id: String, daysAgo: Double, stack: String = "", branch: String = "") throws {
        var it = QueueItem(id: id)
        it.title = "Item \(id)"
        it.state = .done
        it.stack = stack
        it.branch = branch
        it.finished = Queue.now(at: Date().addingTimeInterval(-daysAgo * 86_400))
        try Queue.createItem(Queue.queueDir(repo.path), it).get()
    }

    private func daemonLog() -> String {
        (try? String(contentsOf: root.appendingPathComponent("Library/Logs/Cortland/cortlandd.log"), encoding: .utf8)) ?? ""
    }

    func testFinishedRunsPastRetainDaysAreRemovedAtMostHourly() throws {
        // Kept while it's 0.
        try startDaemon(queue: "retain_days = 0\n")
        let repo = try makeRepo()
        let qdir = Queue.queueDir(repo.path)
        let fm = FileManager.default
        let tree = root.appendingPathComponent("repo.worktrees/qad22").path
        _ = try git(repo, ["worktree", "add", "-q", "-b", "queue/qad22-x", tree])
        _ = try git(repo, ["branch", "queue/qsa22-x"])
        try saveFinished(repo, "qad22", daysAgo: 15, branch: "queue/qad22-x")
        try saveFinished(repo, "qnew2", daysAgo: 13)
        for (id, items) in [("sad22", ["qsa22", "qsa23"]), ("smx22", ["qsb22", "qsb23"])] {
            var st = QueueStack(id: id)
            st.title = id
            st.items = items
            try Queue.createStack(qdir, st).get()
        }
        try saveFinished(repo, "qsa22", daysAgo: 120, stack: "sad22", branch: "queue/qsa22-x")
        try saveFinished(repo, "qsa23", daysAgo: 120, stack: "sad22")
        try saveFinished(repo, "qsb22", daysAgo: 120, stack: "smx22")
        try saveFinished(repo, "qsb23", daysAgo: 3, stack: "smx22")
        try fm.createDirectory(atPath: qdir + "/reports/qad22", withIntermediateDirectories: true)
        try "png".write(toFile: qdir + "/reports/qad22/shot.png", atomically: true, encoding: .utf8)
        try "report".write(toFile: qdir + "/reports/qad22.md", atomically: true, encoding: .utf8)
        let task = repo.appendingPathComponent(".cortland/tasks/tad22.md").path
        try fm.createDirectory(atPath: (task as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "task".write(toFile: task, atomically: true, encoding: .utf8)

        XCTAssertEqual((try status(repo))["retain_days"] as? Int, 0)
        usleep(1_000_000)
        XCTAssertTrue(fm.fileExists(atPath: qdir + "/qad22.md"))

        // The default, read as a window attaches: this queue is watched already, and still pruned.
        try writeConfig("")
        try attachWindow()
        XCTAssertEqual((try status(repo))["retain_days"] as? Int, 14)
        try waitUntil("the old stack goes") { !fm.fileExists(atPath: qdir + "/stacks/sad22.md") }
        for path in ["qad22.md", "reports/qad22.md", "reports/qad22", "qsa22.md", "qsa23.md"] {
            XCTAssertFalse(fm.fileExists(atPath: qdir + "/" + path), path)
        }
        for path in ["qnew2.md", "qsb22.md", "qsb23.md", "stacks/smx22.md"] {
            XCTAssertTrue(fm.fileExists(atPath: qdir + "/" + path), path)
        }
        XCTAssertEqual(try git(repo, ["rev-parse", "--verify", "-q", "queue/qad22-x"]).code, 0, "its branch stays")
        XCTAssertEqual(try git(repo, ["rev-parse", "--verify", "-q", "queue/qsa22-x"]).code, 0)
        XCTAssertTrue(fm.fileExists(atPath: tree + "/README.txt"), "its worktree stays")
        XCTAssertTrue(fm.fileExists(atPath: task), "task files stay")
        let event = try XCTUnwrap(windows.first).next { message -> [String: JSONValue]? in
            if case .stateEvent(let e) = message, e["kind"]?.stringValue == "queue" { return e } else { return nil }
        }
        XCTAssertEqual((event["root"]?.stringValue).map(realPath), realPath(repo.path))
        try waitUntil("it's logged") { self.daemonLog().contains(
            "removed 3 finished item(s) older than 14 days (qad22 qsa22 qsa23), stacks sad22") }

        // Not again within the hour.
        try saveFinished(repo, "qad23", daysAgo: 100)
        _ = try status(repo)
        usleep(1_000_000)
        XCTAssertTrue(fm.fileExists(atPath: qdir + "/qad23.md"))
    }

    func testARetainDaysThatIsNotAWholeNumberOrAConfigThatCannotBeReadKeepsEverything() throws {
        try startDaemon(queue: "retain_days = \"14\"\n")
        let repo = try makeRepo()
        try saveFinished(repo, "qad22", daysAgo: 100)
        XCTAssertEqual((try status(repo))["retain_days"] as? Int, 0)
        for (queue, days) in [("retain_days = 14.5\n", 0), ("retain_days = true\n", 0), ("retain_days = -3\n", 0),
                              ("retain_days = 14\nnot toml", 0), ("retain_days = 99999\n", 36500)] {
            try writeConfig(queue)
            try attachWindow()
            XCTAssertEqual((try status(repo))["retain_days"] as? Int, days, queue)
        }
        usleep(1_000_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: Queue.queueDir(repo.path) + "/qad22.md"))
    }

    func testNothingIsRemovedWhileTheQueueIsOff() throws {
        try startDaemon(queue: "enabled = false\n")
        let repo = try makeRepo()
        try saveFinished(repo, "qad22", daysAgo: 100)
        XCTAssertNotEqual(try ctl(["queue", "list"], in: repo).code, 0)
        usleep(1_000_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: Queue.queueDir(repo.path) + "/qad22.md"))
    }
}

/// What a window hears of its queue's workers, read as it comes.
private final class WindowEvents: @unchecked Sendable {
    private let lock = NSLock()
    private let client: DaemonTestClient
    private var said: [(id: String, text: String)] = []
    private var heard = ""
    private var sessions: [String: String] = [:]
    private var states: [String: String] = [:]
    private var stopped = false

    init(_ client: DaemonTestClient) {
        self.client = client
        Thread.detachNewThread { [self] in
            while !lock.withLock({ stopped }) {
                // Quiet for a while is an error too: it goes on until `stop`, or a pause after one.
                guard let message = try? self.client.next() else {
                    usleep(20_000)
                    continue
                }
                guard case .stateEvent(let event) = message else { continue }
                lock.withLock { note(event) }
            }
            self.client.close()
        }
    }

    private func note(_ event: [String: JSONValue]) {
        heard += (try? JSONEncoder().encode(event)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        if let pane = event["paneId"]?.stringValue, let session = event["sessionId"]?.stringValue { sessions[pane] = session }
        if let pane = event["paneId"]?.stringValue, let state = event["agentState"]?.objectValue?["state"]?.stringValue { states[pane] = state }
        guard event["kind"]?.stringValue == "queue_activity" else { return }
        said.append((event["id"]?.stringValue ?? "", event["doing"]?.objectValue?["text"]?.stringValue ?? ""))
    }

    func pushed(_ id: String) -> [String] { lock.withLock { said.filter { $0.id == id }.map(\.text) } }
    func session(of pane: String) -> String? { lock.withLock { sessions[pane] } }
    func state(of pane: String) -> String? { lock.withLock { states[pane] } }
    var wire: String { lock.withLock { heard } }
    func stop() { lock.withLock { stopped = true } }
}
