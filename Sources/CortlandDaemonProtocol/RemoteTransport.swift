import Darwin
import Dispatch
import Foundation

/// What a person can be told about a remote connection that failed.
public struct RemoteTransportError: Error, Equatable, LocalizedError, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
    public var errorDescription: String? { description }
}

/// One child process (`ssh … cortlandd --bridge`) that carries many
/// connections to a remote host's cortlandd (cortland-linux
/// src/remotetransport.cpp). Each channel is one end of an anonymous
/// socketpair, used like a connection to cortlandd.sock: there's no path and no
/// port for a sandboxed pane to reach.
///
/// Every method is safe from any thread. `start`, `stop` and `openChannel`
/// block, so call them off the main thread. A started transport keeps itself
/// alive until `stop`, or until the link ends; it never reconnects by itself.
public final class RemoteTransport: @unchecked Sendable {
    /// Seconds. Tests shorten them.
    public struct Timing: Sendable {
        /// Between pings.
        public var pingInterval = 10.0
        /// The link is dead after this much more without a byte.
        public var pingTimeout = 15.0
        /// A channel that keeps the link paused is closed after this long in
        /// which no channel took a byte.
        public var stalledReader = 60.0
        /// `check`: the link is dead after this long without a byte.
        public var checkTimeout = 5.0
        public init() {}
    }

    /// The host, as shown to the person.
    public let name: String
    private let command: [String]
    private let timing: Timing
    private let onNotice: @Sendable (String) -> Void
    private let onEnd: @Sendable (String) -> Void

    fileprivate enum State {
        case stopped
        case connecting
        case connected
        /// Over, but the child isn't reaped yet.
        case ending
    }

    /// Guards everything below, and is signalled when any of it changes.
    private let condition = NSCondition()
    private var state = State.stopped
    /// Why the last connection ended.
    private var lastError: String?
    private var stopping = false
    /// `retire`d: no child is started again.
    private var retired = false
    /// `check` was asked for, and the link hasn't sent its ping yet.
    private var checkAsked = false
    /// The bridge answered this child's first ping.
    private var answered = false
    private var newOpens: [PendingOpen] = []
    private var nextChannel: UInt32 = 1
    /// Written to wake the link's thread; -1 while there is none.
    private var wakeFd: Int32 = -1
    private var childPid: pid_t?
    private var lastNotice: String?

    /// `command` is the child to start, such as `RemoteHost.transportCommand`.
    /// `onNotice` gets the host's warnings, each once. `onEnd` hears once, with
    /// the reason, when a connection that `start` made is lost, and not after
    /// `stop`. By then the child is reaped, and `start` can be called again.
    /// Both are called on the transport's own thread, which `onNotice` mustn't
    /// block or call back into.
    public init(name: String, command: [String], timing: Timing = Timing(),
                onNotice: @escaping @Sendable (String) -> Void = { _ in },
                onEnd: @escaping @Sendable (String) -> Void = { _ in }) {
        self.name = name
        self.command = command
        self.timing = timing
        self.onNotice = onNotice
        self.onEnd = onEnd
    }

    public var isConnected: Bool { condition.withLock { state == .connected } }

    /// The child while there is one.
    var pid: pid_t? { condition.withLock { childPid } }

    /// Starts the child and waits until the bridge answers. The default leaves
    /// ssh's own ConnectTimeout (10 s) time to say what went wrong.
    public func start(timeout: TimeInterval = 15) throws {
        condition.lock()
        defer { condition.unlock() }
        while state == .ending { condition.wait() }
        guard !retired else { throw RemoteTransportError("Stopped the connection to \(name)") }
        if state == .stopped { try launch(timeout: timeout) }
        while state == .connecting || (state == .ending && !answered) { condition.wait() }
        // If it's lost already, `onEnd` says so.
        guard answered else { throw RemoteTransportError(lastError ?? "Not connected to \(name)") }
    }

    /// Ends the child and closes every channel. Returns once the child is reaped.
    public func stop() {
        condition.lock()
        defer { condition.unlock() }
        guard state != .stopped else { return }
        stopping = true
        wake()
        while state != .stopped { condition.wait() }
    }

    /// `stop`, for good: a `start` that comes later, or is on its way, fails.
    public func retire() {
        condition.withLock { retired = true }
        stop()
    }

