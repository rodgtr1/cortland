import CortlandDaemonProtocol
import Foundation

/// The one way this process reaches its cortlandd: this Mac's socket, or a
/// remote window's connection to its host.
nonisolated enum DaemonLink: Sendable {
    case local(DaemonLauncher)
    case remote(RemoteLink)

    /// A connected descriptor, which the caller closes. Starts this Mac's
    /// cortlandd when it isn't running, never a host's. Blocks.
    func connect(timeout: TimeInterval = 3) throws -> Int32 {
        switch self {
        case .local(let launcher): return try launcher.connect(timeout: timeout).fd
        case .remote(let link): return try link.openChannel(timeout: timeout)
        }
    }

    /// The same, never starting one.
    func connectToRunning() throws -> Int32 {
        switch self {
        case .local(let launcher): return try DaemonSocket.connect(launcher.socketPath)
        case .remote(let link): return try link.openChannel()
        }
    }

    var remote: RemoteLink? {
        if case .remote(let link) = self { return link }
        return nil
    }
}

/// A remote window's connection. It stays the same object when the window
/// connects again.
nonisolated final class RemoteLink: @unchecked Sendable {
    private let lock = NSLock()
    private var transport: RemoteTransport?
    private var token: String?
    private var count = 0
    private var isClosed = false

    /// What the host calls this window (`WindowAttachAck`): every Spawn and
    /// Attach carries it.
    var windowToken: String? {
        get { lock.withLock { token } }
        set { lock.withLock { token = newValue } }
    }

    var isConnected: Bool { lock.withLock { transport }?.isConnected == true }

    /// Which connection this is. It changes as soon as one is let go.
    var generation: Int { lock.withLock { count } }

    func openChannel(timeout: TimeInterval = 5) throws -> Int32 {
        guard let transport = lock.withLock({ transport }) else { throw RemoteTransportError("Not connected") }
        return try transport.openChannel(timeout: timeout)
    }

    /// Lets go of the connection there is, whose child ends in the background.
    /// Returns the generation of the next, for `start`.
    @discardableResult
    func drop() -> Int {
        let (old, next) = take()
        if let old { DispatchQueue.global(qos: .userInitiated).async { old.retire() } }
        return next
    }

    /// Connects through `new`. Blocks. Fails if `drop` or `close` came since the
    /// `drop` that returned `generation`.
    func start(_ new: RemoteTransport, as generation: Int) throws {
        try lock.withLock {
            guard !isClosed, generation == count else { throw RemoteTransportError("Stopped the connection") }
            transport = new
        }
        try new.start()
    }

    /// Whether the host still answers: if not, the connection is soon lost.
    func check() { lock.withLock { transport }?.check() }

    /// Ends the connection for good. Blocks until the child is gone.
    func close() {
        lock.withLock { isClosed = true }
        take().old?.retire()
    }

    private func take() -> (old: RemoteTransport?, next: Int) {
        lock.withLock {
            defer { transport = nil }
            count += 1
            return (transport, count)
        }
    }
}
