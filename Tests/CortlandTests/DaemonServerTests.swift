import XCTest
import CortlandDaemonProtocol

/// Runs the real cortlandd binary on a temporary socket.
final class DaemonServerTests: XCTestCase {
    private var root: URL!
    private var socketPath: String!
    private var daemon: Process?
    private var clients: [DaemonTestClient] = []

    private static var binary: URL {
        Bundle(for: DaemonServerTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd")
    }

    override func setUpWithError() throws {
        // Straight under /tmp: the per-user temporary directory nearly fills sun_path.
        root = URL(fileURLWithPath: "/tmp/cortlandd-test-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        socketPath = root.appendingPathComponent("run/d.sock").path
    }

    override func tearDown() {
        clients.forEach { $0.close() }
        clients = []
        if let daemon, daemon.isRunning {
            daemon.terminate()
            daemon.waitUntilExit()
        }
        daemon = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    /// HOME keeps the daemon's log out of the real ~/Library/Logs.
    private func daemonEnvironment(_ extra: [String: String] = [:]) -> [String: String] {
        ["HOME": root.path, "PATH": "/usr/bin:/bin"].merging(extra) { $1 }
    }

    private func startDaemon(_ arguments: [String] = [], environment: [String: String] = [:]) throws {
        let process = Process()
        process.executableURL = Self.binary
        process.arguments = ["--socket", socketPath] + arguments
        process.environment = daemonEnvironment(environment)
        process.standardError = FileHandle.nullDevice
        try process.run()
        daemon = process
        try waitUntil("the daemon listens") { (try? DaemonSocket.connect(self.socketPath)).map { Darwin.close($0) } != nil }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () throws -> Bool) throws {
        let deadline = Date() + timeout
        while Date() < deadline {
            if try condition() { return }
            usleep(20_000)
        }
        throw DaemonTestError("timed out waiting until \(what)")
    }

    /// A connection that has not said Hello.
    private func rawClient() throws -> DaemonTestClient {
        let client = DaemonTestClient(fd: try DaemonSocket.connect(socketPath))
        clients.append(client)
        return client
    }

    private func client() throws -> DaemonTestClient {
        let client = try rawClient()
        try client.hello()
        return client
    }

    private func spawn(_ client: DaemonTestClient, _ program: String = "/bin/sh", _ args: [String] = [],
                       id: String? = nil, meta: [String: JSONValue]? = nil) throws -> SpawnedReply {
        try client.send(.spawn(SpawnRequest(sessionId: id, program: program, args: args, cwd: root.path,
                                            env: ["PATH=/usr/bin:/bin", "HOME=\(root.path)", "PS1=ready$ ", "TERM=xterm"],
                                            replaceEnv: true, cols: 80, rows: 24, meta: meta)))
        return try client.next { if case .spawned(let reply) = $0 { return reply } else { return nil } }
    }

    /// A /bin/sh session at its prompt.
    private func spawnShell(_ client: DaemonTestClient, id: String) throws {
        XCTAssertTrue(try spawn(client, id: id).ok)
        try client.output(containing: "ready$ ")
    }

    private func type(_ text: String, _ client: DaemonTestClient) throws {
        try client.send(.input(Data(text.utf8)))
    }

    private func attach(_ client: DaemonTestClient, _ id: String, cols: Int? = 80, rows: Int? = 24,
                        replay: Bool? = nil) throws -> AttachedReply {
        try client.send(.attach(AttachRequest(sessionId: id, cols: cols, rows: rows, replay: replay)))
        return try client.next { if case .attached(let reply) = $0 { return reply } else { return nil } }
    }

    /// Everything output before ReplayDone.
    private func replay(_ client: DaemonTestClient) throws -> Data {
        var out = Data()
        while true {
            switch try client.next() {
            case .output(let bytes):
                XCTAssertLessThanOrEqual(bytes.count, DaemonProtocol.replayChunkSize)
                out.append(bytes)
            case .replayDone: return out
            case let other: throw DaemonTestError("unexpected during replay: \(other)")
            }
        }
    }

    private func list(_ client: DaemonTestClient) throws -> [SessionInfo] {
        try client.send(.list)
        return try client.next { if case .sessionList(let list) = $0 { return list.sessions } else { return nil } }
    }

    private func session(_ id: String, _ client: DaemonTestClient) throws -> SessionInfo? {
        try list(client).first { $0.sessionId == id }
    }

    private func ack(_ client: DaemonTestClient) throws -> AckReply {
        try client.next { if case .ack(let reply) = $0 { return reply } else { return nil } }
    }

    private func exitCode(_ client: DaemonTestClient) throws -> Int32 {
        try client.next { if case .exited(let code) = $0 { return code } else { return nil } }
    }

    private func mode(_ path: String) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
    }

    // MARK: - Hello and the socket

    func testHelloIsAcceptedForEverySupportedVersion() throws {
        try startDaemon()
        for version in DaemonProtocol.minProtocolVersion...DaemonProtocol.protocolVersion {
            let client = try rawClient()
            try client.send(.hello(version: version))
            guard case .helloAck(let ack) = try client.next() else { return XCTFail("expected HelloAck") }
            XCTAssertTrue(ack.ok)
            XCTAssertEqual(ack.serverVersion, DaemonProtocol.protocolVersion)
        }
    }

    func testHelloRejectsOtherVersionsAndCloses() throws {
        try startDaemon()
        for version in [0, DaemonProtocol.protocolVersion + 1] {
            let client = try rawClient()
            try client.send(.hello(version: version))
            guard case .helloAck(let ack) = try client.next() else { return XCTFail("expected HelloAck") }
            XCTAssertFalse(ack.ok)
            XCTAssertEqual(ack.error, "protocol version mismatch: client v\(version), cortlandd v2")
            XCTAssertTrue(try client.isClosedByServer())
        }
    }

    func testHelloMustComeFirst() throws {
        try startDaemon()
        let client = try rawClient()
        try client.send(.list)
        XCTAssertEqual(try client.next(), .error("handshake required"))
        XCTAssertTrue(try client.isClosedByServer())
    }

    func testSocketAndItsDirectoryArePrivate() throws {
        try startDaemon()
        XCTAssertEqual(try mode(socketPath), 0o600)
        XCTAssertEqual(try mode((socketPath as NSString).deletingLastPathComponent), 0o700)
    }

    func testRefusesADirectoryOthersCanWrite() throws {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        chmod(dir, 0o777)
        let process = Process()
        process.executableURL = Self.binary
        process.arguments = ["--socket", socketPath]
        process.environment = daemonEnvironment()
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
    }

    func testASecondDaemonLeavesTheFirstAlone() throws {
        try startDaemon()
        let client = try client()
        try spawnShell(client, id: "s")
        let second = Process()
        second.executableURL = Self.binary
        second.arguments = ["--socket", socketPath]
        second.environment = daemonEnvironment()
        second.standardError = FileHandle.nullDevice
        try second.run()
        second.waitUntilExit()
        XCTAssertEqual(second.terminationStatus, 1)
        XCTAssertNotNil(try session("s", try self.client()))
    }

    func testAStaleSocketIsReplaced() throws {
        try startDaemon()
        kill(try XCTUnwrap(daemon).processIdentifier, SIGKILL)
        daemon?.waitUntilExit()
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))
        try startDaemon()
        _ = try client()
    }

