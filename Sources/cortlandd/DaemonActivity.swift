import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import Foundation

// What a queue item's worker is doing right now, as its hooks say
// (AgentActivity): kept per session, in memory, for queue_show and the windows.
// The tests it ran are noted in its item's timeline: when, never what.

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
        if let since = ownRuns.values.filter({ $0.pane == session.paneId && ownRunLive($0) }).map(\.sinceMs).min() {
            return said(Queue.checksRunText, since)
        }
        return session.activity.doing.map { said($0.kind.phrase, $0.since) } ?? [:]
    }

    func agentDid(_ report: AgentActivity.Report, _ session: Session) {
        noteActivity(session) { $0.take(report, nowMs: currentEpochMs()) }
    }

    /// Its line goes with its turn, or once it needs the person.
    func activitySawState(_ session: Session, to state: AgentState) {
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
        // Its own checks end after it, when its pane isn't there to look up.
        if ownRuns.values.contains(where: { $0.pane == session.paneId }), let item = workedItem(session) { pushDoing(item) }
    }

    private func noteActivity(_ session: Session, _ change: (inout AgentActivity.Tracker) -> [AgentActivity.Tracker.TestRun]) {
        let was = session.activity.doing
        let tests = change(&session.activity)
        guard was != session.activity.doing || !tests.isEmpty, let item = workedItem(session) else { return }
        for run in tests {
            if let to = run.to, to - run.from < 1000 { continue }
            queueNoteStep(item.root, item.id, "tests", from: Date(timeIntervalSince1970: Double(run.from) / 1000),
                          at: run.to.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date(), unknown: run.to == nil)
        }
        if was != session.activity.doing { pushDoing(item) }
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
        }
    }
}
