import XCTest
@testable import Cortland

/// The status label is the only thing that tells the user whether they are
/// looking at every match or a slice of one. It used to report a precise count
/// for runs the 1000-result cap or the 8s timeout had cut short, so a truncated
/// search read exactly like a complete one.
@MainActor
final class SearchSummaryTests: XCTestCase {
    private func summary(_ files: Int, _ matches: Int, _ outcome: SearchOutcome) -> String {
        SearchPanelViewController.resultSummary(fileCount: files, matchCount: matches, outcome: outcome)
    }

    func testCompleteSearchReportsItsCounts() {
        XCTAssertEqual(summary(3, 12, .complete), "3 files, 12 matches")
        XCTAssertEqual(summary(1, 1, .complete), "1 file, 1 match")
        XCTAssertEqual(summary(0, 0, .complete), "No results")
    }

    func testCappedSearchSaysTheLimitWasHit() {
        let capped = summary(40, SearchPanelViewController.maxResults, .cappedAtLimit)
        XCTAssertEqual(capped, "40 files, first 1000 matches (limit reached)")
        // The whole point: it cannot read like a complete run with the same counts.
        XCTAssertNotEqual(capped, summary(40, SearchPanelViewController.maxResults, .complete))
    }

    func testTimedOutSearchIsLabelledPartial() {
        XCTAssertEqual(summary(5, 20, .stoppedByTimeout), "Stopped after 8s: 5 files, 20 matches so far")
        // A timeout before the backend wrote anything is not "No results".
        XCTAssertEqual(summary(0, 0, .stoppedByTimeout), "Stopped after 8s: no matches yet")
        XCTAssertNotEqual(summary(0, 0, .stoppedByTimeout), summary(0, 0, .complete))
    }

    func testFailedSearchReportsFailure() {
        XCTAssertEqual(summary(0, 0, .failed), "Search failed")
    }
}

// MARK: - The match's place

extension SearchSummaryTests {
    private func ripgrep(_ line: String, _ match: String) throws -> SearchMatch {
        let before = try XCTUnwrap(line.range(of: match, options: .literal)).lowerBound
        let start = line.utf8.distance(from: line.startIndex, to: before)
        var json = try JSONSerialization.data(withJSONObject: ["type": "match", "data": [
            "path": ["text": "/p/a.txt"], "lines": ["text": line + "\n"], "line_number": 7, "absolute_offset": 0,
            "submatches": [["match": ["text": match], "start": start, "end": start + match.utf8.count]]
        ]])
        json.append(0x0A)
        let matches = SearchPanelViewController.parseRipgrepResults(json, searchText: match)
        XCTAssertEqual(matches.count, 1)
        return try XCTUnwrap(matches.first)
    }

    private func highlighted(_ match: SearchMatch) throws -> String {
        (match.text as NSString).substring(with: try XCTUnwrap(match.matchRange))
    }

    func testMatchAfterLeadingSpaceAndWideCharacters() throws {
        for line in ["  héllo wörld", "\t\twörld", "é wörld", "👩‍👩‍👧 🎉 wörld again", "\t é🎉wörld wörld"] {
            let match = try ripgrep(line, "wörld")
            XCTAssertEqual(match.text, line.trimmingCharacters(in: .whitespaces))
            XCTAssertEqual(match.matchRange, (match.text as NSString).range(of: "wörld"), line)
        }
    }

    func testLongLineIsCutToAWindowAroundTheMatch() throws {
        let match = try ripgrep("\t" + String(repeating: "a", count: 2500) + "NEEDLE" + String(repeating: "b", count: 2494), "NEEDLE")
        XCTAssertEqual(match.text.count, 241)
        XCTAssertTrue(match.text.hasPrefix("…a"))
        XCTAssertEqual(try highlighted(match), "NEEDLE")
        XCTAssertLessThanOrEqual(try XCTUnwrap(match.matchRange).location, 12 + 1, "12 characters, and the …")

        let early = try ripgrep("abcde NEEDLE" + String(repeating: "b", count: 5000), "NEEDLE")
        XCTAssertTrue(early.text.hasPrefix("abcde NEEDLE"), "nothing was cut in front")
        XCTAssertEqual(early.text.count, 240)
        XCTAssertEqual(try highlighted(early), "NEEDLE")

        let whole = String(repeating: "a", count: 234) + "NEEDLE"
        XCTAssertEqual(try ripgrep(whole, "NEEDLE").text, whole, "240 characters aren't cut")
    }