    // MARK: - Spawn, input, output

    func testSpawnInputOutput() throws {
        try startDaemon()
        let client = try client()
        let reply = try spawn(client)
        XCTAssertTrue(reply.ok)
        XCTAssertFalse(try XCTUnwrap(reply.sessionId).isEmpty, "an id is generated when none is sent")
        XCTAssertGreaterThan(try XCTUnwrap(reply.pid), 0)
        try client.output(containing: "ready$ ")
        // The quotes keep the echoed command line from matching.
        try type("echo h''i-there\n", client)
        try client.output(containing: "hi-there")
    }

    /// Not with /bin/sh: bash claims a controlling terminal by itself when it has none.
    func testTheChildHasAControllingTerminal() throws {
        try startDaemon()
        let client = try client()
        let perl = #"open(T, ">/dev/tty") or die "no tty: $!"; syswrite T, "tty-ok\n"; sleep 60"#
        let pid = try spawn(client, "/usr/bin/perl", ["-e", perl], id: "s").pid
        try client.output(containing: "tty-ok")
        XCTAssertEqual(try session("s", client)?.foregroundPid, pid)
    }

    func testControlCInterruptsTheForegroundProgram() throws {
        try startDaemon()
        let client = try client()
        XCTAssertTrue(try spawn(client, "/bin/sleep", ["60"], id: "s").ok)
        // Until it has started, the interrupt would reach the daemon's fork of itself.
        try waitUntil("sleep runs") { try self.session("s", client)?.foregroundName == "sleep" }
        try type("\u{03}", client)
        XCTAssertEqual(try exitCode(client), -1)
    }

    func testMetaCwdAndAUsedSessionId() throws {
        try startDaemon()
        let client = try client()
        XCTAssertEqual(try spawn(client, id: "s", meta: ["paneId": .string("p1")]).sessionId, "s")
        try client.output(containing: "ready$ ")  // in its directory
        let info = try XCTUnwrap(try session("s", client))
        XCTAssertEqual(info.meta, ["paneId": .string("p1")])
        XCTAssertEqual(info.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }, root.lastPathComponent)
        XCTAssertTrue(info.attached)

