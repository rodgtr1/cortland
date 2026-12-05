import Cocoa

/// Agent a new worktree can be launched with from the create sheet. `argv` is
/// the command typed into the new pane, or nil for a plain terminal.
enum WorktreeAgent: String, CaseIterable {
    case none = "None"
    case claude = "Claude"
    case codex = "Codex"
    case pi = "Pi"

    var argv: [String]? {
        switch self {
        case .none: return nil
        case .claude: return ["claude"]
        case .codex: return ["codex"]
        case .pi: return ["pi"]
        }
    }
}

protocol WorktreesPanelDelegate: AnyObject {
    /// Repository root for the active tab's pane, or nil when it isn't in a git
    /// repo (drives the "No repository" empty state).
    func worktreesPanelActiveRepoRoot(_ panel: WorktreesPanelViewController) -> String?
    /// All tabs, for mapping each worktree to a pane and its agent state.
    func worktreesPanelTabs(_ panel: WorktreesPanelViewController) -> [TabModel]
    /// Open or focus a pane sitting in `path` (or open a new terminal there).
    func worktreesPanel(_ panel: WorktreesPanelViewController, didRequestOpenWorktree path: String)
    /// Open the uncommitted-changes view for the worktree at `path`.
    func worktreesPanel(_ panel: WorktreesPanelViewController, didRequestDiffForWorktree path: String)
    /// Create a worktree for `branch`, optionally launching `agent` in its pane.
    func worktreesPanel(_ panel: WorktreesPanelViewController, didRequestCreateBranch branch: String, agent: WorktreeAgent)
    /// Remove the worktree registered for `branch`; `force` overrides the
    /// dirty/locked guard. The panel has already confirmed with the user.
    func worktreesPanel(_ panel: WorktreesPanelViewController, didRequestRemoveBranch branch: String, force: Bool)
    /// Merge `branch`'s worktree into the primary checkout, first staging all and
    /// committing in `worktreePath` when `commitMessage` is set. The panel has
    /// already confirmed with the user; the dirty/conflict guards live in the
    /// service. `completion` runs on the main thread with the outcome.
    func worktreesPanel(
        _ panel: WorktreesPanelViewController,
        didRequestMergeBranch branch: String,
        worktreePath: String,
        commitMessage: String?,
        completion: @escaping @MainActor (WorktreeMergeOutcome) -> Void
    )
    /// A worktree row was selected (single click): point the git panel at that
    /// checkout so flipping to the Git panel shows its status + vs-main changes.
    func worktreesPanel(_ panel: WorktreesPanelViewController, didSelectWorktree path: String)
}

/// Sidebar panel listing the active repo's git worktrees — the human cockpit
/// over `WorktreeService`. Shows each checkout's branch, agent state (from a
/// pane sitting in it), and dirty/conflicted summary, and offers open/focus,
/// diff, create, and guarded remove. Data is discovered live from git each
/// refresh (no store); git always runs off the main thread, and the panel
/// refreshes on demand rather than polling.
final class WorktreesPanelViewController: NSViewController {
    weak var delegate: WorktreesPanelDelegate?

    private var tableView: NSTableView!
    private var scrollView: NSScrollView!
    private var emptyLabel: NSTextField!
    private var themeObserver: ThemeObserver?

    /// Coalesces refresh bursts (e.g. a flurry of editor saves) into one git pass.
    private var pendingReload: DispatchWorkItem?
    /// Monotonic token so a slow background load can't overwrite a newer one.
    private var loadGeneration = 0

    // Merge progress and result, shown between the toolbar and the list.
    private var messageStack: NSStackView!
    private var activityRow: NSStackView!
    private var spinner: NSProgressIndicator!
    private var activityLabel: NSTextField!
    private var messageLabel: NSTextField!
    private var detailLabel: NSTextField!
    private var removeOfferRow: NSStackView!
    private var removeOfferButton: NSButton!
    private enum MessageKind { case ok, error }
    private var message = ""
    private var messageDetail = ""
    private var messageKind: MessageKind?
    /// The primary checkout of the repository the message is about; it's
    /// dropped once the panel shows a different repository.
    private var messageRoot: String?
    /// Primary checkout of the repository the rows were last loaded for.
    private var primaryRoot: String?
    private var activity: String?
    /// Primary checkout of the repository the running merge is in; the
    /// spinner shows only while the panel shows that repository.
    private var activityRoot: String?
    private var runningMerges = 0
    /// Branch offered for removal after its merge landed.
    private var removeOfferBranch: String?
    private var okDismissWork: DispatchWorkItem?

