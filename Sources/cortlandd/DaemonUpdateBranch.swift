import CortlandCore
import CortlandDaemonProtocol
import Foundation

// Update branch: GitHub merges the PR's base into its branch, as the button on
// github.com does. And telling that merge from someone else's commits.

extension QI {
    /// Whether commit `to` is `from` with nothing on top but merges of `base`:
    /// down its first parents to `from`, each commit merges one that's in
    /// origin's `base` (which may have moved on since), and has exactly the
    /// files git's own merge of the two has: nothing changed by hand.
    static func onlyBaseMerges(_ root: String, from: String, to: String, base: String, cache: IntegrationCache) -> Bool {
        if from.isEmpty || to.isEmpty || base.isEmpty || from == to { return false }
        let known = cache.locked { cache.heads[root]?.heads[base] ?? "" }
        let tips = [known, "refs/remotes/origin/" + base].filter { !$0.isEmpty }.map { branchCommit(root, $0) }.filter { !$0.isEmpty }
        let key = ([root, "updated", from, to] + tips).joined(separator: "\n")
        if let kept = cache.locked({ cache.ancestry[key] }) { return kept }
        // nil: git couldn't say, such as for a commit that isn't here.
        func look() -> Bool? {
            var at = to
            while at != from {
                let g = git(root, ["show", "--no-patch", "--format=%T %P", at])
                if !g.ok { return nil }
                let f = g.out.split(whereSeparator: \.isWhitespace).map(String.init)
                guard f.count == 3 else { return false }
                let (tree, branch, merged) = (f[0], f[1], f[2])
                if !tips.contains(where: { git(root, ["merge-base", "--is-ancestor", merged, $0]).ok }) { return false }
                let t = tryMerge(root, head: branch, target: merged, cache: cache)
                if !t.ok { return nil }
                if !t.clean || t.tree != tree { return false }
                at = branch
            }
            return true
        }
        guard let answer = look() else { return false }
        cache.locked {
            if cache.ancestry.count > maxAncestry { cache.ancestry = [:] }
            cache.ancestry[key] = answer
        }
        return answer
    }

    /// Whether the PR's head is the accepted commit, or that with its base merged in.
    static func isCurrent(_ root: String, _ pr: QueueRemotePr, accepted: String, cache: IntegrationCache) -> Bool {
        pr.headRefOid == accepted || onlyBaseMerges(root, from: accepted, to: pr.headRefOid, base: pr.baseRefName, cache: cache)
    }

    /// Whether `tip` is `updated` (the accepted commit with only its base
    /// merged in, onlyBaseMerges), or one of the merges on the way there.
    static func atUpdate(_ root: String, tip: String, accepted: String, updated: String) -> Bool {
        if tip.isEmpty || tip == accepted || updated == accepted { return false }
        return tip == updated || (git(root, ["merge-base", "--is-ancestor", accepted, tip]).ok
            && git(root, ["merge-base", "--is-ancestor", tip, updated]).ok)
    }

    /// Whether GitHub is still merging, from an Update branch asked for here
    /// (forgotten once a lookup sees the PR's head move).
    static func isUpdating(_ root: String, prUrl: String, cache: IntegrationCache) -> Bool {
        cache.locked { cache.branchUpdates[prKey(root, prUrl)]?.error.isEmpty == true }
    }

    /// What `cache.inFlight` holds while `sid`'s Update branch is at work.
    static func updateKey(_ root: String, _ sid: String) -> String { "update\n" + root + "\n" + sid }

    /// Fetches the PR's branch and its base when their commits aren't here, so
    /// a merge GitHub made can be told from someone else's commits. True when
    /// one was fetched.
    static func fetchPrBranches(_ root: String, _ pr: QueueRemotePr, cache: IntegrationCache) -> Bool {
        guard pr.ok, pr.state != "CLOSED", !pr.crossRepository else { return false }
        let heads = cache.locked { cache.heads[root]?.heads ?? [:] }
        var fetched = false
        for (branch, commits) in [(pr.headRefName, [pr.headRefOid, heads[pr.headRefName] ?? ""]),
                                  (pr.baseRefName, [heads[pr.baseRefName] ?? ""])] where !branch.isEmpty {
            guard let missing = commits.first(where: { !$0.isEmpty && branchCommit(root, $0).isEmpty }) else { continue }
            var moved = false
            _ = fetchTarget(root, branch: branch, commit: missing, moved: &moved)
            if moved { fetched = true }
        }
        return fetched
    }
}