        let second = try spawn(client, id: "s")
        XCTAssertTrue(second.ok)
        XCTAssertNotEqual(second.sessionId, "s")
        XCTAssertEqual(try session("s", client)?.attached, false, "spawning detaches the connection's previous session")
    }

    func testAProgramThatCannotRunExits127() throws {
        try startDaemon()
        let client = try client()
        XCTAssertTrue(try spawn(client, "/nonexistent/program").ok)
        XCTAssertEqual(try exitCode(client), 127)
    }

    func testTheChildInheritsNoDescriptorsOrIgnoredSignals() throws {
        try startDaemon()
        let client = try client()
        XCTAssertTrue(try spawn(client, id: "other").ok)
        let perl = #"opendir(D, "/dev/fd"); my @f = grep { /^\d+$/ && $_ > 2 && -e "/dev/fd/$_" } readdir D; "#
            + #"print "fds=", scalar(@f), " sig=", join(",", map { $SIG{$_} // "default" } qw(HUP PIPE TERM INT)), " end\n""#
        XCTAssertTrue(try spawn(client, "/usr/bin/perl", ["-e", perl]).ok)
        let text = try client.output(containing: " end")
        XCTAssertTrue(text.contains("sig=default,default,default,default"), text)
        // Only perl's own handle on /dev/fd and its -e script's.
        let count = try XCTUnwrap(text.range(of: #"fds=\d+"#, options: .regularExpression).map { Int(text[$0].dropFirst(4))! })
        XCTAssertLessThanOrEqual(count, 2, text)
    }

    /// A pipe another thread is making isn't close-on-exec yet. Here the daemon
    /// starts with such a descriptor, its 7.
    func testTheChildInheritsNoDescriptorThatIsNotCloseOnExec() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"exec 7</dev/null; exec "$0" "$@""#, Self.binary.path, "--socket", socketPath]
        process.environment = daemonEnvironment()
        process.standardError = FileHandle.nullDevice
        try process.run()
        daemon = process
        try waitUntil("the daemon listens") { (try? DaemonSocket.connect(self.socketPath)).map { Darwin.close($0) } != nil }
        let client = try client()
        XCTAssertTrue(try spawn(client, "/bin/sh", ["-c", "[ -e /dev/fd/7 ] && echo has 7 end || echo closed end"]).ok)
        let text = try client.output(containing: " end")
        XCTAssertTrue(text.contains("closed end"), text)
    }

    func testResizeReachesTheChild() throws {
        try startDaemon()
        let client = try client()
        try spawnShell(client, id: "s")
        try client.send(.resize(TerminalSize(cols: 123, rows: 45)))
        try type("stty size\n", client)
        try client.output(containing: "45 123")
    }

    // MARK: - Detach, reattach, replay

    func testReattachReplaysWhatWasWrittenWhileDetached() throws {
        try startDaemon()
        let first = try client()
        try spawnShell(first, id: "s")
        try type("sleep 0.5; echo while-''detached\n", first)
        first.close()

        let second = try client()
        try waitUntil("the output arrives detached") {
            let reply = try self.attach(second, "s")
            XCTAssertTrue(reply.ok)
            XCTAssertEqual(reply.exited, false)
            let replay = try self.replay(second)
            XCTAssertEqual(replay.count, reply.replayBytes)
            XCTAssertNotEqual(replay.first, 0x18, "nothing was dropped, so there is no CAN")
            return String(decoding: replay, as: UTF8.self).contains("while-detached")
        }
        try type("echo live-''again\n", second)
        try second.output(containing: "live-again")
    }

    func testAttachWithoutReplay() throws {
        try startDaemon()
        let client = try client()
        try spawnShell(client, id: "s")
        XCTAssertEqual(try attach(client, "s", replay: false).replayBytes, 0)
        XCTAssertEqual(try replay(client), Data())
    }

    func testAttachToAnUnknownSession() throws {
        try startDaemon()
        XCTAssertEqual(try attach(try client(), "nope"), AttachedReply(ok: false, error: "session not found"))
    }

    func testLargeReplayArrivesWhole() throws {
        try startDaemon()
        let first = try client()
        XCTAssertTrue(try spawn(first, "/usr/bin/perl", ["-e", #"$|=1; print "x" x 3000000; print "END"; sleep 60"#], id: "s").ok)
        try first.output(containing: "END")
        first.close()
        let second = try client()
        let reply = try attach(second, "s")
        // Let the daemon fill the socket buffer and queue the rest.
        usleep(200_000)
        let bytes = try replay(second)
        XCTAssertEqual(bytes.count, 3_000_003)
        XCTAssertEqual(reply.replayBytes, 3_000_003)
    }

    func testAWrappedRingStartsWithCANAndNoContinuationBytes() throws {
        try startDaemon(["--replay-bytes", "1001"])
        let client = try client()
        // 2000 two-byte characters: the newest 1001 bytes start mid-character.
        XCTAssertTrue(try spawn(client, "/usr/bin/perl", ["-e", #"$|=1; print "\xc3\xa9" x 2000; sleep 60"#], id: "s").ok)
        var received = 0
        while received < 4000 {
            received += try client.next { if case .output(let b) = $0 { return b.count } else { return nil } }
        }
        XCTAssertEqual(try session("s", client)?.replayBytes, 1001)
        let reply = try attach(client, "s")
        let expected = Data([0x18]) + Data(String(repeating: "é", count: 500).utf8)
        XCTAssertEqual(try replay(client), expected)
        XCTAssertEqual(reply.replayBytes, expected.count)
    }

    func testReplayCapacityFromTheEnvironment() throws {
        try startDaemon(environment: ["CORTLAND_DAEMON_REPLAY_BYTES": "10"])
        let client = try client()
        XCTAssertTrue(try spawn(client, "/bin/sh", ["-c", "printf 0123456789abcdef; sleep 60"], id: "s").ok)
        try client.output(containing: "abcdef")
        _ = try attach(client, "s")
        XCTAssertEqual(try replay(client), Data([0x18]) + Data("6789abcdef".utf8))
    }

    func testAttachAtTheSameSizeStillSignalsTheChild() throws {
        try startDaemon()
        let client = try client()
        let script = "trap 'echo winched' WINCH; echo started; while :; do sleep 0.1; done"
        XCTAssertTrue(try spawn(client, "/bin/sh", ["-c", script], id: "s").ok)
        try client.output(containing: "started")
        _ = try attach(client, "s", cols: nil, rows: nil)
        _ = try replay(client)
        try client.output(containing: "winched")
    }

    func testANewAttachReplacesTheOldOne() throws {
        try startDaemon()
        let old = try client()
        try spawnShell(old, id: "s")
        let new = try client()
        _ = try attach(new, "s")
        _ = try replay(new)
        // The old connection's input is ignored, and it hears no more output.
        try type("echo from-''old\n", old)
        XCTAssertEqual(try list(old).count, 1)
        try type("echo from-''new\n", new)
        let text = try new.output(containing: "from-new")
        XCTAssertFalse(text.contains("old"), text)
        try old.send(.list)
        guard case .sessionList = try old.next() else { return XCTFail("the old connection got output") }
        // Its closing doesn't detach the new one.
        old.close()
        try type("echo still-''here\n", new)
        try new.output(containing: "still-here")
    }

    // MARK: - Kill

    func testKillTheAttachedSession() throws {
        try startDaemon()
        let client = try client()
        let pid = pid_t(try XCTUnwrap(try spawn(client, id: "s").pid))
        try client.send(.kill(sessionId: nil))
        XCTAssertEqual(try ack(client), AckReply(ok: true, killed: 1))
        XCTAssertEqual(try list(client), [])
        try waitUntil("the shell is gone") { kill(pid, 0) != 0 }
        try client.send(.kill(sessionId: nil))
        XCTAssertEqual(try ack(client), AckReply(ok: true, killed: 0))
    }

    /// A window closing a pane sends Kill and hangs up, often before the Ack
    /// comes back, so both can reach cortlandd in one read. The Kill still
    /// counts (Linux's killThenHangUpInOneReadStillKills).
    func testKillThenHangUpInOneReadStillKills() throws {
        try startDaemon()
        let owner = try client()
        let pid = pid_t(try XCTUnwrap(try spawn(owner, "/bin/sh", ["-c", "exec sleep 60"], id: "s").pid))
        let closer = try client()
        // Stopped, cortlandd reads nothing until the Kill and the hang-up are both in.
        let daemonPID = try XCTUnwrap(daemon).processIdentifier
        XCTAssertEqual(kill(daemonPID, SIGSTOP), 0)
        var resumed = false
        defer { if !resumed { kill(daemonPID, SIGCONT) } }
        try closer.send(.kill(sessionId: "s"))
        closer.close()
        XCTAssertEqual(kill(daemonPID, SIGCONT), 0)
        resumed = true

        try waitUntil("the session is gone") { try self.list(owner).isEmpty }
        try waitUntil("its process is gone") { kill(pid, 0) != 0 }
    }

    func testKillByIdEndsAProcessThatIgnoresHangup() throws {
        try startDaemon()
        let owner = try client()
        let reply = try spawn(owner, "/bin/sh", ["-c", "trap '' HUP; echo armed; while :; do sleep 0.1; done"], id: "s")
        try owner.output(containing: "armed")
        owner.close()
        let other = try client()
        try other.send(.kill(sessionId: "s"))
        XCTAssertEqual(try ack(other), AckReply(ok: true, killed: 1))
        let pid = pid_t(try XCTUnwrap(reply.pid))
        try waitUntil("the process is gone") { kill(pid, 0) != 0 }
    }

    /// The shell gets time to end its background jobs, which no one else will.
    func testKillWaitsForAShellToEndItsJobs() throws {
        try startDaemon()
        let client = try client()
        let script = "set -m; sleep 300 & job=$!; trap 'sleep 0.5; kill $job; exit' HUP; echo job=$job=; "
            + "while :; do sleep 0.05; done"
        let shell = pid_t(try XCTUnwrap(try spawn(client, "/bin/bash", ["-c", script], id: "s").pid))
        let text = try client.output(containing: "=\r\n")
        let job = try XCTUnwrap(pid_t(text.split(separator: "=")[1]))
        addTeardownBlock { kill(job, SIGKILL) }
        try client.send(.kill(sessionId: nil))
        XCTAssertEqual(try ack(client), AckReply(ok: true, killed: 1))
        XCTAssertEqual(try list(client), [], "gone to clients at once")
        XCTAssertFalse(try attach(client, "s").ok)
        try waitUntil("the job is gone") { kill(job, 0) != 0 }
        try waitUntil("the shell is gone") { kill(shell, 0) != 0 }
    }

    func testKillAll() throws {
        try startDaemon()
        let client = try client()
        let pids = try (0..<3).map { _ in pid_t(try XCTUnwrap(try spawn(client).pid)) }
        try client.send(.killAll)
        XCTAssertEqual(try ack(client), AckReply(ok: true, killed: 3))
        XCTAssertEqual(try list(client), [])
        try waitUntil("the shells are gone") { pids.allSatisfy { kill($0, 0) != 0 } }
    }

    func testStoppingTheDaemonEndsItsSessions() throws {
        try startDaemon()
        let pid = pid_t(try XCTUnwrap(try spawn(try client()).pid))
        daemon?.terminate()
        daemon?.waitUntilExit()
        XCTAssertNotEqual(kill(pid, 0), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
    }

    // MARK: - Programs that ignore the hangup

    private func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

    /// Runs perl `code` in the foreground of an interactive zsh, and returns its pid.
    /// The code prints it, as `pid=N=`.
    private func runInFront(_ code: String, _ client: DaemonTestClient, id: String) throws -> (shell: pid_t, perl: pid_t) {
        let shell = pid_t(try XCTUnwrap(try spawn(client, "/bin/zsh", ["-f"], id: id).pid))
        try client.output(containing: "ready$ ")
        try type("perl -e '\(code)'\n", client)
        let perl = try printedPid(try client.output(containing: "=\r\n"))
        try waitUntil("perl is in the foreground") { try self.session(id, client)?.foregroundPid == Int(perl) }
        return (shell, perl)
    }

    private func printedPid(_ text: String) throws -> pid_t {
        let match = try XCTUnwrap(text.range(of: #"pid=\d+="#, options: .regularExpression), text)
        let pid = try XCTUnwrap(pid_t(text[match].dropFirst(4).dropLast()))
        addTeardownBlock { kill(pid, SIGKILL) }
        return pid
    }

    private static let ignoresHangup = #"$SIG{HUP} = "IGNORE"; $| = 1; print "pid=$$=\n"; sleep 60 while 1"#

    /// The shell exits at once, and the program in front of it doesn't.
    func testKillEndsAForegroundProgramThatIgnoresHangup() throws {
        try startDaemon()
        let client = try client()
        let one = try runInFront(Self.ignoresHangup, client, id: "one")
        try client.send(.kill(sessionId: nil))
        _ = try ack(client)
        try waitUntil("the shell is gone") { self.isGone(one.shell) }
        XCTAssertFalse(isGone(one.perl), "it gets the grace period")
        let two = try runInFront(Self.ignoresHangup, client, id: "two")
        // No shell of its own group: the program that leads the session exits first.
        let script = #"perl -e '\#(Self.ignoresHangup)'; :"#
        let three = pid_t(try XCTUnwrap(try spawn(client, "/bin/sh", ["-c", script], id: "three").pid))
        let threePerl = try printedPid(try client.output(containing: "=\r\n"))
        try client.send(.killAll)
        _ = try ack(client)
        try waitUntil("the shells are gone") { self.isGone(two.shell) && self.isGone(three) }
        try waitUntil("the programs are gone") { [one.perl, two.perl, threePerl].allSatisfy(self.isGone) }
    }

    func testStoppingTheDaemonEndsAForegroundProgramThatIgnoresHangup() throws {
        try startDaemon()
        let (_, perl) = try runInFront(Self.ignoresHangup, try client(), id: "s")
        daemon?.terminate()
        daemon?.waitUntilExit()
        try waitUntil("the program is gone", timeout: 1) { self.isGone(perl) }
    }

    func testAStoppedProgramActsOnTheHangup() throws {
        try startDaemon()
        let client = try client()
        let code = #"$SIG{HUP} = sub { open F, ">", "hung-up"; close F; exit }; $| = 1; print "pid=$$=\n"; sleep 60 while 1"#
        XCTAssertTrue(try spawn(client, "/usr/bin/perl", ["-e", code], id: "s").ok)
        let pid = try printedPid(try client.output(containing: "=\r\n"))
        kill(pid, SIGSTOP)
        try client.send(.kill(sessionId: nil))
        _ = try ack(client)
        try waitUntil("it is gone") { self.isGone(pid) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("hung-up").path))
    }

    func testABackgroundJobThatIgnoresHangupSurvivesAKill() throws {
        try startDaemon(["--idle-timeout", "1000"])
        let client = try client()
        let shell = pid_t(try XCTUnwrap(try spawn(client, "/bin/zsh", ["-f"], id: "s").pid))
        try client.output(containing: "ready$ ")
        try type("nohup sleep 60 >/dev/null 2>&1 &!\necho \"pid=$!=\"\n", client)
        let job = try printedPid(try client.output(containing: "=\r\n"))
        let (_, perl) = try runInFront(Self.ignoresHangup, client, id: "front")
        try client.send(.killAll)
        _ = try ack(client)
        client.close()
        try waitUntil("the shell is gone") { self.isGone(shell) }
        // It exits once it is done with both sessions.
        try waitUntil("the daemon exits") { self.daemon?.isRunning == false }
        XCTAssertTrue(isGone(perl))
        XCTAssertFalse(isGone(job))
    }

    /// The daemon is idle, and exits a second later, without the grace period.
    func testANormalCloseIsPrompt() throws {
        try startDaemon(["--idle-timeout", "1000"])
        let client = try client()
        XCTAssertTrue(try spawn(client, "/bin/zsh", ["-f"], id: "s").ok)
        try client.output(containing: "ready$ ")
        try type("sleep 60\n", client)
        try waitUntil("sleep is in the foreground") { try self.session("s", client)?.foregroundName == "sleep" }
        let start = Date()
        try client.send(.kill(sessionId: nil))
        _ = try ack(client)
        client.close()
        try waitUntil("the daemon exits") { self.daemon?.isRunning == false }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.8)
    }

    // MARK: - A client that is gone

    /// The daemon finds it can't write to the first client, then gets the second's
    /// Attach, then reads the first's Kill.
    func testAGoneClientsKillSparesASessionAnotherHasTaken() throws {
        try startDaemon()
        let pid = try XCTUnwrap(daemon).processIdentifier
        for id in ["a", "b", "c"] {
            let first = try client()
            XCTAssertTrue(try spawn(first, "/bin/sh", ["-c", "while :; do echo tick; sleep 0.01; done"], id: id).ok)
            try first.output(containing: "tick")
            let second = try client()
            kill(pid, SIGSTOP)
            usleep(100_000)  // there is output to write
            try second.send(.attach(AttachRequest(sessionId: id, cols: 80, rows: 24)))
            usleep(20_000)
            try first.send(.kill(sessionId: nil))
            first.close()
            kill(pid, SIGCONT)
            let reply: AttachedReply = try second.next { if case .attached(let reply) = $0 { return reply } else { return nil } }
            XCTAssertTrue(reply.ok)
            usleep(100_000)
            XCTAssertNotNil(try session(id, try client()), id)
        }
    }

    // MARK: - Exit and retention

    func testChildExitSendsTheCodeAfterItsLastOutput() throws {
        try startDaemon()
        let client = try client()
        XCTAssertTrue(try spawn(client, "/bin/sh", ["-c", "echo last-words; exit 7"], id: "s").ok)
        try client.output(containing: "last-words")
        XCTAssertEqual(try exitCode(client), 7)
        XCTAssertEqual(try list(client), [])
    }

    func testImmediateExitsAreAllReported() throws {
        try startDaemon()
        let client = try client()
        for _ in 0..<20 {
            XCTAssertTrue(try spawn(client, "/usr/bin/false").ok)
            XCTAssertEqual(try exitCode(client), 1)
        }
        XCTAssertEqual(try list(client), [])
    }

    func testDeathByASignalIsMinusOne() throws {
        try startDaemon()
        let client = try client()
        XCTAssertTrue(try spawn(client, "/bin/sh", ["-c", "kill -9 $$"]).ok)
        XCTAssertEqual(try exitCode(client), -1)
    }

    /// Spawns a session that exits with `code` once its client has gone, and waits for that.
    private func exitDetached(id: String, code: Int, observer: DaemonTestClient) throws {
        let owner = try client()
        try spawnShell(owner, id: id)
        try type("sleep 0.3; echo bye-''bye; exit \(code)\n", owner)
        owner.close()
        try waitUntil("\(id) exits detached") { try self.session(id, observer)?.exited != false }
    }

    func testExitedWhileDetachedReplaysThenExitsThenIsGone() throws {
        try startDaemon()
        let client = try client()
        try exitDetached(id: "s", code: 9, observer: client)
        let info = try XCTUnwrap(try session("s", client))
        XCTAssertEqual(info.exitCode, 9)
        XCTAssertEqual(info.pid, 0)
        XCTAssertEqual(info.busy, false)
        XCTAssertNil(info.foregroundPid)

        let reply = try attach(client, "s")
        XCTAssertEqual(reply.exited, true)
        XCTAssertEqual(reply.exitCode, 9)
        XCTAssertTrue(String(decoding: try replay(client), as: UTF8.self).contains("bye-bye"))
        XCTAssertEqual(try client.next(), .exited(code: 9))
        XCTAssertEqual(try list(client), [])
        XCTAssertFalse(try attach(client, "s").ok)
    }

    func testAnExitedSessionKeepsOnlyTheEndOfItsReplay() throws {
        try startDaemon()
        let observer = try client()
        let owner = try client()
        // 600 KB, more than an exited session keeps, then the end; it exits detached.
        let script = #"sleep 0.5; $|=1; print "a" x 600000; print "THE-END"; sleep 0.2"#
        XCTAssertTrue(try spawn(owner, "/usr/bin/perl", ["-e", script], id: "s").ok)
        owner.close()
        try waitUntil("s exits detached") { try self.session("s", observer)?.exited == true }
        XCTAssertEqual(try session("s", observer)?.replayBytes, 256 * 1024)
        let reply = try attach(observer, "s")
        XCTAssertEqual(reply.exited, true)
        let bytes = try replay(observer)
        XCTAssertEqual(bytes.first, 0x18)   // output was dropped from its start
        XCTAssertEqual(bytes.count, 256 * 1024 + 1)
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).hasSuffix("THE-END"))
    }

    func testExitedSessionsExpire() throws {
        try startDaemon(environment: ["CORTLAND_DAEMON_EXITED_TTL_MS": "700"])
        let client = try client()
        try exitDetached(id: "s", code: 0, observer: client)
        XCTAssertNotNil(try session("s", client))
        try waitUntil("it expires") { try self.session("s", client) == nil }
    }

    func testAtMost64ExitedSessionsAreKeptOldestFirstOut() throws {
        try startDaemon()
        let observer = try client()
        // One at a time, so that these two are the oldest. The rest can exit in any order.
        for i in 0..<2 { try exitDetached(id: "s\(i)", code: 0, observer: observer) }
        let owner = try client()
        for i in 2..<66 {
            // Spawning the next one detaches the previous, which then exits detached.
            XCTAssertTrue(try spawn(owner, "/bin/sh", ["-c", "sleep 0.5"], id: "s\(i)").ok)
            usleep(20_000)
        }
        owner.close()
        let client = try client()
        try waitUntil("all exit") { try self.list(client).allSatisfy(\.exited) }
        XCTAssertEqual(try list(client).map(\.sessionId), (2..<66).map { "s\($0)" })
    }

    // MARK: - Foreground program

    func testForegroundProgramAndBusyInSh() throws { try checkForegroundProgramAndBusy("/bin/sh") }

    func testForegroundProgramAndBusyInZsh() throws { try checkForegroundProgramAndBusy("/bin/zsh", ["-f"]) }

    private func checkForegroundProgramAndBusy(_ shell: String, _ args: [String] = []) throws {
        try startDaemon()
        let client = try client()
        XCTAssertTrue(try spawn(client, shell, args, id: "s").ok)
        try client.output(containing: "ready$ ")
        let idle = try XCTUnwrap(try session("s", client))
        XCTAssertEqual(idle.busy, false)
        XCTAssertEqual(idle.foregroundPid, idle.pid)
        XCTAssertNotNil(idle.foregroundName)

        try type("sleep 5\n", client)
        try waitUntil("sleep is in the foreground") { try self.session("s", client)?.foregroundName == "sleep" }
        let running = try XCTUnwrap(try session("s", client))
        XCTAssertEqual(running.busy, true)
        XCTAssertNotEqual(running.foregroundPid, running.pid)

        // A stopped job leaves the shell at its prompt, and still counts as busy.
        try type("\u{1A}", client)
        try waitUntil("sleep is stopped") { try self.session("s", client).map { $0.foregroundPid == $0.pid } ?? false }
        XCTAssertEqual(try session("s", client)?.busy, true)

        try type("kill -9 %1; wait\n", client)
        try waitUntil("the shell is idle") { try self.session("s", client)?.busy == false }
    }

    func testCommandsAreBusyEvenAsTheSessionLeader() throws {
        try startDaemon()
        let client = try client()
        XCTAssertTrue(try spawn(client, "/bin/sleep", ["60"], id: "program").ok)
        XCTAssertTrue(try spawn(client, "/bin/sh", ["-c", "sleep 60; :"], id: "sh-c").ok)
        XCTAssertTrue(try spawn(client, id: "meta", meta: ["command": .string("claude")]).ok)
        for info in try list(client) { XCTAssertEqual(info.busy, true, info.sessionId) }
    }

    // MARK: - Idle exit

    func testIdleExit() throws {
        try startDaemon(environment: ["CORTLAND_DAEMON_IDLE_MS": "300"])
        let process = try XCTUnwrap(daemon)
        let owner = try client()
        try spawnShell(owner, id: "s")
        owner.close()
        usleep(800_000)
        XCTAssertTrue(process.isRunning, "a detached session keeps it running")

        let client = try client()
        try client.send(.killAll)
        _ = try ack(client)
        usleep(800_000)
        XCTAssertTrue(process.isRunning, "a connected client keeps it running")

        client.close()
        try waitUntil("it exits") { !process.isRunning }
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
    }

    func testLogsToTheUsersLogDirectory() throws {
        try startDaemon()
        let log = root.appendingPathComponent("Library/Logs/Cortland/cortlandd.log")
        // It accepts connections a moment before it logs.
        try waitUntil("it logs") {
            (try? String(contentsOf: log, encoding: .utf8))?.contains("listening on \(self.socketPath!)") == true
        }
    }

    func testTheLogRotatesAtOneMebibyte() throws {
        let dir = root.appendingPathComponent("Library/Logs/Cortland")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(count: 1024 * 1024).write(to: dir.appendingPathComponent("cortlandd.log"))
        try startDaemon()
        try waitUntil("it logs") {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent("cortlandd.log.1").path)
                && FileManager.default.fileExists(atPath: dir.appendingPathComponent("cortlandd.log").path)
        }
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("cortlandd.log.1")).count, 1024 * 1024)
        XCTAssertLessThan(try Data(contentsOf: dir.appendingPathComponent("cortlandd.log")).count, 1024)
    }

    func testTheDefaultSocketsParentKeepsItsMode() throws {
        let parent = root.appendingPathComponent("Library/Application Support/Cortland")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        chmod(parent.path, 0o755)
        let process = Process()
        process.executableURL = Self.binary
        process.environment = daemonEnvironment()
        try process.run()
        daemon = process
        socketPath = DaemonSocket.defaultPath(environment: daemonEnvironment())
        try waitUntil("the daemon listens") { (try? DaemonSocket.connect(self.socketPath)).map { Darwin.close($0) } != nil }
        XCTAssertEqual(try mode(parent.path), 0o755)
        XCTAssertEqual(try mode(parent.appendingPathComponent("run").path), 0o700)
        XCTAssertEqual(try mode(socketPath), 0o600)
    }

    func testALiveSessionsExitCodeIsMinusOneInListAndZeroInAttached() throws {
        try startDaemon()
        let client = try client()
        try spawnShell(client, id: "s")
        XCTAssertEqual(try session("s", client)?.exitCode, -1)
        XCTAssertEqual(try attach(client, "s").exitCode, 0)
    }

    // MARK: - Launcher

    func testLauncherStartsADetachedDaemonThenReusesIt() throws {
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: Self.binary.path, environment: daemonEnvironment())
        let first = try launcher.connect()
        let pid = try XCTUnwrap(first.startedPid)
        defer { kill(pid, SIGTERM) }
        let client = DaemonTestClient(fd: first.fd)
        clients.append(client)
        try client.hello()
        XCTAssertEqual(getsid(pid), pid, "it leads its own session")
        XCTAssertNotEqual(getsid(pid), getsid(0))
        try spawnShell(client, id: "s")

        let second = try launcher.connect()
        XCTAssertNil(second.startedPid)
        let other = DaemonTestClient(fd: second.fd)
        clients.append(other)
        try other.hello()
        XCTAssertNotNil(try session("s", other))

        kill(pid, SIGTERM)
        try waitUntil("the daemon exits and is reaped") { kill(pid, 0) != 0 }
    }

    private func launcher(binary: String? = nil) -> DaemonLauncher {
        DaemonLauncher(socketPath: socketPath, binaryPath: binary ?? Self.binary.path, environment: daemonEnvironment())
    }

    func testSimultaneousConnectsStartOneDaemon() throws {
        let launcher = launcher()
        let results = Results()
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            let result = Result { try launcher.connect() }
            results.lock.withLock { results.all.append(result) }
        }
        let connections = results.all.compactMap { try? $0.get() }
        let started = connections.compactMap(\.startedPid)
        defer {
            connections.forEach { Darwin.close($0.fd) }
            started.forEach { kill($0, SIGTERM) }
            try? waitUntil("the daemon exits") { started.allSatisfy(self.isGone) }
        }
        XCTAssertEqual(connections.count, 12)
        XCTAssertEqual(started.count, 1)
    }

    func testSimultaneousConnectsFailTogether() {
        let launcher = launcher(binary: "/usr/bin/true")
        let results = Results()
        let start = Date()
        // A thread each: concurrentPerform takes turns on a machine with few cores.
        let finished = DispatchGroup()
        for _ in 0..<6 {
            finished.enter()
            Thread.detachNewThread {
                let result = Result { try launcher.connect(timeout: 1) }
                results.lock.withLock { results.all.append(result) }
                finished.leave()
            }
        }
        finished.wait()
        XCTAssertEqual(results.all.count, 6)
        for result in results.all {
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? DaemonConnectError, .timedOut) }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.9)
    }

    private final class Results: @unchecked Sendable {
        let lock = NSLock()
        var all: [Result<DaemonLauncher.Connection, any Error>] = []
    }

    private func startSecond() throws -> Process {
        let second = Process()
        second.executableURL = Self.binary
        second.arguments = ["--socket", socketPath]
        second.environment = daemonEnvironment()
        second.standardError = FileHandle.nullDevice
        try second.run()
        return second
    }

    func testASecondDaemonExitsAtOnce() throws {
        try startDaemon()
        let start = Date()
        let second = try startSecond()
        second.waitUntilExit()
        XCTAssertEqual(second.terminationStatus, 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    /// The first takes its grace period over a program that ignores the hangup.
    func testASecondDaemonWaitsForOneThatIsShuttingDown() throws {
        try startDaemon()
        let first = try XCTUnwrap(daemon)
        _ = try runInFront(Self.ignoresHangup, try client(), id: "s")
        first.terminate()
        try waitUntil("its socket is gone") { !FileManager.default.fileExists(atPath: self.socketPath) }
        XCTAssertTrue(first.isRunning)
        daemon = try startSecond()
        try waitUntil("the second listens") { (try? DaemonSocket.connect(self.socketPath)).map { Darwin.close($0) } != nil }
        first.waitUntilExit()
        XCTAssertEqual(daemon?.isRunning, true)
    }

    func testLauncherReportsAMissingBinary() {
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: root.path + "/missing", environment: [:])
        XCTAssertThrowsError(try launcher.connect()) {
            XCTAssertEqual($0 as? DaemonConnectError, .spawnFailed(ENOENT))
        }
    }

    func testLauncherTimesOutWhenNothingListens() {
        let launcher = DaemonLauncher(socketPath: socketPath, binaryPath: "/usr/bin/true", environment: [:])
        XCTAssertThrowsError(try launcher.connect(timeout: 0.2)) {
            XCTAssertEqual($0 as? DaemonConnectError, .timedOut)
        }
    }

    func testDefaultSocketPath() {
        XCTAssertEqual(DaemonSocket.defaultPath(environment: ["CORTLAND_DAEMON_SOCKET": "/a/b.sock"]), "/a/b.sock")
        XCTAssertEqual(DaemonSocket.defaultPath(environment: ["HOME": "/h", "TMPDIR": "/t/"]),
                       "/h/Library/Application Support/Cortland/run/cortlandd.sock")
        let real = DaemonSocket.defaultPath(environment: [:])
        XCTAssertLessThanOrEqual(real.utf8.count, DaemonSocket.maxPathBytes)
        XCTAssertEqual(DaemonSocket.maxPathBytes, 103)
    }
}

