import AppKit
import CortlandDaemonProtocol
import TOMLKit
import XCTest
@testable import Cortland

@MainActor
final class SessionsConfigTests: XCTestCase {
    func testKeepRunningOnQuit() throws {
        func load(_ text: String) throws -> Config { try TOMLDecoder().decode(Config.self, from: TOMLTable(string: text)) }
        XCTAssertEqual(Config().sessions?.keepRunningOnQuit, true)

        let path = FileManager.default.temporaryDirectory.appendingPathComponent("cortland-\(UUID().uuidString).toml").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        var config = Config()
        config.sessions?.keepRunningOnQuit = false
        config.save(to: path)
        XCTAssertEqual(Config.load(from: path).sessions?.keepRunningOnQuit, false)
        let saved = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(saved.contains("keep_running_on_quit = false"))

        // A section without the key, and a file from before the section.
        XCTAssertEqual(try load(saved.replacingOccurrences(of: "keep_running_on_quit = false", with: ""))
            .sessions?.keepRunningOnQuit, true)
        var old = Config()
        old.sessions = nil
        try FileManager.default.removeItem(atPath: path)
        old.save(to: path)
        XCTAssertFalse(try String(contentsOfFile: path, encoding: .utf8).contains("[sessions]"))
        let loaded = Config.load(from: path)
        XCTAssertFalse(loaded.loadDidFail)
        XCTAssertNil(loaded.sessions)

        // The file written on first launch.
        try FileManager.default.removeItem(atPath: path)
        _ = Config.load(from: path)
        XCTAssertEqual(Config.load(from: path).sessions?.keepRunningOnQuit, true)
        XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).contains("keep_running_on_quit = true"))
    }
}

/// What quitting does with sessions, reopening the ones no pane has, and ending
/// them all.
extension DaemonReattachTests {
    private func config(restore: Bool = true, keep: Bool = true) -> Config {
        var config = Config()
        config.behavior.restoreSession = restore
        config.sessions?.keepRunningOnQuit = keep
        return config
    }

    /// A detached session running a shell at its prompt.
    private func spawnShell(_ id: String, meta: [String: JSONValue]? = nil, cwd: String? = nil) throws {
        let client = try client()
        try client.send(.spawn(SpawnRequest(sessionId: id, program: "/bin/sh", cwd: cwd ?? root.path,
                                            env: ["PATH=/usr/bin:/bin", "PS1=ready> ", "HISTFILE="], replaceEnv: true,
                                            cols: 100, rows: 30, meta: meta)))
        _ = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        // /bin/sh execs another shell as it starts, and counts as busy while it does.
        try client.output(containing: "ready> ")
        client.close()
        waitUntil("it is at its prompt, detached") {
            self.session(id).map { !$0.attached && $0.busy == false } == true
        }
    }

    /// A window whose first tab runs in the app.
    private func launchInTheApp() -> Window {
        let launcher = DaemonPty.launcher
        DaemonPty.launcher = nil
        let window = launch(config: config(restore: false))
        DaemonPty.launcher = launcher
        return window
    }

    private func sessionID(_ pane: PaneModel) -> String? { pane.terminalViewController?.daemonSessionID }

    // MARK: - Quitting

    /// A busy shell, an idle one and a command: their session ids and pids.
    private func openThreeAndQuit(restore: Bool) throws -> ([String], [pid_t]) {
        var window: Window? = launch(config: config(restore: restore))
        window?.tabs.createNewTab(workingDirectory: root.path)
        window?.tabs.createNewTab(workingDirectory: root.path, command: ["/bin/sh", "-c", Self.echo])
        window?.layOut()
        waitUntil("all run") { window?.panes.compactMap(self.sessionID).count == 3 }
        let ids = window?.panes.compactMap(sessionID) ?? []
        let pids = ids.map { pid_t(session($0)?.pid ?? 0) }
        waitUntil("the shells are idle") { ids.prefix(2).allSatisfy { self.session($0)?.busy == false } }
        window?.panes[0].terminalViewController?.send(text: "/bin/sleep 1000\n")
        waitUntil("one is busy") { self.session(ids[0])?.foregroundName == "sleep" }
        let start = Date()
        postQuit()
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
        drop(&window)
        return (ids, pids)
    }

