import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Darwin
import Foundation

// Proof (mac-parity 6b; cortland-linux tools/daemon/daemontasks.cpp's
// takeProof, proofRan, proofWaiting, task_proof, task_proof_try and
// task_send_back): what an agent sends with `cortland-ctl proof`, kept on its
// task's worker or, for a pane on no task, here until its next turn.
//
// Cortland runs a proof's commands and takes its screenshots in a helper
// (`cortlandd --proof-run`, CortlandProof's ProofSite), never on this loop.
// The commands wait while cortlandd's checks run in the same checkout.

/// A proof's commands or screenshots, being run for a pane.
struct ProofRun {
    let pane: String
    let root: String
    /// The proof's atMs: results for an older one are dropped.
    let atMs: Int64
    let shots: Bool
    let count: Int
    var spec: JSONObject
    /// For Run again (ProofAgain), not a proof just sent.
    var again = false
    /// Waiting for the checkout's checks to end.
    var held = false
    var job = 0
}

/// Run again: a card's proof, its commands and screenshots run once more in
/// its checkout as it is now. The card may be out of date or its pane closed.
struct ProofAgain {
    var proof: Proof.Submission
    /// Helpers still running: the commands', the screenshots'.
    var left = 0
    let done: (Proof.Submission?, String) -> Void
}

/// Try it: a proof's site, started for the card and left running until it's stopped.
struct ProofSiteRun {
    let url: String
    var serveJob = 0
    var waitJob = 0
    var ready = false
}

extension DaemonServer {
    private static let siteLifetimeMs = 2 * 60 * 60 * 1000

    /// This binary, which the helpers run as.
    func daemonExecutable() -> String {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        if _NSGetExecutablePath(&buffer, &size) == 0 {
            let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return (path as NSString).resolvingSymlinksInPath
        }
        return CommandLine.arguments[0]
    }

    /// A proof's commands and site run in this: the checks' environment, and
    /// CORTLAND_PROOF=1 so a project can tell.
    func proofEnvironment() -> [String: String] {
        var env = checkEnvironment()
        env.removeValue(forKey: "CORTLAND_VERIFY")
        env["CORTLAND_PROOF"] = "1"
        return env
    }

    private func proofRoot(_ s: Session?) -> String {
        guard let s else { return "" }
        // git runs there outside its sandbox: only where it can't write git's config.
        if let sandbox = s.sandbox { return sandbox.gitConfigProtected ? sandbox.root : "" }
        return !s.repoRoot.isEmpty ? s.repoRoot : s.currentCwd
    }

    // MARK: - Where a proof is kept

    /// The proof stored for `pane`: its worker's, or the pane's own.
    func storedProof(_ pane: String) -> JSONObject? {
        if let ref = taskOfWorker(paneId: pane), let w = tasks[ref.id]?.workers[ref.index] {
            return w.proof.isEmpty ? nil : w.proof
        }
        return paneProofs[pane]
    }

    /// Replaces the stored proof for `pane`, telling the window or marking the
    /// task. `log`, for a worker, goes to its task's log from Cortland.
    private func updateStoredProof(_ pane: String, _ proof: JSONObject, log: String = "") {
        if let ref = taskOfWorker(paneId: pane), var task = tasks[ref.id] {
            task.workers[ref.index].proof = proof
            tasks[ref.id] = task
            if !log.isEmpty {
                logToTask(ref.id, from: "Cortland", to: task.workers[ref.index].label, kind: "note", text: log)
            } else {
                markTaskDirty(task)
            }
            return
        }
        paneProofs[pane] = proof
        pushPaneProof(pane)
    }

    func pushPaneProof(_ pane: String) {
        pushStateEvent([
            "kind": .string("proof"),
            "paneId": .string(pane),
            "proof": .object(paneProofs[pane] ?? [:]),
        ])
    }

    /// For the window's snapshot: what panes on no task sent.
    func paneProofsJSON() -> JSONValue {
        .object(paneProofs.mapValues { .object($0) })
    }

    /// From the cortlandd this one took over from: what its panes on no task
    /// had sent. What it was running for them ended with it.
    func adoptPaneProofs(_ slot: JSONValue?) {
        for (pane, value) in slot?.objectValue ?? [:] {
            guard let o = value.objectValue, !o.isEmpty, findSession(paneId: pane) != nil else { continue }
            var p = Proof.stored(o)
            Proof.abandonRuns(&p)
            paneProofs[pane] = Proof.toJSON(p)
        }
    }

