import Cocoa

/// The commit message box. Cmd+Return commits, but only while this view is the
/// window's first responder, so Cmd+Return typed into a terminal pane never
/// commits a draft sitting here.
final class CommitMessageTextView: NSTextView {
    var onCommandReturn: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 36 = Return, 76 = keypad Enter.
        if flags == .command, event.keyCode == 36 || event.keyCode == 76,
           window?.firstResponder === self, let onCommandReturn {
            onCommandReturn()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The commit area. A click inside the message box that misses the text view
/// focuses the text view with the insertion point at the end of the draft.
final class CommitAreaView: NSView {
    weak var messageScrollView: NSScrollView?
    weak var messageTextView: NSTextView?

    override func mouseDown(with event: NSEvent) {
        if let scrollView = messageScrollView, let textView = messageTextView,
           window?.firstResponder !== textView,
           scrollView.frame.contains(convert(event.locationInWindow, from: nil)),
           window?.makeFirstResponder(textView) == true {
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            return
        }
        super.mouseDown(with: event)
    }
}

/// Uncommitted file table with keyboard navigation: Up/Down moves selection,
/// Return shows its changes, Space stages/unstages it.
private final class ChangesFileTableView: NSTableView {
    var onReturnKey: ((Int) -> Void)?
    var onSpaceKey: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        let row = selectedRow
        switch event.keyCode {
        case 36, 76: // Return / keypad Enter
            if row >= 0 {
                onReturnKey?(row)
                return
            }
        case 49: // Space
            if row >= 0 {
                onSpaceKey?(row)
                return
            }
        default:
            break
        }
        super.keyDown(with: event)
    }
}

/// Flipped clip-friendly container for the single scrolling body stack.
private final class FlippedStackContainer: NSView {
    override var isFlipped: Bool { true }
}

/// Clickable section header with disclosure triangle, title, and trailing slot.
private final class SectionHeaderView: NSView {
    var onToggle: (() -> Void)?
    private let divider = NSView()
    private let arrowLabel = NSTextField(labelWithString: "\u{25BE}")
    private let titleLabel = NSTextField(labelWithString: "")
    let trailingStack = NSStackView()
    private lazy var height = heightAnchor.constraint(equalToConstant: 0)
    private lazy var arrowWidth = arrowLabel.widthAnchor.constraint(equalToConstant: 0)

    var isOpen: Bool = true {
        didSet { arrowLabel.stringValue = isOpen ? "\u{25BE}" : "\u{25B8}" }
    }

    var title: String = "" {
        didSet { titleLabel.stringValue = title }
    }

    init(title: String, open: Bool) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        arrowLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(arrowLabel)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        trailingStack.orientation = .horizontal
        trailingStack.spacing = 4
        trailingStack.alignment = .centerY
        trailingStack.setContentHuggingPriority(.required, for: .horizontal)
        trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(trailingStack)

        NSLayoutConstraint.activate([
            height,
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            arrowLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            arrowLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrowWidth,

            titleLabel.leadingAnchor.constraint(equalTo: arrowLabel.trailingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -6),

            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        self.title = title
        self.isOpen = open
        // Property observers don't run for what init sets.
        titleLabel.stringValue = title
        arrowLabel.stringValue = open ? "\u{25BE}" : "\u{25B8}"
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme() {
        divider.layer?.backgroundColor = AppTheme.divider.cgColor
        arrowLabel.textColor = AppTheme.mutedText
        titleLabel.textColor = AppTheme.primaryText
        arrowLabel.font = SidebarText.font(11)
        titleLabel.font = SidebarText.font(11, weight: .semibold)
        height.constant = SidebarText.size(28)
        arrowWidth.constant = SidebarText.size(12)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if trailingStack.frame.contains(point) {
            super.mouseDown(with: event)
            return
        }
        onToggle?()
    }
}

/// Root view reporting visibility transitions to pause background refreshes while hidden.
private final class ChangesPanelRootView: NSView {
    var onVisibilityMayHaveChanged: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onVisibilityMayHaveChanged?()
    }

    override func viewDidHide() {
        super.viewDidHide()
        onVisibilityMayHaveChanged?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onVisibilityMayHaveChanged?()
    }
}

protocol ChangesPanelDelegate: AnyObject {
    func changesPanelTabs(_ panel: ChangesPanelViewController) -> [TabModel]
    func changesPanel(_ panel: ChangesPanelViewController, didRequestUncommittedChangesFor repositoryPath: String, focusedFilePath: String?)
    func changesPanel(_ panel: ChangesPanelViewController, didRequestBranchChangesFor repositoryPath: String, defaultBranch: String, focusedFilePath: String?)
    func changesPanel(_ panel: ChangesPanelViewController, didRequestOpenFile url: URL)
    func changesPanel(_ panel: ChangesPanelViewController, didRequestOpenWorktree path: String, command: [String]?)
    func changesPanel(_ panel: ChangesPanelViewController, didRequestRetargetChanges repositoryPath: String)
    func changesPanel(_ panel: ChangesPanelViewController, didUpdateTitle title: String)
}

/// The combined Changes panel: the repository's worktrees (hidden when only
/// the main checkout exists), and below them the selected worktree's branch
/// bar, uncommitted files, committed vs base files, checks, pull request,
/// pinned commit box, and Finish <branch> menu.
final class ChangesPanelViewController: NSViewController {
    weak var delegate: ChangesPanelDelegate?

    let gitStatusModel = GitStatusModel()
    let worktreeModel = WorktreeModel()
    private(set) lazy var selection = ChangesSelection(git: gitStatusModel, worktrees: worktreeModel)

    // Worktree row view model (sorted: needs you, working, done, changed, clean, main last)
    nonisolated struct WorktreeRow: Equatable {
        let item: WorktreeModel.Item
        let agentState: AgentState?
        let hasPane: Bool

        var path: String { item.path }
        var branch: String { item.branch }
        var isPrimary: Bool { item.isPrimary }
        var displayName: String { item.branch.isEmpty ? "(detached)" : item.branch }
    }

    private var worktreeRows: [WorktreeRow] = []
    private var lastDirectory = ""

    // Per-worktree commit message drafts
    private var drafts: [String: String] = [:]
    private var draftRoot = ""
    private var draftBeforeCommit: [String: String] = [:]
    private var selectedUncommittedPath: String?

    // Section disclosure state
    private var formOpen = false
    private var selectedAgent: WorktreeAgent = .none
    private var uncommittedOpen = true
    private var committedOpen = false
    private var checksChoice: Bool?
    private var lastChecksNeedYou = false
    private var prOpen = false

    // Merge remove offer
    private var removeOfferBranch = ""
    private var removeOfferPath = ""
    nonisolated(unsafe) private var okDismissWork: DispatchWorkItem?
    nonisolated(unsafe) private var handoffClearWork: DispatchWorkItem?
    private var handoffNoteText = ""
    nonisolated(unsafe) private var pendingWorktreeReload: DispatchWorkItem?
    private var mergeSheet: MergeSheet?

    // Captured context for menus
    private var contextMenuFile: GitFileItem?
    private var contextMenuFileRoot = ""
    private var contextMenuRow: WorktreeRow?
    private var contextMenuWithFiles = false
    private var finishMenuRow: WorktreeRow?

    // UI Elements
    private var emptyLabel: NSTextField!
    private var mainContainer: NSView!

    // (1) Top stack: new worktree form + messages + worktrees header & list
    private var topStack: NSStackView!
    private var createFormView: NSView!
    private var branchInput: NSTextField!
    private var createButton: QueueActionButton!
    private var andRunLabel: NSTextField!
    private var agentChoiceButtons: [WorktreeAgent: NSButton] = [:]

    private var messageStack: NSStackView!
    private var activityRow: NSStackView!
    private var activitySpinner: NSProgressIndicator!
    private var activityLabel: NSTextField!
    private var messageLabel: NSTextField!
    private var detailLabel: NSTextField!
    private var removeOfferButton: NSButton!

    private var worktreesHeaderLabel: NSTextField!
    private var worktreesScrollView: NSScrollView!
    private var worktreesTableView: NSTableView!
    private var worktreesHeightConstraint: NSLayoutConstraint!

    // (3) Branch bar
    private var branchBar: NSView!
    private var branchBarDivider: NSView!
    private var branchLabel: NSTextField!
    private var pullButton: NSButton!
    private var pushButton: NSButton!
    private var moreButton: NSButton!
    private var gitErrorLabel: NSTextField!
    /// The branch bar ends below the error when there is one, else below its buttons.
    private var branchBarBottomBelowError: NSLayoutConstraint!
    private var branchBarBottomBelowButtons: NSLayoutConstraint!

    // (4) One scrolling list
    private var bodyScrollView: NSScrollView!
    private var bodyStack: NSStackView!

    private var uncommittedHeader: SectionHeaderView!
    private var stageToggleAllButton: NSButton!
    private var filterNoteLabel: NSTextField!
    private var uncommittedTableView: ChangesFileTableView!
    private var uncommittedTableHeight: NSLayoutConstraint!
    private var cleanLabel: NSTextField!

    // Committed vs base: pinned above the commit box, outside the list.
    // Open, its files take up to half the room and scroll on their own.
    private var committedArea: NSStackView!
    private var committedHeader: SectionHeaderView!
    private var committedScrollView: NSScrollView!
    private var committedTableView: NSTableView!
    private var committedScrollHeight: NSLayoutConstraint!
    /// The worktree the committed list was last scrolled in; another one starts at the top.
    private var committedRoot = ""

    private var checksSectionContainer: NSStackView!
    private var checksHeader: SectionHeaderView!
    private var checksHeaderStatusLabel: NSTextField!
    private var checksBodyStack: NSStackView!

    private var prSectionContainer: NSStackView!
    private var prHeader: SectionHeaderView!
    private var prHeaderOpenButton: NSButton!
    private var prHeaderStatusLabel: NSTextField!
    private var prBodyStack: NSStackView!

    private var handoffNoteLabel: NSTextField!

    // (5) Pinned commit area
    private var commitContainer: CommitAreaView!
    private var hooksNoteLabel: NSTextField!
    /// Exactly one is active, by whether the hooks note is shown.
    private var commitBoxBelowNote: NSLayoutConstraint!
    private var commitBoxAtTop: NSLayoutConstraint!
    private var commitScrollView: NSScrollView!
    private var commitMessageTextView: CommitMessageTextView!
    private var stagedCountLabel: NSTextField!
    private var commitButton: QueueActionButton!
    private var finishButton: NSButton!

    private var themeObserver: ThemeObserver?
    private var fileRowHeight: CGFloat { SidebarText.size(24) }
    private var worktreeRowHeight: CGFloat { SidebarText.size(42) }
    private lazy var branchInputHeight = branchInput.heightAnchor.constraint(equalToConstant: 0)
    private var branchButtonsHeight: NSLayoutConstraint!
    private lazy var commitMessageHeight = commitScrollView.heightAnchor.constraint(equalToConstant: 0)

    // MARK: - Lifecycle

    override func loadView() {
        let rootView = ChangesPanelRootView()
        rootView.onVisibilityMayHaveChanged = { [weak self] in self?.visibilityMayHaveChanged() }
        view = rootView
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        applyTextSizes()
        setupBindings()
        themeObserver = ThemeObserver { [weak self] in self?.applyThemeColors() }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        okDismissWork?.cancel()
        handoffClearWork?.cancel()
        pendingWorktreeReload?.cancel()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateWorktreesHeight()
        updateCommittedHeight()
        if let commitScrollView, let textView = commitMessageTextView {
            let content = commitScrollView.contentSize
            let floor = NSSize(width: 0, height: content.height)
            if textView.minSize != floor {
                textView.minSize = floor
                if textView.frame.height < content.height {
                    textView.setFrameSize(NSSize(width: content.width, height: content.height))
                }
            }
        }
    }

    private var isPanelVisible: Bool {
        guard let window = view.window else { return false }
        return !view.isHiddenOrHasHiddenAncestor && window.occlusionState.contains(.visible)
    }

    private func visibilityMayHaveChanged() {
        let visible = isPanelVisible
        gitStatusModel.setPanelVisible(visible)
        PullRequestModel.shared?.setPanelVisible(visible)
        if visible && !lastDirectory.isEmpty {
            worktreeModel.refresh(directory: lastDirectory)
        }
    }

    @objc private func windowOcclusionChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === view.window else { return }
        visibilityMayHaveChanged()
    }

    // MARK: - Public API (called by SidebarContainerView)

    func follow(paneID: String, directory: String) {
        lastDirectory = directory
        selection.follow(paneID: paneID, directory: directory)
        if isViewLoaded && isPanelVisible {
            worktreeModel.refresh(directory: directory)
        }
    }

    func promptReturned(paneID: String, directory: String) {
        lastDirectory = directory
        selection.promptReturned(paneID: paneID, directory: directory)
    }

    func refreshAll() {
        gitStatusModel.refreshStatus(force: true)
        worktreeModel.refresh(directory: lastDirectory)
        PullRequestModel.shared?.refresh()
        if !gitStatusModel.repositoryPath.isEmpty {
            VerifyModel.shared?.refresh(gitStatusModel.repositoryPath)
        }
    }

    func toggleNewWorktreeForm() {
        guard !gitStatusModel.repositoryPath.isEmpty else { return }
        formOpen.toggle()
        createFormView?.isHidden = !formOpen
        if formOpen {
            view.window?.makeFirstResponder(branchInput)
        }
    }

    /// Refreshes the worktree list (and its file counts) when the panel is
    /// visible, e.g. after an agent turn changes files in another worktree.
    func refreshWorktreesIfVisible() {
        guard isViewLoaded, isPanelVisible else { return }
        worktreeModel.refresh()
    }

    /// Repository name shown muted next to "CHANGES" in the sidebar header bar,
    /// or empty when no repository is active.
    var headerRepoName: String {
        let root = gitStatusModel.repositoryPath
        guard !root.isEmpty else { return "" }
        let primary = worktreeModel.primaryPath.isEmpty ? root : worktreeModel.primaryPath
        return URL(fileURLWithPath: primary).lastPathComponent
    }

