import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Darwin
import Foundation

// MARK: - Step 2b types

struct EvictedTask {
    let id: String
    let file: String
    let leadPane: String
    let workerIds: [String]
    let workerPanes: [String]
}

/// An open task found on disk whose lead's pane has not come back since cortlandd started.
struct WaitingTask {
    let id: String
    let file: String
    let leadPane: UUID
    let projectRoot: String

    init(_ task: TaskBoard.Task, projectRoot: String) {
        id = task.id
        file = task.file
        leadPane = task.leadPane
        self.projectRoot = projectRoot
    }
}

/// A restored task's worker whose pane has not come back. Its `paneID` is nil until then.
struct WaitingWorker {
    let taskId: String
    let workerId: String
    let pane: UUID
    let projectRoot: String
}

struct PendingMailEnter {
    let sessionId: String
    let paneId: String
    let sendEnterAt: Int
    /// Its queue item, when it's one's mail (else empty).
    var tag = MailTag()
    /// When it was typed in (ms): the person's keys after that mean it
    /// isn't Cortland's alone to send.
    var pastedAt = 0
    /// The agent was at work when it was typed: it takes it as its next
    /// message, so it counts as sent once Enter is pressed.
    var busy = false
    /// Enter was pressed at this time (0: not yet); then it waits for the
    /// agent to start its turn on it.
    var enteredAt = 0
    /// Nothing is typed: it's Enter again on what the pane's mailLeftover says
    /// is there.
    var resend = false
    /// What the box may hold of it, by the keys that reached the pane since.
    var left = MailLeftover()
}

/// Mail Cortland typed into an input box and couldn't confirm was sent.
struct MailLeftover {
    /// Unknown until something sends or clears the box (Enter, Ctrl+U, Ctrl+C).
    var box: TypedInput = {
        var box = TypedInput()
        box.markUnknown()
        return box
    }()
    /// Something else reached the box since: it may not be Cortland's text
    /// alone any more, so Cortland never presses Enter on it.
    var touched = false
    /// What reached the box since Cortland's last Enter: all it holds, once
    /// that Enter is known to have sent the mail.
    var after = TypedInput()
    /// Cortland pressed Enter on it again, and no turn started.
    var resent = false
    /// The agent started a turn since: it may have taken it after all.
    var startedSince = false
}

/// Agent mail for a queue item (docs/queue.md, "Unsent messages"): which
/// item and which of its messages, so the Queue can say what became of it.
struct MailTag: Equatable {
    var root = ""
    var item = ""
    /// question, verdict, answer, feedback, proposal, draft.
    var kind = ""
    /// A question's or verdict's lead_asked: a newer ask makes it stale.
    var stamp = ""

    /// It asks the item's lead to settle something.
    var asksLead: Bool { kind == "question" || kind == "verdict" }

    var isQueue: Bool { !root.isEmpty && !item.isEmpty }
}

/// One message waiting in a pane's outbox.
struct OutMail {
    var envelope: String
    var tag = MailTag()
    /// Since when it has waited on the person (ms); 0 when it doesn't.
    var heldSinceMs = 0
    var held = ""
    /// The Queue has heard that it waits on the person.
    var heldReported = false
}

struct ChildWaiter {
    let clientFd: Int32
    let leadPane: String
    let deadlineAt: Int
}

// MARK: - DaemonServer Step 2b extension

extension DaemonServer {
    private static let maxEvictedTasks = 64
    private static let maxWaitingTasksPerFolder = 64
    private static let maxWaitingTasks = 1024
    private static let maxWaitingWorkersPerTask = 64
    private static let maxWaitingWorkers = 1024
    private static let dirtyTaskDebounceMs = 250
    private static let mailCooldownSentMs = 800
    private static let mailCooldownTypingMs = 500
    private static let maxTaskFrameBytes = 8 * 1024 * 1024
    private static let maxChildEventsPerLead = 100
    /// In a kept event: its envelope, while that waits to be typed. Never sent.
    private static let eventEnvelopeKey = "envelope"
    private static let maxMailOutboxPerPane = 64
    private static let maxMailOutboxBytesPerPane = 256 * 1024

    // MARK: - Timers

    func handleTaskTimers() {
        let t = now()

        // 1. Batched dirty task file writes.
        if let flushAt = dirtyTaskFlushAt, t >= flushAt {
            flushDirtyTasks()
        }

        // 2. Pending mail Enters (150 ms after body), then the agent taking it.
        checkMailInFlight(t)

        // 2b. Queue mail waiting on the person: past mailHumanMs, the Queue hears.
        for (paneId, box) in mailOutbox {
            guard let first = box.first, first.tag.isQueue, first.heldSinceMs > 0, !first.heldReported,
                  t - first.heldSinceMs >= mailHumanMs, mailCooldownUntil[paneId] == nil else { continue }
            flushOutbox(paneId)
        }

        // 3. Mail outbox cooldowns / typing retries.
        let expiredCooldowns = mailCooldownUntil.filter { t >= $0.value }.map(\.key)
        for paneId in expiredCooldowns {
            mailCooldownUntil.removeValue(forKey: paneId)
            flushOutbox(paneId)
        }

        // 4. wait_children deadlines and client hangup checks.
        for idx in childWaiters.indices.reversed() {
            let waiter = childWaiters[idx]
            guard let client = controlClients[waiter.clientFd], !client.closed else {
                childWaiters.remove(at: idx)
                continue
            }
            if isPeerHungUp(client.fd) {
                childWaiters.remove(at: idx)
                closeControlNow(client)
                continue
            }
            if t >= waiter.deadlineAt {
                childWaiters.remove(at: idx)
                replyControl(client, ipcOk(["matched": .bool(false), "events": .array([])]))
            }
        }
    }

    func nextTaskTimeout() -> Int? {
        let t = now()
        var waits: [Int] = []
        if let flushAt = dirtyTaskFlushAt {
            waits.append(flushAt - t)
        }
        for entry in pendingMailEnters {
            // Past due and not entered: it waits for a turn to end.
            waits.append(entry.enteredAt > 0 ? min(entry.enteredAt + mailConfirmMs - t, 200)
                : entry.sendEnterAt > t ? entry.sendEnterAt - t : 200)
        }
        for box in mailOutbox.values {
            guard let first = box.first, first.tag.isQueue, first.heldSinceMs > 0, !first.heldReported else { continue }
            waits.append(first.heldSinceMs + mailHumanMs - t)
        }
        for until in mailCooldownUntil.values {
            waits.append(until - t)
        }
        for waiter in childWaiters {
            waits.append(min(waiter.deadlineAt - t, 200))
        }
        return waits.min().map { max($0, 0) }
    }

    // MARK: - Task lookup & persistence

    func taskOfWorker(paneId: String) -> (id: String, index: Int)? {
        guard let uuid = UUID(uuidString: paneId) else { return nil }
        for (id, task) in tasks {
            if let index = task.workerIndex(pane: uuid) {
                return (id, index)
            }
        }
        return nil
    }

    func findWorkerById(_ workerId: String) -> (id: String, index: Int)? {
        let lower = workerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        for (id, task) in tasks {
            if let index = task.workerIndex(id: lower) {
                return (id, index)
            }
        }
        return nil
    }

    func shortIdOf(paneId: String) -> String {
        var all = orderedSessions().filter { $0.exit == nil }.map(\.paneId)
        if !all.contains(paneId) { all.append(paneId) }
        return PaneNames.shortID(paneId, allIDs: all)
    }

    func senderLabel(paneId: String) -> String {
        if let ref = taskOfWorker(paneId: paneId), let worker = tasks[ref.id]?.workers[ref.index] {
            return worker.label
        }
        let s = findSession(paneId: paneId)
        return AgentMail.label(name: s?.name, shortID: shortIdOf(paneId: paneId))
    }

    func writeTaskFile(_ task: TaskBoard.Task) {
        dirtyTasks.remove(task.id)
        if dirtyTasks.isEmpty { dirtyTaskFlushAt = nil }
        guard !task.file.isEmpty else { return }
        // Keep the panes of workers that have not come back, in case cortlandd restarts again.
        var saved = task
        for waiting in waitingWorkers where waiting.taskId == task.id {
            guard let index = saved.workerIndex(id: waiting.workerId),
                  saved.workers[index].paneID == nil, Self.mayReturn(saved.workers[index]) else { continue }
            saved.workers[index].paneID = waiting.pane
        }
        if case .failure(let err) = TaskBoard.save(TaskBoard.render(saved), to: URL(fileURLWithPath: task.file)) {
            DaemonLog.write("saveTask(\(task.id)) failed: \(err.message)")
        }
    }

    func saveTask(_ task: TaskBoard.Task) {
        writeTaskFile(task)
        pushTaskChange(changed: task)
        if task.done { evictTaskIfFinished(task.id) }
    }

    func markTaskDirty(_ task: TaskBoard.Task) {
        dirtyTasks.insert(task.id)
        if dirtyTaskFlushAt == nil {
            dirtyTaskFlushAt = now() + Self.dirtyTaskDebounceMs
        }
        pushTaskChange(changed: task)
    }

    func flushDirtyTasks() {
        dirtyTaskFlushAt = nil
        let batch = dirtyTasks
        dirtyTasks.removeAll()
        for id in batch {
            if let task = tasks[id] {
                writeTaskFile(task)
            }
        }
    }

    func logToTask(_ taskId: String, from: String, to: String, kind: String, text: String) {
        guard var task = tasks[taskId] else { return }
        task.log.append(TaskBoard.Entry(at: Date(), from: from, to: to, kind: kind, text: AgentMail.clean(text)))
        tasks[taskId] = task
        if task.done {
            saveTask(task)
        } else {
            markTaskDirty(task)
        }
    }

    func evictTaskIfFinished(_ taskId: String) {
        guard let task = tasks[taskId], task.done else { return }
        for w in task.workers {
            if let pid = w.paneID?.uuidString.lowercased(),
               let s = findSession(paneId: pid), s.exit == nil {
                return
            }
        }
        if dirtyTasks.contains(taskId) {
            writeTaskFile(task)
        }
        let rec = EvictedTask(
            id: task.id,
            file: task.file,
            leadPane: task.leadPane.uuidString.lowercased(),
            workerIds: task.workers.map(\.id),
            workerPanes: task.workers.compactMap { $0.paneID?.uuidString.lowercased() }
        )
        evictedTasks.removeAll { $0.id == rec.id }
        evictedTasks.append(rec)
        if evictedTasks.count > Self.maxEvictedTasks {
            evictedTasks.removeFirst(evictedTasks.count - Self.maxEvictedTasks)
        }
        tasks.removeValue(forKey: taskId)
        waitingTasks.removeAll { $0.id == taskId }
        waitingWorkers.removeAll { $0.taskId == taskId }
        pushTaskChange(changed: nil, removedId: taskId)
    }

    func evictedTask(matching key: String) -> EvictedTask? {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        return evictedTasks.reversed().first {
            $0.id == lower || $0.workerIds.contains(where: { $0.lowercased() == lower }) || $0.workerPanes.contains(lower)
        }
    }

    private func replyEvictedTask(client: ControlClient, action: String, record: EvictedTask) {
        if action != "task_status" {
            replyControl(client, ipcFail("Task \(record.id) is already done (\(record.file))"))
            return
        }
        var result: [String: JSONValue] = [
            "task": .string(record.id),
            "file": .string(record.file),
            "done": .bool(true),
            "lead": .string(record.leadPane),
        ]
        var st = stat()
        if lstat(record.file, &st) == 0,
           (st.st_mode & S_IFMT) == S_IFREG,
           st.st_size < 4 * 1024 * 1024,
           let text = try? String(contentsOfFile: record.file, encoding: .utf8),
           var parsed = TaskBoard.parse(text),
           parsed.id == record.id {
            parsed.file = record.file
            parsed.done = true
            result = taskStatusJSON(parsed)
        }
        replyControl(client, ipcOk(result))
    }

    // MARK: - Bounded task serialization for window sync

    private func taskToJSONValue(_ task: TaskBoard.Task) -> JSONValue? {
        guard let data = TaskBoard.encodeJSON(task),
              let val = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return val
    }

