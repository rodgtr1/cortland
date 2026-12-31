import CortlandDaemonProtocol
import Darwin
import Foundation

/// The window's persistent control-channel client to `cortlandd.sock` (Step 2a).
/// Startup `attach` is bounded by `timeout` (default 2s) so an old, missing, or
/// silent daemon falls back cleanly to the in-process `IPCServer`. Once attached,
/// all I/O is non-blocking on background queues; callbacks fire on the main actor.
final class DaemonControlClient {
    private(set) var isAttached = false
    private(set) var ownsControlSocket = false
    private(set) var ownsTasks = false
    private(set) var lastError: String?
    private(set) var snapshot: [String: JSONValue] = [:]
    /// cortlandd runs headless sessions' checks (its ack's `headless_checks`),
    /// even for one the agent view shows.
    private(set) var runsHeadlessChecks = false
    /// cortlandd scans those sessions' turns for risky changes (`risk_alarm`).
    /// A remote window leaves the host's alone.
    private(set) var scansRisk = false
    /// cortlandd said it is handing over to a newer build (`--takeover`): when
    /// the channel closes, the new one is about to answer.
    private(set) var daemonUpgrading = false
    /// What the host calls this window, to tell it from the others.
    private(set) var windowID: String?
    /// The window this one displaced by attaching, as the host calls it.
    private(set) var tookOverFrom: String?

    var onStateEvent: (([String: JSONValue]) -> Void)?
    var onForwardRequest: ((ForwardRequestMessage) -> Void)?
    var onDisconnect: (() -> Void)?
    /// Another window took over, by this name. The channel is about to close.
    var onDisplaced: ((String) -> Void)?

    private var connection: DaemonControlConnection?
    /// Counts `detach`es: an `attach(to:)` that answers after one is let go.
    private var attempt = 0

    /// Connects to `cortlandd`, performs `Hello`/`HelloAck` and
    /// `WindowAttach`/`WindowAttachAck` within `timeout` seconds.
    /// Returns true only when `cortlandd` acknowledges `ok == true` and
    /// `ownsControlSocket == true`.
    @discardableResult
    func attach(
        launcher: DaemonLauncher,
        controlSocketPath: String? = nil,
        configPath: String? = nil,
        sessionAutoApprove: Bool = false,
        windowEnv: [String]? = nil,
        termProgramVersion: String? = nil,
        approvalModeFilePath: String? = nil,
        shimDirectoryPath: String? = nil,
        initialTasks: [JSONValue]? = nil,
        initialParentOf: [String: String]? = nil,
        timeout: TimeInterval = 2.0
    ) -> Bool {
        detach()
        lastError = nil
        snapshot = [:]

        let request = WindowAttachRequest(
            controlSocketPath: controlSocketPath,
            configPath: configPath,
            sessionAutoApprove: sessionAutoApprove,
            windowEnv: windowEnv,
            termProgramVersion: termProgramVersion,
            approvalModeFilePath: approvalModeFilePath,
            shimDirectoryPath: shimDirectoryPath,
            initialTasks: initialTasks,
            initialParentOf: initialParentOf,
            // Leaves a headless session's checks to cortlandd, even while showing it.
            headlessChecks: true
        )
        switch DaemonControlConnection.performAttach(.local(launcher), request, timeout: timeout) {
        case .failure(let error):
            lastError = error.description
            return false
        case .success(let attached):
            take(attached)
            return true
        }
    }