    func testQuittingKeepsWhatIsBusyAndEndsIdleShells() throws {
        for restore in [true, false] {
            try startDaemon()
            let (ids, pids) = try openThreeAndQuit(restore: restore)
            XCTAssertEqual(try sessions().map(\.sessionId), [ids[0], ids[2]], "restore \(restore)")
            XCTAssertEqual(try sessions().map(\.attached), [false, false])
            waitUntil("the idle shell ends") { self.isGone(pids[1]) }

            let again = launch(config: config(restore: restore))
            waitUntil("three tabs") { again.tabs.tabs.count == 3 }
            waitUntil("all run") { again.panes.compactMap(self.sessionID).count == 3 }
            let now = again.panes.map { $0.terminalViewController?.shellProcessID ?? 0 }
            if restore {
                XCTAssertEqual([now[0], now[2]], [pids[0], pids[2]])
                XCTAssertNotEqual(now[1], pids[1])
                XCTAssertFalse(try view(again.panes[1]).process.running, "in cortlandd")
                let fresh = try XCTUnwrap(sessionID(again.panes[1]))
                XCTAssertEqual(session(fresh)?.cwd, root.path)
            } else {
                XCTAssertEqual(now.suffix(2), [pids[0], pids[2]])
            }
            again.panes.forEach { $0.shutdown() }
            waitUntilNoSessions()
            daemon?.terminate()
            daemon?.waitUntilExit()
            try? FileManager.default.removeItem(at: sessionFile)
        }
    }

    func testChoosingToEndThemEndsThemAll() throws {
        try startDaemon()
        try spawn("busy", Self.echo, until: "run-ning")
        try spawnShell("idle")
        // A headless worker, and a session another client holds: no pane here has either.
        try spawnShell("headless", meta: ["headless": .bool(true)])
        let other = try spawn("other", Self.echo, until: "run-ning", keep: true)
        save([SavedSession(id: "busy", command: true), SavedSession(id: "idle")])
        let window = launch(config: config(restore: true))
        window.panes.forEach { waitForReplay($0) }
        XCTAssertEqual(CloseConfirmation.RunningOn(panes: window.panes, config: config())?.sessionCount, 1)
        let headless = [HeadlessWorker(paneID: UUID(), sessionID: "headless")]
        XCTAssertEqual(CloseConfirmation.RunningOn(panes: window.panes, headless: headless, config: config()),
                       .init(busyPaneCount: 0, inAppPaneCount: 0, sessionCount: 2, headlessCount: 1, idleCount: 1))
        window.tabs.keepsSessionsOnQuit = false
        let start = Date()
        postQuit()
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
        waitUntilNoSessions()
        other.close()
    }

    func testHeadlessWorkersAloneAskToKeepOrEnd() {
        let headless = [HeadlessWorker(paneID: UUID(), sessionID: "h", state: .working)]
        let window = launchInTheApp()
        XCTAssertNil(CloseConfirmation.RunningOn(panes: window.panes))
        XCTAssertEqual(CloseConfirmation.RunningOn(panes: window.panes, headless: headless),
                       .init(busyPaneCount: 1, inAppPaneCount: 1, sessionCount: 1, headlessCount: 1, workingCount: 1))
    }

    func testChoosingToKeepThemOverridesTheSetting() throws {
        try startDaemon()
        try spawn("busy", Self.echo, until: "run-ning")
        save([SavedSession(id: "busy", command: true)])
        let window = launch(config: config(restore: true, keep: false))
        window.panes.forEach { waitForReplay($0) }
        XCTAssertNil(CloseConfirmation.RunningOn(panes: window.panes, config: config(keep: false)))
        XCTAssertEqual(CloseConfirmation.RunningOn(panes: window.panes)?.sessionCount, 1)
        window.tabs.keepsSessionsOnQuit = true
        postQuit()
        pause()
        XCTAssertEqual(try sessions().map(\.sessionId), ["busy"])
        // The next launch, with the setting still off, reopens it.
        let again = launch(config: config(restore: true, keep: false))
        again.panes.forEach { waitForReplay($0) }
        XCTAssertEqual(again.panes.compactMap(sessionID), ["busy"])
    }

    func testNotKeepingThemEndsThemAll() throws {
        try startDaemon()
        for restore in [true, false] {
            try spawn("busy", Self.echo, until: "run-ning")
            try spawnShell("idle")
            let other = try spawn("other", Self.echo, until: "run-ning", keep: true)
            save([SavedSession(id: "busy"), SavedSession(id: "idle")])
            let window = launch(config: config(restore: true, keep: false))
            window.panes.forEach { waitForReplay($0) }
            window.host.tabConfig.behavior.restoreSession = restore
            postQuit()
            // Every session in cortlandd ends, even one no pane here has.
            waitUntilNoSessions()
            other.close()
        }
    }

    func testNotKeepingThemEndsOneWhoseConnectionWasLost() throws {
        try startDaemon()
        try spawn("s", Self.echo, until: "run-ning")
        let relay = try DaemonRelay(at: root.appendingPathComponent("r.sock").path, to: socketPath)
        defer { relay.stop() }
        relay.release()
        useSocket(relay.path)
        save([SavedSession(id: "s")])
        let window = launch(config: config(keep: false))
        waitForReplay(window.panes[0])
        relay.cut()
        waitUntil("the pane ends") { window.panes[0].terminalViewController?.isProcessRunning == false }
        waitUntil("the daemon notices") { self.session("s")?.attached == false }
        useSocket(socketPath)
        postQuit()
        waitUntilNoSessions()
    }

