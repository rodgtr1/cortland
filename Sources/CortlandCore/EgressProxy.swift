import Darwin

/// The way out for a sandboxed pane, or a check, that may reach only listed hosts (Linux's
/// tools/daemon/egressproxy.h): an HTTP proxy on a loopback port of its own.
/// It takes only CONNECT, only to the hosts and ports listed, and passes the bytes
/// on unread. It looks names up itself, and connects to the very address it
/// checked. Whose pane a program is in is decided by its sandbox
/// (`Sandbox.ProxyAccess`), which `start` returns the pane's profile's part of.
///
/// What passes through isn't decrypted, so it can't tell whether the server behind
/// an allowed name is the one the program then asks for (domain fronting).
///
/// Answers: 200 once connected. 403 is a refusal: another pane's program, a host
/// not listed, an address in place of a name, or a name with no public address.
/// 502 and 504 mean it was allowed but the host couldn't be found or reached. 400,
/// 405, 408 and 431 are for a request it won't take, 503 for too many at once.
///
/// Nothing blocks: whoever starts it watches `loop.descriptor`, on the same thread.
/// cortlandd runs a pane's; whoever runs a check runs the check's (`Verify.Confinement`).
public final class EgressProxy {
    struct Limits {
        /// To send the whole request.
        var requestMs = 10_000
        /// For one address.
        var connectMs = 10_000
        /// For the lookup and every address tried.
        var openMs = 30_000
        /// With one side finished and the other silent.
        var halfClosedMs = 60_000
        var maxConnections = 128
    }
    struct StartError: Error, CustomStringConvertible { let description: String }
    static let maxRequestBytes = 8 * 1024
    static let maxAddressesTried = 8

    /// Calls back on the loop, later. Releasing what it returns gives up.
    typealias Resolver = (_ host: String, _ loop: EgressLoop, _ done: @escaping ([EgressAddress]) -> Void) -> AnyObject
    /// A non-blocking socket, connected or connecting.
    typealias Connector = (_ address: EgressAddress, _ port: UInt16) -> Result<Int32, EgressError>

    public let loop = EgressLoop()
    /// Each time it refuses this pane a host (403): which one, and nothing else of
    /// the request. The name is as it was sent, checked only by `RefusedHosts`.
    public var onRefused: ((_ host: String, _ port: UInt16) -> Void)?
    /// Each time a listed host has sent something.
    public var onReceived: (() -> Void)?
    fileprivate let hosts: AllowedHosts
    fileprivate let resolver: Resolver
    fileprivate let connector: Connector
    fileprivate let limits: Limits
    private let isGranted: (pid_t) -> Bool
    private let name: String
    private var fd: Int32 = -1
    private var port: UInt16 = 0
    private var retry: UInt?
    fileprivate var connections: [ObjectIdentifier: EgressConnection] = [:]
    var connectionCount: Int { connections.count }

    /// `name` is new for each pane, and stays the same for as long as its profile does.
    public convenience init(hosts: AllowedHosts, name: String = Sandbox.ProxyAccess.newName()) {
        self.init(hosts: hosts, name: name, limits: Limits(), resolver: { EgressLookup($0, on: $1, done: $2) },
                  connector: { $0.connect(port: $1) }, isGranted: { Sandbox.ProxyAccess.isGranted(name, to: $0) })
    }

    /// For tests only, which have no internet to reach.
    init(hosts: AllowedHosts, name: String, limits: Limits, resolver: @escaping Resolver,
         connector: @escaping Connector, isGranted: @escaping (pid_t) -> Bool) {
        self.hosts = hosts
        self.name = name
        self.limits = limits
        self.resolver = resolver
        self.connector = connector
        self.isGranted = isGranted
    }

    deinit { stop() }

