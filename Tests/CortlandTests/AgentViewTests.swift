import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// The Agents inbox's agent view, against a real cortlandd: a headless worker
/// shown in a tab of its own, attached with keepHeadless; leaving it detaches
/// and the worker goes on headless; Keep as tab makes it an ordinary tab.
extension DaemonReattachTests {
    /// A worker running with no pane, as `task spawn --headless` leaves it.
    private func spawnHeadlessWorker(_ id: String, paneID: UUID) throws -> HeadlessWorker {
        let client = try client()
        try client.send(.spawn(SpawnRequest(
            sessionId: id, program: "/bin/sh", cwd: root.path,
            env: ["PATH=/usr/bin:/bin", "PS1=ready> ", "HISTFILE="], replaceEnv: true, cols: 100, rows: 30,
            meta: ["headless": .bool(true), "paneId": .string(paneID.uuidString.lowercased())]
        )))
        _ = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        try client.output(containing: "ready> ")
        client.close()
        waitUntil("it runs with no pane") { self.session(id).map { !$0.attached && $0.busy == false } == true }
        return HeadlessWorker(paneID: paneID, sessionID: id, cwd: root.path)
    }

    /// A window whose first tab runs in the app, so the agent view's is the
    /// only session it attaches to.
    private func launchWithAppTab(restore: Bool = false) -> Window {
        let launcher = DaemonPty.launcher
        DaemonPty.launcher = nil
        var config = Config()
        config.behavior.restoreSession = restore
        let window = launch(config: config)
        DaemonPty.launcher = launcher
        return window
    }

    private func isHeadless(_ id: String) -> Bool { session(id)?.meta?["headless"]?.boolValue == true }

    func testTheAgentViewAttachesWithKeepHeadlessAndLeavingItDetaches() throws {
        try startDaemon()
        let paneID = UUID()
        let worker = try spawnHeadlessWorker("w", paneID: paneID)
        let window = launchWithAppTab()
        let first = try XCTUnwrap(window.tabs.activeTab)

        window.tabs.showAgentView(worker, title: "tq.1 impl")
        let view = try XCTUnwrap(window.tabs.agentView)
        XCTAssertTrue(window.tabs.activeTab === view)
        XCTAssertEqual(window.tabs.tabs.count, 2)
        XCTAssertEqual(view.title, "tq.1 impl")
        XCTAssertEqual(view.panes.map(\.id), [paneID])
        XCTAssertEqual(window.tabs.agentViewPane, paneID)
        waitUntil("it attaches") { self.session("w")?.attached == true }
        XCTAssertTrue(isHeadless("w"), "keepHeadless leaves it headless")
        XCTAssertNil(window.tabs.splitController(forTab: view.id)?.splitPane(direction: .horizontal),
                     "the agent view takes no splits")

        // Another tab: the view closes, its pane detaches, the worker runs on.
        window.tabs.switchToTab(index: 0)
        XCTAssertNil(window.tabs.agentView)
        XCTAssertEqual(window.tabs.tabs.map(\.id), [first.id])
        waitUntil("it detaches") { self.session("w")?.attached == false }
        XCTAssertTrue(isHeadless("w"))
        XCTAssertEqual(session("w")?.exited, false)
    }

    func testClosingTheAgentViewGoesBackToTheTabItCameFrom() throws {
        try startDaemon()
        let worker = try spawnHeadlessWorker("w", paneID: UUID())
        let window = launchWithAppTab()
        let launcher = DaemonPty.launcher
        DaemonPty.launcher = nil
        window.tabs.createNewTab()
        DaemonPty.launcher = launcher
        window.tabs.switchToTab(index: 0)
        let from = try XCTUnwrap(window.tabs.activeTab)

        window.tabs.showAgentView(worker, title: "w")
        waitUntil("it attaches") { self.session("w")?.attached == true }
        let view = try XCTUnwrap(window.tabs.agentView)
        // Its tab's close (Cmd+W, the tab's X) detaches rather than ends it.
        window.tabs.closeTab(index: try XCTUnwrap(window.tabs.tabs.firstIndex { $0 === view }))
        XCTAssertNil(window.tabs.agentView)
        XCTAssertTrue(window.tabs.activeTab === from)
        XCTAssertEqual(window.tabs.tabs.count, 2)
        waitUntil("it detaches") { self.session("w")?.attached == false }
        XCTAssertTrue(isHeadless("w"))
        XCTAssertEqual(session("w")?.exited, false)

        // One view at a time: another worker's takes its place.
        let other = try spawnHeadlessWorker("v", paneID: UUID())
        window.tabs.showAgentView(worker, title: "w")
        waitUntil("it attaches") { self.session("w")?.attached == true }
        window.tabs.showAgentView(other, title: "v")
        XCTAssertEqual(window.tabs.tabs.filter(\.isAgentView).count, 1)
        XCTAssertEqual(window.tabs.agentView?.title, "v")
        waitUntil("the first detaches, the second attaches") {
            self.session("w")?.attached == false && self.session("v")?.attached == true
        }
        window.tabs.closeAgentView()
        XCTAssertTrue(window.tabs.activeTab === from, "back where the first view came from")
    }

