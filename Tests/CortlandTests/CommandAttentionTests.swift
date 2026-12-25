import XCTest
@testable import Cortland

/// Feature C2: a command that exits non-zero in a pane the user isn't looking
/// at joins the same passive attention surfaces (agents-panel row highlight,
/// ⇧⌘J cycle) the agent `ready` state uses. These pin the pure decision, the
/// tab-level aggregation, and the ⇧⌘J pane ordering.
@MainActor
final class CommandAttentionTests: XCTestCase {

    // MARK: - The mark/clear decision

    func testFailureOutOfViewMarksAttention() {
        XCTAssertTrue(PaneModel.shouldMarkAttention(commandSucceeded: false, paneIsBeingViewed: false))
    }

    func testFailureInViewDoesNotMark() {
        // The user is looking at the pane, so they already see the failure.
        XCTAssertFalse(PaneModel.shouldMarkAttention(commandSucceeded: false, paneIsBeingViewed: true))
    }

    func testCleanExitNeverMarks() {
        XCTAssertFalse(PaneModel.shouldMarkAttention(commandSucceeded: true, paneIsBeingViewed: false))
        XCTAssertFalse(PaneModel.shouldMarkAttention(commandSucceeded: true, paneIsBeingViewed: true))
    }

    /// A later clean exit clears an earlier failure's mark (the "next command
    /// exits zero" clause).
    func testCleanExitClearsAnEarlierFailure() {
        let pane = PaneModel()
        pane.setFailedCommandAttention(PaneModel.shouldMarkAttention(commandSucceeded: false, paneIsBeingViewed: false))
        XCTAssertTrue(pane.failedCommandAttention)
        pane.setFailedCommandAttention(PaneModel.shouldMarkAttention(commandSucceeded: true, paneIsBeingViewed: false))
        XCTAssertFalse(pane.failedCommandAttention)
    }

    // MARK: - setFailedCommandAttention change signalling

    func testSetReportsChangeAndPosts() {
        let pane = PaneModel()
        var posts = 0
        let token = NotificationCenter.default.addObserver(
            forName: .paneCommandAttentionChanged, object: pane, queue: nil
        ) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        XCTAssertTrue(pane.setFailedCommandAttention(true))   // idle -> marked
        XCTAssertFalse(pane.setFailedCommandAttention(true))  // no change
        XCTAssertTrue(pane.setFailedCommandAttention(false))  // cleared
        XCTAssertEqual(posts, 2)                              // only real changes post
    }

    // MARK: - Tab aggregation

    func testHasCommandAttentionAggregatesAnyPane() {
        let t = TabModel()
        t.addPane(PaneModel())
        XCTAssertFalse(t.hasCommandAttention)
        t.panes[1].failedCommandAttention = true
        XCTAssertTrue(t.hasCommandAttention)  // a hidden split pane still lights the tab
    }

    func testCommandAttentionSinceIsEarliestMark() {
        let t = TabModel()
        t.addPane(PaneModel())
        XCTAssertNil(t.commandAttentionSince)

        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        t.panes[0].failedCommandAttention = true
        t.panes[0].failedCommandAttentionChangedAt = newer
        t.panes[1].failedCommandAttention = true
        t.panes[1].failedCommandAttentionChangedAt = older
        XCTAssertEqual(t.commandAttentionSince, older)
    }

    // MARK: - ⇧⌘J pane ordering

    /// A tab with one pane per state, the first of them its active one.
    private func split(_ states: AgentState...) -> TabModel {
        let t = TabModel()
        while t.panes.count < states.count { t.addPane(PaneModel()) }
        for (pane, state) in zip(t.panes, states) { pane.agentState = state }
        t.activePaneIndex = 0
        return t
    }

    /// What ⇧⌘J picks from the pane `from`.
    private func next(_ tabs: [TabModel], from: PaneModel) -> UUID? {
        let lists = AttentionOrder.Lists(tabs.flatMap(\.panes))
        return AttentionOrder.next(ids: lists.ids, states: lists.states, failed: lists.failed,
                                   from: from.id, fromBar: false)
    }

    func testNilWhenNothingWantsAttention() {
        let tabs = [split(.idle, .idle), split(.idle)]
        XCTAssertNil(next(tabs, from: tabs[0].panes[0]))
    }

    func testWaitingPaneInAnotherTabsSplitIsTheAnswer() {
        let tabs = [split(.idle), split(.idle, .ready)]
        XCTAssertEqual(tabs[1].activePane?.id, tabs[1].panes[0].id)
        XCTAssertEqual(next(tabs, from: tabs[0].panes[0]), tabs[1].panes[1].id)
    }

    func testWaitingPaneBesideTheCurrentOneIsTheAnswer() {
        let tabs = [split(.idle, .ready), split(.idle)]
        XCTAssertEqual(next(tabs, from: tabs[0].panes[0]), tabs[0].panes[1].id)
    }

    /// Waiting, then a failed command, then finished, then working.
    func testUrgencyOrdering() {
        let tabs = [split(.idle, .working), split(.done, .idle, .ready)]
        let current = tabs[0].panes[0]
        let working = tabs[0].panes[1], done = tabs[1].panes[0]
        let failed = tabs[1].panes[1], ready = tabs[1].panes[2]
        failed.failedCommandAttention = true
        XCTAssertEqual(next(tabs, from: current), ready.id)
        ready.agentState = .idle
        XCTAssertEqual(next(tabs, from: current), failed.id)
        failed.failedCommandAttention = false
        XCTAssertEqual(next(tabs, from: current), done.id)
        done.agentState = .idle
        XCTAssertEqual(next(tabs, from: current), working.id)
    }

    func testWrapAroundWithinOneKind() {
        let tabs = [split(.done, .idle), split(.done, .done)]
        let first = tabs[0].panes[0], second = tabs[1].panes[0], third = tabs[1].panes[1]
        XCTAssertEqual(next(tabs, from: first), second.id)
        XCTAssertEqual(next(tabs, from: second), third.id)
        XCTAssertEqual(next(tabs, from: third), first.id)
        XCTAssertEqual(next(tabs, from: tabs[0].panes[1]), second.id)
    }

    /// The current pane is never the answer, even when it's waiting.
    func testCurrentPaneIsNeverTheAnswer() {
        let tabs = [split(.ready, .idle), split(.idle)]
        XCTAssertNil(next(tabs, from: tabs[0].panes[0]))
        tabs[1].panes[0].agentState = .done
        XCTAssertEqual(next(tabs, from: tabs[0].panes[0]), tabs[1].panes[0].id)
    }
}
