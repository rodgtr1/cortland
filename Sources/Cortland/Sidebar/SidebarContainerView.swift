import Cocoa

protocol SidebarContainerDelegate: AnyObject {
    func sidebarContainer(_ container: SidebarContainerView, didOpenFile url: URL)
    func sidebarContainer(_ container: SidebarContainerView, didRequestUncommittedChangesFor repositoryPath: String, focusedFilePath: String?)
    func sidebarContainer(_ container: SidebarContainerView, didRequestBranchChangesFor repositoryPath: String, defaultBranch: String, focusedFilePath: String?)
    func sidebarContainer(_ container: SidebarContainerView, didRequestOpenFile filePath: String, atLine line: Int, highlighting searchTerm: String?)
    func sidebarContainerTabs(_ container: SidebarContainerView) -> [TabModel]
    func sidebarContainer(_ container: SidebarContainerView, didRequestSwitchToTab index: Int)
    /// Switch to the tab holding `paneID` and focus that pane.
    func sidebarContainer(_ container: SidebarContainerView, didRequestFocusPane paneID: UUID)
    /// Show `paneID`'s current turn in `repositoryPath`'s changes pane,
    /// scrolled to `focusedFilePath` when there is one.
    func sidebarContainer(
        _ container: SidebarContainerView,
        didRequestTurnChangesIn repositoryPath: String,
        followingPane paneID: UUID,
        focusedFilePath: String?
    )
    /// Open or focus a pane sitting in the worktree at `path` (or open a new
    /// tab there running `command` when provided).
    func sidebarContainer(_ container: SidebarContainerView, didRequestOpenWorktree path: String, command: [String]?)
    /// Retarget the active tab's open changes pane to `repositoryPath`.
    func sidebarContainer(_ container: SidebarContainerView, didRequestRetargetChanges repositoryPath: String)
    /// `[diff] context_lines`, for the edits waiting for review.
    func sidebarContainerDiffContextLines(_ container: SidebarContainerView) -> Int
    /// Workers cortlandd runs with no pane, for the Agents inbox.
    func sidebarContainerHeadless(_ container: SidebarContainerView) -> [AgentDashboardViewController.HeadlessEntry]
    /// Show a headless worker in the agent view, titled `title`, or with
    /// `keep` keep it in a tab of its own.
    func sidebarContainer(_ container: SidebarContainerView, didOpenHeadless paneID: UUID, title: String, keep: Bool)
    /// Close the agent view; false when none is open.
    func sidebarContainerCloseAgentView(_ container: SidebarContainerView) -> Bool
    /// The Queue's badge count changed (QueuePanel.attention).
    func sidebarContainer(_ container: SidebarContainerView, queueAttentionChanged count: Int)
    /// A queue stack's workers together in one tab titled `title`.
    func sidebarContainer(_ container: SidebarContainerView, didRequestStackTab title: String, panes: [UUID]) -> Bool
    /// A new tab in `directory` running `argv` (the queue's "Plan work with an agent" and "Fix with an agent").
    func sidebarContainer(_ container: SidebarContainerView, didRequestAgentIn directory: String, argv: [String], title: String)
    /// A new tab in `directory`, as New Tab opens one.
    func sidebarContainer(_ container: SidebarContainerView, didRequestTerminalIn directory: String)
    /// Show or hide hidden files, as ⇧⌘. does, and save it.
    func sidebarContainerDidToggleHiddenFiles(_ container: SidebarContainerView)
    /// Opens the full-tab Queue view for `repositoryPath`.
    func sidebarContainer(_ container: SidebarContainerView, didRequestQueueTabFor repositoryPath: String)
}

