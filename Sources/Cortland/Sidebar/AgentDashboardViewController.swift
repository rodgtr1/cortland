import Cocoa
import CortlandTelemetryCore

protocol AgentDashboardDelegate: AnyObject {
    func agentDashboardTabs(_ dashboard: AgentDashboardViewController) -> [TabModel]
    func agentDashboard(_ dashboard: AgentDashboardViewController, didSelectTabAt index: Int)
    /// A task worker's line was clicked: focus its pane.
    func agentDashboard(_ dashboard: AgentDashboardViewController, didSelectPane paneID: UUID)
    /// A row's "N files changed" line was clicked: show `paneID`'s current
    /// turn in `repositoryPath`'s changes pane, scrolled to `focusedFilePath`
    /// when there is one.
    func agentDashboard(
        _ dashboard: AgentDashboardViewController,
        didRequestTurnChangesIn repositoryPath: String,
        followingPane paneID: UUID,
        focusedFilePath: String?
    )
}

/// Sidebar panel showing every tab's agent state with elapsed time.
/// Clicking a row jumps to that tab.
final class AgentDashboardViewController: NSViewController {
    weak var delegate: AgentDashboardDelegate?

    private var tableView: NSTableView!
    private var scrollView: NSScrollView!
    private var emptyLabel: NSTextField!
    /// Bottom roll-up summing cost and tokens across every tab this session; a
    /// thin divider plus one line. Hidden until a tab has billed a turn.
    private var footerContainer: NSView!
    private var footerDivider: NSView!
    private var footerLabel: NSTextField!
    // Set on the main actor; invalidated in the nonisolated deinit at end-of-life.
    nonisolated(unsafe) private var refreshTimer: Timer?

    /// The pending-approvals section above the agent list: a header plus one
    /// card per queued edit, keyed by approval id so queue changes add/remove
    /// cards without rebuilding the survivors (a rebuild would collapse an
    /// expanded diff mid-review).
    private var approvalsStack: NSStackView!
    private var approvalsHeader: NSTextField!
    private var approvalCards: [UUID: ApprovalCardView] = [:]

    /// Internal (not private) for unit tests.
    struct Row: Equatable {
        let tabIndex: Int
        let title: String
        let state: AgentState
        let since: Date
        let isActive: Bool
        /// A pane in this tab failed a command while out of view. When the tab
        /// is otherwise idle this becomes the row's headline ("Command failed");
        /// either way it joins the ⇧⌘J attention cycle.
        let hasCommandAttention: Bool
        let usage: TranscriptUsage?
        let cost: Double?
        /// Every reporting pane in the tab, each priced at its own model. Two
        /// or more billed panes render one telemetry line each, so a split
        /// running fable beside opus shows both spends instead of one.
        let paneTelemetries: [PaneTelemetry]
        /// How many files the tab's agents changed this turn, from `turnFiles`.
        let files: AgentRowFiles
        /// The open task this tab leads, listed under the row with a line per
        /// worker.
        var task: TabTaskSummary? = nil
        /// What the tab's agent session is about, once it has a title. It
        /// takes the title line and the tab's own title moves to the status
        /// line.
        var sessionTitle: String? = nil
    }

    private var rows: [Row] = []

    /// Each agent pane's files changed this turn. Recomputed when a pane
    /// stops (ready or done) and when the panel appears; never while a turn
    /// runs.
    private var turnFiles = TurnChangedFilesStore()

    /// Tag on each row's "state · elapsed" label, so the per-second tick can
    /// refresh it in place instead of reloading the table. A full reloadData
    /// rebuilds the cells and resets their tooltip tracking rects, which is why
    /// the telemetry tooltip never survived long enough to appear.
    private static let detailLabelTag = 0x5DE7A11   // "sidetail"

