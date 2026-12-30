import CortlandDaemonProtocol
import Foundation

// Publishing (docs/queue.md in the Linux repository, "Stack ready",
// "Integration", "Where Open PR aims"), ported from the Linux app's
// src/queue.cpp: where a ready card's PR goes (baseOwner, prOnto), the PR's
// title and body, gh's failures in one line, what origin and GitHub said
// (RemoteHeads, RemotePr), the integration view of a stack or loose item,
// and whether an after_mode: merged dependency has landed (landing), a squash
// merge included. Pure: nothing here runs git or gh.

/// The queue item whose branch a ready card's base is: a card built on
/// another item's work goes onto that work's branch, which only reaches
/// origin once its own PR is opened.
public struct QueueBaseOwner: Equatable, Sendable {
    public var id = ""        // that item (empty: the base is no queue item's branch)
    public var title = ""     // its stack's title, else its own
    public var prBranch = ""  // the branch its stack's (or its own) Open PR pushed
    public var reviewedCommit = ""  // what was accepted before a fix's commits went on top
    public init() {}
}

/// What git (and origin) say about that base.
public struct QueueBaseFacts: Equatable, Sendable {
    public var onOrigin = false
    public var prBranchOnOrigin = false
    public var inDefault = false
    public var merged = false   // inDefault, or every commit of it has its copy there
    public var onBranch = true  // the card's branch still holds the base's commits
    public init() {}
}

/// Where the PR goes; `onto` empty while it waits.
public struct QueuePrOnto: Equatable, Sendable {
    public var onto = ""
    public var waits = ""
    public var note = ""
    public var rebase = false
    public init() {}
}

/// What a lookup off the event loop found, and when (ms since the epoch).
public struct QueueRemoteHeads: Equatable, Sendable {
    public var asked = false
    public var ok = false
    public var error = ""
    public var at: Int64 = 0
    /// When it last answered, kept while it doesn't.
    public var okAt: Int64 = 0
    public var heads: [String: String] = [:]
    public init() {}
}

/// The recorded PR as GitHub has it (gh pr view <url>).
public struct QueueRemotePr: Equatable, Sendable {
    public var asked = false
    public var ok = false
    public var error = ""
    public var at: Int64 = 0
    /// When GitHub last answered, kept while it doesn't.
    public var okAt: Int64 = 0
    public var url = ""
    public var number = 0
    public var state = ""        // OPEN | CLOSED | MERGED
    public var headRefName = ""
    public var headRefOid = ""
    public var baseRefName = ""
    public var mergeCommit = ""
    public var crossRepository = false
    /// none | pending | pass | fail (empty: GitHub didn't say).
    public var checks = ""
    /// [{name, state (pending | pass | skipped | fail), summary, url?,
    /// stopped?, runner?, rerun_error?}], failed first, those GitHub stopped
    /// (QueueRerun.swift) after the rest.
    public var checkList: [JSONValue] = []
    public var mergeable = ""
    public var mergeState = ""
    /// What came of Update branch at this head (QueueRerun.swift): asked for
    /// and not there yet, or why GitHub refused.
    public var updating = false
    public var updateError = ""
    /// For watching it: since when it has had that head, lookups failed in a
    /// row, and when the next one is due.
    public var headSince: Int64 = 0
    public var failures = 0
    public var dueAt: Int64 = 0
    public var isOpen: Bool { ok && state == "OPEN" }
    public init() {}
}

/// A stack, or a loose item and its fix items: what a PR would hold.
public struct QueueIntegrationUnit: Equatable, Sendable {
    public var id = ""
    public var loose = false
    public var title = ""
    public var phases: [String] = []
    public var fixes: [String] = []
    public var order: [String] = []
    public var base = ""
    public var prUrl = ""
    public var prBranch = ""
    public var publishedCommit = ""
    public var publishedAt = ""
    public init() {}
}

/// Whether commit `a` is in commit `b`; nil when this repository lacks one.
public typealias QueueContains = (_ a: String, _ b: String) -> Bool?

public struct QueueIntegrationFacts {
    public var defaultBranch = ""
    public var onto = QueuePrOnto()
    public var targetLocal = ""
    public var heads = QueueRemoteHeads()
    public var pr = QueueRemotePr()
    public var now: Int64 = 0
    public var freshMs: Int64 = Queue.integrationFreshMs
    public var contains: QueueContains?
    /// The branch's tip and its commits on top of the accepted one, when you
    /// started a fix there (0: none).
    public var fixTip = ""
    public var fixCommits = 0
    /// Whether commit `head` is `from` with nothing on top but merges of the PR's base.
    public var onlyBaseMerges: ((_ from: String, _ head: String) -> Bool)?
    public init() {}
}

public struct QueueLandingFacts {
    public var defaultBranch = ""
    public var target = ""
    public var originTarget = ""
    public var prUrl = ""
    public var pr = QueueRemotePr()
    public var contains: QueueContains?
    public init() {}
}

extension Queue {
    /// Evidence older than this is stale: shown, never trusted for a status.
    public static let integrationFreshMs: Int64 = 2 * 60 * 1000
    /// Except for a unit with a PR: cortlandd asks about that itself.
    public static let prFreshMs: Int64 = 390 * 1000

