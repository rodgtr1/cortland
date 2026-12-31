@testable import CortlandDaemonProtocol
import XCTest

/// `RemoteTransport` against `RemoteBridgeStandIn`, its child a real process.
final class RemoteTransportTests: XCTestCase {
    /// What the owner was told.
    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ text: String) { lock.withLock { list.append(text) } }
        var all: [String] { lock.withLock { list } }
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add(_ more: Int) { lock.withLock { n += more } }
        var value: Int { lock.withLock { n } }
    }

    private let ends = Told()

    private func bridge(pongs: RemoteBridgeStandIn.Pongs = .all, notice: String? = nil, openError: String? = nil,
                        serve: @escaping @Sendable (Int32) -> Void) throws -> RemoteBridgeStandIn {
        let bridge = try RemoteBridgeStandIn(pongs: pongs, notice: notice, openError: openError, serve: serve)
        addTeardownBlock { bridge.close() }
        return bridge
    }

    private func transport(_ command: [String], timing: RemoteTransport.Timing = .init(),
                           onNotice: @escaping @Sendable (String) -> Void = { _ in }) -> RemoteTransport {
        let transport = RemoteTransport(name: "box", command: command, timing: timing, onNotice: onNotice,
                                        onEnd: { [ends] in ends.add($0) })
        addTeardownBlock { transport.stop() }
        return transport
    }

    private func fast(pingInterval: Double = 0.2, pingTimeout: Double = 0.3, stalledReader: Double = 60) -> RemoteTransport.Timing {
        var timing = RemoteTransport.Timing()
        (timing.pingInterval, timing.pingTimeout, timing.stalledReader) = (pingInterval, pingTimeout, stalledReader)
        return timing
    }

    /// Up to `count` bytes, less at the end or after `timeout` without one.
    private func receive(_ fd: Int32, _ count: Int, timeout: TimeInterval = 5) -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < count {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { break }
            let n = read(fd, &buffer, min(buffer.count, count - data.count))
            guard n > 0 else { break }
            data.append(contentsOf: buffer[..<n])
        }
        return data
    }

    /// Whether `fd` is at its end within `timeout`.
    private func isAtEnd(_ fd: Int32, timeout: TimeInterval = 5) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0), byte: UInt8 = 0
        return poll(&pfd, 1, Int32(timeout * 1000)) > 0 && read(fd, &byte, 1) == 0
    }

    private func wait(_ what: String, timeout: TimeInterval = 5, line: UInt = #line, until done: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !done() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)", line: line) }
            usleep(10_000)
        }
    }

    /// Reaped: this process has no such child any more.
    private func assertReaped(_ pid: pid_t, line: UInt = #line) {
        var status: Int32 = 0
        XCTAssertEqual(waitpid(pid, &status, WNOHANG), -1, line: line)
        XCTAssertEqual(errno, ECHILD, line: line)
    }

    private func failure(_ body: () throws -> Void, line: UInt = #line) -> String {
        var message = ""
        XCTAssertThrowsError(try body(), line: line) { message = "\($0)" }
        return message
    }

    private static func pattern(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 % 251) })
    }

    // MARK: - Channels

    func testAChannelIsAConnectionToTheHostsDaemon() throws {
        let daemon = LinuxDaemonStandIn()
        let bridge = try bridge(serve: daemon.serve)
        let transport = transport(bridge.command)
        XCTAssertFalse(transport.isConnected)
        XCTAssertThrowsError(try transport.openChannel())
        try transport.start()
        XCTAssertTrue(transport.isConnected)

        let fd = try transport.openChannel()
        defer { close(fd) }
        XCTAssertEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
        XCTAssertEqual(fcntl(fd, F_GETFL) & O_NONBLOCK, 0)
        var on: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, &size), 0)
        XCTAssertNotEqual(on, 0)

        try HandoffIO.writeFrame(fd, DaemonMessage.hello(version: 2).frame)
        let answer = try DaemonMessage(frame: HandoffIO.readFrame(fd, timeoutMs: 5000))
        guard case .helloAck(let ack) = answer else { return XCTFail("\(answer)") }
        XCTAssertEqual(ack, HelloAck(serverVersion: 2, ok: true, text: LinuxDaemonStandIn.build))
    }

    func testTwoChannelsAtOnceAndClosingOneLeavesTheOther() throws {
        let bridge = try bridge { fd in
            while let bytes = readSome(fd), writeAll(fd, bytes) {}
        }
        let transport = transport(bridge.command)
        try transport.start()
        let a = try transport.openChannel(), b = try transport.openChannel()
        defer { close(b) }

        let count = 3 * 1024 * 1024
        let toA = Self.pattern(count), toB = Data(toA.reversed())
        for (fd, data) in [(a, toA), (b, toB)] {
            Thread.detachNewThread { _ = writeAll(fd, data) }
        }
        let gotB = Told()
        let readB = expectation(description: "b")
        Thread.detachNewThread { [self] in
            gotB.add(receive(b, count) == toB ? "same" : "different")
            readB.fulfill()
        }
        XCTAssertTrue(receive(a, count) == toA)
        wait(for: [readB], timeout: 20)
        XCTAssertEqual(gotB.all, ["same"])

        close(a)
        wait("the host hears of it") { bridge.received.contains(MuxFrame(.close, channel: 1)) }
        XCTAssertTrue(writeAll(b, Data("still".utf8)))
        XCTAssertEqual(receive(b, 5), Data("still".utf8))
        XCTAssertFalse(bridge.received.contains(MuxFrame(.close, channel: 2)))
        XCTAssertTrue(transport.isConnected)
    }

    /// A reader that's behind when the host closes still gets the rest.
    func testWhatCameBeforeTheHostClosedArrives() throws {
        let sent = Self.pattern(700_000)
        let bridge = try bridge { fd in _ = writeAll(fd, sent) }
        let transport = transport(bridge.command)
        try transport.start()
        let fd = try transport.openChannel()
        defer { close(fd) }
        usleep(500_000)
        XCTAssertTrue(receive(fd, sent.count + 1) == sent)
        XCTAssertTrue(isAtEnd(fd))
    }

    func testAChannelTheHostRefusesSaysWhy() throws {
        let bridge = try bridge(openError: "cortlandd isn't running") { _ in }
        let transport = transport(bridge.command)
        try transport.start()
        XCTAssertEqual(failure { _ = try transport.openChannel() }, "cortlandd isn't running")
        XCTAssertTrue(transport.isConnected)
    }

    func testANoticeIsToldOnce() throws {
        let bridge = try bridge(notice: "Sessions end when you disconnect.") { _ in }
        let notices = Told()
        let transport = transport(bridge.command, onNotice: { notices.add($0) })
        try transport.start()
        transport.stop()
        try transport.start()
        _ = try transport.openChannel()
        XCTAssertEqual(notices.all, ["Sessions end when you disconnect."])
    }

    // MARK: - Flow control

    /// Linux `remoteTransportPausesBusyChannelInsteadOfClosing`. It's paused
    /// for longer than a silent link is given, too.
    func testABusyChannelPausesTheLinkAndAllOfItArrives() throws {
        let chunk = Self.pattern(251 * 128), chunks = 24 * 1024 * 1024 / (251 * 128) + 1
        let sent = Count()
        let bridge = try bridge { fd in
            for _ in 0..<chunks where writeAll(fd, chunk) { sent.add(chunk.count) }
        }
        let transport = transport(bridge.command, timing: fast())
        try transport.start()
        let fd = try transport.openChannel()
        defer { close(fd) }

        usleep(1_500_000)
        let whilePaused = sent.value
        XCTAssertGreaterThan(whilePaused, 4 * 1024 * 1024)
        XCTAssertLessThan(whilePaused, 8 * 1024 * 1024, "the host is held back")
        usleep(200_000)
        XCTAssertEqual(sent.value, whilePaused)
        XCTAssertTrue(transport.isConnected)

        let total = chunk.count * chunks
        let got = receive(fd, total)
        XCTAssertEqual(got.count, total)
        XCTAssertTrue(stride(from: 0, to: got.count, by: chunk.count).allSatisfy { got[$0..<min($0 + chunk.count, got.count)] == chunk })
        XCTAssertTrue(transport.isConnected)
        XCTAssertEqual(ends.all, [])
    }

    func testAReaderThatTakesNothingIsClosedAndTheRestGoOn() throws {
        let opened = Count()
        let bridge = try bridge { fd in
            opened.add(1)
            // The first floods; the others echo.
            if opened.value == 1 { while writeAll(fd, Data(count: 64 * 1024)) {} }
            while let bytes = readSome(fd), writeAll(fd, bytes) {}
        }
        let transport = transport(bridge.command, timing: fast(pingInterval: 10, stalledReader: 0.5))
        try transport.start()
        let stuck = try transport.openChannel()
        defer { close(stuck) }
        wait("the stuck channel is closed") { bridge.received.contains(MuxFrame(.close, channel: 1)) }

        let fd = try transport.openChannel()
        defer { close(fd) }
        XCTAssertTrue(writeAll(fd, Data("hello".utf8)))
        XCTAssertEqual(receive(fd, 5), Data("hello".utf8))
    }

    // MARK: - Alive or not

    /// Linux `remoteTransportSlowBulkTransferKeepsLinkAlive`: only the first
    /// ping is answered. Once nothing at all comes, it's dead.
    func testASlowTransferIsAliveAndASilentBridgeIsnt() throws {
        let sent = Self.pattern(30 * 1024)
        let bridge = try bridge(pongs: .first) { fd in
            for start in stride(from: 0, to: sent.count, by: 1024) {
                _ = writeAll(fd, sent[start..<start + 1024])
                usleep(100_000)
            }
            _ = readSome(fd)
        }
        let transport = transport(bridge.command, timing: fast())
        try transport.start()
        let fd = try transport.openChannel()
        defer { close(fd) }
        let pid = try XCTUnwrap(transport.pid)
        let start = Date()
        XCTAssertTrue(receive(fd, sent.count) == sent)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 2)
        XCTAssertEqual(ends.all, [])

        XCTAssertTrue(isAtEnd(fd, timeout: 3))
        wait("the owner hears") { !self.ends.all.isEmpty }
        XCTAssertEqual(ends.all, ["Connection to box timed out"])
        XCTAssertFalse(transport.isConnected)
        assertReaped(pid)
    }

    // MARK: - The end

    func testAChildThatEndsClosesEverythingAndCanBeStartedAgain() throws {
        let bridge = try bridge { fd in while let bytes = readSome(fd), writeAll(fd, bytes) {} }
        let nc = bridge.command.joined(separator: " ")
        let transport = transport(["/bin/sh", "-c", "echo 'Welcome to box' >&2; \(nc); echo 'client_loop: Broken pipe' >&2; exit 255"])
        try transport.start()
        let a = try transport.openChannel(), b = try transport.openChannel()
        defer { [a, b].forEach { close($0) } }
        let pid = try XCTUnwrap(transport.pid)

        bridge.drop()
        XCTAssertTrue(isAtEnd(a))
        XCTAssertTrue(isAtEnd(b))
        wait("the owner hears") { !self.ends.all.isEmpty }
        XCTAssertEqual(ends.all, ["client_loop: Broken pipe"])
        XCTAssertNil(transport.pid)
        assertReaped(pid)
        XCTAssertEqual(failure { _ = try transport.openChannel() }, "client_loop: Broken pipe")

        try transport.start()
        let again = try transport.openChannel()
        defer { close(again) }
        XCTAssertTrue(writeAll(again, Data("back".utf8)))
        XCTAssertEqual(receive(again, 4), Data("back".utf8))
        XCTAssertEqual(ends.all.count, 1)
    }

    func testAnOpenThatWaitsFailsWithTheChild() throws {
        // Answers the first ping (its bytes are always the same) and no Open.
        let pong = "\\0\\0\\0\\15\\0\\0\\0\\0\\6\\0\\0\\0\\0\\0\\0\\0\\1"
        let transport = transport(["/bin/sh", "-c", "printf '\(pong)'; sleep 1; echo 'Connection reset by peer' >&2; exit 255"])
        try transport.start()
        let start = Date()
        XCTAssertEqual(failure { _ = try transport.openChannel(timeout: 20) }, "Connection reset by peer")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertThrowsError(try transport.openChannel())
    }

    func testAnOpenIsGivenUpOnAfterItsTimeout() throws {
        let pong = "\\0\\0\\0\\15\\0\\0\\0\\0\\6\\0\\0\\0\\0\\0\\0\\0\\1"
        let transport = transport(["/bin/sh", "-c", "printf '\(pong)'; exec sleep 30"])
        try transport.start()
        XCTAssertEqual(failure { _ = try transport.openChannel(timeout: 0.2) }, "Timed out opening a channel to box")
        XCTAssertTrue(transport.isConnected)
    }

    /// Nothing is read then: the next ping finds its stdin closed.
    func testAChildThatDiesWhileTheLinkIsPausedIsNoticed() throws {
        let bridge = try bridge { fd in while writeAll(fd, Data(count: 64 * 1024)) {} }
        let transport = transport(bridge.command, timing: fast(pingInterval: 1, pingTimeout: 15))
        try transport.start()
        let fd = try transport.openChannel()
        defer { close(fd) }
        usleep(500_000)
        kill(try XCTUnwrap(transport.pid), SIGKILL)
        wait("the owner hears") { !self.ends.all.isEmpty }
        XCTAssertEqual(ends.all, ["Disconnected from box"])
    }

    func testAConnectionThatFailsSaysWhatSSHSaid() throws {
        let refused = transport(["/bin/sh", "-c", "echo 'alice@box: Permission denied (publickey).' >&2; exit 255"])
        XCTAssertEqual(failure { try refused.start() }, "alice@box: Permission denied (publickey).")
        XCTAssertNil(refused.pid)

        let long = transport(["/bin/sh", "-c", "head -c 100000 /dev/zero | tr '\\0' x >&2; echo 'the reason' >&2; exit 255"])
        let text = failure { try long.start() }
        XCTAssertLessThanOrEqual(text.utf8.count, 16 * 1024)
        XCTAssertTrue(text.hasSuffix("the reason"))

        let garbled = transport(["/bin/echo", "Last login: today"])
        XCTAssertEqual(failure { try garbled.start() }, "Malformed bridge stream from box")
        XCTAssertTrue(failure { try transport(["/nonexistent/ssh"]).start() }.contains("Couldn't start /nonexistent/ssh"))
        XCTAssertEqual(ends.all, [], "start said so")
    }

    func testABridgeThatNeverAnswersIsGivenUpOn() throws {
        let transport = transport(["/bin/sh", "-c", "echo 'Waiting for box' >&2; exec sleep 30"])
        let done = expectation(description: "start fails")
        let message = Told()
        Thread.detachNewThread {
            do { try transport.start(timeout: 0.5) } catch { message.add("\(error)") }
            done.fulfill()
        }
        wait("it starts") { transport.pid != nil }
        let pid = transport.pid
        wait(for: [done], timeout: 5)
        XCTAssertEqual(message.all, ["Timed out connecting to box\nWaiting for box"])
        XCTAssertFalse(transport.isConnected)
        assertReaped(try XCTUnwrap(pid))
        XCTAssertEqual(ends.all, [])
    }

    func testStopEndsOnlyItsOwnChildAndTellsNobody() throws {
        let bridge = try bridge { fd in _ = readSome(fd) }
        let mine = transport(bridge.command), other = transport(bridge.command)
        try mine.start()
        try other.start()
        let fd = try mine.openChannel()
        defer { close(fd) }
        let pid = try XCTUnwrap(mine.pid)
        mine.stop()
        assertReaped(pid)
        XCTAssertTrue(isAtEnd(fd))
        XCTAssertFalse(mine.isConnected)
        XCTAssertTrue(other.isConnected)
        close(try other.openChannel())
        XCTAssertEqual(ends.all, [])

        // One that ignores SIGTERM goes too.
        let stubborn = transport(["/bin/sh", "-c", "trap '' TERM; while :; do sleep 1; done"])
        Thread.detachNewThread { try? stubborn.start() }
        wait("it starts") { stubborn.pid != nil }
        let stubbornPid = try XCTUnwrap(stubborn.pid)
        usleep(300_000)
        stubborn.stop()
        assertReaped(stubbornPid)
    }

    func testTheChildInheritsNothingElse() throws {
        // Without close-on-exec, as some library might leave one.
        let leaked = fcntl(open("/dev/null", O_RDONLY), F_DUPFD, 77)
        defer { close(leaked) }
        let list = failure { try transport(["/bin/sh", "-c", "ls /dev/fd >&2"]).start() }.split(separator: "\n").compactMap { Int32($0) }
        XCTAssertTrue(list.contains(2), "\(list)")
        XCTAssertFalse(list.contains(leaked), "\(list)")
    }

    /// The stand-in without a child, for tests that only need the framing.
    func testTheStandInServesASocketpair() throws {
        let bridge = try bridge(serve: LinuxDaemonStandIn().serve)
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]) }
        bridge.attach(pair[1])
        XCTAssertTrue(writeAll(pair[0], try MuxFrame(.ping, payload: Data(count: 8)).encoded()))
        XCTAssertEqual(receive(pair[0], 17), try MuxFrame(.pong, payload: Data(count: 8)).encoded())
    }

    // MARK: - After a sleep

    func testACheckFindsASilentLinkWithinItsTimeout() throws {
        XCTAssertEqual(RemoteTransport.Timing().checkTimeout, 5)
        let bridge = try bridge(serve: LinuxDaemonStandIn().serve)
        var timing = RemoteTransport.Timing()
        timing.checkTimeout = 0.6
        let transport = transport(bridge.command, timing: timing)
        try transport.start()
        transport.check()
        usleep(900_000)
        XCTAssertTrue(transport.isConnected, "it answered")
        XCTAssertEqual(bridge.received.filter { $0.op == .ping }.count, 2, "at once, not at the next interval")

        bridge.silence()
        let start = Date()
        transport.check()
        usleep(300_000)
        transport.check()
        wait("it is lost") { !self.ends.all.isEmpty }
        XCTAssertEqual(Date().timeIntervalSince(start), 0.6, accuracy: 0.3, "a second check doesn't put it off")
        XCTAssertFalse(transport.isConnected)
    }

    func testARetiredTransportNeverStartsAgain() throws {
        let bridge = try bridge(serve: LinuxDaemonStandIn().serve)
        let transport = transport(bridge.command)
        transport.retire()
        XCTAssertThrowsError(try transport.start())
        XCTAssertTrue(bridge.connects.isEmpty)
    }
}
