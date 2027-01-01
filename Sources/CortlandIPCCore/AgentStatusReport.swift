import Darwin
import Foundation

/// How an agent's hook reports a status change to Cortland.
///
/// The original transport was an OSC 666 escape written to `/dev/tty`, which the
/// pane's terminal picks out of the output stream. That works from anything with
/// a controlling terminal — the shell integration, a pane's own shell, an agent
/// that runs its hooks as ordinary children.
///
/// It does not work from Claude Code, whose hook processes are spawned detached
/// from the controlling terminal: opening `/dev/tty` there fails with ENXIO
/// ("device not configured"), so every report was written nowhere and the pane
/// sat at `idle` for the entire run. Those processes *can* still reach Cortland's
/// control socket (the telemetry hook already does), and they inherit
/// `CORTLAND_PANE_ID` from the pane's environment, so the report is addressed to
/// the pane directly instead of riding its output stream.
///
/// Both transports land in the same place — the pane's `AgentStateDetector`,
/// marked hook-authoritative — so a report is delivered exactly once, by whichever
/// route is open.
public enum AgentStatusReport {
    /// The terminal property the OSC 666 sequence carries.
    public static let termprop = "vte.ext.cortland.agent"

    /// Wire-protocol version of the `agent_status` IPC payload, sent by the hook
    /// helper and checked by the app. Bump it when the hook contract changes —
    /// a new required field, a changed status vocabulary, a different addressing
    /// scheme — so a helper left behind by an app upgrade becomes *visible*
    /// instead of silently misreporting. (Every mismatch failure mode in this
    /// path is silent by design: a hook must never disrupt the agent.)
    ///
    /// v1: the socket transport itself — pane-addressed `agent_status` with a
    /// declared version. Helpers older than that send no version field at all.
    /// v2: the `gated` status — what a v1 helper reports as `ready` when a
    /// machine reviewer, not the human, is answering the approval request.
    public static let protocolVersion = 2

    /// What a report with no `protocol_version` field means: a pre-handshake
    /// helper (everything shipped up to and including commit 316e143). Absence
    /// is information, not an error — those helpers exist in the wild, they just
    /// can't say so.
    public static let legacyProtocolVersion = 0

    /// Whether a report came from a helper older than this build speaks.
    ///
    /// Deliberately one-directional: a *newer* (unknown) version is never stale
    /// and must never be rejected — an old app has no business refusing a report
    /// from a helper that a newer app installed, and the status vocabulary it
    /// carries is additive.
    public static func isStale(protocolVersion reported: Int?) -> Bool {
        (reported ?? legacyProtocolVersion) < protocolVersion
    }

    /// The payload key carrying `protocolVersion`. Shared so the helper that
    /// writes it and the app that reads it can't drift.
    public static let protocolVersionKey = "protocol_version"

    /// The statuses a hook may report. The raw values are what both transports
    /// put on the wire, and what `AgentStateDetector` parses.
    ///
    /// `gated` is the one status no hook config names: it is what `ready`
    /// becomes when a machine reviewer, not the human, is answering the
    /// approval request (see `effectiveStatus(requested:environment:)`), and
    /// what `busy` becomes when agy starts a tool (see `agyStatus`).
    public enum Status: String, Sendable, CaseIterable {
        case busy, ready, done, idle, gated
    }

