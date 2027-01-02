import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandTelemetryCore
import SwiftTerm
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
        bridge = try RemoteBridgeStandIn(serve: host.serve)
    }

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        RemoteWindow.current?.close()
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
        /// All that each session has printed.
        private var outputs: [String: Data] = [:]
        private var connections: [String: Int32] = [:]
        private var approvals: [JSONValue] = []
        var refusal: WindowAttachAck?
        /// Another window that has the sessions, and the token of the one here.
        private var owner: String?
        private var tokens = 1
        /// The windows beside this one, when it lets windows share.
        private var beside: [(id: String, label: String)]?
        private var control: Int32?
        var version = DaemonProtocol.protocolVersion
        var pid = 4242
        var mode = "ask"

        init() { daemon = LinuxDaemonStandIn { [unowned self] message in lock.withLock { answer(message) } } }

        func add(_ info: SessionInfo) {
            lock.withLock {
                sessions.append(info)
                outputs[info.sessionId] = Data("past output\r\n".utf8)
            }
        }
        /// Printed while nobody is there to be sent it.
        func print(_ text: String, in id: String) { lock.withLock { outputs[id, default: Data()] += Data(text.utf8) } }
        func exit(_ id: String) {
            lock.withLock { sessions.firstIndex { $0.sessionId == id }.map { sessions[$0].exited = true } }
        }
        func forget(_ id: String) { lock.withLock { sessions.removeAll { $0.sessionId == id } } }
        func ask(_ list: [JSONValue]) { lock.withLock { approvals = list } }
        /// Closes one pane's connection.
        func hangUp(_ id: String) { lock.withLock { _ = connections[id].map { shutdown($0, SHUT_RDWR) } } }
        /// Another window is attached, which this one was never told.
        func give(to label: String?) {
            lock.withLock {
                owner = label
                tokens += 1
            }
        }
        /// Another window takes over: this one is told, then its connections close.
        func takeAway(by label: String) {
            give(to: label)
            lock.withLock {
                let event = DaemonMessage.stateEvent([
                    "kind": .string("window_displaced"), "by": .object(["label": .string(label), "remote": .bool(true)]), "atMs": .number(1)
                ])
                if let control, let bytes = try? event.encoded() { _ = writeAll(control, bytes) }
                for fd in connections.values + [control].compactMap({ $0 }) { shutdown(fd, SHUT_RDWR) }
            }
        }
        /// `label` has the sessions, and another window can attach beside it.
        func share(with label: String) {
            give(to: label)
            lock.withLock { beside = [("w-other", label)] }
        }
        /// Sends the window an event.
        func push(_ event: [String: JSONValue]) {
            lock.withLock {
                if let control, let bytes = try? DaemonMessage.stateEvent(event).encoded() { _ = writeAll(control, bytes) }
            }
        }
        var ids: [String] { lock.withLock { sessions.map(\.sessionId) } }

        /// Each connection has a thread of its own, which knows its session.
        @Sendable func serve(_ fd: Int32) {
            Thread.current.threadDictionary["fd"] = fd
            daemon.serve(fd)
            lock.withLock {
                connections = connections.filter { $0.value != fd }
                if control == fd { control = nil }
            }
        }

        private func connect(to id: String) {
            Thread.current.threadDictionary["session"] = id
            connections[id] = Thread.current.threadDictionary["fd"] as? Int32
        }
        func keep(_ layout: JSONValue) { lock.withLock { layouts.append(layout) } }

        private func answer(_ message: DaemonMessage) -> [DaemonMessage] {
            switch message {
            case .hello:
                return [.helloAck(HelloAck(serverVersion: version, ok: true, text: LinuxDaemonStandIn.build))]
            case .windowAttach(let request):
                if let refusal { return [.windowAttachAck(refusal)] }
                if let owner, request.takeover != true, beside == nil || request.multiAttach != true {
                    var ack = WindowAttachAck(ok: false, ownsControlSocket: false, error: "Another window is already attached")
                    (ack.alreadyAttached, ack.supportsTakeover) = (true, true)
                    if beside != nil { ack.supportsMultiAttach = true }
                    ack.attachedWindow = AttachedWindow(label: owner, remote: true, attachedAtMs: 1)
                    return [.windowAttachAck(ack)]
                }
                control = Thread.current.threadDictionary["fd"] as? Int32
                if request.takeover == true { beside = nil }
                var snapshot: [String: JSONValue] = [
                    "approvals": .array(approvals), "approvalMode": .string(mode), "sandboxApprovalMode": .string(mode)
                ]
                if let beside {
                    snapshot["windows"] = RemoteWindowTests.windows([("w-me", request.windowLabel ?? "")] + beside)
                }
                var ack = WindowAttachAck(ok: true, ownsControlSocket: false, ownsTasks: true, snapshot: snapshot,
                                          capabilities: ["headless_checks", "risk_alarm"])
                ack.windowToken = "token-\(tokens)"
                ack.windowId = "w-me"
                if beside != nil { return [.windowAttachAck(ack)] }
                if let owner {
                    ack.displacedPrevious = true
                    ack.previousWindow = AttachedWindow(label: owner, remote: true)
                }
                owner = nil
                return [.windowAttachAck(ack)]
            case .list:
                return [.sessionList(SessionList(sessions: sessions, tabLayouts: layouts))]
            case .spawn(let request):
                let id = UUID().uuidString.lowercased()
                sessions.append(SessionInfo(sessionId: id, pid: pid, attached: true, exited: false, exitCode: 0, replayBytes: 0,
                                            cwd: "/home/me", meta: request.meta))
                connect(to: id)
                return [.spawned(SpawnedReply(ok: true, sessionId: id, pid: pid, cwd: "/home/me"))]
            case .attach(let request):
                if request.windowToken != "token-\(tokens)" {
                    var reply = AttachedReply(ok: false, error: "Window displaced by takeover")
                    reply.displaced = true
                    return [.attached(reply)]
                }
                guard let session = sessions.first(where: { $0.sessionId == request.sessionId }) else {
                    return [.attached(AttachedReply(ok: false, error: "session not found"))]
                }
                connect(to: request.sessionId)
                let past = outputs[request.sessionId] ?? Data()
                let replay: [DaemonMessage] = [
                    .attached(AttachedReply(ok: true, sessionId: request.sessionId, pid: pid,
                                            exited: session.exited ? true : nil, replayBytes: past.count)),
                    .output(past), .replayDone
                ]
                return replay + (session.exited ? [.exited(code: 3)] : [])
            case .input(let bytes):
                (Thread.current.threadDictionary["session"] as? String).map { outputs[$0, default: Data()] += bytes }
                return [.output(bytes)]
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
        var typed: String {
            daemon.received.compactMap { if case .input(let bytes) = $0 { String(decoding: bytes, as: UTF8.self) } else { nil } }.joined()
        }
        var resizes: [(cols: Int, rows: Int)] {
            daemon.received.compactMap { if case .resize(let r) = $0 { (Int(r.cols), Int(r.rows)) } else { nil } }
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
            remote.drive(tabs, automation) { [weak self] in self?.tabContentView.layoutSubtreeIfNeeded() }
        }

        func close() {
            automation.detachDaemonControlClient()
            panes.forEach { $0.detach() }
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
        func automationCreateNewTab(workingDirectory: String?) { tabs.createNewTab(workingDirectory: workingDirectory) }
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
        // A real change of this Mac's network would end a wait that a test times.
        remote.watchesNetwork = false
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

    /// The host's cortlandd has the risky change alarm: its warnings are left
    /// alone, and it's asked nothing about them.
    func testTheHostsRiskAlarmIsIgnored() throws {
        let window = connect()
        XCTAssertTrue(window.automation.daemonRunsHeadlessChecks)
        XCTAssertFalse(window.automation.daemonScansRisk)
        let worker = UUID(), paneID = JSONValue.string(worker.uuidString.lowercased())
        window.automation.handleDaemonStateEvent([
            "kind": .string("session_opened"), "sessionId": .string("s1"), "paneId": paneID,
            "meta": .object(["paneId": paneID, "headless": .bool(true)]),
        ])
        XCTAssertNotNil(window.automation.headless[worker])
        window.automation.handleDaemonStateEvent([
            "kind": .string("risk_warnings"), "sessionId": .string("s1"), "paneId": paneID,
            "risk": .object(["turn": .string("c1"), "warnings": .array([.object([
                "rule": .string("ci-config"), "path": .string("Jenkinsfile"), "line": .number(0),
                "message": .string("CI file added: Jenkinsfile"), "fingerprint": .string("f"), "root": .string("/home/me"),
                "repository": .string("/home/me"), "commit": .string("c1"), "head": .string(""), "headMoves": .number(0),
            ])])]),
        ])
        XCTAssertNil(RiskCenter.shared.summary(paneID: worker))
        RiskCenter.shared.recheck(paneID: worker)
        pause()
        for case .windowUpdate(let update) in host.daemon.received {
            XCTAssertFalse(update["kind"]?.stringValue?.hasPrefix("risk") == true, "\(update)")
        }
    }

    // MARK: - 1. Attach, spawn, type and read

    func testAPaneRunsOnTheHostAndNothingOfThisMacIsSent() throws {
        let window = connect()
        waitUntil("a shell starts") { self.host.spawns.count == 1 && window.panes.first?.terminalViewController?.isProcessRunning == true }
        window.panes[0].terminalViewController?.send(text: "hello there")
        waitUntil("the output appears") { window.text().contains("hello there") }

        let attach = try json(XCTUnwrap(host.daemon.received.first { if case .windowAttach = $0 { true } else { false } }))
        XCTAssertEqual(Set(attach.keys).subtracting(["termProgramVersion"]), [
            "remote", "sessionAutoApprove", "headlessChecks", "queueChecks", "windowLabel"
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

        // A pane counts as running while it still connects, before it has a session to end.
        waitUntil("the host starts both") { self.host.spawns.count == 2 }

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
        XCTAssertEqual(text(window).detail, "Update cortlandd on box to take over from here.")
        let view = RemoteFailureView()
        view.show(window.remote.state, host: window.remote)
        XCTAssertEqual([view.retry.isHidden, view.takeOver.isHidden, view.close.isHidden], [true, true, false])
        XCTAssertEqual(view.close.title, "Close window")
        let asked = host.windowAttaches.count
        window.remote.takeOver()
        window.remote.checkConnection()
        pause(1.5)
        XCTAssertEqual(host.windowAttaches.count, asked, "an older cortlandd isn't asked again")
        host.refusal = nil
        window.remote.connect()
        waitUntil("Try again connects") { window.remote.isConnected && !window.panes.isEmpty }

        let ssh = RemoteHost(name: "box", host: "me@box")
        XCTAssertEqual(RemoteWindow.text(for: .ssh("Host key verification failed."), host: ssh).detail,
                       "Host key verification failed.\n\nConnect once with `ssh me@box` in a terminal, then try again.")
        XCTAssertEqual(RemoteWindow.text(for: .ssh("Connection refused"), host: ssh).detail, "Connection refused")
        XCTAssertEqual(RemoteWindow.text(for: .cantInstall("Darwin arm64"), host: ssh).title,
                       "box doesn't have cortlandd, the helper that keeps sessions running.")
        XCTAssertEqual(RemoteWindow.text(for: .cantInstall("Darwin arm64"), host: ssh).detail,
                       "Cortland can only install it on Linux, on x86_64 or aarch64. box is Darwin arm64.")
        XCTAssertEqual(RemoteWindow.text(for: .noRemoteBin, host: RemoteHost(name: "box", host: "box", remoteBin: "/opt/cortlandd")).detail,
                       "There's no cortlandd at /opt/cortlandd. Correct `remote_bin` for this host in config.toml, or remove it.")
    }

    // MARK: - Reconnecting

    /// Two panes, "one" and "two", with their session ids, each having printed its name.
    private func connectTwo() throws -> (Window, [String]) {
        let window = connect(until: nil)
        window.remote.retryDelays = [0.2]
        waitUntil("a shell starts") { window.panes.first?.terminalViewController?.savedSession != nil }
        XCTAssertTrue(window.tabs.createNewTab())
        waitUntil("a second starts") { window.panes.count == 2 && window.panes[1].terminalViewController?.savedSession != nil }
        window.tabContentView.layoutSubtreeIfNeeded()
        for (pane, text) in zip(window.panes, ["one", "two"]) { pane.terminalViewController?.send(text: text + "\r\n") }
        waitUntil("both print") { window.text(0).contains("one") && window.text(1).contains("two") }
        return (window, window.panes.compactMap { $0.terminalViewController?.savedSession?.id })
    }

    private func goDown(_ window: Window, line: UInt = #line) {
        bridge.isDown = true
        bridge.drop()
        waitUntil("it is away", line: line) { self.isAway(window) }
    }

    private func isAway(_ window: Window) -> Bool {
        if case .reconnecting = window.remote.state { true } else { false }
    }

    private func comeBack(_ window: Window, line: UInt = #line) {
        bridge.isDown = false
        waitUntil("it is back", line: line) {
            window.remote.isConnected && window.panes.allSatisfy { $0.terminalViewController?.isReplaying == false }
        }
        pause()
    }

    private func lines(_ window: Window, _ index: Int) -> [String] {
        window.text(index).split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    }

    func testItComesBackByItselfWithWhatWasPrintedMeanwhileOnce() throws {
        let (window, ids) = try connectTwo()
        let panes = window.panes.map(\.id)
        goDown(window)
        pause(0.2)
        XCTAssertEqual(lines(window, 0), ["one"], "the last screen stays")
        XCTAssertEqual(window.panes.map { $0.terminalViewController?.isProcessRunning }, [true, true], "nothing ended")
        XCTAssertFalse(window.tabs.createNewTab())
        host.print("meanwhile\r\n", in: ids[0])
        let attached = host.attaches.count
        comeBack(window)

        XCTAssertEqual(lines(window, 0), ["one", "meanwhile"])
        XCTAssertEqual(lines(window, 1), ["two"])
        XCTAssertEqual(window.panes.map(\.id), panes)
        XCTAssertEqual(host.windowAttaches.map(\.windowToken), [nil, "token-1"], "the same window again")
        let again = host.attaches[attached...]
        XCTAssertEqual(Set(again.map(\.sessionId)), Set(ids))
        XCTAssertEqual(again.count, 2, "each once")
        XCTAssertTrue(again.allSatisfy { $0.windowToken == "token-1" })
        XCTAssertEqual([host.spawns.count, host.kills], [2, 0])
        window.panes[0].terminalViewController?.send(text: "after")
        waitUntil("it can be typed in") { self.lines(window, 0) == ["one", "meanwhile", "after"] }

        // And once more: the first return left everything as it was.
        goDown(window)
        host.print("\r\nagain\r\n", in: ids[1])
        comeBack(window)
        XCTAssertEqual(lines(window, 0), ["one", "meanwhile", "after"])
        XCTAssertEqual(lines(window, 1), ["two", "again"])
    }

    func testWhatIsTypedWhileItIsDownNeverArrives() throws {
        let (window, _) = try connectTwo()
        let typed = host.typed
        goDown(window)
        let terminal = try XCTUnwrap(window.panes[0].terminalViewController)
        terminal.send(text: "sent")
        terminal.send(key: "enter")
        terminal.submit(pasting: "pasted")
        let keys = try XCTUnwrap(terminal.view.subviews.lazy.compactMap { $0 as? any NSTextInputClient }.first)
        keys.insertText("keyed", replacementRange: NSRange(location: NSNotFound, length: 0))
        terminal.sendOnShellReady("started")
        XCTAssertFalse(terminal.hasUnsentInput)
        pause()
        XCTAssertEqual(lines(window, 0), ["one"])
        comeBack(window)
        pause(1)
        XCTAssertEqual(host.typed, typed)
        terminal.send(text: "x")
        waitUntil("typing works again") { self.host.typed == typed + "x" }
    }

    func testASilentLinkIsFoundAfterAWake() throws {
        let (window, _) = try connectTwo()
        window.close()
        window.remote.close()
        // Again, with a shorter wait than 5 s.
        let remote = RemoteWindow(host: window.remote.host)
        remote.watchesNetwork = false
        remote.timing.checkTimeout = 0.5
        remote.retryDelays = [0.1]
        RemoteWindow.current = remote
        let again = Window(remote)
        windows.append(again)
        remote.connect()
        waitUntil("it connects") { again.panes.count == 2 && remote.isConnected }
        pause()
        bridge.silence()
        pause(0.8)
        XCTAssertTrue(remote.isConnected, "nothing has told it")
        let start = Date()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        waitUntil("it is noticed") { self.isAway(again) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        comeBack(again)
        XCTAssertEqual(lines(again, 0), ["one"])

        // Down when it wakes: at once.
        remote.retryDelays = [60]
        goDown(again)
        bridge.isDown = false
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        waitUntil("it doesn't wait", timeout: 5) { remote.isConnected }
    }

    func testSessionsThatEndedAndStartedMeanwhile() throws {
        let (window, ids) = try connectTwo()
        goDown(window)
        host.print("last words\r\n", in: ids[0])
        host.exit(ids[0])
        host.forget(ids[1])
        let new = UUID()
        host.add(session("s-new", pane: new))
        host.add(session("s-worker", pane: UUID(), headless: true))
        comeBack(window)
        let ended = "[This session ended while the window was disconnected]"
        XCTAssertEqual(lines(window, 0), ["one", "last words", ended])
        XCTAssertEqual(lines(window, 1), ["two", ended])
        XCTAssertEqual(window.panes.prefix(2).map { $0.terminalViewController?.isProcessRunning }, [false, false])
        XCTAssertEqual(window.panes.count, 3)
        XCTAssertEqual(window.panes.last?.id, new)
        XCTAssertEqual(window.tabs.activeTabIndex, 1, "the tab in front stays")
        window.tabs.switchToTab(index: 2)
        window.tabContentView.layoutSubtreeIfNeeded()
        waitUntil("the new one opens") { window.text(2).contains("past output") }
        XCTAssertEqual([host.spawns.count, host.kills], [2, 0])
    }

    func testRetryTimesReconnectNowAndClosing() throws {
        let delays = RemoteWindow(host: RemoteHost(name: "b", host: "b")).retryDelays
        XCTAssertEqual((0..<8).map { RemoteWindow.delay(before: $0, in: delays) }, [1, 2, 4, 8, 16, 30, 30, 30])

        let (window, _) = try connectTwo()
        window.remote.retryDelays = [0.3, 0.6]
        let before = bridge.connects.count
        goDown(window)
        waitUntil("it goes on trying") { self.bridge.connects.count >= before + 3 }
        let times = bridge.connects[before...].map { $0.timeIntervalSinceReferenceDate }
        XCTAssertGreaterThan(times[1] - times[0], 0.55)
        XCTAssertGreaterThan(times[2] - times[1], 0.55, "the last one repeats")
        comeBack(window)

        window.remote.retryDelays = [60]
        goDown(window)
        bridge.isDown = false
        pause()
        XCTAssertTrue(isAway(window), "waiting")
        window.remote.reconnectNow()
        waitUntil("it skips the wait", timeout: 5) { window.remote.isConnected }
        pause()
        // For a link that seems stuck: another child.
        let connects = bridge.connects.count
        window.remote.reconnectNow()
        waitUntil("it connects anew") { window.remote.isConnected && self.bridge.connects.count == connects + 1 }

        window.remote.retryDelays = [0.2]
        goDown(window)
        window.remote.close()
        bridge.isDown = false
        pause(0.3)
        let last = bridge.connects.count
        pause(1)
        XCTAssertEqual(bridge.connects.count, last, "no more tries")
        XCTAssertFalse(window.remote.link.isConnected)
        XCTAssertEqual(children(named: "nc"), 0)
    }

    private func children(named name: String) -> Int {
        var pids = [pid_t](repeating: 0, count: 256)
        let count = Int(proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(0, count)).filter { pid in
            var buffer = [CChar](repeating: 0, count: 256)
            proc_name(pid, &buffer, 256)
            return String(cString: buffer) == name
        }.count
    }

    func testAnApprovalWaitsAndTheHostsListReplacesIt() throws {
        let (window, _) = try connectTwo()
        func approval(_ id: Double) -> JSONValue {
            .object(["id": .number(id), "path": .string("/home/me/\(Int(id)).go"), "old": .string("a"), "new": .string("b")])
        }
        window.automation.handleDaemonStateEvent(["kind": .string("approvals"), "approvals": .array([approval(7)])])
        let entry = try XCTUnwrap(ApprovalQueue.shared.pending.first)
        XCTAssertTrue(ApprovalQueue.shared.canResolve(entry))
        goDown(window)
        XCTAssertEqual(ApprovalQueue.shared.pending.map(\.id), [entry.id])
        XCTAssertFalse(ApprovalQueue.shared.canResolve(entry))
        host.ask([approval(8)])
        comeBack(window)
        XCTAssertEqual(ApprovalQueue.shared.pending.map(\.path), ["/home/me/8.go"])
        XCTAssertTrue(ApprovalQueue.shared.pending.allSatisfy(ApprovalQueue.shared.canResolve))
        XCTAssertTrue(host.updates("approval_resolve").isEmpty)
        XCTAssertTrue(host.updates("adopt_tasks").isEmpty)
    }

    func testAModeChangedWhileItIsDownIsSentOnce() throws {
        let (window, _) = try connectTwo()
        goDown(window)
        comeBack(window)
        XCTAssertTrue(host.windowAttaches.allSatisfy { $0.approvalMode == nil && $0.sandboxApprovalMode == nil })
        XCTAssertTrue(host.updates("approval_mode").isEmpty, "coming back sends none")
        goDown(window)
        window.remote.setApprovalMode("auto", sandboxMode: "auto")
        pause()
        XCTAssertTrue(host.updates("approval_mode").isEmpty)
        comeBack(window)
        goDown(window)
        comeBack(window)
        XCTAssertEqual(host.updates("approval_mode").map { $0["mode"]?.stringValue }, ["auto"])
    }

    func testClosingAPaneWhileItIsDownEndsItsSessionOnceBack() throws {
        let (window, ids) = try connectTwo()
        goDown(window)
        window.tabs.closeTab(index: 1)
        XCTAssertEqual(window.panes.count, 1)
        comeBack(window)
        waitUntil("it ends") { self.host.kills == 1 }
        XCTAssertEqual(window.panes.compactMap { $0.terminalViewController?.savedSession?.id }, [ids[0]], "and isn't reopened")
    }

    func testOnePaneThatLosesItsConnectionComesBackAlone() throws {
        let (window, ids) = try connectTwo()
        let attached = host.attaches.count
        host.hangUp(ids[0])
        waitUntil("it is taken up again") { self.host.attaches.count == attached + 1 }
        pause()
        XCTAssertTrue(window.remote.isConnected)
        XCTAssertEqual(host.attaches.last?.sessionId, ids[0])
        XCTAssertEqual(lines(window, 0), ["one"])
        XCTAssertEqual(host.windowAttaches.count, 1)
    }

    func testQuittingWhileItIsDownIsImmediateAndEndsNothing() throws {
        let (window, _) = try connectTwo()
        goDown(window)
        let start = Date()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        bridge.isDown = false
        pause(1)
        XCTAssertFalse(window.remote.link.isConnected)
        XCTAssertEqual(host.kills, 0)
        XCTAssertEqual(host.ids.count, 2)
    }

    func testTheBannerSaysWhatSshRefusedAndItGoesOnTrying() throws {
        let refused = NSTemporaryDirectory() + "cortland-refused-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: refused) }
        let window = connect(["/bin/sh", "-c", "[ -e '\(refused)' ] && { echo 'me@box: Permission denied (publickey).' >&2; exit 255; }; exec \"$@\"",
                              "sh"] + bridge.command)
        window.remote.retryDelays = [0.2]
        let banner = RemoteDisconnectedBanner()
        let failure = RemoteFailureView()
        banner.show(window.remote.state, host: window.remote)
        XCTAssertTrue(banner.isHidden)
        FileManager.default.createFile(atPath: refused, contents: nil)
        bridge.drop()
        waitUntil("ssh refuses") { window.remote.state == .reconnecting("me@box: Permission denied (publickey).") }
        banner.show(window.remote.state, host: window.remote)
        failure.show(window.remote.state, host: window.remote)
        XCTAssertFalse(banner.isHidden)
        XCTAssertTrue(failure.isHidden, "the last screen stays in sight")
        XCTAssertEqual(banner.label.stringValue, "Disconnected from box, reconnecting. Keystrokes are ignored until reconnected.")
        XCTAssertEqual(banner.note.stringValue, "me@box: Permission denied (publickey).")
        XCTAssertFalse(banner.note.isHidden)
        try FileManager.default.removeItem(atPath: refused)
        waitUntil("it was still trying") { window.remote.isConnected }
        banner.show(window.remote.state, host: window.remote)
        XCTAssertTrue(banner.isHidden)

        XCTAssertNil(RemoteWindow.note(on: .ssh("Connection refused"), host: window.remote.host))
        let pill = RemoteHostPill(name: "box")
        var clicks = 0
        pill.onReconnect = { clicks += 1 }
        pill.show(.connected)
        XCTAssertEqual(pill.menu?.items.map(\.title), ["Reconnect Now"])
        pill.menu?.performActionForItem(at: 0)
        XCTAssertEqual(clicks, 1)
    }

    // MARK: - Taking over

    func testARefusedWindowAsksAndCancelChangesNothing() throws {
        host.add(session("s-1", pane: UUID()))
        host.give(to: "desk (remote)")
        let window = connect(until: .failed(.alreadyAttached(by: "desk (remote)")))
        let view = RemoteFailureView()
        view.show(window.remote.state, host: window.remote)
        XCTAssertFalse(view.isHidden)
        XCTAssertEqual(view.title.stringValue, "Sessions on box are open in another window (desk (remote)).")
        XCTAssertEqual(view.detail.stringValue, "Taking over moves control of running terminals and agents to this window. "
            + "The other window will be paused and told you took over. Nothing is stopped.")
        XCTAssertEqual([view.retry.isHidden, view.takeOver.isHidden, view.close.isHidden], [true, false, false])
        XCTAssertEqual([view.takeOver.title, view.close.title], ["Take over here", "Cancel"])
        XCTAssertEqual(view.takeOver.keyEquivalent, "", "only a click takes over")

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        window.remote.checkConnection()
        pause()
        var closes = 0
        view.onClose = { closes += 1 }
        view.close.performClick(nil)
        XCTAssertEqual(closes, 1)
        window.remote.close()
        pause()
        XCTAssertTrue(host.windowAttaches.allSatisfy { $0.takeover == nil })
        XCTAssertTrue(host.attaches.isEmpty)
        XCTAssertEqual([host.spawns.count, host.kills], [0, 0])
        XCTAssertTrue(window.tabs.tabs.isEmpty)
    }

    func testTakingOverIsAskedOnceAndOpensEverySession() throws {
        host.add(session("s-1", pane: UUID()))
        host.add(session("s-2", pane: UUID()))
        host.give(to: "desk (remote)")
        let window = connect(until: .failed(.alreadyAttached(by: "desk (remote)")))
        var notices: [String] = []
        window.remote.onNotice = { notices.append($0) }
        window.remote.takeOver()
        window.remote.takeOver()
        waitUntil("it takes over") { window.remote.isConnected && window.panes.count == 2 }
        window.tabs.switchToTab(index: 1)
        window.tabContentView.layoutSubtreeIfNeeded()
        waitUntil("what they printed is back") { window.text(0).contains("past output") && window.text(1).contains("past output") }
        XCTAssertEqual(host.windowAttaches.map(\.takeover), [nil, true])
        XCTAssertEqual(notices, ["Took over sessions from desk (remote)."])
        XCTAssertEqual([host.spawns.count, host.kills], [0, 0])

        // Reconnecting later is never a takeover.
        window.remote.retryDelays = [0.2]
        goDown(window)
        comeBack(window)
        XCTAssertEqual(host.windowAttaches.last?.takeover, nil)
        XCTAssertEqual(host.windowAttaches.last?.windowToken, "token-2")
        XCTAssertEqual(notices.count, 1)
    }

    private func isPaused(_ window: Window) -> Bool {
        if case .paused = window.remote.state { true } else { false }
    }

    func testADisplacedWindowSendsNothingAndStaysPaused() throws {
        let (window, ids) = try connectTwo()
        pause(1)  // for the tabs' layouts
        let (sent, connects) = (host.daemon.received.count, bridge.connects.count)
        host.takeAway(by: "laptop (remote)")
        waitUntil("it is paused") { window.remote.state == .paused(.init(by: "laptop (remote)")) }
        XCTAssertFalse(window.remote.link.isConnected)

        let banner = RemoteDisconnectedBanner(), failure = RemoteFailureView(), pill = RemoteHostPill(name: "box")
        banner.show(window.remote.state, host: window.remote)
        failure.show(window.remote.state, host: window.remote)
        pill.show(window.remote.state)
        XCTAssertEqual(banner.label.stringValue, "Sessions moved to laptop (remote). This window is paused; keystrokes are ignored.")
        XCTAssertEqual([banner.isHidden, banner.reconnect.isHidden, banner.takeBack.isHidden, banner.close.isHidden, failure.isHidden],
                       [false, true, false, false, true])
        XCTAssertEqual(pill.menu?.items.first?.isEnabled, false)

        let terminal = try XCTUnwrap(window.panes[0].terminalViewController)
        terminal.send(text: "typed")
        terminal.submit(pasting: "pasted")
        XCTAssertFalse(window.tabs.createNewTab())
        window.automation.syncWindowStateToDaemon()
        window.tabs.hostLayoutsChanged()
        bridge.drop()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        window.remote.reconnectNow()
        window.remote.connect()
        window.remote.checkConnection()
        pause(2.5)
        XCTAssertTrue(isPaused(window))
        XCTAssertEqual(host.daemon.received.count, sent)
        XCTAssertEqual(bridge.connects.count, connects)
        XCTAssertEqual([lines(window, 0), lines(window, 1)], [["one"], ["two"]], "the last screens stay")
        XCTAssertEqual(window.panes.map { $0.terminalViewController?.isProcessRunning }, [true, true])
        XCTAssertEqual(host.ids, ids)
    }

    func testTakingBackRestoresEveryPane() throws {
        let (window, ids) = try connectTwo()
        host.takeAway(by: "laptop (remote)")
        waitUntil("it is paused") { self.isPaused(window) }
        window.panes[0].terminalViewController?.send(text: "lost")
        host.print("meanwhile\r\n", in: ids[0])
        host.print("more\r\n", in: ids[1])
        let new = UUID()
        host.add(session("s-new", pane: new))
        let attached = host.attaches.count

        // A host that can't be reached leaves it paused, and isn't tried again.
        bridge.isDown = true
        let connects = bridge.connects.count
        window.remote.takeOver()
        XCTAssertEqual(window.remote.state, .paused(.init(by: "laptop (remote)", isTakingBack: true)))
        waitUntil("it can't") {
            if case .paused(let pause) = window.remote.state { !pause.isTakingBack && pause.problem != nil } else { false }
        }
        pause(1)
        XCTAssertEqual(bridge.connects.count, connects + 1)
        XCTAssertTrue(isPaused(window))
        bridge.isDown = false

        var notices: [String] = []
        window.remote.onNotice = { notices.append($0) }
        window.remote.takeOver()
        window.remote.takeOver()
        comeBack(window)
        XCTAssertEqual(host.windowAttaches.map(\.takeover), [nil, true])
        XCTAssertNil(host.windowAttaches[1].approvalMode)
        XCTAssertEqual(notices, ["Took over sessions from laptop (remote)."])
        XCTAssertEqual(lines(window, 0), ["one", "meanwhile"])
        XCTAssertEqual(lines(window, 1), ["two", "more"])
        XCTAssertEqual(window.panes.map(\.id).last, new)
        XCTAssertEqual(window.panes.count, 3)
        XCTAssertEqual(Set(host.attaches[attached...].map(\.sessionId)).intersection(ids), Set(ids))
        XCTAssertTrue(host.attaches[attached...].allSatisfy { $0.windowToken == "token-2" })
        XCTAssertEqual([host.spawns.count, host.kills], [2, 0])
        window.panes[0].terminalViewController?.send(text: "after")
        waitUntil("it can be typed in") { self.lines(window, 0) == ["one", "meanwhile", "after"] }
    }

    func testClosingAPausedPaneOrWindowEndsNothing() throws {
        let (window, ids) = try connectTwo()
        host.takeAway(by: "laptop (remote)")
        waitUntil("it is paused") { self.isPaused(window) }
        window.tabs.closeTab(index: 1)
        XCTAssertEqual(window.panes.count, 1)
        window.remote.takeOver()
        waitUntil("its session opens again") { window.remote.isConnected && window.panes.count == 2 }
        pause()
        XCTAssertEqual(host.kills, 0, "nor once it's back")
        XCTAssertEqual(host.ids, ids)

        host.takeAway(by: "laptop (remote)")
        waitUntil("it is paused again") { self.isPaused(window) }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        pause()
        XCTAssertEqual(host.kills, 0)
        XCTAssertEqual(host.ids, ids)
    }

    func testAWindowDisplacedWhileItWasAwayPausesOnceItHears() throws {
        // Refused as it reconnects: it slept through being told.
        let (window, _) = try connectTwo()
        goDown(window)
        window.tabs.closeTab(index: 1)
        host.give(to: "laptop (remote)")
        bridge.isDown = false
        waitUntil("it is paused") { window.remote.state == .paused(.init(by: "laptop (remote)")) }
        let attaches = host.windowAttaches.count
        pause(1)
        XCTAssertEqual(host.windowAttaches.count, attaches)
        window.remote.takeOver()
        waitUntil("it is back") { window.remote.isConnected && window.panes.count == 2 }
        pause()
        XCTAssertEqual(host.kills, 0, "what was closed before is the other window's by now")

        // Or told by a pane's own attach.
        let id = try XCTUnwrap(window.panes[0].terminalViewController?.savedSession?.id)
        host.give(to: nil)
        host.hangUp(id)
        waitUntil("a pane hears it") { window.remote.state == .paused(.init(by: "another window")) }

        // An older cortlandd: no way to take back, and no retrying.
        let banner = RemoteDisconnectedBanner()
        banner.show(.paused(.init(by: nil)), host: window.remote)
        XCTAssertEqual(banner.label.stringValue, "Another window is already attached on box. Update cortlandd on box to take over from here.")
        XCTAssertEqual([banner.reconnect.isHidden, banner.takeBack.isHidden, banner.close.isHidden], [true, true, false])
    }

    func testTheWindowsLabelIsAtMost64Characters() {
        XCTAssertEqual(RemoteWindow.label(for: "Desk Mac"), "Desk Mac (remote)")
        XCTAssertEqual(RemoteWindow.label(for: nil), "Mac (remote)")
        let long = RemoteWindow.label(for: String(repeating: "🖥", count: 60))
        XCTAssertLessThanOrEqual(long.utf16.count, 64)
        XCTAssertTrue(long.hasSuffix("🖥 (remote)"))
    }

    // MARK: - Alongside another window

    nonisolated static func windows(_ list: [(id: String, label: String)], active: String? = nil) -> JSONValue {
        .array(list.map {
            .object(["windowId": .string($0.id), "label": .string($0.label), "remote": .bool(true), "active": .bool($0.id == active)])
        })
    }

    private func size(_ session: String, _ cols: Double, _ rows: Double, by id: String, _ label: String) -> [String: JSONValue] {
        ["kind": .string("session_size"), "sessionId": .string(session), "cols": .number(cols), "rows": .number(rows),
         "ownerWindowId": .string(id), "ownerLabel": .string(label)]
    }

    private func opened(_ session: String, pane: UUID, _ meta: [String: JSONValue] = [:]) -> [String: JSONValue] {
        ["kind": .string("session_opened"), "sessionId": .string(session), "paneId": .string(pane.uuidString.lowercased()), "meta": .object(meta)]
    }

    /// Attached beside "desk (remote)", with one session open, in front.
    private func attachBeside(_ pane: UUID = UUID()) throws -> (Window, TerminalViewController) {
        host.add(session("s-1", pane: pane))
        host.share(with: "desk (remote)")
        let window = connect(until: .failed(.alreadyAttached(by: "desk (remote)", alongside: true)))
        window.remote.retryDelays = [0.2]
        window.automation.isInFront = { true }
        window.remote.attachAlongside()
        waitUntil("it attaches") { window.remote.isConnected && window.panes.count == 1 }
        window.tabContentView.layoutSubtreeIfNeeded()
        waitUntil("the pane opens") { window.text().contains("past output") }
        pause()
        return (window, try XCTUnwrap(window.panes[0].terminalViewController))
    }

    private func screen(_ terminal: TerminalViewController) -> TerminalView {
        terminal.view.subviews.lazy.compactMap { $0 as? TerminalView }.first!
    }

    private func grid(_ terminal: TerminalViewController) -> [Int] {
        [screen(terminal).getTerminal().cols, screen(terminal).getTerminal().rows]
    }

    func testAttachingAlongsideTakesNothingAndReconnectsAlongside() throws {
        host.add(session("s-1", pane: UUID()))
        host.share(with: "desk (remote)")
        let window = connect(until: .failed(.alreadyAttached(by: "desk (remote)", alongside: true)))
        window.remote.retryDelays = [0.2]
        var notices: [String] = []
        window.remote.onNotice = { notices.append($0) }

        let view = RemoteFailureView()
        view.show(window.remote.state, host: window.remote)
        XCTAssertEqual(view.detail.stringValue, "Attaching alongside shares running terminals and agents with the other window; "
            + "both stay open. Taking over moves them to this window and pauses the other one. Nothing is stopped either way.")
        let row = try XCTUnwrap(view.alongside.superview as? NSStackView)
        XCTAssertEqual(row.arrangedSubviews.filter { !$0.isHidden }.compactMap { ($0 as? NSButton)?.title },
                       ["Cancel", "Attach alongside", "Take over here"])
        view.onAlongside = { window.remote.attachAlongside() }
        view.alongside.performClick(nil)
        view.alongside.performClick(nil)
        waitUntil("it attaches") { window.remote.isConnected && window.panes.count == 1 }
        window.tabContentView.layoutSubtreeIfNeeded()
        waitUntil("the pane opens") { window.text().contains("past output") }
        XCTAssertEqual(notices, ["Attached alongside desk (remote)."])
        XCTAssertEqual(host.windowAttaches.map(\.multiAttach), [nil, true])

        goDown(window)
        comeBack(window)
        XCTAssertEqual(host.windowAttaches.map(\.multiAttach), [nil, true, true])
        XCTAssertEqual(host.windowAttaches.last?.windowToken, "token-2")
        XCTAssertTrue(host.windowAttaches.allSatisfy { $0.takeover == nil })
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual([host.spawns.count, host.kills], [0, 0])

        // Closing the window leaves everything to the other one, closing a tab ends its session.
        XCTAssertTrue(window.tabs.createNewTab())
        waitUntil("a second starts") { window.panes.last?.terminalViewController?.savedSession != nil && window.panes.count == 2 }
        window.tabs.closeTab(index: 0)
        waitUntil("its session ends") { self.host.kills == 1 }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        pause()
        XCTAssertEqual(host.kills, 1)

        view.show(.failed(.alreadyAttached(by: "desk (remote)")), host: window.remote)
        XCTAssertTrue(view.alongside.isHidden, "an older cortlandd")
    }

    func testAWindowThatAnotherJoinedReconnectsAlongsideIt() throws {
        let (window, _) = try connectTwo()
        host.share(with: "laptop (remote)")
        host.push(["kind": .string("window_list"), "windows": Self.windows([("w-me", "me"), ("w-other", "laptop (remote)")])])
        waitUntil("it hears of the other") { window.remote.others.summary == "2 windows" }
        goDown(window)
        XCTAssertNil(window.remote.others.summary)
        // Started meanwhile, there: only listed.
        var other = session("s-new", pane: UUID())
        other.attached = true
        host.add(other)
        comeBack(window)
        XCTAssertEqual(host.windowAttaches.map(\.multiAttach), [nil, true])
        XCTAssertEqual(window.panes.count, 2)
        XCTAssertEqual(window.remote.others.opened.map(\.sessionId), ["s-new"])
        XCTAssertEqual(window.remote.others.summary, "2 windows")
    }

    func testAnotherWindowsSizeIsKeptUntilThisOneTypesOrFocuses() throws {
        let (window, terminal) = try attachBeside()
        waitUntil("its focused pane is said") { !self.host.updates("focus").isEmpty }
        let own = grid(terminal), pane = terminal.view.bounds

        // Larger: cut off, with the badge in sight.
        host.push(size("s-1", 200, 90, by: "w-other", "desk (remote)"))
        waitUntil("it takes the size") { self.grid(terminal) == [200, 90] }
        XCTAssertFalse(terminal.sizeBadge.isHidden)
        XCTAssertEqual(terminal.sizeBadge.text, "200x90, sized by desk (remote)")
        XCTAssertEqual(terminal.sizeBadge.toolTip,
                       "Another window set this terminal's size. Type here or focus this window to size it to this window.")
        XCTAssertTrue(pane.contains(terminal.sizeBadge.frame), "\(terminal.sizeBadge.frame) in \(pane)")
        XCTAssertEqual(terminal.sizeBadge.frame.maxX, pane.maxX - 6, accuracy: 1)
        XCTAssertNotNil(screen(terminal).layer?.mask)

        // Printed far down: the rows move up to the cursor.
        let bottom = screen(terminal).frame.minY
        terminal.send(text: "\u{1B}[90;1Hlast row")
        waitUntil("it is printed") { window.text().contains("last row") }
        XCTAssertGreaterThan(screen(terminal).frame.minY, bottom)
        XCTAssertGreaterThanOrEqual(screen(terminal).frame.minY, 0)

        // The pane changes, the terminal doesn't, and the host hears of it.
        window.tabContentView.setFrameSize(NSSize(width: 800, height: 600))
        window.tabContentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(grid(terminal), [200, 90])
        waitUntil("the host hears of it") { self.host.resizes.last.map { $0.cols < own[0] && $0.rows < own[1] } ?? false }
        let resized = try XCTUnwrap(host.resizes.last)
        XCTAssertLessThan(resized.cols, own[0])
        XCTAssertLessThan(resized.rows, own[1])
        XCTAssertGreaterThan(resized.cols, 40)

        // Smaller: space around it.
        host.push(size("s-1", 40, 10, by: "w-other", "desk (remote)"))
        waitUntil("it takes that one") { self.grid(terminal) == [40, 10] }
        XCTAssertNil(screen(terminal).layer?.mask)
        XCTAssertGreaterThan(terminal.sizeBadge.frame.minY, 100, "just under the text")

        // An answer to a program isn't sent: it would count as typing.
        let typed = host.typed
        screen(terminal).feed(text: "\u{1B}[6n")
        pause()
        XCTAssertEqual(host.typed, typed)
        terminal.send(text: "k")
        waitUntil("typing is") { self.host.typed == typed + "k" }

        // Focusing the window says so.
        let focused = host.updates("focus").count
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        waitUntil("focus is sent") { self.host.updates("focus").count == focused + 1 }
        XCTAssertEqual(host.updates("focus").last?["paneId"]?.stringValue, window.panes[0].id.uuidString.lowercased())

        // The host then gives it the size.
        host.push(size("s-1", Double(resized.cols), Double(resized.rows), by: "w-me", "me"))
        waitUntil("it is its own again") { self.grid(terminal) == [resized.cols, resized.rows] }
        XCTAssertTrue(terminal.sizeBadge.isHidden)
        XCTAssertNil(screen(terminal).layer?.mask)
    }

    func testFocusIsOnlySentWhenThePersonMoves() throws {
        let (window, _) = try attachBeside()
        waitUntil("the first is sent") { !self.host.updates("focus").isEmpty }
        pause()
        let sent = host.updates("focus").count
        let pane = window.panes[0].id
        window.automation.notifyDaemonFocus(paneID: pane)
        goDown(window)
        comeBack(window)
        XCTAssertEqual(host.updates("focus").count, sent, "nobody focused it")
        window.automation.isInFront = { false }
        window.automation.notifyDaemonFocus(paneID: UUID())
        pause()
        XCTAssertEqual(host.updates("focus").count, sent, "the window is behind")
        window.automation.isInFront = { true }
        window.automation.notifyDaemonFocus(paneID: UUID())
        waitUntil("another pane is") { self.host.updates("focus").count == sent + 1 }
    }

    func testTheWindowListLeavesThisOneOut() {
        var others = OtherWindows(id: "w-me", label: "Mac (remote)")
        XCTAssertNil(others.summary)
        func hear(_ list: [(id: String, label: String)], active: String? = nil) {
            others.apply(["kind": .string("window_list"), "windows": Self.windows(list, active: active)])
        }
        let pill = RemoteWindowsPill()
        pill.show(others)
        XCTAssertTrue(pill.isHidden)

        hear([("w-me", "Mac (remote)"), ("w-1", "desk")], active: "w-1")
        pill.show(others)
        XCTAssertFalse(pill.isHidden)
        XCTAssertEqual(pill.label.stringValue, "2 windows")
        XCTAssertEqual(pill.toolTip, "Also attached:\ndesk (last active)")

        hear([("w-1", "Mac (remote)"), ("w-me", "Mac (remote)")], active: "w-me")
        XCTAssertEqual(others.windows, [.init(label: "Mac (remote)")], "another one with the same label")
        XCTAssertEqual(others.tooltip, "Also attached:\nMac (remote)")

        hear([("w-me", "Mac (remote)")], active: "w-me")
        pill.show(others)
        XCTAssertTrue(pill.isHidden)

        // Without ids, the label tells, once.
        others = OtherWindows(label: "Mac (remote)", windows: Self.windows([("", "Mac (remote)"), ("", "Mac (remote)")]))
        XCTAssertEqual(others.windows.count, 1)
    }

    func testSessionsOpenedElsewhereAreListedAndOpenHereOnce() throws {
        let (window, _) = try attachBeside()
        let (pane, second) = (UUID(), UUID())
        let list = OpenedElsewhereView()
        func texts() -> [String] {
            list.show(window.remote.others.opened)
            return list.arrangedSubviews.flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [$0] }
                .compactMap { ($0 as? NSButton)?.title ?? ($0 as? NSTextField)?.stringValue }
        }
        XCTAssertEqual(texts(), [])
        host.add(session("s-2", pane: pane))
        host.push(opened("s-2", pane: pane, ["cwd": .string("/home/me/api")]))
        host.push(opened("s-2", pane: pane))
        host.push(opened("s-3", pane: second, ["name": .string("logs")]))
        host.push(opened("s-4", pane: UUID(), ["headless": .bool(true)]))
        host.push(opened("s-1", pane: window.panes[0].id))
        waitUntil("they are listed") { window.remote.others.opened.count == 2 }
        pause()
        XCTAssertEqual(texts(), ["OPEN IN ANOTHER WINDOW", "api", "Open here", "logs", "Open here"])
        XCTAssertEqual(window.panes.count, 1, "nothing opens by itself")

        host.push(["kind": .string("pane_renamed"), "paneId": .string(pane.uuidString.lowercased()), "name": .string("server")])
        host.push(["kind": .string("session_closed"), "sessionId": .string("s-3")])
        waitUntil("the list follows") { texts() == ["OPEN IN ANOTHER WINDOW", "server", "Open here"] }

        let open = try XCTUnwrap(list.arrangedSubviews.last?.subviews.lazy.compactMap { $0 as? NSButton }.first)
        open.performClick(nil)
        open.performClick(nil)
        XCTAssertEqual(texts(), [])
        XCTAssertEqual(window.panes.map(\.id).last, pane)
        window.tabContentView.layoutSubtreeIfNeeded()
        waitUntil("it opens") { window.text(1).contains("past output") }
        pause()
        XCTAssertEqual(window.panes.count, 2)
        XCTAssertEqual(host.attaches.filter { $0.sessionId == "s-2" }.count, 1)
        XCTAssertEqual([host.spawns.count, host.kills], [0, 0])
    }

    func testAnApprovalAnsweredElsewhereGoesFromHere() throws {
        let (window, _) = try attachBeside()
        func approval(_ id: Double) -> JSONValue {
            .object(["id": .number(id), "path": .string("/home/me/\(Int(id)).go"), "old": .string("a"), "new": .string("b")])
        }
        func hear(_ list: [JSONValue]) { host.push(["kind": .string("approvals"), "approvals": .array(list)]) }
        hear([approval(7), approval(8)])
        waitUntil("both show") { ApprovalQueue.shared.pending.count == 2 }
        var notices: [String] = []
        window.remote.onNotice = { notices.append($0) }
        let (seven, eight) = (ApprovalQueue.shared.pending[0], ApprovalQueue.shared.pending[1])

        hear([approval(8)])
        waitUntil("the answered one goes") { ApprovalQueue.shared.pending.map(\.id) == [eight.id] }
        ApprovalQueue.shared.resolve(id: seven.id, outcome: ApprovalOutcome(accepted: true, remember: .none))
        // Answered here as the other window's answer is on its way.
        ApprovalQueue.shared.resolve(id: eight.id, outcome: ApprovalOutcome(accepted: false, remember: .none))
        hear([])
        waitUntil("it goes") { ApprovalQueue.shared.pending.isEmpty }
        pause()
        XCTAssertEqual(host.updates("approval_resolve").map { $0["id"]?.intValue }, [8], "one that's gone isn't answered")
        XCTAssertEqual(notices, [])
        XCTAssertTrue(window.remote.isConnected)
    }

    func testTheHostsApprovalModeIsShownAndAttachingSendsNone() throws {
        host.mode = "review"
        let (window, _) = try attachBeside()
        XCTAssertEqual([window.remote.approvalMode, window.remote.sandboxApprovalMode], ["review", "review"])
        var changes = 0
        let observer = NotificationCenter.default.addObserver(forName: .hostApprovalModeChanged, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { changes += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        host.push(["kind": .string("approval_mode"), "mode": .string("auto"), "sandboxMode": .string("auto"), "changedBy": .string("desk (remote)")])
        waitUntil("the other window's change shows") { window.remote.approvalMode == "auto" }
        XCTAssertEqual(changes, 1)
        goDown(window)
        comeBack(window)
        XCTAssertEqual(window.remote.approvalMode, "review", "as the host says")
        XCTAssertTrue(host.windowAttaches.allSatisfy { $0.approvalMode == nil && $0.sandboxApprovalMode == nil })
        XCTAssertTrue(host.updates("approval_mode").isEmpty)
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
        for action in ["worktree_list", "verify_run", "show_diff"] {
            XCTAssertEqual(refusal(["action": .string(action)]), "Not available in remote windows: files live on box.")
        }
        XCTAssertNotNil(refusal(["action": .string("pane_split"), "worktree": .string("topic")]))
        XCTAssertEqual(refusal(["action": .string("open_url"), "url": .string("https://example.com")]),
                       "Not available in remote windows: the link is from a program on box.")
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

/// The app itself, with a scratch home: a first launch, and what a remote
/// window's launch leaves alone on this Mac. The test sandbox lets no Apple event through, so the app
/// can't be told to quit here: RemoteWindowTests has what quitting does.
final class RemoteLaunchTests: XCTestCase {
    func testLaunchingLeavesThisMacAlone() throws {
        let home = URL(fileURLWithPath: "/private/tmp/cortland-rl-\(UUID().uuidString.prefix(8))")
        let config = home.appendingPathComponent(".config/cortland")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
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

    @MainActor func testAFirstLaunchGetsTheDefaults() throws {
        let home = URL(fileURLWithPath: "/private/tmp/cortland-fl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent(".config/cortland")

        let app = try launch(home, arguments: [])
        defer {
            if app.isRunning { app.terminate() }
            app.waitUntilExit()
        }
        // The app serves its control socket once its window is up.
        wait("the app is up") {
            !app.isRunning || FileManager.default.fileExists(atPath: folder.appendingPathComponent("cortland.sock").path)
        }
        XCTAssertTrue(app.isRunning)

        let text = try String(contentsOf: folder.appendingPathComponent("config.toml"), encoding: .utf8)
        let made = try Config.decode(text)
        XCTAssertTrue(made.ignored.isEmpty)
        let defaults = Config()
        XCTAssertEqual(made.value.approval?.mode, "ask")
        XCTAssertEqual(made.value.approval?.mode, defaults.approval?.mode)
        XCTAssertEqual(made.value.font.family, defaults.font.family)
        XCTAssertEqual(made.value.font.size, defaults.font.size)
        XCTAssertEqual(made.value.window.opacity, defaults.window.opacity)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("shell-integration/cortland.zsh").path))
    }

    /// The app's own panes, as cortlandd's are in DaemonControl2aTests.
    @MainActor func testTheAppsFirstPaneLoadsTheShellIntegration() throws {
        for (setting, wanted) in [("", "1\n"), ("integration = false\n", "0\n")] {
            let home = URL(fileURLWithPath: "/private/tmp/cortland-fl-\(UUID().uuidString.prefix(8))")
            let config = home.appendingPathComponent(".config/cortland")
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            try "[shell]\nprogram = \"/bin/zsh\"\n\(setting)".write(to: config.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
            try "echo ${+functions[codex]} > ~/loaded\n".write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
            let app = try launch(home, arguments: [])
            defer {
                if app.isRunning { app.terminate() }
                app.waitUntilExit()
            }
            let loaded = home.appendingPathComponent("loaded")
            wait("zsh has started: \(setting)") { (try? String(contentsOf: loaded, encoding: .utf8))?.hasSuffix("\n") == true }
            XCTAssertEqual(try? String(contentsOf: loaded, encoding: .utf8), wanted, setting)
        }
    }

    private func launch(_ home: URL, arguments: [String] = ["--remote", "box"]) throws -> Process {
        let app = Process()
        app.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cortland")
        app.arguments = arguments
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
