import Foundation

/// Live, in-process record of the per-agent approval flags to apply to `claude`
/// and `codex` sessions started inside Cortland — the scoped replacement for the
/// old global `~/.claude/settings.json` and `~/.codex/config.toml` writes. The
/// window controller keeps these in sync with the effective approval level
/// (persistent `[approval]` mode plus View ▸ Auto-approve Agent Edits, for the session). Direct workers
/// read the argv values below. Interactive pane shells read `modeFileURL` every
/// time `claude` or `codex` launches, so a preference change reaches the next
/// agent even when its pane was already open.
///
/// MainActor-isolated (the module default) because both writer and reader live on
/// the main actor.
enum AgentApprovalState {
    /// Canonical provider-neutral mode used by the shell integration fallback.
    static var mode: ApprovalMode = .ask

    /// `[sandbox] auto_approve`, for the mode sandboxed panes read.
    static var sandboxAutoApprove = true

    /// The `--permission-mode` value for Cortland-launched `claude` sessions.
    /// Never empty, since `ask` has to choose Claude's `default` over a
    /// `defaultMode` in its settings.
    static var claudePermissionMode = AgentIntegrationInstaller.claudePermissionMode(forApprovalMode: "ask")

    /// The approval/sandbox flags (e.g. `--sandbox … --ask-for-approval …`) for
    /// Cortland-launched `codex` sessions, or `[]` for normal prompting.
    static var codexApprovalArgs: [String] = []

    /// The mode flags for Cortland-launched `agy` sessions. Never empty once
    /// set, since `ask` has to choose agy's Default over its own Auto.
    static var agyApprovalArgs: [String] = AgentIntegrationInstaller.agyApprovalFlags(forApprovalMode: "ask")

    /// A data-only, atomically replaced snapshot consumed by shell wrappers.
    /// Keeping only the enum spelling here avoids sourcing executable content or
    /// trying to round-trip shell-escaped argv through an environment string.
    static var modeFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/cortland/approval-mode")
    }

    static func persistMode(to url: URL = modeFileURL) throws {
        try PaneLaunch.persistApprovalModes(mode, sandboxAutoApprove: sandboxAutoApprove, to: url)
    }

    /// Restores `url` to the persistent config mode (clearing any per-session
    /// auto-approve toggle) on app quit, keeping `persistMode`'s fail-closed
    /// behavior.
    static func restoreConfigMode(_ configMode: String, to url: URL = modeFileURL) {
        let parsed = ApprovalMode(configValue: configMode)
        mode = parsed
        do {
            try persistMode(to: url)
        } catch {
            mode = .ask
            Log.error("Failed to restore agent approval mode on quit; falling back to ask: \(error)", category: "app")
        }
    }
}
