import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import Darwin
import Foundation

// What a caller in a sandboxed pane may do on the control socket (the Linux
// repository's docs/protocol.md §1.1a). SandboxCaller has the rules the window
// shares; these find the panes they're about.
extension DaemonServer {
    func controlClient(fd: Int32, peerPid: pid_t, deadlineAt: Int) -> ControlClient {
        let pane = callerPaneForPid(peerPid)
        let standing = SandboxCaller.standing(
            inPane: pane.flatMap { findSession(paneId: $0) }.map { $0.sandbox != nil },
            selfSandboxed: SandboxCaller.selfSandboxed
        ) { SandboxCaller.isSandboxed(pid: peerPid) }
        return ControlClient(fd: fd, peerPid: peerPid, callerPane: pane, standing: standing, deadlineAt: deadlineAt)
    }

    /// The pane of a restricted caller, and its sandbox; nil once it has ended.
    func sandboxedCaller(_ client: ControlClient) -> (session: Session, sandbox: PaneLaunch.SandboxState)? {
        guard client.standing == .restricted, let pane = client.callerPane, let session = findSession(paneId: pane),
              session.exit == nil, let sandbox = session.sandbox else { return nil }
        return (session, sandbox)
    }

    func mayDrive(_ client: ControlClient, _ target: Session) -> Bool {
        guard client.restricted else { return true }
        guard let caller = sandboxedCaller(client) else { return false }
        return target === caller.session || SandboxCaller.mayDrive(caller.sandbox, target.sandbox)
    }

    /// Whether it may end or judge `worker`, by the pane it runs in. One only
    /// the window knows can't be checked here, so it may not.
    func mayDrive(_ client: ControlClient, worker: TaskBoard.Worker) -> Bool {
        guard client.restricted, let pane = worker.paneID?.uuidString.lowercased() else { return true }
        return findSession(paneId: pane).map { mayDrive(client, $0) } ?? (windowClient == nil)
    }

    /// The panes it may drive, the one it reports to, and its task's lead.
    func maySee(_ client: ControlClient, _ target: Session) -> Bool {
        guard client.restricted else { return true }
        if mayDrive(client, target) { return true }
        guard let caller = sandboxedCaller(client)?.session.paneId else { return false }
        return parentOf[caller] == target.paneId
            || taskOfWorker(paneId: caller).flatMap { tasks[$0.id] }?.leadPane.uuidString.lowercased() == target.paneId
    }

    /// Whether an `events` subscriber gets `event`: one about a pane it may see,
    /// or its own repository's queue.
    func mayHear(_ client: ControlClient, _ event: [String: JSONValue]) -> Bool {
        guard client.restricted else { return true }
        if event["type"]?.stringValue == "queue" {
            guard let workspace = sandboxedCaller(client)?.sandbox.workspace,
                  case .success(let root) = Queue.sandboxedRoot(workspace) else { return false }
            return event["root"]?.stringValue == root
        }
        let pane = event["pane_id"]?.stringValue ?? event["approval_pane_id"]?.stringValue ?? ""
        return findSession(paneId: pane).map { maySee(client, $0) } ?? false
    }

    /// Whether a task exists for this caller: a restricted one knows only those
    /// it leads or works on.
    func mayKnow(_ client: ControlClient, task id: String) -> Bool {
        guard client.restricted else { return true }
        guard let caller = client.callerPane else { return false }
        if let task = tasks[id] {
            return task.leadPane.uuidString.lowercased() == caller || taskOfWorker(paneId: caller)?.id == id
        }
        return evictedTask(matching: id)?.leadPane.lowercased() == caller
    }

