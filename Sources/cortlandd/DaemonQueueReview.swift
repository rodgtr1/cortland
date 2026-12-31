import CortlandCore
import CortlandDaemonProtocol
import CryptoKit
import Foundation

// The queue's reviewer, phase 3: once an item's checks pass, an agent from
// another family than its worker reviews it in the same worktree, as a second
// worker of its task (role "reviewer"). What it must leave as it was (the
// branch and the worktree) is recorded as its review starts and compared when
// its verdict comes: a reviewer that changed either isn't acted on. Its
// verdict goes as far as `[queue] review` lets it (suggest, send_back,
// accept, off). No other pane's agent may type into a reviewer's pane. As
// cortland-linux's daemonqueue_review.cpp and the review parts of
// daemonqueue_rpc.cpp and daemonqueue_runner.cpp.

extension DaemonServer {
    // MARK: - Snapshots

    /// The branch's commit and the worktree's state, read with git one call at a time.
    func queueSnapTree(_ root: String, worktree: String, branch: String, done: @escaping (QueueTreeSnap) -> Void) {
        var snap = QueueTreeSnap()
        let finish = {
            snap.tree = Queue.treeHash(snap.files)
            done(snap)
        }
        let worktreeStep = { [weak self] in
            guard let self else { return finish() }
            var isDir: ObjCBool = false
            guard !worktree.isEmpty, FileManager.default.fileExists(atPath: worktree, isDirectory: &isDir),
                  isDir.boolValue else { return finish() }
            self.runGitAsync(arguments: ["rev-parse", "HEAD"], currentDirectory: worktree) { [weak self] h in
                guard let self else { return finish() }
                let wtHead = h.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                self.runGitAsync(arguments: ["symbolic-ref", "-q", "HEAD"], currentDirectory: worktree) { [weak self] sr in
                    guard let self else { return finish() }
                    let sym = sr.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    if sym != "refs/heads/" + branch || wtHead != snap.head {
                        snap.files[QueueTreeSnap.otherCheckout] = (sym.isEmpty ? "detached" : sym) + " " + wtHead
                    }
                    self.runGitAsync(arguments: ["status", "--porcelain=v1", "-z", "--untracked-files=all",
                                                 "--ignore-submodules=dirty"],
                                     currentDirectory: worktree) { st in
                        if st.succeeded {
                            for (xy, path) in Queue.porcelainEntries(st.stdout) {
                                var hash = "gone"
                                if let data = FileManager.default.contents(atPath: (worktree as NSString).appendingPathComponent(path)) {
                                    hash = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
                                }
                                snap.files[path] = xy + " " + hash
                            }
                        }
                        finish()
                    }
                }
            }
        }
        guard !branch.isEmpty else { return worktreeStep() }
        runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/" + branch], currentDirectory: root) { r in
            snap.head = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            worktreeStep()
        }
    }

    /// The checks' result in a line, for the reviewer's brief.
    func queueChecksSummary(_ qdir: String, _ it: QueueItem) -> String {
        var out: String
        if it.checks == "none" {
            out = "this repository has no checks"
        } else {
            var names: [String] = []
            if let data = FileManager.default.contents(atPath: Queue.checksResultsPath(qdir, it.id)),
               let arr = try? JSONDecoder().decode([JSONValue].self, from: data) {
                names = arr.compactMap { $0.objectValue?["name"]?.stringValue }.filter { !$0.isEmpty }
            }
            out = names.isEmpty ? "the repository's checks passed"
                : "the repository's checks passed (\(names.joined(separator: ", ")))"
        }
        if !it.uncommitted.isEmpty {
            out += ". The worker left uncommitted changes, which the checks saw but the branch doesn't have: "
                + Queue.uncommittedList(it.uncommitted)
        }
        if !it.commitNote.isEmpty { out += ". Cortland \(it.commitNote)" }
        return out
    }

    /// The task's newest reviewer: the one reviewing the current round.
    func queueLatestReviewer(_ t: TaskBoard.Task) -> Int? { t.workers.lastIndex { $0.role == "reviewer" } }

    /// Closes a queue pane: its session ends (a window showing it closes it).
    func queueClosePane(_ pane: String) {
        guard let s = findSession(paneId: pane), s.exit == nil else { return }
        if windowClient != nil, sessionNoWindowShows(pane) == nil {
            forwardToWindow(nil, request: ["action": .string("pane_close"), "pane_id": .string(pane)], callerPane: nil,
                            onResponse: { _ in })
            return
        }
        destroy(s)
    }

    /// Runs `work` on cortlandd's loop after `ms`.
    func queueAfter(_ ms: Int, _ work: @escaping () -> Void) {
        queueLater.append((now() + ms, work))
    }

    func queueRunLater() {
        let t = now()
        let due = queueLater.filter { $0.at <= t }
        queueLater.removeAll { $0.at <= t }
        for d in due { d.work() }
    }

    // MARK: - Starting a review

    func queueCanReview(_ root: String, _ it: QueueItem) -> Bool {
        if Queue.reviewModeOf(it, configured: queueSettings.review) == .off { return false }
        guard let t = tasks[it.task], !t.done else { return false }
        return t.workers.contains { $0.id == it.workerId }
    }

    /// A reviewer runs only with what you approved: review_by or review
    /// edited since means no agent review, and the item is yours.
    func queueReviewTrusted(_ root: String, _ it: inout QueueItem) -> Bool {
        let check = Queue.privilegedTrusted(queueTrustStore, root: root, item: it)
        if check.ok { return true }
        it.reason = "no agent review: \(check.why)"
        if it.reviewPending.isEmpty {
            _ = Queue.saveItem(Queue.queueDir(root), it)
            queueChanged(root)
        }
        return false
    }

    func queueReviewNotStarting(_ root: String, _ it: inout QueueItem) {
        guard !it.reviewPending.isEmpty else { return }
        it.reviewPending = ""
        _ = Queue.saveItem(Queue.queueDir(root), it)
        queueChanged(root)
    }

    func queueStartReview(_ root: String, _ id: String) {
        let qdir = Queue.queueDir(root)
        guard case .success(var it) = Queue.loadItem(qdir, id), it.state == .review, !Queue.reviewerStarted(it) else { return }
        if !queueCanReview(root, it) || !queueReviewTrusted(root, &it) {
            queueReviewNotStarting(root, &it)
            if it.state == .review { queueNeedsYou(root, it, pane: queueWorkerPane(it), kind: "review") }
            return
        }
        let run = queueRunner(root)
        guard !run.reviewStarting.contains(id) else { return }
        if it.reviewPending.isEmpty {
            it.reviewPending = Queue.now(ms: true)
            _ = Queue.saveItem(qdir, it)
            queueChanged(root)
        }
        run.reviewStarting.insert(id)
        let task = it.task
        let base = it.baseCommit
        let reported = run.reports[id] ?? 0
        queueSnapTree(root, worktree: it.worktree, branch: it.branch) { [weak self] snap in
            self?.inBackground({ Queue.scanWeakened(root, base: base, head: snap.head) }) { [weak self] weakened in
                guard let self else { return }
                let run = self.queueRunner(root)
                run.reviewStarting.remove(id)
                guard case .success(var fresh) = Queue.loadItem(qdir, id) else { return }
                if fresh.task != task {
                    if fresh.state == .review, !fresh.reviewPending.isEmpty, !Queue.reviewerStarted(fresh) {
                        self.queueStartReview(root, id)
                    }
                    return
                }
                // Kept whoever decides: you see it too, with no reviewer.
                self.queueRecordWeakened(root, &fresh, reported: reported, weakened)
                // You decided, or it's no longer in review: no review.
                guard fresh.state == .review, !fresh.reviewPending.isEmpty else { return }
                // Reported again meanwhile: this snapshot is the round before's.
                if (run.reports[id] ?? 0) != reported { return self.queueStartReview(root, id) }
                let state: JSONValue = .object(["head": .string(snap.head), "tree": .string(snap.tree),
                                                "files": .object(snap.files.mapValues { .string($0) })])
                let e = JSONEncoder()
                e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                if let data = try? e.encode(state) { _ = Queue.writeData(Queue.reviewStatePath(qdir, id), data) }
                self.queueSpawnReviewer(root, id, head: snap.head, tree: snap.tree)
            }
        }
    }

    /// Keeps a scan on the item, if it's of this report and base: another's
    /// says nothing about it.
    private func queueRecordWeakened(_ root: String, _ item: inout QueueItem, reported: Int, _ scan: QueueWeakenedScan) {
        guard item.state == .review, item.baseCommit == scan.base,
              (queueRunner(root).reports[item.id] ?? 0) == reported else { return }
        Queue.recordWeakened(&item, scan)
        _ = Queue.saveItem(Queue.queueDir(root), item)
        queueChanged(root)
    }

    /// Scans an item that went to review with no agent to review it, for you
    /// to see. One being reviewed is scanned as its review starts.
    func queueScanWeakened(_ root: String, _ id: String) {
        let qdir = Queue.queueDir(root)
        guard case .success(let it) = Queue.loadItem(qdir, id), it.state == .review, !Queue.reviewing(it) else { return }
        let reported = queueRunner(root).reports[id] ?? 0
        inBackground({
            let ref = it.branch.isEmpty ? nil
                : RiskGitRunner.live(root, ["rev-parse", "--verify", "--quiet", "refs/heads/" + it.branch])
            let head = (ref?.stdout ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return Queue.scanWeakened(root, base: it.baseCommit, head: head)
        }) { [weak self] scan in
            guard let self, case .success(var fresh) = Queue.loadItem(qdir, id), fresh.task == it.task else { return }
            self.queueRecordWeakened(root, &fresh, reported: reported, scan)
        }
    }

    /// Whether `program` is installed: on the daemon's PATH or where CLIs usually are.
    func queueCliInstalled(_ program: String) -> Bool {
        let home = daemonHomeDirectory()
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += [home + "/.local/share/mise/shims", home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return dirs.contains { FileManager.default.isExecutableFile(atPath: ($0 as NSString).appendingPathComponent(program)) }
    }

    func queueSpawnReviewer(_ root: String, _ id: String, head: String, tree: String) {
        let qdir = Queue.queueDir(root)
        guard case .success(var it) = Queue.loadItem(qdir, id), it.state == .review, !Queue.reviewerStarted(it),
              !it.reviewPending.isEmpty else { return }
        guard queueCanReview(root, it), queueReviewTrusted(root, &it), var t = tasks[it.task] else {
            return queueReviewNotStarting(root, &it)
        }
        let argv = Queue.reviewerArgv(it, configured: queueSettings.reviewer, workerCommand: queueSettings.worker,
                                      installed: { [weak self] in self?.queueCliInstalled($0) ?? false })
        guard !argv.isEmpty else { return queueReviewNotStarting(root, &it) }
        var evidence = Queue.evidenceDir(qdir, id)
        var isLink = false
        if let type = try? FileManager.default.attributesOfItem(atPath: evidence)[.type] as? FileAttributeType {
            isLink = type == .typeSymbolicLink
        }
        if isLink || (try? FileManager.default.createDirectory(atPath: evidence, withIntermediateDirectories: true)) == nil {
            evidence = ""
        }
        // A fresh round: its verdict comes with queue verdict.
        it.reviewRound += 1
        it.reviewPending = ""
        it.reviewStarted = Queue.now(ms: true)
        it.reviewHead = head
        it.reviewTree = tree
        it.reviewer = ""
        it.reviewModel = Queue.reviewerModel(argv)
        it.verdict = ""
        it.verdictText = ""
        it.verdictGiven = ""
        it.verdictHeld = ""
        it.followups = []
        _ = Queue.saveItem(qdir, it)
        let mode = Queue.reviewModeOf(it, configured: queueSettings.review).rawValue
        logToTask(t.id, from: "Cortland", to: "", kind: "review",
                  text: "Checks passed: review \(it.reviewRound) of \(it.id) by an agent (\(argv.joined(separator: " ")), review: \(mode)).")

        var reviewer = TaskBoard.Worker(
            id: "\(t.id).\(t.nextWorker)", paneID: nil, role: "reviewer",
            part: Queue.reviewerPart(it, checks: queueChecksSummary(qdir, it), evidence: evidence),
            doneWhen: Queue.reviewerDoneWhen(it), command: argv.joined(separator: " "), status: "starting")
        var full = argv
        full.append(TaskBoard.brief(task: t, worker: reviewer))
        var name = ""
        if case .success(let n) = PaneNames.normalized(id + "-review"), PaneNames.holder(of: n, in: paneDirectory()) == nil {
            name = n
        }
        let paneId = PaneNames.newPaneID(taken: orderedSessions().map(\.paneId)).uuidString.lowercased()
        queueTrustAgyWorktree(root: root, worktree: it.worktree, argv: argv)
        // It runs git itself, and judges the commits that ship.
        var realCommits: [String: String] = [:]
        SandboxedGit.readRealCommits(&realCommits)
        switch spawnHeadlessSession(paneId: paneId, cwd: it.worktree, command: full, name: name,
                                    worktreeBranch: it.branch, headless: true, sandboxed: false,
                                    extraEnvironment: realCommits.map { "\($0.key)=\($0.value)" }) {
        case .failure(let e):
            guard case .success(var fresh) = Queue.loadItem(qdir, id) else { return }
            fresh.verdict = QueueVerdict.needs_you.rawValue
            fresh.verdictText = "The reviewer couldn't start: \(e.description)"
            fresh.verdictGiven = "none"
            fresh.reviewModel = ""  // no agent reviewed it
            _ = Queue.saveItem(qdir, fresh)
            logToTask(t.id, from: "Cortland", to: "", kind: "review", text: fresh.verdictText)
            queueNeedsYou(root, fresh, pane: "", kind: "review", reason: fresh.verdictText)
        case .success(let session):
            session.meta["repoRoot"] = .string(root)
            reviewer.paneID = UUID(uuidString: session.paneId)
            reviewer.status = "working"
            t = tasks[t.id] ?? t
            t.nextWorker += 1
            t.workers.append(reviewer)
            tasks[t.id] = t
            parentOf[session.paneId] = TaskBoard.queueLeadPrefix + root
            saveTask(t)
            pushTaskChange(changed: t)
            if case .success(var fresh) = Queue.loadItem(qdir, id), fresh.reviewer.isEmpty {
                fresh.reviewer = reviewer.id
                _ = Queue.saveItem(qdir, fresh)
            }
            queueRecordConversation(session.paneId)
            queueChanged(root)
        }
    }

    // MARK: - The verdict

    /// cortland-ctl queue verdict: only from the pane of the item's current reviewer.
    func queueVerdict(client: ControlClient, req: [String: JSONValue], callerPane: String?) {
        let id = (req["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fail: (String) -> Void = { [weak self] text in self?.replyControl(client, ipcFail(text)) }
        let pane = callerPane ?? ""
        guard !pane.isEmpty, let ref = taskOfWorker(paneId: pane), let t = tasks[ref.id], !t.queueRoot.isEmpty,
              t.workers[ref.index].role == "reviewer", queueTaskItem(t) == id,
              queueLatestReviewer(t) == ref.index else {
            return fail("A verdict comes only from the pane of \(id.isEmpty ? "the item" : id)'s reviewer (the agent "
                + "Cortland starts to review it once its checks pass)")
        }
        let w = t.workers[ref.index]
        let root = t.queueRoot
        let qdir = Queue.queueDir(root)
        let item: QueueItem
        switch Queue.loadItem(qdir, id) {
        case .failure(let e): return fail(e.message)
        case .success(let x): item = x
        }
        if item.task != t.id || (!item.reviewer.isEmpty && item.reviewer != w.id) {
            return fail("You aren't reviewing \(id)'s current run")
        }
        guard Queue.reviewerStarted(item) else {
            return fail(!item.verdict.isEmpty && item.state == .review ? "\(id) has its verdict already"
                : "\(id) isn't waiting for a review (it's \(item.state.rawValue))")
        }
        guard let verdict = QueueVerdict(name: req["verdict"]?.stringValue ?? "") else {
            return fail("The verdict is accept, follow_ups, send_back or needs_you")
        }
        let text = (req["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return fail(verdict == .send_back ? "send_back needs your feedback for the worker"
                : "The verdict needs its text: a sign-off (what you judged, any concern), or what the person must decide")
        }
        if text.count > 20000 { return fail("Keep the verdict's text under 20000 characters") }
        if verdict == .follow_ups {
            let items = Queue.loadItems(qdir)
            let added = Queue.followupsOf(item) { fid in items.first { $0.id == fid } }
            if added.isEmpty {
                return fail("follow_ups: add each follow-up first, with cortland-ctl queue add --fix-of \(id) \"<what's "
                    + "left>\", then give the verdict. If all of it is known already, so none was added, give accept and "
                    + "name what has it")
            }
        }
        // Its list, if it gave one: what's wrong in it is said, and stops nothing.
        let claims = req["claims"].map { Queue.parseClaims(qdir, id, $0.stringValue ?? "") }
        let run = queueRunner(root)
        if run.verdicts.contains(id) { return fail("\(id) has its verdict already") }
        run.verdicts.insert(id)
        let by = w.label, workerId = w.id, taskId = t.id
        let headBefore = item.reviewHead, treeBefore = item.reviewTree
        let started = item.reviewStarted, round = item.reviewRound
        var filesBefore: [String: String] = [:]
        if let data = FileManager.default.contents(atPath: Queue.reviewStatePath(qdir, id)),
           let o = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue?["files"]?.objectValue {
            filesBefore = o.compactMapValues(\.stringValue)
        }
        let fd = client.fd
        queueSnapTree(root, worktree: item.worktree, branch: item.branch) { [weak self] snap in
            guard let self else { return }
            let counted: (Int) -> Void = { [weak self] newCommits in
                guard let self else { return }
                self.queueRunner(root).verdicts.remove(id)
                let reply = { [weak self] (o: [String: JSONValue]) in
                    guard let self, let c = self.controlClients[fd], !c.closed else { return }
                    self.replyControl(c, o)
                }
                guard case .success(var fresh) = Queue.loadItem(qdir, id), fresh.task == taskId,
                      Queue.reviewerStarted(fresh), fresh.reviewStarted == started, fresh.reviewRound == round else {
                    return reply(ipcFail("\(id) isn't waiting for a review any more (you acted first)"))
                }
                if fresh.reviewer.isEmpty { fresh.reviewer = workerId }
                var files: [String] = []
                for (k, v) in snap.files where filesBefore[k] != v { files.append(k) }
                for k in filesBefore.keys where snap.files[k] == nil && !files.contains(k) { files.append(k) }
                files.sort()
                let changed = Queue.reviewerChange(headBefore: headBefore, headNow: snap.head, treeBefore: treeBefore,
                                                   treeNow: snap.tree, newCommits: newCommits, files: files)
                var out: [String: JSONValue]
                fresh.verdictGiven = verdict.rawValue
                if changed.isEmpty {
                    out = self.queueApplyVerdict(root, &fresh, verdict, text: text, by: by, forYou: "", head: snap.head,
                                                 claims: claims?.kept ?? [:])
                } else {
                    fresh.verdictHeld = Queue.heldBecause(fresh, changed: true, files: files)
                    let reason = changed.prefix(1).uppercased() + changed.dropFirst()
                    let whole = "\(reason), so its verdict (\(verdict.label)) isn't acted on.\n\n\(text)"
                    out = self.queueApplyVerdict(root, &fresh, .needs_you, text: whole, by: by, forYou: changed, head: "",
                                                 claims: claims?.kept ?? [:], said: text)
                    out["changed"] = .string(changed)
                }
                if let claims { Queue.noteClaims(&out, claims) }
                reply(ipcOk(out))
            }
            guard !headBefore.isEmpty, !snap.head.isEmpty, snap.head != headBefore else { return counted(0) }
            self.runGitAsync(arguments: ["rev-list", "--count", headBefore + ".." + snap.head], currentDirectory: root) { n in
                counted(n.succeeded ? Int(n.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 : 0)
            }
        }
    }

    /// The queue item a queue task runs.
    func queueTaskItem(_ t: TaskBoard.Task) -> String {
        if !t.queueItem.isEmpty { return t.queueItem }
        return t.workers.first { $0.role != "reviewer" }?.role ?? ""
    }

    /// Why an agent's accept of `commit` is held for you; "" when nothing holds
    /// it, or its spec allows weakened tests as you approved it.
    func queueWeakenedHold(_ root: String, _ item: QueueItem, commit: String) -> String {
        if Queue.allowsWeakenedTests(item) && Queue.privilegedTrusted(queueTrustStore, root: root, item: item).ok { return "" }
        return Queue.weakenedHold(item, commit: commit)
    }

    /// `claims`: the reviewer's list with it (Queue.parseClaims), kept in its entry.
    /// `said`: the reviewer's own text, when `text` has Cortland's before it.
    @discardableResult
    func queueApplyVerdict(_ root: String, _ item: inout QueueItem, _ verdict: QueueVerdict, text: String, by: String,
                           forYou: String = "", head: String = "", claims: [String: JSONValue] = [:],
                           said: String = "") -> [String: JSONValue] {
        let qdir = Queue.queueDir(root)
        let mode = Queue.reviewModeOf(item, configured: queueSettings.review)
        let round = max(1, item.reviewRound)
        var (verdict, text, forYou, said) = (verdict, text, forYou, said)
        // An agent doesn't accept weakened tests, unless the spec allows them
        // as the person approved it.
        if forYou.isEmpty {
            let held = queueWeakenedHold(root, item, commit: head.isEmpty ? item.reviewHead : head)
            if !held.isEmpty, Queue.decideReview(verdict, mode: mode, round: round, maxRounds: queueSettings.maxReviewRounds,
                                                 held: held) == QueueReviewDecision(.forYou, held) {
                said = text
                item.verdictHeld = Queue.heldBecause(item, changed: false, files: [])
                text = (item.weakenedFound.isEmpty ? "It couldn't be checked for weakened tests" : "It weakens tests")
                    + ", so its verdict (\(verdict.label)) isn't acted on.\n\n\(text)\n\n\(held)"
                verdict = .needs_you
                forYou = held
            }
        }
        let items = Queue.loadItems(qdir)
        item.verdict = verdict.rawValue
        item.verdictText = Queue.shortReason(text, max: 2000)
        if item.verdictGiven.isEmpty { item.verdictGiven = "none" }  // Cortland's own, not a reviewer's
        item.followups = Queue.followupsOf(item) { fid in items.first { $0.id == fid } }
        _ = Queue.saveItem(qdir, item)

        // The follow-ups start as drafts, or ready ([queue] followups = "ready").
        var readied: [String] = []
        if queueSettings.followupsReady, forYou.isEmpty, verdict == .follow_ups {
            let hasChecks = queueRepoHasChecks(root)
            for fid in item.followups {
                guard case .success(var f) = Queue.loadItem(qdir, fid), f.state == .draft,
                      Queue.canMarkReady(f, repoHasChecks: hasChecks).ok, Queue.apply(&f, .markReady) else { continue }
                if case .success = Queue.saveItem(qdir, f) { readied.append(fid) }
            }
        }

        // The reviewer's work is done: its verdict in the task, its pane closed.
        var reviewerPane = ""
        if var t = tasks[item.task] {
            if !item.reviewer.isEmpty, let i = t.workerIndex(id: item.reviewer) {
                queueRunners[root]?.reviewNudged.remove(t.workers[i].id)
                t.workers[i].status = "reviewed"
                reviewerPane = t.workers[i].paneID?.uuidString.lowercased() ?? ""
                tasks[t.id] = t
            }
            var line = "Verdict, review \(round) (review: \(mode.rawValue)): \(verdict.label)."
            if !item.followups.isEmpty {
                line += " Follow-ups: \(item.followups.joined(separator: ", "))\(readied.isEmpty ? " (drafts)" : " (marked ready)")."
            }
            logToTask(t.id, from: by, to: "lead", kind: "verdict", text: line + "\n\n" + text)
        }
        if !reviewerPane.isEmpty { queueAfter(400) { [weak self] in self?.queueClosePane(reviewerPane) } }

        var d = forYou.isEmpty ? Queue.decideReview(verdict, mode: mode, round: round, maxRounds: queueSettings.maxReviewRounds)
            : QueueReviewDecision(.forYou, forYou)
        var acted = "for_you"
        if d.action == .sendBack {
            let iid = item.id
            let e = queueSendBackItem(root, &item, by: by, text: text) { [weak self] e in
                guard let self, !e.isEmpty, case .success(let x) = Queue.loadItem(qdir, iid), x.state == .review else { return }
                self.logToTask(x.task, from: "Cortland", to: "you", kind: "note",
                               text: "The reviewer sent it back, but its worker couldn't be resumed: \(e)")
                self.queueNeedsYou(root, x, pane: "", kind: "review",
                                   reason: "Sent back by the reviewer, but its worker couldn't be resumed: \(e)")
            }
            if e.isEmpty { acted = "sent_back" } else { d = QueueReviewDecision(.forYou, e) }
        } else if d.action == .accept {
            let e = queueAcceptItem(root, &item, by: by, text: text, commit: head.isEmpty ? item.reviewHead : head)
            if e.isEmpty { acted = "accepted" } else { d = QueueReviewDecision(.forYou, e) }
        }
        // Its history, whole: the drawer's, and Send back's feedback.
        var reviews = Queue.readReviews(qdir, item.id)
        // A send back past the automatic rounds is its lead's to decide first,
        // unless its worker is gone and can't be resumed: that's yours.
        var toLead: QueueLeadRoute?
        if acted == "for_you", forYou.isEmpty,
           Queue.leadMayDecide(verdict, mode: mode, round: round, maxRounds: queueSettings.maxReviewRounds),
           queueSendBackError(root, item).isEmpty {
            let sent = Queue.leadSendBacks(reviews)
            let route = Queue.routeToLead(item, queueLeadPaneState(item, workerPane: queueWorkerPane(item)))
            if route.toLead && sent.count < queueSettings.maxReviewRounds {
                toLead = route
                acted = "lead"
            } else {
                item.leadNote = sent.count < queueSettings.maxReviewRounds ? route.why : Queue.leadSendBacksUsed(sent)
                if !item.leadNote.isEmpty { _ = Queue.saveItem(qdir, item) }
            }
        }
        if acted == "for_you" {
            if tasks[item.task] != nil {
                logToTask(item.task, from: "Cortland", to: "", kind: "review", text: "For you: \(d.why).")
            }
            queueNeedsYou(root, item, pane: queueWorkerPane(item), kind: "review",
                          reason: "Reviewed by agent: \(verdict.label). \(item.verdictText)")
        }

        var entry: [String: JSONValue] = [
            "round": .number(Double(round)), "verdict": .string(verdict.rawValue), "label": .string(verdict.label),
            "text": .string(text), "by": .string(by), "mode": .string(mode.rawValue), "action": .string(acted),
            "at": .string(Queue.now()),
        ]
        entry.merge(claims) { $1 }  // claims, not_shown
        if !item.reviewModel.isEmpty { entry["review_model"] = .string(item.reviewModel) }
        if acted == "for_you" { entry["why"] = .string(d.why) }
        if !forYou.isEmpty { entry["not_acted_on"] = .bool(true) }
        if !said.isEmpty { entry["said"] = .string(said) }
        if !item.followups.isEmpty { entry["followups"] = .array(item.followups.map { .string($0) }) }
        if !readied.isEmpty { entry["readied"] = .array(readied.map { .string($0) }) }
        reviews.append(.object(entry))
        Queue.writeReviews(qdir, item.id, reviews)
        if let toLead { queueGiveLeadVerdict(root, &item, toLead) }
        if let t = tasks[item.task] { saveTask(t) }
        queueChanged(root)
        queueTick(root)

        var out: [String: JSONValue] = ["id": .string(item.id), "verdict": .string(verdict.rawValue),
                                        "action": .string(acted), "state": .string(item.state.rawValue)]
        if acted == "for_you" { out["note"] = .string("For the person: \(d.why)") }
        if acted == "lead" { out["note"] = .string("For the item's lead to decide") }
        if !item.followups.isEmpty { out["followups"] = .array(item.followups.map { .string($0) }) }
        return out
    }

    /// Stops the item's review (you decide without it, or its run ends).
    func queueStopReview(_ root: String, _ item: inout QueueItem, why: String) {
        if var t = tasks[item.task] {
            if Queue.reviewerStarted(item), let i = queueLatestReviewer(t) {
                queueRunners[root]?.reviewNudged.remove(t.workers[i].id)
                t.workers[i].status = "stopped"
                tasks[t.id] = t
                saveTask(t)
                logToTask(t.id, from: "Cortland", to: t.workers[i].label, kind: "review", text: "Review stopped: \(why).")
                if let pane = t.workers[i].paneID?.uuidString.lowercased() { queueClosePane(pane) }
            } else {
                logToTask(t.id, from: "Cortland", to: "", kind: "review", text: "Review stopped before its reviewer started: \(why).")
            }
        }
        item.reviewPending = ""
        item.reviewStarted = ""
        item.reviewer = ""
        item.reviewModel = ""
    }

    // MARK: - What the reviewer does

    /// An event of a queue task's reviewer (from queueWorkerEvent).
    func queueReviewerEvent(_ root: String, taskId: String, index: Int, type: String, state: String?, exitCode: Int?) {
        guard var t = tasks[taskId], index < t.workers.count else { return }
        let w = t.workers[index]
        if w.status == "gone" { return }  // replaced already: its late exit isn't its replacement's
        let qdir = Queue.queueDir(root)
        guard case .success(var item) = Queue.loadItem(qdir, queueTaskItem(t)), item.task == t.id,
              Queue.reviewerStarted(item), queueLatestReviewer(t) == index,
              item.reviewer.isEmpty || item.reviewer == w.id else { return }
        let run = queueRunner(root)
        // Its verdict is being checked: that decides, not an exit meanwhile.
        if run.verdicts.contains(item.id) { return }
        if item.reviewer.isEmpty { item.reviewer = w.id }
        let label = w.label
        let remind = { [weak self] (why: String) in
            guard let self else { return }
            let text = "\(why) Give your verdict on \(item.id) with cortland-ctl queue verdict \(item.id) "
                + "accept|follow_ups|send_back|needs_you \"<text>\"."
            t.workers[index].status = "working"
            self.tasks[t.id] = t
            self.saveTask(t)
            if let pane = w.paneID?.uuidString.lowercased() {
                self.deliverMail(to: pane, envelope: AgentMail.wrap(from: "Cortland", text,
                                                                    attributes: [("task", t.id), ("kind", "review")]))
            }
            self.logToTask(t.id, from: "Cortland", to: label, kind: "review", text: text)
        }
        if type == "exit" && (exitCode ?? -1) > 0 || type == "agent_state" && state == "done",
           let pane = w.paneID?.uuidString.lowercased() {
            // Stopped by a host its sandbox refused: a reminder or another reviewer
            // would only meet the same.
            let host = queueRefusedHost(pane)
            if !host.isEmpty {
                queueApplyVerdict(root, &item, .needs_you,
                                  text: "\(Queue.sandboxReason): \(host). The reviewer stopped before its verdict because its "
                                    + "sandbox refused that host, which allow_hosts in config.toml doesn't list. Add it there "
                                    + "and send the item back for a fresh review, or review it yourself.", by: "Cortland")
                return
            }
        }
        switch type {
        case "report":
            remind("A report isn't a verdict.")
        case "question":
            let question = t.log.last { $0.kind == "question" && $0.from == label }?.text
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            item.verdictGiven = QueueVerdict.needs_you.rawValue
            queueApplyVerdict(root, &item, .needs_you,
                              text: "The reviewer asks: \(question.isEmpty ? "(no text)" : question)", by: label)
        case "exit":
            let code = exitCode ?? -1
            queueReviewerGone(root, &item, verdictText: code < 0 ? "The reviewer ended without a verdict."
                : "The reviewer exited (code \(code)) without a verdict.", forYou: "")
        case "closed":
            queueReviewerGone(root, &item, verdictText: "The reviewer's pane closed before its verdict.",
                              forYou: "the reviewer's pane closed")
        case "agent_state":
            if state == "done" {
                if !run.reviewNudged.contains(w.id) {
                    run.reviewNudged.insert(w.id)
                    remind("Your turn ended without a verdict.")
                } else {
                    queueApplyVerdict(root, &item, .needs_you,
                                      text: "The reviewer's turn ended twice without a verdict: read its pane.", by: "Cortland")
                }
            } else if state == "ready", let pane = w.paneID?.uuidString.lowercased() {
                queueNeedsYou(root, item, pane: pane, kind: "reviewer_prompt",
                              reason: "The reviewer is waiting at a prompt in its pane (\(shortIdOf(paneId: pane))): answer it there.")
            }
        default: break
        }
    }

    /// Reviews whose reviewer is gone without a verdict: one fresh reviewer, else yours.
    func queueSweepGoneReviewers(_ root: String) {
        let run = queueRunner(root)
        for var it in Queue.loadItems(Queue.queueDir(root)) where Queue.reviewerStarted(it) {
            if run.verdicts.contains(it.id) || run.reviewStarting.contains(it.id) { continue }
            let startedMs = Queue.time(it.reviewStarted).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
            let before = startedMs < queueSinceMs
            if !before && it.reviewer.isEmpty { continue }
            var pane = ""
            if let t = tasks[it.task] {
                let i = it.reviewer.isEmpty ? queueLatestReviewer(t) : t.workerIndex(id: it.reviewer)
                if let i { pane = t.workers[i].paneID?.uuidString.lowercased() ?? "" }
                else if !before { continue }
            } else if !before { continue }
            if let s = findSession(paneId: pane), s.exit == nil { continue }
            if before {
                queueReviewerGone(root, &it, verdictText: "The reviewer stopped: Cortland restarted before its verdict.",
                                  forYou: "the reviewer stopped: Cortland restarted",
                                  yours: " Review it yourself, or send it back for a fresh review.")
            } else {
                queueReviewerGone(root, &it, verdictText: "The reviewer's pane closed before its verdict.",
                                  forYou: "the reviewer's pane closed")
            }
        }
    }

    /// Its reviewer is gone without a verdict: one fresh reviewer per review, else yours.
    func queueReviewerGone(_ root: String, _ item: inout QueueItem, verdictText: String, forYou: String, yours: String = "") {
        let replace = !item.reviewRestarted && Queue.privilegedTrusted(queueTrustStore, root: root, item: item).ok
            && queueTaskOf(root, item.task) != nil && queueCanReview(root, item)
        guard replace else {
            let text = item.reviewRestarted
                ? verdictText + " It was the fresh reviewer, started once already after the first one was gone." : verdictText
            queueApplyVerdict(root, &item, .needs_you, text: text + yours, by: "Cortland", forYou: forYou)
            return
        }
        guard var t = tasks[item.task] else { return }
        if let i = item.reviewer.isEmpty ? queueLatestReviewer(t) : t.workerIndex(id: item.reviewer) {
            queueRunners[root]?.reviewNudged.remove(t.workers[i].id)
            t.workers[i].status = "gone"
            tasks[t.id] = t
            logToTask(t.id, from: "Cortland", to: t.workers[i].label, kind: "review",
                      text: "\(verdictText) A fresh reviewer starts on review \(max(1, item.reviewRound)) of \(item.id).")
        }
        item.reviewRestarted = true
        item.reviewStarted = ""
        item.reviewer = ""
        item.reviewModel = ""
        item.reviewerConversation = ""
        item.reviewerWorkspace = ""
        // The same review, not another round: queueSpawnReviewer counts it again.
        item.reviewRound = max(0, item.reviewRound - 1)
        item.reviewPending = Queue.now(ms: true)
        _ = Queue.saveItem(Queue.queueDir(root), item)
        saveTask(t)
        queueChanged(root)
        // From the snapshot its review started with.
        queueSpawnReviewer(root, item.id, head: item.reviewHead, tree: item.reviewTree)
    }

    static func queueReviewerRefusal(_ action: String) -> String {
        "Not allowed: \(action) into a queue reviewer's pane from an agent's pane (the reviewer judges the work on its own)"
    }

    /// The caller (an agent's pane: one running an agent, any task's worker,
    /// or a sandboxed one, whatever it runs) would type or send into a queue reviewer's pane. The reviewer
    /// judges the work on its own: no worker steers it.
    func queueAgentDrivesReviewer(callerPane: String?, restricted: Bool, targetPane: String) -> Bool {
        guard let caller = callerPane, !caller.isEmpty, caller != targetPane,
              let ref = taskOfWorker(paneId: targetPane), let t = tasks[ref.id], !t.queueRoot.isEmpty,
              t.workers[ref.index].role == "reviewer" else { return false }
        let agentRunning = findSession(paneId: caller).map { $0.agentState != .idle } ?? false
        return restricted || agentRunning || taskOfWorker(paneId: caller) != nil
    }

    // MARK: - Accept and send back

    /// Accepts an item in review: its task ends (worker and reviewer stop).
    func queueAcceptItem(_ root: String, _ it: inout QueueItem, by: String, text: String, commit: String) -> String {
        let qdir = Queue.queueDir(root)
        var error = ""
        let before = queueReadySnap(root, stack: it.stack)
        guard Queue.apply(&it, .accept, error: &error) else { return error }
        it.finished = Queue.now()
        it.acceptedBy = by == "you" || by == "lead" ? by : "agent"
        it.acceptedCommit = commit
        if case .failure(let e) = Queue.saveItem(qdir, it) { return e.message }
        if var t = tasks[it.task], let i = t.workerIndex(id: it.workerId) {
            t.workers[i].status = "accepted"
            tasks[t.id] = t
            let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
            logToTask(t.id, from: by, to: t.workers[i].label, kind: "accepted", text: said.isEmpty ? "Accepted." : said)
        }
        queueEndRun(root, taskId: it.task, workerId: it.workerId, id: it.id, state: it.state.rawValue)
        if it.stack.isEmpty { queueLooseReadyCheck(root, it.id, before: before) }
        else { queueStackReadyCheck(root, it.stack, before: before) }
        queueTick(root)
        return ""
    }

    // MARK: - Ready for a PR

    /// The queue's files as they stand (no git), taken before an accept or a
    /// drop to compare with after it. `stack` is empty for a loose item.
    struct QueueReadySnap {
        var stack: QueueStack?
        var items: [QueueItem]
    }

    func queueReadySnap(_ root: String, stack: String) -> QueueReadySnap {
        let qdir = Queue.queueDir(root)
        return QueueReadySnap(stack: stack.isEmpty ? nil : QI.stackOf(qdir, stack), items: Queue.loadItems(qdir))
    }

    /// After an accept or drop: tells you, once, when it left the stack ready
    /// on a branch it wasn't ready on before, unless you dismissed that one.
    /// Both states are read when called; only the default branch (git) is found
    /// off the loop, so the event comes a moment later.
    func queueStackReadyCheck(_ root: String, _ stack: String, before: QueueReadySnap) {
        let after = queueReadySnap(root, stack: stack)
        guard let st = after.stack else { return }
        inBackground({ QI.defaultBranch(root) }) { [weak self] def in
            let rd = Queue.stackReady(st, items: after.items, defaultBranch: def)
            guard let self, rd.ready, !rd.dismissed else { return }
            if let old = before.stack {
                let was = Queue.stackReady(old, items: before.items, defaultBranch: def)
                if was.ready && was.branch == rd.branch { return }
            }
            let accepted = rd.fixes.isEmpty ? "Every phase is accepted" : "Every phase and fix is accepted"
            self.queueChanged(root, needs: [
                "kind": .string("stack_ready"), "id": .string(stack), "stack": .string(stack),
                "title": .string(st.title.isEmpty ? stack : st.title), "state": .string("done"),
                "branch": .string(rd.branch), "base": .string(rd.base),
                "open_fixes": .number(Double(rd.openFixes.count)),
                "reason": .string("\(accepted): \(rd.branch) onto \(rd.base) for one PR."),
                "repo": .string((root as NSString).lastPathComponent),
            ])
        }
    }

    /// The same for the loose item whose chain `id` (it, or a fix at any
    /// depth) is in: ready at a branch and commit it wasn't before, and its PR
    /// doesn't have that commit yet.
    func queueLooseReadyCheck(_ root: String, _ id: String, before: QueueReadySnap) {
        let items = queueReadySnap(root, stack: "").items
        guard let it = items.first(where: { $0.id == id }) else { return }
        let rootId = Queue.looseRootOf(it, items)
        guard let owner = items.first(where: { $0.id == rootId }) else { return }
        inBackground({ QI.defaultBranch(root) }) { [weak self] def in
            let rd = Queue.looseReady(owner, items: items, defaultBranch: def)
            guard let self, rd.ready, !rd.dismissed, !rd.prCurrent else { return }
            if let old = before.items.first(where: { $0.id == owner.id }) {
                let was = Queue.looseReady(old, items: before.items, defaultBranch: def)
                if was.ready && was.branch == rd.branch && was.commit == rd.commit { return }
            }
            var reason = "Accepted: \(rd.branch) onto \(rd.base) for a PR."
            if !rd.prUrl.isEmpty {
                let n = Queue.prNumber(rd.prUrl)
                reason = "\(rd.commitOf) accepted since \(n > 0 ? "PR #\(n)" : "its PR") was published: "
                    + "Update PR moves it to \(rd.commit.prefix(7))."
            }
            self.queueChanged(root, needs: [
                "kind": .string("loose_ready"), "id": .string(owner.id), "title": .string(owner.title),
                "state": .string("done"), "branch": .string(rd.branch), "commit": .string(rd.commit),
                "base": .string(rd.base), "pr_url": .string(rd.prUrl),
                "open_fixes": .number(Double(rd.openFixes.count)), "reason": .string(reason),
                "repo": .string((root as NSString).lastPathComponent),
            ])
        }
    }

    /// Feedback that couldn't be delivered is kept for Send back to try again with.
    func queueKeepFeedback(_ root: String, _ id: String, text: String, why: String) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Queue.writeData(Queue.unsentFeedbackPath(Queue.queueDir(root), id), Data(text.utf8)) else { return why }
        queueChanged(root)
        if case .success(let it) = Queue.loadItem(Queue.queueDir(root), id), Queue.blockedKind(it) == "login" {
            return "\(why) Your feedback wasn't delivered: it's kept on \(id), and goes to its worker when you resume it."
        }
        return "\(why) Your feedback wasn't delivered: it's kept on \(id), and Send back fills it in to try again."
    }

    func queueSendBackError(_ root: String, _ it: QueueItem) -> String {
        if it.state != .review { return Queue.next(it.state, .sendBack).error }
        if queueWorkerPane(it).isEmpty {
            let why = queueResumeError(root, it, automatic: false)
            if !why.isEmpty { return "\(it.id)'s worker has ended, so there's no one to send it back to. \(why)" }
        }
        return ""
    }

    /// Back to its worker with `text`; a gone worker is resumed for it
    /// (`done` hears how that went). "" or why not.
    func queueSendBackItem(_ root: String, _ it: inout QueueItem, by: String, text: String,
                           done: ((String) -> Void)? = nil) -> String {
        let qdir = Queue.queueDir(root)
        let e = queueSendBackError(root, it)
        if !e.isEmpty { return it.state == .review ? queueKeepFeedback(root, it.id, text: text, why: e) : e }
        if queueWorkerPane(it).isEmpty {
            let id = it.id
            queueResumeItem(root, id, by: by, feedback: text) { [weak self] e in
                guard let self else { return }
                let why = e.isEmpty ? "" : self.queueKeepFeedback(root, id, text: text, why: e)
                if e.isEmpty { try? FileManager.default.removeItem(atPath: Queue.unsentFeedbackPath(qdir, id)) }
                done?(why)
            }
            return ""
        }
        try? FileManager.default.removeItem(atPath: Queue.unsentFeedbackPath(qdir, it.id))
        guard var t = tasks[it.task], let i = t.workerIndex(id: it.workerId),
              let pane = t.workers[i].paneID?.uuidString.lowercased() else { return "\(it.id)'s worker isn't known" }
        var error = ""
        guard Queue.apply(&it, .sendBack, error: &error) else { return error }
        if case .failure(let e) = Queue.saveItem(qdir, it) { return e.message }
        t.workers[i].status = "working"
        tasks[t.id] = t
        saveTask(t)
        deliverMail(to: pane, envelope: AgentMail.wrap(from: by, text, attributes: [("task", t.id), ("kind", "feedback")]))
        logToTask(t.id, from: by, to: t.workers[i].label, kind: "feedback", text: text)
        queueChanged(root)
        done?("")
        return ""
    }
}
