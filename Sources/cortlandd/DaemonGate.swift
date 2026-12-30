import Foundation
import CortlandCore
import CortlandDaemonProtocol

// Heavy checks across worktrees: cortland-ctl verify waits for its
// repository's permit (CheckGate), so the worktrees of one repository don't
// build and test all at once. Other repositories don't wait for it.
// As cortland-linux's tools/daemon/daemongate.cpp.

/// One caller of a permit: its checks run once the permit is granted.
struct GateCall {
    var pane = ""
    /// A queue item's checks (its id and repository), else empty.
    var item = ""
    var queueRoot = ""
    /// False once nobody waits for the answer (a --wait client went away).
    var alive: () -> Bool = { true }
    /// `verify --wait` from the pane itself: the pane waits while this is in line.
    var waiter: ControlClient?
    /// A pane checking its own work (`verify` from that pane), and its place in
    /// `ownRuns` while those checks run.
    var own: OwnRun?
    var ownRun = 0
    /// The checks' answer (a whole response), and how long the permit took.
    var done: ([String: JSONValue], Int) -> Void = { _, _ in }
    /// Runs something else than the pane's checks under the permit: `answer`
    /// gets what `done` would. nil: the pane's checks.
    var launch: ((_ answer: @escaping ([String: JSONValue]) -> Void) -> Void)?
}

/// A pane's wait for its permit, as far as it's not yet out of its item's
/// running time.
struct CheckWait {
    var since: Date
    /// When its caller was last seen waiting.
    var seen: Date
}

/// Checks a pane runs itself: for what its agent is doing, and a queue item's
/// worker's for the item's timeline. `root` and `workerId` are that worker's,
/// empty for any other pane.
struct OwnRun {
    var root = ""
    var workerId = ""
    var pane = ""
    var waiter: ControlClient?
    var sinceMs: Int64 = 0
}

struct GateTicket {
    /// Waiting for the permit, or running.
    var calls: [GateCall] = []
    /// Calls whose checks were started and haven't answered.
    var running = 0
    var started = false
}

extension DaemonServer {
    /// `[queue] heavy_checks` (1 to 16) and `[queue] check_wait` ("1h"; "off"
    /// for no limit), from config.toml.
    func gateConfigure(heavyChecks: Int, checkWait: String) {
        checkGate.setLimit(min(max(heavyChecks, 1), 16))
        checkGate.maxWaitMs = Self.checkWaitSeconds(checkWait) * 1000
        // A raised limit lets the next ones through now.
        gateGranted(checkGate.regrant(nowMs: now()))
    }