    func testKeepAsTabMakesItAnOrdinaryTab() throws {
        try startDaemon()
        let paneID = UUID()
        let worker = try spawnHeadlessWorker("w", paneID: paneID)
        let window = launchWithAppTab()
        window.tabs.showAgentView(worker, title: "tq.1 impl")
        waitUntil("it attaches") { self.session("w")?.attached == true }

        // The bar above it says what it is; its Keep as tab button keeps it.
        let bar = try XCTUnwrap(window.host.tabContentView.subviews.compactMap { $0 as? AgentViewBar }.first)
        XCTAssertEqual(bar.text, "tq.1 impl · no pane, shown here until you leave it")
        bar.keepButton.performClick(nil)
        XCTAssertNil(window.tabs.agentView)
        XCTAssertNil(bar.superview)
        XCTAssertEqual(window.tabs.tabs.count, 2)
        let kept = try XCTUnwrap(window.tabs.activeTab)
        XCTAssertFalse(kept.isAgentView)
        XCTAssertEqual(kept.title, "tq.1 impl")
        XCTAssertEqual(kept.panes.map(\.id), [paneID])
        waitUntil("an attach without keepHeadless: no longer headless") {
            self.session("w").map { $0.attached && $0.meta?["headless"]?.boolValue != true } == true
        }
        waitUntil("the tab has the session") { kept.panes.first?.terminalViewController?.daemonSessionID == "w" }
        XCTAssertEqual(savedPanes().compactMap(\.session?.id), ["w"], "an ordinary tab is saved")
        XCTAssertNotNil(window.tabs.splitController(forTab: kept.id)?.splitPane(direction: .horizontal),
                        "and takes splits")
    }

    func testKeepAsTabFromTheInboxWithNoViewOpen() throws {
        try startDaemon()
        let worker = try spawnHeadlessWorker("w", paneID: UUID())
        let window = launchWithAppTab()
        window.tabs.keepAsTab(worker, title: "tq.1 impl")
        XCTAssertEqual(window.tabs.tabs.count, 2)
        XCTAssertFalse(window.tabs.activeTab?.isAgentView ?? true)
        waitUntil("attached, no longer headless") {
            self.session("w").map { $0.attached && $0.meta?["headless"]?.boolValue != true } == true
        }
    }

    func testTheAgentViewIsNeverSavedOrReopened() throws {
        try startDaemon()
        let worker = try spawnHeadlessWorker("w", paneID: UUID())
        let window = launchWithAppTab()
        window.tabs.showAgentView(worker, title: "w")
        waitUntil("it attaches") { self.session("w")?.attached == true }
        window.tabs.saveSession()
        let saved = try XCTUnwrap(SessionStore.load(from: sessionFile))
        XCTAssertEqual(saved.tabs.count, 1)
        XCTAssertEqual(saved.activeTabIndex, 0)
        XCTAssertFalse(saved.tabs.flatMap(\.panes).contains { $0.session?.id == "w" })

        // Quitting and keeping the sessions leaves its worker running headless.
        window.tabs.keepsSessionsOnQuit = true
        postQuit()
        waitUntil("it detaches") { self.session("w")?.attached == false }
        XCTAssertTrue(isHeadless("w"))
        XCTAssertEqual(session("w")?.exited, false)

        // The next launch reopens neither the view nor its session.
        let next = launchWithAppTab(restore: true)
        next.tabs.reopenLostSessions()
        pause(0.8)
        XCTAssertFalse(next.panes.contains { $0.terminalViewController?.daemonSessionID == "w" })
        XCTAssertNil(next.tabs.agentView)
        XCTAssertEqual(session("w")?.attached, false)
    }

    func testEndingTheSessionsOnQuitEndsTheAgentViewsWorker() throws {
        try startDaemon()
        let worker = try spawnHeadlessWorker("w", paneID: UUID())
        let window = launchWithAppTab()
        window.tabs.showAgentView(worker, title: "w")
        waitUntil("it attaches") { self.session("w")?.attached == true }
        window.tabs.keepsSessionsOnQuit = false
        postQuit()
        waitUntilNoSessions()
    }
}
