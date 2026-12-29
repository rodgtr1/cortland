import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest

/// Every repository with open work (queue_overview, queue list --all) through
/// the real cortlandd and cortland-ctl, as cortland-linux's
/// tests/daemon_tests.cpp has it, under the same names.
final class QueueOverviewDaemonTests: XCTestCase {
    private var root: URL!
    private var configPath: String!
    private var first: Daemon!
    private var clients: [DaemonTestClient] = []
    private var daemons: [Daemon] = []

    private struct Daemon {
        let process: Process
        let socket: String
        let control: String
    }

    private static var binaryDirectory: URL {
        Bundle(for: QueueOverviewDaemonTests.self).bundleURL.deletingLastPathComponent()
    }
    /// Every git cortlandd runs is written here (GIT_TRACE), and every gh.
    private var gitTrace: String { root.path + "/git.trace" }
    private var ghTrace: String { root.path + "/gh.trace" }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortland-overview-\(UUID().uuidString.prefix(8))")
        for d in ["config", "bin", "out"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        configPath = root.path + "/config/config.toml"
        try write("#!/bin/sh\necho \"$@\" >> '\(ghTrace)'\nexit 1\n", to: "bin/gh", mode: 0o755)
        try write(Self.agent, to: "bin/claude", mode: 0o755)
        try write(Self.agent, to: "bin/reviewer", mode: 0o755)
        try write("""
        [approval]
        mode = "ask"
        [verify]
        commands = ["true"]
        [queue]
        worker = "\(root.path)/bin/claude --session-id 1234abcd-5678"
        reviewer = "\(root.path)/bin/reviewer"
        review = "suggest"

        """, to: "config/config.toml")
    }

    override func tearDown() {
        clients.forEach { $0.close() }
        clients = []
        for d in daemons where d.process.isRunning { stop(d) }
        daemons = []
        if let root {
            chmod(root.path + "/shut/.cortland/queue", 0o755)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(atPath: root.path + ".worktrees")
        }
    }

    /// A pane's agent. It says it's busy, keeps what `queue list --all` says
    /// there in out/<name>.<how>, then does its part: the worker reports, the
    /// reviewer gives its verdict on the item the file `rid` names.
    private static let agent = #"""
#!/usr/bin/python3
import json, os, socket, subprocess, sys, time
root = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[0])))
me = os.path.basename(sys.argv[0])
def ipc(obj):
    obj.setdefault("pane_id", os.environ["CORTLAND_PANE_ID"])
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(os.environ["CORTLAND_SOCKET_PATH"])
    s.sendall((json.dumps(obj) + "\n").encode())
    data = b""
    while b"\n" not in data:
        b = s.recv(65536)
        if not b: break
        data += b
    s.close()