    /// Trims a task's log, request, and summary for the window mirror so
    /// `pushTaskChange` is O(workers) (never quadratic) and never pushes a frame
    /// past `maxFrameSize` (16 MiB). The daemon and disk file keep the full task.
    private func compactTaskForWindow(_ task: TaskBoard.Task, minimal: Bool = false) -> TaskBoard.Task {
        var keptLog: [TaskBoard.Entry] = []
        if !minimal {
            for worker in task.workers {
                if let last = task.log.last(where: { $0.from == worker.label && $0.kind != "note" }) {
                    let shortText = last.text.count > 512 ? String(last.text.prefix(512)) : last.text
                    keptLog.append(TaskBoard.Entry(at: last.at, from: last.from, to: last.to, kind: last.kind, text: shortText))
                }
            }
        }
        let boundedRequest = minimal ? "" : (task.request.count > 4096 ? String(task.request.prefix(4096)) : task.request)
        let boundedSummary = minimal ? "" : (task.summary.count > 1024 ? String(task.summary.prefix(1024)) : task.summary)
        return TaskBoard.Task(
            id: task.id,
            title: task.title,
            request: boundedRequest,
            leadPane: task.leadPane,
            file: task.file,
            created: task.created,
            workers: task.workers,
            log: keptLog,
            summary: boundedSummary,
            done: task.done,
            nextWorker: task.nextWorker
        )
    }

    private func parentOfJSON() -> [String: JSONValue] {
        var obj: [String: JSONValue] = [:]
        for (k, v) in parentOf { obj[k] = .string(v) }
        return obj
    }

    func boundedTasksSnapshotJSON() -> [String: JSONValue] {
        let sortedTasks = tasks.values.sorted { $0.created < $1.created }
        let compactArr = sortedTasks.compactMap { taskToJSONValue(compactTaskForWindow($0)) }
        let snap: [String: JSONValue] = [
            "tasks": .array(compactArr),
            "parentOf": .object(parentOfJSON()),
        ]
        if let encoded = encodeCompactJSON(snap), encoded.count <= Self.maxTaskFrameBytes {
            return snap
        }
        let minimalArr = sortedTasks.compactMap { taskToJSONValue(compactTaskForWindow($0, minimal: true)) }
        var bounded: [JSONValue] = []
        var usedBytes = 1024
        for item in minimalArr {
            let itemBytes = (try? JSONEncoder().encode(item).count) ?? 0
            if usedBytes + itemBytes > Self.maxTaskFrameBytes { break }
            bounded.append(item)
            usedBytes += itemBytes
        }
        return [
            "tasks": .array(bounded),
            "parentOf": .object(parentOfJSON()),
        ]
    }

    func pushTasksState() {
        agentWorkSoon()
        guard windowClient != nil else { return }
        var ev = boundedTasksSnapshotJSON()
        ev["kind"] = .string("tasks")
        pushStateEvent(ev)
    }

    func pushTaskChange(changed: TaskBoard.Task?, removedId: String? = nil) {
        agentWorkSoon()  // whose worker a pane is
        guard windowClient != nil else { return }
        var ev: [String: JSONValue] = [
            "kind": .string("tasks"),
            "parentOf": .object(parentOfJSON()),
        ]
        if let changed {
            if let compact = taskToJSONValue(compactTaskForWindow(changed)) {
                ev["task"] = compact
                if let encoded = encodeCompactJSON(ev), encoded.count > Self.maxTaskFrameBytes,
                   let minimal = taskToJSONValue(compactTaskForWindow(changed, minimal: true)) {
                    ev["task"] = minimal
                }
            }
        }
        if let removedId, !removedId.isEmpty {
            ev["removed"] = .array([.string(removedId)])
        }
        pushStateEvent(ev)
    }

    func adoptInitialTasks(_ initialTasks: [JSONValue]?, parentOf initialParentOf: [String: String]?) {
        if tasks.isEmpty, let initialTasks {
            for val in initialTasks {
                guard let data = try? JSONEncoder().encode(val),
                      let task = TaskBoard.decodeJSON(data),
                      TaskBoard.isTaskID(task.id) else { continue }
                // Prefer the full task from disk if present so a compact window
                // mirror never overwrites the full request/log/summary.
                if let full = TaskBoard.loadFullTask(fromFile: task.file, expectedID: task.id) {
                    tasks[full.id] = full
                } else {
                    tasks[task.id] = task
                }
                abandonProofRuns(task.id)
            }
        }
        if parentOf.isEmpty, let initialParentOf {
            for (k, v) in initialParentOf where !k.isEmpty && !v.isEmpty {
                parentOf[k.lowercased()] = v.lowercased()
            }
        }
    }

    // MARK: - Task reload from disk (untrusted files)

    func reloadOpenTasksFromSessions() {
        var candidateDirs: [String: String] = [:] // canonical tasksDir -> canonical projectRoot
        let fm = FileManager.default
        for s in sessions.values where s.exit == nil {
            let cwd = s.currentCwd
            guard !cwd.isEmpty else { continue }
            if !s.repoRoot.isEmpty {
                let root = ApprovalPolicy.canonical(s.repoRoot)
                let tdir = TaskBoard.tasksDirectory(repositoryRoot: root, directory: cwd).path
                if fm.fileExists(atPath: tdir) {
                    candidateDirs[ApprovalPolicy.canonical(tdir)] = root
                }
            }
            var walk = ApprovalPolicy.canonical(cwd)
            for _ in 0..<16 {
                let tdir = (walk as NSString).appendingPathComponent(".cortland/tasks")
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: tdir, isDirectory: &isDir), isDir.boolValue {
                    candidateDirs[ApprovalPolicy.canonical(tdir)] = walk
                }
                let dotGit = (walk as NSString).appendingPathComponent(".git")
                if fm.fileExists(atPath: dotGit) { break }
                let parent = (walk as NSString).deletingLastPathComponent
                if parent == walk || parent.isEmpty { break }
                walk = parent
            }
        }

        var changed = false

        // Tasks whose lead's pane had not come back yet. Once it has, read the file
        // again: the task may have finished or changed since the scan.
        waitingTasks = waitingTasks.compactMap { waiting in
            guard tasks[waiting.id] == nil else { return nil }
            guard isAlive(pane: waiting.leadPane, inRepo: waiting.projectRoot) else { return waiting }
            guard let task = TaskBoard.loadFullTask(fromFile: waiting.file, expectedID: waiting.id),
                  !task.done else { return nil }
            if restoreTask(task, projectRoot: waiting.projectRoot) {
                changed = true
                return nil
            }
            return WaitingTask(task, projectRoot: waiting.projectRoot)
        }

        for (dirPath, projectRoot) in candidateDirs {
            // Reload each tasks folder only once when first seen.
            guard reloadedTaskDirs.insert(dirPath).inserted else { continue }
            var waiting: [TaskBoard.Task] = []
            for task in TaskBoard.loadOpenTasks(in: URL(fileURLWithPath: dirPath, isDirectory: true)) {
                // The queue's own tasks have no lead pane: the runner reads them back as it needs them.
                guard TaskBoard.isTaskID(task.id), tasks[task.id] == nil, task.queueRoot.isEmpty else { continue }
                if restoreTask(task, projectRoot: projectRoot) {
                    changed = true
                } else {
                    waiting.append(task)
                }
            }
            // The newest, so old unfinished tasks or a hostile folder can't crowd out the rest.
            let newest = waiting.sorted { $0.created < $1.created }.suffix(Self.maxWaitingTasksPerFolder)
            waitingTasks += newest.map { WaitingTask($0, projectRoot: projectRoot) }
            waitingTasks = waitingTasks.suffix(Self.maxWaitingTasks)
        }