    /// Identifier of a row's "N files changed" line, so a click can tell it
    /// landed there.
    private static let filesLineIdentifier = "turnFiles"

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
    }

    private var themeObserver: ThemeObserver?

    override func viewDidLoad() {
        super.viewDidLoad()
        setupViews()
        themeObserver = ThemeObserver { [weak self] in self?.applyThemeColors() }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneAgentStateChanged(_:)),
            name: .paneAgentStateChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneDidClose(_:)),
            name: .paneDidClose,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .paneTelemetryChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .pendingApprovalsChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .paneCommandAttentionChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .workerDeskChanged,
            object: nil
        )
    }

    private func applyThemeColors() {
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        scrollView?.backgroundColor = AppTheme.sidebarBackground
        tableView?.backgroundColor = AppTheme.sidebarBackground
        emptyLabel?.textColor = AppTheme.mutedText
        approvalsHeader?.textColor = AppTheme.mutedText
        footerDivider?.layer?.backgroundColor = AppTheme.divider.cgColor
        footerLabel?.textColor = AppTheme.primaryText
        tableView?.reloadData()
        // Cards bake theme colors in at construction; rebuild them. (Loses an
        // expanded diff on theme switch — a rare, low-cost event.)
        for card in approvalCards.values { card.removeFromSuperview() }
        approvalCards.removeAll()
        reloadApprovals()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        refreshTimer?.invalidate()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        recomputeStoppedPanes()
        reload()
        // Tick to keep elapsed times fresh while the panel is visible.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func setupViews() {
        approvalsHeader = NSTextField(labelWithString: "PENDING APPROVALS")
        approvalsHeader.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        approvalsHeader.textColor = AppTheme.mutedText

        approvalsStack = NSStackView()
        approvalsStack.orientation = .vertical
        approvalsStack.alignment = .leading
        approvalsStack.spacing = 6
        approvalsStack.translatesAutoresizingMaskIntoConstraints = false

        scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = AppTheme.sidebarBackground

        tableView = NSTableView()
        tableView.headerView = nil
        tableView.backgroundColor = AppTheme.sidebarBackground
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.usesAlternatingRowBackgroundColors = false
        if #available(macOS 12.0, *) {
            tableView.style = .plain
        }

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("AgentColumn"))
        column.isEditable = false
        tableView.addTableColumn(column)
        scrollView.documentView = tableView

        emptyLabel = NSTextField(labelWithString: "No agent activity.\nAgent states from Claude/Codex\nsessions appear here.")
        emptyLabel.font = NSFont.systemFont(ofSize: 12)
        emptyLabel.textColor = AppTheme.mutedText
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 0
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        footerContainer = NSView()
        footerContainer.wantsLayer = true
        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.isHidden = true

        footerDivider = NSView()
        footerDivider.wantsLayer = true
        footerDivider.layer?.backgroundColor = AppTheme.divider.cgColor
        footerDivider.translatesAutoresizingMaskIntoConstraints = false

        footerLabel = NSTextField(labelWithString: "")
        footerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        footerLabel.textColor = AppTheme.primaryText
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.addSubview(footerDivider)
        footerContainer.addSubview(footerLabel)

        view.addSubview(approvalsStack)
        view.addSubview(scrollView)
        view.addSubview(emptyLabel)
        view.addSubview(footerContainer)

        NSLayoutConstraint.activate([
            approvalsStack.topAnchor.constraint(equalTo: view.topAnchor),
            approvalsStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            approvalsStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),

            scrollView.topAnchor.constraint(equalTo: approvalsStack.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),

            footerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            footerDivider.topAnchor.constraint(equalTo: footerContainer.topAnchor),
            footerDivider.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),

            footerLabel.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 12),
            footerLabel.trailingAnchor.constraint(lessThanOrEqualTo: footerContainer.trailingAnchor, constant: -12),
            footerLabel.topAnchor.constraint(equalTo: footerDivider.bottomAnchor, constant: 7),
            footerLabel.bottomAnchor.constraint(equalTo: footerContainer.bottomAnchor, constant: -8),

            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 40),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12)
        ])
    }

    @objc private func agentStateChanged() {
        reload()
    }

    @objc private func paneAgentStateChanged(_ notification: Notification) {
        if let pane = notification.object as? PaneModel,
           let state = notification.userInfo?["agentState"] as? AgentState,
           let previous = notification.userInfo?["previousAgentState"] as? AgentState {
            switch TurnChangedFilesStore.update(from: previous, to: state) {
            case .remove: turnFiles.remove(paneID: pane.id)
            case .recompute: recomputeTurnFiles(for: pane)
            case .none: break
            }
        }
        reload()
    }

    @objc private func paneDidClose(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel else { return }
        turnFiles.remove(paneID: pane.id)
        reload()
    }

    /// Recomputes every ready or done pane's files, so a commit or rewind made
    /// while the panel was hidden shows, and drops entries for panes that are
    /// gone.
    private func recomputeStoppedPanes() {
        let panes = (delegate?.agentDashboardTabs(self) ?? []).flatMap(\.panes)
        turnFiles.keepOnly(paneIDs: Set(panes.map(\.id)))
        for pane in panes where pane.agentState == .ready || pane.agentState == .done {
            recomputeTurnFiles(for: pane)
        }
    }

    /// Computes `pane`'s files on the snapshot queue, after any snapshot its
    /// turn queued, then stores them and reloads.
    private func recomputeTurnFiles(for pane: PaneModel) {
        guard let cwd = pane.resolvedWorkingDirectory() else { return }
        let paneID = pane.id
        let turnStartedAt = pane.terminalViewController?.turnSnapshotRequestedAt
        let finishedAt = pane.agentStateChangedAt
        TurnSnapshotService.queue.async {
            let result = TurnChangedFilesStore.compute(
                paneID: paneID,
                workingDirectory: cwd,
                turnStartedAt: turnStartedAt,
                finishedAt: finishedAt
            )
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let pane = (self.delegate?.agentDashboardTabs(self) ?? []).lazy.flatMap(\.panes)
                          .first(where: { $0.id == paneID }) else { return }
                self.turnFiles.land(
                    result,
                    paneID: paneID,
                    currentState: pane.agentState,
                    currentTurnStartedAt: pane.terminalViewController?.turnSnapshotRequestedAt
                )
                self.reload()
            }
        }
    }

    func reload() {
        guard isViewLoaded else { return }
        reloadApprovals()
        let tabs = delegate?.agentDashboardTabs(self) ?? []
        updateFooter(tabs)

        var newRows = tabs.enumerated().compactMap { index, tab -> Row? in
            let commandAttention = tab.hasCommandAttention
            // A tab earns a row for a live agent state OR an unacknowledged
            // failed command; the latter shows even when the agent is idle.
            // An open task keeps its row while the lead is idle.
            guard tab.agentState != .idle || commandAttention || tab.task != nil else { return nil }
            // When the tab is otherwise idle, the failure drives the row's
            // headline and its elapsed clock; a live agent state keeps its own.
            let since = (tab.agentState == .idle ? tab.commandAttentionSince : nil) ?? tab.agentStateChangedAt
            return Row(
                tabIndex: index,
                title: tab.title,
                state: tab.agentState,
                since: since,
                isActive: tab.isActive,
                hasCommandAttention: commandAttention,
                usage: tab.telemetry,
                cost: tab.telemetryCostUSD,
                paneTelemetries: tab.paneTelemetries,
                files: AgentRowFiles.make(paneIDs: tab.panes.map(\.id), store: turnFiles),
                task: tab.task,
                sessionTitle: Self.sessionTitle(
                    customTitle: tab.customTitle,
                    activePaneIndex: tab.activePaneIndex,
                    paneSessionTitles: tab.panes.map(\.sessionTitle)
                )
            )
        }
        // Actionable tabs first: needs-input, then a failed background command,
        // then working, then done.
        newRows.sort { lhs, rhs in
            let l = Self.sortPriority(lhs), r = Self.sortPriority(rhs)
            return l == r ? lhs.tabIndex < rhs.tabIndex : l < r
        }

        // Nothing structural changed (the common per-second tick): just advance
        // the elapsed times in place. Avoiding reloadData keeps the cells — and
        // their telemetry tooltip tracking — alive long enough to show on hover.
        if newRows == rows {
            refreshElapsedInPlace()
            return
        }

        rows = newRows
        emptyLabel.isHidden = !rows.isEmpty || !ApprovalQueue.shared.pending.isEmpty
        tableView.reloadData()
        selectActiveRow()
    }

    /// Refreshes the bottom roll-up from the current tab set, hiding it when
    /// nothing has billed yet. Called on every reload (cheap: a sum over tabs).
    private func updateFooter(_ tabs: [TabModel]) {
        guard let summary = Self.sessionSummary(tabs) else {
            footerContainer.isHidden = true
            return
        }
        footerContainer.isHidden = false
        footerLabel.stringValue = "Session · \(TelemetryFormat.cost(summary.cost)) · \(TelemetryFormat.compactTokens(summary.tokens)) tokens"
        footerLabel.toolTip = summary.byModel
            .map { "\($0.model) · \(TelemetryFormat.cost($0.cost)) · \(TelemetryFormat.compactTokens($0.tokens)) tokens" }
            .joined(separator: "\n")
    }

    /// Session roll-up across every reporting pane of every tab: total est-$
    /// and total tokens, plus a per-model breakdown (highest spend first) for
    /// the footer tooltip. Nil when nothing has billed a turn (footer stays
    /// hidden). Panes with an unknown rate still contribute their tokens,
    /// matching the JSONL history. Falls back to the tab-level primary usage
    /// for a tab whose per-pane list hasn't populated. Internal (not private)
    /// for unit tests.
    static func sessionSummary(
        _ tabs: [TabModel]
    ) -> (cost: Double, tokens: Int, byModel: [(model: String, cost: Double, tokens: Int)])? {
        var totalCost = 0.0
        var totalTokens = 0
        var byModel: [String: (cost: Double, tokens: Int)] = [:]
        for tab in tabs {
            let entries: [(usage: TranscriptUsage, cost: Double?)] = tab.paneTelemetries.isEmpty
                ? (tab.telemetry.map { [($0, tab.telemetryCostUSD)] } ?? [])
                : tab.paneTelemetries.map { ($0.usage, $0.costUSD) }
            for entry in entries where entry.usage.assistantResponses > 0 {
                totalTokens += entry.usage.totalTokens
                totalCost += entry.cost ?? 0
                let model = entry.usage.model.map(TelemetryFormat.shortModel) ?? "unknown"
                var slot = byModel[model, default: (0, 0)]
                slot.cost += entry.cost ?? 0
                slot.tokens += entry.usage.totalTokens
                byModel[model] = slot
            }
        }
        guard !byModel.isEmpty else { return nil }
        let breakdown = byModel
            .map { (model: $0.key, cost: $0.value.cost, tokens: $0.value.tokens) }
            .sorted { ($0.cost, $0.tokens) > ($1.cost, $1.tokens) }
        return (totalCost, totalTokens, breakdown)
    }

    /// Syncs the approvals section with the queue: cards for resolved entries
    /// go, cards for new entries are appended (queue order — FIFO), surviving
    /// cards are left alone so their expanded diff and popup state persist.
    /// The per-second tick lands here too, refreshing each card's elapsed time.
    private func reloadApprovals() {
        let pending = ApprovalQueue.shared.pending
        let pendingIDs = Set(pending.map(\.id))

        for (id, card) in approvalCards where !pendingIDs.contains(id) {
            card.removeFromSuperview()
            approvalCards[id] = nil
        }

        if pending.isEmpty {
            approvalsHeader.removeFromSuperview()
            approvalsStack.edgeInsets = NSEdgeInsets()
        } else {
            approvalsStack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 6, right: 0)
            if approvalsHeader.superview == nil {
                approvalsStack.insertArrangedSubview(approvalsHeader, at: 0)
            }
        }

        for entry in pending where approvalCards[entry.id] == nil {
            let card = ApprovalCardView(approval: entry, paneLabel: paneLabel(forPane: entry.paneID)) { outcome in
                ApprovalQueue.shared.resolve(id: entry.id, outcome: outcome)
            }
            approvalCards[entry.id] = card
            approvalsStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: approvalsStack.widthAnchor).isActive = true
        }

        for card in approvalCards.values {
            card.refreshElapsed()
        }
    }

    /// Display label for the pane an approval came from: the owning tab's
    /// title, disambiguated with the pane's position when the tab is split.
    private func paneLabel(forPane paneID: UUID?) -> String {
        guard let paneID,
              let tabs = delegate?.agentDashboardTabs(self),
              let tab = tabs.first(where: { $0.panes.contains { $0.id == paneID } }) else {
            return "Unknown pane"
        }
        if tab.panes.count > 1, let index = tab.panes.firstIndex(where: { $0.id == paneID }) {
            return "\(tab.title) · pane \(index + 1)"
        }
        return tab.title
    }

    /// Keeps the highlighted row in sync with the active tab, so cycling tabs
    /// (Ctrl+Tab) moves the selection here too — not just the standard arrow
    /// keys when the table itself is focused.
    private func selectActiveRow() {
        guard let activeRow = rows.firstIndex(where: { $0.isActive }) else {
            tableView.deselectAll(nil)
            return
        }
        if tableView.selectedRow != activeRow {
            tableView.selectRowIndexes(IndexSet(integer: activeRow), byExtendingSelection: false)
            tableView.scrollRowToVisible(activeRow)
        }
    }

    /// Updates each visible row's "state · elapsed" label from its current data,
    /// without rebuilding the cell.
    private func refreshElapsedInPlace() {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        for row in visible.location ..< (visible.location + visible.length) {
            guard row < rows.count,
                  let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false),
                  let detail = cell.viewWithTag(Self.detailLabelTag) as? NSTextField else { continue }
            let rowData = rows[row]
            let (stateLabel, stateColor) = Self.rowPresentation(rowData)
            detail.attributedStringValue = Self.statusLine(for: rowData, stateLabel: stateLabel, stateColor: stateColor)
        }
    }

    /// The session title a tab's row shows: the active pane's, else the first
    /// titled pane's (the rule the context bar follows, so the row doesn't
    /// flicker between panes as their states change). Nil when the person
    /// named the tab: that name beats a session title.
    static func sessionTitle(customTitle: String?, activePaneIndex: Int, paneSessionTitles: [String?]) -> String? {
        if let customTitle, !customTitle.isEmpty { return nil }
        if paneSessionTitles.indices.contains(activePaneIndex),
           let title = paneSessionTitles[activePaneIndex], !title.isEmpty {
            return title
        }
        return paneSessionTitles.lazy.compactMap { $0 }.first { !$0.isEmpty }
    }

    /// A row's title line: the session title once there is one, else the tab's.
    static func rowTitle(tabTitle: String, sessionTitle: String?) -> String {
        if let sessionTitle, !sessionTitle.isEmpty { return sessionTitle }
        return tabTitle
    }

    /// The tab's title when it moved to the status line (the row shows a
    /// session title), else nil.
    static func statusTabTitle(tabTitle: String, sessionTitle: String?) -> String? {
        guard let sessionTitle, !sessionTitle.isEmpty, !tabTitle.isEmpty else { return nil }
        return tabTitle
    }

    /// "Working · 12s", then "  ·  cortland (main)" when the tab's title moved
    /// here. The state comes first so a long folder or branch name can't
    /// truncate it.
    static func statusText(state: String, elapsed: String, tabTitle: String?) -> String {
        let status = "\(state) · \(elapsed)"
        guard let tabTitle else { return status }
        return status + tabTitleSeparator + tabTitle
    }

    private static let tabTitleSeparator = "  ·  "


    /// The status line, with the state in its color and a moved tab title muted.
    private static func statusLine(for row: Row, stateLabel: String, stateColor: NSColor) -> NSAttributedString {
        let status = statusText(state: stateLabel, elapsed: elapsedString(since: row.since), tabTitle: nil)
        let font = NSFont.systemFont(ofSize: 11)
        // An attributed string's own paragraph style wins over the label's
        // lineBreakMode, so the truncation has to ride in it.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let line = NSMutableAttributedString(
            string: status,
            attributes: [.font: font, .foregroundColor: stateColor, .paragraphStyle: paragraph]
        )
        if let tabTitle = statusTabTitle(tabTitle: row.title, sessionTitle: row.sessionTitle) {
            line.append(NSAttributedString(
                string: tabTitleSeparator + tabTitle,
                attributes: [.font: font, .foregroundColor: AppTheme.mutedText, .paragraphStyle: paragraph]
            ))
        }
        return line
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard row >= 0 && row < rows.count else { return }
        let files = rows[row].files
        if clickedFilesLine(row: row), let paneID = files.paneID, let root = files.repositoryRoot {
            delegate?.agentDashboard(self, didRequestTurnChangesIn: root, followingPane: paneID, focusedFilePath: nil)
            return
        }
        if let paneID = clickedWorkerPane(row: row) {
            delegate?.agentDashboard(self, didSelectPane: paneID)
            return
        }
        delegate?.agentDashboard(self, didSelectTabAt: rows[row].tabIndex)
    }

    /// The pane of the task worker line the click in `row` landed on, if any.
    private func clickedWorkerPane(row: Int) -> UUID? {
        guard let event = NSApp.currentEvent,
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) else { return nil }
        let point = cell.convert(event.locationInWindow, from: nil)
        let line = cell.subviews.first { view in
            (view.identifier?.rawValue.hasPrefix(Self.workerLinePrefix) ?? false) && view.frame.contains(point)
        }
        return line.flatMap { UUID(uuidString: String($0.identifier!.rawValue.dropFirst(Self.workerLinePrefix.count))) }
    }

    /// Identifier prefix of a task worker's line; the rest is its pane id.
    private static let workerLinePrefix = "worker:"

    /// Whether the click in `row` landed on its "N files changed" line.
    private func clickedFilesLine(row: Int) -> Bool {
        guard let event = NSApp.currentEvent,
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) else { return false }
        let point = cell.convert(event.locationInWindow, from: nil)
        return cell.subviews.contains { view in
            view.identifier?.rawValue == Self.filesLineIdentifier && view.frame.contains(point)
        }
    }

    private static func sortPriority(_ row: Row) -> Int {
        // An idle tab that's here only for a failed command sorts just under
        // needs-input; when the tab also has a live agent state, that state
        // keeps its own rank (the attention still counts for the ⇧⌘J cycle).
        if row.state == .idle && row.hasCommandAttention { return 1 }
        switch row.state {
        case .ready: return 0
        case .working: return 2
        case .done: return 3
        case .idle: return 4
        }
    }

    /// The row's headline label and color. A failed background command becomes
    /// the headline only when no live agent state would otherwise occupy it.
    private static func rowPresentation(_ row: Row) -> (label: String, color: NSColor) {
        if row.state == .idle && row.hasCommandAttention {
            return ("Command failed", AppTheme.error)
        }
        return describe(row.state)
    }

    fileprivate static func describe(_ state: AgentState) -> (label: String, color: NSColor) {
        switch state {
        case .working: return ("Working", AppTheme.warning)
        case .ready: return ("Needs input", AppTheme.success)
        case .done: return ("Done", AppTheme.accent)
        case .idle: return ("Idle", AppTheme.mutedText)
        }
    }

    fileprivate static func elapsedString(since date: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds % 3600) / 60)m"
    }

    // MARK: - Telemetry formatting

    /// Compact one-line telemetry for a row: `opus-4.8 · $0.36 · 7t`. Cost and
    /// turns are dropped when unavailable. Returns nil when there's nothing
    /// billed yet to show.
    fileprivate static func telemetryLine(_ usage: TranscriptUsage, cost: Double?) -> String? {
        guard usage.assistantResponses > 0 else { return nil }
        var parts: [String] = []
        if let model = usage.model { parts.append(TelemetryFormat.shortModel(model)) }
        if let cost { parts.append(TelemetryFormat.cost(cost)) }
        if usage.userPrompts > 0 { parts.append("\(usage.userPrompts)t") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The telemetry lines a row renders. Two or more billed panes get one
    /// line each (a split tab can run different models side by side); otherwise
    /// the tab's primary usage keeps its single line.
    private static func telemetryLines(for row: Row) -> [(line: String, tooltip: String)] {
        let billed = row.paneTelemetries.filter { $0.usage.assistantResponses > 0 }
        if billed.count >= 2 {
            return billed.compactMap { pane in
                telemetryLine(pane.usage, cost: pane.costUSD).map { ($0, telemetryTooltip(pane.usage)) }
            }
        }
        guard let usage = row.usage, let line = telemetryLine(usage, cost: row.cost) else { return [] }
        return [(line, telemetryTooltip(usage))]
    }

    /// Full breakdown for the row tooltip.
    fileprivate static func telemetryTooltip(_ usage: TranscriptUsage) -> String {
        var lines = ["in \(TelemetryFormat.compactTokens(usage.totalInputTokens)) · out \(TelemetryFormat.compactTokens(usage.outputTokens))"]
        if usage.cacheReadTokens > 0 { lines.append("cache read \(TelemetryFormat.compactTokens(usage.cacheReadTokens))") }
        lines.append("\(usage.assistantResponses) responses · \(usage.userPrompts) prompts")
        return lines.joined(separator: "\n")
    }
}

extension AgentDashboardViewController: NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }
}

