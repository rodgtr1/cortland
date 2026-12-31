import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Foundation

/// Workers that report back, messages between panes, and tasks: the state
/// behind `pane_split` with `report`, `pane_message`, `wait_children`, and the
/// `task_*` verbs. The same contract as Cortland for Linux (docs/protocol.md
/// §13.2 and §13.3 there). Owned by `AutomationCoordinator`, which handles the
/// verbs in the extension below.
final class WorkerDesk {
    /// Each worker pane, and the pane it reports to.
    var parentOf: [UUID: UUID] = [:]
    /// Messages waiting to be typed into a pane, oldest first.
    var outbox: [UUID: [String]] = [:]
    /// Panes whose outbox has a delivery pass scheduled.
    var flushing: Set<UUID> = []

    struct ChildWaiter {
        let id: UUID
        let lead: UUID
        let timer: Timer
        let completion: (IPCResponse) -> Void
    }
    /// `wait_children` requests still open.
    var childWaiters: [ChildWaiter] = []
    /// Worker events that came while nothing waited, per lead (latest 100).
    /// One whose words were typed into the lead's pane isn't here.
    var childEvents: [UUID: [IPCWorkerEvent]] = [:]
    /// Tasks by id. They live in the running app, not across a restart.
    var tasks: [String: TaskBoard.Task] = [:]
    /// Which panes lead what in every repository's queue, as cortlandd says.
    var queueLeads: [QueueLeadWork] = []

    /// The pane of a queue item's worker, open or not; nil before it starts.
    func workerPane(of item: QueueLeadWork.Item) -> UUID? {
        tasks[item.task]?.workers.first { $0.id == item.worker }?.paneID
    }

    /// The queue lead of each queue worker's pane.
    var queueLeadOfWorker: [UUID: PaneTaskTag.Lead] {
        var out: [UUID: PaneTaskTag.Lead] = [:]
        for work in queueLeads {
            guard let lead = UUID(uuidString: work.pane) else { continue }
            // One waiting to start again has no worker now, whatever its last run left open.
            for item in work.items where item.state != .ready && item.state != .draft {
                if let worker = workerPane(of: item) { out[worker] = PaneTaskTag.Lead(label: work.label, paneID: lead) }
            }
        }
        return out
    }

    /// The task `pane` works on, and its index among that task's workers.
    func task(ofWorker pane: UUID) -> (id: String, index: Int)? {
        for (id, task) in tasks {
            if let index = task.workerIndex(pane: pane) { return (id, index) }
        }
        return nil
    }

    /// Whether `pane` is a worker that hasn't reported yet, so the checks
    /// after its turns wait.
    func holdsChecks(pane: UUID) -> Bool {
        guard let (id, index) = task(ofWorker: pane), let status = tasks[id]?.workers[index].status else { return false }
        return ["starting", "working", "waiting on lead"].contains(status)
    }

    /// The pane shows this while messages wait on what the person typed.
    static var heldNotice: String { TaskBoard.heldNotice }

    /// Agent CLIs that get Cortland's brief as their prompt by default.
    static var briefedAgents: Set<String> { TaskBoard.briefedAgents }

    struct PanePID {
        let pane: UUID
        let pid: pid_t
        let running: Bool
    }

    /// Each pane's own process, for finding a caller's pane. Only running
    /// ones: an exited pane's pid may since belong to an unrelated process.
    static func livePanePIDs(_ panes: [PanePID]) -> [pid_t: UUID] {
        var map: [pid_t: UUID] = [:]
        for entry in panes where entry.running && entry.pid > 0 { map[entry.pid] = entry.pane }
        return map
    }

    /// Who may add a note to `task`: its lead, the person (outside every
    /// task), or one of its own workers. Not a worker on another task.
    static func mayNote(_ task: TaskBoard.Task, caller: UUID?, callerTask: String?) -> Bool {
        TaskBoard.mayNote(task, caller: caller, callerTask: callerTask)
    }

    static func timestamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

extension AutomationCoordinator {
    // MARK: - Who's asking

    /// The pane the requesting process runs in: its pid, followed up the
    /// process tree to a pane's own process. Nil outside every pane.
    func callerPane(_ pid: pid_t) -> UUID? {
        // A host's pid is nothing on this Mac: cortlandd says which pane it is.
        if RemoteWindow.current != nil { return forwardedCaller }
        guard pid > 0, let host else { return nil }
        let panes = host.automationTabs.flatMap(\.panes).compactMap { pane -> WorkerDesk.PanePID? in
            guard let terminal = pane.terminalViewController else { return nil }
            return WorkerDesk.PanePID(pane: pane.id, pid: terminal.shellProcessID, running: terminal.isProcessRunning)
        }
        return AgentMail.pane(forPID: pid, panePIDs: WorkerDesk.livePanePIDs(panes), parentOf: AgentMail.parentPID(of:))
    }

    func pane(_ id: UUID) -> PaneModel? {
        automationPane(id: id)?.pane
    }

    private func shortID(of id: UUID) -> String {
        PaneModel.shortID(for: id)
    }

    /// How a pane signs its messages: a worker as "tk3f9.2 reviewer", any
    /// other pane by its name, else "#" and its short id.
    func senderLabel(_ id: UUID) -> String {
        if let (taskID, index) = desk.task(ofWorker: id), let worker = desk.tasks[taskID]?.workers[index] {
            return worker.label
        }
        return AgentMail.label(name: pane(id)?.name, shortID: shortID(of: id))
    }