extension SidebarContainerDelegate {
    func sidebarContainerDiffContextLines(_ container: SidebarContainerView) -> Int { DiffConfig().contextLines }
    func sidebarContainerHeadless(_ container: SidebarContainerView) -> [AgentDashboardViewController.HeadlessEntry] { [] }
    func sidebarContainer(_ container: SidebarContainerView, didOpenHeadless paneID: UUID, title: String, keep: Bool) {}
    func sidebarContainerCloseAgentView(_ container: SidebarContainerView) -> Bool { false }
    func sidebarContainer(_ container: SidebarContainerView, queueAttentionChanged count: Int) {}
    func sidebarContainer(_ container: SidebarContainerView, didRequestStackTab title: String, panes: [UUID]) -> Bool { false }
    func sidebarContainer(_ container: SidebarContainerView, didRequestAgentIn directory: String, argv: [String], title: String) {}
    func sidebarContainer(_ container: SidebarContainerView, didRequestTerminalIn directory: String) {}
    func sidebarContainerDidToggleHiddenFiles(_ container: SidebarContainerView) {}
    func sidebarContainer(_ container: SidebarContainerView, didRequestQueueTabFor repositoryPath: String) {}
}

class SidebarContainerView: NSView {
    weak var delegate: SidebarContainerDelegate?

    private(set) var currentPanel: SidebarPanel = RemoteWindow.current == nil ? .files : .agents
    private var isVisible: Bool = true

    /// Panels are created lazily: each controller — and its FSEvents watcher
    /// (file tree) or git polling — is instantiated only the first time its
    /// panel is actually shown. See `controller(for:)`.
    private var panelControllers: [SidebarPanel: NSViewController] = [:]

    /// State pushed at us before a panel exists is remembered here and applied
    /// when the panel is first created, so a lazily-instantiated file tree /
    /// git / search panel still opens on the right directory and hidden-files
    /// setting.
    private var currentPath: String?
    private var currentPaneID: String = ""
    private var showHiddenFiles: Bool = false

    /// The queue's data, made at once (unlike the panels) so the rail's
    /// Queue badge counts while the panel has never been shown.
    private(set) lazy var queueModel: QueuePanelModel = {
        let model = QueuePanelModel()
        model.onAttention = { [weak self] _ in self?.queueAttentionChanged() }
        return model
    }()
    /// Every repository's, for the badge and the queue panel's line about the others.
    private(set) lazy var queueOverview: QueueOverviewModel = {
        let model = QueueOverviewModel()
        model.onAttention = { [weak self] in self?.queueAttentionChanged() }
        model.onChange = { [weak self] in self?.queueSidebar?.sayOthers() }
        return model
    }()
    /// `[queue] enabled`: the Queue panel and its badge only while on.
    private(set) var queueEnabled = false
    /// Set in a remote window, whose files and queue aren't on this Mac.
    private let remote = RemoteWindow.current

    private var headerHeightConstraint: NSLayoutConstraint!
    private var headerView: NSView!
    private var titleLabel: NSTextField!
    private var repoNameLabel: NSTextField!
    private var changesHeaderButtons: NSStackView!
    private var addWorktreeButton: NSButton!
    private var refreshChangesButton: NSButton!
    private var expandQueueButton: NSButton!
    private var contentView: NSView!
    private var themeObserver: ThemeObserver?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    private func setupView() {
        wantsLayer = true
        applyBackground(enableBlur: true) // Default to blur enabled

        // Seed the hidden-files setting from config up front so a lazily-created
        // file tree agrees with the user's preference even before
        // applyRuntimeConfig (the only caller of setShowHiddenFiles) runs — it
        // isn't invoked at startup.
        let initialConfig = Config.load()
        showHiddenFiles = initialConfig.editor?.showHiddenFiles ?? false

        setupHeader()
        setupContent()
        // Panels are instantiated lazily on first show (see controller(for:)),
        // so nothing here spins up the file-tree watcher or git polling. The
        // current panel is materialized when the sidebar first becomes visible.

        themeObserver = ThemeObserver { [weak self] in self?.applyThemeColors() }
    }

