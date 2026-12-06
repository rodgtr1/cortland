import AppKit
import CortlandDaemonProtocol
import Darwin

/// A pane's program run by cortlandd, over one connection per pane.
final class DaemonPty: PtyBackend {
    /// How to reach cortlandd, or nil to run panes in this process. Nothing can
    /// reattach to a session yet, so it's off unless `CORTLAND_DAEMON_PANES=1`.
    static var launcher = launcher(environment: ProcessInfo.processInfo.environment)

    /// cortlandd sits next to the app's executable, in the bundle and in .build.
    static func launcher(environment: [String: String]) -> DaemonLauncher? {
        guard environment["CORTLAND_DAEMON_PANES"] == "1",
              let directory = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        return DaemonLauncher(socketPath: DaemonSocket.defaultPath(environment: environment),
                              binaryPath: directory.appendingPathComponent("cortlandd").path,
                              environment: environment)
    }

    private enum State { case idle, connecting, running, ended }

    private let launcher: DaemonLauncher
    private let onOutput: (ArraySlice<UInt8>) -> Void
    private let onExit: (Int32?) -> Void
    private let onFailure: (String, [UInt8]) -> Void
    private let connection = DaemonConnection()
    private var state = State.idle
    /// What was typed before the program started.
    private var earlyInput: [UInt8] = []
    private var spawnSize = TerminalSize(cols: 80, rows: 24)
    private var size = TerminalSize(cols: 80, rows: 24)

    /// - Parameter onExit: the program ended, with its exit code (-1 for a signal),
    ///   or nil when the connection was lost.
    /// - Parameter onFailure: the program could not be started: why, and what has
    ///   been typed meanwhile.
    init(launcher: DaemonLauncher,
         onOutput: @escaping (ArraySlice<UInt8>) -> Void,
         onExit: @escaping (Int32?) -> Void,
         onFailure: @escaping (String, [UInt8]) -> Void) {
        self.launcher = launcher
        self.onOutput = onOutput
        self.onExit = onExit
        self.onFailure = onFailure
    }

    /// A session nobody shows could never be reached again.
    deinit { connection.kill() }

    var isRunning: Bool { state == .connecting || state == .running }

    var pid: pid_t { connection.pid }

    /// From the kernel: the daemon holds the PTY, and asking it would mean waiting.
    var foregroundGroup: pid_t {
        guard state == .running, pid > 0 else { return 0 }
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &length, nil, 0) == 0, length > 0 else { return 0 }
        return info.kp_eproc.e_tpgid
    }

    func start(_ program: PtyProgram, size: winsize) {
        guard state == .idle else { return }
        _ = Self.killSessionsOnQuit
        state = .connecting
        spawnSize = TerminalSize(size)
        self.size = spawnSize
        let request = SpawnRequest(
            program: program.executable, args: program.args, cwd: program.currentDirectory,
            env: program.environment, replaceEnv: true, cols: spawnSize.cols, rows: spawnSize.rows,
            pixelWidth: spawnSize.pixelWidth, pixelHeight: spawnSize.pixelHeight, argv0: program.execName
        )
        connection.open(launcher, request) { [weak self] in self?.handle($0) }
    }

    func send(_ data: ArraySlice<UInt8>) {
        switch state {
        case .connecting: earlyInput += data
        case .running: connection.sendInput(Data(data))
        case .idle, .ended: break
        }
    }

    func resize(_ size: @autoclosure () -> winsize) {
        self.size = TerminalSize(size())
        if state == .running { connection.send(.resize(self.size)) }
    }

    func terminate() {
        state = .ended
        connection.kill()
    }

    private func handle(_ event: DaemonConnection.Event) {
        guard isRunning else { return }
        switch event {
        case .spawned:
            state = .running
            if size != spawnSize { connection.send(.resize(size)) }
            connection.sendInput(Data(earlyInput))
            earlyInput = []
        case .failed(let reason):
            state = .ended
            onFailure(reason, earlyInput)
        case .output(let bytes):
            onOutput(bytes)
        case .exited(let code):
            end(code)
        case .lost:
            onOutput(ArraySlice("\r\n[Lost the connection to cortlandd]\r\n".utf8))
            end(nil)
        }
    }

    private func end(_ code: Int32?) {
        state = .ended
        // The view's reader takes each piece of output one turn of the main queue
        // later; the exit comes after the last of it.
        DispatchQueue.main.async { [onExit] in onExit(code) }
    }

    /// Quitting ends what runs in the panes, as it does for panes in this process.
    private static let killSessionsOnQuit: any NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification, object: nil, queue: nil
    ) { _ in DaemonConnection.killAll(timeout: 2) }
}

private extension TerminalSize {
    init(_ size: winsize) {
        self.init(cols: Int(size.ws_col), rows: Int(size.ws_row),
                  pixelWidth: Int(size.ws_xpixel), pixelHeight: Int(size.ws_ypixel))
    }
}

