import CortlandCore
import CortlandDaemonProtocol
import Foundation

/// A caller in a sandboxed pane, which asks for less than any other.
nonisolated struct SandboxedCaller: Sendable {
    let paneID: UUID
    let sandbox: PaneLaunch.SandboxState
}

// The rules for a caller in a sandboxed pane (SandboxCaller), for requests to
// the window: on its own control socket, and those cortlandd forwards.
extension AutomationCoordinator {
    /// How `paneID`'s program is sandboxed; nil when it isn't, or has no pane
    /// here and no headless worker.
    private func sandbox(of paneID: UUID) -> PaneLaunch.SandboxState? {
        if let pane = automationPane(id: paneID)?.pane { return pane.terminalViewController?.sandbox }
        return headless.all.first { $0.paneID == paneID }?.sandbox
    }

    /// Who asks: nil for a caller held to nothing here.
    /// - Parameter processSandboxed: whether the process was, as it connected.
    func sandboxedCaller(
        process pid: pid_t, processSandboxed: Bool, action: String
    ) -> Result<SandboxedCaller?, SandboxCaller.Refusal> {
        let pane = callerPane(pid)
        let sandbox = pane.flatMap { sandbox(of: $0) }
        switch SandboxCaller.standing(inPane: pane.map { _ in sandbox != nil }, selfSandboxed: SandboxCaller.selfSandboxed,
                                      isSandboxed: { processSandboxed }) {
        case .unrestricted: return .success(nil)
        case .refused: return .failure(.init(SandboxCaller.unknownPane(action)))
        case .restricted:
            guard let pane, let sandbox else { return .failure(.init(SandboxCaller.unknownPane(action))) }
            return .success(SandboxedCaller(paneID: pane, sandbox: sandbox))
        }
    }

    /// The same for a request cortlandd forwards, which says whose it is.
    func sandboxedCaller(forwarded msg: ForwardRequestMessage) -> Result<SandboxedCaller?, SandboxCaller.Refusal> {
        guard msg.restricted else { return .success(nil) }
        guard let pane = msg.callerPane.flatMap(UUID.init(uuidString:)), let sandbox = sandbox(of: pane) else {
            return .failure(.init(SandboxCaller.unknownPane(msg.request["action"]?.stringValue ?? "")))
        }
        return .success(SandboxedCaller(paneID: pane, sandbox: sandbox))
    }

    /// Where a pane it opens starts. A host's folders aren't on this Mac, so
    /// they're compared as written; the host holds the pane to its workspace.
    func directory(for caller: SandboxedCaller, requested: String?, fallback: String) -> Result<String, SandboxCaller.Refusal> {
        if RemoteWindow.current != nil {
            return SandboxCaller.directory(for: caller.sandbox, requested: requested, fallback: fallback, home: "",
                                           realPath: Queue.cleanPath)
        }
        return SandboxCaller.directory(for: caller.sandbox, requested: requested, fallback: fallback, home: NSHomeDirectory())
    }

    func mayDrive(_ caller: SandboxedCaller?, _ target: UUID) -> Bool {
        guard let caller else { return true }
        return target == caller.paneID || SandboxCaller.mayDrive(caller.sandbox, sandbox(of: target))
    }

    /// The panes it may drive, the one it reports to, and its task's lead.
    func maySee(_ caller: SandboxedCaller?, _ target: UUID) -> Bool {
        guard let caller else { return true }
        return mayDrive(caller, target) || desk.parentOf[caller.paneID] == target
            || desk.task(ofWorker: caller.paneID).flatMap { desk.tasks[$0.id] }?.leadPane == target
    }

    /// Whether a task exists for this caller: a sandboxed one knows only those
    /// it leads or works on.
    func mayKnow(_ caller: SandboxedCaller?, task id: String) -> Bool {
        guard let caller else { return true }
        return desk.tasks[id]?.leadPane == caller.paneID || desk.task(ofWorker: caller.paneID)?.id == id
    }

    /// The panes `caller` may see now, as events name them; nil for all.
    func visiblePanes(_ caller: SandboxedCaller?) -> Set<String>? {
        guard let caller else { return nil }
        let panes = (host?.automationTabs ?? []).flatMap(\.panes).map(\.id) + headless.all.map(\.paneID)
        return Set(panes.filter { maySee(caller, $0) }.map { $0.uuidString.lowercased() })
    }

