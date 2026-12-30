import CortlandCore
import CortlandDaemonProtocol
import Foundation

// Start a fix (queue_start_fix): a worktree on the PR's own branch, and the
// agent to open there with what's wrong. What it commits is noticed here, and
// Update PR accepts it (queue_stack_pr, DaemonPublish.swift).

/// A branch with a fix started, as last looked at: its commit's mark, and the
/// open pane of the fix's agent.
struct QueueFixWatch {
    var unit = ""
    /// The unit's.
    var title = ""
    var item = QueueItem()
    var mark = ""
    var pane = ""
}

/// A repository's, by branch, until their card is gone.
struct QueueFixes {
    var branches: [String: QueueFixWatch] = [:]
    /// The next look at them is set.
    var watching = false
}

extension QI {
    /// A unit's branch's tip and its commits on top of the accepted one, when
    /// you started a fix there. Counted along the branch: a merge is one, but
    /// not those Update branch made on the PR (`prHead`), which it started from.
    static func fixCommits(_ root: String, _ u: QueueIntegrationUnit, items: [QueueItem], refs: QueueRefs,
                           contains: QueueContains, prHead: String = "",
                           onlyBaseMerges: ((String, String) -> Bool)? = nil) -> (tip: String, count: Int) {
        let newest = u.order.compactMap { id in items.first { $0.id == id } }.last { $0.state == .done && !$0.branch.isEmpty }
        guard let it = newest, !it.fixStarted.isEmpty, !it.acceptedCommit.isEmpty,
              let tip = refs.commits["refs/heads/" + it.branch], tip != it.acceptedCommit,
              contains(it.acceptedCommit, tip) == true else { return ("", 0) }
        if onlyBaseMerges?(it.acceptedCommit, prHead) == true {
            if contains(tip, prHead) == true { return ("", 0) }
            if contains(prHead, tip) == true { return (tip, countCommits(root, from: prHead, to: tip)) }
        }
        return (tip, countCommits(root, from: it.acceptedCommit, to: tip))
    }

