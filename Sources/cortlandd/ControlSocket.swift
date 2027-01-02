import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import CortlandIPCCore
import CortlandTelemetryCore
import Darwin
import Foundation
import TOMLKit

// MARK: - Control socket types

final class ControlClient {
    enum Mode {
        case readingRequest(deadlineAt: Int)
        case awaitingReply
        case streamingEvents(paneFilter: String?, typeFilter: String?)
        case parkedApproval(id: Int)
    }

    let fd: Int32
    let peerPid: pid_t
    /// The pane it came from and what that lets it do, found as it connected:
    /// by the time it's answered, its process may have ended.
    let callerPane: String?
    let standing: SandboxCaller.Standing
    var inbuf = Data()
    var outbox = ByteQueue()
    var mode: Mode
    var closing = false
    var closed = false
    var replied = false

    var restricted: Bool { standing != .unrestricted }

    init(fd: Int32, peerPid: pid_t, callerPane: String?, standing: SandboxCaller.Standing, deadlineAt: Int) {
        self.fd = fd
        self.peerPid = peerPid
        self.callerPane = callerPane
        self.standing = standing
        self.mode = .readingRequest(deadlineAt: deadlineAt)
    }
}

struct StatusWaiter {
    let clientFd: Int32
    let sessionId: String
    let targetState: AgentState
    let deadlineAt: Int
}

struct PendingPaneRun {
    let clientFd: Int32
    let sessionId: String
    let sendEnterAt: Int
}

struct PendingForward {
    let clientFd: Int32
    var onResponse: (([String: JSONValue]) -> Void)? = nil
}

struct ParkedApproval {
    let id: Int
    let paneId: String
    let path: String
    let oldText: String
    let newText: String
    let requestedAtMs: Int64
    let alwaysAsk: Bool
    /// Nil when an older cortlandd parked it and handed it over.
    let reason: ApprovalPolicy.AskReason?
    let clientFd: Int32

    func toApprovalListJSON(contextLines: Int) -> [String: JSONValue] {
        let diff = TextDiff.diff(old: oldText, new: newText, context: contextLines)
        let lines: [JSONValue] = diff.lines.map { line in
            .object([
                "kind": .string(line.kind),
                "text": .string(line.text),
                "old_line": .number(Double(line.oldLine)),
                "new_line": .number(Double(line.newLine)),
            ])
        }
        let nsPath = path as NSString
        let name = nsPath.lastPathComponent
        let dir = shortenHome(nsPath.deletingLastPathComponent)
        var card: [String: JSONValue] = [
            "id": .number(Double(id)),
            "path": .string(path),
            "name": .string(name),
            "directory": .string(dir),
            "is_new": .bool(oldText.isEmpty),
            "added": .number(Double(diff.added)),
            "removed": .number(Double(diff.removed)),
            "lines": .array(lines),
            "always_ask": .bool(alwaysAsk),
            "requested_at": .string(isoTimestamp(ms: requestedAtMs)),
        ]
        if !paneId.isEmpty {
            card["pane_id"] = .string(paneId)
        }
        return card
    }

    /// Lightweight snapshot for the window: omits computed `lines`/`added`/`removed`
    /// so `cortlandd` never runs diffing on its kqueue loop for window sync.
    /// When `includeBodies` is false (because encoded JSON would exceed the frame
    /// limit), `old` and `new` are sent empty with `truncated: true`.
    func toSnapshotJSON(includeBodies: Bool) -> [String: JSONValue] {
        let nsPath = path as NSString
        var obj: [String: JSONValue] = [
            "id": .number(Double(id)),
            "paneId": .string(paneId),
            "path": .string(path),
            "old": .string(includeBodies ? oldText : ""),
            "new": .string(includeBodies ? newText : ""),
            "name": .string(nsPath.lastPathComponent),
            "directory": .string(shortenHome(nsPath.deletingLastPathComponent)),
            "isNew": .bool(oldText.isEmpty),
            "alwaysAsk": .bool(alwaysAsk),
            "requestedAt": .number(Double(requestedAtMs)),
        ]
        if let reason {
            obj["reason"] = .string(reason.code)
            if let project = reason.projectName { obj["project"] = .string(project) }
        }
        if !includeBodies {
            obj["truncated"] = .bool(true)
        }
        return obj
    }
}

// MARK: - DaemonServer Step 2a extension

extension DaemonServer {
    private static let maxControlRequestBytes = 16 * 1024 * 1024
    private static let controlRequestTimeoutMs = 10_000
    private static let maxEventSubscribers = 64
    private static let maxStreamOutbox = 4 * 1024 * 1024
    private static let paneRunEnterDelayMs = 150
    private static let hangupCheckIntervalMs = 200

    // MARK: - Control socket lifecycle

    func startControlSocket(at path: String) {
        guard path.utf8.count <= DaemonSocket.maxPathBytes else {
            DaemonLog.write("control socket path too long: \(path)")
            return
        }
        if DaemonSocket.isControlSocketAlive(path) {
            DaemonLog.write("control socket \(path) already has a live listener; not taking over")
            return
        }
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try ensurePrivateDirectory(dir)
        } catch {
            DaemonLog.write("control socket directory error: \(error)")
            return
        }

