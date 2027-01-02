import CortlandDaemonProtocol
import Darwin
import Foundation
import SandboxCheck

/// The policy for sandboxed panes: a Seatbelt profile (`sandbox-exec -p`) for a
/// pane's program. It can write the pane's workspace, temporary folders, caches
/// and agents' state, and nothing else, and can't read credentials.
///
/// What it can write is kept from becoming a way to run something later outside
/// the sandbox: git's config and hooks, agents' settings, hooks, skills and
/// plugins, and a project's agent settings are read-only. The rules are those of
/// the Linux app's sandbox.cpp, which builds a new home out of mounts instead.
///
/// It depends only on its options and on which paths exist. So the git config and
/// hooks protected are those of repositories there when the pane starts, as on
/// Linux: ones made or cloned later aren't. Denying a new .git by name would
/// break SwiftPM's first build in a new worktree, which clones into .build, and
/// wouldn't stop a program that makes one in /tmp and moves it in: Seatbelt
/// checks the name of the folder that's moved, not what it holds.
public struct Sandbox: Sendable {
    public struct Options: Sendable {
        /// The repository or worktree root (the pane's directory outside a repository).
        public var workspaceRoot: String
        public var allowNetwork: Bool
        /// `[sandbox]` extra_rw and extra_ro, and a matching profile's; `~` is `home`.
        public var extraReadWrite: [String]
        public var extraReadOnly: [String]
        public var home: String
        /// `$TMPDIR`.
        public var temporaryDirectory: String
        /// This user's folder in /private/var/folders, which holds `$TMPDIR` and
        /// the system's per-user caches.
        public var userFolder: String
        /// Cortland's control socket: reachable, even offline.
        public var controlSocketPath: String
        /// cortlandd's PTY socket: never reachable, since it controls every session.
        public var daemonSocketPath: String
        /// Where the pane starts, for whose conversations it sees. Nil: the workspace.
        public var workingDirectory: String?
        /// The pane's own proxy in cortlandd: all of the network it gets, whatever
        /// `allowNetwork` says.
        public var proxy: ProxyAccess?
        /// Looks through all of the workspace for other repositories, to protect
        /// their git config. Off for a sandbox that can't write the workspace.
        var findsNestedRepositories = true

        public init(workspaceRoot: String, allowNetwork: Bool = true, extraReadWrite: [String] = [],
                    extraReadOnly: [String] = [], home: String = NSHomeDirectory(),
                    temporaryDirectory: String = NSTemporaryDirectory(), userFolder: String = Sandbox.userFolder,
                    controlSocketPath: String, daemonSocketPath: String, workingDirectory: String? = nil,
                    proxy: ProxyAccess? = nil) {
            self.workspaceRoot = workspaceRoot
            self.allowNetwork = allowNetwork
            self.extraReadWrite = extraReadWrite
            self.extraReadOnly = extraReadOnly
            self.home = home
            self.temporaryDirectory = temporaryDirectory
            self.userFolder = userFolder
            self.controlSocketPath = controlSocketPath
            self.daemonSocketPath = daemonSocketPath
            self.workingDirectory = workingDirectory
            self.proxy = proxy
        }
    }

    /// How a pane reaches its own proxy (cortlandd's EgressProxy), and no other's.
    ///
    /// Linux gives each pane a loopback of its own. A Mac has one for everybody,
    /// so a pane's profile opens a single port on it. That isn't enough: a program
    /// left behind by a closed pane may still use that port once it's another
    /// pane's. So the profile also grants a name no other profile does, and the
    /// proxy asks macOS whether the program at the other end has it. A password
    /// wouldn't do: programs take a proxy's from their environment, which every
    /// other program of this user can read, sandboxed or not.
    public struct ProxyAccess: Equatable, Sendable {
        /// On 127.0.0.1.
        public var port: UInt16
        /// Looked up as a Mach service, which it isn't: only the permission counts.
        public var name: String

        public init(port: UInt16, name: String) {
            self.port = port
            self.name = name
        }

        /// In place of the port of a proxy that isn't open yet (port 0): a pane's
        /// profile is made before cortlandd opens its proxy. sandbox-exec takes no
        /// such profile, so a pane whose proxy never opened doesn't start.
        private static let noPort = "CORTLAND_PROXY_PORT"
        private var portText: String { port == 0 ? Self.noPort : String(port) }
        fileprivate var portRule: String { "(allow network-outbound (remote ip \"localhost:\(portText)\"))" }

        /// Where programs look for a proxy, which plain http:// goes to as well: it
        /// refuses that, but says so.
        public var environment: [String: String] {
            let url = "http://127.0.0.1:\(portText)", direct = "localhost,127.0.0.1,::1"
            return ["HTTP_PROXY": url, "HTTPS_PROXY": url, "http_proxy": url, "https_proxy": url,
                    "NO_PROXY": direct, "no_proxy": direct]
        }

        /// Puts this proxy's port in what a plan made for it (`PaneLaunch.Plan`)
        /// starts: sandbox-exec's arguments, and their environment.
        public func setPort(in arguments: inout [String], _ environment: inout [String]) {
            let closed = ProxyAccess(port: 0, name: name)
            if arguments.count > 1, arguments[0] == "-p" {
                arguments[1] = arguments[1].replacingOccurrences(of: closed.portRule, with: portRule)
            }
            let entries = closed.environment
            for (key, value) in self.environment {
                environment = environment.map { $0 == "\(key)=\(entries[key] ?? "")" ? "\(key)=\(value)" : $0 }
            }
        }

        fileprivate static let namePrefix = "app.cortland.proxy."
        public static func newName() -> String { namePrefix + UUID().uuidString.lowercased() }

        /// Whether process `pid` may use the proxy with this name. False for one
        /// that has ended, true for one that isn't sandboxed or has the whole
        /// network: neither gains anything by it.
        public static func isGranted(_ name: String, to pid: pid_t) -> Bool {
            cortland_sandbox_may_look_up(pid, name) != 0
        }
    }

    public enum Mode: String, Codable, Sendable {
        case readWrite = "rw"
        case readOnly = "ro"
        case deny
    }

    /// What a path and everything in it allows, unless a rule for a path inside it says otherwise.
    public struct Rule: Codable, Equatable, Sendable {
        public var path: String
        public var mode: Mode

        public init(path: String, mode: Mode) {
            self.path = path
            self.mode = mode
        }

        /// As `pane_sandbox_info` lists it. A path that can't be read or written
        /// has mode "none", which Linux doesn't have: there it's left out.
        public var mount: JSONValue {
            .object(["path": .string(path), "mode": .string(mode == .deny ? "none" : mode.rawValue)])
        }
    }

    /// By path, so a folder always comes before what's inside it.
    private var rules: [Rule]
    private let options: Options

    public init(_ options: Options) {
        self.options = options
        self.rules = Self.rules(for: options)
    }

