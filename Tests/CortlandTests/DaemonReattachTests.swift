import AppKit
import CortlandDaemonProtocol
import Darwin
import SwiftTerm
import XCTest
@testable import Cortland

/// Quitting or crashing with programs running in a real cortlandd, on a temporary
/// socket, and reopening them from a temporary session.json.
@MainActor
final class DaemonReattachTests: XCTestCase {
    var root: URL!
    var socketPath: String!
    var daemon: Process?
    var windows: [Window] = []
    var clipboard: NSPasteboard!

    var sessionFile: URL { root.appendingPathComponent("session.json") }

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/private/tmp/cortland-re-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        useSocket(socketPath)
        clipboard = NSPasteboard(name: NSPasteboard.Name("cortland-test-\(UUID().uuidString)"))
        TerminalViewController.clipboard = clipboard
    }

    override func tearDown() async throws {
        DaemonConnection.killAll(timeout: 3)
        for window in windows { window.tabs.tabs.flatMap(\.panes).forEach { $0.shutdown() } }
        windows = []
        DaemonPty.launcher = nil
        DaemonPty.quitPlan = { DaemonPty.QuitPlan() }
        TerminalViewController.clipboard = .general
        clipboard.releaseGlobally()
        if let daemon, daemon.isRunning {
            daemon.terminate()
            daemon.waitUntilExit()
        }
        daemon = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    @MainActor final class Host: TabHost {
        let tabContentView = NSView()
        var tabConfig = Config()
        func reloadTabBar() {}
        func syncSidebarToActiveTab() {}
        func refreshAgentsBadge() {}
        func updateSidebarDirectory(_ path: String) {}
        func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool { true }
    }

    /// One run of the app.
    @MainActor final class Window {
        let host = Host()
        let tabs: TabController

        init(file: URL, config: Config) {
            host.tabConfig = config
            tabs = TabController(host: host, sessionFile: file)
            tabs.restoreOrCreateInitialTab()
        }

        var panes: [PaneModel] { tabs.tabs.flatMap(\.panes) }

        func layOut() {
            host.tabContentView.setFrameSize(NSSize(width: 1000, height: 700))
            host.tabContentView.layoutSubtreeIfNeeded()
        }
    }

    /// These tests reopen saved panes, so restore_session is on unless a test
    /// passes its own config (the shipped default is off).
    static var restoringConfig: Config {
        var config = Config()
        config.behavior.restoreSession = true
        return config
    }

    func launch(laidOut: Bool = true, config: Config = DaemonReattachTests.restoringConfig) -> Window {
        let window = Window(file: sessionFile, config: config)
        windows.append(window)
        if laidOut { window.layOut() }
        return window
    }

    func postQuit() {
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
    }

    /// The window goes, as when the process ends: nothing in it is told.
    func drop(_ window: inout Window?, line: UInt = #line) {
        weak let tabs = window?.tabs
        autoreleasepool {
            windows.removeAll { $0 === window }
            window = nil
        }
        waitUntil("the old window is gone", line: line) { tabs == nil }
    }

    func useSocket(_ path: String) {
        DaemonPty.launcher = DaemonLauncher(
            socketPath: path,
            binaryPath: Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd").path,
            environment: ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        )
    }

    func startDaemon(_ arguments: [String] = []) throws {
        let process = Process()
        let launcher = try XCTUnwrap(DaemonPty.launcher)
        process.executableURL = URL(fileURLWithPath: launcher.binaryPath)
        process.arguments = ["--socket", socketPath] + arguments
        process.environment = launcher.environment
        process.standardOutput = FileHandle.nullDevice  // or a crash leaves swift test waiting for it
        process.standardError = FileHandle.nullDevice
        try process.run()
        daemon = process
        waitUntil("the daemon listens") { (try? DaemonSocket.connect(self.socketPath)).map { Darwin.close($0) } != nil }
    }

    func waitUntil(_ what: String, timeout: TimeInterval = 20, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date() + timeout
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertTrue(condition(), what, line: line)
    }

    /// Lets what should have no effect have it.
    func pause(_ seconds: TimeInterval = 0.4) {
        RunLoop.main.run(until: Date() + seconds)
    }

    func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

    func client() throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        try client.hello()
        return client
    }

    func sessions() throws -> [SessionInfo] {
        let client = try client()
        defer { client.close() }
        try client.send(.list)
        return try client.next { if case .sessionList(let list) = $0 { return list.sessions } else { return nil } }
    }

    func session(_ id: String) -> SessionInfo? { try? sessions().first { $0.sessionId == id } }

    func waitUntilNoSessions(line: UInt = #line) {
        waitUntil("the daemon has no sessions", line: line) { (try? self.sessions().isEmpty) == true }
    }

    /// Starts a session running `script`, as an earlier run of the app would have
    /// left it. `until` is output to wait for.
    @discardableResult
    func spawn(_ id: String, _ script: String, until: String? = nil, keep: Bool = false) throws -> DaemonTestClient {
        let client = try client()
        try client.send(.spawn(SpawnRequest(sessionId: id, program: "/bin/sh", args: ["-c", script], cwd: root.path,
                                            env: ["PATH=/usr/bin:/bin"], replaceEnv: true, cols: 100, rows: 30)))
        _ = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        if let until { try client.output(containing: until) }
        if !keep {
            client.close()
            waitUntil("it is detached") { self.session(id)?.attached != true }
        }
        return client
    }

    /// Writes session.json with a tab for each session.
    func save(_ saved: [SavedSession], active: Int = 0) {
        SessionStore.save(SessionState(tabs: saved.map {
            SessionTabState(panes: [SessionPaneState(type: "terminal", cwd: root.path, url: nil, session: $0)],
                            activePaneIndex: 0, customTitle: nil)
        }, activeTabIndex: active), to: sessionFile)
    }

    func savedPanes() -> [SessionPaneState] {
        SessionStore.load(from: sessionFile)?.tabs.flatMap(\.panes) ?? []
    }

    func terminal(_ pane: PaneModel) throws -> TerminalViewController { try XCTUnwrap(pane.terminalViewController) }

    func view(_ pane: PaneModel) throws -> LocalProcessTerminalView {
        try XCTUnwrap(terminal(pane).view.subviews.compactMap { $0 as? LocalProcessTerminalView }.first)
    }

    /// What pane_read returns.
    func text(_ pane: PaneModel) -> String {
        guard let terminal = pane.terminalViewController else { return "" }
        return TerminalText.recentRead(terminal.recentReadSnapshot(since: nil), since: nil, lineLimit: nil).text
    }

    func waitForText(_ wanted: String, in pane: PaneModel, line: UInt = #line) {
        waitUntil("\(wanted) appears", line: line) { self.text(pane).contains(wanted) }
        if !text(pane).contains(wanted) { XCTFail("the pane shows: \(text(pane).suffix(500).debugDescription)", line: line) }
    }

    func waitForReplay(_ pane: PaneModel, line: UInt = #line) {
        waitUntil("the replay ends", line: line) { pane.terminalViewController?.isReplaying == false }
    }

    func read(_ name: String) -> String {
        (try? Data(contentsOf: root.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    // MARK: - Quitting and crashing

    static let echo = "echo run-''ning; i=0; while read l; do echo got=$l; i=$((i+1)); done"

    /// Opens a window with a command pane, beside the first run's login shell.
    func openCommandPane(_ script: String) throws -> (Window, PaneModel) {
        let window = launch()
        window.tabs.createNewTab(workingDirectory: root.path, command: ["/bin/sh", "-c", script])
        window.layOut()
        let pane = try XCTUnwrap(window.tabs.activeTab?.activePane)
        waitUntil("both run") { window.panes.allSatisfy { $0.terminalViewController?.savedSession != nil } }
        return (window, pane)
    }

    func testQuittingAndRelaunchingReopensThePanes() throws {
        try startDaemon()
        var window: Window?
        var pane: PaneModel?
        (window, pane) = try openCommandPane(
            "echo run-''ning; while [ ! -e go ]; do sleep 0.05; done; echo out-while-''away; touch went; while read l; do echo got=$l=; done")
        waitForText("run-ning", in: try XCTUnwrap(pane))
        // An idle shell would end.
        window?.panes[0].terminalViewController?.send(text: "/bin/sleep 1000\n")
        waitUntil("the shell is busy") { (try? self.sessions().first?.foregroundName) == "sleep" }
        let ids = try XCTUnwrap(window).panes.map(\.id)
        let pids = try XCTUnwrap(window).panes.map { $0.terminalViewController?.shellProcessID }
        let names = try XCTUnwrap(window).panes.map { $0.terminalViewController?.savedSession?.id }
        XCTAssertEqual(names, ids.map { $0.uuidString.lowercased() })
        let argv = try XCTUnwrap(session(try XCTUnwrap(names[1]))?.meta?["argv"])
        guard case .array(let words) = argv else { return XCTFail("argv") }
        XCTAssertEqual(words.prefix(2), [.string("/bin/sh"), .string("-c")])
        XCTAssertNil(session(try XCTUnwrap(names[0]))?.meta?["argv"])

        pane = nil
        postQuit()
        drop(&window)
        XCTAssertEqual(try sessions().map(\.attached), [false, false])
        XCTAssertEqual(savedPanes().map { $0.session?.id }, names)
        FileManager.default.createFile(atPath: root.appendingPathComponent("go").path, contents: nil)
        waitUntil("it runs while away") { FileManager.default.fileExists(atPath: self.root.appendingPathComponent("went").path) }

        let again = launch()
        XCTAssertEqual(again.panes.count, 2)
        for pane in again.panes { waitForReplay(pane) }
        XCTAssertEqual(again.panes.map { $0.terminalViewController?.shellProcessID }, pids)
        let reopened = again.panes[1]
        waitForText("out-while-away", in: reopened)
        XCTAssertTrue(text(reopened).contains("run-ning"))
        try terminal(reopened).send(text: "hello\n")
        waitForText("got=hello=", in: reopened)
        XCTAssertEqual(try view(reopened).process.shellPid, 0, "not run in the app")
        XCTAssertTrue(try terminal(reopened).startedWithCommand)
        XCTAssertFalse(try terminal(again.panes[0]).startedWithCommand)

        // And closing still ends it.
        again.tabs.closeTab(index: 1)
        waitUntil("its program ends") { self.isGone(pids[1] ?? 0) }
        waitUntil("only the other is left") { (try? self.sessions().map(\.sessionId)) == [names[0] ?? ""] }
    }

    func testACrashLeavesTheProgramsToReopen() throws {
        try startDaemon()
        let relay = try DaemonRelay(at: root.appendingPathComponent("r.sock").path, to: socketPath)
        defer { relay.stop() }
        relay.release()
        useSocket(relay.path)
        var window: Window?
        (window, _) = try openCommandPane(Self.echo)
        let pids = try XCTUnwrap(window).panes.map { $0.terminalViewController?.shellProcessID }
        waitUntil("they are saved, without the autosave") { self.savedPanes().compactMap { $0.session?.id }.count == 2 }

        relay.cut()
        waitUntil("the daemon notices") { (try? self.sessions().map(\.attached)) == [false, false] }
        drop(&window)
        pause()
        XCTAssertEqual(try sessions().map { pid_t($0.pid) }, pids)

        useSocket(socketPath)
        let again = launch()
        again.panes.forEach { waitForReplay($0) }
        XCTAssertEqual(again.panes.map { $0.terminalViewController?.shellProcessID }, pids)
        try terminal(again.panes[1]).send(text: "back\n")
        waitForText("got=back", in: again.panes[1])
    }

    func testASessionStillStartingAtQuit() throws {
        try startDaemon()
        var kept = ""
        for keep in [true, false] {
            let relay = try DaemonRelay(at: root.appendingPathComponent("r\(keep).sock").path, to: socketPath)
            defer { relay.stop() }
            useSocket(relay.path)
            var config = Config()
            config.sessions?.keepRunningOnQuit = keep
            _ = launch(config: config)
            waitUntil("the session starts") { (try? self.sessions().count) == (keep ? 1 : 2) }
            if keep { kept = try sessions()[0].sessionId }
            postQuit()  // Spawned is being held, so its id was never saved
            relay.release()
            pause()
            // Ending them ends every session, the one kept before too.
            XCTAssertEqual(try sessions().map(\.sessionId), keep ? [kept] : [])
        }
    }

    // MARK: - Closing

    func testClosingAReopenedPaneEndsItsProgram() throws {
        try startDaemon()
        try spawn("a", Self.echo, until: "run-ning")
        try spawn("b", Self.echo, until: "run-ning")
        SessionStore.save(SessionState(tabs: [SessionTabState(panes: ["a", "b"].map {
            SessionPaneState(type: "terminal", cwd: root.path, url: nil, session: SavedSession(id: $0))
        }, activePaneIndex: 0, customTitle: nil)], activeTabIndex: 0), to: sessionFile)
        let window = launch()
        window.panes.forEach { waitForReplay($0) }
        let tab = window.tabs.tabs[0]
        let split = try XCTUnwrap(window.tabs.splitController(forTab: tab.id))
        window.tabs.paneSplitController(split, didClosePane: tab.panes[0], at: 0)
        waitUntil("only the other is left") { (try? self.sessions().map(\.sessionId)) == ["b"] }
    }

    /// After the connection was lost.
    func testClosingAPaneCutOffFromItsSessionEndsIt() throws {
        try startDaemon()
        let relay = try DaemonRelay(at: root.appendingPathComponent("r.sock").path, to: socketPath)
        defer { relay.stop() }
        relay.release()
        try spawn("reopened", Self.echo, until: "run-ning")
        try spawn("taken", Self.echo, until: "run-ning")
        save([SavedSession(id: "reopened"), SavedSession(id: "taken")])
        useSocket(relay.path)
        let window = launch()
        window.panes.forEach { waitForReplay($0) }
        window.tabs.switchToTab(index: 1)
        window.tabs.createNewTab(workingDirectory: root.path, command: ["/bin/sh", "-c", Self.echo])
        let panes = window.panes
        waitUntil("it starts") { panes[2].terminalViewController?.daemonSessionID != nil }
        let started = try XCTUnwrap(panes[2].terminalViewController?.daemonSessionID)
        let pids = panes.map { $0.terminalViewController?.shellProcessID ?? 0 }

        relay.cut()
        waitUntil("the panes end") { panes.allSatisfy { $0.terminalViewController?.isProcessRunning == false } }
        waitUntil("the daemon notices") { (try? self.sessions())?.contains(where: \.attached) == false }
        pause()
        XCTAssertEqual(try sessions().count, 3, "still running")

        let other = try client()
        try other.send(.attach(AttachRequest(sessionId: "taken", cols: 80, rows: 24)))
        waitUntil("another client has one") { self.session("taken")?.attached == true }
        panes[1].shutdown()
        pause()
        XCTAssertEqual(session("taken")?.attached, true)

        panes[2].shutdown()
        waitUntil("the one started here ends") { self.session(started) == nil && self.isGone(pids[2]) }
        window.tabs.closeTab(index: 0)
        waitUntil("the one reopened ends") { self.session("reopened") == nil && self.isGone(pids[0]) }
        XCTAssertEqual(kill(pids[1], 0), 0)
        try other.send(.input(Data("mine\n".utf8)))
        try other.output(containing: "got=mine")
    }

    func testClosingWhileAttachingEndsTheProgram() throws {
        try startDaemon()
        for (index, wait) in [0, 1_000, 4_000, 20_000].enumerated() {
            let id = "s\(index)"
            try spawn(id, Self.echo, until: "run-ning")
            save([SavedSession(id: id)])
            let window = launch()
            usleep(UInt32(wait))
            window.panes[0].shutdown()
            waitUntil("\(id) ends") { (try? self.sessions().isEmpty) == true }
        }
    }

    // MARK: - Sessions that can't be attached to

    func testAMissingSessionStartsAShell() throws {
        try startDaemon()
        save([SavedSession(id: "gone", command: true, agentState: "working", hooks: true)])
        let window = launch()
        let pane = window.panes[0]
        try terminal(pane).send(text: "echo typed-for-the-agent\n")
        waitUntil("a shell starts") { (try? self.terminal(pane).shellProcessID) ?? 0 > 0 }
        XCTAssertFalse(try terminal(pane).startedWithCommand)
        XCTAssertEqual(try sessions().map(\.cwd), [root.path])
        try terminal(pane).send(text: "echo in-''shell\n")
        waitForText("in-shell", in: pane)
        XCTAssertFalse(text(pane).contains("typed-for-the-agent"))
        pause(0.6)
        XCTAssertEqual(pane.agentState, .idle)
        XCTAssertEqual(savedPanes().map { $0.session }, [try terminal(pane).savedSession])
    }

    func testASessionOpenElsewhereIsLeftAlone() throws {
        try startDaemon()
        let other = try spawn("s", Self.echo, until: "run-ning", keep: true)
        let pid = session("s")?.pid
        save([SavedSession(id: "s")])
        let window = launch()
        waitUntil("a shell starts") { (try? self.terminal(window.panes[0]).shellProcessID) ?? 0 > 0 }
        XCTAssertEqual(session("s")?.pid, pid)
        XCTAssertEqual(session("s")?.attached, true)
        try other.send(.input(Data("mine\n".utf8)))
        try other.output(containing: "got=mine")
        XCTAssertNotEqual(try terminal(window.panes[0]).savedSession?.id, "s")
    }

    /// What a client sent, seen by a stand-in for cortlandd.
    final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [DaemonMessage] = []
        private var ended = false
        func add(_ message: DaemonMessage) { lock.withLock { all.append(message) } }
        func end() { lock.withLock { ended = true } }
        var hasEnded: Bool { lock.withLock { ended } }
        var received: [DaemonMessage] { lock.withLock { all } }
        var attached: Bool { lock.withLock { all.contains { if case .attach = $0 { return true } else { return false } } } }
        var killed: Bool { lock.withLock { all.contains { if case .kill = $0 { return true } else { return $0 == .killAll } } } }
    }

    /// Reopens session "s" from a stand-in that answers each frame with `answer`,
    /// nil to close.
    func reopen(answer: @escaping @Sendable (DaemonMessage) -> [DaemonMessage]?) throws -> (PaneModel, Frames) {
        let frames = Frames()
        let listener = try TestListener(root.appendingPathComponent("f\(windows.count).sock").path) { fd in
            let client = DaemonTestClient(fd: fd)
            var off = timeval()
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &off, socklen_t(MemoryLayout<timeval>.size))
            while let message = try? client.next() {
                frames.add(message)
                guard let replies = answer(message) else { break }
                for reply in replies { try? client.send(reply) }
            }
            client.close()
            frames.end()
        }
        addTeardownBlock { listener.stop() }
        useSocket(listener.path)
        save([SavedSession(id: "s", command: true, agentState: "working")])
        return (launch().panes[0], frames)
    }

    nonisolated static let hello = DaemonMessage.helloAck(HelloAck(serverVersion: 2, ok: true))
    nonisolated static let list = DaemonMessage.sessionList(SessionList(sessions: [
        SessionInfo(sessionId: "s", pid: 99_999, attached: false, exited: false, exitCode: -1, replayBytes: 0),
    ]))

    func assertRunsInTheApp(_ pane: PaneModel, _ frames: Frames, line: UInt = #line) throws {
        waitUntil("it runs in the app", line: line) { (try? self.view(pane).process.running) == true }
        waitUntil("the connection closes", line: line) { frames.hasEnded }
        XCTAssertFalse(frames.killed, line: line)
        XCTAssertEqual(try terminal(pane).savedSession, SavedSession(id: "s", command: true, agentState: "working"),
                       "the next launch tries again", line: line)
        XCTAssertFalse(try terminal(pane).startedWithCommand, line: line)
        pane.shutdown()
    }

    func testNoAnswerToAttachKillsNothing() throws {
        let (pane, frames) = try reopen { message in
            switch message {
            case .hello: return [Self.hello]
            case .list: return [Self.list]
            default: return []
            }
        }
        let start = Date()
        try terminal(pane).send(text: "main is not blocked")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        try assertRunsInTheApp(pane, frames)
        XCTAssertTrue(frames.attached)
    }

    func testAnotherVersionKillsNothing() throws {
        let (pane, frames) = try reopen { _ in
            [.helloAck(HelloAck(serverVersion: 9, ok: false, text: "protocol version mismatch"))]
        }
        try assertRunsInTheApp(pane, frames)
    }

    func testAConnectionLostWhileAttachingKillsNothing() throws {
        let (pane, frames) = try reopen { message in
            switch message {
            case .hello: return [Self.hello]
            case .list: return [Self.list]
            default: return nil
            }
        }
        try assertRunsInTheApp(pane, frames)
        XCTAssertTrue(frames.attached)
    }

    func testAConnectionLostOrGarbledDuringTheReplayKillsNothing() throws {
        let attached = DaemonMessage.attached(AttachedReply(ok: true, sessionId: "s", pid: 99_999, cols: 80, rows: 24))
        for garbled in [false, true] {
            let (pane, frames) = try reopen { message in
                switch message {
                case .hello: return [Self.hello]
                case .list: return [Self.list]
                // An Exited frame with no code in it is out of step.
                case .attach: return [attached, .output(Data("part of it".utf8))] + (garbled ? [.unknown(type: 0x0B, payload: Data())] : [])
                default: return nil
                }
            }
            waitForText("part of it", in: pane)
            if !garbled { try terminal(pane).send(text: "x") }  // which the stand-in closes on
            waitForText("[Lost the connection to cortlandd]", in: pane)
            waitUntil("the pane ends") { (try? self.terminal(pane).isProcessRunning) == false }
            waitUntil("the connection closes") { frames.hasEnded }
            XCTAssertFalse(frames.killed, "garbled: \(garbled), received: \(frames.received)")
            XCTAssertFalse(try terminal(pane).isReplaying)
            XCTAssertEqual(try terminal(pane).savedSession?.id, "s")
        }
    }

    // MARK: - The replay

    func testExitedWhileAway() throws {
        try startDaemon()
        for id in ["command", "shell", "working"] {
            try spawn(id, "while [ ! -e go ]; do sleep 0.02; done; echo final-''words; exit 3")
        }
        FileManager.default.createFile(atPath: root.appendingPathComponent("go").path, contents: nil)
        waitUntil("they exit") { (try? self.sessions())?.allSatisfy(\.exited) == true }
        save([SavedSession(id: "command", command: true), SavedSession(id: "shell"), SavedSession(id: "working", agentState: "working")])
        var codes: [Int] = []
        let token = NotificationCenter.default.addObserver(forName: .terminalProcessDidExit, object: nil, queue: nil) { note in
            let code = note.userInfo?["exitCode"] as? Int
            MainActor.assumeIsolated { codes.append(code ?? -99) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let alerts = Alerts()
        let window = launch()
        waitUntil("they end") { codes.count == 3 }
        XCTAssertEqual(codes, [3, 3, 3])
        pause()
        XCTAssertEqual(window.tabs.tabs.count, 3, "the panes stay open")
        for pane in window.panes {
            XCTAssertTrue(text(pane).contains("final-words"))
            XCTAssertFalse(try terminal(pane).isProcessRunning)
            XCTAssertNil(try terminal(pane).savedSession)
        }
        XCTAssertEqual(window.panes.map(\.agentState), [.done, .idle, .done])
        XCTAssertEqual(alerts.count, 0)
    }

    func testAReplayLongerThanTheRing() throws {
        try startDaemon(["--replay-bytes", "20000"])
        try spawn("s", "i=0; while [ $i -lt 3000 ]; do echo \"line é $i ===============\"; i=$((i+1)); done; echo all-''out; \(Self.echo)",
                  until: "run-ning")
        XCTAssertEqual(session("s")?.replayBytes, 20_000)
        save([SavedSession(id: "s")])
        let pane = launch().panes[0]
        waitForText("all-out", in: pane)
        waitForReplay(pane)
        XCTAssertTrue(text(pane).contains("line é 2999 ==============="))
        XCTAssertFalse(text(pane).contains("line é 0 "))
        XCTAssertFalse(text(pane).contains("\u{FFFD}"))
        try terminal(pane).send(text: "ok\n")
        waitForText("got=ok", in: pane)
    }

    func testTheReplayKeepsItsSizeAndTheProgramNeverSeesAnother() throws {
        try startDaemon()
        func script(_ name: String) -> String {
            "draw() { stty size >> \(name); printf '\\033[2J\\033[H'; echo \"drawn-at $(stty size)=\"; }; trap draw WINCH; "
                + "i=0; while [ $i -lt 200 ]; do printf 'row %03d %090d\\r\\n' $i 0; i=$((i+1)); done; "
                + "printf '\\033[?1049h'; stty size >> \(name); echo re-''ady; while :; do sleep 0.05; done"
        }
        try spawn("shown", script("shown"), until: "re-ady")
        try spawn("hidden", script("hidden"), until: "re-ady")
        save([SavedSession(id: "shown"), SavedSession(id: "hidden")])

        let window = launch(laidOut: false)
        let (shown, hidden) = (window.panes[0], window.panes[1])
        window.layOut()  // before any answer
        window.panes.forEach { waitForReplay($0) }
        let size = try view(shown).getTerminal()
        XCTAssertGreaterThan(size.cols, 100)
        waitUntil("it redraws at the pane's size") { self.text(shown).contains("drawn-at \(size.rows) \(size.cols)=") }

        let unseen = try view(hidden).getTerminal()
        XCTAssertEqual([unseen.cols, unseen.rows], [100, 30])
        waitUntil("it redraws at its own size") { self.text(hidden).contains("drawn-at 30 100=") }
        // Layout passes over a pane with no room yet change nothing.
        try view(hidden).setFrameSize(.zero)
        try terminal(hidden).view.setFrameSize(.zero)
        try terminal(hidden).view.layoutSubtreeIfNeeded()
        XCTAssertEqual([unseen.cols, unseen.rows], [100, 30])
        pause()
        XCTAssertEqual(Set(read("hidden").split(separator: "\n")), ["30 100"])

        window.tabs.switchToTab(index: 1)
        window.layOut()
        waitUntil("it takes the pane's size") { unseen.cols == size.cols && unseen.rows == size.rows }
        waitUntil("it redraws") { self.text(hidden).contains("drawn-at \(size.rows) \(size.cols)=") }
        let real = "\(size.rows) \(size.cols)"
        for name in ["shown", "hidden"] {
            XCTAssertEqual(Set(read(name).split(separator: "\n").map(String.init)), ["30 100", real])
        }
        // The scrollback is whole, under the full-screen program.
        for pane in window.panes {
            let terminal = try view(pane).getTerminal()
            XCTAssertTrue(terminal.isCurrentBufferAlternate)
            try view(pane).feed(text: "\u{1B}[?1049l")
            let all = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
            for row in [0, 100, 199] { XCTAssertTrue(all.contains(String(format: "row %03d %090d\n", row, 0))) }
        }
    }

    // MARK: - No side effects

    /// What output could set off.
    @MainActor final class Alerts {
        var states = 0
        var commands = 0
        var count: Int { states + commands }
        // Removed in the nonisolated deinit.
        nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

        init() {
            tokens.append(NotificationCenter.default.addObserver(forName: .paneAgentStateChanged, object: nil, queue: nil) { [weak self] note in
                guard note.userInfo?["recovered"] == nil else { return }
                MainActor.assumeIsolated { self?.states += 1 }
            })
            tokens.append(NotificationCenter.default.addObserver(forName: .paneCommandStatusChanged, object: nil, queue: nil) { [weak self] note in
                guard note.userInfo?["status"] != nil else { return }
                MainActor.assumeIsolated { self?.commands += 1 }
            })
        }

        deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
    }

    static let filler = String(repeating: "filler filler filler filler filler filler filler filler\r\n", count: 30_000)

    func payload() -> String {
        let copied = Data("stolen".utf8).base64EncodedString()
        return "\u{1B}[6n\u{1B}[c\u{1B}]10;?\u{1B}\\"                 // queries
            + "\u{07}\u{1B}]52;c;\(copied)\u{07}"                       // bell, clipboard
            + "\u{1B}]7;file://host\(root.path)/sub\u{07}"
            + "\u{1B}]133;A\u{07}$ \u{1B}]133;C;bHM=\u{07}\r\n"        // a command
            + "http://localhost:4321/\r\nneedle-text\r\n"
            + "\u{1B}]133;D;1\u{07}"
            + "\u{1B}]666;vte.ext.cortland.agent=busy\u{1B}\\"
    }

    func serverBanners(_ pane: PaneModel) throws -> Int {
        func buttons(_ view: NSView) -> [NSButton] { view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? buttons($0) } }
        return try buttons(terminal(pane).view).filter { $0.title.hasPrefix("Open ") }.count
    }

    /// Programs that print the payload, and record what reaches their input.
    func payloadScript(_ input: String, waitFor go: String? = nil) -> String {
        "stty raw -echo; cat < /dev/tty > \(input) & "
            + (go.map { "while [ ! -e \($0) ]; do sleep 0.02; done; " } ?? "")
            + "cat payload; echo pay-''load-end; while :; do sleep 1; done"
    }

    func countBells(_ pane: PaneModel, _ count: @escaping () -> Void) throws {
        try XCTUnwrap(view(pane).terminalDelegate as? TerminalLinkDelegateProxy).onBell = count
    }

    func testTheReplayHasNoSideEffects() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data((payload() + Self.filler + payload()).utf8).write(to: root.appendingPathComponent("payload"))
        try startDaemon()
        let first = try spawn("s", payloadScript("in"), until: "pay-load-end", keep: true)
        first.close()
        waitUntil("it is detached") { self.session("s")?.attached == false }
        save([SavedSession(id: "s")])

        clipboard.clearContents()
        clipboard.setString("mine", forType: .string)
        let alerts = Alerts()
        var bells = 0, matched = 0
        let pane = launch().panes[0]
        try countBells(pane) { bells += 1 }
        XCTAssertNotNil(try terminal(pane).registerOutputMatcher("needle-text") { matched += 1 })
        try terminal(pane).sendOnShellReady("startup")
        try terminal(pane).send(text: "early;")
        waitUntil("the replay begins") { self.text(pane).contains("filler") }
        XCTAssertTrue(try terminal(pane).isReplaying)
        XCTAssertNotNil(try terminal(pane).registerOutputMatcher("needle-text") { matched += 1 }, "what is there doesn't count yet")
        try terminal(pane).send(text: "during;")
        waitForReplay(pane)
        waitUntil("the keys arrive") { self.read("in").contains("startup") }
        pause(1.2)

        XCTAssertEqual(read("in"), "early;during;startup\n", "the keys, and no replies")
        XCTAssertEqual(bells, 0)
        XCTAssertEqual(matched, 0)
        XCTAssertEqual(clipboard.string(forType: .string), "mine")
        XCTAssertEqual(alerts.count, 0)
        XCTAssertFalse(pane.failedCommandAttention)
        // Step 2a: cortlandd tracks OSC 666 live and restores .working on reattach
        // (with alerts.count == 0 above, so replay still has no alert side effects).
        XCTAssertEqual(pane.agentState, .working)
        XCTAssertNil(try terminal(pane).turnSnapshotRequestedAt)
        XCTAssertEqual(try serverBanners(pane), 0)

        // What it does restore.
        XCTAssertTrue(text(pane).contains("needle-text"))
        XCTAssertEqual(try terminal(pane).getCurrentWorkingDirectory(), root.path + "/sub")
        waitUntil("the pane's title follows") { pane.title == "sub" }
    }

    func testTheSameOutputLiveHasTheSideEffects() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data(payload().utf8).write(to: root.appendingPathComponent("payload"))
        try startDaemon()
        try spawn("s", payloadScript("in", waitFor: "go"))
        save([SavedSession(id: "s")])
        let alerts = Alerts()
        var bells = 0, matched = 0
        let pane = launch().panes[0]
        try countBells(pane) { bells += 1 }
        waitForReplay(pane)
        pause(1)
        XCTAssertNotNil(try terminal(pane).registerOutputMatcher("needle-text") { matched += 1 })
        FileManager.default.createFile(atPath: root.appendingPathComponent("go").path, contents: nil)
        waitUntil("the agent works") { pane.agentState == .working }
        waitUntil("the replies arrive") { self.read("in").contains("rgb:") }
        XCTAssertTrue(read("in").contains("R"), "the cursor's position")
        XCTAssertEqual(bells, 1)
        XCTAssertEqual(matched, 1)
        XCTAssertEqual(clipboard.string(forType: .string), "stolen")
        XCTAssertEqual(alerts.commands, 1)
        XCTAssertGreaterThan(alerts.states, 0)
        XCTAssertNotNil(try terminal(pane).turnSnapshotRequestedAt)
        XCTAssertEqual(try serverBanners(pane), 1)
    }

    /// The replay carries the program's cursor sequences like the rest of its output.
    func testTheCursorAProgramSetIsRestored() throws {
        try startDaemon()
        try spawn("own", "printf '\\033[4 qrea''dy'; exec sleep 1000", until: "ready")
        try spawn("reset", "printf '\\033[4 q\\033[0 qrea''dy'; exec sleep 1000", until: "ready")
        try spawn("none", "printf 'rea''dy'; exec sleep 1000", until: "ready")
        save([SavedSession(id: "own"), SavedSession(id: "reset"), SavedSession(id: "none")])
        var config = Self.restoringConfig
        config.cursor.shape = "ibeam"
        let panes = launch(config: config).panes
        for pane in panes {
            waitForText("ready", in: pane)
            waitForReplay(pane)
        }
        XCTAssertEqual(try panes.map { try view($0).getTerminal().options.cursorStyle }, [.steadyUnderline, .blinkBar, .blinkBar])

        config.cursor.blink = false
        try panes.forEach { try terminal($0).applyConfig(config) }
        XCTAssertEqual(try panes.map { try view($0).getTerminal().options.cursorStyle }, [.steadyUnderline, .steadyBar, .steadyBar])
    }

    func testPromptMarksAreRestored() throws {
        try startDaemon()
        try spawn("s", "for p in 1 2 3; do printf '\\033]133;A\\007'; echo prompt-$p; seq 1 100; done; printf '\\033]133;A\\007'; \(Self.echo)",
                  until: "run-ning")
        save([SavedSession(id: "s")])
        let window = launch(laidOut: false)
        let pane = window.panes[0]
        waitForReplay(pane)
        let terminal = try view(pane).getTerminal()
        for prompt in [3, 2, 1] {
            try self.terminal(pane).scrollToPreviousPrompt()
            XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "prompt-\(prompt)")
        }
    }

    // MARK: - Agent state

    func testAgentState() throws {
        try startDaemon()
        let ask = "Do you want to proceed?", busy = "Thinking… (esc to interrupt)"
        typealias Case = (name: String, screen: String, saved: String?, command: Bool, expected: AgentState)
        let cases: [Case] = [
            ("asks", ask, "working", true, .ready),
            ("works", busy, "working", true, .working),
            ("works now", busy, nil, true, .working),
            ("finished", "bye", "working", true, .done),
            ("idle", "bye", nil, true, .idle),
            ("answered", "bye", "ready", true, .idle),
            ("only a shell", ask, nil, false, .idle),
            ("the agent left", ask, "working", false, .done),
        ]
        for test in cases {
            try spawn(test.name, "i=0; while [ $i -lt 30 ]; do echo; i=$((i+1)); done; echo '\(test.screen)'; while :; do read x; done",
                      until: test.screen)
        }
        save(cases.map { SavedSession(id: $0.name, command: $0.command ? true : nil, agentState: $0.saved, hooks: true) })
        let alerts = Alerts()
        let window = launch()
        window.panes.forEach { waitForReplay($0) }
        XCTAssertEqual(window.panes.compactMap { $0.terminalViewController?.savedSession?.agentState },
                       cases.compactMap(\.saved), "kept until the state is known")
        pause(4)
        for (test, pane) in zip(cases, window.panes) {
            XCTAssertEqual(pane.agentState, test.expected, test.name)
            XCTAssertEqual(try terminal(pane).startedWithCommand, test.command, test.name)
            XCTAssertNil(try terminal(pane).turnSnapshotRequestedAt, test.name)
            XCTAssertEqual(try terminal(pane).savedSession?.agentState, test.expected == .idle ? nil : test.expected.rawValue, test.name)
        }
        XCTAssertEqual(alerts.count, 0)

        // Later reports override it, as usual.
        try terminal(window.panes[1]).applyAgentStatusReport(token: "done")
        waitUntil("it is done") { window.panes[1].agentState == .done }
        try terminal(window.panes[4]).applyAgentStatusReport(token: "busy")
        waitUntil("it works") { window.panes[4].agentState == .working }
        XCTAssertNotNil(try terminal(window.panes[4]).turnSnapshotRequestedAt)
        XCTAssertEqual(alerts.states, 2)
    }

    func testAHookReportDuringTheReplayWins() throws {
        try startDaemon()
        try spawn("s", "echo 'Thinking… (esc to interrupt)'; echo rea-''dy; while :; do read x; done", until: "rea-dy")
        save([SavedSession(id: "s", command: true, agentState: "working", hooks: true)])
        let pane = launch().panes[0]
        try terminal(pane).applyAgentStatusReport(token: "busy")
        XCTAssertNil(try terminal(pane).turnSnapshotRequestedAt, "the turn was under way")
        XCTAssertEqual(pane.agentState, .working)
        try terminal(pane).applyAgentStatusReport(token: "ready")
        waitUntil("it needs you") { pane.agentState == .ready }
        waitForReplay(pane)
        pause(1)
        XCTAssertEqual(pane.agentState, .ready)
        XCTAssertNil(try terminal(pane).turnSnapshotRequestedAt)
    }

    /// An agent that starts a turn with nothing attached, once cortlandd has
    /// its snapshot of `root`.
    private func spawnMidTurn() throws -> String {
        let id = UUID().uuidString.lowercased()
        let git = { (args: [String]) in
            try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", self.root.path] + args)
        }
        XCTAssertTrue(try git(["init", "-q"]).succeeded)
        try spawn(id, "echo rea-''dy; while [ ! -e go ]; do sleep 0.05; done; "
            + "printf '\\033]666;vte.ext.cortland.agent=busy\\007'; while :; do read x; done", until: "rea-dy")
        try Data().write(to: root.appendingPathComponent("go"))
        waitUntil("the turn's snapshot") {
            (try? git(["for-each-ref", TurnSnapshots.daemonRefPrefix]).stdout.isEmpty) == false
        }
        pause()
        save([SavedSession(id: id, command: true)])
        return id
    }

    /// The risky change alarm scans it from its start, not from here.
    func testATurnUnderWayIsTakenUpFromItsStart() throws {
        try startDaemon()
        _ = try spawnMidTurn()
        let pane = launch().panes[0]
        waitUntil("it works") { pane.agentState == .working }
        XCTAssertNil(try terminal(pane).turnSnapshotRequestedAt)
        let baseline = try XCTUnwrap(RiskBaselines.shared.takeUp(paneID: pane.id))
        try Data("x\n".utf8).write(to: root.appendingPathComponent("Jenkinsfile"))
        let scan = RiskBaselines.shared.scanTurn(root: root.path, from: baseline)
        XCTAssertEqual(scan?.findings.map(\.message), ["CI file added: Jenkinsfile"])
        // The next turn is this window's own.
        RiskBaselines.shared.goOn(paneID: pane.id, from: baseline)
        waitForReplay(pane)
        try terminal(pane).applyAgentStatusReport(token: "done")
        waitUntil("it is done") { pane.agentState == .done }
        try terminal(pane).applyAgentStatusReport(token: "busy")
        waitUntil("it works again") { pane.agentState == .working }
        XCTAssertNil(RiskBaselines.shared.takeUp(paneID: pane.id))
    }

    /// cortlandd's word on the state comes on another connection: heard before
    /// the answer to the attach, it's applied after it, if it's newer.
    func testAStateHeardWhileAttachingIsAppliedAfterIt() throws {
        try startDaemon()
        let id = try spawnMidTurn()
        for (changedAtMs, expected) in [(1, AgentState.working), (Int64.max, .done)] {
            var window: Window? = launch()
            let pane = try XCTUnwrap(window?.panes[0])
            let terminal = try terminal(pane)
            var ended: [AgentState?] = []
            let observer = NotificationCenter.default.addObserver(forName: .paneAgentStateChanged, object: pane, queue: nil) {
                if $0.userInfo?["agentState"] as? AgentState == .done { ended.append($0.userInfo?["previousAgentState"] as? AgentState) }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            terminal.takeDaemonState(.done, changedAtMs: changedAtMs) { terminal.applyAgentStatusReport(token: "done") }
            XCTAssertEqual(pane.agentState, .idle)
            waitForReplay(pane)
            pause()
            XCTAssertEqual(pane.agentState, expected)
            XCTAssertEqual(ended, expected == .done ? [.working] : [], "a turn ended here")
            // Attached, it's applied at once.
            var applied = false
            terminal.takeDaemonState(.done, changedAtMs: 1) { applied = true }
            XCTAssertTrue(applied)
            terminal.detachProcess()
            waitUntil("it is detached") { self.session(id)?.attached == false }
            windows.removeAll()
            window = nil
        }
    }

    // MARK: - session.json

    func testOldAndNewSessionFiles() throws {
        let old = #"{"tabs":[{"panes":[{"type":"terminal","cwd":"/tmp","id":"x"}],"activePaneIndex":0}],"activeTabIndex":0}"#
        try Data(old.utf8).write(to: sessionFile)
        let loaded = try XCTUnwrap(SessionStore.load(from: sessionFile))
        XCTAssertNil(loaded.tabs[0].panes[0].session)

        // As the released app reads it.
        struct OldPane: Codable { let type: String; let cwd: String?; let url: String?; var id: String?; var name: String? }
        struct OldTab: Codable { let panes: [OldPane]; let activePaneIndex: Int; let customTitle: String? }
        struct OldState: Codable { let tabs: [OldTab]; let activeTabIndex: Int }
        let session = SavedSession(id: "s", command: true, agentState: "working", hooks: true)
        save([session])
        let state = try JSONDecoder().decode(OldState.self, from: Data(contentsOf: sessionFile))
        XCTAssertEqual(state.tabs[0].panes[0].cwd, root.path)
        XCTAssertEqual(savedPanes()[0].session, session)
    }

    func testSwitchedOffNothingChanges() throws {
        DaemonPty.launcher = nil
        save([SavedSession(id: "s", command: true, agentState: "working")])
        let window = launch()
        let pane = window.panes[0]
        XCTAssertTrue(try view(pane).process.running, "started at once, in the app")
        XCTAssertFalse(try terminal(pane).isReplaying)
        XCTAssertFalse(try terminal(pane).startedWithCommand)
        window.tabs.saveSession()
        XCTAssertFalse(read("session.json").contains("session\""))
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
        try view(pane).setFrameSize(.zero)
        XCTAssertEqual(try view(pane).getTerminal().rows, 1, "as ever")
    }
}
