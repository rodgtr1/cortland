import Cocoa
import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore

extension Notification.Name {
    /// cortlandd's `{kind: "queue", root}` state event: a queue changed
    /// (an item saved, a file dropped in, the runner started or stopped, a
    /// proposal came). `object` is the root, "" for every repository.
    /// `userInfo["needs"]` is the event's `needs`, when an item needs you.
    static let queueChanged = Notification.Name("CortlandQueueChanged")
}

/// What Ask an agent came to for the question an item waits on: queue_show's
/// `draft` object, as its card shows it.
struct QueueDraft {
    typealias Object = [String: JSONValue]

    private let object: Object
    init(_ object: Object?) { self.object = object ?? [:] }

    private var state: String { object["state"]?.stringValue ?? "" }
    var isAsking: Bool { state == "asking" }
    /// The pane asked closed with no draft.
    var isGone: Bool { state == "gone" }
    /// Who was asked last.
    var asked: String { Self.name(object["by"]?.stringValue) }

    /// Every reply in, oldest first.
    var replies: [JSONValue] {
        var out = object["earlier"]?.arrayValue ?? []
        if state == "in" { out.append(.object(object.filter { ["by", "text", "why", "yours", "at"].contains($0.key) })) }
        return out
    }
    /// One agent's reply: a draft (`text`, `why`), or why it's yours to decide (`yours`).
    /// Or what the lead's advice gives the box: the reply it proposes, or the advice itself.
    struct Reply {
        enum Kind: String { case draft, reply, advice }
        let kind: Kind
        let by, text, why, yours: String
        /// Which reply it is, among its question's.
        let key: String
        var author: String { QueueDraft.name(by) }

        init(_ o: Object) {
            func get(_ k: String) -> String { o[k]?.stringValue ?? "" }
            kind = .draft
            (by, text, why, yours) = (get("by"), get("text"), get("why"), get("yours"))
            key = [get("at"), by, text].joined(separator: "\n")
        }

        init(fromLead kind: Kind, text: String, at: String) {
            self.kind = kind
            (by, self.text, why, yours) = ("lead", text, "", "")
            key = [kind.rawValue, at, text].joined(separator: "\n")
        }
    }
    /// The replies that draft an answer, and those that say it's yours, oldest first.
    var offers: [Reply] { replies.compactMap(\.objectValue).map(Reply.init).filter { !$0.text.isEmpty } }
    var yoursNotes: [Reply] { replies.compactMap(\.objectValue).map(Reply.init).filter { $0.text.isEmpty && !$0.yours.isEmpty } }
    /// The reply the card shows as a draft, if it is one.
    var shown: Reply? { text.isEmpty ? nil : Reply(newest) }
    private var newest: Object { replies.last?.objectValue ?? [:] }
    var hasReply: Bool { !replies.isEmpty }
    /// Whose the newest reply is: `by` as cortlandd has it, `author` as the card says it.
    var by: String { newest["by"]?.stringValue ?? "" }
    var author: String { Self.name(by) }
    /// The newest reply's answer and why, or why it's the person's to decide.
    var text: String { newest["text"]?.stringValue ?? "" }
    var why: String { newest["why"]?.stringValue ?? "" }
    var yours: String { newest["yours"]?.stringValue ?? "" }

    static func name(_ by: String?) -> String {
        guard let by, !by.isEmpty else { return "an agent" }
        return by == "lead" ? "the lead" : by
    }
}

/// The lead's escalation of the question an item waits on: queue_show's
/// `lead_advice` object.
struct QueueLeadAdvice {
    /// The advice, whole, and what it's based on, if it says.
    let text, background: String
    /// When it came: the same as its entry in the item's answers.
    let at: String
    /// The answer it proposes you send, if it does.
    let reply: QueueDraft.Reply?

    /// nil with no advice.
    init?(_ object: [String: JSONValue]?) {
        func get(_ k: String) -> String { object?[k]?.stringValue ?? "" }
        guard !get("text").isEmpty else { return nil }
        (text, background, at) = (get("text"), get("background"), get("at"))
        reply = get("reply").isEmpty ? nil : QueueDraft.Reply(fromLead: .reply, text: get("reply"), at: at)
    }