    /// A sandbox a pane started with, from the rules kept of it (`describe`).
    public init(rules: [Rule], allowNetwork: Bool, home: String, controlSocketPath: String, daemonSocketPath: String,
                proxy: ProxyAccess? = nil) {
        self.options = Options(workspaceRoot: "", allowNetwork: allowNetwork, home: home, controlSocketPath: controlSocketPath,
                               daemonSocketPath: daemonSocketPath, proxy: proxy)
        self.rules = rules.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    /// The same for a tool that only reads: what this one can read, but nothing to
    /// write other than /dev/null and `folder`, no network and no socket.
    /// - Parameter folder: the tool's own, with every link followed (`stopAll`).
    func readOnly(writing folder: String) -> Sandbox {
        let rules = rules.filter { $0.path != folder }.map { rule in
            rule.mode == .readWrite && rule.path != "/dev/null" ? Rule(path: rule.path, mode: .readOnly) : rule
        }
        return Sandbox(rules: rules + [Rule(path: folder, mode: .readWrite)], allowNetwork: false, home: options.home,
                       controlSocketPath: "", daemonSocketPath: "")
    }

    /// Stops all that runs in the sandbox with `folder` to itself (`readOnly`), also
    /// what left its process group. The folder must still be there.
    public static func stopAll(writing folder: String) {
        for _ in 0..<100 {
            // A link put in its place could lead to what other apps' sandboxes write.
            guard realPath(folder) == folder else { return }
            // Ordinary programs, and sandboxed panes, can write beside it too.
            let inside = SandboxAgy.processes().filter {
                $0 != getpid() && cortland_sandbox_may_write($0, folder) != 0 && cortland_sandbox_may_write($0, parent(folder)) == 0
            }
            if inside.isEmpty { return }
            for pid in inside { kill(pid, SIGKILL) }
            usleep(10_000)
        }
    }

    /// The rules, for `pane sandbox-info`.
    public func describe() -> [Rule] { rules }

    // MARK: - Profile

    /// The Seatbelt profile. In one, the last rule that matches wins.
    public var profile: String {
        var lines = ["(version 1)", "(allow default)"]
        for rule in rules {
            let path = "(subpath \(Self.quoted(rule.path)))"
            switch rule.mode {
            case .readWrite: lines.append("(allow file-read* file-write* \(path))")
            case .readOnly:
                lines.append("(allow file-read* \(path))")
                lines.append("(deny file-write* \(path))")
            case .deny: lines.append("(deny file-read* file-write* \(path))")
            }
        }
        // Programs look at each folder on the way to one, to resolve its path.
        for path in foldersOnTheWay { lines.append("(allow file-read-metadata (literal \(Self.quoted(path))))") }
        // Terminals made in here (script, tmux, an agent's own), and no others.
        lines.append(#"(allow file-write* (require-all (regex #"^/dev/ttys[0-9]+$") (extension "com.apple.sandbox.pty")))"#)
        // Seatbelt checks a rename against the folder's own path, not what's in
        // it: moving .git away would leave its config writable under a new name.
        for path in pinnedFolders { lines.append("(deny file-write-unlink (literal \(Self.quoted(path))))") }
        // Nor may a link take the place of a folder that's writable here: the
        // next sandbox would follow it, and open up what it leads to.
        for rule in rules where rule.mode == .readWrite && !Self.devices.contains(rule.path) {
            lines.append("(deny file-write-create (require-all (literal \(Self.quoted(rule.path))) (vnode-type SYMLINK)))")
        }
        // An agent's folder in home that isn't there yet stays that way: a pane has
        // its own. One made here could hold a link where every project's
        // conversations go, also when it's moved in whole, or hooks that an agent
        // outside would run.
        for path in Set(agentFoldersInHome + agentConfigFolders).sorted() { lines.append("(deny file-write-create (literal \(Self.quoted(path))))") }
        lines.append("(deny mach-lookup (global-name-regex #\"\(Self.keychainServices)\"))")
        // Launch Services starts apps outside the sandbox, whatever asks it to
        // (`open`, NSWorkspace, AppleScript), and its database says which app opens what.
        lines.append("(deny lsopen)")
        lines.append("(deny mach-lookup (global-name \"com.apple.lsd.modifydb\"))")
        // Nor may another program be made to do it: by Apple Events, by preferences
        // it obeys, by a shortcut, or by launchd. macOS itself refuses new jobs,
        // `at`, `crontab` and Automator in a sandbox, but launchctl would still
        // start and stop the jobs there are. Nothing else may ask launchd that.
        lines.append("(deny appleevent-send)")
        lines.append("(deny user-preference-write)")
        lines.append("(deny process-exec* (literal \"/bin/launchctl\") (literal \"/usr/bin/shortcuts\"))")
        // Only what this sandbox started can be stopped from in here. Another
        // sandbox isn't the same one, even with the same rules: not another
        // pane's in this folder, nor this pane's checks.
        lines.append("(deny signal)")
        lines.append("(allow signal (target self) (target same-sandbox) (target children))")
        // Every profile without the whole network denies the proxies' names, or an
        // offline pane would seem to have them all.
        if !options.allowNetwork || options.proxy != nil {
            lines.append("(deny mach-lookup (global-name-prefix \(Self.quoted(ProxyAccess.namePrefix))))")
            lines.append("(deny network*)")
            if let proxy = options.proxy {
                lines.append(proxy.portRule)
                lines.append("(allow mach-lookup (global-name \(Self.quoted(proxy.name))))")
            }
            if !options.controlSocketPath.isEmpty {
                lines.append("(allow network-outbound (literal \(Self.quoted(Self.realPath(options.controlSocketPath)))))")
            }
        }
        if !options.daemonSocketPath.isEmpty {
            lines.append("(deny network-outbound (literal \(Self.quoted(Self.realPath(options.daemonSocketPath)))))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The folders on the way from home to where agents keep every project's
    /// conversations, unless the person opened those.
    private var agentFoldersInHome: [String] {
        rules.filter { $0.mode == .deny }.flatMap { rule -> [String] in
            if rule.path.hasSuffix(SandboxAgy.real) { return [Self.parent(rule.path)] }
            guard let agent = SandboxSessions.Agent.allCases.first(where: { rule.path.hasSuffix("/" + $0.store) }) else { return [] }
            var folder = Self.parent(rule.path), out: [String] = []
            for _ in agent.folder.split(separator: "/") {
                out.append(folder)
                folder = Self.parent(folder)
            }
            return out
        }
    }

    /// The writable folders on the way from home to an agent's protected settings, by
    /// name and, for a link, where it leads.
    private var agentConfigFolders: [String] {
        let home = Self.realPath(options.home), modes = modes
        func named(_ path: String) -> String { Self.join(Self.realPath(Self.parent(path)), Self.name(path)) }
        var out: [String] = []
        for item in Self.agentConfig where Self.mode(of: named(Self.join(home, item)), in: modes) == .readOnly {
            var folder = home
            for part in item.split(separator: "/").dropLast() {
                folder = Self.join(folder, String(part))
                out += [named(folder), Self.realPath(folder)].filter { Self.mode(of: $0, in: modes) == .readWrite }
            }
        }
        return out
    }

    /// The denied folders that something open is in.
    private var foldersOnTheWay: [String] {
        let modes = modes
        var out: Set<String> = []
        for rule in rules where rule.mode != .deny {
            var folder = Self.parent(rule.path)
            while folder != "/", Self.mode(of: folder, in: modes) == .deny {
                out.insert(folder)
                folder = Self.parent(folder)
            }
        }
        return out.sorted()
    }

    /// Folders that can't be moved or removed: the writable ones, and those in
    /// them that lead to something protected.
    private var pinnedFolders: [String] {
        let modes = modes
        let devices = Self.devices
        var out: Set<String> = []
        for rule in rules {
            // Claude Code replaces this file whenever it saves it.
            if rule.mode == .readWrite, !rule.path.hasSuffix("/.claude.json"), !devices.contains(rule.path) { out.insert(rule.path) }
            var folder = Self.parent(rule.path)
            while folder != "/" {
                if Self.mode(of: folder, in: modes) == .readWrite { out.insert(folder) }
                folder = Self.parent(folder)
            }
        }
        return out.sorted()
    }

    private var modes: [String: Mode] { Dictionary(rules.map { ($0.path, $0.mode) }, uniquingKeysWith: { $1 }) }

    /// What the rules allow at `path`.
    func mode(of path: String) -> Mode? { Self.mode(of: path, in: modes) }

    /// Opens the pane's own folder for Claude Code and Pi (`makeAgentFolder`).
    mutating func openAgentFolder(_ folder: String) {
        var modes = modes
        modes[folder] = .readWrite
        // Links to settings, which would be the pane's own if replaced.
        for item in Self.agentConfig where item.hasPrefix(".claude/") || item.hasPrefix(".pi/") {
            modes[Self.join(folder, item)] = .readOnly
        }
        rules = Self.sorted(modes)
    }

    /// Opens the workspace's own folder for an agent, but for `readOnly` in it, links
    /// to settings, and `denied`.
    mutating func openStore(_ folder: String, readOnly: [String], denied: [String]) {
        var modes = modes
        modes[folder] = .readWrite
        for item in readOnly { modes[Self.join(folder, item)] = .readOnly }
        for item in denied { modes[Self.join(folder, item)] = .deny }
        rules = Self.sorted(modes)
    }

    private static func sorted(_ modes: [String: Mode]) -> [Rule] {
        modes.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map { Rule(path: $0.key, mode: $0.value) }
    }

    /// What the rules allow at `path`: the closest one's mode.
    private static func mode(of path: String, in modes: [String: Mode]) -> Mode? {
        var path = path
        while path != "/" {
            if let mode = modes[path] { return mode }
            path = parent(path)
        }
        return modes[path]
    }

    /// The workspace is in a git repository whose config can't be written in
    /// here, so running git there outside the sandbox can't run what an agent
    /// inside it chose.
    public var gitConfigProtected: Bool {
        let workspace = Self.realPath(options.workspaceRoot)
        let dotGit = Self.join(workspace, ".git")
        guard let gitDir = Self.isFolder(dotGit) ? dotGit : Self.gitCommonDir(workspaceRoot: workspace) else { return false }
        return Self.mode(of: Self.realPath(Self.join(gitDir, "config")), in: modes) != .readWrite
    }

    /// A string in a profile.
    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // MARK: - Rules

    /// The devices commands write. Of terminals, only a program's own, as
    /// /dev/tty: the others are the person's other panes.
    private static let devices: Set<String> = [
        "/dev/null", "/dev/zero", "/dev/tty", "/dev/ptmx", "/dev/fd", "/dev/dtracehelper",
    ]

    /// The keychain's services, and those that show its and authorization's
    /// dialogs. With only its files denied, a keychain call can put "Keychain
    /// Not Found" on the person's screen; without these it can't ask for one.
    /// trustd isn't here: checking a server's certificate needs it. SecureTransport,
    /// Apple's older TLS library, needs SecurityServer, so programs that use it
    /// can't open https inside (`environmentToSet` moves Codex off it).
    private static let keychainServices =
        #"^com\.apple\.(SecurityServer|securityd|secd|systemkeychain|authd|security\.(agent|authhost|KeychainStasher))($|\.)"#

    /// Credentials, never readable unless listed in extra_ro or extra_rw.
    public static let sensitiveHomePaths = [
        ".ssh", ".aws", ".gnupg", ".kube", ".netrc", ".config/gh", ".docker", ".password-store",
        ".git-credentials", ".config/gcloud", ".azure", "Library/Keychains",
    ]

    /// Files that hold nothing but logins and tokens, or (an npmrc) are where a
    /// login is saved, in folders whose settings stay readable. Never readable
    /// unless extra_ro or extra_rw names the file itself. `*` is any one folder.
    /// Linux's list, and where fnm and pnpm keep the same on a Mac. Settings
    /// that may also hold a token (~/.cargo/config.toml, git's config) aren't
    /// here: the tools don't work as the person set them up without those.
    private static let credentialFiles = [
        ".cargo/credentials.toml", ".cargo/credentials",
        ".config/git/credentials",
        // mise's own tokens, and the key that decrypts secrets in its settings.
        ".config/mise/github_tokens.toml", ".config/mise/gitlab_tokens.toml", ".config/mise/forgejo_tokens.toml",
        ".config/mise/age.txt",
        // Cargo's home when asdf installs Rust.
        ".asdf/installs/rust/*/credentials.toml", ".asdf/installs/rust/*/credentials",
        // `npm login --location=global`, for each installed Node.
        ".npm-global/etc/npmrc", ".nvm/versions/node/*/etc/npmrc", ".local/share/mise/installs/node/*/etc/npmrc",
        ".local/share/fnm/node-versions/*/installation/etc/npmrc", ".fnm/node-versions/*/installation/etc/npmrc",
        "Library/Application Support/fnm/node-versions/*/installation/etc/npmrc",
        ".volta/tools/image/node/*/etc/npmrc", ".asdf/installs/nodejs/*/etc/npmrc",
        ".local/share/pnpm/nodejs/*/etc/npmrc", "Library/pnpm/nodejs/*/etc/npmrc",
    ]

    /// The paths a `credentialFiles` entry names, there or not.
    private static func credentialPaths(_ entry: some Collection<Substring>, in folder: String) -> [String] {
        guard let first = entry.first else { return isFolder(folder) ? [] : [folder] }
        let names = first == "*" ? contents(of: folder).keys.filter { isFolder(join(folder, $0)) } : [String(first)]
        return names.flatMap { credentialPaths(entry.dropFirst(), in: join(folder, $0)) }
    }

    /// Agent state and login, and the caches agents and build tools need.
    private static let homeReadWrite = [
        ".claude", ".gemini", ".pi", ".antigravity", ".cache", "Library/Caches",
    ]

    /// Every project's conversations, prompts and databases, of agents that don't
    /// keep them by project, and Codex's login. Only the settings in them can be
    /// read; a pane has its workspace's own folders instead (`SandboxCodex`,
    /// `SandboxAgy`).
    private static let agentStores = [".codex"] + (["antigravity-cli"] + SandboxAgy.otherApps).map { ".gemini/" + $0 }

    /// Inside the agent folders: settings, hooks, instructions, skills, plugins
    /// and installs, which an agent outside the sandbox would load or run.
    private static let agentConfig = [
        // Claude Code.
        ".claude/settings.json", ".claude/settings.local.json", ".claude/CLAUDE.md", ".claude/hooks",
        ".claude/commands", ".claude/agents", ".claude/skills", ".claude/plugins", ".claude/output-styles",
        ".claude/themes", ".claude/keybindings.json", ".claude/local", ".claude/bin",
        // Codex.
        ".codex/config.toml",
        // Gemini and Antigravity's CLI.
        ".gemini/settings.json", ".gemini/GEMINI.md", ".gemini/commands", ".gemini/extensions", ".gemini/skills",
        ".gemini/config/config.json", ".gemini/config/hooks.json", ".gemini/config/mcp_config.json",
        ".gemini/config/skills",
        // Antigravity.
        ".antigravity/settings.json", ".antigravity/hooks.json", ".antigravity/mcp_config.json",
        ".antigravity/argv.json", ".antigravity/extensions", ".antigravity/skills",
        // Pi.
        ".pi/agent/settings.json", ".pi/agent/extensions", ".pi/agent/skills", ".pi/agent/prompts",
        ".pi/agent/themes", ".pi/agent/AGENTS.md", ".pi/agent/SYSTEM.md",
    ] + SandboxCodex.settings.map { ".codex/" + $0 } + SandboxAgy.settings.map { ".gemini/antigravity-cli/" + $0 }

    /// What Claude Code keeps for all projects together, and runs without. A
    /// sandbox has its own, as on Linux, in the pane's folder (`makeAgentFolder`).
    /// It runs some of it later without asking: it sources shell-snapshots and
    /// session-env before a command, and starts what jobs and daemon describe. The
    /// rest holds other projects' content: whole copies of ~/.claude.json
    /// (backups), files as they were before edits, large pastes and images, plans
    /// and task lists, running sessions and editors with their folders and keys,
    /// logs and reports.
    private static let claudePrivate = [
        "shell-snapshots", "session-env", "jobs", "daemon", "backups", "file-history", "paste-cache", "image-cache",
        "plans", "tasks", "todos", "teams", "sessions", "ide", "debug", "telemetry", "usage-data",
    ].map { ".claude/" + $0 }

    /// Codex sources these before a command. It (0.180.0) works without: commands
    /// only lose the shell's functions and aliases.
    private static let agentRunState = [".codex/shell_snapshots"]

    /// Agent folders whose own scripts (a status line command, say) are read-only too.
    private static let agentFolders = [
        ".claude", ".codex", ".gemini", ".gemini/antigravity-cli", ".pi/agent", ".antigravity",
    ]

    /// A project's agent settings and hooks, which an agent started there
    /// outside the sandbox would load, and the tasks Cortland writes.
    private static let workspaceConfig = [
        ".mcp.json", ".envrc", ".claude", ".codex", ".gemini", ".agents", ".pi", ".cortland",
    ]

    /// In a git directory, what git reads as configuration or runs, and its list of linked worktrees.
    private static let gitConfig = ["config", "config.worktree", "hooks", "worktrees"]
    /// In a linked worktree's git directory, what says where the repository is.
    private static let worktreePointers = ["commondir", "gitdir", "config.worktree"]

    private static func rules(for options: Options) -> [Rule] {
        let home = realPath(options.home)
        var modes: [String: Mode] = ["/": .readOnly]
        for device in devices { modes[device] = .readWrite }

        /// Not home, nor anything holding it: that would open up all of home.
        func opens(_ path: String) -> Bool { path.hasPrefix("/") && !isWithin(home, path) }
        /// Read-only or denied, both the path and where it leads if it's a link.
        func protect(_ path: String, _ mode: Mode = .readOnly) {
            modes[join(realPath(parent(path)), name(path))] = mode
            modes[realPath(path)] = mode
        }
        /// The .git at `dotGit`, whether it's a folder, a link to one or a file.
        func protectDotGit(_ dotGit: String) {
            guard isFolder(dotGit) else { return protect(dotGit) }
            let gitDir = realPath(dotGit)
            // The link itself, or another could take its place.
            if gitDir != dotGit { modes[dotGit] = .readOnly }
            protectGitDir(gitDir)
        }
        func protectGitDir(_ gitDir: String) {
            for dir in [gitDir] + submoduleGitDirs(gitDir) {
                for item in gitConfig { protect(join(dir, item)) }
                for worktree in folders(in: join(dir, "worktrees")) {
                    for item in worktreePointers { protect(join(worktree, item)) }
                }
            }
        }

        for path in ["/private/tmp", options.userFolder, options.temporaryDirectory].map({ realPath($0) }) where opens(path) {
            modes[path] = .readWrite
        }
        for path in homeReadWrite.map({ realPath(join(home, $0)) }) where opens(path) { modes[path] = .readWrite }

        let workspace = realPath(options.workspaceRoot)
        if opens(workspace) {
            modes[workspace] = .readWrite
            let dotGit = join(workspace, ".git")
            // A file is a linked worktree's: where git finds the repository.
            if FileManager.default.fileExists(atPath: dotGit) { protectDotGit(dotGit) }
            // Cortland's panels run git in nested repositories too.
            let nested = options.findsNestedRepositories ? nestedRepositories(workspace) : (dotGits: [], bare: [])
            for dotGit in nested.dotGits { protectDotGit(dotGit) }
            for gitDir in nested.bare { protectGitDir(gitDir) }
            if let common = gitCommonDir(workspaceRoot: workspace), opens(common) {
                modes[common] = .readWrite
                protectGitDir(common)
                // The worktree's own git directory, in the common one's worktrees.
                // Nowhere else: the workspace's .git file could name any folder.
                if let gitDir = gitDirFromFile(dotGit).map({ realPath($0) }), isFolder(gitDir), opens(gitDir),
                   isWithin(gitDir, common) || isWithin(gitDir, workspace) {
                    modes[gitDir] = .readWrite
                    // Its submodules are in it, not in the common one's modules.
                    protectGitDir(gitDir)
                    for item in worktreePointers { protect(join(gitDir, item)) }
                }
            }
            for item in workspaceConfig { protect(join(workspace, item)) }
            // Agents write handoffs themselves. Not through a link, which could lead anywhere.
            let handoffs = join(workspace, ".cortland/handoffs")
            if realPath(handoffs) == handoffs { modes[handoffs] = .readWrite }
        }

        // After the workspace, which may be the dotfiles these link into.
        for item in agentConfig + agentRunState { protect(join(home, item)) }
        for folder in agentFolders {
            for script in scripts(in: join(home, folder)) { protect(script) }
        }
        let codex = join(home, ".codex")
        for item in codexSettings(home) { protect(join(codex, item)) }
        let ownRules = Set(modes.keys)
        for item in sensitiveHomePaths { protect(join(home, item), .deny) }
        for item in credentialFiles {
            for path in credentialPaths(item.split(separator: "/"), in: home) { protect(path, .deny) }
        }
        // Every project's settings, the copies Claude Code makes of them, and
        // those of other panes. A pane has its own (`makeAgentFolder`).
        let claudeStates = contents(of: home).keys.filter { $0.hasPrefix(".claude.json") }
        for item in claudeStates + [".claude.json", ".claude/history.jsonl"] + claudePrivate { protect(join(home, item), .deny) }
        // Every project's conversations, also before there are any.
        let sessions = SandboxSessions.stores(sessionWorkspace(for: options))
        for agent in SandboxSessions.Agent.allCases { protect(join(home, agent.store), .deny) }
        protect(claudeFolders(home: home), .deny)
        let stores = agentStores.map { realPath(join(home, $0)) }
        for item in agentStores { protect(join(home, item), .deny) }
        // Of those, what's a link: denied where it leads too. Not a folder that home is in.
        let linked = privateLinks(home).filter { opens($0.target) }
        for link in linked { modes[link.target] = .deny }
        protect(SandboxFolders.base(home: home), .deny)
        // Session Recall's list of every project's prompts is right in it, and beside
        // it for a moment each time it's saved.
        protect(join(home, "Library/Application Support/Cortland"), .deny)
        let sensitive = modes.filter { $0.value == .deny }.keys

        // The person's own additions, which may be what's otherwise kept out.
        func extras(_ paths: [String]) -> [String] {
            paths.compactMap { path in
                let trimmed = path.trimmingCharacters(in: .whitespaces)
                if trimmed == "~" { return home }
                let full = trimmed.hasPrefix("~/") ? join(home, String(trimmed.dropFirst(2))) : trimmed
                return full.hasPrefix("/") ? realPath(full) : nil
            }
        }
        /// A credential that's a link is denied by its own name too.
        func links(_ paths: [String]) -> [String] {
            paths.compactMap { path in
                let trimmed = path.trimmingCharacters(in: .whitespaces)
                let full = trimmed.hasPrefix("~/") ? join(home, String(trimmed.dropFirst(2))) : trimmed
                guard full.hasPrefix("/") else { return nil }
                let link = join(realPath(parent(full)), name(full))
                return link != realPath(full) && modes[link] == .deny ? link : nil
            }
        }
        let readOnly = extras(options.extraReadOnly) + links(options.extraReadOnly + options.extraReadWrite)
        let readWrite = extras(options.extraReadWrite)
        for path in readOnly where modes[path] == nil || modes[path] == .deny { modes[path] = .readOnly }
        for path in readWrite { modes[path] = .readWrite }
        // Someone who opens a store means what it links to as well.
        for link in linked where !(readOnly + readWrite).contains(link.target) {
            if readWrite.contains(link.store) { modes[link.target] = .readWrite } else if readOnly.contains(link.store) { modes[link.target] = .readOnly }
        }

        // A rule inside a credential folder would open that part of it: a link in
        // the workspace, say .envrc, may lead to a key. Only the person's own may.
        let chosen = Set(readOnly + readWrite)
        let settings = storeSettings(home)
        for path in ownRules.subtracting(chosen) {
            let around = (Array(sensitive) + chosen).filter { isWithin(path, $0) }.max { $0.utf8.count < $1.utf8.count }
            guard let around, around != path, modes[around] == .deny else { continue }
            // Of an agent's store, its settings, and a workspace in it (Codex's app
            // makes worktrees in ~/.codex).
            if stores.contains(around), settings.contains(path) { continue }
            if stores.contains(around) || linked.contains(where: { $0.target == around }),
               workspace != around, isWithin(path, workspace), isWithin(workspace, around) { continue }
            modes[path] = nil
        }

        // The workspace's own conversations, among every project's.
        for store in sessions {
            // Shared with another project, so it stays denied unless the person opened it.
            if let shared = store.shared, mode(of: shared, in: modes) != .deny { modes[shared] = .readWrite }
            for folder in store.folders { modes[folder] = .readWrite }
            let opened = chosen.filter { isWithin($0, store.parent) }
            for file in store.foreign where !opened.contains(where: { isWithin(file, $0) }) {
                modes[file] = .deny
                modes[SandboxSessions.beside(file)] = .deny
            }
        }

        return sorted(modes)
    }

    /// What's a setting in ~/.codex, but for `config.toml`: those Codex names, and
    /// right in the folder its profiles, instructions and scripts, such as a notify
    /// command. Codex's own data there is never one of these.
    static func codexSettings(_ home: String) -> [String] {
        let folder = join(home, ".codex")
        let files = contents(of: folder).keys.filter { ["toml", "md"].contains(($0 as NSString).pathExtension) } + storeScripts(folder, SandboxCodex.isPrivate)
        return Array(Set(SandboxCodex.settings + files).subtracting(["config.toml"]))
    }

    /// Scripts right in agy's folder.
    static func agyScripts(_ home: String) -> [String] { storeScripts(join(home, String(SandboxAgy.real.dropFirst())), SandboxAgy.isPrivate) }

    /// The scripts right in a folder of `agentStores`. All of an agent's own data there
    /// may be executable (`chmod -R 700`), so what has a data file's name isn't one.
    private static func storeScripts(_ folder: String, _ isPrivate: (String) -> Bool) -> [String] {
        scripts(in: folder).map(name).filter { !isPrivate($0) && scriptSuffixes.union([""]).contains(($0 as NSString).pathExtension.lowercased()) }
    }

    /// The settings in `agentStores`, by the name they have there, and where a link
    /// among them leads in the same folder. Not to what the folder is denied for.
    private static func storeSettings(_ home: String) -> Set<String> {
        var out: Set<String> = []
        let named = (codexSettings(home) + ["config.toml"]).map { (".codex", $0) }
            + (SandboxAgy.settings + agyScripts(home)).map { (".gemini/antigravity-cli", $0) }
        for (store, item) in named {
            let folder = join(home, store), path = join(folder, item), leads = realPath(path)
            out.insert(join(realPath(parent(path)), name(path)))
            let hidden = contents(of: folder).keys.filter { SandboxCodex.isPrivate($0) || SandboxAgy.isPrivate($0) }.map { join(realPath(folder), $0) }
            if !hidden.contains(where: { isWithin(leads, $0) || isWithin($0, leads) }) { out.insert(leads) }
        }
        return out
    }

    /// What's private in `agentStores` and is a link, as in someone's dotfiles: where
    /// it leads, and the store.
    private static func privateLinks(_ home: String) -> [(target: String, store: String)] {
        agentStores.flatMap { item -> [(target: String, store: String)] in
            let store = realPath(join(home, item)), isPrivate = item == ".codex" ? SandboxCodex.isPrivate : SandboxAgy.isPrivate
            return contents(of: store).keys.filter(isPrivate).map { join(store, $0) }.filter { realPath($0) != $0 }.map { (realPath($0), store) }
        }
    }

    /// Whose conversations a pane sees.
    static func sessionWorkspace(for options: Options) -> SandboxSessions.Workspace {
        let home = realPath(options.home), workspace = realPath(options.workspaceRoot)
        let directory = realPath(options.workingDirectory ?? options.workspaceRoot)
        guard workspace.hasPrefix("/"), !isWithin(home, workspace) else {
            return .init(home: home, root: "", workingDirectory: directory)
        }
        var main: String?
        // A submodule's git directory is a repository of its own; a linked
        // worktree's is inside the one it shares.
        if let common = gitCommonDir(workspaceRoot: workspace),
           gitDirFromFile(join(workspace, ".git")).map({ realPath($0) }) != common {
            main = checkout(of: common)
        }
        return .init(home: home, root: workspace, workingDirectory: directory, mainCheckout: main)
    }

    /// Where Claude Code files what belongs to a linked worktree's repository:
    /// the main checkout, or a bare repository's own folder.
    static func checkout(of commonDir: String) -> String { name(commonDir) == ".git" ? parent(commonDir) : commonDir }

    // MARK: - Git

    /// The main repository's git directory when `workspaceRoot` is a linked
    /// worktree or a submodule (its .git is a file reading "gitdir: ..."), and
    /// the repository says so too: anyone can write a .git file naming any
    /// repository, which would open it and give the pane its profile.
    static func gitCommonDir(workspaceRoot: String) -> String? {
        let workspace = realPath(workspaceRoot)
        guard let gitDir = gitDirFromFile(join(workspace, ".git")).map({ realPath($0) }) else { return nil }
        let common: String
        if let line = firstLine(join(gitDir, "commondir")), !line.isEmpty {
            // A linked worktree's names the shared directory in `commondir`, and
            // the worktree's .git file in `gitdir`. It must be in the shared one's
            // worktrees, or it could be a planted folder that names both.
            common = realPath(line.hasPrefix("/") ? line : join(gitDir, line))
            guard parent(gitDir) == join(common, "worktrees"),
                  let dotGit = (try? String(contentsOfFile: join(gitDir, "gitdir"), encoding: .utf8))?
                      .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n")), name(dotGit) == ".git",
                  // Relative to the git directory, with worktree.useRelativePaths.
                  realPath(parent(dotGit.hasPrefix("/") ? dotGit : join(gitDir, dotGit))) == workspace else { return nil }
        } else {
            // A submodule's is its whole repository, and its config names the workspace.
            common = gitDir
            guard let worktree = coreWorktree(gitDir),
                  realPath(worktree.hasPrefix("/") ? worktree : join(gitDir, worktree)) == workspace else { return nil }
        }
        // Only what looks like a git directory: the file could name ~/.ssh.
        guard isFile(join(common, "HEAD")), isFolder(join(common, "objects")) else { return nil }
        return common
    }

    /// A git directory's `core.worktree`. With extensions.worktreeConfig on, as
    /// `git sparse-checkout` turns it, git keeps it in config.worktree. Nil too
    /// if git couldn't read either file.
    private static func coreWorktree(_ gitDir: String) -> String? {
        guard let config = gitConfigValues(join(gitDir, "config")) else { return nil }
        let own = join(gitDir, "config.worktree")
        guard let extended = gitBool(config["extensions.worktreeconfig"] ?? "false") else { return nil }
        if extended, FileManager.default.fileExists(atPath: own) {
            guard let values = gitConfigValues(own) else { return nil }
            if let worktree = values["core.worktree"] { return worktree }
        }
        return config["core.worktree"]
    }

    /// A git config boolean: a word, or a number as in C with k, m or g after
    /// it. Nil if git would refuse it.
    private static func gitBool(_ text: String) -> Bool? {
        switch text.lowercased() {
        case "true", "yes", "on": return true
        case "false", "no", "off", "": return false
        default: break
        }
        return text.withCString { start -> Bool? in
            var end: UnsafeMutablePointer<CChar>?
            errno = 0
            let number = strtoimax(start, &end, 0)
            guard errno == 0, let end, end != UnsafeMutablePointer(mutating: start) else { return nil }
            let factors = ["": 1, "k": 1 << 10, "m": 1 << 20, "g": 1 << 30]
            guard let factor = factors[String(cString: end).lowercased()] else { return nil }
            let (value, overflow) = number.multipliedReportingOverflow(by: factor)
            guard !overflow, value.magnitude <= UInt(Int32.max) else { return nil }
            return value != 0
        }
    }

    /// A git config file's values by "section.key" in lowercase, without those of
    /// subsections; the last of each counts. Read byte by byte as git does, since
    /// any difference could name another folder. Nil if git would refuse the file.
    private static func gitConfigValues(_ file: String) -> [String: String]? {
        guard let data = FileManager.default.contents(atPath: file), !data.contains(0) else { return nil }
        let newline = UInt8(ascii: "\n"), backslash = UInt8(ascii: "\\"), quote = UInt8(ascii: "\"")
        // Git skips a byte order mark.
        let source = Array(data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data)
        var bytes: [UInt8] = []
        for (index, byte) in source.enumerated() {
            if byte == UInt8(ascii: "\r"), index + 1 < source.count, source[index + 1] == newline { continue }
            bytes.append(byte)
        }
        bytes.append(newline)

        func isSpace(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D].contains(byte) }
        func isComment(_ byte: UInt8) -> Bool { byte == UInt8(ascii: "#") || byte == UInt8(ascii: ";") }
        func isName(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: "-") || (byte < 0x80 && Character(UnicodeScalar(byte)).isLetter)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        }
        var values: [String: String] = [:]
        var section: String?  // nil in a subsection, and before the first section
        var at = 0
        while at < bytes.count {
            if isSpace(bytes[at]) {
                at += 1
            } else if isComment(bytes[at]) {
                while bytes[at] != newline { at += 1 }
            } else if bytes[at] == UInt8(ascii: "[") {
                at += 1
                let start = at
                while isName(bytes[at]) || bytes[at] == UInt8(ascii: ".") { at += 1 }
                section = String(decoding: bytes[start..<at], as: UTF8.self).lowercased()
                if bytes[at] != UInt8(ascii: "]") {  // [section "subsection"]
                    section = nil
                    while bytes[at] == 0x20 || bytes[at] == 0x09 { at += 1 }
                    guard bytes[at] == quote else { return nil }
                    at += 1
                    while bytes[at] != quote {
                        if bytes[at] == backslash { at += 1 }
                        guard bytes[at] != newline else { return nil }
                        at += 1
                    }
                    at += 1
                    guard bytes[at] == UInt8(ascii: "]") else { return nil }
                }
                at += 1
            } else {
                let start = at
                while isName(bytes[at]) { at += 1 }
                guard at > start else { return nil }
                let key = String(decoding: bytes[start..<at], as: UTF8.self).lowercased()
                while bytes[at] == 0x20 || bytes[at] == 0x09 { at += 1 }
                var value: [UInt8] = []
                if bytes[at] == newline {
                    // A key alone is a true boolean, and no path.
                    if section == "core", key == "worktree" { return nil }
                    value = Array("true".utf8)
                } else {
                    guard bytes[at] == UInt8(ascii: "=") else { return nil }
                    at += 1
                    var spaces: [UInt8] = []  // kept only if more follows
                    var quoted = false
                    while bytes[at] != newline {
                        let byte = bytes[at]
                        at += 1
                        if !quoted, isSpace(byte) {
                            if !value.isEmpty { spaces.append(byte) }
                            continue
                        }
                        if !quoted, isComment(byte) {
                            while bytes[at] != newline { at += 1 }
                            break
                        }
                        value += spaces
                        spaces = []
                        if byte == quote {
                            quoted.toggle()
                        } else if byte == backslash {
                            switch bytes[at] {
                            case newline:  // the value goes on in the next line
                                guard at + 1 < bytes.count else { return nil }
                            case UInt8(ascii: "n"): value.append(newline)
                            case UInt8(ascii: "t"): value.append(0x09)
                            case UInt8(ascii: "b"): value.append(0x08)
                            case backslash, quote: value.append(bytes[at])
                            default: return nil
                            }
                            at += 1
                        } else {
                            value.append(byte)
                        }
                    }
                    if quoted { return nil }
                }
                if let section {
                    guard let text = String(bytes: value, encoding: .utf8) else { return nil }
                    values[section + "." + key] = text
                }
            }
        }
        return values
    }

    private static func gitDirFromFile(_ dotGit: String) -> String? {
        guard isFile(dotGit), let line = firstLine(dotGit), line.hasPrefix("gitdir:") else { return nil }
        let gitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !gitDir.isEmpty else { return nil }
        return gitDir.hasPrefix("/") ? gitDir : join(parent(dotGit), gitDir)
    }

    /// The git directories of a repository's submodules, and of theirs.
    private static func submoduleGitDirs(_ gitDir: String) -> [String] {
        var out: [String] = []
        var pending = [join(gitDir, "modules")]
        while let next = pending.popLast() {
            for folder in folders(in: next) {
                if isFile(join(folder, "HEAD")) {
                    out.append(folder)
                    pending.append(join(folder, "modules"))
                } else {
                    pending.append(folder)  // a submodule name with slashes
                }
            }
        }
        return out
    }

    /// Other repositories anywhere in a workspace: each one's .git, and bare ones.
    /// Dependencies and build output count too, such as SwiftPM's .build/checkouts.
    private static func nestedRepositories(_ workspace: String) -> (dotGits: [String], bare: [String]) {
        var dotGits: [String] = [], bare: [String] = []
        var pending = [workspace]
        while let path = pending.popLast() {
            let items = contents(of: path)
            if path != workspace {
                if items[".git"] != nil { dotGits.append(join(path, ".git")) }
                if items["HEAD"] == false, items["objects"] == true, items["refs"] == true { bare.append(path) }
            }
            for (name, isFolder) in items where isFolder && name != ".git" { pending.append(join(path, name)) }
        }
        return (dotGits, bare)
    }

    // MARK: - Files

    /// This user's folder in /private/var/folders.
    public static var userFolder: String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return "" }
        return parent(realPath(buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }))
    }

