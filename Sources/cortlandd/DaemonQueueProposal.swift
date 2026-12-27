import CortlandCore
import CortlandDaemonProtocol
import Foundation

// Proposed plans (docs/queue.md in the Linux repository, "Proposed plans";
// tools/daemon/daemonqueue_rpc.cpp there): queue_propose from an agent's
// pane, and the person's Add, Change and Discard from the panel (queue
// proposal add|change|discard).
extension DaemonServer {
    /// A proposal's preview for queue_list: Queue.proposalPreview plus
    /// whether its pane is still open (Change), and what the preview's pickers
    /// start from: [queue]'s defaults, the hands-off modes, what's installed.
    func queueProposalLive(_ preview: [String: JSONValue]) -> [String: JSONValue] {
        var o = preview
        let pane = o["pane"]?.stringValue ?? ""
        let open = !pane.isEmpty && findSession(paneId: pane).map { $0.exit == nil } == true
        o["pane_open"] = .bool(open)
        if open { o["pane_label"] = .string(senderLabel(paneId: pane)) }
        let installed: (String) -> Bool = { [weak self] in self?.queueCliInstalled($0) ?? false }
        let worker = queueSettings.worker
        let configuredReviewer = queueSettings.reviewer.trimmingCharacters(in: .whitespacesAndNewlines)
        o["default_worker"] = .string(worker)
        o["default_reviewer"] = .string(configuredReviewer.isEmpty
            ? Queue.defaultReviewer(worker, installed: installed) : configuredReviewer)
        o["default_review"] = .string(Queue.reviewModeOf(QueueItem(), configured: queueSettings.review).rawValue)
        o["hands_off"] = .string(Queue.defaultHandsOff(queueSettings.review))
        o["modes"] = .array(Queue.handsOffJSON())
        let choices = Queue.agentChoices(installed: installed)
        o["choices"] = .array(choices.map { .string($0) })
        // Who reviews each worker when the reviewer is left to [queue].
        var workers = choices + [worker]
        for ph in o["phases"]?.arrayValue ?? [] {
            workers.append(ph.objectValue?["suggested"]?.objectValue?["worker"]?.stringValue ?? "")
        }
        var autoReviewer: [String: JSONValue] = [:]
        for w in workers {
            let w = w.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !w.isEmpty else { continue }
            autoReviewer[w] = .string(configuredReviewer.isEmpty ? Queue.defaultReviewer(w, installed: installed) : configuredReviewer)
        }
        o["auto_reviewer"] = .object(autoReviewer)
        return o
    }

    /// Every proposal of the queue that reads, previewed, oldest first.
    func queueProposalsJSON(_ root: String) -> [JSONValue] {
        Queue.loadProposals(Queue.queueDir(root)).compactMap { p in
            guard case .success(let preview) = Queue.proposalPreview(p) else { return nil }
            return .object(queueProposalLive(preview))
        }
    }