        var st = stat()
        if lstat(path, &st) == 0 {
            guard st.st_mode & S_IFMT == S_IFSOCK else {
                DaemonLog.write("refusing to replace \(path): not a socket")
                return
            }
            unlink(path)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            DaemonLog.write("control socket() failed: \(describe(errno))")
            return
        }
        setNonBlockingCloseOnExec(fd)
        let mask = umask(0o077)
        let bound = DaemonSocket.withAddress(path) { bind(fd, $0, $1) }
        let bindErr = errno
        umask(mask)
        guard bound == 0 else {
            DaemonLog.write("control bind(\(path)) failed: \(describe(bindErr))")
            close(fd)
            return
        }
        chmod(path, 0o600)
        guard Darwin.listen(fd, 64) == 0 else {
            DaemonLog.write("control listen() failed: \(describe(errno))")
            close(fd)
            unlink(path)
            return
        }
        controlListenFd = fd
        watch(fd, EVFILT_READ)
        DaemonLog.write("control socket listening on \(path)")
    }

    func stopControlSocket() {
        // SAFETY: never accept parked approvals on daemon exit.
        let parked = parkedApprovals
        parkedApprovals.removeAll()
        for entry in parked {
            if let client = controlClients[entry.clientFd], !client.closed {
                replyControl(client, ["ok": .bool(true), "accepted": .bool(false)])
            }
        }
        failPendingForwards(error: "No window attached", noWindow: true)
        statusWaiters.removeAll()
        pendingPaneRuns.removeAll()
        for client in Array(controlClients.values) {
            closeControlNow(client)
        }
        if controlListenFd >= 0 {
            if let path = config.controlSocketPath, !path.isEmpty {
                unlink(path)
            }
            close(controlListenFd)
            controlListenFd = -1
        }
    }

    // MARK: - Config loading

    func loadConfig(from explicitPath: String?) {
        let path: String
        if let explicitPath, !explicitPath.isEmpty {
            path = explicitPath
        } else if let loadedConfigPath, !loadedConfigPath.isEmpty {
            path = loadedConfigPath
        } else {
            path = (NSHomeDirectory() as NSString).appendingPathComponent(".config/cortland/config.toml")
        }
        loadedConfigPath = path
        // SAFETY: always start from strict "ask" defaults so an unreadable or
        // unparseable config file can never leave cortlandd more permissive than Ask.
        approvalConfig = ApprovalConfig(mode: "ask")
        telemetryRates = TelemetryRates.defaults
        shellProgram = ""
        shellArgs = []
        shellIntegration = true
        defaultCwd = "~"
        diffContextLines = 3
        headlessWorkers = false
        queueEnabled = true
        queueSettings = QueueSettings()
        verifyConfig = nil
        sandboxConfig = SandboxConfig()
        var heavyChecks = 1
        var checkWait = "1h"
        var alarm = true
        defer {
            risk.setEnabled(alarm)
            headlessChecksModel?.reloadAll()
            gateConfigure(heavyChecks: heavyChecks, checkWait: checkWait)
            queueConfigChanged()
            // The line that would allow each may be another now.
            for session in sessions.values where !session.refusedHosts.isEmpty { refusedHostsChanged(session) }
        }

        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let table = try? TOMLTable(string: text) else {
            // No file means the defaults; one that can't be read may say to
            // keep finished runs, so QueueSettings() keeps them.
            var st = stat()
            if lstat(path, &st) != 0, errno == ENOENT { queueSettings = QueueSettings(table: TOMLTable()) }
            return
        }
        queueSettings = QueueSettings(table: table["queue"]?.table ?? TOMLTable())
        if let approvalTable = table["approval"]?.table {
            if let mode = approvalTable["mode"]?.string {
                approvalConfig.mode = mode
            }
            if let arr = approvalTable["auto_allow"]?.array {
                approvalConfig.autoAllow = arr.compactMap(\.string)
            }
            if let arr = approvalTable["always_ask"]?.array {
                approvalConfig.alwaysAsk = arr.compactMap(\.string)
            }
            if let wt = approvalTable["worktree_auto_approve"]?.bool {
                approvalConfig.worktreeAutoApprove = wt
            }
        }
        if let shell = table["shell"]?.table {
            if let program = shell["program"]?.string { shellProgram = program }
            if let args = shell["args"]?.array { shellArgs = args.compactMap(\.string) }
            if let cwd = shell["default_cwd"]?.string { defaultCwd = cwd }
            if let on = shell["integration"]?.bool { shellIntegration = on }
        }
        if let lines = table["diff"]?.table?["context_lines"]?.int { diffContextLines = lines }
        if let headless = table["tasks"]?.table?["headless_workers"]?.bool {
            headlessWorkers = headless
        }
        if let on = table["alarm"]?.table?["enabled"]?.bool { alarm = on }
        if let queue = table["queue"]?.table {
            if let on = queue["enabled"]?.bool { queueEnabled = on }
            if let n = queue["heavy_checks"]?.int { heavyChecks = min(max(n, 1), 16) }
            if let wait = queue["check_wait"] {
                checkWait = wait.string ?? wait.int.map(String.init) ?? wait.bool.map { $0 ? "1h" : "off" } ?? checkWait
            }
        }
        if let verify = table["verify"]?.table {
            verifyConfig = try? TOMLDecoder().decode(VerifyConfig.self, from: verify)
        }
        if let sandbox = table["sandbox"]?.table {
            sandboxConfig = (try? TOMLDecoder().decode(SandboxConfig.self, from: sandbox)) ?? SandboxConfig()
        }
        if let telemetryTable = table["telemetry"]?.table,
           let ratesTable = telemetryTable["rates"]?.table {
            for (modelKey, value) in ratesTable {
                guard let rateTable = value.table else { continue }
                let input = rateTable["input"]?.double ?? Double(rateTable["input"]?.int ?? 0)
                let output = rateTable["output"]?.double ?? Double(rateTable["output"]?.int ?? 0)
                let cacheRead: Double?
                if let cr = rateTable["cache_read"]?.double {
                    cacheRead = cr
                } else if let cr = rateTable["cache_read"]?.int {
                    cacheRead = Double(cr)
                } else {
                    cacheRead = nil
                }
                telemetryRates[modelKey] = TelemetryRate(inputPerMTok: input, outputPerMTok: output, cacheReadPerMTok: cacheRead)
            }
        }
    }

    // MARK: - Control socket I/O

    func acceptControlClients() {
        while controlListenFd >= 0 {
            let fd = accept(controlListenFd, nil, nil)
            if fd < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            guard DaemonSocket.peerIsSameUser(fd) else {
                DaemonLog.write("refused control connection from another user")
                close(fd)
                continue
            }
            setNonBlockingCloseOnExec(fd)
            var noSigpipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
            let client = controlClient(fd: fd, peerPid: Self.peerPid(of: fd), deadlineAt: now() + Self.controlRequestTimeoutMs)
            controlClients[fd] = client
            watch(fd, EVFILT_READ)
        }
    }

    /// The process at the other end; 0 when it can't be told.
    static func peerPid(of fd: Int32) -> pid_t {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 ? pid : 0
    }

    func readControl(_ client: ControlClient) {
        while !client.closed {
            let n = Darwin.read(client.fd, &readBuffer, readBuffer.count)
            if n > 0 {
                switch client.mode {
                case .readingRequest:
                    let chunk = readBuffer[..<n]
                    if let nlIndex = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                        let takeCount = nlIndex - chunk.startIndex
                        if client.inbuf.count + takeCount > Self.maxControlRequestBytes {
                            replyControl(client, ipcFail("Request exceeds maximum size of \(Self.maxControlRequestBytes) bytes"))
                            return
                        }
                        client.inbuf.append(contentsOf: chunk[..<nlIndex])
                        let line = client.inbuf
                        client.inbuf = Data()
                        client.mode = .awaitingReply
                        handleControlRequest(client, line: line)
                        return
                    }
                    if client.inbuf.count + n > Self.maxControlRequestBytes {
                        replyControl(client, ipcFail("Request exceeds maximum size of \(Self.maxControlRequestBytes) bytes"))
                        return
                    }
                    client.inbuf.append(contentsOf: chunk)
                case .streamingEvents, .awaitingReply, .parkedApproval:
                    // Ignore any trailing bytes after the request line.
                    continue
                }
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { return }
            // EOF or error.
            switch client.mode {
            case .readingRequest:
                if client.inbuf.isEmpty {
                    closeControlNow(client)
                } else {
                    let line = client.inbuf
                    client.inbuf = Data()
                    client.mode = .awaitingReply
                    unwatch(client.fd, EVFILT_READ)
                    handleControlRequest(client, line: line)
                }
            case .streamingEvents:
                closeControlNow(client)
            case .parkedApproval(let id):
                if isPeerHungUp(client.fd) {
                    withdrawApproval(id: id)
                    closeControlNow(client)
                } else {
                    // Client half-closed write side (SHUT_WR) but is still waiting for the reply.
                    unwatch(client.fd, EVFILT_READ)
                }
            case .awaitingReply:
                unwatch(client.fd, EVFILT_READ)
            }
            return
        }
    }

    func flushControl(_ client: ControlClient) {
        guard !client.closed else { return }
        let error = writeQueue(&client.outbox, to: client.fd)
        if let error, error != EAGAIN {
            if case .parkedApproval(let id) = client.mode {
                withdrawApproval(id: id)
            }
            closeControlNow(client)
            return
        }
        if client.closing, client.outbox.isEmpty {
            closeControlNow(client)
        }
    }

    func replyControl(_ client: ControlClient, _ object: [String: JSONValue]) {
        guard !client.closed, !client.replied else { return }
        client.replied = true
        client.closing = true
        unwatch(client.fd, EVFILT_READ)
        guard var data = encodeCompactJSON(object) else {
            client.outbox.append(Data("{\"ok\":false}\n".utf8))
            flushControl(client)
            return
        }
        data.append(UInt8(ascii: "\n"))
        let wasEmpty = client.outbox.isEmpty
        client.outbox.append(data)
        if wasEmpty { flushControl(client) }
    }

    @discardableResult
    func streamLineControl(_ client: ControlClient, _ object: [String: JSONValue]) -> Bool {
        guard !client.closed, !client.closing, !client.replied else { return false }
        guard var data = encodeCompactJSON(object) else { return false }
        data.append(UInt8(ascii: "\n"))
        if client.outbox.count + data.count > Self.maxStreamOutbox {
            closeControlNow(client)
            return false
        }
        let wasEmpty = client.outbox.isEmpty
        client.outbox.append(data)
        if wasEmpty { flushControl(client) }
        return !client.closed
    }

    func closeControlNow(_ client: ControlClient) {
        guard !client.closed else { return }
        client.closed = true
        controlClients[client.fd] = nil
        close(client.fd)
    }

    // MARK: - Control timers

    func handleControlTimers() {
        let t = now()

        // 1. Request read timeouts.
        for client in Array(controlClients.values) {
            if case .readingRequest(let deadline) = client.mode, t >= deadline {
                closeControlNow(client)
            }
        }

        // 2. Pending pane_run 150ms Enter timers.
        for idx in pendingPaneRuns.indices.reversed() {
            let run = pendingPaneRuns[idx]
            guard t >= run.sendEnterAt else { continue }
            pendingPaneRuns.remove(at: idx)
            if let session = sessions[run.sessionId], session.exit == nil, session.master >= 0 {
                let cr = Data("\r".utf8)
                boxReceived(cr, for: session)
                handleSessionInput(cr, for: session)
                writeInput(cr, to: session)
            }
            if let client = controlClients[run.clientFd], !client.closed {
                replyControl(client, ipcOk())
            }
        }

        // 3. wait_agent_status deadlines.
        for idx in statusWaiters.indices.reversed() {
            let waiter = statusWaiters[idx]
            guard t >= waiter.deadlineAt else { continue }
            statusWaiters.remove(at: idx)
            if let client = controlClients[waiter.clientFd], !client.closed {
                replyControl(client, ipcOk(["matched": .bool(false)]))
            }
        }

        // 4. wait_output deadlines on panes no window shows.
        expireOutputWaiters(at: t)
        watchGatedScreens(at: t)

        // 5. Parked approval client hangup checks.
        if !parkedApprovals.isEmpty, t - lastHangupCheckAt >= Self.hangupCheckIntervalMs {
            lastHangupCheckAt = t
            for entry in parkedApprovals {
                guard let client = controlClients[entry.clientFd], !client.closed else {
                    withdrawApproval(id: entry.id)
                    continue
                }
                if isPeerHungUp(client.fd) {
                    withdrawApproval(id: entry.id)
                    closeControlNow(client)
                }
            }
        }
    }

    func nextControlTimeout() -> Int? {
        let t = now()
        var waits: [Int] = []
        for client in controlClients.values {
            if case .readingRequest(let deadline) = client.mode {
                waits.append(deadline - t)
            }
        }
        for run in pendingPaneRuns {
            waits.append(run.sendEnterAt - t)
        }
        for waiter in outputWaiters {
            waits.append(waiter.deadlineAt - t)
        }
        for waiter in statusWaiters {
            waits.append(waiter.deadlineAt - t)
        }
        if let promptWatchAt { waits.append(promptWatchAt - t) }
        if !parkedApprovals.isEmpty {
            waits.append(Self.hangupCheckIntervalMs - (t - lastHangupCheckAt))
        }
        return waits.min().map { max($0, 0) }
    }

    // MARK: - Window control channel

    func handleWindowAttach(_ request: WindowAttachRequest, from client: Client) {
        if let existing = windowClient, existing !== client, !existing.closed {
            existing.isWindowClient = false
            existing.windowAcked = false
            failPendingForwards(error: "No window attached", noWindow: true)
            closeNow(existing)
        }
        windowClient = client
        client.isWindowClient = true
        client.windowAcked = false

        // If started with --control-socket and it was busy earlier (e.g. an
        // in-process window held it during upgrade), retry binding now without
        // stealing a live listener.
        if !ownsControlSocket, let controlPath = config.controlSocketPath, !controlPath.isEmpty {
            startControlSocket(at: controlPath)
        }

        // Always reload config on every WindowAttach so edits made while
        // detached or across relaunches take effect immediately.
        let cfgToLoad = request.configPath ?? config.configPath ?? loadedConfigPath
        loadConfig(from: cfgToLoad)
        if let autoApprove = request.sessionAutoApprove {
            sessionAutoApprove = autoApprove
        }
        if let env = request.windowEnv, !env.isEmpty {
            windowEnv = env
        }
        readShellPath()
        if let ver = request.termProgramVersion, !ver.isEmpty {
            windowTermProgramVersion = ver
        }
        if let modeFile = request.approvalModeFilePath, !modeFile.isEmpty {
            windowApprovalModeFilePath = modeFile
        }
        if let shimDir = request.shimDirectoryPath, !shimDir.isEmpty {
            windowShimDirectoryPath = shimDir
        }
        // Leaves headless sessions' checks here, even one it shows.
        windowHeadlessChecks = request.headlessChecks == true
        adoptInitialTasks(request.initialTasks, parentOf: request.initialParentOf)
        reloadOpenTasksFromSessions()

        let ack = WindowAttachAck(
            ok: true,
            ownsControlSocket: ownsControlSocket,
            ownsTasks: true,
            controlSocketPath: config.controlSocketPath,
            snapshot: buildStateSnapshot(),
            capabilities: ["headless_checks", "risk_alarm"]
        )
        send(.windowAttachAck(ack), to: client)
        client.windowAcked = true
        // Starts and resumes that waited for a window go on.
        queueWindowAttached()

        // Re-push any currently held mail notices so the reattached window shows them.
        for session in sessions.values where session.mailHeldNoticeShown {
            pushStateEvent([
                "kind": .string("mail_held"),
                "paneId": .string(session.paneId),
                "held": .bool(true),
            ])
        }
    }

    func onWindowClientDisconnected(_ client: Client) {
        guard windowClient === client else { return }
        windowClient = nil
        // Per-session auto-approve belongs to the window's session; reset it so
        // windowless workers fall back to the config file's approval mode, and
        // rewrite the approval-mode file in case the app crashed with it on.
        sessionAutoApprove = false
        let effectiveMode = PaneLaunch.effectiveApprovalMode(
            configMode: approvalConfig.mode,
            sessionAutoApprove: false
        )
        let modeFilePath = windowApprovalModeFilePath ?? PaneLaunch.defaultApprovalModeFilePath(home: daemonHomeDirectory())
        _ = syncWindowlessApprovalModeFile(effectiveMode: effectiveMode, modeFilePath: modeFilePath)
        // Preserve any draft the window reported so quitting or crashing never
        // lets mail land on top of unsent text.
        for session in sessions.values {
            if session.windowHasUnsentInput == true {
                session.typedInput.markUnknown()
            } else if session.windowHasUnsentInput == false {
                session.typedInput.clear()
            }
            session.windowHasUnsentInput = nil
            session.recentInputHoldUntil = 0
        }
        // Fail any in-flight ForwardRequests immediately with no_window: true.
        // Parked approvals and sessions stay intact!
        failPendingForwards(error: "No window attached", noWindow: true)
    }

    func handleWindowUpdate(_ update: [String: JSONValue], from client: Client) {
        guard client === windowClient else { return }
        guard let kind = update["kind"]?.stringValue else { return }

        switch kind {
        case "pane_meta":
            let sid = update["sessionId"]?.stringValue ?? ""
            let pid = update["paneId"]?.stringValue ?? ""
            guard let session = (!sid.isEmpty ? sessions[sid] : nil) ?? findSession(paneId: pid) else { return }
            if let meta = update["meta"]?.objectValue {
                for (k, v) in meta { session.meta[k] = v }
            }
        case "focus":
            focusedPaneId = (update["paneId"]?.stringValue ?? "").lowercased()
            // Cortland itself came to the front, not just another pane in it.
            if update["activated"]?.boolValue == true { queuePrWatchAll() }
        case "tab_titles":
            if let titles = update["titles"]?.objectValue {
                for (tabId, val) in titles {
                    guard let title = val.stringValue else { continue }
                    tabTitles[tabId] = title
                    for session in sessions.values where session.tabId == tabId {
                        session.meta["tabTitle"] = .string(title)
                    }
                }
            }
        case "heuristic_state":
            let sid = update["sessionId"]?.stringValue ?? ""
            let pid = update["paneId"]?.stringValue ?? ""
            guard let session = (!sid.isEmpty ? sessions[sid] : nil) ?? findSession(paneId: pid),
                  !session.hookAuthoritative,
                  let stateStr = update["state"]?.stringValue,
                  let st = AgentState(rawValue: stateStr) else { return }
            let ms = update["changedAtMs"]?.int64Value ?? currentEpochMs()
            transitionAgentState(session, to: st, hookAuthoritative: false, atMs: ms)
        case "command_finished":
            let sid = update["sessionId"]?.stringValue ?? ""
            let pid = update["paneId"]?.stringValue ?? ""
            guard let session = (!sid.isEmpty ? sessions[sid] : nil) ?? findSession(paneId: pid) else { return }
            // Matches Linux AgentStateDetector::commandFinished() and Mac
            // TerminalViewController's reset() on OSC 133 D: unconditionally clears
            // hookAuthoritative and resets to idle so an exited agent never stays stuck.
            session.gated = false
            session.staleHelper = false
            session.promptTail = Data()
            clearDraft(for: session)
            transitionAgentState(session, to: .idle, hookAuthoritative: false)
        case "gated_escalation":
            // Only a gated session's escalation watch may move a hook-authoritative
            // session from working to ready; general window heuristics still cannot.
            let sid = update["sessionId"]?.stringValue ?? ""
            let pid = update["paneId"]?.stringValue ?? ""
            guard let session = (!sid.isEmpty ? sessions[sid] : nil) ?? findSession(paneId: pid),
                  session.gated,
                  session.agentState == .working else { return }
            transitionAgentState(session, to: .ready, hookAuthoritative: true)
        case "ipc_event":
            // Window-originated events (e.g. `command` from OSC 133, or agent_state
            // from in-process panes) are broadcast to control-socket subscribers.
            if let ev = update["event"]?.objectValue {
                broadcastIpcEvent(ev)
            }
        case "approval_resolve":
            guard let id = update["id"]?.intValue,
                  let accepted = update["accepted"]?.boolValue else { return }
            let remember = RememberScope.parse(update["remember"]?.stringValue) ?? .none
            _ = resolveApproval(id: id, accepted: accepted, remember: remember)
        case "session_auto_approve":
            if let enabled = update["enabled"]?.boolValue {
                sessionAutoApprove = enabled
                pushApprovalsChanged()
            }
        case "config_reload":
            loadConfig(from: nil)
        case "risk_warnings", "risk_turn", "risk_ignore", "risk_recheck", "risk_ignores_changed":
            handleRiskUpdate(kind: kind, update)
        case "verify_answered":
            // A window saved an answer about a fetched verify.toml.
            headlessChecksModel?.recheckAnswers()
        case "adopt_tasks":
            let initialParentOf = update["parentOf"]?.objectValue?.compactMapValues(\.stringValue)
            adoptInitialTasks(update["tasks"]?.arrayValue, parentOf: initialParentOf)
            if !tasks.isEmpty || !parentOf.isEmpty {
                pushTasksState()
            }
        case "pane_closed":
            let pid = (update["paneId"]?.stringValue ?? "").lowercased()
            if !pid.isEmpty {
                onWorkerSessionClosed(paneId: pid)
            }
        case "typing_state":
            let pid = (update["paneId"]?.stringValue ?? "").lowercased()
            guard !pid.isEmpty, let session = findSession(paneId: pid) else { return }
            let unsent = update["hasUnsentInput"]?.boolValue ?? false
            let typed = update["typed"]?.boolValue ?? false
            session.windowHasUnsentInput = unsent
            if unsent {
                session.typedInput.markUnknown()
                // A window that doesn't say what the key was: it may be text.
                if update["mayAddText"]?.boolValue != false { session.boxChanges += 1 }
            } else {
                session.typedInput.clear()
                session.recentInputHoldUntil = 0
            }
            if typed {
                session.lastUserInputAt = now()
            }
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
        default:
            break
        }
    }

    func handleForwardResponse(_ msg: ForwardResponseMessage, from client: Client) {
        guard client === windowClient else { return }
        guard let pending = pendingForwards.removeValue(forKey: msg.reqId) else { return }
        let response = msg.response.isEmpty ? ipcFail("Invalid forwarded response") : msg.response
        if let onResponse = pending.onResponse {
            onResponse(response)
            return
        }
        guard let control = controlClients[pending.clientFd], !control.closed else { return }
        replyControl(control, response)
    }

    func forwardToWindow(
        _ client: ControlClient?,
        request: [String: JSONValue],
        callerPane: String?,
        onResponse: (([String: JSONValue]) -> Void)? = nil
    ) {
        guard let win = windowClient, !win.closed else {
            let resp = ipcFail("No window attached", noWindow: true)
            if let onResponse {
                onResponse(resp)
            } else if let client {
                replyControl(client, resp)
            }
            return
        }
        let reqId = nextForwardReqId
        nextForwardReqId += 1
        pendingForwards[reqId] = PendingForward(clientFd: client?.fd ?? -1, onResponse: onResponse)
        let msg = ForwardRequestMessage(
            reqId: reqId,
            restricted: client?.restricted ?? false,
            // cortlandd's own (no client): 0, which only it sends.
            peerPid: Int64(client?.peerPid ?? 0),
            callerPane: callerPane,
            request: request
        )
        send(.forwardRequest(msg), to: win)
    }

    func failPendingForwards(error: String, noWindow: Bool) {
        let pending = pendingForwards
        pendingForwards.removeAll()
        let resp = ipcFail(error, noWindow: noWindow)
        for (_, pf) in pending {
            if let onResponse = pf.onResponse {
                onResponse(resp)
            } else if let control = controlClients[pf.clientFd], !control.closed {
                replyControl(control, resp)
            }
        }
    }

    func pushStateEvent(_ event: [String: JSONValue]) {
        guard let win = windowClient, !win.closed, win.windowAcked else { return }
        send(.stateEvent(event), to: win)
    }

    func pushApprovalsChanged() {
        pushStateEvent([
            "kind": .string("approvals"),
            "approvals": .array(boundedApprovalsSnapshotJSON()),
            "sessionAutoApprove": .bool(sessionAutoApprove),
        ])
    }

    func buildStateSnapshot() -> [String: JSONValue] {
        var sessionsObj: [String: JSONValue] = [:]
        for session in orderedSessions() {
            var entry = agentStateJSON(for: session)
            entry["sessionId"] = .string(session.id)
            entry["paneId"] = .string(session.paneId)
            entry.merge(refusals(of: session).json) { $1 }
            if session.hasUnsentInput {
                entry["hasUnsentInput"] = .bool(true)
            }
            if session.mailHeldNoticeShown {
                entry["mailHeld"] = .bool(true)
            }
            if let exit = session.exit {
                entry["exited"] = .bool(true)
                entry["exitCode"] = .number(Double(exit.code))
                if session.riskKeep != nil { entry["kept"] = .bool(true) }
            }
            if let known = risk.save(session.id) { entry["risk"] = .object(known) }
            // A worker started with no pane: the window lists it rather than reopening it.
            if session.isHeadless {
                entry["headless"] = .bool(true)
                entry["meta"] = .object(session.meta)
                if let checks = checksShown[session.paneId] { entry["checks"] = .object(Self.checksJSON(checks)) }
            }
            sessionsObj[session.id] = .object(entry)
        }
        let taskSnap = boundedTasksSnapshotJSON()
        return [
            "sessions": .object(sessionsObj),
            "approvals": .array(boundedApprovalsSnapshotJSON()),
            "sessionAutoApprove": .bool(sessionAutoApprove),
            "tasks": taskSnap["tasks"] ?? .array([]),
            "parentOf": taskSnap["parentOf"] ?? .object([:]),
            "proofs": paneProofsJSON(),
            "queueLeads": queueLeadsJSON(),
            "agentWork": .object(agentWorkNow().mapValues { .object($0) }),
        ]
    }

    /// Serializes parked approvals for the window, checking the actual encoded
    /// JSON byte size against a safe frame budget (12 MiB, well under `maxFrameSize`
    /// = 16 MiB even after JSON escaping of control characters). If the full bodies
    /// do not fit, entries are sent with empty bodies and `truncated: true` so the
    /// frame is never dropped silently.
    private func boundedApprovalsSnapshotJSON() -> [JSONValue] {
        guard !parkedApprovals.isEmpty else { return [] }
        let maxEncodedBytes = 12 * 1024 * 1024
        let full = parkedApprovals.map { JSONValue.object($0.toSnapshotJSON(includeBodies: true)) }
        if let encoded = encodeCompactJSON(["approvals": .array(full)]),
           encoded.count <= maxEncodedBytes {
            return full
        }
        return parkedApprovals.map { JSONValue.object($0.toSnapshotJSON(includeBodies: false)) }
    }

    // MARK: - Per-session agent state

    func applyHookStatusToken(
        _ raw: String,
        to session: Session,
        fromOutput: Bool = false,
        protocolVersion: Int? = nil,
        isStaleHelper: Bool = false
    ) {
        guard let state = AgentStatusTokens.state(fromStatus: raw) else { return }
        if state == .working { session.networkTurn.agentBusy() }
        let isGatedToken = AgentStatusTokens.isGated(raw)
        // agy runs several tools at once: one of them starting or ending says
        // nothing about the menu another has open. An answer
        // (handleSessionInput) has moved it on from ready already.
        if state == .working, session.agentState == .ready, session.hookAuthoritative,
           isGatedToken || session.gated, agyMenuOpen(session) {
            session.gated = true
            // The window reads what comes in the output itself.
            if !fromOutput { pushAgentState(session) }
            return
        }
        let previous = session.agentState
        let changed = session.agentState != state
        session.hookAuthoritative = true
        session.promptTail = Data()
        if changed, state == .working { notePromptsAnswered(session) }
        // Until the turn ends, there may be another question.
        session.gated = isGatedToken || (session.gated && (state == .working || state == .ready))
        if changed {
            session.agentState = state
            session.agentStateChangedAtMs = currentEpochMs()
            let pid = session.paneId
            var ev: [String: JSONValue] = [
                "type": .string("agent_state"),
                "pane_id": .string(pid),
                "state": .string(state.rawValue),
                "at": .string(isoTimestamp(ms: session.agentStateChangedAtMs)),
            ]
            if !session.tabId.isEmpty { ev["tab_id"] = .string(session.tabId) }
            lastAgentEventByPane[pid] = ev
            broadcastIpcEvent(ev)
            resolveStatusWaiters(sessionId: session.id, newState: state, closed: false)
            onSessionAgentStateChanged(session, newState: state, emitWorkerEvent: true)
            checksSawState(session, from: previous, to: state)
            activitySawState(session, to: state)
            proofSawState(session, from: previous, to: state)
        } else if session.runsAgent, mailOutbox[session.paneId] != nil {
            flushOutbox(session.paneId)
        }
        queueLeadSawState(session)
        // Push every socket hook report (even repeated states or "gated") with its
        // raw token and stale-helper metadata so the window's AgentStateDetector
        // preserves escalationWatch and stale-helper notices. Tag OSC-originated
        // reports with source="osc" so an attached window does not double-apply
        // what it already parsed from PTY output.
        if !fromOutput || changed {
            var stateEv: [String: JSONValue] = [
                "kind": .string("agent_state"),
                "sessionId": .string(session.id),
                "paneId": .string(session.paneId),
                "agentState": .object(agentStateJSON(for: session)),
                "token": .string(raw),
                "source": .string(fromOutput ? "osc" : "hook"),
            ]
            if isStaleHelper {
                stateEv["staleHelper"] = .bool(true)
                if let protocolVersion {
                    stateEv["protocolVersion"] = .number(Double(protocolVersion))
                }
            }
            pushStateEvent(stateEv)
        }
    }

    /// An agent can ask something before its hooks start, such as Claude's
    /// folder trust prompt, and then nothing reports it. A window reads its
    /// panes' output for such prompts; for a session cortlandd started with no
    /// pane nothing did, so a headless worker sat at idle with nobody told.
    /// Until a hook reports, read the end of its output for the prompts the
    /// window looks for: it needs you, and mail waits (`runsAgent`).
    func noticePromptBeforeHooks(_ output: Data, from session: Session) {
        guard session.paneless, !session.hookAuthoritative, session.agentState != .ready else { return }
        session.promptTail.append(output)
        if session.promptTail.count > Self.promptTailBytes {
            session.promptTail = Data(session.promptTail.suffix(Self.promptTailBytes))
        }
        let text = TerminalTranscript.stripANSIEscapes(String(decoding: session.promptTail, as: UTF8.self))
        guard !AgentPromptMarkers.matching(in: text.lowercased()).isEmpty else { return }
        transitionAgentState(session, to: .ready, hookAuthoritative: false)
    }

    /// How much output `noticePromptBeforeHooks` reads: a dialog's worth.
    static let promptTailBytes = 4_096

    func handleSessionInput(_ bytes: Data, for session: Session) {
        if session.paneless, !session.hookAuthoritative, session.agentState == .ready,
           AgentStatusTokens.isPromptAnswerKey(ArraySlice(bytes)) {
            // Answered: back to what was known before it asked, until its
            // hooks report (mail waits for that too, as it did before the
            // question), and the answered prompt left in the tail doesn't
            // count again.
            session.promptTail = Data()
            transitionAgentState(session, to: .idle, hookAuthoritative: false)
            return
        }
        guard session.hookAuthoritative else { return }
        if session.agentState == .ready, AgentStatusTokens.isPromptAnswerKey(ArraySlice(bytes)) {
            transitionAgentState(session, to: .working, hookAuthoritative: true)
        }
    }

    func transitionAgentState(
        _ session: Session,
        to newState: AgentState,
        hookAuthoritative: Bool,
        atMs: Int64? = nil,
        emitWorkerEvent: Bool = true
    ) {
        session.hookAuthoritative = hookAuthoritative
        guard session.agentState != newState else { return }
        let previous = session.agentState
        if newState == .working { notePromptsAnswered(session) }
        // One tool can ask twice: the watch outlasts an answer, not the turn.
        if newState == .done || newState == .idle { session.gated = false }
        session.agentState = newState
        session.agentStateChangedAtMs = atMs ?? currentEpochMs()

        let pid = session.paneId
        var ev: [String: JSONValue] = [
            "type": .string("agent_state"),
            "pane_id": .string(pid),
            "state": .string(newState.rawValue),
            "at": .string(isoTimestamp(ms: session.agentStateChangedAtMs)),
        ]
        if !session.tabId.isEmpty { ev["tab_id"] = .string(session.tabId) }
        lastAgentEventByPane[pid] = ev
        broadcastIpcEvent(ev)
        resolveStatusWaiters(sessionId: session.id, newState: newState, closed: false)
        onSessionAgentStateChanged(session, newState: newState, emitWorkerEvent: emitWorkerEvent)
        checksSawState(session, from: previous, to: newState)
        activitySawState(session, to: newState)
        proofSawState(session, from: previous, to: newState)
        queueLeadSawState(session)
        pushAgentState(session)
    }

    private func pushAgentState(_ session: Session) {
        pushStateEvent([
            "kind": .string("agent_state"),
            "sessionId": .string(session.id),
            "paneId": .string(session.paneId),
            "agentState": .object(agentStateJSON(for: session)),
        ])
    }

    func agentStateJSON(for session: Session) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "state": .string(session.agentState.rawValue),
            "changedAtMs": .number(Double(session.agentStateChangedAtMs)),
            "hookAuthoritative": .bool(session.hookAuthoritative),
            "staleHelper": .bool(session.staleHelper),
        ]
        if session.gated { obj["gated"] = .bool(true) }
        if !session.name.isEmpty { obj["name"] = .string(session.name) }
        if !session.tabId.isEmpty { obj["tabId"] = .string(session.tabId) }
        if !session.tabTitle.isEmpty { obj["tabTitle"] = .string(session.tabTitle) }
        if let tel = session.telemetry { obj["telemetry"] = .object(tel) }
        if let lp = session.logPath, !lp.isEmpty { obj["logPath"] = .string(lp) }
        if let ag = session.reportedAgent, !ag.isEmpty { obj["agent"] = .string(ag) }
        return obj
    }

    // MARK: - Approvals

    private func approvalDecision(for path: String, paneId: String) -> ApprovalPolicy.Decision {
        let session = findSession(paneId: paneId)
        let cwd = session?.currentCwd
        // A pane that's gone, or whose program has exited, has no project.
        let live = session?.exit == nil
        return ApprovalPolicy.decide(
            path: path,
            mode: PaneLaunch.effectiveApprovalMode(configMode: approvalConfig.mode, sessionAutoApprove: sessionAutoApprove),
            autoAllow: approvalConfig.autoAllow,
            alwaysAsk: approvalConfig.alwaysAsk,
            session: sessionApprovals[paneId] ?? SessionApprovals(),
            sandboxRoot: live && sandboxConfig.autoApprove ? session?.sandbox?.workspace : nil,
            workingRoot: approvalConfig.worktreeAutoApprove ? cwd.flatMap(linkedWorktreeRoot(from:)) : nil,
            worktreeAutoApprove: approvalConfig.worktreeAutoApprove,
            projectRoot: live ? cwd.flatMap { ApprovalPolicy.projectRoot(from: $0, home: daemonHomeDirectory()) } : nil,
            evidenceFolder: live && cwd != nil ? evidenceFolder(paneId: paneId) : nil,
            paneID: paneId
        )
    }

    /// Where the Auto modes also let a queue item's worker or reviewer edit: the
    /// item's evidence folder, which its brief tells it to save to. Not one
    /// replaced by a link, which could lead anywhere.
    private func evidenceFolder(paneId: String) -> String? {
        guard let ref = taskOfWorker(paneId: paneId), let task = tasks[ref.id], !task.queueRoot.isEmpty else { return nil }
        let item = queueTaskItem(task)
        let evidence = Queue.evidenceDir(Queue.queueDir(task.queueRoot), item)
        guard Queue.isItemId(item), (try? FileManager.default.destinationOfSymbolicLink(atPath: evidence)) == nil else { return nil }
        return evidence
    }

    private func requestApproval(client: ControlClient, paneId: String, path: String, oldText: String, newText: String) {
        guard case .ask(let reason) = approvalDecision(for: path, paneId: paneId) else {
            emitDiffEvent(id: 0, paneId: paneId, path: path, decision: "accepted")
            replyControl(client, ["ok": .bool(true), "accepted": .bool(true)])
            return
        }
        let id = nextApprovalId
        nextApprovalId += 1
        let alwaysAsk = ApprovalPolicy.isAlwaysAsk(path: path, alwaysAsk: approvalConfig.alwaysAsk)
        let entry = ParkedApproval(
            id: id,
            paneId: paneId,
            path: path,
            oldText: oldText,
            newText: newText,
            requestedAtMs: currentEpochMs(),
            alwaysAsk: alwaysAsk,
            reason: reason,
            clientFd: client.fd
        )
        parkedApprovals.append(entry)
        client.mode = .parkedApproval(id: id)
        emitDiffEvent(id: id, paneId: paneId, path: path, decision: "pending")
        setSessionApprovalParked(paneId: paneId, parked: true)
        pushApprovalsChanged()
    }

    @discardableResult
    func resolveApproval(id: Int, accepted: Bool, remember: RememberScope) -> Bool {
        guard let index = parkedApprovals.firstIndex(where: { $0.id == id }) else { return false }
        let entry = parkedApprovals.remove(at: index)
        emitDiffEvent(id: entry.id, paneId: entry.paneId, path: entry.path, decision: accepted ? "accepted" : "rejected")
        setSessionApprovalParked(paneId: entry.paneId, parked: false)
        if let client = controlClients[entry.clientFd], !client.closed {
            replyControl(client, ["ok": .bool(true), "accepted": .bool(accepted)])
        }
        // Allow unscoped (paneId == "") session grants too, matching
        // Mac's in-process DiffApprovalCoordinator (sessionApprovals[nil]).
        if accepted, remember != .none, !entry.alwaysAsk {
            sessionApprovals[entry.paneId, default: SessionApprovals()].record(remember, path: entry.path)
            // Resolve any other parked approvals from the same bucket now allowed by policy.
            for other in parkedApprovals where other.paneId == entry.paneId {
                if approvalDecision(for: other.path, paneId: other.paneId) == .allow {
                    _ = resolveApproval(id: other.id, accepted: true, remember: .none)
                }
            }
        }
        pushApprovalsChanged()
        return true
    }

    func withdrawApproval(id: Int) {
        guard let index = parkedApprovals.firstIndex(where: { $0.id == id }) else { return }
        let entry = parkedApprovals.remove(at: index)
        emitDiffEvent(id: entry.id, paneId: entry.paneId, path: entry.path, decision: "withdrawn")
        setSessionApprovalParked(paneId: entry.paneId, parked: false)
        pushApprovalsChanged()
    }

    private func setSessionApprovalParked(paneId: String, parked: Bool) {
        guard !paneId.isEmpty, let session = findSession(paneId: paneId) else { return }
        if parked {
            session.parkedApprovalCount += 1
            if session.parkedApprovalCount == 1 {
                transitionAgentState(session, to: .ready, hookAuthoritative: session.hookAuthoritative)
            }
        } else {
            session.parkedApprovalCount = max(0, session.parkedApprovalCount - 1)
            if session.parkedApprovalCount == 0 && session.agentState == .ready {
                transitionAgentState(session, to: .working, hookAuthoritative: session.hookAuthoritative)
            }
        }
    }

    private func emitDiffEvent(id: Int, paneId: String, path: String, decision: String) {
        var ev: [String: JSONValue] = [
            "type": .string("diff"),
            "path": .string(path),
            "decision": .string(decision),
            "at": .string(isoTimestamp(ms: currentEpochMs())),
        ]
        if id > 0 { ev["id"] = .number(Double(id)) }
        if !paneId.isEmpty { ev["approval_pane_id"] = .string(paneId) }
        broadcastIpcEvent(ev)

        var stateEv: [String: JSONValue] = [
            "kind": .string("diff"),
            "id": .number(Double(id)),
            "paneId": .string(paneId),
            "path": .string(path),
            "decision": .string(decision),
        ]
        if id == 0 { stateEv["id"] = .number(0) }
        pushStateEvent(stateEv)
    }

    // MARK: - Events and status waiters

    func broadcastIpcEvent(_ event: [String: JSONValue]) {
        for client in Array(controlClients.values) {
            guard case .streamingEvents(let paneFilter, let typeFilter) = client.mode,
                  ControlEvents.matches(event, paneFilter: paneFilter, typeFilter: typeFilter),
                  mayHear(client, event) else { continue }
            _ = streamLineControl(client, event)
        }
    }

    /// The public `queue` event (§4.3) for a repository whose queue changed:
    /// live only, never in a backlog, and built only for subscribers.
    func publishQueueEvent(root: String, needs: [String: JSONValue]? = nil) {
        guard controlClients.values.contains(where: {
            if case .streamingEvents = $0.mode { return true }
            return false
        }) else { return }
        broadcastIpcEvent(ControlEvents.queue(root: root, needs: needs))
    }

    func resolveStatusWaiters(sessionId: String, newState: AgentState?, closed: Bool) {
        for idx in statusWaiters.indices.reversed() {
            let waiter = statusWaiters[idx]
            guard waiter.sessionId == sessionId else { continue }
            if !closed, waiter.targetState != newState { continue }
            statusWaiters.remove(at: idx)
            guard let client = controlClients[waiter.clientFd], !client.closed else { continue }
            if closed {
                replyControl(client, ipcFail("Pane closed while waiting"))
            } else {
                replyControl(client, ipcOk(["matched": .bool(true)]))
            }
        }
    }

    // MARK: - Control request dispatch

    func handleControlRequest(_ client: ControlClient, line: Data) {
        guard let rawStr = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawStr.isEmpty,
              let trimmedData = rawStr.data(using: .utf8) else {
            replyControl(client, ipcFail("Empty or invalid request"))
            return
        }
        guard var root = try? JSONDecoder().decode([String: JSONValue].self, from: trimmedData),
              let action = root["action"]?.stringValue, !action.isEmpty else {
            replyControl(client, ipcFail("Invalid JSON command"))
            return
        }

        func invalid() {
            replyControl(client, ipcFail("Invalid arguments for command: \(action)"))
        }

        let callerPaneId = client.callerPane
        if client.restricted {
            switch restrict(root, action: action, from: client) {
            case .success(let allowed): root = allowed
            case .failure(let refusal):
                replyControl(client, ipcFail(refusal.message))
                return
            }
        }

        // A queue reviewer's pane takes no typing, keys or mail from an
        // agent's pane, its worker's included: the reviewer judges the work
        // on its own. Before anything is forwarded to a window.
        if ["pane_send_text", "pane_run", "pane_send_key", "pane_message"].contains(action),
           let raw = root["pane_id"]?.stringValue, !raw.isEmpty {
            var target = ""
            if let uuid = UUID(uuidString: raw) {
                target = uuid.uuidString.lowercased()
            } else if case .success(let resolved) = PaneNames.resolve(raw, in: paneDirectory()) {
                target = resolved
            } else if let w = findWorkerById(raw), let t = tasks[w.id] {
                target = t.workers[w.index].paneID?.uuidString.lowercased() ?? ""
            }
            if !target.isEmpty, queueAgentDrivesReviewer(callerPane: callerPaneId, restricted: client.restricted, targetPane: target) {
                replyControl(client, ipcFail(Self.queueReviewerRefusal(action)))
                return
            }
        }

        // When a window is attached, forward pane/agent/wait commands to it
        // unchanged so worker ids (e.g. t5rps.1), window-set pane names, editor/changes
        // panes, and in-process panes all work identically to in-process mode.
        let windowPreferredActions: Set<String> = [
            "pane_list", "agent_list", "pane_current", "pane_rename",
            "pane_send_text", "pane_run", "pane_send_key", "wait_agent_status",
            // The window has what makes a summary: titles, last messages, screens.
            "agent_summary",
        ]
        // Except for a pane no window shows (a headless worker): cortlandd answers for it.
        if windowClient != nil, windowPreferredActions.contains(action),
           sessionNoWindowShows(root["pane_id"]?.stringValue ?? "") == nil {
            forwardToWindow(client, request: root, callerPane: callerPaneId)
            return
        }

        var req = root
        var paneId = req["pane_id"]?.stringValue ?? ""
        let namedTargetActions: Set<String> = [
            "pane_current", "pane_close", "pane_send_text", "pane_run", "pane_send_key",
            "pane_rename", "events", "wait_agent_status", "approval_list",
            "pane_message", "wait_children", "task_accept", "task_close", "pane_split",
            "pane_read", "wait_output", "agent_summary", "pane_sandbox_info",
        ]
        if namedTargetActions.contains(action), let rawPane = req["pane_id"]?.stringValue, !rawPane.isEmpty {
            if let uuid = UUID(uuidString: rawPane) {
                paneId = uuid.uuidString.lowercased()
                req["pane_id"] = .string(paneId)
            } else {
                switch PaneNames.resolve(rawPane, in: paneDirectory(for: client)) {
                case .success(let resolved):
                    paneId = resolved
                    req["pane_id"] = .string(paneId)
                case .failure(let err):
                    // For task_accept/task_close on an exited or evicted worker id, let handleTask resolve it.
                    if (action == "task_accept" || action == "task_close"),
                       (findWorkerById(rawPane) != nil || evictedTask(matching: rawPane) != nil) {
                        paneId = rawPane
                    } else if windowClient != nil,
                              ["pane_split", "pane_message", "wait_children", "task_accept", "task_close",
                               "pane_read", "wait_output"].contains(action) {
                        // A window may own an editor, in-process (LocalPty) pane, or local worker unknown to cortlandd.
                        paneId = rawPane
                    } else {
                        replyControl(client, ipcFail(err.message))
                        return
                    }
                }
            }
        } else if let uuid = UUID(uuidString: paneId) {
            paneId = uuid.uuidString.lowercased()
            req["pane_id"] = .string(paneId)
        }

        switch action {
        case "ping":
            // Its build id: cortland-ctl tells an older Cortland that needs a
            // restart from an unknown command by it.
            replyControl(client, ipcOk(["build_id": .string(Self.buildId)]))

        case "events":
            let subscriberCount = controlClients.values.filter {
                if case .streamingEvents = $0.mode { return true }
                return false
            }.count
            if subscriberCount >= Self.maxEventSubscribers {
                replyControl(client, ipcFail("Too many event subscribers"))
                return
            }
            let paneFilter = paneId.isEmpty ? nil : paneId
            let typeFilter = req["type"]?.stringValue.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
            let includeBacklog = req["backlog"]?.boolValue ?? true
            client.mode = .streamingEvents(paneFilter: paneFilter, typeFilter: typeFilter)
            guard streamLineControl(client, [
                "type": .string("hello"),
                "at": .string(isoTimestamp(ms: currentEpochMs())),
            ]) else { return }
            if includeBacklog {
                for session in orderedSessions() {
                    let pid = session.paneId
                    if let paneFilter, paneFilter != pid { continue }
                    guard maySee(client, session) else { continue }
                    if let typeFilter, typeFilter != "agent_state" { continue }
                    if let ev = lastAgentEventByPane[pid] {
                        if !streamLineControl(client, ev) { return }
                    }
                }
            }

        case "agent_status":
            guard UUID(uuidString: paneId) != nil,
                  let statusTok = req["status"]?.stringValue,
                  AgentStatusTokens.state(fromStatus: statusTok) != nil else {
                invalid()
                return
            }
            guard let session = findSession(paneId: paneId) else {
                if windowClient != nil {
                    forwardToWindow(client, request: root, callerPane: callerPaneId)
                } else {
                    replyControl(client, ipcFail("Terminal pane not found"))
                }
                return
            }
            let rawProtoVer = req["protocol_version"]?.intValue
            let stale = AgentStatusReport.isStale(protocolVersion: rawProtoVer)
            if stale {
                session.staleHelper = true
            }
            // With `activity_only` the status came through its terminal already.
            if req[AgentActivity.activityOnlyKey]?.boolValue != true {
                applyHookStatusToken(
                    statusTok,
                    to: session,
                    fromOutput: false,
                    protocolVersion: rawProtoVer ?? AgentStatusReport.legacyProtocolVersion,
                    isStaleHelper: stale
                )
            }
            if let report = req[AgentActivity.key]?.objectValue.flatMap(AgentActivity.Report.init) { agentDid(report, session) }
            replyControl(client, ipcOk())

        case "pane_list":
            let allIds = orderedSessions().filter { $0.exit == nil }.map(\.paneId)
            let panes: [JSONValue] = orderedSessions()
                .filter { $0.exit == nil && maySee(client, $0) }
                .map { .object(sessionPaneInfo($0, allIds: allIds, for: client)) }
            replyControl(client, ipcOk(["panes": .array(panes)]))

        case "agent_list":
            let nowMs = currentEpochMs()
            let agents: [JSONValue] = orderedSessions()
                .filter { $0.exit == nil && $0.agentState != .idle && maySee(client, $0) }
                .map { .object(sessionAgentListItem($0, nowMs: nowMs)) }
            replyControl(client, ipcOk(["agents": .array(agents)]))

        case "agent_summary":
            // With no window (or for a pane no window shows): what cortlandd
            // knows, agent_list's fields and the working directory.
            let nowMs = currentEpochMs()
            func summary(_ s: Session) -> JSONValue {
                var item = sessionAgentListItem(s, nowMs: nowMs)
                let cwd = s.currentCwd
                if !cwd.isEmpty { item["cwd"] = .string(cwd) }
                return .object(item)
            }
            if req["pane_id"] != nil {
                guard UUID(uuidString: paneId) != nil else { invalid(); return }
                guard let s = findSession(paneId: paneId), s.exit == nil else {
                    replyControl(client, ipcFail("Pane not found"))
                    return
                }
                replyControl(client, ipcOk(["agents": .array([summary(s)])]))
            } else {
                let agents = orderedSessions()
                    .filter { $0.exit == nil && $0.agentState != .idle && maySee(client, $0) }.map(summary)
                replyControl(client, ipcOk(["agents": .array(agents)]))
            }

        case "status_summary":
            let nowMs = currentEpochMs()
            var working = 0, ready = 0, done = 0
            var agents: [JSONValue] = []
            for s in orderedSessions() where s.exit == nil && s.agentState != .idle && maySee(client, s) {
                switch s.agentState {
                case .working: working += 1
                case .ready: ready += 1
                case .done: done += 1
                case .idle: break
                }
                agents.append(.object(sessionAgentListItem(s, nowMs: nowMs)))
            }
            let approvals = parkedApprovals.filter { entry in
                !client.restricted || findSession(paneId: entry.paneId).map { maySee(client, $0) } == true
            }.count
            replyControl(client, ipcOk([
                "working": .number(Double(working)),
                "ready": .number(Double(ready)),
                "done": .number(Double(done)),
                "failed": .number(0),
                "approvals": .number(Double(approvals)),
                "attention": .number(Double(ready + approvals)),
                "agents": .array(agents),
            ]))

        case "pane_current":
            let target: Session?
            if req["pane_id"] != nil {
                guard UUID(uuidString: paneId) != nil else { invalid(); return }
                target = findSession(paneId: paneId)
            } else {
                target = focusedPaneId.isEmpty ? nil : findSession(paneId: focusedPaneId)
            }
            guard let session = target, session.exit == nil else {
                replyControl(client, ipcFail("Pane not found"))
                return
            }
            let allIds = orderedSessions().filter { $0.exit == nil }.map(\.paneId)
            replyControl(client, ipcOk(["pane": .object(sessionPaneInfo(session, allIds: allIds, for: client))]))

        case "pane_sandbox_info":
            if req["pane_id"] != nil, UUID(uuidString: paneId) == nil { invalid(); return }
            guard let session = findSession(paneId: req["pane_id"] == nil ? focusedPaneId : paneId), session.exit == nil else {
                replyControl(client, ipcFail("Terminal pane not found"))
                return
            }
            var info: [String: JSONValue] = [
                "pane_id": .string(session.paneId),
                "sandboxed": .bool(session.sandbox != nil),
            ]
            if let sandbox = session.sandbox {
                info["network"] = .bool(sandbox.allowNetwork)
                info["network_mode"] = .string(sandbox.networkMode)
                if let hosts = sandbox.hosts { info["allow_hosts"] = .array(hosts.map(JSONValue.string)) }
                if let root = sandbox.workspace { info["root"] = .string(root) }
                // As they were when it started: they can't change while it runs.
                info["mounts"] = .array(sandbox.rules.map(\.mount))
                info.merge(refusals(of: session).json) { $1 }
            }
            replyControl(client, ipcOk(info))

        case "pane_rename":
            guard UUID(uuidString: paneId) != nil,
                  let rawName = req["name"]?.stringValue else { invalid(); return }
            guard let session = findSession(paneId: paneId), session.exit == nil else {
                replyControl(client, ipcFail("Pane not found"))
                return
            }
            let normalizedName: String
            switch PaneNames.normalized(rawName) {
            case .success(let n): normalizedName = n
            case .failure(let err):
                replyControl(client, ipcFail(err.message))
                return
            }
            if !normalizedName.isEmpty,
               PaneNames.holder(of: normalizedName, in: paneDirectory(), except: session.paneId) != nil {
                replyControl(client, ipcFail("Another pane is already named \"\(normalizedName)\""))
                return
            }
            session.meta["name"] = normalizedName.isEmpty ? nil : .string(normalizedName)
            queueLeadChanged(session)
            pushStateEvent([
                "kind": .string("pane_renamed"),
                "sessionId": .string(session.id),
                "paneId": .string(session.paneId),
                "name": .string(normalizedName),
            ])
            let allIds = orderedSessions().filter { $0.exit == nil }.map(\.paneId)
            replyControl(client, ipcOk(["pane": .object(sessionPaneInfo(session, allIds: allIds, for: client))]))

        case "pane_send_text", "pane_run":
            guard UUID(uuidString: paneId) != nil,
                  let text = req["text"]?.stringValue,
                  text.count <= 1_000_000 else { invalid(); return }
            guard let session = findSession(paneId: paneId), session.exit == nil, session.master >= 0 else {
                replyControl(client, ipcFail("Terminal pane not found"))
                return
            }
            let bytes = action == "pane_run"
                ? TerminalPaste.encode(text, bracketed: session.pasteMode.enabled)
                : Data(text.utf8)
            boxReceived(bytes, for: session)
            handleSessionInput(bytes, for: session)
            writeInput(bytes, to: session)
            if action == "pane_send_text" {
                replyControl(client, ipcOk())
            } else {
                pendingPaneRuns.append(PendingPaneRun(
                    clientFd: client.fd,
                    sessionId: session.id,
                    sendEnterAt: now() + Self.paneRunEnterDelayMs
                ))
            }

        case "pane_send_key":
            guard UUID(uuidString: paneId) != nil,
                  let key = req["key"]?.stringValue, !key.isEmpty else { invalid(); return }
            guard let session = findSession(paneId: paneId), session.exit == nil, session.master >= 0 else {
                replyControl(client, ipcFail("Terminal pane not found"))
                return
            }
            guard let bytes = IPCKeyBytes.bytes(for: key) else {
                replyControl(client, ipcFail("Unsupported key: \(key)"))
                return
            }
            boxReceived(bytes, for: session)
            handleSessionInput(bytes, for: session)
            writeInput(bytes, to: session)
            replyControl(client, ipcOk())

        case "wait_agent_status":
            guard UUID(uuidString: paneId) != nil,
                  let statusStr = req["status"]?.stringValue,
                  let targetState = AgentState(rawValue: statusStr) else { invalid(); return }
            let timeoutMs: Int
            if let rawTimeout = req["timeout_ms"] {
                guard let v = rawTimeout.intValue, (1...3_600_000).contains(v) else { invalid(); return }
                timeoutMs = v
            } else {
                timeoutMs = 30_000
            }
            guard let session = findSession(paneId: paneId), session.exit == nil else {
                replyControl(client, ipcFail("Pane not found"))
                return
            }
            if session.agentState == targetState {
                replyControl(client, ipcOk(["matched": .bool(true)]))
                return
            }
            statusWaiters.append(StatusWaiter(
                clientFd: client.fd,
                sessionId: session.id,
                targetState: targetState,
                deadlineAt: now() + timeoutMs
            ))

        case "report_telemetry", "reset_telemetry":
            guard UUID(uuidString: paneId) != nil else { invalid(); return }
            let session = findSession(paneId: paneId)
            var usageObj: [String: JSONValue] = [:]
            var parsedUsage: TranscriptUsage?
            if action == "report_telemetry" {
                guard let telStr = req["telemetry"]?.stringValue,
                      let telData = telStr.data(using: .utf8),
                      let usage = try? JSONDecoder().decode(TranscriptUsage.self, from: telData),
                      let decodedObj = try? JSONDecoder().decode([String: JSONValue].self, from: telData) else {
                    invalid()
                    return
                }
                parsedUsage = usage
                usageObj = decodedObj
                if let session {
                    session.telemetry = usageObj
                    session.telemetryUsage = usage
                }
            } else {
                if let session {
                    session.telemetry = nil
                    session.telemetryUsage = nil
                }
            }
            var logPath = req["log_path"]?.stringValue ?? ""
            if let sandbox = session?.sandbox, logPath.count <= 4096 {
                // In the pane's own folder, which goes when the pane does.
                logPath = Sandbox.realTranscript(logPath, in: sandbox.rules)
            }
            let agent = req["agent"]?.stringValue ?? ""
            if let session {
                if !logPath.isEmpty && logPath.count <= 4096 {
                    session.logPath = logPath
                    queueRecordConversation(session.paneId)
                } else if action == "reset_telemetry" { session.logPath = nil }
                if !agent.isEmpty { session.reportedAgent = agent }
                else if action == "reset_telemetry" { session.reportedAgent = nil }
            }
            var ev: [String: JSONValue] = [
                "type": .string("telemetry"),
                "pane_id": .string(paneId),
                "at": .string(isoTimestamp(ms: currentEpochMs())),
                "input_tokens": .number(Double(parsedUsage?.totalInputTokens ?? 0)),
                "output_tokens": .number(Double(parsedUsage?.outputTokens ?? 0)),
                "turns": .number(Double(parsedUsage?.userPrompts ?? 0)),
            ]
            if let session, !session.tabId.isEmpty { ev["tab_id"] = .string(session.tabId) }
            if let model = parsedUsage?.model { ev["model"] = .string(model) }
            if let u = parsedUsage, let cost = u.estimatedCostUSD(rates: telemetryRates) {
                ev["cost_usd"] = .number(cost)
                queueWorkerCost(paneId, costUsd: cost)
            }
            broadcastIpcEvent(ev)
            pushStateEvent([
                "kind": .string("telemetry"),
                "paneId": .string(paneId),
                "telemetry": .object(usageObj),
                "logPath": .string(logPath),
                "agent": .string(agent),
                "reset": .bool(action == "reset_telemetry"),
            ])
            replyControl(client, ipcOk())

        case "show_diff":
            guard let rawPath = req["path"]?.stringValue, rawPath.hasPrefix("/"),
                  let oldText = req["old"]?.stringValue,
                  let newText = req["new"]?.stringValue else { invalid(); return }
            let canonicalPath = ApprovalPolicy.canonical(rawPath)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: canonicalPath, isDirectory: &isDir), isDir.boolValue {
                invalid()
                return
            }
            if oldText.isEmpty && newText.isEmpty {
                forwardToWindow(client, request: root, callerPane: callerPaneId)
                return
            }
            let scope = UUID(uuidString: paneId) != nil ? paneId : ""
            requestApproval(client: client, paneId: scope, path: canonicalPath, oldText: oldText, newText: newText)

        case "approval_list":
            let filterPane = paneId.isEmpty ? nil : paneId
            let cards: [JSONValue] = parkedApprovals
                .filter { filterPane == nil || $0.paneId == filterPane }
                .map { .object($0.toApprovalListJSON(contextLines: diffContextLines)) }
            replyControl(client, ipcOk(["approvals": .array(cards)]))

        case "approval_resolve":
            guard let id = req["id"]?.intValue,
                  let accepted = req["accepted"]?.boolValue else { invalid(); return }
            let rememberRaw = req["remember"]?.stringValue
            guard let remember = RememberScope.parse(rememberRaw) else {
                replyControl(client, ipcFail("Invalid remember value \"\(rememberRaw ?? "")\": expected none, file, folder, or session"))
                return
            }
            if let callerPaneId, !callerPaneId.isEmpty {
                let approvalPane = parkedApprovals.first(where: { $0.id == id })?.paneId
                let callerSession = findSession(paneId: callerPaneId)
                if callerPaneId == approvalPane || (callerSession != nil && callerSession!.agentState != .idle) {
                    replyControl(client, ipcFail("Approvals are for the person to decide: they can't be resolved from an agent's pane"))
                    return
                }
            }
            guard resolveApproval(id: id, accepted: accepted, remember: remember) else {
                replyControl(client, ipcFail("No pending approval \(id)"))
                return
            }
            replyControl(client, ipcOk())

        case "pane_close":
            guard UUID(uuidString: paneId) != nil else { invalid(); return }
            if windowClient != nil, sessionNoWindowShows(paneId) == nil {
                forwardToWindow(client, request: req, callerPane: callerPaneId)
                return
            }
            guard let session = findSession(paneId: paneId), session.exit == nil else {
                replyControl(client, ipcFail("Pane not found or cannot close the last pane"))
                return
            }
            destroy(session)
            replyControl(client, ipcOk())

        case "pane_split":
            handleSplitOrSpawn(client: client, req: req, paneId: paneId, workerKey: nil, callerPane: callerPaneId)

        case "pane_message":
            handlePaneMessage(client: client, req: req, paneId: paneId, callerPane: callerPaneId)

        case "wait_children":
            handleWaitChildren(client: client, req: req, paneId: paneId, callerPane: callerPaneId)

        case "worktree_list", "worktree_remove", "worktree_prune":
            handleWorktree(client: client, action: action, req: req, callerPane: callerPaneId)

        case let a where a.hasPrefix("queue_"):
            handleQueue(client: client, action: a, req: req, callerPane: callerPaneId)

        case let a where a.hasPrefix("task_"):
            handleTask(client: client, action: a, req: req, paneId: paneId, callerPane: callerPaneId)

        case "pane_read", "wait_output":
            // A pane a window shows is read there, from what it draws.
            if windowClient != nil, sessionNoWindowShows(paneId) == nil {
                forwardToWindow(client, request: root, callerPane: callerPaneId)
                return
            }
            guard UUID(uuidString: paneId) != nil, let session = findSession(paneId: paneId) else {
                replyControl(client, ipcFail(req["pane_id"] == nil ? "Invalid arguments for command: \(action)" : "Terminal pane not found"))
                return
            }
            if action == "pane_read" {
                handleDaemonPaneRead(client: client, req: req, session: session)
            } else {
                handleDaemonWaitOutput(client: client, req: req, session: session)
            }

        case "verify_run":
            // The window runs checks for what it shows; cortlandd for a session it has no pane for.
            let raw = root["pane_id"]?.stringValue ?? callerPaneId ?? ""
            var target = UUID(uuidString: raw).map { $0.uuidString.lowercased() } ?? ""
            if target.isEmpty, !raw.isEmpty, case .success(let resolved) = PaneNames.resolve(raw, in: paneDirectory()) {
                target = resolved
            }
            guard let s = findSession(paneId: target) else {
                // The window that has it says what it is.
                forwardToWindow(client, request: root, callerPane: callerPaneId)
                return
            }
            // Once its repository's heavy-check permit is free: joining
            // checks already running in its worktree. `full` asks for every
            // check; a queue item's own worker otherwise gets one narrow check
            // when its change allows it.
            gatedVerifyRun(client, session: s, callerPane: callerPaneId, wait: root["wait"]?.boolValue ?? false,
                           full: root["full"]?.boolValue ?? false)

        case "new_tab", "pane_focus",
             "agent_ready", "agent_busy", "agent_done", "agent_idle",
             "focus_attention":
            forwardToWindow(client, request: root, callerPane: callerPaneId)

        case "open_url":
            guard root["url"]?.stringValue != nil else { invalid(); return }
            guard let window = windowClient, !window.closed else {
                replyControl(client, ipcFail(WebLink.noWindow, noWindow: true))
                return
            }
            forwardToWindow(client, request: root, callerPane: callerPaneId)

        default:
            replyControl(client, ipcFail("Unknown command: \(action)"))
        }
    }

    // MARK: - Session helpers

    func orderedSessions() -> [Session] {
        sessions.values.sorted { $0.order < $1.order }
    }

    func findSession(paneId: String) -> Session? {
        guard !paneId.isEmpty else { return nil }
        if let direct = sessions[paneId] { return direct }
        let lower = paneId.lowercased()
        return sessions.values.first { $0.paneId == lower || $0.id.lowercased() == lower }
    }

    /// - Parameter client: only the panes it may see, by the worker ids it may know.
    func paneDirectory(for client: ControlClient? = nil) -> [PaneNames.Pane] {
        orderedSessions().filter { s in s.exit == nil && client.map { maySee($0, s) } != false }.map { s in
            var alias = taskOfWorker(paneId: s.paneId).flatMap { tasks[$0.id]?.workers[$0.index].id }
                ?? s.meta["worker"]?.stringValue ?? ""
            // "tk3f9.2" is a worker of tk3f9.
            if let client, !mayKnow(client, task: String(alias.prefix { $0 != "." })) { alias = "" }
            return PaneNames.Pane(
                id: s.paneId,
                name: s.name,
                tabID: s.tabId,
                tabTitle: s.tabTitle,
                alias: alias
            )
        }
    }

    /// - Parameter client: who asks; the pane's tasks are left out unless it may know them.
    func sessionPaneInfo(_ s: Session, allIds: [String], for client: ControlClient) -> [String: JSONValue] {
        let cwd = s.currentCwd
        var info: [String: JSONValue] = [
            "pane_id": .string(s.paneId),
            "short_id": .string(PaneNames.shortID(s.paneId, allIDs: allIds)),
            "tab_id": .string(s.tabId),
            "type": .string("terminal"),
            "cwd": .string(cwd),
            "focused": .bool(!focusedPaneId.isEmpty && s.paneId == focusedPaneId),
            "agent_status": .string(s.agentState.rawValue),
            "process_id": .number(Double(s.pid)),
            "session_id": .string(s.id),
        ]
        if !s.name.isEmpty { info["name"] = .string(s.name) }
        let tab = tabTitles[s.tabId] ?? s.tabTitle
        if !tab.isEmpty { info["tab"] = .string(tab) }
        if let parent = parentOf[s.paneId], !parent.isEmpty { info["parent"] = .string(parent) }
        if let workerRef = taskOfWorker(paneId: s.paneId), mayKnow(client, task: workerRef.id),
           let worker = tasks[workerRef.id]?.workers[workerRef.index] {
            info["task"] = .string(workerRef.id)
            info["worker"] = .string(worker.id)
            if !worker.role.isEmpty { info["role"] = .string(worker.role) }
            info["task_status"] = .string(worker.status)
        }
        if let leadTask = tasks.values.first(where: { $0.leadPane.uuidString.lowercased() == s.paneId && !$0.done && mayKnow(client, task: $0.id) }) {
            info["leads"] = .string(leadTask.id)
        }
        if s.exit != nil { info["exited"] = .bool(true) }
        return info.merging(sandboxFields(s)) { $1 }
    }

    /// What `pane_list` and `agent_list` say of a pane's sandbox.
    private func sandboxFields(_ s: Session) -> [String: JSONValue] {
        guard let sandbox = s.sandbox else { return ["sandboxed": .bool(false)] }
        var fields: [String: JSONValue] = ["sandboxed": .bool(true)]
        if let root = sandbox.workspace { fields["sandbox_root"] = .string(root) }
        return fields
    }

    private func sessionAgentListItem(_ s: Session, nowMs: Int64) -> [String: JSONValue] {
        let tab = tabTitles[s.tabId] ?? (s.tabTitle.isEmpty ? (s.spawnCwd as NSString).lastPathComponent : s.tabTitle)
        let sinceS = max(0, Int((nowMs - s.agentStateChangedAtMs) / 1000))
        var item: [String: JSONValue] = [
            "pane_id": .string(s.paneId),
            "tab_id": .string(s.tabId),
            "tab": .string(tab),
            "state": .string(s.agentState.rawValue),
            "since_s": .number(Double(sinceS)),
        ]
        if !s.name.isEmpty { item["name"] = .string(s.name) }
        if let usage = s.telemetryUsage {
            if let model = usage.model {
                item["agent"] = .string(TelemetryFormat.shortModel(model))
            }
            if let cost = usage.estimatedCostUSD(rates: telemetryRates) {
                item["cost_usd"] = .number(cost)
            }
        }
        if let wt = s.meta["worktreeBranch"]?.stringValue, !wt.isEmpty {
            item["worktree"] = .string(wt)
        }
        return item.merging(sandboxFields(s)) { $1 }
    }

    func callerPaneForPid(_ pid: pid_t) -> String? {
        guard pid > 1 else { return nil }
        var pidToPane: [pid_t: String] = [:]
        for s in sessions.values where s.pid > 0 && s.exit == nil {
            pidToPane[s.pid] = s.paneId
        }
        guard !pidToPane.isEmpty else { return nil }
        var cur = pid
        for _ in 0..<64 {
            if let pane = pidToPane[cur] { return pane }
            let parent = parentPid(of: cur)
            guard parent > 1, parent != cur else { break }
            cur = parent
        }
        return nil
    }
}

