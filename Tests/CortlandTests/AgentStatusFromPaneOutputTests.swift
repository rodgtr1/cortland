import XCTest
import AppKit
import CortlandIPCCore
import CortlandTelemetryCore
@testable import Cortland

/// agy and Pi report status as OSC 666 written to their controlling terminal,
/// so the report arrives inside the pane's own output, not over the socket.
/// These run a real pane (a real PTY) whose program writes those bytes, and
/// follow the report to everything that reads agent state: the pane's state
/// (the Agents panel row and the tab dot), `agent_list` over the control
/// socket, and the rail badge's count.
///
/// The program steps through its reports on a FIFO, so each state can be
/// checked while the pane holds it.
@MainActor
final class AgentStatusFromPaneOutputTests: XCTestCase {
    private final class FakeHost: AutomationHost {
        var tabs: [TabModel]
        let controller = PaneSplitController(config: Config())
        init(tabs: [TabModel]) { self.tabs = tabs }
        var automationTabs: [TabModel] { tabs }
        var activeAutomationTabID: UUID? { tabs.first?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { controller }
        func automationCreateNewTab(workingDirectory: String?) -> Bool { false }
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

    private let fm = FileManager.default
    private var root: URL!
    private var fifo: URL!
    private var tab: TabModel!
    private var host: FakeHost!
    private var coordinator: AutomationCoordinator!
    private var terminal: TerminalViewController?

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("osc666-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        fifo = root.appendingPathComponent("step")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        tab = TabModel()
        tab.title = "proj"
        host = FakeHost(tabs: [tab])
        coordinator = AutomationCoordinator(host: host)
    }

    override func tearDown() async throws {
        terminal?.terminateProcess()
        try? fm.removeItem(at: root)
    }

    // MARK: - agy

    /// agy runs `cortland-agent-status` from its hooks (PreInvocation and
    /// PreToolUse `busy`, Stop `done`). Run under the pane, the helper finds the
    /// pane's terminal and writes OSC 666 there. This runs the built helper
    /// itself with agy's hook payloads on stdin, so agy's mapping (an
    /// ask_question tool call is `ready`, a finished Stop is `done`) is part of
    /// what's checked.
    func testAgyHookReportsReachThePaneAgentListAndBadge() throws {
        let helper = try builtHelper("cortland-agent-status")
        func hook(_ status: String, _ payload: String) -> String {
            "printf '%s' '\(payload)' | \(sh(helper)) \(status)"
        }
        let pane = try startPane(steps: [
            hook("busy", #"{"hookEventName":"PreInvocation"}"#),
            hook("busy", #"{"hookEventName":"PreToolUse","toolCall":{"name":"ask_question"}}"#),
            hook("busy", #"{"hookEventName":"PostToolUse","toolCall":{"name":"ask_question"}}"#),
            hook("done", #"{"hookEventName":"Stop","terminationReason":"COMPLETED","fullyIdle":true}"#),
        ])

        try step(pane, expect: .working, badge: 0)
        try step(pane, expect: .ready, badge: 1)
        try step(pane, expect: .working, badge: 0)
        try step(pane, expect: .done, badge: 0)
    }

    // MARK: - Pi

    /// Pi's extension runs inside Pi's own process and writes OSC 666 to
    /// /dev/tty (agent_start `busy`, project_trust `ready`, agent_end `done`,
    /// quit `idle`). The bytes come from the extension Cortland installs, so a
    /// change to its sequence fails here.
    func testPiExtensionReportsReachThePaneAgentListAndBadge() throws {
        let home = root.appendingPathComponent("home")
        try AgentIntegrationInstaller.install(.pi, home: home, helperDirectory: nil, bundledSkill: nil)
        let source = try String(
            contentsOf: home.appendingPathComponent(".pi/agent/extensions/cortland-status.ts"), encoding: .utf8
        )
        XCTAssertTrue(source.contains(#"const TERMPROP = "vte.ext.cortland.agent";"#))
        XCTAssertTrue(source.contains(#"writeSync(fd, `\x1b]666;${TERMPROP}=${status}\x1b\\`);"#))
        XCTAssertTrue(source.contains(#"openSync("/dev/tty", "w")"#))

        // What a real `pi -p` run wrote to its terminal, captured with script(1):
        // ESC ] 666 ; vte.ext.cortland.agent=busy ESC \  (then done, then idle).
        func report(_ status: String) -> String {
            #"printf '\033]666;vte.ext.cortland.agent=\#(status)\033\\' > /dev/tty"#
        }
        let pane = try startPane(steps: [report("busy"), report("ready"), report("done"), report("idle")])

        try step(pane, expect: .working, badge: 0)
        try step(pane, expect: .ready, badge: 1)
        try step(pane, expect: .done, badge: 0)
        // Quit: gone from agent_list, as the Agents panel drops it.
        try step(pane, expect: .idle, badge: 0)
    }

    // MARK: - Helpers

    /// Starts a pane whose program waits on the FIFO before each step, then
    /// holds the pane open. The pane runs as a shell would (no initial
    /// command), so its program ending would reset it rather than mark it done.
    private func startPane(steps: [String]) throws -> PaneModel {
        let script = root.appendingPathComponent("agent.sh")
        var body = "#!/bin/sh\n"
        // Never let the helper fall back to the socket of a Cortland this test
        // happens to run inside: the report must come through the pane.
        body += "unset CORTLAND_PANE_ID CORTLAND_SOCKET_PATH CORTLAND_ACTIVE_APPROVAL_REVIEWER\n"
        // Held open for reading and writing: opened anew for each step, it could
        // still have the last step's writer, whose close would read as the
        // next step's go-ahead.
        body += "exec 3<> \(sh(fifo.path))\n"
        for command in steps {
            body += "read _ <&3\n\(command)\n"
        }
        body += "exec cat\n"
        try body.write(to: script, atomically: true, encoding: .utf8)

        let pane = PaneModel()
        tab.addPane(pane)
        pane.createTerminalViewController(config: Config(), command: ["/bin/sh", script.path])
        let terminal = try XCTUnwrap(pane.terminalViewController)
        self.terminal = terminal
        let started = expectation(description: "program runs")
        func poll() {
            if terminal.isProcessRunning { return started.fulfill() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
        }
        poll()
        wait(for: [started], timeout: 5)
        XCTAssertEqual(pane.agentState, .idle)
        return pane
    }

    /// Releases the next report and checks every reader of agent state.
    private func step(_ pane: PaneModel, expect state: AgentState, badge: Int,
                      file: StaticString = #filePath, line: UInt = #line) throws {
        let changed = expectation(forNotification: .paneAgentStateChanged, object: pane) { note in
            note.userInfo?["agentState"] as? AgentState == state
        }
        // Opening a FIFO for writing blocks until the reader opens it, so write
        // off the main thread; the pane's output is read on the main queue.
        let path = fifo.path
        DispatchQueue.global().async {
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.write(Data("go\n".utf8))
                try? handle.close()
            }
        }
        wait(for: [changed], timeout: 10)

        XCTAssertEqual(pane.agentState, state, "pane state", file: file, line: line)

        let agents = try agentList()
        if state == .idle {
            XCTAssertTrue(agents.isEmpty, "agent_list drops an idle pane", file: file, line: line)
        } else {
            XCTAssertEqual(agents.map(\.paneID), [pane.id.uuidString.lowercased()], file: file, line: line)
            XCTAssertEqual(agents.first?.state, state.rawValue, "agent_list state", file: file, line: line)
        }

        // The badge is this count plus pending approvals (none here).
        XCTAssertEqual(AgentInbox.needsYou(panes: tab.panes, held: []), badge, "badge", file: file, line: line)
    }

    private func agentList() throws -> [IPCAgentInfo] {
        let box = ResponseBox()
        coordinator.ipcServer(IPCServer.shared, didReceiveCommand: .agentList, onClientDisconnect: { _ in }) {
            box.response = $0
        }
        let response = try XCTUnwrap(box.response, "agent_list answers synchronously")
        XCTAssertTrue(response.ok)
        return response.result?.agents ?? []
    }

    /// A product SwiftPM built beside this test bundle.
    private func builtHelper(_ name: String) throws -> String {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let url = products.appendingPathComponent(name)
        guard fm.isExecutableFile(atPath: url.path) else {
            XCTFail("\(name) isn't built at \(url.path); run swift build first")
            throw CocoaError(.fileNoSuchFile)
        }
        return url.path
    }

    private func sh(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
