import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Darwin
import Foundation
import XCTest

/// Proof through the real cortlandd and cortland-ctl (mac-parity 6b): a
/// worker's proof kept on its task, its commands run by cortlandd's helper
/// (CORTLAND_PROOF=1, 16 KB), `task status` showing it judged, asking once,
/// feedback setting it aside, and a pane's proof carried across a takeover.
final class DaemonProofTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var standin: String!
    private var processes: [Process] = []
    private var clients: [DaemonTestClient] = []

    private static var binaryDirectory: URL {
        Bundle(for: DaemonProofTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-proofd-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config.toml").path
        try "[approval]\nmode = \"ask\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        standin = root.appendingPathComponent("standin.py").path
        try Self.standinScript.write(toFile: standin, atomically: true, encoding: .utf8)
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
        clients.forEach { $0.close() }
        clients = []
        for p in processes where p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        processes = []
        try? FileManager.default.removeItem(at: root)
    }

    /// An agent stand-in: says it's busy, logs what it's sent, and makes the
    /// control requests dropped in its folder from its own process (so
    /// cortlandd knows the pane).
    private static let standinScript = #"""
import json, os, socket, sys, time
cmd_dir, log_path = sys.argv[1], sys.argv[2]
os.makedirs(cmd_dir, exist_ok=True)
sock_path = os.environ["CORTLAND_SOCKET_PATH"]
pane_id = os.environ["CORTLAND_PANE_ID"]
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
        if not b: break
        data += b
    s.close()
    line = data.split(b"\n", 1)[0]
    return json.loads(line) if line else {}
send_ipc({"action": "agent_status", "pane_id": pane_id, "status": "busy", "protocol_version": 2})
open(os.path.join(cmd_dir, "ready"), "w").close()
os.set_blocking(0, False)
while True:
    try:
        chunk = os.read(0, 65536)
        if chunk:
            with open(log_path, "ab") as f: f.write(chunk)
    except BlockingIOError:
        pass
    except OSError:
        break
    for name in sorted(os.listdir(cmd_dir)):
        if not name.endswith(".req"): continue
        req = os.path.join(cmd_dir, name)
        rep = req[:-4] + ".rep"
        with open(req) as f: obj = json.load(f)
        os.unlink(req)
        try: resp = send_ipc(obj)
        except Exception as e: resp = {"ok": False, "error": str(e)}
        with open(rep + ".tmp", "w") as f: json.dump(resp, f)
        os.replace(rep + ".tmp", rep)
    time.sleep(0.02)
"""#

    // MARK: - Helpers

    @discardableResult
    private func startDaemon(build: String = "one", takeover: Bool = false, env: [String: String] = [:]) throws -> Process {
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath,
                       "--idle-timeout", "60000"] + (takeover ? ["--takeover"] : [])
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "CORTLAND_DAEMON_BUILD_ID": build]
            .merging(env) { $1 }
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        processes.append(p)
        try waitUntil("cortlandd \(build) answers") {
            DaemonSocket.isControlSocketAlive(self.socketPath) && DaemonSocket.isControlSocketAlive(self.controlSocketPath)
                && self.runningBuild() == build
        }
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

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(30_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    private func control(_ request: [String: Any]) throws -> [String: Any] {
        CortlandIPCClientShim.send(request, to: controlSocketPath)
    }

    private func makeRepo() throws -> URL {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"]] {
            try git(repo, args)
        }
        try "hello\n".write(to: repo.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        try git(repo, ["add", "README.txt"])
        try git(repo, ["commit", "-q", "-m", "init"])
        return repo
    }

    private func git(_ dir: URL, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
    }

    private struct Pane {
        let id: String
        let dir: URL
        let log: URL
    }

    private func standinArgs(_ id: String) -> (dir: URL, log: URL, argv: [String]) {
        let dir = root.appendingPathComponent("cmd-\(id.prefix(8))")
        let log = root.appendingPathComponent("log-\(id.prefix(8)).txt")
        return (dir, log, ["/usr/bin/python3", standin, dir.path, log.path])
    }

    private func spawnStandin(cwd: URL, meta: [String: JSONValue] = [:]) throws -> Pane {
        let id = UUID().uuidString.lowercased()
        let (dir, log, argv) = standinArgs(id)
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        clients.append(client)
        try client.hello()
        try client.send(.spawn(SpawnRequest(
            sessionId: id, program: argv[0], args: Array(argv.dropFirst()), cwd: cwd.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "CORTLAND_SOCKET_PATH=\(controlSocketPath!)",
                  "CORTLAND_PANE_ID=\(id)"],
            replaceEnv: true, cols: 80, rows: 24,
            meta: meta.merging(["paneId": .string(id), "cwd": .string(cwd.path)]) { $1 }
        )))
        let reply = try client.next { if case .spawned(let r) = $0 { return r } else { return nil } }
        XCTAssertTrue(reply.ok, reply.error ?? "")
        try waitUntil("the stand-in is ready") { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ready").path) }
        return Pane(id: id, dir: dir, log: log)
    }

    /// A control request made from inside `pane`.
    private func from(_ pane: Pane, _ request: [String: Any]) throws -> [String: Any] {
        let tag = UUID().uuidString.prefix(8)
        let rep = pane.dir.appendingPathComponent("\(tag).rep")
        let tmp = pane.dir.appendingPathComponent("\(tag).tmp")
        try JSONSerialization.data(withJSONObject: request).write(to: tmp)
        try FileManager.default.moveItem(at: tmp, to: pane.dir.appendingPathComponent("\(tag).req"))
        try waitUntil("a reply in \(pane.dir.lastPathComponent)", timeout: 30) { FileManager.default.fileExists(atPath: rep.path) }
        return (try JSONSerialization.jsonObject(with: Data(contentsOf: rep)) as? [String: Any]) ?? [:]
    }

    private func result(_ reply: [String: Any]) -> [String: Any] { reply["result"] as? [String: Any] ?? [:] }

    private func logText(_ pane: Pane) -> String {
        (try? String(contentsOf: pane.log, encoding: .utf8)) ?? ""
    }

    private func worker(_ status: [String: Any], _ index: Int = 0) -> [String: Any] {
        ((result(status)["workers"] as? [[String: Any]]) ?? [])[safe: index] ?? [:]
    }

    private func windowSnapshot() throws -> [String: JSONValue] {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)))
        let ack = try client.next { if case .windowAttachAck(let a) = $0 { return a } else { return nil } }
        XCTAssertTrue(ack.ok)
        return ack.snapshot ?? [:]
    }

    // MARK: - A task's worker

    func testWorkersProofIsRunJudgedShownInTaskStatusAndSetAsideByFeedback() throws {
        try startDaemon()
        let repo = try makeRepo()
        let lead = try spawnStandin(cwd: repo)
        let made = try from(lead, ["action": "task_new", "text": "Fix the RSS dates. Prove it.", "name": "Dates"])
        let taskId = try XCTUnwrap(result(made)["task"] as? String, "\(made)")
        let taskFile = try XCTUnwrap(result(made)["file"] as? String)
        let (wDir, wLog, wArgv) = standinArgs("worker00")
        let spawned = try from(lead, ["action": "task_spawn", "task": taskId, "role": "impl", "text": "Fix the dates",
                                      "brief": false, "command": wArgv])
        XCTAssertEqual(spawned["ok"] as? Bool, true, "\(spawned)")
        try waitUntil("the worker is ready") { FileManager.default.fileExists(atPath: wDir.appendingPathComponent("ready").path) }
        let w = Pane(id: ((result(spawned)["pane"] as? [String: Any])?["pane_id"] as? String) ?? "", dir: wDir, log: wLog)

        // It changed a file and reports with no proof: asked once, never twice.
        try "<div/>\n".write(to: repo.appendingPathComponent("App.tsx"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try from(w, ["action": "task_report", "text": "Fixed the dates"])["ok"] as? Bool, true)
        try waitUntil("the worker is asked for proof") { self.logText(w).contains("You changed files and sent no proof") }
        XCTAssertTrue(logText(w).contains("kind=\"proof\""), logText(w))
        var status = try control(["action": "task_status", "task": taskId])
        XCTAssertEqual(worker(status)["proof_asked"] as? Bool, true, "\(status)")
        XCTAssertNil(worker(status)["proof"])
        XCTAssertEqual(try from(w, ["action": "task_report", "text": "Again"])["ok"] as? Bool, true)
        usleep(800_000)
        XCTAssertEqual(logText(w).components(separatedBy: "You changed files and sent no proof").count, 2, "asked once")

        // Its proof: two commands Cortland runs in its checkout.
        let proof: [String: Any] = [
            "summary": "Fixed the RSS dates",
            "parts": [
                ["asked": "dates", "proof": "the feed prints them", "kind": "command",
                 "run": "printf 'proof=%s' \"$CORTLAND_PROOF\"", "expect": ["contains": ["proof=1"]]],
                ["asked": "big output", "kind": "command",
                 "run": "head -c 100000 /dev/zero | tr '\\0' y; echo; printf 'T%sL\\n' AI", "expect": ["contains": ["TAIL"]]],
            ],
        ]
        let sent = try from(w, ["action": "task_proof", "proof": proof])
        XCTAssertEqual(sent["ok"] as? Bool, true, "\(sent)")
        XCTAssertEqual(result(sent)["task"] as? String, taskId)
        XCTAssertEqual(result(sent)["commands"] as? Int, 2)
        try waitUntil("both commands ran", timeout: 30) {
            status = try self.control(["action": "task_status", "task": taskId])
            let parts = (self.worker(status)["proof"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            return parts.count == 2 && parts.allSatisfy { ($0["state"] as? String) != "running" }
        }
        let shown = try XCTUnwrap(worker(status)["proof"] as? [String: Any])
        let parts = try XCTUnwrap(shown["parts"] as? [[String: Any]])
        XCTAssertEqual(parts[0]["output"] as? String, "proof=1")
        XCTAssertEqual(parts[0]["outcome"] as? String, "verified")
        XCTAssertEqual(parts[1]["cut"] as? Bool, true)
        XCTAssertLessThanOrEqual((parts[1]["output"] as? String ?? "").utf8.count, Proof.maxCommandOutput + 200)
        XCTAssertEqual(parts[1]["outcome"] as? String, "verified", "TAIL is in the tail Cortland kept")
        // The request has no checklist, so verified parts aren't a verified whole.
        XCTAssertEqual(shown["coverage"] as? String, "unknown", "\(shown)")
        XCTAssertEqual(shown["outcome"] as? String, "needs_a_look", "\(shown)")

        // Kept in the task file, with what Cortland ran.
        try waitUntil("the task file has the proof", timeout: 20) {
            let text = (try? String(contentsOfFile: taskFile, encoding: .utf8)) ?? ""
            return text.contains("Ran the proof's commands") && text.contains("proof=1")
        }
        let reloaded = try XCTUnwrap(TaskBoard.parse(try String(contentsOfFile: taskFile, encoding: .utf8)))
        XCTAssertEqual(Proof.stored(reloaded.workers[0].proof).summary, "Fixed the RSS dates")

        // The lead's feedback starts a new round: the proof was for the work before.
        XCTAssertEqual(try from(lead, ["action": "pane_message", "pane_id": w.id, "text": "The dates are off by one"])["ok"]
            as? Bool, true)
        status = try control(["action": "task_status", "task": taskId])
        XCTAssertNil(worker(status)["proof"], "\(status)")
        XCTAssertEqual(worker(status)["status"] as? String, "working")
        try waitUntil("the task file says it was set aside", timeout: 20) {
            ((try? String(contentsOfFile: taskFile, encoding: .utf8)) ?? "").contains("Set its proof aside")
        }

        // Send it back, as the proof card does: needs a note, and works from outside a pane (you).
        _ = try from(w, ["action": "task_proof", "proof": ["summary": "again", "parts": [["asked": "dates"]]]])
        XCTAssertEqual(try from(w, ["action": "task_report", "text": "Fixed again"])["ok"] as? Bool, true)
        let back = try control(["action": "task_send_back", "pane_id": w.id, "text": "Still wrong"])
        XCTAssertEqual(back["ok"] as? Bool, true, "\(back)")
        XCTAssertEqual(worker(back)["status"] as? String, "working")
        XCTAssertNil(worker(back)["proof"])
        let noNote = try control(["action": "task_send_back", "pane_id": w.id, "text": " "])
        XCTAssertEqual(noNote["ok"] as? Bool, false)
        let notWorker = try control(["action": "task_send_back", "pane_id": lead.id, "text": "x"])
        XCTAssertEqual(notWorker["error"] as? String, "That pane isn't a task's worker")
    }

    // MARK: - A pane on no task

    func testPaneProofIsRefusedFromOutsideKeptForTheWindowAndCarriedAcrossATakeover() throws {
        try startDaemon(build: "old")
        let outside = try control(["action": "task_proof", "proof": ["summary": "s", "parts": [["asked": "a"]]]])
        XCTAssertEqual(outside["ok"] as? Bool, false)
        XCTAssertEqual(outside["error"] as? String, "proof works only from a pane Cortland runs")

        let pane = try spawnStandin(cwd: root)
        let bad = try from(pane, ["action": "task_proof", "proof": ["parts": [["asked": "a"]]]])
        XCTAssertEqual(bad["ok"] as? Bool, false)
        XCTAssertTrue((bad["error"] as? String ?? "").contains("summary"), "\(bad)")

        let sent = try from(pane, ["action": "task_proof", "proof": [
            "summary": "Restyled the header", "want": "card",
            "parts": [["asked": "header", "proof": "looked at it", "kind": "note"]],
        ]])
        XCTAssertEqual(sent["ok"] as? Bool, true, "\(sent)")
        XCTAssertNil(result(sent)["task"])

        let before = try windowSnapshot()
        let kept = try XCTUnwrap(before["proofs"]?.objectValue?[pane.id]?.objectValue, "\(before["proofs"] ?? .null)")
        XCTAssertEqual(Proof.stored(kept).summary, "Restyled the header")
        XCTAssertTrue(Proof.stored(kept).wantCard)

        try startDaemon(build: "new", takeover: true)
        let after = try windowSnapshot()
        let carried = try XCTUnwrap(after["proofs"]?.objectValue?[pane.id]?.objectValue, "\(after["proofs"] ?? .null)")
        XCTAssertEqual(Proof.stored(carried).summary, "Restyled the header")
        XCTAssertEqual(Proof.storedAt(carried), Proof.storedAt(kept))

        // A pane that never ran isn't asked about: Try it needs a live one.
        let gone = try control(["action": "task_proof_try", "pane_id": UUID().uuidString.lowercased()])
        XCTAssertEqual(gone["ok"] as? Bool, false)
        let noSite = try control(["action": "task_proof_try", "pane_id": pane.id])
        XCTAssertEqual(noSite["ok"] as? Bool, false)
        XCTAssertTrue((noSite["error"] as? String ?? "").contains("[proof] serve"), "\(noSite)")

        // Nor is the site started of one limited to listed hosts.
        let limited = try spawnStandin(cwd: root, meta: [
            "sandbox": .bool(true), "sandboxAllowNetwork": .bool(true), "sandboxHosts": .array([.string("a.test")]),
            "sandboxProxyName": .string("app.cortland.proxy.test"),
        ])
        let refused = try control(["action": "task_proof_try", "pane_id": limited.id])
        XCTAssertEqual(refused["error"] as? String, SandboxCaller.listedSiteRefusal)
    }

    // MARK: - Run again

    func testRunAgainFindsToolsOnTheShellsPathEvenOnceThePaneIsGone() throws {
        // On the PATH only a shell that reads its startup files has.
        let tools = root.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let tool = tools.appendingPathComponent("fake-npx")
        try "#!/bin/sh\necho from the shell path\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        try "echo noise\nexport PATH=\"\(tools.path):$PATH\"\n".write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        try startDaemon(env: ["SHELL": "/bin/zsh"])
        let proof: [String: Any] = ["summary": "It runs", "parts": [
            ["asked": "it", "kind": "command", "run": "fake-npx", "expect": ["contains": ["from the shell path"]]],
            ["asked": "a word", "kind": "note", "proof": "said so"],
        ]]
        let gone = UUID().uuidString.lowercased()
        func again(_ proof: [String: Any], root: String) throws -> [String: Any] {
            try control(["action": "task_proof_again", "pane_id": gone, "root": root, "proof": proof])
        }
        // The shell is asked as cortlandd starts: its answer takes a moment.
        var parts: [[String: Any]] = []
        try waitUntil("the tool is found") {
            let reply = try again(proof, root: self.root.path)
            XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
            parts = (self.result(reply)["proof"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            return ((parts[safe: 0]?["result"] as? [String: Any])?["output"] as? String)?.contains("from the shell path") == true
        }
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[1]["proof"] as? String, "said so")

        let noCheckout = try again(proof, root: root.appendingPathComponent("gone").path)
        XCTAssertEqual(noCheckout["error"] as? String, "the agent's checkout isn't here")
        let nothing = try again(["summary": "s", "parts": [["asked": "a"]]], root: root.path)
        XCTAssertEqual(nothing["ok"] as? Bool, false)

        // Still a live pane's proof: the window's copy has the new results. Not for agents.
        let pane = try spawnStandin(cwd: root)
        let flag = root.appendingPathComponent("flag").path
        _ = try from(pane, ["action": "task_proof", "proof": ["summary": "s", "parts": [
            ["asked": "a", "kind": "command", "run": "cat \(flag)", "expect": ["contains": ["ready"]]]]]])
        func stored() throws -> JSONObject { try self.windowSnapshot()["proofs"]?.objectValue?[pane.id]?.objectValue ?? [:] }
        try waitUntil("the first run failed") { Proof.evidence(Proof.stored(try stored()).parts[0]) == .failed }
        try "ready\n".write(toFile: flag, atomically: true, encoding: .utf8)
        let data = try JSONEncoder().encode(JSONValue.object(try stored()))
        let request: [String: Any] = ["action": "task_proof_again", "pane_id": pane.id, "root": root.path,
                                      "proof": try JSONSerialization.jsonObject(with: data)]
        XCTAssertEqual(try from(pane, request)["ok"] as? Bool, false)
        XCTAssertEqual(try control(request)["ok"] as? Bool, true)
        XCTAssertEqual(Proof.evidence(Proof.stored(try stored()).parts[0]), .verified)
    }

    // MARK: - cortland-ctl proof

    private func ctl(_ args: [String], stdin: String, env: [String: String]) throws -> (status: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortland-ctl")
        p.arguments = args
        p.environment = env
        let input = Pipe(), out = Pipe(), err = Pipe()
        p.standardInput = input
        p.standardOutput = out
        p.standardError = err
        try p.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testCtlProofChecksBeforeSendingAndSaysWhatCortlandDoes() throws {
        try startDaemon()
        let env = ["PATH": "/usr/bin:/bin", "HOME": root.path, "CORTLAND_SOCKET_PATH": controlSocketPath!]
        let broken = try ctl(["proof"], stdin: #"{"summary": "s"}"#, env: env)
        XCTAssertEqual(broken.status, 1)
        XCTAssertTrue(broken.err.contains("proof: \"parts\""), broken.err)
        let outside = try ctl(["proof"], stdin: #"{"summary": "s", "parts": [{"asked": "a"}]}"#, env: env)
        XCTAssertEqual(outside.status, 1)
        XCTAssertTrue(outside.err.contains("proof works only from a pane Cortland runs"), outside.err)

        // From a pane: saved, what runs, and what can't be verified as sent.
        let repo = try makeRepo()
        let paneId = UUID().uuidString.lowercased()
        let out = root.appendingPathComponent("ctl-out.txt").path
        // Spacing, key order and a key Cortland ignores: all kept in its copy.
        let json = #"{"summary": "s",   "mine": 1, "parts": [{"kind": "command", "asked": "a", "run": "echo hello"}, {"asked": "b", "proof": "I looked", "kind": "note"}]}"#
        let script = "printf '%s' '\(json)' | '\(Self.binaryDirectory.appendingPathComponent("cortland-ctl").path)' proof > '\(out)' 2>&1; echo \"exit=$?\" >> '\(out)'; exec sleep 60"
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        clients.append(client)
        try client.hello()
        try client.send(.spawn(SpawnRequest(
            sessionId: paneId, program: "/bin/sh", args: ["-c", script], cwd: repo.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "CORTLAND_SOCKET_PATH=\(controlSocketPath!)",
                  "CORTLAND_PANE_ID=\(paneId)"],
            replaceEnv: true, cols: 80, rows: 24, meta: ["paneId": .string(paneId)]
        )))
        _ = try client.next { if case .spawned(let r) = $0 { return r } else { return nil } }
        try waitUntil("cortland-ctl proof ends", timeout: 20) {
            ((try? String(contentsOfFile: out, encoding: .utf8)) ?? "").contains("exit=")
        }
        let text = try String(contentsOfFile: out, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("Proof saved.\n"), text)
        XCTAssertTrue(text.contains("Cortland is running its command; the output goes on the card."), text)
        XCTAssertTrue(text.contains("Not verifiable as sent"), text)
        XCTAssertTrue(text.contains("exit=0"), text)

        // Kept outside the checkout as it was sent, and listed on the card with the command's output.
        var files: [ProofCard.RawFile] = []
        try waitUntil("the command ran") {
            files = ProofCard.rawFiles(Proof.stored(try self.windowSnapshot()["proofs"]?.objectValue?[paneId]?.objectValue))
            return files.count == 2
        }
        XCTAssertEqual(files.map(\.title), ["The proof as sent", "Part 1: full output"])
        for file in files { XCTAssertTrue(file.path.hasPrefix(Proof.shotsDirectory(home: root.path) + "/"), file.path) }
        XCTAssertEqual(try String(contentsOfFile: files[0].path, encoding: .utf8), json)
        XCTAssertEqual(try String(contentsOfFile: files[1].path, encoding: .utf8), "hello\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: repo.path).sorted(), [".git", "README.txt"])
    }

    func testCtlProofFromAFileInTheCheckoutIsSavedAndSaysToDeleteIt() throws {
        try startDaemon()
        let fm = FileManager.default
        let repo = root.appendingPathComponent("leftover").path
        let outside = root.appendingPathComponent("scratch").path
        for folder in [repo + "/.git", repo + "/sub", outside] {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let json = #"{"summary": "s", "parts": [{"asked": "a", "proof": "I looked", "kind": "note"}]}"#
        try json.write(toFile: repo + "/sub/proof.json", atomically: true, encoding: .utf8)
        // JSON may be UTF-16 too, here with its byte order mark.
        let utf16 = try XCTUnwrap(json.data(using: .utf16))
        XCTAssertTrue([[0xFF, 0xFE], [0xFE, 0xFF]].contains(Array(utf16.prefix(2))))
        try utf16.write(to: URL(fileURLWithPath: outside + "/proof.json"))
        let paneId = UUID().uuidString.lowercased()
        let out = root.appendingPathComponent("leftover-out").path
        let ctl = Self.binaryDirectory.appendingPathComponent("cortland-ctl").path
        let script = "'\(ctl)' proof < sub/proof.json > '\(out).in' 2>&1; echo \"exit=$?\" >> '\(out).in'; "
            + "'\(ctl)' proof < '\(outside)/proof.json' > '\(out).out' 2>&1; echo \"exit=$?\" >> '\(out).out'; exec sleep 60"
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        clients.append(client)
        try client.hello()
        try client.send(.spawn(SpawnRequest(
            sessionId: paneId, program: "/bin/sh", args: ["-c", script], cwd: repo,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "CORTLAND_SOCKET_PATH=\(controlSocketPath!)",
                  "CORTLAND_PANE_ID=\(paneId)"],
            replaceEnv: true, cols: 80, rows: 24, meta: ["paneId": .string(paneId)]
        )))
        _ = try client.next { if case .spawned(let r) = $0 { return r } else { return nil } }
        try waitUntil("both proofs are sent", timeout: 20) {
            ((try? String(contentsOfFile: out + ".out", encoding: .utf8)) ?? "").contains("exit=")
        }
        let inside = try String(contentsOfFile: out + ".in", encoding: .utf8)
        XCTAssertTrue(inside.hasPrefix("Proof saved.\n"), inside)
        XCTAssertTrue(inside.contains("exit=0"), inside)
        XCTAssertTrue(inside.contains("Delete ") && inside.contains("/leftover/sub/proof.json: it's in the checkout"), inside)
        XCTAssertTrue(inside.contains("$CORTLAND_PROOF_DIR"), inside)
        let other = try String(contentsOfFile: out + ".out", encoding: .utf8)
        XCTAssertTrue(other.hasPrefix("Proof saved.\n"), other)
        XCTAssertFalse(other.contains("Delete "), other)

        // The last one sent, kept byte for byte.
        let stored = Proof.stored(try windowSnapshot()["proofs"]?.objectValue?[paneId]?.objectValue)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: stored.sentFile)), utf16)
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// One control-socket request and its reply.
private enum CortlandIPCClientShim {
    static func send(_ request: [String: Any], to path: String) -> [String: Any] {
        guard let fd = try? DaemonSocket.connect(path) else { return [:] }
        defer { Darwin.close(fd) }
        var data = (try? JSONSerialization.data(withJSONObject: request)) ?? Data()
        data.append(UInt8(ascii: "\n"))
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        shutdown(fd, SHUT_WR)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let deadline = Date() + 10
        while Date() < deadline, buffer.firstIndex(of: UInt8(ascii: "\n")) == nil {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[..<n])
        }
        let line = buffer.split(separator: UInt8(ascii: "\n")).first.map { Data($0) } ?? Data()
        return (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? [:]
    }
}
