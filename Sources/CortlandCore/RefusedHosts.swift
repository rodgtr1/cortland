import CortlandDaemonProtocol
import Foundation

/// The hosts a sandbox's proxy refused (Linux's src/allowedhosts.h): each one's
/// name, port and how often. Never more of a request than that. Capped, as a
/// program inside picks the names.
public struct RefusedHosts: Equatable, Sendable {
    public static let max = 50

    public struct Host: Equatable, Sendable {
        /// A host name in lower case, or an address.
        public var name: String
        public var port: UInt16
        public var count = 1

        /// As allow_hosts would have it: "example.com", "example.com:8443".
        public var entry: String {
            port == AllowedHosts.defaultPort ? name : name.contains(":") ? "[\(name)]:\(port)" : "\(name):\(port)"
        }
    }

    /// The latest refused first.
    public private(set) var hosts: [Host] = []
    /// Refusals of the hosts that made way for later ones.
    public private(set) var dropped = 0
    public var isEmpty: Bool { hosts.isEmpty }

    public init() {}

    /// False, and nothing kept, when `name` is neither a host name nor an address:
    /// what a program sent in place of one may be anything with a colon in it.
    @discardableResult
    public mutating func add(_ name: String, port: UInt16) -> Bool {
        var host = name.lowercased()
        if !AllowedHosts.isHostName(host.utf8) {
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            guard !host.contains("%"), let address = EgressAddress(host) else { return false }
            host = "\(address)"
        }
        if let at = hosts.firstIndex(where: { $0.name == host && $0.port == port }) {
            var again = hosts.remove(at: at)
            again.count += 1
            hosts.insert(again, at: 0)
            return true
        }
        if hosts.count >= Self.max { dropped += hosts.removeLast().count }
        hosts.insert(Host(name: host, port: port), at: 0)
        return true
    }

    /// `{hosts: [{host, port, count}], dropped}`, for the next cortlandd.
    public var json: [String: JSONValue] {
        ["hosts": .array(hosts.map {
            .object(["host": .string($0.name), "port": .number(Double($0.port)), "count": .number(Double($0.count))])
        }), "dropped": .number(Double(dropped))]
    }

    public init(json: [String: JSONValue]) {
        for value in (json["hosts"]?.arrayValue ?? []).reversed() {  // the latest is added last
            guard let port = (value.objectValue?["port"]?.intValue).flatMap(UInt16.init(exactly:)), port > 0,
                  add(value.objectValue?["host"]?.stringValue ?? "", port: port) else { continue }
            hosts[0].count = Swift.max(1, value.objectValue?["count"]?.intValue ?? 1)
        }
        dropped += Swift.max(0, json["dropped"]?.intValue ?? 0)
    }

    /// One host as `Host.entry` writes it; empty when `entry` isn't one.
    public init(entry: String) {
        let colons = entry.filter { $0 == ":" }.count
        guard let colon = entry.lastIndex(of: ":"), colons == 1 || entry[..<colon].hasSuffix("]") else {
            add(entry, port: AllowedHosts.defaultPort)
            return
        }
        if let port = AllowedHosts.port(entry[entry.index(after: colon)...].utf8) { add(String(entry[..<colon]), port: port) }
    }
}

/// A refused host, with what config.toml would need for a pane to reach it. An
/// agent can't do that: only the person's config.toml counts.
public struct RefusedHost: Equatable, Sendable {
    public enum Remedy: Equatable, Sendable {
        /// The whole allow_hosts line with the host added, in place of the one in
        /// `table` now.
        case line(String, table: String)
        /// No line would help, and why.
        case note(String)
    }
    public var name: String
    public var port: Int
    public var count: Int
    public var remedy: Remedy

    /// `{host, port, count, config_line, config_table}`, or `note` for the last two.
    public var json: [String: JSONValue] {
        var out: [String: JSONValue] = ["host": .string(name), "port": .number(Double(port)), "count": .number(Double(count))]
        switch remedy {
        case .line(let line, let table): (out["config_line"], out["config_table"]) = (.string(line), .string(table))
        case .note(let note): out["note"] = .string(note)
        }
        return out
    }

    public init(name: String, port: Int, count: Int, remedy: Remedy) {
        (self.name, self.port, self.count, self.remedy) = (name, port, count, remedy)
    }

    public init?(json: [String: JSONValue]) {
        guard let name = json["host"]?.stringValue, let port = json["port"]?.intValue else { return nil }
        self.init(name: name, port: port, count: json["count"]?.intValue ?? 1,
                  remedy: json["config_line"]?.stringValue.map { .line($0, table: json["config_table"]?.stringValue ?? "") }
                      ?? .note(json["note"]?.stringValue ?? ""))
    }
}

/// `refused_hosts` and `refused_dropped`, as cortlandd says them of a pane.
public struct Refusals: Equatable, Sendable {
    public var hosts: [RefusedHost] = []
    public var dropped = 0