    // MARK: - Delivery

    /// Messages go only to a running program, such as an agent, never to a
    /// bare shell prompt.
    private func acceptsMessages(_ terminal: TerminalViewController?) -> Bool {
        guard let terminal, terminal.isProcessRunning else { return false }
        return terminal.startedWithCommand || terminal.hasForegroundProgram
    }

    func acceptsMessages(pane id: UUID) -> Bool {
        acceptsMessages(pane(id)?.terminalViewController)
    }

    func deliver(_ envelope: String, to paneID: UUID) {
        desk.outbox[paneID, default: []].append(envelope)
        flushOutbox(paneID)
    }

    /// Types the pane's next message, unless the person is typing there: a
    /// message never lands in the middle of their sentence, or gets glued onto
    /// text they haven't sent. Nor while a question is on screen with no hook
    /// to say so: it would answer it. One at a time, at least 800 ms apart.
    private func flushOutbox(_ paneID: UUID) {
        guard !desk.flushing.contains(paneID) else { return }
        let terminal = pane(paneID)?.terminalViewController
        guard let terminal, acceptsMessages(terminal) else {
            desk.outbox[paneID] = nil  // nobody left to read it
            if terminal?.noticeText == WorkerDesk.heldNotice { terminal?.setNotice(nil) }
            return
        }
        guard var queue = desk.outbox[paneID], !queue.isEmpty else {
            desk.outbox[paneID] = nil
            return
        }
        let typing = terminal.isBeingTypedIn || terminal.isAskingWithoutHook
        if terminal.hasUnsentInput {
            terminal.setNotice(WorkerDesk.heldNotice)
        } else if terminal.noticeText == WorkerDesk.heldNotice {
            terminal.setNotice(nil)
        }
        if !typing {
            let envelope = queue.removeFirst()
            // Typed: no wait repeats it.
            if let index = desk.childEvents[paneID]?.firstIndex(where: { $0.envelope == envelope }) {
                desk.childEvents[paneID]?.remove(at: index)
            }
            Self.typeIntoAgent(terminal, envelope)
        }
        desk.outbox[paneID] = queue.isEmpty ? nil : queue
        // The next one (or this one, retried) after the Enter has landed. The
        // cooldown holds even with nothing queued, so a message delivered right
        // after this one can't be typed before this one's Enter.
        desk.flushing.insert(paneID)
        DispatchQueue.main.asyncAfter(deadline: .now() + (typing ? 0.5 : 0.8)) { [weak self] in
            self?.desk.flushing.remove(paneID)
            self?.flushOutbox(paneID)
        }
    }

    /// Agent TUIs treat a burst of input as a paste and swallow an Enter in
    /// the same chunk, so Enter goes on its own once the paste settles.
    static func typeIntoAgent(_ terminal: TerminalViewController, _ text: String) {
        terminal.send(pasting: text)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
            _ = terminal.send(key: "enter")
        }
    }

    // MARK: - Worker events

    /// Something a worker did, for its lead's `wait_children`: handed to the
    /// waits open now, else kept for the next one. What it says (`text`)
    /// reaches the lead once: with no wait open it's typed into the lead's
    /// pane as `envelope` (nil when nothing there takes messages), and once
    /// typed its event goes. True when an open wait took it.
    @discardableResult
    func workerEvent(
        _ child: UUID, type: String, exitCode: Int? = nil, state: String? = nil,
        text: String? = nil, envelope: String? = nil
    ) -> Bool {
        guard let lead = desk.parentOf[child] else { return false }
        var event = IPCWorkerEvent(
            type: type, paneID: child.uuidString.lowercased(), name: senderLabel(child),
            at: WorkerDesk.timestamp(), exitCode: exitCode, state: state, text: text.map(AgentMail.clean)
        )
        if text != nil { event.from = event.name }
        if let (taskID, index) = desk.task(ofWorker: child) {
            event.task = taskID
            event.worker = desk.tasks[taskID]?.workers[index].id
        }
        let waiting = desk.childWaiters.filter { $0.lead == lead }
        guard !waiting.isEmpty else {
            event.envelope = envelope
            var pending = desk.childEvents[lead, default: []]
            pending.append(event)
            desk.childEvents[lead] = Array(pending.suffix(100))
            if let envelope { deliver(envelope, to: lead) }
            return false
        }
        desk.childWaiters.removeAll { $0.lead == lead }
        for waiter in waiting {
            waiter.timer.invalidate()
            var result = IPCResult(matched: true)
            result.events = [event]
            waiter.completion(IPCResponse(result: result))
        }
        return true
    }

