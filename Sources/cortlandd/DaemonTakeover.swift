import CortlandCore
import CortlandDaemonProtocol
import CortlandTelemetryCore
import Darwin
import Foundation

// Live upgrade: `cortlandd --takeover` (cortland-linux docs/cortlandd.md, "Live
// Upgrade Handoff"; the frames are in CortlandDaemonProtocol/DaemonHandoff.swift).
//
// The new daemon connects to the old one on its socket and asks for everything.
// The old one sends each session's state, its PTY master (SCM_RIGHTS) and its
// replay, then the daemon-wide state: tasks, pending approvals (with the waiting
// hooks' connections), and the slots later features hand over (`proofs`,
// `queue`). Until the new daemon commits, the old one keeps serving as before,
// so a failure loses nothing. At the commit the old one lets go of its sockets
// and terminals, never signalling a program, answers at once, and only then
// does the slower work of ending (stopping checks, failing waiters, closing
// connections). No terminal is ever left without a master open in one daemon
// or the other, so no program gets a hangup.

/// What a takeover came to.
enum TakeoverResult: Equatable {
    /// Listening, with this many sessions adopted (0: no daemon was running).
    case listening(adopted: Int)
    /// A daemon of this same build is already running: nothing to do.
    case alreadyCurrent
}

/// The keys of HandoffState that later features fill (proofs, section 6; the
/// queue runner, section 7). A daemon that doesn't use one still carries it on.
let handoffSlotKeys = ["proofs", "queue"]

/// What the old daemon tells every connection it closes after a handoff.
let upgradingNotice = "cortlandd upgrading"

extension DaemonServer {
    private static let handoffTimeoutMs = 5000

    // MARK: - Old daemon: hand everything over

    func handleHandoffRequest(_ frame: DaemonFrame, from client: Client) {
        let fd = client.fd
        guard !handoffInProgress, !handedOff else {
            try? HandoffIO.writeFrame(fd, .begin, json: ["ok": .bool(false), "error": .string("handoff already in progress")])
            closeNow(client)
            return
        }
        handoffInProgress = true
        defer { handoffInProgress = false }
        let peerBuild = HandoffIO.json(frame)["buildId"]?.stringValue ?? "?"
        DaemonLog.write("starting handoff of \(sessions.count) sessions to build \(peerBuild)")
        unwatch(fd, EVFILT_READ)
        unwatch(fd, EVFILT_WRITE)

        let approvals: [ParkedApproval]
        do {
            if !client.outbox.isEmpty {
                var pending = Data()
                client.outbox.withUnsafeBytes { pending = Data($0) }
                client.outbox = ByteQueue()
                try HandoffIO.writeAll(fd, pending)
            }
            approvals = try sendHandoff(on: fd)
            let commit = try HandoffIO.readFrame(fd, timeoutMs: Self.handoffTimeoutMs)
            guard commit.type == HandoffFrame.commit.rawValue else { throw HandoffIOError("expected HandoffCommit") }
        } catch {
            DaemonLog.write("handoff aborted (\(error)); keeping \(sessions.count) sessions")
            closeNow(client)
            return
        }

        // The point of no return. Only what the new daemon needs before it can
        // serve happens before the answer.
        let handed = sessions.count
        // The new daemon starts with nobody's activity: a test run going on now has no known length.
        for session in sessions.values { endActivity(session) }
        releaseForHandoff(approvals: approvals)
        try? HandoffIO.writeFrame(fd, .ack, json: ["ok": .bool(true)], timeoutMs: 3000)
        DaemonLog.write("handed \(handed) sessions to build \(peerBuild); exiting (build \(Self.buildId))")
        closeNow(client)
        handedOff = true
        stopping = true
    }

