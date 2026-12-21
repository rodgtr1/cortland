import CortlandCore
import CortlandDaemonProtocol
import Foundation

// Publishing (docs/queue.md, "Stack ready" and what follows it), as the Linux
// cortlandd has it (tools/daemon/daemonqueue_rpc.cpp): a Stack ready or
// Ready for PR card's Dismiss, Open diff and Open PR / Update PR; Fix
// conflicts and Repair PR, which add a fix item; and the landed-work audit.
// Open PR pushes only the accepted commit, only forward, leased on what
// origin had, and creates the PR unless one is open. Cortland never merges.

/// Open PR / Update PR on a unit: under way, or a failure nobody was left
/// to hear (the card says it).
struct QueuePublishRun {
    var working = false
    var commit = ""
    var error = ""
}

/// One waiting for, or holding, its turn on a branch (refEnter).
struct RefWaiter {
    var token = 0
    var label = ""
    var alive: () -> Bool = { true }
    var go: (RefHold?, String) -> Void = { _, _ in }
}

/// A turn on a branch: given back when the last reference to it goes.
final class RefHold {
    let key: String
    private let release: () -> Void
    init(key: String, release: @escaping () -> Void) {
        self.key = key
        self.release = release
    }
    deinit { release() }
}

/// What the PR's push may assume about origin, from the caller's preview.
struct QueueExpect {
    var remote = false  // expect_remote given (from a preview)
    var remoteHead = ""  // what origin's head had then (empty: none)
}

extension QI {
    static func failWith(_ e: String) -> [String: JSONValue] { ["error": .string(e)] }