    private func applyThemeColors() {
        applyBackground(enableBlur: true)
        titleLabel?.textColor = AppTheme.primaryText
        repoNameLabel?.textColor = AppTheme.mutedText
        addWorktreeButton?.contentTintColor = AppTheme.mutedText
        refreshChangesButton?.contentTintColor = AppTheme.mutedText
        expandQueueButton?.contentTintColor = AppTheme.mutedText
        applyTextSizes()
    }

    private func applyTextSizes() {
        titleLabel.font = SidebarText.font(11, weight: .semibold)
        repoNameLabel.font = SidebarText.font(11)
        headerHeightConstraint.constant = SidebarText.size(32)
        for button in [addWorktreeButton, refreshChangesButton, expandQueueButton] {
            button?.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: SidebarText.size(13), weight: .regular)
            button?.constraints.forEach { if $0.firstItem === button { $0.constant = SidebarText.size(20) } }
        }
    }

    private func setupHeader() {
        headerView = NSView()
        headerView.wantsLayer = true
        headerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(headerView)

        titleLabel = NSTextField(labelWithString: "FILES")
        titleLabel.textColor = AppTheme.primaryText
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(titleLabel)

        repoNameLabel = NSTextField(labelWithString: "")
        repoNameLabel.textColor = AppTheme.mutedText
        repoNameLabel.lineBreakMode = .byTruncatingTail
        repoNameLabel.isHidden = true
        repoNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        repoNameLabel.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(repoNameLabel)

        addWorktreeButton = makeHeaderButton(symbol: "plus", tooltip: "New worktree", action: #selector(addWorktreeClicked))
        refreshChangesButton = makeHeaderButton(symbol: "arrow.clockwise", tooltip: "Refresh", action: #selector(refreshChangesClicked))

        changesHeaderButtons = NSStackView(views: [addWorktreeButton, refreshChangesButton])
        changesHeaderButtons.orientation = .horizontal
        changesHeaderButtons.spacing = 4
        changesHeaderButtons.isHidden = true
        changesHeaderButtons.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(changesHeaderButtons)

        expandQueueButton = makeHeaderButton(
            symbol: "arrow.down.left.and.arrow.up.right",
            tooltip: "Open Queue in tab",
            action: #selector(expandQueueClicked)
        )
        expandQueueButton.isHidden = true
        headerView.addSubview(expandQueueButton)

        headerHeightConstraint = headerView.heightAnchor.constraint(equalToConstant: 0)
        applyTextSizes()
        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: topAnchor),
            headerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerHeightConstraint,
            titleLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 12),

            repoNameLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            repoNameLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 6),
            repoNameLabel.trailingAnchor.constraint(lessThanOrEqualTo: changesHeaderButtons.leadingAnchor, constant: -6),
            repoNameLabel.trailingAnchor.constraint(lessThanOrEqualTo: expandQueueButton.leadingAnchor, constant: -6),

            changesHeaderButtons.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            changesHeaderButtons.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -8),

            expandQueueButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            expandQueueButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -8)
        ])
    }

    private func makeHeaderButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.contentTintColor = AppTheme.mutedText
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 20),
            button.heightAnchor.constraint(equalToConstant: 20)
        ])
        return button
    }

    @objc private func addWorktreeClicked() {
        (panelControllers[.changes] as? ChangesPanelViewController)?.toggleNewWorktreeForm()
    }

    @objc private func refreshChangesClicked() {
        (panelControllers[.changes] as? ChangesPanelViewController)?.refreshAll()
    }

    @objc private func expandQueueClicked() {
        let path = !queueModel.root.isEmpty ? queueModel.root : (currentPath ?? "")
        guard !path.isEmpty else { return }
        delegate?.sidebarContainer(self, didRequestQueueTabFor: path)
    }

    private func updateHeaderChrome() {
        let showingChanges = remote == nil && currentPanel == .changes
        let showingQueue = remote == nil && currentPanel == .queue
        changesHeaderButtons?.isHidden = !showingChanges
        expandQueueButton?.isHidden = !showingQueue
        // The queue's name is whole in its tooltip, and shortened in the middle.
        repoNameLabel.lineBreakMode = showingQueue ? .byTruncatingMiddle : .byTruncatingTail
        repoNameLabel.toolTip = nil
        if showingChanges, let changesVC = panelControllers[.changes] as? ChangesPanelViewController {
            titleLabel.stringValue = "CHANGES"
            let repo = changesVC.headerRepoName
            repoNameLabel?.stringValue = repo
            repoNameLabel?.isHidden = repo.isEmpty
        } else if showingQueue {
            titleLabel.stringValue = "QUEUE"
            let repo = queueModel.repoName
            repoNameLabel.stringValue = repo
            repoNameLabel.isHidden = repo.isEmpty
            repoNameLabel.toolTip = repo
        } else {
            repoNameLabel?.isHidden = true
        }
    }

    func refreshWorktreesIfVisible() {
        (panelControllers[.changes] as? ChangesPanelViewController)?.refreshWorktreesIfVisible()
    }

    private func setupContent() {
        contentView = NSView()
        contentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentView)

        NSLayoutConstraint.activate([
            contentView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    func applyBackground(enableBlur: Bool) {
        // Sidebar is always opaque (no blur)
        layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        headerView?.layer?.backgroundColor = AppTheme.headerBackground.cgColor
    }

    /// Returns the controller for `panel`, creating it (and starting its
    /// watchers / polling) the first time it's needed, then caching it.
    private func controller(for panel: SidebarPanel) -> NSViewController {
        if let existing = panelControllers[panel] { return existing }
        let created = makeController(for: panel)
        panelControllers[panel] = created
        return created
    }

    /// Builds a panel controller and seeds it with the current cross-panel
    /// state (directory, hidden-files) that was pushed before it existed.
    private func makeController(for panel: SidebarPanel) -> NSViewController {
        if let remote, panel != .agents {
            return RemoteUnavailableViewController(text: panel == .queue ? RemoteWindow.notAvailableText : remote.filesText)
        }
        switch panel {
        case .files:
            let fileTreeVC = FileTreeViewController()
            fileTreeVC.delegate = self
            // Seed the hidden-files setting and (if known) the project directory
            // before the view loads. setShowHidden just records the flag here
            // (no tree yet); loadFileTree is deferred until viewDidLoad, which
            // then honors this seeded directory instead of defaulting to home.
            fileTreeVC.setShowHidden(showHiddenFiles)
            if let currentPath { fileTreeVC.loadFileTree(for: currentPath) }
            return fileTreeVC
        case .changes:
            let changesVC = ChangesPanelViewController()
            changesVC.delegate = self
            if let currentPath {
                changesVC.follow(paneID: currentPaneID, directory: currentPath)
            }
            return changesVC
        case .search:
            let searchPanelVC = SearchPanelViewController()
            searchPanelVC.delegate = self
            if let currentPath { searchPanelVC.updateWorkingDirectory(currentPath) }
            return searchPanelVC
        case .agents:
            let agentDashboardVC = AgentDashboardViewController()
            agentDashboardVC.delegate = self
            return agentDashboardVC
        case .queue:
            if let currentPath { queueModel.follow(directory: currentPath, paneId: currentPaneID) }
            let queueVC = QueueSidebarViewController(model: queueModel, overview: queueOverview)
            queueVC.here.delegate = self
            queueVC.here.onHeaderInfoChanged = { [weak self, weak queueVC] in
                self?.updateHeaderChrome()
                queueVC?.sayOthers()
            }
            queueVC.onOpenPage = { [weak self] in self?.expandQueueClicked() }
            return queueVC
        }
    }

    /// Puts the keys in the Agents panel's inbox; call after showing it.
    func focusAgentInbox() {
        (controller(for: .agents) as? AgentDashboardViewController)?.focusInbox()
    }

    func showPanel(_ panel: SidebarPanel) {
        // Hide the current panel's view (only if it was ever created).
        panelControllers[currentPanel]?.view.removeFromSuperview()

        // Show new panel, creating its controller lazily on first show.
        currentPanel = panel
        titleLabel.stringValue = panel.rawValue.uppercased()

        let newView = controller(for: panel).view
        contentView.addSubview(newView)
        newView.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            newView.topAnchor.constraint(equalTo: contentView.topAnchor),
            newView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            newView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            newView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])

        if panel == .search {
            (panelControllers[.search] as? SearchPanelViewController)?.focusSearchField()
        }

        if panel == .agents {
            (panelControllers[.agents] as? AgentDashboardViewController)?.reload()
        }

        updateHeaderChrome()
        updateQueuePanelActivity()
    }

    // MARK: - The queue

    /// `[queue] enabled`: on, the badge counts; off, the Queue panel gives way to Agents.
    func setQueueEnabled(_ on: Bool) {
        queueEnabled = on
        guard remote == nil else { return }
        queueOverview.counting = on
        // Its own count is only for the badge until all of them are known.
        queueModel.counting = on && !queueOverview.loaded
        if on, let currentPath { queueModel.follow(directory: currentPath, paneId: currentPaneID) }
        if !on && currentPanel == .queue { showPanel(.agents) }
        updateQueuePanelActivity()
    }

    /// The queue panel, if created.
    private var queueSidebar: QueueSidebarViewController? { panelControllers[.queue] as? QueueSidebarViewController }
    var _queueController: QueuePanelViewController? { queueSidebar?.here }

    /// The badge counts every repository, whichever shows.
    private func queueAttentionChanged() {
        if queueOverview.loaded { queueModel.counting = false }
        delegate?.sidebarContainer(self, queueAttentionChanged: queueOverview.loaded ? queueOverview.needsYou : queueModel.attention)
    }

    /// Shows an item of `root`'s queue: in this panel when it has that queue,
    /// else on the full-width page, also while the panel is switching repositories.
    func openQueueItem(_ id: String, root: String, showPanel: () -> Void, openTab: () -> QueuePanelViewController?) {
        if queueModel.shows(root) {
            showPanel()
            // Showing it follows the active pane, which may be elsewhere.
            if queueModel.shows(root), let panel = _queueController { return panel.openDrawerOnceLoaded(id, root: root) }
        }
        openTab()?.openDrawerOnceLoaded(id, root: root)
    }

    /// The queue panel refreshes only while it shows (its badge counts anyway).
    private func updateQueuePanelActivity() {
        _queueController?.setActive(queueEnabled && visible && currentPanel == .queue)
    }

    /// Refreshes the agents panel (if instantiated) so its highlighted row
    /// tracks the active tab. Called when the active tab changes.
    func refreshAgents() {
        (panelControllers[.agents] as? AgentDashboardViewController)?.reload()
    }

    func toggleVisibility() {
        setVisible(!isVisible)
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        isHidden = !visible
        // Unhiding the sidebar without an explicit showPanel (e.g. toggleSidebar)
        // must still mount a panel — materialize the current one on demand so it
        // isn't blank the first time it's revealed.
        if visible, panelControllers[currentPanel]?.view.superview == nil {
            showPanel(currentPanel)
        }
        updateQueuePanelActivity()
    }

    var visible: Bool {
        return isVisible && !isHidden
    }

    func updateFileTree(path: String, paneID: String? = nil) {
        currentPath = path
        if let paneID {
            currentPaneID = paneID
        }

        if let fileTreeVC = panelControllers[.files] as? FileTreeViewController {
            fileTreeVC.loadFileTree(for: path)
        }

        if let changesVC = panelControllers[.changes] as? ChangesPanelViewController {
            changesVC.follow(paneID: currentPaneID, directory: path)
        }

        if let searchPanelVC = panelControllers[.search] as? SearchPanelViewController {
            searchPanelVC.updateWorkingDirectory(path)
        }

        if queueEnabled, remote == nil { queueModel.follow(directory: path, paneId: currentPaneID) }
    }

    func promptReturned(paneID: String, directory: String) {
        currentPath = directory
        currentPaneID = paneID
        (panelControllers[.changes] as? ChangesPanelViewController)?.promptReturned(paneID: paneID, directory: directory)
    }

    func toggleHiddenFiles() {
        setShowHiddenFiles(!showHiddenFiles)
    }

    func setShowHiddenFiles(_ show: Bool) {
        // Track it so a lazily-created file tree is built with the right
        // visibility even if this arrives before the panel exists.
        showHiddenFiles = show
        if let fileTreeVC = panelControllers[.files] as? FileTreeViewController {
            fileTreeVC.setShowHidden(show)
        }
    }

    func refreshFileTree() {
        if let fileTreeVC = panelControllers[.files] as? FileTreeViewController {
            fileTreeVC.refresh()
        }
    }

    func revealFile(_ url: URL) {
        (panelControllers[.files] as? FileTreeViewController)?.revealFile(url)
    }

    func clearFileSelection() {
        (panelControllers[.files] as? FileTreeViewController)?.clearSelection()
    }

    /// Test hook: the set of panels whose controllers have been instantiated so
    /// far. Lets a unit test assert lazy creation without exposing the cache.
    var _instantiatedPanels: Set<SidebarPanel> { Set(panelControllers.keys) }
}