    /// Sends every session, the daemon-wide state and the pending approvals.
    /// Returns the approvals whose connections went with it.
    private func sendHandoff(on fd: Int32) throws -> [ParkedApproval] {
        let ordered = sessions.values.sorted { $0.order < $1.order }
        try HandoffIO.writeFrame(fd, .begin, json: ["ok": .bool(true), "sessionCount": .number(Double(ordered.count))])
        for session in ordered {
            let live = session.exit == nil && session.master >= 0 && session.pid > 0
            let replay = session.replay.contents()
            try HandoffIO.writeFrame(fd, .session, json: handoffJSON(session, live: live, replayBytes: replay.count))
            if live { try HandoffIO.sendFds(fd, [session.master]) }
            for start in stride(from: 0, to: replay.count, by: DaemonProtocol.replayChunkSize) {
                let end = min(start + DaemonProtocol.replayChunkSize, replay.count)
                let chunk = Data(replay[(replay.startIndex + start)..<(replay.startIndex + end)])
                try HandoffIO.writeFrame(fd, DaemonFrame(type: HandoffFrame.replay.rawValue, payload: chunk))
            }
        }

        flushDirtyTasks()  // the new daemon may read tasks from their files
        queueSaveCheckWaits()
        let approvals = parkedApprovals.filter { controlClients[$0.clientFd].map { !$0.closed } == true }
        try HandoffIO.writeFrame(fd, .state, json: serializeHandoffState(approvals: approvals))
        for approval in approvals { try HandoffIO.sendFds(fd, [approval.clientFd]) }
        try HandoffIO.writeFrame(fd, DaemonFrame(type: HandoffFrame.end.rawValue))
        return approvals
    }

