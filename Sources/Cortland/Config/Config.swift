import Foundation
import TOMLKit
import CortlandCore
import CortlandTelemetryCore

public struct Config: Codable {
    public var theme: ThemeConfig
    public var font: FontConfig
    public var cursor: CursorConfig
    public var window: WindowConfig
    public var behavior: BehaviorConfig
    public var shell: ShellConfig
    public var diff: DiffConfig
    public var editor: EditorConfig?  // Make optional for backwards compatibility
    /// `[sidebar]`: the sidebar panels' text. Optional for backwards compatibility.
    public var sidebar: SidebarConfig?
    public var approval: ApprovalConfig?  // Make optional for backwards compatibility
    public var telemetry: TelemetryConfig?  // Make optional for backwards compatibility
    public var notifications: NotificationsConfig?  // Make optional for backwards compatibility
    public var arcade: ArcadeConfig?  // Make optional for backwards compatibility
    public var handoff: HandoffConfig?  // Make optional for backwards compatibility
    public var changes: ChangesConfig?  // Make optional for backwards compatibility
    public var sessionTitles: SessionTitlesConfig?  // Make optional for backwards compatibility
    public var skills: SkillsConfig?  // Make optional for backwards compatibility
    public var sessions: SessionsConfig?  // Make optional for backwards compatibility
    /// `[alarm]`: the risky change alarm. Optional for backwards compatibility.
    public var alarm: AlarmConfig?
    /// `[queue]`: the work queue. Optional for backwards compatibility.
    public var queue: QueueConfig?
    /// `[sandbox]`: sandboxed panes. Optional for backwards compatibility.
    public var sandbox: SandboxConfig?
    /// `[remote]`: cortland-api. Optional for backwards compatibility.
    public var remote: RemoteConfig?
    /// Per-project checks after an agent turn (`Verify`). Nil when the file
    /// has no `[verify]` section.
    public var verify: VerifyConfig?
    /// `[onboarding]`: first-run setup. Nil (no section) is an existing
    /// install, never shown it; see `OnboardingConfig`.
    public var onboarding: OnboardingConfig?

    /// True when this value is the defaults returned because the on-disk file
    /// existed but could not be read or parsed — as opposed to a legitimate
    /// fresh default. `save()` refuses to overwrite the file in that case so a
    /// recoverable-but-broken config is never silently clobbered with defaults.
    /// Transient runtime state, never encoded (excluded from `CodingKeys`).
    public var loadDidFail: Bool = false

    // Only the real config sections are (de)coded; `loadDidFail` is transient
    // and its default keeps synthesized Codable happy without persisting it.
    enum CodingKeys: String, CodingKey {
        case theme, font, cursor, window, behavior, shell, diff, editor, sidebar, approval, telemetry, notifications, arcade, handoff, changes
        case sessionTitles = "session_titles"
        case skills
        case sessions
        case verify
        case alarm
        case queue
        case sandbox
        case remote
        case onboarding
    }

    public init() {
        self.theme = ThemeConfig()
        self.font = FontConfig()
        self.cursor = CursorConfig()
        self.window = WindowConfig()
        self.behavior = BehaviorConfig()
        self.shell = ShellConfig()
        self.diff = DiffConfig()
        self.editor = EditorConfig()
        self.sidebar = SidebarConfig()
        self.approval = ApprovalConfig()
        self.telemetry = TelemetryConfig()
        self.notifications = NotificationsConfig()
        self.arcade = ArcadeConfig()
        self.handoff = HandoffConfig()
        self.changes = ChangesConfig()
        self.sessionTitles = SessionTitlesConfig()
        self.skills = SkillsConfig()
        self.sessions = SessionsConfig()
        self.alarm = AlarmConfig()
        self.queue = QueueConfig()
        self.sandbox = SandboxConfig()
        self.remote = RemoteConfig()
    }

