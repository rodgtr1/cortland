import Cocoa
import CortlandCore
import CortlandDaemonProtocol
import UniformTypeIdentifiers

/// What the queue panel asks of the window.
@MainActor
protocol QueuePanelDelegate: AnyObject {
    func queuePanel(openFile path: String)
    func queuePanel(openDiff worktree: String, base: String)
    func queuePanel(goToPane paneID: UUID)
    /// A new tab in `directory` running `argv` ("Plan work with an agent", "Fix with an agent").
    func queuePanel(openAgentIn directory: String, argv: [String], title: String)
    /// A stack's workers together in one tab, `Queue · <stack title>`.
    func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool
}

/// What the full-width page (QueuePageViewController) shows of one repository
/// among the others'. Each piece acts through the panel that made it.
struct QueuePageParts {
    var proposals: [NSView] = []
    /// `isQuiet`: an open PR that needs nothing of you.
    var cards: [(view: NSView, isQuiet: Bool)] = []
    /// Its name, its runner, + Add, and its tracks and loose items.
    var section: NSView?
    /// It has stations, so the page has the key.
    var hasStations = false
    /// While Past runs is open.
    var past: [(finished: String, view: NSView)] = []
}

/// The queue view (docs/queue.md in the Linux repository, "Queue panel: the
/// tracks view"; src/QueueView.qml, QueueDrawer.qml, QueueProposal.qml there),
/// in AppKit for both the narrow sidebar and the full-width Queue tab:
/// the header & runner, Proposed plans (with per-phase worker/reviewer chips),
/// Needs you cards, metro-line Tracks (wide) / compact Tracks (narrow), Loose
/// items, Past runs, and a Detail drawer with a pinned header bar.
@MainActor
final class QueuePanelViewController: NSViewController, QueuePressHolder {
    typealias Object = [String: JSONValue]

    static let sandboxNotice = "This Mac has no sandbox-exec, so sandboxed queue items can't start."

    struct ProposalState {
        var mode: String
        var review: String
        var sandbox: Bool
        var workers: [String]
        var reviewers: [String]
    }

    let model: QueuePanelModel
    let inTab: Bool
    /// One repository of the full-width page: its view is only the drawer, over
    /// the page, and the page shows `parts`.
    let isPart: Bool
    private(set) var parts = QueuePageParts()
    /// `parts` were made anew.
    var onParts: (() -> Void)?
    /// The repository's name on the page's cards, sections and past runs.
    var repoLabel = "" { didSet { if repoLabel != oldValue { rebuild() } } }
    /// The page has nothing else to show: the empty state, in its section.
    var isAlone = false { didSet { if isAlone != oldValue { rebuild() } } }
    /// On the page: its name and a short row for each piece of work, in place of its tracks.
    var isFolded = false { didSet { if isFolded != oldValue { rebuild() } } }
    /// On the page among others: its section is a raised panel of its own.
    var isPanel = false { didSet { if isPanel != oldValue { rebuild() } } }
    /// Its name was clicked: fold it, or open it.
    var onFold: (() -> Void)?
    /// Pressed or let go: the page holds every repository, not only this one.
    var onPress: ((Bool) -> Void)?
    var onDrawerOpened: (() -> Void)?
    weak var delegate: QueuePanelDelegate?
    /// Called when repo name / header info refreshes (used by SidebarContainerView).
    var onHeaderInfoChanged: (() -> Void)?
    /// `notice` changed.
    var onNotice: ((String) -> Void)?
    /// `isBusy` may have changed.
    var onWork: (() -> Void)?
    /// Asks for text (Send back, Change, an answer that isn't to a question); nil when cancelled. Tests replace it.
    var askText: @MainActor (_ title: String, _ message: String, _ initial: String) -> String? = { QueuePanelViewController.alertText($0, $1, $2) }
    /// Asks for Send back's feedback, in a sheet with room for paragraphs; `done`
    /// gets nil when cancelled. Tests replace it.
    lazy var askFeedback: @MainActor (_ title: String, _ message: String, _ initial: String,
                                      _ done: @escaping @MainActor (String?) -> Void) -> Void = { [weak self] title, message, initial, done in
        guard let window = self?.view.window else { return done(nil) }
        let (alert, text) = QueuePanelViewController.feedbackAlert(title, message, initial)
        alert.beginSheetModal(for: window) { response in
            done(response == .alertFirstButtonReturn ? text.string.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
        }
    }
    /// Says something went wrong, or what was done. Tests replace it.
    var say: @MainActor (_ text: String, _ isError: Bool) -> Void = { _, _ in }
    var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Opens a file in the app given. Tests replace it.
    var openFileInApp: @MainActor (_ file: URL, _ app: URL) -> Void = { file, app in
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
    /// Opens the drawer's \u{22EF} menu under its button, until it's closed. Tests replace it.
    var popUp: @MainActor (NSMenu, NSView) -> Void = { menu, anchor in
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 2), in: anchor)
    }

    /// What this window knows of a pane's agent, for a lead's line. Tests replace it.
    var paneState: (UUID) -> AgentState? = { PaneModel.agentState(of: $0) }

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
    private weak var drawerSteps: QueueStepsView?
    /// The next steps with a fix's agent open, as built, and the agent's line under each, if it has one.
    private var shownFixes: [(unit: String, next: Object, line: QueueAgentLine?)] = []
    private var drawerLeadingConstraint: NSLayoutConstraint?
    private var drawerWidthConstraint: NSLayoutConstraint?
    private lazy var drawerTopBarHeight = drawerTopBar.heightAnchor.constraint(equalToConstant: 0)

    private(set) var pastOpen = false
    /// Stack IDs expanded in the narrow sidebar (collapsed by default).
    private var expandedTracks: Set<String> = []
    /// The item the drawer shows, and whether it's read only (a past run).
    private(set) var drawerId: String? { didSet { if drawerId != oldValue { viewer?.close() } } }
    private(set) var drawerReadOnly = false
    /// The part of "How this was verified" just opened, to scroll into view.
    private var drawerReveals: String?
    private(set) var drawerItem: Object?
    /// queue_show has answered for the drawer's item: until then it's the list's.
    private var drawerLoaded = false
    /// The repository of the drawer's item.
    private var drawerRoot = "" { didSet { if drawerRoot != oldValue { viewer?.close() } } }
    /// The drawer's item's pictures, large, over the whole window, while they're open.
    private(set) var viewer: QueuePictureViewer?
    /// The item whose drawer opens once the queue is here.
    private var drawerWaiting: (id: String, root: String)?
    /// The reads of the drawer's item asked for, and the newest one shown.
    private var drawerReads = 0
    private var drawerReadShown = 0
    /// The click that opened the drawer, until the read it asked for is back.
    private struct DrawerOpening {
        let root, id: String
        let readOnly, toAnswer: Bool
        let read: Int
    }
    private var drawerOpening: DrawerOpening?
    /// Each question's answer box, and the one in the drawer. Its view is beside
    /// the drawer's content, over `answerSlot`, so a rebuild never takes it out of
    /// the window: that would end its focus and an input method's composing.
    private let boxes: QueueAnswerBoxes
    private(set) var answerBox: QueueAnswerBox?
    private var answerSlot: NSView?
    private var answerButtons: NSView?
    private var answerEdges: [NSLayoutConstraint] = []
    /// The same for the open box of a correction (Overrule…), under the lead's answers.
    private(set) var correctionBox: QueueAnswerBox?
    private var correctionSlot: NSView?
    private var correctionButtons: NSView?
    private var correctionEdges: [NSLayoutConstraint] = []
    /// Set by a card's Answer…: the box takes the focus and comes into view.
    private var drawerGoesToAnswer = false
    /// The drawer's box about an unsent message: which item and pane it's for
    /// (nil: no box), and what cortlandd knew of that pane's input box when you
    /// last looked, as the box appeared or Go to pane was pressed.
    private var unsentLook: (of: String, seen: String)?
    /// The question whose advice shows its background (`question_at`); nil for none.
    private var backgroundShownFor: String?
    /// The steps ("step:" and its key) and rows ("evidence") open in the drawer, for the item it shows.
    private var openParts: Set<String> = []
    /// The long texts open on the cards, by repository, item and review.
    private var openOnCards: Set<String> = []
    /// The item the drawer was last built for: it stays scrolled as it was for that one.
    private var drawerBuiltFor: String?
    /// Set while the background opens or closes: the drawer stays scrolled as it is.
    private var drawerHoldsScroll = false
    private(set) var isLayingOut = false
    /// Per-proposal choices (hands-off mode, review, sandbox, per-phase worker & reviewer).
    private var proposalStates: [String: ProposalState] = [:]
    /// The last message shown at the top (a failure, or what was done).
    private(set) var notice = ""
    private var noticeIsError = false
    /// Fixes cortlandd was asked to start and hasn't answered for, by unit.
    /// New leads asked for here, by the closed lead's pane: "" until cortlandd
    /// has answered and the queue shows it, else why it couldn't start.
    private var newLeads: [String: String] = [:]
    private var startingFix: Set<String> = [] { didSet { onWork?() } }
    /// Units whose PR is being asked about, for Refresh.
    private var checkingPr: Set<String> = [] { didSet { onWork?() } }
    /// Requests of card and drawer buttons cortlandd hasn't answered yet, by action and item.
    private var working: Set<String> = [] { didSet { onWork?() } }
    /// A rebuild waits for the press that's on.
    private var rebuildWaits = false
    /// Change lead in the drawer's last ⋯ menu, for the leads once they're read.
    private weak var changeLeadItem: NSMenuItem?
    /// The item whose Send back is reading or has its box open.
    private var sendingBack: String? { didSet { onWork?() } }
    /// What Preview update found for a unit whose PR someone else pushed to:
    /// Update PR then sends `expect`, so it pushes only onto what was shown.
    private struct PushPreview {
        var stack: String
        var expect: [String: String]
        var note: String
    }
    private var pushPreview: PushPreview?
    /// Units whose preview cortlandd hasn't answered yet.
    private var previewing: Set<String> = [] { didSet { onWork?() } }
    /// Why a unit's preview failed, said on its card.
    private var previewProblems: [String: String] = [:]
    /// Why a unit's Open PR, Update PR or Fix with an agent failed, and the step
    /// it was for, by `tryKey`: said on its card and in its drawer.
    private var failedTries: [String: (action: String, error: String)] = [:]
    /// A Drop button: the drawer's, or a card's.
    private struct DropPlace: Hashable {
        let root, id: String
        let inDrawer: Bool
    }
    /// The Drops clicked once: `armed` until the second click or `dropWait`,
    /// then for a moment not, which says nothing was dropped.
    private var drops: [DropPlace: (armed: Bool, click: Int)] = [:]
    private var dropClicks = 0
    /// How long Drop waits for its second click, and says that none came.
    var dropWait: TimeInterval = 5
    var dropLapsedTime: TimeInterval = 1.5
    /// How long a message that isn't an error stays; an error stays until the next one.
    var noticeLifetime: TimeInterval = 5
    private var noticeCount = 0
    private var lastRenderedWide: Bool?
    private var themeObserver: ThemeObserver?

    private var isWide: Bool {
        if view.bounds.width > 0 { return view.bounds.width >= SidebarText.size(620) }
        return inTab
    }

