import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandTelemetryCore
import XCTest
@testable import Cortland

/// Wording and gating rules for the close confirmation: which closes prompt at
/// all, and what the alert says when busy agents, unsaved editor buffers, or
/// both are on the line.
@MainActor
final class CloseConfirmationTests: XCTestCase {

    // MARK: - Quit / window close

    func testQuitDoesNotConfirmWhenNothingWouldBeLost() {
        XCTAssertNil(CloseConfirmation.quit(busyPaneCount: 0, modifiedFileNames: []))
    }

    func testQuitWithBusyAgentsKeepsItsExistingWording() {
        let one = CloseConfirmation.quit(busyPaneCount: 1, modifiedFileNames: [])
        XCTAssertEqual(one?.messageText, "An agent is still working")
        XCTAssertEqual(one?.informativeText,
                       "Quitting Cortland will end this session and any running commands. Quit anyway?")
        XCTAssertEqual(one?.proceedButtonTitle, "Quit Anyway")
        XCTAssertEqual(one?.offersSave, false)

        let many = CloseConfirmation.quit(busyPaneCount: 3, modifiedFileNames: [])
        XCTAssertEqual(many?.messageText, "3 agents are still working")
        XCTAssertEqual(many?.informativeText,
                       "Quitting Cortland will end these sessions and any running commands. Quit anyway?")
    }

    func testQuitWithUnsavedEditorNamesTheFileAndOffersSave() {
        let confirmation = CloseConfirmation.quit(busyPaneCount: 0, modifiedFileNames: ["notes.md"])
        XCTAssertEqual(confirmation?.messageText, "notes.md has unsaved changes")
        XCTAssertEqual(confirmation?.informativeText, "Unsaved edits to notes.md will be lost. Quit anyway?")
        XCTAssertEqual(confirmation?.offersSave, true)
    }

    func testQuitWithBothCoversAgentsAndFilesInOneAlert() {
        let confirmation = CloseConfirmation.quit(busyPaneCount: 2, modifiedFileNames: ["a.swift", "b.swift"])
        XCTAssertEqual(confirmation?.messageText, "2 agents are still working")
        XCTAssertEqual(confirmation?.informativeText,
                       "Unsaved edits to a.swift and b.swift will be lost. "
                       + "Quitting Cortland will end these sessions and any running commands. Quit anyway?")
        XCTAssertEqual(confirmation?.offersSave, true)
    }

    func testQuitElidesLongFileLists() {
        let confirmation = CloseConfirmation.quit(
            busyPaneCount: 0,
            modifiedFileNames: ["a.txt", "b.txt", "c.txt", "d.txt"]
        )
        XCTAssertEqual(confirmation?.messageText, "4 files have unsaved changes")
        XCTAssertEqual(confirmation?.informativeText,
                       "Unsaved edits to a.txt, b.txt, and 2 more will be lost. Quit anyway?")
    }

    func testQuitSaysWhatRunsOn() {
        func text(busy: Int, kept: Int, files: [String] = []) -> String? {
            CloseConfirmation.quit(busyPaneCount: busy, modifiedFileNames: files,
                                   runningOn: .init(busyPaneCount: kept, inAppPaneCount: 0))?.informativeText
        }
        XCTAssertNil(text(busy: 0, kept: 0), "no prompt where there was none")
        XCTAssertEqual(text(busy: 1, kept: 1), "The agent will keep running in the background. Quit anyway?")
        XCTAssertEqual(text(busy: 2, kept: 2), "The agents will keep running in the background. Quit anyway?")
        XCTAssertEqual(text(busy: 1, kept: 0), "Quitting Cortland will end this session. Quit anyway?")
        XCTAssertEqual(text(busy: 2, kept: 0), "Quitting Cortland will end these sessions. Quit anyway?")
        XCTAssertEqual(text(busy: 2, kept: 1),
                       "1 will keep running in the background. Quitting Cortland will end the other one. Quit anyway?")
        XCTAssertEqual(text(busy: 5, kept: 2),
                       "2 will keep running in the background. Quitting Cortland will end the other 3. Quit anyway?")
        XCTAssertEqual(text(busy: 1, kept: 1, files: ["a.txt"]),
                       "Unsaved edits to a.txt will be lost. The agent will keep running in the background. Quit anyway?")
        XCTAssertEqual(text(busy: 0, kept: 0, files: ["a.txt"]), "Unsaved edits to a.txt will be lost. Quit anyway?")
    }

