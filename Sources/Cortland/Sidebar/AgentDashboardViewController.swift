import Cocoa
import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import CortlandTelemetryCore

protocol AgentDashboardDelegate: AnyObject {
    func agentDashboardTabs(_ dashboard: AgentDashboardViewController) -> [TabModel]
    /// A row was clicked, or Enter pressed on it: focus its pane.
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
    /// `[diff] context_lines`, for the edits waiting for review.
    func agentDashboardDiffContextLines(_ dashboard: AgentDashboardViewController) -> Int
    /// Workers cortlandd runs with no pane.
    func agentDashboardHeadless(_ dashboard: AgentDashboardViewController) -> [AgentDashboardViewController.HeadlessEntry]
    /// A headless worker's row was clicked, or Enter pressed on it: show it in
    /// the agent view, titled `title`; with `keep` (Cmd+Return), keep it in a
    /// tab of its own.
    func agentDashboard(_ dashboard: AgentDashboardViewController, didOpenHeadless paneID: UUID, title: String, keep: Bool)
    /// Esc in the inbox: close the agent view. False when none is open.
    func agentDashboardCloseAgentView(_ dashboard: AgentDashboardViewController) -> Bool
    /// A risky change warning's Show change: `paneID`'s change to `path`
    /// (repository-relative, in `root`), at `line` (0: the whole file).
    func agentDashboard(_ dashboard: AgentDashboardViewController, showRiskyChangeIn root: String, path: String, line: Int,
                        followingPane paneID: UUID)
}

extension AgentDashboardDelegate {
    func agentDashboardDiffContextLines(_ dashboard: AgentDashboardViewController) -> Int { DiffConfig().contextLines }
    func agentDashboardHeadless(_ dashboard: AgentDashboardViewController) -> [AgentDashboardViewController.HeadlessEntry] { [] }
    func agentDashboard(_ dashboard: AgentDashboardViewController, didOpenHeadless paneID: UUID, title: String, keep: Bool) {}
    func agentDashboardCloseAgentView(_ dashboard: AgentDashboardViewController) -> Bool { false }
    func agentDashboard(_ dashboard: AgentDashboardViewController, showRiskyChangeIn root: String, path: String, line: Int,
                        followingPane paneID: UUID) {}
}

/// The Agents panel: edits waiting for review on top, then the inbox, one row
/// per agent pane, sorted by what needs you: asking, approval waiting, failed,
/// done, working (`AgentInbox`). A task's workers sit under their lead,
/// indented on a thin tree line in compact rows; a group ranks by its most
/// urgent member. A row shows its name and time running, a live status (and
/// the task, on the lead), repo and branch with cost and turns, what it last
/// said, the files its turn changed (a link to them) and a context bar; a
/// worker row keeps only its branch, cost and a thin bar. A click or Enter
/// focuses the agent's pane. An agent that says what it's doing has that as its
/// status, and one Cortland knows the purpose of a line for it under that
/// (`AgentWork`). A worker cortlandd runs with no pane has a row
/// with a hollow dot: a click or Enter shows it in the agent view (a tab of its
/// own, until you leave it), Cmd+Return keeps it in a tab, and Esc closes the
/// view. Rows are updated in place by pane id, never reloaded wholesale.
final class AgentDashboardViewController: NSViewController {
    weak var delegate: AgentDashboardDelegate?

    private var tableView: InboxTableView!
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
    /// Under it, sessions that another window on a remote window's host opened.
    let elsewhere = OpenedElsewhereView()

    /// One agent pane's row. Internal (not private) for unit tests.
    struct Row: Equatable, AgentInbox.Sortable {
        let paneID: UUID
        /// The lead's pane, for a task's worker or a queue's.
        var parentPane: UUID? = nil
        let bucket: AgentInbox.Bucket
        /// When it entered its bucket, for the status clock.
        let since: Date
        /// Its `--name`, else a worker's role or id, else its session title,
        /// else the pane's directory and branch.
        let title: String
        /// "reported" or "asked its lead", after a worker's status.
        var workerNote: String? = nil
        /// "t3h3s · Mac agent inbox", on a lead and a task's worker.
        var task: String? = nil
        var repo: String = ""
        var branch: String? = nil
        /// "Sandboxed · listed hosts · 2 refused"; nil when it isn't.
        var sandbox: String? = nil
        /// Its sandbox refused it a host.
        var wasRefused = false
        /// What it last told its lead, else its session title.
        var lastReply: String? = nil
        var usage: TranscriptUsage? = nil
        var cost: Double? = nil
        /// When an agent first reported here, for "time running".
        var startedAt: Date? = nil
        /// How many files its agent changed this turn.
        var files: AgentRowFiles = .empty
        /// Its turn's checks (`VerifyModel`), after the files count.
        var checks: VerifyModel.PaneChecks? = nil
        /// It's the active tab's focused pane.
        var isActive: Bool = false
        var depth = 0
        var children = 0
        var groupLast = false
        /// cortlandd runs it with no pane: a hollow dot.
        var headless = false
        /// A headless worker's checks, which cortlandd runs: their result, or
        /// what keeps them from running.
        var headlessChecks: HeadlessChecksState? = nil
        /// What its status says when its checks moved it up: still done.
        var statusBucket: AgentInbox.Bucket? = nil
        /// Its risky change warnings (`RiskCenter`): the most serious, and how
        /// many more.
        var risk: RiskRowSummary? = nil
        /// What it showed of its work (`ProofInbox`): a line, or a proof card.
        var proof: ProofInbox.Row? = nil
        /// The row stands for a proof card kept after its pane closed
        /// (`ProofCenter.kept`): a click opens the card, never a pane.
        var keptProof: ProofCenter.Kept? = nil
        /// On a lead: its task's workers' proof cards kept after their panes
        /// closed, a line each.
        var workerProofs: [ProofCenter.Kept] = []
        /// What its agent is doing and what it's for (`AgentWork.byPane`).
        var work: [String: JSONValue] = [:]
    }

    /// A worker cortlandd runs with no pane, as the inbox lists it.
    struct HeadlessEntry {
        let worker: HeadlessWorker
        var telemetry: PaneTelemetry? = nil
        /// The agent view shows it, and is the tab shown.
        var viewing = false
        /// A queue worker's lead.
        var queueLead: UUID? = nil
    }

    var proofCenter = ProofCenter.shared

    private(set) var rows: [Row] = []
    /// The focused agent pane the selection last followed, so a re-sort or a
    /// data change doesn't pull the selection away from a row picked with
    /// the arrow keys.
    private var followedActivePane: UUID?

    /// Each agent pane's files changed this turn. Recomputed when a pane
    /// stops (ready or done) and when the panel appears; never while a turn
    /// runs.
    private var turnFiles = TurnChangedFilesStore()