    /// Asks the bridge now whether it's there, as after a sleep. If nothing
    /// comes for `checkTimeout`, the connection is lost.
    public func check() {
        condition.withLock {
            guard state == .connected else { return }
            checkAsked = true
            wake()
        }
    }

    /// A new connection to the host's cortlandd: blocking, close-on-exec, and a
    /// broken pipe is EPIPE, as from `DaemonSocket.connect`. The caller closes it.
    public func openChannel(timeout: TimeInterval = 5) throws -> Int32 {
        condition.lock()
        defer { condition.unlock() }
        guard state == .connected, !stopping else {
            throw RemoteTransportError(lastError ?? "Not connected to \(name)")
        }
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else {
            throw RemoteTransportError("socketpair: \(String(cString: strerror(errno)))")
        }
        for fd in ends {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        _ = fcntl(ends[1], F_SETFL, fcntl(ends[1], F_GETFL) | O_NONBLOCK)
        let open = PendingOpen(channel: nextChannel, fd: ends[1])
        nextChannel = nextChannel == .max ? 1 : nextChannel + 1
        newOpens.append(open)
        wake()

        let deadline = Date(timeIntervalSinceNow: timeout)
        while open.result == nil, condition.wait(until: deadline) {}
        switch open.result {
        case .success: return ends[0]
        case .failure(let error):
            close(ends[0])
            throw error
        case nil:
            // If it opens later, the link finds this end closed and closes it.
            close(ends[0])
            throw RemoteTransportError("Timed out opening a channel to \(name)")
        }
    }

    /// Under `condition`.
    private func wake() {
        var byte: UInt8 = 1
        if wakeFd >= 0 { _ = write(wakeFd, &byte, 1) }
    }

    /// Under `condition`: starts the child and the thread that serves it.
    private func launch(timeout: TimeInterval) throws {
        guard !command.isEmpty else { throw RemoteTransportError("The remote transport command is empty") }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw RemoteTransportError("pipe: \(String(cString: strerror(errno)))") }
        for fd in ends {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
        let child: RemoteChild
        do {
            child = try RemoteChild(command)
        } catch {
            ends.forEach { close($0) }
            throw error
        }
        wakeFd = ends[1]
        childPid = child.pid
        stopping = false
        answered = false
        checkAsked = false
        lastError = nil
        state = .connecting
        let wakeRead = ends[0]
        let thread = Thread { [self] in run(child, wakeRead: wakeRead, timeout: timeout) }
        thread.name = "cortland.remote-transport"
        // Keystrokes go through it.
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func run(_ child: RemoteChild, wakeRead: Int32, timeout: TimeInterval) {
        let link = Link(self, child, wakeRead: wakeRead, timing: timing, connectTimeout: timeout)
        let reason = link.serve()

        condition.lock()
        let tell = state == .connected && !stopping
        state = .ending
        lastError = reason
        let opens = link.opens.values + newOpens
        newOpens = []
        for open in opens { open.fail(reason) }
        close(wakeFd)
        wakeFd = -1
        condition.broadcast()
        condition.unlock()

        link.closeChannels()
        close(wakeRead)
        child.end()

        condition.lock()
        childPid = nil
        state = .stopped
        condition.broadcast()
        condition.unlock()
        if tell { onEnd(reason) }
    }

    // MARK: - For the link's thread

    fileprivate var isStopping: Bool { condition.withLock { stopping } }

    fileprivate func takeCheck() -> Bool {
        condition.withLock {
            defer { checkAsked = false }
            return checkAsked
        }
    }

    fileprivate func takeNewOpens() -> [PendingOpen] {
        condition.withLock {
            defer { newOpens = [] }
            return newOpens
        }
    }

    fileprivate func connected() {
        condition.withLock {
            state = .connected
            answered = true
            condition.broadcast()
        }
    }

    /// The channel's descriptor when it opened; nil (and closed) when it didn't.
    fileprivate func finish(_ open: PendingOpen, error: String?) -> Int32? {
        condition.withLock {
            defer { condition.broadcast() }
            if let error {
                open.fail(error)
                return nil
            }
            open.result = .success(())
            return open.fd
        }
    }

    fileprivate func notice(_ text: String) {
        let isNew = condition.withLock {
            defer { lastNotice = text }
            return lastNotice != text
        }
        if isNew { onNotice(text) }
    }
}

/// An `openChannel` waiting for its OpenAck. `result` is guarded by the
/// transport's `condition`.
private final class PendingOpen {
    let channel: UInt32
    /// The link's end of the socketpair.
    let fd: Int32
    var result: Result<Void, RemoteTransportError>?

    init(channel: UInt32, fd: Int32) {
        self.channel = channel
        self.fd = fd
    }

    func fail(_ reason: String) {
        close(fd)
        result = .failure(RemoteTransportError(reason))
    }
}

/// One child's life, on the transport's thread.
private final class Link {
    /// Above this much waiting for a channel's reader, the child isn't read;
    /// it is again once every channel is under `lowWater`. The pause reaches
    /// the host through ssh.
    static let highWater = 4 * 1024 * 1024
    static let lowWater = 1024 * 1024
    /// A channel this far behind is closed.
    static let maxWaiting = 64 * 1024 * 1024
    /// Above this much waiting to go to the child, the channels aren't read.
    static let maxOutgoing = 4 * 1024 * 1024
    /// Read at most this much from the child before handling it, so a pause
    /// takes effect soon.
    static let maxRead = 1024 * 1024
    /// `kMuxChunkSize`: the most a Data frame carries.
    static let chunk = 32 * 1024
    static let maxErrorText = 16 * 1024

    private struct Channel {
        let fd: Int32
        /// For its reader, from `offset`.
        var waiting = Data()
        var offset = 0
        /// The host closed it: it closes here once its reader has the rest.
        var isEnding = false
        var count: Int { waiting.count - offset }
    }

    private let transport: RemoteTransport
    private let child: RemoteChild
    private let wakeRead: Int32
    private let timing: RemoteTransport.Timing
    private let connectTimeout: TimeInterval

    private var incoming = MuxDecoder()
    private var outgoing = MuxSendQueue()
    private var channels: [UInt32: Channel] = [:]
    /// Sent, not answered yet.
    private(set) var opens: [UInt32: PendingOpen] = [:]
    private var errorText = Data()
    private var scratch = [UInt8](repeating: 0, count: 64 * 1024)

    private var isConnected = false
    private var isPaused = false
    private var pings: UInt64 = 0
    private var lastPing = 0.0
    private var lastByte = 0.0
    private var lastTaken = 0.0
    /// The ping a `check` waits for, and when it was sent.
    private var checking: (ping: UInt64, since: TimeInterval)?

    init(_ transport: RemoteTransport, _ child: RemoteChild, wakeRead: Int32,
         timing: RemoteTransport.Timing, connectTimeout: TimeInterval) {
        self.transport = transport
        self.child = child
        self.wakeRead = wakeRead
        self.timing = timing
        self.connectTimeout = connectTimeout
    }

    /// Seconds, not counting sleep.
    private static func now() -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9
    }

    /// Carries the channels until the link is over. Returns why.
    func serve() -> String {
        do {
            try carry()
            return "Disconnected from \(transport.name)"
        } catch let error as RemoteTransportError {
            return error.description
        } catch {
            return "Malformed bridge stream from \(transport.name)"
        }
    }

    func closeChannels() {
        for id in channels.keys {
            // What it takes now of what had already arrived.
            _ = deliver(id)
            if let channel = channels[id] { close(channel.fd) }
        }
        channels = [:]
    }

    private func carry() throws {
        let started = Self.now()
        lastByte = started
        lastTaken = started
        try ping()
        while !transport.isStopping {
            let now = Self.now()
            try updatePause(now)
            for open in transport.takeNewOpens() {
                opens[open.channel] = open
                try outgoing.push(MuxFrame(.open, channel: open.channel))
            }

            // The next moment something is due.
            var due: TimeInterval
            if isConnected {
                if transport.takeCheck(), checking == nil {
                    try ping()
                    checking = (pings, now)
                }
                if now - lastPing >= timing.pingInterval { try ping() }
                var dead = lastByte + timing.pingInterval + timing.pingTimeout
                if let checking { dead = min(dead, max(checking.since, lastByte) + timing.checkTimeout) }
                if now >= dead { throw RemoteTransportError("Connection to \(transport.name) timed out") }
                due = min(lastPing + timing.pingInterval, dead)
                if isPaused { due = min(due, lastTaken + timing.stalledReader) }
            } else {
                due = started + connectTimeout
                if now >= due {
                    let text = readErrorText()
                    throw RemoteTransportError("Timed out connecting to \(transport.name)" + (text.isEmpty ? "" : "\n\(text)"))
                }
            }

            let ids = Array(channels.keys)
            let readsChannels = outgoing.pending < Self.maxOutgoing
            // poll skips a negative descriptor, so a paused link's stdout
            // can't wake this over and over.
            var fds = [
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
                pollfd(fd: child.stdout, events: Int16(POLLIN), revents: 0),
                pollfd(fd: child.stdin, events: Int16(outgoing.pending > 0 ? POLLOUT : 0), revents: 0),
                pollfd(fd: errorIsOpen ? child.stderr : -1, events: Int16(POLLIN), revents: 0),
            ]
            if isPaused { fds[1].fd = -1 }
            for id in ids {
                guard let channel = channels[id] else { continue }
                fds.append(pollfd(fd: channel.fd, events: Int16((readsChannels ? POLLIN : 0) | (channel.count > 0 ? POLLOUT : 0)),
                                  revents: 0))
            }
            let wait = Int32(max(0, min((due - now) * 1000 + 1, 60_000)))
            guard poll(&fds, nfds_t(fds.count), wait) >= 0 else {
                if errno == EINTR { continue }
                throw RemoteTransportError("poll: \(String(cString: strerror(errno)))")
            }

            if fds[0].revents != 0 { while read(wakeRead, &scratch, scratch.count) > 0 {} }
            if fds[3].revents != 0 { drainErrorText() }
            // Its stdin is closed: it's gone. What it wrote last is in the
            // pipe, which holds less than one read, paused or not.
            let isGone = fds[2].revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0
            if fds[1].revents != 0 || isGone { try readChild() }
            if isGone { throw ended() }

            for (id, polled) in zip(ids, fds.dropFirst(4)) where polled.revents != 0 {
                try serveChannel(id, polled.revents)
            }
            guard outgoing.drain({ write(child.stdin, $0.baseAddress, $0.count) }) else {
                try readChild()
                throw ended()
            }
        }
        throw RemoteTransportError("Stopped the connection to \(transport.name)")
    }

    private func ping() throws {
        pings += 1
        lastPing = Self.now()
        try outgoing.push(MuxFrame(.ping, payload: withUnsafeBytes(of: pings.bigEndian) { Data($0) }))
    }

    /// Stops or resumes reading the child. While it isn't read it can't be
    /// judged, so the clock that finds a dead link starts over.
    private func updatePause(_ now: TimeInterval) throws {
        let most = channels.values.map(\.count).max() ?? 0
        if !isPaused, most > Self.highWater {
            isPaused = true
            lastTaken = now
        } else if isPaused, most < Self.lowWater {
            isPaused = false
        }
        guard isPaused else { return }
        lastByte = now
        // One stuck reader can't hold the link forever.
        if now - lastTaken >= timing.stalledReader {
            for (id, channel) in channels where channel.count > Self.highWater { try closeChannel(id) }
            isPaused = false
        }
    }

    // MARK: - The child

    private var errorIsOpen = true

    /// Keeps the last `maxErrorText` bytes: what ended the link is at the end.
    private func drainErrorText() {
        while errorIsOpen {
            let n = read(child.stderr, &scratch, scratch.count)
            if n > 0 {
                errorText.append(contentsOf: scratch[..<n])
                if errorText.count > Self.maxErrorText { errorText = Data(errorText.suffix(Self.maxErrorText)) }
            } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
                errorIsOpen = false
            } else if errno == EAGAIN {
                return
            }
        }
    }