    /// A section that's missing or isn't a table means its defaults. The
    /// optional ones stay nil instead: no `[onboarding]` is an existing
    /// install. A new section has to be read here too, and its keys with
    /// `configValue`, so one of the wrong type is ignored on its own.
    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        theme = container.configSection(ThemeConfig.self, forKey: .theme) ?? theme
        font = container.configSection(FontConfig.self, forKey: .font) ?? font
        cursor = container.configSection(CursorConfig.self, forKey: .cursor) ?? cursor
        window = container.configSection(WindowConfig.self, forKey: .window) ?? window
        behavior = container.configSection(BehaviorConfig.self, forKey: .behavior) ?? behavior
        shell = container.configSection(ShellConfig.self, forKey: .shell) ?? shell
        diff = container.configSection(DiffConfig.self, forKey: .diff) ?? diff
        editor = container.configSection(EditorConfig.self, forKey: .editor)
        sidebar = container.configSection(SidebarConfig.self, forKey: .sidebar)
        approval = container.configSection(ApprovalConfig.self, forKey: .approval)
        telemetry = container.configSection(TelemetryConfig.self, forKey: .telemetry)
        notifications = container.configSection(NotificationsConfig.self, forKey: .notifications)
        arcade = container.configSection(ArcadeConfig.self, forKey: .arcade)
        handoff = container.configSection(HandoffConfig.self, forKey: .handoff)
        changes = container.configSection(ChangesConfig.self, forKey: .changes)
        sessionTitles = container.configSection(SessionTitlesConfig.self, forKey: .sessionTitles)
        skills = container.configSection(SkillsConfig.self, forKey: .skills)
        sessions = container.configSection(SessionsConfig.self, forKey: .sessions)
        alarm = container.configSection(AlarmConfig.self, forKey: .alarm)
        queue = container.configSection(QueueConfig.self, forKey: .queue)
        sandbox = container.configSection(SandboxConfig.self, forKey: .sandbox)
        remote = container.configSection(RemoteConfig.self, forKey: .remote)
        verify = container.configSection(VerifyConfig.self, forKey: .verify)
        onboarding = container.configSection(OnboardingConfig.self, forKey: .onboarding)
    }

    /// `[sidebar] font_size`, within its limits; 13 when the file doesn't say.
    var sidebarFontSize: Double {
        min(max(sidebar?.fontSize ?? SidebarConfig.defaultFontSize, SidebarConfig.minFontSize), SidebarConfig.maxFontSize)
    }

    /// `[queue] enabled`; on when the file doesn't say.
    var queueEnabled: Bool { queue?.enabled ?? true }

    /// `[remote] enabled`; off when the file doesn't say.
    var remoteEnabled: Bool { remote?.enabled ?? false }

    /// `[alarm] enabled`; on when the file doesn't say.
    var alarmEnabled: Bool { alarm?.enabled ?? true }

    public static func load(from path: String = "~/.config/cortland/config.toml") -> Config {
        let expandedPath = NSString(string: path).expandingTildeInPath

        // Create default config if doesn't exist
        let fileURL = URL(fileURLWithPath: expandedPath)
        if !FileManager.default.fileExists(atPath: expandedPath) {
            // A file made by a remote window would pass for a first run that's over.
            if RemoteWindow.current == nil { createDefaultConfig(at: fileURL) }
            return Config()
        }

        guard let data = try? Data(contentsOf: fileURL),
              let tomlString = String(data: data, encoding: .utf8) else {
            Log.error("Failed to read config file at \(expandedPath)", category: "config")
            return failedLoad()
        }

        do {
            let (config, ignored) = try decode(tomlString)
            for key in ignored { Log.error(key.message, category: "config") }
            Log.debug("✅ Config loaded: font=\(config.font.family) size=\(config.font.size) opacity=\(config.window.opacity)", category: "config")
            return config
        } catch {
            Log.error("Failed to parse config: \(error)", category: "config")
            // Preserve the user's broken-but-recoverable file alongside itself so
            // it survives even if something later recreates a default in place.
            let bakURL = fileURL.appendingPathExtension("bak")
            do {
                try data.write(to: bakURL)
                Log.error("Backed up unparseable config to \(bakURL.path)", category: "config")
            } catch {
                Log.error("Failed to back up unparseable config: \(error)", category: "config")
            }
            return failedLoad()
        }
    }

    /// The config that `text` holds, and the keys ignored for their type.
    /// Throws only if `text` isn't TOML.
    static func decode(_ text: String) throws -> (value: Config, ignored: [IgnoredConfigKey]) {
        let toml = try TOMLTable(string: text)
        return try IgnoredConfigKeys.collect { try TOMLDecoder().decode(Config.self, from: toml) }
    }

    /// Defaults tagged as originating from a failed load, so `save()` won't
    /// overwrite the on-disk file with them. See `loadDidFail`.
    private static func failedLoad() -> Config {
        var config = Config()
        config.loadDidFail = true
        return config
    }

    private static func createDefaultConfig(at url: URL) {
        let defaultConfig = """
# Cortland configuration — ~/.config/cortland/config.toml
#
# Every key is listed with its default value and valid choices. To change a
# setting, edit the VALUE here, then relaunch Cortland (most apply live).
# Enum-like fields fall back to a default when given an unrecognized value
# (noted per field).
#
# A key or section you leave out uses its default.
#
# Editing settings in the in-app Preferences panel rewrites this file and strips
# these comments, so prefer editing here directly.

[theme]
# name: "catppuccin-mocha" (dark; also the fallback for unknown names),
#   "catppuccin-frappe" (dark), "catppuccin-macchiato" (dark),
#   "catppuccin-latte" (light), "min-light" (light), or "auto" to follow the
#   macOS light/dark setting. Drop custom *.json palettes into
#   ~/.config/cortland/themes/ and reference one by name here.
name = "catppuccin-mocha"

[font]
# family: any monospace font installed on your system (free-form string).
family = "Menlo"
# size: integer points.
size = 13
# bold_is_bright: true | false — bold text uses bright palette colors.
bold_is_bright = true

[cursor]
# shape: "block" | "ibeam" | "underline". Unrecognized values fall back to
#   "block". Programs can change the cursor while they run.
shape = "block"
# blink: true | false
blink = true

[window]
# padding: integer pixels of inset around the terminal content.
padding = 8
# opacity: 0.0 (transparent) – 1.0 (opaque). Only visible when enable_blur = true.
opacity = 0.9
# enable_blur: true | false — translucent terminal with desktop blur behind.
enable_blur = true

[behavior]
# scrollback_lines: integer; -1 for unlimited.
scrollback_lines = 10000
# scroll_on_output: true | false — scroll to bottom when new output appears.
scroll_on_output = false
# scroll_on_keystroke: true | false — scroll to bottom when you type.
scroll_on_keystroke = true
# allow_hyperlinks: true | false — clickable URLs.
allow_hyperlinks = true
# clipboard_write: true | false (let programs copy to the clipboard via OSC 52).
clipboard_write = true
# mouse_autohide: true | false — hide the mouse cursor while typing.
mouse_autohide = true
# audible_bell: true | false — play a sound on the terminal bell.
audible_bell = false
# restore_session: true | false. Reopens every tab, split, and directory from
#   last time, including idle shells. Off by default: sessions kept running
#   when you quit (agents, servers) come back on their own either way.
restore_session = false
# confirm_close: true | false — ask before closing a tab or pane,
# and before quitting with idle agents or commands running.
confirm_close = true

[shell]
# program: path of the shell new panes run; "" uses your login shell, as does
#   a path that isn't an executable file. A leading "~" is home.
program = ""
# args: array of strings passed to that shell in panes with no command of
#   their own, e.g. ["-l"].
args = []
# default_cwd: where a new tab starts when there's no pane to take a folder
#   from; "~" is home, as is a folder that isn't there.
default_cwd = "~"

[diff]
# context_lines: integer number of unchanged lines shown around each change
#   when you review an agent's edit.
context_lines = 3
# font_size: integer points for the changes pane's diff text; unset follows
#   [editor] font_size.
# font_size = 13

[editor]
# file_open_mode: "terminal" (open files in $EDITOR/nvim in the terminal) |
#   "builtin" (Cortland's editor pane with syntax highlighting). Unrecognized
#   values fall back to "terminal".
file_open_mode = "terminal"
# word_wrap: true (wrap long lines) | false (horizontal scroll).
word_wrap = true
# font_size: integer points for the built-in editor.
font_size = 13
# font_family: editor font name (free-form); "" uses the system monospace font.
font_family = ""
# show_hidden_files: true | false — show hidden/gitignored files (dimmed).
show_hidden_files = false

[sidebar]
# font_size: points for the text in the sidebar panels (Files, Search, Git,
#   Agents, Worktrees); their smaller text and rows follow in proportion.
font_size = 13

[approval]
# mode: permission intent for Claude/Codex sessions launched in Cortland panes.
# Cortland passes the matching flags only to claude/codex sessions started inside
# Cortland (interactive panes via the shell-integration wrapper, launched workers
# via the argv plus PATH shims that catch wrapper-hidden launches like
# `sh -c 'exec claude …'`) — it no longer touches global ~/.claude/settings.json
# or ~/.codex/config.toml, so agents run outside Cortland are unaffected. Applies
# to the next agent started in a pane, not running ones.
#   "ask"    — Claude prompts before edits (--permission-mode default); Codex runs
#              read-only and asks before crossing that boundary.
#   "auto"   — auto-approval INSIDE THE WORKSPACE, not everywhere. Claude:
#              --permission-mode acceptEdits; Codex: --sandbox workspace-write
#              --ask-for-approval on-request. File edits under the project
#              directory apply without a prompt; crossing that boundary still
#              asks (risky Bash like `git push`, and writes outside the
#              workspace). Cortland's own pane-control socket lives at
#              ~/.config/cortland/cortland.sock — outside the workspace — so
#              `cortland-ctl` can still prompt once under this mode. Works even
#              on corporate machines that disable bypass mode.
#   "review" — the same workspace-only autonomy, safety-reviewed. Claude uses
#              --permission-mode auto; Codex keeps workspace-write/on-request and
#              routes eligible boundary requests to approvals_reviewer=auto_review
#              instead of to you. Claude's file edits outside the project still
#              come to you.
#   "bypass" — full access, no workspace boundary. Claude: --permission-mode
#              bypassPermissions; Codex: --sandbox danger-full-access
#              --ask-for-approval never. No prompts at all, anywhere.
#              Claude falls back to "acceptEdits" when a managed policy disables
#              bypass mode; Codex downgrades itself under a requirements.toml policy.
#   A managed/enterprise policy that pins defaultMode wins regardless, so on a
#   fully locked-down machine prompts may remain. Unrecognized values fall back
#   to "ask". Also toggle per session from the menu — View ▸ Auto-approve Agent
#   Edits; that turns on "auto" for the session and resets on relaunch.
mode = "ask"
# Claude/Pi approval-desk glob rules layered on top of `mode`, matched against
# each edited file path. Codex auto-applied edits do not enter Cortland's desk.
# Patterns match anywhere in the path on a "/" boundary unless they start with
# "/" (absolute) or "~". Wildcards: "*" stays within one path segment, "**"
# spans directories, "?" matches one character. Both default to [] (no rules).
#
# auto_allow: approve these silently EVEN WHEN mode = "ask". Under "auto" and
#   "review", list folders outside the project here to edit them without being
#   asked. Example:
#     auto_allow = ["Sources/**", "docs/**", "~/notes/**"]
auto_allow = []
# always_ask: ALWAYS show the popup for these, even under "auto" or after an
#   in-popup "Approve & remember" grant. Highest precedence — good for secrets.
#   Example:
#     always_ask = [".env", "**/secrets/**", "*.pem"]
always_ask = []
# worktree_auto_approve: when true, edits from a pane sitting inside a registered
#   git worktree apply silently as long as the edited path stays INSIDE that
#   worktree. Paths outside it (the main checkout, other worktrees, anything
#   global) still prompt, and `always_ask` still wins everywhere. Default false.
worktree_auto_approve = false

[telemetry]
# Per-model prices (USD per 1M tokens) for the agents-panel "est $" column.
# Built-in defaults match the current Claude rate card; set entries here only
# to override a price or add a model. Cache reads bill ~0.1x input, 5-min cache
# writes 1.25x, 1-hour writes 2x — derived from the input rate automatically.
# Example:
#   [telemetry.rates."claude-opus-4-8"]
#   input = 5.0
#   output = 25.0

[notifications]
# Native macOS notifications for pane attention events. Strictly opt-in: every
# switch below defaults to false, so notifications stay off until you turn them
# on. Cortland asks for notification permission the first time you enable one,
# never at launch. It never notifies while it's the frontmost app, and clicking a
# notification is the only thing that brings Cortland forward — it never steals
# focus otherwise. No sounds; leave quiet hours to macOS Focus/Do Not Disturb.
#
# enabled: master switch. When false, nothing fires regardless of the toggles.
enabled = false
# needs_input: an agent is waiting for you (state -> ready), or a queue item
#   needs you. Fires the moment Cortland is inactive, ignoring
#   background_grace_seconds.
needs_input = false
# finished: an agent finished its run (state -> done).
finished = false
# command_failed: a command exited non-zero in a pane you weren't viewing.
command_failed = false
# long_running_command: a foreground command taking at least
#   long_running_threshold_seconds finished.
long_running_command = false
# long_running_threshold_seconds: how long a command must run to count as
#   long-running. Default 30.
long_running_threshold_seconds = 30
# background_grace_seconds: seconds Cortland must have been in the background
#   before completion/failure notifications fire (a quick tab-away shouldn't
#   ping). Does not affect needs_input. Default 0 (fire whenever inactive).
background_grace_seconds = 0

[arcade]
# Optional mini-games in a floating panel, toggled with ctrl+` — something to
# keep your hands busy while agents run. Strictly opt-in: when false (the
# default) the shortcut passes through to the terminal and no palette entry
# appears. Also toggleable in Preferences ▸ Extras. Game state and high
# scores persist across launches in ~/.config/cortland/arcade.json.
enabled = false

# [handoff]
# "Continue in Fresh Session" (tab right-click menu or the command palette)
# asks the agent in a pane to write a handoff file, then opens a new tab with a
# fresh session of the same CLI that reads it and carries on. The file goes to
# .cortland/handoffs/ inside the pane's working directory.
#
# prompt: what the old agent is asked to do. {path} is replaced with the
#   handoff file's path; without the token, a sentence naming the path is
#   appended. Leave unset to use the built-in prompt.
# prompt = "Summarize this session for a new agent and write it to {path}, then stop."

[changes]
# show_on_agent_done: what happens when an agent finishes a turn that changed
#   files (agents with Cortland hooks only). The changes pane shows that turn
#   and never takes keyboard focus or switches tabs. An open changes pane for
#   the checkout is reused.
#   "split": split it to the right of the agent's pane (a new tab when the
#            agent's tab is full). Default, and what an unrecognized
#            value reads as.
#   "tab":   open it in a new tab in the background.
#   "off":   do nothing.
show_on_agent_done = "split"

[verify]
# Checks Cortland runs after an agent's turn that changed files, shown at the
# top of the changes pane, in the Changes panel and on the agent's row in the
# Agents panel: each command runs through `sh -c` in the repository (or
# worktree) root, one after another. Entries are a shell string, named after
# its first word, or a table naming it:
#   commands = ["swift test", { name = "lint", run = "swiftlint --strict" }]
# A repository can set the same keys in .cortland/verify.toml (at the top
# level or under [verify]); its commands replace these for that repository.
# A file made on this machine runs as it is; one that came from the
# repository's remote (a clone or pull) runs only after you allow it, and
# Cortland asks again whenever it changes.
commands = []
# timeout_seconds: how long one command may run before it's stopped.
timeout_seconds = 600
# auto_send: hand failures to the agent whose turn it was without asking, at
# most max_auto_rounds times in a row (reset when the checks pass).
auto_send = false
max_auto_rounds = 2

[alarm]
# enabled: after each agent turn, look through what changed for leaked keys,
#   edited git hooks and CI files, new install scripts and weakened tests, and
#   say so on the agent's row in the Agents panel. Fixed rules on this
#   computer, no AI. It only warns. Ignored warnings are listed in
#   Preferences ▸ Agents and kept in ~/.config/cortland/risk-ignores.json.
enabled = true

[queue]
# The work queue (experimental): specs in a repository's .cortland/queue/ that
# Cortland runs as agent tasks. Nothing is merged or pushed automatically.
# Preferences > Agents has enabled, max_running and review. An item's own
# worker:, review_by:, review: and timeout: win over the keys below.
# Times look like "45s", "10m" or "1h30m".
# enabled: true | false. false hides the queue panel.
enabled = true
# max_running: 1 to 16. Items worked on at once, per repository.
max_running = 2
# worker: the command that works on an item.
worker = "claude"
# reviewer: the command that reviews an item once its checks pass. "" picks one
#   at least as capable as the worker, from another installed family if any.
reviewer = ""
# review: how far the reviewer's verdict goes.
#   "suggest": shown to you; you decide.
#   "send_back": it also sends work back by itself; you accept.
#   "accept": it also accepts by itself, unless the change weakens tests.
#   "off": no reviewer.
review = "suggest"
# max_review_rounds: 0 to 20. With "send_back" or "accept", how many reviews
#   may send an item back before its lead (the planning agent), or you, decides.
max_review_rounds = 2
# followups: "draft" | "ready". What fix items added by an approving reviewer
#   start as; "ready" ones can run without you.
followups = "draft"
# lead_timeout: how long a worker's question waits for the lead before it
#   comes to you.
lead_timeout = "10m"
# idle_timeout: a worker idle this long without reporting is nudged once; idle
#   that long again, the item comes to you. "off" never does this.
idle_timeout = "15m"
# timeout: how long a worker may work in one run (not counting checks, review
#   or waiting on an answer) before it's stopped for you to look. "off": none.
timeout = "3h"
# heavy_checks: 1 to 16. Runs of the [verify] checks at once per repository;
#   the rest wait their turn.
heavy_checks = 1
# check_wait: how long checks wait for their turn before giving up. "off": no
#   limit.
check_wait = "1h"
# auto_resume: 0 to 20. Times per run a worker that went away (pane closed,
#   Cortland restarted) is resumed by itself; 0 never does.
auto_resume = 2
# retain_days: days a finished run and its reports are kept (branches are never
#   removed). 0 keeps them forever.
retain_days = 14

# [sandbox]
# Experimental, and not finished. cortland-ctl pane split --sandbox starts a
#   sandboxed pane. Its shell and agents write only its repository or worktree,
#   temporary folders, caches and agent state (~/.claude, ~/.gemini, ...), and
#   never read ~/.ssh, ~/.aws, ~/.gnupg, your keychains or the other known
#   credential folders, unless you add them below. The rest of your files stay
#   readable, among them:
#   - agents' own folders (~/.claude, ~/.gemini, ...), with their logins. Of
#     Claude Code's, Codex's, agy's and Pi's conversations, only this project's;
#     of the older Gemini CLI's, all;
#   - shell startup files and tools' settings (~/.config/git/config,
#     ~/.cargo/config.toml, ~/.npmrc, ...), with any secrets in them, .env files,
#     and a token embedded in a git remote's URL. Logins those tools save in a
#     file of their own (~/.config/git/credentials, ~/.cargo/credentials.toml,
#     ...) stay out;
#   - your user-level MCP servers' settings from ~/.claude.json, with their env
#     and headers. Your other projects' entries there stay out.
# A linked worktree shares its repository's .git: config and hooks are
#   read-only, but an agent can still change other branches there.
# Programs that use SecureTransport, Apple's older TLS library, can't open
#   https in a sandbox.
# Sandboxed Claude can't read the login keychain, so log in once with /login in
#   a sandboxed pane. The login is saved in ~/.claude/.credentials.json, and
#   every later sandboxed pane and queue worker uses it.
# Codex and agy use folders of the project's own in a sandbox, with copies of
#   their logins (agy's from the keychain). Sign in to them outside.
# macOS can't start a sandbox inside another, so a tool that starts its own, as
#   SwiftPM does, fails there: turn that tool's sandbox off, or run it
#   unsandboxed. Cortland does it for swift build, test, run and package.
# enabled: true | false. New panes start sandboxed. When false, ordinary panes
#   aren't sandboxed; queue workers still are, unless their item says not to
#   (sandbox: false). A sandboxed agent's checks run in its sandbox too.
# enabled = false
# auto_approve: true | false. Agent edits inside a sandboxed pane's workspace
#   are approved without review (always_ask still asks).
#   With approval mode "ask", agents started there also run in "auto".
# auto_approve = true
# allow_network: true | false. Sandboxed panes keep network access, so an agent
#   misled by something it reads could send out anything it can read. They also
#   reach services on this machine's localhost and the local network (databases,
#   dev servers, Ollama). false stops all of this, but a cloud agent then can't
#   work.
# allow_network = true
# allow_hosts: with the network on, the only hosts sandboxed panes can reach.
#   Without this key (as here) they reach any. [] allows none. Entries are
#   "example.com" (port 443), "example.com:8443" or "*.example.com" (names below
#   it, not itself), never an address. Such a pane has no localhost or local
#   network, no SSH and no plain http://: programs go through a proxy that
#   HTTPS_PROXY points to. A listed host can still receive anything the agent
#   can read, so list few. It applies to panes started from then on, and to
#   their checks. The README lists the hosts each agent needs. For example:
# allow_hosts = ["api.anthropic.com", "platform.claude.com"]
# extra_rw, extra_ro: more paths to write or read, e.g. ["~/notes"]. ~ is your
#   home. A saved login (above) is only readable when you name the file itself,
#   not its folder. "~/.claude/projects" shows every project's Claude Code
#   conversations; "~/.codex" in extra_rw, every project's Codex ones.
# extra_rw = []
# extra_ro = []
# env: environment variables passed in. Only an allowlist (PATH, HOME, LANG,
#   TERM, ...) gets into a sandbox, so tokens in your environment stay out;
#   name any an agent needs, e.g. ["ANTHROPIC_API_KEY"].
# env = []
# Per-repository settings, for its worktrees too. The first that matches is used.
#   It adds extra_rw, extra_ro, env and allow_hosts (if only the profile has
#   allow_hosts, that is the whole list), and allow_network off keeps its panes
#   offline:
# [[sandbox.profile]]
# path = "~/Repos/site"
# extra_rw = []
# extra_ro = ["~/Repos/shared-assets"]
# env = ["NETLIFY_AUTH_TOKEN"]
# allow_network = true

[remote]
# The remote API (cortland-api): your other devices on Tailscale can watch and
#   drive Cortland. Off by default. Preferences ▸ Remote shows how to pair one.
enabled = false
# allowed_logins: the Tailscale logins let in; [] is only this Mac's own.
allowed_logins = []
# allowed_origins: the web pages let in, e.g. ["https://homelab.example.ts.net"].
allowed_origins = []

[session_titles]
# The Agents panel titles each agent session in a few words: the agent's own
#   title, else one the local Ollama makes from the first prompt and reply.
#   Never a cloud model.
enabled = true
# ollama_model: the Ollama model to use; "" uses gemma4:12b-mlx.
ollama_model = ""

[skills]
# Skills Cortland installs alongside cortland-panes for each integrated agent.
# delegate: hand a task to a worker agent in a split pane and review it.
# second-opinion: have another agent in a split pane review a conclusion.
# Each is on by default; false removes the copies Cortland installed.
delegate = true
second-opinion = true

[tasks]
# headless_workers: start `cortland-ctl task spawn` workers with no pane. They
#   run in cortlandd, and send, pane read, wait, ask and report work the same
#   by worker id. --headless and --pane on task spawn override this per worker.
headless_workers = false

[sessions]
# keep_running_on_quit: true | false. Only matters for terminals that run in
#   cortlandd. true: quitting leaves agents and commands running, to reopen at
#   the next launch. false: quitting ends them.
keep_running_on_quit = true
"""

        // Create directory if needed
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                  withIntermediateDirectories: true)
        try? defaultConfig.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Writes the values that differ from the file's, and leaves every other
    /// line as it is: comments, order, and keys this struct doesn't model. A
    /// file that doesn't exist yet gets the whole struct.
    public func save(to path: String = "~/.config/cortland/config.toml") {
        // Never write defaults back over a file that failed to load — doing so
        // would destroy a config that is merely broken (and recoverable). The
        // original is left untouched, with a copy at config.toml.bak.
        guard !loadDidFail else {
            Log.error("Refusing to save config: the on-disk file failed to load, so writing would clobber it with defaults. Fix or remove ~/.config/cortland/config.toml (a backup is at config.toml.bak).", category: "config")
            return
        }

        let expandedPath = NSString(string: path).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: expandedPath)
        // Write to the real target when the config is a stowed symlink, so the
        // atomic write doesn't replace the link with a regular file.
        let writeURL = Self.resolvingSymlinkForWrite(fileURL)

        do {
            let tomlString: String
            if FileManager.default.fileExists(atPath: expandedPath) {
                let current = try String(contentsOf: fileURL, encoding: .utf8)
                let differences = try self.differences(from: current)
                guard !differences.isEmpty else { return }
                var edit = ConfigFileEdit(current)
                for change in differences {
                    if let value = change.value {
                        edit.set(change.path, to: value)
                    } else {
                        edit.remove(change.path)
                    }
                }
                tomlString = edit.text
                // Never write a file that wouldn't load back as this config.
                guard try self.differences(from: tomlString).isEmpty else {
                    Log.error("Refusing to save config: couldn't change \(differences.map { $0.path.joined(separator: ".") }) in place", category: "config")
                    return
                }
            } else {
                tomlString = try TOMLEncoder().encode(self)
            }

            // Create directory if needed
            try FileManager.default.createDirectory(at: writeURL.deletingLastPathComponent(),
                                                   withIntermediateDirectories: true)

            try tomlString.write(to: writeURL, atomically: true, encoding: .utf8)
        } catch {
            Log.error("Failed to save config: \(error)", category: "config")
        }
    }

    /// Sets `always_update = true` for `host` in `[[remote.hosts]]`, and adds it
    /// there when the file doesn't name it. The rest of the file stays as it
    /// is. False if it couldn't be saved.
    static func setAlwaysUpdate(on host: RemoteHost, in path: String) -> Bool {
        let fileURL = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        func hosts(_ text: String) throws -> [RemoteHost?] {
            let items = try TOMLTable(string: text)["remote"]?.table?["hosts"]?.array.map(Array.init) ?? []
            return items.map { $0.table.flatMap { try? TOMLDecoder().decode(RemoteHost.self, from: $0) } }
        }
        do {
            let isThere = FileManager.default.fileExists(atPath: fileURL.path)
            let text = isThere ? try String(contentsOf: fileURL, encoding: .utf8) : ""
            var expected = try hosts(text)
            var edit = ConfigFileEdit(text)
            if let index = expected.firstIndex(where: { $0?.name == host.name && $0?.host == host.host }) {
                if expected[index]?.alwaysUpdate == true { return true }
                expected[index]?.alwaysUpdate = true
                edit.set(["remote", "hosts", String(index), "always_update"], to: "true")
            } else {
                expected.append(RemoteHost(name: host.name, host: host.host, alwaysUpdate: true))
                edit.append([("name", "\"\(host.name)\""), ("host", "\"\(host.host)\""), ("always_update", "true")], to: ["remote", "hosts"])
            }
            // Never write a file that wouldn't load as it should.
            guard try hosts(edit.text) == expected else {
                Log.error("Refusing to save config: couldn't change remote.hosts in place", category: "config")
                return false
            }
            let writeURL = resolvingSymlinkForWrite(fileURL)
            try FileManager.default.createDirectory(at: writeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try edit.text.write(to: writeURL, atomically: true, encoding: .utf8)
            return true
        } catch {
            Log.error("Failed to save config: \(error)", category: "config")
            return false
        }
    }

    /// The values that differ from what `text` loads as, written as TOML; nil
    /// for one that's no longer set. A default the file doesn't mention isn't
    /// a difference, nor is a key of the wrong type that still has the default
    /// it loads as. Throws if `text` doesn't load.
    private func differences(from text: String) throws -> [(path: [String], value: String?)] {
        let old = try TOMLDecoder().decode(Config.self, from: TOMLTable(string: text)).writtenValues()
        let new = try writtenValues()
        let defaults = try Config().writtenValues()
        let changed = new.filter { $0.value != (old[$0.key] ?? defaults[$0.key]) }.map { (path: $0.key, value: Optional($0.value)) }
        let removed = old.keys.filter { new[$0] == nil && old[$0] != defaults[$0] }.map { (path: $0, value: String?.none) }
        return (changed + removed).sorted { $0.path.lexicographicallyPrecedes($1.path) }
    }

    /// Every value as TOML text, by its section and key.
    private func writtenValues() throws -> [[String]: String] {
        var values: [[String]: String] = [:]
        func add(_ table: TOMLTable, at path: [String]) {
            for (key, value) in table {
                if let section = value.table {
                    add(section, at: path + [key])
                } else {
                    let line = TOMLTable(["v": value]).convert(options: [.allowUnicodeStrings])
                    values[path + [key]] = String(line.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst("v = ".count))
                }
            }
        }
        add(try TOMLEncoder().encode(self), at: [])
        return values
    }

    /// If `url` is a symlink (e.g. a dotfile stow-linked into `~/.config`),
    /// returns the link's real target so an atomic write (temp file + rename)
    /// replaces the linked file rather than clobbering the symlink — keeping a
    /// dotfiles/stow setup and its version control intact. Otherwise returns
    /// `url` unchanged. Resolves only the final component, by design: a relative
    /// stow target is resolved against the symlink's own directory.
    /// `nonisolated` so the off-main agent installer can use it too.
    nonisolated static func resolvingSymlinkForWrite(_ url: URL) -> URL {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else {
            return url
        }
        if (target as NSString).isAbsolutePath {
            return URL(fileURLWithPath: target).standardizedFileURL
        }
        return URL(fileURLWithPath: target, relativeTo: url.deletingLastPathComponent())
            .standardizedFileURL
    }
}

