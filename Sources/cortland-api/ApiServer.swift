import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation

struct ServerOptions {
    static let port: UInt16 = 8443

    /// cortlandd's control socket.
    var controlSocket: String
    var configPath: String
    var tokenPath: String
    var logPath: String

    init(home: String, environment: [String: String]) {
        controlSocket = DaemonSocket.defaultControlPath(environment: environment)
        configPath = home + "/.config/cortland/config.toml"
        tokenPath = ApiToken.defaultPath(home: home)
        logPath = ApiLog.defaultPath(home: home)
    }

    /// Told each time what it's doing changes.
    var report: (RemoteReport.State) -> Void = { _ in }

    // What only tests change, in code: no flag, variable or config key does.

    /// Runs `tailscale` with these arguments.
    var tailscale: @Sendable ([String]) -> Result<Data, TailscaleFailure> = { TailscaleCLI().run($0) }
    /// Where to listen for this Mac's Tailscale address.
    var endpoint: (String) -> (address: String, port: UInt16) = { ($0, port) }
    /// Who a connection counts as coming from.
    var peer: (Peer) -> Peer = { $0 }
    var ownAddresses: () -> [String]? = interfaceAddresses
    var lookInterval: TimeInterval = 10
    var requestTimeout: TimeInterval = 10
    var keepaliveInterval: TimeInterval = 20
}

/// Cortland's control socket over HTTP, for the person's other devices on
/// Tailscale: cortland-linux's docs/protocol.md §13.5. There, `tailscale serve`
/// says who is calling; here the server listens on the Tailscale address itself
/// and asks Tailscale about each connection.
@MainActor final class ApiServer {
    static let maxConnections = 256
    static let maxWhois = 16
    static let maxStreams = 16
    static let maxWaitMs = 10 * 60 * 1000
    static let defaultTimeoutMs = 30_000
    static let maxReplyBytes = 16 * 1024 * 1024

    private let options: ServerOptions
    private let log: ApiLog
    private var isRunning = false

    private let statusQueue = DispatchQueue(label: "cortland-api.status")
    private let whoisQueue = DispatchQueue(label: "cortland-api.whois", attributes: .concurrent)
    private let nextLook = Delay()
    private var lastNote = ""
    private var lastState: RemoteReport.State?
    /// The last config.toml that could be read.
    private var lastConfig: RemoteConfig?

    /// The Tailscale address it listens on.
    private(set) var address: String?
    private(set) var owner: String?
    private var listener: (any DispatchSourceRead)?
    private var connections: [ObjectIdentifier: HttpConnection] = [:]
    private(set) var whoisRunning = 0
    private(set) var activeStreams = 0

    init(_ options: ServerOptions) {
        self.options = options
        log = ApiLog(path: options.logPath)
    }

    /// False if there's no token and none can be made: every request would be refused.
    func start() -> Bool {
        guard ApiToken.ensure(options.tokenPath) != nil else { return false }
        isRunning = true
        report(.starting)
        look()
        return true
    }

    func stop() {
        isRunning = false
        nextLook.cancel()
        stopListening()
    }

    // MARK: - Where it listens

