import XCTest
@testable import Cortland

/// Session titles in the Agents panel: which reported logs count, the agent's
/// own title, the background queue, and the row's title and status text. Every
/// test works in a temporary home; none reads the real `~/.claude`, `~/.codex`
/// or `~/.pi`.
@MainActor
final class LiveSessionTitlesTests: XCTestCase {
    private var home: URL!
    private var claudeDir: URL!
    private var codexDir: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        // Resolved (/private/var, not /var), as `canonicalAgentLog` returns it.
        let temp = realpath(fm.temporaryDirectory.path, nil).map { p in defer { free(p) }; return String(cString: p) }
        home = URL(fileURLWithPath: try XCTUnwrap(temp)).appendingPathComponent("LiveSessionTitlesTests-\(UUID().uuidString)")
        claudeDir = home.appendingPathComponent(".claude/projects/-repo")
        codexDir = home.appendingPathComponent(".codex/sessions/2026/11/28")
        try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: home)
    }

    private func write(_ lines: String, to url: URL) throws -> String {
        try lines.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private let claudeLog = """
    {"type":"user","cwd":"/repo","message":{"role":"user","content":[{"type":"text","text":"fix the flaky watcher test"}]}}
    {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Looking at the watcher."}]}}
    """

    private let codexLog = """
    {"type":"session_meta","payload":{"cwd":"/repo","session_id":"abc","id":"abc","thread_source":"user","timestamp":"2026-11-28T10:00:00Z"}}
    {"type":"event_msg","payload":{"type":"user_message","message":"add a dark mode toggle"}}
    {"type":"event_msg","payload":{"type":"agent_message","message":"I'll add it to Preferences."}}
    """

    // MARK: - Agent names and log paths

    func testAgentNames() {
        XCTAssertEqual(LiveSessionTitles.agent(named: "claude"), .claude)
        XCTAssertEqual(LiveSessionTitles.agent(named: "codex"), .codex)
        XCTAssertEqual(LiveSessionTitles.agent(named: "agy"), .agy)
        XCTAssertEqual(LiveSessionTitles.agent(named: "pi"), .pi)
        XCTAssertNil(LiveSessionTitles.agent(named: "Claude"))
        XCTAssertNil(LiveSessionTitles.agent(named: nil))
    }

    func testLogUnderTheAgentsOwnRootCounts() throws {
        let claude = try write(claudeLog, to: claudeDir.appendingPathComponent("s1.jsonl"))
        let codex = try write(codexLog, to: codexDir.appendingPathComponent("rollout-abc.jsonl"))
        XCTAssertTrue(LiveSessionTitles.isAgentLog(claude, agent: .claude, home: home))
        XCTAssertTrue(LiveSessionTitles.isAgentLog(codex, agent: .codex, home: home))
        // Each agent's log counts only under its own root.
        XCTAssertFalse(LiveSessionTitles.isAgentLog(claude, agent: .codex, home: home))
        XCTAssertFalse(LiveSessionTitles.isAgentLog(codex, agent: .claude, home: home))
    }

    func testNotYetWrittenLogCountsWhenItsDirectoryExists() {
        let fresh = claudeDir.appendingPathComponent("new.jsonl").path
        XCTAssertTrue(LiveSessionTitles.isAgentLog(fresh, agent: .claude, home: home))
        let noDir = home.appendingPathComponent(".claude/projects/missing/new.jsonl").path
        XCTAssertFalse(LiveSessionTitles.isAgentLog(noDir, agent: .claude, home: home))
    }

    func testOtherPathsAreRejected() throws {
        let text = try write("x", to: claudeDir.appendingPathComponent("notes.txt"))
        XCTAssertFalse(LiveSessionTitles.isAgentLog(text, agent: .claude, home: home))
        XCTAssertFalse(LiveSessionTitles.isAgentLog("relative/s.jsonl", agent: .claude, home: home))
        XCTAssertFalse(LiveSessionTitles.isAgentLog("", agent: .claude, home: home))
        let outside = try write(claudeLog, to: home.appendingPathComponent("elsewhere.jsonl"))
        XCTAssertFalse(LiveSessionTitles.isAgentLog(outside, agent: .claude, home: home))
        // ".." can't climb out of the root.
        let climb = claudeDir.path + "/../../../elsewhere.jsonl"
        XCTAssertFalse(LiveSessionTitles.isAgentLog(climb, agent: .claude, home: home))
    }

    func testSymlinksAreResolved() throws {
        let outside = try write(claudeLog, to: home.appendingPathComponent("elsewhere.jsonl"))
        let link = claudeDir.appendingPathComponent("link.jsonl")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: outside)
        XCTAssertFalse(LiveSessionTitles.isAgentLog(link.path, agent: .claude, home: home))

        // A root that is itself a symlink still holds its logs.
        let realRoot = home.appendingPathComponent("real-codex")
        try fm.createDirectory(at: realRoot.appendingPathComponent("day"), withIntermediateDirectories: true)
        try fm.removeItem(at: home.appendingPathComponent(".codex/sessions"))
        try fm.createSymbolicLink(at: home.appendingPathComponent(".codex/sessions"), withDestinationURL: realRoot)
        let viaLink = try write(codexLog, to: home.appendingPathComponent(".codex/sessions/day/r.jsonl"))
        XCTAssertTrue(LiveSessionTitles.isAgentLog(viaLink, agent: .codex, home: home))
    }

    func testDanglingSymlinkIsRefused() throws {
        let link = claudeDir.appendingPathComponent("dangling.jsonl")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: home.appendingPathComponent("later.jsonl").path)
        XCTAssertNil(LiveSessionTitles.canonicalAgentLog(link.path, agent: .claude, home: home))
        XCTAssertFalse(LiveSessionTitles.isAgentLog(link.path, agent: .claude, home: home))
    }

    func testSiblingWithTheRootAsPrefixAndNULAreRefused() throws {
        let evil = home.appendingPathComponent(".claude/projects-evil")
        try fm.createDirectory(at: evil, withIntermediateDirectories: true)
        let log = try write(claudeLog, to: evil.appendingPathComponent("s.jsonl"))
        XCTAssertNil(LiveSessionTitles.canonicalAgentLog(log, agent: .claude, home: home))
        let nul = claudeDir.path + "/a\u{0}b.jsonl"
        XCTAssertNil(LiveSessionTitles.canonicalAgentLog(nul, agent: .claude, home: home))
    }

    func testCanonicalPathResolvesASymlinkedRoot() throws {
        let realRoot = home.appendingPathComponent("real-codex")
        try fm.createDirectory(at: realRoot.appendingPathComponent("day"), withIntermediateDirectories: true)
        try fm.removeItem(at: home.appendingPathComponent(".codex/sessions"))
        try fm.createSymbolicLink(at: home.appendingPathComponent(".codex/sessions"), withDestinationURL: realRoot)
        let viaLink = try write(codexLog, to: home.appendingPathComponent(".codex/sessions/day/r.jsonl"))
        XCTAssertEqual(LiveSessionTitles.canonicalAgentLog(viaLink, agent: .codex, home: home),
                       realRoot.appendingPathComponent("day/r.jsonl").path)
        // Not yet written: the resolved directory plus the file name.
        XCTAssertEqual(LiveSessionTitles.canonicalAgentLog(home.path + "/.codex/sessions/day/new.jsonl", agent: .codex, home: home),
                       realRoot.appendingPathComponent("day/new.jsonl").path)
    }

    // MARK: - The agent's own title

    private func aiTitle(_ title: String) -> String { #"{"type":"ai-title","aiTitle":"\#(title)"}"# }

    func testTheWholeLogIsRead() throws {
        let later = (0..<50).map { #"{"type":"user","message":{"role":"user","content":"later prompt \#($0)"}}"# }
        let url = claudeDir.appendingPathComponent("long.jsonl")
        _ = try write(claudeLog + "\n" + later.joined(separator: "\n"), to: url)
        XCTAssertEqual(SessionTranscript.turns(at: url).count, 52)

        let agyURL = home.appendingPathComponent("agy.jsonl")
        _ = try write("""
        {"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>add tests</USER_REQUEST>"}
        {"step_index":1,"type":"PLANNER_RESPONSE","content":"Adding them."}
        {"step_index":2,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>more</USER_REQUEST>"}
        """, to: agyURL)
        XCTAssertEqual(SessionTranscript.turns(at: agyURL).map(\.text), ["add tests", "Adding them.", "more"])
    }

    func testOnlyTheAgentsOwnTitleCounts() throws {
        let titled = try write(claudeLog + "\n" + aiTitle("Fix flaky watcher") + "\n", to: claudeDir.appendingPathComponent("s.jsonl"))
        XCTAssertEqual(LiveSessionTitles.title(logPath: titled, agent: .claude), "Fix flaky watcher")
        // Never the first prompt.
        let untitled = try write(claudeLog, to: claudeDir.appendingPathComponent("u.jsonl"))
        XCTAssertNil(LiveSessionTitles.title(logPath: untitled, agent: .claude))
        let codex = try write(codexLog, to: codexDir.appendingPathComponent("rollout-abc.jsonl"))
        XCTAssertNil(LiveSessionTitles.title(logPath: codex, agent: .codex))
        XCTAssertNil(LiveSessionTitles.title(logPath: claudeDir.appendingPathComponent("unwritten.jsonl").path, agent: .claude))
    }

    /// Asks `queue` and waits for the read to finish, titled or not.
    private func read(_ path: String, _ agent: SessionAgent, with queue: LiveSessionTitleQueue) {
        queue.request(path, agent: agent)
        // The queue is serial, so a second log's answer comes after the first's.
        let marker = claudeDir.appendingPathComponent("marker-\(UUID().uuidString).jsonl")
        try? (aiTitle("done") + "\n").write(to: marker, atomically: true, encoding: .utf8)
        queue.request(marker.path, agent: .claude)
        drain { queue.title(for: marker.path) != nil }
    }

    func testLiveTitlesAreTheAgentsOwnCutShortAndKept() throws {
        let log = claudeDir.appendingPathComponent("s.jsonl")
        let long = String(repeating: "a", count: 200)
        let path = try write(claudeLog + "\n" + aiTitle(long) + "\n", to: log)
        let queue = LiveSessionTitleQueue()
        read(path, .claude, with: queue)
        XCTAssertEqual(queue.title(for: path), String(long.prefix(LiveSessionTitles.maxTitleChars)))
        // Found once, it's kept and the log isn't read again.
        _ = try write(claudeLog + "\n" + aiTitle("Another") + "\n", to: log)
        read(path, .claude, with: queue)
        XCTAssertEqual(queue.title(for: path), String(long.prefix(LiveSessionTitles.maxTitleChars)))
    }

    func testLiveTitlesAskAgainUntilTheAgentWritesOne() throws {
        let log = claudeDir.appendingPathComponent("s.jsonl")
        let queue = LiveSessionTitleQueue()
        read(log.path, .claude, with: queue)   // not written yet
        XCTAssertNil(queue.title(for: log.path))
        _ = try write(claudeLog, to: log)
        read(log.path, .claude, with: queue)
        XCTAssertNil(queue.title(for: log.path))
        _ = try write(claudeLog + "\n" + aiTitle("Fix flaky watcher") + "\n", to: log)
        read(log.path, .claude, with: queue)
        XCTAssertEqual(queue.title(for: log.path), "Fix flaky watcher")
    }

    func testPiLiveTitles() throws {
        let dir = home.appendingPathComponent(".pi/agent/sessions/--repo--")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let plainLog = """
        {"type":"session","version":3,"id":"01a2","timestamp":"2026-12-03T16:23:41.172Z","cwd":"/repo"}
        {"type":"message","id":"u1","message":{"role":"user","content":"why does the app crash"}}
        """
        let plain = try write(plainLog, to: dir.appendingPathComponent("a_plain.jsonl"))
        let named = try write(plainLog + "\n" + #"{"type":"session_info","id":"i1","name":"Crash hunt"}"# + "\n",
                              to: dir.appendingPathComponent("a_named.jsonl"))
        XCTAssertEqual(LiveSessionTitles.canonicalAgentLog(named, agent: .pi, home: home), named)
        let queue = LiveSessionTitleQueue()
        read(named, .pi, with: queue)
        read(plain, .pi, with: queue)
        XCTAssertEqual(queue.title(for: named), "Crash hunt")
        XCTAssertNil(queue.title(for: plain))
    }

    // MARK: - Queue

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var offMain = true
        func next() -> String? {
            lock.lock(); defer { lock.unlock() }
            count += 1
            if Thread.isMainThread { offMain = false }
            return "T"
        }
        var total: Int { lock.lock(); defer { lock.unlock() }; return count }
        var ranOffMain: Bool { lock.lock(); defer { lock.unlock() }; return offMain }
    }

    private func drain(until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !done() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testQueueTitlesEachSessionOnce() {
        let calls = Calls()
        let queue = LiveSessionTitleQueue(resolver: { _, _ in calls.next() })
        var titled: [String] = []
        queue.onTitled = { path, title in titled.append("\(path)=\(title)") }
        queue.request("/a.jsonl", agent: .claude)
        queue.request("/a.jsonl", agent: .claude)   // in flight: not asked twice
        drain { !titled.isEmpty }
        XCTAssertEqual(titled, ["/a.jsonl=T"])
        XCTAssertEqual(queue.title(for: "/a.jsonl"), "T")
        queue.request("/a.jsonl", agent: .claude)   // titled: never again
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(calls.total, 1)
        XCTAssertTrue(calls.ranOffMain)
    }

    // MARK: - Agents panel

    func testRowTitlePrefersNameThenWorkerThenSessionTitle() {
        typealias D = AgentDashboardViewController
        XCTAssertEqual(D.rowTitle(name: "fixer", workerID: "t1abc.1", workerRole: "impl", sessionTitle: "S", paneTitle: "p"), "fixer")
        XCTAssertEqual(D.rowTitle(name: nil, workerID: "t1abc.1", workerRole: "impl", sessionTitle: "S", paneTitle: "p"), "impl")
        XCTAssertEqual(D.rowTitle(name: nil, workerID: "t1abc.1", workerRole: "", sessionTitle: "S", paneTitle: "p"), "t1abc.1")
        XCTAssertEqual(D.rowTitle(name: nil, workerID: nil, workerRole: nil, sessionTitle: "Fix flaky watcher", paneTitle: "cortland (main)"), "Fix flaky watcher")
        XCTAssertEqual(D.rowTitle(name: "", workerID: nil, workerRole: nil, sessionTitle: nil, paneTitle: "cortland (main)"), "cortland (main)")
        XCTAssertEqual(D.rowTitle(name: nil, workerID: nil, workerRole: nil, sessionTitle: "", paneTitle: ""), "Terminal")
    }

    // MARK: - IPC

    func testTelemetryRequestsCarryLogPathAndAgentUnchecked() throws {
        let paneID = UUID()
        let reset = try JSONDecoder().decode(IPCCommand.self, from: JSONSerialization.data(withJSONObject: [
            "action": "reset_telemetry", "pane_id": paneID.uuidString,
            "log_path": "/tmp/x.jsonl", "agent": "agy",
        ]))
        guard case let .resetTelemetry(decodedPane, logPath, agent) = IPCCommandType.from(reset) else {
            return XCTFail("Expected resetTelemetry")
        }
        XCTAssertEqual(decodedPane, paneID)
        XCTAssertEqual(logPath, "/tmp/x.jsonl")
        XCTAssertEqual(agent, "agy")

        let bare = try JSONDecoder().decode(IPCCommand.self, from: JSONSerialization.data(withJSONObject: [
            "action": "reset_telemetry", "pane_id": paneID.uuidString,
        ]))
        guard case let .resetTelemetry(_, noPath, noAgent) = IPCCommandType.from(bare) else {
            return XCTFail("Expected resetTelemetry")
        }
        XCTAssertNil(noPath)
        XCTAssertNil(noAgent)
    }
}
