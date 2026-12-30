import CortlandDaemonProtocol
import Foundation

// Fix items (docs/queue.md in the Linux repository, "When a phase surfaces a
// bug" and "Stack ready"), ported from the Linux app's src/queue.cpp: where a
// fix goes when it's added (addFix) and when it's marked ready (placeFix for
// a stack, chainLooseFix for a loose item), the chain of a loose item's fixes
// at any depth (looseFixes), and how an open fix, a draft included, holds
// back its stack's (or loose item's) PR (stackReady, looseReady). Pure:
// nothing here touches git or a file.

/// Where a fix marked ready went in its stack: `before` names the item it now
/// runs in front of (empty: it stayed), `changed` the items whose `after`
/// changed (the fix's among them).
public struct QueueFixPlace: Equatable, Sendable {
    public var before = ""
    public var changed: [String] = []
    public init() {}
}

/// A stack's review as a whole, once every phase and every fix is accepted:
/// the branch for one PR (the newest accepted item's, which holds every phase
/// before it), what it goes onto, and its fix items. Every fix not dropped
/// holds it back, a draft nobody marked ready included: with every phase
/// accepted and a fix still open the stack is `held`, never ready. A held
/// stack still has its branch, commits and PR filled in, to show its
/// progress; nothing may be published from it.
public struct QueueStackReady: Equatable, Sendable {
    /// Every phase and every fix (not dropped) done, with a branch.
    public var ready = false
    /// Every phase done, with a branch, but a fix still open.
    public var held = false
    /// Open fixes that are drafts: yours to mark ready or drop.
    public var pendingDrafts: [String] = []
    /// The newest done item's branch, in the stack's order.
    public var branch = ""
    /// What its first phase started from (else the default branch).
    public var base = ""
    /// Its phases (not fixes, not dropped), in order.
    public var phases: [String] = []
    /// Its fix items (not dropped), in order.
    public var fixes: [String] = []
    /// Those not done: not on `branch` yet.
    public var openFixes: [String] = []
    /// You dismissed the card for this branch.
    public var dismissed = false
    /// The PR Open PR opened for it, if any.
    public var prUrl = ""
    /// The commit a PR gets: the accepted_commit of `commitOf` (the item
    /// whose branch `branch` is); empty when that item has none recorded.
    public var commit = ""
    public var commitOf = ""
    /// Each done phase's and fix's accepted commit, by id (those recorded).
    public var accepted: [String: String] = [:]
    /// The commit origin's PR head was confirmed to have.
    public var publishedCommit = ""
    /// That PR has `commit` (published_commit is it); for a record from
    /// before commits were kept, its pushed branch is `branch`.
    public var prCurrent = false
    public init() {}
}

extension Queue {
    /// Why the worktree was left in place on accept: it has uncommitted changes.
    public static let uncommittedNote = "left in place: it has uncommitted changes"

    // MARK: - Adding a fix

    /// Whether `from` builds on `on`: through after: and fix_of, at any depth.
    static func buildsOn(_ from: String, _ on: String, _ items: [QueueItem]) -> Bool {
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var todo = [from]
        var seen: Set<String> = []
        while let id = todo.popLast() {
            if id == on { return true }
            guard let it = byId[id], !seen.contains(id) else { continue }
            seen.insert(id)
            todo += it.after
            if !it.fixOf.isEmpty { todo.append(it.fixOf) }
        }
        return false
    }

    /// A loose item and its fixes (looseFixes), for the one `owner` belongs
    /// to: in the order they build on each other. Just `owner` and what fixes
    /// it when it's outside any chain (under a dropped fix).
    static func looseChain(_ owner: QueueItem, _ items: [QueueItem]) -> [QueueItem] {
        let rootId = looseRootOf(owner, items)
        let root = items.first { $0.id == rootId } ?? owner
        return [root] + looseFixes(root, items)
    }

