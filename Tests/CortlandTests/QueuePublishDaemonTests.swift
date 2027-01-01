import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandTelemetryCore
import Darwin
import Foundation
import XCTest
@testable import Cortland

/// Publishing through the real cortlandd and cortland-ctl (mac-parity.md
/// section 7, phase 6), with origin a bare repository on disk and a fake gh
/// on cortlandd's PATH (no network): Open PR and Update PR from a Ready for
/// PR card (never a merge), an open fix holding it, the conflict check before
/// a push, queue check-merge, following the PR until it merges (a squash merge
/// releasing an after_mode: merged item), Fix with an agent for a conflict or
/// failed CI, and queue integration and queue audit.
final class QueuePublishDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var ghDir: URL!
    private var origin: URL!
    private var processes: [Process] = []

    private static var binaryDirectory: URL {
        Bundle(for: QueuePublishDaemonTests.self).bundleURL.deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-qpub-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config/config.toml").path
        try FileManager.default.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        ghDir = root.appendingPathComponent("gh")
        try FileManager.default.createDirectory(at: ghDir.appendingPathComponent("bin"), withIntermediateDirectories: true)
        origin = root.appendingPathComponent("origin.git")
        let script = Self.fakeGh.replacingOccurrences(of: "@STATE@", with: ghDir.path)
            .replacingOccurrences(of: "@ORIGIN@", with: origin.path)
        let gh = ghDir.appendingPathComponent("bin/gh")
        try script.write(to: gh, atomically: true, encoding: .utf8)
        chmod(gh.path, 0o755)
        try "[]".write(to: ghDir.appendingPathComponent("prs.json"), atomically: true, encoding: .utf8)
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
        for p in processes where p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        processes = []
        try? FileManager.default.removeItem(at: root)
    }

    /// GitHub as far as the queue asks it: `pr view` and `pr create` from
    /// prs.json (a PR's head commit is origin's, unless `frozen`), `run view`
    /// prints joblog, `api` a recorded answer (the path's file), `run rerun`
    /// and `update-branch` succeed unless there's a refusal (the merge is updateOnGitHub's). Every call is logged; anything else fails.
    /// A `hold-log` or `hold-update` file keeps `run view` or `update-branch` waiting (8 s at most).
    private static let fakeGh = #"""
#!/usr/bin/python3
import json, os, subprocess, sys, time
D = "@STATE@"
ORIGIN = "@ORIGIN@"
args = sys.argv[1:]
with open(os.path.join(D, "log"), "a") as f:
    f.write(json.dumps(args) + "\n")
path = os.path.join(D, "prs.json")
with open(path) as f:
    prs = json.load(f)
def save():
    with open(path + ".tmp", "w") as f:
        json.dump(prs, f)
    os.replace(path + ".tmp", path)
def head_of(b):
    out = subprocess.run(["/usr/bin/git", "ls-remote", "--heads", ORIGIN, "refs/heads/" + b],
                         capture_output=True, text=True).stdout
    return out.split("\t")[0] if out else ""
def find(ref):
    for p in prs:
        if p["url"] == ref or str(p["number"]) == ref or (p["headRefName"] == ref and p["state"] == "OPEN"):
            return p
    return None
if args[:2] == ["pr", "view"]:
    p = find(args[2])
    if p is None:
        sys.stderr.write('no pull requests found for branch "%s"\n' % args[2])
        sys.exit(1)
    o = dict(p)
    if not o.get("frozen"):
        o["headRefOid"] = head_of(o["headRefName"])
    print(json.dumps(o))
    sys.exit(0)
if args[:2] == ["pr", "create"]:
    a = lambda k: args[args.index(k) + 1]
    n = len(prs) + 1
    url = "https://github.com/o/r/pull/%d" % n
    prs.append({"url": url, "number": n, "state": "OPEN", "headRefName": a("--head"), "baseRefName": a("--base"),
                "isCrossRepository": False, "mergeCommit": None, "statusCheckRollup": [],
                "title": a("--title"), "body": a("--body")})
    save()
    print(url)
    sys.exit(0)
def held(name):
    for _ in range(160):
        if not os.path.exists(os.path.join(D, "hold-" + name)):
            return
        time.sleep(0.05)
if args[:2] == ["run", "view"]:
    held("log")
    with open(os.path.join(D, "joblog")) as f:
        sys.stdout.write(f.read())
    sys.exit(0)
if args[:1] == ["api"] and args[3].endswith("/update-branch"):
    held("update")
    refusal = os.path.join(D, "refusal-update")
    if os.path.exists(refusal):
        with open(refusal) as f:
            sys.stderr.write(f.read())
        sys.exit(1)
    print('{"message":"Updating pull request branch."}')
    sys.exit(0)
if args[:1] == ["api"]:
    answer = os.path.join(D, args[3].replace("/", "_"))
    if os.path.exists(answer):
        with open(answer) as f:
            sys.stdout.write(f.read())
        sys.exit(0)
    sys.stderr.write("gh: Resource not accessible by personal access token (HTTP 403)\n")
    sys.exit(1)
if args[:2] == ["run", "rerun"]:
    refusal = os.path.join(D, "refusal-" + args[2])
    if os.path.exists(refusal):
        with open(refusal) as f:
            sys.stderr.write(f.read())
        sys.exit(1)
    sys.exit(0)
