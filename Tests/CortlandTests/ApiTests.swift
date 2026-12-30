import CortlandCore
import CortlandDaemonProtocol
import Darwin
import XCTest
@testable import cortland_api

// cortland-api, tested as cortland-linux's tests/api_tests.cpp tests its own:
// a real server and real connections, with a stand-in for Tailscale and, but
// for one test, for cortlandd.

private let token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
private let auth = ["Authorization": "Bearer " + token]
private let json = ["Content-Type": "application/json"]

/// What `tailscale` says, from whichever thread asks.
final class FakeTailscale: @unchecked Sendable {
    typealias Reply = Result<Data, TailscaleFailure>
    private let lock = NSLock()
    private var _status: Reply
    private var _whois: @Sendable (String) -> Reply
    private var _asked: [String] = []

    init(status: Reply = FakeTailscale.up(), whois: @escaping @Sendable (String) -> Reply = { _ in FakeTailscale.person("alice@example.com") }) {
        _status = status
        _whois = whois
    }

    var status: Reply {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }
    var whois: @Sendable (String) -> Reply {
        get { lock.withLock { _whois } }
        set { lock.withLock { _whois = newValue } }
    }
    /// The `ip:port` of each whois.
    var asked: [String] { lock.withLock { _asked } }

    var run: @Sendable ([String]) -> Reply {
        { [self] arguments in
            if arguments == ["status", "--json"] { return status }
            guard arguments.count == 3, arguments[0] == "whois", arguments[1] == "--json" else { return .failure(.failed) }
            lock.withLock { _asked.append(arguments[2]) }
            return whois(arguments[2])
        }
    }