extension SidebarContainerView: AgentDashboardDelegate {
    func agentDashboardTabs(_ dashboard: AgentDashboardViewController) -> [TabModel] {
        delegate?.sidebarContainerTabs(self) ?? []
    }

    func agentDashboard(_ dashboard: AgentDashboardViewController, didSelectPane paneID: UUID) {
        delegate?.sidebarContainer(self, didRequestFocusPane: paneID)
    }

    func agentDashboardDiffContextLines(_ dashboard: AgentDashboardViewController) -> Int {
        delegate?.sidebarContainerDiffContextLines(self) ?? DiffConfig().contextLines
    }

    func agentDashboardHeadless(_ dashboard: AgentDashboardViewController) -> [AgentDashboardViewController.HeadlessEntry] {
        delegate?.sidebarContainerHeadless(self) ?? []
    }

    func agentDashboard(_ dashboard: AgentDashboardViewController, didOpenHeadless paneID: UUID, title: String, keep: Bool) {
        delegate?.sidebarContainer(self, didOpenHeadless: paneID, title: title, keep: keep)
    }

    func agentDashboardCloseAgentView(_ dashboard: AgentDashboardViewController) -> Bool {
        delegate?.sidebarContainerCloseAgentView(self) ?? false
    }

    func agentDashboard(
        _ dashboard: AgentDashboardViewController,
        didRequestTurnChangesIn repositoryPath: String,
        followingPane paneID: UUID,
        focusedFilePath: String?
    ) {
        delegate?.sidebarContainer(self, didRequestTurnChangesIn: repositoryPath, followingPane: paneID, focusedFilePath: focusedFilePath)
    }