/// The additive Mac fields on SessionInfo.
final class DaemonForegroundFieldTests: XCTestCase {
    private let info = SessionInfo(sessionId: "s", pid: 10, attached: true, exited: false, exitCode: 0, replayBytes: 3,
                                   busy: true, foregroundPid: 42, foregroundName: "claude")

    func testGolden() throws {
        let json = #"{"sessions":[{"attached":true,"busy":true,"exitCode":0,"exited":false,"foregroundName":"claude","foregroundPid":42,"pid":10,"replayBytes":3,"sessionId":"s"}]}"#
        let message = DaemonMessage.sessionList(SessionList(sessions: [info]))
        XCTAssertEqual(json.utf8.count, 0x9E)
        XCTAssertEqual(try message.encoded(), Data([0, 0, 0, 0x9F, 0x10]) + Data(json.utf8))
        XCTAssertEqual(try DaemonMessage(frame: message.frame), message)
    }

    func testAbsentFromALinuxDaemon() throws {
        let json = #"{"sessions":[{"attached":true,"exitCode":0,"exited":false,"pid":10,"replayBytes":3,"sessionId":"s"}]}"#
        guard case .sessionList(let list) = try DaemonMessage(frame: DaemonFrame(.sessionList, payload: Data(json.utf8))) else {
            return XCTFail("expected SessionList")
        }
        XCTAssertNil(list.sessions[0].foregroundPid)
        XCTAssertNil(list.sessions[0].foregroundName)
    }
}

