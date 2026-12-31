import CortlandDaemonProtocol
import Darwin
import Foundation

/// Stands in for `cortlandd --bridge` on a Linux host: speaks the mux framing
/// over a stream, and connects each channel to `serve`, on a thread of its own
/// with a blocking descriptor, as the real one connects it to cortlandd.sock.
/// The channel closes when `serve` returns. `LinuxDaemonStandIn.serve` fits.
///
/// `command` is a child for `RemoteTransport`: `nc`, which joins its stdin and
/// stdout to this process. It can be started again after a `drop`.
/// `attach` serves one end of a socketpair instead.
final class RemoteBridgeStandIn: @unchecked Sendable {
    enum Pongs { case all, first, none }

    let command: [String]
    private let folder: String
    private let listener: Int32
    private let pongs: Pongs
    private let notice: String?
    private let openError: String?
    private let serve: @Sendable (Int32) -> Void

    private let lock = NSLock()
    private var links: [Int32] = []
    private var silent: Set<Int32> = []
    private var refuses = false
    private var tries: [Date] = []
    private var isClosed = false
    private var frames: [MuxFrame] = []

    init(pongs: Pongs = .all, notice: String? = nil, openError: String? = nil,
         serve: @escaping @Sendable (Int32) -> Void) throws {
        (self.pongs, self.notice, self.openError, self.serve) = (pongs, notice, openError, serve)
        folder = "/tmp/cortland-bridge-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = folder + "/b.sock"
        command = ["/usr/bin/nc", "-U", path]
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        guard DaemonSocket.withAddress(path, { bind(listener, $0, $1) }) == 0, listen(listener, 8) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        Thread.detachNewThread { [self] in
            while true {
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { return }
                let refused = lock.withLock {
                    tries.append(Date())
                    return refuses
                }
                if refused { Darwin.close(fd) } else { attach(fd) }
            }
        }
    }

    /// Serves the framing on `fd`, and closes it when the other end does.
    func attach(_ fd: Int32) {
        Self.prepare(fd)
        lock.withLock {
            if isClosed { shutdown(fd, SHUT_RDWR) }
            links.append(fd)
        }
        Thread.detachNewThread { [self] in run(fd) }
    }

    /// What the window has sent, without the bytes of its Data frames.
    var received: [MuxFrame] { lock.withLock { frames } }

    /// While true, whoever connects is turned away.
    var isDown: Bool {
        get { lock.withLock { refuses } }
        set { lock.withLock { refuses = newValue } }
    }

    /// When each child connected, those turned away too.
    var connects: [Date] { lock.withLock { tries } }

    /// The links there are stay open, and nothing passes, as after a sleep.
    func silence() { lock.withLock { silent.formUnion(links) } }

    /// Ends the links there are, as a dropped network does.
    func drop() { lock.withLock { links.forEach { shutdown($0, SHUT_RDWR) } } }

    func close() {
        lock.withLock { isClosed = true }
        drop()
        Darwin.close(listener)
        try? FileManager.default.removeItem(atPath: folder)
    }