    public init(hosts: [RefusedHost] = [], dropped: Int = 0) { (self.hosts, self.dropped) = (hosts, dropped) }

    public init(json: [String: JSONValue]) {
        hosts = (json["refused_hosts"]?.arrayValue ?? []).compactMap { $0.objectValue.flatMap(RefusedHost.init(json:)) }
        dropped = json["refused_dropped"]?.intValue ?? 0
    }

    /// Neither key when nothing was refused.
    public var json: [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        if !hosts.isEmpty { out["refused_hosts"] = .array(hosts.map { .object($0.json) }) }
        if dropped > 0 { out["refused_dropped"] = .number(Double(dropped)) }
        return out
    }
}

extension SandboxConfig {
    /// What this config, as it is now, says of the hosts a pane was refused.
    /// `paneHosts` is what the pane started with.
    public func describe(_ refused: RefusedHosts, paneHosts: [String], workspace: String, home: String) -> Refusals {
        guard !refused.isEmpty else { return Refusals() }
        let profile = workspace.isEmpty ? nil : profile(workspaceRoot: workspace, home: home)
        return Refusals(hosts: refused.hosts.map { host in
            RefusedHost(name: host.name, port: Int(host.port), count: host.count,
                        remedy: remedy(for: host, paneHosts: paneHosts, profile: profile))
        }, dropped: refused.dropped)
    }

    private func remedy(for host: RefusedHosts.Host, paneHosts: [String], profile: Profile?) -> RefusedHost.Remedy {
        func allowed(by list: [String]) -> Bool { AllowedHosts.parse(list).hosts.allows(host.name, port: host.port) }
        guard AllowedHosts.isHostName(host.name.utf8) else { return .note("An address can't be allowed, only a host name.") }
        if allowed(by: paneHosts) { return .note("It's on the list, but has no public address, so it can't be reached.") }
        guard let now = hosts(with: profile), !allowed(by: now) else {
            return .note("config.toml allows it now: panes started from here on can reach it.")
        }
        // Where fewer panes get it, when both have a list.
        let own = profile?.allowHosts
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let list = (own ?? allowHosts ?? []) + [host.entry]
        return .line("allow_hosts = [\(list.map(quoted).joined(separator: ", "))]",
                     table: own == nil ? "[sandbox]" : "[[sandbox.profile]] with path = \(quoted(profile?.path ?? ""))")
    }
}

/// What the proxy of a sandbox limited to listed hosts saw during one turn of the
/// agent in it, to tell a turn that a refused host stopped from one that got past it.
public struct NetworkTurn: Sendable {
    private struct Refusal {
        var host: String
        var count = 0
        /// `agentBusy` since the last time.
        var busyAfter = 0
    }
    /// The latest last.
    private var refusals: [Refusal] = []
    private var hasReceived = false

    public init() {}

    /// `host` as `RefusedHosts.Host.entry` writes it.
    public mutating func refused(_ host: String) {
        var refusal = refusals.firstIndex { $0.host == host }.map { refusals.remove(at: $0) } ?? Refusal(host: host)
        refusal.count += 1
        refusal.busyAfter = 0
        refusals.append(refusal)
        if refusals.count > RefusedHosts.max { refusals.removeFirst() }
    }

    /// From a listed host.
    public mutating func received() { hasReceived = true }

    /// A hook's report: a tool about to run, or done.
    public mutating func agentBusy() {
        for i in refusals.indices { refusals[i].busyAfter += 1 }
    }

    /// A turn is over; or, with `received`, it isn't known what it has seen so far.
    public mutating func restart(received: Bool = false) {
        refusals = []
        hasReceived = received
    }

    /// The refused host this turn, over now, was stopped by; empty when none. One
    /// the agent carried on after, using other tools, never counts. Of the rest one
    /// does when no listed host sent anything all turn (the agent never reached its
    /// model, whatever its screen says), or when the screen it ended on names it or
    /// shows a network error.
    public func stoppedBy(screen: String) -> String {
        // One report may be the end of the very tool call that was refused; a second
        // is the agent going on.
        let last = refusals.filter { $0.busyAfter < 2 }
        // An agent that can't reach its model asks again and again; what it only
        // asked for by the way (a version check, metrics) it asked once or twice.
        func most(_ of: [Refusal]) -> String {
            of.reduce(nil as Refusal?) { best, next in best.map { next.count >= $0.count } ?? true ? next : best }?.host ?? ""
        }
        if !hasReceived { return most(last) }
        // Rows run together too: a narrow pane wraps a name.
        let text = (screen + "\n" + screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined()).lowercased()
        func isNamed(_ refusal: Refusal) -> Bool {
            let parts = refusal.host.split(separator: ":", omittingEmptySubsequences: false)
            return text.contains(parts.count == 2 ? String(parts[0]) : refusal.host)
        }
        if refusals.contains(where: isNamed) { return most(last.filter(isNamed)) }
        return Queue.networkErrorLine(screen).isEmpty ? "" : most(last)
    }
}
