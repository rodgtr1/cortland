import CortlandDaemonProtocol
import Foundation

/// A machine whose cortlandd a window can attach to: a `[[remote.hosts]]`
/// entry in config.toml, with Linux's keys, or one resolved from its name.
public struct RemoteHost: Codable, Equatable, Sendable {
    /// What it's called in the app.
    public var name: String
    /// "ssh", or "command" to run `command` instead.
    public var transport: String
    /// The SSH host: an alias from ~/.ssh/config, `host` or `user@host`.
    public var host: String
    /// cortlandd on the host; "" to look for it (`RemoteProbe`).
    public var remoteBin: String
    /// The program and arguments that speak `cortlandd --bridge`'s framing.
    public var command: [String]
    /// Updates the cortlandd that Cortland installed there without asking.
    public var alwaysUpdate: Bool

    enum CodingKeys: String, CodingKey {
        case name, transport, host, command
        case remoteBin = "remote_bin"
        case alwaysUpdate = "always_update"
    }

    public init(name: String, transport: String = "ssh", host: String = "", remoteBin: String = "",
                command: [String] = [], alwaysUpdate: Bool = false) {
        (self.name, self.transport, self.host) = (name, transport, host)
        (self.remoteBin, self.command, self.alwaysUpdate) = (remoteBin, command, alwaysUpdate)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String {
            (c.configValue(String.self, forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        host = text(.host)
        name = text(.name)
        if name.isEmpty { name = host }
        transport = text(.transport).lowercased()
        if transport.isEmpty { transport = "ssh" }
        remoteBin = text(.remoteBin)
        command = (c.configValue([String].self, forKey: .command) ?? []).filter { !$0.isEmpty }
        alwaysUpdate = c.configValue(Bool.self, forKey: .alwaysUpdate) ?? false
    }

    /// One item of `[[remote.hosts]]`: no `host` for one that isn't a table, or
    /// names nothing to connect to.
    struct Item: Decodable {
        let host: RemoteHost?

        init(from decoder: Decoder) throws {
            let host = try? RemoteHost(from: decoder)
            self.host = (host?.transport == "command" ? host?.command.isEmpty : host?.host.isEmpty) == false ? host : nil
        }
    }

    /// The host `target` names: a configured one (by its name or host), then an
    /// alias in ~/.ssh/config, then `target` itself as `host` or `user@host`.
    public static func resolve(_ target: String, configured: [RemoteHost], home: String = NSHomeDirectory()) -> RemoteHost {
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if let host = configured.first(where: { $0.name == target || (!$0.host.isEmpty && $0.host == target) }) { return host }
        if let alias = SSHHosts.load(home: home).first(where: { $0.alias == target && SSHHosts.isPlausibleHost($0.alias) }) {
            return RemoteHost(name: alias.alias, host: alias.alias)
        }
        return RemoteHost(name: target, host: target)
    }

    // MARK: - Commands

    public static let ssh = "/usr/bin/ssh"

    /// Whether `target` can go to ssh, as `host` or `user@host`.
    public static func isValidRemoteHost(_ target: String) -> Bool {
        let parts = target.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 1: return SSHHosts.isPlausibleHost(parts[0])
        case 2: return SSHHosts.isPlausibleHost(parts[0]) && SSHHosts.isPlausibleHost(parts[1])
        default: return false
        }
    }

    /// Whether `path` can go into the host's shell as it is.
    public static func isValidRemoteBin(_ path: String) -> Bool {
        SSHHosts.isSafe(path, alsoAllowing: "/")
    }

    /// The child for `RemoteTransport`. ssh is given the host after `--`, and
    /// no shell on this Mac sees it.
    public func transportCommand() throws -> [String] {
        if transport == "command" {
            guard !command.isEmpty else { throw RemoteTransportError("The remote transport command is empty") }
            return command
        }
        try checkSSH()
        let bin = remoteBin.isEmpty ? "cortlandd" : remoteBin
        return [Self.ssh, "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                "-o", "ConnectTimeout=10", "--", host, bin + " --bridge" + (runsManaged ? " --remote-managed" : "")]
    }

    /// Whether config.toml says which cortlandd to run, so no other is looked for.
    public var namesRemoteBin: Bool { !remoteBin.isEmpty && remoteBin != "cortlandd" }

    /// Whether it's the cortlandd that Cortland installed there.
    var runsManaged: Bool { remoteBin.contains(".local/share/cortland/remote/") }

    /// Throws unless ssh can be given this host and its `remoteBin`.
    func checkSSH() throws {
        guard transport == "ssh" else { throw RemoteTransportError("Unsupported remote transport: \(transport)") }
        guard Self.isValidRemoteHost(host) else { throw RemoteTransportError("Invalid remote host name: \(host)") }
        guard remoteBin.isEmpty || Self.isValidRemoteBin(remoteBin) else {
            throw RemoteTransportError("Invalid remote_bin path: \(remoteBin)")
        }
    }
}
