import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Foundation
import XCTest
@testable import Cortland

/// The window's side of proof: a pane's row, the cards kept after their
/// pane closed until dismissed, and asking a pane on no task once a turn.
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
        center.reloaded([pane: ("p", nil, "")], live: [pane])
        XCTAssertTrue(center.kept.isEmpty, "a new turn makes the card stale; the pane is still here")
    }

    func testAPaneOnNoTaskIsAskedOncePerTurn() {
        let center = ProofCenter()
        let pane = UUID()
        var sent: [String] = []
        center.environment.sendToAgent = { _, text in sent.append(text); return true }
        let turn = Date()
        XCTAssertTrue(center.askPaneIfDue(paneID: pane, turnStartedAt: turn, turnFiles: ["src/App.tsx"], root: ""))
        XCTAssertFalse(center.askPaneIfDue(paneID: pane, turnStartedAt: turn, turnFiles: ["src/App.tsx"], root: ""))
        XCTAssertTrue(center.askPaneIfDue(paneID: pane, turnStartedAt: turn + 60, turnFiles: ["src/App.tsx"], root: ""),
                      "the next turn is asked again")
        XCTAssertFalse(center.askPaneIfDue(paneID: pane, turnStartedAt: turn + 120, turnFiles: ["lib/a.py"], root: ""))
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent[0].contains("kind=\"proof\""))
        XCTAssertTrue(sent[0].contains("once per turn"))

        // A task's worker is asked by cortlandd, never here.
        var t = TaskBoard.Task(id: "t1", title: "", request: "r", leadPane: UUID(), file: "", created: Date())
        t.workers = [TaskBoard.Worker(id: "t1.1", paneID: pane, role: "", part: "", doneWhen: "", command: "", status: "reported")]
        center.environment.tasks = { [t] }
        XCTAssertFalse(center.askPaneIfDue(paneID: pane, turnStartedAt: turn + 180, turnFiles: ["src/App.tsx"], root: ""))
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
