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
    /// cortlandd's `{kind: "queue_activity", root, id, doing}` state event: what
    /// an item's worker is doing changed. `object` is the root, `userInfo` its
    /// `id` and `doing`; none of them once cortlandd went. Or, with `unit` and
    /// `agent` in place of those two, what the agent of a unit's fix is doing.
    static let queueDoingChanged = Notification.Name("CortlandQueueDoingChanged")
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
    /// What an item's worker is doing changed, or nobody knows any more (nil).
    var onDoing: ((String?) -> Void)?
    /// The same for the agent of a unit's fix.
    var onFix: ((String?) -> Void)?
    /// `attention` changed.
    var onAttention: ((Int) -> Void)?
    /// How long a burst of events is gathered into one refresh.
    var debounce: TimeInterval = 0.15
    /// The longest a press holds back what a refresh brought: a release that never comes must not stop the panel.
    var holdLimit: TimeInterval = 5
    /// How long a refresh may be at work before another starts beside it.
    var slowRefresh: TimeInterval = 3

    /// Any directory in the repository (a worktree's is its main checkout's queue).
    private(set) var directory = ""
    /// One repository's for good, on the full-width page: it follows no pane.
    let isFixed: Bool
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
    /// The folder `root` was answered for: another one than requests are asked
    /// about while the panel switches.
    private var rootDirectory = ""
    private(set) var defaultBranch = ""
    /// QueuePanel.view's result: needs, tracks, loose, units, past, counts.
    private(set) var view: Object = [:]
    /// queue_status: running, busy, max_running, has_checks, default_worker, retain_days, sandboxed, gh, why, paused_why.
    private(set) var status: Object = [:]
    /// Plans agents proposed, each with its phases, suggestions, defaults, modes and choices.
    private(set) var proposals: [Object] = []
    /// What workers are doing, by repository and item, as cortlandd says it live.
    private var doing: [String: [String: Object]] = [:]
    /// The same for the agents of its fixes, by root, then unit.
    private var fixes: [String: [String: Object]] = [:]
    /// The items as queue_list gave them, by id (the drawer's starting point).
    private(set) var itemsById: [String: Object] = [:]
    private(set) var errors: [String] = []
    /// Why there's nothing to show (the queue is off, not a repository, …).
    private(set) var error = ""
    /// `error` says there's no repository there to have a queue.
    private(set) var noRepository = false
    private(set) var loaded = false
    private var dirty = true
    /// One refresh's answers. `about`: the folder and pane it was asked for.
    private struct Landed {
        let generation: Int
        let about: [String]
        let list, status: [String: Any]?
        let drafts: [String: Object]
    }
    /// Refreshes run one at a time, with another right after when the queue
    /// changed meanwhile, and are shown in the order they were asked for:
    /// `generation` is the newest asked for, `shownGeneration` the newest shown.
    private var generation = 0
    private var shownGeneration = 0
    /// The refresh others wait for, and what it's about; nil for none, or once it's slow.
    private var atWork: (generation: Int, about: [String])?
    private var again = false
    private var pendingRefresh = false
    /// A button in the panel is held down: a refresh rebuilds the panel, and
    /// the press (so the click) would go with the old button.
    private(set) var held = false
    private var holds = 0
    /// The newest refresh that landed while held.
    private var kept: Landed?
    private var afterPress: [@MainActor () -> Void] = []
    /// What waits for a refresh asked for as `generation` or later to be shown.
    private var waiters: [(generation: Int, done: @MainActor () -> Void)] = []
    private var lastItems: [JSONValue] = []
    private var lastStacks: [JSONValue] = []
    /// 30-second in-memory timer that updates how long each item's step has gone
    /// on (matching Linux's QueueModel::m_clock): zero daemon polling, and it runs
    /// only while `active` and at least one item has a step, or is running/checking/reviewing.
    nonisolated(unsafe) private var clockTimer: Timer?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    /// Items whose Ask an agent cortlandd hasn't answered yet.
    private var askingAgent: Set<String> = []
    /// Mark ready and Move to draft at work, by item or stack: `queue_ready` or `queue_unready`.
    private var changingReady: [String: (action: String, number: Int)] = [:]
    private var readyChanges = 0
    /// The order a drag gave the items, until the list read after cortlandd took it is here.
    private var newOrder: (ids: [String], number: Int)?
    private var orders = 0

    /// `repository`: its root, for one that stays on it.
    init(repository: String = "", send: @escaping Send = QueuePanelModel.liveSend, observeEvents: Bool = true) {
        self.send = send
        directory = repository
        isFixed = !repository.isEmpty
        guard observeEvents else { return }
        observers.append(NotificationCenter.default.addObserver(forName: .queueChanged, object: nil, queue: .main) { [weak self] n in
            let changed = n.object as? String ?? ""
            MainActor.assumeIsolated { self?.queueEvent(root: changed) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .queueDoingChanged, object: nil, queue: .main) { [weak self] n in
            let root = n.object as? String, id = n.userInfo?["id"] as? String ?? ""
            let doing = n.userInfo?["doing"] as? Object ?? [:]
            let unit = n.userInfo?["unit"] as? String, agent = n.userInfo?["agent"] as? Object ?? [:]
            MainActor.assumeIsolated {
                if let root, let unit { self?.fixEvent(root: root, unit: unit, agent: agent) } else if let root { self?.doingEvent(root: root, id: id, doing: doing) } else { self?.doingLost() }
            }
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
    /// Something other than past runs.
    var hasOpenWork: Bool {
        !proposals.isEmpty || ["needs", "tracks", "loose"].contains { !(view[$0]?.arrayValue ?? []).isEmpty }
    }

    /// Starts with what `other` shows of the same repository, so there's
    /// something to show until this one's own first refresh, which still comes.
    func start(from other: QueuePanelModel) {
        guard !loaded, other.loaded, other.error.isEmpty, other.shows(askDirectory) else { return }
        loaded = true
        root = other.root
        rootDirectory = askDirectory
        defaultBranch = other.defaultBranch
        errors = other.errors
        proposals = other.proposals
        status = other.status
        doing = other.doing
        fixes = other.fixes
        lastItems = other.lastItems
        lastStacks = other.lastStacks
        itemsById = other.itemsById
        reshape()
        syncClock()
        setAttention(QueuePanel.attention(counts: counts, proposals: proposals.count))
    }

    /// The focused pane's folder and id; a change refreshes.
    func follow(directory: String, paneId: String) {
        guard !isFixed, directory != self.directory || paneId != self.paneId else { return }
        self.directory = directory
        self.paneId = paneId
        scheduleRefresh()
    }

    /// cortlandd said a queue changed: this one ("" for every one, or a root
    /// we don't know yet) refreshes.
    func queueEvent(root changed: String) {
        if changed.isEmpty || root.isEmpty || changed == root { scheduleRefresh() }
    }

    /// An item's worker does something else now ({text, since}), or no longer
    /// says (empty). Nothing is asked of cortlandd for it.
    func doingEvent(root changed: String, id: String, doing now: Object) {
        doing[changed, default: [:]][id] = now
        if changed == root { onDoing?(id) }
    }

    /// cortlandd went, and what it last said with it.
    func doingLost() {
        doing = [:]
        fixes = [:]
        onDoing?(nil)
        onFix?(nil)
    }

    /// The agent of a unit's fix does something else now, or its pane closed
    /// (empty). Nothing is asked of cortlandd for it.
    func fixEvent(root changed: String, unit: String, agent: Object) {
        fixes[changed, default: [:]][unit] = agent
        if changed == root { onFix?(unit) }
    }

    /// What the agent of `unit`'s fix is at, newer than any answer; nil when
    /// cortlandd hasn't said since this panel opened.
    func fixAgent(_ unit: String) -> Object? { fixes[root]?[unit] }

    /// What `item`'s worker is doing, newer than any queue_show: empty when it
    /// doesn't say, nil when cortlandd hasn't said since this panel opened.
    func doing(_ item: String) -> Object? { doing[root]?[item] }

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

    /// The panel shows `repository`'s queue, and asks about it: not while it
    /// switches to another folder, when `root` is still the last one's.
    func shows(_ repository: String) -> Bool {
        !isSwitching && !root.isEmpty && Verify.cleanPath(root) == Verify.cleanPath(repository)
    }

    /// No answer yet for the folder followed now.
    var isSwitching: Bool { rootDirectory != askDirectory }

    private func base(_ action: String) -> [String: Any] {
        var r: [String: Any] = ["action": action, "cwd": askDirectory]
        if !paneId.isEmpty && action == "queue_list" { r["pane_id"] = paneId }
        return r
    }

    /// What a refresh is about: an answer for another folder or pane isn't shown.
    private var about: [String] { [askDirectory, paneId] }

    /// Asks for the queue again, or right after the refresh at work.
    func refresh() {
        dirty = false
        guard askDirectory.hasPrefix("/") else {
            passOverRefreshes()
            apply(list: ["ok": false, "error": "Focus a pane in a git repository to see its queue."], status: nil)
            return
        }
        if let atWork, atWork.about == about {
            again = true
            return
        }
        startRefresh()
    }

    /// Nothing asked for so far is shown any more.
    private func passOverRefreshes() {
        shownGeneration = generation
        atWork = nil
        again = false
    }

    /// queue_list and queue_status together, then the drafts and advice of the questions
    /// listed; the view is reshaped once all are back.
    private func startRefresh() {
        dirty = false
        again = false
        generation += 1
        let mine = generation, asked = about
        atWork = (mine, asked)
        DispatchQueue.main.asyncAfter(deadline: .now() + slowRefresh) { [weak self] in
            MainActor.assumeIsolated { self?.stopWaiting(for: mine) }
        }
        var list: [String: Any]?
        var stat: [String: Any]?
        var waiting = 2
        func landed() {
            waiting -= 1
            guard waiting == 0 else { return }
            loadDrafts(list) { [weak self] drafts in
                self?.land(Landed(generation: mine, about: asked, list: list, status: stat, drafts: drafts))
            }
        }
        send(base("queue_list")) { list = $0; landed() }
        send(base("queue_status")) { stat = $0; landed() }
    }

    private func land(_ r: Landed) {
        if !held {
            show(r)
        } else if r.generation > kept?.generation ?? 0 {
            kept = r
        }
        stopWaiting(for: r.generation)
    }

    /// Dropped only when a newer one is shown already, or it's about another folder or pane.
    private func show(_ r: Landed) {
        guard r.about == about, r.generation > shownGeneration else { return }
        shownGeneration = r.generation
        apply(list: r.list, status: r.status, drafts: r.drafts)
    }

    /// The refresh is back, or slow: the one that waited for it starts.
    private func stopWaiting(for refresh: Int) {
        guard atWork?.generation == refresh else { return }
        atWork = nil
        guard again else { return }
        again = false
        if active || counting { startRefresh() } else { dirty = true }
    }

    /// A button is pressed, or let go. What landed meanwhile is shown on the
    /// next turn of the run loop, once the click has been delivered.
    func setHeld(_ on: Bool) {
        guard on != held else { return }
        held = on
        if on {
            holds += 1
            let mine = holds
            DispatchQueue.main.asyncAfter(deadline: .now() + holdLimit) { [weak self] in
                MainActor.assumeIsolated {
                    if let self, self.holds == mine { self.setHeld(false) }
                }
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.held else { return }
                if let r = self.kept {
                    self.kept = nil
                    self.show(r)
                }
                let work = self.afterPress
                self.afterPress = []
                work.forEach { $0() }
            }
        }
    }

    /// The press became a drag: it holds until it's let go, however long that takes.
    func holdOn() {
        setHeld(true)
        holds += 1
    }

    /// Runs `work` now, or after the press that's on.
    func whenLetGo(_ work: @escaping @MainActor () -> Void) {
        if held { afterPress.append(work) } else { work() }
    }

    /// Refreshes, not waiting for one at work (it may have been read too
    /// early), and runs `done` as the panel gets what that brought.
    private func whenCurrent(_ done: @escaping @MainActor () -> Void) {
        waiters.append((generation + 1, done))
        if active || counting { startRefresh() } else { dirty = true }
    }

    /// Reads the queue anew, shown or not, then runs `done` (`error` says why it failed).
    func readAnew(_ done: @escaping @MainActor () -> Void) {
        waiters.append((generation + 1, done))
        startRefresh()
    }

    /// Runs `done` with the queue read: at once when it is, and has no change to
    /// catch up with, else after a refresh (`error` says why one failed).
    func whenRead(_ done: @escaping @MainActor () -> Void) {
        if loaded, error.isEmpty, !dirty, atWork == nil || shownGeneration == generation { return done() }
        if dirty || atWork == nil { startRefresh() }
        waiters.append((generation, done))
    }

    /// The view has new data: what waited for it, then the panel.
    private func changed() {
        let ready = waiters.filter { $0.generation <= shownGeneration }
        waiters.removeAll { $0.generation <= shownGeneration }
        ready.forEach { $0.done() }
        onChange?()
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
            let gone = e.hasPrefix("Invalid arguments")
            if gone { e = "This pane's folder is gone. Focus a pane in a git repository to see its queue." }
            noRepository = gone || e.hasPrefix("Not in a git repository") || !askDirectory.hasPrefix("/")
            error = e
            root = ""
            rootDirectory = askDirectory
            view = [:]
            status = [:]
            proposals = []
            itemsById = [:]
            lastItems = []
            lastStacks = []
            errors = []
            syncClock()
            setAttention(0)
            changed()
            return
        }
        error = ""
        noRepository = false
        let res = reply["result"]?.objectValue ?? [:]
        root = res["root"]?.stringValue ?? root
        rootDirectory = askDirectory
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
        changed()
        onRefreshed?()
    }

    private func reshape() {
        view = QueuePanel.view(items: newOrder.map { QueuePanel.inOrder(lastItems, ids: $0.ids) } ?? lastItems, stacks: lastStacks,
                               nowMs: Int64(now().timeIntervalSince1970 * 1000), defaultWorker: defaultWorker,
                               runnerOn: status.isEmpty || runnerOn, gh: status["gh"]?.boolValue ?? true)
    }

    private var hasTickingItems: Bool {
        lastItems.contains { v in
            guard let o = v.objectValue else { return false }
            if !(o["step"]?.objectValue ?? [:]).isEmpty { return true }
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

    /// A queue action; `done(ok, result or error text)`. A success refreshes
    /// (cortlandd's event does too). One on an item names the item's
    /// repository as `cwd`; without one it's for the folder followed now.
    func request(_ r: [String: Any], done: (@MainActor (Bool, Object, String) -> Void)? = nil) {
        var r = r
        if (r["cwd"] as? String ?? "").isEmpty { r["cwd"] = askDirectory }
        send(r) { [weak self] answer in
            let o = Self.json(answer ?? [:])
            let ok = o["ok"]?.boolValue == true
            let error = ok ? "" : (o["error"]?.stringValue ?? "Cortland's daemon didn't answer.")
            let before = self?.generation
            done?(ok, o["result"]?.objectValue ?? [:], error)
            // Unless `done` had it refreshed already.
            if ok, self?.generation == before { self?.scheduleRefresh() }
        }
    }

    /// One item as queue_show has it (spec, report, checks, reviews, answers).
    /// It changes nothing, so unlike `request` it doesn't refresh.
    func show(_ id: String, in repository: String = "", done: @escaping @MainActor (Object?, String) -> Void) {
        var r = base("queue_show")
        r["id"] = id
        if !repository.isEmpty { r["cwd"] = repository }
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
    func askAgent(_ id: String, in repository: String, another: Bool, done: @escaping @MainActor (String) -> Void) {
        guard askingAgent.insert(id).inserted else { return }
        setAsking(id, by: "")
        var r: [String: Any] = ["action": "queue_ask_agent", "id": id, "cwd": repository]
        if another { r["another"] = true }
        request(r) { [weak self] ok, res, error in
            guard let self else { return }
            self.askingAgent.remove(id)
            // A refresh under way may have been read before the ask: a new one replaces it.
            self.passOverRefreshes()
            if ok { self.setAsking(id, by: res["asked"]?.stringValue ?? "") }
            self.scheduleRefresh()
            done(error)
        }
    }

    /// Mark ready (`queue_ready`) or Move to draft (`queue_unready`) on an item
    /// or a stack: its buttons say so from the click until the panel shows what
    /// cortlandd confirmed. `done` gets the error, "" for none.
    func changeReady(_ action: String, _ id: String, in repository: String, done: @escaping @MainActor (String) -> Void) {
        guard changingReady[id]?.action != action else { return }
        readyChanges += 1
        let mine = readyChanges
        changingReady[id] = (action, mine)
        onChange?()
        request(["action": action, "id": id, "cwd": repository]) { [weak self] ok, _, error in
            @MainActor func over() {
                if self?.changingReady[id]?.number == mine { self?.changingReady[id] = nil }
            }
            if ok {
                self?.whenCurrent {
                    over()
                    done("")
                }
            } else {
                over()
                self?.onChange?()
                done(error)
            }
        }
    }

    /// Every item's id in a new order: the panel shows it at once, and goes back
    /// to cortlandd's when that fails. `done` gets the error, "" for none.
    func reorder(_ ids: [String], done: @escaping @MainActor (String) -> Void) {
        orders += 1
        let mine = orders
        newOrder = (ids, mine)
        reshape()
        onChange?()
        request(["action": "queue_order", "ids": ids, "cwd": root]) { [weak self] ok, _, error in
            @MainActor func over() {
                guard let self, self.newOrder?.number == mine else { return }
                self.newOrder = nil
                if self.error.isEmpty { self.reshape() }
            }
            if ok {
                self?.whenCurrent {
                    over()
                    done("")
                }
            } else {
                over()
                self?.onChange?()
                done(error)
            }
        }
    }

    /// Whether a Mark ready on this draft (or its stack), or a Move to draft on
    /// this ready item, is at work.
    func isChangingReady(_ id: String, state: String) -> Bool {
        if state == "ready" { return changingReady[id]?.action == "queue_unready" }
        let stack = itemsById[id]?["stack"]?.stringValue ?? ""
        return [id, stack].contains { changingReady[$0]?.action == "queue_ready" }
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

    static func json(_ any: [String: Any]) -> Object {
        guard let data = try? JSONSerialization.data(withJSONObject: any),
              let o = try? JSONDecoder().decode(Object.self, from: data) else { return [:] }
        return o
    }
}