    func testWithoutKnowingWhatIsBusyQuittingKeepsAll() throws {
        try startDaemon()
        func info(_ busy: Bool?) -> SessionInfo {
            SessionInfo(sessionId: "s", pid: 1, attached: true, exited: false, exitCode: -1, replayBytes: 0, busy: busy)
        }
        let answers: [(String, [DaemonMessage])] = [
            ("none", []), ("not listed", [.sessionList(SessionList(sessions: []))]),
            ("no busy field", [.sessionList(SessionList(sessions: [info(nil)]))]),
        ]
        for (index, (what, answer)) in answers.enumerated() {
            useSocket(socketPath)
            try spawnShell("s")
            save([SavedSession(id: "s")])
            let window = launch()
            waitForReplay(window.panes[0])
            let listener = try TestListener(root.appendingPathComponent("q\(index).sock").path) { fd in
                let client = DaemonTestClient(fd: fd)
                while let message = try? client.next() {
                    if case .hello = message { try? client.send(Self.hello) } else { answer.forEach { try? client.send($0) } }
                }
            }
            defer { listener.stop() }
            useSocket(listener.path)
            let start = Date()
            postQuit()
            XCTAssertLessThan(Date().timeIntervalSince(start), 2.5, what)
            pause(0.2)
            XCTAssertEqual(session("s")?.exited, false, what)
            XCTAssertEqual(session("s")?.attached, false, what)
            let client = try client()
            try client.send(.kill(sessionId: "s"))
            waitUntilNoSessions()
        }
    }

    func testThePromptKnowsWhatRunsOn() throws {
        try startDaemon()
        let window = launchInTheApp()
        let local = window.panes[0]
        XCTAssertNil(CloseConfirmation.RunningOn(panes: window.panes, config: config()))
        window.tabs.createNewTab(workingDirectory: root.path, command: ["/bin/sh", "-c", Self.echo])
        let command = try XCTUnwrap(window.tabs.activeTab?.activePane)
        window.tabs.createNewTab(workingDirectory: root.path)
        let idle = try XCTUnwrap(window.tabs.activeTab?.activePane)
        waitUntil("they run") { self.sessionID(command) != nil && self.sessionID(idle) != nil }
        waitUntil("the shell is idle") { self.session(self.sessionID(idle) ?? "")?.busy == false }
        func runningOn(keep: Bool = true) -> CloseConfirmation.RunningOn? { .init(panes: window.panes, config: config(keep: keep)) }

        XCTAssertEqual(runningOn(), .init(busyPaneCount: 0, inAppPaneCount: 1, sessionCount: 1))
        local.agentState = .working
        XCTAssertEqual(runningOn(), .init(busyPaneCount: 0, inAppPaneCount: 1, sessionCount: 1))
        command.agentState = .ready
        XCTAssertEqual(runningOn(), .init(busyPaneCount: 1, inAppPaneCount: 1, sessionCount: 1, needsYouCount: 1))
        idle.agentState = .ready  // left over from what ran there
        XCTAssertEqual(runningOn(), .init(busyPaneCount: 1, inAppPaneCount: 1, sessionCount: 1, needsYouCount: 1))
        XCTAssertNil(runningOn(keep: false))
    }

    // MARK: - Reopening lost sessions

    func testLostSessionsReopen() throws {
        try startDaemon()
        for restore in [true, false] {
            let place = root.appendingPathComponent("place \(restore)")
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let paneID = UUID()
            try spawnShell("claimed")
            try spawnShell("lost-shell-\(restore)", meta: ["paneId": .string(paneID.uuidString.lowercased()), "name": .string("builder\(restore)")],
                           cwd: place.path)
            let plainID = UUID()
            let client = try client()
            try client.send(.spawn(SpawnRequest(sessionId: plainID.uuidString.lowercased(), program: "/bin/sh", args: ["-c", Self.echo],
                                                cwd: root.path, cols: 100, rows: 30, meta: ["argv": .array([.string("agent")])])))
            try client.output(containing: "run-ning")
            client.close()
            waitUntil("it is detached") { self.session(plainID.uuidString.lowercased())?.attached == false }
            let elsewhere = try spawn("elsewhere", Self.echo, until: "run-ning", keep: true)
            let before = try sessions()
            // session.json knows more of one, even with restore_session off.
            let more = SavedSession(id: plainID.uuidString.lowercased(), command: true, agentState: "working")
            save(restore ? [SavedSession(id: "claimed")] : [SavedSession(id: "claimed"), more])

            let window = launch(config: config(restore: restore))
            let first = try XCTUnwrap(window.tabs.activeTab)
            let expected = (restore ? [] : ["claimed"]) + ["lost-shell-\(restore)", plainID.uuidString.lowercased()]
            waitUntil("the tabs open") { window.tabs.tabs.count == 1 + expected.count }
            waitUntil("they attach") { window.panes.dropFirst().compactMap(self.sessionID) == expected }
            window.panes.forEach { waitForReplay($0) }
            pause()
            XCTAssertEqual(window.tabs.tabs.count, 1 + expected.count, "each once")
            XCTAssertTrue(window.tabs.activeTab === first)
            XCTAssertEqual(window.tabs.activeTabIndex, 0)
            for session in before { XCTAssertEqual(self.session(session.sessionId)?.pid, session.pid, "none was ended") }
            XCTAssertEqual(restore, sessionID(window.panes[0]) == "claimed")

            let shell = window.panes[window.panes.count - 2], command = window.panes[window.panes.count - 1]
            XCTAssertEqual(shell.id, paneID)
            XCTAssertEqual(shell.name, "builder\(restore)")
            XCTAssertEqual(shell.resolvedWorkingDirectory(), place.path)
            XCTAssertFalse(try terminal(shell).startedWithCommand)
            XCTAssertEqual(command.id, plainID)
            XCTAssertTrue(try terminal(command).startedWithCommand)
            if !restore { waitUntil("its agent's state") { command.agentState == .done } }
            XCTAssertTrue(savedPanes().contains { $0.session?.id == "lost-shell-\(restore)" })
            try terminal(command).send(text: "hi\n")
            waitForText("got=hi", in: command)

            try elsewhere.send(.input(Data("mine\n".utf8)))
            try elsewhere.output(containing: "got=mine")
            try elsewhere.send(.killAll)
            waitUntilNoSessions()
        }
    }