    /// A risky change warning about a line opens the file at that line; one
    /// about a whole file (or a deleted one) shows the turn's changes there.
    func agentDashboard(_ dashboard: AgentDashboardViewController, showRiskyChangeIn root: String, path: String, line: Int,
                        followingPane paneID: UUID) {
        let full = URL(fileURLWithPath: root).appendingPathComponent(path).path
        if line > 0 && FileManager.default.fileExists(atPath: full) {
            delegate?.sidebarContainer(self, didRequestOpenFile: full, atLine: line, highlighting: nil)
        } else {
            delegate?.sidebarContainer(self, didRequestTurnChangesIn: root, followingPane: paneID, focusedFilePath: full)
        }
    }
}

extension SidebarContainerView: ChangesPanelDelegate {
    func changesPanelTabs(_ panel: ChangesPanelViewController) -> [TabModel] {
        delegate?.sidebarContainerTabs(self) ?? []
    }

    func changesPanel(_ panel: ChangesPanelViewController, didRequestUncommittedChangesFor repositoryPath: String, focusedFilePath: String?) {
        delegate?.sidebarContainer(self, didRequestUncommittedChangesFor: repositoryPath, focusedFilePath: focusedFilePath)
    }

    func changesPanel(_ panel: ChangesPanelViewController, didRequestBranchChangesFor repositoryPath: String, defaultBranch: String, focusedFilePath: String?) {
        delegate?.sidebarContainer(self, didRequestBranchChangesFor: repositoryPath, defaultBranch: defaultBranch, focusedFilePath: focusedFilePath)
    }

