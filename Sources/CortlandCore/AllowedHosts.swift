/// The hosts a sandboxed pane may reach, as the person lists them (Linux's
/// src/allowedhosts.h):
///
///     example.com          that name, on port 443
///     example.com:8443     that name, on that port only
///     *.example.com        every name below example.com, at any depth, but not
///                          example.com itself
///
/// Names only, never addresses, and * nowhere else. An entry that isn't one of
/// these is dropped, so it allows nothing; an empty list allows nothing.
public struct AllowedHosts: Sendable {
    public static let defaultPort: UInt16 = 443

    private struct Entry: Sendable {
        /// Lower case; for a wildcard, what follows "*.".
        var name: String
        var port = AllowedHosts.defaultPort
        var isWildcard = false

        func covers(_ host: String) -> Bool {
            isWildcard ? host.utf8.count > name.utf8.count + 1 && host.hasSuffix("." + name) : host == name
        }
    }

    private var entries: [Entry] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }

    /// Each dropped entry adds a line to `errors`, saying why.
    public static func parse(_ list: [String]) -> (hosts: AllowedHosts, errors: [String]) {
        var hosts = AllowedHosts(), errors: [String] = []
        for text in list {
            switch entry(text) {
            case .success(let entry): hosts.entries.append(entry)
            case .failure(let bad): errors.append("\"\(text)\": \(bad.why)")
            }
        }
        return (hosts, errors)
    }

    private struct Bad: Error { let why: String }

    private static func entry(_ text: String) -> Result<Entry, Bad> {
        func bad(_ why: String) -> Result<Entry, Bad> { .failure(Bad(why: why)) }
        // Bytes, as a Swift Character can join several: "\r\n", or a letter and its accent.
        var name = Array(text.utf8)[...]
        var entry = Entry(name: "")
        if let colon = name.firstIndex(of: UInt8(ascii: ":")) {
            if name[colon...].starts(with: "://".utf8) {
                return bad("give the host name alone, without \(String(decoding: name[...colon], as: UTF8.self))//")
            }
            // More than one is an IPv6 address, or nothing at all.
            if name.lastIndex(of: UInt8(ascii: ":")) == colon {
                guard let port = port(name[(colon + 1)...]) else { return bad("the port must be a number from 1 to 65535") }
                entry.port = port
                name = name[..<colon]
            }
        }
        if name.starts(with: "*.".utf8) {
            entry.isWildcard = true
            name = name.dropFirst(2)
        }
        entry.name = String(decoding: name, as: UTF8.self).lowercased()
        if name.contains(UInt8(ascii: "*")) { return bad("* can only be the whole first part, as in *.example.com") }
        if looksLikeAddress(name) { return bad("must be a host name, not an address") }
        guard isHostName(name) else { return bad("isn't a host name (for one with other letters, use its xn-- form)") }
        return .success(entry)
    }

    public func allows(_ host: String, port: UInt16) -> Bool {
        guard Self.isHostName(host.utf8) else { return false }
        let name = host.lowercased()
        return entries.contains { $0.port == port && $0.covers(name) }
    }

    /// Whether everything this list allows, `other` allows too.
    public func allowsNoMoreThan(_ other: AllowedHosts) -> Bool {
        // One entry at a time is enough: no set of narrower entries adds up to a
        // wildcard, which allows names without end.
        entries.allSatisfy { mine in
            other.entries.contains { theirs in
                guard theirs.port == mine.port else { return false }
                if !mine.isWildcard { return theirs.covers(mine.name) }
                return theirs.isWildcard && (mine.name == theirs.name || theirs.covers(mine.name))
            }
        }
    }

    /// `hosts` if they allow no more than `most`, else `most`. Nil allows any.
    public static func atMost(_ hosts: [String]?, _ most: [String]) -> [String] {
        guard let hosts, parse(hosts).hosts.allowsNoMoreThan(parse(most).hosts) else { return most }
        return hosts
    }

    // MARK: - Names

    /// A full host name in ASCII letters, digits, "-" and ".". Not an address in
    /// any form a resolver takes for one (127.1, 0x7f000001): the last label must
    /// begin with a letter.
    public static func isHostName(_ name: some Collection<UInt8>) -> Bool {
        guard name.count <= 253 else { return false }
        let labels = name.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        let hyphen = UInt8(ascii: "-")
        return labels.allSatisfy { label in
            (1...63).contains(label.count) && label.first != hyphen && Array(label).last != hyphen
                && label.allSatisfy { isDigit($0) || isLetter($0) || $0 == hyphen }
        } && labels.last?.first.map(isLetter) == true
    }

    /// Whether it could be an IP address, in one of those forms or as IPv6.
    public static func looksLikeAddress(_ name: some Collection<UInt8>) -> Bool {
        name.contains(UInt8(ascii: ":"))
            || name.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false).last?.first.map(isDigit) == true
    }

    /// A port in plain decimal, 1 to 65535; nil if it isn't one.
    public static func port(_ text: some Collection<UInt8>) -> UInt16? {
        guard (1...5).contains(text.count), text.first != UInt8(ascii: "0"), text.allSatisfy(isDigit) else { return nil }
        return UInt16(String(decoding: text, as: UTF8.self))
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
    }
}
