import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest

/// A reviewer's send back past the automatic rounds, through the real
/// cortlandd: the item's lead gets it first (kind="verdict") and sends it
/// back, accepts it or escalates it, each once and with its key; and when it's
/// yours instead.
final class QueueLeadVerdictDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var repo: URL!
    private var processes: [Process] = []
    private var window: DaemonTestClient?
    private var seenNeeds: [[String: JSONValue]] = []
    private var leadSessions: [String: String] = [:]  // pane → session

    private static var binaryDirectory: URL {
        Bundle(for: QueueLeadVerdictDaemonTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-qverd-\(UUID().uuidString.prefix(8))")
        for sub in ["runs", "cmd", "bin", "leadbin", "config"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config/config.toml").path
        for path in ["bin/claude", "bin/reviewer", "leadbin/claude"].map({ root.appendingPathComponent($0).path }) {
            try Self.agentScript.write(toFile: path, atomically: true, encoding: .utf8)
            chmod(path, 0o755)
        }
        setVerdict("send_back")
        repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"],
                     ["commit", "-q", "--allow-empty", "-m", "init"]] { try git(repo, args) }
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
        window?.close()
        window = nil
        for p in processes where p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        processes = []
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(atPath: root.path + "/repo.worktrees")
    }

    /// The worker, the reviewer and the lead. Each records what is typed to it
    /// and its replies in runs/<pane>.json, and sends cortlandd the request
    /// cmd/<pane>.json holds. The reviewer gives the verdict in rmode, for the
    /// item in rid, once there's no file named hold; the lead takes each message as a turn.
    private static let agentScript = #"""
#!/usr/bin/python3
import json, os, signal, socket, sys, threading, time
root = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[0])))
me = os.path.basename(sys.argv[0])
lead = os.path.basename(os.path.dirname(os.path.abspath(sys.argv[0]))) == "leadbin"
pane = os.environ.get("CORTLAND_PANE_ID", "")
record = os.path.join(root, "runs", pane + ".json")
state = {"typed": [], "replies": []}
lock = threading.Lock()
def save():
    with lock:
        with open(record + ".tmp", "w") as f: json.dump(state, f)
        os.replace(record + ".tmp", record)
def ipc(obj):
    obj.setdefault("pane_id", pane)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(os.environ.get("CORTLAND_SOCKET_PATH", ""))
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
def status(st): ipc({"action": "agent_status", "status": st, "protocol_version": 2})
def typed():
    for line in sys.stdin:
        state["typed"].append(line.rstrip("\n"))
        save()
        if lead and "</cortland>" in line:
            status("busy")
            time.sleep(0.2)
            status("done")
status("done" if lead else "busy")
save()
threading.Thread(target=typed, daemon=True).start()
if me == "reviewer":
    time.sleep(0.3)
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    while os.path.exists(os.path.join(root, "hold")): time.sleep(0.05)
    rid = open(os.path.join(root, "rid")).read().strip()
    verdict = open(os.path.join(root, "rmode")).read().strip()
    n = len(os.listdir(os.path.join(root, "cmd", "rounds"))) + 1 if os.path.isdir(os.path.join(root, "cmd", "rounds")) else 1
    os.makedirs(os.path.join(root, "cmd", "rounds", str(n)))
    ipc({"action": "queue_verdict", "id": rid, "verdict": verdict, "text": "Finding %d: rename the flag." % n})
    sys.exit()
cmd = os.path.join(root, "cmd", pane + ".json")
while True:
    time.sleep(0.1)
    if not os.path.exists(cmd): continue
    c = json.load(open(cmd))
    os.remove(cmd)
    if c.get("action") == "exit": sys.exit()
    state["replies"].append(ipc(c))
    save()
