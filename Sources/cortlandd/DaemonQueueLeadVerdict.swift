import CortlandCore
import CortlandDaemonProtocol
import Foundation

// A reviewer's send back past the automatic rounds: the item's lead decides it
// first, as it answers its worker's questions (DaemonQueueLead.swift). It sends
// it back (queue send-back --for), accepts it where you let an agent accept
// (queue accept --for), or leaves it to you (queue escalate). It's yours when
// the lead doesn't reply in time, its pane is gone, or it has used its own send
// backs, and whenever you act on it first.
extension DaemonServer {
    /// Gives the lead the item's verdict, the last in its review history.
    /// `route`: where the lead is (Queue.routeToLead).
    func queueGiveLeadVerdict(_ root: String, _ item: inout QueueItem, _ route: QueueLeadRoute) {
        let qdir = Queue.queueDir(root)
        if !route.movedTo.isEmpty { queueMoveLead(root, &item, to: route.movedTo, question: "") }
        let reviews = Queue.readReviews(qdir, item.id)
        let at = reviews.lastIndex { $0.objectValue?["action"]?.stringValue == "lead" }
        let current = at.flatMap { reviews[$0].objectValue } ?? [:]
        // The lead's turn: no card, no notification; the item says so.
        item.leadAsked = Queue.now(ms: true)
        item.leadDelivered = ""
        item.leadNote = ""
        _ = Queue.saveItem(qdir, item)
        let report = (try? String(contentsOfFile: Queue.reportPath(qdir, item.id), encoding: .utf8)) ?? ""
        let text = Queue.leadVerdict(
            item, verdict: current["text"]?.stringValue ?? item.verdictText,
            earlier: queueRoundsBefore(item, Array(reviews[..<(at ?? reviews.count)])), report: report,
            reportPath: Queue.reportPath(qdir, item.id), key: Queue.questionKey(item.leadAsked),
            mayAccept: Queue.reviewModeOf(item, configured: queueSettings.review) == .accept)
        var attrs: [(String, String)] = [("queue", item.id), ("kind", "verdict")]
        if !item.task.isEmpty { attrs.insert(("task", item.task), at: 0) }
        let lead = Queue.leadOf(item)
        deliverMail(to: lead, envelope: AgentMail.wrap(from: current["by"]?.stringValue ?? "Cortland", text, attributes: attrs),
                    tag: MailTag(root: root, item: item.id, kind: "verdict", stamp: item.leadAsked))
        logToTask(item.task, from: "Cortland", to: "lead", kind: "note",
                  text: "The verdict went to the stack's lead (pane \(shortIdOf(paneId: lead))) first.")
        queueStartClock()
        queueChanged(root)
    }

