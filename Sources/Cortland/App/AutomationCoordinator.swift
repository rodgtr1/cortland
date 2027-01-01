import AppKit
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandProof
import CortlandTelemetryCore

/// The surface `AutomationCoordinator` needs from the window controller to
/// resolve panes and drive the UI. MainWindowController stays the source of
/// truth for tabs/panes/window; the coordinator only reads through this seam,
/// so the IPC translation, wait logic, and diff-approval queue can live outside
/// the 1,900-line controller.
protocol AutomationHost: DiffApprovalHost {
    /// All tabs, in order. The active one is identified by `activeAutomationTabID`.
    var automationTabs: [TabModel] { get }
    /// ID of the tab the user is currently looking at (drives `focused`).
    var activeAutomationTabID: UUID? { get }
    /// Effective telemetry rate card ([telemetry] overrides merged over the
    /// built-in defaults), used to price per-pane token usage.
    var telemetryRates: [String: TelemetryRate] { get }
    /// `[diff] context_lines`, for the edits `approval_list` shows.
    var diffContextLines: Int { get }

    func automationSplitController(forTab tabID: UUID) -> PaneSplitController?
    func automationCreateNewTab(workingDirectory: String?)
    func automationCreateNewTab(workingDirectory: String?, sandbox: PaneSandboxChoice)
    /// A tab running `command`, behind the one in front: a queue's new lead.
    func automationOpenBackgroundTab(title: String, workingDirectory: String, command: [String],
                                     sandbox: PaneSandboxChoice) -> (TabModel, PaneModel)?
    /// Closes the pane without asking, and its tab if it's alone there.
    func automationClosePane(_ pane: PaneModel)
    func automationOpenFile(_ url: URL)
    func automationSetActiveTabAgentState(_ state: AgentState)
    /// `verify_run`: runs the checks for the pane's repository; `done` gets
    /// the run's start, its results (`wait`), or why it can't run.
    func automationRunChecks(paneID: UUID, wait: Bool, done: @escaping (VerifyModel.ControlReply) -> Void)
    /// cortlandd's own checks requests for a pane's checkout (verify_narrow,
    /// verify_baseline, verify_narrow_baseline, verify_baseline_stop):
    /// `answer` gets the whole response.
    func automationVerifyForwarded(_ request: [String: JSONValue], answer: @escaping ([String: JSONValue]) -> Void)
    /// A headless worker was kept as a tab: its checks, as cortlandd knew
    /// them (`checks_released`), are this window's now.
    func automationChecksReleased(paneID: UUID, checks: [String: JSONValue])
    /// `cortland-ctl attention`: bring the window forward on `paneID` (a
    /// pane, or a headless worker's agent view), and the Agents panel when
    /// edits wait for review.
    func automationRaiseAttention(paneID: UUID?, approvals: Bool)
}

extension AutomationHost {
    var diffContextLines: Int { DiffConfig().contextLines }
    func automationCreateNewTab(workingDirectory: String?, sandbox: PaneSandboxChoice) {}
    func automationOpenBackgroundTab(title: String, workingDirectory: String, command: [String],
                                     sandbox: PaneSandboxChoice) -> (TabModel, PaneModel)? { nil }
    func automationClosePane(_ pane: PaneModel) {}
    func automationRaiseAttention(paneID: UUID?, approvals: Bool) {}
    func automationChecksReleased(paneID: UUID, checks: [String: JSONValue]) {}

    func automationRunChecks(paneID: UUID, wait: Bool, done: @escaping (VerifyModel.ControlReply) -> Void) {
        done(.failed("Checks aren't available in this window"))
    }

    func automationVerifyForwarded(_ request: [String: JSONValue], answer: @escaping ([String: JSONValue]) -> Void) {
        answer(["ok": .bool(false), "error": .string("checks aren't available in this window")])
    }
}

/// Translates IPC commands (from `cortland-ctl` and the edit-approval hook)
/// into operations on the live pane tree, and is the lone event-stream emit
/// site. Hook edit approvals are delegated to
/// `DiffApprovalCoordinator`. Extracted from MainWindowController — see
/// AutomationHost for the seam back to it.
final class AutomationCoordinator: NSObject, IPCServerDelegate {
    private(set) weak var host: AutomationHost?

    /// Workers that report back, messages between panes, and tasks.
    let desk = WorkerDesk()

    /// Connected when `cortlandd` owns the control socket (Step 2a).
    private(set) var daemonControlClient: DaemonControlClient?
    /// True when attached to a Step-2b cortlandd that owns tasks, mail, and worktrees.
    var daemonOwnsTasks: Bool {
        // A host's tasks stay its own while it's away.
        RemoteWindow.current != nil || daemonControlClient?.isAttached == true && daemonControlClient?.ownsTasks == true
    }
    /// IDs of tasks and child panes currently owned by `cortlandd` (as opposed to
    /// local in-process LocalPty tasks owned by the window).
    var daemonTaskIDs: Set<String> = []
    var daemonParentChildren: Set<UUID> = []

    func isDaemonOwnedTask(_ taskID: String) -> Bool {
        daemonOwnsTasks && daemonTaskIDs.contains(taskID)
    }
    private var applyingDaemonState = false
    /// The pane whose request cortlandd forwarded, while it's carried out.
    private(set) var forwardedCaller: UUID?

    /// Owns the hook diff-approval queue, review presentation, and per-pane
    /// "approve & remember" grants. Reports the diff lifecycle back through
    /// `emitDiffEvent` so this coordinator stays the lone event-emit site, and
    /// flips a pane's agent status while its edit waits at the desk through
    /// `setPaneParked`.
    private lazy var diffApproval = DiffApprovalCoordinator(
        host: host,
        onParkedStatusChange: { [weak self] paneID, parked in
            self?.setPaneParked(paneID, parked: parked)
        }
    ) { [weak self] path, decision in
        self?.emitDiffEvent(path: path, decision: decision)
    }

    /// How many edit-gate entries are currently parked at the desk per pane, so
    /// the pane only returns to "working" once its LAST parked edit resolves —
    /// a pane can't normally have two (its hook blocks), but the count keeps the
    /// flip balanced if it ever does.
    private var parkedApprovalCounts: [UUID: Int] = [:]

    /// Latest telemetry (model, tokens, est. cost) per pane, reported by the
    /// `cortland-telemetry` hook helper. Written on the main thread (the IPC
    /// delegate hops there); read by the agents-panel dashboard (P3).
    private(set) var paneTelemetry: [UUID: TranscriptUsage] = [:]

    /// Workers cortlandd runs with no pane, from its attach snapshot and
    /// state events. The Agents inbox lists them.
    private(set) var headless = HeadlessWorkers()
    /// Proof that panes on no task sent (`cortland-ctl proof`), as cortlandd
    /// keeps it until their next turn; a worker's is on its task.
    private(set) var paneProofs: [UUID: JSONObject] = [:]

    /// The CLI each pane's telemetry hook says it is (claude/codex/agy).
    /// More reliable than the foreground program name (agy may run under
    /// node or bun) or the model id (agy can run Claude and GPT models).
    private(set) var paneReportedAgent: [UUID: SessionAgent] = [:]

    /// The agent session each pane is in, by the log its telemetry hook
    /// reports. A title is kept for its log, so a pane that moves to a new
    /// session (/clear, a second agent) drops it.
    var paneSessionLog: [UUID: String] = [:]
    /// Titles sessions for the Agents panel; nil when `[session_titles]` is
    /// off (or not yet applied), which leaves rows on their tab titles.
    private var sessionTitleQueue: LiveSessionTitleQueue?
    private var sessionTitlesConfig: SessionTitlesConfig?

    /// In-flight `wait agent-status` requests, resolved by the
    /// PaneAgentStateChanged push rather than a poll. Keyed by request id so a
    /// fired deadline and a matching transition can't both resolve one twice.
    /// How an in-flight wait ended. `paneClosed` exists so a wait whose target
    /// pane disappears fails immediately with a real error, instead of leaving
    /// the client blocked until its full timeout elapses.
    enum WaitOutcome {
        case matched
        case timedOut
        case paneClosed
    }

    private struct StatusWait {
        let paneID: UUID
        let target: AgentState
        let completion: (WaitOutcome) -> Void
        let deadlineTimer: Timer
    }
    private var statusWaits: [UUID: StatusWait] = [:]

    /// In-flight `wait output` requests. The terminal does the incremental
    /// matching; this just holds the deadline + completion and the matcher
    /// handle so a fired deadline can cancel it.
    private struct OutputWait {
        let completion: (WaitOutcome) -> Void
        let deadlineTimer: Timer
        weak var terminal: TerminalViewController?
        let matcherID: UUID
    }
    private var outputWaits: [UUID: OutputWait] = [:]