    /// What a PR publishes is the accepted commit (`commit`, of item `of`),
    /// never the branch as it is later: checked here as publishing starts.
    /// Empty when it holds, else why not and what to do.
    static func pinnedHolds(_ root: String, branch: String, commit: String, of: String, accepted: [String: String]) -> String {
        if commit.isEmpty {
            return "Nothing was pushed: Cortland has no record of which commit of \(branch) was accepted (\(of) was "
                + "accepted before accepted commits were kept, or its branch couldn't be read then). Retry \(of) to run it "
                + "again and accept that run."
        }
        if !git(root, ["cat-file", "-e", commit + "^{commit}"]).ok {
            return "Nothing was pushed: \(of)'s accepted commit \(shortSha(commit)) isn't in this repository any more. Retry \(of)."
        }
        let tip = git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)^{commit}"]).out
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if tip != commit {
            let added = !tip.isEmpty && git(root, ["merge-base", "--is-ancestor", commit, tip]).ok
            if added {
                let n = git(root, ["rev-list", "--count", commit + ".." + tip]).out.trimmingCharacters(in: .whitespacesAndNewlines)
                return "Nothing was pushed: \(branch) has \(n.isEmpty ? "new" : n) commit(s) that weren't accepted (\(of) was "
                    + "accepted at \(shortSha(commit)); the branch is at \(shortSha(tip)) now). Publishing would pass them off as "
                    + "accepted: move the branch back (git branch -f \(branch) \(shortSha(commit))), or put them in a fix item and "
                    + "accept that."
            }
            return "Nothing was pushed: \(branch) isn't the commit \(of) was accepted at any more (accepted \(shortSha(commit)); "
                + "the branch is at \(shortSha(tip)) now: rewritten since). Move the branch back (git branch -f \(branch) "
                + "\(shortSha(commit))), or retry \(of)."
        }
        for (id, c) in accepted.sorted(by: { $0.key < $1.key }) {
            if id == of || c == commit { continue }
            if !git(root, ["merge-base", "--is-ancestor", c, commit]).ok {
                return "Nothing was pushed: \(id)'s accepted commit \(shortSha(c)) isn't in \(branch), so the PR wouldn't hold "
                    + "what was accepted. Retry the phases after \(id) so they build on it."
            }
        }
        return ""
    }

    /// After a push: origin's `branch`, read back.
    static func confirmPublished(_ root: String, branch: String, commit: String, out: inout [String: JSONValue]) {
        let (now, why) = originHead(root, branch)
        if let now, now == commit {
            out["published"] = .string(commit)
            return
        }
        out["unconfirmed"] = .string(now == nil ? "couldn't read \(branch) back from origin: \(why)"
            : "origin's \(branch) is at \(shortSha(now ?? "")) after the push, not \(shortSha(commit))")
    }

    /// Why a unit held by an open fix, a draft included, is neither
    /// published, diffed nor dismissed.
    static func heldText(_ sid: String, _ rd: QueueStackReady) -> String {
        let stack = Queue.isStackId(sid)
        return "Nothing was done: \(stack ? "stack " + sid : sid) isn't ready\(stack ? "" : " for a PR"). Fix "
            + "\(rd.openFixes.joined(separator: ", ")) isn't accepted yet"
            + (rd.pendingDrafts.isEmpty ? "" : " (\(rd.pendingDrafts.joined(separator: ", ")): a draft, Mark ready or drop it)")
            + "; every fix is accepted or dropped first"
    }

    /// A unit as the queue's files have it, for Fix conflicts and Repair PR.
    struct FixableUnit {
        var error = "", title = ""
        var prUrl = "", prBranch = ""
        var rd = QueueStackReady()
        var open: QueueItem?
    }

    static func fixableUnit(_ root: String, _ sid: String, def: String, mark: KeyPath<QueueItem, String>) -> FixableUnit {
        var u = FixableUnit()
        let qdir = Queue.queueDir(root)
        let all = Queue.loadItems(qdir)
        if Queue.isStackId(sid) {
            switch Queue.loadStack(qdir, sid) {
            case .failure(let e):
                u.error = e.message
                return u
            case .success(let st):
                u.title = st.title
                u.prUrl = st.prUrl
                u.prBranch = st.prBranch
                u.rd = Queue.stackReady(st, items: all, defaultBranch: def)
            }
        } else {
            switch Queue.loadItem(qdir, sid) {
            case .failure(let e):
                u.error = e.message
                return u
            case .success(let it):
                u.title = it.title
                u.prUrl = it.prUrl
                u.prBranch = it.prBranch
                u.rd = Queue.looseReady(it, items: all, defaultBranch: def)
            }
        }
        u.open = all.first { u.rd.openFixes.contains($0.id) && !$0[keyPath: mark].isEmpty }
        if u.open != nil { return u }
        if u.rd.held { u.error = heldText(sid, u.rd) }
        else if !u.rd.ready { u.error = "Nothing was done: \(sid) has no accepted work ready for a PR" }
        return u
    }

    /// The checks of `pr` that ran and failed, the first few with the end of their log.
    static func failedChecks(_ root: String, _ pr: QueueRemotePr, cache: IntegrationCache) -> [JSONValue] {
        let maxFailed = 10, maxLogs = 3, logBytes = 256 * 1024
        var out: [JSONValue] = []
        var logs = 0
        let started = Date()
        for v in pr.checkList {
            var c = v.objectValue ?? [:]
            if c["state"]?.stringValue != "fail" || Queue.isStopped(v) || out.count >= maxFailed { continue }
            if let job = actionsJob(v, of: pr), logs < maxLogs, Date().timeIntervalSince(started) < 20 {
                logs += 1
                let host = job.host, repo = job.repo, id = job.id
                var log = gh(root, ["run", "view", "--job", id, "--log-failed", "-R", host + "/" + repo], cache: cache,
                             timeoutMs: 10_000, keepBytes: logBytes)
                // Refused while the run's other jobs go on: this one's own log.
                if !log.ok || log.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    log = gh(root, ["api", "--hostname", host, "repos/\(repo)/actions/jobs/\(id)/logs"], cache: cache,
                             timeoutMs: 10_000, keepBytes: logBytes)
                }
                let end = log.ok ? Queue.failedLogExcerpt(log.out) : ""
                if !end.isEmpty { c["log"] = .string(end) }
            }
            out.append(.object(c))
        }
        return out
    }

    /// Asked right before origin or GitHub is changed: why `commit` is no
    /// longer what `sid` publishes; empty when it still is.
    static func publishStopped(_ qdir: String, _ sid: String, def: String, commit: String) -> String {
        let items = Queue.loadItems(qdir)
        var rd = QueueStackReady()
        if Queue.isStackId(sid) {
            if let st = stackOf(qdir, sid) { rd = Queue.stackReady(st, items: items, defaultBranch: def) }
        } else if let it = itemOf(qdir, sid) {
            rd = Queue.looseReady(it, items: items, defaultBranch: def)
        }
        if rd.held { return heldText(sid, rd) }
        if !rd.ready { return "Nothing was done: \(sid) isn't ready for a PR any more" }
        if rd.commit != commit {
            return "Nothing was done: the commit \(sid) publishes changed meanwhile (\(shortSha(commit)) then, "
                + "\(shortSha(rd.commit)) now). Try again."
        }
        return ""
    }

    /// The refusal when `commit` conflicts with origin's `onto` (code
    /// "conflict"), or it can't be told; empty when they merge.
    static func conflictRefusal(_ root: String, commit: String, onto: String, cache: IntegrationCache) -> [String: JSONValue] {
        let t = targetConflicts(root, head: commit, branch: onto, cache: cache)
        if !t.error.isEmpty { return failWith("Nothing was pushed: \(t.error)") }
        if t.files.isEmpty { return [:] }
        var out = failWith("Nothing was pushed: it conflicts with \(onto) in "
            + "\(t.files.count == 1 ? "1 file" : "\(t.files.count) files"). Fix conflicts adds a fix item that resolves it.")
        out["code"] = .string("conflict")
        out["conflict_files"] = .array(t.files.map { .string($0) })
        out["target_branch"] = .string(onto)
        out["target_commit"] = .string(t.target)
        return out
    }

    /// Update PR: the PR Open PR opened before (`url`, on its head branch
    /// `head`) gets the accepted `commit`, only forward, leased on what origin
    /// had. Anything else answers why and leaves origin as it was.
    static func updatePr(_ root: String, branch: String, commit: String, onto: String, url: String, head: String,
                         published: String, expect: QueueExpect, preview: Bool, cache: IntegrationCache,
                         stopped: () -> String, conflicts: () -> [String: JSONValue],
                         out start: [String: JSONValue]) -> [String: JSONValue] {
        var out = start
        let number = Queue.prNumber(url)
        if head.isEmpty || number <= 0 {
            return failWith("Can't update the PR: its record (\(url)) doesn't say which PR and branch it is")
        }
        // The PR, as origin's repository has it for that head branch.
        let view = gh(root, ["pr", "view", head, "--json", "url,number,state,headRefName,baseRefName,isCrossRepository"],
                      cache: cache)
        if !view.ok {
            return failWith("Can't update PR #\(number): gh couldn't look it up: "
                + Queue.ghFailure(view.err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? view.out : view.err))
        }
        guard let pr = (try? JSONDecoder().decode(JSONValue.self, from: Data(view.out.utf8)))?.objectValue, !pr.isEmpty else {
            return failWith("Can't update PR #\(number): gh's answer wasn't a pull request")
        }
        let prUrl = pr["url"]?.stringValue ?? ""
        if Queue.normUrl(prUrl) != Queue.normUrl(url) || (pr["number"]?.intValue ?? 0) != number {
            return failWith("Can't update PR #\(number): \(head) on origin belongs to "
                + "\(prUrl.isEmpty ? "another pull request" : prUrl), not to it")
        }
        if pr["state"]?.stringValue != "OPEN" {
            return failWith("Can't update PR #\(number): it's \((pr["state"]?.stringValue ?? "").lowercased()), not open")
        }
        if pr["headRefName"]?.stringValue != head || pr["isCrossRepository"]?.boolValue == true {
            return failWith("Can't update PR #\(number): its head is no longer \(head) on origin")
        }
        let b = pr["baseRefName"]?.stringValue ?? ""
        if b != onto { return failWith("Can't update PR #\(number): it goes onto \(b) now, not \(onto)") }
        // Origin's head branch as origin has it now.
        let (asked, why) = originHead(root, head)
        guard let remote = asked else {
            return failWith(why.hasPrefix("origin has more") ? "Can't update PR #\(number): \(why)"
                : "Couldn't ask origin for \(head): \(why)")
        }
        if remote.isEmpty { return failWith("Can't update PR #\(number): origin has no \(head)") }
        if expect.remote && remote != expect.remoteHead {
            return failWith("Can't update PR #\(number): origin's \(head) moved since the preview (it had "
                + "\(shortSha(expect.remoteHead)), it has \(shortSha(remote)) now). Nothing was pushed: preview again and check "
                + "what's there.")
        }
        out["url"] = .string(url)
        out["existing"] = .bool(true)
        out["pr_branch"] = .string(head)
        out["head"] = .string(commit)
        out["commit"] = .string(commit)
        out["remote_head"] = .string(remote)
        if remote == commit {
            out["pushed"] = .bool(false)  // it has it already
            if preview { out["preview"] = .bool(true) } else { out["published"] = .string(commit) }
            out["plan"] = .string("none")
            return out
        }
        // Only forward: what origin has must be in the accepted commit.
        if !git(root, ["merge-base", "--is-ancestor", remote, commit]).ok {
            return failWith("Can't update PR #\(number): \(head) on origin has commits \(branch) doesn't (it was pushed to since)")
        }
        // Pushed to by someone else since Cortland published it.
        let foreign = !published.isEmpty && remote != published
        if foreign { out["published_commit"] = .string(published) }
        if foreign && preview {
            out["foreign_push"] = .bool(true)
            out["foreign_note"] = .string("origin's \(head) is at \(shortSha(remote)), not \(shortSha(published)) where "
                + "Cortland published it: someone else pushed to it (it's in the accepted commit)")
        }
        if foreign && !preview && !expect.remote {
            return failWith("Can't update PR #\(number): origin's \(head) is at \(shortSha(remote)), not \(shortSha(published)) "
                + "where Cortland published it: someone else pushed to it. Nothing was pushed: preview the update to see "
                + "what's there, then push with what the preview showed.")
        }
        let no = conflicts()
        if !no.isEmpty { return no }
        out["plan"] = .string("update")
        if preview {
            out["preview"] = .bool(true)
            out["pushed"] = .bool(false)
            return out
        }
        let stop = stopped()
        if !stop.isEmpty { return failWith(stop) }
        // Leased on what origin had as checked.
        let push = git(root, ["push", "--force-with-lease=refs/heads/\(head):\(remote)", "origin", "\(commit):refs/heads/\(head)"])
        if !push.ok { return failWith("Couldn't push \(branch) to \(head): \(lastLine(push.err, "git push failed"))") }
        out["pushed"] = .bool(true)
        confirmPublished(root, branch: head, commit: commit, out: &out)
        return out
    }

    /// Open PR's background part: push the accepted commit and create (or
    /// find) its PR; or, for a recorded PR, Update PR.
    struct PublishPlan {
        var root = "", qdir = "", sid = "", branch = "", base = "", def = ""
        var owner = QueueBaseOwner()
        var title = "", body = ""
        var recUrl = "", recBranch = "", recPublished = ""
        var commit = "", commitOf = ""
        var accepted: [String: String] = [:]
        var preview = false
        var expect = QueueExpect()
        var expectBase = ""
        /// `commitOf` had a fix started on its branch.
        var fixStarted = false
        /// Update PR accepts that fix: `commit` is its tip, on top of this accepted commit.
        var fixFrom = ""
        var worktree = ""
    }

    static func publish(_ p: PublishPlan, cache: IntegrationCache) -> [String: JSONValue] {
        let root = p.root, branch = p.branch
        if !branchExists(root, branch) { return failWith("The branch \(branch) is gone") }
        if !hasGh(cache) { return failWith("Open PR needs the GitHub CLI (gh)") }
        func fixRefused() -> String { fixRefusal(root, branch: branch, from: p.fixFrom, tip: p.commit, worktree: p.worktree) }
        var pinned = p.fixFrom.isEmpty
            ? pinnedHolds(root, branch: branch, commit: p.commit, of: p.commitOf, accepted: p.accepted) : fixRefused()
        if !pinned.isEmpty, p.fixStarted, p.fixFrom.isEmpty, !p.commit.isEmpty,
           git(root, ["merge-base", "--is-ancestor", p.commit, "refs/heads/" + branch]).ok {
            pinned = "Nothing was pushed: \(branch) has new commits from your fix since the card was shown. Look at the card "
                + "again: \(p.recUrl.isEmpty ? "Open PR" : "Update PR") there accepts them."
        }
        if !pinned.isEmpty { return failWith(pinned) }
        // Where it goes, asking origin itself.
        var asked = ""
        func aim() -> QueuePrOnto {
            Queue.prOnto(p.base, defaultBranch: p.def, owner: p.owner,
                         facts: baseFacts(root, branch: branch, base: p.base, def: p.def, owner: p.owner, refs: nil, error: &asked))
        }
        var onto = aim()
        if onto.onto.isEmpty && asked.isEmpty, let sha = originHead(root, p.def).sha, !sha.isEmpty {
            // Its base may have merged on origin since git last looked there.
            var moved = false
            _ = fetchTarget(root, branch: p.def, commit: sha, moved: &moved)
            onto = aim()
        }
        if onto.onto.isEmpty { return failWith(asked.isEmpty ? onto.waits : asked) }
        if !p.expectBase.isEmpty && onto.onto != p.expectBase {
            return failWith("Nothing was pushed: the PR would go onto \(onto.onto) now, not \(p.expectBase) as shown. Refresh "
                + "and check where it goes.")
        }
        let stopped = { () -> String in
            let stop = publishStopped(p.qdir, p.sid, def: p.def, commit: p.fixFrom.isEmpty ? p.commit : p.fixFrom)
            return stop.isEmpty && !p.fixFrom.isEmpty ? fixRefused() : stop
        }
        let conflicts = { () -> [String: JSONValue] in
            var no = conflictRefusal(root, commit: p.commit, onto: onto.onto, cache: cache)
            if !p.fixFrom.isEmpty, no["code"]?.stringValue == "conflict", let target = no["target_commit"]?.stringValue {
                no["error"] = .string("Nothing was pushed or accepted: with your fix it still conflicts with \(onto.onto). Have "
                    + "\(target) merged into \(branch), then try again.")
            }
            return no
        }
        var out: [String: JSONValue] = ["branch": .string(branch), "base": .string(onto.onto)]
        if !onto.note.isEmpty { out["note"] = .string(onto.note) }
        if !p.recUrl.isEmpty {
            return updatePr(root, branch: branch, commit: p.commit, onto: onto.onto, url: p.recUrl, head: p.recBranch,
                            published: p.recPublished, expect: p.expect, preview: p.preview, cache: cache, stopped: stopped,
                            conflicts: conflicts, out: out)
        }
        out["pr_branch"] = .string(branch)
        out["commit"] = .string(p.commit)
        // Origin's branch of that name, as origin has it now.
        let (head, why) = originHead(root, branch)
        guard let remote = head else { return failWith("Couldn't push \(branch): \(why)") }
        out["remote_head"] = .string(remote)
        if p.expect.remote && remote != p.expect.remoteHead {
            return failWith("Nothing was pushed: origin's \(branch) moved since the preview (it had "
                + "\(shortSha(p.expect.remoteHead)), it has \(shortSha(remote)) now). Preview again and check what's there.")
        }
        // Only forward.
        if !remote.isEmpty && remote != p.commit && !git(root, ["merge-base", "--is-ancestor", remote, p.commit]).ok {
            return failWith("Couldn't push \(branch): origin's \(branch) has commits it doesn't (pushed to from elsewhere). "
                + "Nothing was pushed.")
        }
        let no = conflicts()
        if !no.isEmpty { return no }
        out["plan"] = .string(remote == p.commit ? "create_pr" : "push_and_create_pr")
        if p.preview {
            out["preview"] = .bool(true)
            out["pushed"] = .bool(false)
            return out
        }
        let stop = stopped()
        if !stop.isEmpty { return failWith(stop) }
        // The accepted commit, not the branch as it may be by now, leased on
        // what origin had as checked. Both ends named.
        if remote != p.commit {
            let push = git(root, ["push", "--force-with-lease=refs/heads/\(branch):\(remote)", "origin",
                                  "\(p.commit):refs/heads/\(branch)"])
            if !push.ok { return failWith("Couldn't push \(branch): \(lastLine(push.err, "git push failed"))") }
            // As push -u would, only when it doesn't already.
            func tracking(_ key: String) -> String {
                git(root, ["config", "--get", "branch.\(branch).\(key)"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if tracking("remote") != "origin" || tracking("merge") != "refs/heads/" + branch {
                _ = git(root, ["branch", "--set-upstream-to=origin/" + branch, branch])
            }
        }
        out["pushed"] = .bool(remote != p.commit)
        confirmPublished(root, branch: branch, commit: p.commit, out: &out)
        // A PR already open for the branch: that one.
        func openPr() -> String? {
            let view = gh(root, ["pr", "view", branch, "--json", "url,state"], cache: cache)
            let o = (try? JSONDecoder().decode(JSONValue.self, from: Data(view.out.utf8)))?.objectValue ?? [:]
            return view.ok && o["state"]?.stringValue == "OPEN" ? o["url"]?.stringValue ?? "" : nil
        }
        if let url = openPr() {
            out["url"] = .string(url)
            out["existing"] = .bool(true)
            return out
        }
        // A fix added while it was being pushed: no PR for it yet.
        let later = stopped()
        if !later.isEmpty { return failWith(remote == p.commit ? later : "\(branch) was pushed, but no PR was opened. \(later)") }
        let create = gh(root, ["pr", "create", "--base", onto.onto, "--head", branch, "--title", p.title, "--body", p.body],
                        cache: cache)
        var url = ""
        for line in create.out.components(separatedBy: "\n")
        where line.trimmingCharacters(in: .whitespaces).hasPrefix("https://") {
            url = line.trimmingCharacters(in: .whitespaces)
        }
        // gh stopped for taking too long: GitHub may have made it all the same.
        if !create.ok && create.code < 0, let made = openPr() {
            out["url"] = .string(made)
            out["existing"] = .bool(true)
            return out
        }
        if !create.ok || url.isEmpty {
            let why = Queue.ghFailure(create.err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? create.out : create.err)
            return failWith("gh couldn't create the pull request: \(why.isEmpty ? "no URL" : why)")
        }
        out["url"] = .string(url)
        out["existing"] = .bool(false)
        return out
    }

    // MARK: - Landed work (queue_audit)

    /// Which commits are in which, for the many pairs an audit asks about.
    final class History {
        let root: String
        var asked: Set<String> = []
        var here: [String: String] = [:]  // commit → its first parent
        var without: [String: Set<String>] = [:]  // b → the known commits it doesn't have
        var absent: [String: Bool] = [:]
        init(_ root: String) { self.root = root }

        func plain(_ args: [String]) -> BGRun { git(root, ["--no-replace-objects"] + args) }

        func know(_ commits: [String]) {
            var ask: [String] = []
            for c in commits where isCommit(c) && !asked.contains(c) {
                asked.insert(c)
                ask.append(c)
            }
            if ask.isEmpty { return }
            let g = plain(["rev-list", "--no-walk", "--parents", "--ignore-missing"] + ask)
            for line in g.out.split(separator: "\n") {
                let f = line.split(separator: " ").map(String.init)
                if let first = f.first { here[first] = f.count > 1 ? f[1] : "" }
            }
            without = [:]
        }

        func contains(_ a: String, _ b: String) -> Bool? {
            if here[a] == nil || here[b] == nil { return nil }
            if a == b { return true }
            if without[b] == nil {
                let g = plain(["rev-list"] + Array(here.keys) + ["^" + b])
                if !g.ok { return nil }
                var w: Set<String> = []
                for c in g.out.split(separator: "\n") where here[String(c)] != nil { w.insert(String(c)) }
                without[b] = w
            }
            if !(without[b]?.contains(a) ?? false) { return true }
            // A walk can miss one when commit dates are out of order.
            let pair = a + b
            if absent[pair] == nil {
                let g = plain(["merge-base", "--is-ancestor", a, b])
                if g.code != 0 && g.code != 1 { return nil }
                absent[pair] = g.code == 1
            }
            return !(absent[pair] ?? true)
        }
    }

    static func isCommit(_ s: String) -> Bool {
        s.range(of: "^[0-9a-f]{40}([0-9a-f]{24})?$", options: .regularExpression) != nil
    }

    static func askOrigin(_ root: String) -> (heads: QueueRemoteHeads, defaultBranch: String) {
        let g = git(root, ["ls-remote", "--symref", "origin", "HEAD", "refs/heads/*"], timeoutMs: 20_000)
        let at = nowMs()
        if !g.ok {
            var h = QueueRemoteHeads()
            h.asked = true
            h.at = at
            h.error = g.err.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").first ?? ""
            if h.error.isEmpty { h.error = "git ls-remote failed" }
            return (h, "")
        }
        var def = ""
        for line in g.out.components(separatedBy: "\n") where line.hasPrefix("ref: refs/heads/") && line.hasSuffix("\tHEAD") {
            def = String(line.dropFirst("ref: refs/heads/".count).dropLast("\tHEAD".count))
        }
        return (Queue.remoteHeadsFrom(g.out, at: at), def)
    }

    struct AuditFiles {
        var items: [QueueItem] = []
        var stacks: [QueueStack] = []
        var errors: [String] = []
        var key: [String] {
            var k = errors
            for it in items {
                k.append([it.id, it.state.rawValue, it.acceptedCommit, it.stack, it.fixOf, it.prUrl].joined(separator: " "))
            }
            for st in stacks { k.append(st.id + " " + st.prUrl + " " + st.items.joined(separator: " ")) }
            return k
        }
    }

    static func readFiles(_ qdir: String) -> AuditFiles {
        var f = AuditFiles()
        f.items = Queue.loadItems(qdir, errors: &f.errors)
        let dir = (Queue.stackPath(qdir, "sxxxx") as NSString).deletingLastPathComponent
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".md") }.sorted()
        for name in names {
            let id = String(name.dropLast(3))
            guard Queue.isStackId(id) else { continue }
            switch Queue.loadStack(qdir, id) {
            case .success(let st): f.stacks.append(st)
            case .failure(let e): f.errors.append("stacks/\(name): \(e.message)")
            }
        }
        return f
    }

    /// queue_audit's whole reply for `id` (a stack or item; empty: the whole
    /// queue). Asks origin before and after, and GitHub about the recorded
    /// PRs; never fetches, pushes or writes anything but `cache`.
    static func landedAudit(_ root: String, id: String, cache: IntegrationCache) -> [String: JSONValue] {
        let qdir = Queue.queueDir(root)
        let files = readFiles(qdir)
        var unit = ""
        if !id.isEmpty {
            unit = Queue.auditUnit(id, items: files.items, stacks: files.stacks)
            if unit.isEmpty {
                for e in files.errors where e.contains(id + ".md") { return ipcFail("Can't read \(e)") }
                return ipcFail("No stack or item \(id) in \(root)")
            }
        }
        var f = QueueAuditFacts()
        f.localDefault = defaultBranch(root)
        f.stacks = files.stacks
        f.errors = files.errors
        let origin = askOrigin(root)
        f.heads = origin.heads
        f.defaultBranch = origin.defaultBranch
        let target = f.heads.heads[f.defaultBranch] ?? ""

        let history = History(root)
        var commits = [target]
        commits += files.items.map(\.acceptedCommit)
        commits += files.stacks.map(\.publishedCommit)
        commits += files.items.map(\.publishedCommit)
        history.know(commits)
        f.targetHere = history.here[target] != nil
        f.shallow = history.plain(["rev-parse", "--is-shallow-repository"]).out.trimmingCharacters(in: .whitespacesAndNewlines) != "false"
        f.contains = { a, b in history.contains(a, b) }
        f.copied = { commit, base in
            var args = ["cherry", target, commit]
            if isCommit(base) && history.plain(["cat-file", "-e", base]).ok { args.append(base) }
            let g = history.plain(args)
            let lines = g.out.split(separator: "\n")
            return g.ok && !lines.isEmpty && lines.allSatisfy { $0.hasPrefix("-") }
        }

        let clock = Date()
        func ask(_ urls: [String]) {
            let due: [String] = cache.locked { urls.filter { !settled(cache.prs[prKey(root, $0)] ?? QueueRemotePr()) } }
            // Six at a time, and none after 25 seconds: the rest stay unknown.
            final class AtomicIndex: @unchecked Sendable {
                private let lock = NSLock()
                private var value = 0
                func take() -> Int {
                    lock.lock()
                    defer { lock.unlock() }
                    let i = value
                    value += 1
                    return i
                }
            }
            let index = AtomicIndex()
            DispatchQueue.concurrentPerform(iterations: min(6, max(due.count, 1))) { _ in
                while true {
                    let i = index.take()
                    if i >= due.count || Date().timeIntervalSince(clock) >= 25 { return }
                    integrationLookUp(root, IntegrationLookups(prUrls: [due[i]]), cache: cache)
                }
            }
            var more: [String] = []
            cache.locked {
                for url in urls {
                    let p = cache.prs[prKey(root, url)] ?? QueueRemotePr()
                    f.prs[url] = p
                    more += [p.headRefOid, p.mergeCommit]
                }
            }
            history.know(more)
            var parents: [String] = []
            for p in f.prs.values {
                if let before = history.here[p.mergeCommit], !before.isEmpty {
                    f.before[p.mergeCommit] = before
                    parents.append(before)
                }
            }
            history.know(parents)
        }
        func look() -> [String: JSONValue] {
            f.now = nowMs()
            return Queue.audit(unit, items: files.items, facts: f)
        }
        if f.heads.ok && f.targetHere {
            let own = Queue.auditPrUrls(unit, items: files.items, stacks: files.stacks)
            ask(own)
            if !unit.isEmpty {
                // Not all of it landed by its own PR: another unit's may have carried it.
                f.targetAfter = target
                let counts = look()["counts"]?.objectValue ?? [:]
                if counts["landed"] != counts["accepted"] {
                    ask(Queue.auditPrUrls("", items: files.items, stacks: files.stacks).filter { !own.contains($0) })
                }
            }
            let after = askOrigin(root)
            f.targetAfter = after.heads.ok && after.defaultBranch == f.defaultBranch ? after.heads.heads[after.defaultBranch] ?? "" : ""
        }
        f.queueMoved = readFiles(qdir).key != files.key
        var result = look()
        result["root"] = .string(root)
        return ipcOk(result)
    }
}