    static func up(_ address: String = "100.64.0.5", owner: String? = "alice@example.com") -> Reply {
        let users = owner.map { #""7":{"ID":7,"LoginName":"\#($0)"}"# } ?? ""
        return .success(Data(#"{"BackendState":"Running","Self":{"UserID":7,"TailscaleIPs":["fd7a:115c:a1e0::5","\#(address)"]},"User":{\#(users)}}"#.utf8))
    }
    static let stopped = Reply.success(Data(#"{"BackendState":"Stopped","Self":{"UserID":7,"TailscaleIPs":null},"User":{"7":{"LoginName":"alice@example.com"}}}"#.utf8))
    static func person(_ login: String, tags: String? = nil) -> Reply {
        .success(Data(#"{"Node":{"ID":1\#(tags.map { #","Tags":\#($0)"# } ?? "")},"UserProfile":{"LoginName":"\#(login)"}}"#.utf8))
    }
}

struct ApiResponse {
    var status = 0
    var headers: [String: String] = [:]
    var body = ""
    /// Nothing at all came before it closed.
    var isEmpty = true

    init(_ raw: Data) {
        isEmpty = raw.isEmpty
        guard let end = raw.range(of: Data("\r\n\r\n".utf8)) else { return }
        let lines = String(decoding: raw[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        status = Int(lines[0].split(separator: " ").dropFirst().first ?? "") ?? 0
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            headers[parts[0].lowercased()] = parts.count > 1 ? parts[1] : ""
        }
        body = String(decoding: raw[end.upperBound...], as: UTF8.self)
    }

    var object: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:] }
}

/// A client's connection. Its reads and writes block, so never on the main
/// thread. The threads that use the descriptor keep it open: closed under one,
/// its number would be the next client's, whose bytes that thread would take.
final class ApiClient: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var data = Data()
    private var ended = false

    /// Nil if nothing listens there.
    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = loopback(port) { Darwin.connect(fd, $0, $1) }
        guard connected == 0 else { return nil }
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            while case let n = read(fd, &buffer, buffer.count), n > 0 { lock.withLock { data.append(contentsOf: buffer[..<n]) } }
            lock.withLock { ended = true }
        }
    }

    deinit { close(fd) }

    func send(_ bytes: Data) {
        DispatchQueue.global().async { [self] in
            bytes.withUnsafeBytes { all in
                var sent = 0
                while sent < all.count {
                    let n = write(fd, all.baseAddress! + sent, all.count - sent)
                    if n <= 0 { return }
                    sent += n
                }
            }
        }
    }

    var received: Data { lock.withLock { data } }
    var text: String { String(decoding: received, as: UTF8.self) }
    var isEnded: Bool { lock.withLock { ended } }
    /// The reader's `read` returns, and the server sees the client gone.
    func hangUp() { shutdown(fd, SHUT_RDWR) }
}

private func loopback<T>(_ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
}

/// A socket on a free port of 127.0.0.1, listening. Its port, and the socket.
/// Not one the system hands out by itself (49152 and up): another program
/// could be given it before the server listens there.
func listenOnLoopback() -> (port: UInt16, fd: Int32) {
    while true {
        let port = UInt16.random(in: 20_000..<45_000)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if loopback(port, { bind(fd, $0, $1) }) == 0, listen(fd, 1) == 0 { return (port, fd) }
        close(fd)
    }
}

func freePort() -> UInt16 {
    let (port, fd) = listenOnLoopback()
    close(fd)
    return port
}

/// Stands in for cortlandd's control socket: echoes commands, holds waits, and
/// streams events.
private final class FakeCortland: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String
    private let fd: Int32
    private var _received: [[String: Any]] = []
    private var subscribers: [(fd: Int32, pane: String?, type: String?)] = []
    private var waits: [Int32] = []
    private let backlog: [[String: Any]]
    private let holdsWaits: Bool

    var received: [[String: Any]] { lock.withLock { _received } }
    var subscriberCount: Int { lock.withLock { subscribers.count } }

    init(_ path: String, backlog: [[String: Any]] = [], holdsWaits: Bool = false) {
        (self.path, self.backlog, self.holdsWaits) = (path, backlog, holdsWaits)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertEqual(DaemonSocket.withAddress(path) { bind(fd, $0, $1) }, 0)
        XCTAssertEqual(listen(fd, 64), 0)
        Thread.detachNewThread { [self] in
            while case let client = accept(fd, nil, nil), client >= 0 {
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    func stop() {
        unlink(path)
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    static func line(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
    }
    private func write(_ object: [String: Any], to client: Int32) {
        let line = Array(Self.line(object))
        _ = Darwin.write(client, line, line.count)
    }

    private func serve(_ client: Int32) {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while !data.contains(10) {
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { close(client); return }  // only asked whether it's there
            data.append(contentsOf: buffer[..<n])
        }
        let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let action = request["action"] as? String ?? ""
        if action == "events" {
            let (pane, type) = (request["pane_id"] as? String, request["type"] as? String)
            write(["type": "hello"], to: client)
            lock.withLock {
                _received.append(request)
                for event in backlog where matches(event, pane, type) { write(event, to: client) }
                subscribers.append((client, pane, type))
            }
            return
        }
        let isHeld = holdsWaits && action.hasPrefix("wait_")
        lock.withLock {
            _received.append(request)
            if isHeld { waits.append(client) }
        }
        if isHeld { return }
        write(["ok": true, "result": ["echo_action": action, "echo_req": request]], to: client)
        close(client)
    }

    private func matches(_ event: [String: Any], _ pane: String?, _ type: String?) -> Bool {
        (pane == nil || event["pane_id"] as? String == pane) && (type == nil || event["type"] as? String == type)
    }

    func broadcast(_ event: [String: Any]) {
        lock.withLock { for s in subscribers where matches(event, s.pane, s.type) { write(event, to: s.fd) } }
    }

    func releaseWaits(_ reply: [String: Any]) {
        lock.withLock {
            for client in waits { write(reply, to: client); close(client) }
            waits = []
        }
    }
}

@MainActor final class ApiTests: XCTestCase {
    private var root = ""
    private var tailscale = FakeTailscale()
    private var options: ServerOptions!
    private var port: UInt16 = 0
    private var server: ApiServer?
    private var cortland: FakeCortland?

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "api-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        tailscale = FakeTailscale()
        port = freePort()
        options = ServerOptions(home: root, environment: ["HOME": root])
        options.controlSocket = root + "/c.sock"
        options.configPath = root + "/config.toml"
        options.tokenPath = root + "/state/api-token"
        options.tailscale = tailscale.run
        options.endpoint = { [port] _ in ("127.0.0.1", port) }
        // A phone on the tailnet, not one of this Mac's addresses.
        options.peer = { Peer(address: "100.101.102.103", port: $0.port) }
        options.ownAddresses = { ["127.0.0.1", "192.168.1.20", "100.64.0.5"] }
        options.lookInterval = 0.05
        try writeToken(token)
        try writeConfig("[remote]\nallowed_logins = [\"alice@example.com\"]\n")
    }

    override func tearDown() async throws {
        server?.stop()
        cortland?.stop()
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: - Helpers

    private func writeToken(_ token: String) throws {
        let folder = (options.tokenPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try (token + "\n").write(toFile: options.tokenPath, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(options.tokenPath, 0o600), 0)
    }

    private func writeConfig(_ text: String) throws { try text.write(toFile: options.configPath, atomically: true, encoding: .utf8) }

    private var log: String { (try? String(contentsOfFile: options.logPath, encoding: .utf8)) ?? "" }

    private func eventually(_ what: String, seconds: Double = 10, line: UInt = #line, _ isTrue: () -> Bool) async {
        let deadline = Date() + seconds
        while !isTrue() {
            guard Date() < deadline else { return XCTFail("never: \(what)", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Starts the server and waits until it listens.
    private func start(line: UInt = #line) async {
        let server = ApiServer(options)
        self.server = server
        XCTAssertTrue(server.start(), line: line)
        await eventually("listens", line: line) { server.address != nil }
    }

    private func startCortland(backlog: [[String: Any]] = [], holdsWaits: Bool = false) {
        cortland = FakeCortland(options.controlSocket, backlog: backlog, holdsWaits: holdsWaits)
    }

    private func raw(_ method: String, _ target: String, _ headers: [String: String], _ body: String = "") -> Data {
        var head = "\(method) \(target) HTTP/1.1\r\nHost: mac\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if !body.isEmpty, headers["Transfer-Encoding"] == nil, headers["Content-Length"] == nil { head += "Content-Length: \(body.utf8.count)\r\n" }
        return Data((head + "\r\n" + body).utf8)
    }

    private func open(_ bytes: Data = Data(), port: UInt16? = nil, line: UInt = #line) throws -> ApiClient {
        let client = try XCTUnwrap(ApiClient(port: port ?? self.port), "nothing listens", line: line)
        client.send(bytes)
        return client
    }

    private func send(_ bytes: Data, port: UInt16? = nil, line: UInt = #line) async throws -> ApiResponse {
        let client = try open(bytes, port: port, line: line)
        await eventually("answers", line: line) { client.isEnded }
        client.hangUp()
        return ApiResponse(client.received)
    }

    private func get(_ target: String = "/v1/health", _ headers: [String: String] = auth, line: UInt = #line) async throws -> ApiResponse {
        try await send(raw("GET", target, headers), line: line)
    }

    private func post(_ body: String = #"{"action":"pane_list"}"#, _ headers: [String: String] = auth.merging(json) { $1 },
                      line: UInt = #line) async throws -> ApiResponse {
        try await send(raw("POST", "/v1/command", headers, body), line: line)
    }

    /// Refused as a stranger, with the rule in the log, and nothing reached cortlandd.
    private func assertForbidden(_ response: ApiResponse, _ rule: String, line: UInt = #line) {
        XCTAssertEqual(response.status, 403, line: line)
        XCTAssertEqual(response.body, #"{"ok":false,"error":"Forbidden"}"#, line: line)
        let last = log.split(separator: "\n").last.map(String.init) ?? ""
        XCTAssertTrue(last.contains(" refused ") && last.hasSuffix(": " + rule), "\(last), not \(rule)", line: line)
        XCTAssertEqual(cortland?.received.count ?? 0, 0, line: line)
        XCTAssertFalse(log.contains("action="), line: line)
    }

    // MARK: - Who's calling

    /// Loopback, listed or not, and each of this Mac's addresses, though
    /// Tailscale would say it's the owner. In place of Linux's
    /// nonRootPeerRefused and missingForwardedForRefused too.
    func test_ownNodeAddressRefused() async throws {
        startCortland()
        var from = ""
        options.peer = { Peer(address: from, port: $0.port) }
        await start()
        for address in ["127.0.0.1", "127.8.9.10", "192.168.1.20", "100.64.0.5"] {
            from = address
            assertForbidden(try await post(), "it comes from this Mac")
        }
        XCTAssertEqual(tailscale.asked, [], "whois isn't asked about them")
        // Another device is let in, and is who whois is asked about.
        from = "100.101.102.103"
        let allowed = try await post()
        XCTAssertEqual(allowed.status, 200)
        XCTAssertEqual(tailscale.asked.count, 1)
        XCTAssertTrue(tailscale.asked[0].hasPrefix("100.101.102.103:"))
        XCTAssertNotEqual(tailscale.asked[0].split(separator: ":")[1], "\(port)", "the caller's port")
    }

    /// With nothing put in place of the caller's address or this Mac's.
    func test_ownNodeAddressRefused_asProductionReadsThem() async throws {
        startCortland()
        let real = ServerOptions(home: root, environment: [:])
        options.peer = real.peer
        options.ownAddresses = real.ownAddresses
        await start()
        assertForbidden(try await post(), "it comes from this Mac")

        let own = try XCTUnwrap(interfaceAddresses())
        XCTAssertTrue(own.contains("127.0.0.1"))
        for address in own {
            server?.stop()
            options.peer = { Peer(address: address, port: $0.port) }
            await start()
            assertForbidden(try await post(), "it comes from this Mac")
        }
        XCTAssertEqual(tailscale.asked, [])
    }

    func test_ownAddressesUnreadable_refused() async throws {
        options.ownAddresses = { nil }
        await start()
        assertForbidden(try await post(), "this Mac's own addresses can't be read")
    }

    /// The Tailscale address it listens on is its own, whatever the interfaces say.
    func test_listeningAddressRefused_whenNoInterfaceHasIt() async throws {
        options.ownAddresses = { [] }
        options.peer = { Peer(address: "100.64.0.5", port: $0.port) }
        await start()
        assertForbidden(try await post(), "it comes from this Mac")
    }

    func test_wrongLoginRefused() async throws {
        try writeConfig("[remote]\nallowed_logins = [\" Alice@Example.COM \"]\n")
        startCortland()
        tailscale.whois = { _ in FakeTailscale.person("bob@example.com") }
        await start()
        assertForbidden(try await post(), "bob@example.com isn't an allowed login")
        // Trimmed, in any case.
        tailscale.whois = { _ in FakeTailscale.person("  alice@EXAMPLE.com ") }
        let allowed = try await get()
        XCTAssertEqual(allowed.status, 200)
        // A list with no login in it lets no one in, the owner included.
        try writeConfig("[remote]\nallowed_logins = [\" \"]\n")
        assertForbidden(try await get(), "alice@example.com isn't an allowed login")
    }

    func test_taggedDeviceRefused() async throws {
        startCortland()
        tailscale.whois = { _ in FakeTailscale.person("alice@example.com", tags: #"["tag:server"]"#) }
        await start()
        assertForbidden(try await post(), "it's a tagged device")
        tailscale.whois = { _ in FakeTailscale.person("alice@example.com", tags: "[]") }
        let untagged = try await get()
        XCTAssertEqual(untagged.status, 200)
    }

    func test_whoisFailing_hangingAndBadJSON_refused() async throws {
        startCortland()
        await start()
        for (reply, rule) in [(FakeTailscale.Reply.failure(.failed), "whois failed"), (.failure(.notInstalled), "whois failed"),
                              (.failure(.timedOut), "whois didn't answer in time")] {
            tailscale.whois = { _ in reply }
            assertForbidden(try await post(), rule)
        }
        for text in ["", "not json", "[]", "{}", #"{"Node":{}}"#, #"{"UserProfile":{"LoginName":"alice@example.com"}}"#,
                     #"{"Node":{},"UserProfile":{"LoginName":""}}"#, #"{"Node":{},"UserProfile":{"LoginName":7}}"#,
                     #"{"Node":{"Tags":"tag:x"},"UserProfile":{"LoginName":"alice@example.com"}}"#] {
            tailscale.whois = { _ in .success(Data(text.utf8)) }
            assertForbidden(try await post(), "whois gave no login that could be read")
        }
    }

    /// The answer comes before the request: none of it is read.
    func test_refusedBeforeItsRequestIsRead() async throws {
        tailscale.whois = { _ in FakeTailscale.person("bob@example.com") }
        await start()
        assertForbidden(try await send(Data()), "bob@example.com isn't an allowed login")
        // A request larger than any that's read still gets it.
        assertForbidden(try await post(String(repeating: "x", count: 1 << 20)), "bob@example.com isn't an allowed login")
    }

    func test_ownerLookupPendingRefuses() async throws {
        try writeConfig("[remote]\nallowed_logins = []\n")
        startCortland()
        tailscale.status = FakeTailscale.up(owner: nil)
        tailscale.whois = { _ in FakeTailscale.person("Owner@example.com") }
        await start()
        assertForbidden(try await post(), "the owner's login isn't known yet")

        tailscale.status = FakeTailscale.up(owner: "owner@Example.com")
        await eventually("knows the owner") { self.server?.owner == "owner@example.com" }
        let owner = try await get()
        XCTAssertEqual(owner.status, 200)
        tailscale.whois = { _ in FakeTailscale.person("stranger@example.com") }
        assertForbidden(try await get(), "stranger@example.com isn't an allowed login")
    }

    /// In place of Linux's missingLoginRefused and X-Forwarded-For tests: here
    /// any caller can send these.
    func test_forgedTailscaleHeadersChangeNothing() async throws {
        startCortland()
        tailscale.whois = { _ in FakeTailscale.person("bob@example.com") }
        await start()
        let forged = auth.merging(json) { $1 }.merging(["Tailscale-User-Login": "alice@example.com", "X-Forwarded-For": "100.101.102.103"]) { $1 }
        assertForbidden(try await post(#"{"action":"pane_list"}"#, forged), "bob@example.com isn't an allowed login")

        // Nor do they keep out, or rename, a caller who's allowed.
        tailscale.whois = { _ in FakeTailscale.person("alice@example.com") }
        let other = forged.merging(["Tailscale-User-Login": "mallory@example.com", "X-Forwarded-For": "127.0.0.1"]) { $1 }
        let allowed = try await post(#"{"action":"pane_list"}"#, other)
        XCTAssertEqual(allowed.status, 200)
        XCTAssertTrue(log.contains("login=alice@example.com action=pane_list"))
        XCTAssertFalse(log.contains("mallory"))
    }

    func test_unreadableConfigRefuses() async throws {
        try writeConfig("[remote\n")
        await start()
        assertForbidden(try await get(), "config.toml can't be read")
        // Once it could be, the last one read counts.
        try writeConfig("[remote]\nallowed_logins = [\"bob@example.com\"]\n")
        assertForbidden(try await get(), "alice@example.com isn't an allowed login")
        try writeConfig("[remote\n")
        assertForbidden(try await get(), "alice@example.com isn't an allowed login")
    }

    func test_slowWhoisDoesNotHoldUpAnother() async throws {
        let gate = DispatchSemaphore(value: 0)
        // Taken by the first caller's, which waits for the gate, and kept.
        let first = NSLock()
        tailscale.whois = { _ in
            if first.try() { gate.wait() }
            return FakeTailscale.person("alice@example.com")
        }
        await start()
        let slow = try open(raw("GET", "/v1/health", auth))
        await eventually("asks about the first") { self.tailscale.asked.count == 1 }
        let fast = try await get()
        XCTAssertEqual(fast.status, 200)
        XCTAssertTrue(slow.received.isEmpty)
        gate.signal()
        await eventually("answers the first") { slow.isEnded }
        XCTAssertEqual(ApiResponse(slow.received).status, 200)
        slow.hangUp()
    }

    func test_whoisCapEnforced() async throws {
        let gate = DispatchSemaphore(value: 0)
        tailscale.whois = { _ in
            gate.wait()
            return FakeTailscale.person("alice@example.com")
        }
        await start()
        var waiting: [ApiClient] = []
        for _ in 0..<16 { waiting.append(try open(raw("GET", "/v1/health", auth))) }
        await eventually("asks about 16") { self.tailscale.asked.count == 16 }
        XCTAssertEqual(server?.whoisRunning, 16)
        // Closed, with no answer.
        let extra = try await get()
        XCTAssertTrue(extra.isEmpty)
        XCTAssertEqual(tailscale.asked.count, 16)

        for _ in waiting { gate.signal() }
        await eventually("answers them") { waiting.allSatisfy(\.isEnded) }
        XCTAssertEqual(waiting.map { ApiResponse($0.received).status }, Array(repeating: 200, count: 16))
        waiting.forEach { $0.hangUp() }
        gate.signal()
        let next = try await get()
        XCTAssertEqual(next.status, 200)
    }

    // MARK: - Where it listens

    func test_listensOnlyWhenAndWhereTailscaleIs() async throws {
        let (first, second) = (port, freePort())
        options.endpoint = { ("127.0.0.1", $0 == "100.64.0.5" ? first : second) }
        func listening() -> [Bool] {
            [first, second].map { port in
                guard let client = ApiClient(port: port) else { return false }
                client.hangUp()
                return true
            }
        }
        tailscale.status = .failure(.notInstalled)
        let server = ApiServer(options)
        self.server = server
        XCTAssertTrue(server.start())
        await eventually("says so") { self.log.contains("not listening: Tailscale isn't installed") }
        XCTAssertEqual(listening(), [false, false])

        for (reply, why) in [(FakeTailscale.stopped, "Tailscale isn't running"), (.failure(.timedOut), "Tailscale didn't answer"),
                             (.failure(.failed), "Tailscale isn't running")] {
            tailscale.status = reply
            await eventually(why) { self.log.hasSuffix("not listening: \(why)\n") }
            XCTAssertEqual(listening(), [false, false])
            XCTAssertNil(server.address)
        }

        tailscale.status = FakeTailscale.up("100.64.0.5")
        await eventually("listens") { server.address == "100.64.0.5" }
        XCTAssertEqual(listening(), [true, false])
        let answer = try await get()
        XCTAssertEqual(answer.status, 200)

        startCortland()
        let stream = try open(raw("GET", "/v1/events", auth))
        await eventually("streams") { server.activeStreams == 1 }
        tailscale.status = FakeTailscale.up("100.64.0.6")
        await eventually("moves") { server.address == "100.64.0.6" }
        // The old socket closes a moment later.
        await eventually("only there") { listening() == [false, true] }
        await eventually("the old address's stream ends") { stream.isEnded && server.activeStreams == 0 }
        stream.hangUp()

        tailscale.status = FakeTailscale.stopped
        await eventually("stops") { server.address == nil }
        await eventually("nowhere") { listening() == [false, false] }
        // Once each time it changed, not each time it looked.
        XCTAssertEqual(log.components(separatedBy: "listening on 127.0.0.1").count - 1, 2)
    }

    func test_takenPortIsTriedAgain() async throws {
        let (taken, fd) = listenOnLoopback()
        options.endpoint = { _ in ("127.0.0.1", taken) }
        let server = ApiServer(options)
        self.server = server
        XCTAssertTrue(server.start())
        await eventually("says so") { self.log.contains("can't listen on 127.0.0.1:\(taken): the port is taken") }
        XCTAssertNil(server.address)
        close(fd)
        await eventually("listens") { server.address != nil }
        let answer = try await send(raw("GET", "/v1/health", auth), port: taken)
        XCTAssertEqual(answer.status, 200)
    }

    func test_productionListensOnTheTailscaleAddressAnd8443() {
        let real = ServerOptions(home: "/Users/u", environment: ["HOME": "/Users/u"])
        XCTAssertEqual(real.endpoint("100.64.0.5").address, "100.64.0.5")
        XCTAssertEqual(real.endpoint("100.64.0.5").port, 8443)
        XCTAssertEqual(real.lookInterval, 10)
        XCTAssertEqual(real.requestTimeout, 10)
        XCTAssertEqual(real.keepaliveInterval, 20)
        XCTAssertEqual(real.peer(Peer(address: "127.0.0.1", port: 9)), Peer(address: "127.0.0.1", port: 9))
        XCTAssertEqual(real.tokenPath, "/Users/u/Library/Application Support/Cortland/api-token")
        XCTAssertEqual(real.logPath, "/Users/u/Library/Logs/Cortland/api.log")
        XCTAssertEqual(real.configPath, "/Users/u/.config/cortland/config.toml")
        XCTAssertEqual(real.controlSocket, "/Users/u/.config/cortland/cortland.sock")
        XCTAssertEqual(TailscaleCLI().timeout, 5)
        XCTAssertEqual(TailscaleCLI().places.map { ($0 as NSString).deletingLastPathComponent },
                       ["/usr/local/bin", "/opt/homebrew/bin", "/Applications/Tailscale.app/Contents/MacOS"])
        // Whatever the reply says, never loopback, the LAN or every address.
        for address in ["127.0.0.1", "0.0.0.0", "192.168.1.20", "10.0.0.1", "100.128.0.1", "100.63.255.255", "::1", "fd7a:115c:a1e0::5", "", "100.64.0.5 "] {
            XCTAssertFalse(TailscaleStatus.isTailscaleIPv4(address), address)
        }
        for address in ["100.64.0.0", "100.127.255.255"] { XCTAssertTrue(TailscaleStatus.isTailscaleIPv4(address), address) }
        guard case .success(let bad) = FakeTailscale.up("192.168.1.20") else { return XCTFail() }
        XCTAssertNil(TailscaleStatus(json: bad).address)
    }

    func test_parseTailscaleOwnerLoginCases() {
        let status = TailscaleStatus(json: Data("""
            {"Self":{"ID":"n1","UserID":123456789},"User":{"123456789":{"ID":123456789,"LoginName":"Travis@Example.com"}}}
            """.utf8))
        XCTAssertEqual(status, TailscaleStatus(address: nil, owner: "travis@example.com"))
        for text in ["not json", "{}", #"{"Self":{"UserID":1},"User":{}}"#] {
            XCTAssertEqual(TailscaleStatus(json: Data(text.utf8)), TailscaleStatus(), text)
        }
    }

    /// The real runner, on a stand-in `tailscale`: a script that starts another
    /// program, as /usr/local/bin/tailscale is.
    func test_tailscaleCommandIsRunDirectlyAndForLimitedTime() throws {
        func script(_ name: String, _ text: String) throws -> String {
            let path = root + "/" + name
            try "#!/bin/sh\n\(text)\n".write(toFile: path, atomically: true, encoding: .utf8)
            XCTAssertEqual(chmod(path, 0o755), 0)
            return path
        }
        let echo = try script("echo", #"printf '%s|' "$@" "$SSH_AUTH_SOCK$TS_SOCKET""#)
        setenv("TS_SOCKET", "/tmp/other", 1)
        defer { unsetenv("TS_SOCKET") }
        XCTAssertEqual(TailscaleCLI(places: [root + "/none", echo]).run(["whois", "$(id); *"]), .success(Data("whois|$(id); *||".utf8)))
        XCTAssertEqual(TailscaleCLI(places: [root + "/none"]).run([]), .failure(.notInstalled))
        XCTAssertEqual(TailscaleCLI(places: [try script("fails", "echo '{}'; exit 1")]).run([]), .failure(.failed))
        // More than a pipe holds.
        guard case .success(let long) = TailscaleCLI(places: [try script("long", "/usr/bin/head -c 300000 /dev/zero")]).run([]) else { return XCTFail() }
        XCTAssertEqual(long.count, 300_000)

        for (name, text) in [("hangs", "/bin/sleep 30 & echo $! > '\(root)/pid'; wait"),
                             ("closed", "echo $$ > '\(root)/pid'; exec /bin/sleep 30 >&-")] {
            let began = Date()
            XCTAssertEqual(TailscaleCLI(places: [try script(name, text)], timeout: 1).run([]), .failure(.timedOut), name)
            XCTAssertLessThan(Date().timeIntervalSince(began), 10, name)
            let pid = try XCTUnwrap(pid_t(String(contentsOfFile: root + "/pid", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            let deadline = Date() + 5
            while kill(pid, 0) == 0, Date() < deadline { usleep(10_000) }
            XCTAssertEqual(kill(pid, 0), -1, "\(name): what it started is gone too")
        }
    }

    // MARK: - The token

    func test_missingTokenRefused() async throws {
        startCortland()
        await start()
        for value in [nil, "Bearer", "Bearer   ", token, "Basic " + token] {
            var headers = json
            headers["Authorization"] = value
            let refused = try await post(#"{"action":"pane_list"}"#, headers)
            XCTAssertEqual(refused.status, 401, value ?? "none")
            XCTAssertEqual(refused.headers["www-authenticate"], "Bearer")
        }
        for target in ["/v1/health", "/v1/events"] {
            let refused = try await get(target, [:])
            XCTAssertEqual(refused.status, 401)
        }
        // No token file: everything is refused, an empty token included.
        try FileManager.default.removeItem(atPath: options.tokenPath)
        for value in ["Bearer ", "Bearer " + token] {
            let refused = try await post(#"{"action":"pane_list"}"#, json.merging(["Authorization": value]) { $1 })
            XCTAssertEqual(refused.status, 401)
        }
        XCTAssertEqual(cortland?.received.count, 0)
        XCTAssertFalse(log.contains("action="))
    }

    func test_wrongTokenRefused() async throws {
        startCortland()
        await start()
        func status(_ authorization: String) async throws -> Int {
            try await post(#"{"action":"pane_list"}"#, json.merging(["Authorization": authorization]) { $1 }).status
        }
        func assertStatus(_ expected: Int, _ token: String, line: UInt = #line) async throws {
            let actual = try await status("Bearer " + token)
            XCTAssertEqual(actual, expected, line: line)
        }
        for wrong in [String(token.dropLast()) + "e", String(token.dropLast()), token + "0", token.uppercased(), "x"] {
            try await assertStatus(401, wrong)
        }
        XCTAssertEqual(cortland?.received.count, 0)
        let anyCase = try await status("bearer " + token)
        XCTAssertEqual(anyCase, 200)

        // As --rotate-token does it: the new one counts without a restart.
        let fresh = try XCTUnwrap(ApiToken.rotate(options.tokenPath))
        XCTAssertEqual(fresh.count, 64)
        XCTAssertNotEqual(fresh, token)
        try await assertStatus(401, token)
        try await assertStatus(200, fresh)

        // One that others can read isn't trusted, nor is a link to a private one.
        XCTAssertEqual(chmod(options.tokenPath, 0o644), 0)
        try await assertStatus(401, fresh)
        let elsewhere = root + "/elsewhere"
        XCTAssertEqual(rename(options.tokenPath, elsewhere), 0)
        XCTAssertEqual(chmod(elsewhere, 0o600), 0)
        XCTAssertEqual(symlink(elsewhere, options.tokenPath), 0)
        try await assertStatus(401, fresh)
        // Starting again puts a new private file there, and leaves the link's alone.
        let replaced = try XCTUnwrap(ApiToken.ensure(options.tokenPath))
        XCTAssertNotEqual(replaced, fresh)
        XCTAssertEqual(ApiToken.read(elsewhere), fresh)
        try await assertStatus(200, replaced)
        XCTAssertEqual(cortland?.received.count, 3)
        for secret in [token, fresh, replaced] { XCTAssertFalse(log.contains(secret)) }

        XCTAssertTrue(ApiToken.matches("abc", "abc"))
        for given in ["abd", "ab", "abcd", ""] { XCTAssertFalse(ApiToken.matches(given, "abc"), given) }
    }

    /// The rest of Linux's socketPermissionsAndSandboxIsolation is in ApiSandboxLiveTests.
    func test_tokenFileIsPrivate() async throws {
        options.tokenPath = ApiToken.defaultPath(home: root + "/home")
        await start()
        var st = stat()
        XCTAssertEqual(lstat(options.tokenPath, &st), 0)
        XCTAssertEqual(st.st_mode, S_IFREG | 0o600)
        XCTAssertEqual(st.st_uid, getuid())
        XCTAssertEqual(stat((options.tokenPath as NSString).deletingLastPathComponent, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        let made = try XCTUnwrap(ApiToken.read(options.tokenPath))
        XCTAssertNotNil(made.wholeMatch(of: /[0-9a-f]{64}/))
        XCTAssertEqual(ApiToken.ensure(options.tokenPath), made, "paired devices stay paired")
        // One others could read is replaced.
        XCTAssertEqual(chmod(options.tokenPath, 0o640), 0)
        XCTAssertNotEqual(ApiToken.ensure(options.tokenPath), made)
        XCTAssertEqual(stat(options.tokenPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        // No token, no server.
        options.tokenPath = root + "/config.toml/api-token"
        XCTAssertFalse(ApiServer(options).start())
    }

    /// The program itself, in a scratch home.
    func test_printAndRotateTokenCommands() throws {
        let program = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortland-api")
        func run(_ arguments: String...) throws -> (status: Int32, out: String, err: String) {
            let process = Process(), out = Pipe(), err = Pipe()
            process.executableURL = program
            process.arguments = arguments
            process.environment = ["HOME": root, "PATH": "/usr/bin:/bin"]
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let texts = [out, err].map { String(decoding: $0.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
            process.waitUntilExit()
            return (process.terminationStatus, texts[0], texts[1])
        }
        let first = try run("--print-token")
        XCTAssertEqual(first.out.count, 65)
        XCTAssertEqual(ApiToken.read(ApiToken.defaultPath(home: root)), String(first.out.dropLast()))
        XCTAssertEqual(try run("--print-token").out, first.out)
        let rotated = try run("--rotate-token").out
        XCTAssertNotEqual(rotated, first.out)
        XCTAssertEqual(try run("--print-token").out, rotated)
        let help = try run("--help"), wrong = try run("--port", "1")
        XCTAssertEqual([help.status, wrong.status], [0, 2])
        XCTAssertTrue(help.err.hasPrefix("usage: cortland-api [--print-token | --rotate-token]\n  --print-token   print the token"))
        XCTAssertEqual(wrong.err, help.err)
    }

    // MARK: - Requests

    func test_badOriginRefused() async throws {
        await start()
        let none = try await get()
        XCTAssertEqual(none.status, 200)
        for config in ["", "allowed_origins = [\"https://pwa.tailnet.ts.net\"]\n"] {
            try writeConfig("[remote]\nallowed_logins = [\"alice@example.com\"]\n" + config)
            for origin in ["https://evil.example", "https://pwa.tailnet.ts.net.evil.example", "http://pwa.tailnet.ts.net", ""] {
                let refused = try await get("/v1/health", auth.merging(["Origin": origin]) { $1 })
                XCTAssertEqual(refused.status, 403, origin)
                XCTAssertEqual(refused.object["error"] as? String, "Origin not allowed")
                XCTAssertNil(refused.headers["access-control-allow-origin"])
            }
        }
        let twice = try await send(Data("GET /v1/health HTTP/1.1\r\nOrigin: https://evil.example\r\nOrigin: https://pwa.tailnet.ts.net\r\nAuthorization: Bearer \(token)\r\n\r\n".utf8))
        XCTAssertEqual(twice.status, 400)
    }

    func test_nullOriginRefused() async throws {
        try writeConfig("[remote]\nallowed_logins = [\"alice@example.com\"]\nallowed_origins = [\"null\", \"NULL\"]\n")
        await start()
        for origin in ["null", "NULL"] {
            let refused = try await get("/v1/health", auth.merging(["Origin": origin]) { $1 })
            XCTAssertEqual(refused.status, 403)
        }
    }

    func test_contentTypeValidation() async throws {
        startCortland()
        await start()
        let body = #"{"action":"pane_list"}"#
        let accepted = try await post(body, auth.merging(["Content-Type": "Application/JSON; charset=utf-8"]) { $1 })
        XCTAssertEqual(accepted.status, 200)
        for type in ["text/plain", "application/x-www-form-urlencoded", nil] {
            var headers = auth
            headers["Content-Type"] = type
            let refused = try await post(body, headers)
            XCTAssertEqual(refused.status, 415, type ?? "none")
        }
        XCTAssertEqual(cortland?.received.count, 1)
    }

    func test_corsHeadersOnReplies() async throws {
        let origin = "https://pwa.tailnet.ts.net"
        try writeConfig("[remote]\nallowed_logins = [\"alice@example.com\"]\nallowed_origins = [\"\(origin)\"]\n")
        startCortland()
        await start()
        // Browsers send no token with a preflight.
        let preflight = try await send(raw("OPTIONS", "/v1/command", ["Origin": origin]))
        XCTAssertEqual(preflight.status, 204)
        XCTAssertEqual(preflight.headers["access-control-allow-methods"], "GET, POST")
        XCTAssertEqual(preflight.headers["access-control-allow-headers"], "Authorization, Content-Type")
        let bare = try await send(raw("OPTIONS", "/v1/command", [:]))
        XCTAssertEqual(bare.status, 204)
        XCTAssertNil(bare.headers["access-control-allow-origin"])

        let from = ["Origin": origin]
        let got = try await get("/v1/health", auth.merging(from) { $1 })
        let posted = try await post(#"{"action":"pane_list"}"#, auth.merging(json) { $1 }.merging(from) { $1 })
        let refused = try await get("/v1/health", from)
        XCTAssertEqual([got.status, posted.status, refused.status], [200, 200, 401])
        for reply in [preflight, got, posted, refused] {
            XCTAssertEqual(reply.headers["access-control-allow-origin"], origin)
            XCTAssertEqual(reply.headers["vary"], "Origin")
        }
    }

    func test_chunkedBodyRead() async throws {
        startCortland()
        await start()
        let parts = [#"{"action":"pane_send_key","#, #""pane_id":"334","key":"enter"}"#]
        let body = parts.map { String($0.utf8.count, radix: 16) + ";x=y\r\n" + $0 + "\r\n" }.joined() + "0\r\n"
        let headers = auth.merging(json) { $1 }.merging(["Transfer-Encoding": "chunked"]) { $1 }
        for trailer in ["\r\n", "X-Sum: 1\r\n\r\n"] {
            let reply = try await post(body + trailer, headers)
            XCTAssertEqual(reply.status, 200)
            let result = reply.object["result"] as? [String: Any]
            XCTAssertEqual(result?["echo_action"] as? String, "pane_send_key")
            XCTAssertEqual((result?["echo_req"] as? [String: Any])?["pane_id"] as? String, "334")
        }
    }

    func test_oversizedBodyRefused() async throws {
        await start()
        let headers = auth.merging(json) { $1 }, over = HttpParser.maxBodyBytes + 1
        let declared = try await post("", headers.merging(["Content-Length": "\(over)"]) { $1 })
        XCTAssertEqual(declared.status, 413)
        for size in [String(over, radix: 16), "7fffffffffffffff"] {
            let chunk = try await post("1\r\n{\r\n\(size)\r\n", headers.merging(["Transfer-Encoding": "chunked"]) { $1 })
            XCTAssertEqual(chunk.status, 413)
        }
        // The largest one allowed is read, by the parser however it's split.
        startCortland()
        let start = #"{"action":"pane_send_text","text":""#
        let largest = start + String(repeating: "x", count: HttpParser.maxBodyBytes - start.utf8.count - 2) + "\"}"
        let sent = try await post(largest)
        XCTAssertEqual(sent.status, 200)
        XCTAssertFalse(log.contains("xxx"))
    }

    func test_malformedRequestsRefused() throws {
        func parse(_ text: String, by size: Int) throws -> HttpRequest? {
            var parser = HttpParser()
            let bytes = Array(text.utf8)
            for start in stride(from: 0, to: bytes.count, by: size) {
                if let request = try parser.feed(bytes[start..<min(start + size, bytes.count)]) { return request }
            }
            return nil
        }
        for size in [1, 7, 100_000] {
            for (text, status) in [("nonsense\r\n\r\n", 400), ("GET / FTP/1.0\r\n\r\n", 400), ("GET / HTTP/1.1\r\n: x\r\n\r\n", 400),
                                   ("GET / HTTP/1.1\r\nbad\r\n\r\n", 400), ("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", 400),
                                   ("POST / HTTP/1.1\r\nContent-Length: +1\r\n\r\n", 400), ("POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n", 400),
                                   ("POST / HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n", 413),
                                   ("POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n", 400),
                                   ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n-1\r\n", 400),
                                   ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nabc", 400),
                                   ("GET / HTTP/1.1\r\nA: " + String(repeating: "x", count: 70_000), 400)] {
                XCTAssertThrowsError(try parse(text, by: size), String(text.prefix(60))) { XCTAssertEqual(($0 as? HttpFailure)?.status, status) }
            }
            let request = try XCTUnwrap(parse("POST /v1/x?a=b?c HTTP/1.1\r\nX-Two: 1\r\nx-two:2\r\nContent-Length: 3\r\n\r\n\r\n!", by: size))
            XCTAssertEqual(request, HttpRequest(method: "POST", path: "/v1/x", query: "a=b?c",
                                                headers: ["x-two": "1, 2", "content-length": "3"], body: Data("\r\n!".utf8)))
        }
    }

    func test_unfinishedRequestIsClosed() async throws {
        options.requestTimeout = 0.2
        await start()
        let cut = try await send(Data("POST /v1/command HTTP/1.1\r\nContent-Le".utf8))
        XCTAssertTrue(cut.isEmpty)
    }

    func test_unknownRouteReturns404() async throws {
        await start()
        for (method, path) in [("GET", "/v1/does-not-exist"), ("GET", "/v1/command"), ("DELETE", "/v1/health")] {
            let reply = try await send(raw(method, path, auth))
            XCTAssertEqual(reply.status, 404)
            XCTAssertEqual(reply.body, #"{"ok":false,"error":"Not found"}"#)
        }
    }

    // MARK: - Commands

    func test_commandPassthroughAndLog() async throws {
        startCortland()
        await start()
        // On several lines, which the control socket would take for several requests.
        let reply = try await post("{\"action\":\"pane_send_text\",\n\"pane_id\":\"p42\\nx\",\n\"text\":\"a secret/word\",\"n\":50}")
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.headers["connection"], "close")
        XCTAssertEqual(reply.headers["content-type"], "application/json")
        let received = try XCTUnwrap(cortland?.received)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0] as NSDictionary, ["action": "pane_send_text", "pane_id": "p42\nx", "text": "a secret/word", "n": 50])
        XCTAssertEqual(Data(reply.body.utf8) + Data("\n".utf8),
                       FakeCortland.line(["ok": true, "result": ["echo_action": "pane_send_text", "echo_req": received[0]]]))

        let without = try await post()
        XCTAssertEqual(without.status, 200)
        let lines = log.split(separator: "\n").filter { $0.contains("action=") }
        XCTAssertEqual(lines.count, 2)
        XCTAssertNotNil(lines[0].wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z login=alice@example\.com action=pane_send_text pane=p42 x/), "\(lines[0])")
        XCTAssertTrue(lines[1].hasSuffix(" login=alice@example.com action=pane_list pane=-"))
        XCTAssertFalse(log.contains("secret"))
        XCTAssertFalse(log.contains(token))
    }

    func test_badCommandsRefused() async throws {
        startCortland()
        await start()
        for (body, error) in [("not json", "Invalid JSON object"), ("[]", "Invalid JSON object"), ("{}", "Missing action"),
                              (#"{"action":""}"#, "Missing action"), (#"{"action":7}"#, "Missing action")] {
            let refused = try await post(body)
            XCTAssertEqual(refused.status, 400)
            XCTAssertEqual(refused.object["error"] as? String, error)
        }
        XCTAssertEqual(cortland?.received.count, 0)
    }

    func test_eventsAndShowDiffRefusedOnCommand() async throws {
        startCortland()
        await start()
        for action in ["events", "show_diff"] {
            let refused = try await post(#"{"action":"\#(action)"}"#)
            XCTAssertEqual(refused.status, 400)
            XCTAssertEqual(refused.object["error"] as? String, "Action not allowed on /v1/command: \(action)")
        }
        XCTAssertEqual(cortland?.received.count, 0)
    }

    func test_slowWaitDoesNotBlockSecondRequest() async throws {
        startCortland(holdsWaits: true)
        await start()
        let slow = try open(raw("POST", "/v1/command", auth.merging(json) { $1 },
                                #"{"action":"wait_output","pane_id":"1","text":"done","timeout_ms":3600000}"#))
        await eventually("waits") { self.cortland?.received.count == 1 }
        XCTAssertEqual(cortland?.received[0]["timeout_ms"] as? Int, 600_000)
        let fast = try await post()
        XCTAssertEqual((fast.object["result"] as? [String: Any])?["echo_action"] as? String, "pane_list")
        XCTAssertTrue(slow.received.isEmpty)
        cortland?.releaseWaits(["ok": true, "result": ["matched": true]])
        await eventually("answers") { slow.isEnded }
        XCTAssertEqual(ApiResponse(slow.received).status, 200)
        XCTAssertTrue(slow.text.contains(#""matched":true"#))
        slow.hangUp()
    }

    func test_cortlandNotRunningReturns503() async throws {
        await start()
        let off = try await get()
        XCTAssertEqual(off.status, 200)
        XCTAssertEqual(off.object as NSDictionary, ["ok": true, "cortland_running": false])
        for reply in [try await post(), try await get("/v1/events")] {
            XCTAssertEqual(reply.status, 503)
            XCTAssertEqual(reply.body, #"{"ok":false,"error":"Cortland is not running"}"#)
        }
        XCTAssertEqual(server?.activeStreams, 0)
        startCortland()
        let on = try await get()
        XCTAssertEqual(on.object["cortland_running"] as? Bool, true)
    }

    /// The real cortlandd, and then none, as after its last session ends.
    func test_realCortlandd() async throws {
        let daemon = Process()
        daemon.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cortlandd")
        daemon.arguments = ["--socket", root + "/run/d.sock", "--control-socket", root + "/run/c.sock", "--config", options.configPath,
                            "--idle-timeout", "60000"]
        daemon.environment = ["HOME": root, "PATH": "/usr/bin:/bin", "TMPDIR": root]
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer {
            if daemon.isRunning { daemon.terminate() }
            daemon.waitUntilExit()
        }
        options.controlSocket = root + "/run/c.sock"
        await eventually("cortlandd listens", seconds: 15) { DaemonSocket.isControlSocketAlive(self.options.controlSocket) }
        await start()
        let list = try await post()
        XCTAssertEqual(list.status, 200, list.body)
        XCTAssertEqual(list.object["ok"] as? Bool, true, list.body)
        let unknown = try await post(#"{"action":"no_such_action"}"#)
        XCTAssertEqual(unknown.status, 200)
        XCTAssertEqual(unknown.object["ok"] as? Bool, false)
        let stream = try open(raw("GET", "/v1/events", auth))
        await eventually("says hello") { stream.text.contains("data: {") }
        XCTAssertTrue(stream.text.contains("\"hello\""), stream.text)

        daemon.terminate()
        await eventually("the stream ends") { stream.isEnded }
        stream.hangUp()
        await eventually("cortlandd is gone") { !daemon.isRunning }
        let gone = try await post()
        XCTAssertEqual(gone.status, 503)
    }

    // MARK: - Events

    private func stream(_ target: String = "/v1/events", line: UInt = #line) throws -> ApiClient {
        try open(raw("GET", target, auth), line: line)
    }

    func test_twoStreamsBothGetBacklog() async throws {
        startCortland(backlog: [["type": "agent_state", "pane_id": "p1", "state": "working"],
                                ["type": "agent_state", "pane_id": "p2", "state": "ready"]])
        await start()
        let all = try stream(), one = try stream("/v1/events?pane_id=p%32&type=agent_state")
        await eventually("the backlog") { all.text.contains(#""pane_id":"p2""#) && one.text.contains(#""pane_id":"p2""#) }
        XCTAssertTrue(all.text.contains(#""pane_id":"p1""#))
        XCTAssertFalse(one.text.contains(#""pane_id":"p1""#))
        XCTAssertEqual(ApiResponse(all.received).headers["content-type"], "text/event-stream")
        XCTAssertEqual(server?.activeStreams, 2)
        cortland?.broadcast(["type": "agent_state", "pane_id": "p2", "state": "done"])
        await eventually("the event") { all.text.contains(#""state":"done""#) && one.text.contains(#""state":"done""#) }
        for client in [all, one] { client.hangUp() }
        await eventually("both end") { self.server?.activeStreams == 0 }
    }

    func test_queueEventsForwardedUnchanged() async throws {
        startCortland()
        await start()
        let client = try stream("/v1/events?type=queue")
        await eventually("subscribes") { self.cortland?.subscriberCount == 1 }
        XCTAssertEqual(cortland?.received.last as NSDictionary?, ["action": "events", "type": "queue"])
        let event: [String: Any] = ["type": "queue", "root": "/Users/u/src/app", "repo": "app", "at": "2026-12-11T20:00:00Z",
                                    "needs": ["id": "q1a2b", "title": "Parser é", "state": "blocked", "kind": "question"]]
        cortland?.broadcast(["type": "agent_state", "pane_id": "p1", "state": "done"])
        cortland?.broadcast(event)
        let wanted = "data: " + String(decoding: FakeCortland.line(event), as: UTF8.self) + "\n"
        await eventually("the event") { client.text.contains(wanted) }
        XCTAssertFalse(client.text.contains("agent_state"))
        client.hangUp()
        await eventually("it ends") { self.server?.activeStreams == 0 }
    }

    func test_streamKeepalivesArrive() async throws {
        startCortland()
        options.keepaliveInterval = 0.05
        await start()
        let client = try stream()
        await eventually("keepalives") { client.text.components(separatedBy: ": keepalive\n\n").count > 3 }
        client.hangUp()
        await eventually("it ends") { self.server?.activeStreams == 0 }
    }

    func test_streamCapEnforced() async throws {
        startCortland()
        await start()
        var clients: [ApiClient] = []
        for count in 1...16 {
            clients.append(try stream())
            await eventually("stream \(count)") { self.server?.activeStreams == count }
        }
        let extra = try await get("/v1/events")
        XCTAssertEqual(extra.status, 503)
        XCTAssertEqual(extra.object["error"] as? String, "Too many event streams")
        clients.forEach { $0.hangUp() }
        await eventually("all end") { self.server?.activeStreams == 0 }
    }

    // MARK: - config.toml

    func test_configRemoteDefaultsAndRoundTrip() throws {
        let path = root + "/remote.toml"
        XCTAssertEqual(RemoteConfig.load(path), RemoteConfig())
        XCTAssertFalse(RemoteConfig().enabled)
        XCTAssertEqual(RemoteConfig().allowedLogins + RemoteConfig().allowedOrigins, [])
        func load(_ text: String) throws -> RemoteConfig? {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            return RemoteConfig.load(path)
        }
        XCTAssertEqual(try load("[queue]\nenabled = true\n"), RemoteConfig())
        XCTAssertEqual(try load("[remote]\nenabled = false\nallowed_logins = []\nallowed_origins = []\n"), RemoteConfig())
        var set = RemoteConfig()
        (set.enabled, set.allowedLogins, set.allowedOrigins) = (true, ["alice@example.com"], ["https://pwa.tailnet.ts.net"])
        XCTAssertEqual(try load("[remote]\nenabled = true\nallowed_logins = [\"alice@example.com\"]\nallowed_origins = [\"https://pwa.tailnet.ts.net\"]\n"), set)
        XCTAssertEqual(try load("[remote]\nenabled = \"yes\"\nallowed_logins = \"alice\"\n"), RemoteConfig())
        XCTAssertNil(try load("[remote\n"))
    }
}

/// A pane under the real profile. As SandboxLiveTests, skipped where the tests
/// run in a sandbox themselves.
@MainActor final class ApiSandboxLiveTests: XCTestCase {
    func test_paneCannotReadTheTokenOrUseIt() async throws {
        let fixture = try SandboxFixture()
        defer { fixture.remove() }
        let probe = try fixture.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true"])
        try XCTSkipIf(probe.output.contains("sandbox_apply: Operation not permitted"), "already in a sandbox: run this class outside one")

        // Its profile is made before there's a token, as a pane's may be.
        let profile = fixture.sandbox().profile
        var options = ServerOptions(home: fixture.home, environment: ["HOME": fixture.home])
        options.controlSocket = fixture.root + "/none.sock"
        let port = freePort()
        options.endpoint = { _ in ("127.0.0.1", port) }
        // It would let the pane in as the owner.
        let tailscale = FakeTailscale()
        options.tailscale = tailscale.run

        func answer(_ options: ServerOptions) async throws -> String {
            let server = ApiServer(options)
            XCTAssertTrue(server.start())
            defer { server.stop() }
            let deadline = Date() + 10
            while server.address == nil, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
            let path = options.tokenPath, token = try XCTUnwrap(ApiToken.read(path))
            return try await Task.detached {
                for folder in [profile, fixture.sandbox().profile] {
                    for script in ["cat '\(path)'", "ls '\((path as NSString).deletingLastPathComponent)'", "cp '\(path)' ./copy"] {
                        let read = try fixture.run(["/usr/bin/sandbox-exec", "-p", folder, "/bin/sh", "-c", script])
                        XCTAssertNotEqual(read.status, 0, script)
                        XCTAssertTrue(read.output.contains("Operation not permitted"), "\(script): \(read.output)")
                        XCTAssertFalse(read.output.contains(token))
                    }
                }
                // With the right token, as if it had learned it.
                return try fixture.run(["/usr/bin/sandbox-exec", "-p", profile, "/usr/bin/curl", "-sS", "-m", "10", "-w", " %{http_code}",
                                        "-H", "Authorization: Bearer " + token, "http://127.0.0.1:\(port)/v1/health"]).output
            }.value
        }
        let refused = try await answer(options)
        XCTAssertEqual(refused, #"{"ok":false,"error":"Forbidden"} 403"#)
        XCTAssertEqual(tailscale.asked, [])
        let log = try String(contentsOfFile: options.logPath, encoding: .utf8)
        XCTAssertTrue(log.contains("refused 127.0.0.1:"), log)
        XCTAssertTrue(log.contains("it comes from this Mac"), log)

        // It's the pane's address that refused it: the same request from
        // another device's gets through.
        options.peer = { Peer(address: "100.101.102.103", port: $0.port) }
        let allowed = try await answer(options)
        XCTAssertEqual(allowed, #"{"ok":true,"cortland_running":false} 200"#)
    }
}