    // MARK: - Helpers

    private var currentRoot: String { gitStatusModel.repositoryPath }
    private var hasRepository: Bool { !currentRoot.isEmpty }
    private var mainRow: WorktreeRow? { worktreeRows.first(where: \.isPrimary) }
    private var selectedRow: WorktreeRow? {
        guard hasRepository else { return nil }
        let clean = Verify.cleanPath(currentRoot)
        return worktreeRows.first(where: { Verify.cleanPath($0.path) == clean })
    }
    private var mergeTarget: String {
        if let branch = mainRow?.branch, !branch.isEmpty { return branch }
        return "HEAD"
    }

    private func canFinish(_ row: WorktreeRow?) -> Bool {
        guard let row else { return false }
        return !row.isPrimary && !row.branch.isEmpty
    }

    private func nameOf(_ path: String) -> String {
        let clean = Verify.cleanPath(path)
        if let row = worktreeRows.first(where: { Verify.cleanPath($0.path) == clean }) {
            return row.displayName
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func changedCount(_ row: WorktreeRow) -> Int {
        if Verify.cleanPath(row.path) == Verify.cleanPath(currentRoot), !gitStatusModel.currentBranch.isEmpty {
            return gitStatusModel.files.count
        }
        return row.item.changed + row.item.conflicted
    }

    private func stateText(_ row: WorktreeRow) -> String {
        switch row.agentState {
        case .ready: return "needs you"
        case .working: return "working"
        case .done: return "done"
        default:
            return !row.item.dirty && changedCount(row) == 0 ? "clean" : ""
        }
    }

    private func stateColor(_ state: AgentState?) -> NSColor {
        switch state {
        case .ready: return AppTheme.warning
        case .working: return AppTheme.accent
        case .done: return AppTheme.success
        default: return AppTheme.mutedText
        }
    }

    private func detailText(_ row: WorktreeRow) -> String {
        var parts: [String] = []
        if row.isPrimary { parts.append("main checkout") }
        let n = changedCount(row)
        if n > 0 {
            parts.append(n == 1 ? "1 file" : "\(n) files")
        } else if row.item.dirty && Verify.cleanPath(row.path) != Verify.cleanPath(currentRoot) {
            parts.append("uncommitted")
        }
        if row.item.conflicted > 0 { parts.append("\(row.item.conflicted) conflicted") }
        if row.item.ahead > 0 { parts.append("\u{2191}\(row.item.ahead)") }
        if let vs = VerifyModel.shared?.state(for: row.path) {
            if vs.status == .running {
                parts.append("\u{25CF} checks")
            } else if vs.status == .done && !vs.stale {
                parts.append(vs.failed > 0 ? "\u{2717} checks" : "\u{2713} checks")
            }
        }
        if let pr = PullRequestModel.shared?.knownPR(for: row.path), pr.branch == row.branch, !row.branch.isEmpty {
            parts.append("#\(pr.number)")
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    private func rowTooltip(_ row: WorktreeRow) -> String {
        let home = NSHomeDirectory()
        let prettyPath = row.path.hasPrefix(home) ? "~" + row.path.dropFirst(home.count) : row.path
        var lines: [String] = [
            row.displayName + (row.isPrimary ? "  (main checkout)" : ""),
            "\(row.item.head)  \(prettyPath)"
        ]
        if row.item.ahead > 0 {
            lines.append(row.item.ahead == 1
                ? "1 commit ahead of \(mergeTarget)"
                : "\(row.item.ahead) commits ahead of \(mergeTarget)")
        }
        lines.append("Double-click to go to its pane")
        return lines.joined(separator: "\n")
    }

    /// Pure sorting helper matching Linux: needs you, working, done, changed, clean, with main last.
    nonisolated static func sortRows(_ lhs: WorktreeRow, _ rhs: WorktreeRow) -> Bool {
        if lhs.isPrimary != rhs.isPrimary { return !lhs.isPrimary }
        let lp = rowPriority(lhs), rp = rowPriority(rhs)
        if lp != rp { return lp < rp }
        return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
    }

    private nonisolated static func rowPriority(_ row: WorktreeRow) -> Int {
        if let state = row.agentState, state != .idle { return agentPriority(state) }
        return row.item.dirty ? 4 : 5
    }

    private nonisolated static func agentPriority(_ state: AgentState) -> Int {
        switch state {
        case .ready: return 0
        case .working: return 1
        case .done: return 2
        case .idle: return 3
        }
    }

    /// A drafted message fills the box only if the person didn't type there while it was drafting.
    nonisolated static func draftMayFill(typedBefore: String, typedNow: String) -> Bool {
        typedBefore == typedNow
    }

    // MARK: - UI Setup

    private func setupUI() {
        emptyLabel = NSTextField(wrappingLabelWithString: "The focused pane isn't in a git repository.")
        emptyLabel.textColor = AppTheme.secondaryText
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)

        mainContainer = NSView()
        mainContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mainContainer)

        setupTopSection()
        setupBranchBar()
        setupBodyScrollView()
        setupCommittedArea()
        setupCommitArea()

        NSLayoutConstraint.activate([
            emptyLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            emptyLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),

            mainContainer.topAnchor.constraint(equalTo: view.topAnchor),
            mainContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mainContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            mainContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            topStack.topAnchor.constraint(equalTo: mainContainer.topAnchor),
            topStack.leadingAnchor.constraint(equalTo: mainContainer.leadingAnchor),
            topStack.trailingAnchor.constraint(equalTo: mainContainer.trailingAnchor),

            branchBar.topAnchor.constraint(equalTo: topStack.bottomAnchor),
            branchBar.leadingAnchor.constraint(equalTo: mainContainer.leadingAnchor),
            branchBar.trailingAnchor.constraint(equalTo: mainContainer.trailingAnchor),

            bodyScrollView.topAnchor.constraint(equalTo: branchBar.bottomAnchor),
            bodyScrollView.leadingAnchor.constraint(equalTo: mainContainer.leadingAnchor),
            bodyScrollView.trailingAnchor.constraint(equalTo: mainContainer.trailingAnchor),
            bodyScrollView.bottomAnchor.constraint(equalTo: committedArea.topAnchor),

            committedArea.leadingAnchor.constraint(equalTo: mainContainer.leadingAnchor),
            committedArea.trailingAnchor.constraint(equalTo: mainContainer.trailingAnchor),
            committedArea.bottomAnchor.constraint(equalTo: commitContainer.topAnchor),

            commitContainer.leadingAnchor.constraint(equalTo: mainContainer.leadingAnchor),
            commitContainer.trailingAnchor.constraint(equalTo: mainContainer.trailingAnchor),
            commitContainer.bottomAnchor.constraint(equalTo: mainContainer.bottomAnchor)
        ])
    }

    private func setupTopSection() {
        topStack = NSStackView()
        topStack.orientation = .vertical
        topStack.alignment = .width
        topStack.spacing = 0
        topStack.translatesAutoresizingMaskIntoConstraints = false
        mainContainer.addSubview(topStack)

        // (1a) Inline new worktree form
        createFormView = NSView()
        createFormView.translatesAutoresizingMaskIntoConstraints = false
        createFormView.isHidden = true

        branchInput = NSTextField()
        branchInput.placeholderString = "New branch, e.g. feature/login"
        branchInput.delegate = self
        branchInput.translatesAutoresizingMaskIntoConstraints = false

        createButton = QueueActionButton("Create", primary: true, inSidebar: true) { [weak self] in self?.createWorktreeSubmitted() }
        createButton.isEnabled = false
        createButton.translatesAutoresizingMaskIntoConstraints = false

        andRunLabel = NSTextField(labelWithString: "and run")
        andRunLabel.textColor = AppTheme.secondaryText

        let agentRow = NSStackView()
        agentRow.orientation = .horizontal
        agentRow.spacing = 6
        agentRow.alignment = .centerY
        agentRow.translatesAutoresizingMaskIntoConstraints = false
        agentRow.addArrangedSubview(createButton)
        agentRow.addArrangedSubview(andRunLabel)
        for agent in WorktreeAgent.allCases {
            let btn = NSButton(title: agent.rawValue, target: self, action: #selector(agentChoiceClicked(_:)))
            btn.isBordered = false
            btn.font = SidebarText.font(11)
            btn.tag = WorktreeAgent.allCases.firstIndex(of: agent) ?? 0
            agentChoiceButtons[agent] = btn
            agentRow.addArrangedSubview(btn)
        }
        updateAgentChoiceStyles()

        createFormView.addSubview(branchInput)
        createFormView.addSubview(agentRow)
        NSLayoutConstraint.activate([
            branchInput.topAnchor.constraint(equalTo: createFormView.topAnchor, constant: 8),
            branchInput.leadingAnchor.constraint(equalTo: createFormView.leadingAnchor, constant: 12),
            branchInput.trailingAnchor.constraint(equalTo: createFormView.trailingAnchor, constant: -12),
            branchInputHeight,

            agentRow.topAnchor.constraint(equalTo: branchInput.bottomAnchor, constant: 6),
            agentRow.leadingAnchor.constraint(equalTo: createFormView.leadingAnchor, constant: 12),
            agentRow.trailingAnchor.constraint(lessThanOrEqualTo: createFormView.trailingAnchor, constant: -12),
            agentRow.bottomAnchor.constraint(equalTo: createFormView.bottomAnchor, constant: -8)
        ])
        topStack.addArrangedSubview(createFormView)

        // (1b) Worktree messages & activity
        activitySpinner = NSProgressIndicator()
        activitySpinner.style = .spinning
        activitySpinner.controlSize = .small
        activitySpinner.isDisplayedWhenStopped = false
        activityLabel = NSTextField(labelWithString: "")
        activityLabel.textColor = AppTheme.secondaryText
        activityLabel.lineBreakMode = .byTruncatingTail
        activityRow = NSStackView(views: [activitySpinner, activityLabel])
        activityRow.orientation = .horizontal
        activityRow.spacing = 6

        messageLabel = NSTextField(wrappingLabelWithString: "")
        detailLabel = NSTextField(wrappingLabelWithString: "")
        detailLabel.textColor = AppTheme.secondaryText
        detailLabel.maximumNumberOfLines = 10
        detailLabel.isSelectable = false
        for label in [messageLabel!, detailLabel!] {
            label.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(worktreeMessageClicked)))
        }

        removeOfferButton = NSButton(title: "", target: self, action: #selector(removeOfferClicked))

        messageStack = NSStackView(views: [activityRow, messageLabel, detailLabel, removeOfferButton])
        messageStack.orientation = .vertical
        messageStack.alignment = .leading
        messageStack.spacing = 4
        messageStack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        messageStack.isHidden = true
        topStack.addArrangedSubview(messageStack)

        // (2) WORKTREES header + list
        worktreesHeaderLabel = NSTextField(labelWithString: "WORKTREES")
        worktreesHeaderLabel.textColor = AppTheme.secondaryText
        let wtHeaderContainer = NSView()
        wtHeaderContainer.translatesAutoresizingMaskIntoConstraints = false
        worktreesHeaderLabel.translatesAutoresizingMaskIntoConstraints = false
        wtHeaderContainer.addSubview(worktreesHeaderLabel)
        NSLayoutConstraint.activate([
            worktreesHeaderLabel.topAnchor.constraint(equalTo: wtHeaderContainer.topAnchor, constant: 6),
            worktreesHeaderLabel.leadingAnchor.constraint(equalTo: wtHeaderContainer.leadingAnchor, constant: 12),
            worktreesHeaderLabel.bottomAnchor.constraint(equalTo: wtHeaderContainer.bottomAnchor, constant: -2)
        ])
        wtHeaderContainer.isHidden = true
        topStack.addArrangedSubview(wtHeaderContainer)

        worktreesScrollView = NSScrollView()
        worktreesScrollView.translatesAutoresizingMaskIntoConstraints = false
        worktreesScrollView.hasVerticalScroller = true
        worktreesScrollView.autohidesScrollers = true
        worktreesScrollView.borderType = .noBorder
        worktreesScrollView.drawsBackground = true
        worktreesScrollView.backgroundColor = AppTheme.sidebarBackground
        worktreesScrollView.isHidden = true

        worktreesTableView = NSTableView()
        worktreesTableView.headerView = nil
        worktreesTableView.backgroundColor = AppTheme.sidebarBackground
        worktreesTableView.usesAlternatingRowBackgroundColors = false
        worktreesTableView.selectionHighlightStyle = .none
        if #available(macOS 12.0, *) { worktreesTableView.style = .plain }
        worktreesTableView.dataSource = self
        worktreesTableView.delegate = self
        worktreesTableView.target = self
        worktreesTableView.action = #selector(worktreeRowClicked)
        worktreesTableView.doubleAction = #selector(worktreeRowDoubleClicked)
        let wtCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("WorktreeRow"))
        wtCol.isEditable = false
        worktreesTableView.addTableColumn(wtCol)
        let wtMenu = NSMenu()
        wtMenu.autoenablesItems = false
        wtMenu.delegate = self
        worktreesTableView.menu = wtMenu

        worktreesScrollView.documentView = worktreesTableView
        worktreesHeightConstraint = worktreesScrollView.heightAnchor.constraint(equalToConstant: 0)
        worktreesHeightConstraint.isActive = true
        topStack.addArrangedSubview(worktreesScrollView)
    }

