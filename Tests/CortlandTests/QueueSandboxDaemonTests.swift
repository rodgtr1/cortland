import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import XCTest
@testable import Cortland

/// A cortlandd of its own with a repository's queue, and a worker (a script
/// named claude) that runs `step`, a shell script each test writes.
class QueueSandboxDaemonCase: XCTestCase {
    fileprivate var fixture: SandboxFixture!
    private var processes: [Process] = []
    fileprivate var window: DaemonTestClient?

    fileprivate var repo: String { fixture.workspace }
    /// Where the worker and its checks leave what they saw: `extra_rw` opens it.
    fileprivate var marks: String { fixture.root + "/marks" }
    fileprivate var config: String { fixture.root + "/config.toml" }
    fileprivate var credentials: String { fixture.home + "/.claude/.credentials.json" }

    fileprivate static func binary(_ name: String) -> String {
        Bundle(for: QueueSandboxDaemonCase.self).bundleURL.deletingLastPathComponent().appendingPathComponent(name).path
    }

    override func setUpWithError() throws {
        fixture = try SandboxFixture(in: "/tmp")
        try fixture.makeRepository()
        try fixture.git("config", "user.name", "Ada Person")
        try fixture.git("config", "user.email", "ada@example.invalid")
        try fixture.write("""
        #!/bin/sh
        r='\(marks)'
        ctl='\(Self.binary("cortland-ctl"))'
        # What an agent's hook says of its state.
        say() { /usr/bin/printf '{"action":"agent_status","status":"%s","protocol_version":2,"pane_id":"%s"}\\n' \
            "$1" "$CORTLAND_PANE_ID" | /usr/bin/nc -U "$CORTLAND_SOCKET_PATH" > /dev/null; }
        say busy
        sleep 0.5
        . "$r/step" 2>&1 | tee "$r/said"
        [ -e "$r/exit" ] && exit 3
        while :; do sleep 1; done

        """, to: fixture.root + "/bin/claude")
        chmod(fixture.root + "/bin/claude", 0o755)
        try fixture.write("", to: marks + "/step")
        // A login a sandboxed Claude can read: without one it isn't started.
        try fixture.write(#"{"claudeAiOauth": {}}"#, to: credentials)
    }

    override func tearDown() {
        window?.close()
        if let fixture, let fd = try? DaemonSocket.connect(fixture.daemonSocket) {
            let client = DaemonTestClient(fd: fd)
            if (try? client.hello()) != nil {
                try? client.send(.killAll)
                _ = try? client.next()
            }
            client.close()
        }
        for process in processes where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        fixture?.remove()
    }

    /// `sandbox`: `[sandbox] enabled`, which is for new panes.
    fileprivate func start(sandbox: Bool, check: String = "true", named: [(name: String, run: String)] = [],
                           apiKey: String? = nil, allowKey: Bool = true,
                           profiles: [(path: String, env: String)] = [], autoResume: Int = 0,
                           hosts: String? = nil) throws {
        let profiled = profiles.map { "[[sandbox.profile]]\npath = \"\($0.path)\"\nenv = [\($0.env)]\n" }.joined()
        let commands = named.isEmpty ? "\"\(check)\"" : named.map { "{ name = \"\($0.name)\", run = \"\($0.run)\" }" }.joined(separator: ", ")
        try fixture.write("""
        [approval]
        mode = "ask"
        [sandbox]
        enabled = \(sandbox)
        extra_rw = ["\(marks)"]
        \(hosts.map { "allow_hosts = \($0)" } ?? "")
        env = [\(allowKey ? "\"ANTHROPIC_API_KEY\"" : "")]
        \(profiled)[verify]
        commands = [\(commands)]
        [queue]
        worker = "\(fixture.root)/bin/claude --session-id 1234abcd-5678"
        review = "off"
        auto_resume = \(autoResume)

        """, to: config)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.binary("cortlandd"))
        process.arguments = ["--socket", fixture.daemonSocket, "--control-socket", fixture.controlSocket, "--config", config]
        // Nothing from the environment: no CORTLAND_ variable of a running Cortland's.
        process.environment = ["HOME": fixture.home, "PATH": "/usr/bin:/bin", "TMPDIR": fixture.userFolder + "/T",
                               "SECRET_TOKEN": "leaked", "CORTLAND_DAEMON_BUILD_ID": "one"]
        if let apiKey { process.environment?["ANTHROPIC_API_KEY"] = apiKey }
        process.currentDirectoryURL = URL(fileURLWithPath: fixture.root)
        process.standardError = FileHandle.nullDevice
        try process.run()
        processes.append(process)
        try waitUntil("cortlandd answers") {
            DaemonSocket.isControlSocketAlive(self.fixture.controlSocket) && (try? DaemonSocket.connect(self.fixture.daemonSocket))
                .map { close($0) } != nil
        }
        let client = DaemonTestClient(fd: try DaemonSocket.connect(fixture.daemonSocket))
        window = client
        try client.hello()
        try client.send(.windowAttach(WindowAttachRequest(controlSocketPath: fixture.controlSocket, configPath: config)))
        _ = try client.next { if case .windowAttachAck = $0 { return true } else { return nil } }
    }