    func testQuittingOffersToKeepOrEndSessions() {
        func ask(sessions: Int, busy: Int = 0, inApp: Int = 0, headless: Int = 0, confirm: Bool = true,
                 working: Int? = nil, needsYou: Int = 0, idle: Int = 0) -> CloseConfirmation? {
            .quitKeepingOrEnding(runningOn: .init(busyPaneCount: busy, inAppPaneCount: inApp, sessionCount: sessions,
                                                  headlessCount: headless, workingCount: working ?? busy,
                                                  needsYouCount: needsYou, idleCount: idle),
                                 confirmSessionClose: confirm)
        }
        XCTAssertNil(CloseConfirmation.quitKeepingOrEnding(runningOn: nil, confirmSessionClose: true))
        XCTAssertNil(ask(sessions: 0))
        XCTAssertNil(ask(sessions: 2, confirm: false))
        XCTAssertNotNil(ask(sessions: 2, busy: 1, confirm: false))

        let one = ask(sessions: 1)
        XCTAssertEqual(one?.messageText, "1 session is still running")
        // Plural for one too: ending ends every session in cortlandd.
        XCTAssertEqual(one?.proceedButtonTitle, "Quit and Keep Sessions")
        XCTAssertEqual(one?.endButtonTitle, "Quit and End Sessions")
        XCTAssertEqual(one?.informativeText, "It can keep running in the background until you open Cortland again.")
        let many = ask(sessions: 3, busy: 2, inApp: 1)
        XCTAssertEqual(many?.messageText, "3 sessions are still running")
        XCTAssertEqual(many?.proceedButtonTitle, "Quit and Keep Sessions")
        XCTAssertEqual(many?.endButtonTitle, "Quit and End Sessions")
        XCTAssertEqual(many?.informativeText, "2 agents are working. They can keep running in the background "
            + "until you open Cortland again. Terminals that run in the app end either way.")

        // Headless workers are sessions too.
        let lone = ask(sessions: 1, headless: 1)
        XCTAssertEqual(lone?.messageText, "1 session is still running")
        XCTAssertEqual(lone?.endButtonTitle, "Quit and End Sessions")
        XCTAssertEqual(lone?.informativeText, "It runs in the background, with no pane. "
            + "It can keep running in the background until you open Cortland again.")
        XCTAssertEqual(ask(sessions: 2, headless: 2)?.informativeText, "They run in the background, with no pane. "
            + "They can keep running in the background until you open Cortland again.")
        XCTAssertEqual(ask(sessions: 3, busy: 1, headless: 1)?.informativeText, "1 agent is working. "
            + "1 runs in the background, with no pane. They can keep running in the background until you open Cortland again.")
        XCTAssertEqual(ask(sessions: 4, headless: 2)?.informativeText, "2 run in the background, with no pane. "
            + "They can keep running in the background until you open Cortland again.")

        // Which agents are working, idle, or need you (Linux b7b3c77, 6955795).
        XCTAssertEqual(ask(sessions: 4, busy: 3, working: 2, needsYou: 1, idle: 1)?.informativeText,
                       "1 agent needs you, 2 are working, and 1 is idle. "
                       + "They can keep running in the background until you open Cortland again.")
        XCTAssertEqual(ask(sessions: 2, working: 0, idle: 2)?.informativeText,
                       "2 agents are idle. They can keep running in the background until you open Cortland again.")
    }