    // MARK: - Open PR's base

    public static func baseOwner(_ base: String, items: [QueueItem], stack: (String) -> QueueStack?) -> QueueBaseOwner {
        var o = QueueBaseOwner()
        guard !base.isEmpty else { return o }
        var owner: QueueItem?
        for it in items where it.branch == base && (owner == nil || owner!.state == .dropped) { owner = it }
        guard let owner else { return o }
        o.id = owner.id
        o.title = owner.title
        o.reviewedCommit = owner.reviewedCommit
        if !owner.stack.isEmpty {
            if let st = stack(owner.stack) {
                if !trimmed(st.title).isEmpty { o.title = trimmed(st.title) }
                o.prBranch = st.prBranch
            }
            return o
        }
        var root = owner
        let rootId = looseRootOf(owner, items)
        let parent = rootId.isEmpty ? owner.fixOf : rootId
        if !parent.isEmpty && parent != owner.id {
            for it in items where it.id == parent && it.stack.isEmpty { root = it }
        }
        o.title = root.title
        o.prBranch = root.prBranch
        return o
    }

    public static func prOnto(_ base: String, defaultBranch: String, owner: QueueBaseOwner, facts f: QueueBaseFacts) -> QueuePrOnto {
        var r = QueuePrOnto()
        if base.isEmpty || base == defaultBranch {
            r.onto = defaultBranch
            return r
        }
        let who = owner.title.isEmpty ? base : owner.title
        if f.merged {
            r.onto = defaultBranch
            r.rebase = !f.inDefault && f.onBranch
            r.note = "\(who) has merged into \(defaultBranch): the PR goes onto \(defaultBranch)"
            if r.rebase {
                r.note += ". Rebase this branch onto \(defaultBranch) first: \(who)'s commits would show up in it again"
            }
            return r
        }
        if f.onOrigin {
            r.onto = base
            return r
        }
        if !owner.prBranch.isEmpty && f.prBranchOnOrigin {
            r.onto = owner.prBranch
            return r
        }
        r.waits = owner.id.isEmpty ? "Waits for \(base) to be on origin: this builds on it"
            : "Waits for \(who) to have a PR: this builds on it"
        return r
    }