    /// `command` as a sandboxed caller may give it, with the panes it names
    /// found among those it may use. Lists, tasks and splits have more of their own.
    func restrict(_ command: IPCCommandType, from caller: SandboxedCaller) -> Result<IPCCommandType, SandboxCaller.Refusal> {
        typealias Allowed = Result<IPCCommandType, SandboxCaller.Refusal>
        func refuse(_ action: String) -> Allowed { .failure(.init(SandboxCaller.refusal(action))) }
        func pane(_ ref: PaneRef, _ may: (SandboxedCaller?, UUID) -> Bool, _ then: (PaneRef) -> IPCCommandType) -> Allowed {
            switch resolvePane(ref, for: caller) {
            case .failure(let error): return .failure(.init(error.message))
            case .success(let id):
                return may(caller, id) ? .success(then(.id(id))) : .failure(.init(SandboxCaller.paneRefusal))
            }
        }
        let own = PaneRef.id(caller.paneID)

        switch command {
        case .ping, .paneList, .agentList, .agentSummary(paneID: nil), .task, .worktreeList:
            return .success(command)
        case .focusAttention: return refuse("focus_attention")
        case .approvalList: return refuse("approval_list")
        case .approvalResolve: return refuse("approval_resolve")
        case .worktreeRemove: return refuse("worktree_remove")
        case .worktreePrune: return refuse("worktree_prune")
        case .extensionValidate: return refuse("extension_validate")
        case .extensionInstall: return refuse("extension_install")
        case .extensionUpdate: return refuse("extension_update")
        case .agentReady: return refuse("agent_ready")
        case .agentBusy: return refuse("agent_busy")
        case .agentDone: return refuse("agent_done")
        case .agentIdle: return refuse("agent_idle")
        case .verifyRun(let ref, let wait): return pane(ref ?? own, mayDrive) { .verifyRun(paneID: $0, wait: wait) }

        case .newTab(let cwd, let command):
            let fallback = automationPane(id: caller.paneID)?.pane.resolvedWorkingDirectory() ?? ""
            return directory(for: caller, requested: cwd, fallback: fallback)
                .map { .newTab(cwd: $0, command: command) }
        case .showDiff(let paneID, let path, _, _):
            guard let paneID, mayDrive(caller, paneID) else { return .failure(.init(SandboxCaller.paneRefusal)) }
            guard SandboxCaller.mayShow(path, from: caller.sandbox, paneID: paneID.uuidString,
                                        ownPane: paneID == caller.paneID) else {
                return .failure(.init(SandboxCaller.pathRefusal(caller.sandbox)))
            }
            return .success(command)
        case .agentStatus(let paneID, _), .reportTelemetry(let paneID, _, _, _), .resetTelemetry(let paneID, _, _):
            return mayDrive(caller, paneID) ? .success(command) : .failure(.init(SandboxCaller.paneRefusal))

        case .agentSummary(let ref?): return pane(ref, maySee) { .agentSummary(paneID: $0) }
        case .paneCurrent(let ref): return pane(ref ?? own, maySee) { .paneCurrent(paneID: $0) }
        case .paneMessage(let ref, let text): return pane(ref, maySee) { .paneMessage(paneID: $0, text: text) }
        case .waitAgentStatus(let ref, let status, let timeoutMS):
            return pane(ref, maySee) { .waitAgentStatus(paneID: $0, status: status, timeoutMS: timeoutMS) }

        case .paneSplit(let ref, let direction, let cwd, let command, let focus, let worktree, let name, let report, _, let network):
            return pane(ref, mayDrive) {
                .paneSplit(paneID: $0, direction: direction, cwd: cwd, command: command, focus: focus, worktree: worktree,
                           name: name, report: report, sandbox: true, sandboxNetwork: network)
            }
        case .waitChildren(let ref, let timeoutMS):
            // Another pane's workers' news is of its tasks, and goes to one waiter only.
            return pane(ref ?? own, mayDrive) { .waitChildren(paneID: $0, timeoutMS: timeoutMS) }.flatMap {
                if case .waitChildren(own, _) = $0 { return .success($0) }
                return .failure(.init(SandboxCaller.childrenRefusal))
            }
        case .paneRename(let ref, let name): return pane(ref, mayDrive) { .paneRename(paneID: $0, name: name) }
        case .paneFocus(let ref): return pane(ref, mayDrive) { .paneFocus(paneID: $0) }
        // Never "even alone in its tab", which is cortlandd's to ask.
        case .paneClose(let ref, _): return pane(ref, mayDrive) { .paneClose(paneID: $0, force: false) }
        case .paneSendText(let ref, let text): return pane(ref, mayDrive) { .paneSendText(paneID: $0, text: text) }
        case .paneRun(let ref, let text): return pane(ref, mayDrive) { .paneRun(paneID: $0, text: text) }
        case .paneSendKey(let ref, let key): return pane(ref, mayDrive) { .paneSendKey(paneID: $0, key: key) }
        case .paneRead(let ref, let source, let lines, let json, let since):
            return pane(ref, mayDrive) { .paneRead(paneID: $0, source: source, lines: lines, json: json, since: since) }
        case .waitOutput(let ref, let match, let timeoutMS):
            return pane(ref, mayDrive) { .waitOutput(paneID: $0, match: match, timeoutMS: timeoutMS) }
        }
    }
}