    /// Fix items: `fix` becomes a fix of `owner` (fix_of; owner's fixes gets
    /// it), a draft. In a stack it goes at the end, after the last item that
    /// isn't dropped; with none, after the newest fix that isn't dropped in the
    /// owner's chain (looseFixes), or after the owner when it's the first, so
    /// it builds on the newest branch. `items` (the queue as it is) is how it's
    /// known to be dropped or to fix the owner already.
    public static func addFix(_ owner: inout QueueItem, _ fix: inout QueueItem, stack: inout QueueStack?,
                              items: [QueueItem] = []) {
        fix.fixOf = owner.id
        fix.state = .draft
        if fix.title.isEmpty { fix.title = "Fix: \(owner.title.isEmpty ? owner.id : owner.title)" }
        if !owner.fixes.contains(fix.id) { owner.fixes.append(fix.id) }
        if var st = stack, !st.items.isEmpty {
            fix.stack = st.id
            // The last item that isn't dropped: one after a dropped item would
            // never start.
            let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var prev = ""
            for id in st.items.reversed() where prev.isEmpty {
                let p: QueueItem? = id == owner.id ? owner : byId[id]
                if id != fix.id && (p.map { $0.state != .dropped } ?? items.isEmpty) { prev = id }
            }
            fix.after = [prev.isEmpty ? st.items[st.items.count - 1] : prev]
            if !st.items.contains(fix.id) { st.items.append(fix.id) }
            stack = st
        } else {
            fix.stack = ""
            fix.after = [owner.id]
            for it in looseChain(owner, items) where it.id != fix.id && buildsOn(it.id, owner.id, items) {
                fix.after = [it.id]
            }
        }
    }

    /// A loose fix marked ready: it runs after the newest fix in the chain
    /// that's ready, started or done (not dropped, not a draft), else after
    /// the item, so it starts from the latest accepted fix. A draft passed
    /// over goes after it when marked ready in turn; nothing waits in a
    /// circle, since a fix that builds on this one is never what it waits
    /// on. Only what it waited on in the chain changes. True when its
    /// `after` changed.
    @discardableResult
    public static func chainLooseFix(_ fix: inout QueueItem, items: [QueueItem]) -> Bool {
        guard !fix.fixOf.isEmpty, fix.stack.isEmpty,
              let owner = items.first(where: { $0.id == fix.fixOf }), owner.stack.isEmpty else { return false }
        let chain = looseChain(owner, items)
        var onto = owner.id
        for it in chain where it.id != fix.id && it.state != .draft && it.state != .dropped
            && buildsOn(it.id, owner.id, items) && !buildsOn(it.id, fix.id, items) {
            onto = it.id
        }
        // In place of what it waited on among the item's fixes, dropped ones
        // included; a dependency on anything else stays.
        let unit = unitIdOf(owner, items)
        var after: [String] = []
        var chained = false
        for id in fix.after {
            let d = items.first { $0.id == id }
            let ours = d.map { $0.id == owner.id || (!unit.isEmpty && unitIdOf($0, items) == unit) } ?? false
            chained = chained || ours
            let a = ours ? onto : id
            if !after.contains(a) { after.append(a) }
        }
        if !chained || after == fix.after { return false }
        fix.after = after
        return true
    }

    /// Where a fix marked ready goes in its stack: in front of `target` (nil:
    /// it stays where it is), after `prev`, the last item before that place
    /// that isn't dropped. Never ahead of a fix that's done or started: the
    /// newest accepted work is that fix's branch, so a fix placed before it
    /// would start from a commit without it. `after` is what the fix then
    /// waits on: staying, its own, unless that names a dropped item of the
    /// stack or work older than such a fix right before it. An id without a
    /// state (the list may leave finished items out) counts as there.
    static func fixSlot(_ listed: [String], owner: Int, from: Int, after: [String],
                                stateOf: (String) -> QueueState?, isFix: (String) -> Bool)
        -> (target: Int?, prev: String, after: [String]) {
        func settledFix(_ id: String) -> Bool {
            guard let st = stateOf(id) else { return false }
            return (st == .done || started(st)) && isFix(id)
        }
        var target: Int?
        var first = owner + 1
        if first < from { for i in first..<from where settledFix(listed[i]) { first = i + 1 } }
        var i = first
        while i < from && target == nil {
            defer { i += 1 }
            guard let st = stateOf(listed[i]), st != .done, st != .dropped, !started(st) else { continue }
            if st == .ready && isFix(listed[i]) { continue }  // a fix in line already: it goes first
            target = i
        }
        var prev = ""
        var j = (target ?? from) - 1
        while j >= 0 && prev.isEmpty {
            if stateOf(listed[j]) != .dropped { prev = listed[j] }
            j -= 1
        }
        if prev.isEmpty { return (target, prev, after) }
        if target != nil { return (target, prev, [prev]) }
        let dropped = after.contains { listed.contains($0) && stateOf($0) == .dropped }
        if !dropped && (after.contains(prev) || !settledFix(prev)) { return (target, prev, after) }
        var out: [String] = []  // a dependency from outside the stack stays
        for a in after {
            let to = listed.contains(a) ? prev : a
            if !out.contains(to) { out.append(to) }
        }
        return (target, prev, out)
    }

