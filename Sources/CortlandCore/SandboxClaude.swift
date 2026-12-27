import Darwin
import Foundation

// Claude Code keeps every project's settings, MCP servers with their env and
// headers among them, in ~/.claude.json. Linux mounts a private copy over it.
// Seatbelt can't put one path in place of another, so a sandboxed pane gets a
// Claude Code folder of its own, which CLAUDE_CONFIG_DIR names: the copy, and
// links to what's in ~/.claude. It's for one start of one pane, and its changes
// to the copy are discarded with it.

extension Sandbox {
    /// Holds each sandboxed pane's Claude Code folder. No pane can read another's.
    static func claudeFolders(home: String) -> String { realPath(home) + claudeFoldersInHome }
    private static let claudeFoldersInHome = "/Library/Application Support/Cortland/sandbox"

    /// In ~/.claude, what a sandbox has privately, as on Linux: what Claude Code
    /// runs later without asking, and whole copies of ~/.claude.json. The login
    /// isn't linked either: Claude Code finds it by `claudeEnvironment`, and
    /// would put a file of its own in place of a link.
    private static let claudePrivate: Set<String> = [
        "shell-snapshots", "session-env", "jobs", "daemon", "backups", ".credentials.json",
    ]

    /// The pane's own folder among `rules`, if it has one.
    public static func claudeFolder(in rules: [Rule]) -> String? {
        rules.first { rule in
            let path = rule.path as NSString
            return rule.mode == .readWrite && path.deletingLastPathComponent.hasSuffix(claudeFoldersInHome)
                && UUID(uuidString: path.lastPathComponent) != nil
        }?.path
    }

    /// What makes Claude Code use the folder among `rules`, but the login in
    /// ~/.claude, which it renews there for every other session too.
    public static func claudeEnvironment(in rules: [Rule]) -> [String: String] {
        guard let folder = claudeFolder(in: rules) else { return [:] }
        let home = (folder as NSString).deletingLastPathComponent.dropLast(claudeFoldersInHome.count)
        return ["CLAUDE_CONFIG_DIR": folder + "/.claude", "CLAUDE_SECURESTORAGE_CONFIG_DIR": home + "/.claude"]
    }

    /// Makes a folder for a pane starting in `directory`, for `Options.claudeFolder`.
    /// `notice` is for the person: why there's no folder, or no settings in it.
    /// - Parameter workspace: nil when the pane has none (the home folder).
    static func makeClaudeFolder(home: String, workspace: String?, directory: String) -> (folder: String?, notice: String?) {
        let files = FileManager.default
        let home = realPath(home), real = home + "/.claude", state = home + "/.claude.json"
        let folder = claudeFolders(home: home) + "/" + UUID().uuidString.lowercased()
        let own = folder + "/.claude"
        removeOldClaudeFolders(home: home)
        do {
            try files.createDirectory(atPath: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if isFolder(real) {
                // Conversations and prompts outlive the pane, also the first ones.
                try files.createDirectory(atPath: real + "/projects", withIntermediateDirectories: true)
                let names = Set(try files.contentsOfDirectory(atPath: real)).union(["history.jsonl"])
                for name in names.subtracting(claudePrivate) where !name.hasPrefix(".claude.json") {
                    try files.createSymbolicLink(atPath: own + "/" + name, withDestinationPath: real + "/" + name)
                }
            }
            guard files.fileExists(atPath: state) else { return (folder, nil) }
            let copy = claudeState(files.contents(atPath: state), workspace: workspace, home: home, directory: directory)
            guard files.createFile(atPath: own + "/.claude.json", contents: copy.data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return (folder, copy.problem.map {
                "Claude Code starts here without your settings from ~/.claude.json, which couldn't be read (\($0))."
            })
        } catch {
            try? files.removeItem(atPath: folder)
            return (nil, "Claude Code can't start here: its private folder couldn't be made (\(error.localizedDescription)).")
        }
    }

    /// Deletes the folder among `rules`, once its pane's program has ended.
    public static func removeClaudeFolder(in rules: [Rule]) {
        if let folder = claudeFolder(in: rules) { try? FileManager.default.removeItem(atPath: folder) }
    }

    /// Those left when the Mac went down: nothing from before it started still runs.
    private static func removeOldClaudeFolders(home: String) {
        var booted = timeval(), size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &booted, &size, nil, 0) == 0, booted.tv_sec > 0 else { return }
        for folder in folders(in: claudeFolders(home: home)) {
            var info = stat()
            if lstat(folder, &info) == 0, info.st_birthtimespec.tv_sec < booted.tv_sec {
                try? FileManager.default.removeItem(atPath: folder)
            }
        }
    }

    /// What a pane sees of ~/.claude.json, `data`. Of `projects`, the workspace's
    /// entries, and for a linked worktree the main checkout's, where Claude Code
    /// files a worktree's settings; of a folder around those, only that it's
    /// trusted. Paths of other checkouts go too. The rest stays, with the
    /// user-level MCP servers. An empty object, and why, when `data` can't be read.
    static func claudeState(_ data: Data?, workspace: String?, home: String, directory: String) -> (data: Data, problem: String?) {
        let empty = Data("{}\n".utf8)
        guard let data else { return (empty, "it can't be opened") }
        guard let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return (empty, "not valid JSON") }
        guard var root = json as? [String: Any] else { return (empty, "not a JSON object") }

        let rootFolder = workspace.map { realPath($0) }
        var own: Set<String> = [rootFolder ?? realPath(home), directory, realPath(directory)]
        if let workspace, let common = gitCommonDir(workspaceRoot: workspace) {
            // A bare repository's are under its own folder.
            own.insert((common as NSString).lastPathComponent == ".git" ? (common as NSString).deletingLastPathComponent : common)
        }
        func isOwn(_ path: String) -> Bool {
            own.contains(path) || rootFolder.map { isWithin(path, $0) } == true
        }
        let trusted = "hasTrustDialogAccepted"
        if let all = root["projects"] {
            var kept: [String: Any] = [:]
            for (path, project) in all as? [String: Any] ?? [:] {
                if isOwn(path) {
                    kept[path] = project
                } else if (project as? [String: Any])?[trusted] as? Bool == true, own.contains(where: { isWithin($0, path) }) {
                    kept[path] = [trusted: true]  // trusting a folder covers what's in it
                }
            }
            root["projects"] = kept
        }
        // Where GitHub repositories are checked out, here and on other machines.
        if let repositories = root["githubRepoPaths"] {
            root["githubRepoPaths"] = (repositories as? [String: Any] ?? [:]).compactMapValues { paths -> [String]? in
                let kept = (paths as? [Any] ?? []).compactMap { $0 as? String }.filter(isOwn)
                return kept.isEmpty ? nil : kept
            }
        }
        root["otherHostRepoPaths"] = nil
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes]) else {
            return (empty, "it can't be copied")
        }
        return (out, nil)
    }
}