    private func handoffJSON(_ s: Session, live: Bool, replayBytes: Int) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "sessionId": .string(s.id),
            "pid": .number(Double(live ? s.pid : 0)),
            "exited": .bool(s.exit != nil),
            "exitCode": .number(Double(s.exit?.code ?? -1)),
            "spawnCwd": .string(s.spawnCwd),
            "lastCols": .number(Double(s.size.cols)),
            "lastRows": .number(Double(s.size.rows)),
            "lastPixelWidth": .number(Double(s.size.pixelWidth)),
            "lastPixelHeight": .number(Double(s.size.pixelHeight)),
            "replayCapacity": .number(Double(s.replay.capacity)),
            "replayBytes": .number(Double(replayBytes)),
            "replayDropped": .bool(s.replay.hasDropped),
            "totalOutputBytes": .number(Double(s.totalOutputBytes)),
            "initialPid": .number(Double(s.generation)),
            "fdCount": .number(live ? 1 : 0),
            "hasMasterFd": .bool(live),
            "hasPidFd": .bool(false),
        ]
        if let exit = s.exit { obj["exitedAgoMs"] = .number(Double(max(0, now() - exit.at))) }
        if !s.meta.isEmpty { obj["meta"] = .object(s.meta) }
        if s.paneless { obj["paneless"] = .bool(true) }
        var agent: [String: JSONValue] = [
            "state": .string(s.agentState.rawValue),
            "changedAtMs": .number(Double(s.agentStateChangedAtMs)),
            "hookAuthoritative": .bool(s.hookAuthoritative),
        ]
        if s.gated { agent["gated"] = .bool(true) }
        if s.staleHelper { agent["staleHelper"] = .bool(true) }
        if let telemetry = s.telemetry { agent["telemetry"] = .object(telemetry) }
        if let usage = s.telemetryUsage, let data = try? JSONEncoder().encode(usage),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data) { agent["telemetryUsage"] = value }
        if let logPath = s.logPath { agent["logPath"] = .string(logPath) }
        if let reported = s.reportedAgent { agent["agent"] = .string(reported) }
        // Typed and not sent, or mail typed in and not yet taken: the next
        // cortlandd holds the pane's mail from the start.
        let typedIn = pendingMailEnters.contains { $0.sessionId == s.id }
        if s.hasUnsentInput || typedIn { agent["inputDraft"] = .bool(true) }
        if s.mailLeftover != nil || typedIn { agent["mailLeftover"] = .bool(true) }
        if !s.refusedHosts.isEmpty { agent["refusedHosts"] = .object(s.refusedHosts.json) }
        obj["agentState"] = .object(agent)
        return obj
    }

    func serializeHandoffState(approvals: [ParkedApproval]) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [:]
        obj["tasks"] = .array(tasks.values.sorted { $0.created < $1.created }.compactMap { task in
            TaskBoard.encodeJSON(task).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        })
        obj["parentOf"] = .object(parentOf.mapValues { .string($0) })
        obj["childEvents"] = .object(childEvents.mapValues { .array($0.map { .object($0) }) })
        obj["evictedTasks"] = .array(evictedTasks.map { e in
            .object([
                "id": .string(e.id), "file": .string(e.file), "lead": .string(e.leadPane),
                "workerIds": .array(e.workerIds.map { .string($0) }),
                "workerPanes": .array(e.workerPanes.map { .string($0) }),
            ])
        })
        // A queue item's with its tag, as on Linux: a question waiting for its
        // lead's turn to end still waits for it afterwards.
        obj["outbox"] = .object(mailOutbox.mapValues { .array($0.map { m in
            guard m.tag.isQueue else { return .string(m.envelope) }
            return .object(["envelope": .string(m.envelope), "root": .string(m.tag.root), "item": .string(m.tag.item),
                            "kind": .string(m.tag.kind), "stamp": .string(m.tag.stamp)])
        }) })
        if !windowEnv.isEmpty { obj["windowEnv"] = .array(windowEnv.map { .string($0) }) }
        if let v = windowTermProgramVersion { obj["windowTermProgramVersion"] = .string(v) }
        if let v = windowApprovalModeFilePath { obj["windowApprovalModeFilePath"] = .string(v) }
        if let v = windowShimDirectoryPath { obj["windowShimDirectoryPath"] = .string(v) }
        if !focusedPaneId.isEmpty { obj["focusedPaneId"] = .string(focusedPaneId) }
        if !tabTitles.isEmpty { obj["tabTitles"] = .object(tabTitles.mapValues { .string($0) }) }
        if !lastAgentEventByPane.isEmpty { obj["lastAgentEvents"] = .object(lastAgentEventByPane.mapValues { .object($0) }) }
        obj["sessionAutoApprove"] = .bool(sessionAutoApprove)
        obj["sessionApprovals"] = .object(sessionApprovals.mapValues { grants in
            .object([
                "sessionWide": .bool(grants.sessionWide),
                "files": .array(grants.files.sorted().map { .string($0) }),
                "folders": .array(grants.folders.map { .string($0) }),
            ])
        })
        obj["nextApprovalId"] = .number(Double(nextApprovalId))
        // Each one's connection follows the frame, in this order.
        obj["approvals"] = .array(approvals.map { a in
            var o: [String: JSONValue] = [
                "id": .number(Double(a.id)), "paneId": .string(a.paneId), "path": .string(a.path),
                "old": .string(a.oldText), "new": .string(a.newText),
                "requestedAt": .number(Double(a.requestedAtMs)), "alwaysAsk": .bool(a.alwaysAsk),
                "peerPid": .number(Double(controlClients[a.clientFd]?.peerPid ?? 0)),
            ]
            if let reason = a.reason {
                o["reason"] = .string(reason.code)
                if let project = reason.projectName { o["project"] = .string(project) }
            }
            return .object(o)
        })
        // What panes on no task sent: the new cortlandd keeps them until their next turn.
        handoffSlots["proofs"] = paneProofs.isEmpty ? nil : paneProofsJSON()
        handoffSlots["queue"] = queueHandoffJSON()
        obj["risk"] = riskHandoffJSON()
        for key in handoffSlotKeys { if let slot = handoffSlots[key] { obj[key] = slot } }
        return obj
    }

    /// At the commit: the new daemon has every terminal and waiting hook, so this
    /// one lets go of them (closing its copies, signalling nothing) and of the
    /// socket paths and lock the new one binds as soon as it is answered.
    private func releaseForHandoff(approvals: [ParkedApproval]) {
        if listenFd >= 0 {
            close(listenFd)
            listenFd = -1
            unlink(config.socketPath)
        }
        if controlListenFd >= 0 {
            close(controlListenFd)
            controlListenFd = -1
            if let path = config.controlSocketPath, !path.isEmpty { unlink(path) }
        }
        if lockFd >= 0 {
            close(lockFd)
            lockFd = -1
        }
        // Not answered: the new daemon answers them.
        for approval in approvals {
            guard let control = controlClients[approval.clientFd] else { continue }
            control.closed = true
            controlClients[approval.clientFd] = nil
            close(control.fd)
        }
        parkedApprovals.removeAll()
        for session in sessions.values {
            if session.master >= 0 { close(session.master) }
            // The new daemon opens it at the same port.
            closeProxy(session)
            session.master = -1
            session.pid = 0
            session.client = nil
        }
        sessions.removeAll()
    }

    /// After the answer: what's left of ending, none of which the new daemon waits for.
    func finishHandoff() {
        headlessChecksModel?.stopAll("cortlandd upgrading")
        failPendingForwards(error: "cortlandd upgrading", noWindow: false)
        // Waiters and event streams belong to this process's connections: they
        // ask again, of the new daemon.
        for control in Array(controlClients.values) {
            if !control.replied { replyControl(control, ipcFail(upgradingNotice)) }
            closeControlNow(control)
        }
        statusWaiters.removeAll()
        outputWaiters.removeAll()
        childWaiters.removeAll()
        pendingPaneRuns.removeAll()
        cancelAllGitJobs()
        // Panes and the window are told why, with what output they had still
        // to get, so they attach to the new daemon rather than ending.
        let notice = (try? DaemonMessage.error(upgradingNotice).encoded()) ?? Data()
        let windowNotice = (try? DaemonMessage.stateEvent(["kind": .string("upgrading")]).encoded()) ?? Data()
        for client in Array(clients.values) {
            if !client.gone {
                var pending = Data()
                client.outbox.withUnsafeBytes { pending = Data($0) }
                pending.append(client.isWindowClient ? windowNotice : notice)
                try? HandoffIO.writeAll(client.fd, pending, timeoutMs: 100)
            }
            client.closed = true
            close(client.fd)
        }
        clients.removeAll()
        windowClient = nil
        let deadline = now() + 2500
        while !dying.isEmpty, now() < deadline {
            usleep(10_000)
            reapDying()
        }
        background.publishing.wait()
    }

    // MARK: - New daemon: take everything over

    private struct StagedSession {
        var json: [String: JSONValue]
        var master: Int32 = -1
        var replay = Data()
    }

    /// `--takeover`: adopts every session of the daemon on the socket, then
    /// listens in its place. With none there, just listens. Throws, leaving the
    /// old daemon serving everything, when the handoff fails before its commit.
    func takeoverAndListen() throws -> TakeoverResult {
        try checkSocketPath()
        let path = config.socketPath
        let fd: Int32
        do {
            fd = try DaemonSocket.connect(path)
        } catch DaemonConnectError.system(let err) where err == ENOENT || err == ECONNREFUSED {
            try listen()
            return .listening(adopted: 0)
        }
        defer { close(fd) }
        setNonBlockingCloseOnExec(fd)

        var staged: [StagedSession] = []
        var state: [String: JSONValue] = [:]
        var approvalFds: [Int32] = []
        let tempPath = ((path as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(".takeover-\(getpid()).sock")
        var tempFd: Int32 = -1
        func dropStaged() {
            for s in staged where s.master >= 0 { close(s.master) }
            approvalFds.forEach { close($0) }
            if tempFd >= 0 {
                close(tempFd)
                unlink(tempPath)
            }
        }

        do {
            try HandoffIO.writeFrame(fd, DaemonMessage.hello(version: DaemonProtocol.protocolVersion).frame)
            guard case .helloAck(let ack) = try DaemonMessage(frame: try HandoffIO.readFrame(fd, timeoutMs: 3000)) else {
                throw HandoffIOError("did not receive HelloAck")
            }
            guard ack.ok, ack.serverVersion >= 2 else {
                throw HandoffIOError("cannot take over cortlandd v\(ack.serverVersion) (\(ack.error ?? "no handoff support"))")
            }
            if ack.text == Self.buildId {
                DaemonLog.write("takeover not needed: \(path) already runs build \(Self.buildId)")
                return .alreadyCurrent
            }
            DaemonLog.write("requesting handoff from build \(ack.text) -> \(Self.buildId) on \(path)")
            try HandoffIO.writeFrame(fd, .request, json: ["buildId": .string(Self.buildId)])

            let begin = try HandoffIO.readFrame(fd)
            guard begin.type == HandoffFrame.begin.rawValue else { throw HandoffIOError("did not receive HandoffBegin") }
            let beginJSON = HandoffIO.json(begin)
            guard beginJSON["ok"]?.boolValue == true else {
                throw HandoffIOError(beginJSON["error"]?.stringValue ?? "handoff refused")
            }
            for index in 0..<max(0, beginJSON["sessionCount"]?.intValue ?? 0) {
                let frame = try HandoffIO.readFrame(fd)
                guard frame.type == HandoffFrame.session.rawValue else { throw HandoffIOError("expected HandoffSession #\(index)") }
                var session = StagedSession(json: HandoffIO.json(frame))
                guard !(session.json["sessionId"]?.stringValue ?? "").isEmpty else {
                    throw HandoffIOError("HandoffSession #\(index) has no sessionId")
                }
                let fdCount = session.json["fdCount"]?.intValue ?? 0
                if fdCount > 0 {
                    var fds = try HandoffIO.receiveFds(fd, count: fdCount)
                    if session.json["hasMasterFd"]?.boolValue == true { session.master = fds.removeFirst() }
                    fds.forEach { close($0) }  // a pidfd, from a daemon that has them
                }
                staged.append(session)
                let replayBytes = max(0, session.json["replayBytes"]?.intValue ?? 0)
                while staged[staged.count - 1].replay.count < replayBytes {
                    let chunk = try HandoffIO.readFrame(fd)
                    guard chunk.type == HandoffFrame.replay.rawValue else { throw HandoffIOError("expected HandoffReplay") }
                    staged[staged.count - 1].replay.append(chunk.payload)
                }
            }
            var next = try HandoffIO.readFrame(fd)
            if next.type == HandoffFrame.state.rawValue {
                state = HandoffIO.json(next)
                for _ in state["approvals"]?.arrayValue ?? [] {
                    approvalFds += try HandoffIO.receiveFds(fd, count: 1)
                }
                next = try HandoffIO.readFrame(fd)
            }
            guard next.type == HandoffFrame.end.rawValue else { throw HandoffIOError("did not receive HandoffEnd") }

            // Bound before the commit, so a failure to bind is found while the
            // old daemon still has every session.
            unlink(tempPath)
            tempFd = try bindListener(at: tempPath)

            try HandoffIO.writeFrame(fd, DaemonFrame(type: HandoffFrame.commit.rawValue))
            let ackFrame = try HandoffIO.readFrame(fd)
            guard ackFrame.type == HandoffFrame.ack.rawValue else { throw HandoffIOError("did not receive HandoffAck") }
            let ackJSON = HandoffIO.json(ackFrame)
            guard ackJSON["ok"]?.boolValue == true else {
                throw HandoffIOError(ackJSON["error"]?.stringValue ?? "HandoffCommit refused")
            }
        } catch {
            dropStaged()
            DaemonLog.write("takeover failed: \(error)")
            throw DaemonError(description: "takeover failed: \(error)")
        }

        // From here the sessions are this daemon's, whatever happens.
        if (try? takeLock(path + ".lock")) == nil {
            DaemonLog.write("takeover: could not take \(path).lock; serving the adopted sessions anyway")
        }
        var listening = tempFd
        tempFd = -1
        if rename(tempPath, path) != 0 {
            DaemonLog.write("takeover: rename onto \(path) failed: \(describe(errno))")
            close(listening)
            unlink(tempPath)
            unlink(path)
            listening = (try? bindListener(at: path)) ?? -1
        }
        if listening >= 0 {
            finishListening(listening)
        } else {
            DaemonLog.write("takeover: cannot listen on \(path); the adopted sessions keep running")
        }

        for session in staged { adopt(session) }
        applyHandoffState(state, approvalFds: approvalFds)
        reloadOpenTasksFromSessions()
        DaemonLog.write("takeover complete: adopted \(staged.count) sessions on \(path)")
        return .listening(adopted: staged.count)
    }

    private func adopt(_ staged: StagedSession) {
        let j = staged.json
        func int(_ key: String, _ fallback: Int) -> Int { j[key]?.intValue ?? fallback }
        let id = j["sessionId"]?.stringValue ?? ""
        let pid = pid_t(int("pid", 0))
        var exited = j["exited"]?.boolValue ?? false
        let live = !exited && staged.master >= 0 && pid > 0
        if !live, staged.master >= 0 { close(staged.master) }
        if !exited && !live { exited = true }

        let capacity = max(0, int("replayCapacity", config.replayBytes))
        let replay = ReplayRing(capacity: capacity, restoring: staged.replay,
                                dropped: j["replayDropped"]?.boolValue ?? false)
        let session = Session(
            adopting: id, order: nextOrder, spawnCwd: j["spawnCwd"]?.stringValue ?? "",
            pid: live ? pid : 0, master: live ? staged.master : -1,
            generation: int("initialPid", Int(pid)),
            size: TerminalSize(cols: max(1, int("lastCols", 80)), rows: max(1, int("lastRows", 24)),
                               pixelWidth: max(0, int("lastPixelWidth", 0)), pixelHeight: max(0, int("lastPixelHeight", 0))),
            meta: j["meta"]?.objectValue ?? [:], replay: replay
        )
        nextOrder += 1
        session.totalOutputBytes = max(int("totalOutputBytes", 0), staged.replay.count)
        session.pasteMode.feed(staged.replay)
        // An older daemon doesn't say; meta.headless is nearly the same.
        session.paneless = j["paneless"]?.boolValue ?? (session.meta["headless"]?.boolValue ?? false)
        if let agent = j["agentState"]?.objectValue {
            session.agentState = agent["state"]?.stringValue.flatMap(AgentState.init(rawValue:)) ?? .idle
            if let at = agent["changedAtMs"]?.intValue { session.agentStateChangedAtMs = Int64(at) }
            session.hookAuthoritative = agent["hookAuthoritative"]?.boolValue ?? false
            session.gated = agent["gated"]?.boolValue ?? false
            session.staleHelper = agent["staleHelper"]?.boolValue ?? false
            session.telemetry = agent["telemetry"]?.objectValue
            if let usage = agent["telemetryUsage"], let data = try? JSONEncoder().encode(usage) {
                session.telemetryUsage = try? JSONDecoder().decode(TranscriptUsage.self, from: data)
            }
            session.logPath = agent["logPath"]?.stringValue
            session.reportedAgent = agent["agent"]?.stringValue
            if agent["inputDraft"]?.boolValue == true { session.typedInput.markUnknown() }
            // What reached the box since isn't known: Cortland never presses Enter on it.
            if agent["mailLeftover"]?.boolValue == true { session.mailLeftover = MailLeftover(touched: true) }
            session.refusedHosts = RefusedHosts(json: agent["refusedHosts"]?.objectValue ?? [:])
            // What this turn has seen so far isn't known: only a network error on
            // its screen can say a refusal stopped it.
            session.networkTurn.restart(received: true)
        }
        if exited {
            if session.agentState == .working { session.agentState = .idle }
            session.exit = (Int32(int("exitCode", -1)), now() - max(0, int("exitedAgoMs", 0)))
        }
        sessions[id] = session
        // It runs already. A window notes it too, from the session's meta.
        do { try Self.rememberSandboxedCheckout(session.meta) } catch { DaemonLog.write("\(error)") }
        guard live else { return }
        // Where its profile lets it go. Without it, it reaches nothing: never more.
        do {
            setProxy(try openProxy(session.meta)?.proxy, of: session)
        } catch {
            DaemonLog.write("pane \(session.paneId) is offline: \(error)")
        }
        setNonBlockingCloseOnExec(session.master)
        watch(session.master, EVFILT_READ)
        // Not this daemon's child: kqueue still says when it exits, and the
        // exit code reads as -1 (no waitpid), as on Linux.
        if !watchProcessExit(pid) { unreaped.insert(pid) }
    }

    func applyHandoffState(_ state: [String: JSONValue], approvalFds: [Int32]) {
        for value in state["tasks"]?.arrayValue ?? [] {
            guard let data = try? JSONEncoder().encode(value), let task = TaskBoard.decodeJSON(data),
                  TaskBoard.isTaskID(task.id) else { continue }
            tasks[task.id] = task
            // The one before ran its proofs' commands; they ended with it.
            abandonProofRuns(task.id)
        }
        for (k, v) in state["parentOf"]?.objectValue ?? [:] {
            if let v = v.stringValue, !k.isEmpty, !v.isEmpty { parentOf[k] = v }
        }
        for (pane, events) in state["childEvents"]?.objectValue ?? [:] {
            let list = (events.arrayValue ?? []).compactMap(\.objectValue)
            if !list.isEmpty { childEvents[pane] = list }
        }
        for value in state["evictedTasks"]?.arrayValue ?? [] {
            guard let o = value.objectValue, let id = o["id"]?.stringValue, TaskBoard.isTaskID(id), tasks[id] == nil else { continue }
            func strings(_ key: String) -> [String] { (o[key]?.arrayValue ?? []).compactMap(\.stringValue) }
            evictedTasks.append(EvictedTask(id: id, file: o["file"]?.stringValue ?? "", leadPane: o["lead"]?.stringValue ?? "",
                                            workerIds: strings("workerIds"), workerPanes: strings("workerPanes")))
        }
        for (pane, mails) in state["outbox"]?.objectValue ?? [:] {
            let list = (mails.arrayValue ?? []).compactMap { mail -> OutMail? in
                if let envelope = mail.stringValue { return OutMail(envelope: envelope) }
                guard let o = mail.objectValue, let envelope = o["envelope"]?.stringValue else { return nil }
                func text(_ key: String) -> String { o[key]?.stringValue ?? "" }
                return OutMail(envelope: envelope, tag: MailTag(root: text("root"), item: text("item"), kind: text("kind"),
                                                                stamp: text("stamp")))
            }
            if !list.isEmpty { mailOutbox[pane] = list }
        }
        if let env = state["windowEnv"]?.arrayValue { windowEnv = env.compactMap(\.stringValue) }
        windowTermProgramVersion = state["windowTermProgramVersion"]?.stringValue ?? windowTermProgramVersion
        windowApprovalModeFilePath = state["windowApprovalModeFilePath"]?.stringValue ?? windowApprovalModeFilePath
        windowShimDirectoryPath = state["windowShimDirectoryPath"]?.stringValue ?? windowShimDirectoryPath
        if let focused = state["focusedPaneId"]?.stringValue { focusedPaneId = focused }
        for (tab, title) in state["tabTitles"]?.objectValue ?? [:] { if let title = title.stringValue { tabTitles[tab] = title } }
        for (pane, event) in state["lastAgentEvents"]?.objectValue ?? [:] {
            if let event = event.objectValue { lastAgentEventByPane[pane] = event }
        }
        sessionAutoApprove = state["sessionAutoApprove"]?.boolValue ?? sessionAutoApprove
        for (pane, value) in state["sessionApprovals"]?.objectValue ?? [:] {
            guard let o = value.objectValue else { continue }
            var grants = SessionApprovals()
            grants.sessionWide = o["sessionWide"]?.boolValue ?? false
            for file in (o["files"]?.arrayValue ?? []).compactMap(\.stringValue) { grants.record(.file, path: file) }
            // A folder grant is recorded from a path in it.
            for folder in (o["folders"]?.arrayValue ?? []).compactMap(\.stringValue) {
                grants.record(.folder, path: (folder as NSString).appendingPathComponent("_"))
            }
            sessionApprovals[pane] = grants
        }
        restoreRisk(state["risk"]?.objectValue ?? [:])
        nextApprovalId = max(nextApprovalId, state["nextApprovalId"]?.intValue ?? 1)

        // The hooks waiting on approvals: their connections are this daemon's now.
        let approvals = state["approvals"]?.arrayValue ?? []
        for (index, fd) in approvalFds.enumerated() {
            guard index < approvals.count, let o = approvals[index].objectValue, let id = o["id"]?.intValue else {
                close(fd)
                continue
            }
            setNonBlockingCloseOnExec(fd)
            var noSigpipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
            let control = controlClient(fd: fd, peerPid: pid_t(o["peerPid"]?.intValue ?? 0), deadlineAt: now())
            control.mode = .parkedApproval(id: id)
            controlClients[fd] = control
            watch(fd, EVFILT_READ)
            let entry = ParkedApproval(
                id: id, paneId: o["paneId"]?.stringValue ?? "", path: o["path"]?.stringValue ?? "",
                oldText: o["old"]?.stringValue ?? "", newText: o["new"]?.stringValue ?? "",
                requestedAtMs: Int64(o["requestedAt"]?.intValue ?? 0), alwaysAsk: o["alwaysAsk"]?.boolValue ?? false,
                reason: ApprovalPolicy.AskReason(code: o["reason"]?.stringValue, projectName: o["project"]?.stringValue),
                clientFd: fd
            )
            parkedApprovals.append(entry)
            nextApprovalId = max(nextApprovalId, id + 1)
            if let session = findSession(paneId: entry.paneId) { session.parkedApprovalCount += 1 }
        }
        for key in handoffSlotKeys { if let slot = state[key] { handoffSlots[key] = slot } }
        adoptPaneProofs(handoffSlots["proofs"])
        adoptQueueHandoff(handoffSlots["queue"])
    }
}