extension AgentDashboardViewController: NSTableViewDelegate {
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let rowData = rows[row]
        let (stateLabel, stateColor) = Self.rowPresentation(rowData)

        let cell = NSTableCellView()
        cell.wantsLayer = true

        if rowData.isActive {
            cell.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.04).cgColor

            let accent = NSView()
            accent.wantsLayer = true
            accent.layer?.backgroundColor = stateColor.withAlphaComponent(0.7).cgColor
            accent.layer?.cornerRadius = 1
            accent.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(accent)
            NSLayoutConstraint.activate([
                accent.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                accent.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),
                accent.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -6),
                accent.widthAnchor.constraint(equalToConstant: 2)
            ])
        }

        let dot = NSTextField(labelWithString: "●")
        dot.font = NSFont.systemFont(ofSize: 10)
        dot.textColor = stateColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        // The file lines pin to both edges of the row; without this the dot
        // stretches to take up their slack and pushes the text column right.
        dot.setContentHuggingPriority(.required, for: .horizontal)

        let title = Self.rowTitle(tabTitle: rowData.title, sessionTitle: rowData.sessionTitle)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = AppTheme.primaryText
        titleLabel.lineBreakMode = .byTruncatingTail
        // Session titles run long; the tooltip shows the whole one.
        titleLabel.toolTip = title
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let detailLabel = NSTextField(
            labelWithAttributedString: Self.statusLine(for: rowData, stateLabel: stateLabel, stateColor: stateColor)
        )
        // Font and colors ride in the attributed string; setting textColor
        // here would paint the muted tab title in the state's color.
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.tag = Self.detailLabelTag
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(dot)
        cell.addSubview(titleLabel)
        cell.addSubview(detailLabel)

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            dot.topAnchor.constraint(equalTo: cell.topAnchor, constant: 7),

            titleLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8),
            titleLabel.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),

            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8)
        ])

        // Telemetry lines (model · est$ · turns) — one per billed pane when the
        // tab is split across agents — each with its full breakdown on hover.
        var lastBottom: NSLayoutYAxisAnchor = detailLabel.bottomAnchor
        for entry in Self.telemetryLines(for: rowData) {
            let telemetryLabel = NSTextField(labelWithString: entry.line)
            telemetryLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            telemetryLabel.textColor = AppTheme.mutedText
            telemetryLabel.lineBreakMode = .byTruncatingTail
            telemetryLabel.toolTip = entry.tooltip
            telemetryLabel.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(telemetryLabel)
            NSLayoutConstraint.activate([
                telemetryLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                telemetryLabel.topAnchor.constraint(equalTo: lastBottom, constant: 2),
                telemetryLabel.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8)
            ])
            lastBottom = telemetryLabel.bottomAnchor
        }

        // Context-window bar: fills left→right with the share of the model's
        // context window the latest turn occupies. Only shown once a turn has
        // been billed (fraction != nil).
        if let usage = rowData.usage, let fraction = usage.contextFraction() {
            let bar = Self.makeContextBar(fraction: fraction)
            bar.toolTip = Self.contextTooltip(usage)
            cell.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                bar.topAnchor.constraint(equalTo: lastBottom, constant: 5)
            ])
            lastBottom = bar.bottomAnchor
        }

        // "N files changed" for the tab's agents this turn. The line spans
        // the row so a click anywhere on it opens the turn.
        var filesBottom = lastBottom
        if rowData.files.count > 0 {
            let count = rowData.files.count
            let label = NSTextField(labelWithString: count == 1 ? "1 file changed" : "\(count) files changed")
            label.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            label.textColor = AppTheme.mutedText
            label.identifier = NSUserInterfaceItemIdentifier(Self.filesLineIdentifier)
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                label.topAnchor.constraint(equalTo: lastBottom, constant: 2),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8)
            ])
            filesBottom = label.bottomAnchor
        }

        // The tab's open task: its id and title, then a line per worker that
        // opens its pane when clicked.
        if let task = rowData.task {
            var lines: [(text: String, color: NSColor, paneID: UUID?)] = [
                ("Task \(task.id)\(task.title.isEmpty ? "" : " · \(task.title)")", AppTheme.mutedText, nil)
            ]
            for worker in task.workers {
                let name = worker.role.isEmpty ? worker.id : "\(worker.id) \(worker.role)"
                lines.append(("  \(name) · \(worker.status)", PaneHeaderView.color(for: worker.tone), worker.paneID))
            }
            for line in lines {
                let label = NSTextField(labelWithString: line.text)
                label.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
                label.textColor = line.color
                label.lineBreakMode = .byTruncatingTail
                if let paneID = line.paneID {
                    label.identifier = NSUserInterfaceItemIdentifier(Self.workerLinePrefix + paneID.uuidString)
                }
                label.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(label)
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                    label.topAnchor.constraint(equalTo: filesBottom, constant: 2),
                    label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8)
                ])
                filesBottom = label.bottomAnchor
            }
        }

        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count else { return 42 }
        let rowData = rows[row]
        return Self.rowHeight(
            telemetryLines: Self.telemetryLines(for: rowData).count,
            hasContextBar: rowData.usage?.contextFraction() != nil,
            files: rowData.files,
            taskLines: rowData.task.map { 1 + $0.workers.count } ?? 0
        )
    }

    /// A row's height: the title and state lines, 16 per telemetry line and
    /// for the files-changed line, and the context bar. Internal for unit tests.
    static func rowHeight(telemetryLines: Int, hasContextBar: Bool, files: AgentRowFiles, taskLines: Int = 0) -> CGFloat {
        var height: CGFloat = 42 + CGFloat(telemetryLines + files.lineCount + taskLines) * 16
        if hasContextBar { height += 9 }
        return height
    }

    // MARK: - Context bar

    /// A thin two-layer bar (muted track + colored fill) whose fill spans
    /// `fraction` of the width. Color shifts green→yellow→red as it fills.
    private static func makeContextBar(fraction: Double) -> NSView {
        let track = NSView()
        track.wantsLayer = true
        track.layer?.backgroundColor = AppTheme.divider.withAlphaComponent(0.6).cgColor
        track.layer?.cornerRadius = 2

        let fill = NSView()
        fill.wantsLayer = true
        fill.layer?.backgroundColor = contextBarColor(fraction).cgColor
        fill.layer?.cornerRadius = 2
        fill.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(fill)
        track.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            track.heightAnchor.constraint(equalToConstant: 4),
            fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            fill.topAnchor.constraint(equalTo: track.topAnchor),
            fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
            // A near-empty window still shows a sliver so the bar reads as a bar.
            fill.widthAnchor.constraint(equalTo: track.widthAnchor, multiplier: CGFloat(max(0.02, fraction)))
        ])
        return track
    }

    private static func contextBarColor(_ fraction: Double) -> NSColor {
        switch fraction {
        case ..<0.6: return AppTheme.success
        case ..<0.85: return AppTheme.warning
        default: return AppTheme.error
        }
    }

    /// Hover text for the context bar, e.g. `context 82k / 200k (41%)`.
    private static func contextTooltip(_ usage: TranscriptUsage) -> String {
        guard let fraction = usage.contextFraction() else { return "" }
        let window = usage.contextWindow()
        let percent = Int((fraction * 100).rounded())
        return "context \(TelemetryFormat.compactTokens(usage.contextTokens)) / \(TelemetryFormat.compactTokens(window)) (\(percent)%)"
    }
}

