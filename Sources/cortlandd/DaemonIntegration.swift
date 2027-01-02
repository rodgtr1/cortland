import CortlandCore
import CortlandDaemonProtocol
import Foundation

// The queue's integration view (docs/queue.md, "Integration") and the open
// PRs cortlandd follows until they merge ("While a PR is open"), as the Linux
// cortlandd has them (tools/daemon/daemonqueue_integration.cpp and
// daemonqueue_pr.cpp). Read-only: nothing here pushes, creates a PR or
// merges. What origin and GitHub say is looked up off the loop, kept per
// repository and reused until it's stale.

/// What origin and GitHub last said, per repository, shared by every
/// queue_list and queue_show and the lookups behind them (any thread, under
/// `lock`).
final class IntegrationCache: @unchecked Sendable {
    let lock = NSLock()
    var heads: [String: QueueRemoteHeads] = [:]  // root → origin's heads
    var prs: [String: QueueRemotePr] = [:]  // root + "\n" + PR URL → the PR
    var inFlight: Set<String> = []  // lookups started and not finished, by the keys above
    var ancestry: [String: Bool] = [:]  // root + "\n" + a + "\n" + b → a is in b
    /// Merge readiness (DaemonCandidate.swift): root + "\n" + accepted +
    /// "\n" + target → {clean, tree, files}; and the checks of a combination
    /// under way, root + "\n" + unit → {head, target, state, reason?}.
    var trials: [String: [String: JSONValue]] = [:]
    var candidateRuns: [String: [String: JSONValue]] = [:]
    /// When a PR in this repository was last seen to have merged, by root.
    var prMergedAt: [String: Int64] = [:]
    /// Why GitHub stopped a job, by its check's URL: asked once each.
    var stopReasons: [String: QueueStopReason] = [:]
    /// Held while one is asked about, so two lookups at once don't both ask.
    let stopReasonLock = NSLock()
    /// What came of Re-run CI: root + "\n" + PR URL → each job, by its check's URL.
    var reruns: [String: [String: QueueRerun]] = [:]
    /// What came of Update branch: root + "\n" + PR URL → the last one.
    var branchUpdates: [String: QueueBranchUpdate] = [:]
    /// Of every wait between two lookups (tests: less, or 0: no rounds).
    var prPace: Double = Double(ProcessInfo.processInfo.environment["CORTLANDD_PR_PACE"] ?? "") ?? 1
    /// The environment gh runs in (its PATH finds it): the window's, as checks get.
    var env: [String: String] = ProcessInfo.processInfo.environment
    /// Where merge checks' results are kept, outside any repository.
    var candidatesDir = ""

    func locked<T>(_ f: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try f()
    }
}

/// What a queue_list or queue_show should look up next: origin's heads, and
/// these PRs.
final class IntegrationLookups {
    var heads = false
    var prUrls: [String] = []
    init(heads: Bool = false, prUrls: [String] = []) {
        self.heads = heads
        self.prUrls = prUrls
    }
    var empty: Bool { !heads && prUrls.isEmpty }
}

/// The local branches and origin's copies of them, from one git run.
struct QueueRefs {
    var names: Set<String> = []  // full ref names: refs/heads/…, refs/remotes/origin/…
    var commits: [String: String] = [:]
    func local(_ b: String) -> Bool { !b.isEmpty && names.contains("refs/heads/" + b) }
    func onOrigin(_ b: String) -> Bool { !b.isEmpty && names.contains("refs/remotes/origin/" + b) }
}

/// Watching a repository's open PRs: one round at a time, and one more after
/// it for what was asked meanwhile. Apart from its runner: a repository that's
/// only on the list of those with open work has its PRs watched too.
struct QueuePrWatch {
    var working = false
    var again = false
    var againOlderThan: Int64 = -1
    /// When the next round is due (0: no PR is open).
    var nextMs: Int64 = 0
    /// In `queuePrLine`, for answers older than `lineOlderThan`.
    var inLine = false
    var lineOlderThan: Int64 = -1

    /// The shorter of two `olderThanMs`; -1 is only those due.
    static func shorter(_ a: Int64, _ b: Int64) -> Int64 { a < 0 ? b : b < 0 ? a : min(a, b) }
}

/// One round of watching a repository's open PRs.
struct QueuePrRound {
    var changed = false
    var nextMs: Int64 = 0  // when the next one is due (0: no open PR, so never)
    var def = ""
    /// Units whose accepted work is all merged by such a PR → its commit.
    var merged: [String: String] = [:]
}

/// The queue's git and gh, off the loop.
enum QI {
    static let lookupTimeoutMs = 20_000
    /// How long a PR with no checks yet is asked about as if one were pending.
    static let prSettlingMs: Int64 = 3 * 60 * 1000
    static let maxAncestry = 4096
    static let maxPrLookups = 8
    /// Coming back to a window asks about PRs whose answer is older than this.
    static let activatedOlderThanMs: Int64 = 15 * 1000
    /// PRs due this soon are asked about along with one that's due now.
    static let togetherMs: Int64 = 10 * 1000
    /// From one repository's round to the next one's, when several are due.
    static let spreadMs = 2000

    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func lastLine(_ err: String, _ fallback: String) -> String {
        let why = err.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return why.isEmpty ? fallback : why
    }

    static func shortSha(_ s: String) -> String { s.isEmpty ? "nothing" : String(s.prefix(7)) }

    static func prKey(_ root: String, _ url: String) -> String { root + "\n" + url }

    static func stackOf(_ qdir: String, _ id: String) -> QueueStack? {
        if case .success(let st) = Queue.loadStack(qdir, id) { return st }
        return nil
    }