    /// Listens on 127.0.0.1: at `port`, for a pane whose profile names it already,
    /// else at any free one.
    public func start(port: UInt16 = 0) throws -> Sandbox.ProxyAccess {
        stop()
        guard loop.descriptor >= 0 else { throw StartError(description: "proxy kqueue() failed") }
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError(description: "proxy socket() failed: \(describe(errno))") }
        prepareEgressSocket(fd)
        // Connections that have ended would keep the port for a while.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let listening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 128) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard listening else {
            let error = StartError(description: "proxy can't listen on 127.0.0.1:\(port): \(describe(errno))")
            close(fd)
            fd = -1
            throw error
        }
        self.port = UInt16(bigEndian: address.sin_port)
        watchForConnections()
        return Sandbox.ProxyAccess(port: self.port, name: name)
    }

    /// Ends every connection too.
    public func stop() {
        guard fd >= 0 else { return }
        loop.cancel(retry)
        loop.onReadable(fd, nil)
        close(fd)
        fd = -1
        let ended = connections.values
        connections = [:]
        for connection in ended { connection.close() }
    }

    private func watchForConnections() {
        loop.onReadable(fd) { [weak self] in self?.accept() }
    }

    private func accept() {
        while fd >= 0 {
            var from = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(fd, $0, &size) }
            }
            if client < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                if errno != EAGAIN {
                    // Out of files, say: it would be readable again at once.
                    loop.onReadable(fd, nil)
                    retry = loop.after(1000) { [weak self] in self?.watchForConnections() }
                }
                return
            }
            prepareEgressSocket(client)
            // Past the limit, even an answer would hold on to a file for a while.
            if connections.count >= limits.maxConnections * 2 {
                close(client)
                continue
            }
            let connection = EgressConnection(client: client, proxy: self)
            connections[ObjectIdentifier(connection)] = connection
            // Every process that has the other end, before anything it says counts.
            let peers = Self.clients(ofLoopbackPort: port, from: UInt16(bigEndian: from.sin_port))
            if peers.isEmpty || !peers.allSatisfy(isGranted) {
                connection.answer(403, "This proxy is another pane's")
            } else if connections.count > limits.maxConnections || Self.isShortOfFiles(client) {
                connection.answer(503, "Too many connections at once")
            }
        }
    }

    /// This user's processes that hold the client's end of a connection to
    /// 127.0.0.1:`port` from `clientPort`. None if it has closed it already.
    static func clients(ofLoopbackPort port: UInt16, from clientPort: UInt16) -> [pid_t] {
        /// Filled by `call`, which returns the bytes it wrote, with room for what
        /// is started or opened between asking how many there are and getting them.
        func list<T>(_ empty: T, _ call: (UnsafeMutableRawPointer?, Int32) -> Int32) -> ArraySlice<T> {
            let stride = MemoryLayout<T>.stride
            var items = [T](repeating: empty, count: Int(max(call(nil, 0), 0)) / stride + 64)
            let bytes = items.withUnsafeMutableBytes { call($0.baseAddress, Int32($0.count)) }
            return items[..<(Int(max(bytes, 0)) / stride)]
        }
        let loopback = INADDR_LOOPBACK.bigEndian
        return list(pid_t(0)) { proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0, $1) }.filter { pid in
            guard pid > 0 else { return false }
            return list(proc_fdinfo()) { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0, $1) }.contains { file in
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET),
                      proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      info.psi.soi_kind == SOCKINFO_TCP else { return false }
                let ends = info.psi.soi_proto.pri_tcp.tcpsi_ini
                return UInt16(truncatingIfNeeded: ends.insi_fport).byteSwapped == port
                    && UInt16(truncatingIfNeeded: ends.insi_lport).byteSwapped == clientPort
                    && ends.insi_faddr.ina_46.i46a_addr4.s_addr == loopback
                    && ends.insi_laddr.ina_46.i46a_addr4.s_addr == loopback
            }
        }
    }

    /// cortlandd needs files for its panes: a sandbox that opens connection after
    /// connection must not use them up. New files get the lowest free number, so a
    /// high one means many are open.
    private static func isShortOfFiles(_ fd: Int32) -> Bool {
        var limit = rlimit()
        return getrlimit(RLIMIT_NOFILE, &limit) == 0 && rlim_t(fd) >= limit.rlim_cur / 2
    }
}

private func describe(_ error: Int32) -> String { String(cString: strerror(error)) }

/// What a program asks for.
struct EgressRequest {
    let host: String
    let port: UInt16

    struct Refusal: Error {
        let status: Int
        let why: String
        /// Whom it asked for, when that's what is refused.
        var target: (host: String, port: UInt16)?
    }