    init(host: AutomationHost) {
        self.host = host
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneAgentStateChanged(_:)),
            name: .paneAgentStateChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneCommandStatusChanged(_:)),
            name: .paneCommandStatusChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneDidClose(_:)),
            name: .paneDidClose,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(terminalProcessDidExit(_:)),
            name: .terminalProcessDidExit,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(terminalSessionReopened(_:)),
            name: .terminalSessionReopened,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Called from the host's windowWillClose. Don't strand hook processes
    /// blocked on approval: cancel the visible sheet and resolve the queue.
    func prepareForWindowClose() {
        diffApproval.prepareForWindowClose()
    }

    // MARK: - Pane resolution

    func automationPane(id: UUID) -> (tab: TabModel, pane: PaneModel, controller: PaneSplitController)? {
        guard let host else { return nil }
        for tab in host.automationTabs {
            guard let pane = tab.panes.first(where: { $0.id == id }),
                  let controller = host.automationSplitController(forTab: tab.id) else { continue }
            return (tab, pane, controller)
        }
        return nil
    }

    private func activeAutomationContext() -> (tab: TabModel, pane: PaneModel, controller: PaneSplitController)? {
        guard let host,
              let tabID = host.activeAutomationTabID,
              let tab = host.automationTabs.first(where: { $0.id == tabID }),
              let pane = tab.activePane,
              let controller = host.automationSplitController(forTab: tabID) else { return nil }
        return (tab, pane, controller)
    }

    // MARK: - Pane names and short ids

    /// Every open pane as the resolver sees it, in tab and pane order.
    /// - Parameter caller: only the panes it may see, by the worker ids it may know.
    func paneDirectory(for caller: SandboxedCaller? = nil) -> [PaneNames.Pane] {
        guard let host else { return [] }
        return host.automationTabs.flatMap { tab in
            tab.panes.filter { maySee(caller, $0.id) }.map {
                PaneNames.Pane(
                    id: $0.id.uuidString.lowercased(),
                    name: $0.name ?? "",
                    tabID: tab.id.uuidString.lowercased(),
                    tabTitle: tab.title,
                    alias: desk.task(ofWorker: $0.id).flatMap {
                        mayKnow(caller, task: $0.id) ? desk.tasks[$0.id]?.workers[$0.index].id : nil
                    } ?? ""
                )
            }
        }
    }

    /// The pane id `ref` names. An id passes through untouched, so each
    /// handler keeps its own not-found message for it.
    /// - Parameter caller: only the panes it may see answer to a name.
    func resolvePane(_ ref: PaneRef, for caller: SandboxedCaller? = nil) -> Result<UUID, PaneNames.ResolveError> {
        switch ref {
        case .id(let id):
            return .success(id)
        case .reference(let reference):
            return PaneNames.resolve(reference, in: paneDirectory(for: caller), allIDs: PaneModel.liveIDs).flatMap { id in
                UUID(uuidString: id).map { .success($0) } ?? .failure(PaneNames.ResolveError("Pane not found"))
            }
        }
    }

    /// The resolved pane id, or nil after answering the request with why not.
    private func resolvedPaneID(_ ref: PaneRef, orFail completion: @escaping @Sendable (IPCResponse) -> Void) -> UUID? {
        switch resolvePane(ref) {
        case .success(let id):
            return id
        case .failure(let error):
            completion(IPCResponse(ok: false, error: error.message))
            return nil
        }
    }

    /// Why `pane` can't be called `raw`, or nil when it can.
    func renameError(for pane: PaneModel, to raw: String) -> String? {
        nameError(raw, except: pane.id.uuidString.lowercased())
    }

    /// Why a pane can't be called `raw`, or nil when it can: the naming rules,
    /// and no open pane other than `ownID` holding the name or having it as
    /// its short id. `ownID` is nil for a pane that doesn't exist yet.
    func nameError(_ raw: String, except ownID: String?) -> String? {
        let name: String
        switch PaneNames.normalized(raw) {
        case .success(let normalized): name = normalized
        case .failure(let error): return error.message
        }
        guard !name.isEmpty else { return nil }
        let directory = paneDirectory()
        if PaneNames.holder(of: name, in: directory, except: ownID) != nil {
            return "Another pane is already named \"\(name)\""
        }
        let allIDs = PaneModel.liveIDs
        if directory.contains(where: {
            $0.id != ownID && PaneNames.shortID($0.id, allIDs: allIDs).caseInsensitiveCompare(name) == .orderedSame
        }) {
            return "\"\(name)\" is pane #\(name)'s short id; pick another name"
        }
        return nil
    }

    /// Names `pane` (an empty name clears it). Returns the error instead when
    /// the name breaks a rule, leaving the pane as it was.
    @discardableResult
    func renamePane(_ pane: PaneModel, to raw: String) -> String? {
        if let error = renameError(for: pane, to: raw) { return error }
        guard case .success(let name) = PaneNames.normalized(raw) else { return nil }
        pane.name = name.isEmpty ? nil : name
        notifyDaemonPaneMeta(pane: pane)
        return nil
    }

    /// - Parameter caller: who asks; the pane's tasks are left out unless it may know them.
    private func automationPaneInfo(tab: TabModel, pane: PaneModel, controller: PaneSplitController,
                                    for caller: SandboxedCaller?) -> IPCPaneInfo {
        let type: String
        switch pane.paneType {
        case .terminal: type = "terminal"
        case .editor: type = "editor"
        case .uncommittedChanges: type = "uncommitted_changes"
        case .queue: type = "queue"
        }
        let pid = pane.terminalViewController?.shellProcessID ?? 0
        let workerRef = desk.task(ofWorker: pane.id).flatMap { mayKnow(caller, task: $0.id) ? $0 : nil }
        let worker = workerRef.flatMap { desk.tasks[$0.id]?.workers[$0.index] }
        return IPCPaneInfo(
            paneID: pane.id.uuidString.lowercased(),
            tabID: tab.id.uuidString.lowercased(),
            type: type,
            cwd: pane.resolvedWorkingDirectory(),
            focused: controller.activePaneID == pane.id && tab.id == host?.activeAutomationTabID,
            agentStatus: pane.agentState.rawValue,
            processID: pid > 0 ? Int32(pid) : nil,
            shortID: PaneModel.shortID(for: pane.id),
            name: pane.name,
            tab: tab.title.isEmpty ? nil : tab.title,
            parent: desk.parentOf[pane.id]?.uuidString.lowercased(),
            task: workerRef?.id,
            worker: worker?.id,
            role: worker.flatMap { $0.role.isEmpty ? nil : $0.role },
            taskStatus: worker?.status,
            leads: desk.tasks.values.first { $0.leadPane == pane.id && !$0.done && mayKnow(caller, task: $0.id) }?.id,
            sandboxed: pane.terminalViewController?.sandbox != nil,
            sandboxRoot: pane.terminalViewController?.sandbox?.workspace
        )
    }

    /// Drops telemetry for panes no longer present in any tab so the map can't
    /// grow without bound across a long session of transient panes/worktrees.
    /// `keepID` (the pane that just reported) is always retained, since a pane
    /// can report telemetry mid-churn before it's attached to a tab.
    private func pruneStaleTelemetry(keeping keepID: UUID) {
        guard let host else { return }
        var live = Set(host.automationTabs.flatMap { $0.panes.map(\.id) }).union(headless.paneIDs)
        live.insert(keepID)
        paneTelemetry = paneTelemetry.filter { live.contains($0.key) }
        paneReportedAgent = paneReportedAgent.filter { live.contains($0.key) }
    }

    /// Records the agent a telemetry report names, when it names a known one.
    private func noteReportedAgent(paneID: UUID, agent: String?) {
        guard let known = LiveSessionTitles.agent(named: agent) else { return }
        paneReportedAgent[paneID] = known
    }

    private func allAutomationPaneInfo(_ sandboxedCaller: SandboxedCaller?) -> [IPCPaneInfo] {
        guard let host else { return [] }
        return host.automationTabs.flatMap { tab -> [IPCPaneInfo] in
            guard let controller = host.automationSplitController(forTab: tab.id) else { return [] }
            return tab.panes.filter { maySee(sandboxedCaller, $0.id) }
                .map { automationPaneInfo(tab: tab, pane: $0, controller: controller, for: sandboxedCaller) }
        }
    }

    // MARK: - Output waits (incremental match, not poll)

    /// Resolves when `match` appears in the terminal's output stream. The
    /// terminal matches each chunk incrementally; we only own the deadline and
    /// the completion. Replaces a 100ms timer that re-scanned the whole buffer
    /// and could miss a string that scrolled past the ring between two polls.
    private func waitForOutput(
        terminal: TerminalViewController,
        match: String,
        timeoutMS: Int,
        completion: @escaping (WaitOutcome) -> Void
    ) {
        let id = UUID()
        // Added to .common modes (not the default scheduledTimer, which only
        // runs in .default mode) so the deadline still fires while the main run
        // loop is in a modal/event-tracking mode.
        let timer = Timer(timeInterval: Double(timeoutMS) / 1000, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.resolveOutputWait(id, outcome: .timedOut) }
        }
        RunLoop.main.add(timer, forMode: .common)
        guard let matcherID = terminal.registerOutputMatcher(match, onMatch: { [weak self] in
            self?.resolveOutputWait(id, outcome: .matched)
        }) else {
            // Already present — resolve now without registering.
            timer.invalidate()
            completion(.matched)
            return
        }
        outputWaits[id] = OutputWait(completion: completion, deadlineTimer: timer, terminal: terminal, matcherID: matcherID)
    }

    private func resolveOutputWait(_ id: UUID, outcome: WaitOutcome) {
        guard let wait = outputWaits.removeValue(forKey: id) else { return }
        wait.deadlineTimer.invalidate()
        wait.terminal?.cancelOutputMatcher(wait.matcherID)
        wait.completion(outcome)
    }

    // MARK: - Agent-status waits (push, not poll)

    /// Resolves when the pane reaches `target` — driven by the
    /// PaneAgentStateChanged notification, with a one-shot deadline timer as the
    /// only fallback. Replaces a 100ms poll that woke thousands of times on a
    /// long timeout even though every transition already fires the push.
    private func waitForAgentStatus(
        paneID: UUID,
        target: AgentState,
        timeoutMS: Int,
        completion: @escaping (WaitOutcome) -> Void
    ) {
        if automationPane(id: paneID)?.pane.agentState == target {
            completion(.matched)
            return
        }
        let id = UUID()
        // .common modes so the deadline fires even during modal/tracking runloop
        // modes (scheduledTimer would only run in .default).
        let timer = Timer(timeInterval: Double(timeoutMS) / 1000, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.resolveStatusWait(id, outcome: .timedOut) }
        }
        RunLoop.main.add(timer, forMode: .common)
        statusWaits[id] = StatusWait(paneID: paneID, target: target, completion: completion, deadlineTimer: timer)
    }

    private func resolveStatusWait(_ id: UUID, outcome: WaitOutcome) {
        guard let wait = statusWaits.removeValue(forKey: id) else { return }
        wait.deadlineTimer.invalidate()
        wait.completion(outcome)
    }

    @objc private func paneAgentStateChanged(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel else { return }
        let matched = statusWaits.filter { $0.value.paneID == pane.id && pane.agentState == $0.value.target }
        for id in matched.keys {
            resolveStatusWait(id, outcome: .matched)
        }
        emitAgentStateEvent(for: pane)
        workerAgentStateChanged(pane)
        if !applyingDaemonState, let client = daemonControlClient, client.isAttached {
            if pane.terminalViewController?.lastTransitionWasGatedEscalation == true {
                client.sendWindowUpdate([
                    "kind": .string("gated_escalation"),
                    "paneId": .string(pane.id.uuidString.lowercased()),
                ])
            } else if pane.terminalViewController?.daemonSessionID == nil,
                      let context = automationPane(id: pane.id) {
                var event = CortlandEvent(type: "agent_state", at: pane.agentStateChangedAt)
                event.paneID = pane.id.uuidString.lowercased()
                event.tabID = context.tab.id.uuidString.lowercased()
                event.state = pane.agentState.rawValue
                if let data = try? JSONEncoder().encode(event),
                   let dict = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
                    client.sendWindowUpdate([
                        "kind": .string("ipc_event"),
                        "event": .object(dict),
                    ])
                }
            } else {
                client.sendWindowUpdate([
                    "kind": .string("heuristic_state"),
                    "paneId": .string(pane.id.uuidString.lowercased()),
                    "state": .string(pane.agentState.rawValue),
                    "changedAtMs": .number(Double(Int64(pane.agentStateChangedAt.timeIntervalSince1970 * 1000))),
                ])
            }
        }
    }

    /// Fails every in-flight wait that targets a pane the moment it closes.
    /// Without this a `wait agent-status` / `wait output` whose pane goes away
    /// (worker finished and was closed, tab closed) silently blocks the client
    /// until its full timeout — minutes of a stale process waiting on nothing.
    @objc private func paneDidClose(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel else { return }
        for id in statusWaits.filter({ $0.value.paneID == pane.id }).keys {
            resolveStatusWait(id, outcome: .paneClosed)
        }
        let closedTerminal = pane.terminalViewController
        for (id, wait) in outputWaits where wait.terminal == nil || wait.terminal === closedTerminal {
            resolveOutputWait(id, outcome: .paneClosed)
        }
        workerPaneClosed(pane.id)
        endSession(paneID: pane.id)
    }

    @objc private func paneCommandStatusChanged(_ notification: Notification) {
        // Posted on both command start (status nil) and finish (status set);
        // the event stream only reports finished commands.
        guard let pane = notification.object as? PaneModel,
              let status = notification.userInfo?["status"] as? TerminalCommandStatus else { return }
        emitCommandEvent(for: pane, status: status)
        // Notify cortlandd that the shell got its prompt back so a hooked
        // agent that exited without an idle hook does not stay stuck in the daemon.
        notifyDaemonCommandFinished(paneID: pane.id)
        // The shell got its prompt back, so whatever agent session the pane
        // was in has ended; its title goes with it.
        endSession(paneID: pane.id)
    }

    // MARK: - Event stream emission

    private func emitAgentStateEvent(for pane: PaneModel) {
        // No hasSubscribers guard here (unlike command/diff): agent_state always
        // emits so EventBroadcaster's per-pane snapshot stays current for
        // backlog-on-connect, even while nobody is following yet.
        guard let context = automationPane(id: pane.id) else { return }
        var event = CortlandEvent(type: "agent_state", at: pane.agentStateChangedAt)
        event.paneID = pane.id.uuidString.lowercased()
        event.tabID = context.tab.id.uuidString.lowercased()
        event.state = pane.agentState.rawValue
        EventBroadcaster.shared.emit(event)
    }

    private func emitCommandEvent(for pane: PaneModel, status: TerminalCommandStatus) {
        let daemonAttached = daemonControlClient?.isAttached == true
        guard EventBroadcaster.shared.hasSubscribers || daemonAttached,
              let context = automationPane(id: pane.id) else { return }
        // The just-finished command line lives in the terminal's last record;
        // fall back to the status alone if integration didn't capture it.
        let lastRecord = pane.terminalViewController?.recentCommandRecords(limit: 1).last
        var event = CortlandEvent(type: "command")
        event.paneID = pane.id.uuidString.lowercased()
        event.tabID = context.tab.id.uuidString.lowercased()
        event.command = lastRecord?.command
        event.exitCode = status.exitCode
        event.duration = status.duration
        if EventBroadcaster.shared.hasSubscribers {
            EventBroadcaster.shared.emit(event)
        }
        // Forward window-originated `command` events to cortlandd so
        // `cortland-ctl events` subscribers receive them when cortlandd owns the socket.
        if daemonAttached,
           let data = try? JSONEncoder().encode(event),
           let dict = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
            daemonControlClient?.sendWindowUpdate([
                "kind": .string("ipc_event"),
                "event": .object(dict),
            ])
        }
    }

    /// Emits a `telemetry` event so a supervisor following the stream sees token
    /// usage and est. cost per pane as it updates — the same data the dashboard
    /// shows. Guarded by `hasSubscribers` like the other non-state events.
    private func emitTelemetryEvent(paneID: UUID, tab: TabModel?, usage: TranscriptUsage) {
        guard EventBroadcaster.shared.hasSubscribers else { return }
        var event = CortlandEvent(type: "telemetry")
        event.paneID = paneID.uuidString.lowercased()
        event.tabID = tab?.id.uuidString.lowercased()
        event.model = usage.model
        event.inputTokens = usage.totalInputTokens
        event.outputTokens = usage.outputTokens
        event.costUSD = usage.estimatedCostUSD(rates: telemetryRates)
        event.turns = usage.userPrompts
        EventBroadcaster.shared.emit(event)
    }

    /// Emits a `diff` event for the hook edit-approval lifecycle so a supervisor
    /// can see edits queue and resolve without polling.
    private func emitDiffEvent(path: String, decision: String) {
        guard EventBroadcaster.shared.hasSubscribers else { return }
        var event = CortlandEvent(type: "diff")
        event.path = path
        event.decision = decision
        EventBroadcaster.shared.emit(event)
    }

    // MARK: - IPCServerDelegate

    /// For callers with no process to name (tests).
    func ipcServer(
        _ server: IPCServer,
        didReceiveCommand command: IPCCommandType,
        onClientDisconnect registerDisconnect: @escaping (@escaping @Sendable () -> Void) -> Void,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        ipcServer(server, didReceiveCommand: command, fromProcess: 0, sandboxedCaller: nil,
                  onClientDisconnect: registerDisconnect, completion: completion)
    }

    func ipcServer(
        _ server: IPCServer,
        didReceiveCommand requested: IPCCommandType,
        fromProcess callerPID: pid_t,
        sandboxedCaller: SandboxedCaller?,
        onClientDisconnect registerDisconnect: @escaping (@escaping @Sendable () -> Void) -> Void,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        // Each verb has a focused handler below. They all run on the main thread
        // (the server hops here before invoking the delegate) and may either
        // reply synchronously or hold `completion` for a deferred answer (diff
        // approval, waits, worktree git shell-outs). `registerDisconnect` is wired
        // for show_diff, which can park indefinitely on a human, and
        // wait_children, whose waiter must not outlive its client.
        var command = requested
        if let sandboxedCaller {
            switch restrict(requested, from: sandboxedCaller) {
            case .success(let allowed): command = allowed
            case .failure(let refusal): return completion(IPCResponse(ok: false, error: refusal.message))
            }
        }
        switch command {
        case .ping:
            handlePing(completion: completion)
        case .newTab(let cwd):
            handleNewTab(cwd: cwd, sandboxedCaller: sandboxedCaller, completion: completion)
        case .showDiff(let paneID, let path, let old, let new):
            handleShowDiff(paneID: paneID, path: path, old: old, new: new,
                           registerDisconnect: registerDisconnect, completion: completion)
        case .agentReady:
            handleSetAgentState(.ready, completion: completion)
        case .agentBusy:
            handleSetAgentState(.working, completion: completion)
        case .agentDone:
            handleSetAgentState(.done, completion: completion)
        case .agentIdle:
            handleSetAgentState(.idle, completion: completion)
        case .agentStatus(let paneID, let status):
            handleAgentStatus(paneID: paneID, status: status, completion: completion)
        case .paneList:
            handlePaneList(sandboxedCaller: sandboxedCaller, completion: completion)
        case .agentList:
            handleAgentList(sandboxedCaller: sandboxedCaller, completion: completion)
        case .agentSummary(let ref):
            var target: UUID?
            if let ref {
                guard let resolved = resolvedPaneID(ref, orFail: completion) else { return }
                target = resolved
            }
            handleAgentSummary(paneID: target, sandboxedCaller: sandboxedCaller, completion: completion)
        case .focusAttention:
            handleFocusAttention(completion: completion)
        case .paneCurrent(let requestedPaneID):
            var paneID: UUID?
            if let requestedPaneID {
                guard let resolved = resolvedPaneID(requestedPaneID, orFail: completion) else { return }
                paneID = resolved
            }
            handlePaneCurrent(paneID: paneID, sandboxedCaller: sandboxedCaller, completion: completion)
        case .paneSplit(let ref, let direction, let cwd, let command, let focus, let worktree, let name, let report, let sandbox, let sandboxNetwork):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneSplit(paneID: paneID, direction: direction, cwd: cwd, command: command, focus: focus, worktree: worktree, name: name, report: report, sandbox: PaneSandboxChoice(sandboxed: sandbox, allowNetwork: sandboxNetwork), callerPID: callerPID, sandboxedCaller: sandboxedCaller, completion: completion)
        case .paneMessage(let ref, let text):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneMessage(to: paneID, text: text, callerPID: callerPID, completion: completion)
        case .waitChildren(let ref, let timeoutMS):
            var lead: UUID?
            if let ref {
                guard let resolved = resolvedPaneID(ref, orFail: completion) else { return }
                lead = resolved
            }
            handleWaitChildren(lead: lead, timeoutMS: timeoutMS, callerPID: callerPID,
                               registerDisconnect: registerDisconnect, completion: completion)
        case .task(let taskCommand):
            handleTask(taskCommand, callerPID: callerPID, sandboxedCaller: sandboxedCaller, completion: completion)
        case .paneRename(let ref, let name):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneRename(paneID: paneID, name: name, sandboxedCaller: sandboxedCaller, completion: completion)
        case .paneFocus(let ref):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneFocus(paneID: paneID, sandboxedCaller: sandboxedCaller, completion: completion)
        case .paneClose(let ref, let force):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneClose(paneID: paneID, force: force, completion: completion)
        case .paneSendText(let ref, let text):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneSendText(paneID: paneID, text: text, completion: completion)
        case .paneRun(let ref, let text):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneRun(paneID: paneID, text: text, completion: completion)
        case .paneSendKey(let ref, let key):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneSendKey(paneID: paneID, key: key, completion: completion)
        case .paneRead(let ref, let source, let lines, let json, let since):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handlePaneRead(paneID: paneID, source: source, lines: lines, json: json, since: since, completion: completion)
        case .waitAgentStatus(let ref, let status, let timeoutMS):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handleWaitAgentStatus(paneID: paneID, status: status, timeoutMS: timeoutMS, completion: completion)
        case .waitOutput(let ref, let match, let timeoutMS):
            guard let paneID = resolvedPaneID(ref, orFail: completion) else { return }
            handleWaitOutput(paneID: paneID, match: match, timeoutMS: timeoutMS, completion: completion)
        case .worktreeList(let cwd):
            handleWorktreeList(cwd: cwd, sandboxedCaller: sandboxedCaller, completion: completion)
        case .worktreeRemove(let branch, let cwd, let force):
            handleWorktreeRemove(branch: branch, cwd: cwd, force: force, completion: completion)
        case .worktreePrune(let cwd):
            handleWorktreePrune(cwd: cwd, completion: completion)
        case .reportTelemetry(let paneID, let usage, let logPath, let agent):
            noteReportedAgent(paneID: paneID, agent: agent)
            noteSession(paneID: paneID, logPath: logPath, agent: agent, isReset: false)
            handleReportTelemetry(paneID: paneID, usage: usage, completion: completion)
        case .resetTelemetry(let paneID, let logPath, let agent):
            noteReportedAgent(paneID: paneID, agent: agent)
            noteSession(paneID: paneID, logPath: logPath, agent: agent, isReset: true)
            handleResetTelemetry(paneID: paneID, completion: completion)
        case .extensionValidate(let folder):
            handleExtensionValidate(folder: folder, completion: completion)
        case .extensionInstall(let url):
            handleExtensionInstall(url: url, completion: completion)
        case .extensionUpdate(let id):
            handleExtensionUpdate(id: id, completion: completion)
        case .verifyRun(let ref, let wait):
            var target: UUID?
            if let ref {
                guard let resolved = resolvedPaneID(ref, orFail: completion) else { return }
                target = resolved
            } else {
                target = callerPane(callerPID)
            }
            handleVerifyRun(paneID: target, wait: wait, completion: completion)
        case .approvalList(let ref):
            var filterPane: UUID?
            if let ref {
                guard let resolved = resolvedPaneID(ref, orFail: completion) else { return }
                filterPane = resolved
            }
            handleApprovalList(paneID: filterPane, completion: completion)
        case .approvalResolve(let id, let accepted, let rememberRaw):
            handleApprovalResolve(id: id, accepted: accepted, rememberRaw: rememberRaw, callerPID: callerPID, completion: completion)
        }
    }

    private func handleApprovalList(paneID: UUID?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        let home = NSHomeDirectory()
        let contextLines = host?.diffContextLines ?? DiffConfig().contextLines
        let cards: [IPCApprovalCard] = ApprovalQueue.shared.pending.compactMap { entry in
            if let paneID, entry.paneID != paneID { return nil }
            let numericID = entry.daemonID ?? entry.localID
            let diff = TextDiff.diff(old: entry.old, new: entry.new, context: contextLines)
            let nsPath = entry.path as NSString
            let dirRaw = nsPath.deletingLastPathComponent
            let dir = dirRaw == home ? "~" : (dirRaw.hasPrefix(home + "/") ? "~" + dirRaw.dropFirst(home.count) : dirRaw)
            let requestedAt = entry.requestedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            return IPCApprovalCard(
                id: numericID,
                paneID: entry.paneID?.uuidString.lowercased(),
                path: entry.path,
                name: nsPath.lastPathComponent,
                directory: dir,
                isNew: entry.old.isEmpty,
                added: diff.added,
                removed: diff.removed,
                lines: diff.lines,
                alwaysAsk: entry.isAlwaysAsk,
                requestedAt: requestedAt
            )
        }
        var result = IPCResult()
        result.approvals = cards
        completion(IPCResponse(ok: true, result: result))
    }

    private func handleApprovalResolve(
        id: Int,
        accepted: Bool,
        rememberRaw: String?,
        callerPID: pid_t,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard let remember = RememberScope.parse(rememberRaw) else {
            completion(IPCResponse(ok: false, error: "Invalid remember value \"\(rememberRaw ?? "")\": expected none, file, folder, or session"))
            return
        }
        if let caller = callerPane(callerPID) {
            let approvalPane = ApprovalQueue.shared.pending.first(where: { ($0.daemonID ?? $0.localID) == id })?.paneID
            let callerState = automationPane(id: caller)?.pane.agentState ?? .idle
            if caller == approvalPane || callerState != .idle {
                completion(IPCResponse(ok: false, error: "Approvals are for the person to decide: they can't be resolved from an agent's pane"))
                return
            }
        }
        let outcome = ApprovalOutcome(accepted: accepted, remember: remember)
        guard ApprovalQueue.shared.resolve(localID: id, outcome: outcome) else {
            completion(IPCResponse(ok: false, error: "No pending approval \(id)"))
            return
        }
        completion(IPCResponse(ok: true))
    }

    // MARK: - Daemon control client (Step 2a)

    func attachDaemonControlClient(_ client: DaemonControlClient, onDisconnectFallback: @escaping () -> Void) {
        daemonControlClient = client
        ApprovalQueue.shared.daemonResolver = { [weak client] daemonID, outcome in
            client?.sendWindowUpdate([
                "kind": .string("approval_resolve"),
                "id": .number(Double(daemonID)),
                "accepted": .bool(outcome.accepted),
                "remember": .string(outcome.remember.rawValue),
            ])
        }
        client.onStateEvent = { [weak self] event in
            self?.handleDaemonStateEvent(event)
        }
        client.onForwardRequest = { [weak self] request in
            self?.handleDaemonForwardRequest(request)
        }
        client.onDisconnect = { [weak self] in
            if RemoteWindow.current == nil { self?.detachDaemonControlClient() } else { self?.hostWentAway() }
            onDisconnectFallback()
        }
        if client.scansRisk { RiskCenter.shared.connect { [weak client] in client?.sendWindowUpdate($0) } }
        hydrateFromDaemonSnapshot(client.snapshot)
        syncWindowStateToDaemon()
        if let enabled = unsentAutoApprove { notifyDaemonSessionAutoApprove(enabled) }
    }

    /// A remote window lost its host, for now. The states, tasks and approvals
    /// it showed stay, and no approval can be answered, until the host's next
    /// snapshot replaces them.
    func hostWentAway() {
        daemonControlClient?.detach()
        daemonControlClient = nil
        ApprovalQueue.shared.daemonResolver = nil
    }

    /// Toggled while a remote window's host was away.
    private var unsentAutoApprove: Bool?

    func detachDaemonControlClient() {
        let mirroredIds = daemonTaskIDs
        RiskCenter.shared.disconnect()
        setQueueLeads(nil)
        AgentWork.load(nil)
        NotificationCenter.default.post(name: .queueDoingChanged, object: nil)
        if !headless.all.isEmpty {
            headless = HeadlessWorkers()
            headlessWorkersChanged()
        }
        daemonControlClient?.detach()
        daemonControlClient = nil
        daemonTaskIDs.removeAll()
        daemonParentChildren.removeAll()
        ApprovalQueue.shared.daemonResolver = nil
        ApprovalQueue.shared.clearDaemonEntries()
        // Before the window can take over any mirrored task, reload its full
        // request/log/summary from the task file's hidden block so the compact
        // window mirror can never overwrite the disk file with trimmed data.
        for id in mirroredIds {
            // A host's tasks aren't in files here.
            if RemoteWindow.current != nil {
                desk.tasks[id] = nil
                continue
            }
            guard let mirrored = desk.tasks[id],
                  let full = TaskBoard.loadFullTask(fromFile: mirrored.file, expectedID: id) else { continue }
            desk.tasks[id] = full
        }
    }

    func syncWindowStateToDaemon() {
        guard let host, let client = daemonControlClient, client.isAttached else { return }
        notifyDaemonTabTitles()
        if let activeTabID = host.activeAutomationTabID,
           let activeTab = host.automationTabs.first(where: { $0.id == activeTabID }) {
            notifyDaemonFocus(paneID: activeTab.activePane?.id)
        }
        for tab in host.automationTabs {
            for pane in tab.panes {
                notifyDaemonPaneMeta(pane: pane, tab: tab)
            }
        }
    }

    func notifyDaemonPaneMeta(pane: PaneModel, tab: TabModel? = nil) {
        guard let client = daemonControlClient, client.isAttached else { return }
        let ownerTab = tab ?? automationPane(id: pane.id)?.tab
        var meta: [String: JSONValue] = [
            "paneId": .string(pane.id.uuidString.lowercased()),
            "name": .string(pane.name ?? ""),
        ]
        if let ownerTab {
            meta["tabId"] = .string(ownerTab.id.uuidString.lowercased())
            meta["tabTitle"] = .string(ownerTab.title)
        }
        if let workerRef = desk.task(ofWorker: pane.id),
           let worker = desk.tasks[workerRef.id]?.workers[workerRef.index] {
            meta["worker"] = .string(worker.id)
        }
        if pane.isInWorktree, let branch = pane.gitBranch, !branch.isEmpty {
            meta["worktreeBranch"] = .string(branch)
        } else {
            meta["worktreeBranch"] = .string("")
        }
        if let cwd = pane.resolvedWorkingDirectory(), !cwd.isEmpty {
            meta["cwd"] = .string(cwd)
        }
        if let terminal = pane.terminalViewController {
            let pid = pane.id.uuidString.lowercased()
            terminal.onTypingStateChanged = { [weak self] hasUnsent, typed, mayAddText in
                guard let self, let c = self.daemonControlClient, c.isAttached else { return }
                c.sendWindowUpdate([
                    "kind": .string("typing_state"),
                    "paneId": .string(pid),
                    "hasUnsentInput": .bool(hasUnsent),
                    "typed": .bool(typed),
                    "mayAddText": .bool(mayAddText),
                ])
            }
        }
        client.sendWindowUpdate([
            "kind": .string("pane_meta"),
            "paneId": .string(pane.id.uuidString.lowercased()),
            "meta": .object(meta),
        ])
    }

    func notifyDaemonCommandFinished(paneID: UUID) {
        guard let client = daemonControlClient, client.isAttached else { return }
        client.sendWindowUpdate([
            "kind": .string("command_finished"),
            "paneId": .string(paneID.uuidString.lowercased()),
        ])
    }

    /// `activated`: Cortland itself came to the front, not just another pane in it.
    func notifyDaemonFocus(paneID: UUID?, activated: Bool = false) {
        guard let client = daemonControlClient, client.isAttached else { return }
        // With others attached it takes the pane's size from them, so only when
        // the person moves to another pane here.
        if RemoteWindow.current?.others.windows.isEmpty == false, !activated, !isInFront() || paneID == focusedPane { return }
        focusedPane = paneID
        var update: [String: JSONValue] = [
            "kind": .string("focus"),
            "paneId": .string(paneID?.uuidString.lowercased() ?? ""),
        ]
        if activated { update["activated"] = .bool(true) }
        client.sendWindowUpdate(update)
    }

    /// The pane the host was last told has focus.
    private var focusedPane: UUID?
    var isInFront: () -> Bool = { NSApplication.shared.isActive }

    private var activePane: PaneModel? {
        host?.automationTabs.first { $0.id == host?.activeAutomationTabID }?.activePane
    }

    @objc private func appDidBecomeActive() {
        guard host != nil else { return }
        notifyDaemonFocus(paneID: activePane?.id, activated: true)
    }

    /// The pane had focus before it was attached, when the host had nothing
    /// to size.
    @objc private func terminalSessionReopened(_ notification: Notification) {
        guard RemoteWindow.current?.others.windows.isEmpty == false, isInFront(), let pane = activePane,
              pane.terminalViewController === notification.object as? TerminalViewController else { return }
        focusedPane = nil
        notifyDaemonFocus(paneID: pane.id)
    }

    func notifyDaemonTabTitles() {
        guard let client = daemonControlClient, client.isAttached, let host else { return }
        var titles: [String: JSONValue] = [:]
        for tab in host.automationTabs {
            titles[tab.id.uuidString.lowercased()] = .string(tab.title)
        }
        client.sendWindowUpdate([
            "kind": .string("tab_titles"),
            "titles": .object(titles),
        ])
    }

    func notifyDaemonSessionAutoApprove(_ enabled: Bool) {
        guard let client = daemonControlClient, client.isAttached else {
            if RemoteWindow.current != nil { unsentAutoApprove = enabled }
            return
        }
        unsentAutoApprove = nil
        client.sendWindowUpdate([
            "kind": .string("session_auto_approve"),
            "enabled": .bool(enabled),
        ])
    }

    /// cortlandd runs headless sessions' checks, the agent view's included.
    var daemonRunsHeadlessChecks: Bool {
        daemonControlClient?.isAttached == true && daemonControlClient?.runsHeadlessChecks == true
    }

    /// cortlandd scans headless sessions' turns, the agent view's included.
    var daemonScansRisk: Bool {
        daemonControlClient?.isAttached == true && daemonControlClient?.scansRisk == true
    }

    /// An answer about a fetched verify.toml was saved: cortlandd may have
    /// checks waiting for it. It reads the trust file itself.
    func notifyDaemonVerifyAnswered() {
        guard let client = daemonControlClient, client.isAttached else { return }
        client.sendWindowUpdate(["kind": .string("verify_answered")])
    }

    func notifyDaemonConfigReload() {
        guard let client = daemonControlClient, client.isAttached else { return }
        client.sendWindowUpdate(["kind": .string("config_reload")])
    }

    /// Internal for unit tests.
    func hydrateFromDaemonSnapshot(_ snapshot: [String: JSONValue]) {
        // All there is on a host is in it: what isn't went while it was away.
        let isHosts = RemoteWindow.current != nil
        if isHosts {
            if snapshot["approvals"] == nil { ApprovalQueue.shared.clearDaemonEntries() }
            paneTelemetry = [:]
            paneProofs = [:]
            desk.tasks = [:]
            desk.parentOf = [:]
        }
        setQueueLeads(snapshot["queueLeads"])
        AgentWork.load(snapshot["agentWork"])
        if let approvals = snapshot["approvals"]?.arrayValue {
            hydrateDaemonApprovals(approvals)
        }
        if daemonOwnsTasks {
            let daemonTasks = snapshot["tasks"]?.arrayValue ?? []
            if !isHosts && daemonTasks.isEmpty && (!desk.tasks.isEmpty || !desk.parentOf.isEmpty) {
                let encodedTasks: [JSONValue] = desk.tasks.values.compactMap { task in
                    guard let data = TaskBoard.encodeJSON(task),
                          let val = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
                    return val
                }
                var encodedParents: [String: JSONValue] = [:]
                for (child, lead) in desk.parentOf {
                    encodedParents[child.uuidString.lowercased()] = .string(lead.uuidString.lowercased())
                }
                daemonControlClient?.sendWindowUpdate([
                    "kind": .string("adopt_tasks"),
                    "tasks": .array(encodedTasks),
                    "parentOf": .object(encodedParents),
                ])
            } else {
                hydrateDaemonTasks(snapshot)
            }
        }
        // What panes on no task sent (cortlandd's `proofs`).
        if let proofs = snapshot["proofs"]?.objectValue {
            paneProofs = [:]
            for (key, value) in proofs {
                guard let paneID = UUID(uuidString: key), let o = value.objectValue, !o.isEmpty else { continue }
                paneProofs[paneID] = o
            }
            NotificationCenter.default.post(name: .paneProofsChanged, object: nil)
        }
        if let sessions = snapshot["sessions"]?.objectValue {
            for session in sessions.values { noteSandboxedCheckout(session.objectValue?["meta"]) }
            headless.load(sessions: sessions, here: panesHere)
            RiskCenter.shared.load(sessions: sessions, headless: headless)
            headlessWorkersChanged()
            for (_, val) in sessions {
                guard let entry = val.objectValue,
                      let paneStr = entry["paneId"]?.stringValue,
                      let paneID = UUID(uuidString: paneStr) else { continue }
                TerminalViewController.noteRefusals(Refusals(json: entry), paneID: paneID)
                if let telObj = entry["telemetry"]?.objectValue, !telObj.isEmpty,
                   let data = try? JSONEncoder().encode(telObj),
                   let usage = try? JSONDecoder().decode(TranscriptUsage.self, from: data) {
                    paneTelemetry[paneID] = usage
                }
                if let agentStr = entry["agent"]?.stringValue, !agentStr.isEmpty {
                    noteReportedAgent(paneID: paneID, agent: agentStr)
                }
                if let lp = entry["logPath"]?.stringValue, !lp.isEmpty {
                    paneSessionLog[paneID] = lp
                }
                if let vc = pane(paneID)?.terminalViewController {
                    if let stateStr = entry["state"]?.stringValue,
                       let st = AgentState(rawValue: stateStr) {
                        applyDaemonState(st, at: entry["changedAtMs"], to: vc) {
                            $0.applyDaemonAgentState(st, hookAuthoritative: entry["hookAuthoritative"]?.boolValue ?? false,
                                                     gated: entry["gated"]?.boolValue ?? false)
                        }
                    }
                    if entry["hasUnsentInput"]?.boolValue == true {
                        vc.recoverUnsentInput()
                    }
                    if entry["mailHeld"]?.boolValue == true {
                        vc.setNotice(WorkerDesk.heldNotice)
                    }
                }
            }
            NotificationCenter.default.post(name: .paneTelemetryChanged, object: nil)
        }
    }

    /// Applies a state cortlandd has, now or once the pane is attached.
    private func applyDaemonState(_ state: AgentState?, at changedAtMs: JSONValue?, to terminal: TerminalViewController,
                                  _ apply: @escaping (TerminalViewController) -> Void) {
        terminal.takeDaemonState(state, changedAtMs: changedAtMs?.int64Value ?? 0) { [weak self, weak terminal] in
            guard let self, let terminal else { return }
            applyingDaemonState = true
            apply(terminal)
            applyingDaemonState = false
        }
    }

    /// The panes in this window's tabs (the agent view's isn't one).
    private var panesHere: Set<UUID> {
        Set(host?.automationTabs.flatMap { $0.panes.map(\.id) } ?? [])
    }

    /// A headless worker was kept in a tab: it has a pane now.
    func headlessWorkerKept(_ paneID: UUID) {
        headless.remove(paneID: paneID)
        RiskCenter.shared.keptHere(paneID)
        headlessWorkersChanged()
        syncWindowStateToDaemon()
    }

    /// The inbox redraws its rows, and leads' headers their counts.
    private func headlessWorkersChanged() {
        NotificationCenter.default.post(name: .headlessWorkersChanged, object: nil)
        refreshTaskViews()
    }

    private func hydrateDaemonApprovals(_ items: [JSONValue]) {
        let entries: [PendingApproval] = items.compactMap { val in
            guard let obj = val.objectValue,
                  let daemonID = obj["id"]?.intValue,
                  let path = obj["path"]?.stringValue else { return nil }
            let paneID = obj["paneId"]?.stringValue.flatMap(UUID.init(uuidString:))
            let oldText = obj["old"]?.stringValue ?? ""
            let newText = obj["new"]?.stringValue ?? ""
            let alwaysAsk = obj["alwaysAsk"]?.boolValue ?? false
            let reqMs = obj["requestedAt"]?.int64Value ?? Int64(Date().timeIntervalSince1970 * 1000)
            let truncated = obj["truncated"]?.boolValue ?? false
            return PendingApproval(
                id: UUID(),
                paneID: paneID,
                path: path,
                old: oldText,
                new: newText,
                requestedAt: Date(timeIntervalSince1970: Double(reqMs) / 1000.0),
                isAlwaysAsk: alwaysAsk,
                reason: ApprovalPolicy.AskReason(code: obj["reason"]?.stringValue, projectName: obj["project"]?.stringValue),
                daemonID: daemonID,
                localID: daemonID,
                isTruncated: truncated
            )
        }
        ApprovalQueue.shared.syncFromDaemon(entries)
    }

    /// The window runs git in a sandboxed session's workspace with care, even
    /// if cortlandd couldn't note it where both read it.
    private func noteSandboxedCheckout(_ meta: JSONValue?) {
        guard RemoteWindow.current == nil, let sandbox = PaneLaunch.SandboxState(meta: meta?.objectValue ?? [:]), let workspace = sandbox.workspace else { return }
        SandboxedCheckouts.note(workspace, rules: sandbox.rules)
    }

    /// Internal for unit tests.
    func handleDaemonStateEvent(_ event: [String: JSONValue]) {
        guard let kind = event["kind"]?.stringValue else { return }
        if kind == "session_opened" { noteSandboxedCheckout(event["meta"]) }
        if headless.apply(event, here: panesHere) { headlessWorkersChanged() }
        RiskCenter.shared.apply(event, headless: headless, here: panesHere)
        RemoteWindow.current?.noteOthers(event, here: panesHere)
        switch kind {
        case "agent_state":
            // OSC 666 sequences in PTY output are already parsed locally
            // by TerminalViewController; don't double-apply them from StateEvent.
            // But one the pane ignored, for an agy menu on its screen that
            // cortlandd saw go, counts.
            let isOSC = event["source"]?.stringValue == "osc"
            guard let paneStr = event["paneId"]?.stringValue,
                  let paneID = UUID(uuidString: paneStr),
                  let vc = automationPane(id: paneID)?.pane.terminalViewController,
                  !isOSC || vc.isAtAgyMenu else { return }
            if event["staleHelper"]?.boolValue == true {
                let version = event["protocolVersion"]?.intValue ?? AgentStatusReport.legacyProtocolVersion
                vc.noteStaleAgentStatusHelper(reportedVersion: version)
            }
            let stateObj = event["agentState"]?.objectValue
            let st = stateObj?["state"]?.stringValue.flatMap(AgentState.init(rawValue:))
            if let rawToken = event["token"]?.stringValue, !rawToken.isEmpty {
                applyDaemonState(st, at: stateObj?["changedAtMs"], to: vc) { $0.applyAgentStatusReport(token: rawToken, decided: true) }
            } else if let st {
                applyDaemonState(st, at: stateObj?["changedAtMs"], to: vc) {
                    $0.applyDaemonAgentState(st, hookAuthoritative: stateObj?["hookAuthoritative"]?.boolValue ?? true,
                                             gated: stateObj?["gated"]?.boolValue ?? false)
                }
            }

        case "telemetry":
            guard let paneStr = event["paneId"]?.stringValue,
                  let paneID = UUID(uuidString: paneStr) else { return }
            let telObj = event["telemetry"]?.objectValue
            let isReset = event["reset"]?.boolValue ?? (telObj?.isEmpty ?? true)
            let logPath = event["logPath"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let agentStr = event["agent"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            // Match in-process reportTelemetry / resetTelemetry handlers.
            noteReportedAgent(paneID: paneID, agent: agentStr)
            noteSession(paneID: paneID, logPath: logPath, agent: agentStr, isReset: isReset)
            if !isReset, let telObj, !telObj.isEmpty,
               let data = try? JSONEncoder().encode(telObj),
               let usage = try? JSONDecoder().decode(TranscriptUsage.self, from: data) {
                paneTelemetry[paneID] = usage
                pruneStaleTelemetry(keeping: paneID)
            } else {
                paneTelemetry.removeValue(forKey: paneID)
            }
            let tab = automationPane(id: paneID)?.tab
            tab.map(updateTabTelemetry)
            NotificationCenter.default.post(name: .paneTelemetryChanged, object: tab)

        case "refused_hosts":
            guard let paneID = event["paneId"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return }
            TerminalViewController.noteRefusals(Refusals(json: event), paneID: paneID)

        case "session_closed":
            guard let paneID = event["paneId"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return }
            TerminalViewController.noteRefusals(Refusals(), paneID: paneID)

        case "checks_released":
            guard let paneID = event["paneId"]?.stringValue.flatMap(UUID.init(uuidString:)),
                  let checks = event["checks"]?.objectValue else { return }
            host?.automationChecksReleased(paneID: paneID, checks: checks)

        case "approvals":
            if let approvals = event["approvals"]?.arrayValue {
                hydrateDaemonApprovals(approvals)
            }

        case "approval_mode":
            RemoteWindow.current?.noteModes(event)

        case "pane_renamed":
            guard let paneStr = event["paneId"]?.stringValue,
                  let paneID = UUID(uuidString: paneStr),
                  let name = event["name"]?.stringValue,
                  let pane = automationPane(id: paneID)?.pane else { return }
            pane.name = name.isEmpty ? nil : name

        case "tasks":
            guard daemonOwnsTasks else { return }
            hydrateDaemonTasks(event)

        case "proof":
            guard let paneID = event["paneId"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return }
            if let o = event["proof"]?.objectValue, !o.isEmpty { paneProofs[paneID] = o } else { paneProofs[paneID] = nil }
            NotificationCenter.default.post(name: .paneProofsChanged, object: nil)

        case "close_pane":
            guard let paneStr = event["paneId"]?.stringValue,
                  let paneID = UUID(uuidString: paneStr) else { return }
            closeWorkerPane(paneID)

        case "queue":
            // A queue changed: its panel and the rail's badge refresh, and an
            // item that needs you is a notification (NotificationCoordinator).
            NotificationCenter.default.post(name: .queueChanged, object: event["root"]?.stringValue ?? "",
                                            userInfo: event["needs"]?.objectValue.map { ["needs": $0] })

        case "queue_activity" where event["unit"] != nil:
            NotificationCenter.default.post(name: .queueDoingChanged, object: event["root"]?.stringValue ?? "",
                                            userInfo: ["unit": event["unit"]?.stringValue ?? "", "agent": event["agent"]?.objectValue ?? [:]])

        case "queue_activity":
            NotificationCenter.default.post(name: .queueDoingChanged, object: event["root"]?.stringValue ?? "",
                                            userInfo: ["id": event["id"]?.stringValue ?? "", "doing": event["doing"]?.objectValue ?? [:]])

        case "agent_work":
            AgentWork.apply(event["panes"])

        case "queue_leads":
            setQueueLeads(event["leads"])

        case "mail_held":
            guard let paneStr = event["paneId"]?.stringValue,
                  let paneID = UUID(uuidString: paneStr),
                  let held = event["held"]?.boolValue,
                  let terminal = pane(paneID)?.terminalViewController else { return }
            if held {
                terminal.setNotice(WorkerDesk.heldNotice)
            } else if terminal.noticeText == WorkerDesk.heldNotice {
                terminal.setNotice(nil)
            }

        default:
            break
        }
    }

    private func hydrateDaemonTasks(_ payload: [String: JSONValue]) {
        if let parentObj = payload["parentOf"]?.objectValue {
            for oldChild in daemonParentChildren {
                desk.parentOf.removeValue(forKey: oldChild)
            }
            var nextDaemonChildren: Set<UUID> = []
            for (k, v) in parentObj {
                if let childID = UUID(uuidString: k),
                   let leadStr = v.stringValue,
                   let leadID = UUID(uuidString: leadStr) {
                    desk.parentOf[childID] = leadID
                    nextDaemonChildren.insert(childID)
                }
            }
            daemonParentChildren = nextDaemonChildren
        }
        if let tasksArr = payload["tasks"]?.arrayValue {
            for oldID in daemonTaskIDs {
                desk.tasks.removeValue(forKey: oldID)
            }
            var nextDaemonTaskIDs: Set<String> = []
            for val in tasksArr {
                if let data = try? JSONEncoder().encode(val),
                   let task = TaskBoard.decodeJSON(data) {
                    desk.tasks[task.id] = task
                    nextDaemonTaskIDs.insert(task.id)
                }
            }
            daemonTaskIDs = nextDaemonTaskIDs
        }
        if let single = payload["task"],
           let data = try? JSONEncoder().encode(single),
           let task = TaskBoard.decodeJSON(data) {
            desk.tasks[task.id] = task
            daemonTaskIDs.insert(task.id)
        }
        if let removedArr = payload["removed"]?.arrayValue {
            for val in removedArr {
                if let id = val.stringValue {
                    desk.tasks.removeValue(forKey: id)
                    daemonTaskIDs.remove(id)
                }
            }
        }
        refreshTaskViews()
        // A worker's proof, or what it changed, may have come with it.
        NotificationCenter.default.post(name: .paneProofsChanged, object: nil)
    }

    private func sendForwardReply(reqId: Int, response: IPCResponse) {
        guard let client = daemonControlClient else { return }
        let dict: [String: JSONValue]
        if let data = try? JSONEncoder().encode(response),
           let decoded = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
            dict = decoded
        } else {
            dict = ["ok": .bool(false), "error": .string("Failed to encode response")]
        }
        client.sendForwardResponse(reqId: reqId, response: dict)
    }

    /// cortlandd's own checks actions: never a client's (a forwarded client
    /// request carries its restriction or pid).
    static let forwardedVerifyActions: Set<String> = [
        "verify_narrow", "verify_baseline", "verify_narrow_baseline", "verify_baseline_stop",
    ]

    private func handleDaemonForwardRequest(_ msg: ForwardRequestMessage) {
        guard daemonControlClient != nil else { return }
        let reqId = msg.reqId
        if let action = msg.request["action"]?.stringValue, Self.forwardedVerifyActions.contains(action) {
            guard !msg.restricted, msg.peerPid == 0 else {
                daemonControlClient?.sendForwardResponse(
                    reqId: reqId, response: ["ok": .bool(false), "error": .string("\(action) comes only from cortlandd")])
                return
            }
            guard let host else {
                daemonControlClient?.sendForwardResponse(
                    reqId: reqId, response: ["ok": .bool(false), "error": .string("checks aren't available in this window")])
                return
            }
            host.automationVerifyForwarded(msg.request) { [weak self] response in
                self?.daemonControlClient?.sendForwardResponse(reqId: reqId, response: response)
            }
            return
        }
        // cortlandd's own, for a queue's new lead: a tab of its own, and folders
        // opened in its sandbox. Asked by anyone else, both fields do nothing.
        if msg.request["action"]?.stringValue == "pane_split", msg.request["pane_id"] == nil,
           let title = msg.request["new_tab_title"]?.stringValue, !msg.restricted, msg.peerPid == 0 {
            sendForwardReply(reqId: reqId, response: openTab(title: title, for: msg.request))
            return
        }
        if let remote = RemoteWindow.current, let refusal = Self.remoteRefusal(msg.request, on: remote.name) {
            sendForwardReply(reqId: reqId, response: IPCResponse(ok: false, error: refusal))
            return
        }
        forwardedCaller = msg.callerPane.flatMap(UUID.init(uuidString:))
        defer { forwardedCaller = nil }
        let caller: SandboxedCaller?
        switch sandboxedCaller(forwarded: msg) {
        case .success(let found): caller = found
        case .failure(let refusal):
            sendForwardReply(reqId: reqId, response: IPCResponse(ok: false, error: refusal.message))
            return
        }
        guard let data = try? JSONEncoder().encode(msg.request),
              let command = try? JSONDecoder().decode(IPCCommand.self, from: data) else {
            sendForwardReply(reqId: reqId, response: IPCResponse(ok: false, error: "Invalid JSON command"))
            return
        }
        switch IPCCommandType.parse(command) {
        case .command(let parsed):
            ipcServer(
                IPCServer.shared,
                didReceiveCommand: parsed,
                fromProcess: pid_t(msg.peerPid),
                sandboxedCaller: caller,
                onClientDisconnect: { _ in },
                completion: { [weak self] response in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.sendForwardReply(reqId: reqId, response: response)
                        }
                    }
                }
            )
        case .invalidArguments:
            sendForwardReply(reqId: reqId, response: IPCResponse(ok: false, error: "Invalid arguments for command: \(command.action)"))
        case .unknownAction:
            sendForwardReply(reqId: reqId, response: IPCResponse(ok: false, error: "Unknown command: \(command.action)"))
        }
    }

    /// Why a remote window can't do what its host's cortlandd asks: it would
    /// use this Mac's files. Nil when it can.
    static func remoteRefusal(_ request: [String: JSONValue], on host: String) -> String? {
        let action = request["action"]?.stringValue ?? ""
        let usesFiles = action.hasPrefix("worktree_") || action.hasPrefix("extension_") || action == "verify_run"
            || action == "show_diff" || (action == "pane_split" && request["worktree"]?.stringValue?.isEmpty == false)
        return usesFiles ? "Not available in remote windows: files live on \(host)." : nil
    }

    private func openTab(title: String, for request: [String: JSONValue]) -> IPCResponse {
        let command = (request["command"]?.arrayValue ?? []).compactMap(\.stringValue)
        guard let cwd = request["cwd"]?.stringValue, !command.isEmpty else {
            return IPCResponse(ok: false, error: "Invalid arguments for command: pane_split")
        }
        let sandbox = PaneSandboxChoice(sandboxed: request["sandbox"]?.boolValue,
                                        extraReadOnly: (request["sandbox_ro"]?.arrayValue ?? []).compactMap(\.stringValue))
        guard let (tab, pane) = host?.automationOpenBackgroundTab(title: title, workingDirectory: cwd, command: command, sandbox: sandbox),
              let controller = host?.automationSplitController(forTab: tab.id) else {
            return IPCResponse(ok: false, error: "Could not open a tab")
        }
        notifyDaemonPaneMeta(pane: pane)
        return IPCResponse(result: IPCResult(pane: automationPaneInfo(tab: tab, pane: pane, controller: controller, for: nil)))
    }

    /// `verify_run` (Linux protocol §13.7): the per-project checks for a
    /// pane's repository, answered when they start, or with `wait` when they
    /// finish.
    private func handleVerifyRun(paneID: UUID?, wait: Bool, completion: @escaping @Sendable (IPCResponse) -> Void) {
        guard let paneID else {
            completion(IPCResponse(ok: false, error: "verify needs a pane: run it inside one, or name one with --pane"))
            return
        }
        guard let pane = automationPane(id: paneID)?.pane, pane.paneType == .terminal else {
            completion(IPCResponse(ok: false, error: "Terminal pane not found"))
            return
        }
        host?.automationRunChecks(paneID: pane.id, wait: wait) { reply in
            completion(Self.verifyResponse(reply))
        }
    }

    static func verifyResponse(_ reply: VerifyModel.ControlReply) -> IPCResponse {
        var result = IPCResult()
        switch reply {
        case .failed(let error):
            return IPCResponse(ok: false, error: error)
        case .started(let root):
            result.root = root
            result.status = "running"
        case .finished(let state):
            result.root = state.root
            result.status = state.status.rawValue
            result.passed = state.passed
            result.failed = state.failed
            if state.reused { result.reused = true }
            result.checks = state.checks.map(IPCVerifyCheck.init)
            result.evidence = state.evidence
        }
        return IPCResponse(ok: true, result: result)
    }

    // MARK: - Per-command handlers

    private func handlePing(completion: @escaping @Sendable (IPCResponse) -> Void) {
        var result = IPCResult()
        result.buildID = DaemonBuild.id()
        completion(IPCResponse(ok: true, result: result))
    }

    private func handleNewTab(cwd: String?, sandboxedCaller: SandboxedCaller?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        if let sandboxedCaller {
            host?.automationCreateNewTab(workingDirectory: cwd, sandbox: PaneSandboxChoice(sandboxed: true, within: sandboxedCaller.sandbox))
        } else {
            host?.automationCreateNewTab(workingDirectory: cwd)
        }
        completion(IPCResponse(ok: true))
    }

    private func handleShowDiff(
        paneID: UUID?,
        path: String,
        old: String,
        new: String,
        registerDisconnect: @escaping (@escaping @Sendable () -> Void) -> Void,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        if old.isEmpty && new.isEmpty {
            // `cortland-ctl open-diff <file>`: just view the file.
            host?.automationOpenFile(URL(fileURLWithPath: path))
            completion(IPCResponse(ok: true))
        } else {
            diffApproval.requestApproval(
                paneID: paneID, path: path, old: old, new: new,
                registerDisconnect: registerDisconnect
            ) { accepted in
                completion(IPCResponse(ok: true, accepted: accepted))
            }
        }
    }

    /// Flips a pane's agent status while an edit-gate entry waits at the desk.
    /// The pane reads "needs input" (`.ready`) from its first parked edit and
    /// returns to "working" once its last one resolves. Delivered through the
    /// pane's detector like any other authoritative status report — the agent is
    /// blocked in its edit hook the whole time, so no real hook report races it.
    private func setPaneParked(_ paneID: UUID, parked: Bool) {
        guard let terminal = automationPane(id: paneID)?.pane.terminalViewController else { return }
        let count = parkedApprovalCounts[paneID] ?? 0
        if parked {
            parkedApprovalCounts[paneID] = count + 1
            if count == 0 { terminal.applyAgentStatusReport(.ready) }
        } else {
            let remaining = max(0, count - 1)
            if remaining == 0 {
                parkedApprovalCounts[paneID] = nil
                terminal.applyAgentStatusReport(.working)
            } else {
                parkedApprovalCounts[paneID] = remaining
            }
        }
    }

    private func handleSetAgentState(_ state: AgentState, completion: @escaping @Sendable (IPCResponse) -> Void) {
        host?.automationSetActiveTabAgentState(state)
        completion(IPCResponse(ok: true))
    }

    /// A status hook reporting for the pane it ran in. Routed to that pane's
    /// detector, which treats it exactly like the OSC 666 escape it would have
    /// written had it had a controlling terminal — including standing the text
    /// heuristics down for the rest of the agent's life in this pane.
    private func handleAgentStatus(
        paneID: UUID,
        status: String,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard let terminal = automationPane(id: paneID)?.pane.terminalViewController else {
            completion(IPCResponse(ok: false, error: "Terminal pane not found"))
            return
        }
        terminal.applyAgentStatusReport(token: status)
        completion(IPCResponse())
    }

    /// The report that triggered this is being delivered regardless (see the
    /// call site in IPCServer) — an old helper reporting `busy` is still telling
    /// the truth about `busy`. What it can't do is speak any part of the contract
    /// added since it was installed, so the pane it named flags itself once.
    func ipcServer(
        _ server: IPCServer,
        didReceiveStaleAgentStatusReport paneID: UUID,
        protocolVersion: Int
    ) {
        guard let terminal = automationPane(id: paneID)?.pane.terminalViewController else { return }
        terminal.noteStaleAgentStatusHelper(reportedVersion: protocolVersion)
    }

    func ipcServer(_ server: IPCServer, resolvePaneReference reference: String,
                   for caller: SandboxedCaller?) -> Result<UUID, PaneNames.ResolveError> {
        resolvePane(.reference(reference), for: caller)
    }

    private func handlePaneRename(paneID: UUID, name: String, sandboxedCaller: SandboxedCaller?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        guard let context = automationPane(id: paneID) else {
            completion(IPCResponse(ok: false, error: "Pane not found"))
            return
        }
        if let error = renamePane(context.pane, to: name) {
            completion(IPCResponse(ok: false, error: error))
            return
        }
        completion(IPCResponse(result: IPCResult(
            pane: automationPaneInfo(tab: context.tab, pane: context.pane, controller: context.controller, for: sandboxedCaller)
        )))
    }

    private func handlePaneList(sandboxedCaller: SandboxedCaller?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        completion(IPCResponse(result: IPCResult(panes: allAutomationPaneInfo(sandboxedCaller))))
    }

    private func handleAgentList(sandboxedCaller: SandboxedCaller?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        completion(IPCResponse(result: IPCResult(agents: allAgentInfo(sandboxedCaller))))
    }

    /// Fleet status for every pane with agent activity — the wire twin of the
    /// Agents sidebar dashboard. Idle panes are skipped (the dashboard drops
    /// idle tabs too): a listed row always names a working, ready, or done
    /// agent. Model and cost come from the same per-pane telemetry the dashboard
    /// reads, so this adds no new tracking.
    private func allAgentInfo(_ sandboxedCaller: SandboxedCaller?) -> [IPCAgentInfo] {
        guard let host else { return [] }
        let now = Date()
        return host.automationTabs.flatMap { tab -> [IPCAgentInfo] in
            tab.panes.compactMap { pane -> IPCAgentInfo? in
                guard pane.agentState != .idle, maySee(sandboxedCaller, pane.id) else { return nil }
                return agentInfo(tab: tab, pane: pane, now: now)
            }
        }
    }

    private func agentInfo(tab: TabModel, pane: PaneModel, now: Date) -> IPCAgentInfo {
        let usage = paneTelemetry[pane.id]
        return IPCAgentInfo(
            paneID: pane.id.uuidString.lowercased(),
            tabID: tab.id.uuidString.lowercased(),
            tab: tab.title,
            agent: usage?.model.map(TelemetryFormat.shortModel),
            state: pane.agentState.rawValue,
            sinceS: max(0, Int(now.timeIntervalSince(pane.agentStateChangedAt))),
            costUSD: usage?.estimatedCostUSD(rates: telemetryRates),
            worktree: pane.isInWorktree ? pane.gitBranch : nil,
            name: pane.name,
            sandboxed: pane.terminalViewController?.sandbox != nil,
            sandboxRoot: pane.terminalViewController?.sandbox?.workspace
        )
    }

    /// `agent_summary` (Linux protocol §13.6): `agent_list`'s rows, or the
    /// named pane's even when idle, with the session's title, the directory,
    /// repository and branch, the last reply (read off the main thread), and
    /// a ready agent's question from its screen.
    private func handleAgentSummary(paneID: UUID?, sandboxedCaller: SandboxedCaller?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        var targets: [(tab: TabModel, pane: PaneModel)] = []
        if let paneID {
            guard let context = automationPane(id: paneID) else {
                completion(IPCResponse(ok: false, error: "Pane not found"))
                return
            }
            targets = [(context.tab, context.pane)]
        } else {
            targets = (host?.automationTabs ?? []).flatMap { tab in
                tab.panes.filter { $0.agentState != .idle && maySee(sandboxedCaller, $0.id) }.map { (tab, $0) }
            }
        }
        struct Pending {
            var item: IPCAgentInfo
            let logPath: String?
        }
        let now = Date()
        let pending = targets.map { tab, pane -> Pending in
            var item = agentInfo(tab: tab, pane: pane, now: now)
            if let title = pane.sessionTitle, !title.isEmpty { item.title = title }
            if let cwd = pane.resolvedWorkingDirectory(), !cwd.isEmpty, cwd != "~" { item.cwd = cwd }
            if let branch = pane.gitBranch, !branch.isEmpty { item.branch = branch }
            if pane.agentState == .ready, let screen = pane.terminalViewController?.visibleScreenText(),
               let question = AgentQuestion.parse(screen) {
                item.question = IPCAgentQuestion(
                    text: question.text,
                    detail: question.detail.isEmpty ? nil : question.detail,
                    choices: question.choices.map { IPCAgentQuestion.Choice(key: $0.key, label: $0.label) }
                )
            }
            return Pending(item: item, logPath: paneSessionLog[pane.id])
        }
        // A host's repositories and logs can't be read from here.
        if RemoteWindow.current != nil {
            completion(IPCResponse(result: IPCResult(agents: pending.map(\.item))))
            return
        }
        // The repository and the last reply mean git and reading the log.
        DispatchQueue.global(qos: .userInitiated).async {
            let maxLastMessage = 8000
            var lastByLog: [String: String] = [:]
            let agents = pending.map { p -> IPCAgentInfo in
                var item = p.item
                if let cwd = item.cwd {
                    let repo = ((GitService().repositoryRoot(from: cwd) ?? cwd) as NSString).lastPathComponent
                    if !repo.isEmpty { item.repo = repo }
                }
                if let log = p.logPath {
                    if lastByLog[log] == nil {
                        let turns = SessionTranscript.turns(at: URL(fileURLWithPath: log))
                        let last = turns.reversed().lazy
                            .filter { $0.role == .assistant }
                            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .first { !$0.isEmpty } ?? ""
                        lastByLog[log] = String(last.prefix(maxLastMessage))
                    }
                    if let last = lastByLog[log], !last.isEmpty { item.lastMessage = last }
                }
                return item
            }
            completion(IPCResponse(result: IPCResult(agents: agents)))
        }
    }

    /// `focus_attention`: raises the window on the next agent that needs the
    /// person. From outside the window, the focused pane counts when it is
    /// the one waiting for input.
    private func handleFocusAttention(completion: @escaping @Sendable (IPCResponse) -> Void) {
        var lists = AttentionOrder.Lists((host?.automationTabs ?? []).flatMap(\.panes))
        for worker in headless.all where lists.states[worker.paneID] == nil {
            lists.ids.append(worker.paneID)
            lists.states[worker.paneID] = worker.state
        }
        let current = activeAutomationContext()?.pane.id
        let next = current.flatMap { lists.states[$0] == .ready ? $0 : nil }
            ?? AttentionOrder.next(ids: lists.ids, states: lists.states, failed: lists.failed,
                                   from: current, fromBar: true)
        let approvals = !ApprovalQueue.shared.pending.isEmpty
        host?.automationRaiseAttention(paneID: next, approvals: approvals)
        var result = IPCResult()
        result.paneID = next?.uuidString.lowercased() ?? ""
        completion(IPCResponse(result: result))
    }

    private func handlePaneCurrent(paneID: UUID?, sandboxedCaller: SandboxedCaller?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        let context = paneID.map { automationPane(id: $0) } ?? activeAutomationContext()
        guard let context else {
            completion(IPCResponse(ok: false, error: "Pane not found"))
            return
        }
        completion(IPCResponse(result: IPCResult(
            pane: automationPaneInfo(tab: context.tab, pane: context.pane, controller: context.controller, for: sandboxedCaller)
        )))
    }

    /// `report`: the new pane reports to the pane the request came from (its
    /// exit and its messages wake that pane's wait_children). `onCreated`
    /// runs on the new pane before the reply describes it.
    func handlePaneSplit(
        paneID: UUID,
        direction: SplitDirection,
        cwd: String?,
        command: [String]?,
        focus: Bool,
        worktree: String?,
        name: String?,
        report: Bool = false,
        sandbox: PaneSandboxChoice = PaneSandboxChoice(),
        callerPID: pid_t = 0,
        sandboxedCaller: SandboxedCaller? = nil,
        onCreated: (@MainActor (PaneModel) -> Void)? = nil,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard let context = automationPane(id: paneID) else {
            completion(IPCResponse(ok: false, error: "Pane not found"))
            return
        }
        // From a sandboxed pane: a pane in the workspace of the one it splits,
        // offline if it is, or in a worktree of its own repository.
        var (cwd, sandbox) = (cwd, sandbox)
        if let sandboxedCaller {
            guard mayDrive(sandboxedCaller, paneID), let source = context.pane.terminalViewController?.sandbox else {
                completion(IPCResponse(ok: false, error: SandboxCaller.paneRefusal))
                return
            }
            switch directory(for: sandboxedCaller, requested: cwd, fallback: context.pane.resolvedWorkingDirectory() ?? "") {
            case .success(let folder): cwd = folder
            case .failure(let refusal):
                completion(IPCResponse(ok: false, error: refusal.message))
                return
            }
            sandbox = PaneSandboxChoice(
                sandboxed: true, allowNetwork: sandbox.allowNetwork,
                within: worktree == nil ? SandboxCaller.sandbox(splitting: source, for: sandboxedCaller.sandbox) : sandboxedCaller.sandbox
            )
        }
        var parent: UUID?
        if report {
            guard let caller = sandboxedCaller?.paneID ?? callerPane(callerPID) else {
                completion(IPCResponse(ok: false, error: "report needs the request to come from inside a Cortland pane"))
                return
            }
            parent = caller
        }
        let onCreated: @MainActor (PaneModel) -> Void = { [weak self] pane in
            if let parent { self?.desk.parentOf[pane.id] = parent }
            onCreated?(pane)
            self?.notifyDaemonPaneMeta(pane: pane)
        }
        // The new pane's name is checked before anything is split. It can't
        // collide with the new pane's own short id: names never look like one.
        if let name, let error = nameError(name, except: nil) {
            completion(IPCResponse(ok: false, error: error))
            return
        }
        guard let branch = worktree else {
            completeSplit(paneID: paneID, direction: direction, cwd: cwd, command: command, focus: focus, name: name, sandbox: sandbox, sandboxedCaller: sandboxedCaller, onCreated: onCreated, completion: completion)
            return
        }
        // Creating the worktree shells out to git (checks out files), so do
        // it off the main thread, then hop back to perform the UI split in
        // the resulting directory.
        var repoDirectory = context.pane.resolvedWorkingDirectory()
            ?? cwd ?? FileManager.default.currentDirectoryPath
        // Beside a sandboxed pane, git runs in its repository, not in the
        // folder it's in, which its agent chooses.
        let beside = context.pane.terminalViewController?.sandbox
        if let beside {
            switch sandboxedCaller.map({ SandboxCaller.worktreeRepository(for: $0.sandbox) })
                ?? SandboxCaller.worktreeRepository(beside: beside) {
            case .success(let repository): repoDirectory = repository
            case .failure(let refusal):
                completion(IPCResponse(ok: false, error: refusal.message))
                return
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, repoDirectory, sandbox] in
            let result = Result {
                let path = try WorktreeService().ensureWorktree(forBranch: branch, directory: repoDirectory,
                                                                sandboxWritable: beside != nil)
                if sandboxedCaller != nil,
                   let refusal = SandboxCaller.worktreeRefusal(branch: branch, path: path, repository: repoDirectory) {
                    throw refusal
                }
                return path
            }
            DispatchQueue.main.async {
                switch result {
                case .success(let worktreePath):
                    // If the coordinator deallocated (window closed mid-
                    // checkout), still answer the client — an optional-chained
                    // no-op here would leave it blocked forever and leak its fd.
                    guard let self else {
                        completion(IPCResponse(ok: false, error: "Window closed before split completed"))
                        return
                    }
                    var sandbox = sandbox
                    sandbox.within = sandbox.within.map { SandboxCaller.sandbox(worktree: worktreePath, for: $0) }
                    self.completeSplit(paneID: paneID, direction: direction, cwd: worktreePath, command: command, focus: focus, name: name, sandbox: sandbox, sandboxedCaller: sandboxedCaller, onCreated: onCreated, completion: completion)
                case .failure(let error):
                    completion(IPCResponse(ok: false, error: Self.worktreeErrorMessage(error)))
                }
            }
        }
    }

    private func handlePaneFocus(paneID: UUID, sandboxedCaller: SandboxedCaller?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        guard let context = automationPane(id: paneID), context.controller.focusPane(id: paneID) else {
            completion(IPCResponse(ok: false, error: "Pane not found"))
            return
        }
        completion(IPCResponse(result: IPCResult(
            pane: automationPaneInfo(tab: context.tab, pane: context.pane, controller: context.controller, for: sandboxedCaller)
        )))
    }

    private func handlePaneClose(paneID: UUID, force: Bool, completion: @escaping @Sendable (IPCResponse) -> Void) {
        // closePane(id:) skips the unsaved-edits prompt the mouse and keyboard
        // paths show, so refuse rather than silently drop a dirty buffer.
        if automationPane(id: paneID)?.pane.editorViewController?.isModified == true {
            completion(IPCResponse(ok: false, error: "Pane has unsaved changes; save or close it in Cortland first"))
            return
        }
        if force {
            let error = closeWorkerPane(paneID)
            completion(IPCResponse(ok: error == nil, error: error))
            return
        }
        guard let context = automationPane(id: paneID), context.controller.closePane(id: paneID) else {
            completion(IPCResponse(ok: false, error: "Pane not found or cannot close the last pane"))
            return
        }
        completion(IPCResponse())
    }

    private func handlePaneSendText(paneID: UUID, text: String, completion: @escaping @Sendable (IPCResponse) -> Void) {
        guard let terminal = automationPane(id: paneID)?.pane.terminalViewController else {
            completion(IPCResponse(ok: false, error: "Terminal pane not found"))
            return
        }
        terminal.send(text: text)
        completion(IPCResponse())
    }

    private func handlePaneRun(paneID: UUID, text: String, completion: @escaping @Sendable (IPCResponse) -> Void) {
        guard let terminal = automationPane(id: paneID)?.pane.terminalViewController else {
            completion(IPCResponse(ok: false, error: "Terminal pane not found"))
            return
        }
        terminal.send(pasting: text)
        // TUIs that treat a burst of stdin as a paste (Claude Code, Codex)
        // swallow a carriage return delivered in the same chunk, leaving
        // the text sitting in the input box unsubmitted. Deliver Enter as
        // its own write once the paste settles so it registers as a real
        // keypress; shells execute on it either way.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
            terminal.send(key: "enter")
            completion(IPCResponse())
        }
    }

    private func handlePaneSendKey(paneID: UUID, key: String, completion: @escaping @Sendable (IPCResponse) -> Void) {
        guard let terminal = automationPane(id: paneID)?.pane.terminalViewController else {
            completion(IPCResponse(ok: false, error: "Terminal pane not found"))
            return
        }
        guard terminal.send(key: key) else {
            completion(IPCResponse(ok: false, error: "Unsupported key: \(key)"))
            return
        }
        completion(IPCResponse())
    }

    private func handlePaneRead(
        paneID: UUID,
        source: String,
        lines: Int?,
        json: Bool,
        since: String?,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard let terminal = automationPane(id: paneID)?.pane.terminalViewController else {
            completion(IPCResponse(ok: false, error: "Terminal pane not found"))
            return
        }
        if json {
            let records = terminal.recentCommandRecords(limit: lines).map {
                IPCCommandRecord(command: $0.command, exitCode: $0.exitCode, duration: $0.duration, output: $0.output)
            }
            completion(IPCResponse(result: IPCResult(commands: records)))
        } else if source == "recent" {
            // Only the recent-output buffer has a stable cursor; a `since` delta
            // read reports the new cursor (and `truncated` when it re-synced).
            //
            // IPC commands run on the main thread, and normalizing a recent read
            // is real work: two regex passes over a 64KB stream, a redraw collapse,
            // a line cap. So copy the pane's buffers here (cheap) and do the rest
            // on a background queue — `sendResponse` already runs off main.
            let snapshot = terminal.recentReadSnapshot(since: since)
            DispatchQueue.global(qos: .userInitiated).async {
                let read = TerminalText.recentRead(snapshot, since: since, lineLimit: lines)
                completion(IPCResponse(result: IPCResult(
                    text: read.text, cursor: read.cursor, truncated: read.truncated ? true : nil)))
            }
        } else {
            completion(IPCResponse(result: IPCResult(text: terminal.visibleScreenText(lineLimit: lines))))
        }
    }

    private func handleWaitAgentStatus(
        paneID: UUID,
        status: AgentState,
        timeoutMS: Int,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard automationPane(id: paneID) != nil else {
            completion(IPCResponse(ok: false, error: "Pane not found"))
            return
        }
        waitForAgentStatus(paneID: paneID, target: status, timeoutMS: timeoutMS) { outcome in
            switch outcome {
            case .matched:
                completion(IPCResponse(result: IPCResult(matched: true)))
            case .timedOut:
                completion(IPCResponse(result: IPCResult(matched: false)))
            case .paneClosed:
                completion(IPCResponse(ok: false, error: "Pane closed while waiting"))
            }
        }
    }

    private func handleWaitOutput(
        paneID: UUID,
        match: String,
        timeoutMS: Int,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard let terminal = automationPane(id: paneID)?.pane.terminalViewController else {
            completion(IPCResponse(ok: false, error: "Terminal pane not found"))
            return
        }
        waitForOutput(terminal: terminal, match: match, timeoutMS: timeoutMS) { outcome in
            switch outcome {
            case .matched:
                completion(IPCResponse(result: IPCResult(matched: true)))
            case .timedOut:
                completion(IPCResponse(result: IPCResult(matched: false)))
            case .paneClosed:
                completion(IPCResponse(ok: false, error: "Pane closed while waiting"))
            }
        }
    }

    private func handleWorktreeList(cwd: String?, sandboxedCaller: SandboxedCaller?,
                                    completion: @escaping @Sendable (IPCResponse) -> Void) {
        let directory: String
        if let sandbox = sandboxedCaller?.sandbox {
            guard let root = sandbox.workspace, sandbox.gitConfigProtected else {
                completion(IPCResponse(ok: false, error: SandboxCaller.worktreeListRefusal))
                return
            }
            directory = root
        } else {
            guard let found = worktreeDirectory(cwd: cwd, orFail: completion) else { return }
            directory = found
        }
        // Listing runs `git worktree list --porcelain`, so shell out off the
        // main thread and hop back to reply, matching the other worktree verbs.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { () throws -> [IPCWorktreeInfo] in
                guard let repoRoot = GitService().repositoryRoot(from: directory) else {
                    throw WorktreeService.WorktreeError.notAGitRepository
                }
                return try WorktreeService().listWorktrees(repoRoot: repoRoot).map {
                    IPCWorktreeInfo(path: $0.path, branch: $0.branch, head: $0.head,
                                    detached: $0.isDetached, locked: $0.isLocked, bare: $0.isBare)
                }
            }
            DispatchQueue.main.async {
                switch result {
                case .success(let worktrees):
                    completion(IPCResponse(result: IPCResult(worktrees: worktrees)))
                case .failure(let error):
                    completion(IPCResponse(ok: false, error: Self.worktreeErrorMessage(error)))
                }
            }
        }
    }

    private func handleExtensionValidate(folder: String, completion: @escaping @Sendable (IPCResponse) -> Void) {
        // Runs the extension's own `panel` command, so check off the main
        // thread and hop back to reply, like the worktree verbs.
        DispatchQueue.global(qos: .userInitiated).async {
            let report = ExtensionValidator.validate(folder: URL(fileURLWithPath: folder, isDirectory: true))
            DispatchQueue.main.async {
                completion(IPCResponse(result: IPCResult(validation: report)))
            }
        }
    }

    private func handleExtensionInstall(url: String, completion: @escaping @Sendable (IPCResponse) -> Void) {
        // The registry clones off the main thread and rescans when done.
        Task {
            do {
                let installed = try await ExtensionRegistry.shared.install(from: url)
                completion(IPCResponse(result: IPCResult(installation: installed)))
            } catch {
                completion(IPCResponse(ok: false, error: error.localizedDescription))
            }
        }
    }

    private func handleExtensionUpdate(id: String, completion: @escaping @Sendable (IPCResponse) -> Void) {
        Task {
            do {
                // A pane process can ask for this, so new upstream code must
                // not run until the user re-enables it (Preferences updates
                // are the user's own click and keep the extension enabled).
                let update = try await ExtensionRegistry.shared.update(id, disableIfChanged: true)
                let text = update.disabled == true
                    ? "\(id) was updated and has been disabled. Re-enable it in Cortland (Settings > Extensions) to run the new version."
                    : nil
                completion(IPCResponse(result: IPCResult(text: text, update: update)))
            } catch {
                completion(IPCResponse(ok: false, error: error.localizedDescription))
            }
        }
    }

    private func handleWorktreeRemove(
        branch: String,
        cwd: String?,
        force: Bool,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard let directory = worktreeDirectory(cwd: cwd, orFail: completion) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try WorktreeService().removeWorktree(forBranch: branch, directory: directory, force: force) }
            DispatchQueue.main.async {
                switch result {
                case .success:
                    completion(IPCResponse(ok: true))
                case .failure(let error):
                    completion(IPCResponse(ok: false, error: Self.worktreeErrorMessage(error)))
                }
            }
        }
    }

    private func handleWorktreePrune(cwd: String?, completion: @escaping @Sendable (IPCResponse) -> Void) {
        guard let directory = worktreeDirectory(cwd: cwd, orFail: completion) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try WorktreeService().pruneWorktrees(directory: directory) }
            DispatchQueue.main.async {
                switch result {
                case .success(let output):
                    completion(IPCResponse(ok: true, result: IPCResult(text: output)))
                case .failure(let error):
                    completion(IPCResponse(ok: false, error: Self.worktreeErrorMessage(error)))
                }
            }
        }
    }

    private func handleReportTelemetry(
        paneID: UUID,
        usage: TranscriptUsage,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        // Store the latest per-pane usage. Keep it even for a pane we can't
        // currently resolve — it may be mid-churn.
        paneTelemetry[paneID] = usage
        pruneStaleTelemetry(keeping: paneID)
        let cost = usage.estimatedCostUSD(rates: telemetryRates).map { String(format: "$%.4f", $0) } ?? "n/a"
        Log.debug("telemetry pane=\(paneID.uuidString.prefix(8)) model=\(usage.model ?? "?") in=\(usage.totalInputTokens) out=\(usage.outputTokens) est=\(cost)", category: "telemetry")
        // Surface it on the owning tab so the agents-panel dashboard can read
        // it, and nudge the panel to refresh.
        let tab = automationPane(id: paneID)?.tab
        tab.map(updateTabTelemetry)
        NotificationCenter.default.post(name: .paneTelemetryChanged, object: tab)
        emitTelemetryEvent(paneID: paneID, tab: tab, usage: usage)
        completion(IPCResponse(ok: true))
    }

    private func handleResetTelemetry(paneID: UUID, completion: @escaping @Sendable (IPCResponse) -> Void) {
        // A new session started in this pane (SessionStart hook after
        // startup or /clear): the previous session's usage no longer
        // describes it, so blank the dashboard row instead of showing the
        // old context bar until the first turn of the new session ends.
        paneTelemetry.removeValue(forKey: paneID)
        Log.debug("telemetry reset pane=\(paneID.uuidString.prefix(8))", category: "telemetry")
        let tab = automationPane(id: paneID)?.tab
        tab.map(updateTabTelemetry)
        NotificationCenter.default.post(name: .paneTelemetryChanged, object: tab)
        emitTelemetryEvent(paneID: paneID, tab: tab, usage: TranscriptUsage())
        completion(IPCResponse(ok: true))
    }

    // MARK: - Session titles

    /// Applies `[session_titles]`. A changed setting starts a fresh queue, so
    /// titles come back as panes next report; an unchanged one keeps them.
    func setSessionTitles(_ config: SessionTitlesConfig) {
        guard config != sessionTitlesConfig else { return }
        sessionTitlesConfig = config
        if config.enabled {
            let queue = LiveSessionTitleQueue(ollamaModel: config.ollamaModel)
            queue.onTitled = { [weak self] logPath, _ in self?.applySessionTitles(forLog: logPath) }
            sessionTitleQueue = queue
        } else {
            sessionTitleQueue = nil
        }
        applySessionTitles(forLog: nil)
    }

    /// Records the session a telemetry report names. A log under the agent's
    /// own session directory becomes the pane's session and is titled once;
    /// anything else is ignored, except that a reset (SessionStart) without one
    /// still ends the old session.
    private func noteSession(paneID: UUID, logPath: String?, agent: String?, isReset: Bool) {
        guard RemoteWindow.current == nil else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let live = Set(host?.automationTabs.flatMap { $0.panes.map(\.id) } ?? []).union(headless.paneIDs)
        paneSessionLog = paneSessionLog.filter { $0.key == paneID || live.contains($0.key) }
        if let reported = logPath, let known = LiveSessionTitles.agent(named: agent),
           let logPath = LiveSessionTitles.canonicalAgentLog(reported, agent: known, home: home) {
            paneSessionLog[paneID] = logPath
            // A brand-new log has nothing to title yet; the queue lets it be
            // asked again after the first turn.
            sessionTitleQueue?.request(logPath, agent: known)
            applySessionTitle(paneID: paneID)
        } else if isReset {
            endSession(paneID: paneID)
        }
    }

    /// Where the session logged at `logPath` is still running, if in exactly one place.
    func runningSession(forLog logPath: String) -> RunningSession? {
        let panes = Set(host?.automationTabs.flatMap { $0.panes.map(\.id) } ?? [])
        return RunningSession.find(log: logPath, sessionLogs: paneSessionLog, panes: panes, headless: Set(headless.running.map(\.paneID)))
    }

    func endSession(paneID: UUID) {
        guard paneSessionLog.removeValue(forKey: paneID) != nil else { return }
        applySessionTitle(paneID: paneID)
    }

    /// Sets the pane's `sessionTitle` from its session's title and nudges the
    /// Agents panel when it changed.
    private func applySessionTitle(paneID: UUID) {
        guard let context = automationPane(id: paneID) else { return }
        let title = paneSessionLog[paneID].flatMap { sessionTitleQueue?.title(for: $0) }
        guard context.pane.sessionTitle != title else { return }
        context.pane.sessionTitle = title
        NotificationCenter.default.post(name: .paneTelemetryChanged, object: context.tab)
    }

    /// Refreshes every pane in the session logged at `logPath` (every pane
    /// when nil).
    private func applySessionTitles(forLog logPath: String?) {
        guard let host else { return }
        for pane in host.automationTabs.flatMap(\.panes) where logPath == nil || paneSessionLog[pane.id] == logPath {
            applySessionTitle(paneID: pane.id)
        }
    }

    /// Effective rate card (config overrides over defaults), via the host.
    private var telemetryRates: [String: TelemetryRate] {
        host?.telemetryRates ?? TelemetryRates.defaults
    }

    /// Sets `tab.telemetry` to its primary agent pane's usage: the active pane's
    /// if it reported, else the pane with the most billed responses. Avoids
    /// summing across panes, which would conflate distinct agents/models. Prices
    /// it once here so the view never needs the rate card. Every reporting
    /// pane also lands in `tab.paneTelemetries` (each priced at its own model)
    /// so cost roll-ups see the whole split, not just the primary pane.
    private func updateTabTelemetry(_ tab: TabModel) {
        let usage: TranscriptUsage?
        if let active = tab.activePane, let activeUsage = paneTelemetry[active.id] {
            usage = activeUsage
        } else {
            usage = tab.panes
                .compactMap { paneTelemetry[$0.id] }
                .max(by: { $0.assistantResponses < $1.assistantResponses })
        }
        tab.telemetry = usage
        tab.telemetryCostUSD = usage?.estimatedCostUSD(rates: telemetryRates)
        tab.paneTelemetries = tab.panes.compactMap { pane in
            paneTelemetry[pane.id].map {
                PaneTelemetry(paneID: pane.id, usage: $0, costUSD: $0.estimatedCostUSD(rates: telemetryRates))
            }
        }
    }

    /// Resolves the directory a worktree command operates from: an explicit
    /// `--cwd`, else the active pane's working directory, else the process cwd.
    /// A sandboxed pane's is its repository, not where it says it is; nil
    /// after answering that it has none.
    private func worktreeDirectory(cwd: String?, orFail completion: @escaping @Sendable (IPCResponse) -> Void) -> String? {
        if cwd == nil, let sandbox = activeAutomationContext()?.pane.terminalViewController?.sandbox {
            guard let root = sandbox.workspace, sandbox.gitConfigProtected else {
                completion(IPCResponse(ok: false, error: SandboxCaller.focusedWorktreeRefusal))
                return nil
            }
            return root
        }
        return cwd
            ?? activeAutomationContext()?.pane.resolvedWorkingDirectory()
            ?? FileManager.default.currentDirectoryPath
    }

    // MARK: - Pane split

    /// Performs the UI split and replies with the new pane, re-resolving the
    /// target so a worktree split (which detoured through a background queue)
    /// still finds it.
    private func completeSplit(
        paneID: UUID,
        direction: SplitDirection,
        cwd: String?,
        command: [String]?,
        focus: Bool,
        name: String?,
        sandbox: PaneSandboxChoice,
        sandboxedCaller: SandboxedCaller?,
        onCreated: (@MainActor (PaneModel) -> Void)? = nil,
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard let context = automationPane(id: paneID) else {
            completion(IPCResponse(ok: false, error: "Pane not found"))
            return
        }
        guard let pane = context.controller.splitPane(
            direction: direction,
            targetPaneID: paneID,
            initialDirectory: cwd,
            command: command,
            sandbox: sandbox,
            focus: focus
        ) else {
            completion(IPCResponse(ok: false, error: "Unable to split pane (the tab may be at its pane limit)"))
            return
        }
        // Checked when the split was asked for; a worktree split's checkout
        // gave another request time to take the name, so the pane then stays
        // unnamed rather than failing a split that already happened.
        if let name { renamePane(pane, to: name) }
        onCreated?(pane)
        completion(IPCResponse(result: IPCResult(
            pane: automationPaneInfo(tab: context.tab, pane: pane, controller: context.controller, for: sandboxedCaller)
        )))
    }

    private static func worktreeErrorMessage(_ error: Error) -> String {
        if let refusal = error as? SandboxCaller.Refusal { return refusal.message }
        return WorktreeCore.errorMessage(error)
    }
}
