import AppKit
import CortlandDaemonProtocol
import Darwin
import SwiftTerm
import XCTest
@testable import Cortland

/// Panes whose programs run in a real cortlandd, on a temporary socket.
@MainActor
final class DaemonPaneTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var daemon: Process?
    private var panes: [PaneModel] = []

    private static var binary: String {
        Bundle(for: DaemonPaneTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd").path
    }

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/cortland-pane-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        useSocket(socketPath)
    }

    override func tearDown() async throws {
        panes.forEach { $0.shutdown() }
        panes = []
        DaemonConnection.killAll(timeout: 3)
        DaemonPty.launcher = nil
        if let daemon, daemon.isRunning {
            kill(daemon.processIdentifier, SIGCONT)
            daemon.terminate()
            daemon.waitUntilExit()
        }
        daemon = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private var daemonEnvironment: [String: String] { ["HOME": root.path, "PATH": "/usr/bin:/bin"] }

    private func useSocket(_ path: String, binary: String? = nil) {
        DaemonPty.launcher = DaemonLauncher(socketPath: path, binaryPath: binary ?? Self.binary,
                                            environment: daemonEnvironment)
    }

    /// `limit` is a shell command run first, in the daemon's process.
    private func startDaemon(limit: String = ":") throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\(limit); exec \"$0\" --socket \"$1\"", Self.binary, socketPath]
        process.environment = daemonEnvironment
        process.standardError = FileHandle.nullDevice
        try process.run()
        daemon = process
        waitUntil("the daemon listens") { (try? DaemonSocket.connect(self.socketPath)).map { Darwin.close($0) } != nil }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, every interval: TimeInterval = 0.02, line: UInt = #line,
                           _ condition: () -> Bool) {
        let deadline = Date() + timeout
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + interval) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

    private func sessions() throws -> [SessionInfo] {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { client.close() }
        try client.hello()
        try client.send(.list)
        return try client.next { if case .sessionList(let list) = $0 { return list.sessions } else { return nil } }
    }

    private func waitUntilNoSessions(line: UInt = #line) {
        waitUntil("the daemon has no sessions", line: line) { (try? self.sessions().isEmpty) == true }
    }

    @MainActor private struct Pane {
        let model: PaneModel
        let terminal: TerminalViewController
        let view: LocalProcessTerminalView

        /// What pane_read returns.
        var text: String {
            TerminalText.recentRead(terminal.recentReadSnapshot(since: nil), since: nil, lineLimit: nil).text
        }

        func close() { model.shutdown() }
    }

    /// A pane running `command`, or the login shell.
    private func pane(_ command: [String]? = nil, directory: String? = nil) throws -> Pane {
        let model = PaneModel()
        panes.append(model)
        model.createTerminalViewController(config: Config(), initialDirectory: directory, command: command)
        let terminal = try XCTUnwrap(model.terminalViewController)
        terminal.loadViewIfNeeded()
        terminal.view.setFrameSize(NSSize(width: 900, height: 600))
        terminal.view.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(terminal.view.subviews.compactMap { $0 as? LocalProcessTerminalView }.first)
        return Pane(model: model, terminal: terminal, view: view)
    }

    /// A pane with a shell at its prompt, without the person's startup files.
    private func shPane() throws -> Pane {
        // A pane's program starts before layout, at 1 row of 2 columns. The shell
        // waits for the real size, or it may draw its prompt at that one.
        let script = "while [ \"$(stty size)\" = '1 2' ]; do sleep 0.02; done; "
            + "exec /usr/bin/env 'PS1=ready$ ' /bin/sh"  // set here: a shell that isn't interactive unsets it
        let pane = try pane(["/usr/bin/env", "PATH=/usr/bin:/bin", "/bin/sh", "-c", script])
        waitForText("ready$ ", in: pane)
        return pane
    }

    private func waitForText(_ text: String, in pane: Pane, timeout: TimeInterval = 20, every interval: TimeInterval = 0.02,
                             line: UInt = #line) {
        waitUntil("\(text) appears", timeout: timeout, every: interval, line: line) { pane.text.contains(text) }
        if !pane.text.contains(text) { XCTFail("the pane shows: \(pane.text.debugDescription)", line: line) }
    }

    func testPastesTextWhenTheProgramAskedWithoutTheClipboard() throws {
        let file = root.appendingPathComponent("typed")
        let pane = try pane(["/bin/sh", "-c", "stty raw -echo; printf '\\033[?2004hready'; exec cat > '\(file.path)'"])
        waitForText("ready", in: pane)
        XCTAssertTrue(pane.view.getTerminal().bracketedPasteMode)
        let clipboard = NSPasteboard.general.changeCount
        pane.terminal.send(pasting: "a\u{1B}[201~b")
        pane.terminal.send(text: "plain")
        let expected = "\u{1B}[200~a[201~b\u{1B}[201~plain"
        waitUntil("the program gets it") { (try? String(contentsOf: file, encoding: .utf8)) == expected }
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard)
        XCTAssertFalse(pane.terminal.hasUnsentInput, "the person typed nothing")
    }

    /// What review comments go through: several lines, then Enter by itself.
    func testSubmitsAPastedMessageWithEnterAfterIt() throws {
        let message = "Please address these comments:\n\na.swift:1\nRename this."
        for bracketed in [true, false] {
            let file = root.appendingPathComponent("submitted-\(bracketed)")
            let ask = bracketed ? "printf '\\033[?2004h'; " : ""
            let pane = try pane(["/bin/sh", "-c", "stty raw -echo; \(ask)printf ready; exec cat > '\(file.path)'"])
            waitForText("ready", in: pane)
            XCTAssertEqual(pane.view.getTerminal().bracketedPasteMode, bracketed)
            let pasted = bracketed ? "\u{1B}[200~\(message)\u{1B}[201~" : message
            func received() -> String? { try? String(contentsOf: file, encoding: .utf8) }

            pane.terminal.submit(pasting: message)
            // Sleeping without running the main run loop holds Enter back, so
            // the paste is seen to arrive without it.
            let deadline = Date() + 20
            while received() != pasted, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            XCTAssertEqual(received(), pasted)
            waitUntil("Enter follows") { received() == pasted + "\r" }
        }
    }

    private final class HandoffHost: SessionHandoffHost {
        var handoffWindow: NSWindow? { nil }
        var handoffTabs: [TabModel] { [] }
        var handoffConfig: HandoffConfig? { nil }
        func handoffTelemetryModel(forPane paneID: UUID) -> String? { nil }
        func handoffReportedAgent(forPane paneID: UUID) -> SessionAgent? { .codex }
        func handoffOpenTab(workingDirectory: String, command: [String], customTitle: String?) {}
        func handoffFocusPane(id: UUID) {}
    }

    func testContinueInFreshSessionPastesItsPrompt() throws {
        let file = root.appendingPathComponent("asked")
        let pane = try pane(["/bin/sh", "-c", "stty raw -echo; printf '\\033[?2004hready'; exec cat > '\(file.path)'"],
                            directory: root.path)
        waitForText("ready", in: pane)
        pane.model.agentState = .done
        let tab = TabModel(createInitialPane: false)
        tab.panes = [pane.model]
        let host = HandoffHost()
        let coordinator = SessionHandoffCoordinator(host: host)
        // Ends the wait, and its timer.
        defer { NotificationCenter.default.post(name: .paneDidClose, object: pane.model) }
        func received() -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }

        coordinator.continueInFreshSession(tab: tab)
        // As above: Enter waits for the main run loop, so the paste arrives alone.
        let deadline = Date() + 20
        while !received().hasSuffix("\u{1B}[201~"), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        let pasted = received()
        XCTAssertTrue(pasted.hasPrefix("\u{1B}[200~Write a handoff document to "), pasted.debugDescription)
        XCTAssertTrue(pasted.hasSuffix("When the file is written, stop.\u{1B}[201~"), pasted.debugDescription)
        waitUntil("Enter follows") { received() == pasted + "\r" }
    }

    private func assertInDaemon(_ pane: Pane, line: UInt = #line) throws {
        XCTAssertEqual(pane.view.process.shellPid, 0, "SwiftTerm runs nothing", line: line)
        XCTAssertTrue(try sessions().contains { $0.pid == Int(pane.terminal.shellProcessID) }, line: line)
    }

    private func assertInProcess(_ pane: Pane, line: UInt = #line) {
        waitUntil("the pane runs in the app", line: line) { pane.view.process.running }
        XCTAssertEqual(parent(of: pane.terminal.shellProcessID), getpid(), line: line)
    }

    private func parent(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : 0
    }

    /// The pane's exit: its code (nil when there was none) and what the pane showed then.
    @MainActor private final class Exit {
        var code: Int?
        var text: String?
    }

    private func observeExit(of pane: Pane) -> Exit {
        let exit = Exit()
        let token = NotificationCenter.default.addObserver(
            forName: .terminalProcessDidExit, object: pane.terminal, queue: nil
        ) { note in
            let code = note.userInfo?["exitCode"] as? Int
            MainActor.assumeIsolated {
                XCTAssertNil(exit.text, "one exit only")
                exit.code = code
                exit.text = pane.text
            }
        }
        addTeardownBlock { NotificationCenter.default.removeObserver(token) }
        return exit
    }

    // MARK: - Shell and command panes

    func testAShellPane() throws {
        try startDaemon()
        let directory = root.appendingPathComponent("work dir")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pane = try pane(directory: root.path)
        XCTAssertTrue(pane.terminal.isProcessRunning)
        pane.terminal.send(text: "echo \"name=$0=\" out-''put $CORTLAND_PANE_ID\n")
        waitForText("out-put \(pane.model.id.uuidString.lowercased())", in: pane)
        let shell = String(cString: getpwuid(getuid()).pointee.pw_shell)
        XCTAssertTrue(pane.text.contains("name=-\((shell as NSString).lastPathComponent)="), "a login shell")
        try assertInDaemon(pane)

        pane.terminal.send(text: "cd '\(directory.path)'\n")
        waitUntil("the pane follows the shell's directory") {
            pane.terminal.getCurrentWorkingDirectory().hasSuffix("work dir")
        }
    }

    func testTheLauncherStartsTheDaemonForTheFirstPanes() throws {
        let started = try (0..<3).map { _ in try pane(["/bin/cat"]) }
        waitUntil("they run") { started.allSatisfy { $0.terminal.shellProcessID > 0 } }
        let fd = try DaemonSocket.connect(socketPath)
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        XCTAssertEqual(getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length), 0)
        Darwin.close(fd)
        let daemon = pid
        defer {
            kill(daemon, SIGTERM)
            waitUntil("the daemon stops") { self.isGone(daemon) }
        }
        XCTAssertEqual(try sessions().count, 3)
        try started.forEach { try assertInDaemon($0) }
    }

    func testACommandPane() throws {
        try startDaemon()
        let pane = try pane(["/bin/echo", "hello there", "$HOME"])
        let exit = observeExit(of: pane)
        waitUntil("it exits") { exit.text != nil }
        XCTAssertEqual(exit.code, 0)
        XCTAssertTrue(try XCTUnwrap(exit.text).contains("hello there $HOME"))
        XCTAssertFalse(pane.terminal.isProcessRunning)
        // The state comes a turn of the main queue after the exit.
        waitUntil("it is done") { pane.model.agentState == .done }
    }

    func testTheExitCodeComesAfterTheLastOutput() throws {
        try startDaemon()
        let pane = try pane(["/bin/sh", "-c", "seq 1 20000; echo last-''words; exit 7"])
        let exit = observeExit(of: pane)
        waitUntil("it exits") { exit.text != nil }
        XCTAssertEqual(exit.code, 7)
        XCTAssertTrue(try XCTUnwrap(exit.text).contains("20000\nlast-words"))
        waitUntilNoSessions()
    }

    func testDeathByASignalIsMinusOne() throws {
        try startDaemon()
        let exit = observeExit(of: try pane(["/bin/sh", "-c", "kill -9 $$"]))
        waitUntil("it exits") { exit.text != nil }
        XCTAssertEqual(exit.code, -1)
    }

    func testResize() throws {
        try startDaemon()
        let pane = try shPane()
        for (width, height) in [(700, 500), (1100, 800)] as [(CGFloat, CGFloat)] {
            pane.view.setFrameSize(NSSize(width: width, height: height))
            let terminal = pane.view.getTerminal()
            pane.terminal.send(text: "echo size=$(stty size)=\n")
            waitForText("size=\(terminal.rows) \(terminal.cols)=", in: pane)
        }
    }

    func testForegroundProgramAndPid() throws {
        try startDaemon()
        let pane = try shPane()
        let shell = pane.terminal.shellProcessID
        XCTAssertEqual(shell, pid_t(try XCTUnwrap(sessions().first).pid))
        XCTAssertFalse(pane.terminal.hasForegroundProgram)
        XCTAssertNil(pane.terminal.foregroundProgramName)

        pane.terminal.send(text: "sleep 300\n")
        waitUntil("sleep holds the foreground") { pane.terminal.foregroundProgramName == "sleep" }
        XCTAssertTrue(pane.terminal.hasForegroundProgram)
        // How an IPC caller's pane is found.
        let program = try XCTUnwrap(sessions().first?.foregroundPid)
        XCTAssertEqual(AgentMail.pane(forPID: pid_t(program), panePIDs: [shell: pane.model.id],
                                      parentOf: AgentMail.parentPID(of:)), pane.model.id)

        pane.terminal.send(key: "ctrl-c")
        waitUntil("the shell has it back") { !pane.terminal.hasForegroundProgram }
        XCTAssertNil(pane.terminal.foregroundProgramName)
    }

    func testAgentStatusFromPaneOutput() throws {
        try startDaemon()
        let fifo = root.appendingPathComponent("step").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        let steps = ["busy", "ready", "done"].map {
            "read _ < \(fifo); printf '\\033]666;vte.ext.cortland.agent=\($0)\\033\\\\' > /dev/tty"
        }
        let agent = try pane(["/bin/sh", "-c", steps.joined(separator: "; ") + "; exec cat"])
        for state in [AgentState.working, .ready, .done] {
            DispatchQueue.global().async {
                let handle = FileHandle(forWritingAtPath: fifo)
                handle?.write(Data("go\n".utf8))
                try? handle?.close()
            }
            waitUntil("the pane is \(state)") { agent.model.agentState == state }
        }
    }

    // MARK: - Closing

    private func assertClosingEnds(_ shell: [String]) throws {
        try startDaemon()
        let pane = try pane(shell)
        func pid(_ name: String) -> pid_t? {
            (try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let start = "sh -c 'echo $$ > \"$0\"; exec sleep 300'"
        pane.terminal.send(text: "\(start) '\(root.path)/back' &\n\(start) '\(root.path)/fore'\n")
        waitUntil("both programs start") { pid("back") != nil && pid("fore") != nil }
        try assertInDaemon(pane)
        let pids = [pane.terminal.shellProcessID, try XCTUnwrap(pid("back")), try XCTUnwrap(pid("fore"))]
        addTeardownBlock { for pid in pids where pid > 0 { kill(pid, SIGKILL) } }

        let exit = observeExit(of: pane)
        pane.close()
        XCTAssertFalse(pane.terminal.isProcessRunning)
        for (name, pid) in zip(["shell", "background", "foreground"], pids) {
            waitUntil("the \(name) program ends, and leaves no zombie") { self.isGone(pid) }
        }
        XCTAssertNil(exit.text, "closing is not an exit")
        waitUntilNoSessions()
    }

    func testClosingAPaneEndsItsZshAndWhatItRuns() throws {
        try assertClosingEnds(["/bin/zsh", "-f", "-i"])
    }

    func testClosingAPaneEndsItsBashAndWhatItRuns() throws {
        try assertClosingEnds(["/bin/bash", "--norc", "-i"])
    }

    func testClosingAtAnyMomentOfTheStartLeavesNoSession() throws {
        try startDaemon()
        for delay in 0..<30 {
            let pane = try pane(["/bin/cat"])
            usleep(UInt32(delay) * 300)
            pane.close()
        }
        DaemonConnection.killAll(timeout: 5)
        waitUntilNoSessions()
    }

    func testClosingBeforeHelloIsAnsweredSpawnsNothing() throws {
        try startDaemon()
        let daemon = try XCTUnwrap(self.daemon)
        kill(daemon.processIdentifier, SIGSTOP)
        let pane = try pane(["/bin/cat"])
        usleep(200_000)
        pane.close()
        kill(daemon.processIdentifier, SIGCONT)
        DaemonConnection.killAll(timeout: 5)
        XCTAssertEqual(try sessions(), [])
    }

    func testClosingBeforeSpawnedKillsTheSession() throws {
        try startDaemon()
        let relay = try DaemonRelay(at: root.appendingPathComponent("r.sock").path, to: socketPath)
        defer { relay.stop() }
        useSocket(relay.path)
        let pane = try pane(["/bin/cat"])
        waitUntil("the session starts") { (try? self.sessions().count) == 1 }
        XCTAssertEqual(pane.terminal.shellProcessID, 0, "Spawned is being held")
        pane.close()
        waitUntilNoSessions()  // without Spawned ever arriving
        relay.release()
        waitUntil("nothing starts in its place") { pane.view.process.shellPid == 0 }
    }

    func testADroppedPaneLeavesNoSession() throws {
        try startDaemon()
        let pid = try autoreleasepool {
            let dropped = try pane(["/bin/cat"])
            waitUntil("it runs") { dropped.terminal.shellProcessID > 0 }
            panes.removeAll()
            return dropped.terminal.shellProcessID
        }
        waitUntilNoSessions()
        waitUntil("its program is gone") { self.isGone(pid) }
    }

    func testQuittingEndsEverySession() throws {
        try startDaemon()
        let running = try [shPane(), shPane()]
        let relay = try DaemonRelay(at: root.appendingPathComponent("r.sock").path, to: socketPath)
        defer { relay.stop() }
        useSocket(relay.path)
        _ = try pane(["/bin/cat"])  // still starting
        waitUntil("the third session starts") { (try? self.sessions().count) == 3 }
        let pids = try sessions().map { pid_t($0.pid) }
        for pane in running { XCTAssertTrue(pids.contains(pane.terminal.shellProcessID)) }

        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        // No run loop from here: the app is gone.
        usleep(500_000)
        XCTAssertEqual(try sessions(), [])
        for pid in pids { XCTAssertTrue(isGone(pid)) }
    }

    // MARK: - Starting up

    func testEarlyKeystrokesAndSizeAreKept() throws {
        try startDaemon()
        let relay = try DaemonRelay(at: root.appendingPathComponent("r.sock").path, to: socketPath)
        defer { relay.stop() }
        useSocket(relay.path)
        let pane = try pane(["/bin/sh", "-c", "read a; read b; echo got=$a,$b=; read c; echo size=$(stty size)=; exec cat"])
        XCTAssertTrue(pane.terminal.isProcessRunning)
        waitUntil("the session starts") { (try? self.sessions().count) == 1 }
        for key in "first" { pane.terminal.send(text: String(key)) }
        pane.terminal.send(key: "enter")
        pane.view.setFrameSize(NSSize(width: 900, height: 300))
        for key in "second" { pane.terminal.send(text: String(key)) }
        pane.terminal.send(key: "enter")
        XCTAssertEqual(pane.terminal.shellProcessID, 0, "Spawned is being held")

        relay.release()
        pane.terminal.send(text: "third\n")
        let size = pane.view.getTerminal()
        waitForText("got=first,second=", in: pane)
        waitForText("size=\(size.rows) \(size.cols)=", in: pane)
        try assertInDaemon(pane)
    }

    func testTheMainThreadNeverWaitsForTheDaemon() throws {
        try startDaemon()
        kill(try XCTUnwrap(daemon).processIdentifier, SIGSTOP)
        let start = Date()
        let pane = try pane(["/bin/cat"])
        pane.terminal.send(text: "typed\n")
        pane.view.setFrameSize(NSSize(width: 900, height: 300))
        _ = pane.terminal.hasForegroundProgram
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        kill(try XCTUnwrap(daemon).processIdentifier, SIGCONT)
        waitForText("typed", in: pane)
        try assertInDaemon(pane)
    }

    // MARK: - Fallback

    private func assertFallsBack(line: UInt = #line) throws {
        let pane = try pane(["/bin/cat"])
        pane.terminal.send(text: "ear")
        pane.terminal.send(text: "ly\n")
        assertInProcess(pane, line: line)
        waitForText("early\nearly", in: pane, line: line)
        pane.terminal.send(text: "late\n")
        waitForText("late\nlate", in: pane, line: line)
        pane.close()
        waitUntil("it closes", line: line) { !pane.terminal.isProcessRunning }
    }

    func testFallbackWhenTheBinaryIsMissing() throws {
        useSocket(socketPath, binary: root.appendingPathComponent("nothing").path)
        try assertFallsBack()
    }

    func testFallbackWhenTheBinaryNeverListens() throws {
        useSocket(socketPath, binary: "/usr/bin/true")
        try assertFallsBack()
    }

    func testFallbackWhenTheVersionIsRefused() throws {
        let path = root.appendingPathComponent("old.sock").path
        // A real cortlandd speaks this build's version, so this answers for another.
        let old = try TestListener(path) { fd in
            let client = DaemonTestClient(fd: fd)
            _ = try? client.next()
            try? client.send(.helloAck(HelloAck(serverVersion: 9, ok: false, text: "protocol version mismatch")))
            client.close()
        }
        defer { old.stop() }
        useSocket(path)
        try assertFallsBack()
    }

    func testFallbackWhenSpawnFails() throws {
        try startDaemon(limit: "ulimit -u 1")  // it cannot fork
        try assertFallsBack()
        XCTAssertEqual(try sessions(), [])
    }

    func testFallbackWhenTheDaemonDoesNotAnswer() throws {
        try startDaemon()
        kill(try XCTUnwrap(daemon).processIdentifier, SIGSTOP)
        try assertFallsBack()
        kill(try XCTUnwrap(daemon).processIdentifier, SIGCONT)
        XCTAssertEqual(try sessions(), [])
    }

    func testNoAnswerToSpawnLeavesNoSession() throws {
        try startDaemon()
        let relay = try DaemonRelay(at: root.appendingPathComponent("r.sock").path, to: socketPath)
        defer { relay.stop() }
        useSocket(relay.path)
        try assertFallsBack()
        waitUntilNoSessions()
    }

    // MARK: - Sandboxed panes

    private func sandboxedPane() throws -> Pane {
        let model = PaneModel()
        panes.append(model)
        model.createTerminalViewController(config: Config(), initialDirectory: root.path,
                                           command: ["/usr/bin/touch", root.appendingPathComponent("ran").path],
                                           sandbox: PaneSandboxChoice(sandboxed: true))
        let terminal = try XCTUnwrap(model.terminalViewController)
        terminal.loadViewIfNeeded()
        terminal.view.setFrameSize(NSSize(width: 900, height: 600))
        terminal.view.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(terminal.view.subviews.compactMap { $0 as? LocalProcessTerminalView }.first)
        return Pane(model: model, terminal: terminal, view: view)
    }

    /// Never run in this process, however cortlandd is missing.
    func testASandboxedPaneFailsWithoutCortlandd() throws {
        let setups: [(String, () throws -> Void)] = [
            ("turned off", { DaemonPty.launcher = nil }),
            ("missing", { self.useSocket(self.socketPath, binary: self.root.appendingPathComponent("nothing").path) }),
            ("cannot spawn", { self.useSocket(self.socketPath); try self.startDaemon(limit: "ulimit -u 1") }),
        ]
        for (name, setUp) in setups {
            try setUp()
            let exit = expectation(forNotification: .terminalProcessDidExit, object: nil) { $0.userInfo?["exitCode"] as? Int == 127 }
            let pane = try sandboxedPane()
            wait(for: [exit], timeout: 20)
            waitForText("This pane didn't start", in: pane)
            pane.terminal.send(text: "touch typed\n")
            RunLoop.main.run(until: Date() + 0.3)
            XCTAssertFalse(pane.view.process.running, name)
            XCTAssertFalse(pane.terminal.isProcessRunning, name)
            XCTAssertNotNil(pane.terminal.sandbox, "\(name): it comes back sandboxed")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("ran").path), name)
        }
    }

    /// cortlandd hears that it's sandboxed (its program may not start here: the
    /// tests can run in a sandbox, which can't hold another).
    func testASandboxedPanesSessionSaysSo() throws {
        try startDaemon()
        let watcher = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        defer { watcher.close() }
        try watcher.hello()
        let pane = try sandboxedPane()
        XCTAssertEqual(pane.terminal.sandbox?.workspace, "/private" + root.path)
        XCTAssertEqual(pane.terminal.sandbox?.allowNetwork, true)
        waitUntil("cortlandd ran it") { pane.terminal.shellProcessID > 0 }
        XCTAssertFalse(pane.view.process.running)
    }

    // MARK: - A daemon that exits as a pane connects

    /// Closes its first connections before HelloAck, then passes the rest on.
    private func closingListener(times: Int, sending bytes: Data = Data()) throws -> (TestListener, Counter) {
        let path = root.appendingPathComponent("closing.sock").path
        let count = Counter()
        let daemonPath = socketPath!
        let listener = try TestListener(path) { fd in
            if count.next() <= times {
                bytes.withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
                Darwin.close(fd)
            } else if let daemon = try? DaemonSocket.connect(daemonPath) {
                Thread.detachNewThread { DaemonRelay.copy(from: fd, to: daemon) }
                DaemonRelay.copy(from: daemon, to: fd)
            }
        }
        return (listener, count)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func next() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }
    }

    func testAConnectionClosedBeforeHelloAckIsTriedAgain() throws {
        try startDaemon()
        // With part of an answer, which the next must not be read after.
        let (listener, count) = try closingListener(times: 1, sending: Data([0, 0]))
        defer { listener.stop() }
        useSocket(listener.path)
        let pane = try pane(["/bin/cat"])
        waitUntil("it runs") { pane.terminal.shellProcessID > 0 }
        try assertInDaemon(pane)
        XCTAssertEqual(count.value, 2)
    }

    func testAConnectionClosedBeforeHelloAckIsTriedAgainOnce() throws {
        let (listener, count) = try closingListener(times: .max)
        defer { listener.stop() }
        useSocket(listener.path)
        try assertFallsBack()
        XCTAssertEqual(count.value, 2)
    }

    func testAConnectionClosedAfterSpawnIsNotTriedAgain() throws {
        let path = root.appendingPathComponent("spawn.sock").path
        let count = Counter()
        let listener = try TestListener(path) { fd in
            _ = count.next()
            let client = DaemonTestClient(fd: fd)
            _ = try? client.next()
            try? client.send(.helloAck(HelloAck(serverVersion: 2, ok: true, text: "test")))
            _ = try? client.next()
            client.close()
        }
        defer { listener.stop() }
        useSocket(path)
        try assertFallsBack()
        XCTAssertEqual(count.value, 1)
    }

    // MARK: - A connection that is stuck or garbled

    /// What a stand-in daemon got after Spawn, and whether the pane's end closed.
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var _killed = false, _closed = false
        var killed: Bool { lock.withLock { _killed } }
        var closed: Bool { lock.withLock { _closed } }
        func kill() { lock.withLock { _killed = true } }
        func close() { lock.withLock { _closed = true } }
    }

    /// A stand-in daemon that starts a session and waits for `go`. Then it sends
    /// `bytes`, and reads, or if it is `stuck` waits for `go` again.
    private func standIn(_ name: String, sending bytes: Data, stuck: Bool) throws -> (TestListener, DispatchSemaphore, Received) {
        let go = DispatchSemaphore(value: 0)
        let received = Received()
        let listener = try TestListener(root.appendingPathComponent(name).path) { fd in
            let client = DaemonTestClient(fd: fd)
            _ = try? client.next()
            try? client.send(.helloAck(HelloAck(serverVersion: 2, ok: true, text: "test")))
            _ = try? client.next()
            try? client.send(.spawned(SpawnedReply(ok: true, sessionId: "s", pid: 99_999)))
            go.wait()
            bytes.withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
            if stuck {
                go.wait()  // nothing is read
            } else {
                while let message = try? client.next() { if case .kill = message { received.kill() } }
            }
            received.close()
            client.close()
        }
        return (listener, go, received)
    }

    private func open(_ path: String, onEvent: @escaping @MainActor @Sendable (DaemonConnection.Event) -> Void) -> DaemonConnection {
        let connection = DaemonConnection()
        connection.open(DaemonLauncher(socketPath: path, binaryPath: "/usr/bin/true", environment: [:]),
                        .spawn(SpawnRequest(program: "/bin/cat", args: [], cwd: "/", env: [], replaceEnv: true, cols: 80, rows: 24)),
                        onEvent: onEvent)
        return connection
    }

    private static let badFrame = Data([0, 0, 0, 0])

    func testAGarbledConnectionKillsItsSession() throws {
        let (listener, go, received) = try standIn("g.sock", sending: Self.badFrame, stuck: false)
        defer { listener.stop() }
        var lost = 0
        let connection = open(listener.path) { if case .lost = $0 { lost += 1 } }
        waitUntil("it starts") { connection.pid > 0 }
        go.signal()
        waitUntil("it is lost") { lost > 0 }
        waitUntil("it closes") { received.closed }
        XCTAssertTrue(received.killed)
        XCTAssertEqual(lost, 1)
    }

    func testAStuckWriteDoesNotKeepAConnectionOpen() throws {
        let (garbler, go, _) = try standIn("g.sock", sending: Self.badFrame, stuck: true)
        let (listener, go2, _) = try standIn("d.sock", sending: Data(), stuck: true)
        defer {
            for go in [go, go2] { go.signal() }
            garbler.stop()
            listener.stop()
        }
        var lost = 0
        let first = open(garbler.path) { if case .lost = $0 { lost += 1 } }
        let second = open(listener.path) { _ in }
        waitUntil("they start") { first.pid > 0 && second.pid > 0 }
        for connection in [first, second] { connection.sendInput(Data(count: 4_000_000)) }
        Thread.sleep(forTimeInterval: 0.2)  // the writes block
        go.signal()
        go2.signal()
        second.detach()
        waitUntil("it is lost", timeout: 3) { lost > 0 }
        waitUntil("they close") { !DaemonConnection.anyOpen }
    }

    /// The write is slow, not stuck.
    func testDetachingSendsWhatWasTypedFirst() throws {
        try startDaemon()
        let script = "stty raw -echo; echo ready; sleep 0.5; head -c 300000 | wc -c > got; mv got count"
        let connection = DaemonConnection()
        var ready = false
        connection.open(try XCTUnwrap(DaemonPty.launcher),
                        .spawn(SpawnRequest(program: "/bin/sh", args: ["-c", script], cwd: root.path, env: ["PATH=/usr/bin:/bin"],
                                            replaceEnv: true, cols: 80, rows: 24))) { if case .output = $0 { ready = true } }
        waitUntil("it starts") { ready }
        connection.sendInput(Data(repeating: 0x78, count: 300_000))
        connection.detach()
        let count = root.appendingPathComponent("count")
        waitUntil("it all arrives") { FileManager.default.fileExists(atPath: count.path) }
        XCTAssertEqual(try String(contentsOf: count, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "300000")
    }

    func testConnectionLossEndsThePaneWithAReason() throws {
        try startDaemon()
        let pane = try shPane()
        let exit = observeExit(of: pane)
        kill(try XCTUnwrap(daemon).processIdentifier, SIGKILL)
        waitUntil("the pane ends") { exit.text != nil }
        XCTAssertNil(exit.code)
        XCTAssertTrue(try XCTUnwrap(exit.text).contains("[Lost the connection to cortlandd]"))
        XCTAssertFalse(pane.terminal.isProcessRunning)
        pane.terminal.send(text: "ignored")
        pane.close()
    }

    func testAPaneCarriesOnThroughATakeover() throws {
        try startDaemon()
        let pane = try shPane()
        let exit = observeExit(of: pane)
        let shell = pane.terminal.shellProcessID
        pane.terminal.send(text: "echo before-$((1+1))\n")
        waitForText("before-2", in: pane)

        let old = try XCTUnwrap(daemon)
        let takeover = Process()
        takeover.executableURL = URL(fileURLWithPath: Self.binary)
        takeover.arguments = ["--socket", socketPath, "--takeover"]
        takeover.environment = daemonEnvironment.merging(["CORTLAND_DAEMON_BUILD_ID": "newer"]) { $1 }
        takeover.standardError = FileHandle.nullDevice
        try takeover.run()
        daemon = takeover
        waitUntil("the old daemon hands over and exits") { !old.isRunning }
        XCTAssertEqual(old.terminationStatus, 0)

        pane.terminal.send(text: "echo after-$((2+3)) $$\n")
        waitForText("after-5 \(shell)", in: pane)
        XCTAssertNil(exit.text, "the pane never ended")
        XCTAssertFalse(pane.text.contains("[Lost the connection to cortlandd]"))
        XCTAssertTrue(pane.terminal.isProcessRunning)
        try assertInDaemon(pane)
    }

    // MARK: - The switch

    func testOnInABundleAndOtherwiseOnlyWhenAsked() throws {
        func launcher(_ value: String?, _ executable: URL) -> DaemonLauncher? {
            var environment = ["CORTLAND_DAEMON_SOCKET": "/tmp/x.sock"]
            environment["CORTLAND_DAEMON_PANES"] = value
            return DaemonPty.launcher(environment: environment, executable: executable)
        }
        func executable(in directory: String, cortlandd: Bool = true) throws -> URL {
            let directory = root.appendingPathComponent(directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if cortlandd {
                try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: directory.appendingPathComponent("cortlandd").path)
            }
            return directory.appendingPathComponent("Cortland")
        }
        let bundled = try executable(in: "Cortland.app/Contents/MacOS")
        let without = try executable(in: "Without.app/Contents/MacOS", cortlandd: false)
        let built = try executable(in: ".build/debug")
        for on in [launcher(nil, bundled), launcher("", bundled), launcher("1", bundled), launcher("1", built)] {
            XCTAssertEqual(on?.socketPath, "/tmp/x.sock")
        }
        XCTAssertEqual(launcher(nil, bundled)?.binaryPath, bundled.deletingLastPathComponent().path + "/cortlandd")
        XCTAssertEqual(launcher("1", built)?.binaryPath, built.deletingLastPathComponent().path + "/cortlandd")
        for off in [launcher("0", bundled), launcher(nil, without), launcher(nil, built), launcher("", built), launcher("0", built)] {
            XCTAssertNil(off)
        }
    }

    func testATestNeverStartsWithTheRealDaemon() {
        for value in ["1", "0", ""] {
            XCTAssertNil(DaemonPty.initialLauncher(environment: ["CORTLAND_DAEMON_PANES": value]))
        }
        // The control: it's being a test that does it.
        XCTAssertNotNil(DaemonPty.launcher(environment: ["CORTLAND_DAEMON_PANES": "1"]))
    }

    func testSwitchedOffNoDaemonStarts() throws {
        DaemonPty.launcher = DaemonPty.launcher(environment: ["CORTLAND_DAEMON_SOCKET": socketPath, "CORTLAND_DAEMON_PANES": "0"])
        let pane = try pane(["/bin/cat"])
        XCTAssertTrue(pane.view.process.running, "started at once, in the app")
        pane.terminal.send(text: "hello\n")
        waitForText("hello\nhello", in: pane)
        XCTAssertEqual(parent(of: pane.terminal.shellProcessID), getpid())
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: (socketPath as NSString).deletingLastPathComponent))
    }

    // MARK: - Backpressure

    private static let floodBytes = 120_000_000
    private static let line = Array("0123456789abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ\n".utf8)

    /// Prints `bytes` bytes of `line` repeated, exactly as written, touches `done`, and exits 5.
    private func flood(_ bytes: Int) -> PtyProgram {
        let text = String(decoding: Self.line.dropLast(), as: UTF8.self)
        return PtyProgram(
            executable: "/bin/sh",
            args: ["-c", "stty -opost; yes '\(text)' | head -c \(bytes); touch '\(root.path)/done'; exit 5"],
            environment: ["PATH=/usr/bin:/bin"], execName: "sh", currentDirectory: root.path
        )
    }

    private var floodIsDone: Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent("done").path) }

    func testAFloodThroughASlowMainThreadLosesNothing() throws {
        try startDaemon()
        let pattern = (0..<(1 + 16 * 1024 / Self.line.count + 1)).flatMap { _ in Self.line }
        var count = 0, wrong = 0
        var exit: Int32??
        let pty = DaemonPty(
            launcher: try XCTUnwrap(DaemonPty.launcher),
            onOutput: { bytes in
                let at = count % Self.line.count
                // memcmp: elementsEqual takes most of the test's time in a debug build.
                let same = pattern[at..<(at + bytes.count)].withUnsafeBytes { expected in
                    bytes.withUnsafeBytes {
                        expected.count == $0.count && ($0.isEmpty || memcmp(expected.baseAddress!, $0.baseAddress!, $0.count) == 0)
                    }
                }
                if !same { wrong += 1 }
                count += bytes.count
            },
            onExit: { exit = .some($0) },
            onFailure: { reason, _ in XCTFail(reason) }
        )
        pty.start(flood(Self.floodBytes), size: winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0))
        waitUntil("output arrives") { count > 0 }
        Thread.sleep(forTimeInterval: 4)  // the main thread takes nothing
        XCTAssertFalse(floodIsDone, "the program waits for the pane")
        waitUntil("it all arrives", timeout: 180) { exit != nil }
        XCTAssertEqual(exit, .some(.some(5)))
        XCTAssertEqual(count, Self.floodBytes)
        XCTAssertEqual(wrong, 0)
    }

    func testControlCGetsThroughAFlood() throws {
        try startDaemon()
        let pane = try shPane()
        pane.terminal.send(text: "yes flooding\n")
        waitForText("flooding\nflooding", in: pane)
        Thread.sleep(forTimeInterval: 2)
        pane.terminal.send(key: "ctrl-c")
        pane.terminal.send(text: "echo after-''wards\n")
        // Reading a pane this full is slow, and holds up the main thread that takes the rest of the flood.
        waitForText("after-wards", in: pane, timeout: 60, every: 0.5)
        try assertInDaemon(pane)
    }

    private func floodClient(_ program: PtyProgram) throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        addTeardownBlock { client.close() }
        try client.hello()
        try client.send(.spawn(SpawnRequest(program: program.executable, args: program.args, cwd: program.currentDirectory,
                                            env: program.environment, replaceEnv: true, cols: 80, rows: 24)))
        return client
    }

    private func readToExit(_ client: DaemonTestClient, pause: (Int) -> Void = { _ in }) throws -> (bytes: Int, code: Int32) {
        var count = 0
        while true {
            switch try client.next() {
            case .output(let data):
                count += data.count
                pause(count)
            case .exited(let code): return (count, code)
            default: break
            }
        }
    }

    func testTheDaemonHoldsAFloodBackForASlowClient() throws {
        try startDaemon()
        let client = try floodClient(flood(Self.floodBytes))
        Thread.sleep(forTimeInterval: 4)
        XCTAssertFalse(floodIsDone, "the program waits for the client")
        var next = 0
        let (bytes, code) = try readToExit(client) { count in
            guard count >= next else { return }
            next += 10_000_000
            usleep(300_000)
        }
        XCTAssertEqual(bytes, Self.floodBytes)
        XCTAssertEqual(code, 5)
    }

    func testControlCReachesAProgramHeldBack() throws {
        try startDaemon()
        let client = try floodClient(PtyProgram(executable: "/bin/sh", args: ["-c", "trap 'echo interrupted; exit 3' INT; yes"],
                                                environment: ["PATH=/usr/bin:/bin"], execName: "sh", currentDirectory: "/"))
        Thread.sleep(forTimeInterval: 2)
        try client.send(.input(Data([3])))
        try client.output(containing: "interrupted")
        XCTAssertEqual(try readToExit(client).code, 3)
    }

    func testAHeldBackSessionRunsOnWhenItsClientGoes() throws {
        try startDaemon()
        let client = try floodClient(flood(30_000_000))
        Thread.sleep(forTimeInterval: 2)
        XCTAssertFalse(floodIsDone)
        client.close()
        waitUntil("it finishes, detached", timeout: 60) { self.floodIsDone }
        waitUntil("it exits") { (try? self.sessions())?.first?.exitCode == 5 }
    }

    /// Sizes that leave the program's last output in the PTY, the daemon or the
    /// socket when the daemon stops reading.
    func testAProgramThatEndsWhileHeldBackLosesNothing() throws {
        try startDaemon()
        let sizes = (0..<12).map { 1024 * 1024 + $0 * 4096 + $0 }
        let clients = try sizes.map { try floodClient(flood($0)) }
        Thread.sleep(forTimeInterval: 3)
        for (size, client) in zip(sizes, clients) {
            let (bytes, code) = try readToExit(client)
            XCTAssertEqual(bytes, size)
            XCTAssertEqual(code, 5)
        }
    }

    /// The Kill is in the socket, unread, when the daemon finds it can't write.
    func testAKillSentJustBeforeTheClientGoesIsHonoured() throws {
        try startDaemon()
        let daemon = try XCTUnwrap(self.daemon)
        for _ in 0..<10 {
            let client = try floodClient(PtyProgram(
                executable: "/bin/sh", args: ["-c", "while :; do echo tick; sleep 0.01; done"],
                environment: ["PATH=/usr/bin:/bin"], execName: "sh", currentDirectory: "/"
            ))
            try client.output(containing: "tick")
            kill(daemon.processIdentifier, SIGSTOP)
            usleep(50_000)  // there is output to write before the Kill is seen
            try client.send(.kill(sessionId: nil))
            client.close()
            kill(daemon.processIdentifier, SIGCONT)
        }
        waitUntilNoSessions()
    }
}