    /// Tags on a row's status and time-running labels, so the per-second
    /// tick can refresh them in place instead of rebuilding the cell (which
    /// would reset its tooltip tracking).
    private static let detailLabelTag = 0x5DE7A11   // "sidetail"
    private static let runningLabelTag = 0x5DE7A12
    private static let workForLabelTag = 0x5DE7A13

    /// Identifier of a row's "N files changed" line, so a click can tell it
    /// landed there.
    private static let filesLineIdentifier = "turnFiles"
    private static let checksLineIdentifier = "headlessChecks"
    private static let riskLineIdentifier = "riskWarnings"
    private static let proofLineIdentifier = "proofLine"
    private static func workerProofIdentifier(_ kept: ProofCenter.Kept) -> String { "workerProof-\(kept.paneID.uuidString)" }

    /// The risky changes of the row whose warning line was clicked.
    private var riskPanel: RiskWarningsPanel?

    /// Red when they failed or can't run, amber while running, sent back or
    /// waiting for approval, else secondary.
    static func checksColor(_ checks: HeadlessChecksState) -> NSColor {
        switch checks.state {
        case "failed", "error": return AppTheme.error
        case "running", "fixing", "approval": return AppTheme.warning
        default: return AppTheme.secondaryText
        }
    }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
    }

    private var themeObserver: ThemeObserver?

    override func viewDidLoad() {
        super.viewDidLoad()
        setupViews()
        applyTextSizes()
        themeObserver = ThemeObserver { [weak self] in self?.applyThemeColors() }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneAgentStateChanged(_:)),
            name: .paneAgentStateChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(proofsChanged),
            name: .paneProofsChanged,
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .paneNameChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .verifyChecksChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .headlessWorkersChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .paneSandboxChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .riskWarningsChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .agentWorkChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(agentStateChanged),
            name: .otherWindowsChanged,
            object: nil
        )
    }

    private func applyThemeColors() {
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        scrollView?.backgroundColor = AppTheme.sidebarBackground
        tableView?.backgroundColor = AppTheme.sidebarBackground
        emptyLabel?.textColor = AppTheme.secondaryText
        approvalsHeader?.textColor = AppTheme.secondaryText
        footerDivider?.layer?.backgroundColor = AppTheme.divider.cgColor
        footerLabel?.textColor = AppTheme.primaryText
        applyTextSizes()
        // Cells bake theme colors and text sizes in; rebuild them where they are.
        if let tableView, !rows.isEmpty {
            let all = IndexSet(integersIn: 0..<rows.count)
            tableView.reloadData(forRowIndexes: all, columnIndexes: IndexSet(integer: 0))
            tableView.noteHeightOfRows(withIndexesChanged: all)
        }
        // Cards bake theme colors in at construction; rebuild them. (Loses an
        // expanded diff on theme switch, a rare, low-cost event.)
        for card in approvalCards.values { card.removeFromSuperview() }
        approvalCards.removeAll()
        reloadApprovals()
        elsewhere.rebuild()
    }

    private func applyTextSizes() {
        approvalsHeader.font = SidebarText.font(10, weight: .semibold)
        emptyLabel.font = SidebarText.font(12)
        footerLabel.font = SidebarText.monoDigits(11, weight: .medium)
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

    /// Puts the keys in the inbox, selecting the row that most needs you
    /// when none is selected.
    func focusInbox() {
        guard isViewLoaded else { return }
        reload()
        if tableView.selectedRow < 0, !rows.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
        view.window?.makeFirstResponder(tableView)
    }

    private func setupViews() {
        approvalsHeader = NSTextField(labelWithString: "PENDING APPROVALS")
        approvalsHeader.textColor = AppTheme.secondaryText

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

        tableView = InboxTableView()
        tableView.headerView = nil
        tableView.backgroundColor = AppTheme.sidebarBackground
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.onEnter = { [weak self] keep in self?.openSelectedRow(keep: keep) }
        tableView.onEscape = { [weak self] in
            guard let self else { return false }
            return delegate?.agentDashboardCloseAgentView(self) ?? false
        }
        tableView.usesAlternatingRowBackgroundColors = false
        // No gap between rows, so a group's tree line runs unbroken.
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        if #available(macOS 12.0, *) {
            tableView.style = .plain
        }

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("AgentColumn"))
        column.isEditable = false
        tableView.addTableColumn(column)
        scrollView.documentView = tableView

        emptyLabel = NSTextField(labelWithString: "No agent activity.\nAgents in panes appear here.")
        emptyLabel.textColor = AppTheme.secondaryText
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
        footerLabel.textColor = AppTheme.primaryText
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.addSubview(footerDivider)
        footerContainer.addSubview(footerLabel)

        view.addSubview(approvalsStack)
        view.addSubview(elsewhere)
        view.addSubview(scrollView)
        view.addSubview(emptyLabel)
        view.addSubview(footerContainer)

        NSLayoutConstraint.activate([
            approvalsStack.topAnchor.constraint(equalTo: view.topAnchor),
            approvalsStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            approvalsStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),

            elsewhere.topAnchor.constraint(equalTo: approvalsStack.bottomAnchor),
            elsewhere.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            elsewhere.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),

            scrollView.topAnchor.constraint(equalTo: elsewhere.bottomAnchor),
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
            emptyLabel.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 40),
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

    @objc private func proofsChanged() { reload() }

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
        guard RemoteWindow.current == nil, let cwd = pane.resolvedWorkingDirectory() else { return }
        let paneID = pane.id
        let turnStartedAt = pane.terminalViewController?.turnSnapshotRequestedAt
        let finishedAt = pane.agentStateChangedAt
        TurnSnapshotService.queue.async { [weak self] in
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
        elsewhere.show(RemoteWindow.current?.others.opened ?? [])
        let tabs = delegate?.agentDashboardTabs(self) ?? []
        let headless = delegate?.agentDashboardHeadless(self) ?? []
        updateFooter(tabs)
        var rows = Self.rows(
            tabs: tabs,
            held: Set(ApprovalQueue.shared.pending.compactMap(\.paneID)),
            files: turnFiles,
            checks: VerifyModel.shared?.paneChecks ?? [:],
            headless: headless,
            risks: Self.riskSummaries(tabs.flatMap(\.panes).map(\.id) + headless.map(\.worker.paneID)),
            refusals: TerminalViewController.refusals,
            work: AgentWork.byPane
        )
        addProofs(&rows, tabs: tabs)
        apply(AgentInbox.sort(rows))
    }

    /// Each row's proof (`ProofCenter`), and the proof cards kept after their
    /// pane closed.
    private func addProofs(_ rows: inout [Row], tabs: [TabModel]) {
        let center = proofCenter
        let panes = Dictionary(tabs.flatMap(\.panes).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen: [UUID: (agent: String, row: ProofInbox.Row?, worker: String)] = [:]
        for i in rows.indices {
            let id = rows[i].paneID
            let pane = panes[id]
            let entry = turnFiles.entries[id]
            let root = entry?.repositoryRoot ?? pane?.currentDirectory ?? ""
            let checks = rows[i].checks.map(VerifySummary.paneText) ?? rows[i].headlessChecks?.text ?? ""
            let done = (pane?.agentState ?? .done) == .done
            let proof = center.row(paneID: id, paneDone: done, turnFiles: entry?.files.map(\.path) ?? [], root: root,
                                   risky: rows[i].risk != nil, checksText: checks)
            rows[i].proof = proof
            seen[id] = (rows[i].title, proof, proof == nil ? "" : (rows[i].task == nil ? "" : rows[i].title))
        }
        let tabTitles = Dictionary(tabs.flatMap { tab in tab.panes.map { ($0.id, tab.title) } }, uniquingKeysWith: { a, _ in a })
        center.reloaded(seen, live: Set(rows.map(\.paneID)), tabs: tabTitles)
        Self.addKeptProofs(center.kept, to: &rows, tasks: Set(center.environment.tasks().map(\.id)))
    }

    /// Puts each kept proof card on its task's row, the lead's. A plain
    /// pane's gets a row of its own, as does a worker's whose task is gone
    /// (`tasks` are the ones still here) or whose lead isn't listed. Internal
    /// for unit tests.
    static func addKeptProofs(_ kept: [ProofCenter.Kept], to rows: inout [Row], tasks: Set<String>) {
        // Not the rows added here: a closed lead's own kept proof is one.
        let live = rows
        let listed = Set(live.map(\.paneID))
        for k in kept where !listed.contains(k.paneID) {
            if let task = k.task, tasks.contains(task.id), let lead = live.firstIndex(where: { $0.paneID == task.leadPane }) {
                rows[lead].workerProofs.append(k)
                continue
            }
            var row = Row(paneID: k.paneID, bucket: .done, since: k.closedAt, title: k.task?.label ?? k.agent)
            row.proof = k.row
            row.keptProof = k
            rows.append(row)
        }
    }

    /// Each pane's or headless worker's risky change warnings, for its row.
    private static func riskSummaries(_ panes: [UUID]) -> [UUID: RiskRowSummary] {
        var out: [UUID: RiskRowSummary] = [:]
        for id in panes {
            if let summary = RiskCenter.shared.summary(paneID: id) { out[id] = summary }
        }
        return out
    }

    /// One row per agent pane, unsorted. A pane is listed once an agent has
    /// shown up in it (a state or billed usage), when it's a task's worker or
    /// lead, or when a command failed or an edit waits there. Internal for
    /// unit tests. A worker cortlandd runs with no pane (`headless`) is
    /// always listed, unless a tab here has its pane.
    static func rows(
        tabs: [TabModel],
        held: Set<UUID>,
        files: TurnChangedFilesStore,
        checks: [UUID: VerifyModel.PaneChecks] = [:],
        headless: [HeadlessEntry] = [],
        risks: [UUID: RiskRowSummary] = [:],
        refusals: [UUID: Refusals] = [:],
        work: [UUID: [String: JSONValue]] = [:]
    ) -> [Row] {
        func sandboxLabel(_ paneID: UUID, _ sandbox: PaneLaunch.SandboxState?) -> String? {
            sandbox.map { PaneHeaderView.sandboxLabel($0, refusals[paneID] ?? Refusals()) }
        }
        var ledBy: [UUID: TabTaskSummary] = [:]
        var workerOf: [UUID: (task: TabTaskSummary, worker: TabTaskSummary.Worker)] = [:]
        for task in tabs.compactMap(\.task) {
            ledBy[task.leadPane] = task
            for worker in task.workers {
                if let paneID = worker.paneID { workerOf[paneID] = (task, worker) }
            }
        }
        var rows: [Row] = []
        for tab in tabs {
            for pane in tab.panes where pane.paneType == .terminal {
                let telemetry = tab.paneTelemetries.first { $0.paneID == pane.id }
                let worker = workerOf[pane.id]
                let task = worker?.task ?? ledBy[pane.id]
                let approval = held.contains(pane.id)
                guard pane.agentState != .idle || telemetry != nil || task != nil
                        || pane.failedCommandAttention || approval else { continue }
                let stateBucket = AgentInbox.bucket(
                    state: pane.agentState, approvalWaiting: approval, commandFailed: pane.failedCommandAttention
                )
                // Warnings that need the person move a finished agent up; its status still says done.
                let risk = risks[pane.id]
                let bucket = AgentInbox.withRisk(stateBucket, counts: risk?.counts ?? false)
                let title = rowTitle(
                    name: pane.name,
                    workerID: worker?.worker.id,
                    workerRole: worker?.worker.role,
                    sessionTitle: pane.sessionTitle,
                    paneTitle: pane.title
                )
                var lastReply = worker?.worker.lastReply ?? ""
                if lastReply.isEmpty, let sessionTitle = pane.sessionTitle, sessionTitle != title {
                    lastReply = AutomationCoordinator.oneLine(sessionTitle)
                }
                let directory = pane.currentDirectory
                rows.append(Row(
                    paneID: pane.id,
                    parentPane: worker?.task.leadPane ?? pane.taskTag?.ledBy?.paneID,
                    bucket: bucket,
                    since: stateBucket == .failed ? pane.failedCommandAttentionChangedAt : pane.agentStateChangedAt,
                    title: title,
                    workerNote: worker.flatMap { workerNote(status: $0.worker.status) },
                    task: task.map { $0.title.isEmpty ? $0.id : "\($0.id) · \($0.title)" },
                    repo: directory.isEmpty ? "" : URL(fileURLWithPath: directory).lastPathComponent,
                    branch: pane.gitBranch.flatMap { $0.isEmpty ? nil : $0 },
                    sandbox: sandboxLabel(pane.id, pane.terminalViewController?.sandbox),
                    wasRefused: refusals[pane.id] != nil,
                    lastReply: lastReply.isEmpty ? nil : lastReply,
                    usage: telemetry?.usage,
                    cost: telemetry?.costUSD,
                    startedAt: pane.agentStartedAt,
                    files: AgentRowFiles.make(paneIDs: [pane.id], store: files),
                    checks: checks[pane.id],
                    isActive: tab.isActive && tab.activePane?.id == pane.id,
                    statusBucket: bucket == stateBucket ? nil : stateBucket,
                    risk: risk,
                    work: work[pane.id] ?? [:]
                ))
            }
        }
        let listed = Set(rows.map(\.paneID))
        let beingFixed = AgentInbox.checkoutsBeingFixed(headless.map(\.worker))
        for entry in headless where !listed.contains(entry.worker.paneID) {
            let worker = entry.worker
            let assigned = workerOf[worker.paneID]
            let approval = held.contains(worker.paneID)
            // A finished worker whose checks or warnings need someone moves up; its status still says done.
            let stateBucket = AgentInbox.bucket(state: worker.state, approvalWaiting: approval, commandFailed: false)
            let risk = risks[worker.paneID]
            let bucket = AgentInbox.withRisk(AgentInbox.withChecks(stateBucket, checks: worker.checks, beingFixed: beingFixed),
                                             counts: risk?.counts ?? false)
            let repo = worker.cwd.isEmpty ? "" : URL(fileURLWithPath: worker.cwd).lastPathComponent
            let lastReply = assigned?.worker.lastReply ?? ""
            rows.append(Row(
                paneID: worker.paneID,
                parentPane: assigned?.task.leadPane ?? entry.queueLead,
                bucket: bucket,
                since: worker.stateChangedAt,
                title: rowTitle(name: worker.name, workerID: assigned?.worker.id, workerRole: assigned?.worker.role,
                                sessionTitle: nil, paneTitle: repo),
                workerNote: assigned.flatMap { workerNote(status: $0.worker.status) },
                task: assigned.map { $0.task.title.isEmpty ? $0.task.id : "\($0.task.id) · \($0.task.title)" },
                repo: repo,
                branch: worker.branch,
                sandbox: sandboxLabel(worker.paneID, worker.sandbox),
                wasRefused: refusals[worker.paneID] != nil,
                lastReply: lastReply.isEmpty ? nil : lastReply,
                usage: entry.telemetry?.usage,
                cost: entry.telemetry?.costUSD,
                startedAt: worker.startedAt,
                checks: checks[worker.paneID],
                isActive: entry.viewing,
                headless: true,
                headlessChecks: worker.checks,
                statusBucket: bucket == stateBucket ? nil : stateBucket,
                risk: risk,
                work: work[worker.paneID] ?? [:]
            ))
        }
        return rows
    }

    /// A row's name: the pane's `--name`, else a worker's role, else its id,
    /// else the session title, else the pane's directory and branch.
    static func rowTitle(name: String?, workerID: String?, workerRole: String?, sessionTitle: String?, paneTitle: String) -> String {
        if let name, !name.isEmpty { return name }
        if let workerID { return workerRole.flatMap { $0.isEmpty ? nil : $0 } ?? workerID }
        if let sessionTitle, !sessionTitle.isEmpty { return sessionTitle }
        return paneTitle.isEmpty ? "Terminal" : paneTitle
    }

    /// What follows a worker's status when it's waiting on its lead.
    static func workerNote(status: String) -> String? {
        switch status {
        case "reported": return "reported"
        case "waiting on lead": return "asked its lead"
        default: return nil
        }
    }

    /// Brings the table to `newRows` in place: rows that went away are
    /// removed, new ones inserted, the rest moved to their place and redrawn
    /// only when their data changed. Never a full reload, so a click lands on
    /// the row it was aimed at and tooltips survive the per-second tick.
    private func apply(_ newRows: [Row]) {
        if newRows != rows {
            tableView.beginUpdates()
            let wanted = Set(newRows.map(\.paneID))
            for i in rows.indices.reversed() where !wanted.contains(rows[i].paneID) {
                rows.remove(at: i)
                tableView.removeRows(at: IndexSet(integer: i), withAnimation: [])
            }
            // Rows above `i` are final, so the row that belongs at `i` is at
            // `i` or below it, or is new.
            var changed = IndexSet()
            for (i, row) in newRows.enumerated() {
                guard let at = rows[i...].firstIndex(where: { $0.paneID == row.paneID }) else {
                    rows.insert(row, at: i)
                    tableView.insertRows(at: IndexSet(integer: i), withAnimation: [])
                    continue
                }
                if at != i {
                    rows.insert(rows.remove(at: at), at: i)
                    tableView.moveRow(at: at, to: i)
                }
                if rows[i] != row {
                    rows[i] = row
                    changed.insert(i)
                }
            }
            tableView.endUpdates()
            if !changed.isEmpty {
                tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
                tableView.noteHeightOfRows(withIndexesChanged: changed)
            }
        }
        emptyLabel.isHidden = !rows.isEmpty || !ApprovalQueue.shared.pending.isEmpty
        followActivePane()
        refreshElapsedInPlace()
    }

    /// Selects the active tab's focused pane when it changes (Ctrl+Tab, a
    /// click on a pane), leaving a row picked with the arrow keys alone
    /// otherwise.
    private func followActivePane() {
        let active = rows.first(where: \.isActive)?.paneID
        guard active != followedActivePane else { return }
        followedActivePane = active
        guard let active, let index = rows.firstIndex(where: { $0.paneID == active }) else { return }
        if tableView.selectedRow != index {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            tableView.scrollRowToVisible(index)
        }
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
    /// cards are left alone so their expanded diff persists.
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
            let card = ApprovalCardView(
                approval: entry,
                paneLabel: paneLabel(forPane: entry.paneID),
                contextLines: { [weak self] in
                    guard let self, let delegate = self.delegate else { return DiffConfig().contextLines }
                    return delegate.agentDashboardDiffContextLines(self)
                }
            ) { outcome in
                ApprovalQueue.shared.resolve(id: entry.id, outcome: outcome)
            }
            approvalCards[entry.id] = card
            approvalsStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: approvalsStack.widthAnchor).isActive = true
        }

        for entry in pending {
            approvalCards[entry.id]?.canResolve = ApprovalQueue.shared.canResolve(entry)
            approvalCards[entry.id]?.refreshElapsed()
        }
    }

    /// Display label for the pane an approval came from: the owning tab's
    /// title, with the pane's name, or its short id when the tab is split.
    private func paneLabel(forPane paneID: UUID?) -> String {
        guard let paneID,
              let tabs = delegate?.agentDashboardTabs(self),
              let tab = tabs.first(where: { $0.panes.contains { $0.id == paneID } }),
              let pane = tab.panes.first(where: { $0.id == paneID }) else {
            return "Unknown pane"
        }
        if let name = pane.name, !name.isEmpty { return "\(tab.title) · \(name)" }
        return tab.panes.count > 1 ? "\(tab.title) · #\(pane.shortID)" : tab.title
    }

    /// Updates each visible row's status and time-running labels from its
    /// data, without rebuilding the cell.
    private func refreshElapsedInPlace() {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        for row in visible.location ..< (visible.location + visible.length) {
            guard row < rows.count,
                  let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
            let rowData = rows[row]
            (cell.viewWithTag(Self.detailLabelTag) as? NSTextField)?.stringValue = Self.statusText(rowData)
            (cell.viewWithTag(Self.runningLabelTag) as? NSTextField)?.stringValue = Self.runningText(rowData)
            let workFor = Self.workForText(rowData)
            if let label = cell.viewWithTag(Self.workForLabelTag) as? NSTextField, label.stringValue != workFor {
                label.stringValue = workFor
                label.toolTip = workFor
            }
        }
    }

    @objc private func rowClicked() {
        clicked(row: tableView.clickedRow, at: NSApp.currentEvent?.locationInWindow)
    }

    /// A click in `row`, at `point` in the window. Internal for unit tests.
    func clicked(row: Int, at point: NSPoint?) {
        guard row >= 0 && row < rows.count else { return }
        let files = rows[row].files
        if clickedLine(row: row, identifier: Self.filesLineIdentifier, at: point), let paneID = files.paneID,
           let root = files.repositoryRoot {
            delegate?.agentDashboard(self, didRequestTurnChangesIn: root, followingPane: paneID, focusedFilePath: nil)
            return
        }
        if rows[row].keptProof != nil || (rows[row].proof != nil && clickedLine(row: row, identifier: Self.proofLineIdentifier, at: point)) {
            proofCenter.showCard(paneID: rows[row].paneID, over: view.window)
            return
        }
        if let kept = rows[row].workerProofs.first(where: { clickedLine(row: row, identifier: Self.workerProofIdentifier($0), at: point) }) {
            proofCenter.showCard(paneID: kept.paneID, over: view.window)
            return
        }
        if rows[row].risk != nil, clickedLine(row: row, identifier: Self.riskLineIdentifier, at: point) {
            showRiskyChanges(rows[row])
            return
        }
        // Asks about the verify.toml; cortlandd runs the checks once it's allowed.
        if let checks = rows[row].headlessChecks, checks.state == "approval", !checks.root.isEmpty,
           clickedLine(row: row, identifier: Self.checksLineIdentifier, at: point) {
            VerifyModel.shared?.review(checks.root, answerOnly: true)
            return
        }
        open(rows[row], keep: false)
    }

    /// The row's risky changes, each with Show change and Ignore.
    private func showRiskyChanges(_ row: Row) {
        guard let window = view.window else { return }
        riskPanel?.close()
        let panel = RiskWarningsPanel(paneID: row.paneID, agentName: row.title)
        panel.onShowChange = { [weak self] warning in
            guard let self else { return }
            self.delegate?.agentDashboard(self, showRiskyChangeIn: warning.root, path: warning.finding.path,
                                          line: warning.finding.line, followingPane: row.paneID)
        }
        panel.onClose = { [weak self] in self?.riskPanel = nil }
        riskPanel = panel
        panel.show(over: window)
    }

    /// Enter on the selected row focuses its pane, or shows a headless
    /// worker in the agent view; Cmd+Return keeps a headless one in a tab.
    private func openSelectedRow(keep: Bool) {
        let row = tableView.selectedRow
        guard row >= 0 && row < rows.count else { return }
        if rows[row].keptProof != nil { return proofCenter.showCard(paneID: rows[row].paneID, over: view.window) }
        open(rows[row], keep: keep)
    }

    private func open(_ row: Row, keep: Bool) {
        if row.headless {
            delegate?.agentDashboard(self, didOpenHeadless: row.paneID, title: row.title, keep: keep)
        } else {
            delegate?.agentDashboard(self, didSelectPane: row.paneID)
        }
    }

    /// Whether the click in `row`, at `point` in the window, landed on its line with `identifier` ("N
    /// files changed", or a headless worker's checks).
    private func clickedLine(row: Int, identifier: String, at point: NSPoint?) -> Bool {
        guard let point,
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false),
              let line = Self.descendant(of: cell, identifier: identifier) else { return false }
        return line.bounds.contains(line.convert(point, from: nil))
    }

    private static func descendant(of view: NSView, identifier: String) -> NSView? {
        for sub in view.subviews {
            if sub.identifier?.rawValue == identifier { return sub }
            if let found = descendant(of: sub, identifier: identifier) { return found }
        }
        return nil
    }

    // MARK: - Row text

    /// A proof card's "Proof ready · Fixed RSS dates · checks passed", or the
    /// plain line. Internal for unit tests.
    static func proofText(_ proof: ProofInbox.Row) -> String {
        guard proof.level == .card else { return proof.line }
        let title = proof.title.isEmpty ? Proof.cardTitle(proofSent: proof.proofSent) : proof.title
        return proof.line.isEmpty ? title : "\(title) · \(proof.line)"
    }

    /// A kept proof on its lead's row: "Proof ready · from impl · Mac agent
    /// inbox · Fixed RSS dates · checks passed". Internal for unit tests.
    static func workerProofText(_ kept: ProofCenter.Kept) -> String {
        let title = kept.row.title.isEmpty ? Proof.cardTitle(proofSent: kept.row.proofSent) : kept.row.title
        return [title, "from \(kept.task?.label ?? kept.agent)", kept.row.line].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "Needs input · 12s", or what it's doing in place of "Working" when it
    /// says ("Running tests · 6m"), "· reported" after a worker waiting on its
    /// lead, then the task on a top row. Internal for unit tests.
    static func statusText(_ row: Row, now: Date = Date()) -> String {
        if let kept = row.keptProof {
            return kept.task != nil || kept.tab.isEmpty ? "Pane closed" : "Pane closed · was in tab “\(kept.tab)”"
        }
        let bucket = row.statusBucket ?? row.bucket
        var status = bucketWord(bucket)
        if bucket != .approval && bucket != .quiet { status += " · \(elapsedString(since: row.since, now: now))" }
        // One with no pane that's quiet hasn't started.
        if bucket == .working || (bucket == .quiet && !row.headless) {
            let doing = QueueNext.doingText(row.work["doing"]?.objectValue ?? [:], nowMs: Int64(now.timeIntervalSince1970 * 1000))
            if !doing.isEmpty { status = doing }
        }
        if let note = row.workerNote { status += " · \(note)" }
        // The task, once: on its lead, or on a worker whose lead isn't listed.
        // A queue item's own is what the line under this says.
        let said = ["working", "reviewing"].contains(row.work["for"]?.objectValue?["as"]?.stringValue)
        if row.depth == 0, !said, let task = row.task { status += "  ·  \(task)" }
        return status
    }

    /// What it's for, "Working on qczcd · Stop the timeout"; empty when Cortland
    /// doesn't know. Internal for unit tests.
    static func workForText(_ row: Row, now: Date = Date()) -> String {
        QueueNext.workForText(row.work, nowMs: Int64(now.timeIntervalSince1970 * 1000))
    }

    /// "cortland ⎇ main  ·  opus-4.8 · $0.36 · 7t": repo and branch, then the
    /// model, cost and turns. A worker row keeps its branch and cost only.
    /// Internal for unit tests.
    static func placeAndUsageText(_ row: Row) -> String {
        let nested = row.depth > 0
        let place = nested
            ? (row.branch.map { "⎇ \($0)" } ?? "")
            : [row.repo, row.branch ?? ""].filter { !$0.isEmpty }.joined(separator: " ⎇ ")
        var usage: [String] = []
        if let billed = row.usage, billed.assistantResponses > 0 {
            if let model = billed.model { usage.append(TelemetryFormat.shortModel(model)) }
            if let cost = row.cost { usage.append(TelemetryFormat.cost(cost)) }
            if !nested { usage.append("\(billed.userPrompts)t") }
        }
        return [place, usage.joined(separator: " · ")].filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }

    /// "⚠ possible Stripe key in pay.ts:14  ·  +2 more". Internal for unit tests.
    static func riskText(_ risk: RiskRowSummary) -> String {
        "⚠ " + risk.text + (risk.more > 0 ? "  ·  +\(risk.more) more" : "")
    }

    /// How long its agent has been running, or "" before one reported.
    private static func runningText(_ row: Row) -> String {
        row.startedAt.map { elapsedString(since: $0) } ?? ""
    }

    /// "○" for a worker with no pane, else "●". Internal for unit tests.
    static func dotText(_ row: Row) -> String { row.headless ? "○" : "●" }

    /// What a row says its agent is doing; the queue panel says it of a lead too.
    static func bucketWord(_ bucket: AgentInbox.Bucket) -> String {
        switch bucket {
        case .asking: return "Needs input"
        case .approval: return "Edit waiting for review"
        case .failed: return "Command failed"
        case .done: return "Done"
        case .working: return "Working"
        case .quiet: return "Idle"
        }
    }

    static func bucketColor(_ bucket: AgentInbox.Bucket) -> NSColor {
        switch bucket {
        case .asking: return AppTheme.success
        case .approval: return AppTheme.peach
        case .failed: return AppTheme.error
        case .done: return AppTheme.accent
        case .working: return AppTheme.warning
        case .quiet: return AppTheme.mutedText
        }
    }

    static func elapsedString(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds % 3600) / 60)m"
    }

    /// Full usage breakdown for the usage line's tooltip.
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
    /// The fonts of a row's lines; a worker row's are a size smaller.
    private static func fonts(nested: Bool) -> (title: NSFont, line: NSFont, reply: NSFont, running: NSFont) {
        let line = SidebarText.font(nested ? 10 : 11)
        return (
            SidebarText.font(nested ? 12 : 13, weight: .medium),
            line,
            NSFontManager.shared.convert(line, toHaveTrait: .italicFontMask),
            SidebarText.monoDigits(10, weight: .regular)
        )
    }

    /// Height of a one-line label in `font`.
    private static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// The lines a row shows below its title, in order.
    private enum Line { case status, workFor, placeAndUsage, sandbox, reply, files, headlessChecks, risk, proof, workerProof(ProofCenter.Kept), contextBar }

    private static func lines(for row: Row) -> [Line] {
        let nested = row.depth > 0
        var lines: [Line] = [.status]
        if !workForText(row).isEmpty { lines.append(.workFor) }
        if !placeAndUsageText(row).isEmpty { lines.append(.placeAndUsage) }
        if row.sandbox != nil { lines.append(.sandbox) }
        if row.lastReply != nil { lines.append(.reply) }
        if !nested && row.files.count > 0 { lines.append(.files) }
        if row.headlessChecks != nil { lines.append(.headlessChecks) }
        if row.risk != nil { lines.append(.risk) }
        if row.proof != nil { lines.append(.proof) }
        lines += row.workerProofs.map(Line.workerProof)
        if row.usage?.contextFraction() != nil { lines.append(.contextBar) }
        return lines
    }

    /// The thin bar a worker row gets, and the full one with its gap above.
    private static func contextBarHeight(nested: Bool) -> CGFloat { nested ? 2 : 4 }
    private static func contextBarGap(nested: Bool) -> CGFloat { nested ? 2 : 5 }

    /// A row's height from the lines it shows. Internal for unit tests.
    static func rowHeight(_ row: Row) -> CGFloat {
        let nested = row.depth > 0
        let fonts = fonts(nested: nested)
        let spacing: CGFloat = nested ? 1 : 2
        var height: CGFloat = (nested ? 3 : 5) + lineHeight(fonts.title) + (nested ? 5 : 8)
        for line in lines(for: row) {
            switch line {
            case .status, .workFor, .placeAndUsage, .sandbox: height += spacing + lineHeight(fonts.line)
            case .reply: height += spacing + lineHeight(fonts.reply)
            case .files, .headlessChecks, .risk, .proof, .workerProof: height += spacing + lineHeight(SidebarText.font(11))
            case .contextBar: height += contextBarGap(nested: nested) + contextBarHeight(nested: nested)
            }
        }
        return height
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count else { return SidebarText.size(42) }
        return Self.rowHeight(rows[row])
    }

    /// Where a group's tree line runs: down the middle of a top row's dot.
    private static var treeX: CGFloat {
        let dot = NSTextField(labelWithString: "●")
        dot.font = SidebarText.font(10)
        return 10 + (dot.intrinsicContentSize.width / 2).rounded(.down)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let rowData = rows[row]
        let nested = rowData.depth > 0
        let fonts = Self.fonts(nested: nested)
        let tone = Self.bucketColor(rowData.bucket)

        let cell = NSTableCellView()
        cell.wantsLayer = true

        if rowData.isActive {
            cell.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.04).cgColor

            let accent = NSView()
            accent.wantsLayer = true
            accent.layer?.backgroundColor = tone.withAlphaComponent(0.7).cgColor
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

        // A hollow dot: a worker with no pane.
        let dot = NSTextField(labelWithString: Self.dotText(rowData))
        dot.font = SidebarText.font(nested ? 9 : 10)
        dot.textColor = tone
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.setContentHuggingPriority(.required, for: .horizontal)
        cell.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: nested ? 26 : 10),
            // Level with the title, whose top is at 3 or 5.
            dot.topAnchor.constraint(equalTo: cell.topAnchor, constant: nested ? 3 + SidebarText.size(1) : 5 + SidebarText.size(2))
        ])
        addTreeLines(to: cell, row: rowData, dot: dot)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = nested ? 1 : 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: cell.topAnchor, constant: nested ? 3 : 5)
        ])

        func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = font
            field.textColor = color
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return field
        }
        func addFullWidth(_ view: NSView) {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // Its name, with the time it has been running on the right.
        let titleRow = NSView()
        let titleLabel = label(rowData.title, font: fonts.title, color: AppTheme.primaryText)
        titleLabel.toolTip = rowData.title
        let running = label(Self.runningText(rowData), font: fonts.running, color: AppTheme.secondaryText)
        running.tag = Self.runningLabelTag
        running.setContentCompressionResistancePriority(.required, for: .horizontal)
        running.setContentHuggingPriority(.required, for: .horizontal)
        for view in [titleLabel, running] {
            view.translatesAutoresizingMaskIntoConstraints = false
            titleRow.addSubview(view)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor),
            titleLabel.topAnchor.constraint(equalTo: titleRow.topAnchor),
            titleLabel.bottomAnchor.constraint(equalTo: titleRow.bottomAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: running.leadingAnchor, constant: -6),
            running.trailingAnchor.constraint(equalTo: titleRow.trailingAnchor),
            running.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor)
        ])
        addFullWidth(titleRow)

        var previous: NSView = titleRow
        for line in Self.lines(for: rowData) {
            let view: NSView
            switch line {
            case .status:
                let status = label(Self.statusText(rowData), font: fonts.line, color: rowData.bucket == .quiet ? AppTheme.secondaryText : tone)
                status.tag = Self.detailLabelTag
                view = status
            case .workFor:
                let workFor = label(Self.workForText(rowData), font: fonts.line, color: AppTheme.secondaryText)
                workFor.toolTip = workFor.stringValue
                workFor.tag = Self.workForLabelTag
                view = workFor
            case .placeAndUsage:
                let usage = label(Self.placeAndUsageText(rowData), font: fonts.line, color: AppTheme.secondaryText)
                usage.toolTip = rowData.usage.map(Self.telemetryTooltip)
                view = usage
            case .sandbox:
                view = label(rowData.sandbox ?? "", font: fonts.line, color: rowData.wasRefused ? AppTheme.warning : AppTheme.secondaryText)
                if rowData.wasRefused { view.toolTip = "Its pane's label lists the hosts, and how to allow each" }
            case .reply:
                view = label("“\(rowData.lastReply ?? "")”", font: fonts.reply, color: AppTheme.secondaryText)
            case .files:
                let count = rowData.files.count
                let files = label(
                    count == 1 ? "1 file changed" : "\(count) files changed",
                    font: SidebarText.font(11),
                    color: AppTheme.secondaryText
                )
                // Its checks: "1 check failed" in red, "checks running" in
                // amber, "checks passed" in the line's own secondary colour.
                if let checks = rowData.checks {
                    let font = SidebarText.font(11)
                    let text = NSMutableAttributedString(string: files.stringValue, attributes: [.font: font, .foregroundColor: AppTheme.secondaryText])
                    text.append(NSAttributedString(string: "  \u{00B7}  ", attributes: [.font: font, .foregroundColor: AppTheme.mutedText]))
                    let color = checks.state == .failed ? AppTheme.error : checks.state == .running ? AppTheme.warning : AppTheme.secondaryText
                    text.append(NSAttributedString(string: VerifySummary.paneText(checks), attributes: [.font: font, .foregroundColor: color]))
                    files.attributedStringValue = text
                }
                files.identifier = NSUserInterfaceItemIdentifier(Self.filesLineIdentifier)
                files.toolTip = "Open this turn's changes"
                view = files
            case .headlessChecks:
                guard let checks = rowData.headlessChecks else { continue }
                let line = label(checks.text, font: SidebarText.font(11), color: Self.checksColor(checks))
                line.toolTip = checks.state == "approval"
                    ? "Answer the question about this repository's .cortland/verify.toml"
                    : checks.reason.isEmpty ? nil : checks.reason
                line.identifier = NSUserInterfaceItemIdentifier(Self.checksLineIdentifier)
                view = line
            case .risk:
                guard let risk = rowData.risk else { continue }
                let line = label(Self.riskText(risk), font: SidebarText.font(11),
                                 color: risk.counts ? AppTheme.error : AppTheme.warning)
                line.toolTip = "Risky changes: show them, and ignore the ones you expected"
                line.identifier = NSUserInterfaceItemIdentifier(Self.riskLineIdentifier)
                view = line
            case .proof:
                guard let proof = rowData.proof else { continue }
                let card = proof.level == .card
                let line = label(Self.proofText(proof), font: SidebarText.font(11, weight: card ? .semibold : .regular),
                                 color: card ? AppTheme.accent : AppTheme.secondaryText)
                line.toolTip = card ? "Open the proof card" + (proof.why.isEmpty ? "" : ": shown because \(proof.why)")
                    : "Open the proof"
                line.identifier = NSUserInterfaceItemIdentifier(Self.proofLineIdentifier)
                view = line
            case .workerProof(let kept):
                let text = Self.workerProofText(kept)
                let line = label(text, font: SidebarText.font(11, weight: .semibold), color: AppTheme.accent)
                line.toolTip = "\(text)\nIts pane has closed. Open the proof card"
                line.identifier = NSUserInterfaceItemIdentifier(Self.workerProofIdentifier(kept))
                view = line
            case .contextBar:
                guard let usage = rowData.usage, let fraction = usage.contextFraction() else { continue }
                let bar = Self.makeContextBar(fraction: fraction, height: Self.contextBarHeight(nested: nested))
                bar.toolTip = Self.contextTooltip(usage)
                stack.setCustomSpacing(Self.contextBarGap(nested: nested), after: previous)
                view = bar
            }
            addFullWidth(view)
            previous = view
        }

        return cell
    }

    /// A group's tree: down from a lead's dot to the bottom of its row,
    /// through each worker row, ending at the last worker's dot, with a short
    /// tick into each worker's dot.
    private func addTreeLines(to cell: NSView, row: Row, dot: NSView) {
        let color = AppTheme.mutedText.withAlphaComponent(0.45).cgColor
        func line() -> NSView {
            let view = NSView()
            view.wantsLayer = true
            view.layer?.backgroundColor = color
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
            return view
        }
        if row.depth == 0 {
            guard row.children > 0 else { return }
            let down = line()
            NSLayoutConstraint.activate([
                down.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.treeX),
                down.widthAnchor.constraint(equalToConstant: 1),
                down.topAnchor.constraint(equalTo: dot.bottomAnchor),
                down.bottomAnchor.constraint(equalTo: cell.bottomAnchor)
            ])
            return
        }
        let down = line()
        let tick = line()
        NSLayoutConstraint.activate([
            down.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.treeX),
            down.widthAnchor.constraint(equalToConstant: 1),
            down.topAnchor.constraint(equalTo: cell.topAnchor),
            row.groupLast
                ? down.bottomAnchor.constraint(equalTo: dot.centerYAnchor)
                : down.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
            tick.leadingAnchor.constraint(equalTo: down.leadingAnchor),
            tick.trailingAnchor.constraint(equalTo: dot.leadingAnchor, constant: -2),
            tick.heightAnchor.constraint(equalToConstant: 1),
            tick.centerYAnchor.constraint(equalTo: dot.centerYAnchor)
        ])
    }

    // MARK: - Context bar

    /// A thin two-layer bar (muted track + colored fill) whose fill spans
    /// `fraction` of the width. Color shifts green→yellow→red as it fills.
    private static func makeContextBar(fraction: Double, height: CGFloat) -> NSView {
        let track = NSView()
        track.wantsLayer = true
        track.layer?.backgroundColor = AppTheme.divider.withAlphaComponent(0.6).cgColor
        track.layer?.cornerRadius = height / 2

        let fill = NSView()
        fill.wantsLayer = true
        fill.layer?.backgroundColor = contextBarColor(fraction).cgColor
        fill.layer?.cornerRadius = height / 2
        fill.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(fill)
        track.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            track.heightAnchor.constraint(equalToConstant: height),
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

/// The inbox's table: Enter opens the selected row, Cmd+Return keeps a
/// headless worker in a tab, Esc closes the agent view.
private final class InboxTableView: NSTableView {
    /// With `keep` for Cmd+Return.
    var onEnter: ((_ keep: Bool) -> Void)?
    /// True when it closed something.
    var onEscape: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        // Return and keypad Enter, with no modifiers or Cmd.
        if event.keyCode == 36 || event.keyCode == 76, modifiers.isEmpty || modifiers == .command {
            onEnter?(modifiers == .command)
            return
        }
        if event.keyCode == 53, modifiers.isEmpty, onEscape?() == true { return }
        super.keyDown(with: event)
    }

    /// Cmd+Return reaches the menus first, as a key equivalent.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if window?.firstResponder === self, event.type == .keyDown,
           event.keyCode == 36 || event.keyCode == 76, modifiers == .command {
            onEnter?(true)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Approval card

/// One queued edit in the approvals section: file name, folder, why it's asking,
/// originating pane and elapsed wait, an expandable inline diff, and the
/// approve/reject controls. The words and their order are the Linux app's too.
/// Resolving reports the outcome and the card's removal follows from the queue
/// change.
/// Internal for unit tests.
final class ApprovalCardView: NSView {
    private let approval: PendingApproval
    private let onResolve: (ApprovalOutcome) -> Void
    /// `[diff] context_lines` now.
    private let contextLines: () -> Int

    private let metaLabel = NSTextField(labelWithString: "")
    private let paneLabel: String
    private let diffButton = NSButton(title: "Show diff", target: nil, action: nil)
    private let stack = NSStackView()
    private var diffScroll: NSScrollView?
    /// Those that answer it.
    private var answerButtons: [NSButton] = []
    /// Off while nobody can take the answer.
    var canResolve = true {
        didSet { answerButtons.forEach { $0.isEnabled = canResolve } }
    }

    /// The "Approve and remember…" menu.
    private static let rememberScopes: [(title: String, scope: RememberScope)] = [
        ("This file, while this pane is open", .file),
        ("This folder, while this pane is open", .folder),
        ("Every edit in this pane, while it's open", .session)
    ]

    init(approval: PendingApproval, paneLabel: String, contextLines: @escaping () -> Int,
         onResolve: @escaping (ApprovalOutcome) -> Void) {
        self.approval = approval
        self.contextLines = contextLines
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
        fileLabel.font = SidebarText.mono(12, weight: .semibold)
        fileLabel.textColor = AppTheme.primaryText
        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.toolTip = approval.path

        let folder = (approval.path as NSString).deletingLastPathComponent
        let folderLabel = NSTextField(labelWithString: (folder as NSString).abbreviatingWithTildeInPath)
        folderLabel.font = SidebarText.font(10)
        folderLabel.textColor = AppTheme.mutedText
        folderLabel.lineBreakMode = .byTruncatingMiddle
        folderLabel.toolTip = folder

        let reasonLabel = NSTextField(wrappingLabelWithString: approval.reason?.text ?? "")
        reasonLabel.font = SidebarText.font(11)
        reasonLabel.textColor = AppTheme.secondaryText
        reasonLabel.isSelectable = false
        reasonLabel.isHidden = approval.reason == nil

        metaLabel.font = SidebarText.font(11)
        metaLabel.textColor = AppTheme.secondaryText
        metaLabel.lineBreakMode = .byTruncatingTail
        refreshElapsed()

        diffButton.target = self
        diffButton.action = #selector(toggleDiff)
        diffButton.bezelStyle = .inline
        diffButton.controlSize = SidebarText.controlSize(.small, text: 11)
        diffButton.font = SidebarText.font(11)

        let rejectButton = NSButton(title: "Reject", target: self, action: #selector(rejectClicked))
        AppTheme.styleButton(rejectButton, fontSize: SidebarText.size(12), controlSize: SidebarText.controlSize(.small, text: 12))

        let approveButton = QueueActionButton("Approve", primary: true, inSidebar: true, target: self, action: #selector(approveClicked))

        answerButtons = [rejectButton, approveButton]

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
        stack.addArrangedSubview(folderLabel)
        // Cut to the card's width rather than spill out of it.
        for label in [fileLabel, folderLabel, metaLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        stack.addArrangedSubview(reasonLabel)
        stack.addArrangedSubview(metaLabel)
        stack.addArrangedSubview(buttonRow)
        // `always_ask` outranks every remembered grant in policy, so there a
        // grant would do nothing.
        if !approval.isAlwaysAsk {
            let rememberButton = NSButton(title: "Approve and remember…", target: self, action: #selector(showRememberMenu(_:)))
            rememberButton.isBordered = false
            rememberButton.font = SidebarText.font(11)
            rememberButton.contentTintColor = AppTheme.secondaryText
            rememberButton.refusesFirstResponder = true
            answerButtons.append(rememberButton)
            stack.addArrangedSubview(rememberButton)
        }
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            folderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            reasonLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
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
        onResolve(ApprovalOutcome(accepted: true, remember: .none))
    }

    @objc private func showRememberMenu(_ sender: NSButton) {
        rememberMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 2), in: sender)
    }

    /// Internal for unit tests.
    func rememberMenu() -> NSMenu {
        let menu = NSMenu()
        for (index, entry) in Self.rememberScopes.enumerated() {
            let item = NSMenuItem(title: entry.title, action: #selector(approveAndRemember(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            menu.addItem(item)
        }
        return menu
    }

    @objc private func approveAndRemember(_ item: NSMenuItem) {
        guard let entry = Self.rememberScopes[safe: item.tag] else { return }
        onResolve(ApprovalOutcome(accepted: true, remember: entry.scope))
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

        // Below the buttons, above the card's bottom inset.
        stack.addArrangedSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.heightAnchor.constraint(equalToConstant: 200),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
        diffScroll = scroll

        if approval.isTruncated {
            let notice = NSAttributedString(
                string: "Edit is too large to display in full.",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            )
            textView.textStorage?.setAttributedString(notice)
            return
        }

        let (old, new, path, context) = (approval.old, approval.new, approval.path, contextLines())
        DispatchQueue.global(qos: .userInitiated).async { [weak textView] in
            let diffText = UnifiedDiff.text(old: old, new: new, path: path, context: context)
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