// MARK: - Theme Configuration
public struct ThemeConfig: Codable {
    // Theme name ("catppuccin-mocha", "catppuccin-latte", a user theme's name)
    // or "auto" to follow the macOS light/dark setting.
    public var name: String

    public init() {
        self.name = "catppuccin-mocha"
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.configValue(String.self, forKey: .name) ?? name
    }
}

// MARK: - Font Configuration
public struct FontConfig: Codable {
    public var family: String
    public var size: Int
    public var boldIsBright: Bool

    enum CodingKeys: String, CodingKey {
        case family
        case size
        case boldIsBright = "bold_is_bright"
    }

    public init() {
        self.family = "Menlo"
        self.size = 13
        self.boldIsBright = true
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        family = container.configValue(String.self, forKey: .family) ?? family
        size = container.configValue(Int.self, forKey: .size) ?? size
        boldIsBright = container.configValue(Bool.self, forKey: .boldIsBright) ?? boldIsBright
    }
}

// MARK: - Cursor Configuration
public struct CursorConfig: Codable {
    public var shape: String  // block | ibeam | underline
    public var blink: Bool

    public init() {
        self.shape = "block"
        self.blink = true
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shape = container.configValue(String.self, forKey: .shape) ?? shape
        blink = container.configValue(Bool.self, forKey: .blink) ?? blink
    }
}

