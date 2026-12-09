import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// Workers cortlandd runs with no pane: the window's list of them, kept from
/// the attach snapshot and state events, and their rows in the Agents inbox.
@MainActor
final class HeadlessWorkersTests: XCTestCase {
    typealias D = AgentDashboardViewController

    private let paneA = UUID()
    private let paneB = UUID()

    private func id(_ pane: UUID) -> JSONValue { .string(pane.uuidString.lowercased()) }

    private func opened(_ session: String, _ pane: UUID, headless: Bool = true, name: String = "") -> [String: JSONValue] {
        var meta: [String: JSONValue] = ["paneId": id(pane), "cwd": .string("/tmp/proj"), "argv": .array([.string("claude")])]
        if headless { meta["headless"] = .bool(true) }
        if !name.isEmpty { meta["name"] = .string(name) }
        return ["kind": .string("session_opened"), "sessionId": .string(session), "paneId": id(pane), "meta": .object(meta)]
    }

    private func snapshotEntry(_ pane: UUID, headless: Bool = true, state: String = "working",
                               exited: Bool = false) -> JSONValue {
        var entry: [String: JSONValue] = [
            "paneId": id(pane), "state": .string(state), "changedAtMs": .number(1_000_000),
        ]
        if headless {
            entry["headless"] = .bool(true)
            entry["meta"] = .object(["paneId": id(pane), "headless": .bool(true), "cwd": .string("/tmp/proj"),
                                     "worktreeBranch": .string("feature")])
        }
        if exited { entry["exited"] = .bool(true) }
        return .object(entry)
    }

    // MARK: - The list

    func testSessionOpenedWithMetaHeadlessAddsOneAndExitingTakesItAway() throws {
        var list = HeadlessWorkers()
        XCTAssertFalse(list.apply(opened("s1", paneA, headless: false)), "a session with a pane isn't one")
        XCTAssertTrue(list.apply(opened("s1", paneA, name: "builder")))
        XCTAssertTrue(list.apply(opened("s2", paneB)))
        XCTAssertEqual(list.all.map(\.paneID), [paneA, paneB])
        let worker = try XCTUnwrap(list[paneA])
        XCTAssertEqual(worker.sessionID, "s1")
        XCTAssertEqual(worker.name, "builder")
        XCTAssertEqual(worker.cwd, "/tmp/proj")
        XCTAssertTrue(worker.isCommand)

        XCTAssertTrue(list.apply(["kind": .string("session_exited"), "sessionId": .string("s1"), "paneId": id(paneA),
                                  "exitCode": .number(0)]))
        XCTAssertEqual(list.all.map(\.paneID), [paneB])
        XCTAssertTrue(list.apply(["kind": .string("session_closed"), "sessionId": .string("s2"), "paneId": id(paneB)]))
        XCTAssertTrue(list.all.isEmpty)
        XCTAssertFalse(list.apply(["kind": .string("session_exited"), "sessionId": .string("s9")]))
    }

    func testAgentStateAndRenameUpdateIt() throws {
        var list = HeadlessWorkers()
        _ = list.apply(opened("s1", paneA))
        XCTAssertTrue(list.apply(["kind": .string("agent_state"), "sessionId": .string("s1"), "paneId": id(paneA),
                                  "agentState": .object(["state": .string("ready"), "changedAtMs": .number(2_000_000)])]))
        XCTAssertEqual(list[paneA]?.state, .ready)
        XCTAssertEqual(list[paneA]?.stateChangedAt, Date(timeIntervalSince1970: 2000))
        XCTAssertTrue(list.apply(["kind": .string("pane_renamed"), "paneId": id(paneA), "name": .string("fixer")]))
        XCTAssertEqual(list[paneA]?.name, "fixer")
        XCTAssertFalse(list.apply(["kind": .string("agent_state"), "paneId": id(paneB),
                                   "agentState": .object(["state": .string("done")])]),
                       "not one of them")
    }

    func testTheAttachSnapshotReplacesTheList() throws {
        var list = HeadlessWorkers()
        _ = list.apply(opened("old", paneB))
        let here = UUID()
        list.load(sessions: [
            "s1": snapshotEntry(paneA),
            "s2": snapshotEntry(UUID(), headless: false),
            "s3": snapshotEntry(UUID(), exited: true),
            "s4": snapshotEntry(here),
        ], here: [here])
        XCTAssertEqual(list.all.map(\.paneID), [paneA], "only live headless sessions with no pane here")
        let worker = try XCTUnwrap(list[paneA])
        XCTAssertEqual(worker.sessionID, "s1")
        XCTAssertEqual(worker.state, .working)
        XCTAssertEqual(worker.branch, "feature")
        XCTAssertEqual(worker.stateChangedAt, Date(timeIntervalSince1970: 1000))

        list.remove(paneID: paneA)
        XCTAssertTrue(list.all.isEmpty)
    }

