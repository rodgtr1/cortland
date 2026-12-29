import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandTelemetryCore
import XCTest
@testable import Cortland

/// A pane says who it leads, or who leads it: the header of a queue's lead and
/// of its workers, what a click there does, and the Agents panel's grouping.
/// What cortlandd says is fed in as its events.
@MainActor
final class QueueLeadHeaderTests: XCTestCase {
    private typealias D = AgentDashboardViewController

    private final class Host: AutomationHost, PaneSplitControllerDelegate {
        var tabs: [TabModel] = []
        var controllers: [UUID: PaneSplitController] = [:]
        var went: [PaneTaskTag.Target] = []
        var automationTabs: [TabModel] { tabs }
        var activeAutomationTabID: UUID? { tabs.first?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controllers[tabID] }
        func automationCreateNewTab(workingDirectory: String?) -> Bool { false }
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
        func paneSplitController(_ controller: PaneSplitController, didAddPane pane: PaneModel, at index: Int) {}
        func paneSplitController(_ controller: PaneSplitController, didActivatePane pane: PaneModel, at index: Int) {}
        func paneSplitController(_ controller: PaneSplitController, didClosePane pane: PaneModel, at index: Int) {}
        func paneSplitController(_ controller: PaneSplitController, goTo target: PaneTaskTag.Target) { went.append(target) }
    }

    private final class Inbox: AgentDashboardDelegate {
        let tabs: [TabModel]
        let headless: [D.HeadlessEntry]
        init(tabs: [TabModel], headless: [D.HeadlessEntry]) {
            self.tabs = tabs
            self.headless = headless
        }
        func agentDashboardTabs(_ dashboard: D) -> [TabModel] { tabs }
        func agentDashboardHeadless(_ dashboard: D) -> [D.HeadlessEntry] { headless }
        func agentDashboard(_ dashboard: D, didSelectPane paneID: UUID) {}
        func agentDashboard(_ dashboard: D, didRequestTurnChangesIn repositoryPath: String, followingPane paneID: UUID,
                            focusedFilePath: String?) {}
    }

