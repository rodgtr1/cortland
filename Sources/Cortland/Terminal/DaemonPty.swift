import AppKit
import CortlandDaemonProtocol
import Darwin

/// A pane's program run by cortlandd, over one connection per pane.
final class DaemonPty: PtyBackend {
    /// How to reach cortlandd, or nil to run panes in this process.
    static var launcher = initialLauncher(environment: ProcessInfo.processInfo.environment)

    /// The cortlandd that runs this process's panes: a remote window's host's,
    /// else this Mac's. Nil to run them in this process.
    static var link: DaemonLink? { RemoteWindow.current.map { .remote($0.link) } ?? launcher.map(DaemonLink.local) }

    /// Nil in tests, which would otherwise use the person's own sessions.
    static func initialLauncher(environment: [String: String]) -> DaemonLauncher? {
        TestProcess.isRunning ? nil : launcher(environment: environment)
    }

    /// cortlandd sits next to the app's executable. An app in a bundle that has
    /// one uses it unless `CORTLAND_DAEMON_PANES=0`; run from .build, only with
    /// `=1`, so as not to share the installed app's sessions.
    static func launcher(environment: [String: String],
                         executable: URL? = Bundle.main.executableURL) -> DaemonLauncher? {
        guard let directory = executable?.deletingLastPathComponent() else { return nil }
        let binary = directory.appendingPathComponent("cortlandd").path
        switch environment["CORTLAND_DAEMON_PANES"] {
        case "0": return nil
        case "1": break
        default:
            guard directory.path.hasSuffix(".app/Contents/MacOS"),
                  FileManager.default.isExecutableFile(atPath: binary) else { return nil }
        }
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        let configPath = (home as NSString).appendingPathComponent(".config/cortland/config.toml")
        return DaemonLauncher(socketPath: DaemonSocket.defaultPath(environment: environment),
                              binaryPath: binary, environment: environment,
                              controlSocketPath: DaemonSocket.defaultControlPath(environment: environment),
                              configPath: configPath,
                              // A different build running is replaced live, keeping its sessions.
                              buildId: DaemonBuild.id(environment: environment))
    }

    /// What quitting does with the sessions.
    struct QuitPlan {
        /// Busy ones run on. Otherwise every session in cortlandd ends.
        var keepRunning = false
    }

    /// Asked on quitting.
    static var quitPlan: () -> QuitPlan = { QuitPlan() }

    /// `replaying` is running too, with the session's past output still coming.
    /// `away`: a remote window's host can't be reached, or closed the
    /// connection. The session may well run on, and another DaemonPty takes it up.
    private enum State { case idle, connecting, replaying, running, away, ended }

    /// The session started, under this id.
    var onStart: (String) -> Void = { _ in }
    /// Where a remote host started it, before `onStart`.
    private(set) var startedIn: String?
    /// The host started it in a sandbox.
    private(set) var startedSandboxed = false
    /// Attached to the session: the size its past output, which follows, was
    /// written for, and whether its program has ended.
    var onAttach: (TerminalSize, Bool) -> Void = { _, _ in }
    /// The daemon-owned agent state carried on `Attached` (0x06), if any.
    private(set) var attachedAgentState: AgentStateSnapshot?
    /// Whether the host said a program was running as this attached.
    private(set) var attachedBusy = false
    /// All the past output has gone to `onOutput`.
    var onReplayDone: () -> Void = {}
    /// The session to attach to is gone, or another client has it.
    var onUnavailable: (String) -> Void = { _ in }
    /// It's `isAway` from now on.
    var onAway: () -> Void = {}
    /// Attaching leaves a headless worker headless (the Agents inbox's agent
    /// view), where an attach otherwise makes it a pane's.
    var keepHeadless = false
    /// Attaching takes the session from the client that has it, rather than
    /// leaving it alone: the agent view's, as its worker is kept in a tab.
    var takesOver = false
    /// It takes up a session whose connection was lost: an attach that fails
    /// leaves it away, to be tried again.
    var returns = false

