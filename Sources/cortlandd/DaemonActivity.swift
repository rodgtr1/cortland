import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import Foundation

// What a queue item's worker is doing right now, as its hooks say
// (AgentActivity): kept per session, in memory, for queue_show and the windows.
// The tests it ran are noted in its item's timeline: when, never what.
// And what the agent of a fix is at, for the card of what it's fixing; and
// what every pane's agent does and is for, for the Agents panel and tooltips.

/// A queue item, by its repository's main checkout.
struct QueueItemRef: Hashable {
    let root, id: String
}

extension AgentActivity.Report {
    /// From an `agent_status` request; nil for anything a helper doesn't send.
    init?(_ o: [String: JSONValue]) {
        guard let event = o["event"]?.stringValue.flatMap(Event.init(rawValue:)) else { return nil }
        self.init(event, o["kind"]?.stringValue.flatMap(AgentActivity.Kind.init(rawValue:)), id: o["id"]?.stringValue ?? "",
                  agent: o["agent"]?.stringValue ?? "", background: o["background"]?.boolValue ?? false,
                  asyncMs: o["async_ms"]?.doubleValue, ms: o["ms"]?.doubleValue)
    }
}

extension DaemonServer {
    /// The queue item a session's agent works on; nil for any other, a reviewer's too.
    /// Kept once found: a dropped or retried item's task goes before the session does.
    private func workedItem(_ session: Session) -> QueueItemRef? {
        if let known = session.workedItem { return known }
        guard let ref = taskOfWorker(paneId: session.paneId), let task = tasks[ref.id], !task.queueRoot.isEmpty else { return nil }
        let id = queueTaskItem(task)
        guard !id.isEmpty, task.workers[ref.index].role == id else { return nil }
        session.workedItem = QueueItemRef(root: task.queueRoot, id: id)
        return session.workedItem
    }

    /// {text, since}, or empty when its agent doesn't say. Its own `verify`
    /// is that run, for any agent.
    func doingNow(_ session: Session) -> [String: JSONValue] {
        func said(_ text: String, _ since: Int64) -> [String: JSONValue] {
            ["text": .string(text), "since": .string(isoTimestamp(ms: since))]
        }
        if let since = ownRuns.values.filter({ $0.pane == session.paneId && !$0.root.isEmpty && ownRunLive($0) }).map(\.sinceMs).min() {
            return said(Queue.checksRunText, since)
        }
        return session.activity.doing.map { said($0.kind.phrase, $0.since) } ?? [:]
    }

    func agentDid(_ report: AgentActivity.Report, _ session: Session) {
        noteActivity(session) { $0.take(report, nowMs: currentEpochMs()) }
    }

    /// Its line goes with its turn, or once it needs the person.
    func activitySawState(_ session: Session, to state: AgentState) {
        agentChanged(pane: session.paneId)
        switch state {
        case .working: break
        case .ready:
            noteActivity(session) {
                $0.asked()
                return []
            }
        default: endActivity(session)
        }
    }

    /// Its turn or its program ended, or its session did, however: a test run
    /// that was going has no known length.
    func endActivity(_ session: Session) {
        noteActivity(session) { $0.ended() }
        agentChanged(pane: session.paneId)
        // Its own checks end after it, when its pane isn't there to look up.
        if ownRuns.values.contains(where: { $0.pane == session.paneId && !$0.root.isEmpty }), let item = workedItem(session) { pushDoing(item) }
    }

    private func noteActivity(_ session: Session, _ change: (inout AgentActivity.Tracker) -> [AgentActivity.Tracker.TestRun]) {
        let was = session.activity.doing
        let tests = change(&session.activity)
        if was != session.activity.doing { agentChanged(pane: session.paneId) }
        guard was != session.activity.doing || !tests.isEmpty, let item = workedItem(session) else { return }
        for run in tests {
            if let to = run.to, to - run.from < 1000 { continue }
            queueNoteStep(item.root, item.id, "tests", from: Date(timeIntervalSince1970: Double(run.from) / 1000),
                          at: run.to.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date(), unknown: run.to == nil)
        }
        if was != session.activity.doing {
            if session.activity.doing?.kind.onRows == true { rowsMaySay.insert(item) }
            pushDoing(item)
        }
    }

