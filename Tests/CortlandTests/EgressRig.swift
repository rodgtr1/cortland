import CortlandCore
import XCTest
@testable import cortlandd

/// A proxy whose resolver and connector are the test's, with servers on this
/// machine standing in for hosts on the internet (Linux's tests/egressrig.h).
/// Everything runs on the test's thread, while it waits.
final class EgressRig {
    /// What each name resolves to.
    var names: [String: [EgressAddress]] = [:]
    /// Address to a port here; others refuse connections.
    var servers: [String: UInt16] = [:]
    /// In order.
    private(set) var lookedUp: [String] = [], connected: [String] = []
    var lookupMs = 0
    var limits = EgressProxy.Limits()
    var isGranted: (pid_t) -> Bool = { _ in true }
    private(set) var proxy: EgressProxy!
    private(set) var access: Sandbox.ProxyAccess!
    let echo = EchoServer()

    /// `isGranted` is macOS's own answer when `asksMacOS`.
    func start(_ hosts: [String], port: UInt16 = 0, name: String = Sandbox.ProxyAccess.newName(), asksMacOS: Bool = false) throws {
        proxy = EgressProxy(
            hosts: AllowedHosts.parse(hosts).hosts, name: name, limits: limits,
            resolver: { [unowned self] host, loop, done in
                lookedUp.append(host)
                let found = names[host] ?? []
                return Pending(loop, loop.after(lookupMs) { done(found) })
            },
            connector: { [unowned self] address, port in
                connected.append("\(address) \(port)")
                // Port 1 here: nothing listens, so the connection is refused.
                return EgressAddress("127.0.0.1")!.connect(port: servers["\(address)"] ?? 1)
            },
            isGranted: { [unowned self] pid in asksMacOS ? Sandbox.ProxyAccess.isGranted(name, to: pid) : isGranted(pid) })
        access = try proxy.start(port: port)
    }

    private final class Pending {
        private let loop: EgressLoop, timer: UInt
        init(_ loop: EgressLoop, _ timer: UInt) { (self.loop, self.timer) = (loop, timer) }
        deinit { loop.cancel(timer) }
    }

    /// A listed name that reaches `echo`.
    func serve(_ host: String, at address: String = "93.184.215.14") {
        names[host, default: []].append(EgressAddress(address)!)
        servers[address] = echo.port
    }

    func client(_ request: String = "") throws -> EgressClient { try EgressClient(port: access.port, request: Array(request.utf8)) }
    func connect(_ target: String) throws -> EgressClient { try client(Self.request(target)) }
    static func request(_ target: String) -> String { "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n" }

    /// Runs the proxy until `condition`, or for `seconds`.
    @discardableResult
    func wait(_ seconds: TimeInterval = 10, _ clients: [EgressClient] = [], until condition: () -> Bool = { false }) -> Bool {
        let end = Date() + seconds
        while Date() < end {
            clients.forEach { $0.exchange() }
            if condition() { return true }
            proxy.loop.step(waitingUpTo: 5)
        }
        return false
    }

    /// The status it ended with, 0 if it didn't end.
    func ending(_ client: EgressClient) -> Int { wait(10, [client]) { client.ended } ? client.status : 0 }
    func status(_ client: EgressClient) -> Int {
        wait(10, [client]) { client.status != 0 }
        return client.status
    }
}

/// A program's connection to the proxy.
final class EgressClient {
    private let fd: Int32
    private var unsent: [UInt8]
    var got: [UInt8] = []
    private(set) var ended = false

    init(port: UInt16, request: [UInt8] = []) throws {
        unsent = request
        fd = try EgressAddress("127.0.0.1")!.connect(port: port).get()
    }
    deinit { close(fd) }

    func send(_ bytes: [UInt8]) { unsent += bytes }
    func finishSending() {
        exchange()
        XCTAssertTrue(unsent.isEmpty)
        shutdown(fd, SHUT_WR)
    }

    /// Sends and receives what it can without waiting.
    func exchange() {
        while !unsent.isEmpty {
            let n = Darwin.send(fd, unsent, min(unsent.count, 65536), 0)
            if n <= 0 { break }
            unsent.removeFirst(n)
        }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !ended {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n < 0, errno == EAGAIN || errno == ENOTCONN { break }
            if n <= 0 { ended = true } else { got += buffer[..<n] }
        }
    }

    var text: String { String(decoding: got, as: UTF8.self) }
    var status: Int { text.hasPrefix("HTTP/1.1 ") ? Int(text.dropFirst(9).prefix(3)) ?? 0 : 0 }
}

/// Sends back what each client sends, then ends its side when the client has.
final class EchoServer: Sendable {
    private let fd: Int32
    let port: UInt16

    init() {
        (fd, port) = Self.listen(backlog: 64)
        Thread.detachNewThread { [fd] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread {
                    var buffer = [UInt8](repeating: 0, count: 16384)
                    var on: Int32 = 1
                    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                    while true {
                        let n = recv(client, &buffer, buffer.count, 0)
                        if n <= 0 || send(client, buffer, n, 0) != n { break }
                    }
                    close(client)
                }
            }
        }
    }
    deinit { close(fd) }

    /// A socket listening on 127.0.0.1, and its port.
    static func listen(backlog: Int32) -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(bind(fd, $0, size), 0)
                XCTAssertEqual(Darwin.listen(fd, backlog), 0)
                XCTAssertEqual(getsockname(fd, $0, &size), 0)
            }
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }
}
