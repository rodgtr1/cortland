import CortlandDaemonProtocol
import Foundation

// Overlapping work (docs/queue.md in the Linux repository, "Overlapping
// work"), ported from the Linux app's src/queueoverlap.cpp: which open items
// plan or make changes to the same files with no order between them. Advice
// only: the runner never reads it, so nothing here holds an item back,
// starts one or changes its `after`. Pure: what git knows comes in as
// QueueOverlapFacts.

/// What an item that has started changed: its branch since its base, and
/// what's uncommitted in its worktree. Not `read`: it couldn't be told (`error`).
public struct QueueItemChanges: Sendable {
    public var read = false
    public var files: [String] = []
    public var error = ""
    public init(read: Bool = false, files: [String] = [], error: String = "") {
        self.read = read
        self.files = files
        self.error = error
    }
}

public struct QueueOverlapFacts: Sendable {
    public var defaultBranch = ""
    /// Accepted and merged, or accepted with nothing left to merge.
    public var settled: Set<String> = []
    public var changes: [String: QueueItemChanges] = [:]
    public init() {}
}

extension Queue {
    /// Paths named in `with` (the first this many).
    public static let overlapPaths = 20
    /// Paths named in a line before "and N more".
    static let overlapTextPaths = 3

    private static func waitingToStart(_ it: QueueItem) -> Bool { it.state == .draft || it.state == .ready }
    private static func finishedWork(_ it: QueueItem) -> Bool { it.state == .review || it.state == .done }

    /// Qt's QString ordering (QMap's keys): by UTF-16 code unit.
    private static func qtLess(_ a: String, _ b: String) -> Bool { a.utf16.lexicographicallyPrecedes(b.utf16) }

    /// What an item touches: path → whether it's changed (else planned).
    private struct Touched {
        var item: QueueItem
        var paths: [String: Bool] = [:]
        var unknown = ""  // why this isn't all of it
    }

    private static func touchedBy(_ it: QueueItem, _ facts: QueueOverlapFacts) -> Touched {
        var t = Touched(item: it)
        let changes = waitingToStart(it) ? QueueItemChanges() : facts.changes[it.id] ?? QueueItemChanges()
        // Review and accepted: what it did says it all, whatever was planned.
        let usePlan = !(finishedWork(it) && changes.read)
        var why: [String] = []
        if !waitingToStart(it) && !changes.read {
            why.append("its changes couldn't be read" + (changes.error.isEmpty ? "" : " (\(changes.error))"))
        }
        if usePlan {
            for p in it.paths {
                if let path = plannedPath(p).path, !path.isEmpty { t.paths[path] = false }
            }
            let bad = plannedPathsError(it)
            if !bad.isEmpty {
                why.append(bad)
            } else if it.paths.isEmpty {
                why.append(!changes.read ? "no planned paths"
                           : changes.files.isEmpty ? "no planned paths, and no changes yet"
                           : "no planned paths, so only its changes so far are compared")
            }
        }
        for f in changes.files { t.paths[f] = true }
        t.unknown = why.joined(separator: "; ")
        return t
    }

    private struct Sides {
        var a = false  // changed there, not only planned
        var b = false
    }

    /// The paths both touch: the same one, or one in a folder the other names
    /// (then the one inside it).
    private static func shared(_ a: Touched, _ b: Touched) -> [String: Sides] {
        var out: [String: Sides] = [:]
        func add(_ path: String, _ inA: Bool, _ inB: Bool) {
            var s = out[path] ?? Sides()
            s.a = s.a || inA
            s.b = s.b || inB
            out[path] = s
        }
        func parent(_ p: String) -> String {
            guard let slash = p.lastIndex(of: "/") else { return "" }
            return String(p[..<slash])
        }
        for key in a.paths.keys.sorted(by: qtLess) {
            var p = key
            while !p.isEmpty {
                if let hit = b.paths[p] { add(key, a.paths[key]!, hit) }
                p = parent(p)
            }
        }
        for key in b.paths.keys.sorted(by: qtLess) {
            var p = parent(key)
            while !p.isEmpty {
                if let hit = a.paths[p] { add(key, hit, b.paths[key]!) }
                p = parent(p)
            }
        }
        return out
    }

    /// What to do about it, from `a`'s side. Both can always run.
    private static func adviceFor(_ a: QueueItem, _ b: QueueItem, _ def: String) -> String {
        let into = def.isEmpty ? "the default branch" : def
        let later = "merge one, then update the other onto \(into) before merging it"
        if waitingToStart(a) {
            return "\(b.state == .done ? "This can start now." : "Both can run.") To run this after \(b.id) instead, add "
                + "after: [\(b.id)] to it; otherwise \(later)."
        }
        if waitingToStart(b) {
            return "\(a.state == .done ? "\(b.id) can start now." : "Both can run.") To make \(b.id) wait for this one, "
                + "add after: [\(a.id)] to \(b.id); otherwise \(later)."
        }
        if a.state != .done && b.state == .done {
            return "\(b.id) is accepted: merge it first, then update this one onto \(into) before merging it."
        }
        if a.state == .done && b.state != .done {
            return "This one is accepted: merge it first, then update \(b.id) onto \(into) before merging it."
        }
        return later.prefix(1).uppercased() + later.dropFirst() + "."
    }

