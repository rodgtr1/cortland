import Cocoa
import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore

extension Notification.Name {
    /// cortlandd's `{kind: "queue", root}` state event: a queue changed
    /// (an item saved, a file dropped in, the runner started or stopped, a
    /// proposal came). `object` is the root, "" for every repository.
    static let queueChanged = Notification.Name("CortlandQueueChanged")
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
    /// queue_status: running, busy, max_running, has_checks, default_worker, sandboxed, gh, why, paused_why.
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
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    init(send: @escaping Send = QueuePanelModel.liveSend, observeEvents: Bool = true) {
        self.send = send
        guard observeEvents else { return }
        observer = NotificationCenter.default.addObserver(forName: .queueChanged, object: nil, queue: .main) { [weak self] n in
            let changed = n.object as? String ?? ""
            MainActor.assumeIsolated { self?.queueEvent(root: changed) }
        }
    }

    deinit {
        clockTimer?.invalidate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var repoName: String { (root as NSString).lastPathComponent }
    var runnerOn: Bool { status["running"]?.boolValue == true }
    var defaultWorker: String { status["default_worker"]?.stringValue ?? "" }
    /// The Mac has no sandbox yet: workers run unsandboxed in their worktree.
    var unsandboxed: Bool { status["sandboxed"]?.boolValue != true }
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

    /// queue_list and queue_status together; the view is reshaped once both are back.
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
            apply(list: list, status: stat)
        }
        send(base("queue_list")) { list = $0; landed() }
        send(base("queue_status")) { stat = $0; landed() }
    }

    /// What a refresh brought: Internal for tests.
    func apply(list: [String: Any]?, status stat: [String: Any]?) {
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
        lastItems = res["items"]?.arrayValue ?? []
        lastStacks = res["stacks"]?.arrayValue ?? []
        itemsById = [:]
        for v in lastItems {
            if let o = v.objectValue, let id = o["id"]?.stringValue { itemsById[id] = o }
        }
        reshape()
        syncClock()
        setAttention(QueuePanel.attention(counts: counts, proposals: proposals.count))
        onChange?()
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
    func show(_ id: String, done: @escaping @MainActor (Object?, String) -> Void) {
        request(["action": "queue_show", "id": id]) { ok, res, error in
            done(ok ? res["item"]?.objectValue : nil, error)
        }
    }

    /// A message to a worker's pane: a blocked item's answer.
    func message(paneId: String, text: String, done: (@MainActor (Bool, String) -> Void)? = nil) {
        send(["action": "pane_message", "pane_id": paneId, "text": text]) { answer in
            let o = Self.json(answer ?? [:])
            done?(o["ok"]?.boolValue == true, o["error"]?.stringValue ?? "")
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
