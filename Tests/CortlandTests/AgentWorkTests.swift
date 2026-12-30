import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandTelemetryCore
import XCTest
@testable import Cortland

/// What each agent is doing and what it's for (cortlandd's `agent_work`): on
/// its row in the Agents panel, and in its tab's and its header's tooltips.
/// Under the names of cortland-linux's tests/cortland_tests.cpp. Pictures are
/// saved under the temporary folder.
@MainActor
final class AgentWorkTests: XCTestCase {
    private typealias D = AgentDashboardViewController

    private final class Host: AutomationHost, PaneSplitControllerDelegate, AgentDashboardDelegate {
        var tabs: [TabModel] = []
        var headless: [D.HeadlessEntry] = []
        var automationTabs: [TabModel] { tabs }
        var activeAutomationTabID: UUID? { tabs.first?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { nil }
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
        func paneSplitController(_ controller: PaneSplitController, goTo target: PaneTaskTag.Target) {}
        func agentDashboardTabs(_ dashboard: D) -> [TabModel] { tabs }
        func agentDashboardHeadless(_ dashboard: D) -> [D.HeadlessEntry] { headless }
        func agentDashboard(_ dashboard: D, didSelectPane paneID: UUID) {}
        func agentDashboard(_ dashboard: D, didRequestTurnChangesIn repositoryPath: String, followingPane paneID: UUID,
                            focusedFilePath: String?) {}
    }

    private var host: Host!
    private var coordinator: AutomationCoordinator!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        host = Host()
        coordinator = AutomationCoordinator(host: host)
        AgentWork.load(nil)
    }

    override func tearDown() async throws {
        AgentWork.load(nil)
        windows = []
        coordinator = nil
        host = nil
    }

    // MARK: - Fixtures

    private func doing(_ text: String, _ minutes: Int) -> JSONValue {
        .object(["text": .string(text), "since": .string(Queue.now(ms: true, at: Date(timeIntervalSinceNow: Double(-60 * minutes - 5))))])
    }

    private func work(_ text: String = "", _ minutes: Int = 0, _ what: String = "", _ id: String = "", _ title: String = "",
                      more: Int = 0, worker: JSONValue? = nil) -> JSONValue {
        var o: [String: JSONValue] = [:]
        if !text.isEmpty { o["doing"] = doing(text, minutes) }
        if !what.isEmpty {
            var on: [String: JSONValue] = ["as": .string(what), "id": .string(id), "title": .string(title)]
            if more > 0 { on["more"] = .number(Double(more)) }
            o["for"] = .object(on)
        }
        if let worker { o["worker"] = worker }
        return .object(o)
    }

    private func tell(_ panes: [(UUID, JSONValue)]) {
        coordinator.handleDaemonStateEvent(["kind": .string("agent_work"), "panes": .object(
            Dictionary(uniqueKeysWithValues: panes.map { ($0.0.uuidString.lowercased(), $0.1) }))])
    }

