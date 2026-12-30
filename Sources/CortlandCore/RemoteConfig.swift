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

    enum CodingKeys: String, CodingKey {
        case enabled
        case allowedLogins = "allowed_logins"
        case allowedOrigins = "allowed_origins"
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.configValue(Bool.self, forKey: .enabled) ?? enabled
        allowedLogins = c.configValue([String].self, forKey: .allowedLogins) ?? allowedLogins
        allowedOrigins = c.configValue([String].self, forKey: .allowedOrigins) ?? allowedOrigins
    }

    /// A key that's missing or of the wrong type is its default, as on Linux.
    public init(table: TOMLTable) {
        guard let remote = table["remote"]?.table else { return }
        if let enabled = remote["enabled"]?.bool { self.enabled = enabled }
        if let logins = remote["allowed_logins"]?.array { allowedLogins = logins.compactMap(\.string) }
        if let origins = remote["allowed_origins"]?.array { allowedOrigins = origins.compactMap(\.string) }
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