// MARK: - Window Configuration
public struct WindowConfig: Codable {
    public var padding: Int
    public var opacity: Double
    public var enableBlur: Bool

    enum CodingKeys: String, CodingKey {
        case padding
        case opacity
        case enableBlur = "enable_blur"
    }

    public init() {
        self.padding = 8
        self.opacity = 0.9
        self.enableBlur = true
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        padding = container.configValue(Int.self, forKey: .padding) ?? padding
        opacity = container.configValue(Double.self, forKey: .opacity) ?? opacity
        enableBlur = container.configValue(Bool.self, forKey: .enableBlur) ?? enableBlur
    }
}

// MARK: - Behavior Configuration
public struct BehaviorConfig: Codable {
    public var scrollbackLines: Int
    public var scrollOnOutput: Bool
    public var scrollOnKeystroke: Bool
    public var allowHyperlinks: Bool
    public var clipboardWrite: Bool
    public var mouseAutohide: Bool
    public var audibleBell: Bool
    public var restoreSession: Bool
    public var confirmClose: Bool

    enum CodingKeys: String, CodingKey {
        case scrollbackLines = "scrollback_lines"
        case scrollOnOutput = "scroll_on_output"
        case scrollOnKeystroke = "scroll_on_keystroke"
        case allowHyperlinks = "allow_hyperlinks"
        case clipboardWrite = "clipboard_write"
        case mouseAutohide = "mouse_autohide"
        case audibleBell = "audible_bell"
        case restoreSession = "restore_session"
        case confirmClose = "confirm_close"
    }