/// What nothing in a test has set: alone here, so the first use in this process
/// when run by itself.
@MainActor
final class DaemonStartingLauncherTests: XCTestCase {
    func testItIsNil() {
        XCTAssertNil(DaemonPty.launcher)
    }

    func testPanesShellsKeepNoHistory() throws {
        let pane = PaneModel()
        pane.createTerminalViewController(config: Config())
        defer { pane.shutdown() }
        let terminal = try XCTUnwrap(pane.terminalViewController)
        terminal.loadViewIfNeeded()
        terminal.view.setFrameSize(NSSize(width: 900, height: 600))
        terminal.view.layoutSubtreeIfNeeded()
        terminal.send(text: "echo \"history=${HISTFILE}=$(env | grep ^HISTFILE)=\" e''nd\n")
        func text() -> String {
            TerminalText.recentRead(terminal.recentReadSnapshot(since: nil), since: nil, lineLimit: nil).text
        }
        let deadline = Date() + 20
        while !text().contains("= end"), Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        // Empty in the environment too, for a bash run from here.
        XCTAssertTrue(text().contains("history==HISTFILE== end"), text())
    }
}

/// Accepts connections on a socket, handing each to `serve` on its own thread.
final class TestListener: @unchecked Sendable {
    let path: String
    private let fd: Int32