    /// `path` as Seatbelt sees it, with every link followed, whether or not the
    /// end of it exists. (Foundation's own takes /private off /private/tmp.)
    public static func realPath(_ path: String, links: Int = 0) -> String {
        guard path.hasPrefix("/") else { return path }
        if let real = realpath(path, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        guard let last = parts.popLast() else { return "/" }
        let folder = realPath("/" + parts.joined(separator: "/"), links: links)
        let full = join(folder, String(last))
        // A link to something that isn't there yet.
        if links < 32, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: full) {
            return realPath(target.hasPrefix("/") ? target : join(folder, target), links: links + 1)
        }
        return full
    }

    private static func join(_ folder: String, _ item: String) -> String {
        folder.hasSuffix("/") ? folder + item : folder + "/" + item
    }

    private static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
    private static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// Whether `path` is `root` or inside it, by whole components.
    public static func isWithin(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Making `path` writable would open all of `home`: it's home, or holds it,
    /// as written or where it leads.
    public static func opensHome(_ path: String, home: String) -> Bool { isWithin(realPath(home), realPath(path)) }

    static func isFolder(_ path: String) -> Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue
    }

    private static func isFile(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path) && !isFolder(path)
    }

    private static func firstLine(_ path: String) -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    /// What's in `path`, by name, and whether it's a folder. A link isn't one.
    /// Read directly, since a workspace can hold hundreds of thousands of files.
    static func contents(of path: String) -> [String: Bool] {
        guard let folder = opendir(path) else { return [:] }
        defer { closedir(folder) }
        var out: [String: Bool] = [:]
        for (name, type) in names(folder) {
            var isFolder = type == DT_DIR
            if type == DT_UNKNOWN {  // some network volumes
                var info = stat()
                isFolder = lstat(join(path, name), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
            out[name] = isFolder
        }
        return out
    }

    /// What's in an open folder, and each one's type as listed.
    static func names(_ folder: UnsafeMutablePointer<DIR>) -> [(name: String, type: Int32)] {
        var out: [(name: String, type: Int32)] = []
        while let entry = readdir(folder) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { out.append((name, Int32(entry.pointee.d_type))) }
        }
        return out
    }

    static func folders(in path: String) -> [String] {
        contents(of: path).filter(\.value).keys.sorted().map { join(path, $0) }
    }

    private static let scriptSuffixes: Set<String> = ["sh", "bash", "zsh", "fish", "py", "js", "mjs", "cjs", "ts", "rb", "pl"]
    private static func scripts(in folder: String) -> [String] {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return items.map { join(folder, $0) }.filter {
            isFile($0) && (FileManager.default.isExecutableFile(atPath: $0)
                || scriptSuffixes.contains(($0 as NSString).pathExtension.lowercased()))
        }
    }

    // MARK: - Environment

    /// The environment kept inside. Linux's list, and macOS's TMPDIR.
    private static let environmentKeep: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TERM", "COLORTERM", "LANG", "LANGUAGE", "TZ", "HOSTNAME",
        "EDITOR", "VISUAL", "PAGER", "MANPAGER", "LESS", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME",
        "XDG_STATE_HOME", "XDG_DATA_DIRS", "XDG_CONFIG_DIRS", "NVM_DIR", "BUN_INSTALL", "CARGO_HOME", "RUSTUP_HOME",
        "PNPM_HOME", "VOLTA_HOME", "GOPATH", "GOROOT", "PYENV_ROOT", "JAVA_HOME", "MISE_DATA_DIR", "MISE_CONFIG_DIR",
        "MISE_SHELL", "ZDOTDIR", "STARSHIP_CONFIG", "TMPDIR",
    ]
    private static let environmentKeepPrefixes = ["LC_", "CORTLAND_", "TERM_PROGRAM"]
    private static let environmentNeverKeep: Set<String> = ["CORTLAND_DAEMON_SOCKET", "CORTLAND_DAEMON_BIN"]

    /// Set inside. With a certificate file of its own, Codex (0.180.0) doesn't use
    /// SecureTransport, which can't work here (`keychainServices`).
    public static let environmentToSet = ["CODEX_CA_CERTIFICATE": "/etc/ssl/cert.pem"]

    /// Which of `names` to unset inside, so tokens in the environment stay out.
    /// `keep` (`[sandbox] env`) adds to the ones kept.
    public static func environmentToUnset(_ names: [String], keep: [String] = []) -> [String] {
        let kept = environmentKeep.union(keep)
        return Set(names).filter { name in
            if name.isEmpty { return false }
            if environmentNeverKeep.contains(name) { return true }
            return !kept.contains(name) && !environmentKeepPrefixes.contains { name.hasPrefix($0) }
        }.sorted()
    }
}