    func testTheCutNeverSplitsACharacter() throws {
        for character in ["👩‍👩‍👧", "e\u{301}", "🎉"] {
            let match = try ripgrep(String(repeating: character, count: 300) + "NEEDLE" + String(repeating: character, count: 300), "NEEDLE")
            XCTAssertEqual(match.text, "…" + String(repeating: character, count: 12) + "NEEDLE" + String(repeating: character, count: 222))
            XCTAssertEqual(try highlighted(match), "NEEDLE")
        }
    }

    func testMatchFromGrep() throws {
        let output = Data("/p/a.txt:12:\té let needle = needle\n/p/b.txt:3:no place\n".utf8)
        let matches = SearchPanelViewController.parseGrepResults(output, searchText: "needle")
        XCTAssertEqual(matches.map(\.line), [12, 3])
        XCTAssertEqual(matches[0].text, "é let needle = needle")
        XCTAssertEqual(matches[0].matchRange, NSRange(location: 6, length: 6))
        XCTAssertNil(matches[1].matchRange)
        XCTAssertEqual(matches[1].text, "no place")
    }

    func testNoPositionNoHighlight() {
        let line = Data(#"{"type":"match","data":{"path":{"text":"/p/a.txt"},"lines":{"text":"  plain\n"},"line_number":1,"submatches":[]}}"#.utf8)
        let matches = SearchPanelViewController.parseRipgrepResults(line, searchText: "plain")
        XCTAssertEqual(matches.map(\.text), ["plain"])
        XCTAssertNil(matches.first?.matchRange)
    }
}

// MARK: - The menu and the keys

@MainActor
final class SearchPanelKeysTests: XCTestCase {
    private final class Opened: SearchPanelDelegate {
        var files: [String] = []
        func searchPanel(_ panel: SearchPanelViewController, didRequestOpenFile filePath: String, atLine line: Int, highlighting searchTerm: String) {
            files.append("\((filePath as NSString).lastPathComponent):\(line) \(searchTerm)")
        }
    }

    private var panels: SidebarPanelFixtures!
    private var panel: SearchPanelViewController!
    private var field: NSSearchField!
    private var table: NSTableView!
    private let opened = Opened()

