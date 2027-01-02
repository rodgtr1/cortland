import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import TOMLKit

// The queue's runner, phase 2 (docs/queue.md in the Linux repository, "The
// runner" and "Resume"; tools/daemon/daemonqueue_runner.cpp there): one per
// repository, on or off as you say (queue start | stop), kept across restarts
// in runner.json and handed to a newer cortlandd (`--takeover`) in the
// handoff's `queue` slot. It starts ready items in panel order, at most
// [queue] max_running at once, each on its own branch queue/<id>-<slug> and
// worktree, after the trust gate. With [sandbox] enabled, a worker runs in its
// worktree's sandbox unless its item says sandbox: false. It's a headless worker of cortlandd's:
// the window lists it in the Agents inbox, Keep as tab opens it. Starts wait
// for a window, as on Linux.
//
// A report goes to review (checks and the agent review are phase 3,
// DaemonQueueChecks.swift and DaemonQueueReview.swift); a question goes to
// the item's lead first (phase 4, DaemonQueueLead.swift).

/// `[queue]`'s keys the runner reads, as Linux's Config has them.
struct QueueSettings {
    var maxRunning = 2
    var worker = "claude"
    var timeout = "3h"
    var idleTimeout = "15m"
    var autoResume = 2
    /// `[queue] reviewer`: the reviewer's command for every item ("": the default).
    var reviewer = ""
    /// `[queue] review`: suggest | send_back | accept | off.
    var review = "suggest"
    var maxReviewRounds = 2
    /// `[queue] followups = "ready"`: a follow_ups verdict's fix items start ready.
    var followupsReady = false
    /// `[queue] lead_timeout`: how long the lead has to answer a question, or decide a verdict.
    var leadTimeout = "10m"
    /// `[queue] retain_days`: how long finished runs are kept; 0 is forever, as
    /// it is until config.toml has been read, since what's removed is gone.
    var retainDays = 0

    init() {}

    init(table: TOMLTable) {
        if let n = table["max_running"]?.int { maxRunning = min(max(n, 1), 16) }
        if let w = table["worker"]?.string { worker = w }
        if let t = Self.span(table["timeout"]) { timeout = t }
        if let t = Self.span(table["idle_timeout"]) { idleTimeout = t }
        if let n = table["auto_resume"]?.int { autoResume = min(max(n, 0), 20) }
        if let r = table["reviewer"]?.string { reviewer = r }
        if let r = table["review"]?.string { review = r }
        if let n = table["max_review_rounds"]?.int { maxReviewRounds = min(max(n, 0), 20) }
        if let f = table["followups"]?.string { followupsReady = f == "ready" }
        if let t = Self.span(table["lead_timeout"]) { leadTimeout = t }
        // Not a whole number: keep everything, rather than the default.
        if let d = table["retain_days"] { retainDays = min(max(d.int ?? 0, 0), 36500) } else { retainDays = 14 }
    }

    /// A span as text: "3h", or a bare number of seconds.
    private static func span(_ value: (any TOMLValueConvertible)?) -> String? {
        guard let value else { return nil }
        if let s = value.string { return s }
        if let n = value.int { return n == 0 ? "0" : "\(n)s" }
        if let b = value.bool { return b ? nil : "off" }
        return nil
    }
}

struct QueueCheckRun {
    var generation = 0
    var reported = ""
    var trigger = ""
    /// The branch's commit as they were asked for; empty until it's known.
    var commit = ""
}

/// An item's latest report while it's looked at for uncommitted changes.
struct QueueReportLook {
    var task = ""
    var worker = ""
    var report = ""
    var claims: [String: JSONValue] = [:]
    /// How many reports came during this look.
    var count = 0
    /// Who waits to hear whether it was saved.
    var done: [(String) -> Void] = []
}

struct QueueBaselineRun {
    var generation = 0
    var dir = ""
    var pane = ""
}

/// One repository's runner, in cortlandd's memory.
final class QueueRunner {
    let root: String
    var on = false
    /// Why a usage limit paused it; empty when it didn't.
    var paused = ""
    /// Why nothing starts now, for queue status.
    var why = ""
    /// runner.json was read (or the handoff said).
    var restored = false
    /// What an earlier cortlandd left was looked at.
    var recovered = false
    /// When its finished runs were last pruned (now()).
    var prunedAt: Int?
    var ticking = false
    var tickAgain = false
    /// Items being started: their slot is held, and they're not picked again.
    var starting: Set<String> = []
    /// Items whose worker is being resumed.
    var resuming: Set<String> = []
    /// Items whose gone worker is being looked at.
    var workerGoing: Set<String> = []
    /// Items whose worker's pane this cortlandd has seen.
    var workerSeen: Set<String> = []
    /// Gone workers waiting for a window to resume in: item → why it went.
    var resumeWaiting: [String: String] = [:]
    /// Idle clocks, by worker id.
    var idle: [String: QueueIdleClock] = [:]

    // Checks (DaemonQueueChecks.swift).
    /// Reports being looked at for uncommitted changes.
    var committing: [String: QueueReportLook] = [:]
    /// Reports per item, this cortlandd: a review's snapshot from before one is stale.
    var reports: [String: Int] = [:]
    /// Items whose checks wait for a permit or run.
    var checking: Set<String> = []
    /// The checks asked for, by item: which generation, for which report, and why.
    var checkRuns: [String: QueueCheckRun] = [:]
    var checkGeneration = 0
    /// Why the next checks of an item run: "recheck" or "update" (you asked).
    var checkTrigger: [String: String] = [:]
    /// Checks held for a window to run them in: item → trigger.
    var windowWaiting: [String: String] = [:]
    /// Base comparisons under way, by item.
    var baselines: [String: QueueBaselineRun] = [:]
    /// Updates onto the base under way.
    var updating: Set<String> = []

    // The reviewer (DaemonQueueReview.swift).
    /// Reviews whose snapshot is being taken.
    var reviewStarting: Set<String> = []
    /// Verdicts being checked against the worktree.
    var verdicts: Set<String> = []
    /// Reviewers reminded once of their verdict, by worker id.
    var reviewNudged: Set<String> = []

    // Publishing (DaemonPublish.swift, DaemonIntegration.swift).
    /// Open PR / Update PR under way, or failed with nobody left to tell, by unit.
    var publishes: [String: QueuePublishRun] = [:]
    /// Each unit's integration status as the last queue_list read it.
    var viewStatus: [String: String] = [:]
    /// Fixes being started, by unit (DaemonStartFix.swift).
    var fixStarting: Set<String> = []
    /// Merge checks under way, by unit (DaemonCandidate.swift).
    var candidates: [String: QueueCandidateRun] = [:]

    init(root: String) { self.root = root }
}

extension DaemonServer {
    static let queueClockMs = 5000
    /// A worker whose pane never showed up within this of its start is gone.
    static let queueNeverOpenedMs: Int64 = 60_000

    // MARK: - The runner's state

    /// The repository a queue task's lead names ("queue:<root>"); empty for any other.
    func queueRootOf(_ lead: String?) -> String {
        guard let lead, lead.hasPrefix(TaskBoard.queueLeadPrefix) else { return "" }
        return String(lead.dropFirst(TaskBoard.queueLeadPrefix.count))
    }