/// `[sandbox]`, read by the app and cortlandd alike.
public struct SandboxConfig: Codable, Equatable, Sendable {
    /// New panes start sandboxed.
    public var enabled = false
    /// Agent edits inside a sandboxed pane's workspace need no review.
    public var autoApprove = true
    public var allowNetwork = true
    /// The only hosts it can reach with the network on (`AllowedHosts`). Nil: any.
    public var allowHosts: [String]?
    public var extraReadWrite: [String] = []
    public var extraReadOnly: [String] = []
    /// Environment variables passed in beyond the allowlist.
    public var env: [String] = []
    /// `[[sandbox.profile]]`. Nil when there are none, so none are written.
    public var profiles: [Profile]?

    /// Settings for workspaces under `path`: a repository, so its worktrees too.
    public struct Profile: Codable, Equatable, Sendable {
        public var path: String
        public var extraReadWrite: [String]
        public var extraReadOnly: [String]
        public var env: [String]
        public var allowNetwork: Bool
        public var allowHosts: [String]?

        enum CodingKeys: String, CodingKey {
            case path, env
            case extraReadWrite = "extra_rw"
            case extraReadOnly = "extra_ro"
            case allowNetwork = "allow_network"
            case allowHosts = "allow_hosts"
        }

        public init(path: String, extraReadWrite: [String] = [], extraReadOnly: [String] = [], env: [String] = [],
                    allowNetwork: Bool = true, allowHosts: [String]? = nil) {
            self.path = path
            self.extraReadWrite = extraReadWrite
            self.extraReadOnly = extraReadOnly
            self.env = env
            self.allowNetwork = allowNetwork
            self.allowHosts = allowHosts
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(path: c.configValue(String.self, forKey: .path) ?? "",
                      extraReadWrite: c.configValue([String].self, forKey: .extraReadWrite) ?? [],
                      extraReadOnly: c.configValue([String].self, forKey: .extraReadOnly) ?? [],
                      env: c.configValue([String].self, forKey: .env) ?? [],
                      allowNetwork: c.configValue(Bool.self, forKey: .allowNetwork) ?? true,
                      allowHosts: c.hostList(forKey: .allowHosts))
        }
    }

