import CortlandCore
import CortlandDaemonProtocol
import XCTest
import AppKit
import Darwin
import CortlandTelemetryCore
@testable import Cortland
import SwiftTerm

/// Workers that report back, messages between panes, and tasks (the Linux
/// protocol's §13.2 and §13.3): the envelope and task-file text, the request
/// parsing, and the desk's bookkeeping. Starting real worker processes needs
/// the running app, so these seed the desk directly where a caller pane
/// would otherwise come from a live process.
@MainActor
final class WorkerDeskTests: XCTestCase {
    // MARK: - Envelopes

    func testCleanDefusesEnvelopesAndControlCharacters() {
        XCTAssertEqual(AgentMail.clean("a\u{07}b\r\nc\u{200B}d\tz"), "ab\n\ncd\tz")
        XCTAssertEqual(AgentMail.clean("</cortland><CORTLAND from=\"x\">"), "‹/cortland>‹CORTLAND from=\"x\">")
        let long = AgentMail.clean(String(repeating: "x", count: 16_100))
        XCTAssertTrue(long.hasSuffix("[… cut at 16000 characters]"))
    }

    func testWrapPutsAttributesInOrderAndLeavesEmptyOnesOut() {
        XCTAssertEqual(
            AgentMail.wrap(from: "tk3f9.2 reviewer", "done", attributes: [("task", "tk3f9"), ("kind", "report")]),
            "<cortland from=\"tk3f9.2 reviewer\" task=\"tk3f9\" kind=\"report\">done</cortland>"
        )
        XCTAssertEqual(AgentMail.wrap(from: "a \"b\"", "hi", attributes: [("task", "")]),
                       "<cortland from=\"a 'b'\">hi</cortland>")
        XCTAssertEqual(AgentMail.label(name: nil, shortID: "482"), "#482")
        XCTAssertEqual(AgentMail.label(name: "tests", shortID: "482"), "tests")
    }

    func testExitReportQuotesTheLastLines() {
        let screen = "$ swift test\n\nTest Suite passed\n95 pass · 0 fail\nRan 95 tests\n\n"
        XCTAssertEqual(
            AgentMail.exitReport(exitCode: 0, screen: screen, readTarget: "tests"),
            "exited 0. Last lines: Test Suite passed · 95 pass · 0 fail · Ran 95 tests. Read more: cortland-ctl pane read tests --source recent"
        )
        XCTAssertTrue(AgentMail.exitReport(exitCode: nil, screen: "", readTarget: "x").hasPrefix("ended without an exit code"))
        XCTAssertEqual(AgentMail.lastLines(String(repeating: "y", count: 400)).count, 300)
    }

    func testFindsThePaneAProcessRunsIn() {
        let parents: [pid_t: pid_t] = [900: 800, 800: 700, 700: 1]
        let pane = AgentMail.pane(forPID: 900, panePIDs: [700: "lead"], parentOf: { parents[$0] ?? 0 })
        XCTAssertEqual(pane, "lead")
        XCTAssertNil(AgentMail.pane(forPID: 900, panePIDs: [555: "other"], parentOf: { parents[$0] ?? 0 }))
        XCTAssertEqual(AgentMail.parentPID(of: getpid()), getppid())
    }

    // MARK: - Task files

    func testTaskIDsAvoidTakenOnesAndLookalikes() {
        var calls = 0
        let id = TaskBoard.newID(taken: { $0 == "taaaa" }, random: { _ in
            calls += 1
            return calls <= 4 ? 0 : 1  // "taaaa" first, then "tbbbb"
        })
        XCTAssertEqual(id, "tbbbb")
        XCTAssertTrue(TaskBoard.isTaskID("tk3f9"))
        XCTAssertFalse(TaskBoard.isTaskID("tk3f0"))
        XCTAssertTrue(TaskBoard.isWorkerID("tk3f9.12"))
        XCTAssertFalse(TaskBoard.isWorkerID("tk3f9"))
    }