    private let link: DaemonLink
    private let onOutput: (ArraySlice<UInt8>) -> Void
    private let onExit: (Int32?) -> Void
    private let onFailure: (String, [UInt8]) -> Void
    private let connection = DaemonConnection()
    private var state = State.idle
    /// The connection was lost, so the session may still be running.
    private var isLost = false
    /// What was typed before the program started.
    private var earlyInput: [UInt8] = []
    /// The connection to the host that this started on (`RemoteLink`).
    private var generation = 0
    private var spawnSize = TerminalSize(cols: 80, rows: 24)
    private var size = TerminalSize(cols: 80, rows: 24)

    /// - Parameter onExit: the program ended, with its exit code (-1 for a signal),
    ///   or nil when the connection was lost.
    /// - Parameter onFailure: the program could not be started: why, and what has
    ///   been typed meanwhile.
    init(link: DaemonLink,
         onOutput: @escaping (ArraySlice<UInt8>) -> Void,
         onExit: @escaping (Int32?) -> Void,
         onFailure: @escaping (String, [UInt8]) -> Void) {
        self.link = link
        self.onOutput = onOutput
        self.onExit = onExit
        self.onFailure = onFailure
    }

    convenience init(launcher: DaemonLauncher,
                     onOutput: @escaping (ArraySlice<UInt8>) -> Void,
                     onExit: @escaping (Int32?) -> Void,
                     onFailure: @escaping (String, [UInt8]) -> Void) {
        self.init(link: .local(launcher), onOutput: onOutput, onExit: onExit, onFailure: onFailure)
    }

    /// A session nobody shows could never be reached again. A host's can: its
    /// next window opens a tab for it.
    deinit {
        if link.remote == nil { connection.kill() } else { connection.detach() }
    }

    var isRunning: Bool { isConnectedOrConnecting || state == .away || (returns && state == .idle) }

    private var isConnectedOrConnecting: Bool { state == .connecting || state == .replaying || state == .running }

    var isAway: Bool { state == .away }

    /// What's typed goes nowhere, and isn't kept: the window has lost its host,
    /// or this pane has.
    var ignoresInput: Bool { state == .away || hasLostHost || (link.remote != nil && RemoteWindow.current?.isConnected == false) }

    /// 0 for a program on another machine, whose pid means nothing here.
    var pid: pid_t { link.remote == nil ? connection.pid : 0 }

