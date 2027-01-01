import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation

// Checks for sessions with no pane: what a window does for its panes
// (MainWindowController's showChangesIfTurnChangedFiles and VerifyModel), here
// for the workers no window has. docs/cortlandd.md, "Checks for Headless
// Workers".

/// A turn under way in a session cortlandd checks: the working tree as it
/// began, to tell at its end whether it changed files.
struct TurnWatch {
    let id: Int
    var root = ""
    /// The tree `git write-tree` gives for the working tree when the turn
    /// began; nil until known, or when it couldn't be had.
    var startTree: String?
    var starting = true
    /// A sandboxed queue worker's: no git looks at its tree out here, so its
    /// turn counts as one that changed files.
    var unseen = false
    /// The turn ended before its start was known.
    var finishPending = false
    /// When it ended.
    var endedAt = Date()
}

extension DaemonServer {
    /// The model, made on first use.
    var headlessChecks: HeadlessChecks {
        if let model = headlessChecksModel { return model }
        let model = HeadlessChecks()
        var env = HeadlessChecks.Environment()
        env.globalTable = { [weak self] in self?.verifyConfig }
        env.trustPath = (daemonHomeDirectory() as NSString).appendingPathComponent(".config/cortland/verify-trust.json")
        env.git = { [weak self] root, args, next in
            guard let self else { return next(nil) }
            self.runProcessAsync(executable: "/usr/bin/git", arguments: ["-C", root] + args, timeoutMs: 5000,
                                 environment: Self.gitEnvironment()) { next($0) }
        }
        env.gitEnv = { [weak self] root, args, extra, next in
            guard let self else { return next(nil) }
            self.runProcessAsync(executable: "/usr/bin/git", arguments: ["-C", root] + args, timeoutMs: 60_000,
                                 environment: Self.gitEnvironment(extra.map { "\($0.key)=\($0.value)" })) { next($0) }
        }
        env.spawn = { [weak self] request, lock, done in
            guard let self else {
                done(Verify.Ended(state: .failed, exitCode: -1, output: Data("cortlandd is ending".utf8), durationMs: 0))
                return {}
            }
            let id = self.runCheckAsync(request, lock: lock, done: done)
            return { [weak self] in self?.cancelProcessAsync(id) }
        }
        env.runProxy = { [weak self] loop in self?.runProxy(loop) ?? {} }
        // Every session, ended ones too: what any sandboxed one wrote in a
        // checkout runs only in its sandbox.
        env.confine = { [weak self] root, pane in
            guard let self else { return .failure(QueueError("cortlandd is ending")) }
            return Verify.Confinement.of(
                root: root, own: self.findSession(paneId: pane)?.sandbox ?? self.closedSandboxes[pane],
                panes: self.orderedSessions().compactMap { s in
                    s.sandbox.map { Verify.ConfinedPane(id: s.paneId, directory: s.currentCwd, sandbox: $0) }
                },
                config: self.sandboxConfig, home: self.daemonHomeDirectory(),
                controlSocketPath: self.config.controlSocketPath ?? "", daemonSocketPath: self.config.socketPath)
        }
        env.commandEnvironment = { [weak self] in self?.checkEnvironment() ?? [:] }
        // As mail: typed in once an agent is there to read it, kept until then.
        env.sendToAgent = { [weak self] pane, text in
            guard let self, let s = self.findSession(paneId: pane), self.ownsChecks(s) else { return false }
            let envelope = AgentMail.wrap(from: "", text, attributes: [("kind", "checks")])
            guard self.canQueueMail(to: pane, envelope: envelope) else { return false }
            self.deliverMail(to: pane, envelope: envelope)
            return true
        }
        env.holds = { [weak self] pane in
            guard let self, let ref = self.taskOfWorker(paneId: pane), let task = self.tasks[ref.id] else { return false }
            return !task.done && ["starting", "working", "waiting on lead"].contains(task.workers[ref.index].status)
        }
        env.later = { [weak self] work in self?.checksLater.append(work) }
        env.fingerprint = { [weak self] root, done in
            guard let self else { return done(nil) }
            self.treeFingerprint(root, done: done)
        }
        model.environment = env
        model.onChange = { [weak self] in self?.updateChecks() }
        headlessChecksModel = model
        return model
    }

    /// cortlandd's environment, for git that must not take the index lock.
    static func gitEnvironment(_ extra: [String] = []) -> [String] {
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        return env.map { "\($0.key)=\($0.value)" } + extra
    }

