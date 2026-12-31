import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandTelemetryCore
import XCTest
@testable import Cortland

/// `Cortland --remote <host>` against a stand-in for the host's cortlandd.
@MainActor
final class RemoteWindowTests: XCTestCase {
    private var bridge: RemoteBridgeStandIn!
    private var host: HostStandIn!
    private var windows: [Window] = []
    private var clipboard: NSPasteboard!

    override func setUp() async throws {
        clipboard = NSPasteboard(name: NSPasteboard.Name("cortland-test-\(UUID().uuidString)"))
        TerminalViewController.clipboard = clipboard
        host = HostStandIn()
        bridge = try RemoteBridgeStandIn(serve: host.daemon.serve)
    }

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        RemoteWindow.current?.link.stop()
        RemoteWindow.current = nil
        DaemonPty.launcher = nil
        DaemonPty.quitPlan = { DaemonPty.QuitPlan() }
        ApprovalQueue.shared.daemonResolver = nil
        ApprovalQueue.shared.syncFromDaemon([])
        TerminalViewController.clipboard = .general
        clipboard.releaseGlobally()
        bridge.close()
    }

    // MARK: - Helpers

    /// The host's sessions, tab layouts and approval mode.
    private final class HostStandIn: @unchecked Sendable {
        private(set) var daemon: LinuxDaemonStandIn!
        private let lock = NSLock()
        private var sessions: [SessionInfo] = []
        private var layouts: [JSONValue] = []
        var refusal: WindowAttachAck?
        var version = DaemonProtocol.protocolVersion
        var pid = 4242

        init() { daemon = LinuxDaemonStandIn { [unowned self] message in lock.withLock { answer(message) } } }

        func add(_ info: SessionInfo) { lock.withLock { sessions.append(info) } }
        func keep(_ layout: JSONValue) { lock.withLock { layouts.append(layout) } }

        private func answer(_ message: DaemonMessage) -> [DaemonMessage] {
            switch message {
            case .hello:
                return [.helloAck(HelloAck(serverVersion: version, ok: true, text: LinuxDaemonStandIn.build))]
            case .windowAttach:
                if let refusal { return [.windowAttachAck(refusal)] }
                var ack = WindowAttachAck(ok: true, ownsControlSocket: false, ownsTasks: true, snapshot: [
                    "approvals": .array([]), "approvalMode": .string("ask"), "sandboxApprovalMode": .string("ask")
                ], capabilities: ["headless_checks"])
                ack.windowToken = "token-1"
                return [.windowAttachAck(ack)]
            case .list:
                return [.sessionList(SessionList(sessions: sessions, tabLayouts: layouts))]
            case .spawn(let request):
                let id = UUID().uuidString.lowercased()
                sessions.append(SessionInfo(sessionId: id, pid: pid, attached: true, exited: false, exitCode: 0, replayBytes: 0,
                                            cwd: "/home/me", meta: request.meta))
                return [.spawned(SpawnedReply(ok: true, sessionId: id, pid: pid, cwd: "/home/me"))]
            case .attach(let request):
                let past = Data("past output\r\n".utf8)
                return [.attached(AttachedReply(ok: true, sessionId: request.sessionId, pid: pid, replayBytes: past.count)),
                        .output(past), .replayDone]
            case .input(let bytes): return [.output(bytes)]
            case .kill: return [.ack(AckReply(ok: true, killed: 1))]
            case .killAll: return [.ack(AckReply(ok: true, killed: sessions.count))]
            default: return []
            }
        }

        var spawns: [SpawnRequest] { daemon.received.compactMap { if case .spawn(let r) = $0 { r } else { nil } } }
        var attaches: [AttachRequest] { daemon.received.compactMap { if case .attach(let r) = $0 { r } else { nil } } }
        var windowAttaches: [WindowAttachRequest] { daemon.received.compactMap { if case .windowAttach(let r) = $0 { r } else { nil } } }
        var kills: Int {
            daemon.received.filter { if case .kill = $0 { true } else if case .killAll = $0 { true } else { false } }.count
        }
        func updates(_ kind: String) -> [[String: JSONValue]] {
            daemon.received.compactMap {
                if case .windowUpdate(let update) = $0, update["kind"]?.stringValue == kind { update } else { nil }
            }
        }
    }

    /// The window's tabs and automation, without the NSWindow.
    private final class Window: TabHost, AutomationHost {
        let tabContentView = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        var tabConfig: Config
        let remote: RemoteWindow
        static let sessionFile = FileManager.default.temporaryDirectory.appendingPathComponent("cortland-rw-\(UUID().uuidString).json")
        private(set) var tabs: TabController!
        private(set) var automation: AutomationCoordinator!

        init(_ remote: RemoteWindow, config: Config = Config()) {
            (self.remote, tabConfig) = (remote, config)
            tabs = TabController(host: self, sessionFile: Self.sessionFile)
            automation = AutomationCoordinator(host: self)
            tabs.restoreOrCreateInitialTab()
            remote.onStateChange = { [weak self] in
                if case .failed = remote.state { self?.tabs.sendToHost = nil }
            }
            remote.onConnected = { [weak self] client, list in
                guard let self else { return }
                tabs.dropHostTabs()
                automation.attachDaemonControlClient(client) { remote.controlLost(upgrading: false) }
                tabs.sendToHost = { [weak client] in client?.sendWindowUpdate($0) }
                tabs.openHostTabs(list)
                tabContentView.layoutSubtreeIfNeeded()
            }
        }

        func close() {
            automation.detachDaemonControlClient()
            tabs.dropHostTabs()
        }

        var panes: [PaneModel] { tabs.tabs.flatMap(\.panes) }
        func text(_ index: Int = 0) -> String {
            guard let terminal = panes[safe: index]?.terminalViewController else { return "" }
            return TerminalText.recentRead(terminal.recentReadSnapshot(since: nil), since: nil, lineLimit: nil).text
        }

        func reloadTabBar() {}
        func syncSidebarToActiveTab() {}
        func refreshAgentsBadge() {}
        func updateSidebarDirectory(_ path: String) {}
        func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool { true }

        var automationTabs: [TabModel] { tabs.tabs }
        var activeAutomationTabID: UUID? { tabs.activeTab?.id }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { nil }
        func automationCreateNewTab(workingDirectory: String?) -> Bool { tabs.createNewTab(workingDirectory: workingDirectory) }
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private func connect(_ command: [String]? = nil, config: Config = Config(), until state: RemoteWindow.State? = .connected,
                         line: UInt = #line) -> Window {
        let remote = RemoteWindow(host: RemoteHost(name: "box", transport: "command", host: "box", command: command ?? bridge.command))
        RemoteWindow.current = remote
        let window = Window(remote, config: config)
        windows.append(window)
        remote.connect()
        if let state { waitUntil("it is \(state)", line: line) { remote.state == state } }
        return window
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date() + timeout
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func pause(_ seconds: TimeInterval = 0.4) { RunLoop.main.run(until: Date() + seconds) }

    private func json(_ message: DaemonMessage) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try message.frame.payload) as? [String: Any])
    }

    private func session(_ id: String, pane: UUID, pid: Int = 4242, headless: Bool = false) -> SessionInfo {
        var meta: [String: JSONValue] = ["paneId": .string(pane.uuidString.lowercased())]
        if headless { meta["headless"] = .bool(true) }
        return SessionInfo(sessionId: id, pid: pid, attached: false, exited: false, exitCode: 0, replayBytes: 13, cwd: "/home/me", meta: meta)
    }

    // MARK: - 1. Attach, spawn, type and read

    func testAPaneRunsOnTheHostAndNothingOfThisMacIsSent() throws {
        let window = connect()
        waitUntil("a shell starts") { self.host.spawns.count == 1 && window.panes.first?.terminalViewController?.isProcessRunning == true }
        window.panes[0].terminalViewController?.send(text: "hello there")
        waitUntil("the output appears") { window.text().contains("hello there") }

        let attach = try json(XCTUnwrap(host.daemon.received.first { if case .windowAttach = $0 { true } else { false } }))
        XCTAssertEqual(Set(attach.keys).subtracting(["termProgramVersion"]), [
            "remote", "sessionAutoApprove", "approvalMode", "sandboxApprovalMode", "headlessChecks", "queueChecks"
        ])
        XCTAssertEqual(attach["remote"] as? Bool, true)

        let spawnMessage = try XCTUnwrap(host.daemon.received.first { if case .spawn = $0 { true } else { false } })
        let spawn = try json(spawnMessage)
        XCTAssertEqual(Set(spawn.keys).subtracting(["sandbox", "sandboxAllowNetwork"]), [
            "serverPrepare", "cols", "rows", "pixelWidth", "pixelHeight", "meta", "windowToken"
        ], "no cwd for a first tab, and no program, arguments or environment")
        XCTAssertEqual(spawn["windowToken"] as? String, "token-1")
        XCTAssertEqual((spawn["meta"] as? [String: Any])?["paneId"] as? String, window.panes[0].id.uuidString.lowercased())

        XCTAssertTrue(window.tabs.createNewTab())
        waitUntil("a second starts") { self.host.spawns.count == 2 }
        XCTAssertEqual(host.spawns[1].cwd, "/home/me", "where the first one is, on the host")
        for message in host.daemon.received {
            let text = String(decoding: try message.frame.payload, as: UTF8.self)
            XCTAssertFalse(text.contains(NSHomeDirectory()), text)
            XCTAssertFalse(text.contains("/bin/zsh"), text)
        }
    }

    // MARK: - 2. Closing

    func testQuittingEndsNothingAndClosingAPaneEndsItsSession() throws {
        var config = Config()
        config.sessions = SessionsConfig(keepRunningOnQuit: false)
        let window = connect(config: config)
        waitUntil("a shell starts") { window.panes.first?.terminalViewController?.isProcessRunning == true }
        XCTAssertTrue(window.tabs.createNewTab())
        waitUntil("a second starts") { window.panes.count == 2 && window.panes.allSatisfy { $0.terminalViewController?.isProcessRunning == true } }

        window.tabs.closeTab(index: 1)
        waitUntil("its session ends") { self.host.kills == 1 }

        window.tabs.saveSession()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        pause()
        XCTAssertEqual(host.kills, 1, "quitting sends no Kill")
        XCTAssertFalse(FileManager.default.fileExists(atPath: Window.sessionFile.path), "session.json is the local window's")
        XCTAssertFalse(window.remote.link.isConnected)
        XCTAssertTrue(host.updates("tab_layout").filter { $0["layout"]?.objectValue?.isEmpty == true }.count <= 1,
                      "the host keeps the open tab's layout")
    }

    // MARK: - 3. Reopening

    func testReopeningTakesUpTheSessionsAndASplitTabIsOneTab() throws {
        let (left, right, alone, worker, tabID) = (UUID(), UUID(), UUID(), UUID(), UUID())
        host.add(session("s-left", pane: left))
        host.add(session("s-alone", pane: alone))
        host.add(session("s-right", pane: right))
        host.add(session("s-worker", pane: worker, headless: true))
        let (l, r) = (left.uuidString.lowercased(), right.uuidString.lowercased())
        let split = PaneLayout.split(.row, children: [.pane(l), .pane(r)], sizes: [0.5, 0.5])
        host.keep(.object([
            "tabId": .string(tabID.uuidString.lowercased()), "title": .string("Both"), "activePane": .string(r),
            "tree": try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(split)),
            "sessions": .object([l: .string("s-left"), r: .string("s-right")])
        ]))

        let window = connect()
        XCTAssertEqual(window.tabs.tabs.map { $0.panes.map(\.id) }, [[left, right], [alone]])
        XCTAssertEqual(window.tabs.tabs[0].id, tabID)
        XCTAssertEqual(window.tabs.tabs[0].customTitle, "Both")
        XCTAssertEqual(window.tabs.tabs[0].activePane?.id, right)
        waitUntil("what they printed is back") { window.text(0).contains("past output") && window.text(1).contains("past output") }
        XCTAssertTrue(host.spawns.isEmpty, "no new shell")
        XCTAssertEqual(host.kills, 0)
        let attach = try XCTUnwrap(host.attaches.first { $0.sessionId == "s-left" })
        XCTAssertEqual(attach.windowToken, "token-1")
        let cols = try XCTUnwrap(attach.cols), rows = try XCTUnwrap(attach.rows)
        XCTAssertTrue((40...65).contains(cols), "half of 1000 points, not 80 columns: \(cols)")
        XCTAssertGreaterThan(rows, 30, "700 points, not 24 rows")
    }

    // MARK: - 5. Approvals

    func testAnApprovalIsAnsweredOnTheHost() throws {
        let window = connect()
        window.automation.handleDaemonStateEvent(["kind": .string("approvals"), "approvals": .array([.object([
            "id": .number(7), "path": .string("/home/me/main.go"), "old": .string("a"), "new": .string("b")
        ])])])
        let entry = try XCTUnwrap(ApprovalQueue.shared.pending.first)
        XCTAssertEqual([entry.path, entry.old, entry.new], ["/home/me/main.go", "a", "b"])
        ApprovalQueue.shared.resolve(id: entry.id, outcome: ApprovalOutcome(accepted: true, remember: .none))
        waitUntil("the answer arrives") { self.host.updates("approval_resolve").count == 1 }
        XCTAssertEqual(host.updates("approval_resolve")[0]["id"]?.intValue, 7)
        XCTAssertEqual(host.updates("approval_resolve")[0]["accepted"]?.boolValue, true)

        window.remote.setApprovalMode("auto", sandboxMode: "auto")
        waitUntil("the mode arrives") { self.host.updates("approval_mode").count == 1 }
        XCTAssertEqual(host.updates("approval_mode")[0]["mode"]?.stringValue, "auto")
        window.automation.handleDaemonStateEvent(["kind": .string("approval_mode"), "mode": .string("ask"), "sandboxMode": .string("auto")])
        XCTAssertEqual(window.remote.approvalMode, "ask", "changed from another window")
        // That this Mac's mode file is left alone: RemoteLaunchTests.
    }

    // MARK: - 6. Pids

    func testAPidFromTheHostIsNeverLookedUpHere() throws {
        // A process this Mac has too, in a group of its own.
        host.pid = Int(getpid())
        host.add(session("any", pane: UUID(), headless: true))
        let window = connect()
        waitUntil("a shell starts") { window.panes.first?.terminalViewController?.isProcessRunning == true }
        let terminal = try XCTUnwrap(window.panes[0].terminalViewController)
        XCTAssertFalse(terminal.isCommandRunning)

        let link = DaemonLink.remote(window.remote.link)
        let pty = DaemonPty(link: link, onOutput: { _ in }, onExit: { _ in }, onFailure: { _, _ in })
        pty.attach(to: "any", size: winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0))
        waitUntil("it is attached") { self.host.attaches.contains { $0.sessionId == "any" } }
        pause(0.2)
        XCTAssertEqual(pty.pid, 0)
        XCTAssertEqual(pty.foregroundGroup, 0)
        XCTAssertNil(window.automation.callerPane(getpid()), "nor is a request's")
        pty.detach()
    }

    // MARK: - 7. Failures

    func testEachFailureSaysWhyAndStartsNothingHere() throws {
        func text(_ window: Window) -> (title: String, detail: String) {
            guard case .failed(let failure) = window.remote.state else { return ("", "") }
            return RemoteWindow.text(for: failure, host: window.remote.host)
        }
        func fails(_ command: [String]? = nil, line: UInt = #line) -> Window {
            let window = connect(command, until: nil)
            waitUntil("it fails", line: line) { if case .failed = window.remote.state { true } else { false } }
            XCTAssertTrue(window.tabs.tabs.isEmpty, line: line)
            XCTAssertFalse(window.tabs.createNewTab(), "no shell without a host", line: line)
            XCTAssertNil(DaemonPty.launcher, line: line)
            return window
        }

        var said = text(fails(["/bin/sh", "-c", "echo 'no route to box' >&2; exit 255"]))
        XCTAssertEqual(said.title, "Couldn't connect to box.")
        XCTAssertTrue(said.detail.contains("no route to box"), said.detail)

        host.version = 1
        said = text(fails())
        XCTAssertEqual(said.title, "box runs cortlandd protocol 1; this Cortland needs 2.")
        XCTAssertEqual(said.detail, "Update Cortland on box.")
        host.version = DaemonProtocol.protocolVersion

        var refusal = WindowAttachAck(ok: false, ownsControlSocket: false, error: "taken")
        refusal.alreadyAttached = true
        host.refusal = refusal
        let window = fails()
        XCTAssertEqual(text(window).title, "Another window is already attached on box.")
        host.refusal = nil
        window.remote.connect()
        waitUntil("Try again connects") { window.remote.isConnected && !window.panes.isEmpty }

        let ssh = RemoteHost(name: "box", host: "me@box")
        XCTAssertEqual(RemoteWindow.text(for: .ssh("Host key verification failed."), host: ssh).detail,
                       "Host key verification failed.\n\nConnect once with `ssh me@box` in a terminal, then try again.")
        XCTAssertEqual(RemoteWindow.text(for: .ssh("Connection refused"), host: ssh).detail, "Connection refused")
        XCTAssertEqual(RemoteWindow.text(for: .notThere, host: ssh).title,
                       "box doesn't have cortlandd, the helper that keeps sessions running.")
        XCTAssertEqual(RemoteWindow.text(for: .notThere, host: ssh).detail,
                       "Install Cortland there, or set `remote_bin` for this host in config.toml.")
    }

    func testADroppedConnectionKeepsTheScreenAndTryAgainComesBack() throws {
        let window = connect()
        waitUntil("a shell starts") { window.panes.first?.terminalViewController?.isProcessRunning == true }
        window.panes[0].terminalViewController?.send(text: "before")
        waitUntil("the output appears") { window.text().contains("before") }
        let pane = window.panes[0].id

        bridge.drop()
        waitUntil("it says so") { if case .failed(.lost) = window.remote.state { true } else { false } }
        pause(0.2)
        XCTAssertTrue(window.text().contains("before"), "the last screen stays")
        let inputs = host.daemon.received.count
        window.panes[0].terminalViewController?.send(text: "typed while away")
        pause(0.2)
        XCTAssertEqual(host.daemon.received.count, inputs)
        XCTAssertFalse(window.text().contains("typed while away"))

        window.remote.connect()
        waitUntil("it is back") { window.remote.isConnected && window.text().contains("past output") }
        XCTAssertEqual(window.panes.map(\.id), [pane])
        XCTAssertEqual(host.windowAttaches.last?.windowToken, "token-1", "the same window again")
        XCTAssertEqual(host.spawns.count, 1)
        XCTAssertEqual(host.kills, 0)
    }

    // MARK: - 8. Sandbox

    func testTheTunnelHasNoPathOrPort() throws {
        let window = connect()
        let fd = try window.remote.link.openChannel()
        defer { Darwin.close(fd) }
        var address = sockaddr_un()
        var length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
        }
        XCTAssertEqual(result, 0)
        XCTAssertEqual(Int32(address.sun_family), AF_UNIX)
        XCTAssertEqual(address.sun_path.0, 0, "an anonymous pair, with nothing to connect to")
        XCTAssertEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC, "and no child gets it")
    }

    // MARK: - Requests, hosts and the lock

    func testForwardedRequestsThatNeedFilesAreRefused() {
        func refusal(_ request: [String: JSONValue]) -> String? { AutomationCoordinator.remoteRefusal(request, on: "box") }
        for action in ["worktree_list", "verify_run", "extension_install", "show_diff"] {
            XCTAssertEqual(refusal(["action": .string(action)]), "Not available in remote windows: files live on box.")
        }
        XCTAssertNotNil(refusal(["action": .string("pane_split"), "worktree": .string("topic")]))
        for action in ["pane_split", "new_tab", "pane_read", "pane_close", "pane_focus"] {
            XCTAssertNil(refusal(["action": .string(action)]))
        }
    }

    func testTheHostArgumentAndThePalettesHosts() throws {
        XCTAssertNil(RemoteWindow.target(in: ["Cortland"]))
        XCTAssertEqual(RemoteWindow.target(in: ["Cortland", "--remote", "box"]), "box")
        XCTAssertEqual(RemoteWindow.target(in: ["Cortland", "--remote=box"]), "box")
        XCTAssertEqual(RemoteWindow.target(in: ["Cortland", "--remote"]), "")

        let home = NSTemporaryDirectory() + "cortland-hosts-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        try "Host alpha beta\nHost *.wild\n".write(toFile: home + "/.ssh/config", atomically: true, encoding: .utf8)
        let configured = [RemoteHost(name: "Work", host: "alpha"), RemoteHost(name: "box", host: "box")]
        XCTAssertEqual(RemoteWindow.palette(configured: configured, home: home), ["Work", "box", "beta"])
        RemoteWindow.current = RemoteWindow(host: configured[1])
        XCTAssertEqual(RemoteWindow.palette(configured: configured, home: home), ["Work", "beta"], "not this window's own")
    }

    func testOneWindowPerHost() throws {
        let folder = NSTemporaryDirectory() + "cortland-lock-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let box = RemoteWindowLock.path(for: RemoteHost(name: "box", host: "me@box"), in: folder)
        XCTAssertEqual(box, RemoteWindowLock.path(for: RemoteHost(name: "other name", host: "me@box"), in: folder))
        XCTAssertNotEqual(box, RemoteWindowLock.path(for: RemoteHost(name: "box", host: "you@box"), in: folder))
        try autoreleasepool {
            let first = try XCTUnwrap(RemoteWindowLock.take(box)).get()
            first.publish(pid: 321)
            guard case .failure(let held)? = RemoteWindowLock.take(box) else { return XCTFail("two windows for one host") }
            XCTAssertEqual(held.pid, 321)
            withExtendedLifetime(first) {}
        }
        XCTAssertNoThrow(try XCTUnwrap(RemoteWindowLock.take(box)).get(), "free once the window is gone")
    }
}

