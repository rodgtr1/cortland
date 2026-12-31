import Darwin
import Foundation
import TOMLKit

/// `[remote]`: the HTTP API that cortland-api serves on the Mac's Tailscale address.
public struct RemoteConfig: Codable, Equatable, Sendable {
    public var enabled = false
    /// The Tailscale logins let in. Empty: only this Mac's owner.
    public var allowedLogins: [String] = []
    /// The web pages let in. Empty: none, only callers that send no `Origin`.
    public var allowedOrigins: [String] = []
    /// `[[remote.hosts]]`: the machines a window can be opened on. The remote
    /// API doesn't use them.
    public var hosts: [RemoteHost] = []

    enum CodingKeys: String, CodingKey {
        case enabled
        case allowedLogins = "allowed_logins"
        case allowedOrigins = "allowed_origins"
        case hosts
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.configValue(Bool.self, forKey: .enabled) ?? enabled
        allowedLogins = c.configValue([String].self, forKey: .allowedLogins) ?? allowedLogins
        allowedOrigins = c.configValue([String].self, forKey: .allowedOrigins) ?? allowedOrigins
        hosts = (c.configSection([RemoteHost.Item].self, forKey: .hosts, expected: "an array of tables") ?? []).compactMap(\.host)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(allowedLogins, forKey: .allowedLogins)
        try c.encode(allowedOrigins, forKey: .allowedOrigins)
        // `hosts = []` in a file would make a later `[[remote.hosts]]` an error.
        if !hosts.isEmpty { try c.encode(hosts, forKey: .hosts) }
    }

    /// A key that's missing or of the wrong type is its default, as on Linux.
    public init(table: TOMLTable) {
        guard let remote = table["remote"]?.table else { return }
        if let enabled = remote["enabled"]?.bool { self.enabled = enabled }
        if let logins = remote["allowed_logins"]?.array { allowedLogins = logins.compactMap(\.string) }
        if let origins = remote["allowed_origins"]?.array { allowedOrigins = origins.compactMap(\.string) }
        for table in (remote["hosts"]?.array).map({ $0.compactMap(\.table) }) ?? [] {
            if let host = (try? TOMLDecoder().decode(RemoteHost.Item.self, from: table))?.host { hosts.append(host) }
        }
    }

    /// The defaults without a file; nil for one that can't be read or parsed,
    /// since it may name logins other than the owner's.
    public static func load(_ path: String) -> RemoteConfig? {
        var st = stat()
        if stat(path, &st) != 0, errno == ENOENT { return RemoteConfig() }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let table = try? TOMLTable(string: text) else { return nil }
        return RemoteConfig(table: table)
    }
}