    init(model: QueuePanelModel = QueuePanelModel(), inTab: Bool = false, isPart: Bool = false, boxes: QueueAnswerBoxes = .shared) {
        self.model = model
        self.isPart = isPart
        self.boxes = boxes
        self.inTab = inTab
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = QueuePanelRootView()
        root.wantsLayer = true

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
            drawerTopBarHeight,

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
        applyBackground()
        themeObserver = ThemeObserver { [weak self] in
            guard let self else { return }
            self.applyBackground()
            self.drawerOverlay.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
            self.drawerTopBar.layer?.backgroundColor = AppTheme.headerBackground.cgColor
            self.rebuild()
        }
        // The drawer lists what its worker's pane was refused.
        NotificationCenter.default.addObserver(self, selector: #selector(refusalsChanged(_:)), name: .paneSandboxChanged, object: nil)
        model.onChange = { [weak self] in
            self?.onHeaderInfoChanged?()
            self?.settlePreview()
            self?.settleTries()
            self?.rebuild()
        }
        model.onRefreshed = { [weak self] in
            guard let self, self.model.root == self.drawerRoot else { return }
            self.readDrawer()
        }
        model.onDoing = { [weak self] id in self?.doingChanged(id) }
        model.onFix = { [weak self] unit in self?.fixChanged(unit) }
        say = { [weak self] text, isError in
            self?.showNotice(text, isError: isError)
        }
        rebuild()
    }

    private func applyBackground() {
        mainScroll.isHidden = isPart
        (view as? QueuePanelRootView)?.passesClicks = isPart
        if inTab, !isPart { view.layer?.backgroundColor = AppTheme.windowBackground.cgColor }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let wideNow = isWide
        if lastRenderedWide != nil && lastRenderedWide != wideNow {
            isLayingOut = true
            rebuild()
            isLayingOut = false
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        viewer?.close()
    }

    override func cancelOperation(_ sender: Any?) {
        if drawerId != nil { closeDrawer() }
    }

    // MARK: - Showing

    /// Shows a message at the top; one that isn't an error goes after `noticeLifetime`.
    func showNotice(_ text: String, isError: Bool) {
        noticeCount += 1
        notice = text
        noticeIsError = isError
        onNotice?(text)
        rebuild()
        guard !isError, !text.isEmpty else { return }
        let shown = noticeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + noticeLifetime) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.noticeCount == shown else { return }
                self.notice = ""
                self.onNotice?("")
                self.rebuild()
            }
        }
    }

    /// The space between the things in a section, and before each section.
    static func itemGap(wide: Bool) -> CGFloat { wide ? 14 : 12 }
    static func sectionGap(wide: Bool) -> CGFloat { wide ? 30 : 24 }
    /// Around what's in a repository's panel, and between two panels.
    static func panelPadding(wide: Bool) -> CGFloat { wide ? 18 : 12 }
    static func panelGap(wide: Bool) -> CGFloat { wide ? 36 : 28 }

    /// A section's start: its heading, the tracks' key, or Past runs.
    static func startsSection(_ v: NSView) -> Bool {
        let id = v.identifier?.rawValue ?? ""
        return id.hasPrefix("queueFullWidth-section-") || id == "queueFullWidth-key" || id == "queuePastRuns"
    }

    func setActive(_ on: Bool) { model.active = on }

    func follow(directory: String, paneId: String) { model.follow(directory: directory, paneId: paneId) }

    func queuePress(_ on: Bool) {
        if let onPress { onPress(on) } else { model.setHeld(on) }
    }

    func queueDrag() { model.holdOn() }

    var queueCovers: [NSView] { isViewLoaded && !drawerOverlay.isHidden ? [drawerOverlay] : [] }

    /// Its drawer is open, or about to be.
    var hasDrawer: Bool { drawerId != nil || drawerWaiting != nil }

    /// Something is open here or not answered yet: the page keeps it until that's done.
    var isBusy: Bool {
        hasDrawer || sendingBack != nil || newLeads.values.contains("") || (!notice.isEmpty && !noticeIsError)
            || !working.isEmpty || !startingFix.isEmpty || !checkingPr.isEmpty || !previewing.isEmpty
    }

    /// Builds the panel anew from the model: after the press, while a button
    /// is held down, as its click would go with it.
    func rebuild() {
        guard !model.held else {
            guard !rebuildWaits else { return }
            rebuildWaits = true
            model.whenLetGo { [weak self] in
                self?.rebuildWaits = false
                self?.rebuild()
            }
            return
        }
        let wide = isWide
        lastRenderedWide = wide
        shownFixes = []
        drawerTopBarHeight.constant = SidebarText.size(38)

        if isPart { parts = pageParts(wide: wide) } else { rebuildContent(wide: wide) }

        // Detail drawer (pinned top bar + scrollable body).
        let wasHidden = drawerOverlay.isHidden
        defer { if drawerOverlay.isHidden != wasHidden { view.window?.resetCursorRects() } }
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
            rebuildDrawer(wide: wide)
        } else {
            placeAnswerBox(nil, wide: wide)
            placeCorrectionBox(nil, wide: wide)
            drawerOverlay.isHidden = true
        }
        if isPart { onParts?() }
    }

    private func rebuildContent(wide: Bool) {
        content.removeFromSuperview()
        let views = panelViews(wide: wide)
        content = QueueUI.vstack(views, spacing: Self.itemGap(wide: wide))
        for (i, sub) in views.enumerated() where i > 0 && Self.startsSection(sub) {
            content.setCustomSpacing(Self.sectionGap(wide: wide), after: views[i - 1])
        }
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
        for sub in views where Self.isFullWidth(sub) {
            sub.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -(content.edgeInsets.left + content.edgeInsets.right)).isActive = true
        }
    }

    private static func isFullWidth(_ v: NSView) -> Bool {
        v is QueueFlowView || v is QueueDivider || v.identifier?.rawValue.hasPrefix("queueFullWidth") == true
    }

    private func queueButton(
        _ title: String,
        primary: Bool = false,
        danger: Bool = false,
        wide: Bool,
        onClick: @escaping () -> Void
    ) -> QueueActionButton {
        QueueActionButton(
            title,
            primary: primary,
            danger: danger,
            fontSize: wide ? 13 : 12,
            controlSize: wide ? .regular : .small,
            inSidebar: true,
            onClick: onClick
        )
    }

    /// Mark ready on a draft (or a stack's drafts), or Move to draft on a ready
    /// item. While its click is at work it says so, as wide as before, so a
    /// second click lands on it and does nothing.
    private func readyButton(_ title: String, _ id: String, in root: String? = nil, state: String, wide: Bool) -> QueueActionButton {
        let toDraft = state == "ready"
        let b = queueButton(title, wide: wide) { [weak self] in
            self?.act(toDraft ? "queue_unready" : "queue_ready", id, in: root)
        }
        guard model.isChangingReady(id, state: state) else { return b }
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: b.fittingSize.width).isActive = true
        b.title = toDraft ? "Moving\u{2026}" : "Marking\u{2026}"
        b.setAccessibilityLabel(b.title)
        b.isEnabled = false
        return b
    }

    private func makeFullWidth(_ view: NSView) -> NSView {
        view.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-\(UUID().uuidString.prefix(6))")
        return view
    }

    private func panelViews(wide: Bool) -> [NSView] {
        var out: [NSView] = []
        if !notice.isEmpty { out.append(QueueUI.label(notice, style: .body, wide: wide, color: AppTheme.secondaryText)) }
        if !model.error.isEmpty {
            out.append(QueueUI.label(model.error, style: .body, wide: wide, color: AppTheme.secondaryText))
            return out
        }
        if !model.loaded { return out + [QueueUI.label("Loading the queue\u{2026}", style: .body, wide: wide, color: AppTheme.secondaryText)] }

        // It can't sandbox: said wherever the queue is, in a line
        // under the header (full tab) or the runner's status (sidebar).
        if wide {
            out.append(makeFullWidth(wideHeaderBar()))
            if model.unsandboxed { out.append(sandboxNoticeLine(wide: true)) }
        } else if model.unsandboxed && model.isEmpty {
            out.append(sandboxNoticeLine(wide: false))
        }
        for e in model.errors { out.append(QueueUI.label(e, style: .secondary, wide: wide, color: AppTheme.error)) }
        if model.isEmpty {
            out.append(emptyState(wide: wide))
            return out
        }
        if !wide {
            out.append(makeFullWidth(runnerRow()))
            out.append(QueueDivider())
        }
        if !model.proposals.isEmpty {
            out.append(sectionHead(model.proposals.count == 1 ? "Proposed plan" : "Proposed plans",
                                   wide: wide,
                                   tip: "Plans an agent proposed: nothing is added until you click Add."))
            for p in model.proposals { out.append(makeFullWidth(proposalCard(p, wide: wide))) }
        }
        let needs = (model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !needs.isEmpty {
            out.append(sectionHead("Needs you", wide: wide))
            if wide {
                let cards = needs.map { needsCard($0, wide: true) }
                let grid = QueueFlowView(views: cards, hSpacing: 12, vSpacing: 12, fixedItemWidth: SidebarText.size(340))
                out.append(makeFullWidth(grid))
            } else {
                for c in needs { out.append(makeFullWidth(needsCard(c, wide: false))) }
            }
        }
        let stations = stationViews(wide: wide)
        if !tracks.isEmpty {
            out.append(sectionHead("Tracks", wide: wide, tip: "A track is a stack drawn as a line: a station per phase, in the order they run."))
        }
        out += stations
        if wide && !stations.isEmpty { out.append(trackKey(wide: wide)) }
        let past = (model.view["past"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !past.isEmpty {
            out.append(pastToggle(count: past.count, open: pastOpen, wide: wide) { [weak self] in self?.togglePast() })
            if pastOpen {
                if let kept = retentionLine(wide: wide) { out.append(kept) }
                for run in past { out.append(pastRow(run, wide: wide)) }
            }
        }
        return out
    }

    private var tracks: [Object] { (model.view["tracks"]?.arrayValue ?? []).compactMap(\.objectValue) }

    /// The lines of its tracks, and the rules between them: a step up on a panel.
    private var lineColor: NSColor { isPanel ? AppTheme.raisedBorder : AppTheme.border }
    private func sectionRule() -> QueueDivider { isPanel ? QueueDivider(color: AppTheme.border) : QueueDivider() }

    /// A new order's rows: the stacks or the loose items, which a drag moves among themselves.
    private func dragLane() -> QueueDragLane {
        let behind = isPanel ? AppTheme.raisedBackground : inTab ? AppTheme.windowBackground : AppTheme.sidebarBackground
        return QueueDragLane(background: behind) { [weak self] key, before in
            guard let self, let ids = QueuePanel.movedOrder(self.model.view, moving: key, before: before) else { return false }
            self.model.reorder(ids) { [weak self] error in
                if !error.isEmpty { self?.say(error, true) }
            }
            return true
        }
    }

    /// The tracks, then the loose items.
    private func stationViews(wide: Bool) -> [NSView] {
        var out: [NSView] = []
        let stacks = dragLane(), items = dragLane()
        for (idx, t) in tracks.enumerated() {
            if wide && idx > 0 { out.append(sectionRule()) }
            out.append(makeFullWidth(wide ? wideTrackView(t, in: stacks) : trackView(t, in: stacks)))
        }
        let loose = (model.view["loose"]?.arrayValue ?? []).compactMap(\.objectValue)
        guard !loose.isEmpty else { return out }
        if wide {
            if !out.isEmpty { out.append(sectionRule()) }
            out.append(makeFullWidth(wideLooseView(loose, in: items)))
        } else {
            out.append(sectionHead("Loose items", wide: false, tip: "Items in no stack.", rule: sectionRule()))
            for s in loose {
                let (row, title) = stationWithFixes(s)
                out.append(makeFullWidth(QueueDragRow(QueuePanel.looseKey(s["id"]?.stringValue ?? ""), row, speaks: title, fills: false, in: items)))
            }
        }
        return out
    }

    /// The key, a footnote under a rule.
    func trackKey(wide: Bool) -> NSView {
        let key = QueueUI.vstack([QueueDivider(), trackLegend(wide: wide)], spacing: 12)
        for v in key.arrangedSubviews { v.widthAnchor.constraint(equalTo: key.widthAnchor).isActive = true }
        key.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-key")
        return key
    }

    func pastToggle(count: Int, open: Bool, wide: Bool, onClick: @escaping () -> Void) -> NSView {
        let title = "\(open ? "▾" : "▸") Past runs (\(count))"
        let toggle = QueueActionButton(title, onClick: onClick)
        toggle.isBordered = false
        toggle.alignment = .left
        toggle.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: QueueTextStyle.title.font(wide: wide, weight: .semibold),
            .foregroundColor: AppTheme.primaryText,
        ])
        toggle.identifier = NSUserInterfaceItemIdentifier("queuePastRuns")
        return toggle
    }

    /// How long past runs are kept; nil until it's known.
    func retentionLine(wide: Bool) -> NSView? {
        guard let days = model.status["retain_days"]?.intValue else { return nil }
        let kept = QueueUI.label(Self.retentionText(days), style: .secondary, wide: wide, color: AppTheme.secondaryText)
        kept.identifier = NSUserInterfaceItemIdentifier("queueRetention")
        return kept
    }

    // MARK: - On the full-width page

    private func pageParts(wide: Bool) -> QueuePageParts {
        var out = QueuePageParts(section: pageSection(wide: wide))
        out.proposals = model.proposals.map { proposalCard($0, wide: wide) }
        out.cards = (model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue).map {
            (needsCard($0, wide: wide), $0["next"]?.objectValue?["status"]?.stringValue == "published")
        }
        out.hasStations = !isFolded && (!tracks.isEmpty || !(model.view["loose"]?.arrayValue ?? []).isEmpty)
        if pastOpen {
            out.past = (model.view["past"]?.arrayValue ?? []).compactMap(\.objectValue).map {
                ($0["finished"]?.stringValue ?? "", pastRow($0, wide: wide))
            }
        }
        return out
    }

    /// The repository's name, runner and + Add, what stops things there, then
    /// its tracks and loose items; folded, its name, what stops its runner, and its rows.
    private func pageSection(wide: Bool) -> NSView {
        let name = QueueUI.label(repoLabel, size: SidebarText.size(isPanel ? 20 : 16), weight: isPanel ? .bold : .semibold,
                                 color: AppTheme.primaryText, wraps: false)
        name.identifier = NSUserInterfaceItemIdentifier("queueSectionName")
        name.toolTip = model.root.isEmpty ? model.directory : model.root
        // With nothing else on the page there's nothing to fold: the empty state stays.
        let folded = isFolded && !isAlone
        let fold: NSView = isAlone ? name : foldName(name, folded: folded)
        let reads = model.loaded && model.error.isEmpty, acts = reads && !isAlone && !folded
        var head: [NSView] = [fold]
        let (rows, drafts) = folded && reads ? QueuePanel.foldedRows(model.view) : ([], 0)
        // The steps' names are over their dots, on the name's line where nothing comes between.
        // A panel's larger name has its line to itself.
        let notes = folded ? foldedNotes() : []
        let namesInHead = !isPanel && wide && !rows.isEmpty && notes.isEmpty && model.errors.isEmpty
        if folded { head = [foldedHead(fold, names: namesInHead)] }
        if acts {
            if wide {
                let add = queueButton("+ Add", primary: model.runnerOn, wide: true) { [weak self] in self?.addItem() }
                let right = runnerViews() + [add]
                // A long name gives way to these, and these to the window's width.
                if isPanel {
                    for v in right { v.setContentCompressionResistancePriority(.init(v is NSButton ? 490 : 480), for: .horizontal) }
                }
                head = [QueueUI.headerRow(fold, QueueUI.hstack(right, spacing: 8))]
            } else {
                head.append(runnerRow(plans: false))
            }
        }
        head.append(sectionRule())
        let top = QueueUI.vstack(head, spacing: 8)
        for v in head where v !== name && v !== fold { v.widthAnchor.constraint(equalTo: top.widthAnchor).isActive = true }
        var out: [NSView] = [makeFullWidth(top)]

        func say(_ text: String, _ color: NSColor = AppTheme.secondaryText) {
            out.append(QueueUI.label(text, style: .secondary, wide: wide, color: color))
        }
        if !model.error.isEmpty {
            say(model.error)
        } else if !model.loaded {
            say("Loading the queue\u{2026}")
        } else if folded {
            for note in notes { say(note) }
            for e in model.errors { say(e, AppTheme.error) }
            if !rows.isEmpty || drafts > 0 { out.append(makeFullWidth(foldedRows(rows, drafts: drafts, names: !namesInHead, wide: wide))) }
        } else {
            if wide || !acts {
                if !stopsText.isEmpty { say(stopsText) }
                if model.status["has_checks"]?.boolValue == false { say("No checks set up") }
                if model.unsandboxed { out.append(sandboxNoticeLine(wide: wide)) }
            }
            for e in model.errors { say(e, AppTheme.error) }
            out += isAlone ? [emptyState(wide: wide)] : stationViews(wide: wide)
        }
        let section = QueueUI.vstack(out, spacing: Self.itemGap(wide: wide))
        let pad: CGFloat = isPanel ? Self.panelPadding(wide: wide) : 0
        if isPanel {
            section.wantsLayer = true
            section.layer?.cornerRadius = 14
            section.layer?.backgroundColor = AppTheme.raisedBackground.cgColor
            section.edgeInsets = NSEdgeInsets(top: pad, left: pad, bottom: pad, right: pad)
        }
        for v in out where Self.isFullWidth(v) { v.widthAnchor.constraint(equalTo: section.widthAnchor, constant: -2 * pad).isActive = true }
        section.identifier = NSUserInterfaceItemIdentifier("queueSection-\(model.directory)")
        return section
    }

    private func foldName(_ name: NSTextField, folded: Bool) -> NSView {
        QueueFoldUI.name(name, path: name.toolTip ?? "", folded: folded, onPanel: isPanel) { [weak self] in self?.onFold?() }
    }

    /// Its name, how many run there, and `names`: the steps'.
    private func foldedHead(_ fold: NSView, names: Bool) -> NSView {
        let busy = model.status["busy"]?.intValue ?? 0
        let count = QueueUI.label(busy == 0 || !model.error.isEmpty ? "" : "\(busy) running", style: .secondary, wide: true,
                                  color: AppTheme.secondaryText, wraps: false)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        let left = QueueUI.hstack(count.stringValue.isEmpty ? [fold] : [fold, count], spacing: 12)
        left.translatesAutoresizingMaskIntoConstraints = false
        let row = NSView()
        row.addSubview(left)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            left.topAnchor.constraint(equalTo: row.topAnchor),
            left.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            left.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor),
        ])
        if names {
            let steps = QueueSteps()
            steps.place(in: row, beside: true)
            NSLayoutConstraint.activate([
                steps.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                left.trailingAnchor.constraint(lessThanOrEqualTo: steps.leadingAnchor, constant: -12),
            ])
        }
        return row
    }

    /// What stops its runner: said while it's folded too.
    private func foldedNotes() -> [String] {
        guard model.loaded, model.error.isEmpty else { return [] }
        let startable = model.counts["startable"]?.intValue ?? 0
        return [!model.runnerOn && startable > 0 ? "Runner paused \u{B7} \(startable) ready" : "", stopsText,
                model.unsandboxed ? Self.sandboxNotice : ""].filter { !$0.isEmpty }
    }

    private func foldedRows(_ rows: [QueuePanel.FoldedRow], drafts: Int, names: Bool, wide: Bool) -> NSView {
        let stacks = dragLane(), items = dragLane()
        let units = (model.view["units"]?.arrayValue ?? []).compactMap(\.objectValue)
        var views: [NSView] = rows.map { row in
            let view = QueueFoldUI.row(row, wide: wide, lineColor: lineColor) { [weak self] in
                guard let self, let item = row.item ?? self.drawerTarget(row.id) else { return }
                self.openDrawer(item)
            }
            let isStack = units.contains { $0["stack"]?.stringValue == row.id }
            // Accepted work that only a card has isn't in the order.
            guard isStack || units.contains(where: { $0["item"]?.stringValue == row.id }) else { return view }
            view.cursor = .openHand
            return QueueDragRow(isStack ? QueuePanel.stackKey(row.id) : QueuePanel.looseKey(row.id), view, speaks: view,
                                in: isStack ? stacks : items)
        }
        if names, !rows.isEmpty {
            let line = NSView(), steps = QueueSteps()
            steps.place(in: line, beside: wide)
            NSLayoutConstraint.activate([
                steps.topAnchor.constraint(equalTo: line.topAnchor),
                steps.bottomAnchor.constraint(equalTo: line.bottomAnchor),
            ])
            views.insert(line, at: 0)
        }
        if drafts > 0 {
            let label = QueueUI.label(drafts == 1 ? "1 draft" : "\(drafts) drafts", style: .secondary, wide: wide,
                                      color: AppTheme.secondaryText, wraps: false)
            label.identifier = NSUserInterfaceItemIdentifier("queueFoldedDrafts")
            let line = QueueUI.hstack([label])
            line.edgeInsets = NSEdgeInsets(top: 0, left: QueueSteps.indent, bottom: 0, right: 0)
            views.append(line)
        }
        let all = QueueUI.vstack(views, spacing: 4)
        for v in views { v.widthAnchor.constraint(equalTo: all.widthAnchor).isActive = true }
        return all
    }

    /// What starts a card's first line on the page: "orchard-api · ".
    private func repoStart(wide: Bool) -> NSMutableAttributedString {
        NSMutableAttributedString(string: repoLabel.isEmpty ? "" : "\(repoLabel) \u{B7} ", attributes: [
            .font: QueueTextStyle.secondary.font(wide: wide, weight: .semibold),
            .foregroundColor: AppTheme.primaryText,
        ])
    }

    static func retentionText(_ days: Int) -> String {
        days > 0 ? "Kept \(days) days after they finish, then removed with their reports (branches stay)"
            : "Kept until you remove them ([queue] retain_days = 0)"
    }

    /// A section's heading with a rule under it.
    func sectionHead(_ text: String, wide: Bool, tip: String = "", rule: QueueDivider = QueueDivider()) -> NSView {
        let head = QueueUI.vstack([QueueUI.heading(text, wide: wide, tip: tip), rule], spacing: wide ? 8 : 6)
        rule.widthAnchor.constraint(equalTo: head.widthAnchor).isActive = true
        head.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-section-\(text)")
        return head
    }

    /// `sandboxNotice` in one quiet line.
    private func sandboxNoticeLine(wide: Bool) -> NSTextField {
        let line = QueueUI.label(Self.sandboxNotice, style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false)
        line.identifier = NSUserInterfaceItemIdentifier("queueSandboxNotice")
        return line
    }

    private func wideHeaderBar() -> NSView {
        let title = QueueUI.label("Queue", size: SidebarText.size(20), weight: .semibold, color: AppTheme.primaryText, wraps: false)
        var subText = model.repoName
        if !model.defaultBranch.isEmpty { subText += subText.isEmpty ? model.defaultBranch : " · \(model.defaultBranch)" }
        let sub = QueueUI.label(subText, style: .body, wide: true, color: AppTheme.secondaryText, wraps: false)
        let left = QueueUI.hstack([title, sub], spacing: 10)
        left.alignment = .firstBaseline

        var rightItems = runnerViews() + [
            queueButton("Plan work with an agent", wide: true) { [weak self] in self?.planWithAgent() },
            queueButton("+ Add", primary: model.runnerOn, wide: true) { [weak self] in self?.addItem() },
        ]
        if model.status["has_checks"]?.boolValue == false {
            rightItems.insert(QueueUI.label("No checks set up", style: .secondary, wide: true, color: AppTheme.secondaryText, wraps: false), at: 0)
        }
        let right = QueueUI.hstack(rightItems, spacing: 8)

        return QueueUI.headerRow(left, right)
    }

    /// The runner's button, and what it's doing.
    private func runnerViews() -> [NSView] {
        let on = model.runnerOn
        let busy = model.status["busy"]?.intValue ?? 0
        let maxRun = model.status["max_running"]?.intValue ?? 0
        let startable = model.counts["startable"]?.intValue ?? 0
        var runInfo = on ? "\(busy) running · max \(maxRun)" : "Runner off"
        if !on && startable > 0 { runInfo = "Runner paused · \(startable) ready" }
        return [
            queueButton(on ? "Pause runner" : "Start runner", primary: !on, wide: true) { [weak self] in self?.toggleRunner() },
            QueueUI.label(runInfo, style: .secondary, wide: true, color: AppTheme.secondaryText, wraps: false),
        ]
    }

    /// Why nothing starts, when cortlandd says.
    private var stopsText: String { model.status["why"]?.stringValue ?? model.status["paused_why"]?.stringValue ?? "" }

    private func emptyState(wide: Bool) -> NSView {
        QueueUI.vstack([
            QueueUI.label("Nothing queued yet.", style: .title, wide: wide, weight: .semibold),
            queueButton("Plan work with an agent", primary: true, wide: wide) { [weak self] in self?.planWithAgent() },
            queueButton("+ Add item", wide: wide) { [weak self] in self?.addItem() },
            QueueUI.label("Or ask an agent in any pane to \u{201C}add it to my queue\u{201D}, or drop a .md into "
                + ".cortland/queue.", style: .secondary, wide: wide, color: AppTheme.secondaryText),
        ], spacing: 6)
    }

    /// `plans`: with Plan work with an agent.
    private func runnerRow(plans: Bool = true) -> NSView {
        let on = model.runnerOn
        let busy = model.status["busy"]?.intValue ?? 0
        let max = model.status["max_running"]?.intValue ?? 0
        var line = on ? "\(busy) running · up to \(max) at once" : "Runner off"
        let startable = model.counts["startable"]?.intValue ?? 0
        if !on && startable > 0 { line = "Runner paused · \(startable) ready" }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let topBtns = QueueUI.hstack([
            queueButton(on ? "Pause runner" : "Start runner", primary: !on, wide: false) { [weak self] in self?.toggleRunner() },
            spacer,
            queueButton("+ Add", wide: false) { [weak self] in self?.addItem() },
        ], spacing: 6)

        let statusDot = QueueDotView(dot: "filled", role: on ? "running" : "draft", size: 7)
        let statusRow = QueueUI.hstack([
            statusDot,
            QueueUI.label(line, style: .secondary, wide: false, color: AppTheme.secondaryText, wraps: false),
        ], spacing: 6)

        var views: [NSView] = [topBtns, statusRow]
        if plans {
            views.insert(queueButton("Plan work with an agent", wide: false) { [weak self] in self?.planWithAgent() }, at: 1)
        }
        if model.unsandboxed { views.append(sandboxNoticeLine(wide: false)) }
        if !stopsText.isEmpty { views.append(QueueUI.label(stopsText, style: .secondary, wide: false, color: AppTheme.secondaryText)) }
        if model.status["has_checks"]?.boolValue == false {
            views.append(QueueUI.label("No checks set up", style: .secondary, wide: false, color: AppTheme.secondaryText))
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
        let state = ProposalState(mode: mode, review: review, sandbox: true, workers: workers, reviewers: reviewers)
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
        let eyebrow = repoStart(wide: wide)
        eyebrow.append(NSAttributedString(string: "Proposed plan", attributes: [
            .font: QueueTextStyle.secondary.font(wide: wide, weight: .medium),
            .foregroundColor: AppTheme.accent,
        ]))
        eyebrow.append(NSAttributedString(string: " · \(phaseCountText) · \(fromText)", attributes: [
            .font: QueueTextStyle.secondary.font(wide: wide, weight: .regular),
            .foregroundColor: AppTheme.secondaryText,
        ]))
        let eyebrowLabel = NSTextField(labelWithAttributedString: eyebrow)
        eyebrowLabel.lineBreakMode = .byTruncatingTail
        eyebrowLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        views.append(QueueUI.hstack([dot, eyebrowLabel], spacing: 6))

        // Title + subtitle + intro.
        views.append(QueueUI.label(p["title"]?.stringValue ?? id, size: SidebarText.size(wide ? 18 : 15), weight: .semibold))
        views.append(QueueUI.label("Nothing is queued until you click Add. Choose who works and who reviews each phase, and how hands-off it runs.",
                                   style: .body, wide: wide, color: AppTheme.secondaryText))
        if let intro = p["intro"]?.stringValue, !intro.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            views.append(QueueUI.label(intro.trimmingCharacters(in: .whitespacesAndNewlines), style: .body, wide: wide, color: AppTheme.primaryText))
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
                    fixes: [],
                    wide: wide
                )
                return stView
            }
            let trackGrid = QueueFlowView(views: stationViews, hSpacing: 12, vSpacing: 10, fixedItemWidth: wide ? 195 : 210)
            views.append(makeFullWidth(trackGrid))
        }

        // How hands-off chips + live detail.
        views.append(QueueUI.label("How hands-off", style: .heading, wide: wide, color: AppTheme.secondaryText, wraps: false))
        let modeChips = modes.map { m -> NSView in
            let key = m["key"]?.stringValue ?? ""
            let label = m["label"]?.stringValue ?? key
            return QueuePillButton(label, selected: state.mode == key, wide: wide, tip: m["detail"]?.stringValue) { [weak self] in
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
            views.append(QueueUI.label(detail, style: .secondary, wide: wide, color: AppTheme.secondaryText))
        }

        // Review + Sandbox pickers.
        let reviewOpts: [(String, String, String)] = [
            ("suggest", "suggest", "The reviewer's verdict is drafted for you"),
            ("send_back", "send back", "It may send work back by itself; accepting stays yours"),
            ("accept", "accept", "It may also accept (never merges)"),
            ("off", "off", "No agent review"),
        ]
        let reviewChips = reviewOpts.map { val, text, tip -> NSView in
            QueuePillButton(text, selected: state.review == val, wide: wide, tip: tip) { [weak self] in
                guard let self else { return }
                var s = self.ensureProposalState(p)
                s.review = val
                self.proposalStates[id] = s
                self.rebuild()
            }
        }
        let reviewCol = QueueUI.vstack([
            QueueUI.label("Review", style: .heading, wide: wide, color: AppTheme.secondaryText, wraps: false),
            QueueFlowView(views: reviewChips, hSpacing: 6, vSpacing: 6),
        ], spacing: 6)

        let suggestedNoSandbox = phases.contains { $0["suggested"]?.objectValue?["sandbox"]?.boolValue == false }
        let sandboxChips: [NSView] = [
            QueuePillButton("on", selected: state.sandbox, wide: wide, tip: "Workers write only their worktree") { [weak self] in
                guard let self else { return }
                var s = self.ensureProposalState(p)
                s.sandbox = true
                self.proposalStates[id] = s
                self.rebuild()
            },
            QueuePillButton("off", selected: !state.sandbox, fromAgent: suggestedNoSandbox, wide: wide, tip: "Workers run with your full access") { [weak self] in
                guard let self else { return }
                var s = self.ensureProposalState(p)
                s.sandbox = false
                self.proposalStates[id] = s
                self.rebuild()
            },
        ]
        let sandboxCol = QueueUI.vstack([
            QueueUI.label("Sandbox", style: .heading, wide: wide, color: AppTheme.secondaryText, wraps: false),
            QueueFlowView(views: sandboxChips, hSpacing: 6, vSpacing: 6),
        ], spacing: 6)
        views.append(makeFullWidth(twoColumnOrStacked(left: reviewCol, right: sandboxCol, wide: wide)))

        // Per-phase specs, done-when, paths, worker & reviewer chips.
        for (idx, ph) in phases.enumerated() {
            views.append(QueueDivider())
            let sug = ph["suggested"]?.objectValue ?? [:]
            views.append(QueueUI.label(ph["label"]?.stringValue ?? "Phase \(idx + 1)", style: .title, wide: wide, weight: .semibold))
            if let body = ph["body"]?.stringValue, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                views.append(QueueUI.label(body.trimmingCharacters(in: .whitespacesAndNewlines), style: .body, wide: wide, color: AppTheme.primaryText))
            }
            let rawDone = ph["done_when"]?.stringValue ?? ""
            if !rawDone.isEmpty {
                let doneText = rawDone == "verify" ? "the checks pass and the work is committed" : rawDone
                let attr = NSMutableAttributedString(string: "Done when: ", attributes: [
                    .font: QueueTextStyle.body.font(wide: wide, weight: .medium),
                    .foregroundColor: AppTheme.primaryText,
                ])
                attr.append(NSAttributedString(string: doneText, attributes: [
                    .font: QueueTextStyle.body.font(wide: wide),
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
                    .font: QueueTextStyle.body.font(wide: wide, weight: .medium),
                    .foregroundColor: AppTheme.primaryText,
                ])
                attr.append(NSAttributedString(string: paths.joined(separator: ", "), attributes: [
                    .font: QueueTextStyle.body.font(wide: wide),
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
                                           style: .secondary, wide: wide, color: AppTheme.secondaryText))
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
                    wide: wide,
                    tip: opt.tip
                ) { [weak self] in
                    guard let self else { return }
                    var s = self.ensureProposalState(p)
                    if idx < s.workers.count { s.workers[idx] = opt.value }
                    self.proposalStates[id] = s
                    self.rebuild()
                }
            }
            let wTitle = pickerHeader("Worker", suggestedMatched: !curWorker.isEmpty && curWorker == sugWorker, wide: wide)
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
                    wide: wide,
                    tip: opt.tip
                ) { [weak self] in
                    guard let self else { return }
                    var s = self.ensureProposalState(p)
                    if idx < s.reviewers.count { s.reviewers[idx] = opt.value }
                    self.proposalStates[id] = s
                    self.rebuild()
                }
            }
            let rTitle = pickerHeader("Reviewer", suggestedMatched: !curRev.isEmpty && curRev == sugRev, wide: wide)
            let reviewerCol = QueueUI.vstack([rTitle, QueueFlowView(views: rChips, hSpacing: 6, vSpacing: 6)], spacing: 6)
            reviewerCol.alphaValue = state.review == "off" ? 0.45 : 1.0

            views.append(makeFullWidth(twoColumnOrStacked(left: workerCol, right: reviewerCol, wide: wide)))
        }

        // Bottom actions.
        let addTitle = state.mode == "overnight" ? "Add and mark ready" : "Add to queue"
        let change = queueButton("Change\u{2026}", wide: wide) { [weak self] in self?.changeProposal(id) }
        change.isEnabled = paneOpen
        if !paneOpen { change.toolTip = "The pane that proposed it is closed" }
        let discard = queueButton("Discard", danger: true, wide: wide) { [weak self] in self?.discardProposal(id) }
        views.append(makeFullWidth(QueueUI.buttons([
            queueButton(addTitle, primary: true, wide: wide) { [weak self] in self?.addProposal(id) },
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

    private func pickerHeader(_ name: String, suggestedMatched: Bool, wide: Bool) -> NSTextField {
        let attr = NSMutableAttributedString(string: name, attributes: [
            .font: QueueTextStyle.heading.font(wide: wide),
            .foregroundColor: AppTheme.secondaryText,
        ])
        if suggestedMatched {
            attr.append(NSAttributedString(string: "  \u{2726} suggested by the agent", attributes: [
                .font: QueueTextStyle.secondary.font(wide: wide, weight: .medium),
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
        requestOnce(proposalAddRequest(id), in: model.root) { [weak self] ok, res, error in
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
        // The panel can move to another repository while the dialog is open.
        let root = model.root
        guard !isWorking("queue_proposal_change", id),
              let text = askText("Change the plan", "What should the agent change? It goes to the pane that proposed it.", "")
        else { return }
        requestOnce(["action": "queue_proposal_change", "id": id, "text": text], in: root) { [weak self] ok, _, error in
            self?.say(ok ? "Sent to the planning agent." : error, !ok)
        }
    }

    func discardProposal(_ id: String) {
        requestOnce(["action": "queue_proposal_discard", "id": id], in: model.root) { [weak self] ok, _, error in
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
        let next = c["next"]?.objectValue ?? [:]
        let markRole = agentAtWork(c["id"]?.stringValue ?? "", next) ? "running" : role
        let roleColor = QueueDotView.color(role: markRole)

        let dot = QueueDotView(dot: "filled", role: markRole, size: 7)
        let kindText = c["kind"]?.stringValue ?? ""
        let whereText = c["where"]?.stringValue ?? ""
        let headerAttr = repoStart(wide: wide)
        headerAttr.append(NSAttributedString(string: kindText, attributes: [
            .font: QueueTextStyle.secondary.font(wide: wide, weight: .semibold),
            .foregroundColor: roleColor,
        ]))
        if !whereText.isEmpty {
            headerAttr.append(NSAttributedString(string: " · \(whereText)", attributes: [
                .font: QueueTextStyle.secondary.font(wide: wide),
                .foregroundColor: AppTheme.secondaryText,
            ]))
        }
        // What you're asked of a review: then nothing on its card is cut off.
        let ask = role == "review" && kindText != "Unsent" ? Self.ask(c) : [:]
        let headerLabel = ask.isEmpty ? NSTextField(labelWithAttributedString: headerAttr) : QueueUI.label("", style: .secondary, wide: wide)
        if ask.isEmpty { headerLabel.lineBreakMode = .byTruncatingTail } else { headerLabel.attributedStringValue = headerAttr }
        headerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var views: [NSView] = [QueueUI.hstack([dot, headerLabel], spacing: 6)]

        let title = c["label"]?.stringValue ?? c["title"]?.stringValue ?? targetId
        let titleButton = QueueActionButton(title) { [weak self] in
            if !targetId.isEmpty { self?.openDrawer(targetId) }
        }
        titleButton.isBordered = false
        titleButton.alignment = .left
        titleButton.lineBreakMode = .byTruncatingTail
        titleButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleButton.toolTip = title.count > 40 ? title : nil
        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = .byTruncatingTail
        titleButton.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: QueueTextStyle.title.font(wide: wide, weight: .semibold),
            .foregroundColor: AppTheme.primaryText,
            .paragraphStyle: titlePara,
        ])
        if ask.isEmpty {
            views.append(makeFullWidth(titleButton))
        } else {
            views.append(makeFullWidth(QueueUI.pressable(title, style: .title, wide: wide, weight: .semibold) { [weak self] in
                self?.openDrawer(targetId)
            }))
            let status = QueueUI.label(c["headline"]?.stringValue ?? "", style: .secondary, wide: wide, weight: .medium, color: roleColor)
            status.identifier = NSUserInterfaceItemIdentifier("queueCardStatus")
            views.append(status)
            views.append(askViews(ask, c, inDrawer: false, wide: wide))
        }

        var meta = c["meta"]?.stringValue ?? ""
        let headline = next["headline"]?.stringValue ?? ""
        let running = next["tone"]?.stringValue == "run" && !headline.isEmpty
        // Work under way (CI running) gets its own row, after the rest of the meta line.
        // So does CI that GitHub stopped: what happened, then what it means.
        // And what a fix's agent is at, under what it's fixing.
        let rerun = next["action"]?.stringValue == "rerun_ci", fixing = next["agent"] != nil
        // And a conflict, with its files on hover.
        let conflict = Self.conflictTip(next)
        if (running || rerun || fixing || !conflict.isEmpty) && meta.hasSuffix(" · \(headline)") { meta.removeLast(headline.count + 3) }
        // Those have a line of their own below.
        let left = c["ready"]?.objectValue?["uncommitted"]?.arrayValue?.count ?? 0
        if left > 0 { meta = meta.replacingOccurrences(of: " · \(left) with uncommitted changes", with: "") }
        if !meta.isEmpty {
            let line = QueueUI.label(meta, style: .secondary, wide: wide, color: AppTheme.secondaryText)
            let unclear = role == "review" ? Queue.checksException(c) : ""
            if !unclear.isEmpty, meta.hasPrefix(unclear) {
                let said = NSMutableAttributedString(attributedString: line.attributedStringValue)
                said.addAttribute(.foregroundColor, value: Self.exceptionColor(unclear, of: c),
                                  range: NSRange(location: 0, length: (unclear as NSString).length))
                line.attributedStringValue = said
            }
            views.append(line)
        }
        if running {
            let color = QueueDotView.color(role: "running")
            views.append(QueueUI.hstack([
                QueueDotView(dot: "filled", role: "running", size: 8, pulses: true),
                QueueUI.label(headline, style: .secondary, wide: wide, weight: .medium, color: color, wraps: false),
            ], spacing: 5))
        }
        if rerun {
            var lines = [QueueUI.label(headline, style: .body, wide: wide, weight: .semibold, color: AppTheme.warning)]
            if let n = next["note"]?.stringValue { lines.append(QueueUI.label(n, style: .body, wide: wide)) }
            if let p = next["problem"]?.stringValue {
                lines.append(QueueUI.label(p, style: .secondary, wide: wide, color: AppTheme.warning))
            }
            views.append(QueueUI.vstack(lines, spacing: 4))
        }
        if fixing {
            views.append(fixLines(c["id"]?.stringValue ?? "", next, wide: wide))
        } else if !conflict.isEmpty {
            views.append(mergeHeadline(next["merge"]?.objectValue ?? [:], wide: wide))
        }
        if role == "stack_ready", saysReason(next, wide: wide) {
            views.append(QueueUI.label(next["reason"]?.stringValue ?? "", style: .secondary, wide: wide, color: AppTheme.secondaryText))
        }
        if let merge = Self.cardMerge(next) {
            views.append(mergeHeadline(merge, wide: wide))
            if let line = QueueMergeProgress(merge, wide: wide, now: model.now) { views.append(line) }
        }
        if role == "stack_ready", !rerun {
            views += whyLines(c["id"]?.stringValue ?? "", next, in: model.root, beside: views, wide: wide)
        }
        for beside in ["also", "update"] {
            if let p = next[beside]?.objectValue?["problem"]?.stringValue {
                views.append(QueueUI.label(p, style: .secondary, wide: wide, color: AppTheme.warning))
            }
        }
        let signoff = ask.isEmpty ? c["signoff"]?.stringValue ?? "" : askInView(ask, c, inDrawer: false)
        if role == "review", ask.isEmpty, c["kind"]?.stringValue != "Unsent", let (heading, tone) = Self.verdictHeading(c) {
            var parts = [QueueUI.label(heading, style: .heading, wide: wide, color: tone)]
            if !signoff.isEmpty { parts.append(QueueUI.label(signoff, style: .body, wide: wide, color: AppTheme.primaryText)) }
            views.append(makeFullWidth(QueueUI.callout(QueueUI.vstack(parts, spacing: 4), tone: tone)))
        }
        let exceptions = role == "stack_ready" ? Self.stackExceptions(c)
            : Self.exceptions(c["exceptions"]?.arrayValue ?? [], beside: signoff)
        if !exceptions.isEmpty, role == "review" || role == "stack_ready", c["kind"]?.stringValue != "Unsent" {
            views.append(QueueUI.vstack(exceptions.map {
                QueueUI.label($0, style: .secondary, wide: wide, color: AppTheme.warning)
            }, spacing: 4))
        }
        let draft = QueueDraft(c["draft"]?.objectValue)
        if role == "blocked", let reply = QueueLeadAdvice(c["lead_advice"]?.objectValue)?.reply {
            // An agent's newer draft, below, is what Answer… opens with.
            if draft.shown == nil {
                let heading = QueueUI.label("The lead proposes an answer", style: .heading, wide: wide, color: AppTheme.accent)
                let body = QueueUI.label(reply.text, style: .body, wide: wide)
                body.maximumNumberOfLines = 3
                body.cell?.truncatesLastVisibleLine = true
                views.append(makeFullWidth(QueueUI.callout(QueueUI.vstack([heading, body], spacing: 4), tone: AppTheme.accent)))
            }
        } else if let n = ask["lead"]?.stringValue ?? c["lead_note"]?.stringValue, !n.isEmpty {
            views.append(ask.isEmpty ? QueueUI.label("Lead: \(n)", style: .body, wide: wide) : leadNoteView(n, c, inDrawer: false, wide: wide))
        }
        if role == "blocked" { views += draftViews(draft, wide: wide) }
        if waitsAtPrompt(c) {
            views.append(QueueUI.label("Answer it in the worker's pane: an approval or a menu takes a key there.", style: .body, wide: wide))
        }
        if role == "stack_ready" {
            let id = c["id"]?.stringValue ?? ""
            views += previewLines(id, wide: wide)
        }
        let actions = needsActions(c, wide: wide)
        if !actions.isEmpty {
            views.append(makeFullWidth(QueueUI.buttons(actions)))
        }
        if role == "stack_held" {
            for d in (c["drafts"]?.arrayValue ?? []).compactMap(\.objectValue) {
                let did = d["id"]?.stringValue ?? ""
                views.append(QueueUI.label("\(did) · \(d["fix_label"]?.stringValue ?? "") · \(d["timing"]?.stringValue ?? "")", style: .secondary, wide: wide))
                views.append(makeFullWidth(QueueUI.buttons([
                    readyButton("Mark ready", did, state: "draft", wide: wide),
                    dropButton(DropPlace(root: model.root, id: did, inDrawer: false), wide: wide),
                ])))
            }
        }
        let stack = QueueUI.vstack(views, spacing: 8)
        for sub in views where sub.identifier?.rawValue.hasPrefix("queueFullWidth") == true {
            sub.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return QueueUI.card(stack, tone: role == "blocked" || role == "stale" ? AppTheme.warning : nil, padding: wide ? 14 : 10, cornerRadius: 12)
    }

    /// A stack's exceptions: every phase's once, then each phase's own, and the
    /// fixes with uncommitted changes (from an older cortlandd, the phases too).
    private static func stackExceptions(_ c: Object) -> [String] {
        let ready = c["ready"]?.objectValue ?? [:], loose = c["loose"]?.boolValue == true
        let phases = (ready["phases"]?.arrayValue ?? []).compactMap(\.objectValue)
        var out = exceptions(ready["exceptions"]?.arrayValue ?? [])
        for (n, phase) in phases.enumerated() {
            out += exceptions(phase["exceptions"]?.arrayValue ?? []).map { loose ? $0 : "Phase \(n + 1): \($0)" }
        }
        let told = !out.isEmpty
        for u in (ready["uncommitted"]?.arrayValue ?? []).compactMap(\.objectValue) where !told || !phases.contains(where: { $0["id"] == u["id"] }) {
            out.append("\(u["label"]?.stringValue ?? ""): uncommitted changes")
        }
        return out
    }

    /// Those that the text in view beside them doesn't say already.
    private static func exceptions(_ all: [JSONValue], beside text: String = "") -> [String] {
        all.compactMap(\.stringValue).filter { !text.contains($0) }
    }

    /// Red for checks that failed, else the warning color.
    private static func exceptionColor(_ text: String, of it: Object) -> NSColor {
        it["checks"]?.stringValue == "fail" && text == Queue.checksException(it) ? AppTheme.error : AppTheme.warning
    }

    // MARK: - What you're asked of a review

    private static let leadPart = "lead", askPart = "ask"

    /// What you're asked of a review that's yours to decide, as cortlandd says
    /// it; from an older one, what the item says of it.
    private static func ask(_ it: Object) -> Object {
        if let told = it["ask"]?.objectValue { return told }
        return Queue.reviewAsk(it, reviews: it["reviews"]?.arrayValue ?? [], pictures: pictures(it).count)
    }

    private static func pictures(_ it: Object) -> [Object] {
        (it["evidence"]?.arrayValue ?? []).compactMap(\.objectValue).filter { $0["kind"]?.stringValue == "image" }
    }

    /// How much of a long text is in view before its link opens it.
    private static func cut(_ text: String, inDrawer: Bool) -> String { Queue.shortReason(text, max: inDrawer ? 800 : 300) }

    private func textKey(_ part: String, _ it: Object, inDrawer: Bool) -> String {
        let review = "\(part):\(it["review_round"]?.intValue ?? 0)"
        return inDrawer ? review : "\(model.root)\n\(it["id"]?.stringValue ?? ""):\(review)"
    }

    private func isTextOpen(_ part: String, _ it: Object, inDrawer: Bool) -> Bool {
        (inDrawer ? openParts : openOnCards).contains(textKey(part, it, inDrawer: inDrawer))
    }

    /// The link that opens a long text in place, and closes it.
    private func textLink(_ part: String, _ it: Object, _ name: String, inDrawer: Bool, wide: Bool) -> NSView {
        let key = textKey(part, it, inDrawer: inDrawer)
        let link = QueueUI.pressable(isTextOpen(part, it, inDrawer: inDrawer) ? "Show less" : name, style: .secondary, wide: wide,
                                     weight: .medium, color: AppTheme.accent) { [weak self] in
            guard let self else { return }
            if inDrawer { return self.toggleDrawerPart(key) }
            self.openOnCards.formSymmetricDifference([key])
            self.rebuild()
        }
        link.identifier = NSUserInterfaceItemIdentifier("queueText-\(part)")
        return link
    }

    /// What `askViews` has in view of the review, so an exception it says isn't
    /// said again beside it. What "Why you" is about is in the full review.
    private func askInView(_ ask: Object, _ it: Object, inDrawer: Bool) -> String {
        let full = ask["full"]?.stringValue ?? "", back = ask["kind"]?.stringValue == "send_back"
        if isTextOpen(Self.askPart, it, inDrawer: inDrawer) || ask["why"] != nil || back && inDrawer { return full }
        return Self.cut(back ? full : ask["said"]?.stringValue ?? "", inDrawer: inDrawer)
    }

    /// What to do about a review that's yours, first on its card and in its
    /// drawer: a question, what to do, the worker's pictures (the drawer's
    /// thumbnails; how many, on the card), why it's you, and the whole review
    /// behind a link. One to send back: that, and its feedback.
    private func askViews(_ ask: Object, _ it: Object, inDrawer: Bool, wide: Bool) -> NSView {
        func get(_ k: String) -> String { ask[k]?.stringValue ?? "" }
        let open = isTextOpen(Self.askPart, it, inDrawer: inDrawer), full = get("full"), more = get("more")
        let back = get("kind") == "send_back"
        var parts: [NSView] = []
        func say(_ text: String, _ name: String) {
            guard !text.isEmpty else { return }
            let l = QueueUI.label(text, style: .body, wide: wide)
            l.identifier = NSUserInterfaceItemIdentifier("queueAsk-\(name)")
            parts.append(l)
        }
        func quote(_ text: String, _ name: String) {
            guard !text.isEmpty else { return }
            let l = QueueUI.markdown(text, wide: wide)
            l.toolTip = nil
            l.identifier = NSUserInterfaceItemIdentifier("queueAsk-\(name)")
            parts.append(l)
        }
        let tone = back ? AppTheme.error : QueueDotView.color(role: "review")
        let headline = QueueUI.label(get("headline"), style: .title, wide: wide, weight: .semibold, color: tone)
        headline.identifier = NSUserInterfaceItemIdentifier("queueAsk-headline")
        parts.append(headline)
        if back {
            // The drawer has room for all of it.
            let shown = open || inDrawer ? full : Self.cut(full, inDrawer: false)
            quote(shown, "full")
            if open || shown != full { parts.append(textLink(Self.askPart, it, more, inDrawer: inDrawer, wide: wide)) }
        } else {
            say(get("todo"), "todo")
            let said = get("said"), shown = open ? full : Self.cut(said, inDrawer: inDrawer)
            if !said.isEmpty { quote(shown, "said") }
            if inDrawer {
                let thumbs = evidenceViews(Self.pictures(it), wide: wide)
                for t in thumbs { t.identifier = NSUserInterfaceItemIdentifier("queueAsk-pictures") }
                parts += thumbs
            } else if let n = ask["pictures"]?.intValue, n > 0 {
                let count = QueueUI.pressable(n == 1 ? "1 picture to look at" : "\(n) pictures to look at", style: .secondary, wide: wide,
                                              weight: .medium, color: AppTheme.accent) { [weak self] in
                    // At its top, where they are, also when it's open already.
                    self?.drawerBuiltFor = nil
                    self?.openDrawer(it["id"]?.stringValue ?? "")
                }
                count.identifier = NSUserInterfaceItemIdentifier("queueAsk-pictures")
                parts.append(count)
            }
            say(get("why"), "why")
            if open && said.isEmpty { quote(full, "full") }
            if !full.isEmpty, open || said.isEmpty || shown != full {
                parts.append(textLink(Self.askPart, it, more, inDrawer: inDrawer, wide: wide))
            }
        }
        let stack = QueueUI.vstack(parts, spacing: 6)
        for p in parts { p.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        let all = QueueUI.callout(stack, tone: tone)
        all.identifier = NSUserInterfaceItemIdentifier(inDrawer ? "queueFullWidth-queueDrawerAsk" : "queueFullWidth-queueCardAsk")
        return all
    }

    /// What its lead said of the review, a long one behind a link of its own.
    private func leadNoteView(_ note: String, _ it: Object, inDrawer: Bool, wide: Bool) -> NSView {
        let open = isTextOpen(Self.leadPart, it, inDrawer: inDrawer), shown = open ? note : Self.cut(note, inDrawer: inDrawer)
        let text = QueueUI.label("Lead: \(shown)", style: .body, wide: wide)
        text.identifier = NSUserInterfaceItemIdentifier("queueLeadNote")
        text.toolTip = nil
        var parts: [NSView] = [text]
        if open || shown != note { parts.append(textLink(Self.leadPart, it, "Read the full note", inDrawer: inDrawer, wide: wide)) }
        let stack = QueueUI.vstack(parts, spacing: 4)
        for p in parts { p.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return makeFullWidth(stack)
    }

    /// What the agent's review came to, and its color; nil without a verdict.
    private static func verdictHeading(_ it: Object) -> (String, NSColor)? {
        switch QueueVerdict(name: it["verdict"]?.stringValue ?? "") {
        case .accept: return ("\u{2713} Agent approved it", AppTheme.success)
        case .follow_ups: return ("\u{2713} Agent approved it, with follow-ups added to the queue", AppTheme.success)
        case .send_back: return ("Agent says send it back", AppTheme.error)
        case .needs_you: return ("Agent left the call to you", AppTheme.warning)
        case nil:
            let label = it["verdict_label"]?.stringValue ?? ""
            return label.isEmpty ? nil : ("Agent: \(label)", AppTheme.warning)
        }
    }

    /// What's to fix, or its commits to accept, and what the fix's open agent is doing.
    private func fixLines(_ unit: String, _ next: Object, wide: Bool) -> NSView {
        let color = agentAtWork(unit, next) ? AppTheme.primaryText : QueueAgentLine.color(tone: next["tone"]?.stringValue ?? "")
        let headline = QueueUI.label(next["headline"]?.stringValue ?? "", style: .body, wide: wide, weight: .semibold, color: color)
        headline.identifier = NSUserInterfaceItemIdentifier("queueNextHeadline")
        let conflict = Self.conflictTip(next)
        if !conflict.isEmpty { headline.toolTip = conflict }
        let dot = next["tone"]?.stringValue == "run" ? [QueueDotView(dot: "filled", role: "running", size: 8, pulses: true)] : []
        let line = QueueAgentLine(next, live: model.fixAgent(unit), wide: wide, now: model.now)
        shownFixes.append((unit, next, line))
        return QueueUI.vstack([dot.isEmpty ? headline : QueueUI.hstack(dot + [headline], spacing: 5)] + [line].compactMap { $0 }, spacing: 3)
    }

    // MARK: - The merge check

    /// The files of a conflict that the next step's headline already says, for its tooltip; else empty.
    private static func conflictTip(_ next: Object) -> String {
        guard let merge = next["merge"]?.objectValue, merge["state"]?.stringValue == "conflict",
              merge["headline"] == next["headline"] else { return "" }
        return mergeTip(merge)
    }

    /// Each file in conflict, or with none why it's as it is.
    private static func mergeTip(_ merge: Object) -> String {
        let files = (merge["files"]?.arrayValue ?? []).compactMap { $0.objectValue?["line"]?.stringValue }.map { "\u{2022} \($0)" }
        return (files.isEmpty ? [merge["reason"]?.stringValue ?? ""] : files).joined(separator: "\n")
    }

    /// The merge check, when its card says it: while it waits or runs, or with something to act on
    /// that the headline doesn't say. With the PR open, only one that failed.
    private static func cardMerge(_ next: Object) -> Object? {
        guard let merge = next["merge"]?.objectValue, conflictTip(next).isEmpty else { return nil }
        let state = merge["state"]?.stringValue ?? ""
        if next["status"]?.stringValue == "published" { return state == "failed" ? merge : nil }
        let unfinished = state == "unchecked" && !(merge["checked_at"]?.stringValue ?? "").isEmpty
        return unfinished || ["checking", "waiting", "conflict", "failed", "unknown"].contains(state) ? merge : nil
    }

    /// Whether a card has its next step's reason: not with the PR open, nor in
    /// the sidebar beside a button, nor where it only says "not on a PR yet" again.
    private func saysReason(_ next: Object, wide: Bool) -> Bool {
        let status = next["status"]?.stringValue ?? "", hasButton = !(next["label"]?.stringValue ?? "").isEmpty
        if (next["reason"]?.stringValue ?? "").isEmpty || status == "published" { return false }
        return !hasButton || (wide && status != "not_published")
    }

    /// The merge check's headline on a card, in one line, with the rest on hover.
    private func mergeHeadline(_ merge: Object, wide: Bool) -> NSView {
        let l = QueueUI.label(merge["headline"]?.stringValue ?? "", style: .secondary, wide: wide, weight: .medium,
                              color: QueueAgentLine.color(tone: merge["tone"]?.stringValue ?? ""),
                              wraps: merge["state"]?.stringValue != "conflict")
        l.toolTip = Self.mergeTip(merge)
        return l
    }

    /// The merge check's own button, never the filled one; none when the next step does the same.
    private func mergeButtons(_ step: Object, in root: String, wide: Bool) -> [NSView] {
        let unit = step["id"]?.stringValue ?? "", next = step["next"]?.objectValue ?? [:]
        let merge = next["merge"]?.objectValue ?? [:]
        let action = merge["action"]?.stringValue ?? "", label = merge["label"]?.stringValue ?? ""
        let nextAction = next["action"]?.stringValue ?? "", fixes = ["start_fix", "go_to_agent"]
        // A fix whose agent is open is the same one.
        guard action != nextAction, !(fixes.contains(action) && fixes.contains(nextAction)) else { return [] }
        switch action {
        case "check", "cancel":
            let b = queueButton(label, wide: wide) { [weak self] in self?.checkMerge(unit, merge, in: root) }
            b.isEnabled = !isWorking("queue_merge_check", unit)
            if action == "check" {
                b.toolTip = "Run the checks on the accepted commit and \(merge["target_branch"]?.stringValue ?? "") combined, "
                    + "in a checkout of their own. Moves no branch, and pushes and merges nothing."
            }
            return [b]
        case "refresh":
            return [refreshButton(unit, label, in: root, wide: wide)]
        case "start_fix":
            return [fixButton(unit, title: step["title"]?.stringValue ?? unit, in: root, wide: wide)]
        case "go_to_agent":
            guard let pane = UUID(uuidString: merge["pane"]?.stringValue ?? "") else { return [] }
            return [queueButton(label, wide: wide) { [weak self] in self?.delegate?.queuePanel(goToPane: pane) }]
        default:
            return []
        }
    }

    /// Starts the merge check, or stops the one that waits or runs. Nothing is pushed or merged.
    private func checkMerge(_ unit: String, _ merge: Object, in root: String) {
        let stops = merge["action"]?.stringValue == "cancel"
        var r: [String: Any] = ["action": "queue_merge_check", "id": unit]
        if stops { r["cancel"] = true }
        requestOnce(r, in: root) { [weak self] ok, res, error in
            guard let self else { return }
            if !ok {
                self.say(error, true)
            } else if !stops {
                self.say(res["started"]?.boolValue == false ? res["candidate"]?.objectValue?["headline"]?.stringValue ?? ""
                    : "Checking it with \(merge["target_branch"]?.stringValue ?? ""). Nothing is pushed or merged.", false)
            }
            self.rebuild()
        }
        rebuild()
    }

    // MARK: - The drawer's PR section

    /// Where the item's accepted work stands and why, what the merge check
    /// says, and their buttons. `filled`: its next step may be the filled one.
    private func prSection(_ step: Object, filled: Bool, wide: Bool) -> NSView {
        let unit = step["id"]?.stringValue ?? "", next = step["next"]?.objectValue ?? [:]
        let view = step["integration"]?.objectValue ?? [:], merge = next["merge"]?.objectValue ?? [:]
        func list(_ o: Object?, _ k: String) -> [Object] { (o?[k]?.arrayValue ?? []).compactMap(\.objectValue) }
        func get(_ o: Object?, _ k: String) -> String { o?[k]?.stringValue ?? "" }
        func say(_ text: String, _ color: NSColor = AppTheme.secondaryText) -> [NSView] {
            text.isEmpty ? [] : [QueueUI.label(text, style: .secondary, wide: wide, color: color)]
        }
        func link(_ text: String, _ url: String, _ color: NSColor) -> [NSView] {
            guard !text.isEmpty, let u = URL(string: url), !url.isEmpty else { return say(text, color) }
            return [QueueUI.pressable(text, style: .secondary, wide: wide, color: color) { [weak self] in self?.openURL(u) }]
        }

        let pr = next["pr"]?.objectValue, onto = get(next, "onto")
        let branch = pr == nil ? get(view["accepted"]?.objectValue, "branch") : get(pr, "branch")
        var top = link([get(pr, "label"), branch, onto.isEmpty ? "" : "onto \(onto)"].filter { !$0.isEmpty }.joined(separator: " · "),
                       get(pr, "url"), AppTheme.primaryText)
        top.append(fixLines(unit, next, wide: wide))
        top += say(get(next, "reason"))
        for r in list(next, "remains") {
            top += say("\u{2022} \(get(r, "line"))", get(r, "in") == "not_accepted" ? AppTheme.secondaryText : AppTheme.warning)
        }
        top += whyLines(unit, next, in: drawerRoot, whole: true, wide: wide)
        for beside in ["also", "update"] { top += say(get(next[beside]?.objectValue, "problem"), AppTheme.warning) }

        var ci: [NSView] = []
        for c in list(next["ci"]?.objectValue, "checks") {
            let color = ["fail": AppTheme.warning, "pass": AppTheme.primaryText][get(c, "state")] ?? AppTheme.secondaryText
            ci += link("\u{2022} \(get(c, "name")): \(get(c, "summary"))", get(c, "url"), color)
        }
        if !ci.isEmpty {
            ci.insert(QueueUI.label("GitHub checks", style: .secondary, wide: wide, weight: .medium, color: AppTheme.secondaryText), at: 0)
        }

        var tried: [NSView] = []
        if !get(merge, "headline").isEmpty, get(merge, "headline") != get(next, "headline") {
            tried.append(QueueUI.label(get(merge, "headline"), style: .body, wide: wide, weight: .medium,
                                       color: QueueAgentLine.color(tone: get(merge, "tone"))))
        }
        if let line = QueueMergeProgress(merge, wide: wide, now: model.now) { tried.append(line) }
        for f in list(merge, "files") { tried += say("\u{2022} \(get(f, "line"))", AppTheme.warning) }
        for c in list(merge, "checks") {
            tried += say("\u{2022} \(get(c, "name")): \(get(c, "reason").isEmpty ? get(c, "state") : get(c, "reason"))", AppTheme.warning)
        }
        tried += say(get(merge, "reason")) + say(get(merge, "note"))

        var end: [NSView] = []
        if !drawerReadOnly {
            // An update over someone else's push, to confirm.
            if previewing.contains(unit) { end += say("Checking what's on its pull request\u{2026}") }
            end += previewLines(unit, wide: wide)
            let buttons = stepButtons(step, in: drawerRoot, filled: filled, wide: wide) + updateButtons(step, in: drawerRoot, wide: wide)
                + mergeButtons(step, in: drawerRoot, wide: wide)
            if !buttons.isEmpty { end.append(QueueUI.buttons(buttons)) }
        }

        let groups = [top, ci, tried, end].filter { !$0.isEmpty }.map { views in
            let group = QueueUI.vstack(views, spacing: 4)
            for v in views { v.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true }
            return group
        }
        let body = QueueUI.vstack(groups, spacing: 10)
        for g in groups { g.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        return drawerSection(get(view, "kind") == "stack" ? "Stack PR · \(get(view, "title"))" : "PR", content: [body], wide: wide)
    }

    private func agentAtWork(_ unit: String, _ next: Object) -> Bool {
        QueueNext.agentAtWork(QueueNext.agentLine(next, live: model.fixAgent(unit)), next)
    }

    /// What the agent of a unit's fix is doing changed (nil: cortlandd went):
    /// its line changes in place, after a press that's on, unless the button
    /// and the colors are others too.
    private func fixChanged(_ unit: String?) {
        model.whenLetGo { [weak self] in
            guard let self else { return }
            let follows = self.shownFixes.filter { unit == nil || $0.unit == unit }.allSatisfy { shown in
                let live = self.model.fixAgent(shown.unit)
                return shown.line?.follow(live) ?? QueueNext.agentLine(shown.next, live: live).isEmpty
            }
            if !follows { self.rebuild() }
        }
    }

    /// What Preview update found for a unit, or why it failed.
    private func previewLines(_ unit: String, wide: Bool) -> [NSView] {
        var out: [NSView] = []
        if let p = pushPreview, p.stack == unit { out.append(QueueUI.label(p.note, style: .body, wide: wide)) }
        if let p = previewProblems[unit] {
            out.append(QueueUI.label(p, style: .secondary, wide: wide, color: AppTheme.warning))
        }
        return out
    }

    private func tryKey(_ unit: String, in root: String) -> String { "\(root)\n\(unit)" }

    /// Why a unit's button is off, and why the last try failed, unless `views`
    /// say it already. With its PR open, only a try that failed here, unless `whole`.
    private func whyLines(_ unit: String, _ next: Object, in root: String, beside views: [NSView] = [], whole: Bool = false,
                          wide: Bool) -> [NSView] {
        func get(_ k: String) -> String { next[k]?.stringValue ?? "" }
        let isOpen = !whole && get("status") == "published"
        let failed = get("action") == "publishing" ? nil : failedTries[tryKey(unit, in: root)]
        let problem = failed.map { "The last try failed: \($0.error)" } ?? (isOpen ? "" : get("problem"))
        let said = views.flatMap(Self.texts)
        func line(_ text: String, _ style: QueueTextStyle, _ color: NSColor) -> [NSView] {
            text.isEmpty || said.contains { $0.contains(text) } ? [] : [QueueUI.label(text, style: style, wide: wide, color: color)]
        }
        return line(isOpen ? "" : get("note"), .body, AppTheme.primaryText) + line(problem, .secondary, AppTheme.warning)
    }

    private static func texts(_ v: NSView) -> [String] {
        ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(texts)
    }

    private func previewButtons(_ preview: PushPreview, in root: String, filled: Bool, wide: Bool) -> [NSView] {
        [
            queueButton("Update PR", primary: filled, wide: wide) { [weak self] in
                self?.publish(["action": "queue_stack_pr", "id": preview.stack].merging(preview.expect) { $1 }, in: root)
            },
            queueButton("Cancel", wide: wide) { [weak self] in
                self?.pushPreview = nil
                self?.rebuild()
            },
        ]
    }

    private static func capital(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    /// A question's draft on its card: the newest reply, then who's asked now
    /// or closed without one.
    private func draftViews(_ d: QueueDraft, wide: Bool) -> [NSView] {
        var out: [NSView] = []
        if !d.text.isEmpty {
            let tone = AppTheme.accent
            var parts: [NSView] = [
                QueueUI.label("Drafted by \(d.author): edit it, then send", style: .heading, wide: wide, color: tone),
                QueueUI.label(d.text, style: .body, wide: wide),
            ]
            if !d.why.isEmpty {
                parts.append(QueueUI.label("Why: \(d.why)", style: .secondary, wide: wide, color: AppTheme.secondaryText))
            }
            out.append(makeFullWidth(QueueUI.callout(QueueUI.vstack(parts, spacing: 4), tone: tone)))
        } else if !d.yours.isEmpty {
            out.append(QueueUI.label("\(Self.capital(d.author)) says it's yours to decide: \(d.yours)", style: .body, wide: wide))
        }
        if d.isAsking {
            out.append(QueueUI.label("Asked \(d.asked) to draft an answer", style: .secondary, wide: wide, weight: .medium,
                                     color: QueueDotView.color(role: "running")))
        } else if d.isGone {
            out.append(QueueUI.label("\(Self.capital(d.asked))'s pane closed with no draft", style: .secondary, wide: wide,
                                     color: AppTheme.warning))
        }
        return out
    }

    /// The buttons of accepted work's next step itself, on its card and in its drawer.
    private func stepButtons(_ c: Object, in root: String, filled: Bool = true, wide: Bool) -> [NSView] {
        let id = c["id"]?.stringValue ?? ""
        var out: [NSView] = []
        let next = c["next"]?.objectValue ?? [:]
        let ready = c["ready"]?.objectValue ?? [:]
        let action = next["action"]?.stringValue ?? "open_pr"
        let label = next["label"]?.stringValue ?? ""
        let preview = pushPreview?.stack == id ? pushPreview : nil
        switch action {
        case _ where preview != nil:
            if let preview { out += previewButtons(preview, in: root, filled: filled, wide: wide) }
        case "open_pr", "push_to_pr", "preview_push":
            let b = queueButton(label.isEmpty ? "Open PR" : label, primary: filled, wide: wide) { [weak self] in
                var expect: [String: String] = [:]
                if let e = next["expect_commit"]?.stringValue ?? ready["commit"]?.stringValue { expect["expect_commit"] = e }
                if let e = next["expect_base"]?.stringValue ?? ready["base"]?.stringValue { expect["expect_base"] = e }
                if action == "preview_push" { self?.previewPush(id, expect: expect, in: root); return }
                self?.publish(["action": "queue_stack_pr", "id": id].merging(expect) { $1 }, in: root)
            }
            b.isEnabled = (next.isEmpty || next["enabled"]?.boolValue != false) && !previewing.contains(id)
            out.append(b)
        case "start_fix":
            let title = c["title"]?.stringValue ?? id
            let b = fixButton(id, title: title, primary: filled, in: root, wide: wide)
            if next["enabled"]?.boolValue == false { b.isEnabled = false }
            out.append(b)
            if let also = next["also"]?.objectValue, also["action"]?.stringValue == "rerun_ci" {
                let r = queueButton("Re-run CI", wide: wide) { [weak self] in self?.act("queue_rerun_ci", id, in: root) }
                r.isEnabled = also["enabled"]?.boolValue != false
                out.append(r)
            }
        case "go_to_agent":
            if let uuid = UUID(uuidString: next["pane"]?.stringValue ?? "") {
                out.append(queueButton("Go to agent", primary: filled && !agentAtWork(id, next), wide: wide) { [weak self] in
                    self?.delegate?.queuePanel(goToPane: uuid)
                })
            }
        case "rerun_ci":
            let b = queueButton("Re-run CI", primary: filled, wide: wide) { [weak self] in self?.act("queue_rerun_ci", id, in: root) }
            b.isEnabled = next["enabled"]?.boolValue != false
            out.append(b)
        case "refresh":
            out.append(refreshButton(id, label, primary: filled, in: root, wide: wide))
        case "publishing":
            let b = queueButton(label, primary: filled, wide: wide) {}
            b.isEnabled = false
            out.append(b)
        default:
            break
        }
        return out
    }

    /// Update branch, beside the next step, when GitHub can take the PR's base in.
    private func updateButtons(_ c: Object, in root: String, wide: Bool) -> [NSView] {
        guard let o = c["next"]?.objectValue?["update"]?.objectValue else { return [] }
        let id = c["id"]?.stringValue ?? ""
        let b = queueButton(o["label"]?.stringValue ?? "Update branch", wide: wide) { [weak self] in
            self?.act("queue_update_branch", id, in: root)
        }
        b.isEnabled = o["enabled"]?.boolValue != false
        return [b]
    }

    private func fixButton(_ id: String, title: String, primary: Bool = false, in root: String, wide: Bool) -> QueueActionButton {
        let b = queueButton("Fix with an agent", primary: primary, wide: wide) { [weak self] in self?.startFix(id, title: title, in: root) }
        b.isEnabled = !startingFix.contains(id)
        return b
    }

    private func refreshButton(_ id: String, _ label: String, primary: Bool = false, in root: String, wide: Bool) -> QueueActionButton {
        let asking = checkingPr.contains(id)
        let b = queueButton(asking ? "Checking\u{2026}" : label, primary: primary, wide: wide) { [weak self] in self?.refreshPr(id, in: root) }
        b.isEnabled = !asking
        return b
    }

    /// The card's buttons, by its role (docs/queue.md's list by state).
    func needsActions(_ c: Object, wide: Bool = false) -> [NSView] {
        let id = c["id"]?.stringValue ?? ""
        if c["kind"]?.stringValue == "Unsent" {
            guard let pane = c["unsent_pane"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return [] }
            return [queueButton("Go to pane", wide: wide) { [weak self] in self?.delegate?.queuePanel(goToPane: pane) }]
        }
        switch c["role"]?.stringValue ?? "" {
        case "stack_ready":
            var out = stepButtons(c, in: model.root, wide: wide)
            let next = c["next"]?.objectValue ?? [:]
            let ready = c["ready"]?.objectValue ?? [:]
            let update = updateButtons(c, in: model.root, wide: wide)
            let onlyView = out.isEmpty
            if !onlyView { out += update }
            if let url = next["view_url"]?.stringValue, let u = URL(string: url) {
                // The next step when its PR is open and nothing else is to do.
                out.append(queueButton("View PR", primary: onlyView, wide: wide) { [weak self] in self?.openURL(u) })
            }
            if onlyView { out += update }
            if Self.cardMerge(next) != nil { out += mergeButtons(c, in: model.root, wide: wide) }
            if let branch = ready["branch"]?.stringValue, !branch.isEmpty {
                out.append(queueButton("Copy branch", wide: wide) { [weak self] in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(branch, forType: .string)
                    self?.say("Copied \(branch)", false)
                })
            }
            out.append(queueButton("Open diff", wide: wide) { [weak self] in self?.stackDiff(id) })
            out.append(queueButton("Dismiss", wide: wide) { [weak self] in self?.act("queue_stack_dismiss", id) })
            return out
        case "review":
            var out: [NSView] = []
            let main = mainReviewButton(c)
            if timedOut(c), canResume(c) { out.append(resumeButton(c, primary: true, wide: wide)) }
            let recheck = Self.checksNext(c) == "recheck"
                ? [queueButton("Recheck", primary: main == .recheck, wide: wide) { [weak self] in self?.recheck(id) }] : []
            if main == .recheck { out += recheck }
            // Update is only in the drawer.
            out.append(queueButton("Accept", primary: main == .accept || main == .update, wide: wide) { [weak self] in
                self?.act("queue_accept", id)
            })
            let send = queueButton("Send back\u{2026}", primary: main == .sendBack, wide: wide) { [weak self] in self?.sendBack(id) }
            send.isEnabled = sendingBack == nil
            out.append(send)
            if main != .recheck { out += recheck }
            if let wt = c["worktree"]?.stringValue, !wt.isEmpty {
                let base = c["base"]?.stringValue ?? ""
                out.append(queueButton("Open diff", wide: wide) { [weak self] in self?.delegate?.queuePanel(openDiff: wt, base: base) })
            }
            return out
        case "blocked":
            var out: [NSView] = []
            if waitsAtPrompt(c) {
                out.append(queueButton("Open", primary: true, wide: wide) { [weak self] in self?.openItem(id) })
            } else if let pane = c["pane"]?.stringValue, UUID(uuidString: pane) != nil {
                let draft = QueueDraft(c["draft"]?.objectValue)
                let another = draft.hasReply
                // With a reply from the lead, the answer is a click away.
                let hasLeadReply = QueueLeadAdvice(c["lead_advice"]?.objectValue)?.reply != nil
                // An agent's draft on the card is what the box opens with, not the lead's reply.
                let opensLeadReply = hasLeadReply && draft.shown == nil
                out.append(queueButton(opensLeadReply ? "Review the lead's answer\u{2026}" : "Answer\u{2026}", primary: true, wide: wide) { [weak self] in
                    self?.answer(id, pane: pane)
                })
                if !draft.isAsking && (another || !hasLeadReply) {
                    out.append(queueButton(another ? "Get a second opinion" : "Ask an agent", wide: wide) { [weak self] in
                        self?.askAgent(id, another: another)
                    })
                }
                out.append(queueButton("Open", wide: wide) { [weak self] in self?.openItem(id) })
            }
            if canResume(c) { out.append(resumeButton(c, primary: out.isEmpty, wide: wide)) }
            out.append(queueButton("Retry", primary: out.isEmpty, wide: wide) { [weak self] in self?.act("queue_retry", id) })
            return out
        case "stale":
            return [queueButton("Retry", primary: true, wide: wide) { [weak self] in self?.act("queue_retry", id) }]
        default:
            return []
        }
    }

    /// Its worker was stopped at the queue's time limit.
    private func timedOut(_ it: Object) -> Bool { !(it["timed_out"]?.stringValue ?? "").isEmpty }

    /// Its worker's session ended and cortlandd can carry it on: Resume. A live
    /// worker is answered instead.
    private func canResume(_ it: Object) -> Bool {
        it["resumable"]?.boolValue == true && ["review", "blocked"].contains(it["state"]?.stringValue ?? "")
            && ((it["pane"]?.stringValue ?? "").isEmpty || timedOut(it))
    }

    /// Resume is the drawer's filled button: after a time limit, or with no pane to answer in.
    private func resumeIsMain(_ it: Object) -> Bool {
        canResume(it) && (timedOut(it) || it["state"]?.stringValue == "blocked")
    }

    private func resumeTip(_ it: Object) -> String {
        timedOut(it) ? "Stopped at its time limit: carry on in its own conversation, worktree and sandbox, with a new limit"
            : "Its worker's session ended: start it again in its own conversation, worktree and sandbox"
    }

    private func resumeButton(_ c: Object, primary: Bool, wide: Bool) -> QueueActionButton {
        let id = c["id"]?.stringValue ?? ""
        let b = queueButton("Resume", primary: primary, wide: wide) { [weak self] in self?.resume(id) }
        b.toolTip = resumeTip(c)
        return b
    }

    /// The filled button of an item in review. One that timed out and can't be
    /// resumed has the same as one that didn't time out.
    private func mainReviewButton(_ it: Object) -> Queue.ReviewButton? {
        Queue.mainReviewButton(canResume(it) ? it : it.filter { $0.key != "timed_out" })
    }

    /// Its worker is at an approval or a menu in its pane, which takes a key, not a typed answer.
    private func waitsAtPrompt(_ it: Object) -> Bool {
        it["role"]?.stringValue == "blocked" && it["blocked_kind"]?.stringValue == "prompt"
            && UUID(uuidString: it["pane"]?.stringValue ?? "") != nil
    }

    /// The one next step for an item's checks, as cortlandd says it.
    private static func checksNext(_ it: Object) -> String {
        it["checks_explain"]?.objectValue?["next"]?.objectValue?["action"]?.stringValue ?? ""
    }

    // MARK: - Tracks and stations

    /// Wide two-column metro-line track view (Linux screenshot layout).
    private func wideTrackView(_ t: Object, in lane: QueueDragLane) -> NSView {
        let sid = t["stack"]?.stringValue ?? ""
        let title = t["title"]?.stringValue ?? sid
        let done = t["done"]?.intValue ?? 0, total = t["total"]?.intValue ?? 0
        var subParts = [sid, "\(done) of \(total) phases done"]
        let fixes = t["fixes_total"]?.intValue ?? 0
        if fixes > 0 { subParts.append("\(t["fixes_done"]?.intValue ?? 0) of \(fixes) fixes done") }
        let worker = t["worker"]?.stringValue ?? ""
        if !worker.isEmpty { subParts.append(shortCommand(worker)) }

        let progress = QueueProgressBar(progress: t["progress"]?.doubleValue ?? 0,
                                        trackColor: isPanel ? AppTheme.border : AppTheme.border.withAlphaComponent(0.6))
        let name = QueueUI.label(title, style: .title, wide: true, weight: .semibold, wraps: true)
        let sub = QueueUI.label(subParts.joined(separator: " · "), style: .secondary, wide: true, color: AppTheme.secondaryText, wraps: true)
        // A drag moves the track, rather than select its text.
        for l in [name, sub] { l.isSelectable = false }
        var leftItems: [NSView] = [name, sub, progress]
        let lead = leadView(t["lead_pane"]?.objectValue, of: sid, isStack: true, wide: true)
        if let lead { leftItems.insert(lead, at: 2) }
        let stations = (t["stations"]?.arrayValue ?? []).compactMap(\.objectValue)
        let hasDraft = stations.contains { $0["state"]?.stringValue == "draft" }
        var leftButtons: [NSView] = []
        if hasDraft {
            leftButtons.append(readyButton("Mark track ready", sid, state: "draft", wide: true))
        }
        if !leftButtons.isEmpty {
            leftItems.append(QueueUI.buttons(leftButtons))
        }
        let leftCol = QueueUI.vstack(leftItems, spacing: 6)
        progress.widthAnchor.constraint(equalTo: leftCol.widthAnchor).isActive = true
        lead?.widthAnchor.constraint(equalTo: leftCol.widthAnchor).isActive = true

        let phases = stations.enumerated().map { idx, s in metroStation(s, showConnector: idx < stations.count - 1) }
        return QueueDragRow(QueuePanel.stackKey(sid), wideRow(leftCol, stations: phases), handles: [leftCol] + phases.map(\.rail),
                            speaks: name, in: lane)
    }

    /// The loose items in the full tab, laid out as a track's row: no
    /// connectors or progress bar, since they have no order.
    private func wideLooseView(_ loose: [Object], in lane: QueueDragLane) -> NSView {
        let items = loose.flatMap { [$0] + ($0["fixes"]?.arrayValue ?? []).compactMap(\.objectValue) }
        let open = items.filter { !["done", "dropped"].contains($0["state"]?.stringValue ?? "") }.count
        let title = QueueUI.label("Loose items", style: .title, wide: true, weight: .semibold, wraps: true)
        title.toolTip = "Items in no stack."
        let leftCol = QueueUI.vstack([
            title,
            QueueUI.label("\(open) open", style: .secondary, wide: true, color: AppTheme.secondaryText, wraps: true),
        ], spacing: 6)
        return wideRow(leftCol, stations: loose.map {
            let station = metroStation($0, showConnector: false)
            return QueueDragRow(QueuePanel.looseKey($0["id"]?.stringValue ?? ""), station, speaks: station.titleField, in: lane)
        })
    }

    /// A phase or loose item in the full tab, with its button and fixes under it.
    private func metroStation(_ s: Object, showConnector: Bool) -> QueueMetroStationView {
        let id = s["id"]?.stringValue ?? ""
        let fixTuples = (s["fixes"]?.arrayValue ?? []).compactMap(\.objectValue).map { f in
            let fid = f["id"]?.stringValue ?? ""
            return (
                id: fid,
                dot: f["dot"]?.stringValue ?? "ring",
                role: f["role"]?.stringValue ?? "",
                label: f["label"]?.stringValue ?? fid,
                status: Self.stationStatus(f),
                depth: f["depth"]?.intValue ?? 1,
                onClick: { [weak self] in self?.openDrawer(fid) } as (() -> Void)?
            )
        }
        let station = QueueMetroStationView(
            dot: s["dot"]?.stringValue ?? "ring",
            role: s["role"]?.stringValue ?? "",
            label: s["label"]?.stringValue ?? id,
            status: Self.stationStatus(s),
            showConnector: showConnector,
            connectorDone: s["role"]?.stringValue == "done",
            fixes: fixTuples,
            actionButton: stationButton(s, wide: true),
            wide: true,
            lineColor: lineColor,
            onClick: { [weak self] in self?.openDrawer(id) }
        )
        station.onDoubleClick = { [weak self] in self?.openItem(id) }
        station.identifier = NSUserInterfaceItemIdentifier("queueStation-\(id)")
        return station
    }

    /// The line under a station's label: its id, its PR if any, then its status. The status comes last, as the line can be cut.
    /// `brief`: of its step only what it is, without the times, where there's little room.
    private static func stationStatus(_ s: Object, brief: Bool = false) -> String {
        let status = (brief ? s["brief"]?.stringValue : nil) ?? s["status"]?.stringValue ?? ""
        return [s["id"]?.stringValue ?? "", s["pr_label"]?.stringValue ?? "", s["timing"]?.stringValue ?? status]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "Mark ready" or "Move to draft", when the item's state allows one.
    private func stationButton(_ s: Object, wide: Bool) -> NSView? {
        let id = s["id"]?.stringValue ?? ""
        if s["state"]?.stringValue == "draft" {
            return readyButton("Mark ready", id, state: "draft", wide: wide)
        }
        if s["state"]?.stringValue == "ready" && s["unready"]?.boolValue == true {
            return readyButton("Move to draft", id, state: "ready", wide: wide)
        }
        return nil
    }

    /// The full tab's row: a title column, and stations wrapping beside it.
    private func wideRow(_ leftCol: NSView, stations stationViews: [NSView]) -> NSView {
        leftCol.translatesAutoresizingMaskIntoConstraints = false
        let rightFlow = QueueFlowView(views: stationViews, hSpacing: 14, vSpacing: 16, fixedItemWidth: SidebarText.size(190))

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(leftCol)
        row.addSubview(rightFlow)
        let leftWidth = leftCol.widthAnchor.constraint(equalToConstant: SidebarText.size(210))
        leftWidth.priority = .init(490)  // gives way to the window's width
        NSLayoutConstraint.activate([
            leftCol.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            leftCol.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            leftWidth,
            leftCol.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -4),

            rightFlow.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            rightFlow.leadingAnchor.constraint(equalTo: leftCol.trailingAnchor, constant: 20),
            rightFlow.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            rightFlow.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -4),
        ])
        return row
    }

    /// Compact narrow-sidebar track view: collapsed by default (▸ title,
    /// connected mini-dots, done/total, and Mark ready) so the
    /// sidebar stays scannable, expanding phase rows on click.
    private func trackView(_ t: Object, in lane: QueueDragLane) -> NSView {
        let sid = t["stack"]?.stringValue ?? ""
        let title = t["title"]?.stringValue ?? sid
        let done = t["done"]?.intValue ?? 0, total = t["total"]?.intValue ?? 0
        var count = "\(sid) · \(done)/\(total)"
        let fixes = t["fixes_total"]?.intValue ?? 0
        if fixes > 0 { count += " · \(t["fixes_done"]?.intValue ?? 0)/\(fixes) fixes" }
        let expanded = expandedTracks.contains(sid)
        let stations = (t["stations"]?.arrayValue ?? []).compactMap(\.objectValue)
        let hasDraft = stations.contains { $0["state"]?.stringValue == "draft" }

        let titleText = "\(expanded ? "\u{25BE}" : "\u{25B8}") \(title)"
        let toggle = QueueActionButton(titleText) { [weak self] in
            guard let self else { return }
            if self.expandedTracks.contains(sid) { self.expandedTracks.remove(sid) } else { self.expandedTracks.insert(sid) }
            self.rebuild()
        }
        toggle.isBordered = false
        toggle.alignment = .left
        toggle.attributedTitle = NSAttributedString(string: titleText, attributes: [
            .font: QueueTextStyle.title.font(wide: false, weight: .semibold),
            .foregroundColor: AppTheme.primaryText,
        ])
        toggle.lineBreakMode = .byTruncatingTail
        toggle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var dotItems: [NSView] = []
        var rows: [NSView] = []
        for (idx, s) in stations.enumerated() {
            let sid2 = s["id"]?.stringValue ?? ""
            let dot = QueueDotView(dot: s["dot"]?.stringValue ?? "ring", role: s["role"]?.stringValue ?? "", size: 9)
            dot.toolTip = "\(s["label"]?.stringValue ?? "") · \(sid2) · \(s["status"]?.stringValue ?? "")"
            dot.setAccessibilityLabel(dot.toolTip)
            dot.onClick = { [weak self] in self?.openDrawer(sid2) }
            dotItems.append(dot)
            if idx < stations.count - 1 {
                let seg = NSView()
                seg.wantsLayer = true
                seg.layer?.backgroundColor = (s["role"]?.stringValue == "done" ? AppTheme.success.withAlphaComponent(0.65) : lineColor).cgColor
                seg.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    seg.widthAnchor.constraint(equalToConstant: 8),
                    seg.heightAnchor.constraint(equalToConstant: 1.5),
                ])
                dotItems.append(seg)
            }
            if expanded {
                rows.append(stationWithFixes(s).row)
            }
        }
        let dotRow = QueueUI.hstack(dotItems, spacing: 2)
        dotRow.identifier = NSUserInterfaceItemIdentifier("queueTrackDots-\(sid)")

        let metaRow = QueueUI.hstack([
            dotRow,
            QueueUI.label(count, style: .secondary, wide: false, color: AppTheme.secondaryText, wraps: false),
        ], spacing: 6)
        var trackButtons: [NSView] = []
        if hasDraft {
            trackButtons.append(readyButton("Mark ready", sid, state: "draft", wide: false))
        }
        // The whole line drags the track, also beside its text.
        let head = QueueUI.vstack([toggle, metaRow], spacing: 5)
        var items: [NSView] = [head]
        if !trackButtons.isEmpty { items.append(QueueUI.buttons(trackButtons)) }
        let lead = expanded ? leadView(t["lead_pane"]?.objectValue, of: sid, isStack: true, wide: false) : nil
        if let lead { items.append(lead) }
        items.append(contentsOf: rows)
        let track = QueueUI.vstack(items, spacing: 5)
        for v in [head, lead].compactMap({ $0 }) { v.widthAnchor.constraint(equalTo: track.widthAnchor).isActive = true }
        return QueueDragRow(QueuePanel.stackKey(sid), track, handles: [head], button: toggle, speaks: toggle, in: lane)
    }

    /// Who leads a stack, or the drawer's item (queue_list's and queue_show's
    /// lead_pane): its pane and state, how far a new one is, or that questions
    /// come to you, with New lead (Change lead… from a cortlandd without it).
    /// nil for no lead. As wide as the caller makes it. A
    /// `finished` item has no more questions and its lead can't change.
    private func leadView(_ lead: Object?, of id: String, isStack: Bool, inDrawer: Bool = false, finished: Bool = false,
                          wide: Bool) -> NSView? {
        guard let lead, let pane = lead["pane"]?.stringValue, let uuid = UUID(uuidString: pane) else { return nil }
        let open = lead["open"]?.boolValue == true
        let starting = lead["starting"]?.objectValue ?? (newLeads[pane] == "" ? [:] : nil)
        if let starting, !finished {
            let reading = starting["step"]?.stringValue == "reading"
            return QueueNewLeadLine(starting, pane: reading ? uuid : nil, name: lead["label"]?.stringValue ?? pane, wide: wide,
                                    now: model.now, state: paneState) { [weak self] in
                self?.delegate?.queuePanel(goToPane: uuid)
            }
        }
        if open, lead["agent"]?.boolValue == true {
            let line = QueueLeadLine(pane: uuid, label: lead["label"]?.stringValue ?? pane, wide: wide, state: paneState) { [weak self] in
                self?.delegate?.queuePanel(goToPane: uuid)
            }
            let row = QueueUI.vstack([line])
            line.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor).isActive = true
            return row
        }
        let what = open ? "No agent in the lead's pane" : "Lead closed"
        if finished { return QueueUI.label(what, style: .secondary, wide: wide, color: AppTheme.secondaryText) }
        let root = inDrawer ? drawerRoot : model.root
        let anchor = NSUserInterfaceItemIdentifier("queueChangeLead-\(inDrawer ? "drawer-" : "")\(id)")
        let starts = lead["new_lead"]?.boolValue == true
        let change = queueButton(starts ? "New lead" : "Change lead\u{2026}", wide: wide) { [weak self] in
            if starts { self?.newLead(id, for: pane, in: root); return }
            self?.withLeadMenu(id, in: root, isStack: isStack, lead: pane, while: { true }) { menu in
                guard let self, let menu else { return }
                let host = inDrawer ? self.view : self.parts.section ?? self.view
                host.layoutSubtreeIfNeeded()
                if let button = Self.find(anchor, in: host) { self.popUp(menu, button) }
            }
        }
        change.identifier = anchor
        if starts { change.toolTip = "Starts an agent that reads the original discussion and these items, then leads them" }
        let problem = newLeads[pane].map { "Couldn't start a new lead: \($0)" }
        return QueueTextWithButton(
            QueueUI.label(problem ?? "\(what) \u{B7} questions come to you", style: .secondary, wide: wide, color: AppTheme.warning),
            button: change)
    }

    private func trackLegend(wide: Bool) -> NSView {
        let items: [(String, String, String)] = [
            ("filled", "done", "done"),
            ("halo", "review", "review"),
            ("halo", "blocked", "blocked"),
            ("filled", "running", "running"),
            ("ring", "waiting", "ready / waiting"),
            ("dashed", "draft", "draft"),
        ]
        var chips: [NSView] = items.map { dot, role, name in
            QueueUI.hstack([
                QueueDotView(dot: dot, role: role, size: wide ? 9 : 8),
                QueueUI.label(name, style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false),
            ], spacing: 5)
        }
        let corner = QueueFixLinesView(QueueFixLines(depth: 1), x0: 1, step: 12, dot: nil)
        corner.widthAnchor.constraint(equalToConstant: 13).isActive = true
        corner.heightAnchor.constraint(equalToConstant: 12).isActive = true
        chips.append(QueueUI.hstack([
            corner, QueueUI.label("fix", style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false),
        ], spacing: 5))
        return QueueFlowView(views: chips, hSpacing: 14, vSpacing: 6)
    }

    /// The sidebar's row for a phase or loose item, with its fixes on dashed lines under it,
    /// and its title.
    private func stationWithFixes(_ s: Object) -> (row: NSView, title: NSView) {
        let fixes = (s["fixes"]?.arrayValue ?? []).compactMap(\.objectValue)
        let (first, title) = stationRow(s)
        if fixes.isEmpty { return (first, title) }
        let lines = QueueFixLines.rows(fixes.map { $0["depth"]?.intValue ?? 1 })
        // No space between the rows, so their lines meet.
        return (QueueUI.vstack([first] + zip(fixes, lines).map { stationRow($0, lines: $1).row }, spacing: 0), title)
    }

    private func stationRow(_ s: Object, lines: QueueFixLines? = nil) -> (row: NSView, title: NSView) {
        let id = s["id"]?.stringValue ?? ""
        let dotSize: CGFloat = lines == nil ? 10 : 8
        let dot = QueueDotView(dot: s["dot"]?.stringValue ?? "ring", role: s["role"]?.stringValue ?? "", size: dotSize)
        let status = QueueUI.label(Self.stationStatus(s, brief: true), style: .secondary, color: AppTheme.secondaryText, wraps: false)
        if s["brief"] != nil { status.toolTip = Self.stationStatus(s) }
        let title = QueueUI.label(s["label"]?.stringValue ?? id, style: .body, wraps: false)
        let text = QueueUI.vstack([title, status], spacing: 1)
        let line = QueueUI.hstack([dot, text], spacing: 6)
        var parts: [NSView] = [line]
        if let button = stationButton(s, wide: false) {
            // On its own line under the status, in line with the text.
            let buttonLine = QueueUI.hstack([button])
            buttonLine.edgeInsets = NSEdgeInsets(top: 0, left: SidebarText.size(dotSize) + line.spacing, bottom: 0, right: 0)
            parts.append(buttonLine)
        }
        let row = QueueClickRow(views: parts)
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = 5
        if let lines { row.addFixLines(lines, dot: dot, dotSize: dotSize, x0: 5, step: 14) }
        row.onClick = { [weak self] in self?.openDrawer(id) }
        row.onDoubleClick = { [weak self] in self?.openItem(id) }
        row.identifier = NSUserInterfaceItemIdentifier("queueStation-\(id)")
        return (row, title)
    }

    private func pastRow(_ run: Object, wide: Bool) -> NSView {
        let finished = String((run["finished"]?.stringValue ?? "").prefix(10))
        var line = run["title"]?.stringValue ?? ""
        if run["kind"]?.stringValue == "stack" {
            line += " · \(run["stack"]?.stringValue ?? "") · \(run["done"]?.intValue ?? 0) done"
            let dropped = run["dropped"]?.intValue ?? 0
            if dropped > 0 { line += ", \(dropped) dropped" }
        }
        if !finished.isEmpty { line += " · \(finished)" }
        if !repoLabel.isEmpty { line = "\(repoLabel) · \(line)" }
        var views: [NSView] = [QueueUI.label(line, style: .body, wide: wide, wraps: false)]
        for s in (run["stations"]?.arrayValue ?? []).compactMap(\.objectValue) {
            let id = s["id"]?.stringValue ?? ""
            let labelText = "\(s["label"]?.stringValue ?? id) · \(Self.stationStatus(s))"
            let b = QueueActionButton(labelText) { [weak self] in
                self?.openDrawer(id, readOnly: true)
            }
            b.isBordered = false
            b.alignment = .left
            b.attributedTitle = NSAttributedString(string: labelText, attributes: [
                .font: QueueTextStyle.secondary.font(wide: wide),
                .foregroundColor: AppTheme.secondaryText,
            ])
            views.append(b)
        }
        return QueueUI.vstack(views, spacing: 2)
    }

    func togglePast() { showPast(!pastOpen) }

    func showPast(_ open: Bool) {
        guard open != pastOpen else { return }
        pastOpen = open
        rebuild()
    }

    // MARK: - The drawer (pinned header bar + scrollable body)

    /// Opens an item's drawer: what the list has at once, queue_show's whole
    /// record once it's back. `readOnly`: from Past runs, no actions.
    func openDrawer(_ id: String, readOnly: Bool = false, toAnswer: Bool = false) {
        guard !id.isEmpty else { return }
        drawerWaiting = nil
        // The same click again, with its read still out.
        if let o = drawerOpening, o.root == model.root, o.id == id, o.readOnly == readOnly,
           o.toAnswer == toAnswer { return }
        if drawerId != id || drawerRoot != model.root {
            backgroundShownFor = nil
            openParts = []
            disarmDrawersDrop()
        }
        if drawerId != id || drawerReadOnly != readOnly || !drawerLoaded {
            drawerItem = model.itemsById[id]
            drawerLoaded = false
        }
        drawerId = id
        drawerReadOnly = readOnly
        drawerRoot = model.root
        drawerGoesToAnswer = toAnswer
        drawerReadShown = drawerReads
        drawerOpening = DrawerOpening(root: drawerRoot, id: id, readOnly: readOnly, toAnswer: toAnswer,
                                      read: drawerReads + 1)
        onDrawerOpened?()
        rebuild()
        readDrawer()
    }

    /// Opens the drawer of an item of `root`'s queue, or of a stack's or accepted
    /// work's last phase, once the panel has that queue as it is now. One that
    /// turns out to be another's opens nothing.
    func openDrawerOnceLoaded(_ id: String, root: String) {
        drawerWaiting = (id, root)
        onDrawerOpened?()
        model.whenRead { [weak self] in self?.openWaitingDrawer() }
    }

    private func openWaitingDrawer() {
        guard let waiting = drawerWaiting else { return }
        drawerWaiting = nil
        onWork?()
        guard model.shows(waiting.root) else { return }
        guard let item = drawerTarget(waiting.id) else { return say("That isn't open any more.", true) }
        openDrawer(item)
    }

    /// Reads the drawer's item again. A reply for another item, or older than
    /// what's shown, is dropped.
    private func readDrawer(then done: (() -> Void)? = nil) {
        guard let id = drawerId else {
            done?()
            return
        }
        drawerReads += 1
        let mine = drawerReads
        model.show(id, in: drawerRoot) { [weak self] item, _ in
            if self?.drawerOpening?.read == mine { self?.drawerOpening = nil }
            self?.model.whenLetGo {
                self?.showDrawerRead(id, item, read: mine)
                done?()
            }
        }
    }

    private func showDrawerRead(_ id: String, _ item: Object?, read: Int) {
        guard drawerId == id, read > drawerReadShown, let item else { return }
        drawerReadShown = read
        drawerItem = item
        drawerLoaded = true
        viewer?.update(Self.viewerPictures(item))
        if waitsOnAnswer(item) {
            boxes.box(root: drawerRoot, id: id)
                .sync(question: item["question_at"]?.stringValue ?? "", offers: answerOffers(item))
        }
        settleTries()
        rebuild()
    }

    /// What a worker is doing changed (nil: cortlandd went, so nobody knows):
    /// its line in the drawer changes in place, after a press that's on.
    private func doingChanged(_ id: String?) {
        if id == nil, let timeline = drawerItem?["timeline"] { drawerItem?["timeline"] = Self.withoutDoing(timeline) }
        guard let shown = drawerId, id == nil || id == shown else { return }
        model.whenLetGo { [weak self] in
            guard let self, self.drawerId == shown else { return }
            self.drawerSteps?.say(self.model.doing(shown) ?? [:], at: self.model.now())
        }
    }

    private static func withoutDoing(_ timeline: JSONValue) -> JSONValue {
        guard var t = timeline.objectValue, let steps = t["steps"]?.arrayValue else { return timeline }
        t["steps"] = .array(steps.map { step in
            guard var s = step.objectValue else { return step }
            s["doing"] = nil
            return .object(s)
        })
        return .object(t)
    }

    @objc private func refusalsChanged(_ note: Notification) {
        guard let pane = note.object as? UUID, drawerItem?["pane"]?.stringValue == pane.uuidString.lowercased() else { return }
        readDrawer()
    }

    func closeDrawer() {
        drawerId = nil
        drawerWaiting = nil
        drawerOpening = nil
        drawerGoesToAnswer = false
        backgroundShownFor = nil
        openParts = []
        drawerBuiltFor = nil
        drawerItem = nil
        drawerLoaded = false
        unsentLook = nil
        disarmDrawersDrop()
        rebuild()
        onWork?()
    }

    /// The item that shows `id`: itself, the last phase of accepted work, or for a stack with a PR that's still at work the phase or
    /// fix it's at. nil when it isn't in the queue any more.
    private func drawerTarget(_ id: String) -> String? {
        if model.itemsById[id] != nil { return id }
        if let card = (model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue).first(where: { $0["id"]?.stringValue == id }) {
            return needsCardTargetId(card)
        }
        let track = (model.view["tracks"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["stack"]?.stringValue == id }
        guard let phases = track?["stations"]?.arrayValue?.compactMap(\.objectValue) else { return nil }
        let fixes = phases.flatMap { ($0["fixes"]?.arrayValue ?? []).compactMap(\.objectValue) }
        func yours(_ s: Object) -> Bool { ["review", "blocked", "stale"].contains(s["role"]?.stringValue ?? "") }
        func open(_ s: Object) -> Bool { s["role"]?.stringValue != "done" }
        let at = phases.first(where: yours) ?? fixes.first(where: yours) ?? phases.first(where: open) ?? fixes.first(where: open) ?? phases.first
        return at?["id"]?.stringValue
    }

    /// The unit (a stack, or a loose item) whose PR the drawer's item is on; empty with no drawer.
    private var drawerUnit: String {
        guard let id = drawerId, !drawerReadOnly else { return "" }
        if let unit = drawerItem?["integration"]?.objectValue?["unit"]?.stringValue, !unit.isEmpty { return unit }
        if let stack = drawerItem?["stack"]?.stringValue, !stack.isEmpty { return stack }
        let card = (model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
            .first { $0["role"]?.stringValue == "stack_ready" && needsCardTargetId($0) == id }
        return card?["id"]?.stringValue ?? id
    }

    /// What the drawer's PR section shows: its unit's step, the same as its
    /// card's; nil when queue_show gives the item no integration.
    private func drawerStep() -> Object? {
        unitStep(drawerItem?["integration"]?.objectValue?["unit"]?.stringValue ?? "")
    }

    /// A unit's card, or with none, as a phase or a fix is still open, what
    /// queue_show has of it for the drawer.
    private func unitStep(_ unit: String) -> Object? {
        guard !unit.isEmpty else { return nil }
        let view = drawerItem?["integration"]?.objectValue ?? [:], isDrawers = view["unit"]?.stringValue == unit
        // The drawer can still be open on another repository's item: its card isn't here.
        var step = isDrawers && drawerRoot != model.root ? nil : (model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
            .first { $0["role"]?.stringValue == "stack_ready" && $0["id"]?.stringValue == unit }
        if step == nil, isDrawers {
            step = ["id": .string(unit), "title": view["title"] ?? .string(unit), "integration": .object(view),
                    "next": .object(QueueNext.nextStep(view, gh: model.status["gh"]?.boolValue ?? true))]
        }
        return step
    }

    private func rebuildDrawer(wide: Bool) {
        let it = drawerItem ?? [:]
        let id = drawerId ?? ""
        let unsentIn = hasUnsentBox(it) ? "\(drawerRoot)\n\(id)\n\(it["unsent_pane"]?.stringValue ?? "")" : nil
        if unsentIn != unsentLook?.of {
            unsentLook = unsentIn.map { ($0, "") }
            lookAtUnsent(id)
        }
        let box = waitsOnAnswer(it) ? claimAnswerBox(id) : nil
        let correction = canOverrule(it) ? claimCorrectionBox(id) : nil
        let showing = "\(drawerRoot)\n\(id)"
        let scrolled = drawerBuiltFor == showing ? drawerScrolled() : (y: 0, typing: nil)
        drawerBuiltFor = showing

        // Pinned non-scrolling top bar: id · where, and Back / Close.
        for sub in drawerTopBar.subviews { sub.removeFromSuperview() }
        let backBtn = queueButton("\u{2190} Back", wide: wide) { [weak self] in self?.closeDrawer() }
        backBtn.identifier = NSUserInterfaceItemIdentifier("queueDrawerClose")
        let place = drawerStation(id)?["where"]?.stringValue ?? ""
        let idLabel = QueueUI.label(place.isEmpty ? id : "\(id) · \(place)", style: .secondary, wide: wide, weight: .semibold, color: AppTheme.secondaryText, wraps: false)
        let closeX = queueButton("\u{2715}", wide: wide) { [weak self] in self?.closeDrawer() }
        closeX.toolTip = "Close (Esc)"

        let leftStack = QueueUI.hstack([backBtn, idLabel], spacing: 8)
        let rightStack = QueueUI.hstack([closeX], spacing: 6)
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
        answerSlot = nil
        answerButtons = nil
        correctionSlot = nil
        correctionButtons = nil
        let bodyViews = drawerBodyViews(it, id: id, correction: correction, wide: wide)
        drawerContent = QueueUI.vstack(bodyViews, spacing: wide ? 16 : 14)
        drawerContent.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 16, right: 14)
        drawerContent.translatesAutoresizingMaskIntoConstraints = false
        drawerDocument.addSubview(drawerContent, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            drawerContent.topAnchor.constraint(equalTo: drawerDocument.topAnchor),
            drawerContent.leadingAnchor.constraint(equalTo: drawerDocument.leadingAnchor),
            drawerContent.trailingAnchor.constraint(equalTo: drawerDocument.trailingAnchor),
            drawerContent.bottomAnchor.constraint(equalTo: drawerDocument.bottomAnchor),
        ])
        for sub in bodyViews where sub is QueueFlowView || sub.identifier?.rawValue.hasPrefix("queueFullWidth") == true {
            sub.widthAnchor.constraint(equalTo: drawerContent.widthAnchor, constant: -28).isActive = true
        }
        placeAnswerBox(box, wide: wide)
        placeCorrectionBox(correction, wide: wide)
        settleDrawerScroll(scrolled, of: showing)
    }

    /// Opens or closes a step or a row of the drawer.
    private func toggleDrawerPart(_ part: String) {
        openParts.formSymmetricDifference([part])
        rebuild()
    }

    /// Formats a stored UTC timestamp like `2026-12-19T13:15:45Z` as a local
    /// medium date and short time, falling back to the raw string if it does not parse.
    static func formatFinishedDate(
        _ raw: String,
        timeZone: TimeZone = .current,
        locale: Locale = .current
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var date = iso.date(from: trimmed)
        if date == nil {
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = iso.date(from: trimmed)
        }
        guard let parsed = date else { return raw }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: parsed)
    }

    struct DrawerAction {
        let title: String
        var primary = false
        /// Why it's off, when it is.
        var whyNot: String?
        var tip: String?
        let run: () -> Void
    }

    /// The drawer's actions, by the item's state; none read only.
    func drawerActions(_ it: Object) -> [DrawerAction] {
        guard !drawerReadOnly else { return [] }
        let id = it["id"]?.stringValue ?? "", root = drawerRoot
        var out: [DrawerAction] = []
        func add(_ title: String, _ action: String, primary: Bool = false) {
            out.append(DrawerAction(title: title, primary: primary) { [weak self] in self?.act(action, id, in: root) })
        }
        func addDrop() {
            out.append(DrawerAction(title: "Drop") { [weak self] in self?.dropClicked(DropPlace(root: root, id: id, inDrawer: true)) })
        }
        func addResume() {
            guard canResume(it) else { return }
            out.append(DrawerAction(title: "Resume", primary: resumeIsMain(it), tip: resumeTip(it)) { [weak self] in
                self?.resume(id, in: root)
            })
        }
        switch it["state"]?.stringValue ?? "" {
        case "draft":
            add("Mark ready", "queue_ready")
            addDrop()
        case "ready":
            if it["unready"]?.boolValue == true { add("Move to draft", "queue_unready") }
            addDrop()
        case "running", "checking":
            break
        case "review":
            if timedOut(it) { addResume() }
            // cortlandd refuses these while the agent reviews.
            if !agentReviews(it) {
                let main = mainReviewButton(it)
                let recheck = recheckAction(it, primary: main == .recheck), update = updateAction(it, primary: main == .update)
                if main == .recheck { out += recheck }
                if main == .update { out += update }
                add("Accept", "queue_accept", primary: main == .accept)
                out.append(DrawerAction(title: "Send back\u{2026}", primary: main == .sendBack) { [weak self] in self?.sendBack(id, in: root) })
                if main != .recheck { out += recheck }
                if main != .update { out += update }
            }
            if !timedOut(it) { addResume() }
            add("Retry", "queue_retry")
            addDrop()
        case "blocked", "stale":
            addResume()
            add("Retry", "queue_retry")
            addDrop()
        default:
            break
        }
        if let file = it["file"]?.stringValue, !file.isEmpty {
            out.append(DrawerAction(title: "Open spec") { [weak self] in self?.delegate?.queuePanel(openFile: file) })
        }
        if let wt = it["worktree"]?.stringValue, !wt.isEmpty, FileManager.default.fileExists(atPath: wt) {
            let base = it["base"]?.stringValue ?? ""
            out.append(DrawerAction(title: "Open diff") { [weak self] in self?.delegate?.queuePanel(openDiff: wt, base: base) })
        }
        if let id = it["id"]?.stringValue, !itemPanes(it).isEmpty {
            out.append(DrawerAction(title: "Open") { [weak self] in self?.openItem(id, it) })
        }
        return out
    }

    /// Recheck, while it can run and the checks didn't pass for the branch as it is.
    private func recheckAction(_ it: Object, primary: Bool) -> [DrawerAction] {
        let explain = it["checks_explain"]?.objectValue ?? [:], id = it["id"]?.stringValue ?? "", root = drawerRoot
        guard explain["recheck"]?.objectValue?["safe"]?.boolValue == true,
              it["checks"]?.stringValue != "pass" || explain["current"]?.boolValue == false else { return [] }
        return [DrawerAction(title: "Recheck", primary: primary) { [weak self] in self?.recheck(id, in: root) }]
    }

    /// Update, while cortlandd offers it: onto the base's commit that was shown.
    private func updateAction(_ it: Object, primary: Bool) -> [DrawerAction] {
        let update = it["checks_explain"]?.objectValue?["update"]?.objectValue ?? [:], id = it["id"]?.stringValue ?? "", root = drawerRoot
        func get(_ k: String) -> String { update[k]?.stringValue ?? "" }
        guard update["offered"]?.boolValue == true else { return [] }
        let r = ["action": "queue_update_base", "id": id, "expect_head": get("expect_head"), "expect_onto": get("expect_onto")]
        return [DrawerAction(title: get("label").isEmpty ? "Update and recheck" : get("label"), primary: primary,
                             whyNot: update["enabled"]?.boolValue == false ? get("why_not") : nil) { [weak self] in
            self?.request(r, in: root)
        }]
    }

    /// The item's station in the list (a track's, a past run's, a loose item's, or a fix under any).
    private func drawerStation(_ id: String) -> Object? {
        let runs = (model.view["tracks"]?.arrayValue ?? []) + (model.view["past"]?.arrayValue ?? [])
        let rows = runs.flatMap { $0.objectValue?["stations"]?.arrayValue ?? [] }
            + (model.view["loose"]?.arrayValue ?? [])
        let stations = rows.compactMap(\.objectValue).flatMap { [$0] + ($0["fixes"]?.arrayValue ?? []).compactMap(\.objectValue) }
        return stations.first { $0["id"]?.stringValue == id }
    }

    private func drawerSection(_ title: String, content: [NSView], wide: Bool) -> NSView {
        let stack = QueueUI.vstack([QueueUI.heading(title, wide: wide)] + content, spacing: 5)
        for sub in content {
            sub.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return makeFullWidth(stack)
    }

    private func drawerBodyViews(_ it: Object, id: String, correction: QueueAnswerBox?, wide: Bool) -> [NSView] {
        var views: [NSView] = []
        if !notice.isEmpty { views.append(makeFullWidth(QueueUI.label(notice, style: .body, wide: wide, color: AppTheme.secondaryText))) }

        let station = drawerStation(id)
        let dotStyle = station?["dot"]?.stringValue ?? "ring"
        let dotRole = station?["role"]?.stringValue ?? (it["state"]?.stringValue ?? "")
        let dotSize: CGFloat = wide ? 12 : 10
        let statusDot = QueueDotView(dot: dotStyle, role: dotRole, size: dotSize)
        let dotWrap = NSView()
        dotWrap.translatesAutoresizingMaskIntoConstraints = false
        dotWrap.addSubview(statusDot)
        NSLayoutConstraint.activate([
            statusDot.leadingAnchor.constraint(equalTo: dotWrap.leadingAnchor),
            statusDot.trailingAnchor.constraint(equalTo: dotWrap.trailingAnchor),
            statusDot.topAnchor.constraint(equalTo: dotWrap.topAnchor, constant: SidebarText.size(wide ? 5 : 4)),
            statusDot.bottomAnchor.constraint(equalTo: dotWrap.bottomAnchor),
        ])
        let titleLabel = QueueUI.label(it["title"]?.stringValue ?? id, size: SidebarText.size(wide ? 17 : 15), weight: .semibold)
        let headline = QueueUI.label(drawerHeadline(it, station), style: .body, wide: wide, weight: .medium, color: QueueDotView.color(role: dotRole))
        headline.identifier = NSUserInterfaceItemIdentifier("queueDrawerHeadline")
        let titleRow = NSStackView(views: [dotWrap, QueueUI.vstack([titleLabel, headline], spacing: 4)])
        titleRow.orientation = .horizontal
        titleRow.alignment = .top
        titleRow.spacing = 8
        views.append(makeFullWidth(titleRow))
        let state = it["state"]?.stringValue ?? ""
        let finished = ["done", "dropped"].contains(state)
        if let lead = leadView(it["lead_pane"]?.objectValue, of: id, isStack: !(it["stack"]?.stringValue ?? "").isEmpty,
                               inDrawer: true, finished: finished || drawerReadOnly, wide: wide) {
            views.append(makeFullWidth(lead))
        }
        if hasUnsentBox(it) { views.append(unsentSection(it, id: id, wide: wide)) }

        // What needs you: an answer, a denial, or a decision with its buttons.
        let waits = waitsOnAnswer(it)
        let denied = !drawerReadOnly && state == "blocked" && it["blocked_kind"]?.stringValue == "sandbox"
        let decides = !waits && !denied && isYoursToDecide(it)
        if waits { views.append(answerSection(it, id: id, wide: wide)) }
        if denied {
            views.append(it["denied_host"] == nil ? sandboxDeniedSection(it, id: id, wide: wide)
                : hostRefusedSection(it, id: id, wide: wide))
        }
        if decides { views += decisionViews(it, wide: wide) }
        views += exceptionViews(it, decides: decides, wide: wide) + riskViews(it, wide: wide)
        let actions = drawerButtons(it, id: id, wide: wide)
        if decides, let actions { views.append(actions) }

        // Its PR, above the steps when the next step there is yours.
        let step = drawerStep(), next = step?["next"]?.objectValue ?? [:]
        let prIsYours = !drawerReadOnly && next["enabled"]?.boolValue == true && next["action"]?.stringValue != "view_pr"
        // One filled button at most: the item's own comes first.
        let pr = step.map { prSection($0, filled: !(waits || denied || decides || resumeIsMain(it)), wide: wide) }
        if let pr, prIsYours { views.append(pr) }
        if pr == nil, !drawerReadOnly, let failed = failedTries[tryKey(drawerUnit, in: drawerRoot)] {
            views.append(makeFullWidth(QueueUI.label("The last try failed: \(failed.error)", style: .secondary, wide: wide, color: AppTheme.warning)))
        }

        if let timeline = it["timeline"]?.objectValue, !(timeline["steps"]?.arrayValue ?? []).isEmpty {
            let stepsView = QueueStepsView(
                timeline: timeline, doing: model.doing(id), color: QueueDotView.color(role: dotRole), wide: wide, now: model.now(),
                isOpen: { openParts.contains("step:\($0)") }, toggle: { [weak self] in self?.toggleDrawerPart("step:\($0)") })
            drawerSteps = stepsView
            let steps = makeFullWidth(stepsView)
            steps.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-queueSteps")
            views.append(steps)
        }
        if let pr, !prIsYours { views.append(pr) }
        let folds = foldRows(it, wide: wide)
        if !folds.isEmpty {
            let stack = QueueUI.vstack(folds, spacing: 0)
            for f in folds { f.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
            views.append(makeFullWidth(stack))
        }

        if !waits, it["blocked_kind"]?.stringValue != "sandbox", let q = it["question"]?.stringValue, !q.isEmpty {
            views.append(drawerSection("Question", content: [QueueUI.label(q, style: .body, wide: wide)], wide: wide))
        }
        // The escalation above the box isn't said again here.
        let advice = waits ? drawerAdvice(it) : nil
        let answers = (it["answers"]?.arrayValue ?? []).compactMap(\.objectValue).filter {
            $0["kind"]?.stringValue != "fallback"
                && (advice == nil || $0["kind"]?.stringValue != "escalate" || $0["at"]?.stringValue != advice?.at)
        }
        if !answers.isEmpty {
            var content = [answersView(answers, wide: wide)]
            if canOverrule(it) { content += overruleViews(id, correction, wide: wide) }
            views.append(drawerSection("Answers", content: content, wide: wide))
        }
        // Already above, when that's what it's blocked on.
        let refusals = Refusals(json: it)
        if !refusals.hosts.isEmpty, drawerReadOnly || it["denied_host"] == nil {
            views.append(drawerSection("Hosts its sandbox refused", content: [refusedHosts(refusals, wide: wide)], wide: wide))
        }

        var rows: [[NSView]] = []
        var keyLabels: [NSTextField] = []
        func field(_ name: String, _ value: String) {
            guard !value.isEmpty else { return }
            let key = QueueUI.label(name, style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false)
            key.setContentHuggingPriority(.required, for: .horizontal)
            key.setContentCompressionResistancePriority(.required, for: .horizontal)
            keyLabels.append(key)
            let val = QueueUI.label(value, style: .secondary, wide: wide, color: AppTheme.primaryText, wraps: true)
            val.isSelectable = true
            rows.append([key, val])
        }
        field("Id", id)
        field("Stack", it["stack"]?.stringValue ?? "")
        let workerText = it["worker"]?.stringValue ?? ""
        field("Worker", workerText.isEmpty ? model.defaultWorker : workerText)
        let reviewerText = it["review_by"]?.stringValue ?? it["reviewer"]?.stringValue ?? ""
        field("Reviewer", reviewerText)
        field("Review", it["review"]?.stringValue ?? "")
        if !(it["weakened_tests"]?.stringValue ?? "").isEmpty { field("Allows", "weakened tests: an agent may accept them") }
        field("Branch", it["branch"]?.stringValue ?? "")
        field("Base", it["base"]?.stringValue ?? "")
        field("After", (it["after"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", "))
        // Not again, when it's one of the exceptions above ("no agent review: …").
        let reason = it["reason"]?.stringValue ?? ""
        if !Self.exceptions(verification(it)["exceptions"]?.arrayValue ?? []).contains(Self.capital(reason)) { field("Reason", reason) }
        field("Accepted by", it["accepted_by"]?.stringValue ?? "")
        field("Sandbox", ["open": "on, network: open", "listed": "on, network: only listed hosts", "offline": "on, offline"][
            it["network_mode"]?.stringValue ?? ""] ?? "")
        field("Finished", Self.formatFinishedDate(it["finished"]?.stringValue ?? ""))

        if !rows.isEmpty {
            let grid = NSGridView(views: rows)
            grid.translatesAutoresizingMaskIntoConstraints = false
            grid.columnSpacing = 10
            grid.rowSpacing = 5
            grid.rowAlignment = .firstBaseline
            grid.yPlacement = .top
            let keyWidth = ceil(keyLabels.map { $0.intrinsicContentSize.width }.max() ?? 70)
            grid.column(at: 0).width = keyWidth
            grid.column(at: 0).xPlacement = .leading
            grid.column(at: 1).xPlacement = .fill
            views.append(makeFullWidth(grid))
        }

        if !decides, let actions { views.append(actions) }
        return views
    }

    /// Under the title: its step with the whole item's time, or for a finished
    /// one what came of it. From an older cortlandd, its status.
    private func drawerHeadline(_ it: Object, _ station: Object?) -> String {
        if let headline = station?["headline"]?.stringValue { return headline }
        let status = station?["status"]?.stringValue ?? ""
        if ["", "Done", "Dropped"].contains(status), let told = it["timeline"]?.objectValue?["headline"]?.stringValue { return told }
        return status.isEmpty ? Self.capital(it["state"]?.stringValue ?? "") : status
    }

    /// Yours to act on now, with no box for it: a review neither its reviewer
    /// nor its lead has, a worker stuck on something, or a base that changed.
    private func isYoursToDecide(_ it: Object) -> Bool {
        guard !drawerReadOnly, !leadHasQuestion(it) else { return false }
        switch it["state"]?.stringValue ?? "" {
        case "review": return !agentReviews(it)
        case "blocked", "stale": return true
        default: return false
        }
    }

    /// The agent is reviewing it: not yours until its verdict, or until you stop it.
    private func agentReviews(_ it: Object) -> Bool {
        it["state"]?.stringValue == "review" && it["agent_review"]?.stringValue == "reviewing"
    }

    /// The verdict to decide on, or why it's stuck.
    private func decisionViews(_ it: Object, wide: Bool) -> [NSView] {
        func get(_ k: String) -> String { it[k]?.stringValue ?? "" }
        guard get("state") == "review" else {
            return get("reason").isEmpty ? [] : [drawerSection(Self.stuckHeading(it), content: [
                QueueUI.label(get("reason"), style: .body, wide: wide),
            ], wide: wide)]
        }
        let ask = Self.ask(it)
        if !ask.isEmpty {
            let note = ask["lead"]?.stringValue ?? ""
            return [askViews(ask, it, inDrawer: true, wide: wide)] + (note.isEmpty ? [] : [leadNoteView(note, it, inDrawer: true, wide: wide)])
        }
        var out: [NSView] = []
        if let (heading, tone) = Self.verdictHeading(it) {
            var parts = [QueueUI.label(heading, style: .body, wide: wide, weight: .semibold, color: tone)]
            let text = Self.verdictToAct(it)
            if !text.isEmpty { parts.append(QueueUI.markdown(text, wide: wide)) }
            let verdict = makeFullWidth(QueueUI.callout(QueueUI.vstack(parts, spacing: 4), tone: tone))
            verdict.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-queueDrawerVerdict")
            out.append(verdict)
        }
        if !get("lead_note").isEmpty { out.append(makeFullWidth(QueueUI.label("Lead: \(get("lead_note"))", style: .body, wide: wide))) }
        return out
    }

    /// Its pictures are up with what you're asked, so they aren't under How this
    /// was verified too.
    private func picturesAreUp(_ it: Object) -> Bool {
        guard it["state"]?.stringValue == "review", isYoursToDecide(it), !Self.pictures(it).isEmpty else { return false }
        let ask = Self.ask(it)
        return !ask.isEmpty && ask["kind"]?.stringValue != "send_back"
    }

    /// The files under How this was verified.
    private func filesBelow(_ it: Object) -> [Object] {
        let files = (it["evidence"]?.arrayValue ?? []).compactMap(\.objectValue)
        return picturesAreUp(it) ? files.filter { $0["kind"]?.stringValue != "image" } : files
    }

    private static func stuckHeading(_ it: Object) -> String {
        if it["state"]?.stringValue == "stale" { return "What it's built on changed" }
        switch it["blocked_kind"]?.stringValue ?? "" {
        case "prompt": return "The worker waits at a prompt in its pane"
        case "limit": return "The worker hit a usage limit"
        case "api_error": return "The worker hit an API error"
        case "login": return "The worker isn't logged in"
        case "idle": return "The worker went idle without reporting"
        default: return "The worker is blocked"
        }
    }

    /// The whole verdict: its entry in the reviews, else what the item keeps.
    private static func verdictText(_ it: Object) -> String {
        let last = (it["reviews"]?.arrayValue ?? []).compactMap(\.objectValue).last { !($0["verdict"]?.stringValue ?? "").isEmpty }
        if let last, last["verdict"] == it["verdict"], it["review_round"] == nil || last["round"]?.intValue == it["review_round"]?.intValue,
           let text = last["text"]?.stringValue, !text.isEmpty {
            return text
        }
        return it["verdict_text"]?.stringValue ?? ""
    }

    /// The verdict's text when it's to act on: feedback, or a call left to you.
    /// An approval's sign-off is behind the reviewer's line.
    private static func verdictToAct(_ it: Object) -> String {
        [.accept, .follow_ups].contains(QueueVerdict(name: it["verdict"]?.stringValue ?? "")) ? "" : verdictText(it)
    }

    /// How it was verified, as cortlandd says it. An older one doesn't: then
    /// from what the item has, with no summary.
    private func verification(_ it: Object) -> Object {
        if let told = it["verification"]?.objectValue { return told }
        var out = Queue.verification(it, last: it["check_attempts"]?.arrayValue?.last?.objectValue ?? [:],
                                     reviewMode: it["review"]?.stringValue ?? "", whole: true)
        out["summary"] = nil
        return out
    }

    /// Why its checks failed or aren't cleared, and the one next step.
    private static func checksWhy(_ it: Object) -> String {
        let explain = it["checks_explain"]?.objectValue ?? [:], next = explain["next"]?.objectValue ?? [:]
        guard ["pass", "fail"].contains(it["checks"]?.stringValue ?? ""), !Queue.checksException(it).isEmpty else { return "" }
        let step = (next["action"]?.stringValue ?? "none") == "none" ? "" : next["label"]?.stringValue ?? next["text"]?.stringValue ?? ""
        return [explain["reason"]?.stringValue ?? "", step.isEmpty ? "" : "Next: \(step)"].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// What to know before accepting it, always in view, with why its checks
    /// failed while it's yours to decide and that isn't open below.
    private func exceptionViews(_ it: Object, decides: Bool, wide: Bool) -> [NSView] {
        let ask = decides ? Self.ask(it) : [:]
        let callout = !ask.isEmpty ? askInView(ask, it, inDrawer: true)
            : decides && it["state"]?.stringValue == "review" ? Self.verdictToAct(it) : ""
        var lines = Self.exceptions(verification(it)["exceptions"]?.arrayValue ?? [], beside: callout).map {
            QueueUI.label($0, style: .body, wide: wide, color: Self.exceptionColor($0, of: it))
        }
        let why = decides && !openParts.isSuperset(of: [Self.verifiedPart, "checks"]) ? Self.checksWhy(it) : ""
        if !why.isEmpty { lines.append(QueueUI.label(why, style: .secondary, wide: wide)) }
        guard !lines.isEmpty else { return [] }
        let all = makeFullWidth(QueueUI.vstack(lines, spacing: 4))
        all.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-queueDrawerExceptions")
        return [all]
    }

    /// The worker's risky commands: always open.
    private func riskViews(_ it: Object, wide: Bool) -> [NSView] {
        var out: [NSView] = []
        if let pane = it["pane"]?.stringValue, let uuid = UUID(uuidString: pane) {
            let warnings = RiskCenter.shared.warnings(paneID: uuid)
            if !warnings.isEmpty {
                let warnItems = warnings.map { w in
                    QueueUI.label("\u{26A0} \(w.finding.message)", style: .secondary, wide: wide, color: AppTheme.warning)
                }
                out.append(drawerSection("Risk warnings", content: warnItems, wide: wide))
            }
        }
        return out
    }

    /// The item's buttons, by its state; nil for none.
    private func drawerButtons(_ it: Object, id: String, wide: Bool) -> NSView? {
        let actions = drawerActions(it)
        let state = it["state"]?.stringValue ?? ""
        let canChangeLead = !drawerReadOnly && !state.isEmpty && state != "done" && state != "dropped"
        let canAddFix = !drawerReadOnly && Self.takesFix(it)
        guard !actions.isEmpty || canChangeLead || canAddFix else { return nil }
        var btns: [NSView] = actions.map {
            if $0.title == "Mark ready" || $0.title == "Move to draft" {
                return readyButton($0.title, id, in: drawerRoot, state: state, wide: wide)
            }
            if $0.title == "Drop" { return dropButton(DropPlace(root: drawerRoot, id: id, inDrawer: true), wide: wide) }
            let b = queueButton($0.title, primary: $0.primary, wide: wide, onClick: $0.run)
            if $0.title == "Send back\u{2026}" { b.isEnabled = sendingBack == nil }
            b.toolTip = $0.tip
            if let why = $0.whyNot {
                b.isEnabled = false
                b.toolTip = why
            }
            return b
        }
        if canChangeLead || canAddFix {
            let more = queueButton("\u{22EF}", wide: wide) { [weak self] in self?.showDrawerMoreMenu(for: it, id: id) }
            more.identifier = Self.drawerMoreId
            more.toolTip = agentReviews(it) ? "The agent is reviewing it: its verdict comes first"
                : "More actions (\([canChangeLead ? "Change lead\u{2026}" : "", canAddFix ? "Add fix" : ""].filter { !$0.isEmpty }.joined(separator: ", ")))"
            btns.append(more)
        }
        return makeFullWidth(QueueUI.buttons(btns))
    }

    private static let verifiedPart = "verified", evidencePart = "evidence"

    /// The long text and the lists, each a row that opens on a click; one with nothing in it isn't there.
    private func foldRows(_ it: Object, wide: Bool) -> [NSView] {
        func get(_ k: String) -> String { (it[k]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        func body(_ text: String) -> NSView { QueueUI.markdown(text, wide: wide) }
        var out: [NSView] = []
        func add(_ part: String, _ title: String, _ summary: String = "", _ content: () -> [NSView]) {
            let open = openParts.contains(part)
            let row = QueueFoldRow(title, summary: summary, open: open, content: open ? content() : [], wide: wide) { [weak self] in
                self?.toggleDrawerPart(part)
            }
            row.identifier = NSUserInterfaceItemIdentifier("queueDrawerFold-\(part)")
            out.append(row)
        }

        let spec = get("spec")
        if !spec.isEmpty { add("spec", "Original request") { [body(spec)] } }
        // The list's item has no spec, so it can't say.
        let doneWhen = drawerLoaded ? QueuePanel.doneWhen(spec: spec, field: get("done_when")) : ""
        if !doneWhen.isEmpty { add("done_when", "Done when") { [body(doneWhen)] } }
        let how = verification(it), groups = (how["groups"]?.arrayValue ?? []).compactMap(\.objectValue)
        if !groups.isEmpty {
            add(Self.verifiedPart, "How this was verified", how["summary"]?.stringValue ?? "") {
                groups.map { verifiedGroup($0, it, wide: wide) }
            }
        }
        return out
    }

    /// One of who verified it: its lines, each with links that open what they
    /// name right under it. The lines quote agents and file names, so they're plain text.
    private func verifiedGroup(_ group: Object, _ it: Object, wide: Bool) -> NSView {
        let by = group["by"]?.stringValue ?? ""
        let title = ["cortland": "Cortland ran", "reviewer": "Reviewer", "worker": "Worker reported",
                     "not_shown": "Not shown"][by] ?? ""
        var views: [NSView] = [QueueUI.label(title, style: .secondary, wide: wide, weight: .semibold, color: AppTheme.secondaryText)]
        for line in (group["lines"]?.arrayValue ?? []).compactMap(\.objectValue) {
            let parts = (line["open"]?.arrayValue ?? []).compactMap(\.stringValue)
            views.append(QueueVerifiedLine(mark: line["mark"]?.stringValue ?? "", text: line["text"]?.stringValue ?? "",
                                           links: parts.map { verifiedLink($0, it, wide: wide) }
                                               + claimedFile(line["file"]?.stringValue, it, wide: wide), wide: wide))
            for part in parts where openParts.contains(part) && (part != Self.evidencePart || !filesBelow(it).isEmpty) {
                let content = QueueUI.vstack(verifiedContent(part, it, wide: wide), spacing: 8)
                content.identifier = NSUserInterfaceItemIdentifier("queueVerifiedContent-\(part)")
                for v in content.arrangedSubviews { v.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
                views.append(content)
            }
        }
        let all = QueueUI.vstack(views, spacing: 4)
        all.identifier = NSUserInterfaceItemIdentifier("queueVerified-\(by)")
        for v in views { v.widthAnchor.constraint(equalTo: all.widthAnchor).isActive = true }
        return all
    }

    private func verifiedLink(_ part: String, _ it: Object, wide: Bool) -> NSView {
        let names = ["checks": ("Output", "Hide output"), "review": ("Read review", "Hide review"),
                     "evidence": ("Files", "Hide files"), "report": ("Read report", "Hide report")]
        // Only pictures, and they're up with what you're asked: it goes to them.
        let goesUp = part == Self.evidencePart && picturesAreUp(it) && filesBelow(it).isEmpty
        let open = openParts.contains(part) && !goesUp, name = names[part] ?? (part, part)
        let link = QueueActionButton(open ? name.1 : name.0) { [weak self] in
            if goesUp { self?.scrollDrawer(to: 0); return }
            self?.drawerReveals = open ? nil : part
            self?.toggleDrawerPart(part)
        }
        link.identifier = NSUserInterfaceItemIdentifier("queueVerifiedOpen-\(part)")
        Self.styleLink(link, wide: wide)
        return link
    }

    /// The link to the evidence file a line names; none once it's gone.
    private func claimedFile(_ name: String?, _ it: Object, wide: Bool) -> [NSView] {
        let files = (it["evidence"]?.arrayValue ?? []).compactMap(\.objectValue)
        guard let name, let file = files.first(where: { $0["name"]?.stringValue == name }) else { return [] }
        let link = QueueActionButton("Open") { [weak self] in
            self?.openEvidence(file["path"]?.stringValue ?? "", name: name)
        }
        link.identifier = NSUserInterfaceItemIdentifier("queueVerifiedOpen-file:\(name)")
        link.toolTip = file["path"]?.stringValue
        Self.styleLink(link, wide: wide)
        return [link]
    }

    private static func styleLink(_ link: NSButton, wide: Bool) {
        link.isBordered = false
        link.attributedTitle = NSAttributedString(string: link.title, attributes: [
            .font: QueueTextStyle.secondary.font(wide: wide, weight: .medium), .foregroundColor: AppTheme.accent,
        ])
    }

    private func verifiedContent(_ part: String, _ it: Object, wide: Bool) -> [NSView] {
        func quiet(_ text: String) -> NSView { QueueUI.label(text, style: .secondary, wide: wide, color: AppTheme.secondaryText) }
        switch part {
        case "report": return [QueueUI.markdown(it["report"]?.stringValue ?? "", wide: wide)]
        case Self.evidencePart: return evidenceViews(filesBelow(it), wide: wide)
        case "review":
            let reviews = (it["reviews"]?.arrayValue ?? []).compactMap(\.objectValue)
            var out = reviews.flatMap { r -> [NSView] in
                let byLead = Queue.leadReviewText(r)
                if !byLead.isEmpty { return [QueueUI.label(byLead, style: .body, wide: wide)] }
                let text = r["text"]?.stringValue ?? ""
                return [quiet(Self.reviewCaption(r))] + (text.isEmpty ? [] : [QueueUI.markdown(text, wide: wide)])
            }
            // From before each review was kept: the item's own.
            let text = it["verdict_text"]?.stringValue ?? ""
            if !text.isEmpty, !reviews.contains(where: { !($0["verdict"]?.stringValue ?? "").isEmpty }) {
                let model = it["review_model"]?.stringValue ?? "", label = it["verdict_label"]?.stringValue ?? ""
                out = [quiet("\(model.isEmpty ? "Agent" : model): \(label)"), QueueUI.markdown(text, wide: wide)] + out
            }
            return out.isEmpty ? [quiet("Nothing more was kept of it.")] : out
        default:
            let why = Self.checksWhy(it)
            var out: [NSView] = why.isEmpty ? [] : [QueueUI.label(why, style: .secondary, wide: wide)]
            for c in (it["checks_results"]?.arrayValue ?? []).compactMap(\.objectValue) {
                let state = c["state"]?.stringValue ?? "", passed = state == "passed"
                // It passed with nothing to run: unchanged since its last pass.
                let says = passed && c["unchanged"]?.boolValue == true ? "unchanged" : state
                out.append(QueueUI.label("\(c["name"]?.stringValue ?? "") · \(says)", style: .secondary, wide: wide,
                                         color: passed ? AppTheme.secondaryText : AppTheme.error))
                let printed = (c["output_tail"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if printed.isEmpty { continue }
                let output = QueueUI.label(printed, style: .secondary, wide: wide, color: AppTheme.secondaryText)
                output.font = .monospacedSystemFont(ofSize: QueueTextStyle.secondary.size(wide: wide), weight: .regular)
                output.toolTip = nil
                out.append(QueueUI.callout(output, tone: AppTheme.secondaryText))
            }
            return out.isEmpty ? [quiet("Nothing more was kept of them.")] : out
        }
    }

    /// "Review 1 (opus) · approved · left for you"; "Fix · not reviewed · accepted by you".
    private static func reviewCaption(_ r: Object) -> String {
        func get(_ k: String) -> String { r[k]?.stringValue ?? "" }
        let did = ["sent_back": "sent back by itself", "accepted": "accepted by itself", "lead": "went to the lead",
                   "stopped": "stopped by you", "fix_accepted": "accepted by you"][get("action")] ?? "left for you"
        let which = get("action") == "fix_accepted" ? "Fix" : "Review \(r["round"]?.intValue ?? 1)"
            + (get("review_model").isEmpty ? "" : " (\(get("review_model")))")
        let followups = (r["followups"]?.arrayValue ?? []).compactMap(\.stringValue)
        return [which, get("label").isEmpty ? get("verdict") : get("label"), did,
                followups.isEmpty ? "" : "follow-ups \(followups.joined(separator: ", "))"].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: - A sandbox denial

    /// What the sandbox denied, and the two ways on, each a fresh run.
    private func sandboxDeniedSection(_ it: Object, id: String, wide: Bool) -> NSView {
        let root = drawerRoot
        let denied = it["question"]?.stringValue ?? it["reason"]?.stringValue ?? ""
        return drawerSection("The sandbox denied something", content: [
            QueueUI.label(denied, style: .body, wide: wide),
            QueueUI.label("Allow a folder for this item (it runs again with it writable), or run it again unsandboxed.",
                          style: .secondary, wide: wide, color: AppTheme.secondaryText),
            QueueUI.buttons([
                queueButton("Allow a folder\u{2026}", primary: !resumeIsMain(it), wide: wide) { [weak self] in
                    self?.allowFolder(id, in: root, suggested: Self.deniedFolder(denied))
                },
                queueButton("Re-run unsandboxed", wide: wide) { [weak self] in
                    self?.request(["action": "queue_retry", "id": id, "unsandboxed": true], in: root)
                },
            ]),
        ], wide: wide)
    }

    /// The worker stopped at a host its sandbox refused: how to allow it. Only the
    /// person can, in config.toml.
    private func hostRefusedSection(_ it: Object, id: String, wide: Bool) -> NSView {
        let root = drawerRoot
        return drawerSection("The sandbox refused a host the worker needs", content: [
            QueueUI.label("The worker stopped at \(it["denied_host"]?.stringValue ?? "").", style: .body, wide: wide),
            refusedHosts(Refusals(json: it), wide: wide),
            QueueUI.label("Once config.toml allows it, run the item again: a running worker keeps the list it started with. "
                            + "Or open its pane and tell the worker how to do without it.",
                          style: .secondary, wide: wide, color: AppTheme.secondaryText),
            QueueUI.buttons([
                queueButton("Run again", primary: !resumeIsMain(it), wide: wide) { [weak self] in self?.act("queue_retry", id, in: root) },
                queueButton("Re-run unsandboxed", wide: wide) { [weak self] in
                    self?.request(["action": "queue_retry", "id": id, "unsandboxed": true], in: root)
                },
            ]),
        ], wide: wide)
    }

    private func refusedHosts(_ refusals: Refusals, wide: Bool) -> NSView {
        RefusedHostsView(refusals, fontSize: QueueTextStyle.body.size(wide: wide))
    }

    /// The folder to offer for a denial: that of the first path it names.
    static func deniedFolder(_ denied: String) -> String {
        guard let found = denied.range(of: #"/[^\s:'"`)]+"#, options: .regularExpression) else { return "" }
        let path = String(denied[found])
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return exists && isDir.boolValue ? path : (path as NSString).deletingLastPathComponent
    }

    private func allowFolder(_ id: String, in root: String, suggested: String) {
        guard !isWorking("queue_allow", id),
              let path = askText("Allow a folder for \(id)", "Its sandbox can write this folder, and it runs again from the start.",
                                 suggested)?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return }
        request(["action": "queue_allow", "id": id, "path": path], in: root)
    }

    // MARK: - An unsent message

    private func hasUnsentBox(_ it: Object) -> Bool { !drawerReadOnly && !(it["unsent"]?.stringValue ?? "").isEmpty }

    /// A message of Cortland's that waits on what's in a pane's input box, or
    /// may sit there: only you can see that box.
    private func unsentSection(_ it: Object, id: String, wide: Bool) -> NSView {
        let root = drawerRoot
        let note = it["unsent_note"]?.stringValue ?? ""
        let held = it["unsent_stage"]?.stringValue.map { $0 == "held" } ?? note.hasPrefix("Waiting")
        var buttons: [NSView] = []
        if let pane = it["unsent_pane"]?.stringValue.flatMap(UUID.init(uuidString:)) {
            buttons.append(queueButton("Go to pane", primary: true, wide: wide) { [weak self] in
                self?.lookAtUnsent(id)
                self?.delegate?.queuePanel(goToPane: pane)
            })
        }
        buttons.append(queueButton("Its input box is empty", wide: wide) { [weak self] in
            guard let self else { return }
            self.requestOnce(["action": "queue_unsent_clear", "id": id, "seen": self.unsentLook?.seen ?? ""], in: root) { [weak self] ok, _, error in
                guard let self, !ok else { return }
                self.say(error, true)
                if self.drawerId == id { self.lookAtUnsent(id) }
            }
        })
        let row = QueueUI.buttons(buttons)
        let views = [
            QueueUI.label(held ? "Cortland hasn't typed its message yet" : "Cortland's message may be unsent",
                          style: .heading, wide: wide, color: AppTheme.warning),
            QueueUI.label(note, style: .body, wide: wide),
            QueueUI.label(held ? Self.heldHelp : Self.unconfirmedHelp, style: .secondary, wide: wide, color: AppTheme.secondaryText),
            row,
        ]
        let stack = QueueUI.vstack(views, spacing: 8)
        for v in views { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        let section = makeFullWidth(QueueUI.callout(stack, tone: AppTheme.warning))
        section.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-queueUnsent")
        return section
    }

    private static let heldHelp = "The message isn't in the pane. Cortland goes by the keys pressed there, not by what the box shows, "
        + "so the box can look empty while Cortland still counts text in it. If there's text, send or clear it. If it's empty, say so: "
        + "Cortland then types the message, once, when the agent is at its prompt."
    private static let unconfirmedHelp = "The box may look empty: the agent may have taken the message late, or someone cleared it. "
        + "Check the agent's conversation for it. Cortland never types it again, so if it didn't arrive, send it yourself. "
        + "Saying the box is empty only clears this note and lets later messages through."

    /// Asks what cortlandd knows of the pane's input box now. It refuses "empty"
    /// for text that came in after this, and until this is answered.
    private func lookAtUnsent(_ id: String) {
        guard let of = unsentLook?.of else { return }
        unsentLook?.seen = ""
        model.request(["action": "queue_unsent_clear", "id": id, "look": true, "cwd": drawerRoot]) { [weak self] _, res, _ in
            if self?.unsentLook?.of == of { self?.unsentLook?.seen = res["seen"]?.stringValue ?? "" }
        }
    }

    // MARK: - The answer box

    /// Blocked on a question: its drawer has the answer box. What else an item
    /// can wait on is answered in a dialog.
    private func waitsOnAnswer(_ it: Object) -> Bool {
        !drawerReadOnly && it["state"]?.stringValue == "blocked" && it["blocked_kind"]?.stringValue == "question"
    }

    private func leadHasQuestion(_ it: Object) -> Bool { !(it["lead_asked"]?.stringValue ?? "").isEmpty }

    /// The drafts of the drawer's question, while it's yours.
    private func drawerDraft(_ it: Object) -> QueueDraft {
        QueueDraft(leadHasQuestion(it) ? nil : it["draft"]?.objectValue)
    }

    /// The lead's advice on the drawer's question, while it's yours.
    private func drawerAdvice(_ it: Object) -> QueueLeadAdvice? {
        leadHasQuestion(it) ? nil : QueueLeadAdvice(it["lead_advice"]?.objectValue)
    }

    /// What may go into the box: the lead's reply first, then each draft.
    private func answerOffers(_ it: Object) -> [QueueDraft.Reply] {
        [drawerAdvice(it)?.reply].compactMap { $0 } + drawerDraft(it).offers
    }

    /// The advice, its background behind a toggle, and that it's still yours.
    private func adviceViews(_ advice: QueueLeadAdvice, question: String, wide: Bool) -> [NSView] {
        var views: [NSView] = [
            QueueUI.label("The lead's advice".uppercased(), style: .heading, wide: wide, color: AppTheme.secondaryText),
            QueueUI.markdown(advice.text, wide: wide),
        ]
        if !advice.background.isEmpty {
            let shown = backgroundShownFor == question
            let title = shown ? "\u{25BE} Hide the background" : "\u{25B8} Show the background"
            let toggle = QueueActionButton(title) { [weak self] in
                guard let self else { return }
                self.backgroundShownFor = shown ? nil : question
                self.drawerHoldsScroll = true
                self.rebuild()
                self.drawerHoldsScroll = false
            }
            toggle.isBordered = false
            toggle.alignment = .left
            toggle.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: QueueTextStyle.secondary.font(wide: wide),
                .foregroundColor: AppTheme.secondaryText,
            ])
            views.append(toggle)
            if shown { views.append(QueueUI.markdown(advice.background, wide: wide, color: AppTheme.secondaryText)) }
        }
        views.append(QueueUI.label("The decision is yours. The worker hasn't been told any of this: it gets only what you send.",
                                   style: .secondary, wide: wide, color: AppTheme.secondaryText))
        return views
    }

    /// What the box says it holds, by where it came from.
    private static func boxLabel(_ from: QueueDraft.Reply) -> String {
        switch from.kind {
        case .draft: return "Drafted by \(from.author): edit it, then send"
        case .reply: return "Proposed by the lead, not sent: edit it, then send"
        case .advice: return "From the lead's advice, not sent: edit it into your answer, then send"
        }
    }

    /// The question, the lead's advice, the drafts offered, the box and its buttons.
    private func answerSection(_ it: Object, id: String, wide: Bool) -> NSView {
        let root = drawerRoot
        let box = boxes.box(root: root, id: id)
        let draft = drawerDraft(it)
        let advice = drawerAdvice(it)
        let offers = answerOffers(it)
        let asking = model.isAskingAgent(id)
        func small(_ text: String, _ color: NSColor = AppTheme.secondaryText) -> NSTextField {
            QueueUI.label(text, style: .secondary, wide: wide, color: color)
        }

        var heading = "The worker asks"
        if leadHasQuestion(it) {
            heading += (it["lead_delivered"]?.stringValue ?? "").isEmpty ? " · on its way to the lead" : " · asked the lead"
        }
        var views: [NSView] = [QueueUI.label(heading.uppercased(), style: .heading, wide: wide, color: AppTheme.secondaryText)]
        // With advice, the note is the same text, cut.
        if advice == nil, let n = it["lead_note"]?.stringValue, !n.isEmpty { views.append(small(n)) }
        let question = it["question"]?.stringValue ?? it["reason"]?.stringValue ?? ""
        if !question.isEmpty { views.append(QueueUI.markdown(question, wide: wide)) }
        let beforeAdvice = views.last
        if let advice { views += adviceViews(advice, question: it["question_at"]?.stringValue ?? "", wide: wide) }
        for y in draft.yoursNotes {
            views.append(QueueUI.label("\(Self.capital(y.author)) says it's yours to decide: \(y.yours)", style: .body, wide: wide))
        }
        // Until queue_show answers, what the box starts from isn't known.
        for o in offers where drawerLoaded && o.key != box.from?.key {
            var parts: [NSView] = [
                QueueUI.label(o.kind == .reply ? "The lead's proposed reply" : "Draft by \(o.author)", style: .heading, wide: wide, color: AppTheme.accent),
                QueueUI.label(o.text, style: .body, wide: wide),
            ]
            if !o.why.isEmpty { parts.append(small("Why: \(o.why)")) }
            parts.append(queueButton(o.kind == .reply ? "Use this reply" : "Use this draft", wide: false) { [weak self] in
                box.use(o)
                self?.rebuild()
                self?.focusAnswer()
            })
            views.append(QueueUI.callout(QueueUI.vstack(parts, spacing: 4), tone: AppTheme.accent))
        }

        if box.isStale {
            views.append(QueueUI.label("You wrote this before the worker's latest question: check it before you send",
                                       style: .secondary, wide: wide, weight: .semibold, color: AppTheme.warning))
        } else if let from = box.from {
            views.append(QueueUI.label(Self.boxLabel(from),
                                       style: .secondary, wide: wide, weight: .semibold, color: AppTheme.accent))
        } else {
            views.append(small("Your answer"))
        }
        let slot = NSView()
        slot.translatesAutoresizingMaskIntoConstraints = false
        answerSlot = slot
        views.append(slot)
        if let why = box.from?.why, !why.isEmpty { views.append(small("Why: \(why)")) }
        if asking {
            views.append(small("Asking for a draft\u{2026}"))
        } else if draft.isAsking {
            views.append(small("Asked \(draft.asked) to draft an answer: it's working on it, and its draft shows here."))
        } else if draft.isGone {
            views.append(small("\(Self.capital(draft.asked))'s pane closed before it drafted an answer."))
        }
        if !box.problem.isEmpty { views.append(small(box.problem, AppTheme.error)) }

        let send = queueButton("Send answer", primary: !resumeIsMain(it), wide: wide) { [weak self] in self?.sendAnswer() }
        send.isEnabled = !box.isSending
        send.toolTip = "Send it to the worker (\u{2318}\u{21A9})"
        var buttons: [NSView] = [send]
        let canAsk = !leadHasQuestion(it) && !asking && !draft.isAsking
        // Advice with no reply to send: start from it, or have it drafted.
        if let advice, offers.isEmpty, box.from?.kind != .advice {
            buttons.append(queueButton("Edit the advice", wide: wide) { [weak self] in
                box.use(advice.asAnswer)
                self?.rebuild()
                self?.focusAnswer()
            })
        }
        if canAsk && offers.isEmpty && !draft.hasReply {
            buttons.append(queueButton(advice == nil ? "Ask an agent" : "Ask for a draft", wide: wide) { [weak self] in self?.askAgent(id, in: root, another: false) })
        }
        if box.canPutBack {
            buttons.append(queueButton("Put mine back", wide: wide) { [weak self] in
                box.putBack()
                self?.rebuild()
                self?.focusAnswer()
            })
        }
        if canAsk && (draft.hasReply || advice != nil) {
            let more = queueButton("\u{22EF}", wide: wide) {}
            more.identifier = NSUserInterfaceItemIdentifier("queueAnswerMore")
            more.toolTip = "Get a second opinion"
            more.onClick = { [weak self, weak more] in
                guard let self, let more else { return }
                self.answerMenu(id).popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.height + 2), in: more)
            }
            buttons.append(more)
        }
        let row = QueueUI.buttons(buttons)
        answerButtons = row
        views.append(row)

        let stack = QueueUI.vstack(views, spacing: 8)
        if advice != nil, let beforeAdvice { stack.setCustomSpacing(16, after: beforeAdvice) }
        for v in views { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return makeFullWidth(stack)
    }

    func answerMenu(_ id: String) -> NSMenu {
        let menu = NSMenu(title: "Answer")
        let second = NSMenuItem(title: "Get a second opinion", action: #selector(secondOpinionPicked(_:)), keyEquivalent: "")
        second.target = self
        second.representedObject = [id, drawerRoot]
        menu.addItem(second)
        return menu
    }

    @objc private func secondOpinionPicked(_ sender: NSMenuItem) {
        if let of = sender.representedObject as? [String], of.count == 2 { askAgent(of[0], in: of[1], another: true) }
    }

    /// The item's box, for this panel's drawer. Another panel that shows it
    /// closes its drawer.
    private func claimAnswerBox(_ id: String) -> QueueAnswerBox {
        let box = boxes.box(root: drawerRoot, id: id)
        guard box.panel !== self else { return box }
        if let other = box.panel, other.answerBox === box { other.closeDrawer() }
        box.panel = self
        box.onChange = { [weak self] in self?.rebuild() }
        box.onResize = { [weak self] in self?.revealAnswer() }
        box.textView.onSend = { [weak self] in self?.sendAnswer() }
        box.textView.onCancel = { [weak self] in self?.closeDrawer() }
        return box
    }

    /// Puts the box over its place in the drawer's new content; nil takes it out.
    private func placeAnswerBox(_ box: QueueAnswerBox?, wide: Bool) {
        NSLayoutConstraint.deactivate(answerEdges)
        let old = answerBox
        answerBox = box
        answerEdges = place(box, over: answerSlot, insteadOf: old, wide: wide)
    }

    private func placeCorrectionBox(_ box: QueueAnswerBox?, wide: Bool) {
        NSLayoutConstraint.deactivate(correctionEdges)
        let old = correctionBox
        correctionBox = box
        correctionEdges = place(box, over: correctionSlot, insteadOf: old, wide: wide)
    }

    private func place(_ box: QueueAnswerBox?, over slot: NSView?, insteadOf old: QueueAnswerBox?, wide: Bool) -> [NSLayoutConstraint] {
        if old !== box, let old, old.view.superview === drawerDocument { old.view.removeFromSuperview() }
        guard let box, let slot else { return [] }
        box.view.style(wide: wide)
        if box.view.superview !== drawerDocument { drawerDocument.addSubview(box.view) }
        let edges = [
            box.view.topAnchor.constraint(equalTo: slot.topAnchor),
            box.view.bottomAnchor.constraint(equalTo: slot.bottomAnchor),
            box.view.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
            box.view.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
        ]
        NSLayoutConstraint.activate(edges)
        return edges
    }

    /// The box of the drawer's you're typing in.
    private var focusedBox: QueueAnswerBox? {
        guard let window = view.window else { return nil }
        return [answerBox, correctionBox].compactMap { $0 }.first { window.firstResponder === $0.textView }
    }

    /// How far the drawer is scrolled, and while you type, in which box and where it is.
    private func drawerScrolled() -> (y: CGFloat, typing: (box: QueueAnswerBox, at: CGFloat)?) {
        let y = drawerScroll.contentView.bounds.minY
        return (y, drawerHoldsScroll ? nil : focusedBox.map { ($0, $0.view.frame.minY - y) })
    }

    /// After a rebuild: the drawer is scrolled as it was, and what came in above
    /// the box doesn't move it while you type. Then to what it was opened for.
    private func settleDrawerScroll(_ was: (y: CGFloat, typing: (box: QueueAnswerBox, at: CGFloat)?), of showing: String) {
        if isLayingOut {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.settleDrawerScroll(was, of: showing) }
            }
            return
        }
        guard drawerBuiltFor == showing, view.bounds.width > 0 else { return }
        layOutDrawer()
        if let typing = was.typing, typing.box.view.superview === drawerDocument, !drawerGoesToAnswer {
            scrollDrawer(to: typing.box.view.frame.minY - typing.at)
        } else {
            scrollDrawer(to: was.y)
        }
        if answerBox != nil, drawerGoesToAnswer {
            if drawerLoaded { drawerGoesToAnswer = false }
            focusAnswer()
        }
        revealOpened()
    }

    /// Twice: a wrapping row learns its height in the first pass.
    private func layOutDrawer() {
        drawerOverlay.layoutSubtreeIfNeeded()
        drawerOverlay.layoutSubtreeIfNeeded()
    }

    private func scrollDrawer(to y: CGFloat) {
        let maxY = max(0, drawerDocument.frame.height - drawerScroll.contentView.bounds.height)
        drawerScroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), maxY)))
        drawerScroll.reflectScrolledClipView(drawerScroll.contentView)
    }

    private func focusAnswer() {
        guard let box = answerBox else { return }
        view.window?.makeFirstResponder(box.textView)
        revealAnswer()
    }

    /// Scrolls the drawer no more than it takes to show the box and its buttons.
    private func revealAnswer() { reveal(answerBox, answerButtons) }

    private func reveal(_ box: QueueAnswerBox?, _ row: NSView?) {
        guard let box, let row else { return }
        layOutDrawer()
        let shown = drawerScroll.contentView.bounds
        let top = box.view.frame.minY - 8
        let bottom = row.convert(row.bounds, to: drawerDocument).maxY + 8
        if top < shown.minY || bottom - top > shown.height {
            scrollDrawer(to: top)
        } else if bottom > shown.maxY {
            scrollDrawer(to: bottom - shown.height)
        }
    }

    /// Sends what's in the box to the worker. It's emptied once cortlandd took it.
    func sendAnswer() {
        guard let id = drawerId, let box = answerBox, !box.isSending else { return }
        let text = box.trimmed
        guard !text.isEmpty else { return focusAnswer() }
        guard let pane = drawerItem?["pane"]?.stringValue, !pane.isEmpty else {
            box.problem = canResume(drawerItem ?? [:]) ? "The worker's pane is gone: resume or retry it instead."
                : "The worker's pane is gone: retry instead."
            return rebuild()
        }
        let question = box.question
        box.startSending()
        rebuild()
        model.message(paneId: pane, text: text, draftOf: box.from == nil ? "" : id, draftBy: box.from?.by ?? "") { [weak self] ok, error in
            box.finishSending(text, question: question, ok: ok, error: error)
            guard let self else { return }
            if ok {
                self.say("Sent to the worker.", false)
            } else if self.answerBox !== box {
                self.say(error, true)
            }
            self.rebuild()
        }
    }

    // MARK: - The lead's answers, and Overrule…

    /// What was answered, by whom, and the question under each.
    private func answersView(_ answers: [Object], wide: Bool) -> NSView {
        let views = answers.map { a -> NSView in
            func get(_ k: String) -> String { a[k]?.stringValue ?? "" }
            let kind = get("kind"), text = get("text"), drafted = get("drafted_by")
            let said = switch kind {
            case "answer" where get("by") == "you":
                drafted.isEmpty ? "Answered by you: \(text)" : "Answered by you, drafted by \(QueueDraft.name(drafted)): \(text)"
            case "answer": "Answered by lead: \(text)"
            case "escalate": "Escalated by lead: \(text)"
            case "overrule": "Overruled by you: \(text)"
            default: text
            }
            var lines = [QueueUI.label(said, style: .body, wide: wide, weight: kind == "overrule" ? .semibold : nil)]
            let question = get("question").trimmingCharacters(in: .whitespacesAndNewlines)
            if !question.isEmpty {
                let asked = QueueUI.label("Asked: \(question)", style: .secondary, wide: wide, color: AppTheme.secondaryText)
                asked.maximumNumberOfLines = 3
                asked.cell?.truncatesLastVisibleLine = true
                lines.append(asked)
            }
            return Self.filling(QueueUI.vstack(lines, spacing: 3))
        }
        return Self.filling(QueueUI.vstack(views, spacing: 9))
    }

    /// Each of its views as wide as the stack.
    private static func filling(_ stack: NSStackView) -> NSStackView {
        for v in stack.arrangedSubviews { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    /// The worker works on the lead's answer, or waits again. In review, Send back… carries a correction.
    private func canOverrule(_ it: Object) -> Bool {
        !drawerReadOnly && ["running", "blocked"].contains(it["state"]?.stringValue ?? "")
            && (it["answers"]?.arrayValue ?? []).contains {
                let a = $0.objectValue ?? [:]
                return a["kind"]?.stringValue == "answer" && a["by"]?.stringValue != "you"
            }
    }

    /// Overrule…, or its box in its place.
    private func overruleViews(_ id: String, _ box: QueueAnswerBox?, wide: Bool) -> [NSView] {
        let root = drawerRoot
        guard let box else {
            return [QueueUI.buttons([queueButton("Overrule\u{2026}", wide: wide) { [weak self] in self?.openCorrection(id, in: root) }])]
        }
        let slot = NSView()
        slot.translatesAutoresizingMaskIntoConstraints = false
        correctionSlot = slot
        let send = queueButton("Send correction", primary: true, wide: wide) { [weak self] in self?.sendCorrection() }
        send.toolTip = "Send it to the worker (\u{2318}\u{21A9})"
        let cancel = queueButton("Cancel", wide: wide) { [weak self] in
            self?.boxes.closeCorrection(root: root, id: id)
            self?.rebuild()
        }
        for b in [send, cancel] { b.isEnabled = !box.isSending }
        let row = QueueUI.buttons([send, cancel])
        correctionButtons = row
        return [slot] + (box.problem.isEmpty ? [] : [QueueUI.label(box.problem, style: .secondary, wide: wide, color: AppTheme.error)]) + [row]
    }

    private func openCorrection(_ id: String, in root: String) {
        let box = boxes.openCorrection(root: root, id: id), other = box.panel
        box.panel = self
        model.whenLetGo { [weak self] in
            self?.rebuild()
            self?.focusCorrection()
            // Open in another panel's drawer: it came here with its text, and that one has the button again.
            if let other, other !== self { other.rebuild() }
        }
    }

    /// The item's open box, for this panel's drawer; nil while another panel's shows it.
    private func claimCorrectionBox(_ id: String) -> QueueAnswerBox? {
        guard let box = boxes.correction(root: drawerRoot, id: id) else { return nil }
        if let other = box.panel, other !== self, other.correctionBox === box { return nil }
        box.panel = self
        box.onResize = { [weak self] in self?.revealCorrection() }
        box.textView.onSend = { [weak self] in self?.sendCorrection() }
        box.textView.onCancel = { [weak self] in self?.closeDrawer() }
        return box
    }

    private func focusCorrection() {
        guard let box = correctionBox else { return }
        view.window?.makeFirstResponder(box.textView)
        revealCorrection()
    }

    private func revealCorrection() { reveal(correctionBox, correctionButtons) }

    /// Sends the correction to the worker. Its box closes once cortlandd took it.
    func sendCorrection() {
        guard let id = drawerId, let box = correctionBox, !box.isSending else { return }
        let text = box.trimmed, root = drawerRoot, boxes = boxes
        guard !text.isEmpty else { return focusCorrection() }
        box.startSending()
        rebuild()
        model.request(["action": "queue_overrule", "id": id, "text": text, "cwd": root]) { [weak self] ok, _, error in
            box.finishSending(text, question: nil, ok: ok, error: error)
            // What was typed since stays, in its box.
            if ok, box.trimmed.isEmpty { boxes.closeCorrection(root: root, id: id) }
            self?.say(ok ? "Sent to the worker as a correction." : error, !ok)
        }
    }

    /// The drawer's Evidence: images as thumbnails in a wrapping row, every other file a line.
    private func evidenceViews(_ files: [Object], wide: Bool) -> [NSView] {
        var content: [NSView] = []
        var thumbs: [NSView] = []
        var lines: [NSView] = []
        for f in files {
            let path = f["path"]?.stringValue ?? ""
            let name = f["name"]?.stringValue ?? (path as NSString).lastPathComponent
            let kind = f["kind"]?.stringValue ?? "file"
            if kind == "image" {
                let thumb = QueueEvidenceThumb(path: path, name: name, wide: wide)
                thumb.onClick = { [weak self] in self?.openEvidence(path, name: name) }
                thumbs.append(thumb)
            } else {
                let line = QueueActionButton(name) { [weak self] in self?.openEvidence(path, name: name) }
                line.identifier = NSUserInterfaceItemIdentifier("queueEvidenceFile")
                line.isBordered = false
                line.alignment = .left
                line.toolTip = path
                line.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                let para = NSMutableParagraphStyle()
                para.lineBreakMode = .byTruncatingMiddle
                line.attributedTitle = NSAttributedString(string: name, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: QueueTextStyle.body.size(wide: wide), weight: .regular),
                    .foregroundColor: AppTheme.accent,
                    .paragraphStyle: para,
                ])
                lines.append(line)
            }
        }
        if !thumbs.isEmpty { content.append(QueueFlowView(views: thumbs, hSpacing: 10, vSpacing: 10)) }
        return content + lines
    }

    private static func viewerPictures(_ it: Object) -> [QueuePictureViewer.Picture] {
        pictures(it).map { f in
            let path = f["path"]?.stringValue ?? ""
            return .init(path: path, name: f["name"]?.stringValue ?? (path as NSString).lastPathComponent)
        }
    }

    /// A picture opens in the viewer, among all of the item's; a real video in the Mac's
    /// app for its type; everything else in Cortland's editor.
    ///
    /// A sandboxed worker wrote the file, so the file never picks the app: `open(_:)` and
    /// `urlForApplication(toOpen: URL)` give an executable to Terminal, outside the sandbox, and obey
    /// the `com.apple.LaunchServices.OpenWith` attribute, which a worker can set on any file.
    func openEvidence(_ path: String, name: String) {
        let pictures = Self.viewerPictures(drawerItem ?? [:])
        if let at = pictures.firstIndex(where: { $0.path == path }) {
            guard let window = view.window else { return }
            viewer?.close()
            viewer = QueuePictureViewer(pictures, at: at, over: window)
            viewer?.onClose = { [weak self] in self?.viewer = nil }
            return
        }
        if case .success(let video) = Queue.evidenceVideo(Queue.queueDir(drawerRoot), drawerId ?? "", name),
           let type = UTType(filenameExtension: (name as NSString).pathExtension),
           let app = NSWorkspace.shared.urlForApplication(toOpen: type) {
            openFileInApp(URL(fileURLWithPath: video), app)
        } else {
            delegate?.queuePanel(openFile: path)
        }
    }

    /// Scrolls the drawer no more than it takes to show what a link just opened,
    /// from its top when it's taller than the drawer.
    private func revealOpened() {
        guard let part = drawerReveals else { return }
        drawerReveals = nil
        guard let opened = Self.find(NSUserInterfaceItemIdentifier("queueVerifiedContent-\(part)"), in: drawerContent) else { return }
        let shown = drawerScroll.contentView.bounds, at = opened.convert(opened.bounds, to: drawerDocument)
        if at.maxY + 8 > shown.maxY { scrollDrawer(to: min(at.maxY + 8 - shown.height, at.minY - 32)) }
    }

    // MARK: - Actions

    // Every one goes to the repository of what was clicked: a card's is the one
    // shown, the drawer's its own item's. The panel can move to another before
    // a dialog is closed or an answer is back.

    /// One action on one item or stack; failures are said.
    func act(_ action: String, _ id: String, in root: String? = nil) {
        let root = root ?? model.root
        guard action == "queue_ready" || action == "queue_unready" else { return request(["action": action, "id": id], in: root) }
        model.changeReady(action, id, in: root) { [weak self] error in
            guard let self else { return }
            if !error.isEmpty { return self.say(error, true) }
            // The drawer's record may be from before: it shows the state the list has now.
            guard let open = self.drawerId, let listed = self.model.itemsById[open] else { return }
            self.drawerReadShown = self.drawerReads
            for key in ["state", "unready"] { self.drawerItem?[key] = listed[key] }
        }
    }

    private func request(_ r: [String: Any], in root: String) {
        requestOnce(r, in: root) { [weak self] ok, _, error in
            if !ok { self?.say(error, true) }
        }
    }

    private func isWorking(_ action: String, _ id: String) -> Bool { working.contains("\(action) \(id)") }

    /// A card's or the drawer's request: until cortlandd answers, the same
    /// action on the same item isn't sent again.
    private func requestOnce(_ r: [String: Any], in root: String, done: @escaping @MainActor (Bool, Object, String) -> Void) {
        let key = "\(r["action"] as? String ?? "") \(r["id"] as? String ?? r["fix_of"] as? String ?? "")"
        guard working.insert(key).inserted else { return }
        model.request(r.merging(["cwd": root]) { $1 }) { [weak self] ok, res, error in
            self?.working.remove(key)
            done(ok, res, error)
        }
    }

    /// Its worker again, in its own conversation.
    private func resume(_ id: String, in root: String? = nil) {
        guard !isWorking("queue_resume", id) else { return }
        say("Resuming \(id)'s worker\u{2026}", false)
        requestOnce(["action": "queue_resume", "id": id], in: root ?? model.root) { [weak self] ok, _, error in
            self?.say(ok ? "Resumed \(id)'s worker in its conversation." : error, !ok)
        }
    }

    /// Runs an item's checks again.
    private func recheck(_ id: String, in root: String? = nil) {
        requestOnce(["action": "queue_recheck", "id": id], in: root ?? model.root) { [weak self] ok, _, error in
            self?.say(ok ? "\(id)'s checks run again." : error, !ok)
        }
    }

    // MARK: - Drop asks twice

    private static let dropText = "Drop", dropAgainText = "Click again to drop", notDroppedText = "Not dropped"

    /// Drop, as wide as its longest text from the start: its second click lands where the first did.
    private func dropButton(_ place: DropPlace, wide: Bool) -> QueueActionButton {
        let asked = drops[place], armed = asked?.armed == true
        let b = queueButton(asked == nil ? Self.dropText : armed ? Self.dropAgainText : Self.notDroppedText,
                            primary: armed, danger: true, wide: wide) { [weak self] in self?.dropClicked(place) }
        b.ignoresDoubleClicks = true
        let widths = [Self.dropText, Self.dropAgainText, Self.notDroppedText].map {
            queueButton($0, primary: true, danger: true, wide: wide) {}.fittingSize.width
        }
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(widths.max() ?? 0)).isActive = true
        return b
    }

    /// The first click arms it for `dropWait`; the second drops the item.
    private func dropClicked(_ place: DropPlace) {
        if drops[place]?.armed == true {
            drops[place] = nil
            rebuild()
            return drop(place)
        }
        dropClicks += 1
        let click = dropClicks
        drops[place] = (true, click)
        rebuild()
        dropAfter(dropWait, place, click) { panel in
            panel.drops[place] = (false, click)
            panel.dropAfter(panel.dropLapsedTime, place, click) { $0.drops[place] = nil }
        }
    }

    /// Later, unless that Drop was clicked or disarmed since.
    private func dropAfter(_ time: TimeInterval, _ place: DropPlace, _ click: Int, _ change: @escaping @MainActor (QueuePanelViewController) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + time) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.drops[place]?.click == click else { return }
                change(self)
                self.rebuild()
            }
        }
    }

    private func disarmDrawersDrop() { drops = drops.filter { !$0.key.inDrawer } }

    private func drop(_ place: DropPlace) {
        requestOnce(["action": "queue_drop", "id": place.id], in: place.root) { [weak self] ok, _, error in
            guard let self else { return }
            guard ok else { return self.say(error.isEmpty ? "Couldn't drop \(place.id)." : "Couldn't drop \(place.id): \(error)", true) }
            if self.drawerId == place.id, self.drawerRoot == place.root { self.closeDrawer() }
        }
    }

    func toggleRunner() {
        model.request(["action": model.runnerOn ? "queue_stop" : "queue_start", "cwd": model.root]) { [weak self] ok, _, error in
            if !ok { self?.say(error, true) }
        }
    }

    func addItem() {
        model.request(["action": "queue_template"]) { [weak self] ok, res, error in
            if ok, let file = res["file"]?.stringValue { self?.delegate?.queuePanel(openFile: file) } else { self?.say(error, true) }
        }
    }

    private static func takesFix(_ it: Object) -> Bool { ["review", "done"].contains(it["state"]?.stringValue ?? "") }

    /// Add fix: a draft for a bug found in the item, opened in the drawer, and its file in the editor.
    private func addFix(_ id: String, title: String, in root: String) {
        let text = "Describe the bug found in \(id) (\(title)) and how to tell it's fixed."
        requestOnce(["action": "queue_add", "fix_of": id, "text": text], in: root) { [weak self] ok, res, error in
            guard let self else { return }
            guard ok else { return self.say(error, true) }
            if let fix = res["id"]?.stringValue, self.model.shows(root) { self.openDrawer(fix) }
            if let file = res["file"]?.stringValue { self.delegate?.queuePanel(openFile: file) }
        }
    }

    func planWithAgent() {
        // `root` is the last one's while the panel switches.
        let dir = model.root.isEmpty || model.isSwitching ? model.directory : model.root
        guard dir.hasPrefix("/") else { return say("Focus a pane in a git repository first.", true) }
        delegate?.queuePanel(openAgentIn: dir, argv: model.planAgentArgv(), title: "Plan work")
    }

    /// New lead: an agent that takes over all that `pane` led, of which `id` is one.
    /// The click shows until the list and the drawer both have what became of it.
    private func newLead(_ id: String, for pane: String, in root: String) {
        guard newLeads[pane] != "" else { return }
        newLeads[pane] = ""
        rebuild()
        model.request(["action": "queue_new_lead", "id": id, "cwd": root]) { [weak self] ok, _, error in
            guard let self else { return }
            guard ok else {
                self.newLeads[pane] = error
                return self.rebuild()
            }
            self.model.readAnew { [weak self] in
                self?.readDrawer { [weak self] in
                    self?.newLeads[pane] = nil
                    self?.rebuild()
                }
            }
        }
    }

    /// Fix with an agent: opens the agent cortlandd answers with in a new tab,
    /// or goes to the one that's open already.
    func startFix(_ id: String, title: String, in root: String? = nil) {
        guard startingFix.insert(id).inserted else { return }
        let root = root ?? model.root, key = tryKey(id, in: root), action = nextAction(id)
        failedTries[key] = nil
        say("Opening an agent on its branch\u{2026}", false)
        model.request(["action": "queue_start_fix", "id": id, "cwd": root]) { [weak self] ok, res, error in
            guard let self else { return }
            self.startingFix.remove(id)
            if !ok {
                self.failedTries[key] = (action, error)
                return self.say(error, true)
            }
            self.say("", false)
            if let pane = UUID(uuidString: res["pane"]?.stringValue ?? "") {
                self.delegate?.queuePanel(goToPane: pane)
            } else {
                self.delegate?.queuePanel(openAgentIn: res["worktree"]?.stringValue ?? "",
                                          argv: (res["argv"]?.arrayValue ?? []).compactMap(\.stringValue), title: "Fix · \(title)")
            }
        }
    }

    /// Refresh: asks origin and GitHub about a unit's PR now.
    func refreshPr(_ unit: String, in root: String? = nil) {
        guard checkingPr.insert(unit).inserted else { return }
        rebuild()
        let r: [String: Any] = Queue.isStackId(unit) ? ["action": "queue_list", "stack": unit] : ["action": "queue_show", "id": unit]
        model.request(r.merging(["refresh": true, "cwd": root ?? model.root]) { $1 }) { [weak self] ok, _, error in
            guard let self else { return }
            self.checkingPr.remove(unit)
            if ok { self.rebuild() } else { self.say(error, true) }
        }
    }

    /// Send back…: its box starts from what queue_show has, read once unless the
    /// drawer holds it already. One at a time, until the box is closed.
    func sendBack(_ id: String, in root: String? = nil) {
        guard sendingBack == nil, !isWorking("queue_send_back", id) else { return }
        sendingBack = id
        let root = root ?? model.root
        let listed = model.itemsById[id] ?? [:]
        func ask(_ item: Object) {
            let message = Queue.leadSendBackText(item).isEmpty ? "What should the worker change?"
                : "What should the worker change? Proposed by the lead, not sent: edit it, then send."
            askFeedback("Send back \(id)", message, Queue.sendBackText(item)) { [weak self] text in
                guard let self else { return }
                self.sendingBack = nil
                self.rebuild()
                guard let text, !text.isEmpty else { return }
                self.requestOnce(["action": "queue_send_back", "id": id, "text": text], in: root) { [weak self] ok, _, error in
                    if !ok { self?.say(error, true) }
                }
            }
        }
        if drawerId == id, drawerLoaded, let item = drawerItem { return ask(item) }
        rebuild()
        // A read that fails still opens the box, from what the list has.
        model.show(id, in: root) { item, _ in ask(item ?? listed) }
    }

    func askAgent(_ id: String, in root: String? = nil, another: Bool) {
        let root = root ?? model.root
        boxes.box(root: root, id: id).asked()
        model.askAgent(id, in: root, another: another) { [weak self] error in
            guard let self else { return }
            guard self.drawerId == id, let box = self.answerBox else {
                if !error.isEmpty { self.say(error, true) }
                return
            }
            box.problem = error
            if error.isEmpty {
                // A read under way may be from before the ask.
                self.drawerReadShown = self.drawerReads
                self.drawerItem?["draft"] = self.model.itemsById[id]?["draft"]
            }
            self.rebuild()
        }
    }

    /// A question is answered in its drawer's box, from the draft the card
    /// shows, else the lead's reply; what else a worker waits on, in a dialog.
    func answer(_ id: String, pane: String) {
        if model.itemsById[id]?["blocked_kind"]?.stringValue == "question" {
            let item = model.itemsById[id] ?? [:]
            if let start = model.draft(id).shown ?? QueueLeadAdvice(item["lead_advice"]?.objectValue)?.reply {
                let box = boxes.box(root: model.root, id: id), question = item["question_at"]?.stringValue ?? ""
                box.want(question: question, key: start.key)
                // The card has it already: it's there to send before queue_show is back.
                if !question.isEmpty { box.sync(question: question, offers: [start]) }
            }
            return openDrawer(id, toAnswer: true)
        }
        let key = "pane_message \(id)"
        guard !working.contains(key), let text = askText("Answer \(id)", "Your answer goes to its worker.", ""), !text.isEmpty else { return }
        working.insert(key)
        model.message(paneId: pane, text: text) { [weak self] ok, error in
            self?.working.remove(key)
            self?.say(ok ? "Sent to the worker." : error, !ok)
        }
    }

    /// Shows the drawer's `⋯` overflow menu. With Change lead alone it opens once
    /// the leads are read, and not when they can't be. In review and done it
    /// opens at once, with Add fix, and while the agent reviews Decide without
    /// the reviewer; Change lead can be opened there once the leads are in.
    private func showDrawerMoreMenu(for it: Object, id: String) {
        let menu = NSMenu(title: "More")
        let changeLead = NSMenuItem(title: "Change lead", action: nil, keyEquivalent: "")
        changeLead.isEnabled = false
        let canAddFix = Self.takesFix(it), isDone = it["state"]?.stringValue == "done"
        if agentReviews(it) {
            let decide = NSMenuItem(title: "Decide without the reviewer", action: #selector(decideItemPicked(_:)), keyEquivalent: "")
            decide.target = self
            decide.representedObject = [id, drawerRoot]
            decide.toolTip = "Stops the reviewer (its pane closes), then Accept and Send back are yours"
            menu.addItem(decide)
        }
        if !isDone { menu.addItem(changeLead) }
        if canAddFix {
            let fix = NSMenuItem(title: "Add fix", action: #selector(addFixPicked(_:)), keyEquivalent: "")
            fix.target = self
            fix.representedObject = [id, it["title"]?.stringValue ?? "", drawerRoot]
            fix.toolTip = "Adds a draft item for a bug found in this one, for you to describe"
            menu.addItem(fix)
        }
        if !isDone {
            // The menu that's open when the leads are in, if it was opened again meanwhile.
            changeLeadItem = changeLead
            withLeadMenu(id, in: drawerRoot, isStack: !(it["stack"]?.stringValue ?? "").isEmpty, lead: it["lead"]?.stringValue ?? "",
                         while: { [weak self] in self?.drawerId == id }) { [weak self] leadMenu in
                guard let self, let leadMenu, let item = canAddFix ? self.changeLeadItem : changeLead else { return }
                item.submenu = leadMenu
                item.isEnabled = true
                if !canAddFix { self.popUpMore(menu) }
            }
        }
        if canAddFix { popUpMore(menu) }
    }

    /// Under the button the drawer has now: it may have been rebuilt since the click.
    private func popUpMore(_ menu: NSMenu) {
        layOutDrawer()
        if let anchor = Self.find(Self.drawerMoreId, in: drawerContent) { popUp(menu, anchor) }
    }

    @objc private func addFixPicked(_ sender: NSMenuItem) {
        guard let parts = sender.representedObject as? [String], parts.count == 3 else { return }
        addFix(parts[0], title: parts[1], in: parts[2])
    }

    /// The Change lead menu of an item or stack whose lead is `lead`, from
    /// `queue_lead_panes`, matching Linux; `show` gets it if `stillWanted` once
    /// they're back, or nil when they can't be read, which is said.
    private func withLeadMenu(_ id: String, in root: String, isStack: Bool, lead currentLead: String, while stillWanted: @escaping () -> Bool,
                              show: @escaping (NSMenu?) -> Void) {
        requestOnce(["action": "queue_lead_panes", "id": id], in: root) { [weak self] ok, res, error in
            guard let self, stillWanted(), self.view.window != nil else { return }
            guard ok else {
                self.say(error, true)
                return show(nil)
            }
            let panes = (res["panes"]?.arrayValue ?? []).compactMap(\.objectValue)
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
                    item.representedObject = [id, paneId, label, root]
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
            noneItem.representedObject = [id, "none", "None", root]
            if currentLead.isEmpty || currentLead == "none" {
                noneItem.state = .on
                noneItem.isEnabled = false
            }
            leadMenu.addItem(noneItem)
            show(leadMenu)
        }
    }

    private static let drawerMoreId = NSUserInterfaceItemIdentifier("queueDrawerMore")

    private static func find(_ id: NSUserInterfaceItemIdentifier, in v: NSView) -> NSView? {
        if v.identifier == id { return v }
        for sub in v.subviews { if let found = find(id, in: sub) { return found } }
        return nil
    }

    @objc private func decideItemPicked(_ sender: NSMenuItem) {
        guard let parts = sender.representedObject as? [String], parts.count == 2 else { return }
        requestOnce(["action": "queue_decide", "id": parts[0]], in: parts[1]) { [weak self] ok, _, error in
            self?.say(ok ? "Stopped the reviewer: \(parts[0]) is yours to decide." : error, !ok)
        }
    }

    @objc private func leadMenuItemPicked(_ sender: NSMenuItem) {
        guard let parts = sender.representedObject as? [String], parts.count == 4 else { return }
        assignLead(parts[0], in: parts[3], pane: parts[1], label: parts[2])
    }

    func assignLead(_ id: String, in root: String? = nil, pane: String, label: String = "") {
        model.request(["action": "queue_set_lead", "id": id, "pane": pane, "cwd": root ?? model.root]) { [weak self] ok, res, error in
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
        let root = model.root
        guard let lead = askText("Set lead of \(id)", "A pane id or name (none for no lead).", ""), !lead.isEmpty else { return }
        assignLead(id, in: root, pane: lead)
    }

    /// Preview update: cortlandd checks everything and pushes nothing. The
    /// card then says what it found, with Update PR and Cancel.
    private func previewPush(_ id: String, expect: [String: String], in root: String) {
        guard previewing.insert(id).inserted else { return }
        previewProblems[id] = nil
        failedTries[tryKey(id, in: root)] = nil
        rebuild()
        let r: [String: Any] = ["action": "queue_stack_pr", "id": id, "preview": true, "cwd": root]
        model.request(r.merging(expect) { $1 }) { [weak self] ok, res, error in
            guard let self else { return }
            self.previewing.remove(id)
            if ok {
                func text(_ key: String) -> String { res[key]?.stringValue ?? "" }
                let remote = text("remote_head"), found = text("foreign_note")
                self.pushPreview = PushPreview(
                    stack: id, expect: expect.merging(["expect_remote": remote]) { $1 },
                    note: found.isEmpty ? "Update PR would move \(text("pr_branch")) from \(remote.prefix(7)) to "
                        + "\(text("commit").prefix(7))." : found)
            } else {
                self.previewProblems[id] = error
            }
            self.settlePreview()
            self.rebuild()
        }
    }

    /// A preview is over once its unit has no ready card (a fix holds it) or the
    /// card has another commit to publish; a failed one's problem, once the
    /// card's next step is another. One with no card stays while its drawer is open.
    private func settlePreview() {
        var next: [String: Object] = [:]
        for c in (model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue) where c["role"]?.stringValue == "stack_ready" {
            next[c["id"]?.stringValue ?? ""] = c["next"]?.objectValue ?? [:]
        }
        let inDrawer = drawerUnit
        previewProblems = previewProblems.filter {
            next[$0.key].map { $0["action"]?.stringValue == "preview_push" } ?? ($0.key == inDrawer)
        }
        guard let p = pushPreview else { return }
        let commit = next[p.stack]?["expect_commit"]?.stringValue
        if (next[p.stack] == nil && p.stack != inDrawer) || (commit != nil && commit != p.expect["expect_commit"]) { pushPreview = nil }
    }

    /// The action of a unit's next step; empty when that isn't known.
    private func nextAction(_ unit: String) -> String { unitStep(unit)?["next"]?.objectValue?["action"]?.stringValue ?? "" }

    /// A try that failed is over once its unit's next step is another (its PR is
    /// there, or an agent is at the fix), or it has none any more.
    private func settleTries() {
        guard model.loaded, model.error.isEmpty, !model.isSwitching else { return }
        failedTries = failedTries.filter { key, tried in
            let unit = key.components(separatedBy: "\n").last ?? ""
            guard key == tryKey(unit, in: model.root) else { return true }
            guard unitStep(unit) != nil else { return unit == drawerUnit }
            return [tried.action, "publishing"].contains(nextAction(unit))
        }
    }

    func publish(_ r: [String: Any], in root: String? = nil) {
        let root = root ?? model.root
        let id = r["id"] as? String ?? "", key = tryKey(id, in: root), action = nextAction(id)
        guard !isWorking("queue_stack_pr", id) else { return }
        if pushPreview?.stack == id { pushPreview = nil }
        previewProblems[id] = nil
        failedTries[key] = nil
        say("Pushing the branch and opening its pull request\u{2026}", false)
        requestOnce(r, in: root) { [weak self] ok, res, error in
            guard let self else { return }
            if !ok {
                self.failedTries[key] = (action, error)
                return self.say(error, true)
            }
            if let url = res["url"]?.stringValue, let u = URL(string: url) { self.openURL(u) }
            self.say("Opened the pull request for \(res["branch"]?.stringValue ?? "").", false)
        }
    }

    func stackDiff(_ id: String) {
        requestOnce(["action": "queue_stack_diff", "id": id], in: model.root) { [weak self] ok, res, error in
            guard let self else { return }
            guard ok, let wt = res["worktree"]?.stringValue else { return self.say(error, true) }
            self.delegate?.queuePanel(openDiff: wt, base: res["base"]?.stringValue ?? "")
        }
    }

    /// An item's worker and its reviewer, as many as are running.
    private func itemPanes(_ it: Object) -> [UUID] {
        ["pane", "reviewer_pane"].compactMap { it[$0]?.stringValue.flatMap(UUID.init(uuidString:)) }
    }

    /// Open: the item's worker and reviewer together in one tab, or the tab
    /// they're already in.
    func openItem(_ id: String, _ item: Object? = nil) {
        guard let it = item ?? model.itemsById[id] else { return }
        let panes = itemPanes(it)
        let title = it["title"]?.stringValue ?? id
        guard !panes.isEmpty else { return say("No worker of \(title) is running.", true) }
        if delegate?.queuePanel(openStackTab: "Queue · \(title)", panes: panes) != true {
            say("No worker of \(title) could be opened.", true)
        }
    }

    // MARK: - Asking for text

    /// Send back's sheet: a wrapping, scrolling box of several paragraphs.
    /// Return starts a new line there, so Send is \u{2318}\u{21A9}.
    static func feedbackAlert(_ title: String, _ message: String, _ initial: String) -> (NSAlert, NSTextView) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let send = alert.addButton(withTitle: "Send")
        send.keyEquivalentModifierMask = .command
        send.toolTip = "\u{2318}\u{21A9}"
        alert.addButton(withTitle: "Cancel")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 480, height: 260)
        scroll.borderType = .bezelBorder
        let text = scroll.documentView as! NSTextView
        text.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        text.isRichText = false
        text.allowsUndo = true
        text.textContainerInset = NSSize(width: 2, height: 4)
        text.string = initial
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = text
        return (alert, text)
    }

    static func alertText(_ title: String, _ message: String, _ initial: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        let field = answerField(initial)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The box to type in, taller when the text it starts with needs it.
    static func answerField(_ initial: String) -> NSTextField {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        field.stringValue = initial
        field.lineBreakMode = .byWordWrapping
        field.usesSingleLineMode = false
        let needs = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 320, height: 10_000)).height ?? 0
        field.frame.size.height = min(max(80, ceil(needs)), 400)
        return field
    }
}
