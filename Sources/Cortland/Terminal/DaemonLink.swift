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

    /// What the host calls this window (`WindowAttachAck`): every Spawn and
    /// Attach carries it.
    var windowToken: String? {
        get { lock.withLock { token } }
        set { lock.withLock { token = newValue } }
    }

    var isConnected: Bool { lock.withLock { transport }?.isConnected == true }

    func openChannel(timeout: TimeInterval = 5) throws -> Int32 {
        guard let transport = lock.withLock({ transport }) else { throw RemoteTransportError("Not connected") }
        return try transport.openChannel(timeout: timeout)
    }

    /// Connects through `new`, in place of the last one. Blocks.
    func start(_ new: RemoteTransport) throws {
        stop()
        lock.withLock { transport = new }
        try new.start()
    }

    /// Blocks until the child is gone.
    func stop() {
        lock.withLock {
            defer { transport = nil }
            return transport
        }?.stop()
    }
}