// MARK: - Free helpers

func ipcOk(_ result: [String: JSONValue]? = nil) -> [String: JSONValue] {
    var r: [String: JSONValue] = ["ok": .bool(true)]
    if let result, !result.isEmpty { r["result"] = .object(result) }
    return r
}

func ipcFail(_ error: String, noWindow: Bool = false) -> [String: JSONValue] {
    var r: [String: JSONValue] = ["ok": .bool(false), "error": .string(error)]
    if noWindow { r["no_window"] = .bool(true) }
    return r
}

func encodeCompactJSON(_ object: [String: JSONValue]) -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try? encoder.encode(object)
}

func currentEpochMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
}

func isoTimestamp(ms: Int64) -> String {
    let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
    return date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
}

private func shortenHome(_ path: String) -> String {
    let home = NSHomeDirectory()
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}

func isPeerHungUp(_ fd: Int32) -> Bool {
    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&pfd, 1, 0) > 0 else { return false }
    return (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0
}

private func parentPid(of pid: pid_t) -> pid_t {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return 0 }
    return pid_t(info.pbi_ppid)
}

/// Pure filesystem check for whether `directory` sits inside a linked git
/// worktree (where `.git` is a regular file pointing to `.../worktrees/...`).
/// Never forks `git`, so it is safe on `cortlandd`'s single-threaded kqueue loop.
private func linkedWorktreeRoot(from directory: String) -> String? {
    guard !directory.isEmpty, directory.hasPrefix("/") else { return nil }
    var current = ApprovalPolicy.canonical(directory)
    let fm = FileManager.default
    for _ in 0..<64 {
        let dotGit = (current as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
            if isDir.boolValue { return nil } // Primary checkout, not a linked worktree.
            if let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
               text.hasPrefix("gitdir:"),
               text.contains("/worktrees/") {
                return current
            }
            return nil
        }
        let parent = (current as NSString).deletingLastPathComponent
        if parent == current || parent.isEmpty { break }
        current = parent
    }
    return nil
}