extension DaemonServer {
    /// Update branch: asks GitHub to merge the PR's base into its branch. Only
    /// as the person clicks it (Queue.agentMay refuses an agent's pane).
    func queueUpdateBranch(client: ControlClient, root: String, sid: String) {
        let reply: ([String: JSONValue]) -> Void = { [weak self] o in if !client.closed { self?.replyControl(client, o) } }
        guard Queue.isStackId(sid) || Queue.isItemId(sid) else {
            return reply(ipcFail("queue_update_branch needs a stack id (s…) or an item id (q…)"))
        }
        // One at a time.
        let busy = QI.updateKey(root, sid)
        let cache = queueBG()
        guard cache.locked({ cache.inFlight.insert(busy).inserted }) else {
            return reply(ipcFail("Nothing was updated: \(sid)'s branch is being updated already"))
        }
        let finish: ([String: JSONValue]) -> Void = { o in
            cache.locked { _ = cache.inFlight.remove(busy) }
            reply(o)
        }
        inBackground({ QI.fixableUnit(root, sid, def: QI.defaultBranch(root)) }) { [weak self] unit in
            guard let self else { return }
            if !unit.error.isEmpty { return finish(ipcFail(unit.error)) }
            func no(_ why: String) { finish(ipcFail("Nothing was updated: " + why)) }
            if unit.prUrl.isEmpty { return no("\(sid) has no pull request") }
            // What the card doesn't offer it during, for a window that's behind.
            let run = self.queueRunner(root)
            if run.publishes[sid]?.working == true { return no("\(sid)'s pull request is being opened or updated now") }
            let item = QI.itemOf(Queue.queueDir(root), unit.rd.commitOf)
            if run.fixStarting.contains(sid) || item.map({ !self.queueFixPane(sid, $0).isEmpty }) == true {
                return no("a fix of \(sid) is under way, which couldn't be pushed after it")
            }
            self.queueAskUpdateBranch(root: root, sid: sid, unit: unit, cache: cache, finish: finish)
        }
    }

    private func queueAskUpdateBranch(root: String, sid: String, unit: QI.FixableUnit, cache: IntegrationCache,
                                      finish: @escaping ([String: JSONValue]) -> Void) {
        struct Found {
            var error = ""
            var asked = false
        }
        inBackground({ () -> Found in
            var f = Found()
            func no(_ why: String) -> Found {
                f.error = "Nothing was updated: " + why
                return f
            }
            // As origin and GitHub have it now.
            let key = QI.prKey(root, unit.prUrl)
            QI.integrationLookUp(root, IntegrationLookups(heads: true, prUrls: [unit.prUrl]), cache: cache)
            let pr = cache.locked { cache.prs[key] ?? QueueRemotePr() }
            let number = Queue.prNumber(unit.prUrl), name = "PR #\(number)"
            if !pr.ok { return no("couldn't ask GitHub about \(name): \(pr.error)") }
            if !pr.isOpen { return no("\(name) is \(pr.state.lowercased()), not open") }
            if !QI.isCurrent(root, pr, accepted: unit.rd.commit, cache: cache) {
                return no("\(name) isn't at the accepted \(QI.shortSha(unit.rd.commit))")
            }
            if pr.mergeState != "BEHIND" { return no("GitHub doesn't say \(name) is behind \(pr.baseRefName) any more") }
            if QI.isUpdating(root, prUrl: unit.prUrl, cache: cache) { return no("GitHub is updating \(name)'s branch already") }
            let parts = Queue.normUrl(pr.url).components(separatedBy: "/")  // https://host/owner/repo/pull/7
            guard parts.count == 7, parts[5] == "pull" else { return no("can't tell \(name)'s repository from \(pr.url)") }
            let r = QI.gh(root, ["api", "--hostname", parts[2], "repos/\(parts[3])/\(parts[4])/pulls/\(number)/update-branch",
                                 "-X", "PUT"], cache: cache)
            let why = r.ok ? "" : Queue.updateRefusal(r.err.isEmpty ? r.out : r.err)
            cache.locked { cache.branchUpdates[key] = QueueBranchUpdate(at: QI.nowMs(), head: pr.headRefOid, error: why) }
            if r.ok { f.asked = true } else { f.error = "Update branch failed: \(why)" }
            return f
        }) { [weak self] f in
            guard let self else { return }
            self.queueChanged(root)  // the card says what came of it
            if f.asked { self.queueIntegrationLookUp(root, IntegrationLookups(heads: true, prUrls: [unit.prUrl])) }
            finish(f.error.isEmpty ? ipcOk(["unit": .string(sid), "updating": .bool(true)]) : ipcFail(f.error))
        }
    }
}