    private func readErrorText() -> String {
        drainErrorText()
        return String(decoding: errorText, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The child is gone, or going: ssh can close its stdout before it writes
    /// why, so this waits a moment for the rest.
    private func ended() -> RemoteTransportError {
        let deadline = Self.now() + 0.5
        drainErrorText()
        while errorIsOpen, Self.now() < deadline {
            var pfd = pollfd(fd: child.stderr, events: Int16(POLLIN), revents: 0)
            _ = poll(&pfd, 1, 50)
            drainErrorText()
        }
        let text = readErrorText()
        return RemoteTransportError(text.isEmpty ? "Disconnected from \(transport.name)" : text)
    }

    private func readChild() throws {
        var total = 0
        var isAtEnd = false
        while total < Self.maxRead {
            let n = scratch.withUnsafeMutableBytes { read(child.stdout, $0.baseAddress, $0.count) }
            if n > 0 {
                total += n
                scratch.withUnsafeBytes { incoming.append(UnsafeRawBufferPointer(rebasing: $0[..<n])) }
                // Any bytes show the link is alive: on a slow one, a pong can
                // wait behind bulk data.
                lastByte = Self.now()
            } else if n < 0, errno == EINTR {
                continue
            } else {
                isAtEnd = n == 0 || errno != EAGAIN
                break
            }
        }
        while let frame = try incoming.next() { try handle(frame) }
        if isAtEnd { throw ended() }
    }

    private func handle(_ frame: MuxFrame) throws {
        switch frame.op {
        case .pong:
            // Not an older one, which can have waited here through the sleep.
            if let checking, frame.payload.reduce(0, { $0 << 8 | UInt64($1) }) >= checking.ping { self.checking = nil }
            guard !isConnected else { return }
            isConnected = true
            // A login banner isn't why a connection that works ends later.
            drainErrorText()
            errorText = Data()
            transport.connected()
        case .ping:
            try outgoing.push(MuxFrame(.pong, payload: frame.payload))
        case .notice:
            let text = String(decoding: frame.payload, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { transport.notice(text) }
        case .openAck:
            guard let open = opens.removeValue(forKey: frame.channel) else { return }
            if let fd = transport.finish(open, error: frame.openError) { channels[frame.channel] = Channel(fd: fd) }
        case .data:
            guard let channel = channels[frame.channel], !channel.isEnding else { return }
            if channel.count + frame.payload.count > Self.maxWaiting {
                try closeChannel(frame.channel)
            } else {
                channels[frame.channel]?.waiting.append(frame.payload)
            }
        case .close:
            channels[frame.channel]?.isEnding = true
            if !deliver(frame.channel) || channels[frame.channel]?.count == 0 { try closeChannel(frame.channel, tellHost: false) }
        case .open:
            return
        }
    }

    // MARK: - Channels

    private func serveChannel(_ id: UInt32, _ events: Int16) throws {
        // The child's frames may have closed it since the poll.
        guard let channel = channels[id] else { return }
        if events & Int16(POLLOUT) != 0, !deliver(id) { return try closeChannel(id, tellHost: !channel.isEnding) }
        if channel.isEnding, channels[id]?.count == 0 { return try closeChannel(id, tellHost: false) }

        guard events & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0 else { return }
        let n = scratch.withUnsafeMutableBytes { recv(channel.fd, $0.baseAddress, Self.chunk, 0) }
        if n > 0 {
            if !channel.isEnding { try outgoing.push(MuxFrame(.data, channel: id, payload: Data(scratch[..<n]))) }
        } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
            try closeChannel(id, tellHost: !channel.isEnding)
        }
    }

    /// Gives a channel's reader what it takes now. False when it's gone.
    private func deliver(_ id: UInt32) -> Bool {
        guard var channel = channels.removeValue(forKey: id) else { return false }
        defer { channels[id] = channel }
        while channel.count > 0 {
            let n = channel.waiting.withUnsafeBytes { send(channel.fd, $0.baseAddress! + channel.offset, channel.count, 0) }
            if n > 0 {
                channel.offset += n
                lastTaken = Self.now()
            } else if n < 0, errno == EINTR {
                continue
            } else if n < 0, errno == EAGAIN {
                break
            } else {
                return false
            }
        }
        if channel.count == 0 {
            channel.waiting = Data()
            channel.offset = 0
        } else if channel.offset >= Self.lowWater {
            // A reader that keeps up but never catches up would let it grow.
            channel.waiting = Data(channel.waiting.suffix(channel.count))
            channel.offset = 0
        }
        return true
    }

    private func closeChannel(_ id: UInt32, tellHost: Bool = true) throws {
        guard let channel = channels.removeValue(forKey: id) else { return }
        close(channel.fd)
        if tellHost { try outgoing.push(MuxFrame(.close, channel: id)) }
    }
}
