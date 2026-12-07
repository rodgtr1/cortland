import AppKit
import XCTest
@testable import Cortland

/// The last thing the person asked in a session: read from the end of each
/// agent's log, cached, searched, sorted by, and shown on its Session Recall row.
/// Every log and cache here lives in a temp folder.
final class SessionLastPromptTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var cacheURL: URL { base.appendingPathComponent("cache.json") }

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("SessionLastPrompt-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: base)
    }

    private func write(_ path: String, _ lines: [String]) throws -> URL {
        let url = base.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    private func claude(_ lines: [String]) throws -> SessionRecord {
        try XCTUnwrap(SessionLogScanner.parseClaudeSession(at: write("claude/p/s1.jsonl", lines)))
    }

    private func date(_ iso: String) -> Date? { ISO8601DateFormatter().date(from: iso) }

    private let first = #"{"type":"user","cwd":"/w/app","timestamp":"2026-11-01T10:00:00Z","message":{"role":"user","content":"first ask"}}"#
    private let last = #"{"type":"user","timestamp":"2026-11-03T10:00:00Z","message":{"role":"user","content":[{"type":"text","text":"last   ask\nhere"}]}}"#

    // MARK: - Each agent

    func testClaude() throws {
        let record = try claude([first, last, #"{"type":"assistant","message":{"role":"assistant","content":"ok"}}"#])
        XCTAssertEqual(record.title, "first ask")
        XCTAssertEqual(record.lastPrompt, "last ask here")
        XCTAssertEqual(record.timestamp, date("2026-11-01T10:00:00Z"))
        XCTAssertEqual(record.lastActivity, date("2026-11-03T10:00:00Z"))
    }

    func testCodexReadsBothChannels() throws {
        let meta = #"{"type":"session_meta","timestamp":"2026-11-01T10:00:00Z","payload":{"cwd":"/w","id":"r1","session_id":"r1","timestamp":"2026-11-01T10:00:00Z"}}"#
        let message = #"{"type":"response_item","timestamp":"2026-11-02T10:00:00Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"as a message"}]}}"#
        let event = #"{"type":"event_msg","timestamp":"2026-11-03T10:00:00Z","payload":{"type":"user_message","message":"as an event"}}"#
        let injected = ##"{"type":"response_item","timestamp":"2026-11-04T10:00:00Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /w"}]}}"##
        func parse(_ lines: [String]) throws -> SessionRecord {
            try XCTUnwrap(SessionLogScanner.parseCodexRollout(at: write("codex/rollout-1.jsonl", lines)))
        }
        XCTAssertEqual(try parse([meta, event, message]).lastPrompt, "as a message")
        let record = try parse([meta, message, event, injected])
        XCTAssertEqual(record.lastPrompt, "as an event")
        XCTAssertEqual(record.lastActivity, date("2026-11-03T10:00:00Z"))
    }

    func testAgyUnwrapsTypedInputOnly() throws {
        let url = AgySessionLog.transcriptURL(root: base.appendingPathComponent("agy"), conversationID: "c1")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lines = [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\none\n</USER_REQUEST>","created_at":"2026-11-01T10:00:00Z"}"#,
            #"{"step_index":1,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\ntwo\n</USER_REQUEST><META>x</META>","created_at":"2026-11-02T10:00:00Z"}"#,
            #"{"step_index":2,"type":"USER_INPUT","source":"SYSTEM_INJECTED","content":"rules","created_at":"2026-11-03T10:00:00Z"}"#,
        ]
        try Data(lines.joined(separator: "\n").utf8).write(to: url)
        let record = try XCTUnwrap(SessionLogScanner.parseAgyTranscript(at: url))
        XCTAssertEqual(record.lastPrompt, "two")
        XCTAssertEqual(record.lastActivity, date("2026-11-02T10:00:00Z"))
    }

    func testPi() throws {
        let url = try write("pi/p/t_1.jsonl", [
            #"{"type":"session","id":"1","timestamp":"2026-11-01T10:00:00Z","cwd":"/w"}"#,
            #"{"type":"message","timestamp":"2026-11-01T10:00:00Z","message":{"role":"user","content":"one"}}"#,
            #"{"type":"message","timestamp":"2026-11-02T10:00:00Z","message":{"role":"user","content":[{"type":"text","text":"two"}]}}"#,
            #"{"type":"message","timestamp":"2026-11-03T10:00:00Z","message":{"role":"toolResult","content":[{"type":"text","text":"user output"}]}}"#,
        ])
        let record = try XCTUnwrap(SessionLogScanner.parsePiSession(at: url))
        XCTAssertEqual(record.lastPrompt, "two")
        XCTAssertEqual(record.lastActivity, date("2026-11-02T10:00:00Z"))
    }

    // MARK: - What isn't the person

    func testRecordsThatAreNotThePersonAreSkipped() throws {
        let noise = [
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"out"},{"type":"text","text":"beside a result"}]}}"#,
            #"{"type":"user","isMeta":true,"message":{"role":"user","content":"Base directory for this skill"}}"#,
            #"{"type":"user","isSidechain":true,"message":{"role":"user","content":"subagent prompt"}}"#,
            #"{"type":"user","origin":{"kind":"peer"},"message":{"role":"user","content":"from another session"}}"#,
            #"{"type":"user","message":{"role":"user","content":"<task-notification>done</task-notification>"}}"#,
            #"{"type":"user","message":{"role":"user","content":"This session is being continued from a previous one"}}"#,
            #"{"type":"user","message":{"role":"user","content":"[Request interrupted by user]"}}"#,
            #"{"type":"attachment","attachment":{"type":"queued_command","commandMode":"task-notification","prompt":"user task"}}"#,
            #"{"type":"attachment","attachment":{"type":"queued_command","commandMode":"prompt","isMeta":true,"prompt":"user hand-back"}}"#,
        ]
        for line in noise {
            XCTAssertEqual(try claude([first, last, line]).lastPrompt, "last ask here", line)
        }
    }

    func testAPromptTypedWhileClaudeWorksCounts() throws {
        let queued = #"{"type":"attachment","timestamp":"2026-11-04T10:00:00Z","attachment":{"type":"queued_command","commandMode":"prompt","origin":{"kind":"human"},"prompt":"also this"}}"#
        let record = try claude([first, last, queued])
        XCTAssertEqual(record.lastPrompt, "also this")
        XCTAssertEqual(record.lastActivity, date("2026-11-04T10:00:00Z"))
    }

    func testAPromptThatOpensWithPastedTextCounts() throws {
        let pasted = #"{"type":"user","message":{"role":"user","content":"<pasted_content id=\"a1\">an error</pasted_content> fix it"}}"#
        XCTAssertEqual(try claude([first, pasted]).lastPrompt, "an error fix it")
    }

    // MARK: - Long logs

    func testALogLongerThanTheLineCapYieldsItsLastPrompt() throws {
        let filler = #"{"type":"assistant","message":{"role":"assistant","content":"\#(String(repeating: "user ", count: 60))"}}"#
        let record = try claude([first] + Array(repeating: filler, count: 2500) + [last]
            + Array(repeating: filler, count: 2500))
        XCTAssertEqual(record.title, "first ask")
        XCTAssertEqual(record.lastPrompt, "last ask here")
    }

    func testALineSpanningSeveralChunksIsReadWhole() throws {
        let long = String(repeating: "é", count: 400_000)
        let big = #"{"type":"user","message":{"role":"user","content":"big \#(long)"}}"#
        let record = try claude([first, big])
        XCTAssertEqual(record.lastPrompt?.count, 300)
        XCTAssertTrue(record.lastPrompt?.hasPrefix("big é") == true)
    }

    func testAPromptBeyondTheTailBoundFallsBackToTheLogsMTime() throws {
        let filler = #"{"type":"assistant","x":"\#(String(repeating: "a", count: 1 << 20))"}"#
        let count = SessionLogScanner.maxTailBytes / (1 << 20) + 1
        let url = try write("claude/p/s2.jsonl", [first] + Array(repeating: filler, count: count))
        let modified = Date(timeIntervalSince1970: 1_790_000_000)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        let record = try XCTUnwrap(SessionLogScanner.parseClaudeSession(at: url))
        XCTAssertNil(record.lastPrompt)
        XCTAssertEqual(record.lastActivity, modified)
        XCTAssertEqual(record.timestamp, date("2026-11-01T10:00:00Z"))
    }

    // MARK: - Cache and ledger

    func testAnOldFormatCacheIsUpgradedAndKeepsItsGeneratedTitle() throws {
        _ = try write("claude/p/s1.jsonl", [first, last])
        func refresh() -> [SessionRecord] {
            SessionRecallCache.refresh(
                claudeProjectsRoot: base.appendingPathComponent("claude"),
                codexSessionsRoot: base.appendingPathComponent("none"),
                cacheURL: cacheURL
            )
        }
        _ = refresh()

        // Rewrite the cache as the released app left it: same mtime, none of the
        // new keys, a title of its own.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as? [String: Any])
        var entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        XCTAssertNotNil(entries[0].removeValue(forKey: "recordVersion"))
        var record = try XCTUnwrap(entries[0]["record"] as? [String: Any])
        XCTAssertNotNil(record.removeValue(forKey: "lastPrompt"))
        XCTAssertNotNil(record.removeValue(forKey: "lastActivity"))
        entries[0]["record"] = record
        entries[0]["generatedTitle"] = "Kept title"
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: cacheURL)
        let old = SessionRecallCache.load(from: cacheURL).entries
        XCTAssertEqual(old.count, 1, "an old cache still decodes")
        XCTAssertNil(old.first?.record.lastPrompt)

        let upgraded = try XCTUnwrap(refresh().first)
        XCTAssertEqual(upgraded.lastPrompt, "last ask here")
        XCTAssertEqual(upgraded.lastActivity, date("2026-11-03T10:00:00Z"))
        XCTAssertEqual(upgraded.generatedTitle, "Kept title")
        // And the next refresh reuses the upgraded entry, fields and all.
        XCTAssertEqual(refresh().first, upgraded)
    }

    func testLedgerBackfillKeepsTheNewFields() {
        let start = Date(timeIntervalSince1970: 1_000)
        var blank = record("r1", start: start, lastPrompt: "the last ask", lastActivity: Date(timeIntervalSince1970: 90_000))
        blank.generatedTitle = "Generated"
        let filled = SessionLaunchLedger.backfillCWDs([blank], using: [
            SessionLaunchLedgerEntry(agent: "claude", cwd: "/w/app", branch: nil, timestamp: start)
        ])[0]
        XCTAssertEqual(filled.cwd, "/w/app")
        XCTAssertEqual(filled.timestamp, start)
        XCTAssertEqual(filled.lastPrompt, "the last ask")
        XCTAssertEqual(filled.lastActivity, Date(timeIntervalSince1970: 90_000))
        XCTAssertEqual(filled.generatedTitle, "Generated")
    }

    // MARK: - Query

    func testSortsByLastActivityFallingBackToTheStart() {
        func at(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: t) }
        let records = [
            record("started-late", start: at(300)),
            record("no-dates", start: nil),
            record("used-last", start: at(100), lastActivity: at(400)),
            record("idle", start: at(150), lastActivity: at(200)),
        ]
        XCTAssertEqual(SessionQuery.run(records).map(\.resumeID), ["used-last", "started-late", "idle", "no-dates"])
    }

    func testSearchMatchesTheLastPrompt() {
        let records = [record("a", start: nil, lastPrompt: "Rename the Widget"), record("b", start: nil)]
        XCTAssertEqual(SessionQuery.run(records, search: "widget").map(\.resumeID), ["a"])
    }

    // MARK: - Row

    func testLastAskedIsOmittedWhenTheRowAlreadyShowsIt() {
        let long = String(repeating: "x", count: 150)
        XCTAssertNil(record("a", start: nil).lastAsked)
        XCTAssertNil(record("a", start: nil, lastPrompt: "title").lastAsked)
        XCTAssertNil(record("a", start: nil, title: String(long.prefix(100)), lastPrompt: long).lastAsked)
        XCTAssertEqual(record("a", start: nil, lastPrompt: "other").lastAsked, "other")
        // A generated title hides the first prompt, so it's worth showing.
        var titled = record("a", start: nil, lastPrompt: "title")
        titled.generatedTitle = "Generated"
        XCTAssertEqual(titled.lastAsked, "title")
    }

    @MainActor
    func testRowShowsTheLastAskedLineInsideItsBounds() {
        func labels(_ record: SessionRecord, height: CGFloat, snippet: String? = nil) -> [NSTextField] {
            let cell = SessionRowCellView(frame: NSRect(x: 0, y: 0, width: 500, height: height))
            cell.configure(with: record, snippet: snippet)
            // Hosted like a table's cell, so its frame is fixed.
            let host = NSView(frame: cell.frame)
            host.addSubview(cell)
            host.layoutSubtreeIfNeeded()
            let stack = cell.subviews.compactMap { $0 as? NSStackView }[0]
            for label in stack.arrangedSubviews where !label.isHidden {
                let frame = label.convert(label.bounds, to: cell)
                XCTAssertTrue(cell.bounds.contains(frame), "\(frame) is outside the row")
                XCTAssertGreaterThan(frame.height, 10)
            }
            return stack.arrangedSubviews.filter { !$0.isHidden }.compactMap { $0 as? NSTextField }
        }
        let long = String(repeating: "asked again ", count: 25)
        XCTAssertEqual(labels(record("a", start: nil), height: 46).map(\.stringValue), ["title", "claude"])
        XCTAssertEqual(labels(record("a", start: nil, lastPrompt: long), height: 62).map(\.stringValue),
                       ["title", long, "claude"])
        XCTAssertEqual(labels(record("a", start: nil, lastPrompt: long), height: 62, snippet: "hit").map(\.stringValue),
                       ["title", long, "hit"])
    }

    // MARK: - Preview

    @MainActor
    func testPreviewFrameSitsBesideThePanelOnScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 900)
        let centered = NSRect(x: 446, y: 400, width: 620, height: 420)
        let frame = SessionPreviewPanel.frame(beside: centered, in: screen)
        XCTAssertFalse(frame.intersects(centered))
        XCTAssertTrue(screen.contains(frame))
        let onRight = NSRect(x: 880, y: 100, width: 620, height: 420)
        let left = SessionPreviewPanel.frame(beside: onRight, in: screen)
        XCTAssertEqual(left.maxX, 872)
        XCTAssertEqual(left.width, 700)
        XCTAssertTrue(screen.contains(left))
    }

    @MainActor
    func testPreviewOpensAtTheEnd() throws {
        let line = #"{"type":"user","message":{"role":"user","content":"a prompt that takes up a line or two of the preview panel"}}"#
        let url = try write("claude/p/long.jsonl", Array(repeating: line, count: 800))
        let panel = SessionPreviewPanel()
        defer { panel.close() }
        panel.load(record("long", start: nil, logPath: url.path))
        func scrollView(in view: NSView) -> NSScrollView? {
            view as? NSScrollView ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(panel.contentView.flatMap { scrollView(in: $0) })
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        let deadline = Date().addingTimeInterval(5)
        while text.string.count < 1000, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertGreaterThan(text.string.count, 1000)
        XCTAssertGreaterThan(text.frame.height, scroll.contentSize.height * 2)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, text.frame.height, accuracy: 20)
    }

    private func record(
        _ id: String,
        start: Date?,
        title: String = "title",
        lastPrompt: String? = nil,
        lastActivity: Date? = nil,
        logPath: String? = nil
    ) -> SessionRecord {
        SessionRecord(
            agent: .claude, cwd: nil, repo: nil, sessionID: id, resumeID: id, timestamp: start,
            title: title, aiTitle: nil, resumeCommand: "claude --resume \(id)",
            logPath: logPath ?? "/tmp/\(id).jsonl", lastPrompt: lastPrompt, lastActivity: lastActivity
        )
    }
}