    private let repo = "/r/repo"
    private var host: Host!
    private var coordinator: AutomationCoordinator!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        host = Host()
        coordinator = AutomationCoordinator(host: host)
    }

    override func tearDown() async throws {
        windows = []
        coordinator = nil
        host = nil
    }

    // MARK: - Fixtures

    /// A tab of `count` terminal panes with no shell in them, in a window.
    private func openTab(_ count: Int, width: CGFloat = 900) -> TabModel {
        let tab = TabModel(createInitialPane: false)
        for _ in 0..<count {
            let pane = PaneModel()
            pane.view = NSView()
            tab.addPane(pane)
        }
        let controller = PaneSplitController(config: Config())
        controller.delegate = host
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 160), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: width, height: 160))
        controller.rebuildSplitView(for: tab)
        windows.append(window)
        host.tabs.append(tab)
        host.controllers[tab.id] = controller
        settle()
        return tab
    }

    private func settle() {
        for _ in 0..<4 {
            windows.forEach { $0.contentView?.layoutSubtreeIfNeeded() }
            RunLoop.main.run(until: Date() + 0.02)
        }
    }

    private func item(_ id: String, _ title: String, _ state: QueueState, stack: String? = "sabcd", asked: Bool = false)
        -> QueueLeadWork.Item {
        var it = QueueLeadWork.Item()
        it.id = id
        it.title = title
        it.state = state
        it.asked = asked
        it.unit = stack ?? id
        it.inStack = stack != nil
        it.unitTitle = stack == nil ? title : stack == "sabcd" ? "Search" : "Billing"
        if Queue.started(state) {
            it.task = "t" + id.dropFirst()
            it.worker = it.task + ".1"
        }
        return it
    }

    private func say(_ leads: [(PaneModel, [QueueLeadWork.Item])], label: String = "plan-search") {
        coordinator.handleDaemonStateEvent(["kind": .string("queue_leads"), "leads": .array(leads.map {
            QueueLeadWork(root: repo, pane: $0.0.id.uuidString.lowercased(), label: label, items: $0.1).json
        })])
        settle()
    }

    /// The item's run: a task led by the queue, whose worker is `pane`.
    private func run(_ it: QueueLeadWork.Item, in pane: UUID) {
        var task = TaskBoard.Task(
            id: it.task, title: it.title, request: "", leadPane: TaskBoard.queueLead, file: "/tmp/none/\(it.task).md", created: Date(),
            workers: [TaskBoard.Worker(id: it.worker, paneID: pane, role: it.id, part: "", doneWhen: "", command: "claude",
                                       status: "working")], nextWorker: 2)
        task.queueItem = it.id
        task.queueRoot = repo
        coordinator.desk.tasks[task.id] = task
        coordinator.refreshTaskViews()
    }

    private func leadTask(_ lead: PaneModel, workers: [(PaneModel, String)]) {
        coordinator.desk.tasks["tk3f9"] = TaskBoard.Task(
            id: "tk3f9", title: "Rename", request: "Rename it", leadPane: lead.id, file: "/tmp/none/tk3f9.md", created: Date(),
            workers: workers.enumerated().map {
                TaskBoard.Worker(id: "tk3f9.\($0.offset + 1)", paneID: $0.element.0.id, role: "reviewer", part: "", doneWhen: "",
                                 command: "codex", status: $0.element.1)
            }, nextWorker: 2)
        coordinator.refreshTaskViews()
        settle()
    }

    /// The headers showing in a tab, left to right.
    private func headers(_ tab: TabModel) throws -> [PaneHeaderView] {
        let view = try XCTUnwrap(host.controllers[tab.id]?.view)
        return SidebarPanelFixtures.all(view, PaneHeaderView.self).filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func texts(_ header: PaneHeaderView) -> [String] {
        SidebarPanelFixtures.all(header, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    private func link(_ header: PaneHeaderView, _ text: String) throws -> PaneHeaderLink {
        try XCTUnwrap(SidebarPanelFixtures.all(header, PaneHeaderLink.self).first { $0.stringValue == text && !$0.isHidden })
    }

    /// A real click: what's under the pointer gets it.
    private func click(_ v: NSView) throws {
        let window = try XCTUnwrap(v.window), content = try XCTUnwrap(window.contentView)
        let at = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
        let hit = try XCTUnwrap(content.hitTest(content.superview!.convert(at, from: nil)))
        XCTAssertTrue(hit === v, "\(hit)")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: 1))
            if type == .leftMouseDown { hit.mouseDown(with: e) } else { hit.mouseUp(with: e) }
        }
    }

    /// The menu a click on the header's status opens.
    private func menu(_ header: PaneHeaderView, _ status: String) throws -> NSMenu {
        var opened: [NSMenu] = []
        header.popUp = { menu, _ in opened.append(menu) }
        try click(try link(header, status))
        return try XCTUnwrap(opened.first)
    }

    // MARK: - The lead's header

    func testAQueueLeadAloneInItsTabGetsTheHeader() throws {
        let tab = openTab(1), lead = tab.panes[0]
        XCTAssertTrue(try headers(tab).isEmpty)
        lead.name = "plan-search"
        say([(lead, [item("qaaaa", "Index", .running), item("qbbbb", "Query", .ready)])])
        let header = try XCTUnwrap(headers(tab).first)
        XCTAssertEqual(texts(header), ["#\(lead.shortID)  plan-search  lead · Search", "1 worker"])
        XCTAssertEqual(lead.taskTag?.tone, .quiet)
        XCTAssertFalse(lead.isWorkerPane)
    }

    func testTheStatusCountsWhatIsInProgressToStartOrWaitingOnTheLead() {
        let lead = openTab(1).panes[0]
        func status(_ items: [QueueLeadWork.Item]) -> String? {
            say([(lead, items)])
            return lead.taskTag?.status
        }
        XCTAssertEqual(status([item("qaaaa", "A", .running), item("qbbbb", "B", .checking), item("qcccc", "C", .blocked),
                               item("qdddd", "D", .review), item("qeeee", "E", .ready)]), "4 workers")
        XCTAssertEqual(status([item("qaaaa", "A", .ready), item("qbbbb", "B", .stale), item("qcccc", "C", .draft)]), "2 to start")
        XCTAssertEqual(status([item("qcccc", "C", .draft)]), "", "drafts alone aren't counted")
        XCTAssertEqual(lead.taskTag?.role, "lead · Search")
        XCTAssertEqual(status([item("qaaaa", "A", .blocked, asked: true), item("qbbbb", "B", .review, asked: true),
                               item("qcccc", "C", .running)]), "2 waiting on lead")
        XCTAssertEqual(lead.taskTag?.tone, .waiting, "as a task lead's")
    }

    func testMoreThanOneStackAndALooseItem() {
        let lead = openTab(1).panes[0]
        func role(_ items: [QueueLeadWork.Item]) -> String? {
            say([(lead, items)])
            return lead.taskTag?.role
        }
        XCTAssertEqual(role([item("qaaaa", "A", .running), item("qbbbb", "B", .ready, stack: "sefgh")]), "lead · 2 stacks")
        XCTAssertEqual(role([item("qaaaa", "Fix the button", .running, stack: nil)]), "lead · Fix the button")
        XCTAssertEqual(role([item("qaaaa", "A", .running, stack: nil), item("qbbbb", "B", .ready, stack: nil)]), "lead · 2 items")
    }

    func testTheHeaderGoesWhenTheStackFinishesAndWhenTheLeadChanges() throws {
        let one = openTab(1), two = openTab(1)
        let work = [item("qaaaa", "Index", .running)]
        say([(one.panes[0], work)])
        XCTAssertEqual(try headers(one).count, 1)
        // The lead changed to another pane.
        say([(two.panes[0], work)])
        XCTAssertNil(one.panes[0].taskTag)
        XCTAssertTrue(try headers(one).isEmpty)
        XCTAssertEqual(try headers(two).count, 1)
        // Nothing it leads is unfinished.
        say([])
        XCTAssertNil(two.panes[0].taskTag)
        XCTAssertTrue(try headers(two).isEmpty)
    }

    func testAWindowThatAttachesHasItAndOneThatLosesCortlanddDoesNot() {
        let lead = openTab(1).panes[0]
        let work = QueueLeadWork(root: repo, pane: lead.id.uuidString.lowercased(), label: "x", items: [item("qaaaa", "A", .running)])
        coordinator.hydrateFromDaemonSnapshot(["queueLeads": .array([work.json])])
        XCTAssertEqual(coordinator.desk.queueLeads, [work])
        XCTAssertEqual(lead.taskTag?.status, "1 worker")
        coordinator.detachDaemonControlClient()
        XCTAssertNil(lead.taskTag)
    }

    // MARK: - The menu

    func testTheMenuGoesToAWorkersPaneOrToTheItemWithNoPaneOpen() throws {
        let tab = openTab(1), workers = openTab(1)
        let open = item("qaaaa", "Index", .running), headless = item("qbbbb", "Query", .blocked, asked: true)
        run(open, in: workers.panes[0].id)
        run(headless, in: UUID())
        say([(tab.panes[0], [open, headless, item("qcccc", "Rank", .ready)])])
        let menu = try menu(try XCTUnwrap(headers(tab).first), "1 waiting on lead")
        XCTAssertEqual(menu.items.map(\.title), ["Index · running", "Query · waiting on lead"])
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 1)
        XCTAssertEqual(host.went, [.pane(workers.panes[0].id), .queueItem(id: "qbbbb", root: repo)])
    }

    func testNothingInProgressHasNoMenuAndNoPointingHand() throws {
        let tab = openTab(1)
        say([(tab.panes[0], [item("qaaaa", "Index", .ready)])])
        let header = try XCTUnwrap(headers(tab).first)
        var opened = 0
        header.popUp = { _, _ in opened += 1 }
        let status = try link(header, "1 to start")
        XCTAssertNil(status.onClick, "the pointing hand is there only with one")
        XCTAssertNil(status.toolTip)
        try click(status)
        XCTAssertEqual(opened, 0)
        say([(tab.panes[0], [item("qaaaa", "Index", .running)])])
        XCTAssertNotNil(try link(header, "1 worker").onClick)
    }

    func testATaskLeadsStatusOpensTheSameMenu() throws {
        let tab = openTab(2)
        leadTask(tab.panes[0], workers: [(tab.panes[1], "working")])
        let menu = try menu(try XCTUnwrap(headers(tab).first), "1 worker")
        XCTAssertEqual(menu.items.map(\.title), ["reviewer · working"])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(host.went, [.pane(tab.panes[1].id)])
    }

    func testAPaneThatLeadsATaskAndAStackKeepsOneHeader() throws {
        let tab = openTab(2), lead = tab.panes[0]
        leadTask(lead, workers: [(tab.panes[1], "working")])
        say([(lead, [item("qaaaa", "Index", .running), item("qbbbb", "Query", .review)])])
        XCTAssertEqual(lead.taskTag?.title, "tk3f9")
        XCTAssertEqual(lead.taskTag?.role, "lead · Rename")
        let menu = try menu(try XCTUnwrap(headers(tab).first), "3 workers")
        XCTAssertEqual(menu.items.map(\.title), ["reviewer · working", "Index · running", "Query · review"])
        // What waits is added too.
        leadTask(lead, workers: [(tab.panes[1], "reported")])
        say([(lead, [item("qaaaa", "Index", .blocked, asked: true)])])
        XCTAssertEqual(lead.taskTag?.status, "2 waiting on lead")
        // The stack done, the task's own header stays.
        say([])
        XCTAssertEqual(lead.taskTag?.status, "1 waiting on lead")
        XCTAssertEqual(lead.taskTag?.leads.count, 1)
    }

    // MARK: - "led by"

    func testAWorkersPaneSaysWhoLeadsItAndAClickGoesThere() throws {
        let lead = openTab(1).panes[0], tab = openTab(1)
        let work = item("qaaaa", "Index", .running)
        run(work, in: tab.panes[0].id)
        settle()
        var header = try XCTUnwrap(headers(tab).first)
        XCTAssertFalse(texts(header).contains { $0.hasPrefix("led by") }, "no lead")
        say([(lead, [work])])
        header = try XCTUnwrap(headers(tab).first)
        XCTAssertEqual(texts(header), ["#\(tab.panes[0].shortID)  \(work.worker)  qaaaa", "led by plan-search", "working"])
        try click(try link(header, "led by plan-search"))
        XCTAssertEqual(host.went, [.pane(lead.id)])
        // A lead that isn't open here, then none.
        say([(PaneModel(), [work])])
        XCTAssertNil(tab.panes[0].taskTag?.ledBy)
        say([(lead, [work])])
        XCTAssertNotNil(tab.panes[0].taskTag?.ledBy)
        say([])
        XCTAssertNil(tab.panes[0].taskTag?.ledBy)
        XCTAssertEqual(tab.panes[0].taskTag?.status, "working")
    }

    /// In a narrow split the texts are cut, never laid over each other. The
    /// headers are saved under the temporary folder.
    func testTheHeadersFitAndAreSaved() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-lead-header")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let index = item("qaaaa", "Index", .running), query = item("qbbbb", "Query", .blocked, asked: true)
        for (name, width) in [("wide", 1100), ("narrow", 460)] as [(String, CGFloat)] {
            for waiting in [false, true] {
                host.tabs = []
                let tab = openTab(2, width: width)
                tab.panes[0].name = "plan-search"
                run(index, in: tab.panes[1].id)
                say([(tab.panes[0], waiting ? [index, query] : [index])])
                for header in try headers(tab) {
                    let parts = SidebarPanelFixtures.all(header, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }
                        .map { $0.convert($0.bounds, to: header) }.sorted { $0.minX < $1.minX }
                    for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertLessThanOrEqual(a.maxX, b.minX + 4.5, "\(name) \(parts)") }
                    XCTAssertTrue(parts.allSatisfy { $0.height < 20 }, "\(name): on one line")
                    XCTAssertLessThanOrEqual(parts.last?.maxX ?? 0, header.bounds.maxX - 30, name)
                }
                let view = try XCTUnwrap(host.controllers[tab.id]?.view)
                try save(view, to: folder.appendingPathComponent("\(name)-\(waiting ? "waiting" : "working").png"))
            }
        }
        host.tabs = []
        let alone = openTab(1, width: 620)
        say([(alone.panes[0], [item("qcccc", "Rank", .ready), item("qdddd", "Page", .ready)])])
        try save(try XCTUnwrap(host.controllers[alone.id]?.view), to: folder.appendingPathComponent("alone-to-start.png"))
    }

    // MARK: - The Agents panel

    private func rows(_ headless: [D.HeadlessEntry] = []) -> [D.Row] {
        AgentInbox.sort(D.rows(tabs: host.tabs, held: [], files: TurnChangedFilesStore(), headless: headless))
    }

    func testTheAgentsPanelListsQueueWorkersUnderTheirLead() throws {
        let leadTab = openTab(1), otherTab = openTab(1), workerTab = openTab(1)
        let lead = leadTab.panes[0], other = otherTab.panes[0], worker = workerTab.panes[0]
        other.agentState = .working
        worker.agentState = .working
        let open = item("qaaaa", "Index", .running), hidden = item("qbbbb", "Query", .running)
        let headlessPane = UUID()
        run(open, in: worker.id)
        run(hidden, in: headlessPane)
        let before = rows([D.HeadlessEntry(worker: HeadlessWorker(paneID: headlessPane, sessionID: "h"))])
        XCTAssertTrue(before.allSatisfy { $0.depth == 0 && $0.parentPane == nil })

        say([(lead, [open, hidden])])
        let leads = coordinator.desk.queueLeadOfWorker
        let entry = D.HeadlessEntry(worker: HeadlessWorker(paneID: headlessPane, sessionID: "h"), queueLead: leads[headlessPane]?.paneID)
        // Its lead isn't in the list (no agent has shown up in it): they stay where they were.
        XCTAssertEqual(rows([entry]).map(\.paneID), before.map(\.paneID))
        XCTAssertTrue(rows([entry]).allSatisfy { $0.depth == 0 })

        lead.agentState = .working
        let grouped = rows([entry])
        let at = try XCTUnwrap(grouped.firstIndex { $0.paneID == lead.id })
        XCTAssertEqual(grouped[at].children, 2)
        XCTAssertEqual(Set(grouped[(at + 1)...(at + 2)].map(\.paneID)), [worker.id, headlessPane])
        XCTAssertEqual(grouped.first { $0.paneID == other.id }?.depth, 0)
        // As the panel draws it, saved under the temporary folder.
        lead.name = "plan-search"
        other.name = "tests"
        let inbox = Inbox(tabs: host.tabs, headless: [entry]), panel = D()
        panel.delegate = inbox
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 300), styleMask: [.titled], backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = panel
        window.setContentSize(NSSize(width: 320, height: 300))
        windows.append(window)
        panel.reload()
        settle()
        XCTAssertEqual(panel.rows.map(\.paneID), grouped.map(\.paneID))
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-lead-header")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try save(panel.view, to: folder.appendingPathComponent("agents-panel.png"))
        // What the rows say is what they said.
        for row in grouped where row.depth == 1 {
            let was = try XCTUnwrap(before.first { $0.paneID == row.paneID })
            XCTAssertEqual(D.statusText(row, now: row.since), D.statusText(was, now: was.since))
            XCTAssertEqual(row.title, was.title)
            XCTAssertNil(row.task)
        }
    }

    // MARK: - The queue panel

    /// cortlandd for two repositories, by the folder a request is asked about;
    /// a folder's queue_list waits while it's `held`.
    @MainActor
    private final class TwoQueues {
        var held: Set<String> = []
        private var kept: [(cwd: String, answer: () -> Void)] = []
        private(set) var shown: [String] = []

        var send: QueuePanelModel.Send {
            { [unowned self] request, done in
                MainActor.assumeIsolated {
                    let cwd = request["cwd"] as? String ?? "", action = request["action"] as? String
                    let item: [String: Any] = ["id": "qaaaa", "title": "Index", "state": "running"]
                    let has = cwd == "/r/a"
                    switch action {
                    case "queue_list":
                        let answer = { done(["ok": true, "result": ["root": cwd, "items": has ? [item] : [], "stacks": [],
                                                                    "errors": []] as [String: Any]]) }
                        if self.held.contains(cwd) { self.kept.append((cwd, answer)) } else { answer() }
                    case "queue_show":
                        self.shown.append(cwd)
                        done(has ? ["ok": true, "result": ["item": item]] : ["ok": false, "error": "No queue item qaaaa in \(cwd)"])
                    default:
                        done(["ok": true, "result": [:] as [String: Any]])
                    }
                }
            }
        }

        func letGo() {
            held = []
            let all = kept
            kept = []
            all.forEach { $0.answer() }
        }
    }

    private func queueTab(_ root: String, _ queues: TwoQueues) -> QueuePanelViewController {
        let model = QueuePanelModel(send: queues.send, observeEvents: false)
        let vc = QueuePanelViewController(model: model, inTab: true)
        _ = vc.view
        model.follow(directory: root, paneId: "")
        model.active = true
        return vc
    }

    func testAnItemOpensInTheSidebarWhenItHasThatQueue() {
        let queues = TwoQueues()
        let sidebar = SidebarContainerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        sidebar.queueModel.send = queues.send
        sidebar.setVisible(true)
        sidebar.showPanel(.queue)
        sidebar.queueModel.follow(directory: "/r/a", paneId: "")
        sidebar.queueModel.refresh()
        sidebar.openQueueItem("qaaaa", root: "/r/a", showPanel: {}, openTab: {
            XCTFail("no tab needed")
            return nil
        })
        XCTAssertEqual(sidebar._queueController?.drawerId, "qaaaa")
        XCTAssertEqual(queues.shown, ["/r/a"])
    }

    /// The sidebar has A's queue and goes to a pane in B, whose queue isn't
    /// back yet: A's item is asked of A, in a tab.
    func testAnItemClickedWhileTheSidebarSwitchesRepositoriesLoadsFromItsOwn() {
        let queues = TwoQueues()
        let sidebar = SidebarContainerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        sidebar.queueModel.send = queues.send
        sidebar.setVisible(true)
        sidebar.showPanel(.queue)
        sidebar.queueModel.follow(directory: "/r/a", paneId: "")
        sidebar.queueModel.refresh()
        XCTAssertTrue(sidebar.queueModel.shows("/r/a"))

        queues.held = ["/r/b"]
        sidebar.queueModel.follow(directory: "/r/b", paneId: "")
        sidebar.queueModel.refresh()
        XCTAssertEqual(sidebar.queueModel.root, "/r/a", "B's reply is held back")
        var tab: QueuePanelViewController?
        sidebar.openQueueItem("qaaaa", root: "/r/a", showPanel: { XCTFail("the sidebar is leaving A") }, openTab: {
            tab = queueTab("/r/a", queues)
            return tab
        })
        // The tab's own refresh.
        let deadline = Date() + 5
        while queues.shown.isEmpty && Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertEqual(tab?.drawerId, "qaaaa")
        XCTAssertEqual(Set(queues.shown), ["/r/a"])
        XCTAssertEqual(tab.map { labels($0.view).contains { $0.contains("Index") } }, true)
        queues.letGo()
        XCTAssertNil(sidebar._queueController?.drawerId)
        XCTAssertTrue(sidebar.queueModel.shows("/r/b"))
    }

    /// Showing the panel can itself move it to another repository.
    func testAnItemOpensInATabWhenShowingTheSidebarMovesIt() {
        let queues = TwoQueues()
        let sidebar = SidebarContainerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        sidebar.queueModel.send = queues.send
        sidebar.setVisible(true)
        sidebar.showPanel(.queue)
        sidebar.queueModel.follow(directory: "/r/a", paneId: "")
        sidebar.queueModel.refresh()
        var tabs = 0
        sidebar.openQueueItem("qaaaa", root: "/r/a", showPanel: { sidebar.queueModel.follow(directory: "/r/b", paneId: "") }, openTab: {
            tabs += 1
            return nil
        })
        XCTAssertEqual(tabs, 1)
        XCTAssertNil(sidebar._queueController?.drawerId)
    }

    private func labels(_ view: NSView) -> [String] { SidebarPanelFixtures.all(view, NSTextField.self).map(\.stringValue) }

    private func save(_ view: NSView, to file: URL) throws {
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
    }
}
