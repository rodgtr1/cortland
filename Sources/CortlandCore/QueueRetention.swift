import Foundation

// Past runs and retention (docs/queue.md in the Linux repository, "Past runs
// and retention"; src/queue.cpp there): finished runs older than
// `[queue] retain_days` are removed with their reports and evidence. Never a
// branch, a worktree or a task file.

/// What retention removes, or removed.
public struct QueuePrunable: Equatable, Sendable {
    /// Item ids, every one of a pruned stack included.
    public var items: [String] = []
    public var stacks: [String] = []
    public init() {}
}

extension Queue {
    /// At most one pruning an hour per repository.
    public static let pruneEveryMs = 60 * 60 * 1000

    /// Whether a repository last pruned at `last` (nil: not yet) is due again.
    public static func pruneDue(last: Int?, now: Int) -> Bool {
        last.map { now - $0 >= pruneEveryMs } ?? true
    }

    /// Runs: one per stack (its items by `stack`), one per loose item.
    private static func runsOf(_ items: [QueueItem]) -> [[QueueItem]] {
        var runs: [[QueueItem]] = []
        var stackRun: [String: Int] = [:]
        for it in items {
            if !it.stack.isEmpty, let at = stackRun[it.stack] {
                runs[at].append(it)
            } else {
                if !it.stack.isEmpty { stackRun[it.stack] = runs.count }
                runs.append([it])
            }
        }
        return runs
    }

    /// The finished runs whose every item finished more than `retainDays` days
    /// before `now` (an item whose `finished` is missing or isn't a time keeps
    /// its run), but for those an item that stays names. 0 or less: none.
    public static func prunable(_ items: [QueueItem], now: Date, retainDays: Int) -> QueuePrunable {
        var out = QueuePrunable()
        guard retainDays > 0 else { return out }
        let cutoff = now.addingTimeInterval(-Double(retainDays) * 86_400)
        var candidates = runsOf(items).filter { run in
            run.allSatisfy { it in
                guard it.state == .done || it.state == .dropped, let finished = time(it.finished) else { return false }
                return finished < cutoff
            }
        }
        // What stays mustn't point at a gone item: runs it names stay too,
        // until nothing changes (keeping a run can keep the runs it names).
        while true {
            let going = Set(candidates.joined().map(\.id))
            var named: Set<String> = []
            for it in items where !going.contains(it.id) {
                named.formUnion(it.after + it.fixes + it.followups + [it.fixOf])
            }
            let left = candidates.filter { run in !run.contains { named.contains($0.id) } }
            if left.count == candidates.count { break }
            candidates = left
        }
        for run in candidates {
            out.items += run.map(\.id)
            if !run[0].stack.isEmpty { out.stacks.append(run[0].stack) }
        }
        return out
    }

    /// Removes the files of what `prunable` names in the queue folder `dir`:
    /// everything in reports/ named `<id>` or `<id>.…`, then the item's file,
    /// and last the stack's. Returns what went; `errors` says what couldn't.
    /// An item whose reports couldn't all go stays, as does the stack of an
    /// item that stays, so the next pruning tries again.
    public static func pruneQueue(_ dir: String, now: Date, retainDays: Int, errors: inout [String]) -> QueuePrunable {
        var done = QueuePrunable()
        guard retainDays > 0 else { return done }
        var unread: [String] = []
        let items = loadItems(dir, errors: &unread)
        let todo = prunable(items, now: now, retainDays: retainDays)
        guard !todo.items.isEmpty else { return done }
        // An item that can't be read may be in one of these runs, or name one.
        guard unread.isEmpty else {
            errors += unread.map { "nothing removed: \($0)" }
            return done
        }
        let reports = (dir as NSString).appendingPathComponent("reports")
        // Never through a linked folder: the queue doesn't write through one either.
        for path in [itemPath(dir, "x"), stackPath(dir, "x"), (reports as NSString).appendingPathComponent("x")] {
            if let link = TaskBoard.symlinkedFolder(of: URL(fileURLWithPath: path)) {
                errors.append("nothing removed: \(link) is a link")
                return done
            }
        }
        let fm = FileManager.default
        var names: [String] = []
        if fm.fileExists(atPath: reports) {
            guard let found = try? fm.contentsOfDirectory(atPath: reports) else {
                errors.append("nothing removed: can't read \(reports)")
                return done
            }
            names = found
        }
        // removeItem removes a link as a link, inside a folder too.
        func remove(_ path: String) -> Bool {
            if (try? fm.removeItem(atPath: path)) != nil { return true }
            errors.append("couldn't remove \(path)")
            return false
        }
        for id in todo.items {
            var clear = true
            for name in names where name == id || name.hasPrefix(id + ".") {
                if !remove((reports as NSString).appendingPathComponent(name)) { clear = false }
            }
            if clear, remove(itemPath(dir, id)) { done.items.append(id) }
        }
        let stackOf = Dictionary(items.map { ($0.id, $0.stack) }, uniquingKeysWith: { a, _ in a })
        let staying = Set(todo.items).subtracting(done.items).compactMap { stackOf[$0] }
        // `stack` is whatever the item's file says: only an id names a stack's file.
        for sid in todo.stacks where isStackId(sid) && !staying.contains(sid) {
            let path = stackPath(dir, sid)
            if !fm.fileExists(atPath: path) || remove(path) { done.stacks.append(sid) }
        }
        return done
    }
}