    /// Normalizes a hook's status argument. The aliases match the ones
    /// `AgentStateDetector.state(fromStatus:)` accepts, so a config written
    /// against either vocabulary keeps working.
    public static func status(fromArgument argument: String?) -> Status? {
        switch argument?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "busy", "working", "running": return .busy
        case "ready", "prompt", "waiting", "needs-user", "needs_user": return .ready
        case "done", "finished", "complete": return .done
        case "idle", "clear", "reset": return .idle
        case "gated": return .gated
        default: return nil
        }
    }

    /// The environment variable naming whoever is answering this agent's
    /// approval requests, stamped onto the agent process at launch by whichever
    /// Cortland path injected the approval flags (shell wrapper, worker shim, or
    /// worker argv). Hooks inherit it, which is the only way the helper can know:
    /// Codex's PermissionRequest payload does not carry the effective reviewer
    /// (openai/codex#23465).
    ///
    /// Unset means Cortland did not choose the reviewer for this agent — a
    /// caller's own approval flags, or an agent started outside Cortland — and
    /// the helper must assume the human is answering.
    public static let activeApprovalReviewerEnvVar = "CORTLAND_ACTIVE_APPROVAL_REVIEWER"

    /// The `approvals_reviewer` value naming Codex's automatic safety reviewer.
    public static let autoReviewReviewer = "auto_review"

    /// The `approvals_reviewer` value naming the human.
    public static let userReviewer = "user"

    /// What a requested status actually means in `environment`.
    ///
    /// Codex fires its PermissionRequest hook for every command needing approval
    /// even under `approvals_reviewer=auto_review`, where the auto-reviewer
    /// answers and the human never types. Reporting `ready` there parks the pane
    /// on "Needs input" for the rest of the tool call: nothing flips it back,
    /// because the keystroke that normally would never happens. Such a request is
    /// reported as `gated` instead — still working, but watch the screen, because
    /// the reviewer can escalate to the human and no hook says when.
    ///
    /// Only `ready` is ever downgraded; every other status means what it says
    /// regardless of who reviews approvals.
    public static func effectiveStatus(requested: Status, environment: [String: String]) -> Status {
        guard requested == .ready,
              environment[activeApprovalReviewerEnvVar] == autoReviewReviewer else { return requested }
        return .gated
    }

    /// Claude Code's Notification hook fires both for genuine permission requests
    /// ("Claude needs your permission to use Bash") and for the idle reminder
    /// ("Claude is waiting for your input") that arrives ~60s after a turn ends.
    /// The reminder must not flip a finished agent back to "Needs input", so a
    /// `ready` carrying it is dropped — leaving the pane in whatever state the
    /// Stop hook last set.
    public static func isIdleReminder(status: Status, hookMessage: String?) -> Bool {
        guard status == .ready, let hookMessage else { return false }
        return hookMessage.lowercased().contains("waiting for your input")
    }

    /// What a status hook's argument means for agy's payload (protocol §7.5),
    /// which has no notification or permission hook to say so itself. A
    /// question agy puts to the person is a tool call, so the any-tool `busy`
    /// hook sees it first and reports `ready`. Any other tool may need a
    /// permission, which agy asks for after this hook and no hook reports, so it
    /// is `gated`: working, but watch the screen. agy's Stop with background work
    /// still going (a background command, a subagent) isn't the end of the
    /// turn: agy resumes and stops again once that work ends. A stop on an
    /// error or a limit needs the person, not a "finished" notification. Any
    /// other payload, Claude's and Codex's included, leaves `requested` as is.
    public static func agyStatus(requested: Status, payload: [String: Any]) -> Status {
        if requested == .busy {
            let event = payload["hookEventName"] as? String
            if let call = payload["toolCall"] as? [String: Any],
               call["name"] as? String == "ask_question",
               // PostToolUse means the question was answered: back to work.
               event != "PostToolUse" {
                return .ready
            }
            if event == "PreToolUse" { return .gated }
        }
        if requested == .done, let reason = payload["terminationReason"] {
            if let idle = payload["fullyIdle"] as? Bool, !idle { return .busy }
            let text = reason as? String ?? ""
            if text == "ERROR" || text.hasPrefix("MAX_") { return .ready }
        }
        return requested
    }

    /// The OSC 666 sequence for `status` — the in-band transport.
    public static func escapeSequence(for status: Status) -> String {
        "\u{001B}]666;\(termprop)=\(status.rawValue)\u{001B}\\"
    }

    /// The pane-addressed IPC command for `status` — the out-of-band transport,
    /// used when the hook has no controlling terminal to write the escape to.
    ///
    /// Carries `protocol_version` so the app can tell a helper this build shipped
    /// from one an upgrade left behind in `~/.local/bin`. `activity`: what the
    /// agent is doing. `told`: the terminal has the status already, so only the
    /// activity counts.
    public static func ipcCommand(status: Status, paneID: String, activity: AgentActivity.Report? = nil,
                                  told: Bool = false) -> [String: Any] {
        var command: [String: Any] = [
            "action": "agent_status",
            "pane_id": paneID,
            "status": status.rawValue,
            protocolVersionKey: protocolVersion
        ]
        if let activity { command[AgentActivity.key] = activity.json }
        if told { command[AgentActivity.activityOnlyKey] = true }
        return command
    }
}

/// Whose hook is calling: the pane's own agent, or one that agent started
/// inside its pane (`agy -p …` run by Claude). Every agent in a pane inherits
/// its `CORTLAND_PANE_ID`, so only the process tree tells them apart. The
/// pane's state and telemetry are its outermost agent's; an inner one's
/// reports are dropped.
public enum PaneAgent {
    /// A process on the way up from a hook to its pane.
    struct Process: Equatable {
        var parent: pid_t
        var group: pid_t
        /// The agent it runs ("claude", "codex", …), or nil.
        var agent: String?
        /// The agent is a script: an interpreter (sh, node, …) is the process.
        var isScript = false
        /// `CORTLAND_PANE_ID` in its environment. Nil when it has none or the
        /// system hides it, as it does for its own programs such as /bin/sh.
        var paneID: String?
        /// cortlandd or the app, which start every pane: the pane ends here.
        var isCortland = false
    }