    override func setUp() async throws {
        panels = try SidebarPanelFixtures()
        for (name, text) in [
            ("a.swift", "import Cocoa\n\n\t\tlet needle = 1\nprint(needle)\n"),
            ("b.txt", "é 🎉 a needle here\n"),
            ("c.min.js", String(repeating: "x=1;", count: 1250) + "needle()" + String(repeating: ";y=2", count: 1250) + "\n")
        ] {
            try text.write(to: panels.folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        panel = SearchPanelViewController()
        panel.delegate = opened
        // The sidebar's default width.
        panels.host(panel, width: 240, height: 300)
        panel.updateWorkingDirectory(panels.folder.path)
        field = try XCTUnwrap(SidebarPanelFixtures.all(panel.view, NSSearchField.self).first)
        table = try XCTUnwrap(SidebarPanelFixtures.all(panel.view, NSTableView.self).first)
    }

    /// Not in setUp: the main queue doesn't run what it's given while an async setUp waits.
    private func search() {
        field.stringValue = "needle"
        field.sendAction(field.action, to: field.target)
        XCTAssertTrue(panels.wait { self.table.numberOfRows == 3 })
        panels.settle(panel.view)
    }

    override func tearDown() async throws {
        panel = nil
        field = nil
        table = nil
        panels.close()
        panels = nil
    }

    func testArrowsGoBetweenTheFieldAndTheResults() throws {
        search()
        let window = try XCTUnwrap(panel.view.window)
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertEqual(table.selectedRow, -1)
        try SidebarPanelFixtures.press(36, in: editor)
        XCTAssertEqual(opened.files, [], "Return in the field opens nothing")

        window.makeFirstResponder(field)
        try SidebarPanelFixtures.press(125, in: try XCTUnwrap(field.currentEditor()))
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertEqual(table.selectedRow, 0)

        try SidebarPanelFixtures.press(125, in: table)
        XCTAssertEqual(table.selectedRow, 1)
        try SidebarPanelFixtures.press(126, in: table)
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertTrue(window.firstResponder === table, "only ↑ on the first result leaves")
        try SidebarPanelFixtures.press(126, in: table)
        XCTAssertTrue(panels.wait(2) { self.field.currentEditor() != nil })
        XCTAssertEqual(table.selectedRow, -1)
    }

    func testReturnOpensTheResultAtItsFirstMatch() throws {
        search()
        try SidebarPanelFixtures.press(36, in: table)
        XCTAssertEqual(opened.files, [], "nothing selected")
        table.selectRowIndexes([0], byExtendingSelection: false)
        try SidebarPanelFixtures.press(36, in: table)
        table.selectRowIndexes([1], byExtendingSelection: false)
        try SidebarPanelFixtures.press(76, in: table)
        XCTAssertEqual(opened.files, ["a.swift:3 needle", "b.txt:1 needle"])
    }

    func testMenuOnAResultAndBelowThem() throws {
        search()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        panel.pasteboard = pasteboard
        let menu = try XCTUnwrap(SidebarPanelFixtures.rightClick(table, row: 1))
        XCTAssertEqual(menu.items.map(\.title), ["Open in Editor", "Copy Path", "Show in Finder"])
        XCTAssertEqual(table.selectedRow, 1)
        menu.performActionForItem(at: 0)
        XCTAssertEqual(opened.files, ["b.txt:1 needle"])
        menu.performActionForItem(at: 1)
        XCTAssertEqual(pasteboard.string(forType: .string), panels.folder.appendingPathComponent("b.txt").path)

        XCTAssertEqual(try SidebarPanelFixtures.rightClick(table, row: nil)?.items.count ?? 0, 0)
    }

    func testSelectionStaysWithItsFileWhenTheSearchRunsAgain() throws {
        search()
        table.selectRowIndexes([1], byExtendingSelection: false)
        try "needle\n".write(to: panels.folder.appendingPathComponent("a.first.txt"), atomically: true, encoding: .utf8)
        panel.updateWorkingDirectory(panels.folder.path)
        XCTAssertTrue(panels.wait { self.table.numberOfRows == 4 })
        XCTAssertEqual(table.selectedRow, 2)
    }

    /// Writes cortland-files-and-search/Search.png to the temporary folder.
    func testTheMatchStandsOutAndIsInViewAtTheDefaultWidth() throws {
        search()
        table.selectRowIndexes([1], byExtendingSelection: false)
        panels.settle(panel.view)
        for row in 0..<3 {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false))
            let label = try XCTUnwrap(SidebarPanelFixtures.all(cell, NSTextField.self).last)
            let text = label.attributedStringValue
            let range = (text.string as NSString).range(of: "needle")
            var bold = NSRange()
            XCTAssertEqual(text.attribute(.foregroundColor, at: range.location, longestEffectiveRange: &bold,
                                          in: NSRange(location: 0, length: text.length)) as? NSColor, AppTheme.accent)
            XCTAssertEqual(bold, range)
            XCTAssertEqual(text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont, SidebarText.mono(11, weight: .bold))
            let end = text.attributedSubstring(from: NSRange(location: 0, length: NSMaxRange(range))).size().width
            XCTAssertLessThan(label.convert(NSPoint(x: end, y: 0), to: panel.view).x, panel.view.bounds.width, "row \(row): the match is in view")
            let style = text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            XCTAssertEqual(style?.lineBreakMode, .byTruncatingTail)
        }
        try SidebarPanelFixtures.picture(panel.view, "Search")
    }
}
