import CortlandDaemonProtocol
import CortlandProof
import Darwin
import Foundation

/// Shared launch-spec builder for both windowed panes (`TerminalViewController`)
/// and windowless panes (`cortlandd`). Both paths call `PaneLaunch.build(_:)`
/// so environment, shims, approval mode, and agent flags cannot drift.
public enum PaneLaunch {
    public static let termProgram = "Cortland"

    public static let workerLaunchScript =
        #"[ -n "$CORTLAND_SHIM_DIR" ] && PATH="$CORTLAND_SHIM_DIR:$PATH"; "#
        + #"[ -n "$CORTLAND_SANDBOX_SHIM_DIR" ] && PATH="$CORTLAND_SANDBOX_SHIM_DIR:$PATH"; exec "$@""#

    public static let activeApprovalReviewerEnvVar = "CORTLAND_APPROVAL_REVIEWER"
    public static let userReviewer = "user"
    public static let autoReviewReviewer = "auto_review"

    /// The mode that asks, whatever `defaultMode` Claude's own settings have.
    private static let claudeAskMode = "default"
    private static let claudeAutoApproveMode = "acceptEdits"
    private static let claudeAutoPermissionMode = "auto"
    private static let claudeBypassMode = "bypassPermissions"

    public struct Request: Sendable {
        public var paneID: String
        public var shell: String
        /// `[shell] args`, for a pane with no command.
        public var shellArguments: [String]
        /// `[shell] integration`.
        public var shellIntegration: Bool
        public var startDirectory: String?
        public var homeDirectory: String
        public var command: [String]?
        public var baseEnvironment: [String]
        public var extraEnvironment: [String]
        public var socketPath: String
        public var termProgramVersion: String?
        public var approvalMode: ApprovalMode
        public var approvalModeFilePath: String
        public var shimDirectoryPath: String
        /// Nil: the program runs unsandboxed.
        public var sandbox: SandboxRequest?

        public init(
            paneID: String,
            shell: String = PaneLaunch.defaultLoginShell(),
            shellArguments: [String] = [],
            shellIntegration: Bool = true,
            startDirectory: String? = nil,
            homeDirectory: String = NSHomeDirectory(),
            command: [String]? = nil,
            baseEnvironment: [String] = [],
            extraEnvironment: [String] = [],
            socketPath: String,
            termProgramVersion: String? = nil,
            approvalMode: ApprovalMode = .ask,
            approvalModeFilePath: String = PaneLaunch.defaultApprovalModeFilePath(),
            shimDirectoryPath: String = PaneLaunch.defaultShimDirectoryPath(),
            sandbox: SandboxRequest? = nil
        ) {
            self.paneID = paneID
            self.shell = shell
            self.shellArguments = shellArguments
            self.shellIntegration = shellIntegration
            self.startDirectory = startDirectory
            self.homeDirectory = homeDirectory
            self.command = command
            self.baseEnvironment = baseEnvironment
            self.extraEnvironment = extraEnvironment
            self.socketPath = socketPath
            self.termProgramVersion = termProgramVersion
            self.approvalMode = approvalMode
            self.approvalModeFilePath = approvalModeFilePath
            self.shimDirectoryPath = shimDirectoryPath
            self.sandbox = sandbox
        }
    }

    /// Runs the pane's program in Cortland's sandbox (`Sandbox`).
    public struct SandboxRequest: Sendable {
        /// `[sandbox]`, with its profiles.
        public var config: SandboxConfig
        /// Nil: `[sandbox] allow_network`. A matching profile can still turn it off.
        public var allowNetwork: Bool?
        /// cortlandd's PTY socket, which the program can't reach.
        public var daemonSocketPath: String
        /// The sandbox this one never exceeds: this workspace, whatever folder
        /// it starts in, and no network, hosts or git config it doesn't have. Its
        /// root has every link followed.
        public var within: SandboxState?
        /// Beside `[sandbox]` extra_rw and extra_ro, for this pane only.
        public var extraReadWrite: [String]
        public var extraReadOnly: [String]

        /// `within`'s workspace. Nil when it's a link by now: a pane in the
        /// folder above could have put it there, to have what it points to opened.
        var workspaceWithin: String? { within?.workspace.flatMap { Sandbox.realPath($0) == $0 ? $0 : nil } }

        public init(config: SandboxConfig, allowNetwork: Bool? = nil, daemonSocketPath: String, within: SandboxState? = nil,
                    extraReadWrite: [String] = [], extraReadOnly: [String] = []) {
            self.config = config
            self.allowNetwork = allowNetwork
            self.daemonSocketPath = daemonSocketPath
            self.within = within
            self.extraReadWrite = extraReadWrite
            self.extraReadOnly = extraReadOnly
        }
    }