    /// Which runners this cortlandd started, beside config.toml (as queue-trust.json).
    var queueRunnerStore: QueueRunnerStore {
        let config = loadedConfigPath ?? ""
        guard !config.isEmpty else { return QueueRunnerStore() }
        return QueueRunnerStore(path: ((config as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("queue-runners.json"))
    }

    func queueRunner(_ root: String) -> QueueRunner {
        if let r = queueRunners[root] { return r }
        let r = QueueRunner(root: root)
        queueRunners[root] = r
        return r
    }

    /// The runner's state from runner.json, once: on only if this cortlandd
    /// (its socket) is the one you started it on.
    func queueRestoreRunner(_ root: String) {
        let run = queueRunner(root)
        guard !run.restored else { return }
        run.restored = true
        let was = Queue.loadRunner(Queue.queueDir(root))
        run.paused = was.paused
        run.on = was.on && queueRunnerStore.isStarted(root: root, daemon: config.socketPath)
        if run.on { DaemonLog.write("queue \(root): its runner was on when Cortland stopped: it goes on") }
    }

    func queueSaveRunner(_ root: String) {
        let run = queueRunner(root)
        if case .failure(let e) = Queue.saveRunner(Queue.queueDir(root), QueueRunnerState(on: run.on, paused: run.paused)) {
            DaemonLog.write("queue \(root): the runner's state wasn't saved: \(e.message)")
        }
        if case .failure(let e) = queueRunnerStore.setStarted(root: root, daemon: config.socketPath, on: run.on) {
            DaemonLog.write("queue \(root): the runner's state wasn't saved: \(e.message)")
        }
    }

    /// A repository's queue is looked after from now on: its runner's state
    /// restored, the clock going, and, the first time, what an earlier
    /// cortlandd left (workers gone with it) looked at before a tick.
    func queueWatch(_ root: String) {
        guard queueEnabled else { return }
        queueRestoreRunner(root)
        queueStartClock()
        queuePrune(root)
        let run = queueRunner(root)
        guard !run.recovered else { return }
        run.recovered = true
        queueLeadsChanged(root)
        checksLater.append { [weak self] in
            guard let self else { return }
            self.queueRecoverChecks(root)
            self.queueSweepGoneWorkers(root)
            // A reviewer still starting when Cortland stopped starts now.
            for it in Queue.loadItems(Queue.queueDir(root)) where Queue.reviewing(it) && !Queue.reviewerStarted(it) {
                let pendingMs = Queue.time(it.reviewPending).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
                if pendingMs < self.queueSinceMs && !run.reviewStarting.contains(it.id) { self.queueStartReview(root, it.id) }
            }
            self.queueSweepGoneReviewers(root)
            // A question or verdict a lead got before this cortlandd, whose pane is gone: yours.
            self.queueRecoverLeadQuestions(root)
            self.queueWatchFixes(root)
            self.queueTick(root)
        }
    }

    /// Removes finished runs older than `[queue] retain_days` (Queue.pruneQueue),
    /// off the loop, at most once an hour per repository.
    func queuePrune(_ root: String) {
        guard queueEnabled, queueSettings.retainDays > 0 else { return }
        let run = queueRunner(root)
        guard Queue.pruneDue(last: run.prunedAt, now: now()) else { return }
        run.prunedAt = now()
        // After the request that brought us here: it may add an item that names an old one.
        checksLater.append { [weak self] in
            guard let self, self.queueEnabled, self.queueSettings.retainDays > 0 else { return }
            let days = self.queueSettings.retainDays
            self.inBackground({
                var errors: [String] = []
                let gone = Queue.pruneQueue(Queue.queueDir(root), now: Date(), retainDays: days, errors: &errors)
                return (gone, errors)
            }) { [weak self] (gone: QueuePrunable, errors: [String]) in
                for e in errors { DaemonLog.write("queue \(root): retention: \(e)") }
                guard let self, !gone.items.isEmpty else { return }
                DaemonLog.write("queue \(root): removed \(gone.items.count) finished item(s) older than \(days) days "
                    + "(\(gone.items.joined(separator: " ")))"
                    + (gone.stacks.isEmpty ? "" : ", stacks \(gone.stacks.joined(separator: " "))"))
                self.queueChanged(root)
            }
        }
    }

    /// At start (and after a takeover): the repositories with an open queue
    /// task, and those whose runner you started on this cortlandd.
    func queueLoadRoots() {
        guard queueEnabled else { return }
        queueOverviewLoad()
        var roots: [String] = []
        for t in tasks.values where !t.done && !t.queueRoot.isEmpty && !roots.contains(t.queueRoot) { roots.append(t.queueRoot) }
        for root in queueRunnerStore.roots(daemon: config.socketPath) where !roots.contains(root) { roots.append(root) }
        for root in queueRunners.keys where !roots.contains(root) { roots.append(root) }
        var isDir: ObjCBool = false
        for root in roots where FileManager.default.fileExists(atPath: Queue.queueDir(root), isDirectory: &isDir) && isDir.boolValue {
            queueWatch(root)
        }
    }

    /// The queue changed: windows refresh it, and the public events stream hears.
    func queueChanged(_ root: String, needs: [String: JSONValue]? = nil) {
        var ev: [String: JSONValue] = ["kind": .string("queue"), "root": .string(root)]
        if let needs { ev["needs"] = .object(needs) }
        pushStateEvent(ev)
        publishQueueEvent(root: root, needs: needs)
        queueLeadsChanged(root)
        queueOverviewTouch(root)
        // An open PR's next step goes by its items, its fix and its push too.
        if queueSeen[root]?.entry["prs"] != nil { queueOverviewLook(root) }
    }

    func queueNeedsYou(_ root: String, _ item: QueueItem, pane: String, kind: String = "", reason: String = "") {
        var needs: [String: JSONValue] = [
            "id": .string(item.id), "title": .string(item.title), "state": .string(item.state.rawValue),
            "reason": .string(reason.isEmpty ? item.reason : reason),
            "repo": .string((root as NSString).lastPathComponent),
        ]
        let k = kind.isEmpty ? Queue.blockedKind(item) : kind
        if !k.isEmpty { needs["kind"] = .string(k) }
        if !pane.isEmpty { needs["pane"] = .string(pane) }
        queueChanged(root, needs: needs)
    }

    var queueHasWindow: Bool { windowClient.map { !$0.closed && $0.windowAcked } ?? false }

    /// queue_status's answer.
    func queueStatusJSON(_ root: String) -> [String: JSONValue] {
        let run = queueRunner(root)
        let items = Queue.loadItems(Queue.queueDir(root))
        var counts: [String: JSONValue] = [:]
        for it in items { counts[it.state.rawValue] = .number(Double((counts[it.state.rawValue]?.intValue ?? 0) + 1)) }
        var o: [String: JSONValue] = [
            "root": .string(root),
            "running": .bool(run.on),
            "busy": .number(Double(Queue.slotsHeld(items))),
            "max_running": .number(Double(queueSettings.maxRunning)),
            "counts": .object(counts),
            "has_checks": .bool(queueRepoHasChecks(root)),
            "default_worker": .string(queueSettings.worker),
            "retain_days": .number(Double(queueSettings.retainDays)),
            "sandboxed": .bool(PaneLaunch.canSandbox),
        ]
        if !run.why.isEmpty { o["why"] = .string(run.why) }
        if !run.paused.isEmpty { o["paused_why"] = .string(run.paused) }
        // Open PR on a Stack ready card needs the GitHub CLI.
        o["gh"] = .bool(!BGProcess.ghPath(checkEnvironment()).isEmpty)
        // Open PR and Update PR: who has a branch, who waits for it.
        let refs = refStatus(root)
        if !refs.isEmpty { o["integrating"] = .array(refs) }
        return o
    }

    // MARK: - The clock

    func queueStartClock() {
        if queueClockAt == nil { queueClockAt = now() + Self.queueClockMs }
    }

    /// From handleTimers: the clock's turn, if it's due.
    func queueClockTick() {
        guard let at = queueClockAt, now() >= at else { return }
        queueClockAt = now() + Self.queueClockMs
        queueCheckLimits()
    }

    /// Timeouts, idle workers and gone workers of every runner; the clock
    /// stops when nothing runs.
    func queueCheckLimits() {
        guard queueEnabled else {
            queueClockAt = nil
            return
        }
        var anyRunning = false
        gateLookAtWaits()
        let date = Date()
        for root in Array(queueRunners.keys) {
            queueSweepGoneWorkers(root)
            for var it in Queue.loadItems(Queue.queueDir(root)) {
                // A verdict the lead has: past lead_timeout, or its pane gone, it's yours.
                if Queue.leadHasVerdict(it) {
                    anyRunning = true
                    queueCheckLead(root, &it, now: date)
                }
                guard it.state == .running || it.state == .blocked else { continue }
                anyRunning = true
                // Its worker may be in line for checks now: that isn't running time.
                var timed = it
                if let wait = checkWaits[queueWorkerPane(it)] { Queue.skipCheckWait(&timed, from: wait.since, to: date) }
                let why = Queue.timeoutReason(timed, now: date, defaultTimeout: queueSettings.timeout)
                if !why.isEmpty {
                    queueStopWorker(root, &it, reason: why,
                                    timedOutAfter: Queue.timeoutLimit(it, defaultTimeout: queueSettings.timeout))
                }
                if it.state == .running { queueCheckIdle(root, &it, nowMs: currentEpochMs()) }
                // A question the lead has: past lead_timeout, or its pane gone, it's yours.
                queueCheckLead(root, &it, now: date)
            }
            if !queueRunners[root, default: QueueRunner(root: root)].resumeWaiting.isEmpty { anyRunning = true }
        }
        if !anyRunning { queueClockAt = nil }
    }

    // MARK: - Waiting for a turn to run checks

    /// Takes a pane's wait for heavy checks out of its item's running time,
    /// when it's a queue item's worker.
    func queueSkipCheckWait(_ pane: String, from: Date, to: Date) {
        guard let ref = taskOfWorker(paneId: pane), let t = tasks[ref.id], !t.queueRoot.isEmpty else { return }
        let qdir = Queue.queueDir(t.queueRoot)
        guard case .success(var it) = Queue.loadItem(qdir, queueTaskItem(t)), it.task == t.id,
              it.workerId == t.workers[ref.index].id else { return }
        queueNoteWaited(t.queueRoot, it.id, from: from, to: to)
        let before = it.runningSince
        Queue.skipCheckWait(&it, from: from, to: to)
        if it.runningSince != before { _ = Queue.saveItem(qdir, it) }
    }

    /// The same for a wait still going, up to now, before `it` stops running
    /// (a question, a report): the caller saves it.
    func queueSkipCheckWait(_ it: inout QueueItem) {
        let pane = queueWorkerPane(it)
        guard let wait = checkWaits[pane] else { return }
        let date = Date()
        if let root = tasks[it.task]?.queueRoot { queueNoteWaited(root, it.id, from: wait.since, to: date) }
        Queue.skipCheckWait(&it, from: wait.since, to: date)
        checkWaits[pane] = CheckWait(since: date, seen: date)
    }

    /// Kept for the item's timeline, where it isn't the worker's time.
    private func queueNoteWaited(_ root: String, _ id: String, from: Date, to: Date) {
        if to.timeIntervalSince(from) >= 1 { queueNoteStep(root, id, "waited", from: from, at: to) }
    }

    /// Something within an item's step, for its timeline. Not once a newer
    /// cortlandd has the queue: it says what happens from then on.
    func queueNoteStep(_ root: String, _ id: String, _ event: String, from: Date? = nil, at: Date = Date(), unknown: Bool = false) {
        if !handedOff { Queue.noteTimelineEvent(Queue.queueDir(root), id, event, from: from, at: at, unknown: unknown) }
    }

    /// Waits so far, saved for the cortlandd taking over.
    func queueSaveCheckWaits() {
        gateLookAtWaits()
        let date = Date()
        for (pane, wait) in checkWaits {
            checkWaits[pane] = CheckWait(since: date, seen: date)
            queueSkipCheckWait(pane, from: wait.since, to: date)
        }
    }

    // MARK: - Ticks

    /// config.toml changed: every runner that's on picks again, as max_running may be new.
    func queueConfigChanged() {
        queueRunners.keys.forEach(queueLeadsChanged)
        guard queueEnabled else { return }
        queueOverviewLoad()
        for (root, run) in queueRunners where run.on { queueTick(root) }
    }

    /// A window attached: what waited for one (starts, resumes) goes on.
    func queueWindowAttached() {
        guard queueEnabled else { return }
        // Back at a window: open PRs not asked about lately are (DaemonIntegration.swift).
        defer { queuePrWatchAll() }
        guard !queueRunners.isEmpty else { return }
        queueStartClock()
        queueCheckLimits()
        queueRunHeldChecks()
        for root in Array(queueRunners.keys) {
            queueSweepGoneReviewers(root)
            queueTick(root)
        }
    }

    /// What git says for a tick: the default branch, each local branch's
    /// commit, and the branches merged into the default one.
    struct QueueGitFacts {
        var defaultBranch = ""
        var tips: [String: String] = [:]
        var merged: Set<String> = []
    }

    func queueGitFacts(_ root: String, then done: @escaping (QueueGitFacts) -> Void) {
        var facts = QueueGitFacts()
        runGitAsync(arguments: ["for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads"],
                    currentDirectory: root) { [weak self] refs in
            guard let self else { return }
            for line in refs.stdout.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                if parts.count == 2 { facts.tips[parts[0]] = parts[1] }
            }
            self.runGitAsync(arguments: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], currentDirectory: root) {
                [weak self] origin in
                guard let self else { return }
                self.runGitAsync(arguments: ["symbolic-ref", "--short", "HEAD"], currentDirectory: root) { [weak self] head in
                    guard let self else { return }
                    let o = origin.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    if origin.succeeded, o.hasPrefix("origin/"), facts.tips[String(o.dropFirst(7))] != nil {
                        facts.defaultBranch = String(o.dropFirst(7))
                    } else if facts.tips["main"] != nil {
                        facts.defaultBranch = "main"
                    } else if facts.tips["master"] != nil {
                        facts.defaultBranch = "master"
                    } else if head.succeeded {
                        facts.defaultBranch = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    guard !facts.defaultBranch.isEmpty else { return done(facts) }
                    self.runGitAsync(arguments: ["for-each-ref", "--merged", "refs/heads/" + facts.defaultBranch,
                                                 "--format=%(refname:short)", "refs/heads"], currentDirectory: root) { merged in
                        facts.merged = Set(merged.stdout.split(separator: "\n").map(String.init))
                        done(facts)
                    }
                }
            }
        }
    }

    /// Picks the next ready item and starts it, if the runner is on, a slot is
    /// free and a window is open.
    func queueTick(_ root: String) {
        guard queueEnabled else { return }
        queuePrune(root)
        let run = queueRunner(root)
        guard run.on else { return }
        if run.ticking {
            run.tickAgain = true
            return
        }
        run.ticking = true
        run.tickAgain = false
        queueGitFacts(root) { [weak self] facts in
            guard let self else { return }
            guard run.on, !facts.defaultBranch.isEmpty else {
                run.ticking = false
                if run.on {
                    let whyBefore = run.why
                    run.why = "Can't tell this repository's default branch"
                    if run.why != whyBefore { self.queueChanged(root) }
                }
                if run.tickAgain { self.queueTick(root) }
                return
            }
            let qdir = Queue.queueDir(root)
            var items = Queue.loadItems(qdir)
            for i in items.indices where run.starting.contains(items[i].id) { items[i].state = .running }
            let def = facts.defaultBranch
            let maxRunning = self.queueSettings.maxRunning
            func pick(_ landed: @escaping (QueueItem) -> Queue.Landing) -> QueuePick {
                Queue.pickNext(items, maxRunning: maxRunning, isMerged: { facts.merged.contains($0) }, defaultBranch: def,
                               landed: landed, tip: { facts.tips[$0] ?? "" })
            }
            // after_mode: merged waits for the accepted commit in the default
            // branch, by ancestry or by its PR's squash or rebase merge
            // (QI.landedCheck): git and what's known of GitHub, off the loop.
            if !items.contains(where: Queue.waitsForMerge) {
                return self.queueTickPicked(root, run: run, items: items, facts: facts, pick: pick { _ in Queue.Landing() })
            }
            let cache = self.queueBG()
            let next = IntegrationLookups()
            let target = facts.tips[def] ?? ""
            self.inBackground({
                pick(QI.landedCheck(root, items: items, def: def, target: target, cache: cache, refresh: false, next: next))
            }) { [weak self] picked in
                guard let self else { return }
                self.queueTickPicked(root, run: run, items: items, facts: facts, pick: picked)
                self.queueIntegrationLookUp(root, next)
            }
        }
    }

    private func queueTickPicked(_ root: String, run: QueueRunner, items: [QueueItem], facts: QueueGitFacts, pick: QueuePick) {
        run.ticking = false
        guard run.on else { return }
        let whyBefore = run.why
        defer {
            if run.why != whyBefore { queueChanged(root) }
            if run.tickAgain { queueTick(root) }
        }
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard !pick.id.isEmpty, let item = byId[pick.id] else {
            if run.starting.isEmpty {
                run.why = pick.waiting.map { "\($0.key) \($0.value)" }.sorted().joined(separator: "; ")
            }
            return
        }
        guard queueHasWindow else {
            run.why = "No Cortland window is open: queue workers show in a window's Agents inbox, so nothing starts "
                + "until one is"
            return
        }
        let deps = item.after.compactMap { byId[$0] }
        let branch = Queue.branchFor(item, taken: { facts.tips[$0] != nil })
        queueStart(root, item: item, base: pick.base, branch: branch, deps: deps)
        run.tickAgain = true
    }

    // MARK: - Starting an item

    /// The item as it was picked: still ready, after the same items.
    private func queueStillPicked(_ qdir: String, _ item: QueueItem) -> Bool {
        guard case .success(let now) = Queue.loadItem(qdir, item.id) else { return false }
        return now.state == .ready && now.after == item.after && now.afterMode == item.afterMode
    }

    func queueStart(_ root: String, item picked: QueueItem, base: QueueBase, branch: String, deps: [QueueItem]) {
        let run = queueRunner(root)
        let qdir = Queue.queueDir(root)
        guard case .success(var item) = Queue.loadItem(qdir, picked.id), queueStillPicked(qdir, picked) else { return }
        // The trust gate at the launch boundary: what widens how it runs must
        // be what you approved (it may have come with a pull, or been edited).
        let refused = Queue.holdUntrusted(&item, store: queueTrustStore, root: root)
        if !refused.isEmpty {
            run.why = "\(item.id) couldn't start: \(refused)"
            _ = Queue.saveItem(qdir, item)
            DaemonLog.write("queue \(root): \(item.id) couldn't start: \(refused)")
            queueChanged(root)
            return
        }
        run.starting.insert(item.id)
        DaemonLog.write("queue \(root): starting \(item.id) on \(branch) from \(base.branch) at \(base.commit.prefix(12))")

        runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], currentDirectory: root) {
            [weak self] exists in
            guard let self else { return }
            let made = !exists.succeeded
            let create: [String] = made ? ["branch", branch, base.commit] : ["merge-base", base.branch, branch]
            self.runGitAsync(arguments: create, currentDirectory: root, isMutatingWorktree: made) { [weak self] res in
                guard let self else { return }
                guard res.succeeded else {
                    let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    return self.queueCouldntStart(root, id: item.id, branch: branch, made: false, at: "",
                                                  why: made ? "git branch failed: \(err)" : "git merge-base failed: \(err)")
                }
                self.runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", made ? "\(branch)^{commit}" : res.stdout
                    .trimmingCharacters(in: .whitespacesAndNewlines)], currentDirectory: root) { [weak self] pinned in
                    guard let self else { return }
                    let baseCommit = pinned.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.queueWorkerIdentity(root, sandboxed: item.sandbox) { [weak self] identity in
                        self?.queueLaunch(root, item: item, base: base, branch: branch, deps: deps, made: made,
                                          baseCommit: baseCommit, identity: identity)
                    }
                }
            }
        }
    }

    private func queueLaunch(_ root: String, item: QueueItem, base: QueueBase, branch: String, deps: [QueueItem],
                             made: Bool, baseCommit: String, identity: [String]) {
        let qdir = Queue.queueDir(root)
        func giveUp(_ why: String) {
            queueCouldntStart(root, id: item.id, branch: branch, made: made, at: baseCommit, why: why)
        }
        // Dropped, held or edited while its branch was made: not started.
        guard queueStillPicked(qdir, item) else {
            return giveUp("\(item.id) changed while it was starting")
        }
        let argv = Queue.workerArgv(item, fallback: queueSettings.worker)
        guard !argv.isEmpty else { return giveUp("no worker command (set worker: or [queue] worker)") }

        ensureWorktreeAsync(forBranch: branch, directory: root, agentBranch: true) { [weak self] result in
            guard let self else { return }
            let worktree: String
            switch result {
            case .failure(let e): return giveUp("its worktree couldn't be made: \(WorktreeCore.errorMessage(e))")
            case .success(let path): worktree = path
            }
            guard self.queueStillPicked(qdir, item) else { return giveUp("\(item.id) changed while it was starting") }
            guard self.queueHasWindow else { return giveUp("the Cortland window closed while it was starting") }
            // A Claude that can't log in isn't started: it would only say so.
            // Asked of its worktree, whose sandbox profile it would get.
            if self.queueLacksLogin(worktree, item, sandboxed: item.sandbox) {
                var blocked = item
                blocked.state = .blocked
                blocked.reason = Queue.loginStartReason
                _ = Queue.saveItem(qdir, blocked)
                self.queueNeedsYou(root, blocked, pane: "")
                return giveUp(Queue.loginStartReason)  // removes what this launch made
            }

            var planned = item
            planned.branch = branch
            planned.base = base.branch
            planned.baseCommit = baseCommit
            let handoffs = deps.map { d in
                QueueHandoff(id: d.id, title: d.title, branch: d.branch, file: Queue.itemPath(qdir, d.id),
                             report: (try? String(contentsOfFile: Queue.reportPath(qdir, d.id), encoding: .utf8)) ?? "")
            }
            // The item's task, led by the queue.
            let dir = TaskBoard.tasksDirectory(repositoryRoot: root, directory: root)
            var task: TaskBoard.Task?
            var lastError = "couldn't create its task"
            for _ in 0..<5 where task == nil {
                guard let id = TaskBoard.newID(taken: { id in
                    self.tasks[id] != nil || FileManager.default.fileExists(atPath: dir.appendingPathComponent(id + ".md").path)
                }) else { break }
                let file = dir.appendingPathComponent(id + ".md")
                var t = TaskBoard.Task(id: id, title: String("Queue \(item.id): \(item.title)".prefix(80)),
                                       request: Queue.taskRequest(planned, deps: handoffs), leadPane: TaskBoard.queueLead,
                                       file: file.path, created: Date())
                t.queueItem = item.id
                t.queueRoot = root
                switch TaskBoard.createNew(at: file, contents: TaskBoard.render(t)) {
                case .success: task = t
                case .failure(let e): lastError = e.message
                }
            }
            guard var task else { return giveUp(lastError) }
            // Its evidence folder, made as its run starts; a retry keeps what's there.
            let evidence = Queue.evidenceDir(qdir, item.id)
            try? FileManager.default.createDirectory(atPath: evidence, withIntermediateDirectories: true)
            self.tasks[task.id] = task
            self.pushTaskChange(changed: task)

            let spawned = self.queueSpawnWorker(root, task: &task, item: planned, argv: argv, brief: true,
                                                worktree: worktree, branch: branch, evidence: evidence, identity: identity,
                                                sandboxed: item.sandbox)
            guard case .success(let pane) = spawned else {
                if case .failure(let e) = spawned {
                    task.done = true
                    self.tasks[task.id] = task
                    self.logToTask(task.id, from: "Cortland", to: "", kind: "done",
                                   text: "The worker couldn't start: \(e.message)")
                    giveUp(e.message)
                }
                return
            }
            let run = self.queueRunner(root)
            run.starting.remove(item.id)
            guard case .success(var fresh) = Queue.loadItem(qdir, item.id), fresh.state == .ready else {
                // Dropped (or changed by hand) as it started.
                self.queueEndRun(root, taskId: task.id, workerId: task.workers.last?.id ?? "", id: item.id, state: "dropped")
                return
            }
            fresh.task = task.id
            fresh.workerId = task.workers.last?.id ?? ""
            fresh.branch = branch
            fresh.base = base.branch
            fresh.baseCommit = baseCommit
            fresh.worktree = worktree
            fresh.ranSandboxed = self.findSession(paneId: pane)?.sandbox != nil ? "true" : "false"
            Queue.apply(&fresh, .start)
            fresh.started = Queue.now()
            _ = Queue.saveItem(qdir, fresh)
            run.why = ""
            run.workerSeen.insert(fresh.id)
            self.queueRecordConversation(pane)
            self.queueWatch(root)
            self.queueStartClock()
            self.queueChanged(root)
            self.queueTick(root)
        }
    }

    /// Couldn't start: back to a draft with why (so the next tick doesn't
    /// pick it again), and what this launch made goes: its worktree, and its
    /// branch if it was made now and is still where it was made.
    func queueCouldntStart(_ root: String, id: String, branch: String, made: Bool, at: String, why: String) {
        DaemonLog.write("queue \(root): \(id) couldn't start: \(why)")
        let qdir = Queue.queueDir(root)
        let run = queueRunner(root)
        run.why = "\(id) couldn't start: \(why)"
        if case .success(var fresh) = Queue.loadItem(qdir, id), fresh.state == .ready {
            fresh.state = .draft
            fresh.reason = "couldn't start: \(why)"
            _ = Queue.saveItem(qdir, fresh)
        }
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            run.starting.remove(id)
            self.queueChanged(root)
            self.queueTick(root)
        }
        guard made, !at.isEmpty else { return finish() }
        removeWorktreeAsync(forBranch: branch, directory: root, force: false) { [weak self] _ in
            guard let self else { return }
            var trustLog = ""
            AgyTrust.forgetGone(log: &trustLog)
            if !trustLog.isEmpty { DaemonLog.write(trustLog) }
            self.runGitAsync(arguments: ["update-ref", "-d", "refs/heads/\(branch)", at], currentDirectory: root,
                             isMutatingWorktree: true) { _ in finish() }
        }
    }

    /// Trusts `worktree` for agy (when `root` is already trusted in agy's
    /// settings.json) before spawning an agy worker, reviewer, or drafter.
    func queueTrustAgyWorktree(root: String, worktree: String, argv: [String]) {
        guard AgyTrust.isAgyCommand(argv), !worktree.isEmpty else { return }
        var log = ""
        AgyTrust.forgetGone(log: &log)
        AgyTrust.trustWorktree(mainCheckout: root, worktree: worktree, log: &log)
        if !log.isEmpty { DaemonLog.write(log) }
    }

    /// Whether `item`'s worker, resumed, runs in the sandbox: as its run
    /// started, whatever the item or `[sandbox]` says now. Its task has that,
    /// not the item file, which may have been edited since; a run from before
    /// the task did has only the item's word.
    private func queueResumesSandboxed(_ root: String, _ item: QueueItem) -> Bool {
        queueTaskOf(root, item.task)?.workers.first { $0.id == item.workerId }?.sandboxed
            ?? Queue.ranSandboxed(item, enabled: sandboxConfig.enabled)
    }

    /// Whether `item`'s worker would be a sandboxed Claude with no login.
    /// `sandboxed`: whether it runs in the sandbox.
    private func queueLacksLogin(_ worktree: String, _ item: QueueItem, sandboxed: Bool) -> Bool {
        guard sandboxed, Queue.isClaude(Queue.workerArgv(item, fallback: queueSettings.worker)) else { return false }
        let home = daemonHomeDirectory()
        let base = windowEnv.isEmpty ? ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" } : windowEnv
        // The profile PaneLaunch picks for a worker starting there.
        let project = ApprovalPolicy.projectRoot(from: worktree, home: home).map { Sandbox.realPath($0) }
        let profile = project.flatMap { sandboxConfig.profile(workspaceRoot: $0, home: home) }
        let keep = sandboxConfig.env + (profile?.env ?? [])
        func name(_ entry: String) -> String { String(entry.prefix { $0 != "=" }) }
        let dropped = Set(Sandbox.environmentToUnset(base.map(name), keep: keep))
        return !Queue.sandboxedClaudeHasLogin(home: home, environment: base.filter { !dropped.contains(name($0)) })
    }

    /// The person's git identity, as GIT_AUTHOR_* and GIT_COMMITTER_*, for a
    /// sandboxed worker, whose git may not be able to read it. Empty for any
    /// other worker, or when git has no name or email.
    private func queueWorkerIdentity(_ root: String, sandboxed: Bool, then: @escaping ([String]) -> Void) {
        guard sandboxed else { return then([]) }
        runGitAsync(arguments: ["config", "user.name"], currentDirectory: root) { [weak self] name in
            guard let self else { return }
            self.runGitAsync(arguments: ["config", "user.email"], currentDirectory: root) { email in
                let (name, email) = (name.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                                     email.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
                guard !name.isEmpty, !email.isEmpty else { return then([]) }
                then(["AUTHOR", "COMMITTER"].flatMap { ["GIT_\($0)_NAME=\(name)", "GIT_\($0)_EMAIL=\(email)"] })
            }
        }
    }

    /// A worker of `task` for `item`, started by cortlandd in its worktree
    /// with no pane (the window lists it), its parent the queue. Returns its
    /// pane id, or why it couldn't start.
    func queueSpawnWorker(_ root: String, task: inout TaskBoard.Task, item: QueueItem, argv baseArgv: [String], brief: Bool,
                          worktree: String, branch: String, evidence: String, identity: [String],
                          sandboxed: Bool) -> Result<String, QueueError> {
        var worker = TaskBoard.Worker(
            id: "\(task.id).\(task.nextWorker)", paneID: nil, role: item.id,
            part: Queue.workerPart(item, evidence: evidence), doneWhen: Queue.workerDoneWhen(item),
            command: baseArgv.joined(separator: " "), status: "starting")
        if worker.part.isEmpty { worker.part = worker.command }
        var argv = baseArgv
        if brief { argv.append(TaskBoard.brief(task: task, worker: worker)) }
        // Named for its item, unless a live pane has the name.
        var name = ""
        if case .success(let n) = PaneNames.normalized(item.id), PaneNames.holder(of: n, in: paneDirectory()) == nil {
            name = n
        }
        let taken = orderedSessions().map(\.paneId)
        let paneId = PaneNames.newPaneID(taken: taken).uuidString.lowercased()
        queueTrustAgyWorktree(root: root, worktree: worktree, argv: baseArgv)
        if queueLacksLogin(worktree, item, sandboxed: sandboxed) { return .failure(QueueError(Queue.loginStartReason)) }
        if sandboxed {
            guard PaneLaunch.canSandbox else {
                return .failure(QueueError("this Mac has no sandbox-exec, so its worker can't run sandboxed"))
            }
            let refused = Queue.sandboxAllowError(item, home: daemonHomeDirectory())
            if !refused.isEmpty { return .failure(QueueError(refused)) }
            // It's writable in there: the queue's own folder, not what a link in its place leads to.
            let own = Queue.evidenceDir(Sandbox.realPath(Queue.queueDir(root)), item.id)
            try? FileManager.default.createDirectory(atPath: evidence, withIntermediateDirectories: true)
            var isDir: ObjCBool = false
            guard Sandbox.realPath(evidence) == own, FileManager.default.fileExists(atPath: own, isDirectory: &isDir),
                  isDir.boolValue else { return .failure(QueueError("couldn't make its evidence folder \(evidence)")) }
        }
        switch spawnHeadlessSession(
            paneId: paneId, cwd: worktree, command: argv, name: name, worktreeBranch: branch, headless: true,
            sandboxed: sandboxed, sandboxReadWrite: item.sandboxAllow + [evidence],
            sandboxReadOnly: [TaskBoard.tasksDirectory(repositoryRoot: root, directory: root).path],
            extraEnvironment: identity
        ) {
        case .failure(let e):
            return .failure(QueueError(e.description))
        case .success(let session):
            session.meta["repoRoot"] = .string(root)
            worker.paneID = UUID(uuidString: session.paneId)
            worker.status = "working"
            worker.sandboxed = session.sandbox != nil
            task.nextWorker += 1
            task.workers.append(worker)
            tasks[task.id] = task
            parentOf[session.paneId] = TaskBoard.queueLeadPrefix + root
            saveTask(task)
            pushTaskChange(changed: task)
            return .success(session.paneId)
        }
    }

    // MARK: - Ending a run

    /// A worker's pane id while its session is alive; empty when it's gone.
    func queueWorkerPane(_ it: QueueItem) -> String {
        guard let t = tasks[it.task], let w = t.workers.first(where: { $0.id == it.workerId }),
              let pane = w.paneID?.uuidString.lowercased(), let s = findSession(paneId: pane), s.exit == nil else { return "" }
        return pane
    }

    func queueReviewerPane(_ it: QueueItem) -> String {
        guard !it.reviewer.isEmpty, let t = tasks[it.task],
              let w = t.workers.first(where: { $0.id == it.reviewer }),
              let pane = w.paneID?.uuidString.lowercased(), let s = findSession(paneId: pane), s.exit == nil else { return "" }
        return pane
    }

    /// Stops a worker's process; its session (and what it printed) stays.
    func queueStopProcess(_ pane: String) {
        guard let s = findSession(paneId: pane), s.exit == nil, s.pid > 0 else { return }
        kill(-s.pid, SIGHUP)
        kill(-s.pid, SIGTERM)
        kill(-s.pid, SIGCONT)
    }

    /// The run is over (dropped, or dropped as it started): its worker stops
    /// and its task is done. Its worktree and branch stay.
    func queueEndRun(_ root: String, taskId: String, workerId: String, id: String, state: String) {
        guard var t = tasks[taskId] else { return }
        for w in t.workers where w.id == workerId || w.role == id || w.role == "reviewer" {
            if let pane = w.paneID?.uuidString.lowercased() { queueStopProcess(pane) }
        }
        if !t.done {
            t.done = true
            tasks[taskId] = t
            logToTask(taskId, from: "Cortland", to: "", kind: "done", text: "Queue item \(id) left the run (\(state)).")
            saveTask(t)
            pushTaskChange(changed: t)
        }
    }

    /// Items after `id` that started go stale when it's dropped; their workers are told to stop.
    func queueMarkStale(_ root: String, _ id: String) {
        let qdir = Queue.queueDir(root)
        for sid in Queue.staleAfter(Queue.loadItems(qdir), id) {
            guard case .success(var it) = Queue.loadItem(qdir, sid),
                  Queue.apply(&it, .dependencyChanged, reason: "base changed: \(id) was retried or dropped") else { continue }
            _ = Queue.saveItem(qdir, it)
            let pane = queueWorkerPane(it)
            if !pane.isEmpty {
                let text = "Stop: \(id), which this item builds on, was retried or dropped, so your base is gone. Don't "
                    + "commit anything more; the person will retry this item on the new base or drop it."
                deliverMail(to: pane, envelope: AgentMail.wrap(from: "Cortland", text,
                                                               attributes: [("task", it.task), ("kind", "stale")]))
                logToTask(it.task, from: "Cortland", to: it.workerId, kind: "stale", text: text)
            }
            queueNeedsYou(root, it, pane: pane)
        }
    }

    // MARK: - What workers send their lead

    /// A queue worker's event (its lead is the queue). True when it was one.
    /// `claims`: the list that came with a report. `reported`: told "" once the
    /// queue has the report, else why it wasn't saved.
    @discardableResult
    func queueWorkerEvent(child: String, type: String, state: String? = nil, exitCode: Int? = nil,
                          claims: [String: JSONValue] = [:], reported: @escaping (String) -> Void = { _ in }) -> Bool {
        let root = queueRootOf(parentOf[child])
        guard !root.isEmpty else { return false }
        // A turn that's over, however it ended: what its sandbox's proxy saw in it
        // says nothing about the next one.
        defer { if type != "agent_state" || state == "done" { findSession(paneId: child)?.networkTurn.restart() } }
        guard let ref = taskOfWorker(paneId: child), let t = tasks[ref.id], !t.done else { return true }
        let w = t.workers[ref.index]
        queueRecordConversation(child)
        if w.role == "reviewer" {
            queueReviewerEvent(root, taskId: t.id, index: ref.index, type: type, state: state, exitCode: exitCode)
            return true
        }
        let qdir = Queue.queueDir(root)
        guard case .success(var item) = Queue.loadItem(qdir, w.role), item.task == t.id else { return true }
        func lastLog(_ kind: String) -> String { t.log.last(where: { $0.kind == kind })?.text ?? "" }
        if ["report", "question", "exit"].contains(type) { queueWorkerActive(root, workerId: w.id, itemId: item.id) }

        switch type {
        case "report":
            if item.state == .blocked, Queue.apply(&item, .answer) { _ = Queue.saveItem(qdir, item) }
            queueEndDraft(root, item)  // no question waits now
            queueReportCommitted(root, item.id, task: t.id, worker: w.id, report: lastLog("report"), claims: claims, done: reported)
        case "question":
            let question = lastLog("question")
            if ["question", "sandbox"].contains(Queue.blockedKind(item)) {
                queueAskedAgain(root, &item, workerPane: child, question: question)
                return true
            }
            queueSkipCheckWait(&item)
            // To the item's lead first, else yours (DaemonQueueLead.swift).
            if Queue.apply(&item, .ask, reason: Queue.shortReason(question)) {
                _ = Queue.saveItem(qdir, item)
                queueRouteQuestion(root, &item, workerPane: child, question: question)
            }
        case "exit":
            // An agent that gives up on a host its sandbox refused may exit rather
            // than end its turn: the refusal is what to say, not the exit.
            if (exitCode ?? -1) > 0, !Queue.deniedHost(item).isEmpty
                || (item.state == .running && queueStoppedByHost(root, &item, pane: child)) {
                queueTick(root)
                return true
            }
            if item.state == .blocked { Queue.apply(&item, .answer) }
            let was = item.state
            let reason = (exitCode ?? -1) < 0 ? "the worker ended" : "the worker exited (code \(exitCode ?? -1))"
            if Queue.apply(&item, .exit, reason: reason) || item.state != was {
                _ = Queue.saveItem(qdir, item)
                queueNeedsYou(root, item, pane: child, kind: "exit")
            }
            queueTick(root)
        case "closed":
            // Its session ended with no exit (closed, or a pane gone).
            if item.workerId == w.id { queueWorkerGone(root, item.id, why: "the worker's pane closed before it reported") }
        case "agent_state":
            switch state {
            case "ready" where item.state == .running:
                queueSkipCheckWait(&item)
                if Queue.apply(&item, .ask, reason: "\(Queue.promptReason) in pane \(shortIdOf(paneId: child))") {
                    _ = Queue.saveItem(qdir, item)
                    queueNeedsYou(root, item, pane: child)
                }
            case "done" where item.state == .running:
                queueTurnEnded(root, &item, pane: child)
            case "working":
                queueWorkerActive(root, workerId: w.id, itemId: item.id)
                let kind = Queue.blockedKind(item)
                if ["prompt", "idle", "api_error", "login"].contains(kind), Queue.apply(&item, .answer) {
                    _ = Queue.saveItem(qdir, item)
                    queueChanged(root)
                }
            default: break
            }
        default: break
        }
        return true
    }

    /// You messaged a blocked worker (cortland-ctl send): it works again.
    func queueMessaged(_ pane: String) {
        let root = queueRootOf(parentOf[pane])
        guard !root.isEmpty, let ref = taskOfWorker(paneId: pane), var t = tasks[ref.id], !t.done else { return }
        let qdir = Queue.queueDir(root)
        guard case .success(var item) = Queue.loadItem(qdir, t.workers[ref.index].role), item.task == t.id,
              item.state == .blocked, Queue.apply(&item, .answer) else { return }
        _ = Queue.saveItem(qdir, item)
        t.workers[ref.index].status = "working"
        tasks[t.id] = t
        saveTask(t)
        queueEndDraft(root, item)  // answered: a draft request for it goes
        queueChanged(root)
    }

    /// The host refused by its sandbox that stopped the pane's turn, just over
    /// (`NetworkTurn.stoppedBy`); empty when none did.
    func queueRefusedHost(_ pane: String) -> String {
        guard let s = findSession(paneId: pane), s.sandbox?.hosts != nil else { return "" }
        return s.networkTurn.stoppedBy(screen: recentRead(of: s, since: nil, lineLimit: 20).text)
    }

    /// Blocks a running item whose worker one stopped, as "sandbox denied: <host>".
    private func queueStoppedByHost(_ root: String, _ item: inout QueueItem, pane: String) -> Bool {
        let host = queueRefusedHost(pane)
        guard !host.isEmpty else { return false }
        queueSkipCheckWait(&item)
        guard Queue.apply(&item, .ask, reason: "\(Queue.sandboxReason): \(host)") else { return false }
        _ = Queue.saveItem(Queue.queueDir(root), item)
        logToTask(item.task, from: "Cortland", to: "you", kind: "note",
                  text: "\(item.workerId) stopped after its sandbox refused \(host), which allow_hosts in config.toml "
                    + "doesn't list. Add it there and run the item again, or tell the worker how to do without it.")
        queueNeedsYou(root, item, pane: pane)
        return true
    }

    /// Its turn ended with no report: no login, what its sandbox denied, or an
    /// API error blocks the item; a usage limit pauses the runner; otherwise its
    /// idle clock starts.
    func queueTurnEnded(_ root: String, _ item: inout QueueItem, pane: String) {
        // First: the agent shows a refusal as a network or API error, and can't have
        // hit a limit of a model it didn't reach.
        if queueStoppedByHost(root, &item, pane: pane) { return }
        guard let s = findSession(paneId: pane) else { return }
        let screen = recentRead(of: s, since: nil, lineLimit: 20).text
        let run = queueRunner(root)
        let limit = Queue.rateLimitLine(screen)
        if !limit.isEmpty {
            // Nothing new starts until you start it again: the next worker would hit it too.
            run.on = false
            run.paused = "\(item.id)'s worker hit a usage limit (\"\(limit)\"). Start the runner again once it has reset."
            queueSaveRunner(root)
            queueSkipCheckWait(&item)
            if Queue.apply(&item, .ask, reason: "\(Queue.limitReason): \(limit)") {
                _ = Queue.saveItem(Queue.queueDir(root), item)
                queueNeedsYou(root, item, pane: pane)
            }
            queueChanged(root)
            return
        }
        // Not logged in: yours to fix, so never the lead's.
        if !Queue.loginLine(screen).isEmpty {
            queueSkipCheckWait(&item)
            let claude = Queue.isClaude(Queue.workerArgv(item, fallback: queueSettings.worker))
            if Queue.apply(&item, .ask, reason: Queue.loginBlockedReason(shortIdOf(paneId: pane), claude: claude)) {
                _ = Queue.saveItem(Queue.queueDir(root), item)
                logToTask(item.task, from: "Cortland", to: "you", kind: "note",
                          text: "\(item.workerId)'s turn ended not logged in. Log in in its pane, then answer it to go on.")
                queueNeedsYou(root, item, pane: pane)
            }
            queueChanged(root)
            return
        }
        let denied = s.sandbox == nil ? "" : Queue.sandboxDenialLine(screen)
        if !denied.isEmpty {
            queueSkipCheckWait(&item)
            if Queue.apply(&item, .ask, reason: "\(Queue.sandboxReason): \(denied)") {
                _ = Queue.saveItem(Queue.queueDir(root), item)
                queueNeedsYou(root, item, pane: pane)
            }
            queueChanged(root)
            return
        }
        // Its turn ended on an API error (no network, a 5xx): it waits for a
        // message to try again, so it's yours now rather than after the idle clock.
        let apiError = Queue.apiErrorLine(screen)
        if !apiError.isEmpty {
            queueSkipCheckWait(&item)
            if Queue.apply(&item, .ask, reason: "\(Queue.apiErrorReason) \(shortIdOf(paneId: pane)): \(apiError)") {
                _ = Queue.saveItem(Queue.queueDir(root), item)
                logToTask(item.task, from: "Cortland", to: "you", kind: "note",
                          text: "\(item.workerId)'s turn ended on an API error (\"\(apiError)\"). Answer it to try again, "
                            + "or open it from its card.")
                queueNeedsYou(root, item, pane: pane)
            }
            queueChanged(root)
            return
        }
        run.idle[item.workerId, default: QueueIdleClock()].turnEnded(currentEpochMs())
        queueStartClock()
    }

    func queueWorkerActive(_ root: String, workerId: String, itemId: String) {
        queueRunners[root]?.idle[workerId]?.clear()  // its nudge stays spent
    }

    /// Idle idle_timeout: nudged once a run; idle as long again, blocked.
    func queueCheckIdle(_ root: String, _ item: inout QueueItem, nowMs: Int64) {
        let run = queueRunner(root)
        guard var clock = run.idle[item.workerId], item.state == .running else { return }
        let due = clock.due(nowMs, limitSecs: Queue.idleTimeoutSeconds(queueSettings.idleTimeout))
        if due == .nothing { return }
        let pane = queueWorkerPane(item)
        guard !pane.isEmpty else { return }  // gone: the sweep has it
        if due == .nudge {
            let text = Queue.idleNudgeText(Int((nowMs - clock.sinceMs) / 1000))
            clock.nudgedAt(nowMs)
            run.idle[item.workerId] = clock
            deliverMail(to: pane, envelope: AgentMail.wrap(from: "Cortland", text,
                                                           attributes: [("task", item.task), ("kind", "idle")]))
            logToTask(item.task, from: "Cortland", to: item.workerId, kind: "idle", text: text)
            return
        }
        clock.clear()
        run.idle[item.workerId] = clock
        queueSkipCheckWait(&item)
        guard Queue.apply(&item, .ask, reason: Queue.idleBlockedReason(shortIdOf(paneId: pane))) else { return }
        _ = Queue.saveItem(Queue.queueDir(root), item)
        logToTask(item.task, from: "Cortland", to: "you", kind: "note",
                  text: "\(item.workerId) went idle again without reporting, after its reminder: it's yours. Message it "
                    + "(cortland-ctl send), or open it from the Agents inbox.")
        queueNeedsYou(root, item, pane: pane)
    }

    /// Past its timeout or budget: the worker is stopped (what it printed
    /// stays) and the item goes to review, paused for Resume.
    /// `timedOutAfter` is empty when it isn't a timeout.
    func queueStopWorker(_ root: String, _ item: inout QueueItem, reason: String, timedOutAfter: String) {
        if item.state == .blocked { Queue.apply(&item, .answer) }
        guard Queue.apply(&item, .timeout, reason: reason) else { return }
        item.timedOut = timedOutAfter
        _ = Queue.saveItem(Queue.queueDir(root), item)
        let pane = queueWorkerPane(item)
        if var t = tasks[item.task], let i = t.workerIndex(id: item.workerId) {
            t.workers[i].status = "stopped"
            tasks[t.id] = t
            logToTask(t.id, from: "Cortland", to: t.workers[i].label, kind: "stopped", text: "Stopped: \(reason).")
        }
        if !pane.isEmpty { queueStopProcess(pane) }
        queueNeedsYou(root, item, pane: pane)
        queueTick(root)
    }

    /// A pane's estimated cost, as its telemetry is reported: a queue item's
    /// worker at or over budget_usd is stopped. A reviewer's isn't counted.
    func queueWorkerCost(_ pane: String, costUsd: Double) {
        let root = queueRootOf(parentOf[pane])
        guard !root.isEmpty, let ref = taskOfWorker(paneId: pane), let t = tasks[ref.id], !t.done else { return }
        let w = t.workers[ref.index]
        guard case .success(var item) = Queue.loadItem(Queue.queueDir(root), w.role), item.task == t.id,
              item.workerId == w.id else { return }
        let why = Queue.overBudgetReason(item, costUsd: costUsd)
        if !why.isEmpty { queueStopWorker(root, &item, reason: why, timedOutAfter: "") }
    }

    // MARK: - A worker gone without a word

    /// Running items whose worker's session is gone: resumed by themselves
    /// (auto_resume), else to review.
    func queueSweepGoneWorkers(_ root: String) {
        let run = queueRunner(root)
        let nowMs = currentEpochMs()
        for it in Queue.loadItems(Queue.queueDir(root)) {
            guard it.state == .running else {
                run.workerSeen.remove(it.id)
                run.resumeWaiting.removeValue(forKey: it.id)
                continue
            }
            if run.starting.contains(it.id) || run.workerGoing.contains(it.id) || run.resuming.contains(it.id) { continue }
            if let why = run.resumeWaiting[it.id] {
                if queueHasWindow { queueWorkerGone(root, it.id, why: why) }
                continue
            }
            if !queueWorkerPane(it).isEmpty {
                run.workerSeen.insert(it.id)
                continue
            }
            let startedMs = Queue.time(it.started).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
            if startedMs + 1000 <= queueSinceMs {
                queueWorkerGone(root, it.id, why: "the worker's session is gone: Cortland restarted before it reported")
            } else if run.workerSeen.contains(it.id) {
                queueWorkerGone(root, it.id, why: "the worker's pane closed before it reported")
            } else if nowMs - startedMs > Self.queueNeverOpenedMs {
                queueWorkerGone(root, it.id, why: "the worker's pane never opened")
            }
        }
    }

    func queueWorkerGone(_ root: String, _ id: String, why: String) {
        let run = queueRunner(root)
        guard !run.workerGoing.contains(id), !run.resuming.contains(id) else { return }
        let qdir = Queue.queueDir(root)
        guard case .success(let item) = Queue.loadItem(qdir, id), item.state == .running else { return }
        run.workerGoing.insert(id)
        let path = item.worktree
        let lookedAt: (Bool) -> Void = { [weak self] dirty in
            guard let self else { return }
            run.workerGoing.remove(id)
            run.workerSeen.remove(id)
            guard case .success(let it) = Queue.loadItem(qdir, id), it.state == .running,
                  self.queueWorkerPane(it).isEmpty else { return }
            // Resumed by itself in its conversation, up to [queue] auto_resume times a run.
            let cap = self.queueSettings.autoResume
            if cap > 0, it.autoResumes < cap, self.queueResumeError(root, it, automatic: true).isEmpty {
                guard self.queueHasWindow else {
                    if run.resumeWaiting[id] == nil {
                        self.logToTask(it.task, from: "Cortland", to: "", kind: "note",
                                       text: "\(id)'s worker is gone (\(why)): it resumes once a Cortland window is open.")
                    }
                    run.resumeWaiting[id] = why
                    self.queueStartClock()
                    self.queueChanged(root)
                    return
                }
                run.resumeWaiting.removeValue(forKey: id)
                self.queueResumeItem(root, id, by: "Cortland", gone: why) { [weak self] e in
                    guard let self, !e.isEmpty, case .success(let x) = Queue.loadItem(qdir, id) else { return }
                    self.queueWorkerToReview(root, id, reason: "\(Queue.goneReason(why, autoResumes: x.autoResumes)); resuming it failed: \(e)")
                }
                return
            }
            run.resumeWaiting.removeValue(forKey: id)
            let reason = Queue.goneReason(dirty ? why + "; its uncommitted changes are left in the worktree" : why,
                                          autoResumes: it.autoResumes)
            self.queueWorkerToReview(root, id, reason: reason)
        }
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return lookedAt(false) }
        queueWorktreeError(root, item) { [weak self] wrong in
            // git status runs what a repository's config names: only in the item's own worktree.
            guard let self, wrong.isEmpty else { return lookedAt(false) }
            self.runGitAsync(arguments: ["status", "--porcelain", "--ignore-submodules=dirty"], currentDirectory: path) { res in
                lookedAt(res.succeeded && !res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    /// Why the item's worktree isn't the one registered for its branch in the
    /// queue's own repository; "" when it is. Asked in `root`, never in the
    /// folder the item file names.
    private func queueWorktreeError(_ root: String, _ it: QueueItem, then: @escaping (String) -> Void) {
        runGitAsync(arguments: ["worktree", "list", "--porcelain"], currentDirectory: root) { res in
            let path = Sandbox.realPath(it.worktree)
            // The first is the main checkout: never an item's.
            let own = res.succeeded && WorktreeCore.parseWorktrees(porcelain: res.stdout).dropFirst()
                .contains { $0.branch == it.branch && Sandbox.realPath($0.path) == path }
            then(own ? "" : "\(it.worktree) isn't the worktree of \(it.id)'s branch (\(it.branch)) in this repository, so its "
                + "worker can't be resumed there: retry it instead")
        }
    }

    func queueWorkerToReview(_ root: String, _ id: String, reason: String) {
        let qdir = Queue.queueDir(root)
        guard case .success(var it) = Queue.loadItem(qdir, id), it.state == .running, queueWorkerPane(it).isEmpty,
              Queue.apply(&it, .exit, reason: reason) else { return }
        _ = Queue.saveItem(qdir, it)
        if var t = tasks[it.task], let i = t.workerIndex(id: it.workerId) {
            let st = t.workers[i].status
            if !st.hasPrefix("accepted") && !st.hasPrefix("exited") && st != "ended" { t.workers[i].status = "closed" }
            tasks[t.id] = t
            logToTask(t.id, from: "Cortland", to: t.workers[i].label, kind: "exit", text: "Gone: \(reason). \(id) is in review.")
        }
        queueNeedsYou(root, it, pane: "", kind: "exit")
        queueTick(root)
    }

    // MARK: - Resume: a gone worker, in its own conversation

    /// The worker's conversation, recorded on its item: from the argv
    /// Cortland launched it with, else from its transcript (telemetry).
    func queueRecordConversation(_ pane: String) {
        let root = queueRootOf(parentOf[pane])
        guard !root.isEmpty, let ref = taskOfWorker(paneId: pane), let t = tasks[ref.id], !t.done,
              let s = findSession(paneId: pane) else { return }
        let w = t.workers[ref.index]
        let argv = (s.meta["argv"]?.arrayValue ?? []).compactMap(\.stringValue)
        var conversation = Queue.launchConversation(argv)
        if conversation.isEmpty { conversation = Queue.transcriptConversation(s.logPath ?? "") }
        guard !conversation.isEmpty else { return }
        let qdir = Queue.queueDir(root)
        guard case .success(var item) = Queue.loadItem(qdir, w.role), item.task == t.id, item.workerId == w.id else { return }
        if w.conversation != conversation {
            var kept = t
            kept.workers[ref.index].conversation = conversation
            tasks[t.id] = kept
            saveTask(kept)
        }
        guard item.workerConversation != conversation || !item.workerWorkspace.isEmpty else { return }
        item.workerConversation = conversation
        item.workerWorkspace = ""
        _ = Queue.saveItem(qdir, item)
        queueChanged(root)
    }

    func queueResumeError(_ root: String, _ it: QueueItem, automatic: Bool) -> String {
        if automatic && it.state != .running { return "\(it.id) is \(it.state.rawValue), not running" }
        if (automatic || it.state == .review || it.state == .blocked) && !queueWorkerPane(it).isEmpty {
            return "\(it.id)'s worker is still running: open it from the Agents inbox"
        }
        if queueRunners[root]?.resuming.contains(it.id) == true { return "\(it.id)'s worker is being resumed already" }
        var judged = it
        if automatic { judged.state = .review }
        var isDir: ObjCBool = false
        let why = Queue.resumeBlocker(judged, worktreeExists: !it.worktree.isEmpty
            && FileManager.default.fileExists(atPath: it.worktree, isDirectory: &isDir) && isDir.boolValue)
        if !why.isEmpty { return why }
        if let t = tasks[it.task] {
            if t.done { return "\(it.id)'s task \(it.task) is finished: retry it instead" }
        } else if !FileManager.default.fileExists(atPath: TaskBoard.tasksDirectory(repositoryRoot: root, directory: root)
            .appendingPathComponent(it.task + ".md").path) {
            return "\(it.id)'s task \(it.task) is gone: retry it instead"
        }
        return ""
    }

    /// The item's task: in memory, else read back from its file (it started
    /// before a restart).
    func queueTaskOf(_ root: String, _ taskId: String) -> TaskBoard.Task? {
        if let t = tasks[taskId] { return t }
        let file = TaskBoard.tasksDirectory(repositoryRoot: root, directory: root).appendingPathComponent(taskId + ".md").path
        guard let t = TaskBoard.loadFullTask(fromFile: file, expectedID: taskId), !t.done, t.queueRoot == root else { return nil }
        tasks[t.id] = t
        pushTaskChange(changed: t)
        return t
    }

    /// Its gone worker, again, in its own conversation and worktree. `gone`:
    /// why its session ended, for an automatic resume (empty: yours).
    /// `done` gets "" once it runs, else why not.
    func queueResumeItem(_ root: String, _ id: String, by: String, feedback: String = "", gone: String = "",
                         done: @escaping (String) -> Void) {
        guard case .success(let item) = Queue.loadItem(Queue.queueDir(root), id) else { return done("No queue item \(id)") }
        let why = queueResumeError(root, item, automatic: !gone.isEmpty)
        if !why.isEmpty { return done(why) }
        let run = queueRunner(root)
        run.resuming.insert(id)
        queueWorktreeError(root, item) { [weak self] wrong in
            guard let self, wrong.isEmpty else {
                run.resuming.remove(id)
                return done(wrong)
            }
            self.queueWorkerIdentity(root, sandboxed: self.queueResumesSandboxed(root, item)) { [weak self] identity in
                run.resuming.remove(id)
                self?.queueResumeItem(root, id, checked: item, by: by, feedback: feedback, gone: gone, identity: identity,
                                      done: done)
            }
        }
    }

    /// `checked`: the item as its worktree was looked at.
    private func queueResumeItem(_ root: String, _ id: String, checked: QueueItem, by: String, feedback: String, gone: String,
                                 identity: [String], done: @escaping (String) -> Void) {
        let automatic = !gone.isEmpty
        let qdir = Queue.queueDir(root)
        // Judged again: git was asked for the identity in between.
        guard case .success(let item) = Queue.loadItem(qdir, id) else { return done("No queue item \(id)") }
        let why = queueResumeError(root, item, automatic: automatic)
        if !why.isEmpty { return done(why) }
        guard item.worktree == checked.worktree, item.branch == checked.branch else {
            return done("\(id) changed while its worker was resuming")
        }
        // The trust gate again, as in queueStart: the file may have been edited since the item started.
        let trust = Queue.privilegedTrusted(queueTrustStore, root: root, item: item)
        guard trust.ok else {
            return done("\(id) \(trust.why). \(id) has run already, so Retry approves it instead, in a fresh run")
        }
        guard var task = queueTaskOf(root, item.task) else {
            return done("\(id)'s task \(item.task) couldn't be read back: retry it instead")
        }
        let mismatch = Queue.resumeMismatch(item, task: task, root: root)
        if !mismatch.isEmpty { return done(mismatch) }
        // An earlier worker named in the file, while a later one is at work there.
        guard !task.workers.contains(where: { w in
            w.role == id && w.paneID.flatMap { findSession(paneId: $0.uuidString.lowercased()) }.map { $0.exit == nil } == true
        }) else { return done("\(id)'s worker is still running: open it from the Agents inbox") }
        let argv = Queue.resumeArgv(Queue.workerArgv(item, fallback: queueSettings.worker),
                                    conversation: item.workerConversation,
                                    prompt: automatic ? Queue.autoResumePrompt(item, why: gone) : Queue.resumePrompt(item))
        guard !argv.isEmpty else { return done("No resume command for \(id)'s worker") }
        // No login: it waits on you, its conversation and worktree kept for Resume.
        if queueLacksLogin(item.worktree, item, sandboxed: queueResumesSandboxed(root, item)) {
            var blocked = item
            blocked.state = .blocked
            blocked.reason = Queue.loginStartReason
            // Its running time stops here.
            if item.state == .running {
                blocked = item
                Queue.apply(&blocked, .ask, reason: Queue.loginStartReason)
            }
            if case .failure(let e) = Queue.saveItem(qdir, blocked) { return done(e.message) }
            logToTask(task.id, from: "Cortland", to: "you", kind: "note",
                      text: "\(id)'s worker couldn't be resumed: \(Queue.loginStartReason)")
            queueNeedsYou(root, blocked, pane: "")
            return done(Queue.loginStartReason)
        }
        // Feedback kept from a send back that found no login goes now.
        var feedback = feedback
        let unsent = Queue.unsentFeedbackPath(qdir, id)
        if feedback.isEmpty && Queue.blockedKind(item) == "login" {
            feedback = (try? String(contentsOfFile: unsent, encoding: .utf8)) ?? ""
        }
        guard queueHasWindow || !automatic else { return done("No Cortland window is open") }
        let run = queueRunner(root)
        run.resuming.insert(id)
        let oldWorker = item.workerId
        let spawned = queueSpawnWorker(root, task: &task, item: item, argv: argv, brief: false, worktree: item.worktree,
                                       branch: item.branch, evidence: Queue.evidenceDir(qdir, id), identity: identity,
                                       sandboxed: queueResumesSandboxed(root, item))
        run.resuming.remove(id)
        let pane: String
        switch spawned {
        case .failure(let e):
            logToTask(task.id, from: "Cortland", to: "you", kind: "note",
                      text: "\(id)'s worker couldn't be resumed: \(e.message)")
            return done("\(id)'s worker couldn't be resumed: \(e.message)")
        case .success(let p): pane = p
        }
        let workerId = task.workers.last?.id ?? ""
        guard case .success(var it) = Queue.loadItem(qdir, id), it.task == task.id, it.workerId == oldWorker,
              automatic ? it.state == .running : Queue.apply(&it, .resume) else {
            queueStopProcess(pane)
            return done("\(id) changed while its worker was resuming")
        }
        it.workerId = workerId
        // What an earlier worker did in a sandbox stays on the branch.
        if findSession(paneId: pane)?.sandbox != nil { it.ranSandboxed = "true" }
        it.started = Queue.now()
        if automatic {
            Queue.restartRun(&it)
            it.autoResumes += 1
        }
        _ = Queue.saveItem(qdir, it)
        let cap = queueSettings.autoResume
        let text = automatic
            ? "Resumed \(id)'s worker (was \(oldWorker)) automatically, \(it.autoResumes) of \(cap) this run, in its "
                + "conversation \(it.workerConversation): \(argv.last ?? "")"
            : "Resumed \(id)'s worker (was \(oldWorker)) in its conversation \(it.workerConversation): \(argv.last ?? "")"
        if var t = tasks[task.id] {
            if let i = t.workerIndex(id: oldWorker) { t.workers[i].status = "resumed as \(workerId)" }
            tasks[t.id] = t
            saveTask(t)
        }
        logToTask(task.id, from: by, to: workerId, kind: "resume", text: text)
        queueAppendAnswer(qdir, id, [
            "by": .string(by), "kind": .string("resume"), "text": .string(text), "worker": .string(workerId),
            "conversation": .string(it.workerConversation), "automatic": .bool(automatic),
        ])
        // The feedback goes to the new pane: once resumed, it's never dropped.
        if !feedback.isEmpty {
            deliverMail(to: pane, envelope: AgentMail.wrap(from: by, feedback,
                                                           attributes: [("task", task.id), ("kind", "feedback")]))
            logToTask(task.id, from: by, to: workerId, kind: "feedback", text: feedback)
            try? FileManager.default.removeItem(atPath: unsent)
        }
        run.workerSeen.insert(id)
        queueRecordConversation(pane)
        queueStartClock()
        queueChanged(root)
        done("")
    }

    /// reports/<id>.answers.json: what was answered and done for the item, oldest first.
    func queueAppendAnswer(_ qdir: String, _ id: String, _ entry: [String: JSONValue]) {
        let path = (Queue.reportPath(qdir, id) as NSString).deletingPathExtension + ".answers.json"
        var all: [JSONValue] = []
        if let data = FileManager.default.contents(atPath: path),
           let existing = try? JSONDecoder().decode([JSONValue].self, from: data) { all = existing }
        var e = entry
        e["at"] = .string(Queue.now())
        all.append(.object(e))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(all) else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    // MARK: - queue start | stop | status | resume

    func queueRunnerAction(client: ControlClient, action: String, root: String, id: String) {
        let run = queueRunner(root)
        queueWatch(root)
        switch action {
        case "queue_status":
            replyControl(client, ipcOk(queueStatusJSON(root)))
        case "queue_start":
            run.on = true
            run.why = ""
            run.paused = ""
            queueSaveRunner(root)
            queueStartClock()
            queueTick(root)
            queueChanged(root)
            replyControl(client, ipcOk(queueStatusJSON(root)))
        case "queue_stop":
            // Workers already at work go on; nothing new starts.
            run.on = false
            run.why = ""
            run.paused = ""
            queueSaveRunner(root)
            queueChanged(root)
            replyControl(client, ipcOk(queueStatusJSON(root)))
        case "queue_resume":
            guard Queue.isItemId(id) else { return replyControl(client, ipcFail("queue resume needs an item id (q…)")) }
            queueResumeItem(root, id, by: "you") { [weak self] e in
                guard let self, !client.closed else { return }
                if !e.isEmpty { return self.replyControl(client, ipcFail(e)) }
                self.replyControl(client, ipcOk(["id": .string(id), "state": .string("running"), "resumed": .bool(true)]))
            }
        default:
            replyControl(client, ipcFail("Unknown command: \(action)"))
        }
    }

    // MARK: - Takeover: the `queue` handoff slot

    /// What a newer cortlandd needs of the runners that isn't in their files:
    /// on or off as this one has it, why nothing starts, the workers it has
    /// seen, the gone ones waiting for a window, the idle clocks, and when
    /// the first cortlandd of this line started.
    func queueHandoffJSON() -> JSONValue? {
        guard !queueRunners.isEmpty else { return nil }
        var runners: [String: JSONValue] = [:]
        for (root, r) in queueRunners {
            runners[root] = .object([
                "on": .bool(r.on), "paused": .string(r.paused), "why": .string(r.why),
                "workerSeen": .array(r.workerSeen.sorted().map { .string($0) }),
                "resumeWaiting": .object(r.resumeWaiting.mapValues { .string($0) }),
                "idle": .object(r.idle.mapValues { .object(["sinceMs": .number(Double($0.sinceMs)), "nudged": .bool($0.nudged)]) }),
            ])
        }
        return .object(["sinceMs": .number(Double(queueSinceMs)), "runners": .object(runners)])
    }

    func adoptQueueHandoff(_ slot: JSONValue?) {
        guard let o = slot?.objectValue else { return }
        if let since = o["sinceMs"]?.doubleValue, since > 0 { queueSinceMs = min(queueSinceMs, Int64(since)) }
        for (root, value) in o["runners"]?.objectValue ?? [:] {
            guard root.hasPrefix("/"), let r = value.objectValue else { continue }
            let run = queueRunner(root)
            run.restored = true
            run.on = r["on"]?.boolValue ?? false
            run.paused = r["paused"]?.stringValue ?? ""
            run.why = r["why"]?.stringValue ?? ""
            run.workerSeen = Set((r["workerSeen"]?.arrayValue ?? []).compactMap(\.stringValue))
            for (id, why) in r["resumeWaiting"]?.objectValue ?? [:] { if let why = why.stringValue { run.resumeWaiting[id] = why } }
            for (worker, clock) in r["idle"]?.objectValue ?? [:] {
                var c = QueueIdleClock()
                c.sinceMs = Int64(clock.objectValue?["sinceMs"]?.doubleValue ?? 0)
                c.nudged = clock.objectValue?["nudged"]?.boolValue ?? false
                run.idle[worker] = c
            }
        }
    }
}
