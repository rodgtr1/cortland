import CortlandCore
import Foundation

/// Which agent CLI produced a session log.
public enum SessionAgent: String, Codable, Sendable {
    case claude
    case codex
    case agy
    case pi
}

/// Finds the agents' own session logs, and reads what every line of them has.
/// The app adds what Session Recall parses out of them.
public enum SessionLogScanner {
    /// One discovered log file paired with the agent that wrote it, so callers
    /// can decide *whether* to parse it (e.g. the incremental cache compares
    /// mtimes) before dispatching to the right parser.
    public struct DiscoveredLog: Sendable, Equatable {
        public let url: URL
        public let agent: SessionAgent

        public init(url: URL, agent: SessionAgent) {
            self.url = url
            self.agent = agent
        }
    }

    /// Enumerate every Claude + Codex log file under the two roots without
    /// parsing them. Split out from `scan` so the cache can stat each file and
    /// re-parse only the ones whose mtime changed. Order is Claude-then-Codex,
    /// matching the pre-split `scan`, then every agy conversation under
    /// `agyRoot` (`~/.gemini/antigravity-cli`) when one is given,
    /// the same for the folders of sandboxed panes, `agySandboxes`, then every Pi
    /// session under `piSessionsRoot` (`~/.pi/agent/sessions`) when one is given.
    public static func discoverLogs(
        claudeProjectsRoot: URL,
        codexSessionsRoot: URL,
        agyRoot: URL? = nil,
        agySandboxes: [URL] = [],
        piSessionsRoot: URL? = nil,
        fileManager: FileManager = .default
    ) -> [DiscoveredLog] {
        var logs: [DiscoveredLog] = []
        logs += discoverClaudeLogs(claudeProjectsRoot, fileManager: fileManager)
            .map { DiscoveredLog(url: $0, agent: .claude) }
        logs += discoverCodexLogs(codexSessionsRoot, fileManager: fileManager)
            .map { DiscoveredLog(url: $0, agent: .codex) }
        if let agyRoot {
            // It has links to sandboxed panes' while none runs: those are read where they are.
            logs += discoverAgyLogs(agyRoot, fileManager: fileManager)
                .filter { SandboxAgy.workspace(of: Sandbox.realPath($0.path)) == nil }
                .map { DiscoveredLog(url: $0, agent: .agy) }
        }
        for root in agySandboxes {
            logs += discoverAgyLogs(root, fileManager: fileManager)
                .filter { SandboxAgy.isPlainFile($0.path) }
                .map { DiscoveredLog(url: $0, agent: .agy) }
        }
        if let piSessionsRoot {
            // Same layout as Claude's: one folder per working directory, one
            // jsonl per session.
            logs += discoverClaudeLogs(piSessionsRoot, fileManager: fileManager)
                .map { DiscoveredLog(url: $0, agent: .pi) }
        }
        return logs
    }

    // MARK: - Directory walking

    private static func discoverClaudeLogs(_ root: URL, fileManager: FileManager) -> [URL] {
        guard let projectDirs = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        var urls: [URL] = []
        for project in projectDirs {
            guard (try? project.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let files = try? fileManager.contentsOfDirectory(
                      at: project, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                  ) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                urls.append(file)
            }
        }
        return urls
    }

    /// The transcript sits under a hidden directory, so it is named outright
    /// rather than listed.
    private static func discoverAgyLogs(_ root: URL, fileManager: FileManager) -> [URL] {
        guard let ids = try? fileManager.contentsOfDirectory(
            atPath: root.appendingPathComponent("brain").path
        ) else { return [] }
        return ids.sorted().filter { !$0.hasPrefix(".") }.compactMap { id in
            let url = AgySessionLog.transcriptURL(root: root, conversationID: id)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { return nil }
            return url
        }
    }

    private static func discoverCodexLogs(_ root: URL, fileManager: FileManager) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }

        var urls: [URL] = []
        for case let file as URL in enumerator {
            let name = file.lastPathComponent
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { continue }
            urls.append(file)
        }
        return urls
    }

    // MARK: - Lines

    public static func date(of record: [String: Any]) -> Date? {
        parseTimestamp(record["timestamp"] ?? record["created_at"])
    }

    /// Parse an ISO8601 timestamp (accepting a trailing `Z` and optional
    /// fractional seconds) into a `Date`.
    public static func parseTimestamp(_ value: Any?) -> Date? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: trimmed) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }

    /// One jsonl line's bytes into a top-level object, or nil when the line is
    /// blank or malformed. Whitespace-only lines are skipped without a parse
    /// attempt, matching the old string-trimming read. Shared with
    /// `SessionBodyText`, which streams the same files for deep search.
    public static func jsonObject(from line: Data) -> [String: Any]? {
        let trimmed = trimmingASCIIWhitespace(line)
        guard !trimmed.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: trimmed) as? [String: Any]
    }

    /// Strip leading/trailing spaces, tabs, and carriage returns from a line's
    /// bytes (a CRLF file leaves a `\r` behind after the newline split).
    public static func trimmingASCIIWhitespace(_ data: Data) -> Data {
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D || $0 == 0x0A }
        guard let first = data.firstIndex(where: { !isSpace($0) }),
              let last = data.lastIndex(where: { !isSpace($0) })
        else { return Data() }
        return data.subdata(in: first..<(last + 1))
    }
}
