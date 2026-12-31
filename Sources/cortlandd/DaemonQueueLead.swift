import CortlandCore
import CortlandDaemonProtocol
import Foundation

// The queue's lead and its questions, phase 4 (docs/queue.md in the Linux
// repository, "The lead", "Change the lead" and "Ask an agent";
// tools/daemon/daemonqueue_review.cpp and daemonqueue_rpc.cpp there). A
// worker's question goes to its item's lead first (the planning agent's
// pane), following its conversation into a new pane, else to you with why;
// the lead answers it (queue answer) or hands it to you (queue escalate);
// you change the lead (queue set-lead), correct its answer (queue
// overrule), or ask an agent to draft yours (queue_ask_agent, queue draft).
extension DaemonServer {
    // MARK: - A worker's question

    /// The lead's pane as a question finds it.
    func queueLeadPaneState(_ item: QueueItem, workerPane: String) -> QueueLeadPane {
        let lead = Queue.leadOf(item)
        let s = lead.isEmpty ? nil : findSession(paneId: lead)
        var lp = QueueLeadPane()
        lp.live = s != nil && s?.exit == nil && lead != workerPane
        lp.agent = lp.live && (s?.runsAgent ?? false)
        if !lp.live { lp.sameConversation = queueSameConversation(item, workerPane: workerPane) }
        return lp
    }

    /// queue_list's (a stack's) and queue_show's lead_pane: the pane the item's
    /// questions go to, or its lead's own when they'd come to you; nil with no
    /// lead. Reading it moves nothing. While a new lead starts, it's that one's,
    /// with how far it is; `new_lead` says one can be started.
    func queueLeadPaneJSON(_ root: String, _ item: QueueItem) -> JSONValue? {
        let lead = Queue.leadOf(item)
        guard !lead.isEmpty else { return nil }
        let state = queueLeadPaneState(item, workerPane: queueWorkerPane(item))
        let route = Queue.routeToLead(item, state)
        let movedTo = route.movedTo
        let moved = !movedTo.isEmpty
        let pane = moved ? movedTo : lead
        var o: [String: JSONValue] = ["pane": .string(pane), "label": .string(senderLabel(paneId: pane)),
                                      "open": .bool(moved || state.live), "agent": .bool(moved || state.agent)]
        if moved { o["moved"] = .bool(true) }
        if !moved, let n = queueStartingLead(root, lead) {
            if !n.pane.isEmpty {
                let s = findSession(paneId: n.pane)
                o["pane"] = .string(n.pane)
                o["label"] = .string(senderLabel(paneId: n.pane))
                o["open"] = .bool(true)
                o["agent"] = .bool(s?.exit == nil && s?.runsAgent == true)
            }
            o["starting"] = .object(["step": .string(n.pane.isEmpty ? "gathering" : "reading"),
                                     "discussion": .bool(n.discussion), "items": .number(Double(n.items)),
                                     "since": .string(n.since)])
        } else if !route.toLead {
            o["new_lead"] = .bool(true)
        }
        return .object(o)
    }

    /// A repository's queue, or a pane that may lead in it, changed: the window
    /// hears which panes lead what, if that's new. Only the window: a pane's own
    /// socket never says.
    func queueLeadsChanged(_ root: String) {
        guard queueLeadsStale.insert(root).inserted else { return }
        // After what brought us here, and once for a burst.
        checksLater.append { [weak self] in
            guard let self else { return }
            self.queueLeadsStale.remove(root)
            let items = self.queueEnabled ? Queue.loadItems(Queue.queueDir(root)) : []
            let titles = Dictionary(items.filter { $0.state != .done && $0.state != .dropped }.map { ($0.id, $0.title) }) { a, _ in a }
            if titles != self.queueTitles[root] ?? [:] {
                self.queueTitles[root] = titles
                self.agentWorkSoon()
            }
            let new = self.queueLeadWorkNow(root, items)
            guard new != self.queueLeadWork[root] ?? [] else { return }
            self.queueLeadWork[root] = new
            self.agentWorkSoon()
            self.pushStateEvent(["kind": .string("queue_leads"), "leads": self.queueLeadsJSON()])
        }
    }

    private func queueLeadWorkNow(_ root: String, _ items: [QueueItem]) -> [QueueLeadWork] {
        let qdir = Queue.queueDir(root)
        return Queue.leadWork(root: root, items: items, stackTitle: { id in
            if case .success(let st) = Queue.loadStack(qdir, id) { return st.title }
            return ""
        }, leadPane: { it in
            guard let o = self.queueLeadPaneJSON(root, it)?.objectValue, o["open"]?.boolValue == true,
                  let pane = o["pane"]?.stringValue else { return nil }
            return (pane, o["label"]?.stringValue ?? "")
        })
    }

    /// Every repository's, for the window.
    func queueLeadsJSON() -> JSONValue {
        .array(queueLeadWork.sorted { $0.key < $1.key }.flatMap(\.value).map(\.json))
    }

    /// An agent started or stopped in a session: a state change alone isn't
    /// that, so a lead's turns don't reload the queue.
    func queueLeadSawState(_ session: Session) {
        let runs = session.runsAgent
        guard runs != session.ranAgent else { return }
        session.ranAgent = runs
        queueLeadChanged(session)
    }

    /// A session's agent came or went, it closed, or it was renamed: the
    /// queues it leads, or whose lead's conversation it has, say so (lead_pane).
    func queueLeadChanged(_ session: Session) {
        guard queueEnabled, !queueRunners.isEmpty else { return }
        let pane = session.paneId
        let conversation = Queue.launchConversation((session.meta["argv"]?.arrayValue ?? []).compactMap(\.stringValue))
        // After what brought us here: the session may still be on its way out.
        checksLater.append { [weak self] in
            guard let self else { return }
            for root in self.queueRunners.keys where Queue.loadItems(Queue.queueDir(root)).contains(where: {
                $0.state != .done && $0.state != .dropped && !Queue.leadOf($0).isEmpty
                    && (Queue.leadOf($0) == pane || (!conversation.isEmpty && $0.leadConversation == conversation))
            }) {
                self.queueChanged(root)
            }
        }
    }