ipc({"action": "agent_status", "status": "busy", "protocol_version": 2})
r = subprocess.run([os.path.join(open(os.path.join(root, "ctl")).read(), "cortland-ctl"), "queue", "list", "--all"],
                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
out = os.path.join(root, "out", me)
with open(out + ".tmp", "w") as f: f.write("exit %d\n%s" % (r.returncode, r.stdout.decode()))
os.rename(out + ".tmp", out)
time.sleep(0.3)
if me == "claude": ipc({"action": "task_report", "text": "Did it."})
elif me == "reviewer":
    ipc({"action": "queue_verdict", "id": open(os.path.join(root, "rid")).read(), "verdict": "accept", "text": "Fine."})
time.sleep(120)
"""#

    // MARK: - Helpers

    private func write(_ text: String, to name: String, mode: Int = 0o644) throws {
        try text.write(toFile: root.path + "/" + name, atomically: true, encoding: .utf8)
        chmod(root.path + "/" + name, mode_t(mode))
    }

    @discardableResult
    private func startDaemon(_ name: String = "d") throws -> Daemon {
        try write(Self.binaryDirectory.path, to: "ctl")
        let d = Daemon(process: Process(), socket: root.path + "/run/\(name).sock", control: root.path + "/run/\(name)c.sock")
        d.process.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        d.process.arguments = ["--socket", d.socket, "--control-socket", d.control, "--config", configPath, "--idle-timeout", "60000"]
        d.process.environment = ["HOME": root.path, "PATH": root.path + "/bin:/usr/bin:/bin", "GIT_TRACE": gitTrace,
                                 "CORTLAND_DAEMON_BUILD_ID": "one"]
        d.process.currentDirectoryURL = root
        d.process.standardError = FileHandle.nullDevice
        try d.process.run()
        daemons.append(d)
        if name == "d" { first = d }
        try waitUntil("cortlandd listens") {
            DaemonSocket.isControlSocketAlive(d.socket) && DaemonSocket.isControlSocketAlive(d.control)
        }
        return d
    }

    private func stop(_ d: Daemon) {
        if let fd = try? DaemonSocket.connect(d.socket) {
            let client = DaemonTestClient(fd: fd)
            if (try? client.hello()) != nil {
                try? client.send(.killAll)
                _ = try? client.next()
            }
            client.close()
        }
        d.process.terminate()
        d.process.waitUntilExit()
    }

    private func connect() throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(first.socket))
        clients.append(client)
        try client.hello()
        return client
    }

    private func attachWindow() throws -> DaemonTestClient {
        let client = try connect()
        try client.send(.windowAttach(WindowAttachRequest(controlSocketPath: first.control, configPath: configPath, headlessChecks: true)))
        _ = try client.next { if case .windowAttachAck = $0 { return true } else { return nil } }
        return client
    }

    /// The roots of the `queue` events a window hears.
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        private var stopped = false
        var roots: [String] { lock.withLock { said } }
        func clear() { lock.withLock { said = [] } }
        func stop() { lock.withLock { stopped = true } }
        init(_ client: DaemonTestClient) {
            Thread.detachNewThread { [self] in
                while !lock.withLock({ stopped }) {
                    guard let message = try? client.next() else {
                        usleep(20_000)
                        continue
                    }
                    if case .stateEvent(let e) = message, e["kind"]?.stringValue == "queue" {
                        lock.withLock { said.append(e["root"]?.stringValue ?? "") }
                    }
                }
            }
        }
    }

    private func waitUntil(_ what: @autoclosure () throws -> String, timeout: TimeInterval = 30, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(50_000)
        }
        throw DaemonTestError("timed out waiting until \(try what())")
    }

    /// A repository, by its root as cortlandd names it.
    private func makeRepo(_ name: String) throws -> String {
        let repo = root.path + "/" + name
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"],
                     ["commit", "-q", "--allow-empty", "-m", "init"]] { try git(repo, args) }
        try write(".cortland/\n", to: name + "/.git/info/exclude")
        return (repo as NSString).resolvingSymlinksInPath
    }

    @discardableResult
    private func git(_ dir: String, _ args: [String]) throws -> String {
        try run(URL(fileURLWithPath: "/usr/bin/git"), ["-C", dir] + args, env: ["HOME": root.path, "PATH": "/usr/bin:/bin"]).out
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func run(_ program: URL, _ args: [String], env: [String: String]) throws -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = program
        p.arguments = args
        p.currentDirectoryURL = root
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// cortland-ctl, run from a folder in no repository.
    private func ctl(_ args: String...) throws -> (code: Int32, out: String) {
        try run(Self.binaryDirectory.appendingPathComponent("cortland-ctl"), args,
                env: ["CORTLAND_SOCKET_PATH": first.control, "HOME": root.path, "PATH": "/usr/bin:/bin"])
    }

    private func ask(_ action: String, _ more: [String: Any] = [:], of daemon: Daemon? = nil) throws -> [String: Any] {
        let fd = try DaemonSocket.connect((daemon ?? first).control)
        defer { close(fd) }
        var data = try JSONSerialization.data(withJSONObject: more.merging(["action": action]) { $1 })
        data.append(0x0a)
        XCTAssertEqual(data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }, data.count)
        var got = Data(), buf = [UInt8](repeating: 0, count: 65536)
        while !got.contains(0x0a) {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            got.append(contentsOf: buf[..<n])
        }
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: got) as? [String: Any])
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(action): \(reply)")
        return reply["result"] as? [String: Any] ?? [:]
    }

    /// Adds an item as you do; its id.
    private func add(_ repo: String, _ title: String, ready: Bool = false) throws -> String {
        try XCTUnwrap(try ask("queue_add", ["cwd": repo, "text": "Do it.", "title": title, "ready": ready,
                                            "done_when": "It works."])["id"] as? String)
    }

    private func repos(of daemon: Daemon? = nil) throws -> [[String: Any]] {
        try XCTUnwrap(try ask("queue_overview", of: daemon)["repos"] as? [[String: Any]])
    }
    private func roots(of daemon: Daemon? = nil) throws -> [String] { try repos(of: daemon).compactMap { $0["root"] as? String }.sorted() }
    private func entry(_ repo: String) throws -> [String: Any] { try repos().first { $0["root"] as? String == repo } ?? [:] }
    private func items(_ repo: String) throws -> [[String: Any]] { try entry(repo)["items"] as? [[String: Any]] ?? [] }

    /// Until no folder event is still on its way.
    private func settle() { usleep(1_500_000) }

    private func change(_ repo: String, _ id: String, _ edit: (inout QueueItem) -> Void) throws {
        let dir = Queue.queueDir(repo)
        var it = try Queue.loadItem(dir, id).get()
        edit(&it)
        try Queue.saveItem(dir, it).get()
    }

    /// The rail's badge for that repository, as its window counts it.
    private func badge(_ repo: String) throws -> Int {
        let list = try JSONDecoder().decode([String: JSONValue].self,
                                            from: JSONSerialization.data(withJSONObject: ask("queue_list", ["cwd": repo])))
        let view = QueuePanel.view(items: list["items"]?.arrayValue ?? [], stacks: list["stacks"]?.arrayValue ?? [], nowMs: 0)
        return QueuePanel.attention(counts: view["counts"]?.objectValue ?? [:], proposals: list["proposals"]?.arrayValue?.count ?? 0)
    }

    private var storePath: String { root.path + "/config/queue-roots.json" }
    private var runners: QueueRunnerStore { QueueRunnerStore(path: root.path + "/config/queue-runners.json") }
    /// The roots kept for a cortlandd; nil when it has no list.
    private func kept(_ daemon: Daemon) throws -> [String]? {
        guard let data = FileManager.default.contents(atPath: storePath) else { return nil }
        let all = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        return all[daemon.socket]?.keys.sorted()
    }

    /// A program in a pane of its own.
    private func spawn(_ args: [String], in repo: String, meta: [String: JSONValue] = [:]) throws {
        let id = UUID().uuidString.lowercased()
        let client = try connect()
        var all: [String: JSONValue] = ["paneId": .string(id), "cwd": .string(repo), "argv": .array(args.map { .string($0) })]
        all.merge(meta) { $1 }
        try client.send(.spawn(SpawnRequest(
            sessionId: id, program: args[0], args: Array(args.dropFirst()), cwd: repo,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "CORTLAND_SOCKET_PATH=\(first.control)", "CORTLAND_PANE_ID=\(id)"],
            replaceEnv: true, cols: 80, rows: 24, meta: all)))
        let reply = try client.next { if case .spawned(let r) = $0 { return r } else { return nil } }
        XCTAssertTrue(reply.ok, reply.error ?? "")
    }

    /// What `queue list --all` said in the pane whose agent has that name.
    private func said(_ name: String) throws -> String {
        let path = root.path + "/out/" + name
        try waitUntil("\(name) asked", timeout: 60) { FileManager.default.fileExists(atPath: path) }
        return try String(contentsOfFile: path, encoding: .utf8)
    }

    // MARK: - The list

    /// Three repositories, one of which changes: it alone is read again, the
    /// window hears of it by the event it had, and no answer runs git or gh.
    func test_queueOverviewReadsOnlyWhatChanged() throws {
        try startDaemon()
        let one = try makeRepo("one"), two = try makeRepo("two"), three = try makeRepo("three")
        XCTAssertEqual(try roots(), [])
        let a = try add(one, "First"), c = try add(three, "Third")
        _ = try add(two, "Second")
        // At once, and kept for the next cortlandd, for you only.
        let all = [one, two, three].sorted()
        XCTAssertEqual(try roots(), all)
        XCTAssertEqual(try kept(first), all)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: storePath)[.posixPermissions] as? Int, 0o600)

        let plan = "---\nstack: true\ntitle: Parser\ndone_when: It works.\n---\n## One\nDo.\n## Two\nDo.\n## Three\nDo.\n"
        let added = try ask("queue_add", ["cwd": two, "text": plan])
        let stack = try XCTUnwrap(added["stack"] as? String, "\(added)")
        let phase2 = try XCTUnwrap(try items(two).first { $0["title"] as? String == "Two" }?["id"] as? String)
        // The others' files change too, but elsewhere, which no folder event
        // tells: read again, their new titles would show.
        let others = [(one, a, "First"), (three, c, "Third")]
        for (repo, id, _) in others {
            let path = Queue.itemPath(Queue.queueDir(repo), id), elsewhere = root.path + "/out/" + id
            try FileManager.default.moveItem(atPath: path, toPath: elsewhere)
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: elsewhere)
        }
        settle()
        for (repo, id, title) in others {
            XCTAssertEqual(try items(repo).first?["title"] as? String, title)
            let text = try String(contentsOfFile: root.path + "/out/" + id, encoding: .utf8)
            try write(text.replacingOccurrences(of: title, with: "Read again"), to: "out/" + id)
        }

        let heard = Heard(try attachWindow())
        defer { heard.stop() }
        settle()
        heard.clear()
        try change(two, phase2) {
            $0.state = .review
            $0.checks = "pass"
        }
        var st = try Queue.loadStack(Queue.queueDir(two), stack).get()
        st.prUrl = "https://github.com/a/b/pull/37"
        try Queue.saveStack(Queue.queueDir(two), st).get()
        try waitUntil("the window hears") { !heard.roots.isEmpty }
        settle()
        XCTAssertEqual(Set(heard.roots), [two])

        func traces() -> [Int] { [gitTrace, ghTrace].map { FileManager.default.contents(atPath: $0)?.count ?? 0 } }
        let before = traces()
        XCTAssertGreaterThan(before[0], 0, "the trace works")
        let whole = try ask("queue_overview")
        for _ in 0..<3 { _ = try ask("queue_overview") }
        XCTAssertEqual(traces(), before, "it ran git or gh")

        XCTAssertEqual(whole["needs_you"] as? Int, 1)
        XCTAssertEqual(try items(one).first?["title"] as? String, "First")
        XCTAssertEqual(try items(three).first?["title"] as? String, "Third")
        let r = try entry(two)
        XCTAssertEqual(r["name"] as? String, "two")
        XCTAssertEqual(r["needs_you"] as? Int, 1)
        XCTAssertEqual(try badge(two), 1)
        XCTAssertEqual((r["runner"] as? [String: Any])?["running"] as? Bool, false)
        let open = try items(two)
        XCTAssertEqual(open.count, 4)
        let phase = try XCTUnwrap(open.first { $0["id"] as? String == phase2 })
        XCTAssertEqual(phase["state"] as? String, "review")
        XCTAssertEqual(phase["stack"] as? [String: String], ["id": stack, "title": "Parser"])
        XCTAssertEqual(phase["phase"] as? [String: Int], ["number": 2, "total": 3])
        XCTAssertEqual((phase["needs"] as? [String: Any])?["kind"] as? String, "review")
        let pr = try XCTUnwrap(phase["pr"] as? [String: Any])
        XCTAssertEqual(pr["url"] as? String, "https://github.com/a/b/pull/37")
        XCTAssertEqual(pr["number"] as? Int, 37)

        // A change its folder does tell of: now it's read.
        try write("", to: "one/.cortland/queue/notes.txt")
        try waitUntil("the first is read again") { try self.items(one).first?["title"] as? String == "Read again" }
        XCTAssertEqual(try items(three).first?["title"] as? String, "Third")
    }

    /// The last item accepted: it still counts while it waits for its PR, as
    /// on the badge, and the repository goes once it's merged. Dropped: at once.
    func test_queueOverviewDropsARepoWithNothingOpen() throws {
        try startDaemon()
        let one = try makeRepo("one"), two = try makeRepo("two")
        let a = try add(one, "First"), b = try add(two, "Second")
        XCTAssertEqual(try roots(), [one, two])
        _ = try ask("queue_drop", ["cwd": two, "id": b])
        XCTAssertEqual(try roots(), [one])
        XCTAssertEqual(try kept(first), [one])

        try git(one, ["checkout", "-q", "-b", "queue/first"])
        try git(one, ["commit", "-q", "--allow-empty", "-m", "work"])
        let commit = try git(one, ["rev-parse", "HEAD"])
        try git(one, ["checkout", "-q", "main"])
        try change(one, a) {
            $0.state = .done
            $0.branch = "queue/first"
            $0.acceptedCommit = commit
        }
        try waitUntil("it waits for its PR") { (try self.entry(one)["ready"] as? [Any])?.count == 1 }
        let waits = try entry(one)
        XCTAssertEqual((waits["items"] as? [Any])?.count, 0)
        XCTAssertEqual((waits["ready"] as? [[String: Any]])?.first?["id"] as? String, a)
        XCTAssertEqual(waits["needs_you"] as? Int, 1)
        XCTAssertEqual(try badge(one), 1)

        settle()
        let heard = Heard(try attachWindow())
        defer { heard.stop() }
        settle()
        heard.clear()
        try git(one, ["merge", "-q", "--no-ff", "-m", "merge", "queue/first"])
        try waitUntil("the window hears it's merged") { heard.roots.contains(one) }
        XCTAssertEqual(try roots(), [])
        XCTAssertEqual(try badge(one), 0)
        XCTAssertEqual(try roots(), [])
        XCTAssertEqual(try kept(first), [])
    }

    /// After a restart the list is as it was, with nobody using those queues;
    /// the first time ever, it's the repositories whose runner was on. Being
    /// listed starts no runner, whatever a runner.json says.
    func test_queueOverviewOutlastsARestartAndStartsNothing() throws {
        try startDaemon()
        let one = try makeRepo("one"), two = try makeRepo("two")
        _ = try add(one, "First")
        let b = try add(two, "Second", ready: true)
        XCTAssertEqual(try roots(), [one, two])
        stop(first)
        let qdir = Queue.queueDir(two)
        try Queue.saveRunner(qdir, QueueRunnerState(on: true)).get()  // not started on this cortlandd
        func files() throws -> [String: Date] {
            try FileManager.default.subpathsOfDirectory(atPath: two + "/.cortland").reduce(into: [:]) {
                $0[$1] = try FileManager.default.attributesOfItem(atPath: two + "/.cortland/" + $1)[.modificationDate] as? Date
            }
        }
        let before = try files()

        try startDaemon()
        XCTAssertEqual(try roots(), [one, two])
        _ = try attachWindow()
        XCTAssertEqual(try items(two).first?["id"] as? String, b)
        usleep(6_000_000)  // past a tick of the queue's clock
        XCTAssertEqual((try entry(two)["runner"] as? [String: Any])?["running"] as? Bool, false)
        XCTAssertEqual(try files(), before, "something was started or written there")
        XCTAssertEqual(runners.roots(daemon: first.socket), [])
        // A change there is seen, though nothing has used its queue since.
        try change(two, b) {
            $0.state = .blocked
            $0.reason = "Which colour?"
        }
        try waitUntil("its question shows") { try self.entry(two)["needs_you"] as? Int == 1 }
        XCTAssertEqual((try items(two).first?["needs"] as? [String: Any])?["text"] as? String, "Which colour?")

        // The first time: from queue-runners.json, this cortlandd's only.
        clients.forEach { $0.close() }
        clients = []
        stop(first)
        try FileManager.default.removeItem(atPath: storePath)
        try runners.setStarted(root: two, daemon: first.socket, on: true).get()
        try runners.setStarted(root: one, daemon: "/elsewhere/cortlandd.sock", on: true).get()
        try Queue.saveRunner(qdir, QueueRunnerState()).get()
        try startDaemon()
        XCTAssertEqual(try roots(), [two])
    }

    /// A repository deleted, one that can't be read, and two of one name.
    func test_queueOverviewWithoutAFolder() throws {
        try startDaemon()
        let gone = try makeRepo("gone"), shut = try makeRepo("shut")
        let work = try makeRepo("work/api"), home = try makeRepo("home/api")
        for r in [gone, shut, work, home] { _ = try add(r, "Do") }
        XCTAssertEqual(try roots().count, 4)
        for r in [work, home] { XCTAssertEqual(try entry(r)["name"] as? String, "api") }
        XCTAssertEqual(try entry(work)["label"] as? String, "work/api")
        XCTAssertEqual(try entry(home)["label"] as? String, "home/api")
        XCTAssertEqual(try entry(gone)["label"] as? String, "gone")

        // One in use, its runner on.
        _ = try ask("queue_start", ["cwd": gone])
        settle()
        try FileManager.default.removeItem(atPath: gone)
        XCTAssertEqual(try roots(), [shut, work, home].sorted())
        XCTAssertEqual(try kept(first)?.contains(gone), false)
        usleep(6_000_000)  // past a tick of the queue's clock
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone), "its folder came back")

        XCTAssertEqual(chmod(Queue.queueDir(shut), 0), 0)
        stop(first)
        try startDaemon()
        XCTAssertEqual(try roots(), [home, work])
        XCTAssertEqual(try kept(first)?.contains(shut), true)
        XCTAssertEqual(chmod(Queue.queueDir(shut), 0o755), 0)
        XCTAssertEqual(try roots(), [home, shut, work])

        // One only listed.
        try FileManager.default.removeItem(atPath: home)
        XCTAssertEqual(try roots(), [shut, work])
        XCTAssertEqual(try entry(work)["label"] as? String, "api")
        XCTAssertEqual(try kept(first), [shut, work])
        settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: home), "its folder came back")
    }

    /// A second cortlandd (a development build's) has a list of its own.
    func test_queueOverviewIsPerCortlandd() throws {
        try startDaemon()
        let one = try makeRepo("one"), two = try makeRepo("two")
        _ = try add(one, "First")
        XCTAssertEqual(try roots(), [one])
        let other = try startDaemon("e")
        XCTAssertEqual(try roots(of: other), [])
        _ = try ask("queue_add", ["cwd": two, "text": "Do it."], of: other)
        XCTAssertEqual(try roots(of: other), [two])
        XCTAssertEqual(try roots(), [one])
        XCTAssertEqual(try kept(first), [one])
        XCTAssertEqual(try kept(other), [two])
    }

    // MARK: - Who may ask

    /// Refused from a sandboxed pane; the person's cortland-ctl prints it, as
    /// text or JSON, and so does that of an agent of theirs.
    func test_queueOverviewRefusedFromASandbox() throws {
        try startDaemon()
        let one = try makeRepo("one"), two = try makeRepo("two")
        _ = try add(one, "First")
        _ = try add(two, "Secret plans")
        for name in ["boxed", "plain"] { try write(Self.agent, to: "bin/" + name, mode: 0o755) }
        try spawn([root.path + "/bin/boxed"], in: one, meta: ["sandbox": .bool(true), "sandboxRoot": .string(one)])
        let refused = try said("boxed")
        XCTAssertTrue(refused.hasPrefix("exit 1"), refused)
        XCTAssertTrue(refused.contains("A sandboxed pane can only use its own repository's queue: not every repository's"), refused)
        XCTAssertFalse(refused.contains("Secret"), refused)
        try spawn([root.path + "/bin/plain"], in: one)
        let agents = try said("plain")
        XCTAssertTrue(agents.hasPrefix("exit 0") && agents.contains("Secret plans"), agents)

        let text = try ctl("queue", "list", "--all")
        XCTAssertEqual(text.code, 0, text.out)
        for part in ["Secret plans", "two · runner off", "Draft"] { XCTAssertTrue(text.out.contains(part), text.out) }
        let json = try ctl("queue", "list", "--all", "--json")
        let object = try JSONSerialization.jsonObject(with: Data(json.out.utf8)) as? [String: Any]
        XCTAssertEqual((object?["repos"] as? [Any])?.count, 2, json.out)
        XCTAssertEqual(try ctl("queue", "list", "--all", "--state", "ready").code, 1)
        XCTAssertEqual(try ctl("queue", "--repo", one, "list", "--all").code, 1)
    }

    /// Nor from a queue worker's, a reviewer's or a fix's agent's pane.
    func test_queueOverviewRefusedFromWorkers() throws {
        try startDaemon()
        let one = try makeRepo("one")
        _ = try attachWindow()
        // Not sandboxed: the tests run in a sandbox, where no other can start.
        let spec = "---\ntitle: Sort it\ndone_when: It works.\nsandbox: false\n---\nDo it.\n"
        let id = try XCTUnwrap(try ask("queue_add", ["cwd": one, "text": spec, "ready": true])["id"] as? String)
        try write(id, to: "rid")
        _ = try ask("queue_start", ["cwd": one])
        try write(Self.agent, to: "bin/fixer", mode: 0o755)
        try spawn([root.path + "/bin/fixer", "Fix \(id) with me: it conflicts"], in: one)
        for name in ["claude", "reviewer", "fixer"] {
            let refused = try said(name)
            XCTAssertTrue(refused.hasPrefix("exit 1") && refused.contains("Not from a queue worker's or reviewer's pane"),
                          "\(name): \(refused)")
        }
    }
}