    private var commitMessageConfig = CommitMessageConfig()
    private let commitMessageGenerator = CommitMessageGenerator()
    private var isGeneratingCommitMessage = false
    /// Bumped when the merge sheet closes, so a draft still running for it
    /// can't hold the next sheet on "Drafting…".
    private var draftRequestID = 0
    /// The merge sheet while it's open, so a late draft can find it.
    private var mergeSheet: MergeSheet?

    nonisolated private struct Row: Equatable, Sendable {
        let branch: String?
        let path: String
        let agentState: AgentState?
        let summary: WorktreeStatusSummary
        let hasPane: Bool
        let isPrimary: Bool

        var displayName: String { branch ?? URL(fileURLWithPath: path).lastPathComponent }
    }
    private var rows: [Row] = []

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupViews()
        themeObserver = ThemeObserver { [weak self] in self?.applyThemeColors() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(scheduleReload), name: .paneAgentStateChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(scheduleReload), name: .editorModifiedStateChanged, object: nil
        )
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewWillAppear() {
        super.viewWillAppear()
        reload()
    }

    // MARK: - Layout

    private func setupViews() {
        let toolbar = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        let createButton = makeToolbarButton(symbol: "plus", tooltip: "New worktree…", action: #selector(createClicked))
        let refreshButton = makeToolbarButton(symbol: "arrow.clockwise", tooltip: "Refresh", action: #selector(refreshClicked))
        toolbar.addSubview(createButton)
        toolbar.addSubview(refreshButton)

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
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.menu = makeContextMenu()
        if #available(macOS 12.0, *) { tableView.style = .plain }

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("WorktreeColumn"))
        column.isEditable = false
        tableView.addTableColumn(column)
        scrollView.documentView = tableView

        emptyLabel = NSTextField(labelWithString: "No repository.\nOpen a pane inside a git repo\nto see its worktrees.")
        emptyLabel.font = NSFont.systemFont(ofSize: 12)
        emptyLabel.textColor = AppTheme.mutedText
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 0
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        setupMessageArea()

        view.addSubview(toolbar)
        view.addSubview(messageStack)
        view.addSubview(scrollView)
        view.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: view.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 30),
            refreshButton.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -8),
            refreshButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            createButton.trailingAnchor.constraint(equalTo: refreshButton.leadingAnchor, constant: -6),
            createButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            messageStack.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            messageStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            messageStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: messageStack.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: messageStack.bottomAnchor, constant: 20),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12)
        ])
    }

    private func setupMessageArea() {
        spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        activityLabel = NSTextField(labelWithString: "")
        activityLabel.font = NSFont.systemFont(ofSize: 11)
        activityLabel.textColor = AppTheme.mutedText
        activityLabel.lineBreakMode = .byTruncatingTail
        activityRow = NSStackView(views: [spinner, activityLabel])
        activityRow.orientation = .horizontal
        activityRow.spacing = 6

        messageLabel = NSTextField(wrappingLabelWithString: "")
        messageLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        detailLabel = NSTextField(wrappingLabelWithString: "")
        detailLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        detailLabel.textColor = AppTheme.mutedText
        detailLabel.maximumNumberOfLines = 12
        detailLabel.isSelectable = false
        // Click the message to dismiss it, as on Linux.
        for label in [messageLabel!, detailLabel!] {
            label.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(messageClicked)))
        }

        removeOfferButton = NSButton(title: "", target: self, action: #selector(removeOfferClicked))
        removeOfferButton.bezelStyle = .rounded
        removeOfferButton.controlSize = .small
        removeOfferButton.font = NSFont.systemFont(ofSize: 11)
        removeOfferRow = NSStackView(views: [removeOfferButton])
        removeOfferRow.orientation = .horizontal

        messageStack = NSStackView(views: [activityRow, messageLabel, detailLabel, removeOfferRow])
        messageStack.translatesAutoresizingMaskIntoConstraints = false
        messageStack.orientation = .vertical
        messageStack.alignment = .width
        messageStack.spacing = 3
        renderMessage()
    }

    private func makeToolbarButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.contentTintColor = AppTheme.mutedText
        button.toolTip = tooltip
        button.target = self
        button.action = action
        return button
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }

    private func applyThemeColors() {
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        scrollView?.backgroundColor = AppTheme.sidebarBackground
        tableView?.backgroundColor = AppTheme.sidebarBackground
        emptyLabel?.textColor = AppTheme.mutedText
        tableView?.reloadData()
        if messageStack != nil { renderMessage() }
    }

    func applyCommitMessageConfig(_ config: CommitMessageConfig) {
        commitMessageConfig = config
        mergeSheet?.syncGenerateButton(isGenerating: isGeneratingCommitMessage)
    }

    // MARK: - Merge progress and result

    private func setMessage(_ text: String, root: String?, kind: MessageKind? = nil, detail: String = "") {
        messageRoot = root
        message = text
        messageKind = kind
        messageDetail = detail
        // Only a success line keeps the remove offer.
        if kind != .ok { removeOfferBranch = nil }
        okDismissWork?.cancel()
        okDismissWork = nil
        // A success line goes after a few seconds, unless it carries the remove
        // offer, which stays until it's used or dismissed.
        if kind == .ok, !text.isEmpty, removeOfferBranch == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.messageKind == .ok else { return }
                self.clearMessage()
            }
            okDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
        }
        renderMessage()
    }

    private func clearMessage() { setMessage("", root: nil) }

    /// The merge activity to show while the panel shows `primaryRoot`: only
    /// the one started in that repository.
    nonisolated static func shownActivity(_ activity: String?, startedIn activityRoot: String?, primaryRoot: String?) -> String? {
        guard let activity, sameRepository(messageRoot: activityRoot, primaryRoot: primaryRoot) else { return nil }
        return activity
    }

    private func renderMessage() {
        let activity = Self.shownActivity(self.activity, startedIn: activityRoot, primaryRoot: primaryRoot)
        activityRow.isHidden = activity == nil
        activityLabel.stringValue = activity ?? ""
        if activity == nil { spinner.stopAnimation(nil) } else { spinner.startAnimation(nil) }

        messageLabel.isHidden = message.isEmpty
        messageLabel.stringValue = message
        messageLabel.textColor = messageKind == .ok ? AppTheme.success
            : messageKind == .error ? AppTheme.error : AppTheme.warning
        detailLabel.isHidden = message.isEmpty || messageDetail.isEmpty
        detailLabel.stringValue = messageDetail
        detailLabel.textColor = AppTheme.mutedText

        let offer = messageKind == .ok ? removeOfferBranch : nil
        removeOfferRow.isHidden = offer == nil
        removeOfferButton.title = offer.map { "Remove worktree '\($0)'" } ?? ""

        let visible = !(activityRow.isHidden && messageLabel.isHidden)
        messageStack.edgeInsets = visible
            ? NSEdgeInsets(top: 2, left: 10, bottom: 6, right: 10)
            : NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
    }

    @objc private func messageClicked() { clearMessage() }

    @objc private func removeOfferClicked() {
        guard let branch = removeOfferBranch else { return }
        removeOfferBranch = nil
        renderMessage()
        // The usual removal flow, with its fresh status read and warnings.
        if let row = rows.first(where: { $0.branch == branch }) {
            presentRemoveDialog(for: row)
        }
    }

    // MARK: - Refresh

    /// Debounced refresh for notification storms (editor-save bursts, rapid
    /// agent-state flips). Panel-show and explicit actions call `reload()`.
    @objc private func scheduleReload() {
        // Skip notification-driven refreshes while the panel isn't on screen —
        // otherwise an agent-state/editor-save storm forks `git status` per
        // worktree for a panel nobody is looking at. The container calls reload()
        // when this panel is (re)selected (and viewWillAppear does too), so it
        // never shows stale on return. Non-selected panels are removed from the
        // view hierarchy, so window == nil; a collapsed sidebar is a hidden ancestor.
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reload() }
        pendingReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Loads worktrees + status off the main thread, then applies on main —
    /// reloading the table only when the rows actually changed, so a refresh
    /// that finds nothing new doesn't churn the view.
    func reload() {
        guard isViewLoaded else { return }
        pendingReload?.cancel()

        let activeRoot = delegate?.worktreesPanelActiveRepoRoot(self)

        guard let repoRoot = activeRoot else {
            primaryRoot = nil
            if !message.isEmpty { clearMessage() } else if activity != nil { renderMessage() }
            rows = []
            emptyLabel.isHidden = false
            tableView.reloadData()
            return
        }

        // Snapshot pane cwds + agent states on the main thread; git runs off it.
        let paneInfo = paneCwdStates()
        loadGeneration += 1
        let generation = loadGeneration

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let service = WorktreeService()
            let git = GitService()
            let worktrees = (try? service.listWorktrees(repoRoot: repoRoot)) ?? []
            // `repoRoot` is the active checkout, which may be a linked worktree;
            // the primary is the first non-bare entry git lists.
            let primaryPath = Self.primaryPath(in: worktrees)
            let newRows: [Row] = worktrees.map { wt in
                let summary = (try? git.statusSummary(repositoryRoot: wt.path)) ?? .empty
                let paneState = Self.paneState(for: wt.path, in: paneInfo)
                return Row(
                    branch: wt.branch,
                    path: wt.path,
                    agentState: paneState,
                    summary: summary,
                    hasPane: paneState != nil,
                    isPrimary: primaryPath.map { Self.samePath(wt.path, $0) } ?? false
                )
            }.sorted(by: Self.order)

            DispatchQueue.main.async {
                guard let self, self.loadGeneration == generation else { return }
                self.primaryRoot = primaryPath
                if !self.message.isEmpty,
                   !Self.sameRepository(messageRoot: self.messageRoot, primaryRoot: primaryPath) {
                    self.clearMessage()
                } else if self.activity != nil {
                    self.renderMessage()   // the spinner follows the repository
                }
                self.emptyLabel.isHidden = true
                guard newRows != self.rows else { return }   // no-op refresh: don't churn
                self.rows = newRows
                self.tableView.reloadData()
            }
        }
    }

    /// (cwd, agentState) for every terminal pane across all tabs, snapshotted on
    /// the main thread for the background mapping pass.
    private func paneCwdStates() -> [(cwd: String, state: AgentState)] {
        let tabs = delegate?.worktreesPanelTabs(self) ?? []
        return tabs.flatMap { tab in
            tab.panes.compactMap { pane -> (String, AgentState)? in
                guard let cwd = pane.resolvedWorkingDirectory() else { return nil }
                return (cwd, pane.agentState)
            }
        }
    }

    /// The agent state of a pane sitting in `worktreePath` (exact match or
    /// inside it), or nil when no pane is there. Prefers a higher-priority
    /// (more actionable) state so a working agent wins over an idle shell in the
    /// same tree.
    // Pure ordering/path helpers below run inside the background worktree-listing
    // pass, so they opt out of the view controller's main-actor isolation.
    nonisolated private static func paneState(
        for worktreePath: String,
        in panes: [(cwd: String, state: AgentState)]
    ) -> AgentState? {
        panes
            .filter { samePath($0.cwd, worktreePath) || isInside($0.cwd, worktreePath) }
            .map(\.state)
            .min { sortPriority($0) < sortPriority($1) }
    }

    // MARK: - Ordering

    /// Actionable first: needs-input, working, done; then dirty over clean;
    /// the primary checkout always sinks to the bottom.
    nonisolated private static func order(_ lhs: Row, _ rhs: Row) -> Bool {
        if lhs.isPrimary != rhs.isPrimary { return !lhs.isPrimary }
        let lp = rowPriority(lhs), rp = rowPriority(rhs)
        if lp != rp { return lp < rp }
        return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
    }

    nonisolated private static func rowPriority(_ row: Row) -> Int {
        if let state = row.agentState, state != .idle { return sortPriority(state) }
        return row.summary.clean ? 5 : 4   // dirty above clean, both below active agents
    }

    nonisolated private static func sortPriority(_ state: AgentState) -> Int {
        switch state {
        case .ready: return 0
        case .working: return 1
        case .done: return 2
        case .idle: return 3
        }
    }

    // MARK: - Path helpers

    /// The primary checkout: the first non-bare worktree git lists, matching
    /// `WorktreeService.merge`. Not `git rev-parse --show-toplevel`, which
    /// names the linked worktree when the active pane sits in one.
    nonisolated static func primaryPath(in worktrees: [GitWorktree]) -> String? {
        worktrees.first(where: { !$0.isBare })?.path
    }

    /// Whether a message recorded for `messageRoot` still belongs to the
    /// repository whose primary checkout is `primaryRoot`. Switching between
    /// worktrees of one repository keeps it.
    nonisolated static func sameRepository(messageRoot: String?, primaryRoot: String?) -> Bool {
        guard let messageRoot, let primaryRoot else { return false }
        return samePath(messageRoot, primaryRoot)
    }

    nonisolated private static func samePath(_ a: String, _ b: String) -> Bool {
        standardized(a) == standardized(b)
    }

    nonisolated private static func isInside(_ child: String, _ parent: String) -> Bool {
        let p = standardized(parent)
        return standardized(child).hasPrefix(p.hasSuffix("/") ? p : p + "/")
    }

    nonisolated private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    // MARK: - Actions

    @objc private func refreshClicked() { reload() }

    @objc private func createClicked() { presentCreateSheet() }

    @objc private func rowDoubleClicked() {
        guard let row = rows[safe: tableView.clickedRow] else { return }
        delegate?.worktreesPanel(self, didRequestOpenWorktree: row.path)
    }

    private func openSelected() {
        guard let row = rows[safe: tableView.clickedRow] else { return }
        delegate?.worktreesPanel(self, didRequestOpenWorktree: row.path)
    }

    private func diffSelected() {
        guard let row = rows[safe: tableView.clickedRow] else { return }
        delegate?.worktreesPanel(self, didRequestDiffForWorktree: row.path)
    }

    private func removeSelected() {
        guard let row = rows[safe: tableView.clickedRow] else { return }
        presentRemoveDialog(for: row)
    }

    private func mergeSelected() {
        guard let row = rows[safe: tableView.clickedRow], let branch = row.branch,
              let primaryBranch = primaryBranchName else { return }
        presentMergeDialog(for: row, branch: branch, into: primaryBranch)
    }

    /// The primary checkout's branch — the merge target — from the current rows.
    private var primaryBranchName: String? {
        rows.first(where: { $0.isPrimary })?.branch
    }

    // MARK: - Create / remove dialogs

    private func presentCreateSheet() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "New Worktree"
        alert.informativeText = "Create a git worktree on a new or existing branch, optionally launching an agent in it."
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        field.placeholderString = "branch name (e.g. feature/x)"
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        popup.addItems(withTitles: WorktreeAgent.allCases.map(\.rawValue))

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 62))
        accessory.addSubview(field)
        accessory.addSubview(popup)
        alert.accessoryView = accessory

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let branch = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !branch.isEmpty else { return }
            let agent = WorktreeAgent(rawValue: popup.titleOfSelectedItem ?? "None") ?? .none
            self.delegate?.worktreesPanel(self, didRequestCreateBranch: branch, agent: agent)
        }
    }

    /// Re-reads the worktree's status off the main thread before asking, since
    /// `row.summary` is from the last reload and misses changes made by a
    /// shell or another editor since.
    private func presentRemoveDialog(for row: Row) {
        guard view.window != nil, let branch = row.branch else { return }
        // The branch outlives the worktree, so the dialog names its commits
        // the primary branch doesn't have yet.
        let target = primaryBranchName ?? ""
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let summary = try? GitService().statusSummary(repositoryRoot: row.path)
            let ahead = WorktreeService().commitsAhead(branch: branch, target: target, repoRoot: row.path)
            DispatchQueue.main.async {
                self?.presentRemoveDialog(for: row, freshSummary: summary, ahead: ahead, target: target)
            }
        }
    }

    private func presentRemoveDialog(for row: Row, freshSummary: WorktreeStatusSummary?, ahead: Int, target: String) {
        guard let window = view.window, let branch = row.branch else { return }
        let decision = Self.removeDecision(
            name: row.displayName, summary: freshSummary, hasPane: row.hasPane, ahead: ahead, target: target
        )
        let alert = NSAlert()
        alert.messageText = "Remove Worktree?"
        alert.informativeText = decision.message
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Open Diff")
        let removeButton = alert.addButton(withTitle: decision.warn ? "Remove Anyway" : "Remove")
        removeButton.hasDestructiveAction = true

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertSecondButtonReturn:   // Open Diff
                self.delegate?.worktreesPanel(self, didRequestDiffForWorktree: row.path)
            case .alertThirdButtonReturn:    // Remove (Anyway)
                self.delegate?.worktreesPanel(self, didRequestRemoveBranch: branch, force: decision.force)
            default:
                break
            }
        }
    }

    /// Re-reads commits ahead and uncommitted files off the main thread first,
    /// so the dialog never offers a merge that would only say "Already up to
    /// date" while uncommitted work sits behind in the worktree.
    private func presentMergeDialog(for row: Row, branch: String, into target: String) {
        guard view.window != nil else { return }
        let path = row.path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let check = WorktreeService().mergeCheck(worktreePath: path, branch: branch, target: target, repoRoot: path)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.presentMergeDialog(path: path, branch: branch, target: target, check: check)
                }
            }
        }
    }

    private func presentMergeDialog(path: String, branch: String, target: String, check: WorktreeMergeCheck) {
        guard let window = view.window, mergeSheet == nil else { return }
        let sheet = MergeSheet(path: path, branch: branch, target: target, check: check,
                               showGenerate: commitMessageConfig.providerSetting != .off)
        sheet.onGenerate = { [weak self, weak sheet] in
            guard let self, let sheet else { return }
            self.generateDraft(for: sheet)
        }
        mergeSheet = sheet
        sheet.alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.mergeSheet = nil
            // A draft still running is for this sheet only.
            self.draftRequestID += 1
            self.isGeneratingCommitMessage = false
            guard response == .alertFirstButtonReturn else { return }
            let commitMessage = sheet.willCommitAndMerge ? sheet.commitMessage : nil
            guard commitMessage != nil || check.canMerge else { return }
            self.startMerge(branch: branch, path: path, target: target, commitMessage: commitMessage)
        }
        sheet.syncPrimaryButton()
        sheet.syncGenerateButton(isGenerating: isGeneratingCommitMessage)
    }

    private func startMerge(branch: String, path: String, target: String, commitMessage: String?) {
        let root = primaryRoot
        setMessage("", root: root)
        runningMerges += 1
        activityRoot = root
        activity = WorktreeMergeFeedback.activity(branch: branch, target: target, committing: commitMessage != nil)
        renderMessage()
        delegate?.worktreesPanel(
            self, didRequestMergeBranch: branch, worktreePath: path, commitMessage: commitMessage
        ) { [weak self] outcome in
            guard let self else { return }
            self.runningMerges -= 1
            if self.runningMerges == 0 { self.activity = nil }
            // Offer removal after a merge: the usual next step.
            if outcome.succeeded { self.removeOfferBranch = branch }
            self.setMessage(
                WorktreeMergeFeedback.resultLine(outcome, branch: branch, target: target),
                root: root,
                kind: outcome.succeeded ? .ok : .error,
                detail: WorktreeMergeFeedback.detail(outcome)
            )
        }
    }

    /// Drafts a commit message for the merge sheet's worktree. A late answer
    /// fills only a sheet still open for that same worktree.
    private func generateDraft(for sheet: MergeSheet) {
        guard !isGeneratingCommitMessage, commitMessageConfig.providerSetting != .off else { return }
        let path = sheet.path
        let config = commitMessageConfig
        let generator = commitMessageGenerator
        isGeneratingCommitMessage = true
        draftRequestID += 1
        let requestID = draftRequestID
        sheet.showError(nil)
        sheet.syncGenerateButton(isGenerating: true)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = generator.generate(in: path, stagedOnly: false, config: config)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.draftRequestID == requestID else { return }
                    self.isGeneratingCommitMessage = false
                    self.mergeSheet?.syncGenerateButton(isGenerating: false)
                    guard let open = self.mergeSheet,
                          WorktreeMergeFeedback.draftApplies(draftedFor: path, openDialogPath: open.path) else { return }
                    switch result {
                    case .success(let message): open.fillCommitMessage(message)
                    case .failure(let error): open.showError(error.message)
                    }
                }
            }
        }
    }

    /// The remove dialog's text, whether Remove forces, and whether the text
    /// warns (only then is the button "Remove Anyway"). `summary` is nil when
    /// git status could not be read, which counts as dirty. Only a dirty
    /// worktree is forced; a clean one is removed without `--force`, so git
    /// refuses if files changed since the check. `ahead` commits on the branch
    /// that `target` lacks are named, since the branch (and they) stay.
    static func removeDecision(
        name: String, summary: WorktreeStatusSummary?, hasPane: Bool, ahead: Int = 0, target: String = ""
    ) -> (message: String, force: Bool, warn: Bool) {
        let force = summary.map { !$0.clean } ?? true
        let message = removeMessage(name: name, summary: summary, hasPane: hasPane, ahead: ahead, target: target)
        return (message, force, force || hasPane)
    }

    private static func removeMessage(
        name: String, summary: WorktreeStatusSummary?, hasPane: Bool, ahead: Int, target: String
    ) -> String {
        // The worktree goes; the branch and its commits don't.
        var kept = ""
        if ahead > 0, !target.isEmpty {
            kept = ahead == 1
                ? " The branch keeps its 1 commit not in \(target)."
                : " The branch keeps its \(ahead) commits not in \(target)."
        }
        return removeQuestion(name: name, summary: summary, hasPane: hasPane) + kept
    }

    private static func removeQuestion(name: String, summary: WorktreeStatusSummary?, hasPane: Bool) -> String {
        guard let summary else {
            return "\(name)'s status could not be read. Removing it may delete local work."
        }
        var clauses: [String] = []
        if summary.changed > 0 { clauses.append("\(summary.changed) changed file\(summary.changed == 1 ? "" : "s")") }
        if summary.conflicted > 0 { clauses.append("\(summary.conflicted) conflicted") }
        if hasPane { clauses.append("an active agent pane") }
        if clauses.isEmpty {
            return "\(name) is clean. Remove its worktree?"
        }
        return "\(name) has \(Self.joinClauses(clauses)). Removing it may delete local work."
    }

    private static func joinClauses(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        case 2: return "\(parts[0]) and \(parts[1])"
        default: return parts.dropLast().joined(separator: ", ") + ", and " + parts.last!
        }
    }
}