    /// `head` is everything before the blank line. Only the request line counts
    /// here; the headers go nowhere, but must still be well formed.
    init(_ head: some Collection<UInt8>) throws(Refusal) {
        let (cr, lf, tab) = (UInt8(ascii: "\r"), UInt8(ascii: "\n"), UInt8(ascii: "\t"))
        var lines: [[UInt8]] = [[]]
        var afterCR = false
        for byte in head {
            if afterCR != (byte == lf) { throw Refusal(status: 400, why: "The request's lines must end in CRLF") }
            afterCR = byte == cr
            if byte == lf {
                lines.append([])
            } else if byte != cr {
                if (byte < 0x20 && byte != tab) || byte == 0x7f {
                    throw Refusal(status: 400, why: "The request has a control character")
                }
                lines[lines.count - 1].append(byte)
            }
        }
        if afterCR { throw Refusal(status: 400, why: "The request's lines must end in CRLF") }

        let words = lines.removeFirst().split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false)
        guard words.count == 3, Self.isToken(words[0]), !words[1].isEmpty,
              words[2].elementsEqual("HTTP/1.1".utf8) || words[2].elementsEqual("HTTP/1.0".utf8) else {
            throw Refusal(status: 400, why: "Malformed request line")
        }
        for line in lines {
            guard let colon = line.firstIndex(of: UInt8(ascii: ":")), Self.isToken(line[..<colon]) else {
                throw Refusal(status: 400, why: "Malformed header")
            }
            if ["content-length", "transfer-encoding"].contains(String(decoding: line[..<colon], as: UTF8.self).lowercased()) {
                throw Refusal(status: 400, why: "A CONNECT request has no body")
            }
        }
        guard words[0].elementsEqual("CONNECT".utf8) else {
            throw Refusal(status: 405, why: "Only CONNECT (https) goes through this proxy")
        }
        guard let colon = words[1].lastIndex(of: UInt8(ascii: ":")),
              let port = AllowedHosts.port(words[1][(colon + 1)...]) else {
            throw Refusal(status: 400, why: "CONNECT needs host:port")
        }
        let name = words[1][..<colon]
        if AllowedHosts.looksLikeAddress(name) {
            throw Refusal(status: 403, why: "Addresses aren't allowed, only listed host names",
                          target: (String(decoding: name, as: UTF8.self), port))
        }
        guard AllowedHosts.isHostName(name) else { throw Refusal(status: 400, why: "Malformed host name") }
        host = String(decoding: name, as: UTF8.self).lowercased()
        self.port = port
    }

    private static func isToken(_ text: some Collection<UInt8>) -> Bool {
        !text.isEmpty && text.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"): true
            default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
            }
        }
    }
}

/// One program's connection. The proxy keeps it until `finish`.
final class EgressConnection {
    private enum State { case request, opening, relaying, answered, finished }

    private unowned let proxy: EgressProxy
    private let loop: EgressLoop
    private let client: Int32
    private var server: Int32 = -1
    private var state = State.request
    private var input: [UInt8] = []
    private var host = ""
    private var port: UInt16 = 0
    private var lookup: AnyObject?
    /// Checked, and still to try.
    private var addresses: ArraySlice<EgressAddress> = []
    private var lastError: Int32 = 0
    private var timedOut = false
    /// Client to server, and back.
    private var out = EgressRelay(), back = EgressRelay()
    private var timer: UInt?, connectTimer: UInt?

    init(client: Int32, proxy: EgressProxy) {
        self.client = client
        self.proxy = proxy
        loop = proxy.loop
        watch(client, read: true)
        startTimer(proxy.limits.requestMs)
    }

