import CortlandCore
import XCTest
@testable import cortlandd

/// Linux's egress* tests, and what's the Mac's own: whose the client is. The
/// proxy with real sandboxes in front of it is in SandboxLiveTests.
final class EgressProxyTests: XCTestCase {
    /// At least one from every range the proxy must refuse, and its ends.
    private static let refused = [
        "0.0.0.0", "0.1.2.3", "10.0.0.0", "10.255.255.255", "100.64.0.0", "100.127.255.255", "127.0.0.1", "127.255.255.255",
        "169.254.0.0", "169.254.169.254", "172.16.0.0", "172.31.255.255", "192.0.0.1", "192.0.2.1", "192.88.99.1",
        "192.168.0.0", "192.168.255.255", "198.18.0.1", "198.19.255.255", "198.51.100.1", "203.0.113.1", "224.0.0.1",
        "239.255.255.255", "240.0.0.1", "255.255.255.255", "::", "::1", "fc00::1", "fdff:ffff::1", "fe80::1", "febf::1",
        "fec0::1", "ff02::1",
        // IPv4 in IPv6: mapped (public ones too), compatible, NAT64, 6to4, Teredo.
        "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:93.184.215.14", "::127.0.0.1", "::93.184.215.14", "64:ff9b::7f00:1",
        "64:ff9b::5db8:d70e", "64:ff9b:1::7f00:1", "2002:7f00:1::1", "2001:0:7f00:1::1", "2001:db8::1", "3fff::1", "100::1",
    ]

    func testOnlyPublicAddresses() throws {
        for text in ["1.1.1.1", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0", "126.255.255.255", "128.0.0.0",
                     "169.253.255.255", "169.255.0.0", "172.15.255.255", "172.32.0.0", "192.167.255.255", "192.169.0.0",
                     "198.17.255.255", "198.20.0.0", "223.255.255.255", "2606:4700:4700::1111", "2a00:1450::1", "2001:200::1"] {
            XCTAssertTrue(try XCTUnwrap(EgressAddress(text)).isPublic, text)
        }
        for text in Self.refused { XCTAssertFalse(try XCTUnwrap(EgressAddress(text)).isPublic, text) }
    }

