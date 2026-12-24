import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Foundation
import XCTest
@testable import Cortland

/// The window's side of proof: a pane's row, and the cards kept after their
/// pane closed until dismissed.
@MainActor
final class ProofCenterTests: XCTestCase {
    private func proof(_ summary: String, want: Bool = false) throws -> JSONObject {
        var p = try Proof.parse(Data(#"{"summary": "\#(summary)", "parts": [{"asked": "a"}]}"#.utf8))
        p.wantCard = want
        return Proof.toJSON(p)
    }

    func testAPanesProofCardIsKeptAfterThePaneClosesUntilDismissed() throws {
        let center = ProofCenter()
        let pane = UUID()
        var proofs: [UUID: JSONObject] = [pane: try proof("Restyled the header")]
        center.environment.paneProofs = { proofs }
        let row = try XCTUnwrap(center.row(paneID: pane, paneDone: true, turnFiles: ["src/header.css"], root: "",
                                           risky: false, checksText: ""))
        XCTAssertEqual(row.level, .card)
        XCTAssertNil(center.row(paneID: pane, paneDone: false, turnFiles: ["src/header.css"], root: "", risky: false,
                                checksText: ""), "not while its turn runs")
        center.reloaded([pane: ("header", row, "")], live: [pane])
        XCTAssertTrue(center.kept.isEmpty)

        // The pane closes: its card stays reachable.
        proofs = [:]
        center.reloaded([:], live: [])
        XCTAssertEqual(center.kept.map(\.paneID), [pane])
        XCTAssertEqual(center.kept.first?.agent, "header")
        XCTAssertTrue(center.isKept(pane))
        center.dismissKept(pane)
        XCTAssertTrue(center.kept.isEmpty)
    }

    func testALineIsntKeptAndANewTurnIsntAClose() throws {
        let center = ProofCenter()
        let pane = UUID()
        center.environment.paneProofs = { [pane: (try? self.proof("Fixed a typo")) ?? [:]] }
        let line = try XCTUnwrap(center.row(paneID: pane, paneDone: true, turnFiles: ["lib/a.py"], root: "",
                                            risky: false, checksText: ""))
        XCTAssertEqual(line.level, .line)
        center.reloaded([pane: ("p", line, "")], live: [pane])
        center.reloaded([:], live: [])
        XCTAssertTrue(center.kept.isEmpty, "only cards are kept")

        let card = try XCTUnwrap(center.row(paneID: pane, paneDone: true, turnFiles: ["src/a.tsx"], root: "",
                                            risky: false, checksText: ""))
        center.reloaded([pane: ("p", card, "")], live: [pane])
        center.showCard(paneID: pane, over: nil)
        XCTAssertNotNil(center.cards[pane])
        center.reloaded([pane: ("p", nil, "")], live: [pane])
        XCTAssertTrue(center.kept.isEmpty, "the pane is still here")
        XCTAssertNil(center.cards[pane], "a new turn closes the card: its proof was for the one before")
    }

    func testAPlainPaneGetsACardWhenItWantsOneAndNoRowWithoutProof() throws {
        let center = ProofCenter()
        let pane = UUID()
        // No proof sent: no row, even after interface changes.
        XCTAssertNil(center.row(paneID: pane, paneDone: true, turnFiles: ["src/App.tsx"], root: "",
                                risky: false, checksText: ""))
        // Sent proof with want: "card": gets a card even without interface changes.
        let sent = try proof("Fixed RSS dates", want: true)
        center.environment.paneProofs = { [pane: sent] }
        let row = try XCTUnwrap(center.row(paneID: pane, paneDone: true, turnFiles: ["lib/feed.py"], root: "",
                                           risky: false, checksText: ""))
        XCTAssertEqual(row.level, .card)
        XCTAssertEqual(row.title, "Proof ready")
    }

    // MARK: - The open card

    /// A center with one pane's card-level proof, ready to show.
    private func centerWithCard(_ pane: UUID, root: String = "", files: [String] = ["src/a.css"]) throws -> ProofCenter {
        let center = ProofCenter()
        let sent = try proof("Restyled the header")
        center.environment.paneProofs = { [pane: sent] }
        let row = try XCTUnwrap(center.row(paneID: pane, paneDone: true, turnFiles: files, root: root, risky: false,
                                           checksText: "checks passed"))
        center.reloaded([pane: ("header", row, "")], live: [pane])
        return center
    }

    private func texts(_ view: NSView) -> [NSTextField] {
        view.subviews.flatMap { (($0 as? NSTextField).map { [$0] } ?? []) + texts($0) }
    }

    func testAnUnsentNoteSurvivesClosingTheCard() throws {
        let pane = UUID(), other = UUID()
        let center = try centerWithCard(pane)
        center.showCard(paneID: pane, over: nil)
        let card = try XCTUnwrap(center.cards[pane])
        XCTAssertTrue(center.isCardWindow(card.panel))
        XCTAssertFalse(center.isCardWindow(nil))
        // Half typed, still in the field editor.
        card.panel.makeFirstResponder(card.noteField)
        try XCTUnwrap(card.noteField.currentEditor() as? NSTextView).insertText("The date is wr", replacementRange: NSRange(location: 0, length: 0))
        center.closeAllCards()
        XCTAssertTrue(center.cards.isEmpty)
        XCTAssertEqual(center.drafts, [pane: "The date is wr"])
        XCTAssertNil(center.drafts[other])

        center.showCard(paneID: pane, over: nil)
        XCTAssertEqual(center.cards[pane]?.noteField.stringValue, "The date is wr")
        center.dismissKept(pane)
        XCTAssertTrue(center.drafts.isEmpty, "dismissed")
    }

    func testASentNoteIsForgottenAndAFailedOneKept() throws {
        let pane = UUID()
        let center = try centerWithCard(pane)
        var reply: (@MainActor ([String: Any]?) -> Void)?
        center.environment.request = { _, done in reply = done }
        func sendAndClose() throws {
            center.showCard(paneID: pane, over: nil)
            let card = try XCTUnwrap(center.cards[pane])
            card.noteField.stringValue = "Fix the date"
            card.sendBackClicked()
            // Closed before the answer comes.
            center.closeAllCards()
            XCTAssertEqual(center.drafts[pane], "Fix the date")
        }
        try sendAndClose()
        try XCTUnwrap(reply)(["ok": false, "error": "no such pane"])
        XCTAssertEqual(center.drafts[pane], "Fix the date", "it never arrived")
        try sendAndClose()
        center.showCard(paneID: pane, over: nil)
        try XCTUnwrap(reply)(["ok": true])
        XCTAssertNil(center.drafts[pane])
        XCTAssertEqual(center.cards[pane]?.noteField.stringValue, "", "the card reopened meanwhile forgets it too")
        center.closeAllCards()
        XCTAssertTrue(center.drafts.isEmpty)
    }

    /// Clicks a part's Fine (0) or Not fine (1), as the mouse does.
    private func click(_ card: ProofCardPanel, part: Int, _ segment: Int) {
        let control = card.markControls[part]
        control.setSelected(!control.isSelected(forSegment: segment), forSegment: segment)
        control.sendAction(control.action, to: control.target)
    }

    /// A worker's card, whose proof has three parts.
    private func markable(_ pane: UUID, at: Int64 = 1000) throws -> (ProofCenter, ProofInbox.Row) {
        var p = try Proof.parse(Data(#"{"summary": "Fixed the feed", "parts": [{"asked": "Fix the dates", "proof": "The feed shows them", "kind": "note"}, {"asked": "Add a toggle", "proof": "It's in the header", "kind": "note"}, {"asked": "Update the docs", "proof": "I rewrote them", "kind": "note"}]}"#.utf8))
        p.at = Date(timeIntervalSince1970: Double(at) / 1000)
        let row = try XCTUnwrap(ProofInbox.row(task: nil, worker: nil, paneProof: Proof.toJSON(p), paneDone: true,
                                               turnFiles: ["a.css"], root: "", risky: false, checksText: "checks running",
                                               config: Proof.Config()))
        XCTAssertEqual(row.proof.atMs, at)
        let center = ProofCenter()
        center.reloaded([pane: ("feed", row, "t1.1")], live: [pane])
        return (center, row)
    }

    func testMarkedPartsAreSentToTheAgentAndItsTaskThenForgotten() throws {
        let pane = UUID()
        let (center, shown) = try markable(pane)
        var sent: [String] = [], request: [String: Any] = [:]
        var reply: (@MainActor ([String: Any]?) -> Void)?
        center.environment.sendToAgent = { _, text in sent.append(text); return true }
        center.environment.request = { request = $0; reply = $1 }
        center.showCard(paneID: pane, over: nil)
        defer { center.closeAllCards() }
        let card = try XCTUnwrap(center.cards[pane])
        XCTAssertTrue(card.markNotes.allSatisfy(\.isHidden))

        click(card, part: 1, 0)
        click(card, part: 2, 1)
        click(card, part: 2, 0)
        XCTAssertEqual(card.marks.parts, [1: .init(fine: true), 2: .init(fine: true)], "one or the other")
        card.sendBackClicked()
        XCTAssertTrue(sent.isEmpty, "nothing to fix")

        click(card, part: 0, 1)
        click(card, part: 2, 0)
        XCTAssertEqual(card.marks.parts, [0: .init(fine: false), 1: .init(fine: true)], "clicked again: cleared")
        XCTAssertEqual(card.markNotes.map(\.isHidden), [false, false, true])
        card.panel.makeFirstResponder(card.markNotes[0])
        try XCTUnwrap(card.markNotes[0].currentEditor() as? NSTextView).insertText("Off by one", replacementRange: NSRange(location: 0, length: 0))
        card.sendBackClicked()
        let marks: [Int: ProofCard.PartMark] = [0: .init(fine: false, note: "Off by one"), 1: .init(fine: true)]
        let proof = shown.proof
        XCTAssertEqual(sent, [ProofCard.sendBackText(note: "", marks: marks, proof)])
        XCTAssertEqual(request["action"] as? String, "task_send_back")
        XCTAssertEqual(request["text"] as? String, ProofCard.feedback(note: "", marks: marks, proof))

        // Changed before the answer comes: that one stays.
        click(card, part: 1, 1)
        try XCTUnwrap(reply)(["ok": true])
        XCTAssertEqual(card.marks.parts, [1: .init(fine: false)])
        XCTAssertEqual(card.markNotes.map(\.isHidden), [true, false, true])
        XCTAssertEqual(card.markNotes[0].stringValue, "")
    }

    func testUnsentMarksSurviveClosingTheCardButNotANewProof() throws {
        let pane = UUID()
        let (center, shown) = try markable(pane)
        center.showCard(paneID: pane, over: nil)
        var card = try XCTUnwrap(center.cards[pane])
        click(card, part: 0, 1)
        card.panel.makeFirstResponder(card.markNotes[0])
        func type(_ s: String) throws {
            let editor = try XCTUnwrap(card.markNotes[0].currentEditor() as? NSTextView)
            editor.insertText(s, replacementRange: editor.selectedRange())
        }
        try type("Off ")
        // The checks finish meanwhile: typing goes on where it was.
        var row = shown
        row.line = "Fixed the feed · checks passed"
        center.reloaded([pane: ("feed", row, "t1.1")], live: [pane])
        try type("by one")
        center.closeAllCards()
        XCTAssertEqual(center.markDrafts[pane]?.parts, [0: .init(fine: false, note: "Off by one")])

        center.showCard(paneID: pane, over: nil)
        card = try XCTUnwrap(center.cards[pane])
        XCTAssertTrue(card.markControls[0].isSelected(forSegment: 1))
        XCTAssertEqual(card.markNotes[0].stringValue, "Off by one")
        center.closeAllCards()

        // Its parts may be others.
        let (_, newer) = try markable(pane, at: 2000)
        center.reloaded([pane: ("feed", newer, "t1.1")], live: [pane])
        center.showCard(paneID: pane, over: nil)
        XCTAssertEqual(center.cards[pane]?.marks.parts, [:])
        click(try XCTUnwrap(center.cards[pane]), part: 1, 0)
        center.dismissKept(pane)
        XCTAssertTrue(center.markDrafts.isEmpty, "dismissed")
    }

    func testRunAgainWorksOnACardWhosePaneClosedAndKeepsTheNewResults() throws {
        let center = ProofCenter()
        let pane = UUID()
        var p = try Proof.parse(Data(#"{"summary": "Restyled it", "parts": [{"asked": "a", "kind": "command", "run": "npx x", "expect": {"exit": 0}}]}"#.utf8))
        p.parts[0].ran = Proof.Ran(state: "failed", exitCode: 127, output: "npx: command not found")
        let sent = Proof.toJSON(p)
        center.environment.paneProofs = { [pane: sent] }
        let row = try XCTUnwrap(center.row(paneID: pane, paneDone: true, turnFiles: ["src/a.css"], root: "/tmp", risky: false,
                                           checksText: "checks passed"))
        center.reloaded([pane: ("header", row, "")], live: [pane])
        center.reloaded([:], live: [])
        var request: [String: Any] = [:]
        var reply: (@MainActor ([String: Any]?) -> Void)?
        center.environment.request = { request = $0; reply = $1 }
        center.showCard(paneID: pane, over: nil)
        let card = try XCTUnwrap(center.cards[pane])
        XCTAssertTrue(card.stale)
        XCTAssertFalse(card.againButton.isHidden)
        XCTAssertTrue(card.againButton.isEnabled)
        card.againClicked()
        XCTAssertFalse(card.againButton.isEnabled, "while it runs")
        XCTAssertEqual(request["action"] as? String, "task_proof_again")
        XCTAssertEqual(request["root"] as? String, "/tmp")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(request))

        p.parts[0].ran = Proof.Ran(state: "passed", exitCode: 0, output: "fine now")
        let data = try JSONEncoder().encode(JSONValue.object(Proof.toJSON(p)))
        try XCTUnwrap(reply)(["ok": true, "result": ["proof": try JSONSerialization.jsonObject(with: data)]])
        XCTAssertTrue(card.againButton.isEnabled)
        XCTAssertTrue(card.stale, "its pane is still gone")
        XCTAssertTrue(texts(try XCTUnwrap(card.panel.contentView)).contains { $0.stringValue.contains("fine now") })
        XCTAssertEqual(center.kept.first?.row.proof.parts[0].ran.output, "fine now")
        center.closeAllCards()
    }

    func testTheCardLinksToItsRawFilesAndSaysWhenOneIsGone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("proof-raw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let json = #"{"summary": "Fixed the RSS dates", "parts": [{"asked": "The feed shows the right dates", "proof": "The test prints them", "kind": "command", "run": "npm test", "expect": {"contains": "12 passed"}}, {"asked": "The page reads well", "proof": "I read it", "kind": "note"}]}"#
        var p = try Proof.parse(Data(json.utf8))
        p.sentFile = Proof.saveSent(Data(json.utf8), folder: folder.path)
        p.parts[0].ran = Proof.Ran(state: "passed", exitCode: 0, output: "12 passed", outputFile: folder.path + "/command-1.txt")
        let sent = Proof.toJSON(p)
        let pane = UUID()
        let center = ProofCenter()
        center.environment.paneProofs = { [pane: sent] }
        var opened: [URL] = []
        center.environment.openURL = { opened.append($0) }
        let row = try XCTUnwrap(center.row(paneID: pane, paneDone: true, turnFiles: ["a.css"], root: "", risky: false,
                                           checksText: "checks passed"))
        center.reloaded([pane: ("feed", row, "")], live: [pane])
        center.showCard(paneID: pane, over: nil)
        defer { center.closeAllCards() }
        let view = try XCTUnwrap(center.cards[pane]?.panel.contentView)
        func links(_ v: NSView) -> [LinkLabelButton] { v.subviews.flatMap { (($0 as? LinkLabelButton).map { [$0] } ?? []) + links($0) } }
        let shown = links(view)
        XCTAssertEqual(shown.map(\.title), ["The proof as sent", "Part 1: full output"])
        XCTAssertEqual(shown.map(\.toolTip), [p.sentFile, p.parts[0].ran.outputFile])
        shown[0].performClick(nil)
        XCTAssertEqual(opened.map(\.path), [p.sentFile])
        shown[1].performClick(nil)
        XCTAssertEqual(opened.count, 1, "never written")
        XCTAssertTrue(texts(view).contains { $0.stringValue.hasPrefix("That file is gone") && !$0.isHidden })
    }

    func testTheCardHidesMergeAndSaysCoverageOnceAndHowToSetUpTheSite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("proof-card-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".cortland"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = UUID()
        let center = try centerWithCard(pane, root: root.path)
        center.showCard(paneID: pane, over: nil)
        var card = try XCTUnwrap(center.cards[pane])
        XCTAssertTrue(card.mergeButton.isHidden, "nothing to merge")
        let shown = texts(try XCTUnwrap(card.panel.contentView))
        let coverage = shown.filter { $0.stringValue.lowercased().contains("coverage unknown") }
        XCTAssertEqual(coverage.count, 1)
        XCTAssertEqual(coverage.first?.textColor, .secondaryLabelColor)
        let title = "No screenshots: Cortland doesn't know how to start this site"
        XCTAssertTrue(shown.contains { $0.stringValue == title })

        // Set up since: gone when the card reopens.
        try "[proof]\nserve = \"npm run dev\"\nurl = \"http://localhost:3000\"\n"
            .write(to: root.appendingPathComponent(".cortland/verify.toml"), atomically: true, encoding: .utf8)
        center.closeAllCards()
        center.showCard(paneID: pane, over: nil)
        card = try XCTUnwrap(center.cards[pane])
        XCTAssertFalse(texts(try XCTUnwrap(card.panel.contentView)).contains { $0.stringValue == title })
        center.closeAllCards()
    }

    func testAWorkersCardShowsMerge() async throws {
        let pane = UUID()
        let center = ProofCenter()
        let row = try XCTUnwrap(ProofInbox.row(task: nil, worker: nil, paneProof: try proof("Restyled"), paneDone: true,
                                               turnFiles: ["a.css"], root: NSTemporaryDirectory(), risky: false,
                                               checksText: "", config: Proof.Config()))
        center.reloaded([pane: ("w", row, "t1.1")], live: [pane])
        center.showCard(paneID: pane, over: nil)
        let card = try XCTUnwrap(center.cards[pane])
        let deadline = Date() + 10
        while card.mergeButton.isHidden && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(card.mergeButton.isHidden)
        XCTAssertTrue(card.mergeButton.isEnabled)
        center.closeAllCards()
    }

    func testGoingToATabClosesTheCardAndBackgroundTabsDont() throws {
        let pane = UUID()
        let center = try centerWithCard(pane)
        let host = CardTabHost()
        let tc = TabController(host: host)
        tc.proofCenter = center
        defer {
            while tc.tabs.count > 1 { tc.closeTab(index: tc.tabs.count - 1) }
            tc.activeTab?.panes.forEach { $0.shutdown() }
        }
        tc.createNewTab()
        tc.createNewTab()
        func opened() { center.showCard(paneID: pane, over: nil) }

        // An agent's tab, a background tab, its move and its close.
        opened()
        XCTAssertTrue(tc.createNewTab())
        XCTAssertTrue(tc.installTab(TabModel(), activate: false, byUser: true))
        tc.moveTab(from: tc.tabs.count - 1, to: 0)
        tc.closeTab(index: 0)
        tc.switchToTab(index: 0)
        XCTAssertNotNil(center.cards[pane], "the person didn't go anywhere")

        tc.switchToTab(index: 1, byUser: true)
        XCTAssertNil(center.cards[pane])
        opened()
        tc.switchToTab(index: tc.activeTabIndex, byUser: true)
        XCTAssertNil(center.cards[pane], "the tab already shown")
        opened()
        tc.createNewTab(byUser: true)
        XCTAssertNil(center.cards[pane], "a new tab")
    }

    func testOnlyTabShortcutsWorkFromACard() {
        for c in [KeyboardCommand.cycleTabs(forward: true), .selectTab(1), .newTab, .focusAgentAttention] {
            XCTAssertTrue(c.goesToTab)
        }
        for c in [KeyboardCommand.closeTab, .pasteIntoTerminal, .closeCurrentPane] { XCTAssertFalse(c.goesToTab) }
    }

    func testRowTextForACardAndALine() throws {
        var row = try XCTUnwrap(ProofInbox.row(task: nil, worker: nil, paneProof: try proof("Restyled"), paneDone: true,
                                               turnFiles: ["a.css"], root: "", risky: false, checksText: "checks passed",
                                               config: Proof.Config()))
        XCTAssertEqual(AgentDashboardViewController.proofText(row), "Proof ready · Restyled · checks passed")
        row.level = .line
        XCTAssertEqual(AgentDashboardViewController.proofText(row), "Restyled · checks passed")
    }
}

@MainActor
private final class CardTabHost: TabHost {
    let contentView = NSView()
    let config = Config()
    var tabContentView: NSView { contentView }
    var tabConfig: Config { config }
    func reloadTabBar() {}
    func syncSidebarToActiveTab() {}
    func refreshAgentsBadge() {}
    func updateSidebarDirectory(_ path: String) {}
    func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool { true }
}
