import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import Darwin
import Foundation
import XCTest

/// cortlandd watches the screens of gated sessions no window shows, for a
/// question no hook reports: the real binary, with a stand-in agy that draws
/// what the test puts in a file.
final class AgyMenuDaemonTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var controlSocketPath: String!
    private var configPath: String!
    private var screenFile: URL!
    private var processes: [Process] = []
    private var clients: [DaemonTestClient] = []
    private let pane = "22222222-3333-4444-8555-666666666666"

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cortlandd-agy-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
        controlSocketPath = root.appendingPathComponent("run/c.sock").path
        configPath = root.appendingPathComponent("config.toml").path
        screenFile = root.appendingPathComponent("screen")
        try "[approval]\nmode = \"ask\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        if let client = try? connect() {
            try? client.send(.killAll)
            _ = try? client.next()
        }
        clients.forEach { $0.close() }
        clients = []
        for process in processes where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        processes = []
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private func startDaemon(takeover: Bool = false) throws {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd")
        process.arguments = ["--socket", socketPath, "--control-socket", controlSocketPath, "--config", configPath]
            + (takeover ? ["--takeover"] : [])
        process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "CORTLAND_DAEMON_BUILD_ID": takeover ? "two" : "one"]
        process.currentDirectoryURL = root
        process.standardError = FileHandle.nullDevice
        let old = processes.last
        try process.run()
        processes.append(process)
        try waitUntil("cortlandd listens") {
            (!takeover || old?.isRunning == false) && DaemonSocket.isControlSocketAlive(self.socketPath)
                && DaemonSocket.isControlSocketAlive(self.controlSocketPath)
        }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(20_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    private func connect() throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        clients.append(client)
        try client.hello()
        return client
    }

    private func attachWindow() throws -> DaemonTestClient {
        let client = try connect()
        try client.send(.windowAttach(WindowAttachRequest(controlSocketPath: controlSocketPath, configPath: configPath)))
        _ = try client.next { if case .windowAttachAck = $0 { return true } else { return nil } }
        return client
    }

    /// A tall pane, mostly empty below what agy draws.
    private func startAgent() throws {
        try draw("")
        let script = root.appendingPathComponent("agy.py")
        try #"""
        import sys, time
        last = None
        while True:
            now = open(sys.argv[1]).read()
            if now != last:
                sys.stdout.write("\033[2J\033[H" + now)
                sys.stdout.flush()
                last = now
                open(sys.argv[1] + ".drawn", "w").write(now)
            time.sleep(0.02)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let client = try connect()
        try client.send(.spawn(SpawnRequest(
            sessionId: "agy", program: "/usr/bin/python3", args: [script.path, screenFile.path], cwd: root.path,
            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "TERM=xterm", "PYTHONIOENCODING=utf-8", "PYTHONUTF8=1"],
            replaceEnv: true, cols: 100, rows: 50, meta: ["paneId": .string(pane)])))
        let reply = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        XCTAssertTrue(reply.ok, reply.error ?? "")
        client.close()
        try draw("? for shortcuts")
    }

    private func draw(_ text: String) throws {
        try text.write(to: screenFile, atomically: true, encoding: .utf8)
        guard !text.isEmpty else { return }
        try waitUntil("it's drawn") {
            (try? String(contentsOf: URL(fileURLWithPath: self.screenFile.path + ".drawn"), encoding: .utf8)) == text
        }
        usleep(100_000)
    }

    private func control(_ request: [String: Any], timeout: Int = 15) throws -> [String: Any] {
        let fd = try DaemonSocket.connect(controlSocketPath)
        defer { Darwin.close(fd) }
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(UInt8(ascii: "\n"))
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !buffer.contains(UInt8(ascii: "\n")) {
            let n = Darwin.read(fd, &chunk, chunk.count)
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[..<n])
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: buffer) as? [String: Any])
    }

    private func report(_ status: String) throws {
        let reply = try control(["action": "agent_status", "pane_id": pane, "status": status, "protocol_version": 2])
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
    }

    private func press(_ key: String) throws {
        let reply = try control(["action": "pane_send_key", "pane_id": pane, "key": key])
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
    }

    private func state() throws -> AgentStateSnapshot {
        let client = try connect()
        defer { client.close() }
        try client.send(.list)
        let list = try client.next { if case .sessionList(let list) = $0 { return list.sessions } else { return nil } }
        return try XCTUnwrap(list.first { $0.sessionId == "agy" }?.agentState)
    }

    private func waitFor(_ wanted: String) throws { try waitUntil("it's \(wanted)") { try self.state().state == wanted } }

    /// Longer than it takes to look at the screen again.
    private func assertStays(_ wanted: String, line: UInt = #line) throws {
        usleep(2_000_000)
        XCTAssertEqual(try state().state, wanted, line: line)
    }

    // MARK: - Tests

    func testAMenuWithNoWindowNeedsYouAndItsWaitersHear() throws {
        try startDaemon()
        try startAgent()
        try report("gated")
        try assertStays("working")

        try draw(AgyMenu.fourChoices)
        let waited = try control(["action": "wait_agent_status", "pane_id": pane, "status": "ready", "timeout_ms": 10_000])
        XCTAssertEqual((waited["result"] as? [String: Any])?["matched"] as? Bool, true, "\(waited)")
        for other in ["busy", "gated"] {
            try report(other)
            XCTAssertEqual(try state().state, "ready", other)
        }
        // An arrow moves the selection; Enter answers, and the next menu is seen.
        try press("down")
        XCTAssertEqual(try state().state, "ready")
        try press("enter")
        XCTAssertEqual(try state().state, "working")
        try waitFor("ready")
        try press("enter")
        try draw(AgyMenu.gone)
        try assertStays("working")
        try report("done")
        XCTAssertEqual(try state().state, "done")
        try draw(AgyMenu.read)
        try assertStays("done")
    }

    /// Codex's reviewer hands it on: its prompt's text may stay a little once answered.
    func testAnAnsweredPromptThatStaysOnScreenIsntANewOne() throws {
        try startDaemon()
        try startAgent()
        try report("gated")
        try draw("Allow command?")
        try waitFor("ready")
        try press("enter")
        try assertStays("working")
        try draw("Working")
        usleep(2_000_000)
        try draw("Allow command?")
        try waitFor("ready")
    }

    func testTheWindowWatchesWhatItShowsAndCortlanddTheRest() throws {
        try startDaemon()
        try startAgent()
        let window = try attachWindow()
        try report("gated")
        let shown = try connect()
        try shown.send(.attach(AttachRequest(sessionId: "agy", cols: 100, rows: 50)))
        let attached = try shown.next { if case .attached(let reply) = $0 { return reply } else { return nil } }
        XCTAssertEqual(attached.agentState?.gated, true, "the window takes up the watch")

        // The window's to see, and it says so: twice, as one tool can ask twice.
        try draw(AgyMenu.read)
        try assertStays("working")
        for _ in 0..<2 {
            try window.send(.windowUpdate(["kind": .string("gated_escalation"), "paneId": .string(pane)]))
            try waitFor("ready")
            try report("busy")
            XCTAssertEqual(try state().state, "ready", "another tool's, with the menu open")
            XCTAssertEqual(try state().gated, true)
            try shown.send(.input(Data("\r".utf8)))
            try waitFor("working")
        }

        // It goes with a menu open: cortlandd looks.
        shown.close()
        window.close()
        try waitFor("ready")
        // And one that comes back finds it so.
        let again = try connect()
        try again.send(.attach(AttachRequest(sessionId: "agy", cols: 100, rows: 50)))
        let back = try again.next { if case .attached(let reply) = $0 { return reply } else { return nil } }
        XCTAssertEqual(back.agentState?.state, "ready")
        XCTAssertEqual(back.agentState?.gated, true)
    }

    func testTheWatchGoesOnAfterCortlandUpdates() throws {
        try startDaemon()
        try startAgent()
        try report("gated")
        try startDaemon(takeover: true)
        XCTAssertEqual(try state().state, "working")
        try draw(AgyMenu.read)
        try waitFor("ready")
        // With the menu open, too.
        try report("busy")
        XCTAssertEqual(try state().state, "ready")
    }
}
