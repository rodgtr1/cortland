import AppKit
import CortlandCore
import CortlandDaemonProtocol
import Network
import SystemConfiguration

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
        /// It has no cortlandd, and the person is asked whether to install it.
        case notThere(RemoteInstaller.Offer)
        /// It has none, and none can be installed: its `uname -sm`.
        case cantInstall(String)
        /// Nothing is at the `remote_bin` in config.toml.
        case noRemoteBin
        /// It has an older one that Cortland installed, and the person is asked
        /// whether to update it.
        case older(RemoteInstaller.Offer)
        /// An install or an update.
        case installFailed(String, RemoteInstaller.Offer)
        /// With the update that may help.
        case otherProtocol(Int, RemoteInstaller.Offer? = nil)

        /// What the person is asked to install.
        var offer: RemoteInstaller.Offer? {
            switch self {
            case .notThere(let offer), .older(let offer), .otherProtocol(_, let offer?): offer
            default: nil
            }
        }
        /// Another window has it: its name, or nil when the host's cortlandd is
        /// too old to take over from it. And whether this one can attach beside it.
        case alreadyAttached(by: String?, alongside: Bool = false)
        case other(String)
    }

    enum State: Equatable {
        case connecting
        /// The person said to install or update cortlandd on the host.
        case installing(RemoteInstaller.Step)
        /// The person said to remove cortlandd from the host. The window closes
        /// after it, so nothing connects from here on unless it fails.
        case removing
        case connected
        /// It was connected, and goes on trying until it is again. With what the
        /// person may have to do about it.
        case reconnecting(String?)
        /// It was connected, and another window has the sessions now. Only the
        /// person takes them back.
        case paused(Pause)
        /// It never was.
        case failed(Failure)
    }

    struct Pause: Equatable {
        /// As in `alreadyAttached`.
        var by: String?
        var isTakingBack = false
        /// Why taking them back failed.
        var problem: String?
    }

    let host: RemoteHost
    let link = RemoteLink()
    private(set) var state = State.connecting {
        didSet { if state != oldValue { onStateChange() } }
    }
    /// The modes the host's agents run under, as it says.
    private(set) var approvalMode: String? {
        didSet { if approvalMode != oldValue { NotificationCenter.default.post(name: .hostApprovalModeChanged, object: self) } }
    }
    private(set) var sandboxApprovalMode: String?
    /// The other windows attached to the host.
    private(set) var others = OtherWindows() {
        didSet {
            // From then on this one shares the host, also when it reconnects.
            if !others.windows.isEmpty { isAlongside = true }
            if others != oldValue { NotificationCenter.default.post(name: .otherWindowsChanged, object: self) }
        }
    }
    /// It attaches beside other windows, each time it connects.
    private(set) var isAlongside = false

    var onStateChange: () -> Void = {}
    /// Attached for the first time, with the sessions on the host.
    var onConnected: (DaemonControlClient, SessionList) -> Void = { _, _ in }
    /// What `WindowAttach` says about this window.
    var attachRequest: () -> WindowAttachRequest = { RemoteWindow.attachRequest(sessionAutoApprove: false) }
    /// A warning from the host, once each.
    var onNotice: (String) -> Void = { _ in }

    /// Attached again, with the sessions there are now.
    var onReturned: (DaemonControlClient, SessionList) -> Void = { _, _ in }

    /// Opens a session that another window started.
    var onOpenHere: (SessionInfo) -> Void = { _ in }

    /// Asks whether to remove cortlandd, with how many sessions run in it, nil
    /// when that can't be read. Then hears the answer.
    var onAskToRemove: (Int?, @escaping (Bool) -> Void) -> Void = { _, _ in }
    /// Why it couldn't be removed.
    var onRemoveFailed: (String) -> Void = { _ in }
    /// It's gone, and the window has nothing left to show.
    var onRemoved: () -> Void = {}

    /// Its host can't be reached for now, after it could.
    var onLost: () -> Void = {}

    /// Seconds before each try to connect again; the last one repeats.
    var retryDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    /// Whether a change of this Mac's network checks the connection, or ends the wait for the next try.
    var watchesNetwork = true
    var timing = RemoteTransport.Timing()
    var installer = RemoteInstaller()
    /// Where "Always update on this host" is kept.
    var configPath = "~/.config/cortland/config.toml"
    /// The child that the window connects through.
    var transportCommand: @Sendable (RemoteHost) throws -> [String] = { try $0.transportCommand() }

    private var attempt = 0
    private var client: DaemonControlClient?
    /// Ends the probe or the install under way.
    private var stop = ProcessStop()
    private var installs = DispatchGroup()
    /// The update that the person went on without. It isn't asked about again.
    private var skippedUpdate: RemoteInstaller.Offer?
    private var saidPackageIsOld = false
    /// The host's cortlandd is the one that Cortland installed.
    private var hasManaged = false
    private var isAskingToRemove = false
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
        if state == .removing { return }
        guard attached == nil else { return reconnectNow() }
        if case .failed(.installFailed(_, let offer)) = state { return install(offer) }
        connect(takingOver: false)
    }

    private func connect(takingOver: Bool) {
        watchForChanges()
        state = .connecting
        let (host, installer, skipsUpdate) = (host, installer, skippedUpdate != nil)
        open(takingOver: takingOver) { [weak self] stop -> Result<RemoteHost, Failure> in
            let probed = RemoteProbe.findCortlandd(on: host, runner: installer.runner, stop: stop)
            if case .found(_, managed: let managed, package: _) = probed {
                DispatchQueue.main.async { self?.hasManaged = managed != nil }
            }
            switch probed {
            case .found(let found, managed: let managed?, package: _):
                if !skipsUpdate, let update = installer.update(of: managed, on: host) { return .failure(.older(update)) }
                return .success(found)
            case .found(let found, managed: nil, package: let version):
                if let notice = installer.notice(ofPackage: version, on: found) {
                    DispatchQueue.main.async { self?.sayPackageIsOld(notice) }
                }
                return .success(found)
            case .notThere where host.namesRemoteBin: return .failure(.noRemoteBin)
            case .notThere(let system):
                return .failure(installer.offer(for: host, system: system).map(Failure.notThere) ?? .cantInstall(system))
            case .sshFailed(let text): return .failure(.ssh(text))
            }
        }
    }

    private func sayPackageIsOld(_ notice: String) {
        if !saidPackageIsOld { onNotice(notice) }
        saidPackageIsOld = true
    }

    /// The person chose to install or update cortlandd on the host. `always`:
    /// and to update it there without asking from now on.
    func install(always: Bool = false) {
        guard case .failed(let failure) = state, let offer = failure.offer else { return }
        if always, !Config.setAlwaysUpdate(on: host, in: configPath) {
            onNotice("Couldn't save \u{201C}Always update on this host\u{201D} in config.toml.")
        }
        install(offer)
    }

    /// The person chose to connect with the older cortlandd that's there.
    func connectWithoutUpdate() {
        switch state {
        case .failed(.older(let offer)), .failed(.installFailed(_, let offer)):
            guard offer.from != nil else { return }
            skippedUpdate = offer
            connect(takingOver: false)
        default: break
        }
    }

    /// Then the window connects.
    private func install(_ offer: RemoteInstaller.Offer) {
        letGo()
        state = .installing(.downloading)
        let (attempt, installer, stop) = (attempt, installer, stop)
        DispatchQueue.global(qos: .userInitiated).async(group: installs) { [weak self] in
            let result = Result {
                try installer.install(offer, stop: stop) { step in
                    DispatchQueue.main.async { if self?.attempt == attempt { self?.state = .installing(step) } }
                }
            }
            DispatchQueue.main.async {
                guard let self, self.attempt == attempt else { return }
                switch result {
                case .failure(let error): self.fail(.installFailed("\(error)", offer))
                case .success(let host):
                    self.hasManaged = true
                    self.state = .installing(.starting)
                    self.open { _ in .success(host) }
                }
            }
        }
    }

    // MARK: - Removing cortlandd

    /// Whether the host has the cortlandd that Cortland installed, and nothing
    /// is being done with it.
    var canRemove: Bool {
        switch state {
        case .connected, .reconnecting, .paused, .failed: hasManaged
        case .connecting, .installing, .removing: false
        }
    }

    /// Looks at the host again, then asks. The window goes on as it was until
    /// the person says yes.
    func askToRemove() {
        guard canRemove, !isAskingToRemove else { return }
        isAskingToRemove = true
        let (host, runner) = (host, installer.runner)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let probed = RemoteProbe.findCortlandd(on: host, runner: runner)
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.canRemove else { return self.isAskingToRemove = false }
                switch probed {
                case .found(_, managed: let managed?, package: _):
                    self.onAskToRemove(managed.sessions) { [weak self] yes in
                        self?.isAskingToRemove = false
                        if yes { self?.remove(managed) }
                    }
                case .found, .notThere:
                    self.isAskingToRemove = false
                    self.onRemoveFailed("\(self.name) no longer runs the cortlandd that Cortland installed.")
                case .sshFailed(let text):
                    self.isAskingToRemove = false
                    self.onRemoveFailed(text)
                }
            }
        }
    }

    private func remove(_ managed: RemoteProbe.Managed) {
        guard canRemove else { return }
        let before = state
        letGo()
        others.hostWentAway()
        if isConnected { onLost() }
        state = .removing
        let (attempt, host, installer, stop) = (attempt, host, installer, stop)
        DispatchQueue.global(qos: .userInitiated).async(group: installs) { [weak self] in
            let result = Result { try installer.remove(managed, from: host, stop: stop) }
            DispatchQueue.main.async {
                guard let self, self.attempt == attempt else { return }
                switch result {
                case .success:
                    self.close()
                    self.onRemoved()
                case .failure(let error):
                    self.goOn(from: before)
                    self.onRemoveFailed("\(error)")
                }
            }
        }
    }

    /// cortlandd is still there: the window is again what it was, and one that
    /// had the sessions connects.
    private func goOn(from before: State) {
        switch before {
        case .paused(let pause): state = .paused(Pause(by: pause.by))
        case .failed: state = before
        default:
            tries = 0
            state = .reconnecting(nil)
            retry()
        }
    }

    var removalTitle: String { "Remove cortlandd from \(name)?" }

    func removalText(sessions: Int?) -> String {
        let stops = switch sessions {
        case 0?: "Nothing is running there."
        case 1?: "This stops the session running there, and any agent in it. You can't undo that."
        case let count?: "This stops the \(count) sessions running there, and any agents in them. You can't undo that."
        case nil: "This stops every session running there, and any agents in them. You can't undo that."
        }
        return stops + "\n\nIt deletes ~/.local/share/cortland/remote/ on \(name) and nothing else."
    }

    /// The app is quitting. What's left of an install goes too, on this Mac and
    /// on the host.
    func stopInstalling() {
        stop.stop()
        _ = installs.wait(timeout: .now() + 2)
    }

    /// The person chose to take the sessions from the window that has them.
    func takeOver() {
        switch state {
        case .failed(.alreadyAttached(by: .some, alongside: _)):
            isAlongside = false
            connect(takingOver: true)
        case .paused(let pause):
            guard let attached, pause.by != nil, !pause.isTakingBack else { return }
            isAlongside = false
            state = .paused(Pause(by: pause.by, isTakingBack: true))
            open(takingOver: true) { _ in .success(attached) }
        default:
            break
        }
    }

    /// The person chose to share the sessions with the window that has them.
    func attachAlongside() {
        guard case .failed(.alreadyAttached(by: let label?, alongside: true)) = state else { return }
        isAlongside = true
        attachingBeside = label
        connect(takingOver: false)
    }

    /// The window the person chose to attach beside, until it's said.
    private var attachingBeside: String?

    /// A pane was refused because another window took over. Not while the
    /// window itself is attaching again: the host doesn't know it yet.
    func paneDisplaced() {
        if client?.isAttached == true { displaced(by: nil) }
    }

    /// Another window took over: nothing more is sent, and nothing tried again,
    /// until the person takes the sessions back.
    func displaced(by label: String?) {
        fail(.alreadyAttached(by: DaemonControlClient.name(of: label)))
    }

    /// Connects to the host that `find` returns, in place of what's there or on
    /// its way, and attaches. `find` can block, and
    /// ends early when it's told to stop.
    private func open(takingOver: Bool = false, _ find: @escaping @Sendable (ProcessStop) -> Result<RemoteHost, Failure>) {
        letGo()
        let attempt = attempt
        let (link, timing, generation, stop, transportCommand) = (link, timing, link.generation, stop, transportCommand)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = find(stop).flatMap { host -> Result<RemoteHost, Failure> in
                do {
                    let transport = RemoteTransport(name: host.name, command: try transportCommand(host), timing: timing, onNotice: { text in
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
                case .failure(.older(let offer)) where self.host.alwaysUpdate: self.install(offer)
                case .failure(let failure): self.fail(failure)
                case .success(let host):
                    self.attach(takingOver: takingOver) { [weak self] failure in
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
        stop.stop()
        stop = ProcessStop()
        attempt += 1
        client?.detach()
        client = nil
        link.drop()
    }

    /// Attaches the window over the connection there is, and takes up what the
    /// host has. `then` hears why it couldn't, or nil just before `state` changes.
    private func attach(takingOver: Bool = false, timeout: TimeInterval = 5, then: @escaping (Failure?) -> Void) {
        let attempt = attempt
        let client = DaemonControlClient()
        self.client = client
        var request = attachRequest()
        if takingOver {
            request.takeover = true
        } else {
            // The same window again, in place of the connection it lost.
            request.windowToken = link.windowToken
            if isAlongside { request.multiAttach = true }
        }
        // What comes before the window has taken up the snapshot goes after it.
        var early: [() -> Void] = []
        client.onStateEvent = { [weak client] event in early.append { client?.onStateEvent?(event) } }
        client.onDisplaced = { [weak self] label in
            guard let self, self.attempt == attempt else { return }
            displaced(by: label)
        }
        client.onForwardRequest = { [weak client] request in early.append { client?.onForwardRequest?(request) } }
        client.attach(to: link, request, timeout: timeout) { [weak self] error in
            guard let self, self.attempt == attempt else { return client.detach() }
            if let error {
                if let version = error.otherProtocol { return then(.otherProtocol(version, skippedUpdate)) }
                return then(error.alreadyAttached ? .alreadyAttached(by: error.canTakeOverFrom, alongside: error.canAttachAlongside)
                    : .other(error.description))
            }
            DaemonConnection.ask(.list, through: .remote(link)) { [weak self] answer in
                guard let self, self.attempt == attempt else { return }
                guard case .sessionList(let list)? = answer, client.isAttached else {
                    return then(.other("cortlandd didn't list its sessions"))
                }
                noteModes(client.snapshot)
                others = OtherWindows(id: client.windowID, label: request.windowLabel, windows: client.snapshot["windows"])
                let isBack = attached != nil
                then(nil)
                tries = 0
                state = .connected
                if isBack { comeBack(client, list) } else { onConnected(client, list) }
                early.forEach { $0() }
                if let label = client.tookOverFrom { onNotice("Took over sessions from \(label).") }
                // Unless it has just closed.
                if let label = attachingBeside, !others.windows.isEmpty { onNotice("Attached alongside \(label).") }
                attachingBeside = nil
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

    /// Couldn't connect. A window that was connected before tries again, unless
    /// another one has the sessions.
    private func fail(_ failure: Failure) {
        letGo()
        others.hostWentAway()
        Log.error("Remote window on \(name): \(failure)", category: "app")
        guard attached != nil else { return state = .failed(failure) }
        if isConnected { onLost() }
        if case .alreadyAttached(by: let label, alongside: _) = failure {
            // Those sessions are the other window's to end now.
            unsentEnds = []
            return state = .paused(Pause(by: label))
        }
        if case .paused(let pause) = state {
            let text = Self.text(for: failure, host: host)
            let problem = [text.title, text.detail].filter { !$0.isEmpty }.joined(separator: " ")
            return state = .paused(Pause(by: pause.by, problem: problem))
        }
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
        open { _ in .success(attached) }
    }

    private func lose(_ reason: String) {
        // Before it was connected, the step under way says why.
        guard isConnected else { return }
        fail(.other(reason))
    }

    private var isPaused: Bool { if case .paused = state { true } else { false } }

    /// Connects again without waiting, also when the link seems to be up. Not
    /// while paused.
    func reconnectNow() {
        if isPaused || state == .removing { return }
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
        case .connecting, .installing, .removing, .failed, .paused: break
        }
    }

    private func watchForChanges() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkConnection() }
        }
        guard watchesNetwork else { return }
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
        hasManaged = false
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
                guard let self, let failure else { return }
                if case .alreadyAttached = failure { fail(failure) } else { controlLost(upgrading: true, until: deadline) }
            }
        }
    }

    /// Ends a session whose pane was closed after its connection was lost: now,
    /// or once the host is back. Never while another window has the sessions.
    func end(_ session: String) {
        if isPaused { return }
        guard isConnected else {
            unsentEnds.insert(session)
            return
        }
        DaemonConnection.ask(.kill(sessionId: session), through: .remote(link)) { [weak self] answer in
            if answer == nil, let self, !isPaused { unsentEnds.insert(session) }
        }
    }

    static func attachRequest(sessionAutoApprove: Bool) -> WindowAttachRequest {
        var request = WindowAttachRequest(
            sessionAutoApprove: sessionAutoApprove,
            termProgramVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            headlessChecks: true
        )
        request.remote = true
        request.queueChecks = true
        request.windowLabel = label(for: SCDynamicStoreCopyComputerName(nil, nil) as String?)
        return request
    }

    /// What other windows on the host call this one: at most 64 characters, as
    /// the host counts them.
    static func label(for computer: String?) -> String {
        var name = computer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { name = "Mac" }
        let suffix = " (remote)"
        while name.utf16.count + suffix.utf16.count > 64 { name.removeLast() }
        return name + suffix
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
        onOpenHere = { [weak tabs] in tabs?.openHere($0) }
        onLost = { [weak tabs, weak automation] in
            // Not a tab closed: the host keeps its layouts.
            tabs?.sendToHost = nil
            automation?.hostWentAway()
        }
    }

    // MARK: - Other windows

    /// An event from the host. `here`: the panes in this window's tabs.
    func noteOthers(_ event: [String: JSONValue], here: Set<UUID>) { others.apply(event, here: here) }

    /// Sessions that other windows have open and this one doesn't.
    func list(_ sessions: [SessionInfo]) { others.add(sessions) }

    /// The person asked for a session another window started. It leaves the
    /// list.
    func openHere(_ session: String) {
        guard isConnected, let taken = others.take(session) else { return }
        onOpenHere(taken)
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

    func text(for pause: Pause) -> String {
        if let label = pause.by { return "Sessions moved to \(label). This window is paused; keystrokes are ignored." }
        let text = Self.text(for: .alreadyAttached(by: nil), host: host)
        return text.title + " " + text.detail
    }

    /// ssh was refused, or wants something it can't ask for here.
    private static func isRefusal(_ text: String) -> Bool {
        ["host key verification failed", "permission denied", "password", "passphrase", "authentication fail"]
            .contains { text.lowercased().contains($0) }
    }

    /// What the banner adds, when waiting alone won't help.
    static func note(on failure: Failure, host: RemoteHost) -> String? {
        switch failure {
        case .ssh(let text): isRefusal(text) ? text : nil
        case .otherProtocol: text(for: failure, host: host).title
        case .notThere, .cantInstall, .noRemoteBin, .older, .installFailed, .alreadyAttached, .other: nil
        }
    }

    /// The one line while cortlandd is installed.
    func text(for step: RemoteInstaller.Step) -> String {
        switch step {
        case .downloading: "Downloading cortlandd…"
        case .checking: "Checking the download…"
        case .copying: "Copying it to \(name)…"
        case .starting: "Starting it…"
        }
    }

    static func text(for failure: Failure, host: RemoteHost) -> (title: String, detail: String) {
        let name = host.name.isEmpty ? host.host : host.name
        func versions(_ offer: RemoteInstaller.Offer) -> String {
            "\(name) has \(offer.from ?? "an older one"), and this Cortland comes with \(offer.version). "
                + "Your sessions and agents there keep running during the update."
        }
        switch failure {
        case .ssh(let text):
            let hint = isRefusal(text) && host.transport == "ssh"
                ? "\n\nConnect once with `ssh \(host.host)` in a terminal, then try again." : ""
            return ("Couldn't connect to \(name).", text + hint)
        case .notThere(let offer):
            return ("Keep your sessions running on \(name)?",
                    "Cortland needs a small helper there, called cortlandd. It keeps your terminals and agents running "
                        + "when you close Cortland, lose Wi-Fi or shut your Mac.\n\n"
                        + "It goes in ~/.local/share/cortland/remote/ on \(name). It's a \(offer.size) download and needs "
                        + "no admin rights. Nothing else there changes, and you can remove it any time.")
        case .cantInstall(let system):
            return ("\(name) doesn't have cortlandd, the helper that keeps sessions running.",
                    "Cortland can only install it on Linux, on x86_64 or aarch64. "
                        + "\(name) is \(system.isEmpty ? "another system" : system).")
        case .noRemoteBin:
            return ("\(name) doesn't have cortlandd, the helper that keeps sessions running.",
                    "There's no cortlandd at \(host.remoteBin). Correct `remote_bin` for this host in config.toml, or remove it.")
        case .older(let offer):
            return ("Update cortlandd on \(name)?", versions(offer))
        case .installFailed(let reason, let offer):
            return ("Couldn't \(offer.from == nil ? "install" : "update") cortlandd on \(name).", reason)
        case .otherProtocol(let version, let update):
            return ("\(name) runs cortlandd protocol \(version); this Cortland needs \(DaemonProtocol.protocolVersion).",
                    update.map(versions) ?? "Update Cortland on \(name).")
        case .alreadyAttached(by: let label?, alongside: let alongside):
            return ("Sessions on \(name) are open in another window (\(label)).",
                    alongside
                        ? "Attaching alongside shares running terminals and agents with the other window; both stay open. "
                        + "Taking over moves them to this window and pauses the other one. Nothing is stopped either way."
                        : "Taking over moves control of running terminals and agents to this window. "
                        + "The other window will be paused and told you took over. Nothing is stopped.")
        case .alreadyAttached(by: nil, alongside: _):
            return ("Another window is already attached on \(name).",
                    "Update cortlandd on \(name) to take over from here.")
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