    /// The pane's own checks began or ended: its line is about them, or no more.
    func pushDoing(pane: String) {
        if let item = findSession(paneId: pane).flatMap(workedItem) { pushDoing(item) }
    }

    /// Tells the windows, at most every 200 ms for an item.
    private func pushDoing(_ item: QueueItemRef) {
        guard !handedOff, doingToPush.insert(item).inserted else { return }
        queueAfter(200) { [weak self] in
            guard let self else { return }
            self.doingToPush.remove(item)
            if self.handedOff { return }
            // A worker started again has a newer session than the one it replaces.
            let session = self.sessions.values.filter { $0.exit == nil && self.workedItem($0) == item }.max { $0.order < $1.order }
            self.pushStateEvent(["kind": .string("queue_activity"), "root": .string(item.root), "id": .string(item.id),
                                 "doing": .object(session.map(self.doingNow) ?? [:])])
            // Its row says tests and builds too, and one that came and went
            // since the last push may be on it.
            let now = session?.activity.doing.flatMap { $0.kind.onRows ? $0 : nil }
            let mayBeOn = self.rowsMaySay.remove(item) != nil
            if now != self.rowsSay[item] || (mayBeOn && now == nil) { self.queueChanged(item.root) }
            self.rowsSay[item] = now
        }
    }

    // MARK: - What a fix's agent is doing

    /// An integration view's `fix_agent`: {state: "working", text, since},
    /// {state: "waiting", since, ended?} (`ended`: its turn is over, else it
    /// asked something), or {state: "unknown"} when no hook has said. Empty
    /// once its program ended. Never the command.
    func fixAgentNow(pane: String) -> [String: JSONValue] {
        guard let s = findSession(paneId: pane), s.exit == nil else { return [:] }
        func working(_ text: String, _ since: Int64) -> [String: JSONValue] {
            ["state": .string("working"), "text": .string(text), "since": .string(isoTimestamp(ms: since))]
        }
        let ended = s.hookAuthoritative && s.agentState == .done
        // It needs the person, whatever still runs.
        if s.agentState == .ready || ended {
            var o: [String: JSONValue] = ["state": .string("waiting"), "since": .string(isoTimestamp(ms: s.agentStateChangedAtMs))]
            if ended { o["ended"] = .bool(true) }
            return o
        }
        if let checks = ownChecksNow(pane) { return working(checks.text, checks.since) }
        guard s.hookAuthoritative, s.agentState == .working else { return ["state": .string("unknown")] }
        return s.activity.doing.map { working($0.kind.phrase, $0.since) } ?? working("Working", s.agentStateChangedAtMs)
    }

    /// A pane's own checks, running or in line: cortlandd's to know, with hooks
    /// or without. nil for none.
    private func ownChecksNow(_ pane: String) -> (text: String, since: Int64)? {
        if let since = ownRuns.values.filter({ $0.pane == pane && ownRunLive($0) }).map(\.sinceMs).min() {
            return (Queue.checksRunText, since)
        }
        return checkWaits[pane].map { (Queue.checksWaitText, Int64($0.since.timeIntervalSince1970 * 1000)) }
    }

    /// Something of this pane's agent changed: the windows hear what it does
    /// now, and so does the card of what it's fixing, if it's a fix's.
    func agentChanged(pane: String) {
        agentWorkSoon()
        for (root, fixes) in queueFixes {
            for fix in fixes.branches.values where !fix.pane.isEmpty && fix.pane == pane { pushFix(root, fix.unit) }
        }
    }

    /// Tells the windows what the agent of `unit`'s fix is at, when that's
    /// news, at most every 200 ms. Empty once its pane closed. No `queue` event
    /// goes with it, so nothing is read again.
    func pushFix(_ root: String, _ unit: String) {
        let key = QueueItemRef(root: root, id: unit)
        guard !handedOff, fixesToPush.insert(key).inserted else { return }
        queueAfter(200) { [weak self] in
            guard let self else { return }
            self.fixesToPush.remove(key)
            if self.handedOff { return }
            let pane = self.queueFixes[root]?.branches.values.first { $0.unit == unit && !$0.pane.isEmpty }?.pane
            let agent = pane.map(self.fixAgentNow) ?? [:]
            guard agent != self.fixPushed[key] ?? [:] else { return }
            self.fixPushed[key] = agent.isEmpty ? nil : agent
            self.pushStateEvent(["kind": .string("queue_activity"), "root": .string(root), "unit": .string(unit), "agent": .object(agent)])
        }
    }