    public init() {
        self.scrollbackLines = 10000
        self.scrollOnOutput = false
        self.scrollOnKeystroke = true
        self.allowHyperlinks = true
        self.clipboardWrite = true
        self.mouseAutohide = true
        self.audibleBell = false
        self.restoreSession = false
        self.confirmClose = true
    }

    // Tolerant decoding so configs written before a key existed still parse;
    // missing keys keep the defaults from init() (stated once, there).
    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scrollbackLines = container.configValue(Int.self, forKey: .scrollbackLines) ?? scrollbackLines
        scrollOnOutput = container.configValue(Bool.self, forKey: .scrollOnOutput) ?? scrollOnOutput
        scrollOnKeystroke = container.configValue(Bool.self, forKey: .scrollOnKeystroke) ?? scrollOnKeystroke
        allowHyperlinks = container.configValue(Bool.self, forKey: .allowHyperlinks) ?? allowHyperlinks
        clipboardWrite = container.configValue(Bool.self, forKey: .clipboardWrite) ?? clipboardWrite
        mouseAutohide = container.configValue(Bool.self, forKey: .mouseAutohide) ?? mouseAutohide
        audibleBell = container.configValue(Bool.self, forKey: .audibleBell) ?? audibleBell
        restoreSession = container.configValue(Bool.self, forKey: .restoreSession) ?? restoreSession
        confirmClose = container.configValue(Bool.self, forKey: .confirmClose) ?? confirmClose
    }
}