    /// A worker's program ended: its lead hears how, with the last lines of
    /// its screen, and its task records it.
    @objc func terminalProcessDidExit(_ notification: Notification) {
        guard let terminal = notification.object as? TerminalViewController,
              let host,
              let pane = host.automationTabs.lazy.flatMap(\.panes).first(where: { $0.terminalViewController === terminal }) else { return }
        // A pane that ran the agent directly (Session Recall resume, a
        // Worktrees launch, task spawn) has no shell prompt to end its
        // session, so the program's exit does.
        endSession(paneID: pane.id)
        if daemonOwnsTasks && terminal.isDaemonBacked {
            let isLocalTaskWorker = desk.task(ofWorker: pane.id).map { !daemonTaskIDs.contains($0.id) } ?? false
            if !isLocalTaskWorker { return }
        }
        guard let lead = desk.parentOf[pane.id] else { return }
        let exitCode = notification.userInfo?["exitCode"] as? Int
        let workerRef = desk.task(ofWorker: pane.id)
        let worker = workerRef.flatMap { desk.tasks[$0.id]?.workers[$0.index] }
        let readTarget = worker?.id ?? pane.name ?? pane.id.uuidString.lowercased()
        // The recent output, not the visible read: that one scans only the
        // bottom rows, and a short command's output sits at the top.
        let recent = TerminalText.recentRead(terminal.recentReadSnapshot(since: nil), since: nil, lineLimit: 40).text
        let report = AgentMail.exitReport(exitCode: exitCode, screen: recent, readTarget: readTarget)
        let envelope = acceptsMessages(pane: lead)
            ? AgentMail.wrap(from: senderLabel(pane.id), report,
                             attributes: [("task", workerRef?.id ?? ""), ("kind", "exit")])
            : nil
        if let (taskID, index) = workerRef, var task = desk.tasks[taskID] {
            if !task.workers[index].status.hasPrefix("accepted") {
                task.workers[index].status = exitCode.map { "exited \($0)" } ?? "ended"
            }
            desk.tasks[taskID] = task
            logToTask(taskID, from: task.workers[index].label, to: "lead", kind: "exit", text: report)
        }
        workerEvent(pane.id, type: "exit", exitCode: exitCode, text: report, envelope: envelope)
    }

    /// A running worker finished a turn or stopped for input: its lead's wait
    /// wakes. (A worker whose program ended reports that as its exit instead.)
    func workerAgentStateChanged(_ pane: PaneModel) {
        let isLocalTaskWorker = desk.task(ofWorker: pane.id).map { !daemonTaskIDs.contains($0.id) } ?? false
        if !(daemonOwnsTasks && pane.terminalViewController?.isDaemonBacked == true && !isLocalTaskWorker),
           desk.parentOf[pane.id] != nil, pane.terminalViewController?.isProcessRunning == true,
           pane.agentState == .done || pane.agentState == .ready {
            workerEvent(pane.id, type: "agent_state", state: pane.agentState.rawValue)
        }
        if desk.task(ofWorker: pane.id) != nil { refreshTaskViews() }
    }

    /// A closed pane stops reporting and being reported to; its task records
    /// it, and a wait on it fails. A closed worker's lead hears of it, so its
    /// `wait_children` doesn't sit until the timeout.
    func workerPaneClosed(_ id: UUID) {
        if daemonOwnsTasks {
            daemonControlClient?.sendWindowUpdate([
                "kind": .string("pane_closed"),
                "paneId": .string(id.uuidString.lowercased()),
            ])
            let isDaemonTaskWorker = desk.task(ofWorker: id).map { daemonTaskIDs.contains($0.id) } ?? false
            let isDaemonManaged = daemonParentChildren.contains(id)
                || isDaemonTaskWorker
                || pane(id)?.terminalViewController?.isDaemonBacked == true
            if isDaemonManaged {
                let waiting = desk.childWaiters.filter { $0.lead == id }
                desk.childWaiters.removeAll { $0.lead == id }
                for waiter in waiting {
                    waiter.timer.invalidate()
                    waiter.completion(IPCResponse(ok: false, error: "Pane closed while waiting"))
                }
                return
            }
        }
        if desk.parentOf[id] != nil { workerEvent(id, type: "closed") }
        desk.parentOf[id] = nil
        desk.parentOf = desk.parentOf.filter { $0.value != id }
        desk.outbox[id] = nil
        desk.childEvents[id] = nil
        if let (taskID, index) = desk.task(ofWorker: id), var task = desk.tasks[taskID],
           !task.workers[index].status.hasSuffix("closed") {
            task.workers[index].status = task.workers[index].status == "accepted" ? "accepted, closed" : "closed"
            desk.tasks[taskID] = task
            saveTask(taskID)
        }
        let waiting = desk.childWaiters.filter { $0.lead == id }
        desk.childWaiters.removeAll { $0.lead == id }
        for waiter in waiting {
            waiter.timer.invalidate()
            waiter.completion(IPCResponse(ok: false, error: "Pane closed while waiting"))
        }
    }

    // MARK: - pane_message and wait_children

