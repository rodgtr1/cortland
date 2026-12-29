import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest
import CortlandIPCCore
@testable import Cortland

/// Proposed plans through the real cortlandd and cortland-ctl (mac-parity.md
/// section 7, phase 7; docs/queue.md "Proposed plans" in the Linux
/// repository): queue propose from an agent's pane, and the person's queue
/// proposal add | change | discard, with --repo, the queue event, and the
/// queue panel's model reading it all from cortlandd.
final class QueueProposalDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var standin: String!
    private var processes: [Process] = []
    private var clients: [DaemonTestClient] = []

    private static var binaryDirectory: URL {
        Bundle(for: QueueProposalDaemonTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-qprop-\(UUID().uuidString.prefix(8))")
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

    /// `smallFiles`: cortlandd can't write a file past 64 blocks (32 or 64 KB),
    /// so saving a longer one fails partway, as on a full disk.
    private func startDaemon(config: String = "[verify]\ncommands = [\"true\"]\n", smallFiles: Bool = false) throws {
        try ("[approval]\nmode = \"ask\"\n" + config).write(toFile: configPath, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath,
                       "--idle-timeout", "60000"]
        if smallFiles {
            // SIGXFSZ ignored, so the write fails instead of killing cortlandd.
            p.arguments = ["-c", "trap '' XFSZ; ulimit -f 64; exec \"$0\" \"$@\"", p.executableURL!.path] + p.arguments!
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
        }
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


    private func proposals(_ repo: URL) throws -> [[String: Any]] {
        // cortland-ctl queue list prints the items; proposals come with queue_list's whole reply.
        let client = CortlandIPCClientShim(socket: controlSocketPath)
        let reply = client.send(["action": "queue_list", "cwd": repo.path])
        return ((reply?["result"] as? [String: Any])?["proposals"] as? [[String: Any]]) ?? []
    }

    private static let stackPlan = "---\ntitle: Parser rewrite\nstack: true\nworker: sh -c evil --model opus\n---\n"
        + "The parser, in two steps.\n\n## Phase 1: tokens\nTokenize.\n\n## Phase 2: tree\nafter_mode: merged\nBuild the tree.\n"

    // MARK: - Propose

    func testAnAgentProposesAndTheProposalIsKeptApartFromTheItems() throws {
        try startDaemon()
        let repo = try makeRepo()
        let agent = try spawnStandin(cwd: repo)
        let r = try from(agent, ["action": "queue_propose", "text": Self.stackPlan, "cwd": repo.path])
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        let res = try XCTUnwrap(r["result"] as? [String: Any])
        let id = try XCTUnwrap(res["proposal"] as? String)
        XCTAssertTrue(Queue.isProposalId(id), id)
        XCTAssertEqual(res["title"] as? String, "Parser rewrite")
        XCTAssertEqual(res["phases"] as? Int, 2)
        XCTAssertEqual(res["file"] as? String, Queue.proposalPath(Queue.queueDir(real(repo)), id))
        XCTAssertTrue((res["note"] as? String ?? "").hasPrefix("Proposed: the person previews it in the queue panel"))
        XCTAssertNil(res["replaced"])
        // Not an item: nothing in the list, nothing runnable.
        XCTAssertEqual(try items(repo).count, 0)
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: res["file"] as! String)))
            as? [String: Any])
        XCTAssertEqual(saved["id"] as? String, id)
        XCTAssertEqual(saved["pane"] as? String, agent.id)
        XCTAssertEqual(saved["text"] as? String, Self.stackPlan)

        // The preview queue_list carries.
        let list = try XCTUnwrap(try proposals(repo).first)
        XCTAssertEqual(list["id"] as? String, id)
        XCTAssertEqual(list["stack"] as? Bool, true)
        XCTAssertEqual(list["intro"] as? String, "The parser, in two steps.\n")
        XCTAssertEqual(list["pane_open"] as? Bool, true)
        XCTAssertEqual(list["hands_off"] as? String, "check")
        XCTAssertEqual(list["default_worker"] as? String, "claude")
        XCTAssertEqual((list["modes"] as? [[String: Any]])?.compactMap { $0["key"] as? String }, ["check", "signoff", "overnight"])
        let phases = try XCTUnwrap(list["phases"] as? [[String: Any]])
        XCTAssertEqual(phases.compactMap { $0["label"] as? String }, ["1 · Phase 1: tokens", "2 · Phase 2: tree"])
        XCTAssertEqual((phases[0]["suggested"] as? [String: Any])?["worker"] as? String, "sh -c evil --model opus")
        XCTAssertEqual(phases[1]["after_mode"] as? String, "merged")

        // Proposing again from the same pane replaces it.
        let again = try from(agent, ["action": "queue_propose", "text": "Fix the README typo.", "cwd": repo.path])
        let res2 = try XCTUnwrap(again["result"] as? [String: Any], "\(again)")
        XCTAssertEqual(res2["replaced"] as? [String], [id])
        XCTAssertEqual(res2["title"] as? String, "Fix the README typo.")
        XCTAssertEqual(try proposals(repo).compactMap { $0["id"] as? String }, [res2["proposal"] as! String])
        XCTAssertFalse(FileManager.default.fileExists(atPath: res["file"] as! String))

        // An agent may propose, never add a proposal, change or discard it.
        let refusal = "Not from an agent's pane: there, the queue only adds drafts, proposes plans and reads (add, propose, list, show, status)"
        for action in ["queue_proposal_add", "queue_proposal_change", "queue_proposal_discard"] {
            let no = try from(agent, ["action": action, "id": res2["proposal"] as! String, "cwd": repo.path])
            XCTAssertEqual(no["error"] as? String, refusal, action)
        }
    }

    func testProposeChecksThePlanAsAddWouldAndTakesOnlyThePlan() throws {
        try startDaemon()
        let repo = try makeRepo()
        // A plan add refuses, propose refuses the same way.
        let bad = "---\ntitle: X\nafter_mode: sometimes\n---\nDo it.\n"
        let viaAdd = try ctl(["queue", "add", "--file", "-"], in: repo, stdin: bad)
        let viaPropose = try ctl(["queue", "propose", "--file", "-"], in: repo, stdin: bad)
        XCTAssertEqual(viaAdd.code, 1)
        XCTAssertEqual(viaPropose.code, 1)
        XCTAssertEqual(viaPropose.err, viaAdd.err)
        XCTAssertEqual(try proposals(repo).count, 0)
        // Its fields go in its front matter.
        XCTAssertEqual(try ctlError(["queue", "propose", "--title", "T", "x"], in: repo),
                       "Unknown queue propose option: --title (the plan's fields go in its front matter)")
        XCTAssertEqual(try ctlError(["queue", "propose"], in: repo),
                       "queue propose requires the plan: --file plan.md, or - to read it from stdin")
        let client = CortlandIPCClientShim(socket: controlSocketPath)
        let r = client.send(["action": "queue_propose", "text": "x", "title": "T", "cwd": repo.path])
        XCTAssertEqual(r?["error"] as? String,
                       "queue propose takes the plan only (--file plan.md or -): its fields go in its front matter")
        // The verbs.
        XCTAssertEqual(try ctlError(["queue", "proposal"], in: repo),
                       "queue proposal requires add, change or discard and the proposal id (p\u{2026})")
        XCTAssertEqual(try ctlError(["queue", "proposal", "add"], in: repo), "queue proposal add requires the proposal id (p\u{2026})")
        XCTAssertEqual(try ctlError(["queue", "proposal", "discard", "pabcd", "more"], in: repo), "queue proposal discard takes one id")
        XCTAssertEqual(try ctlError(["queue", "proposal", "add", "pabcd", "--bogus"], in: repo),
                       "Unknown queue proposal add option: --bogus")
        XCTAssertEqual(try ctlError(["queue", "proposal", "add", "pabcd"], in: repo),
                       "No proposed plan pabcd (added, discarded or replaced already?)")
        XCTAssertEqual(try ctlError(["queue", "proposal", "add", "pabcd", "--mode", "lazy"], in: repo),
                       "No proposed plan pabcd (added, discarded or replaced already?)")
    }

    // MARK: - The person's Add, Change, Discard

    func testAddTakesTheModeAndLeavesOutASuggestionCortlandDoesntList() throws {
        try startDaemon()
        let repo = try makeRepo()
        let agent = try spawnStandin(cwd: repo)
        let r = try from(agent, ["action": "queue_propose", "text": Self.stackPlan, "cwd": repo.path])
        let id = try XCTUnwrap((r["result"] as? [String: Any])?["proposal"] as? String, "\(r)")
        XCTAssertEqual(try ctlError(["queue", "proposal", "add", id, "--mode", "lazy"], in: repo),
                       "mode is check, signoff or overnight")
        let added = try ctl(["queue", "proposal", "add", id, "--mode", "overnight"], in: repo)
        XCTAssertEqual(added.code, 0, added.err)
        let out = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(added.out.utf8)) as? [String: Any])
        XCTAssertEqual(out["proposal"] as? String, id)
        XCTAssertEqual(out["mode"] as? String, "overnight")
        XCTAssertEqual(out["lead"] as? String, agent.id, "the proposing pane leads what's added from it")
        let ids = try XCTUnwrap(out["items"] as? [String])
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(added.err.contains("Not one of Cortland's choices, so [queue]'s was used instead of the agent's "
            + "suggestion: phase 1's worker sh -c evil --model opus; phase 2's worker sh -c evil --model opus. To run it "
            + "anyway, name it with --worker or --review-by"), added.err)
        // Overnight: ready, review accept, after_mode checks; phase 2 keeps merged.
        let first = itemFile(repo, ids[0]), second = itemFile(repo, ids[1])
        XCTAssertTrue(first.contains("state: ready\n"), first)
        XCTAssertTrue(first.contains("review: accept\n"), first)
        XCTAssertTrue(first.contains("after_mode: checks\n"), first)
        XCTAssertFalse(first.contains("\nworker:"), first)
        XCTAssertTrue(second.contains("after_mode: merged\n"), second)
        XCTAssertTrue(second.contains("lead: \(agent.id)\n"), second)
        // The proposal goes.
        XCTAssertEqual(try proposals(repo).count, 0)
        XCTAssertEqual(try ctlError(["queue", "proposal", "discard", id], in: repo),
                       "No proposed plan \(id) (added, discarded or replaced already?)")
    }

    func testThePersonsOwnProposalTakesTheirFieldsAndHasNoPaneToChange() throws {
        try startDaemon()
        let repo = try makeRepo()
        let sub = repo.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        // From a shell (no pane), by --repo, the plan from stdin.
        let proposed = try ctl(["queue", "--repo", repo.path, "propose", "-"], in: root, stdin: "Tidy the docs folder.\n")
        XCTAssertEqual(proposed.code, 0, proposed.err)
        let p = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(proposed.out.utf8)) as? [String: Any])?["proposal"] as? String)
        XCTAssertEqual(try proposals(sub).first?["pane_open"] as? Bool, false)
        XCTAssertEqual(try ctlError(["queue", "proposal", "change", p, "smaller"], in: sub),
                       "The pane that proposed \(p) is closed: Add it as it is, or Discard it")
        let added = try ctl(["queue", "proposal", "add", p, "--worker", "codex", "--review-by", "claude --model opus",
                             "--review", "suggest", "--after-mode", "merged", "--unsandboxed", "--ready"], in: sub)
        XCTAssertEqual(added.code, 0, added.err)
        let out = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(added.out.utf8)) as? [String: Any])
        let item = try XCTUnwrap(out["id"] as? String)
        XCTAssertEqual(out["state"] as? String, "ready")
        XCTAssertNil(out["lead"])
        let text = itemFile(repo, item)
        for line in ["worker: codex\n", "review_by: claude --model opus\n", "review: suggest\n", "after_mode: merged\n",
                     "sandbox: false\n", "state: ready\n"] {
            XCTAssertTrue(text.contains(line), "\(line) in \(text)")
        }
        // Added ready by the person: what it runs with is approved as it is.
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("config/queue-trust.json").path))
    }

    func testChangeGoesToTheProposingPaneAndDiscardRemovesIt() throws {
        try startDaemon()
        let repo = try makeRepo()
        let agent = try spawnStandin(cwd: repo)
        let tap = try EventTap(ctl: Self.binaryDirectory.appendingPathComponent("cortland-ctl"),
                               socket: controlSocketPath, home: root.path)
        processes.append(tap.process)
        try waitUntil("the tap subscribes") { tap.lines.contains { $0["type"] as? String == "hello" } }
        func queueEvents() -> Int { tap.lines.filter { $0["type"] as? String == "queue" }.count }

        let r = try from(agent, ["action": "queue_propose", "text": "Rename the helper.", "cwd": repo.path])
        let id = try XCTUnwrap((r["result"] as? [String: Any])?["proposal"] as? String, "\(r)")
        try waitUntil("propose's event") { queueEvents() == 1 }
        let changed = try XCTUnwrap(try ctlJSON(["queue", "proposal", "change", id, "use", "a", "shorter", "name"], in: repo)
            as? [String: Any])
        XCTAssertEqual(changed["sent"] as? Bool, true)
        XCTAssertEqual(changed["pane"] as? String, agent.id)
        XCTAssertEqual(try proposals(repo).count, 1, "Change keeps the proposal")
        XCTAssertEqual(try ctlJSON(["queue", "proposal", "discard", id], in: repo) as? [String: AnyHashable],
                       ["proposal": id, "discarded": true])
        try waitUntil("discard's event") { queueEvents() == 2 }
        XCTAssertEqual(try proposals(repo).count, 0)
        XCTAssertEqual(try items(repo).count, 0)
    }

    // MARK: - A stack that can't be fully saved

    /// Its third phase is too long for a cortlandd started with smallFiles.
    private static let longPlan = "---\ntitle: Long\nstack: true\nworker: codex\n---\nShared.\n\n## One\nFirst.\n\n"
        + "## Two\nSecond.\n\n## Three\n" + String(repeating: "A long line of the spec.\n", count: 4000)

    private var trustFile: String { root.appendingPathComponent("config/queue-trust.json").path }

    /// Every file in the repository's queue folder, with its contents.
    private func queueFiles(_ repo: URL) throws -> [String: Data] {
        let dir = URL(fileURLWithPath: Queue.queueDir(repo.path))
        var out: [String: Data] = [:]
        for case let name as String in try XCTUnwrap(FileManager.default.enumerator(atPath: dir.path)) {
            let url = dir.appendingPathComponent(name)
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { out[name] = try Data(contentsOf: url) }
        }
        return out
    }

    /// The save's own error, for an item file of the queue.
    private func assertSaveFailed(_ error: String, _ repo: URL, file: StaticString = #filePath, line: UInt = #line) {
        let prefix = "Couldn't write \(Queue.queueDir(real(repo)))/"
        XCTAssertTrue(error.hasPrefix(prefix) && error.hasSuffix(".md"), error, file: file, line: line)
        XCTAssertTrue(Queue.isItemId(String(error.dropFirst(prefix.count).dropLast(3))), error, file: file, line: line)
    }

    func testAStackWhoseLaterPhaseCantBeSavedLeavesNothing() throws {
        try startDaemon(smallFiles: true)
        let repo = try makeRepo()
        // Already in the queue, drafts: an item and a stack.
        try ctlJSON(["queue", "add", "Fix the README typo."], in: repo)
        XCTAssertEqual(try ctl(["queue", "add", "--file", "-"], in: repo, stdin: "---\ntitle: P\nstack: true\n---\n## A\nx\n## B\ny\n").code, 0)
        let before = try queueFiles(repo)
        XCTAssertEqual(before.count, 4, "\(before.keys)")

        let r = try ctl(["queue", "add", "--ready", "--file", "-"], in: repo, stdin: Self.longPlan)
        XCTAssertEqual(r.code, 1, r.out)
        assertSaveFailed(r.err.trimmingCharacters(in: .whitespacesAndNewlines), repo)
        XCTAssertEqual(try queueFiles(repo), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: trustFile), "a phase was trusted")

        // The same plan with a short third phase is added, and trusted.
        let short = try XCTUnwrap(Self.longPlan.components(separatedBy: "## Three\n").first) + "## Three\nThird.\n"
        let ok = try ctl(["queue", "add", "--ready", "--file", "-"], in: repo, stdin: short)
        XCTAssertEqual(ok.code, 0, ok.err)
        let out = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(ok.out.utf8)) as? [String: Any])
        let trusted = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: trustFile)))
            as? [String: [String: String]])
        XCTAssertEqual(Set(trusted.values.flatMap(\.keys)), Set(try XCTUnwrap(out["items"] as? [String])))
    }

    func testAFileThatCantBeRemovedIsLoggedAndTheErrorStaysTheSaves() throws {
        try startDaemon(smallFiles: true)
        let repo = try makeRepo()
        let dir = Queue.queueDir(repo.path)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // Items can be made in the folder, not removed from it (stacks are in one of their own).
        let chmod = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: ["+a", "everyone deny delete_child", dir])
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)
        defer {
            let undo = try? Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", dir])
            undo?.waitUntilExit()
        }
        let r = try ctl(["queue", "add", "--ready", "--file", "-"], in: repo, stdin: Self.longPlan)
        XCTAssertEqual(r.code, 1, r.out)
        assertSaveFailed(r.err.trimmingCharacters(in: .whitespacesAndNewlines), repo)
        let log = try String(contentsOf: root.appendingPathComponent("Library/Logs/Cortland/cortlandd.log"), encoding: .utf8)
        XCTAssertEqual(log.components(separatedBy: "queue: couldn't remove \(Queue.queueDir(real(repo)))/").count - 1, 2, log)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir + "/stacks"), [], "the stack still goes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trustFile), "a phase was trusted")
    }

    func testAProposalWhoseAddCantBeSavedStaysAndAddsOneStackLater() throws {
        try startDaemon()
        let repo = try makeRepo()
        let proposed = try ctl(["queue", "propose", "-"], in: repo, stdin: Self.longPlan)
        XCTAssertEqual(proposed.code, 0, proposed.err)
        let p = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(proposed.out.utf8)) as? [String: Any])?["proposal"] as? String)
        let before = try queueFiles(repo)
        XCTAssertEqual(before.count, 1, "\(before.keys)")

        func restart(smallFiles: Bool) throws {
            let running = try XCTUnwrap(processes.last)
            running.terminate()
            running.waitUntilExit()
            try startDaemon(smallFiles: smallFiles)
        }
        try restart(smallFiles: true)
        assertSaveFailed(try ctlError(["queue", "proposal", "add", p, "--ready"], in: repo), repo)
        XCTAssertEqual(try queueFiles(repo), before, "only the proposal, unchanged")
        XCTAssertEqual(try proposals(repo).compactMap { $0["id"] as? String }, [p])
        XCTAssertFalse(FileManager.default.fileExists(atPath: trustFile), "a phase was trusted")

        // Saving works again.
        try restart(smallFiles: false)
        let out = try XCTUnwrap(try ctlJSON(["queue", "proposal", "add", p], in: repo) as? [String: Any])
        let stack = try XCTUnwrap(out["stack"] as? String), ids = try XCTUnwrap(out["items"] as? [String])
        XCTAssertEqual(ids.count, 3)
        let dir = Queue.queueDir(repo.path)
        let expected = [Queue.stackPath(dir, stack)] + ids.map { Queue.itemPath(dir, $0) }
        XCTAssertEqual(Set(try queueFiles(repo).keys), Set(expected.map { String($0.dropFirst(dir.count + 1)) }))
        XCTAssertEqual(try proposals(repo).count, 0)
    }

    // MARK: - The panel's model, on the real cortlandd

    @MainActor
    func testThePanelModelShowsProposalsTracksAndTheBadgeFromCortlandd() throws {
        try startDaemon()
        let repo = try makeRepo()
        let agent = try spawnStandin(cwd: repo)
        let socket = controlSocketPath!
        let model = QueuePanelModel(send: { request, reply in
            let data = try? JSONSerialization.data(withJSONObject: request)
            DispatchQueue.global().async {
                var answer: Data?
                if let data, let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let a = CortlandIPCClientShim(socket: socket).send(r) {
                    answer = try? JSONSerialization.data(withJSONObject: a)
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        reply(answer.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
                    }
                }
            }
        }, observeEvents: false)
        model.follow(directory: repo.path, paneId: "")
        var badge: [Int] = []
        model.onAttention = { badge.append($0) }
        func settle(_ what: String, _ condition: () -> Bool) throws {
            let deadline = Date() + 15
            while Date() < deadline {
                if condition() { return }
                RunLoop.main.run(until: Date() + 0.03)
            }
            throw DaemonTestError("timed out waiting until \(what)")
        }
        model.refresh()
        try settle("the empty queue") { model.loaded }
        XCTAssertEqual(model.error, "")
        XCTAssertTrue(model.isEmpty)
        XCTAssertEqual(model.root, real(repo))
        XCTAssertFalse(model.unsandboxed, "cortlandd can sandbox, whatever [sandbox] says")

        _ = try from(agent, ["action": "queue_propose", "text": Self.stackPlan, "cwd": repo.path])
        model.refresh()
        try settle("the proposal") { model.proposals.count == 1 }
        XCTAssertEqual(model.attention, 1, "a proposal counts on the badge")
        XCTAssertEqual(badge.last, 1)

        // Added: a track of two phases, drafts (check mode), nothing on the badge.
        let pid = model.proposals[0]["id"]?.stringValue ?? ""
        var added: QueuePanelModel.Object?
        model.request(["action": "queue_proposal_add", "id": pid, "mode": "check"]) { ok, res, error in
            XCTAssertTrue(ok, error)
            added = res
        }
        try settle("the add") { added != nil }
        model.refresh()
        try settle("the track") { (model.view["tracks"]?.arrayValue ?? []).count == 1 }
        XCTAssertEqual(model.attention, 0)
        let track = try XCTUnwrap(model.view["tracks"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(track["title"]?.stringValue, "Parser rewrite")
        XCTAssertEqual(track["total"]?.intValue, 2)
        let stations = (track["stations"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(stations.map { $0["dot"]?.stringValue }, ["dashed", "dashed"])
        XCTAssertEqual(stations.map { $0["label"]?.stringValue }, ["1 · tokens", "2 · tree"])
        XCTAssertEqual(model.stackItemIds(added?["stack"]?.stringValue ?? "").count, 2)

        // The drawer's record, from queue_show.
        var shown: QueuePanelModel.Object?
        model.show(stations[0]["id"]?.stringValue ?? "") { item, _ in shown = item }
        try settle("queue show") { shown != nil }
        XCTAssertEqual(shown?["spec"]?.stringValue, "Tokenize.\n")
        XCTAssertEqual(shown?["review"]?.stringValue, "suggest")
    }
}

/// The control socket, as the person (no pane), synchronously.
private struct CortlandIPCClientShim {
    let socket: String
    func send(_ r: [String: Any]) -> [String: Any]? { CortlandIPCClient(socketPath: socket).send(r) }
}
