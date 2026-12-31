import AppKit
import CortlandCore
import CortlandDaemonProtocol
import Network

/// `Cortland --remote <host>`: this whole process is one window on another
/// machine. Its panes run in the cortlandd there, and closing it ends none.
final class RemoteWindow {
    /// Set before anything else starts, in a remote window's process only.
    static var current: RemoteWindow?

    static let noImagesText = "Images can't be sent to a remote window yet."
    static let notAvailableText = "Not available in remote windows."

    /// `--remote <host>` or `--remote=<host>`; "" for a flag with no host.
    static func target(in arguments: [String]) -> String? {
        for (index, argument) in arguments.enumerated().dropFirst() {
            if argument == "--remote" { return index + 1 < arguments.count ? arguments[index + 1] : "" }
            if argument.hasPrefix("--remote=") { return String(argument.dropFirst("--remote=".count)) }
        }
        return nil
    }

    /// Why the window has no host.
    enum Failure: Error, Equatable {
        case ssh(String)
        case notThere
        case otherProtocol(Int)
        case alreadyAttached
        case other(String)
    }

    enum State: Equatable {
        case connecting
        case connected
        /// It was connected, and goes on trying until it is again. With what the
        /// person may have to do about it.
        case reconnecting(String?)
        /// It never was.
        case failed(Failure)
    }

    let host: RemoteHost
    let link = RemoteLink()
    private(set) var state = State.connecting {
        didSet { if state != oldValue { onStateChange() } }
    }
    /// The modes the host's agents run under, as it says.
    private(set) var approvalMode: String?
    private(set) var sandboxApprovalMode: String?

    var onStateChange: () -> Void = {}
    /// Attached for the first time, with the sessions on the host.
    var onConnected: (DaemonControlClient, SessionList) -> Void = { _, _ in }
    /// What `WindowAttach` says about this window.
    var attachRequest: () -> WindowAttachRequest = { RemoteWindow.attachRequest(sessionAutoApprove: false) }
    /// A warning from the host, once each.
    var onNotice: (String) -> Void = { _ in }

    /// Attached again, with the sessions there are now.
    var onReturned: (DaemonControlClient, SessionList) -> Void = { _, _ in }

    /// Its host can't be reached for now, after it could.
    var onLost: () -> Void = {}

    /// Seconds before each try to connect again; the last one repeats.
    var retryDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    var timing = RemoteTransport.Timing()

    private var attempt = 0
    private var client: DaemonControlClient?
    /// The host with its cortlandd found, once the window has been attached.
    private var attached: RemoteHost?
    /// Tries since the connection was lost.
    private var tries = 0
    private var nextTry: DispatchWorkItem?
    /// A mode chosen while the host couldn't be told.
    private var unsentMode: (mode: String, sandbox: String)?
    /// Sessions whose panes the person closed meanwhile.
    private var unsentEnds: Set<String> = []
    private var wakeObserver: (any NSObjectProtocol)?
    private var network: NWPathMonitor?
    private var lastPath: NWPath?

    init(host: RemoteHost) {
        self.host = host
        // Nothing in this process may start this Mac's cortlandd.
        DaemonPty.launcher = nil
        _ = DaemonPty.closeSessionsOnQuit
    }

    var name: String { host.name.isEmpty ? host.host : host.name }
    var isConnected: Bool { state == .connected }
    var filesText: String { "Not available in remote windows: files live on \(name)." }

    // MARK: - Connecting

    /// Finds cortlandd on the host, connects and attaches. Also for Try again.
    func connect() {
        guard attached == nil else { return reconnectNow() }
        watchForChanges()
        state = .connecting
        let host = host
        open { () -> Result<RemoteHost, Failure> in
            switch RemoteProbe.findCortlandd(on: host) {
            case .found(let host): .success(host)
            case .notThere: .failure(.notThere)
            case .sshFailed(let text): .failure(.ssh(text))
            }
        }
    }

