import Foundation
import CortlandIPCCore
import CortlandProof

// Invoked by an agent's status hooks (Claude Code, Codex, Pi, agy) to tell Cortland
// what the agent is doing: busy on a prompt, waiting on the user, done, gone.
//
// Two transports, tried in order (see AgentStatusReport for the why):
//   1. an OSC 666 escape written to /dev/tty, which the pane's terminal picks
//      out of its own output stream, and
//   2. the Cortland control socket, addressed to $CORTLAND_PANE_ID — the only
//      route open to a hook process spawned without a controlling terminal,
//      which is how Claude Code spawns them.
//
// A busy report also says what the agent is doing, as one of a few kinds
// (AgentActivity): never the command, the path or the prompt. Only the socket
// carries that.
//
// A hook must never disrupt the agent: every failure path exits 0 silently.

// The edit-gate subcommand is a different animal from a status report: it
// blocks on a human decision and answers Claude Code's permission question.
// Dispatched before status parsing so the two share the binary (and therefore
// the install/refresh machinery) without sharing a code path.
if CommandLine.arguments.dropFirst().first == "edit-gate" {
    exit(EditGateCommand.run())
}

let requestedStatus: AgentStatusReport.Status
if let parsed = AgentStatusReport.status(fromArgument: CommandLine.arguments.dropFirst().first) {
    requestedStatus = parsed
} else {
    FileHandle.standardError.write(Data("usage: cortland-agent-status busy|ready|done|idle|edit-gate\n".utf8))
    exit(2)
}

/// The hook payload on stdin, if any. Hooks always receive JSON on stdin, so
/// we only read when stdin is a pipe (never a TTY, which would block an
/// interactive invocation).
func hookPayload() -> [String: Any] {
    guard isatty(FileHandle.standardInput.fileDescriptor) == 0 else { return [:] }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty,
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return json
}

let payload = hookPayload()

// The pane's state is its outermost agent's: one that agent started inside
// the pane says nothing about it.
if PaneAgent.isInner() { exit(0) }

// agy has no notification hook, so its payload says when busy or done means
// something else (protocol §7.5).
// Claude's Stop with a background command still going isn't the end of the
// turn either: Claude wakes again when it exits.
let refinedStatus = AgentStatusReport.claudeStatus(
    requested: AgentStatusReport.agyStatus(requested: requestedStatus, payload: payload),
    payload: payload,
    hasBackgroundShell: { ClaudeBackgroundShell.isRunning() }
)

if AgentStatusReport.isIdleReminder(status: refinedStatus, hookMessage: payload["message"] as? String) {
    exit(0)
}

// A `ready` fired under a machine reviewer is not the human's cue. The reviewer
// is named by the environment the agent was launched with, which this hook
// inherits — the hook payload itself does not carry it.
let status = AgentStatusReport.effectiveStatus(
    requested: refinedStatus,
    environment: ProcessInfo.processInfo.environment
)

/// Writes the OSC 666 sequence to the controlling terminal. False when there
/// isn't one — a hook spawned detached from the pane's tty (Claude Code) opens
/// /dev/tty with ENXIO, and the report has to go around through the socket.
func reportOverTTY(_ status: AgentStatusReport.Status) -> Bool {
    guard let data = AgentStatusReport.escapeSequence(for: status).data(using: .utf8),
          let tty = FileHandle(forWritingAtPath: "/dev/tty") else { return false }
    defer { try? tty.close() }
    do {
        try tty.write(contentsOf: data)
        return true
    } catch {
        return false
    }
}

/// Reports over Cortland's control socket, addressed to the pane whose shell the
/// hook ran in. False when not running inside a Cortland pane (no pane ID in the
/// environment) or the app isn't listening. `told`: the terminal has the status.
func reportOverSocket(_ status: AgentStatusReport.Status, activity: AgentActivity.Report?, told: Bool) -> Bool {
    guard let paneID = ProcessInfo.processInfo.environment["CORTLAND_PANE_ID"],
          !paneID.isEmpty else { return false }
    return CortlandIPCClient().sendFireAndForget(
        AgentStatusReport.ipcCommand(status: status, paneID: paneID, activity: activity, told: told)
    )
}

// agy's `gated` is a `busy` too, unlike Codex's, which was a `ready`.
let activity = status == .busy || (status == .gated && requestedStatus == .busy)
    ? AgentActivity.report(payload: payload, busy: true, home: ProcessInfo.processInfo.environment["HOME"] ?? "")
    : nil
let told = reportOverTTY(status)
if !told || activity != nil {
    _ = reportOverSocket(status, activity: activity, told: told)
}

/// Cortland's answer about the task of the pane this hook runs in (it finds the
/// pane from the process), or nil when there is none within 2 seconds.
func callerTaskStatus() -> [String: Any]? {
    guard case .matched(let line) = CortlandIPCClient().waitForLine(
        ["action": "task_status"], timeoutMS: 2000, matches: { _ in true }
    ) else { return nil }
    return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
}

// After the report, so the pane is busy at once. An agent that has stopped
// listening must not end this with a signal.
if let note = ProofPromptHook.output(
    payload: payload,
    paneID: ProcessInfo.processInfo.environment["CORTLAND_PANE_ID"],
    taskStatus: callerTaskStatus
) {
    signal(SIGPIPE, SIG_IGN)
    try? FileHandle.standardOutput.write(contentsOf: note)
}
