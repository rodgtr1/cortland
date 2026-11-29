import XCTest
import SQLite3
@testable import Cortland

/// Session Recall for agy: conversations under a temp
/// `~/.gemini/antigravity-cli`, with a `conversation_summaries.db` built here
/// the way agy lays it out. The real `~/.gemini` is never touched.
final class AgySessionRecallTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private var agyRoot: URL { home.appendingPathComponent(".gemini/antigravity-cli") }

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent("agy-recall-\(UUID().uuidString)")
        try fm.createDirectory(at: agyRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: home)
    }

    @discardableResult
    private func writeTranscript(_ id: String, _ lines: [String]) throws -> URL {
        let url = AgySessionLog.transcriptURL(root: agyRoot, conversationID: id)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    /// conversation_summaries.db with one row per (id, workspace_uris, title, parent).
    private func writeSummaries(_ rows: [(String, String, String, String)]) throws {
        var db: OpaquePointer?
        let path = agyRoot.appendingPathComponent("conversation_summaries.db").path
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT,
            title TEXT, parent_conversation_id TEXT, updated_at INTEGER)
            """, nil, nil, nil), SQLITE_OK)
        for (id, uris, title, parent) in rows {
            func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
            let sql = "INSERT INTO conversation_summaries VALUES (\(quoted(id)), \(quoted(uris)), \(quoted(title)), "
                + "\(quoted(parent)), 0)"
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
    }

    private let rootLines = [
        #"{"step_index":0,"type":"USER_INPUT","source":"SYSTEM_INJECTED","content":"<rules/>","created_at":"2026-11-20T10:00:00Z"}"#,
        #"{"step_index":1,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\n  Add a   dark mode\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>"}"#,
        #"{"step_index":2,"type":"PLANNER_RESPONSE","content":"I'll add the toggle.","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift build"}},{"name":"view_file","args":{"toolSummary":"Read Theme.swift"}}],"input_tokens":5}"#,
        #"{"step_index":2,"type":"PLANNER_RESPONSE","content":"I'll add the toggle.","tool_calls":[],"input_tokens":6}"#
    ]

    func testSummaryReadsCwdTitleAndParent() throws {
        try writeSummaries([("c1", #"["vscode://x","file:///work/my%20app","file:///other"]"#, "Dark  mode\nwork", "p9")])
        let summary = try XCTUnwrap(AgySessionLog.summary(root: agyRoot, conversationID: "c1"))
        XCTAssertEqual(summary, AgySessionLog.Summary(cwd: "/work/my app", title: "Dark mode work", parent: "p9"))
        XCTAssertNil(AgySessionLog.summary(root: agyRoot, conversationID: "missing"))
    }

    func testSummaryIsNilWithoutTheDatabase() {
        XCTAssertNil(AgySessionLog.summary(root: agyRoot, conversationID: "c1"))
    }

    func testRecordFromTranscriptAndSummaries() throws {
        let url = try writeTranscript("c1", rootLines)
        try writeSummaries([("c1", #"["file:///work/app"]"#, "Dark mode", "")])

        let records = SessionLogScanner.scan(
            claudeProjectsRoot: home.appendingPathComponent(".claude/projects"),
            codexSessionsRoot: home.appendingPathComponent(".codex/sessions"),
            agyRoot: agyRoot
        )
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(record.agent, .agy)
        XCTAssertEqual(record.title, "Add a dark mode")
        XCTAssertEqual(record.aiTitle, "Dark mode")
        XCTAssertEqual(record.cwd, "/work/app")
        XCTAssertEqual(record.repo, "app")
        XCTAssertEqual(record.sessionID, "c1")
        XCTAssertEqual(record.resumeID, "c1")
        XCTAssertTrue(record.isRootThread)
        XCTAssertEqual(record.timestamp, ISO8601DateFormatter().date(from: "2026-11-20T10:00:00Z"))
        XCTAssertEqual(record.logPath, url.path)
        XCTAssertEqual(record.resumeArgv, ["agy", "--conversation", "c1"])
        XCTAssertEqual(record.resumeCommand, "cd /work/app && agy --conversation c1")
    }

    func testANewerSummariesDatabaseRefreshesACachedAgyRecord() throws {
        try writeTranscript("c1", rootLines)
        try writeSummaries([("c1", #"["file:///work/app"]"#, "Dark mode", "")])
        let cacheURL = home.appendingPathComponent("cache.json")
        func refresh() -> SessionRecord? {
            SessionRecallCache.refresh(
                claudeProjectsRoot: home.appendingPathComponent(".claude/projects"),
                codexSessionsRoot: home.appendingPathComponent(".codex/sessions"),
                agyRoot: agyRoot, cacheURL: cacheURL
            ).first
        }
        XCTAssertEqual(refresh()?.aiTitle, "Dark mode")

        // agy retitles the conversation; the transcript doesn't change.
        let dbPath = agyRoot.appendingPathComponent("conversation_summaries.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE conversation_summaries SET title = 'Theme toggle', "
            + "workspace_uris = '[\"file:///work/other\"]'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: dbPath)

        let record = try XCTUnwrap(refresh())
        XCTAssertEqual(record.aiTitle, "Theme toggle")
        XCTAssertEqual(record.cwd, "/work/other")
    }

    func testRowStillListsWithoutTheDatabase() throws {
        try writeTranscript("c1", rootLines)
        let record = try XCTUnwrap(SessionLogScanner.parse(SessionLogScanner.DiscoveredLog(
            url: AgySessionLog.transcriptURL(root: agyRoot, conversationID: "c1"), agent: .agy
        )))
        XCTAssertNil(record.cwd)
        XCTAssertNil(record.aiTitle)
        XCTAssertEqual(record.resumeCommand, "agy --conversation c1")
    }

    func testSubagentFoldsIntoItsParentsRow() throws {
        try writeTranscript("parent", rootLines)
        try writeTranscript("child", [#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"look up x"}"#])
        try writeSummaries([
            ("parent", #"["file:///work/app"]"#, "", ""),
            ("child", #"["file:///work/app"]"#, "", "parent")
        ])
        let records = SessionLogScanner.scan(
            claudeProjectsRoot: home.appendingPathComponent("none"),
            codexSessionsRoot: home.appendingPathComponent("none"),
            agyRoot: agyRoot
        )
        let child = try XCTUnwrap(records.first { $0.resumeID == "child" })
        XCTAssertEqual(child.sessionID, "parent")
        XCTAssertFalse(child.isRootThread)
        let rows = SessionQuery.dedupeSessions(records)
        XCTAssertEqual(rows.map(\.resumeID), ["parent"])
    }

    func testPreviewAndSearchReadEachStepOnceAsItsLatestSighting() throws {
        // Step 2 is rewritten after step 3 appeared: it keeps its place and
        // shows what agy wrote last.
        let url = try writeTranscript("c1", [
            rootLines[1],
            #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"RUNNING","content":"Thinking"}"#,
            #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"Built it."}"#,
            #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","content":"I'll add the toggle.","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift build"}},{"name":"view_file","args":{"toolSummary":"Read Theme.swift"}}]}"#,
        ])
        let turns = SessionTranscript.turns(at: url)
        XCTAssertEqual(turns.map(\.role), [.user, .assistant, .tool, .tool, .assistant])
        XCTAssertEqual(turns.map(\.text), ["Add a   dark mode", "I'll add the toggle.", "run_command swift build",
                                           "view_file Read Theme.swift", "Built it."])

        let lines = SessionBodyText.extractLines(at: url)
        XCTAssertEqual(lines, ["add a dark mode", "i'll add the toggle.", "run_command swift build",
                               "view_file read theme.swift", "built it."])
    }

    func testLiveTitlesKnowTheAgyRoot() throws {
        XCTAssertEqual(LiveSessionTitles.sessionRoot(for: .agy, home: home), agyRoot)
        let url = try writeTranscript("c1", rootLines)
        XCTAssertTrue(LiveSessionTitles.isAgentLog(url.path, agent: .agy, home: home))
        XCTAssertFalse(LiveSessionTitles.isAgentLog(url.path, agent: .claude, home: home))
    }

    func testDefaultRootsScanIncludesAgy() throws {
        try writeTranscript("c1", rootLines)
        let records = SessionLogScanner.scanDefaultRoots(fileManager: HomeFileManager(home: home))
        XCTAssertEqual(records.map(\.agent), [.agy])
        XCTAssertEqual(records.first?.resumeID, "c1")
    }

    func testLaunchLedgerRecordsAgy() {
        XCTAssertEqual(SessionLaunchLedger.agentName(for: ["/opt/bin/agy", "x"]), "agy")
        XCTAssertEqual(SessionLaunchLedger.agentName(for: ["antigravity"]), "agy")
    }
}

/// A file manager whose home is a temp folder, for scans of the default roots.
private final class HomeFileManager: FileManager, @unchecked Sendable {
    private let home: URL
    init(home: URL) {
        self.home = home
        super.init()
    }
    override var homeDirectoryForCurrentUser: URL { home }
}