    func handlePaneMessage(
        to paneID: UUID, text: String, callerPID: pid_t, completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard pane(paneID) != nil else {
            completion(IPCResponse(ok: false, error: "Pane not found"))
            return
        }
        let sender = callerPane(callerPID)
        if sender == paneID {
            completion(IPCResponse(ok: false, error: "A pane can't send a message to itself"))
            return
        }
        guard acceptsMessages(pane: paneID) else {
            completion(IPCResponse(ok: false, error: "That pane is at a shell prompt; messages go only to a running program, such as an agent"))
            return
        }
        let fromWorker = sender.flatMap { desk.task(ofWorker: $0) }
        let toWorker = desk.task(ofWorker: paneID)
        // A worker talks to its own lead and the other workers on its task,
        // and nobody else.
        if let fromWorker, let task = desk.tasks[fromWorker.id], paneID != task.leadPane, toWorker?.id != fromWorker.id {
            completion(IPCResponse(ok: false, error: "A worker can message only its lead and the other workers on task \(task.id)"))
            return
        }
        let taskID = fromWorker?.id ?? toWorker?.id
        var label = sender.map(senderLabel) ?? "outside Cortland"
        if let taskID, let sender, sender == desk.tasks[taskID]?.leadPane { label = "\(taskID) lead" }
        let envelope = AgentMail.wrap(from: label, text, attributes: [("task", taskID ?? "")])
        // A worker writing to its lead wakes the lead's wait.
        if let sender, desk.parentOf[sender] == paneID {
            workerEvent(sender, type: "message", text: text, envelope: envelope)
        } else {
            deliver(envelope, to: paneID)
        }
        if let taskID, var task = desk.tasks[taskID] {
            let to: String
            if let toWorker, toWorker.id == taskID {
                to = task.workers[toWorker.index].label
                // The lead's answer, or feedback on a report, sets it going again.
                if sender == task.leadPane, ["waiting on lead", "reported"].contains(task.workers[toWorker.index].status) {
                    task.workers[toWorker.index].status = "working"
                    desk.tasks[taskID] = task
                }
            } else {
                to = paneID == task.leadPane ? "lead" : senderLabel(paneID)
            }
            let who = fromWorker.map { task.workers[$0.index].label } ?? (sender == task.leadPane ? "lead" : label)
            logToTask(taskID, from: who, to: to, kind: "message", text: text)
        }
        var result = IPCResult()
        result.from = label
        // Waiting on the person, not just on the previous message's cooldown.
        if desk.outbox[paneID] != nil, pane(paneID)?.terminalViewController?.isBeingTypedIn == true { result.held = true }
        completion(IPCResponse(result: result))
    }

    func handleWaitChildren(
        lead ref: UUID?, timeoutMS: Int, callerPID: pid_t,
        registerDisconnect: (@escaping @Sendable () -> Void) -> Void = { _ in },
        completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        guard let lead = ref ?? callerPane(callerPID), pane(lead) != nil else {
            completion(IPCResponse(ok: false, error: "wait_children needs a pane: run it inside one, or name one"))
            return
        }
        if let pending = desk.childEvents.removeValue(forKey: lead), !pending.isEmpty {
            // Their envelopes not typed yet never will be.
            for envelope in pending.compactMap(\.envelope) {
                if let index = desk.outbox[lead]?.firstIndex(of: envelope) { desk.outbox[lead]?.remove(at: index) }
            }
            if desk.outbox[lead]?.isEmpty == true {
                desk.outbox[lead] = nil
                let terminal = pane(lead)?.terminalViewController
                if terminal?.noticeText == WorkerDesk.heldNotice { terminal?.setNotice(nil) }
            }
            var result = IPCResult(matched: true)
            result.events = pending
            completion(IPCResponse(result: result))
            return
        }
        guard desk.parentOf.values.contains(lead) else {
            completion(IPCResponse(ok: false, error: "No workers report to that pane; start them with report (cortland-ctl run)"))
            return
        }
        let id = UUID()
        // .common modes so the deadline fires during modal/tracking loops too.
        let timer = Timer(timeInterval: Double(timeoutMS) / 1000, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let index = self.desk.childWaiters.firstIndex(where: { $0.id == id }) else { return }
                let waiter = self.desk.childWaiters.remove(at: index)
                var result = IPCResult(matched: false)
                result.events = []
                waiter.completion(IPCResponse(result: result))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        desk.childWaiters.append(WorkerDesk.ChildWaiter(id: id, lead: lead, timer: timer, completion: completion))
        // A client that hung up stops waiting, so later events are typed into
        // the pane or kept for the next wait instead of going to a dead socket.
        registerDisconnect { [weak self] in
            DispatchQueue.main.async { self?.dropChildWaiter(id) }
        }
    }

    func dropChildWaiter(_ id: UUID) {
        guard let index = desk.childWaiters.firstIndex(where: { $0.id == id }) else { return }
        desk.childWaiters.remove(at: index).timer.invalidate()
    }

    // MARK: - Tasks

    private func saveTask(_ taskID: String) {
        guard !isDaemonOwnedTask(taskID), RemoteWindow.current == nil else { return }
        guard let task = desk.tasks[taskID] else { return }
        if case .failure(let error) = TaskBoard.save(TaskBoard.render(task), to: URL(fileURLWithPath: task.file)) {
            Log.error(error.message, category: "tasks")
        }
        refreshTaskViews()
    }

    private func logToTask(_ taskID: String, from: String, to: String, kind: String, text: String) {
        desk.tasks[taskID]?.log.append(TaskBoard.Entry(at: Date(), from: from, to: to, kind: kind, text: AgentMail.clean(text)))
        saveTask(taskID)
    }

    private func workerTag(_ worker: TaskBoard.Worker) -> (status: String, tone: TaskTone) {
        if let paneID = worker.paneID, let pane = pane(paneID),
           pane.terminalViewController?.isProcessRunning == true, pane.agentState == .ready {
            return ("needs you", .attention)
        }
        let status = worker.status
        let tone: TaskTone
        if status == "working" || status == "starting" {
            tone = .active
        } else if status == "waiting on lead" || status == "reported" {
            tone = .waiting
        } else if status.hasPrefix("accepted") || status == "exited 0" {
            tone = .good
        } else if status.hasPrefix("exited") || status == "ended" {
            tone = .bad
        } else {
            tone = .quiet
        }
        return (status, tone)
    }

    /// `text` on one line, at most 200 characters, for an Agents panel row.
    static func oneLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 200 ? String(line.prefix(199)) + "…" : line
    }