    /// A worker's question: to its item's lead first, else yours with why.
    /// `question` is the whole question.
    func queueRouteQuestion(_ root: String, _ item: inout QueueItem, workerPane: String, question: String) {
        let qdir = Queue.queueDir(root)
        let route = Queue.routeQuestion(item, queueLeadPaneState(item, workerPane: workerPane))
        if !route.toLead {
            if !route.why.isEmpty {
                item.leadNote = route.why
                _ = Queue.saveItem(qdir, item)
                queueAppendAnswer(qdir, item.id, [
                    "by": .string("Cortland"), "kind": .string("fallback"), "text": .string(route.why),
                    "question": .string(question), "question_at": .string(queueOpenQuestion(item).at),
                ])
                logToTask(item.task, from: "Cortland", to: "you", kind: "note", text: route.why + ".")
            }
            queueNeedsYou(root, item, pane: workerPane)
            return
        }
        if !route.movedTo.isEmpty { queueMoveLead(root, &item, to: route.movedTo, question: question) }
        let askPane = Queue.leadOf(item)
        // The lead's turn: no card, no notification; the item says so.
        item.leadAsked = Queue.now(ms: true)
        item.leadDelivered = ""
        _ = Queue.saveItem(qdir, item)
        var attrs: [(String, String)] = [("queue", item.id), ("kind", "question")]
        if !item.task.isEmpty { attrs.insert(("task", item.task), at: 0) }
        // Typed in once the lead's turn has ended with nothing in its input
        // box; until its agent takes it, it's on its way (lead_delivered).
        let key = Queue.questionKey(queueOpenQuestion(item).at)
        deliverMail(to: askPane,
                    envelope: AgentMail.wrap(from: senderLabel(paneId: workerPane),
                                             Queue.leadQuestion(item, question: question, key: key), attributes: attrs),
                    tag: MailTag(root: root, item: item.id, kind: "question", stamp: item.leadAsked))
        logToTask(item.task, from: "Cortland", to: "lead", kind: "note",
                  text: "The question went to the stack's lead (pane \(shortIdOf(paneId: askPane))) first.")
        queueStartClock()
        queueChanged(root)
    }

    /// The worker asked again before its last question was answered: the new
    /// one takes its place, with its own key and time. It goes where the last
    /// one is: to the lead while the lead has it, else to you.
    func queueAskedAgain(_ root: String, _ item: inout QueueItem, workerPane: String, question: String) {
        let leadHasIt = !item.leadAsked.isEmpty
        guard Queue.apply(&item, .answer), Queue.apply(&item, .ask, reason: Queue.shortReason(question)) else { return }
        _ = Queue.saveItem(Queue.queueDir(root), item)
        if leadHasIt {
            queueRouteQuestion(root, &item, workerPane: workerPane, question: question)
        } else {
            queueNeedsYou(root, item, pane: workerPane)
        }
    }

    /// The lead's agent conversation, from what Cortland launched its pane
    /// with, else what its own telemetry says its transcript is. The lead is
    /// who it says it is here; another pane takes over only by its launch.
    func queueLeadConversation(_ leadPane: String) -> (conversation: String, workspace: String) {
        let pane = leadPane.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pane.isEmpty, pane.lowercased() != Queue.noLead, let s = findSession(paneId: pane), s.exit == nil else {
            return ("", "")
        }
        let argv = (s.meta["argv"]?.arrayValue ?? []).compactMap(\.stringValue)
        var conversation = Queue.launchConversation(argv)
        if conversation.isEmpty { conversation = Queue.transcriptConversation(s.logPath ?? "") }
        // Its sandbox's, which a new lead in its place gets too (queueNewLead).
        // Not where its conversation is: that's in the real home either way.
        return (conversation, s.sandbox?.workspace ?? "")
    }

    /// The other live panes running an agent Cortland itself launched into
    /// the lead's conversation: never the old lead's, the worker's, or any
    /// task's worker's or reviewer's.
    func queueSameConversation(_ item: QueueItem, workerPane: String) -> [String] {
        guard !item.leadConversation.isEmpty else { return [] }
        let old = Queue.leadOf(item)
        var out: [String] = []
        for s in orderedSessions() where s.exit == nil && s.runsAgent {
            let pane = s.paneId
            if pane.isEmpty || pane == old || pane == workerPane || out.contains(pane) { continue }
            if taskOfWorker(paneId: pane) != nil { continue }
            // Only what Cortland launched the pane with counts, never what the
            // pane reports about itself.
            let argv = (s.meta["argv"]?.arrayValue ?? []).compactMap(\.stringValue)
            if Queue.launchConversation(argv) == item.leadConversation { out.append(pane) }
        }
        return out
    }

    /// The lead followed its conversation into `to`: lead: moves there on the
    /// item, its stack, and the stack's unfinished items that had it.
    func queueMoveLead(_ root: String, _ item: inout QueueItem, to: String, question: String) {
        let qdir = Queue.queueDir(root)
        let from = Queue.leadOf(item)
        item.lead = to
        _ = Queue.saveItem(qdir, item)
        if !item.stack.isEmpty {
            if case .success(var st) = Queue.loadStack(qdir, item.stack),
               st.lead.trimmingCharacters(in: .whitespacesAndNewlines) == from {
                st.lead = to
                _ = Queue.saveStack(qdir, st)
            }
            for var x in Queue.loadItems(qdir) where x.id != item.id && x.stack == item.stack {
                if x.state == .done || x.state == .dropped || Queue.leadOf(x) != from { continue }
                x.lead = to
                _ = Queue.saveItem(qdir, x)
            }
        }
        let text = Queue.leadMovedText(shortIdOf(paneId: from), shortIdOf(paneId: to))
        queueAppendAnswer(qdir, item.id, [
            "by": .string("Cortland"), "kind": .string("lead_moved"), "text": .string(text),
            "question": .string(question), "from": .string(from), "to": .string(to),
        ])
        logToTask(item.task, from: "Cortland", to: "lead", kind: "note", text: text)
    }

    /// The worker's latest question (its task log's) and when it was asked
    /// (ISO with ms): what a reply or a draft is for. Empty when the task's
    /// log has none. A task not loaded (after a restart) is read from its file.
    func queueOpenQuestion(_ item: QueueItem, root: String = "") -> (text: String, at: String) {
        guard !item.task.isEmpty else { return ("", "") }
        var log = tasks[item.task]?.log
        if log == nil, !root.isEmpty {
            let file = TaskBoard.tasksDirectory(repositoryRoot: root, directory: root)
                .appendingPathComponent(item.task + ".md").path
            log = TaskBoard.loadFullTask(fromFile: file, expectedID: item.task)?.log
        }
        guard let e = log?.last(where: { $0.kind == "question" }) else { return ("", "") }
        return (e.text, Queue.now(ms: true, at: e.at))
    }

