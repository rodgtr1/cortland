import CortlandCore
import CortlandDaemonProtocol
import CryptoKit
import Foundation

// Merge readiness (docs/queue.md, "Merge readiness"), as the Linux cortlandd
// has it (tools/daemon/daemoncandidate.cpp): a stack's or loose item's
// accepted commit combined with the commit its target branch has now. Every
// integration view tries the merge (git merge-tree: no ref, index or worktree
// is touched). When you ask (queue check-merge), the combination's checks run
// in a disposable detached worktree of a commit no ref names, under the
// heavy-check permit. What they find is kept for exactly that pair of
// commits. Nothing here moves a branch, pushes or merges; only fetchTarget,
// before a push and for an open PR, fetches the target branch.

/// A merge check under way.
struct QueueCandidateRun {
    var dir = ""
    var head = ""
    var target = ""
    var started = ""
    /// Whoever waits for its result (check-merge --wait).
    var waiters: [([String: JSONValue]) -> Void] = []
}

/// Whether `head` conflicts with origin's `branch` as origin has it now.
struct QueueTargetConflicts {
    var error = ""  // why it can't be told
    var target = ""  // origin's commit of it (empty: origin has no such branch)
    var files: [String] = []  // in conflict (none: it merges)
}

extension QI {
    static let maxTrials = 512
    static let maxExplained = 20
    static let commitsPerSide = 3

    static func runKey(_ root: String, _ unit: String) -> String { root + "\n" + unit }

    static func runsDir(_ root: String) -> String {
        (Queue.queueDir(root) as NSString).appendingPathComponent("candidate-runs")
    }

    /// The last check of each unit, outside the repository: .cortland/queue
    /// can arrive with a clone or a pull, and a result from there proves nothing.
    static func resultsPath(_ root: String, cache: IntegrationCache) -> String {
        let dir = cache.locked { cache.candidatesDir }
        if dir.isEmpty { return "" }
        let key = SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
        return (dir as NSString).appendingPathComponent("\(key).json")
    }