    /// gh's failure, shortened to its first meaningful line.
    public static func ghFailure(_ output: String) -> String {
        var line = ""
        for raw in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = trimmed(String(raw))
            let lower = l.lowercased()
            if l.isEmpty || lower.hasPrefix("creating pull request for") || lower.hasPrefix("warning:") { continue }
            line = l
            break
        }
        for prefix in ["pull request create failed:", "graphql:"] where line.lowercased().hasPrefix(prefix) {
            line = trimmed(String(line.dropFirst(prefix.count)))
        }
        line = line.replacingOccurrences(of: "\\s*\\(\\w+\\)$", with: "", options: .regularExpression)
        let errors = line.components(separatedBy: ", ")
        if errors.count > 1 {
            for e in errors where e.range(of: "sha can't be blank$", options: [.regularExpression, .caseInsensitive]) == nil {
                return trimmed(e)
            }
        }
        return line
    }

    /// GitHub's page for opening a PR of `branch` onto `base`.
    public static func compareUrl(_ repoUrl: String, base: String, branch: String) -> String {
        var url = trimmed(repoUrl)
        guard url.hasPrefix("https://"), !base.isEmpty, !branch.isEmpty else { return "" }
        while url.hasSuffix("/") { url.removeLast() }
        if url.hasSuffix(".git") { url.removeLast(4) }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        return "\(url)/compare/\(enc(base))...\(enc(branch))?expand=1"
    }

    public static func stackPrTitle(_ stack: QueueStack) -> String {
        let t = trimmed(stack.title)
        return t.isEmpty ? stack.id : t
    }

    /// The PR's body: each phase with its review verdict, who accepted it and
    /// its sign-off, then the fix items with their state.
    public static func stackPrBody(_ stack: QueueStack, ready r: QueueStackReady, items: [QueueItem]) -> String {
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [String] = []
        let intro = trimmed(stack.body)
        if !intro.isEmpty { out += [intro, ""] }
        out += ["## Phases", ""]
        var n = 0
        for id in r.phases {
            guard let it = byId[id] else { continue }
            n += 1
            var parts = ["\(n). \(withoutPhase(it.title))"]
            let v = verdictLabel(it.verdict)
            if !v.isEmpty { parts.append(it.reviewModel.isEmpty ? "review: \(v)" : "review (\(it.reviewModel)): \(v)") }
            if it.acceptedBy == "agent" { parts.append("accepted by agent") } else if it.acceptedBy == "lead" { parts.append("accepted by its lead") } else if it.acceptedBy == "you" { parts.append("accepted by you") }
            if !it.reviewedCommit.isEmpty { parts.append("commits since \(sha7(it.reviewedCommit)) are from a fix, not reviewed") }
            out.append(parts.joined(separator: " · "))
            let signoff = trimmed(it.verdictText)
            if !signoff.isEmpty {
                for line in signoff.split(separator: "\n", omittingEmptySubsequences: false) {
                    out.append(trimmed(String(line)).isEmpty ? "   >" : "   > " + line)
                }
            }
        }
        var fixes: [String] = []
        for id in r.fixes {
            guard let it = byId[id] else { continue }
            fixes.append("- \(it.title) · \(it.state.rawValue)\(r.openFixes.contains(id) ? ", not on this branch" : "")")
        }
        if !fixes.isEmpty { out += ["", "## Fixes", ""] + fixes }
        return out.joined(separator: "\n") + "\n"
    }

    // MARK: - Units

    public static func stackUnit(_ stack: QueueStack, items: [QueueItem], defaultBranch: String) -> QueueIntegrationUnit? {
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var chain: [QueueItem] = []
        for id in stack.items {
            if let it = byId[id], it.stack == stack.id, !chain.contains(where: { $0.id == id }) { chain.append(it) }
        }
        for it in panelOrder(items) where it.stack == stack.id && !chain.contains(where: { $0.id == it.id }) { chain.append(it) }
        var u = QueueIntegrationUnit()
        u.id = stack.id
        u.title = stack.title
        for it in chain where it.state != .dropped {
            if let of = byId[it.fixOf], of.stack == stack.id { u.fixes.append(it.id) } else { u.phases.append(it.id) }
            u.order.append(it.id)
        }
        if u.order.isEmpty { return nil }
        if let first = u.phases.first.flatMap({ byId[$0] }) {
            u.base = first.base.isEmpty ? defaultBranch : first.base
        } else {
            u.base = defaultBranch
        }
        u.prUrl = stack.prUrl
        u.prBranch = stack.prBranch
        u.publishedCommit = stack.publishedCommit
        u.publishedAt = stack.publishedAt
        return u
    }

    public static func looseUnit(_ item: QueueItem, items: [QueueItem], defaultBranch: String) -> QueueIntegrationUnit? {
        guard item.stack.isEmpty, item.fixOf.isEmpty else { return nil }
        var u = QueueIntegrationUnit()
        u.id = item.id
        u.loose = true
        u.title = item.title
        u.phases = [item.id]
        u.order = [item.id]
        for it in looseFixes(item, items) {
            u.fixes.append(it.id)
            u.order.append(it.id)
        }
        u.base = item.base.isEmpty ? defaultBranch : item.base
        u.prUrl = item.prUrl
        u.prBranch = item.prBranch
        u.publishedCommit = item.publishedCommit
        u.publishedAt = item.publishedAt
        return u
    }

    // MARK: - What GitHub and origin say

    public static func remotePrFromJSON(_ data: Data, at: Int64) -> QueueRemotePr {
        var p = QueueRemotePr()
        p.asked = true
        p.at = at
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: data), let o = v.objectValue,
              let number = o["number"]?.intValue, number > 0 else {
            p.error = "gh's answer wasn't a pull request"
            return p
        }
        func str(_ k: String) -> String { o[k]?.stringValue ?? "" }
        p.ok = true
        p.url = str("url")
        p.number = number
        p.state = str("state").uppercased()
        p.headRefName = str("headRefName")
        p.headRefOid = str("headRefOid")
        p.baseRefName = str("baseRefName")
        p.mergeCommit = o["mergeCommit"]?.objectValue?["oid"]?.stringValue ?? ""
        p.crossRepository = o["isCrossRepository"]?.boolValue ?? false
        p.mergeable = str("mergeable").uppercased()
        p.mergeState = str("mergeStateStatus").uppercased()
        if let rollup = o["statusCheckRollup"]?.arrayValue {
            let (list, state) = prChecksFrom(rollup)
            p.checkList = list
            p.checks = state
        }
        return p
    }

    /// gh's statusCheckRollup as a check list (a check that ran again only as
    /// it last did, failed ones first), and what they come to.
    public static func prChecksFrom(_ rollup: [JSONValue]) -> (checks: [JSONValue], state: String) {
        struct Check { var name = "", state = "", summary = "", url = "", started = "", stopped = false }
        var checks: [Check] = []
        var at: [String: Int] = [:]
        for v in rollup {
            let o = v.objectValue ?? [:]
            func str(_ k: String) -> String { trimmed(o[k]?.stringValue ?? "") }
            var c = Check()
            let status = !str("context").isEmpty
            c.name = String(simplified(status ? str("context") : str("name")).prefix(120))
            if c.name.isEmpty { c.name = "a check" }
            c.url = status ? str("targetUrl") : str("detailsUrl")
            if !c.url.hasPrefix("https://") { c.url = "" }
            c.started = str("startedAt")
            let end = (status ? str("state") : str("conclusion")).uppercased()
            let ended = status ? (end != "PENDING" && end != "EXPECTED" && !end.isEmpty) : str("status").uppercased() == "COMPLETED"
            if !ended || end == "STALE" {
                c.state = "pending"
                c.summary = str("status").uppercased() == "IN_PROGRESS" ? "running" : "waiting"
                // Re-run and still queued, it has no start yet: newer than any that has.
                if !ended && (c.started.isEmpty || c.started.hasPrefix("0001-")) { c.started = "9999" }
            } else if end == "SUCCESS" || end == "NEUTRAL" {
                c.state = "pass"
                c.summary = "passed"
            } else if end == "SKIPPED" {
                c.state = "skipped"
                c.summary = "skipped"
            } else {
                c.state = "fail"
                c.stopped = !status && (end == "CANCELLED" || end == "STARTUP_FAILURE")
                switch end {
                case "TIMED_OUT": c.summary = "timed out"
                case "CANCELLED": c.summary = "cancelled"
                case "ACTION_REQUIRED": c.summary = "needs an action on GitHub"
                case "STARTUP_FAILURE": c.summary = "couldn't start"
                default: c.summary = "failed"
                }
            }
            let key = str("workflowName") + "\n" + c.name
            if let i = at[key] {
                if c.started >= checks[i].started { checks[i] = c }
                continue
            }
            at[key] = checks.count
            checks.append(c)
        }
        var out: [JSONValue] = []
        var seen: Set<String> = []
        for want in ["fail", "pending", "pass", "skipped"] {
            let these = checks.filter { $0.state == want }
            for c in these.filter({ !$0.stopped }) + these.filter({ $0.stopped }) {
                seen.insert(c.state)
                var o: [String: JSONValue] = ["name": .string(c.name), "state": .string(c.state), "summary": .string(c.summary)]
                if !c.url.isEmpty { o["url"] = .string(c.url) }
                if c.stopped { o["stopped"] = .string("cancelled") }
                out.append(.object(o))
            }
        }
        let state = out.isEmpty ? "none" : seen.contains("fail") ? "fail" : seen.contains("pending") ? "pending" : "pass"
        return (out, state)
    }

    /// How long after an answer an open PR is asked about again: under a
    /// minute while a check is pending (or `young`), about 5 minutes
    /// otherwise, and after failures longer each time, up to half an hour.
    public static func prRefreshMs(_ p: QueueRemotePr, young: Bool, jitter: Double) -> Int64 {
        if !p.ok {
            let wait = min(Int64(30 * 60 * 1000), Int64(60 * 1000) << Int64(max(0, min(p.failures - 1, 5))))
            return Int64(Double(wait) * (0.75 + 0.25 * jitter))
        }
        let pending = p.checkList.contains { $0.objectValue?["state"]?.stringValue == "pending" }
        if p.isOpen && (pending || young) { return 45 * 1000 + Int64(15 * 1000 * jitter) }
        return 285 * 1000 + Int64(30 * 1000 * jitter)
    }

    /// git ls-remote --heads's output.
    public static func remoteHeadsFrom(_ lsRemote: String, at: Int64) -> QueueRemoteHeads {
        var h = QueueRemoteHeads()
        h.asked = true
        h.ok = true
        h.at = at
        for line in lsRemote.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1).map { trimmed(String($0)) }
            guard parts.count == 2, !parts[0].isEmpty, parts[1].hasPrefix("refs/heads/") else { continue }
            h.heads[String(parts[1].dropFirst(11))] = parts[0]
        }
        return h
    }

    // MARK: - The integration view

    /// fresh | stale | missing (never asked) | offline (couldn't ask).
    static func lookState(asked: Bool, ok: Bool, at: Int64, now: Int64, freshMs: Int64) -> String {
        if !asked { return "missing" }
        if !ok { return "offline" }
        if now - at > freshMs { return "stale" }
        return "fresh"
    }

    static func lookBadness(_ s: String) -> Int {
        switch s {
        case "offline": return 3
        case "missing": return 2
        case "stale": return 1
        default: return 0
        }
    }

    public static func sha7(_ s: String) -> String { s.isEmpty ? "nothing" : String(s.prefix(7)) }

    static func isoAt(_ ms: Int64) -> String {
        utcFormatter("yyyy-MM-dd'T'HH:mm:ss'Z'").string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    public static func normUrl(_ s: String) -> String {
        var u = trimmed(s)
        while u.hasSuffix("/") { u.removeLast() }
        return u
    }

    /// "1 new commit from your fix".
    public static func fixCommitsText(_ n: Int) -> String { n == 1 ? "1 new commit from your fix" : "\(n) new commits from your fix" }

    /// The view: {unit, kind, title, status, reason, next_action, accepted,
    /// published, pr, base, target, remote_head, evidence, outstanding,
    /// items, fix?: {tip, commits, text}}. Nothing here changes git or publishes.
    public static func integration(_ u: QueueIntegrationUnit, items: [QueueItem], facts f: QueueIntegrationFacts) -> [String: JSONValue] {
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let fixSet = Set(u.fixes)
        var out: [String: JSONValue] = ["unit": .string(u.id), "kind": .string(u.loose ? "loose" : "stack"), "title": .string(u.title)]
        func contains(_ a: String, _ b: String) -> Bool? {
            if a.isEmpty || b.isEmpty { return false }
            if a == b { return true }
            guard let c = f.contains else { return nil }
            return c(a, b)
        }
        var newest: QueueItem?
        for id in u.order { if let it = byId[id], it.state == .done, !it.branch.isEmpty { newest = it } }
        if let newest {
            var a: [String: JSONValue] = ["item": .string(newest.id), "branch": .string(newest.branch)]
            if !newest.acceptedCommit.isEmpty { a["commit"] = .string(newest.acceptedCommit) }
            out["accepted"] = .object(a)
        }
        let acceptedCommit = newest?.acceptedCommit ?? ""
        if !u.publishedCommit.isEmpty {
            var p: [String: JSONValue] = ["commit": .string(u.publishedCommit)]
            if !u.publishedAt.isEmpty { p["at"] = .string(u.publishedAt) }
            out["published"] = .object(p)
        }
        let hasPr = !u.prUrl.isEmpty
        let number = prNumber(u.prUrl)
        let originState = lookState(asked: f.heads.asked, ok: f.heads.ok, at: f.heads.at, now: f.now, freshMs: f.freshMs)
        let githubState = !hasPr ? ""
            : (f.pr.ok && f.pr.state == "MERGED" && !f.pr.headRefOid.isEmpty) ? "fresh"
            : lookState(asked: f.pr.asked, ok: f.pr.ok, at: f.pr.at, now: f.now, freshMs: f.freshMs)
        var evState = originState
        if hasPr && lookBadness(githubState) > lookBadness(evState) { evState = githubState }
        do {
            var ev: [String: JSONValue] = ["state": .string(evState), "origin": .string(originState)]
            if hasPr { ev["github"] = .string(githubState) }
            var oldest: Int64 = 0
            if f.heads.asked { oldest = f.heads.at }
            if hasPr && f.pr.asked && (oldest == 0 || f.pr.at < oldest) { oldest = f.pr.at }
            if oldest != 0 {
                ev["checked_at"] = .string(isoAt(oldest))
                ev["age_secs"] = .number(Double(max(0, (f.now - oldest) / 1000)))
            }
            var error = f.heads.asked && !f.heads.ok ? f.heads.error : ""
            if error.isEmpty && hasPr && f.pr.asked && !f.pr.ok { error = f.pr.error }
            if !error.isEmpty { ev["error"] = .string(error) }
            ev["complete"] = .bool(evState == "fresh")
            out["evidence"] = .object(ev)
        }
        if hasPr {
            var p: [String: JSONValue] = ["url": .string(u.prUrl), "branch": .string(u.prBranch)]
            if number != 0 { p["number"] = .number(Double(number)) }
            if f.pr.ok {
                p["state"] = .string(f.pr.state)
                if !f.pr.baseRefName.isEmpty { p["base"] = .string(f.pr.baseRefName) }
                if !f.pr.headRefName.isEmpty { p["head_branch"] = .string(f.pr.headRefName) }
                if !f.pr.headRefOid.isEmpty { p["head"] = .string(f.pr.headRefOid) }
                if !f.pr.mergeable.isEmpty { p["mergeable"] = .string(f.pr.mergeable) }
                if !f.pr.mergeState.isEmpty { p["merge_state"] = .string(f.pr.mergeState) }
                if f.pr.updating { p["updating"] = .bool(true) }
                if !f.pr.updateError.isEmpty { p["update_error"] = .string(f.pr.updateError) }
                if !f.pr.checks.isEmpty { p["ci"] = .object(["state": .string(f.pr.checks), "checks": .array(f.pr.checkList)]) }
            }
            out["pr"] = .object(p)
        }
        do {
            var b: [String: JSONValue] = ["branch": .string(u.base)]
            if !f.onto.onto.isEmpty { b["onto"] = .string(f.onto.onto) }
            if !f.onto.waits.isEmpty { b["waits"] = .string(f.onto.waits) }
            if !f.onto.note.isEmpty { b["note"] = .string(f.onto.note) }
            out["base"] = .object(b)
        }
        do {
            var t: [String: JSONValue] = ["branch": .string(f.defaultBranch)]
            if !f.targetLocal.isEmpty { t["local"] = .string(f.targetLocal) }
            if f.heads.ok, let h = f.heads.heads[f.defaultBranch] { t["head"] = .string(h) }
            out["target"] = .object(t)
        }
        let remoteHead = f.heads.ok ? (f.heads.heads[u.prBranch] ?? "") : ""
        if hasPr && f.heads.ok && !u.prBranch.isEmpty { out["remote_head"] = .string(remoteHead) }

        var mergedTargets: [String] = []
        if !f.targetLocal.isEmpty { mergedTargets.append(f.targetLocal) }
        if f.heads.ok, let h = f.heads.heads[f.defaultBranch], !h.isEmpty { mergedTargets.append(h) }
        let prMergedHead = hasPr && githubState == "fresh" && f.pr.state == "MERGED" ? f.pr.headRefOid : ""
        let prInto = f.pr.baseRefName.isEmpty ? "an unknown branch" : f.pr.baseRefName
        let prElsewhere = !prMergedHead.isEmpty && f.pr.baseRefName != f.defaultBranch
        let headFresh = hasPr && originState == "fresh"
        let prOpen = hasPr && (githubState != "fresh" || f.pr.state == "OPEN")
        func anyHas(_ c: String, _ targets: [String]) -> Bool? {
            var unknown = false
            for t in targets {
                let r = contains(c, t)
                if r == true { return true }
                if r == nil { unknown = true }
            }
            return unknown ? nil : false
        }
        var itemsOut: [JSONValue] = [], outstanding: [JSONValue] = []
        var notIn: [String] = [], elsewhereIn: [String] = [], unknownIn: [String] = [], missingCommit: [String] = []
        var firstOpenPhase = "", openFix = ""
        var allMerged = true, anyDone = false
        for id in u.order {
            guard let it = byId[id] else { continue }
            let fix = fixSet.contains(id)
            var o: [String: JSONValue] = ["id": .string(id), "kind": .string(fix ? "fix" : "phase"),
                                          "title": .string(it.title), "state": .string(it.state.rawValue)]
            if !it.acceptedCommit.isEmpty { o["accepted_commit"] = .string(it.acceptedCommit) }
            var whereIs = "", why = ""
            if it.state != .done {
                whereIs = "not_accepted"
                why = it.state == .draft ? "a draft, not marked ready" : "not accepted yet (\(it.state.rawValue))"
                if !fix && firstOpenPhase.isEmpty { firstOpenPhase = id }
                if fix && openFix.isEmpty { openFix = id }
            } else {
                anyDone = true
                let c = it.acceptedCommit
                var unknown = false
                func yes(_ r: Bool?) -> Bool {
                    if r == nil { unknown = true }
                    return r == true
                }
                let inTarget = anyHas(c, mergedTargets)
                if c.isEmpty {
                    whereIs = "unknown"
                    why = "no record of which commit was accepted"
                    missingCommit.append(id)
                } else if inTarget == true {
                    whereIs = "merged"
                } else if !prMergedHead.isEmpty && yes(contains(c, prMergedHead)) {
                    let pr = number != 0 ? "PR #\(number)" : "the PR"
                    whereIs = prElsewhere ? "other_branch" : "merged"
                    why = prElsewhere ? "in \(pr), merged into \(prInto), not \(f.defaultBranch)" : "in \(pr), merged"
                } else if prOpen && headFresh && !remoteHead.isEmpty && yes(contains(c, remoteHead)) {
                    whereIs = "on_pr"
                } else if prOpen && !headFresh && (contains(c, u.publishedCommit) ?? false) {
                    whereIs = "published"
                    why = "by Cortland's record; origin not checked since"
                } else if unknown {
                    whereIs = "unknown"
                    why = "can't tell: this repository doesn't have the PR's commit to compare with"
                } else {
                    whereIs = "no"
                }
                if whereIs != "merged" { allMerged = false }
                if whereIs == "no" { notIn.append(id) }
                if whereIs == "other_branch" { elsewhereIn.append(id) }
                if whereIs == "unknown" && !c.isEmpty { unknownIn.append(id) }
            }
            o["in"] = .string(whereIs)
            if !why.isEmpty { o["why"] = .string(why) }
            itemsOut.append(.object(o))
            if !["merged", "on_pr", "published"].contains(whereIs) { outstanding.append(.object(o)) }
        }
        out["items"] = .array(itemsOut)
        out["outstanding"] = .array(outstanding)

        func set(_ status: String, _ reason: String, _ next: String) -> [String: JSONValue] {
            out["status"] = .string(status)
            out["reason"] = .string(reason)
            out["next_action"] = .string(next)
            return out
        }
        func titled(_ id: String) -> String {
            if let it = byId[id], !it.title.isEmpty { return "\(id) (\(it.title))" }
            return id
        }
        let prName = number != 0 ? "PR #\(number)" : "the PR"
        let missing = notIn + unknownIn

        if !firstOpenPhase.isEmpty {
            return set("in_progress", "\(titled(firstOpenPhase)) is \(byId[firstOpenPhase]!.state.rawValue)", "wait")
        }
        if !anyDone { return set("in_progress", "Nothing is accepted yet", "wait") }
        if !missingCommit.isEmpty {
            return set("unknown", "Cortland has no record of which commit \(missingCommit.joined(separator: ", ")) was accepted at "
                + "(accepted before accepted commits were kept, or its branch couldn't be read then): retry it", "retry")
        }
        func fixStands(_ id: String) -> String {
            let s = byId[id]!.state
            return s == .draft ? "is a draft, not marked ready (Mark ready or drop it)" : "is \(s.rawValue)"
        }
        if allMerged {
            if !openFix.isEmpty {
                return set("in_progress", "Everything accepted is in \(f.defaultBranch); fix \(titled(openFix)) \(fixStands(openFix)): "
                    + "once accepted, it needs a new PR", "wait")
            }
            var reason = "Everything accepted is in \(f.defaultBranch)"
            if !prMergedHead.isEmpty && !prElsewhere { reason += " (\(prName) was merged)" }
            return set("merged", reason, "none")
        }
        if !openFix.isEmpty {
            return set("in_progress", "Fix \(titled(openFix)) \(fixStands(openFix)): it isn't accepted yet"
                + (hasPr ? " (\(prName) will need it)" : ""), "wait")
        }
        let fixText = "\(newest?.branch ?? "") has \(fixCommitsText(f.fixCommits)) (\(sha7(f.fixTip))) on top of the accepted "
            + "\(sha7(acceptedCommit)), not reviewed"
        if f.fixCommits > 0 {
            out["fix"] = .object(["tip": .string(f.fixTip), "commits": .number(Double(f.fixCommits)),
                                  "text": .string(fixCommitsText(f.fixCommits))])
        }
        if !hasPr {
            if !f.onto.waits.isEmpty { return set("waiting", f.onto.waits, "wait") }
            if f.fixCommits > 0 {
                return set("fix_commits", "\(fixText): Open PR accepts it and publishes it onto "
                    + "\(f.onto.onto.isEmpty ? f.defaultBranch : f.onto.onto)", "open_pr")
            }
            return set("not_published", "\(newest?.branch ?? "") (accepted \(sha7(acceptedCommit))) isn't on a PR yet: Open PR "
                + "publishes it onto \(f.onto.onto.isEmpty ? f.defaultBranch : f.onto.onto)", "open_pr")
        }
        func notKnown(_ state: String, _ who: String, _ error: String, _ at: Int64) -> [String: JSONValue] {
            // The fix is known without asking anyone, and Update PR asks origin and GitHub itself.
            if f.fixCommits > 0 && (!f.pr.ok || f.pr.state == "OPEN") {
                return set("fix_commits", "\(fixText): Update PR checks what \(prName) has, then accepts it and moves \(prName) to it",
                           "push_to_pr")
            }
            var reason: String
            if state == "offline" {
                var why = trimmed(error)
                while why.hasSuffix(".") { why.removeLast() }
                reason = "Couldn't ask \(who) about \(prName): \(why). What it has is unknown"
            } else if state == "missing" {
                reason = "\(prName) hasn't been checked yet: what it has is unknown"
            } else {
                reason = "\(prName) was last checked \(max(0, f.now - at) / 60000) min ago: what it has now is unknown"
            }
            if !missing.isEmpty {
                reason += ". By Cortland's record it has \(sha7(u.publishedCommit)), without \(missing.joined(separator: ", "))"
            }
            return set("unknown", reason, "refresh")
        }
        if githubState != "fresh" { return notKnown(githubState, "GitHub", f.pr.error, f.pr.at) }
        if normUrl(f.pr.url) != normUrl(u.prUrl) || f.pr.number != number {
            return set("diverged", "GitHub's answer for \(prName) is another pull request (\(f.pr.url))", "resolve")
        }
        if f.pr.state == "CLOSED" {
            return set("closed", "\(prName) was closed without merging: \(missing.joined(separator: ", ")) isn't merged", "resolve")
        }
        if f.pr.state == "MERGED" {
            if f.pr.headRefOid.isEmpty {
                return set("unknown", "\(prName) was merged, but GitHub didn't say which commit it had: can't tell whether "
                    + "\(missing.joined(separator: ", ")) is in it", "refresh")
            }
            let merged = prElsewhere ? "\(prName) was merged into \(prInto), not \(f.defaultBranch)," : "\(prName) was merged"
            if !unknownIn.isEmpty {
                return set("unknown", "\(merged) at \(sha7(f.pr.headRefOid)), which this repository doesn't have: fetch origin to "
                    + "tell whether \(unknownIn.joined(separator: ", ")) is in it", "resolve")
            }
            if notIn.isEmpty {
                return set("waiting", "\(prName) was merged into \(prInto), not \(f.defaultBranch): \(f.defaultBranch) gets "
                    + "\(elsewhereIn.joined(separator: ", ")) once \(prInto) is merged into it", "wait")
            }
            return set("outstanding", "\(merged) without \(notIn.joined(separator: ", ")): it needs a new PR", "open_new_pr")
        }
        if originState != "fresh" { return notKnown(originState, "origin", f.heads.error, f.heads.at) }
        if f.pr.headRefName != u.prBranch || f.pr.crossRepository {
            return set("diverged", "\(prName)'s head is \(f.pr.headRefName) now, not \(u.prBranch) on origin", "resolve")
        }
        if !f.onto.onto.isEmpty && f.pr.baseRefName != f.onto.onto {
            return set("diverged", "\(prName) goes onto \(f.pr.baseRefName), not \(f.onto.onto): its base changed", "resolve")
        }
        if remoteHead.isEmpty {
            return set("diverged", "origin has no \(u.prBranch) (\(prName)'s head branch)", "resolve")
        }
        // One that already has the fix is what Update PR would push. And
        // Update branch, here or on GitHub, only merged the base in.
        let external = !u.publishedCommit.isEmpty && remoteHead != u.publishedCommit
            && !(f.fixCommits > 0 && remoteHead == f.fixTip)
            && f.onlyBaseMerges?(u.publishedCommit, remoteHead) != true
        if external { out["external_push"] = .bool(true) }
        if f.fixCommits > 0 {
            guard let forward = contains(remoteHead, f.fixTip) else {
                return set("unknown", "origin's \(u.prBranch) is at \(sha7(remoteHead)), which this repository doesn't have "
                    + "(pushed from elsewhere?): fetch origin to tell", "resolve")
            }
            if !forward {
                return set("diverged", "origin's \(u.prBranch) (\(sha7(remoteHead))) has commits your fix (\(sha7(f.fixTip))) "
                    + "doesn't: pushed from elsewhere", "resolve")
            }
            return set("fix_commits", "\(fixText): Update PR accepts it and moves \(prName) to it", "push_to_pr")
        }
        if missing.isEmpty {
            if remoteHead == acceptedCommit {
                return set("published", "\(prName) has \(sha7(acceptedCommit)), everything accepted", "none")
            }
            if f.onlyBaseMerges?(acceptedCommit, remoteHead) == true {
                out["updated_head"] = .string(remoteHead)
                return set("published", "\(prName) has \(sha7(acceptedCommit)), everything accepted, with \(f.pr.baseRefName) merged "
                    + "in (\(sha7(remoteHead)))", "none")
            }
            return set("diverged", "origin's \(u.prBranch) is at \(sha7(remoteHead)), with commits that weren't accepted (pushed "
                + "from elsewhere; accepted: \(sha7(acceptedCommit)))", "resolve")
        }
        guard let forward = contains(remoteHead, acceptedCommit) else {
            return set("unknown", "origin's \(u.prBranch) is at \(sha7(remoteHead)), which this repository doesn't have (pushed "
                + "from elsewhere?): fetch origin to tell", "resolve")
        }
        if !forward {
            return set("diverged", "origin's \(u.prBranch) (\(sha7(remoteHead))) has commits the accepted \(sha7(acceptedCommit)) "
                + "doesn't: pushed from elsewhere", "resolve")
        }
        var reason = "\(prName) has \(sha7(remoteHead)); \(missing.joined(separator: ", ")) accepted since isn't on it: Update PR "
            + "moves it to \(sha7(acceptedCommit))"
        if external {
            reason += ". origin's \(u.prBranch) is at \(sha7(remoteHead)), not \(sha7(u.publishedCommit)) where Cortland published "
                + "it: someone else pushed (it's in the accepted commit), so preview the update first"
        }
        return set("outstanding", reason, "push_to_pr")
    }

    // MARK: - Landing (after_mode: merged)

    /// Whether `s` is a whole commit id (lowercase hex, SHA-1 or SHA-256),
    /// never a name, a short id or one with a line break after it.
    public static func isCommitId(_ s: String) -> Bool {
        s.range(of: "\\A[0-9a-f]{40}([0-9a-f]{24})?\\z", options: .regularExpression) != nil
    }

    /// Whether `target` has `d`'s accepted commit. Two proofs count: the
    /// commit is in `target`; or, as a squash or rebase merge leaves no
    /// ancestry, its recorded PR was merged into the default branch with that
    /// commit in its head, and `target` has the commit GitHub says merged it.
    public static func landing(_ d: QueueItem, facts f: QueueLandingFacts) -> Landing {
        let def = f.defaultBranch
        func no(_ why: String) -> Landing { Landing(landed: false, why: why) }
        guard isCommitId(d.acceptedCommit) else { return no("no record of which commit of \(d.id) was accepted: retry it") }
        let what = "\(d.id) (accepted \(sha7(d.acceptedCommit)))"
        if f.target.isEmpty { return no("can't read \(def) to look for \(what)") }
        func has(_ a: String, _ b: String) -> Bool? {
            if a.isEmpty || b.isEmpty { return nil }
            if a == b { return true }
            return f.contains?(a, b) ?? nil
        }
        if has(d.acceptedCommit, f.target) == true { return Landing(landed: true) }
        if has(d.acceptedCommit, f.originTarget) == true {
            return no("\(what) is merged on origin, not in your \(def) yet: pull \(def)")
        }
        if f.prUrl.isEmpty { return no("waits for \(what) to be merged into \(def)") }
        let number = prNumber(f.prUrl)
        let pr = number != 0 ? "PR #\(number)" : "its PR"
        if !f.pr.asked { return no("waits for \(what) to be merged into \(def): asking GitHub about \(pr)") }
        if !f.pr.ok { return no("can't tell whether \(what) is merged: couldn't ask GitHub about \(pr) (\(f.pr.error))") }
        if normUrl(f.pr.url) != normUrl(f.prUrl) || f.pr.number != number {
            return no("can't tell whether \(what) is merged: GitHub's answer for \(pr) is another pull request")
        }
        if f.pr.state == "CLOSED" { return no("waits for \(what) to be merged into \(def): \(pr) was closed without merging") }
        if f.pr.state != "MERGED" { return no("waits for \(what) to be merged into \(def): \(pr) isn't merged yet") }
        if f.pr.baseRefName != def {
            return no("waits for \(what) to be merged into \(def): \(pr) was merged into "
                + "\(f.pr.baseRefName.isEmpty ? "an unknown branch" : f.pr.baseRefName)")
        }
        if f.pr.headRefOid.isEmpty || f.pr.mergeCommit.isEmpty {
            return no("can't tell whether \(what) is merged: GitHub didn't say which commits \(pr) merged")
        }
        guard let inHead = has(d.acceptedCommit, f.pr.headRefOid) else {
            return no("can't tell whether \(what) is merged: \(pr) was merged at \(sha7(f.pr.headRefOid)), which can't be "
                + "compared here (fetch origin)")
        }
        if !inHead {
            return no("waits for \(what) to be merged into \(def): \(pr) was merged at \(sha7(f.pr.headRefOid)), without it")
        }
        if has(f.pr.mergeCommit, f.target) != true { return no("\(what) is merged (\(pr)), not in your \(def) yet: pull \(def)") }
        return Landing(landed: true)
    }
}