    /// The advice as a start for your answer.
    var asAnswer: QueueDraft.Reply { QueueDraft.Reply(fromLead: .advice, text: text, at: at) }
}

/// The queue panel's data (docs/queue.md in the Linux repository, "Queue
/// panel"; src/queuemodel.{h,cpp} there): one repository's items, shaped for
/// the tracks view by QueuePanel.view, its runner's status and the plans
/// agents proposed. It talks to cortlandd over the control socket as the
/// person (the window is no pane, so Ready, Accept and Add are allowed).
///
/// Live updates: cortlandd pushes `{kind: "queue", root}` to the window on
/// every queue change; AutomationCoordinator posts `.queueChanged` and the
/// model refreshes. Nothing polls. Not shown (`active` false) but `counting`,
/// it keeps `attention` (the rail's badge) live.
@MainActor
final class QueuePanelModel {
    typealias Object = [String: JSONValue]
    /// One control-socket request; the reply (nil for none) on the main actor.
    typealias Send = ([String: Any], @escaping @MainActor ([String: Any]?) -> Void) -> Void

    static let liveSend: Send = { request, reply in
        let data = try? JSONSerialization.data(withJSONObject: request)
        DispatchQueue.global(qos: .userInitiated).async {
            var answer: Data?
            if let data, let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let a = CortlandIPCClient().send(r) {
                answer = try? JSONSerialization.data(withJSONObject: a)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    reply(answer.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
                }
            }
        }
    }

    var send: Send
    var now: () -> Date = Date.init
    /// The view changed (a refresh landed, or an error).
    var onChange: (() -> Void)?
    /// A refresh landed: the queue may have changed.
    var onRefreshed: (() -> Void)?
    /// `attention` changed.
    var onAttention: ((Int) -> Void)?
    /// How long a burst of events is gathered into one refresh.
    var debounce: TimeInterval = 0.15

    /// Any directory in the repository (a worktree's is its main checkout's queue).
    private(set) var directory = ""
    /// The focused pane: a queue worker's shows its queue.
    private(set) var paneId = ""
    /// Shown: refreshes only while true (or `counting`).
    var active = false {
        didSet {
            if active && !oldValue && dirty { refresh() }
            syncClock()
        }
    }
    /// Keeps `attention` live while not shown.
    var counting = false {
        didSet {
            if counting && !oldValue && dirty { refresh() }
            if !counting && !active { setAttention(0) }
        }
    }
    private(set) var attention = 0
    private(set) var root = ""
    private(set) var defaultBranch = ""
    /// QueuePanel.view's result: needs, tracks, loose, units, past, counts.
    private(set) var view: Object = [:]
    /// queue_status: running, busy, max_running, has_checks, default_worker, retain_days, sandboxed, gh, why, paused_why.
    private(set) var status: Object = [:]
    /// Plans agents proposed, each with its phases, suggestions, defaults, modes and choices.
    private(set) var proposals: [Object] = []
    /// The items as queue_list gave them, by id (the drawer's starting point).
    private(set) var itemsById: [String: Object] = [:]
    private(set) var errors: [String] = []
    /// Why there's nothing to show (the queue is off, not a repository, …).
    private(set) var error = ""
    private(set) var loaded = false
    private var dirty = true
    private var generation = 0
    private var pendingRefresh = false
    private var lastItems: [JSONValue] = []
    private var lastStacks: [JSONValue] = []
    /// 30-second in-memory timer that updates elapsed minutes on running items
    /// (matching Linux's QueueModel::m_clock) — zero daemon polling, and runs
    /// only while `active` and at least one item is running/checking/reviewing.
    nonisolated(unsafe) private var clockTimer: Timer?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    /// Items whose Ask an agent cortlandd hasn't answered yet.
    private var askingAgent: Set<String> = []