    static func candidateResults(_ root: String, cache: IntegrationCache) -> [String: JSONValue] {
        let path = resultsPath(root, cache: cache)
        guard !path.isEmpty, let data = FileManager.default.contents(atPath: path),
              let v = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [:] }
        return v.objectValue ?? [:]
    }

    static func saveResult(_ root: String, unit: String, result: [String: JSONValue], cache: IntegrationCache) -> Bool {
        let path = resultsPath(root, cache: cache)
        if path.isEmpty { return false }
        var all = candidateResults(root, cache: cache)
        // Those of units that are gone go too.
        let qdir = Queue.queueDir(root)
        for u in all.keys where !FileManager.default.fileExists(
            atPath: Queue.isStackId(u) ? Queue.stackPath(qdir, u) : Queue.itemPath(qdir, u)) {
            all.removeValue(forKey: u)
        }
        all[unit] = .object(result)
        let dir = (path as NSString).deletingLastPathComponent
        guard (try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)) != nil,
              let data = try? JSONEncoder().encode(JSONValue.object(all)) else { return false }
        guard FileManager.default.createFile(atPath: path + ".tmp", contents: data, attributes: [.posixPermissions: 0o600]),
              rename(path + ".tmp", path) == 0 else { return false }
        return true
    }

    /// What of the checks is kept: each one's end, with the output of those that didn't pass.
    static func keptChecks(_ checks: [JSONValue]) -> [JSONValue] {
        checks.map { v in
            let c = v.objectValue ?? [:]
            var o: [String: JSONValue] = [:]
            for k in ["name", "command", "state", "reason", "exit_code", "duration_ms", "tests"] { if let x = c[k] { o[k] = x } }
            if c["state"]?.stringValue != "passed" {
                o["output_tail"] = .string(String(decoding: Data((c["output_tail"]?.stringValue ?? "").utf8)
                    .suffix(Queue.attemptOutputBytes), as: UTF8.self))
            }
            return .object(o)
        }
    }

    static func trialFrom(_ o: [String: JSONValue]) -> QueueMergeTrial {
        var t = QueueMergeTrial()
        t.ok = true
        t.clean = o["clean"]?.boolValue ?? false
        t.tree = o["tree"]?.stringValue ?? ""
        t.files = o["files"]?.arrayValue ?? []
        return t
    }

    /// Merges `head` into `target` on paper. The answer is for two commits,
    /// so it's kept; one git couldn't give isn't.
    static func tryMerge(_ root: String, head: String, target: String, cache: IntegrationCache) -> QueueMergeTrial {
        let key = root + "\n" + head + "\n" + target
        if let kept = cache.locked({ cache.trials[key] }) { return trialFrom(kept) }
        let g = git(root, ["merge-tree", "--write-tree", "--name-only", "-z", "--messages", target, head])
        var t = Queue.mergeTrialFrom(g.out, exitCode: g.code, err: g.err)
        if !t.ok { return t }
        // Who changed each file in conflict, on either side since they parted.
        func commits(_ inRef: String, _ notIn: String, _ path: String) -> JSONValue {
            let log = git(root, ["log", "--format=%h %s", "-n", String(commitsPerSide), inRef, "--not", notIn, "--",
                                 ":(top,literal)" + path])
            return .array(log.out.split(separator: "\n").map { .string(String($0.prefix(120))) })
        }
        for i in t.files.indices where i < maxExplained {
            var f = t.files[i].objectValue ?? [:]
            let path = f["path"]?.stringValue ?? ""
            f["target"] = commits(target, head, path)
            f["accepted"] = commits(head, target, path)
            t.files[i] = .object(f)
        }
        cache.locked {
            if cache.trials.count > maxTrials { cache.trials = [:] }
            cache.trials[key] = ["clean": .bool(t.clean), "tree": .string(t.tree), "files": .array(t.files)]
        }
        return t
    }

    /// Origin's `branch` fetched, unless git's record of it is at `commit`
    /// already. Why that commit still isn't here; empty when it is.
    static func fetchTarget(_ root: String, branch: String, commit: String, moved: inout Bool) -> String {
        let tracking = "refs/remotes/origin/" + branch
        if branchCommit(root, tracking) == commit { return "" }
        let f = git(root, ["fetch", "--quiet", "--no-tags", "--no-recurse-submodules", "origin",
                           "+refs/heads/\(branch):\(tracking)"])
        moved = f.ok
        // Another fetch may have had the ref just then: the commit is what counts.
        if !branchCommit(root, commit).isEmpty { return "" }
        let e = f.err.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? ""
        return "couldn't fetch origin's \(branch): \(e.isEmpty ? "git fetch failed" : e)"
    }

    /// Whether `head` conflicts with origin's `branch` as origin has it now
    /// (docs/queue.md, "Before a PR is pushed"): asks origin, fetches that
    /// one branch if its commit isn't here, and tries the merge on paper.
    static func targetConflicts(_ root: String, head: String, branch: String, cache: IntegrationCache) -> QueueTargetConflicts {
        var out = QueueTargetConflicts()
        let (sha, why) = originHead(root, branch)
        guard let sha else {
            out.error = "couldn't ask origin for \(branch): \(why)"
            return out
        }
        out.target = sha
        if sha.isEmpty { return out }  // nothing there to conflict with
        var moved = false
        out.error = fetchTarget(root, branch: branch, commit: sha, moved: &moved)
        if !out.error.isEmpty { return out }
        cache.locked {
            if var h = cache.heads[root], h.ok {
                h.heads[branch] = sha
                cache.heads[root] = h
            }
        }
        let t = tryMerge(root, head: head, target: sha, cache: cache)
        // A git that can't try it says nothing either way, as before this check.
        if !t.ok && !t.tooOld { out.error = "git couldn't try merging it into \(branch): \(t.error)" }
        out.files = t.files.map { $0.objectValue?["path"]?.stringValue ?? "" }
        if t.ok && !t.clean && out.files.isEmpty { out.error = "git says it conflicts with \(branch), but not where" }
        return out
    }

    /// A view's `candidate`: whether its accepted commit merges into its
    /// target as both are now, and what their checks together said. Left out
    /// for work that isn't all accepted, is merged, or whose PR needs sorting
    /// out first.
    static func addCandidate(_ root: String, refs: QueueRefs, heads: QueueRemoteHeads, now: Int64,
                             results: [String: JSONValue], cache: IntegrationCache, view: inout [String: JSONValue]) {
        let status = view["status"]?.stringValue ?? ""
        let next = view["next_action"]?.stringValue ?? ""
        let wanted = status == "not_published" || status == "published" || (status == "outstanding" && next == "push_to_pr")
            || (status == "unknown" && next == "refresh")
        let accepted = view["accepted"]?.objectValue ?? [:]
        let pr = view["pr"]?.objectValue ?? [:]
        var f = QueueCandidateFacts()
        f.head = accepted["commit"]?.stringValue ?? ""
        if !wanted || f.head.isEmpty { return }
        let unit = view["unit"]?.stringValue ?? ""
        f.branch = accepted["branch"]?.stringValue ?? ""
        f.branchTip = refs.commits["refs/heads/" + f.branch] ?? ""
        // Fast-forwarded to what Update branch made, for a fix: nothing of its own.
        if let updated = view["updated_head"]?.stringValue, atUpdate(root, tip: f.branchTip, accepted: f.head, updated: updated) {
            f.branchTip = f.head
        }
        // Where it goes: its PR's base, else where Open PR aims.
        f.targetBranch = pr["base"]?.stringValue ?? ""
        if f.targetBranch.isEmpty { f.targetBranch = view["base"]?.objectValue?["onto"]?.stringValue ?? "" }
        if f.targetBranch.isEmpty { f.targetBranch = view["target"]?.objectValue?["branch"]?.stringValue ?? "" }
        // That branch's commit: as origin just said, else as git last saw
        // origin, else (no origin has it) this repository's own.
        let tracked = refs.commits["refs/remotes/origin/" + f.targetBranch] ?? ""
        let asked = heads.ok ? heads.heads[f.targetBranch] ?? "" : ""
        let askedNow = heads.ok && now - heads.at <= Queue.integrationFreshMs
        f.target = askedNow ? asked : ""
        if f.target.isEmpty { f.target = tracked }
        if f.target.isEmpty { f.target = asked }
        if f.target.isEmpty { f.target = refs.commits["refs/heads/" + f.targetBranch] ?? "" }
        let hasOrigin = !tracked.isEmpty || heads.ok || git(root, ["config", "--get", "remote.origin.url"]).ok
        f.hasOrigin = hasOrigin
        // With no origin at all, this repository's branch is the only one.
        let evidence = view["evidence"]?.objectValue ?? [:]
        f.fresh = (evidence["complete"]?.boolValue == true
            && (evidence["age_secs"]?.doubleValue ?? .infinity) * 1000 <= Double(Queue.integrationFreshMs))
            || (!hasOrigin && pr.isEmpty)
        f.headOnPr = pr.isEmpty || status == "published"
        if !f.target.isEmpty {
            f.targetHere = git(root, ["cat-file", "-e", f.target + "^{commit}"]).ok
            if f.targetHere { f.trial = tryMerge(root, head: f.head, target: f.target, cache: cache) }
        }
        f.last = results[unit]?.objectValue ?? [:]
        f.running = cache.locked { cache.candidateRuns[runKey(root, unit)] } ?? [:]
        view["candidate"] = .object(Queue.candidateView(f))
    }

    /// A disposable worktree, its folder and git's record of it gone.
    static func removeDisposable(_ root: String, _ dir: String) -> String {
        let r = git(root, ["worktree", "remove", "--force", dir])
        if FileManager.default.fileExists(atPath: dir) { try? FileManager.default.removeItem(atPath: dir) }
        _ = git(root, ["worktree", "prune"])
        return r.ok || !FileManager.default.fileExists(atPath: dir) ? "" : lastLine(r.err, "git worktree remove failed")
    }
}