    func testASpawnedSessionCarriesWhatReopeningItNeeds() throws {
        try startDaemon()
        let pane = PaneModel()
        pane.name = "builder"
        pane.createTerminalViewController(config: Config(), initialDirectory: root.path, command: ["/bin/cat"])
        defer { pane.shutdown() }
        waitUntil("it runs") { self.sessionID(pane) != nil }
        let info = try XCTUnwrap(sessions().first)
        XCTAssertEqual(info.meta, ["paneId": .string(pane.id.uuidString.lowercased()), "name": .string("builder"),
                                   "argv": .array([.string("/bin/cat")])])
    }

    func testALostSessionWhosePaneIDIsTakenGetsAnother() throws {
        try startDaemon()
        let other = PaneModel()
        try spawnShell("s", meta: ["paneId": .string(other.id.uuidString)])
        let window = launchInTheApp()
        window.tabs.reopenLostSessions()
        waitUntil("it reopens") { window.panes.count == 2 && self.sessionID(window.panes[1]) == "s" }
        XCTAssertNotEqual(window.panes[1].id, other.id)
    }

    /// Sessions that shared a tab reopen in one tab, split as before, with
    /// restore_session off (Linux 401139d).
    func testLostSessionsThatSharedATabReopenTogether() throws {
        try startDaemon()
        let tab = UUID().uuidString.lowercased()
        try spawnShell("a", meta: ["tabId": .string(tab)])
        try spawnShell("b", meta: ["tabId": .string(tab)])
        try spawnShell("c")
        let window = launchInTheApp()
        window.tabs.reopenLostSessions(saved: [SessionTabState(
            panes: [SessionPaneState(type: "terminal", cwd: nil, url: nil, session: SavedSession(id: "b")),
                    SessionPaneState(type: "terminal", cwd: nil, url: nil, session: SavedSession(id: "a"))],
            activePaneIndex: 1, customTitle: "Pair"
        )])
        waitUntil("they reopen") { window.panes.dropFirst().compactMap(self.sessionID).count == 3 }
        pause(0.5)
        XCTAssertEqual(window.tabs.tabs.count, 3)
        let pair = try XCTUnwrap(window.tabs.tabs.first { $0.panes.count == 2 })
        XCTAssertEqual(pair.panes.compactMap(sessionID), ["b", "a"])
        XCTAssertEqual(pair.activePaneIndex, 1)
        XCTAssertEqual(pair.customTitle, "Pair")
        XCTAssertEqual(window.tabs.tabs.filter { $0.panes.compactMap(sessionID) == ["c"] }.count, 1)
    }