    private func setupBranchBar() {
        branchBar = NSView()
        branchBar.wantsLayer = true
        branchBar.layer?.backgroundColor = AppTheme.headerBackground.cgColor
        branchBar.translatesAutoresizingMaskIntoConstraints = false
        mainContainer.addSubview(branchBar)

        branchBarDivider = NSView()
        branchBarDivider.wantsLayer = true
        branchBarDivider.layer?.backgroundColor = AppTheme.divider.cgColor
        branchBarDivider.translatesAutoresizingMaskIntoConstraints = false
        branchBar.addSubview(branchBarDivider)

        branchLabel = NSTextField(labelWithString: "")
        branchLabel.textColor = AppTheme.accent
        branchLabel.lineBreakMode = .byTruncatingMiddle
        branchLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        branchLabel.translatesAutoresizingMaskIntoConstraints = false
        branchBar.addSubview(branchLabel)

        pullButton = makeSmallButton(title: "Pull", action: #selector(pullClicked))
        pushButton = makeSmallButton(title: "Push", action: #selector(pushClicked))
        moreButton = makeSmallButton(title: "\u{22EF}", action: #selector(moreClicked))
        moreButton.toolTip = "More"

        let buttonRow = NSStackView(views: [pullButton, pushButton, moreButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 4
        buttonRow.setContentHuggingPriority(.required, for: .horizontal)
        buttonRow.setContentCompressionResistancePriority(.required, for: .horizontal)
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        branchBar.addSubview(buttonRow)
        branchButtonsHeight = buttonRow.heightAnchor.constraint(equalToConstant: 0)

        gitErrorLabel = NSTextField(labelWithString: "")
        gitErrorLabel.textColor = AppTheme.error
        gitErrorLabel.lineBreakMode = .byTruncatingTail
        gitErrorLabel.isHidden = true
        gitErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        branchBar.addSubview(gitErrorLabel)

        NSLayoutConstraint.activate([
            branchBarDivider.topAnchor.constraint(equalTo: branchBar.topAnchor),
            branchBarDivider.leadingAnchor.constraint(equalTo: branchBar.leadingAnchor),
            branchBarDivider.trailingAnchor.constraint(equalTo: branchBar.trailingAnchor),
            branchBarDivider.heightAnchor.constraint(equalToConstant: 1),

            branchLabel.leadingAnchor.constraint(equalTo: branchBar.leadingAnchor, constant: 12),
            branchLabel.centerYAnchor.constraint(equalTo: buttonRow.centerYAnchor),
            branchLabel.trailingAnchor.constraint(lessThanOrEqualTo: buttonRow.leadingAnchor, constant: -6),

            buttonRow.topAnchor.constraint(equalTo: branchBar.topAnchor, constant: 6),
            buttonRow.trailingAnchor.constraint(equalTo: branchBar.trailingAnchor, constant: -10),
            branchButtonsHeight,

            gitErrorLabel.topAnchor.constraint(equalTo: buttonRow.bottomAnchor, constant: 4),
            gitErrorLabel.leadingAnchor.constraint(equalTo: branchBar.leadingAnchor, constant: 12),
            gitErrorLabel.trailingAnchor.constraint(equalTo: branchBar.trailingAnchor, constant: -12)
        ])
        branchBarBottomBelowError = gitErrorLabel.bottomAnchor.constraint(equalTo: branchBar.bottomAnchor, constant: -6)
        branchBarBottomBelowButtons = buttonRow.bottomAnchor.constraint(equalTo: branchBar.bottomAnchor, constant: -6)
        branchBarBottomBelowButtons.isActive = true
    }

    private func setupBodyScrollView() {
        bodyScrollView = NSScrollView()
        bodyScrollView.translatesAutoresizingMaskIntoConstraints = false
        bodyScrollView.hasVerticalScroller = true
        bodyScrollView.hasHorizontalScroller = false
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.borderType = .noBorder
        bodyScrollView.drawsBackground = true
        bodyScrollView.backgroundColor = AppTheme.sidebarBackground
        bodyScrollView.contentView.drawsBackground = true
        bodyScrollView.contentView.backgroundColor = AppTheme.sidebarBackground
        mainContainer.addSubview(bodyScrollView)

        let document = FlippedStackContainer()
        document.translatesAutoresizingMaskIntoConstraints = false

        bodyStack = NSStackView()
        bodyStack.orientation = .vertical
        bodyStack.alignment = .width
        bodyStack.spacing = 0
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(bodyStack)
        bodyScrollView.documentView = document

        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: bodyScrollView.contentView.widthAnchor),
            // At least as tall as the visible area; the spacer below takes the slack.
            document.heightAnchor.constraint(greaterThanOrEqualTo: bodyScrollView.contentView.heightAnchor),
            bodyStack.topAnchor.constraint(equalTo: document.topAnchor),
            bodyStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            bodyStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            bodyStack.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ])

        // Section 1: Uncommitted
        uncommittedHeader = SectionHeaderView(title: "Uncommitted", open: uncommittedOpen)
        uncommittedHeader.onToggle = { [weak self] in
            guard let self else { return }
            self.uncommittedOpen.toggle()
            self.uncommittedHeader.isOpen = self.uncommittedOpen
            self.updateUncommittedSection()
        }
        stageToggleAllButton = makeSmallButton(title: "Stage all", action: #selector(stageToggleAllClicked))
        uncommittedHeader.trailingStack.addArrangedSubview(stageToggleAllButton)
        bodyStack.addArrangedSubview(uncommittedHeader)

        filterNoteLabel = makeNoteLabel()
        let filterNoteContainer = NSView()
        filterNoteContainer.translatesAutoresizingMaskIntoConstraints = false
        filterNoteContainer.isHidden = true
        filterNoteContainer.addSubview(filterNoteLabel)
        bodyStack.addArrangedSubview(filterNoteContainer)
        NSLayoutConstraint.activate([
            filterNoteContainer.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            filterNoteLabel.topAnchor.constraint(equalTo: filterNoteContainer.topAnchor, constant: 2),
            filterNoteLabel.leadingAnchor.constraint(equalTo: filterNoteContainer.leadingAnchor, constant: 26),
            filterNoteLabel.trailingAnchor.constraint(equalTo: filterNoteContainer.trailingAnchor, constant: -12),
            filterNoteLabel.bottomAnchor.constraint(equalTo: filterNoteContainer.bottomAnchor, constant: -8)
        ])

        uncommittedTableView = ChangesFileTableView()
        uncommittedTableView.headerView = nil
        uncommittedTableView.backgroundColor = AppTheme.sidebarBackground
        uncommittedTableView.usesAlternatingRowBackgroundColors = false
        uncommittedTableView.selectionHighlightStyle = .regular
        uncommittedTableView.allowsMultipleSelection = false
        uncommittedTableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        if #available(macOS 12.0, *) { uncommittedTableView.style = .plain }
        uncommittedTableView.dataSource = self
        uncommittedTableView.delegate = self
        uncommittedTableView.target = self
        uncommittedTableView.action = #selector(uncommittedTableClicked)
        uncommittedTableView.onReturnKey = { [weak self] row in
            guard let self, let file = self.gitStatusModel.files[safe: row] else { return }
            self.delegate?.changesPanel(self, didRequestUncommittedChangesFor: self.currentRoot, focusedFilePath: self.fullPath(file.path, in: self.currentRoot))
        }
        uncommittedTableView.onSpaceKey = { [weak self] row in
            guard let self, let file = self.gitStatusModel.files[safe: row] else { return }
            if file.isStaged { self.gitStatusModel.unstageFile(file) }
            else { self.gitStatusModel.stageFile(file) }
        }
        addFileColumns(to: uncommittedTableView, includeAction: true)
        let fileMenu = NSMenu()
        fileMenu.autoenablesItems = false
        fileMenu.delegate = self
        uncommittedTableView.menu = fileMenu
        uncommittedTableView.translatesAutoresizingMaskIntoConstraints = false
        uncommittedTableHeight = uncommittedTableView.heightAnchor.constraint(equalToConstant: 0)
        uncommittedTableHeight.isActive = true
        bodyStack.addArrangedSubview(uncommittedTableView)

        cleanLabel = NSTextField(labelWithString: "Nothing to commit")
        cleanLabel.textColor = AppTheme.secondaryText
        let cleanContainer = NSView()
        cleanContainer.translatesAutoresizingMaskIntoConstraints = false
        cleanLabel.translatesAutoresizingMaskIntoConstraints = false
        cleanContainer.addSubview(cleanLabel)
        NSLayoutConstraint.activate([
            cleanLabel.topAnchor.constraint(equalTo: cleanContainer.topAnchor, constant: 4),
            cleanLabel.leadingAnchor.constraint(equalTo: cleanContainer.leadingAnchor, constant: 26),
            cleanLabel.bottomAnchor.constraint(equalTo: cleanContainer.bottomAnchor, constant: -8)
        ])
        bodyStack.addArrangedSubview(cleanContainer)

        // Section 2: Checks
        checksSectionContainer = NSStackView()
        checksSectionContainer.orientation = .vertical
        checksSectionContainer.alignment = .width
        checksSectionContainer.spacing = 0
        checksSectionContainer.isHidden = true

        checksHeader = SectionHeaderView(title: "Checks", open: false)
        checksHeader.onToggle = { [weak self] in
            guard let self else { return }
            self.checksChoice = !self.checksIsOpen
            self.rebuildChecksSection()
        }
        checksHeaderStatusLabel = NSTextField(labelWithString: "")
        checksHeaderStatusLabel.textColor = AppTheme.secondaryText
        checksHeader.trailingStack.addArrangedSubview(checksHeaderStatusLabel)
        checksSectionContainer.addArrangedSubview(checksHeader)

        checksBodyStack = NSStackView()
        checksBodyStack.orientation = .vertical
        checksBodyStack.alignment = .leading
        checksBodyStack.spacing = 4
        checksBodyStack.edgeInsets = NSEdgeInsets(top: 2, left: 10, bottom: 8, right: 10)
        checksSectionContainer.addArrangedSubview(checksBodyStack)
        bodyStack.addArrangedSubview(checksSectionContainer)
        // `.width` alignment alone lets the section shrink to its content.
        NSLayoutConstraint.activate([
            checksSectionContainer.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            checksHeader.widthAnchor.constraint(equalTo: checksSectionContainer.widthAnchor),
            checksBodyStack.widthAnchor.constraint(equalTo: checksSectionContainer.widthAnchor)
        ])

        // Section 3: Pull Request
        prSectionContainer = NSStackView()
        prSectionContainer.orientation = .vertical
        prSectionContainer.alignment = .width
        prSectionContainer.spacing = 0
        prSectionContainer.isHidden = true

        prHeader = SectionHeaderView(title: "Pull request", open: prOpen)
        prHeader.onToggle = { [weak self] in
            guard let self else { return }
            self.prOpen.toggle()
            self.prHeader.isOpen = self.prOpen
            self.rebuildPullRequestSection()
        }
        prHeaderOpenButton = makeSmallButton(title: "Open PR\u{2026}", action: #selector(openPRClicked))
        prHeaderStatusLabel = NSTextField(labelWithString: "")
        prHeader.trailingStack.addArrangedSubview(prHeaderOpenButton)
        prHeader.trailingStack.addArrangedSubview(prHeaderStatusLabel)
        prSectionContainer.addArrangedSubview(prHeader)

        prBodyStack = NSStackView()
        prBodyStack.orientation = .vertical
        prBodyStack.alignment = .leading
        prBodyStack.spacing = 4
        prBodyStack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 10, right: 12)
        prSectionContainer.addArrangedSubview(prBodyStack)
        bodyStack.addArrangedSubview(prSectionContainer)

        // Handoff note
        handoffNoteLabel = NSTextField(wrappingLabelWithString: "")
        handoffNoteLabel.textColor = AppTheme.secondaryText
        handoffNoteLabel.isHidden = true
        let handoffContainer = NSStackView(views: [handoffNoteLabel])
        handoffContainer.orientation = .vertical
        handoffContainer.alignment = .width
        handoffContainer.edgeInsets = NSEdgeInsets(top: 2, left: 12, bottom: 8, right: 12)
        handoffContainer.isHidden = true
        bodyStack.addArrangedSubview(handoffContainer)

        // Spacer takes up any slack at the bottom.
        let bottomSpacer = NSView()
        bottomSpacer.translatesAutoresizingMaskIntoConstraints = false
        bottomSpacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        bottomSpacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .vertical)
        bottomSpacer.heightAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
        bodyStack.addArrangedSubview(bottomSpacer)
    }

    /// Committed vs base, pinned between the scrolling list and the commit
    /// box so a long file list never pushes it out of view. It starts closed.
    private func setupCommittedArea() {
        committedArea = NSStackView()
        committedArea.orientation = .vertical
        committedArea.alignment = .width
        committedArea.spacing = 0
        committedArea.translatesAutoresizingMaskIntoConstraints = false
        committedArea.wantsLayer = true
        committedArea.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        mainContainer.addSubview(committedArea)

        committedHeader = SectionHeaderView(title: "Committed", open: committedOpen)
        committedHeader.onToggle = { [weak self] in
            guard let self else { return }
            self.committedOpen.toggle()
            self.committedHeader.isOpen = self.committedOpen
            self.updateCommittedSection()
        }
        committedHeader.isHidden = true
        committedArea.addArrangedSubview(committedHeader)

        committedTableView = NSTableView()
        committedTableView.headerView = nil
        committedTableView.backgroundColor = AppTheme.sidebarBackground
        committedTableView.usesAlternatingRowBackgroundColors = false
        committedTableView.selectionHighlightStyle = .regular
        committedTableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        if #available(macOS 12.0, *) { committedTableView.style = .plain }
        committedTableView.dataSource = self
        committedTableView.delegate = self
        committedTableView.target = self
        committedTableView.action = #selector(committedTableClicked)
        addFileColumns(to: committedTableView, includeAction: false)

        committedScrollView = NSScrollView()
        committedScrollView.translatesAutoresizingMaskIntoConstraints = false
        committedScrollView.hasVerticalScroller = true
        committedScrollView.hasHorizontalScroller = false
        committedScrollView.autohidesScrollers = true
        committedScrollView.borderType = .noBorder
        committedScrollView.drawsBackground = true
        committedScrollView.backgroundColor = AppTheme.sidebarBackground
        committedScrollView.documentView = committedTableView
        committedScrollHeight = committedScrollView.heightAnchor.constraint(equalToConstant: 0)
        committedScrollHeight.isActive = true
        committedScrollView.isHidden = true
        committedArea.addArrangedSubview(committedScrollView)
    }

    private func addFileColumns(to table: NSTableView, includeAction: Bool) {
        let statusCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Status"))
        table.addTableColumn(statusCol)

        let fileCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("File"))
        fileCol.isEditable = false
        fileCol.minWidth = 60
        fileCol.maxWidth = 10_000
        table.addTableColumn(fileCol)

        if includeAction {
            let actCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Action"))
            table.addTableColumn(actCol)
        }
    }

    private func setupCommitArea() {
        commitContainer = CommitAreaView()
        commitContainer.wantsLayer = true
        commitContainer.layer?.backgroundColor = AppTheme.headerBackground.cgColor
        commitContainer.translatesAutoresizingMaskIntoConstraints = false
        mainContainer.addSubview(commitContainer)

        let topRule = NSView()
        topRule.wantsLayer = true
        topRule.layer?.backgroundColor = AppTheme.divider.cgColor
        topRule.translatesAutoresizingMaskIntoConstraints = false
        commitContainer.addSubview(topRule)

        hooksNoteLabel = makeNoteLabel()
        hooksNoteLabel.isHidden = true
        commitContainer.addSubview(hooksNoteLabel)

        commitScrollView = NSScrollView()
        commitScrollView.hasVerticalScroller = true
        commitScrollView.hasHorizontalScroller = false
        commitScrollView.borderType = .lineBorder
        commitScrollView.translatesAutoresizingMaskIntoConstraints = false

        commitMessageTextView = CommitMessageTextView()
        commitMessageTextView.onCommandReturn = { [weak self] in
            guard let self, self.commitButton.isEnabled else { return }
            self.commitClicked()
        }
        commitMessageTextView.isEditable = true
        commitMessageTextView.isRichText = false
        commitMessageTextView.backgroundColor = AppTheme.windowBackground
        commitMessageTextView.textColor = AppTheme.primaryText
        commitMessageTextView.insertionPointColor = AppTheme.cursor
        commitMessageTextView.isVerticallyResizable = true
        commitMessageTextView.isHorizontallyResizable = false
        commitMessageTextView.autoresizingMask = [.width]
        commitMessageTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        commitMessageTextView.textContainer?.widthTracksTextView = true
        commitScrollView.documentView = commitMessageTextView

        commitContainer.messageScrollView = commitScrollView
        commitContainer.messageTextView = commitMessageTextView
        commitContainer.addSubview(commitScrollView)

        stagedCountLabel = NSTextField(labelWithString: "0 staged")
        stagedCountLabel.textColor = AppTheme.secondaryText
        stagedCountLabel.translatesAutoresizingMaskIntoConstraints = false
        commitContainer.addSubview(stagedCountLabel)

        commitButton = QueueActionButton("Commit", primary: true, inSidebar: true) { [weak self] in self?.commitClicked() }
        commitButton.isEnabled = false
        commitButton.translatesAutoresizingMaskIntoConstraints = false

        finishButton = NSButton(title: "Finish \u{25BE}", target: self, action: #selector(finishClicked))
        finishButton.isHidden = true
        finishButton.translatesAutoresizingMaskIntoConstraints = false

        let actionButtons = NSStackView(views: [commitButton, finishButton])
        actionButtons.orientation = .horizontal
        actionButtons.spacing = 6
        actionButtons.distribution = .fillEqually
        actionButtons.translatesAutoresizingMaskIntoConstraints = false
        commitContainer.addSubview(actionButtons)

        commitBoxBelowNote = commitScrollView.topAnchor.constraint(equalTo: hooksNoteLabel.bottomAnchor, constant: 8)
        commitBoxAtTop = commitScrollView.topAnchor.constraint(equalTo: commitContainer.topAnchor, constant: 10)
        NSLayoutConstraint.activate([
            topRule.topAnchor.constraint(equalTo: commitContainer.topAnchor),
            topRule.leadingAnchor.constraint(equalTo: commitContainer.leadingAnchor),
            topRule.trailingAnchor.constraint(equalTo: commitContainer.trailingAnchor),
            topRule.heightAnchor.constraint(equalToConstant: 1),

            hooksNoteLabel.topAnchor.constraint(equalTo: commitContainer.topAnchor, constant: 10),
            hooksNoteLabel.leadingAnchor.constraint(equalTo: commitScrollView.leadingAnchor),
            hooksNoteLabel.trailingAnchor.constraint(equalTo: commitScrollView.trailingAnchor),

            commitBoxAtTop,
            commitScrollView.leadingAnchor.constraint(equalTo: commitContainer.leadingAnchor, constant: 12),
            commitScrollView.trailingAnchor.constraint(equalTo: commitContainer.trailingAnchor, constant: -12),
            commitMessageHeight,

            stagedCountLabel.leadingAnchor.constraint(equalTo: commitScrollView.leadingAnchor),
            stagedCountLabel.topAnchor.constraint(equalTo: commitScrollView.bottomAnchor, constant: 6),

            actionButtons.topAnchor.constraint(equalTo: stagedCountLabel.bottomAnchor, constant: 6),
            actionButtons.leadingAnchor.constraint(equalTo: commitScrollView.leadingAnchor),
            actionButtons.trailingAnchor.constraint(equalTo: commitScrollView.trailingAnchor),
            actionButtons.bottomAnchor.constraint(equalTo: commitContainer.bottomAnchor, constant: -10)
        ])
    }

    /// Secondary text that wraps to its width, however narrow, and is never cut off.
    private func makeNoteLabel() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.textColor = AppTheme.secondaryText
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        return label
    }

    private func makeSmallButton(title: String, action: Selector, primary: Bool = false) -> NSButton {
        let b = QueueActionButton(title, primary: primary, inSidebar: true, target: self, action: action)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    // MARK: - Bindings

    private func setupBindings() {
        gitStatusModel.onChange = { [weak self] in
            self?.applyGitModelState()
        }
        gitStatusModel.onOperationChange = { [weak self] in
            self?.updateOperationControls()
        }
        gitStatusModel.onCommitted = { [weak self] root in
            guard let self else { return }
            let clean = Verify.cleanPath(root)
            if let before = self.draftBeforeCommit.removeValue(forKey: clean),
               Self.draftMayFill(typedBefore: before, typedNow: self.currentDraft(for: clean)) {
                self.setDraft("", for: clean)
            }
        }
        gitStatusModel.onOperationFinished = { [weak self] title, success, output, root in
            guard let self else { return }
            if !success && title == "Commit" {
                self.draftBeforeCommit.removeValue(forKey: Verify.cleanPath(root))
            }
            if success {
                if title == "Push" || title == "Commit" || title == "Pull" {
                    PullRequestModel.shared?.invalidate(root: root)
                }
                if self.isPanelVisible {
                    self.worktreeModel.refresh()
                }
            }
            if success && title == "Commit" { return }
            self.presentResultSheet(title: title, success: success, output: output, root: root)
        }
        worktreeModel.onChange = { [weak self] in
            guard let self else { return }
            self.selection.handleWorktreesChanged()
            self.rebuildWorktreeRows()
            self.delegate?.changesPanel(self, didUpdateTitle: self.headerRepoName)
        }
        worktreeModel.onBusyChange = { [weak self] in
            self?.renderWorktreeMessages()
            self?.updateCreateFormEnabled()
        }
        worktreeModel.onMessageChange = { [weak self] in
            self?.worktreeMessageChanged()
        }
        worktreeModel.onRemoved = { [weak self] path, primary in
            self?.selection.handleWorktreeRemoved(path: path, primary: primary)
        }
        worktreeModel.onMergeSucceeded = { [weak self] branch, path in
            guard let self else { return }
            self.removeOfferBranch = branch
            self.removeOfferPath = path
            self.okDismissWork?.cancel()
            self.okDismissWork = nil
            self.renderWorktreeMessages()
            self.gitStatusModel.refreshStatus(force: true)
        }
        worktreeModel.onOpenRequested = { [weak self] path, agent in
            guard let self else { return }
            self.delegate?.changesPanel(self, didRequestOpenWorktree: path, command: agent.argv)
        }

        PullRequestModel.shared?.onHandedOff = { [weak self] note, root in
            self?.showHandoffNote(note, root: root)
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(windowOcclusionChanged(_:)),
            name: NSWindow.didChangeOcclusionStateNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(commitMessageChanged),
            name: NSText.didChangeNotification, object: commitMessageTextView
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(verifyChecksChanged),
            name: .verifyChecksChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(pullRequestChanged),
            name: .pullRequestChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(scheduleWorktreeReload),
            name: .paneAgentStateChanged, object: nil
        )

        applyGitModelState()
        rebuildWorktreeRows()
    }

    private func applyThemeColors() {
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        emptyLabel?.textColor = AppTheme.secondaryText
        andRunLabel?.textColor = AppTheme.secondaryText
        activityLabel?.textColor = AppTheme.secondaryText
        detailLabel?.textColor = AppTheme.secondaryText
        handoffNoteLabel?.textColor = AppTheme.secondaryText
        worktreesHeaderLabel?.textColor = AppTheme.secondaryText
        worktreesScrollView?.backgroundColor = AppTheme.sidebarBackground
        worktreesTableView?.backgroundColor = AppTheme.sidebarBackground
        branchBar?.layer?.backgroundColor = AppTheme.headerBackground.cgColor
        branchBarDivider?.layer?.backgroundColor = AppTheme.divider.cgColor
        branchLabel?.textColor = AppTheme.accent
        bodyScrollView?.backgroundColor = AppTheme.sidebarBackground
        bodyScrollView?.contentView.backgroundColor = AppTheme.sidebarBackground
        uncommittedTableView?.backgroundColor = AppTheme.sidebarBackground
        committedTableView?.backgroundColor = AppTheme.sidebarBackground
        committedScrollView?.backgroundColor = AppTheme.sidebarBackground
        committedArea?.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        uncommittedHeader?.applyTheme()
        committedHeader?.applyTheme()
        checksHeader?.applyTheme()
        prHeader?.applyTheme()
        cleanLabel?.textColor = AppTheme.secondaryText
        filterNoteLabel?.textColor = AppTheme.secondaryText
        hooksNoteLabel?.textColor = AppTheme.secondaryText
        commitContainer?.layer?.backgroundColor = AppTheme.headerBackground.cgColor
        commitMessageTextView?.backgroundColor = AppTheme.windowBackground
        commitMessageTextView?.textColor = AppTheme.primaryText
        commitMessageTextView?.insertionPointColor = AppTheme.cursor
        stagedCountLabel?.textColor = AppTheme.secondaryText
        applyTextSizes()
        worktreesTableView?.reloadData()
        updateWorktreesHeight()
        updateUncommittedSection()
        updateCommittedSection()
        rebuildChecksSection()
        rebuildPullRequestSection()
        renderWorktreeMessages()
        updateAgentChoiceStyles()
        updateCommitControls()
        updateCreateFormEnabled()
    }

    /// The sizes of what's built once; rows and rebuilt sections take theirs as they're made.
    private func applyTextSizes() {
        emptyLabel.font = SidebarText.font(12)
        branchInput.font = SidebarText.font(12)
        andRunLabel.font = SidebarText.font(11)
        activityLabel.font = SidebarText.font(11)
        messageLabel.font = SidebarText.font(11, weight: .semibold)
        detailLabel.font = SidebarText.mono(10, weight: .regular)
        worktreesHeaderLabel.font = SidebarText.font(10, weight: .semibold)
        branchLabel.font = SidebarText.font(13, weight: .semibold)
        gitErrorLabel.font = SidebarText.font(11)
        cleanLabel.font = SidebarText.font(12)
        filterNoteLabel.font = SidebarText.font(11)
        hooksNoteLabel.font = SidebarText.font(11)
        checksHeaderStatusLabel.font = SidebarText.font(11)
        prHeaderStatusLabel.font = SidebarText.font(11)
        handoffNoteLabel.font = SidebarText.font(11)
        commitMessageTextView.font = SidebarText.mono(12, weight: .regular)
        stagedCountLabel.font = SidebarText.font(11)
        branchInputHeight.constant = SidebarText.size(24)
        branchButtonsHeight.constant = SidebarText.size(24)
        commitMessageHeight.constant = SidebarText.size(64)
        for button in [createButton, pullButton, pushButton, moreButton, stageToggleAllButton, prHeaderOpenButton, commitButton] {
            (button as? QueueActionButton)?.restyle()
        }
        for button in [removeOfferButton, finishButton] {
            guard let button else { continue }
            AppTheme.styleButton(button, fontSize: SidebarText.size(12), controlSize: SidebarText.controlSize(.small, text: 12))
        }
        for table in [uncommittedTableView, committedTableView] as [NSTableView?] {
            for column in table?.tableColumns ?? [] {
                let base: CGFloat = column.identifier.rawValue == "Status" ? 26 : 30
                guard column.identifier.rawValue != "File" else { continue }
                column.minWidth = 0
                column.maxWidth = SidebarText.size(base)
                column.width = SidebarText.size(base)
                column.minWidth = SidebarText.size(base)
            }
        }
    }

    // MARK: - Model -> View sync

    private func applyGitModelState() {
        guard isViewLoaded else { return }
        let root = currentRoot
        if root != draftRoot {
            if !draftRoot.isEmpty {
                drafts[draftRoot] = commitMessageTextView.string
            }
            draftRoot = root
            commitMessageTextView.string = drafts[root] ?? ""
            selectedUncommittedPath = nil
            checksChoice = nil
            if !root.isEmpty {
                VerifyModel.shared?.refresh(root)
            }
        }

        emptyLabel.isHidden = hasRepository
        mainContainer.isHidden = !hasRepository
        if !hasRepository {
            formOpen = false
            createFormView.isHidden = true
        }

        PullRequestModel.shared?.setRepository(root: root, branch: gitStatusModel.currentBranch)
        if !root.isEmpty {
            VerifyModel.shared?.refresh(root)
        }

        delegate?.changesPanel(self, didUpdateTitle: headerRepoName)
        updateBranchBar()
        updateUncommittedSection()
        updateCommittedSection()
        rebuildChecksSection()
        rebuildPullRequestSection()
        updateCommitControls()
        worktreesTableView.reloadData()
    }

    private func currentDraft(for root: String) -> String {
        let clean = Verify.cleanPath(root)
        if clean == Verify.cleanPath(draftRoot) {
            return commitMessageTextView?.string ?? (drafts[draftRoot] ?? "")
        }
        return drafts[clean] ?? ""
    }

    private func setDraft(_ text: String, for root: String) {
        let clean = Verify.cleanPath(root)
        if clean == Verify.cleanPath(draftRoot) {
            commitMessageTextView.string = text
            drafts[draftRoot] = text
            updateCommitControls()
        } else {
            drafts[clean] = text
        }
    }

    private func updateBranchBar() {
        let branch: String
        if !gitStatusModel.currentBranch.isEmpty {
            branch = gitStatusModel.currentBranch
        } else if gitStatusModel.isLoading, let row = selectedRow {
            branch = row.branch
        } else {
            branch = "unknown"
        }
        let targetSuffix = canFinish(selectedRow) ? " \u{2192} \(mergeTarget)" : ""
        branchLabel.stringValue = branch + targetSuffix

        let home = NSHomeDirectory()
        let prettyRoot = currentRoot.hasPrefix(home) ? "~" + currentRoot.dropFirst(home.count) : currentRoot
        if !gitStatusModel.upstream.isEmpty {
            branchLabel.toolTip = "\(prettyRoot)\n\(gitStatusModel.aheadCount) to push, \(gitStatusModel.behindCount) to pull from \(gitStatusModel.upstream)"
        } else {
            branchLabel.toolTip = prettyRoot
        }

        let err = gitStatusModel.error ?? ""
        gitErrorLabel.isHidden = err.isEmpty
        // Off before on: both at once conflict.
        (err.isEmpty ? branchBarBottomBelowError : branchBarBottomBelowButtons).isActive = false
        (err.isEmpty ? branchBarBottomBelowButtons : branchBarBottomBelowError).isActive = true
        gitErrorLabel.stringValue = err
        gitErrorLabel.toolTip = err.isEmpty ? nil : err

        updateOperationControls()
    }

    private func updateOperationControls() {
        guard isViewLoaded else { return }
        let op = gitStatusModel.operation
        pullButton.title = op == .pull ? "Pulling\u{2026}"
            : gitStatusModel.behindCount > 0 ? "Pull \(gitStatusModel.behindCount)" : "Pull"
        pullButton.isEnabled = op == nil

        pushButton.title = op == .push ? "Pushing\u{2026}"
            : gitStatusModel.aheadCount > 0 ? "Push \(gitStatusModel.aheadCount)" : "Push"
        pushButton.isEnabled = op == nil

        updateCommitControls()
    }

    private func updateUncommittedSection() {
        let count = gitStatusModel.files.count
        uncommittedHeader.title = count > 0 ? "Uncommitted \(count)" : "Uncommitted"
        uncommittedHeader.isOpen = uncommittedOpen

        let allStaged = count > 0 && gitStatusModel.stagedCount == count
        stageToggleAllButton.isHidden = gitStatusModel.isClean
        stageToggleAllButton.title = allStaged ? "Unstage all" : "Stage all"

        filterNoteLabel.stringValue = gitStatusModel.filterNote
        filterNoteLabel.superview?.isHidden = !uncommittedOpen || gitStatusModel.filterNote.isEmpty

        let showTable = uncommittedOpen && count > 0
        uncommittedTableView.isHidden = !showTable
        uncommittedTableHeight.constant = showTable ? CGFloat(count) * fileRowHeight : 0
        let trackedPath = selectedUncommittedPath
        uncommittedTableView.reloadData()
        if showTable, let trackedPath,
           let idx = gitStatusModel.files.firstIndex(where: { $0.path == trackedPath }) {
            uncommittedTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        } else {
            uncommittedTableView.deselectAll(nil)
            if trackedPath != nil && showTable {
                selectedUncommittedPath = nil
            }
        }

        let showClean = uncommittedOpen && count == 0
        cleanLabel.superview?.isHidden = !showClean
        cleanLabel.stringValue = gitStatusModel.isLoading && gitStatusModel.currentBranch.isEmpty ? "Loading\u{2026}" : "Nothing to commit"
    }

    private func updateCommittedSection() {
        let base = gitStatusModel.branchDiffBaseBranch
        let files = gitStatusModel.branchDiffFiles
        let hasCommitted = !base.isEmpty && !files.isEmpty
        committedHeader.isHidden = !hasCommitted
        committedHeader.title = "Committed vs \(base)  \(files.count)"
        committedHeader.isOpen = committedOpen

        let showTable = hasCommitted && committedOpen
        committedScrollView.isHidden = !showTable
        // A refresh keeps the scroll position; another worktree starts at the top.
        let root = Verify.cleanPath(currentRoot)
        let origin = committedScrollView.contentView.bounds.origin
        committedTableView.reloadData()
        updateCommittedHeight()
        if root != committedRoot {
            committedRoot = root
            committedTableView.scroll(.zero)
        } else {
            committedTableView.scroll(origin)
        }
    }

    /// Test hooks for the pinned committed area.
    var _committedIsPinned: Bool {
        !committedHeader.isHidden && !committedHeader.isDescendant(of: bodyScrollView)
            && committedArea.frame.minY >= commitContainer.frame.maxY - 0.5
    }
    var _committedOpen: Bool { committedOpen }
    func _toggleCommitted() { committedHeader.onToggle?() }
    var _committedListHeight: CGFloat { committedScrollView.isHidden ? 0 : committedScrollView.frame.height }
    var _committedRoom: CGFloat { branchBar.frame.minY - commitContainer.frame.maxY }
    var _committedScrollY: CGFloat {
        get { committedScrollView.contentView.bounds.origin.y }
        set { committedTableView.scroll(NSPoint(x: 0, y: newValue)) }
    }
    func _refreshCommitted() { updateCommittedSection() }

    /// The open committed list's height: all its rows, up to half the room
    /// between the branch bar and the commit box (its header included).
    private func updateCommittedHeight() {
        guard let committedScrollHeight, let branchBar, let commitContainer else { return }
        guard !committedScrollView.isHidden else {
            if committedScrollHeight.constant != 0 { committedScrollHeight.constant = 0 }
            return
        }
        let room = mainContainer.isFlipped
            ? commitContainer.frame.minY - branchBar.frame.maxY
            : branchBar.frame.minY - commitContainer.frame.maxY
        let rows = CGFloat(gitStatusModel.branchDiffFiles.count) * fileRowHeight
        let height = max(0, min(rows, room / 2 - committedHeader.fittingSize.height)).rounded()
        if committedScrollHeight.constant != height { committedScrollHeight.constant = height }
    }

    private func updateCommitControls() {
        guard isViewLoaded else { return }
        let op = gitStatusModel.operation

        let note = gitStatusModel.hooksNote
        hooksNoteLabel.stringValue = note
        hooksNoteLabel.isHidden = note.isEmpty
        // The one that goes first, so the two are never both in force.
        (note.isEmpty ? commitBoxBelowNote : commitBoxAtTop).isActive = false
        (note.isEmpty ? commitBoxAtTop : commitBoxBelowNote).isActive = true

        stagedCountLabel.stringValue = "\(gitStatusModel.stagedCount) staged"

        let trimmed = commitMessageTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        commitButton.title = op == .commit ? "Committing\u{2026}" : "Commit"
        commitButton.isEnabled = !trimmed.isEmpty && op == nil

        let finishable = canFinish(selectedRow)
        finishButton.isHidden = !finishable
        if let row = selectedRow, finishable {
            finishButton.title = "Finish \(row.branch) \u{25BE}"
        }
    }

    // MARK: - Worktrees list

    @objc private func scheduleWorktreeReload() {
        guard isViewLoaded, isPanelVisible else { return }
        pendingWorktreeReload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.rebuildWorktreeRows()
        }
        pendingWorktreeReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func rebuildWorktreeRows() {
        let tabs = delegate?.changesPanelTabs(self) ?? []
        let panes: [(cwd: String, linkedWorktree: String?, state: AgentState)] = tabs.flatMap { tab in
            tab.panes.compactMap { pane in
                guard pane.paneType == .terminal,
                      let cwd = pane.resolvedWorkingDirectory() else { return nil }
                return (cwd, WorkspaceResolver.linkedWorktreeRoot(from: cwd), pane.agentState)
            }
        }
        let rows: [WorktreeRow] = worktreeModel.worktrees.map { item in
            let matching = panes.filter {
                WorktreeFlowController.paneBelongsToWorktree(
                    cwd: $0.cwd,
                    paneLinkedWorktree: $0.linkedWorktree,
                    targetWorktree: item.path
                )
            }
            let bestState = matching.map(\.state).min { Self.agentPriority($0) < Self.agentPriority($1) }
            return WorktreeRow(item: item, agentState: bestState, hasPane: !matching.isEmpty)
        }.sorted(by: Self.sortRows)

        worktreeRows = rows
        let showList = rows.count > 1
        worktreesHeaderLabel.superview?.isHidden = !showList
        worktreesScrollView.isHidden = !showList
        updateWorktreesHeight()
        worktreesTableView.reloadData()
        updateBranchBar()
        updateCommitControls()
    }

    private func updateWorktreesHeight() {
        guard isViewLoaded else { return }
        guard worktreeRows.count > 1 else {
            worktreesHeightConstraint.constant = 0
            return
        }
        let contentHeight = CGFloat(worktreeRows.count) * worktreeRowHeight
        let maxHeight = max(90, view.bounds.height * 0.35)
        worktreesHeightConstraint.constant = min(contentHeight, maxHeight)
    }

    private func worktreeMessageChanged() {
        if worktreeModel.messageKind != .ok {
            removeOfferBranch = ""
            removeOfferPath = ""
        }
        okDismissWork?.cancel()
        okDismissWork = nil
        if worktreeModel.messageKind == .ok && !worktreeModel.message.isEmpty && removeOfferBranch.isEmpty {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.worktreeModel.messageKind == .ok else { return }
                self.worktreeModel.clearMessage()
            }
            okDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
        }
        renderWorktreeMessages()
    }

    private func renderWorktreeMessages() {
        guard isViewLoaded else { return }
        let showActivity = worktreeModel.busy && !worktreeModel.activity.isEmpty
        activityRow.isHidden = !showActivity
        activityLabel.stringValue = worktreeModel.activity
        if showActivity { activitySpinner.startAnimation(nil) } else { activitySpinner.stopAnimation(nil) }

        let hasMsg = !worktreeModel.message.isEmpty
        messageLabel.isHidden = !hasMsg
        messageLabel.stringValue = worktreeModel.message
        messageLabel.textColor = worktreeModel.messageKind == .ok ? AppTheme.success
            : worktreeModel.messageKind == .error ? AppTheme.error : AppTheme.warning

        detailLabel.isHidden = !hasMsg || worktreeModel.messageDetail.isEmpty
        detailLabel.stringValue = worktreeModel.messageDetail

        let showOffer = !removeOfferBranch.isEmpty && worktreeModel.messageKind == .ok
        removeOfferButton.isHidden = !showOffer
        removeOfferButton.title = "Remove worktree '\(removeOfferBranch)'"
        removeOfferButton.isEnabled = !worktreeModel.busy

        messageStack.isHidden = !(showActivity || hasMsg)
    }

    private func updateCreateFormEnabled() {
        guard isViewLoaded else { return }
        let branch = branchInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        createButton.isEnabled = !branch.isEmpty && !worktreeModel.busy
    }

    private func updateAgentChoiceStyles() {
        for (agent, btn) in agentChoiceButtons {
            let selected = agent == selectedAgent
            let color = selected ? AppTheme.accent : AppTheme.secondaryText
            var attrs: [NSAttributedString.Key: Any] = [
                .font: SidebarText.font(11, weight: selected ? .medium : .regular),
                .foregroundColor: color
            ]
            if selected {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            btn.attributedTitle = NSAttributedString(string: agent.rawValue, attributes: attrs)
        }
    }

    // MARK: - Checks section

    private var checksState: VerifyModel.RootState {
        guard hasRepository, let model = VerifyModel.shared else { return VerifyModel.RootState() }
        return model.state(for: currentRoot)
    }

    private var checksNeedYou: Bool {
        let s = checksState
        return s.failed > 0 || s.status == .untrusted || s.status == .error
    }

    private var checksIsOpen: Bool {
        checksChoice ?? checksNeedYou
    }

    @objc private func verifyChecksChanged() {
        rebuildChecksSection()
        worktreesTableView.reloadData()
    }

    private func rebuildChecksSection() {
        guard isViewLoaded else { return }
        let s = checksState
        let needYou = checksNeedYou
        if needYou != lastChecksNeedYou {
            lastChecksNeedYou = needYou
            checksChoice = nil
        }
        guard hasRepository && s.status != .off else {
            checksSectionContainer.isHidden = true
            return
        }
        checksSectionContainer.isHidden = false
        let open = checksIsOpen
        checksHeader.isOpen = open

        if let headline = VerifySummary.headline(s) {
            checksHeaderStatusLabel.stringValue = headline.text
            checksHeaderStatusLabel.textColor = headline.tone == .neutral ? AppTheme.secondaryText : headline.tone.ink
        } else {
            switch s.status {
            case .idle:
                checksHeaderStatusLabel.stringValue = "not run yet"
                checksHeaderStatusLabel.textColor = AppTheme.secondaryText
            case .checking:
                checksHeaderStatusLabel.stringValue = "checking\u{2026}"
                checksHeaderStatusLabel.textColor = AppTheme.secondaryText
            case .untrusted:
                checksHeaderStatusLabel.stringValue = "needs your OK"
                checksHeaderStatusLabel.textColor = AppTheme.warning
            case .declined:
                checksHeaderStatusLabel.stringValue = "off"
                checksHeaderStatusLabel.textColor = AppTheme.secondaryText
            case .running:
                checksHeaderStatusLabel.stringValue = "running\u{2026}"
                checksHeaderStatusLabel.textColor = AppTheme.secondaryText
            default:
                checksHeaderStatusLabel.stringValue = "can't run"
                checksHeaderStatusLabel.textColor = AppTheme.error
            }
        }

        checksBodyStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        checksBodyStack.isHidden = !open
        guard open else { return }

        // The pills and buttons, side by side while they fit.
        var rowViews: [NSView] = []
        if s.hasResults {
            let pills: [NSView] = s.checks.map { check in
                let pill = CheckPillView(
                    check: check,
                    interactive: false,
                    inSidebar: true,
                    tip: check.command + "\nThe changes pane shows its output."
                )
                pill.alphaValue = s.stale ? 0.7 : 1
                return pill
            }
            rowViews += pills
        } else {
            let statusText: String
            switch s.status {
            case .checking: statusText = "Checking where .cortland/verify.toml came from\u{2026}"
            case .untrusted: statusText = "Waiting for your OK to run .cortland/verify.toml"
            case .declined: statusText = "Checks off for this repo"
            case .error: statusText = s.reason
            default: statusText = ""
            }
            if !statusText.isEmpty {
                let lbl = NSTextField(wrappingLabelWithString: statusText)
                lbl.font = SidebarText.font(11)
                lbl.textColor = s.status == .error ? AppTheme.error : AppTheme.secondaryText
                checksBodyStack.addArrangedSubview(lbl)
                lbl.widthAnchor.constraint(equalTo: checksBodyStack.widthAnchor, constant: -20).isActive = true
            }
        }

        if !s.note.isEmpty {
            let note = NSTextField(wrappingLabelWithString: s.note)
            note.font = SidebarText.font(11)
            note.textColor = AppTheme.secondaryText
            checksBodyStack.addArrangedSubview(note)
            note.widthAnchor.constraint(equalTo: checksBodyStack.widthAnchor, constant: -20).isActive = true
        }

        // What Run checks runs (before results name them)
        if s.status == .idle && !s.runs.isEmpty {
            let runsLabel = NSTextField(wrappingLabelWithString: s.runs.joined(separator: " \u{00B7} "))
            runsLabel.font = SidebarText.font(11)
            runsLabel.textColor = AppTheme.secondaryText
            checksBodyStack.addArrangedSubview(runsLabel)
            runsLabel.widthAnchor.constraint(equalTo: checksBodyStack.widthAnchor, constant: -20).isActive = true
        }

        if s.status == .done && s.failed > 0 {
            let sendBtn = makeSmallButton(title: "Send Failures to Agent", action: #selector(sendCheckFailuresClicked), primary: true)
            rowViews.append(sendBtn)
        }

        if s.status == .untrusted || s.status == .declined {
            let reviewBtn = makeSmallButton(
                title: s.status == .declined ? "Change\u{2026}" : "Review\u{2026}",
                action: #selector(reviewChecksClicked)
            )
            rowViews.append(reviewBtn)
        } else if s.status == .idle || s.status == .done || s.status == .running {
            let runBtn = makeSmallButton(
                title: s.status == .running ? "Running\u{2026}" : "Run checks",
                action: #selector(runChecksClicked)
            )
            runBtn.isEnabled = s.status != .running
            rowViews.append(runBtn)
        }

        // Clickable link to where checks are defined (0a3474f)
        if s.source != .none && !s.definedIn.isEmpty {
            let sourceText: String
            switch s.source {
            case .config: sourceText = "From config.toml"
            case .file: sourceText = s.inherited ? "From verify.toml in the main checkout" : "From .cortland/verify.toml"
            case .none: sourceText = ""
            }
            let link = NSButton(title: sourceText, target: self, action: #selector(openChecksSourceClicked))
            link.isBordered = false
            link.font = SidebarText.font(11)
            link.contentTintColor = AppTheme.secondaryText
            link.toolTip = "Open \(s.definedIn)"
            rowViews.append(link)
        }

        if !rowViews.isEmpty {
            let flow = FlowView()
            flow.spacing = 4
            flow.translatesAutoresizingMaskIntoConstraints = false
            flow.setViews(rowViews)
            checksBodyStack.insertArrangedSubview(flow, at: s.hasResults ? 0 : checksBodyStack.arrangedSubviews.count)
            flow.widthAnchor.constraint(equalTo: checksBodyStack.widthAnchor, constant: -20).isActive = true
        }
    }

    // MARK: - Pull Request section

    @objc private func pullRequestChanged() {
        rebuildPullRequestSection()
        worktreesTableView.reloadData()
    }

    private func rebuildPullRequestSection() {
        guard isViewLoaded else { return }
        guard hasRepository, let model = PullRequestModel.shared else {
            prSectionContainer.isHidden = true
            return
        }
        let st = model.state
        let visibleStates: [PullRequestModel.State] = [.missing, .unauthenticated, .none, .pullRequest, .error]
        guard visibleStates.contains(st) else {
            prSectionContainer.isHidden = true
            return
        }
        prSectionContainer.isHidden = false
        prHeader.isOpen = prOpen
        prHeader.title = (st == .pullRequest ? model.pr.map { "PR #\($0.number)" } : nil) ?? "Pull request"

        prHeaderOpenButton.isHidden = st != .none
        prHeaderOpenButton.title = model.operation == .create ? "Opening PR\u{2026}" : "Open PR\u{2026}"
        prHeaderOpenButton.isEnabled = model.operation == nil

        let prActive = st == .pullRequest && (model.pr?.isOpen ?? false)
        let hasCI = prActive && !(model.pr?.checks.isEmpty ?? true)
        if st == .error {
            prHeaderStatusLabel.stringValue = "error"
            prHeaderStatusLabel.textColor = AppTheme.error
        } else if !model.hint.isEmpty {
            prHeaderStatusLabel.stringValue = "needs gh"
            prHeaderStatusLabel.textColor = AppTheme.secondaryText
        } else if st == .pullRequest, let pr = model.pr {
            switch pr.displayState {
            case "merged":
                prHeaderStatusLabel.stringValue = "Merged"
                prHeaderStatusLabel.textColor = Theme.shared.palette.mauve
            case "closed":
                prHeaderStatusLabel.stringValue = "Closed"
                prHeaderStatusLabel.textColor = AppTheme.error
            default:
                if hasCI && model.failed > 0 {
                    prHeaderStatusLabel.stringValue = "\u{2717} CI failed"
                    prHeaderStatusLabel.textColor = AppTheme.error
                } else if hasCI && model.pending > 0 {
                    prHeaderStatusLabel.stringValue = "\u{25CF} CI running"
                    prHeaderStatusLabel.textColor = AppTheme.warning
                } else if hasCI && model.passed > 0 {
                    prHeaderStatusLabel.stringValue = "\u{2713} CI passed"
                    prHeaderStatusLabel.textColor = AppTheme.success
                } else {
                    prHeaderStatusLabel.stringValue = pr.displayState == "draft" ? "Draft" : "Open"
                    prHeaderStatusLabel.textColor = AppTheme.secondaryText
                }
            }
        } else {
            prHeaderStatusLabel.stringValue = ""
        }
        prHeaderStatusLabel.isHidden = prHeaderStatusLabel.stringValue.isEmpty

        prBodyStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        prBodyStack.isHidden = !prOpen
        guard prOpen else { return }

        if !model.hint.isEmpty {
            let lbl = NSTextField(wrappingLabelWithString: model.hint)
            lbl.font = SidebarText.font(12)
            lbl.textColor = AppTheme.secondaryText
            prBodyStack.addArrangedSubview(lbl)
            lbl.widthAnchor.constraint(equalTo: prBodyStack.widthAnchor, constant: -24).isActive = true
        }
        if st == .error {
            let lbl = NSTextField(labelWithString: model.error)
            lbl.font = SidebarText.font(11)
            lbl.textColor = AppTheme.error
            lbl.lineBreakMode = .byTruncatingTail
            lbl.toolTip = model.error
            prBodyStack.addArrangedSubview(lbl)
            lbl.widthAnchor.constraint(lessThanOrEqualTo: prBodyStack.widthAnchor, constant: -24).isActive = true
        }
        if st == .none {
            let lbl = NSTextField(wrappingLabelWithString: "No pull request for this branch yet.")
            lbl.font = SidebarText.font(11)
            lbl.textColor = AppTheme.secondaryText
            prBodyStack.addArrangedSubview(lbl)
        }
        if st == .pullRequest, let pr = model.pr {
            let titleBtn = NSButton(title: "#\(pr.number) \(pr.title)", target: self, action: #selector(openPRInBrowserClicked))
            titleBtn.isBordered = false
            titleBtn.font = SidebarText.font(12)
            titleBtn.contentTintColor = AppTheme.primaryText
            titleBtn.alignment = .left
            titleBtn.lineBreakMode = .byTruncatingTail
            titleBtn.toolTip = "Open in browser: \(pr.url)"
            prBodyStack.addArrangedSubview(titleBtn)
            titleBtn.widthAnchor.constraint(lessThanOrEqualTo: prBodyStack.widthAnchor, constant: -24).isActive = true

            var statusItems: [NSView] = []
            let stateWord = NSTextField(labelWithString: pr.displayState.capitalized)
            stateWord.font = SidebarText.font(11, weight: .semibold)
            stateWord.textColor = pr.displayState == "merged" ? Theme.shared.palette.mauve
                : pr.displayState == "closed" ? AppTheme.error
                : pr.displayState == "draft" ? AppTheme.secondaryText : AppTheme.success
            statusItems.append(stateWord)

            if pr.isOpen {
                if pr.checks.isEmpty {
                    let none = NSTextField(labelWithString: "No checks")
                    none.font = SidebarText.font(11)
                    none.textColor = AppTheme.secondaryText
                    statusItems.append(none)
                } else {
                    if model.passed > 0 {
                        statusItems.append(CheckPillView(check: Verify.CheckResult(name: "", command: "", state: .passed), label: "\(model.passed)", interactive: false, inSidebar: true, tip: model.checksTip))
                    }
                    if model.failed > 0 {
                        statusItems.append(CheckPillView(check: Verify.CheckResult(name: "", command: "", state: .failed), label: "\(model.failed)", interactive: false, inSidebar: true, tip: model.checksTip))
                    }
                    if model.pending > 0 {
                        statusItems.append(CheckPillView(check: Verify.CheckResult(name: "", command: "", state: .running), label: "\(model.pending)", interactive: false, inSidebar: true, tip: model.checksTip))
                    }
                }
                if !pr.reviewDecision.isEmpty {
                    let text: String
                    let color: NSColor
                    switch pr.reviewDecision {
                    case "APPROVED": (text, color) = ("Approved", AppTheme.success)
                    case "CHANGES_REQUESTED": (text, color) = ("Changes requested", AppTheme.error)
                    default: (text, color) = ("Review required", AppTheme.secondaryText)
                    }
                    let rev = NSTextField(labelWithString: text)
                    rev.font = SidebarText.font(11)
                    rev.textColor = color
                    statusItems.append(rev)
                }
            }
            let flow = FlowView()
            flow.translatesAutoresizingMaskIntoConstraints = false
            flow.setViews(statusItems)
            prBodyStack.addArrangedSubview(flow)
            flow.widthAnchor.constraint(equalTo: prBodyStack.widthAnchor, constant: -24).isActive = true

            if prActive && model.failed > 0 {
                let btn = makeSmallButton(
                    title: model.operation == .failures ? "Fetching logs\u{2026}" : "Send failures to agent",
                    action: #selector(sendPRFailuresClicked)
                )
                btn.isEnabled = model.operation == nil
                prBodyStack.addArrangedSubview(btn)
            }
            if prActive {
                let btn = makeSmallButton(
                    title: model.operation == .reviews ? "Fetching comments\u{2026}" : "Send review comments to agent",
                    action: #selector(sendPRReviewsClicked)
                )
                btn.isEnabled = model.operation == nil
                prBodyStack.addArrangedSubview(btn)
            }
        }
    }

    private func showHandoffNote(_ note: String, root: String) {
        handoffNoteText = Verify.cleanPath(root) == Verify.cleanPath(currentRoot)
            ? note : "\(nameOf(root)): \(note)"
        handoffNoteLabel.stringValue = handoffNoteText
        handoffNoteLabel.isHidden = handoffNoteText.isEmpty
        handoffNoteLabel.superview?.isHidden = handoffNoteText.isEmpty
        handoffClearWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.handoffNoteText = ""
            self?.handoffNoteLabel.stringValue = ""
            self?.handoffNoteLabel.isHidden = true
            self?.handoffNoteLabel.superview?.isHidden = true
        }
        handoffClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    // MARK: - Actions

    @objc private func agentChoiceClicked(_ sender: NSButton) {
        guard let agent = WorktreeAgent.allCases[safe: sender.tag] else { return }
        selectedAgent = agent
        updateAgentChoiceStyles()
    }

    @objc private func createWorktreeSubmitted() {
        let branch = branchInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty, !worktreeModel.busy else { return }
        worktreeModel.create(branch: branch, agent: selectedAgent)
        branchInput.stringValue = ""
        formOpen = false
        createFormView.isHidden = true
        updateCreateFormEnabled()
    }

    @objc private func worktreeMessageClicked() {
        worktreeModel.clearMessage()
    }

    @objc private func removeOfferClicked() {
        let branch = removeOfferBranch
        let path = removeOfferPath
        removeOfferBranch = ""
        removeOfferPath = ""
        renderWorktreeMessages()
        if let row = worktreeRows.first(where: { $0.branch == branch && Verify.cleanPath($0.path) == Verify.cleanPath(path) }) {
            presentRemoveDialog(for: row)
        }
    }

    @objc private func worktreeRowClicked() {
        let idx = worktreesTableView.clickedRow
        guard let row = worktreeRows[safe: idx] else { return }
        selectWorktreeRow(row)
    }

    @objc private func worktreeRowDoubleClicked() {
        let idx = worktreesTableView.clickedRow
        guard let row = worktreeRows[safe: idx] else { return }
        delegate?.changesPanel(self, didRequestOpenWorktree: row.path, command: nil)
    }

    private func selectWorktreeRow(_ row: WorktreeRow) {
        selection.select(root: row.path)
        delegate?.changesPanel(self, didRequestRetargetChanges: row.path)
    }

    @objc private func pullClicked() { gitStatusModel.pull() }
    @objc private func pushClicked() { gitStatusModel.push() }

    @objc private func moreClicked() {
        let row = selectedRow ?? WorktreeRow(
            item: WorktreeModel.Item(
                path: currentRoot, branch: gitStatusModel.currentBranch, head: "",
                isDetached: false, isLocked: false, isPrimary: true, dirty: !gitStatusModel.isClean,
                changed: gitStatusModel.files.count, conflicted: 0, ahead: 0,
                name: URL(fileURLWithPath: currentRoot).lastPathComponent
            ),
            agentState: nil, hasPane: true
        )
        contextMenuRow = row
        contextMenuWithFiles = true
        let menu = NSMenu()
        menu.autoenablesItems = false
        populateWorktreeMenu(menu, row: row, withFiles: true)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 2), in: moreButton)
    }

    @objc private func stageToggleAllClicked() {
        if gitStatusModel.stagedCount == gitStatusModel.files.count && !gitStatusModel.files.isEmpty {
            gitStatusModel.unstageAllFiles()
        } else {
            gitStatusModel.stageAllFiles()
        }
    }

    /// The changes pane finds a file by its absolute path; git lists relative ones.
    private func fullPath(_ path: String, in root: String) -> String {
        URL(fileURLWithPath: root).appendingPathComponent(path).path
    }

    @objc private func uncommittedTableClicked() {
        let row = uncommittedTableView.clickedRow
        guard let file = gitStatusModel.files[safe: row] else { return }
        delegate?.changesPanel(self, didRequestUncommittedChangesFor: currentRoot, focusedFilePath: fullPath(file.path, in: currentRoot))
    }

    @objc private func committedTableClicked() {
        let row = committedTableView.clickedRow
        guard let file = gitStatusModel.branchDiffFiles[safe: row],
              !gitStatusModel.branchDiffBaseBranch.isEmpty else { return }
        delegate?.changesPanel(
            self,
            didRequestBranchChangesFor: currentRoot,
            defaultBranch: gitStatusModel.branchDiffBaseBranch,
            focusedFilePath: fullPath(file.path, in: currentRoot)
        )
    }

    @objc private func rowStageToggleClicked(_ sender: NSButton) {
        let row = sender.tag
        guard let file = gitStatusModel.files[safe: row] else { return }
        if file.isStaged { gitStatusModel.unstageFile(file) }
        else { gitStatusModel.stageFile(file) }
    }

    @objc private func runChecksClicked() { VerifyModel.shared?.run(currentRoot) }
    @objc private func reviewChecksClicked() { VerifyModel.shared?.review(currentRoot) }
    @objc private func sendCheckFailuresClicked() { VerifyModel.shared?.sendFailures(currentRoot) }
    @objc private func openChecksSourceClicked() { VerifyModel.shared?.openDefinition(currentRoot) }

    @objc private func openPRClicked() {
        guard let window = view.window else { return }
        PullRequestDialog.present(on: window)
    }
    @objc private func openPRInBrowserClicked() { PullRequestModel.shared?.openInBrowser() }
    @objc private func sendPRFailuresClicked() { PullRequestModel.shared?.sendFailuresToAgent() }
    @objc private func sendPRReviewsClicked() { PullRequestModel.shared?.sendReviewCommentsToAgent() }

    @objc private func commitMessageChanged() {
        drafts[draftRoot] = commitMessageTextView.string
        updateCommitControls()
    }

    @objc private func commitClicked() {
        let raw = commitMessageTextView.string
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, gitStatusModel.operation == nil else { return }
        draftBeforeCommit[Verify.cleanPath(currentRoot)] = raw
        gitStatusModel.commit(message: text)
    }

    @objc private func finishClicked() {
        guard let row = selectedRow, canFinish(row) else { return }
        finishMenuRow = row
        let menu = NSMenu()
        menu.autoenablesItems = false
        let prModel = PullRequestModel.shared
        let prHere = prModel?.follows(row.path) == true
        let prExists = prHere && prModel?.state == .pullRequest

        let prItem = NSMenuItem(
            title: prExists ? "View PR #\(prModel?.pr?.number ?? 0)" : "Open PR\u{2026}",
            action: #selector(finishPRClicked),
            keyEquivalent: ""
        )
        prItem.target = self
        prItem.isEnabled = prExists || (prHere && prModel?.state == PullRequestModel.State.none && prModel?.operation == nil)
        menu.addItem(prItem)

        let mergeItem = NSMenuItem(title: "Merge into \(mergeTarget)\u{2026}", action: #selector(finishMergeClicked), keyEquivalent: "")
        mergeItem.target = self
        mergeItem.isEnabled = !worktreeModel.busy
        menu.addItem(mergeItem)

        let removeItem = NSMenuItem(title: "Remove Worktree\u{2026}", action: #selector(finishRemoveClicked), keyEquivalent: "")
        removeItem.target = self
        removeItem.isEnabled = !worktreeModel.busy
        menu.addItem(removeItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: finishButton)
    }

    @objc private func finishPRClicked() {
        guard let row = finishMenuRow, let prModel = PullRequestModel.shared,
              prModel.follows(row.path) else { return }
        if prModel.state == .pullRequest {
            prModel.openInBrowser()
        } else if prModel.state == PullRequestModel.State.none, prModel.operation == nil,
                  let window = view.window {
            PullRequestDialog.present(on: window)
        }
    }

    @objc private func finishMergeClicked() {
        guard let row = finishMenuRow else { return }
        presentMergeDialog(for: row)
    }

    @objc private func finishRemoveClicked() {
        guard let row = finishMenuRow else { return }
        presentRemoveDialog(for: row)
    }

    // MARK: - Menus & Dialogs (all capture root/row at open time)

    private func populateWorktreeMenu(_ menu: NSMenu, row: WorktreeRow, withFiles: Bool) {
        menu.removeAllItems()

        let goItem = NSMenuItem(title: "Go to Its Pane", action: #selector(menuGoToPane), keyEquivalent: "")
        goItem.target = self
        menu.addItem(goItem)

        let diffItem = NSMenuItem(title: "Show All Changes", action: #selector(menuShowAllChanges), keyEquivalent: "")
        diffItem.target = self
        menu.addItem(diffItem)

        if withFiles {
            let sameRoot = Verify.cleanPath(row.path) == Verify.cleanPath(currentRoot)
            let stageAll = NSMenuItem(title: "Stage All", action: #selector(menuStageAll), keyEquivalent: "")
            stageAll.target = self
            stageAll.isEnabled = !gitStatusModel.isClean && sameRoot
            menu.addItem(stageAll)

            let unstageAll = NSMenuItem(title: "Unstage All", action: #selector(menuUnstageAll), keyEquivalent: "")
            unstageAll.target = self
            unstageAll.isEnabled = gitStatusModel.stagedCount > 0 && sameRoot
            menu.addItem(unstageAll)
        }

        menu.addItem(NSMenuItem.separator())

        if canFinish(row) {
            let mergeItem = NSMenuItem(title: "Merge into \(mergeTarget)\u{2026}", action: #selector(menuMergeWorktree), keyEquivalent: "")
            mergeItem.target = self
            mergeItem.isEnabled = !worktreeModel.busy
            menu.addItem(mergeItem)

            let removeItem = NSMenuItem(title: "Remove Worktree\u{2026}", action: #selector(menuRemoveWorktree), keyEquivalent: "")
            removeItem.target = self
            removeItem.isEnabled = !worktreeModel.busy
            menu.addItem(removeItem)
        }

        let pruneItem = NSMenuItem(title: "Prune Stale Worktrees", action: #selector(menuPruneWorktrees), keyEquivalent: "")
        pruneItem.target = self
        pruneItem.isEnabled = !worktreeModel.busy
        menu.addItem(pruneItem)
    }

    @objc private func menuGoToPane() {
        guard let row = contextMenuRow else { return }
        delegate?.changesPanel(self, didRequestOpenWorktree: row.path, command: nil)
    }

    @objc private func menuShowAllChanges() {
        guard let row = contextMenuRow else { return }
        delegate?.changesPanel(self, didRequestUncommittedChangesFor: row.path, focusedFilePath: nil)
    }

    @objc private func menuStageAll() {
        guard let row = contextMenuRow else { return }
        gitStatusModel.stageAllFiles(in: row.path)
    }

    @objc private func menuUnstageAll() {
        guard let row = contextMenuRow else { return }
        gitStatusModel.unstageAllFiles(in: row.path)
    }

    @objc private func menuMergeWorktree() {
        guard let row = contextMenuRow else { return }
        presentMergeDialog(for: row)
    }

    @objc private func menuRemoveWorktree() {
        guard let row = contextMenuRow else { return }
        presentRemoveDialog(for: row)
    }

    @objc private func menuPruneWorktrees() {
        worktreeModel.prune()
    }

    @objc private func fileMenuShowChanges() {
        guard let file = contextMenuFile, !contextMenuFileRoot.isEmpty else { return }
        delegate?.changesPanel(self, didRequestUncommittedChangesFor: contextMenuFileRoot, focusedFilePath: fullPath(file.path, in: contextMenuFileRoot))
    }

    @objc private func fileMenuOpenInEditor() {
        guard let file = contextMenuFile, !contextMenuFileRoot.isEmpty,
              !file.isDirectory, file.displayStatus != .deleted else { return }
        let url = URL(fileURLWithPath: contextMenuFileRoot).appendingPathComponent(file.path)
        delegate?.changesPanel(self, didRequestOpenFile: url)
    }

    @objc private func fileMenuStage() {
        guard let file = contextMenuFile, !contextMenuFileRoot.isEmpty else { return }
        gitStatusModel.stageFile(file, in: contextMenuFileRoot)
    }

    @objc private func fileMenuUnstage() {
        guard let file = contextMenuFile, !contextMenuFileRoot.isEmpty else { return }
        gitStatusModel.unstageFile(file, in: contextMenuFileRoot)
    }

    @objc private func fileMenuDiscard() {
        guard let file = contextMenuFile, !contextMenuFileRoot.isEmpty else { return }
        presentDiscardDialog(for: file, in: contextMenuFileRoot)
    }

    private func presentDiscardDialog(for file: GitFileItem, in root: String) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if file.isDirectory {
            alert.messageText = "Delete untracked directory?"
            alert.informativeText = "This permanently deletes the directory \"\(file.path)\" and everything in it. This cannot be undone."
        } else if file.isUntracked {
            alert.messageText = "Delete untracked file?"
            alert.informativeText = "This permanently deletes the untracked file \"\(file.path)\". This cannot be undone."
        } else {
            alert.messageText = "Discard changes?"
            alert.informativeText = "All changes to \"\(file.path)\", staged and unstaged, will be lost. This cannot be undone."
        }
        alert.addButton(withTitle: "Cancel")
        let destructive = alert.addButton(withTitle: file.isUntracked ? "Delete" : "Discard")
        destructive.hasDestructiveAction = true

        let expectedKind = GitStatusModel.discardKind(for: file)
        let path = file.path
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            self.gitStatusModel.discard(path: path, expectedKind: expectedKind, in: root)
        }
    }

    private static let operationOutputWidth: CGFloat = 420
    private static let operationOutputMaxHeight: CGFloat = 240

    private func presentResultSheet(title: String, success: Bool, output: String, root: String) {
        if success && !isPanelVisible { return }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopedTitle = Verify.cleanPath(root) == Verify.cleanPath(currentRoot)
            ? title : "\(title) in \(nameOf(root))"
        let alert = NSAlert()
        alert.alertStyle = success ? .informational : .warning
        alert.messageText = success ? "\(scopedTitle) succeeded" : "\(scopedTitle) failed"
        if !success && output == GitStatusModel.nothingStagedMessage {
            alert.alertStyle = .informational
            alert.messageText = "Nothing was committed"
        }
        if trimmed.isEmpty {
            alert.informativeText = success ? "Done." : "git gave no reason."
        } else {
            let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.count <= 1 && trimmed.count <= 160 {
                alert.informativeText = trimmed
            } else {
                alert.informativeText = Self.gitOutputSummary(lines: lines)
                alert.accessoryView = Self.gitOutputAccessoryView(text: trimmed)
            }
        }
        alert.addButton(withTitle: "OK")
        if let window = view.window ?? NSApp.mainWindow ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    /// One-line gist for the alert body so the detail can live in the scroller:
    /// the first line, plus git's "N files changed" tally when it emitted one.
    private static func gitOutputSummary(lines: [String]) -> String {
        let first = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
        let tally = lines.last(where: { $0.contains("file changed") || $0.contains("files changed") })?
            .trimmingCharacters(in: .whitespaces)
        if let tally, tally != first {
            return "\(first)\n\(tally)"
        }
        return first
    }

    private static func gitOutputAccessoryView(text: String) -> NSView {
        let textView = NSTextView()
        textView.string = text
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.textContainer?.containerSize = NSSize(width: operationOutputWidth, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.frame = NSRect(x: 0, y: 0, width: operationOutputWidth, height: operationOutputMaxHeight)

        var contentHeight = operationOutputMaxHeight
        if let layoutManager = textView.layoutManager, let container = textView.textContainer {
            layoutManager.ensureLayout(for: container)
            contentHeight = layoutManager.usedRect(for: container).height
        }
        let height = min(max(contentHeight + 8, 60), operationOutputMaxHeight)

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: operationOutputWidth, height: height))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.borderType = .bezelBorder
        scrollView.drawsBackground = false
        scrollView.documentView = textView
        return scrollView
    }

    private func presentMergeDialog(for row: WorktreeRow) {
        guard view.window != nil, mergeSheet == nil, !row.branch.isEmpty else { return }
        let path = row.path
        let branch = row.branch
        let primary = mainRow?.path ?? worktreeModel.primaryPath
        let target = mergeTarget
        guard !primary.isEmpty else { return }
        worktreeModel.checkMerge(path: path, branch: branch, target: target) { [weak self] check in
            guard let self, let window = self.view.window, self.mergeSheet == nil else { return }
            let sheet = MergeSheet(path: path, branch: branch, target: target, check: check)
            self.mergeSheet = sheet
            sheet.alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                self.mergeSheet = nil
                if response == .alertThirdButtonReturn && check.uncommitted > 0 {
                    self.selection.select(root: path)
                    self.uncommittedOpen = true
                    self.updateUncommittedSection()
                    self.delegate?.changesPanel(self, didRequestRetargetChanges: path)
                    return
                }
                guard response == .alertFirstButtonReturn else { return }
                if sheet.willCommitAndMerge {
                    self.worktreeModel.commitAndMerge(
                        path: path, branch: branch, message: sheet.commitMessage, primary: primary, target: target
                    )
                } else if check.canMerge {
                    self.worktreeModel.merge(path: path, branch: branch, primary: primary, target: target)
                }
            }
            sheet.syncPrimaryButton()
        }
    }

    private func presentRemoveDialog(for row: WorktreeRow) {
        guard view.window != nil, !row.branch.isEmpty else { return }
        let path = row.path
        let branch = row.branch
        let primary = mainRow?.path ?? worktreeModel.primaryPath
        let target = mergeTarget
        guard !primary.isEmpty else { return }
        worktreeModel.removeCheck(path: path, branch: branch, hasPane: row.hasPane, target: target) { [weak self] message, force, warn in
            guard let self, let window = self.view.window else { return }
            let alert = NSAlert()
            alert.messageText = "Remove Worktree?"
            alert.informativeText = message
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Open Diff")
            let removeBtn = alert.addButton(withTitle: warn ? "Remove Anyway" : "Remove")
            removeBtn.hasDestructiveAction = true
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                switch response {
                case .alertSecondButtonReturn:
                    self.delegate?.changesPanel(self, didRequestUncommittedChangesFor: path, focusedFilePath: nil)
                case .alertThirdButtonReturn:
                    self.worktreeModel.remove(path: path, branch: branch, force: force, primary: primary)
                default:
                    break
                }
            }
        }
    }
}

// MARK: - NSTextFieldDelegate (create worktree input)

extension ChangesPanelViewController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSTextField) === branchInput {
            updateCreateFormEnabled()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === branchInput else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            createWorktreeSubmitted()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            formOpen = false
            createFormView.isHidden = true
            return true
        }
        return false
    }
}

// MARK: - NSMenuDelegate

extension ChangesPanelViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === worktreesTableView.menu {
            let rowIdx = worktreesTableView.clickedRow
            guard let row = worktreeRows[safe: rowIdx] else {
                menu.removeAllItems()
                return
            }
            contextMenuRow = row
            contextMenuWithFiles = false
            populateWorktreeMenu(menu, row: row, withFiles: false)
            return
        }

        if menu === uncommittedTableView.menu {
            menu.removeAllItems()
            let rowIdx = uncommittedTableView.clickedRow
            guard let file = gitStatusModel.files[safe: rowIdx] else { return }
            contextMenuFile = file
            contextMenuFileRoot = currentRoot

            let showChanges = NSMenuItem(title: "Show Changes", action: #selector(fileMenuShowChanges), keyEquivalent: "")
            showChanges.target = self
            menu.addItem(showChanges)

            let openItem = NSMenuItem(title: "Open in Editor", action: #selector(fileMenuOpenInEditor), keyEquivalent: "")
            openItem.target = self
            openItem.isEnabled = !file.isDirectory && file.displayStatus != .deleted
            menu.addItem(openItem)

            menu.addItem(NSMenuItem.separator())

            let stageItem = NSMenuItem(title: "Stage", action: #selector(fileMenuStage), keyEquivalent: "")
            stageItem.target = self
            stageItem.isEnabled = !file.isStaged
            menu.addItem(stageItem)

            let unstageItem = NSMenuItem(title: "Unstage", action: #selector(fileMenuUnstage), keyEquivalent: "")
            unstageItem.target = self
            unstageItem.isEnabled = file.isStaged
            menu.addItem(unstageItem)

            menu.addItem(NSMenuItem.separator())

            let discardItem = NSMenuItem(
                title: file.isUntracked ? "Delete\u{2026}" : "Discard Changes\u{2026}",
                action: #selector(fileMenuDiscard),
                keyEquivalent: ""
            )
            discardItem.target = self
            menu.addItem(discardItem)
        }
    }
}

// MARK: - NSTableViewDataSource & NSTableViewDelegate

extension ChangesPanelViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === worktreesTableView { return worktreeRows.count }
        if tableView === uncommittedTableView { return gitStatusModel.files.count }
        if tableView === committedTableView { return gitStatusModel.branchDiffFiles.count }
        return 0
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        tableView === worktreesTableView ? worktreeRowHeight : fileRowHeight
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if (notification.object as? NSTableView) === uncommittedTableView {
            selectedUncommittedPath = gitStatusModel.files[safe: uncommittedTableView.selectedRow]?.path
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === worktreesTableView {
            guard let rowData = worktreeRows[safe: row] else { return nil }
            return makeWorktreeRowView(rowData)
        }
        if tableView === uncommittedTableView {
            guard let file = gitStatusModel.files[safe: row] else { return nil }
            return makeUncommittedCell(file: file, row: row, column: tableColumn)
        }
        if tableView === committedTableView {
            guard let file = gitStatusModel.branchDiffFiles[safe: row] else { return nil }
            return makeCommittedCell(file: file, column: tableColumn)
        }
        return nil
    }

    private func makeWorktreeRowView(_ rowData: WorktreeRow) -> NSView {
        let selected = Verify.cleanPath(rowData.path) == Verify.cleanPath(currentRoot)
        let cell = NSTableCellView()
        cell.wantsLayer = true
        cell.layer?.backgroundColor = selected ? Theme.shared.palette.surface0.cgColor : NSColor.clear.cgColor
        cell.toolTip = rowTooltip(rowData)

        if selected {
            let accentBar = NSView()
            accentBar.wantsLayer = true
            accentBar.layer?.backgroundColor = AppTheme.accent.cgColor
            accentBar.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(accentBar)
            NSLayoutConstraint.activate([
                accentBar.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                accentBar.topAnchor.constraint(equalTo: cell.topAnchor),
                accentBar.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
                accentBar.widthAnchor.constraint(equalToConstant: 3)
            ])
        }

        let hasActivity = (rowData.agentState != nil && rowData.agentState != .idle) || changedCount(rowData) > 0
        let dot = NSTextField(labelWithString: hasActivity ? "\u{25CF}" : "\u{25CB}")
        dot.font = SidebarText.font(9)
        dot.textColor = rowData.item.conflicted > 0 ? AppTheme.error : stateColor(rowData.agentState)
        dot.translatesAutoresizingMaskIntoConstraints = false

        let name = NSTextField(labelWithString: rowData.displayName)
        name.font = SidebarText.font(12, weight: .medium)
        name.textColor = AppTheme.primaryText
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.translatesAutoresizingMaskIntoConstraints = false

        let stateLbl = NSTextField(labelWithString: stateText(rowData))
        stateLbl.font = SidebarText.font(11)
        stateLbl.textColor = (rowData.agentState == .ready || rowData.agentState == .working || rowData.agentState == .done)
            ? stateColor(rowData.agentState) : AppTheme.secondaryText
        stateLbl.setContentHuggingPriority(.required, for: .horizontal)
        stateLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
        stateLbl.translatesAutoresizingMaskIntoConstraints = false

        let detail = NSTextField(labelWithString: detailText(rowData))
        detail.font = SidebarText.font(10)
        detail.textColor = rowData.item.conflicted > 0 ? AppTheme.error : AppTheme.secondaryText
        detail.lineBreakMode = .byTruncatingTail
        detail.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(dot)
        cell.addSubview(name)
        cell.addSubview(stateLbl)
        cell.addSubview(detail)

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            dot.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: SidebarText.size(12)),

            name.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 4),
            name.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),
            name.trailingAnchor.constraint(lessThanOrEqualTo: stateLbl.leadingAnchor, constant: -6),

            stateLbl.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            stateLbl.centerYAnchor.constraint(equalTo: name.centerYAnchor),

            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2)
        ])
        return cell
    }