    static func countCommits(_ root: String, from: String, to: String) -> Int {
        let g = git(root, ["rev-list", "--first-parent", "--count", from + ".." + to])
        return Int(g.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    static func realPath(_ p: String) -> String { ((p as NSString).resolvingSymlinksInPath as NSString).standardizingPath }

    /// Git's record of a worktree on `branch` whose folder is gone, dropped, so
    /// one can be made again.
    static func forgetGoneWorktree(_ root: String, branch: String) {
        let list = git(root, ["worktree", "list", "--porcelain"])
        guard let path = WorktreeCore.worktreePath(forBranch: branch, inPorcelain: list.out),
              !FileManager.default.fileExists(atPath: path) else { return }
        _ = git(root, ["worktree", "remove", path])
    }

    /// Why `branch`'s checkouts can't be left as they are: uncommitted
    /// changes, and where. `worktree`: the item's own, looked at too while it's
    /// on no branch (a rebase under way). Empty when there are none.
    static func uncommitted(_ root: String, branch: String, worktree: String) -> String {
        let list = git(root, ["worktree", "list", "--porcelain"])
        if !list.ok { return "couldn't list the worktrees: \(lastLine(list.err, "git worktree list failed"))" }
        for w in WorktreeCore.parseWorktrees(porcelain: list.out)
        where w.branch == branch || (w.isDetached && !worktree.isEmpty && realPath(w.path) == realPath(worktree)) {
            if !FileManager.default.fileExists(atPath: w.path) { continue }
            let st = git(w.path, ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=dirty"])
            if !st.ok { return "couldn't look at \(w.path): \(lastLine(st.err, "git status failed"))" }
            let files = Queue.porcelainEntries(st.out).map(\.path)
            if !files.isEmpty {
                let filters = SandboxedGit.filterNote(st.err)
                return "\(w.path) has uncommitted changes (\(Queue.uncommittedList(files))). Commit or remove them first"
                    + (filters.isEmpty ? "" : ". \(filters)")
            }
        }
        return ""
    }

    /// Why Update PR can't accept a fix's commits, `from` (accepted) to `tip`
    /// (as the card showed it), as things are now. Empty when it can.
    static func fixRefusal(_ root: String, branch: String, from: String, tip: String, worktree: String) -> String {
        let now = branchCommit(root, "refs/heads/" + branch)
        if now != tip {
            return "Nothing was pushed: \(branch) moved since the card was shown (it was at \(shortSha(tip)), it's at "
                + "\(shortSha(now)) now). Look at the card again."
        }
        if !git(root, ["merge-base", "--is-ancestor", from, tip]).ok {
            return "Nothing was pushed: \(branch) (\(shortSha(tip))) no longer contains the accepted commit \(shortSha(from)): "
                + "it was rewritten. Have the fix committed on top of \(shortSha(from)) instead."
        }
        let left = uncommitted(root, branch: branch, worktree: worktree)
        return left.isEmpty ? "" : "Nothing was pushed: \(left)."
    }

    /// The conflicts of a unit's accepted work with where its PR goes, or
    /// would go. `error`: that isn't known yet.
    struct FoundConflicts {
        var error = "", onto = ""
        var conflicts = QueueTargetConflicts()
    }

    static func findConflicts(_ root: String, _ rd: QueueStackReady, def: String, cache: IntegrationCache) -> FoundConflicts {
        var f = FoundConflicts()
        let qdir = Queue.queueDir(root)
        let owner = Queue.baseOwner(rd.base, items: Queue.loadItems(qdir), stack: { stackOf(qdir, $0) })
        var asked = ""
        let onto = Queue.prOnto(rd.base, defaultBranch: def, owner: owner,
                                facts: baseFacts(root, branch: rd.branch, base: rd.base, def: def, owner: owner,
                                                 refs: nil, error: &asked))
        f.onto = onto.onto
        if f.onto.isEmpty {
            f.error = asked.isEmpty ? onto.waits : asked
            return f
        }
        f.conflicts = targetConflicts(root, head: rd.commit, branch: f.onto, cache: cache)
        return f
    }

    /// The checks that failed on a unit's PR at the accepted commit, as origin
    /// and GitHub have it now. `error`: why they can't be fixed from there.
    struct FoundChecks {
        var error = "", checks = "", target = ""
        var failed: [JSONValue] = []
    }

    /// `start`: the accepted commit, or that with what Update branch merged in.
    /// GitHub and origin were just asked.
    static func findFailedChecks(_ root: String, _ unit: FixableUnit, start: String, def: String,
                                 cache: IntegrationCache) -> FoundChecks {
        var f = FoundChecks()
        let rd = unit.rd
        func no(_ why: String) -> FoundChecks {
            f.error = why
            return f
        }
        let (pr, heads) = cache.locked {
            (cache.prs[prKey(root, unit.prUrl)] ?? QueueRemotePr(), cache.heads[root] ?? QueueRemoteHeads())
        }
        let name = "PR #\(Queue.prNumber(unit.prUrl))"
        if !pr.ok { return no("couldn't ask GitHub about \(name): \(pr.error)") }
        if !heads.ok { return no("couldn't ask origin for \(unit.prBranch): \(heads.error)") }
        if !pr.isOpen { return no("\(name) is \(pr.state.lowercased()), not open") }
        if pr.crossRepository || pr.headRefName != unit.prBranch {
            return no("\(name)'s head is no longer \(unit.prBranch) on origin")
        }
        // A repair starts from the accepted work, so that must be all there is on the PR.
        let head = heads.heads[unit.prBranch] ?? ""
        if head != start {
            if !head.isEmpty && git(root, ["merge-base", "--is-ancestor", head, rd.commit]).ok {
                return no("\(name) doesn't have everything accepted yet. Update PR first, and GitHub checks that")
            }
            return no("origin's \(unit.prBranch) is at \(shortSha(head)), not at the accepted \(shortSha(rd.commit)): "
                + "someone else pushed to it. Look at \(name) yourself")
        }
        if pr.headRefOid != start { return no("GitHub hasn't caught up with the last push to \(name). Try again in a moment") }
        f.checks = pr.checks
        f.target = pr.baseRefName.isEmpty ? def : pr.baseRefName
        if f.checks == "fail" {
            f.failed = failedChecks(root, pr, cache: cache)
            if f.failed.isEmpty { return no("GitHub cancelled \(name)'s checks, and none of them failed. Re-run CI instead") }
        }
        return f
    }

    /// What's wrong with a unit's PR, for its fix.
    struct FixProblem {
        var error = "", target = "", targetCommit = ""
        /// What the fix builds on: the accepted commit, or the PR's head when
        /// that's it with the base merged in (Update branch); `updatedWith`, that base.
        var start = "", updatedWith = ""
        var files: [String] = []
        var failed: [JSONValue] = []
        var hasCI = false
    }

    static func fixProblem(_ root: String, _ sid: String, _ unit: FixableUnit, item: QueueItem, def: String,
                           cache: IntegrationCache) -> FixProblem {
        var p = FixProblem()
        let rd = unit.rd, start = "Nothing was started: "
        let tip = branchCommit(root, "refs/heads/" + rd.branch)
        p.start = rd.commit
        if !unit.prUrl.isEmpty {
            integrationLookUp(root, IntegrationLookups(heads: true, prUrls: [unit.prUrl]), cache: cache)
            let (pr, head) = cache.locked {
                (cache.prs[prKey(root, unit.prUrl)] ?? QueueRemotePr(), cache.heads[root]?.heads[unit.prBranch] ?? "")
            }
            let ours = pr.isOpen && !pr.crossRepository && pr.headRefName == unit.prBranch
            if ours, onlyBaseMerges(root, from: rd.commit, to: head, base: pr.baseRefName, cache: cache) {
                (p.start, p.updatedWith) = (head, pr.baseRefName)
            } else if ours, isUpdating(root, prUrl: unit.prUrl, cache: cache) {
                // A fix from the commit before GitHub's merge couldn't be pushed.
                p.error = start + "GitHub is updating PR #\(Queue.prNumber(unit.prUrl))'s branch. Try again once it has"
                return p
            }
        }
        let updated = atUpdate(root, tip: tip, accepted: rd.commit, updated: p.start)
        if !item.fixStarted.isEmpty, tip != rd.commit, !updated, !rd.commit.isEmpty,
           git(root, ["merge-base", "--is-ancestor", rd.commit, tip]).ok {
            let on = p.start != rd.commit && git(root, ["merge-base", "--is-ancestor", p.start, tip]).ok
            let n = countCommits(root, from: on ? p.start : rd.commit, to: tip)
            p.error = start + "\(rd.branch) has \(Queue.fixCommitsText(n)) already. \(unit.prUrl.isEmpty ? "Open PR" : "Update PR") "
                + "accepts \(n == 1 ? "it" : "them")"
            return p
        }
        p.error = pinnedHolds(root, branch: rd.branch, commit: rd.commit, of: rd.commitOf, accepted: rd.accepted,
                              updated: updated ? tip : "")
            .replacingOccurrences(of: "Nothing was pushed: ", with: start)
        if !p.error.isEmpty { return p }
        let left = uncommitted(root, branch: rd.branch, worktree: item.worktree)
        if !left.isEmpty {
            p.error = start + left
            return p
        }
        // A conflict first: GitHub runs no checks on a PR that has one.
        let c = findConflicts(root, rd, def: def, cache: cache)
        let why = c.error.isEmpty ? c.conflicts.error : c.error
        if why.isEmpty && !c.conflicts.files.isEmpty {
            (p.target, p.targetCommit, p.files) = (c.onto, c.conflicts.target, c.conflicts.files)
            if !unit.prUrl.isEmpty {
                p.hasCI = cache.locked { !(cache.prs[prKey(root, unit.prUrl)]?.checkList ?? []).isEmpty }
            }
            return p
        }
        if unit.prUrl.isEmpty {
            p.error = start + (why.isEmpty ? "\(sid) has no conflicts with \(c.onto), and no pull request yet" : why)
            return p
        }
        let f = findFailedChecks(root, unit, start: p.start, def: def, cache: cache)
        if !f.error.isEmpty { p.error = start + f.error }
        else if f.failed.isEmpty {
            p.error = start + (why.isEmpty ? "PR #\(Queue.prNumber(unit.prUrl)) has no conflicts with \(c.onto), and none of its "
                + "checks failed" : why)
        }
        (p.target, p.failed, p.hasCI) = (f.target, f.failed, true)
        return p
    }
}

extension DaemonServer {
    static let queueFixWatchMs = 2000

    /// The open pane of the agent `unit`'s fix was started with: launched with
    /// its brief, else an agent in the fix's worktree (its conversation resumed).
    func queueFixPane(_ unit: String, _ it: QueueItem) -> String {
        guard !it.fixStarted.isEmpty else { return "" }
        let live = orderedSessions().filter { $0.exit == nil }
        if let s = live.first(where: { Queue.startsFix($0.launchArgv, unit: unit) }) { return s.paneId }
        guard !it.worktree.isEmpty else { return "" }
        let dir = QI.realPath(it.worktree)
        return live.first {
            guard $0.runsAgent, taskOfWorker(paneId: $0.paneId) == nil else { return false }
            let cwd = QI.realPath($0.currentCwd)
            return cwd == dir || cwd.hasPrefix(dir + "/")
        }?.paneId ?? ""
    }

    /// Start a fix: finds what's wrong with a stack's or loose item's PR (a
    /// conflict, else failed checks) and answers with the worktree to open the
    /// agent in, its argv and its brief; or with the pane it's open in already.
    func queueStartFix(client: ControlClient, root: String, sid: String) {
        let reply: ([String: JSONValue]) -> Void = { [weak self] o in if !client.closed { self?.replyControl(client, o) } }
        guard Queue.isStackId(sid) || Queue.isItemId(sid) else {
            return reply(ipcFail("queue_start_fix needs a stack id (s…) or an item id (q…)"))
        }
        let run = queueRunner(root)
        guard run.fixStarting.insert(sid).inserted else {
            return reply(ipcFail("Nothing was started: a fix of \(sid) is being started already"))
        }
        let finish: ([String: JSONValue]) -> Void = { o in
            run.fixStarting.remove(sid)
            reply(o)
        }
        let fail: (String) -> Void = { finish(ipcFail($0)) }
        let cache = queueBG()
        let hasChecks = queueRepoHasChecks(root), qdir = Queue.queueDir(root)
        // The unit as the queue has it now, and what's in the way of a fix.
        func look(_ def: String) -> (unit: QI.FixableUnit, item: QueueItem, error: String) {
            let u = QI.fixableUnit(root, sid, def: def)
            let it = QI.itemOf(qdir, u.rd.commitOf) ?? QueueItem()
            var error = u.error
            if error.isEmpty && queueRunner(root).publishes[sid]?.working == true {
                error = "Nothing was started: \(sid)'s pull request is being opened or updated now"
            }
            if error.isEmpty && cache.locked({ cache.inFlight.contains(QI.updateKey(root, sid)) }) {
                error = "Nothing was started: \(sid)'s branch is being updated now"
            }
            return (u, it, error)
        }
        inBackground({ QI.defaultBranch(root) }) { [weak self] def in
            guard let self else { return }
            let (unit, item, error) = look(def)
            if !error.isEmpty { return fail(error) }
            let open = self.queueFixPane(sid, item)
            if !open.isEmpty {
                return finish(ipcOk(["unit": .string(sid), "existing": .bool(true), "pane": .string(open),
                                     "worktree": .string(item.worktree), "branch": .string(item.branch)]))
            }
            let rd = unit.rd
            self.inBackground({ () -> QI.FixProblem in
                let p = QI.fixProblem(root, sid, unit, item: item, def: def, cache: cache)
                if p.error.isEmpty { QI.forgetGoneWorktree(root, branch: rd.branch) }
                return p
            }) { [weak self] p in
                guard let self else { return }
                if !p.error.isEmpty {
                    self.queueChanged(root)  // the card says what was found
                    return fail(p.error)
                }
                self.ensureWorktreeAsync(forBranch: rd.branch, directory: root, agentBranch: true) { [weak self] made in
                    guard let self else { return }
                    guard case .success(let dir) = made else {
                        guard case .failure(let e) = made else { return }
                        return fail("Nothing was started: couldn't make a worktree on \(rd.branch): \(WorktreeCore.errorMessage(e))")
                    }
                    self.inBackground({ () -> String in
                        let head = QI.branchCommit(dir, "HEAD")
                        if head != rd.commit && !QI.atUpdate(root, tip: head, accepted: rd.commit, updated: p.start) {
                            return "\(dir) isn't at the accepted \(QI.shortSha(rd.commit))"
                        }
                        let left = QI.uncommitted(root, branch: rd.branch, worktree: dir)
                        if !left.isEmpty || head == p.start { return left }
                        // On top of what Update branch merged in, so Update PR can push the fix.
                        let failed = "couldn't fast-forward \(rd.branch) to origin's: "
                        switch AgentWorktree.fastForwardOptions(worktree: dir, commit: p.start) {
                        case .failure(let refusal): return failed + refusal.why
                        case .success(let options):
                            let ff = QI.git(dir, options + ["merge", "--quiet", "--ff-only", p.start])
                            return ff.ok ? "" : failed + QI.lastLine(ff.err, "git merge failed")
                        }
                    }) { [weak self] why in
                        guard let self else { return }
                        if !why.isEmpty { return fail("Nothing was started: \(why)") }
                        var (now, it, error) = look(def)
                        if !error.isEmpty { return fail(error) }
                        if now.rd.commit != rd.commit || now.rd.commitOf != rd.commitOf || now.prUrl != unit.prUrl {
                            return fail("Nothing was started: \(sid) changed meanwhile. Try again.")
                        }
                        it.fixStarted = Queue.now()
                        it.worktree = dir
                        if case .failure(let e) = Queue.saveItem(qdir, it) { return fail(e.message) }
                        self.queueWatchFixes(root)
                        self.queueChanged(root)
                        let brief = Queue.fixBrief(unit: sid, title: now.title, prUrl: now.prUrl, branch: rd.branch,
                                                   commit: p.start, updatedWith: p.updatedWith, target: p.target, targetCommit: p.targetCommit,
                                                   files: p.files, failed: p.failed, hasCI: p.hasCI, hasChecks: hasChecks)
                        var out: [String: JSONValue] = [
                            "unit": .string(sid), "existing": .bool(false), "worktree": .string(dir),
                            "branch": .string(rd.branch), "commit": .string(p.start), "command": .string(self.queueSettings.worker),
                            "argv": .array(Queue.agentArgv(self.queueSettings.worker, brief: brief).map { .string($0) }),
                            "brief": .string(brief), "target_branch": .string(p.target),
                            "problem": .string(p.files.isEmpty ? "checks" : "conflict"),
                        ]
                        if p.files.isEmpty {
                            out["failed_checks"] = .array(p.failed.map { $0.objectValue?["name"] ?? .string("") })
                        } else {
                            out["conflict_files"] = .array(p.files.map { .string($0) })
                            out["target_commit"] = .string(p.targetCommit)
                        }
                        finish(ipcOk(out))
                    }
                }
            }
        }
    }

    // MARK: - What a fix commits

    /// Where a branch's commit is kept, as text that changes with it. Read
    /// without git, as it's looked at every couple of seconds.
    private func queueBranchMark(_ root: String, _ branch: String) -> String {
        let git = (root as NSString).appendingPathComponent(".git") as NSString
        for file in ["refs/heads/" + branch, "reftable/tables.list"] {
            if let s = try? String(contentsOfFile: git.appendingPathComponent(file), encoding: .utf8) { return s }
        }
        return ""  // packed: no commit since
    }

    /// Each fix started in a queue, from its files alone: by the item whose
    /// branch it's on, and whether its card is gone.
    static func queueFixesStarted(_ qdir: String, _ items: [QueueItem]) -> [(fix: QueueFixWatch, gone: Bool)] {
        items.filter { !$0.fixStarted.isEmpty && $0.state == .done && !$0.branch.isEmpty }.map { it in
            let unit = Queue.unitIdOf(it, items)
            if Queue.isStackId(unit) {
                let stack = QI.stackOf(qdir, unit)
                return (QueueFixWatch(unit: unit, title: stack?.title ?? "", item: it), stack?.dismissed == it.branch)
            }
            let own = items.first { $0.id == unit }
            let gone = own?.prDismissed == it.branch && own?.prDismissedCommit == it.acceptedCommit
            return (QueueFixWatch(unit: unit, title: own?.title ?? "", item: it), gone)
        }
    }

    /// The branches with a fix started, watched for new commits, and for its
    /// agent's pane opening or closing, until their card is gone.
    func queueWatchFixes(_ root: String) {
        let qdir = Queue.queueDir(root)
        queueKeepFixes(root, Self.queueFixesStarted(qdir, Queue.loadItems(qdir)))
    }

    /// Watches these, as they are now. Whether one that was watched has a new
    /// commit, or its agent's pane opened or closed. Makes no runner, as a
    /// repository that's only on the overview's list has fixes too.
    @discardableResult
    func queueKeepFixes(_ root: String, _ started: [(fix: QueueFixWatch, gone: Bool)]) -> Bool {
        let was = queueFixes[root]?.branches ?? [:]
        var branches: [String: QueueFixWatch] = [:]
        var committed = false, moved = false
        for (fix, gone) in started {
            var fix = fix
            let branch = fix.item.branch
            fix.pane = queueFixPane(fix.unit, fix.item)
            // What it commits is the item's work too.
            if fix.item.ranSandboxed != "true", findSession(paneId: fix.pane)?.sandbox != nil {
                fix.item.ranSandboxed = "true"
                // As it is on disk now: `started` may have been read a while ago.
                let qdir = Queue.queueDir(root)
                if var it = QI.itemOf(qdir, fix.item.id), it.ranSandboxed != "true" {
                    it.ranSandboxed = "true"
                    _ = Queue.saveItem(qdir, it)
                }
            }
            if gone { continue }
            fix.mark = queueBranchMark(root, branch)
            if let before = was[branch] {
                committed = committed || before.mark != fix.mark
                moved = moved || before.mark != fix.mark || before.pane != fix.pane
            }
            branches[branch] = fix
            if !fix.pane.isEmpty { pushFix(root, fix.unit) }  // said only when it's news
        }
        // Its pane closed, or that fix is over: its line goes.
        for (branch, before) in was where !before.pane.isEmpty && branches[branch]?.pane.isEmpty != false { pushFix(root, before.unit) }
        if branches.isEmpty {
            queueFixes[root]?.branches = [:]
        } else {
            queueFixes[root, default: QueueFixes()].branches = branches
        }
        let ofPanes = { (fixes: [String: QueueFixWatch]) in fixes.mapValues { [$0.pane, $0.unit, $0.title] } }
        if ofPanes(was) != ofPanes(branches) { agentWorkSoon() }
        // Its next step is another one, in the list of every repository too.
        if committed { queueOverviewLook(root) }
        queueFixWatchNext(root)
        return moved
    }

    func queueFixWatchNext(_ root: String) {
        guard let fixes = queueFixes[root], !fixes.watching, !fixes.branches.isEmpty else { return }
        queueFixes[root]?.watching = true
        queueAfter(Self.queueFixWatchMs) { [weak self] in
            guard let self, let fixes = self.queueFixes[root] else { return }
            self.queueFixes[root]?.watching = false
            guard self.queueEnabled else { return }
            // A verify its agent stopped: the queue's clock may be at rest.
            if fixes.branches.values.contains(where: { !$0.pane.isEmpty }) { self.gateLookAtWaits() }
            if self.queueKeepFixes(root, fixes.branches.values.map { ($0, false) }) {
                if self.queueRunners[root] != nil { self.queueWatchFixes(root) }
                self.queueChanged(root)
            }
        }
    }
}
