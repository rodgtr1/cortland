import XCTest
@testable import Cortland

/// Covers the Session Recall polish pass: Codex rollout dedupe
/// (`SessionQuery.dedupeSessions` + the `isRootThread` flag), the title a row
/// shows, and caches from earlier versions.
final class SessionRecallPolishTests: XCTestCase {
    private let fm = FileManager.default

    // MARK: - Record helper

    private func record(
        agent: SessionAgent,
        sessionID: String,
        resumeID: String? = nil,
        title: String = "t",
        timestamp: Date? = nil,
        isRootThread: Bool = true,
        logPath: String? = nil
    ) -> SessionRecord {
        SessionRecord(
            agent: agent,
            cwd: "/Users/travis/Repos/x",
            repo: "x",
            sessionID: sessionID,
            resumeID: resumeID ?? sessionID,
            timestamp: timestamp,
            title: title,
            aiTitle: nil,
            resumeCommand: "cmd",
            logPath: logPath ?? "/tmp/\(resumeID ?? sessionID).jsonl",
            isRootThread: isRootThread
        )
    }

    // MARK: - Part 1: dedupe

    func testCodexRootAndSubagentCollapseToRootRegardlessOfOrder() {
        let root = record(agent: .codex, sessionID: "S1", resumeID: "root", isRootThread: true,
                          logPath: "/tmp/root.jsonl")
        let sub = record(agent: .codex, sessionID: "S1", resumeID: "sub", isRootThread: false,
                         logPath: "/tmp/sub.jsonl")

        for input in [[root, sub], [sub, root]] {
            let deduped = SessionQuery.dedupeSessions(input)
            XCTAssertEqual(deduped.count, 1, "one row per logical session")
            XCTAssertEqual(deduped.first?.resumeID, "root", "the root thread wins")
        }
    }

    func testCodexWithoutRootKeepsNewest() {
        let older = record(agent: .codex, sessionID: "S1", resumeID: "old",
                           timestamp: Date(timeIntervalSince1970: 1_000), isRootThread: false,
                           logPath: "/tmp/old.jsonl")
        let newer = record(agent: .codex, sessionID: "S1", resumeID: "new",
                           timestamp: Date(timeIntervalSince1970: 2_000), isRootThread: false,
                           logPath: "/tmp/new.jsonl")

        for input in [[older, newer], [newer, older]] {
            let deduped = SessionQuery.dedupeSessions(input)
            XCTAssertEqual(deduped.count, 1)
            XCTAssertEqual(deduped.first?.resumeID, "new", "newest wins when no root is present")
        }
    }

    func testClaudeRecordsNeverCollapse() {
        // Even with an (impossible) shared sessionID, distinct Claude logs each
        // survive; in practice their sessionIDs are unique filename stems.
        let a = record(agent: .claude, sessionID: "c-a", logPath: "/tmp/a.jsonl")
        let b = record(agent: .claude, sessionID: "c-b", logPath: "/tmp/b.jsonl")
        let deduped = SessionQuery.dedupeSessions([a, b])
        XCTAssertEqual(Set(deduped.map(\.sessionID)), ["c-a", "c-b"])
    }

    func testDedupeMixedAgentsAndDistinctSessionsPassThrough() {
        let claude = record(agent: .claude, sessionID: "c1", logPath: "/tmp/c1.jsonl")
        let codexRoot = record(agent: .codex, sessionID: "S1", resumeID: "root", isRootThread: true,
                               logPath: "/tmp/root.jsonl")
        let codexSub = record(agent: .codex, sessionID: "S1", resumeID: "sub", isRootThread: false,
                              logPath: "/tmp/sub.jsonl")
        let codexOther = record(agent: .codex, sessionID: "S2", resumeID: "o", isRootThread: true,
                                logPath: "/tmp/o.jsonl")

        let deduped = SessionQuery.dedupeSessions([claude, codexSub, codexRoot, codexOther])
        XCTAssertEqual(deduped.count, 3)
        XCTAssertTrue(deduped.contains { $0.resumeID == "c1" })
        XCTAssertTrue(deduped.contains { $0.resumeID == "root" })
        XCTAssertTrue(deduped.contains { $0.resumeID == "o" })
        XCTAssertFalse(deduped.contains { $0.resumeID == "sub" })
    }

    // MARK: - Part 1: backward-compatible decoding

