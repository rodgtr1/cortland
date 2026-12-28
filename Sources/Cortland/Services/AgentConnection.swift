import Foundation

/// What Cortland can see of one agent without running anything, for first-run
/// setup, Preferences > Agents and `cortland doctor`. Three separate facts:
/// the command on PATH, the settings folder, and Cortland's hooks in it. None
/// of them says anything about sign-in. Mirrors Linux's AgentInstaller
/// (onPath, detected, installed, skillsInstalled, status, guidance).
nonisolated enum AgentConnection {
    typealias AgentID = AgentIntegrationInstaller.AgentID

    /// Linux's status() values.
    enum State: String, Equatable {
        /// No command on PATH, no settings folder.
        case missing
        /// Command on PATH, no settings folder yet.
        case neverLaunched
        /// Command and settings folder, no hooks.
        case ready
        /// Command on PATH and hooks installed.
        case connected
        /// Settings folder (or hooks) but no command on PATH.
        case stale
    }

    struct Facts: Equatable {
        var agent: AgentID
        /// Where the command is, or nil. Looked up, never run.
        var executable: String?
        /// The settings folder exists (what Install needs).
        var detected: Bool
        /// Cortland's hooks are in the agent's settings.
        var installed: Bool
        /// The skills Cortland installs that aren't there, by folder name.
        /// Only meaningful once the hooks are in.
        var missingSkills: [String]

        var onPath: Bool { executable != nil }
        var skillsInstalled: Bool { missingSkills.isEmpty }

        var state: State {
            if !onPath { return detected || installed ? .stale : .missing }
            if installed { return .connected }
            return detected ? .ready : .neverLaunched
        }
    }

    /// The command the agent is started with.
    static func command(_ agent: AgentID) -> String {
        switch agent {
        case .claude: return "claude"
        case .codex: return "codex"
        case .pi: return "pi"
        case .agy: return "agy"
        }
    }

    /// The folder `detected` looks for, as "~/…" for display.
    static func configDirectory(_ agent: AgentID) -> String {
        switch agent {
        case .claude: return "~/.claude"
        case .codex: return "~/.codex"
        case .pi: return "~/.pi"
        // ~/.gemini alone could be the retired Gemini CLI, which agy doesn't read.
        case .agy: return "~/.gemini/antigravity-cli"
        }
    }

    /// The folders searched for an agent's command: the app's PATH, then where
    /// CLIs usually are (an app started from Finder has a bare PATH). Nothing
    /// is run to find a login shell's PATH.
    static func defaultSearchPath(
        home: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for extra in [home.path + "/.local/share/mise/shims", home.path + "/.local/bin",
                      "/opt/homebrew/bin", "/usr/local/bin"] where !dirs.contains(extra) {
            dirs.append(extra)
        }
        return dirs
    }

    /// The skills an integration installs: cortland-panes and cortland-queue,
    /// delegate when `[skills] delegate` is on, and second-opinion when
    /// `[skills] second-opinion` is.
    static func expectedSkills(delegateEnabled: Bool, secondOpinionEnabled: Bool = true) -> [String] {
        var names = [InstalledSkillRefresher.skillName, InstalledSkillRefresher.queueSkillName]
        if delegateEnabled { names.append(InstalledSkillRefresher.delegateSkillName) }
        if secondOpinionEnabled { names.append(InstalledSkillRefresher.secondOpinionSkillName) }
        return names
    }

    static func facts(
        _ agent: AgentID,
        home: URL = AgentIntegrationInstaller.home,
        searchPath: [String]? = nil,
        delegateEnabled: Bool = true,
        secondOpinionEnabled: Bool = true
    ) -> Facts {
        let fm = FileManager.default
        let dirs = searchPath ?? defaultSearchPath(home: home)
        let exe = dirs.lazy
            .map { ($0 as NSString).appendingPathComponent(command(agent)) }
            .first { path in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
                    && fm.isExecutableFile(atPath: path)
            }
        let root = AgentIntegrationInstaller.skillRoot(for: agent, home: home)
        let missing = expectedSkills(delegateEnabled: delegateEnabled, secondOpinionEnabled: secondOpinionEnabled).filter {
            // A link or an edited copy counts: only a missing SKILL.md doesn't.
            !fm.fileExists(atPath: root.appendingPathComponent($0).appendingPathComponent("SKILL.md").path)
        }
        // Cortland makes these two, empty, for its sandboxed panes: the agent hasn't run.
        let folder = home.appendingPathComponent(String(configDirectory(agent).dropFirst(2)))
        return Facts(
            agent: agent,
            executable: exe,
            detected: isDirectory(folder) && !(([.codex, .agy] as [AgentID]).contains(agent) && isEmpty(folder)),
            installed: AgentIntegrationInstaller.integrationInstalled(agent, home: home),
            missingSkills: missing
        )
    }

    private static func isEmpty(_ url: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty == true
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    // MARK: - What a row says

    /// The three facts, kept apart, plus the skills once hooks are in:
    /// "claude on PATH · ~/.claude found · No hooks".
    static func factsLine(_ f: Facts) -> String {
        let cmd = command(f.agent), dir = configDirectory(f.agent)
        var parts = [
            f.onPath ? "\(cmd) on PATH" : "No \(cmd) on PATH",
            f.detected ? "\(dir) found" : f.onPath ? "\(dir) not created yet (made on first run)" : "No \(dir)",
            f.installed ? "Hooks installed" : "No hooks"
        ]
        if f.installed { parts.append(f.skillsInstalled ? "Skills installed" : "Skills missing") }
        return parts.joined(separator: "  ·  ")
    }

    /// The missing skills, named, or nil when none are missing or the hooks
    /// aren't in (then the skills aren't expected yet).
    static func missingSkillsLine(_ f: Facts) -> String? {
        guard f.installed, !f.missingSkills.isEmpty else { return nil }
        return "Missing skills: \(f.missingSkills.joined(separator: ", ")). Reinstall adds them."
    }

    /// What to do about `state`, in a sentence or two. Linux's guidance().
    static func guidance(_ f: Facts) -> String {
        let name = f.agent.displayName, cmd = command(f.agent), dir = configDirectory(f.agent)
        switch f.state {
        case .missing:
            return "\(name) isn't installed: there's no \(cmd) command on PATH and no \(dir). "
                + "Install it, run \(cmd) once, then check again."
        case .neverLaunched:
            return "\(name) is installed (\(f.executable ?? cmd)) but hasn't run here yet, so \(dir) doesn't exist. "
                + "Install creates its settings file with Cortland's hooks in it."
        case .ready:
            return "Found \(cmd) and its settings in \(dir). Installing adds Cortland's hooks there."
        case .connected:
            return "Cortland's hooks are installed. Sessions started from now on report to Cortland."
        case .stale where f.installed:
            return "Cortland's hooks are installed, but there's no \(cmd) command on PATH. If you uninstalled "
                + "\(name), \(dir) is left over and the hooks do nothing. If it's installed somewhere else, "
                + "add that folder to PATH so new panes can start it."
        case .stale:
            return "\(dir) exists, but there's no \(cmd) command on PATH: it may be left over from an uninstall. "
                + "If \(name) is installed somewhere else, you can still install the hooks; add its folder to "
                + "PATH so new panes can start it."
        }
    }

    // MARK: - Install results

    /// What the last Install or Reinstall did, for the agent's row.
    struct InstallResult: Equatable {
        var ok: Bool
        var text: String
    }

    /// One Install or Reinstall, as kept between launches.
    struct InstallRecord: Codable, Equatable {
        var again: Bool
        var error: String?
        var skillErrors: [String]
        var at: Date
    }

    /// Linux's installAgent() wording. The time tells a second click from the
    /// first; a day other than today is named too.
    static func installResult(_ r: InstallRecord, now: Date = Date()) -> InstallResult {
        if let error = r.error {
            return InstallResult(ok: false, text: r.again ? "Reinstall failed: \(error)" : "Install failed: \(error)")
        }
        if !r.skillErrors.isEmpty {
            return InstallResult(
                ok: false,
                text: "The hooks are installed, but not every skill: \(r.skillErrors.joined(separator: "; "))"
            )
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDate(r.at, inSameDayAs: now) ? "HH:mm:ss" : "yyyy-MM-dd HH:mm"
        let time = formatter.string(from: r.at)
        return InstallResult(
            ok: true,
            text: r.again ? "Reinstalled at \(time). Hooks and skills are up to date."
                : "Installed at \(time). Hooks and skills are up to date."
        )
    }
}

/// The last Install or Reinstall per agent, kept in UserDefaults so the row in
/// Preferences > Agents still says what happened and when after it reopens.
/// A removal clears the agent's record.
nonisolated struct AgentInstallLog {
    static let defaultsKey = "AgentInstallResults"
    var defaults: UserDefaults = .standard

    func record(for agent: AgentConnection.AgentID) -> AgentConnection.InstallRecord? {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let all = try? JSONDecoder().decode([String: AgentConnection.InstallRecord].self, from: data) else {
            return nil
        }
        return all[AgentConnection.command(agent)]
    }

    func set(_ record: AgentConnection.InstallRecord?, for agent: AgentConnection.AgentID) {
        var all: [String: AgentConnection.InstallRecord] = [:]
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: AgentConnection.InstallRecord].self, from: data) {
            all = decoded
        }
        all[AgentConnection.command(agent)] = record
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// Runs one Install (or Reinstall) and records what it did.
    @discardableResult
    func install(
        _ agent: AgentConnection.AgentID,
        again: Bool,
        now: Date = Date(),
        perform: () throws -> [String]
    ) -> AgentConnection.InstallRecord {
        var record = AgentConnection.InstallRecord(again: again, error: nil, skillErrors: [], at: now)
        do {
            record.skillErrors = try perform()
        } catch {
            record.error = error.localizedDescription
        }
        set(record, for: agent)
        return record
    }
}