    /// How a pane is sandboxed. Its session's `meta` records it, under the
    /// Linux app's names.
    public struct SandboxState: Codable, Equatable, Sendable {
        /// The workspace; "" when there's none to write (a pane in the home folder).
        public var root: String
        public var allowNetwork: Bool
        /// The only hosts it can reach (`AllowedHosts`). Nil: any, or it's offline.
        public var hosts: [String]?
        /// The workspace is a repository whose git config the program can't write.
        public var gitConfigProtected: Bool
        /// What it can read and write, for its checks to run the same way
        /// (`Verify.Confinement`). They're kept because they can't be worked
        /// out again later: the config and the repositories in the workspace
        /// may have changed.
        public var rules: [Sandbox.Rule]

        /// `root`, or nil when there's none.
        public var workspace: String? { root.isEmpty ? nil : root }

        /// `network_mode` in `pane_sandbox_info`, under the Linux app's names.
        public var networkMode: String { !allowNetwork ? "offline" : hosts == nil ? "open" : "listed" }

        public init(root: String, allowNetwork: Bool, hosts: [String]? = nil, gitConfigProtected: Bool, rules: [Sandbox.Rule] = []) {
            self.root = root
            self.allowNetwork = allowNetwork
            self.hosts = allowNetwork ? hosts : nil
            self.gitConfigProtected = gitConfigProtected
            self.rules = rules
        }