// MARK: - Approval card

/// One queued edit in the approvals section: file name, originating pane,
/// elapsed wait, an expandable inline diff, and the approve/reject controls
/// with the same "remember" scopes the old modal sheet offered. Resolving
/// reports the outcome and the card's removal follows from the queue change.
private final class ApprovalCardView: NSView {
    private let approval: PendingApproval
    private let onResolve: (ApprovalOutcome) -> Void

    private let metaLabel = NSTextField(labelWithString: "")
    private let paneLabel: String
    private let rememberPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let diffButton = NSButton(title: "Show diff", target: nil, action: nil)
    private let stack = NSStackView()
    private var diffScroll: NSScrollView?

    /// Menu order for the "remember" popup; index maps to `RememberScope`.
    /// Titles are shorter than the sheet's — the sidebar is ~250pt wide.
    private static let rememberScopes: [(title: String, scope: RememberScope)] = [
        ("Just this once", .none),
        ("Remember file", .file),
        ("Remember folder", .folder),
        ("Whole session", .session)
    ]

    init(approval: PendingApproval, paneLabel: String, onResolve: @escaping (ApprovalOutcome) -> Void) {
        self.approval = approval
        self.paneLabel = paneLabel
        self.onResolve = onResolve
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.05).cgColor
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.borderColor = AppTheme.divider.withAlphaComponent(0.6).cgColor
        translatesAutoresizingMaskIntoConstraints = false