    private static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private func run(_ fd: Int32) {
        let writing = NSLock(), threads = DispatchGroup()
        @Sendable func send(_ frame: MuxFrame) {
            if lock.withLock({ silent.contains(fd) }) { return }
            guard let bytes = try? frame.encoded() else { return }
            _ = writing.withLock { writeAll(fd, bytes) }
        }
        var decoder = MuxDecoder()
        // What a channel is sent waits in its queue: like the real bridge, this
        // goes on reading the link while a daemon is slow to read.
        var channels: [UInt32: (fd: Int32, queue: DispatchQueue)] = [:]
        var pinged = false
        if let notice { send(MuxFrame(.notice, payload: Data(notice.utf8))) }
        while let bytes = readSome(fd) {
            if lock.withLock({ silent.contains(fd) }) { continue }
            decoder.append(bytes)
            while let frame = try? decoder.next() {
                lock.withLock { frames.append(frame.op == .data ? MuxFrame(.data, channel: frame.channel) : frame) }
                switch frame.op {
                case .ping:
                    if pongs == .all || (pongs == .first && !pinged) { send(MuxFrame(.pong, payload: frame.payload)) }
                    pinged = true
                case .open:
                    if let openError {
                        send(.openAck(channel: frame.channel, error: openError))
                        continue
                    }
                    var ends: [Int32] = [-1, -1]
                    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { continue }
                    ends.forEach(Self.prepare)
                    let (ours, theirs, id) = (ends[0], ends[1], frame.channel)
                    channels[id] = (ours, DispatchQueue(label: "bridge.\(id)"))
                    send(.openAck(channel: id))
                    Thread.detachNewThread { [serve] in
                        serve(theirs)
                        Darwin.close(theirs)
                    }
                    threads.enter()
                    Thread.detachNewThread {
                        while let bytes = readSome(ours, atMost: 32 * 1024) { send(MuxFrame(.data, channel: id, payload: bytes)) }
                        send(MuxFrame(.close, channel: id))
                        threads.leave()
                    }
                case .data:
                    guard let (channel, queue) = channels[frame.channel] else { continue }
                    queue.async(group: threads) { _ = writeAll(channel, frame.payload) }
                case .close:
                    guard let (channel, queue) = channels[frame.channel] else { continue }
                    queue.async(group: threads) { shutdown(channel, SHUT_RDWR) }
                case .openAck, .pong, .notice:
                    break
                }
            }
        }
        channels.values.forEach { shutdown($0.fd, SHUT_RDWR) }
        threads.wait()
        channels.values.forEach { Darwin.close($0.fd) }
        lock.withLock {
            links.removeAll { $0 == fd }
            silent.remove(fd)
            Darwin.close(fd)
        }
    }
}

/// A scripted Linux `cortlandd`: `answer` gets each message and returns what to
/// send back. By default it greets as one, and echoes what's typed.
final class LinuxDaemonStandIn: @unchecked Sendable {
    static let build = "1.1.1-linux"

    private let lock = NSLock()
    private var messages: [DaemonMessage] = []
    private let answer: @Sendable (DaemonMessage) -> [DaemonMessage]

    init(answer: @escaping @Sendable (DaemonMessage) -> [DaemonMessage] = LinuxDaemonStandIn.echo) {
        self.answer = answer
    }

    static let echo: @Sendable (DaemonMessage) -> [DaemonMessage] = { message in
        switch message {
        case .hello: [.helloAck(HelloAck(serverVersion: DaemonProtocol.protocolVersion, ok: true, text: build))]
        case .input(let bytes): [.output(bytes)]
        default: []
        }
    }

    /// Every message received, over every connection.
    var received: [DaemonMessage] { lock.withLock { messages } }

    @Sendable func serve(_ fd: Int32) {
        var decoder = DaemonFrameDecoder()
        while let bytes = readSome(fd) {
            decoder.append(bytes)
            while let frame = try? decoder.next(), let message = try? DaemonMessage(frame: frame) {
                lock.withLock { messages.append(message) }
                for reply in answer(message) {
                    guard let bytes = try? reply.frame.encoded(), writeAll(fd, bytes) else { return }
                }
            }
        }
    }
}

/// What's there to read, or nil at the end. Blocks.
@Sendable func readSome(_ fd: Int32, atMost count: Int = 64 * 1024) -> Data? {
    var buffer = [UInt8](repeating: 0, count: count)
    while true {
        let n = read(fd, &buffer, count)
        if n > 0 { return Data(buffer[..<n]) }
        if n == 0 || errno != EINTR { return nil }
    }
}

/// False when the other end is gone. Blocks.
@Sendable func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        var sent = 0
        while sent < raw.count {
            let n = write(fd, raw.baseAddress! + sent, raw.count - sent)
            if n > 0 { sent += n } else if errno != EINTR { return false }
        }
        return true
    }
}