    /// Only the person, or cortlandd for them, says these.
    private static let ignoredFields = [
        "env", "sandbox_trust", "sandbox_ro", "sandbox_rw", "worktree_repo", "replaces", "inherit_sandbox",
        "new_tab_title", "raise", "close_tab", "queue_draft", "queue_draft_by",
    ]
    private static let driven: Set<String> = [
        "pane_focus", "pane_close", "pane_send_text", "pane_run", "pane_send_key", "pane_read", "pane_rename",
        "pane_split", "wait_output", "wait_children", "agent_status", "report_telemetry", "reset_telemetry", "show_diff",
        "verify_run",
    ]
    private static let seen: Set<String> = [
        "pane_message", "wait_agent_status", "pane_sandbox_info", "pane_current", "agent_summary", "events",
    ]
    private static let ownPaneByDefault: Set<String> = ["pane_current", "pane_sandbox_info", "wait_children", "verify_run"]

    /// `request` as a restricted caller may make it: without the fields that
    /// aren't its to set, and with the pane it names found among those it may
    /// use. The queue, tasks, worktrees and splits have more of their own.
    func restrict(_ request: [String: JSONValue], action: String,
                  from client: ControlClient) -> Result<[String: JSONValue], SandboxCaller.Refusal> {
        func refuse(_ why: String) -> Result<[String: JSONValue], SandboxCaller.Refusal> { .failure(.init(why)) }
        guard let caller = sandboxedCaller(client) else { return refuse(SandboxCaller.unknownPane(action)) }
        if SandboxCaller.refusedActions.contains(action) { return refuse(SandboxCaller.refusal(action)) }
        if action == "open_url", let refusal = SandboxCaller.linkRefusal(request["url"]?.stringValue ?? "", from: caller.sandbox) {
            return .failure(refusal)
        }
        var req = request
        for field in Self.ignoredFields { req.removeValue(forKey: field) }
        // On a pane_close, the window's "even alone in its tab".
        if action == "pane_close" { req.removeValue(forKey: "force") }

        if Self.driven.contains(action) || Self.seen.contains(action) {
            if let named = req["pane_id"] {
                guard let raw = named.stringValue, !raw.isEmpty else { return refuse("Invalid arguments for command: \(action)") }
                let target: Session?
                if UUID(uuidString: raw) != nil {
                    target = findSession(paneId: raw)
                } else {
                    switch PaneNames.resolve(raw, in: paneDirectory(for: client)) {
                    case .success(let id): target = findSession(paneId: id)
                    case .failure(let error): return refuse(error.message)
                    }
                }
                // One cortlandd doesn't run is the window's own, so not sandboxed.
                guard let target, Self.driven.contains(action) ? mayDrive(client, target) : maySee(client, target) else {
                    return refuse(SandboxCaller.paneRefusal)
                }
                // What an agent does is its own hooks' to say.
                if action == "agent_status", req[AgentActivity.key] != nil, target !== caller.session {
                    return refuse(SandboxCaller.paneRefusal)
                }
                // Its workers' news is of its tasks, and goes to one waiter only.
                if action == "wait_children", target !== caller.session { return refuse(SandboxCaller.childrenRefusal) }
                req["pane_id"] = .string(target.paneId)
            } else if Self.ownPaneByDefault.contains(action) {
                req["pane_id"] = .string(caller.session.paneId)
            } else if action == "show_diff" {
                return refuse(SandboxCaller.paneRefusal)
            }
        }
        switch action {
        case "show_diff":
            let pane = req["pane_id"]?.stringValue ?? ""
            guard SandboxCaller.mayShow(req["path"]?.stringValue ?? "", from: caller.sandbox, paneID: pane,
                                        ownPane: pane == caller.session.paneId) else {
                return refuse(SandboxCaller.pathRefusal(caller.sandbox))
            }
        case "new_tab":
            switch SandboxCaller.directory(for: caller.sandbox, requested: req["cwd"]?.stringValue,
                                           fallback: caller.session.currentCwd, home: daemonHomeDirectory()) {
            case .success(let folder): req["cwd"] = .string(folder)
            case .failure(let refusal): return .failure(refusal)
            }
        default:
            break
        }
        return .success(req)
    }
}
