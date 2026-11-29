import XCTest
@testable import Cortland

/// Session titles in the Agents panel: which reported logs count, where a
/// title comes from, the background queue's once-per-session rule, and the
/// row's title and status text. Every test works in a temporary home; none
/// runs Ollama or reads the real `~/.claude` or `~/.codex`.
@MainActor
final class LiveSessionTitlesTests: XCTestCase {
    private var home: URL!
    private var claudeDir: URL!
    private var codexDir: URL!
    private var cacheURL: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        // Resolved (/private/var, not /var), the spelling the Session Recall
        // scan reports, so cache keys match.
        let temp = realpath(fm.temporaryDirectory.path, nil).map { p in defer { free(p) }; return String(cString: p) }
        home = URL(fileURLWithPath: try XCTUnwrap(temp)).appendingPathComponent("LiveSessionTitlesTests-\(UUID().uuidString)")
        claudeDir = home.appendingPathComponent(".claude/projects/-repo")
        codexDir = home.appendingPathComponent(".codex/sessions/2026/11/28")
        cacheURL = home.appendingPathComponent("cache/session-recall-cache.json")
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

    // MARK: - Title source

    func testSourcePrefersCacheThenAgentThenModel() {
        XCTAssertEqual(
            LiveSessionTitles.source(cachedTitle: "Cached", agentTitle: "Own", prompt: "p", reply: "r"),
            .cached("Cached")
        )
        XCTAssertEqual(
            LiveSessionTitles.source(cachedTitle: nil, agentTitle: "Own", prompt: "p", reply: "r"),
            .agent("Own")
        )
        XCTAssertEqual(
            LiveSessionTitles.source(cachedTitle: "", agentTitle: "  ", prompt: "p", reply: "r"),
            .model(prompt: "p", reply: "r")
        )
        XCTAssertEqual(
            LiveSessionTitles.source(cachedTitle: nil, agentTitle: nil, prompt: "", reply: ""),
            .nothingYet
        )
    }

    func testAgentTitleIsCapped() {
        let long = String(repeating: "a", count: 200)
        guard case .agent(let title) = LiveSessionTitles.source(cachedTitle: nil, agentTitle: long, prompt: "", reply: "")
        else { return XCTFail("Expected the agent's title") }
        XCTAssertEqual(title.count, SessionTitler.maxTitleChars)
    }

    func testOpeningIsFirstPromptAndTheReplyAfterIt() {
        let turns: [SessionTranscript.Turn] = [
            .init(role: .assistant, text: "banner"),
            .init(role: .user, text: "first prompt"),
            .init(role: .tool, text: "ls"),
            .init(role: .assistant, text: "first reply"),
            .init(role: .user, text: "second prompt"),
        ]
        let opening = LiveSessionTitles.opening(of: turns)
        XCTAssertEqual(opening.prompt, "first prompt")
        XCTAssertEqual(opening.reply, "first reply")
        XCTAssertEqual(LiveSessionTitles.opening(of: []).prompt, "")
    }

    // MARK: - Resolving