    /// Puts each task's state on its panes' headers and its lead's tab, and
    /// tells the Agents panel.
    func refreshTaskViews() {
        guard let host else { return }
        let queueLeadOf = desk.queueLeadOfWorker
        for tab in host.automationTabs {
            var summary: TabTaskSummary?
            for pane in tab.panes {
                var tag: PaneTaskTag?
                var taskCounts = (waiting: 0, open: 0)
                for task in desk.tasks.values {
                    if let index = task.workerIndex(pane: pane.id) {
                        let worker = task.workers[index]
                        let badge = workerTag(worker)
                        tag = PaneTaskTag(title: worker.id, role: worker.role, status: badge.status, tone: badge.tone,
                                          ledBy: queueLeadOf[pane.id].flatMap { isOpenWorker($0.paneID) ? $0 : nil })
                    } else if task.leadPane == pane.id, !task.done {
                        let waiting = task.workers.filter { $0.status == "waiting on lead" || $0.status == "reported" }.count
                        // Its workers with a pane, and those with none (headless).
                        let open = task.workers.filter { $0.paneID.map(isOpenWorker) ?? false }
                        taskCounts = (waiting, open.count)
                        tag = PaneTaskTag(
                            title: task.id,
                            role: task.title.isEmpty ? "lead" : "lead · \(task.title)",
                            status: waiting > 0 ? "\(waiting) waiting on lead" : Self.workersText(open.count),
                            tone: waiting > 0 ? .waiting : .quiet,
                            leads: open.compactMap { worker in
                                worker.paneID.map {
                                    .init(title: worker.role.isEmpty ? worker.id : worker.role,
                                          state: workerTag(worker).status, target: .pane($0))
                                }
                            }
                        )
                        summary = taskSummary(task)
                    }
                }
                // A worker's header stays its own.
                if !(tag.map { TaskBoard.isWorkerID($0.title) } ?? false) {
                    tag = queueLeadTag(pane.id, task: tag, taskCounts: taskCounts) ?? tag
                }
                pane.taskTag = tag
            }
            // A lead whose task is done still heads the workers of it whose
            // panes are open: the newest such task.
            if summary == nil {
                let paneIDs = Set(tab.panes.map(\.id))
                summary = desk.tasks.values
                    .filter { paneIDs.contains($0.leadPane) && $0.workers.contains { $0.paneID.map(isOpenWorker) ?? false } }
                    .max { $0.created < $1.created }
                    .map(taskSummary)
            }
            tab.task = summary
        }
        NotificationCenter.default.post(name: .workerDeskChanged, object: nil)
    }

    private static func workersText(_ count: Int) -> String { count == 1 ? "1 worker" : "\(count) workers" }

    /// The header of a pane that leads queue items, with the `task` it leads
    /// too, if any; nil when it leads none.
    private func queueLeadTag(_ paneID: UUID, task: PaneTaskTag?, taskCounts: (waiting: Int, open: Int)) -> PaneTaskTag? {
        let work = desk.queueLeads.filter { UUID(uuidString: $0.pane) == paneID }
        let items = work.flatMap(\.items)
        guard let first = items.first else { return nil }
        let units = Set(work.flatMap { w in w.items.map { [w.root, $0.unit] } })
        let what = units.count == 1 ? first.unitTitle
            : "\(units.count) \(items.contains(where: \.inStack) ? "stacks" : "items")"
        let waiting = taskCounts.waiting + items.filter(\.asked).count
        let started = items.filter { Queue.started($0.state) }.count
        let toStart = items.filter { !Queue.started($0.state) && $0.state != .draft }.count
        let working = taskCounts.open + started
        let status = waiting > 0 ? "\(waiting) waiting on lead"
            : working > 0 ? Self.workersText(working)
            : toStart > 0 ? "\(toStart) to start"
            : task?.status ?? ""
        let lines = work.flatMap { w in
            w.items.filter { Queue.started($0.state) }.map { item in
                let open = desk.workerPane(of: item).flatMap { pane($0)?.id }
                return PaneTaskTag.Led(title: item.title.isEmpty ? item.id : item.title,
                                       state: item.asked ? "waiting on lead" : item.state.rawValue,
                                       target: open.map { .pane($0) } ?? .queueItem(id: item.id, root: w.root))
            }
        }
        return PaneTaskTag(title: task?.title ?? "", role: task?.role ?? (what.isEmpty ? "lead" : "lead · \(what)"),
                           status: status, tone: waiting > 0 ? .waiting : .quiet, leads: (task?.leads ?? []) + lines)
    }

    // MARK: - Closing a lead

    /// An agent runs in the pane, its turn over or not.
    private func runsAgent(_ pane: PaneModel) -> Bool {
        pane.agentState != .idle && pane.terminalViewController?.isProcessRunning != false
    }