        let fileLabel = NSTextField(labelWithString: (approval.path as NSString).lastPathComponent)
        fileLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        fileLabel.textColor = AppTheme.primaryText
        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.toolTip = approval.path

        metaLabel.font = NSFont.systemFont(ofSize: 11)
        metaLabel.textColor = AppTheme.mutedText
        metaLabel.lineBreakMode = .byTruncatingTail
        refreshElapsed()

        diffButton.target = self
        diffButton.action = #selector(toggleDiff)
        diffButton.bezelStyle = .inline
        diffButton.controlSize = .small
        diffButton.font = NSFont.systemFont(ofSize: 11)

        // `always_ask` outranks every "remember" grant in policy, so on such a
        // card every scope but "Just this once" would be a silent no-op. Drop the
        // popup for a muted note instead of offering choices that do nothing.
        let rememberControl: NSView
        if approval.isAlwaysAsk {
            let alwaysAskLabel = NSTextField(labelWithString: "always asks")
            alwaysAskLabel.font = NSFont.systemFont(ofSize: 11)
            alwaysAskLabel.textColor = AppTheme.mutedText
            alwaysAskLabel.toolTip = "This path matches an always_ask rule, so it prompts every time — a remembered grant can't cover it."
            rememberControl = alwaysAskLabel
        } else {
            for entry in Self.rememberScopes {
                rememberPopup.addItem(withTitle: entry.title)
            }
            rememberPopup.controlSize = .small
            rememberPopup.font = NSFont.systemFont(ofSize: 11)
            rememberPopup.toolTip = "Whether to keep approving similar edits for the rest of this session"
            rememberControl = rememberPopup
        }