    func testAgentStatesSentence() {
        func text(_ w: Int, _ n: Int, _ i: Int) -> String {
            CloseConfirmation.agentStatesSentence(working: w, needsYou: n, idle: i)
        }
        XCTAssertEqual(text(0, 0, 0), "")
        XCTAssertEqual(text(1, 0, 0), "1 agent is working.")
        XCTAssertEqual(text(0, 0, 3), "3 agents are idle.")
        XCTAssertEqual(text(2, 0, 1), "2 agents are working, and 1 is idle.")
        XCTAssertEqual(text(0, 1, 0), "1 agent needs you.")
        XCTAssertEqual(text(1, 2, 0), "2 agents need you, and 1 is working.")
    }

    func testClosingTheWindowSaysWhatRunsOn() {
        func text(busy: Int, kept: Int, inApp: Int) -> String {
            CloseConfirmation.closeWindow(busyPaneCount: busy, modifiedFileNames: [],
                                          runningOn: .init(busyPaneCount: kept, inAppPaneCount: inApp)).informativeText
        }
        XCTAssertEqual(text(busy: 0, kept: 0, inApp: 0), "Running commands will keep running in the background.")
        XCTAssertEqual(text(busy: 0, kept: 0, inApp: 1),
                       "Running commands will keep running in the background, except in terminals that run in the app.")
        XCTAssertEqual(text(busy: 1, kept: 1, inApp: 1), "The agent will keep running in the background.")
    }

    func testStopAllSessionsSaysHowMany() {
        XCTAssertEqual(CloseConfirmation.stopAllSessions(count: 1).messageText, "End 1 session?")
        XCTAssertEqual(CloseConfirmation.stopAllSessions(count: 4).messageText, "End all 4 sessions?")
    }

    // MARK: - Pane / tab close

    /// The mouse X path: `confirm_close` off, nothing unsaved — stays silent,
    /// as it has since sessions were exempted from mouse-close prompts.
    func testMouseCloseOfCleanPanesDoesNotConfirm() {
        XCTAssertNil(CloseConfirmation.close(
            target: "pane",
            terminalPaneCount: 1,
            busyPaneCount: 1,
            modifiedFileNames: [],
            confirmSessionClose: false
        ))
    }

    /// …but an unsaved buffer prompts on that same path, since nothing else
    /// stands between the click and losing the edits.
    func testMouseCloseWithUnsavedEditorConfirms() {
        let confirmation = CloseConfirmation.close(
            target: "tab",
            terminalPaneCount: 1,
            busyPaneCount: 0,
            modifiedFileNames: ["draft.md"],
            confirmSessionClose: false
        )
        XCTAssertEqual(confirmation?.messageText, "Close this tab?")
        XCTAssertEqual(confirmation?.informativeText, "Unsaved edits to draft.md will be lost.")
        XCTAssertEqual(confirmation?.proceedButtonTitle, "Close")
        XCTAssertEqual(confirmation?.offersSave, true)
    }

    func testKeyboardCloseKeepsItsExistingWording() {
        let busy = CloseConfirmation.close(
            target: "pane",
            terminalPaneCount: 1,
            busyPaneCount: 1,
            modifiedFileNames: [],
            confirmSessionClose: true
        )
        XCTAssertEqual(busy?.messageText, "Close this pane?")
        XCTAssertEqual(busy?.informativeText,
                       "An agent is still working here. Closing will end its session and any running commands.")
        XCTAssertEqual(busy?.offersSave, false)

        let idle = CloseConfirmation.close(
            target: "tab",
            terminalPaneCount: 2,
            busyPaneCount: 0,
            modifiedFileNames: [],
            confirmSessionClose: true
        )
        XCTAssertEqual(idle?.informativeText,
                       "Closing will end its 2 terminal sessions and any running commands.")
    }

    func testKeyboardCloseCombinesUnsavedEditsWithTheSessionWarning() {
        let confirmation = CloseConfirmation.close(
            target: "tab",
            terminalPaneCount: 1,
            busyPaneCount: 1,
            modifiedFileNames: ["main.swift"],
            confirmSessionClose: true
        )
        XCTAssertEqual(confirmation?.informativeText,
                       "Unsaved edits to main.swift will be lost. An agent is still working here. "
                       + "Closing will end its session and any running commands.")
        XCTAssertEqual(confirmation?.offersSave, true)
    }

