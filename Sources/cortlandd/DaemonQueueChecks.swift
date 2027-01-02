import CortlandCore
import CortlandDaemonProtocol
import Foundation

// The queue's checks, phase 3: a report is looked at for uncommitted work,
// then the item is checking until its checks (gated by the repository's
// heavy-check permit, or one narrow check) come back; failures the worker
// could fix are compared with its pinned base, and only new ones go back in
// the automatic round. Checks no one can run (no window for a session a
// window keeps) wait for one. As cortland-linux's daemonqueue_runner.cpp
// (Checks) and daemonbaseline.cpp.

extension DaemonServer {
    // MARK: - A report

    /// Why a report from worker `w` of task `t` can't count; "" when it can.
    func queueReportRefusal(_ root: String, _ t: TaskBoard.Task, _ w: TaskBoard.Worker) -> String {
        let id = w.role
        let no = "Your report wasn't saved: "
        let item: QueueItem
        switch Queue.loadItem(Queue.queueDir(root), id) {
        case .failure(let e): return no + e.message
        case .success(let x): item = x
        }
        if [.done, .dropped, .stale].contains(item.state) || item.task.isEmpty { return no + "\(id) is already \(item.state.rawValue)." }
        if item.task != t.id || item.workerId != w.id { return no + "\(id) has another worker now." }
        return t.done ? no + "\(id)'s run is over." : ""
    }

    /// A worker reported: first, is its work committed? Anything left goes
    /// back to it, the item as it was, up to Queue.maxCommitRounds times a run;
    /// after that the checks run anyway and the leftover is kept on the item.
    /// One that arrives during that look replaces the one before it.
    /// `claims`: its list (Queue.parseClaims). `done`: "" once the queue has
    /// it, else why it wasn't saved.
    func queueReportCommitted(_ root: String, _ id: String, task: String, worker: String, report: String,
                              claims: [String: JSONValue], done: @escaping (String) -> Void) {
        let run = queueRunner(root)
        let before = run.committing[id]
        run.committing[id] = QueueReportLook(task: task, worker: worker, report: report, claims: claims,
                                             count: (before?.count ?? 0) + 1, done: (before?.done ?? []) + [done])
        if before == nil { queueLookAtReport(root, id) }
    }