    // MARK: - What every agent is doing, and for what

    /// What a pane's agent is doing, {text, since}: empty once its turn ended,
    /// while it needs the person, or when it doesn't say. Never the command.
    private func agentDoing(_ s: Session) -> [String: JSONValue] {
        guard s.exit == nil, s.agentState != .ready, !s.hookAuthoritative || s.agentState == .working else { return [:] }
        let doing = ownChecksNow(s.paneId)
            ?? (s.hookAuthoritative ? s.activity.doing.map { ($0.kind.phrase, $0.since) } : nil)
        return doing.map { ["text": .string($0.text), "since": .string(isoTimestamp(ms: $0.since))] } ?? [:]
    }

    /// {doing?: {text, since}, for?: {as, id, title?, more?}, worker?: {text,
    /// since}}: `as` is fixing, working, reviewing or leads, the first that's
    /// so. `worker` is what a lead's worker is doing, once the lead's own turn
    /// is over. All from memory.
    private func agentWork(_ s: Session) -> [String: JSONValue] {
        guard s.exit == nil else { return [:] }
        let pane = s.paneId
        var out: [String: JSONValue] = [:]
        let doing = agentDoing(s)
        if !doing.isEmpty { out["doing"] = .object(doing) }
        func isFor(_ what: String, _ id: String, _ title: String, more: Int = 0) {
            var o: [String: JSONValue] = ["as": .string(what), "id": .string(id)]
            if !title.isEmpty { o["title"] = .string(title) }
            if more > 0 { o["more"] = .number(Double(more)) }
            out["for"] = .object(o)
        }
        if let fix = queueFixes.values.flatMap(\.branches.values).filter({ $0.pane == pane }).min(by: { $0.unit < $1.unit }) {
            isFor("fixing", fix.unit, fix.title)
            return out
        }
        if let ref = taskOfWorker(paneId: pane), let t = tasks[ref.id], !t.done, !t.queueRoot.isEmpty {
            let id = queueTaskItem(t)
            if !id.isEmpty {
                isFor(t.workers[ref.index].role == id ? "working" : "reviewing", id, queueTitles[t.queueRoot]?[id] ?? "")
                return out
            }
        }
        // The one furthest along: a worker at it, then under way, then to
        // start, then a draft; the first in the queue's order.
        func rank(_ state: QueueState) -> Int {
            state == .running ? 0 : Queue.started(state) ? 1 : state == .draft ? 3 : 2
        }
        let led = queueLeadWork.sorted { $0.key < $1.key }.flatMap(\.value).filter { $0.pane.lowercased() == pane }.flatMap(\.items)
        guard let first = led.min(by: { rank($0.state) < rank($1.state) }) else { return out }
        isFor("leads", first.id, first.title, more: led.count - 1)
        if first.state == .running, s.agentState != .working, s.agentState != .ready,
           let worker = tasks[first.task]?.workers.first(where: { $0.id == first.worker })?.paneID,
           let its = findSession(paneId: worker.uuidString).map(agentDoing), !its.isEmpty {
            out["worker"] = .object(its)
        }
        return out
    }

    /// Every pane's that has any, for a window that attaches: it has been told
    /// these.
    func agentWorkNow() -> [String: [String: JSONValue]] {
        agentWorkTold = Dictionary(sessions.values.map { ($0.paneId, agentWork($0)) }.filter { !$0.1.isEmpty }) { a, _ in a }
        return agentWorkTold
    }

    /// Tells the window, within 200 ms, of the panes whose agent's work
    /// changed: {} for one with nothing any more.
    func agentWorkSoon() {
        guard !agentWorkDue, !handedOff else { return }
        agentWorkDue = true
        queueAfter(200) { [weak self] in
            guard let self else { return }
            self.agentWorkDue = false
            if self.handedOff { return }  // the new cortlandd says
            let was = self.agentWorkTold, now = self.agentWorkNow()
            var changed = now.filter { was[$0.key] != $0.value }
            for pane in was.keys where now[pane] == nil { changed[pane] = [:] }
            if changed.isEmpty { return }
            self.pushStateEvent(["kind": .string("agent_work"), "panes": .object(changed.mapValues { .object($0) })])
        }
    }
}