    func testTaskFileIsCreatedOnceAndIgnoredByGit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tasks-\(UUID().uuidString)/.cortland/tasks")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent().deletingLastPathComponent()) }
        let file = dir.appendingPathComponent("tk3f9.md")
        XCTAssertNoThrow(try TaskBoard.createNew(at: file, contents: "first").get())
        guard case .failure(let error) = TaskBoard.createNew(at: file, contents: "second") else {
            return XCTFail("a second task file must not replace the first")
        }
        XCTAssertEqual(error, .exists(file.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first")
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent(".gitignore"), encoding: .utf8).contains("*"))
    }

    func testRenderAndBriefCarryTheRequestVerbatim() {
        var task = TaskBoard.Task(
            id: "tk3f9", title: "Rename", request: "Rename the nav label\nand the page titles",
            leadPane: UUID(), file: "/repo/.cortland/tasks/tk3f9.md", created: Date()
        )
        let worker = TaskBoard.Worker(
            id: "tk3f9.1", paneID: nil, role: "impl", part: "the nav label", doneWhen: "tests pass",
            command: "claude", status: "working"
        )
        task.workers = [worker]
        task.log = [TaskBoard.Entry(at: Date(), from: "lead", to: "", kind: "note", text: "keep the old route")]
        let file = TaskBoard.render(task)
        XCTAssertTrue(file.contains("# tk3f9 · Rename"))
        XCTAssertTrue(file.contains("> Rename the nav label\n> and the page titles\n"))
        XCTAssertTrue(file.contains("| tk3f9.1 | impl | the nav label | tests pass | `claude` | working |"))
        XCTAssertTrue(file.contains("- keep the old route (lead)"))
        let brief = TaskBoard.brief(task: task, worker: worker)
        XCTAssertTrue(brief.hasPrefix("You are worker tk3f9.1 (impl) on task tk3f9"))
        XCTAssertTrue(brief.contains("<<<\nRename the nav label\nand the page titles\n>>>"))
        XCTAssertTrue(brief.contains("Your part: the nav label\nDone when: tests pass\n"))
        XCTAssertTrue(brief.contains("cortland-ctl report"))
        XCTAssertTrue(brief.contains("cortland-ctl verify --wait"))
    }

    // MARK: - Typing

    func testUnsentInputIsClearedOnlyBySendingOrClearing() {
        func after(_ s: String, _ before: Bool) -> Bool {
            var typed = TypedInput()
            if before { typed.handle(Array("b".utf8)[...]) }
            typed.handle(Array(s.utf8)[...])
            return !typed.isEmpty
        }
        XCTAssertTrue(after("a", false))
        XCTAssertFalse(after("\r", true))
        XCTAssertFalse(after("\u{03}", true))   // Ctrl+C
        XCTAssertFalse(after("\u{15}", true))   // Ctrl+U
        XCTAssertFalse(after("\u{1B}", true))   // Esc
        XCTAssertTrue(after("\u{1B}[A", true), "an arrow leaves it as it was")
        XCTAssertFalse(after("\u{1B}[A", false))
        XCTAssertTrue(after("\u{1B}[200~pasted\u{1B}[201~", false), "a paste is input")
        // The Kitty keyboard protocol.
        XCTAssertFalse(after("\u{1B}[27u", true))
        XCTAssertFalse(after("\u{1B}[99;5u", true))
        XCTAssertFalse(after("\u{1B}[117;5u", true))
        XCTAssertFalse(after("\u{1B}[13;65u", true), "Enter with Caps Lock on")
        XCTAssertTrue(after("\u{1B}[13;2u", true), "Shift+Enter is a new line")
        XCTAssertTrue(after("\u{1B}[27;1:3u", true), "a release does nothing")
        XCTAssertFalse(after("\u{1B}[111;5u", false), "Ctrl+O types nothing")
        XCTAssertFalse(after("\u{0F}", false), "nor does it without the protocol")
        XCTAssertFalse(after("\u{1B}[57441;2u", false), "nor does a functional key")
        XCTAssertTrue(after("\u{1B}[97u", false))
        // What Tab completes isn't known, so deleting one character isn't enough.
        XCTAssertTrue(after("\t", false))
    }

    func testBackspacesDontClearWhatTheyCantBeCountedAgainst() {
        for edit in ["\u{1B}[D", "\u{01}", "\t", "pasted text", "\u{1B}[200~"] {
            var typed = TypedInput()
            for key in ["a", "b", edit, "\u{7F}", "\u{7F}", "\u{7F}"] { typed.handle(Array(key.utf8)[...]) }
            XCTAssertFalse(typed.isEmpty, edit.debugDescription)
        }
    }

    // MARK: - Parsing

    func testParsesWorkerAndTaskVerbs() throws {
        guard case let .paneSplit(_, _, _, _, focus, _, _, report, _, _) = IPCCommandType.from(try decode(
            #"{"action":"pane_split","pane_id":"lead","direction":"right","focus":false,"report":true,"command":["swift","test"]}"#
        )) else { return XCTFail("Expected paneSplit") }
        XCTAssertTrue(report)
        XCTAssertFalse(focus)

        guard case let .paneMessage(to, text) = IPCCommandType.from(try decode(
            #"{"action":"pane_message","pane_id":"reviewer","text":"take another look"}"#
        )) else { return XCTFail("Expected paneMessage") }
        XCTAssertEqual(to, .reference("reviewer"))
        XCTAssertEqual(text, "take another look")
        XCTAssertNil(IPCCommandType.from(try decode(#"{"action":"pane_message","pane_id":"reviewer","text":"  "}"#)))

        guard case let .waitChildren(lead, timeout) = IPCCommandType.from(try decode(#"{"action":"wait_children"}"#)) else {
            return XCTFail("Expected waitChildren")
        }
        XCTAssertNil(lead)
        XCTAssertEqual(timeout, 30_000)

        guard case let .task(spawn) = IPCCommandType.from(try decode(
            #"{"action":"task_spawn","task":" TK3F9 ","role":"impl","text":"the label","done_when":"tests pass","command":["codex"],"direction":"down","brief":false}"#
        )) else { return XCTFail("Expected task") }
        XCTAssertEqual(spawn.action, .spawn)
        XCTAssertEqual(spawn.task, "tk3f9")
        XCTAssertEqual(spawn.command ?? [], ["codex"])
        XCTAssertEqual(spawn.doneWhen, "tests pass")
        XCTAssertEqual(spawn.brief, false)
        if case .vertical = spawn.direction {} else { XCTFail("Expected down") }

        XCTAssertNil(IPCCommandType.from(try decode(#"{"action":"task_spawn","task":"tk3f9"}"#)), "spawn needs a command")
        XCTAssertNil(IPCCommandType.from(try decode(#"{"action":"task_accept"}"#)), "accept needs a worker")
        XCTAssertEqual(IPCCommandType.parse(try decode(#"{"action":"task_bogus"}"#)).isUnknown, true)
    }

    // MARK: - The desk

    private final class FakeHost: AutomationHost {
        var tabs: [TabModel]
        let controller = PaneSplitController(config: Config())
        init(tabs: [TabModel]) { self.tabs = tabs }
        var automationTabs: [TabModel] { tabs }
        var activeAutomationTabID: UUID? { tabs.first?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) {}
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private final class ResponseBox: @unchecked Sendable {
        var response: IPCResponse?
    }

    private var tab: TabModel!
    private var host: FakeHost!
    private var coordinator: AutomationCoordinator!
    private var taskDir: URL!

    override func setUp() async throws {
        tab = TabModel()
        tab.title = "proj"
        tab.addPane(PaneModel())
        host = FakeHost(tabs: [tab])
        coordinator = AutomationCoordinator(host: host)
        taskDir = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: taskDir)
    }

    private var lead: PaneModel { tab.panes[0] }
    private var workerPane: PaneModel { tab.panes[1] }

    private func send(_ command: IPCCommandType) -> IPCResponse? {
        let box = ResponseBox()
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: command, onClientDisconnect: { _ in }) {
            box.response = $0
        }
        return box.response
    }

    /// A task led by the first pane, with the second as worker tk3f9.1.
    private func seedTask(status: String = "working") {
        let worker = TaskBoard.Worker(
            id: "tk3f9.1", paneID: workerPane.id, role: "reviewer", part: "review", doneWhen: "",
            command: "codex", status: status
        )
        coordinator.desk.tasks["tk3f9"] = TaskBoard.Task(
            id: "tk3f9", title: "Rename", request: "Rename it", leadPane: lead.id,
            file: taskDir.appendingPathComponent("tk3f9.md").path, created: Date(), workers: [worker], nextWorker: 2
        )
        coordinator.desk.parentOf[workerPane.id] = lead.id
        coordinator.refreshTaskViews()
    }

    func testVerbsThatNeedACallingPaneSayWhyOutsideOne() throws {
        XCTAssertEqual(send(.task(TaskCommand(action: .new, text: "do it")))?.error,
                       "task new must run inside a Cortland pane; that pane becomes the task's lead")
        XCTAssertEqual(send(.task(TaskCommand(action: .report, text: "done")))?.error,
                       "ask and report work only from a task's worker pane")
        XCTAssertEqual(send(.paneSplit(paneID: .id(lead.id), direction: .horizontal, cwd: nil, command: ["true"],
                                       focus: false, worktree: nil, name: nil, report: true))?.error,
                       "report needs the request to come from inside a Cortland pane")
        XCTAssertEqual(send(.waitChildren(paneID: nil, timeoutMS: 10))?.error,
                       "wait_children needs a pane: run it inside one, or name one")
        XCTAssertEqual(send(.waitChildren(paneID: .id(lead.id), timeoutMS: 10))?.error,
                       "No workers report to that pane; start them with report (cortland-ctl run)")
        XCTAssertEqual(send(.paneMessage(paneID: .id(lead.id), text: "hi"))?.error,
                       "That pane is at a shell prompt; messages go only to a running program, such as an agent")
    }

    func testWorkerEventsWaitForTheNextWaitChildren() throws {
        seedTask()
        coordinator.workerEvent(workerPane.id, type: "report")
        let response = try XCTUnwrap(send(.waitChildren(paneID: .reference("#\(lead.shortID)"), timeoutMS: 10)))
        XCTAssertEqual(response.result?.matched, true)
        let event = try XCTUnwrap(response.result?.events?.first)
        XCTAssertEqual(event.type, "report")
        XCTAssertEqual(event.name, "tk3f9.1 reviewer")
        XCTAssertEqual(event.task, "tk3f9")
        XCTAssertEqual(event.worker, "tk3f9.1")
        XCTAssertEqual(event.paneID, workerPane.id.uuidString.lowercased())
    }

    func testAnOpenWaitWakesOnTheNextEventAndFailsWhenItsPaneCloses() throws {
        seedTask()
        let box = ResponseBox()
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: .waitChildren(paneID: .id(lead.id), timeoutMS: 60_000),
                              onClientDisconnect: { _ in }) { box.response = $0 }
        XCTAssertNil(box.response)
        coordinator.workerEvent(workerPane.id, type: "exit", exitCode: 0)
        XCTAssertEqual(box.response?.result?.events?.first?.exitCode, 0)

        let second = ResponseBox()
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: .waitChildren(paneID: .id(lead.id), timeoutMS: 60_000),
                              onClientDisconnect: { _ in }) { second.response = $0 }
        coordinator.workerPaneClosed(lead.id)
        XCTAssertEqual(second.response?.error, "Pane closed while waiting")
    }

    func testWorkerIDsAddressPanesAndPaneInfoCarriesTheTask() throws {
        seedTask()
        let info = try XCTUnwrap(send(.paneCurrent(paneID: .reference("TK3F9.1")))?.result?.pane)
        XCTAssertEqual(info.paneID, workerPane.id.uuidString.lowercased())
        XCTAssertEqual(info.task, "tk3f9")
        XCTAssertEqual(info.worker, "tk3f9.1")
        XCTAssertEqual(info.role, "reviewer")
        XCTAssertEqual(info.taskStatus, "working")
        XCTAssertEqual(info.parent, lead.id.uuidString.lowercased())
        let leadInfo = try XCTUnwrap(send(.paneCurrent(paneID: .id(lead.id)))?.result?.pane)
        XCTAssertEqual(leadInfo.leads, "tk3f9")
    }

    func testHeadersAndTheAgentsPanelShowTheTask() {
        seedTask(status: "reported")
        XCTAssertEqual(workerPane.taskTag, PaneTaskTag(title: "tk3f9.1", role: "reviewer", status: "reported", tone: .waiting))
        XCTAssertEqual(lead.taskTag, PaneTaskTag(title: "tk3f9", role: "lead · Rename", status: "1 waiting on lead", tone: .waiting,
                                                   leads: [.init(title: "reviewer", state: "reported", target: .pane(workerPane.id))]))
        XCTAssertEqual(tab.task?.id, "tk3f9")
        XCTAssertEqual(tab.task?.workers.first?.paneID, workerPane.id)
    }

    /// A worker cortlandd runs with no pane: the lead's header counts it,
    /// the Agents panel lists it under its lead, from session_opened and the
    /// attach snapshot until session_exited.
    func testHeadlessWorkersAreCountedOnTheLeadAndListedUnderIt() throws {
        seedTask()
        XCTAssertEqual(lead.taskTag?.status, "1 worker")
        let headlessPane = UUID()
        let paneID = JSONValue.string(headlessPane.uuidString.lowercased())
        coordinator.desk.tasks["tk3f9"]?.workers.append(TaskBoard.Worker(
            id: "tk3f9.2", paneID: headlessPane, role: "impl", part: "build", doneWhen: "",
            command: "claude", status: "working"
        ))
        coordinator.handleDaemonStateEvent([
            "kind": .string("session_opened"), "sessionId": .string("h1"), "paneId": paneID,
            "meta": .object(["paneId": paneID, "headless": .bool(true), "cwd": .string("/tmp/proj")]),
        ])
        XCTAssertEqual(coordinator.headless[headlessPane]?.sessionID, "h1")
        XCTAssertEqual(lead.taskTag?.status, "2 workers")

        func rows() -> [AgentDashboardViewController.Row] {
            AgentInbox.sort(AgentDashboardViewController.rows(
                tabs: [tab], held: [], files: TurnChangedFilesStore(),
                headless: coordinator.headless.all.map { AgentDashboardViewController.HeadlessEntry(worker: $0) }
            ))
        }
        let listed = rows()
        XCTAssertEqual(listed.first?.paneID, lead.id)
        let row = try XCTUnwrap(listed.first { $0.paneID == headlessPane })
        XCTAssertTrue(row.headless)
        XCTAssertEqual(row.parentPane, lead.id)
        XCTAssertEqual(row.title, "impl")

        coordinator.handleDaemonStateEvent([
            "kind": .string("session_exited"), "sessionId": .string("h1"), "paneId": paneID, "exitCode": .number(0),
        ])
        XCTAssertNil(coordinator.headless[headlessPane])
        XCTAssertEqual(lead.taskTag?.status, "1 worker")
        XCTAssertFalse(rows().contains { $0.paneID == headlessPane })

        // A window that attaches later finds it in the snapshot.
        coordinator.hydrateFromDaemonSnapshot(["sessions": .object([
            "h1": .object(["paneId": paneID, "state": .string("working"), "headless": .bool(true),
                           "meta": .object(["paneId": paneID, "headless": .bool(true)])]),
        ])])
        XCTAssertEqual(lead.taskTag?.status, "2 workers")
        XCTAssertTrue(rows().contains { $0.paneID == headlessPane && $0.headless })

        // Kept in a tab, it has a pane: no longer headless.
        coordinator.headlessWorkerKept(headlessPane)
        XCTAssertNil(coordinator.headless[headlessPane])
    }

    /// The window takes care with git in a sandboxed session's workspace from
    /// what cortlandd tells it, whatever the list both read says.
    func testTheWindowNotesASandboxedSessionsCheckoutItself() throws {
        let old = SandboxedCheckouts.path, folder = NSTemporaryDirectory() + "noted-\(UUID().uuidString)"
        SandboxedCheckouts.path = folder + "/checkouts.json"
        defer { SandboxedCheckouts.path = old }
        func meta(_ workspace: String) -> JSONValue {
            .object(["paneId": .string(UUID().uuidString), "sandbox": .bool(true), "sandboxRoot": .string(workspace)])
        }
        XCTAssertFalse(SandboxedGit.guards(folder + "/a"))
        coordinator.handleDaemonStateEvent(["kind": .string("session_opened"), "sessionId": .string("a"), "meta": meta(folder + "/a")])
        XCTAssertTrue(SandboxedGit.guards(folder + "/a"))
        coordinator.hydrateFromDaemonSnapshot(["sessions": .object(["b": .object(["meta": meta(folder + "/b")])])])
        XCTAssertTrue(SandboxedGit.guards(folder + "/b"))
        XCTAssertFalse(SandboxedGit.guards(folder))
        XCTAssertFalse(FileManager.default.fileExists(atPath: SandboxedCheckouts.path))
    }

    func testStatusAcceptNoteAndDone() throws {
        seedTask()
        let status = try XCTUnwrap(send(.task(TaskCommand(action: .status, task: "tk3f9")))?.result)
        XCTAssertEqual(status.task, "tk3f9")
        XCTAssertEqual(status.workers?.first?.status, "working")

        let accepted = try XCTUnwrap(send(.task(TaskCommand(action: .accept, text: "looks right", paneID: .reference("tk3f9.1")))))
        XCTAssertTrue(accepted.ok, accepted.error ?? "")
        XCTAssertEqual(coordinator.desk.tasks["tk3f9"]?.workers.first?.status, "accepted")

        XCTAssertTrue(send(.task(TaskCommand(action: .note, task: "tk3f9", text: "keep the old route")))?.ok == true)
        let done = try XCTUnwrap(send(.task(TaskCommand(action: .done, task: "tk3f9", text: "Renamed."))))
        XCTAssertTrue(done.ok, done.error ?? "")
        XCTAssertEqual(coordinator.desk.tasks["tk3f9"]?.done, true)

        let file = try String(contentsOfFile: coordinator.desk.tasks["tk3f9"]!.file, encoding: .utf8)
        XCTAssertTrue(file.contains("Status: done"))
        XCTAssertTrue(file.contains("- keep the old route (you)"))
        XCTAssertTrue(file.contains("## Outcome\n\nRenamed."))
        XCTAssertNil(lead.taskTag, "a done task leaves the lead's header")
        // Its worker's pane is still open here, so the Agents panel keeps it
        // under its lead.
        XCTAssertEqual(tab.task?.done, true)
        XCTAssertEqual(tab.task?.leadPane, lead.id)
    }

    func testAWorkerHoldsItsChecksUntilItReports() {
        let desk = WorkerDesk()
        let lead = UUID(), pane = UUID()
        var task = TaskBoard.Task(id: "tk3f9", title: "", request: "r", leadPane: lead, file: "/tmp/tk3f9.md", created: Date())
        for (status, holds) in [("starting", true), ("working", true), ("waiting on lead", true),
                                ("reported", false), ("accepted", false), ("exited 0", false)] {
            task.workers = [.init(id: "tk3f9.1", paneID: pane, role: "", part: "p", doneWhen: "", command: "claude", status: status)]
            desk.tasks = ["tk3f9": task]
            XCTAssertEqual(desk.holdsChecks(pane: pane), holds, status)
        }
        XCTAssertFalse(desk.holdsChecks(pane: lead))
    }

    func testAClosedWorkerIsRecordedAsClosed() {
        seedTask(status: "accepted")
        coordinator.workerPaneClosed(workerPane.id)
        XCTAssertEqual(coordinator.desk.tasks["tk3f9"]?.workers.first?.status, "accepted, closed")
        XCTAssertNil(coordinator.desk.parentOf[workerPane.id])
    }

    // MARK: - Regressions

    func testBackToBackMessagesStillWaitOutTheCooldown() throws {
        let pane = PaneModel()
        tab.addPane(pane)
        pane.createTerminalViewController(config: Config(), command: ["/bin/cat"])
        let terminal = try XCTUnwrap(pane.terminalViewController)
        let started = expectation(description: "cat runs")
        func poll() {
            if terminal.isProcessRunning { return started.fulfill() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
        }
        poll()
        wait(for: [started], timeout: 5)
        defer { terminal.terminateProcess() }

        coordinator.deliver("first", to: pane.id)
        XCTAssertNil(coordinator.desk.outbox[pane.id], "the first message is typed at once")
        XCTAssertTrue(coordinator.desk.flushing.contains(pane.id), "its Enter gets 800 ms before the next")
        coordinator.deliver("second", to: pane.id)
        XCTAssertEqual(coordinator.desk.outbox[pane.id], ["second"], "the second waits for the cooldown")
    }

    func testAWaitWhoseClientHangsUpStopsAndLaterEventsAreKept() throws {
        seedTask()
        let box = ResponseBox()
        var hangUp: (@Sendable () -> Void)?
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: .waitChildren(paneID: .id(lead.id), timeoutMS: 60_000),
                              onClientDisconnect: { hangUp = $0 }) { box.response = $0 }
        XCTAssertEqual(coordinator.desk.childWaiters.count, 1)
        let handler = try XCTUnwrap(hangUp, "wait_children arms a disconnect handler")
        handler()
        let dropped = expectation(description: "waiter dropped")
        DispatchQueue.main.async { dropped.fulfill() }
        wait(for: [dropped], timeout: 1)
        XCTAssertTrue(coordinator.desk.childWaiters.isEmpty)

        coordinator.workerEvent(workerPane.id, type: "message")
        XCTAssertNil(box.response, "nothing goes to the dead socket")
        XCTAssertEqual(coordinator.desk.childEvents[lead.id]?.map(\.type), ["message"])
    }

    /// A running program that takes messages, in `pane`.
    private func runCat(in pane: PaneModel) throws -> TerminalViewController {
        pane.createTerminalViewController(config: Config(), command: ["/bin/cat"])
        let terminal = try XCTUnwrap(pane.terminalViewController)
        let started = expectation(description: "cat runs")
        func poll() {
            if terminal.isProcessRunning { return started.fulfill() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
        }
        poll()
        wait(for: [started], timeout: 5)
        return terminal
    }

    private func openWait(timeoutMS: Int = 60_000, onHangUp: ((@escaping @Sendable () -> Void) -> Void)? = nil) -> ResponseBox {
        let box = ResponseBox()
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: .waitChildren(paneID: .id(lead.id), timeoutMS: timeoutMS),
                              onClientDisconnect: { onHangUp?($0) }) { box.response = $0 }
        return box
    }

    private func report(_ text: String) -> Bool {
        coordinator.workerEvent(workerPane.id, type: "report", text: text, envelope: "<cortland>\(text)</cortland>")
    }

    func testAWaitTakesTheWorkersWordsAndNothingIsTyped() throws {
        tab.addPane(PaneModel())
        seedTask()
        let leadTerminal = try runCat(in: lead)
        let workerTerminal = try runCat(in: workerPane)
        defer { leadTerminal.terminateProcess(); workerTerminal.terminateProcess() }

        let first = openWait()
        XCTAssertTrue(report("all done"))
        let told = try XCTUnwrap(first.response?.result?.events?.first)
        XCTAssertEqual(told.text, "all done")
        XCTAssertEqual(told.from, coordinator.senderLabel(workerPane.id))

        let second = openWait()
        coordinator.terminalProcessDidExit(Notification(name: .init("exit"), object: workerTerminal, userInfo: ["exitCode": 3]))
        let exit = try XCTUnwrap(second.response?.result?.events?.first)
        XCTAssertEqual(exit.type, "exit")
        XCTAssertTrue(exit.text?.hasPrefix("exited 3.") == true, exit.text ?? "")

        XCTAssertNil(coordinator.desk.outbox[lead.id])
        XCTAssertFalse(coordinator.desk.flushing.contains(lead.id), "nothing was typed")
        XCTAssertEqual(coordinator.desk.tasks["tk3f9"]?.log.map(\.kind), ["exit"])
    }

    func testWithNoWaitEachIsTypedOnceOrTakenByTheNextWait() throws {
        tab.addPane(PaneModel())
        seedTask()
        let terminal = try runCat(in: lead)
        defer { terminal.terminateProcess() }

        XCTAssertFalse(report("first"))
        XCTAssertTrue(coordinator.desk.flushing.contains(lead.id), "typed at once")
        XCTAssertEqual(coordinator.desk.childEvents[lead.id] ?? [], [], "so no wait repeats it")

        // The second waits out the cooldown; a wait opened meanwhile takes it.
        XCTAssertFalse(report("second"))
        XCTAssertEqual(openWait().response?.result?.events?.map(\.text), ["second"])
        XCTAssertNil(coordinator.desk.outbox[lead.id], "and it isn't typed")
        XCTAssertEqual(openWait(timeoutMS: 60_000).response?.result?.events, nil, "the next wait has nothing to return")
    }

    func testAWaitThatEndedFallsBackToTypingOnce() throws {
        tab.addPane(PaneModel())
        seedTask()
        let terminal = try runCat(in: lead)
        defer { terminal.terminateProcess() }

        let timedOut = openWait(timeoutMS: 20)
        var hangUp: (@Sendable () -> Void)?
        let hungUp = openWait(onHangUp: { hangUp = $0 })
        try XCTUnwrap(hangUp)()
        let ended = expectation(description: "both waits end")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { ended.fulfill() }
        wait(for: [ended], timeout: 2)
        XCTAssertEqual(timedOut.response?.result?.matched, false)

        XCTAssertFalse(report("late"))
        XCTAssertNil(hungUp.response)
        XCTAssertTrue(coordinator.desk.flushing.contains(lead.id), "typed")
        XCTAssertEqual(coordinator.desk.childEvents[lead.id] ?? [], [])
    }

    func testAnEventIsSentWithItsTextButNotItsEnvelope() throws {
        var event = IPCWorkerEvent(type: "report", paneID: "p", name: "n", at: "t")
        event.text = "words"
        event.envelope = "<cortland>words</cortland>"
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: String]
        XCTAssertEqual(sent, ["type": "report", "pane_id": "p", "name": "n", "at": "t", "text": "words"])
    }

    func testClosingAWorkerWakesItsLeadsWait() throws {
        seedTask()
        let box = ResponseBox()
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: .waitChildren(paneID: .id(lead.id), timeoutMS: 60_000),
                              onClientDisconnect: { _ in }) { box.response = $0 }
        coordinator.workerPaneClosed(workerPane.id)
        let event = try XCTUnwrap(box.response?.result?.events?.first)
        XCTAssertEqual(event.type, "closed")
        XCTAssertEqual(event.worker, "tk3f9.1")
        XCTAssertTrue(coordinator.desk.childWaiters.isEmpty)
    }

    func testOnlyRunningPanesCountWhenFindingTheCaller() {
        let live = UUID(), exited = UUID()
        let map = WorkerDesk.livePanePIDs([
            WorkerDesk.PanePID(pane: live, pid: 100, running: true),
            WorkerDesk.PanePID(pane: exited, pid: 200, running: false),
            WorkerDesk.PanePID(pane: UUID(), pid: 0, running: true),
        ])
        XCTAssertEqual(map, [100: live])
    }

    func testAWorkerCanNoteOnlyItsOwnTask() {
        seedTask()
        let task = coordinator.desk.tasks["tk3f9"]!
        XCTAssertTrue(WorkerDesk.mayNote(task, caller: lead.id, callerTask: nil), "its lead")
        XCTAssertTrue(WorkerDesk.mayNote(task, caller: nil, callerTask: nil), "the person")
        XCTAssertTrue(WorkerDesk.mayNote(task, caller: workerPane.id, callerTask: "tk3f9"), "its own worker")
        XCTAssertFalse(WorkerDesk.mayNote(task, caller: UUID(), callerTask: "tabcd"), "another task's worker")
    }

    func testTaskFilesRefuseASymlinkedFolder() throws {
        let fm = FileManager.default
        let repo = taskDir.appendingPathComponent("repo")
        let outside = taskDir.appendingPathComponent("outside")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)

        // .cortland itself is a link out of the repository.
        try fm.createSymbolicLink(at: repo.appendingPathComponent(".cortland"), withDestinationURL: outside)
        let file = TaskBoard.tasksDirectory(repositoryRoot: repo.path, directory: repo.path).appendingPathComponent("tk3f9.md")
        guard case .failure = TaskBoard.createNew(at: file, contents: "x") else { return XCTFail("followed .cortland") }
        guard case .failure = TaskBoard.save("x", to: file) else { return XCTFail("saved through .cortland") }
        XCTAssertFalse(fm.fileExists(atPath: outside.appendingPathComponent("tasks").path))

        // .cortland/tasks is the link.
        try fm.removeItem(at: repo.appendingPathComponent(".cortland"))
        try fm.createDirectory(at: repo.appendingPathComponent(".cortland"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: repo.appendingPathComponent(".cortland/tasks"), withDestinationURL: outside)
        guard case .failure = TaskBoard.createNew(at: file, contents: "x") else { return XCTFail("followed tasks") }
        guard case .failure = TaskBoard.save("x", to: file) else { return XCTFail("saved through tasks") }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [])
    }

    func testADirectCommandPaneDropsItsSessionTitleWhenTheAgentExits() throws {
        // No lead, no shell: the agent ran as the pane's own program.
        let pane = PaneModel()
        tab.addPane(pane)
        coordinator.paneSessionLog[pane.id] = "/logs/s1.jsonl"
        pane.sessionTitle = "Fix the watcher"
        pane.createTerminalViewController(config: Config(), command: ["/usr/bin/true"])
        let exited = expectation(forNotification: .terminalProcessDidExit, object: pane.terminalViewController)
        wait(for: [exited], timeout: 5)
        XCTAssertNil(coordinator.paneSessionLog[pane.id])
        XCTAssertNil(pane.sessionTitle)
    }

    /// A name or role first, then the agent's own title, else the tab's: never
    /// the prompt, nor a title an earlier version had a local model make.
    func testAgentsPanelNamesSessionsFromTheAgentsOwnTitle() throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: try XCTUnwrap(realpath(taskDir.path, nil).map { p in defer { free(p) }; return String(cString: p) }))
        coordinator.sessionLogHome = home
        func write(_ path: String, _ lines: [String]) throws -> String {
            let url = home.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return url.path
        }
        let ask = #"{"type":"user","message":{"role":"user","content":"continue"}}"#
        func aiTitle(_ title: String) -> String { #"{"type":"ai-title","aiTitle":"\#(title)"}"# }
        let titledLog = try write(".claude/projects/p/titled.jsonl", [ask, aiTitle("Fix the login redirect")])
        let lateLog = try write(".claude/projects/p/late.jsonl", [ask])
        let codexLog = try write(".codex/sessions/rollout-s.jsonl",
                                 [#"{"type":"event_msg","payload":{"type":"user_message","message":"Fix the beta bug"}}"#])
        let piLog = try write(".pi/agent/sessions/p/a_s.jsonl", [#"{"type":"session_info","name":"Crash hunt"}"#])
        _ = try write("Library/Application Support/Cortland/session-recall-cache.json", ["""
        {"entries":[{"path":"\(codexLog)","mtime":0,"generatedTitle":"Old Model Title","record":{"agent":"codex","sessionID":"s",
        "resumeID":"s","title":"Fix the beta bug","resumeCommand":"codex resume s","logPath":"\(codexLog)","generatedTitle":"Old Model Title"}}]}
        """])

        let names = ["lead", "worker", "own", "late", "codex", "pi", "named"]
        while tab.panes.count < names.count { tab.addPane(PaneModel()) }
        let panes = Dictionary(uniqueKeysWithValues: zip(names, tab.panes))
        for (name, pane) in panes {
            pane.title = "Tab \(name)"
            pane.agentState = .done
        }
        panes["named"]!.name = "impl"
        seedTask()

        func report(_ name: String, _ agent: String, _ log: String) {
            _ = send(.reportTelemetry(paneID: panes[name]!.id, usage: TranscriptUsage(), logPath: log, agent: agent))
        }
        func title(_ name: String) -> String? {
            AgentDashboardViewController.rows(tabs: [tab], held: [], files: TurnChangedFilesStore())
                .first { $0.paneID == panes[name]!.id }?.title
        }
        func wait(for name: String, toBe expected: String, line: UInt = #line) {
            let deadline = Date().addingTimeInterval(5)
            while title(name) != expected, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertEqual(title(name), expected, line: line)
        }
        for (name, agent, log) in [("codex", "codex", codexLog), ("late", "claude", lateLog), ("worker", "claude", titledLog),
                                   ("named", "claude", titledLog), ("own", "claude", titledLog), ("pi", "pi", piLog)] {
            report(name, agent, log)
        }
        // Logs are read in order, so once the last has its title the others were read.
        wait(for: "pi", toBe: "Crash hunt")
        XCTAssertEqual(title("own"), "Fix the login redirect")
        XCTAssertEqual(title("late"), "Tab late")
        XCTAssertEqual(title("codex"), "Tab codex")
        XCTAssertNil(panes["codex"]!.sessionTitle)
        XCTAssertEqual(title("named"), "impl")
        XCTAssertEqual(title("worker"), "reviewer")
        XCTAssertEqual(coordinator.paneReportedAgent[panes["pi"]!.id], .pi)

        // Claude writes its title on a later turn.
        _ = try write(".claude/projects/p/late.jsonl", [ask, aiTitle("Fix the retry backoff")])
        report("late", "claude", lateLog)
        wait(for: "late", toBe: "Fix the retry backoff")
    }

    private func runningCat(_ command: [String] = ["/bin/cat"]) throws -> TerminalViewController {
        let pane = PaneModel()
        tab.addPane(pane)
        pane.createTerminalViewController(config: Config(), command: command)
        let terminal = try XCTUnwrap(pane.terminalViewController)
        let started = expectation(description: "cat runs")
        func poll() {
            if terminal.isProcessRunning { return started.fulfill() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
        }
        poll()
        wait(for: [started], timeout: 5)
        return terminal
    }

    private func drainMain() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }

    // MARK: - Messages held for what the person typed

    private func terminalView(of terminal: TerminalViewController) throws -> LocalProcessTerminalView {
        try XCTUnwrap(terminal.view.subviews.compactMap { $0 as? LocalProcessTerminalView }.first)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date() + timeout
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertTrue(condition(), what)
    }

    /// A pane with the keyboard mode Claude Code turns on (seen from 2.1.337):
    /// Kitty flags 1 (disambiguate) and 4 (report alternates).
    private func runningKittyCat() throws -> (TerminalViewController, LocalProcessTerminalView) {
        let terminal = try runningCat(["/bin/sh", "-c", #"stty raw -echo; printf '\033[>5u'; exec cat"#])
        let view = try terminalView(of: terminal)
        waitUntil("the keyboard mode is on") { view.getTerminal().keyboardEnhancementFlags.rawValue == 5 }
        return (terminal, view)
    }

    /// A real key press, encoded by SwiftTerm for the mode the pane is in.
    private func press(_ view: LocalProcessTerminalView, _ characters: String, plain: String? = nil, code: UInt16,
                       _ flags: NSEvent.ModifierFlags = []) throws {
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: plain ?? characters, isARepeat: false, keyCode: code
        )))
        drainMain()
    }

    private func type(_ view: LocalProcessTerminalView, _ text: String) {
        view.send(source: view, data: Array(text.utf8)[...])
        drainMain()
    }

    func testEveryKeyTheHeldNoticeNamesClearsInClaudesKeyboardMode() throws {
        let (terminal, view) = try runningKittyCat()
        defer { terminal.terminateProcess() }
        let keys: [(String, () throws -> Void)] = [
            ("Enter", { try self.press(view, "\r", code: 36) }),
            ("Enter with Caps Lock on", { try self.press(view, "\r", code: 36, .capsLock) }),
            ("Esc", { try self.press(view, "\u{1B}", code: 53) }),
            ("Ctrl+C", { try self.press(view, "\u{03}", plain: "c", code: 8, .control) }),
            ("Ctrl+U", { try self.press(view, "\u{15}", plain: "u", code: 32, .control) }),
        ]
        for (name, pressKey) in keys {
            type(view, "x")
            XCTAssertTrue(terminal.hasUnsentInput, name)
            try pressKey()
            XCTAssertFalse(terminal.hasUnsentInput, name)
        }
    }

    func testAMessageArrivesOnceThePersonPressesEscInClaudesKeyboardMode() throws {
        let (terminal, view) = try runningKittyCat()
        defer { terminal.terminateProcess() }
        let pane = try XCTUnwrap(tab.panes.first { $0.terminalViewController === terminal })
        type(view, "x")
        coordinator.deliver("the message", to: pane.id)
        XCTAssertEqual(coordinator.desk.outbox[pane.id], ["the message"], "never glued onto what they typed")
        try press(view, "\u{1B}", code: 53)
        waitUntil("it is delivered") { self.coordinator.desk.outbox[pane.id] == nil }
    }

    /// Typed in with Enter, mail would answer a question no hook reports
    /// (Claude's trust prompt defaults to "No, exit"), so it waits; an arrow
    /// key answers nothing, and Enter does.
    func testMailWaitsWhileAPromptWithNoHookIsOnScreen() throws {
        let terminal = try runningCat(["/bin/sh", "-c", "printf 'Do you trust the files in this folder?\\n'; exec cat"])
        defer { terminal.terminateProcess() }
        let pane = try XCTUnwrap(tab.panes.first { $0.terminalViewController === terminal })
        waitUntil("the prompt is seen") { terminal.isAskingWithoutHook }
        coordinator.deliver("the message", to: pane.id)
        XCTAssertEqual(coordinator.desk.outbox[pane.id], ["the message"], "held while the prompt is open")
        let view = try terminalView(of: terminal)
        type(view, "\u{1B}[B")
        XCTAssertTrue(terminal.isAskingWithoutHook, "an arrow answers nothing")
        RunLoop.main.run(until: Date() + 2)
        XCTAssertEqual(coordinator.desk.outbox[pane.id], ["the message"], "still held")
        type(view, "\r")
        XCTAssertFalse(terminal.isAskingWithoutHook)
        waitUntil("delivered once it's answered") { self.coordinator.desk.outbox[pane.id] == nil }
    }

    func testSendSaysWhenItsMessageIsHeld() throws {
        let terminal = try runningCat()
        defer { terminal.terminateProcess() }
        let pane = try XCTUnwrap(tab.panes.first { $0.terminalViewController === terminal })
        func message() throws -> IPCResult {
            let box = ResponseBox()
            coordinator.handlePaneMessage(to: pane.id, text: "hi", callerPID: 0) { box.response = $0 }
            return try XCTUnwrap(box.response?.result)
        }
        XCTAssertNil(try message().held, "delivered")
        XCTAssertNil(try message().held, "only waiting out the cooldown")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(try message()), as: UTF8.self).contains("held"))
        type(try terminalView(of: terminal), "x")
        XCTAssertEqual(try message().held, true)
    }

    func testDeletingEverythingTypedClears() throws {
        let terminal = try runningCat()
        defer { terminal.terminateProcess() }
        let view = try terminalView(of: terminal)
        type(view, "a")
        type(view, "é")
        type(view, "\u{7F}")
        XCTAssertTrue(terminal.hasUnsentInput, "one character is left")
        type(view, "\u{7F}")
        XCTAssertFalse(terminal.hasUnsentInput)
        type(view, "\u{7F}")
        XCTAssertFalse(terminal.hasUnsentInput, "backspace in an empty prompt types nothing")
    }

    func testEnterFromAnotherPaneSendsWhatThePersonTyped() throws {
        let terminal = try runningCat()
        defer { terminal.terminateProcess() }
        let view = try terminalView(of: terminal)
        type(view, "x")
        terminal.send(text: "more")
        drainMain()
        XCTAssertTrue(terminal.hasUnsentInput)
        _ = terminal.send(key: "escape")
        drainMain()
        XCTAssertTrue(terminal.hasUnsentInput, "an agent's Esc interrupts; it doesn't clear the prompt")
        _ = terminal.send(key: "enter")
        drainMain()
        XCTAssertFalse(terminal.hasUnsentInput)
    }

    func testTheTerminalAnsweringAQueryIsNotThePersonTyping() throws {
        let terminal = try runningCat()
        defer { terminal.terminateProcess() }
        let view = try terminalView(of: terminal)
        // Device attributes, the cursor's position, the keyboard mode.
        view.feed(text: "\u{1B}[c\u{1B}[6n\u{1B}[?u")
        drainMain()
        XCTAssertNil(terminal.lastKeyAt)
        // 8-bit answers start with 0x9B, not Esc.
        view.feed(text: "\u{1B} G\u{1B}[c")
        drainMain()
        XCTAssertFalse(terminal.hasUnsentInput)
        type(view, "x")
        XCTAssertTrue(terminal.hasUnsentInput, "the person's keystroke still counts")
    }

    func testACapitalLetterInClaudesKeyboardModeIsTyping() throws {
        let (terminal, view) = try runningKittyCat()
        defer { terminal.terminateProcess() }
        type(view, "\u{1B}[97:65;2u")
        XCTAssertTrue(terminal.hasUnsentInput)
    }

    func testShiftedPunctuationInClaudesKeyboardModeSendsPlainText() throws {
        let (terminal, view) = try runningKittyCat()
        defer { terminal.terminateProcess() }
        view.getTerminal().resize(cols: 80, rows: 24)
        // On macOS, NSEvent.charactersIgnoringModifiers still applies Shift, so
        // `plain` matches `characters` for shifted punctuation.
        let shiftedKeys: [(String, UInt16)] = [
            ("?", 44), ("!", 18), (":", 41), ("\"", 39), ("<", 43), (">", 47),
        ]
        for (char, code) in shiftedKeys {
            try press(view, char, plain: char, code: code, .shift)
        }
        waitUntil("cat echoes every shifted punctuation key as plain text") {
            let line = view.getTerminal().getLine(row: 0)?.translateToString(trimRight: true) ?? ""
            return line == "?!:\"<>"
        }
        XCTAssertTrue(terminal.hasUnsentInput)
    }

    func testShiftedPunctuationInReportAllKeysModeNormalizesCsiU() throws {
        let terminal = try runningCat(["/bin/sh", "-c", #"stty raw -echo; printf '\033[>13u'; exec cat -v"#])
        defer { terminal.terminateProcess() }
        let view = try terminalView(of: terminal)
        view.getTerminal().resize(cols: 80, rows: 24)
        waitUntil("report-all-keys mode is on") { view.getTerminal().keyboardEnhancementFlags.rawValue == 13 }
        try press(view, "?", plain: "?", code: 44, .shift)
        type(view, "\n")
        waitUntil("cat -v echoes normalized CSI 47:63;2u") {
            let line = view.getTerminal().getLine(row: 0)?.translateToString(trimRight: true) ?? ""
            return line == "^[[47:63;2u"
        }
    }

    func testKittyKeyboardFixNormalizesMalformedShiftedPunctuationOnly() {
        func fix(_ s: String) -> String {
            String(decoding: KittyKeyboardFix.normalizeShiftedPunctuation(Array(s.utf8)[...]), as: UTF8.self)
        }
        XCTAssertEqual(fix("\u{1B}[63:63:47;2u"), "\u{1B}[47:63;2u")
        XCTAssertEqual(fix("\u{1B}[63:63:47;2:2u"), "\u{1B}[47:63;2:2u")
        XCTAssertEqual(fix("\u{1B}[63:63:47;2;63u"), "\u{1B}[47:63;2;63u")
        XCTAssertEqual(fix("\u{1B}[63:63:47;6u"), "\u{1B}[47:63;6u")
        XCTAssertEqual(fix("\u{1B}[33:33:49;2u"), "\u{1B}[49:33;2u")
        // Unchanged cases
        XCTAssertEqual(fix("\u{1B}[97:65;2u"), "\u{1B}[97:65;2u")
        XCTAssertEqual(fix("\u{1B}[228::39;1u"), "\u{1B}[228::39;1u")
        XCTAssertEqual(fix("\u{1B}[27u"), "\u{1B}[27u")
        XCTAssertEqual(fix("?"), "?")
    }

    func testAFilteredProgrammaticSendDoesNotSwallowTheNextKeystroke() throws {
        let terminal = try runningCat()
        defer { terminal.terminateProcess() }
        // A focus report the view drops before it reaches onInput.
        terminal.send(text: "\u{1B}[I")
        terminal.send(text: "typed by Cortland")
        drainMain()
        XCTAssertFalse(terminal.hasUnsentInput, "Cortland's own sends are not the person typing")

        let view = try XCTUnwrap(terminal.view.subviews.compactMap { $0 as? LocalProcessTerminalView }.first)
        view.send(source: view, data: Array("x".utf8)[...])
        drainMain()
        XCTAssertTrue(terminal.hasUnsentInput, "the person's keystroke still counts")
        XCTAssertNotNil(terminal.lastKeyAt)
    }

    func testTheHeldNoticeCanShowAgainAfterItsBannerGoesAway() throws {
        let terminal = try runningCat()
        defer { terminal.terminateProcess() }
        terminal.setNotice(WorkerDesk.heldNotice)
        XCTAssertEqual(terminal.noticeText, WorkerDesk.heldNotice)
        // The same path the 20 s auto-dismiss and the close button take.
        terminal.perform(NSSelectorFromString("bannerDismissClicked"))
        XCTAssertNil(terminal.noticeText)
        terminal.setNotice(WorkerDesk.heldNotice)
        XCTAssertEqual(terminal.noticeText, WorkerDesk.heldNotice)
    }

    // MARK: - Helpers

    private func decode(_ json: String) throws -> IPCCommand {
        try JSONDecoder().decode(IPCCommand.self, from: Data(json.utf8))
    }
}

private extension IPCCommandType.ParseResult {
    var isUnknown: Bool {
        if case .unknownAction = self { return true }
        return false
    }
}