        let rejectButton = NSButton(title: "Reject", target: self, action: #selector(rejectClicked))
        rejectButton.bezelStyle = .rounded
        rejectButton.controlSize = .small

        let approveButton = NSButton(title: "Approve", target: self, action: #selector(approveClicked))
        approveButton.bezelStyle = .rounded
        approveButton.controlSize = .small

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [diffButton, spacer, rejectButton, approveButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 6

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(fileLabel)
        stack.addArrangedSubview(metaLabel)
        stack.addArrangedSubview(rememberControl)
        stack.addArrangedSubview(buttonRow)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            fileLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            buttonRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Updates the "pane · waiting 12s" line; driven by the dashboard's
    /// per-second tick while the panel is visible.
    func refreshElapsed() {
        let seconds = max(0, Int(Date().timeIntervalSince(approval.requestedAt)))
        let elapsed: String
        if seconds < 60 { elapsed = "\(seconds)s" }
        else if seconds < 3600 { elapsed = "\(seconds / 60)m \(seconds % 60)s" }
        else { elapsed = "\(seconds / 3600)h \((seconds % 3600) / 60)m" }
        metaLabel.stringValue = "\(paneLabel) · waiting \(elapsed)"
    }

    @objc private func approveClicked() {
        let scope = Self.rememberScopes[safe: rememberPopup.indexOfSelectedItem]?.scope ?? .none
        onResolve(ApprovalOutcome(accepted: true, remember: scope))
    }

    @objc private func rejectClicked() {
        onResolve(.rejected)
    }

    @objc private func toggleDiff() {
        if let diffScroll {
            diffScroll.isHidden.toggle()
            diffButton.title = diffScroll.isHidden ? "Show diff" : "Hide diff"
            return
        }
        diffButton.title = "Hide diff"
        buildDiffView()
    }

    /// Builds the inline diff on first expansion. The diff shells out to
    /// /usr/bin/diff, so it's computed off the main thread and rendered when
    /// ready — same pattern the old sheet used.
    private func buildDiffView() {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = AppTheme.windowBackground
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 4
        scroll.translatesAutoresizingMaskIntoConstraints = false

        // A TextKit 1 stack with the diff layout manager, which draws the
        // renderer's gutter (line numbers, +/- markers) and full-width fills.
        let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        let layoutManager = DiffLineBackgroundLayoutManager()
        layoutManager.addTextContainer(textContainer)
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)

        let textView = NSTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = AppTheme.windowBackground
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.string = "Computing diff…"
        scroll.documentView = textView

        // Below the button row, above the card's bottom inset.
        stack.addArrangedSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.heightAnchor.constraint(equalToConstant: 200),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
        diffScroll = scroll

        let (old, new, path) = (approval.old, approval.new, approval.path)
        DispatchQueue.global(qos: .userInitiated).async { [weak textView] in
            let diffText = UnifiedDiff.text(old: old, new: new, path: path)
            let ext = (path as NSString).pathExtension.lowercased()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let rendered = InlineDiffRenderer.render(diffText, fileExtension: ext)
                    textView?.textStorage?.setAttributedString(rendered)
                }
            }
        }
    }
}
