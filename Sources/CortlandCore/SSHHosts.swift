import Darwin
import Foundation

/// The hosts in ~/.ssh/config that can be connected to by name
/// (cortland-linux src/sshhosts.cpp).
public enum SSHHosts {
    public struct Host: Equatable, Sendable {
        public var alias: String
        /// `HostName` and `User`, "" when not set.
        public var hostName = ""
        public var user = ""
    }

    /// Whether `alias` can go into a command as it is: letters, digits, `.`,
    /// `-` and `_`, not starting with `-`, which ssh would read as an option.
    public static func isPlausibleHost(_ alias: String) -> Bool { isSafe(alias) }

    static func isSafe(_ text: String, alsoAllowing extra: String = "") -> Bool {
        guard let first = text.utf8.first, first != UInt8(ascii: "-") else { return false }
        return text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"):
                return true
            default:
                return ".-_".utf8.contains(byte) || extra.utf8.contains(byte)
            }
        }
    }

    /// The hosts in one config's text, in order, without wildcard or negated
    /// patterns. `readInclude` gets each `Include` argument and returns the
    /// texts it names.
    static func parse(_ text: String, depth: Int = 0, readInclude: (String) -> [String] = { _ in [] }) -> [Host] {
        var hosts: [Host] = []
        // The hosts that the current `Host` line names.
        var block: [Int] = []
        for line in text.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#") else { continue }
            var words = line.split { $0.isWhitespace || $0 == "=" }.map(String.init)
            guard !words.isEmpty else { continue }
            switch words.removeFirst().lowercased() {
            case "host":
                block = []
                for pattern in words where !pattern.contains("*") && !pattern.contains("?") && !pattern.hasPrefix("!") {
                    block.append(hosts.count)
                    hosts.append(Host(alias: pattern))
                }
            case "match":
                block = []
            case "hostname":
                for i in block where hosts[i].hostName.isEmpty { hosts[i].hostName = words.first ?? "" }
            case "user":
                for i in block where hosts[i].user.isEmpty { hosts[i].user = words.first ?? "" }
            case "include" where depth < 8:
                for text in words.flatMap(readInclude) {
                    hosts += parse(text, depth: depth + 1, readInclude: readInclude)
                }
            default:
                break
            }
        }
        return hosts
    }

    /// ~/.ssh/config and what it includes. The first definition of an alias
    /// wins, as in ssh.
    public static func load(home: String = NSHomeDirectory()) -> [Host] {
        let folder = home + "/.ssh/"
        func read(_ path: String) -> String {
            (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        let hosts = parse(read(folder + "config")) { pattern in
            let path = pattern.hasPrefix("~/") ? home + pattern.dropFirst() : pattern.hasPrefix("/") ? pattern : folder + pattern
            return files(matching: path).map(read)
        }
        var seen: Set<String> = []
        return hosts.filter { seen.insert($0.alias).inserted }
    }

    private static func files(matching pattern: String) -> [String] {
        var found = glob_t()
        defer { globfree(&found) }
        guard glob(pattern, 0, nil, &found) == 0 else { return [] }
        return (0..<Int(found.gl_pathc)).compactMap { found.gl_pathv[$0].map { String(cString: $0) } }
    }
}
