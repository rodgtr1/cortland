import AppKit
import CortlandCore
import CortlandDaemonProtocol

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
    enum Failure: Equatable {
        case ssh(String)
        case notThere
        case otherProtocol(Int)
        case alreadyAttached
        /// It was connected, and isn't.
        case lost(String)
        case other(String)
    }

    enum State: Equatable {
        case connecting
        case connected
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
    /// Attached, with the sessions on the host.
    var onConnected: (DaemonControlClient, SessionList) -> Void = { _, _ in }
    /// What `WindowAttach` says about this window.
    var attachRequest: () -> WindowAttachRequest = { RemoteWindow.attachRequest(sessionAutoApprove: false) }
    /// A warning from the host, once each.
    var onNotice: (String) -> Void = { _ in }

    private var attempt = 0
    private var client: DaemonControlClient?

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
        attempt += 1
        let attempt = attempt
        client?.detach()
        client = nil
        state = .connecting
        let (host, link) = (host, link)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let failure = Self.open(host, link, onNotice: { text in
                DispatchQueue.main.async { if self?.attempt == attempt { self?.onNotice(text) } }
            }, onEnd: { reason in
                DispatchQueue.main.async { if self?.attempt == attempt { self?.lose(reason) } }
            })
            DispatchQueue.main.async {
                guard let self, self.attempt == attempt else { return }
                if let failure { self.fail(failure) } else { self.attach(attempt) }
            }
        }
    }

    /// Blocks.
    private nonisolated static func open(_ host: RemoteHost, _ link: RemoteLink, onNotice: @escaping @Sendable (String) -> Void,
                                         onEnd: @escaping @Sendable (String) -> Void) -> Failure? {
        let found: RemoteHost
        switch RemoteProbe.findCortlandd(on: host) {
        case .found(let host): found = host
        case .notThere: return .notThere
        case .sshFailed(let text): return .ssh(text)
        }
        do {
            try link.start(RemoteTransport(name: found.name, command: found.transportCommand(), onNotice: onNotice, onEnd: onEnd))
            return nil
        } catch {
            return .ssh("\(error)")
        }
    }

    private func attach(_ attempt: Int) {
        let client = DaemonControlClient()
        self.client = client
        var request = attachRequest()
        // The same window again, in place of the connection it lost.
        request.windowToken = link.windowToken
        client.attach(to: link, request) { [weak self] error in
            guard let self, self.attempt == attempt else { return client.detach() }
            if let error {
                if let version = error.otherProtocol { return fail(.otherProtocol(version)) }
                return fail(error.alreadyAttached ? .alreadyAttached : .other(error.description))
            }
            noteModes(client.snapshot)
            DaemonConnection.ask(.list, through: .remote(link)) { [weak self] answer in
                guard let self, self.attempt == attempt else { return }
                guard case .sessionList(let list)? = answer else {
                    return fail(.other("cortlandd didn't list its sessions"))
                }
                state = .connected
                onConnected(client, list)
            }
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

    private func fail(_ failure: Failure) {
        attempt += 1
        client?.detach()
        client = nil
        let link = link
        DispatchQueue.global(qos: .userInitiated).async { link.stop() }
        Log.error("Remote window on \(name): \(failure)", category: "app")
        state = .failed(failure)
    }

    private func lose(_ reason: String) {
        // Before it was connected, the step under way says why.
        guard isConnected else { return }
        fail(.lost(reason))
    }

    /// The window's control channel closed while the link may still be up. A
    /// cortlandd handing over to a newer one answers again in a moment.
    func controlLost(upgrading: Bool, until deadline: Date = Date() + 5) {
        guard isConnected else { return }
        guard upgrading, Date() < deadline, link.isConnected else { return lose("The connection to cortlandd closed") }
        let attempt = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.attempt == attempt else { return }
            let client = DaemonControlClient()
            var request = attachRequest()
            request.windowToken = link.windowToken
            client.attach(to: link, request, timeout: max(0.5, deadline.timeIntervalSinceNow)) { [weak self] error in
                guard let self, self.attempt == attempt else { return client.detach() }
                if error != nil { return controlLost(upgrading: true, until: deadline) }
                self.client = client
                noteModes(client.snapshot)
                onReattached(client)
            }
        }
    }

    /// The control channel is back, with the panes as they were.
    var onReattached: (DaemonControlClient) -> Void = { _ in }

    // MARK: - Approval mode

    /// From the snapshot, or an `approval_mode` event.
    func noteModes(_ values: [String: JSONValue]) {
        if let mode = (values["approvalMode"] ?? values["mode"])?.stringValue { approvalMode = mode }
        if let mode = (values["sandboxApprovalMode"] ?? values["sandboxMode"])?.stringValue { sandboxApprovalMode = mode }
    }

    /// Changes the host's mode, never this Mac's.
    func setApprovalMode(_ mode: String, sandboxMode: String) {
        guard isConnected, let client else { return }
        client.sendWindowUpdate(["kind": .string("approval_mode"), "mode": .string(mode), "sandboxMode": .string(sandboxMode)])
        (approvalMode, sandboxApprovalMode) = (mode, sandboxMode)
    }

    // MARK: - What the window says

    static func text(for failure: Failure, host: RemoteHost) -> (title: String, detail: String) {
        let name = host.name.isEmpty ? host.host : host.name
        switch failure {
        case .ssh(let text):
            let asks = ["host key verification failed", "permission denied", "password", "passphrase", "authentication fail"]
                .contains { text.lowercased().contains($0) }
            let hint = asks && host.transport == "ssh"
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
        case .lost(let reason):
            return ("The connection to \(name) was lost.", reason)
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