    /// How long a check waits for its permit: 0 (no limit) for "0", "off",
    /// "none" or "false"; otherwise a span like "1h", "30m", "1h30m" or
    /// "90s"; anything else is an hour.
    static func checkWaitSeconds(_ text: String) -> Int {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: " ", with: "")
        if ["0", "off", "none", "false"].contains(t) { return 0 }
        guard !t.isEmpty, let m = try? NSRegularExpression(pattern: #"^(?:(\d+)h)?(?:(\d+)m(?:in)?)?(?:(\d+)s)?$"#)
            .firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), m.range.length > 0 else { return 3600 }
        func part(_ i: Int) -> Int {
            guard let r = Range(m.range(at: i), in: t) else { return 0 }
            return Int(t[r]) ?? 0
        }
        let secs = part(1) * 3600 + part(2) * 60 + part(3)
        return secs > 0 ? secs : 3600
    }

    /// verify_run for a pane cortlandd has a session for: its checks start
    /// once its repository's permit is free. Without `wait` the client hears
    /// at once whether they run or wait (and why); with it, the result, with
    /// `checks_wait_ms`.
    func gatedVerifyRun(_ client: ControlClient, session s: Session, callerPane: String?, wait: Bool,
                        full askedFull: Bool = false) {
        let fd = client.fd
        let pane = s.paneId
        var label = senderLabel(paneId: pane)
        if let ref = taskOfWorker(paneId: pane), let t = tasks[ref.id], !t.queueRoot.isEmpty { label = t.workers[ref.index].role }
        var call = GateCall()
        call.pane = pane
        // Without --wait the run was asked for, whoever stays to hear about it.
        if wait {
            if callerPane == pane { call.waiter = client }
            call.alive = { [weak self] in
                guard let c = self?.controlClients[fd] else { return false }
                return !c.closed
            }
        }
        call.done = { [weak self] response, waitedMs in
            guard wait, let self, let c = self.controlClients[fd], !c.closed else { return }
            var out = response
            if out["ok"]?.boolValue == true, case .object(var result)? = out["result"] {
                result["checks_wait_ms"] = .number(Double(waitedMs))
                out["result"] = .object(result)
            }
            self.replyControl(c, out)
        }
        if callerPane == pane { call.own = OwnRun(pane: pane, waiter: call.waiter) }
        var ownItem: QueueItem?
        if let ref = taskOfWorker(paneId: pane), let t = tasks[ref.id], !t.queueRoot.isEmpty,
           case .success(let item) = Queue.loadItem(Queue.queueDir(t.queueRoot), queueTaskItem(t)),
           item.workerId == t.workers[ref.index].id {
            ownItem = item
            call.own?.root = t.queueRoot
            call.own?.workerId = item.workerId
        }
        let full: (String) -> Void = { [weak self, call] _ in
            self?.gatedFull(call, client: fd, pane: pane, label: label, wait: wait)
        }
        // A queue item's own worker, not asking for every check: narrowed as
        // its report's checks would be.
        if !askedFull, let item = ownItem {
            let worktree = item.worktree
            return queueNarrowOr(call, base: item.baseCommit, worktree: worktree, started: { [weak self] _ in
                guard !wait, let self, let c = self.controlClients[fd], !c.closed else { return }
                self.replyControl(c, ipcOk(["status": .string("running"), "root": .string(worktree)]))
            }, full: full)
        }
        full("")
    }

    private func gatedFull(_ call: GateCall, client fd: Int32, pane: String, label: String, wait: Bool) {
        gatedChecks(call, label: label, joinRunning: true) { [weak self] granted, reason in
            guard !wait, let self, let c = self.controlClients[fd], !c.closed else { return }
            if !granted {
                // Answered now: they start when their turn comes.
                self.replyControl(c, ipcOk(["status": .string("waiting"), "reason": .string(reason)]))
                return
            }
            // Started (or starting) now. Run here: answered as before, from
            // the run. In a window: the run the permit waits on is the one
            // asked of it, so it's said here that it runs.
            if let now = self.findSession(paneId: pane), self.ownsChecks(now) {
                return self.runChecksFor(c, session: now, wait: false)
            }
            var result: [String: JSONValue] = ["status": .string("running")]
            if let now = self.findSession(paneId: pane), let root = self.gateCheckout(now) { result["root"] = .string(root) }
            self.replyControl(c, ipcOk(result))
        }
    }

    /// The checkout a session's checks run in, or nil outside a repository.
    func gateCheckout(_ s: Session) -> String? {
        let root = CheckGate.checkoutOf(s.checkoutDirectory)
        return root.isEmpty ? nil : root
    }

    /// Asks for `call.pane`'s permit. `entered(granted, reason)` says at once
    /// whether the checks start now or wait, and why. `joinRunning`: join
    /// checks already running in that worktree rather than wait for a run of
    /// its own after them.
    func gatedChecks(_ call: GateCall, label: String, joinRunning: Bool,
                     entered: ((Bool, String) -> Void)? = nil) {
        guard let s = findSession(paneId: call.pane) else {
            entered?(false, "")
            call.done(ipcFail("the worker's pane is gone, so its checks can't run"), 0)
            return
        }
        guard let root = gateCheckout(s) else {
            // Not in a repository: nothing to share a permit with, and the
            // checks say so themselves.
            entered?(true, "")
            gateLaunch(0, call, waitedMs: 0)
            return
        }
        gateEnter(call, worktree: root, label: label, joinRunning: joinRunning, entered: entered)
    }

    func gateEnter(_ call: GateCall, worktree: String, label: String, joinRunning: Bool,
                   entered: ((Bool, String) -> Void)?) {
        let checkout = Verify.cleanPath(worktree)
        let repo = CheckGate.repositoryIdentity(checkout)
        let t = now()
        let e = checkGate.enter(repo: repo, worktree: checkout, label: label, joinRunning: joinRunning, nowMs: t)
        gateTickets[e.ticket, default: GateTicket()].calls.append(call)
        let reason = checkGate.reason(e.ticket, nowMs: t)
        entered?(e.granted, reason)
        if !e.granted, call.waiter != nil, checkWaits[call.pane] == nil {
            let date = Date()
            checkWaits[call.pane] = CheckWait(since: date, seen: date)
            // The step is that wait now, not what its worker was doing.
            if let own = call.own { ownChecksMoved(own) }
        }
        // Granted now (new, or joining checks that run): they start. A call
        // joining a waiting ticket starts with it.
        if e.granted {
            if !e.joined { gateGranted([e.ticket]) } else { gateStart(e.ticket) }
        }
    }

    func gateGranted(_ tickets: [Int]) {
        for id in tickets {
            gateStart(id)
        }
    }

    /// Runs a granted ticket's calls that haven't started.
    func gateStart(_ id: Int) {
        guard let tk = checkGate.ticket(id), tk.granted else { return }
        let waited = max(0, tk.grantedMs - tk.askedMs)
        // Taken out first: a caller's done() below may come back into the
        // gate and change gateTickets.
        gateTickets[id, default: GateTicket()].started = true
        let calls = gateTickets[id]?.calls ?? []
        gateTickets[id]?.calls = []
        gateWaitsEnded(calls)
        var pending: [GateCall] = []
        for c in calls where c.alive() {
            guard c.launch != nil || findSession(paneId: c.pane) != nil else {
                c.done(ipcFail("the worker's pane is gone, so its checks can't run"), waited)
                continue
            }
            pending.append(c)
        }
        // Looked up again after those callbacks; one may have ended the ticket.
        guard gateTickets[id] != nil else {
            for c in pending { c.done(ipcFail("its checks were cancelled before they could start"), waited) }
            return
        }
        gateTickets[id]?.running += pending.count
        if gateTickets[id]?.running == 0 {
            // Nobody left to run them for: the permit goes to the next.
            gateTickets[id] = nil
            gateGranted(checkGate.leave(id, nowMs: now()))
            return
        }
        // All before the first starts: it may answer at once. Checks joined
        // began when their ticket got its permit.
        let since = currentEpochMs() - Int64(now() - tk.grantedMs)
        for i in pending.indices {
            // Its wait for a permit ends here, for its timeline.
            if !pending[i].item.isEmpty { queueNoteStep(pending[i].queueRoot, pending[i].item, "checks_started") }
            ownRunBegin(&pending[i], sinceMs: since)
        }
        for c in pending { gateLaunch(id, c, waitedMs: waited) }
        if !handedOff { Set(pending.map(\.queueRoot)).filter { !$0.isEmpty }.forEach { queueChanged($0) } }
    }

    func gateLaunch(_ id: Int, _ call: GateCall, waitedMs: Int) {
        let done = { [weak self] (response: [String: JSONValue]) in
            self?.ownRunEnd(call)  // before its caller hears, and asks
            call.done(response, waitedMs)
            if id != 0 { self?.gateCallEnded(id) }
        }
        if let launch = call.launch { return launch(done) }
        guard let s = findSession(paneId: call.pane) else {
            return done(ipcFail("the worker's pane is gone, so its checks can't run"))
        }
        if ownsChecks(s) { return runChecks(session: s, wait: true, answer: done) }
        // A queue item's, with no window to run them in: not_started tells it
        // from a window that closed while they ran (queueRunChecks).
        if !call.item.isEmpty, !queueHasWindow {
            return done(["ok": .bool(false), "error": .string("No window attached"), "no_window": .bool(true),
                         "not_started": .bool(true)])
        }
        // The permit is held until the window's run answers.
        forwardToWindow(nil, request: ["action": .string("verify_run"), "pane_id": .string(call.pane),
                                       "wait": .bool(true), "full": .bool(true)],
                        callerPane: nil, onResponse: done)
    }

    /// A call's checks answered: the permit goes once none of its calls run.
    func gateCallEnded(_ id: Int) {
        guard var ticket = gateTickets[id] else { return }
        ticket.running -= 1
        gateTickets[id] = ticket
        if ticket.running > 0 { return }
        // Joined meanwhile, not started yet.
        if !ticket.calls.isEmpty { return gateStart(id) }
        gateTickets[id] = nil
        gateGranted(checkGate.leave(id, nowMs: now()))
    }

    /// Gives up calls that waited past `check_wait`.
    func gateExpire() {
        guard let at = checkGate.nextDeadline, at <= now() else { return }
        let t = now()
        var why: [Int: String] = [:]
        var waited: [Int: Int] = [:]
        for repo in checkGate.repos {
            for tk in checkGate.tickets(repo: repo) where !tk.granted {
                waited[tk.id] = t - tk.askedMs
                why[tk.id] = "gave up after waiting \((t - tk.askedMs) / 1000)s for "
                    + "\((tk.repo as NSString).lastPathComponent)'s heavy checks (check_wait)"
            }
        }
        var expired: [Int] = []
        let granted = checkGate.expire(nowMs: t, expired: &expired)
        for id in expired {
            let ticket = gateTickets.removeValue(forKey: id) ?? GateTicket()
            let reason = why[id] ?? "gave up waiting for heavy checks"
            gateWaitsEnded(ticket.calls)
            for c in ticket.calls { c.done(ipcFail(reason), waited[id] ?? 0) }
        }
        gateGranted(granted)
    }

    /// Calls that left the line: their panes' waits are over.
    private func gateWaitsEnded(_ calls: [GateCall]) {
        for c in calls {
            guard let waiter = c.waiter, let wait = checkWaits.removeValue(forKey: c.pane) else { continue }
            queueSkipCheckWait(c.pane, from: wait.since, to: Self.stillWaits(waiter) ? Date() : wait.seen)
            if let own = c.own, !handedOff { ownChecksMoved(own) }
        }
    }

    private static func stillWaits(_ client: ControlClient) -> Bool { !client.closed && !isPeerHungUp(client.fd) }

    // MARK: - What the timeline says of the checks that run

    /// A pane's own checks got in line, began or ended. Only a queue item's
    /// worker's are its queue's news.
    private func ownChecksMoved(_ run: OwnRun) {
        ownChecksWatch()
        agentChanged(pane: run.pane)
        if !run.root.isEmpty { queueChanged(run.root) }
    }

    /// A verify that's stopped says nothing: looked for while any runs or is in line.
    private func ownChecksWatch() {
        guard !ownChecksWatched, !ownRuns.isEmpty || !checkWaits.isEmpty else { return }
        ownChecksWatched = true
        queueAfter(2000) { [weak self] in
            guard let self else { return }
            self.ownChecksWatched = false
            if self.handedOff { return }
            self.gateLookAtWaits()
            self.ownChecksWatch()
        }
    }

    func ownRunBegin(_ call: inout GateCall, sinceMs: Int64) {
        guard var run = call.own, call.ownRun == 0 else { return }
        run.sinceMs = sinceMs
        ownRunNext += 1
        call.ownRun = ownRunNext
        ownRuns[call.ownRun] = run
        if handedOff { return }
        ownRunSay(run)
    }

    func ownRunEnd(_ call: GateCall) {
        // After an upgrade, the new cortlandd says.
        guard let run = ownRuns.removeValue(forKey: call.ownRun), !handedOff else { return }
        ownRunSay(run)
    }

    private func ownRunSay(_ run: OwnRun) {
        if !run.root.isEmpty { pushDoing(pane: run.pane) }
        ownChecksMoved(run)
    }

    /// Not once its verify was stopped, or its session ended.
    func ownRunLive(_ run: OwnRun) -> Bool {
        findSession(paneId: run.pane).map { $0.exit == nil } == true
            && run.waiter.map(Self.stillWaits) != false
    }

    /// What only cortlandd knows of where an item is, for its timeline.
    func queueTimelineLive(_ root: String, _ it: QueueItem) -> QueueTimelineLive {
        var live = QueueTimelineLive()
        let pane = queueWorkerPane(it)
        if it.state == .running {
            if let wait = checkWaits[pane] { live.ownWaitMs = Int64(wait.since.timeIntervalSince1970 * 1000) }
            live.ownRunMs = ownRuns.values.filter { $0.root == root && $0.workerId == it.workerId && ownRunLive($0) }
                .map(\.sinceMs).min() ?? 0
            let session = findSession(paneId: pane)
            live.doing = session.map(doingNow) ?? [:]
            live.doingOnRow = session?.activity.doing?.kind.onRows ?? false
        } else if it.state == .checking {
            live.waitsForSlot = !queueCheckWait(root, it.id).isEmpty
            live.waitsForWindow = queueRunners[root]?.windowWaiting[it.id] != nil
        }
        if live.ownRunMs != 0 || (it.state == .checking && !live.waitsForSlot && !live.waitsForWindow) {
            live.progress = headlessChecksModel?.progress(pane: pane) ?? [:]
        }
        return live
    }

    /// The checks moved on: a queue item's step says how far they are.
    func queueChecksProgressed(_ model: HeadlessChecks) {
        if handedOff { return }
        var roots: Set<String> = []
        for s in orderedSessions() where ownsChecks(s) {
            let root = queueRootOf(parentOf[s.paneId])
            guard !root.isEmpty else { continue }
            let progress = model.progress(pane: s.paneId)
            if progress == checksProgress[s.paneId] ?? [:] { continue }
            checksProgress[s.paneId] = progress
            roots.insert(root)
        }
        roots.forEach { queueChanged($0) }
    }

    /// From the queue's clock, and with the look at the fixes: a wait whose
    /// caller went (its verify was stopped) ended when it was last seen.
    func gateLookAtWaits() {
        for (id, run) in ownRuns where !ownRunLive(run) {
            ownRuns[id] = nil
            ownRunSay(run)
        }
        let date = Date()
        for (pane, wait) in checkWaits {
            let waits = gateTickets.contains { id, ticket in
                checkGate.ticket(id)?.granted == false
                    && ticket.calls.contains { $0.pane == pane && $0.waiter.map(Self.stillWaits) == true }
            }
            if waits {
                checkWaits[pane]?.seen = date
            } else {
                checkWaits[pane] = nil
                queueSkipCheckWait(pane, from: wait.since, to: wait.seen)
                agentChanged(pane: pane)
                if let ref = taskOfWorker(paneId: pane), let root = tasks[ref.id]?.queueRoot, !root.isEmpty { queueChanged(root) }
            }
        }
    }

    /// A queue item's calls aren't wanted any more (dropped, retried, a newer
    /// report): those waiting go; checks already running finish, and what
    /// they find is dropped by their generation.
    func gateCancelItem(root: String, item: String) {
        var empty: [Int] = []
        for (id, var ticket) in gateTickets {
            let before = ticket.calls.count
            ticket.calls.removeAll { $0.item == item && $0.queueRoot == root }
            gateTickets[id] = ticket
            if ticket.calls.count != before, ticket.calls.isEmpty, ticket.running == 0 { empty.append(id) }
        }
        for id in empty {
            gateTickets[id] = nil
            gateGranted(checkGate.leave(id, nowMs: now()))
        }
    }

    /// Which ticket, if any, waits or runs for a worktree.
    func gateBusy(_ worktree: String) -> Bool { checkGate.ticketFor(worktree: Verify.cleanPath(worktree)) != 0 }
}