    func testTheOpeningReadStopsAtTheFirstReply() throws {
        let later = (0..<50).map { #"{"type":"user","message":{"role":"user","content":"later prompt \#($0)"}}"# }
        let url = claudeDir.appendingPathComponent("long.jsonl")
        _ = try write(claudeLog + "\n" + later.joined(separator: "\n"), to: url)
        let opening = SessionTranscript.turns(at: url, until: LiveSessionTitles.hasOpening)
        XCTAssertEqual(opening.map(\.text), ["fix the flaky watcher test", "Looking at the watcher."])
        XCTAssertEqual(SessionTranscript.turns(at: url).count, 52, "without a stop it reads the whole log")

        // agy: the reply step closes the opening too.
        let agyURL = home.appendingPathComponent("agy.jsonl")
        _ = try write("""
        {"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>add tests</USER_REQUEST>"}
        {"step_index":1,"type":"PLANNER_RESPONSE","content":"Adding them."}
        {"step_index":2,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>more</USER_REQUEST>"}
        """, to: agyURL)
        XCTAssertEqual(SessionTranscript.turns(at: agyURL, until: LiveSessionTitles.hasOpening).map(\.text),
                       ["add tests", "Adding them."])
    }

    func testClaudesOwnTitleNeedsNoModel() throws {
        let path = try write(claudeLog + "\n{\"type\":\"ai-title\",\"aiTitle\":\"Fix flaky watcher\"}\n",
                             to: claudeDir.appendingPathComponent("s.jsonl"))
        let titler = SessionTitler(runner: { _ in XCTFail("model must not run"); return nil })
        let outcome = LiveSessionTitles.resolve(logPath: path, agent: .claude, cacheURL: cacheURL, titler: titler)
        XCTAssertEqual(outcome, .titled("Fix flaky watcher"))
    }

    func testModelTitleIsStoredAndReusedFromTheCache() throws {
        let path = try write(codexLog, to: codexDir.appendingPathComponent("rollout-abc.jsonl"))
        final class Prompts: @unchecked Sendable { var seen: [String] = [] }
        let prompts = Prompts()
        let titler = SessionTitler(runner: { prompt in prompts.seen.append(prompt); return "Dark mode toggle\n" })
        XCTAssertEqual(
            LiveSessionTitles.resolve(logPath: path, agent: .codex, cacheURL: cacheURL, titler: titler),
            .titled("Dark mode toggle")
        )
        XCTAssertEqual(prompts.seen.count, 1)
        XCTAssertTrue(prompts.seen[0].contains("add a dark mode toggle"))
        XCTAssertTrue(prompts.seen[0].contains("I'll add it to Preferences."))
        XCTAssertEqual(SessionRecallCache.generatedTitle(forLogPath: path, cacheURL: cacheURL), "Dark mode toggle")

        let again = LiveSessionTitles.resolve(logPath: path, agent: .codex, cacheURL: cacheURL, titler: titler)
        XCTAssertEqual(again, .titled("Dark mode toggle"))
        XCTAssertEqual(prompts.seen.count, 1)
    }

    func testEmptyLogHasNothingYetAndModelFailureFails() throws {
        let titler = SessionTitler(runner: { _ in nil })
        let empty = claudeDir.appendingPathComponent("empty.jsonl").path
        XCTAssertEqual(LiveSessionTitles.resolve(logPath: empty, agent: .claude, cacheURL: cacheURL, titler: titler), .nothingYet)
        let path = try write(claudeLog, to: claudeDir.appendingPathComponent("s.jsonl"))
        XCTAssertEqual(LiveSessionTitles.resolve(logPath: path, agent: .claude, cacheURL: cacheURL, titler: titler), .failed)
    }

    func testStoredTitleSurvivesSessionRecallRefresh() throws {
        let path = try write(codexLog, to: codexDir.appendingPathComponent("rollout-abc.jsonl"))
        SessionRecallCache.storeGeneratedTitle("Dark mode toggle", forLogPath: path, cacheURL: cacheURL, agent: .codex)
        let records = SessionRecallCache.refresh(
            claudeProjectsRoot: home.appendingPathComponent(".claude/projects"),
            codexSessionsRoot: home.appendingPathComponent(".codex/sessions"),
            cacheURL: cacheURL
        )
        XCTAssertEqual(records.first { $0.logPath == path }?.generatedTitle, "Dark mode toggle")
    }

    func testATitleStoredWhileRefreshScansIsKept() throws {
        let path = try write(codexLog, to: codexDir.appendingPathComponent("rollout-abc.jsonl"))
        let claudeRoot = home.appendingPathComponent(".claude/projects")
        let codexRoot = home.appendingPathComponent(".codex/sessions")
        _ = SessionRecallCache.refresh(claudeProjectsRoot: claudeRoot, codexSessionsRoot: codexRoot, cacheURL: cacheURL)

        // The titler stores its title in the middle of the next scan.
        let cacheURL = self.cacheURL!
        let midScan = HookedFileManager {
            SessionRecallCache.storeGeneratedTitle("Dark mode toggle", forLogPath: path, cacheURL: cacheURL)
        }
        let records = SessionRecallCache.refresh(
            claudeProjectsRoot: claudeRoot, codexSessionsRoot: codexRoot, cacheURL: cacheURL, fileManager: midScan
        )
        XCTAssertTrue(midScan.fired)
        XCTAssertEqual(records.first { $0.logPath == path }?.generatedTitle, "Dark mode toggle")
        XCTAssertEqual(SessionRecallCache.generatedTitle(forLogPath: path, cacheURL: cacheURL), "Dark mode toggle")
    }

    func testLiveTitlesAndSessionRecallShareOneOllamaQueue() {
        let key = DispatchSpecificKey<String>()
        SessionTitler.ollamaQueue.setSpecific(key: key, value: "ollama")
        defer { SessionTitler.ollamaQueue.setSpecific(key: key, value: nil) }
        let ranOn = Calls()
        let queue = LiveSessionTitleQueue(resolver: { _, _ in
            if DispatchQueue.getSpecific(key: key) == "ollama" { _ = ranOn.next() }
            return .titled("T")
        })
        var done = false
        queue.onTitled = { _, _ in done = true }
        queue.request("/a.jsonl", agent: .claude)
        drain(queue) { done }
        XCTAssertEqual(ranOn.total, 1)
    }

    // MARK: - Queue

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var outcome: LiveSessionTitles.Outcome = .titled("T")
        func next() -> LiveSessionTitles.Outcome {
            lock.lock(); defer { lock.unlock() }
            count += 1
            return outcome
        }
        var total: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private func drain(_ queue: LiveSessionTitleQueue, until done: @escaping () -> Bool) {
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
        drain(queue) { !titled.isEmpty }
        XCTAssertEqual(titled, ["/a.jsonl=T"])
        XCTAssertEqual(queue.title(for: "/a.jsonl"), "T")
        queue.request("/a.jsonl", agent: .claude)   // titled: never again
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(calls.total, 1)
    }

    func testQueueAsksAgainOnlyWhenThereWasNothingYet() {
        let calls = Calls()
        calls.outcome = .nothingYet
        let queue = LiveSessionTitleQueue(resolver: { _, _ in calls.next() })
        queue.request("/a.jsonl", agent: .codex)
        drain(queue) { calls.total == 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        calls.outcome = .failed
        queue.request("/a.jsonl", agent: .codex)
        drain(queue) { calls.total == 2 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        queue.request("/a.jsonl", agent: .codex)    // failed: never again
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(calls.total, 2)
        XCTAssertNil(queue.title(for: "/a.jsonl"))
    }

    // MARK: - Agents panel

    func testTabTitlingPane() {
        typealias D = AgentDashboardViewController
        XCTAssertEqual(D.sessionTitle(customTitle: nil, activePaneIndex: 1, paneSessionTitles: ["A", "B"]), "B")
        // The active pane has none: the first titled pane's.
        XCTAssertEqual(D.sessionTitle(customTitle: nil, activePaneIndex: 0, paneSessionTitles: [nil, "B", "C"]), "B")
        XCTAssertNil(D.sessionTitle(customTitle: nil, activePaneIndex: 0, paneSessionTitles: [nil, ""]))
        // A name the person gave the tab wins.
        XCTAssertNil(D.sessionTitle(customTitle: "Mine", activePaneIndex: 0, paneSessionTitles: ["A"]))
        XCTAssertEqual(D.sessionTitle(customTitle: "", activePaneIndex: 0, paneSessionTitles: ["A"]), "A")
    }

    func testRowTitleAndStatusLine() {
        typealias D = AgentDashboardViewController
        XCTAssertEqual(D.rowTitle(tabTitle: "cortland (main)", sessionTitle: "Fix flaky watcher"), "Fix flaky watcher")
        XCTAssertEqual(D.rowTitle(tabTitle: "cortland (main)", sessionTitle: nil), "cortland (main)")

        let moved = D.statusTabTitle(tabTitle: "cortland (main)", sessionTitle: "Fix flaky watcher")
        XCTAssertEqual(moved, "cortland (main)")
        XCTAssertEqual(D.statusText(state: "Working", elapsed: "12s", tabTitle: moved), "Working · 12s  ·  cortland (main)")

        // No session title: the status line is what it always was.
        XCTAssertNil(D.statusTabTitle(tabTitle: "cortland (main)", sessionTitle: nil))
        XCTAssertEqual(D.statusText(state: "Working", elapsed: "12s", tabTitle: nil), "Working · 12s")
        XCTAssertNil(D.statusTabTitle(tabTitle: "", sessionTitle: "Fix flaky watcher"))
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

/// Runs `hook` once, the first time the scan stats a file.
private final class HookedFileManager: FileManager, @unchecked Sendable {
    private let hook: () -> Void
    private(set) var fired = false
    init(hook: @escaping () -> Void) {
        self.hook = hook
        super.init()
    }
    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        if !fired {
            fired = true
            hook()
        }
        return try super.attributesOfItem(atPath: path)
    }
}