    /// Agent programs by file name, and the agent each one is.
    static let programs: [String: String] = [
        "claude": "claude", "codex": "codex", "pi": "pi", "agy": "agy", "antigravity": "agy",
        "opencode": "opencode", "gemini": "gemini", "amp": "amp", "droid": "droid",
        "cursor-agent": "cursor-agent", "copilot": "copilot",
    ]

    static let interpreters: Set<String> = ["sh", "bash", "dash", "zsh", "env", "node", "bun", "deno"]

    /// Whether the hook running under `hookParent` belongs to an agent that
    /// another agent in pane `paneID` started. False when unsure: a pane that
    /// hears too much beats one that goes silent.
    public static func isInner(
        hookParent: pid_t = getppid(),
        paneID: String? = ProcessInfo.processInfo.environment["CORTLAND_PANE_ID"]
    ) -> Bool {
        isInner(hookParent: hookParent, paneID: paneID, process: process)
    }

    static func isInner(hookParent: pid_t, paneID: String?, process: (pid_t) -> Process?) -> Bool {
        var pid = hookParent
        var below: Process?
        for _ in 0..<64 where pid > 1 {
            guard let current = process(pid), !current.isCortland else { return false }
            // Past the pane's own processes, as when Cortland itself was
            // started by an agent.
            if let paneID, let other = current.paneID, other.lowercased() != paneID.lowercased() { return false }
            if current.agent != nil {
                if let below, !isLauncher(current, pid: pid, of: below) { return true }
                below = current
            }
            pid = current.parent
        }
        return false
    }

    /// Whether `outer` only launched `inner`, the same agent's real program (a
    /// `codex` node script running the codex binary). A launcher shares its
    /// process group with the program, which needs the terminal; an agent's
    /// tools run commands in a group of their own.
    private static func isLauncher(_ outer: Process, pid: pid_t, of inner: Process) -> Bool {
        outer.agent == inner.agent && outer.group == inner.group && (outer.isScript || inner.parent == pid)
    }

    /// The agent a command line runs: by the program's own name, or by the
    /// script an interpreter runs. A shell's `-c` text names none.
    static func agent(path: String, arguments: [String]) -> (name: String, isScript: Bool)? {
        func base(_ path: String) -> String { (path as NSString).lastPathComponent }
        let names = [arguments.first.map(base), base(path)].compactMap { $0 }
        if let name = names.lazy.compactMap({ programs[$0] }).first { return (name, false) }
        guard names.contains(where: interpreters.contains) else { return nil }
        for argument in arguments.dropFirst() {
            if argument.hasPrefix("-") {
                if !argument.hasPrefix("--"), argument.contains("c") { return nil }
                continue
            }
            let script = base(argument)
            return (programs[script] ?? programs[(script as NSString).deletingPathExtension]).map { ($0, true) }
        }
        return nil
    }

    /// `pid` from the kernel, or nil when it's gone or another user's.
    static func process(_ pid: pid_t) -> Process? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var found = Process(parent: pid_t(info.pbi_ppid), group: pid_t(info.pbi_pgid))
        guard let (path, arguments, environment) = commandLine(pid) else { return found }
        if let agent = agent(path: path, arguments: arguments) {
            found.agent = agent.name
            found.isScript = agent.isScript
        }
        let paneKey = "CORTLAND_PANE_ID="
        found.paneID = environment.first { $0.hasPrefix(paneKey) }.map { String($0.dropFirst(paneKey.count)) }
        found.isCortland = ["cortlandd", "Cortland"].contains((path as NSString).lastPathComponent)
        return found
    }

    /// From KERN_PROCARGS2: int32 argc, the executable's path, NUL padding,
    /// the arguments, then the environment, each ending in a NUL.
    private static func commandLine(_ pid: pid_t) -> (path: String, arguments: [String], environment: [String])? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = max(Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }), 0)
        let body = buf[4..<size]
        let path = String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
        let strings = body.drop { $0 != 0 }.drop { $0 == 0 }
            .split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        return (path, Array(strings.prefix(argc)), Array(strings.dropFirst(argc)))
    }
}
