import Foundation

/// What the cortland-api that launchd runs says about itself, in a file, for
/// Preferences and for the check at Cortland's launch: its API refuses this
/// Mac. Sandboxed panes can't reach the folder, as the token is there too.
public struct RemoteReport: Codable, Equatable, Sendable {
    public enum State: Codable, Equatable, Sendable {
        case starting
        case running(url: String)
        case tailscaleStopped
        case tailscaleMissing
        case failed(why: String)
    }

    /// The launchd agent's label.
    public static let agent = "app.cortland.terminal.api"

    /// Whose report it is: one from a process that's gone counts for nothing.
    public var pid: Int32
    /// Its `DaemonBuild.id`.
    public var build: String
    public var state: State

    public init(pid: Int32, build: String, state: State) {
        self.pid = pid
        self.build = build
        self.state = state
    }

    public static func path(home: String) -> String { home + "/Library/Application Support/Cortland/api-status.json" }

    public static func read(_ path: String) -> RemoteReport? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap { try? JSONDecoder().decode(RemoteReport.self, from: $0) }
    }

    public func write(_ path: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? AtomicFile.replace(url, with: data, permissions: 0o600)
    }
}