    /// A saved editor pane holds no session and no unsaved work, so ⇧⌘W on it
    /// has nothing to warn about even with `confirm_close` on.
    func testKeyboardCloseOfASavedEditorPaneDoesNotConfirm() {
        XCTAssertNil(CloseConfirmation.close(
            target: "pane",
            terminalPaneCount: 0,
            busyPaneCount: 0,
            modifiedFileNames: [],
            confirmSessionClose: true
        ))
    }

    // MARK: - Closing a lead

    private typealias Leads = CloseConfirmation.Leads

    private func closing(_ leads: Leads?, target: String = "pane", files: [String] = [], confirm: Bool = true) -> CloseConfirmation? {
        .close(target: target, terminalPaneCount: 1, busyPaneCount: 0, modifiedFileNames: files, confirmSessionClose: confirm,
               leads: leads)
    }

    private let again = " To make it the lead again, resume its conversation in a new pane."
    private let today = "Closing will end its terminal session and any running commands."

    func testClosingAQueueLeadNamesWhatRunsOn() {
        let one = closing(Leads(inProgress: ["Index"], toStart: ["Rank"], queueLeadCount: 1))
        XCTAssertEqual(one?.messageText, "This pane leads 1 active worker")
        XCTAssertEqual(one?.informativeText, "Index will keep running, and its questions will come to you instead." + again)
        XCTAssertEqual(one?.proceedButtonTitle, "Close")
        XCTAssertEqual(one?.offersSave, false)
        let two = closing(Leads(inProgress: ["Index", "Query"], queueLeadCount: 1))
        XCTAssertEqual(two?.messageText, "This pane leads 2 active workers")
        XCTAssertEqual(two?.informativeText,
                       "Index and Query will keep running, and their questions will come to you instead." + again)
        let three = closing(Leads(inProgress: ["Index", "Query", "Rank"], queueLeadCount: 1))
        XCTAssertEqual(three?.messageText, "This pane leads 3 active workers")
        XCTAssertEqual(three?.informativeText,
                       "Index, Query, and 1 more will keep running, and their questions will come to you instead." + again)
    }

    func testClosingAQueueLeadWithNothingInProgress() {
        let c = closing(Leads(toStart: ["Index", "Query"], queueLeadCount: 1))
        XCTAssertEqual(c?.messageText, "This pane leads work that hasn't started")
        XCTAssertEqual(c?.informativeText, "Questions from Index and Query will come to you instead." + again)
    }

    func testClosingATasksLead() {
        let one = closing(Leads(taskWorkers: ["tk3f9.1 reviewer"], taskLeadCount: 1))
        XCTAssertEqual(one?.messageText, "This pane leads 1 active worker")
        XCTAssertEqual(one?.informativeText, "tk3f9.1 reviewer will keep running, but nobody reads what it reports while its lead "
            + "is closed. Its reports stay in the task's file.")
        XCTAssertEqual(closing(Leads(taskWorkers: ["tk3f9.1", "tk3f9.2"], taskLeadCount: 1))?.informativeText,
                       "tk3f9.1 and tk3f9.2 will keep running, but nobody reads what they report while their lead is closed. "
                       + "Their reports stay in the task's file.")
    }

    func testClosingAPaneThatLeadsBothAddsTheCounts() {
        let c = closing(Leads(inProgress: ["Index", "Query"], taskWorkers: ["tk3f9.1"], queueLeadCount: 1, taskLeadCount: 1))
        XCTAssertEqual(c?.messageText, "This pane leads 3 active workers")
        XCTAssertEqual(c?.informativeText, "Index and Query will keep running, and their questions will come to you instead." + again
            + " tk3f9.1 will keep running, but nobody reads what it reports while its lead is closed. "
            + "Its reports stay in the task's file.")
        XCTAssertEqual(closing(Leads(toStart: ["Rank"], taskWorkers: ["tk3f9.1"], queueLeadCount: 1, taskLeadCount: 1))?.messageText,
                       "This pane leads 1 active worker")
    }