    init(send: @escaping Send = QueuePanelModel.liveSend, observeEvents: Bool = true) {
        self.send = send
        guard observeEvents else { return }
        observers.append(NotificationCenter.default.addObserver(forName: .queueChanged, object: nil, queue: .main) { [weak self] n in
            let changed = n.object as? String ?? ""
            MainActor.assumeIsolated { self?.queueEvent(root: changed) }
        })
        // No queue event says that the pane asked for a draft closed without one.
        for name in [Notification.Name.workerDeskChanged, .paneDidClose, .terminalProcessDidExit] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.paneEvent() }
            })
        }
    }

    deinit {
        clockTimer?.invalidate()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    var repoName: String { (root as NSString).lastPathComponent }
    var runnerOn: Bool { status["running"]?.boolValue == true }
    var defaultWorker: String { status["default_worker"]?.stringValue ?? "" }
    /// cortlandd can't sandbox, so an item can't start unless it says `sandbox: false`.
    var unsandboxed: Bool { status["sandboxed"]?.boolValue == false }
    var counts: Object { view["counts"]?.objectValue ?? [:] }
    /// Nothing at all in the queue: the empty state.
    var isEmpty: Bool { itemsById.isEmpty && proposals.isEmpty }

    /// The focused pane's folder and id; a change refreshes.
    func follow(directory: String, paneId: String) {
        guard directory != self.directory || paneId != self.paneId else { return }
        self.directory = directory
        self.paneId = paneId
        scheduleRefresh()
    }

    /// cortlandd said a queue changed: this one ("" for every one, or a root
    /// we don't know yet) refreshes.
    func queueEvent(root changed: String) {
        if changed.isEmpty || root.isEmpty || changed == root { scheduleRefresh() }
    }

    /// A pane or a task changed: a draft being waited for may never come.
    private func paneEvent() {
        if itemsById.keys.contains(where: { draft($0).isAsking }) { scheduleRefresh() }
    }

    func scheduleRefresh() {
        dirty = true
        guard active || counting, !pendingRefresh else { return }
        pendingRefresh = true
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingRefresh = false
                if self.active || self.counting { self.refresh() }
            }
        }
    }

    /// The folder requests are asked about.
    private var askDirectory: String { directory.hasPrefix("/") ? directory : root }

    private func base(_ action: String) -> [String: Any] {
        var r: [String: Any] = ["action": action, "cwd": askDirectory]
        if !paneId.isEmpty && action == "queue_list" { r["pane_id"] = paneId }
        return r
    }

    /// queue_list and queue_status together, then the drafts and advice of the questions
    /// listed; the view is reshaped once all are back.
    func refresh() {
        dirty = false
        guard askDirectory.hasPrefix("/") else {
            apply(list: ["ok": false, "error": "Focus a pane in a git repository to see its queue."], status: nil)
            return
        }
        generation += 1
        let mine = generation
        var list: [String: Any]?
        var stat: [String: Any]?
        var waiting = 2
        func landed() {
            waiting -= 1
            guard waiting == 0, mine == generation else { return }
            loadDrafts(list) { [weak self] drafts in
                guard let self, mine == self.generation else { return }
                self.apply(list: list, status: stat, drafts: drafts)
            }
        }
        send(base("queue_list")) { list = $0; landed() }
        send(base("queue_status")) { stat = $0; landed() }
    }

    /// The `draft`, `lead_advice` and `question_at` of each question that's the
    /// person's, by item id: only queue_show has them. One read for another
    /// question than the list's is left out.
    private func loadDrafts(_ list: [String: Any]?, done: @escaping @MainActor ([String: Object]) -> Void) {
        let items = (Self.json(list ?? [:])["result"]?.objectValue?["items"]?.arrayValue ?? []).compactMap(\.objectValue)
        let questions = items.filter {
            $0["blocked_kind"]?.stringValue == "question" && ($0["lead_asked"]?.stringValue ?? "").isEmpty
        }
        guard !questions.isEmpty else { return done([:]) }
        var drafts: [String: Object] = [:]
        var waiting = questions.count
        for q in questions {
            let id = q["id"]?.stringValue ?? ""
            var r = base("queue_show")
            r["id"] = id
            send(r) { answer in
                let item = Self.json(answer ?? [:])["result"]?.objectValue?["item"]?.objectValue ?? [:]
                if item["reason"] == q["reason"] {
                    drafts[id] = item.filter { ["draft", "lead_advice", "question_at"].contains($0.key) }
                }
                waiting -= 1
                if waiting == 0 { done(drafts) }
            }
        }
    }

    /// What a refresh brought: Internal for tests.
    func apply(list: [String: Any]?, status stat: [String: Any]?, drafts: [String: Object] = [:]) {
        loaded = true
        let reply = Self.json(list ?? [:])
        guard reply["ok"]?.boolValue == true else {
            var e = reply["error"]?.stringValue ?? ""
            if e.isEmpty { e = "Cortland's daemon didn't answer." }
            if e.hasPrefix("Invalid arguments") {
                e = "This pane's folder is gone. Focus a pane in a git repository to see its queue."
            }
            error = e
            root = ""
            view = [:]
            status = [:]
            proposals = []
            itemsById = [:]
            lastItems = []
            lastStacks = []
            errors = []
            syncClock()
            setAttention(0)
            onChange?()
            return
        }
        error = ""
        let res = reply["result"]?.objectValue ?? [:]
        root = res["root"]?.stringValue ?? root
        defaultBranch = res["default_branch"]?.stringValue ?? ""
        errors = (res["errors"]?.arrayValue ?? []).compactMap(\.stringValue)
        proposals = (res["proposals"]?.arrayValue ?? []).compactMap(\.objectValue)
        let statusReply = Self.json(stat ?? [:])
        status = statusReply["ok"]?.boolValue == true ? statusReply["result"]?.objectValue ?? [:] : [:]
        lastItems = (res["items"]?.arrayValue ?? []).map { v in
            guard var o = v.objectValue, let id = o["id"]?.stringValue else { return v }
            o.merge(drafts[id] ?? [:]) { $1 }
            // While cortlandd hasn't answered the ask, what it said before doesn't count.
            let was = askingAgent.contains(id) && itemsById[id]?["reason"] == o["reason"] ? itemsById[id]?["draft"] : nil
            if let was { o["draft"] = was }
            return .object(o)
        }
        lastStacks = res["stacks"]?.arrayValue ?? []
        itemsById = [:]
        for v in lastItems {
            if let o = v.objectValue, let id = o["id"]?.stringValue { itemsById[id] = o }
        }
        reshape()
        syncClock()
        setAttention(QueuePanel.attention(counts: counts, proposals: proposals.count))
        onChange?()
        onRefreshed?()
    }

    private func reshape() {
        view = QueuePanel.view(items: lastItems, stacks: lastStacks,
                               nowMs: Int64(now().timeIntervalSince1970 * 1000), defaultWorker: defaultWorker,
                               runnerOn: status.isEmpty || runnerOn, gh: status["gh"]?.boolValue ?? true)
    }

    private var hasTickingItems: Bool {
        lastItems.contains { v in
            guard let o = v.objectValue else { return false }
            let st = o["state"]?.stringValue ?? ""
            if st == "running" || st == "checking" { return true }
            return st == "review" && o["agent_review"]?.stringValue == "reviewing"
        }
    }

    private func syncClock() {
        let need = active && hasTickingItems
        if need && clockTimer == nil {
            clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickClock() }
            }
        } else if !need, let t = clockTimer {
            t.invalidate()
            clockTimer = nil
        }
    }

    /// Recomputes elapsed times in memory without hitting cortlandd.
    func tickClock() {
        guard loaded, error.isEmpty, hasTickingItems else { syncClock(); return }
        reshape()
        onChange?()
    }

    private func setAttention(_ n: Int) {
        guard n != attention else { return }
        attention = n
        onAttention?(n)
    }

    /// A queue action for this repository (`cwd` added); `done(ok, result
    /// or error text)`. A success refreshes (cortlandd's event does too).
    func request(_ r: [String: Any], done: (@MainActor (Bool, Object, String) -> Void)? = nil) {
        var r = r
        if r["cwd"] == nil { r["cwd"] = askDirectory }
        send(r) { [weak self] answer in
            let o = Self.json(answer ?? [:])
            let ok = o["ok"]?.boolValue == true
            let error = ok ? "" : (o["error"]?.stringValue ?? "Cortland's daemon didn't answer.")
            done?(ok, o["result"]?.objectValue ?? [:], error)
            if ok { self?.scheduleRefresh() }
        }
    }

    /// One item as queue_show has it (spec, report, checks, reviews, answers).
    /// It changes nothing, so unlike `request` it doesn't refresh.
    func show(_ id: String, done: @escaping @MainActor (Object?, String) -> Void) {
        var r = base("queue_show")
        r["id"] = id
        send(r) { answer in
            let o = Self.json(answer ?? [:])
            done(o["result"]?.objectValue?["item"]?.objectValue, o["error"]?.stringValue ?? "")
        }
    }

    /// What Ask an agent came to for the item's question.
    func draft(_ id: String) -> QueueDraft { QueueDraft(itemsById[id]?["draft"]?.objectValue) }

    /// cortlandd hasn't answered the item's Ask an agent yet.
    func isAskingAgent(_ id: String) -> Bool { askingAgent.contains(id) }

    /// Ask an agent, or (`another`) Get a second opinion: the card says it's
    /// asked from the click on. `done` gets the error, "" for none.
    func askAgent(_ id: String, another: Bool, done: @escaping @MainActor (String) -> Void) {
        guard askingAgent.insert(id).inserted else { return }
        setAsking(id, by: "")
        var r: [String: Any] = ["action": "queue_ask_agent", "id": id]
        if another { r["another"] = true }
        request(r) { [weak self] ok, res, error in
            guard let self else { return }
            self.askingAgent.remove(id)
            // A refresh under way may have been read before the ask: a new one replaces it.
            self.generation += 1
            if ok { self.setAsking(id, by: res["asked"]?.stringValue ?? "") }
            self.scheduleRefresh()
            done(error)
        }
    }

    private func setAsking(_ id: String, by: String) {
        guard var item = itemsById[id] else { return }
        var d: Object = ["state": .string("asking"), "by": .string(by)]
        let replies = draft(id).replies
        if !replies.isEmpty { d["earlier"] = .array(replies) }
        item["draft"] = .object(d)
        itemsById[id] = item
        lastItems = lastItems.map { $0.objectValue?["id"]?.stringValue == id ? .object(item) : $0 }
        reshape()
        onChange?()
    }

    /// A message to a worker's pane: a blocked item's answer. `draftOf` and
    /// `draftBy`: the item whose draft was in the box, and whose draft it was.
    func message(paneId: String, text: String, draftOf: String = "", draftBy: String = "",
                 done: (@MainActor (Bool, String) -> Void)? = nil) {
        var r: [String: Any] = ["action": "pane_message", "pane_id": paneId, "text": text]
        if !draftOf.isEmpty {
            r["queue_draft"] = draftOf
            r["queue_draft_by"] = draftBy
        }
        send(r) { answer in
            let o = Self.json(answer ?? [:])
            let ok = o["ok"]?.boolValue == true
            done?(ok, ok ? "" : o["error"]?.stringValue ?? "Cortland's daemon didn't answer.")
        }
    }

    /// "Plan work with an agent": [queue] worker's command with the planning brief.
    func planAgentArgv() -> [String] { Queue.planAgentArgv(defaultWorker) }

    /// The stations of a stack's track, a phase's fixes included, flattened.
    func stackItemIds(_ stack: String) -> [String] {
        for u in view["units"]?.arrayValue ?? [] {
            let o = u.objectValue ?? [:]
            if o["stack"]?.stringValue == stack { return (o["items"]?.arrayValue ?? []).compactMap(\.stringValue) }
        }
        return itemsById.values.filter { $0["stack"]?.stringValue == stack }.compactMap { $0["id"]?.stringValue }
    }

    /// The worker and reviewer panes open for a stack's items, in its order.
    func stackWorkerPanes(_ stack: String) -> [UUID] {
        var seen: Set<UUID> = []
        var out: [UUID] = []
        for id in stackItemIds(stack) {
            for key in ["pane", "reviewer_pane"] {
                if let u = itemsById[id]?[key]?.stringValue.flatMap(UUID.init(uuidString:)), seen.insert(u).inserted {
                    out.append(u)
                }
            }
        }
        return out
    }

    static func json(_ any: [String: Any]) -> Object {
        guard let data = try? JSONSerialization.data(withJSONObject: any),
              let o = try? JSONDecoder().decode(Object.self, from: data) else { return [:] }
        return o
    }
}
