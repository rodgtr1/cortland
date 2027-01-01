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

    func testAnOldFormatCacheIsUpgraded() throws {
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
        // new keys, a title a local model made.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as? [String: Any])
        var entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        XCTAssertNotNil(entries[0].removeValue(forKey: "recordVersion"))
        var record = try XCTUnwrap(entries[0]["record"] as? [String: Any])
        XCTAssertNotNil(record.removeValue(forKey: "lastPrompt"))
        XCTAssertNotNil(record.removeValue(forKey: "lastActivity"))
        entries[0]["record"] = record
        entries[0]["generatedTitle"] = "Old title"
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: cacheURL)
        let old = SessionRecallCache.load(from: cacheURL).entries
        XCTAssertEqual(old.count, 1, "an old cache still decodes")
        XCTAssertNil(old.first?.record.lastPrompt)

        let upgraded = try XCTUnwrap(refresh().first)
        XCTAssertEqual(upgraded.lastPrompt, "last ask here")
        XCTAssertEqual(upgraded.lastActivity, date("2026-11-03T10:00:00Z"))
        XCTAssertEqual(upgraded.displayTitle, "first ask")
        // And the next refresh reuses the upgraded entry, fields and all.
        XCTAssertEqual(refresh().first, upgraded)
    }

    func testLedgerBackfillKeepsTheNewFields() {
        let start = Date(timeIntervalSince1970: 1_000)
        let blank = record("r1", start: start, lastPrompt: "the last ask", lastActivity: Date(timeIntervalSince1970: 90_000))
        let filled = SessionLaunchLedger.backfillCWDs([blank], using: [
            SessionLaunchLedgerEntry(agent: "claude", cwd: "/w/app", branch: nil, timestamp: start)
        ])[0]
        XCTAssertEqual(filled.cwd, "/w/app")
        XCTAssertEqual(filled.timestamp, start)
        XCTAssertEqual(filled.lastPrompt, "the last ask")
        XCTAssertEqual(filled.lastActivity, Date(timeIntervalSince1970: 90_000))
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
        // The agent's own title hides the first prompt, so it's worth showing.
        let titled = record("a", start: nil, aiTitle: "Its own", lastPrompt: "title")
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
    func testFramesFitTheScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 900)
        let panel = SessionsPanel.frame(size: NSSize(width: 1160, height: 640), over: NSRect(x: 0, y: 0, width: 600, height: 400), in: screen)
        XCTAssertEqual(panel.size, NSSize(width: 1160, height: 640))
        XCTAssertTrue(screen.contains(panel))
        let small = NSRect(x: 0, y: 0, width: 800, height: 500)
        XCTAssertTrue(small.contains(SessionsPanel.frame(size: NSSize(width: 1160, height: 640), over: screen, in: small)))
        // No room beside the panel: the transcript leaves the list in view.
        let centered = NSRect(x: 176, y: 130, width: 1160, height: 640)
        let transcript = SessionPreviewPanel.frame(beside: centered, in: screen)
        XCTAssertEqual(transcript.maxX, centered.maxX)
        XCTAssertEqual(transcript.width, 700)
    }

    func testTailHasTheLastExchangesOfEachAgent() throws {
        func tail(_ agent: SessionAgent, _ lines: [String], exchanges: Int = 4) throws -> [String] {
            SessionTranscript.tail(at: try write("tail.jsonl", lines), agent: agent, exchanges: exchanges, maxChars: 20)
                .map { ($0.role == .user ? "> " : "") + $0.text }
        }
        func user(_ text: String) -> String { #"{"type":"user","message":{"role":"user","content":"\#(text)"}}"# }
        func says(_ text: String, _ extra: String = "") -> String {
            #"{"type":"assistant",\#(extra)"message":{"role":"assistant","content":[{"type":"text","text":"\#(text)"},{"type":"tool_use","input":{"command":"ls"}}]}}"#
        }
        let result = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"output"}]}}"#
        // The last reply to each, without tools, subagents or wrappers.
        XCTAssertEqual(try tail(.claude, [
            user("one"), says("thinking"), result, says("done one"), says("sub", #""isSidechain":true,"#),
            user("<system>x"), user(#"two\nlines"#), says(String(repeating: "x", count: 30)),
        ]), ["> one", "done one", "> two\nlines", String(repeating: "x", count: 20) + "…"])
        XCTAssertEqual(try tail(.claude, [user("one"), says("a"), user("two"), says("b")], exchanges: 1), ["> two", "b"])

        XCTAssertEqual(try tail(.codex, [
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"hi"}]}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"hi"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"hello"}}"#,
        ]), ["> hi", "hello"])
        XCTAssertEqual(try tail(.agy, [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>hi</USER_REQUEST>"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"RUNNING","content":"hel"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"hello"}"#,
        ]), ["> hi", "hello"])
        XCTAssertEqual(try tail(.pi, [
            #"{"type":"message","message":{"role":"user","content":"hi"}}"#,
            #"{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"hello"}]}}"#,
        ]), ["> hi", "hello"])
        XCTAssertEqual(SessionTranscript.tail(at: base.appendingPathComponent("missing"), agent: .claude).count, 0)
    }

    @MainActor
    func testThePreviewBesideTheListFollowsTheSelection() throws {
        func session(_ name: String) throws -> SessionRecord {
            let ask = #"{"type":"user","timestamp":"2026-11-03T10:00:00Z","message":{"role":"user","content":"ask \#(name)"}}"#
            return record(name, start: nil, logPath: try write("claude/p/\(name).jsonl", [ask]).path)
        }
        let panel = SessionsPanel()
        defer { panel.close() }
        panel.setSessions([try session("one"), try session("two")])
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        let content = try XCTUnwrap(panel.contentView)
        let tail = try XCTUnwrap(find(SessionTailView.self, in: content))
        let text = try XCTUnwrap(find(NSTextView.self, in: tail))
        func wait(for words: String) {
            let deadline = Date().addingTimeInterval(5)
            while !text.string.contains(words), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertTrue(text.string.contains(words), text.string)
        }
        XCTAssertFalse(tail.isHidden)
        wait(for: "ask one")
        panel.moveSelection(by: 1)
        wait(for: "ask two")
        // The list and the preview share the width, and neither spills.
        XCTAssertEqual(tail.frame.width, content.frame.width * 0.44, accuracy: 1)
        XCTAssertLessThanOrEqual(panel.scrollView.frame.maxX, tail.frame.minX)
        XCTAssertLessThanOrEqual(panel.tableView.frame.width, panel.scrollView.contentSize.width + 1)

        panel.setContentSize(NSSize(width: 700, height: 500))
        XCTAssertTrue(tail.isHidden)
        XCTAssertEqual(panel.scrollView.frame.maxX, content.frame.width - 20, accuracy: 1)
        panel.setContentSize(NSSize(width: 1000, height: 500))
        XCTAssertFalse(tail.isHidden)
    }

    /// What `panel`'s row says: its title first, its subtitle or match last.
    @MainActor
    private func rowLabels(_ panel: SessionsPanel, _ row: Int) -> [String] {
        guard row >= 0, row < panel.itemCount, let cell = panel.cellView(forRow: row) else { return [] }
        let stack = cell.subviews.compactMap { $0 as? NSStackView }.first
        return stack?.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? []
    }

    @MainActor
    private func selectedTitle(_ panel: SessionsPanel) -> String? { rowLabels(panel, panel.tableView.selectedRow).first }

    @MainActor
    func testRecallKeepsTheSelectionAsRowsArrive() throws {
        func session(_ n: Int) -> SessionRecord {
            record("s\(n)", start: Date(timeIntervalSince1970: TimeInterval(n)), title: "work \(n)")
        }
        let panel = SessionsPanel()
        defer { panel.close() }
        let sessions = (1...40).map(session)
        panel.setSessions(sessions)
        XCTAssertEqual(panel.tableView.selectedRow, 0)
        XCTAssertEqual(selectedTitle(panel), "work 40")

        // The same rows again, twice: nothing moves.
        for _ in 0..<30 { panel.moveSelection(by: 1) }
        let chosen = try XCTUnwrap(selectedTitle(panel))
        XCTAssertEqual(chosen, "work 10")
        let scrolled = panel.scrollView.contentView.bounds.origin.y
        XCTAssertGreaterThan(scrolled, 100)
        for _ in 0..<2 {
            panel.setSessions(sessions)
            XCTAssertEqual(panel.tableView.selectedRow, 30)
            XCTAssertEqual(panel.scrollView.contentView.bounds.origin.y, scrolled, accuracy: 1)
        }

        // A newer session pushes it down, and it's followed, in view.
        panel.setSessions(sessions + [session(41)])
        XCTAssertEqual(panel.tableView.selectedRow, 31)
        XCTAssertEqual(selectedTitle(panel), chosen)
        XCTAssertTrue(panel.tableView.visibleRect.contains(panel.tableView.rect(ofRow: 31)))

        // Scrolled away from the selection, the list stays where it is.
        panel.tableView.scrollRowToVisible(0)
        let top = panel.scrollView.contentView.bounds.origin.y
        panel.setSessions(sessions)
        XCTAssertEqual(selectedTitle(panel), chosen)
        XCTAssertEqual(panel.scrollView.contentView.bounds.origin.y, top, accuracy: 1)

        // Another search starts at its top.
        panel.moveSelection(by: 1)
        panel.queryChanged("work")
        XCTAssertEqual(panel.tableView.selectedRow, 0)
        XCTAssertTrue(panel.tableView.visibleRect.intersects(panel.tableView.rect(ofRow: 0)))

        // A session that's gone leaves the first row selected.
        panel.moveSelection(by: 1)
        panel.setSessions([session(1), session(2), session(3)])
        XCTAssertEqual(selectedTitle(panel), "work 3")
    }

    @MainActor
    func testRecallKeepsTheSelectionWhenTheDeepIndexFinishes() throws {
        // The phrase is in the replies, so only a deep search finds it.
        func session(_ n: Int) throws -> SessionRecord {
            let lines = [#"{"type":"user","message":{"role":"user","content":"work \#(n)"}}"#,
                         #"{"type":"assistant","message":{"role":"assistant","content":"the needle is here"}}"#]
            return record("d\(n)", start: Date(timeIntervalSince1970: TimeInterval(n)), title: "work \(n)",
                          logPath: try write("claude/p/d\(n).jsonl", lines).path)
        }
        func find<T: NSView>(_ type: T.Type, in view: NSView, where matches: @escaping (T) -> Bool) -> T? {
            if let found = view as? T, matches(found) { return found }
            return view.subviews.lazy.compactMap { find(type, in: $0, where: matches) }.first
        }
        let panel = SessionsPanel()
        defer { panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        let deep = try XCTUnwrap(find(NSButton.self, in: content) { $0.title == "Deep" })
        func loading() -> Bool { find(NSTextField.self, in: content) { $0.stringValue == "loading deep search…" } != nil }
        func wait(until done: () -> Bool, line: UInt = #line) {
            let deadline = Date().addingTimeInterval(10)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertTrue(done(), line: line)
        }
        let sessions = try (1...5).map(session)
        panel.setSessions(sessions)

        // No search yet: the person moves while the index is built.
        deep.performClick(nil)
        XCTAssertTrue(loading())
        panel.moveSelection(by: 1)
        panel.moveSelection(by: 1)
        XCTAssertEqual(selectedTitle(panel), "work 3")
        wait(until: { !loading() })
        XCTAssertEqual(selectedTitle(panel), "work 3")

        // A search starts at its top.
        panel.queryChanged("needle")
        wait(until: { self.rowLabels(panel, 0).last?.contains("needle") == true })
        XCTAssertEqual(panel.itemCount, 5)
        XCTAssertEqual(panel.tableView.selectedRow, 0)

        // The scan finishes: the rows go until the index is built again, and
        // the search's results come back with the same session selected.
        panel.moveSelection(by: 1)
        XCTAssertEqual(selectedTitle(panel), "work 4")
        panel.setSessions(sessions + [try session(6)])
        XCTAssertEqual(panel.itemCount, 0)
        wait(until: { panel.itemCount == 6 })
        XCTAssertEqual(panel.tableView.selectedRow, 2)
        XCTAssertEqual(selectedTitle(panel), "work 4")

        panel.queryChanged("needle is")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(panel.tableView.selectedRow, 0)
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
        aiTitle: String? = nil,
        lastPrompt: String? = nil,
        lastActivity: Date? = nil,
        logPath: String? = nil
    ) -> SessionRecord {
        SessionRecord(
            agent: .claude, cwd: nil, repo: nil, sessionID: id, resumeID: id, timestamp: start,
            title: title, aiTitle: aiTitle, resumeCommand: "claude --resume \(id)",
            logPath: logPath ?? "/tmp/\(id).jsonl", lastPrompt: lastPrompt, lastActivity: lastActivity
        )
    }
}
