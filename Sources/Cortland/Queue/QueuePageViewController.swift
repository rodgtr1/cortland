import Cocoa
import CortlandCore
import CortlandDaemonProtocol

/// The full-width queue: what needs you in every repository in one grid, then
/// a section for each with its runner, + Add, tracks and loose items, then
/// their past runs. A repository folds to a short row for each piece of work (docs/queue.md in the Linux repository, "Every repository
/// on one page"; src/QueuePage.qml there). With two or more, each section is a panel.
///
/// Each repository has a QueuePanelViewController of its own, whose folder
/// never changes. It makes the cards, section and past runs that show here
/// among the others', and has its drawer over them, so what's pressed on any
/// of them goes to that repository. Nothing here follows the focused pane.
@MainActor
final class QueuePageViewController: NSViewController, QueuePressHolder {
    /// One repository on the page.
    final class Repo {
        let panel: QueuePanelViewController
        /// The folder it was opened with.
        let directory: String
        /// Its root once known, kept while it can't be read.
        fileprivate(set) var root: String
        fileprivate var wasRead = false
        /// The last thing an action here said.
        fileprivate var notice = ""

        fileprivate init(panel: QueuePanelViewController, directory: String) {
            self.panel = panel
            self.directory = directory
            root = directory
        }
    }

    weak var delegate: QueuePanelDelegate? {
        didSet { repos.forEach { $0.panel.delegate = delegate } }
    }
    let overview: QueueOverviewModel
    /// What the page was opened for: that repository comes first.
    private(set) var directory: String
    /// In the page's order.
    private(set) var repos: [Repo] = []
    private(set) var pastOpen = false
    /// What was last said for a repository that then left the page, with its
    /// name; until something else is said, or opened.
    private var lastWord = ""

    /// The folded repositories, by root, and where they're kept.
    private var folded: Set<String>
    private let foldFile: URL

    private let send: QueuePanelModel.Send
    /// The sidebar's queue: a repository it has read already shows at once.
    private weak var sidebar: QueuePanelModel?
    private let now: () -> Date
    private var isActive = false
    /// Several repositories change at once: the page is put together after the last.
    private var isGathering = false
    private var lastWide: Bool?
    private var themeObserver: ThemeObserver?

    private let scroll = NSScrollView()
    private let document = QueueFlippedView()
    private let content = QueueUI.vstack([])
    private var margins: [NSLayoutConstraint] = []
    private let plans = QueueUI.vstack([])
    private let cards = QueueFlowView(views: [], hSpacing: 12, vSpacing: 12)
    private let sections = QueueUI.vstack([])