/// A pane's connection to cortlandd. Everything that can block runs on its two
/// queues; events come back on the main queue, in order.
nonisolated final class DaemonConnection: @unchecked Sendable {
    enum Event: Sendable {
        case spawned
        /// The session could not be started. Nothing follows.
        case failed(String)
        case output(ArraySlice<UInt8>)
        case exited(Int32)
        /// The connection dropped with the program still running.
        case lost
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// Output waiting for the main thread past which the socket is not read, and
    /// the level at which reading resumes.
    private static let highWater = 1024 * 1024
    private static let lowWater = 256 * 1024
    /// Most bytes handed to the terminal at once, so the main thread's time slice holds.
    private static let pieceSize = 16 * 1024
    /// As SwiftTerm's LocalProcess.
    private static let timeSliceNs: UInt64 = 4_000_000
    /// How long cortlandd gets to answer.
    private static let replyTimeout = 5

    /// Connects, then reads.
    private let readQueue = DispatchQueue(label: "app.cortland.terminal.daemon.read", qos: .userInitiated)
    /// Writes, which block while the daemon isn't reading.
    private let writeQueue = DispatchQueue(label: "app.cortland.terminal.daemon.write", qos: .userInitiated)

    // On readQueue.
    private var decoder = DaemonFrameDecoder()
    private var source: (any DispatchSourceRead)?
    private var suspended = false
    private var finished = false

    // On writeQueue, from when Spawn has been sent.
    private var fd: Int32 = -1

    // Under lock.
    private let lock = NSLock()
    private var sessionPid: pid_t = 0
    private var spawnSent = false
    private var killed = false
    private var onEvent: (@MainActor @Sendable (Event) -> Void)?
    private var inbox: [Event] = []
    private var inboxNext = 0
    private var inboxBytes = 0
    private var drainScheduled = false

    /// The session's pid, 0 until it has started.
    var pid: pid_t { lock.withLock { sessionPid } }

    // MARK: - Starting

    func open(_ launcher: DaemonLauncher, _ request: SpawnRequest, onEvent: @escaping @MainActor @Sendable (Event) -> Void) {
        lock.withLock { self.onEvent = onEvent }
        Self.register(self)
        readQueue.async { self.connect(launcher, request) }
    }

    private func connect(_ launcher: DaemonLauncher, _ request: SpawnRequest) {
        var fd: Int32 = -1
        var answered = false
        do {
            guard !lock.withLock({ killed }) else { throw Failure("the pane was closed") }
            do {
                fd = try launcher.connect().fd
            } catch {
                throw Failure("cannot connect (\(error))")
            }
            setTimeout(fd, seconds: Self.replyTimeout)
            try write(.hello(version: DaemonProtocol.protocolVersion), to: fd)
            guard case .helloAck(let ack) = try receive(fd) else { throw Failure("unexpected answer to Hello") }
            guard ack.ok else { throw Failure(ack.text) }
            guard !lock.withLock({ killed }) else { throw Failure("the pane was closed") }
            try write(.spawn(request), to: fd)
            // From here a session may exist, and only Kill ends it. cortlandd takes
            // frames in order, so Kill need not wait for Spawned.
            let connected = fd
            writeQueue.sync { self.fd = connected }
            let closed = lock.withLock {
                spawnSent = true
                return killed
            }
            if closed { sendKill() }
            guard case .spawned(let reply) = try receive(fd) else { throw Failure("unexpected answer to Spawn") }
            answered = true
            guard reply.ok, let pid = reply.pid else { throw Failure(reply.error ?? "Spawn refused") }
            lock.withLock { sessionPid = pid_t(pid) }
        } catch {
            // It may yet start the session.
            if !answered { send(.kill(sessionId: nil)) }
            let failed = fd
            writeQueue.sync {
                self.fd = -1
                if failed >= 0 { Darwin.close(failed) }
            }
            post([.failed("\(error)")])
            finished = true
            Self.unregister(self)
            return
        }
        setTimeout(fd, seconds: 0)
        let connected = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: connected, queue: readQueue)
        source.setEventHandler { [self] in readAvailable(connected) }
        source.setCancelHandler { [self] in
            shutdown(connected, SHUT_RDWR)  // frees a blocked write
            writeQueue.async {
                self.fd = -1
                Darwin.close(connected)
                Self.unregister(self)
            }
        }
        self.source = source
        source.resume()
        post([.spawned])
        handleFrames()  // any that came with Spawned
    }

    private func setTimeout(_ fd: Int32, seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    /// The next message, waiting for it.
    private func receive(_ fd: Int32) throws -> DaemonMessage {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let frame = try decoder.next() { return try DaemonMessage(frame: frame) }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n != 0 else { throw Failure("it closed the connection") }
            guard n > 0 else { throw Failure(errno == EAGAIN ? "no answer" : String(cString: strerror(errno))) }
            decoder.append(Data(buffer[..<n]))
        }
    }

    private func write(_ message: DaemonMessage, to fd: Int32) throws {
        try message.encoded().withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress! + written, bytes.count - written)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw Failure("cannot write (\(String(cString: strerror(errno))))") }
                written += n
            }
        }
    }

    // MARK: - Sending

    /// A write that fails means the connection is gone, which reading finds out.
    func send(_ message: DaemonMessage) {
        writeQueue.async { [self] in
            if fd >= 0 { try? write(message, to: fd) }
        }
    }

    /// In pieces, as a frame has a maximum size.
    func sendInput(_ data: Data) {
        for start in stride(from: 0, to: data.count, by: 1024 * 1024) {
            send(.input(data.dropFirst(start).prefix(1024 * 1024)))
        }
    }

    // MARK: - Ending the session

    /// Ends the session, however far it has got. No events follow.
    func kill() {
        let mayRun = lock.withLock {
            defer {
                killed = true
                inbox = []
                inboxNext = 0
                inboxBytes = 0
            }
            return spawnSent && !killed
        }
        if mayRun { sendKill() }
    }

    /// Asks for the kill, then reads on until it is acknowledged: cortlandd is
    /// not left writing to a closed socket with the Kill still unread.
    private func sendKill() {
        send(.kill(sessionId: nil))
        readQueue.async { self.resumeReading() }
        readQueue.asyncAfter(deadline: .now() + .seconds(Self.replyTimeout)) { self.finish() }
    }

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var open: [ObjectIdentifier: DaemonConnection] = [:]
    private static let openGroup = DispatchGroup()

    private static func register(_ connection: DaemonConnection) {
        openGroup.enter()
        registryLock.withLock { open[ObjectIdentifier(connection)] = connection }
    }

    private static func unregister(_ connection: DaemonConnection) {
        let removed = registryLock.withLock { open.removeValue(forKey: ObjectIdentifier(connection)) }
        if removed != nil { openGroup.leave() }
    }

    /// Ends every session, waiting at most `timeout` seconds for it.
    static func killAll(timeout: TimeInterval) {
        registryLock.withLock { Array(open.values) }.forEach { $0.kill() }
        _ = openGroup.wait(timeout: .now() + timeout)
    }

    // MARK: - Reading

    private func readAvailable(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
        if n < 0, errno == EINTR || errno == EAGAIN { return }
        guard n > 0 else { return lose() }
        decoder.append(Data(buffer[..<n]))
        handleFrames()
    }

    private func handleFrames() {
        do {
            while !finished, let frame = try decoder.next() { handle(try DaemonMessage(frame: frame)) }
        } catch {
            // Out of step with the daemon, so it must be told to end the session.
            send(.kill(sessionId: nil))
            writeQueue.sync {}
            lose()
        }
    }

    private func handle(_ message: DaemonMessage) {
        switch message {
        case .output(let data):
            let bytes = [UInt8](data)
            post(stride(from: 0, to: bytes.count, by: Self.pieceSize).map {
                .output(bytes[$0..<min($0 + Self.pieceSize, bytes.count)])
            })
        case .exited(let code):
            post([.exited(code)])
            finish()
        case .ack:
            finish()  // the Kill's
        default:
            break
        }
    }

    private func lose() {
        guard !finished else { return }
        post([.lost])
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        resumeReading()  // a suspended source can't be cancelled
        source?.cancel()
    }

    private func resumeReading() {
        guard suspended else { return }
        suspended = false
        source?.resume()
    }

    // MARK: - Delivery on main

    private func post(_ events: [Event]) {
        let (schedule, full) = lock.withLock {
            guard !killed else { return (false, false) }
            inbox += events
            for case .output(let bytes) in events { inboxBytes += bytes.count }
            defer { drainScheduled = true }
            return (!drainScheduled, inboxBytes > Self.highWater)
        }
        if full, !suspended, !finished {
            suspended = true
            source?.suspend()
        }
        if schedule { scheduleDrain() }
    }

    private func scheduleDrain() {
        DispatchQueue.main.async { [weak self] in self?.drain() }
    }

    @MainActor private func drain() {
        let start = DispatchTime.now().uptimeNanoseconds
        while let (event, handler) = take() {
            handler(event)
            if DispatchTime.now().uptimeNanoseconds - start >= Self.timeSliceNs { return scheduleDrain() }
        }
    }

    /// The next event, or nil when there are none for now.
    private func take() -> (Event, @MainActor @Sendable (Event) -> Void)? {
        let (next, caughtUp) = lock.withLock { () -> ((Event, @MainActor @Sendable (Event) -> Void)?, Bool) in
            guard inboxNext < inbox.count, let onEvent else {
                inbox = []
                inboxNext = 0
                drainScheduled = false
                return (nil, false)
            }
            let event = inbox[inboxNext]
            inboxNext += 1
            if inboxNext >= 64, inboxNext * 2 >= inbox.count {
                inbox.removeFirst(inboxNext)
                inboxNext = 0
            }
            let before = inboxBytes
            if case .output(let bytes) = event { inboxBytes -= bytes.count }
            return ((event, onEvent), before > Self.lowWater && inboxBytes <= Self.lowWater)
        }
        if caughtUp { readQueue.async { self.resumeReading() } }
        return next
    }
}