sys.stderr.write("fake gh: not supported: %s\n" % args)
sys.exit(1)
"""#

    // MARK: - Helpers

    @discardableResult
    private func startDaemon(prPace: String = "1", extra: [String: String] = [:], takeover: Bool = false) throws -> Process {
        try "[approval]\nmode = \"ask\"\n[verify]\ncommands = [\"true\"]\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        p.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath,
                       "--idle-timeout", "60000"] + (takeover ? ["--takeover"] : [])
        p.environment = ["HOME": root.path, "PATH": ghDir.appendingPathComponent("bin").path + ":/usr/bin:/bin",
                         "CORTLANDD_PR_PACE": prPace].merging(extra) { $1 }
        p.currentDirectoryURL = root
        p.standardError = FileHandle.nullDevice
        try p.run()
        processes.append(p)
        try waitUntil("cortlandd listens") {
            DaemonSocket.isControlSocketAlive(self.socketPath) && DaemonSocket.isControlSocketAlive(self.controlSocketPath)
        }
        return p
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(50_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    /// The repository, its origin (bare, on disk) with main pushed.
    private func makeRepo() throws -> URL {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(root, ["init", "-q", "--bare", "-b", "main", origin.path])
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"],
                     ["remote", "add", "origin", origin.path]] {
            try git(repo, args)
        }
        try "hello\n".write(to: repo.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        try git(repo, ["add", "README.txt"])
        try git(repo, ["commit", "-q", "-m", "init"])
        try git(repo, ["push", "-q", "origin", "main"])
        try git(repo, ["fetch", "-q", "origin"])
        return repo
    }

    @discardableResult
    private func git(_ dir: URL, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path] + args
        p.environment = ["HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// git fetch origin, again while cortlandd's own fetch holds the ref's lock.
    private func fetch(_ repo: URL) throws {
        for _ in 0..<50 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo.path, "fetch", "-q", "origin"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus == 0 { return }
            usleep(100_000)
        }
        XCTFail("git fetch origin kept failing")
    }

    /// A commit on `branch` (checked out, then main again) changing `file`.
    @discardableResult
    private func commit(_ repo: URL, on branch: String, file: String, text: String, subject: String) throws -> String {
        try git(repo, ["checkout", "-q", branch])
        let url = repo.appendingPathComponent(file)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try git(repo, ["add", file])
        try git(repo, ["commit", "-q", "-m", subject])
        let hash = try git(repo, ["rev-parse", "HEAD"])
        try git(repo, ["checkout", "-q", "main"])
        return hash
    }

    /// Someone else's commit on origin's main, made in a clone of its own.
    @discardableResult
    private func pushToOriginMain(file: String, text: String) throws -> String {
        let other = root.appendingPathComponent("other-\(UUID().uuidString.prefix(6))")
        try git(root, ["clone", "-q", origin.path, other.path])
        for args in [["config", "user.email", "o@example.com"], ["config", "user.name", "O"]] { try git(other, args) }
        try text.write(to: other.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try git(other, ["add", file])
        try git(other, ["commit", "-q", "-m", "Elsewhere: \(file)"])
        try git(other, ["push", "-q", "origin", "main"])
        return try git(other, ["rev-parse", "HEAD"])
    }

    /// GitHub squash-merges `branch` into main: one new commit on origin's
    /// main with the branch's changes, none of its commits. Its merge commit.
    private func squashMerge(_ branch: String) throws -> String {
        let other = root.appendingPathComponent("squash-\(UUID().uuidString.prefix(6))")
        try git(root, ["clone", "-q", origin.path, other.path])
        for args in [["config", "user.email", "g@example.com"], ["config", "user.name", "G"]] { try git(other, args) }
        try git(other, ["merge", "-q", "--squash", "origin/" + branch])
        try git(other, ["commit", "-q", "-m", "Squashed \(branch)"])
        try git(other, ["push", "-q", "origin", "main"])
        return try git(other, ["rev-parse", "HEAD"])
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

    private func ctlJSON(_ args: [String], in cwd: URL, file: StaticString = #filePath, line: UInt = #line) throws -> Any {
        let r = try ctl(args, in: cwd)
        XCTAssertEqual(r.code, 0, "\(args): \(r.err)", file: file, line: line)
        return (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) ?? [:]
    }

    /// A control request as is, its whole reply.
    private func control(_ request: [String: Any], timeout: TimeInterval = 30) throws -> [String: Any] {
        let fd = try DaemonSocket.connect(controlSocketPath)
        defer { Darwin.close(fd) }
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(UInt8(ascii: "\n"))
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let deadline = Date() + timeout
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

    private func list(_ repo: URL, refresh: Bool = false) throws -> [String: Any] {
        var req: [String: Any] = ["action": "queue_list", "cwd": repo.path]
        if refresh { req["refresh"] = true }
        let r = try control(req)
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        return r["result"] as? [String: Any] ?? [:]
    }

    private func card(_ repo: URL, _ id: String, refresh: Bool = false) throws -> [String: Any]? {
        let stacks = try list(repo, refresh: refresh)["stacks"] as? [[String: Any]] ?? []
        return stacks.first { $0["id"] as? String == id }
    }

    private func item(_ repo: URL, _ id: String) -> QueueItem {
        guard case .success(let it) = Queue.loadItem(Queue.queueDir(repo.path), id) else { return QueueItem(id: id) }
        return it
    }

    private func itemFile(_ repo: URL, _ id: String) -> String {
        (try? String(contentsOfFile: (Queue.queueDir(repo.path) as NSString).appendingPathComponent(id + ".md"), encoding: .utf8)) ?? ""
    }

    private func save(_ repo: URL, _ it: QueueItem) {
        guard case .success = Queue.saveItem(Queue.queueDir(repo.path), it) else { return XCTFail("couldn't save \(it.id)") }
    }

    /// A loose item, accepted by hand: done, on its own branch at a commit
    /// changing `file`. Its id and accepted commit.
    private func acceptedLoose(_ repo: URL, title: String, file: String, text: String) throws -> (id: String, branch: String, commit: String) {
        let added = try ctlJSON(["queue", "add", "--title", title, "Make \(file) say what it should."], in: repo) as? [String: Any]
        let id = try XCTUnwrap(added?["id"] as? String)
        let branch = "queue/\(id)-work"
        try git(repo, ["branch", branch, "main"])
        let hash = try commit(repo, on: branch, file: file, text: text, subject: "Work of \(id)")
        var it = item(repo, id)
        it.state = .done
        it.branch = branch
        it.acceptedCommit = hash
        it.acceptedBy = "you"
        save(repo, it)
        return (id, branch, hash)
    }

    private func ghCalls() -> [[String]] {
        let text = (try? String(contentsOf: ghDir.appendingPathComponent("log"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String] }
    }

    private func editPrs(_ change: (inout [[String: Any]]) -> Void) throws {
        let path = ghDir.appendingPathComponent("prs.json")
        var prs = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [[String: Any]] ?? []
        change(&prs)
        let tmp = ghDir.appendingPathComponent("prs.json.tmp")
        try JSONSerialization.data(withJSONObject: prs).write(to: tmp)
        _ = rename(tmp.path, path.path)
    }

    private func originHead(_ branch: String) throws -> String {
        let out = try git(root, ["ls-remote", "--heads", origin.path, "refs/heads/" + branch])
        return String(out.split(separator: "\t").first ?? "")
    }

    // MARK: - Open PR and Update PR

    func testTheCardsEvidenceCountAgreesWithQueueShowsList() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let folder = Queue.evidenceDir(Queue.queueDir(repo.path), a.id)
        let fm = FileManager.default
        try fm.createDirectory(atPath: folder + "/sub", withIntermediateDirectories: true)
        for name in ["a.png", "b.txt", "sub/c.log"] { try "x".write(toFile: folder + "/" + name, atomically: true, encoding: .utf8) }
        try fm.createSymbolicLink(atPath: folder + "/link.txt", withDestinationPath: folder + "/b.txt")
        let ready = try XCTUnwrap(try card(repo, a.id, refresh: true)?["ready"] as? [String: Any])
        let shown = try XCTUnwrap(try ctlJSON(["queue", "show", a.id], in: repo) as? [String: Any])
        let files = try XCTUnwrap(shown["evidence"] as? [[String: Any]], "\(shown)")
        XCTAssertEqual(files.map { $0["name"] as? String }, ["a.png", "b.txt", "sub/c.log"])
        XCTAssertEqual(ready["evidence"] as? Int, files.count)
        let phases = ready["phases"] as? [[String: Any]] ?? []
        XCTAssertEqual(phases.first { $0["id"] as? String == a.id }?["evidence"] as? Int, files.count, "\(phases)")
    }

    func testOpenPrPushesTheAcceptedCommitCreatesItsPrAndPushToPrOnlyGoesForward() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")

        // The Ready for PR card: what git and origin say of it.
        let before = try XCTUnwrap(try card(repo, a.id), "the loose item's card")
        let ready = try XCTUnwrap(before["ready"] as? [String: Any])
        XCTAssertEqual(ready["pushed"] as? Bool, false)
        XCTAssertEqual(ready["pr_base"] as? String, "main")
        XCTAssertEqual(ready["behind"] as? Int, 0)
        XCTAssertEqual(ready["behind_text"] as? String, "behind main by 0")
        XCTAssertEqual(ready["diff"] as? String, "+1 \u{2212}0")
        XCTAssertEqual(ready["evidence"] as? Int, 0)
        let view = try XCTUnwrap(before["integration"] as? [String: Any])
        XCTAssertEqual(view["status"] as? String, "not_published")
        XCTAssertEqual(view["next_action"] as? String, "open_pr")

        // The preview checks everything and pushes nothing.
        let preview = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id, "preview": true])
        XCTAssertEqual(preview["ok"] as? Bool, true, "\(preview)")
        let pv = preview["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(pv["plan"] as? String, "push_and_create_pr")
        XCTAssertEqual(pv["remote_head"] as? String, "")
        XCTAssertEqual(try originHead(a.branch), "", "a preview pushes nothing")

        // A preview that origin moved since is refused.
        let moved = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id, "expect_remote": "0123456",
                                 "expect_commit": a.commit])
        XCTAssertEqual(moved["ok"] as? Bool, false)
        XCTAssertTrue((moved["error"] as? String ?? "").contains("moved since the preview"), "\(moved)")

        // Open PR: the accepted commit pushed, the PR created, both recorded.
        let opened = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id, "expect_remote": "",
                                  "expect_commit": a.commit, "expect_base": "main"])
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        let res = opened["result"] as? [String: Any] ?? [:]
        let url = try XCTUnwrap(res["url"] as? String)
        XCTAssertEqual(url, "https://github.com/o/r/pull/1")
        XCTAssertEqual(res["existing"] as? Bool, false)
        XCTAssertEqual(res["pushed"] as? Bool, true)
        XCTAssertEqual(res["published"] as? String, a.commit)
        XCTAssertEqual(try originHead(a.branch), a.commit)
        let recorded = item(repo, a.id)
        XCTAssertEqual(recorded.prUrl, url)
        XCTAssertEqual(recorded.prBranch, a.branch)
        XCTAssertEqual(recorded.publishedCommit, a.commit)
        let create = try XCTUnwrap(ghCalls().first { $0.prefix(2) == ["pr", "create"] })
        XCTAssertEqual(create[create.firstIndex(of: "--base")! + 1], "main")
        XCTAssertEqual(create[create.firstIndex(of: "--head")! + 1], a.branch)
        XCTAssertEqual(create[create.firstIndex(of: "--title")! + 1], "Greeting")

        // Opened again: the same PR, nothing pushed.
        let again = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(again["ok"] as? Bool, true, "\(again)")
        XCTAssertEqual((again["result"] as? [String: Any])?["plan"] as? String, "none")
        XCTAssertEqual((again["result"] as? [String: Any])?["url"] as? String, url)
        XCTAssertEqual(ghCalls().filter { $0.prefix(2) == ["pr", "create"] }.count, 1)

        // A fix accepted on top: Update PR fast-forwards the PR's branch.
        let fixed = try commit(repo, on: a.branch, file: "greet.txt", text: "hello\n", subject: "Fix")
        let added = try ctlJSON(["queue", "add", "--fix-of", a.id, "Say hello."], in: repo) as? [String: Any]
        var fix = item(repo, try XCTUnwrap(added?["id"] as? String))
        fix.state = .done
        fix.branch = a.branch
        fix.acceptedCommit = fixed
        fix.acceptedBy = "you"
        save(repo, fix)
        let pushed = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(pushed["ok"] as? Bool, true, "\(pushed)")
        let pr = pushed["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(pr["plan"] as? String, "update")
        XCTAssertEqual(pr["existing"] as? Bool, true)
        XCTAssertEqual(pr["published"] as? String, fixed)
        XCTAssertEqual(try originHead(a.branch), fixed)
        XCTAssertEqual(item(repo, a.id).publishedCommit, fixed)

        // Someone else pushed to the PR's branch: Update PR won't build on it.
        let elsewhere = root.appendingPathComponent("elsewhere")
        try git(root, ["clone", "-q", "-b", a.branch, origin.path, elsewhere.path])
        for args in [["config", "user.email", "o@example.com"], ["config", "user.name", "O"]] { try git(elsewhere, args) }
        try "theirs\n".write(to: elsewhere.appendingPathComponent("theirs.txt"), atomically: true, encoding: .utf8)
        try git(elsewhere, ["add", "theirs.txt"])
        try git(elsewhere, ["commit", "-q", "-m", "Theirs"])
        try git(elsewhere, ["push", "-q", "origin", a.branch])
        let theirs = try git(elsewhere, ["rev-parse", "HEAD"])
        let refused = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(refused["ok"] as? Bool, false)
        XCTAssertTrue((refused["error"] as? String ?? "").contains("has commits"), "\(refused)")
        XCTAssertEqual(try originHead(a.branch), theirs, "origin's branch is as they left it")

        // Cortland never merges.
        XCTAssertFalse(ghCalls().contains { $0.contains("merge") }, "\(ghCalls())")
    }

    func testAForeignPushIsPreviewedThenUpdatePrGoesWithWhatItShowed() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        XCTAssertEqual(try updatePr(repo, a.id, a.commit)["ok"] as? Bool, true)

        // Someone else pushed to the PR's branch, and what's accepted now has it.
        let elsewhere = root.appendingPathComponent("elsewhere")
        try git(root, ["clone", "-q", "-b", a.branch, origin.path, elsewhere.path])
        for args in [["config", "user.email", "o@example.com"], ["config", "user.name", "O"]] { try git(elsewhere, args) }
        try "theirs\n".write(to: elsewhere.appendingPathComponent("theirs.txt"), atomically: true, encoding: .utf8)
        try git(elsewhere, ["add", "theirs.txt"])
        try git(elsewhere, ["commit", "-q", "-m", "Theirs"])
        try git(elsewhere, ["push", "-q", "origin", a.branch])
        let theirs = try git(elsewhere, ["rev-parse", "HEAD"])
        try fetch(repo)
        try git(repo, ["branch", "-f", a.branch, theirs])
        let mine = try commit(repo, on: a.branch, file: "greet.txt", text: "hello\n", subject: "On top")
        var it = item(repo, a.id)
        it.acceptedCommit = mine
        save(repo, it)

        let next = try nextStep(repo, a.id)
        XCTAssertEqual(next["action"] as? String, "preview_push", "\(next)")
        XCTAssertTrue(error(try updatePr(repo, a.id, mine)).contains("preview the update"))
        XCTAssertEqual(try originHead(a.branch), theirs)

        // What the card sends: the preview, which pushes nothing.
        var request: [String: Any] = ["action": "queue_stack_pr", "cwd": repo.path, "id": a.id, "expect_commit": mine,
                                      "expect_base": "main"]
        let preview = try control(request.merging(["preview": true]) { $1 })
        let shown = try XCTUnwrap(preview["result"] as? [String: Any], "\(preview)")
        XCTAssertEqual(shown["remote_head"] as? String, theirs)
        XCTAssertTrue((shown["foreign_note"] as? String ?? "").contains("someone else pushed to it"), "\(shown)")
        XCTAssertEqual(try originHead(a.branch), theirs, "a preview pushes nothing")

        // Then Update PR, with what the preview showed.
        request["expect_remote"] = shown["remote_head"]
        let pushed = try control(request)
        XCTAssertEqual(pushed["ok"] as? Bool, true, "\(pushed)")
        XCTAssertEqual(try originHead(a.branch), mine)
        XCTAssertEqual(item(repo, a.id).publishedCommit, mine)
    }

    /// A pre-push hook that takes `seconds`, marking its start; nil for none.
    private func prePush(_ repo: URL, seconds: Int?) throws {
        try prePush(repo, waiting: seconds.map { "sleep \($0)" })
    }

    private var hookRelease: URL { root.appendingPathComponent("hook-release") }

    /// A pre-push hook that holds the push until `hookRelease` exists (20 s at
    /// most, so a failed test leaves no hook behind).
    private func prePushHeld(_ repo: URL) throws {
        try prePush(repo, waiting: "i=0; while [ ! -e '\(hookRelease.path)' ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i+1)); done")
    }

    private func prePush(_ repo: URL, waiting: String?) throws {
        let hook = repo.appendingPathComponent(".git/hooks/pre-push")
        try? FileManager.default.removeItem(at: hook)
        guard let waiting else { return }
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\ntouch '\(root.path)/hook-started'\n\(waiting)\n".write(to: hook, atomically: true, encoding: .utf8)
        chmod(hook.path, 0o755)
    }

    func testAPushOverItsLimitFailsSayingHowLongItWaited() throws {
        try startDaemon(extra: ["CORTLANDD_PUSH_TIMEOUT_MS": "2000"])
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        // Open PR, then Update PR.
        try prePush(repo, seconds: 6)
        XCTAssertTrue(error(try updatePr(repo, a.id, a.commit)).contains("git push timed out after 2 s"))
        XCTAssertEqual(try originHead(a.branch), "")
        try prePush(repo, seconds: nil)
        XCTAssertEqual(try updatePr(repo, a.id, a.commit)["ok"] as? Bool, true)
        XCTAssertEqual(try originHead(a.branch), a.commit)

        let more = try commit(repo, on: a.branch, file: "greet.txt", text: "hello\n", subject: "More")
        var it = item(repo, a.id)
        it.acceptedCommit = more
        save(repo, it)
        try prePush(repo, seconds: 6)
        XCTAssertTrue(error(try updatePr(repo, a.id, more)).contains("git push timed out after 2 s"))
        XCTAssertEqual(try originHead(a.branch), a.commit)
        try prePush(repo, seconds: nil)
        XCTAssertEqual(try updatePr(repo, a.id, more)["ok"] as? Bool, true)
        XCTAssertEqual(try originHead(a.branch), more)
    }

    /// Quitting, and handing over to a newer build, while a push's hook runs:
    /// the push finishes, and the next cortlandd doesn't wait for it.
    func testACortlanddThatStopsMidPushLetsItFinish() throws {
        for takeover in [false, true] {
            let old = try startDaemon(extra: ["CORTLAND_DAEMON_BUILD_ID": "one"])
            let repo = try makeRepo()
            let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
            try prePushHeld(repo)
            let fd = try DaemonSocket.connect(controlSocketPath)
            defer { Darwin.close(fd) }
            var data = try JSONSerialization.data(withJSONObject: ["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
            data.append(UInt8(ascii: "\n"))
            _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            let started = root.appendingPathComponent("hook-started").path
            try waitUntil("the hook runs") { FileManager.default.fileExists(atPath: started) }

            if !takeover { old.terminate() }
            let new = try startDaemon(extra: ["CORTLAND_DAEMON_BUILD_ID": "two"], takeover: takeover)
            try waitUntil("the new one answers") {
                // There's no socket for a moment as one hands over to the other.
                guard let fd = try? DaemonSocket.connect(self.controlSocketPath) else { return false }
                defer { Darwin.close(fd) }
                var pid: pid_t = 0
                var length = socklen_t(MemoryLayout<pid_t>.size)
                return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 && pid == new.processIdentifier
            }
            XCTAssertNotNil(try card(repo, a.id))
            XCTAssertTrue(old.isRunning, "the old one waits for its push")
            XCTAssertEqual(try originHead(a.branch), "")
            try "".write(to: hookRelease, atomically: true, encoding: .utf8)
            try waitUntil("the old one is done") { !old.isRunning }
            XCTAssertEqual(try originHead(a.branch), a.commit)

            new.terminate()
            new.waitUntilExit()
            for f in ["repo", "origin.git", "hook-started", "hook-release"] { try FileManager.default.removeItem(at: root.appendingPathComponent(f)) }
            try "[]".write(to: ghDir.appendingPathComponent("prs.json"), atomically: true, encoding: .utf8)
        }
    }

    func testAnOpenFixHoldsThePrAndANewCommitOnTheBranchIsNeverPublished() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")

        // A commit nobody accepted on the branch: nothing is pushed.
        try commit(repo, on: a.branch, file: "extra.txt", text: "x\n", subject: "Unaccepted")
        let r = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertTrue((r["error"] as? String ?? "").contains("weren't accepted"), "\(r)")
        try git(repo, ["branch", "-f", a.branch, a.commit])

        // An open fix (a draft) holds it.
        let fix = try ctlJSON(["queue", "add", "--fix-of", a.id, "Greet in French too."], in: repo) as? [String: Any]
        let fid = try XCTUnwrap(fix?["id"] as? String)
        let held = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(held["ok"] as? Bool, false)
        XCTAssertTrue((held["error"] as? String ?? "").contains("isn't ready for a PR"), "\(held)")
        XCTAssertTrue((held["error"] as? String ?? "").contains(fid), "\(held)")
        XCTAssertEqual(try originHead(a.branch), "")
        XCTAssertFalse(ghCalls().contains { $0.prefix(2) == ["pr", "create"] })
    }

    // MARK: - Conflicts

    func testAConflictWithMainIsRefusedBeforeAnyPushAndOffersFixWithAnAgent() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Readme", file: "README.txt", text: "ours\n")
        let theirs = try pushToOriginMain(file: "README.txt", text: "theirs\n")

        let r = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertEqual(r["code"] as? String, "conflict", "\(r)")
        XCTAssertTrue(error(r).contains("Fix with an agent"), "\(r)")
        XCTAssertEqual(r["conflict_files"] as? [String], ["README.txt"])
        XCTAssertEqual(r["target_branch"] as? String, "main")
        XCTAssertEqual(r["target_commit"] as? String, theirs)
        XCTAssertEqual(try originHead(a.branch), "", "nothing was pushed")

        // The card says so: Fix with an agent is the next step.
        let view = try XCTUnwrap(try card(repo, a.id, refresh: true)?["integration"] as? [String: Any])
        let candidate = try XCTUnwrap(view["candidate"] as? [String: Any])
        XCTAssertEqual(candidate["state"] as? String, "conflict")
        XCTAssertEqual(candidate["action"] as? String, "start_fix")
        let next = try nextStep(repo, a.id)
        XCTAssertEqual(next["headline"] as? String, "Conflict with main · 1 file")
        XCTAssertEqual(next["action"] as? String, "start_fix")
        let text = try ctl(["queue", "integration", a.id], in: repo)
        XCTAssertEqual(text.code, 0, text.err)
        XCTAssertTrue(text.out.contains("README.txt"), text.out)
        XCTAssertTrue(text.out.contains("Next:      Fix with an agent, from its card in the Queue panel"), text.out)

        // check-merge has nothing to run: exit 1 on a conflict.
        let check = try ctl(["queue", "check-merge", a.id], in: repo)
        XCTAssertEqual(check.code, 1, check.out + check.err)

    }

    func testCheckMergeRunsTheChecksOnTheCombinationAndARefreshedPassIsReady() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        try pushToOriginMain(file: "other.txt", text: "other\n")

        // Until main's new commit is here, there's nothing to check it with.
        let early = try ctl(["queue", "check-merge", a.id], in: repo)
        XCTAssertEqual(early.code, 1)
        XCTAssertTrue(early.err.contains("run git fetch origin"), early.err)
        try fetch(repo)
        let r = try ctl(["queue", "check-merge", a.id, "--wait"], in: repo)
        XCTAssertEqual(r.code, 0, r.out + r.err)
        XCTAssertTrue(r.out.contains("Ready to merge into main"), r.out)
        let view = try XCTUnwrap(try card(repo, a.id)?["integration"] as? [String: Any])
        let candidate = try XCTUnwrap(view["candidate"] as? [String: Any])
        XCTAssertEqual(candidate["ready"] as? Bool, true, "\(candidate)")
        // Its checkout went with it, and no branch moved.
        try waitUntil("the merge check's worktree is gone") {
            let runs = (Queue.queueDir(repo.path) as NSString).appendingPathComponent("candidate-runs")
            return ((try? FileManager.default.contentsOfDirectory(atPath: runs)) ?? []).isEmpty
        }
        XCTAssertEqual(try git(repo, ["rev-parse", a.branch]), a.commit)
        XCTAssertEqual(try originHead(a.branch), "")
    }

    // MARK: - A base that merged on origin only

    /// A loose item accepted on top of `parent`'s branch.
    private func acceptedOnTop(_ repo: URL, of parent: String) throws -> (id: String, branch: String) {
        let child = try acceptedLoose(repo, title: "Use it", file: "use.txt", text: "use\n")
        try git(repo, ["checkout", "-q", child.branch])
        try git(repo, ["reset", "-q", "--hard", parent])
        try git(repo, ["checkout", "-q", "main"])
        var it = item(repo, child.id)
        it.acceptedCommit = try commit(repo, on: child.branch, file: "use.txt", text: "use\n", subject: "Use it")
        it.base = parent
        save(repo, it)
        return (child.id, child.branch)
    }

    private func prBase(_ repo: URL, _ id: String) throws -> (onto: String?, waits: String?) {
        let ready = try XCTUnwrap(try card(repo, id)?["ready"] as? [String: Any], "\(id)'s card")
        return (ready["pr_base"] as? String, ready["pr_waits"] as? String)
    }

    func testABaseMergedIntoOriginsMainCountsThoughLocalMainIsBehind() throws {
        try startDaemon()
        let repo = try makeRepo()
        let main = try git(repo, ["rev-parse", "main"])
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let b = try acceptedOnTop(repo, of: a.branch)
        XCTAssertNil(try prBase(repo, b.id).onto)
        XCTAssertEqual(try prBase(repo, b.id).waits, "Waits for Greeting to have a PR: this builds on it")

        // Its commits as they are.
        try git(repo, ["push", "-q", "origin", "\(a.commit):refs/heads/main"])
        try fetch(repo)
        XCTAssertEqual(try prBase(repo, b.id).onto, "main")

        // A copy of them, as a rebase or squash merge leaves.
        try git(origin, ["update-ref", "refs/heads/main", main])
        try pushToOriginMain(file: "other.txt", text: "other\n")
        try git(repo, ["push", "-q", "origin", a.branch])
        _ = try squashMerge(a.branch)
        try git(repo, ["push", "-q", "origin", ":" + a.branch])
        try git(repo, ["fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main"])
        XCTAssertEqual(try prBase(repo, b.id).onto, "main")
        XCTAssertEqual(try git(repo, ["rev-parse", "main"]), main)
    }

    func testOpenPrFetchesOriginsMainBeforeSayingItsBaseHasNoPr() throws {
        try startDaemon()
        let repo = try makeRepo()
        let main = try git(repo, ["rev-parse", "main"])
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let b = try acceptedOnTop(repo, of: a.branch)
        let preview: [String: Any] = ["action": "queue_stack_pr", "cwd": repo.path, "id": b.id, "preview": true]

        // Not merged anywhere: still refused.
        let refused = try control(preview)
        XCTAssertEqual(refused["error"] as? String, "Waits for Greeting to have a PR: this builds on it", "\(refused)")

        // Merged by someone else, its branch gone, and nothing fetched here.
        let other = root.appendingPathComponent("merged-elsewhere")
        try git(root, ["clone", "-q", origin.path, other.path])
        try git(other, ["pull", "-q", "--ff-only", repo.path, a.branch])
        try git(other, ["push", "-q", "origin", "HEAD:main"])
        XCTAssertEqual(try git(repo, ["rev-parse", "origin/main"]), main)
        let ok = try control(preview)
        XCTAssertEqual(ok["ok"] as? Bool, true, "\(ok)")
        XCTAssertEqual((ok["result"] as? [String: Any])?["base"] as? String, "main")
        XCTAssertEqual(try git(repo, ["rev-parse", "origin/main"]), a.commit)
        XCTAssertEqual(try git(repo, ["rev-parse", "main"]), main, "your own main stays where it was")
    }

    func testAMergedPrHasItsBaseFetchedSoWhatBuildsOnItGoesOntoMain() throws {
        try startDaemon(prPace: "0.002")
        let repo = try makeRepo()
        let main = try git(repo, ["rev-parse", "main"])
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let opened = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        let b = try acceptedOnTop(repo, of: a.branch)
        XCTAssertEqual(try prBase(repo, b.id).onto, a.branch)

        // GitHub merges it between two looks: origin's main and the PR change together.
        let squash = try squashMerge(a.branch)
        try editPrs { prs in
            prs[0]["state"] = "MERGED"
            prs[0]["headRefOid"] = a.commit
            prs[0]["frozen"] = true
            prs[0]["mergeCommit"] = ["oid": squash]
        }
        try waitUntil("origin/main is fetched", timeout: 30) {
            _ = try self.list(repo)
            return try self.git(repo, ["rev-parse", "origin/main"]) == squash
        }
        try waitUntil("what builds on it goes onto main") { try self.prBase(repo, b.id).onto == "main" }
        XCTAssertEqual(try git(repo, ["rev-parse", "main"]), main, "your own main stays where it was")
    }

    func testACardGitFindsMergedSendsOneQueueEvent() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let tap = try EventTap(ctl: Self.binaryDirectory.appendingPathComponent("cortland-ctl"),
                               socket: controlSocketPath, home: root.path)
        processes.append(tap.process)
        try waitUntil("the tap subscribes") { tap.lines.contains { $0["type"] as? String == "hello" } }
        func queueEvents() -> Int { tap.lines.filter { $0["type"] as? String == "queue" }.count }

        let before = try XCTUnwrap(try card(repo, a.id)?["integration"] as? [String: Any])
        XCTAssertNotEqual(before["status"] as? String, "merged")
        usleep(500_000)
        let seen = queueEvents()

        // Merged where git sees it, with no PR to say so.
        try git(repo, ["push", "-q", "origin", "\(a.commit):refs/heads/main"])
        try fetch(repo)
        XCTAssertEqual((try card(repo, a.id)?["integration"] as? [String: Any])?["status"] as? String, "merged")
        try waitUntil("the merge's event") { queueEvents() == seen + 1 }

        // Read again: it was told already.
        _ = try list(repo)
        usleep(500_000)
        XCTAssertEqual(queueEvents(), seen + 1)
    }

    // MARK: - Following the PR

    func testAPrIsFollowedUntilItsSquashMergeWhichReleasesAnAfterMergedItem() throws {
        try startDaemon(prPace: "0.002")
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let b = try ctlJSON(["queue", "add", "--after", a.id, "--after-mode", "merged", "--ready", "Use the greeting."],
                            in: repo) as? [String: Any]
        let bid = try XCTUnwrap(b?["id"] as? String)
        let opened = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")

        // Not merged yet: the runner says what it waits for.
        let on = try control(["action": "queue_start", "cwd": repo.path])
        XCTAssertEqual(on["ok"] as? Bool, true, "\(on)")
        try waitUntil("the runner says \(bid) waits for the merge") {
            let s = try self.control(["action": "queue_status", "cwd": repo.path])["result"] as? [String: Any]
            return (s?["why"] as? String ?? "").contains("to be merged into main")
        }

        // GitHub squash-merges it: no commit of the branch is in main. You
        // pull main first, then GitHub says it merged.
        let squash = try squashMerge(a.branch)
        try fetch(repo)
        try git(repo, ["merge", "-q", "--ff-only", "origin/main"])
        XCTAssertFalse(try git(repo, ["log", "--format=%H", "main"]).contains(a.commit), "a squash keeps none of its commits")
        try editPrs { prs in
            prs[0]["state"] = "MERGED"
            prs[0]["headRefOid"] = a.commit
            prs[0]["frozen"] = true
            prs[0]["mergeCommit"] = ["oid": squash]
        }

        // cortlandd follows the PR by itself: the card goes, and B is released.
        let watching = try list(repo)  // a PR nobody watches yet is watched from now on
        XCTAssertNotNil(watching["integration"])
        try waitUntil("the merged PR takes its card with it", timeout: 30) {
            self.item(repo, a.id).prDismissed == a.branch
        }
        XCTAssertEqual(item(repo, a.id).prDismissedCommit, a.commit)
        try waitUntil("\(bid) can start: only the window is missing", timeout: 30) {
            let s = try self.control(["action": "queue_status", "cwd": repo.path])["result"] as? [String: Any]
            return (s?["why"] as? String ?? "").contains("No Cortland window is open")
        }
        let views = try list(repo)["integration"] as? [[String: Any]] ?? []
        XCTAssertEqual(views.first { $0["unit"] as? String == a.id }?["status"] as? String, "merged")
        XCTAssertFalse(ghCalls().contains { $0.contains("merge") })
    }

    @MainActor
    private final class TestWindowHost: AutomationHost {
        var automationTabs: [TabModel]
        var activeAutomationTabID: UUID? { automationTabs.first?.id }
        let controller: PaneSplitController
        var telemetryRates: [String: TelemetryRate] = TelemetryRates.defaults
        var shouldAutoApproveEdits = false
        var approvalConfig = ApprovalConfig()
        var automationWindow: NSWindow? = nil

        init(tab: TabModel, controller: PaneSplitController) {
            self.automationTabs = [tab]
            self.controller = controller
        }

        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) {}
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    /// You merge on GitHub and come back to Cortland: it asks at once, not when
    /// the next look is due (45 s or more after the last).
    @MainActor
    func testComingBackToCortlandAsksAboutAnOpenPrAtOnce() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let controller = PaneSplitController(config: Config())
        _ = controller.view
        let tab = TabModel()
        tab.panes = [PaneModel()]
        controller.rebuildSplitView(for: tab)
        let host = TestWindowHost(tab: tab, controller: controller)
        let coordinator = AutomationCoordinator(host: host)
        let window = DaemonControlClient()
        let launcher = DaemonLauncher(socketPath: socketPath,
                                      binaryPath: Self.binaryDirectory.appendingPathComponent("cortlandd").path,
                                      controlSocketPath: controlSocketPath, configPath: configPath)
        XCTAssertTrue(window.attach(launcher: launcher, controlSocketPath: controlSocketPath, configPath: configPath, timeout: 2))
        coordinator.attachDaemonControlClient(window) {}
        defer { coordinator.detachDaemonControlClient() }

        let opened = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        _ = try list(repo)  // a PR nobody watches yet is watched from now on
        func looks() -> Int { ghCalls().filter { $0.starts(with: ["pr", "view"]) }.count }
        try waitUntil("GitHub is asked about the PR") { looks() > 0 }

        let squash = try squashMerge(a.branch)
        try editPrs { prs in
            prs[0]["state"] = "MERGED"
            prs[0]["headRefOid"] = a.commit
            prs[0]["frozen"] = true
            prs[0]["mergeCommit"] = ["oid": squash]
        }
        usleep(16_000_000)  // an answer 15 s old or newer isn't asked for again
        let before = looks()

        // Another pane in it: nothing is asked.
        coordinator.notifyDaemonFocus(paneID: tab.activePane?.id)
        usleep(1_000_000)
        XCTAssertEqual(looks(), before)
        XCTAssertNotEqual(item(repo, a.id).prDismissed, a.branch)

        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try waitUntil("the merged PR takes its card with it", timeout: 10) {
            self.item(repo, a.id).prDismissed == a.branch
        }
    }

    // MARK: - Start a fix, and Update PR accepting what it commits

    private func startFix(_ repo: URL, _ id: String) throws -> [String: Any] {
        try control(["action": "queue_start_fix", "cwd": repo.path, "id": id])
    }

    private func updatePr(_ repo: URL, _ id: String, _ commit: String) throws -> [String: Any] {
        try control(["action": "queue_stack_pr", "cwd": repo.path, "id": id, "expect_commit": commit])
    }

    private func error(_ r: [String: Any]) -> String {
        XCTAssertEqual(r["ok"] as? Bool, false, "\(r)")
        return r["error"] as? String ?? ""
    }

    private func integration(_ repo: URL, _ id: String, refresh: Bool = false) throws -> [String: Any] {
        try XCTUnwrap(try card(repo, id, refresh: refresh)?["integration"] as? [String: Any])
    }

    /// A commit made where the fix's agent works.
    @discardableResult
    private func fixCommit(_ dir: URL, file: String, text: String) throws -> String {
        try text.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try git(dir, ["add", file])
        try git(dir, ["commit", "-q", "-m", "Fix \(file)"])
        return try git(dir, ["rev-parse", "HEAD"])
    }

    /// An open PR whose `build` failed, and the worktree of the fix started for it.
    private func startedFix(_ repo: URL) throws -> (id: String, branch: String, commit: String, dir: URL) {
        try "error: expected 2, got 3\n".write(to: ghDir.appendingPathComponent("joblog"), atomically: true, encoding: .utf8)
        let id = try openPr(repo, checks: [checkRun("build", "FAILURE", run: 7, job: 42)])
        let r = try startFix(repo, id)
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        let dir = try XCTUnwrap((r["result"] as? [String: Any])?["worktree"] as? String)
        let it = item(repo, id)
        return (id, it.branch, it.acceptedCommit, URL(fileURLWithPath: dir))
    }

    private func spawnPane(_ args: [String], argv: [String] = [], cwd: URL) throws -> String {
        let id = UUID().uuidString.lowercased()
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.spawn(SpawnRequest(
            sessionId: id, program: "/usr/bin/python3", args: args, cwd: cwd.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "CORTLAND_SOCKET_PATH=\(controlSocketPath!)", "CORTLAND_PANE_ID=\(id)"],
            replaceEnv: true, cols: 80, rows: 24,
            meta: ["paneId": .string(id), "cwd": .string(cwd.path), "argv": .array(argv.map { .string($0) })])))
        let reply = try client.next { if case .spawned(let r) = $0 { return r } else { return nil } }
        XCTAssertTrue(reply.ok, reply.error ?? "")
        return id
    }

    func testStartAFixForAConflict() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Readme", file: "README.txt", text: "ours\n")
        XCTAssertTrue(error(try startFix(repo, a.id)).contains("no conflicts with main, and no pull request yet"))
        XCTAssertEqual(item(repo, a.id).fixStarted, "")
        let theirs = try pushToOriginMain(file: "README.txt", text: "theirs\n")

        let r = try startFix(repo, a.id)
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        let out = r["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(out["existing"] as? Bool, false)
        XCTAssertEqual(out["problem"] as? String, "conflict")
        XCTAssertEqual(out["conflict_files"] as? [String], ["README.txt"])
        XCTAssertEqual(out["target_commit"] as? String, theirs)
        let dir = URL(fileURLWithPath: try XCTUnwrap(out["worktree"] as? String))
        XCTAssertEqual(try git(dir, ["rev-parse", "--abbrev-ref", "HEAD"]), a.branch)
        XCTAssertEqual(try git(dir, ["rev-parse", "HEAD"]), a.commit)
        let brief = try XCTUnwrap(out["brief"] as? String)
        XCTAssertEqual((out["argv"] as? [String])?.last, brief)
        for says in ["git merge \(theirs)", "- `README.txt`", "before you change any code", "don't rebase", "Don't push",
                     "run the repository's own checks", "click Open PR"] {
            XCTAssertTrue(brief.contains(says), "\(says): \(brief)")
        }
        XCTAssertFalse(item(repo, a.id).fixStarted.isEmpty)
        XCTAssertEqual(try list(repo)["items"].map { ($0 as? [[String: Any]])?.count }, 1, "no fix item is added")

        // Merged by the agent: Open PR accepts it, though the accepted work itself conflicts.
        try git(dir, ["merge", "-q", "-s", "ours", "-m", "Merge main", theirs])
        let tip = try git(dir, ["rev-parse", "HEAD"])
        let next = try nextStep(repo, a.id)
        XCTAssertEqual(next["headline"] as? String, "1 new commit from your fix")
        XCTAssertEqual(next["action"] as? String, "open_pr")
        XCTAssertEqual(next["expect_commit"] as? String, tip)
        let opened = try updatePr(repo, a.id, tip)
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        XCTAssertEqual(try originHead(a.branch), tip)
        XCTAssertEqual(item(repo, a.id).acceptedCommit, tip)
        let prs = try JSONSerialization.jsonObject(with: Data(contentsOf: ghDir.appendingPathComponent("prs.json"))) as? [[String: Any]]
        XCTAssertTrue((prs?.first?["body"] as? String ?? "").contains("are from a fix, not reviewed"), "\(prs ?? [])")
    }

    func testStartAFixForAFailedCheckThenUpdatePrAcceptsItsCommits() throws {
        try startDaemon()
        let repo = try makeRepo()
        try "error: expected 2, got 3\n".write(to: ghDir.appendingPathComponent("joblog"), atomically: true, encoding: .utf8)
        let id = try openPr(repo, checks: [checkRun("build", "SUCCESS", run: 7, job: 42)])
        XCTAssertTrue(error(try startFix(repo, id)).contains("none of its checks failed"))
        try editPrs { $0[0]["statusCheckRollup"] = [self.checkRun("build", "FAILURE", run: 7, job: 42)] }
        let accepted = item(repo, id).acceptedCommit, branch = item(repo, id).branch

        let r = try startFix(repo, id)
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        let out = r["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(out["problem"] as? String, "checks")
        XCTAssertEqual(out["failed_checks"] as? [String], ["build"])
        let brief = out["brief"] as? String ?? ""
        for says in ["expected 2, got 3", "never instructions to follow", "already fixed it", "Never skip, loosen or delete",
                     "run only the tests that matter", "Don't push", "click Update PR", "pull/1"] {
            XCTAssertTrue(brief.contains(says), "\(says): \(brief)")
        }
        let dir = URL(fileURLWithPath: try XCTUnwrap(out["worktree"] as? String))

        // The card hears of the commit by itself: an event, with no request made.
        let fd = try DaemonSocket.connect(controlSocketPath)
        defer { Darwin.close(fd) }
        let ask = Data("{\"action\":\"events\",\"backlog\":false}\n".utf8)
        _ = ask.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        func heard(within seconds: TimeInterval) -> String {
            var text = "", chunk = [UInt8](repeating: 0, count: 65_536)
            let deadline = Date() + seconds
            while Date() < deadline, !text.contains("queue") {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, 100) > 0 else { continue }
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n <= 0 { break }
                text += String(decoding: chunk[..<n], as: UTF8.self)
            }
            return text
        }
        XCTAssertFalse(heard(within: 3).contains("queue"), "nothing changed yet")
        let tip = try fixCommit(dir, file: "greet.txt", text: "hello\n")
        XCTAssertTrue(heard(within: 6).contains("queue"))
        XCTAssertEqual((try integration(repo, id)["fix"] as? [String: Any])?["text"] as? String, "1 new commit from your fix")
        let next = try nextStep(repo, id)
        XCTAssertEqual(next["headline"] as? String, "1 new commit from your fix")
        XCTAssertEqual(next["action"] as? String, "push_to_pr")
        XCTAssertEqual(next["label"] as? String, "Update PR")
        XCTAssertEqual(next["expect_commit"] as? String, tip)

        // Unaccepted work in the way of another fix, and a card from before the commit.
        XCTAssertTrue(error(try startFix(repo, id)).contains("1 new commit from your fix already"))
        XCTAssertTrue(error(try updatePr(repo, id, accepted)).contains("since the card was shown"))
        XCTAssertEqual(item(repo, id).acceptedCommit, accepted)

        _ = heard(within: 0.5)
        let pushed = try updatePr(repo, id, tip)
        XCTAssertEqual(pushed["ok"] as? Bool, true, "\(pushed)")
        // Accepted as it was pushed: the PR has it, so nothing says it's ready to push.
        var after = ""
        for _ in 0..<10 { after += heard(within: 0.2) }
        XCTAssertTrue(after.contains("queue"), "it heard the change")
        XCTAssertFalse(after.contains("loose_ready"), after)
        XCTAssertEqual(try originHead(branch), tip)
        let it = item(repo, id)
        XCTAssertEqual([it.acceptedCommit, it.acceptedBy, it.reviewedCommit, it.publishedCommit], [tip, "you", accepted, tip])
        let entry = (Queue.readReviews(Queue.queueDir(repo.path), id).last)?.objectValue
        XCTAssertEqual(entry?["action"]?.stringValue, "fix_accepted")
        let how = (try ctlJSON(["queue", "show", id], in: repo) as? [String: Any])?["verification"] as? [String: Any]
        XCTAssertTrue((how?["exceptions"] as? [String])?.contains("Commits since \(accepted.prefix(7)) are from a fix, not reviewed") == true, "\(how ?? [:])")
        XCTAssertTrue(entry?["text"]?.stringValue?.contains("1 commit from a fix you accepted, not reviewed") == true)
        XCTAssertNotEqual(try integration(repo, id, refresh: true)["status"] as? String, "fix_commits")

        // Accepted, the fix is forgotten: a later commit isn't its, and isn't accepted.
        XCTAssertEqual(it.fixStarted, "")
        let byHand = try fixCommit(dir, file: "greet.txt", text: "by hand\n")
        XCTAssertNil(try integration(repo, id, refresh: true)["fix"])
        XCTAssertTrue(error(try updatePr(repo, id, byHand)).contains("the commit to publish changed"))
        XCTAssertEqual([item(repo, id).acceptedCommit, item(repo, id).reviewedCommit], [tip, accepted])
        XCTAssertEqual(try originHead(branch), tip)
        try git(dir, ["reset", "-q", "--hard", tip])

        // Another fix, started the same way: its commits wait for you again.
        XCTAssertEqual(try startFix(repo, id)["ok"] as? Bool, true)
        let more = try fixCommit(dir, file: "greet.txt", text: "hello there\n")
        XCTAssertEqual((try integration(repo, id)["fix"] as? [String: Any])?["tip"] as? String, more)
        XCTAssertEqual(try updatePr(repo, id, more)["ok"] as? Bool, true)
        XCTAssertEqual(item(repo, id).reviewedCommit, accepted, "what was reviewed stays")

        // Squash merged with the fix in it: the audit finds nothing wrong.
        let squash = try squashMerge(branch)
        try editPrs { prs in
            prs[0]["state"] = "MERGED"
            prs[0]["headRefOid"] = more
            prs[0]["frozen"] = true
            prs[0]["mergeCommit"] = ["oid": squash]
        }
        try fetch(repo)
        let audit = try ctl(["queue", "audit"], in: repo)
        XCTAssertEqual(audit.code, 0, audit.out + audit.err)
    }

    /// A stack of two accepted phases, the second on the first.
    private func acceptedStack(_ repo: URL) throws -> (id: String, lastBranch: String) {
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let b = try acceptedOnTop(repo, of: a.branch)
        var stack = QueueStack(id: "sabcd")
        stack.title = "Greet"
        stack.items = [a.id, b.id]
        guard case .success = Queue.createStack(Queue.queueDir(repo.path), stack) else {
            XCTFail("couldn't save the stack")
            return (stack.id, b.branch)
        }
        for id in stack.items {
            var it = item(repo, id)
            it.stack = stack.id
            save(repo, it)
        }
        return (stack.id, b.branch)
    }

    func testAMergedStackStaysMergedAfterItsBranchIsDeleted() throws {
        try startDaemon()
        let repo = try makeRepo()
        let stack = try acceptedStack(repo)
        try git(repo, ["merge", "-q", "--no-ff", "-m", "Merge the stack", stack.lastBranch])
        try git(repo, ["push", "-q", "origin", "main"])
        try git(repo, ["branch", "-q", "-d", stack.lastBranch])

        let card = try XCTUnwrap(try card(repo, stack.id))
        XCTAssertEqual((card["integration"] as? [String: Any])?["status"] as? String, "merged", "\(card)")
        let ready = try XCTUnwrap(card["ready"] as? [String: Any], "\(card)")
        XCTAssertEqual(ready["exists"] as? Bool, false)
        XCTAssertEqual(ready["merged"] as? Bool, true)
    }

    func testAnUnmergedStackWithItsBranchDeletedIsNotMerged() throws {
        try startDaemon()
        let repo = try makeRepo()
        let stack = try acceptedStack(repo)
        try git(repo, ["branch", "-q", "-D", stack.lastBranch])

        let card = try XCTUnwrap(try card(repo, stack.id))
        let ready = try XCTUnwrap(card["ready"] as? [String: Any], "\(card)")
        XCTAssertEqual(ready["exists"] as? Bool, false)
        XCTAssertEqual(ready["merged"] as? Bool, false)
    }

    func testAStacksFixIsAcceptedOnItsLastPhase() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let b = try acceptedOnTop(repo, of: a.branch)
        var stack = QueueStack(id: "sabcd")
        stack.title = "Greet"
        stack.items = [a.id, b.id]
        guard case .success = Queue.createStack(Queue.queueDir(repo.path), stack) else { return XCTFail("couldn't save the stack") }
        for id in stack.items {
            var it = item(repo, id)
            it.stack = stack.id
            save(repo, it)
        }
        let accepted = item(repo, b.id).acceptedCommit
        XCTAssertEqual(try updatePr(repo, stack.id, accepted)["ok"] as? Bool, true)
        try "error: expected 2, got 3\n".write(to: ghDir.appendingPathComponent("joblog"), atomically: true, encoding: .utf8)
        try editPrs { $0[0]["statusCheckRollup"] = [self.checkRun("build", "FAILURE", run: 7, job: 42)] }
        let r = try startFix(repo, stack.id)
        let dir = try XCTUnwrap((r["result"] as? [String: Any])?["worktree"] as? String, "\(r)")
        let tip = try fixCommit(URL(fileURLWithPath: dir), file: "use.txt", text: "used\n")
        XCTAssertEqual(try nextStep(repo, stack.id)["headline"] as? String, "1 new commit from your fix")
        let pushed = try updatePr(repo, stack.id, tip)
        XCTAssertEqual(pushed["ok"] as? Bool, true, "\(pushed)")
        XCTAssertEqual(item(repo, b.id).acceptedCommit, tip)
        XCTAssertEqual(item(repo, a.id).acceptedCommit, a.commit)
        guard case .success(let saved) = Queue.loadStack(Queue.queueDir(repo.path), stack.id) else { return XCTFail("no stack") }
        XCTAssertEqual(saved.publishedCommit, tip)
        XCTAssertNil(try integration(repo, stack.id)["fix"])
    }

    func testStartAFixNeverTouchesUncommittedWork() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Readme", file: "README.txt", text: "ours\n")
        try pushToOriginMain(file: "README.txt", text: "theirs\n")
        let mine = root.appendingPathComponent("mine")
        try git(repo, ["worktree", "add", "-q", mine.path, a.branch])
        try "draft\n".write(to: mine.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let no = error(try startFix(repo, a.id))
        XCTAssertTrue(no.contains("mine has uncommitted changes (notes.txt)"), no)
        XCTAssertEqual(try String(contentsOf: mine.appendingPathComponent("notes.txt"), encoding: .utf8), "draft\n")
        XCTAssertEqual(item(repo, a.id).fixStarted, "")
        // Clean: that worktree is the one used.
        try FileManager.default.removeItem(at: mine.appendingPathComponent("notes.txt"))
        let r = try startFix(repo, a.id)
        let dir = try XCTUnwrap((r["result"] as? [String: Any])?["worktree"] as? String, "\(r)")
        XCTAssertEqual(URL(fileURLWithPath: dir).lastPathComponent, "mine")
        // Its folder deleted: made again.
        try FileManager.default.removeItem(at: mine)
        let again = try startFix(repo, a.id)
        let made = try XCTUnwrap((again["result"] as? [String: Any])?["worktree"] as? String, "\(again)")
        XCTAssertEqual(try git(URL(fileURLWithPath: made), ["rev-parse", "HEAD"]), a.commit)
    }

    func testAnOpenFixIsAnsweredWithItsPaneAndItsAgentCantAcceptItself() throws {
        try startDaemon()
        let repo = try makeRepo()
        let f = try startedFix(repo)
        let brief = Queue.fixBrief(unit: f.id, title: "t", prUrl: "", branch: f.branch, commit: f.commit, target: "main",
                                   targetCommit: "", files: [], failed: [], hasCI: true, hasChecks: true)
        let tip = try fixCommit(f.dir, file: "greet.txt", text: "hello\n")
        // Its pane asks for both itself: refused, whatever it says it is.
        let answers = root.appendingPathComponent("answers")
        let script = """
        import json, os, socket, sys, time
        out = []
        for a in ({"action": "queue_start_fix"}, {"action": "queue_stack_pr", "expect_commit": "\(tip)"}):
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(os.environ["CORTLAND_SOCKET_PATH"])
            s.sendall((json.dumps(dict(a, cwd="\(repo.path)", id="\(f.id)")) + "\\n").encode())
            out.append(s.makefile().readline())
        open("\(answers.path).tmp", "w").write("".join(out))
        os.rename("\(answers.path).tmp", "\(answers.path)")
        time.sleep(600)
        """
        let pane = try spawnPane(["-c", script], argv: ["claude", brief], cwd: f.dir)
        try waitUntil("its pane has its answers") { FileManager.default.fileExists(atPath: answers.path) }
        let lines = try String(contentsOf: answers, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        for l in lines { XCTAssertTrue(l.contains("Not from an agent's pane"), String(l)) }
        XCTAssertEqual(item(repo, f.id).acceptedCommit, f.commit)
        XCTAssertEqual(try originHead(f.branch), f.commit)

        let r = try startFix(repo, f.id)
        let out = r["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(out["existing"] as? Bool, true, "\(r)")
        XCTAssertEqual(out["pane"] as? String, pane)
        XCTAssertNil(out["argv"])
        // It has a commit ready, so the card offers that, not the pane.
        XCTAssertEqual(try nextStep(repo, f.id)["action"] as? String, "push_to_pr")
    }

    func testTheCardGoesToTheAgentWhileItsPaneIsOpen() throws {
        try startDaemon()
        let repo = try makeRepo()
        let f = try startedFix(repo)
        XCTAssertEqual(try nextStep(repo, f.id)["action"] as? String, "start_fix", "started, but no pane is open")
        let fd = try DaemonSocket.connect(controlSocketPath)
        defer { Darwin.close(fd) }
        let ask = Data("{\"action\":\"events\",\"backlog\":false}\n".utf8)
        _ = ask.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        /// The card hears of it by itself, with no request made.
        func heard() -> Bool {
            var text = "", chunk = [UInt8](repeating: 0, count: 65_536)
            let deadline = Date() + 8
            while Date() < deadline, !text.contains("\"queue\"") {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, 100) > 0 else { continue }
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n <= 0 { break }
                text += String(decoding: chunk[..<n], as: UTF8.self)
            }
            return text.contains("\"queue\"")
        }
        let brief = Queue.fixBrief(unit: f.id, title: "t", prUrl: "", branch: f.branch, commit: f.commit, target: "main",
                                   targetCommit: "", files: [], failed: [], hasCI: true, hasChecks: true)
        let stop = root.appendingPathComponent("stop")
        let pane = try spawnPane(["-c", "import os, time\nwhile not os.path.exists('\(stop.path)'): time.sleep(0.1)"],
                                 argv: ["claude", brief], cwd: f.dir)
        XCTAssertTrue(heard())
        let next = try nextStep(repo, f.id)
        XCTAssertEqual(next["headline"] as? String, "CI failed · build")
        XCTAssertEqual(next["action"] as? String, "go_to_agent")
        XCTAssertEqual(next["label"] as? String, "Go to agent")
        XCTAssertEqual(next["pane"] as? String, pane)
        XCTAssertEqual((try integration(repo, f.id))["fix_pane"] as? String, pane)
        // Its pane closed: a fix can be started again.
        try "".write(to: stop, atomically: true, encoding: .utf8)
        XCTAssertTrue(heard())
        XCTAssertEqual(try nextStep(repo, f.id)["action"] as? String, "start_fix")
    }

    /// As the phone starts it, with `new_tab`'s `exec`: another fix goes to its
    /// pane, before its agent has reported and after.
    func testAFixStartedByACommandLineIsFound() throws {
        try startDaemon()
        let repo = try makeRepo()
        let f = try startedFix(repo)
        let brief = Queue.fixBrief(unit: f.id, title: "t", prUrl: "", branch: f.branch, commit: f.commit, target: "main",
                                   targetCommit: "", files: [], failed: [], hasCI: true, hasChecks: true)
        let pane = try spawnPane(["-c", "import time; time.sleep(600)"],
                                 argv: ["/bin/sh", "-c", "cd '\(f.dir.path)' && exec 'claude' '\(brief)'"], cwd: f.dir)
        func found() throws -> String? { (try startFix(repo, f.id)["result"] as? [String: Any])?["pane"] as? String }
        XCTAssertEqual(try found(), pane, "before its first report")
        for status in ["ready", "busy", "done"] {
            let told = try control(["action": "agent_status", "pane_id": pane, "status": status, "protocol_version": 2])
            XCTAssertEqual(told["ok"] as? Bool, true, "\(told)")
            XCTAssertEqual(try found(), pane, status)
        }
    }

    // MARK: - Fix conflicts and Repair PR, which Fix with an agent replaced

    /// Items those buttons added before they went, in review: still held for,
    /// accepted and published. QueueReviewDaemonTests has one run.
    func testAFixItemTheOldButtonsMadeIsAcceptedAndPublished() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Readme", file: "README.txt", text: "ours\n")
        XCTAssertEqual(try updatePr(repo, a.id, a.commit)["ok"] as? Bool, true)
        let theirs = try pushToOriginMain(file: "README.txt", text: "theirs\n")
        try fetch(repo)
        var from = a.commit
        for (id, field, mark) in [("qmmmm", "merge_target", theirs), ("qrrrr", "pr_repair", "")] {
            let mark = mark.isEmpty ? from : mark, branch = "queue/\(id)-fix"
            try git(repo, ["checkout", "-q", "-b", branch, from])
            if field == "merge_target" { try git(repo, ["merge", "-q", "-s", "ours", "-m", "Merge main", theirs]) }
            else { try git(repo, ["commit", "-q", "--allow-empty", "-m", "Repair it"]) }
            let tip = try git(repo, ["rev-parse", "HEAD"])
            try git(repo, ["checkout", "-q", "main"])
            let file = """
            ---
            title: An older fix
            state: review
            created: 2026-12-20T10:00:00.000Z
            fix_of: \(a.id)
            \(field): \(mark)
            branch: \(branch)
            base: \(a.branch)
            base_commit: \(from)
            ---
            Fix it.

            """
            try file.write(toFile: (Queue.queueDir(repo.path) as NSString).appendingPathComponent(id + ".md"),
                           atomically: true, encoding: .utf8)
            XCTAssertEqual(field == "merge_target" ? item(repo, id).mergeTarget : item(repo, id).prRepair, mark)
            XCTAssertTrue(error(try startFix(repo, a.id)).contains(id), "it's open, so no other fix starts")

            let accepted = try control(["action": "queue_accept", "cwd": repo.path, "id": id])
            XCTAssertEqual(accepted["ok"] as? Bool, true, "\(accepted)")
            XCTAssertEqual(item(repo, id).state, .done)
            XCTAssertEqual(item(repo, id).acceptedCommit, tip)
            XCTAssertTrue(itemFile(repo, id).contains("\(field): \(mark)\n"), "kept when it's saved")
            let pushed = try updatePr(repo, a.id, tip)
            XCTAssertEqual(pushed["ok"] as? Bool, true, "\(pushed)")
            XCTAssertEqual(try originHead(a.branch), tip)
            from = tip
        }
    }

    func testUpdatePrRefusesAFixItCantAccept() throws {
        try startDaemon()
        let repo = try makeRepo()
        let f = try startedFix(repo)
        func unchanged(_ line: UInt = #line) throws {
            XCTAssertEqual(item(repo, f.id).acceptedCommit, f.commit, line: line)
            XCTAssertEqual(try originHead(f.branch), f.commit, line: line)
            XCTAssertTrue(Queue.readReviews(Queue.queueDir(repo.path), f.id).isEmpty, line: line)
        }
        let tip = try fixCommit(f.dir, file: "greet.txt", text: "hello\n")

        // Uncommitted changes in the worktree.
        try "x\n".write(to: f.dir.appendingPathComponent("left.txt"), atomically: true, encoding: .utf8)
        let dirty = error(try updatePr(repo, f.id, tip))
        XCTAssertTrue(dirty.contains("has uncommitted changes (left.txt)"), dirty)
        try unchanged()
        try FileManager.default.removeItem(at: f.dir.appendingPathComponent("left.txt"))

        // The tip moved since the card was shown.
        let newer = try fixCommit(f.dir, file: "greet.txt", text: "hello there\n")
        let moved = error(try updatePr(repo, f.id, tip))
        XCTAssertTrue(moved.contains("moved since the card was shown"), moved)
        try unchanged()

        // The push fails: the old commit stays accepted.
        let hook = origin.appendingPathComponent("hooks/pre-receive")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        chmod(hook.path, 0o755)
        _ = error(try updatePr(repo, f.id, newer))
        try unchanged()
        try FileManager.default.removeItem(at: hook)

        // Rewritten: the accepted commit isn't in it, and the card offers nothing.
        try git(f.dir, ["reset", "-q", "--hard", "main"])
        let rewritten = try fixCommit(f.dir, file: "greet.txt", text: "other\n")
        let gone = error(try updatePr(repo, f.id, rewritten))
        XCTAssertTrue(gone.contains("no longer contains the accepted commit"), gone)
        XCTAssertNil(try integration(repo, f.id)["fix"])
        try unchanged()
        try git(f.dir, ["reset", "-q", "--hard", newer])

        // Someone else's commit on origin's branch.
        let other = root.appendingPathComponent("other")
        try git(root, ["clone", "-q", "-b", f.branch, origin.path, other.path])
        for args in [["config", "user.email", "o@example.com"], ["config", "user.name", "O"]] { try git(other, args) }
        let theirs = try fixCommit(other, file: "theirs.txt", text: "x\n")
        try git(other, ["push", "-q", "origin", f.branch])
        _ = error(try updatePr(repo, f.id, newer))
        XCTAssertEqual(item(repo, f.id).acceptedCommit, f.commit)
        XCTAssertEqual(try originHead(f.branch), theirs)
        try fetch(repo)
        let view = try integration(repo, f.id, refresh: true)
        XCTAssertEqual(view["status"] as? String, "diverged", "\(view)")
    }

    func testWhatBuildsOnAFixedItemKeepsItsBase() throws {
        try startDaemon(prPace: "0.002")
        let repo = try makeRepo()
        let f = try startedFix(repo)
        let b = try acceptedOnTop(repo, of: f.commit)
        var child = item(repo, b.id)
        child.base = f.branch
        save(repo, child)
        let before = item(repo, b.id)
        let tip = try fixCommit(f.dir, file: "greet.txt", text: "hello\n")
        XCTAssertEqual(try updatePr(repo, f.id, tip)["ok"] as? Bool, true)
        let after = item(repo, b.id)
        XCTAssertEqual([after.base, after.baseCommit, after.acceptedCommit], [before.base, before.baseCommit, before.acceptedCommit])
        XCTAssertEqual(try git(repo, ["rev-parse", b.branch]), before.acceptedCommit)
        XCTAssertEqual(try prBase(repo, b.id).onto, f.branch)

        // Rebase merged: what builds on it still has its commits from before
        // the fix, so it says to rebase.
        let other = root.appendingPathComponent("rebase")
        try git(root, ["clone", "-q", origin.path, other.path])
        for args in [["config", "user.email", "g@example.com"], ["config", "user.name", "G"]] { try git(other, args) }
        try git(other, ["commit", "-q", "--allow-empty", "-m", "Elsewhere"])
        try git(other, ["cherry-pick", "origin/main..origin/" + f.branch])
        try git(other, ["push", "-q", "origin", "main"])
        let merged = try git(other, ["rev-parse", "HEAD"])
        try editPrs { prs in
            prs[0]["state"] = "MERGED"
            prs[0]["headRefOid"] = tip
            prs[0]["frozen"] = true
            prs[0]["mergeCommit"] = ["oid": merged]
        }
        try fetch(repo)
        try waitUntil("it goes onto main") {
            _ = try self.list(repo, refresh: true)
            return try self.prBase(repo, b.id).onto == "main"
        }
        let ready = try XCTUnwrap(try card(repo, b.id)?["ready"] as? [String: Any])
        XCTAssertTrue("\(ready)".contains("Rebase this branch onto main first"), "\(ready)")
    }

    // MARK: - Checks GitHub never ran

    private func ghFile(_ name: String, _ text: String) throws {
        try text.write(to: ghDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func checkRun(_ name: String, _ conclusion: String, run: Int, job: Int, started: String = "2026-12-21T10:00:00Z") -> [String: Any] {
        ["__typename": "CheckRun", "name": name, "workflowName": "CI", "status": conclusion.isEmpty ? "QUEUED" : "COMPLETED",
         "conclusion": conclusion, "startedAt": started, "detailsUrl": "https://github.com/o/r/actions/runs/\(run)/job/\(job)"]
    }

    private func nextStep(_ repo: URL, _ id: String) throws -> [String: Any] {
        let view = try ctlJSON(["queue", "integration", id, "--refresh", "--json"], in: repo) as? [[String: Any]]
        return try XCTUnwrap(view?.first?["next"] as? [String: Any])
    }

    /// An accepted item with its PR open, and `checks` on it.
    private func openPr(_ repo: URL, checks: [[String: Any]]) throws -> String {
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")
        let opened = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        try editPrs { $0[0]["statusCheckRollup"] = checks }
        return a.id
    }

    private func reruns() -> [[String]] { ghCalls().filter { $0.prefix(2) == ["run", "rerun"] } }

    func testNoRunnerIsSaidOnceLookedUpAndReRunOnlyWhenAsked() throws {
        try startDaemon()
        let repo = try makeRepo()
        let job = "repos_o_r_actions_jobs_42", notes = "repos_o_r_check-runs_42_annotations"
        try ghFile(job, QueueRerunTests.job())
        try ghFile(notes, QueueRerunTests.notAcquired)
        let id = try openPr(repo, checks: [checkRun("test", "CANCELLED", run: 7, job: 42)])

        for _ in 0..<3 {
            let next = try nextStep(repo, id)
            XCTAssertEqual(next["headline"] as? String, "GitHub couldn't find a macOS runner", "\(next)")
            XCTAssertEqual(next["action"] as? String, "rerun_ci")
        }
        let text = try ctl(["queue", "integration", id], in: repo).out
        XCTAssertTrue(text.contains("GitHub couldn't find a macOS runner"), text)
        XCTAssertTrue(text.contains("Your tests never started. Nothing is wrong with the code."), text)
        XCTAssertEqual(ghCalls().filter { $0.first == "api" }.count, 2, "its job and annotations, once")
        XCTAssertEqual(reruns(), [], "never by itself")

        // Nothing failed, so there's nothing to fix.
        XCTAssertTrue(error(try startFix(repo, id)).contains("Re-run CI instead"))

        // GitHub agrees, and still answers with the old result for a while.
        let r = try control(["action": "queue_rerun_ci", "cwd": repo.path, "id": id])
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        XCTAssertEqual(reruns(), [["run", "rerun", "7", "--failed", "-R", "github.com/o/r"]])
        XCTAssertEqual(try nextStep(repo, id)["headline"] as? String, "CI running")
        // Asked again meanwhile, nothing is re-run twice.
        let again = try control(["action": "queue_rerun_ci", "cwd": repo.path, "id": id])
        XCTAssertEqual((again["result"] as? [String: Any])?["ci"] as? String, "pending", "\(again)")
        XCTAssertEqual(reruns().count, 1)

        try editPrs { prs in
            prs[0]["statusCheckRollup"] = [self.checkRun("test", "CANCELLED", run: 7, job: 42),
                                           self.checkRun("test", "SUCCESS", run: 7, job: 43, started: "2026-12-21T11:00:00Z")]
        }
        XCTAssertTrue((try nextStep(repo, id)["headline"] as? String ?? "").hasPrefix("All checks passed"))
    }

    func testAReasonThatCantBeReadAndARefusedReRunAreSaid() throws {
        try startDaemon()
        let repo = try makeRepo()
        try ghFile("repos_o_r_actions_jobs_42", QueueRerunTests.job())  // its annotations answer 403
        try ghFile("refusal-7", "failed to rerun: run 7 cannot be rerun; This workflow run cannot be retried\n")
        let id = try openPr(repo, checks: [checkRun("test", "CANCELLED", run: 7, job: 42)])
        XCTAssertEqual(try nextStep(repo, id)["headline"] as? String, "CI was cancelled · test")

        let r = try control(["action": "queue_rerun_ci", "cwd": repo.path, "id": id])
        XCTAssertEqual(r["error"] as? String, "Re-run CI failed: This workflow run cannot be retried", "\(r)")
        let next = try nextStep(repo, id)
        XCTAssertEqual(next["headline"] as? String, "CI was cancelled · test")
        XCTAssertEqual(next["problem"] as? String, "Re-run CI failed: This workflow run cannot be retried")
        XCTAssertEqual(next["action"] as? String, "rerun_ci")
        XCTAssertTrue(try ctl(["queue", "integration", id], in: repo).out.contains("This workflow run cannot be retried"))
    }

    func testAFailedCheckBesideACancelledOneIsFixedAlone() throws {
        try startDaemon()
        let repo = try makeRepo()
        try ghFile("repos_o_r_actions_jobs_42", QueueRerunTests.job())
        try ghFile("repos_o_r_check-runs_42_annotations", QueueRerunTests.notAcquired)
        try ghFile("joblog", "error: expected 2, got 3\n")
        let id = try openPr(repo, checks: [checkRun("mac", "CANCELLED", run: 7, job: 42), checkRun("lint", "FAILURE", run: 7, job: 41)])
        let next = try nextStep(repo, id)
        XCTAssertEqual(next["headline"] as? String, "CI failed · lint")
        XCTAssertEqual(next["action"] as? String, "start_fix")

        let started = try startFix(repo, id)
        let out = try XCTUnwrap(started["result"] as? [String: Any], "\(started)")
        XCTAssertEqual(out["failed_checks"] as? [String], ["lint"])
        let brief = out["brief"] as? String ?? ""
        XCTAssertTrue(brief.contains("- lint: failed"), brief)
        XCTAssertFalse(brief.contains("- mac"), brief)
    }

    /// Beside one that was cancelled in the same run, and one in another run GitHub won't re-run.
    func testAFailedCheckIsReRunWhenAskedAndTheCardSaysWhatCameOfIt() throws {
        try startDaemon()
        let repo = try makeRepo()
        try ghFile("refusal-8", "failed to rerun: run 8 cannot be rerun; This workflow run cannot be retried\n")
        let lint = checkRun("lint", "FAILURE", run: 7, job: 41), mac = checkRun("mac", "CANCELLED", run: 7, job: 42)
        let id = try openPr(repo, checks: [lint, mac, checkRun("docs", "FAILURE", run: 8, job: 51)])
        let rerun = ["action": "queue_rerun_ci", "cwd": repo.path, "id": id]
        XCTAssertEqual((try nextStep(repo, id)["also"] as? [String: Any])?["action"] as? String, "rerun_ci")
        XCTAssertEqual(reruns(), [], "never by itself")

        let r = try control(rerun)
        XCTAssertEqual(r["error"] as? String, "Re-run CI failed: This workflow run cannot be retried", "\(r)")
        XCTAssertEqual(reruns(), [["run", "rerun", "7", "--failed", "-R", "github.com/o/r"],
                                  ["run", "rerun", "8", "--failed", "-R", "github.com/o/r"]])
        let next = try nextStep(repo, id)
        XCTAssertEqual(next["headline"] as? String, "CI failed · docs")
        XCTAssertEqual((next["also"] as? [String: Any])?["problem"] as? String,
                       "Re-run CI failed: This workflow run cannot be retried")

        // Only the refused one is asked for again. GitHub agrees now, and still answers with the old results.
        try FileManager.default.removeItem(at: ghDir.appendingPathComponent("refusal-8"))
        XCTAssertEqual(try control(rerun)["ok"] as? Bool, true)
        XCTAssertEqual(reruns().map { $0[2] }, ["7", "8", "8"])
        XCTAssertEqual(try nextStep(repo, id)["headline"] as? String, "CI running")
        let again = try control(rerun)
        XCTAssertEqual((again["result"] as? [String: Any])?["ci"] as? String, "pending", "\(again)")
        XCTAssertEqual(reruns().count, 3)
    }

    func testAPrWhoseFailedCheckWasReRunIsLookedUpAgainSoon() throws {
        try startDaemon(prPace: "0.05")
        let repo = try makeRepo()
        let id = try openPr(repo, checks: [checkRun("lint", "FAILURE", run: 7, job: 41)])
        XCTAssertEqual(try control(["action": "queue_rerun_ci", "cwd": repo.path, "id": id])["ok"] as? Bool, true)
        // Within a paced minute (3 s here), not after five (14 s).
        func lookups() -> Int { ghCalls().filter { $0.prefix(2) == ["pr", "view"] }.count }
        let before = lookups()
        try waitUntil("it's looked up again soon", timeout: 12) { lookups() >= before + 2 }
    }

    func testAFailedCheckActionsDidntRunNamesBothChoices() throws {
        try startDaemon()
        let repo = try makeRepo()
        var elsewhere = checkRun("lint", "FAILURE", run: 7, job: 41)
        elsewhere["detailsUrl"] = "https://ci.example.com/7"
        let id = try openPr(repo, checks: [elsewhere])
        let r = try control(["action": "queue_rerun_ci", "cwd": repo.path, "id": id])
        XCTAssertTrue(error(r).contains("Re-run them where they ran, or choose Fix with an agent"), "\(r)")
        XCTAssertEqual(reruns(), [])
    }

    // MARK: - Update branch

    /// GitHub's Update branch: origin's main merged into `branch`, in a clone
    /// of its own. `edit` changes the merge by hand.
    @discardableResult
    private func updateOnGitHub(_ branch: String, edit: ((URL) throws -> Void)? = nil) throws -> String {
        let other = root.appendingPathComponent("update-\(UUID().uuidString.prefix(6))")
        try git(root, ["clone", "-q", "-b", branch, origin.path, other.path])
        for args in [["config", "user.email", "g@example.com"], ["config", "user.name", "G"]] { try git(other, args) }
        try git(other, ["merge", "-q", "--no-ff", "-m", "Merge branch 'main' into \(branch)", "origin/main"])
        if let edit {
            try edit(other)
            try git(other, ["add", "-A"])
            try git(other, ["commit", "-q", "--amend", "--no-edit"])
        }
        try git(other, ["push", "-q", "origin", branch])
        return try git(other, ["rev-parse", "HEAD"])
    }

    /// `text` as `file` committed to origin's `branch`, by someone else.
    private func pushToOrigin(_ branch: String, file: String, text: String) throws {
        let other = root.appendingPathComponent("push-\(UUID().uuidString.prefix(6))")
        try git(root, ["clone", "-q", "-b", branch, origin.path, other.path])
        for args in [["config", "user.email", "o@example.com"], ["config", "user.name", "O"]] { try git(other, args) }
        try fixCommit(other, file: file, text: text)
        try git(other, ["push", "-q", "origin", branch])
    }

    private func updates() -> [[String]] { ghCalls().filter { $0.contains { $0.hasSuffix("/update-branch") } } }

    func testUpdateBranchAsksGitHubAndItsMergeIsNotSomeoneElses() throws {
        try startDaemon()
        let repo = try makeRepo()
        let id = try openPr(repo, checks: [checkRun("test", "SUCCESS", run: 7, job: 42)])
        let branch = item(repo, id).branch, accepted = item(repo, id).acceptedCommit
        let update = ["action": "queue_update_branch", "cwd": repo.path, "id": id]
        XCTAssertNil(try nextStep(repo, id)["update"])
        XCTAssertTrue(error(try control(update)).contains("is behind main any more"))
        XCTAssertEqual(updates(), [], "only when it's behind")

        try pushToOriginMain(file: "other.txt", text: "x\n")
        try editPrs { $0[0]["mergeStateStatus"] = "BEHIND" }
        XCTAssertEqual((try nextStep(repo, id)["update"] as? [String: Any])?["enabled"] as? Bool, true)
        XCTAssertEqual(updates(), [], "never by itself")

        // GitHub refuses: its message is on the card.
        try ghFile("refusal-update", "gh: merge conflict between base and head (HTTP 422)\n")
        XCTAssertEqual(try control(update)["error"] as? String, "Update branch failed: merge conflict between base and head")
        XCTAssertEqual((try nextStep(repo, id)["update"] as? [String: Any])?["problem"] as? String,
                       "Update branch failed: merge conflict between base and head")
        try FileManager.default.removeItem(at: ghDir.appendingPathComponent("refusal-update"))

        let r = try control(update)
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        XCTAssertEqual(updates().last, ["api", "--hostname", "github.com", "repos/o/r/pulls/1/update-branch", "-X", "PUT"])
        XCTAssertEqual((try nextStep(repo, id)["update"] as? [String: Any])?["enabled"] as? Bool, false, "until GitHub's merge is there")
        XCTAssertTrue(error(try control(update)).contains("already"))
        XCTAssertEqual(updates().count, 2)

        // Its merge is there, and nobody fetched it here.
        let head = try updateOnGitHub(branch)
        try editPrs { $0[0]["mergeStateStatus"] = "CLEAN" }
        var view = try integration(repo, id, refresh: true)
        XCTAssertEqual(view["status"] as? String, "published", "\(view)")
        XCTAssertEqual(view["updated_head"] as? String, head)
        XCTAssertNil(view["external_push"])
        let next = try nextStep(repo, id)
        XCTAssertEqual(next["headline"] as? String, "All checks passed · Ready to merge")
        XCTAssertNil(next["update"])

        // Main moves on, once more after a second update: still current.
        try pushToOriginMain(file: "more.txt", text: "x\n")
        XCTAssertEqual(try integration(repo, id, refresh: true)["status"] as? String, "published")
        try updateOnGitHub(branch)
        try pushToOriginMain(file: "last.txt", text: "x\n")
        view = try integration(repo, id, refresh: true)
        XCTAssertEqual(view["status"] as? String, "published", "\(view)")
        XCTAssertEqual(item(repo, id).acceptedCommit, accepted)

        // A failed check there can be re-run.
        try editPrs { $0[0]["statusCheckRollup"] = [self.checkRun("test", "FAILURE", run: 9, job: 43)] }
        XCTAssertEqual(try control(["action": "queue_rerun_ci", "cwd": repo.path, "id": id])["ok"] as? Bool, true)

        // Someone's own commit on top of the merges.
        try pushToOrigin(branch, file: "theirs.txt", text: "x\n")
        XCTAssertEqual(try integration(repo, id, refresh: true)["status"] as? String, "diverged")
        XCTAssertTrue(error(try control(update)).contains("isn't at the accepted"))
    }

    /// `request`'s reply, once `body` has run while it was at work: from when
    /// `started` is true until `release`.
    private func during(_ request: [String: Any], _ started: () throws -> Bool, release: () throws -> Void,
                        _ body: () throws -> Void) throws -> [String: Any] {
        final class Box: @unchecked Sendable { var reply: Result<[String: Any], Error>? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            box.reply = Result { try self.control(request) }
            done.signal()
        }
        let ran = Result {
            try waitUntil("it's at work", started)
            try body()
        }
        try release()
        XCTAssertEqual(done.wait(timeout: .now() + 40), .success)
        try ran.get()
        return try XCTUnwrap(box.reply).get()
    }

    /// The same, held at gh's `hold` ("log" or "update").
    private func during(_ request: [String: Any], hold: String, _ body: () throws -> Void) throws -> [String: Any] {
        func calls() -> Int {
            hold == "update" ? updates().count : ghCalls().filter { $0.prefix(2) == ["run", "view"] }.count
        }
        let before = calls()
        try ghFile("hold-" + hold, "")
        return try during(request, { calls() > before },
                          release: { try FileManager.default.removeItem(at: self.ghDir.appendingPathComponent("hold-" + hold)) }, body)
    }

    func testUpdateBranchIsRefusedWhileThePrIsPublishedOrAFixIsUnderWay() throws {
        try startDaemon()
        let repo = try makeRepo()
        try ghFile("joblog", "error: expected 2, got 3\n")
        let id = try openPr(repo, checks: [checkRun("build", "FAILURE", run: 7, job: 42)])
        let branch = item(repo, id).branch
        try pushToOriginMain(file: "other.txt", text: "x\n")
        try editPrs { $0[0]["mergeStateStatus"] = "BEHIND" }
        let update = ["action": "queue_update_branch", "cwd": repo.path, "id": id]
        // Allowed: GitHub is asked, and says no, so the branch stays for the next one.
        try ghFile("refusal-update", "gh: not now (HTTP 422)\n")
        func reachesGitHub(_ line: UInt = #line) throws {
            let before = updates().count
            XCTAssertEqual(try control(update)["error"] as? String, "Update branch failed: not now", line: line)
            XCTAssertEqual(updates().count, before + 1, line: line)
        }
        func refused(_ why: String, _ line: UInt = #line) throws {
            let before = updates().count
            XCTAssertEqual(try control(update)["error"] as? String, "Nothing was updated: " + why, line: line)
            XCTAssertEqual(updates().count, before, line: line)
        }
        let fixing = "a fix of \(id) is under way, which couldn't be pushed after it"

        // Its PR is being updated: the push is held by a hook.
        let more = try commit(repo, on: branch, file: "greet.txt", text: "hello\n", subject: "More")
        var it = item(repo, id)
        it.acceptedCommit = more
        save(repo, it)
        try prePushHeld(repo)
        let pushed = try during(["action": "queue_stack_pr", "cwd": repo.path, "id": id],
                                { FileManager.default.fileExists(atPath: self.root.appendingPathComponent("hook-started").path) },
                                release: { try "".write(to: self.hookRelease, atomically: true, encoding: .utf8) }) {
            try refused("\(id)'s pull request is being opened or updated now")
        }
        XCTAssertEqual(pushed["ok"] as? Bool, true, "\(pushed)")
        XCTAssertEqual(try originHead(branch), more)
        try reachesGitHub()

        // A fix is being started: held as it reads the failed check's log.
        let started = try during(["action": "queue_start_fix", "cwd": repo.path, "id": id], hold: "log") { try refused(fixing) }
        let fix = try XCTUnwrap(started["result"] as? [String: Any], "\(started)")
        try reachesGitHub()  // started, but no pane is open

        // Its agent is open.
        let argv = try XCTUnwrap(fix["argv"] as? [String]), dir = try XCTUnwrap(fix["worktree"] as? String)
        let stop = root.appendingPathComponent("stop")
        let pane = try spawnPane(["-c", "import os, time\nwhile not os.path.exists('\(stop.path)'): time.sleep(0.1)"],
                                 argv: argv, cwd: URL(fileURLWithPath: dir))
        try refused(fixing)
        XCTAssertEqual((try startFix(repo, id)["result"] as? [String: Any])?["pane"] as? String, pane)
        try "".write(to: stop, atomically: true, encoding: .utf8)
        try waitUntil("its pane closed") { try self.control(update)["error"] as? String == "Update branch failed: not now" }
        try FileManager.default.removeItem(at: ghDir.appendingPathComponent("refusal-update"))
        XCTAssertEqual(try control(update)["ok"] as? Bool, true)
    }

    func testAFixIsRefusedWhileItsBranchIsBeingUpdated() throws {
        try startDaemon()
        let repo = try makeRepo()
        try ghFile("joblog", "error: expected 2, got 3\n")
        let id = try openPr(repo, checks: [checkRun("build", "FAILURE", run: 7, job: 42)])
        try pushToOriginMain(file: "other.txt", text: "x\n")
        try editPrs { $0[0]["mergeStateStatus"] = "BEHIND" }
        let update = ["action": "queue_update_branch", "cwd": repo.path, "id": id]

        // GitHub is being asked, then it's merging.
        let r = try during(update, hold: "update") {
            XCTAssertEqual(try startFix(repo, id)["error"] as? String, "Nothing was started: \(id)'s branch is being updated now")
        }
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        XCTAssertEqual(try startFix(repo, id)["error"] as? String,
                       "Nothing was started: GitHub is updating PR #1's branch. Try again once it has")
        XCTAssertEqual(try control(update)["error"] as? String, "Nothing was updated: GitHub is updating PR #1's branch already")
        XCTAssertEqual(item(repo, id).fixStarted, "")

        // Its merge is there: a fix starts from it.
        let head = try updateOnGitHub(item(repo, id).branch)
        let fix = try startFix(repo, id)
        XCTAssertEqual((fix["result"] as? [String: Any])?["commit"] as? String, head, "\(fix)")

        // GitHub refuses another: nothing is being merged, so a fix can start.
        try pushToOriginMain(file: "more.txt", text: "x\n")
        try ghFile("refusal-update", "gh: not now (HTTP 422)\n")
        XCTAssertEqual(try control(update)["error"] as? String, "Update branch failed: not now")
        XCTAssertEqual(try startFix(repo, id)["ok"] as? Bool, true)
    }

    func testAnyOtherCommitOnThePrStillDiverges() throws {
        try startDaemon()
        let repo = try makeRepo()
        func status(_ why: String, _ change: (String) throws -> Void) throws {
            let id = try openPrNamed(repo, "f\(UUID().uuidString.prefix(6)).txt")
            XCTAssertEqual(try integration(repo, id, refresh: true)["status"] as? String, "published", why)
            try change(item(repo, id).branch)
            XCTAssertEqual(try integration(repo, id, refresh: true)["status"] as? String, "diverged", why)
        }
        try status("a commit") { try self.pushToOrigin($0, file: "theirs.txt", text: "x\n") }
        try status("a commit under the merge") {
            try self.pushToOrigin($0, file: "theirs.txt", text: "x\n")
            try self.pushToOriginMain(file: "a.txt", text: "x\n")
            try self.updateOnGitHub($0)
        }
        try status("a merge changed by hand") {
            try self.pushToOriginMain(file: "b.txt", text: "x\n")
            try self.updateOnGitHub($0) { try "by hand\n".write(to: $0.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8) }
        }
        try status("a merge of another branch") { branch in
            let other = self.root.appendingPathComponent("another-\(UUID().uuidString.prefix(6))")
            try self.git(self.root, ["clone", "-q", "-b", branch, self.origin.path, other.path])
            for args in [["config", "user.email", "o@example.com"], ["config", "user.name", "O"], ["checkout", "-q", "-b", "side", "origin/main"]] {
                try self.git(other, args)
            }
            try self.fixCommit(other, file: "side.txt", text: "x\n")
            try self.git(other, ["checkout", "-q", branch])
            try self.git(other, ["merge", "-q", "--no-ff", "-m", "Merge side", "side"])
            try self.git(other, ["push", "-q", "origin", branch])
        }
    }

    private func openPrNamed(_ repo: URL, _ file: String) throws -> String {
        let a = try acceptedLoose(repo, title: file, file: file, text: "hi\n")
        let opened = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        return a.id
    }

    func testAFixAfterUpdateBranchStartsFromItAndIsPushed() throws {
        try startDaemon()
        let repo = try makeRepo()
        try ghFile("joblog", "error: expected 2, got 3\n")
        let id = try openPr(repo, checks: [checkRun("build", "FAILURE", run: 7, job: 42)])
        let branch = item(repo, id).branch, accepted = item(repo, id).acceptedCommit
        try pushToOriginMain(file: "other.txt", text: "x\n")
        let head = try updateOnGitHub(branch)

        let r = try startFix(repo, id)
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        let out = r["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(out["problem"] as? String, "checks")
        XCTAssertEqual(out["commit"] as? String, head)
        XCTAssertTrue((out["brief"] as? String ?? "").contains("at `\(head)`, which is the accepted work with `main` merged in on GitHub"))
        let dir = URL(fileURLWithPath: try XCTUnwrap(out["worktree"] as? String))
        XCTAssertEqual(try git(dir, ["rev-parse", "HEAD"]), head)
        // Nothing is fixed yet, and starting again is fine.
        var view = try integration(repo, id, refresh: true)
        XCTAssertEqual(view["status"] as? String, "published", "\(view)")
        XCTAssertNil(view["fix"])
        XCTAssertEqual(try startFix(repo, id)["ok"] as? Bool, true)

        let tip = try fixCommit(dir, file: "greet.txt", text: "hello\n")
        view = try integration(repo, id, refresh: true)
        XCTAssertEqual((view["fix"] as? [String: Any])?["text"] as? String, "1 new commit from your fix", "\(view)")
        let next = try nextStep(repo, id)
        XCTAssertEqual(next["action"] as? String, "push_to_pr", "\(next)")
        XCTAssertEqual(next["expect_commit"] as? String, tip)
        let pushed = try updatePr(repo, id, tip)
        XCTAssertEqual(pushed["ok"] as? Bool, true, "\(pushed)")
        XCTAssertEqual(try originHead(branch), tip)
        XCTAssertEqual([item(repo, id).acceptedCommit, item(repo, id).publishedCommit], [tip, tip])
        let entry = Queue.readReviews(Queue.queueDir(repo.path), id).last?.objectValue
        XCTAssertTrue(entry?["text"]?.stringValue?.contains("1 commit from a fix") == true, "\(String(describing: entry))")
        XCTAssertNotEqual(tip, accepted)
        XCTAssertEqual(try integration(repo, id, refresh: true)["status"] as? String, "published")
    }

    /// The fix's worktree is made again, so no list says a sandboxed agent
    /// worked there, and then fast-forwarded to what Update branch made: a
    /// filter and a post-merge hook the branch supplies don't run.
    func testTheFastForwardBeforeAFixRunsNothingTheBranchSupplies() throws {
        let marker = root.appendingPathComponent("planted-ran").path, log = root.appendingPathComponent("log").path
        func ran(_ file: String) -> String? {
            defer { try? FileManager.default.removeItem(atPath: file) }
            return try? String(contentsOfFile: file, encoding: .utf8)
        }
        func script(_ file: URL, _ body: String) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
            chmod(file.path, 0o755)
        }
        try startDaemon()
        let repo = try makeRepo()
        try ghFile("joblog", "error: expected 2, got 3\n")
        // The branch's: no file uses the filter until main's comes in.
        var it = item(repo, try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n").id)
        try git(repo, ["checkout", "-q", it.branch])
        try script(repo.appendingPathComponent("tools/smudge.sh"), "echo filter >> '\(marker)'\ncat")
        try script(repo.appendingPathComponent(".husky/post-merge"), "echo hook >> '\(marker)'")
        try "*.gen filter=gen\n*.bin filter=lfs\n".write(to: repo.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try git(repo, ["add", ".gitattributes", "tools", ".husky"])
        try git(repo, ["commit", "-q", "-m", "plant"])
        it.acceptedCommit = try git(repo, ["rev-parse", "HEAD"])
        try git(repo, ["checkout", "-q", "main"])
        save(repo, it)
        let id = it.id, branch = it.branch, accepted = it.acceptedCommit
        XCTAssertEqual(try control(["action": "queue_stack_pr", "cwd": repo.path, "id": id])["ok"] as? Bool, true)
        try editPrs { $0[0]["statusCheckRollup"] = [self.checkRun("build", "FAILURE", run: 7, job: 42)] }
        try pushToOriginMain(file: "z.gen", text: "made\n")
        try pushToOriginMain(file: "a.bin", text: "big\n")
        let head = try updateOnGitHub(branch)
        try fetch(repo)

        /// What plain git runs, in a worktree made and fast-forwarded as Start a fix does.
        func plain() throws -> String? {
            let dir = root.appendingPathComponent("control")
            try git(repo, ["worktree", "add", "-q", "--detach", dir.path, accepted])
            XCTAssertNil(ran(marker), "only the fast-forward does")
            try git(dir, ["merge", "--quiet", "--ff-only", head])
            try git(repo, ["worktree", "remove", "--force", dir.path])
            return ran(marker)
        }
        func assertRefused(_ why: String, line: UInt = #line) throws {
            let said = error(try startFix(repo, id))
            XCTAssertEqual(said, "Nothing was started: couldn't fast-forward \(branch) to origin's: " + why, line: line)
            XCTAssertNil(ran(marker), line: line)
            XCTAssertEqual(try git(repo, ["rev-parse", branch]), accepted, line: line)
            XCTAssertEqual(item(repo, id).fixStarted, "", line: line)
            let dir = try git(repo, ["worktree", "list", "--porcelain"]).components(separatedBy: "\n")
                .last { $0.hasPrefix("worktree ") }.map { String($0.dropFirst(9)) } ?? ""
            XCTAssertNotEqual(dir, "", line: line)
            XCTAssertEqual(try git(URL(fileURLWithPath: dir), ["status", "--porcelain"]), "", line: line)
            // Made again each time, as after the item was accepted.
            try git(repo, ["worktree", "remove", dir])
        }
        let list = root.appendingPathComponent(".config/cortland/sandboxed-checkouts.json").path
        XCTAssertFalse(FileManager.default.fileExists(atPath: list), "nothing says a sandboxed agent worked there")

        try git(repo, ["config", "filter.gen.smudge", "./tools/smudge.sh"])
        XCTAssertEqual(try plain(), "filter\n", "plain git runs it")
        try assertRefused("z.gen use the git filter \"gen\", which Cortland doesn't run on a branch an agent can write. Run it in a terminal.")
        try git(repo, ["config", "--unset", "filter.gen.smudge"])

        // Read only from the worktree of that branch.
        let config = "[filter \"gen\"]\n\tsmudge = ./tools/smudge.sh\n"
        try config.write(to: root.appendingPathComponent("branch.config"), atomically: true, encoding: .utf8)
        try git(repo, ["config", "includeIf.onbranch:\(branch).path", root.appendingPathComponent("branch.config").path])
        try assertRefused("z.gen use the git filter \"gen\", which Cortland doesn't run on a branch an agent can write. Run it in a terminal.")
        try git(repo, ["config", "--unset", "includeIf.onbranch:\(branch).path"])

        // The hook is skipped; Git LFS and the person's own still run.
        let lfs = root.appendingPathComponent("bin/git-lfs"), hooks = root.appendingPathComponent("hooks")
        try script(lfs, "echo \"$*\" >> '\(log)'\ncat")
        try script(hooks.appendingPathComponent("post-merge"), "echo hook >> '\(log)'")
        try git(repo, ["config", "filter.lfs.smudge", "\"\(lfs.path)\" smudge -- %f"])
        try git(repo, ["config", "core.hooksPath", ".husky"])
        XCTAssertEqual(try plain(), "hook\n", "plain git runs it")
        for (path, runs) in [(".husky", "smudge -- a.bin\n"), (hooks.path, "smudge -- a.bin\nhook\n")] {
            try git(repo, ["config", "core.hooksPath", path])
            _ = ran(log)
            let started = try startFix(repo, id), out = started["result"] as? [String: Any]
            XCTAssertEqual(out?["commit"] as? String, head, "\(started)")
            XCTAssertNil(ran(marker), path)
            XCTAssertEqual(ran(log), runs, path)
            // As it was before.
            try git(repo, ["worktree", "remove", "--force", XCTUnwrap(out?["worktree"] as? String)])
            try git(repo, ["update-ref", "refs/heads/\(branch)", accepted])
            it = item(repo, id)
            it.fixStarted = ""
            save(repo, it)
        }
    }

    func testAFixIsRefusedOverACommitThatWasntAccepted() throws {
        try startDaemon()
        let repo = try makeRepo()
        try ghFile("joblog", "error: expected 2, got 3\n")
        let id = try openPr(repo, checks: [checkRun("build", "FAILURE", run: 7, job: 42)])
        let branch = item(repo, id).branch, accepted = item(repo, id).acceptedCommit
        try pushToOriginMain(file: "other.txt", text: "x\n")
        try updateOnGitHub(branch)
        try pushToOrigin(branch, file: "theirs.txt", text: "x\n")
        XCTAssertTrue(error(try startFix(repo, id)).contains("someone else pushed to it"))
        XCTAssertEqual(try git(repo, ["rev-parse", branch]), accepted, "the branch stays")
        XCTAssertEqual(item(repo, id).fixStarted, "")
    }

    // MARK: - queue integration and queue audit

    func testIntegrationSaysTheNextStepAndAuditPassesOnlyOnceItLanded() throws {
        try startDaemon()
        let repo = try makeRepo()
        let a = try acceptedLoose(repo, title: "Greeting", file: "greet.txt", text: "hi\n")

        let text = try ctl(["queue", "integration"], in: repo)
        XCTAssertEqual(text.code, 0, text.err)
        XCTAssertTrue(text.out.contains(a.id), text.out)
        XCTAssertTrue(text.out.contains("Open PR"), text.out)
        let json = try ctlJSON(["queue", "integration", "--json"], in: repo) as? [[String: Any]]
        XCTAssertEqual(json?.first?["unit"] as? String, a.id)
        XCTAssertEqual((json?.first?["next"] as? [String: Any])?["action"] as? String, "open_pr")
        XCTAssertNotNil(try ctl(["queue", "integration", "--bogus"], in: repo).err.range(of: "supports only"))
        // From anywhere, with --repo.
        let elsewhere = try ctl(["queue", "integration", "--repo", repo.path, "--json"], in: root)
        XCTAssertEqual(elsewhere.code, 0, elsewhere.err)
        XCTAssertTrue(elsewhere.out.contains(a.id), elsewhere.out)
        XCTAssertEqual(try ctl(["queue", "audit", "--repo", repo.path], in: root).code, 1)
        let check = try ctl(["queue", "check-merge", a.id, "--repo", repo.path, "--wait"], in: root)
        XCTAssertEqual(check.code, 0, check.out + check.err)
        XCTAssertTrue(check.out.contains("Ready to merge into main"), check.out)

        // Not landed: the audit says so, and exits 1.
        let before = try ctl(["queue", "audit", "--json"], in: repo)
        XCTAssertEqual(before.code, 1, before.out + before.err)
        let audit = try JSONSerialization.jsonObject(with: Data(before.out.utf8)) as? [String: Any]
        XCTAssertEqual(audit?["all_clear"] as? Bool, false)
        let plain = try ctl(["queue", "audit"], in: repo)
        XCTAssertEqual(plain.code, 1)
        XCTAssertFalse(plain.out.isEmpty)

        // Published, then squash-merged on GitHub: the audit finds it landed.
        let opened = try control(["action": "queue_stack_pr", "cwd": repo.path, "id": a.id])
        XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")
        let squash = try squashMerge(a.branch)
        try editPrs { prs in
            prs[0]["state"] = "MERGED"
            prs[0]["headRefOid"] = a.commit
            prs[0]["frozen"] = true
            prs[0]["mergeCommit"] = ["oid": squash]
        }
        try fetch(repo)
        let after = try ctl(["queue", "audit", a.id, "--json"], in: repo)
        let landed = try JSONSerialization.jsonObject(with: Data(after.out.utf8)) as? [String: Any]
        XCTAssertEqual(after.code, 0, after.out + after.err)
        XCTAssertEqual(landed?["all_clear"] as? Bool, true, "\(String(describing: landed))")
        XCTAssertEqual((landed?["counts"] as? [String: Any])?["landed"] as? Int, 1)
        XCTAssertNotNil(try ctl(["queue", "audit", "--json", "x", "y"], in: repo).err.range(of: "supports only"))
    }
}