    init(directory: String, sidebar: QueuePanelModel? = nil, send: @escaping QueuePanelModel.Send = QueuePanelModel.liveSend,
         now: @escaping () -> Date = Date.init, foldFile: URL = QueueFoldStore.defaultFileURL) {
        self.directory = directory
        self.sidebar = sidebar
        self.foldFile = foldFile
        folded = QueueFoldStore.load(from: foldFile)
        self.send = send
        self.now = now
        overview = QueueOverviewModel(send: send)
        super.init(nibName: nil, bundle: nil)
        overview.onChange = { [weak self] in self?.sync() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = QueuePageRootView()
        root.wantsLayer = true
        root.onShown = { [weak self] in self?.updateActivity() }
        view = root

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        content.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        cover(root, with: scroll)
        margins = [
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            document.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ]
        NSLayoutConstraint.activate(margins + [
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        sections.identifier = NSUserInterfaceItemIdentifier("queueFullWidth-section-repositories")
        themeObserver = ThemeObserver { [weak self] in self?.arrange() }
        sync()
    }

    private func cover(_ root: NSView, with sub: NSView) {
        sub.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sub)
        NSLayoutConstraint.activate([
            sub.topAnchor.constraint(equalTo: root.topAnchor),
            sub.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sub.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sub.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if let lastWide, lastWide != isWide { arrangeSoon() }
    }

    /// Esc closes the drawer, wherever the keys are.
    override func cancelOperation(_ sender: Any?) {
        repos.first { $0.panel.drawerId != nil }?.panel.closeDrawer()
    }

    // MARK: - What it reads

    /// Off once its tab is closed. While on, it reads only when it's in view.
    func setActive(_ on: Bool) {
        isActive = on
        updateActivity()
    }

    private var isShown: Bool { isActive && isViewLoaded && view.window != nil && !view.isHiddenOrHasHiddenAncestor }

    private func updateActivity() {
        overview.active = isShown
        repos.forEach { $0.panel.setActive(isShown) }
    }

    /// A press anywhere: until it's let go no queue is shown anew, so nothing
    /// moves away under it.
    func queuePress(_ on: Bool) {
        repos.forEach { $0.panel.model.setHeld(on) }
        overview.setHeld(on)
    }

    func queueDrag() {
        repos.forEach { $0.panel.model.holdOn() }
        overview.holdOn()
    }

    var queueCovers: [NSView] { repos.flatMap(\.panel.queueCovers) }

    // MARK: - Which repositories, in what order

    /// Opened again, for another repository: it's first now.
    func open(for directory: String) {
        self.directory = directory
        lastWord = ""
        if isViewLoaded { sync() }
    }

    /// The panel that has `root`'s queue, added to the page if it isn't there.
    func panel(for root: String) -> QueuePanelViewController {
        _ = view
        if let repo = repo(for: root) { return repo.panel }
        let repo = add(root)
        syncSoon()
        return repo.panel
    }

    private func repo(for folder: String) -> Repo? {
        let clean = Verify.cleanPath(folder)
        return repos.first { Verify.cleanPath($0.directory) == clean } ?? repos.first { Verify.cleanPath($0.root) == clean }
    }

    private func add(_ folder: String) -> Repo {
        let model = QueuePanelModel(repository: folder, send: send)
        model.now = now
        if let sidebar { model.start(from: sidebar) }
        let panel = QueuePanelViewController(model: model, inTab: true, isPart: true)
        let repo = Repo(panel: panel, directory: folder)
        if model.loaded {
            repo.root = model.root
            repo.wasRead = true
        }
        panel.delegate = delegate
        panel.repoLabel = (folder as NSString).lastPathComponent
        panel.showPast(pastOpen)
        panel.onParts = { [weak self] in self?.arrange() }
        panel.onPress = { [weak self] in self?.queuePress($0) }
        panel.onWork = { [weak self] in self?.syncSoon() }
        panel.isFolded = isFolded(repo)
        panel.onFold = { [weak self, weak repo] in
            guard let self, let repo else { return }
            self.fold([repo], !repo.panel.isFolded)
        }
        panel.onDrawerOpened = { [weak self, weak panel] in
            self?.lastWord = ""
            // One drawer at a time.
            self?.repos.forEach { if $0.panel !== panel, $0.panel.hasDrawer { $0.panel.closeDrawer() } }
        }
        panel.onNotice = { [weak self, weak repo] text in
            repo?.notice = text
            if !text.isEmpty { self?.lastWord = "" }
            self?.arrange()
            self?.syncSoon()
        }
        panel.onHeaderInfoChanged = { [weak self, weak repo, weak model] in
            guard let self, let repo, let model else { return }
            if !model.root.isEmpty {
                repo.root = model.root
                repo.wasRead = true
                repo.panel.isFolded = self.isFolded(repo)
            }
            self.syncSoon()
        }
        repos.append(repo)
        cover(view, with: panel.view)
        panel.setActive(isShown)
        return repo
    }

    private func drop(_ repo: Repo) {
        repos.removeAll { $0 === repo }
        if !repo.notice.isEmpty { lastWord = "\(repo.panel.repoLabel): \(repo.notice)" }
        repo.panel.setActive(false)
        repo.panel.view.removeFromSuperview()
    }

    private func syncSoon() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.overview.showAgain() }
        }
    }

    /// Nothing is left open there, or its folder is gone. One that can't be read
    /// now stays, and says so.
    private func isOver(_ repo: Repo) -> Bool {
        let model = repo.panel.model
        if model.noRepository { return true }
        return model.error.isEmpty ? model.loaded && !model.hasOpenWork : !repo.wasRead
    }

    /// The page's own repository, then each other with open work, by name.
    private func sync() {
        gather {
            let first = repo(for: directory) ?? add(directory)
            // Before the first has said which repository it's in, that one isn't taken for another.
            @MainActor func holdsFirst(_ root: String) -> Bool { !first.panel.model.loaded && directory.hasPrefix(root + "/") }
            for r in overview.repos where repo(for: r.root) == nil && !holdsFirst(r.root) { _ = add(r.root) }
            let open = Set(overview.repos.map { Verify.cleanPath($0.root) }), at = Verify.cleanPath(first.root)
            for repo in repos where repo !== first && !repo.panel.isBusy {
                let root = Verify.cleanPath(repo.root)
                if root == at || (overview.loaded && !open.contains(root) && isOver(repo)) { drop(repo) }
            }
            let others = repos.filter { $0 !== first }.sorted { a, b in
                let x = (a.root as NSString).lastPathComponent.lowercased(), y = (b.root as NSString).lastPathComponent.lowercased()
                return x != y ? x < y : a.root < b.root
            }
            repos = [first] + others
            let labels = Queue.repoLabels(repos.map(\.root))
            for repo in repos { repo.panel.repoLabel = labels[repo.root] ?? (repo.root as NSString).lastPathComponent }
            let home = first.panel.model
            first.panel.isAlone = repos.count == 1 && home.loaded && home.error.isEmpty && !home.hasOpenWork
                && (overview.loaded || !overview.error.isEmpty)
            others.forEach { $0.panel.isAlone = false }
            let several = listed.count > 1
            repos.forEach { $0.panel.isPanel = several }
        }
    }

    // MARK: - Folded to compact rows

    private func isFolded(_ repo: Repo) -> Bool { folded.contains(Verify.cleanPath(repo.root)) }

    private func fold(_ some: [Repo], _ on: Bool) {
        let roots = some.map { Verify.cleanPath($0.root) }
        if on { folded.formUnion(roots) } else { folded.subtract(roots) }
        QueueFoldStore.set(roots, folded: on, in: foldFile)
        gather { some.forEach { $0.panel.isFolded = on } }
    }

    // MARK: - What shows

    /// Those with a section. Opened outside of a repository: said only when there's nothing else.
    private var listed: [Repo] { repos.count < 2 ? repos : repos.filter { !$0.panel.model.noRepository } }

    private var isWide: Bool { view.bounds.width > 0 ? view.bounds.width >= SidebarText.size(620) : true }

    private func gather(_ work: () -> Void) {
        guard !isGathering else { return work() }
        isGathering = true
        work()
        isGathering = false
        arrange()
    }

    private func arrangeSoon() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.arrange() }
        }
    }

    private func togglePast() {
        pastOpen.toggle()
        gather { repos.forEach { $0.panel.showPast(pastOpen) } }
    }

    /// Puts the page together from what each repository has made of itself. What
    /// hasn't changed stays where it is, and so does the scroll position.
    private func arrange() {
        guard !isGathering, let home = repos.first?.panel else { return }
        guard !overview.held else { return overview.showAgain() }
        if repos.contains(where: \.panel.isLayingOut) { return arrangeSoon() }
        let wide = isWide, y = scroll.contentView.bounds.minY
        lastWide = wide
        view.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        let listed = listed

        var out: [NSView] = [titleRow()]
        func say(_ text: String, _ id: String) {
            let line = QueueUI.label(text, style: .body, wide: wide, color: AppTheme.secondaryText)
            line.identifier = NSUserInterfaceItemIdentifier(id)
            out.append(line)
        }
        for repo in repos where !repo.notice.isEmpty { say("\(repo.panel.repoLabel): \(repo.notice)", "queueNotice") }
        if !lastWord.isEmpty { say(lastWord, "queueNotice") }
        if !overview.error.isEmpty { say("Can't tell what's open in other repositories: \(overview.error)", "queueOverviewError") }

        let proposed = listed.flatMap(\.panel.parts.proposals)
        if !proposed.isEmpty {
            out.append(home.sectionHead(proposed.count == 1 ? "Proposed plan" : "Proposed plans", wide: wide,
                                        tip: "Plans an agent proposed: nothing is added until you click Add."))
            out.append(plans)
        }
        let needs = listed.flatMap(\.panel.parts.cards)
        if !needs.isEmpty {
            out.append(home.sectionHead("Needs you", wide: wide))
            out.append(cards)
        }
        out.append(sections)
        if wide, listed.contains(where: \.panel.parts.hasStations) { out.append(home.trackKey(wide: wide)) }
        let past = listed.reduce(0) { $0 + ($1.panel.model.view["past"]?.arrayValue ?? []).count }
        if past > 0 {
            out.append(home.pastToggle(count: past, open: pastOpen, wide: wide) { [weak self] in self?.togglePast() })
            if pastOpen {
                if let kept = listed.lazy.compactMap({ $0.panel.retentionLine(wide: wide) }).first { out.append(kept) }
                // The newest first; those of one time in the page's order.
                out += listed.flatMap(\.panel.parts.past).enumerated()
                    .sorted { ($1.element.finished, $0.offset) < ($0.element.finished, $1.offset) }.map(\.element.view)
            }
        }

        lay(proposed, in: plans)
        cards.show(needs.filter { !$0.isQuiet }.map(\.view) + needs.filter(\.isQuiet).map(\.view),
                   fixedItemWidth: wide ? SidebarText.size(340) : .greatestFiniteMagnitude)
        lay(listed.compactMap(\.panel.parts.section), in: sections)
        lay(out, in: content)
        let gap = QueuePanelViewController.itemGap(wide: wide), before = QueuePanelViewController.sectionGap(wide: wide)
        (content.spacing, plans.spacing, sections.spacing) = (gap, gap, home.isPanel ? QueuePanelViewController.panelGap(wide: wide) : before)
        for (i, v) in out.enumerated() where i > 0 {
            content.setCustomSpacing(QueuePanelViewController.startsSection(v) ? before : gap, after: out[i - 1])
        }
        for (margin, size) in zip(margins, wide ? [18, 24, 24, 24] : [12, 12, 12, 16]) { margin.constant = CGFloat(size) }
        keepScroll(at: y)
    }

    private func titleRow() -> NSView {
        let running = repos.reduce(0) { $0 + ($1.panel.model.counts["running"]?.intValue ?? 0) }
        let needs = overview.loaded ? overview.needsYou : repos.reduce(0) { $0 + $1.panel.model.attention }
        let totals = [running == 0 ? "" : "\(running) running", needs == 0 ? "" : needs == 1 ? "1 needs you" : "\(needs) need you"]
        let right = QueueUI.label(totals.filter { !$0.isEmpty }.joined(separator: " \u{B7} "), style: .body, wide: true,
                                  color: AppTheme.secondaryText, wraps: false)
        right.identifier = NSUserInterfaceItemIdentifier("queueTotals")
        let title = QueueUI.label("Queue", size: SidebarText.size(20), weight: .semibold, color: AppTheme.primaryText, wraps: false)
        guard listed.count > 1 else { return QueueUI.headerRow(title, right) }
        title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let all = listed, on = !all.allSatisfy(\.panel.isFolded)
        let button = QueueActionButton(on ? "Fold all" : "Open all", fontSize: 13, inSidebar: true) { [weak self] in self?.fold(all, on) }
        button.identifier = NSUserInterfaceItemIdentifier("queueFoldAll")
        return QueueUI.headerRow(title, QueueUI.hstack([right, button], spacing: 14))
    }

    /// Has `stack` show these, in this order: one that's there already stays.
    private func lay(_ views: [NSView], in stack: NSStackView) {
        for old in stack.arrangedSubviews where !views.contains(where: { $0 === old }) { old.removeFromSuperview() }
        for (i, v) in views.enumerated() {
            let isNew = v.superview !== stack
            if isNew || stack.arrangedSubviews[i] !== v { stack.insertArrangedSubview(v, at: i) }
            if isNew, !(v is NSButton) { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        }
    }

    private func keepScroll(at y: CGFloat) {
        guard view.bounds.width > 0 else { return }
        // A wrapping row learns its height in one pass, and what holds it uses that in the next.
        for _ in 0..<3 { view.layoutSubtreeIfNeeded() }
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: min(y, max(0, document.frame.height - clip.bounds.height))))
        scroll.reflectScrolledClipView(clip)
    }
}

/// Says when it comes into view, or goes.
private final class QueuePageRootView: NSView {
    var onShown: (() -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onShown?()
    }
    override func viewDidHide() {
        super.viewDidHide()
        onShown?()
    }
    override func viewDidUnhide() {
        super.viewDidUnhide()
        onShown?()
    }
}