extension DaemonServer {
    // MARK: - One operation per branch

    /// Waits for `branch`'s turn in `root` (one Open PR or Update PR at a
    /// time on a branch), then `go` with the hold, given back when it's let go.
    func refEnter(_ root: String, branch: String, label: String, alive: @escaping () -> Bool,
                  go: @escaping (RefHold?, String) -> Void) {
        let key = root + "\n" + branch
        nextRefToken += 1
        refLines[key, default: []].append(RefWaiter(token: nextRefToken, label: label, alive: alive, go: go))
        if refLines[key]?.count == 1 { refGrant(key) }
    }

    private func refGrant(_ key: String) {
        while let first = refLines[key]?.first {
            guard first.alive() else {
                refLines[key]?.removeFirst()
                continue
            }
            let inbox = background
            let token = first.token
            let hold = RefHold(key: key) { [weak self] in
                inbox.deliver { self?.refLeave(key, token: token) }
            }
            first.go(hold, "")
            return
        }
        refLines.removeValue(forKey: key)
    }

    private func refLeave(_ key: String, token: Int) {
        guard refLines[key]?.first?.token == token else { return }
        refLines[key]?.removeFirst()
        refGrant(key)
    }

    /// Who has a branch, and who waits for it, in `root`.
    func refStatus(_ root: String) -> [JSONValue] {
        var out: [JSONValue] = []
        for (key, line) in refLines where key.hasPrefix(root + "\n") && !line.isEmpty {
            out.append(.object(["branch": .string(String(key.dropFirst(root.count + 1))), "holder": .string(line[0].label),
                                "waiting": .array(line.dropFirst().map { .string($0.label) })]))
        }
        return out
    }

