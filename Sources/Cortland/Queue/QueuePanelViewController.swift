import Cocoa
import CortlandCore
import CortlandDaemonProtocol

/// What the queue panel asks of the window.
@MainActor
protocol QueuePanelDelegate: AnyObject {
    func queuePanel(openFile path: String)
    func queuePanel(openDiff worktree: String, base: String)
    func queuePanel(goToPane paneID: UUID)
    /// A new tab in `directory` running `argv` ("Plan work with an agent").
    func queuePanel(openAgentIn directory: String, argv: [String], title: String)
    /// A stack's workers together in one tab, `Queue · <stack title>`.
    func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool
}

/// The queue panel (docs/queue.md in the Linux repository, "Queue panel: the
/// tracks view"; src/QueueView.qml, QueueDrawer.qml, QueueProposal.qml
/// there), in AppKit for the sidebar: the runner, the sandbox notice,
/// "Plan work with an agent", Proposed plans, Needs you, a track per stack
/// (a dot per phase, "Open tab"), Loose items, Past runs and the item drawer.
/// It redraws whenever its model changes, which cortlandd's queue events drive.
@MainActor
final class QueuePanelViewController: NSViewController {
    typealias Object = [String: JSONValue]

    static let sandboxNotice = "Sandbox gap: Until the Mac has a sandbox, queue workers run unsandboxed in their own worktree."

