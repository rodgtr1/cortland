import CortlandDaemonProtocol
import Darwin
import XCTest
@testable import Cortland

/// Replacing the app's bundle while the cortlandd in it runs sessions.
@MainActor
final class DaemonUpdateTests: XCTestCase {
    private var root: URL!
    private var daemon: pid_t = 0
    private let files = FileManager.default

    private var app: URL { root.appendingPathComponent("Cortland.app") }
    private var update: URL { root.appendingPathComponent("update/Cortland.app") }

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/private/tmp/cortland-up-\(UUID().uuidString.prefix(8))")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try makeBundle(app)
        try makeBundle(update)
    }

    override func tearDown() async throws {
        if daemon > 0 {
            kill(daemon, SIGTERM)
            let deadline = Date() + 10
            while kill(daemon, 0) == 0, Date() < deadline { usleep(20_000) }
        }
        try? files.removeItem(at: root)
    }

    private func makeBundle(_ app: URL) throws {
        let directory = app.appendingPathComponent("Contents/MacOS")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.copyItem(at: Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd"),
                           to: directory.appendingPathComponent("cortlandd"))
    }

    /// As the app in the bundle connects, with nothing switched on.
    private func connect() throws -> (client: DaemonTestClient, startedPid: pid_t?) {
        let launcher = try XCTUnwrap(DaemonPty.launcher(
            environment: ["CORTLAND_DAEMON_SOCKET": root.appendingPathComponent("run/d.sock").path,
                          "HOME": root.path, "PATH": "/usr/bin:/bin"],
            executable: app.appendingPathComponent("Contents/MacOS/Cortland")
        ))
        let connection = try launcher.connect()
        let client = DaemonTestClient(fd: connection.fd)
        try client.hello()
        return (client, connection.startedPid)
    }

    private func spawn(_ id: String, _ client: DaemonTestClient) throws -> pid_t {
        try client.send(.spawn(SpawnRequest(sessionId: id, program: "/bin/sh",
                                            args: ["-c", "echo run-''ning; while read l; do echo got=$l; done"], cwd: "/",
                                            env: ["PATH=/usr/bin:/bin"], replaceEnv: true, cols: 80, rows: 24)))
        let reply = try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
        try client.output(containing: "run-ning")
        return pid_t(try XCTUnwrap(reply.pid))
    }

    private func checkReplacing(with replace: () throws -> Void) throws {
        let first = try connect()
        daemon = try XCTUnwrap(first.startedPid)
        let program = try spawn("old", first.client)
        first.client.close()  // the app quits

        let before = try files.attributesOfItem(atPath: app.path + "/Contents/MacOS/cortlandd")[.systemFileNumber] as? Int
        try replace()
        let after = try files.attributesOfItem(atPath: app.path + "/Contents/MacOS/cortlandd")[.systemFileNumber] as? Int
        XCTAssertNotEqual(before, after, "another file")

        let second = try connect()
        XCTAssertNil(second.startedPid, "the running daemon answers")
        XCTAssertEqual(kill(daemon, 0), 0)
        XCTAssertEqual(kill(program, 0), 0)
        try second.client.send(.list)
        let list = try second.client.next { if case .sessionList(let list) = $0 { return list.sessions } else { return nil } }
        XCTAssertEqual(list.map(\.sessionId), ["old"])
        XCTAssertEqual(list.first.map { pid_t($0.pid) }, program)

        try second.client.send(.attach(AttachRequest(sessionId: "old", cols: 80, rows: 24)))
        try second.client.output(containing: "run-ning")
        try second.client.send(.input(Data("hello\n".utf8)))
        try second.client.output(containing: "got=hello")

        let third = try connect()
        XCTAssertNil(third.startedPid)
        _ = try spawn("new", third.client)
    }

    /// Sparkle's SUFileManager swapItemAtURL, then it removes the old app.
    func testSparklesSwap() throws {
        try checkReplacing {
            XCTAssertEqual(renamex_np(update.path, app.path, UInt32(RENAME_SWAP)), 0)
            try files.removeItem(at: update)
        }
    }

    /// Sparkle when it can't swap: the old app moves out, the new one in.
    func testSparklesTwoMoves() throws {
        try checkReplacing {
            let old = root.appendingPathComponent("old.app")
            try files.moveItem(at: app, to: old)
            try files.moveItem(at: update, to: app)
            try files.removeItem(at: old)
        }
    }

    /// install.sh, and build-app.sh over an app run from build/.
    func testRemovingAndCopying() throws {
        try checkReplacing {
            try files.removeItem(at: app)
            try files.copyItem(at: update, to: app)
        }
    }
}