    func testClosingATabWithSeveralLeads() {
        let c = closing(Leads(inProgress: ["Index", "Query"], taskWorkers: ["ta.1", "tb.1"], queueLeadCount: 2, taskLeadCount: 2), target: "tab")
        XCTAssertEqual(c?.messageText, "This tab leads 4 active workers")
        XCTAssertEqual(c?.informativeText, "Index and Query will keep running, and their questions will come to you instead. "
            + "To make them the leads again, resume their conversations in new panes. "
            + "ta.1 and tb.1 will keep running, but nobody reads what they report while their leads are closed. "
            + "Their reports stay in the tasks' files.")
    }

    func testUnsavedEditsBesideALeadKeepTheirDialog() {
        let leads = Leads(inProgress: ["Index"], queueLeadCount: 1)
        let c = closing(leads, target: "tab", files: ["main.swift"])
        XCTAssertEqual(c?.messageText, "Close this tab?")
        XCTAssertEqual(c?.informativeText, "Unsaved edits to main.swift will be lost. "
            + "Index will keep running, and its questions will come to you instead." + again)
        XCTAssertEqual(c?.offersSave, true)
        XCTAssertEqual(closing(leads, target: "tab", files: ["main.swift"], confirm: false)?.informativeText,
                       "Unsaved edits to main.swift will be lost.")
    }

    func testALeadDoesNotAskWithConfirmCloseOff() {
        XCTAssertNil(closing(Leads(inProgress: ["Index"], taskWorkers: ["ta.1"], queueLeadCount: 1, taskLeadCount: 1), confirm: false))
    }

    func testQuittingSaysHowManyLeadQueueWorkers() {
        func text(_ sessions: Int, leads: Int, headless: Int = 0) -> String? {
            CloseConfirmation.quitKeepingOrEnding(
                runningOn: .init(busyPaneCount: 0, inAppPaneCount: 0, sessionCount: sessions, headlessCount: headless,
                                 idleCount: sessions - headless, queueLeadCount: leads),
                confirmSessionClose: true)?.informativeText
        }
        let keep = "They can keep running in the background until you open Cortland again."
        XCTAssertEqual(text(3, leads: 0), "3 agents are idle. " + keep)
        XCTAssertEqual(text(3, leads: 1), "3 agents are idle. 1 of them leads queue workers. " + keep)
        XCTAssertEqual(text(3, leads: 2), "3 agents are idle. 2 of them lead queue workers. " + keep)
        XCTAssertEqual(text(3, leads: 1, headless: 1), "2 agents are idle. 1 of them leads queue workers. "
            + "1 runs in the background, with no pane. " + keep)
        XCTAssertEqual(text(1, leads: 1), "1 agent is idle. It leads queue workers. "
            + "It can keep running in the background until you open Cortland again.")
    }

    func testABusyQuitWithConfirmCloseOffSaysNothingOfLeads() {
        func ask(leads: Int, confirm: Bool) -> CloseConfirmation? {
            .quitKeepingOrEnding(runningOn: .init(busyPaneCount: 1, inAppPaneCount: 0, sessionCount: 2, workingCount: 1,
                                                  idleCount: 1, queueLeadCount: leads), confirmSessionClose: confirm)
        }
        XCTAssertNotNil(ask(leads: 1, confirm: false))
        XCTAssertEqual(ask(leads: 1, confirm: false), ask(leads: 0, confirm: false))
        XCTAssertEqual(ask(leads: 1, confirm: true)?.informativeText.contains("1 of them leads queue workers."), true)
    }

    // MARK: - What the closing panes lead

    private final class Host: AutomationHost {
        var tabs: [TabModel] = []
        var automationTabs: [TabModel] { tabs }
        var activeAutomationTabID: UUID? { tabs.first?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        let controller = PaneSplitController(config: Config())
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) -> Bool { false }
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private func openTab(_ count: Int, in host: Host) -> [PaneModel] {
        let tab = TabModel(createInitialPane: false)
        for _ in 0..<count { tab.addPane(PaneModel()) }
        host.tabs.append(tab)
        return tab.panes
    }

