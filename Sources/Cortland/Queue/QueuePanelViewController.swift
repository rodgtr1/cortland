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

/// The queue view (docs/queue.md in the Linux repository, "Queue panel: the
/// tracks view"; src/QueueView.qml, QueueDrawer.qml, QueueProposal.qml there),
/// in AppKit for both the narrow sidebar and the full-width Queue tab:
/// the header & runner, Proposed plans (with per-phase worker/reviewer chips),
/// Needs you cards, metro-line Tracks (wide) / compact Tracks (narrow), Loose
/// items, Past runs, and a Detail drawer with a pinned header bar.
@MainActor
final class QueuePanelViewController: NSViewController {
    typealias Object = [String: JSONValue]

    static let sandboxNotice = "Sandbox gap: Until the Mac has a sandbox, queue workers run unsandboxed in their own worktree."

    struct ProposalState {
        var mode: String
        var review: String
        var sandbox: Bool
        var workers: [String]
        var reviewers: [String]
    }

    let model: QueuePanelModel
    let inTab: Bool
    weak var delegate: QueuePanelDelegate?
    /// Called when repo name / header info refreshes (used by SidebarContainerView).
    var onHeaderInfoChanged: (() -> Void)?
    /// Asks for text (Send back, Answer, Change); nil when cancelled. Tests replace it.
    var askText: @MainActor (_ title: String, _ message: String, _ initial: String) -> String? = { QueuePanelViewController.alertText($0, $1, $2) }
    /// Says something went wrong, or what was done. Tests replace it.
    var say: @MainActor (_ text: String, _ isError: Bool) -> Void = { _, _ in }
    var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }

    private let mainScroll = NSScrollView()
    private let mainDocument = QueueFlippedView()
    private(set) var content = NSStackView()

    /// Pinned header + scrollable body for the detail drawer (overlays on the
    /// right when wide, or replaces the sidebar when narrow).
    private let drawerOverlay = NSView()
    private let drawerTopBar = NSView()
    private let drawerScroll = NSScrollView()
    private let drawerDocument = QueueFlippedView()
    private var drawerContent = NSStackView()
    private var drawerLeadingConstraint: NSLayoutConstraint?
    private var drawerWidthConstraint: NSLayoutConstraint?

    private(set) var pastOpen = false
    /// Stack IDs expanded in the narrow sidebar (collapsed by default).
    private var expandedTracks: Set<String> = []
    /// The item the drawer shows, and whether it's read only (a past run).
    private(set) var drawerId: String?
    private(set) var drawerReadOnly = false
    private(set) var drawerItem: Object?
    /// Per-proposal choices (hands-off mode, review, sandbox, per-phase worker & reviewer).
    private var proposalStates: [String: ProposalState] = [:]
    /// The last message shown at the top (a failure, or what was done).
    private(set) var notice = ""
    private var lastRenderedWide: Bool?
    private var themeObserver: ThemeObserver?

    private var isWide: Bool {
        if view.bounds.width > 0 { return view.bounds.width >= 620 }
        return inTab
    }

    init(model: QueuePanelModel = QueuePanelModel(), inTab: Bool = false) {
        self.model = model
        self.inTab = inTab
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        if inTab {
            root.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        }

        mainScroll.translatesAutoresizingMaskIntoConstraints = false
        mainScroll.hasVerticalScroller = true
        mainScroll.drawsBackground = false
        mainScroll.autohidesScrollers = true
        root.addSubview(mainScroll)
        NSLayoutConstraint.activate([
            mainScroll.topAnchor.constraint(equalTo: root.topAnchor),
            mainScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            mainScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            mainScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])

        mainDocument.translatesAutoresizingMaskIntoConstraints = false
        mainScroll.documentView = mainDocument
        NSLayoutConstraint.activate([
            mainDocument.leadingAnchor.constraint(equalTo: mainScroll.contentView.leadingAnchor),
            mainDocument.trailingAnchor.constraint(equalTo: mainScroll.contentView.trailingAnchor),
            mainDocument.topAnchor.constraint(equalTo: mainScroll.contentView.topAnchor),
        ])

        // Drawer container: pinned top bar + scrollable body.
        drawerOverlay.wantsLayer = true
        drawerOverlay.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        drawerOverlay.translatesAutoresizingMaskIntoConstraints = false
        drawerOverlay.isHidden = true
        root.addSubview(drawerOverlay)

        let leftBorder = NSView()
        leftBorder.wantsLayer = true
        leftBorder.layer?.backgroundColor = AppTheme.border.cgColor
        leftBorder.translatesAutoresizingMaskIntoConstraints = false
        drawerOverlay.addSubview(leftBorder)

        drawerTopBar.wantsLayer = true
        drawerTopBar.layer?.backgroundColor = AppTheme.headerBackground.cgColor
        drawerTopBar.translatesAutoresizingMaskIntoConstraints = false
        drawerOverlay.addSubview(drawerTopBar)

        let topBarDivider = QueueDivider()
        drawerOverlay.addSubview(topBarDivider)

        drawerScroll.translatesAutoresizingMaskIntoConstraints = false
        drawerScroll.hasVerticalScroller = true
        drawerScroll.drawsBackground = false
        drawerScroll.autohidesScrollers = true
        drawerOverlay.addSubview(drawerScroll)

        drawerDocument.translatesAutoresizingMaskIntoConstraints = false
        drawerScroll.documentView = drawerDocument

        let lead = drawerOverlay.leadingAnchor.constraint(equalTo: root.leadingAnchor)
        let widthC = drawerOverlay.widthAnchor.constraint(equalToConstant: 420)
        drawerLeadingConstraint = lead
        drawerWidthConstraint = widthC

        NSLayoutConstraint.activate([
            drawerOverlay.topAnchor.constraint(equalTo: root.topAnchor),
            drawerOverlay.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            drawerOverlay.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            leftBorder.topAnchor.constraint(equalTo: drawerOverlay.topAnchor),
            leftBorder.bottomAnchor.constraint(equalTo: drawerOverlay.bottomAnchor),
            leftBorder.leadingAnchor.constraint(equalTo: drawerOverlay.leadingAnchor),
            leftBorder.widthAnchor.constraint(equalToConstant: 1),

            drawerTopBar.topAnchor.constraint(equalTo: drawerOverlay.topAnchor),
            drawerTopBar.leadingAnchor.constraint(equalTo: drawerOverlay.leadingAnchor, constant: 1),
            drawerTopBar.trailingAnchor.constraint(equalTo: drawerOverlay.trailingAnchor),
            drawerTopBar.heightAnchor.constraint(equalToConstant: 38),

            topBarDivider.topAnchor.constraint(equalTo: drawerTopBar.bottomAnchor),
            topBarDivider.leadingAnchor.constraint(equalTo: drawerOverlay.leadingAnchor, constant: 1),
            topBarDivider.trailingAnchor.constraint(equalTo: drawerOverlay.trailingAnchor),

            drawerScroll.topAnchor.constraint(equalTo: topBarDivider.bottomAnchor),
            drawerScroll.bottomAnchor.constraint(equalTo: drawerOverlay.bottomAnchor),
            drawerScroll.leadingAnchor.constraint(equalTo: drawerOverlay.leadingAnchor, constant: 1),
            drawerScroll.trailingAnchor.constraint(equalTo: drawerOverlay.trailingAnchor),

            drawerDocument.leadingAnchor.constraint(equalTo: drawerScroll.contentView.leadingAnchor),
            drawerDocument.trailingAnchor.constraint(equalTo: drawerScroll.contentView.trailingAnchor),
            drawerDocument.topAnchor.constraint(equalTo: drawerScroll.contentView.topAnchor),
        ])

        view = root
        themeObserver = ThemeObserver { [weak self] in
            guard let self else { return }
            if self.inTab { self.view.layer?.backgroundColor = AppTheme.windowBackground.cgColor }
            self.drawerOverlay.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
            self.drawerTopBar.layer?.backgroundColor = AppTheme.headerBackground.cgColor
            self.rebuild()
        }
        model.onChange = { [weak self] in
            self?.onHeaderInfoChanged?()
            self?.rebuild()
        }
        say = { [weak self] text, _ in
            self?.notice = text
            self?.rebuild()
        }
        rebuild()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let wideNow = isWide
        if lastRenderedWide != nil && lastRenderedWide != wideNow {
            rebuild()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if drawerId != nil { closeDrawer() }
    }

    // MARK: - Showing

    func setActive(_ on: Bool) { model.active = on }

    func follow(directory: String, paneId: String) { model.follow(directory: directory, paneId: paneId) }

    /// Builds the panel anew from the model.
    func rebuild() {
        let wide = isWide
        lastRenderedWide = wide

        // Main panel body.
        content.removeFromSuperview()
        let views = panelViews(wide: wide)
        content = QueueUI.vstack(views, spacing: wide ? 18 : 14)
        content.edgeInsets = wide
            ? NSEdgeInsets(top: 18, left: 24, bottom: 24, right: 24)
            : NSEdgeInsets(top: 12, left: 12, bottom: 16, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        mainDocument.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: mainDocument.topAnchor),
            content.leadingAnchor.constraint(equalTo: mainDocument.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: mainDocument.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: mainDocument.bottomAnchor),
        ])
        for sub in views {
            if sub is QueueFlowView || sub is QueueDivider || sub.identifier?.rawValue.hasPrefix("queueFullWidth") == true {
                sub.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -(content.edgeInsets.left + content.edgeInsets.right)).isActive = true
            }
        }

        // Detail drawer (pinned top bar + scrollable body).
        if drawerId != nil {
            drawerOverlay.isHidden = false
            if wide {
                drawerLeadingConstraint?.isActive = false
                drawerWidthConstraint?.constant = min(440, max(340, view.bounds.width * 0.42))
                drawerWidthConstraint?.isActive = true
            } else {
                drawerWidthConstraint?.isActive = false
                drawerLeadingConstraint?.isActive = true
            }
            rebuildDrawer()
        } else {
            drawerOverlay.isHidden = true
        }
    }

    private func makeFullWidth(_ view: NSView) -> NSView {
        view.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-\(UUID().uuidString.prefix(6))")
        return view
    }

    private func panelViews(wide: Bool) -> [NSView] {
        var out: [NSView] = []
        if !notice.isEmpty { out.append(QueueUI.label(notice, color: AppTheme.secondaryText)) }
        if !model.error.isEmpty {
            out.append(QueueUI.label(model.error, color: AppTheme.secondaryText))
            return out
        }
        if !model.loaded { return out + [QueueUI.label("Loading the queue\u{2026}", color: AppTheme.secondaryText)] }

        if wide {
            out.append(makeFullWidth(wideHeaderBar()))
        }

        // The Mac has no sandbox yet: said wherever the queue is.
        if model.unsandboxed {
            let gap = QueueUI.label(Self.sandboxNotice, size: 11, color: AppTheme.warning)
            gap.identifier = NSUserInterfaceItemIdentifier("queueSandboxNotice")
            out.append(makeFullWidth(QueueUI.callout(gap, tone: AppTheme.warning)))
        }
        for e in model.errors { out.append(QueueUI.label(e, size: 11, color: AppTheme.error)) }
        if model.isEmpty {
            out.append(emptyState())
            return out
        }
        if !wide {
            out.append(makeFullWidth(runnerRow()))
            out.append(QueueDivider())
        }
        if !model.proposals.isEmpty {
            out.append(QueueUI.heading(model.proposals.count == 1 ? "Proposed plan" : "Proposed plans",
                                       tip: "Plans an agent proposed: nothing is added until you click Add."))
            for p in model.proposals { out.append(makeFullWidth(proposalCard(p, wide: wide))) }
        }
        let needs = (model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !needs.isEmpty {
            out.append(QueueUI.heading("Needs you"))
            if wide {
                let cards = needs.map { needsCard($0, wide: true) }
                let grid = QueueFlowView(views: cards, hSpacing: 12, vSpacing: 12, fixedItemWidth: 340)
                out.append(makeFullWidth(grid))
            } else {
                for c in needs { out.append(makeFullWidth(needsCard(c, wide: false))) }
            }
        }
        let tracks = (model.view["tracks"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !tracks.isEmpty {
            out.append(QueueUI.heading("Tracks", tip: "A track is a stack drawn as a line: a station per phase, in the order they run."))
            for (idx, t) in tracks.enumerated() {
                if wide && idx > 0 { out.append(QueueDivider()) }
                out.append(makeFullWidth(wide ? wideTrackView(t) : trackView(t)))
            }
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
        if wide && (!tracks.isEmpty || !loose.isEmpty) {
            out.append(makeFullWidth(trackLegend()))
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

    private func wideHeaderBar() -> NSView {
        let title = QueueUI.label("Queue", size: 20, weight: .semibold, color: AppTheme.primaryText, wraps: false)
        var subText = model.repoName
        if !model.defaultBranch.isEmpty { subText += subText.isEmpty ? model.defaultBranch : " · \(model.defaultBranch)" }
        let sub = QueueUI.label(subText, size: 13, color: AppTheme.secondaryText, wraps: false)
        let left = QueueUI.hstack([title, sub], spacing: 10)
        left.alignment = .firstBaseline

        let on = model.runnerOn
        let busy = model.status["busy"]?.intValue ?? 0
        let maxRun = model.status["max_running"]?.intValue ?? 0
        let startable = model.counts["startable"]?.intValue ?? 0
        var runInfo = on ? "\(busy) running · max \(maxRun)" : "Runner off"
        if !on && startable > 0 { runInfo = "Runner paused · \(startable) ready" }

        var rightItems: [NSView] = [
            QueueActionButton(on ? "Pause runner" : "Start runner", primary: !on) { [weak self] in self?.toggleRunner() },
            QueueUI.label(runInfo, size: 12, color: AppTheme.secondaryText, wraps: false),
            QueueActionButton("Plan work with an agent") { [weak self] in self?.planWithAgent() },
            QueueActionButton("+ Add", primary: on) { [weak self] in self?.addItem() },
        ]
        if model.status["has_checks"]?.boolValue == false {
            rightItems.insert(QueueUI.label("No checks set up", size: 11, color: AppTheme.mutedText, wraps: false), at: 0)
        }
        let right = QueueUI.hstack(rightItems, spacing: 8)

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        left.translatesAutoresizingMaskIntoConstraints = false
        right.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(left)
        row.addSubview(right)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            left.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            right.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            left.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -12),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            left.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            left.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
            right.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            right.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
        ])
        return row
    }

    private func emptyState() -> NSView {
        QueueUI.vstack([
            QueueUI.label("Nothing queued yet.", weight: .semibold),
            QueueActionButton("Plan work with an agent", primary: true) { [weak self] in self?.planWithAgent() },
            QueueActionButton("+ Add item") { [weak self] in self?.addItem() },
            QueueUI.label("Or ask an agent in any pane to \u{201C}add it to my queue\u{201D}, or drop a .md into "
                + ".cortland/queue.", size: 11, color: AppTheme.secondaryText),
        ], spacing: 6)
    }

    private func runnerRow() -> NSView {
        let on = model.runnerOn
        let busy = model.status["busy"]?.intValue ?? 0
        let max = model.status["max_running"]?.intValue ?? 0
        var line = on ? "\(busy) running · up to \(max) at once" : "Runner off"
        let startable = model.counts["startable"]?.intValue ?? 0
        if !on && startable > 0 { line = "Runner paused · \(startable) ready" }
        let why = model.status["why"]?.stringValue ?? model.status["paused_why"]?.stringValue ?? ""

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let topBtns = QueueUI.hstack([
            QueueActionButton(on ? "Pause runner" : "Start runner", primary: !on) { [weak self] in self?.toggleRunner() },
            spacer,
            QueueActionButton("+ Add") { [weak self] in self?.addItem() },
        ], spacing: 6)

        let planBtn = QueueActionButton("Plan work with an agent") { [weak self] in self?.planWithAgent() }

        let statusDot = QueueDotView(dot: "filled", role: on ? "running" : "draft", size: 7)
        let statusRow = QueueUI.hstack([
            statusDot,
            QueueUI.label(line, size: 11, color: AppTheme.secondaryText, wraps: false),
        ], spacing: 6)

        var views: [NSView] = [topBtns, planBtn, statusRow]
        if !why.isEmpty { views.append(QueueUI.label(why, size: 11, color: AppTheme.secondaryText)) }
        if model.status["has_checks"]?.boolValue == false {
            views.append(QueueUI.label("No checks set up", size: 11, color: AppTheme.mutedText))
        }
        let stack = QueueUI.vstack(views, spacing: 8)
        topBtns.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    // MARK: - Proposed plans

    /// `"claude --model opus"` → `"opus"`; `"agy --model gemini-4-neon-medium -i"` → `"gemini-4-neon-medium"`.
    func shortCommand(_ cmd: String) -> String {
        let w = cmd.split(whereSeparator: \.isWhitespace).map(String.init)
        for i in 0..<max(0, w.count - 1) where w[i] == "--model" || w[i] == "-m" { return w[i + 1] }
        guard let first = w.first else { return "" }
        return (first as NSString).lastPathComponent
    }

    func isListedCommand(_ cmd: String, in p: Object) -> Bool {
        if cmd.isEmpty { return true }
        if cmd == (p["default_worker"]?.stringValue ?? "") || cmd == (p["default_reviewer"]?.stringValue ?? "") { return true }
        if (p["choices"]?.arrayValue ?? []).compactMap(\.stringValue).contains(cmd) { return true }
        let auto = p["auto_reviewer"]?.objectValue ?? [:]
        return auto.values.compactMap(\.stringValue).contains(cmd)
    }

    func shownCommand(_ cmd: String, in p: Object) -> String {
        isListedCommand(cmd, in: p) ? shortCommand(cmd) : cmd
    }

    private func ensureProposalState(_ p: Object) -> ProposalState {
        let id = p["id"]?.stringValue ?? ""
        let phases = (p["phases"]?.arrayValue ?? []).compactMap(\.objectValue)
        if var existing = proposalStates[id] {
            if existing.workers.count != phases.count {
                existing.workers = phases.map {
                    let s = $0["suggested"]?.objectValue?["worker"]?.stringValue ?? ""
                    return (!s.isEmpty && isListedCommand(s, in: p)) ? s : ""
                }
            }
            if existing.reviewers.count != phases.count {
                existing.reviewers = phases.map {
                    let s = $0["suggested"]?.objectValue?["review_by"]?.stringValue ?? ""
                    return (!s.isEmpty && isListedCommand(s, in: p)) ? s : ""
                }
            }
            proposalStates[id] = existing
            return existing
        }
        let mode = p["hands_off"]?.stringValue ?? "check"
        let modes = (p["modes"]?.arrayValue ?? []).compactMap(\.objectValue)
        let modeReview = modes.first(where: { $0["key"]?.stringValue == mode })?["review"]?.stringValue
        let review = modeReview ?? p["default_review"]?.stringValue ?? "suggest"
        let workers = phases.map {
            let s = $0["suggested"]?.objectValue?["worker"]?.stringValue ?? ""
            return (!s.isEmpty && isListedCommand(s, in: p)) ? s : ""
        }
        let reviewers = phases.map {
            let s = $0["suggested"]?.objectValue?["review_by"]?.stringValue ?? ""
            return (!s.isEmpty && isListedCommand(s, in: p)) ? s : ""
        }
        let state = ProposalState(mode: mode, review: review, sandbox: !model.unsandboxed, workers: workers, reviewers: reviewers)
        proposalStates[id] = state
        return state
    }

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

    private func chipOptions(for p: Object, suggested: String?, defaultLabel: String) -> [(value: String, text: String, tip: String?, unlisted: Bool)] {
        var out: [(String, String, String?, Bool)] = [("", defaultLabel, nil, false)]
        for c in (p["choices"]?.arrayValue ?? []).compactMap(\.stringValue) {
            out.append((c, shortCommand(c), c, false))
        }
        if let s = suggested, !s.isEmpty, !out.contains(where: { $0.0 == s }) {
            out.append((s, s, "Not one of Cortland's choices. Runs exactly: \(s)", true))
        }
        return out
    }

    private func effectiveWorker(_ p: Object, state: ProposalState, phaseIndex: Int) -> String {
        let w = phaseIndex < state.workers.count ? state.workers[phaseIndex] : ""
        return w.isEmpty ? (p["default_worker"]?.stringValue ?? "claude") : w
    }

    private func effectiveReviewer(_ p: Object, state: ProposalState, phaseIndex: Int) -> String {
        if state.review == "off" { return "" }
        let r = phaseIndex < state.reviewers.count ? state.reviewers[phaseIndex] : ""
        if !r.isEmpty { return r }
        let auto = p["auto_reviewer"]?.objectValue ?? [:]
        let w = effectiveWorker(p, state: state, phaseIndex: phaseIndex)
        return auto[w]?.stringValue ?? p["default_reviewer"]?.stringValue ?? ""
    }

    private func proposalCard(_ p: Object, wide: Bool) -> NSView {
        let id = p["id"]?.stringValue ?? ""
        let state = ensureProposalState(p)
        let phases = (p["phases"]?.arrayValue ?? []).compactMap(\.objectValue)
        let modes = (p["modes"]?.arrayValue ?? []).compactMap(\.objectValue)
        let paneOpen = p["pane_open"]?.boolValue == true

        var views: [NSView] = []

        // Top eyebrow: • Proposed plan · N phases · from #089
        let dot = QueueDotView(dot: "filled", role: "review", size: 8)
        let phaseCountText = phases.count == 1 ? "1 item" : "\(phases.count) phases"
        let fromText = paneOpen ? "from \(p["pane_label"]?.stringValue ?? "an agent")" : "its agent's pane is closed"
        let eyebrow = NSMutableAttributedString(string: "Proposed plan", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: AppTheme.accent,
        ])
        eyebrow.append(NSAttributedString(string: " · \(phaseCountText) · \(fromText)", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: AppTheme.secondaryText,
        ]))
        let eyebrowLabel = NSTextField(labelWithAttributedString: eyebrow)
        eyebrowLabel.lineBreakMode = .byTruncatingTail
        eyebrowLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        views.append(QueueUI.hstack([dot, eyebrowLabel], spacing: 6))

        // Title + subtitle + intro.
        views.append(QueueUI.label(p["title"]?.stringValue ?? id, size: wide ? 18 : 15, weight: .semibold))
        views.append(QueueUI.label("Nothing is queued until you click Add. Choose who works and who reviews each phase, and how hands-off it runs.",
                                   size: 12, color: AppTheme.secondaryText))
        if let intro = p["intro"]?.stringValue, !intro.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            views.append(QueueUI.label(intro.trimmingCharacters(in: .whitespacesAndNewlines), size: 12.5, color: AppTheme.primaryText))
        }

        // Track diagram preview of phases.
        if !phases.isEmpty {
            let stationViews: [NSView] = phases.enumerated().map { idx, ph in
                let w = shownCommand(effectiveWorker(p, state: state, phaseIndex: idx), in: p)
                let rev = effectiveReviewer(p, state: state, phaseIndex: idx)
                let status = state.review == "off" ? "\(w) · no review"
                    : (rev.isEmpty ? w : "\(w) · reviewed by \(shownCommand(rev, in: p))")
                let stView = QueueMetroStationView(
                    dot: state.mode == "overnight" ? "ring" : "dashed",
                    role: state.mode == "overnight" ? "waiting" : "draft",
                    label: ph["label"]?.stringValue ?? "\(idx + 1)",
                    status: status,
                    showConnector: idx < phases.count - 1,
                    connectorDone: false,
                    fixes: []
                )
                return stView
            }
            let trackGrid = QueueFlowView(views: stationViews, hSpacing: 12, vSpacing: 10, fixedItemWidth: wide ? 195 : 210)
            views.append(makeFullWidth(trackGrid))
        }

        // How hands-off chips + live detail.
        views.append(QueueUI.label("How hands-off", size: 12, weight: .semibold, color: AppTheme.secondaryText, wraps: false))
        let modeChips = modes.map { m -> NSView in
            let key = m["key"]?.stringValue ?? ""
            let label = m["label"]?.stringValue ?? key
            return QueuePillButton(label, selected: state.mode == key, tip: m["detail"]?.stringValue) { [weak self] in
                guard let self else { return }
                var s = self.ensureProposalState(p)
                s.mode = key
                if let r = m["review"]?.stringValue, !r.isEmpty { s.review = r }
                self.proposalStates[id] = s
                self.rebuild()
            }
        }
        views.append(makeFullWidth(QueueFlowView(views: modeChips, hSpacing: 6, vSpacing: 6)))
        if let detail = modes.first(where: { $0["key"]?.stringValue == state.mode })?["detail"]?.stringValue, !detail.isEmpty {
            views.append(QueueUI.label(detail, size: 12, color: AppTheme.secondaryText))
        }

        // Review + Sandbox pickers.
        let reviewOpts: [(String, String, String)] = [
            ("suggest", "suggest", "The reviewer's verdict is drafted for you"),
            ("send_back", "send back", "It may send work back by itself; accepting stays yours"),
            ("accept", "accept", "It may also accept (never merges)"),
            ("off", "off", "No agent review"),
        ]
        let reviewChips = reviewOpts.map { val, text, tip -> NSView in
            QueuePillButton(text, selected: state.review == val, tip: tip) { [weak self] in
                guard let self else { return }
                var s = self.ensureProposalState(p)
                s.review = val
                self.proposalStates[id] = s
                self.rebuild()
            }
        }
        let reviewCol = QueueUI.vstack([
            QueueUI.label("Review", size: 12, weight: .semibold, color: AppTheme.secondaryText, wraps: false),
            QueueFlowView(views: reviewChips, hSpacing: 6, vSpacing: 6),
        ], spacing: 6)

        if !model.unsandboxed {
            let suggestedNoSandbox = phases.contains { $0["suggested"]?.objectValue?["sandbox"]?.boolValue == false }
            let sandboxChips: [NSView] = [
                QueuePillButton("on", selected: state.sandbox, tip: "Workers write only their worktree") { [weak self] in
                    guard let self else { return }
                    var s = self.ensureProposalState(p)
                    s.sandbox = true
                    self.proposalStates[id] = s
                    self.rebuild()
                },
                QueuePillButton("off", selected: !state.sandbox, fromAgent: suggestedNoSandbox, tip: "Workers run with your full access") { [weak self] in
                    guard let self else { return }
                    var s = self.ensureProposalState(p)
                    s.sandbox = false
                    self.proposalStates[id] = s
                    self.rebuild()
                },
            ]
            let sandboxCol = QueueUI.vstack([
                QueueUI.label("Sandbox", size: 12, weight: .semibold, color: AppTheme.secondaryText, wraps: false),
                QueueFlowView(views: sandboxChips, hSpacing: 6, vSpacing: 6),
            ], spacing: 6)
            views.append(makeFullWidth(twoColumnOrStacked(left: reviewCol, right: sandboxCol, wide: wide)))
        } else {
            views.append(makeFullWidth(reviewCol))
        }

        // Per-phase specs, done-when, paths, worker & reviewer chips.
        for (idx, ph) in phases.enumerated() {
            views.append(QueueDivider())
            let sug = ph["suggested"]?.objectValue ?? [:]
            views.append(QueueUI.label(ph["label"]?.stringValue ?? "Phase \(idx + 1)", size: 14, weight: .semibold))
            if let body = ph["body"]?.stringValue, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                views.append(QueueUI.label(body.trimmingCharacters(in: .whitespacesAndNewlines), size: 12.5, color: AppTheme.primaryText))
            }
            let rawDone = ph["done_when"]?.stringValue ?? ""
            if !rawDone.isEmpty {
                let doneText = rawDone == "verify" ? "the checks pass and the work is committed" : rawDone
                let attr = NSMutableAttributedString(string: "Done when: ", attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: AppTheme.primaryText,
                ])
                attr.append(NSAttributedString(string: doneText, attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: AppTheme.secondaryText,
                ]))
                let f = NSTextField(wrappingLabelWithString: "")
                f.attributedStringValue = attr
                f.isSelectable = true
                f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                views.append(f)
            }
            let paths = (ph["paths"]?.arrayValue ?? []).compactMap(\.stringValue)
            if !paths.isEmpty {
                let attr = NSMutableAttributedString(string: "Plans to change: ", attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: AppTheme.primaryText,
                ])
                attr.append(NSAttributedString(string: paths.joined(separator: ", "), attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: AppTheme.secondaryText,
                ]))
                let f = NSTextField(wrappingLabelWithString: "")
                f.attributedStringValue = attr
                f.isSelectable = true
                f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                views.append(f)
            }
            if ph["after_mode"]?.stringValue == "merged" {
                views.append(QueueUI.label("Starts once what it's after is merged, whichever hands-off mode you choose.",
                                           size: 12, color: AppTheme.secondaryText))
            }

            // Worker picker for this phase.
            let sugWorker = sug["worker"]?.stringValue
            let curWorker = idx < state.workers.count ? state.workers[idx] : ""
            let defWorkerLabel = "default (\(shortCommand(p["default_worker"]?.stringValue ?? "claude")))"
            let wOpts = chipOptions(for: p, suggested: sugWorker, defaultLabel: defWorkerLabel)
            let wChips = wOpts.map { opt -> NSView in
                QueuePillButton(
                    opt.text,
                    selected: curWorker == opt.value,
                    fromAgent: sugWorker != nil && !sugWorker!.isEmpty && opt.value == sugWorker,
                    unlisted: opt.unlisted,
                    tip: opt.tip
                ) { [weak self] in
                    guard let self else { return }
                    var s = self.ensureProposalState(p)
                    if idx < s.workers.count { s.workers[idx] = opt.value }
                    self.proposalStates[id] = s
                    self.rebuild()
                }
            }
            let wTitle = pickerHeader("Worker", suggestedMatched: !curWorker.isEmpty && curWorker == sugWorker)
            let workerCol = QueueUI.vstack([wTitle, QueueFlowView(views: wChips, hSpacing: 6, vSpacing: 6)], spacing: 6)

            // Reviewer picker for this phase.
            let sugRev = sug["review_by"]?.stringValue
            let curRev = idx < state.reviewers.count ? state.reviewers[idx] : ""
            let autoMap = p["auto_reviewer"]?.objectValue ?? [:]
            let autoRevCmd = autoMap[effectiveWorker(p, state: state, phaseIndex: idx)]?.stringValue
                ?? p["default_reviewer"]?.stringValue ?? ""
            let defRevLabel = autoRevCmd.isEmpty ? "auto" : "auto (\(shortCommand(autoRevCmd)))"
            let rOpts = chipOptions(for: p, suggested: sugRev, defaultLabel: defRevLabel)
            let rChips = rOpts.map { opt -> NSView in
                QueuePillButton(
                    opt.text,
                    selected: curRev == opt.value,
                    fromAgent: sugRev != nil && !sugRev!.isEmpty && opt.value == sugRev,
                    unlisted: opt.unlisted,
                    tip: opt.tip
                ) { [weak self] in
                    guard let self else { return }
                    var s = self.ensureProposalState(p)
                    if idx < s.reviewers.count { s.reviewers[idx] = opt.value }
                    self.proposalStates[id] = s
                    self.rebuild()
                }
            }
            let rTitle = pickerHeader("Reviewer", suggestedMatched: !curRev.isEmpty && curRev == sugRev)
            let reviewerCol = QueueUI.vstack([rTitle, QueueFlowView(views: rChips, hSpacing: 6, vSpacing: 6)], spacing: 6)
            reviewerCol.alphaValue = state.review == "off" ? 0.45 : 1.0

            views.append(makeFullWidth(twoColumnOrStacked(left: workerCol, right: reviewerCol, wide: wide)))
        }

        // Bottom actions.
        let addTitle = state.mode == "overnight" ? "Add and mark ready" : "Add to queue"
        let change = QueueActionButton("Change\u{2026}") { [weak self] in self?.changeProposal(id) }
        change.isEnabled = paneOpen
        if !paneOpen { change.toolTip = "The pane that proposed it is closed" }
        let discard = QueueActionButton("Discard", danger: true) { [weak self] in self?.discardProposal(id) }
        views.append(makeFullWidth(QueueUI.buttons([
            QueueActionButton(addTitle, primary: true) { [weak self] in self?.addProposal(id) },
            change,
            discard,
        ])))

        let stack = QueueUI.vstack(views, spacing: wide ? 12 : 9)
        for sub in views {
            if sub is QueueDivider || sub is QueueFlowView || sub.identifier?.rawValue.hasPrefix("queueFullWidth") == true {
                sub.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        return QueueUI.card(stack, tone: AppTheme.accent, padding: wide ? 18 : 12, cornerRadius: 12)
    }

    private func pickerHeader(_ name: String, suggestedMatched: Bool) -> NSTextField {
        let attr = NSMutableAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: AppTheme.secondaryText,
        ])
        if suggestedMatched {
            attr.append(NSAttributedString(string: "  \u{2726} suggested by the agent", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: AppTheme.accent,
            ]))
        }
        let f = NSTextField(labelWithAttributedString: attr)
        f.lineBreakMode = .byTruncatingTail
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return f
    }

    private func twoColumnOrStacked(left: NSView, right: NSView, wide: Bool) -> NSView {
        if !wide {
            let s = QueueUI.vstack([left, right], spacing: 8)
            left.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
            right.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
            return s
        }
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        left.translatesAutoresizingMaskIntoConstraints = false
        right.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(left)
        container.addSubview(right)
        NSLayoutConstraint.activate([
            left.topAnchor.constraint(equalTo: container.topAnchor),
            left.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            left.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),

            right.topAnchor.constraint(equalTo: container.topAnchor),
            right.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 18),
            right.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            right.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),

            left.widthAnchor.constraint(equalTo: right.widthAnchor),
        ])
        return container
    }

    /// The worker the preview preselects: what the plan suggests when it's
    /// one of Cortland's choices, else [queue]'s ("").
    func preselectedWorker(_ p: Object) -> String {
        let choices = Set((p["choices"]?.arrayValue ?? []).compactMap(\.stringValue) + [p["default_worker"]?.stringValue ?? ""])
        let suggested = (p["phases"]?.arrayValue ?? []).compactMap { $0.objectValue?["suggested"]?.objectValue?["worker"]?.stringValue }
        if let s = suggested.first, suggested.allSatisfy({ $0 == s }), choices.contains(s) { return s }
        return ""
    }

    /// The request Add sends: mode, review, sandbox, and per-phase worker & reviewer.
    func proposalAddRequest(_ id: String) -> [String: Any] {
        let p = model.proposals.first { $0["id"]?.stringValue == id } ?? [:]
        let state = ensureProposalState(p)
        var r: [String: Any] = [
            "action": "queue_proposal_add",
            "id": id,
            "mode": state.mode,
            "review": state.review,
            "sandbox": state.sandbox,
        ]
        if !state.workers.isEmpty {
            r["phases"] = state.workers.indices.map { i in
                ["worker": state.workers[i], "review_by": i < state.reviewers.count ? state.reviewers[i] : ""]
            }
        }
        return r
    }

    func addProposal(_ id: String) {
        model.request(proposalAddRequest(id)) { [weak self] ok, res, error in
            guard let self else { return }
            if ok {
                self.proposalStates.removeValue(forKey: id)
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
            if ok { self?.proposalStates.removeValue(forKey: id) } else { self?.say(error, true) }
        }
    }

    // MARK: - Needs you

    /// Target item id when clicking a Needs-you card (for stack_ready / stack_held,
    /// the latest phase in `ready.phases` / `held.phases`, or the card's own id for a loose item).
    func needsCardTargetId(_ c: Object) -> String {
        let role = c["role"]?.stringValue ?? ""
        if role == "stack_ready" || role == "stack_held" {
            if let phases = c[role == "stack_ready" ? "ready" : "held"]?.objectValue?["phases"]?.arrayValue,
               let last = phases.last?.objectValue?["id"]?.stringValue, !last.isEmpty {
                return last
            }
        }
        return c["id"]?.stringValue ?? ""
    }

    private func needsCard(_ c: Object, wide: Bool) -> NSView {
        let role = c["role"]?.stringValue ?? ""
        let targetId = needsCardTargetId(c)
        let roleColor = QueueDotView.color(role: role)

        let dot = QueueDotView(dot: "filled", role: role, size: 7)
        let kindText = c["kind"]?.stringValue ?? ""
        let whereText = c["where"]?.stringValue ?? ""
        let headerAttr = NSMutableAttributedString(string: kindText, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: roleColor,
        ])
        if !whereText.isEmpty {
            headerAttr.append(NSAttributedString(string: " · \(whereText)", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5),
                .foregroundColor: AppTheme.secondaryText,
            ]))
        }
        let headerLabel = NSTextField(labelWithAttributedString: headerAttr)
        headerLabel.lineBreakMode = .byTruncatingTail
        headerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var views: [NSView] = [QueueUI.hstack([dot, headerLabel], spacing: 6)]

        let title = c["label"]?.stringValue ?? c["title"]?.stringValue ?? targetId
        let titleButton = QueueActionButton(title) { [weak self] in
            if !targetId.isEmpty { self?.openDrawer(targetId) }
        }
        titleButton.isBordered = false
        titleButton.alignment = .left
        titleButton.font = NSFont.systemFont(ofSize: wide ? 14 : 13, weight: .semibold)
        views.append(titleButton)

        var meta = c["meta"]?.stringValue ?? ""
        let next = c["next"]?.objectValue ?? [:]
        let headline = next["headline"]?.stringValue ?? ""
        let running = next["tone"]?.stringValue == "run" && !headline.isEmpty
        // Work under way (CI running) gets its own row, after the rest of the meta line.
        if running && meta.hasSuffix(" · \(headline)") { meta.removeLast(headline.count + 3) }
        if !meta.isEmpty { views.append(QueueUI.label(meta, size: 11.5, color: AppTheme.secondaryText)) }
        if running {
            let color = QueueDotView.color(role: "running")
            views.append(QueueUI.hstack([
                QueueDotView(dot: "filled", role: "running", size: 8, pulses: true),
                QueueUI.label(headline, size: 11.5, weight: .medium, color: color, wraps: false),
            ], spacing: 5))
        }
        if let s = c["signoff"]?.stringValue, !s.isEmpty {
            let verdict = c["verdict"]?.stringValue ?? ""
            let approved = verdict == "accept" || verdict == "approve"
            let calloutTone: NSColor = approved ? AppTheme.success : AppTheme.warning
            let heading = QueueUI.label(approved ? "\u{2713} Agent approved it" : "Reviewer note",
                                        size: 12, weight: .semibold, color: calloutTone, wraps: false)
            let body = QueueUI.label(s, size: 12, color: AppTheme.primaryText)
            views.append(makeFullWidth(QueueUI.callout(QueueUI.vstack([heading, body], spacing: 4), tone: calloutTone)))
        }
        if let w = c["weakened"]?.stringValue, !w.isEmpty {
            views.append(QueueUI.label("\u{26A0} \(w)", size: 12, color: AppTheme.warning))
        }
        if let n = c["lead_note"]?.stringValue, !n.isEmpty {
            views.append(QueueUI.label("Lead: \(n)", size: 12))
        }
        let actions = needsActions(c)
        if !actions.isEmpty {
            views.append(makeFullWidth(QueueUI.buttons(actions)))
        }
        if role == "stack_held" {
            for d in (c["drafts"]?.arrayValue ?? []).compactMap(\.objectValue) {
                let did = d["id"]?.stringValue ?? ""
                views.append(QueueUI.label("\(did) · \(d["fix_label"]?.stringValue ?? "") · \(d["timing"]?.stringValue ?? "")", size: 12))
                views.append(QueueUI.hstack([
                    QueueActionButton("Mark ready") { [weak self] in self?.act("queue_ready", did) },
                    QueueActionButton("Drop") { [weak self] in self?.act("queue_drop", did) },
                ]))
            }
        }
        let stack = QueueUI.vstack(views, spacing: 8)
        for sub in views where sub.identifier?.rawValue.hasPrefix("queueFullWidth") == true {
            sub.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return QueueUI.card(stack, tone: role == "blocked" || role == "stale" ? AppTheme.warning : nil, padding: wide ? 14 : 10, cornerRadius: 12)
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
            if let branch = ready["branch"]?.stringValue, !branch.isEmpty {
                out.append(QueueActionButton("Copy branch") { [weak self] in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(branch, forType: .string)
                    self?.say("Copied \(branch)", false)
                })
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
            if c["checks_explain"]?.objectValue?["recheck"]?.objectValue?["safe"]?.boolValue == true {
                out.append(QueueActionButton("Recheck") { [weak self] in self?.act("queue_recheck", id) })
            }
            if let wt = c["worktree"]?.stringValue, !wt.isEmpty {
                let base = c["base"]?.stringValue ?? ""
                out.append(QueueActionButton("Open diff") { [weak self] in self?.delegate?.queuePanel(openDiff: wt, base: base) })
            }
            if !(c["reviewer"]?.stringValue ?? "").isEmpty && (c["verdict"]?.stringValue ?? "").isEmpty {
                out.append(QueueActionButton("Decide") { [weak self] in self?.act("queue_decide", id) })
            }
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

    /// Wide two-column metro-line track view (Linux screenshot layout).
    private func wideTrackView(_ t: Object) -> NSView {
        let sid = t["stack"]?.stringValue ?? ""
        let title = t["title"]?.stringValue ?? sid
        let done = t["done"]?.intValue ?? 0, total = t["total"]?.intValue ?? 0
        var subParts = ["\(done) of \(total) phases done"]
        let fixes = t["fixes_total"]?.intValue ?? 0
        if fixes > 0 { subParts.append("\(t["fixes_done"]?.intValue ?? 0) of \(fixes) fixes done") }
        let worker = t["worker"]?.stringValue ?? ""
        if !worker.isEmpty { subParts.append(shortCommand(worker)) }

        let progress = QueueProgressBar(progress: t["progress"]?.doubleValue ?? 0)
        var leftItems: [NSView] = [
            QueueUI.label(title, size: 13.5, weight: .semibold, wraps: true),
            QueueUI.label(subParts.joined(separator: " · "), size: 11.5, color: AppTheme.secondaryText, wraps: true),
            progress,
        ]
        let stations = (t["stations"]?.arrayValue ?? []).compactMap(\.objectValue)
        let hasDraft = stations.contains { $0["state"]?.stringValue == "draft" }
        var leftButtons: [NSView] = []
        if hasDraft {
            leftButtons.append(QueueActionButton("Mark track ready") { [weak self] in self?.act("queue_ready", sid) })
        }
        if !model.stackWorkerPanes(sid).isEmpty {
            let openTab = QueueActionButton("Open tab") { [weak self] in self?.openStackTab(sid, title: title) }
            openTab.toolTip = "This stack's workers together in one tab, \u{201C}Queue · \(title)\u{201D}"
            leftButtons.append(openTab)
        }
        if !leftButtons.isEmpty {
            leftItems.append(QueueUI.buttons(leftButtons))
        }
        let leftCol = QueueUI.vstack(leftItems, spacing: 6)
        leftCol.translatesAutoresizingMaskIntoConstraints = false
        progress.widthAnchor.constraint(equalTo: leftCol.widthAnchor).isActive = true

        let stationViews: [NSView] = stations.enumerated().map { idx, s in
            let sid2 = s["id"]?.stringValue ?? ""
            let fixTuples = (s["fixes"]?.arrayValue ?? []).compactMap(\.objectValue).map { f in
                let fid = f["id"]?.stringValue ?? ""
                return (
                    dot: f["dot"]?.stringValue ?? "ring",
                    role: f["role"]?.stringValue ?? "",
                    label: f["label"]?.stringValue ?? fid,
                    status: f["timing"]?.stringValue ?? f["status"]?.stringValue ?? "",
                    onClick: { [weak self] in self?.openDrawer(fid) } as (() -> Void)?
                )
            }
            var actionBtn: NSView?
            if s["state"]?.stringValue == "draft" {
                actionBtn = QueueActionButton("Mark ready") { [weak self] in self?.act("queue_ready", sid2) }
            } else if s["state"]?.stringValue == "ready" && s["unready"]?.boolValue == true {
                actionBtn = QueueActionButton("Move to draft") { [weak self] in self?.act("queue_unready", sid2) }
            }
            return QueueMetroStationView(
                dot: s["dot"]?.stringValue ?? "ring",
                role: s["role"]?.stringValue ?? "",
                label: s["label"]?.stringValue ?? sid2,
                status: s["timing"]?.stringValue ?? s["status"]?.stringValue ?? "",
                showConnector: idx < stations.count - 1,
                connectorDone: s["role"]?.stringValue == "done",
                fixes: fixTuples,
                actionButton: actionBtn,
                onClick: { [weak self] in self?.openDrawer(sid2) }
            )
        }

        let rightFlow = QueueFlowView(views: stationViews, hSpacing: 14, vSpacing: 16, fixedItemWidth: 190)

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(leftCol)
        row.addSubview(rightFlow)
        NSLayoutConstraint.activate([
            leftCol.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            leftCol.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            leftCol.widthAnchor.constraint(equalToConstant: 210),
            leftCol.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -4),

            rightFlow.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            rightFlow.leadingAnchor.constraint(equalTo: leftCol.trailingAnchor, constant: 20),
            rightFlow.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            rightFlow.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -4),
        ])
        return row
    }

    /// Compact narrow-sidebar track view: collapsed by default (▸ title,
    /// connected mini-dots, done/total, and Mark ready / Open tab) so the
    /// sidebar stays scannable, expanding phase rows on click.
    private func trackView(_ t: Object) -> NSView {
        let sid = t["stack"]?.stringValue ?? ""
        let title = t["title"]?.stringValue ?? sid
        let done = t["done"]?.intValue ?? 0, total = t["total"]?.intValue ?? 0
        var count = "\(done)/\(total)"
        let fixes = t["fixes_total"]?.intValue ?? 0
        if fixes > 0 { count += " · \(t["fixes_done"]?.intValue ?? 0)/\(fixes) fixes" }
        let expanded = expandedTracks.contains(sid)
        let stations = (t["stations"]?.arrayValue ?? []).compactMap(\.objectValue)
        let hasDraft = stations.contains { $0["state"]?.stringValue == "draft" }
        let hasWorkers = !model.stackWorkerPanes(sid).isEmpty

        let titleText = "\(expanded ? "\u{25BE}" : "\u{25B8}") \(title)"
        let toggle = QueueActionButton(titleText) { [weak self] in
            guard let self else { return }
            if self.expandedTracks.contains(sid) { self.expandedTracks.remove(sid) } else { self.expandedTracks.insert(sid) }
            self.rebuild()
        }
        toggle.isBordered = false
        toggle.alignment = .left
        toggle.attributedTitle = NSAttributedString(string: titleText, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: AppTheme.primaryText,
        ])
        toggle.lineBreakMode = .byTruncatingTail
        toggle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var dotItems: [NSView] = []
        var rows: [NSView] = []
        for (idx, s) in stations.enumerated() {
            let sid2 = s["id"]?.stringValue ?? ""
            let dot = QueueDotView(dot: s["dot"]?.stringValue ?? "ring", role: s["role"]?.stringValue ?? "", size: 9)
            dot.toolTip = "\(s["label"]?.stringValue ?? "") · \(s["status"]?.stringValue ?? "")"
            dot.setAccessibilityLabel(dot.toolTip)
            dot.onClick = { [weak self] in self?.openDrawer(sid2) }
            dotItems.append(dot)
            if idx < stations.count - 1 {
                let seg = NSView()
                seg.wantsLayer = true
                seg.layer?.backgroundColor = (s["role"]?.stringValue == "done" ? AppTheme.success.withAlphaComponent(0.65) : AppTheme.border).cgColor
                seg.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    seg.widthAnchor.constraint(equalToConstant: 8),
                    seg.heightAnchor.constraint(equalToConstant: 1.5),
                ])
                dotItems.append(seg)
            }
            if expanded {
                rows.append(stationRow(s, depth: 0))
                for f in (s["fixes"]?.arrayValue ?? []).compactMap(\.objectValue) {
                    rows.append(stationRow(f, depth: f["depth"]?.intValue ?? 1))
                }
            }
        }
        let dotRow = QueueUI.hstack(dotItems, spacing: 2)
        dotRow.identifier = NSUserInterfaceItemIdentifier("queueTrackDots-\(sid)")

        var summaryRight: [NSView] = [QueueUI.label(count, size: 11, color: AppTheme.secondaryText, wraps: false)]
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        summaryRight.append(spacer)
        if hasDraft {
            summaryRight.append(QueueActionButton("Mark ready") { [weak self] in self?.act("queue_ready", sid) })
        }
        if hasWorkers {
            let openTab = QueueActionButton("Open tab") { [weak self] in self?.openStackTab(sid, title: title) }
            openTab.toolTip = "This stack's workers together in one tab, \u{201C}Queue · \(title)\u{201D}"
            summaryRight.append(openTab)
        }
        let metaRow = QueueUI.hstack([dotRow] + summaryRight, spacing: 6)
        return QueueUI.vstack([toggle, metaRow] + rows, spacing: 4)
    }

    private func trackLegend() -> NSView {
        let items: [(String, String, String)] = [
            ("filled", "done", "done"),
            ("halo", "review", "review"),
            ("halo", "blocked", "blocked"),
            ("filled", "running", "running"),
            ("ring", "waiting", "ready / waiting"),
            ("dashed", "draft", "draft"),
        ]
        let chips: [NSView] = items.map { dot, role, name in
            QueueUI.hstack([
                QueueDotView(dot: dot, role: role, size: 9),
                QueueUI.label(name, size: 11, color: AppTheme.secondaryText, wraps: false),
            ], spacing: 5)
        }
        return QueueFlowView(views: chips, hSpacing: 14, vSpacing: 6)
    }

    private func stationRow(_ s: Object, depth: Int) -> NSView {
        let id = s["id"]?.stringValue ?? ""
        let dot = QueueDotView(dot: s["dot"]?.stringValue ?? "ring", role: s["role"]?.stringValue ?? "", size: depth > 0 ? 8 : 10)
        let text = QueueUI.vstack([
            QueueUI.label(s["label"]?.stringValue ?? id, size: 12, wraps: false),
            QueueUI.label(s["timing"]?.stringValue ?? s["status"]?.stringValue ?? "", size: 11, color: AppTheme.secondaryText,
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
        var views: [NSView] = [QueueUI.label(line, size: 12, wraps: false)]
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

    // MARK: - The drawer (pinned header bar + scrollable body)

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

    private func rebuildDrawer() {
        let it = drawerItem ?? [:]
        let id = drawerId ?? ""

        // Pinned non-scrolling top bar: id · where, Edit spec (for Draft/Ready), and Back / Close.
        for sub in drawerTopBar.subviews { sub.removeFromSuperview() }
        let backBtn = QueueActionButton("\u{2190} Back") { [weak self] in self?.closeDrawer() }
        backBtn.identifier = NSUserInterfaceItemIdentifier("queueDrawerClose")
        let place = drawerStation(id)?["where"]?.stringValue ?? ""
        let idLabel = QueueUI.label(place.isEmpty ? id : "\(id) · \(place)", size: 11.5, weight: .semibold, color: AppTheme.secondaryText, wraps: false)
        var rightBtns: [NSView] = []
        let st = it["state"]?.stringValue ?? ""
        if !drawerReadOnly, (st == "draft" || st == "ready"), let file = it["file"]?.stringValue, !file.isEmpty {
            rightBtns.append(QueueActionButton("Edit spec") { [weak self] in self?.delegate?.queuePanel(openFile: file) })
        }
        let closeX = QueueActionButton("\u{2715}") { [weak self] in self?.closeDrawer() }
        closeX.toolTip = "Close (Esc)"
        rightBtns.append(closeX)

        let leftStack = QueueUI.hstack([backBtn, idLabel], spacing: 8)
        let rightStack = QueueUI.hstack(rightBtns, spacing: 6)
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        drawerTopBar.addSubview(leftStack)
        drawerTopBar.addSubview(rightStack)
        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: drawerTopBar.leadingAnchor, constant: 10),
            leftStack.centerYAnchor.constraint(equalTo: drawerTopBar.centerYAnchor),
            rightStack.trailingAnchor.constraint(equalTo: drawerTopBar.trailingAnchor, constant: -10),
            rightStack.centerYAnchor.constraint(equalTo: drawerTopBar.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8),
        ])

        // Scrollable drawer body.
        drawerContent.removeFromSuperview()
        let bodyViews = drawerBodyViews(it, id: id)
        drawerContent = QueueUI.vstack(bodyViews, spacing: 10)
        drawerContent.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 16, right: 14)
        drawerContent.translatesAutoresizingMaskIntoConstraints = false
        drawerDocument.addSubview(drawerContent)
        NSLayoutConstraint.activate([
            drawerContent.topAnchor.constraint(equalTo: drawerDocument.topAnchor),
            drawerContent.leadingAnchor.constraint(equalTo: drawerDocument.leadingAnchor),
            drawerContent.trailingAnchor.constraint(equalTo: drawerDocument.trailingAnchor),
            drawerContent.bottomAnchor.constraint(equalTo: drawerDocument.bottomAnchor),
        ])
        for sub in bodyViews where sub is QueueFlowView || sub.identifier?.rawValue.hasPrefix("queueFullWidth") == true {
            sub.widthAnchor.constraint(equalTo: drawerContent.widthAnchor, constant: -28).isActive = true
        }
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
        if let rpane = it["reviewer_pane"]?.stringValue, let uuid = UUID(uuidString: rpane) {
            out.append(("Go to reviewer", { [weak self] in self?.delegate?.queuePanel(goToPane: uuid) }))
        }
        return out
    }

    /// The item's station in the list (a track's, a past run's, a loose item's, or a fix under any).
    private func drawerStation(_ id: String) -> Object? {
        let runs = (model.view["tracks"]?.arrayValue ?? []) + (model.view["past"]?.arrayValue ?? [])
        let rows = runs.flatMap { $0.objectValue?["stations"]?.arrayValue ?? [] }
            + (model.view["loose"]?.arrayValue ?? [])
        let stations = rows.compactMap(\.objectValue).flatMap { [$0] + ($0["fixes"]?.arrayValue ?? []).compactMap(\.objectValue) }
        return stations.first { $0["id"]?.stringValue == id }
    }

    private func drawerBodyViews(_ it: Object, id: String) -> [NSView] {
        var views: [NSView] = []
        if !notice.isEmpty { views.append(QueueUI.label(notice, color: AppTheme.secondaryText)) }
        views.append(QueueUI.label(it["title"]?.stringValue ?? id, size: 15, weight: .semibold))
        func field(_ name: String, _ value: String) {
            guard !value.isEmpty else { return }
            views.append(QueueUI.label("\(name): \(value)", size: 11.5, color: AppTheme.secondaryText))
        }
        field("Id", id)
        field("Stack", it["stack"]?.stringValue ?? "")
        field("Status", drawerStation(id)?["status"]?.stringValue ?? it["state"]?.stringValue ?? "")
        let workerText = it["worker"]?.stringValue ?? ""
        field("Worker", workerText.isEmpty ? model.defaultWorker : workerText)
        let reviewerText = it["review_by"]?.stringValue ?? it["reviewer"]?.stringValue ?? ""
        field("Reviewer", reviewerText)
        field("Review", it["review"]?.stringValue ?? "")
        if !(it["weakened_tests"]?.stringValue ?? "").isEmpty { field("Allows", "weakened tests: an agent may accept them") }
        field("Branch", it["branch"]?.stringValue ?? "")
        field("Base", it["base"]?.stringValue ?? "")
        field("After", (it["after"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", "))
        field("Reason", it["reason"]?.stringValue ?? "")
        field("Accepted by", it["accepted_by"]?.stringValue ?? "")
        field("Finished", it["finished"]?.stringValue ?? "")
        field("PR", it["pr_url"]?.stringValue ?? "")
        let actions = drawerActions(it)
        let state = it["state"]?.stringValue ?? ""
        let canChangeLead = !drawerReadOnly && !state.isEmpty && state != "done" && state != "dropped"
        if !actions.isEmpty || canChangeLead {
            var btns: [NSView] = actions.map { QueueActionButton($0.title, onClick: $0.run) }
            if canChangeLead {
                let more = QueueActionButton("\u{22EF}") {}
                more.toolTip = "More actions (Change lead\u{2026})"
                more.onClick = { [weak self, weak more] in
                    guard let self, let more else { return }
                    self.showDrawerMoreMenu(for: it, id: id, anchor: more)
                }
                btns.append(more)
            }
            views.append(makeFullWidth(QueueUI.buttons(btns)))
        }
        if let q = it["question"]?.stringValue, !q.isEmpty {
            views.append(QueueUI.heading("Question"))
            views.append(QueueUI.label(q, size: 12))
        }
        let explain = it["checks_explain"]?.objectValue ?? [:]
        if !(it["checks"]?.stringValue ?? "").isEmpty || !explain.isEmpty {
            views.append(QueueUI.heading("Checks"))
            views.append(QueueUI.label(explain["headline"]?.stringValue ?? "Checks: \(it["checks"]?.stringValue ?? "")", size: 12))
            for c in (it["checks_results"]?.arrayValue ?? []).compactMap(\.objectValue) {
                views.append(QueueUI.label("\(c["name"]?.stringValue ?? "") · \(c["state"]?.stringValue ?? "")", size: 11,
                                           color: AppTheme.secondaryText))
            }
        }
        if let w = it["weakened_text"]?.stringValue, !w.isEmpty {
            views.append(QueueUI.heading("Tests"))
            views.append(QueueUI.label("\u{26A0} \(w)", size: 12, color: AppTheme.warning))
        }
        if let v = it["verdict_label"]?.stringValue, !v.isEmpty {
            views.append(QueueUI.heading("Reviewer"))
            let modelName = it["review_model"]?.stringValue ?? ""
            views.append(QueueUI.label("\(modelName.isEmpty ? "Agent" : modelName): \(v)", size: 12, weight: .semibold))
            if let t = it["verdict_text"]?.stringValue, !t.isEmpty { views.append(QueueUI.label(t, size: 12)) }
        }
        let answers = (it["answers"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !answers.isEmpty {
            views.append(QueueUI.heading("Answers"))
            for a in answers {
                views.append(QueueUI.label("\(a["by"]?.stringValue ?? "") (\(a["kind"]?.stringValue ?? "")): \(a["text"]?.stringValue ?? "")",
                                           size: 12))
            }
        }
        if let pane = it["pane"]?.stringValue, let uuid = UUID(uuidString: pane) {
            let warnings = RiskCenter.shared.warnings(paneID: uuid)
            if !warnings.isEmpty {
                views.append(QueueUI.heading("Risk warnings"))
                for w in warnings { views.append(QueueUI.label("\u{26A0} \(w.finding.message)", size: 11, color: AppTheme.warning)) }
            }
        }
        if let spec = it["spec"]?.stringValue, !spec.isEmpty {
            views.append(QueueUI.heading("Spec"))
            views.append(QueueUI.label(spec, size: 12))
        }
        if let report = it["report"]?.stringValue, !report.isEmpty {
            views.append(QueueUI.heading("Report"))
            views.append(QueueUI.label(report, size: 12))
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

    /// Shows the drawer's `⋯` overflow menu with a native submenu/picker for
    /// "Change lead…" populated from `queue_lead_panes`, matching Linux.
    private func showDrawerMoreMenu(for it: Object, id: String, anchor: NSView) {
        let currentLead = it["lead"]?.stringValue ?? ""
        let isStack = !(it["stack"]?.stringValue ?? "").isEmpty
        model.request(["action": "queue_lead_panes", "id": id]) { [weak self, weak anchor] ok, res, error in
            guard let self, let anchor, anchor.window != nil else { return }
            guard ok else { return self.say(error, true) }
            let panes = (res["panes"]?.arrayValue ?? []).compactMap(\.objectValue)
            let menu = NSMenu(title: "More")
            let leadMenu = NSMenu(title: "Change lead")
            let hint = NSMenuItem(
                title: isStack
                    ? "Lead of its stack: questions go to it first"
                    : "Lead: worker's questions go to it first",
                action: nil,
                keyEquivalent: ""
            )
            hint.isEnabled = false
            leadMenu.addItem(hint)
            leadMenu.addItem(.separator())

            if panes.isEmpty {
                let empty = NSMenuItem(title: "No other agent's pane is open", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                leadMenu.addItem(empty)
            } else {
                for p in panes {
                    let paneId = p["pane"]?.stringValue ?? ""
                    let label = p["label"]?.stringValue ?? paneId
                    let tab = p["tab"]?.stringValue ?? ""
                    let title = tab.isEmpty ? label : "\(label) · \(tab)"
                    let item = NSMenuItem(title: title, action: #selector(self.leadMenuItemPicked(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = [id, paneId, label]
                    if currentLead == paneId {
                        item.state = .on
                        item.isEnabled = false
                    }
                    leadMenu.addItem(item)
                }
            }
            leadMenu.addItem(.separator())
            let noneItem = NSMenuItem(title: "None · its questions come to you", action: #selector(self.leadMenuItemPicked(_:)), keyEquivalent: "")
            noneItem.target = self
            noneItem.representedObject = [id, "none", "None"]
            if currentLead.isEmpty || currentLead == "none" {
                noneItem.state = .on
                noneItem.isEnabled = false
            }
            leadMenu.addItem(noneItem)

            let changeLead = NSMenuItem(title: "Change lead", action: nil, keyEquivalent: "")
            changeLead.submenu = leadMenu
            menu.addItem(changeLead)

            let pt = NSPoint(x: 0, y: anchor.bounds.height + 2)
            menu.popUp(positioning: nil, at: pt, in: anchor)
        }
    }

    @objc private func leadMenuItemPicked(_ sender: NSMenuItem) {
        guard let parts = sender.representedObject as? [String], parts.count == 3 else { return }
        assignLead(parts[0], pane: parts[1], label: parts[2])
    }

    func assignLead(_ id: String, pane: String, label: String = "") {
        model.request(["action": "queue_set_lead", "id": id, "pane": pane]) { [weak self] ok, res, error in
            guard let self else { return }
            guard ok else { return self.say(error, true) }
            let target = res["stack"]?.stringValue ?? id
            let asked = (res["asked"]?.arrayValue ?? []).count
            if pane == "none" {
                self.say("\(target) has no lead now: its questions come to you.", false)
            } else {
                let who = label.isEmpty ? pane : label
                self.say(asked > 0 ? "\(who) now leads \(target), and has its waiting question." : "\(who) now leads \(target).", false)
            }
        }
    }

    func setLead(_ id: String) {
        guard let lead = askText("Set lead of \(id)", "A pane id or name (none for no lead).", ""), !lead.isEmpty else { return }
        assignLead(id, pane: lead)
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