    private func makeUncommittedCell(file: GitFileItem, row: Int, column: NSTableColumn?) -> NSView? {
        guard let id = column?.identifier.rawValue else { return nil }
        switch id {
        case "Status":
            let label = NSTextField(labelWithString: file.displayStatus.rawValue)
            label.font = SidebarText.font(11, weight: .semibold)
            label.textColor = file.displayStatus.color
            label.alignment = .center
            return centeredInRow(label)
        case "File":
            let label = makeFileLabel(filename: file.filename, directory: file.directory)
            var tip = "\(file.displayStatus.displayName): \(file.path)"
            if let orig = file.originalPath { tip += "\nfrom \(orig)" }
            label.toolTip = tip
            return centeredInRow(label)
        case "Action":
            let btn = NSButton(
                title: file.isStaged ? "\u{2713}" : "+",
                target: self,
                action: #selector(rowStageToggleClicked(_:))
            )
            btn.isBordered = false
            btn.font = SidebarText.font(13)
            btn.contentTintColor = AppTheme.secondaryText
            btn.tag = row
            btn.toolTip = file.isStaged ? "Unstage" : "Stage"
            return centeredInRow(btn)
        default:
            return nil
        }
    }

    /// A table cell's own view fills the row, which leaves text at its top.
    private func centeredInRow(_ content: NSView) -> NSView {
        let cell = NSView()
        cell.toolTip = content.toolTip
        content.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            content.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    /// One line: filename, then the directory dimmed, truncated at the tail.
    /// The paragraph style matters: an attributed string without one wraps
    /// regardless of the label's lineBreakMode, and the fixed row height
    /// clipped the second line.
    private func makeFileLabel(filename: String, directory: String) -> NSTextField {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attr = NSMutableAttributedString(string: filename, attributes: [
            .font: SidebarText.font(12),
            .foregroundColor: AppTheme.primaryText,
            .paragraphStyle: para
        ])
        if !directory.isEmpty {
            attr.append(NSAttributedString(string: "  \(directory)", attributes: [
                .font: SidebarText.font(10),
                .foregroundColor: AppTheme.secondaryText,
                .paragraphStyle: para
            ]))
        }
        // One line is as tall as the label's own font, not the text's.
        let label = NSTextField(labelWithString: "")
        label.font = SidebarText.font(13)
        label.attributedStringValue = attr
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.cell?.wraps = false
        label.cell?.truncatesLastVisibleLine = true
        return label
    }

    private func makeCommittedCell(file: GitBranchDiffItem, column: NSTableColumn?) -> NSView? {
        guard let id = column?.identifier.rawValue else { return nil }
        switch id {
        case "Status":
            let label = NSTextField(labelWithString: file.status.rawValue)
            label.font = SidebarText.font(11, weight: .semibold)
            label.textColor = file.status.color
            label.alignment = .center
            return label
        case "File":
            let label = makeFileLabel(filename: file.filename, directory: file.directory)
            label.toolTip = "\(file.status.displayName): \(file.path)"
            return label
        default:
            return nil
        }
    }
}

// MARK: - Merge Sheet

private final class MergeSheet: NSObject, NSTextFieldDelegate {
    let path: String
    let check: WorktreeMergeCheck
    let alert = NSAlert()
    private var commitField: NSTextField?
    private var mergeButton: NSButton!