    /// From the kernel: the daemon holds the PTY, and asking it would mean waiting.
    var foregroundGroup: pid_t {
        guard state == .replaying || state == .running, pid > 0 else { return 0 }
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &length, nil, 0) == 0, length > 0 else { return 0 }
        return info.kp_eproc.e_tpgid
    }

    func start(_ program: PtyProgram, size: winsize) {
        guard state == .idle else { return }
        _ = Self.closeSessionsOnQuit
        state = .connecting
        // A new tab's view has no size yet, and says 2 by 1. A shell's prompt would
        // then take several rows, and drawing it again at the real size would erase
        // what's above it: what a sandboxed pane says first (`PaneLaunch`).
        if size.ws_row > 1 { spawnSize = TerminalSize(size) }
        self.size = spawnSize
        // What reopening it needs, should session.json not know it.
        var meta = program.sandboxMeta
        if let command = program.command { meta["argv"] = .array(command.map(JSONValue.string)) }
        if let id = program.sessionID { meta["paneId"] = .string(id) }
        if let name = program.name { meta["name"] = .string(name) }
        let request = SpawnRequest(
            sessionId: program.sessionID, program: program.executable, args: program.args, cwd: program.currentDirectory,
            env: program.environment, replaceEnv: true, cols: spawnSize.cols, rows: spawnSize.rows,
            pixelWidth: spawnSize.pixelWidth, pixelHeight: spawnSize.pixelHeight,
            meta: meta, argv0: program.execName
        )
        open(.spawn(request))
    }

    private func open(_ request: DaemonConnection.Request) {
        generation = link.remote?.generation ?? 0
        connection.open(link, request) { [weak self] in self?.handle($0) }
    }

    /// Starts a pane's program on the window's host, which chooses the shell,
    /// environment and sandbox rules.
    func start(onHost program: HostProgram, size: winsize) {
        guard state == .idle else { return }
        _ = Self.closeSessionsOnQuit
        state = .connecting
        if size.ws_row > 1 { spawnSize = TerminalSize(size) }
        self.size = spawnSize
        var meta: [String: JSONValue] = ["paneId": .string(program.paneID)]
        if let name = program.name { meta["name"] = .string(name) }
        var confine: [String: JSONValue]?
        if let within = program.sandbox.within {
            confine = ["root": .string(within.root)]
            if let hosts = within.hosts { confine?["hostsAtMost"] = .array(hosts.map(JSONValue.string)) }
        }
        let allowNetwork = program.sandbox.within?.allowNetwork == false ? false : program.sandbox.allowNetwork
        let request = SpawnRequest(
            preparedByHost: program.command, cwd: program.directory, cols: spawnSize.cols, rows: spawnSize.rows,
            pixelWidth: spawnSize.pixelWidth, pixelHeight: spawnSize.pixelHeight, sandbox: program.sandbox.sandboxed,
            sandboxAllowNetwork: allowNetwork, sandboxConfine: confine, meta: meta, windowToken: link.remote?.windowToken
        )
        open(.spawn(request))
    }

    /// Takes up a session that is already there. A failure never ends it.
    /// - Parameter size: the pane's, for a host whose answer doesn't say the
    ///   session's own: it is resized first, and its past output is written for this.
    func attach(to session: String, size: winsize? = nil) {
        guard state == .idle else { return }
        _ = Self.closeSessionsOnQuit
        state = .connecting
        let size = size.map(TerminalSize.init)
        if let size { self.size = size }
        open(.attach(session, keepHeadless: keepHeadless, takeOver: takesOver, size: size))
    }

    /// Lets go of the session and leaves it running. Nothing follows.
    func detach() {
        state = .ended
        connection.detach()
    }

    func send(_ data: ArraySlice<UInt8>) {
        if ignoresInput { return }
        switch state {
        case .connecting: earlyInput += data
        case .replaying, .running: connection.sendInput(Data(data))
        case .idle, .away, .ended: break
        }
    }

    func resize(_ size: @autoclosure () -> winsize) {
        if state == .replaying { return }  // the terminal has the session's size, not the pane's
        self.size = TerminalSize(size())
        if state == .running { connection.send(.resize(self.size)) }
    }

    func terminate() {
        if state == .away || (isRunning && hasLostHost) {
            state = .ended
            connection.detach()
            if let session = connection.session { RemoteWindow.current?.end(session) }
            return
        }
        state = .ended
        if isLost {
            isLost = false
            connection.killLost(through: link)
        } else {
            connection.kill()
        }
    }

    private func handle(_ event: DaemonConnection.Event) {
        guard isConnectedOrConnecting else { return }
        switch event {
        case .lost where link.remote != nil: goAway()
        case .displaced:
            // Not an answer to a connection from before the window took over again.
            if !hasLostHost { RemoteWindow.current?.paneDisplaced() }
            goAway()
        case .failed where hasLostHost || returns, .unavailable where hasLostHost: goAway()
        case .spawned(let id, let directory, let sandboxed):
            state = .running
            startedIn = directory
            startedSandboxed = sandboxed
            onStart(id)
            if size != spawnSize { connection.send(.resize(size)) }
            connection.sendInput(Data(earlyInput))
            earlyInput = []
        case .attached(let size, let exited, let agentState, let busy):
            state = .replaying
            attachedAgentState = agentState
            attachedBusy = busy
            onAttach(size, exited)
            connection.sendInput(Data(earlyInput))
            earlyInput = []
        case .replayDone:
            guard state == .replaying else { return }
            state = .running
            onReplayDone()
        case .unavailable(let reason):
            state = .ended
            onUnavailable(reason)
        case .failed(let reason):
            state = .ended
            onFailure(reason, earlyInput)
        case .output(let bytes):
            onOutput(bytes)
        case .exited(let code):
            end(code)
        case .lost:
            isLost = true
            onOutput(ArraySlice("\r\n[Lost the connection to cortlandd]\r\n".utf8))
            end(nil)
        }
    }

    /// The connection to the host that this started on is over.
    private var hasLostHost: Bool {
        guard let remote = link.remote else { return false }
        return !remote.isConnected || remote.generation != generation
    }

    /// The window says so itself, or the pane is soon back. It keeps its last screen.
    private func goAway() {
        state = .away
        earlyInput = []
        onAway()
    }

    private func end(_ code: Int32?) {
        state = .ended
        // The view's reader takes each piece of output one turn of the main queue
        // later; the exit comes after the last of it.
        DispatchQueue.main.async { [onExit] in onExit(code) }
    }

    static let closeSessionsOnQuit: any NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification, object: nil, queue: nil
    ) { _ in
        MainActor.assumeIsolated {
            if let remote = link?.remote {
                // A host's sessions all run on, idle shells too.
                // With no host there is nothing to wait for.
                if remote.isConnected { DaemonConnection.closeAll(ending: [], timeout: 2) }
                RemoteWindow.current?.close()
            } else {
                closeSessions(quitPlan(), timeout: 2)
            }
        }
    }

    private static func closeSessions(_ plan: QuitPlan, timeout: TimeInterval) {
        let deadline = Date() + timeout
        // One answer to wait for, in at most half the time.
        func ask(_ message: DaemonMessage) -> DaemonMessage? {
            link.flatMap { try? DaemonConnection.ask(message, through: $0, timeout: timeout / 4) }
        }
        if plan.keepRunning {
            var sessions: [SessionInfo] = []
            if DaemonConnection.anyOpen, case .sessionList(let list)? = ask(.list) { sessions = list.sessions }
            // Only what is known to be a shell at its prompt ends.
            let idle = sessions.filter { $0.busy == false && !$0.exited }
            DaemonConnection.closeAll(ending: Set(idle.map(\.sessionId)), timeout: max(0, deadline.timeIntervalSinceNow))
        } else {
            // Every session in cortlandd ends, as with End All Sessions: headless
            // workers, lost ones and those no pane shows too. Half the time is
            // kept for KillAll's answer.
            DaemonConnection.closeAll(ending: nil, timeout: max(0, deadline.timeIntervalSinceNow - timeout / 2))
            _ = ask(.killAll)
        }
    }
}

