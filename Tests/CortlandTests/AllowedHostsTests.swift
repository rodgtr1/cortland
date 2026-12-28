import CortlandCore
import XCTest

final class AllowedHostsTests: XCTestCase {
    func testTakesNamesAndLeadingWildcards() {
        let (hosts, errors) = AllowedHosts.parse(
            ["Example.com", "api.example.org:8443", "*.cdn.example.net", "*.example.dev:80", "xn--bcher-kva.example"])
        XCTAssertEqual(errors, [])
        for (host, port) in [
            ("example.com", 443), ("EXAMPLE.COM", 443), ("xn--bcher-kva.example", 443), ("api.example.org", 8443),
            ("a.cdn.example.net", 443), ("a.b.cdn.example.net", 443), ("a.example.dev", 80),
        ] { XCTAssertTrue(hosts.allows(host, port: UInt16(port)), "\(host):\(port)") }
        for (host, port) in [
            ("example.com", 80), ("www.example.com", 443), ("example.com.evil.test", 443), ("example.com.", 443),
            ("api.example.org", 443), ("cdn.example.net", 443), (".cdn.example.net", 443), ("evilcdn.example.net", 443),
            ("a.example.dev", 443), ("", 443),
        ] { XCTAssertFalse(hosts.allows(host, port: UInt16(port)), "\(host):\(port)") }
        XCTAssertFalse(AllowedHosts().allows("example.com", port: 443))
        XCTAssertFalse(AllowedHosts().allows("", port: 443))
    }

    func testABadEntryAllowsNothing() {
        let bad = [
            "", " ", "*", "*.", "**.example.com", "*example.com", "a*.example.com", "a.*.example.com", "example.*", "*.*.com",
            ".example.com", "example.com.", "example..com", "-a.example.com", "a-.example.com", " example.com", "example.com ",
            "example.com,example.org", "exam ple.com", "ex_ample.com", "https://example.com", "https://example.com:443",
            "example.com/path", "user@example.com", "example.com:", "example.com:0", "example.com:65536", "example.com:0443",
            "example.com:+443", "example.com:*", "example.com:443:80", "example.com:https", "*:443", "93.184.215.14",
            "93.184.215.14:443", "*.184.215.14", "127.1", "2130706433", "0x7f000001", "a.0x7f", "[::1]", "[::1]:443", "::1",
            "b\u{fc}cher.example", "example.com:\u{664}\u{664}\u{663}", "example\u{3002}com", "e\u{301}xample.com",
            // The Kelvin sign, whose lower case is a plain k.
            "\u{212a}.example.com",
            String(repeating: "a", count: 64) + ".com", String(repeating: "a.", count: 130) + "com",
            "example.com\nexample.org", "example.com\r\n", "\0",
        ]
        for entry in bad {
            let (hosts, errors) = AllowedHosts.parse([entry])
            XCTAssertTrue(hosts.isEmpty, entry)
            XCTAssertEqual(errors.count, 1, entry)
        }
        // Nor does one change what the entries around it allow.
        let mixed = AllowedHosts.parse(["example.org"] + bad + ["*.example.net"]).hosts
        XCTAssertTrue(mixed.allows("example.org", port: 443))
        XCTAssertTrue(mixed.allows("a.example.net", port: 443))
        XCTAssertFalse(mixed.allows("example.com", port: 443))
        let good = AllowedHosts.parse(["example.org", "*.example.net"]).hosts
        XCTAssertTrue(mixed.allowsNoMoreThan(good) && good.allowsNoMoreThan(mixed))
    }

    func testComparesLists() {
        func within(_ a: [String], _ b: [String]) -> Bool {
            AllowedHosts.parse(a).hosts.allowsNoMoreThan(AllowedHosts.parse(b).hosts)
        }
        XCTAssertTrue(within([], []))
        XCTAssertTrue(within([], ["example.com"]))
        XCTAssertFalse(within(["example.com"], []))
        XCTAssertTrue(within(["example.com"], ["example.org", "EXAMPLE.com:443"]))
        XCTAssertFalse(within(["example.com", "example.org"], ["example.com"]))
        // Ports.
        XCTAssertFalse(within(["example.com:8443"], ["example.com"]))
        XCTAssertFalse(within(["example.com"], ["example.com:8443"]))
        XCTAssertTrue(within(["a.example.com:8443"], ["*.example.com", "*.example.com:8443"]))
        XCTAssertFalse(within(["*.example.com:8443"], ["*.example.com"]))
        // Wildcards.
        XCTAssertTrue(within(["a.example.com", "a.b.example.com"], ["*.example.com"]))
        XCTAssertFalse(within(["example.com"], ["*.example.com"]))
        XCTAssertFalse(within(["badexample.com"], ["*.example.com"]))
        XCTAssertTrue(within(["*.example.com"], ["*.example.com"]))
        XCTAssertTrue(within(["*.a.example.com"], ["*.example.com"]))
        XCTAssertFalse(within(["*.example.com"], ["*.a.example.com"]))
        XCTAssertFalse(within(["*.example.com"], ["example.com", "a.example.com", "*.a.example.com", "*.b.example.com"]))
        XCTAssertFalse(within(["*.badexample.com"], ["*.example.com"]))
        // A dropped entry allows nothing, on either side.
        XCTAssertTrue(within(["*"], []))
        XCTAssertFalse(within(["example.com"], ["*"]))
    }
}
