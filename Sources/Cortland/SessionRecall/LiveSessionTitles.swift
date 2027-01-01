import CortlandCore
import Foundation

/// Titles for the live agent sessions panes report (`report_telemetry` and
/// `reset_telemetry` carry `log_path` and `agent`), shown in the Agents panel.
/// Only ever the agent's own title, from the Session Recall scanner.
///
/// `nonisolated` so the IO half runs on a background queue despite the
/// module's `@MainActor` default isolation.
nonisolated enum LiveSessionTitles {
    /// The longest title a live session shows.
    static let maxTitleChars = 60

    /// The agent an IPC `agent` field names. Names the Mac doesn't know are
    /// nil, so the fields are ignored rather than an error.
    static func agent(named name: String?) -> SessionAgent? {
        switch name {
        case "claude": return .claude
        case "codex": return .codex
        case "agy": return .agy
        case "pi": return .pi
        default: return nil
        }
    }

    /// Where `agent` writes its session logs under `home`.
    static func sessionRoot(for agent: SessionAgent, home: URL) -> URL {
        switch agent {
        case .claude: return home.appendingPathComponent(".claude/projects")
        case .codex: return home.appendingPathComponent(".codex/sessions")
        case .agy: return home.appendingPathComponent(".gemini/antigravity-cli")
        case .pi: return home.appendingPathComponent(".pi/agent/sessions")
        }
    }

    /// Whether `path` is a `.jsonl` log under `agent`'s session directory in
    /// `home`. See `canonicalAgentLog`.
    static func isAgentLog(_ path: String, agent: SessionAgent, home: URL) -> Bool {
        canonicalAgentLog(path, agent: agent, home: home) != nil
    }

    /// `path` with every symlink resolved, when it is a `.jsonl` log under
    /// `agent`'s session directory in `home`, or a sandboxed pane's for agy; nil otherwise. Guards a path a
    /// pane reports before Cortland reads it, and gives the spelling the
    /// Session Recall scan and cache use. The log may not be written yet at
    /// SessionStart; its directory must exist. A dangling symlink is refused,
    /// since its target could be created anywhere later.
    static func canonicalAgentLog(_ path: String, agent: SessionAgent, home: URL) -> String? {
        guard path.hasPrefix("/"), path.hasSuffix(".jsonl"), path.utf8.count <= 4096,
              !path.utf8.contains(0) else { return nil }
        let file = URL(fileURLWithPath: path)
        guard let dir = realPath(file.deletingLastPathComponent().path),
              case let roots = ([sessionRoot(for: agent, home: home).path] + (agent == .agy ? SandboxAgy.folders(home: home.path) : []))
                  .compactMap(realPath), !roots.isEmpty else { return nil }
        var info = stat()
        let resolved = lstat(path, &info) == 0
            ? realPath(path)
            : dir + "/" + file.lastPathComponent
        guard let resolved, roots.contains(where: { resolved.hasPrefix($0 + "/") }) else { return nil }
        return resolved
    }

    /// `realpath(3)`: every symlink resolved, or nil when the path is missing.
    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The agent's own title for the session logged at `logPath`, cut to
    /// `maxTitleChars`, or nil when it has none yet. Reads the log; run it off
    /// the main thread.
    static func title(logPath: String, agent: SessionAgent) -> String? {
        let log = SessionLogScanner.DiscoveredLog(url: URL(fileURLWithPath: logPath), agent: agent)
        let own = String((SessionLogScanner.parse(log)?.aiTitle ?? "").prefix(maxTitleChars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return own.isEmpty ? nil : own
    }
}

/// Reads live sessions' titles in the background, one log at a time. A session
/// with no title yet may be asked again (Claude can write its title after the
/// first turn); a title once found is kept. State lives on the main thread;
/// only `resolver` runs on the queue.
final class LiveSessionTitleQueue {
    typealias Resolver = @Sendable (_ logPath: String, _ agent: SessionAgent) -> String?

    /// Called on the main thread when a session gets its title.
    var onTitled: ((_ logPath: String, _ title: String) -> Void)?

    private let resolver: Resolver
    private let queue = DispatchQueue(label: "app.cortland.session-titles", qos: .utility)
    private var inFlight: Set<String> = []
    private var titles: [String: String] = [:]

    init(resolver: @escaping Resolver = { LiveSessionTitles.title(logPath: $0, agent: $1) }) {
        self.resolver = resolver
    }

    /// The title found for `logPath`, or nil.
    func title(for logPath: String) -> String? {
        titles[logPath]
    }

    /// Asks for the title of the session logged at `logPath`; `onTitled`
    /// reports it later. A no-op for a log already titled or being read.
    func request(_ logPath: String, agent: SessionAgent) {
        guard titles[logPath] == nil, !inFlight.contains(logPath) else { return }
        inFlight.insert(logPath)
        let resolver = self.resolver
        queue.async { [weak self] in
            let title = resolver(logPath, agent)
            DispatchQueue.main.async {
                self?.finish(logPath, title: title)
            }
        }
    }

    private func finish(_ logPath: String, title: String?) {
        inFlight.remove(logPath)
        guard let title else { return }
        titles[logPath] = title
        onTitled?(logPath, title)
    }
}
