import CortlandCore
import CortlandDaemonProtocol
import CortlandSessionLog
import Foundation

/// An agent opened to take over what a closed lead led. Its two files live as
/// long as its pane.
struct QueueNewLead {
    var root = ""
    /// The closed lead's pane.
    var old = ""
    /// Empty until the window opened it.
    var pane = ""
    var dir = ""
    var brief: String { dir + "/brief.md" }
    /// The sandbox it must have; empty when the old lead had none.
    var workspace = ""
    var since = ""
    var items = 0
    var discussion = false
    var leads = false
    /// Its hooks were seen to say it works.
    var worked = false
    /// Its first turn ended: only its files are left to look after.
    var done = false
    var openedMs: Int64 = 0

    /// lead.json, for a cortlandd that takes over.
    var json: JSONValue {
        .object(["root": .string(root), "old": .string(old), "pane": .string(pane), "workspace": .string(workspace),
                 "since": .string(since), "items": .number(Double(items)), "discussion": .bool(discussion),
                 "leads": .bool(leads), "done": .bool(done)])
    }

    init() {}

    init(dir: String) {
        self.dir = dir
        guard let data = FileManager.default.contents(atPath: dir + "/lead.json"),
              let o = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue else { return }
        root = o["root"]?.stringValue ?? ""
        old = o["old"]?.stringValue ?? ""
        pane = o["pane"]?.stringValue ?? ""
        workspace = o["workspace"]?.stringValue ?? ""
        since = o["since"]?.stringValue ?? ""
        items = o["items"]?.intValue ?? 0
        discussion = o["discussion"]?.boolValue ?? false
        leads = o["leads"]?.boolValue ?? false
        done = o["done"]?.boolValue ?? false
    }
}

// New lead (docs/queue.md in the Linux repository, "New lead";
// tools/daemon/daemonqueue_newlead.cpp there): one click opens an agent that
// first reads the original discussion and the items, then leads them.
extension DaemonServer {
    /// The most of the discussion that's kept: its start and, more of it, its end.
    private static let discussionFirst = 100_000
    private static let discussionLast = 300_000
    private static let newLeadLookMs = 250
    /// A pane the window said it opened, and nothing runs in after this long, is gone.
    private static let newLeadAppearMs: Int64 = 15_000
    /// A first turn that ended before it was seen working.
    private static let newLeadQuietMs: Int64 = 10_000

    private static func unfinished(_ it: QueueItem) -> Bool { it.state != .done && it.state != .dropped }

    /// The discussions, in order, as one text; empty when none can be read. A
    /// sandboxed lead gets only one held in its own workspace: an agent that can
    /// write the queue's files must not name another project's.
    private static func discussionText(_ conversations: [String], home: String, within workspace: String?) -> String {
        var texts: [String] = []
        for conversation in conversations {
            guard let log = ConversationLog.find(conversation, home: home) else { continue }
            if let workspace {
                guard let folder = log.folder, Sandbox.isWithin(Sandbox.realPath(folder), workspace) else { continue }
            }
            let text = log.text
            if !text.isEmpty { texts.append(text) }
        }
        return SessionTranscript.cutMiddle(texts.joined(separator: "---\n\nAnother discussion:\n\n"),
                                           first: discussionFirst, last: discussionLast)
    }

    private static func save(_ text: String, to path: String) -> Bool {
        (try? AtomicFile.replace(URL(fileURLWithPath: path), with: Data(text.utf8), permissions: 0o600)) != nil
    }

    /// The one taking over from `lead`, or that is it, until its first turn ends.
    func queueStartingLead(_ root: String, _ lead: String) -> QueueNewLead? {
        lead.isEmpty ? nil : newLeads.values.first { !$0.done && $0.root == root && ($0.old == lead || $0.pane == lead) }
    }