// MARK: - Approval Configuration

// MARK: - Notifications Configuration

/// Native macOS notifications for pane attention events. Strictly opt-in: the
/// master `enabled` switch and every per-trigger toggle default to `false`, so a
/// config written before this section existed — or one that omits it — is
/// completely silent. Cortland never notifies while it is the frontmost app, and
/// never activates or steals focus except when the user clicks a notification.
nonisolated public struct NotificationsConfig: Codable, Sendable {
    /// Master switch. When false no notification fires regardless of the
    /// per-trigger toggles below.
    public var enabled: Bool

    /// An agent transitioned to `ready` (waiting for the user), or a queue item
    /// needs them. Fires the instant
    /// Cortland is inactive, without waiting out the background grace period.
    public var needsInput: Bool

    /// An agent transitioned to `done` (finished its run).
    public var finished: Bool

    /// A command exited non-zero in a pane the user wasn't viewing — the same
    /// signal as the C2 failed-command attention mark.
    public var commandFailed: Bool

    /// A foreground command that ran at least `longRunningThresholdSeconds`
    /// finished.
    public var longRunningCommand: Bool

    /// Duration (seconds) at or above which a finished command counts as
    /// long-running for `longRunningCommand`. Default 30.
    public var longRunningThresholdSeconds: Int

    /// Seconds Cortland must have been in the background before completion and
    /// failure notifications fire (a brief context-switch shouldn't ping). Does
    /// not apply to `needsInput`, which fires immediately when inactive. Default 0.
    public var backgroundGraceSeconds: Int

    enum CodingKeys: String, CodingKey {
        case enabled
        case needsInput = "needs_input"
        case finished
        case commandFailed = "command_failed"
        case longRunningCommand = "long_running_command"
        case longRunningThresholdSeconds = "long_running_threshold_seconds"
        case backgroundGraceSeconds = "background_grace_seconds"
    }

    public init() {
        self.enabled = false
        self.needsInput = false
        self.finished = false
        self.commandFailed = false
        self.longRunningCommand = false
        self.longRunningThresholdSeconds = 30
        self.backgroundGraceSeconds = 0
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.configValue(Bool.self, forKey: .enabled) ?? enabled
        needsInput = c.configValue(Bool.self, forKey: .needsInput) ?? needsInput
        finished = c.configValue(Bool.self, forKey: .finished) ?? finished
        commandFailed = c.configValue(Bool.self, forKey: .commandFailed) ?? commandFailed
        longRunningCommand = c.configValue(Bool.self, forKey: .longRunningCommand) ?? longRunningCommand
        longRunningThresholdSeconds = c.configValue(Int.self, forKey: .longRunningThresholdSeconds) ?? longRunningThresholdSeconds
        backgroundGraceSeconds = c.configValue(Int.self, forKey: .backgroundGraceSeconds) ?? backgroundGraceSeconds
    }

    /// True when at least one per-trigger toggle is on under the master switch —
    /// i.e. the feature can actually deliver something. Drives lazy authorization.
    public var anyTriggerActive: Bool {
        enabled && (needsInput || finished || commandFailed || longRunningCommand)
    }
}