    func testLostSessionsSavedStackedReopenStacked() throws {
        try startDaemon()
        let tab = UUID().uuidString.lowercased()
        let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }
        for (session, id) in zip(["a", "b"], ids) {
            try spawnShell(session, meta: ["tabId": .string(tab), "paneId": .string(id)])
        }
        let stacked = PaneLayout.split(.column, children: [.pane(ids[0]), .pane(ids[1])], sizes: [0.3, 0.7])
        let window = launchInTheApp()
        window.tabs.reopenLostSessions(saved: [SessionTabState(
            panes: zip(["a", "b", "gone"], ids).map {
                SessionPaneState(type: "terminal", cwd: nil, url: nil, id: $1, session: SavedSession(id: $0))
            },
            activePaneIndex: 0, customTitle: nil,
            tree: .split(.row, children: [stacked, .pane(ids[2])], sizes: [0.5, 0.5])
        )])
        waitUntil("they reopen") { window.panes.dropFirst().compactMap(self.sessionID).count == 2 }
        let pair = try XCTUnwrap(window.tabs.tabs.first { $0.panes.count == 2 })
        XCTAssertEqual(window.tabs.splitController(forTab: pair.id)?.layout, stacked)
        // Saved, never shown.
        window.tabs.saveSession()
        XCTAssertEqual(SessionStore.load(from: sessionFile)?.tabs.compactMap(\.tree), [stacked])
    }

    /// A changes pane in the middle of a split isn't saved, and its split goes.
    func testSavedTreeLeavesOutAChangesPane() throws {
        let window = launchInTheApp()
        let tab = try XCTUnwrap(window.tabs.activeTab)
        let controller = try XCTUnwrap(window.tabs.splitController(forTab: tab.id))
        let first = tab.panes[0]
        let changes = PaneModel()
        changes.createUncommittedChangesViewController(repositoryPath: root.path)
        let right = try XCTUnwrap(controller.splitPane(direction: .horizontal, command: ["/bin/cat"]))
        XCTAssertNotNil(controller.splitPane(direction: .vertical, pane: changes))
        waitUntil("the panes are evenly split") {
            guard case .split(_, _, let sizes)? = controller.layout else { return false }
            return abs(sizes[0] - 0.5) < 0.005
        }
        window.tabs.saveSession()
        let tree = SessionStore.load(from: sessionFile)?.tabs.first?.tree
        guard case .split(.row, let children, let sizes)? = tree else { return XCTFail("\(String(describing: tree))") }
        XCTAssertEqual(children, [first, right].map { .pane($0.id.uuidString.lowercased()) })
        XCTAssertEqual(sizes[0], 0.5, accuracy: 0.005)
        XCTAssertTrue(controller.closePane(id: right.id))
        window.tabs.saveSession()
        XCTAssertNil(SessionStore.load(from: sessionFile)?.tabs.first?.tree, "one pane")
    }

    /// An editor saved in a lost session's tab isn't reopened with it.
    func testReopenedTabsLeaveOutEditors() {
        let lost = ["a", "b"].map {
            SessionInfo(sessionId: $0, pid: 1, attached: false, exited: false, exitCode: -1, replayBytes: 0,
                        meta: ["tabId": .string("t")])
        }
        let saved = SessionTabState(
            panes: [SessionPaneState(type: "terminal", cwd: nil, url: nil, id: "1", session: SavedSession(id: "a")),
                    SessionPaneState(type: "terminal", cwd: nil, url: nil, id: "2", session: SavedSession(id: "b")),
                    SessionPaneState(type: "editor", cwd: nil, url: "/tmp/a.txt", id: "3")],
            activePaneIndex: 2, customTitle: nil,
            tree: .split(.row, children: [.pane("1"), .split(.column, children: [.pane("2"), .pane("3")], sizes: [0.5, 0.5])],
                         sizes: [0.4, 0.6])
        )
        let tabs = TabController.reopenedTabs(lost, saved: [saved])
        XCTAssertEqual(tabs.map { $0.sessions.map(\.sessionId) }, [["a", "b"]])
        XCTAssertEqual(tabs[0].activeIndex, 1, "the terminal before the editor")
        XCTAssertEqual(tabs[0].tree, .split(.row, children: [.pane("1"), .pane("2")], sizes: [0.4, 0.6]))
    }

    func testReopenedTabsGroupByTabID() {
        func info(_ id: String, tab: String? = nil) -> SessionInfo {
            SessionInfo(sessionId: id, pid: 1, attached: false, exited: false, exitCode: -1, replayBytes: 0,
                        meta: tab.map { ["tabId": .string($0)] })
        }
        let tabs = TabController.reopenedTabs([info("a", tab: "t"), info("x"), info("b", tab: "t")], saved: [])
        XCTAssertEqual(tabs.map { $0.sessions.map(\.sessionId) }, [["a", "b"], ["x"]])
        XCTAssertEqual(tabs.map(\.activeIndex), [0, 0])
        XCTAssertNil(tabs[0].customTitle)
    }

    /// A worker started with no pane stays without one; the session beside it reopens.
    func testAHeadlessSessionIsNotReopenedAsATab() throws {
        try startDaemon()
        try spawnShell("headless", meta: ["headless": .bool(true)])
        try spawnShell("s")
        let window = launchInTheApp()
        window.tabs.reopenLostSessions()
        waitUntil("the other reopens") { window.panes.count == 2 && self.sessionID(window.panes[1]) == "s" }
        pause(0.8)
        XCTAssertEqual(window.tabs.tabs.count, 2)
        XCTAssertEqual(session("headless")?.attached, false)
    }

    func testALostSessionThatExitedShowsItsOutput() throws {
        try startDaemon()
        try spawn("s", "while [ ! -e go ]; do sleep 0.02; done; echo final-''words; exit 3")
        FileManager.default.createFile(atPath: root.appendingPathComponent("go").path, contents: nil)
        waitUntil("it exits") { self.session("s")?.exited == true }
        let window = launchInTheApp()
        window.tabs.reopenLostSessions()
        waitUntil("a tab opens") { window.panes.count == 2 }
        waitForText("final-words", in: window.panes[1])
        waitUntil("it ends") { window.panes[1].terminalViewController?.isProcessRunning == false }
        pause()
        XCTAssertEqual(window.tabs.tabs.count, 2)
    }

    /// The pane that couldn't reach it runs in the app and keeps its id.
    func testASessionAPaneWillTryForAgainIsClaimed() throws {
        let (pane, _) = try reopen { _ in [.helloAck(HelloAck(serverVersion: 9, ok: false, text: "version"))] }
        waitUntil("it runs in the app") { (try? self.view(pane).process.running) == true }
        useSocket(socketPath)
        try startDaemon()
        try spawnShell("s")
        let window = try XCTUnwrap(windows.last)
        window.tabs.reopenLostSessions()
        pause(0.8)
        XCTAssertEqual(window.tabs.tabs.count, 1)
        XCTAssertEqual(session("s")?.attached, false)
    }

    func testALostSessionTakenMeanwhileLeavesNoTab() throws {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var lists = 0
            func next() -> Int { lock.withLock { lists += 1; return lists } }
            var count: Int { lock.withLock { lists } }
        }
        func list(attached: Bool) -> DaemonMessage {
            .sessionList(SessionList(sessions: [SessionInfo(sessionId: "s", pid: 99_999, attached: attached, exited: false,
                                                            exitCode: -1, replayBytes: 0)]))
        }
        // Taken, gone, and the daemon gone.
        let then: [[DaemonMessage]?] = [[list(attached: true)], [.sessionList(SessionList(sessions: []))], nil]
        let first = list(attached: false)
        for (index, second) in then.enumerated() {
            let frames = Frames(), counter = Counter()
            let listener = try TestListener(root.appendingPathComponent("t\(index).sock").path) { fd in
                let client = DaemonTestClient(fd: fd)
                reading: while let message = try? client.next() {
                    frames.add(message)
                    switch message {
                    case .hello: try? client.send(Self.hello)
                    case .list:
                        if counter.next() == 1 { try? client.send(first); continue }
                        guard let second else { break reading }
                        second.forEach { try? client.send($0) }
                    default: break
                    }
                }
                client.close()
            }
            defer { listener.stop() }
            let window = launchInTheApp()
            let tab = window.tabs.activeTab
            useSocket(listener.path)
            window.tabs.reopenLostSessions()
            waitUntil("it tries to attach") { counter.count == 2 }
            waitUntil("the tab goes") { window.tabs.tabs.count == 1 }
            pause()
            XCTAssertEqual(window.tabs.tabs.count, 1)
            XCTAssertTrue(window.tabs.activeTab === tab)
            XCTAssertFalse(frames.killed)
            XCTAssertEqual(counter.count, 2)
        }
    }

    func testTwentyOneLostSessionsAllReopen() throws {
        try startDaemon()
        let client = try client()
        for index in 0..<21 {
            try client.send(.spawn(SpawnRequest(sessionId: "s\(index)", program: "/bin/cat", cwd: root.path, cols: 80, rows: 24)))
            _ = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        }
        client.close()
        waitUntil("they are detached") { (try? self.sessions())?.allSatisfy { !$0.attached } == true }
        let window = launchInTheApp()
        window.tabs.reopenLostSessions()
        waitUntil("the tabs open") { window.tabs.tabs.count == 22 }
        waitUntil("they attach") { (try? self.sessions().filter(\.attached).count) == 21 }
        pause()
        XCTAssertEqual(try sessions().count, 21)
        XCTAssertEqual(window.panes.dropFirst().compactMap(sessionID), (0..<21).map { "s\($0)" })
    }

    func testASavedSessionOfTwentyOneTabsAllComesBack() throws {
        DaemonPty.launcher = nil
        SessionStore.save(SessionState(tabs: (0..<21).map {
            SessionTabState(panes: [SessionPaneState(type: "terminal", cwd: root.path, url: nil)],
                            activePaneIndex: 0, customTitle: "t\($0)")
        }, activeTabIndex: 19), to: sessionFile)
        let window = launch()
        XCTAssertEqual(window.tabs.tabs.map(\.customTitle), (0..<21).map { "t\($0)" })
        XCTAssertEqual(window.tabs.activeTab?.customTitle, "t19")
    }

    func testReopenedNoticeText() {
        XCTAssertNil(TabController.reopenedNoticeText(0))
        XCTAssertEqual(TabController.reopenedNoticeText(1), "1 session was reopened")
        XCTAssertEqual(TabController.reopenedNoticeText(3), "3 sessions were reopened")
    }

    /// The pane in front says how many came back; none, and it says nothing.
    func testReopeningLostSessionsShowsANotice() throws {
        try startDaemon()
        try spawnShell("a")
        try spawnShell("b")
        let window = launchInTheApp()
        let front = try XCTUnwrap(window.tabs.activeTab?.activePane?.terminalViewController)
        window.tabs.reopenLostSessions()
        waitUntil("they reopen") { window.tabs.tabs.count == 3 }
        waitUntil("the notice shows") { front.noticeText != nil }
        XCTAssertEqual(front.noticeText, "2 sessions were reopened")
        front.setNotice(nil)
        window.tabs.reopenLostSessions()
        pause(0.8)
        XCTAssertNil(front.noticeText)
    }

    func testLookingForLostSessionsStartsNoDaemon() throws {
        let window = launchInTheApp()
        window.tabs.reopenLostSessions()
        pause(0.8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("run").path))
        XCTAssertEqual(window.tabs.tabs.count, 1)
    }

    // MARK: - End All Sessions

    func testStopAllSessions() throws {
        try startDaemon()
        let window = launchInTheApp()
        let local = window.panes[0]
        // A pane beside an editor with unsaved edits, then one by itself.
        window.tabs.createNewTab(workingDirectory: root.path, command: ["/bin/cat"])
        let mixed = try XCTUnwrap(window.tabs.activeTab)
        let file = root.appendingPathComponent("a.txt")
        try "text".write(to: file, atomically: true, encoding: .utf8)
        let editor = PaneModel()
        editor.createEditorViewController(for: file)
        mixed.addPane(editor)
        window.tabs.splitController(forTab: mixed.id)?.addPane(editor)
        let editing = try XCTUnwrap(editor.editorViewController)
        try XCTUnwrap(editing._textView).insertText("unsaved ", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editing.isModified)
        window.tabs.createNewTab(workingDirectory: root.path, command: ["/bin/cat"])
        waitUntil("both run") { window.panes.compactMap(self.sessionID).count == 2 }
        window.tabs.switchToTab(index: 0)
        try spawn("unseen", Self.echo, until: "run-ning")
        try spawnShell("unseen too")
        let pids = try sessions().map { pid_t($0.pid) }

        var asked: [Int] = []
        var reports: [String] = []
        window.tabs.stopAllSessions(confirm: { asked.append($0); return false }, report: { reports.append($0) })
        waitUntil("it asks") { asked == [4] }
        pause()
        XCTAssertEqual(try sessions().count, 4, "cancelled")
        XCTAssertEqual(window.tabs.tabs.count, 3)

        window.tabs.stopAllSessions(confirm: { asked.append($0); return true }, report: { reports.append($0) })
        waitUntil("the panes close") { window.panes.count == 2 }
        XCTAssertEqual(asked, [4, 4])
        XCTAssertEqual(reports, [])
        XCTAssertEqual(window.panes, [local, editor])
        XCTAssertTrue(window.tabs.activeTab?.activePane === local, "still showing")
        XCTAssertTrue(try view(local).process.running)
        XCTAssertTrue(editor.editorViewController === editing)
        XCTAssertTrue(editing.isModified)
        XCTAssertEqual(editing._textView?.string, "unsaved text")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "text")
        XCTAssertEqual(try sessions(), [])
        for pid in pids { waitUntil("it ends") { self.isGone(pid) } }

        window.tabs.stopAllSessions(confirm: { asked.append($0); return true }, report: { reports.append($0) })
        waitUntil("it says there are none") { !reports.isEmpty }
        XCTAssertEqual(reports, ["No sessions are running in cortlandd."])
        XCTAssertEqual(asked.count, 2)
    }

    func testStoppingTheLastTabsSessionOpensAFreshOne() throws {
        try startDaemon()
        let window = launch(config: config(restore: false))
        window.tabs.createNewTab(workingDirectory: root.path, command: ["/bin/cat"])
        waitUntil("both run") { window.panes.compactMap(self.sessionID).count == 2 }
        let old = window.panes, ids = old.compactMap(sessionID)
        window.tabs.stopAllSessions(confirm: { _ in true }, report: { XCTFail($0) })
        waitUntil("a fresh tab") { window.panes.count == 1 && !old.contains(window.panes[0]) }
        waitUntil("it runs") { self.sessionID(window.panes[0]) != nil }
        XCTAssertFalse(ids.contains(try XCTUnwrap(sessionID(window.panes[0]))))
        XCTAssertEqual(window.tabs.activeTabIndex, 0)
        pause()
        XCTAssertEqual(try sessions().count, 1)
    }

    /// Its session is there, but the pane doesn't know yet.
    func testStopAllSessionsClosesAPaneStillStarting() throws {
        try startDaemon()
        let window = launchInTheApp()
        let local = window.panes[0]
        let relay = try DaemonRelay(at: root.appendingPathComponent("r.sock").path, to: socketPath)
        defer { relay.stop() }
        useSocket(relay.path)
        window.tabs.createNewTab(workingDirectory: root.path, command: ["/bin/cat"])
        waitUntil("the session starts") { (try? self.sessions().count) == 1 }
        XCTAssertNil(sessionID(window.panes[1]))
        useSocket(socketPath)
        window.tabs.stopAllSessions(confirm: { $0 == 1 }, report: { XCTFail($0) })
        waitUntil("the pane closes") { window.panes == [local] }
        relay.release()
        pause()
        XCTAssertEqual(try sessions(), [])
        XCTAssertEqual(window.panes, [local])
        XCTAssertTrue(try view(local).process.running)
    }

    func testStopAllSessionsWithoutAnAnswerClosesNothing() throws {
        try startDaemon()
        let window = launch(config: config(restore: false))
        waitUntil("it runs") { window.panes.compactMap(self.sessionID).count == 1 }
        useSocket(root.appendingPathComponent("nothing.sock").path)
        var reports: [String] = []
        window.tabs.stopAllSessions(confirm: { _ in XCTFail("asked"); return true }, report: { reports.append($0) })
        waitUntil("it says so") { reports == ["Cortland couldn't reach cortlandd, so nothing was stopped."] }

        // Lists them, then goes away.
        let listener = try TestListener(root.appendingPathComponent("l.sock").path) { fd in
            let client = DaemonTestClient(fd: fd)
            while let message = try? client.next() {
                switch message {
                case .hello: try? client.send(Self.hello)
                case .list: try? client.send(Self.list)
                default: return client.close()
                }
            }
        }
        defer { listener.stop() }
        useSocket(listener.path)
        window.tabs.stopAllSessions(confirm: { $0 == 1 }, report: { reports.append($0) })
        waitUntil("it says so") { reports.last == "cortlandd didn't answer, so sessions may still be running." }
        pause(0.2)
        XCTAssertEqual(window.panes.count, 1)
        XCTAssertEqual(try sessions().count, 1)
        XCTAssertTrue(try terminal(window.panes[0]).isProcessRunning)
    }

    // MARK: - Switched off

    func testSwitchedOffSessionsAreLeftAlone() throws {
        try startDaemon()
        try spawnShell("s")
        DaemonPty.launcher = nil
        let window = launch(config: config(restore: false))
        window.panes[0].agentState = .working
        XCTAssertNil(CloseConfirmation.RunningOn(panes: window.panes, config: config()))
        window.tabs.reopenLostSessions()
        window.tabs.stopAllSessions(confirm: { _ in XCTFail("asked"); return true }, report: { XCTFail($0) })
        pause()
        XCTAssertEqual(window.tabs.tabs.count, 1)
        postQuit()
        XCTAssertEqual(session("s")?.exited, false)
    }

    func testStopAllSessionsIsInThePaletteOnlyWhenSwitchedOn() {
        let host = PaletteHost()
        let registry = PaletteCommandRegistry(host: host)
        func action() -> PaletteAction? { registry.paletteActions().first { $0.title == "End All Sessions" } }
        action()?.handler()
        XCTAssertEqual(host.stopped, 1)
        DaemonPty.launcher = nil
        XCTAssertNil(action())
    }
}

