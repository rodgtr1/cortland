import XCTest
@testable import Cortland
@testable import CortlandTelemetryCore

/// The Agents inbox: buckets, the grouped sort, the badge count, and the rows
/// built from tabs (Linux's `agentinbox` rules).
@MainActor
final class AgentInboxTests: XCTestCase {
    typealias D = AgentDashboardViewController

    private func row(
        id: UUID = UUID(), _ bucket: AgentInbox.Bucket, waited: TimeInterval = 0, parent: UUID? = nil
    ) -> D.Row {
        D.Row(paneID: id, parentPane: parent, bucket: bucket, since: Date(timeIntervalSince1970: 1000 - waited), title: "")
    }

    // MARK: - Buckets

    func testBucketOrder() {
        func b(_ s: AgentState, approval: Bool = false, failed: Bool = false) -> AgentInbox.Bucket {
            AgentInbox.bucket(state: s, approvalWaiting: approval, commandFailed: failed)
        }
        XCTAssertEqual(b(.ready, approval: true, failed: true), .asking)
        XCTAssertEqual(b(.working, approval: true, failed: true), .approval)
        XCTAssertEqual(b(.done, failed: true), .failed)
        XCTAssertEqual(b(.done), .done)
        XCTAssertEqual(b(.working), .working)
        XCTAssertEqual(b(.idle), .quiet)
        XCTAssertTrue(AgentInbox.Bucket.asking < .approval && .approval < .failed && .failed < .done
                      && .done < .working && .working < .quiet)
    }

    // MARK: - Sort

    func testSortsByBucketThenLongestWaitingFirst() {
        let working = row(.working, waited: 50)
        let doneShort = row(.done, waited: 5)
        let doneLong = row(.done, waited: 60)
        let asking = row(.asking)
        let sorted = AgentInbox.sort([working, doneShort, doneLong, asking]).map(\.paneID)
        XCTAssertEqual(sorted, [asking.paneID, doneLong.paneID, doneShort.paneID, working.paneID])
    }

    func testWorkersGroupUnderTheirLeadAndTheGroupRanksByItsMostUrgentMember() {
        let other = row(.done, waited: 100)
        let lead = row(.working)
        let quietWorker = row(.working, waited: 10, parent: lead.paneID)
        let askingWorker = row(.asking, parent: lead.paneID)
        let sorted = AgentInbox.sort([other, quietWorker, lead, askingWorker])
        // The group outranks `other` through its asking worker, the lead first.
        XCTAssertEqual(sorted.map(\.paneID), [lead.paneID, askingWorker.paneID, quietWorker.paneID, other.paneID])
        XCTAssertEqual(sorted.map(\.depth), [0, 1, 1, 0])
        XCTAssertEqual(sorted[0].children, 2)
        XCTAssertEqual(sorted.map(\.groupLast), [false, false, true, false])
    }

    func testADoneLeadNeverSortsBelowItsWorkers() {
        let lead = row(.quiet)
        let worker = row(.asking, parent: lead.paneID)
        XCTAssertEqual(AgentInbox.sort([worker, lead]).map(\.paneID), [lead.paneID, worker.paneID])
    }

    func testAWorkerWithoutItsLeadStandsAlone() {
        let orphan = row(.working, parent: UUID())
        let sorted = AgentInbox.sort([orphan])
        XCTAssertEqual(sorted.first?.depth, 0)
        XCTAssertEqual(sorted.first?.children, 0)
    }

    func testALoopOfLeadsStandsAlone() {
        let a = UUID(), b = UUID()
        let sorted = AgentInbox.sort([row(id: a, .working, parent: b), row(id: b, .done, parent: a)])
        XCTAssertEqual(sorted.map(\.depth), [0, 0])
        XCTAssertEqual(sorted.map(\.paneID), [b, a])
    }

    func testNestedChainsJoinTheTopOfTheChain() {
        let top = row(.working)
        let middle = row(.working, parent: top.paneID)
        let bottom = row(.done, parent: middle.paneID)
        let sorted = AgentInbox.sort([bottom, middle, top])
        XCTAssertEqual(sorted.map(\.paneID), [top.paneID, bottom.paneID, middle.paneID])
        XCTAssertEqual(sorted.map(\.depth), [0, 1, 1])
    }

    // MARK: - Badge

    func testNeedsYouCountsAskingAndFailedButNotPanesHeldByAnApproval() {
        let asking = PaneModel()
        asking.agentState = .ready
        let failed = PaneModel()
        _ = failed.setFailedCommandAttention(true)
        let held = PaneModel()
        held.agentState = .ready
        let working = PaneModel()
        working.agentState = .working
        XCTAssertEqual(AgentInbox.needsYou(panes: [asking, failed, held, working], held: [held.id]), 2)
    }

    // MARK: - Rows from tabs

    func testRowsListAgentPanesWithTheirTaskAndLead() throws {
        let tab = TabModel(createInitialPane: false)
        let lead = PaneModel(), worker = PaneModel(), shell = PaneModel()
        [lead, worker, shell].forEach(tab.addPane)
        lead.agentState = .working
        worker.agentState = .ready
        worker.gitBranch = "cortland/t1abc-1"
        tab.task = TabTaskSummary(id: "t1abc", title: "Inbox", leadPane: lead.id, workers: [
            .init(id: "t1abc.1", role: "impl", status: "reported", tone: .waiting, paneID: worker.id, lastReply: "Done, tests pass")
        ])
        let rows = AgentInbox.sort(D.rows(tabs: [tab], held: [], files: TurnChangedFilesStore()))
        // The idle shell isn't listed.
        XCTAssertEqual(rows.map(\.paneID), [lead.id, worker.id])
        let workerRow = rows[1]
        XCTAssertEqual(workerRow.parentPane, lead.id)
        XCTAssertEqual(workerRow.title, "impl")
        XCTAssertEqual(workerRow.lastReply, "Done, tests pass")
        XCTAssertEqual(workerRow.bucket, .asking)
        // The task shows on the lead, not under it on its worker.
        XCTAssertTrue(D.statusText(rows[0]).hasSuffix("  ·  t1abc · Inbox"))
        XCTAssertEqual(D.statusText(workerRow, now: workerRow.since.addingTimeInterval(12)), "Needs input · 12s · reported")
        XCTAssertEqual(D.placeAndUsageText(workerRow), "⎇ cortland/t1abc-1")
    }

    func testAnApprovalOrFailedCommandListsAnIdlePane() {
        let tab = TabModel(createInitialPane: false)
        let held = PaneModel(), failed = PaneModel()
        tab.addPane(held)
        tab.addPane(failed)
        _ = failed.setFailedCommandAttention(true)
        let rows = D.rows(tabs: [tab], held: [held.id], files: TurnChangedFilesStore())
        XCTAssertEqual(rows.map(\.bucket), [.approval, .failed])
        XCTAssertEqual(D.statusText(rows[0]), "Edit waiting for review")
    }

    func testUsageLineHasTurnsOnTopRowsOnly() {
        var top = row(.done)
        top.repo = "cortland"
        top.branch = "main"
        top.usage = TranscriptUsage(model: "claude-opus-4-8", inputTokens: 10, outputTokens: 10, assistantResponses: 2, userPrompts: 3)
        top.cost = 0.36
        XCTAssertEqual(D.placeAndUsageText(top), "cortland ⎇ main  ·  opus-4.8 · $0.36 · 3t")
        var worker = top
        worker.depth = 1
        XCTAssertEqual(D.placeAndUsageText(worker), "⎇ main  ·  opus-4.8 · $0.36")
    }
}