    private func look() {
        let tailscale = options.tailscale
        statusQueue.async { [weak self] in
            let status = tailscale(["status", "--json"]).map(TailscaleStatus.init(json:))
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.looked(status) } }
        }
    }

    private func looked(_ result: Result<TailscaleStatus, TailscaleFailure>) {
        guard isRunning else { return }
        nextLook.set(options.lookInterval) { [weak self] in self?.look() }

        let status = (try? result.get()) ?? TailscaleStatus()
        owner = status.owner
        if status.address != address || address == nil {
            stopListening()
            guard let wanted = status.address else {
                var why = TailscaleFailure.failed
                if case .failure(let failure) = result { why = failure }
                report(why == .notInstalled ? .tailscaleMissing : .tailscaleStopped)
                return note("not listening: \(why.text)")
            }
            listen(on: wanted)
        }
        if let address { report(.running(url: "http://\(status.name ?? address):\(ServerOptions.port)")) }
    }

    private func listen(on wanted: String) {
        let (host, port) = options.endpoint(wanted)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let why = String(cString: strerror(errno))
            report(.failed(why: why))
            return note("can't listen: \(why)")
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        // Without it, connections that just ended keep the port for a while.
        // An address and port that something listens on are still refused.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var name = sockaddr_in()
        name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &name.sin_addr) == 1, name.sin_addr.s_addr != INADDR_ANY else {
            Darwin.close(fd)
            report(.failed(why: "can't listen on \(host)"))
            return note("can't listen on \(host)")
        }
        let bound = withUnsafePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 64) == 0 else {
            let isTaken = errno == EADDRINUSE
            let why = isTaken ? "the port is taken" : String(cString: strerror(errno))
            Darwin.close(fd)
            report(.failed(why: isTaken ? "port \(port) is taken" : why))
            return note("can't listen on \(host):\(port): \(why). Trying again every \(Int(options.lookInterval)) s")
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accept(fd) } }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        listener = source
        address = wanted
        note("listening on \(host):\(port)")
    }

    /// Its connections go too: they came to an address that's no longer this Mac's.
    private func stopListening() {
        listener?.cancel()
        listener = nil
        address = nil
        for connection in connections.values { connection.close() }
    }

    private func report(_ state: RemoteReport.State) {
        if state != lastState { options.report(state) }
        lastState = state
    }

    /// Logged once, not each time it looks.
    private func note(_ message: String) {
        if message != lastNote { log.write(message) }
        lastNote = message
    }

    // MARK: - Who's calling

    private func accept(_ listening: Int32) {
        guard listener != nil else { return }
        var name = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listening, $0, &length) }
        }
        guard fd >= 0 else { return }
        guard name.sin_family == sa_family_t(AF_INET), connections.count < Self.maxConnections else {
            Darwin.close(fd)
            return
        }
        let connection = HttpConnection(fd), id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.onClose = { [weak self] in self?.connections[id] = nil }
        admit(connection, from: options.peer(Peer(address: dottedAddress(name.sin_addr), port: UInt16(bigEndian: name.sin_port))))
    }

    /// Finds out who's calling before anything they sent is read. What they say
    /// of themselves, such as a Tailscale-User-Login header, proves nothing.
    private func admit(_ connection: HttpConnection, from peer: Peer) {
        // A sandboxed pane can reach this Mac's Tailscale address, and
        // Tailscale would say it's the owner.
        guard let own = options.ownAddresses() else {
            return refuse(connection, peer, "this Mac's own addresses can't be read")
        }
        if peer.isLoopback || peer.address == address || own.contains(peer.address) {
            return refuse(connection, peer, "it comes from this Mac")
        }
        guard whoisRunning < Self.maxWhois else {
            log.write("closed \(peer.address):\(peer.port): \(Self.maxWhois) callers are being looked up already")
            return connection.close()
        }
        whoisRunning += 1
        let tailscale = options.tailscale
        whoisQueue.async { [weak self] in
            let caller = tailscale(["whois", "--json", "\(peer.address):\(peer.port)"]).map(Caller.init(json:))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.whoisRunning -= 1
                    self?.identified(connection, peer, caller)
                }
            }
        }
    }

    private func identified(_ connection: HttpConnection, _ peer: Peer, _ result: Result<Caller, TailscaleFailure>) {
        guard !connection.isClosed else { return }
        let login: String
        switch result {
        case .failure(.timedOut): return refuse(connection, peer, "whois didn't answer in time")
        case .failure: return refuse(connection, peer, "whois failed")
        case .success(.unreadable): return refuse(connection, peer, "whois gave no login that could be read")
        case .success(.tagged): return refuse(connection, peer, "it's a tagged device")
        case .success(.person(let name)): login = name
        }
        guard let config = config() else { return refuse(connection, peer, "config.toml can't be read") }
        let allowed: [String]
        if config.allowedLogins.isEmpty {
            guard let owner else { return refuse(connection, peer, "the owner's login isn't known yet") }
            allowed = [owner]
        } else {
            allowed = config.allowedLogins.compactMap(normalizedLogin)
        }
        guard allowed.contains(where: { $0.utf8.elementsEqual(login.utf8) }) else {
            return refuse(connection, peer, "\(ApiLog.field(login)) isn't an allowed login")
        }
        connection.login = login
        connection.readRequest(timeout: options.requestTimeout) { [weak self, weak connection] request in
            guard let self, let connection else { return }
            handle(request, connection)
        }
    }

    private func refuse(_ connection: HttpConnection, _ peer: Peer, _ rule: String) {
        log.write("refused \(peer.address):\(peer.port): \(rule)")
        connection.answer(403, error: "Forbidden")
    }

    /// Read each time, so an edit counts at once.
    private func config() -> RemoteConfig? {
        if let config = RemoteConfig.load(options.configPath) { lastConfig = config }
        return lastConfig
    }

    // MARK: - Routes

    private func handle(_ request: HttpRequest, _ connection: HttpConnection) {
        // The token too is read each time: a new one counts without a restart.
        let check = RequestCheck(request, allowedOrigins: config()?.allowedOrigins ?? [], token: ApiToken.read(options.tokenPath))
        if let refusal = check.refusal {
            return connection.answer(refusal.status, error: refusal.error, headers: check.headers)
        }
        if check.isPreflight { return connection.answer(204, json: nil, headers: check.headers) }
        switch (request.method, request.path) {
        case ("GET", "/v1/health"): health(connection, check.headers)
        case ("POST", "/v1/command"): command(request, connection, check.headers)
        case ("GET", "/v1/events"): events(request, connection, check.headers)
        default: connection.answer(404, error: "Not found", headers: check.headers)
        }
    }

    private static let notRunning = "Cortland is not running"

    private func health(_ connection: HttpConnection, _ headers: HttpHeaders) {
        let control = Channel.connect(options.controlSocket)
        control?.close()
        connection.answer(200, json: Data(#"{"ok":true,"cortland_running":\#(control != nil)}"#.utf8), headers: headers)
    }

    /// One control-socket request, on its own connection to cortlandd. Its
    /// reply is passed on as it is.
    private func command(_ request: HttpRequest, _ connection: HttpConnection, _ headers: HttpHeaders) {
        guard var object = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] else {
            return connection.answer(400, error: "Invalid JSON object", headers: headers)
        }
        guard let action = object["action"] as? String, !action.isEmpty else {
            return connection.answer(400, error: "Missing action", headers: headers)
        }
        guard action != "events", action != "show_diff" else {
            return connection.answer(400, error: "Action not allowed on /v1/command: \(action)", headers: headers)
        }
        var timeout = Self.defaultTimeoutMs
        if action.hasPrefix("wait_") {
            if let asked = (object["timeout_ms"] as? NSNumber)?.doubleValue, asked > 0 {
                if asked > Double(Self.maxWaitMs) { object["timeout_ms"] = Self.maxWaitMs }
                timeout = Int(min(asked, Double(Self.maxWaitMs)))
            }
            timeout += 5000
        }
        log.command(login: connection.login, action: action, pane: object["pane_id"] as? String ?? "")

        // Written again rather than passed on: it has to be one line, and
        // cortlandd must see the same action as the checks above did.
        guard let line = try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes) else {
            return connection.answer(400, error: "Invalid JSON object", headers: headers)
        }
        guard let control = Channel.connect(options.controlSocket) else {
            return connection.answer(503, error: Self.notRunning, headers: headers)
        }
        let deadline = Delay()
        var reply = Data()
        func finish(_ answer: () -> Void) {
            deadline.cancel()
            control.close()
            answer()
        }
        control.onData = { bytes in
            if let end = bytes.firstIndex(of: UInt8(ascii: "\n")) {
                reply.append(contentsOf: bytes[..<end])
                return finish { connection.answer(200, json: reply, headers: headers) }
            }
            reply.append(contentsOf: bytes)
            if reply.count > Self.maxReplyBytes {
                finish { connection.answer(502, error: "Upstream reply too large", headers: headers) }
            }
        }
        control.onEnd = {
            finish {
                if reply.isEmpty {
                    connection.answer(502, error: "Upstream closed connection", headers: headers)
                } else {
                    connection.answer(200, json: reply, headers: headers)
                }
            }
        }
        deadline.set(Double(timeout) / 1000) {
            finish { connection.answer(504, error: "Upstream request timed out", headers: headers) }
        }
        whenClosed(connection) { finish {} }
        control.read(true)
        control.send(line + Data("\n".utf8))
    }

    /// Server-Sent Events: a subscription of its own to cortlandd's events.
    private func events(_ request: HttpRequest, _ connection: HttpConnection, _ headers: HttpHeaders) {
        guard activeStreams < Self.maxStreams else {
            return connection.answer(503, error: "Too many event streams", headers: headers)
        }
        var subscription = ["action": "events"]
        for name in ["pane_id", "type"] {
            if let value = Self.parameter(name, in: request.query), !value.isEmpty { subscription[name] = value }
        }
        guard let line = try? JSONSerialization.data(withJSONObject: subscription, options: .withoutEscapingSlashes),
              let control = Channel.connect(options.controlSocket) else {
            return connection.answer(503, error: Self.notRunning, headers: headers)
        }
        activeStreams += 1
        let keepalive = Delay()
        whenClosed(connection) { [weak self] in
            keepalive.cancel()
            control.close()
            self?.activeStreams -= 1
        }
        var buffer = Data()
        control.onData = { [weak connection] bytes in
            var rest = bytes
            while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                buffer.append(contentsOf: rest[..<end])
                rest = rest[(end + 1)...]
                if buffer.last == UInt8(ascii: "\r") { buffer.removeLast() }
                if !buffer.isEmpty { connection?.stream(Data("data: ".utf8) + buffer + Data("\n\n".utf8)) }
                buffer = Data()
            }
            buffer.append(contentsOf: rest)
        }
        control.onEnd = { [weak connection] in connection?.close() }
        connection.startStream(headers: headers)
        keepAlive(connection, keepalive)
        control.read(true)
        control.send(line + Data("\n".utf8))
    }

    private func keepAlive(_ connection: HttpConnection, _ timer: Delay) {
        timer.set(options.keepaliveInterval) { [weak self, weak connection] in
            guard let self, let connection, !connection.isClosed else { return }
            connection.stream(Data(": keepalive\n\n".utf8))
            if !connection.isClosed { keepAlive(connection, timer) }
        }
    }

    /// Runs `action` too when the connection closes, however it does.
    private func whenClosed(_ connection: HttpConnection, _ action: @escaping () -> Void) {
        let earlier = connection.onClose
        connection.onClose = {
            action()
            earlier?()
        }
    }

    static func parameter(_ name: String, in query: String) -> String? {
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if (parts[0].removingPercentEncoding ?? parts[0]) == name {
                return parts.count > 1 ? parts[1].removingPercentEncoding ?? parts[1] : ""
            }
        }
        return nil
    }
}