    /// A fix marked ready moves up its stack to run as soon as it can: in
    /// front of the first item after the phase it fixes that hasn't started
    /// (done, dropped, started items and fixes already in line are passed
    /// over). It takes that item's place in the chain, and that item then runs
    /// after the fix. It never goes ahead of a fix that's done or started,
    /// whose branch is the newest accepted work. Nothing moves when every item
    /// after the phase has started, or the fix is already there; its `after` is
    /// still put right when it names a dropped item or work older than such a fix.
    public static func placeFix(_ stack: inout QueueStack, items: inout [QueueItem], fixId: String) -> QueueFixPlace {
        var out = QueueFixPlace()
        guard let f = items.firstIndex(where: { $0.id == fixId }), !items[f].fixOf.isEmpty,
              items[f].stack == stack.id,
              let owner = stack.items.firstIndex(of: items[f].fixOf),
              let from = stack.items.firstIndex(of: fixId), from > owner else { return out }
        let snapshot = items
        let slot = fixSlot(stack.items, owner: owner, from: from, after: items[f].after,
                           stateOf: { id in snapshot.first { $0.id == id }?.state },
                           isFix: { id in snapshot.first { $0.id == id }.map { !$0.fixOf.isEmpty } ?? false })
        guard let target = slot.target else {
            if slot.after != items[f].after {
                items[f].after = slot.after
                out.changed.append(fixId)
            }
            return out
        }
        // The item it now runs after: not the target's own `after`, which may
        // still name a dropped item.
        let prev = slot.prev
        if prev.isEmpty { return out }
        let targetId = stack.items[target]
        // Out of its old place: what ran after the fix in this stack runs after
        // what it did. An item outside the stack that names the fix keeps it.
        let fixAfter = items[f].after
        for i in items.indices where i != f && items[i].after.contains(fixId) && stack.items.contains(items[i].id) {
            var after: [String] = []
            for a in items[i].after {
                if a != fixId {
                    if !after.contains(a) { after.append(a) }
                    continue
                }
                for x in fixAfter where x != items[i].id && !after.contains(x) { after.append(x) }
            }
            items[i].after = after
            out.changed.append(items[i].id)
        }
        // Into the new one: the fix waits on `prev`; the target, on the fix in
        // place of what it waited on in this stack (a dependency from outside
        // the stack stays).
        items[f].after = [prev]
        if let t = items.firstIndex(where: { $0.id == targetId }) {
            var tAfter = [fixId]
            for a in items[t].after where !stack.items.contains(a) && a != fixId && !tAfter.contains(a) { tAfter.append(a) }
            items[t].after = tAfter
        }
        stack.items.remove(at: from)
        stack.items.insert(fixId, at: target)
        out.before = targetId
        out.changed.append(fixId)
        if !out.changed.contains(targetId) { out.changed.append(targetId) }
        return out
    }

    // MARK: - The unit a fix belongs to

    /// The unit an item belongs to: its stack, else the loose item it (or the
    /// fix it's a fix of, and so on) fixes; empty when there's none.
    public static func unitIdOf(_ item: QueueItem, _ items: [QueueItem]) -> String {
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var cur: QueueItem? = item
        var seen: Set<String> = []
        while let c = cur, !seen.contains(c.id) {
            seen.insert(c.id)
            if !c.stack.isEmpty { return c.stack }
            if c.fixOf.isEmpty { return c.id }
            guard let of = byId[c.fixOf] else { return "" }
            cur = of
        }
        return ""
    }

