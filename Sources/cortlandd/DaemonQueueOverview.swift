import CoreServices
import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation

// Every repository with open work (docs/queue.md in the Linux repository,
// "Every repository"; tools/daemon/daemonqueue_overview.cpp there): the list of
// them (QueueRootStore), what each has open, and queue_overview.
//
// A repository is read once after something changed there (queueChanged, or its
// folder), in the background, and kept; the request answers from that, so it
// runs no git and asks nobody. What git and GitHub know of accepted work is
// looked at only when it may have changed (queueOverviewLook), from this
// repository and the answers already had. Being on the list starts no runner,
// review or checks, so nothing here may call queueRunner(), which makes one.
// While one has a PR open, that's watched as any queue's is (DaemonIntegration.swift),
// and so is a fix started there (DaemonStartFix.swift).

/// A repository as it was last read.
struct QueueSeen {
    /// On the list: something is open there, or may be.
    var listed = false
    /// Changed since its last read began; whether windows hear when that read differs.
    var dirty = false
    var tell = false
    var reading = false
    /// Its accepted work is being looked at, and once more after that.
    var looking = false
    var lookAgain = false
    var unreadable = false
    /// Its part of queue_overview's answer (Queue.overviewRepo); empty with nothing open.
    var entry: [String: JSONValue] = [:]
    var facts: QueueRootStore.Facts = [:]
    /// When `facts` were last looked at (ms).
    var lookedMs: Int64 = 0
    /// runner.json's, for one with no runner here.
    var paused = ""
    var watch: QueueFolderWatch?
}

/// Says when a repository's queue folder or its branches change. By path
/// (FSEvents), so it holds nothing open there and never makes the folder.
final class QueueFolderWatch {
    private final class Box {
        let root: String
        let changed: (_ queue: Bool, _ refs: Bool) -> Void
        init(root: String, changed: @escaping (Bool, Bool) -> Void) {
            self.root = root
            self.changed = changed
        }
    }
    private var stream: FSEventStreamRef?

    /// `changed` is called on a queue of its own.
    init(root: String, changed: @escaping (_ queue: Bool, _ refs: Bool) -> Void) {
        // Events have the real path.
        let real = realpath(root, nil).map { path in
            defer { free(path) }
            return String(cString: path)
        } ?? root
        let box = Box(root: real, changed: changed)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { info in
                info.map { _ = Unmanaged<Box>.fromOpaque($0).retain() }
                return info
            },
            release: { info in info.map { Unmanaged<Box>.fromOpaque($0).release() } },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            var queue = false, refs = false
            for path in unsafeBitCast(paths, to: NSArray.self) as? [String] ?? [] {
                let at = path.dropFirst(box.root.count)
                // A worker's reports and evidence: what they change is said by queueChanged.
                if at.hasPrefix("/.cortland/queue/reports") { continue }
                // A folder above both: events were lost, and either may have changed.
                if !at.hasPrefix("/.git/") { queue = true }
                if !at.hasPrefix("/.cortland/queue") { refs = true }
            }
            if queue || refs { box.changed(queue, refs) }
        }
        stream = withExtendedLifetime(box) {
            FSEventStreamCreate(nil, callback, &context, [real + "/.cortland/queue", real + "/.git/refs"] as CFArray,
                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1,
                                FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes))
        }
        guard let stream else {
            DaemonLog.write("queue \(root): its folder isn't watched")
            return
        }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "cortlandd.queue-folder", qos: .utility))
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

private enum QueueFolder {
    case there, gone, unreadable

    static func at(_ path: String) -> QueueFolder {
        var st = stat()
        if stat(path, &st) != 0 { return errno == ENOENT || errno == ENOTDIR ? .gone : .unreadable }
        guard st.st_mode & S_IFMT == S_IFDIR else { return .gone }
        return access(path, R_OK | X_OK) == 0 ? .there : .unreadable
    }
}

extension DaemonServer {
    /// A burst of changes is one read.
    static let queueOverviewSettleMs = 100
    /// A repository still being read by then (a disk that doesn't answer) is
    /// given as it last was, or left out: it doesn't hold up the others.
    static let queueOverviewWaitMs = 3000