    fileprivate func waitUntil(_ what: @autoclosure () -> String, timeout: TimeInterval = 30, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(50_000)
        }
        throw DaemonTestError("timed out waiting until \(what()): \(mark("said") ?? "the worker said nothing")")
    }

    fileprivate func ctl(_ arguments: String...) throws -> (status: Int32, output: String) { try ctl(arguments) }

    fileprivate func ctl(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.binary("cortland-ctl"))
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.environment = ["HOME": fixture.home, "PATH": "/usr/bin:/bin", "CORTLAND_SOCKET_PATH": fixture.controlSocket]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    fileprivate func json(_ reply: (status: Int32, output: String), line: UInt = #line) throws -> [String: Any] {
        XCTAssertEqual(reply.status, 0, reply.output, line: line)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.output.utf8)) as? [String: Any], reply.output, line: line)
    }

    /// `sandbox`: false for an item that says `sandbox: false`.
    fileprivate func addReady(sandbox: Bool = true) throws -> String {
        let spec = fixture.root + "/spec.md"
        try fixture.write("---\ntitle: Thing\ndone_when: It works.\n\(sandbox ? "" : "sandbox: false\n")---\nDo it.\n", to: spec)
        return try XCTUnwrap(json(ctl("queue", "add", "--file", spec, "--ready"))["id"] as? String)
    }

    fileprivate func item(_ id: String) -> QueueItem {
        guard case .success(let it) = Queue.loadItem(Queue.queueDir(repo), id) else { return QueueItem(id: id) }
        return it
    }

    fileprivate func waitFor(_ id: String, _ state: QueueState) throws {
        try waitUntil("\(id) is \(state.rawValue), not \(item(id).state.rawValue) (\(item(id).reason))") { self.item(id).state == state }
    }

    /// The item's worker, as its task has it.
    fileprivate func worker(_ id: String) throws -> TaskBoard.Worker {
        let it = item(id)
        let file = TaskBoard.tasksDirectory(repositoryRoot: repo, directory: repo).appendingPathComponent(it.task + ".md").path
        return try XCTUnwrap(TaskBoard.loadFullTask(fromFile: file, expectedID: it.task)?.workers.first { $0.id == it.workerId })
    }

    /// The pane of the item's worker.
    fileprivate func workerPane(_ id: String) throws -> String {
        try XCTUnwrap(worker(id).paneID).uuidString.lowercased()
    }

    /// `pane sandbox-info` of the item's worker.
    fileprivate func sandboxInfo(_ id: String) throws -> [String: Any] {
        try json(ctl("pane", "sandbox-info", workerPane(id)))
    }

    /// What runs for a report of a docs-only change, in a repository with a
    /// submodule: "docs" (the narrow check) or "full".
    fileprivate func checksOfADocsChange(sandbox: Bool) throws -> String? {
        try fixture.write("#!/bin/sh\necho docs >> '\(marks)/ran'\n", to: repo + "/scripts/check-docs")
        chmod(repo + "/scripts/check-docs", 0o755)
        try fixture.write("""
        commands = ["echo full >> '\(marks)/ran'"]
        narrow = [{ paths = ["docs"], check = "scripts/check-docs" }]
        """, to: repo + "/.cortland/verify.toml")
        try fixture.git("add", ".")
        let head = try fixture.run(["/usr/bin/git", "rev-parse", "HEAD"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        try fixture.git("update-index", "--add", "--cacheinfo", "160000,\(head),vendor/lib")
        try fixture.git("commit", "-qm", "checks and a submodule")
        try start(sandbox: false)
        try fixture.write("""
        mkdir -p docs && echo more > docs/a.md && git add docs && git commit -qm docs
        "$ctl" report "Did it."

        """, to: marks + "/step")
        let id = try addReady(sandbox: sandbox)
        _ = try ctl("queue", "start")
        try waitFor(id, .review)
        XCTAssertEqual(item(id).checks, "pass")
        return mark("ran")
    }

    /// Two whole turns of a worker, the first with its report, the second only
    /// a change. A filter there from before the first says where git takes a
    /// fingerprint (only that has an index of its own): the folders it did.
    fileprivate func fingerprintsOfWholeTurns(sandbox: Bool) throws -> (folders: Set<String>, worktree: String) {
        try fixture.write("* filter=mark\n", to: repo + "/.gitattributes")
        try fixture.git("add", ".gitattributes")
        try fixture.git("commit", "-qm", "attributes")
        try fixture.git("config", "filter.mark.clean", "test -z \"$GIT_INDEX_FILE\" || pwd -P >> '\(marks)/fingerprinted'; cat")
        try start(sandbox: false, check: "echo run >> '\(marks)/runs'")
        try fixture.write("""
        echo one > work.txt
        git add work.txt && git commit -qm work
        "$ctl" report "Did it."
        say done
        while [ ! -e "$r/go" ]; do sleep 0.1; done
        say busy
        sleep 0.5
        echo two > work.txt
        say done

        """, to: marks + "/step")
        let id = try addReady(sandbox: sandbox)
        _ = try ctl("queue", "start")
        try waitFor(id, .review)
        XCTAssertEqual(item(id).checks, "pass", "the report's checks ran")
        sleep(2)  // what the first turn's end started is through
        let before = mark("runs") ?? ""
        try fixture.write("", to: marks + "/go")
        try waitUntil("the second turn's end ran the checks") { (self.mark("runs") ?? "").count > before.count }
        sleep(1)
        XCTAssertEqual(mark("runs"), before + "run\n", "once")
        let folders = (mark("fingerprinted") ?? "").split(separator: "\n").map(String.init)
        return (Set(folders), Sandbox.realPath(item(id).worktree))
    }

    /// An accepted loose item with a commit of its own, whose branch starts at `base`.
    fileprivate func accepted(_ title: String, sandbox: Bool = true, on base: String = "HEAD", after: [String] = []) throws -> QueueItem {
        let id = try XCTUnwrap(json(ctl("queue", "add", "--title", title, "Do it."))["id"] as? String)
        var it = item(id)
        it.branch = "queue/" + id
        let folder = fixture.root + "/" + id
        try fixture.git("worktree", "add", "-q", "-b", it.branch, folder, base)
        try fixture.write("\(title)\n", to: folder + "/\(id).txt")
        try fixture.git("add", ".", in: folder)
        try fixture.git("commit", "-qm", title, in: folder)
        it.acceptedCommit = try head(it.branch)
        try fixture.git("worktree", "remove", folder)
        it.state = .done
        it.acceptedBy = "you"
        it.sandbox = sandbox
        it.after = after
        it.sandboxAllow = [allowed]
        guard case .success = Queue.saveItem(Queue.queueDir(repo), it) else { throw DaemonTestError("\(id) wasn't saved") }
        return it
    }

    /// A folder each accepted item's `sandbox_allow` opens, for that item alone.
    fileprivate var allowed: String { fixture.root + "/allowed" }

    fileprivate func head(_ ref: String) throws -> String {
        try fixture.run(["/usr/bin/git", "rev-parse", ref]).output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Checks that each do one thing: write in the checkout, write outside
    /// it, move a branch, write where only an item was allowed to. With a
    /// hook in the repository that would run as a checkout is made.
    fileprivate func startWithMergeChecks(sandbox: Bool) throws {
        try fixture.makeFolder(allowed)
        try fixture.write("#!/bin/sh\npwd -P >> '\(marks)/hook'\n", to: repo + "/hooks/post-checkout")
        chmod(repo + "/hooks/post-checkout", 0o755)
        try fixture.git("add", ".")
        try fixture.git("commit", "-qm", "hook")
        try start(sandbox: sandbox, named: mergeChecks)
    }

    fileprivate var mergeChecks: [(name: String, run: String)] {
        [
            ("inside", "echo x > built && rm built && git log -1 --format=%s && pwd -P > '\(marks)/pwd'"),
            ("outside", "echo x > '\(fixture.root)/outside'"),
            ("ref", "git update-ref refs/heads/moved HEAD"),
            ("allowed", "echo x > '\(allowed)/file'"),
        ]
    }

    /// The merge check of `it`, as cortlandd answers it: each check's state by
    /// name, and whether they ran in a sandbox.
    fileprivate func mergeCheck(_ it: QueueItem) throws -> (states: [String: String], sandboxed: Bool?, output: String) {
        try fixture.git("config", "core.hooksPath", repo + "/hooks")
        defer { try? fixture.git("config", "--unset", "core.hooksPath") }
        let fd = try DaemonSocket.connect(fixture.controlSocket)
        defer { close(fd) }
        var request = try JSONSerialization.data(withJSONObject: [
            "action": "queue_merge_check", "cwd": repo, "id": it.id, "wait": true,
        ] as [String: Any])
        request.append(UInt8(ascii: "\n"))
        _ = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while !data.contains(UInt8(ascii: "\n")) {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[..<n])
        }
        let text = String(decoding: data, as: UTF8.self)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], text)
        let result = try XCTUnwrap(reply["result"] as? [String: Any], text)
        let checks = try XCTUnwrap(result["checks"] as? [[String: Any]], text)
        let states = Dictionary(checks.map { ($0["name"] as? String ?? "", $0["state"] as? String ?? "") }, uniquingKeysWith: { $1 })
        return (states, (result["evidence"] as? [String: Any])?["sandboxed"] as? Bool, text)
    }

    /// cortlandd ends, and the next starts with `[sandbox] enabled` as given.
    fileprivate func restart(sandbox: Bool) throws {
        stop()
        try start(sandbox: sandbox, named: mergeChecks)
    }

    fileprivate func stop() {
        window?.close()
        window = nil
        for process in processes where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    /// The item's worker is gone, and it's in review.
    fileprivate func closeWorker(_ id: String) throws {
        _ = try ctl("pane", "close", workerPane(id))
        try waitFor(id, .review)
    }

    /// A split made with no word on a sandbox.
    fileprivate func newPane() throws -> [String: Any] {
        let source = UUID().uuidString.lowercased()
        // Not the window's: cortlandd would leave the split to that.
        let client = DaemonTestClient(fd: try DaemonSocket.connect(fixture.daemonSocket))
        try client.hello()
        try client.send(.spawn(SpawnRequest(
            program: "/bin/sleep", args: ["60"], cwd: repo, cols: 80, rows: 24, meta: ["paneId": .string(source)])))
        try waitUntil("the pane to split is there") { try self.ctl("pane", "sandbox-info", source).status == 0 }
        client.close()
        let made = try json(ctl("pane", "split", source, "--exec", "/bin/sleep", "60"))
        return try XCTUnwrap((made["result"] as? [String: Any])?["pane"] as? [String: Any], "\(made)")
    }

    /// An item whose worker, started by the queue, committed and reported;
    /// then accepted, its worktree removed, and no list of sandboxed checkouts left.
    fileprivate func ranAndAccepted(sandbox: Bool = true) throws -> QueueItem {
        try fixture.write("""
        echo work > work.txt
        git add work.txt && git commit -qm work
        "$ctl" report "Did it."

        """, to: marks + "/step")
        let id = try addReady(sandbox: sandbox)
        _ = try ctl("queue", "start")
        try waitUntil("\(id) is reported") { self.item(id).state == .review }
        _ = try ctl("queue", "stop")
        _ = try ctl("pane", "close", workerPane(id))
        var it = item(id)
        it.acceptedCommit = try head(it.branch)
        it.state = .done
        it.acceptedBy = "you"
        try fixture.git("worktree", "remove", "--force", it.worktree)
        try? FileManager.default.removeItem(atPath: fixture.home + "/.config/cortland/sandboxed-checkouts.json")
        guard case .success = Queue.saveItem(Queue.queueDir(repo), it) else { throw DaemonTestError("\(id) wasn't saved") }
        // The check of the report wrote these.
        for path in [fixture.root + "/outside", allowed + "/file"] { try? FileManager.default.removeItem(atPath: path) }
        _ = try fixture.run(["/usr/bin/git", "update-ref", "-d", "refs/heads/moved"])
        return it
    }

    /// What the merge checks changed outside their checkout.
    fileprivate func mergeChecksLeft() throws -> [String] {
        try [(fixture.root + "/outside", "outside"), (allowed + "/file", "allowed")]
            .filter { FileManager.default.fileExists(atPath: $0.0) }.map(\.1)
            + (fixture.run(["/usr/bin/git", "rev-parse", "--verify", "-q", "refs/heads/moved"]).status == 0 ? ["ref"] : [])
    }

    fileprivate func mark(_ name: String) -> String? { fixture.read(marks + "/" + name) }
}