extension DaemonServer {
    /// queue_merge_check: the checks of `id`'s accepted commit combined with
    /// its target, as both are now (`wait`: answered when they end).
    func queueCandidateCheck(client: ControlClient, root: String, id: String, wait: Bool) {
        struct Plan {
            var error = "", unit = ""
            var view: [String: JSONValue] = [:]
        }
        let cache = queueBG()
        inBackground({ () -> Plan in
            var p = Plan()
            let items = Queue.loadItems(Queue.queueDir(root))
            p.unit = id
            if Queue.isItemId(id) {
                p.unit = items.first { $0.id == id }.map { Queue.unitIdOf($0, items) } ?? ""
                if p.unit.isEmpty {
                    p.error = "No queue item \(id) in \(root)"
                    return p
                }
            }
            // Origin and the PR are asked first: the pair is as of now.
            let views = QI.integrationViews(root, items: items, def: QI.defaultBranch(root), refs: nil, cache: cache,
                                            only: p.unit, refresh: true, next: nil)
            guard let first = views.first else {
                p.error = "Nothing was checked: \(p.unit) has no accepted work to merge yet"
                return p
            }
            p.view = first["candidate"]?.objectValue ?? [:]
            if p.view.isEmpty { p.error = "Nothing was checked: \(first["reason"]?.stringValue ?? "")" }
            return p
        }) { [weak self] p in
            guard let self else { return }
            let reply: ([String: JSONValue]) -> Void = { [weak self] o in
                if !client.closed { self?.replyControl(client, o) }
            }
            if !p.error.isEmpty { return reply(ipcFail(p.error)) }
            let state = p.view["state"]?.stringValue ?? ""
            let head = p.view["head"]?.stringValue ?? "", target = p.view["target"]?.stringValue ?? ""
            var res: [String: JSONValue] = ["unit": .string(p.unit), "candidate": .object(p.view)]
            if state == "unknown" { return reply(ipcFail("Nothing was checked: \(p.view["reason"]?.stringValue ?? "")")) }
            // A conflict has no combination to check; one that passed stands.
            if state == "conflict" || state == "ready" || state == "passed" {
                self.queueCandidateCancel(root, unit: p.unit, why: "what it was checking changed")
                self.queueChanged(root)
                res["started"] = .bool(false)
                return reply(ipcOk(res))
            }
            let going = self.queueRunner(root).candidates[p.unit]
            let same = going != nil && going?.head == head && going?.target == target
            if !same {
                self.queueCandidateCancel(root, unit: p.unit, why: "a check of newer commits replaced it")
                self.queueCandidateStart(root, unit: p.unit, head: head, target: target,
                                         targetBranch: p.view["target_branch"]?.stringValue ?? "")
            }
            if wait {
                self.queueRunner(root).candidates[p.unit]?.waiters.append(reply)
                return
            }
            res["started"] = .bool(!same)
            reply(ipcOk(res))
        }
    }