    /// The lead's question is yours now (it didn't answer in time, its pane
    /// closed, or it escalated): `note` shows above the question. An
    /// escalation may come with the `reply` the lead proposes you send.
    func queueLeadFallback(_ root: String, _ item: inout QueueItem, note: String, kind: String, by: String,
                           text: String = "", reply: String = "") {
        let qdir = Queue.queueDir(root)
        let (question, questionAt) = queueOpenQuestion(item, root: root)
        item.leadAsked = ""
        item.leadDelivered = ""
        item.leadNote = note
        if kind == "escalate" { Queue.clearUnsentQuestion(&item) }
        _ = Queue.saveItem(qdir, item)
        // Which question it's about: the drawer shows an escalation as the
        // lead's advice on that question only (queueLeadAdvice).
        var entry: [String: JSONValue] = ["by": .string(by), "kind": .string(kind),
                                          "text": .string(text.isEmpty ? note : text)]
        if !reply.isEmpty { entry["reply"] = .string(reply) }
        if !question.isEmpty { entry["question"] = .string(question) }
        if !questionAt.isEmpty { entry["question_at"] = .string(questionAt) }
        queueAppendAnswer(qdir, item.id, entry)
        logToTask(item.task, from: by == "lead" ? "lead" : "Cortland", to: "you",
                  kind: kind == "escalate" ? "escalate" : "note",
                  text: (text.isEmpty ? note + "." : text) + (reply.isEmpty ? "" : "\n\nProposed reply, not sent: " + reply))
        queueNeedsYou(root, item, pane: queueWorkerPane(item))
    }

    /// From the clock: a question or verdict the lead has goes to you once its pane is
    /// gone or it's past [queue] lead_timeout.
    func queueCheckLead(_ root: String, _ it: inout QueueItem, now date: Date) {
        let verdict = Queue.leadHasVerdict(it)
        guard it.state == .blocked || verdict, !it.leadAsked.isEmpty else { return }
        let lead = findSession(paneId: Queue.leadOf(it))
        let why = lead == nil || lead?.exit != nil ? "The lead's pane closed before it answered"
            : Queue.leadTimeoutReason(it, now: date, timeout: queueSettings.leadTimeout)
        if why.isEmpty { return }
        if verdict { return queueVerdictFallback(root, &it, note: why) }
        queueLeadFallback(root, &it, note: why, kind: "fallback", by: "Cortland")
    }

    /// Once per repository: a question or verdict a lead got before this cortlandd,
    /// whose pane is gone, is yours. (One whose lead is still open waits on
    /// lead_timeout.)
    func queueRecoverLeadQuestions(_ root: String) {
        for var it in Queue.loadItems(Queue.queueDir(root))
        where !it.leadAsked.isEmpty && (it.state == .blocked || Queue.leadHasVerdict(it)) {
            if let asked = Queue.time(it.leadAsked), Int64(asked.timeIntervalSince1970 * 1000) >= queueSinceMs { continue }
            if let lead = findSession(paneId: Queue.leadOf(it)), lead.exit == nil { continue }
            let note = "The lead stopped: Cortland restarted before it answered"
            if Queue.leadHasVerdict(it) {
                queueVerdictFallback(root, &it, note: note)
            } else {
                queueLeadFallback(root, &it, note: note, kind: "fallback", by: "Cortland")
            }
        }
    }

    // MARK: - The lead's reply: queue answer | escalate, and what it decides of a verdict