    var commitMessage: String {
        commitField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    var willCommitAndMerge: Bool {
        check.uncommitted > 0 && !commitMessage.isEmpty
    }

    init(path: String, branch: String, target: String, check: WorktreeMergeCheck) {
        self.path = path
        self.check = check
        super.init()

        alert.messageText = "Merge '\(branch)' into '\(target)'?"
        alert.informativeText = WorktreeMergeFeedback.checkMessage(check, branch: branch, target: target)
        mergeButton = alert.addButton(withTitle: "Merge")
        alert.addButton(withTitle: "Cancel")

        if check.uncommitted > 0 {
            alert.addButton(withTitle: "Choose Files")
            alert.accessoryView = buildUncommittedAccessory()
        }
    }

    private func buildUncommittedAccessory() -> NSView {
        let width: CGFloat = 380
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 6
        container.frame = NSRect(x: 0, y: 0, width: width, height: 170)

        let heading = NSTextField(labelWithString: "Stage all would commit:")
        heading.font = NSFont.systemFont(ofSize: 11)
        heading.textColor = .secondaryLabelColor
        container.addArrangedSubview(heading)

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.string = check.files.joined(separator: "\n") + (check.moreFiles ? "\n\u{2026}" : "")
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: min(110, max(36, CGFloat(check.files.count) * 15 + 10))).isActive = true
        container.addArrangedSubview(scroll)

        let field = NSTextField()
        field.placeholderString = "Commit message to stage all, commit & merge\u{2026}"
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        commitField = field

        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        container.addArrangedSubview(field)

        container.layoutSubtreeIfNeeded()
        container.setFrameSize(container.fittingSize)
        return container
    }

    func syncPrimaryButton() {
        mergeButton.title = willCommitAndMerge ? "Stage All, Commit & Merge" : "Merge"
        mergeButton.isEnabled = check.canMerge || willCommitAndMerge
    }

    func controlTextDidChange(_ obj: Notification) {
        syncPrimaryButton()
    }
}
