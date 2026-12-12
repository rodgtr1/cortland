import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandTelemetryCore
import Darwin
import XCTest
@testable import Cortland

/// Closing a task's worker that is alone in its tab, as workers are after the
/// app is reopened: real tabs and a real cortlandd, on temporary sockets.
@MainActor
final class CloseLoneWorkerTests: XCTestCase {
    private final class Host: TabHost, AutomationHost {
        let tabContentView = NSView()
        let tabConfig = Config()
        var tabs: TabController!
        var closesPanes = true

        func reloadTabBar() {}
        func syncSidebarToActiveTab() {}
        func refreshAgentsBadge() {}
        func updateSidebarDirectory(_ path: String) {}
        func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool {
            XCTFail("asked")
            return false
        }

        var automationTabs: [TabModel] { tabs.tabs }
        var activeAutomationTabID: UUID? { tabs.activeTab?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { tabs.splitController(forTab: tabID) }
        func automationCreateNewTab(workingDirectory: String?) -> Bool { false }
        func automationClosePane(_ pane: PaneModel) {
            if closesPanes { tabs.closePanes([pane]) }
        }
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T?
    }

    private var root: URL!
    private var daemon: Process!
    private var host: Host!
    private var coordinator: AutomationCoordinator!
    private var ownsTasks = true
    private let taskID = "tabcd"

