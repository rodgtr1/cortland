import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// A headless worker's checks, which cortlandd runs, on its Agents inbox row:
/// the line it shows and where it sorts.
@MainActor
final class HeadlessChecksRowTests: XCTestCase {
    typealias D = AgentDashboardViewController

    private func checks(_ state: String, tries: Int = 1, root: String = "/tmp/proj") -> [String: JSONValue] {
        ["state": .string(state), "tries": .number(Double(tries)), "root": .string(root), "trigger": .string("turn"),
         "reason": .string(state == "error" ? "bad toml" : "")]
    }

    private func worker(_ state: AgentState, _ checks: [String: JSONValue]?, minutesAgo: Double = 1) -> HeadlessWorker {
        var w = HeadlessWorker(paneID: UUID(), sessionID: UUID().uuidString, cwd: "/tmp/proj")
        w.state = state
        w.stateChangedAt = Date().addingTimeInterval(-minutesAgo * 60)
        w.checks = HeadlessChecksState(checks)
        return w
    }

    private func rows(_ workers: [HeadlessWorker]) -> [D.Row] {
        AgentInbox.sort(D.rows(tabs: [], held: [], files: TurnChangedFilesStore(),
                               headless: workers.map { D.HeadlessEntry(worker: $0, viewing: false) }))
    }

    func testTheRowSaysWhereItsChecksStand() {
        XCTAssertEqual(HeadlessChecksState(checks("running"))?.text, "checks running")
        XCTAssertEqual(HeadlessChecksState(checks("passed"))?.text, "checks passed")
        XCTAssertEqual(HeadlessChecksState(checks("fixing"))?.text, "checks failed, sent back")
        XCTAssertEqual(HeadlessChecksState(checks("failed"))?.text, "checks failed")
        XCTAssertEqual(HeadlessChecksState(checks("failed", tries: 3))?.text, "still failing after 3 tries")
        XCTAssertEqual(HeadlessChecksState(checks("approval"))?.text, "checks need approval")
        XCTAssertEqual(HeadlessChecksState(checks("error"))?.text, "checks can't run")
        XCTAssertEqual(HeadlessChecksState(checks("error"))?.reason, "bad toml")
        XCTAssertEqual(HeadlessChecksState(checks("stopped"))?.text, "checks stopped")
        XCTAssertNil(HeadlessChecksState([:]), "an empty object: nothing to show")
        XCTAssertNil(HeadlessChecksState(checks("someday")))

        let row = rows([worker(.done, checks("failed", tries: 2))])[0]
        XCTAssertEqual(row.headlessChecks?.text, "still failing after 2 tries")
        XCTAssertEqual(D.checksColor(row.headlessChecks!), AppTheme.error)
        XCTAssertEqual(D.checksColor(HeadlessChecksState(checks("fixing"))!), AppTheme.warning)
        XCTAssertEqual(D.checksColor(HeadlessChecksState(checks("passed"))!), AppTheme.secondaryText)
        XCTAssertGreaterThan(D.rowHeight(row), D.rowHeight(rows([worker(.done, nil)])[0]), "one more line")
    }

    func testTheEventAndTheSnapshotCarryThem() throws {
        var list = HeadlessWorkers()
        let pane = UUID()
        let id = JSONValue.string(pane.uuidString.lowercased())
        _ = list.apply(["kind": .string("session_opened"), "sessionId": .string("s1"), "paneId": id,
                        "meta": .object(["paneId": id, "headless": .bool(true), "cwd": .string("/tmp/proj")])])
        XCTAssertTrue(list.apply(["kind": .string("headless_checks"), "sessionId": .string("s1"), "paneId": id,
                                  "checks": .object(checks("fixing"))]))
        XCTAssertEqual(list[pane]?.checks?.state, "fixing")
        XCTAssertEqual(list[pane]?.checks?.root, "/tmp/proj")
        XCTAssertTrue(list.apply(["kind": .string("headless_checks"), "sessionId": .string("s1"), "paneId": id,
                                  "checks": .object([:])]))
        XCTAssertNil(list[pane]?.checks)

        list.load(sessions: ["s1": .object([
            "paneId": id, "state": .string("done"), "headless": .bool(true),
            "meta": .object(["paneId": id, "headless": .bool(true)]), "checks": .object(checks("approval")),
        ])], here: [])
        XCTAssertEqual(list[pane]?.checks?.state, "approval")
    }

    func testAFinishedWorkerWhoseChecksNeedYouSortsUp() {
        // Oldest first within a bucket, so without its checks the plain one comes first.
        let plain = worker(.done, nil, minutesAgo: 9)
        let passed = worker(.done, checks("passed"), minutesAgo: 8)
        let failed = worker(.done, checks("failed"), minutesAgo: 1)
        let cantRun = worker(.done, checks("error"), minutesAgo: 1)
        let approval = worker(.done, checks("approval"), minutesAgo: 1)
        let sorted = rows([plain, passed, failed, cantRun, approval])
        XCTAssertEqual(sorted.first?.paneID, approval.paneID)
        XCTAssertEqual(sorted.first?.bucket, .approval)
        XCTAssertEqual(Set(sorted[1...2].map(\.paneID)), [failed.paneID, cantRun.paneID])
        XCTAssertTrue(sorted[1...2].allSatisfy { $0.bucket == .failed })
        XCTAssertEqual(sorted[3...4].map(\.paneID), [plain.paneID, passed.paneID])
        // Its status still says it's done.
        XCTAssertTrue(D.statusText(sorted[0]).hasPrefix("Done"), D.statusText(sorted[0]))

        // Not while it works or asks: those say so themselves.
        XCTAssertEqual(rows([worker(.working, checks("failed"))])[0].bucket, .working)
        XCTAssertEqual(rows([worker(.ready, checks("failed"))])[0].bucket, .asking)
        // Running, passed, sent back or stopped: nothing for the person yet.
        for state in ["running", "passed", "fixing", "stopped"] {
            XCTAssertEqual(rows([worker(.done, checks(state, root: "/tmp/\(state)"))])[0].bucket, .done, state)
        }
        XCTAssertEqual(AgentInbox.headlessNeedsYou([plain, passed, failed, cantRun, approval]), 3)
    }

    func testAFailureAnotherWorkerIsFixingDoesNotSortUp() {
        let fixer = worker(.working, checks("fixing", root: "/tmp/shared"))
        let other = worker(.done, checks("failed", root: "/tmp/shared"))
        let elsewhere = worker(.done, checks("failed", root: "/tmp/other"))
        let sorted = rows([fixer, other, elsewhere])
        XCTAssertEqual(sorted.first { $0.paneID == other.paneID }?.bucket, .done)
        XCTAssertEqual(sorted.first { $0.paneID == elsewhere.paneID }?.bucket, .failed)
        XCTAssertEqual(AgentInbox.headlessNeedsYou([fixer, other, elsewhere]), 1)

        // Checked again there: the same.
        let rerun = worker(.working, checks("running", root: "/tmp/shared"))
        XCTAssertEqual(rows([rerun, other]).first { $0.paneID == other.paneID }?.bucket, .done)
        // Can't run, or needs approval: those need the person whoever else is there.
        let cantRun = worker(.done, checks("error", root: "/tmp/shared"))
        XCTAssertEqual(rows([fixer, cantRun]).first { $0.paneID == cantRun.paneID }?.bucket, .failed)
    }
}