    /// The unfinished queue items `pane` leads, but drafts: they ask nothing.
    private func activeQueueItems(_ pane: PaneModel) -> [QueueLeadWork.Item] {
        desk.queueLeads.filter { UUID(uuidString: $0.pane) == pane.id }.flatMap(\.items).filter { $0.state != .draft }
    }

    func isActiveQueueLead(_ pane: PaneModel) -> Bool {
        runsAgent(pane) && !activeQueueItems(pane).isEmpty
    }

    /// What the leads among `panes` lead, for the prompt before those close
    /// together. A worker that closes with them isn't counted.
    func leads(closing panes: [PaneModel]) -> CloseConfirmation.Leads {
        let closing = Set(panes.map(\.id))
        var out = CloseConfirmation.Leads()
        for pane in panes where runsAgent(pane) {
            let items = activeQueueItems(pane).filter { !(desk.workerPane(of: $0).map(closing.contains) ?? false) }
            for item in items {
                let title = item.title.isEmpty ? item.id : item.title
                if Queue.started(item.state) { out.inProgress.append(title) } else { out.toStart.append(title) }
            }
            if !items.isEmpty { out.queueLeadCount += 1 }
            let workers = desk.tasks.values.filter { $0.leadPane == pane.id && !$0.done }.sorted { $0.created < $1.created }
                .flatMap(\.workers).filter { worker in
                    TaskBoard.atWork(worker) && worker.paneID.map { isOpenWorker($0) && !closing.contains($0) } ?? false
                }
            out.taskWorkers += workers.map(\.label)
            if !workers.isEmpty { out.taskLeadCount += 1 }
        }
        return out
    }

    /// `leads` is cortlandd's: which panes lead what in the queues.
    func setQueueLeads(_ leads: JSONValue?) {
        let new = (leads?.arrayValue ?? []).compactMap(QueueLeadWork.init)
        guard new != desk.queueLeads else { return }
        desk.queueLeads = new
        refreshTaskViews()
    }

    /// A worker's pane is open here, or cortlandd runs it with none.
    private func isOpenWorker(_ paneID: UUID) -> Bool {
        pane(paneID) != nil || headless[paneID]?.ended == false
    }

    /// `task` and its workers for the Agents panel.
    private func taskSummary(_ task: TaskBoard.Task) -> TabTaskSummary {
        TabTaskSummary(id: task.id, title: task.title, leadPane: task.leadPane, done: task.done, workers: task.workers.map { worker in
            let badge = workerTag(worker)
            // Its last word to the lead: the newest entry it wrote that isn't a note.
            let last = task.log.last { $0.from == worker.label && $0.kind != "note" }?.text ?? ""
            return TabTaskSummary.Worker(
                id: worker.id, role: worker.role, status: badge.status, tone: badge.tone, paneID: worker.paneID,
                lastReply: Self.oneLine(last)
            )
        })
    }

    private func taskResult(_ task: TaskBoard.Task) -> IPCResult {
        var result = IPCResult()
        result.task = task.id
        result.title = task.title
        result.file = task.file
        result.done = task.done
        result.lead = task.leadPane.uuidString.lowercased()
        result.workers = task.workers.map { worker in
            var row = IPCTaskWorker(
                id: worker.id, role: worker.role, part: worker.part, status: worker.status,
                paneID: worker.paneID?.uuidString.lowercased() ?? ""
            )
            if !worker.doneWhen.isEmpty { row.doneWhen = worker.doneWhen }
            if !TaskBoard.isQueueTask(task) {
                if !worker.proof.isEmpty {
                    row.proof = .object(Proof.workerResults(worker.proof, request: task.request, part: worker.part,
                                                            soleWorker: task.workers.count == 1))
                }
                if worker.proofAsked { row.proofAsked = true }
            }
            if let paneID = worker.paneID, let pane = pane(paneID) {
                row.agentStatus = pane.agentState.rawValue
                row.running = pane.terminalViewController?.isProcessRunning ?? false
            }
            return row
        }
        return result
    }

    /// Why a worker's pane shouldn't close yet, or nil.
    private func closeBlocker(_ worker: TaskBoard.Worker) -> String? {
        guard let paneID = worker.paneID, let pane = pane(paneID),
              pane.terminalViewController?.isProcessRunning == true else { return nil }
        if pane.agentState == .working { return "still working" }
        if worker.status == "waiting on lead" { return "waiting for an answer to its question" }
        return nil
    }

    /// Closes a worker's pane, and its tab if it's alone there. Returns why
    /// it's still open, or nil. The changes panes following its turns go
    /// too, unless they hold unsent review comments: this is Cortland's own
    /// close (task close, task done), not the person's, and their worktree
    /// may be about to go. Changes panes that follow no one stay.
    @discardableResult
    func closeWorkerPane(_ id: UUID) -> String? {
        func openTab(_ id: UUID) -> TabModel? {
            host?.automationTabs.first { $0.panes.contains { $0.id == id } }
        }
        func close(_ id: UUID) {
            guard let tab = openTab(id), let pane = tab.panes.first(where: { $0.id == id }) else { return }
            if tab.panes.count > 1 {
                host?.automationSplitController(forTab: tab.id)?.closePane(id: id)
            } else {
                host?.automationClosePane(pane)
            }
        }
        guard openTab(id) != nil else { return nil }
        let companions = (host?.automationTabs ?? []).flatMap(\.panes).compactMap { pane -> UUID? in
            guard let changes = pane.uncommittedChangesViewController,
                  changes.followedPaneID == id, !changes.hasUnsentComments else { return nil }
            return pane.id
        }
        close(id)
        if openTab(id) != nil { return "Cortland couldn't close the worker's pane" }
        companions.forEach(close)
        return nil
    }

