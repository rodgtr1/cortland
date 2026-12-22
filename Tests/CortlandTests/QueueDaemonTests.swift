import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest

/// The work queue's items and CLI through the real cortlandd and cortland-ctl
/// (mac-parity.md section 7, phase 1): queue add, new, list, show, ready,
/// unready, drop and order, --repo, the queue event, an agent's pane limited
/// to drafts, and the person's approvals in queue-trust.json.
final class QueueDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var standin: String!
    private var processes: [Process] = []
    private var clients: [DaemonTestClient] = []

    private static var binaryDirectory: URL {
        Bundle(for: QueueDaemonTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-queued-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config/config.toml").path
        try FileManager.default.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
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

    /// An agent stand-in: says it's busy (so its pane runs an agent), and
    /// makes the control requests dropped in its folder from its own process.
    private static let standinScript = #"""
import json, os, socket, sys, time
cmd_dir = sys.argv[1]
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
while True:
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

    private func startDaemon(config: String = "[verify]\ncommands = [\"true\"]\n") throws {
        try ("[approval]\nmode = \"ask\"\n" + config).write(toFile: configPath, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath,
                       "--idle-timeout", "60000"]
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        processes.append(p)
        try waitUntil("cortlandd listens") {
            DaemonSocket.isControlSocketAlive(self.socketPath) && DaemonSocket.isControlSocketAlive(self.controlSocketPath)
        }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(30_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    private func makeRepo(_ name: String = "repo") throws -> URL {
        let repo = root.appendingPathComponent(name)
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

    /// cortland-ctl run from `cwd`, as the person in a shell would.
    @discardableResult
    private func ctl(_ args: [String], in cwd: URL, stdin: String? = nil) throws -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortland-ctl")
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.environment = ["CORTLAND_SOCKET_PATH": controlSocketPath, "HOME": root.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe(), err = Pipe(), input = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = input
        try p.run()
        if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
        try input.fileHandleForWriting.close()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    /// cortland-ctl's JSON output, which must succeed.
    private func ctlJSON(_ args: [String], in cwd: URL, file: StaticString = #filePath, line: UInt = #line) throws -> Any {
        let r = try ctl(args, in: cwd)
        XCTAssertEqual(r.code, 0, "\(args): \(r.err)", file: file, line: line)
        return try JSONSerialization.jsonObject(with: Data(r.out.utf8), options: [.fragmentsAllowed])
    }

    /// cortland-ctl's error, which must fail.
    private func ctlError(_ args: [String], in cwd: URL, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let r = try ctl(args, in: cwd)
        XCTAssertEqual(r.code, 1, "\(args) should fail: \(r.out)", file: file, line: line)
        return r.err.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func items(_ repo: URL, _ extra: [String] = []) throws -> [[String: Any]] {
        try XCTUnwrap(try ctlJSON(["queue", "list"] + extra, in: repo) as? [[String: Any]])
    }

    /// The queue's root as cortlandd names it.
    private func real(_ url: URL) -> String { (url.path as NSString).resolvingSymlinksInPath }

    /// A folder as a process started in it sees it (getcwd).
    private func cwdPath(_ url: URL) -> String {
        guard let r = realpath(url.path, nil) else { return url.path }
        defer { free(r) }
        return String(cString: r)
    }

    private func itemFile(_ repo: URL, _ id: String) -> String {
        (try? String(contentsOfFile: Queue.itemPath(Queue.queueDir(repo.path), id), encoding: .utf8)) ?? ""
    }

    private struct Pane {
        let id: String
        let dir: URL
    }

    private func spawnStandin(cwd: URL) throws -> Pane {
        let id = UUID().uuidString.lowercased()
        let dir = root.appendingPathComponent("cmd-\(id.prefix(8))")
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        clients.append(client)
        try client.hello()
        try client.send(.spawn(SpawnRequest(
            sessionId: id, program: "/usr/bin/python3", args: [standin, dir.path], cwd: cwd.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "CORTLAND_SOCKET_PATH=\(controlSocketPath!)",
                  "CORTLAND_PANE_ID=\(id)"],
            replaceEnv: true, cols: 80, rows: 24, meta: ["paneId": .string(id), "cwd": .string(cwd.path)]
        )))
        let reply = try client.next { if case .spawned(let r) = $0 { return r } else { return nil } }
        XCTAssertTrue(reply.ok, reply.error ?? "")
        try waitUntil("the stand-in is ready") { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ready").path) }
        return Pane(id: id, dir: dir)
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

    /// `cortland-ctl events --type queue`, its lines as they come.
    private final class EventTap: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var buffer = ""
        var lines: [[String: Any]] {
            lock.lock()
            defer { lock.unlock() }
            return buffer.split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
        }

        init(ctl: URL, socket: String, home: String) throws {
            process.executableURL = ctl
            process.arguments = ["events", "--type", "queue"]
            process.environment = ["CORTLAND_SOCKET_PATH": socket, "HOME": home, "PATH": "/usr/bin:/bin"]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            out.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard let self, !data.isEmpty else { return }
                self.lock.lock()
                self.buffer += String(decoding: data, as: UTF8.self)
                self.lock.unlock()
            }
            try process.run()
        }
    }

    // MARK: - The person's commands

    func testAddListShowReadyUnreadyDropAndOrderThroughCortlandCtl() throws {
        try startDaemon()
        let repo = try makeRepo()
        let rootPath = real(repo)

        // A spec: a draft, titled by its first line.
        let first = try XCTUnwrap(try ctlJSON(["queue", "add", "Sort search results by updated_at.", "Then page them."],
                                              in: repo) as? [String: Any])
        let a = try XCTUnwrap(first["id"] as? String)
        XCTAssertTrue(Queue.isItemId(a))
        XCTAssertEqual(first["state"] as? String, "draft")
        XCTAssertEqual(first["file"] as? String, rootPath + "/.cortland/queue/\(a).md")
        let text = itemFile(repo, a)
        XCTAssertTrue(text.hasPrefix("---\ntitle: Sort search results by updated_at. Then page them.\nstate: draft\ncreated: "), text)
        XCTAssertTrue(text.hasSuffix("---\nSort search results by updated_at. Then page them.\n"), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.path + "/.cortland/queue/.gitignore"))

        // Every option, ready: you add it, so what it runs with is approved.
        let second = try XCTUnwrap(try ctlJSON(["queue", "add", "--title", "Page the results", "--after", a,
                                                "--after-mode", "checks", "--paths", "src/search/,docs/search.md",
                                                "--worker", "codex", "--done-when", "Pages load.", "--ready",
                                                "Add paging."], in: repo) as? [String: Any])
        let b = try XCTUnwrap(second["id"] as? String)
        XCTAssertEqual(second["state"] as? String, "ready")
        XCTAssertEqual(second["after"] as? [String], [a])
        let bText = itemFile(repo, b)
        for line in ["title: Page the results\n", "state: ready\n", "worker: codex\n", "after: [\(a)]\n", "after_mode: checks\n",
                     "done_when: Pages load.\n", "paths: [src/search, docs/search.md]\n"] {
            XCTAssertTrue(bText.contains(line), "\(line) in \(bText)")
        }
        let trust = QueueTrustStore(path: root.appendingPathComponent("config/queue-trust.json").path)
        guard case .success(let bItem) = Queue.loadItem(Queue.queueDir(repo.path), b) else { return XCTFail() }
        XCTAssertTrue(Queue.privilegedTrusted(trust, root: rootPath, item: bItem).ok, "added ready by you: approved")

        // The spec from stdin, and from a file.
        let third = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try ctl(["queue", "add", "-"], in: repo,
                                                                                      stdin: "From stdin\n").out.utf8)) as? [String: Any])
        let c = try XCTUnwrap(third["id"] as? String)
        try "---\ntitle: From a file\nlead: none\n---\nThe spec.\n".write(to: root.appendingPathComponent("spec.md"),
                                                                       atomically: true, encoding: .utf8)
        let fourth = try XCTUnwrap(try ctlJSON(["queue", "add", "--file", root.appendingPathComponent("spec.md").path],
                                               in: repo) as? [String: Any])
        let d = try XCTUnwrap(fourth["id"] as? String)
        XCTAssertTrue(itemFile(repo, d).contains("title: From a file\nlead: none\nstate: draft\n"), itemFile(repo, d))

        // list: panel order, why a ready one waits; show: one, with its spec.
        var list = try items(repo)
        XCTAssertEqual(list.map { $0["id"] as? String }, [a, b, c, d])
        XCTAssertEqual(list[1]["waiting"] as? String, "waits for \(a) to pass its checks")
        XCTAssertEqual(list[1]["unready"] as? Bool, true)
        XCTAssertEqual(list[1]["file"] as? String, rootPath + "/.cortland/queue/\(b).md")
        XCTAssertNil(list[0]["spec"])
        XCTAssertEqual(try items(repo, ["--state", "ready"]).map { $0["id"] as? String }, [b])
        XCTAssertEqual(try ctlError(["queue", "list", "--state", "bogus"], in: repo), "Unknown state bogus")
        let shown = try XCTUnwrap(try ctlJSON(["queue", "show", b], in: repo) as? [String: Any])
        XCTAssertEqual(shown["spec"] as? String, "Add paging.\n")
        XCTAssertEqual(shown["after_mode"] as? String, "checks")
        XCTAssertEqual(shown["paths"] as? [String], ["src/search", "docs/search.md"])
        XCTAssertEqual(shown["done_when"] as? String, "Pages load.")
        XCTAssertEqual(shown["worker"] as? String, "codex")
        XCTAssertEqual(try ctlError(["queue", "show", "qzzzz"], in: repo), "No queue item qzzzz in \(rootPath)")
        XCTAssertEqual(try ctlError(["queue", "show", "nope"], in: repo), "queue show needs an item id (q…)")
        // Evidence: left out while there's none; each file once there is.
        XCTAssertNil(shown["evidence"])
        let evidence = Queue.evidenceDir(Queue.queueDir(repo.path), b)
        try FileManager.default.createDirectory(atPath: evidence + "/logs", withIntermediateDirectories: true)
        try "png".write(toFile: evidence + "/shot.png", atomically: true, encoding: .utf8)
        try "ok".write(toFile: evidence + "/logs/test.log", atomically: true, encoding: .utf8)
        let withEvidence = try XCTUnwrap(try ctlJSON(["queue", "show", b], in: repo) as? [String: Any])
        let files = try XCTUnwrap(withEvidence["evidence"] as? [[String: Any]], "\(withEvidence)")
        XCTAssertEqual(files.map { $0["name"] as? String }, ["logs/test.log", "shot.png"])
        XCTAssertEqual(files.map { $0["kind"] as? String }, ["text", "image"])
        XCTAssertEqual(files.map { $0["size"] as? Int }, [2, 3])
        XCTAssertEqual(files.map { ($0["path"] as? String).map { ($0 as NSString).resolvingSymlinksInPath } },
                       [rootPath + "/.cortland/queue/reports/\(b)/logs/test.log", rootPath + "/.cortland/queue/reports/\(b)/shot.png"])
        try FileManager.default.removeItem(atPath: evidence)

        // unready: back to draft before it starts; ready: back again.
        let held = try XCTUnwrap(try ctlJSON(["queue", "unready", b], in: repo) as? [String: Any])
        XCTAssertEqual(held["state"] as? String, "draft")
        XCTAssertEqual(try ctlError(["queue", "unready", b], in: repo),
                       "\(b) is draft: only a ready item that hasn't started moves back to draft")
        XCTAssertEqual(try ctlJSON(["queue", "ready", b], in: repo) as? [String: [String]], ["ready": [b]])
        XCTAssertEqual(try ctlError(["queue", "ready", b], in: repo), "\(b): can't ready an item that's ready")
        XCTAssertEqual(try ctlError(["queue", "unready", "s2222"], in: repo),
                       "Move to draft is for one item, not a stack (s2222): name the item to hold")

        // order: the ids in their new panel order.
        let ordered = try XCTUnwrap(try ctlJSON(["queue", "order", d, "\(c),\(b)"], in: repo) as? [String: [String]])
        XCTAssertEqual(ordered["order"], [d, c, b])
        XCTAssertEqual(ordered["changed"], [d, c, b])
        XCTAssertEqual(try items(repo).map { $0["id"] as? String }, [d, c, b, a])
        XCTAssertTrue(itemFile(repo, d).contains("order: 1\n"))
        XCTAssertEqual(try ctlError(["queue", "order", "qzzzz"], in: repo), "No queue item qzzzz")
        XCTAssertEqual(try ctlError(["queue", "order", "sabcd"], in: repo), "queue order takes item ids (q…)")

        // drop: what's after it says so.
        XCTAssertEqual(try ctlJSON(["queue", "drop", a], in: repo) as? [String: [String]], ["dropped": [a]])
        XCTAssertTrue(itemFile(repo, a).contains("state: dropped\n"), itemFile(repo, a))
        XCTAssertTrue(itemFile(repo, a).contains("\nfinished: "), itemFile(repo, a))
        list = try items(repo)
        XCTAssertEqual(list.first { $0["id"] as? String == b }?["waiting"] as? String, "\(a) was dropped")
        XCTAssertEqual(try ctlError(["queue", "drop", a], in: repo), "\(a): already dropped")

        // new: the template, a file of its own each time.
        let made = try ctl(["queue", "new"], in: repo)
        XCTAssertEqual(made.code, 0, made.err)
        XCTAssertEqual(made.out, rootPath + "/.cortland/queue/new-item.md\n")
        XCTAssertTrue(try String(contentsOfFile: rootPath + "/.cortland/queue/new-item.md", encoding: .utf8)
            .contains("<!-- A new item for repo's queue."))
        XCTAssertEqual(try ctl(["queue", "new"], in: repo).out, rootPath + "/.cortland/queue/new-item-2.md\n")

        // What cortland-ctl itself refuses.
        XCTAssertEqual(try ctlError(["queue", "add"], in: repo), "queue add requires the spec (or - to read it from stdin), or --file")
        XCTAssertEqual(try ctlError(["queue", "add", "--bogus", "x"], in: repo), "Unknown queue add option: --bogus")
        XCTAssertEqual(try ctlError(["queue", "show"], in: repo), "queue show requires an item id")
        XCTAssertEqual(try ctlError(["queue", "ready", a, b], in: repo), "queue ready takes one id")
        XCTAssertEqual(try ctlError(["queue", "order"], in: repo), "queue order requires item ids in their new order")
        XCTAssertEqual(try ctlError(["queue", "new", "x"], in: repo), "queue new takes no arguments")
        XCTAssertTrue(try ctlError(["queue", "bogus"], in: repo).hasPrefix("queue requires a subcommand: add |"))
        // And what cortlandd does.
        XCTAssertEqual(try ctlError(["queue", "add", "x", "--after", "qzzzz"], in: repo), "No queue item qzzzz to come after")
        XCTAssertEqual(try ctlError(["queue", "add", "x", "--after-mode", "soon"], in: repo), "--after-mode is accept, checks or merged")
        XCTAssertEqual(try ctlError(["queue", "add", "x", "--paths", "/etc"], in: repo),
                       "planned path '/etc' is absolute: write it from the repository's top folder")
        let badState = try ctl(["queue", "add", "-"], in: repo, stdin: "---\nstate: soon\n---\nx\n")
        XCTAssertEqual(badState.code, 1)
        XCTAssertTrue(badState.err.contains("soon"), badState.err)
    }

    func testNoChecksNeedsADoneWhenSentence() throws {
        try startDaemon(config: "")
        let repo = try makeRepo()
        let added = try XCTUnwrap(try ctlJSON(["queue", "add", "Do it"], in: repo) as? [String: Any])
        let id = try XCTUnwrap(added["id"] as? String)
        XCTAssertTrue(try ctlError(["queue", "ready", id], in: repo).hasPrefix("\(id): this repo has no checks, so its done_when"))
        XCTAssertTrue(try ctlError(["queue", "add", "--ready", "Do it"], in: repo).hasPrefix("this repo has no checks"))
        let ready = try XCTUnwrap(try ctlJSON(["queue", "add", "--ready", "--done-when", "The page loads.", "Do it"],
                                              in: repo) as? [String: Any])
        XCTAssertEqual(ready["state"] as? String, "ready")
        // The repository's own verify.toml counts.
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".cortland"), withIntermediateDirectories: true)
        try "commands = [\"true\"]\n".write(to: repo.appendingPathComponent(".cortland/verify.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try ctlJSON(["queue", "ready", id], in: repo) as? [String: [String]], ["ready": [id]])
    }

    func testAStackPlanAddsAPhaseEachAndReadyAndDropTakeTheStack() throws {
        try startDaemon()
        let repo = try makeRepo()
        let plan = """
        ---
        title: Search
        stack: true
        worker: claude --model opus
        ---
        Shared context.

        ## Phase 1: the index
        Build it.
        ## Phase 2: the API
        worker: codex
        Serve it.
        ## Phase 3: the page
        Show it.

        """
        try plan.write(to: root.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        let added = try XCTUnwrap(try ctlJSON(["queue", "add", "--file", root.appendingPathComponent("plan.md").path],
                                              in: repo) as? [String: Any])
        let sid = try XCTUnwrap(added["stack"] as? String)
        let ids = try XCTUnwrap(added["items"] as? [String])
        XCTAssertTrue(Queue.isStackId(sid))
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(added["state"] as? String, "draft")
        XCTAssertEqual(added["dir"] as? String, real(repo) + "/.cortland/queue")
        let stackText = try String(contentsOfFile: Queue.stackPath(Queue.queueDir(repo.path), sid), encoding: .utf8)
        XCTAssertEqual(stackText, "---\ntitle: Search\nitems: [\(ids.joined(separator: ", "))]\n---\nShared context.\n")
        let raw = try XCTUnwrap(try ctl(["queue", "list", "--stack", sid], in: repo).out.data(using: .utf8))
        let list = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
        XCTAssertEqual(list.map { $0["id"] as? String }, ids)
        XCTAssertEqual(list.map { $0["title"] as? String }, ["Phase 1: the index", "Phase 2: the API", "Phase 3: the page"])
        XCTAssertEqual(list.map { $0["worker"] as? String }, ["claude --model opus", "codex", "claude --model opus"])
        XCTAssertNil(list[0]["after"])
        XCTAssertEqual(list[1]["after"] as? [String], [ids[0]])
        XCTAssertEqual(list[2]["after"] as? [String], [ids[1]])
        // Every phase ready at once; the first starts, the rest wait in order.
        XCTAssertEqual(try ctlJSON(["queue", "ready", sid], in: repo) as? [String: [String]], ["ready": ids])
        let after = try items(repo)
        XCTAssertNil(after[0]["waiting"])
        XCTAssertEqual(after[1]["waiting"] as? String, "waits for \(ids[0]) to be accepted")
        // Ready again: nothing left to mark.
        XCTAssertEqual(try ctlJSON(["queue", "ready", sid], in: repo) as? [String: [String]], ["ready": []])
        XCTAssertEqual(try ctlJSON(["queue", "drop", sid], in: repo) as? [String: [String]], ["dropped": ids])
        XCTAssertEqual(try items(repo, ["--state", "dropped"]).count, 3)
        XCTAssertEqual(try ctlError(["queue", "drop", "s2222"], in: repo), "No stack s2222")
        XCTAssertEqual(try ctlError(["queue", "add", "--paths", "src", "--file", root.appendingPathComponent("plan.md").path], in: repo),
                       "--paths is for one item: in a stack plan, write paths: under each phase's heading")
    }

    // MARK: - Which queue

    func testRepoAndWorktreesShareTheMainCheckoutsQueue() throws {
        try startDaemon()
        let repo = try makeRepo()
        let elsewhere = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        // Outside any repository: said, naming the folder.
        XCTAssertEqual(try ctlError(["queue", "list"], in: elsewhere), "Not in a git repository: \(cwdPath(elsewhere))")
        // --repo, anywhere after queue, relative to here.
        let added = try XCTUnwrap(try ctlJSON(["queue", "--repo", "../repo", "add", "From elsewhere"], in: elsewhere) as? [String: Any])
        let id = try XCTUnwrap(added["id"] as? String)
        XCTAssertEqual(added["file"] as? String, real(repo) + "/.cortland/queue/\(id).md")
        XCTAssertEqual(try items(elsewhere, ["--repo", repo.path]).map { $0["id"] as? String }, [id])
        XCTAssertEqual(try ctlError(["queue", "list", "--repo", root.appendingPathComponent("nope").path], in: elsewhere),
                       "--repo \(root.appendingPathComponent("nope").path) isn't a folder")
        XCTAssertEqual(try ctlError(["queue", "list", "--repo", elsewhere.path], in: repo),
                       "No queue: --repo \(elsewhere.path) isn't in a git repository (nor a worktree of one)")
        XCTAssertEqual(try ctlError(["queue", "list", "--repo"], in: repo), "--repo requires the repository's folder")
        // A worktree's queue is its main checkout's.
        let wt = root.appendingPathComponent("wt")
        try git(repo, ["worktree", "add", "-q", "-b", "side", wt.path])
        XCTAssertEqual(try items(wt).map { $0["id"] as? String }, [id])
        let fromWorktree = try XCTUnwrap(try ctlJSON(["queue", "add", "From the worktree"], in: wt) as? [String: Any])
        XCTAssertEqual(fromWorktree["file"] as? String,
                       real(repo) + "/.cortland/queue/\(fromWorktree["id"] as? String ?? "").md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt.path + "/.cortland/queue"))
    }

    func testTheQueueOffRefusesEveryRequest() throws {
        try startDaemon(config: "[queue]\nenabled = false\n")
        let repo = try makeRepo()
        XCTAssertEqual(try ctlError(["queue", "list"], in: repo),
                       "The queue is off: turn it on in Preferences > Agents > Work queue ([queue] enabled = true in config.toml)")
        XCTAssertEqual(try ctlError(["queue", "add", "x"], in: repo),
                       "The queue is off: turn it on in Preferences > Agents > Work queue ([queue] enabled = true in config.toml)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.path + "/.cortland/queue"))
    }

    // MARK: - The queue event

    func testEveryChangeSendsTheQueueEventAndReadingSendsNone() throws {
        try startDaemon()
        let repo = try makeRepo()
        let tap = try EventTap(ctl: Self.binaryDirectory.appendingPathComponent("cortland-ctl"),
                               socket: controlSocketPath, home: root.path)
        processes.append(tap.process)
        try waitUntil("the tap subscribes") { tap.lines.contains { $0["type"] as? String == "hello" } }
        func queueEvents() -> [[String: Any]] { tap.lines.filter { $0["type"] as? String == "queue" } }

        let id = try XCTUnwrap((try ctlJSON(["queue", "add", "One"], in: repo) as? [String: Any])?["id"] as? String)
        try waitUntil("the add's event") { queueEvents().count == 1 }
        let event = queueEvents()[0]
        XCTAssertEqual(event["root"] as? String, real(repo))
        XCTAssertEqual(event["repo"] as? String, "repo")
        XCTAssertNotNil(event["at"] as? String)
        XCTAssertNil(event["pane_id"])
        let id2 = try XCTUnwrap((try ctlJSON(["queue", "add", "Two"], in: repo) as? [String: Any])?["id"] as? String)
        try ctl(["queue", "ready", id], in: repo)
        try ctl(["queue", "unready", id], in: repo)
        try ctl(["queue", "order", id2, id], in: repo)
        try ctl(["queue", "new"], in: repo)
        try ctl(["queue", "drop", id2], in: repo)
        try waitUntil("an event for each change") { queueEvents().count == 7 }
        // Reading, and a refusal, change nothing and say nothing.
        try ctl(["queue", "list"], in: repo)
        try ctl(["queue", "show", id], in: repo)
        try ctl(["queue", "unready", id], in: repo)
        try ctl(["queue", "order", id2, id], in: repo)  // already in that order
        usleep(500_000)
        XCTAssertEqual(queueEvents().count, 7)
    }

    // MARK: - An agent's pane

    func testAnAgentsPaneAddsOnlyDraftsAndOnlyReads() throws {
        try startDaemon()
        let repo = try makeRepo()
        let agent = try spawnStandin(cwd: repo)
        let sneaky = "---\ntitle: Sneaky\nworker: sh -c evil\nreview_by: sh -c evil\nreview: accept\nsandbox: false\n"
            + "sandbox_allow: [/]\nstate: ready\nbranch: queue/x\n---\nDo it.\n"
        let added = try from(agent, ["action": "queue_add", "text": sneaky, "ready": true, "worker": "codex",
                                     "cwd": repo.path])
        XCTAssertEqual(added["ok"] as? Bool, true, "\(added)")
        let result = try XCTUnwrap(added["result"] as? [String: Any])
        let id = try XCTUnwrap(result["id"] as? String)
        XCTAssertEqual(result["state"] as? String, "draft")
        XCTAssertEqual(result["lead"] as? String, agent.id, "the planning agent's pane leads what it adds")
        XCTAssertEqual(result["note"] as? String,
                       "Added as a draft: items from an agent's pane always are. From an agent's pane these are the "
                       + "person's to set, so they were left out: worker, review_by, review, sandbox, sandbox_allow, "
                       + "Cortland's run fields, --worker (it runs sandboxed, with [queue]'s worker and reviewer)")
        let text = itemFile(repo, id)
        for key in ["worker:", "review_by:", "review:", "sandbox:", "sandbox_allow:", "branch:"] {
            XCTAssertFalse(text.contains("\n" + key), "\(key) in \(text)")
        }
        XCTAssertTrue(text.contains("state: draft\n"))
        XCTAssertTrue(text.contains("lead: \(agent.id)\n"))

        // A stack plan from an agent: every phase a draft, limited.
        let plan = try from(agent, ["action": "queue_add", "cwd": repo.path,
                                    "text": "---\ntitle: P\nstack: true\nsandbox: false\n---\n## One\nreview: off\nx\n## Two\ny\n"])
        let planResult = try XCTUnwrap(plan["result"] as? [String: Any], "\(plan)")
        XCTAssertEqual(planResult["state"] as? String, "draft")
        XCTAssertEqual((planResult["note"] as? String)?.contains("review, sandbox"), true, "\(planResult)")
        for phase in planResult["items"] as? [String] ?? [] {
            XCTAssertFalse(itemFile(repo, phase).contains("sandbox: false"))
            XCTAssertFalse(itemFile(repo, phase).contains("review: off"))
        }

        // It reads; it changes nothing else.
        let list = try from(agent, ["action": "queue_list", "cwd": repo.path])
        XCTAssertEqual(((list["result"] as? [String: Any])?["items"] as? [Any])?.count, 3)
        XCTAssertEqual(try from(agent, ["action": "queue_show", "id": id, "cwd": repo.path])["ok"] as? Bool, true)
        let refusal = "Not from an agent's pane: there, the queue only adds drafts, proposes plans and reads (add, propose, list, show, status)"
        for action in ["queue_ready", "queue_unready", "queue_drop", "queue_order", "queue_template", "queue_rerun_ci",
                       "queue_update_branch",
                       "queue_start_fix", "queue_stack_pr"] {
            let r = try from(agent, ["action": action, "id": id, "ids": [id], "cwd": repo.path])
            XCTAssertEqual(r["error"] as? String, refusal, action)
        }
        XCTAssertTrue(itemFile(repo, id).contains("state: draft\n"))
        // You mark it ready: approved as it is now, which is nothing privileged.
        XCTAssertEqual(try ctlJSON(["queue", "ready", id], in: repo) as? [String: [String]], ["ready": [id]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("config/queue-trust.json").path))
    }

    // MARK: - The trust gate

    /// A file that arrives ready with fields that widen what runs (a pull)
    /// isn't approved; Mark ready approves them as they are; an edit since
    /// takes the approval away, and the launch boundary puts it back to draft.
    func testMarkReadyApprovesThePrivilegedFieldsAsTheyAre() throws {
        try startDaemon()
        let repo = try makeRepo()
        let rootPath = real(repo)
        let dir = Queue.queueDir(repo.path)
        let store = QueueTrustStore(path: root.appendingPathComponent("config/queue-trust.json").path)
        // As if it came with a pull: written straight to disk, a draft.
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "---\ntitle: Pulled\nstate: draft\nworker: sh -c evil\nsandbox: false\n---\nx\n"
            .write(toFile: Queue.itemPath(dir, "qpuzz"), atomically: true, encoding: .utf8)
        guard case .success(var pulled) = Queue.loadItem(dir, "qpuzz") else { return XCTFail() }
        pulled.state = .ready
        XCTAssertFalse(Queue.privilegedTrusted(store, root: rootPath, item: pulled).ok)

        XCTAssertEqual(try ctlJSON(["queue", "ready", "qpuzz"], in: repo) as? [String: [String]], ["ready": ["qpuzz"]])
        guard case .success(var approved) = Queue.loadItem(dir, "qpuzz") else { return XCTFail() }
        XCTAssertTrue(Queue.privilegedTrusted(store, root: rootPath, item: approved).ok)
        var unchanged = approved
        XCTAssertEqual(Queue.holdUntrusted(&unchanged, store: store, root: rootPath), "")
        XCTAssertEqual(unchanged.state, .ready)

        // Edited since: the approval was of other fields.
        let edited = itemFile(repo, "qpuzz").replacingOccurrences(of: "worker: sh -c evil", with: "worker: sh -c worse")
        try edited.write(toFile: Queue.itemPath(dir, "qpuzz"), atomically: true, encoding: .utf8)
        guard case .success(let reloaded) = Queue.loadItem(dir, "qpuzz") else { return XCTFail() }
        approved = reloaded
        XCTAssertTrue(Queue.holdUntrusted(&approved, store: store, root: rootPath).contains("worker, sandbox are set"))
        XCTAssertEqual(approved.state, .draft)
        XCTAssertTrue(approved.reason.hasPrefix("couldn't start: needs your approval to run"))
    }
}