/// What needs no sandbox to start, so it runs in .cortland/test's.
final class QueueSandboxDaemonTests: QueueSandboxDaemonCase {
    func testAnUnapprovedUnsandboxedItemIsHeld() throws {
        try start(sandbox: true)
        XCTAssertEqual(try json(ctl("queue", "status"))["sandboxed"] as? Bool, true)
        let id = try addReady()
        let path = Queue.itemPath(Queue.queueDir(repo), id)
        try XCTUnwrap(fixture.read(path)).replacingOccurrences(of: "state: ready\n", with: "state: ready\nsandbox: false\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        _ = try ctl("queue", "start")
        try waitFor(id, .draft)
        XCTAssertTrue(item(id).reason.contains("sandbox is set in the item file"), item(id).reason)
        XCTAssertTrue(item(id).task.isEmpty)
    }

    func testASandboxedClaudeWithNoLoginIsNotStartedUntilThereIsOne() throws {
        try FileManager.default.removeItem(atPath: credentials)
        try start(sandbox: true)
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitFor(id, .blocked)
        XCTAssertEqual(item(id).reason, Queue.loginStartReason)
        XCTAssertEqual(Queue.blockedKind(item(id)), "login")
        XCTAssertEqual(item(id).task, "")
        XCTAssertEqual(item(id).branch, "")
        XCTAssertNil(mark("said"), "its worker ran")
        try waitUntil("the worktree it made is gone") {
            (try? FileManager.default.contentsOfDirectory(atPath: repo + ".worktrees"))?.isEmpty != false
        }

        try fixture.write(#"{"claudeAiOauth": {}}"#, to: credentials)
        _ = try json(ctl("queue", "retry", id))
        try waitUntil("\(id) starts, not \(item(id).state.rawValue) (\(item(id).reason))") { !self.item(id).workerId.isEmpty }
        XCTAssertNotEqual(Queue.blockedKind(item(id)), "login")
    }

    func testEmptyKeysAndProviderSwitchesAreNoLogin() throws {
        try FileManager.default.removeItem(atPath: credentials)
        try start(sandbox: true, apiKey: "")
        let id = try addReady()
        for (n, settings) in [#"{"env": {"ANTHROPIC_API_KEY": ""}}"#, #"{"apiKeyHelper": ""}"#,
                              #"{"env": {"CLAUDE_CODE_USE_VERTEX": "0"}}"#].enumerated() {
            try fixture.write(settings, to: fixture.home + "/.claude/settings.json")
            _ = n == 0 ? try ctl("queue", "start") : try ctl("queue", "retry", id)
            try waitFor(id, .blocked)
            XCTAssertEqual(item(id).reason, Queue.loginStartReason, settings)
            XCTAssertEqual(item(id).task, "", settings)
            XCTAssertNil(mark("said"), "its worker ran: \(settings)")
        }
    }

    func testAKeyThatReachesTheSandboxStartsIt() throws {
        try FileManager.default.removeItem(atPath: credentials)
        try start(sandbox: true, apiKey: "not-a-real-key")
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitUntil("\(id) starts, not \(item(id).state.rawValue) (\(item(id).reason))") { !self.item(id).workerId.isEmpty }
        XCTAssertNotEqual(Queue.blockedKind(item(id)), "login")
    }

    /// The worktree's profile decides, as at launch, not the main checkout's.
    func testAKeyTheWorktreesProfileAllowsStartsIt() throws {
        try FileManager.default.removeItem(atPath: credentials)
        try start(sandbox: true, apiKey: "not-a-real-key", allowKey: false,
                  profiles: [(repo + ".worktrees", "\"ANTHROPIC_API_KEY\"")])
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitUntil("\(id) starts, not \(item(id).state.rawValue) (\(item(id).reason))") { !self.item(id).workerId.isEmpty }
        XCTAssertNotEqual(Queue.blockedKind(item(id)), "login")
    }

    func testAKeyTheWorktreesProfileKeepsOutIsNoLogin() throws {
        try FileManager.default.removeItem(atPath: credentials)
        try start(sandbox: true, apiKey: "not-a-real-key", allowKey: false,
                  profiles: [(repo + ".worktrees", ""), (repo, "\"ANTHROPIC_API_KEY\"")])
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitFor(id, .blocked)
        XCTAssertEqual(item(id).reason, Queue.loginStartReason)
        XCTAssertNil(mark("said"), "its worker ran")
    }

    /// A sandboxed worker that ran, whose cortlandd restarts with no login:
    /// its resume, sandboxed as the run began, is refused onto the card, and
    /// works once there is one. No sandbox starts inside .cortland/test's, so
    /// the run is unsandboxed and its task then says it was sandboxed.
    private func runThenLoseTheLogin(autoResume: Int) throws -> (id: String, before: QueueItem) {
        try start(sandbox: false, autoResume: autoResume)
        let id = try addReady(sandbox: false)
        _ = try ctl("queue", "start")
        try waitFor(id, .running)
        try waitUntil("its conversation is known") { !self.item(id).workerConversation.isEmpty }
        let before = item(id)
        usleep(1_500_000)  // older than the next cortlandd: its session is gone, not yet to open
        stop()
        let file = TaskBoard.tasksDirectory(repositoryRoot: repo, directory: repo).appendingPathComponent(before.task + ".md")
        var task = try XCTUnwrap(TaskBoard.loadFullTask(fromFile: file.path, expectedID: before.task))
        let ran = try XCTUnwrap(task.workers.firstIndex { $0.id == before.workerId })
        XCTAssertEqual(task.workers[ran].sandboxed, false)
        task.workers[ran].sandboxed = true
        if case .failure(let e) = TaskBoard.save(TaskBoard.render(task), to: file) { throw e }
        try FileManager.default.removeItem(atPath: credentials)
        try start(sandbox: true, autoResume: autoResume)
        return (id, before)
    }

    private func assertBlockedForLogin(_ id: String, _ before: QueueItem) throws {
        try waitFor(id, .blocked)
        let it = item(id)
        XCTAssertEqual(it.reason, Queue.loginStartReason)
        XCTAssertEqual(Queue.blockedKind(it), "login")
        XCTAssertEqual(it.workerId, before.workerId, "a worker started")
        XCTAssertEqual(it.workerConversation, before.workerConversation)
        XCTAssertEqual(it.worktree, before.worktree)
        XCTAssertTrue(FileManager.default.fileExists(atPath: it.worktree))
        let shown = try json(ctl("queue", "show", id))
        XCTAssertEqual(shown["blocked_kind"] as? String, "login", "\(shown)")
        XCTAssertNil(shown["pane"])
    }

    private func logInAndResume(_ id: String, _ before: QueueItem) throws {
        try fixture.write(#"{"claudeAiOauth": {}}"#, to: credentials)
        let resumed = try ctl("queue", "resume", id)
        XCTAssertEqual(resumed.status, 0, resumed.output)
        XCTAssertNotEqual(item(id).workerId, before.workerId)
        XCTAssertNotEqual(Queue.blockedKind(item(id)), "login")
    }

    func testAnAutomaticResumeWithNoLoginBlocksTheItem() throws {
        let (id, before) = try runThenLoseTheLogin(autoResume: 1)
        try assertBlockedForLogin(id, before)
        try logInAndResume(id, before)
    }

    func testAResumeOrSendBackWithNoLoginBlocksTheItem() throws {
        let (id, before) = try runThenLoseTheLogin(autoResume: 0)
        try waitFor(id, .review)
        let refused = try ctl("queue", "resume", id)
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.output.contains("can't read the keychain"), refused.output)
        try assertBlockedForLogin(id, before)
        // Again, still with none: nothing changes.
        XCTAssertNotEqual(try ctl("queue", "resume", id).status, 0)
        try assertBlockedForLogin(id, before)
        try logInAndResume(id, before)

        // A send back that finds no login keeps its feedback for the resume.
        try waitFor(id, .review)
        let again = item(id)
        try FileManager.default.removeItem(atPath: credentials)
        _ = try ctl("queue", "send-back", id, "Make it blue.")
        try assertBlockedForLogin(id, again)
        let unsent = Queue.unsentFeedbackPath(Queue.queueDir(repo), id)
        try waitUntil("its feedback is kept") { self.fixture.read(unsent) == "Make it blue." }
        try logInAndResume(id, again)
        XCTAssertNil(fixture.read(unsent), "delivered with the resume")
    }

    func testAnUnsandboxedClaudeStartsWithNoLogin() throws {
        try FileManager.default.removeItem(atPath: credentials)
        try start(sandbox: false)
        let id = try addReady(sandbox: false)
        _ = try ctl("queue", "start")
        try waitFor(id, .running)
        XCTAssertFalse(item(id).workerId.isEmpty)
    }

    func testAnAllowedPathIsNeverTheHome() throws {
        try start(sandbox: true)
        let id = try addReady()
        XCTAssertTrue(try ctl("queue", "allow", id, fixture.root + "/nowhere").output.contains("needs an existing absolute path"))
        try FileManager.default.createSymbolicLink(atPath: fixture.root + "/link", withDestinationPath: fixture.home)
        for path in ["/", fixture.home, fixture.root + "/link"] {
            let refused = try ctl("queue", "allow", id, path)
            XCTAssertTrue(refused.output.contains("would hand the sandbox your whole home"), refused.output)
        }
        XCTAssertTrue(try ctl("queue", "allow", id, fixture.home + "/.ssh").output.contains("can't retry an item that's ready"))
        XCTAssertEqual(item(id).sandboxAllow, [])

        // Named in the item file, it's refused as the item starts.
        var it = item(id)
        it.sandboxAllow = [fixture.home]
        XCTAssertTrue(Queue.sandboxAllowError(it, home: fixture.home).contains("your whole home"))
        it.sandboxAllow = ["notes"]
        XCTAssertEqual(Queue.sandboxAllowError(it, home: fixture.home), "sandbox_allow: notes isn't an absolute path")
        it.sandboxAllow = [fixture.home + "/notes"]
        XCTAssertEqual(Queue.sandboxAllowError(it, home: fixture.home), "")
    }

    /// No item in a sandbox: its merge checks run as they always did.
    func testAnUnsandboxedUnitsMergeChecksRunAsBefore() throws {
        try startWithMergeChecks(sandbox: true)
        let got = try mergeCheck(accepted("Plain", sandbox: false))
        XCTAssertEqual(got.states, ["inside": "passed", "outside": "passed", "ref": "passed", "allowed": "passed"], got.output)
        XCTAssertEqual(got.sandboxed, false, got.output)
        XCTAssertEqual(try mergeChecksLeft(), ["outside", "allowed", "ref"])
        XCTAssertEqual(mark("hook"), mark("pwd"), "the person's hook ran")
    }

    func testWithTheSandboxOffMergeChecksRunAsBefore() throws {
        try startWithMergeChecks(sandbox: false)
        var it = try accepted("Thing")
        let got = try mergeCheck(it)
        XCTAssertEqual(Set(got.states.values), ["passed"], got.output)
        XCTAssertEqual(got.sandboxed, false, got.output)

        // Its worker had one, before the sandbox was turned off.
        it = try accepted("Earlier")
        it.worktree = fixture.root + "/earlier"
        try fixture.write("{\"\(it.worktree)\": {\"\(it.worktree)\": true}}", to: fixture.home + "/.config/cortland/sandboxed-checkouts.json")
        guard case .success = Queue.saveItem(Queue.queueDir(repo), it) else { return XCTFail("it wasn't saved") }
        let earlier = try mergeCheck(it)
        XCTAssertEqual(earlier.sandboxed, true, earlier.output)
        XCTAssertEqual(earlier.states["outside"], "failed", earlier.output)
    }

    /// Inside .cortland/test's sandbox no other can start, so nothing of these
    /// checks runs at all; `QueueSandboxLiveTests` has them run in theirs.
    func testASandboxedUnitsMergeChecksNeverRunOutsideASandbox() throws {
        try startWithMergeChecks(sandbox: true)
        let got = try mergeCheck(accepted("Thing"))
        XCTAssertEqual(got.sandboxed, true, got.output)
        XCTAssertEqual(got.states["outside"], "failed", got.output)
        XCTAssertEqual(got.states["ref"], "failed", got.output)
        XCTAssertEqual(try mergeChecksLeft(), [])
        XCTAssertNil(mark("hook"), "a hook ran in the checkout, outside the sandbox")
    }

    /// Run with the sandbox off, checked with it on: as it ran.
    func testTurningTheSandboxOnLeavesEarlierWorksMergeChecksAsTheyWere() throws {
        try startWithMergeChecks(sandbox: false)
        var it = try ranAndAccepted(sandbox: false)
        XCTAssertEqual(it.ranSandboxed, "false")
        it.sandbox = true  // as a run from before queue workers were sandboxed whatever [sandbox] says
        guard case .success = Queue.saveItem(Queue.queueDir(repo), it) else { return XCTFail("it wasn't saved") }
        try restart(sandbox: true)
        let got = try mergeCheck(it)
        XCTAssertEqual(Set(got.states.values), ["passed"], got.output)
        XCTAssertEqual(got.sandboxed, false, got.output)
    }

    /// The other way, with nothing but the item to say so: its worktree is
    /// gone, and no list names it. `QueueSandboxLiveTests` has a real worker.
    func testTurningTheSandboxOffKeepsEarlierWorksMergeChecksInOne() throws {
        try startWithMergeChecks(sandbox: false)
        var thing = try accepted("Thing")
        thing.ranSandboxed = "true"
        guard case .success = Queue.saveItem(Queue.queueDir(repo), thing) else { return XCTFail("it wasn't saved") }
        var top = try accepted("On top", on: thing.branch, after: [thing.id])
        top.ranSandboxed = "false"
        guard case .success = Queue.saveItem(Queue.queueDir(repo), top) else { return XCTFail("it wasn't saved") }
        for it in [thing, top] {
            let got = try mergeCheck(it)
            XCTAssertEqual(got.sandboxed, true, got.output)
            XCTAssertEqual(got.states["outside"], "failed", got.output)
            XCTAssertEqual(try mergeChecksLeft(), [])
        }
    }

    /// A fix's agent commits on the item's branch, so its sandbox counts too.
    func testAFixsSandboxedAgentIsKeptOnItsItem() throws {
        try startWithMergeChecks(sandbox: false)
        var it = try accepted("Thing")
        it.ranSandboxed = "false"
        it.worktree = fixture.root + "/fix"
        it.fixStarted = Queue.now()
        try fixture.git("worktree", "add", "-q", it.worktree, it.branch)
        guard case .success = Queue.saveItem(Queue.queueDir(repo), it) else { return XCTFail("it wasn't saved") }
        try restart(sandbox: false)  // which watches the fixes under way, from the first request
        _ = try ctl("queue", "status")
        let brief = "Fix \(it.id) with me: "
        XCTAssertTrue(Queue.startsFix([brief], unit: it.id))
        try XCTUnwrap(window).send(.spawn(SpawnRequest(
            program: "/bin/sleep", args: ["60"], cwd: it.worktree, cols: 80, rows: 24,
            meta: ["paneId": .string(UUID().uuidString.lowercased()), "argv": .array([.string("claude"), .string(brief)]),
                   "sandbox": .bool(true), "sandboxRoot": .string(it.worktree)])))
        try waitUntil("it's kept") { self.item(it.id).ranSandboxed == "true" }
    }

    func testHowAnItemRanIsKeptUntilARetry() throws {
        var it = QueueItem(id: "q2222")
        it.state = .review
        it.ranSandboxed = "false"
        XCTAssertEqual(try Queue.parseItem(Queue.renderItem(it), id: it.id).get().ranSandboxed, "false")
        XCTAssertTrue(Queue.apply(&it, .sendBack))
        XCTAssertEqual(it.ranSandboxed, "false")
        // An agent can't say it of an item it adds.
        var added = it
        XCTAssertTrue(Queue.limitAgentItem(&added).contains("Cortland's run fields"))
        XCTAssertEqual(added.ranSandboxed, "")
        it.state = .review
        XCTAssertTrue(Queue.apply(&it, .retry))
        XCTAssertEqual(it.ranSandboxed, "")
    }

    func testAUnitIsSandboxedWhenAnyOfItsWorkWas() {
        func item(_ id: String, _ state: QueueState = .done, sandbox: Bool = false, stack: String = "", after: [String] = [],
                  fixOf: String = "", base: String = "") -> QueueItem {
            var it = QueueItem(id: id)
            it.state = state
            it.sandbox = sandbox
            it.stack = stack
            it.after = after
            it.fixOf = fixOf
            it.base = base
            it.branch = "queue/" + id
            return it
        }
        func sandboxed(_ unit: String, _ items: [QueueItem]) -> Bool { Queue.sandboxedWork(unit, items) { $0.sandbox } }
        let boxed = item("q2222", sandbox: true)
        XCTAssertTrue(sandboxed("q2222", [boxed]))
        XCTAssertFalse(sandboxed("q3333", [boxed, item("q3333")]), "another's work")
        XCTAssertTrue(sandboxed("s2222", [item("q3333", stack: "s2222"), item("q4444", sandbox: true, stack: "s2222")]))
        XCTAssertFalse(sandboxed("s2222", [item("q3333", stack: "s2222"), item("q4444", .draft, sandbox: true, stack: "s2222")]))
        // What it was built on, however far down and however it's named.
        XCTAssertTrue(sandboxed("q4444", [boxed, item("q3333", after: ["q2222"]), item("q4444", after: ["q3333"])]))
        XCTAssertTrue(sandboxed("q3333", [boxed, item("q3333", base: "queue/q2222")]))
        XCTAssertTrue(sandboxed("s2222", [boxed, item("q3333", stack: "s2222", fixOf: "q2222")]))
        XCTAssertFalse(sandboxed("q3333", [item("q3333", after: ["q4444"]), item("q4444", after: ["q3333"])]), "a loop ends")
        XCTAssertTrue(sandboxed("q9999", [item("q3333")]), "nothing is known of it")
    }

    func testAnUnsandboxedItemsUnchangedSubmoduleStillNarrows() throws {
        XCTAssertEqual(try checksOfADocsChange(sandbox: false), "docs\n")
    }

    func testAnUnsandboxedItemsWholeTurnIsFingerprinted() throws {
        let seen = try fingerprintsOfWholeTurns(sandbox: false)
        XCTAssertTrue(seen.folders.contains(seen.worktree), "\(seen)")
    }

    /// `[sandbox] enabled` is for new panes: a queue worker is sandboxed
    /// with it off, and its item says when it isn't. In .cortland/test's
    /// sandbox its program can't start, but how it was to run is known;
    /// `QueueSandboxLiveTests` has one that does.
    func testAWorkerIsSandboxedWhenNewPanesArent() throws {
        try start(sandbox: false)
        XCTAssertEqual(try json(ctl("queue", "status"))["sandboxed"] as? Bool, true)
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitUntil("it started") { !self.item(id).ranSandboxed.isEmpty }
        XCTAssertEqual(item(id).ranSandboxed, "true")
        XCTAssertEqual(try worker(id).sandboxed, true)

        let plain = try newPane()
        XCTAssertEqual(plain["sandboxed"] as? Bool, false, "an ordinary new pane")
    }

    /// The other way: an item's `sandbox: false` holds with new panes sandboxed.
    func testAnItemThatOptsOutIsntSandboxedWhenNewPanesAre() throws {
        try start(sandbox: true)
        let id = try addReady(sandbox: false)
        _ = try ctl("queue", "start")
        try waitUntil("it started") { !self.item(id).ranSandboxed.isEmpty }
        XCTAssertEqual(item(id).ranSandboxed, "false")
        XCTAssertEqual(try worker(id).sandboxed, false)
        XCTAssertEqual(try newPane()["sandboxed"] as? Bool, true, "a new pane")
    }

    /// From before queue workers were sandboxed whatever `[sandbox]` says: the
    /// item doesn't opt out, and only `ran_sandboxed` says how it ran.
    func testARunFromBeforeResumesUnsandboxedAsItBegan() throws {
        try start(sandbox: false)
        try fixture.write("touch \"$r/ran-$CORTLAND_PANE_ID\"\n", to: marks + "/step")
        let id = try addReady(sandbox: false)
        _ = try ctl("queue", "start")
        try waitFor(id, .running)
        try closeWorker(id)
        var it = item(id)
        XCTAssertEqual(it.ranSandboxed, "false")
        it.sandbox = true
        guard case .success = Queue.saveItem(Queue.queueDir(repo), it) else { return XCTFail("it wasn't saved") }
        stop()  // its task is read back from the file, which had no such field
        let file = TaskBoard.tasksDirectory(repositoryRoot: repo, directory: repo).appendingPathComponent(it.task + ".md").path
        let kept = try XCTUnwrap(fixture.read(file))
        XCTAssertTrue(kept.contains(#""sandboxed":false,"#), kept)
        try fixture.write(kept.replacingOccurrences(of: #""sandboxed":false,"#, with: ""), to: file)

        // Twice: with what the item says, then with what the resumed worker's task does.
        try start(sandbox: true)
        for _ in 0..<2 {
            XCTAssertEqual(try json(ctl("queue", "resume", id))["resumed"] as? Bool, true)
            XCTAssertEqual(try worker(id).sandboxed, false)
            let pane = try workerPane(id)
            try waitUntil("the resumed worker runs") { self.mark("ran-" + pane) != nil }
            XCTAssertEqual(item(id).ranSandboxed, "false")
            try closeWorker(id)
        }

        // A fresh run is as the item says now.
        _ = try ctl("queue", "start")
        _ = try ctl("queue", "retry", id)
        try waitUntil("it ran again") { self.item(id).ranSandboxed == "true" }
        XCTAssertEqual(try worker(id).sandboxed, true)
    }

    func testASandboxedRunResumesSandboxedWhateverChangedSince() throws {
        try start(sandbox: true)
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitUntil("it started") { !self.item(id).ranSandboxed.isEmpty }
        try closeWorker(id)
        stop()
        try start(sandbox: false)
        var opened = item(id)
        opened.sandbox = false
        guard case .success = Queue.saveItem(Queue.queueDir(repo), opened) else { return XCTFail("it wasn't saved") }
        let refused = try ctl("queue", "resume", id)
        XCTAssertTrue(refused.output.contains("needs your approval to run: sandbox is set"), refused.output)
        opened.sandbox = true
        guard case .success = Queue.saveItem(Queue.queueDir(repo), opened) else { return XCTFail("it wasn't saved") }

        // Its file can't say it ran otherwise: its task knows.
        for edited in ["true", "false", ""] {
            var it = item(id)
            it.ranSandboxed = edited
            guard case .success = Queue.saveItem(Queue.queueDir(repo), it) else { return XCTFail("it wasn't saved") }
            XCTAssertEqual(try json(ctl("queue", "resume", id))["resumed"] as? Bool, true, edited)
            XCTAssertEqual(try worker(id).sandboxed, true, edited)
            XCTAssertEqual(item(id).ranSandboxed, "true", edited)
            try closeWorker(id)
        }
    }

    /// An item that says `sandbox: false`: a worker as before, its denials nobody's.
    func testAnUnsandboxedItemsWorkerRunsAsBefore() throws {
        try start(sandbox: false, check: "echo run >> '\(marks)/runs'")
        try fixture.write("""
        echo "author=$GIT_AUTHOR_NAME" > "$r/env"
        "$ctl" verify --wait > "$r/first"
        "$ctl" verify --wait > "$r/second"
        echo 'touch: /x: Operation not permitted'
        sleep 0.5
        say done
        touch "$r/over"

        """, to: marks + "/step")
        let id = try addReady(sandbox: false)
        _ = try ctl("queue", "start")
        try waitUntil("its turn ended") { self.mark("over") != nil }
        XCTAssertEqual(try sandboxInfo(id)["sandboxed"] as? Bool, false)
        XCTAssertEqual(mark("env"), "author=\n")
        XCTAssertEqual(mark("runs"), "run\n", "the second reused the first's pass")
        XCTAssertTrue(mark("second")?.contains("\"reused\"") == true, mark("second") ?? "")
        sleep(1)
        XCTAssertEqual(item(id).state, .running)
    }
}

/// Workers and checks in the real sandbox. Not inside another one (as
/// .cortland/test is): run it with swift test, outside Cortland's panes' sockets.
final class QueueSandboxLiveTests: QueueSandboxDaemonCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        let probe = try fixture.run(["/usr/bin/sandbox-exec", "-p", fixture.sandbox().profile, "/usr/bin/true"])
        try XCTSkipIf(probe.output.contains("sandbox_apply: Operation not permitted"),
                      "already in a sandbox: run this class outside one")
    }

    func testADefaultItemsWorkerRunsSandboxedAndCommits() throws {
        try start(sandbox: false)
        try fixture.write("""
        env > "$r/env"
        echo work > work.txt
        { git add work.txt && git commit -qm work; } > "$r/commit" 2>&1
        git log -1 --format='%an <%ae>|%s' > "$r/log" 2>&1
        echo proof > "$(dirname "$(git rev-parse --git-common-dir)")/.cortland/queue/reports/$(cat "$r/id")/shot.txt"
        for f in "$(dirname "$(git rev-parse --git-common-dir)")"/.cortland/tasks/*.md; do echo x >> "$f"; done 2> "$r/task"
        touch "$r/over"

        """, to: marks + "/step")
        let id = try addReady()
        try fixture.write(id, to: marks + "/id")
        _ = try ctl("queue", "start")
        try waitUntil("the worker is through") { self.mark("over") != nil }
        let info = try sandboxInfo(id)
        XCTAssertEqual(info["sandboxed"] as? Bool, true, "\(info)")
        XCTAssertEqual(info["root"] as? String, Sandbox.realPath(item(id).worktree))
        XCTAssertEqual(mark("commit"), "")
        XCTAssertEqual(mark("log"), "Ada Person <ada@example.invalid>|work\n")
        let environment = mark("env") ?? ""
        XCTAssertTrue(environment.contains("GIT_COMMITTER_EMAIL=ada@example.invalid\n"), environment)
        XCTAssertFalse(environment.contains("SECRET_TOKEN"))
        XCTAssertEqual(fixture.read(Queue.evidenceDir(Queue.queueDir(repo), id) + "/shot.txt"), "proof\n")
        XCTAssertTrue(mark("task")?.lowercased().contains("operation not permitted") == true, mark("task") ?? "")
    }

    func testADenialBlocksTheItemUntilItsFolderIsAllowedOrItRunsUnsandboxed() throws {
        try start(sandbox: false)
        try fixture.write("""
        cat "$HOME/.ssh/id_test" && touch "$r/read"
        sleep 0.5
        say done

        """, to: marks + "/step")
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitFor(id, .blocked)
        XCTAssertEqual(Queue.blockedKind(item(id)), "sandbox")
        XCTAssertTrue(item(id).reason.hasPrefix("sandbox denied: "), item(id).reason)
        XCTAssertTrue(item(id).reason.contains(".ssh/id_test"), item(id).reason)
        XCTAssertNil(mark("read"))

        // Allowed, a fresh run can use it.
        let first = item(id).workerId
        let allowed = try json(ctl("queue", "allow", id, fixture.home + "/.ssh"))
        XCTAssertEqual((allowed["sandbox_allow"] as? [String])?.map { Sandbox.realPath($0) }, [fixture.home + "/.ssh"])
        try waitUntil("the second run read it") { self.mark("read") != nil }
        try waitUntil("the second run is on the item") { self.item(id).state == .running && self.item(id).workerId != first }
        XCTAssertEqual(try sandboxInfo(id)["sandboxed"] as? Bool, true)

        // Unsandboxed, it needs no folder.
        _ = try ctl("queue", "drop", id)
        try FileManager.default.removeItem(atPath: marks + "/read")
        let other = try addReady()
        try waitFor(other, .blocked)
        XCTAssertEqual(try json(ctl("queue", "retry", other, "--unsandboxed"))["sandbox"] as? Bool, false)
        try waitUntil("the unsandboxed run read it") { self.mark("read") != nil }
        try waitFor(other, .running)
        XCTAssertEqual(try sandboxInfo(other)["sandboxed"] as? Bool, false)
    }

    /// `queue show` of the item, and its worker's stop at `refused.test`, whose
    /// lookup never happens: it isn't listed.
    private func show(_ id: String) throws -> [String: Any] { try json(ctl("queue", "show", id)) }

    func testAWorkerStoppedByARefusedHostSaysWhichUntilItsAllowed() throws {
        try start(sandbox: true, hosts: #"["listed.test"]"#)
        // What it shows reads as an API error, and as a rate limit.
        try fixture.write("""
        curl -sS -m 10 https://refused.test
        echo 'API Error: Unable to connect. Rate limited?'
        sleep 0.5
        say done

        """, to: marks + "/step")
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitFor(id, .blocked)
        XCTAssertEqual(item(id).reason, "sandbox denied: refused.test")
        XCTAssertEqual(try json(ctl("queue", "status"))["running"] as? Bool, true, "no usage limit paused it")
        let shown = try show(id)
        XCTAssertEqual(shown["denied_host"] as? String, "refused.test")
        XCTAssertEqual(shown["blocked_kind"] as? String, "sandbox")
        XCTAssertEqual(shown["network_mode"] as? String, "listed")
        let host: NSDictionary = ["host": "refused.test", "port": 443, "count": 1, "config_table": "[sandbox]",
                                  "config_line": #"allow_hosts = ["listed.test", "refused.test"]"#]
        XCTAssertEqual(shown["refused_hosts"] as? [NSDictionary], [host])
        XCTAssertEqual(try sandboxInfo(id)["refused_hosts"] as? [NSDictionary], [host])

        // Its pane gone, the item still says how to allow it.
        _ = try ctl("queue", "stop")
        _ = try ctl("pane", "close", workerPane(id))
        try waitUntil("the pane is gone") { try self.show(id)["pane"] == nil }
        XCTAssertEqual(item(id).state, .blocked, item(id).reason)
        XCTAssertEqual(try show(id)["refused_hosts"] as? [NSDictionary], [host])
    }

    func testAWorkerThatExitsAtARefusedHostSaysSo() throws {
        try start(sandbox: true, hosts: "[]")
        try fixture.write("curl -sS -m 10 https://refused.test:8443\ntouch \"$r/exit\"\n", to: marks + "/step")
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitFor(id, .blocked)
        XCTAssertEqual(item(id).reason, "sandbox denied: refused.test:8443")
        sleep(1)
        XCTAssertEqual(item(id).state, .blocked, item(id).reason)
        XCTAssertEqual((try show(id)["refused_hosts"] as? [NSDictionary])?.first?["config_line"] as? String,
                       #"allow_hosts = ["refused.test:8443"]"#)
    }

    func testARefusalTheWorkerGotPastDoesNotBlock() throws {
        try start(sandbox: true, hosts: #"["listed.test"]"#)
        try fixture.write("""
        curl -sS -m 10 https://refused.test
        say busy
        say busy
        "$ctl" queue show "$(cat "$r/id")" > "$r/shown"
        echo 'Did without it.'
        sleep 0.5
        say done
        touch "$r/over"

        """, to: marks + "/step")
        let id = try addReady()
        try fixture.write(id, to: marks + "/id")
        _ = try ctl("queue", "start")
        try waitUntil("its turn ended") { self.mark("over") != nil }
        sleep(1)
        XCTAssertEqual(item(id).state, .running, item(id).reason)
        let shown = try show(id)
        XCTAssertNil(shown["denied_host"])
        XCTAssertEqual((shown["refused_hosts"] as? [[String: Any]])?.first?["host"] as? String, "refused.test", "still listed")
        // Not to a caller in a sandbox: the lines have config.toml's lists in them.
        let inside = try json((0, mark("shown") ?? ""))
        XCTAssertEqual(inside["id"] as? String, id)
        XCTAssertNil(inside["refused_hosts"])
        XCTAssertNil(inside["network_mode"])
    }

    func testAToolThatStartsItsOwnSandboxSaysSo() throws {
        let nested = "/usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true"
        try start(sandbox: true, check: nested)
        try fixture.write("""
        \(nested)
        sleep 0.5
        say done

        """, to: marks + "/step")
        let screen = try addReady()
        _ = try ctl("queue", "start")
        try waitFor(screen, .blocked)
        XCTAssertTrue(mark("said")?.contains("sandbox_apply: Operation not permitted") == true, mark("said") ?? "")
        XCTAssertEqual(item(screen).reason, "sandbox denied: \(Queue.nestedSandboxReason)")
        XCTAssertEqual(Queue.blockedKind(item(screen)), "sandbox")
        _ = try ctl("queue", "drop", screen)

        // A check of its own that fails the same way.
        try fixture.write("""
        echo work > work.txt
        git add work.txt && git commit -qm work
        "$ctl" report "Did it."

        """, to: marks + "/step")
        let checked = try addReady()
        try waitFor(checked, .review)
        XCTAssertTrue(item(checked).reason.hasPrefix("checks failed ("), item(checked).reason)
        XCTAssertTrue(item(checked).reason.hasSuffix(Queue.nestedSandboxReason), item(checked).reason)
    }

    /// Two checks that pass on the base: one then can't start its own sandbox
    /// (and says so long before its output ends), the other just fails.
    private static let boxed = "test ! -f boxed || { /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true; "
        + "seq 1 250; false; }"

    func testANestedSandboxIsFoundHoweverLongTheOutput() throws {
        try start(sandbox: true, named: [("box", Self.boxed)])
        try assertItsNestedSandboxStaysYours()
    }

    /// More output after the denial than cortlandd keeps.
    func testANestedSandboxIsFoundInOutputCortlanddDrops() throws {
        try start(sandbox: true, named: [("box", Self.boxed.replacingOccurrences(of: "seq 1 250", with: "yes | head -c 1200000"))])
        try assertItsNestedSandboxStaysYours()
    }

    /// The check fails in one test, which passes when it runs again alone.
    func testANestedSandboxIsSaidWhenTheReplayPasses() throws {
        try fixture.write("""
        commands = [{ name = "box", run = "\(Self.boxed.replacingOccurrences(of: "seq 1 250", with: "echo 'FAIL!  : A::x() no'"))", \
        tests = "qtest", replay = "touch '\(marks)/replayed'" }]
        """, to: repo + "/.cortland/verify.toml")
        try fixture.git("add", ".")
        try fixture.git("commit", "-qm", "checks")
        try start(sandbox: true)
        try assertItsNestedSandboxStaysYours()
        XCTAssertNotNil(mark("replayed"))
    }

    /// A worker commits a file that makes the check named box fail.
    private func assertItsNestedSandboxStaysYours(line: UInt = #line) throws {
        try fixture.write("""
        touch boxed
        git add boxed && git commit -qm boxed
        "$ctl" report "Did it."

        """, to: marks + "/step")
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitFor(id, .review)
        XCTAssertEqual(item(id).reason, "checks failed (box): \(Queue.nestedSandboxReason)", line: line)
        XCTAssertFalse(try taskText(id).contains("The checks failed after your report"), "nothing went to the worker", line: line)
        let why = try json(ctl("queue", "why", id, "--json"), line: line)
        XCTAssertEqual(why["headline"] as? String, "Checks failed: a tool couldn't start its own sandbox", "\(why)", line: line)
        XCTAssertTrue((why["reason"] as? String)?.contains(Queue.nestedSandboxReason) == true, "\(why)", line: line)
    }

    func testOnlyTheOrdinaryFailureGoesBackAndTheNestedSandboxStaysYours() throws {
        try start(sandbox: true, named: [("box", Self.boxed), ("unit", "test ! -f broken || { echo unit-is-broken; false; }")])
        try fixture.write("""
        touch boxed broken
        git add boxed broken && git commit -qm both
        "$ctl" report "Did it."
        while [ ! -e "$r/again" ]; do sleep 0.1; done
        echo more > more.txt
        git add more.txt && git commit -qm more
        "$ctl" report "Did it again."

        """, to: marks + "/step")
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitUntil("it's sent back: \(item(id).state) \(item(id).reason)") {
            try self.item(id).state == .running && self.taskText(id).contains("The checks failed after your report")
        }
        let log = try XCTUnwrap(TaskBoard.loadFullTask(fromFile: taskFile(id), expectedID: item(id).task)).log
        let sent = try XCTUnwrap(log.last { $0.kind == "checks" }?.text)
        XCTAssertTrue(sent.contains("unit (new: "), sent)
        XCTAssertTrue(sent.contains("unit-is-broken"), sent)
        XCTAssertFalse(sent.contains("box"), sent)
        let round = try assertWhySaysOnlyUnitWasSent(id)
        XCTAssertEqual(round, "The worker has unit (its automatic round). Yours (box): turn that tool's sandbox off, "
            + "or retry it unsandboxed.")

        // Both still fail once the automatic round is spent.
        try fixture.write("", to: marks + "/again")
        try waitFor(id, .review)
        XCTAssertEqual(item(id).reason, "checks failed (box): \(Queue.nestedSandboxReason) Also new: unit.")
        let review = try assertWhySaysOnlyUnitWasSent(id)
        XCTAssertTrue(review.hasPrefix("The automatic round is used: "), review)
        XCTAssertTrue(review.hasSuffix(" Yours (box): turn that tool's sandbox off, or retry it unsandboxed."), review)
    }

    /// queue why keeps both failures, names box as the person's and why, and
    /// says only unit was sent. Gives what it says to do next.
    private func assertWhySaysOnlyUnitWasSent(_ id: String, line: UInt = #line) throws -> String {
        let why = try json(ctl("queue", "why", id, "--json"), line: line)
        XCTAssertEqual(why["status"] as? String, "fail", "\(why)", line: line)
        XCTAssertEqual(why["headline"] as? String, "1 new failure against the base, and a tool couldn't start its own sandbox",
                       "\(why)", line: line)
        let reason = why["reason"] as? String ?? ""
        XCTAssertTrue(reason.hasPrefix("unit fails here and passes on the pinned base "), reason, line: line)
        XCTAssertTrue(reason.hasSuffix(" Not sent, for your decision: box. \(Queue.nestedSandboxReason)"), reason, line: line)
        let failures = (why["failures"] as? [[String: Any]] ?? []).map { ($0["check"] as? String ?? "", $0) }
        XCTAssertEqual(failures.map(\.0).sorted(), ["box", "unit"], "both kept: \(why)", line: line)
        for (check, f) in failures {
            XCTAssertEqual(f["class"] as? String, "regression", "\(f)", line: line)
            let text = f["why"] as? String ?? ""
            XCTAssertEqual(text.hasPrefix("kept for you, not sent: "), check == "box", text, line: line)
        }
        return (why["next"] as? [String: Any])?["text"] as? String ?? ""
    }

    private func taskFile(_ id: String) -> String {
        TaskBoard.tasksDirectory(repositoryRoot: repo, directory: repo).appendingPathComponent(item(id).task + ".md").path
    }

    private func taskText(_ id: String) throws -> String { try XCTUnwrap(fixture.read(taskFile(id))) }

    /// SwiftPM's own sandbox can't start in the worker's or its checks'.
    @MainActor
    func testAWorkerAndItsChecksBuildASwiftPackage() throws {
        try fixture.makeSwiftPackage(repo + "/tiny")
        try fixture.write(".build\n", to: repo + "/tiny/.gitignore")
        try fixture.git("add", ".")
        try fixture.git("commit", "-qm", "tiny")
        try ShellIntegration.installSandboxShims(home: fixture.home)
        try start(sandbox: true, check: "cd tiny && swift build > '\(marks)/check' 2>&1")
        try fixture.write("""
        (cd tiny && swift build; echo "status=$?") > "$r/worker" 2>&1
        rm -rf tiny/.build
        echo work > work.txt
        git add work.txt && git commit -qm work
        "$ctl" report "Did it."

        """, to: marks + "/step")
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitUntil("\(id) is checked: \(mark("worker") ?? "") \(mark("check") ?? "")", timeout: 120) { self.item(id).state == .review }
        XCTAssertTrue(mark("worker")?.hasSuffix("status=0\n") == true, mark("worker") ?? "")
        XCTAssertEqual(item(id).checks, "pass", mark("check") ?? "")
        XCTAssertTrue(mark("check")?.contains("Build complete!") == true, mark("check") ?? "")
    }

    /// The worker's own `verify`, twice on the same files.
    func testItsChecksRunInItsSandboxAndNeverReuseAPass() throws {
        let check = "echo run >> '\(marks)/runs'; env > '\(marks)/checkenv'; "
            + "cat '\(fixture.home)/.ssh/id_test' 2> '\(marks)/denied'; true"
        try start(sandbox: false, check: check)
        try fixture.write("""
        "$ctl" verify --wait > "$r/first"
        "$ctl" verify --wait > "$r/second"
        touch "$r/over"

        """, to: marks + "/step")
        _ = try addReady()
        _ = try ctl("queue", "start")
        try waitUntil("both runs ended") { self.mark("over") != nil }
        XCTAssertEqual(mark("runs"), "run\nrun\n", mark("said") ?? "")
        for name in ["first", "second"] {
            let reply = try json((0, mark(name) ?? ""))
            XCTAssertEqual(reply["passed"] as? Int, 1, "\(reply)")
            XCTAssertNil(reply["reused"])
            XCTAssertEqual((reply["evidence"] as? [String: Any])?["tree"] as? String, "", "no fingerprint")
        }
        XCTAssertTrue(mark("denied")?.contains("Operation not permitted") == true, mark("denied") ?? "")
        XCTAssertFalse((mark("checkenv") ?? "SECRET_TOKEN").contains("SECRET_TOKEN"))
    }

    func testAWholeTurnOfASandboxedWorkerRunsItsChecksWithNoFingerprint() throws {
        XCTAssertEqual(try fingerprintsOfWholeTurns(sandbox: true).folders, [])
    }

    func testASandboxedWorkersSubmoduleTakesTheFullChecks() throws {
        XCTAssertEqual(try checksOfADocsChange(sandbox: true), "full\n")
    }

    /// The worker's pane closes while cortlandd still asks git where its
    /// checkout is: its checks stay in its sandbox. Git is held by a named
    /// pipe that worktree's config includes, and a filter says when a
    /// fingerprint is taken.
    func testAPaneThatClosesBeforeItsChecksStartLeavesThemInItsSandbox() throws {
        let check = "echo run >> '\(marks)/runs'; cat '\(fixture.home)/.ssh/id_test' > '\(marks)/leaked'; true"
        try start(sandbox: true, check: check)
        try fixture.write("""
        echo '* filter=mark' > .gitattributes
        touch "$r/over"

        """, to: marks + "/step")
        let id = try addReady()
        _ = try ctl("queue", "start")
        try waitUntil("the worker is through") { self.mark("over") != nil }
        let pane = try workerPane(id)
        sleep(1)  // its turn's start is noted

        // Only a fingerprint has an index of its own: the worktree list runs git status there too.
        try fixture.git("config", "filter.mark.clean", "test -z \"$GIT_INDEX_FILE\" || touch '\(marks)/fingerprinted'; cat")
        try fixture.git("config", "extensions.worktreeConfig", "true")
        let config = repo + "/.git/worktrees/" + (item(id).worktree as NSString).lastPathComponent + "/config.worktree"
        let pipe = fixture.root + "/pipe"
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        try fixture.write("[include]\n\tpath = \(pipe)\n", to: config)

        // Opens once git reads the other end, which waits until it closes.
        func hold() -> Int32 { open(pipe, O_WRONLY | O_NONBLOCK) }
        // Read once `answered` is fulfilled.
        nonisolated(unsafe) var reply = (status: Int32(-1), output: "it didn't run")
        let answered = expectation(description: "verify is answered")
        nonisolated(unsafe) let test = self
        DispatchQueue.global().async {
            if let got = try? test.ctl(["verify", "--pane", pane, "--wait"]) { reply = got }
            answered.fulfill()
        }
        var held: Int32 = -1
        try waitUntil("git is held") {
            held = hold()
            return held >= 0
        }
        XCTAssertNil(mark("runs"))
        XCTAssertEqual(try self.ctl(["pane", "close", pane]).status, 0)
        try waitUntil("the pane is gone") { try self.ctl(["pane", "sandbox-info", pane]).status != 0 }
        try fixture.write("", to: config)
        close(held)
        let end = Date() + 5
        while Date() < end, mark("runs") == nil {
            let more = hold()
            if more >= 0 { close(more) }
            RunLoop.main.run(until: Date() + 0.02)
        }
        wait(for: [answered], timeout: 20)
        XCTAssertEqual(mark("runs"), "run\n", reply.output)
        XCTAssertEqual(mark("leaked"), "", "the check read what its sandbox hides")
        XCTAssertNil(mark("fingerprinted"), "git ran in the agent's checkout outside its sandbox")
    }

    /// A failure is compared with the base, whose checks run in the worker's
    /// sandbox too, in a checkout of their own.
    func testTheBasesChecksRunInTheWorkersSandbox() throws {
        let check = "pwd >> '\(marks)/ran'; cat '\(fixture.home)/.ssh/id_test' 2>> '\(marks)/denied'; "
            + "touch built && rm built && test ! -f broken"
        try start(sandbox: false, check: check)
        try fixture.write("""
        touch broken
        git add broken && git commit -qm broken
        "$ctl" report "Did it."
        touch "$r/over"

        """, to: marks + "/step")
        let id = try addReady()
        _ = try ctl("queue", "start")
        let baselines = (Queue.queueDir(repo) as NSString).appendingPathComponent("reports/baselines")
        func kept() -> [String] {
            ((try? FileManager.default.subpathsOfDirectory(atPath: baselines)) ?? []).filter { $0.hasSuffix(".json") }
        }
        try waitUntil("the base's result is kept: \(mark("ran") ?? "nothing ran")") { !kept().isEmpty }
        let result = try XCTUnwrap(fixture.read(baselines + "/" + kept()[0]))
        XCTAssertTrue(result.replacingOccurrences(of: " ", with: "").contains("\"sandboxed\":true"), result)
        let ran = (mark("ran") ?? "").split(separator: "\n").map(String.init)
        XCTAssertTrue(ran.contains { $0 == Sandbox.realPath(item(id).worktree) }, "\(ran)")
        XCTAssertTrue(ran.contains { $0 != Sandbox.realPath(item(id).worktree) }, "\(ran)")
        XCTAssertEqual((mark("denied") ?? "").components(separatedBy: "Operation not permitted").count - 1, ran.count)
    }

    /// Merge checks of a sandboxed item's work, or of work built on it, run in
    /// a sandbox whose workspace is the combination's checkout.
    func testASandboxedUnitsMergeChecksRunInASandbox() throws {
        try startWithMergeChecks(sandbox: true)
        let thing = try accepted("Thing")
        let units = try [thing, accepted("On top", sandbox: false, on: thing.branch, after: [thing.id])]
        for it in units {
            let got = try mergeCheck(it)
            XCTAssertEqual(got.states, ["inside": "passed", "outside": "failed", "ref": "failed", "allowed": "failed"], got.output)
            XCTAssertEqual(got.sandboxed, true, got.output)
            XCTAssertEqual(got.output.components(separatedBy: "peration not permitted").count - 1, 3, got.output)
            XCTAssertTrue((mark("pwd") ?? "").contains("/candidate-runs/\(it.id)-"), mark("pwd") ?? "")
            XCTAssertEqual(try mergeChecksLeft(), [])
            XCTAssertNil(mark("hook"))
        }
    }

    /// A worker ran in a sandbox; then its worktree went, the list that named
    /// it too, and the sandbox was turned off. Its merge checks stay in one,
    /// and so do those of work built on it.
    func testTurningTheSandboxOffKeepsARealWorkersMergeChecksInOne() throws {
        try startWithMergeChecks(sandbox: true)
        let it = try ranAndAccepted()
        XCTAssertEqual(it.ranSandboxed, "true")
        try restart(sandbox: false)
        for unit in try [it, accepted("On top", sandbox: false, on: it.branch, after: [it.id])] {
            let got = try mergeCheck(unit)
            XCTAssertEqual(got.states, ["inside": "passed", "outside": "failed", "ref": "failed", "allowed": "failed"], got.output)
            XCTAssertEqual(got.sandboxed, true, got.output)
            XCTAssertEqual(try mergeChecksLeft(), [])
        }
    }

    /// Checks that do only what they may make it ready to merge.
    func testASandboxedUnitsMergeChecksCanPass() throws {
        try start(sandbox: true, check: "echo x > built && rm built && git status")
        let got = try ctl("queue", "check-merge", accepted("Thing").id, "--wait")
        XCTAssertEqual(got.status, 0, got.output)
        XCTAssertTrue(got.output.contains("Ready to merge"), got.output)
    }
}