        if linkReturnedWorkers() { changed = true }
        if changed { pushTasksState() }
    }

    /// Untrusted task files may only claim panes that are alive in their repository:
    /// the task loads only if its lead is, and each worker is linked once its pane is.
    private func restoreTask(_ task: TaskBoard.Task, projectRoot: String) -> Bool {
        guard isAlive(pane: task.leadPane, inRepo: projectRoot) else { return false }
        var restored = task
        var waiting: [WaitingWorker] = []
        for (index, worker) in task.workers.enumerated() {
            restored.workers[index].paneID = nil
            guard let pane = worker.paneID, Self.mayReturn(worker) else { continue }
            waiting.append(WaitingWorker(taskId: task.id, workerId: worker.id, pane: pane, projectRoot: projectRoot))
        }
        tasks[task.id] = restored
        abandonProofRuns(task.id)
        waitingWorkers.removeAll { $0.taskId == task.id }
        waitingWorkers += waiting.suffix(Self.maxWaitingWorkersPerTask)
        waitingWorkers = waitingWorkers.suffix(Self.maxWaitingWorkers)
        return true
    }

    /// Links each restored task's workers whose panes have come back.
    private func linkReturnedWorkers() -> Bool {
        var linked = false
        waitingWorkers = waitingWorkers.filter { waiting in
            guard let task = tasks[waiting.taskId], !task.done,
                  let index = task.workerIndex(id: waiting.workerId),
                  task.workers[index].paneID == nil,
                  Self.mayReturn(task.workers[index]) else { return false }
            let paneId = waiting.pane.uuidString.lowercased()
            let leadId = task.leadPane.uuidString.lowercased()
            guard isAlive(pane: waiting.pane, inRepo: waiting.projectRoot),
                  let lead = findSession(paneId: leadId), lead.exit == nil,
                  // A sandboxed pane may have written the file: leading an
                  // unsandboxed worker would let it message and close that one.
                  lead.sandbox == nil || findSession(paneId: paneId)?.sandbox != nil,
                  taskOfWorker(paneId: paneId) == nil,
                  (parentOf[paneId] ?? leadId) == leadId else { return true }
            tasks[task.id]?.workers[index].paneID = waiting.pane
            parentOf[paneId] = leadId
            linked = true
            return false
        }
        return linked
    }

    private static func mayReturn(_ worker: TaskBoard.Worker) -> Bool {
        !worker.status.hasPrefix("accepted") && !worker.status.hasSuffix("closed")
    }

    /// Closes workers whose panes had not come back, so they can't any more.
    private func closeWaitingWorkers(where matches: (WaitingWorker) -> Bool) {
        let closing = waitingWorkers.filter(matches)
        waitingWorkers.removeAll(where: matches)
        for waiting in closing {
            guard var task = tasks[waiting.taskId], let index = task.workerIndex(id: waiting.workerId),
                  task.workers[index].paneID == nil, Self.mayReturn(task.workers[index]) else { continue }
            task.workers[index].status = "closed"
            tasks[task.id] = task
            saveTask(task)
        }
    }

    private func isAlive(pane: UUID, inRepo projectRoot: String) -> Bool {
        findSession(paneId: pane.uuidString.lowercased()).map { sessionBelongsToRepo($0, projectRoot: projectRoot) } ?? false
    }

    private func sessionBelongsToRepo(_ session: Session, projectRoot: String) -> Bool {
        guard session.exit == nil else { return false }
        let cwd = ApprovalPolicy.canonical(session.currentCwd)
        if cwd == projectRoot || cwd.hasPrefix(projectRoot + "/") { return true }
        if !session.repoRoot.isEmpty {
            let sr = ApprovalPolicy.canonical(session.repoRoot)
            if sr == projectRoot || sr.hasPrefix(projectRoot + "/") { return true }
        }
        return linkedWorktreePointsToRepo(cwd: cwd, primaryRepo: projectRoot)
    }

    private func linkedWorktreePointsToRepo(cwd: String, primaryRepo: String) -> Bool {
        var current = cwd
        let fm = FileManager.default
        let expectedPrefix = primaryRepo + "/.git/worktrees/"
        for _ in 0..<16 {
            let dotGit = (current as NSString).appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                if isDir.boolValue { return false }
                guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
                      text.hasPrefix("gitdir:") else { return false }
                let rawTarget = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedTarget: String
                if rawTarget.hasPrefix("/") {
                    resolvedTarget = ApprovalPolicy.canonical(rawTarget)
                } else {
                    resolvedTarget = ApprovalPolicy.canonical((current as NSString).appendingPathComponent(rawTarget))
                }
                return resolvedTarget.hasPrefix(expectedPrefix)
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { break }
            current = parent
        }
        return false
    }

    // MARK: - Agent mail outbox & human typing safety

    func clearDraft(for session: Session) {
        session.typedInput.clear()
        session.windowHasUnsentInput = nil
        session.recentInputHoldUntil = 0
        if session.mailLeftover != nil { mailLeftoverGone(session) }
        if session.mailHeldNoticeShown {
            session.mailHeldNoticeShown = false
            pushStateEvent([
                "kind": .string("mail_held"),
                "paneId": .string(session.paneId),
                "held": .bool(false),
            ])
        }
    }

    func daemonHomeDirectory() -> String {
        if let envHome = ProcessInfo.processInfo.environment["HOME"], !envHome.isEmpty {
            return envHome
        }
        return NSHomeDirectory()
    }

    /// Rewrites `modeFilePath` to `effectiveMode` using fail-closed persistence.
    /// If writing fails (for example, an unwritable stale file left by a crashed
    /// app), fails closed to `.ask` with an empty mode file path so shims fall
    /// back to `CORTLAND_APPROVAL_MODE=ask`.
    func syncWindowlessApprovalModeFile(
        effectiveMode: ApprovalMode,
        modeFilePath: String
    ) -> (mode: ApprovalMode, modeFilePath: String) {
        guard !modeFilePath.isEmpty else { return (effectiveMode, "") }
        do {
            try PaneLaunch.persistApprovalModes(effectiveMode, sandboxAutoApprove: sandboxConfig.autoApprove,
                                                to: URL(fileURLWithPath: modeFilePath))
            return (effectiveMode, modeFilePath)
        } catch {
            DaemonLog.write("failed to persist approval mode to \(modeFilePath): \(error); failing closed to ask")
            return (.ask, "")
        }
    }

    func handleHumanInput(_ bytes: Data, for session: Session) {
        let slice = ArraySlice(bytes)
        if TypedInput.isTerminalGeneratedReport(slice) { return }
        session.typedInput.handle(slice)
        session.lastUserInputAt = now()
        if session.mailHeldNoticeShown && !session.hasUnsentInput {
            session.mailHeldNoticeShown = false
            pushStateEvent([
                "kind": .string("mail_held"),
                "paneId": .string(session.paneId),
                "held": .bool(false),
            ])
            if mailOutbox[session.paneId] != nil && mailCooldownUntil[session.paneId] == nil {
                flushOutbox(session.paneId)
            }
        }
    }

    /// Bytes that aren't Cortland's own mail are about to reach a pane, from
    /// the person's keys or another agent: what they do to mail in its box.
    func boxReceived(_ bytes: Data, for session: Session) {
        let slice = ArraySlice(bytes)
        if TypedInput.isTerminalGeneratedReport(slice) { return }
        if TypedInput.mayAddText(slice) { session.boxChanges += 1 }
        // Esc, and Ctrl+C while the agent works, may only interrupt it: they
        // don't show the box is empty. Agents get both as Kitty keys too.
        let key = String(decoding: bytes, as: UTF8.self)
        let isEsc = key == "\u{1B}" || key == "\u{1B}[27u" || key.hasPrefix("\u{1B}[27;")
        let isCtrlC = key == "\u{03}" || key.hasPrefix("\u{1B}[99;5")
        let interrupts = isEsc || (isCtrlC && session.agentState == .working)
        guard session.mailLeftover != nil || pendingMailEnters.contains(where: { $0.sessionId == session.id }) else { return }
        // Nor do keys that may answer a prompt, Enter included.
        let atPrompt = session.agentState == .ready || session.promptInTurn || gatedPromptMayBeOpen(session)
        func note(_ left: inout MailLeftover) {
            left.touched = true
            if atPrompt {
                left.after.markUnknown()
            } else if !interrupts {
                left.box.handle(slice)
                left.after.handle(slice)
            }
        }
        for i in pendingMailEnters.indices where pendingMailEnters[i].sessionId == session.id {
            note(&pendingMailEnters[i].left)
        }
        guard var left = session.mailLeftover else { return }
        note(&left)
        session.mailLeftover = left
        if left.box.isEmpty { mailLeftoverGone(session) }
    }

    /// The pane's box holds no mail Cortland left there any more (sent,
    /// cleared, or its agent ended), so no item says it may.
    func mailLeftoverGone(_ session: Session) {
        session.mailLeftover = nil
        for root in Array(queueRunners.keys) {
            let qdir = Queue.queueDir(root)
            var changed = false
            for var it in Queue.loadItems(qdir)
            where it.unsentPane == session.paneId && Queue.unsentStage(it.unsentNote) == "unconfirmed" {
                Queue.clearUnsent(&it)
                _ = Queue.saveItem(qdir, it)
                changed = true
            }
            if changed { queueChanged(root) }
        }
    }

    func canQueueMail(to paneId: String, envelope: String) -> Bool {
        let existing = mailOutbox[paneId] ?? []
        if existing.count >= Self.maxMailOutboxPerPane { return false }
        let existingBytes = existing.reduce(0) { $0 + $1.envelope.utf8.count }
        return existingBytes + envelope.utf8.count <= Self.maxMailOutboxBytesPerPane
    }

    /// Mail is typed into the receiving agent's input box, which is the
    /// person's too. So it is never typed while anything else may be there
    /// (the person's unsent text, or earlier mail nobody sent), while someone
    /// types, or into anything but an agent. Enter follows only if nobody
    /// typed since; mail for a queue item (`tag`) counts as sent once the
    /// agent starts its turn on it, and what Cortland can't confirm is left
    /// where it is, the item saying so (unsent) for the person to look at.
    /// A question or verdict for a lead also waits for the lead's turn to end, however
    /// long that is ([queue] lead_timeout is the limit).
    func deliverMail(to paneId: String, envelope: String, tag: MailTag = MailTag()) {
        mailOutbox[paneId, default: []].append(OutMail(envelope: envelope, tag: tag))
        flushOutbox(paneId)
    }

    /// A queue worker's pane: its item, for mail to it (empty: not one).
    func workerMailTag(_ paneId: String, kind: String) -> MailTag {
        let root = queueRootOf(parentOf[paneId])
        guard !root.isEmpty, let ref = taskOfWorker(paneId: paneId), let t = tasks[ref.id] else { return MailTag() }
        let role = t.workers[ref.index].role
        guard Queue.isItemId(role) else { return MailTag() }
        return MailTag(root: root, item: role, kind: kind)
    }

    /// Whether a question or verdict is still the lead's to take: one it no longer has
    /// (answered, yours, asked again, or the lead moved) is never typed.
    func mailStillWanted(_ paneId: String, _ tag: MailTag) -> Bool {
        guard tag.asksLead, !tag.root.isEmpty else { return true }
        guard case .success(let it) = Queue.loadItem(Queue.queueDir(tag.root), tag.item) else { return false }
        return leadHas(paneId, tag, it)
    }

    /// The lead in `paneId` has what `tag`'s message asks it, and hasn't settled it.
    private func leadHas(_ paneId: String, _ tag: MailTag, _ it: QueueItem) -> Bool {
        (tag.kind == "question" ? it.state == .blocked : Queue.leadHasVerdict(it))
            && it.leadAsked == tag.stamp && Queue.leadOf(it) == paneId
    }

    func flushOutbox(_ paneId: String) {
        guard mailCooldownUntil[paneId] == nil else { return }
        // One message at a time: the next waits until this one is sent or left.
        if pendingMailEnters.contains(where: { $0.paneId == paneId }) { return }
        guard let session = findSession(paneId: paneId), session.exit == nil, session.master >= 0 else {
            mailOutbox.removeValue(forKey: paneId)
            return
        }
        guard var queue = mailOutbox[paneId], !queue.isEmpty else {
            mailOutbox.removeValue(forKey: paneId)
            if session.mailHeldNoticeShown {
                session.mailHeldNoticeShown = false
                pushStateEvent([
                    "kind": .string("mail_held"),
                    "paneId": .string(paneId),
                    "held": .bool(false),
                ])
            }
            return
        }
        // A question the lead no longer has goes without a word.
        if !mailStillWanted(paneId, queue[0].tag) {
            queue.removeFirst()
            mailOutbox[paneId] = queue.isEmpty ? nil : queue
            flushOutbox(paneId)
            return
        }
        // Deliver only to a pane running an agent; otherwise keep queued until one runs there.
        guard session.runsAgent else { return }

        let t = now()
        let typing = session.isBeingTypedIn(nowMs: t)
        if queue[0].tag.isQueue, queue[0].tag.asksLead {
            if session.agentState != .done {
                // The lead is at work: that's no wait on the person. Other mail
                // still goes to an agent at work, so it needn't wait behind.
                queue[0].heldSinceMs = 0
                queue[0].held = ""
                mailOutbox[paneId] = queue
                guard let other = queue.firstIndex(where: { !$0.tag.asksLead }) else { return }
                if typing {
                    mailCooldownUntil[paneId] = t + Self.mailCooldownTypingMs
                    return
                }
                queue.insert(queue.remove(at: other), at: 0)
            } else if let left = session.mailLeftover, canResend(left, in: session, nowMs: t) {
                // Only Cortland's own mail may be in the box: Enter sends it (or
                // does nothing in an empty box), and the question goes after it.
                session.mailLeftover?.startedSince = false
                pendingMailEnters.append(PendingMailEnter(sessionId: session.id, paneId: paneId,
                                                          sendEnterAt: t + mailEnterDelayMs, pastedAt: t,
                                                          resend: true, left: left))
                return
            }
        }

        if session.hasUnsentInput {
            if !session.mailHeldNoticeShown {
                session.mailHeldNoticeShown = true
                pushStateEvent([
                    "kind": .string("mail_held"),
                    "paneId": .string(paneId),
                    "held": .bool(true),
                ])
            }
        } else if session.mailHeldNoticeShown {
            session.mailHeldNoticeShown = false
            pushStateEvent([
                "kind": .string("mail_held"),
                "paneId": .string(paneId),
                "held": .bool(false),
            ])
        }

        if typing {
            var m = queue[0]
            let why = session.hasUnsentInput ? "its input box may hold text nobody sent" : "someone is typing there"
            if m.heldSinceMs == 0 || m.held != why {
                m.heldSinceMs = t
                m.held = why
            }
            // Waiting on the person: the Queue says so, once, and a question
            // goes to the person rather than wait on them for its lead.
            if m.tag.isQueue, !m.heldReported, t - m.heldSinceMs >= mailHumanMs {
                m.heldReported = true
                if m.tag.asksLead {
                    queue.removeFirst()
                    mailOutbox[paneId] = queue.isEmpty ? nil : queue
                    mailOutcome(paneId, m.tag, .held, why: why)
                    mailCooldownUntil[paneId] = t + Self.mailCooldownTypingMs
                    return
                }
                queue[0] = m
                mailOutbox[paneId] = queue
                mailOutcome(paneId, m.tag, .held, why: why)
            } else {
                queue[0] = m
                mailOutbox[paneId] = queue
            }
        } else {
            let m = queue.removeFirst()
            dropTypedEvent(paneId, envelope: m.envelope)
            if m.heldReported { mailOutcome(paneId, m.tag, .delivering, why: "") }
            let bytes = TerminalPaste.encode(m.envelope, bracketed: session.pasteMode.enabled)
            handleSessionInput(bytes, for: session)
            writeInput(bytes, to: session)
            session.boxChanges += 1
            pendingMailEnters.append(PendingMailEnter(
                sessionId: session.id,
                paneId: paneId,
                sendEnterAt: t + mailEnterDelayMs,
                tag: m.tag,
                pastedAt: t,
                busy: session.agentState == .working
            ))
            mailOutbox[paneId] = queue.isEmpty ? nil : queue
        }
        // Cooldown holds even when queue is now empty, so a message arriving right
        // after waits until this one's Enter has landed and settled.
        mailCooldownUntil[paneId] = t + (typing ? Self.mailCooldownTypingMs : Self.mailCooldownSentMs)
    }

    /// Whether the box holds exactly the mail Cortland left there, or nothing:
    /// no key has reached it since, and pressing Enter hasn't been tried
    /// again already (unless a turn started after that).
    private func canResend(_ left: MailLeftover, in session: Session, nowMs t: Int) -> Bool {
        guard !left.touched, !left.resent || left.startedSince else { return false }
        return !session.personHasUnsentInput && t - session.lastUserInputAt >= 1500 && t >= session.recentInputHoldUntil
    }

    /// A turn ran since Cortland left mail in the box, and it's over. The turn
    /// doesn't say the box is empty: it may have been for something else. So
    /// Enter goes again now, not when the next question comes: a turn on it
    /// sends what was there, and none says the box was empty. Either way the
    /// Unsent card goes (`checkMailInFlight`).
    func checkLeftoverAfterTurn(_ session: Session) {
        guard session.agentState == .done, let left = session.mailLeftover, left.startedSince,
              !pendingMailEnters.contains(where: { $0.sessionId == session.id }) else { return }
        let t = now()
        guard canResend(left, in: session, nowMs: t) else { return }
        session.mailLeftover?.startedSince = false
        pendingMailEnters.append(PendingMailEnter(sessionId: session.id, paneId: session.paneId,
                                                  sendEnterAt: t + mailEnterDelayMs, pastedAt: t,
                                                  resend: true, left: left))
    }

    /// Mail typed in: Enter once it's due, unless the person typed since (it's
    /// theirs to send or clear, then) or the agent went; then, for a queue
    /// item's, sent once the agent starts its turn.
    func checkMailInFlight(_ t: Int) {
        for idx in pendingMailEnters.indices.reversed() {
            guard idx < pendingMailEnters.count else { continue }
            var entry = pendingMailEnters[idx]
            guard let session = sessions[entry.sessionId], session.exit == nil else {
                pendingMailEnters.remove(at: idx)
                if entry.tag.isQueue { mailOutcome(entry.paneId, entry.tag, .unconfirmed, why: "its pane closed") }
                continue
            }
            func leftInBox(_ why: String) {
                pendingMailEnters.remove(at: idx)
                // It may sit in the input box: later mail never lands on it,
                // and the keys that reach the pane say what it holds now. A box
                // that isn't an agent's any more holds none.
                if entry.resend {
                    DaemonLog.write("agent mail to pane \(shortIdOf(paneId: entry.paneId)): Enter again on what was left there: \(why)")
                    session.mailLeftover?.resent = true
                } else {
                    if entry.tag.isQueue { mailOutcome(entry.paneId, entry.tag, .unconfirmed, why: why) }
                    session.mailLeftover = entry.left
                }
                if !session.runsAgent || session.mailLeftover?.box.isEmpty == true { mailLeftoverGone(session) }
                flushOutbox(entry.paneId)
            }
            if entry.enteredAt == 0 {
                guard t >= entry.sendEnterAt else { continue }
                let question = entry.resend || (entry.tag.isQueue && entry.tag.asksLead)
                // Text can reach the box with no key pressed (pane_send_text),
                // or before the window says one was.
                if session.lastUserInputAt >= entry.pastedAt || (question && entry.left.touched) {
                    leftInBox("someone typed in the pane while Cortland typed the message, so it didn't press Enter")
                    continue
                }
                // A turn started, or a prompt came up, since it was typed: Enter
                // would go to that. It stays in the box, and nothing is typed
                // after it, until the turn ends.
                if question, session.acceptsProgramMessages, session.agentState == .working || session.agentState == .ready {
                    continue
                }
                guard session.runsAgent else {
                    leftInBox("the agent changed state before Cortland pressed Enter")
                    continue
                }
                // A question or verdict settled since it was typed is sent all
                // the same: the lead's reply is refused, and nothing stays in its box.
                let cr = Data("\r".utf8)
                handleSessionInput(cr, for: session)
                writeInput(cr, to: session)
                // Untagged mail, or an agent at work (it takes it as its next
                // message): sent with its Enter.
                if !entry.resend && (!entry.tag.isQueue || entry.busy) {
                    pendingMailEnters.remove(at: idx)
                    if entry.tag.isQueue { mailOutcome(entry.paneId, entry.tag, .confirmed, why: "") }
                    continue
                }
                entry.enteredAt = max(t, 1)
                entry.left.after.clear()
                pendingMailEnters[idx] = entry
                continue
            }
            // Entered: sent once the agent starts its turn, and not before.
            if session.agentState == .working && session.agentStateChangedAtMs >= Int64(entry.enteredAt) {
                pendingMailEnters.remove(at: idx)
                if entry.resend { mailLeftoverGone(session) }
                // The mail is sent, but what came after its Enter is in the box.
                if !entry.left.after.isEmpty { session.mailLeftover = MailLeftover(box: entry.left.after, touched: true) }
                mailOutcome(entry.paneId, entry.tag, .confirmed, why: "")
                flushOutbox(entry.paneId)
                continue
            }
            if session.lastUserInputAt >= entry.enteredAt {
                leftInBox("someone typed in the pane before the agent took the message")
            } else if !session.runsAgent {
                leftInBox("the agent stopped before it took the message")
            } else if entry.resend, entry.left.startedSince, entry.left.after.isEmpty, t - entry.enteredAt >= mailConfirmMs {
                // It started a turn late, after the first Enter, and this one
                // found nothing to send: it had taken the mail then.
                pendingMailEnters.remove(at: idx)
                mailLeftoverGone(session)
                flushOutbox(entry.paneId)
            } else if t - entry.enteredAt >= mailConfirmMs {
                leftInBox("the agent didn't start on it after Enter")
            }
        }
    }

    enum MailOutcome { case confirmed, unconfirmed, held, released, delivering }

    /// What became of a queue item's mail, on the item: the lead took its
    /// question (lead_delivered), or a message waits on the person or may sit
    /// unsent (unsent, unsent_pane, unsent_note, and a Needs you card).
    func mailOutcome(_ paneId: String, _ tag: MailTag, _ outcome: MailOutcome, why: String) {
        if outcome != .confirmed {
            let what: String
            switch outcome {
            case .delivering: what = "typed now"
            case .released: what = "no longer waits on the person"
            default: what = why
            }
            DaemonLog.write("agent mail to pane \(shortIdOf(paneId: paneId))\(tag.item.isEmpty ? "" : " (\(tag.item))"): \(what)")
        }
        guard tag.isQueue else { return }
        let qdir = Queue.queueDir(tag.root)
        guard case .success(var it) = Queue.loadItem(qdir, tag.item) else { return }
        let asked = tag.asksLead && leadHas(paneId, tag, it)
        // Yours now, with why.
        func fallBack(_ note: String) {
            if tag.kind == "verdict" { return queueVerdictFallback(tag.root, &it, note: note) }
            queueLeadFallback(tag.root, &it, note: note, kind: "fallback", by: "Cortland")
        }
        let pane = "pane \(shortIdOf(paneId: paneId))"
        let what: String
        switch tag.kind {
        case "question": what = "question to the lead"
        case "verdict": what = "verdict to the lead"
        case "answer": what = "lead's answer to the worker"
        case "feedback": what = "feedback to the worker"
        case "proposal": what = "message to the planning agent"
        default: what = "message"
        }
        let heldBehind = " A later message to that pane waits behind it and hasn't been typed yet."
        switch outcome {
        case .confirmed, .released, .delivering:
            var changed = false
            if outcome == .confirmed && asked && it.leadDelivered.isEmpty {
                it.leadDelivered = Queue.now()
                changed = true
            }
            // It waited on the person and doesn't now, so the Queue's note
            // about that is over. One about an earlier message nobody confirmed stays.
            if !it.unsent.isEmpty && it.unsentPane == paneId {
                if Queue.unsentStage(it.unsentNote) == "held" && it.unsent == tag.kind {
                    it.unsent = ""
                    it.unsentPane = ""
                    it.unsentNote = ""
                    changed = true
                } else if let r = it.unsentNote.range(of: heldBehind) {
                    it.unsentNote = String(it.unsentNote[..<r.lowerBound])
                    changed = true
                }
            }
            guard changed else { return }
            _ = Queue.saveItem(qdir, it)
            queueChanged(tag.root)
        case .held:
            if asked {
                return fallBack("Not sent to the lead (\(pane)): \(why)")
            }
            if tag.asksLead { return }
            if it.unsentPane == paneId && Queue.unsentStage(it.unsentNote) == "unconfirmed" {
                // Behind one nobody confirmed: that one is what to look at.
                if !it.unsentNote.contains(heldBehind) { it.unsentNote += heldBehind }
            } else {
                it.unsent = tag.kind
                it.unsentPane = paneId
                it.unsentNote = "Waiting to type the \(what) into \(pane): \(why). It hasn't been typed yet."
            }
            _ = Queue.saveItem(qdir, it)
            queueNeedsYou(tag.root, it, pane: paneId, kind: "unsent", reason: it.unsentNote)
        case .unconfirmed:
            // Settled meanwhile: nobody waits on it.
            if tag.asksLead && !asked { return }
            it.unsent = tag.kind
            it.unsentPane = paneId
            it.unsentNote = "Cortland couldn't confirm the \(what) was sent: \(why). It may sit unsent in \(pane)'s input "
                + "box: go to the pane, then send or clear it there."
            // One save (queueLeadFallback's): the item never says both that its
            // question may be unsent and that the lead has it.
            if asked {
                return fallBack(it.unsentNote)
            }
            _ = Queue.saveItem(qdir, it)
            queueNeedsYou(tag.root, it, pane: paneId, kind: "unsent", reason: it.unsentNote)
        }
    }

    // MARK: - Worker events, state changes, exit, close

    func onSessionAgentStateChanged(_ session: Session, newState: AgentState, emitWorkerEvent: Bool = true) {
        if newState == .working { session.mailLeftover?.startedSince = true }
        if newState == .ready { session.promptInTurn = true }
        if newState == .done || newState == .idle { session.promptInTurn = false }
        if newState == .idle {
            // The agent's gone: mail typed in is left there, unsent.
            for entry in pendingMailEnters where entry.sessionId == session.id {
                if entry.tag.isQueue {
                    mailOutcome(entry.paneId, entry.tag, .unconfirmed, why: "the agent stopped before it took the message")
                }
            }
            pendingMailEnters.removeAll { $0.sessionId == session.id }
        } else if newState == .working, pendingMailEnters.contains(where: { $0.sessionId == session.id && $0.enteredAt > 0 }) {
            checkMailInFlight(now())
        } else if session.runsAgent {
            flushOutbox(session.paneId)
            if newState == .done { checkLeftoverAfterTurn(session) }
        }
        if emitWorkerEvent, parentOf[session.paneId] != nil, session.exit == nil,
           newState == .done || newState == .ready {
            workerEvent(child: session.paneId, type: "agent_state", state: newState.rawValue)
        }
        // A queue worker at work again: its idle clock stops, a prompt or idle block is over.
        if emitWorkerEvent, newState == .working, session.exit == nil, !queueRootOf(parentOf[session.paneId]).isEmpty {
            queueWorkerEvent(child: session.paneId, type: "agent_state", state: "working")
        }
    }

    /// Something a worker did, for its lead. What it says (`text`) reaches the
    /// lead once: in the answer to an open wait_children, or typed into its
    /// pane as `envelope` (nil when the lead has no pane to type into). Until
    /// the envelope is typed the next wait can still take it; typed, its event
    /// goes. True when an open wait took it.
    @discardableResult
    func workerEvent(child: String, type: String, exitCode: Int? = nil, state: String? = nil,
                     text: String? = nil, envelope: String? = nil, tag: MailTag = MailTag(),
                     claims: [String: JSONValue] = [:], reported: @escaping (String) -> Void = { _ in }) -> Bool {
        guard let lead = parentOf[child], !lead.isEmpty else { return false }
        // A queue worker's lead is the queue's runner, not a pane.
        if queueWorkerEvent(child: child, type: type, state: state, exitCode: exitCode, claims: claims, reported: reported) { return false }
        var ev: [String: JSONValue] = [
            "type": .string(type),
            "pane_id": .string(child),
            "name": .string(senderLabel(paneId: child)),
            "at": .string(isoTimestamp(ms: currentEpochMs())),
        ]
        if let exitCode { ev["exit_code"] = .number(Double(exitCode)) }
        if let state { ev["state"] = .string(state) }
        if let text {
            ev["from"] = ev["name"]
            ev["text"] = .string(AgentMail.clean(text))
        }
        if let ref = taskOfWorker(paneId: child), let worker = tasks[ref.id]?.workers[ref.index] {
            ev["task"] = .string(ref.id)
            ev["worker"] = .string(worker.id)
        }

        var liveWaiters: [ControlClient] = []
        for idx in childWaiters.indices.reversed() {
            guard childWaiters[idx].leadPane == lead else { continue }
            let waiter = childWaiters.remove(at: idx)
            if let client = controlClients[waiter.clientFd], !client.closed, !isPeerHungUp(client.fd) {
                liveWaiters.append(client)
            }
        }
        if liveWaiters.isEmpty {
            if let envelope { ev[Self.eventEnvelopeKey] = .string(envelope) }
            var pending = childEvents[lead, default: []]
            pending.append(ev)
            if pending.count > Self.maxChildEventsPerLead {
                pending.removeFirst(pending.count - Self.maxChildEventsPerLead)
            }
            childEvents[lead] = pending
            if let envelope { deliverMail(to: lead, envelope: envelope, tag: tag) }
            return false
        }
        for client in liveWaiters {
            replyControl(client, ipcOk(["matched": .bool(true), "events": .array([.object(ev)])]))
        }
        return true
    }

    /// Whether a wait_children is open for `lead`, its client still there.
    private func hasLiveWaiter(_ lead: String) -> Bool {
        childWaiters.contains {
            guard $0.leadPane == lead, let client = controlClients[$0.clientFd] else { return false }
            return !client.closed && !isPeerHungUp(client.fd)
        }
    }

    /// `envelope` was typed into `lead`'s pane: no wait repeats it.
    private func dropTypedEvent(_ lead: String, envelope: String) {
        guard let index = childEvents[lead]?.firstIndex(where: {
            $0[Self.eventEnvelopeKey]?.stringValue == envelope
        }) else { return }
        childEvents[lead]?.remove(at: index)
        if childEvents[lead]?.isEmpty == true { childEvents.removeValue(forKey: lead) }
    }

    /// The events kept for `lead`'s next wait. Their envelopes not typed yet
    /// never will be.
    private func takePendingEvents(_ lead: String) -> [[String: JSONValue]] {
        guard var pending = childEvents.removeValue(forKey: lead) else { return [] }
        for i in pending.indices {
            guard let envelope = pending[i].removeValue(forKey: Self.eventEnvelopeKey)?.stringValue,
                  let mail = mailOutbox[lead]?.firstIndex(where: { $0.envelope == envelope }) else { continue }
            mailOutbox[lead]?.remove(at: mail)
        }
        // Clears the pane's "messages are waiting" notice when none is left.
        if mailOutbox[lead] != nil { flushOutbox(lead) }
        return pending
    }

    func onWorkerSessionExited(_ session: Session, exitCode: Int) {
        let paneId = session.paneId
        pendingMailEnters.removeAll { $0.sessionId == session.id || $0.paneId == paneId }
        mailOutbox.removeValue(forKey: paneId)
        mailCooldownUntil.removeValue(forKey: paneId)
        guard let lead = parentOf[paneId], !lead.isEmpty else { return }

        let workerRef = taskOfWorker(paneId: paneId)
        let worker = workerRef.flatMap { tasks[$0.id]?.workers[$0.index] }
        let target = worker?.id ?? (session.name.isEmpty ? paneId : session.name)
        // The recent read, as the window's exit report: a short command's output
        // sits at the top of the screen, and an agent's last frame on the alternate one.
        let recent = recentRead(of: session, since: nil, lineLimit: 40).text
        let codeOrNil: Int? = exitCode < 0 ? nil : exitCode
        let report = AgentMail.exitReport(exitCode: codeOrNil, screen: recent, readTarget: target)

        var envelope: String?
        if let leadSess = findSession(paneId: lead), leadSess.exit == nil {
            envelope = AgentMail.wrap(
                from: senderLabel(paneId: paneId),
                report,
                attributes: [("task", workerRef?.id ?? ""), ("kind", "exit")]
            )
        }
        if let (taskId, index) = workerRef, var task = tasks[taskId] {
            if !task.workers[index].status.hasPrefix("accepted") {
                task.workers[index].status = codeOrNil.map { "exited \($0)" } ?? "ended"
            }
            tasks[taskId] = task
            logToTask(taskId, from: task.workers[index].label, to: "lead", kind: "exit", text: report)
        }
        workerEvent(child: paneId, type: "exit", exitCode: exitCode, text: report, envelope: envelope)
    }

    func onWorkerSessionClosed(paneId: String) {
        guard !paneId.isEmpty, findSession(paneId: paneId) == nil else { return }
        forgetPaneProof(paneId)
        pendingMailEnters.removeAll { $0.paneId == paneId }
        mailOutbox.removeValue(forKey: paneId)
        mailCooldownUntil.removeValue(forKey: paneId)

        if let pane = UUID(uuidString: paneId) { closeWaitingWorkers { $0.pane == pane } }
        if parentOf[paneId] != nil {
            workerEvent(child: paneId, type: "closed")
        }
        var changed = parentOf.removeValue(forKey: paneId) != nil
        let children = parentOf.filter { $0.value == paneId }.map(\.key)
        for child in children {
            parentOf.removeValue(forKey: child)
            changed = true
        }
        childEvents.removeValue(forKey: paneId)

        for idx in childWaiters.indices.reversed() {
            guard childWaiters[idx].leadPane == paneId else { continue }
            let waiter = childWaiters.remove(at: idx)
            if let client = controlClients[waiter.clientFd], !client.closed {
                replyControl(client, ipcFail("Pane closed while waiting"))
            }
        }

        if let (taskId, index) = taskOfWorker(paneId: paneId), var task = tasks[taskId] {
            if !task.workers[index].status.hasSuffix("closed") {
                task.workers[index].status = task.workers[index].status == "accepted" ? "accepted, closed" : "closed"
                tasks[taskId] = task
                saveTask(task)
            } else if task.done {
                evictTaskIfFinished(taskId)
            }
            changed = false
        }
        for task in Array(tasks.values) where task.done {
            if let uuid = UUID(uuidString: paneId), task.workerIndex(pane: uuid) != nil {
                evictTaskIfFinished(task.id)
            }
        }
        if changed {
            pushTaskChange(changed: nil)
        }
    }

    // MARK: - Task status & close blockers

    func taskStatusJSON(_ task: TaskBoard.Task) -> [String: JSONValue] {
        let workers: [JSONValue] = task.workers.map { w in
            let pid = w.paneID?.uuidString.lowercased() ?? ""
            var row: [String: JSONValue] = [
                "id": .string(w.id),
                "role": .string(w.role),
                "part": .string(w.part),
                "status": .string(w.status),
                "pane_id": .string(pid),
            ]
            if !w.doneWhen.isEmpty { row["done_when"] = .string(w.doneWhen) }
            // Its proof, judged as the card judges it, for the lead to read
            // before it accepts (never for the queue's workers and reviewers).
            if !TaskBoard.isQueueTask(task) {
                if !w.proof.isEmpty {
                    row["proof"] = .object(Proof.workerResults(w.proof, request: task.request, part: w.part,
                                                                soleWorker: task.workers.count == 1))
                }
                if w.proofAsked { row["proof_asked"] = .bool(true) }
            }
            if !pid.isEmpty, let s = findSession(paneId: pid) {
                row["agent_status"] = .string(s.agentState.rawValue)
                row["running"] = .bool(s.exit == nil && s.master >= 0)
            }
            return .object(row)
        }
        return [
            "task": .string(task.id),
            "title": .string(task.title),
            "file": .string(task.file),
            "done": .bool(task.done),
            "lead": .string(task.leadName),
            "workers": .array(workers),
        ]
    }

    private func closeBlocker(_ worker: TaskBoard.Worker) -> String? {
        guard let pid = worker.paneID?.uuidString.lowercased(),
              let s = findSession(paneId: pid), s.exit == nil, s.master >= 0 else { return nil }
        if s.agentState == .working { return "still working" }
        if worker.status == "waiting on lead" { return "waiting for an answer to its question" }
        return nil
    }

    // MARK: - task_* commands

    func handleTask(
        client: ControlClient,
        action: String,
        req: [String: JSONValue],
        paneId: String,
        callerPane: String?
    ) {
        func invalid() { replyControl(client, ipcFail("Invalid arguments for command: \(action)")) }
        let caller = callerPane ?? ""
        let callerUUID = UUID(uuidString: caller)
        let text = req["text"]?.stringValue ?? ""
        if text.count > 100_000 { invalid(); return }
        let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let taskId = (req["task"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let callerTask = caller.isEmpty ? nil : taskOfWorker(paneId: caller)

        func mayManage(_ task: TaskBoard.Task) -> Bool {
            callerUUID == task.leadPane || (callerTask == nil && !client.restricted)
        }
        func who(_ task: TaskBoard.Task) -> String {
            callerUUID == task.leadPane ? "lead" : "you"
        }

        if !taskId.isEmpty, !mayKnow(client, task: taskId) {
            replyControl(client, ipcFail("No task \(taskId)"))
            return
        }

        switch action {
        case "task_new":
            guard !isBlank else { invalid(); return }
            if caller.isEmpty, windowClient != nil {
                // Caller may be an in-process (LocalPty) pane owned by the window.
                forwardToWindow(client, request: req, callerPane: callerPane)
                return
            }
            guard !caller.isEmpty, let leadUUID = callerUUID,
                  let lead = findSession(paneId: caller), lead.exit == nil else {
                replyControl(client, ipcFail("task new must run inside a Cortland pane; that pane becomes the task's lead"))
                return
            }
            if callerTask != nil {
                replyControl(client, ipcFail("A worker can't start a task of its own"))
                return
            }
            // A sandboxed pane's task file goes in its workspace, never where
            // it says it is.
            let confined = lead.sandbox.map { $0.workspace ?? daemonHomeDirectory() }
            let rawCwd = confined ?? lead.currentCwd
            let cwd = (rawCwd.isEmpty || rawCwd == "~") ? NSHomeDirectory() : rawCwd
            let title = String((req["name"]?.stringValue ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
            let clientFd = client.fd

            let createTask: (String?) -> Void = { [weak self] repoRoot in
                guard let self, let c = self.controlClients[clientFd], !c.closed else { return }
                let dir = TaskBoard.tasksDirectory(repositoryRoot: repoRoot, directory: cwd)
                var lastError: String?
                for _ in 0..<5 {
                    guard let id = TaskBoard.newID(taken: { id in
                        self.tasks[id] != nil
                            || FileManager.default.fileExists(atPath: dir.appendingPathComponent(id + ".md").path)
                    }) else { break }
                    let fileURL = dir.appendingPathComponent(id + ".md")
                    let task = TaskBoard.Task(id: id, title: title, request: text, leadPane: leadUUID, file: fileURL.path, created: Date())
                    switch TaskBoard.createNew(at: fileURL, contents: TaskBoard.render(task)) {
                    case .success:
                        self.tasks[id] = task
                        self.pushTaskChange(changed: task)
                        self.replyControl(c, ipcOk(["task": .string(id), "file": .string(fileURL.path)]))
                        return
                    case .failure(let err):
                        lastError = err.message
                    }
                }
                self.replyControl(c, ipcFail(lastError ?? "Couldn't choose a task id"))
            }

            if let confined {
                createTask(confined)
            } else if !lead.repoRoot.isEmpty {
                createTask(lead.repoRoot)
            } else {
                findRepositoryRootAsync(from: cwd, then: createTask)
            }

        case "task_spawn":
            guard var task = tasks[taskId] else {
                if let e = evictedTask(matching: taskId) { replyEvictedTask(client: client, action: action, record: e); return }
                if windowClient != nil {
                    forwardToWindow(client, request: req, callerPane: callerPane)
                    return
                }
                replyControl(client, ipcFail("No task \(taskId)"))
                return
            }
            if task.done {
                replyControl(client, ipcFail("Task \(task.id) is done"))
                return
            }
            guard callerUUID == task.leadPane else {
                replyControl(client, ipcFail("Only the task's lead can start its workers"))
                return
            }
            guard let rawCmd = req["command"]?.arrayValue else { invalid(); return }
            var argv = rawCmd.compactMap(\.stringValue)
            guard argv.count == rawCmd.count, !argv.isEmpty, !argv[0].isEmpty else { invalid(); return }

            let part = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let doneWhen = (req["done_when"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if part.count > 8000 || doneWhen.count > 4000 {
                replyControl(client, ipcFail("Keep the part under 8000 characters and done-when under 4000; put longer detail in the task file with task note"))
                return
            }
            let role = String((req["role"]?.stringValue ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
            var worker = TaskBoard.Worker(
                id: "\(task.id).\(task.nextWorker)",
                paneID: nil,
                role: role,
                part: part,
                doneWhen: doneWhen,
                command: argv.joined(separator: " "),
                status: "starting"
            )
            let program = URL(fileURLWithPath: argv[0]).lastPathComponent
            let shouldBrief = req["brief"]?.boolValue ?? TaskBoard.briefedAgents.contains(program)
            if shouldBrief {
                if part.isEmpty {
                    replyControl(client, ipcFail("An agent worker needs its part (--part); Cortland writes its prompt from it"))
                    return
                }
                argv.append(TaskBoard.brief(task: task, worker: worker))
            }
            if worker.part.isEmpty { worker.part = worker.command }

            var splitReq: [String: JSONValue] = [
                "action": .string("pane_split"),
                "pane_id": .string(task.leadPane.uuidString.lowercased()),
                "direction": .string(req["direction"]?.stringValue ?? "right"),
                "focus": .bool(false),
                "report": .bool(true),
                "command": .array(argv.map { .string($0) }),
            ]
            if let explicitName = req["name"] {
                splitReq["name"] = explicitName
            } else if !role.isEmpty,
                      case .success(let normalized) = PaneNames.normalized(role),
                      !normalized.isEmpty,
                      PaneNames.holder(of: normalized, in: paneDirectory()) == nil,
                      !paneShortIDCollides(normalized) {
                splitReq["name"] = .string(normalized)
            }
            if let cwdVal = req["cwd"] { splitReq["cwd"] = cwdVal }
            if let wtVal = req["worktree"] { splitReq["worktree"] = wtVal }
            // No pane: as asked (--headless, --pane), else [tasks] headless_workers.
            if req["headless"]?.boolValue ?? headlessWorkers {
                splitReq["headless"] = .bool(true)
            }

            task.nextWorker += 1
            task.workers.append(worker)
            tasks[taskId] = task
            saveTask(task)

            handleSplitOrSpawn(
                client: client,
                req: splitReq,
                paneId: task.leadPane.uuidString.lowercased(),
                workerKey: (taskId: task.id, workerId: worker.id),
                callerPane: callerPane
            )

        case "task_ask", "task_report":
            let asking = action == "task_ask"
            let notTheirs = QueueClaims(problems: ["only a queue item's worker can give one"])
            guard !caller.isEmpty, let (id, index) = callerTask, var task = tasks[id] else {
                if windowClient != nil {
                    guard !asking, req["claims"] != nil else {
                        forwardToWindow(client, request: req, callerPane: callerPane)
                        return
                    }
                    // A window's own worker: never a queue item's.
                    let fd = client.fd
                    forwardToWindow(client, request: req, callerPane: callerPane) { [weak self] reply in
                        guard let self, let c = self.controlClients[fd], !c.closed else { return }
                        var reply = reply
                        if reply["ok"]?.boolValue == true {
                            var result = reply["result"]?.objectValue ?? [:]
                            Queue.noteClaims(&result, notTheirs)
                            reply["result"] = .object(result)
                        }
                        self.replyControl(c, reply)
                    }
                    return
                }
                replyControl(client, ipcFail("ask and report work only from a task's worker pane"))
                return
            }
            guard !isBlank else { invalid(); return }
            let kind = asking ? "question" : "report"
            let label = task.workers[index].label
            // A queue item's own worker hears once its report is saved, or why it isn't.
            let queueReport = !asking && !task.queueRoot.isEmpty && Queue.isItemId(task.workers[index].role)
            if queueReport {
                let refusal = queueRootOf(parentOf[caller]).isEmpty ? "Your report wasn't saved: \(task.workers[index].role)'s run is over."
                    : queueReportRefusal(task.queueRoot, task, task.workers[index])
                if !refusal.isEmpty { return replyControl(client, ipcFail(refusal)) }
            }
            let leadId = task.leadPane.uuidString.lowercased()
            let leadSess = findSession(paneId: leadId)
            let delivered = leadSess?.runsAgent == true
            let queued = (leadSess != nil && leadSess!.exit == nil && !delivered)
            let envelope = AgentMail.wrap(from: label, text, attributes: [("task", id), ("kind", kind)])
            if (delivered || queued), !hasLiveWaiter(leadId), !canQueueMail(to: leadId, envelope: envelope) {
                replyControl(client, ipcFail("Target pane's mail queue is full"))
                return
            }
            task.workers[index].status = asking ? "waiting on lead" : "reported"
            tasks[id] = task
            logToTask(id, from: label, to: "lead", kind: kind, text: text)
            // What a queue item's worker says it ran, beside its report: no one
            // else's is kept, and what's wrong in it is said, and stops nothing.
            var claims: QueueClaims?
            if !asking, let sent = req["claims"] {
                let worker = task.workers[index], qdir = Queue.queueDir(task.queueRoot)
                if !task.queueRoot.isEmpty, case .success(let item) = Queue.loadItem(qdir, worker.role),
                   item.task == id, item.workerId == worker.id {
                    claims = Queue.parseClaims(qdir, item.id, sent.stringValue ?? "")
                } else {
                    claims = notTheirs
                }
            }
            let saved: (String) -> Void = { [weak self] error in
                guard queueReport, let self, !client.closed else { return }
                if !error.isEmpty { return self.replyControl(client, ipcFail(error)) }
                var result: [String: JSONValue] = [
                    "task": .string(id), "delivered": .bool(true),
                    "note": .string("Cortland's queue has your report: it runs the checks once your work is committed"),
                ]
                if let claims { Queue.noteClaims(&result, claims) }
                self.replyControl(client, ipcOk(result))
            }
            let waited = workerEvent(child: caller, type: kind, text: text,
                                     envelope: delivered || queued ? envelope : nil, claims: claims?.kept ?? [:], reported: saved)
            if !asking {
                checksWorkerReported(pane: caller)
                lookAtWorkerFiles(caller, mayAsk: true)
            }
            if queueReport { return }  // answered by `saved`
            var result: [String: JSONValue] = [
                "task": .string(id),
                "delivered": .bool(delivered || waited),
            ]
            if !task.queueRoot.isEmpty {
                result["delivered"] = .bool(true)
                result["note"] = .string(asking ? "Cortland's queue has your question; the answer arrives in your input"
                    : "Your report isn't saved: only the item's worker reports to Cortland's queue")
            }
            if queued && !waited {
                result["queued"] = .bool(true)
                result["note"] = .string("No agent is running in the lead's pane: the message is queued until one is")
            }
            if let claims { Queue.noteClaims(&result, claims) }
            replyControl(client, ipcOk(result))

        case "task_proof":
            handleProof(client: client, req: req, callerPane: callerPane)

        case "task_proof_try":
            handleProofTry(client: client, req: req, paneId: paneId.lowercased())

        case "task_proof_again":
            handleProofAgain(client: client, req: req, paneId: paneId.lowercased(), callerPane: callerPane)

        case "task_send_back":
            handleSendBack(client: client, paneId: paneId.lowercased(), text: text, callerPane: callerPane)

        case "task_note":
            let id = tasks[taskId] != nil ? taskId : callerTask?.id
            guard let id, let task = tasks[id] else {
                if let e = evictedTask(matching: taskId) { replyEvictedTask(client: client, action: action, record: e); return }
                if windowClient != nil {
                    forwardToWindow(client, request: req, callerPane: callerPane)
                    return
                }
                replyControl(client, ipcFail(taskId.isEmpty ? "Name the task" : "No task \(taskId)"))
                return
            }
            guard TaskBoard.mayNote(task, caller: callerUUID, callerTask: callerTask?.id) else {
                replyControl(client, ipcFail("Only the task's lead, its workers, or you can add notes to it"))
                return
            }
            guard !isBlank else { invalid(); return }
            let from = callerTask.flatMap { tasks[$0.id]?.workers[$0.index].label } ?? who(task)
            logToTask(id, from: from, to: "", kind: "note", text: text)
            replyControl(client, ipcOk(["task": .string(id)]))

        case "task_status":
            var id = tasks[taskId] != nil ? taskId : callerTask?.id
            if id == nil, taskId.isEmpty, let callerUUID {
                let leading = tasks.values.filter { $0.leadPane == callerUUID && !$0.done }
                if leading.count > 1 {
                    replyControl(client, ipcFail("This pane leads several tasks; name one"))
                    return
                }
                id = leading.first?.id
            }
            guard let id, let task = tasks[id] else {
                if let e = evictedTask(matching: taskId) { replyEvictedTask(client: client, action: action, record: e); return }
                if windowClient != nil {
                    forwardToWindow(client, request: req, callerPane: callerPane)
                    return
                }
                replyControl(client, ipcFail(taskId.isEmpty ? "Name the task" : "No task \(taskId)"))
                return
            }
            replyControl(client, ipcOk(taskStatusJSON(task)))

        case "task_accept", "task_close":
            let workerMatch = taskOfWorker(paneId: paneId) ?? findWorkerById(paneId)
            guard !paneId.isEmpty, let (id, index) = workerMatch, var task = tasks[id], mayKnow(client, task: id) else {
                if client.restricted, evictedTask(matching: paneId).map({ mayKnow(client, task: $0.id) }) != true {
                    replyControl(client, ipcFail("That pane isn't a task's worker"))
                    return
                }
                if let e = evictedTask(matching: paneId) { replyEvictedTask(client: client, action: action, record: e); return }
                if windowClient != nil {
                    forwardToWindow(client, request: req, callerPane: callerPane)
                    return
                }
                replyControl(client, ipcFail("That pane isn't a task's worker"))
                return
            }
            guard mayManage(task) else {
                replyControl(client, ipcFail("Only the task's lead, or you, can do that"))
                return
            }
            guard mayDrive(client, worker: task.workers[index]) else {
                replyControl(client, ipcFail(SandboxCaller.paneRefusal))
                return
            }
            if action == "task_accept" {
                task.workers[index].status = "accepted"
                tasks[id] = task
                logToTask(id, from: who(task), to: task.workers[index].label, kind: "accepted",
                          text: text.isEmpty ? "Accepted." : text)
                replyControl(client, ipcOk(taskStatusJSON(tasks[id] ?? task)))
                return
            }
            let force = req["force"]?.boolValue ?? false
            if !force, let why = closeBlocker(task.workers[index]) {
                replyControl(client, ipcFail("\(task.workers[index].id) is \(why); pass --force to close it anyway"))
                return
            }
            if let wp = task.workers[index].paneID?.uuidString.lowercased() {
                let s = findSession(paneId: wp)
                if windowClient != nil, (s == nil || s?.client != nil) {
                    let closeReq: [String: JSONValue] = [
                        "action": .string("pane_close"),
                        "pane_id": .string(wp),
                        "force": .bool(true),  // even alone in its tab
                    ]
                    let clientFd = client.fd
                    // cortlandd's own request, once checked above: the window
                    // drops `force` from a sandboxed lead's.
                    forwardToWindow(nil, request: closeReq, callerPane: nil) { [weak self] resp in
                        guard let self else { return }
                        let noWindow = resp["no_window"]?.boolValue == true
                        if noWindow, let stillAlive = self.findSession(paneId: wp) {
                            self.destroy(stillAlive)
                        }
                        guard let c = self.controlClients[clientFd], !c.closed else { return }
                        self.replyControl(c, noWindow || resp["ok"]?.boolValue == true ? ipcOk() : resp)
                    }
                    return
                }
                // One that ended with warnings goes when they're dealt with.
                if let s, s.riskKeep == nil {
                    destroy(s)
                }
            } else {
                let workerId = task.workers[index].id
                closeWaitingWorkers { $0.taskId == id && $0.workerId == workerId }
            }
            replyControl(client, ipcOk())

        case "task_done":
            guard var task = tasks[taskId] else {
                if let e = evictedTask(matching: taskId) { replyEvictedTask(client: client, action: action, record: e); return }
                if windowClient != nil {
                    forwardToWindow(client, request: req, callerPane: callerPane)
                    return
                }
                replyControl(client, ipcFail("No task \(taskId)"))
                return
            }
            guard mayManage(task) else {
                replyControl(client, ipcFail("Only the task's lead, or you, can finish it"))
                return
            }
            let force = req["force"]?.boolValue ?? false
            if !force {
                let blockers = task.workers.compactMap { w in closeBlocker(w).map { "\(w.id) is \($0)" } }
                if !blockers.isEmpty {
                    replyControl(client, ipcFail("Not done: \(blockers.joined(separator: "; ")). Pass --force to finish anyway."))
                    return
                }
            }
            let id = task.id
            let file = task.file
            // A sandboxed lead ends its task, but not a pane outside its sandbox.
            let closing = task.workers.filter { mayDrive(client, worker: $0) }
            task.summary = text.trimmingCharacters(in: .whitespacesAndNewlines)
            task.done = true
            tasks[id] = task
            logToTask(id, from: who(task), to: "", kind: "done", text: closing.count == task.workers.count
                ? "Task finished; its workers' panes are closed."
                : "Task finished; workers' panes outside its lead's sandbox stay open.")
            for w in closing {
                guard let wp = w.paneID?.uuidString.lowercased() else { continue }
                let s = findSession(paneId: wp)
                // A headless worker has no pane to close, even when the agent view shows it.
                if let s, s.paneless {
                    destroy(s)
                } else if windowClient != nil, (s == nil || s?.client != nil) {
                    pushStateEvent([
                        "kind": .string("close_pane"),
                        "paneId": .string(wp),
                    ])
                } else if let s, s.riskKeep == nil {
                    // One that ended with warnings goes when they're dealt with.
                    destroy(s)
                }
            }
            evictTaskIfFinished(id)
            replyControl(client, ipcOk(["task": .string(id), "file": .string(file)]))

        default:
            invalid()
        }
    }

    // MARK: - pane_message and wait_children

    func handlePaneMessage(
        client: ControlClient,
        req: [String: JSONValue],
        paneId: String,
        callerPane: String?
    ) {
        let sender = callerPane ?? ""
        let fromWorker = sender.isEmpty ? nil : taskOfWorker(paneId: sender)
        guard let text = req["text"]?.stringValue,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= 100_000 else {
            replyControl(client, ipcFail("Invalid arguments for command: pane_message"))
            return
        }
        guard UUID(uuidString: paneId) != nil,
              let target = findSession(paneId: paneId), target.exit == nil else {
            if windowClient != nil {
                // Target may be a LocalPty pane in the window; still enforce daemon worker isolation first!
                if let fromWorker, let fromTask = tasks[fromWorker.id] {
                    replyControl(client, ipcFail("A worker can message only its lead and the other workers on task \(fromTask.id)"))
                    return
                }
                forwardToWindow(client, request: req, callerPane: callerPane)
                return
            }
            if UUID(uuidString: paneId) == nil {
                replyControl(client, ipcFail("Invalid arguments for command: pane_message"))
            } else {
                replyControl(client, ipcFail("Pane not found"))
            }
            return
        }
        if !sender.isEmpty, sender == paneId {
            replyControl(client, ipcFail("A pane can't send a message to itself"))
            return
        }
        let toWorker = taskOfWorker(paneId: paneId)
        if let fromWorker, let fromTask = tasks[fromWorker.id],
           paneId != fromTask.leadPane.uuidString.lowercased(), toWorker?.id != fromWorker.id {
            replyControl(client, ipcFail("A worker can message only its lead and the other workers on task \(fromTask.id)"))
            return
        }
        let taskId = fromWorker?.id ?? toWorker?.id
        var label = (!sender.isEmpty && findSession(paneId: sender) != nil) ? senderLabel(paneId: sender) : "outside Cortland"
        if let taskId, !sender.isEmpty, sender == tasks[taskId]?.leadPane.uuidString.lowercased() {
            label = "\(taskId) lead"
        }
        let queued = !target.runsAgent
        let envelope = AgentMail.wrap(from: label, text, attributes: [("task", taskId ?? "")])
        let toLead = !sender.isEmpty && parentOf[sender] == paneId
        if !(toLead && hasLiveWaiter(paneId)), !canQueueMail(to: paneId, envelope: envelope) {
            replyControl(client, ipcFail("Target pane's mail queue is full"))
            return
        }
        let tag = workerMailTag(paneId, kind: "answer")
        var waited = false
        if toLead {
            waited = workerEvent(child: sender, type: "message", text: text, envelope: envelope, tag: tag)
        } else {
            deliverMail(to: paneId, envelope: envelope, tag: tag)
        }
        // Your answer from the queue drawer, with an agent's draft in its box:
        // logged as yours, drafted by it (only from you, not an agent's pane).
        let drafted = (req["queue_draft"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !drafted.isEmpty, fromWorker == nil, !(findSession(paneId: sender)?.runsAgent ?? false) {
            queueDraftSent(workerPane: paneId, id: drafted, text: text,
                           from: (req["queue_draft_by"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // Your message to a blocked queue worker unblocks its item. A
        // sandboxed pane's never does: it isn't you, whatever it runs.
        if !client.restricted, toWorker == nil || fromWorker?.id != toWorker?.id { queueMessaged(paneId) }
        var setAside = false
        if let taskId, var task = tasks[taskId] {
            let to: String
            if let toWorker, toWorker.id == taskId {
                to = task.workers[toWorker.index].label
                // The lead's answer or feedback sets the worker going again. So
                // does the person's (Send it back on the proof card: no pane of theirs).
                if sender == task.leadPane.uuidString.lowercased() || sender.isEmpty {
                    if ["waiting on lead", "reported"].contains(task.workers[toWorker.index].status) {
                        task.workers[toWorker.index].status = "working"
                    }
                    setAside = TaskBoard.feedbackSetsProofAside(&task.workers[toWorker.index])
                    tasks[taskId] = task
                }
            } else {
                to = paneId == task.leadPane.uuidString.lowercased() ? "lead" : senderLabel(paneId: paneId)
            }
            let who = fromWorker.flatMap { tasks[$0.id]?.workers[$0.index].label }
                ?? (sender == task.leadPane.uuidString.lowercased() ? "lead" : label)
            logToTask(taskId, from: who, to: to, kind: "message", text: text)
            if setAside { logToTask(taskId, from: "Cortland", to: to, kind: "note", text: Proof.setAsideText) }
        }
        var result: [String: JSONValue] = ["from": .string(label)]
        if waited {
            // In the lead's hands already.
        } else if queued {
            result["queued"] = .bool(true)
            result["note"] = .string("No agent is running in that pane: the message is queued until one is")
        } else if mailOutbox[paneId] != nil && target.isBeingTypedIn(nowMs: now()) {
            result["held"] = .bool(true)
        }
        replyControl(client, ipcOk(result))
    }

    func handleWaitChildren(
        client: ControlClient,
        req: [String: JSONValue],
        paneId: String,
        callerPane: String?
    ) {
        let timeoutMs: Int
        if let raw = req["timeout_ms"] {
            guard let v = raw.intValue, (1...3_600_000).contains(v) else {
                replyControl(client, ipcFail("Invalid arguments for command: wait_children"))
                return
            }
            timeoutMs = v
        } else {
            timeoutMs = 30_000
        }
        let lead = req["pane_id"] != nil ? paneId : (callerPane ?? "")
        guard UUID(uuidString: lead) != nil,
              let leadSess = findSession(paneId: lead), leadSess.exit == nil else {
            if windowClient != nil {
                forwardToWindow(client, request: req, callerPane: callerPane)
                return
            }
            replyControl(client, ipcFail("wait_children needs a pane: run it inside one, or name one"))
            return
        }
        let pending = takePendingEvents(lead)
        if !pending.isEmpty {
            replyControl(client, ipcOk([
                "matched": .bool(true),
                "events": .array(pending.map { .object($0) }),
            ]))
            return
        }
        guard parentOf.values.contains(lead) else {
            replyControl(client, ipcFail("No workers report to that pane; start them with report (cortland-ctl run)"))
            return
        }
        childWaiters.append(ChildWaiter(clientFd: client.fd, leadPane: lead, deadlineAt: now() + timeoutMs))
    }

    // MARK: - pane_split & headless spawn

    private func paneShortIDCollides(_ name: String) -> Bool {
        let allIds = orderedSessions().filter { $0.exit == nil }.map(\.paneId)
        return allIds.contains {
            PaneNames.shortID($0, allIDs: allIds).caseInsensitiveCompare(name) == .orderedSame
        }
    }

    func handleSplitOrSpawn(
        client: ControlClient,
        req: [String: JSONValue],
        paneId: String,
        workerKey: (taskId: String, workerId: String)?,
        callerPane: String?
    ) {
        let clientFd = client.fd
        let rollbackWorker: () -> Void = { [weak self] in
            guard let self, let workerKey, var task = self.tasks[workerKey.taskId] else { return }
            task.workers.removeAll { $0.id == workerKey.workerId }
            self.tasks[workerKey.taskId] = task
            self.saveTask(task)
        }
        func failAndRollback(_ msg: String) {
            rollbackWorker()
            if let c = controlClients[clientFd], !c.closed {
                replyControl(c, ipcFail(msg))
            }
        }

        let dir = req["direction"]?.stringValue ?? ""
        let validDirs: Set<String> = ["right", "horizontal", "down", "vertical"]
        guard validDirs.contains(dir) else {
            failAndRollback("Invalid arguments for command: pane_split")
            return
        }

        // If a window is attached and the target pane is an editor or in-process
        // pane unknown to cortlandd (and not a task_spawn), forward directly.
        let source = UUID(uuidString: paneId) != nil ? findSession(paneId: paneId) : nil
        if source == nil, windowClient != nil, workerKey == nil {
            forwardToWindow(client, request: req, callerPane: callerPane)
            return
        }

        guard UUID(uuidString: paneId) != nil else {
            failAndRollback("Invalid arguments for command: pane_split")
            return
        }

        var cwd = ""
        if let rawCwd = req["cwd"] {
            guard let s = rawCwd.stringValue, let valid = validatedDirectory(s) else {
                failAndRollback("Invalid arguments for command: pane_split")
                return
            }
            cwd = valid
        }

        var argv: [String]? = nil
        if let rawCmd = req["command"] {
            guard let arr = rawCmd.arrayValue, !arr.isEmpty, arr.count <= 256 else {
                failAndRollback("Invalid arguments for command: pane_split")
                return
            }
            var parsed: [String] = []
            for item in arr {
                guard let s = item.stringValue, s.count <= 32768 else {
                    failAndRollback("Invalid arguments for command: pane_split")
                    return
                }
                parsed.append(s)
            }
            argv = parsed
        }

        for key in ["sandbox", "sandbox_network"] where req[key] != nil && req[key]?.boolValue == nil {
            failAndRollback("Invalid arguments for command: pane_split")
            return
        }

        // `headless`: no pane even with a window attached. The worker runs here,
        // and the window lists it rather than opening it in a tab.
        let headless = req["headless"]?.boolValue ?? false

        let branch = req["worktree"]?.stringValue
        if req["worktree"] != nil {
            guard let branch, WorktreeCore.isValidBranchName(branch) else {
                failAndRollback("Invalid arguments for command: pane_split")
                return
            }
        }

        guard let source, source.exit == nil else {
            failAndRollback("Pane not found")
            return
        }

        var name = ""
        if let rawNameVal = req["name"] {
            guard let rawName = rawNameVal.stringValue else {
                failAndRollback("Invalid arguments for command: pane_split")
                return
            }
            switch PaneNames.normalized(rawName) {
            case .success(let normalized):
                name = normalized
            case .failure(let err):
                failAndRollback(err.message)
                return
            }
            if !name.isEmpty {
                if PaneNames.holder(of: name, in: paneDirectory()) != nil {
                    failAndRollback("Another pane is already named \"\(name)\"")
                    return
                }
                if paneShortIDCollides(name) {
                    failAndRollback("\"\(name)\" is pane #\(name)'s short id; pick another name")
                    return
                }
            }
        }

        var parent = ""
        if req["report"]?.boolValue == true {
            guard let callerPane, !callerPane.isEmpty else {
                failAndRollback("report needs the request to come from inside a Cortland pane")
                return
            }
            parent = callerPane
        }

        // From a sandboxed pane: a pane in the workspace of the one it splits,
        // offline if it is, or in a worktree of its own repository.
        var req = req
        var within: PaneLaunch.SandboxState?
        if client.restricted {
            guard let caller = sandboxedCaller(client), let beside = source.sandbox, mayDrive(client, source) else {
                failAndRollback(SandboxCaller.paneRefusal)
                return
            }
            within = branch == nil ? SandboxCaller.sandbox(splitting: beside, for: caller.sandbox) : caller.sandbox
            switch SandboxCaller.directory(for: caller.sandbox, requested: cwd, fallback: source.currentCwd,
                                           home: daemonHomeDirectory()) {
            case .success(let folder): cwd = folder
            case .failure(let refusal):
                failAndRollback(refusal.message)
                return
            }
            req["cwd"] = .string(cwd)
            req["sandbox"] = .bool(true)
        }
        // Beside a sandboxed pane, git runs in its repository, not in the
        // folder it's in, which its agent chooses.
        var sandboxedRepo: String?
        if branch != nil, let beside = source.sandbox {
            switch within.map(SandboxCaller.worktreeRepository(for:)) ?? SandboxCaller.worktreeRepository(beside: beside) {
            case .success(let repo): sandboxedRepo = repo
            case .failure(let refusal):
                failAndRollback(refusal.message)
                return
            }
        }

        // With a window attached AND the source pane attached to it, forward the
        // visual split to the window so AppKit builds the split layout. Intercept
        // the response to bind worker + parentOf in cortlandd (and roll back on error
        // or window disconnect!).
        if !headless, windowClient != nil, source.client != nil {
            var fwd = req
            fwd["action"] = .string("pane_split")
            fwd["pane_id"] = .string(paneId)
            // Strip report so the window doesn't duplicate daemon-owned parentOf.
            fwd.removeValue(forKey: "report")
            forwardToWindow(client, request: fwd, callerPane: callerPane) { [weak self] resp in
                guard let self else { return }
                guard resp["ok"]?.boolValue == true else {
                    rollbackWorker()
                    if let c = self.controlClients[clientFd], !c.closed {
                        self.replyControl(c, resp)
                    }
                    return
                }
                var out = resp
                var res = out["result"]?.objectValue ?? [:]
                var paneObj = res["pane"]?.objectValue ?? [:]
                let newPaneId = (paneObj["pane_id"]?.stringValue ?? "").lowercased()
                if !parent.isEmpty && !newPaneId.isEmpty {
                    self.parentOf[newPaneId] = parent
                    paneObj["parent"] = .string(parent)
                }
                if let workerKey {
                    if var task = self.tasks[workerKey.taskId],
                       let idx = task.workerIndex(id: workerKey.workerId),
                       let newUUID = UUID(uuidString: newPaneId) {
                        task.workers[idx].paneID = newUUID
                        task.workers[idx].status = "working"
                        self.tasks[workerKey.taskId] = task
                        self.saveTask(task)
                        let w = task.workers[idx]
                        paneObj["task"] = .string(task.id)
                        paneObj["worker"] = .string(w.id)
                        if !w.role.isEmpty { paneObj["role"] = .string(w.role) }
                        paneObj["task_status"] = .string(w.status)
                        res["pane"] = .object(paneObj)
                        out["result"] = .object(res)
                    } else {
                        rollbackWorker()
                    }
                } else if !parent.isEmpty {
                    res["pane"] = .object(paneObj)
                    out["result"] = .object(res)
                    self.pushTaskChange(changed: nil)
                }
                if let c = self.controlClients[clientFd], !c.closed {
                    self.replyControl(c, out)
                }
            }
            return
        }

        // Headless spawn (no window attached, or source session is headless):
        let sourceDir = source.currentCwd
        let cleanSourceDir = (!sourceDir.isEmpty && sourceDir != "~") ? sourceDir : ""

        let finishHeadless: (String) -> Void = { [weak self] finalCwd in
            guard let self else { return }
            guard let c = self.controlClients[clientFd], !c.closed else {
                rollbackWorker()
                return
            }
            let taken = self.orderedSessions().map(\.paneId)
            let newPaneId = PaneNames.newPaneID(taken: taken).uuidString.lowercased()
            let spawnResult = self.spawnHeadlessSession(
                paneId: newPaneId,
                cwd: finalCwd,
                command: argv,
                name: name,
                worktreeBranch: branch,
                headless: headless,
                sandboxed: req["sandbox"]?.boolValue ?? self.sandboxConfig.enabled,
                sandboxNetwork: req["sandbox_network"]?.boolValue,
                within: branch == nil ? within : within.map { SandboxCaller.sandbox(worktree: finalCwd, for: $0) }
            )
            switch spawnResult {
            case .failure(let err):
                rollbackWorker()
                self.replyControl(c, ipcFail(err.description))
            case .success(let created):
                if !parent.isEmpty {
                    self.parentOf[newPaneId] = parent
                }
                if let workerKey,
                   var task = self.tasks[workerKey.taskId],
                   let idx = task.workerIndex(id: workerKey.workerId),
                   let newUUID = UUID(uuidString: newPaneId) {
                    task.workers[idx].paneID = newUUID
                    task.workers[idx].status = "working"
                    self.tasks[workerKey.taskId] = task
                    self.saveTask(task)
                } else if !parent.isEmpty {
                    self.pushTaskChange(changed: nil)
                }
                let allIds = self.orderedSessions().filter { $0.exit == nil }.map(\.paneId)
                var info = self.sessionPaneInfo(created, allIds: allIds, for: c)
                if headless { info["headless"] = .bool(true) }
                self.replyControl(c, ipcOk(["pane": .object(info)]))
            }
        }

        if let branch {
            let repoDir = sandboxedRepo ?? (!cleanSourceDir.isEmpty ? cleanSourceDir : cwd)
            guard !repoDir.isEmpty else {
                failAndRollback(WorktreeCore.errorMessage(WorktreeError.notAGitRepository))
                return
            }
            ensureWorktreeAsync(forBranch: branch, directory: repoDir, sandboxWritable: sandboxedRepo != nil) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let wtPath):
                    if within != nil,
                       let refusal = SandboxCaller.worktreeRefusal(branch: branch, path: wtPath, repository: repoDir) {
                        failAndRollback(refusal.message)
                        return
                    }
                    finishHeadless(wtPath)
                case .failure(let err):
                    rollbackWorker()
                    if let c = self.controlClients[clientFd], !c.closed {
                        self.replyControl(c, ipcFail(WorktreeCore.errorMessage(err)))
                    }
                }
            }
            return
        }

        finishHeadless(cwd.isEmpty ? cleanSourceDir : cwd)
    }

    /// - Parameters:
    ///   - sandboxNetwork: nil for what `[sandbox]` says.
    ///   - within: the sandbox it never exceeds.
    ///   - sandboxReadWrite, sandboxReadOnly: beside `[sandbox]` extra_rw and extra_ro.
    ///   - extraEnvironment: more of its environment, as `NAME=value`.
    func spawnHeadlessSession(
        paneId: String,
        cwd: String,
        command: [String]?,
        name: String,
        worktreeBranch: String?,
        headless: Bool = false,
        sandboxed: Bool,
        sandboxNetwork: Bool? = nil,
        within: PaneLaunch.SandboxState? = nil,
        sandboxReadWrite: [String] = [],
        sandboxReadOnly: [String] = [],
        extraEnvironment: [String] = []
    ) -> Result<Session, DaemonError> {
        let baseEnv: [String]
        if !windowEnv.isEmpty {
            baseEnv = windowEnv
        } else {
            baseEnv = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        }
        let home = daemonHomeDirectory()
        var effectiveMode = PaneLaunch.effectiveApprovalMode(
            configMode: approvalConfig.mode,
            sessionAutoApprove: sessionAutoApprove
        )
        var modeFilePath = windowApprovalModeFilePath ?? PaneLaunch.defaultApprovalModeFilePath(home: home)
        if windowClient == nil {
            let synced = syncWindowlessApprovalModeFile(effectiveMode: effectiveMode, modeFilePath: modeFilePath)
            effectiveMode = synced.mode
            modeFilePath = synced.modeFilePath
        }
        let shell = PaneLaunch.configuredShell(
            program: shellProgram,
            arguments: shellArgs,
            loginShell: PaneLaunch.defaultLoginShell(),
            home: home,
            log: DaemonLog.write
        )
        let plan = PaneLaunch.build(PaneLaunch.Request(
            paneID: paneId,
            shell: shell.path,
            shellArguments: shell.arguments,
            shellIntegration: shellIntegration,
            startDirectory: cwd.isEmpty ? PaneLaunch.configuredDirectory(defaultCwd, home: home) : cwd,
            homeDirectory: home,
            command: command,
            baseEnvironment: baseEnv,
            extraEnvironment: extraEnvironment,
            socketPath: config.controlSocketPath ?? "",
            termProgramVersion: windowTermProgramVersion,
            approvalMode: effectiveMode,
            approvalModeFilePath: modeFilePath,
            shimDirectoryPath: windowShimDirectoryPath ?? PaneLaunch.defaultShimDirectoryPath(home: home),
            sandbox: sandboxed ? PaneLaunch.SandboxRequest(
                config: sandboxConfig, allowNetwork: sandboxNetwork, daemonSocketPath: config.socketPath, within: within,
                extraReadWrite: sandboxReadWrite, extraReadOnly: sandboxReadOnly
            ) : nil
        ))

        var meta: [String: JSONValue] = plan.sandboxMeta
        meta["paneId"] = .string(paneId)
        meta["cwd"] = .string(plan.workingDirectory)
        if !name.isEmpty { meta["name"] = .string(name) }
        if let command, !command.isEmpty {
            meta["argv"] = .array(command.map { .string($0) })
            meta["command"] = .string(command.joined(separator: " "))
        }
        if let worktreeBranch, !worktreeBranch.isEmpty {
            meta["worktreeBranch"] = .string(worktreeBranch)
        }
        // Windows list it (session_opened, the attach snapshot) instead of reopening it in a tab.
        if headless { meta["headless"] = .bool(true) }

        var spawnReq = SpawnRequest(
            sessionId: paneId,
            program: plan.executable,
            args: plan.args,
            cwd: plan.workingDirectory,
            env: plan.environment,
            replaceEnv: true,
            cols: 80,
            rows: 24,
            meta: meta,
            argv0: plan.execName
        )

        do {
            try Self.rememberSandboxedCheckout(meta)
        } catch {
            return .failure(DaemonError(description: "\(error)"))
        }
        let started: (child: PtySpawn.Child, proxy: PaneProxy?)
        do {
            started = try startProgram(&spawnReq)
        } catch {
            return .failure(error)
        }

        let sessionId = sessions[paneId] == nil ? paneId : UUID().uuidString.lowercased()
        let session = registerSpawnedSession(id: sessionId, child: started.child, request: spawnReq)
        setProxy(started.proxy, of: session)
        // No window has a pane for it: its checks run here.
        session.paneless = true
        pushStateEvent([
            "kind": .string("session_opened"),
            "sessionId": .string(session.id),
            "paneId": .string(session.paneId),
            "meta": .object(session.meta),
        ])

        // Find repoRoot asynchronously and record it on session.meta.
        let dir = plan.workingDirectory
        findRepositoryRootAsync(from: dir) { [weak self] repo in
            guard let self, let repo, !repo.isEmpty, let s = self.sessions[sessionId] else { return }
            s.meta["repoRoot"] = .string(repo)
        }
        return .success(session)
    }

    // MARK: - worktree_* commands (async via kqueue)

    func handleWorktree(client: ControlClient, action: String, req: [String: JSONValue], callerPane: String?) {
        func invalid() { replyControl(client, ipcFail("Invalid arguments for command: \(action)")) }
        let directory: String
        // The folder git runs in for a sandboxed pane is its repository, not
        // where it says it is.
        let elsewhere = findSession(paneId: callerPane ?? "") ?? findSession(paneId: focusedPaneId)
        if client.restricted {
            guard let sandbox = sandboxedCaller(client)?.sandbox, let root = sandbox.workspace, sandbox.gitConfigProtected else {
                replyControl(client, ipcFail(SandboxCaller.worktreeListRefusal))
                return
            }
            directory = root
        } else if req["cwd"] == nil, let sandbox = elsewhere?.sandbox {
            guard let root = sandbox.workspace, sandbox.gitConfigProtected else {
                replyControl(client, ipcFail(SandboxCaller.focusedWorktreeRefusal))
                return
            }
            directory = root
        } else if let rawCwd = req["cwd"] {
            guard let s = rawCwd.stringValue, let valid = validatedDirectory(s) else { invalid(); return }
            directory = valid
        } else if let callerPane, !callerPane.isEmpty,
                  let s = findSession(paneId: callerPane), s.exit == nil, !s.currentCwd.isEmpty {
            directory = s.currentCwd
        } else if !focusedPaneId.isEmpty,
                  let s = findSession(paneId: focusedPaneId), s.exit == nil, !s.currentCwd.isEmpty {
            directory = s.currentCwd
        } else {
            replyControl(client, ipcFail(WorktreeCore.errorMessage(WorktreeError.notAGitRepository)))
            return
        }

        let clientFd = client.fd
        switch action {
        case "worktree_list":
            listWorktreesAsync(directory: directory) { [weak self] result in
                guard let self, let c = self.controlClients[clientFd], !c.closed else { return }
                switch result {
                case .success(let list):
                    let items: [JSONValue] = list.map { wt in
                        var o: [String: JSONValue] = [
                            "path": .string(wt.path),
                            "detached": .bool(wt.isDetached),
                            "locked": .bool(wt.isLocked),
                            "bare": .bool(wt.isBare),
                        ]
                        if let branch = wt.branch { o["branch"] = .string(branch) }
                        if let head = wt.head { o["head"] = .string(head) }
                        return .object(o)
                    }
                    self.replyControl(c, ipcOk(["worktrees": .array(items)]))
                case .failure(let err):
                    self.replyControl(c, ipcFail(WorktreeCore.errorMessage(err)))
                }
            }

        case "worktree_remove":
            guard let branch = req["worktree"]?.stringValue,
                  WorktreeCore.isValidBranchName(branch) else { invalid(); return }
            let force = req["force"]?.boolValue ?? false
            removeWorktreeAsync(forBranch: branch, directory: directory, force: force) { [weak self] result in
                guard let self, let c = self.controlClients[clientFd], !c.closed else { return }
                switch result {
                case .success:
                    self.replyControl(c, ipcOk())
                case .failure(let err):
                    self.replyControl(c, ipcFail(WorktreeCore.errorMessage(err)))
                }
            }

        case "worktree_prune":
            pruneWorktreesAsync(directory: directory) { [weak self] result in
                guard let self, let c = self.controlClients[clientFd], !c.closed else { return }
                switch result {
                case .success(let output):
                    self.replyControl(c, ipcOk(["text": .string(output)]))
                case .failure(let err):
                    self.replyControl(c, ipcFail(WorktreeCore.errorMessage(err)))
                }
            }

        default:
            invalid()
        }
    }
}

private func validatedDirectory(_ raw: String) -> String? {
    guard raw.hasPrefix("/") else { return nil }
    let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue else {
        return nil
    }
    return resolved
}