    /// Connects to the host that `find` returns, in place of what's there or on
    /// its way, and attaches. `find` can block.
    private func open(_ find: @escaping @Sendable () -> Result<RemoteHost, Failure>) {
        letGo()
        let attempt = attempt
        let (link, timing, generation) = (link, timing, link.generation)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = find().flatMap { host -> Result<RemoteHost, Failure> in
                do {
                    let transport = RemoteTransport(name: host.name, command: try host.transportCommand(), timing: timing, onNotice: { text in
                        DispatchQueue.main.async { if self?.attempt == attempt { self?.onNotice(text) } }
                    }, onEnd: { reason in
                        DispatchQueue.main.async { if self?.attempt == attempt { self?.lose(reason) } }
                    })
                    try link.start(transport, as: generation)
                    return .success(host)
                } catch {
                    return .failure(.ssh("\(error)"))
                }
            }
            DispatchQueue.main.async {
                guard let self, self.attempt == attempt else { return }
                switch found {
                case .failure(let failure): self.fail(failure)
                case .success(let host):
                    self.attach { [weak self] failure in
                        if let failure { self?.fail(failure) } else { self?.attached = host }
                    }
                }
            }
        }
    }

    /// Whatever is connected or under way no longer counts.
    private func letGo() {
        nextTry?.cancel()
        nextTry = nil
        attempt += 1
        client?.detach()
        client = nil
        link.drop()
    }

    /// Attaches the window over the connection there is, and takes up what the
    /// host has. `then` hears why it couldn't, or nil just before `state` changes.
    private func attach(timeout: TimeInterval = 5, then: @escaping (Failure?) -> Void) {
        let attempt = attempt
        let client = DaemonControlClient()
        self.client = client
        var request = attachRequest()
        // The same window again, in place of the connection it lost.
        request.windowToken = link.windowToken
        if attached != nil {
            // Only the person changes the host's mode.
            request.approvalMode = nil
            request.sandboxApprovalMode = nil
        }
        // What comes before the window has taken up the snapshot goes after it.
        var early: [() -> Void] = []
        client.onStateEvent = { [weak client] event in early.append { client?.onStateEvent?(event) } }
        client.onForwardRequest = { [weak client] request in early.append { client?.onForwardRequest?(request) } }
        client.attach(to: link, request, timeout: timeout) { [weak self] error in
            guard let self, self.attempt == attempt else { return client.detach() }
            if let error {
                if let version = error.otherProtocol { return then(.otherProtocol(version)) }
                return then(error.alreadyAttached ? .alreadyAttached : .other(error.description))
            }
            DaemonConnection.ask(.list, through: .remote(link)) { [weak self] answer in
                guard let self, self.attempt == attempt else { return }
                guard case .sessionList(let list)? = answer, client.isAttached else {
                    return then(.other("cortlandd didn't list its sessions"))
                }
                noteModes(client.snapshot)
                let isBack = attached != nil
                then(nil)
                tries = 0
                state = .connected
                if isBack { comeBack(client, list) } else { onConnected(client, list) }
                early.forEach { $0() }
            }
        }
    }

    private func comeBack(_ client: DaemonControlClient, _ list: SessionList) {
        if let (mode, sandbox) = unsentMode { setApprovalMode(mode, sandboxMode: sandbox) }
        var list = list
        let ended = unsentEnds
        unsentEnds = []
        for session in list.sessions where ended.contains(session.sessionId) { end(session.sessionId) }
        list.sessions.removeAll { ended.contains($0.sessionId) }
        onReturned(client, list)
    }

    /// Couldn't connect. A window that was connected before tries again.
    private func fail(_ failure: Failure) {
        letGo()
        Log.error("Remote window on \(name): \(failure)", category: "app")
        guard attached != nil else { return state = .failed(failure) }
        if isConnected { onLost() }
        state = .reconnecting(Self.note(on: failure, host: host))
        let wait = DispatchWorkItem { [weak self] in self?.retry() }
        nextTry = wait
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay(before: tries, in: retryDelays), execute: wait)
        tries += 1
    }

    static func delay(before retry: Int, in delays: [TimeInterval]) -> TimeInterval {
        delays[safe: retry] ?? delays.last ?? 30
    }

    private func retry() {
        guard let attached else { return }
        open { .success(attached) }
    }

    private func lose(_ reason: String) {
        // Before it was connected, the step under way says why.
        guard isConnected else { return }
        fail(.other(reason))
    }

    /// Connects again without waiting, also when the link seems to be up.
    func reconnectNow() {
        guard attached != nil else {
            if case .failed = state { connect() }
            return
        }
        tries = 0
        if isConnected {
            onLost()
            state = .reconnecting(nil)
        }
        retry()
    }

    /// The Mac woke, or is on another network: the link may be dead without
    /// having closed.
    func checkConnection() {
        switch state {
        case .connected: link.check()
        case .reconnecting: reconnectNow()
        case .connecting, .failed: break
        }
    }

    private func watchForChanges() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkConnection() }
        }
        let network = NWPathMonitor()
        network.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                let last = self.lastPath
                self.lastPath = path
                // The first is the one there is.
                if let last, path.status == .satisfied, path != last { self.checkConnection() }
            }
        }
        network.start(queue: .main)
        self.network = network
    }

    /// The window is closing: nothing is tried again, and no child is left.
    /// Everything on the host runs on.
    func close() {
        wakeObserver.map(NSWorkspace.shared.notificationCenter.removeObserver)
        wakeObserver = nil
        network?.cancel()
        network = nil
        link.close()
        letGo()
        attached = nil
    }

    /// The window's control channel closed while the link may still be up. A
    /// cortlandd handing over to a newer one answers again in a moment.
    func controlLost(upgrading: Bool, until deadline: Date = Date() + 5) {
        guard isConnected else { return }
        guard upgrading, Date() < deadline, link.isConnected else { return lose("The connection to cortlandd closed") }
        let attempt = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.attempt == attempt else { return }
            attach(timeout: max(0.5, deadline.timeIntervalSinceNow)) { [weak self] failure in
                if failure != nil { self?.controlLost(upgrading: true, until: deadline) }
            }
        }
    }

    /// Ends a session whose pane was closed after its connection was lost: now,
    /// or once the host is back.
    func end(_ session: String) {
        guard isConnected else {
            unsentEnds.insert(session)
            return
        }
        DaemonConnection.ask(.kill(sessionId: session), through: .remote(link)) { [weak self] answer in
            if answer == nil { self?.unsentEnds.insert(session) }
        }
    }

    static func attachRequest(sessionAutoApprove: Bool, mode: String = "ask", sandboxMode: String = "ask") -> WindowAttachRequest {
        var request = WindowAttachRequest(
            sessionAutoApprove: sessionAutoApprove,
            termProgramVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            headlessChecks: true
        )
        request.remote = true
        request.approvalMode = mode
        request.sandboxApprovalMode = sandboxMode
        request.queueChecks = true
        return request
    }

    /// Shows the host in the window's tabs and tasks, and goes on doing so
    /// each time the host is back.
    func drive(_ tabs: TabController, _ automation: AutomationCoordinator, then: @escaping () -> Void = {}) {
        let take = { [weak self, weak tabs, weak automation] (client: DaemonControlClient, show: (TabController) -> Void) in
            guard let tabs, let automation else { return }
            automation.attachDaemonControlClient(client) { [weak client] in
                self?.controlLost(upgrading: client?.daemonUpgrading == true)
            }
            tabs.sendToHost = { [weak client] in client?.sendWindowUpdate($0) }
            show(tabs)
            automation.syncWindowStateToDaemon()
            then()
        }
        onConnected = { client, list in take(client) { $0.openHostTabs(list) } }
        onReturned = { client, list in take(client) { $0.hostReturned(list) } }
        onLost = { [weak tabs, weak automation] in
            // Not a tab closed: the host keeps its layouts.
            tabs?.sendToHost = nil
            automation?.hostWentAway()
        }
    }

    // MARK: - Approval mode

    /// From the snapshot, or an `approval_mode` event.
    func noteModes(_ values: [String: JSONValue]) {
        if let mode = (values["approvalMode"] ?? values["mode"])?.stringValue { approvalMode = mode }
        if let mode = (values["sandboxApprovalMode"] ?? values["sandboxMode"])?.stringValue { sandboxApprovalMode = mode }
    }

    /// Changes the host's mode, never this Mac's. While the host is away, once
    /// it's back.
    func setApprovalMode(_ mode: String, sandboxMode: String) {
        unsentMode = nil
        if attached != nil, !isConnected || client?.isAttached != true { unsentMode = (mode, sandboxMode) }
        client?.sendWindowUpdate(["kind": .string("approval_mode"), "mode": .string(mode), "sandboxMode": .string(sandboxMode)])
        (approvalMode, sandboxApprovalMode) = (mode, sandboxMode)
    }

    // MARK: - What the window says

    var disconnectedText: String { "Disconnected from \(name), reconnecting. Keystrokes are ignored until reconnected." }

    /// ssh was refused, or wants something it can't ask for here.
    private static func isRefusal(_ text: String) -> Bool {
        ["host key verification failed", "permission denied", "password", "passphrase", "authentication fail"]
            .contains { text.lowercased().contains($0) }
    }

    /// What the banner adds, when waiting alone won't help.
    static func note(on failure: Failure, host: RemoteHost) -> String? {
        switch failure {
        case .ssh(let text): isRefusal(text) ? text : nil
        case .alreadyAttached, .otherProtocol, .notThere: text(for: failure, host: host).title
        case .other: nil
        }
    }

    static func text(for failure: Failure, host: RemoteHost) -> (title: String, detail: String) {
        let name = host.name.isEmpty ? host.host : host.name
        switch failure {
        case .ssh(let text):
            let hint = isRefusal(text) && host.transport == "ssh"
                ? "\n\nConnect once with `ssh \(host.host)` in a terminal, then try again." : ""
            return ("Couldn't connect to \(name).", text + hint)
        case .notThere:
            return ("\(name) doesn't have cortlandd, the helper that keeps sessions running.",
                    "Install Cortland there, or set `remote_bin` for this host in config.toml.")
        case .otherProtocol(let version):
            return ("\(name) runs cortlandd protocol \(version); this Cortland needs \(DaemonProtocol.protocolVersion).",
                    "Update Cortland on \(name).")
        case .alreadyAttached:
            return ("Another window is already attached on \(name).", "")
        case .other(let reason):
            return ("Couldn't connect to \(name).", reason)
        }
    }

    // MARK: - Other hosts

    /// The hosts the palette offers: those in config.toml, then the aliases in
    /// ~/.ssh/config, without this window's own.
    static func palette(configured: [RemoteHost], home: String = NSHomeDirectory()) -> [String] {
        let aliases = SSHHosts.load(home: home).map(\.alias).filter(SSHHosts.isPlausibleHost)
            .filter { alias in !configured.contains { $0.host == alias } }
        var seen: Set<String> = []
        return (configured.map { $0.name.isEmpty ? $0.host : $0.name } + aliases)
            .filter { !$0.isEmpty && $0 != current?.name && seen.insert($0).inserted }
    }

    /// Opens a window on `host`, in a process of its own.
    static func launch(_ host: String) throws {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--remote", host]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