    /// A loose item's fixes, a fix of a fix included, not dropped, in no
    /// stack, and none under a dropped fix; in panel order, except that none
    /// comes before what it builds on (fix_of, after:). The Ready for PR card,
    /// its actions and the loose integration view all go by this chain.
    public static func looseFixes(_ item: QueueItem, _ items: [QueueItem]) -> [QueueItem] {
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Its fixes, a fix of a fix included: each reaches the item through
        // fixes not dropped and in no stack. One under a dropped fix is built on
        // work that was dropped, so it's no part of what the item publishes.
        var mine: [QueueItem] = []
        for it in panelOrder(items) {
            if it.id == item.id || it.fixOf.isEmpty || !it.stack.isEmpty || it.state == .dropped { continue }
            var cur: QueueItem? = it
            var seen: Set<String> = []
            var reaches = false
            while let c = cur, !seen.contains(c.id) {
                seen.insert(c.id)
                if c.id == item.id {
                    reaches = true
                    break
                }
                if c.state == .dropped || !c.stack.isEmpty || c.fixOf.isEmpty { break }
                cur = byId[c.fixOf]
            }
            if reaches { mine.append(it) }
        }
        // Panel order, except a fix never comes before what it builds on (its
        // fix_of and after:), so the last one done is the newest: the one whose
        // branch holds the others. Fixes that build on none of each other
        // (siblings) keep panel order.
        var placed: Set<String> = [item.id]
        let inUnit = Set(mine.map(\.id))
        var out: [QueueItem] = []
        while !mine.isEmpty {
            var pick = 0
            for (i, m) in mine.enumerated() {
                let needs = m.after + [m.fixOf]
                if !needs.contains(where: { inUnit.contains($0) && !placed.contains($0) }) {
                    pick = i
                    break
                }
            }
            placed.insert(mine[pick].id)
            out.append(mine.remove(at: pick))
        }
        return out
    }

    /// The loose item whose card a fix (at any depth) belongs to: the item
    /// itself for a loose item; empty for one in a stack, or a fix outside any chain.
    public static func looseRootOf(_ item: QueueItem, _ items: [QueueItem]) -> String {
        if !item.stack.isEmpty { return "" }
        let root = unitIdOf(item, items)
        if root.isEmpty || root == item.id { return root }
        guard let r = items.first(where: { $0.id == root }) else { return "" }
        return looseFixes(r, items).contains { $0.id == item.id } ? root : ""
    }

    // MARK: - What holds a PR

    /// Whether the recorded PR has what the card would publish. By commit when
    /// both are known; a record from before commits were kept counts only
    /// while the card has no accepted commit either (compared by name).
    static func prIsCurrent(_ r: QueueStackReady, pushedBranch: String) -> Bool {
        if r.prUrl.isEmpty { return false }
        if !r.publishedCommit.isEmpty || !r.commit.isEmpty { return r.publishedCommit == r.commit }
        return pushedBranch == r.branch
    }

    /// The stack's items are those it lists, then any other item naming it; a
    /// fix item is one whose fix_of is in the stack. Items in no stack never count.
    public static func stackReady(_ stack: QueueStack, items: [QueueItem], defaultBranch: String) -> QueueStackReady {
        var r = QueueStackReady()
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // The stack's items in its order: those it lists, then others naming it.
        var chain: [QueueItem] = []
        for id in stack.items {
            if let it = byId[id], it.stack == stack.id, !chain.contains(where: { $0.id == id }) { chain.append(it) }
        }
        for it in panelOrder(items) where it.stack == stack.id && !chain.contains(where: { $0.id == it.id }) {
            chain.append(it)
        }
        func inStack(_ id: String) -> Bool { byId[id]?.stack == stack.id }
        var newest: QueueItem?
        // Every fix not dropped holds the card back like a phase, a draft
        // included: the stack isn't finished while any fix is still to be
        // accepted or dropped. A draft is never started, accepted or dropped
        // for you: it's listed as pending.
        for it in chain where it.state != .dropped {
            if !it.fixOf.isEmpty && inStack(it.fixOf) {
                r.fixes.append(it.id)
                if it.state != .done { r.openFixes.append(it.id) }
                if it.state == .draft { r.pendingDrafts.append(it.id) }
            } else {
                r.phases.append(it.id)
            }
            if it.state == .done && !it.branch.isEmpty { newest = it }
        }
        let allDone = !r.phases.isEmpty && r.phases.allSatisfy { byId[$0]?.state == .done }
        guard allDone, let newest else { return r }
        // Every phase accepted, a fix still open: held. What it has so far (its
        // branch, accepted commits, PR) is filled in to be shown, never to act on.
        r.held = !r.openFixes.isEmpty
        r.ready = !r.held
        r.branch = newest.branch
        r.commitOf = newest.id
        r.commit = newest.acceptedCommit
        for it in chain where it.state == .done && !it.acceptedCommit.isEmpty { r.accepted[it.id] = it.acceptedCommit }
        let first = byId[r.phases[0]]
        r.base = (first?.base ?? "").isEmpty ? defaultBranch : first!.base
        r.dismissed = !stack.dismissed.isEmpty && stack.dismissed == r.branch
        r.prUrl = stack.prUrl
        r.publishedCommit = stack.publishedCommit
        r.prCurrent = prIsCurrent(r, pushedBranch: stack.prPushed.isEmpty ? stack.prBranch : stack.prPushed)
        return r
    }