    /// The first `[[sandbox.profile]]` whose path holds the workspace, or the
    /// repository it's a linked worktree of.
    public func profile(workspaceRoot: String, home: String) -> Profile? {
        let workspace = Sandbox.realPath(workspaceRoot)
        let common = Sandbox.gitCommonDir(workspaceRoot: workspace)
        return profiles?.first { profile in
            let path = profile.path.trimmingCharacters(in: .whitespaces)
            let full = path == "~" || path.hasPrefix("~/") ? home + path.dropFirst() : path
            guard full.hasPrefix("/") else { return false }
            let root = Sandbox.realPath(full)
            return Sandbox.isWithin(workspace, root) || common.map { Sandbox.isWithin($0, root) } == true
        }
    }

    /// The hosts a workspace's panes are limited to: both lists, or the only one
    /// there is. Nil: any host.
    public func hosts(with profile: Profile?) -> [String]? {
        guard let own = profile?.allowHosts else { return allowHosts }
        let all = allowHosts ?? []
        return all + own.filter { !all.contains($0) }
    }

    enum CodingKeys: String, CodingKey {
        case enabled, env
        case autoApprove = "auto_approve"
        case allowNetwork = "allow_network"
        case allowHosts = "allow_hosts"
        case extraReadWrite = "extra_rw"
        case extraReadOnly = "extra_ro"
        case profiles = "profile"
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.configValue(Bool.self, forKey: .enabled) ?? enabled
        autoApprove = c.configValue(Bool.self, forKey: .autoApprove) ?? autoApprove
        allowNetwork = c.configValue(Bool.self, forKey: .allowNetwork) ?? allowNetwork
        allowHosts = c.hostList(forKey: .allowHosts)
        extraReadWrite = c.configValue([String].self, forKey: .extraReadWrite) ?? extraReadWrite
        extraReadOnly = c.configValue([String].self, forKey: .extraReadOnly) ?? extraReadOnly
        env = c.configValue([String].self, forKey: .env) ?? env
        profiles = c.configSection([Profile].self, forKey: .profiles, expected: "an array of tables")
    }
}

private extension KeyedDecodingContainer {
    /// Nil only without the key. Whatever else is there limits the pane: one host
    /// needs no list, and a value that can't be read allows nothing.
    func hostList(forKey key: Key) -> [String]? {
        guard contains(key) else { return nil }
        let entries = (try? decode(String.self, forKey: key)).map { [$0] } ?? configValue([String].self, forKey: key) ?? []
        return entries.reduce(into: []) { list, entry in
            let entry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            if !entry.isEmpty, !list.contains(entry) { list.append(entry) }
        }
    }
}