    static func itemOf(_ qdir: String, _ id: String) -> QueueItem? {
        if case .success(let it) = Queue.loadItem(qdir, id) { return it }
        return nil
    }

    /// A merged PR whose answer says which commit it had and which one merged
    /// it: it never changes, so it's never asked about again.
    static func settled(_ p: QueueRemotePr) -> Bool {
        p.ok && p.state == "MERGED" && !p.headRefOid.isEmpty && !p.mergeCommit.isEmpty
    }

    static func due(_ h: QueueRemoteHeads, _ now: Int64) -> Bool { !h.asked || now - h.at > Queue.integrationFreshMs }
    static func due(_ p: QueueRemotePr, _ now: Int64) -> Bool {
        if settled(p) { return false }
        return !p.asked || now - p.at > Queue.integrationFreshMs
    }

    // MARK: - git

    static func git(_ root: String, _ args: [String], timeoutMs: Int = 60_000) -> BGRun {
        BGProcess.git(root, args, timeoutMs: timeoutMs)
    }

    /// How long Open PR's and Update PR's pushes may take: a pre-push hook can
    /// run a test suite, so as long as the Git panel's push. Tests shorten it.
    static let pushTimeoutMs = Int(ProcessInfo.processInfo.environment["CORTLANDD_PUSH_TIMEOUT_MS"] ?? "") ?? 30 * 60_000

    static func gh(_ root: String, _ args: [String], cache: IntegrationCache, timeoutMs: Int = 60_000,
                   keepBytes: Int = 0) -> BGRun {
        BGProcess.gh(root, args, env: cache.locked { cache.env }, timeoutMs: timeoutMs, keepBytes: keepBytes)
    }

    static func hasGh(_ cache: IntegrationCache) -> Bool { !BGProcess.ghPath(cache.locked { cache.env }).isEmpty }

    static func branchExists(_ root: String, _ b: String) -> Bool {
        git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/" + b]).ok
    }