@MainActor final class PaletteHost: PaletteCommandHost {
    var stopped = 0
    func stopAllSessions() { stopped += 1 }

    var paletteHostWindow: NSWindow? { nil }
    var canSendEditorSelection: Bool { false }
    var canSaveFile = false
    var did: [String] = []
    var isArcadeEnabled: Bool { false }
    var isQueueEnabled: Bool { false }
    var paletteSkillRoots: [URL] { [] }
    func createNewTabFromCommand() {}
    func selectTab(index: Int) {}
    func cycleTabs(forward: Bool) {}
    func closeActiveTab() {}
    func focusAgentAttentionTab() { did.append("attention") }
    func focusAgentInbox() {}
    func splitActivePane(direction: SplitDirection) {}
    func focusAdjacentPane(forward: Bool) {}
    func closeCurrentPane() { did.append("close pane") }
    func openSandboxed(_ open: SandboxedOpen) { did.append("sandboxed \(open)") }
    func jumpToPrompt(previous: Bool) {}
    func findInActiveTerminal() {}
    func togglePanel(_ panel: SidebarPanel) { did.append("toggle \(panel)") }
    func showPanel(_ panel: SidebarPanel) { did.append("show \(panel)") }
    func toggleSidebar() {}
    func toggleHiddenFiles() {}
    func refreshFileTree() {}
    func saveCurrentFile() { did.append("save") }
    func toggleMarkdownReadMode() {}
    func formatCurrentDocument() {}
    func sendEditorSelectionToAgent() {}
    func showQuickOpen() {}
    func showSessions() {}
    func showPreferences() {}
    func openConfigFile() {}
    func continueActiveTabInFreshSession() {}
    func renameActivePane() {}
    func sendToActiveTerminal(text: String, submit: Bool) {}
}