    func queueNewLead(_ client: ControlClient, root: String, id: String) {
        let qdir = Queue.queueDir(root)
        func fail(_ why: String) { replyControl(client, ipcFail(why)) }
        let all = Queue.loadItems(qdir)

        // Whose lead: the item's, or a stack's first unfinished item's (as its line shows).
        var of: QueueItem?
        if Queue.isStackId(id) {
            switch Queue.loadStack(qdir, id) {
            case .failure(let e): return fail(e.message.isEmpty ? "No queue stack \(id)" : e.message)
            case .success(let st): of = Queue.leadItem(of: st, items: all)
            }
        } else if Queue.isItemId(id) {
            switch Queue.loadItem(qdir, id) {
            case .failure(let e): return fail(e.message.isEmpty ? "No queue item \(id)" : e.message)
            case .success(let it): of = Self.unfinished(it) ? it : nil
            }
        } else {
            return fail("queue_new_lead needs an item id (q…) or a stack id (s…)")
        }
        guard let of else { return fail("Nothing of \(id) is left to lead") }
        let old = Queue.leadOf(of)
        if old.isEmpty { return fail("\(id) has no lead to replace") }
        if queueStartingLead(root, old) != nil { return fail("\(id)'s new lead is starting already") }
        if Queue.routeToLead(of, queueLeadPaneState(of, workerPane: queueWorkerPane(of))).toLead {
            return fail("\(id) has a lead already")
        }
        let worker = queueSettings.worker
        if Queue.newLeadArgv(worker, sessionId: "", briefPath: "").isEmpty {
            return fail("No worker command to start ([queue] worker)")
        }

        // All it leads, in the queue's order, each stack with its finished phases.
        var units: [QueueLeadUnit] = []
        var conversations: [String] = [], workspaces: [String] = []
        let led = all.filter { Self.unfinished($0) && Queue.leadOf($0) == old }
        for it in led {
            let discussion = Queue.discussionOf(it)
            if !discussion.isEmpty, !conversations.contains(discussion) { conversations.append(discussion) }
            if !it.leadWorkspace.isEmpty, !workspaces.contains(it.leadWorkspace) { workspaces.append(it.leadWorkspace) }
            if units.contains(where: { $0.stack == it.stack }) { continue }
            var unit = QueueLeadUnit()
            unit.stack = it.stack
            var order: [String] = []
            if !it.stack.isEmpty, case .success(let st) = Queue.loadStack(qdir, it.stack) {
                (unit.title, unit.intro, order) = (st.title, st.body, st.items)
            }
            let mine = all.filter { x in
                x.stack == it.stack && (led.contains { $0.id == x.id } || (!x.stack.isEmpty && x.state == .done))
            }
            unit.items = (order.compactMap { id in mine.first { $0.id == id } } + mine.filter { !order.contains($0.id) }).map {
                QueueLeadUnit.Entry(item: $0, answers: Queue.readAnswers(qdir, $0.id),
                                    report: (try? String(contentsOfFile: Queue.reportPath(qdir, $0.id), encoding: .utf8)) ?? "")
            }
            units.append(unit)
        }

        // A sandboxed lead's successor has the same sandbox, or doesn't start.
        // The item's file names the workspace, so it must be this repository's own.
        func cant(_ why: String) -> String { "Couldn't open an agent's pane: \(why)" }
        func cantSandbox(_ why: String) { fail(cant("the lead was sandboxed, and \(why)")) }
        let home = daemonHomeDirectory()
        var workspace = ""
        if workspaces.count > 1 { return cantSandbox("its items name different workspaces") }
        if let named = workspaces.first {
            workspace = Sandbox.realPath(named)
            switch Queue.sandboxedRoot(named) {
            case .failure(let why): return cantSandbox(why.message)
            case .success(let owner):
                guard owner == Sandbox.realPath(root),
                      ApprovalPolicy.projectRoot(from: workspace, home: home).map({ Sandbox.realPath($0) }) == workspace else {
                    return cantSandbox("\(workspace) isn't a workspace of this repository")
                }
            }
            if !PaneLaunch.canSandbox { return cantSandbox("this Mac has no sandbox-exec") }
        }
        // `[sandbox] enabled` sandboxes it too, in the repository.
        let within = !workspace.isEmpty ? workspace
            : sandboxConfig.enabled ? Sandbox.realPath(ApprovalPolicy.projectRoot(from: root, home: home) ?? root) : nil

        let key = UUID().uuidString.lowercased()
        var n = QueueNewLead()
        n.root = root
        n.old = old
        n.dir = Queue.newLeadsDir(home: home, controlSocket: config.controlSocketPath ?? "") + "/" + key
        n.workspace = workspace
        n.items = led.count
        n.since = Queue.now(ms: true)
        newLeads[key] = n
        queueChanged(root)

        let dir = n.dir
        let brief = n.brief
        inBackground({ () -> (ok: Bool, discussion: Bool) in
            guard (try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])) != nil else { return (false, false) }
            let text = Self.discussionText(conversations, home: home, within: within)
            let path = dir + "/discussion.md"
            let found = !text.isEmpty && Self.save(text, to: path)
            return (Self.save(Queue.newLeadBrief(units, discussionPath: found ? path : ""), to: brief), found)
        }) { [weak self] written in
            guard let self, self.newLeads[key] != nil else { return }
            func failed(_ why: String, noWindow: Bool = false) {
                self.queueNewLeadFailed(key, noWindow: noWindow)
                self.replyControl(client, ipcFail(why))
            }
            guard written.ok else { return failed("Couldn't write the new lead's brief") }
            self.newLeads[key]?.discussion = written.discussion
            let argv = Queue.newLeadArgv(worker, sessionId: UUID().uuidString.lowercased(), briefPath: brief)
            var split: [String: JSONValue] = [
                "action": .string("pane_split"), "direction": .string("right"), "new_tab_title": .string("Lead"),
                "cwd": .string(workspace.isEmpty ? root : workspace), "command": .array(argv.map { .string($0) }),
                // Its files, should its pane be sandboxed (as [sandbox] says, or below).
                "sandbox_ro": .array([.string(dir)]),
            ]
            if !workspace.isEmpty { split["sandbox"] = .bool(true) }
            self.forwardToWindow(nil, request: split, callerPane: nil) { [weak self] resp in
                guard let self, var n = self.newLeads[key] else { return }
                let pane = (resp["result"]?.objectValue?["pane"]?.objectValue?["pane_id"]?.stringValue ?? "").lowercased()
                guard resp["ok"]?.boolValue == true, !pane.isEmpty else {
                    let why = resp["error"]?.stringValue ?? ""
                    return failed(cant(why.isEmpty ? "the window didn't say which" : why),
                                  noWindow: resp["no_window"]?.boolValue == true)
                }
                n.pane = pane
                n.since = Queue.now(ms: true)
                n.openedMs = currentEpochMs()
                self.newLeads[key] = n
                self.queueSaveNewLead(n)
                self.queueLookAtNewLeads()
                self.queueChanged(root)
                self.replyControl(client, ipcOk(["id": .string(id), "pane": .string(pane), "items": .number(Double(n.items)),
                                                 "discussion": .bool(n.discussion)]))
            }
        }
    }

    private func queueSaveNewLead(_ n: QueueNewLead) {
        guard let data = try? JSONEncoder().encode(n.json),
              Self.save(String(decoding: data, as: UTF8.self), to: n.dir + "/lead.json") else {
            return DaemonLog.write("queue: couldn't save \(n.dir)/lead.json")
        }
    }

    private func queueForgetNewLead(_ key: String) {
        guard let n = newLeads.removeValue(forKey: key) else { return }
        try? FileManager.default.removeItem(atPath: n.dir)
        if !n.done { queueChanged(n.root) }
    }

    /// Its start failed: the pane that may have opened for it goes first, then its files.
    private func queueNewLeadFailed(_ key: String, noWindow: Bool = false) {
        if handedOff { return }  // the new cortlandd has its pane, and cleans up (`queueRecoverNewLeads`)
        guard let n = newLeads[key] else { return }
        queueCloseFailedNewLead(n.brief, noWindow: noWindow)
        queueForgetNewLead(key)
    }

    /// Closes what runs for this brief, now and later: its new lead's start failed.
    private func queueCloseFailedNewLead(_ brief: String, noWindow: Bool) {
        failedNewLeads.insert(brief)
        for s in Array(sessions.values) where s.exit == nil && Queue.startsNewLead(s.launchArgv, briefPath: brief) {
            queueCloseStrayLead(s, noWindow: noWindow)
        }
    }

    /// A pane opened: one for a new lead whose start had failed by then is closed.
    func queueNewLeadOpened(_ s: Session) {
        if failedNewLeads.contains(where: { Queue.startsNewLead(s.launchArgv, briefPath: $0) }) {
            queueCloseStrayLead(s, noWindow: false)
        }
    }

    /// The window there now may not be the one that opened it: what it doesn't close, ends here.
    private func queueCloseStrayLead(_ s: Session, noWindow: Bool) {
        let pane = s.paneId
        DaemonLog.write("queue: closed pane \(pane): it opened for a new lead whose start failed")
        guard !noWindow, windowClient != nil, s.client != nil else { return destroy(s) }
        forwardToWindow(nil, request: ["action": .string("pane_close"), "pane_id": .string(pane), "force": .bool(true)],
                        callerPane: nil) { [weak self] _ in
            guard let self, let s = self.findSession(paneId: pane) else { return }
            self.destroy(s)
        }
    }

    /// A pane closed, or its program ended: a new lead's files go with it.
    func queueNewLeadGone(_ pane: String) {
        if handedOff { return }  // the new cortlandd has its pane
        for (key, n) in newLeads where n.pane == pane { queueForgetNewLead(key) }
    }

    /// Makes each new lead the lead once its pane runs the agent, and sees its first turn end.
    private func queueLookAtNewLeads() {
        var waiting = false
        for (key, found) in newLeads where !found.done && !found.pane.isEmpty {
            var n = found
            guard let s = findSession(paneId: n.pane), s.exit == nil else {
                if findSession(paneId: n.pane) != nil {
                    queueForgetNewLead(key)
                } else if currentEpochMs() - n.openedMs > Self.newLeadAppearMs {
                    queueNewLeadFailed(key)
                } else {
                    waiting = true
                }
                continue
            }
            waiting = true
            if !n.leads {
                guard s.runsAgent else { continue }
                if !n.workspace.isEmpty, s.sandbox?.workspace.map({ Sandbox.realPath($0) }) != n.workspace {
                    DaemonLog.write("queue: the new lead's pane isn't in its sandbox: closed")
                    queueForgetNewLead(key)
                    queueClosePane(n.pane)
                    continue
                }
                n.leads = true
                newLeads[key] = n
                queueSaveNewLead(n)
                let qdir = Queue.queueDir(n.root)
                let items = Queue.loadItems(qdir).filter { Self.unfinished($0) && Queue.leadOf($0) == n.old }
                var stacks: [QueueStack] = []
                for id in Set(items.map(\.stack)).subtracting([""]).sorted() {
                    if case .success(let st) = Queue.loadStack(qdir, id),
                       st.lead.trimmingCharacters(in: .whitespacesAndNewlines) == n.old { stacks.append(st) }
                }
                if case .failure(let e) = queueGiveLead(n.root, stacks: stacks, items: items, to: n.pane) {
                    DaemonLog.write("queue: new lead: \(e.message)")
                }
                continue  // the rest once that's settled
            }
            // Its first turn, as its hooks tell it. Without them, nothing says when it ends.
            if s.agentState == .working || s.agentState == .ready {
                n.worked = true
                newLeads[key] = n
            }
            let ended = s.agentState == .done || s.agentState == .idle
            if s.hookAuthoritative,
               !(ended && (n.worked || currentEpochMs() - s.agentStateChangedAtMs >= Self.newLeadQuietMs)) { continue }
            n.done = true
            newLeads[key] = n
            queueSaveNewLead(n)
            queueChanged(n.root)
        }
        guard waiting, !newLeadsWatched else { return }
        newLeadsWatched = true
        queueAfter(Self.newLeadLookMs) { [weak self] in
            self?.newLeadsWatched = false
            self?.queueLookAtNewLeads()
        }
    }

    /// At the start: an open pane's new lead goes on (`--takeover`), and what
    /// others left goes. Only where this cortlandd has the control socket the
    /// folder is named for.
    func queueRecoverNewLeads() {
        guard ownsControlSocket else { return }
        let base = Queue.newLeadsDir(home: daemonHomeDirectory(), controlSocket: config.controlSocketPath ?? "")
        for key in (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] {
            var n = QueueNewLead(dir: base + "/" + key)
            guard !n.pane.isEmpty, let s = findSession(paneId: n.pane), s.exit == nil else {
                // None on record: it was still opening, and whoever asked was told it failed.
                if n.pane.isEmpty { queueCloseFailedNewLead(n.brief, noWindow: true) }
                try? FileManager.default.removeItem(atPath: n.dir)
                continue
            }
            n.openedMs = currentEpochMs()
            newLeads[key] = n
        }
        queueLookAtNewLeads()
    }
}