    /// origin's HEAD, else main, else master, else what the main checkout is on.
    static func defaultBranch(_ root: String) -> String {
        let g = git(root, ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"])
        let o = g.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if g.ok, o.hasPrefix("origin/"), branchExists(root, String(o.dropFirst(7))) { return String(o.dropFirst(7)) }
        for b in ["main", "master"] where branchExists(root, b) { return b }
        let head = git(root, ["symbolic-ref", "--short", "HEAD"])
        return head.ok ? head.out.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    static func merged(_ root: String, _ branch: String, _ into: String) -> Bool {
        branchExists(root, branch) && git(root, ["merge-base", "--is-ancestor", branch, into]).ok
    }

    /// Commits on `into` the branch doesn't have; -1 when git can't say.
    static func behindExisting(_ root: String, _ branch: String, _ into: String) -> Int {
        let g = git(root, ["rev-list", "--count", branch + ".." + into])
        guard g.ok, let n = Int(g.out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return -1 }
        return n
    }

    static func loadRefs(_ root: String) -> QueueRefs {
        var r = QueueRefs()
        let g = git(root, ["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/remotes/origin"])
        guard g.ok else { return r }
        for line in g.out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard let name = parts.first, !name.isEmpty else { continue }
            r.names.insert(name)
            r.commits[name] = parts.count > 1 ? parts[1] : ""
        }
        return r
    }

    /// The commit of a full ref name ("refs/heads/main"); empty when there's none.
    static func branchCommit(_ root: String, _ ref: String) -> String {
        let g = git(root, ["rev-parse", "--verify", "--quiet", ref + "^{commit}"])
        return g.ok ? g.out.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    /// origin's `branch` as origin has it now: its commit, empty when origin
    /// has none. nil, with why, when origin couldn't be asked or answers more
    /// than one.
    static func originHead(_ root: String, _ branch: String) -> (sha: String?, why: String) {
        let ls = git(root, ["ls-remote", "--heads", "origin", "refs/heads/" + branch])
        if !ls.ok { return (nil, lastLine(ls.err, "git ls-remote failed")) }
        let lines = ls.out.split(separator: "\n")
        if lines.count > 1 { return (nil, "origin has more than one \(branch)") }
        let sha = lines.first.map { String($0.split(separator: "\t").first ?? "").trimmingCharacters(in: .whitespaces) } ?? ""
        return (sha, "")
    }

    /// What git says about a ready card's base (Queue.prOnto): from `refs`
    /// (git's record of origin, for queue_list), or, without them, origin
    /// itself (git ls-remote, for Open PR); `error` set when origin can't be asked.
    /// Merged into `def` here, or as git last saw it on origin: yours may be behind.
    static func baseFacts(_ root: String, branch: String, base: String, def: String, owner: QueueBaseOwner,
                          refs: QueueRefs?, error: inout String) -> QueueBaseFacts {
        var f = QueueBaseFacts()
        if base.isEmpty || base == def { return f }
        func onOrigin(_ b: String, _ error: inout String) -> Bool {
            if b.isEmpty { return false }
            if let refs { return refs.onOrigin(b) }
            let g = git(root, ["ls-remote", "--heads", "origin", "refs/heads/" + b])
            if !g.ok && error.isEmpty {
                let why = g.err.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? ""
                error = "Couldn't ask origin for \(b): \(why.isEmpty ? "git ls-remote failed" : why)"
            }
            return g.ok && !g.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if refs.map({ $0.local(base) }) ?? branchExists(root, base) {
            let targets = [def, "refs/remotes/origin/" + def]
            f.inDefault = targets.contains { git(root, ["merge-base", "--is-ancestor", base, $0]).ok }
            f.merged = f.inDefault
            if !f.merged {
                // Rebased or cherry-picked in: every commit has its copy ("-").
                f.merged = targets.contains {
                    let c = git(root, ["cherry", $0, base])
                    let lines = c.out.split(separator: "\n")
                    return c.ok && !lines.isEmpty && lines.allSatisfy { $0.hasPrefix("-") }
                }
                if f.merged {
                    // A fix may have moved the base since the branch started from it.
                    f.onBranch = [base, owner.reviewedCommit].contains {
                        !$0.isEmpty && git(root, ["merge-base", "--is-ancestor", $0, branch]).ok
                    }
                }
            }
        }
        if f.merged { return f }
        f.onOrigin = onOrigin(base, &error)
        if !f.onOrigin && owner.prBranch != base { f.prBranchOnOrigin = onOrigin(owner.prBranch, &error) }
        return f
    }

    /// "+12 −3" for base...branch, or empty.
    static func shortDiff(_ root: String, _ base: String, _ branch: String) -> String {
        let g = git(root, ["diff", "--shortstat", base + "..." + branch])
        guard g.ok else { return "" }
        func n(_ what: String) -> String {
            guard let r = g.out.range(of: "(\\d+) \(what)", options: .regularExpression) else { return "0" }
            return String(g.out[r].split(separator: " ").first ?? "0")
        }
        return "+\(n("insertion")) \u{2212}\(n("deletion"))"
    }

    /// What git and the evidence folders add to a Stack ready or Ready for
    /// PR card (its ready or held object): whether its branch is on origin,
    /// how far behind the default branch it is, its diff, where Open PR aims
    /// (Queue.prOnto, from git's record of origin) and each phase's evidence.
    static func cardFacts(_ root: String, _ rd: QueueStackReady, items: [QueueItem], refs: QueueRefs,
                          def: String, shown: [String: JSONValue] = [:]) -> [String: JSONValue] {
        var ro: [String: JSONValue] = [:]
        let qdir = Queue.queueDir(root)
        let exists = refs.local(rd.branch)
        ro["pushed"] = .bool(exists && refs.onOrigin(rd.branch))
        let n = exists ? behindExisting(root, rd.branch, def) : -1
        if n >= 0 {
            ro["behind"] = .number(Double(n))
            ro["behind_text"] = .string("behind \(def) by \(n)")
        }
        if exists && !rd.base.isEmpty {
            let d = shortDiff(root, rd.base, rd.branch)
            if !d.isEmpty { ro["diff"] = .string(d) }
        }
        let owner = Queue.baseOwner(rd.base, items: items, stack: { stackOf(qdir, $0) })
        var ignored = ""
        let onto = Queue.prOnto(rd.base, defaultBranch: def, owner: owner,
                                facts: baseFacts(root, branch: rd.branch, base: rd.base, def: def, owner: owner, refs: refs,
                                                 error: &ignored))
        if !onto.onto.isEmpty { ro["pr_base"] = .string(onto.onto) }
        if !onto.waits.isEmpty { ro["pr_waits"] = .string(onto.waits) }
        if !onto.note.isEmpty { ro["pr_note"] = .string(onto.note) }
        if onto.rebase { ro["pr_rebase"] = .bool(true) }
        var phases: [JSONValue] = []
        var evidence = 0
        // The card's own phases (a loose item's labelled by its title), each with its evidence.
        for p in shown["phases"]?.arrayValue ?? Queue.stackReadyJSON(rd, items: items)["phases"]?.arrayValue ?? [] {
            var po = p.objectValue ?? [:]
            let count = evidenceCount(qdir, po["id"]?.stringValue ?? "")
            po["evidence"] = .number(Double(count))
            evidence += count
            phases.append(.object(po))
        }
        ro["phases"] = .array(phases)
        ro["evidence"] = .number(Double(evidence))
        return ro
    }

    /// Files the worker saved to show its work (links neither followed nor counted).
    static func evidenceCount(_ qdir: String, _ id: String) -> Int {
        Queue.evidenceFiles(qdir, id).count
    }

    // MARK: - Lookups

    /// Look these up now and keep the answers. True when what's known
    /// changed (an answer, or whether it could be had).
    @discardableResult
    static func integrationLookUp(_ root: String, _ what: IntegrationLookups, cache: IntegrationCache) -> Bool {
        var changed = false
        if what.heads {
            let g = git(root, ["ls-remote", "--heads", "origin"], timeoutMs: lookupTimeoutMs)
            let at = nowMs()
            var h = QueueRemoteHeads()
            if g.ok {
                h = Queue.remoteHeadsFrom(g.out, at: at)
            } else {
                h.asked = true
                h.at = at
                h.error = lastLine(g.err, "git ls-remote failed")
            }
            cache.locked {
                let old = cache.heads[root] ?? QueueRemoteHeads()
                // The same answer after a stale one is news too.
                h.okAt = h.ok ? at : old.okAt
                changed = changed || !old.asked || at - old.at > Queue.integrationFreshMs || old.ok != h.ok
                    || old.heads != h.heads || old.error != h.error
                cache.heads[root] = h
            }
        }
        for url in what.prUrls.prefix(maxPrLookups) {
            let fields = "url,number,state,headRefName,headRefOid,baseRefName,isCrossRepository,mergeCommit"
            func ask(_ json: String) -> BGRun {
                gh(root, ["pr", "view", url, "--json", json], cache: cache, timeoutMs: lookupTimeoutMs)
            }
            var v = ask(fields + ",mergeable,mergeStateStatus,statusCheckRollup")
            // A token that may not read checks, or an older gh: the PR without them.
            if !v.ok && (v.err.contains("not accessible") || v.err.contains("Unknown JSON field")) { v = ask(fields) }
            let at = nowMs()
            var p = QueueRemotePr()
            if v.ok {
                p = Queue.remotePrFromJSON(Data(v.out.utf8), at: at)
                p.checkList = withStopReasons(root, p, cache: cache)
            } else {
                p.asked = true
                p.at = at
                let why = Queue.ghFailure(v.err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? v.out : v.err)
                p.error = "gh couldn't look it up: \(why.isEmpty ? "gh failed" : why)"
            }
            if fetchPrBranches(root, p, cache: cache) { changed = true }
            cache.locked {
                let old = cache.prs[prKey(root, url)] ?? QueueRemotePr()
                p.headSince = old.headSince != 0 && (!p.ok || old.headRefOid == p.headRefOid) ? old.headSince : at
                p.failures = p.ok ? 0 : old.failures + 1
                p.okAt = p.ok ? at : old.okAt
                // GitHub may still answer for the commit before the one origin has.
                let onOrigin = cache.heads[root]?.heads[p.headRefName] ?? ""
                // Or with a job's old result, just after Re-run CI.
                let key = prKey(root, url)
                for (job, r) in cache.reruns[key] ?? [:] where r.error.isEmpty && at - r.at > Queue.rerunSettlingMs {
                    cache.reruns[key]?[job] = nil
                    changed = true
                }
                let reruns = cache.reruns[key] ?? [:]
                let rerun = p.checkList.contains {
                    $0.objectValue?["state"]?.stringValue == "fail" && reruns[$0.objectValue?["url"]?.stringValue ?? ""]?.error.isEmpty == true
                }
                // Or before Update branch's merge is there.
                if let u = cache.branchUpdates[key], p.ok,
                   u.head != p.headRefOid || (u.error.isEmpty && at - u.at > Queue.rerunSettlingMs) {
                    cache.branchUpdates[key] = nil
                    changed = true
                }
                let updating = cache.branchUpdates[key]?.error.isEmpty == true
                let young = (p.checkList.isEmpty && at - p.headSince < prSettlingMs)
                    || (!onOrigin.isEmpty && onOrigin != p.headRefOid) || rerun || updating
                p.dueAt = at + Int64(Double(Queue.prRefreshMs(p, young: young, jitter: Double.random(in: 0..<1))) * cache.prPace)
                if p.ok && p.state == "MERGED" && !(old.ok && old.state == "MERGED") { cache.prMergedAt[root] = at }
                changed = changed || !old.asked || old.ok != p.ok || old.error != p.error || old.state != p.state
                    || old.headRefOid != p.headRefOid || old.headRefName != p.headRefName
                    || old.baseRefName != p.baseRefName || old.url != p.url || old.number != p.number
                    || old.mergeCommit != p.mergeCommit || old.crossRepository != p.crossRepository
                    || old.checks != p.checks || old.checkList != p.checkList || old.mergeState != p.mergeState
                    || old.mergeable != p.mergeable
                cache.prs[prKey(root, url)] = p
            }
        }
        return changed
    }

    /// Queue.depsMet's `landed` for after_mode: merged items (Queue.landing),
    /// from git and what `cache` knows of GitHub, each item's answer worked
    /// out once. `target` is the default branch's commit. A PR whose answer
    /// is due goes to `next`, or with `refresh` is asked about now.
    static func landedCheck(_ root: String, items: [QueueItem], def: String, target: String, cache: IntegrationCache,
                            refresh: Bool, next: IntegrationLookups?) -> (QueueItem) -> Queue.Landing {
        var known: [String: Queue.Landing] = [:]
        var originTarget: String?
        let qdir = Queue.queueDir(root)
        return { dep in
            if let l = known[dep.id] { return l }
            if originTarget == nil { originTarget = branchCommit(root, "refs/remotes/origin/" + def) }
            var f = QueueLandingFacts()
            f.defaultBranch = def
            f.target = target
            f.originTarget = originTarget ?? ""
            // Between two commits, so an answer kept never goes stale.
            f.contains = { a, b in
                let key = root + "\n" + a + "\n" + b
                if let v = cache.locked({ cache.ancestry[key] }) { return v }
                let g = git(root, ["merge-base", "--is-ancestor", a, b])
                if g.code != 0 && g.code != 1 { return nil }  // one of them isn't here
                cache.locked {
                    if cache.ancestry.count > maxAncestry { cache.ancestry = [:] }
                    cache.ancestry[key] = g.code == 0
                }
                return g.code == 0
            }
            var l = Queue.landing(dep, facts: f)
            if !l.landed {
                // Not by ancestry: what the PR of its stack (or loose item) says.
                let unit = Queue.unitIdOf(dep, items)
                if Queue.isStackId(unit) {
                    f.prUrl = stackOf(qdir, unit)?.prUrl ?? ""
                } else {
                    f.prUrl = items.first { $0.id == unit }?.prUrl ?? ""
                }
                if !f.prUrl.isEmpty {
                    let key = prKey(root, f.prUrl)
                    f.pr = cache.locked { cache.prs[key] } ?? QueueRemotePr()
                    if refresh {
                        integrationLookUp(root, IntegrationLookups(prUrls: [f.prUrl]), cache: cache)
                        f.pr = cache.locked { cache.prs[key] } ?? QueueRemotePr()
                    } else if let next, due(f.pr, nowMs()), !next.prUrls.contains(f.prUrl) {
                        next.prUrls.append(f.prUrl)
                    }
                    l = Queue.landing(dep, facts: f)
                }
            }
            known[dep.id] = l
            return l
        }
    }

    /// Has `cache` know which of `commits` are in `target`, asked together:
    /// after a start it knows none, and a long queue's one at a time take
    /// seconds. One that isn't here stays unknown.
    static func learnMerged(_ root: String, _ commits: [String], target: String, cache: IntegrationCache) {
        func key(_ commit: String) -> String { root + "\n" + commit + "\n" + target }
        func mergedKey(_ commit: String) -> String { root + "\nmerged\n" + commit }
        let unknown = cache.locked {
            Set(commits).filter { isCommit($0) && cache.ancestry[key($0)] == nil && cache.ancestry[mergedKey($0)] == nil }
        }
        guard unknown.count > 2 else { return }
        let history = History(root)
        history.know(unknown + [target])
        var learned: [String: Bool] = [:]
        for c in unknown { learned[c] = history.contains(c, target) }
        cache.locked {
            if cache.ancestry.count > maxAncestry { cache.ancestry = [:] }
            for (c, isIn) in learned {
                cache.ancestry[key(c)] = isIn
                if isIn { cache.ancestry[mergedKey(c)] = true }
            }
        }
    }

    /// The integration views of `only` (a unit id), else of every stack and
    /// every loose item done or with a PR, from what `cache` knows, each
    /// looked up first with `refresh`. `next`: what to look up in the
    /// background, for an answer that isn't fresh.
    static func integrationViews(_ root: String, items: [QueueItem], def: String, refs knownRefs: QueueRefs?,
                                 cache: IntegrationCache, only: String, refresh: Bool,
                                 next: IntegrationLookups?) -> [[String: JSONValue]] {
        let qdir = Queue.queueDir(root)
        var units: [QueueIntegrationUnit] = []
        var seen: Set<String> = []
        for it in Queue.panelOrder(items) {
            if !it.stack.isEmpty {
                if seen.contains(it.stack) || (!only.isEmpty && it.stack != only) { continue }
                seen.insert(it.stack)
                if let st = stackOf(qdir, it.stack), let u = Queue.stackUnit(st, items: items, defaultBranch: def) { units.append(u) }
                continue
            }
            if !it.fixOf.isEmpty || (!only.isEmpty && it.id != only) { continue }
            if it.state != .done && it.prUrl.isEmpty { continue }
            if let u = Queue.looseUnit(it, items: items, defaultBranch: def) { units.append(u) }
        }
        if units.isEmpty { return [] }

        if refresh {
            let now = IntegrationLookups(heads: true)
            for u in units where !u.prUrl.isEmpty && !now.prUrls.contains(u.prUrl) { now.prUrls.append(u.prUrl) }
            integrationLookUp(root, now, cache: cache)
        }

        let refs = knownRefs ?? loadRefs(root)
        var targetLocal = ""
        for ref in ["refs/remotes/origin/" + def, "refs/heads/" + def] {
            targetLocal = branchCommit(root, ref)
            if !targetLocal.isEmpty { break }
        }
        let heads = cache.locked { cache.heads[root] } ?? QueueRemoteHeads()
        // Ancestry between commits never changes: each answer kept. A commit
        // found in the default branch stays merged as that branch moves on.
        let originDef = heads.ok ? heads.heads[def] ?? "" : ""
        let contains: QueueContains = { a, b in
            let key = root + "\n" + a + "\n" + b
            let mergedKey = root + "\nmerged\n" + a
            let target = b == targetLocal || b == originDef
            let kept: Bool?? = cache.locked {
                if let v = cache.ancestry[key] { return .some(v) }
                if target && cache.ancestry[mergedKey] == true { return .some(true) }
                return .none
            }
            if let kept { return kept }
            let g = git(root, ["merge-base", "--is-ancestor", a, b])
            if g.code != 0 && g.code != 1 { return nil }
            cache.locked {
                if cache.ancestry.count > maxAncestry { cache.ancestry = [:] }
                cache.ancestry[key] = g.code == 0
                if target && g.code == 0 { cache.ancestry[mergedKey] = true }
            }
            return g.code == 0
        }

        let inUnits = Set(units.flatMap(\.order))
        learnMerged(root, items.filter { inUnits.contains($0.id) }.map(\.acceptedCommit), target: targetLocal, cache: cache)

        let now = nowMs()
        let results = candidateResults(root, cache: cache)
        var out: [[String: JSONValue]] = []
        var headsWanted = false
        for u in units {
            var f = QueueIntegrationFacts()
            f.defaultBranch = def
            f.targetLocal = targetLocal
            f.heads = heads
            f.now = now
            f.contains = contains
            if !u.prUrl.isEmpty {
                let key = prKey(root, u.prUrl)
                f.pr = cache.locked {
                    Queue.withBranchUpdate(Queue.withReruns(cache.prs[key] ?? QueueRemotePr(), cache.reruns[key] ?? [:]),
                                           cache.branchUpdates[key])
                }
                f.freshMs = Queue.prFreshMs
            }
            // Where Open PR would aim, from git's record of origin (no network).
            var branch = ""
            for id in u.order {
                for it in items where it.id == id && it.state == .done && !it.branch.isEmpty { branch = it.branch }
            }
            let owner = Queue.baseOwner(u.base, items: items, stack: { stackOf(qdir, $0) })
            var ignored = ""
            f.onto = Queue.prOnto(u.base, defaultBranch: def, owner: owner,
                                  facts: baseFacts(root, branch: branch, base: u.base, def: def, owner: owner, refs: refs,
                                                   error: &ignored))
            let prBase = f.pr.baseRefName.isEmpty ? f.onto.onto : f.pr.baseRefName
            if !u.prUrl.isEmpty {
                f.onlyBaseMerges = { onlyBaseMerges(root, from: $0, to: $1, base: prBase, cache: cache) }
            }
            let onPr = heads.heads[u.prBranch] ?? refs.commits["refs/remotes/origin/" + u.prBranch] ?? ""
            (f.fixTip, f.fixCommits) = fixCommits(root, u, items: items, refs: refs, contains: contains, prHead: onPr,
                                                  onlyBaseMerges: f.onlyBaseMerges)
            var view = Queue.integration(u, items: items, facts: f)
            addCandidate(root, refs: refs, heads: heads, now: now, results: results, cache: cache, view: &view)
            out.append(view)
            // Look up what's due for a view that isn't settled.
            if view["status"]?.stringValue == "merged" { continue }
            headsWanted = true
            if let next, !u.prUrl.isEmpty, due(f.pr, now), !next.prUrls.contains(u.prUrl) { next.prUrls.append(u.prUrl) }
        }
        if let next {
            next.heads = headsWanted && due(heads, now)
            cache.locked {
                if cache.inFlight.contains(root) { next.heads = false }
                next.prUrls.removeAll { cache.inFlight.contains(prKey(root, $0)) }
            }
        }
        return out
    }

    /// Each open item's overlap with the rest of the queue (Queue.overlaps),
    /// from what git says each started one changed: its branch since its
    /// base, and what's uncommitted in its worktree. `views`: the integration
    /// views, for where each accepted commit is (their items[].in).
    static func overlapViews(_ root: String, items: [QueueItem], def: String, refs: QueueRefs,
                             views: [[String: JSONValue]]) -> [String: [String: JSONValue]] {
        var whereIs: [String: String] = [:]
        for v in views {
            for i in v["items"]?.arrayValue ?? [] {
                guard let o = i.objectValue else { continue }
                whereIs[o["id"]?.stringValue ?? ""] = o["in"]?.stringValue ?? ""
            }
        }
        func commitOf(_ branch: String) -> String { refs.commits["refs/heads/" + branch] ?? "" }
        var f = QueueOverlapFacts()
        f.defaultBranch = def
        for it in items {
            let done = it.state == .done
            if !done && !Queue.started(it.state) { continue }
            if done {
                let at = whereIs[it.id] ?? ""
                let onPr = at == "on_pr" || at == "published"
                // Its branch deleted and on no open PR: you're done with it.
                // Only when git could list the branches at all.
                let gone = !refs.names.isEmpty && !refs.local(it.branch) && !onPr
                if at == "merged" || gone || (!it.branch.isEmpty && merged(root, it.branch, def)) {
                    f.settled.insert(it.id)
                    continue
                }
            }
            var c = QueueItemChanges()
            let head = done && !it.acceptedCommit.isEmpty ? it.acceptedCommit : commitOf(it.branch)
            // Its own changes, as its review shows them: since it left its base
            // branch, wherever that is now; the commit it started from once
            // that branch is gone.
            var base = commitOf(it.base.isEmpty ? def : it.base)
            if base.isEmpty { base = it.baseCommit }
            if head.isEmpty || base.isEmpty {
                c.error = it.branch.isEmpty ? "it has no branch yet" : "no commit of its branch or base"
            } else {
                let g = git(root, ["diff", "--name-only", "--no-renames", "-z", base + "..." + head])
                if g.ok {
                    c.files = g.out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
                    c.read = true
                } else {
                    c.error = "git couldn't compare its branch with its base"
                }
            }
            var isDir: ObjCBool = false
            if !done, !it.worktree.isEmpty, FileManager.default.fileExists(atPath: it.worktree, isDirectory: &isDir),
               isDir.boolValue {
                let st = git(it.worktree, ["status", "--porcelain=v1", "-z", "--untracked-files=all",
                                           "--ignore-submodules=dirty", "--no-renames"])
                if st.ok {
                    for (_, p) in Queue.porcelainEntries(st.out) where !c.files.contains(p) { c.files.append(p) }
                } else if c.read {
                    c.read = false
                    let e = st.err.trimmingCharacters(in: .whitespacesAndNewlines)
                    c.error = (e.isEmpty ? "git status failed" : e).components(separatedBy: "\n").first ?? ""
                }
            }
            f.changes[it.id] = c
        }
        return Queue.overlaps(items, facts: f)
    }

    // MARK: - Open PRs

    struct Watched {
        var unit = "", url = ""
        var ready = false  // with a card, so one that goes when it's merged
    }

    /// The units whose PR is still to be watched: not one whose card you
    /// closed, or whose branch is in the default branch here.
    static func watchedUnits(_ root: String, items: [QueueItem], def: inout String) -> [Watched] {
        let qdir = Queue.queueDir(root)
        var out: [Watched] = []
        var seen: Set<String> = []
        for it in items {
            var w = Watched()
            var rd = QueueStackReady()
            if !it.stack.isEmpty {
                if seen.contains(it.stack) { continue }
                seen.insert(it.stack)
                guard let st = stackOf(qdir, it.stack), !st.prUrl.isEmpty else { continue }
                w = Watched(unit: st.id, url: st.prUrl)
                if def.isEmpty { def = defaultBranch(root) }
                rd = Queue.stackReady(st, items: items, defaultBranch: def)
            } else {
                if !it.fixOf.isEmpty || it.prUrl.isEmpty || it.state == .dropped { continue }
                w = Watched(unit: it.id, url: it.prUrl)
                if def.isEmpty { def = defaultBranch(root) }
                rd = Queue.looseReady(it, items: items, defaultBranch: def)
            }
            if rd.ready && (rd.dismissed || merged(root, rd.branch, def)) { continue }
            w.ready = rd.ready
            out.append(w)
        }
        return out
    }

    /// One round of watching a repository's open PRs: those due are asked
    /// about, or every one whose answer is older than `olderThanMs` (from 0
    /// up), with origin's heads; a target branch that moved is fetched, a merged
    /// PR's too. A PR that merged has the others asked about again at once.
    static func prRound(_ root: String, olderThanMs: Int64, cache: IntegrationCache) -> QueuePrRound {
        var out = QueuePrRound()
        if !hasGh(cache) { return out }
        let items = Queue.loadItems(Queue.queueDir(root))
        let watched = watchedUnits(root, items: items, def: &out.def)
        if watched.isEmpty { return out }
        let started = nowMs()

        // Twice at most: a PR the first pass found merged may have moved the
        // target under the others, so they and origin are asked again.
        for _ in 0..<2 {
            let todo = IntegrationLookups()
            cache.locked {
                let now = nowMs(), mergedAt = cache.prMergedAt[root] ?? 0
                for w in watched {
                    let key = prKey(root, w.url)
                    let p = cache.prs[key] ?? QueueRemotePr()
                    if settled(p) || cache.inFlight.contains(key) || todo.prUrls.contains(w.url) { continue }
                    let asked = olderThanMs >= 0 && p.at < started && now - p.at >= olderThanMs
                    let isDue = now + Int64(Double(togetherMs) * cache.prPace) >= p.dueAt
                    // A closed one only when you come back or ask: it may be open again.
                    if !p.asked || asked || (p.isOpen && p.at < mergedAt) || ((p.isOpen || !p.ok) && isDue) {
                        todo.prUrls.append(w.url)
                    }
                }
                let h = cache.heads[root] ?? QueueRemoteHeads()
                todo.heads = (!todo.prUrls.isEmpty || (h.asked && h.at < mergedAt)) && !cache.inFlight.contains(root)
                if todo.heads { cache.inFlight.insert(root) }
                for url in todo.prUrls { cache.inFlight.insert(prKey(root, url)) }
            }
            if todo.empty { break }
            var i = 0
            repeat {
                let part = Array(todo.prUrls[min(i, todo.prUrls.count)..<min(i + maxPrLookups, todo.prUrls.count)])
                if integrationLookUp(root, IntegrationLookups(heads: i == 0 && todo.heads, prUrls: part), cache: cache) {
                    out.changed = true
                }
                i += maxPrLookups
            } while i < todo.prUrls.count
            cache.locked {
                if todo.heads { cache.inFlight.remove(root) }
                for url in todo.prUrls { cache.inFlight.remove(prKey(root, url)) }
            }
        }

        var targets: [String: String] = [:]  // each open or merged PR's base → its commit on origin
        var anyMerged = false
        cache.locked {
            let heads = cache.heads[root] ?? QueueRemoteHeads()
            let now = nowMs(), soonest = now + max(50, Int64(2000 * cache.prPace))
            for w in watched {
                let p = cache.prs[prKey(root, w.url)] ?? QueueRemotePr()
                let onto = heads.ok ? heads.heads[p.baseRefName] ?? "" : ""
                if p.ok && p.state == "MERGED" {
                    anyMerged = true
                    // What builds on it looks for the merge there (baseFacts).
                    if !onto.isEmpty { targets[p.baseRefName] = onto }
                }
                if p.asked && p.ok && !p.isOpen { continue }
                let next = max(soonest, p.dueAt)
                if out.nextMs == 0 || next < out.nextMs { out.nextMs = next }
                if p.isOpen && !onto.isEmpty { targets[p.baseRefName] = onto }
            }
        }
        for (branch, commit) in targets {
            var moved = false
            _ = fetchTarget(root, branch: branch, commit: commit, moved: &moved)
            if moved { out.changed = true }
        }
        if !anyMerged { return out }
        for w in watched where w.ready {
            if cache.locked({ cache.prs[prKey(root, w.url)]?.state }) != "MERGED" { continue }
            guard let v = integrationViews(root, items: items, def: out.def, refs: nil, cache: cache, only: w.unit,
                                           refresh: false, next: nil).first else { continue }
            if v["status"]?.stringValue == "merged" {
                out.merged[w.unit] = v["accepted"]?.objectValue?["commit"]?.stringValue ?? ""
            }
        }
        return out
    }
}

extension DaemonServer {
    /// The cache, with the environment gh runs in and where merge checks'
    /// results go as they are now.
    func queueBG() -> IntegrationCache {
        let env = checkEnvironment()
        let config = loadedConfigPath ?? ""
        let dir = config.isEmpty ? "" : ((config as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("queue-candidates")
        integration.locked {
            integration.env = env
            integration.candidatesDir = dir
        }
        return integration
    }

    /// Looks these up in the background, a few at a time, and says so when
    /// what's known changed.
    func queueIntegrationLookUp(_ root: String, _ what: IntegrationLookups) {
        if what.empty { return }
        let cache = queueBG()
        let todo = IntegrationLookups()
        var keys: [String] = []
        cache.locked {
            if what.heads && !cache.inFlight.contains(root) {
                todo.heads = true
                keys.append(root)
            }
            for url in what.prUrls.prefix(QI.maxPrLookups) where !cache.inFlight.contains(QI.prKey(root, url)) {
                todo.prUrls.append(url)
                keys.append(QI.prKey(root, url))
            }
            for k in keys { cache.inFlight.insert(k) }
        }
        if todo.empty { return }
        inBackground({ () -> Bool in
            let changed = QI.integrationLookUp(root, todo, cache: cache)
            cache.locked { for k in keys { cache.inFlight.remove(k) } }
            return changed
        }) { [weak self] changed in
            guard let self else { return }
            self.queuePrWatch(root)  // what it found may have others to ask about, or a merge to record
            if !changed { return }
            self.queueOverviewLook(root)
            self.queueChanged(root)
            self.queueTick(root)  // a merge it found may release an after_mode: merged item
        }
    }

    /// A round of watching `root`'s open PRs, unless one is under way (then
    /// once more after it). At once: for what the person asks.
    func queuePrWatch(_ root: String, olderThanMs: Int64 = -1) {
        guard queueEnabled else { return }
        let cache = queueBG()
        if cache.locked({ cache.prPace }) <= 0 { return }
        var watch = queuePrWatches[root] ?? QueuePrWatch()
        defer { queuePrWatches[root] = watch }
        if watch.working {
            watch.again = true
            watch.againOlderThan = QueuePrWatch.shorter(watch.againOlderThan, olderThanMs)
            return
        }
        watch.working = true
        inBackground({ QI.prRound(root, olderThanMs: olderThanMs, cache: cache) }) { [weak self] round in
            guard let self else { return }
            self.queuePrWatches[root, default: QueuePrWatch()].working = false
            self.queuePrWatches[root]?.nextMs = round.nextMs
            for (unit, commit) in round.merged { self.queuePrMerged(root, def: round.def, unit: unit, commit: commit) }
            self.queueOverviewSeen(root)
            if round.changed || !round.merged.isEmpty {
                self.queueOverviewLook(root)
                self.queueChanged(root)
                // A merge may release an after_mode: merged item. A repository
                // that's only on the list has no runner, and isn't given one.
                if self.queueRunners[root] != nil { self.queueTick(root) }
            }
            if let watch = self.queuePrWatches[root], watch.again {
                self.queuePrWatches[root]?.again = false
                self.queuePrWatches[root]?.againOlderThan = -1
                self.queuePrWatch(root, olderThanMs: watch.againOlderThan)
            }
            self.queuePrSchedule()
        }
    }

    /// The same in its turn: one repository starts at a time, the next a
    /// moment later. For what the clock, a window or a restart asks.
    func queuePrWatchSoon(_ root: String, olderThanMs: Int64 = -1) {
        guard queueEnabled else { return }
        var watch = queuePrWatches[root] ?? QueuePrWatch()
        if watch.working { return queuePrWatch(root, olderThanMs: olderThanMs) }  // once it's done
        watch.lineOlderThan = QueuePrWatch.shorter(watch.lineOlderThan, olderThanMs)
        if !watch.inLine { queuePrLine.append(root) }
        watch.inLine = true
        queuePrWatches[root] = watch
        queuePrWatchNext()
    }

    private func queuePrWatchNext() {
        guard !queuePrLineWaits, !queuePrLine.isEmpty else { return }
        queuePrLineWaits = true
        queueAfter(Int(Double(QI.spreadMs) * integration.locked { integration.prPace })) { [weak self] in
            self?.queuePrLineWaits = false
            self?.queuePrWatchNext()
        }
        let root = queuePrLine.removeFirst()
        let older = queuePrWatches[root]?.lineOlderThan ?? -1
        queuePrWatches[root]?.inLine = false
        queuePrWatches[root]?.lineOlderThan = -1
        queuePrWatch(root, olderThanMs: older)
    }

    /// A window came back: every repository's PRs not asked about lately,
    /// those with one open first. A queue in use may have one that's open again.
    func queuePrWatchAll() {
        let open = queuePrWatches.filter { $0.value.nextMs != 0 }.keys
        let rest = queueRunners.keys.filter { !open.contains($0) }
        for root in Array(open) + rest { queuePrWatchSoon(root, olderThanMs: QI.activatedOlderThanMs) }
    }

    /// The next round due, of any repository's.
    func queuePrSchedule() {
        var next: Int64 = 0
        for w in queuePrWatches.values where !w.working && !w.inLine && w.nextMs != 0 && (next == 0 || w.nextMs < next) {
            next = w.nextMs
        }
        prClockAt = next
        if next == 0 { return }
        queueAfter(Int(max(10, next - QI.nowMs()))) { [weak self] in
            guard let self, self.prClockAt == next else { return }
            self.prClockAt = 0
            let now = QI.nowMs()
            for (root, w) in self.queuePrWatches where !w.working && !w.inLine && w.nextMs != 0 && w.nextMs <= now {
                self.queuePrWatchSoon(root)
            }
            self.queuePrSchedule()
        }
    }

    /// A unit's PR merged with its accepted work: its card is done.
    func queuePrMerged(_ root: String, def: String, unit: String, commit: String) {
        let qdir = Queue.queueDir(root)
        let items = Queue.loadItems(qdir)
        var error = ""
        if Queue.isStackId(unit) {
            guard var st = QI.stackOf(qdir, unit) else { return }
            let rd = Queue.stackReady(st, items: items, defaultBranch: def)
            if !rd.ready || rd.dismissed || rd.commit != commit { return }  // something was added meanwhile
            st.dismissed = rd.branch
            if case .failure(let e) = Queue.saveStack(qdir, st) { error = e.message }
        } else {
            guard var it = QI.itemOf(qdir, unit) else { return }
            let rd = Queue.looseReady(it, items: items, defaultBranch: def)
            if !rd.ready || rd.dismissed || rd.commit != commit { return }
            it.prDismissed = rd.branch
            it.prDismissedCommit = rd.commit
            if case .failure(let e) = Queue.saveItem(qdir, it) { error = e.message }
        }
        if queueRunners[root] != nil { queueWatchFixes(root) }
        DaemonLog.write(error.isEmpty ? "queue \(root): \(unit)'s PR was merged: its card is done"
                                      : "queue \(root): \(unit)'s merged PR wasn't recorded: \(error)")
    }
}
