import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest

/// Fix items through the real cortlandd and cortland-ctl (mac-parity.md
/// section 7, phase 5): queue add --fix-of at the end of a stack and after the
/// newest fix of a loose item, fixes of fixes, Mark ready moving a fix up, the
/// comparison by failing test before a fix is added (--test, --distinct,
/// --uncertain, --check; an agent's held, yours added), an open fix holding
/// its stack's (or loose item's) PR in queue_list, and queue retry.
final class QueueFixDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var standin: String!
    private var processes: [Process] = []
    private var clients: [DaemonTestClient] = []

    private static var binaryDirectory: URL {
        Bundle(for: QueueFixDaemonTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-qfix-\(UUID().uuidString.prefix(8))")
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

    private func startDaemon() throws {
        try "[approval]\nmode = \"ask\"\n[verify]\ncommands = [\"true\"]\n".write(toFile: configPath, atomically: true, encoding: .utf8)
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

    @discardableResult
    private func git(_ dir: URL, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A commit on `branch` (checked out, then main again) changing `file`.
    @discardableResult
    private func commit(_ repo: URL, on branch: String, file: String, text: String, subject: String) throws -> String {
        try git(repo, ["checkout", "-q", branch])
        let url = repo.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try git(repo, ["add", file])
        try git(repo, ["commit", "-q", "-m", subject])
        let hash = try git(repo, ["rev-parse", "HEAD"])
        try git(repo, ["checkout", "-q", "main"])
        return hash
    }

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

    private func ctlJSON(_ args: [String], in cwd: URL, stdin: String? = nil, file: StaticString = #filePath,
                         line: UInt = #line) throws -> [String: Any] {
        let r = try ctl(args, in: cwd, stdin: stdin)
        XCTAssertEqual(r.code, 0, "\(args): \(r.err)", file: file, line: line)
        return (try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any]) ?? [:]
    }

    private func ctlError(_ args: [String], in cwd: URL, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let r = try ctl(args, in: cwd)
        XCTAssertEqual(r.code, 1, "\(args) should fail: \(r.out)", file: file, line: line)
        return r.err.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private func stacks(_ repo: URL) throws -> [[String: Any]] {
        let r = try control(["action": "queue_list", "cwd": repo.path])
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        return (r["result"] as? [String: Any])?["stacks"] as? [[String: Any]] ?? []
    }

    private func item(_ repo: URL, _ id: String) -> QueueItem {
        guard case .success(let it) = Queue.loadItem(Queue.queueDir(repo.path), id) else { return QueueItem(id: id) }
        return it
    }

    private func save(_ repo: URL, _ it: QueueItem) {
        guard case .success = Queue.saveItem(Queue.queueDir(repo.path), it) else { return XCTFail("couldn't save \(it.id)") }
    }

    private func stackItems(_ repo: URL, _ sid: String) -> [String] {
        guard case .success(let st) = Queue.loadStack(Queue.queueDir(repo.path), sid) else { return [] }
        return st.items
    }

    private func count(_ repo: URL) -> Int { Queue.loadItems(Queue.queueDir(repo.path)).count }

    /// Accepted by hand: done, on `branch` at its own new commit.
    private func accept(_ repo: URL, _ id: String, branch: String, from: String = "main") throws {
        try git(repo, ["branch", branch, from])
        let hash = try commit(repo, on: branch, file: "\(id).txt", text: "\(id)\n", subject: "Work of \(id)")
        var it = item(repo, id)
        it.state = .done
        it.branch = branch
        it.acceptedCommit = hash
        it.acceptedBy = "you"
        save(repo, it)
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

    private func related(_ o: [String: Any]?) -> [String] {
        ((o?["related"] as? [[String: Any]]) ?? []).map { "\($0["id"] as? String ?? ""):\($0["where"] as? String ?? "")" }
    }

    private let plan = """
    ---
    title: Search
    stack: true
    ---
    ## Phase 1: Parse
    Parse the query.
    ## Phase 2: Sort
    Sort the results.
    ## Phase 3: Page
    Page them.

    """

    // MARK: - --fix-of

    func testAFixGoesAtTheEndOfTheStackFixesNestAndMarkReadyMovesItUp() throws {
        try startDaemon()
        let repo = try makeRepo()
        let added = try ctlJSON(["queue", "add", "-"], in: repo, stdin: plan)
        let sid = try XCTUnwrap(added["stack"] as? String)
        let ids = try XCTUnwrap(added["items"] as? [String])
        let (p1, p2, p3) = (ids[0], ids[1], ids[2])

        // A fix of phase 1: a draft at the end, after phase 3, built on the newest branch.
        let fix = try ctlJSON(["queue", "add", "--fix-of", p1, "The parser drops the last word."], in: repo)
        let f1 = try XCTUnwrap(fix["id"] as? String)
        XCTAssertEqual(fix["state"] as? String, "draft")
        XCTAssertEqual(fix["stack"] as? String, sid)
        XCTAssertEqual(fix["after"] as? [String], [p3])
        XCTAssertNil((fix["checked"] as? [String: Any])?["related"], "nothing like it is known")
        XCTAssertEqual(item(repo, f1).fixOf, p1)
        XCTAssertEqual(item(repo, f1).title, "Fix: Phase 1: Parse")
        XCTAssertEqual(item(repo, p1).fixes, [f1])
        XCTAssertEqual(stackItems(repo, sid), [p1, p2, p3, f1])

        // A fix of that fix: in the stack too, after it.
        let nested = try ctlJSON(["queue", "add", "--fix-of", f1, "--title", "Keep the first word", "It drops the first too."], in: repo)
        let f2 = try XCTUnwrap(nested["id"] as? String)
        XCTAssertEqual(nested["after"] as? [String], [f1])
        XCTAssertEqual(item(repo, f2).fixOf, f1)
        XCTAssertEqual(item(repo, f2).title, "Keep the first word")
        XCTAssertEqual(item(repo, f1).fixes, [f2])
        XCTAssertEqual(stackItems(repo, sid), [p1, p2, p3, f1, f2])

        // Marked ready, the fix moves up: nothing after phase 1 has started, so
        // it runs before phase 2, which then runs after it.
        let ready = try ctlJSON(["queue", "ready", f1], in: repo)
        XCTAssertEqual(ready["ready"] as? [String], [f1])
        let moved = try XCTUnwrap((ready["moved"] as? [[String: String]])?.first)
        XCTAssertEqual(moved, ["id": f1, "fix_of": p1, "before": p2])
        XCTAssertEqual(stackItems(repo, sid), [p1, f1, p2, p3, f2])
        XCTAssertEqual(item(repo, f1).after, [p1])
        XCTAssertEqual(item(repo, p2).after, [f1])
        XCTAssertEqual(item(repo, f2).after, [p3], "what ran after the fix runs after what it did")
        XCTAssertEqual(item(repo, f1).state, .ready)

        // What --fix-of refuses.
        let r = try ctl(["queue", "add", "--fix-of", p1, "-"], in: repo, stdin: plan)
        XCTAssertEqual(r.code, 1)
        XCTAssertEqual(r.err.trimmingCharacters(in: .whitespacesAndNewlines), "--fix-of adds one item, not a stack")
        XCTAssertTrue(try ctlError(["queue", "add", "--fix-of", "qzzzz", "Broken."], in: repo).contains("qzzzz"))
        XCTAssertEqual(try ctlError(["queue", "add", "--test", "ATests::x", "Broken."], in: repo),
                       "--test, --distinct, --uncertain and --check go with --fix-of <id>: they're about a fix item")
        XCTAssertEqual(try ctlError(["queue", "add", "--fix-of", p1, "--distinct", "a", "--uncertain", "b", "Broken."], in: repo),
                       "Give --distinct or --uncertain, not both: either you can tell it's another problem or you can't")
        XCTAssertEqual(try ctlError(["queue", "add", "--fix-of", p1, "--distinct", " ", "Broken."], in: repo),
                       "--distinct needs your reason")
    }

    func testALooseItemsNewFixBuildsOnTheLatestAcceptedFix() throws {
        try startDaemon()
        let repo = try makeRepo()
        let q = try XCTUnwrap(try ctlJSON(["queue", "add", "Search returns results."], in: repo)["id"] as? String)
        try accept(repo, q, branch: "queue/\(q)")
        let a = try XCTUnwrap(try ctlJSON(["queue", "add", "--fix-of", q, "Results are unsorted."], in: repo)["id"] as? String)
        XCTAssertEqual(item(repo, a).after, [q])
        try accept(repo, a, branch: "queue/\(a)", from: "queue/\(q)")
        // The next fix builds on the accepted one, and a fix of it (nested) on that.
        let b = try ctlJSON(["queue", "add", "--fix-of", q, "Results repeat."], in: repo)
        let bid = try XCTUnwrap(b["id"] as? String)
        XCTAssertEqual(b["after"] as? [String], [a])
        XCTAssertNil(b["stack"])
        let c = try ctlJSON(["queue", "add", "--fix-of", a, "Sorting is by the wrong field."], in: repo)
        let cid = try XCTUnwrap(c["id"] as? String)
        XCTAssertEqual(c["after"] as? [String], [bid])
        // Marked ready first, c doesn't wait on the draft b: it goes after the
        // newest accepted fix; b, marked ready after, goes after c.
        let ready = try ctlJSON(["queue", "ready", cid], in: repo)
        XCTAssertNil(ready["moved"])
        XCTAssertEqual(item(repo, cid).after, [a])
        _ = try ctlJSON(["queue", "ready", bid], in: repo)
        XCTAssertEqual(item(repo, bid).after, [cid])
        // The runner would start c from a's branch.
        let all = Queue.loadItems(Queue.queueDir(repo.path))
        let base = Queue.decideBase(item(repo, cid), lookup: { id in all.first { $0.id == id } }, isMerged: { _ in false },
                                    defaultBranch: "main")
        XCTAssertEqual(base.branch, "queue/\(a)")
    }

    // MARK: - Before a fix item is added

    func testAFixIsComparedByFailingTestFirstAnAgentsHeldYoursAdded() throws {
        try startDaemon()
        let repo = try makeRepo()
        let q = try XCTUnwrap(try ctlJSON(["queue", "add", "Search pages its results."], in: repo)["id"] as? String)
        // Yours, with --test: added; nothing known has it.
        let first = try ctlJSON(["queue", "add", "--fix-of", q, "--test", "SearchTests::testEmptyPageShows",
                                 "The empty page is missing."], in: repo)
        let fa = try XCTUnwrap(first["id"] as? String)
        XCTAssertNil((first["checked"] as? [String: Any])?["related"])
        // What couldn't be looked at is said: q has no branch yet.
        XCTAssertEqual((first["checked"] as? [String: Any])?["unchecked"] as? [String],
                       ["which fixes the branch it was found on has (no such branch here yet)"])
        XCTAssertEqual(item(repo, fa).tests, ["SearchTests::testEmptyPageShows"])

        // --check: compared, as JSON, and nothing added.
        let n = count(repo)
        let check = try ctlJSON(["queue", "add", "--fix-of", q, "--check", "SearchTests::testEmptyPageShows fails again."], in: repo)
        XCTAssertEqual(check["held"] as? Bool, true)
        XCTAssertEqual(check["added"] as? Bool, false)
        XCTAssertEqual(related(check), ["\(fa):queued"])
        XCTAssertEqual(((check["related"] as? [[String: Any]])?.first?["tests"] as? [String]), ["SearchTests::testEmptyPageShows"])
        XCTAssertTrue((check["message"] as? String ?? "").hasPrefix("Not added yet: this may be known already.\n- \(fa), a fix of \(q)"),
                      "\(check)")
        XCTAssertEqual(count(repo), n)

        // Yours again, the same test: added all the same, with what was found.
        let yours = try ctlJSON(["queue", "add", "--fix-of", q, "testEmptyPageShows fails: no empty page."], in: repo)
        let fb = try XCTUnwrap(yours["id"] as? String)
        XCTAssertEqual(related(yours["checked"] as? [String: Any]), ["\(fa):queued"])
        XCTAssertFalse(item(repo, fb).body.contains("Checked before it was added"), "yours isn't annotated")

        // An agent's: held, with what has it and what to do; nothing added.
        let pane = try spawnStandin(cwd: repo)
        let spec = "SearchTests::testEmptyPageShows fails: the page is blank."
        var req: [String: Any] = ["action": "queue_add", "cwd": repo.path, "fix_of": q, "text": spec]
        var r = try from(pane, req)
        XCTAssertEqual(r["ok"] as? Bool, false)
        let error = r["error"] as? String ?? ""
        XCTAssertTrue(error.hasPrefix("Not added yet: this may be known already."), error)
        XCTAssertTrue(error.contains("- \(fa), a fix of \(q) (draft, so it's in the queue already): the same test, "
            + "SearchTests::testEmptyPageShows.\n  Its spec: The empty page is missing.\n"),
                      error)
        XCTAssertTrue(error.contains("If it's the same failure with the same cause, leave it to that item."), error)
        XCTAssertTrue(error.contains("--distinct \"<why>\", naming \(fa) and \(fb).")
            || error.contains("--distinct \"<why>\", naming \(fb) and \(fa)."), error)
        XCTAssertEqual(Set(related(r["held"] as? [String: Any])), ["\(fa):queued", "\(fb):queued"])
        XCTAssertEqual(count(repo), n + 1)

        // A reason that leaves one out: still held.
        req["uncertain"] = "Looks like \(fa)'s, can't tell."
        r = try from(pane, req)
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertTrue((r["error"] as? String ?? "").hasPrefix("Not added yet: your reason doesn't say about \(fb), which may be the same."),
                      "\(r)")
        // One that names both: added, a draft, the reason kept in its spec.
        req["uncertain"] = nil
        req["distinct"] = "Not \(fa) or \(fb): the page renders, it's the count that's wrong."
        req["ready"] = true
        r = try from(pane, req)
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        let res = r["result"] as? [String: Any] ?? [:]
        let fc = try XCTUnwrap(res["id"] as? String)
        XCTAssertEqual(res["state"] as? String, "draft")
        XCTAssertEqual(Set(related(res["checked"] as? [String: Any])), ["\(fa):queued", "\(fb):queued"])
        let body = item(repo, fc).body
        XCTAssertTrue(body.hasPrefix(spec + "\n\n## Checked before it was added\n\n- Not a duplicate, says who found it: Not \(fa)"), body)
        XCTAssertTrue(body.contains("- Compared with \(fa) (draft, so it's in the queue already): the same test, "
            + "SearchTests::testEmptyPageShows\n"), body)
        XCTAssertTrue(body.contains("- As of main at "), body)
        XCTAssertEqual(item(repo, fc).fixOf, q)

        // Accepted on main, not on the finder's branch: "fixed upstream". The
        // default branch's own commits that name the test or change the file
        // the spec names are found too.
        try git(repo, ["branch", "queue/\(q)", "main"])
        var owner = item(repo, q)
        owner.branch = "queue/\(q)"
        save(repo, owner)
        let named = try commit(repo, on: "main", file: "src/pager.swift", text: "let pages = 12\n",
                               subject: "Fix testPagerOverflowsAtTwelve")
        let changed = try commit(repo, on: "main", file: "Tests/PagerTests.swift", text: "func testPagerOverflowsAtTwelve() {}\n",
                                 subject: "Add pager tests")
        var accepted = item(repo, fa)
        accepted.state = .done
        accepted.acceptedCommit = named
        accepted.branch = "main"
        save(repo, accepted)
        let upstream = try ctlJSON(["queue", "add", "--fix-of", q, "--check",
                                    "PagerTests::testPagerOverflowsAtTwelve fails; see src/pager.swift."], in: repo)
        XCTAssertEqual(upstream["held"] as? Bool, true)
        let commits = (upstream["commits"] as? [[String: Any]]) ?? []
        XCTAssertEqual(Set(commits.compactMap { $0["commit"] as? String }), [named, changed], "\(upstream)")
        let first2 = try XCTUnwrap(commits.first { $0["commit"] as? String == named })
        XCTAssertEqual(first2["files"] as? [String], ["src/pager.swift"])
        XCTAssertEqual(first2["tests"] as? [String], ["PagerTests::testPagerOverflowsAtTwelve"])
        XCTAssertTrue((upstream["message"] as? String ?? "").contains(
            "\(named.prefix(9)) \u{201C}Fix testPagerOverflowsAtTwelve\u{201D}, on main and not on this branch, names "
                + "PagerTests::testPagerOverflowsAtTwelve and changes src/pager.swift."), "\(upstream)")
        let fixed = try ctlJSON(["queue", "add", "--fix-of", q, "--check", "SearchTests::testEmptyPageShows fails."], in: repo)
        XCTAssertTrue(related(fixed).contains("\(fa):target"), "\(fixed)")
        XCTAssertTrue((fixed["message"] as? String ?? "").contains("accepted and on main, but not on this branch"), "\(fixed)")
    }

    // MARK: - Any open fix holds the stack's PR

    func testAnOpenFixHoldsTheStacksAndTheLooseItemsPR() throws {
        try startDaemon()
        let repo = try makeRepo()
        let added = try ctlJSON(["queue", "add", "-"], in: repo, stdin: plan)
        let sid = try XCTUnwrap(added["stack"] as? String)
        let ids = try XCTUnwrap(added["items"] as? [String])
        // While a phase is open: neither.
        var st = try XCTUnwrap(try stacks(repo).first { $0["id"] as? String == sid })
        XCTAssertNil(st["ready"])
        XCTAssertNil(st["held"])
        try accept(repo, ids[0], branch: "queue/\(ids[0])")
        try accept(repo, ids[1], branch: "queue/\(ids[1])", from: "queue/\(ids[0])")
        try accept(repo, ids[2], branch: "queue/\(ids[2])", from: "queue/\(ids[1])")
        // Every phase accepted: ready, on phase 3's branch.
        st = try XCTUnwrap(try stacks(repo).first { $0["id"] as? String == sid })
        var ready = try XCTUnwrap(st["ready"] as? [String: Any])
        XCTAssertEqual(ready["branch"] as? String, "queue/\(ids[2])")
        XCTAssertEqual(ready["held"] as? Bool, false)
        XCTAssertEqual(ready["exists"] as? Bool, true)
        XCTAssertEqual(ready["merged"] as? Bool, false)

        // A draft fix holds it, a draft included, and says what to do.
        let f = try XCTUnwrap(try ctlJSON(["queue", "add", "--fix-of", ids[0], "Parse quoted words."], in: repo)["id"] as? String)
        st = try XCTUnwrap(try stacks(repo).first { $0["id"] as? String == sid })
        XCTAssertNil(st["ready"])
        let held = try XCTUnwrap(st["held"] as? [String: Any])
        XCTAssertEqual(held["held"] as? Bool, true)
        XCTAssertEqual(held["open_fixes"] as? Int, 1)
        XCTAssertEqual(held["branch"] as? String, "queue/\(ids[2])")
        let fx = try XCTUnwrap((held["fixes"] as? [[String: Any]])?.first)
        XCTAssertEqual(fx["id"] as? String, f)
        XCTAssertEqual(fx["pending"] as? Bool, true)
        XCTAssertEqual(fx["open"] as? Bool, true)
        XCTAssertEqual(fx["reason"] as? String, "A draft fix of \(ids[0]) (Phase 1: Parse), not marked ready: Mark ready to "
            + "run it, or drop it. Until then nothing is published.")
        XCTAssertEqual((held["phases"] as? [[String: Any]])?.map { $0["label"] as? String }, ["1 · Parse", "2 · Sort", "3 · Page"])
        // Ready, it still holds it (no longer pending).
        _ = try ctlJSON(["queue", "ready", f], in: repo)
        st = try XCTUnwrap(try stacks(repo).first { $0["id"] as? String == sid })
        XCTAssertEqual(((st["held"] as? [String: Any])?["fixes"] as? [[String: Any]])?.first?["pending"] as? Bool, nil)
        // Accepted, the stack is ready on the fix's branch.
        try accept(repo, f, branch: "queue/\(f)", from: "queue/\(ids[2])")
        st = try XCTUnwrap(try stacks(repo).first { $0["id"] as? String == sid })
        ready = try XCTUnwrap(st["ready"] as? [String: Any])
        XCTAssertEqual(ready["branch"] as? String, "queue/\(f)")
        XCTAssertEqual(ready["commit"] as? String, item(repo, f).acceptedCommit)

        // A loose item: its own card, held by a fix of a fix as much.
        let q = try XCTUnwrap(try ctlJSON(["queue", "add", "Show the count."], in: repo)["id"] as? String)
        try accept(repo, q, branch: "queue/\(q)")
        var loose = try XCTUnwrap(try stacks(repo).first { $0["id"] as? String == q })
        XCTAssertEqual(loose["loose"] as? Bool, true)
        XCTAssertNotNil(loose["ready"])
        let a = try XCTUnwrap(try ctlJSON(["queue", "add", "--fix-of", q, "Count the hidden ones."], in: repo)["id"] as? String)
        try accept(repo, a, branch: "queue/\(a)", from: "queue/\(q)")
        let deep = try XCTUnwrap(try ctlJSON(["queue", "add", "--fix-of", a, "Not twice."], in: repo)["id"] as? String)
        loose = try XCTUnwrap(try stacks(repo).first { $0["id"] as? String == q })
        XCTAssertNil(loose["ready"])
        let lh = try XCTUnwrap(loose["held"] as? [String: Any])
        XCTAssertEqual(lh["branch"] as? String, "queue/\(a)")
        XCTAssertEqual((lh["fixes"] as? [[String: Any]])?.map { $0["id"] as? String }, [a, deep])
        XCTAssertEqual((lh["phases"] as? [[String: Any]])?.first?["label"] as? String, "Show the count.")
        // Dropped, it holds nothing.
        _ = try ctlJSON(["queue", "drop", deep], in: repo)
        loose = try XCTUnwrap(try stacks(repo).first { $0["id"] as? String == q })
        XCTAssertNotNil(loose["ready"])
        XCTAssertNil(loose["held"])
    }

    // MARK: - Ready for a PR, told once

    /// The `events` stream's stack_ready and loose_ready needs.
    private final class ReadyEvents {
        private let fd: Int32
        private var buffer = Data()
        private(set) var needs: [[String: Any]] = []

        init(_ socketPath: String) throws {
            fd = try DaemonSocket.connect(socketPath)
            let ask = Data("{\"action\":\"events\",\"backlog\":false}\n".utf8)
            _ = ask.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            var subscribed = false
            read(for: 10) { line in
                subscribed = subscribed || line["type"] as? String == "hello"
                return subscribed
            }
            guard subscribed else { throw DaemonTestError("events never said hello") }
        }

        deinit { Darwin.close(fd) }

        private func read(for seconds: TimeInterval, until done: ([String: Any]) -> Bool) {
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let deadline = Date() + seconds
            while Date() < deadline {
                while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = Data(buffer[..<end])
                    buffer = Data(buffer[(end + 1)...])
                    let event = (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? [:]
                    if let n = event["needs"] as? [String: Any], (n["kind"] as? String ?? "").hasSuffix("_ready") { needs.append(n) }
                    if done(event) { return }
                }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, 50) > 0 else { continue }
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n <= 0 { return }
                buffer.append(contentsOf: chunk[..<n])
            }
        }

        /// The `count`th event, once it's there.
        func wait(_ count: Int) throws -> [String: Any] {
            if needs.count < count { read(for: 10) { _ in needs.count >= count } }
            guard needs.count == count, let last = needs.last else {
                throw DaemonTestError("\(needs.count) ready events, not \(count): \(needs)")
            }
            return last
        }

        /// How many there are after long enough for the default branch's lookup.
        func settled() -> Int {
            read(for: 1) { _ in false }
            return needs.count
        }
    }

    /// In review on `branch`, at its own new commit, which it returns.
    @discardableResult
    private func inReview(_ repo: URL, _ id: String, from: String = "main") throws -> String {
        let branch = "queue/\(id)"
        try git(repo, ["branch", branch, from])
        let hash = try commit(repo, on: branch, file: "\(id).txt", text: "\(id)\n", subject: "Work of \(id)")
        var it = item(repo, id)
        it.state = .review
        it.branch = branch
        save(repo, it)
        return hash
    }

    private func act(_ action: String, _ id: String, _ repo: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let r = try control(["action": action, "id": id, "cwd": repo.path])
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)", file: file, line: line)
    }

    func testAStackReadyForItsPRIsToldOncePerBranch() throws {
        try startDaemon()
        let repo = try makeRepo()
        let added = try ctlJSON(["queue", "add", "-"], in: repo, stdin: plan)
        let sid = try XCTUnwrap(added["stack"] as? String)
        let ids = try XCTUnwrap(added["items"] as? [String])
        let window = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        clients.append(window)
        try window.hello()
        try window.send(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)))
        _ = try window.next { if case .windowAttachAck = $0 { return true } else { return nil } }
        let events = try ReadyEvents(controlSocketPath)

        // Not while a phase is open; once the last is accepted, one event.
        try inReview(repo, ids[0])
        try act("queue_accept", ids[0], repo)
        try inReview(repo, ids[1], from: "queue/\(ids[0])")
        try act("queue_accept", ids[1], repo)
        XCTAssertEqual(events.settled(), 0)
        try inReview(repo, ids[2], from: "queue/\(ids[1])")
        try act("queue_accept", ids[2], repo)
        var e = try events.wait(1)
        XCTAssertEqual(e["kind"] as? String, "stack_ready")
        XCTAssertEqual(e["id"] as? String, sid)
        XCTAssertEqual(e["stack"] as? String, sid)
        XCTAssertEqual(e["title"] as? String, "Search")
        XCTAssertEqual(e["state"] as? String, "done")
        XCTAssertEqual(e["branch"] as? String, "queue/\(ids[2])")
        XCTAssertEqual(e["base"] as? String, "main")
        XCTAssertEqual(e["open_fixes"] as? Int, 0)
        XCTAssertEqual(e["repo"] as? String, "repo")
        XCTAssertEqual(e["reason"] as? String, "Every phase is accepted: queue/\(ids[2]) onto main for one PR.")
        XCTAssertEqual(events.settled(), 1)
        // The window has it too, for its notification.
        let kind = try window.next { message -> String? in
            if case .stateEvent(let event) = message { return event["needs"]?.objectValue?["kind"]?.stringValue }
            return nil
        }
        XCTAssertEqual(kind, "stack_ready")

        // Accepting it again changes nothing, and neither does dropping a phase
        // whose branch isn't the stack's: ready on the same branch as before.
        XCTAssertEqual(try control(["action": "queue_accept", "id": ids[2], "cwd": repo.path])["ok"] as? Bool, false)
        try act("queue_drop", ids[0], repo)
        XCTAssertEqual(events.settled(), 1)

        // A draft fix holds the stack, so accepting another fix says nothing;
        // once the draft is accepted too, it's ready on that one's branch.
        let f1 = try XCTUnwrap(try ctlJSON(["queue", "add", "--fix-of", ids[1], "Parse quoted words."], in: repo)["id"] as? String)
        let f2 = try XCTUnwrap(try ctlJSON(["queue", "add", "--fix-of", ids[2], "Count the pages."], in: repo)["id"] as? String)
        try inReview(repo, f1, from: "queue/\(ids[2])")
        try act("queue_accept", f1, repo)
        XCTAssertEqual(events.settled(), 1, "\(f2) is still a draft")
        try inReview(repo, f2, from: "queue/\(f1)")
        try act("queue_accept", f2, repo)
        e = try events.wait(2)
        XCTAssertEqual(e["branch"] as? String, "queue/\(f2)")
        XCTAssertEqual(e["reason"] as? String, "Every phase and fix is accepted: queue/\(f2) onto main for one PR.")

        // Dismissed on that branch: dropping one more fix leaves it ready there, untold.
        try act("queue_stack_dismiss", sid, repo)
        let f3 = try XCTUnwrap(try ctlJSON(["queue", "add", "--fix-of", ids[2], "Name the pages."], in: repo)["id"] as? String)
        try act("queue_drop", f3, repo)
        XCTAssertEqual(events.settled(), 2)
        XCTAssertNotNil(try stacks(repo).first { $0["id"] as? String == sid }?["ready"], "it is ready")
    }

    /// Linux's queueLooseReadyNotifiesAcrossFixChain.
    func testALooseItemReadyForItsPRIsToldAcrossItsFixes() throws {
        try startDaemon()
        let repo = try makeRepo()
        let events = try ReadyEvents(controlSocketPath)
        func fix(of id: String, _ text: String) throws -> String {
            try XCTUnwrap(try ctlJSON(["queue", "add", "--fix-of", id, text], in: repo)["id"] as? String)
        }
        let q = try XCTUnwrap(try ctlJSON(["queue", "add", "--title", "Install lifecycle", "Install it."], in: repo)["id"] as? String)
        let c0 = try inReview(repo, q)
        try act("queue_accept", q, repo)
        var e = try events.wait(1)
        XCTAssertEqual(e["kind"] as? String, "loose_ready")
        XCTAssertEqual(e["id"] as? String, q)
        XCTAssertEqual(e["title"] as? String, "Install lifecycle")
        XCTAssertEqual(e["state"] as? String, "done")
        XCTAssertEqual(e["branch"] as? String, "queue/\(q)")
        XCTAssertEqual(e["commit"] as? String, c0)
        XCTAssertEqual(e["base"] as? String, "main")
        XCTAssertEqual(e["pr_url"] as? String, "")
        XCTAssertEqual(e["reason"] as? String, "Accepted: queue/\(q) onto main for a PR.")

        // A fix of a fix, with another still open: held, nothing to tell.
        let a = try fix(of: q, "Handle spaces.")
        let b = try fix(of: a, "Handle tabs.")
        let x = try fix(of: a, "Handle newlines.")
        try inReview(repo, a, from: "queue/\(q)")
        try act("queue_accept", a, repo)
        let cb = try inReview(repo, b, from: "queue/\(a)")
        try act("queue_accept", b, repo)
        XCTAssertEqual(events.settled(), 1)
        // Dropping the open one frees it: one event, for the loose item.
        try act("queue_drop", x, repo)
        e = try events.wait(2)
        XCTAssertEqual(e["id"] as? String, q)
        XCTAssertEqual(e["branch"] as? String, "queue/\(b)")
        XCTAssertEqual(e["commit"] as? String, cb)
        XCTAssertEqual(events.settled(), 2)

        // Three deep: told again at the new commit.
        let d = try fix(of: b, "Handle quotes.")
        let cd = try inReview(repo, d, from: "queue/\(b)")
        try act("queue_accept", d, repo)
        e = try events.wait(3)
        XCTAssertEqual(e["id"] as? String, q)
        XCTAssertEqual(e["commit"] as? String, cd)

        // Dismissed there: a dropped fix leaves it ready, untold.
        try act("queue_stack_dismiss", q, repo)
        try act("queue_drop", try fix(of: d, "Handle slashes."), repo)
        XCTAssertEqual(events.settled(), 3)

        // Its PR has that commit: untold. A fix past it: told, to push.
        var it = item(repo, q)
        it.prDismissed = ""
        it.prDismissedCommit = ""
        it.prUrl = "https://github.com/o/r/pull/56"
        it.prBranch = "queue/\(q)"
        it.prPushed = "queue/\(d)"
        it.publishedCommit = cd
        save(repo, it)
        try act("queue_drop", try fix(of: d, "Handle colons."), repo)
        XCTAssertEqual(events.settled(), 3)
        let g = try fix(of: d, "Handle commas.")
        let cg = try inReview(repo, g, from: "queue/\(d)")
        try act("queue_accept", g, repo)
        e = try events.wait(4)
        XCTAssertEqual(e["pr_url"] as? String, "https://github.com/o/r/pull/56")
        XCTAssertEqual(e["reason"] as? String, "\(g) accepted since PR #56 was published: Update PR moves it to \(cg.prefix(7)).")
        XCTAssertEqual(events.settled(), 4)
    }

    // MARK: - queue retry

    func testRetryStartsAFreshRun() throws {
        try startDaemon()
        let repo = try makeRepo()
        let q = try XCTUnwrap(try ctlJSON(["queue", "add", "Search pages its results."], in: repo)["id"] as? String)
        XCTAssertEqual(try ctlError(["queue", "retry", q], in: repo), "can't retry an item that's draft")
        var it = item(repo, q)
        it.state = .review
        it.branch = "queue/\(q)-old"
        it.reason = "worker exited"
        it.verdict = "accept"
        save(repo, it)
        try FileManager.default.createDirectory(atPath: Queue.queueDir(repo.path) + "/reports", withIntermediateDirectories: true)
        try "[]".write(toFile: Queue.reviewsPath(Queue.queueDir(repo.path), q), atomically: true, encoding: .utf8)
        let r = try ctlJSON(["queue", "retry", q, "--unsandboxed"], in: repo)
        XCTAssertEqual(r["state"] as? String, "ready")
        XCTAssertEqual(r["sandbox"] as? Bool, false)
        it = item(repo, q)
        XCTAssertEqual(it.state, .ready)
        XCTAssertEqual(it.branch, "")
        XCTAssertEqual(it.reason, "")
        XCTAssertEqual(it.verdict, "")
        XCTAssertFalse(it.sandbox)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Queue.reviewsPath(Queue.queueDir(repo.path), q)))
        XCTAssertEqual(try ctlError(["queue", "retry", q, "--fast"], in: repo), "queue retry supports only --unsandboxed")
        // Not from an agent's pane.
        let pane = try spawnStandin(cwd: repo)
        let refused = try from(pane, ["action": "queue_retry", "cwd": repo.path, "id": q])
        XCTAssertEqual(refused["ok"] as? Bool, false)
        XCTAssertTrue((refused["error"] as? String ?? "").hasPrefix("Not from an agent's pane"), "\(refused)")
    }
}
