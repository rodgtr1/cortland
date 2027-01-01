import Darwin
import Foundation

// Claude Code keeps every project's settings, MCP servers with their env and
// headers among them, in ~/.claude.json. Linux mounts a private copy over it.
// Seatbelt can't put one path in place of another, so a sandboxed pane gets a
// Claude Code folder of its own, which CLAUDE_CONFIG_DIR names: the copy, and
// links to what's in ~/.claude. Pi gets one too (PI_CODING_AGENT_DIR). Of each
// one's conversations, there are links to the workspace's (`SandboxSessions`).
// The folder is for one start of one pane. Conversations in it are put in the real
// place; the rest, with the changes to the copy, is discarded with it.

extension Sandbox {
    /// Holds each sandboxed pane's Claude Code folder. No pane can read another's.
    static func claudeFolders(home: String) -> String { realPath(home) + claudeFoldersInHome }
    private static let claudeFoldersInHome = "/Library/Application Support/Cortland/sandbox"

    /// Not linked: Claude Code finds its login by `claudeEnvironment`, and would
    /// put a file of its own in place of a link.
    static let claudeLogin = ".credentials.json"

    /// Linked even before they're there, so a login or an answer made in a sandbox
    /// is kept: Pi writes these through a link. Where Pi hasn't been used yet, the
    /// pane's are put in place as conversations are (`SandboxSessions.publish`).
    static let piFiles = ["auth.json", "mcp-auth.json", "trust.json", "models-store.json"]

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
        // Without one in home, which can't be made in a sandbox, a login goes in the
        // pane's, and is put in place when the pane ends (`SandboxSessions.publish`).
        guard isFolder(home + "/.claude") else { return ["CLAUDE_CONFIG_DIR": folder + "/.claude"] }
        return ["CLAUDE_CONFIG_DIR": folder + "/.claude", "CLAUDE_SECURESTORAGE_CONFIG_DIR": home + "/.claude"]
    }

    /// The sandbox for a pane starting in `directory`, with a folder of its own.
    static func forPane(_ options: Options, workspace: String?, directory: String, paneID: String = "", usesAgy: Bool) -> (sandbox: Sandbox, notice: String?) {
        // First, so what other panes began is among the folders this one gets.
        removeOldClaudeFolders(home: options.home)
        let sessions = sessionWorkspace(for: options)
        SandboxSessions.makeFolders(sessions)
        // Codex's and agy's own, before their first use: what's begun in the pane is
        // published there. A pane can't make them, nor ~/.gemini, which the older
        // Gemini CLI uses too.
        for folder in ["/.codex", SandboxAgy.real] { SandboxSessions.makeFolder(sessions.home + folder) }
        var sandbox = Sandbox(options)
        var notices = [makeAgentFolder(home: options.home, workspace: workspace, directory: directory, sessions: sessions, in: &sandbox)]
        notices += sandbox.openStores(.init(home: sessions.home, root: sessions.root), paneID: paneID, usesAgy: usesAgy)
        let all = notices.compactMap { $0 }
        return (sandbox, all.isEmpty ? nil : all.joined(separator: "\n  "))
    }

    /// The person has opened an agent's real folder, so a pane's agent uses that.
    public func usesRealCodex(home: String) -> Bool { mode(of: Self.realPath(home + "/.codex")) == .readWrite }
    public func usesRealAgy(home: String) -> Bool { mode(of: Self.realPath(home + SandboxAgy.real)) == .readWrite }

    /// Opens the workspace's folders for Codex and agy. Not the one for an agent
    /// whose real folder the person has opened (`extra_rw`): it uses that.
    private mutating func openStores(_ w: SandboxFolders.Workspace, paneID: String, usesAgy: Bool) -> [String?] {
        var notices: [String?] = []
        if !usesRealCodex(home: w.home) {
            let settings = Self.codexSettings(w.home)
            let codex = SandboxCodex.prepare(w, settings: settings)
            if let folder = codex.folder { openStore(folder, readOnly: settings + ["config.toml"], denied: SandboxCodex.privateState) }
            notices.append(codex.notice)
        }
        if !usesRealAgy(home: w.home) {
            let scripts = Self.agyScripts(w.home), agy = SandboxAgy.prepare(w, paneID: paneID, scripts: scripts, isUsed: usesAgy)
            if let folder = agy.gemini {
                let own = String(SandboxAgy.real.dropFirst("/.gemini/".count)) + "/"
                let links = Self.contents(of: folder).keys.filter { SandboxSessions.isLink(folder + "/" + $0) }
                openStore(folder, readOnly: links + (SandboxAgy.settings + scripts).map { own + $0 }, denied: SandboxAgy.privateState.map { own + $0 })
            }
            notices.append(agy.notice)
        }
        return notices
    }

    /// The workspace's own folder for an agent among `rules`: `<base>/<workspace>/<rest>`.
    private static func store(in rules: [Rule], _ rest: String) -> String? {
        rules.first { rule in
            guard rule.mode == .readWrite, let base = rule.path.range(of: SandboxFolders.inHome + "/") else { return false }
            let parts = rule.path[base.upperBound...].split(separator: "/")
            return parts.count > 1 && parts.dropFirst().joined(separator: "/").range(of: "^\(rest)$", options: .regularExpression) != nil
        }?.path
    }

    /// What makes Codex use the workspace's folder, if it's among `rules`.
    public static func codexEnvironment(in rules: [Rule]) -> [String: String] {
        store(in: rules, SandboxCodex.part).map { ["CODEX_HOME": $0] } ?? [:]
    }

    /// What Cortland's `agy` passes on as --gemini_dir (ShellIntegration.swift).
    public static let agyFolderVariable = "CORTLAND_AGY_DIR"
    public static func agyEnvironment(in rules: [Rule]) -> [String: String] {
        store(in: rules, #"agy/\d+/\.gemini"#).map { [agyFolderVariable: $0] } ?? [:]
    }

    /// `rules` for a check rather than a pane: without the workspace's agy
    /// conversations, whose links outside depend on which sandboxes have them.
    static func withoutAgy(_ rules: [Rule]) -> [Rule] {
        guard let folder = store(in: rules, #"agy/\d+/\.gemini"#) else { return rules }
        return rules.filter { !isWithin($0.path, folder) }
    }

    /// <base>/<workspace>, whichever agent's folder is among `rules`.
    private static func workspaceFolder(in rules: [Rule]) -> String? {
        if let codex = store(in: rules, SandboxCodex.part) { return (codex as NSString).deletingLastPathComponent }
        return store(in: rules, #"agy/\d+/\.gemini"#).map { String($0.components(separatedBy: "/agy/").dropLast().joined(separator: "/agy/")) }
    }

    /// The program of pane `paneID` has ended: puts its conversations in place, and
    /// deletes the pane's own folder.
    /// - Returns: false while something still runs in the workspace's sandboxes, or is
    ///   just ending: agy's conversations are shown outside once nothing does.
    public static func ended(_ rules: [Rule], paneID: String) -> Bool {
        removeClaudeFolder(in: rules)
        guard let folder = workspaceFolder(in: rules) else { return true }
        SandboxCodex.publish(folder, closing: true)
        return showAgy(rules, paneID: paneID)
    }

    /// The last part of `ended`, to try again a moment later.
    public static func showAgy(_ rules: [Rule], paneID: String) -> Bool {
        workspaceFolder(in: rules).map { SandboxAgy.ended($0, paneID: paneID) } ?? true
    }

    /// What makes Pi use the folder among `rules`, if it has one there.
    public static func piEnvironment(in rules: [Rule]) -> [String: String] {
        guard let folder = claudeFolder(in: rules), isFolder(folder + "/.pi/agent") else { return [:] }
        return ["PI_CODING_AGENT_DIR": folder + "/.pi/agent"]
    }

    /// Makes a folder for a pane starting in `directory`, and opens it in `sandbox`,
    /// whose rules say what it links to.
    /// - Parameter workspace: nil when the pane has none (the home folder).
    /// - Returns: for the person: why there's no folder, or no settings in it.
    private static func makeAgentFolder(home: String, workspace: String?, directory: String, sessions: SandboxSessions.Workspace,
                                in sandbox: inout Sandbox) -> String? {
        let files = FileManager.default
        let home = realPath(home), state = home + "/.claude.json"
        let folder = claudeFolders(home: home) + "/" + UUID().uuidString.lowercased()
        let own = folder + "/.claude"
        do {
            try files.createDirectory(atPath: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(sessions).write(to: URL(fileURLWithPath: workspaceFile(folder)))
            for agent in SandboxSessions.Agent.allCases {
                try linkAgent(agent, home: home, sessions: sessions, into: folder, sandbox)
            }
            if !files.fileExists(atPath: own + "/history.jsonl"), !SandboxSessions.isLink(own + "/history.jsonl") {
                try create(own + "/history.jsonl", SandboxSessions.prompts(sessions))
            }
            var problem: String?
            if files.fileExists(atPath: state) {
                let copy = claudeState(files.contents(atPath: state), workspace: workspace, home: home, directory: directory)
                try create(own + "/.claude.json", copy.data)
                problem = copy.problem
            }
            sandbox.openAgentFolder(folder)
            return problem.map {
                "Claude Code starts here without your settings from ~/.claude.json, which couldn't be read (\($0))."
            }
        } catch {
            try? files.removeItem(atPath: folder)
            try? files.removeItem(atPath: workspaceFile(folder))
            return "Claude Code can't start here: its private folder couldn't be made (\(error.localizedDescription))."
        }

        func create(_ path: String, _ data: Data) throws {
            guard files.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    /// Links the pane's folder for `agent` to what's in the real one and isn't denied.
    private static func linkAgent(_ agent: SandboxSessions.Agent, home: String, sessions: SandboxSessions.Workspace, into folder: String,
                                  _ sandbox: Sandbox) throws {
        let files = FileManager.default
        let real = home + "/" + agent.folder, own = folder + "/" + agent.folder, store = folder + "/" + agent.store
        let parent = realPath(home + "/" + agent.store)
        try files.createDirectory(atPath: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        func opened(_ path: String) -> Bool { sandbox.mode(of: realPath(path)) != .deny }

        var names = Set(contents(of: real).keys)
        if isFolder(real) { names.formUnion(agent == .claude ? ["history.jsonl"] : piFiles) }
        names.subtract([(agent.store as NSString).lastPathComponent, claudeLogin])
        for name in names where !name.hasPrefix(".claude.json") && opened(real + "/" + name) {
            try files.createSymbolicLink(atPath: own + "/" + name, withDestinationPath: real + "/" + name)
        }

        // The person may have opened every project's (`extra_ro`, `extra_rw`).
        if opened(parent) {
            SandboxSessions.makeFolder(parent)
            return try files.createSymbolicLink(atPath: store, withDestinationPath: parent)
        }
        try files.createDirectory(atPath: store, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // The rules say whether the root's folder is shared with another project: then
        // they leave it denied, and the pane gets a folder of its own in that place.
        let root = "/" + agent.name(sessions.root), isShared = isFolder(real) && !sessions.root.isEmpty && !opened(parent + root)
        if isShared {
            try files.createDirectory(atPath: store + root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            if opened(parent + root + "/memory") { SandboxSessions.makeFolder(parent + root + "/memory") }
        }
        var linked: [String] = []
        for rule in sandbox.describe() where rule.mode != .deny && isWithin(rule.path, parent) {
            // By path, so a folder comes before what's in it.
            if linked.contains(where: { isWithin(rule.path, $0) }) { continue }
            linked.append(rule.path)
            let link = store + rule.path.dropFirst(parent.count)
            try files.createDirectory(atPath: (link as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            try files.createSymbolicLink(atPath: link, withDestinationPath: rule.path)
        }
        if isShared { SandboxSessions.showOwn(sessions, agent, from: parent + root, in: folder) }
    }

    /// Beside the pane's folder, where the pane can't change it: whose conversations are in it.
    private static func workspaceFile(_ folder: String) -> String { folder + ".json" }

    @discardableResult
    private static func publish(_ folder: String, closing: Bool) -> (complete: Bool, targets: [String: String]) {
        let workspace = FileManager.default.contents(atPath: workspaceFile(folder))
            .flatMap { try? JSONDecoder().decode(SandboxSessions.Workspace.self, from: $0) }
        return SandboxSessions.publish(folder, workspace: workspace, closing: closing)
    }

    /// Where a conversation the pane reports in its folder among `rules` really is,
    /// putting it there first if need be. As it was if that isn't known yet.
    public static func realTranscript(_ path: String, in rules: [Rule]) -> String {
        if let codex = store(in: rules, SandboxCodex.part), path.hasPrefix(codex + "/sessions/"), !path.contains("/../"),
           let home = codex.range(of: SandboxFolders.inHome + "/") {
            let real = String(codex[..<home.lowerBound]) + "/.codex" + path.dropFirst(codex.count)
            if !FileManager.default.fileExists(atPath: real) { SandboxCodex.publish((codex as NSString).deletingLastPathComponent, closing: false) }
            return FileManager.default.fileExists(atPath: real) ? real : path
        }
        guard let folder = claudeFolder(in: rules) else { return path }
        for agent in SandboxSessions.Agent.allCases {
            let store = folder + "/" + agent.store
            guard path.hasPrefix(store + "/") else { continue }
            let parts = path.dropFirst(store.count + 1).split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, !path.contains("/../") else { return path }
            // <home>/Library/Application Support/Cortland/sandbox/<uuid>
            let home = String(((folder as NSString).deletingLastPathComponent).dropLast(claudeFoldersInHome.count))
            if SandboxSessions.isLink(store) || SandboxSessions.isLink(store + "/" + parts[0]) { return home + "/" + agent.store + "/" + parts.joined(separator: "/") }
            guard let target = publish(folder, closing: false).targets[agent.store + "/" + parts[0]] else { return path }
            let real = home + "/" + agent.store + "/" + (target as NSString).lastPathComponent + "/" + parts[1]
            return SandboxSessions.isPlaced(path, at: real) ? real : path
        }
        return path
    }

    /// Deletes the folder among `rules`, once its pane's program has ended and its
    /// conversations are in place.
    public static func removeClaudeFolder(in rules: [Rule]) {
        if let folder = claudeFolder(in: rules) { removeClaudeFolder(folder) }
    }

    private static func removeClaudeFolder(_ folder: String) {
        guard publish(folder, closing: true).complete else {
            // Kept for its conversations, and tried again at a later start.
            SandboxSessions.removeState(in: folder)
            return
        }
        try? FileManager.default.removeItem(atPath: folder)
        try? FileManager.default.removeItem(atPath: workspaceFile(folder))
    }

    /// Those left when the Mac went down: nothing from before it started still
    /// runs. In the others, conversations are put in place.
    private static func removeOldClaudeFolders(home: String) {
        var booted = timeval(), size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &booted, &size, nil, 0) == 0, booted.tv_sec > 0 else { return }
        for folder in folders(in: claudeFolders(home: home)) {
            var info = stat()
            guard lstat(folder, &info) == 0 else { continue }
            if info.st_birthtimespec.tv_sec < booted.tv_sec {
                removeClaudeFolder(folder)
            } else {
                publish(folder, closing: false)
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
            own.insert(checkout(of: common))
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