    /// The integration view with what Open PR is doing for it, or why it failed.
    func withPublish(_ root: String, _ integration: [String: JSONValue]) -> [String: JSONValue] {
        guard let p = queueRunners[root]?.publishes[integration["unit"]?.stringValue ?? ""] else { return integration }
        var v = integration
        if p.working {
            v["publishing"] = .bool(true)
        } else if [integration["accepted"]?.objectValue?["commit"], integration["fix"]?.objectValue?["tip"]].contains(.string(p.commit)) {
            // Something else was accepted since: that failure says nothing of it.
            v["publish_error"] = .string(p.error)
        }
        return v
    }

    // MARK: - The card's actions

    /// queue_stack_dismiss, queue_stack_diff and queue_stack_pr, for a stack
    /// (s…) or a loose item (q…) as a stack of one.
    func queueStackAction(client: ControlClient, action: String, req: [String: JSONValue], root: String) {
        let sid = (req["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let preview = req["preview"]?.boolValue == true
        var expect = QueueExpect()
        expect.remote = req["expect_remote"] != nil
        expect.remoteHead = (req["expect_remote"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let expectCommit = (req["expect_commit"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let expectBase = (req["expect_base"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        inBackground({ QI.defaultBranch(root) }) { [weak self] def in
            self?.queueStackAct(client: client, action: action, root: root, sid: sid, def: def, held: nil, preview: preview,
                                expect: expect, expectCommit: expectCommit, expectBase: expectBase)
        }
    }

    private func queueStackAct(client: ControlClient, action: String, root: String, sid: String, def: String, held: RefHold?,
                               preview: Bool, expect: QueueExpect, expectCommit: String, expectBase: String) {
        let qdir = Queue.queueDir(root)
        let reply: ([String: JSONValue]) -> Void = { [weak self] o in if !client.closed { self?.replyControl(client, o) } }
        let fail: (String) -> Void = { reply(ipcFail($0)) }
        let all = Queue.loadItems(qdir)
        var st: QueueStack
        var loose: QueueItem?
        var rd: QueueStackReady
        if Queue.isStackId(sid) {
            switch Queue.loadStack(qdir, sid) {
            case .failure(let e): return fail(e.message.isEmpty ? "No queue stack \(sid)" : e.message)
            case .success(let s): st = s
            }
            rd = Queue.stackReady(st, items: all, defaultBranch: def)
            if rd.held { return fail(QI.heldText(sid, rd)) }
            if !rd.ready { return fail("Stack \(sid) isn't ready: not every phase is accepted") }
        } else if Queue.isItemId(sid) {
            switch Queue.loadItem(qdir, sid) {
            case .failure(let e): return fail(e.message.isEmpty ? "No queue item \(sid)" : e.message)
            case .success(let it): loose = it
            }
            guard let it = loose else { return }
            // A fix of a loose item: that item's card, the one PR its whole chain goes on.
            if !it.fixOf.isEmpty {
                let of = Queue.looseRootOf(it, all)
                if of.isEmpty || of == sid {
                    return fail("\(sid) isn't ready for a PR: it's a fix of no loose item (its stack's card has its PR)")
                }
                return fail("\(sid) is a fix of \(of): its PR is \(of)'s (use \(of))")
            }
            rd = Queue.looseReady(it, items: all, defaultBranch: def)
            if rd.held { return fail(QI.heldText(sid, rd)) }
            if !rd.ready { return fail("\(sid) isn't ready for a PR: it isn't an accepted loose item") }
            st = QueueStack(id: it.id)
            st.title = it.title
        } else {
            return fail("\(action) needs a stack id (s…) or an item id (q…)")
        }
        if action == "queue_stack_dismiss" {
            if var it = loose {
                // For this branch at this commit: a fix accepted later brings the card back.
                it.prDismissed = rd.branch
                it.prDismissedCommit = rd.commit
                if case .failure(let e) = Queue.saveItem(qdir, it) { return fail(e.message) }
            } else {
                st.dismissed = rd.branch
                if case .failure(let e) = Queue.saveStack(qdir, st) { return fail(e.message) }
            }
            queueChanged(root)
            var res: [String: JSONValue] = ["id": .string(sid), "dismissed": .string(rd.branch)]
            if loose != nil && !rd.commit.isEmpty { res["dismissed_commit"] = .string(rd.commit) }
            return reply(ipcOk(res))
        }
        let branch = rd.branch, base = rd.base
        if action == "queue_stack_diff" {
            // Its worktree if it's still there, else one made for it.
            return inBackground({ QI.branchExists(root, branch) }) { [weak self] exists in
                guard let self else { return }
                if !exists { return fail("The branch \(branch) is gone") }
                self.ensureWorktreeAsync(forBranch: branch, directory: root) { result in
                    switch result {
                    case .failure(let e): fail("\(e)")
                    case .success(let wt):
                        reply(ipcOk(["worktree": .string(wt), "base": .string(base), "branch": .string(branch)]))
                    }
                }
            }
        }
        let recUrl = loose?.prUrl ?? st.prUrl
        let recBranch = loose?.prBranch ?? st.prBranch
        // Reject duplicate clicks before joining the branch line.
        if queueRunner(root).publishes[sid]?.working == true {
            var busy = ipcFail("\(sid)'s pull request is already being opened or updated: nothing was sent again. Its card "
                + "says when it's done.")
            busy["code"] = .string("publishing")
            return reply(busy)
        }
        let ref = recUrl.isEmpty ? branch : recBranch
        if !preview && (held == nil || held?.key != root + "\n" + ref) {
            return refEnter(root, branch: ref, label: sid, alive: { !client.closed }) { [weak self] got, error in
                guard let got else { return fail(error) }
                self?.queueStackAct(client: client, action: action, root: root, sid: sid, def: def, held: got,
                                    preview: preview, expect: expect, expectCommit: expectCommit, expectBase: expectBase)
            }
        }
        // What it publishes: the accepted commit, pinned now.
        let accepted = rd.commit
        let of = all.first { $0.id == rd.commitOf } ?? QueueItem()
        // The card showed a fix's commits: this accepts them, if they're still
        // what the branch has (QI.fixRefusal), once they're pushed.
        let accepting = !of.fixStarted.isEmpty && !accepted.isEmpty && !expectCommit.isEmpty && expectCommit != accepted
        let commit = accepting ? expectCommit : accepted
        if !expectCommit.isEmpty && expectCommit != commit {
            return fail("Nothing was pushed: the commit to publish changed since the preview (\(expectCommit.prefix(7)) then, "
                + "\(commit.isEmpty ? "none" : String(commit.prefix(7))) now). Preview again.")
        }
        var plan = QI.PublishPlan()
        plan.root = root
        plan.qdir = qdir
        plan.sid = sid
        plan.branch = branch
        plan.base = base
        plan.def = def
        plan.owner = Queue.baseOwner(base, items: all, stack: { QI.stackOf(qdir, $0) })
        plan.title = Queue.stackPrTitle(st)
        plan.body = Queue.stackPrBody(st, ready: rd, items: all.map {
            var it = $0
            if accepting && it.id == of.id { Queue.acceptFix(&it, tip: commit) }
            return it
        })
        plan.recUrl = recUrl
        plan.recBranch = recBranch
        plan.recPublished = loose?.publishedCommit ?? st.publishedCommit
        plan.commit = commit
        plan.commitOf = rd.commitOf
        plan.accepted = rd.accepted
        plan.preview = preview
        plan.expect = expect
        plan.expectBase = expectBase
        plan.fixStarted = !of.fixStarted.isEmpty
        plan.fixFrom = accepting ? accepted : ""
        plan.worktree = of.worktree
        if !preview {
            queueRunner(root).publishes[sid] = QueuePublishRun(working: true, commit: commit)
            queueChanged(root)
        }
        let cache = queueBG()
        let isLoose = loose != nil
        inBackground({ () -> [String: JSONValue] in
            var res = QI.publish(plan, cache: cache)
            if accepting && res["error"] == nil {
                res["fix_commits"] = .number(Double(QI.countCommits(root, from: accepted, to: commit)))
            }
            return res
        }) { [weak self] res in
            guard let self else { return }
            var res = res
            _ = held  // the branch is held until this is done
            let conflict = res["code"]?.stringValue == "conflict"
            if conflict && preview { self.queueChanged(root) }
            if !preview {
                // A failure nobody is waiting for any more is kept for the card.
                let run = self.queueRunner(root)
                run.publishes.removeValue(forKey: sid)
                let e = res["error"]?.stringValue ?? ""
                if !e.isEmpty && !conflict && client.closed { run.publishes[sid] = QueuePublishRun(commit: commit, error: e) }
                if !e.isEmpty { self.queueChanged(root) }
            }
            // Pushed: now the fix is accepted.
            if accepting && !preview && res["error"] == nil {
                let e = self.queueAcceptFix(root, of.id, commits: res["fix_commits"]?.intValue ?? 0, from: accepted, to: commit)
                if e.isEmpty { res["accepted_commit"] = .string(commit) }
                else { res["error"] = .string("The fix was pushed, but it isn't recorded as accepted: \(e)") }
            }
            // The PR it opened is kept on the stack (or loose item), with its
            // head branch on origin and the branch whose commit that head has.
            let url = res["url"]?.stringValue ?? ""
            let head = res["pr_branch"]?.stringValue ?? ""
            let published = res["published"]?.stringValue ?? ""
            if (res["error"] == nil || accepting) && res["preview"]?.boolValue != true && !url.isEmpty && !head.isEmpty {
                let pushed = head == branch ? "" : branch
                let stamp = Queue.now()
                if isLoose, var it = QI.itemOf(qdir, sid) {
                    if it.prUrl != url {
                        it.publishedCommit = ""
                        it.publishedAt = ""
                    }
                    it.prUrl = url
                    it.prBranch = head
                    it.prPushed = pushed
                    if !published.isEmpty {
                        it.publishedCommit = published
                        it.publishedAt = stamp
                    }
                    _ = Queue.saveItem(qdir, it)
                } else if !isLoose, var s = QI.stackOf(qdir, sid) {
                    if s.prUrl != url {
                        s.publishedCommit = ""
                        s.publishedAt = ""
                    }
                    s.prUrl = url
                    s.prBranch = head
                    s.prPushed = pushed
                    if !published.isEmpty {
                        s.publishedCommit = published
                        s.publishedAt = stamp
                    }
                    _ = Queue.saveStack(qdir, s)
                }
                self.queueChanged(root)
            }
            // Whatever happened, what origin and GitHub have now is looked up again.
            if !preview {
                let again = IntegrationLookups(heads: true)
                for u in [url, recUrl] where !u.isEmpty && !again.prUrls.contains(u) { again.prUrls.append(u) }
                self.queueIntegrationLookUp(root, again)
            }
            if let e = res["error"]?.stringValue {
                var no = ipcFail(e)
                for k in ["code", "conflict_files", "target_branch", "target_commit"] { if let v = res[k] { no[k] = v } }
                return reply(no)
            }
            reply(ipcOk(res))
        }
    }

    /// A fix's commits, `from` (accepted) to `to`, accepted by you. "" or why not.
    private func queueAcceptFix(_ root: String, _ id: String, commits: Int, from: String, to: String) -> String {
        let qdir = Queue.queueDir(root)
        guard var it = QI.itemOf(qdir, id), it.state == .done, it.acceptedCommit == from else {
            return "\(id) changed while it was being pushed"
        }
        Queue.acceptFix(&it, tip: to)
        if case .failure(let e) = Queue.saveItem(qdir, it) { return e.message }
        let text = Queue.recordFixAccepted(qdir, id, commits: commits, from: from, to: to)
        logToTask(it.task, from: "you", to: "", kind: "accepted", text: text)
        queueWatchFixes(root)
        queueChanged(root)
        queueTick(root)  // what comes after it starts from the new commit
        return ""
    }

    // MARK: - Fix conflicts and Repair PR

    /// Fix conflicts: a fix item that merges the target in and settles the
    /// files in conflict, when the accepted work conflicts with it now.
    func queueFixConflicts(client: ControlClient, root: String, sid: String) {
        let reply: ([String: JSONValue]) -> Void = { [weak self] o in if !client.closed { self?.replyControl(client, o) } }
        guard Queue.isStackId(sid) || Queue.isItemId(sid) else {
            return reply(ipcFail("queue_fix_conflicts needs a stack id (s…) or an item id (q…)"))
        }
        struct Found {
            var unit = QI.FixableUnit()
            var def = "", onto = ""
            var conflicts = QueueTargetConflicts()
        }
        let cache = queueBG()
        inBackground({ () -> Found in
            var f = Found()
            f.def = QI.defaultBranch(root)
            f.unit = QI.fixableUnit(root, sid, def: f.def, mark: \.mergeTarget)
            if !f.unit.error.isEmpty || f.unit.open != nil { return f }
            let rd = f.unit.rd
            f.unit.error = QI.pinnedHolds(root, branch: rd.branch, commit: rd.commit, of: rd.commitOf, accepted: rd.accepted)
            if !f.unit.error.isEmpty { return f }
            // With where Open PR or Update PR would put it.
            let found = QI.findConflicts(root, rd, def: f.def, cache: cache)
            (f.onto, f.conflicts, f.unit.error) = (found.onto, found.conflicts, found.error)
            if !f.conflicts.error.isEmpty { f.unit.error = "Nothing was added: \(f.conflicts.error)" }
            return f
        }) { [weak self] f in
            guard let self else { return }
            if !f.unit.error.isEmpty { return reply(ipcFail(f.unit.error)) }
            // Against the queue as it is now, and added in the same step.
            let now = QI.fixableUnit(root, sid, def: f.def, mark: \.mergeTarget)
            if let open = now.open {
                return reply(ipcOk(["unit": .string(sid), "id": .string(open.id), "state": .string(open.state.rawValue),
                                    "created": .bool(false), "existing": .bool(true)]))
            }
            if !now.error.isEmpty { return reply(ipcFail(now.error)) }
            if f.unit.open != nil || now.rd.commit != f.unit.rd.commit {
                return reply(ipcFail("Nothing was added: \(sid) changed meanwhile. Try again."))
            }
            if self.queueRunner(root).publishes[sid]?.working == true {
                var busy = ipcFail("Nothing was added: \(sid)'s pull request is being opened or updated now")
                busy["code"] = .string("publishing")
                return reply(busy)
            }
            let target = f.conflicts.target
            var out: [String: JSONValue] = ["unit": .string(sid), "conflict": .bool(!f.conflicts.files.isEmpty),
                                            "created": .bool(false), "target_branch": .string(f.onto),
                                            "target_commit": .string(target)]
            if f.conflicts.files.isEmpty {
                self.queueChanged(root)  // the card says so too
                return reply(ipcOk(out))
            }
            var add: [String: JSONValue] = [
                "text": .string(Queue.conflictFixSpec(title: now.title, targetBranch: f.onto, target: target,
                                                      head: now.rd.commit, files: f.conflicts.files)),
                "title": .string("Resolve conflicts with \(f.onto)"), "fix_of": .string(now.rd.commitOf),
                "ready": .bool(true)]
            // Without checks, ready needs a sentence to report against.
            if !self.queueRepoHasChecks(root) {
                add["done_when"] = .string("\(f.onto) at \(QI.shortSha(target)) is merged in with every conflict resolved, "
                    + "and the work is committed.")
            }
            let added = self.queueAddMarked(root, add) { $0.mergeTarget = target }
            guard added["ok"]?.boolValue == true, let item = added["result"]?.objectValue else { return reply(added) }
            for k in ["id", "state"] { out[k] = item[k] }
            out["created"] = .bool(true)
            out["fix_of"] = .string(now.rd.commitOf)
            out["conflict_files"] = .array(f.conflicts.files.map { .string($0) })
            reply(ipcOk(out))
        }
    }

    /// Repair PR: a fix item for what made the PR's checks fail on GitHub.
    func queueRepairPr(client: ControlClient, root: String, sid: String) {
        let reply: ([String: JSONValue]) -> Void = { [weak self] o in if !client.closed { self?.replyControl(client, o) } }
        guard Queue.isStackId(sid) || Queue.isItemId(sid) else {
            return reply(ipcFail("queue_repair_pr needs a stack id (s…) or an item id (q…)"))
        }
        struct Found {
            var unit = QI.FixableUnit()
            var def = "", checks = "", target = ""
            var failed: [JSONValue] = []
        }
        let cache = queueBG()
        inBackground({ () -> Found in
            var f = Found()
            f.def = QI.defaultBranch(root)
            f.unit = QI.fixableUnit(root, sid, def: f.def, mark: \.prRepair)
            if !f.unit.error.isEmpty || f.unit.open != nil { return f }
            let rd = f.unit.rd
            func no(_ why: String) -> Found {
                f.unit.error = "Nothing was added: " + why
                return f
            }
            if f.unit.prUrl.isEmpty { return no("\(sid) has no pull request") }
            f.unit.error = QI.pinnedHolds(root, branch: rd.branch, commit: rd.commit, of: rd.commitOf, accepted: rd.accepted)
            if !f.unit.error.isEmpty { return f }
            let found = QI.findFailedChecks(root, f.unit, def: f.def, cache: cache)
            if !found.error.isEmpty { return no(found.error) }
            (f.checks, f.target, f.failed) = (found.checks, found.target, found.failed)
            return f
        }) { [weak self] f in
            guard let self else { return }
            if !f.unit.error.isEmpty {
                if !f.unit.prUrl.isEmpty { self.queueChanged(root) }  // the card says what was found
                return reply(ipcFail(f.unit.error))
            }
            let now = QI.fixableUnit(root, sid, def: f.def, mark: \.prRepair)
            if let open = now.open {
                return reply(ipcOk(["unit": .string(sid), "id": .string(open.id), "state": .string(open.state.rawValue),
                                    "created": .bool(false), "existing": .bool(true)]))
            }
            if !now.error.isEmpty { return reply(ipcFail(now.error)) }
            if f.unit.open != nil || now.rd.commit != f.unit.rd.commit || now.prUrl != f.unit.prUrl {
                return reply(ipcFail("Nothing was added: \(sid) changed meanwhile. Try again."))
            }
            if self.queueRunner(root).publishes[sid]?.working == true {
                var busy = ipcFail("Nothing was added: \(sid)'s pull request is being opened or updated now")
                busy["code"] = .string("publishing")
                return reply(busy)
            }
            var out: [String: JSONValue] = ["unit": .string(sid), "failing": .bool(!f.failed.isEmpty), "ci": .string(f.checks),
                                            "created": .bool(false)]
            if f.failed.isEmpty {
                self.queueChanged(root)  // the card says so too
                return reply(ipcOk(out))
            }
            let commit = now.rd.commit
            let first = f.failed.first?.objectValue?["name"]?.stringValue ?? ""
            var add: [String: JSONValue] = [
                "text": .string(Queue.repairPrSpec(title: now.title, prUrl: now.prUrl, branch: now.prBranch, commit: commit,
                                                   target: f.target, failed: f.failed)),
                "title": .string("Repair CI: \(first)"), "fix_of": .string(now.rd.commitOf), "ready": .bool(true)]
            if !self.queueRepoHasChecks(root) {
                add["done_when"] = .string("What made \(first) fail on GitHub is fixed, or shown not to be from this work, and "
                    + "the work is committed.")
            }
            let added = self.queueAddMarked(root, add) { $0.prRepair = commit }
            guard added["ok"]?.boolValue == true, let item = added["result"]?.objectValue else { return reply(added) }
            for k in ["id", "state"] { out[k] = item[k] }
            out["created"] = .bool(true)
            out["fix_of"] = .string(now.rd.commitOf)
            out["commit"] = .string(commit)
            out["failed_checks"] = .array(f.failed.map { $0.objectValue?["name"] ?? .string("") })
            reply(ipcOk(out))
        }
    }

    /// A fix item Cortland adds for you (ready), with `mark` set on it.
    private func queueAddMarked(_ root: String, _ req: [String: JSONValue], mark: (inout QueueItem) -> Void) -> [String: JSONValue] {
        let added = queueAdd(root: root, req: req, agent: false, adder: "")
        guard added["ok"]?.boolValue == true, let id = added["result"]?.objectValue?["id"]?.stringValue else { return added }
        let qdir = Queue.queueDir(root)
        if var it = QI.itemOf(qdir, id) {
            mark(&it)
            if case .failure(let e) = Queue.saveItem(qdir, it) { return ipcFail(e.message) }
        }
        queueChanged(root)
        queueTick(root)
        return added
    }
}