    func queueProposal(client: ControlClient, action: String, req: [String: JSONValue], root: String,
                       agent: Bool, adder: String) {
        let qdir = Queue.queueDir(root)
        func reply(_ o: [String: JSONValue]) { replyControl(client, o) }
        func fail(_ e: String) { replyControl(client, ipcFail(e)) }

        if action == "queue_propose" {
            for k in ["fix_of", "after", "worker", "ready", "title", "done_when", "after_mode", "paths", "tests",
                      "distinct", "uncertain", "check"] where req[k] != nil {
                return fail("queue propose takes the plan only (--file plan.md or -): its fields go in its front matter")
            }
            let text = req["text"]?.stringValue ?? ""
            // Validated as queue add would take it from this pane; nothing is created.
            let check = queueAdd(root: root, req: ["text": .string(text)], agent: agent, adder: adder,
                                 restricted: client.restricted, dryRun: true)
            guard check["ok"]?.boolValue == true else { return reply(check) }
            var p = QueueProposal()
            p.id = Queue.newProposalId { FileManager.default.fileExists(atPath: Queue.proposalPath(qdir, $0)) }
            if p.id.isEmpty { return fail("Couldn't choose a proposal id") }
            p.pane = adder
            p.restricted = client.restricted
            p.text = text
            p.created = Queue.now(ms: true)
            if case .failure(let e) = Queue.saveProposal(qdir, p) { return fail(e.message) }
            // One pending plan per pane: this one replaces what it proposed before.
            var replaced: [JSONValue] = []
            if !p.pane.isEmpty {
                for old in Queue.loadProposals(qdir) where old.id != p.id && old.pane == p.pane {
                    if Queue.removeProposal(qdir, old.id) { replaced.append(.string(old.id)) }
                }
            }
            queueChanged(root)
            let res = check["result"]?.objectValue ?? [:]
            var out: [String: JSONValue] = [
                "proposal": .string(p.id), "title": res["title"] ?? .string(""), "phases": res["phases"] ?? .number(1),
                "file": .string(Queue.proposalPath(qdir, p.id)),
                "note": .string("Proposed: the person previews it in the queue panel, chooses the workers, reviewers and "
                    + "how hands-off, and adds it. Nothing is added until they do. If they want changes, it comes to "
                    + "this pane; propose again to replace it"),
            ]
            if !replaced.isEmpty { out["replaced"] = .array(replaced) }
            return reply(ipcOk(out))
        }

        // The rest is the person's, from the panel (agentMay refuses agents).
        if agent { return fail("Not from an agent's pane: adding a proposed plan is the person's") }
        let id = (req["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let p: QueueProposal
        switch Queue.loadProposal(qdir, id) {
        case .failure(let e): return fail(e.message)
        case .success(let loaded): p = loaded
        }
        let live = !p.pane.isEmpty && findSession(paneId: p.pane).map { $0.exit == nil } == true
        func tellPane(_ kind: String, _ text: String, item: String = "") {
            guard live else { return }
            deliverMail(to: p.pane, envelope: AgentMail.wrap(from: "the person", text,
                                                             attributes: [("proposal", p.id), ("kind", kind)]),
                        tag: item.isEmpty ? MailTag() : MailTag(root: root, item: item, kind: "proposal"))
        }

        if action == "queue_proposal_discard" {
            guard Queue.removeProposal(qdir, p.id) else { return fail("Couldn't remove proposed plan \(p.id)") }
            queueChanged(root)
            return reply(ipcOk(["proposal": .string(p.id), "discarded": .bool(true)]))
        }

        if action == "queue_proposal_change" {
            guard live else { return fail("The pane that proposed \(p.id) is closed: Add it as it is, or Discard it") }
            let text = (req["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            tellPane("proposal_change", "The person wants changes\(text.isEmpty ? "." : ": " + text)\n\n(To your proposed "
                + "plan \(p.id). Propose the revised plan with cortland-ctl queue propose; it replaces this one.)")
            return reply(ipcOk(["proposal": .string(p.id), "sent": .bool(true), "pane": .string(p.pane)]))
        }

        // queue_proposal_add: the person's choices. A hands-off mode sets
        // review, after_mode and whether every phase is marked ready; review
        // and after_mode given on their own win over it. A phase the plan has
        // waiting for a merge keeps that whatever the mode.
        var mode: QueueHandsOff?
        if let m = req["mode"]?.stringValue, !m.isEmpty {
            mode = Queue.handsOffMode(m)
            if mode == nil { return fail("mode is check, signoff or overnight") }
        }
        var review = mode?.review
        if req["review"] != nil {
            review = QueueReviewMode(name: req["review"]?.stringValue ?? "")
            if review == nil { return fail("review is suggest, send_back, accept or off") }
        }
        var afterMode = mode?.afterMode
        let afterModeGiven = req["after_mode"] != nil
        if afterModeGiven {
            afterMode = QueueAfterMode(rawValue: req["after_mode"]?.stringValue ?? "")
            if afterMode == nil { return fail("after_mode is accept, checks or merged") }
        }
        let sandbox = req["sandbox"]?.boolValue ?? true
        let ready = mode?.ready ?? (req["ready"]?.boolValue ?? false)
        // Worker and reviewer per phase: phases[i]'s, else the request's, else
        // what the agent suggested when it's one of Cortland's choices (what
        // the preview preselects); "" is [queue]'s. A suggestion that isn't
        // listed is never taken unasked: the person didn't see it in full.
        let preview: [String: JSONValue]
        switch Queue.proposalPreview(p) {
        case .failure(let e): return fail(e.message)
        case .success(let v): preview = v
        }
        let phases = preview["phases"]?.arrayValue ?? []
        let chosen = req["phases"]?.arrayValue ?? []
        let offered = queueProposalLive(preview)
        var listed = Set([offered["default_worker"]?.stringValue ?? "", offered["default_reviewer"]?.stringValue ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        for c in offered["choices"]?.arrayValue ?? [] { listed.insert((c.stringValue ?? "").trimmingCharacters(in: .whitespaces)) }
        for c in (offered["auto_reviewer"]?.objectValue ?? [:]).values {
            listed.insert((c.stringValue ?? "").trimmingCharacters(in: .whitespaces))
        }
        listed.remove("")
        var notTaken: [String] = []
        func pick(_ i: Int, _ key: String) -> String {
            let c = i < chosen.count ? chosen[i].objectValue ?? [:] : [:]
            if let v = c[key] { return (v.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            if let v = req[key] { return (v.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            let ph = i < phases.count ? phases[i].objectValue ?? [:] : [:]
            let s = (ph["suggested"]?.objectValue?[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty || listed.contains(s) { return s }
            notTaken.append("phase \(i + 1)'s \(key) \(s)")
            return ""
        }
        let person: (inout QueueItem, Int) -> Void = { it, i in
            it.worker = pick(i, "worker")
            it.reviewBy = pick(i, "review_by")
            if let review { it.review = review.rawValue }
            if let afterMode, afterModeGiven || it.afterMode != .merged { it.afterMode = afterMode }
            it.sandbox = sandbox
        }
        // The proposing pane leads it, while it's open; else nobody does.
        var res = queueAdd(root: root, req: ["text": .string(p.text), "ready": .bool(ready)], agent: true,
                           adder: live ? p.pane : "", restricted: p.restricted,
                           leaderless: !p.pane.isEmpty && !live, person: person)
        guard res["ok"]?.boolValue == true else { return reply(res) }
        Queue.removeProposal(qdir, p.id)
        var out = res["result"]?.objectValue ?? [:]
        out["proposal"] = .string(p.id)
        if let mode { out["mode"] = .string(mode.key) }
        if !notTaken.isEmpty {
            out["note"] = .string("Not one of Cortland's choices, so [queue]'s was used instead of the agent's suggestion: "
                + notTaken.joined(separator: "; ") + ". To run it anyway, name it with --worker or --review-by")
        }
        res["result"] = .object(out)
        let ids = (out["items"]?.arrayValue ?? [out["id"] ?? .string("")]).compactMap(\.stringValue).filter { !$0.isEmpty }
        let stackId = out["stack"]?.stringValue ?? ""
        let what = stackId.isEmpty ? ids.joined(separator: ", ") : "\(stackId) (\(ids.joined(separator: ", ")))"
        let leads = out["lead"]?.stringValue == p.pane
            ? " You lead it: its workers' questions come to this pane first." : ""
        tellPane("proposal_added", "The person added your proposed plan \(p.id) to the queue: \(what).\(leads)",
                 item: ids.first ?? "")
        queueChanged(root)
        queueTick(root)
        reply(res)
    }
}
