import Darwin
import Dispatch

/// EgressProxy's own event loop: a kqueue in cortlandd's. cortlandd forks panes,
/// so it keeps to one thread, and has only to watch `descriptor` for reading and
/// call `step()` then. Nothing here blocks unless it's asked to.
public final class EgressLoop {
    public let descriptor = kqueue()
    private var readers: [Int32: () -> Void] = [:]
    private var writers: [Int32: () -> Void] = [:]
    private var timers: [UInt: () -> Void] = [:]
    private var lastTimer: UInt = 0

    init() { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
    deinit { close(descriptor) }

    /// Calls `handler` whenever `fd` has something to read; nil stops that. Both
    /// must be nil before `fd` is closed.
    func onReadable(_ fd: Int32, _ handler: (() -> Void)?) { watch(fd, EVFILT_READ, &readers, handler) }
    func onWritable(_ fd: Int32, _ handler: (() -> Void)?) { watch(fd, EVFILT_WRITE, &writers, handler) }

    private func watch(_ fd: Int32, _ filter: Int32, _ handlers: inout [Int32: () -> Void], _ handler: (() -> Void)?) {
        let watched = handlers.updateValue(handler ?? {}, forKey: fd) != nil
        if handler == nil { handlers[fd] = nil }
        if watched != (handler != nil) { change(UInt(fd), filter, handler == nil ? EV_DELETE : EV_ADD) }
    }

    /// Calls `handler` once. Returns what `cancel` takes.
    func after(_ milliseconds: Int, _ handler: @escaping () -> Void) -> UInt {
        lastTimer += 1
        timers[lastTimer] = handler
        change(lastTimer, EVFILT_TIMER, EV_ADD | EV_ONESHOT, data: milliseconds)
        return lastTimer
    }

    func cancel(_ timer: UInt?) {
        guard let timer, timers.removeValue(forKey: timer) != nil else { return }
        change(timer, EVFILT_TIMER, EV_DELETE)
    }

    private func change(_ ident: UInt, _ filter: Int32, _ flags: Int32, data: Int = 0) {
        var event = kevent(ident: ident, filter: Int16(filter), flags: UInt16(flags), fflags: 0, data: data, udata: nil)
        kevent(descriptor, &event, 1, nil, 0, nil)
    }

    /// Handles what's ready, waiting for the first at most `milliseconds`. Not all
    /// there is at once, so that panes get their turn: `descriptor` stays readable.
    public func step(waitingUpTo milliseconds: Int = 0) {
        var timeout = timespec(tv_sec: milliseconds / 1000, tv_nsec: milliseconds % 1000 * 1_000_000)
        for _ in 0..<64 {
            // One at a time: handling one may close what the next is about.
            var event = kevent()
            guard kevent(descriptor, nil, 0, &event, 1, &timeout) == 1 else { return }
            switch Int32(event.filter) {
            case EVFILT_READ: readers[Int32(event.ident)]?()
            case EVFILT_WRITE: writers[Int32(event.ident)]?()
            default: timers.removeValue(forKey: event.ident)?()
            }
            timeout = timespec()
        }
    }

    /// Runs `loop` on the main queue until what it returns is called: for the
    /// window, whose event loop isn't a kqueue of its own.
    public static func runOnMain(_ loop: EgressLoop) -> () -> Void {
        let source = DispatchSource.makeReadSource(fileDescriptor: loop.descriptor, queue: .main)
        nonisolated(unsafe) let loop = loop
        source.setEventHandler { loop.step() }
        // The descriptor stays open until the source has let go of it.
        source.setCancelHandler { withExtendedLifetime(loop) {} }
        source.resume()
        return { source.cancel() }
    }
}

/// One direction of a connection passed between two non-blocking sockets (Linux's
/// tools/relay.h). Reads only once what it read before has gone out, so a slow
/// reader slows the sender and nothing piles up. The end of one side's data is
/// passed on alone: the other direction carries on.
struct EgressRelay {
    private static let size = 64 * 1024

    private var buffer: [UInt8] = []
    private var begin = 0, end = 0
    /// Nothing more to read.
    private var ended = false
    /// And all of it passed on.
    private(set) var isDone = false
    /// What was read so far, `first` aside.
    private(set) var bytesRead = 0

    var wantsRead: Bool { !ended && begin == end }
    var wantsWrite: Bool { begin < end }

    /// `first` is sent before anything read.
    init(first: [UInt8] = []) {
        buffer = first
        end = first.count
    }

    /// Moves what it can without blocking. True if anything moved.
    mutating func pump(from: Int32, to: Int32) -> Bool {
        var moved = false
        // Not for ever: one busy connection mustn't hold up the rest.
        for _ in 0..<8 where !isDone {
            if wantsRead {
                if buffer.count < Self.size { buffer = [UInt8](repeating: 0, count: Self.size) }
                let n = recv(from, &buffer, Self.size, 0)
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN { break }
                begin = 0
                end = max(n, 0)
                bytesRead += end
                ended = n <= 0  // the end, or a broken connection
            }
            while begin < end {
                let n = buffer.withUnsafeBytes { send(to, $0.baseAddress! + begin, end - begin, 0) }
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN { return moved }
                if n < 0 {  // nobody takes it any more
                    (begin, end, ended) = (0, 0, true)
                    break
                }
                begin += n
                moved = true
            }
            if ended {
                shutdown(to, SHUT_WR)
                isDone = true
                moved = true
            }
        }
        return moved
    }
}