    private func window(_ vc: NSViewController, _ size: NSSize) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        settle()
    }

    private func settle() {
        for _ in 0..<5 {
            windows.forEach { $0.contentView?.layoutSubtreeIfNeeded() }
            RunLoop.main.run(until: Date() + 0.02)
        }
    }

    private func image(_ view: NSView) throws -> NSBitmapImageRep {
        view.wantsLayer = true
        if view.layer?.backgroundColor == nil { view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor }
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        return rep
    }

    private func save(_ rep: NSBitmapImageRep, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-agent-work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    /// The view as drawn, with the tooltip it has now in a box drawn here
    /// under it: only a pointer makes AppKit draw the real one.
    private func save(_ view: NSView, tooltip: String, at x: CGFloat, _ name: String) throws {
        let rep = try image(view), size = view.bounds.size
        let text = NSAttributedString(string: tooltip, attributes: [.font: NSFont.toolTipsFont(ofSize: 0), .foregroundColor: NSColor.white])
        let box = text.size(), height = size.height + box.height + 24
        let picture = NSImage(size: NSSize(width: size.width, height: height), flipped: true) { _ in
            NSColor(white: 0.08, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: size.width, height: height).fill()
            rep.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            let frame = NSRect(x: x, y: size.height + 6, width: box.width + 12, height: box.height + 8)
            NSColor(white: 0.24, alpha: 1).setFill()
            NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()
            text.draw(at: NSPoint(x: frame.minX + 6, y: frame.minY + 4))
            return true
        }
        try save(try XCTUnwrap(picture.tiffRepresentation.flatMap(NSBitmapImageRep.init)), name)
    }

    // MARK: - The Agents panel

    func test_agentRowsSayWhatTheyDoAndWhatFor() throws {
        func pane(_ name: String, _ state: AgentState, _ minutes: Int) -> PaneModel {
            let pane = PaneModel(), tab = TabModel(createInitialPane: false)
            pane.name = name
            pane.currentDirectory = "/r/orchard"
            pane.agentState = state
            pane.agentStateChangedAt = Date(timeIntervalSinceNow: Double(-60 * minutes - 5))
            tab.addPane(pane)
            host.tabs.append(tab)
            return pane
        }
        let asks = pane("Rename it", .ready, 1), fix = pane("Fix the PR", .working, 20), lead = pane("Plan the work", .done, 8)
        let planner = pane("Plan search", .working, 3), plain = pane("Look around", .working, 2), codex = pane("Codex", .working, 9)
        let over = pane("Tidy up", .done, 4), silent = pane("sh", .idle, 1)
        let worker = UUID(), reviewer = UUID()
        func headless(_ id: UUID, _ name: String, _ minutes: Int) -> D.HeadlessEntry {
            var it = HeadlessWorker(paneID: id, sessionID: name)
            it.name = name
            it.state = .working
            it.stateChangedAt = Date(timeIntervalSinceNow: Double(-60 * minutes - 5))
            return D.HeadlessEntry(worker: it)
        }
        host.headless = [headless(worker, "worker", 30), headless(reviewer, "reviewer", 3)]
        let long = "Stop the timeout when the server takes longer than a minute to answer"
        let vc = D()
        vc.delegate = host
        window(vc, NSSize(width: 340, height: 760))
        tell([(asks.id, work("Running tests", 6, "working", "qasks", "Rename it")),
              (fix.id, work("Running the checks", 4, "fixing", "sswvc", "Import from CSV")),
              (lead.id, work("", 0, "leads", "qczcd", long, worker: doing("Running tests", 6))),
              (planner.id, work("Editing files", 0, "leads", "qidx2", "Index", more: 2)),
              (worker, work("Running tests", 6, "working", "qczcd", long)),
              (reviewer, work("Reading the code", 1, "reviewing", "qrevw", "Shorter names")),
              (plain.id, work("Editing files", 0)), (silent.id, work("Running the checks", 2))])
        settle()

        func row(_ id: UUID) throws -> D.Row { try XCTUnwrap(vc.rows.first { $0.paneID == id }) }
        /// A state's own time has seconds, which go by.
        func minutes(_ text: String) -> String { text.replacingOccurrences(of: #"(\d+m) \d+s"#, with: "$1", options: .regularExpression) }
        func says(_ id: UUID) throws -> String { minutes(D.statusText(try row(id))) + " | " + D.workForText(try row(id)) }
        XCTAssertEqual(try says(fix.id), "Running the checks · 4m | Fixing sswvc · Import from CSV")
        XCTAssertEqual(try says(worker), "Running tests · 6m | Working on qczcd · \(long)")
        XCTAssertEqual(try says(reviewer), "Reading the code · 1m | Reviewing qrevw · Shorter names")
        XCTAssertEqual(try says(planner.id), "Editing files | Leads qidx2 and 2 more · Index")
        // Its worker's, and never as the lead's own.
        XCTAssertEqual(try says(lead.id), "Done · 8m | Leads qczcd · its worker is running tests · 6m")
        XCTAssertEqual(try says(plain.id), "Editing files | ", "no queue work")
        // It doesn't say, or needs the person, or is done: its state, as ever.
        XCTAssertEqual(try says(codex.id), "Working · 9m | ")
        XCTAssertEqual(try says(asks.id), "Needs input · 1m | Working on qasks · Rename it")
        XCTAssertEqual(try says(over.id), "Done · 4m | ")
        XCTAssertFalse(vc.rows.contains { $0.paneID == silent.id }, "a shell isn't an agent's row")

        // A queue worker's task isn't said twice; another worker's still is.
        var one = try row(worker)
        one.task = "tqueu · Queue qczcd"
        XCTAssertEqual(D.statusText(one), "Running tests · 6m")
        one.work["for"] = nil
        XCTAssertEqual(D.statusText(one), "Running tests · 6m  ·  tqueu · Queue qczcd")

        // As drawn: every line there, in its row, one line high.
        let table = try XCTUnwrap(SidebarPanelFixtures.all(vc.view, NSTableView.self).first)
        func label(_ text: String) -> NSTextField? {
            SidebarPanelFixtures.all(table, NSTextField.self).first { minutes($0.stringValue) == text && !$0.isHiddenOrHasHiddenAncestor }
        }
        for id in [fix.id, worker, reviewer, planner.id, lead.id, asks.id] {
            let text = D.workForText(try row(id)), line = try XCTUnwrap(label(text), text)
            XCTAssertEqual(line.toolTip, text)
            XCTAssertEqual(line.textColor, AppTheme.secondaryText)
            XCTAssertEqual(line.lineBreakMode, .byTruncatingTail)
            XCTAssertNotNil(label(minutes(D.statusText(try row(id)))), text)
        }
        for i in 0..<table.numberOfRows {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: i, makeIfNecessary: true))
            cell.layoutSubtreeIfNeeded()
            for part in SidebarPanelFixtures.all(cell, NSTextField.self) where !part.isHiddenOrHasHiddenAncestor {
                XCTAssertTrue(cell.bounds.insetBy(dx: -1, dy: -1).contains(part.convert(part.bounds, to: cell)), "\(part.stringValue) is cut")
            }
        }
        try save(try image(vc.view), "agents-panel")

        // Row height counts the line.
        var without = try row(fix.id)
        let with = D.rowHeight(without)
        without.work["for"] = nil
        XCTAssertLessThan(D.rowHeight(without), with)

        // Its turn ends: what it does goes, what it's for stays while that's so.
        fix.agentState = .done
        tell([(fix.id, work("", 0, "fixing", "sswvc", "Import from CSV")), (plain.id, .object([:]))])
        settle()
        XCTAssertTrue(try says(fix.id).hasPrefix("Done · "))
        XCTAssertTrue(try says(fix.id).hasSuffix(" | Fixing sswvc · Import from CSV"))
        XCTAssertEqual(try says(plain.id), "Working · 2m | ")
        XCTAssertEqual(try says(worker), "Running tests · 6m | Working on qczcd · \(long)", "not in the event")
        // cortlandd went, and what it said with it.
        AgentWork.load(nil)
        settle()
        XCTAssertEqual(try says(worker), "Working · 30m | ")
    }

    // MARK: - Tooltips

    func test_tabAndHeaderTooltipsSayWhatAnAgentDoes() throws {
        func tab(_ title: String, _ count: Int) -> TabModel {
            let tab = TabModel(createInitialPane: false)
            tab.title = title
            for _ in 0..<count {
                let pane = PaneModel()
                pane.view = NSView()
                tab.addPane(pane)
            }
            host.tabs.append(tab)
            return tab
        }
        let fixing = tab("Fix the PR", 1), planning = tab("Plan the work", 2), shell = tab("server", 1)
        planning.activePaneIndex = 0
        let fix = fixing.panes[0], lead = planning.panes[0], beside = planning.panes[1]
        shell.lastCommandTooltip = "npm start: exit 1"
        fixing.lastCommandTooltip = "git status: exit 0"

        // Told before the tabs are drawn, and after.
        tell([(fix.id, work("Running the checks", 4, "fixing", "sswvc", "Import from CSV"))])
        let barHost = NSViewController()
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 720, height: 36))
        barHost.view = bar
        window(barHost, NSSize(width: 720, height: 36))
        bar.updateTabs(host.tabs, activeIndex: 1)
        settle()
        func tips() -> [String] {
            SidebarPanelFixtures.all(bar, NSButton.self).compactMap(\.toolTip).filter { tip in
                host.tabs.contains { tip.hasPrefix($0.title) }
            }
        }
        let checks = "Fix the PR\nRunning the checks · 4m\nFixing sswvc · Import from CSV\ngit status: exit 0"
        XCTAssertEqual(tips(), [checks, "Plan the work", "server\nnpm start: exit 1"])
        tell([(lead.id, work("", 0, "leads", "qczcd", "Stop the timeout", worker: doing("Running tests", 6)))])
        let leading = "Plan the work\nLeads qczcd · its worker is running tests · 6m"
        XCTAssertEqual(tips(), [checks, leading, "server\nnpm start: exit 1"])
        XCTAssertEqual(host.tabs.map(\.title), ["Fix the PR", "Plan the work", "server"], "titles don't change")
        try save(bar, tooltip: tips()[0], at: 8, "tab-tooltip-fix")
        try save(bar, tooltip: tips()[1], at: 240, "tab-tooltip-lead")
        // Drawn again (a new active tab), it says the same.
        bar.updateTabs(host.tabs, activeIndex: 0)
        settle()
        XCTAssertEqual(tips(), [checks, leading, "server\nnpm start: exit 1"])
        // Its active pane's, not another's.
        tell([(beside.id, work("Building", 0))])
        XCTAssertEqual(tips()[1], leading)
        planning.activePaneIndex = 1
        bar.updateTabs(host.tabs, activeIndex: 1)
        XCTAssertEqual(tips()[1], "Plan the work\nBuilding")
        planning.activePaneIndex = 0

        // Split: each pane's header has its own.
        let split = PaneSplitController(config: Config())
        split.delegate = host
        window(split, NSSize(width: 900, height: 160))
        split.rebuildSplitView(for: planning)
        settle()
        func header(_ pane: PaneModel) throws -> PaneHeaderView {
            let headers = SidebarPanelFixtures.all(split.view, PaneHeaderView.self).filter { !$0.isHiddenOrHasHiddenAncestor }
            return try XCTUnwrap(headers.first { h in
                SidebarPanelFixtures.all(h, NSTextField.self).contains { $0.stringValue.hasPrefix("#\(pane.shortID)") }
            })
        }
        XCTAssertEqual(try header(lead).toolTip, "Leads qczcd · its worker is running tests · 6m")
        XCTAssertEqual(try header(beside).toolTip, "Building")
        try save(split.view, tooltip: try XCTUnwrap(header(lead).toolTip), at: 60, "pane-header-tooltip-lead")
        // The short id keeps the full one.
        let idTip = "Pane id \(lead.id.uuidString.lowercased())"
        XCTAssertEqual(try header(lead).view(NSView(), stringForToolTip: 0, point: .zero, userData: nil), idTip)

        // As it does something else, then nothing more.
        tell([(lead.id, work("Reading the code", 1, "leads", "qczcd", "Stop the timeout")), (beside.id, .object([:]))])
        let reading = "Reading the code · 1m\nLeads qczcd · Stop the timeout"
        XCTAssertEqual(try header(lead).toolTip, reading)
        XCTAssertEqual(try header(beside).toolTip, "Pane id \(beside.id.uuidString.lowercased())")
        bar.updateTabs(host.tabs, activeIndex: 1)
        XCTAssertEqual(tips()[1], "Plan the work\n" + reading)
        try save(split.view, tooltip: reading, at: 60, "pane-header-tooltip-lead-turn")
        tell([(lead.id, .object([:])), (fix.id, .object([:]))])
        XCTAssertEqual(tips(), ["Fix the PR\ngit status: exit 0", "Plan the work", "server\nnpm start: exit 1"])
        XCTAssertEqual(try header(lead).toolTip, idTip)
    }
}
