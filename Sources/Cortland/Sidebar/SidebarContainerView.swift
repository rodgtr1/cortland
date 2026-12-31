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
    func sidebarContainer(_ container: SidebarContainerView, didRequestConnectCommand command: String)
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

    /// The extension panel showing, or nil when a built-in panel is.
    /// `currentPanel` keeps the last built-in panel either way.
    private(set) var currentExtensionPanelID: String?
    /// Extensions that contribute a panel, by id. Set by `setExtensionPanels`.
    private var extensionPanels: [String: InstalledExtension] = [:]
    /// Extension panel controllers, created on first show like the built-ins.
    private var extensionControllers: [String: ExtensionPanelViewController] = [:]
    /// One action runner per extension, shared by its panel and the command
    /// palette so both run one action at a time between them. Kept with the
    /// extension it was made for; created on first use.
    private var extensionRunners: [String: (installed: InstalledExtension, runner: ExtensionPanelActionRunner)] = [:]
    /// Builds a new runner for an extension. Injected so tests can hold runs.
    var makeExtensionActionRunner: (InstalledExtension) -> ExtensionPanelActionRunner = { installed in
        ExtensionPanelActionRunner(command: ExtensionPanelCommand(extension: installed))
    }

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
    /// Every repository's, for the All list and, while that's on, the badge.
    private(set) lazy var queueOverview: QueueOverviewModel = {
        let model = QueueOverviewModel()
        model.onAttention = { [weak self] in self?.queueAttentionChanged() }
        return model
    }()
    nonisolated(unsafe) private var scopeObserver: NSObjectProtocol?
    /// `[queue] enabled`: the Queue panel and its badge only while on.
    private(set) var queueEnabled = false
    /// Set in a remote window, whose files and queue aren't on this Mac.
    private let remote = RemoteWindow.current

    private var headerHeightConstraint: NSLayoutConstraint!
    private var headerView: NSView!
    /// The header's title row: all of it, but for the queue's switch under it.
    private let titleRow = NSLayoutGuide()
    private var titleRowHeight: NSLayoutConstraint!
    private var queueSwitch: QueueScopeSwitch!
    private var queueNeedsLabel: NSTextField!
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
        scopeObserver = NotificationCenter.default.addObserver(forName: .queueScopeChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.queueScopeChanged() }
        }
    }

    deinit {
        if let scopeObserver { NotificationCenter.default.removeObserver(scopeObserver) }
    }

    private func applyThemeColors() {
        applyBackground(enableBlur: true)
        titleLabel?.textColor = AppTheme.primaryText
        repoNameLabel?.textColor = AppTheme.mutedText
        queueNeedsLabel?.textColor = AppTheme.accent
        addWorktreeButton?.contentTintColor = AppTheme.mutedText
        refreshChangesButton?.contentTintColor = AppTheme.mutedText
        expandQueueButton?.contentTintColor = AppTheme.mutedText
        applyTextSizes()
    }

    private func applyTextSizes() {
        titleLabel.font = SidebarText.font(11, weight: .semibold)
        repoNameLabel.font = SidebarText.font(11)
        queueNeedsLabel.font = SidebarText.font(11, weight: .medium)
        titleRowHeight.constant = SidebarText.size(32)
        queueSwitch.style()
        applyHeaderHeight()
        for button in [addWorktreeButton, refreshChangesButton, expandQueueButton] {
            button?.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: SidebarText.size(13), weight: .regular)
            button?.constraints.forEach { if $0.firstItem === button { $0.constant = SidebarText.size(20) } }
        }
    }

    /// The queue's switch has a row of its own under the title's, the same height in both modes.
    private func applyHeaderHeight() {
        headerHeightConstraint.constant = SidebarText.size(32) + (queueSwitch.isHidden ? 0 : SidebarText.size(24) + 8)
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

        queueNeedsLabel = NSTextField(labelWithString: "")
        queueNeedsLabel.textColor = AppTheme.accent
        queueNeedsLabel.isHidden = true
        queueNeedsLabel.identifier = NSUserInterfaceItemIdentifier("queueNeeds")
        queueNeedsLabel.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(queueNeedsLabel)

        queueSwitch = QueueScopeSwitch(halves: true)
        queueSwitch.isHidden = true
        queueSwitch.onPick = { [weak self] in self?.queueHost?.pick(all: $0) }
        headerView.addSubview(queueSwitch)

        headerView.addLayoutGuide(titleRow)
        titleRowHeight = titleRow.heightAnchor.constraint(equalToConstant: 0)
        headerHeightConstraint = headerView.heightAnchor.constraint(equalToConstant: 0)
        applyTextSizes()
        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: topAnchor),
            headerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerHeightConstraint,
            titleRow.topAnchor.constraint(equalTo: headerView.topAnchor),
            titleRowHeight,

            queueSwitch.topAnchor.constraint(equalTo: titleRow.bottomAnchor),
            queueSwitch.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 12),
            queueSwitch.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -12),

            queueNeedsLabel.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
            queueNeedsLabel.trailingAnchor.constraint(equalTo: expandQueueButton.leadingAnchor, constant: -6),

            titleLabel.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 12),

            repoNameLabel.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
            repoNameLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 6),
            repoNameLabel.trailingAnchor.constraint(lessThanOrEqualTo: changesHeaderButtons.leadingAnchor, constant: -6),
            repoNameLabel.trailingAnchor.constraint(lessThanOrEqualTo: expandQueueButton.leadingAnchor, constant: -6),

            changesHeaderButtons.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
            changesHeaderButtons.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -8),

            expandQueueButton.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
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
        if let repo = queueHost?.repo, !repo.isEmpty {
            delegate?.sidebarContainer(self, didRequestQueueTabFor: repo)
            return
        }
        let path = !queueModel.root.isEmpty ? queueModel.root : (currentPath ?? "")
        guard !path.isEmpty else { return }
        delegate?.sidebarContainer(self, didRequestQueueTabFor: path)
    }

    private func updateHeaderChrome() {
        let showingChanges = remote == nil && currentExtensionPanelID == nil && currentPanel == .changes
        let showingQueue = remote == nil && currentExtensionPanelID == nil && currentPanel == .queue
        changesHeaderButtons?.isHidden = !showingChanges
        expandQueueButton?.isHidden = !showingQueue
        queueSwitch.isHidden = !showingQueue
        queueNeedsLabel.isHidden = true
        applyHeaderHeight()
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
            queueSwitch.all = QueueScope.shared.all
            let repo = queueHost?.repoName ?? ""
            repoNameLabel.stringValue = repo
            repoNameLabel.isHidden = repo.isEmpty
            repoNameLabel.toolTip = repo
            queueNeedsLabel.stringValue = queueOverview.needsText
            queueNeedsLabel.isHidden = queueHost?.showsList != true || queueOverview.needsText.isEmpty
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
            let queueVC = QueueHostViewController(model: queueModel, overview: queueOverview)
            queueVC.delegate = self
            queueVC.onHeaderInfoChanged = { [weak self] in self?.updateHeaderChrome() }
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
        unmountExtensionPanel()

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
        updateExtensionPanelActivity()
    }

    // MARK: - The queue

    /// `[queue] enabled`: on, the badge counts; off, the Queue panel gives way to Agents.
    func setQueueEnabled(_ on: Bool) {
        queueEnabled = on
        guard remote == nil else { return }
        queueModel.counting = on
        queueOverview.counting = on && QueueScope.shared.all
        if on, let currentPath { queueModel.follow(directory: currentPath, paneId: currentPaneID) }
        if !on && currentPanel == .queue && currentExtensionPanelID == nil { showPanel(.agents) }
        updateExtensionPanelActivity()
    }

    /// The queue panel, if created, and This repo's part of it.
    var queueHost: QueueHostViewController? { panelControllers[.queue] as? QueueHostViewController }
    var _queueController: QueuePanelViewController? { queueHost?.here }

    private func queueScopeChanged() {
        guard remote == nil else { return }
        queueOverview.counting = queueEnabled && QueueScope.shared.all
        queueAttentionChanged()
        updateHeaderChrome()
    }

    /// The badge counts every repository while All is on, else this one.
    private func queueAttentionChanged() {
        delegate?.sidebarContainer(self, queueAttentionChanged: QueueScope.shared.all ? queueOverview.needsYou : queueModel.attention)
    }

    /// Shows an item of `root`'s queue: in this panel when it has that queue or
    /// All is on, else in a queue tab, also while the panel is switching repositories.
    func openQueueItem(_ id: String, root: String, showPanel: () -> Void, openTab: () -> QueuePanelViewController?) {
        if QueueScope.shared.all {
            showPanel()
            queueHost?.openItem(root, id)
            return
        }
        if queueModel.shows(root) {
            showPanel()
            // Showing it follows the active pane, which may be elsewhere.
            if queueModel.shows(root), let panel = _queueController { return panel.openDrawerOnceLoaded(id, root: root) }
        }
        openTab()?.openDrawerOnceLoaded(id, root: root)
    }

    // MARK: - Extension panels

    /// Shows an extension's panel, creating its controller on first show.
    /// Ignored for an id not passed to `setExtensionPanels`.
    func showExtensionPanel(_ extensionID: String) {
        guard let installed = extensionPanels[extensionID], let spec = installed.manifest.panel else { return }
        panelControllers[currentPanel]?.view.removeFromSuperview()
        unmountExtensionPanel()

        currentExtensionPanelID = extensionID
        titleLabel.stringValue = spec.title.uppercased()
        updateHeaderChrome()

        let controller: ExtensionPanelViewController
        if let existing = extensionControllers[extensionID] {
            controller = existing
        } else {
            controller = ExtensionPanelViewController(installed: installed, actionRunner: extensionActionRunner(extensionID))
            extensionControllers[extensionID] = controller
        }
        let newView = controller.view
        contentView.addSubview(newView)
        newView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            newView.topAnchor.constraint(equalTo: contentView.topAnchor),
            newView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            newView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            newView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
        updateExtensionPanelActivity()
    }

    /// Replaces the set of extension panels. Pass the result of
    /// `InstalledExtension.panelExtensions`. A panel whose extension went away
    /// or changed loses its controller; if it was showing, the sidebar falls
    /// back to Files (gone) or rebuilds it (changed).
    func setExtensionPanels(_ extensions: [InstalledExtension]) {
        let updated = Dictionary(extensions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        extensionPanels = updated

        for (id, controller) in extensionControllers where updated[id] != controller.installed {
            controller.setActive(false)
            controller.view.removeFromSuperview()
            extensionControllers[id] = nil
        }
        for (id, entry) in extensionRunners where updated[id] != entry.installed {
            extensionRunners[id] = nil
        }

        if let current = currentExtensionPanelID {
            if updated[current] == nil {
                showPanel(.files)
            } else if extensionControllers[current] == nil {
                showExtensionPanel(current)
            }
        }
        updateExtensionPanelActivity()
    }

    /// The shared action runner for an extension passed to
    /// `setExtensionPanels`, created and wired on first use: tabs open through
    /// the delegate's connect-command path, URLs in the browser, copies on the
    /// pasteboard. Nil for an unknown id.
    func extensionActionRunner(_ extensionID: String) -> ExtensionPanelActionRunner? {
        guard let installed = extensionPanels[extensionID] else { return nil }
        if let existing = extensionRunners[extensionID], existing.installed == installed {
            return existing.runner
        }
        let runner = makeExtensionActionRunner(installed)
        runner.onOpenTab = { [weak self] commandLine in
            guard let self else { return }
            self.delegate?.sidebarContainer(self, didRequestConnectCommand: commandLine)
        }
        runner.onOpenURL = ExtensionPanelActionRunner.openInBrowser
        runner.onCopy = ExtensionPanelActionRunner.copyToPasteboard
        extensionRunners[extensionID] = (installed, runner)
        return runner
    }

    /// Runs an extension action as a click in its panel would: same runner,
    /// confirm prompt, effects, failure alert, and refresh of the panel if
    /// its controller exists. Used by the command palette.
    func performExtensionAction(_ action: ExtensionPanelAction, rowID: String?, extensionID: String) {
        extensionActionRunner(extensionID)?.perform(action, rowID: rowID)
    }

    private func unmountExtensionPanel() {
        guard let id = currentExtensionPanelID else { return }
        extensionControllers[id]?.view.removeFromSuperview()
        currentExtensionPanelID = nil
    }

    /// Only the showing extension panel, in a visible sidebar, refreshes.
    private func updateExtensionPanelActivity() {
        for (id, controller) in extensionControllers {
            controller.setActive(visible && id == currentExtensionPanelID)
        }
        // The queue panel refreshes only while it shows (its badge counts anyway).
        queueHost?.setActive(queueEnabled && visible && currentExtensionPanelID == nil && currentPanel == .queue)
    }

    /// Test hook: extension panels whose controllers exist so far.
    var _instantiatedExtensionPanels: Set<String> { Set(extensionControllers.keys) }

    /// Test hook: the controller for an extension panel, if created.
    func _extensionController(_ extensionID: String) -> ExtensionPanelViewController? {
        extensionControllers[extensionID]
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
        if visible, let extensionID = currentExtensionPanelID {
            if extensionControllers[extensionID]?.view.superview == nil {
                showExtensionPanel(extensionID)
            }
        } else if visible, panelControllers[currentPanel]?.view.superview == nil {
            showPanel(currentPanel)
        }
        updateExtensionPanelActivity()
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
        if currentExtensionPanelID == nil && currentPanel == .changes {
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