    let model: QueuePanelModel
    weak var delegate: QueuePanelDelegate?
    /// Asks for text (Send back, Answer, Change); nil when cancelled. Tests replace it.
    var askText: @MainActor (_ title: String, _ message: String, _ initial: String) -> String? = { QueuePanelViewController.alertText($0, $1, $2) }
    /// Says something went wrong, or what was done. Tests replace it.
    var say: @MainActor (_ text: String, _ isError: Bool) -> Void = { _, _ in }
    var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }

    private let scroll = NSScrollView()
    private let document = QueueFlippedView()
    private(set) var content = NSStackView()
    private(set) var pastOpen = false
    /// The item the drawer shows, and whether it's read only (a past run).
    private(set) var drawerId: String?
    private(set) var drawerReadOnly = false
    private(set) var drawerItem: Object?
    /// The proposals' choices (hands-off mode, worker), by proposal id.
    private var chosenMode: [String: String] = [:]
    private var chosenWorker: [String: String] = [:]
    /// The last message shown at the top (a failure, or what was done).
    private(set) var notice = ""

    init(model: QueuePanelModel = QueuePanelModel()) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        view = root
        model.onChange = { [weak self] in self?.rebuild() }
        say = { [weak self] text, _ in
            self?.notice = text
            self?.rebuild()
        }
        rebuild()
    }

    // MARK: - Showing

    func setActive(_ on: Bool) { model.active = on }

    func follow(directory: String, paneId: String) { model.follow(directory: directory, paneId: paneId) }

    /// Builds the panel anew from the model.
    func rebuild() {
        content.removeFromSuperview()
        content = QueueUI.vstack(drawerId != nil ? drawerViews() : panelViews(), spacing: 10)
        content.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 12, right: 10)
        content.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
    }

    private func panelViews() -> [NSView] {
        var out: [NSView] = []
        if !notice.isEmpty { out.append(QueueUI.label(notice, color: AppTheme.secondaryText)) }
        if !model.error.isEmpty {
            out.append(QueueUI.label(model.error, color: AppTheme.secondaryText))
            return out
        }
        if !model.loaded { return out + [QueueUI.label("Loading the queue\u{2026}", color: AppTheme.secondaryText)] }
        if !model.repoName.isEmpty {
            out.append(QueueUI.label("QUEUE · \(model.repoName)", size: 10, weight: .semibold, color: AppTheme.secondaryText,
                                     wraps: false))
        }
        // The Mac has no sandbox yet: said wherever the queue is.
        if model.unsandboxed {
            let gap = QueueUI.label(Self.sandboxNotice, size: 10, color: AppTheme.warning)
            gap.identifier = NSUserInterfaceItemIdentifier("queueSandboxNotice")
            out.append(gap)
        }
        for e in model.errors { out.append(QueueUI.label(e, size: 10, color: AppTheme.error)) }
        if model.isEmpty {
            out.append(emptyState())
            return out
        }
        out.append(runnerRow())
        if !model.proposals.isEmpty {
            out.append(QueueUI.heading("Proposed plans", tip: "Plans an agent proposed: nothing is added until you click Add."))
            for p in model.proposals { out.append(proposalCard(p)) }
        }
        let needs = (model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !needs.isEmpty {
            out.append(QueueUI.heading("Needs you"))
            for c in needs { out.append(needsCard(c)) }
        }
        let tracks = (model.view["tracks"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !tracks.isEmpty {
            out.append(QueueUI.heading("Tracks", tip: "A track is a stack drawn as a line: a station per phase, in the order they run."))
            for t in tracks { out.append(trackView(t)) }
        }
        let loose = (model.view["loose"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !loose.isEmpty {
            out.append(QueueUI.heading("Loose items", tip: "Items in no stack."))
            for s in loose {
                out.append(stationRow(s, depth: 0))
                for f in (s["fixes"]?.arrayValue ?? []).compactMap(\.objectValue) {
                    out.append(stationRow(f, depth: f["depth"]?.intValue ?? 1))
                }
            }
        }
        let past = (model.view["past"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !past.isEmpty {
            let toggle = QueueActionButton("\(pastOpen ? "▾" : "▸") Past runs (\(past.count))") { [weak self] in
                self?.togglePast()
            }
            toggle.isBordered = false
            out.append(toggle)
            if pastOpen { for run in past { out.append(pastRow(run)) } }
        }
        return out
    }

    private func emptyState() -> NSView {
        QueueUI.vstack([
            QueueUI.label("Nothing queued yet.", weight: .semibold),
            QueueActionButton("Plan work with an agent", primary: true) { [weak self] in self?.planWithAgent() },
            QueueActionButton("+ Add item") { [weak self] in self?.addItem() },
            QueueUI.label("Or ask an agent in any pane to \u{201C}add it to my queue\u{201D}, or drop a .md into "
                + ".cortland/queue.", size: 10, color: AppTheme.secondaryText),
        ], spacing: 6)
    }

    private func runnerRow() -> NSView {
        let on = model.runnerOn
        let busy = model.status["busy"]?.intValue ?? 0
        let max = model.status["max_running"]?.intValue ?? 0
        var line = on ? "Runner on · \(busy) running / \(max)" : "Runner off"
        let startable = model.counts["startable"]?.intValue ?? 0
        if !on && startable > 0 { line = "Runner paused · \(startable) ready item\(startable == 1 ? "" : "s") wait" }
        let why = model.status["why"]?.stringValue ?? model.status["paused_why"]?.stringValue ?? ""
        var views: [NSView] = [
            QueueUI.hstack([
                QueueActionButton(on ? "Stop runner" : "Start runner", primary: !on) { [weak self] in self?.toggleRunner() },
                QueueActionButton("+ Add") { [weak self] in self?.addItem() },
            ]),
            QueueUI.label(line, size: 10, color: AppTheme.secondaryText),
        ]
        if !why.isEmpty { views.append(QueueUI.label(why, size: 10, color: AppTheme.secondaryText)) }
        if model.status["has_checks"]?.boolValue == false {
            views.append(QueueUI.label("No checks set up", size: 10, color: AppTheme.mutedText))
        }
        views.append(QueueActionButton("Plan work with an agent") { [weak self] in self?.planWithAgent() })
        return QueueUI.vstack(views, spacing: 4)
    }

    // MARK: - Proposed plans

    func proposalWorkerChoices(_ p: Object) -> [(command: String, title: String)] {
        var out: [(String, String)] = [("", "[queue]'s default (\(p["default_worker"]?.stringValue ?? "claude"))")]
        for c in (p["choices"]?.arrayValue ?? []).compactMap(\.stringValue) { out.append((c, c)) }
        let suggested = Set((p["phases"]?.arrayValue ?? []).compactMap { $0.objectValue?["suggested"]?.objectValue?["worker"]?.stringValue })
        for s in suggested.sorted() {
            if let i = out.firstIndex(where: { $0.0 == s }) {
                out[i].1 = "\(s)  ✦ suggested by the agent"
            } else {
                out.append((s, "\(s)  ✦ suggested by the agent (not one of Cortland's)"))
            }
        }
        return out
    }

    private func proposalCard(_ p: Object) -> NSView {
        let id = p["id"]?.stringValue ?? ""
        var views: [NSView] = [QueueUI.label(p["title"]?.stringValue ?? id, weight: .semibold)]
        let from = p["pane_label"]?.stringValue ?? ""
        views.append(QueueUI.label("\(id)\(p["stack"]?.boolValue == true ? " · stack" : "")\(from.isEmpty ? "" : " · from \(from)")",
                                   size: 10, color: AppTheme.secondaryText))
        if let intro = p["intro"]?.stringValue, !intro.isEmpty { views.append(QueueUI.label(intro, size: 10)) }
        for ph in (p["phases"]?.arrayValue ?? []).compactMap(\.objectValue) {
            var line = ph["label"]?.stringValue ?? ""
            let doneWhen = ph["done_when"]?.stringValue ?? ""
            if !doneWhen.isEmpty { line += " · done when: \(doneWhen)" }
            if let w = ph["suggested"]?.objectValue?["worker"]?.stringValue { line += " · worker: \(w)" }
            if ph["after_mode"]?.stringValue == "merged" { line += " · waits for a merge" }
            views.append(QueueUI.label("• " + line, size: 10))
        }
        // How hands-off.
        let modes = (p["modes"]?.arrayValue ?? []).compactMap(\.objectValue)
        let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        modePopup.controlSize = .small
        for m in modes { modePopup.addItem(withTitle: m["label"]?.stringValue ?? "") }
        let mode = chosenMode[id] ?? p["hands_off"]?.stringValue ?? "check"
        if let i = modes.firstIndex(where: { $0["key"]?.stringValue == mode }) { modePopup.selectItem(at: i) }
        modePopup.target = self
        modePopup.action = #selector(modeChosen(_:))
        modePopup.identifier = NSUserInterfaceItemIdentifier(id)
        modePopup.toolTip = modes.first(where: { $0["key"]?.stringValue == mode })?["detail"]?.stringValue
        // The worker.
        let workers = proposalWorkerChoices(p)
        let workerPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        workerPopup.controlSize = .small
        for w in workers { workerPopup.addItem(withTitle: w.title) }
        let worker = chosenWorker[id] ?? preselectedWorker(p)
        if let i = workers.firstIndex(where: { $0.command == worker }) { workerPopup.selectItem(at: i) }
        workerPopup.target = self
        workerPopup.action = #selector(workerChosen(_:))
        workerPopup.identifier = NSUserInterfaceItemIdentifier(id)
        views.append(QueueUI.hstack([QueueUI.label("How hands-off", size: 10, wraps: false), modePopup]))
        views.append(QueueUI.hstack([QueueUI.label("Worker", size: 10, wraps: false), workerPopup]))
        let change = QueueActionButton("Change\u{2026}") { [weak self] in self?.changeProposal(id) }
        change.isEnabled = p["pane_open"]?.boolValue == true
        if !change.isEnabled { change.toolTip = "The pane that proposed it is closed" }
        views.append(QueueUI.buttons([
            QueueActionButton("Add to queue", primary: true) { [weak self] in self?.addProposal(id) },
            change,
            QueueActionButton("Discard") { [weak self] in self?.discardProposal(id) },
        ]))
        return QueueUI.card(QueueUI.vstack(views), tone: AppTheme.accent)
    }

    /// The worker the preview preselects: what the plan suggests when it's
    /// one of Cortland's choices, else [queue]'s ("").
    func preselectedWorker(_ p: Object) -> String {
        let choices = Set((p["choices"]?.arrayValue ?? []).compactMap(\.stringValue) + [p["default_worker"]?.stringValue ?? ""])
        let suggested = (p["phases"]?.arrayValue ?? []).compactMap { $0.objectValue?["suggested"]?.objectValue?["worker"]?.stringValue }
        if let s = suggested.first, suggested.allSatisfy({ $0 == s }), choices.contains(s) { return s }
        return ""
    }

    @objc private func modeChosen(_ sender: NSPopUpButton) {
        guard let id = sender.identifier?.rawValue, let p = model.proposals.first(where: { $0["id"]?.stringValue == id }) else { return }
        let modes = (p["modes"]?.arrayValue ?? []).compactMap(\.objectValue)
        chosenMode[id] = modes[safe: sender.indexOfSelectedItem]?["key"]?.stringValue
    }

    @objc private func workerChosen(_ sender: NSPopUpButton) {
        guard let id = sender.identifier?.rawValue, let p = model.proposals.first(where: { $0["id"]?.stringValue == id }) else { return }
        chosenWorker[id] = proposalWorkerChoices(p)[safe: sender.indexOfSelectedItem]?.command
    }

    /// The request Add sends: the mode, and the worker when one was chosen.
    func proposalAddRequest(_ id: String) -> [String: Any] {
        let p = model.proposals.first { $0["id"]?.stringValue == id } ?? [:]
        var r: [String: Any] = ["action": "queue_proposal_add", "id": id,
                                "mode": chosenMode[id] ?? p["hands_off"]?.stringValue ?? "check"]
        let worker = chosenWorker[id] ?? preselectedWorker(p)
        if !worker.isEmpty { r["worker"] = worker }
        return r
    }

    func addProposal(_ id: String) {
        model.request(proposalAddRequest(id)) { [weak self] ok, res, error in
            guard let self else { return }
            if ok {
                let added = res["stack"]?.stringValue ?? res["id"]?.stringValue ?? ""
                self.say("Added \(added) to the queue." + (res["note"]?.stringValue.map { " " + $0 } ?? ""), false)
            } else {
                self.say(error, true)
            }
        }
    }

    func changeProposal(_ id: String) {
        guard let text = askText("Change the plan", "What should the agent change? It goes to the pane that proposed it.", "")
        else { return }
        model.request(["action": "queue_proposal_change", "id": id, "text": text]) { [weak self] ok, _, error in
            self?.say(ok ? "Sent to the planning agent." : error, !ok)
        }
    }

    func discardProposal(_ id: String) {
        model.request(["action": "queue_proposal_discard", "id": id]) { [weak self] ok, _, error in
            if !ok { self?.say(error, true) }
        }
    }

    // MARK: - Needs you

    private func needsCard(_ c: Object) -> NSView {
        let id = c["id"]?.stringValue ?? ""
        let role = c["role"]?.stringValue ?? ""
        var views: [NSView] = [
            QueueUI.label("\(c["kind"]?.stringValue ?? "") · \(c["where"]?.stringValue ?? "")", size: 10,
                          weight: .semibold, color: AppTheme.warning),
        ]
        let title = c["label"]?.stringValue ?? c["title"]?.stringValue ?? id
        let titleButton = QueueActionButton(title) { [weak self] in
            if role != "stack_ready" && role != "stack_held" { self?.openDrawer(id) }
        }
        titleButton.isBordered = false
        titleButton.alignment = .left
        views.append(titleButton)
        let meta = c["meta"]?.stringValue ?? ""
        if !meta.isEmpty { views.append(QueueUI.label(meta, size: 10, color: AppTheme.secondaryText)) }
        if let s = c["signoff"]?.stringValue, !s.isEmpty { views.append(QueueUI.label("Reviewer: \(s)", size: 10)) }
        if let n = c["lead_note"]?.stringValue, !n.isEmpty { views.append(QueueUI.label("Lead: \(n)", size: 10)) }
        views.append(QueueUI.buttons(needsActions(c)))
        if role == "stack_held" {
            for d in (c["drafts"]?.arrayValue ?? []).compactMap(\.objectValue) {
                let did = d["id"]?.stringValue ?? ""
                views.append(QueueUI.label("\(did) · \(d["fix_label"]?.stringValue ?? "") · \(d["timing"]?.stringValue ?? "")", size: 10))
                views.append(QueueUI.hstack([
                    QueueActionButton("Mark ready") { [weak self] in self?.act("queue_ready", did) },
                    QueueActionButton("Drop") { [weak self] in self?.act("queue_drop", did) },
                ]))
            }
        }
        return QueueUI.card(QueueUI.vstack(views), tone: AppTheme.warning)
    }

    /// The card's buttons, by its role (docs/queue.md's list by state).
    func needsActions(_ c: Object) -> [NSView] {
        let id = c["id"]?.stringValue ?? ""
        switch c["role"]?.stringValue ?? "" {
        case "stack_ready":
            var out: [NSView] = []
            let next = c["next"]?.objectValue ?? [:]
            let ready = c["ready"]?.objectValue ?? [:]
            let action = next["action"]?.stringValue ?? "open_pr"
            let label = next["label"]?.stringValue ?? ""
            switch action {
            case "open_pr", "push_to_pr", "preview_push":
                let b = QueueActionButton(label.isEmpty ? "Open PR" : label, primary: true) { [weak self] in
                    var r: [String: Any] = ["action": "queue_stack_pr", "id": id]
                    if let e = next["expect_commit"]?.stringValue ?? ready["commit"]?.stringValue { r["expect_commit"] = e }
                    if let e = next["expect_base"]?.stringValue ?? ready["base"]?.stringValue { r["expect_base"] = e }
                    self?.publish(r)
                }
                b.isEnabled = next.isEmpty || next["enabled"]?.boolValue != false
                out.append(b)
            case "fix_conflicts":
                out.append(QueueActionButton(label.isEmpty ? "Fix conflicts" : label, primary: true) { [weak self] in
                    self?.act("queue_fix_conflicts", id)
                })
            case "repair_pr":
                out.append(QueueActionButton("Repair PR", primary: true) { [weak self] in self?.act("queue_repair_pr", id) })
            default:
                break
            }
            if let url = next["view_url"]?.stringValue, let u = URL(string: url) {
                out.append(QueueActionButton("View PR") { [weak self] in self?.openURL(u) })
            }
            out.append(QueueActionButton("Open diff") { [weak self] in self?.stackDiff(id) })
            out.append(QueueActionButton("Dismiss") { [weak self] in self?.act("queue_stack_dismiss", id) })
            return out
        case "stack_held":
            return []
        case "review":
            var out: [NSView] = [
                QueueActionButton("Accept", primary: true) { [weak self] in self?.act("queue_accept", id) },
                QueueActionButton("Send back\u{2026}") { [weak self] in self?.sendBack(id) },
            ]
            if let wt = c["worktree"]?.stringValue, !wt.isEmpty {
                let base = c["base"]?.stringValue ?? ""
                out.append(QueueActionButton("Open diff") { [weak self] in self?.delegate?.queuePanel(openDiff: wt, base: base) })
            }
            if !(c["reviewer"]?.stringValue ?? "").isEmpty && (c["verdict"]?.stringValue ?? "").isEmpty {
                out.append(QueueActionButton("Decide") { [weak self] in self?.act("queue_decide", id) })
            }
            out.append(QueueActionButton("Retry") { [weak self] in self?.act("queue_retry", id) })
            return out
        case "blocked":
            var out: [NSView] = []
            if let pane = c["pane"]?.stringValue, let uuid = UUID(uuidString: pane) {
                out.append(QueueActionButton("Answer\u{2026}", primary: true) { [weak self] in self?.answer(id, pane: pane) })
                out.append(QueueActionButton("Ask an agent") { [weak self] in self?.act("queue_ask_agent", id) })
                out.append(QueueActionButton("Go to pane") { [weak self] in self?.delegate?.queuePanel(goToPane: uuid) })
            }
            out.append(QueueActionButton("Retry") { [weak self] in self?.act("queue_retry", id) })
            return out
        case "stale":
            return [
                QueueActionButton("Retry", primary: true) { [weak self] in self?.act("queue_retry", id) },
                QueueActionButton("Drop") { [weak self] in self?.act("queue_drop", id) },
            ]
        default:
            if c["kind"]?.stringValue == "Unsent" {
                return [QueueActionButton("Clear") { [weak self] in self?.act("queue_unsent_clear", id) }]
            }
            return []
        }
    }

    // MARK: - Tracks and stations

    private func trackView(_ t: Object) -> NSView {
        let sid = t["stack"]?.stringValue ?? ""
        let title = t["title"]?.stringValue ?? sid
        let done = t["done"]?.intValue ?? 0, total = t["total"]?.intValue ?? 0
        var count = "\(done)/\(total)"
        let fixes = t["fixes_total"]?.intValue ?? 0
        if fixes > 0 { count += " · \(t["fixes_done"]?.intValue ?? 0)/\(fixes) fixes" }
        let header = QueueUI.hstack([
            QueueUI.label(title, weight: .semibold, wraps: false),
            QueueUI.label(count, size: 10, color: AppTheme.secondaryText, wraps: false),
        ])
        let progress = NSProgressIndicator()
        progress.style = .bar
        progress.controlSize = .small
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.doubleValue = t["progress"]?.doubleValue ?? 0
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.widthAnchor.constraint(equalToConstant: 120).isActive = true
        var dots: [NSView] = []
        var rows: [NSView] = []
        for s in (t["stations"]?.arrayValue ?? []).compactMap(\.objectValue) {
            let sid2 = s["id"]?.stringValue ?? ""
            let dot = QueueDotView(dot: s["dot"]?.stringValue ?? "ring", role: s["role"]?.stringValue ?? "")
            dot.toolTip = "\(s["label"]?.stringValue ?? "") · \(s["status"]?.stringValue ?? "")"
            dot.setAccessibilityLabel(dot.toolTip)
            dot.onClick = { [weak self] in self?.openDrawer(sid2) }
            dots.append(dot)
            rows.append(stationRow(s, depth: 0))
            for f in (s["fixes"]?.arrayValue ?? []).compactMap(\.objectValue) {
                let fdot = QueueDotView(dot: f["dot"]?.stringValue ?? "ring", role: f["role"]?.stringValue ?? "", size: 8)
                let fid = f["id"]?.stringValue ?? ""
                fdot.toolTip = "\(f["label"]?.stringValue ?? "") · \(f["status"]?.stringValue ?? "")"
                fdot.onClick = { [weak self] in self?.openDrawer(fid) }
                dots.append(fdot)
                rows.append(stationRow(f, depth: f["depth"]?.intValue ?? 1))
            }
        }
        let openTab = QueueActionButton("Open tab") { [weak self] in self?.openStackTab(sid, title: title) }
        openTab.toolTip = "This stack's workers together in one tab, \u{201C}Queue · \(title)\u{201D}"
        openTab.isEnabled = !model.stackWorkerPanes(sid).isEmpty
        let dotRow = QueueUI.hstack(dots, spacing: 5)
        dotRow.identifier = NSUserInterfaceItemIdentifier("queueTrackDots-\(sid)")
        return QueueUI.vstack([header, QueueUI.hstack([progress, openTab]), dotRow] + rows, spacing: 4)
    }

    private func stationRow(_ s: Object, depth: Int) -> NSView {
        let id = s["id"]?.stringValue ?? ""
        let dot = QueueDotView(dot: s["dot"]?.stringValue ?? "ring", role: s["role"]?.stringValue ?? "", size: depth > 0 ? 8 : 10)
        let text = QueueUI.vstack([
            QueueUI.label(s["label"]?.stringValue ?? id, size: 11, wraps: false),
            QueueUI.label(s["timing"]?.stringValue ?? s["status"]?.stringValue ?? "", size: 10, color: AppTheme.secondaryText,
                          wraps: false),
        ], spacing: 1)
        var parts: [NSView] = [dot, text]
        if s["state"]?.stringValue == "draft" {
            parts.append(QueueActionButton("Mark ready") { [weak self] in self?.act("queue_ready", id) })
        } else if s["state"]?.stringValue == "ready" && s["unready"]?.boolValue == true {
            parts.append(QueueActionButton("Move to draft") { [weak self] in self?.act("queue_unready", id) })
        }
        let row = QueueClickRow(views: parts)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: CGFloat(depth) * 14, bottom: 0, right: 0)
        row.onClick = { [weak self] in self?.openDrawer(id) }
        row.identifier = NSUserInterfaceItemIdentifier("queueStation-\(id)")
        return row
    }

    private func pastRow(_ run: Object) -> NSView {
        let finished = String((run["finished"]?.stringValue ?? "").prefix(10))
        var line = run["title"]?.stringValue ?? ""
        if run["kind"]?.stringValue == "stack" {
            line += " · \(run["done"]?.intValue ?? 0) done"
            let dropped = run["dropped"]?.intValue ?? 0
            if dropped > 0 { line += ", \(dropped) dropped" }
        }
        if !finished.isEmpty { line += " · \(finished)" }
        var views: [NSView] = [QueueUI.label(line, size: 10, wraps: false)]
        for s in (run["stations"]?.arrayValue ?? []).compactMap(\.objectValue) {
            let id = s["id"]?.stringValue ?? ""
            let b = QueueActionButton("\(s["label"]?.stringValue ?? id) · \(s["status"]?.stringValue ?? "")") { [weak self] in
                self?.openDrawer(id, readOnly: true)
            }
            b.isBordered = false
            views.append(b)
        }
        return QueueUI.vstack(views, spacing: 2)
    }

    func togglePast() {
        pastOpen.toggle()
        rebuild()
    }

    // MARK: - The drawer

    /// Opens an item's drawer: what the list has at once, queue_show's whole
    /// record once it's back. `readOnly`: from Past runs, no actions.
    func openDrawer(_ id: String, readOnly: Bool = false) {
        guard !id.isEmpty else { return }
        drawerId = id
        drawerReadOnly = readOnly
        drawerItem = model.itemsById[id]
        rebuild()
        model.show(id) { [weak self] item, _ in
            guard let self, self.drawerId == id, let item else { return }
            self.drawerItem = item
            self.rebuild()
        }
    }

    func closeDrawer() {
        drawerId = nil
        drawerItem = nil
        rebuild()
    }

    /// The drawer's actions, by the item's state; none read only.
    func drawerActions(_ it: Object) -> [(title: String, run: () -> Void)] {
        guard !drawerReadOnly else { return [] }
        let id = it["id"]?.stringValue ?? ""
        var out: [(String, () -> Void)] = []
        func add(_ title: String, _ action: String) { out.append((title, { [weak self] in self?.act(action, id) })) }
        switch it["state"]?.stringValue ?? "" {
        case "draft":
            add("Ready", "queue_ready")
            add("Drop", "queue_drop")
        case "ready":
            if it["unready"]?.boolValue == true { add("Unready", "queue_unready") }
            add("Drop", "queue_drop")
        case "running", "checking":
            break
        case "review":
            add("Accept", "queue_accept")
            out.append(("Send back\u{2026}", { [weak self] in self?.sendBack(id) }))
            add("Recheck", "queue_recheck")
            add("Update", "queue_update_base")
            add("Retry", "queue_retry")
            add("Drop", "queue_drop")
        case "blocked", "stale":
            add("Retry", "queue_retry")
            add("Drop", "queue_drop")
        default:
            break
        }
        if ["running", "blocked", "review", "ready", "draft", "checking"].contains(it["state"]?.stringValue ?? "") {
            out.append(("Set lead\u{2026}", { [weak self] in self?.setLead(id) }))
        }
        if let file = it["file"]?.stringValue, !file.isEmpty {
            out.append(("Open spec", { [weak self] in self?.delegate?.queuePanel(openFile: file) }))
        }
        if let wt = it["worktree"]?.stringValue, !wt.isEmpty, FileManager.default.fileExists(atPath: wt) {
            let base = it["base"]?.stringValue ?? ""
            out.append(("Open diff", { [weak self] in self?.delegate?.queuePanel(openDiff: wt, base: base) }))
        }
        if let pane = it["pane"]?.stringValue, let uuid = UUID(uuidString: pane) {
            out.append(("Go to pane", { [weak self] in self?.delegate?.queuePanel(goToPane: uuid) }))
        }
        return out
    }

    private func drawerViews() -> [NSView] {
        let it = drawerItem ?? [:]
        let id = drawerId ?? ""
        var views: [NSView] = [QueueActionButton("\u{2190} Back") { [weak self] in self?.closeDrawer() }]
        if !notice.isEmpty { views.append(QueueUI.label(notice, color: AppTheme.secondaryText)) }
        views.append(QueueUI.label(it["title"]?.stringValue ?? id, size: 13, weight: .semibold))
        func field(_ name: String, _ value: String) {
            guard !value.isEmpty else { return }
            views.append(QueueUI.label("\(name): \(value)", size: 10, color: AppTheme.secondaryText))
        }
        field("Id", id)
        field("Stack", it["stack"]?.stringValue ?? "")
        // Its station (a track's, a loose item's, or a fix under either) has the status line.
        let rows = (model.view["tracks"]?.arrayValue ?? []).flatMap { $0.objectValue?["stations"]?.arrayValue ?? [] }
            + (model.view["loose"]?.arrayValue ?? [])
        let stations = rows.compactMap(\.objectValue).flatMap { [$0] + ($0["fixes"]?.arrayValue ?? []).compactMap(\.objectValue) }
        let station = stations.first { $0["id"]?.stringValue == id }
        field("Status", station?["status"]?.stringValue ?? it["state"]?.stringValue ?? "")
        field("Worker", it["worker"]?.stringValue ?? "")
        field("Branch", it["branch"]?.stringValue ?? "")
        field("Base", it["base"]?.stringValue ?? "")
        field("After", (it["after"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", "))
        field("Reason", it["reason"]?.stringValue ?? "")
        field("Accepted by", it["accepted_by"]?.stringValue ?? "")
        field("Finished", it["finished"]?.stringValue ?? "")
        field("PR", it["pr_url"]?.stringValue ?? "")
        let actions = drawerActions(it)
        if !actions.isEmpty { views.append(QueueUI.buttons(actions.map { QueueActionButton($0.title, onClick: $0.run) })) }
        if let q = it["question"]?.stringValue, !q.isEmpty {
            views.append(QueueUI.heading("Question"))
            views.append(QueueUI.label(q, size: 11))
        }
        // Checks, and why they came to what they did.
        let explain = it["checks_explain"]?.objectValue ?? [:]
        if !(it["checks"]?.stringValue ?? "").isEmpty || !explain.isEmpty {
            views.append(QueueUI.heading("Checks"))
            views.append(QueueUI.label(explain["headline"]?.stringValue ?? "Checks: \(it["checks"]?.stringValue ?? "")", size: 11))
            for c in (it["checks_results"]?.arrayValue ?? []).compactMap(\.objectValue) {
                views.append(QueueUI.label("\(c["name"]?.stringValue ?? "") · \(c["state"]?.stringValue ?? "")", size: 10,
                                           color: AppTheme.secondaryText))
            }
        }
        // The reviewer's verdict.
        if let v = it["verdict_label"]?.stringValue, !v.isEmpty {
            views.append(QueueUI.heading("Reviewer"))
            let model = it["review_model"]?.stringValue ?? ""
            views.append(QueueUI.label("\(model.isEmpty ? "Agent" : model): \(v)", size: 11, weight: .semibold))
            if let t = it["verdict_text"]?.stringValue, !t.isEmpty { views.append(QueueUI.label(t, size: 10)) }
        }
        // The lead's answers to its worker.
        let answers = (it["answers"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !answers.isEmpty {
            views.append(QueueUI.heading("Answers"))
            for a in answers {
                views.append(QueueUI.label("\(a["by"]?.stringValue ?? "") (\(a["kind"]?.stringValue ?? "")): \(a["text"]?.stringValue ?? "")",
                                           size: 10))
            }
        }
        // Risky changes the alarm saw in its worker's turns.
        if let pane = it["pane"]?.stringValue, let uuid = UUID(uuidString: pane) {
            let warnings = RiskCenter.shared.warnings(paneID: uuid)
            if !warnings.isEmpty {
                views.append(QueueUI.heading("Risk warnings"))
                for w in warnings { views.append(QueueUI.label("\u{26A0} \(w.finding.message)", size: 10, color: AppTheme.warning)) }
            }
        }
        if let spec = it["spec"]?.stringValue, !spec.isEmpty {
            views.append(QueueUI.heading("Spec"))
            views.append(QueueUI.label(spec, size: 10))
        }
        if let report = it["report"]?.stringValue, !report.isEmpty {
            views.append(QueueUI.heading("Report"))
            views.append(QueueUI.label(report, size: 10))
        }
        return views
    }

    // MARK: - Actions

    /// One action on one item or stack; failures are said.
    func act(_ action: String, _ id: String) {
        model.request(["action": action, "id": id]) { [weak self] ok, _, error in
            if !ok { self?.say(error, true) }
        }
    }

    func toggleRunner() {
        model.request(["action": model.runnerOn ? "queue_stop" : "queue_start"]) { [weak self] ok, _, error in
            if !ok { self?.say(error, true) }
        }
    }

    func addItem() {
        model.request(["action": "queue_template"]) { [weak self] ok, res, error in
            if ok, let file = res["file"]?.stringValue { self?.delegate?.queuePanel(openFile: file) } else { self?.say(error, true) }
        }
    }

    func planWithAgent() {
        let dir = model.root.isEmpty ? model.directory : model.root
        guard dir.hasPrefix("/") else { return say("Focus a pane in a git repository first.", true) }
        delegate?.queuePanel(openAgentIn: dir, argv: model.planAgentArgv(), title: "Plan work")
    }

    func sendBack(_ id: String) {
        guard let text = askText("Send back \(id)", "What should the worker change?", ""), !text.isEmpty else { return }
        model.request(["action": "queue_send_back", "id": id, "text": text]) { [weak self] ok, _, error in
            if !ok { self?.say(error, true) }
        }
    }

    func answer(_ id: String, pane: String) {
        guard let text = askText("Answer \(id)", "Your answer goes to its worker.", ""), !text.isEmpty else { return }
        model.message(paneId: pane, text: text) { [weak self] ok, error in
            self?.say(ok ? "Sent to the worker." : error, !ok)
        }
    }

    func setLead(_ id: String) {
        guard let lead = askText("Set lead of \(id)", "A pane id or name (none for no lead).", "") , !lead.isEmpty else { return }
        model.request(["action": "queue_set_lead", "id": id, "pane": lead]) { [weak self] ok, _, error in
            if !ok { self?.say(error, true) }
        }
    }

    func publish(_ r: [String: Any]) {
        say("Pushing the branch and opening its pull request\u{2026}", false)
        model.request(r) { [weak self] ok, res, error in
            guard let self else { return }
            if !ok { return self.say(error, true) }
            if let url = res["url"]?.stringValue, let u = URL(string: url) { self.openURL(u) }
            self.say("Opened the pull request for \(res["branch"]?.stringValue ?? "").", false)
        }
    }

    func stackDiff(_ id: String) {
        model.request(["action": "queue_stack_diff", "id": id]) { [weak self] ok, res, error in
            guard let self else { return }
            guard ok, let wt = res["worktree"]?.stringValue else { return self.say(error, true) }
            self.delegate?.queuePanel(openDiff: wt, base: res["base"]?.stringValue ?? "")
        }
    }

    func openStackTab(_ stack: String, title: String) {
        let panes = model.stackWorkerPanes(stack)
        guard !panes.isEmpty else { return say("No worker of \(title) is running.", true) }
        if delegate?.queuePanel(openStackTab: "Queue · \(title)", panes: panes) != true {
            say("No worker of \(title) could be opened.", true)
        }
    }

    // MARK: - Asking for text

    static func alertText(_ title: String, _ message: String, _ initial: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        field.stringValue = initial
        field.lineBreakMode = .byWordWrapping
        field.usesSingleLineMode = false
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