    /// A loose item's own Ready for PR card (no stack): ready once it's
    /// accepted with a branch and every fix in its chain (looseFixes) is
    /// accepted too, as a stack of one; held while one is open, a draft
    /// included. Its branch is the newest done one of it and its fixes. Not
    /// ready for an item in a stack or a fix.
    public static func looseReady(_ item: QueueItem, items: [QueueItem], defaultBranch: String) -> QueueStackReady {
        var r = QueueStackReady()
        guard item.stack.isEmpty, item.fixOf.isEmpty, item.state == .done, !item.branch.isEmpty else { return r }
        r.phases = [item.id]
        var newest = item
        // Every fix of it, a fix of a fix included: every one holds the card
        // back until it's accepted or dropped, a draft included, as in a
        // stack; a done one moves the branch.
        for it in looseFixes(item, items) {
            r.fixes.append(it.id)
            if it.state != .done { r.openFixes.append(it.id) }
            if it.state == .draft { r.pendingDrafts.append(it.id) }
            if it.state == .done && !it.branch.isEmpty { newest = it }
        }
        r.held = !r.openFixes.isEmpty
        r.ready = !r.held
        r.branch = newest.branch
        r.commitOf = newest.id
        r.commit = newest.acceptedCommit
        if !item.acceptedCommit.isEmpty { r.accepted[item.id] = item.acceptedCommit }
        for f in r.fixes {
            if let it = items.first(where: { $0.id == f }), it.state == .done, !it.acceptedCommit.isEmpty {
                r.accepted[f] = it.acceptedCommit
            }
        }
        r.base = item.base.isEmpty ? defaultBranch : item.base
        // Dismissed for what you saw: this branch, at this commit when the
        // dismiss recorded one. A fix accepted since brings the card back.
        r.dismissed = !item.prDismissed.isEmpty && item.prDismissed == r.branch
            && (item.prDismissedCommit.isEmpty || item.prDismissedCommit == r.commit)
        r.prUrl = item.prUrl
        r.publishedCommit = item.publishedCommit
        r.prCurrent = prIsCurrent(r, pushedBranch: item.prPushed.isEmpty ? item.prBranch : item.prPushed)
        return r
    }

    /// A title without its leading "Fix:"s ("Fix: Fix: Parser" → "Parser"),
    /// and how many there were.
    public static func withoutFix(_ title: String) -> (title: String, prefixes: Int) {
        var t = trimmed(title)
        var n = 0
        while let r = t.range(of: "^\\s*fix\\s*:\\s*", options: [.regularExpression, .caseInsensitive]) {
            t = String(t[r.upperBound...])
            n += 1
        }
        return (t, n)
    }

    /// "Phase 2: runner and CLI" → "runner and CLI", for a numbered station.
    public static func withoutPhase(_ title: String) -> String {
        let t = title.replacingOccurrences(of: "^(?:phase|part|step)\\s*\\d+\\s*[:·.\\-\u{2013}\u{2014}]\\s*", with: "",
                                           options: [.regularExpression, .caseInsensitive])
        return t.isEmpty ? title : t
    }

    /// A GitHub PR URL's number (…/pull/12 → 12), else 0.
    public static func prNumber(_ url: String) -> Int {
        let u = trimmed(url)
        guard let r = u.range(of: "/pull/(\\d+)/?$", options: .regularExpression) else { return 0 }
        return Int(u[r].filter(\.isNumber)) ?? 0
    }