// MARK: - Telemetry Configuration

/// One model's price, in USD per 1M tokens, as written in `[telemetry.rates]`.
public struct TelemetryRateConfig: Codable {
    public var input: Double
    public var output: Double

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        input = try container.decodeDecimal(forKey: .input)
        output = try container.decodeDecimal(forKey: .output)
    }
}

/// Overrides for the dashboard's est-$ rate card. Anything set here layers over
/// the built-in defaults (current Claude prices), so a price change — or a new
/// model — is a config edit, not a rebuild.
nonisolated public struct TelemetryConfig: Codable, Sendable {
    public var rates: [String: TelemetryRateConfig]

    enum CodingKeys: String, CodingKey {
        case rates
    }

    public init() {
        self.rates = [:]
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rates = container.configSection(RateTable.self, forKey: .rates)?.rates ?? rates
    }

    /// `[telemetry.rates]`, without the entries that don't have both prices:
    /// those models keep their built-in ones.
    private struct RateTable: Decodable {
        var rates: [String: TelemetryRateConfig] = [:]

        struct Model: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Model.self)
            for model in container.allKeys {
                rates[model.stringValue] = container.configSection(
                    TelemetryRateConfig.self, forKey: model, expected: "an input and an output price, both numbers")
            }
        }
    }

    /// The effective rate card: configured overrides merged over the built-in
    /// defaults from CortlandTelemetryCore.
    public func resolvedRates() -> [String: TelemetryRate] {
        var resolved = TelemetryRates.defaults
        for (model, rate) in rates {
            resolved[model] = TelemetryRate(inputPerMTok: rate.input, outputPerMTok: rate.output)
        }
        return resolved
    }
}

// MARK: - Shell Configuration
public struct ShellConfig: Codable {
    public var program: String
    public var args: [String]
    public var defaultCwd: String

    enum CodingKeys: String, CodingKey {
        case program
        case args
        case defaultCwd = "default_cwd"
    }

    public init() {
        self.program = ""
        self.args = []
        self.defaultCwd = "~"
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        program = container.configValue(String.self, forKey: .program) ?? program
        args = container.configValue([String].self, forKey: .args) ?? args
        defaultCwd = container.configValue(String.self, forKey: .defaultCwd) ?? defaultCwd
    }
}

// MARK: - Diff Configuration
public struct DiffConfig: Codable {
    public var contextLines: Int
    /// Point size for the changes pane's diff text. Nil means follow
    /// `[editor] font_size`.
    public var fontSize: Int?

    enum CodingKeys: String, CodingKey {
        case contextLines = "context_lines"
        case fontSize = "font_size"
    }

    public init() {
        self.contextLines = 3
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        contextLines = container.configValue(Int.self, forKey: .contextLines) ?? contextLines
        fontSize = container.configValue(Int.self, forKey: .fontSize)
    }
}

// MARK: - Editor Configuration
public struct EditorConfig: Codable {
    public var fileOpenMode: String
    public var wordWrap: Bool
    public var fontSize: Int
    public var showHiddenFiles: Bool
    /// Editor font family. Empty means use the system monospaced font.
    public var fontFamily: String
    /// Reload an open file when something else (an agent, git, another
    /// editor) changes it on disk. A clean buffer reloads in place; a buffer
    /// with unsaved edits shows a Reload / Keep bar instead, so nothing typed
    /// is ever thrown away silently. Off restores the old behavior: the editor
    /// only notices the change when you save.
    public var liveReload: Bool
    /// Open Markdown files rendered for reading. Off (the default), Markdown
    /// opens in the editor like any other file. Either way ⇧⌘M switches
    /// between the editor and the rendered view.
    public var markdownReadMode: Bool

    enum CodingKeys: String, CodingKey {
        case fileOpenMode = "file_open_mode"
        case wordWrap = "word_wrap"
        case fontSize = "font_size"
        case showHiddenFiles = "show_hidden_files"
        case fontFamily = "font_family"
        case liveReload = "live_reload"
        case markdownReadMode = "markdown_read_mode"
    }

    public init() {
        self.fileOpenMode = "terminal"
        self.wordWrap = true
        self.fontSize = 13
        self.showHiddenFiles = false
        self.fontFamily = ""
        self.liveReload = true
        self.markdownReadMode = false
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.fileOpenMode = container.configValue(String.self, forKey: .fileOpenMode) ?? "terminal"
        self.wordWrap = container.configValue(Bool.self, forKey: .wordWrap) ?? true
        self.fontSize = container.configValue(Int.self, forKey: .fontSize) ?? 13
        self.showHiddenFiles = container.configValue(Bool.self, forKey: .showHiddenFiles) ?? false
        self.fontFamily = container.configValue(String.self, forKey: .fontFamily) ?? ""
        self.liveReload = container.configValue(Bool.self, forKey: .liveReload) ?? true
        self.markdownReadMode = container.configValue(Bool.self, forKey: .markdownReadMode) ?? false
    }
}

// MARK: - Sidebar Configuration
/// `[sidebar]`: the same keys as the Linux build. `Config.sidebarFontSize` is
/// the size to use; this is the number as written.
nonisolated public struct SidebarConfig: Codable, Equatable, Sendable {
    public static let defaultFontSize = 13.0
    public static let minFontSize = 10.0
    public static let maxFontSize = 24.0

    /// Points for the panels' main text; a whole number or not.
    public var fontSize: Double

    enum CodingKeys: String, CodingKey {
        case fontSize = "font_size"
    }

    public init(fontSize: Double = SidebarConfig.defaultFontSize) {
        self.fontSize = fontSize
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontSize = c.configValue(Double.self, forKey: .fontSize) ?? fontSize
    }
}

// MARK: - Arcade Configuration
/// Gate for the optional arcade panel (Extras/Arcade). Strictly opt-in:
/// while disabled the ⌃` chord falls through to the terminal and the
/// command palette hides its entry.
nonisolated public struct ArcadeConfig: Codable, Sendable {
    public var enabled: Bool

    public init() {
        self.enabled = false
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = container.configValue(Bool.self, forKey: .enabled) ?? false
    }
}