// MARK: - Table data source / delegate

extension WorktreesPanelViewController: NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
}

extension WorktreesPanelViewController: NSTableViewDelegate {
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let rowData = rows[safe: row] else { return nil }
        let (stateText, stateColor) = Self.describe(rowData)

        let cell = NSTableCellView()
        cell.wantsLayer = true

        let dot = NSTextField(labelWithString: "●")
        dot.font = NSFont.systemFont(ofSize: 9)
        dot.textColor = stateColor
        dot.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: rowData.displayName)
        title.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        title.textColor = rowData.isPrimary ? AppTheme.mutedText : AppTheme.primaryText
        title.lineBreakMode = .byTruncatingTail
        title.translatesAutoresizingMaskIntoConstraints = false

        let detail = NSTextField(labelWithString: stateText)
        detail.font = NSFont.systemFont(ofSize: 11)
        detail.textColor = stateColor
        detail.lineBreakMode = .byTruncatingTail
        detail.translatesAutoresizingMaskIntoConstraints = false

        let pathLabel = NSTextField(labelWithString: Self.pathDisplay(rowData))
        pathLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        pathLabel.textColor = AppTheme.mutedText
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(dot)
        cell.addSubview(title)
        cell.addSubview(detail)
        cell.addSubview(pathLabel)

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            dot.topAnchor.constraint(equalTo: cell.topAnchor, constant: 8),

            title.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            title.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8),
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),

            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8),

            pathLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            pathLabel.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 2),
            pathLabel.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8)
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 58 }

    /// Single-click selection points the git panel at the selected checkout.
    /// Guarded on a valid row so a `reloadData`-driven deselection (selectedRow
    /// == -1) doesn't fire. Double-click still opens the tab as before — its
    /// first click retargets here, which is harmless.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let row = rows[safe: tableView.selectedRow] else { return }
        delegate?.worktreesPanel(self, didSelectWorktree: row.path)
    }

    /// Dot + line-two text and color for a row, blending agent state with dirty.
    private static func describe(_ row: Row) -> (text: String, color: NSColor) {
        let summary = row.summary
        let dirty: String
        if summary.clean {
            dirty = "clean"
        } else {
            var parts: [String] = []
            if summary.changed > 0 { parts.append("\(summary.changed) changed") }
            if summary.conflicted > 0 { parts.append("\(summary.conflicted) conflicted") }
            dirty = parts.joined(separator: ", ")
        }

        let presence = row.hasPane ? "" : "No pane · "
        if let state = row.agentState, state != .idle {
            let (label, color) = stateAppearance(state)
            return ("\(label) · \(dirty)", color)
        }
        // No active agent: lead with pane presence, color by dirtiness.
        let color: NSColor = summary.conflicted > 0 ? AppTheme.error
            : (summary.clean ? AppTheme.mutedText : AppTheme.warning)
        return ("\(presence)\(dirty)", color)
    }

    private static func stateAppearance(_ state: AgentState) -> (String, NSColor) {
        switch state {
        case .working: return ("Working", AppTheme.warning)
        case .ready: return ("Needs input", AppTheme.success)
        case .done: return ("Done", AppTheme.accent)
        case .idle: return ("Idle", AppTheme.mutedText)
        }
    }

    private static func pathDisplay(_ row: Row) -> String {
        if row.isPrimary { return URL(fileURLWithPath: row.path).lastPathComponent + "  (primary)" }
        // Show the "<repo>.worktrees/<branch>" tail when present, else basename.
        let url = URL(fileURLWithPath: row.path)
        let parent = url.deletingLastPathComponent().lastPathComponent
        return parent.hasSuffix(".worktrees") ? "\(parent)/\(url.lastPathComponent)" : url.lastPathComponent
    }
}