    /// Which repositories this cortlandd knows, beside config.toml (as queue-runners.json).
    var queueRootStore: QueueRootStore {
        let config = loadedConfigPath ?? ""
        guard !config.isEmpty else { return QueueRootStore() }
        return QueueRootStore(path: ((config as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("queue-roots.json"))
    }

    /// The kept list, once: each repository on it is read.
    func queueOverviewLoad() {
        guard queueEnabled, !queueOverviewLoaded, !handedOff else { return }
        queueOverviewLoaded = true
        for (root, facts) in queueRootStore.roots(daemon: config.socketPath, runners: queueRunnerStore) {
            queueSeen[root, default: QueueSeen()].listed = true
            queueSeen[root]?.facts = facts
            queueOverviewTouch(root)
        }
    }

    /// Something changed there: it's read again soon. `tell`: windows get the
    /// `queue` event if that read differs (queueChanged has sent its own).
    func queueOverviewTouch(_ root: String, tell: Bool = false) {
        guard queueEnabled, !handedOff else { return }
        queueSeen[root, default: QueueSeen()].dirty = true
        if tell { queueSeen[root]?.tell = true }
        guard !queueOverviewDue else { return }
        queueOverviewDue = true
        queueAfter(Self.queueOverviewSettleMs) { [weak self] in
            self?.queueOverviewDue = false
            self?.queueOverviewReadDue()
        }
    }

    private func queueOverviewReadDue() {
        guard !handedOff else { return }
        for (root, seen) in queueSeen where seen.dirty && !seen.reading { queueOverviewRead(root) }
    }

    private func queueOverviewRead(_ root: String) {
        queueSeen[root]?.dirty = false
        queueSeen[root]?.reading = true
        let qdir = Queue.queueDir(root)
        // inBackground first: it's what lets the watch reach the loop.
        inBackground({ () -> (folder: QueueFolder, items: [QueueItem], errors: [String]) in
            var folder = QueueFolder.at(root)
            var errors: [String] = []
            guard folder == .there else { return (folder, [], []) }
            // No queue folder: nothing open.
            if QueueFolder.at(qdir) == .unreadable { folder = .unreadable }
            return (folder, folder == .there ? Queue.loadItems(qdir, errors: &errors) : [], errors)
        }) { [weak self] read in
            guard let self, let seen = self.queueSeen[root] else { return }
            guard read.folder == .there else {
                return self.queueOverviewTook(root, folder: read.folder, QueueOverviewRepo(), paused: "", fixes: [])
            }
            // What only cortlandd knows of its items, as queue_list has it.
            var live: [String: QueueTimelineLive] = [:]
            for it in read.items where !it.task.isEmpty && it.state != .done && it.state != .dropped {
                live[it.id] = self.queueTimelineLive(root, it)
            }
            let known = self.tasks, cache = self.queueBG()
            self.inBackground({ [live] () -> (repo: QueueOverviewRepo, paused: String, fixes: [(fix: QueueFixWatch, gone: Bool)]) in
                var q = QueueOverviewIn()
                q.items = read.items
                q.errors = read.errors
                q.facts = seen.facts
                q.nowMs = QI.nowMs()
                q.step = { it in
                    let records = Queue.timelineRecords(qdir, it, items: read.items, known: known, deep: false)
                    return Queue.timeline(it, records: records, live: live[it.id] ?? QueueTimelineLive())["now"]?.objectValue ?? [:]
                }
                q.pr = { url in
                    let key = QI.prKey(root, url)
                    let pr = cache.locked { Queue.withReruns(cache.prs[key] ?? QueueRemotePr(), cache.reruns[key] ?? [:]) }
                    if pr.state.isEmpty { return [:] }
                    var o: [String: JSONValue] = ["url": .string(url), "number": .number(Double(pr.number)), "state": .string(pr.state)]
                    if !pr.checks.isEmpty { o["checks"] = .string(pr.checks) }
                    if pr.at > 0 { o["checked_at"] = .string(Queue.now(at: Date(timeIntervalSince1970: Double(pr.at) / 1000))) }
                    return o
                }
                return (Queue.overviewRepo(qdir, q), Queue.loadRunner(qdir).paused, Self.queueFixesStarted(qdir, read.items))
            }) { [weak self] got in
                self?.queueOverviewTook(root, folder: .there, got.repo, paused: got.paused, fixes: got.fixes)
            }
        }
        // From before it's read, so nothing between the two is missed.
        guard queueSeen[root]?.watch == nil else { return }
        let inbox = background
        queueSeen[root]?.watch = QueueFolderWatch(root: root) { [weak self] queue, refs in
            inbox.deliver {
                guard let self, self.queueSeen[root] != nil else { return }
                if queue { self.queueOverviewTouch(root, tell: true) }
                if refs { self.queueOverviewLook(root) }  // a branch moved: something may be merged
            }
        }
    }

    /// A repository was read: kept, and on the list or off it.
    private func queueOverviewTook(_ root: String, folder: QueueFolder, _ repo: QueueOverviewRepo, paused: String,
                                   fixes: [(fix: QueueFixWatch, gone: Bool)]) {
        guard !handedOff, var seen = queueSeen[root] else { return }
        let was = seen
        seen.reading = false
        seen.tell = false
        seen.unreadable = folder == .unreadable
        seen.paused = paused
        seen.entry = repo.open ? repo.json : [:]
        var saved: Result<Void, QueueError> = .success(())
        if repo.open {
            seen.listed = true
            saved = queueRootStore.set(root: root, daemon: config.socketPath, facts: seen.facts)
        } else if !seen.unreadable && repo.unknown.isEmpty && repo.json["errors"] == nil {
            // Not while something there can't be read, or accepted work is
            // still to be looked at: it may be open.
            seen.listed = false
            saved = queueRootStore.set(root: root, daemon: config.socketPath, facts: nil)
        }
        if case .failure(let e) = saved { DaemonLog.write("queue \(root): the list of open queues wasn't saved: \(e.message)") }
        queueSeen[root] = seen
        // What was kept of accepted work may be from before a branch moved, or
        // from a cortlandd that kept less of it: looked at once.
        if !repo.unknown.isEmpty || (seen.lookedMs == 0 && seen.entry["ready"] != nil) { queueOverviewLook(root) }
        // An open PR nobody watches yet.
        let watch = queuePrWatches[root] ?? QueuePrWatch()
        if seen.entry["prs"] != nil && !watch.working && watch.nextMs == 0 { queuePrWatchSoon(root) }
        // Its fixes' agents and commits, which a queue in use watches itself.
        let moved = queueRunners[root] == nil && queueKeepFixes(root, seen.listed ? fixes : [])
        if !seen.listed && !seen.dirty && queueSeen[root]?.looking != true { queueSeen[root] = nil }
        if moved || (was.tell && (seen.entry != was.entry || seen.listed != was.listed)) {
            pushStateEvent(["kind": .string("queue"), "root": .string(root)])
        }
        queueOverviewReadDue()
        queueOverviewAnswer()
    }

    /// What git and GitHub know of its accepted work may have changed: looked
    /// at in the background, without the network, and kept.
    func queueOverviewLook(_ root: String) {
        guard queueEnabled, !handedOff, let seen = queueSeen[root] else { return }
        if seen.looking {
            queueSeen[root]?.lookAgain = true
            return
        }
        queueSeen[root]?.looking = true
        queueSeen[root]?.lookedMs = QI.nowMs()
        let cache = queueBG()
        inBackground({ Self.queueOverviewFacts(root, was: seen.facts, cache: cache) }) { [weak self] found in
            guard let self, !self.handedOff, let seen = self.queueSeen[root] else { return }
            self.queueSeen[root]?.looking = false
            self.queueSeen[root]?.lookAgain = false
            if let found, found != seen.facts {
                self.queueSeen[root]?.facts = found
                self.queueOverviewTouch(root, tell: true)
            }
            if seen.lookAgain {
                self.queueOverviewLook(root)
            } else if let now = self.queueSeen[root], !now.listed, !now.dirty, !now.reading {
                self.queueSeen[root] = nil
            }
            self.queueOverviewAnswer()
        }
    }

    /// When origin and GitHub last both answered about a PR (0: never), and
    /// whether what they said still holds, as on its card. Nobody is asked.
    private static func queuePrSeen(_ root: String, _ url: String, cache: IntegrationCache) -> (at: Int64, ok: Bool, fresh: Bool) {
        let (pr, heads) = cache.locked { (cache.prs[QI.prKey(root, url)] ?? QueueRemotePr(), cache.heads[root] ?? QueueRemoteHeads()) }
        let at = min(pr.okAt, heads.okAt)
        let ok = pr.ok && heads.ok
        return (at, ok, ok && QI.nowMs() - at <= Queue.prFreshMs)
    }

    private static func factUrl(_ fact: JSONValue) -> String {
        fact.objectValue?["pr"]?.objectValue?["url"]?.stringValue ?? ""
    }

    /// After a round of asking about its PRs: when they answered is kept, so a
    /// status nobody can check later says how old it really is.
    func queueOverviewSeen(_ root: String) {
        guard !handedOff, let seen = queueSeen[root], seen.listed else { return }
        var facts = seen.facts
        for (unit, v) in facts where v.objectValue?["at"] != nil {
            let answered = Self.queuePrSeen(root, Self.factUrl(v), cache: integration)
            guard answered.fresh, var f = v.objectValue else { continue }
            f["at"] = .string(Queue.now(at: Date(timeIntervalSince1970: Double(answered.at) / 1000)))
            facts[unit] = .object(f)
        }
        guard facts != seen.facts else { return }
        queueSeen[root]?.facts = facts
        if case .failure(let e) = queueRootStore.set(root: root, daemon: config.socketPath, facts: facts) {
            DaemonLog.write("queue \(root): the list of open queues wasn't saved: \(e.message)")
        }
    }

    /// What was said of a PR too long ago (this Mac slept, or cortlandd was
    /// just started) doesn't hold any more: looked at again, once.
    private func queueOverviewExpire() {
        for (root, seen) in queueSeen where seen.listed && !seen.looking {
            let over = seen.facts.values.contains { v in
                // Nobody asks about work with no PR, or one that's closed.
                guard let f = v.objectValue, f["view"] != nil, let pr = f["pr"]?.objectValue,
                      ["", "OPEN"].contains(pr["state"]?.stringValue ?? "") else { return false }
                let answered = Self.queuePrSeen(root, Self.factUrl(v), cache: integration)
                return seen.lookedMs == 0 || (answered.ok && !answered.fresh && seen.lookedMs <= answered.at + Queue.prFreshMs)
            }
            if over { queueOverviewLook(root) }
            queueFixWatchNext(root)  // it stops while the queue is off
        }
    }

    /// Each unit's Queue.overviewFact, by id; nil when git or the queue can't
    /// be read. `was`: what they were, which is kept of a PR nobody can ask about.
    private static func queueOverviewFacts(_ root: String, was: QueueRootStore.Facts,
                                           cache: IntegrationCache) -> QueueRootStore.Facts? {
        let qdir = Queue.queueDir(root)
        guard QueueFolder.at(qdir) == .there else { return nil }
        let items = Queue.loadItems(qdir)
        let units = Queue.overviewUnits(qdir, items).filter { !$0.prUrl.isEmpty || ($0.ready.ready && !$0.ready.dismissed) }
        if units.isEmpty { return [:] }
        let def = QI.defaultBranch(root)
        let refs = QI.loadRefs(root)
        if refs.names.isEmpty { return nil }
        var views: [String: [String: JSONValue]] = [:]
        for v in QI.integrationViews(root, items: items, def: def, refs: refs, cache: cache, only: "", refresh: false, next: nil) {
            views[v["unit"]?.stringValue ?? ""] = v
        }
        var facts: QueueRootStore.Facts = [:]
        for u in units {
            let here = refs.local(u.ready.branch)
            let merged = here && QI.merged(root, u.ready.branch, def)
            // As queue_list: a loose item whose branch is merged or deleted has no card.
            facts[u.id] = .object(Queue.overviewFact(u, view: views[u.id] ?? [:], merged: merged,
                                                     settled: u.loose && u.ready.ready && (!here || merged),
                                                     was: was[u.id]?.objectValue ?? [:],
                                                     seenMs: u.prUrl.isEmpty ? 0 : queuePrSeen(root, u.prUrl, cache: cache).at))
        }
        return facts
    }

    // MARK: - queue_overview

    func queueOverview(_ client: ControlClient) {
        queueOverviewLoad()
        queueOverviewExpire()
        let listed = queueSeen.filter { $0.value.listed }.map(\.key)
        queueOverviewAsked += 1
        let ask = queueOverviewAsked
        queueOverviewWaiting[ask] = (client, false)
        // Nothing says so when a folder goes, or can be read again.
        inBackground({ listed.map { ($0, QueueFolder.at($0)) } }) { [weak self] folders in
            guard let self else { return }
            for (root, folder) in folders {
                guard let seen = self.queueSeen[root], folder == .gone || (folder == .there && seen.unreadable) else { continue }
                self.queueOverviewTouch(root, tell: true)
            }
            self.queueOverviewReadDue()  // what's due isn't waited for
            self.queueOverviewWaiting[ask]?.looked = true
            self.queueOverviewAnswer()
        }
        queueAfter(Self.queueOverviewWaitMs) { [weak self] in
            guard let self, let waiting = self.queueOverviewWaiting.removeValue(forKey: ask) else { return }
            if !waiting.client.closed { self.replyControl(waiting.client, ipcOk(self.queueOverviewNow())) }
        }
    }

    /// Answers those who asked, once nothing is still being read.
    private func queueOverviewAnswer() {
        if queueOverviewWaiting.isEmpty || queueSeen.values.contains(where: { $0.dirty || $0.reading || $0.looking }) { return }
        for (ask, waiting) in queueOverviewWaiting where waiting.looked {
            queueOverviewWaiting[ask] = nil
            if !waiting.client.closed { replyControl(waiting.client, ipcOk(queueOverviewNow())) }
        }
    }

    private func queueOverviewNow() -> [String: JSONValue] {
        func name(_ root: String) -> String { (root as NSString).lastPathComponent }
        let roots = queueSeen.filter { $0.value.listed && !$0.value.entry.isEmpty }.map(\.key).sorted {
            let by = name($0).caseInsensitiveCompare(name($1))
            return by == .orderedSame ? $0 < $1 : by == .orderedAscending
        }
        let labels = Queue.repoLabels(roots)
        var needs = 0
        var repos: [JSONValue] = []
        for root in roots {
            guard let seen = queueSeen[root] else { continue }
            var o = seen.entry
            needs += o["needs_you"]?.intValue ?? 0
            o["root"] = .string(root)
            o["name"] = .string(name(root))
            o["label"] = .string(labels[root] ?? name(root))
            // Only a queue in use has a runner that's on.
            let run = queueRunners[root]
            var runner: [String: JSONValue] = ["running": .bool(run?.on ?? false)]
            if let why = run?.why, !why.isEmpty { runner["why"] = .string(why) }
            let paused = run?.paused ?? seen.paused
            if !paused.isEmpty { runner["paused_why"] = .string(paused) }
            o["runner"] = .object(runner)
            // Its push at work, and a fix's open pane, as queue_list has them.
            for k in ["prs", "ready"] {
                guard let units = o[k]?.arrayValue else { continue }
                o[k] = .array(units.map { v in
                    guard var p = v.objectValue, let view = p["integration"]?.objectValue else { return v }
                    p["integration"] = .object(withPublish(root, view))
                    return .object(p)
                })
            }
            repos.append(.object(o))
        }
        return ["repos": .array(repos), "needs_you": .number(Double(needs)),
                "gh": .bool(!BGProcess.ghPath(checkEnvironment()).isEmpty)]
    }
}