    func answer(_ status: Int, _ why: String) {
        lookup = nil
        dropServer()
        let body = "Cortland: \(why).\n"
        let reply = Array(("HTTP/1.1 \(status) \(Self.name(of: status))\r\n" + (status == 405 ? "Allow: CONNECT\r\n" : "")
            + "Content-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body).utf8)
        // The first thing sent on this socket, so there's room for it.
        _ = send(client, reply, reply.count, 0)
        shutdown(client, SHUT_WR)
        // Closing with input unread could lose the answer on its way: read what
        // still comes, but not for long.
        state = .answered
        watch(client, read: true)
        startTimer(1000)
    }

    private func refuse(_ why: String) {
        proxy.onRefused?(host, port)
        answer(403, why)
    }

    private static func name(of status: Int) -> String {
        switch status {
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 431: "Request Header Fields Too Large"
        case 502: "Bad Gateway"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        default: "Error"
        }
    }

    private func finish() {
        close()
        proxy.connections[ObjectIdentifier(self)] = nil
    }

    /// For `finish`, and for a proxy that has let go of it (and may be going itself).
    fileprivate func close() {
        guard state != .finished else { return }
        state = .finished
        lookup = nil
        loop.cancel(timer)
        dropServer()
        watch(client)
        Darwin.close(client)
    }

    private func dropServer() {
        loop.cancel(connectTimer)
        guard server >= 0 else { return }
        watch(server)
        Darwin.close(server)
        server = -1
    }

    private func watch(_ fd: Int32, read: Bool = false, write: Bool = false) {
        let ready: () -> Void = { [weak self] in
            guard let self else { return }
            fd == self.client ? self.clientReady() : self.serverReady()
        }
        loop.onReadable(fd, read ? ready : nil)
        loop.onWritable(fd, write ? ready : nil)
    }

    private func startTimer(_ milliseconds: Int) {
        loop.cancel(timer)
        timer = loop.after(milliseconds) { [weak self] in
            guard let self else { return }
            self.timer = nil
            switch self.state {
            case .request: self.answer(408, "The request took too long")
            case .opening: self.answer(504, "\(self.host) didn't answer in time")
            case .relaying, .answered, .finished: self.finish()
            }
        }
    }

    private func clientReady() {
        if state == .relaying { return relay() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = recv(client, &buffer, buffer.count, 0)
        if n < 0, errno == EAGAIN || errno == EINTR { return }
        if state == .answered {
            if n <= 0 { finish() }
            return
        }
        if n < 0 || (n == 0 && input.isEmpty) { return finish() }
        if n == 0 { return answer(400, "The request is incomplete") }
        // The blank line may have begun in what came before.
        let searched = max(input.count - 3, 0)
        input += buffer[..<n]
        let end = input.indices.dropFirst(searched).first { input[$0...].starts(with: "\r\n\r\n".utf8) }
        if end.map({ $0 + 4 }) ?? input.count > EgressProxy.maxRequestBytes { return answer(431, "The request is too large") }
        if let end { open(end) }
    }

    private func open(_ end: Int) {
        // Nothing more is read until it's connected.
        watch(client)
        state = .opening
        do throws(EgressRequest.Refusal) {
            let request = try EgressRequest(input[..<end])
            (host, port) = (request.host, request.port)
        } catch {
            if let target = error.target { proxy.onRefused?(target.host, target.port) }
            return answer(error.status, error.why)
        }
        input.removeFirst(end + 4)
        // Before the lookup: that alone would tell a name's DNS server something.
        guard proxy.hosts.allows(host, port: port) else {
            return refuse("\(host):\(port) isn't on the list of allowed hosts")
        }
        startTimer(proxy.limits.openMs)
        lookup = proxy.resolver(host, loop) { [weak self] found in self?.resolved(found) }
    }

    private func resolved(_ found: [EgressAddress]) {
        guard state == .opening else { return }  // it took too long
        if found.isEmpty { return answer(502, "\(host) couldn't be found") }
        addresses = found.filter(\.isPublic).prefix(EgressProxy.maxAddressesTried)
        if addresses.isEmpty { return refuse("\(host) has no public address") }
        tryNextAddress()
    }

    private func tryNextAddress() {
        dropServer()
        while let address = addresses.popFirst() {
            switch proxy.connector(address, port) {
            case .failure(let error): lastError = error.code
            case .success(let fd):
                server = fd
                watch(server, write: true)
                connectTimer = loop.after(proxy.limits.connectMs) { [weak self] in
                    self?.timedOut = true
                    self?.tryNextAddress()
                }
                return
            }
        }
        if timedOut { return answer(504, "\(host) didn't answer in time") }
        answer(502, "Couldn't connect to \(host): \(describe(lastError))")
    }

    private func serverReady() {
        if state == .relaying { return relay() }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(server, SOL_SOCKET, SO_ERROR, &error, &size) != 0 { error = errno }
        if error != 0 {
            lastError = error
            return tryNextAddress()
        }
        loop.cancel(connectTimer)
        loop.cancel(timer)
        timer = nil
        lookup = nil
        var on: Int32 = 1
        for fd in [client, server] { setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, size) }
        setsockopt(server, SOL_SOCKET, SO_KEEPALIVE, &on, size)  // a server that vanished
        back = EgressRelay(first: Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8))
        out = EgressRelay(first: input)  // sent before the answer came
        input = []
        state = .relaying
        relay()
    }

    private func relay() {
        let sent = out.pump(from: client, to: server)
        let before = back.bytesRead
        let received = back.pump(from: server, to: client)
        if back.bytesRead > before { proxy.onReceived?() }
        if out.isDone && back.isDone { return finish() }
        // Quiet is fine while both sides are open; once one has finished, the
        // other may never say it has too.
        if out.isDone || back.isDone, sent || received || timer == nil { startTimer(proxy.limits.halfClosedMs) }
        watch(client, read: out.wantsRead, write: back.wantsWrite)
        watch(server, read: back.wantsRead, write: out.wantsWrite)
    }
}