private extension TerminalSize {
    init(_ size: winsize) {
        self.init(cols: Int(size.ws_col), rows: Int(size.ws_row),
                  pixelWidth: Int(size.ws_xpixel), pixelHeight: Int(size.ws_ypixel))
    }
}

/// A program for a remote window's host to start.
struct HostProgram {
    let paneID: String
    var name: String?
    /// Nil: a shell.
    var command: [String]?
    /// Nil: the host's home folder.
    var directory: String?
    var sandbox = PaneSandboxChoice()
}

/// A pane's connection to cortlandd. Everything that can block runs on its two
/// queues; events come back on the main queue, in order.
nonisolated final class DaemonConnection: @unchecked Sendable {
    enum Request: Sendable {
        case spawn(SpawnRequest)
        /// Without a size, the session keeps its own.
        case attach(String, keepHeadless: Bool = false, takeOver: Bool = false, size: TerminalSize? = nil)
    }

    enum Event: Sendable {
        case spawned(String, directory: String?, sandboxed: Bool)
        case attached(TerminalSize, exited: Bool, agentState: AgentStateSnapshot?, busy: Bool)
        case replayDone
        /// The session could not be started, or attached to. Nothing follows.
        case failed(String)
        /// The session to attach to is gone, or another client has it. Nothing follows.
        case unavailable(String)
        /// Another window took over the host's sessions. Nothing follows.
        case displaced
        case output(ArraySlice<UInt8>)
        case exited(Int32)
        /// The connection dropped with the program still running.
        case lost
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        /// cortlandd closed the connection.
        let closed: Bool
        init(_ description: String, closed: Bool = false) {
            self.description = description
            self.closed = closed
        }
    }

    private struct Unavailable: Error {
        let reason: String
    }

    private struct Displaced: Error {}

    /// How this side closed the connection.
    private enum Ending { case killed, detached }

    /// Output waiting for the main thread past which the socket is not read, and
    /// the level at which reading resumes.
    private static let highWater = 1024 * 1024
    private static let lowWater = 256 * 1024
    /// Most bytes handed to the terminal at once, so the main thread's time slice holds.
    private static let pieceSize = 16 * 1024
    /// As SwiftTerm's LocalProcess.
    private static let timeSliceNs: UInt64 = 4_000_000
    /// How long cortlandd gets to answer.
    private static let replyTimeout: TimeInterval = 5

    /// Connects, then reads.
    private let readQueue = DispatchQueue(label: "app.cortland.terminal.daemon.read", qos: .userInitiated)
    /// Writes, which block while the daemon isn't reading.
    private let writeQueue = DispatchQueue(label: "app.cortland.terminal.daemon.write", qos: .userInitiated)

    // On readQueue.
    private var decoder = DaemonFrameDecoder()
    private var source: (any DispatchSourceRead)?
    private var suspended = false
    private var finished = false
    /// Out of step with the daemon, so what it sends is ignored.
    private var garbled = false
    /// No larger, as every pane keeps one.
    private var readBuffer = [UInt8](repeating: 0, count: 16 * 1024)
    private var isAttach = false
    /// Where to attach again after losing the connection (`reattach`).
    private var link: DaemonLink?
    private var keepsHeadless = false
    /// cortlandd said it is handing its sessions to a newer build, so losing
    /// the connection next is no reason to end the pane.
    private var upgrading = false

    // On writeQueue, from when Spawn or Attach has been sent.
    private var fd: Int32 = -1
    /// What was sent while the connection was down (`reattach`), for the next one.
    private var held: [DaemonMessage] = []
    private var heldBytes = 0
    private var reattaching = false

    // Under lock.
    private let lock = NSLock()
    private var sessionPid: pid_t = 0
    private var sessionID: String?
    /// Spawn or Attach has been sent.
    private var requestSent = false
    private var ending: Ending?
    private var onEvent: (@MainActor @Sendable (Event) -> Void)?
    private var inbox: [Event] = []
    private var inboxNext = 0
    private var inboxBytes = 0
    private var drainScheduled = false

    /// The session's pid, 0 until it has started.
    var pid: pid_t { lock.withLock { sessionPid } }

    /// The session's id, once it's known.
    var session: String? { lock.withLock { sessionID } }

    // MARK: - Starting

    func open(_ launcher: DaemonLauncher, _ request: Request, onEvent: @escaping @MainActor @Sendable (Event) -> Void) {
        open(.local(launcher), request, onEvent: onEvent)
    }

    func open(_ link: DaemonLink, _ request: Request, onEvent: @escaping @MainActor @Sendable (Event) -> Void) {
        lock.withLock {
            self.onEvent = onEvent
            if case .attach(let id, _, _, _) = request { sessionID = id }
        }
        Self.register(self)
        readQueue.async { self.connect(link, request) }
    }

    private func connect(_ link: DaemonLink, _ request: Request) {
        var fd: Int32 = -1
        var answered = false
        let started: Event
        self.link = link
        if case .attach(_, let keepHeadless, _, _) = request {
            isAttach = true
            keepsHeadless = keepHeadless
        }
        do {
            // Closing the pane ends a session there already, once it's known to be free.
            if isAttach ? lock.withLock({ ending }) == .detached : lock.withLock({ ending }) != nil {
                throw Failure("the pane was closed")
            }
            do {
                fd = try greet(link)
            } catch let failure as Failure where failure.closed {
                // It was just exiting, idle. The next one won't be.
                decoder = DaemonFrameDecoder()
                fd = try greet(link)
            }
            switch request {
            case .spawn(let spawn):
                guard lock.withLock({ ending }) == nil else { throw Failure("the pane was closed") }
                try write(.spawn(spawn), to: fd)
                didSendRequest(on: fd)
                guard case .spawned(let reply) = try receive(fd) else { throw Failure("unexpected answer to Spawn") }
                answered = true
                if reply.displaced == true { throw Displaced() }
                guard reply.ok, let pid = reply.pid, let id = reply.sessionId else {
                    throw Failure(reply.error ?? "Spawn refused")
                }
                lock.withLock {
                    sessionPid = pid_t(pid)
                    sessionID = id
                }
                started = .spawned(id, directory: reply.cwd, sandboxed: reply.sandbox == true)
            case .attach(let id, let keepHeadless, let takeOver, let size):
                try write(.list, to: fd)
                guard case .sessionList(let list) = try receive(fd) else { throw Failure("unexpected answer to List") }
                guard let session = list.sessions.first(where: { $0.sessionId == id }) else {
                    throw Unavailable(reason: "session \(id) is gone")
                }
                guard !session.attached || takeOver else { throw Unavailable(reason: "session \(id) is open elsewhere") }
                if let ending = lock.withLock({ ending }) {
                    if ending == .killed {
                        try write(.kill(sessionId: id), to: fd)
                        _ = try receive(fd)
                    }
                    throw Failure("the pane was closed")
                }
                // Locally no size: the pane may not have one yet, and the session keeps its own.
                try write(.attach(AttachRequest(sessionId: id, cols: size?.cols, rows: size?.rows,
                                                pixelWidth: size?.pixelWidth, pixelHeight: size?.pixelHeight,
                                                keepHeadless: keepHeadless ? true : nil,
                                                windowToken: link.remote?.windowToken)), to: fd)
                didSendRequest(on: fd)
                guard case .attached(let reply) = try receive(fd) else { throw Failure("unexpected answer to Attach") }
                if reply.displaced == true { throw Displaced() }
                guard reply.ok else {
                    let reason = reply.error ?? "Attach refused"
                    // A host can refuse a session that runs on.
                    if link.remote != nil, reason != "session not found" { throw Failure(reason) }
                    throw Unavailable(reason: reason)
                }
                lock.withLock { sessionPid = pid_t(reply.pid ?? 0) }
                started = .attached(size ?? TerminalSize(cols: reply.cols ?? 80, rows: reply.rows ?? 24),
                                    exited: reply.exited == true,
                                    agentState: reply.agentState,
                                    busy: session.busy == true)
            }
        } catch {
            // It may yet start the session.
            if !isAttach, !answered, lock.withLock({ ending }) != .detached { send(.kill(sessionId: nil)) }
            let failed = fd
            writeQueue.sync {
                self.fd = -1
                if failed >= 0 { Darwin.close(failed) }
            }
            post([error is Displaced ? .displaced : (error as? Unavailable).map { .unavailable($0.reason) } ?? .failed("\(error)")])
            finished = true
            Self.unregister(self)
            return
        }
        read(from: fd)
        post([started])
        handleFrames()  // any that came with the answer
    }

    /// Reads the connection from here on.
    private func read(from connected: Int32) {
        setTimeout(connected, seconds: 0)
        let source = DispatchSource.makeReadSource(fileDescriptor: connected, queue: readQueue)
        source.setEventHandler { [self] in readAvailable(connected) }
        source.setCancelHandler { [self] in
            shutdown(connected, SHUT_RDWR)  // frees a blocked write
            // Not finished: `reattach` replaced the connection, and goes on.
            let done = finished
            writeQueue.async {
                if self.fd == connected { self.fd = -1 }
                Darwin.close(connected)
                if done { Self.unregister(self) }
            }
        }
        self.source = source
        source.resume()
    }

    /// cortlandd said it handed every session to a newer build (`cortlandd
    /// --takeover`), then closed the connection. Attaches again, without the replay, to whichever daemon
    /// answers now, for at most 5 s. Never starts one: the new one is about to
    /// answer. False when the session is gone for good.
    private func reattach() -> Bool {
        guard let link, let id = lock.withLock({ ending == nil && requestSent ? sessionID : nil }) else { return false }
        resumeReading()  // a suspended source can't be cancelled
        let lost = source
        source = nil
        lost?.cancel()
        writeQueue.sync {
            fd = -1
            reattaching = true
        }
        let deadline = DispatchTime.now() + .seconds(5)
        var delay: useconds_t = 25_000
        while DispatchTime.now() < deadline, lock.withLock({ ending == nil }) {
            usleep(delay)
            delay = min(delay * 2, 400_000)
            guard let fd = try? link.connectToRunning() else { continue }
            decoder = DaemonFrameDecoder()
            do {
                try hello(fd, timeout: Self.replyTimeout)
                try write(.attach(AttachRequest(sessionId: id, cols: nil, rows: nil, pixelWidth: nil, pixelHeight: nil,
                                                replay: false, keepHeadless: keepsHeadless ? true : nil,
                                                windowToken: link.remote?.windowToken)), to: fd)
                guard case .attached(let reply) = try receive(fd) else { throw Failure("unexpected answer to Attach") }
                guard reply.ok else {
                    Darwin.close(fd)
                    break  // the session is gone
                }
                if let pid = reply.pid { lock.withLock { sessionPid = pid_t(pid) } }
                upgrading = false
                writeQueue.sync {
                    self.fd = fd
                    reattaching = false
                    for message in held { try? write(message, to: fd) }
                    held = []
                    heldBytes = 0
                }
                read(from: fd)
                handleFrames()
                return true
            } catch {
                Darwin.close(fd)
            }
        }
        decoder = DaemonFrameDecoder()
        writeQueue.sync {
            reattaching = false
            held = []
            heldBytes = 0
        }
        Self.unregister(self)
        return false
    }

    /// Connects and says Hello.
    private func greet(_ link: DaemonLink) throws -> Int32 {
        let fd: Int32
        do {
            fd = try link.connect()
        } catch {
            throw Failure("cannot connect (\(error))")
        }
        do {
            try hello(fd, timeout: Self.replyTimeout)
        } catch {
            Darwin.close(fd)
            throw error
        }
        return fd
    }

    private func hello(_ fd: Int32, timeout: TimeInterval) throws {
        setTimeout(fd, seconds: timeout)
        try write(.hello(version: DaemonProtocol.protocolVersion), to: fd)
        guard case .helloAck(let ack) = try receive(fd) else { throw Failure("unexpected answer to Hello") }
        guard ack.ok else { throw Failure(ack.text) }
    }

    /// From here a session may be this connection's, and only Kill ends it. cortlandd
    /// takes frames in order, so Kill need not wait for the answer.
    private func didSendRequest(on fd: Int32) {
        writeQueue.sync { self.fd = fd }
        let closed = lock.withLock {
            requestSent = true
            return ending == .killed
        }
        if closed { sendKill() }
    }

    private func setTimeout(_ fd: Int32, seconds: TimeInterval) {
        var timeout = timeval(tv_sec: Int(seconds), tv_usec: Int32(seconds.truncatingRemainder(dividingBy: 1) * 1_000_000))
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
            guard n != 0, n > 0 || errno != ECONNRESET else { throw Failure("it closed the connection", closed: true) }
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
                guard n > 0 else {
                    throw Failure("cannot write (\(String(cString: strerror(errno))))", closed: errno == EPIPE)
                }
                written += n
            }
        }
    }

    // MARK: - Sending

    /// A write that fails means the connection is gone, which reading finds out.
    func send(_ message: DaemonMessage) {
        writeQueue.async { [self] in
            if fd >= 0 {
                do {
                    try write(message, to: fd)
                    return
                } catch {}
            } else if !reattaching {
                return
            }
            // For a host, what can't be sent now is never sent.
            if link?.remote != nil { return }
            // The connection may be about to come back (a takeover): keep it, up to a point.
            if case .input(let bytes) = message { heldBytes += bytes.count }
            if heldBytes <= 1024 * 1024 { held.append(message) }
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
        if close(.killed), lock.withLock({ requestSent }) { sendKill() }
    }

    /// Ends the session of a connection that was lost, unless another client has it.
    func killLost(through link: DaemonLink) {
        guard let id = lock.withLock({ sessionID }) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard case .sessionList(let list)? = try? Self.ask(.list, through: link),
                  list.sessions.contains(where: { $0.sessionId == id && !$0.attached }) else { return }
            _ = try? Self.ask(.kill(sessionId: id), through: link)
        }
    }

    /// Closes the connection, once what was sent has gone, and leaves the session
    /// running. No events follow.
    func detach() {
        if close(.detached) { finishWhenSent() }
    }

    /// Closes the connection once what was sent has gone, or won't go.
    private func finishWhenSent() {
        writeQueue.async { self.readQueue.async { self.finish() } }
        readQueue.asyncAfter(deadline: .now() + Self.replyTimeout) { self.finish() }
    }

    /// False if it was closed already.
    private func close(_ how: Ending) -> Bool {
        lock.withLock {
            guard ending == nil else { return false }
            ending = how
            inbox = []
            inboxNext = 0
            inboxBytes = 0
            return true
        }
    }

    /// Asks for the kill, then reads on until it is acknowledged: cortlandd is
    /// not left writing to a closed socket with the Kill still unread.
    private func sendKill() {
        send(.kill(sessionId: nil))
        readQueue.async { self.resumeReading() }
        readQueue.asyncAfter(deadline: .now() + Self.replyTimeout) { self.finish() }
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
    static func killAll(timeout: TimeInterval) { closeAll(ending: nil, timeout: timeout) }

    static var anyOpen: Bool { registryLock.withLock { !open.isEmpty } }

    /// Closes every connection, ending the sessions with the ids in `ended`, or
    /// all for nil. The others run on. Waits at most `timeout` seconds for it.
    static func closeAll(ending ended: Set<String>?, timeout: TimeInterval) {
        for connection in registryLock.withLock({ Array(open.values) }) {
            let id = connection.lock.withLock { connection.sessionID }
            if let ended, id.map(ended.contains) != true {
                connection.detach()
            } else {
                connection.kill()
            }
        }
        _ = openGroup.wait(timeout: .now() + timeout)
    }

    // MARK: - Asking

    /// Sends a message on a connection of its own, to a cortlandd that is already
    /// running, and returns the answer. Blocks, for at most `timeout` twice.
    static func ask(_ message: DaemonMessage, through link: DaemonLink, timeout: TimeInterval = replyTimeout) throws -> DaemonMessage {
        let connection = DaemonConnection()
        let fd = try link.connectToRunning()
        defer { Darwin.close(fd) }
        try connection.hello(fd, timeout: timeout)
        try connection.write(message, to: fd)
        return try connection.receive(fd)
    }

    /// The same without blocking. Nil: no answer.
    static func ask(_ message: DaemonMessage, through link: DaemonLink,
                    then: @escaping @MainActor @Sendable (DaemonMessage?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let answer = try? ask(message, through: link)
            DispatchQueue.main.async { then(answer) }
        }
    }

    // MARK: - Reading

    private func readAvailable(_ fd: Int32) {
        let n = recv(fd, &readBuffer, readBuffer.count, MSG_DONTWAIT)
        if n < 0, errno == EINTR || errno == EAGAIN { return }
        guard n > 0 else { return lose() }
        if garbled { return }
        decoder.append(Data(readBuffer[..<n]))
        handleFrames()
    }

    private func handleFrames() {
        do {
            while !finished, let frame = try decoder.next() { handle(try DaemonMessage(frame: frame)) }
        } catch {
            // Out of step with the daemon, so it must be told to end a session
            // started here.
            if isAttach { return lose() }
            post([.lost])
            garbled = true
            send(.kill(sessionId: nil))
            finishWhenSent()
        }
    }

    private func handle(_ message: DaemonMessage) {
        switch message {
        case .output(let data):
            let bytes = [UInt8](data)
            post(stride(from: 0, to: bytes.count, by: Self.pieceSize).map {
                .output(bytes[$0..<min($0 + Self.pieceSize, bytes.count)])
            })
        case .replayDone:
            post([.replayDone])
        case .exited(let code):
            post([.exited(code)])
            finish()
        case .ack:
            finish()  // the Kill's
        case .error("cortlandd upgrading"):
            upgrading = true
        default:
            break
        }
    }

    private func lose() {
        guard !finished else { return }
        // A remote window's panes are taken up again with their past output.
        if !garbled, upgrading, link?.remote == nil, reattach() { return }
        if !garbled { post([.lost]) }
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
            guard ending == nil else { return (false, false) }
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