    private var tabs: TabController { host.tabs }
    private var socketPath: String { root.appendingPathComponent("run/d.sock").path }
    private var controlPath: String { root.appendingPathComponent("run/c.sock").path }

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/private/tmp/cortland-lw-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("config.toml").path
        try "[approval]\nmode = \"ask\"\n".write(toFile: config, atomically: true, encoding: .utf8)
        let launcher = DaemonLauncher(
            socketPath: socketPath,
            binaryPath: Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd").path,
            environment: ["HOME": root.path, "PATH": "/usr/bin:/bin"],
            controlSocketPath: controlPath, configPath: config
        )
        DaemonPty.launcher = launcher
        daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: launcher.binaryPath)
        daemon.arguments = ["--socket", socketPath, "--control-socket", controlPath, "--config", config]
        daemon.environment = launcher.environment
        daemon.currentDirectoryURL = root
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        waitUntil("cortlandd listens") {
            DaemonSocket.isControlSocketAlive(self.socketPath) && DaemonSocket.isControlSocketAlive(self.controlPath)
        }
        host = Host()
        host.tabs = TabController(host: host, sessionFile: root.appendingPathComponent("session.json"))
        coordinator = AutomationCoordinator(host: host)
    }

    override func tearDown() async throws {
        coordinator.detachDaemonControlClient()
        DaemonConnection.killAll(timeout: 3)
        tabs.tabs.flatMap(\.panes).forEach { $0.shutdown() }
        coordinator = nil
        host = nil
        DaemonPty.launcher = nil
        if daemon.isRunning {
            daemon.terminate()
            daemon.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date() + 10
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertTrue(condition(), what, line: line)
    }

    /// A tab with one pane, running in cortlandd.
    private func openTab() throws -> PaneModel {
        XCTAssertTrue(tabs.createNewTab(workingDirectory: root.path, command: ["/bin/sleep", "1000"]))
        let pane = try XCTUnwrap(tabs.activeTab?.activePane)
        waitUntil("it runs in cortlandd") { pane.terminalViewController?.savedSession != nil }
        return pane
    }

    /// A task with one worker, owned by cortlandd, or by the window.
    private func startTask(lead: UUID, worker: UUID, inDaemon: Bool = true) throws {
        ownsTasks = inDaemon
        let task = TaskBoard.Task(
            id: taskID, title: "T", request: "Do it", leadPane: lead,
            file: root.appendingPathComponent("\(taskID).md").path, created: Date(),
            workers: [TaskBoard.Worker(id: "\(taskID).1", paneID: worker, role: "impl", part: "p", doneWhen: "",
                                       command: "sleep", status: "working")],
            nextWorker: 2
        )
        guard inDaemon else {
            coordinator.desk.tasks[taskID] = task
            coordinator.desk.parentOf[worker] = lead
            return
        }
        let json = try JSONDecoder().decode(JSONValue.self, from: XCTUnwrap(TaskBoard.encodeJSON(task)))
        let client = DaemonControlClient()
        XCTAssertTrue(client.attach(
            launcher: try XCTUnwrap(DaemonPty.launcher), controlSocketPath: controlPath,
            configPath: root.appendingPathComponent("config.toml").path, initialTasks: [json],
            initialParentOf: [worker.uuidString.lowercased(): lead.uuidString.lowercased()]
        ), client.lastError ?? "")
        coordinator.attachDaemonControlClient(client) {}
        XCTAssertTrue(coordinator.isDaemonOwnedTask(taskID))
    }

    /// What cortland-ctl gets back, from whichever owns the task.
    private func send(_ request: [String: Any], line: UInt = #line) throws -> [String: Any] {
        let reply = Box<Data>()
        if ownsTasks {
            let fd = try DaemonSocket.connect(controlPath)
            let data = try JSONSerialization.data(withJSONObject: request) + Data("\n".utf8)
            // The window answers on this thread.
            DispatchQueue.global().async {
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try? handle.write(contentsOf: data)
                let answer = try? handle.readToEnd()
                DispatchQueue.main.async { reply.value = answer ?? Data() }
            }
        } else {
            let data = try JSONSerialization.data(withJSONObject: request)
            guard case .command(let command) = IPCCommandType.parse(try JSONDecoder().decode(IPCCommand.self, from: data)) else {
                XCTFail("not a command", line: line)
                return [:]
            }
            coordinator.ipcServer(IPCServer.shared, didReceiveCommand: command, onClientDisconnect: { _ in }) {
                reply.value = try? JSONEncoder().encode($0)
            }
        }
        waitUntil("a reply", line: line) { reply.value != nil }
        let object = try JSONSerialization.jsonObject(with: XCTUnwrap(reply.value))
        return try XCTUnwrap(object as? [String: Any])
    }

    private func close(_ worker: String? = nil) throws -> [String: Any] {
        try send(["action": "task_close", "pane_id": worker ?? "\(taskID).1"])
    }

    private func sessionIDs() throws -> Set<String> {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.list)
        return Set(try client.next { if case .sessionList(let list) = $0 { return list.sessions } else { return nil } }.map(\.sessionId))
    }

    private func id(_ pane: PaneModel) -> String { pane.id.uuidString.lowercased() }

    private func assertOK(_ reply: [String: Any], line: UInt = #line) {
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)", line: line)
    }

    private func isOpen(_ pane: PaneModel) -> Bool { tabs.tabs.contains { $0.panes.contains(pane) } }

    /// Closes the worker's tab, beside the tab being looked at.
    private func checkLoneWorkerCloses(inDaemon: Bool, _ request: [String: Any], line: UInt = #line) throws {
        let worker = try openTab()
        let lead = try openTab()
        let other = try openTab()
        tabs.switchToTab(index: 1)
        let pid = try XCTUnwrap(worker.terminalViewController?.shellProcessID)
        try startTask(lead: lead.id, worker: worker.id, inDaemon: inDaemon)

        assertOK(try send(request, line: line), line: line)
        waitUntil("the worker's tab closes", line: line) { !self.isOpen(worker) }
        waitUntil("its session ends", line: line) { (try? self.sessionIDs()) == [self.id(lead), self.id(other)] }
        waitUntil("its program ends", line: line) { kill(pid, 0) != 0 && errno == ESRCH }
        XCTAssertEqual(tabs.tabs.map(\.panes), [[lead], [other]], line: line)
        XCTAssertEqual(tabs.activeTab?.panes, [lead], "the tab looked at stays", line: line)
        XCTAssertTrue(tabs.currentSplitController === tabs.splitController(forTab: tabs.tabs[0].id), line: line)

        let events = try send(["action": "wait_children", "pane_id": id(lead), "timeout_ms": 3000], line: line)
        let types = ((events["result"] as? [String: Any])?["events"] as? [[String: Any]])?.map { $0["type"] as? String }
        XCTAssertEqual(types, ["closed"], "\(events)", line: line)
    }

    private func checkOnlyTabCloses(_ request: [String: Any], inDaemon: Bool = true, line: UInt = #line) throws {
        let worker = try openTab()
        try startTask(lead: UUID(), worker: worker.id, inDaemon: inDaemon)
        assertOK(try send(request, line: line), line: line)
        waitUntil("the worker's tab closes", line: line) { !self.isOpen(worker) }
        waitUntil("its session ends", line: line) { (try? self.sessionIDs().contains(self.id(worker))) == false }
        XCTAssertEqual(tabs.tabs.count, 1, "a new tab takes its place", line: line)
        XCTAssertEqual(tabs.activeTab?.panes.count, 1, line: line)
    }

    private var closeRequest: [String: Any] { ["action": "task_close", "pane_id": "\(taskID).1"] }
    private var doneRequest: [String: Any] { ["action": "task_done", "task": taskID] }

    // MARK: - A worker alone in its tab

    func testTaskCloseClosesALoneWorker() throws {
        try checkLoneWorkerCloses(inDaemon: true, closeRequest)
    }

    func testTaskDoneClosesALoneWorker() throws {
        try checkLoneWorkerCloses(inDaemon: true, doneRequest)
    }

    func testTheWindowsTaskCloseClosesALoneWorker() throws {
        try checkLoneWorkerCloses(inDaemon: false, closeRequest)
    }

    func testTheWindowsTaskDoneClosesALoneWorker() throws {
        try checkLoneWorkerCloses(inDaemon: false, doneRequest)
    }

    /// A changes pane in its own tab, following `paneID`'s turns, or no one's.
    private func openChangesTab(following paneID: UUID?) -> PaneModel {
        let pane = PaneFactory.uncommittedChangesPane(repositoryPath: root.path)
        if let paneID { pane.uncommittedChangesViewController?.showTurn(following: paneID) }
        let tab = TabModel()
        tab.panes = [pane]
        tab.activePaneIndex = 0
        XCTAssertTrue(tabs.installTab(tab, activate: false))
        return pane
    }

    func testTaskCloseTakesTheChangesFollowingTheWorker() throws {
        let worker = try openTab()
        let lead = try openTab()
        let following = openChangesTab(following: worker.id)
        let withComments = openChangesTab(following: worker.id)
        withComments.uncommittedChangesViewController?._setTestComments([ChangesComments.Comment(
            id: UUID(), path: "a.txt", text: "hm", lines: [], location: nil, anchor: .pending
        )])
        let unbound = openChangesTab(following: nil)
        let other = openChangesTab(following: lead.id)
        try startTask(lead: lead.id, worker: worker.id)

        assertOK(try close())
        waitUntil("the worker's tab closes") { !self.isOpen(worker) }
        waitUntil("the changes following it close") { !self.isOpen(following) }
        XCTAssertTrue(isOpen(withComments), "unsent comments keep it")
        XCTAssertTrue(isOpen(unbound), "the person's own changes pane stays")
        XCTAssertTrue(isOpen(other), "another pane's stays")
    }

    func testTaskCloseWhenTheWorkersTabIsTheOnlyOne() throws {
        try checkOnlyTabCloses(closeRequest)
    }

    func testTaskDoneWhenTheWorkersTabIsTheOnlyOne() throws {
        try checkOnlyTabCloses(doneRequest)
    }

    func testTheWindowsTaskCloseWhenTheWorkersTabIsTheOnlyOne() throws {
        try checkOnlyTabCloses(closeRequest, inDaemon: false)
    }

    // MARK: - Errors, and what stays the same

    private func checkCloseFails(inDaemon: Bool) throws {
        let worker = try openTab()
        try startTask(lead: UUID(), worker: worker.id, inDaemon: inDaemon)
        host.closesPanes = false
        let reply = try close()
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertEqual(reply["error"] as? String, "Cortland couldn't close the worker's pane")
        XCTAssertTrue(isOpen(worker))
        XCTAssertEqual(try sessionIDs(), [id(worker)])
    }

    func testTaskCloseFailsWhenTheWindowCannotCloseThePane() throws {
        try checkCloseFails(inDaemon: true)
    }

    func testTheWindowsTaskCloseFailsWhenItCannotCloseThePane() throws {
        try checkCloseFails(inDaemon: false)
    }

    func testPaneCloseStillRefusesALonePane() throws {
        let worker = try openTab()
        _ = try openTab()
        try startTask(lead: UUID(), worker: worker.id)
        let reply = try send(["action": "pane_close", "pane_id": id(worker)])
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertEqual(reply["error"] as? String, "Pane not found or cannot close the last pane")
        XCTAssertTrue(isOpen(worker))
        XCTAssertTrue(try sessionIDs().contains(id(worker)))
    }

    func testAWorkerInASplitClosesOnlyItsPane() throws {
        let lead = try openTab()
        let worker = PaneModel()
        worker.createTerminalViewController(config: Config(), initialDirectory: root.path, command: ["/bin/sleep", "1000"])
        let split = try XCTUnwrap(tabs.currentSplitController)
        XCTAssertNotNil(split.splitPane(direction: .horizontal, targetPaneID: lead.id, focus: false, pane: worker))
        waitUntil("it runs in cortlandd") { worker.terminalViewController?.savedSession != nil }
        try startTask(lead: lead.id, worker: worker.id)
        assertOK(try close())
        XCTAssertEqual(tabs.tabs.map(\.panes), [[lead]])
        waitUntil("its session ends") { (try? self.sessionIDs()) == [self.id(lead)] }
    }

    func testTaskCloseIsOKWhenThePaneIsAlreadyGone() throws {
        _ = try openTab()
        let gone = UUID()
        try startTask(lead: UUID(), worker: gone)
        assertOK(try close(gone.uuidString.lowercased()))
        XCTAssertEqual(tabs.tabs.count, 1)
    }
}