"""#

    // MARK: - Helpers

    private func setVerdict(_ verdict: String) {
        try? verdict.write(to: root.appendingPathComponent("rmode"), atomically: true, encoding: .utf8)
    }

    /// One automatic round, so the lead has one send back of its own.
    private func startDaemon(review: String = "send_back", queue: String = "", workerArgs: String = "") throws {
        let bin = root.appendingPathComponent("bin").path
        try ("[approval]\nmode = \"ask\"\n[verify]\ncommands = [\"true\"]\n[queue]\nworker = \"\(bin)/claude\(workerArgs)\"\n"
            + "reviewer = \"\(bin)/reviewer\"\nreview = \"\(review)\"\nmax_review_rounds = 1\n" + queue)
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
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        window = client
        try client.hello()
        try client.send(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath,
                                                          headlessChecks: true)))
        _ = try client.next { if case .windowAttachAck = $0 { return true } else { return nil } }
    }

    /// The needs-you events the window has had so far: what notifies you.
    private func needsEvents() throws -> [[String: JSONValue]] {
        let client = try XCTUnwrap(window)
        try client.send(.list)
        _ = try client.next { message -> Bool? in
            if case .stateEvent(let e) = message, let n = e["needs"]?.objectValue { self.seenNeeds.append(n) }
            if case .sessionList = message { return true }
            return nil
        }
        return seenNeeds
    }

    private func openLead(conversation: String = "aaaa1111-2222-3333") throws -> String {
        let pane = UUID().uuidString.lowercased()
        let lead = root.appendingPathComponent("leadbin/claude").path
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.spawn(SpawnRequest(
            program: lead, args: ["--resume", conversation], cwd: root.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "TERM=xterm", "CORTLAND_PANE_ID=\(pane)",
                  "CORTLAND_SOCKET_PATH=\(controlSocketPath!)"],
            replaceEnv: true, cols: 200, rows: 50,
            meta: ["paneId": .string(pane), "tabId": .string("tab-1"), "tabTitle": .string("plan"),
                   "argv": .array([.string(lead), .string("--resume"), .string(conversation)])])))
        guard case .spawned(let spawned) = try client.next(), spawned.ok, let sid = spawned.sessionId else {
            throw DaemonTestError("the lead's pane didn't open")
        }
        leadSessions[pane] = sid
        try waitUntil("the lead is at its prompt") { self.run(pane) != nil }
        return pane
    }

    private func closeLead(_ pane: String) throws {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.kill(sessionId: leadSessions[pane]))
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(50_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    private func git(_ dir: URL, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
    }

    /// As you, from a shell that is no pane.
    @discardableResult
    private func ctl(_ args: [String]) throws -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortland-ctl")
        p.arguments = args
        p.currentDirectoryURL = repo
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

    private func ctlJSON(_ args: [String]) throws -> [String: JSONValue] {
        let r = try ctl(args)
        XCTAssertEqual(r.code, 0, "\(args): \(r.err)")
        return (try JSONDecoder().decode(JSONValue.self, from: Data(r.out.utf8))).objectValue ?? [:]
    }

    private func item(_ id: String) -> QueueItem {
        guard case .success(let it) = Queue.loadItem(Queue.queueDir(repo.path), id) else { return QueueItem(id: id) }
        return it
    }

    private func reviews(_ id: String) -> [[String: JSONValue]] {
        Queue.readReviews(Queue.queueDir(repo.path), id).compactMap(\.objectValue)
    }

    private func actions(_ id: String) -> [String] { reviews(id).map { $0["action"]?.stringValue ?? "" } }

    private func task(_ id: String) -> TaskBoard.Task? {
        let real = (repo.path as NSString).resolvingSymlinksInPath
        let file = TaskBoard.tasksDirectory(repositoryRoot: real, directory: real)
            .appendingPathComponent(item(id).task + ".md").path
        return TaskBoard.loadFullTask(fromFile: file, expectedID: item(id).task)
    }

    private func workerPane(_ id: String) -> String {
        let worker = item(id).workerId
        return task(id)?.workers.first { $0.id == worker }?.paneID?.uuidString.lowercased() ?? ""
    }

    private func run(_ pane: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: root.appendingPathComponent("runs/\(pane).json").path) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func typed(_ pane: String) -> String { (run(pane)?["typed"] as? [String] ?? []).joined(separator: "\n") }

    /// Has the agent in `pane` send a request, and gives cortlandd's answer.
    @discardableResult
    private func from(_ pane: String, _ request: [String: Any]) throws -> [String: Any] {
        func replies() -> [[String: Any]] { run(pane)?["replies"] as? [[String: Any]] ?? [] }
        let before = replies().count
        let file = root.appendingPathComponent("cmd/\(pane).json")
        try JSONSerialization.data(withJSONObject: request).write(to: file, options: .atomic)
        try waitUntil("\(pane) got its answer") { replies().count > before }
        return replies()[before]
    }

    private func error(_ reply: [String: Any]) -> String {
        XCTAssertEqual(reply["ok"] as? Bool, false, "\(reply)")
        return reply["error"] as? String ?? ""
    }

    /// The --for keys the lead was given, in order.
    private func keys(_ lead: String) -> [String] {
        let text = typed(lead)
        let regex = try? NSRegularExpression(pattern: #"queue escalate q\w+ --for (\S+)"#)
        return (regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [])
            .compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
    }

    /// The item as the panel shows it: its Needs you card, if it has one, and its status.
    private func panel(_ id: String) throws -> (card: [String: JSONValue]?, status: String) {
        let list = try JSONDecoder().decode(JSONValue.self, from: Data(try ctl(["queue", "list", "--json"]).out.utf8))
        let view = QueuePanel.view(items: list.arrayValue ?? list.objectValue?["items"]?.arrayValue ?? [], stacks: [], nowMs: 0)
        let card = (view["needs"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["id"]?.stringValue == id }
        let station = (view["loose"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["id"]?.stringValue == id }
        return (card, station?["status"]?.stringValue ?? "")
    }

    /// An item you add, led by `lead`, whose worker runs.
    private func startItem(lead: String) throws -> String {
        let spec = root.appendingPathComponent("spec.md")
        // Not sandboxed: the tests run in a sandbox, where no other can start (QueueSandboxDaemonTests has those).
        try "---\ntitle: Flag\nlead: \(lead)\ndone_when: It works.\nsandbox: false\n---\nAdd the flag.\n"
            .write(to: spec, atomically: true, encoding: .utf8)
        let id = try XCTUnwrap(try ctlJSON(["queue", "add", "--file", spec.path, "--ready"])["id"]?.stringValue)
        try id.write(to: root.appendingPathComponent("rid"), atomically: true, encoding: .utf8)
        _ = try ctlJSON(["queue", "start"])
        try waitUntil("\(id)'s worker runs") { self.run(self.workerPane(id)) != nil }
        return id
    }

    /// The worker reports; waits for the `count`th entry of the review history.
    private func report(_ id: String, _ count: Int) throws {
        try from(workerPane(id), ["action": "task_report", "text": "Report \(count): added it."])
        try waitUntil("\(id) has \(count) reviews (\(actions(id)))") { self.reviews(id).count >= count }
    }

    /// Through the automatic round to the verdict after it, which `lead` gets.
    private func toTheLead(_ lead: String) throws -> (id: String, key: String) {
        let id = try startItem(lead: lead)
        try report(id, 1)
        try waitUntil("\(id) runs again") { self.item(id).state == .running }
        try report(id, 2)
        XCTAssertEqual(actions(id), ["sent_back", "lead"])
        try waitUntil("the lead took the verdict") {
            self.typed(lead).contains("</cortland>") && !self.item(id).leadDelivered.isEmpty
        }
        return (id, try XCTUnwrap(keys(lead).last))
    }

    /// The verdict is yours: a review card, a notification, and nobody's lead has it.
    private func assertYours(_ id: String, note: String?, file: StaticString = #filePath, line: UInt = #line) throws {
        let it = item(id)
        XCTAssertEqual(it.state, .review, file: file, line: line)
        XCTAssertEqual(it.leadAsked, "", file: file, line: line)
        let shown = try panel(id)
        XCTAssertEqual(shown.card?["role"]?.stringValue, "review", file: file, line: line)
        XCTAssertEqual(shown.card?["lead_note"]?.stringValue, note, file: file, line: line)
        XCTAssertEqual(try needsEvents().last?["kind"]?.stringValue, "review", file: file, line: line)
    }

    // MARK: - The lead gets it

    func testTheVerdictPastTheAutomaticRoundsGoesToTheLeadWhoSendsItBackOnceThenItsYours() throws {
        try startDaemon()
        let lead = try openLead()
        let (id, key) = try toTheLead(lead)
        let text = typed(lead)
        let it = item(id)
        XCTAssertEqual(text.components(separatedBy: "kind=\"verdict\"").count, 2, "one message: \(text)")
        for part in ["queue=\"\(id)\"", "\"Flag\"", "This is review 2", "Finding 2: rename the flag.",
                     "Review 1, send it back (sent back to the worker): Finding 1: rename the flag.",
                     "Report 2: added it.", it.worktree, it.branch, "queue send-back \(id) --for \(key) ",
                     "queue accept \(id) --for \(key) ", "queue escalate \(id) --for \(key) "] {
            XCTAssertTrue(text.contains(part), "\(part) isn't in: \(text)")
        }
        XCTAssertFalse(it.worktree.isEmpty || it.branch.isEmpty)
        // Not yours: no card, no notification, and the item says who has it.
        XCTAssertEqual(it.state, .review)
        let shown = try panel(id)
        XCTAssertNil(shown.card)
        XCTAssertTrue(shown.status.hasPrefix("Waiting for the lead to decide · round 2"), shown.status)
        XCTAssertEqual(try needsEvents().count, 0)

        // Its feedback goes to the worker, and the item runs again.
        let sent = try from(lead, ["action": "queue_send_back", "id": id, "for": key, "text": "Only rename it."])
        XCTAssertEqual(sent["ok"] as? Bool, true, "\(sent)")
        XCTAssertEqual(item(id).state, .running)
        XCTAssertEqual(item(id).leadAsked, "")
        let worker = workerPane(id)
        try waitUntil("the worker has the feedback") { self.typed(worker).contains("Only rename it.") }
        XCTAssertTrue(typed(worker).contains("from=\"lead\""))
        XCTAssertEqual(reviews(id).last?["action"]?.stringValue, "lead_sent_back")
        XCTAssertEqual(reviews(id).last?["text"]?.stringValue, "Only rename it.")
        try waitUntil("the task's log has it") {
            self.task(id)?.log.contains { $0.from == "lead" && $0.kind == "feedback" && $0.text == "Only rename it." } ?? false
        }
        // Once.
        let again = try from(lead, ["action": "queue_send_back", "id": id, "for": key, "text": "And this."])
        XCTAssertEqual(error(again), "\(id)'s verdict is decided already (it's running)")

        // It has used its send backs: the next verdict is yours, with its last note.
        try report(id, 4)
        XCTAssertEqual(actions(id), ["sent_back", "lead", "lead_sent_back", "for_you"])
        XCTAssertEqual(keys(lead).count, 1)
        try assertYours(id, note: "The lead has sent it back once already. Its last note: Only rename it.")
    }

    func testTheTimelineTellsTwoRoundsAndTheLeadsDecision() throws {
        try startDaemon()
        let lead = try openLead()
        let (id, key) = try toTheLead(lead)
        func timeline() throws -> [String: JSONValue] {
            try ctlJSON(["queue", "show", id])["timeline"]?.objectValue ?? [:]
        }
        func lines(_ tl: [String: JSONValue]) -> [String] {
            (tl["steps"]?.arrayValue ?? []).compactMap(\.objectValue).map {
                "\($0["state"]?.stringValue ?? "") \($0["text"]?.stringValue ?? "")"
            }
        }
        let rounds = ["done Worker finished its work", "done Checks passed", "failed Reviewer sent it back",
                      "done Worker fixed it", "done Checks passed", "failed Reviewer sent it back"]
        let waiting = try timeline()
        XCTAssertEqual(lines(waiting), rounds + ["now Waiting for the lead to decide"])
        XCTAssertEqual(waiting["round"]?.intValue, 2)
        XCTAssertEqual(waiting["steps"]?.arrayValue?[2].objectValue?["reason"]?.stringValue, "Finding 1: rename the flag.")
        XCTAssertEqual(waiting["steps"]?.arrayValue?[5].objectValue?["reason"]?.stringValue, "Finding 2: rename the flag.")

        let sent = try from(lead, ["action": "queue_send_back", "id": id, "for": key, "text": "Only rename it. Leave the rest."])
        XCTAssertEqual(sent["ok"] as? Bool, true, "\(sent)")
        let back = try timeline()
        XCTAssertEqual(lines(back), rounds + ["failed The lead sent it back", "now Worker is fixing it", "next Checks", "next Review"])
        XCTAssertEqual(back["now"]?.objectValue?["text"]?.stringValue, "Fixing what the lead sent back")
        XCTAssertEqual(back["round"]?.intValue, 3)
        XCTAssertEqual(back["steps"]?.arrayValue?[6].objectValue?["reason"]?.stringValue, "Only rename it.")
        XCTAssertEqual(back["steps"]?.arrayValue?[6].objectValue?["body"]?.stringValue, "Only rename it. Leave the rest.")
    }

    // MARK: - Accept

    func testTheLeadAcceptsWhereYouLetAnAgentAccept() throws {
        try startDaemon(review: "accept")
        let lead = try openLead()
        let (id, key) = try toTheLead(lead)
        let ok = try from(lead, ["action": "queue_accept", "id": id, "for": key, "text": "The rest is a follow-up."])
        XCTAssertEqual(ok["ok"] as? Bool, true, "\(ok)")
        let it = item(id)
        XCTAssertEqual(it.state, .done)
        XCTAssertEqual(it.acceptedBy, "lead")
        XCTAssertFalse(it.acceptedCommit.isEmpty)
        XCTAssertEqual(it.leadAsked, "")
        XCTAssertEqual(reviews(id).last?["action"]?.stringValue, "lead_accepted")
        XCTAssertEqual(reviews(id).last?["text"]?.stringValue, "The rest is a follow-up.")
        XCTAssertTrue(task(id)?.log.contains { $0.from == "lead" && $0.kind == "accepted" } ?? false)
    }

    func testTheLeadsAcceptIsHeldWhereAnAgentsIs() throws {
        try startDaemon(review: "accept")
        let lead = try openLead()
        let (id, key) = try toTheLead(lead)
        // Committed since the review: nobody reviewed it or scanned it for weakened tests.
        try git(URL(fileURLWithPath: item(id).worktree), ["commit", "-q", "--allow-empty", "-m", "Later"])
        let held = try from(lead, ["action": "queue_accept", "id": id, "for": key, "text": "Fine."])
        XCTAssertTrue(error(held).hasPrefix("Accepting \(id) is the person's: escalate it. Couldn't check it for weakened tests"),
                      "\(held)")
        XCTAssertTrue(Queue.leadHasVerdict(item(id)))
    }

    // MARK: - Refusals, then escalate

    func testOnlyTheLeadWithItsKeyDecidesAndItsEscalationIsYoursWithTheFeedbackItProposes() throws {
        try startDaemon()
        let lead = try openLead()
        let (id, key) = try toTheLead(lead)
        // You let an agent send back, not accept.
        XCTAssertEqual(error(try from(lead, ["action": "queue_accept", "id": id, "for": key, "text": "Fine."])),
                       "Accepting \(id) is the person's: escalate it.")
        // A stale key, or none.
        for k in ["zzzz", ""] {
            for action in ["queue_send_back", "queue_accept", "queue_escalate"] {
                XCTAssertTrue(error(try from(lead, ["action": action, "id": id, "for": k, "text": "x"]))
                    .hasPrefix("That isn't \(id)'s verdict now"), "\(action) \(k)")
            }
        }
        // Another agent's pane, the worker's, and no pane.
        let other = try openLead(conversation: "bbbb9999-8888")
        for pane in [other, workerPane(id)] {
            for action in ["queue_send_back", "queue_accept", "queue_escalate"] {
                XCTAssertTrue(error(try from(pane, ["action": action, "id": id, "for": key, "text": "x"]))
                    .hasPrefix("Only \(id)'s lead "), action)
            }
        }
        for args in [["send-back", id, "--for", key, "x"], ["accept", id, "--for", key, "x"]] {
            let mine = try ctl(["queue"] + args)
            XCTAssertTrue(mine.err.contains("Only \(id)'s lead decides a verdict"), mine.err)
        }
        for sub in ["send-back", "accept"] {
            XCTAssertTrue(try ctl(["queue", sub, id, "--for", key]).err.contains("queue \(sub) --for takes the verdict's key"))
        }
        // Without --for it's yours alone, as ever.
        XCTAssertTrue(error(try from(lead, ["action": "queue_send_back", "id": id, "text": "x", "cwd": repo.path]))
            .hasPrefix("Not from an agent's pane"))
        XCTAssertTrue(Queue.leadHasVerdict(item(id)), "still the lead's")
        XCTAssertEqual(actions(id), ["sent_back", "lead"])

        let ok = try from(lead, ["action": "queue_escalate", "id": id, "for": key, "text": "A product choice.",
                                 "reply": "Keep the old name too."])
        XCTAssertEqual(ok["ok"] as? Bool, true, "\(ok)")
        try assertYours(id, note: "The lead escalated: A product choice.")
        XCTAssertEqual(try panel(id).card?["signoff"]?.stringValue, "Finding 2: rename the flag.")
        XCTAssertEqual(reviews(id).last?["action"]?.stringValue, "lead_escalated")
        let shown = try ctlJSON(["queue", "show", id])
        XCTAssertEqual(Queue.sendBackText(shown), "Keep the old name too.")
        XCTAssertEqual(Queue.leadSendBackText(shown), "Keep the old name too.")
        XCTAssertFalse(typed(workerPane(id)).contains("Keep the old name too."))
        // Once.
        XCTAssertTrue(error(try from(lead, ["action": "queue_send_back", "id": id, "for": key, "text": "x"]))
            .hasPrefix("\(id)'s verdict is the person's now"))
    }

    // MARK: - When it's yours

    func testYourActionWinsAndTheLeadsLateReplyIsRefused() throws {
        try startDaemon()
        let lead = try openLead()
        let (id, key) = try toTheLead(lead)
        _ = try ctlJSON(["queue", "send-back", id, "Mine: drop the flag."])
        XCTAssertEqual(item(id).state, .running)
        XCTAssertEqual(item(id).leadAsked, "")
        for action in ["queue_send_back", "queue_accept", "queue_escalate"] {
            _ = error(try from(lead, ["action": action, "id": id, "for": key, "text": "Late."]))
        }
        XCTAssertEqual(actions(id), ["sent_back", "lead"])
        XCTAssertFalse(typed(workerPane(id)).contains("Late."))

        // Your send back isn't one of the lead's: it gets the next verdict too,
        // with what you said. The first key is stale.
        try report(id, 3)
        try waitUntil("the lead has the next verdict") { self.keys(lead).count == 2 }
        XCTAssertTrue(typed(lead).contains("The person sent it back: Mine: drop the flag."), typed(lead))
        XCTAssertTrue(error(try from(lead, ["action": "queue_send_back", "id": id, "for": key, "text": "Late."]))
            .hasPrefix("That isn't \(id)'s verdict now"))
        _ = try ctlJSON(["queue", "accept", id])
        XCTAssertEqual(item(id).acceptedBy, "you")
        XCTAssertEqual(error(try from(lead, ["action": "queue_escalate", "id": id, "for": keys(lead)[1], "text": "Late."])),
                       "\(id) isn't waiting on a question (it's done)")
    }

    /// An accept refused for its commit (expect_commit) isn't you acting: the
    /// lead still has the verdict, and its reply counts. One that isn't is.
    func testAnAcceptRefusedForItsCommitLeavesTheVerdictWithTheLead() throws {
        try startDaemon()
        let lead = try openLead()
        let (id, key) = try toTheLead(lead)
        func accept(_ commit: String) throws -> [String: Any] {
            try askControlSocket(controlSocketPath, ["action": "queue_accept", "id": id, "cwd": repo.path, "expect_commit": commit])
        }
        let path = Queue.itemPath(Queue.queueDir(repo.path), id), before = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(error(try accept(String(repeating: "a", count: 40))).hasPrefix("Nothing was accepted: \(id)'s branch "))
        XCTAssertTrue(error(try accept("main")).hasPrefix("Invalid argument: expect_commit"))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), before)
        XCTAssertTrue(Queue.leadHasVerdict(item(id)))
        XCTAssertEqual(try from(lead, ["action": "queue_send_back", "id": id, "for": key, "text": "Only rename it."])["ok"] as? Bool, true)

        // Its next verdict, or yours: the commit it's at is accepted, and the lead's late reply isn't.
        try report(id, 4)
        let head = try XCTUnwrap(try ctlJSON(["queue", "show", id])["head"]?.stringValue)
        XCTAssertEqual(try accept(head)["ok"] as? Bool, true)
        XCTAssertEqual(item(id).acceptedCommit, head)
        XCTAssertEqual(item(id).acceptedBy, "you")
        XCTAssertEqual(item(id).leadAsked, "")
    }

    func testNoReplyInTimeMakesItYours() throws {
        try startDaemon(queue: "lead_timeout = \"3s\"\n")
        let lead = try openLead()
        let (id, _) = try toTheLead(lead)
        try waitUntil("it's yours") { self.item(id).leadAsked.isEmpty }
        try assertYours(id, note: "The lead didn't answer within 3s")
    }

    func testTheLeadsPaneClosingMakesItYoursAndSoDoesOneClosedAlready() throws {
        try startDaemon()
        let lead = try openLead()
        let (id, _) = try toTheLead(lead)
        try closeLead(lead)
        try waitUntil("it's yours") { self.item(id).leadAsked.isEmpty }
        try assertYours(id, note: "The lead's pane closed before it answered")
        _ = try ctlJSON(["queue", "send-back", id, "Again."])
        try report(id, 3)
        XCTAssertEqual(actions(id).last, "for_you")
        try assertYours(id, note: "Not asked the lead: its pane is closed")
    }

    func testChangingTheLeadMovesTheVerdict() throws {
        try startDaemon()
        let lead = try openLead()
        let (id, _) = try toTheLead(lead)
        let new = try openLead(conversation: "cccc7777-6666")
        XCTAssertEqual(try ctlJSON(["queue", "set-lead", id, new])["asked"]?.arrayValue, [.string(id)])
        try waitUntil("the new lead has it") {
            self.typed(new).contains("Finding 2: rename the flag.") && !self.item(id).leadDelivered.isEmpty
        }
        XCTAssertTrue(typed(new).contains("Review 1, send it back"), typed(new))
        XCTAssertEqual(try ctlJSON(["queue", "set-lead", id, "none"])["yours"]?.arrayValue, [.string(id)])
        try assertYours(id, note: "Not asked the lead: you set the lead to none")
    }

    func testWithNoLeadItsYours() throws {
        try startDaemon()
        let id = try startItem(lead: "none")
        try report(id, 1)
        try waitUntil("\(id) runs again") { self.item(id).state == .running }
        try report(id, 2)
        XCTAssertEqual(actions(id), ["sent_back", "for_you"])
        try assertYours(id, note: nil)
    }

    /// To the verdict after the automatic round, whose worker exits while the reviewer reads.
    private func workerExitsInReview(_ lead: String) throws -> String {
        let id = try startItem(lead: lead)
        try report(id, 1)
        try waitUntil("\(id) runs again") { self.item(id).state == .running }
        let hold = root.appendingPathComponent("hold")
        try Data().write(to: hold)
        let worker = workerPane(id)
        try from(worker, ["action": "task_report", "text": "Report 2: added it."])
        try waitUntil("\(id) is under review") { Queue.reviewing(self.item(id)) && Queue.reviewerStarted(self.item(id)) }
        try JSONSerialization.data(withJSONObject: ["action": "exit"])
            .write(to: root.appendingPathComponent("cmd/\(worker).json"), options: .atomic)
        try waitUntil("the worker's pane is gone") {
            (try self.ctlJSON(["queue", "show", id])["pane"]?.stringValue ?? "").isEmpty
        }
        XCTAssertEqual(actions(id), ["sent_back"], "the reviewer is still reading")
        try FileManager.default.removeItem(at: hold)
        try waitUntil("\(id) has its verdict (\(actions(id)))") { self.reviews(id).count == 2 }
        return id
    }

    func testAWorkerThatCantBeResumedLeavesTheVerdictYours() throws {
        try startDaemon(review: "accept")
        let lead = try openLead()
        let id = try workerExitsInReview(lead)
        XCTAssertEqual(item(id).workerConversation, "")
        XCTAssertEqual(actions(id), ["sent_back", "for_you"])
        try assertYours(id, note: nil)
        XCTAssertEqual(typed(lead), "")
    }

    func testAGoneWorkerThatCanResumeStillGivesTheLeadTheVerdict() throws {
        try startDaemon(workerArgs: " --session-id 1234abcd-5678")
        let lead = try openLead()
        let id = try workerExitsInReview(lead)
        XCTAssertEqual(item(id).workerConversation, "claude:1234abcd-5678")
        XCTAssertEqual(actions(id), ["sent_back", "lead"])
        try waitUntil("the lead has it") { !self.keys(lead).isEmpty }
        let sent = try from(lead, ["action": "queue_send_back", "id": id, "for": keys(lead)[0], "text": "Only rename it."])
        XCTAssertEqual(sent["ok"] as? Bool, true, "\(sent)")
        XCTAssertEqual(item(id).state, .running)
        XCTAssertEqual(actions(id).last, "lead_sent_back")
        XCTAssertFalse(workerPane(id).isEmpty)
    }

    func testInSuggestModeItsYours() throws {
        try startDaemon(review: "suggest")
        let lead = try openLead()
        let id = try startItem(lead: lead)
        for round in 1...2 {
            try report(id, round)
            XCTAssertEqual(actions(id).last, "for_you")
            try assertYours(id, note: nil)
            if round == 1 { _ = try ctlJSON(["queue", "send-back", id, "Again."]) }
        }
        XCTAssertEqual(typed(lead), "")
    }

    func testANeedsYouVerdictIsYours() throws {
        try startDaemon()
        let lead = try openLead()
        let id = try startItem(lead: lead)
        try report(id, 1)
        try waitUntil("\(id) runs again") { self.item(id).state == .running }
        setVerdict("needs_you")
        try report(id, 2)
        XCTAssertEqual(actions(id), ["sent_back", "for_you"])
        try assertYours(id, note: nil)
        XCTAssertEqual(typed(lead), "")
    }
}