    /// The repository whose queue item `matches` accepts, as the caller's
    /// reply finds it: a queue this cortlandd has loaded, one an open queue
    /// task names, else the caller's own repository (right after a restart,
    /// nothing may have loaded it yet). `done` gets "" when none does.
    func queueFindRoot(callerPane: String, _ matches: @escaping (String) -> Bool, _ done: @escaping (String) -> Void) {
        // A sandboxed pane's own repository, never one its folder leads to.
        if let sandbox = findSession(paneId: callerPane)?.sandbox {
            guard let workspace = sandbox.workspace, case .success(let root) = Queue.sandboxedRoot(workspace),
                  matches(root) else { return done("") }
            return done(root)
        }
        var roots = Array(queueRunners.keys)
        for t in tasks.values where !t.done && !t.queueRoot.isEmpty && !roots.contains(t.queueRoot) { roots.append(t.queueRoot) }
        for root in roots where matches(root) { return done(root) }
        let caller = callerPane.isEmpty ? nil : findSession(paneId: callerPane)
        let cwd = caller?.exit == nil ? (caller?.currentCwd ?? "") : ""
        guard cwd.hasPrefix("/") else { return done("") }
        runGitAsync(arguments: ["rev-parse", "--path-format=absolute", "--git-common-dir"], currentDirectory: cwd) { result in
            let common = Queue.cleanPath(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            guard result.terminationStatus == 0, (common as NSString).lastPathComponent == ".git" else { return done("") }
            let root = ((common as NSString).deletingLastPathComponent as NSString).resolvingSymlinksInPath
            done(matches(root) ? root : "")
        }
    }

    /// queue_answer and queue_escalate, and queue_send_back and queue_accept of
    /// a verdict it was given, from the item's lead's pane only.
    func queueLeadReply(client: ControlClient, action: String, req: [String: JSONValue], callerPane: String?) {
        let answer = action == "queue_answer"
        let ofVerdict = action == "queue_send_back" || action == "queue_accept"
        let name = String(action.dropFirst("queue_".count)).replacingOccurrences(of: "_", with: "-")
        let fail: (String) -> Void = { [weak self] text in self?.replyControl(client, ipcFail(text)) }
        let id = (req["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let text = (req["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard Queue.isItemId(id) else { return fail("queue \(name) needs an item id (q…)") }
        if text.isEmpty {
            if ofVerdict {
                return fail(action == "queue_accept" ? "queue accept --for needs why it's done" : "send-back needs your feedback")
            }
            return fail(answer ? "queue answer needs the answer for the worker"
                : "queue escalate needs why it's the person's to decide")
        }
        // With an escalation: the reply the lead proposes the person sends.
        let reply = (req["reply"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (req["for"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if answer && !reply.isEmpty { return fail("queue answer takes no reply: the answer itself goes to the worker") }
        if text.count > 20000 || reply.count > 20000 { return fail("Keep it under 20000 characters") }
        let caller = (callerPane ?? "").lowercased()
        let ledHere: (String) -> Bool = { root in
            guard !root.isEmpty, !caller.isEmpty, case .success(let it) = Queue.loadItem(Queue.queueDir(root), id) else {
                return false
            }
            return Queue.leadOf(it).lowercased() == caller
        }
        queueFindRoot(callerPane: caller, ledHere) { [weak self] root in
            guard let self, !client.closed else { return }
            guard !root.isEmpty, case .success(let item) = Queue.loadItem(Queue.queueDir(root), id) else {
                if ofVerdict {
                    return fail("Only \(id)'s lead decides a verdict with --for, from its own pane (the planning agent's "
                        + "pane that added it)")
                }
                return fail("Only \(id)'s lead answers or escalates its questions, from its own pane "
                    + "(the planning agent's pane that added it)")
            }
            self.queueWatch(root)
            if ofVerdict || (!answer && item.state == .review && QueueVerdict(name: item.verdict) == .send_back) {
                return self.queueLeadDecides(client: client, action: action, text: text, reply: reply, key: key, root: root,
                                             item: item)
            }
            self.queueLeadReplyIn(client: client, answer: answer, text: text, reply: reply, key: key, root: root, item: item)
        }
    }

    func queueLeadReplyIn(client: ControlClient, answer: Bool, text: String, reply: String, key: String, root: String,
                          item found: QueueItem) {
        var item = found
        let id = item.id
        let fail: (String) -> Void = { [weak self] text in self?.replyControl(client, ipcFail(text)) }
        guard item.state == .blocked, Queue.blockedKind(item) == "question" else {
            return fail("\(id) isn't waiting on a question (it's \(item.state.rawValue))")
        }
        guard !item.leadAsked.isEmpty else {
            return fail("\(id)'s question is the person's now (\(item.leadNote.isEmpty ? "it went to them" : item.leadNote))")
        }
        // A reply to an earlier question, come late: never taken as this one's.
        let (question, questionAt) = queueOpenQuestion(item, root: root)
        let open = Queue.questionKey(questionAt)
        if !key.isEmpty && !open.isEmpty && key != open {
            return fail("\(id)'s worker has asked another question since: reply to that one, with the command its message gives")
        }
        let qdir = Queue.queueDir(root)
        let asked = question.isEmpty ? item.reason : question
        if !answer {
            queueLeadFallback(root, &item, note: "The lead escalated: \(Queue.shortReason(text, max: 300))", kind: "escalate",
                              by: "lead", text: text, reply: reply)
            replyControl(client, ipcOk([
                "id": .string(id), "escalated": .bool(true),
                "note": .string(reply.isEmpty ? "It's the person's now, with your note"
                    : "It's the person's now, with your note and the reply you propose: they edit it and send it. "
                    + "The worker doesn't get it from you."),
            ]))
            return
        }
        let pane = queueWorkerPane(item)
        guard !pane.isEmpty, let t = tasks[item.task] else { return fail("\(id)'s worker isn't running any more") }
        let label = t.workers.first(where: { $0.id == item.workerId })?.label ?? "worker"
        // As the person's answer box sends it: to the worker's input, logged,
        // and the item running again.
        deliverMail(to: pane, envelope: AgentMail.wrap(from: "lead", text, attributes: [("task", t.id), ("kind", "answer")]),
                    tag: MailTag(root: root, item: id, kind: "answer"))
        logToTask(t.id, from: "lead", to: label, kind: "answer", text: text)
        queueAppendAnswer(qdir, id, [
            "by": .string("lead"), "kind": .string("answer"), "text": .string(text), "question": .string(asked),
            "question_at": .string(questionAt),
        ])
        queueMessaged(pane)
        queueChanged(root)
        replyControl(client, ipcOk(["id": .string(id), "answered": .bool(true)]))
    }

    // MARK: - Change the lead

    /// The pane `want` names (anything pane commands take), or none: it must
    /// be live, run an agent, and not be a task's worker's or reviewer's.
    func queueLeadPaneError(_ want: String) -> (pane: String, error: String) {
        let w = want.trimmingCharacters(in: .whitespacesAndNewlines)
        if w.isEmpty { return ("", "set-lead needs a pane (anything pane commands take), or none") }
        if w.lowercased() == Queue.noLead { return (Queue.noLead, "") }
        let id: String
        switch PaneNames.resolve(w, in: paneDirectory()) {
        case .failure(let e): return ("", "No pane \(w): \(e.message)")
        case .success(let p): id = p.lowercased()
        }
        guard let s = findSession(paneId: id), s.exit == nil else { return ("", "Pane \(w) is closed") }
        if let ref = taskOfWorker(paneId: id), let t = tasks[ref.id] {
            return ("", "Pane \(w) is \(t.workers[ref.index].label) of task \(t.id): a task's worker or reviewer can't lead")
        }
        if !s.runsAgent { return ("", "No agent runs in pane \(w): the lead is an agent's pane") }
        return (id, "")
    }

    /// The panes that may lead (queue_lead_panes): live, an agent, no task's worker or reviewer.
    func queueLeadCandidates() -> [JSONValue] {
        var out: [JSONValue] = []
        for s in orderedSessions() where s.exit == nil && s.runsAgent {
            let pane = s.paneId
            if pane.isEmpty || taskOfWorker(paneId: pane) != nil { continue }
            var tab = s.tabTitle
            if tab.isEmpty, !s.tabId.isEmpty { tab = tabTitles[s.tabId] ?? "" }
            var o: [String: JSONValue] = ["pane": .string(pane), "label": .string(senderLabel(paneId: pane)),
                                          "short_id": .string(shortIdOf(paneId: pane))]
            if !tab.isEmpty { o["tab"] = .string(tab) }
            out.append(.object(o))
        }
        return out
    }

    /// Moves lead: on the stack and its unfinished items (a loose item:
    /// itself) to `to`, with its conversation; a question waiting on the old
    /// lead is asked of the new one (none: it's yours).
    func queueSetLead(_ root: String, id: String, to: String) -> [String: JSONValue] {
        let qdir = Queue.queueDir(root)
        var stack: QueueStack?
        var items: [QueueItem] = []
        let unfinished: (QueueItem) -> Bool = { $0.state != .done && $0.state != .dropped }
        if Queue.isStackId(id) {
            switch Queue.loadStack(qdir, id) {
            case .failure(let e): return ipcFail(e.message.isEmpty ? "No queue stack \(id)" : e.message)
            case .success(let st): stack = st
            }
        } else if Queue.isItemId(id) {
            switch Queue.loadItem(qdir, id) {
            case .failure(let e): return ipcFail(e.message.isEmpty ? "No queue item \(id)" : e.message)
            case .success(let it):
                if !it.stack.isEmpty {
                    switch Queue.loadStack(qdir, it.stack) {
                    case .failure(let e): return ipcFail(e.message.isEmpty ? "No queue stack \(it.stack)" : e.message)
                    case .success(let st): stack = st
                    }
                } else {
                    if !unfinished(it) { return ipcFail("\(id) is \(it.state.rawValue): nothing of it is left to lead") }
                    items.append(it)
                }
            }
        } else {
            return ipcFail("queue set-lead needs an item id (q…) or a stack id (s…)")
        }
        if let st = stack {
            for x in Queue.loadItems(qdir) where x.stack == st.id && unfinished(x) { items.append(x) }
        }
        var out: [String: JSONValue] = ["id": .string(id), "lead": .string(to)]
        if let stack { out["stack"] = .string(stack.id) }
        switch queueGiveLead(root, stacks: stack.map { [$0] } ?? [], items: items, to: to) {
        case .failure(let e): return ipcFail(e.message)
        case .success(let done): return ipcOk(out.merging(done) { $1 })
        }
    }

    /// The move itself, of exactly these stacks and items. What it did, for queue_set_lead's reply.
    func queueGiveLead(_ root: String, stacks: [QueueStack], items: [QueueItem], to: String) -> Result<[String: JSONValue], QueueError> {
        let qdir = Queue.queueDir(root)
        let (conversation, workspace) = queueLeadConversation(to)
        let none = to == Queue.noLead
        let paneText: (String) -> String = { [weak self] p in
            p.isEmpty || p == Queue.noLead ? "none" : (self?.shortIdOf(paneId: p) ?? p)
        }
        for var st in stacks {
            // The conversation it was planned in stays known, whoever leads next.
            if st.lead.trimmingCharacters(in: .whitespacesAndNewlines) != to, st.leadDiscussion.isEmpty {
                st.leadDiscussion = st.leadConversation
            }
            st.lead = to
            st.leadConversation = conversation
            st.leadWorkspace = workspace
            if case .failure(let e) = Queue.saveStack(qdir, st) { return .failure(e) }
        }
        var moved: [JSONValue] = [], asked: [JSONValue] = [], yours: [JSONValue] = []
        var reask: [QueueItem] = []
        for var x in items {
            let from = Queue.leadOf(x)
            let was = from.isEmpty ? "none" : from
            if x.lead.trimmingCharacters(in: .whitespacesAndNewlines) != to, x.leadDiscussion.isEmpty {
                x.leadDiscussion = x.leadConversation
            }
            x.lead = to
            x.leadConversation = conversation
            x.leadWorkspace = workspace
            if case .failure(let e) = Queue.saveItem(qdir, x) { return .failure(e) }
            if was == to { continue }
            moved.append(.string(x.id))
            let text = Queue.leadMovedText(paneText(from), paneText(to), why: "set by you")
            queueAppendAnswer(qdir, x.id, ["by": .string("you"), "kind": .string("lead_moved"), "text": .string(text),
                                           "from": .string(was), "to": .string(to)])
            if let t = queueTaskOf(root, x.task) { logToTask(t.id, from: "you", to: "lead", kind: "note", text: text) }
            // A question the old lead has: it can't answer it any more, so it
            // goes to the new lead, or to you. One that's already yours stays yours.
            // So does a verdict it has.
            if Queue.leadHasVerdict(x) || (x.state == .blocked && Queue.blockedKind(x) == "question" && !x.leadAsked.isEmpty) {
                reask.append(x)
            }
        }
        for var x in reask {
            if Queue.leadHasVerdict(x) {
                let route = Queue.routeToLead(x, queueLeadPaneState(x, workerPane: queueWorkerPane(x)))
                if route.toLead {
                    queueGiveLeadVerdict(root, &x, route)
                    asked.append(.string(x.id))
                } else {
                    queueVerdictFallback(root, &x, note: none ? "Not asked the lead: you set the lead to none" : route.why)
                    yours.append(.string(x.id))
                }
                continue
            }
            if none {
                queueLeadFallback(root, &x, note: "Not asked the lead: you set the lead to none", kind: "fallback", by: "Cortland")
                yours.append(.string(x.id))
                continue
            }
            let open = queueOpenQuestion(x, root: root).text
            let question = open.isEmpty ? x.reason : open
            x.leadAsked = ""
            queueRouteQuestion(root, &x, workerPane: queueWorkerPane(x), question: question)
            (x.leadAsked.isEmpty ? { yours.append(.string(x.id)) } : { asked.append(.string(x.id)) })()
        }
        queueChanged(root)
        var out: [String: JSONValue] = ["moved": .array(moved)]
        if !conversation.isEmpty { out["lead_conversation"] = .string(conversation) }
        if !asked.isEmpty { out["asked"] = .array(asked) }
        if !yours.isEmpty { out["yours"] = .array(yours) }
        return .success(out)
    }

    // MARK: - Overrule

    /// Your correction of the lead's answer, to the worker.
    func queueOverrule(_ root: String, _ it: QueueItem, text raw: String) -> [String: JSONValue] {
        let qdir = Queue.queueDir(root)
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return ipcFail("overrule needs your correction") }
        if text.count > 20000 { return ipcFail("Keep the correction under 20000 characters") }
        // Only while the worker works on (or waits again on) the answer: once
        // it's reported, Send back carries a correction.
        if it.state == .review { return ipcFail("\(it.id) is in review: send it back with your correction instead") }
        if it.state != .running && it.state != .blocked {
            return ipcFail("\(it.id) is \(it.state.rawValue): overrule is for a running or blocked item")
        }
        var answered: [String: JSONValue] = [:]
        for v in Queue.readAnswers(qdir, it.id) {
            let o = v.objectValue ?? [:]
            if o["kind"]?.stringValue == "answer" && o["by"]?.stringValue != "you" { answered = o }
        }
        if answered.isEmpty { return ipcFail("\(it.id)'s lead hasn't answered anything to overrule") }
        let pane = queueWorkerPane(it)
        guard !pane.isEmpty, let t = tasks[it.task] else {
            return ipcFail("\(it.id)'s worker isn't running: retry it, or send it back with your correction")
        }
        let label = t.workers.first(where: { $0.id == it.workerId })?.label ?? "worker"
        deliverMail(to: pane, envelope: AgentMail.wrap(from: "the person", Queue.overruleText(text),
                                                       attributes: [("task", t.id), ("kind", "correction")]),
                    tag: MailTag(root: root, item: it.id, kind: "answer"))
        logToTask(t.id, from: "you", to: label, kind: "overrule", text: Queue.overruleText(text))
        queueAppendAnswer(qdir, it.id, ["by": .string("you"), "kind": .string("overrule"), "text": .string(text),
                                        "overrules": .string(answered["text"]?.stringValue ?? "")])
        queueMessaged(pane)  // blocked again on the same question: this answers it
        queueChanged(root)
        return ipcOk(["id": .string(it.id), "sent": .bool(true)])
    }

    // MARK: - Unsent messages

    /// queue_unsent_clear: you looked at the pane and its input box is empty:
    /// the note goes, and so does what kept later mail out of that box. `look`
    /// comes first and changes nothing: what Cortland knows of the box as you
    /// look (`seen`). The confirm carries it (`looked`), so text that came in
    /// since, yours or Cortland's own message, isn't taken for empty too.
    func queueUnsentClear(_ root: String, _ item: QueueItem, look: Bool, looked: String?) -> [String: JSONValue] {
        var it = item
        var s = findSession(paneId: it.unsentPane)
        if s?.exit != nil { s = nil }
        let seen = s.map { "\(getpid()):\($0.id):\($0.boxChanges)" } ?? ""
        if look {
            return ipcOk(["id": .string(it.id), "seen": .string(seen), "draft": .bool(s?.hasUnsentInput ?? false)])
        }
        if it.unsent.isEmpty { return ipcOk(["id": .string(it.id), "cleared": .bool(false)]) }
        let pane = it.unsentPane
        if let s, s.hasUnsentInput, looked.map({ $0 != seen }) ?? s.personHasUnsentInput {
            return ipcFail("Text may have come into pane \(shortIdOf(paneId: pane))'s input box since you looked at it. "
                + "Look again, then say it's empty.")
        }
        it.unsent = ""
        it.unsentPane = ""
        it.unsentNote = ""
        // Saved before any mail goes: what becomes of that mail is saved after it.
        if case .failure(let e) = Queue.saveItem(Queue.queueDir(root), it) { return ipcFail(e.message) }
        if let s {
            // Cortland's Enter on what was left there: you say there's nothing.
            pendingMailEnters.removeAll { $0.paneId == pane && $0.resend }
            // A message being typed right now is in the box: not cleared.
            if !pendingMailEnters.contains(where: { $0.paneId == pane }) {
                clearDraft(for: s)
                if var box = mailOutbox[pane], !box.isEmpty {
                    // Still waiting on you after this (a prompt, say): said anew.
                    box[0].heldReported = false
                    box[0].heldSinceMs = 0
                    mailOutbox[pane] = box
                    flushOutbox(pane)
                }
            }
        }
        queueChanged(root)
        return ipcOk(["id": .string(it.id), "cleared": .bool(true)])
    }

    // MARK: - The lead's advice and the draft, for queue show

    /// The lead's escalation of the question the item waits on now, while
    /// it's yours (else empty): queue_show's lead_advice.
    func queueLeadAdvice(_ root: String, _ item: QueueItem) -> [String: JSONValue] {
        guard item.state == .blocked, Queue.blockedKind(item) == "question", item.leadAsked.isEmpty else { return [:] }
        return Queue.leadAdvice(Queue.readAnswers(Queue.queueDir(root), item.id),
                                questionAt: queueOpenQuestion(item, root: root).at)
    }

    /// The item's draft request, while it's for the question it waits on
    /// now and that question is yours (else empty).
    func queueCurrentDraft(_ root: String, _ item: QueueItem) -> [String: JSONValue] {
        guard item.state == .blocked, Queue.blockedKind(item) == "question", item.leadAsked.isEmpty else { return [:] }
        let d = Queue.readDraft(Queue.queueDir(root), item.id)
        guard !d.isEmpty, d["task"]?.stringValue == item.task else { return [:] }
        let at = queueOpenQuestion(item, root: root).at
        guard !at.isEmpty, d["question_at"]?.stringValue == at else { return [:] }
        return d
    }

    /// The draft as queue show shows it: state asking | in | gone.
    func queueDraftJSON(_ root: String, _ item: QueueItem) -> [String: JSONValue] {
        let d = queueCurrentDraft(root, item)
        if d.isEmpty { return [:] }
        var out: [String: JSONValue] = ["by": d["by"] ?? .string(""), "asked_at": d["asked_at"] ?? .string("")]
        if let earlier = d["earlier"] { out["earlier"] = earlier }
        if Queue.draftIsIn(d) {
            out["state"] = .string("in")
            for k in ["text", "why", "yours", "at"] { if let v = d[k] { out[k] = v } }
            return out
        }
        let pane = d["pane"]?.stringValue ?? ""
        let s = pane.isEmpty ? nil : findSession(paneId: pane)
        // Still opening, or its pane open: asking. Its pane closed with no draft: gone.
        out["state"] = .string(pane.isEmpty || (s != nil && s?.exit == nil) ? "asking" : "gone")
        return out
    }

    /// Its question answered (or the item left the run): the request goes,
    /// and a pane Cortland opened for it closes.
    func queueEndDraft(_ root: String, _ item: QueueItem) {
        let qdir = Queue.queueDir(root)
        let d = Queue.readDraft(qdir, item.id)
        if d.isEmpty { return }
        try? FileManager.default.removeItem(atPath: Queue.draftPath(qdir, item.id))
        try? FileManager.default.removeItem(atPath: Queue.draftDir(qdir, item.id))
        guard d["opened"]?.boolValue == true else { return }
        let pane = d["pane"]?.stringValue ?? ""
        let task = d["task"]?.stringValue ?? ""
        if var t = tasks[task], let i = t.workerIndex(id: d["worker"]?.stringValue ?? ""), t.workers[i].status != "done" {
            t.workers[i].status = "done"
            tasks[task] = t
            saveTask(t)
        }
        if !pane.isEmpty, let s = findSession(paneId: pane), s.exit == nil { queueClosePane(pane) }
    }

    // MARK: - Ask an agent

    /// A draft of your answer to a question that's yours, from the lead's
    /// pane (or the one its conversation moved to) or a pane opened for it.
    /// `another`: a second opinion, so never the lead.
    func queueAskAgent(_ root: String, _ found: QueueItem, another: Bool) -> [String: JSONValue] {
        var item = found
        let qdir = Queue.queueDir(root)
        let id = item.id
        guard item.state == .blocked, Queue.blockedKind(item) == "question" else {
            return ipcFail("\(id) isn't waiting on a question (it's \(item.state.rawValue))")
        }
        if !item.leadAsked.isEmpty { return ipcFail("The lead has \(id)'s question: it answers it, or hands it to you") }
        let workerPane = queueWorkerPane(item)
        if workerPane.isEmpty { return ipcFail("\(id)'s worker isn't running any more: retry it instead") }
        let (question, questionAt) = queueOpenQuestion(item, root: root)
        if question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || questionAt.isEmpty {
            return ipcFail("\(id)'s question isn't in its task file")
        }
        let cur = queueDraftJSON(root, item)
        if cur["state"]?.stringValue == "asking" {
            let by = cur["by"]?.stringValue ?? ""
            return ipcFail("Already asked \(by == "lead" ? "the lead" : by): its draft comes into the answer box")
        }
        // An earlier request: its pane closes. A draft of this question that
        // was in stays offered (earlier), and comes back if this ask fails.
        let previous = queueCurrentDraft(root, item)
        queueEndDraft(root, item)
        let putBack = {
            try? FileManager.default.removeItem(atPath: Queue.draftDir(qdir, id))
            if Queue.draftIsIn(previous) || previous["earlier"] != nil {
                Queue.writeDraft(qdir, id, previous)
            } else {
                try? FileManager.default.removeItem(atPath: Queue.draftPath(qdir, id))
            }
        }
        var earlier = previous["earlier"]?.arrayValue ?? []
        if Queue.draftIsIn(previous) {
            var e: [String: JSONValue] = [:]
            for k in ["by", "text", "why", "yours", "at"] { if let v = previous[k] { e[k] = v } }
            earlier.append(.object(e))
        }
        var ctx = QueueDraftContext()
        ctx.answers = Queue.readAnswers(qdir, id)
        ctx.question = question
        ctx.why = item.leadNote
        var record: [String: JSONValue] = ["task": .string(item.task), "question_at": .string(questionAt),
                                           "asked_at": .string(Queue.now(ms: true))]
        if !earlier.isEmpty { record["earlier"] = .array(earlier) }
        guard var t = tasks[item.task] else {
            putBack()
            return ipcFail("\(id)'s task \(item.task) isn't open")
        }

        // The stack's lead, when its pane (or the one its conversation moved
        // to) is live and runs an agent. A second opinion is never the lead's.
        if !another, !Queue.leadOf(item).isEmpty {
            let route = Queue.routeQuestion(item, queueLeadPaneState(item, workerPane: workerPane))
            if route.toLead {
                if !route.movedTo.isEmpty { queueMoveLead(root, &item, to: route.movedTo, question: question) }
                let pane = Queue.leadOf(item)
                record["pane"] = .string(pane)
                record["by"] = .string("lead")
                record["opened"] = .bool(false)
                Queue.writeDraft(qdir, id, record)
                deliverMail(to: pane, envelope: AgentMail.wrap(from: "the person", Queue.draftAskLead(item, ctx),
                                                               attributes: [("task", t.id), ("queue", id), ("kind", "draft")]))
                logToTask(t.id, from: "you", to: "lead", kind: "note",
                          text: "Asked the stack's lead (pane \(shortIdOf(paneId: pane))) to draft the answer to the worker's question.")
                queueChanged(root)
                return ipcOk(["id": .string(id), "asked": .string("lead"), "pane": .string(pane)])
            }
        }

        // Else a new agent pane: [queue]'s worker, in the item's worktree,
        // with the brief in a file it reads.
        var argv = queueSettings.worker.split(separator: " ").map(String.init)
        if argv.isEmpty {
            putBack()
            return ipcFail("No worker command to ask ([queue] worker)")
        }
        if !item.stack.isEmpty, case .success(let st) = Queue.loadStack(qdir, item.stack) {
            ctx.stackTitle = st.title
            ctx.stackIntro = st.body
            for iid in st.items {
                if iid == id { break }
                guard case .success(let x) = Queue.loadItem(qdir, iid), x.state != .dropped else { continue }
                let report = (try? String(contentsOfFile: Queue.reportPath(qdir, x.id), encoding: .utf8)) ?? ""
                ctx.earlier.append(QueueDraftPhase(id: x.id, title: x.title, spec: x.body, report: report))
            }
        }
        let dir = Queue.draftDir(qdir, id)
        let brief = (dir as NSString).appendingPathComponent("brief.md")
        var isLink = false
        if let type = try? FileManager.default.attributesOfItem(atPath: dir)[.type] as? FileAttributeType {
            isLink = type == .typeSymbolicLink
        }
        if isLink || (try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)) == nil
            || (try? Queue.draftBrief(item, ctx).write(toFile: brief, atomically: true, encoding: .utf8)) == nil {
            putBack()
            return ipcFail("Couldn't write the brief in \(dir)")
        }
        argv.append(Queue.draftPrompt(id, briefPath: brief))
        let short = Queue.shortWorker(queueSettings.worker)
        let by = short.isEmpty ? "agent" : short
        var drafter = TaskBoard.Worker(
            id: "\(t.id).\(t.nextWorker)", paneID: nil, role: "drafter",
            part: "Draft the person's answer to \(id)'s open question (Ask an agent); its brief is \(brief).",
            doneWhen: "One cortland-ctl queue draft \(id) reply.", command: argv.joined(separator: " "), status: "starting")
        drafter.part = drafter.part.isEmpty ? drafter.command : drafter.part
        let paneId = PaneNames.newPaneID(taken: orderedSessions().map(\.paneId)).uuidString.lowercased()
        let cwd = item.worktree.isEmpty ? root : item.worktree
        queueTrustAgyWorktree(root: root, worktree: cwd, argv: argv)
        switch spawnHeadlessSession(paneId: paneId, cwd: cwd, command: argv, name: "",
                                    worktreeBranch: item.branch.isEmpty ? nil : item.branch, headless: true,
                                    sandboxed: false) {
        case .failure(let e):
            putBack()
            return ipcFail("Couldn't open an agent's pane: \(e.description)")
        case .success(let session):
            session.meta["repoRoot"] = .string(root)
            drafter.paneID = UUID(uuidString: session.paneId)
            drafter.status = "working"
            t = tasks[t.id] ?? t
            t.nextWorker += 1
            t.workers.append(drafter)
            tasks[t.id] = t
            parentOf[session.paneId] = TaskBoard.queueLeadPrefix + root
            saveTask(t)
            pushTaskChange(changed: t)
            record["pane"] = .string(session.paneId)
            record["worker"] = .string(drafter.id)
            record["by"] = .string(by)
            record["opened"] = .bool(true)
            Queue.writeDraft(qdir, id, record)
            logToTask(t.id, from: "you", to: drafter.id, kind: "note",
                      text: "Asked an agent (\(by), pane \(shortIdOf(paneId: session.paneId))) to draft the answer to the worker's question.")
            queueChanged(root)
            return ipcOk(["id": .string(id), "asked": .string(by), "pane": .string(session.paneId)])
        }
    }

    /// queue_draft: only from the pane asked, only while the item still waits
    /// on that question and it's yours, and only once.
    func queueDraft(client: ControlClient, req: [String: JSONValue], callerPane: String?) {
        let fail: (String) -> Void = { [weak self] text in self?.replyControl(client, ipcFail(text)) }
        let id = (req["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Queue.isItemId(id) else { return fail("queue draft needs an item id (q…)") }
        let text = (req["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let why = (req["why"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let yours = (req["yours"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty == yours.isEmpty {
            return fail("queue draft needs the answer with --why, or --yours with why it's the person's: one of them")
        }
        if !text.isEmpty && why.isEmpty { return fail("queue draft needs --why: one or two lines on what settles it") }
        if text.count > 20000 || why.count > 4000 || yours.count > 4000 {
            return fail("Keep the answer under 20000 characters, and --why or --yours under 4000")
        }
        let caller = (callerPane ?? "").lowercased()
        let askedHere: (String) -> Bool = { root in
            guard !root.isEmpty, !caller.isEmpty else { return false }
            let qdir = Queue.queueDir(root)
            guard (Queue.readDraft(qdir, id)["pane"]?.stringValue ?? "").lowercased() == caller,
                  case .success = Queue.loadItem(qdir, id) else { return false }
            return true
        }
        queueFindRoot(callerPane: caller, askedHere) { [weak self] root in
            guard let self, !client.closed else { return }
            let qdir = Queue.queueDir(root)
            guard !root.isEmpty, case .success(let item) = Queue.loadItem(qdir, id) else {
                return fail("Only the pane Cortland asked to draft \(id)'s answer sends its draft")
            }
            self.queueWatch(root)
            var record = Queue.readDraft(qdir, id)
            if self.queueCurrentDraft(root, item).isEmpty {
                return fail("\(id) doesn't wait on the question you were asked about any more (it's \(item.state.rawValue))")
            }
            if Queue.draftIsIn(record) { return fail("Your draft for \(id) is in already: the person has it") }
            if !text.isEmpty {
                record["text"] = .string(text)
                record["why"] = .string(why)
            } else {
                record["yours"] = .string(yours)
            }
            record["at"] = .string(Queue.now(ms: true))
            Queue.writeDraft(qdir, id, record)
            let by = record["by"]?.stringValue ?? ""
            self.logToTask(item.task, from: by == "lead" ? "lead" : by, to: "you", kind: "note",
                           text: text.isEmpty ? "Drafted for the person: it's theirs to decide. \(yours)"
                               : "Drafted for the person's answer: \(text)")
            self.queueChanged(root)
            self.replyControl(client, ipcOk([
                "id": .string(id), "drafted": .bool(true),
                "note": .string("It's in the person's answer box; they edit it and send it. The worker doesn't get it from you."),
            ]))
            // A pane Cortland opened for it is done: it closes, after its reply.
            if record["opened"]?.boolValue == true {
                let pane = record["pane"]?.stringValue ?? ""
                let task = record["task"]?.stringValue ?? ""
                if var t = self.tasks[task], let i = t.workerIndex(id: record["worker"]?.stringValue ?? "") {
                    t.workers[i].status = "done"
                    self.tasks[task] = t
                    self.saveTask(t)
                }
                self.queueAfter(300) { [weak self] in
                    guard let self, let s = self.findSession(paneId: pane), s.exit == nil else { return }
                    self.queueClosePane(pane)
                }
            }
        }
    }

    /// Your Send with a draft in the box (pane_message's queue_draft): logged
    /// in the answers as yours, drafted by the agent (`from`: whose text it
    /// was, when more than one offered some; empty: the draft in now).
    func queueDraftSent(workerPane: String, id: String, text: String, from: String) {
        let root = queueRootOf(parentOf[workerPane])
        guard !root.isEmpty, let ref = taskOfWorker(paneId: workerPane), let t = tasks[ref.id],
              t.workers[ref.index].role == id else { return }
        let qdir = Queue.queueDir(root)
        guard case .success(let item) = Queue.loadItem(qdir, id), item.task == t.id else { return }
        let d = queueCurrentDraft(root, item)
        var by = ""
        if from.isEmpty {
            if d["text"] != nil { by = d["by"]?.stringValue ?? "" }
        } else if from == "lead" && !queueLeadAdvice(root, item).isEmpty {
            by = from
        } else {
            var offered = d["earlier"]?.arrayValue ?? []
            offered.append(.object(d))
            for v in offered {
                let o = v.objectValue ?? [:]
                if o["text"] != nil && o["by"]?.stringValue == from { by = from }
            }
        }
        if by.isEmpty { return }
        queueAppendAnswer(qdir, id, [
            "by": .string("you"), "kind": .string("answer"), "text": .string(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            "question": .string(queueOpenQuestion(item, root: root).text), "drafted_by": .string(by),
        ])
    }
}