/// The app itself, with a scratch home: what a remote window's launch leaves
/// alone on this Mac. The test sandbox lets no Apple event through, so the app
/// can't be told to quit here: RemoteWindowTests has what quitting does.
final class RemoteLaunchTests: XCTestCase {
    func testLaunchingLeavesThisMacAlone() throws {
        let home = URL(fileURLWithPath: "/private/tmp/cortland-rl-\(UUID().uuidString.prefix(8))")
        let config = home.appendingPathComponent(".config/cortland")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        // Migration would copy this one.
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/sidekick"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = LinuxDaemonStandIn { message in
            switch message {
            case .windowAttach:
                var ack = WindowAttachAck(ok: true, ownsControlSocket: false, snapshot: ["approvalMode": .string("auto")])
                ack.windowToken = "t"
                return [.windowAttachAck(ack)]
            case .list: return [.sessionList(SessionList(sessions: []))]
            case .spawn: return [.spawned(SpawnedReply(ok: true, sessionId: "s1", pid: 1, cwd: "/home/me"))]
            default: return LinuxDaemonStandIn.echo(message)
            }
        }
        let bridge = try RemoteBridgeStandIn(serve: daemon.serve)
        defer { bridge.close() }
        let files = [
            "config.toml": """
            [sessions]
            keep_running_on_quit = false

            [[remote.hosts]]
            name = "box"
            host = "box"
            transport = "command"
            command = [\(bridge.command.map { "\"\($0)\"" }.joined(separator: ", "))]
            """,
            "session.json": "{\"mine\": true}", "approval-mode": "ask", "approval-mode-sandbox": "ask"
        ]
        for (name, text) in files { try text.write(to: config.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        let before = try tree(home)

        let app = try launch(home)
        defer { if app.isRunning { app.terminate() } }
        func spawns() -> Int { daemon.received.filter { if case .spawn = $0 { true } else { false } }.count }
        wait("a shell starts on the host") { spawns() == 1 }

        // Another launch for this host: a tab in the window there is.
        let second = try launch(home)
        second.waitUntilExit()
        XCTAssertEqual(second.terminationStatus, 0)
        wait("the first window opens a tab") { spawns() == 2 }
        XCTAssertTrue(app.isRunning)
        Thread.sleep(forTimeInterval: 1)  // for what a launch does in the background

        for (name, text) in files {
            XCTAssertEqual(try String(contentsOf: config.appendingPathComponent(name), encoding: .utf8), text, name)
        }
        // Its own lock and the log, and what macOS keeps for any app.
        let added = try tree(home).subtracting(before).filter {
            !$0.hasPrefix("Library/Application Support/Cortland/remote/") && !$0.hasPrefix("Library/Logs/Cortland/")
                && !$0.hasPrefix("Library/Preferences/") && !$0.hasPrefix("Library/Caches/")
                && !$0.hasPrefix("Library/Saved Application State/") && !$0.hasPrefix("Library/HTTPStorages/")
        }
        XCTAssertEqual(added, [])
    }

    private func launch(_ home: URL) throws -> Process {
        let app = Process()
        app.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cortland")
        app.arguments = ["--remote", "box"]
        app.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin"]
        app.standardOutput = FileHandle.nullDevice
        app.standardError = FileHandle.nullDevice
        try app.run()
        return app
    }

    /// The files under `home`.
    private func tree(_ home: URL) throws -> Set<String> {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: home.path)
        return Set(paths.filter {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: home.path + "/" + $0, isDirectory: &isFolder) && !isFolder.boolValue
        })
    }

    private func wait(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date() + 20
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.05) }
        XCTAssertTrue(condition(), what, line: line)
    }
}