// MARK: - Handoff Configuration
/// Settings for "Continue in Fresh Session" (App/SessionHandoffCoordinator).
/// Optional in `Config` so files written before the section existed still
/// parse; an absent `prompt` keeps the built-in handoff prompt.
nonisolated public struct HandoffConfig: Codable, Sendable {
    public var prompt: String?

    public init(prompt: String? = nil) {
        self.prompt = prompt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.prompt = container.configValue(String.self, forKey: .prompt)
    }
}

// MARK: - Changes Configuration
/// Settings for the changes pane. Optional in `Config` so files written
/// before the section existed still parse.
nonisolated public struct ChangesConfig: Codable, Sendable {
    /// `split`, `tab`, or `off`; see `ChangesShowOnAgentDone`. Kept as the
    /// raw string so an unknown value still parses and reads as the default.
    public var showOnAgentDone: String

    enum CodingKeys: String, CodingKey {
        case showOnAgentDone = "show_on_agent_done"
    }

    public init() {
        self.showOnAgentDone = ChangesShowOnAgentDone.split.rawValue
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        showOnAgentDone = container.configValue(String.self, forKey: .showOnAgentDone) ?? showOnAgentDone
    }

    var showOnAgentDoneSetting: ChangesShowOnAgentDone {
        ChangesShowOnAgentDone(configValue: showOnAgentDone)
    }
}

// MARK: - Session Titles Configuration

/// Settings for `[session_titles]` in `config.toml`: the Agents panel's titles
/// for live agent sessions. Optional in `Config` so files written before this
/// section existed still parse.
nonisolated public struct SessionTitlesConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// Ollama model to title with; empty uses `SessionTitler.ollamaModel`.
    public var ollamaModel: String

    enum CodingKeys: String, CodingKey {
        case enabled
        case ollamaModel = "ollama_model"
    }

    public init(enabled: Bool = true, ollamaModel: String = "") {
        self.enabled = enabled
        self.ollamaModel = ollamaModel
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = container.configValue(Bool.self, forKey: .enabled) ?? enabled
        ollamaModel = container.configValue(String.self, forKey: .ollamaModel) ?? ollamaModel
    }
}

/// `[sessions]`: terminal sessions running in cortlandd.
nonisolated public struct SessionsConfig: Codable, Equatable, Sendable {
    /// Quitting leaves busy sessions running.
    public var keepRunningOnQuit: Bool

    enum CodingKeys: String, CodingKey {
        case keepRunningOnQuit = "keep_running_on_quit"
    }

    public init(keepRunningOnQuit: Bool = true) {
        self.keepRunningOnQuit = keepRunningOnQuit
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keepRunningOnQuit = container.configValue(Bool.self, forKey: .keepRunningOnQuit) ?? keepRunningOnQuit
    }
}

/// `[skills]`: optional skills Cortland can install alongside cortland-panes.
nonisolated public struct SkillsConfig: Codable, Equatable, Sendable {
    /// The delegate skill: hand a task to a worker agent and review it.
    public var delegate: Bool
    /// The second-opinion skill: have another agent review a conclusion.
    public var secondOpinion: Bool

    enum CodingKeys: String, CodingKey {
        case delegate
        case secondOpinion = "second-opinion"
    }

    public init(delegate: Bool = true, secondOpinion: Bool = true) {
        self.delegate = delegate
        self.secondOpinion = secondOpinion
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        delegate = container.configValue(Bool.self, forKey: .delegate) ?? delegate
        secondOpinion = container.configValue(Bool.self, forKey: .secondOpinion) ?? secondOpinion
    }
}

/// `[onboarding]`: first-run setup (OnboardingWindowController), as Linux
/// keeps it. `done = false` is written on the launch that created config.toml,
/// so setup waits for a launch it can show on, and `true` once it's put away.
/// A config without the key is an existing user, never shown it.
nonisolated public struct OnboardingConfig: Codable, Equatable, Sendable {
    public var done: Bool?

    public init(done: Bool? = nil) {
        self.done = done
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        done = container.configValue(Bool.self, forKey: .done)
    }
}

/// `[alarm]`: the risky change alarm (`RiskAlarm`).
nonisolated public struct AlarmConfig: Codable, Equatable, Sendable {
    /// Warn about risky changes an agent makes.
    public var enabled: Bool

    enum CodingKeys: String, CodingKey {
        case enabled
    }

    public init(enabled: Bool = true) {
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = container.configValue(Bool.self, forKey: .enabled) ?? enabled
    }
}

/// `[queue]`: the work queue (docs/queue.md in the Linux repository). cortlandd
/// reads the same keys from config.toml; every one but `enabled` is kept here
/// only as written, so saving the config never drops it.
nonisolated public struct QueueConfig: Codable, Equatable, Sendable {
    /// The queue on or off.
    public var enabled: Bool
    public var maxRunning: Int?
    public var heavyChecks: Int?
    public var checkWait: String?
    public var worker: String?
    public var reviewer: String?
    public var review: String?
    public var leadTimeout: String?
    public var idleTimeout: String?
    public var timeout: String?
    public var retainDays: Int?
    public var autoResume: Int?
    public var maxReviewRounds: Int?
    public var followups: String?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case enabled
        case maxRunning = "max_running"
        case heavyChecks = "heavy_checks"
        case checkWait = "check_wait"
        case worker, reviewer, review
        case leadTimeout = "lead_timeout"
        case idleTimeout = "idle_timeout"
        case timeout
        case retainDays = "retain_days"
        case autoResume = "auto_resume"
        case maxReviewRounds = "max_review_rounds"
        case followups
    }

    public init(enabled: Bool = true) {
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        /// A time: cortlandd also takes a number of seconds, true or false, so
        /// those aren't the wrong type, only not kept here.
        func span(_ key: CodingKeys) -> String? {
            if (try? c.decode(Int.self, forKey: key)) != nil || (try? c.decode(Bool.self, forKey: key)) != nil { return nil }
            return c.configValue(String.self, forKey: key)
        }
        enabled = c.configValue(Bool.self, forKey: .enabled) ?? enabled
        maxRunning = c.configValue(Int.self, forKey: .maxRunning)
        heavyChecks = c.configValue(Int.self, forKey: .heavyChecks)
        checkWait = (try? c.decode(Int.self, forKey: .checkWait)).map(String.init) ?? span(.checkWait)
        worker = c.configValue(String.self, forKey: .worker)
        reviewer = c.configValue(String.self, forKey: .reviewer)
        review = c.configValue(String.self, forKey: .review)
        leadTimeout = span(.leadTimeout)
        idleTimeout = span(.idleTimeout)
        timeout = span(.timeout)
        retainDays = c.configValue(Int.self, forKey: .retainDays)
        autoResume = c.configValue(Int.self, forKey: .autoResume)
        maxReviewRounds = c.configValue(Int.self, forKey: .maxReviewRounds)
        followups = c.configValue(String.self, forKey: .followups)
    }
}