struct DaemonTestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A blocking cortlandd client. Reads fail after 10 seconds of silence.
final class DaemonTestClient {
    private var fd: Int32
    private var decoder = DaemonFrameDecoder()

    init(fd: Int32) {
        self.fd = fd
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close() }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    func send(_ message: DaemonMessage) throws {
        let bytes = try message.encoded()
        let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard n == bytes.count else { throw DaemonTestError("write failed: \(String(cString: strerror(errno)))") }
    }

    func hello() throws {
        try send(.hello(version: DaemonProtocol.protocolVersion))
        guard case .helloAck(let ack) = try next(), ack.ok else { throw DaemonTestError("Hello was not accepted") }
    }

    /// nil at end of file.
    private func nextOrEnd() throws -> DaemonMessage? {
        while true {
            if let frame = try decoder.next() { return try DaemonMessage(frame: frame) }
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            let n = Darwin.read(fd, &buf, buf.count)
            if n == 0 { return nil }
            guard n > 0 else { throw DaemonTestError("read failed: \(String(cString: strerror(errno)))") }
            decoder.append(Data(buf[..<n]))
        }
    }

    func next() throws -> DaemonMessage {
        guard let message = try nextOrEnd() else { throw DaemonTestError("the daemon closed the connection") }
        return message
    }

    /// The first message `pick` accepts; others are skipped.
    func next<T>(_ pick: (DaemonMessage) -> T?) throws -> T {
        while true {
            if let value = pick(try next()) { return value }
        }
    }

    func isClosedByServer() throws -> Bool { try nextOrEnd() == nil }

    /// Reads output until it contains `text`, and returns what was read.
    @discardableResult
    func output(containing text: String, timeout: TimeInterval = 10) throws -> String {
        var seen = Data()
        let wanted = Data(text.utf8)
        let deadline = Date() + timeout
        while Date() < deadline {
            switch try next() {
            case .output(let bytes):
                seen.append(bytes)
                if seen.range(of: wanted) != nil { return String(decoding: seen, as: UTF8.self) }
            case .exited(let code):
                throw DaemonTestError("exited \(code) before \(text): \(String(decoding: seen.suffix(500), as: UTF8.self))")
            default: break
            }
        }
        throw DaemonTestError("no \(text) in: \(String(decoding: seen.suffix(500), as: UTF8.self))")
    }
}