    func changesPanel(_ panel: ChangesPanelViewController, didRequestOpenFile url: URL) {
        delegate?.sidebarContainer(self, didOpenFile: url)
    }

    func changesPanel(_ panel: ChangesPanelViewController, didRequestOpenWorktree path: String, command: [String]?) {
        delegate?.sidebarContainer(self, didRequestOpenWorktree: path, command: command)
    }

    func changesPanel(_ panel: ChangesPanelViewController, didRequestRetargetChanges repositoryPath: String) {
        delegate?.sidebarContainer(self, didRequestRetargetChanges: repositoryPath)
    }

    func changesPanel(_ panel: ChangesPanelViewController, didUpdateTitle repoName: String) {
        if currentPanel == .changes {
            titleLabel.stringValue = "CHANGES"
            repoNameLabel?.stringValue = repoName
            repoNameLabel?.isHidden = repoName.isEmpty
        }
    }
}

extension SidebarContainerView: FileTreeDelegate {
    func fileTree(_ fileTree: FileTreeViewController, didSelectFile url: URL) {
        // File selected but not opened
    }

    func fileTree(_ fileTree: FileTreeViewController, didOpenFile url: URL) {
        delegate?.sidebarContainer(self, didOpenFile: url)
    }

    func fileTree(_ fileTree: FileTreeViewController, didRequestTerminalIn directory: String) {
        delegate?.sidebarContainer(self, didRequestTerminalIn: directory)
    }