    /// Attaches a remote window to its host, off the main thread. On success
    /// `link` has the token its panes need.
    func attach(to link: RemoteLink, _ request: WindowAttachRequest, timeout: TimeInterval = 5,
                then: @escaping @MainActor @Sendable (WindowAttachError?) -> Void) {
        detach()
        lastError = nil
        snapshot = [:]
        daemonUpgrading = false
        let attempt = attempt
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = DaemonControlConnection.performAttach(.remote(link), request, timeout: timeout)
            DispatchQueue.main.async {
                guard let self, self.attempt == attempt else {
                    if case .success(let attached) = result { attached.connection.close() }
                    return
                }
                switch result {
                case .failure(let error):
                    self.lastError = error.description
                    then(error)
                case .success(let attached):
                    link.windowToken = attached.ack.windowToken
                    self.take(attached)
                    // Its host's tasks, never this Mac's.
                    self.ownsTasks = true
                    then(nil)
                }
            }
        }
    }

    private func take(_ attached: DaemonControlConnection.Attached) {
        isAttached = true
        ownsControlSocket = attached.ack.ownsControlSocket
        ownsTasks = attached.ownsTasks
        snapshot = attached.ack.snapshot ?? [:]
        windowID = attached.ack.windowId
        tookOverFrom = attached.ack.displacedPrevious == true ? Self.name(of: attached.ack.previousWindow?.label) : nil
        runsHeadlessChecks = attached.ack.capabilities?.contains("headless_checks") == true
        scansRisk = RemoteWindow.current == nil && attached.ack.capabilities?.contains("risk_alarm") == true
        let conn = attached.connection
        connection = conn
        conn.startAsyncIO(
            onFrame: { [weak self, weak conn] message in
                MainActor.assumeIsolated {
                    guard let self, let conn, self.connection === conn else { return }
                    self.handleIncoming(message)
                }
            },
            onDisconnect: { [weak self, weak conn] in
                MainActor.assumeIsolated {
                    guard let self, let conn, self.connection === conn else { return }
                    self.handleDisconnected()
                }
            }
        )
    }

    func detach() {
        attempt += 1
        let old = connection
        connection = nil
        isAttached = false
        ownsControlSocket = false
        ownsTasks = false
        old?.close()
    }

    func sendWindowUpdate(_ update: [String: JSONValue]) {
        guard isAttached, let connection else { return }
        connection.send(.windowUpdate(update))
    }

    func sendForwardResponse(reqId: Int, response: [String: JSONValue]) {
        guard isAttached, let connection else { return }
        connection.send(.forwardResponse(ForwardResponseMessage(reqId: reqId, response: response)))
    }

    private func handleIncoming(_ message: DaemonMessage) {
        guard isAttached else { return }
        switch message {
        case .stateEvent(let event):
            if event["kind"]?.stringValue == "upgrading" {
                daemonUpgrading = true
                return
            }
            if event["kind"]?.stringValue == "window_displaced" {
                onDisplaced?(Self.name(of: event["by"]?.objectValue?["label"]?.stringValue))
                return
            }
            onStateEvent?(event)
        case .forwardRequest(let req):
            onForwardRequest?(req)
        default:
            break
        }
    }

    /// What to call another window that gave `label`.
    nonisolated static func name(of label: String?) -> String {
        let label = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return label.isEmpty ? "another window" : label
    }

    private func handleDisconnected() {
        guard isAttached else { return }
        isAttached = false
        ownsControlSocket = false
        ownsTasks = false
        connection = nil
        onDisconnect?()
    }
}

/// Why a window couldn't attach.
nonisolated struct WindowAttachError: Error, CustomStringConvertible {
    let description: String
    /// Another window has it.
    var alreadyAttached = false
    /// That window's name, if this one can take over from it.
    var canTakeOverFrom: String?
    /// Or attach beside it.
    var canAttachAlongside = false
    /// The protocol a cortlandd speaks that this Cortland doesn't.
    var otherProtocol: Int?
}

// MARK: - Non-isolated socket transport