    func queueCandidateStart(_ root: String, unit: String, head: String, target: String, targetBranch: String) {
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let dir = (QI.runsDir(root) as NSString).appendingPathComponent("\(unit)-\(suffix)")
        queueRunner(root).candidates[unit] = QueueCandidateRun(dir: dir, head: head, target: target)
        queueCandidateState(root, unit: unit, state: "checking")
        DaemonLog.write("queue \(root): \(unit)'s accepted \(head.prefix(12)) is checked with \(targetBranch) at "
            + "\(target.prefix(12)) in \(dir)")
        let cache = queueBG()
        // Its result, for exactly these commits: kept, and said to whoever waits.
        let finish: (String, [String: JSONValue]) -> Void = { [weak self] commit, resp in
            guard let self else { return }
            let q = self.queueRunner(root)
            guard let run = q.candidates[unit], run.dir == dir else { return }  // cancelled: nothing it found counts
            q.candidates.removeValue(forKey: unit)
            self.queueCandidateState(root, unit: unit, state: "")
            let (outcome, why) = Queue.candidateOutcome(commit: commit, response: resp)
            self.queueCandidateRemove(root, dir)
            var kept: [String: JSONValue] = ["head": .string(head), "target": .string(target),
                                             "target_branch": .string(targetBranch), "commit": .string(commit),
                                             "outcome": .string(outcome), "at": .string(Queue.now())]
            if !why.isEmpty { kept["why"] = .string(why) }
            let result = resp["result"]?.objectValue ?? [:]
            if let checks = result["checks"]?.arrayValue { kept["checks"] = .array(QI.keptChecks(checks)) }
            if let ev = result["evidence"] { kept["evidence"] = ev }
            let saved = QI.saveResult(root, unit: unit, result: kept, cache: cache)
            if !saved { DaemonLog.write("queue \(root): \(unit)'s merge check couldn't be kept") }
            DaemonLog.write("queue \(root): \(unit)'s merge check: \(outcome)\(why.isEmpty ? "" : ": " + why)")
            // The checks may have taken longer than origin's answer stays
            // fresh: asked again, so the view says whether its branch moved.
            let again = IntegrationLookups(heads: true)
            let qdir = Queue.queueDir(root)
            let url = Queue.isStackId(unit) ? QI.stackOf(qdir, unit)?.prUrl ?? "" : QI.itemOf(qdir, unit)?.prUrl ?? ""
            if !url.isEmpty { again.prUrls.append(url) }
            self.queueIntegrationLookUp(root, again)
            self.queueChanged(root)
            var said = kept
            said["unit"] = .string(unit)
            for w in run.waiters {
                w(saved ? ipcOk(said) : ipcFail("\(unit)'s merge check ended (\(outcome)), but its result couldn't be saved"))
            }
        }
        struct Made {
            var error = "", commit = ""
            var confinement: Verify.Confinement?
        }
        let config = sandboxConfig, home = daemonHomeDirectory(), environment = checkEnvironment()
        let controlSocket = self.config.controlSocketPath ?? "", daemonSocket = self.config.socketPath
        inBackground({ () -> Made in
            // As each ran, whatever [sandbox] says now. A run from before that
            // was kept counts as sandboxed if anything says it may have been.
            let sandboxed = Queue.sandboxedWork(unit, Queue.loadItems(Queue.queueDir(root))) {
                if !$0.ranSandboxed.isEmpty { return $0.ranSandboxed != "false" }
                return $0.sandbox && (config.enabled || (!$0.worktree.isEmpty && SandboxedGit.guards($0.worktree)))
            }
            let t = QI.tryMerge(root, head: head, target: target, cache: cache)
            if !t.ok { return Made(error: "git couldn't merge them: \(t.error)") }
            if !t.clean { return Made(error: "they conflict") }
            // The combination as a merge would make it, on no branch. It's
            // Cortland's, never the person's, and goes with the checkout.
            let commit = QI.git(root, ["-c", "user.name=Cortland", "-c", "user.email=cortland@localhost", "commit-tree", t.tree,
                                       "-p", target, "-p", head, "-m",
                                       "Cortland: \(head.prefix(12)) combined with \(targetBranch), for its checks only"])
            if !commit.ok { return Made(error: "git commit-tree failed: \(commit.err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))") }
            let made = commit.out.trimmingCharacters(in: .whitespacesAndNewlines)
            let parent = (dir as NSString).deletingLastPathComponent
            if (try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)) == nil {
                return Made(error: "couldn't make \(parent)")
            }
            // No hook runs, out here, in a checkout of a sandboxed agent's work.
            let add = QI.git(root, (sandboxed ? ["-c", "core.hooksPath=/dev/null"] : [])
                + ["worktree", "add", "--detach", "--quiet", dir, made], timeoutMs: 300_000)
            if !add.ok { return Made(error: "git worktree add failed: \(add.err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))") }
            if !sandboxed { return Made(commit: made) }
            // An agent's work, as its own checks ran: in a sandbox whose
            // workspace is this checkout alone, without an item's sandbox_allow.
            switch Verify.Confinement.ofWorktree(dir, config: config, home: home, environment: environment,
                                                 controlSocketPath: controlSocket, daemonSocketPath: daemonSocket) {
            case .success(let c): return Made(commit: made, confinement: c)
            case .failure(let e): return Made(error: "its checks need a sandbox, and one couldn't be made: \(e.message)")
            }
        }) { [weak self] made in
            guard let self else { return }
            guard self.queueRunner(root).candidates[unit]?.dir == dir else {
                return self.queueCandidateRemove(root, dir)  // cancelled while it was made
            }
            if !made.error.isEmpty { return finish("", ipcFail("the combination couldn't be set up: \(made.error)")) }
            var call = GateCall()
            call.item = unit
            call.queueRoot = root
            call.alive = { [weak self] in self?.queueRunners[root]?.candidates[unit]?.dir == dir }
            call.launch = { [weak self] answer in
                guard let self else { return answer(ipcFail("cortlandd is ending")) }
                self.queueRunner(root).candidates[unit]?.started = Queue.now()
                self.queueCandidateState(root, unit: unit, state: "checking")
                // The repository's checks, as config.toml and its verify.toml say,
                // in the combination's own checkout.
                self.headlessChecks.runBaseline(root: root, dir: dir, through: Int.max, confinement: made.confinement) { outcome in
                    switch outcome {
                    case .failed(let e): answer(ipcFail(e))
                    case .ran(let r): answer(ipcOk(Self.encodedJSON(r).objectValue ?? [:]))
                    }
                }
            }
            call.done = { resp, _ in finish(made.commit, resp) }
            self.gateEnter(call, worktree: dir, label: unit + " (merge check)", joinRunning: false) { [weak self] granted, reason in
                if !granted { self?.queueCandidateState(root, unit: unit, state: "waiting", reason: reason) }
            }
        }
    }

    /// What the views say of a merge check under way (its record in the cache).
    func queueCandidateState(_ root: String, unit: String, state: String, reason: String = "") {
        let run = queueRunners[root]?.candidates[unit]
        integration.locked {
            let key = QI.runKey(root, unit)
            guard let run, !state.isEmpty else {
                integration.candidateRuns.removeValue(forKey: key)
                return
            }
            var o: [String: JSONValue] = ["head": .string(run.head), "target": .string(run.target), "state": .string(state)]
            if !reason.isEmpty { o["reason"] = .string(reason) }
            if state == "checking" && !run.started.isEmpty { o["started"] = .string(run.started) }
            integration.candidateRuns[key] = o
        }
        queueChanged(root)
    }

    /// queue_merge_output: what a merge check under way is running.
    func queueCandidateOutput(_ root: String, unit: String) -> [String: JSONValue] {
        var out: [String: JSONValue] = ["unit": .string(unit), "running": .bool(false)]
        guard let run = queueRunners[root]?.candidates[unit] else { return out }
        out["running"] = .bool(!run.started.isEmpty)
        out["head"] = .string(run.head)
        return out
    }

    @discardableResult
    func queueCandidateCancel(_ root: String, unit: String, why: String) -> Bool {
        let q = queueRunner(root)
        guard let run = q.candidates.removeValue(forKey: unit) else { return false }
        queueCandidateState(root, unit: unit, state: "")
        DaemonLog.write("queue \(root): \(unit)'s merge check stopped: \(why)")
        gateCancelItem(root: root, item: unit)  // waiting for its permit: out of the line
        headlessChecks.stopBaseline(run.dir, why: why)
        // After what it ran has had a moment to go.
        queueAfter(500) { [weak self] in self?.queueCandidateRemove(root, run.dir) }
        for w in run.waiters { w(ipcFail("\(unit)'s merge check was stopped: \(why)")) }
        return true
    }

    /// A view was read: a merge check of commits that have moved is stopped.
    func queueCandidateViewed(_ root: String, before: [String: String], view: [String: JSONValue]) {
        let unit = view["unit"]?.stringValue ?? ""
        // One started since the view was asked for is for newer commits than it knows.
        guard let run = queueRunners[root]?.candidates[unit], before[unit] == run.dir else { return }
        let c = view["candidate"]?.objectValue ?? [:]
        let head = c["head"]?.stringValue ?? "", target = c["target"]?.stringValue ?? ""
        if head == run.head && target == run.target { return }
        queueCandidateCancel(root, unit: unit, why: c.isEmpty ? "its work isn't all accepted, or is merged already"
            : head != run.head ? "the accepted commit changed from \(run.head.prefix(7)) to \(head.prefix(7))"
            : "\(c["target_branch"]?.stringValue ?? "") moved from \(run.target.prefix(7)) to \(target.prefix(7))")
    }

    func queueCandidateRuns(_ root: String) -> [String: String] {
        (queueRunners[root]?.candidates ?? [:]).mapValues(\.dir)
    }

    func queueCandidateRemove(_ root: String, _ dir: String) {
        let runs = Verify.cleanPath(QI.runsDir(root))
        let d = Verify.cleanPath(dir)
        guard d.hasPrefix(runs + "/"), !d.dropFirst(runs.count + 1).contains("/") else { return }
        inBackground({ QI.removeDisposable(root, d) }) { note in
            if !note.isEmpty { DaemonLog.write("queue \(root): merge check's worktree \(d): \(note)") }
        }
    }
}