    init(_ path: String, serve: @escaping @Sendable (Int32) -> Void) throws {
        self.path = path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        self.fd = fd
        guard DaemonSocket.withAddress(path, { bind(fd, $0, $1) }) == 0, listen(fd, 16) == 0 else {
            throw DaemonTestError("cannot listen on \(path): \(String(cString: strerror(errno)))")
        }
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { serve(client) }
            }
        }
    }

    func stop() { close(fd) }
}

/// Passes a connection on to cortlandd, holding back everything after HelloAck
/// on its way to the client until `release`.
final class DaemonRelay: @unchecked Sendable {
    let path: String
    private let gate = DispatchSemaphore(value: 0)
    private var listener: TestListener!
    private let lock = NSLock()
    private var clients: [Int32] = []

    init(at path: String, to daemonPath: String) throws {
        self.path = path
        listener = try TestListener(path) { [gate, unowned self] client in
            guard let daemon = try? DaemonSocket.connect(daemonPath) else { return }
            self.lock.withLock { self.clients.append(client) }
            Thread.detachNewThread {
                Self.copy(from: client, to: daemon)
                shutdown(daemon, SHUT_WR)
            }
            var decoder = DaemonFrameDecoder()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var held = true
            reading: while true {
                let n = Darwin.read(daemon, &buffer, buffer.count)
                guard n > 0 else { break }
                decoder.append(Data(buffer[..<n]))
                while let frame = try? decoder.next() {
                    if held, frame.frameType != .helloAck {
                        gate.wait()
                        gate.signal()
                        held = false
                    }
                    guard let bytes = try? frame.encoded(), Self.write(bytes, to: client) else { break reading }
                }
            }
            shutdown(client, SHUT_RDWR)
        }
    }

    func release() { gate.signal() }

    /// Drops every connection, as when the app crashes.
    func cut() { lock.withLock { clients.forEach { shutdown($0, SHUT_RDWR) } } }

    func stop() {
        release()
        listener.stop()
    }

    static func copy(from: Int32, to: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = Darwin.read(from, &buffer, buffer.count)
            guard n > 0, write(Data(buffer[..<n]), to: to) else { return }
        }
    }

    private static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress! + done, bytes.count - done)
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
    }
}
