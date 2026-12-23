import AppKit
import CortlandCore
import CortlandTelemetryCore
import XCTest
@testable import Cortland

/// `[shell]` program, args and default_cwd, and `[diff] context_lines`. The
/// panes cortlandd starts are in DaemonControl2aTests.
@MainActor
final class ShellAndDiffConfigTests: XCTestCase {
    private var root: URL!
    private var controller: TerminalViewController?
    private var window: NSWindow?

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("shell-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        controller?.terminateProcess()
        window?.close()
        (controller, window) = (nil, nil)
        try? FileManager.default.removeItem(at: root)
    }

    /// A stand-in shell that writes its arguments, one per line, to `out`.
    private func makeShell(_ name: String = "myshell") throws -> (path: String, out: String) {
        let path = root.appendingPathComponent(name).path
        let out = root.appendingPathComponent(name + ".out").path
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > '\(out).part'
        mv '\(out).part' '\(out)'
        exec sleep 30

        """.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return (path, out)
    }

    private func shell(_ program: String, _ arguments: [String] = []) -> (path: String, arguments: [String], log: [String]) {
        var log: [String] = []
        let shell = PaneLaunch.configuredShell(
            program: program, arguments: arguments, loginShell: "/bin/zsh", home: root.path) { log.append($0) }
        return (shell.path, shell.arguments, log)
    }

    private func plan(shell: String, arguments: [String] = [], command: [String]? = nil) -> PaneLaunch.Plan {
        PaneLaunch.build(PaneLaunch.Request(
            paneID: "p", shell: shell, shellArguments: arguments, startDirectory: root.path,
            homeDirectory: root.path, command: command, socketPath: "/tmp/s"))
    }

    // MARK: - program and args

    func testDefaultsKeepTheLoginShellWithNoArguments() {
        let config = ShellConfig()
        let chosen = shell(config.program, config.args)
        XCTAssertEqual(chosen.path, "/bin/zsh")
        XCTAssertEqual(chosen.arguments, [])
        XCTAssertEqual(chosen.log, [])
        let launch = plan(shell: chosen.path, arguments: chosen.arguments)
        XCTAssertEqual(launch.executable, "/bin/zsh")
        XCTAssertEqual(launch.args, [])
        XCTAssertEqual(launch.execName, "-zsh")
    }

    func testAProgramGetsItsArgumentsAndStaysALoginShell() throws {
        let path = try makeShell().path
        let chosen = shell(path, ["--one", "two words"])
        XCTAssertEqual(chosen.log, [])
        let launch = plan(shell: chosen.path, arguments: chosen.arguments)
        XCTAssertEqual(launch.executable, path)
        XCTAssertEqual(launch.args, ["--one", "two words"])
        XCTAssertEqual(launch.execName, "-myshell")
        XCTAssertTrue(launch.environment.contains("TERM_PROGRAM=Cortland"), "what loads shell integration")
    }

    func testArgumentsGoToTheLoginShellWhenNoProgramIsSet() {
        XCTAssertEqual(shell("", ["-l"]).arguments, ["-l"])
    }

    func testALeadingTildeIsHome() throws {
        let path = try makeShell().path
        XCTAssertEqual(shell("~/myshell").path, path)
        XCTAssertEqual(shell("~other/myshell").path, "/bin/zsh")
    }

    func testAProgramThatCannotRunMeansTheLoginShellAndSaysSo() throws {
        let plain = root.appendingPathComponent("plain").path
        try "text".write(toFile: plain, atomically: true, encoding: .utf8)
        for program in ["/no/such/shell", plain, root.path, "~", "myshell"] {
            let chosen = shell(program, ["--norc"])
            XCTAssertEqual(chosen.path, "/bin/zsh", program)
            XCTAssertEqual(chosen.arguments, [], "zsh exits at an option of another shell's: \(program)")
            XCTAssertEqual(chosen.log.count, 1, program)
            XCTAssertTrue(chosen.log.first?.contains("\"\(program)\"") == true, program)
        }
    }

    func testAPaneWithACommandDoesNotGetTheArguments() {
        let launch = plan(shell: "/bin/zsh", arguments: ["--one"], command: ["ls", "-l"])
        XCTAssertEqual(launch, plan(shell: "/bin/zsh", command: ["ls", "-l"]))
        XCTAssertFalse(launch.args.contains("--one"))
    }

    // MARK: - A real pane

    private func open(_ config: Config, command: [String]? = nil) {
        let pane = TerminalViewController(config: config, initialDirectory: root.path, command: command)
        controller = pane
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        window.layoutIfNeeded()
        self.window = window
    }

    private func contents(of path: String) -> [String] {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !FileManager.default.fileExists(atPath: path) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }

    func testAPaneRunsTheProgramWithItsArguments() throws {
        let stand = try makeShell()
        var config = Config()
        config.shell.program = stand.path
        config.shell.args = ["--one", "two words"]
        open(config)
        XCTAssertEqual(contents(of: stand.out), ["--one", "two words"])
    }

    func testAPaneWithACommandRunsItInTheProgramWithoutTheArguments() throws {
        let stand = try makeShell()
        var config = Config()
        config.shell.program = stand.path
        config.shell.args = ["--one"]
        open(config, command: ["echo", "hi"])
        XCTAssertEqual(contents(of: stand.out), ["-i", "-c", PaneLaunch.workerLaunchScript, "-myshell", "echo", "hi"])
    }

    func testASplitInAnOpenTabUsesTheReloadedShell() throws {
        let before = try makeShell("before"), after = try makeShell("after")
        let host = Host()
        host.tabConfig.shell.program = before.path
        host.tabConfig.shell.args = ["--before"]
        host.tabContentView.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let window = NSWindow(contentRect: host.tabContentView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host.tabContentView
        self.window = window
        let tabs = TabController(host: host)
        defer { tabs.tabs.flatMap(\.panes).forEach { $0.shutdown() } }
        tabs.createNewTab(workingDirectory: root.path)
        window.layoutIfNeeded()
        XCTAssertEqual(contents(of: before.out), ["--before"])
        try FileManager.default.removeItem(atPath: before.out)

        host.tabConfig.shell.program = after.path
        host.tabConfig.shell.args = ["--after"]
        XCTAssertNotNil(tabs.currentSplitController?.splitPane(direction: .horizontal))
        XCTAssertEqual(contents(of: after.out), ["--after"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: before.out), "the open pane's shell runs on")
        XCTAssertEqual(tabs.activeTab?.panes.count, 2)
    }

    // MARK: - default_cwd

    func testTheDefaultFolder() throws {
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        func folder(_ configured: String) -> String { PaneLaunch.configuredDirectory(configured, home: root.path) }
        XCTAssertEqual(folder(ShellConfig().defaultCwd), root.path)
        XCTAssertEqual(folder("~/work"), work.path)
        XCTAssertEqual(folder(work.path), work.path)
        for missing in ["/no/such/folder", "~/gone", file.path, "work", ""] {
            XCTAssertEqual(folder(missing), root.path, missing)
        }
    }

    @MainActor
    private final class Host: TabHost {
        let tabContentView = NSView()
        var tabConfig = Config()
        func reloadTabBar() {}
        func syncSidebarToActiveTab() {}
        func refreshAgentsBadge() {}
        func updateSidebarDirectory(_ path: String) {}
        func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool { true }
    }

    func testANewTabStartsInTheDefaultFolderOnlyWhenNothingElseSays() throws {
        let work = root.appendingPathComponent("work").path
        let other = root.appendingPathComponent("other").path
        for path in [work, other] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        /// The folders of a first tab, and of one opened from it.
        func tabs(_ defaultCwd: String, first: String? = nil) -> [String?] {
            let host = Host()
            host.tabConfig.shell.defaultCwd = defaultCwd
            let tabs = TabController(host: host)
            defer { tabs.tabs.flatMap(\.panes).forEach { $0.shutdown() } }
            tabs.createNewTab(workingDirectory: first)
            let opened = tabs.activeTab?.activePane?.resolvedWorkingDirectory()
            host.tabConfig.shell.defaultCwd = "/"
            tabs.createNewTab()
            return [opened, tabs.activeTab?.activePane?.resolvedWorkingDirectory()]
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(tabs(work), [work, work], "the second takes the first pane's folder")
        XCTAssertEqual(tabs(work, first: other), [other, other])
        XCTAssertEqual(tabs("~"), [home, home])
        XCTAssertEqual(tabs(root.appendingPathComponent("gone").path), [home, home])
    }

    // MARK: - context_lines

    private let old = (1...41).map { "line \($0)\n" }.joined()
    private var new: String { old.replacingOccurrences(of: "line 21\n", with: "changed\n") }

    func testContextLinesInTheApprovalListsDiff() {
        func context(_ lines: Int) -> Int {
            TextDiff.diff(old: old, new: new, context: lines).lines.filter { $0.kind == "ctx" }.count
        }
        XCTAssertEqual(DiffConfig().contextLines, 3)
        XCTAssertEqual([0, 3, 10, -1].map(context), [0, 6, 20, 0])
        XCTAssertEqual(context(.max), 40)
    }

    func testContextLinesInALargeEditsDiff() {
        let lines = (1...3000).map { "line \($0)\n" }
        let old = lines.joined(), new = old.replacingOccurrences(of: "line 1500\n", with: "changed\n")
        func context(_ count: Int) -> Int {
            TextDiff.diff(old: old, new: new, context: count).lines.filter { $0.kind == "ctx" }.count
        }
        XCTAssertEqual([0, 3, 10, -1].map(context), [0, 6, 20, 0])
        XCTAssertEqual(context(.max), 2999)
    }

    func testContextLinesInTheReviewCardsDiff() {
        func context(_ lines: Int) -> Int {
            UnifiedDiff.text(old: old, new: new, path: "/tmp/a.txt", context: lines)
                .split(separator: "\n").filter { $0.hasPrefix(" ") }.count
        }
        XCTAssertEqual([0, 3, 10, -1].map(context), [0, 6, 20, 0])
        XCTAssertEqual(context(.max), 40)
        XCTAssertTrue(UnifiedDiff.text(old: old, new: new, path: "/tmp/a.txt", context: 0).contains("+changed"))
    }

    @MainActor
    private final class Inbox: AgentDashboardDelegate {
        var contextLines = 0
        func agentDashboardTabs(_ dashboard: AgentDashboardViewController) -> [TabModel] { [] }
        func agentDashboard(_ dashboard: AgentDashboardViewController, didSelectPane paneID: UUID) {}
        func agentDashboard(_ dashboard: AgentDashboardViewController, didRequestTurnChangesIn repositoryPath: String,
                            followingPane paneID: UUID, focusedFilePath: String?) {}
        func agentDashboardDiffContextLines(_ dashboard: AgentDashboardViewController) -> Int { contextLines }
    }

    func testTheReviewCardShowsTheConfiguredContext() throws {
        func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
        ApprovalQueue.shared.enqueue(paneID: nil, path: "/tmp/card.txt", old: old, new: new) { _ in }
        defer {
            if let entry = ApprovalQueue.shared.pending.first(where: { $0.path == "/tmp/card.txt" }) {
                ApprovalQueue.shared.resolve(id: entry.id, outcome: .rejected)
            }
        }
        for lines in [0, 3, 10] {
            let inbox = Inbox()
            let dashboard = AgentDashboardViewController()
            dashboard.delegate = inbox
            dashboard.view.frame = NSRect(x: 0, y: 0, width: 420, height: 420)
            dashboard.reload()
            inbox.contextLines = lines  // changed while the edit waits
            let show = try XCTUnwrap(descendants(dashboard.view).compactMap { $0 as? NSButton }.first { $0.title == "Show diff" })
            show.performClick(nil)
            let text = try XCTUnwrap(descendants(dashboard.view).compactMap { $0 as? NSTextView }.first)
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, !text.string.contains("changed") {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertEqual(text.string.components(separatedBy: "line ").count - 1, 2 * lines + 1, "with the removed line")
        }
    }

    @MainActor
    private final class ReviewHost: AutomationHost {
        var automationTabs: [TabModel] { [] }
        var activeAutomationTabID: UUID? { nil }
        var telemetryRates: [String: TelemetryRate] { [:] }
        var diffContextLines = DiffConfig().contextLines
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { nil }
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

    func testTheWindowsApprovalListUsesTheHostsContextLines() throws {
        let host = ReviewHost()
        let coordinator = AutomationCoordinator(host: host)
        let path = root.appendingPathComponent("a.txt").path
        ApprovalQueue.shared.enqueue(paneID: nil, path: path, old: old, new: new) { _ in }
        defer {
            if let entry = ApprovalQueue.shared.pending.first(where: { $0.path == path }) {
                ApprovalQueue.shared.resolve(id: entry.id, outcome: .rejected)
            }
        }
        for (lines, expected) in [(3, 6), (0, 0), (10, 20)] {
            host.diffContextLines = lines
            let box = ResponseBox()
            coordinator.ipcServer(IPCServer.shared, didReceiveCommand: .approvalList(paneID: nil),
                                  onClientDisconnect: { _ in }) { box.response = $0 }
            let card = try XCTUnwrap(box.response?.result?.approvals?.first { $0.path == path })
            XCTAssertEqual(card.lines.filter { $0.kind == "ctx" }.count, expected)
        }
    }
}