    private func item(_ id: String, _ title: String, _ state: QueueState) -> QueueLeadWork.Item {
        var it = QueueLeadWork.Item()
        it.id = id
        it.title = title
        it.state = state
        if Queue.started(state) {
            it.task = "t" + id.dropFirst()
            it.worker = it.task + ".1"
        }
        return it
    }

    private func task(_ id: String, lead: UUID, workers: [(UUID, String)]) -> TaskBoard.Task {
        TaskBoard.Task(id: id, title: id, request: "", leadPane: lead, file: "/tmp/none/\(id).md", created: Date(),
                       workers: workers.enumerated().map {
                           TaskBoard.Worker(id: "\(id).\($0.offset + 1)", paneID: $0.element.0, role: "", part: "", doneWhen: "",
                                            command: "claude", status: $0.element.1)
                       }, nextWorker: workers.count + 1)
    }

    private func leadWork(_ pane: PaneModel, _ items: [QueueLeadWork.Item]) -> QueueLeadWork {
        QueueLeadWork(root: "/r", pane: pane.id.uuidString.lowercased(), label: "plan", items: items)
    }

    func testAnIdleLeadStillAsksAndOneThatIsFinishedOrHasNoAgentDoesNot() {
        let host = Host(), coordinator = AutomationCoordinator(host: host)
        let lead = openTab(1, in: host)[0]
        func ask() -> CloseConfirmation? { closing(coordinator.leads(closing: [lead])) }
        coordinator.desk.queueLeads = [leadWork(lead, [item("qaaaa", "Index", .running), item("qbbbb", "Rank", .ready)])]
        XCTAssertFalse(coordinator.isActiveQueueLead(lead))
        XCTAssertEqual(ask()?.informativeText, today, "no agent runs in it")
        for state in [AgentState.done, .ready, .working] {
            lead.agentState = state
            XCTAssertTrue(coordinator.isActiveQueueLead(lead))
            XCTAssertEqual(ask()?.messageText, "This pane leads 1 active worker", "\(state)")
        }
        lead.agentState = .done
        coordinator.desk.queueLeads = [leadWork(lead, [item("qbbbb", "Rank", .ready), item("qcccc", "Later", .draft)])]
        XCTAssertEqual(ask()?.informativeText, "Questions from Rank will come to you instead." + again)
        // Only drafts, then nothing unfinished.
        for leads in [[leadWork(lead, [item("qcccc", "Later", .draft)])], []] {
            coordinator.desk.queueLeads = leads
            XCTAssertFalse(coordinator.isActiveQueueLead(lead))
            XCTAssertEqual(ask()?.messageText, "Close this pane?")
            XCTAssertEqual(ask()?.informativeText, today)
        }
    }

    func testATasksLeadCountsOnlyWorkersStillWorking() {
        let host = Host(), coordinator = AutomationCoordinator(host: host)
        let panes = openTab(4, in: host), lead = panes[0]
        lead.agentState = .done
        coordinator.desk.tasks["tk3f9"] = task("tk3f9", lead: lead.id, workers: [
            (panes[1].id, "working"), (panes[2].id, "reported"), (panes[3].id, "waiting on lead"), (UUID(), "working"),
        ])
        XCTAssertEqual(coordinator.leads(closing: [lead]), Leads(taskWorkers: ["tk3f9.1", "tk3f9.3"], taskLeadCount: 1))
        coordinator.desk.tasks["tk3f9"]?.done = true
        XCTAssertEqual(closing(coordinator.leads(closing: [lead]))?.informativeText, today)
    }

