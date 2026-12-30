import CortlandDaemonProtocol
import Darwin
import Foundation

/// Runs something on the main queue later, unless it's canceled or set again.
@MainActor final class Delay {
    private var item: DispatchWorkItem?

    var isSet: Bool { item != nil }

    func set(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.item = nil
                action()
            }
        }
        self.item = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func cancel() {
        item?.cancel()
        item = nil
    }
}

/// A connected socket on the main queue. It never blocks: what can't be sent
/// yet waits in `outbox`.
@MainActor final class Channel {
    private static let writeTimeout: TimeInterval = 10

    private let fd: Int32
    private let reader: any DispatchSourceRead
    private let writer: any DispatchSourceWrite
    private var isReading = false
    private var isWriting = false
    private var outbox = Data()
    private let stall = Delay()
    private(set) var isClosed = false

    var onData: ((ArraySlice<UInt8>) -> Void)?
    /// The other end closed, or the connection broke. Never after `close`.
    var onEnd: (() -> Void)?
    /// Everything has been sent.
    var onSent: (() -> Void)?

    var unsent: Int { outbox.count }

    /// Takes over `fd`. It reads once `read` is called.
    init(_ fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .main)
        reader.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readable() } }
        writer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.flush() } }
        // The descriptor can go only when neither source uses it.
        let both = DispatchGroup()
        both.enter()
        both.enter()
        reader.setCancelHandler { both.leave() }
        writer.setCancelHandler { both.leave() }
        both.notify(queue: .main) { Darwin.close(fd) }
    }

    /// Connects to the control socket at `path`. Nil when nothing listens there.
    static func connect(_ path: String) -> Channel? {
        (try? DaemonSocket.connect(path)).map(Channel.init)
    }

    func read(_ on: Bool) {
        guard !isClosed, on != isReading else { return }
        isReading = on
        if on { reader.resume() } else { reader.suspend() }
    }

    private func readable() {
        guard !isClosed, isReading else { return }
        var buffer = [UInt8](repeating: 0, count: 65536)
        let n = Darwin.read(fd, &buffer, buffer.count)
        if n > 0 {
            onData?(buffer[..<n])
        } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
            read(false)
            onEnd?()
        }
    }

    func send(_ data: Data) {
        guard !isClosed else { return }
        outbox.append(data)
        flush()
    }

    private func flush() {
        guard !isClosed else { return }
        while !outbox.isEmpty {
            let n = outbox.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { break }
            guard n > 0 else { return end() }
            outbox = outbox.dropFirst(n)
            stall.cancel()
        }
        if outbox.isEmpty {
            outbox = Data()
            write(false)
            onSent?()
        } else {
            write(true)
            if !stall.isSet { stall.set(Self.writeTimeout) { [weak self] in self?.end() } }
        }
    }

    private func write(_ on: Bool) {
        guard on != isWriting else { return }
        isWriting = on
        if on { writer.resume() } else { writer.suspend() }
    }

    /// It can't send. `onEnd` comes later, as `send`'s caller isn't done.
    private func end() {
        write(false)
        stall.cancel()
        outbox = Data()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                self.onEnd?()
            }
        }
    }

    /// Tells the other end that there's no more to come.
    func finishSending() { shutdown(fd, SHUT_WR) }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        stall.cancel()
        (onData, onEnd, onSent) = (nil, nil, nil)
        shutdown(fd, SHUT_RDWR)
        reader.cancel()
        writer.cancel()
        // A suspended source never tells that it's canceled.
        if !isReading { reader.resume() }
        if !isWriting { writer.resume() }
    }
}
