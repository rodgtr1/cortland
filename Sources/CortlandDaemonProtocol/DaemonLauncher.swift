import Darwin
import Dispatch
import Foundation

/// The cortlandd socket's location and address, shared by the daemon and its clients.
public enum DaemonSocket {
    /// Longest path that fits `sockaddr_un.sun_path` (104 bytes on macOS) with its NUL.
    public static let maxPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    /// `$CORTLAND_DAEMON_SOCKET`, else `~/Library/Application Support/Cortland/run/cortlandd.sock`.
    /// Not in `$TMPDIR`: macOS deletes old files there, which would cut off a
    /// daemon that is still running sessions.
    public static func defaultPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let path = environment["CORTLAND_DAEMON_SOCKET"], !path.isEmpty { return path }
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent("Library/Application Support/Cortland/run/cortlandd.sock")
    }

    /// `$CORTLAND_SOCKET_PATH` if set and non-empty, else `~/.config/cortland/cortland.sock`.
    public static func defaultControlPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let path = environment["CORTLAND_SOCKET_PATH"], !path.isEmpty { return path }
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent(".config/cortland/cortland.sock")
    }

    /// True when a process is actively listening on the Unix socket at `path`.
    public static func isControlSocketAlive(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        guard let rc = withAddress(path, { Darwin.connect(fd, $0, $1) }) else { return false }
        return rc == 0 || errno == EINPROGRESS
    }

    /// Calls `body` with the socket address for `path`, or returns nil when the path is too long.
    public static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathBytes else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// True when the process on the other end of `fd` runs as this user.
    public static func peerIsSameUser(_ fd: Int32) -> Bool {
        var uid = uid_t.max, gid = gid_t.max
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    /// Connects to `path`. The returned descriptor is blocking, close-on-exec,
    /// and reports a broken pipe as EPIPE. Throws the `errno` of the failure.
    public static func connect(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DaemonConnectError.system(errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard let rc = withAddress(path, { Darwin.connect(fd, $0, $1) }) else {
            close(fd)
            throw DaemonConnectError.pathTooLong(path)
        }
        if rc != 0 {
            let err = errno
            close(fd)
            throw DaemonConnectError.system(err)
        }
        guard peerIsSameUser(fd) else {
            close(fd)
            throw DaemonConnectError.wrongUser
        }
        return fd
    }
}

public enum DaemonConnectError: Error, Equatable, Sendable {
    case pathTooLong(String)
    /// Another user's process is listening on the socket.
    case wrongUser
    case system(Int32)
    /// cortlandd could not be started (the `posix_spawn` error).
    case spawnFailed(Int32)
    /// cortlandd was started but did not answer in time.
    case timedOut
}

/// Connects to cortlandd, starting it first when nothing answers on the socket.
/// `connect` blocks, so call it off the main thread.
public struct DaemonLauncher: Sendable {
    public struct Connection: Sendable {
        /// The connected socket, before Hello. The caller closes it.
        public let fd: Int32
        /// The daemon's pid when this call started it. If another daemon won a
        /// simultaneous start, this process has exited and `fd` is the winner's.
        public let startedPid: pid_t?
    }

    public var socketPath: String
    public var binaryPath: String
    public var environment: [String: String]
    public var controlSocketPath: String?
    public var configPath: String?
    /// The build `binaryPath` is (`DaemonBuild.id`). When set, the first connect
    /// finds out which build is running, and a different one is replaced live
    /// (`cortlandd --takeover`) with every session kept. Nil: any build will do.
    public var buildId: String?

    public init(socketPath: String, binaryPath: String,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                controlSocketPath: String? = nil, configPath: String? = nil, buildId: String? = nil) {
        self.socketPath = socketPath
        self.binaryPath = binaryPath
        self.environment = environment
        self.controlSocketPath = controlSocketPath
        self.configPath = configPath
        self.buildId = buildId
    }

    /// What `upgradeIfStale` found.
    public enum Upgrade: Equatable, Sendable {
        /// No daemon was running.
        case notRunning
        /// The daemon running is this build (or no build was asked for, or it was checked already).
        case current
        /// A protocol v1 daemon, which can't hand its sessions over: left alone.
        case legacy
        /// A different build handed every session to this one.
        case upgraded(from: String)
        /// The takeover didn't happen; the old daemon still serves its sessions.
        case failed(String)
    }

    /// Held while starting a daemon, so panes opening together start one.
    private static let startLock = NSLock()
    /// Under `startLock`: the last start that failed.
    nonisolated(unsafe) private static var lastFailure: (launcher: DaemonLauncher, error: any Error, at: DispatchTime)?
    /// Under `startLock`: sockets whose daemon's build this process has checked.
    nonisolated(unsafe) private static var checkedBuilds: Set<String> = []
    /// Under `startLock`: by socket, the running daemon that check couldn't
    /// replace (`.legacy` or `.failed`).
    nonisolated(unsafe) private static var unreplaced: [String: Upgrade] = [:]

    public func connect(timeout: TimeInterval = 3) throws -> Connection {
        if buildId != nil { _ = upgradeIfStale() }
        if let fd = try connectIfListening() { return Connection(fd: fd, startedPid: nil) }
        let asked = DispatchTime.now()
        return try Self.startLock.withLock {
            if let fd = try connectIfListening() { return Connection(fd: fd, startedPid: nil) }
            // It failed while this waited for it, so don't wait as long again.
            if let last = Self.lastFailure, last.at >= asked,
               last.launcher.socketPath == socketPath, last.launcher.binaryPath == binaryPath { throw last.error }
            do {
                return try startAndConnect(timeout: timeout)
            } catch {
                Self.lastFailure = (self, error, .now())
                throw error
            }
        }
    }

    /// Once per socket in this process: when a different build of cortlandd is
    /// running there, starts this build with `--takeover` and waits (at most
    /// `timeout`) until it answers in the old one's place. Blocks.
    @discardableResult
    public func upgradeIfStale(timeout: TimeInterval = 10) -> Upgrade {
        guard let buildId, !buildId.isEmpty else { return .current }
        return Self.startLock.withLock {
            guard Self.checkedBuilds.insert(socketPath).inserted else { return .current }
            let found = checkBuild(timeout: timeout)
            switch found {
            case .legacy, .failed: Self.unreplaced[socketPath] = found
            default: break
            }
            return found
        }
    }

    /// The running cortlandd this build couldn't replace (`.legacy` or
    /// `.failed`): its sessions, and every command newer than it, stay on the
    /// older build. Nil when there's none. Waits for the build check, making
    /// it if no connect has yet. Blocks.
    public func unreplacedDaemon() -> Upgrade? {
        _ = upgradeIfStale()
        return Self.startLock.withLock { Self.unreplaced[socketPath] }
    }

    /// `upgradeIfStale`'s check, under `startLock`.
    private func checkBuild(timeout: TimeInterval) -> Upgrade {
        guard let buildId else { return .current }
        guard let running = runningBuild() else { return .notRunning }
        guard running.ok, running.version >= 2 else { return .legacy }
        if running.build == buildId { return .current }
        let pid: pid_t
        do {
            pid = try start(takeover: true)
        } catch {
            return .failed("cannot start cortlandd --takeover: \(error)")
        }
        let deadline = DispatchTime.now() + timeout
        repeat {
            usleep(50_000)
            if runningBuild()?.build == buildId { return .upgraded(from: running.build) }
            // It gave up: a build before takeovers, say, which can't hand over.
            if kill(pid, 0) != 0, errno == ESRCH {
                return .failed("cortlandd --takeover exited; build \(running.build) keeps its sessions")
            }
        } while DispatchTime.now() < deadline
        return .failed("build \(buildId) did not take over from \(running.build) in time")
    }

    /// The HelloAck of the daemon on the socket, or nil when none answers.
    private func runningBuild() -> (version: UInt32, ok: Bool, build: String)? {
        guard let fd = try? connectIfListening() else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        guard (try? HandoffIO.writeFrame(fd, DaemonMessage.hello(version: DaemonProtocol.protocolVersion).frame,
                                         timeoutMs: 2000)) != nil,
              let frame = try? HandoffIO.readFrame(fd, timeoutMs: 2000),
              case .helloAck(let ack)? = try? DaemonMessage(frame: frame) else { return nil }
        return (ack.serverVersion, ack.ok, ack.text)
    }

    private func startAndConnect(timeout: TimeInterval) throws -> Connection {
        let pid = try start()
        let deadline = DispatchTime.now() + timeout
        repeat {
            usleep(20_000)
            if let fd = try connectIfListening() { return Connection(fd: fd, startedPid: pid) }
        } while DispatchTime.now() < deadline
        throw DaemonConnectError.timedOut
    }

    private func connectIfListening() throws -> Int32? {
        do {
            return try DaemonSocket.connect(socketPath)
        } catch DaemonConnectError.system(let err) where err == ENOENT || err == ECONNREFUSED {
            return nil
        }
    }

    /// posix_spawn rather than fork: the app is multithreaded. The daemon leads
    /// its own session, so it outlives the app, and inherits no descriptors.
    private func start(takeover: Bool = false) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var signals = sigset_t()
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attr, &signals)
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attr, &signals)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                              | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        var arguments: [String] = [binaryPath, "--socket", socketPath]
        if let controlSocketPath, !controlSocketPath.isEmpty {
            arguments += ["--control-socket", controlSocketPath]
        }
        if let configPath, !configPath.isEmpty {
            arguments += ["--config", configPath]
        }
        if takeover { arguments.append("--takeover") }
        let variables: [String] = environment.map { "\($0.key)=\($0.value)" }
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = variables.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, binaryPath, &actions, &attr, &argv, &envp)
        guard rc == 0 else { throw DaemonConnectError.spawnFailed(rc) }

        // Reap the daemon if it exits while this process is still running. The
        // handler's reference keeps the source alive until then.
        let child = pid
        let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler {
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0, errno == EINTR {}
            source.cancel()
        }
        source.resume()
        return pid
    }
}