    /// Asks the person's shell for its PATH, as the window does for the checks
    /// it runs (DocumentFormatter.shellSearchPath): cortlandd's own is bare
    /// when the app was opened from Finder. Asked again as each window
    /// attaches, so a changed one is picked up. Keeps the last answer when
    /// the shell gives none.
    func readShellPath() {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // printenv rather than `echo $PATH`: fish holds PATH as a list.
        _ = runProcessAsync(executable: shell, arguments: ["-ilc", "/usr/bin/printenv PATH"], timeoutMs: 5000,
                            ownGroup: true) { [weak self] result in
            // Startup files can print to stdout; PATH is the last line.
            guard let self, result.terminationStatus == 0,
                  let path = result.stdout.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces),
                  path.contains("/") else { return }
            self.shellPath = path
        }
    }

    private static let systemFolders: Set<Substring> = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// What check commands run in: a window's environment when one has
    /// attached (as spawnHeadlessSession). With a PATH of only the system's
    /// folders, as when opened from Finder, the shell's instead.
    func checkEnvironment() -> [String: String] {
        var env: [String: String] = [:]
        let base = windowEnv.isEmpty ? ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" } : windowEnv
        for entry in base {
            guard let eq = entry.firstIndex(of: "=") else { continue }
            env[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
        }
        let path = env["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        let bare = path.split(separator: ":").allSatisfy(Self.systemFolders.contains)
        env["PATH"] = bare && !shellPath.isEmpty ? shellPath : path
        env["NO_COLOR"] = "1"
        env["CORTLAND_VERIFY"] = "1"
        return env
    }

    func runChecksLater() {
        while !checksLater.isEmpty {
            let work = checksLater.removeFirst()
            work()
        }
    }

    /// Nothing is running or waiting to run.
    var checksIdle: Bool {
        (headlessChecksModel.map { !$0.busy } ?? true) && turnWatches.isEmpty && checksLater.isEmpty
    }

    /// Whether cortlandd, not a window, checks this session: one it started
    /// with no pane that no window has kept in a tab. A window that leaves
    /// headless sessions' checks to cortlandd may show it (the agent view); an
    /// older one checks what it shows.
    func ownsChecks(_ s: Session?) -> Bool {
        guard let s, s.exit == nil, s.pid > 0 else { return false }
        // Queue workers' checks stay in cortlandd even after "Open tab" moves
        // the pane into a window, so a GUI relaunch never interrupts them.
        if !s.paneId.isEmpty, let ref = taskOfWorker(paneId: s.paneId),
           let t = tasks[ref.id], !t.queueRoot.isEmpty {
            return true
        }
        guard s.paneless else { return false }
        if s.client != nil, let window = windowClient, !window.closed, !windowHeadlessChecks { return false }
        return true
    }

    // MARK: - Turns

    /// A session's agent changed state: a turn that starts gets the working
    /// tree noted; one that ends is checked for changed files.
    func checksSawState(_ s: Session, from previous: AgentState, to next: AgentState) {
        riskSawState(s, from: previous, to: next)
        guard ownsChecks(s) else { return }
        let pane = s.paneId
        // As the window's TurnSnapshotService.startsTurn: hook-reported, from done or idle.
        if s.hookAuthoritative, next == .working, previous == .done || previous == .idle {
            let id = nextTurnWatch
            nextTurnWatch += 1
            // git runs there outside its sandbox: only where it can't write git's config.
            let directory = s.sandbox?.gitConfigProtected == false ? "" : s.checkoutDirectory
            if isSandboxedQueueWorker(s) {
                // Its workspace is its worktree, spelled as findRepositoryRootAsync does.
                let root = directory.isEmpty ? "" : URL(fileURLWithPath: directory).standardizedFileURL.path
                turnWatches[pane] = TurnWatch(id: id, root: root, starting: false, unseen: true)
                return
            }
            turnWatches[pane] = TurnWatch(id: id)
            findRepositoryRootAsync(from: directory) { [weak self] root in
                guard let self, self.turnWatches[pane]?.id == id else { return }
                guard let root, !root.isEmpty else {
                    self.turnWatches[pane]?.starting = false
                    return self.turnStartKnown(pane: pane, id: id)
                }
                self.turnWatches[pane]?.root = root
                self.treeFingerprint(root) { [weak self] tree in
                    guard let self, self.turnWatches[pane]?.id == id else { return }
                    self.turnWatches[pane]?.startTree = tree
                    self.turnWatches[pane]?.starting = false
                    self.turnStartKnown(pane: pane, id: id)
                }
            }
            return
        }
        guard next == .done else { return }
        guard var watch = turnWatches[pane] else {
            // No turn of its own (it began before cortlandd checked it): a
            // report may still release what waited.
            return headlessChecks.releaseHeld(pane: pane)
        }
        watch.endedAt = Date()
        turnWatches[pane] = watch
        if watch.starting {
            watch.finishPending = true
            turnWatches[pane] = watch
            return
        }
        finishTurn(pane: pane, watch: watch)
    }

    private func isSandboxedQueueWorker(_ s: Session) -> Bool {
        guard s.sandbox != nil, let ref = taskOfWorker(paneId: s.paneId) else { return false }
        return tasks[ref.id]?.queueRoot.isEmpty == false
    }

    private func turnStartKnown(pane: String, id: Int) {
        guard let watch = turnWatches[pane], watch.id == id, watch.finishPending else { return }
        finishTurn(pane: pane, watch: watch)
    }

    private func finishTurn(pane: String, watch: TurnWatch) {
        if watch.unseen, !watch.root.isEmpty {
            turnWatches[pane] = nil
            return headlessChecks.turnFinished(pane: pane, root: watch.root, endedAt: watch.endedAt)
        }
        guard let start = watch.startTree, !watch.root.isEmpty else {
            turnWatches[pane] = nil
            headlessChecks.releaseHeld(pane: pane)
            return
        }
        treeFingerprint(watch.root) { [weak self] end in
            guard let self else { return }
            if self.turnWatches[pane]?.id == watch.id { self.turnWatches[pane] = nil }
            guard self.ownsChecks(self.findSession(paneId: pane)) else { return }
            if let end, end != start {
                self.headlessChecks.turnFinished(pane: pane, root: watch.root, endedAt: watch.endedAt)
            } else {
                self.headlessChecks.releaseHeld(pane: pane)
            }
        }
    }

    /// The working tree of `root` as a tree id: every file but ignored ones,
    /// staged into a copy of the index (so the real one is never touched or
    /// locked) and written. Two turns' trees differ only if files changed.
    func treeFingerprint(_ root: String, done: @escaping (String?) -> Void) {
        Verify.treeFingerprint(root, git: { [weak self] args, env, next in
            guard let self else { return next(nil) }
            self.runProcessAsync(executable: "/usr/bin/git", arguments: ["-C", root] + args, timeoutMs: 60_000,
                                 environment: Self.gitEnvironment(env.map { "\($0.key)=\($0.value)" })) { next($0) }
        }, done: done)
    }

    /// The worker reported: if its turn already ended (it reported from a
    /// background process), nothing else starts what waited for that.
    func checksWorkerReported(pane: String) {
        guard let s = findSession(paneId: pane), ownsChecks(s), s.agentState == .done,
              turnWatches[pane] == nil else { return }
        headlessChecks.releaseHeld(pane: pane)
    }

    // MARK: - Windows

    /// A client attached to the session. Without keepHeadless (Keep as tab)
    /// its checks are that window's from now on: what's known and what was
    /// due go to it (`checks_released`). With it (the agent view) they stay
    /// here, unless the window is too old to leave them.
    func checksSessionAttached(_ s: Session, keepHeadless: Bool) {
        riskSessionAttached(s, keepHeadless: keepHeadless)
        guard s.paneless else { return }
        if keepHeadless {
            if !ownsChecks(s) { dropChecks(s, ended: false) }  // an older window checks what it shows
            return
        }
        s.paneless = false
        let saved = headlessChecksModel?.savePane(s.paneId) ?? [:]
        if !saved.isEmpty, s.exit == nil {
            pushStateEvent([
                "kind": .string("checks_released"),
                "sessionId": .string(s.id),
                "paneId": .string(s.paneId),
                "checks": .object(saved.compactMapValues(Self.jsonValue)),
            ])
        }
        dropChecks(s, ended: false)
    }

    private static func jsonValue(_ any: Any) -> JSONValue? {
        switch any {
        case let b as Bool: return .bool(b)
        case let i as Int: return .number(Double(i))
        case let t as String: return .string(t)
        default: return nil
        }
    }

    /// The session isn't cortlandd's to check any more: a window has it now,
    /// or (`ended`) its program ended. Its run stops (unless it's for others
    /// too) and what waited is forgotten.
    func dropChecks(_ s: Session, ended: Bool) {
        let pane = s.paneId
        turnWatches[pane] = nil
        guard let model = headlessChecksModel else { return }
        let due = model.isDue(pane: pane)
        let shown = checksShown[pane]?.state
        if ended { s.paneless = false }  // not ours any more: updateChecks leaves its last result
        if !ended {
            checksShown[pane] = nil
        } else if due || shown == "running" {
            // Nobody is left to fix anything; the row and the log say it stopped.
            let stopped = HeadlessChecks.PaneStatus(state: "stopped", root: checksShown[pane]?.root ?? "", tries: 0,
                                                    trigger: "turn")
            checksShown[pane] = stopped
            if let ref = taskOfWorker(paneId: pane), let task = tasks[ref.id], !task.done {
                logToTask(ref.id, from: "Cortland", to: task.workers[ref.index].label, kind: "checks",
                          text: "Checks stopped: the worker ended before they finished.")
            }
            pushChecks(s, stopped)
        }
        model.paneClosed(pane)
    }

    private func pushChecks(_ s: Session, _ status: HeadlessChecks.PaneStatus?) {
        pushStateEvent([
            "kind": .string("headless_checks"),
            "sessionId": .string(s.id),
            "paneId": .string(s.paneId),
            "checks": .object(status.map(Self.checksJSON) ?? [:]),
        ])
    }

    static func checksJSON(_ status: HeadlessChecks.PaneStatus) -> [String: JSONValue] {
        [
            "state": .string(status.state),
            "root": .string(status.root),
            "tries": .number(Double(status.tries)),
            "trigger": .string(status.trigger),
            "reason": .string(status.reason),
        ]
    }

    /// Tells the window, and the task's log, what changed about a session's checks.
    func updateChecks() {
        guard let model = headlessChecksModel else { return }
        startHeldProofRuns()
        queueChecksProgressed(model)
        for s in orderedSessions() where ownsChecks(s) {  // an ended one keeps its last result
            let pane = s.paneId
            let now = model.status(pane: pane)
            let before = checksShown[pane]
            if now == before { continue }
            checksShown[pane] = now
            pushChecks(s, now)

            // The task's log gets where they ended up, not each step.
            guard let now, now.trigger == "turn", now.state != before?.state || before?.trigger != "turn" else { continue }
            let text: String
            switch now.state {
            case "passed": text = now.tries > 1 ? "Checks passed after \(now.tries) tries." : "Checks passed."
            case "failed": text = now.tries > 1 ? "Checks still failing after \(now.tries) tries." : "Checks failed."
            case "approval": text = "Checks need approval: .cortland/verify.toml came from the repository's remote."
            case "error": text = "Checks can't run: \(now.reason)"
            default: continue
            }
            if let ref = taskOfWorker(paneId: pane), let task = tasks[ref.id], !task.done {
                logToTask(ref.id, from: "Cortland", to: task.workers[ref.index].label, kind: "checks", text: text)
            }
        }
    }

    // MARK: - cortland-ctl verify

    /// `verify_run` for a session cortlandd checks, answered as a window
    /// answers it (AutomationCoordinator.verifyResponse).
    func runChecksFor(_ client: ControlClient, session s: Session, wait: Bool) {
        let fd = client.fd
        runChecks(session: s, wait: wait) { [weak self] response in
            guard let self, let c = self.controlClients[fd], !c.closed else { return }
            self.replyControl(c, response)
        }
    }

    /// The session's checks, run here: `answer` gets the whole response.
    func runChecks(session s: Session, wait: Bool, answer: @escaping ([String: JSONValue]) -> Void) {
        let pane = s.paneId
        findRepositoryRootAsync(from: s.checkoutDirectory) { [weak self] root in
            guard let self else { return answer(ipcFail("cortlandd is ending")) }
            self.headlessChecks.runForPane(pane, root: root ?? "", wait: wait) { reply in
                answer(Self.checksResponse(reply))
            }
        }
    }

    /// A reply of the checks as the control socket answers it.
    static func checksResponse(_ reply: HeadlessChecks.Reply) -> [String: JSONValue] {
        switch reply {
        case .failed(let error):
            return ipcFail(error)
        case .started(let root):
            return ipcOk(["root": .string(root), "status": .string("running")])
        case .finished(let root, let status, let checks, let reused, let evidence):
            var result: [String: JSONValue] = [
                "root": .string(root),
                "status": .string(status),
                "passed": .number(Double(checks.filter { $0.state == .passed }.count)),
                "failed": .number(Double(checks.filter { $0.state.isFailure }.count)),
                "checks": .array(checks.map { encodedJSON(Verify.CheckJSON($0)) }),
                "evidence": encodedJSON(evidence),
            ]
            // Nothing ran: the last run passed on these same files.
            if reused { result["reused"] = .bool(true) }
            return ipcOk(result)
        }
    }

    /// Any Encodable as JSON.
    static func encodedJSON(_ value: some Encodable) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .null }
        return json
    }
}
