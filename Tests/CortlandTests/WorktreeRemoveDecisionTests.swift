import XCTest
@testable import Cortland

@MainActor
final class WorktreeRemoveDecisionTests: XCTestCase {
    func testCleanWorktreeSaysCleanAndDoesNotForce() {
        let decision = WorktreesPanelViewController.removeDecision(
            name: "feat", summary: WorktreeStatusSummary(changed: 0, conflicted: 0), hasPane: false
        )
        XCTAssertEqual(decision.message, "feat is clean. Remove its worktree?")
        XCTAssertFalse(decision.force)
        XCTAssertFalse(decision.warn)
    }

    func testOpenPaneWarnsWithoutForcing() {
        let decision = WorktreesPanelViewController.removeDecision(
            name: "feat", summary: WorktreeStatusSummary(changed: 0, conflicted: 0), hasPane: true
        )
        XCTAssertEqual(decision.message, "feat has an active agent pane. Removing it may delete local work.")
        XCTAssertFalse(decision.force)
        XCTAssertTrue(decision.warn)
    }

    func testCommitsTheTargetLacksAreNamed() {
        let clean = WorktreesPanelViewController.removeDecision(
            name: "feat/x", summary: WorktreeStatusSummary(changed: 0, conflicted: 0), hasPane: false,
            ahead: 1, target: "main"
        )
        XCTAssertEqual(clean.message, "feat/x is clean. Remove its worktree? The branch keeps its 1 commit not in main.")
        XCTAssertFalse(clean.warn)
        let dirty = WorktreesPanelViewController.removeDecision(
            name: "feat/x", summary: WorktreeStatusSummary(changed: 1, conflicted: 0), hasPane: false,
            ahead: 3, target: "main"
        )
        XCTAssertEqual(dirty.message,
                       "feat/x has 1 changed file. Removing it may delete local work. The branch keeps its 3 commits not in main.")
        let noTarget = WorktreesPanelViewController.removeDecision(
            name: "feat/x", summary: WorktreeStatusSummary(changed: 0, conflicted: 0), hasPane: false,
            ahead: 2, target: ""
        )
        XCTAssertEqual(noTarget.message, "feat/x is clean. Remove its worktree?")
    }

    func testDirtyWorktreeWarnsAndForces() {
        let decision = WorktreesPanelViewController.removeDecision(
            name: "feat", summary: WorktreeStatusSummary(changed: 2, conflicted: 1), hasPane: false
        )
        XCTAssertEqual(decision.message, "feat has 2 changed files and 1 conflicted. Removing it may delete local work.")
        XCTAssertTrue(decision.force)
        XCTAssertTrue(decision.warn)
    }

    func testUnreadableStatusWarnsAndForces() {
        let decision = WorktreesPanelViewController.removeDecision(name: "feat", summary: nil, hasPane: false)
        XCTAssertEqual(decision.message, "feat's status could not be read. Removing it may delete local work.")
        XCTAssertTrue(decision.force)
        XCTAssertTrue(decision.warn)
    }
}