    // MARK: - task_proof

    func handleProof(client: ControlClient, req: [String: JSONValue], callerPane: String?) {
        let p: Proof.Submission
        do {
            p = try Proof.fromJSON(req["proof"]?.objectValue ?? [:])
        } catch {
            replyControl(client, ipcFail("\(error)"))
            return
        }
        if client.restricted, p.parts.contains(where: { $0.runs || $0.shoots }) {
            replyControl(client, ipcFail(SandboxCaller.proofRefusal))
            return
        }
        let caller = callerPane ?? ""
        guard !caller.isEmpty, let s = findSession(paneId: caller), s.exit == nil else {
            if caller.isEmpty || windowClient == nil {
                replyControl(client, ipcFail("proof works only from a pane Cortland runs"))
            } else {
                forwardToWindow(client, request: req, callerPane: callerPane)
            }
            return
        }
        if let ref = taskOfWorker(paneId: caller), let task = tasks[ref.id], TaskBoard.isQueueTask(task) {
            replyControl(client, ipcFail(Proof.queueRefusalText))
            return
        }
        let clientFd = client.fd
        // cortland-ctl's "sent" is what it was given, byte for byte, in base64.
        let sent = req["sent"]?.stringValue.flatMap { Data(base64Encoded: $0) } ?? (try? JSONEncoder().encode(req["proof"])) ?? Data()
        takeProof(caller: caller, p, sent: sent) { [weak self] result in
            guard let self, let c = self.controlClients[clientFd], !c.closed else { return }
            self.replyControl(c, ipcOk(result))
        }
    }

    /// The folder for the files of `pane`'s proof, outside every checkout.
    private func proofFolder(_ pane: String, atMs: Int64) -> String {
        (Proof.shotsDirectory(home: daemonHomeDirectory()) as NSString).appendingPathComponent("\(pane.prefix(8))-\(atMs)")
    }