    func testReachesAListedHost() throws {
        let rig = EgressRig()
        try rig.start(["example.com", "*.example.org:8443"])
        rig.serve("example.com")
        rig.serve("a.example.org", at: "2606:4700:4700::1111")

        let client = try rig.connect("Example.com:443")
        let connected = Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)
        XCTAssertTrue(rig.wait(10, [client]) { client.got == connected }, client.text)
        // Any bytes at all, unchanged, and more than fits in the buffers.
        let data = (0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 * 7 + $0 / 251) }
        client.got = []
        client.send(data)
        XCTAssertTrue(rig.wait(20, [client]) { client.got.count >= data.count })
        XCTAssertTrue(client.got == data)
        XCTAssertEqual(rig.connected, ["93.184.215.14 443"])

        // What's sent along with the request arrives too, and so does an answer to
        // a client that has finished sending. HTTP/1.0 is fine.
        let early = try rig.client("CONNECT a.example.org:8443 HTTP/1.0\r\n\r\nhello")
        rig.wait(0.2)
        early.finishSending()
        XCTAssertTrue(rig.wait(10, [early]) { early.ended })
        XCTAssertEqual(early.got, connected + Array("hello".utf8))
        XCTAssertEqual(rig.connected.last, "2606:4700:4700::1111 8443")
        XCTAssertTrue(rig.wait { rig.proxy.connectionCount == 1 })
    }

    /// Refused before the lookup: a lookup alone tells the name's server something.
    func testRefusesWhatIsNotListed() throws {
        let rig = EgressRig()
        try rig.start(["example.com", "*.example.org", "93.184.215.14", "*"])
        rig.serve("example.com")
        rig.serve("evil.test")
        for target in ["evil.test:443", "www.example.com:443", "example.com:80", "example.org:443",
                       "secret-data.evil.test:443", "localhost:443",
                       // Addresses, however they're written.
                       "93.184.215.14:443", "127.0.0.1:443", "127.1:443", "2130706433:443", "0x7f000001:443",
                       "0x7f.1:443", "[::1]:443", "[2606:4700:4700::1111]:443", "::1:443"] {
            let client = try rig.connect(target)
            XCTAssertEqual(rig.ending(client), 403, "\(target): \(client.text)")
        }
        XCTAssertEqual(rig.lookedUp, [])
        XCTAssertEqual(rig.connected, [])
    }

    func testRefusesNamesOfAddressesThatAreNotPublic() throws {
        let rig = EgressRig()
        try rig.start(["*.example.com"])
        for (index, address) in Self.refused.enumerated() {
            rig.serve("h\(index).example.com", at: address)
            let client = try rig.connect("h\(index).example.com:443")
            XCTAssertEqual(rig.status(client), 403, "\(address): \(client.text)")
            XCTAssertEqual(rig.lookedUp.count, index + 1)
        }
        XCTAssertEqual(rig.connected, [])
    }

    /// The private ones are never tried, wherever they come and even when no
    /// public one answers. One lookup, whose addresses are the ones used: a name
    /// that would resolve to something else next time gains nothing.
    func testUsesOnlyThePublicAddressesOfAName() throws {
        let rig = EgressRig()
        try rig.start(["mixed.example.com", "down.example.com"])
        for address in ["10.0.0.5", "::ffff:127.0.0.1", "93.184.215.14", "127.0.0.1"] { rig.serve("mixed.example.com", at: address) }
        XCTAssertEqual(rig.status(try rig.connect("mixed.example.com:443")), 200)
        XCTAssertEqual(rig.connected, ["93.184.215.14 443"])
        XCTAssertEqual(rig.lookedUp, ["mixed.example.com"])

        rig.serve("down.example.com", at: "192.168.1.1")
        rig.names["down.example.com"]?.append(EgressAddress("93.184.215.99")!)  // refuses connections
        rig.serve("down.example.com", at: "::1")
        XCTAssertEqual(rig.ending(try rig.connect("down.example.com:443")), 502)
        XCTAssertEqual(rig.connected, ["93.184.215.14 443", "93.184.215.99 443"])
    }

    func testTriesAFewAddressesAtMost() throws {
        let rig = EgressRig()
        try rig.start(["many.example.com"])
        rig.names["many.example.com"] = (1...20).map { EgressAddress("93.184.215.\($0)")! }
        XCTAssertEqual(rig.ending(try rig.connect("many.example.com:443")), 502)
        XCTAssertEqual(rig.connected, (1...8).map { "93.184.215.\($0) 443" })
    }

    func testTellsAHostThatIsDownFromARefusal() throws {
        let rig = EgressRig()
        rig.limits.connectMs = 200
        try rig.start(["*.example.com"])
        rig.names["down.example.com"] = [EgressAddress("93.184.215.99")!]
        let down = try rig.connect("down.example.com:443")
        XCTAssertEqual(rig.ending(down), 502)
        XCTAssertTrue(down.text.contains("Connection refused"), down.text)

        let unknown = try rig.connect("unknown.example.com:443")
        XCTAssertEqual(rig.ending(unknown), 502)
        XCTAssertTrue(unknown.text.contains("couldn't be found"), unknown.text)

        // The next address is tried when the first one is down.
        rig.names["second.example.com"] = [EgressAddress("93.184.215.99")!]
        rig.serve("second.example.com")
        XCTAssertEqual(rig.status(try rig.connect("second.example.com:443")), 200)

        // One that never answers: a full queue, which drops new connections.
        let (full, port) = EchoServer.listen(backlog: 1)
        defer { close(full) }
        let filling = (0..<8).compactMap { _ in try? EgressAddress("127.0.0.1")!.connect(port: port).get() }
        defer { filling.forEach { close($0) } }
        rig.names["silent.example.com"] = [EgressAddress("93.184.215.98")!]
        rig.servers["93.184.215.98"] = port
        let silent = try rig.connect("silent.example.com:443")
        XCTAssertEqual(rig.ending(silent), 504, silent.text)
    }

    func testTakesOnlyWellFormedRequests() throws {
        let rig = EgressRig()
        try rig.start(["example.com"])
        rig.serve("example.com")
        let requests: [(String, Int)] = [
            ("\r\n\r\n", 400),
            ("CONNECT\r\n\r\n", 400),
            ("CONNECT example.com:443\r\n\r\n", 400),
            ("CONNECT  example.com:443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com:443  HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com:443 HTTP/1.1 \r\n\r\n", 400),
            (" CONNECT example.com:443 HTTP/1.1\r\n\r\n", 400),
            ("\r\nCONNECT example.com:443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT\texample.com:443\tHTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com:443 HTTP/2.0\r\n\r\n", 400),
            ("CONNECT example.com:443 http/1.1\r\n\r\n", 400),
            ("CONNECT example.com:443 HTTP/1.1\nHost: example.com\r\n\r\n", 400),
            ("CONNECT example.com:443 HTTP/1.1\rHost: example.com\r\n\r\n", 400),
            ("CONNECT example.com\0.evil.test:443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com HTTP/1.1\r\n\r\n", 400),
            ("CONNECT :443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com: HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com:0 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com:0443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com:65979 HTTP/1.1\r\n\r\n", 400),  // 443 + 65536
            ("CONNECT example.com:https HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com.:443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT user@example.com:443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com/:443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT https://example.com:443 HTTP/1.1\r\n\r\n", 403),  // "https://example.com" has a colon, as IPv6 has
            ("CONNECT ex%61mple.com:443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT ex\u{e4}mple.com:443 HTTP/1.1\r\n\r\n", 400),
            ("CONNECT example.com:443 HTTP/1.1\r\nno colon\r\n\r\n", 400),
            ("CONNECT example.com:443 HTTP/1.1\r\nHost : example.com\r\n\r\n", 400),
            ("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n folded\r\n\r\n", 400),
            ("CONNECT example.com:443 HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello", 400),
            ("CONNECT example.com:443 HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 400),
            ("GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n", 405),
            ("connect example.com:443 HTTP/1.1\r\n\r\n", 405),
            // Past the limit, ended or not.
            ("CONNECT example.com:443 HTTP/1.1\r\nX: " + String(repeating: "x", count: 9000) + "\r\n\r\n", 431),
            (String(repeating: "x", count: 20000), 431),
        ]
        for (request, status) in requests {
            let client = try rig.client(request)
            XCTAssertEqual(rig.ending(client), status, "\(request.prefix(80).debugDescription) -> \(client.text)")
        }
        // One that stops halfway.
        let half = try rig.client("CONNECT example.com:443 HT")
        rig.wait(0.2)
        half.finishSending()
        XCTAssertEqual(rig.ending(half), 400)
        XCTAssertEqual(rig.lookedUp, [])
        XCTAssertEqual(rig.connected, [])

        // In pieces is fine.
        let slow = try rig.client()
        for byte in EgressRig.request("example.com:443").utf8 {
            slow.send([byte])
            slow.exchange()
            rig.proxy.loop.step(waitingUpTo: 5)
        }
        XCTAssertEqual(rig.status(slow), 200)
    }

    func testLimitsTimeAndNumber() throws {
        let rig = EgressRig()
        rig.limits.requestMs = 300
        rig.limits.openMs = 300
        rig.limits.halfClosedMs = 300
        rig.limits.maxConnections = 2
        rig.lookupMs = 600
        try rig.start(["example.com"])
        rig.serve("example.com")

        // A trickle doesn't put the end off.
        let trickle = try rig.client()
        var next = Date()
        XCTAssertTrue(rig.wait(10, [trickle]) {
            if trickle.status == 0, Date() > next {
                trickle.send([UInt8(ascii: "x")])
                next = Date() + 0.05
            }
            return trickle.ended
        })
        XCTAssertEqual(trickle.status, 408)

        // A slow lookup, whose late answer changes nothing.
        XCTAssertEqual(rig.ending(try rig.connect("example.com:443")), 504)
        rig.wait(0.5)
        XCTAssertEqual(rig.connected, [])
        XCTAssertTrue(rig.wait { rig.proxy.connectionCount == 0 })

        // An open connection may stay quiet; a third is told there are too many.
        rig.lookupMs = 0
        var open: [EgressClient] = [try rig.connect("example.com:443"), try rig.connect("example.com:443")]
        XCTAssertEqual(open.map(rig.status), [200, 200])
        rig.wait(0.5, open)
        XCTAssertFalse(open.contains(where: \.ended))
        XCTAssertEqual(rig.ending(try rig.connect("example.com:443")), 503)
        open.removeFirst()
        XCTAssertTrue(rig.wait { rig.proxy.connectionCount == 1 })
        open.append(try rig.connect("example.com:443"))
        XCTAssertEqual(rig.status(open[1]), 200)
        open = []
        XCTAssertTrue(rig.wait { rig.proxy.connectionCount == 0 })

        // A server that never ends its side doesn't keep a finished client's
        // connection for ever.
        let (mute, port) = EchoServer.listen(backlog: 8)  // connects without accepting
        defer { close(mute) }
        rig.servers["93.184.215.14"] = port
        let leaver = try rig.connect("example.com:443")
        XCTAssertEqual(rig.status(leaver), 200)
        leaver.finishSending()
        XCTAssertTrue(rig.wait(10, [leaver]) { leaver.ended })
        XCTAssertTrue(rig.wait { rig.proxy.connectionCount == 0 })
    }

    // MARK: - Whose it is

    func testAnswersOnlyProgramsWithItsName() throws {
        let rig = EgressRig()
        var asked: [pid_t] = []
        rig.isGranted = { asked.append($0); return false }
        try rig.start(["example.com"])
        rig.serve("example.com")
        // Whatever it asks for, listed or not, and before it asks at all.
        for request in [EgressRig.request("example.com:443"), EgressRig.request("evil.test:443"), ""] {
            let client = try rig.client(request)
            XCTAssertEqual(rig.ending(client), 403)
            XCTAssertTrue(client.text.contains("another pane's"), client.text)
        }
        XCTAssertEqual(asked, Array(repeating: getpid(), count: 3))
        XCTAssertEqual(rig.lookedUp, [])
        XCTAssertEqual(rig.connected, [])
    }

    func testFindsWhoeverHoldsTheConnection() throws {
        let (listening, port) = EchoServer.listen(backlog: 8)
        var accepted: [Int32] = []  // kept open, or nc would end
        defer { (accepted + [listening]).forEach { close($0) } }
        func from() -> UInt16 {
            var address = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            var fd: Int32 = -1
            repeat {  // starting a process can interrupt it
                fd = withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listening, $0, &size) }
                }
            } while fd < 0 && errno == EINTR
            XCTAssertGreaterThanOrEqual(fd, 0, String(cString: strerror(errno)))
            accepted.append(fd)
            return UInt16(bigEndian: address.sin_port)
        }
        let mine = try EgressAddress("127.0.0.1")!.connect(port: port).get()
        let myPort = from()
        XCTAssertEqual(ProcessQueries.clients(ofLoopbackPort: port, from: myPort), [getpid()])
        XCTAssertEqual(ProcessQueries.clients(ofLoopbackPort: port &+ 1, from: myPort), [])
        close(mine)
        XCTAssertEqual(ProcessQueries.clients(ofLoopbackPort: port, from: myPort), [])

        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        other.arguments = ["127.0.0.1", "\(port)"]
        other.standardInput = Pipe()
        try other.run()
        defer { other.terminate(); other.waitUntilExit() }
        XCTAssertEqual(ProcessQueries.clients(ofLoopbackPort: port, from: from()), [other.processIdentifier])
    }

    // MARK: - As cortlandd would use it

    /// With its own resolver and connector. `localhost` needs no internet, only
    /// macOS's resolver.
    func testTheRealResolver() throws {
        let proxy = EgressProxy(hosts: AllowedHosts.parse(["localhost", "nothing.invalid"]).hosts)
        let access = try proxy.start()
        for (target, status, why) in [("localhost:443", 403, "no public address"), ("nothing.invalid:443", 502, "couldn't be found")] {
            let client = try EgressClient(port: access.port, request: Array(EgressRig.request(target).utf8))
            let end = Date() + 15
            while !client.ended, Date() < end {
                proxy.loop.step(waitingUpTo: 5)
                client.exchange()
            }
            XCTAssertEqual(client.status, status, client.text)
            XCTAssertTrue(client.text.contains(why), client.text)
        }
    }

    /// cortlandd's loop has only the descriptor to go by.
    func testItsDescriptorSaysWhenToStep() throws {
        let rig = EgressRig()
        rig.limits.requestMs = 200
        try rig.start(["example.com"])
        func isReady(_ milliseconds: Int32) -> Bool {
            let queue = kqueue()
            defer { close(queue) }
            var event = kevent(ident: UInt(rig.proxy.loop.descriptor), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
            var timeout = timespec(tv_sec: 0, tv_nsec: Int(milliseconds) * 1_000_000)
            var ready = kevent()
            return kevent(queue, &event, 1, &ready, 1, &timeout) == 1
        }
        XCTAssertFalse(isReady(50))
        let client = try rig.client()
        XCTAssertTrue(isReady(900))
        rig.proxy.loop.step()
        XCTAssertFalse(isReady(20))
        XCTAssertTrue(isReady(900), "the time limit")
        rig.proxy.loop.step()
        client.exchange()
        XCTAssertEqual(client.status, 408)
    }

    func testStopsAndStartsAtTheSamePort() throws {
        let rig = EgressRig()
        try rig.start(["example.com"])
        rig.serve("example.com")
        let access = try XCTUnwrap(rig.access)
        let open = try rig.connect("example.com:443")
        XCTAssertEqual(rig.status(open), 200)
        XCTAssertThrowsError(try EgressProxy(hosts: AllowedHosts()).start(port: access.port), "it's taken")

        rig.proxy.stop()
        XCTAssertEqual(rig.proxy.connectionCount, 0)
        XCTAssertTrue(rig.wait(5, [open]) { open.ended })
        // As a cortlandd that takes over would, for a pane whose profile stays.
        try rig.start(["example.com"], port: access.port, name: access.name)
        XCTAssertEqual(rig.access, access)
        let pending = try rig.connect("example.com:443")
        XCTAssertEqual(rig.status(pending), 200)
        // One that's let go of ends its connections as well.
        var last: EgressProxy? = EgressProxy(hosts: AllowedHosts())
        let client = try EgressClient(port: try XCTUnwrap(last).start().port)
        last?.loop.step(waitingUpTo: 100)
        XCTAssertEqual(last?.connectionCount, 1)
        last = nil
        XCTAssertTrue(rig.wait(5, [client]) { client.ended })
    }
}
