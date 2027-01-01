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
if me != "unreported": ipc({"action": "agent_status", "status": "busy", "protocol_version": 2})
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
    private func startDaemon(_ name: String = "d", prPace: String = "1") throws -> Daemon {
        try write(Self.binaryDirectory.path, to: "ctl")
        let d = Daemon(process: Process(), socket: root.path + "/run/\(name).sock", control: root.path + "/run/\(name)c.sock")
        d.process.executableURL = Self.binaryDirectory.appendingPathComponent("cortlandd")
        d.process.arguments = ["--socket", d.socket, "--control-socket", d.control, "--config", configPath, "--idle-timeout", "60000"]
        d.process.environment = ["HOME": root.path, "PATH": root.path + "/bin:/usr/bin:/bin", "GIT_TRACE": gitTrace,
                                 "CORTLAND_DAEMON_BUILD_ID": "one", "CORTLANDD_PR_PACE": prPace]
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

    // MARK: - Their open PRs

    /// GitHub for these: `pr view` prints gh/<number>.json, `run rerun`
    /// succeeds, and with a file gh/out nobody is signed in. Every call is
    /// logged with its time.
    private static let gitHub = #"""
#!/usr/bin/python3
import json, os, sys, time
d = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[0]))), "gh")
args = sys.argv[1:]
with open(os.path.join(d, "log"), "a") as f: f.write(json.dumps([time.time(), args]) + "\n")
if os.path.exists(os.path.join(d, "out")):
    sys.exit(sys.stderr.write("To get started with GitHub CLI, please run:  gh auth login\n") and 4)
if args[:2] == ["pr", "view"]:
    print(open(os.path.join(d, args[2].rsplit("/", 1)[1] + ".json")).read())
elif args[:2] != ["run", "rerun"]:
    sys.exit(sys.stderr.write("gh: not here (HTTP 403)\n") and 1)