private nonisolated final class DaemonControlConnection: @unchecked Sendable {
    struct Attached {
        let connection: DaemonControlConnection
        let ack: WindowAttachAck
        let ownsTasks: Bool
    }

    private let readQueue = DispatchQueue(label: "app.cortland.daemon.control.read", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "app.cortland.daemon.control.write", qos: .userInitiated)
    private var fd: Int32
    private var decoder: DaemonFrameDecoder
    private var source: (any DispatchSourceRead)?
    private var readBuffer = [UInt8](repeating: 0, count: 16 * 1024)
    private let stateLock = NSLock()
    private var closed = false

    private init(fd: Int32, decoder: DaemonFrameDecoder) {
        self.fd = fd
        self.decoder = decoder
    }

    deinit {
        close()
    }

    static func performAttach(_ link: DaemonLink, _ request: WindowAttachRequest,
                              timeout: TimeInterval) -> Result<Attached, WindowAttachError> {
        let deadline = Date().addingTimeInterval(max(0.1, timeout))
        func remaining() -> TimeInterval { max(0.001, deadline.timeIntervalSinceNow) }

        let fd: Int32
        do {
            fd = try link.connect(timeout: remaining())
        } catch {
            return .failure(WindowAttachError(description: "cannot connect to cortlandd: \(error)"))
        }

        // Non-blocking for all bounded poll-based startup I/O so a silent daemon
        // can never hang past `deadline`.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var decoder = DaemonFrameDecoder()

        func fail(_ reason: String, otherProtocol: Int? = nil) -> Result<Attached, WindowAttachError> {
            Darwin.close(fd)
            return .failure(WindowAttachError(description: reason, otherProtocol: otherProtocol))
        }

        guard writeMessage(.hello(version: DaemonProtocol.protocolVersion), to: fd, deadline: deadline) else {
            return fail("failed to send Hello")
        }
        guard let helloFrame = readFrame(from: fd, decoder: &decoder, deadline: deadline),
              case .helloAck(let helloAck)? = try? DaemonMessage(frame: helloFrame) else {
            return fail("did not receive HelloAck")
        }
        guard helloAck.ok, helloAck.serverVersion >= 2 else {
            let version = Int(helloAck.serverVersion)
            return fail(helloAck.error ?? "incompatible cortlandd version",
                        otherProtocol: version == Int(DaemonProtocol.protocolVersion) ? nil : version)
        }

        if link.remote != nil, let theirs = helloAck.buildId, theirs != DaemonBuild.id() {
            Log.info("The host's cortlandd is build \(theirs); this Cortland is \(DaemonBuild.id())", category: "daemon")
        }

        guard writeMessage(.windowAttach(request), to: fd, deadline: deadline) else {
            return fail("failed to send WindowAttach")
        }
        guard let ackFrame = readFrame(from: fd, decoder: &decoder, deadline: deadline) else {
            return fail("timed out waiting for WindowAttachAck")
        }
        if ackFrame.frameType == .error {
            let errText = String(decoding: ackFrame.payload, as: UTF8.self)
            return fail(errText.isEmpty ? "unknown frame type" : errText)
        }
        guard case .windowAttachAck(let ack)? = try? DaemonMessage(frame: ackFrame) else {
            return fail("unexpected frame in response to WindowAttach")
        }
        guard ack.ok else {
            Darwin.close(fd)
            return .failure(WindowAttachError(
                description: ack.error ?? "WindowAttach rejected", alreadyAttached: ack.alreadyAttached == true,
                canTakeOverFrom: ack.supportsTakeover == true ? DaemonControlClient.name(of: ack.attachedWindow?.label) : nil,
                canAttachAlongside: ack.supportsMultiAttach == true))
        }
        guard ack.ownsControlSocket || link.remote != nil else {
            return fail("cortlandd does not own control socket")
        }

        let snap = ack.snapshot ?? [:]
        let daemonOwnsTasks = ack.ownsTasks == true || (snap["tasks"] != nil && snap["parentOf"] != nil)
        let conn = DaemonControlConnection(fd: fd, decoder: decoder)
        return .success(Attached(connection: conn, ack: ack, ownsTasks: daemonOwnsTasks))
    }

    func startAsyncIO(
        onFrame: @escaping @Sendable (DaemonMessage) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        readQueue.async { [self] in
            let currentFd = fd
            guard currentFd >= 0 else { return }
            let src = DispatchSource.makeReadSource(fileDescriptor: currentFd, queue: readQueue)
            src.setEventHandler { [self] in
                readAvailable(onFrame: onFrame, onDisconnect: onDisconnect)
            }
            src.setCancelHandler { [self] in
                let f = self.fd
                self.fd = -1
                if f >= 0 {
                    shutdown(f, SHUT_RDWR)
                    Darwin.close(f)
                }
            }
            source = src
            src.resume()
            // Drain any frames that arrived alongside WindowAttachAck.
            drainDecodedFrames(onFrame: onFrame, onDisconnect: onDisconnect)
        }
    }

    func send(_ message: DaemonMessage) {
        guard let bytes = try? message.encoded() else { return }
        writeQueue.async { [self] in
            let isClosed = stateLock.withLock { closed }
            guard !isClosed, fd >= 0 else { return }
            _ = Self.writeAll(bytes, to: fd, deadline: Date().addingTimeInterval(5))
        }
    }

    func close() {
        let shouldCancel = stateLock.withLock { () -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard shouldCancel else { return }
        readQueue.async { [self] in
            if let src = source {
                source = nil
                src.cancel()
            } else if fd >= 0 {
                let f = fd
                fd = -1
                shutdown(f, SHUT_RDWR)
                Darwin.close(f)
            }
        }
    }

    private func readAvailable(
        onFrame: @escaping @Sendable (DaemonMessage) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        var ended = false
        while fd >= 0 {
            let n = Darwin.read(fd, &readBuffer, readBuffer.count)
            if n > 0 {
                decoder.append(Data(readBuffer[..<n]))
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN || errno == EWOULDBLOCK { break }
            ended = true
            break
        }
        drainDecodedFrames(onFrame: onFrame, onDisconnect: onDisconnect)
        if ended {
            close()
            DispatchQueue.main.async { onDisconnect() }
        }
    }

    private func drainDecodedFrames(
        onFrame: @escaping @Sendable (DaemonMessage) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        do {
            while let frame = try decoder.next() {
                if let msg = try? DaemonMessage(frame: frame) {
                    DispatchQueue.main.async { onFrame(msg) }
                }
            }
        } catch {
            close()
            DispatchQueue.main.async { onDisconnect() }
        }
    }

    private static func writeMessage(_ message: DaemonMessage, to fd: Int32, deadline: Date) -> Bool {
        guard let bytes = try? message.encoded() else { return false }
        return writeAll(bytes, to: fd, deadline: deadline)
    }

    private static func writeAll(_ data: Data, to fd: Int32, deadline: Date) -> Bool {
        var sent = 0
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while sent < raw.count {
                let remMs = Int32(max(1, Int(deadline.timeIntervalSinceNow * 1000)))
                guard deadline.timeIntervalSinceNow > 0 else { return false }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let rc = poll(&pfd, 1, remMs)
                if rc < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if rc == 0 { return false }
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n > 0 {
                    sent += n
                    continue
                }
                if n < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return false
            }
            return true
        }
    }

    private static func readFrame(from fd: Int32, decoder: inout DaemonFrameDecoder, deadline: Date) -> DaemonFrame? {
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            do {
                if let frame = try decoder.next() { return frame }
            } catch {
                return nil
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            let remMs = Int32(max(1, Int(remaining * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, remMs)
            if rc < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if rc == 0 { return nil }
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                decoder.append(Data(buf[..<n]))
                continue
            }
            if n < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            return nil
        }
    }
}