    /// queue_list's stacks[].ready (stacks[].held for a held stack, `held`
    /// true): {branch, base, dismissed, open_fixes, held, phases: [{id, title,
    /// label ("1 · title"), branch, verdict, verdict_label, verdict_text,
    /// accepted_by, finished, exceptions}], fixes: [{id, title, state, fix_of,
    /// from_review, open, and on a held stack's pending draft: pending,
    /// reason}], uncommitted: [{id, label}], exceptions}. A phase's exceptions
    /// are its verification's, with `reviewMode` for one that names no review;
    /// one every phase has is the stack's. With a PR opened from the card:
    /// pr_url, pr_number, pr_current. cortlandd adds what git knows.
    public static func stackReadyJSON(_ r: QueueStackReady, items: [QueueItem], reviewMode: String = "") -> [String: JSONValue] {
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var fromReview: Set<String> = []
        for it in items { fromReview.formUnion(it.followups) }
        var phases: [JSONValue] = [], fixes: [JSONValue] = [], uncommitted: [JSONValue] = []
        for (n, id) in r.phases.enumerated() {
            guard let it = byId[id] else { continue }
            var o: [String: JSONValue] = ["id": .string(id), "title": .string(it.title),
                                          "label": .string("\(n + 1) · \(withoutPhase(it.title))")]
            func put(_ k: String, _ v: String) { if !v.isEmpty { o[k] = .string(v) } }
            put("branch", it.branch)
            put("verdict", it.verdict)
            put("verdict_label", verdictLabel(it.verdict))
            put("verdict_text", it.verdictText)
            put("review_model", it.reviewModel)
            put("accepted_by", it.acceptedBy)
            put("accepted_commit", it.acceptedCommit)
            put("finished", it.finished)
            let how = verification(toJSON(it), last: [:], reviewMode: it.review.isEmpty ? reviewMode : it.review, whole: false)
            if let but = how["exceptions"]?.arrayValue, !but.isEmpty { o["exceptions"] = .array(but) }
            phases.append(.object(o))
            if it.worktreeNote.hasPrefix(uncommittedNote) {
                uncommitted.append(.object(["id": .string(id), "label": .string("Phase \(n + 1) · \(withoutPhase(it.title))")]))
            }
        }
        for id in r.fixes {
            guard let it = byId[id] else { continue }
            if it.worktreeNote.hasPrefix(uncommittedNote) {
                uncommitted.append(.object(["id": .string(id), "label": .string("Fix · \(it.title)")]))
            }
            var f: [String: JSONValue] = [
                "id": .string(id), "title": .string(it.title), "state": .string(it.state.rawValue),
                "fix_of": .string(it.fixOf), "from_review": .bool(fromReview.contains(id)),
                "open": .bool(r.openFixes.contains(id)),
            ]
            // A draft that holds the stack: what it's for, and what to do with it.
            if r.held && r.pendingDrafts.contains(id) {
                f["pending"] = .bool(true)
                var of = byId[it.fixOf]?.title ?? ""
                let bare = withoutFix(of)
                if bare.prefixes > 1 { of = "Fix: \(bare.title)" }
                f["reason"] = .string("A draft fix of \(it.fixOf)\(of.isEmpty ? "" : " (\(of))")"
                    + "\(fromReview.contains(id) ? " from its review" : ""), not marked ready: Mark ready to run it, "
                    + "or drop it. Until then nothing is published.")
            }
            if !it.acceptedCommit.isEmpty { f["accepted_commit"] = .string(it.acceptedCommit) }
            fixes.append(.object(f))
        }
        // What's true of every phase ("No checks in this repo") is said once, of the stack.
        func exceptions(_ phase: JSONValue) -> [JSONValue] { phase.objectValue?["exceptions"]?.arrayValue ?? [] }
        let shared = phases.count < 2 ? [] : exceptions(phases[0]).filter { e in phases.allSatisfy { exceptions($0).contains(e) } }
        if !shared.isEmpty {
            phases = phases.map { phase in
                var o = phase.objectValue ?? [:]
                let own = exceptions(phase).filter { !shared.contains($0) }
                o["exceptions"] = own.isEmpty ? nil : .array(own)
                return .object(o)
            }
        }
        var out: [String: JSONValue] = [
            "branch": .string(r.branch), "base": .string(r.base), "dismissed": .bool(r.dismissed),
            "open_fixes": .number(Double(r.openFixes.count)), "held": .bool(r.held), "phases": .array(phases),
            "fixes": .array(fixes), "uncommitted": .array(uncommitted),
        ]
        if !shared.isEmpty { out["exceptions"] = .array(shared) }
        if !r.commit.isEmpty { out["commit"] = .string(r.commit) }
        if !r.prUrl.isEmpty {
            out["pr_url"] = .string(r.prUrl)
            out["pr_current"] = .bool(r.prCurrent)
            if !r.publishedCommit.isEmpty { out["published_commit"] = .string(r.publishedCommit) }
            let n = prNumber(r.prUrl)
            if n != 0 { out["pr_number"] = .number(Double(n)) }
        }
        return out
    }
}