    private func queueLookAtReport(_ root: String, _ id: String) {
        let run = queueRunner(root)
        guard let count = run.committing[id]?.count else { return }
        var item = QueueItem(id: id)
        if case .success(let it) = Queue.loadItem(Queue.queueDir(root), id) { item = it }
        // `why`: git's error, or when it could look, what puts its answer in doubt.
        // `head`: the branch's commit, "" when it isn't known.
        let looked: (Bool, [String], String, String) -> Void = { [weak self] ok, files, why, head in
            guard let self, let look = run.committing[id] else { return }
            // Reported again meanwhile, maybe with a commit this look missed.
            if look.count != count { return self.queueLookAtReport(root, id) }
            // Its branch is being moved: looked at once that's done.
            if run.updating.contains(id) { return self.queueAfter(500) { [weak self] in self?.queueLookAtReport(root, id) } }
            run.committing.removeValue(forKey: id)
            let error = self.queueTakeReport(root, id, look, ok: ok, files: files, why: why, head: head)
            look.done.forEach { $0(error) }
        }
        let branch = item.branch
        let withHead: (Bool, [String], String) -> Void = { [weak self] ok, files, why in
            guard let self, !branch.isEmpty else { return looked(ok, files, why, "") }
            self.runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)^{commit}"], currentDirectory: root) {
                looked(ok, files, why, $0.succeeded ? $0.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "")
            }
        }
        let path = item.worktree
        var isDir: ObjCBool = false
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return withHead(false, [], "its worktree \(path.isEmpty ? "isn't known" : path + " is gone")")
        }
        runGitAsync(arguments: ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=dirty"], currentDirectory: path) { res in
            guard res.succeeded else {
                let e = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return withHead(false, [], e.isEmpty ? "git status failed" : e)
            }
            withHead(true, Queue.porcelainEntries(res.stdout).map(\.path), SandboxedGit.filterNote(res.stderr))
        }
    }

    /// Saves a report that was looked at, or sends it back for what isn't
    /// committed. Its checks run, unless they already do or did on this commit.
    /// "" or why it wasn't saved.
    private func queueTakeReport(_ root: String, _ id: String, _ look: QueueReportLook, ok: Bool, files: [String], why: String,
                                 head: String) -> String {
        let run = queueRunner(root)
        let qdir = Queue.queueDir(root)
        // Accepted, retried, stopped or blocked meanwhile: this report is over.
        guard var t = tasks[look.task], let i = t.workerIndex(id: look.worker) else {
            return "Your report wasn't saved: \(id)'s run is over."
        }
        let refusal = queueReportRefusal(root, t, t.workers[i])
        if !refusal.isEmpty { return refusal }
        guard case .success(var it) = Queue.loadItem(qdir, id), [.running, .checking, .review].contains(it.state) else {
            return "Your report wasn't saved: \(id) is already blocked."
        }
        if ok, !files.isEmpty, it.commitRounds < Queue.maxCommitRounds, let pane = t.workers[i].paneID?.uuidString.lowercased() {
            it.commitRounds += 1
            _ = Queue.saveItem(qdir, it)
            let text = Queue.uncommittedMessage(files, filters: why)
            t.workers[i].status = "working"
            tasks[t.id] = t
            saveTask(t)
            deliverMail(to: pane, envelope: AgentMail.wrap(from: "Cortland", text,
                                                           attributes: [("task", t.id), ("kind", "uncommitted")]))
            logToTask(t.id, from: "Cortland", to: t.workers[i].label, kind: "uncommitted", text: text)
            queueChanged(root)
            return ""
        }
        let path = Queue.reportPath(qdir, id)
        guard Queue.writeData(path, Data((look.report + "\n").utf8)) else {
            return "Your report wasn't saved: couldn't write \(path)"
        }
        // Whether the checks under way, or the review, are of this commit.
        let stands: Bool
        switch it.state {
        case .checking:
            stands = ok && files.isEmpty && it.uncommitted.isEmpty && it.commitNote.isEmpty
                && (run.windowWaiting[id] != nil || !head.isEmpty && run.checkRuns[id]?.commit == head)
        case .review: stands = !head.isEmpty && head == queueCheckedCommit(qdir, it)
        default: stands = false
        }
        it.reportClaims = Queue.claimsText(look.claims)
        // Couldn't look: the checks run as before, and the review and you see why.
        let note = ok ? "" : "couldn't check for uncommitted changes: \(why)"
        if stands {
            // What the checks saw uncommitted stays noted.
            if !files.isEmpty { it.uncommitted = files }
            if !note.isEmpty { it.commitNote = note }
            _ = Queue.saveItem(qdir, it)
            queueChanged(root)
            queueTellReviewer(root, it, reportAt: path)
            return ""
        }
        var reviewed = it
        it.uncommitted = files
        it.commitNote = note
        if it.state == .running {
            queueSkipCheckWait(&it)
            Queue.apply(&it, .report)
        } else if it.state == .review {
            let rounds = it.autoRounds
            Queue.apply(&it, .recheck)
            it.autoRounds = rounds  // a recheck you ask for has none; this is the worker's own report
        }
        it.reported = Queue.now(ms: true)
        run.reports[id, default: 0] += 1  // a review's snapshot from before this is stale
        _ = Queue.saveItem(qdir, it)
        // Saved first: a reviewer's pane that closes while the item is in review gets a fresh one.
        if Queue.reviewing(reviewed) { queueStopReview(root, &reviewed, why: "its worker reported again, with a new commit") }
        queueChanged(root)
        queueRunChecks(root, id, commit: head)
        return ""
    }

    /// The commit the checks of an item in review ran on; "" when they didn't, or it isn't known.
    private func queueCheckedCommit(_ qdir: String, _ it: QueueItem) -> String {
        let last = Queue.lastAttempt(qdir, it.id).last
        guard !it.checks.isEmpty, last["report"]?.stringValue == it.reported else { return "" }
        let revision = last["evidence"]?.objectValue?["revision"]?.stringValue ?? ""
        return revision.isEmpty ? last["commit"]?.stringValue ?? "" : revision
    }

    /// A reviewer at work hears that the report it may have read was replaced.
    private func queueTellReviewer(_ root: String, _ it: QueueItem, reportAt path: String) {
        guard Queue.reviewerStarted(it), !queueRunner(root).verdicts.contains(it.id), let t = tasks[it.task],
              let i = queueLatestReviewer(t), let pane = t.workers[i].paneID?.uuidString.lowercased() else { return }
        let text = "The worker replaced its report on \(it.id), with no new commit: your review goes on. Read the new one at \(path)."
        deliverMail(to: pane, envelope: AgentMail.wrap(from: "Cortland", text, attributes: [("task", t.id), ("kind", "review")]))
        logToTask(t.id, from: "Cortland", to: t.workers[i].label, kind: "review", text: text)
    }

    // MARK: - Running them

    /// The item's checks, for its report now: a run of their own once the
    /// repository's permit is free (or one narrow check), after any already
    /// going in its worktree. `commit`: its branch's, read here when not given.
    func queueRunChecks(_ root: String, _ id: String, commit: String = "") {
        let qdir = Queue.queueDir(root)
        guard case .success(let item) = Queue.loadItem(qdir, id) else { return }
        let pane = tasks[item.task]?.workers.first(where: { $0.id == item.workerId })?.paneID?.uuidString.lowercased() ?? ""
        let run = queueRunner(root)
        // Asked for already, for this report: not launched twice. A newer
        // report replaces them: what they find is dropped.
        if run.checking.contains(id), run.checkRuns[id]?.reported == item.reported { return }
        if run.checking.contains(id) {
            gateCancelItem(root: root, item: id)
            queueBaselineCancel(root, id)
        }
        run.windowWaiting.removeValue(forKey: id)
        run.checkGeneration += 1
        let generation = run.checkGeneration
        let trigger = run.checkTrigger.removeValue(forKey: id) ?? ""
        run.checkRuns[id] = QueueCheckRun(generation: generation, reported: item.reported, trigger: trigger, commit: commit)
        run.checking.insert(id)
        if commit.isEmpty, !item.branch.isEmpty {
            runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/\(item.branch)^{commit}"], currentDirectory: root) { r in
                guard r.succeeded, run.checkRuns[id]?.generation == generation else { return }
                run.checkRuns[id]?.commit = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let reported = item.reported
        var call = GateCall()
        call.pane = pane
        call.item = id
        call.queueRoot = root
        call.done = { [weak self] resp, waitedMs in
            guard let self, self.queueRunners[root]?.checkRuns[id]?.generation == generation else { return }
            if resp["not_started"]?.boolValue == true { return self.queueHoldChecks(root, id) }
            // Failures the worker could fix are compared with the pinned base
            // first; the item stays checking meanwhile.
            if self.queueCompareWithBase(root, id, generation: generation, reported: reported, resp: resp,
                                         waitedMs: waitedMs) { return }
            self.queueSettleChecks(root, id, generation: generation, reported: reported, resp: resp,
                                   waitedMs: waitedMs, base: nil)
        }
        // Still wanted when its turn comes: still checking this report.
        call.alive = { [weak self] in
            guard let self, let q = self.queueRunners[root], q.checkRuns[id]?.generation == generation else { return false }
            var wanted = false
            if case .success(let it) = Queue.loadItem(qdir, id) { wanted = it.state == .checking && it.reported == reported }
            if !wanted {
                q.checking.remove(id)
                q.checkRuns.removeValue(forKey: id)
            }
            return wanted
        }
        let note: (String) -> Void = { [weak self] text in
            guard let self, !text.isEmpty, self.queueRunners[root]?.checkRuns[id]?.generation == generation,
                  case .success(let it) = Queue.loadItem(qdir, id), self.tasks[it.task] != nil else { return }
            self.logToTask(it.task, from: "Cortland", to: "", kind: "note", text: "\(id)'s checks\(text)")
        }
        let full: (String) -> Void = { [weak self] why in
            guard let self else { return }
            if !why.isEmpty { note(" run in full: " + why) }
            self.gatedChecks(call, label: id, joinRunning: false) { granted, reason in
                if !granted && !reason.isEmpty { note(" wait their turn: " + reason) }
            }
        }
        // Asked for by you (Recheck, Update and recheck): always every check.
        if !trigger.isEmpty { return full("") }
        queueNarrowOr(call, base: item.baseCommit, worktree: item.worktree, started: { note(": " + $0) }, full: full)
    }

    /// One narrow check instead of the full ones, when the repository's
    /// verify.toml has narrow rules, the pane is in its worktree, nothing
    /// else waits or runs there, and the whole change since `base` is in one
    /// rule's folders. Otherwise (or when it doesn't run to an end) `full`.
    func queueNarrowOr(_ call: GateCall, base: String, worktree: String, started: ((String) -> Void)?,
                       full: @escaping (String) -> Void) {
        guard !call.pane.isEmpty, let s = findSession(paneId: call.pane), !base.isEmpty, !worktree.isEmpty else {
            return full("")
        }
        let checkout = Verify.cleanPath(worktree)
        let fileRoot = Verify.repoFileRoot(checkout, repository: Verify.mainRepository(checkout))
        let file = Verify.readRepoFile(fileRoot)
        guard file.error.isEmpty, !file.settings.narrow.isEmpty else { return full("") }
        let canonical = (checkout as NSString).resolvingSymlinksInPath
        let inDir = (CheckGate.checkoutOf(s.checkoutDirectory) as NSString).resolvingSymlinksInPath
        guard inDir == canonical else { return full("its pane isn't in its worktree") }
        let busy = "other checks wait or run in its worktree"
        if gateBusy(checkout) { return full(busy) }
        let rules = file.settings.narrow
        let sandboxed = Verify.Confinement.applies(headlessChecks.environment.confine(checkout, call.pane))
        Verify.narrowFor(checkout, base: base, rules: rules, fileRoot: fileRoot, sandboxed: sandboxed, git: { [weak self] args, env, next in
            guard let self else { return next(nil) }
            self.headlessChecks.environment.gitEnv(checkout, args, env, next)
        }) { [weak self] n in
            guard let self, call.alive() else { return }
            guard n.ok else { return full(n.why) }
            if self.gateBusy(checkout) { return full(busy) }
            guard let s = self.findSession(paneId: call.pane) else { return full("") }
            let what = "only \(n.rule.check) runs, without waiting for heavy checks: the whole change since "
                + "\(String(base.prefix(12))) (\(n.files == 1 ? "1 file" : "\(n.files) files")) is in "
                + n.rule.paths.joined(separator: ", ")
            DaemonLog.write("checks for \(checkout): \(what)")
            started?(what)
            var call = call
            self.ownRunBegin(&call, sinceMs: currentEpochMs())
            let answer: ([String: JSONValue]) -> Void = { [weak self, call] resp in
                self?.ownRunEnd(call)
                if resp["ok"]?.boolValue == true { return call.done(resp, 0) }
                // It didn't run to an end. Nothing is known from it.
                guard call.alive() else { return }
                full(resp["error"]?.stringValue ?? "")
            }
            if self.ownsChecks(s) {
                return self.findRepositoryRootAsync(from: s.checkoutDirectory) { [weak self] root in
                    guard let self else { return }
                    self.headlessChecks.runNarrow(call.pane, root: root ?? "", base: base) { reply in
                        answer(Self.checksResponse(reply))
                    }
                }
            }
            guard self.queueHasWindow else {
                self.ownRunEnd(call)
                return full("")
            }  // no window runs either: they're held (gateLaunch)
            self.forwardToWindow(nil, request: ["action": .string("verify_narrow"), "pane_id": .string(call.pane),
                                                "base": .string(base)], callerPane: nil, onResponse: answer)
        }
    }

    // MARK: - The base

    /// Compares the failures the worker could fix with its pinned base, then
    /// settles. False when there's nothing to compare: settle as it is.
    func queueCompareWithBase(_ root: String, _ id: String, generation: Int, reported: String,
                              resp: [String: JSONValue], waitedMs: Int) -> Bool {
        guard resp["ok"]?.boolValue == true, let res = resp["result"]?.objectValue else { return false }
        let evidence = Self.decodeJSON(Verify.Evidence.self, res["evidence"]) ?? Verify.Evidence()
        if evidence.inputsChanged { return false }  // stale: nothing to compare
        let checks = (res["checks"]?.arrayValue ?? []).compactMap { Self.decodeJSON(Verify.CheckJSON.self, $0) }
        let through = BaseComparison.baselineThrough(checks)
        if through == 0 { return false }  // passed, or nothing the base could explain
        let qdir = Queue.queueDir(root)
        guard case .success(let item) = Queue.loadItem(qdir, id), item.state == .checking,
              item.reported == reported else { return false }
        let baseCommit = item.baseCommit
        let settle: (BaseComparison) -> Void = { [weak self] c in
            self?.queueSettleChecks(root, id, generation: generation, reported: reported, resp: resp,
                                    waitedMs: waitedMs, base: c)
        }
        let unknown: (String) -> Bool = { why in
            settle(BaseComparison.compare(itemChecks: checks, base: nil, baseCommit: baseCommit, unknownWhy: why))
            return true
        }
        let refusal = BaseComparison.baselineRefusal(baseCommit: baseCommit, uncommitted: item.uncommitted,
                                                     commitNote: item.commitNote, evidence: evidence)
        if !refusal.isEmpty { return unknown(refusal) }
        let pane = queueWorkerPane(item)
        guard !pane.isEmpty else { return unknown("the worker's pane is gone, so the base can't run as its checks did") }
        let key = BaseComparison.baselineKey(baseCommit: baseCommit, config: evidence.config,
                                             environment: evidence.environment,
                                             sandboxed: findSession(paneId: pane)?.sandbox != nil)
        if let kept = Queue.loadBaseline(qdir, key: key, through: through) {
            let why = BaseComparison.baselineIncomparable(itemEvidence: evidence, outcome: .ran(kept),
                                                          baseCommit: baseCommit, through: through)
            var c = BaseComparison.compare(itemChecks: checks, base: kept, baseCommit: baseCommit, unknownWhy: why)
            if why.isEmpty { c.state = "reused" }
            c.base = kept
            settle(c)
            return true
        }
        let dir = (Queue.baselineRunsDir(qdir) as NSString)
            .appendingPathComponent(id + "-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased())
        let run = queueRunner(root)
        run.baselines[id] = QueueBaselineRun(generation: generation, dir: dir, pane: pane)
        DaemonLog.write("queue \(root): \(id)'s failures are compared with its base \(baseCommit.prefix(12)) in \(dir)")
        let setUp: (String) -> Void = { [weak self] error in
            guard let self else { return }
            let q = self.queueRunner(root)
            guard q.baselines[id]?.generation == generation, q.baselines[id]?.dir == dir else {
                return self.queueBaselineRemove(root, dir)
            }
            if !error.isEmpty {
                q.baselines.removeValue(forKey: id)
                self.queueBaselineRemove(root, dir)
                settle(BaseComparison.compare(itemChecks: checks, base: nil, baseCommit: baseCommit,
                                              unknownWhy: "the base couldn't be set up: \(error)"))
                return
            }
            var call = GateCall()
            call.pane = pane
            call.item = id
            call.queueRoot = root
            call.alive = { [weak self] in
                guard let self, let q = self.queueRunners[root] else { return false }
                let wanted = q.checkRuns[id]?.generation == generation && q.baselines[id]?.generation == generation
                if !wanted { self.queueBaselineCancel(root, id) }
                return wanted
            }
            let narrow = evidence.narrow?.check ?? ""
            call.launch = { [weak self] answer in
                guard let self, let s = self.findSession(paneId: pane) else { return answer(ipcFail("the worker's pane is gone")) }
                if self.ownsChecks(s) {
                    return self.findRepositoryRootAsync(from: s.checkoutDirectory) { [weak self] wroot in
                        guard let self else { return answer(ipcFail("cortlandd is ending")) }
                        self.headlessChecks.runBaseline(root: wroot ?? "", dir: dir, through: through, narrow: narrow, pane: pane) { outcome in
                            switch outcome {
                            case .failed(let e): answer(ipcFail(e))
                            case .ran(let r): answer(ipcOk(Self.encodedJSON(r).objectValue ?? [:]))
                            }
                        }
                    }
                }
                guard self.queueHasWindow else { return answer(ipcFail("No window attached")) }
                var req: [String: JSONValue] = ["action": .string("verify_baseline"), "pane_id": .string(pane),
                                                "dir": .string(dir), "through": .number(Double(through))]
                if !narrow.isEmpty {
                    req["action"] = .string("verify_narrow_baseline")
                    req["narrow"] = .string(narrow)
                }
                self.forwardToWindow(nil, request: req, callerPane: nil, onResponse: answer)
            }
            call.done = { [weak self] base, _ in
                guard let self else { return }
                let q = self.queueRunner(root)
                guard q.baselines[id]?.generation == generation, q.baselines[id]?.dir == dir else { return }
                q.baselines.removeValue(forKey: id)
                self.queueBaselineRemove(root, dir)
                let outcome: Verify.BaselineOutcome
                var kept = Verify.BaselineResult()
                if base["ok"]?.boolValue == true, let r = Self.decodeJSON(Verify.BaselineResult.self, base["result"]) {
                    kept = Self.keptBase(r)
                    outcome = .ran(kept)
                } else {
                    outcome = .failed(base["error"]?.stringValue ?? "")
                }
                let why = BaseComparison.baselineIncomparable(itemEvidence: evidence, outcome: outcome,
                                                              baseCommit: baseCommit, through: through)
                var c = BaseComparison.compare(itemChecks: checks, base: kept, baseCommit: baseCommit, unknownWhy: why)
                if case .ran = outcome { c.base = kept }
                if why.isEmpty, !Queue.saveBaseline(qdir, key: key, through: through, result: kept) {
                    DaemonLog.write("queue \(root): \(id)'s base result couldn't be kept")
                }
                settle(c)
            }
            if !narrow.isEmpty { return self.gateLaunch(0, call, waitedMs: 0) }
            self.gateEnter(call, worktree: dir, label: id + " (base)", joinRunning: false) { [weak self] granted, reason in
                guard let self, !granted, !reason.isEmpty, case .success(let it) = Queue.loadItem(qdir, id),
                      self.tasks[it.task] != nil else { return }
                self.logToTask(it.task, from: "Cortland", to: "", kind: "note",
                               text: "\(id)'s checks on its base wait their turn: \(reason)")
            }
        }
        try? FileManager.default.createDirectory(atPath: (dir as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        runGitAsync(arguments: ["cat-file", "-e", baseCommit + "^{commit}"], currentDirectory: root) { [weak self] c in
            guard let self else { return }
            guard c.succeeded else {
                return setUp("the pinned base commit \(baseCommit.prefix(12)) isn't in the repository")
            }
            // A phase's base is the work of the agent before it.
            self.inBackground({ AgentWorktree.addOptions(root: root, path: dir, branch: nil, commit: baseCommit) }) { [weak self] safe in
                guard let self else { return }
                let options: [String]
                switch safe {
                case .failure(let refusal): return setUp(refusal.why)
                case .success(let o): options = o
                }
                self.runGitAsync(arguments: options + ["worktree", "add", "--detach", "--quiet", dir, baseCommit], currentDirectory: root,
                                 isMutatingWorktree: true, timeoutMs: 300_000) { g in
                    let e = g.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    setUp(g.succeeded ? "" : "git worktree add failed: \(e.prefix(500))")
                }
            }
        }
        return true
    }

    /// A base result as kept: passed checks without their output, the rest's cut.
    static func keptBase(_ r: Verify.BaselineResult) -> Verify.BaselineResult {
        var out = r
        out.checks = r.checks.map { c in
            var c = c
            if c.state == "passed" {
                c.outputTail = ""
            } else {
                let bytes = Data(c.outputTail.utf8)
                if bytes.count > Queue.attemptOutputBytes {
                    c.outputTail = String(decoding: bytes.suffix(Queue.attemptOutputBytes), as: UTF8.self)
                }
            }
            return c
        }
        return out
    }

    static func decodeJSON<T: Decodable>(_ type: T.Type, _ value: JSONValue?) -> T? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func queueBaselineCancel(_ root: String, _ id: String) {
        guard let run = queueRunners[root], let b = run.baselines.removeValue(forKey: id) else { return }
        let why = "its item's checks aren't wanted any more"
        if let s = findSession(paneId: b.pane), ownsChecks(s) {
            headlessChecks.stopBaseline(b.dir, why: why)
        } else if findSession(paneId: b.pane) != nil, queueHasWindow {
            forwardToWindow(nil, request: ["action": .string("verify_baseline_stop"), "dir": .string(b.dir),
                                           "why": .string(why)], callerPane: nil, onResponse: { _ in })
        }
        let dir = b.dir
        checksLater.append { [weak self] in self?.queueBaselineRemove(root, dir) }
    }

    /// Removes a base worktree the queue made (only one under baseline-runs).
    func queueBaselineRemove(_ root: String, _ dir: String) {
        let runs = Verify.cleanPath(Queue.baselineRunsDir(Queue.queueDir(root)))
        let d = Verify.cleanPath(dir)
        guard d.hasPrefix(runs + "/"), !d.dropFirst(runs.count + 1).contains("/") else { return }
        runGitAsync(arguments: ["worktree", "remove", "--force", d], currentDirectory: root, isMutatingWorktree: true) {
            [weak self] _ in
            if FileManager.default.fileExists(atPath: d) { try? FileManager.default.removeItem(atPath: d) }
            self?.runGitAsync(arguments: ["worktree", "prune"], currentDirectory: root, isMutatingWorktree: true) { _ in }
        }
    }

    /// Base worktrees an earlier cortlandd left.
    func queueBaselineSweep(_ root: String) {
        let runs = Queue.baselineRunsDir(Queue.queueDir(root))
        let left = (try? FileManager.default.contentsOfDirectory(atPath: runs)) ?? []
        for name in left {
            DaemonLog.write("queue \(root): removing base worktree \(name) left by an earlier cortlandd")
            queueBaselineRemove(root, (runs as NSString).appendingPathComponent(name))
        }
    }

    // MARK: - Settling

    func queueSettleChecks(_ root: String, _ id: String, generation: Int, reported: String, resp: [String: JSONValue],
                           waitedMs: Int, base: BaseComparison?) {
        // Stopped by the handoff to a newer cortlandd: the item stays
        // checking, and that one runs its checks again (queueRecoverChecks).
        if handedOff { return }
        let run = queueRunner(root)
        // Older checks than the item's now (a retry, a new report): not this report's.
        guard run.checkRuns[id]?.generation == generation else { return }
        let trigger = run.checkRuns[id]?.trigger ?? ""
        let commit = run.checkRuns[id]?.commit ?? ""
        run.checking.remove(id)
        run.checkRuns.removeValue(forKey: id)
        let qdir = Queue.queueDir(root)
        guard case .success(var it) = Queue.loadItem(qdir, id), it.state == .checking, it.reported == reported else { return }
        it.checked = Queue.now()
        it.checksWaitMs = waitedMs
        var tail = ""
        var repairDetail = ""
        var outcome = ""
        var comparison: JSONValue?
        var held: [String] = []
        if resp["ok"]?.boolValue != true {
            let error = resp["error"]?.stringValue ?? ""
            if error.hasPrefix("No checks") {
                Queue.apply(&it, .checksPass)
                it.checks = "none"
                it.checksDetail = ""
                outcome = "none"
            } else {
                // They couldn't run: that's for you to see, not the worker.
                it.autoRounds = Queue.maxAutoRounds
                Queue.apply(&it, .checksFail, reason: "checks couldn't run: \(error)")
                it.checksDetail = error
                outcome = "couldnt_run"
            }
        } else {
            let res = resp["result"]?.objectValue ?? [:]
            let evidence = Self.decodeJSON(Verify.Evidence.self, res["evidence"]) ?? Verify.Evidence()
            let checks = (res["checks"]?.arrayValue ?? []).compactMap { Self.decodeJSON(Verify.CheckJSON.self, $0) }
            let o = Queue.checksOutcome(checks)
            tail = o.tail
            let pass = (res["failed"]?.intValue ?? 0) == 0 && o.failed.isEmpty && o.waited.isEmpty
                && o.intermittent.isEmpty && res["status"]?.stringValue != "failed"
            // A check whose tool couldn't start its own sandbox is yours: never sent to the worker.
            let nested = it.ranSandboxed != "true" ? [] : checks.filter { $0.nestedSandbox == true }.map(\.name)
            held = nested
            let nestedReason = nested.isEmpty ? ""
                : "checks failed (\(nested.joined(separator: ", "))): \(Queue.nestedSandboxReason)"
            if evidence.inputsChanged {
                // About neither version: not a pass or a failure. Yours, to run again.
                it.autoRounds = Queue.maxAutoRounds
                it.checksDetail = "the worktree changed while the checks ran (commit \(evidence.revision.prefix(12)) to "
                    + "\(evidence.revisionAfter.prefix(12))); their result is stale and wasn't used"
                tail = ""
                Queue.apply(&it, .checksFail, reason: "checks' result is stale: \(it.checksDetail)")
                outcome = "stale"
            } else if pass {
                Queue.apply(&it, .checksPass)
                it.checksDetail = ""
                outcome = "pass"
            } else if o.nothingToFix {
                // A lock wait gave up, or a test failed and passed alone: nothing for the worker to change.
                it.autoRounds = Queue.maxAutoRounds
                it.checksDetail = (o.intermittent + o.waited).joined(separator: "; ")
                Queue.apply(&it, .checksFail, reason: !nested.isEmpty ? nestedReason : o.intermittent.isEmpty
                    ? "checks couldn't finish: \(it.checksDetail)"
                    : "checks failed, suspected intermittent: \(it.checksDetail)")
                outcome = !nested.isEmpty ? "nested_sandbox" : o.intermittent.isEmpty ? "waited" : "intermittent"
            } else {
                // Only regressions go back to the worker; the rest are the review's and yours.
                let cmp = base ?? BaseComparison.compare(itemChecks: checks, base: nil, baseCommit: it.baseCommit,
                                                         unknownWhy: "none of its failures is one the base could explain")
                comparison = Self.encodedJSON(cmp)
                let detail = cmp.failures.map { "\($0.label): \($0.kind) (\($0.why))" }
                it.checksDetail = (detail.isEmpty ? o.failed + o.intermittent + o.waited : detail).joined(separator: "; ")
                var repair = cmp
                repair.failures.removeAll { nested.contains($0.check) }
                if repair.hasRegression {
                    repairDetail = repair.regressionDetail
                    tail = Queue.regressionTail(checks, repair)
                    Queue.apply(&it, .checksFail, reason: nestedReason.isEmpty ? ""
                        : "\(nestedReason) Also new: \(repair.labels("regression").joined(separator: ", ")).")
                    outcome = "fail"
                } else {
                    it.autoRounds = Queue.maxAutoRounds
                    tail = ""
                    Queue.apply(&it, .checksFail, reason: !nested.isEmpty ? nestedReason
                        : "checks failed, nothing shown new against the base "
                        + "\(it.baseCommit.isEmpty ? "(none pinned)" : String(it.baseCommit.prefix(12))): \(cmp.summary)")
                    outcome = !nested.isEmpty ? "nested_sandbox" : cmp.labels("unknown").isEmpty ? "not_new" : "unknown"
                }
            }
        }
        // Every attempt kept, whatever came of it.
        var attempt = Queue.checkAttempt(it, response: resp, waitedMs: waitedMs, outcome: outcome)
        if let comparison { attempt["baseline"] = comparison }
        // Checks kept from the worker for the person: queue why says which, and why.
        if !held.isEmpty {
            attempt["nested_sandbox"] = .object(["checks": .array(held.map { .string($0) }),
                                                 "why": .string(Queue.nestedSandboxReason)])
        }
        attempt["trigger"] = .string(trigger.isEmpty ? "report" : trigger)
        if !commit.isEmpty { attempt["commit"] = .string(commit) }
        let why = Queue.appendAttempt(qdir, id, attempt)
        if !why.isEmpty, tasks[it.task] != nil {
            logToTask(it.task, from: "Cortland", to: "", kind: "note", text: "\(id)'s checks couldn't be kept: \(why)")
        }
        // Each check's result, for the panel's Check output.
        if let data = Queue.encodeLine(resp["result"]?.objectValue?["checks"] ?? .array([])) {
            _ = Queue.writeData(Queue.checksResultsPath(qdir, id), data)
        }
        // Passed (or nothing to check): the agent review, pending from now so
        // it's never yours while its reviewer starts.
        let review = it.state == .review && (it.checks == "pass" || it.checks == "none")
        if review && queueCanReview(root, it) { it.reviewPending = Queue.now(ms: true) }
        _ = Queue.saveItem(qdir, it)
        queueChanged(root)
        if review {
            queueStartReview(root, id)
        } else if it.state == .review {
            queueNeedsYou(root, it, pane: queueWorkerPane(it), kind: "review")
        }
        queueScanWeakened(root, id)  // when no agent reviews it
        // The automatic round: the failure goes back to the same worker.
        if it.state == .running, var t = tasks[it.task], let i = t.workerIndex(id: it.workerId),
           let pane = t.workers[i].paneID?.uuidString.lowercased() {
            let text = Queue.failureMessage(repairDetail.isEmpty ? it.checksDetail : repairDetail, tail: tail)
            t.workers[i].status = "working"
            tasks[t.id] = t
            saveTask(t)
            deliverMail(to: pane, envelope: AgentMail.wrap(from: "Cortland", text, attributes: [("task", t.id), ("kind", "checks")]))
            logToTask(t.id, from: "Cortland", to: t.workers[i].label, kind: "checks", text: text)
        }
        queueTick(root)
    }

    // MARK: - No window to run them

    func queueHoldChecks(_ root: String, _ id: String) {
        let run = queueRunner(root)
        let trigger = run.checkRuns.removeValue(forKey: id)?.trigger ?? ""
        run.checking.remove(id)
        guard case .success(let it) = Queue.loadItem(Queue.queueDir(root), id), it.state == .checking else { return }
        run.windowWaiting[id] = trigger
        queueNoteStep(root, id, "checks_held")
        DaemonLog.write("queue \(root): \(id)'s checks wait for a window to run in")
        if tasks[it.task] != nil {
            logToTask(it.task, from: "Cortland", to: "", kind: "note",
                      text: "\(id)'s checks wait: no Cortland window is open to run them. They start once one is.")
        }
        queueChanged(root)
        queueTick(root)
    }

    /// A window attached: checks held for one run, oldest report first.
    func queueRunHeldChecks() {
        guard queueHasWindow else { return }
        for root in Array(queueRunners.keys) {
            guard let run = queueRunners[root] else { continue }
            var held: [QueueItem] = []
            for id in Array(run.windowWaiting.keys) {
                if case .success(let it) = Queue.loadItem(Queue.queueDir(root), id), it.state == .checking {
                    held.append(it)
                } else {
                    run.windowWaiting.removeValue(forKey: id)
                }
            }
            for it in held.sorted(by: { $0.reported < $1.reported }) {
                if let trigger = run.windowWaiting.removeValue(forKey: it.id), !trigger.isEmpty {
                    run.checkTrigger[it.id] = trigger
                }
                queueRunChecks(root, it.id)
                queueChanged(root)
            }
        }
    }

    /// Items an earlier cortlandd left checking: their checks run again,
    /// oldest report first; what its base comparisons left is removed.
    func queueRecoverChecks(_ root: String) {
        queueBaselineSweep(root)
        let run = queueRunner(root)
        let left = Queue.loadItems(Queue.queueDir(root)).filter { $0.state == .checking && !run.checking.contains($0.id) }
        for it in left.sorted(by: { $0.reported < $1.reported }) {
            DaemonLog.write("queue \(root): \(it.id) was checking when Cortland stopped: its checks run again")
            queueRunChecks(root, it.id)
        }
    }

    /// Its checks aren't wanted any more (dropped): those waiting go, a base run stops.
    func queueCancelChecks(_ root: String, _ id: String) {
        guard let run = queueRunners[root] else { return }
        run.checking.remove(id)
        run.checkRuns.removeValue(forKey: id)
        run.windowWaiting.removeValue(forKey: id)
        run.checkTrigger.removeValue(forKey: id)
        gateCancelItem(root: root, item: id)
        queueBaselineCancel(root, id)
    }

    /// Why updating `it` would leave an item behind that started on its branch.
    func queueBuiltOnError(_ root: String, _ it: QueueItem) -> String {
        let starting = queueRunners[root]?.starting ?? []
        for x in Queue.loadItems(Queue.queueDir(root)) where x.id != it.id {
            if x.base == it.branch && Queue.started(x.state) {
                return "\(x.id) started on \(it.id)'s branch already: updating it would leave \(x.id) behind"
            }
            if starting.contains(x.id) && x.after.contains(it.id) {
                return "\(x.id) is starting after \(it.id): updating it would leave \(x.id) behind"
            }
        }
        return ""
    }

    // MARK: - Recheck, and update onto the base

    /// queue_recheck and queue_update_base: its checks again, as the worktree
    /// is, or after replaying its branch onto where its base branch is now
    /// (the commits you were shown: expect_head, expect_onto). Never an
    /// uncommitted file, never the base by itself.
    func queueRecheck(client: ControlClient, root: String, item it: QueueItem, update: Bool, req: [String: JSONValue],
                      underReview: String) {
        let fail: (String) -> Void = { [weak self] e in self?.replyControl(client, ipcFail(e)) }
        if !underReview.isEmpty { return fail(underReview) }
        guard it.state == .review else {
            return fail("\(it.id) is \(it.state.rawValue): \(update ? "update" : "recheck") is for an item in review")
        }
        if it.checks.isEmpty || it.checks == "none" { return fail("\(it.id) has no checks to run again") }
        let run = queueRunner(root)
        if run.updating.contains(it.id) { return fail("\(it.id) is being updated onto its base already") }
        var isDir: ObjCBool = false
        guard !it.worktree.isEmpty, FileManager.default.fileExists(atPath: it.worktree, isDirectory: &isDir), isDir.boolValue else {
            return fail("\(it.id)'s worktree is gone: retry it instead")
        }
        if queueWorkerPane(it).isEmpty {
            return fail("\(it.id)'s worker's pane is gone, and its checks run there: resume it first")
        }
        let expectHead = (req["expect_head"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let expectOnto = (req["expect_onto"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if update {
            if expectHead.isEmpty || expectOnto.isEmpty {
                return fail("update needs expect_head and expect_onto: the branch's commit and its base branch's, as you "
                    + "were shown them (checks_explain.update)")
            }
            if !it.prUrl.isEmpty { return fail("\(it.id) has a PR (\(it.prUrl)): update the PR's branch there, not under it") }
            if it.baseCommit.isEmpty { return fail("\(it.id) has no pinned base to update from") }
            let e = queueBuiltOnError(root, it)
            if !e.isEmpty { return fail(e) }
            run.updating.insert(it.id)
            queueChanged(root)
        }
        let qdir = Queue.queueDir(root)
        let iid = it.id, task = it.task, reported = it.reported, wt = it.worktree, branch = it.branch, from = it.baseCommit
        let itemBase = it.base
        func git(_ dir: String, _ args: [String], _ next: @escaping (ProcessResult) -> Void) {
            runGitAsync(arguments: args, currentDirectory: dir, isMutatingWorktree: args.first == "rebase"
                || args.contains("rebase"), timeoutMs: 120_000, completion: next)
        }
        func trimmed(_ r: ProcessResult) -> String { r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        // What came of it: error (refused or failed: nothing changed), outcome, files, heads.
        let finish: (String, String, [String], String, String, String) -> Void = {
            [weak self] error, outcome, files, headBefore, headAfter, onBranch in
            guard let self else { return }
            let q = self.queueRunner(root)
            q.updating.remove(iid)
            if update && outcome != "refused" {
                var entry: [String: JSONValue] = [
                    "by": .string("you"), "branch": .string(onBranch), "from": .string(from), "onto": .string(expectOnto),
                    "head_before": .string(headBefore), "outcome": .string(outcome),
                ]
                if !headAfter.isEmpty { entry["head_after"] = .string(headAfter) }
                if !files.isEmpty { entry["files"] = .array(files.map { .string($0) }) }
                if !error.isEmpty { entry["why"] = .string(error) }
                Queue.appendBaseUpdate(qdir, iid, entry)
            }
            if update { self.queueTick(root) }
            let answer = { [weak self] (o: [String: JSONValue]) in
                guard let self, !client.closed else { return }
                self.replyControl(client, o)
            }
            if !error.isEmpty {
                self.queueChanged(root)
                return answer(ipcFail(error))
            }
            guard case .success(var cur) = Queue.loadItem(qdir, iid), cur.task == task, cur.reported == reported,
                  cur.state == .review, !Queue.reviewing(cur) else {
                self.queueChanged(root)
                return answer(ipcFail(update ? "\(iid) changed while it was updated: the branch is at \(headAfter.prefix(12)) now; look again"
                    : "\(iid) changed meanwhile: look again"))
            }
            if update { cur.baseCommit = expectOnto }
            var e = ""
            guard Queue.apply(&cur, .recheck, error: &e) else { return answer(ipcFail(e)) }
            if case .failure(let err) = Queue.saveItem(qdir, cur) { return answer(ipcFail(err.message)) }
            q.checkTrigger[iid] = update ? "update" : "recheck"
            if self.tasks[cur.task] != nil {
                self.logToTask(cur.task, from: "you", to: "", kind: "note", text: update
                    ? "\(iid) updated onto \(onBranch) (\(expectOnto.prefix(12)), was \(from.prefix(12))): its branch is at "
                        + "\(headAfter.prefix(12)) now (was \(headBefore.prefix(12))); its checks run again."
                    : "\(iid)'s checks run again, as you asked.")
            }
            self.queueRunChecks(root, iid)
            self.queueChanged(root)
            var out: [String: JSONValue] = ["id": .string(iid), "state": .string(cur.state.rawValue), "rechecking": .bool(true)]
            if update {
                out["base_commit"] = .string(expectOnto)
                out["head_before"] = .string(headBefore)
                out["head_after"] = .string(headAfter)
            }
            answer(ipcOk(out))
        }
        let rebase: (String) -> Void = { [weak self] onBranch in
            guard self != nil else { return }
            let refused = { (why: String) in finish(why, "refused", [], "", "", onBranch) }
            git(wt, ["symbolic-ref", "--quiet", "--short", "HEAD"]) { on in
                let on = trimmed(on)
                guard on == branch else {
                    return refused("\(iid)'s worktree isn't on its branch \(branch) (it's on \(on.isEmpty ? "a detached HEAD" : on)): nothing changed")
                }
                git(wt, ["rev-parse", "HEAD"]) { h in
                    let headBefore = trimmed(h)
                    guard headBefore == expectHead else {
                        return refused("\(iid)'s branch moved since you looked (it's at \(headBefore.prefix(12)), not \(expectHead.prefix(12))): look again")
                    }
                    let refusedAt = { (why: String) in finish(why, "refused", [], headBefore, "", onBranch) }
                    git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/\(onBranch)^{commit}"]) { t in
                        let tip = trimmed(t)
                        guard tip == expectOnto else {
                            return refusedAt("\(onBranch) moved since you looked (it's at \(tip.isEmpty ? "nothing" : String(tip.prefix(12))), not \(expectOnto.prefix(12))): look again")
                        }
                        git(root, ["merge-base", "--is-ancestor", from, tip]) { a in
                            guard a.succeeded else {
                                return refusedAt("\(onBranch) no longer holds the pinned base \(from.prefix(12)) (rewritten?): nothing changed")
                            }
                            git(root, ["merge-base", "--is-ancestor", from, headBefore]) { b in
                                guard b.succeeded else {
                                    return refusedAt("\(iid)'s branch isn't built on its pinned base \(from.prefix(12)): nothing changed")
                                }
                                git(wt, ["-c", "rebase.autoStash=false", "rebase", "--no-update-refs", "--onto", expectOnto, from]) { rb in
                                    if rb.succeeded {
                                        return git(wt, ["rev-parse", "HEAD"]) { after in
                                            finish("", "updated", [], headBefore, trimmed(after), onBranch)
                                        }
                                    }
                                    // A conflict (or any failure): put it back as it was.
                                    git(wt, ["diff", "--name-only", "--diff-filter=U"]) { d in
                                        let files = d.stdout.split(separator: "\n").map(String.init)
                                        git(wt, ["rebase", "--abort"]) { _ in
                                            git(wt, ["rev-parse", "HEAD"]) { back in
                                                let back = trimmed(back)
                                                let errText = rb.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                                                let reason = errText.isEmpty ? trimmed(rb) : errText
                                                var error = files.isEmpty
                                                    ? "Updating \(iid) onto \(onBranch) (\(expectOnto.prefix(12))) failed: \(reason.split(separator: "\n").first.map(String.init) ?? "")"
                                                    : "Updating \(iid) onto \(onBranch) (\(expectOnto.prefix(12))) conflicts in \(files.joined(separator: ", "))"
                                                error += back == headBefore
                                                    ? ": nothing changed, the branch is still at \(headBefore.prefix(12)). Resolve it by hand in its worktree, or send it back for the worker to update."
                                                    : ": the branch couldn't be put back (it's at \(back.prefix(12)), was \(headBefore.prefix(12))): look at its worktree."
                                                finish(error, "conflict", files, headBefore, "", onBranch)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        git(wt, ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=dirty"]) { [weak self] st in
            guard let self else { return }
            guard st.succeeded else {
                return finish("couldn't look at \(iid)'s worktree: \(st.stderr.trimmingCharacters(in: .whitespacesAndNewlines))",
                              "refused", [], "", "", itemBase)
            }
            let files = Queue.porcelainEntries(st.stdout).map(\.path)
            if !files.isEmpty {
                let filters = SandboxedGit.filterNote(st.stderr)
                return finish("\(iid)'s worktree has uncommitted changes (\(Queue.uncommittedList(files))): commit or remove them "
                    + "first; Cortland never discards them, and checks of them wouldn't stand for its commit"
                    + (filters.isEmpty ? "" : ". \(filters)"),
                              "refused", files, "", "", itemBase)
            }
            guard update else { return finish("", "", [], "", "", itemBase) }
            if !itemBase.isEmpty { return rebase(itemBase) }
            self.queueGitFacts(root) { facts in rebase(facts.defaultBranch) }
        }
    }

    // MARK: - Why: checks_explain for queue_show

    /// The facts checks_explain needs about `it` (git's included for one in
    /// review); nil when there's nothing to explain.
    func queueChecksFacts(_ root: String, _ it: QueueItem, items: [QueueItem],
                          done: @escaping (_ facts: [String: JSONValue]?, _ last: [String: JSONValue], _ attempts: Int) -> Void) {
        let qdir = Queue.queueDir(root)
        let (last, count) = Queue.lastAttempt(qdir, it.id)
        if last.isEmpty && it.checks.isEmpty && it.state != .checking { return done(nil, [:], 0) }
        var f: [String: JSONValue] = [:]
        f["worker_pane"] = .bool(!queueWorkerPane(it).isEmpty)
        f["updating"] = .bool(queueRunners[root]?.updating.contains(it.id) ?? false)
        guard it.state == .review, !it.branch.isEmpty else { return done(f, last, count) }
        var isDir: ObjCBool = false
        let wt = !it.worktree.isEmpty && FileManager.default.fileExists(atPath: it.worktree, isDirectory: &isDir) && isDir.boolValue
        f["worktree"] = .bool(wt)
        f["builds_on"] = .array(items.filter { $0.id != it.id && $0.base == it.branch && Queue.started($0.state) }.map { .string($0.id) })
        let commitOf = { [weak self] (branch: String, next: @escaping (String) -> Void) in
            self?.runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)^{commit}"],
                              currentDirectory: root) { next($0.succeeded ? $0.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "") }
        }
        let upstream = { [weak self] (base: String) in
            guard let self, !it.baseCommit.isEmpty, !base.isEmpty else { return done(f, last, count) }
            commitOf(base) { tip in
                guard !tip.isEmpty else { return done(f, last, count) }
                self.runGitAsync(arguments: ["merge-base", "--is-ancestor", it.baseCommit, tip], currentDirectory: root) { a in
                    self.runGitAsync(arguments: ["rev-list", "--count", it.baseCommit + ".." + tip], currentDirectory: root) { n in
                        var up: [String: JSONValue] = ["branch": .string(base), "commit": .string(tip),
                                                       "contains_base": .bool(tip == it.baseCommit || a.succeeded)]
                        if n.succeeded, let k = Int(n.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) {
                            up["ahead"] = .number(Double(k))
                        }
                        f["upstream"] = .object(up)
                        done(f, last, count)
                    }
                }
            }
        }
        commitOf(it.branch) { [weak self] head in
            guard let self else { return }
            if !head.isEmpty { f["head"] = .string(head) }
            let afterDirty = { [weak self] in
                guard let self else { return }
                if !it.base.isEmpty { return upstream(it.base) }
                self.queueGitFacts(root) { upstream($0.defaultBranch) }
            }
            guard wt else { return afterDirty() }
            self.runGitAsync(arguments: ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=dirty"], currentDirectory: it.worktree) { st in
                if st.succeeded { f["dirty"] = .array(Queue.porcelainEntries(st.stdout).map { .string($0.path) }) }
                afterDirty()
            }
        }
    }

    /// Why a checking item's checks wait (its permit's reason), if they do.
    func queueCheckWait(_ root: String, _ id: String) -> String {
        for (ticket, gt) in gateTickets where gt.calls.contains(where: { $0.item == id && $0.queueRoot == root }) {
            let r = checkGate.reason(ticket, nowMs: now())
            if !r.isEmpty { return r }
        }
        return ""
    }
}