    func testWorkersThatCloseWithTheirTabAreNotCounted() {
        let host = Host(), coordinator = AutomationCoordinator(host: host)
        let tab = openTab(3, in: host), other = openTab(1, in: host)[0], lead = tab[0]
        lead.agentState = .done
        let here = item("qaaaa", "Index", .running), there = item("qbbbb", "Query", .running)
        coordinator.desk.tasks[here.task] = task(here.task, lead: TaskBoard.queueLead, workers: [(tab[1].id, "working")])
        coordinator.desk.tasks[there.task] = task(there.task, lead: TaskBoard.queueLead, workers: [(other.id, "working")])
        coordinator.desk.tasks["tk3f9"] = task("tk3f9", lead: lead.id, workers: [(tab[2].id, "working")])
        coordinator.desk.queueLeads = [leadWork(lead, [here, there])]
        XCTAssertEqual(closing(coordinator.leads(closing: [lead]))?.messageText, "This pane leads 3 active workers")
        let c = closing(coordinator.leads(closing: tab), target: "tab")
        XCTAssertEqual(c?.messageText, "This tab leads 1 active worker")
        XCTAssertEqual(c?.informativeText, "Query will keep running, and its questions will come to you instead." + again)
        // None left.
        coordinator.desk.queueLeads = [leadWork(lead, [here])]
        XCTAssertEqual(closing(coordinator.leads(closing: tab), target: "tab")?.messageText, "Close this tab?")
        XCTAssertEqual(closing(coordinator.leads(closing: tab), target: "tab")?.informativeText, today)
    }

    /// In the alert as it runs: the button Return presses (AppKit's default
    /// one; it takes the key only in the active app), and the one Escape,
    /// really pressed, answers with.
    private func keys(in confirmation: CloseConfirmation?) throws -> [String?] {
        let alert = MainWindowController.alert(for: try XCTUnwrap(confirmation))
        var byReturn: String?
        let press = Timer(timeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                byReturn = alert.window.defaultButtonCell?.title
                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: alert.window.windowNumber, context: nil, characters: "\u{1B}",
                                            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) {
                    _ = alert.window.performKeyEquivalent(with: e)
                }
            }
        }
        let giveUp = Timer(timeInterval: 2, repeats: false) { _ in MainActor.assumeIsolated { NSApp.abortModal() } }
        for t in [press, giveUp] { RunLoop.main.add(t, forMode: .common) }
        let answer = alert.runModal()
        giveUp.invalidate()
        let index = answer.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return [byReturn, alert.buttons.indices.contains(index) ? alert.buttons[index].title : nil]
    }

    func testReturnAndEscapeCancelClosingALead() throws {
        _ = NSApplication.shared
        let leads = Leads(inProgress: ["Index"], queueLeadCount: 1)
        XCTAssertEqual(MainWindowController.alert(for: try XCTUnwrap(closing(leads))).buttons.map(\.title), ["Close", "Cancel"])
        XCTAssertEqual(try keys(in: closing(leads)), ["Cancel", "Cancel"])
        // The others are as they were.
        XCTAssertEqual(try keys(in: closing(nil)), ["Close", "Cancel"])
        XCTAssertEqual(try keys(in: closing(leads, files: ["a.txt"])), ["Save", "Cancel"])
    }

    /// The alerts, saved under the temporary folder.
    func testTheLeadAlertsAreSaved() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-close-lead")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let both = Leads(inProgress: ["Index the notes", "Search as you type", "Rank"], taskWorkers: ["tk3f9.1 reviewer"],
                         queueLeadCount: 1, taskLeadCount: 1)
        for (name, confirmation) in [
            ("queue", closing(Leads(inProgress: ["Index the notes", "Search as you type"], queueLeadCount: 1))),
            ("to-start", closing(Leads(toStart: ["Index the notes"], queueLeadCount: 1))),
            ("both", closing(both)),
            ("unsaved", closing(Leads(inProgress: ["Index the notes"], queueLeadCount: 1), target: "tab", files: ["main.swift"])),
        ] {
            let alert = MainWindowController.alert(for: try XCTUnwrap(confirmation))
            alert.window.appearance = NSAppearance(named: .aqua)
            alert.layout()
            let view = try XCTUnwrap(alert.window.contentView)
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.white.cgColor
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
        }
    }
}