    func handleTask(
        _ command: TaskCommand, callerPID: pid_t, sandboxedCaller: SandboxedCaller? = nil, completion: @escaping @Sendable (IPCResponse) -> Void
    ) {
        func fail(_ message: String) { completion(IPCResponse(ok: false, error: message)) }
        let invalid = { fail("Invalid arguments for command: \(command.action.rawValue)") }
        let caller = sandboxedCaller?.paneID ?? callerPane(callerPID)
        let text = command.text
        let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let taskID = command.task ?? ""
        let callerTask = caller.flatMap { desk.task(ofWorker: $0) }
        // Other workers can't steer a task's workers; its lead and the person can.
        func mayManage(_ task: TaskBoard.Task) -> Bool {
            caller == task.leadPane || (callerTask == nil && sandboxedCaller == nil)
        }
        if !taskID.isEmpty, !mayKnow(sandboxedCaller, task: taskID) { return fail("No task \(taskID)") }
        func who(_ task: TaskBoard.Task) -> String {
            caller == task.leadPane ? "lead" : "you"
        }

        switch command.action {
        case .new:
            guard !isBlank else { return invalid() }
            guard let caller, let lead = pane(caller) else {
                return fail("task new must run inside a Cortland pane; that pane becomes the task's lead")
            }
            if callerTask != nil { return fail("A worker can't start a task of its own") }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            // A sandboxed pane's task file goes in its workspace, never where
            // it says it is.
            let confined = lead.terminalViewController?.sandbox.map { $0.workspace ?? home }
            let cwd = confined ?? lead.resolvedWorkingDirectory() ?? home
            let directory = TaskBoard.tasksDirectory(
                repositoryRoot: confined ?? GitService().repositoryRoot(from: cwd), directory: cwd)
            let title = String((command.name ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
            var lastError: String?
            for _ in 0..<5 {
                guard let id = TaskBoard.newID(taken: { id in
                    self.desk.tasks[id] != nil
                        || FileManager.default.fileExists(atPath: directory.appendingPathComponent(id + ".md").path)
                }) else { break }
                let file = directory.appendingPathComponent(id + ".md")
                let task = TaskBoard.Task(id: id, title: title, request: text, leadPane: caller, file: file.path, created: Date())
                switch TaskBoard.createNew(at: file, contents: TaskBoard.render(task)) {
                case .success:
                    desk.tasks[id] = task
                    refreshTaskViews()
                    var result = IPCResult()
                    result.task = id
                    result.file = file.path
                    return completion(IPCResponse(result: result))
                case .failure(let error):
                    lastError = error.message
                }
            }
            return fail(lastError ?? "Couldn't choose a task id")

        case .spawn:
            guard var task = desk.tasks[taskID] else { return fail("No task \(taskID)") }
            if task.done { return fail("Task \(task.id) is done") }
            guard caller == task.leadPane else { return fail("Only the task's lead can start its workers") }
            // Without cortlandd every worker needs a pane to run in.
            if command.headless { return fail("A worker with no pane needs cortlandd") }
            guard var argv = command.command else { return invalid() }
            let part = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let doneWhen = (command.doneWhen ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if part.count > 8000 || doneWhen.count > 4000 {
                return fail("Keep the part under 8000 characters and done-when under 4000; put longer detail in the task file with task note")
            }
            let role = String((command.role ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
            var worker = TaskBoard.Worker(
                id: "\(task.id).\(task.nextWorker)", paneID: nil, role: role, part: part, doneWhen: doneWhen,
                command: argv.joined(separator: " "), status: "starting"
            )
            // An agent starts with Cortland's brief as its prompt: who it is,
            // the request verbatim, its part, and how to ask and report.
            let program = URL(fileURLWithPath: argv[0]).lastPathComponent
            if command.brief ?? WorkerDesk.briefedAgents.contains(program) {
                if part.isEmpty {
                    return fail("An agent worker needs its part (--part); Cortland writes its prompt from it")
                }
                argv.append(TaskBoard.brief(task: task, worker: worker))
            }
            if worker.part.isEmpty { worker.part = worker.command }
            var name = command.name
            // The role names the pane only when it passes every naming rule
            // (not just free and well-formed: it mustn't be a live pane's
            // short id either), since a bad name would fail the whole spawn.
            if name == nil, !role.isEmpty, nameError(role, except: nil) == nil,
               case .success(let normalized) = PaneNames.normalized(role), !normalized.isEmpty {
                name = normalized
            }
            task.nextWorker += 1
            task.workers.append(worker)
            desk.tasks[taskID] = task
            saveTask(taskID)
            let workerID = worker.id
            let lead = task.leadPane
            handlePaneSplit(
                paneID: lead, direction: command.direction, cwd: command.cwd, command: argv, focus: false,
                worktree: command.worktree, name: name, report: true, callerPID: callerPID, sandboxedCaller: sandboxedCaller,
                onCreated: { [weak self] pane in
                    guard let self, let index = self.desk.tasks[taskID]?.workerIndex(id: workerID) else { return }
                    self.desk.tasks[taskID]?.workers[index].paneID = pane.id
                    self.desk.tasks[taskID]?.workers[index].status = "working"
                    self.saveTask(taskID)
                },
                completion: { [weak self] response in
                    if !response.ok {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.desk.tasks[taskID]?.workers.removeAll { $0.id == workerID }
                            self.saveTask(taskID)
                        }
                    }
                    completion(response)
                }
            )

        case .ask, .report:
            guard let caller, let (id, index) = desk.task(ofWorker: caller), var task = desk.tasks[id] else {
                return fail("ask and report work only from a task's worker pane")
            }
            guard !isBlank else { return invalid() }
            let asking = command.action == .ask
            let kind = asking ? "question" : "report"
            task.workers[index].status = asking ? "waiting on lead" : "reported"
            desk.tasks[id] = task
            let label = task.workers[index].label
            let accepts = acceptsMessages(pane: task.leadPane)
            logToTask(id, from: label, to: "lead", kind: kind, text: text)
            let waited = workerEvent(
                caller, type: kind, text: text,
                envelope: accepts ? AgentMail.wrap(from: label, text, attributes: [("task", id), ("kind", kind)]) : nil
            )
            var result = IPCResult()
            result.task = id
            result.delivered = accepts || waited
            completion(IPCResponse(result: result))

        case .note:
            let id = desk.tasks[taskID] != nil ? taskID : callerTask?.id
            guard let id, let task = desk.tasks[id] else {
                return fail(taskID.isEmpty ? "Name the task" : "No task \(taskID)")
            }
            guard WorkerDesk.mayNote(task, caller: caller, callerTask: callerTask?.id) else {
                return fail("Only the task's lead, its workers, or you can add notes to it")
            }
            guard !isBlank else { return invalid() }
            let from = callerTask.flatMap { desk.tasks[$0.id]?.workers[$0.index].label } ?? who(task)
            logToTask(id, from: from, to: "", kind: "note", text: text)
            var result = IPCResult()
            result.task = id
            completion(IPCResponse(result: result))

        case .status:
            var id = desk.tasks[taskID] != nil ? taskID : callerTask?.id
            if id == nil, taskID.isEmpty, let caller {
                // The lead's only open task.
                let leading = desk.tasks.values.filter { $0.leadPane == caller && !$0.done }
                if leading.count > 1 { return fail("This pane leads several tasks; name one") }
                id = leading.first?.id
            }
            guard let id, let task = desk.tasks[id] else {
                return fail(taskID.isEmpty ? "Name the task" : "No task \(taskID)")
            }
            completion(IPCResponse(result: taskResult(task)))

        case .accept, .close:
            guard let ref = command.paneID, case .success(let workerPane) = resolvePane(ref),
                  let (id, index) = desk.task(ofWorker: workerPane), var task = desk.tasks[id], mayKnow(sandboxedCaller, task: id) else {
                return fail("That pane isn't a task's worker")
            }
            guard mayManage(task) else { return fail("Only the task's lead, or you, can do that") }
            guard mayDrive(sandboxedCaller, workerPane) else { return fail(SandboxCaller.paneRefusal) }
            if command.action == .accept {
                task.workers[index].status = "accepted"
                desk.tasks[id] = task
                logToTask(id, from: who(task), to: task.workers[index].label, kind: "accepted",
                          text: text.isEmpty ? "Accepted." : text)
                return completion(IPCResponse(result: taskResult(desk.tasks[id] ?? task)))
            }
            if !command.force, let why = closeBlocker(task.workers[index]) {
                return fail("\(task.workers[index].id) is \(why); pass --force to close it anyway")
            }
            if let error = closeWorkerPane(workerPane) { return fail(error) }
            completion(IPCResponse())

        case .done:
            guard var task = desk.tasks[taskID] else { return fail("No task \(taskID)") }
            guard mayManage(task) else { return fail("Only the task's lead, or you, can finish it") }
            if !command.force {
                let blockers = task.workers.compactMap { worker in closeBlocker(worker).map { "\(worker.id) is \($0)" } }
                if !blockers.isEmpty {
                    return fail("Not done: \(blockers.joined(separator: "; ")). Pass --force to finish anyway.")
                }
            }
            // A sandboxed lead ends its task, but not a pane outside its sandbox.
            let panes = task.workers.compactMap(\.paneID)
            let closing = panes.filter { mayDrive(sandboxedCaller, $0) }
            task.summary = text.trimmingCharacters(in: .whitespacesAndNewlines)
            task.done = true
            desk.tasks[taskID] = task
            logToTask(taskID, from: who(task), to: "", kind: "done", text: closing.count == panes.count
                ? "Task finished; its workers' panes are closed."
                : "Task finished; workers' panes outside its lead's sandbox stay open.")
            for paneID in closing { closeWorkerPane(paneID) }
            var result = IPCResult()
            result.task = taskID
            result.file = task.file
            completion(IPCResponse(result: result))
        }
    }
}