    /// Each open item's overlap, by id: {with, unknown?, self_unknown?, summary?}.
    ///   with: [{id, title, state, paths: [{path, this, other ("changed" |
    ///         "planned")}] (the first `overlapPaths`), more? (how many
    ///         others), files, text, advice}]
    ///   unknown: ids it can't be fully compared with (theirs say self_unknown)
    ///   self_unknown: why what this item touches isn't fully known
    ///   summary: one line for when there's nothing in `with` (or beside it);
    ///         it never says there's no overlap, only what was found and where
    /// Compared: what items not started plan; what ones in review or accepted
    /// changed; both for those at work. Two items one of which is after the
    /// other (directly or through others) aren't compared: that order is
    /// yours. Dropped and settled items are out, and an item with nothing to
    /// compare with has no entry.
    public static func overlaps(_ items: [QueueItem], facts: QueueOverlapFacts) -> [String: [String: JSONValue]] {
        var byId: [String: QueueItem] = [:]
        for it in items where byId[it.id] == nil { byId[it.id] = it }
        var open: [Touched] = []
        var before: [String: Set<String>] = [:]  // all an item is after, through others too
        for it in panelOrder(items) {
            if it.state == .dropped || facts.settled.contains(it.id) { continue }
            open.append(touchedBy(it, facts))
            var up = before[it.id] ?? []
            var todo = it.after
            while let id = todo.popLast() {
                if up.contains(id) { continue }
                up.insert(id)
                if let d = byId[id] { todo += d.after }
            }
            before[it.id] = up
        }

        var out: [String: [String: JSONValue]] = [:]
        for a in open {
            if let o = overlapEntry(a, open, before, facts) { out[a.item.id] = o }
        }
        return out
    }

    private static func overlapEntry(_ a: Touched, _ open: [Touched], _ before: [String: Set<String>],
                                     _ facts: QueueOverlapFacts) -> [String: JSONValue]? {
        var with: [JSONValue] = []
        var unknown: [String] = []
        var compared = false
        for b in open {
            let x = a.item, y = b.item
            if x.id == y.id || before[x.id, default: []].contains(y.id) || before[y.id, default: []].contains(x.id) {
                continue
            }
            compared = true
            if !b.unknown.isEmpty { unknown.append(y.id) }
            let hits = shared(a, b)
            if hits.isEmpty { continue }
            // What both have changed already first, then by name.
            let names = hits.keys.sorted(by: qtLess)
            let both = { (p: String) in hits[p]!.a && hits[p]!.b }
            let order = names.filter(both) + names.filter { !both($0) }
            var paths: [JSONValue] = []
            var named: [String] = []
            func word(_ changed: Bool) -> String { changed ? "changed" : "planned" }
            for p in order {
                let s = hits[p]!
                if paths.count < overlapPaths {
                    paths.append(.object(["path": .string(p), "this": .string(word(s.a)), "other": .string(word(s.b))]))
                }
                if named.count < overlapTextPaths { named.append(s.a && s.b ? p : p + " (planned)") }
            }
            var files = named.joined(separator: ", ")
            if order.count > named.count { files += " and \(order.count - named.count) more" }
            var o: [String: JSONValue] = [
                "id": .string(y.id),
                "title": .string(y.title),
                "state": .string(y.state.rawValue),
                "paths": .array(paths),
                "files": .string(files),
                "text": .string("\(y.id) (\(y.title), \(y.state.rawValue)) touches \(files) too"),
                "advice": .string(adviceFor(x, y, facts.defaultBranch)),
            ]
            if order.count > paths.count { o["more"] = .number(Double(order.count - paths.count)) }
            with.append(.object(o))
        }
        if !compared { return nil }
        var o: [String: JSONValue] = ["with": .array(with)]
        var says: [String] = []
        if !a.unknown.isEmpty {
            o["self_unknown"] = .string(a.unknown)
            says.append("Can't tell all it touches: \(a.unknown)")
        } else if with.isEmpty {
            says.append("None found in what's planned and changed so far")
        }
        if !unknown.isEmpty {
            o["unknown"] = .array(unknown.map { .string($0) })
            var some = Array(unknown.prefix(5))
            if unknown.count > some.count { some.append("\(unknown.count - some.count) more") }
            says.append("Can't tell for \(some.joined(separator: ", ")): not all they touch is known")
        }
        if !says.isEmpty { o["summary"] = .string(says.joined(separator: ". ") + ".") }
        return o
    }
}