    /// The review history with your own send backs, which only the task's log
    /// has, in their place.
    private func queueRoundsBefore(_ item: QueueItem, _ reviews: [JSONValue]) -> [JSONValue] {
        var all = reviews.map { (at: Queue.time($0.objectValue?["at"]?.stringValue ?? "") ?? .distantPast, entry: $0) }
        for e in tasks[item.task]?.log ?? [] where e.kind == "feedback" && e.from == "you" {
            all.append((e.at, .object(["action": .string("person_sent_back"), "text": .string(e.text)])))
        }
        return all.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element.entry)
    }

    /// The lead's verdict is yours now, as today's review card; `note` shows
    /// beside the reviewer's text.
    func queueVerdictFallback(_ root: String, _ item: inout QueueItem, note: String, log: Bool = true) {
        item.leadAsked = ""
        item.leadDelivered = ""
        item.leadNote = note
        _ = Queue.saveItem(Queue.queueDir(root), item)
        if log { logToTask(item.task, from: "Cortland", to: "you", kind: "note", text: note.hasSuffix(".") ? note : note + ".") }
        queueNeedsYou(root, item, pane: queueWorkerPane(item), kind: "review",
                      reason: "Reviewed by agent: \(Queue.verdictLabel(item.verdict)). \(item.verdictText)")
    }

    /// You act on an item whose verdict the lead has: it's yours from now on,
    /// so the lead's late reply is refused.
    @discardableResult
    func queueTakeVerdict(_ root: String, _ found: QueueItem) -> QueueItem {
        guard Queue.leadHasVerdict(found) else { return found }
        var item = found
        item.leadAsked = ""
        item.leadDelivered = ""
        _ = Queue.saveItem(Queue.queueDir(root), item)
        queueChanged(root)
        return item
    }

    /// What the lead did with the verdict, in the item's review history.
    private func queueKeepLeadReview(_ root: String, _ id: String, round: Int, action: String, text: String,
                                     reply: String = "", why: String = "") {
        let qdir = Queue.queueDir(root)
        var entry: [String: JSONValue] = [
            "round": .number(Double(round)), "action": .string(action), "text": .string(text), "by": .string("lead"),
            "at": .string(Queue.now()),
        ]
        if !reply.isEmpty { entry["reply"] = .string(reply) }
        if !why.isEmpty { entry["why"] = .string(why) }
        Queue.writeReviews(qdir, id, Queue.readReviews(qdir, id) + [.object(entry)])
        queueChanged(root)
    }

    /// Why `item`'s verdict isn't the lead's to decide with `key`; "" when it is.
    private func queueLeadDecidesError(_ root: String, _ item: QueueItem, key: String) -> String {
        let id = item.id
        guard item.state == .review else { return "\(id)'s verdict is decided already (it's \(item.state.rawValue))" }
        guard Queue.leadHasVerdict(item) else {
            return "\(id)'s verdict is the person's now (\(item.leadNote.isEmpty ? "it went to them" : item.leadNote))"
        }
        if key.isEmpty || key != Queue.questionKey(item.leadAsked) {
            return "That isn't \(id)'s verdict now: reply to the latest one, with the command its message gives"
        }
        if queueRunner(root).updating.contains(id) {
            return "\(id) is being updated onto its base: try again once that's done"
        }
        return ""
    }

    /// The lead's one reply to a verdict: queue_send_back, queue_accept or queue_escalate.
    func queueLeadDecides(client: ControlClient, action: String, text: String, reply: String, key: String, root: String,
                          item found: QueueItem) {
        var item = found
        let id = item.id, round = max(1, item.reviewRound)
        let answer: ([String: JSONValue]) -> Void = { [weak self] o in
            if !client.closed { self?.replyControl(client, o) }
        }
        let error = queueLeadDecidesError(root, item, key: key)
        if !error.isEmpty { return answer(ipcFail(error)) }

        switch action {
        case "queue_escalate":
            logToTask(item.task, from: "lead", to: "you", kind: "escalate",
                      text: text + (reply.isEmpty ? "" : "\n\nProposed feedback, not sent: " + reply))
            queueKeepLeadReview(root, id, round: round, action: "lead_escalated", text: text, reply: reply)
            queueVerdictFallback(root, &item, note: "The lead escalated: \(Queue.shortReason(text, max: Queue.leadNoteMax))", log: false)
            answer(ipcOk(["id": .string(id), "escalated": .bool(true),
                          "note": .string("It's the person's now, with your note"
                              + (reply.isEmpty ? "" : " and the feedback you propose: they edit it and send it"))]))

        case "queue_accept":
            // Only where you let an agent sign off, in the item as you approved it.
            guard Queue.reviewModeOf(item, configured: queueSettings.review) == .accept,
                  Queue.privilegedTrusted(queueTrustStore, root: root, item: item).ok else {
                return answer(ipcFail("Accepting \(id) is the person's: escalate it."))
            }
            runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/\(item.branch)^{commit}"],
                        currentDirectory: root) { [weak self] git in
                guard let self else { return }
                guard case .success(var item) = Queue.loadItem(Queue.queueDir(root), id) else {
                    return answer(ipcFail("No queue item \(id)"))
                }
                // You may have acted meanwhile.
                let error = self.queueLeadDecidesError(root, item, key: key)
                if !error.isEmpty { return answer(ipcFail(error)) }
                let commit = git.succeeded ? git.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let held = self.queueWeakenedHold(root, item, commit: commit)
                if !held.isEmpty { return answer(ipcFail("Accepting \(id) is the person's: escalate it. \(held)")) }
                let e = self.queueAcceptItem(root, &item, by: "lead", text: text, commit: commit)
                if !e.isEmpty { return answer(ipcFail(e)) }
                self.queueKeepLeadReview(root, id, round: round, action: "lead_accepted", text: text)
                answer(ipcOk(["id": .string(id), "state": .string(item.state.rawValue), "accepted_commit": .string(commit)]))
            }

        default:
            // Its one reply, even while a gone worker is resumed for it.
            item.leadAsked = ""
            item.leadDelivered = ""
            _ = Queue.saveItem(Queue.queueDir(root), item)
            let sent: (String) -> Void = { [weak self] e in
                guard let self else { return }
                self.queueKeepLeadReview(root, id, round: round, action: "lead_sent_back", text: text, why: e)
                if e.isEmpty { return answer(ipcOk(["id": .string(id), "state": .string("running")])) }
                // As when the reviewer's own send back can't be delivered: yours.
                if case .success(var it) = Queue.loadItem(Queue.queueDir(root), id), it.state == .review {
                    self.queueVerdictFallback(root, &it, note: "The lead sent it back, but its worker couldn't be resumed: \(e)")
                }
                answer(ipcFail(e))
            }
            let e = queueSendBackItem(root, &item, by: "lead", text: text, done: sent)
            if !e.isEmpty { sent(e) }
            queueTick(root)
        }
    }
}