    func testRecordDecodesWithoutIsRootThreadField() throws {
        // JSON predating isRootThread must still decode, with the flag
        // defaulting to true.
        let json = """
        {
          "agent": "codex",
          "sessionID": "S1",
          "resumeID": "S1",
          "title": "old record",
          "resumeCommand": "codex resume S1",
          "logPath": "/tmp/S1.jsonl"
        }
        """
        let decoded = try JSONDecoder().decode(SessionRecord.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.isRootThread)
        XCTAssertEqual(decoded.title, "old record")
    }

    // MARK: - Part 2: titles and old caches

    /// Logs under a temporary home, and the Session Recall scan of them.
    private func withLogs(_ logs: [String: [String]], _ body: (_ base: URL, _ cache: URL, _ refresh: () -> [SessionRecord]) throws -> Void) throws {
        let base = fm.temporaryDirectory.appendingPathComponent("SRPolish-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        for (path, lines) in logs {
            let url = base.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        let cacheURL = base.appendingPathComponent("cache/session-recall-cache.json")
        try body(base, cacheURL) {
            SessionRecallCache.refresh(
                claudeProjectsRoot: base.appendingPathComponent("claude"),
                codexSessionsRoot: base.appendingPathComponent("codex"),
                cacheURL: cacheURL,
                fileManager: fm
            )
        }
    }

    private let codexLog = [
        #"{"type":"session_meta","payload":{"cwd":"/r/beta","session_id":"s1","id":"s1","thread_source":"user","timestamp":"2026-07-05T12:00:00.000Z"}}"#,
        #"{"type":"event_msg","payload":{"type":"user_message","message":"Fix the beta bug"}}"#,
    ]

    @MainActor
    private func shownTitle(_ record: SessionRecord) throws -> String {
        let cell = SessionRowCellView()
        cell.configure(with: record)
        let stack = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSStackView }.first)
        return try XCTUnwrap(stack.arrangedSubviews.first as? NSTextField).stringValue
    }

    @MainActor
    func testSessionRecallShowsTheAgentsTitleElseTheFirstPrompt() throws {
        let ask = #"{"type":"user","message":{"role":"user","content":"continue"}}"#
        try withLogs([
            "claude/p/titled.jsonl": [ask, #"{"type":"ai-title","aiTitle":"Fix the login redirect"}"#],
            "claude/p/plain.jsonl": [ask],
            "codex/rollout-s1.jsonl": codexLog,
        ]) { _, _, refresh in
            let shown = try Dictionary(uniqueKeysWithValues: refresh().map { ($0.sessionID, try shownTitle($0)) })
            XCTAssertEqual(shown, ["titled": "Fix the login redirect", "plain": "continue", "s1": "Fix the beta bug"])
        }
    }

    /// Caches from earlier versions hold titles a local model made.
    @MainActor
    func testCachedGeneratedTitlesAreIgnored() throws {
        try withLogs(["codex/rollout-s1.jsonl": codexLog]) { _, cacheURL, refresh in
            XCTAssertEqual(refresh().count, 1)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as? [String: Any])
            var entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
            var record = try XCTUnwrap(entries[0]["record"] as? [String: Any])
            record["generatedTitle"] = "Old Model Title"
            record["cwd"] = "/kept/from/the/cache"   // shows the entry is used, not read again
            entries[0]["record"] = record
            entries[0]["generatedTitle"] = "Old Model Title"
            json["entries"] = entries
            try JSONSerialization.data(withJSONObject: json).write(to: cacheURL)

            let kept = try XCTUnwrap(refresh().first)
            XCTAssertEqual(try shownTitle(kept), "Fix the beta bug")
            XCTAssertEqual(kept.cwd, "/kept/from/the/cache")
            let saved = try String(contentsOf: cacheURL, encoding: .utf8)
            XCTAssertTrue(saved.contains("Fix the beta bug"))
            XCTAssertFalse(saved.contains("Old Model Title"))
            XCTAssertFalse(saved.contains("generatedTitle"))
        }
    }

    func testCacheEntryDecodesWithoutNewerFields() throws {
        // An Entry serialized before isRootThread existed must still decode.
        let json = """
        {
          "entries": [
            {
              "path": "/tmp/S1.jsonl",
              "mtime": 0,
              "record": {
                "agent": "codex", "sessionID": "S1", "resumeID": "S1",
                "title": "old", "resumeCommand": "codex resume S1",
                "logPath": "/tmp/S1.jsonl"
              }
            }
          ]
        }
        """
        let snapshot = try JSONDecoder().decode(SessionRecallCache.Snapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.entries.count, 1)
        XCTAssertTrue(snapshot.entries.first?.record.isRootThread ?? false)
    }
}