    /// Stores `p` for `caller`, with a copy of the JSON it came from (`sent`),
    /// and starts what Cortland runs for it; `done` gets the reply once the
    /// site's settings have been judged.
    func takeProof(caller: String, _ pIn: Proof.Submission, sent: Data, done: @escaping ([String: JSONValue]) -> Void) {
        var p = pIn
        ProofSite.pruneShots(Proof.shotsDirectory(home: daemonHomeDirectory()))
        p.sentFile = Proof.saveSent(sent, folder: proofFolder(caller, atMs: p.atMs))
        let root = proofRoot(findSession(paneId: caller))
        let config = Verify.proofConfig(root)
        let commands = Proof.prepareCommands(&p, config)
        var shots = Proof.prepareShots(&p, config)
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            var result: [String: JSONValue] = ["stored": .bool(true)]
            if !commands.isEmpty { result["commands"] = .number(Double(commands.count)) }
            let skipped = Proof.skippedCommands(p)
            if skipped > 0 {
                result["skipped"] = .number(Double(skipped))
                result["maxCommands"] = .number(Double(config.maxCommands))
            }
            if !shots.isEmpty { result["screenshots"] = .number(Double(shots.count)) }
            if let part = p.parts.first(where: { $0.shoots && $0.ran.state == "error" }) {
                result["screenshotsNote"] = .string(part.ran.note)
            }
            let stored = Proof.toJSON(p)
            if let ref = self.taskOfWorker(paneId: caller), var task = self.tasks[ref.id] {
                task.workers[ref.index].proof = stored
                self.tasks[ref.id] = task
                self.logToTask(ref.id, from: task.workers[ref.index].label, to: "", kind: "proof", text: Proof.cardText(p))
                // Once it has reported, what it changed is looked at again.
                let w = task.workers[ref.index]
                if !TaskBoard.atWork(w) || w.changed != nil { self.lookAtWorkerFiles(caller, mayAsk: false) }
                result["task"] = .string(ref.id)
            } else {
                self.paneProofs[caller] = stored
                self.pushPaneProof(caller)
            }
            // Both would start the site at the same url.
            self.cancelProofAgain(caller)
            for run in self.proofRuns(pane: caller, root: root, atMs: p.atMs, config: config, commands: commands, shots: shots) {
                self.startProofRun(run)
            }
            done(result)
        }
        guard !p.site.isEmpty else { return finish() }
        // serve runs only once its verify.toml may, as the checks decide.
        proofSiteRefusal(root, pane: caller) { why in
            if !why.isEmpty {
                Proof.refuseShots(&p, why)
                shots = []
            }
            finish()
        }
    }

    /// What to run for a proof: its commands and its screenshots, each when it has some.
    private func proofRuns(pane: String, root: String, atMs: Int64, config: Proof.Config, commands: [String],
                           shots: [[Proof.Step]], again: Bool = false) -> [ProofRun] {
        var runs: [ProofRun] = []
        // Run again keeps its own: the card may still show the first ones.
        let folder = proofFolder(pane, atMs: atMs) + (again ? "-\(Int64(Date().timeIntervalSince1970 * 1000))" : "")
        if !commands.isEmpty {
            let spec = ProofSite.helperSpec(commands: commands, root: root, env: proofEnvironment(),
                                            timeoutSeconds: config.commandTimeout, outDir: folder)
            runs.append(ProofRun(pane: pane, root: root, atMs: atMs, shots: false, count: commands.count, spec: spec, again: again))
        }
        if !shots.isEmpty {
            var o = ProofSite.ShootOptions()
            o.serve = ProofSite.ServeOptions(command: config.serve, workDir: root, env: proofEnvironment(),
                                             url: config.url, readyTimeoutSeconds: config.serveTimeout)
            o.browser = ProofSite.findBrowser(env: proofEnvironment())
            o.outDir = folder
            runs.append(ProofRun(pane: pane, root: root, atMs: atMs, shots: true, count: shots.count,
                                 spec: ProofSite.helperSpec(shots: o, parts: shots), again: again))
        }
        return runs
    }

    /// Why the checkout's `[proof] serve` may not run: "" when it may (or there's none).
    func proofSiteRefusal(_ root: String, pane: String, done: @escaping (String) -> Void) {
        if (findSession(paneId: pane)?.sandbox ?? closedSandboxes[pane])?.hosts != nil {
            return done(SandboxCaller.listedSiteRefusal)
        }
        guard !root.isEmpty else { return done("") }
        let repository = Verify.mainRepository(root)
        let fileRoot = Verify.repoFileRoot(root, repository: repository)
        let file = Verify.readRepoFile(fileRoot)
        if !file.exists { return done("") }
        if !file.error.isEmpty { return done(".cortland/verify.toml: \(file.error)") }
        if file.proof.serve.isEmpty { return done("") }
        let trust = Verify.TrustStore(
            path: (daemonHomeDirectory() as NSString).appendingPathComponent(".config/cortland/verify-trust.json"))
        switch trust.answer(repository: repository, hash: file.hash) {
        case .allowed: return done("")
        case .denied: return done(Proof.siteNotAllowedText)
        default: break
        }
        // Made here or fetched? Asked of git where the file lives.
        let hash = file.hash
        Verify.provenance(fileRoot, git: { [weak self] args, next in
            guard let self else { return next(nil) }
            _ = self.runProcessAsync(executable: "/usr/bin/git", arguments: ["-C", fileRoot] + args, timeoutMs: 5000,
                                     environment: Self.gitEnvironment()) { next($0) }
        }, done: { p in
            if p.fetched { return done(Proof.siteNotAllowedText) }
            // Remembered, as the checks do, so it isn't asked again.
            try? trust.allow(repository: repository, hash: hash)
            done("")
        })
    }

    // MARK: - Running it

    private func proofRunKey(_ pane: String, shots: Bool, again: Bool = false) -> String {
        pane + (again ? "#again" : "") + (shots ? "#shots" : "#commands")
    }

    private func startProofRun(_ runIn: ProofRun) {
        let key = proofRunKey(runIn.pane, shots: runIn.shots, again: runIn.again)
        // A newer proof from the pane replaces what its last one ran.
        if let old = proofRuns.removeValue(forKey: key) { stopHelper(old.job) }
        var run = runIn
        if !run.shots, headlessChecksModel?.running(root: run.root) == true {
            // startHeldProofRuns starts it when the checks end.
            run.held = true
            proofRuns[key] = run
            proofWaiting(run.pane, atMs: run.atMs, waiting: true)
            return
        }
        proofRuns[key] = run
        launchHelper(key)
    }

    /// The checks ended somewhere: what waited for them in that checkout starts.
    func startHeldProofRuns() {
        for (key, run) in proofRuns where run.held {
            if headlessChecksModel?.running(root: run.root) == true { continue }
            proofRuns[key]?.held = false
            proofWaiting(run.pane, atMs: run.atMs, waiting: false)
            launchHelper(key)
        }
    }

    private func launchHelper(_ key: String) {
        guard let run = proofRuns[key] else { return }
        let specPath = (NSTemporaryDirectory() as NSString).appendingPathComponent(
            "cortland-proof-\(getpid())-\(UUID().uuidString.prefix(8)).json")
        guard let data = try? JSONEncoder().encode(JSONValue.object(run.spec)),
              FileManager.default.createFile(atPath: specPath, contents: data, attributes: [.posixPermissions: 0o600]) else {
            proofRuns.removeValue(forKey: key)
            return proofRan(run, (0..<run.count).map { _ in
                Proof.Ran(state: "error", note: "Cortland couldn't write what to run")
            })
        }
        final class Job { var id = 0 }
        let job = Job()
        let id = runProcessAsync(executable: daemonExecutable(), arguments: ["--proof-run", specPath],
                                 timeoutMs: ProofSite.helperBudgetMs(run.spec) + 30_000,
                                 environment: ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" },
                                 maxOutputBytes: 64 * 1024 * 1024) { [weak self] result in
            try? FileManager.default.removeItem(atPath: specPath)
            guard let self, let now = self.proofRuns[key], now.atMs == run.atMs, now.job == job.id else { return }
            self.proofRuns.removeValue(forKey: key)
            var results: [Proof.Ran] = []
            if case .object(let o)? = try? JSONDecoder().decode(JSONValue.self, from: Data(result.stdout.utf8)) {
                results = (o["results"]?.arrayValue ?? []).compactMap(\.objectValue).map(Proof.ranFromJSON)
            }
            if results.count != run.count {
                var why = result.timedOut ? "it took too long" : "Cortland's helper ended (\(result.terminationStatus))"
                let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                if !err.isEmpty { why += ": " + String(err.suffix(400)) }
                results = (0..<run.count).map { _ in Proof.Ran(state: "error", note: why) }
            }
            self.proofRan(run, results)
        }
        job.id = id
        proofRuns[key]?.job = id
    }

    /// The helper stops what it started when told to (SIGTERM), so nothing
    /// it started is left running.
    private func stopHelper(_ job: Int) {
        guard job > 0, let j = asyncGitJobs[job], !j.exited else { return }
        kill(j.pid, SIGTERM)
    }

    /// Stops what's being run for `pane`'s proof: the results are dropped.
    func cancelProofRuns(pane: String) {
        for shots in [false, true] {
            if let run = proofRuns.removeValue(forKey: proofRunKey(pane, shots: shots)) { stopHelper(run.job) }
        }
    }

    func runningProof(_ pane: String) -> Bool {
        proofRuns[proofRunKey(pane, shots: false)] != nil || proofRuns[proofRunKey(pane, shots: true)] != nil
    }

    private func proofRan(_ run: ProofRun, _ results: [Proof.Ran]) {
        if run.again { return proofRanAgain(run, results) }
        // A newer proof, or none any more: these results are for nothing shown.
        guard let stored = storedProof(run.pane), Proof.storedAt(stored) == run.atMs else { return }
        var p = Proof.stored(stored)
        if run.shots { Proof.applyShots(&p, results) } else { Proof.applyRan(&p, results) }
        let isWorker = taskOfWorker(paneId: run.pane) != nil
        updateStoredProof(run.pane, Proof.toJSON(p),
                          log: isWorker ? (run.shots ? Proof.shotLog(p) : Proof.ranLog(p)) : "")
    }

    private func proofWaiting(_ pane: String, atMs: Int64, waiting: Bool) {
        guard let stored = storedProof(pane), Proof.storedAt(stored) == atMs else { return }
        var p = Proof.stored(stored)
        guard Proof.setWaiting(&p, waiting) else { return }
        updateStoredProof(pane, Proof.toJSON(p))
    }

    /// A task loaded (or adopted) with proofs whose runs this cortlandd isn't
    /// doing: they ended with the one that started them.
    @discardableResult
    func abandonProofRuns(_ taskId: String) -> Bool {
        guard var task = tasks[taskId] else { return false }
        var changed = false
        for i in task.workers.indices where !task.workers[i].proof.isEmpty {
            if let pane = task.workers[i].paneID?.uuidString.lowercased(), runningProof(pane) { continue }
            var p = Proof.stored(task.workers[i].proof)
            guard Proof.abandonRuns(&p) else { continue }
            task.workers[i].proof = Proof.toJSON(p)
            changed = true
        }
        if changed {
            tasks[taskId] = task
            markTaskDirty(task)
        }
        return changed
    }

    // MARK: - The pane's turn, and its end

    /// A new turn: a plain pane's proof was for the one before.
    func proofSawState(_ s: Session, from previous: AgentState, to next: AgentState) {
        let pane = s.paneId
        guard paneProofs[pane] != nil,
              Proof.startsTurn(previous: previous.rawValue, next: next.rawValue, hookAuthoritative: s.hookAuthoritative)
        else { return }
        cancelProofRuns(pane: pane)
        paneProofs.removeValue(forKey: pane)
        pushPaneProof(pane)
    }

    /// The pane is gone: its proof, what runs for it, and its site go with it.
    func forgetPaneProof(_ pane: String) {
        cancelProofRuns(pane: pane)
        stopProofSite(pane)
        if paneProofs.removeValue(forKey: pane) != nil { pushPaneProof(pane) }
    }

    // MARK: - What a worker changed

    /// Looks at what files the worker's checkout has changed (git status),
    /// and with `mayAsk`, asks it once for proof when it changed some and
    /// sent none.
    func lookAtWorkerFiles(_ pane: String, mayAsk: Bool) {
        guard let ref = taskOfWorker(paneId: pane), let task = tasks[ref.id], !TaskBoard.isQueueTask(task),
              let s = findSession(paneId: pane), s.exit == nil else { return }
        let root = proofRoot(s)
        guard !root.isEmpty else { return }
        _ = runProcessAsync(executable: "/usr/bin/git",
                            arguments: ["-c", "core.fsmonitor=false", "-C", root, "status", "--porcelain=v1", "-z",
                                        "--untracked-files=all", "--ignore-submodules=dirty"],
                            timeoutMs: 10_000, environment: Self.gitEnvironment()) { [weak self] result in
            guard let self, result.terminationStatus == 0,
                  let ref = self.taskOfWorker(paneId: pane), var task = self.tasks[ref.id] else { return }
            let files = Self.porcelainFiles(result.stdout)
            task.workers[ref.index].changed = files
            let w = task.workers[ref.index]
            self.tasks[ref.id] = task
            // Asked once, never twice; after that the inbox line stands in.
            if mayAsk, !files.isEmpty, w.proof.isEmpty, !w.proofAsked,
               let s = self.findSession(paneId: pane), s.exit == nil {
                task.workers[ref.index].proofAsked = true
                self.tasks[ref.id] = task
                self.deliverMail(to: pane, envelope: AgentMail.wrap(from: "", Proof.askText, attributes: [("kind", "proof")]))
                self.logToTask(ref.id, from: "Cortland", to: w.label, kind: "note",
                               text: "Asked once for proof (cortland-ctl proof).")
                return
            }
            self.markTaskDirty(task)
        }
    }

    /// The paths in `git status --porcelain=v1 -z` (a rename's new name).
    static func porcelainFiles(_ out: String) -> [String] {
        var files: [String] = []
        var entries = out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        while let entry = entries.popFirst() {
            guard entry.count > 3 else { continue }
            let status = entry.prefix(2)
            files.append(String(entry.dropFirst(3)))
            if status.contains("R") || status.contains("C") { _ = entries.popFirst() }
        }
        return files
    }

    // MARK: - Run again

    /// `{pane_id, root, proof}` from a card: the proof as the card has it,
    /// since cortlandd drops a pane's at its next turn and when it closes.
    /// Replies once everything ran, with the proof and its new results.
    func handleProofAgain(client: ControlClient, req: [String: JSONValue], paneId: String, callerPane: String?) {
        guard (callerPane ?? "").isEmpty else {
            return replyControl(client, ipcFail("Only the proof card runs a proof again; an agent sends a new one"))
        }
        let clientFd = client.fd
        runProofAgain(paneId, Proof.stored(req["proof"]?.objectValue), root: req["root"]?.stringValue ?? "") { [weak self] p, error in
            guard let self, let c = self.controlClients[clientFd], !c.closed else { return }
            self.replyControl(c, p.map { ipcOk(["proof": .object(Proof.toJSON($0))]) } ?? ipcFail(error))
        }
    }

    private func runProofAgain(_ pane: String, _ pIn: Proof.Submission, root: String,
                               done: @escaping (Proof.Submission?, String) -> Void) {
        guard proofsAgain[pane] == nil else { return done(nil, "It's already running again") }
        guard !runningProof(pane) else { return done(nil, "The agent's proof is still running") }
        var isDirectory: ObjCBool = false
        guard root.hasPrefix("/"), FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            return done(nil, "the agent's checkout isn't here")
        }
        var p = pIn
        let config = Verify.proofConfig(root)
        let commands = Proof.prepareCommands(&p, config)
        var shots = Proof.prepareShots(&p, config)
        guard p.parts.contains(where: { $0.runs || $0.shoots }) else {
            return done(nil, "Nothing in this proof is run by Cortland")
        }
        proofsAgain[pane] = ProofAgain(proof: p, done: done)
        proofSiteRefusal(root, pane: pane) { [weak self] why in
            guard let self, self.proofsAgain[pane] != nil else { return }
            if !why.isEmpty {
                Proof.refuseShots(&p, why)
                shots = []
            }
            let runs = self.proofRuns(pane: pane, root: root, atMs: p.atMs, config: config, commands: commands, shots: shots, again: true)
            self.proofsAgain[pane]?.proof = p
            self.proofsAgain[pane]?.left = runs.count
            if runs.isEmpty { return self.finishProofAgain(pane) }
            for run in runs { self.startProofRun(run) }
        }
    }

    private func proofRanAgain(_ run: ProofRun, _ results: [Proof.Ran]) {
        guard var a = proofsAgain[run.pane] else { return }
        if run.shots { Proof.applyShots(&a.proof, results) } else { Proof.applyRan(&a.proof, results) }
        a.left -= 1
        proofsAgain[run.pane] = a
        if a.left == 0 { finishProofAgain(run.pane) }
    }

    private func finishProofAgain(_ pane: String) {
        guard let a = proofsAgain.removeValue(forKey: pane) else { return }
        // Still the pane's proof: its task, or the window's row, has the new results too.
        if let stored = storedProof(pane), Proof.storedAt(stored) == a.proof.atMs {
            var p = Proof.stored(stored)
            if p.parts.count == a.proof.parts.count {
                for i in p.parts.indices { p.parts[i].ran = a.proof.parts[i].ran }
                p.site = a.proof.site
                let log = [Proof.ranLog(p), Proof.shotLog(p)].filter { !$0.isEmpty }.joined(separator: "\n")
                updateStoredProof(pane, Proof.toJSON(p), log: "Run again from the proof card.\n" + log)
            }
        }
        a.done(a.proof, "")
    }

    /// The pane sent a new proof: what's run again for its last one stops.
    private func cancelProofAgain(_ pane: String) {
        for shots in [false, true] {
            if let run = proofRuns.removeValue(forKey: proofRunKey(pane, shots: shots, again: true)) { stopHelper(run.job) }
        }
        proofsAgain.removeValue(forKey: pane)?.done(nil, "The agent sent a new proof")
    }

    // MARK: - Try it

    func handleProofTry(client: ControlClient, req: [String: JSONValue], paneId: String) {
        guard let s = findSession(paneId: paneId), s.exit == nil else {
            replyControl(client, ipcFail("No such pane: the agent's session has closed"))
            return
        }
        if req["stop"]?.boolValue == true {
            stopProofSite(paneId)
            replyControl(client, ipcOk(["stopped": .bool(true)]))
            return
        }
        let clientFd = client.fd
        startProofSite(paneId, root: proofRoot(s)) { [weak self] url, error in
            guard let self, let c = self.controlClients[clientFd], !c.closed else { return }
            self.replyControl(c, url.isEmpty ? ipcFail(error) : ipcOk(["url": .string(url)]))
        }
    }

    func startProofSite(_ pane: String, root: String, done: @escaping (_ url: String, _ error: String) -> Void) {
        if let site = proofSites[pane], site.ready { return done(site.url, "") }
        stopProofSite(pane)
        proofSiteRefusal(root, pane: pane) { [weak self] why in
            guard let self else { return }
            if !why.isEmpty { return done("", why) }
            let config = Verify.proofConfig(root)
            if config.serve.isEmpty {
                return done("", "no [proof] serve in .cortland/verify.toml, so Cortland can't start the site")
            }
            if config.url.isEmpty {
                return done("", "no [proof] url in .cortland/verify.toml, so Cortland doesn't know where the site answers")
            }
            guard !root.isEmpty, FileManager.default.fileExists(atPath: root) else {
                return done("", "the agent's checkout isn't here")
            }
            let me = self.daemonExecutable()
            let env = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
            // Something there already would be another checkout's site.
            _ = self.runProcessAsync(executable: me, arguments: ["--proof-wait", config.url, "0"], timeoutMs: 10_000,
                                     environment: env) { [weak self] first in
                guard let self else { return }
                if first.terminationStatus == 0 {
                    return done("", "something already answers at \(config.url), so Cortland didn't start this checkout's site there. Stop it, or set another [proof] url.")
                }
                // The serve job's id, known once it has started.
                final class Started { var serve = 0; var settled = false }
                let started = Started()
                let ours = { [weak self] in started.serve > 0 && self?.proofSites[pane]?.serveJob == started.serve }
                let serve = self.runProcessAsync(
                    executable: "/bin/sh", arguments: ["-c", config.serve], timeoutMs: Self.siteLifetimeMs,
                    directory: root, environment: self.proofEnvironment().map { "\($0.key)=\($0.value)" },
                    ownGroup: true, mergeOutput: true, keepTail: true, maxOutputBytes: 64 * 1024
                ) { [weak self] ended in
                    guard let self, ours() else { return }
                    self.stopProofSite(pane)
                    guard !started.settled else { return }
                    started.settled = true
                    var why = "its command ended (exit \(ended.terminationStatus))"
                    let tail = ended.stdout.split(separator: "\n").suffix(12).joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tail.isEmpty { why += ":\n" + tail }
                    done("", "the site didn't start: " + why)
                }
                guard serve > 0 else { return done("", "the site didn't start: its command couldn't start") }
                started.serve = serve
                var site = ProofSiteRun(url: config.url)
                site.serveJob = serve
                self.proofSites[pane] = site
                let wait = self.runProcessAsync(
                    executable: me, arguments: ["--proof-wait", config.url, String(config.serveTimeout)],
                    timeoutMs: (config.serveTimeout + 15) * 1000, environment: env
                ) { [weak self] waited in
                    guard let self, ours(), !started.settled else { return }
                    started.settled = true
                    if waited.terminationStatus == 0 {
                        self.proofSites[pane]?.ready = true
                        return done(config.url, "")
                    }
                    self.stopProofSite(pane)
                    var why = "\(config.url) didn't answer within \(config.serveTimeout) s"
                    let last = waited.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !last.isEmpty { why += " (\(last))" }
                    done("", "the site didn't start: " + why)
                }
                if ours() { self.proofSites[pane]?.waitJob = wait }
            }
        }
    }

    @discardableResult
    func stopProofSite(_ pane: String) -> Bool {
        guard let site = proofSites.removeValue(forKey: pane) else { return false }
        cancelProcessAsync(site.waitJob)
        cancelProcessAsync(site.serveJob)
        return true
    }

    // MARK: - Send it back

    func handleSendBack(client: ControlClient, paneId: String, text: String, callerPane: String?) {
        guard let ref = taskOfWorker(paneId: paneId), var task = tasks[ref.id], mayKnow(client, task: ref.id) else {
            replyControl(client, ipcFail("That pane isn't a task's worker"))
            return
        }
        if TaskBoard.isQueueTask(task) {
            replyControl(client, ipcFail("The queue sends back its own items, from the queue panel"))
            return
        }
        let caller = callerPane ?? ""
        let callerTask = caller.isEmpty ? nil : taskOfWorker(paneId: caller)
        let lead = task.leadPane.uuidString.lowercased()
        guard caller == lead || (callerTask == nil && !client.restricted) else {
            replyControl(client, ipcFail("Only the task's lead, or you, can do that"))
            return
        }
        guard mayDrive(client, worker: task.workers[ref.index]) else {
            replyControl(client, ipcFail(SandboxCaller.paneRefusal))
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            replyControl(client, ipcFail("Invalid arguments for command: task_send_back"))
            return
        }
        let setAside = TaskBoard.sendBack(&task.workers[ref.index])
        tasks[ref.id] = task
        let label = task.workers[ref.index].label
        logToTask(ref.id, from: caller == lead ? "lead" : "you", to: label, kind: "sent back", text: text)
        if setAside { logToTask(ref.id, from: "Cortland", to: label, kind: "note", text: Proof.setAsideText) }
        replyControl(client, ipcOk(taskStatusJSON(tasks[ref.id] ?? task)))
    }
}