    func fileTreeDidToggleHiddenFiles(_ fileTree: FileTreeViewController) {
        delegate?.sidebarContainerDidToggleHiddenFiles(self)
    }
}

extension SidebarContainerView: SearchPanelDelegate {
    func searchPanel(_ panel: SearchPanelViewController, didRequestOpenFile filePath: String, atLine line: Int, highlighting searchTerm: String) {
        delegate?.sidebarContainer(self, didRequestOpenFile: filePath, atLine: line, highlighting: searchTerm)
    }
}

extension SidebarContainerView: QueuePanelDelegate {
    func queuePanel(openFile path: String) {
        delegate?.sidebarContainer(self, didOpenFile: URL(fileURLWithPath: path))
    }

    func queuePanel(openDiff worktree: String, base: String) {
        delegate?.sidebarContainer(self, didRequestBranchChangesFor: worktree, defaultBranch: base, focusedFilePath: nil)
    }

    func queuePanel(goToPane paneID: UUID) {
        delegate?.sidebarContainer(self, didRequestFocusPane: paneID)
    }

    func queuePanel(openAgentIn directory: String, argv: [String], title: String) {
        delegate?.sidebarContainer(self, didRequestAgentIn: directory, argv: argv, title: title)
    }

    func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool {
        delegate?.sidebarContainer(self, didRequestStackTab: title, panes: panes) ?? false
    }
}
