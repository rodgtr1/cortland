import CortlandCore
import CortlandDaemonProtocol
import Foundation

// The work queue's control actions (docs/queue.md in the Linux repository),
// phase 1: items and their CLI. queue_add, queue_list, queue_show,
// queue_ready, queue_unready, queue_drop, queue_order and queue_template, as
// the Linux cortlandd answers them (tools/daemon/daemonqueue_rpc.cpp). The
// runner, checks, review and publishing come in later phases.
extension DaemonServer {
    static let queueOff = "The queue is off: turn it on in Preferences > Agents > Work queue "
        + "([queue] enabled = true in config.toml)"

    /// Where the person's approvals of privileged fields are kept: beside
    /// cortlandd's config.toml (queue-trust.json).
    var queueTrustStore: QueueTrustStore {
        let config = loadedConfigPath ?? ""
        guard !config.isEmpty else { return QueueTrustStore() }
        return QueueTrustStore(path: ((config as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("queue-trust.json"))
    }

    func handleQueue(client: ControlClient, action: String, req request: [String: JSONValue], callerPane: String?) {
        // The item a fix item's finder works on or reviews (queueAddFix):
        // cortlandd's to say, never the request's.
        var req = request
        req.removeValue(forKey: "_from_item")
        if action == "queue_add", let pane = callerPane, !pane.isEmpty, let ref = taskOfWorker(paneId: pane),
           let t = tasks[ref.id], !t.queueItem.isEmpty {
            req["_from_item"] = .string(t.queueItem)
        }
        guard queueEnabled else {
            replyControl(client, ipcFail(Self.queueOff))
            return
        }
        // Every repository's at once: for the person, or an agent of theirs
        // that may look anywhere. Not a sandboxed pane, which has its own
        // repository's queue only, nor the queue's own workers, reviewers and fixes.
        if action == "queue_overview" {
            let pane = callerPane ?? ""
            let task = taskOfWorker(paneId: pane).flatMap { tasks[$0.id] }
            if client.restricted {
                replyControl(client, ipcFail("A sandboxed pane can only use its own repository's queue: not every "
                    + "repository's (cortland-ctl queue list has its own)"))
            } else if task.map({ !$0.queueRoot.isEmpty || !$0.queueItem.isEmpty }) ?? false || !queueRootOf(parentOf[pane]).isEmpty
                        || findSession(paneId: pane).map({ Queue.startsFix($0.launchArgv) }) ?? false {
                replyControl(client, ipcFail("Not from a queue worker's or reviewer's pane: its item's own queue is all it "
                    + "may read (cortland-ctl queue list)"))
            } else {
                queueOverview(client)
            }
            return
        }
        // The verdict is the item's reviewer's alone, from its pane.
        if action == "queue_verdict" { return queueVerdict(client: client, req: req, callerPane: callerPane) }
        // An answer or escalation is the item's lead's alone, from its pane.
        // So is what it decides of a verdict it was given (--for its key).
        if action == "queue_answer" || action == "queue_escalate"
            || (req["for"] != nil && (action == "queue_send_back" || action == "queue_accept")) {
            return queueLeadReply(client: client, action: action, req: req, callerPane: callerPane)
        }
        // A draft of your answer is the asked pane's alone, from that pane.
        if action == "queue_draft" { return queueDraft(client: client, req: req, callerPane: callerPane) }
        let caller = callerPane ?? ""
        let callerSession = caller.isEmpty ? nil : findSession(paneId: caller)
        // An agent's pane (a task's worker, or running an agent) may add
        // drafts and read, nothing more: a planning agent fills the queue,
        // only you start, accept or send back.
        // So is the pane of a fix's agent, whatever its agent says of itself.
        // A sandboxed pane counts as one, whatever runs in it.
        let agent = client.restricted || (callerSession.map { $0.runsAgent || Queue.startsFix($0.launchArgv) } ?? false) || (!caller.isEmpty && taskOfWorker(paneId: caller) != nil)
        if agent && !Queue.agentMay(action) {
            replyControl(client, ipcFail("Not from an agent's pane: there, the queue only adds drafts, proposes "
                + "plans and reads (add, propose, list, show, status)"))
            return
        }
        // The planning agent's pane leads what it adds; a task's worker's
        // pane doesn't, and you (no agent) lead nothing.
        // A proposal records the same pane: it leads what the person adds from it.
        let adder = (action == "queue_add" || action == "queue_propose") && (callerSession?.runsAgent ?? false)
            && taskOfWorker(paneId: caller) == nil ? caller : ""
        // A sandboxed pane has its own repository's queue, and no other.
        if client.restricted {
            guard let workspace = sandboxedCaller(client)?.sandbox.workspace else {
                replyControl(client, ipcFail("A sandboxed pane without a workspace has no queue"))
                return
            }
            switch Queue.sandboxedRoot(workspace) {
            case .failure(let why):
                replyControl(client, ipcFail("No queue for this sandboxed pane: \(why.message). A sandboxed pane can only use "
                    + "its own repository's queue; tell the person."))
            case .success(let root):
                if let named = req["repo"]?.stringValue, !named.isEmpty,
                   !SandboxCaller.isOwnRepository(named, root: root, workspace: workspace) {
                    replyControl(client, ipcFail("A sandboxed pane can only use its own repository's queue (\(root)), not \(named)"))
                    return
                }
                queueAction(client: client, action: action, req: req, root: root, agent: agent, adder: adder)
            }
            return
        }
        // Which repository ("Which queue"): the one it names (--repo), else
        // the request's directory, else the caller's. Any of them may be a
        // worktree: its main checkout's queue is the one every worktree shares.
        let repo = req["repo"]?.stringValue ?? ""
        var dir = repo.isEmpty ? (req["cwd"]?.stringValue ?? "") : repo
        if dir.isEmpty, let callerSession { dir = callerSession.currentCwd }
        var isDir: ObjCBool = false
        if !repo.isEmpty, !repo.hasPrefix("/") || !FileManager.default.fileExists(atPath: repo, isDirectory: &isDir) || !isDir.boolValue {
            replyControl(client, ipcFail("--repo \(repo) isn't a folder"))
            return
        }
        guard dir.hasPrefix("/"), FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            replyControl(client, ipcFail("Invalid arguments for command: \(action) (cwd: an absolute directory in the repository)"))
            return
        }
        let fromPane = !caller.isEmpty
        runGitAsync(arguments: ["rev-parse", "--path-format=absolute", "--git-common-dir"], currentDirectory: dir) {
            [weak self] result in
            guard let self, !client.closed else { return }
            let common = Queue.cleanPath(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            var root = ""
            if result.terminationStatus == 0, (common as NSString).lastPathComponent == ".git" {
                let parent = (common as NSString).deletingLastPathComponent
                root = (parent as NSString).resolvingSymlinksInPath
            }
            if root.isEmpty {
                if !repo.isEmpty {
                    self.replyControl(client, ipcFail("No queue: --repo \(dir) isn't in a git repository (nor a worktree of one)"))
                } else if fromPane {
                    self.replyControl(client, ipcFail("No queue for this pane: its folder, \(dir), isn't in a git repository "
                        + "(nor a worktree of one). Ask the person which repository's queue it goes in, then run the "
                        + "command again with --repo <that repository>"))
                } else {
                    self.replyControl(client, ipcFail("Not in a git repository: \(dir)"))
                }
                return
            }
            self.queueAction(client: client, action: action, req: req, root: root, agent: agent, adder: adder)
        }
    }

    /// Whether the repository has checks: its verify.toml's commands, else
    /// config.toml's [verify] ones.
    func queueRepoHasChecks(_ root: String) -> Bool {
        let global = verifyConfig.map(Verify.settings(from:)) ?? Verify.Settings()
        let file = Verify.readRepoFile(root)
        let settings = file.exists && file.error.isEmpty ? Verify.merge(global: global, repo: file.settings, repoTable: file.table) : global
        return !settings.commands.isEmpty
    }

    /// The person approved the item's privileged fields as they are now
    /// (Mark ready, Add ready).
    func queueTrust(root: String, item: QueueItem) {
        guard !Queue.privilegedFields(item).isEmpty else { return }
        if case .failure(let e) = queueTrustStore.trust(root: root, item: item) {
            DaemonLog.write("queue: couldn't record trust for \(item.id): \(e.message)")
        }
    }

    /// Why Move to draft can't happen now, from what only cortlandd knows: a
    /// task of the item still open. Empty when nothing stands in the way.
    func queueUnreadyLiveError(_ id: String) -> String {
        for run in queueRunners.values {
            if run.starting.contains(id) {
                return "The runner is starting \(id) already (its worktree and worker are being set up): it stays "
                    + "ready and runs. Drop it, or wait for its review"
            }
            if run.workerGoing.contains(id) || run.resuming.contains(id) || run.resumeWaiting[id] != nil {
                return "\(id) has work of a run still going: it stays as it is"
            }
        }
        for t in tasks.values where t.queueItem == id && !t.done {
            return "\(id) has a task still open (\(t.id)): it stays as it is"
        }
        return ""
    }

    func queueAction(client: ControlClient, action: String, req: [String: JSONValue], root: String,
                     agent: Bool, adder: String) {
        let qdir = Queue.queueDir(root)
        queueWatch(root)
        // Read, so on the list if something is open there; and what a change
        // makes of it is in the next queue_overview at once.
        if queueSeen[root]?.listed != true || action == "queue_add" || !Queue.agentMay(action) { queueOverviewTouch(root) }
        func reply(_ result: [String: JSONValue]) { replyControl(client, ipcOk(result)) }
        func fail(_ error: String) { replyControl(client, ipcFail(error)) }
        // An item change: windows and the events stream hear, and a runner
        // that's on picks again (an edit may have made something startable).
        func changed() {
            queueChanged(root)
            queueTick(root)
        }
        let id = (req["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch action {
        case "queue_list", "queue_show":
            queueListOrShow(client: client, action: action, req: req, root: root, id: id)
            return

        case "queue_add":
            if Self.queueFixKeys.contains(where: { req[$0] != nil }) {
                return queueAddFix(client: client, req: req, root: root, agent: agent, adder: adder)
            }
            let out = queueAdd(root: root, req: req, agent: agent, adder: adder, restricted: client.restricted)
            replyControl(client, out)
            if out["ok"]?.boolValue == true { changed() }
            return

        case "queue_propose", "queue_proposal_add", "queue_proposal_change", "queue_proposal_discard":
            return queueProposal(client: client, action: action, req: req, root: root, agent: agent, adder: adder)

        case "queue_order":
            // Drag to reorder: the ids in their new panel order.
            var ids: [String] = []
            for v in req["ids"]?.arrayValue ?? [] {
                let one = (v.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard Queue.isItemId(one) else { return fail("queue order takes item ids (q…)") }
                if !ids.contains(one) { ids.append(one) }
            }
            if ids.isEmpty { return fail("queue order needs the ids in their new order") }
            var items = Queue.loadItems(qdir)
            for one in ids where !items.contains(where: { $0.id == one }) { return fail("No queue item \(one)") }
            let moved = Queue.applyOrder(&items, ids: ids)
            for it in items where moved.contains(it.id) {
                if case .failure(let e) = Queue.saveItem(qdir, it) { return fail(e.message) }
            }
            reply(["order": .array(ids.map { .string($0) }), "changed": .array(moved.map { .string($0) })])
            if !moved.isEmpty { changed() }
            return

        case "queue_template":
            // "+ Add": a new spec from the template, in the folder.
            try? FileManager.default.createDirectory(atPath: qdir, withIntermediateDirectories: true)
            let text = Queue.newItemTemplate(repoName: (root as NSString).lastPathComponent)
            for n in 1..<100 {
                let path = (qdir as NSString).appendingPathComponent(Queue.templateFileName(n))
                guard case .success = Queue.createNew(path, text) else { continue }
                reply(["file": .string(path), "root": .string(root)])
                changed()
                return
            }
            return fail("Couldn't write a new item template in \(qdir)")

        // Merge readiness (docs/queue.md): the accepted work's checks combined
        // with its target, as you ask; or, with `cancel`, stopped. It
        // publishes and merges nothing (DaemonCandidate.swift).
        case "queue_merge_check":
            guard Queue.isStackId(id) || Queue.isItemId(id) else {
                return fail("check-merge needs a stack id (s…) or an item id (q…)")
            }
            if req["cancel"]?.boolValue != true {
                return queueCandidateCheck(client: client, root: root, id: id, wait: req["wait"]?.boolValue == true)
            }
            var unit = id
            if Queue.isItemId(id) {
                guard case .success(let it) = Queue.loadItem(qdir, id) else { return fail("No queue item \(id) in \(root)") }
                unit = Queue.unitIdOf(it, Queue.loadItems(qdir))
            }
            if !queueCandidateCancel(root, unit: unit, why: "you stopped it") { return fail("\(unit) has no merge check running") }
            return reply(["unit": .string(unit), "cancelled": .bool(true)])

        // What a merge check is running now (check-merge --wait's steps). Reads only.
        case "queue_merge_output":
            guard Queue.isStackId(id) || Queue.isItemId(id) else {
                return fail("A merge check's output needs a stack id (s…) or an item id (q…)")
            }
            var unit = id
            if Queue.isItemId(id) {
                guard case .success(let it) = Queue.loadItem(qdir, id) else { return fail("No queue item \(id) in \(root)") }
                unit = Queue.unitIdOf(it, Queue.loadItems(qdir))
            }
            return reply(queueCandidateOutput(root, unit: unit))

        // Start a fix: the worktree, command and brief of its agent (DaemonStartFix.swift).
        case "queue_start_fix":
            return queueStartFix(client: client, root: root, sid: id)
        // Re-run CI on a card (DaemonRerun.swift).
        case "queue_rerun_ci":
            return queueRerunCi(client: client, root: root, sid: id)
        // Update branch on a card (DaemonUpdateBranch.swift).
        case "queue_update_branch":
            return queueUpdateBranch(client: client, root: root, sid: id)

        // The landed-work audit (docs/queue.md, "Landed work"): reads only.
        case "queue_audit":
            if !id.isEmpty && !Queue.isStackId(id) && !Queue.isItemId(id) {
                return fail("audit takes a stack id (s…), an item id (q…), or neither for the whole queue")
            }
            let cache = queueBG()
            inBackground({ QI.landedAudit(root, id: id, cache: cache) }) { [weak self] o in
                if !client.closed { self?.replyControl(client, o) }
            }
            return

        // An item's diff, and a file its worker saved, for a client reviewing
        // it away from the desktop: reads only (DaemonQueueRead.swift).
        case "queue_item_diff", "queue_evidence_read":
            guard Queue.isItemId(id) else { return fail("\(action) needs an item id (q…)") }
            let diff = action == "queue_item_diff"
            let key = diff ? "path" : "name"
            let which = req[key]?.stringValue
            if which == nil && !(diff && req[key] == nil) { return fail("Invalid argument: \(key) must be a string") }
            inBackground({ diff ? QI.itemDiff(root, id, path: which) : QI.evidenceRead(root, id, name: which ?? "") }) { [weak self] o in
                if !client.closed { self?.replyControl(client, o) }
            }
            return

        // A Stack ready card's actions: Dismiss, Open diff, Open PR / Push to
        // PR (pushes the accepted commit, creates its PR unless one is open;
        // never merges).
        case "queue_stack_dismiss", "queue_stack_diff", "queue_stack_pr":
            return queueStackAction(client: client, action: action, req: req, root: root)

        case "queue_ready", "queue_unready", "queue_drop", "queue_decide", "queue_accept", "queue_send_back",
             "queue_recheck", "queue_update_base", "queue_ask_agent", "queue_unsent_clear", "queue_overrule",
             "queue_retry", "queue_allow":
            break

        // Change lead (docs/queue.md, "Change the lead"): yours, so never from
        // an agent's pane (Queue.agentMay). The panes it may go to, and the move.
        case "queue_lead_panes":
            return reply(["panes": .array(queueLeadCandidates())])
        case "queue_set_lead":
            let (to, error) = queueLeadPaneError(req["pane"]?.stringValue ?? "")
            if !error.isEmpty { return fail(error) }
            replyControl(client, queueSetLead(root, id: id, to: to))
            return
        // New lead: opens an agent that takes over from a closed one (DaemonQueueNewLead.swift).
        case "queue_new_lead":
            return queueNewLead(client, root: root, id: id)

        case "queue_start", "queue_stop", "queue_status", "queue_resume":
            // The runner (DaemonQueueRunner.swift).
            queueRunnerAction(client: client, action: action, root: root, id: id)
            return

        default:
            return fail("Unknown command: \(action)")
        }

        // The rest name an item (or, for ready and drop, a stack).
        if action == "queue_unready" && Queue.isStackId(id) {
            return fail("Move to draft is for one item, not a stack (\(id)): name the item to hold")
        }
        var targets: [QueueItem] = []
        let isStack = Queue.isStackId(id)
        if isStack {
            switch Queue.loadStack(qdir, id) {
            case .failure(let e): return fail(e.message)
            case .success(let st):
                for iid in st.items { if case .success(let it) = Queue.loadItem(qdir, iid) { targets.append(it) } }
            }
        } else {
            switch Queue.loadItem(qdir, id) {
            case .failure(let e): return fail(e.message.isEmpty ? "No queue item \(id)" : e.message)
            case .success(let it): targets.append(it)
            }
        }
        let single = targets.count == 1 && !isStack
        if !single && ["queue_decide", "queue_accept", "queue_send_back", "queue_recheck", "queue_update_base",
                       "queue_ask_agent", "queue_unsent_clear", "queue_overrule", "queue_retry", "queue_allow"].contains(action) {
            return fail("\(action.replacingOccurrences(of: "queue_", with: "")) is for one item, not a stack (\(id))")
        }
        switch action {
        case "queue_ask_agent":
            // Ask an agent / Get a second opinion: a draft of your answer.
            return replyControl(client, queueAskAgent(root, targets[0], another: req["another"]?.boolValue ?? false))
        case "queue_unsent_clear":
            return replyControl(client, queueUnsentClear(root, targets[0], look: req["look"]?.boolValue ?? false,
                                                         looked: req["seen"].map { $0.stringValue ?? "" }))
        case "queue_overrule":
            return replyControl(client, queueOverrule(root, targets[0], text: req["text"]?.stringValue ?? ""))
        default: break
        }
        // While the agent reviews, the item isn't yours yet: acting would race
        // its verdict. Stop the reviewer first (queue_decide).
        func underReview(_ it: QueueItem) -> String {
            guard Queue.reviewing(it) else { return "" }
            return "The agent is still reviewing \(it.id): wait for its verdict, or stop the reviewer first "
                + "(Decide without the reviewer, or cortland-ctl queue decide \(it.id))"
        }
        let beingUpdated = single && queueRunner(root).updating.contains(targets[0].id)
        if beingUpdated && ["queue_accept", "queue_send_back", "queue_retry", "queue_allow"].contains(action) {
            return fail("\(targets[0].id) is being updated onto its base: try again once that's done")
        }

        switch action {
        case "queue_decide":
            var it = targets[0]
            guard Queue.reviewing(it) else {
                return fail(it.state == .review ? "\(it.id) isn't under agent review: it's yours already"
                    : "\(it.id) isn't in review (it's \(it.state.rawValue))")
            }
            let model = it.reviewModel
            // Its round: a reviewer still starting hasn't counted one yet.
            let round = Queue.reviewerStarted(it) ? max(1, it.reviewRound) : it.reviewRound + 1
            queueStopReview(root, &it, why: "you decide without the reviewer")
            if case .failure(let e) = Queue.saveItem(qdir, it) { return fail(e.message) }
            var reviews = Queue.readReviews(qdir, it.id)
            var entry: [String: JSONValue] = [
                "round": .number(Double(round)), "verdict": .string(""), "label": .string("stopped"),
                "text": .string("You decided without the reviewer: it was stopped before its verdict."),
                "by": .string("you"), "action": .string("stopped"), "at": .string(Queue.now()),
            ]
            if !model.isEmpty { entry["review_model"] = .string(model) }
            reviews.append(.object(entry))
            Queue.writeReviews(qdir, it.id, reviews)
            if let t = tasks[it.task] { saveTask(t) }
            queueChanged(root)
            reply(["id": .string(it.id), "state": .string(it.state.rawValue)])

        case "queue_accept":
            let it = targets[0]
            // The commit the caller was looking at (queue_show's `head`): given,
            // only that one is accepted. A bad value is refused, not ignored.
            let expected = req["expect_commit"].map { ($0.stringValue ?? "").lowercased() }
            if let expected, !Queue.isCommitId(expected) {
                return fail("Invalid argument: expect_commit must be a full commit id (40 or 64 hex digits)")
            }
            let e = underReview(it)
            if !e.isEmpty { return fail(e) }
            let t = Queue.next(it.state, .accept)
            if t.state == nil { return fail(t.error) }
            // One that may be refused for its commit takes the verdict from the lead only once it isn't.
            if expected == nil { queueTakeVerdict(root, it) }
            // The commit you accept: the branch as it is now.
            let iid = it.id, branch = it.branch, task = it.task
            let accept: (String) -> Void = { [weak self] commit in
                guard let self, !client.closed else { return }
                guard case .success(var cur) = Queue.loadItem(qdir, iid), cur.task == task, cur.branch == branch else {
                    return self.replyControl(client, ipcFail("\(iid) changed while it was being accepted: look again"))
                }
                if Queue.reviewing(cur) {
                    return self.replyControl(client, ipcFail("The agent is reviewing \(iid) again: wait for its verdict"))
                }
                if self.queueRunner(root).updating.contains(iid) {
                    return self.replyControl(client, ipcFail("\(iid) is being updated onto its base: try again once that's done"))
                }
                if let expected {
                    if commit.isEmpty {
                        return self.replyControl(client, ipcFail("Nothing was accepted: can't read the commit of \(iid)'s branch "
                            + "\(branch.isEmpty ? "(none)" : branch), which was to be at \(QI.shortSha(expected)). Look again."))
                    }
                    if commit != expected {
                        return self.replyControl(client, ipcFail("Nothing was accepted: \(iid)'s branch \(branch) is at "
                            + "\(QI.shortSha(commit)) now, not \(QI.shortSha(expected)). Look again."))
                    }
                    cur = self.queueTakeVerdict(root, cur)
                }
                let e = self.queueAcceptItem(root, &cur, by: "you", text: "", commit: commit)
                if !e.isEmpty { return self.replyControl(client, ipcFail(e)) }
                var out: [String: JSONValue] = ["id": .string(cur.id), "state": .string(cur.state.rawValue),
                                                "branch": .string(cur.branch)]
                if !commit.isEmpty { out["accepted_commit"] = .string(commit) }
                self.replyControl(client, ipcOk(out))
                self.queueChanged(root)
            }
            if branch.isEmpty { return accept("") }
            runGitAsync(arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)^{commit}"], currentDirectory: root) {
                accept($0.succeeded ? $0.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "")
            }

        case "queue_send_back":
            var it = targets[0]
            let text = (req["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return fail("send-back needs your feedback") }
            it = queueTakeVerdict(root, it)
            let e = queueSendBackError(root, it)
            if !e.isEmpty { return fail(it.state == .review ? queueKeepFeedback(root, it.id, text: text, why: e) : e) }
            let r = underReview(it)
            if !r.isEmpty { return fail(r) }
            // Its worker gone: resumed, then the feedback; the reply once it runs.
            let resume = queueWorkerPane(it).isEmpty
            let iid = it.id
            let err = queueSendBackItem(root, &it, by: "you", text: text) { [weak self] e in
                guard resume, let self, !client.closed else { return }
                if !e.isEmpty { return self.replyControl(client, ipcFail(e)) }
                self.replyControl(client, ipcOk(["id": .string(iid), "state": .string("running"), "resumed": .bool(true)]))
            }
            if !err.isEmpty { return fail(err) }
            if resume { return }
            reply(["id": .string(it.id), "state": .string(it.state.rawValue)])
            queueTick(root)

        case "queue_recheck", "queue_update_base":
            queueRecheck(client: client, root: root, item: targets[0], update: action == "queue_update_base", req: req,
                         underReview: underReview(targets[0]))

        case "queue_ready":
            let hasChecks = queueRepoHasChecks(root)
            var marked: [QueueItem] = []
            for var it in targets {
                if !single && it.state != .draft { continue }
                let can = Queue.canMarkReady(it, repoHasChecks: hasChecks)
                if !can.ok { return fail("\(it.id): \(can.why)") }
                Queue.apply(&it, .markReady)
                marked.append(it)
            }
            // Fixes just marked ready move up their stack, in front of the first
            // item that hasn't started (Queue.placeFix), so they run next; a loose
            // one goes after the newest fix in line (Queue.chainLooseFix). All of
            // it is worked out before anything is saved, over the queue as it is,
            // with the items the runner is starting counted as started.
            var all = Queue.loadItems(qdir)
            for i in all.indices {
                if let m = marked.first(where: { $0.id == all[i].id }) { all[i] = m }
            }
            let starting = queueRunners[root]?.starting ?? []
            var held: [String: QueueState] = [:]
            for i in all.indices where starting.contains(all[i].id) {
                held[all[i].id] = all[i].state
                all[i].state = .running
            }
            var stacks: [String: QueueStack] = [:]
            var rewired: [String] = [], fixes: [String] = []
            var moved: [JSONValue] = []
            for m in marked where !m.fixOf.isEmpty {
                if m.stack.isEmpty {
                    if let i = all.firstIndex(where: { $0.id == m.id }) {
                        var x = all[i]
                        Queue.chainLooseFix(&x, items: all)
                        all[i] = x
                    }
                    continue
                }
                if stacks[m.stack] == nil {
                    guard case .success(let st) = Queue.loadStack(qdir, m.stack) else { continue }
                    stacks[m.stack] = st
                }
                var st = stacks[m.stack]!
                let place = Queue.placeFix(&st, items: &all, fixId: m.id)
                stacks[m.stack] = st
                if place.before.isEmpty { continue }
                fixes.append(m.id)
                for c in place.changed where c != m.id && !rewired.contains(c) { rewired.append(c) }
                moved.append(.object(["id": .string(m.id), "fix_of": .string(m.fixOf), "before": .string(place.before)]))
            }
            for i in all.indices { if let s = held[all[i].id] { all[i].state = s } }
            // Saved so the runner, reading the files meanwhile, never sees an item
            // free to start early: first the items now waiting on a fix (blocked
            // while the fix on disk is still a draft), then the fixes, then the rest.
            var order = rewired.filter { !fixes.contains($0) }
            order += fixes
            for m in marked where !order.contains(m.id) { order.append(m.id) }
            for sid in order {
                guard let x = all.first(where: { $0.id == sid }) else { continue }
                if case .failure(let e) = Queue.saveItem(qdir, x) { return fail(e.message) }
            }
            for st in stacks.values {
                if case .failure(let e) = Queue.saveStack(qdir, st) { return fail(e.message) }
            }
            // Yours: what it runs with, as you see it now.
            for it in marked { queueTrust(root: root, item: it) }
            var res: [String: JSONValue] = ["ready": .array(marked.map { .string($0.id) })]
            if !moved.isEmpty { res["moved"] = .array(moved) }
            reply(res)
            if !marked.isEmpty { changed() }

        case "queue_retry", "queue_allow":
            // A fresh run of an item in review, blocked or stale: a new
            // worktree and branch, from its spec as it is now. After a
            // sandbox denial, `queue_allow` lets its sandbox write `path`
            // (a running one's rules can't change), and `unsandboxed` runs
            // it without one.
            var it = targets[0]
            let before = it
            if action == "queue_allow" {
                let path = Queue.cleanPath((req["path"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
                    return fail("queue allow needs an existing absolute path (a host goes in allow_hosts in config.toml, "
                        + "for every sandboxed pane)")
                }
                if Sandbox.opensHome(path, home: daemonHomeDirectory()) {
                    return fail("\(path) would hand the sandbox your whole home: allow a folder inside it, or re-run the "
                        + "item unsandboxed")
                }
                if !it.sandboxAllow.contains(path) { it.sandboxAllow.append(path) }
            }
            if req["unsandboxed"]?.boolValue == true { it.sandbox = false }
            var error = ""
            if !Queue.apply(&it, .retry, error: &error) { return fail(error) }
            if case .failure(let e) = Queue.saveItem(qdir, it) { return fail(e.message) }
            queueTrust(root: root, item: it)
            // The new run gets reviews of its own (the old ones stay in its task file).
            for path in [Queue.reviewsPath(qdir, it.id), Queue.reviewStatePath(qdir, it.id), Queue.answersPath(qdir, it.id),
                         Queue.unsentFeedbackPath(qdir, it.id)] {
                try? FileManager.default.removeItem(atPath: path)
            }
            queueRetryEndRun(root, before)
            queueMarkStale(root, it.id)
            var out: [String: JSONValue] = ["id": .string(it.id), "state": .string(it.state.rawValue)]
            if !it.sandbox { out["sandbox"] = .bool(false) }
            if !it.sandboxAllow.isEmpty { out["sandbox_allow"] = .array(it.sandboxAllow.map { .string($0) }) }
            reply(out)
            changed()

        case "queue_unready":
            // Move to draft: a hold on one ready item that hasn't started,
            // decided against the item as it is now. Nothing else changes.
            var it = targets[0]
            var why = Queue.unreadyBlocker(it)
            if why.isEmpty { why = queueUnreadyLiveError(it.id) }
            if !why.isEmpty { return fail(why) }
            var error = ""
            if !Queue.apply(&it, .unready, error: &error) { return fail(error) }
            if case .failure(let e) = Queue.saveItem(qdir, it) { return fail(e.message) }
            reply(["id": .string(it.id), "state": .string(it.state.rawValue)])
            changed()

        case "queue_drop":
            var dropped: [String] = []
            // Dropping a stack's last open item, or a loose item's fix, can
            // leave the rest ready for a PR.
            let items = Queue.loadItems(qdir)
            var stacksBefore: [String: QueueReadySnap] = [:]
            for it in targets where !it.stack.isEmpty && stacksBefore[it.stack] == nil {
                stacksBefore[it.stack] = queueReadySnap(root, stack: it.stack)
            }
            for var it in targets {
                if !single && (it.state == .done || it.state == .dropped) { continue }
                var error = ""
                let wasState = it.state
                if !Queue.apply(&it, .drop, error: &error) { return fail("\(it.id): \(error)") }
                it.finished = Queue.now()
                if case .failure(let e) = Queue.saveItem(qdir, it) { return fail(e.message) }
                dropped.append(it.id)
                // Its run ends (its worker stops, its task is done), and what
                // started on it goes stale. Its worktree and branch stay.
                if !it.task.isEmpty { queueEndRun(root, taskId: it.task, workerId: it.workerId, id: it.id, state: "dropped") }
                queueCancelChecks(root, it.id)
                if Queue.started(wasState) || wasState == .done { queueMarkStale(root, it.id) }
            }
            for (sid, before) in stacksBefore { queueStackReadyCheck(root, sid, before: before) }
            // By the chain as it was: a dropped fix is no longer in it.
            let loose = Set(items.filter { dropped.contains($0.id) && !$0.fixOf.isEmpty }.map { Queue.looseRootOf($0, items) })
            for id in loose where !id.isEmpty { queueLooseReadyCheck(root, id, before: QueueReadySnap(items: items)) }
            reply(["dropped": .array(dropped.map { .string($0) })])
            if !dropped.isEmpty { changed() }

        default:
            fail("Unknown command: \(action)")
        }
    }

    /// queue_list: every item in panel order (filtered by state or stack),
    /// with why each ready one waits and each started one's current step, and
    /// the stacks they belong to.
    /// queue_show: one item, its spec, report and timeline too.
    func queueListOrShow(client: ControlClient, action: String, req: [String: JSONValue], root: String, id: String) {
        let qdir = Queue.queueDir(root)
        let wantState = (req["state"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantStack = (req["stack"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !wantState.isEmpty && QueueState(name: wantState) == nil {
            replyControl(client, ipcFail("Unknown state " + wantState))
            return
        }
        let show = action == "queue_show"
        if show && !Queue.isItemId(id) {
            replyControl(client, ipcFail("queue show needs an item id (q…)"))
            return
        }
        var errors: [String] = []
        let items = Queue.loadItems(qdir, errors: &errors)
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let lookup: Queue.Lookup = { byId[$0] }
        func annotated(_ it: QueueItem, body: Bool) -> [String: JSONValue] {
            var o = Queue.toJSON(it, body: body)
            o["file"] = .string(Queue.itemPath(qdir, it.id))
            // The worker's and reviewer's panes, for Go to pane, Go to reviewer, Answer, and Open.
            let pane = queueWorkerPane(it)
            if !pane.isEmpty { o["pane"] = .string(pane) }
            let reviewerPane = queueReviewerPane(it)
            if !reviewerPane.isEmpty { o["reviewer_pane"] = .string(reviewerPane) }
            if it.state == .ready {
                let deps = Queue.depsMet(it, lookup: lookup)
                if !deps.met { o["waiting"] = .string(deps.why) }
                // Move to draft: offered while nothing stands in the way now; else why not.
                var why = Queue.unreadyBlocker(it)
                if why.isEmpty { why = queueUnreadyLiveError(it.id) }
                if why.isEmpty { o["unready"] = .bool(true) } else { o["unready_note"] = .string(why) }
            }
            // Resume: its worker's session is gone and it can carry on; else why not.
            if it.state == .review || it.state == .blocked {
                let why = queueResumeError(root, it, automatic: false)
                if why.isEmpty { o["resumable"] = .bool(true) } else if pane.isEmpty { o["resume_note"] = .string(why) }
            }
            if it.state == .checking {
                let wait = queueCheckWait(root, it.id)
                if !wait.isEmpty { o["waiting"] = .string(wait) }
                if queueRunners[root]?.windowWaiting[it.id] != nil { o["waits_for_window"] = .bool(true) }
            }
            return o
        }
        /// Why its checks came to what they did: checks_explain, from the facts.
        func explained(_ o: [String: JSONValue], _ f: [String: JSONValue]?, _ last: [String: JSONValue],
                       _ attempts: Int) -> [String: JSONValue] {
            guard let f else { return o }
            var o = o
            o["checks_explain"] = .object(QueueExplain.checksExplain(item: o, last: last, attempts: attempts, facts: f))
            return o
        }
        /// How it was verified: from what's here already, so no git and no more files.
        func verified(_ o: [String: JSONValue], _ it: QueueItem, _ last: [String: JSONValue], whole: Bool) -> JSONValue {
            .object(Queue.verification(o, last: last, reviewMode: Queue.reviewModeOf(it, configured: queueSettings.review).rawValue,
                                       whole: whole))
        }
        /// What you're asked of one in review that's yours to decide.
        func asked(_ o: [String: JSONValue], _ it: QueueItem) -> JSONValue? {
            guard it.state == .review, !Queue.reviewing(it), it.leadAsked.isEmpty else { return nil }
            let pictures = Queue.evidence(qdir, it.id).filter { $0.kind == "image" }.count
            let ask = Queue.reviewAsk(o, reviews: Queue.readReviews(qdir, it.id), pictures: pictures)
            return ask.isEmpty ? nil : .object(ask)
        }
        if show {
            guard let it = byId[id] else {
                replyControl(client, ipcFail("No queue item \(id) in \(root)"))
                return
            }
            var o = annotated(it, body: true)
            let report = (qdir as NSString).appendingPathComponent("reports/\(it.id).md")
            if let text = try? String(contentsOfFile: report, encoding: .utf8), !text.isEmpty { o["report"] = .string(text) }
            if let claims = try? JSONDecoder().decode([String: JSONValue].self, from: Data(it.reportClaims.utf8)), !claims.isEmpty {
                o["report_claims"] = .object(claims)
            }
            let evidence = Queue.evidence(qdir, it.id)
            if !evidence.isEmpty { o["evidence"] = .array(evidence.map(\.json)) }
            // The last checks, one entry each; every run of them; each review's verdict.
            if let data = FileManager.default.contents(atPath: Queue.checksResultsPath(qdir, it.id)),
               let checks = try? JSONDecoder().decode(JSONValue.self, from: data), checks.arrayValue != nil {
                o["checks_results"] = checks
            }
            let attempts = Queue.loadAttempts(qdir, it.id)
            if !attempts.isEmpty { o["check_attempts"] = .array(attempts.map { .object($0) }) }
            let reviews = Queue.readReviews(qdir, it.id)
            if !reviews.isEmpty { o["reviews"] = .array(reviews) }
            let ups = Queue.loadBaseUpdates(qdir, it.id)
            if !ups.isEmpty { o["base_updates"] = .array(ups.map { .object($0) }) }
            if it.state == .review, let unsent = try? String(contentsOfFile: Queue.unsentFeedbackPath(qdir, it.id), encoding: .utf8),
               !unsent.isEmpty {
                o["unsent_feedback"] = .string(unsent)
            }
            if let lead = queueLeadPaneJSON(root, it) { o["lead_pane"] = lead }
            // The lead's answers to its worker, and what became of them.
            let answers = Queue.readAnswers(qdir, it.id)
            if !answers.isEmpty { o["answers"] = .array(answers) }
            // Blocked on the worker's question: the whole latest question,
            // which the reason cuts short, which question it is, the lead's
            // escalation of it, and an agent's draft of your answer.
            let kind = Queue.blockedKind(it)
            if kind == "question" || kind == "sandbox" {
                let (asked, askedAt) = queueOpenQuestion(it, root: root)
                var reason = it.reason
                if reason.hasSuffix("\u{2026}") { reason.removeLast() }
                if !asked.isEmpty && Queue.simplified(asked).hasPrefix(Queue.simplified(reason)) {
                    o["question"] = .string(asked)
                }
                if kind == "question" {
                    if !askedAt.isEmpty { o["question_at"] = .string(askedAt) }
                    let advice = queueLeadAdvice(root, it)
                    if !advice.isEmpty { o["lead_advice"] = .object(advice) }
                    let draft = queueDraftJSON(root, it)
                    if !draft.isEmpty { o["draft"] = .object(draft) }
                }
            }
            // What its sandbox refused, and the host its worker was stopped by. Not for
            // a sandboxed caller: the lines have config.toml's lists in them.
            let own = !client.restricted
            if own, let session = findSession(paneId: queueWorkerPane(it)), let sandbox = session.sandbox {
                o["network_mode"] = .string(sandbox.networkMode)
                o.merge(refusals(of: session).json) { $1 }
            }
            let host = Queue.deniedHost(it)
            if !host.isEmpty {
                o["denied_host"] = .string(host)
                // Its pane is gone, and what it was refused with it.
                if own, o["refused_hosts"] == nil {
                    o.merge(sandboxConfig.describe(RefusedHosts(entry: host), paneHosts: [], workspace: it.worktree,
                                                   home: daemonHomeDirectory()).json) { $1 }
                }
            }
            // Its stack's (or loose item's) integration view, as queue_list has it.
            let unit = Queue.unitIdOf(it, items)
            let refresh = req["refresh"]?.boolValue == true
            let cache = queueBG()
            let merging = queueCandidateRuns(root)
            let next = IntegrationLookups()
            let live = queueTimelineLive(root, it)
            let known = tasks
            inBackground({ () -> (head: String, view: [String: JSONValue]?, overlap: [String: JSONValue]?,
                                  timeline: [String: JSONValue]) in
                // Read before the rest: if the branch moves meanwhile, `head` is the older
                // commit, and accepting with it (queue_accept's expect_commit) is refused.
                let head = it.state == .review && !it.branch.isEmpty ? QI.branchCommit(root, "refs/heads/" + it.branch) : ""
                let timeline = Queue.timeline(it, records: Queue.timelineRecords(qdir, it, items: items, known: known, deep: true),
                                              live: live)
                let def = QI.defaultBranch(root)
                let view = unit.isEmpty ? nil : QI.integrationViews(root, items: items, def: def, refs: nil, cache: cache,
                                                                     only: unit, refresh: refresh, next: next).first
                // What else touches its files, as queue_list has it: after its
                // own view, so a refresh counts. The others' views are only
                // read for what's merged; nothing is looked up for them.
                let refs = QI.loadRefs(root)
                let views = items.contains { $0.state == .done }
                    ? QI.integrationViews(root, items: items, def: def, refs: refs, cache: cache, only: "", refresh: false,
                                          next: nil)
                    : []
                return (head, view, QI.overlapViews(root, items: items, def: def, refs: refs, views: views)[id], timeline)
            }) { [weak self] got in
                guard let self else { return }
                var o = o
                let view = got.view
                if !got.head.isEmpty { o["head"] = .string(got.head) }
                if let ov = got.overlap, !ov.isEmpty { o["overlap"] = .object(ov) }
                if !got.timeline.isEmpty { o["timeline"] = .object(got.timeline) }
                if let step = got.timeline["now"] { o["step"] = step }
                if let view {
                    self.queueAfterViews(root, views: [view], refresh: refresh, merging: merging, next: next)
                    o["integration"] = .object(self.withPublish(root, view))
                }
                self.queueChecksFacts(root, it, items: items) { [weak self] f, last, n in
                    guard let self, !client.closed else { return }
                    var o = explained(o, f, last, n)
                    o["verification"] = verified(o, it, last, whole: true)
                    o["ask"] = asked(o, it)
                    self.replyControl(client, ipcOk(["item": .object(o)]))
                }
            }
            return
        }
        var out: [JSONValue] = []
        var stackIds: [String] = []
        for it in Queue.panelOrder(items) {
            if !wantState.isEmpty && it.state.rawValue != wantState { continue }
            if !wantStack.isEmpty && it.stack != wantStack { continue }
            // Without git's facts here (a key left out is unknown): queue show has them.
            var o = annotated(it, body: false)
            // Its current step, in its timeline's words.
            if !it.task.isEmpty && it.state != .done && it.state != .dropped {
                let records = Queue.timelineRecords(qdir, it, items: items, known: tasks, deep: false)
                o["step"] = Queue.timeline(it, records: records, live: queueTimelineLive(root, it))["now"]
            }
            let (last, n) = Queue.lastAttempt(qdir, it.id)
            if !(last.isEmpty && it.checks.isEmpty && it.state != .checking) {
                o = explained(o, ["worker_pane": .bool(!queueWorkerPane(it).isEmpty),
                                  "updating": .bool(queueRunners[root]?.updating.contains(it.id) ?? false)], last, n)
            }
            o["verification"] = verified(o, it, last, whole: false)
            o["ask"] = asked(o, it)
            out.append(.object(o))
            if !it.stack.isEmpty && !stackIds.contains(it.stack) { stackIds.append(it.stack) }
        }
        // What holds each stack's (or loose item's) PR: git's branches, then the cards.
        queueGitFacts(root) { [weak self] facts in
            guard let self, !client.closed else { return }
            let def = facts.defaultBranch
            // A ready or held card: what stackReadyJSON says, with what git knows
            // of its branch (Publishing adds the rest).
            let reviewMode = Queue.reviewModeOf(QueueItem(), configured: self.queueSettings.review).rawValue
            func readyJSON(_ rd: QueueStackReady) -> [String: JSONValue] {
                var ro = Queue.stackReadyJSON(rd, items: items, reviewMode: reviewMode)
                let exists = facts.tips[rd.branch] != nil
                ro["exists"] = .bool(exists)
                ro["merged"] = .bool(exists && facts.merged.contains(rd.branch))
                return ro
            }
            var stacks: [JSONValue] = []
            // Each card's ready (or held) object, by its index in stacks: what
            // git and origin add to it is looked up off the loop.
            var cards: [(index: Int, key: String, rd: QueueStackReady)] = []
            for sid in stackIds {
                guard case .success(let st) = Queue.loadStack(qdir, sid) else { continue }
                var so: [String: JSONValue] = ["id": .string(st.id), "title": .string(st.title),
                                               "items": .array(st.items.map { .string($0) })]
                if !st.prUrl.isEmpty { so["pr_url"] = .string(st.prUrl) }
                if let it = Queue.leadItem(of: st, items: items), let lead = self.queueLeadPaneJSON(root, it) { so["lead_pane"] = lead }
                // Every phase accepted: the stack's review. Every phase accepted
                // but a fix still open (a draft included): held, never ready.
                let rd = Queue.stackReady(st, items: items, defaultBranch: def)
                if rd.ready {
                    so["ready"] = .object(readyJSON(rd))
                    cards.append((stacks.count, "ready", rd))
                } else if rd.held {
                    so["held"] = .object(readyJSON(rd))
                    cards.append((stacks.count, "held", rd))
                }
                stacks.append(.object(so))
            }
            // Each loose item accepted and not merged: a stack of one for its own
            // card (loose: true; its id the item's), or `held` while a fix of it
            // is open, as a stack is: shown even if you'd dismissed it, as that
            // was before the fix.
            if wantState.isEmpty && wantStack.isEmpty {
                for it in items {
                    let rd = Queue.looseReady(it, items: items, defaultBranch: def)
                    guard rd.held || (rd.ready && !rd.dismissed), facts.tips[rd.branch] != nil,
                          !facts.merged.contains(rd.branch) else { continue }
                    var ro = readyJSON(rd)
                    // One item: its title, not "1 · title".
                    if case .array(var phases)? = ro["phases"], case .object(var p0)? = phases.first {
                        p0["label"] = .string(it.title)
                        phases[0] = .object(p0)
                        ro["phases"] = .array(phases)
                    }
                    cards.append((stacks.count, rd.held ? "held" : "ready", rd))
                    stacks.append(.object(["id": .string(it.id), "title": .string(it.title), "items": .array([.string(it.id)]),
                                           "loose": .bool(true), rd.held ? "held" : "ready": .object(ro)]))
                }
            }
            var res: [String: JSONValue] = ["root": .string(root), "items": .array(out)]
            if !def.isEmpty { res["default_branch"] = .string(def) }
            if !errors.isEmpty { res["errors"] = .array(errors.map { .string($0) }) }
            // Publishing's part (DaemonIntegration.swift): each card's place
            // against origin, and every stack's and loose item's integration view.
            let refresh = req["refresh"]?.boolValue == true
            let cache = self.queueBG()
            let merging = self.queueCandidateRuns(root)
            let next = IntegrationLookups()
            self.inBackground({ [stacks, res, cards] () -> [String: JSONValue] in
                var stacks = stacks
                let refs = QI.loadRefs(root)
                for card in cards {
                    guard var so = stacks[card.index].objectValue, var ro = so[card.key]?.objectValue else { continue }
                    for (k, v) in QI.cardFacts(root, card.rd, items: items, refs: refs, def: def, shown: ro) { ro[k] = v }
                    so[card.key] = .object(ro)
                    stacks[card.index] = .object(so)
                }
                let views = def.isEmpty ? [] : QI.integrationViews(root, items: items, def: def, refs: refs, cache: cache,
                                                                    only: wantStack, refresh: refresh, next: next)
                var viewOf: [String: [String: JSONValue]] = [:]
                for v in views { viewOf[v["unit"]?.stringValue ?? ""] = v }
                // A held loose item whose accepted work is all merged (a squash
                // git can't tell) has no PR held back: its fix's own station is enough.
                stacks.removeAll { v in
                    let so = v.objectValue ?? [:]
                    guard so["loose"]?.boolValue == true, so["held"] != nil else { return false }
                    let its = viewOf[so["id"]?.stringValue ?? ""]?["items"]?.arrayValue ?? []
                    return !its.isEmpty && its.allSatisfy {
                        let at = $0.objectValue?["in"]?.stringValue ?? ""
                        return at == "merged" || at == "not_accepted"
                    }
                }
                for i in stacks.indices {
                    guard var so = stacks[i].objectValue, let v = viewOf[so["id"]?.stringValue ?? ""] else { continue }
                    so["integration"] = .object(v)
                    // Keep ready.merged true once the branch is deleted: the view goes
                    // by the accepted commits, and phones go by ready.merged.
                    if v["status"]?.stringValue == "merged", var ro = so["ready"]?.objectValue {
                        ro["merged"] = .bool(true)
                        so["ready"] = .object(ro)
                    }
                    stacks[i] = .object(so)
                }
                var res = res
                res["stacks"] = .array(stacks)
                if !views.isEmpty { res["integration"] = .array(views.map { .object($0) }) }
                // Each item's overlap with the rest of the queue, also when the
                // list is narrowed (every unit's view is then read for it).
                let overlap = QI.overlapViews(root, items: items, def: def, refs: refs, views: wantStack.isEmpty ? views
                    : QI.integrationViews(root, items: items, def: def, refs: refs, cache: cache, only: "", refresh: false,
                                          next: nil))
                if !overlap.isEmpty {
                    res["items"] = .array((res["items"]?.arrayValue ?? []).map { v in
                        guard var o = v.objectValue, let ov = overlap[o["id"]?.stringValue ?? ""] else { return v }
                        o["overlap"] = .object(ov)
                        return .object(o)
                    })
                }
                return res
            }) { [weak self] res in
                guard let self else { return }
                var res = res
                let views = (res["integration"]?.arrayValue ?? []).compactMap(\.objectValue)
                self.queueAfterViews(root, views: views, refresh: refresh, merging: merging, next: next)
                if !views.isEmpty { res["integration"] = .array(views.map { .object(self.withPublish(root, $0)) }) }
                res["stacks"] = .array((res["stacks"]?.arrayValue ?? []).map { v in
                    guard var so = v.objectValue, let iv = so["integration"]?.objectValue else { return v }
                    so["integration"] = .object(self.withPublish(root, iv))
                    return .object(so)
                })
                // Plans agents proposed, waiting for the person's Add.
                let proposals = self.queueProposalsJSON(root)
                if !proposals.isEmpty { res["proposals"] = .array(proposals) }
                if !client.closed { self.replyControl(client, ipcOk(res)) }
            }
        }
    }

    /// After the views were read: an open PR nobody watches yet is watched,
    /// a merge check of commits that moved is stopped, what's due is
    /// looked up in the background, and a card git now finds merged is
    /// announced.
    func queueAfterViews(_ root: String, views: [[String: JSONValue]], refresh: Bool, merging: [String: String],
                         next: IntegrationLookups) {
        let run = queueRunner(root)
        // git can find a card merged before GitHub says so (main pulled here),
        // and a merged card's PR isn't watched: no other event comes, so
        // every open panel is told.
        var newlyMerged = false, news = refresh
        for v in views {
            guard let unit = v["unit"]?.stringValue, !unit.isEmpty else { continue }
            let status = v["status"]?.stringValue ?? ""
            if status == "merged", let was = run.viewStatus[unit], was != "merged" { newlyMerged = true }
            run.viewStatus[unit] = status
            // The list of every repository says what the card does, of
            // accepted work with no PR too: a branch may have moved unseen.
            guard v["pr"] == nil, let kept = queueSeen[root]?.facts[unit]?.objectValue?["view"]?.objectValue else { continue }
            let said = QueueNext.nextStep(kept), now = QueueNext.nextStep(v)
            if ["headline", "action", "expect_commit"].contains(where: { said[$0] != now[$0] }) { news = true }
        }
        if newlyMerged {
            queueOverviewLook(root)
            queueChanged(root)
        }
        // What it found is news to the list of every repository too.
        if news { queueOverviewLook(root) }
        let watch = queuePrWatches[root] ?? QueuePrWatch()
        if refresh || (!watch.working && watch.nextMs == 0 && views.contains { v in
            let pr = v["pr"]?.objectValue ?? [:]
            let state = pr["state"]?.stringValue ?? ""
            return !pr.isEmpty && (state.isEmpty || state == "OPEN")
        }) {
            queuePrWatch(root)
        }
        for v in views { queueCandidateViewed(root, before: merging, view: v) }
        queueIntegrationLookUp(root, next)
    }

    /// queue_add: a spec (or a stack: true plan) becomes a draft, or ready
    /// when you add it --ready. From an agent's pane nothing may widen what
    /// runs (Queue.limitAgentItem), and it's always a draft.
    /// `dryRun`: a proposal's check (queue_propose validates as add would and
    /// creates nothing). `person`: a proposal's Add, the agent's plan limited
    /// as from its pane, then the person's choices applied to each item.
    /// `leaderless`: that pane has closed, so nobody leads it, whatever its
    /// `lead:` says: another pane may have the name by now.
    func queueAdd(root: String, req: [String: JSONValue], agent: Bool, adder: String, restricted: Bool = false,
                  leaderless: Bool = false, dryRun: Bool = false,
                  person: ((inout QueueItem, Int) -> Void)? = nil) -> [String: JSONValue] {
        let qdir = Queue.queueDir(root)
        let taken: (String) -> Bool = {
            FileManager.default.fileExists(atPath: Queue.itemPath(qdir, $0))
                || FileManager.default.fileExists(atPath: Queue.stackPath(qdir, $0))
        }
        let text = req["text"]?.stringValue ?? ""
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 200_000 {
            return ipcFail("queue add needs a spec")
        }
        // A proposal's Add is the person's: ready when their choice says so.
        let wantReady = req["ready"]?.boolValue == true && (!agent || person != nil)
        // Added ready by you (your queue add, or your Add on a proposal's
        // preview): what it runs with is yours.
        let yours = !agent || person != nil
        var after: [String] = []
        for v in req["after"]?.arrayValue ?? [] {
            after.append((v.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        for a in after where !Queue.isItemId(a) || !FileManager.default.fileExists(atPath: Queue.itemPath(qdir, a)) {
            return ipcFail("No queue item \(a) to come after")
        }
        let afterModeText = req["after_mode"]?.stringValue ?? ""
        let afterMode = QueueAfterMode(rawValue: afterModeText)
        if !afterModeText.isEmpty && afterMode == nil { return ipcFail("--after-mode is accept, checks or merged") }
        let hasChecks = queueRepoHasChecks(root)
        var limited: [String] = []
        // Overrides from the command line, on top of the file's own fields.
        func override(_ it: inout QueueItem, _ index: Int) {
            if let w = req["worker"]?.stringValue, !agent { it.worker = w }
            if agent {
                var dropped = Queue.limitAgentItem(&it)
                if req["worker"] != nil { dropped.append("--worker") }
                for k in dropped where !limited.contains(k) { limited.append(k) }
            }
            if let afterMode { it.afterMode = afterMode }
            // The person's choices from a proposal's preview, on what the agent may set.
            person?(&it, index)
            if index == 0 { for a in after where !it.after.contains(a) { it.after.append(a) } }
            // Only drafts and ready come in from a file; the rest is Cortland's.
            if agent || (it.state != .draft && it.state != .ready) { it.state = .draft }
        }
        func makeReady(_ it: inout QueueItem) -> String {
            guard wantReady, it.state != .ready else { return "" }
            let can = Queue.canMarkReady(it, repoHasChecks: hasChecks)
            if !can.ok { return can.why }
            Queue.apply(&it, .markReady)
            return ""
        }
        // The lead: the file's lead (a pane id or name; "none" for no lead),
        // else the agent's pane it came from.
        func resolveLead(_ lead: inout String) -> String {
            let want = lead.trimmingCharacters(in: .whitespacesAndNewlines)
            if want.isEmpty {
                lead = adder
                return ""
            }
            if want.lowercased() == Queue.noLead {
                lead = Queue.noLead
                return ""
            }
            if leaderless {
                lead = ""
                return ""
            }
            let ownOnly = "lead: from a sandboxed pane, a stack's lead is that pane or none"
            switch PaneNames.resolve(want, in: paneDirectory()) {
            case .success(let id):
                if restricted, id != adder { return ownOnly }
                lead = id
            case .failure(let err):
                if restricted { return ownOnly }
                // A pane id stays the lead even when its pane has closed.
                guard UUID(uuidString: want) != nil else { return "lead: \(want): \(err.message)" }
                lead = want.lowercased()
            }
            return ""
        }
        let pathsGiven = req["paths"] != nil
        let stamp = Date()
        func created(_ i: Int) -> String { Queue.now(ms: true, at: stamp.addingTimeInterval(Double(i) / 1000)) }
        func notes(_ out: inout [String: JSONValue], _ draftNote: String) {
            if person != nil { return }  // the person chose those fields in the preview
            var parts: [String] = []
            if agent && req["ready"]?.boolValue == true { parts.append(draftNote) }
            if !limited.isEmpty {
                parts.append("From an agent's pane these are the person's to set, so they were left out: "
                    + limited.joined(separator: ", ") + " (it runs sandboxed, with [queue]'s worker and reviewer)")
            }
            if !parts.isEmpty { out["note"] = .string(parts.joined(separator: ". ")) }
        }

        if Queue.isStackPlan(text) {
            if req["fix_of"] != nil { return ipcFail("--fix-of adds one item, not a stack") }
            if pathsGiven {
                return ipcFail("--paths is for one item: in a stack plan, write paths: under each phase's heading")
            }
            var plan: QueueParsedStack
            switch Queue.parseStackPlan(text, taken: taken) {
            case .failure(let e): return ipcFail(e.message)
            case .success(let p): plan = p
            }
            let leadError = resolveLead(&plan.stack.lead)
            if !leadError.isEmpty { return ipcFail(leadError) }
            // Cortland's own record of the lead's conversation: a plan's is ignored.
            (plan.stack.leadConversation, plan.stack.leadWorkspace) = queueLeadConversation(plan.stack.lead)
            plan.stack.leadDiscussion = ""
            for i in plan.items.indices {
                plan.items[i].lead = plan.stack.lead
                plan.items[i].leadConversation = plan.stack.leadConversation
                plan.items[i].leadWorkspace = plan.stack.leadWorkspace
                plan.items[i].leadDiscussion = ""
                override(&plan.items[i], i)
                plan.items[i].created = created(i)
                let pathsError = Queue.plannedPathsError(plan.items[i])
                if !pathsError.isEmpty { return ipcFail("\(plan.items[i].title): \(pathsError)") }
                let readyError = makeReady(&plan.items[i])
                if !readyError.isEmpty { return ipcFail("\(plan.items[i].title): \(readyError)") }
            }
            if dryRun { return ipcOk(["title": .string(plan.stack.title), "phases": .number(Double(plan.items.count))]) }
            if case .failure(let e) = Queue.createStack(qdir, plan.stack) { return ipcFail(e.message) }
            // All or nothing: a phase that can't be saved takes back the files made here.
            var made = [Queue.stackPath(qdir, plan.stack.id)]
            for it in plan.items {
                if case .failure(let e) = Queue.createItem(qdir, it) {
                    for path in made where unlink(path) != 0 {
                        DaemonLog.write("queue: couldn't remove \(path) of a stack that wasn't added: \(String(cString: strerror(errno)))")
                    }
                    return ipcFail(e.message)
                }
                made.append(Queue.itemPath(qdir, it.id))
                let timeline = Queue.timelinePath(qdir, it.id)
                if FileManager.default.fileExists(atPath: timeline) { made.append(timeline) }
            }
            for it in plan.items where yours && it.state == .ready { queueTrust(root: root, item: it) }
            var out: [String: JSONValue] = [
                "stack": .string(plan.stack.id), "items": .array(plan.items.map { .string($0.id) }),
                "state": .string(plan.items[0].state.rawValue), "dir": .string(qdir),
            ]
            let lead = plan.stack.lead
            if !lead.isEmpty && lead != Queue.noLead { out["lead"] = .string(lead) }
            notes(&out, "Added as drafts: items from an agent's pane always are")
            return ipcOk(out)
        }

        var it: QueueItem
        if text.hasPrefix("---") {
            switch Queue.parseItem(text, id: "") {
            case .failure(let e): return ipcFail(e.message)
            case .success(let parsed): it = parsed
            }
        } else {
            it = QueueItem()
            it.body = text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        }
        it.id = Queue.newItemId(taken: taken)
        if it.id.isEmpty { return ipcFail("Couldn't choose an item id") }
        if let title = req["title"]?.stringValue { it.title = Queue.simplified(title) }
        if it.title.isEmpty { it.title = Queue.titleFromSpec(it.body) }
        if it.title.isEmpty { return ipcFail("queue add needs a spec") }
        if let doneWhen = req["done_when"]?.stringValue { it.doneWhen = doneWhen.trimmingCharacters(in: .whitespacesAndNewlines) }
        if it.doneWhen.isEmpty { it.doneWhen = "verify" }
        if pathsGiven {
            var paths: [String] = []
            for v in req["paths"]?.arrayValue ?? [] {
                let raw = v.stringValue ?? ""
                let path = Queue.plannedPath(raw).path ?? raw
                if !paths.contains(path) { paths.append(path) }
            }
            it.paths = paths
        }
        let pathsError = Queue.plannedPathsError(it)
        if !pathsError.isEmpty { return ipcFail(pathsError) }
        if let given = req["tests"]?.arrayValue {
            it.tests = []
            for v in given {
                let t = Queue.simplified(v.stringValue ?? "")
                if !t.isEmpty && !it.tests.contains(t) { it.tests.append(t) }
            }
        }
        override(&it, 0)
        it.created = created(0)

        // A fix item (docs/queue.md, "When a phase surfaces a bug"): at the end
        // of its owner's stack, or after the newest fix in a loose item's chain.
        var owner: QueueItem?
        var stack: QueueStack?
        let fixOf = (req["fix_of"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !fixOf.isEmpty {
            guard case .success(var o) = Queue.loadItem(qdir, fixOf) else {
                if case .failure(let e) = Queue.loadItem(qdir, fixOf) {
                    return ipcFail(e.message.isEmpty ? "No queue item \(fixOf)" : e.message)
                }
                return ipcFail("No queue item \(fixOf)")
            }
            if !o.stack.isEmpty {
                switch Queue.loadStack(qdir, o.stack) {
                case .failure(let e): return ipcFail(e.message)
                case .success(let st): stack = st
                }
            }
            let all = Queue.loadItems(qdir)
            Queue.addFix(&o, &it, stack: &stack, items: all)
            if wantReady { Queue.chainLooseFix(&it, items: all) }
            if req["title"] == nil { it.title = "Fix: \(o.title)" }
            owner = o
        }
        // A fix item is its owner's lead's, whoever adds it (its worker, its reviewer).
        if let owner, it.lead.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            it.lead = owner.lead
            it.leadConversation = owner.leadConversation
            it.leadWorkspace = owner.leadWorkspace
            it.leadDiscussion = owner.leadDiscussion
        } else {
            let leadError = resolveLead(&it.lead)
            if !leadError.isEmpty { return ipcFail(leadError) }
            (it.leadConversation, it.leadWorkspace) = queueLeadConversation(it.lead)
            it.leadDiscussion = ""
        }
        let readyError = makeReady(&it)
        if !readyError.isEmpty { return ipcFail(readyError) }
        if dryRun { return ipcOk(["title": .string(it.title), "phases": .number(1)]) }
        if case .failure(let e) = Queue.createItem(qdir, it) { return ipcFail(e.message) }
        if yours && it.state == .ready { queueTrust(root: root, item: it) }
        if let owner, case .failure(let e) = Queue.saveItem(qdir, owner) { return ipcFail(e.message) }
        if let stack, case .failure(let e) = Queue.saveStack(qdir, stack) { return ipcFail(e.message) }
        var out: [String: JSONValue] = ["id": .string(it.id), "state": .string(it.state.rawValue),
                                        "file": .string(Queue.itemPath(qdir, it.id))]
        if !Queue.leadOf(it).isEmpty { out["lead"] = .string(Queue.leadOf(it)) }
        if !it.stack.isEmpty { out["stack"] = .string(it.stack) }
        if !it.after.isEmpty { out["after"] = .array(it.after.map { .string($0) }) }
        notes(&out, "Added as a draft: items from an agent's pane always are")
        return ipcOk(out)
    }

    /// The run a retry leaves: its worker and reviewer stop, its task is done,
    /// its checks are cancelled, and once the pane has closed its worktree goes
    /// unless it has uncommitted changes (its branch stays). What became of the
    /// worktree is kept on the item (worktree_note).
    func queueRetryEndRun(_ root: String, _ run: QueueItem) {
        queueCancelChecks(root, run.id)
        if !run.task.isEmpty { queueEndRun(root, taskId: run.task, workerId: run.workerId, id: run.id, state: run.state.rawValue) }
        guard !run.worktree.isEmpty, !run.branch.isEmpty else { return }
        let id = run.id, branch = run.branch, path = run.worktree
        queueAfter(1500) { [weak self] in
            guard let self else { return }
            var isDir: ObjCBool = false
            let finish: (String) -> Void = { note in
                let qdir = Queue.queueDir(root)
                guard case .success(var it) = Queue.loadItem(qdir, id) else { return }
                it.worktreeNote = note
                _ = Queue.saveItem(qdir, it)
            }
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                return finish("already gone")
            }
            self.runGitAsync(arguments: ["status", "--porcelain", "--ignore-submodules=dirty"], currentDirectory: path) { [weak self] status in
                guard let self else { return }
                if !status.succeeded || !status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let filters = SandboxedGit.filterNote(status.stderr)
                    return finish(Queue.uncommittedNote + (filters.isEmpty ? "" : ". \(filters)"))
                }
                self.removeWorktreeAsync(forBranch: branch, directory: root, force: false) { result in
                    switch result {
                    case .success: finish("removed (branch \(branch) kept)")
                    case .failure(let e): finish("left in place: \(WorktreeCore.errorMessage(e))")
                    }
                }
            }
        }
    }
}