"""#

    private func useGitHub() throws {
        try FileManager.default.createDirectory(atPath: root.path + "/gh", withIntermediateDirectories: true)
        try write(Self.gitHub, to: "bin/gh", mode: 0o755)
    }

    private func ghCalls() -> [(at: Double, args: [String])] {
        let log = (try? String(contentsOfFile: root.path + "/gh/log", encoding: .utf8)) ?? ""
        return log.split(separator: "\n").compactMap {
            guard let o = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [Any], o.count == 2,
                  let at = o[0] as? Double, let args = o[1] as? [String] else { return nil }
            return (at, args)
        }
    }

    /// A repository with one accepted item, whose PR #n is open.
    private struct WithPr {
        let root: String, unit: String, head: String, n: Int
        var branch: String { "queue/pr\(n)" }
    }

    private func commit(_ repo: String, _ text: String, _ subject: String) throws -> String {
        try (text + "\n").write(toFile: repo + "/code.txt", atomically: true, encoding: .utf8)
        try git(repo, ["add", "code.txt"])
        try git(repo, ["commit", "-q", "-m", subject])
        return try git(repo, ["rev-parse", "HEAD"])
    }

    private func makePr(_ name: String, _ n: Int) throws -> WithPr {
        let repo = try makeRepo(name), branch = "queue/pr\(n)"
        _ = try commit(repo, "start", "start")
        try git(root.path, ["init", "-q", "--bare", "-b", "main", repo + ".git"])
        try git(repo, ["remote", "add", "origin", repo + ".git"])
        try git(repo, ["checkout", "-q", "-b", branch])
        let head = try commit(repo, "done", "Do it")
        try git(repo, ["checkout", "-q", "main"])
        try git(repo, ["push", "-q", "origin", "main", branch])
        let id = try add(repo, "Work in \(name)")
        try change(repo, id) {
            $0.state = .done
            $0.base = "main"
            $0.branch = branch
            $0.acceptedCommit = head
            $0.publishedCommit = head
            $0.acceptedBy = "you"
            $0.prUrl = "https://github.com/o/r/pull/\(n)"
            $0.prBranch = branch
        }
        return WithPr(root: repo, unit: id, head: head, n: n)
    }

    /// What GitHub says of its PR from now on; a check with no conclusion runs.
    private func say(_ p: WithPr, _ checks: [(name: String, conclusion: String)], state: String = "OPEN", merge: String = "",
                     run: Int = 5) throws {
        let rollup: [[String: Any]] = checks.map {
            ["__typename": "CheckRun", "name": $0.name, "workflowName": "CI", "status": $0.conclusion.isEmpty ? "IN_PROGRESS" : "COMPLETED",
             "conclusion": $0.conclusion, "startedAt": "2026-12-21T10:00:00Z",
             "detailsUrl": "https://github.com/o/r/actions/runs/\(run)/job/\(run)8"]
        }
        let pr: [String: Any] = ["url": "https://github.com/o/r/pull/\(p.n)", "number": p.n, "state": state, "headRefName": p.branch,
                                 "headRefOid": p.head, "baseRefName": "main", "isCrossRepository": false,
                                 "mergeCommit": merge.isEmpty ? NSNull() : ["oid": merge] as Any, "statusCheckRollup": rollup]
        try write(String(decoding: JSONSerialization.data(withJSONObject: pr), as: UTF8.self), to: "gh/\(p.n).json")
    }

    private func prEntries(_ repo: String) throws -> [OverviewWork] {
        let all = try JSONDecoder().decode([String: JSONValue].self, from: JSONSerialization.data(withJSONObject: ask("queue_overview")))
        return OverviewWork.list(all, in: repo, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
    }

    private func waitForStatus(_ p: WithPr, _ status: String) throws {
        var last = "no entry"
        try waitUntil("PR #\(p.n) says \(status), not \(last)") {
            last = try self.prEntries(p.root).first?.status ?? "no entry"
            return last == status
        }
    }

    /// Its card's next step in its own repository's queue, which is read for it.
    private func cardStep(_ p: WithPr) throws -> [String: JSONValue] {
        let list = try JSONDecoder().decode([String: JSONValue].self,
                                            from: JSONSerialization.data(withJSONObject: ask("queue_list", ["cwd": p.root])))
        let view = QueuePanel.view(items: list["items"]?.arrayValue ?? [], stacks: list["stacks"]?.arrayValue ?? [], nowMs: 0)
        return view["needs"]?.arrayValue?.compactMap(\.objectValue).first { $0["id"]?.stringValue == p.unit }?["next"]?.objectValue ?? [:]
    }

    /// CI failed, CI running, a conflict and one that's ready, in four
    /// repositories that nothing but the list uses: each PR is an entry, and
    /// says and offers what its card in its own queue does.
    func test_queueOverviewHasEachOpenPr() throws {
        try useGitHub()
        try startDaemon(prPace: "0")
        let one = try makePr("one", 7), two = try makePr("two", 8), three = try makePr("three", 9), four = try makePr("four", 4)
        try say(one, [("build", "FAILURE")])
        try say(two, [("build", "SUCCESS"), ("tests", "")])
        try say(three, [("build", "SUCCESS")])
        try say(four, [("build", "SUCCESS")])
        // On origin's main since: the same line, changed otherwise.
        _ = try commit(three.root, "theirs", "Other work")
        try git(three.root, ["push", "-q", "origin", "main"])
        try waitUntil("all are kept") { try self.roots().count == 4 && self.kept(self.first)?.count == 4 }
        stop(first)
        try startDaemon(prPace: "0.005")

        let want = [(one, "CI failed · build", "Fix with an agent"), (two, "CI running", "View PR"),
                    (three, "Conflict with main · 1 file", "Fix with an agent"),
                    (four, "All checks passed · Ready to merge", "View PR")]
        for (p, status, label) in want {
            try waitForStatus(p, status)
            let all = try prEntries(p.root), e = try XCTUnwrap(all.first)
            XCTAssertEqual(all.count, 1, "accepted work with a PR is that entry only")
            XCTAssertEqual(e.title, "PR #\(p.n) · Work in \((p.root as NSString).lastPathComponent)")
            XCTAssertEqual(e.next["label"], .string(label))
            XCTAssertEqual(e.checked, "")
            XCTAssertEqual(try entry(p.root)["needs_you"] as? Int, 0)
        }
        let text = try ctl("queue", "list", "--all").out
        for (p, status, _) in want {
            XCTAssertTrue(text.contains("PR #\(p.n) · Work in \((p.root as NSString).lastPathComponent)\n         \(status)\n"), text)
        }
        // As its card.
        for (p, _, _) in want {
            let card = try cardStep(p), e = try XCTUnwrap(try prEntries(p.root).first)
            XCTAssertEqual(.string(e.status), card["headline"])
            for k in ["action", "label", "enabled", "expect_commit", "also", "update", "note", "pane"] {
                XCTAssertEqual(e.next[k], card[k], "\(k) of PR #\(p.n)")
            }
        }
    }

    /// The accepted work of `makePr`, on no PR.
    private func makeAccepted(_ name: String, _ n: Int) throws -> WithPr {
        let p = try makePr(name, n)
        try change(p.root, p.unit) {
            $0.prUrl = ""
            $0.prBranch = ""
            $0.publishedCommit = ""
        }
        return p
    }

    /// A pane with the agent its fix was started with, open until the file
    /// stop-<unit> is there; its id.
    private func openFix(_ p: WithPr, in dir: String, sandboxed: Bool = false) throws -> String {
        let pane = UUID().uuidString.lowercased()
        var meta: [String: JSONValue] = ["paneId": .string(pane), "argv": .array([.string("claude"), .string("Fix \(p.unit) with me: it conflicts")])]
        if sandboxed { meta.merge(["sandbox": .bool(true), "sandboxRoot": .string(dir)]) { $1 } }
        try spawn(["/bin/sh", "-c", "while [ ! -e \"$1\" ]; do sleep 0.1; done", "sh", root.path + "/stop-" + p.unit], in: dir, meta: meta)
        return pane
    }

    /// The entry's status and its button.
    private func says(_ p: WithPr) throws -> [String] {
        let e = try prEntries(p.root).first { $0.id == p.unit }
        return [e?.status ?? "no entry", e?.next["label"]?.stringValue ?? "no button"]
    }
    private func waitFor(_ p: WithPr, _ status: String, _ label: String) throws {
        var last: [String] = []
        try waitUntil("it says \(status), \(label), not \(last)") {
            last = try self.says(p)
            return last == [status, label]
        }
    }

    /// Accepted work with no PR that conflicts with main: All says and offers
    /// what its card does, also as the fix's agent opens, commits and closes,
    /// which it hears of by itself. Answering runs no git.
    func test_queueOverviewSaysAcceptedWorkAsItsCard() throws {
        try useGitHub()
        try startDaemon()
        let p = try makeAccepted("one", 7), clash = "Conflict with main · 1 file"
        func same(_ line: UInt = #line) throws {
            let card = try cardStep(p), next = try XCTUnwrap(try prEntries(p.root).first).next
            XCTAssertFalse(card.isEmpty, line: line)
            for k in ["action", "label", "enabled", "expect_commit", "pane"] { XCTAssertEqual(next[k], card[k], k, line: line) }
            XCTAssertEqual(try entry(p.root)["needs_you"] as? Int, 1, line: line)
        }
        XCTAssertFalse(try cardStep(p).isEmpty)  // the queue is in use
        try waitFor(p, "Accepted, ready for a PR", "Open PR")
        try same()

        // Main moves on origin; the card's Refresh finds it, and All hears of it.
        let other = root.path + "/elsewhere"
        try git(root.path, ["clone", "-q", p.root + ".git", other])
        for (k, v) in [("user.email", "t@example.com"), ("user.name", "T")] { try git(other, ["config", k, v]) }
        _ = try commit(other, "theirs", "Other work")
        try git(other, ["push", "-q", "origin", "main"])
        try git(p.root, ["fetch", "-q", "origin"])
        _ = try ask("queue_show", ["cwd": p.root, "id": p.unit, "refresh": true])
        try waitFor(p, clash, "Fix with an agent")
        try same()

        let dir = try XCTUnwrap(try ask("queue_start_fix", ["cwd": p.root, "id": p.unit])["worktree"] as? String)
        let heard = Heard(try attachWindow())
        defer { heard.stop() }
        /// Longer than the watch's pace with no event, so the next one is the next change's.
        func quiet() throws {
            for _ in 0..<8 {
                heard.clear()
                usleep(3_000_000)
                if heard.roots.isEmpty { return }
            }
            XCTFail("events go on: \(heard.roots)")
        }
        try quiet()
        let pane = try openFix(p, in: dir)
        try waitUntil("the window hears its agent opened") { heard.roots.contains(p.root) }
        XCTAssertEqual(try says(p), [clash, "Go to agent"])
        XCTAssertEqual(try prEntries(p.root).first?.next["pane"], .string(pane))
        try same()

        try quiet()
        func runs() -> Int { FileManager.default.contents(atPath: gitTrace)?.count ?? 0 }
        let before = runs()
        XCTAssertGreaterThan(before, 0, "the trace works")
        for _ in 0..<4 { XCTAssertEqual(try says(p), [clash, "Go to agent"]) }
        XCTAssertEqual(runs(), before, "it ran git")

        let tip = try commit(dir, "fixed", "Fix it")
        try waitUntil("the window hears of its commit") { heard.roots.contains(p.root) }
        try waitFor(p, "1 new commit from your fix", "Open PR")
        XCTAssertEqual(try prEntries(p.root).first?.next["expect_commit"], .string(tip))
        try same()

        // Taken back, and its pane closed: a fix can be started again.
        try git(dir, ["reset", "-q", "--hard", p.head])
        try waitFor(p, clash, "Go to agent")
        try quiet()
        try write("", to: "stop-" + p.unit)
        try waitUntil("the window hears its agent closed") { heard.roots.contains(p.root) }
        XCTAssertEqual(try says(p), [clash, "Fix with an agent"])
        try same()
    }

    /// What a fix's agent is doing, on its card and in All, which say the same,
    /// and to the window by itself, without git: each state, its own checks in
    /// line and running, and nothing once its pane closes. Never the command.
    func test_queueSaysWhatAFixsAgentIsDoing() throws {
        try write(String(contentsOfFile: configPath, encoding: .utf8) + "heavy_checks = 1\n", to: "config/config.toml")
        try startDaemon()
        let p = try makeAccepted("one", 7), clash = "Conflict with main · 1 file"
        _ = try commit(p.root, "theirs", "Other work")
        try git(p.root, ["push", "-q", "origin", "main"])
        _ = try ask("queue_show", ["cwd": p.root, "id": p.unit, "refresh": true])
        try waitFor(p, clash, "Fix with an agent")
        let started = try ask("queue_start_fix", ["cwd": p.root, "id": p.unit])
        let dir = try XCTUnwrap(started["worktree"] as? String), argv = try XCTUnwrap(started["argv"] as? [String])
        let window = FixWindow(try attachWindow(), p.unit)
        defer { window.stop() }

        // Panes that do what they're told: the fix's agent, and another in the repository.
        try write(#"""
        d=$(dirname "$0")
        while [ ! -e "$d/stop-$1" ]; do
          if [ -e "$d/tell-$1" ]; then mv "$d/tell-$1" "$d/told-$1"; . "$d/told-$1"; rm "$d/told-$1"; fi
          sleep 0.05
        done
        """#, to: "told.sh")
        func open(_ name: String, in dir: String, _ argv: [String]) throws -> String {
            let pane = UUID().uuidString.lowercased()
            try spawn(["/bin/sh", root.path + "/told.sh", name], in: dir,
                      meta: ["paneId": .string(pane), "argv": .array(argv.map { .string($0) })])
            return pane
        }
        func tell(_ name: String, _ script: String) throws {
            try write(script, to: "tell.tmp")
            try FileManager.default.moveItem(atPath: root.path + "/tell.tmp", toPath: root.path + "/tell-" + name)
            try waitUntil("\(name) did it") {
                ["tell-", "told-"].allSatisfy { !FileManager.default.fileExists(atPath: self.root.path + "/" + $0 + name) }
            }
        }
        let bin = Self.binaryDirectory.path
        func hook(_ status: String, _ payload: String = "{}") throws {
            try tell("fix", "printf '%s' '\(payload)' | '\(bin)/cortland-agent-status' \(status)\n")
        }
        func starts(_ command: String) -> String {
            #"{"cwd":"/tmp","hook_event_name":"PreToolUse","tool_name":"Bash","tool_use_id":"t1","tool_input":{"command":"\#(command)"}}"#
        }
        let verify = "'\(bin)/cortland-ctl' verify --wait >/dev/null 2>&1 &\nkid=$!\n"
        func line() throws -> [String: JSONValue] {
            let card = try cardStep(p)["agent"], all = try prEntries(p.root).first { $0.id == p.unit }?.next["agent"]
            XCTAssertEqual(card, all, "its card and All")
            return card?.objectValue ?? [:]
        }
        func says(_ text: String, _ line_: UInt = #line) throws {
            try waitUntil("the window hears '\(text)', not \(window.lines)") { window.lines.last == text }
            XCTAssertEqual(try line()["text"]?.stringValue, text, line: line_)
        }
        let working = "An agent is fixing it · ", waits = "The fix's agent is waiting for you"

        XCTAssertEqual(try line(), [:])
        _ = try open("other", in: p.root, ["sh"])
        let pane = try open("fix", in: dir, argv)
        // No hook has said anything: open, and no more than that.
        try says("An agent is open on this fix")
        XCTAssertNil(try line()["since"])
        XCTAssertEqual(try self.says(p), [clash, "Go to agent"])

        // Working, in its hooks' words where they have some. No git runs, and nothing is read again.
        try hook("busy")
        try says(working + "Working")
        XCTAssertNotNil(try line()["since"])
        func runs() -> Int { FileManager.default.contents(atPath: gitTrace)?.count ?? 0 }
        XCTAssertGreaterThan(runs(), 0, "the trace works")
        var ran = -1
        try waitUntil("what was asked for is over") {
            ran = runs()
            window.clearQueue()
            usleep(3_000_000)
            return runs() == ran && window.queueEvents == 0
        }
        try hook("busy", starts("TOKEN=hunter2 swift test"))
        try waitUntil("the window hears of its tests") { window.lines.last == working + "Running tests" }
        usleep(2_500_000)
        XCTAssertEqual(runs(), ran, "it ran git")
        XCTAssertEqual(window.queueEvents, 0)
        try says(working + "Running tests")

        // In line behind another pane's checks, which aren't its own; stopped there, then its turn.
        try tell("other", verify)
        try waitUntil("the other's checks run") { window.held > 0 }
        try says(working + "Running tests")
        try tell("fix", verify)
        try says(working + "Waiting for a checks slot")
        try tell("fix", "kill $kid\n")
        try says(working + "Running tests")
        try tell("fix", verify)
        try says(working + "Waiting for a checks slot")
        try window.answer()
        try waitUntil("its checks run") { window.held > 0 }
        try says(working + "Running the checks")
        // A question beats them.
        try hook("ready")
        try says(waits)
        try hook("busy", starts("swift test"))
        try says(working + "Running the checks")
        try window.answer()
        try says(working + "Running tests")
        // Asked for from elsewhere, for this pane: not its own.
        let heard = window.lines.count
        _ = try ask("verify_run", ["pane_id": pane])
        try waitUntil("they run") { window.held > 0 }
        usleep(1_000_000)
        XCTAssertEqual(window.lines.count, heard, "\(window.lines)")
        try says(working + "Running tests")
        try window.answer()

        // Its turn ended with nothing committed.
        try hook("done", #"{"hook_event_name":"Stop"}"#)
        try says(waits)
        XCTAssertEqual(try self.says(p), [clash, "Go to agent"])

        // Commits, while it's still at work, then not.
        try hook("busy", starts("deploy hunter2"))
        try says(working + "Running a command")
        _ = try commit(dir, "fixed", "Fix it")
        try waitFor(p, "1 new commit from your fix", "Open PR")
        XCTAssertEqual(try line()["text"], .string("The fix's agent is still working · Running a command"))
        try hook("done", #"{"hook_event_name":"Stop"}"#)
        try waitUntil("its line goes") { try line() == [:] }
        XCTAssertEqual(try self.says(p), ["1 new commit from your fix", "Open PR"])
        try hook("ready")
        try waitUntil("it asked") { try line()["text"] == .string(waits) }

        // Taken back; then its pane closes, and the line goes.
        try git(dir, ["reset", "-q", "--hard", p.head])
        try waitFor(p, clash, "Go to agent")
        try hook("busy")
        try says(working + "Working")
        try write("", to: "stop-fix")
        try waitUntil("the window hears it closed") { window.lines.last == "" }
        try waitFor(p, clash, "Fix with an agent")
        XCTAssertEqual(try line(), [:])

        XCTAssertFalse(window.wire.contains("hunter2"))
        for action in ["queue_list", "queue_overview"] {
            let said = try JSONSerialization.data(withJSONObject: ask(action, ["cwd": p.root]))
            XCTAssertFalse(String(decoding: said, as: UTF8.self).contains("hunter2"))
        }
        let qdir = Queue.queueDir(p.root)
        for file in try FileManager.default.subpathsOfDirectory(atPath: qdir).map({ qdir + "/" + $0 }) + [storePath] {
            guard let kept = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            XCTAssertFalse(kept.contains("hunter2") || kept.contains("Running a command"), file)
        }
        try write("", to: "stop-other")
    }

    /// The window: what it hears of a fix's agent, and the checks it's asked to run, which end as told.
    private final class FixWindow: @unchecked Sendable {
        private let lock = NSLock()
        private let client: DaemonTestClient
        private var said: [String] = []
        private var queues = 0
        private var heard = ""
        private var asked: [Int] = []
        private var stopped = false

        init(_ client: DaemonTestClient, _ unit: String) {
            self.client = client
            Thread.detachNewThread { [self] in
                while !lock.withLock({ stopped }) {
                    guard let message = try? client.next() else {
                        usleep(20_000)
                        continue
                    }
                    lock.withLock { note(message, unit) }
                }
            }
        }

        private func note(_ message: DaemonMessage, _ unit: String) {
            if case .forwardRequest(let r) = message, r.request["action"]?.stringValue == "verify_run" { asked.append(r.reqId) }
            guard case .stateEvent(let e) = message else { return }
            heard += (try? JSONEncoder().encode(e)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            if e["kind"]?.stringValue == "queue" { queues += 1 }
            guard e["kind"]?.stringValue == "queue_activity", e["unit"]?.stringValue == unit else { return }
            let next: [String: JSONValue] = ["action": .string("go_to_agent"), "agent": .object([:])]
            said.append(QueueNext.agentLine(next, live: e["agent"]?.objectValue ?? [:])["text"]?.stringValue ?? "")
        }

        var lines: [String] { lock.withLock { said } }
        var wire: String { lock.withLock { heard } }
        var queueEvents: Int { lock.withLock { queues } }
        var held: Int { lock.withLock { asked.count } }
        func clearQueue() { lock.withLock { queues = 0 } }
        func stop() { lock.withLock { stopped = true } }
        func answer() throws {
            let ids = lock.withLock {
                defer { asked = [] }
                return asked
            }
            for id in ids {
                try client.send(.forwardResponse(ForwardResponseMessage(reqId: id, response: [
                    "ok": .bool(true), "result": .object(["status": .string("passed")]),
                ])))
            }
        }
    }

    /// A worker, its reviewer, their lead, a fix's agent and a pane with no
    /// queue work: what each does and for what, to the window as it changes and
    /// to one that attaches. Tests a worker runs itself are on its row too, and
    /// don't stay there. Never the command.
    func test_queueAgentsSayWhatTheyDoAndWhatFor() throws {
        // Every agent does what it's told, by its name.
        try write(#"""
        d=$(dirname "$0")
        say() { printf '%s' "$2" | "$(cat "$d/ctl")/cortland-agent-status" "$1"; }
        while [ ! -e "$d/stop-$1" ]; do
          if [ -e "$d/tell-$1" ]; then mv "$d/tell-$1" "$d/told-$1"; . "$d/told-$1"; rm "$d/told-$1"; fi
          sleep 0.05
        done
        """#, to: "told.sh")
        for (program, name) in [("claude", "worker"), ("reviewer", "reviewer")] {
            try write("#!/bin/sh\nexec /bin/sh '\(root.path)/told.sh' \(name)\n", to: "bin/" + program, mode: 0o755)
        }
        func tell(_ name: String, _ script: String) throws {
            try write(script + "\n", to: "tell.tmp")
            try FileManager.default.moveItem(atPath: root.path + "/tell.tmp", toPath: root.path + "/tell-" + name)
            try waitUntil("\(name) did it") {
                ["tell-", "told-"].allSatisfy { !FileManager.default.fileExists(atPath: self.root.path + "/" + $0 + name) }
            }
        }
        func tool(_ event: String, _ name: String, _ key: String, _ value: String) -> String {
            #"say busy '{"cwd":"/tmp","hook_event_name":"\#(event)","tool_name":"\#(name)","tool_use_id":"t1","tool_input":{"\#(key)":"\#(value)"}}'"#
        }
        let tests = tool("PreToolUse", "Bash", "command", "TOKEN=hunter2 swift test"), stop = #"say done '{"hook_event_name":"Stop"}'"#

        try startDaemon()
        let p = try makeAccepted("one", 7)
        _ = try commit(p.root, "theirs", "Other work")
        try git(p.root, ["push", "-q", "origin", "main"])
        _ = try ask("queue_show", ["cwd": p.root, "id": p.unit, "refresh": true])
        try waitFor(p, "Conflict with main · 1 file", "Fix with an agent")
        var window = try WorkWindow(connect(), control: first.control, config: configPath)
        defer { window.stop() }
        // What `cortland-ctl events` hears meanwhile.
        let events = try DaemonSocket.connect(first.control)
        defer { close(events) }
        let hear = Data("{\"action\":\"events\"}\n".utf8)
        XCTAssertEqual(hear.withUnsafeBytes { Darwin.write(events, $0.baseAddress, $0.count) }, hear.count)
        func says(_ pane: String, _ text: String, _ line: UInt = #line) throws {
            try waitUntil("the window hears '\(text)' (line \(line)), not '\(window.says(pane))'") { window.says(pane) == text }
        }
        func open(_ name: String, in dir: String, _ argv: [String]) throws -> String {
            let pane = UUID().uuidString.lowercased()
            try spawn(["/bin/sh", root.path + "/told.sh", name], in: dir,
                      meta: ["paneId": .string(pane), "argv": .array(argv.map { .string($0) })])
            return pane
        }

        // No queue work.
        let plain = try open("plain", in: p.root, ["claude"])
        try tell("plain", tool("PreToolUse", "Edit", "file_path", "/hunter2"))
        try says(plain, "Editing files | ")

        // A fix's agent, before its hooks say anything and after.
        let started = try ask("queue_start_fix", ["cwd": p.root, "id": p.unit])
        let fix = try open("fix", in: try XCTUnwrap(started["worktree"] as? String), try XCTUnwrap(started["argv"] as? [String]))
        let isFor = " | Fixing \(p.unit) · Work in one"
        try says(fix, isFor)
        try tell("fix", tests)
        try says(fix, "Running tests" + isFor)

        // A lead of a running item, and of one that's only ready.
        let two = try makeRepo("two"), lead = try open("lead", in: two, ["claude"])
        try tell("lead", "say busy '{}'")
        func led(_ title: String) throws -> String {
            // Not sandboxed: the tests run in a sandbox, where no other can start.
            let spec = "---\ntitle: \(title)\ndone_when: It works.\nsandbox: false\nlead: \(lead)\n---\nDo it.\n"
            return try XCTUnwrap(try ask("queue_add", ["cwd": two, "text": spec])["id"] as? String)
        }
        let later = try led("Sort it later")
        try says(lead, " | Leads \(later) · Sort it later")
        let id = try led("Sort it")
        try says(lead, " | Leads \(later) and 1 more · Sort it later")
        _ = try ask("queue_ready", ["cwd": two, "id": id])
        _ = try ask("queue_start", ["cwd": two])
        func item() -> QueueItem { (try? Queue.loadItem(Queue.queueDir(two), id).get()) ?? QueueItem(id: id) }
        var pane = ""
        try waitUntil("its worker's pane is known: \(item().state) \(item().reason) \(window.panes)") {
            pane = window.pane { $0.hasSuffix("Working on \(id) · Sort it") } ?? ""
            return !pane.isEmpty
        }
        let works = " | Working on \(id) · Sort it", leads = " | Leads \(id) and 1 more"
        try says(lead, leads + " · Sort it")
        func step() throws -> [String: Any] { try items(two).first { $0["id"] as? String == id }?["step"] as? [String: Any] ?? [:] }
        func row(_ text: String, _ line: UInt = #line) throws {
            var last = ""
            try waitUntil("its row says \(text) (line \(line)), not \(last)") {
                last = try step()["text"] as? String ?? ""
                return last == text
            }
        }

        // The lead at its own turn: its own activity, nothing of its worker's.
        try tell("lead", tool("PreToolUse", "Read", "file_path", "/hunter2"))
        try tell("worker", tests)
        try says(pane, "Running tests" + works)
        try says(lead, "Reading the code" + leads + " · Sort it")
        try row("Running tests")
        XCTAssertEqual(try step()["since"] as? String, window.since(pane), "the run's own time")
        // Its turn over, its worker at it: said as the worker's.
        try tell("lead", stop)
        try says(lead, leads + " · its worker is running tests")
        XCTAssertEqual(window.since(lead), nil)

        // A window that attaches has them all in its snapshot.
        let before = window
        window = try WorkWindow(connect(), control: first.control, config: configPath)
        before.stop()
        XCTAssertEqual(window.snapshot, before.panes.filter { !$0.value.isEmpty })
        XCTAssertEqual(Set(window.snapshot.keys), [plain, fix, lead, pane])

        // Reading isn't on its row, which isn't asked for again.
        try tell("worker", tool("PostToolUse", "Bash", "command", "TOKEN=hunter2 swift test"))
        try says(pane, "Thinking" + works)
        try row("Working")
        settle()
        window.clearQueue()
        try tell("worker", tool("PreToolUse", "Read", "file_path", "/hunter2"))
        try says(pane, "Reading the code" + works)
        settle()
        XCTAssertEqual(window.queueEvents, 0)
        XCTAssertEqual(try step()["text"] as? String, "Working")
        // A run over before it was told of, that a list may have read meanwhile.
        try tell("worker", tests + "\n" + stop)
        try waitUntil("the lists read it again") { window.queueEvents > 0 }
        try row("Working")
        try says(pane, works)
        try says(lead, leads + " · Sort it")

        // It reports, and its reviewer reads.
        try tell("worker", "\"$(cat \"$d/ctl\")/cortland-ctl\" report 'Done.' >/dev/null 2>&1")
        var reviewer = ""
        let deadline = Date() + 60
        while reviewer.isEmpty && Date() < deadline {
            try window.answer()
            reviewer = window.pane { $0.hasSuffix("Reviewing \(id) · Sort it") } ?? ""
            usleep(50_000)
        }
        XCTAssertFalse(reviewer.isEmpty, "\(item().state) \(item().reason) \(window.panes)")
        try tell("reviewer", tool("PreToolUse", "Read", "file_path", "/hunter2"))
        try says(reviewer, "Reading the code | Reviewing \(id) · Sort it")
        try says(lead, leads + " · Sort it")

        // A program that ends, and one whose fix's pane closes: nothing any more.
        for (name, of) in [("lead", lead), ("fix", fix), ("plain", plain)] {
            try write("", to: "stop-" + name)
            try says(of, " | ")
            XCTAssertEqual(window.panes[of], [:])
        }

        // Only what changed, to the window alone, and never the command.
        XCTAssertEqual(window.repeats + before.repeats, 0)
        for heard in [before, window] { XCTAssertFalse(heard.wire.contains("hunter2")) }
        let overview = String(decoding: try JSONSerialization.data(withJSONObject: ask("queue_overview")), as: UTF8.self)
        XCTAssertFalse(overview.contains("hunter2"))
        XCTAssertEqual(fcntl(events, F_SETFL, O_NONBLOCK), 0)
        var streamed = Data(), buf = [UInt8](repeating: 0, count: 65536)
        while case let n = read(events, &buf, buf.count), n > 0 { streamed.append(contentsOf: buf[..<n]) }
        let stream = String(decoding: streamed, as: UTF8.self)
        XCTAssertTrue(stream.contains(plain), "the stream works")
        for word in ["agent_work", "Sort it", "Running tests", "hunter2"] { XCTAssertFalse(stream.contains(word), word) }
    }

    /// A window: what it's told of every pane's agent (`agent_work`), and the checks it's asked to run, which pass.
    private final class WorkWindow: @unchecked Sendable {
        typealias Work = [String: JSONValue]
        private let lock = NSLock()
        private let client: DaemonTestClient
        let snapshot: [String: Work]
        private var told: [String: Work]
        private var again = 0
        private var queues = 0
        private var heard = ""
        private var asked: [Int] = []
        private var stopped = false

        init(_ client: DaemonTestClient, control: String, config: String) throws {
            self.client = client
            try client.send(.windowAttach(WindowAttachRequest(controlSocketPath: control, configPath: config, headlessChecks: true)))
            let ack = try client.next { (m: DaemonMessage) -> WindowAttachAck? in if case .windowAttachAck(let a) = m { return a } else { return nil } }
            snapshot = (ack.snapshot?["agentWork"]?.objectValue ?? [:]).compactMapValues(\.objectValue)
            told = snapshot
            Thread.detachNewThread { [self] in
                while !lock.withLock({ stopped }) {
                    guard let message = try? client.next() else {
                        usleep(20_000)
                        continue
                    }
                    lock.withLock { note(message) }
                }
            }
        }

        private func note(_ message: DaemonMessage) {
            if case .forwardRequest(let r) = message, r.request["action"]?.stringValue == "verify_run" { asked.append(r.reqId) }
            guard case .stateEvent(let e) = message else { return }
            if e["kind"]?.stringValue == "queue" { queues += 1 }
            guard e["kind"]?.stringValue == "agent_work" else { return }
            heard += (try? JSONEncoder().encode(e)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            for (pane, work) in e["panes"]?.objectValue ?? [:] {
                if told[pane] ?? [:] == work.objectValue { again += 1 }
                told[pane] = work.objectValue
            }
        }

        /// "Running tests | Working on qczcd · <title>".
        private static func words(_ work: Work) -> String {
            QueueNext.doingText(work["doing"]?.objectValue ?? [:], nowMs: 0) + " | " + QueueNext.workForText(work, nowMs: 0)
        }
        func says(_ pane: String) -> String { Self.words(panes[pane] ?? [:]) }
        func pane(_ which: (String) -> Bool) -> String? { panes.first { which(Self.words($0.value)) }?.key }
        func since(_ pane: String) -> String? { panes[pane]?["doing"]?.objectValue?["since"]?.stringValue }
        var panes: [String: Work] { lock.withLock { told } }
        /// Panes told again with nothing new.
        var repeats: Int { lock.withLock { again } }
        var wire: String { lock.withLock { heard } }
        var queueEvents: Int { lock.withLock { queues } }
        func clearQueue() { lock.withLock { queues = 0 } }
        func stop() { lock.withLock { stopped = true } }
        func answer() throws {
            let ids = lock.withLock {
                defer { asked = [] }
                return asked
            }
            for id in ids {
                try client.send(.forwardResponse(ForwardResponseMessage(reqId: id, response: [
                    "ok": .bool(true), "result": .object(["status": .string("passed")]),
                ])))
            }
        }
    }

    /// The same in repositories nobody has opened since cortlandd started, where
    /// the fix's agent went on: with an open PR and without one. What was kept
    /// is from a cortlandd that kept less. No runner is made.
    func test_queueOverviewHasAFixsAgentWhereOnlyListed() throws {
        try useGitHub()
        try startDaemon(prPace: "0")
        let three = try makeAccepted("three", 9), four = try makePr("four", 4), both = [three, four]
        try say(four, [("build", "SUCCESS")])
        for p in both {
            try change(p.root, p.unit) {
                $0.fixStarted = "2026-12-28T10:00:00Z"
                $0.ranSandboxed = "false"
            }
        }
        try waitUntil("both are kept") { try self.kept(self.first)?.count == 2 }
        settle()
        stop(first)
        for p in both {
            _ = try commit(p.root, "theirs", "Other work")
            try git(p.root, ["push", "-q", "origin", "main"])
            // A runner made by the way would know nothing of this.
            try Queue.saveRunner(Queue.queueDir(p.root), QueueRunnerState(paused: "By hand")).get()
        }
        let kept = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: storePath)))
            as? [String: [String: [String: [String: Any]]]])
        let all = kept.mapValues { $0.mapValues { $0.mapValues { $0.filter { $0.key != "view" } } } }
        try write(String(decoding: JSONSerialization.data(withJSONObject: all), as: UTF8.self), to: "config/queue-roots.json")
        try startDaemon(prPace: "0.005")

        let clash = "Conflict with main · 1 file"
        for p in both {
            try waitFor(p, clash, "Fix with an agent")
            let pane = try openFix(p, in: p.root, sandboxed: p.unit == three.unit)
            try waitFor(p, clash, "Go to agent")
            XCTAssertEqual(try prEntries(p.root).first?.next["pane"], .string(pane))
        }
        // A sandboxed agent's is kept on its item there too, and only that one's.
        try waitUntil("it's kept") { try Queue.loadItem(Queue.queueDir(three.root), three.unit).get().ranSandboxed == "true" }
        XCTAssertEqual(try Queue.loadItem(Queue.queueDir(four.root), four.unit).get().ranSandboxed, "false")

        try git(three.root, ["checkout", "-q", three.branch])
        let tip = try commit(three.root, "fixed", "Fix it")
        try waitFor(three, "1 new commit from your fix", "Open PR")
        XCTAssertEqual(try prEntries(three.root).first?.next["expect_commit"], .string(tip))
        try write("", to: "stop-" + four.unit)
        try waitFor(four, clash, "Fix with an agent")
        for p in both {
            let runner = try XCTUnwrap(try entry(p.root)["runner"] as? [String: Any])
            XCTAssertEqual(runner["running"] as? Bool, false)
            XCTAssertEqual(runner["paused_why"] as? String, "By hand", "a runner was made")
        }
    }

    /// Merged on GitHub: the entry goes, and its repository with it, as nothing
    /// else is open there. Nobody asks about it again.
    func test_queueOverviewDropsAMergedPr() throws {
        try useGitHub()
        try startDaemon(prPace: "0.005")
        let two = try makePr("two", 8)
        try say(two, [("build", "SUCCESS")])
        try waitForStatus(two, "All checks passed · Ready to merge")
        // Squashed in: git alone can't tell.
        let squash = try commit(two.root, "done", "Do it (#8)")
        try git(two.root, ["push", "-q", "origin", "main"])
        try git(two.root, ["reset", "-q", "--hard", "HEAD~1"])
        try say(two, [("build", "SUCCESS")], state: "MERGED", merge: squash)
        try waitUntil("its repository goes") { try self.roots().isEmpty }
        try waitUntil("the kept list forgets it") { try self.kept(self.first) == [] }
        XCTAssertEqual(try Queue.loadItem(Queue.queueDir(two.root), two.unit).get().prDismissed, two.branch, "as Dismiss records it")
        settle()
        let asked = ghCalls().count
        settle()
        XCTAssertEqual(ghCalls().count, asked)
    }

    /// gh signed out: what was last known stays, with how old it is, also over
    /// a restart, and the button is the card's Refresh. Signed in, it's as ever.
    func test_queueOverviewKeepsWhatAPrLastSaid() throws {
        try useGitHub()
        try startDaemon(prPace: "0.005")
        let two = try makePr("two", 8)
        try say(two, [("build", "FAILURE")])
        try waitForStatus(two, "CI failed · build")
        try write("", to: "gh/out")
        func stale() throws {
            try waitUntil("it says when it was checked") { try self.prEntries(two.root).first?.checked.isEmpty == false }
            let e = try XCTUnwrap(try prEntries(two.root).first)
            XCTAssertEqual([e.status, e.checked], ["CI failed · build", "Last checked less than a minute ago"])
            XCTAssertEqual(e.next["action"], .string("refresh"))
            XCTAssertEqual(e.next["enabled"], .bool(true))
            XCTAssertEqual(try entry(two.root)["needs_you"] as? Int, 0)
        }
        try stale()
        let pr = try XCTUnwrap((try entry(two.root)["prs"] as? [[String: Any]])?.first)
        XCTAssertFalse((pr["error"] as? String ?? "").isEmpty, "why it couldn't be checked")
        XCTAssertEqual(try cardStep(two)["action"], .string("refresh"))

        stop(first)
        try startDaemon(prPace: "0.005")
        try stale()
        try FileManager.default.removeItem(atPath: root.path + "/gh/out")
        try waitUntil("it's checked again") { try self.prEntries(two.root).first?.checked == "" }
        let e = try XCTUnwrap(try prEntries(two.root).first)
        XCTAssertEqual(e.status, "CI failed · build")
        XCTAssertEqual(e.next["action"], .string("start_fix"))
    }

    /// Its button, in one of two repositories: GitHub is asked about that PR
    /// again first, and only that one's checks are re-run.
    func test_queueOverviewButtonActsInItsOwnRepository() throws {
        try useGitHub()
        try startDaemon(prPace: "0.05")
        let one = try makePr("one", 7), two = try makePr("two", 8)
        try say(one, [("build", "FAILURE")])
        try say(two, [("tests", "CANCELLED")], run: 6)
        try waitForStatus(one, "CI failed · build")
        try waitUntil("PR #8 offers Re-run CI") { try self.prEntries(two.root).first?.next["action"] == .string("rerun_ci") }
        let before = ghCalls().count
        _ = try ask("queue_rerun_ci", ["id": two.unit, "cwd": two.root])
        let since = ghCalls().dropFirst(before).map(\.args)
        let rerun = try XCTUnwrap(since.firstIndex { $0.prefix(2) == ["run", "rerun"] }, "\(since)")
        XCTAssertEqual(Array(since[rerun].prefix(4)), ["run", "rerun", "6", "--failed"])
        XCTAssertTrue(since[..<rerun].contains { $0.prefix(2) == ["pr", "view"] && $0[2].hasSuffix("/pull/8") }, "\(since)")
        func reruns() -> Int { ghCalls().filter { $0.args.prefix(2) == ["run", "rerun"] }.count }
        XCTAssertEqual(reruns(), 1)
        try waitForStatus(two, "CI running")
        XCTAssertEqual(try prEntries(one.root).first?.status, "CI failed · build")

        // Passed by now, which the entry doesn't know: nothing is re-run.
        try say(two, [("tests", "SUCCESS")], run: 6)
        XCTAssertEqual(try ask("queue_rerun_ci", ["id": two.unit, "cwd": two.root])["ci"] as? String, "pass")
        XCTAssertEqual(reruns(), 1)
    }

    /// Many repositories after a restart: one starts at a time. The list asked
    /// for again and again asks GitHub nothing.
    func test_queueOverviewSpreadsItsPrLookups() throws {
        try useGitHub()
        try startDaemon(prPace: "0")
        for n in 2...6 { try say(try makePr("r\(n)", n), [("build", "SUCCESS")]) }
        try waitUntil("all are kept") { try self.roots().count == 5 && self.kept(self.first)?.count == 5 }
        stop(first)
        try? FileManager.default.removeItem(atPath: root.path + "/gh/log")
        // 2 s: 1 s, so 4 s for the five, as a busy machine starts a gh late; five minutes: over two.
        try startDaemon(prPace: "0.5")
        _ = try ask("queue_overview")
        try waitUntil("every PR was asked about, not only \(self.ghCalls())") { Set(self.ghCalls().map { $0.args[2] }).count == 5 }
        let calls = ghCalls()
        XCTAssertEqual(calls.count, 5)
        let took = (calls.last?.at ?? 0) - (calls.first?.at ?? 0)
        XCTAssertGreaterThanOrEqual(took, 1.5, "\(calls)")
        for _ in 0..<5 { _ = try ask("queue_overview") }
        settle()
        XCTAssertEqual(ghCalls().count, 5)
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
        // As the phone starts one, before its agent has reported and after.
        for name in ["unreported", "phoned"] {
            try write(Self.agent, to: "bin/" + name, mode: 0o755)
            try spawn(["/bin/sh", "-c", "cd '\(one)' && exec '\(root.path)/bin/\(name)' 'Fix \(id) with me: it conflicts'"], in: one)
        }
        for name in ["claude", "reviewer", "fixer", "unreported", "phoned"] {
            let refused = try said(name)
            XCTAssertTrue(refused.hasPrefix("exit 1") && refused.contains("Not from a queue worker's or reviewer's pane"),
                          "\(name): \(refused)")
        }
    }
}