// MARK: - Context menu

extension WorktreesPanelViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let row = rows[safe: tableView.clickedRow] else { return }
        menu.addItem(withTitle: row.hasPane ? "Focus Pane" : "Open Terminal", action: #selector(menuOpen), keyEquivalent: "")
        menu.addItem(withTitle: "Open Diff", action: #selector(menuDiff), keyEquivalent: "")
        // Merge a non-primary worktree's branch into the primary checkout's
        // branch. Only when both branches are known (the target comes from the
        // primary row's checked-out branch).
        if !row.isPrimary, row.branch != nil, let primaryBranch = primaryBranchName {
            menu.addItem(withTitle: "Merge into \(primaryBranch)…", action: #selector(menuMerge), keyEquivalent: "")
        }
        if !row.isPrimary {
            menu.addItem(.separator())
            menu.addItem(withTitle: "Remove Worktree…", action: #selector(menuRemove), keyEquivalent: "")
        }
        menu.items.forEach { $0.target = self }
    }

    @objc private func menuOpen() { openSelected() }
    @objc private func menuDiff() { diffSelected() }
    @objc private func menuMerge() { mergeSelected() }
    @objc private func menuRemove() { removeSelected() }
}

// MARK: - Merge sheet

/// The merge confirmation: git's check, and when the worktree has uncommitted
/// changes, what Stage all would commit plus a commit message field (with a
/// Generate control) to stage all, commit, and merge in one step.
@MainActor
private final class MergeSheet: NSObject, NSTextFieldDelegate {
    let path: String
    let check: WorktreeMergeCheck
    let alert = NSAlert()
    var onGenerate: (() -> Void)?

    private let primaryButton: NSButton
    private var commitField: NSTextField?
    private var generateButton: NSButton?
    private var errorLabel: NSTextField?
    private let showGenerate: Bool

    var commitMessage: String {
        commitField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var willCommitAndMerge: Bool { check.uncommitted > 0 && !commitMessage.isEmpty }

    init(path: String, branch: String, target: String, check: WorktreeMergeCheck, showGenerate: Bool) {
        self.path = path
        self.check = check
        self.showGenerate = showGenerate
        alert.messageText = "Merge '\(branch)' into '\(target)'?"
        alert.informativeText = WorktreeMergeFeedback.checkMessage(check, branch: branch, target: target)
        // Laid out with the longer title so switching between the two never
        // truncates it.
        primaryButton = alert.addButton(withTitle: check.uncommitted > 0 ? "Stage all, commit, merge" : "Merge")
        alert.addButton(withTitle: "Cancel")
        super.init()
        if check.uncommitted > 0 { alert.accessoryView = makeAccessory() }
    }

    private func makeAccessory() -> NSView {
        let width: CGFloat = 360
        // What Stage all would take, so nothing unexpected (an untracked .env,
        // build output) goes in unseen.
        var listing = check.files.joined(separator: "\n")
        if check.moreFiles { listing += "\n…" }
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let lineCount = CGFloat(check.files.count + (check.moreFiles ? 1 : 0))
        let listHeight = min(lineCount * 14 + 8, 140)

        let errorHeight: CGFloat = 28
        let fieldY = errorHeight + 4
        let listY = fieldY + 24 + 6
        let headerY = listY + listHeight + 4
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: headerY + 16))

        let header = NSTextField(labelWithString: "Stage all would commit:")
        header.font = NSFont.systemFont(ofSize: 11)
        header.textColor = .secondaryLabelColor
        header.frame = NSRect(x: 0, y: headerY, width: width, height: 16)
        container.addSubview(header)

        let scroll = NSScrollView(frame: NSRect(x: 0, y: listY, width: width, height: listHeight))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: listHeight))
        text.isEditable = false
        text.font = font
        text.string = listing
        text.textContainerInset = NSSize(width: 2, height: 3)
        text.autoresizingMask = [.width]
        scroll.documentView = text
        container.addSubview(scroll)

        let generateWidth: CGFloat = showGenerate ? 84 : 0
        let field = NSTextField(frame: NSRect(
            x: 0, y: fieldY, width: width - (showGenerate ? generateWidth + 6 : 0), height: 24
        ))
        field.placeholderString = "Commit message to stage all, commit & merge…"
        field.delegate = self
        container.addSubview(field)
        commitField = field

        if showGenerate {
            let button = NSButton(title: "Generate", target: self, action: #selector(generateClicked))
            button.bezelStyle = .rounded
            button.frame = NSRect(x: width - generateWidth, y: fieldY - 2, width: generateWidth, height: 28)
            container.addSubview(button)
            generateButton = button
        }

        let error = NSTextField(wrappingLabelWithString: "")
        error.font = NSFont.systemFont(ofSize: 11)
        error.textColor = .systemRed
        error.frame = NSRect(x: 0, y: 0, width: width, height: errorHeight)
        error.isHidden = true
        container.addSubview(error)
        errorLabel = error
        return container
    }

    func syncPrimaryButton() {
        primaryButton.title = willCommitAndMerge ? "Stage all, commit, merge" : "Merge"
        primaryButton.isEnabled = check.canMerge || willCommitAndMerge
    }

    func syncGenerateButton(isGenerating: Bool) {
        generateButton?.title = isGenerating ? "Drafting…" : "Generate"
        generateButton?.isEnabled = !isGenerating
    }

    func fillCommitMessage(_ message: String) {
        commitField?.stringValue = message
        syncPrimaryButton()
        alert.window.makeFirstResponder(commitField)
    }

    func showError(_ message: String?) {
        errorLabel?.stringValue = message ?? ""
        errorLabel?.isHidden = message == nil
    }

    @objc private func generateClicked() { onGenerate?() }

    func controlTextDidChange(_ obj: Notification) { syncPrimaryButton() }
}