        /// A window's saved pane from before `rules` or `hosts` has none.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(root: try c.decode(String.self, forKey: .root),
                      allowNetwork: try c.decode(Bool.self, forKey: .allowNetwork),
                      hosts: try c.decodeIfPresent([String].self, forKey: .hosts),
                      gitConfigProtected: try c.decode(Bool.self, forKey: .gitConfigProtected),
                      rules: try c.decodeIfPresent([Sandbox.Rule].self, forKey: .rules) ?? [])
        }

        /// Nil when `meta` is an unsandboxed session's.
        public init?(meta: [String: JSONValue]) {
            guard meta["sandbox"]?.boolValue == true else { return nil }
            self.init(root: meta["sandboxRoot"]?.stringValue ?? "",
                      allowNetwork: meta["sandboxAllowNetwork"]?.boolValue ?? false,
                      hosts: meta["sandboxHosts"].map { ($0.arrayValue ?? []).compactMap(\.stringValue) },
                      gitConfigProtected: meta["sandboxGitConfigProtected"]?.boolValue ?? false,
                      rules: (meta["sandboxRules"]?.arrayValue ?? []).compactMap { rule in
                          guard let path = rule.objectValue?["path"]?.stringValue,
                                let mode = (rule.objectValue?["mode"]?.stringValue).flatMap(Sandbox.Mode.init(rawValue:))
                          else { return nil }
                          return Sandbox.Rule(path: path, mode: mode)
                      })
        }
    }

    public struct Plan: Equatable, Sendable {
        public let executable: String
        public let args: [String]
        public let execName: String
        public let environment: [String]
        public let workingDirectory: String
        public let injectedCommand: [String]?
        /// How it's sandboxed; nil when it isn't.
        public var sandbox: SandboxState?
        /// The proxy cortlandd opens for it, when it's limited to listed hosts
        /// (`Sandbox.ProxyAccess.name`).
        public var proxyName: String?
        /// The rules it's sandboxed by, for `pane sandbox-info`.
        public var sandboxRules: [Sandbox.Rule] { sandbox?.rules ?? [] }

        /// What the session's `meta` says of the sandbox; empty without one.
        public var sandboxMeta: [String: JSONValue] {
            guard let sandbox else { return [:] }
            var meta: [String: JSONValue] = [
                "sandbox": .bool(true),
                "sandboxRoot": .string(sandbox.root),
                "sandboxAllowNetwork": .bool(sandbox.allowNetwork),
                "sandboxGitConfigProtected": .bool(sandbox.gitConfigProtected),
                "sandboxRules": .array(sandboxRules.map {
                    .object(["path": .string($0.path), "mode": .string($0.mode.rawValue)])
                }),
            ]
            if let hosts = sandbox.hosts { meta["sandboxHosts"] = .array(hosts.map(JSONValue.string)) }
            if let proxyName { meta["sandboxProxyName"] = .string(proxyName) }
            return meta
        }
    }

    public static func defaultLoginShell() -> String {
        let bufsize = sysconf(_SC_GETPW_R_SIZE_MAX)
        let size = bufsize > 0 ? bufsize : 1024
        var pwd = passwd()
        var buffer = [CChar](repeating: 0, count: size)
        var result: UnsafeMutablePointer<passwd>?
        if getpwuid_r(getuid(), &pwd, &buffer, size, &result) == 0,
           result != nil,
           let shell = pwd.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty { return path }
        }
        if let envShell = ProcessInfo.processInfo.environment["SHELL"], !envShell.isEmpty {
            return envShell
        }
        return "/bin/zsh"
    }

    /// The shell and arguments `[shell] program` and `args` give a new pane.
    /// With no program that's `loginShell`. A program that isn't an executable
    /// file is `loginShell` too, so there's always a terminal: `log` says so,
    /// and the arguments go, since another shell may refuse to start with them.
    public static func configuredShell(
        program: String,
        arguments: [String],
        loginShell: String,
        home: String,
        log: (String) -> Void
    ) -> (path: String, arguments: [String]) {
        guard !program.isEmpty else { return (loginShell, arguments) }
        let path = expandingHome(program, home: home)
        var isDirectory: ObjCBool = false
        if path.hasPrefix("/"),
           FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
           FileManager.default.isExecutableFile(atPath: path) {
            return (path, arguments)
        }
        log("[shell] program \"\(program)\" isn't an executable file; using the login shell, \(loginShell), without [shell] args")
        return (loginShell, [])
    }

    /// The folder `[shell] default_cwd` names, or `home` when it isn't there.
    public static func configuredDirectory(_ directory: String, home: String) -> String {
        let path = expandingHome(directory, home: home)
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return home }
        return path
    }

    private static func expandingHome(_ path: String, home: String) -> String {
        path == "~" || path.hasPrefix("~/") ? home + path.dropFirst() : path
    }

    public static func defaultApprovalModeFilePath(home: String = NSHomeDirectory()) -> String {
        (home as NSString).appendingPathComponent(".config/cortland/approval-mode")
    }

    /// The file a sandboxed pane reads its mode from, beside the other panes'.
    public static func sandboxApprovalModeFilePath(beside path: String) -> String {
        path.isEmpty ? "" : path + "-sandbox"
    }

    /// Writes the mode both files hold: sandboxed panes' is raised by `[sandbox] auto_approve`.
    /// Each is written whether or not the other can be, so neither keeps an old, wider mode.
    public static func persistApprovalModes(_ mode: ApprovalMode, sandboxAutoApprove: Bool, to url: URL) throws {
        let ordinary = Result { try persistApprovalMode(mode, to: url) }
        try persistApprovalMode(sandboxApprovalMode(mode, autoApprove: sandboxAutoApprove),
                                to: URL(fileURLWithPath: sandboxApprovalModeFilePath(beside: url.path)))
        try ordinary.get()
    }

    public static func defaultShimDirectoryPath(home: String = NSHomeDirectory()) -> String {
        (home as NSString).appendingPathComponent(".config/cortland/shims")
    }

    /// The shims only sandboxed panes and their checks have on PATH: `swift`,
    /// whose own sandbox can't start inside Cortland's, and `open`, which gives
    /// web links to Cortland.
    public static func sandboxShimDirectoryPath(home: String) -> String {
        (home as NSString).appendingPathComponent(".config/cortland/sandbox-shims")
    }

    /// Writes `mode` atomically to `url` with fail-closed semantics: removes a
    /// symlink or downgrades an existing file to `ask` before atomic replacement
    /// so a failed write can never leave a stale permissive mode behind.
    public static func persistApprovalMode(_ mode: ApprovalMode, to url: URL) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        if fileManager.fileExists(atPath: url.path) {
            let isSymlink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
            if isSymlink {
                try fileManager.removeItem(at: url)
            } else {
                let askData = Data((ApprovalMode.ask.rawValue + "\n").utf8)
                do {
                    try askData.write(to: url)
                    try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                } catch {
                    try fileManager.removeItem(at: url)
                }
            }
        }

        let data = Data((mode.rawValue + "\n").utf8)
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).new")
        do {
            try data.write(to: temp, options: .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            guard rename(temp.path, url.path) == 0 else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(errno),
                    userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
                )
            }
        } catch {
            try? fileManager.removeItem(at: temp)
            throw error
        }
    }

    /// Effective Cortland approval level (ask/auto/review/bypass):
    /// the persistent `[approval]` mode, with the per-session toggle forcing at
    /// least "auto" and never downgrading "review" or "bypass".
    public static func effectiveApprovalMode(configMode: String, sessionAutoApprove: Bool) -> ApprovalMode {
        let parsed = ApprovalMode(configValue: configMode)
        if parsed == .bypass || parsed == .review { return parsed }
        if sessionAutoApprove { return .auto }
        return parsed
    }

    /// A sandboxed pane's mode: `[sandbox] auto_approve` raises "ask" to "auto",
    /// as the Linux app does.
    public static func sandboxApprovalMode(_ mode: ApprovalMode, autoApprove: Bool) -> ApprovalMode {
        mode == .ask && autoApprove ? .auto : mode
    }

    // MARK: - Per-agent approval flags

    public static func claudeMode(forApprovalMode mode: String) -> String {
        switch ApprovalMode(configValue: mode) {
        case .ask: return claudeAskMode
        case .auto: return claudeAutoApproveMode
        case .review: return claudeAutoPermissionMode
        case .bypass: return claudeBypassMode
        }
    }

    public static func claudePermissionMode(forApprovalMode mode: String) -> String {
        let target = claudeMode(forApprovalMode: mode)
        if target == claudeBypassMode, managedClaudeBypassDisabled() {
            return claudeAutoApproveMode
        }
        return target
    }

    private static func managedClaudeBypassDisabled() -> Bool {
        let url = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let permissions = parsed["permissions"] as? [String: Any] else {
            return false
        }
        return (permissions["disableBypassPermissionsMode"] as? String) == "disable"
    }

    /// - Parameter sandboxed: the pane is in Cortland's sandbox, where Codex's
    ///   own can't start, so the modes that let it write do without theirs.
    public static func codexApprovalFlags(forApprovalMode mode: String, sandboxed: Bool = false) -> [String] {
        let writable = sandboxed ? "danger-full-access" : "workspace-write"
        switch ApprovalMode(configValue: mode) {
        case .ask:
            return ["--sandbox", "read-only", "--ask-for-approval", "on-request", "-c", "approvals_reviewer=user"]
        case .auto:
            return ["--sandbox", writable, "--ask-for-approval", "on-request", "-c", "approvals_reviewer=user"]
        case .review:
            return ["--sandbox", writable, "--ask-for-approval", "on-request", "-c", "approvals_reviewer=auto_review"]
        case .bypass:
            return ["--sandbox", "danger-full-access", "--ask-for-approval", "never"]
        }
    }

    public static let codexApprovalFlagNames: Set<String> = [
        "--sandbox", "-s", "--ask-for-approval", "-a",
        "--full-auto", "--yolo", "--dangerously-bypass-approvals-and-sandbox",
    ]

    public static func isCodexApprovalOverride(_ argument: String) -> Bool {
        codexApprovalFlagNames.contains(argument)
            || argument.hasPrefix("--sandbox=")
            || argument.hasPrefix("--ask-for-approval=")
            || argument.hasPrefix("-s=")
            || argument.hasPrefix("-a=")
    }

    public static func commandContainsCodexReviewerOverride(_ command: [String]) -> Bool {
        var previous: String?
        for argument in command {
            if argument.hasPrefix("-c=approvals_reviewer=")
                || argument.hasPrefix("--config=approvals_reviewer=") {
                return true
            }
            if (previous == "-c" || previous == "--config")
                && argument.hasPrefix("approvals_reviewer=") {
                return true
            }
            previous = argument
        }
        return false
    }

    public static func codexApprovalReviewer(command: [String], flags: [String]) -> String? {
        guard !flags.isEmpty,
              let program = command.first,
              URL(fileURLWithPath: program).lastPathComponent == "codex",
              !command.contains(where: isCodexApprovalOverride),
              !commandContainsCodexReviewerOverride(command)
        else { return nil }
        let autoReview = "approvals_reviewer=\(autoReviewReviewer)"
        return flags.contains(autoReview) ? autoReviewReviewer : userReviewer
    }

    public static func agyApprovalFlags(forApprovalMode mode: String) -> [String] {
        switch ApprovalMode(configValue: mode) {
        case .ask: return ["--settings", #"{"agentMode":""}"#]
        case .auto: return ["--mode", "accept-edits"]
        case .review: return ["--mode", "auto"]
        case .bypass: return ["--dangerously-skip-permissions"]
        }
    }

    public static func isAgyApprovalOverride(_ argument: String) -> Bool {
        argument == "--mode" || argument.hasPrefix("--mode=")
            || argument == "--settings" || argument.hasPrefix("--settings=")
            || argument == "--dangerously-skip-permissions"
    }

    public static func applyingAgyApprovalFlags(_ command: [String], flags: [String]) -> [String] {
        guard !flags.isEmpty,
              let program = command.first,
              URL(fileURLWithPath: program).lastPathComponent == "agy",
              !command.contains(where: isAgyApprovalOverride)
        else { return command }
        return [program] + flags + command.dropFirst()
    }

    /// In a sandboxed pane, agy uses its workspace's folder, as Cortland's `agy`
    /// wrapper has it do: for one started by its path too.
    static func applyingAgyFolder(_ command: [String], folder: String?) -> [String] {
        guard let folder, let program = command.first, URL(fileURLWithPath: program).lastPathComponent == "agy",
              !command.contains(where: { $0 == "--gemini_dir" || $0.hasPrefix("--gemini_dir=") }) else { return command }
        return [program, "--gemini_dir=" + folder, "--no-server"] + command.dropFirst()
    }

    /// Claude's background session commands. After a flag they aren't commands:
    /// Claude takes them as the prompt of a new conversation.
    private static let claudeBackgroundCommands: Set<String> = ["attach", "logs", "stop", "kill", "rm", "respawn"]

    public static func applyingClaudePermissionMode(_ command: [String], mode: String) -> [String] {
        guard let program = command.first,
              URL(fileURLWithPath: program).lastPathComponent == "claude",
              !(command.count > 1 && claudeBackgroundCommands.contains(command[1])),
              !command.contains(where: { $0 == "--permission-mode" || $0.hasPrefix("--permission-mode=") })
        else { return command }
        return [program, "--permission-mode", mode] + command.dropFirst()
    }

    public static func applyingCodexApprovalFlags(_ command: [String], flags: [String]) -> [String] {
        guard codexApprovalReviewer(command: command, flags: flags) != nil,
              let program = command.first else { return command }
        return [program] + flags + command.dropFirst()
    }

    /// Builds the complete launch plan for a terminal or worker pane.
    public static func build(_ request: Request) -> Plan {
        let shell = request.shell.isEmpty ? defaultLoginShell() : request.shell
        let shellIdiom = "-" + (shell as NSString).lastPathComponent
        let integration = integration(of: shell, for: request)

        var requestedDirectory = request.startDirectory ?? request.homeDirectory
        if let sandbox = request.sandbox, sandbox.within != nil {
            // Checked when it was asked for, but its caller may have changed it since.
            let real = Sandbox.realPath(requestedDirectory)
            let workspace = sandbox.workspaceWithin
            if let workspace, Sandbox.isFolder(real), Sandbox.isWithin(real, workspace) {
                requestedDirectory = real
            } else {
                requestedDirectory = workspace ?? request.homeDirectory
            }
        }
        var isDirectory: ObjCBool = false
        let workingDirectory: String
        if FileManager.default.fileExists(atPath: requestedDirectory, isDirectory: &isDirectory),
           isDirectory.boolValue {
            workingDirectory = requestedDirectory
        } else {
            workingDirectory = request.homeDirectory
        }

        let managedKeys: Set<String> = [
            "TERM_PROGRAM",
            "TERM_PROGRAM_VERSION",
            "CORTLAND_ENV",
            "CORTLAND_PANE_ID",
            "CORTLAND_SOCKET_PATH",
            "CORTLAND_APPROVAL_MODE",
            "CORTLAND_APPROVAL_MODE_FILE",
            "CORTLAND_SHIM_DIR",
            ProofFolder.environmentKey,
            activeApprovalReviewerEnvVar,
            // One inherited would be another pane's.
            "CORTLAND_SANDBOX",
            "CORTLAND_SANDBOX_ROOT",
            Sandbox.agyFolderVariable,
            "CORTLAND_SANDBOX_SHIM_DIR",
        ]

        var environment = request.baseEnvironment.filter { entry in
            guard let eq = entry.firstIndex(of: "=") else { return false }
            let key = String(entry[..<eq])
            return !managedKeys.contains(key)
        }
        let sandbox = request.sandbox.map { preparedSandbox($0, for: request, integrated: integration != nil, in: workingDirectory, environment: &environment) }
        if !environment.contains(where: { $0.hasPrefix("TERM=") }) {
            environment.append("TERM=xterm-256color")
        }
        if !environment.contains(where: { $0.hasPrefix("COLORTERM=") }) {
            environment.append("COLORTERM=truecolor")
        }

        for extra in request.extraEnvironment {
            guard let eq = extra.firstIndex(of: "=") else { continue }
            let key = String(extra[..<eq])
            environment.removeAll { $0.hasPrefix(key + "=") }
            environment.append(extra)
        }

        environment.append("TERM_PROGRAM=\(termProgram)")
        environment.append("CORTLAND_ENV=1")
        environment.append("CORTLAND_PANE_ID=\(request.paneID.lowercased())")
        environment.append("CORTLAND_SOCKET_PATH=\(request.socketPath)")
        if let version = request.termProgramVersion, !version.isEmpty {
            environment.append("TERM_PROGRAM_VERSION=\(version)")
        }
        // Fail closed if the live mode file is missing or unreadable.
        environment.append("CORTLAND_APPROVAL_MODE=ask")
        let modeFile = request.sandbox == nil
            ? request.approvalModeFilePath : sandboxApprovalModeFilePath(beside: request.approvalModeFilePath)
        environment.append("CORTLAND_APPROVAL_MODE_FILE=\(modeFile)")
        environment.append("CORTLAND_SHIM_DIR=\(request.shimDirectoryPath)")
        if let folder = ProofFolder.path(paneID: request.paneID) {
            try? FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            environment.append("\(ProofFolder.environmentKey)=\(folder)")
        }

        let modeStr = sandboxApprovalMode(
            request.approvalMode, autoApprove: request.sandbox?.config.autoApprove ?? false
        ).rawValue
        let claudeMode = claudePermissionMode(forApprovalMode: modeStr)
        let codexFlags = codexApprovalFlags(forApprovalMode: modeStr, sandboxed: request.sandbox != nil)
        let agyFlags = agyApprovalFlags(forApprovalMode: modeStr)

        if let reviewer = codexApprovalReviewer(command: request.command ?? [], flags: codexFlags) {
            environment.append("\(activeApprovalReviewerEnvVar)=\(reviewer)")
        }

        if let command = request.command, !command.isEmpty {
            let injected = applyingAgyFolder(applyingAgyApprovalFlags(
                applyingCodexApprovalFlags(
                    applyingClaudePermissionMode(command, mode: claudeMode),
                    flags: codexFlags
                ),
                flags: agyFlags
            ), folder: sandbox.flatMap { Sandbox.agyEnvironment(in: $0.state.rules)[Sandbox.agyFolderVariable] })
            return sandboxed(Plan(
                executable: shell,
                args: ["-i", "-c", workerLaunchScript, shellIdiom] + injected,
                execName: shellIdiom,
                environment: environment,
                workingDirectory: workingDirectory,
                injectedCommand: injected
            ), in: sandbox, home: request.homeDirectory)
        } else {
            var args = request.shellArguments, execName = shellIdiom, login = true
            switch integration {
            case .zsh(let folder):
                // The .zshenv there puts the person's own back.
                let theirs = environment.last { $0.hasPrefix("ZDOTDIR=") }?.dropFirst("ZDOTDIR=".count) ?? ""
                environment.removeAll { $0.hasPrefix("ZDOTDIR=") || $0.hasPrefix("CORTLAND_USER_ZDOTDIR=") }
                environment += ["ZDOTDIR=\(folder)", "CORTLAND_USER_ZDOTDIR=\(theirs)"]
            case .bash(let file):
                // A login bash ignores --rcfile, or with -l doesn't start: the file reads what one would.
                args = ["--rcfile", file] + args.filter { $0 == "-i" }
                (execName, login) = ("bash", false)
            case nil: break
            }
            return sandboxed(Plan(
                executable: shell,
                args: args,
                execName: execName,
                environment: environment,
                workingDirectory: workingDirectory,
                injectedCommand: nil
            ), in: sandbox, home: request.homeDirectory, login: login)
        }
    }

    // MARK: - Shell integration

    public static func shellIntegrationDirectoryPath(home: String) -> String {
        (home as NSString).appendingPathComponent(".config/cortland/shell-integration")
    }

    /// How a shell loads the integration: zsh from a ZDOTDIR, bash from an --rcfile.
    private enum Integration { case zsh(folder: String), bash(file: String) }

    /// Nil when the pane's program starts without it: one with its own command,
    /// another shell, arguments that may not go with it, or a file of it missing.
    private static func integration(of shell: String, for request: Request) -> Integration? {
        guard request.shellIntegration, (request.command ?? []).isEmpty,
              request.shellArguments.allSatisfy(["-l", "--login", "-i"].contains) else { return nil }
        let folder = shellIntegrationDirectoryPath(home: request.homeDirectory)
        func has(_ files: String...) -> Bool {
            files.allSatisfy { FileManager.default.isReadableFile(atPath: folder + "/" + $0) }
        }
        switch (shell as NSString).lastPathComponent {
        case "zsh": return has("zsh/.zshenv", "cortland.zsh") ? .zsh(folder: folder + "/zsh") : nil
        case "bash": return has("bashrc", "cortland.bash") ? .bash(file: folder + "/bashrc") : nil
        default: return nil
        }
    }

    // MARK: - Sandbox

    public static let sandboxExec = "/usr/bin/sandbox-exec"
    /// Whether this Mac can sandbox anything.
    public static var canSandbox: Bool { FileManager.default.isExecutableFile(atPath: sandboxExec) }
    /// Shells that `-l` makes login shells, with other arguments after it.
    private static let shellsWithLoginFlag: Set<String> = ["sh", "bash", "zsh", "ksh", "dash", "fish", "nu"]

    /// Whether the person's own files load Cortland's `agy`, which gives it the
    /// workspace's folder. The commands Cortland starts have its shim instead.
    private static func loadsShellIntegration(home: String) -> Bool {
        [".zshrc", ".bashrc", ".bash_profile"].contains {
            (try? String(contentsOfFile: home + "/" + $0, encoding: .utf8))?.contains("cortland/shell-integration/") == true
        }
    }

    /// Nil for no project: the home folder or one holding it, which Sandbox doesn't open.
    private static func project(of sandbox: SandboxRequest, in directory: String, home: String) -> (root: String?, profile: SandboxConfig.Profile?) {
        let root = (sandbox.within.map { _ in sandbox.workspaceWithin } ?? ApprovalPolicy.projectRoot(from: directory, home: home))
            .map { Sandbox.realPath($0) }
        return (root, root.flatMap { sandbox.config.profile(workspaceRoot: $0, home: home) })
    }

    private static func options(
        _ sandbox: SandboxRequest, project: String?, profile: SandboxConfig.Profile?, home: String, directory: String, allowNetwork: Bool,
        proxy: Sandbox.ProxyAccess? = nil, temporaryDirectory: String, controlSocketPath: String
    ) -> Sandbox.Options {
        Sandbox.Options(
            workspaceRoot: project ?? home,
            allowNetwork: allowNetwork,
            extraReadWrite: sandbox.config.extraReadWrite + (profile?.extraReadWrite ?? []) + sandbox.extraReadWrite,
            extraReadOnly: sandbox.config.extraReadOnly + (profile?.extraReadOnly ?? []) + sandbox.extraReadOnly,
            home: home,
            temporaryDirectory: temporaryDirectory,
            controlSocketPath: controlSocketPath,
            daemonSocketPath: sandbox.daemonSocketPath,
            workingDirectory: directory,
            proxy: proxy
        )
    }

    /// The rules a new sandboxed pane in `directory` would start from, making nothing.
    public static func sandboxRules(config: SandboxConfig, directory: String, home: String) -> Sandbox {
        let request = SandboxRequest(config: config, daemonSocketPath: ""), (project, profile) = project(of: request, in: directory, home: home)
        return Sandbox(options(request, project: project, profile: profile, home: home, directory: directory, allowNetwork: true,
                               temporaryDirectory: NSTemporaryDirectory(), controlSocketPath: ""))
    }

    /// The sandbox for a tool that only reads, such as a formatter: it reads what a
    /// new sandboxed pane in `directory` could, and writes only to `folder`
    /// (`Sandbox.readOnly`). And what of `environment` the tool gets, as in a pane.
    public static func readOnlySandbox(
        config: SandboxConfig, directory: String, home: String, writing folder: String, environment: [String: String]
    ) -> (sandbox: Sandbox, environment: [String: String]) {
        let request = SandboxRequest(config: config, daemonSocketPath: ""), (project, profile) = project(of: request, in: directory, home: home)
        var options = options(request, project: project, profile: profile, home: home, directory: directory, allowNetwork: false,
                              temporaryDirectory: NSTemporaryDirectory(), controlSocketPath: "")
        options.findsNestedRepositories = false
        var environment = environment
        for name in Sandbox.environmentToUnset(Array(environment.keys), keep: config.env + (profile?.env ?? [])) { environment[name] = nil }
        environment["TMPDIR"] = folder
        return (Sandbox(options).readOnly(writing: folder), environment)
    }

    private typealias Prepared = (state: SandboxState, sandbox: Sandbox, proxy: Sandbox.ProxyAccess?, notice: String?)

    /// The sandbox a pane in `directory` gets. Takes what isn't on the allowlist
    /// out of `environment`, the pane's inherited one.
    private static func preparedSandbox(
        _ sandbox: SandboxRequest, for request: Request, integrated: Bool, in directory: String, environment: inout [String]
    ) -> Prepared {
        let home = request.homeDirectory
        let (project, profile) = project(of: sandbox, in: directory, home: home)

        func name(_ entry: String) -> String { String(entry.prefix { $0 != "=" }) }
        let dropped = Set(Sandbox.environmentToUnset(environment.map(name), keep: sandbox.config.env + (profile?.env ?? [])))
        environment.removeAll { dropped.contains(name($0)) }
        let temporary = environment.first { $0.hasPrefix("TMPDIR=/") }.map { String($0.dropFirst("TMPDIR=".count)) }

        let allowNetwork = (sandbox.allowNetwork ?? sandbox.config.allowNetwork) && profile?.allowNetwork != false
            && sandbox.within?.allowNetwork != false
        var hosts = allowNetwork ? sandbox.config.hosts(with: profile) : nil
        if allowNetwork, let most = sandbox.within?.hosts { hosts = AllowedHosts.atMost(hosts, most) }
        let proxy = hosts.map { _ in Sandbox.ProxyAccess(port: 0, name: Sandbox.ProxyAccess.newName()) }
        let options = options(sandbox, project: project, profile: profile, home: home, directory: directory, allowNetwork: allowNetwork,
                              proxy: proxy, temporaryDirectory: temporary ?? NSTemporaryDirectory(), controlSocketPath: request.socketPath)
        // Before its first use, agy's folder is missing, or empty as Cortland made it.
        let usesAgy = !Sandbox.contents(of: home + SandboxAgy.real).isEmpty || (request.command?.first as NSString?)?.lastPathComponent == "agy"
            || CodexRenewal.find("agy", ["PATH": environment.last { $0.hasPrefix("PATH=") }.map { String($0.dropFirst(5)) } ?? ""], home: home) != nil
        var (built, notice) = Sandbox.forPane(options, workspace: project, directory: directory, paneID: request.paneID, usesAgy: usesAgy)
        if (request.command ?? []).isEmpty, !Sandbox.agyEnvironment(in: built.describe()).isEmpty,
           usesAgy, !integrated, !loadsShellIntegration(home: home) {
            notice = [notice, "agy can't start when typed here without Cortland's shell integration, "
                + "which needs bash or zsh, and to be on in Preferences, under Terminal."]
                .compactMap { $0 }.joined(separator: "\n  ")
        }
        let problems = AllowedHosts.parse(hosts ?? []).errors
        if !problems.isEmpty {
            notice = [notice, "In allow_hosts in config.toml, these allow nothing: \(problems.joined(separator: "; "))."]
                .compactMap { $0 }.joined(separator: "\n  ")
        }
        let state = SandboxState(root: project ?? "", allowNetwork: allowNetwork, hosts: hosts,
                                 gitConfigProtected: project != nil && built.gitConfigProtected
                                     && sandbox.within?.gitConfigProtected != false,
                                 rules: built.describe())
        return (state, built, proxy, notice)
    }

    /// `plan`, run by sandbox-exec, which replaces itself with the program.
    /// - Parameter login: a shell starts as a login shell, as its "-zsh" says outside.
    private static func sandboxed(_ plan: Plan, in sandbox: Prepared?, home: String, login: Bool = true) -> Plan {
        guard let sandbox else { return plan }
        var environment = plan.environment
        for (key, value) in Sandbox.environmentToSet where !environment.contains(where: { $0.hasPrefix(key + "=") }) {
            environment.append("\(key)=\(value)")
        }
        // Not when the person has a folder of their own (`[sandbox] env`).
        if !environment.contains(where: { $0.hasPrefix("CLAUDE_CONFIG_DIR=") }) {
            for (key, value) in Sandbox.claudeEnvironment(in: sandbox.state.rules) { environment.append("\(key)=\(value)") }
        }
        if !environment.contains(where: { $0.hasPrefix("PI_CODING_AGENT_DIR=") }) {
            for (key, value) in Sandbox.piEnvironment(in: sandbox.state.rules) { environment.append("\(key)=\(value)") }
        }
        if !environment.contains(where: { $0.hasPrefix("CODEX_HOME=") }) {
            for (key, value) in Sandbox.codexEnvironment(in: sandbox.state.rules) { environment.append("\(key)=\(value)") }
        }
        for (key, value) in Sandbox.agyEnvironment(in: sandbox.state.rules) { environment.append("\(key)=\(value)") }
        for (key, value) in sandbox.proxy?.environment ?? [:] {
            environment.removeAll { $0.hasPrefix(key + "=") }
            environment.append("\(key)=\(value)")
        }
        environment.append("CORTLAND_SANDBOX=1")
        environment.append("CORTLAND_SANDBOX_ROOT=\(sandbox.state.root)")
        // A login shell's startup files put the system's folders first again:
        // shell integration and `workerLaunchScript` put this before them.
        let shims = sandboxShimDirectoryPath(home: home)
        environment.append("CORTLAND_SANDBOX_SHIM_DIR=\(shims)")
        // Not when the person passes in their own (`[sandbox] env`).
        if !environment.contains(where: { $0.hasPrefix("BROWSER=") }) { environment.append("BROWSER=\(shims)/open") }
        environment = environment.map { $0.hasPrefix("PATH=") ? "PATH=\(shims):\($0.dropFirst(5))" : $0 }
        // sandbox-exec names the program by its path, so "-zsh" can't say it's a login shell.
        let login = login && shellsWithLoginFlag.contains((plan.executable as NSString).lastPathComponent) ? ["-l"] : []
        // Printed in the pane, before its program starts.
        let say = sandbox.notice.map { ["/bin/sh", "-c", #"printf '\n  %s\n\n' "$0"; exec "$@""#, $0] } ?? []
        return Plan(
            executable: sandboxExec,
            args: ["-p", sandbox.sandbox.profile] + say + [plan.executable] + login + plan.args,
            execName: (sandboxExec as NSString).lastPathComponent,
            environment: environment,
            workingDirectory: plan.workingDirectory,
            injectedCommand: plan.injectedCommand,
            sandbox: sandbox.state,
            proxyName: sandbox.proxy?.name
        )
    }
}