    // MARK: - Rows

    func testAHeadlessWorkerHasARowWithAHollowDotUnderItsLead() throws {
        let tab = TabModel()
        let lead = try XCTUnwrap(tab.panes.first)
        var worker = HeadlessWorker(paneID: paneA, sessionID: "s1", cwd: "/tmp/proj", branch: "feature")
        worker.state = .ready
        tab.task = TabTaskSummary(id: "tq", title: "Inbox", leadPane: lead.id, workers: [
            .init(id: "tq.1", role: "impl", status: "working", tone: .active, paneID: paneA, lastReply: "on it"),
        ])
        let rows = AgentInbox.sort(D.rows(tabs: [tab], held: [], files: TurnChangedFilesStore(),
                                          headless: [D.HeadlessEntry(worker: worker, viewing: true)]))
        XCTAssertEqual(rows.map(\.paneID), [lead.id, paneA])
        let row = rows[1]
        XCTAssertTrue(row.headless)
        XCTAssertEqual(row.parentPane, lead.id)
        XCTAssertEqual(row.depth, 1)
        XCTAssertEqual(row.title, "impl")
        XCTAssertEqual(row.bucket, .asking)
        XCTAssertEqual(row.branch, "feature")
        XCTAssertEqual(row.repo, "proj")
        XCTAssertEqual(row.lastReply, "on it")
        XCTAssertTrue(row.isActive, "the agent view shows it")
        XCTAssertEqual(D.dotText(row), "○")
        XCTAssertEqual(D.dotText(rows[0]), "●")
        XCTAssertFalse(rows[0].headless)
    }

    private final class Inbox: AgentDashboardDelegate {
        var tabs: [TabModel] = []
        var headless: [D.HeadlessEntry] = []
        var opened: [(UUID, String, Bool)] = []
        var focused: [UUID] = []
        var viewOpen = false
        func agentDashboardTabs(_ dashboard: D) -> [TabModel] { tabs }
        func agentDashboard(_ dashboard: D, didSelectPane paneID: UUID) { focused.append(paneID) }
        func agentDashboard(_ dashboard: D, didRequestTurnChangesIn repositoryPath: String,
                            followingPane paneID: UUID, focusedFilePath: String?) {}
        func agentDashboardHeadless(_ dashboard: D) -> [D.HeadlessEntry] { headless }
        func agentDashboard(_ dashboard: D, didOpenHeadless paneID: UUID, title: String, keep: Bool) {
            opened.append((paneID, title, keep))
        }
        func agentDashboardCloseAgentView(_ dashboard: D) -> Bool {
            defer { viewOpen = false }
            return viewOpen
        }
    }

    /// Return on a headless worker's row shows it in the agent view,
    /// Cmd+Return keeps it in a tab, and Esc closes the view.
    func testTheInboxKeysOpenKeepAndClose() throws {
        let inbox = Inbox()
        inbox.headless = [D.HeadlessEntry(worker: HeadlessWorker(paneID: paneA, sessionID: "s1", name: "builder"))]
        let dashboard = D()
        dashboard.delegate = inbox
        _ = dashboard.view
        dashboard.reload()
        func table(_ view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(table).first
        }
        let tableView = try XCTUnwrap(table(dashboard.view))
        XCTAssertEqual(tableView.numberOfRows, 1)
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters,
                             isARepeat: false, keyCode: code)!
        }
        tableView.keyDown(with: key(36, "\r"))
        tableView.keyDown(with: key(36, "\r", .command))
        XCTAssertEqual(inbox.opened.map(\.0), [paneA, paneA])
        XCTAssertEqual(inbox.opened.map(\.1), ["builder", "builder"])
        XCTAssertEqual(inbox.opened.map(\.2), [false, true])
        XCTAssertTrue(inbox.focused.isEmpty)

        inbox.viewOpen = true
        tableView.keyDown(with: key(53, "\u{1b}"))
        XCTAssertFalse(inbox.viewOpen, "Esc closed the agent view")
    }

    func testAWorkerWhosePaneIsInATabIsListedOnce() throws {
        let tab = TabModel()
        let pane = try XCTUnwrap(tab.panes.first)
        tab.task = TabTaskSummary(id: "tq", title: "", leadPane: pane.id, workers: [])
        let rows = D.rows(tabs: [tab], held: [], files: TurnChangedFilesStore(),
                          headless: [D.HeadlessEntry(worker: HeadlessWorker(paneID: pane.id, sessionID: "s1"))])
        XCTAssertEqual(rows.count, 1)
        XCTAssertFalse(rows[0].headless)
    }
}
