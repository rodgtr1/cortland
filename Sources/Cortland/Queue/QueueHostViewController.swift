import Cocoa
import CortlandDaemonProtocol

/// The queue panel, in the sidebar or a tab: This repo's queue, or with All on
/// the list of every repository, an entry's drawer over it, or one repository's
/// whole queue in its place. Each repository opened from the list has a panel
/// and a model of its own, whose directory never changes, so what's done there
/// goes to that repository whichever pane has the focus.
final class QueueHostViewController: NSViewController {
    /// This repo's: it follows the focused pane.
    let here: QueuePanelViewController
    let overview: QueueOverviewModel
    let scope: QueueScope
    weak var delegate: QueuePanelDelegate? {
        didSet {
            here.delegate = delegate
            opened.values.forEach { $0.delegate = delegate }
        }
    }
    /// The header's name or count changed, or what's shown did.
    var onHeaderInfoChanged: (() -> Void)?

    /// The repository whose whole queue shows in the list's place; empty for the list.
    private(set) var repo = ""
    /// The repository whose drawer is open over the list, or about to be; empty for none.
    private(set) var over = ""

    private(set) lazy var list: QueueAllViewController = makeList()
    /// The panels of repositories opened from the list, by root. They stay, for
    /// the answers still out for them.
    private(set) var opened: [String: QueuePanelViewController] = [:]
    private var openings = 0
    private var listed: Set<String> = []
    private var isActive = false
    private let inTab: Bool
    private var themeObserver: ThemeObserver?
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    init(model: QueuePanelModel, overview: QueueOverviewModel, inTab: Bool = false, scope: QueueScope = .shared) {
        here = QueuePanelViewController(model: model, inTab: inTab)
        self.overview = overview
        self.inTab = inTab
        self.scope = scope
        super.init(nibName: nil, bundle: nil)
        wire(here)
        here.onHeaderInfoChanged = { [weak self] in self?.onHeaderInfoChanged?() }
        overview.onChange = { [weak self] in self?.overviewChanged() }
        observer = NotificationCenter.default.addObserver(forName: .queueScopeChanged, object: scope, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scopeChanged() }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        themeObserver = ThemeObserver { [weak self] in self?.applyBackground() }
        applyBackground()
        sync()
    }

    private func applyBackground() {
        if inTab { view.layer?.backgroundColor = AppTheme.windowBackground.cgColor }
    }

    /// Esc closes the drawer, wherever the keys are.
    override func cancelOperation(_ sender: Any?) {
        let shown = scope.all ? opened[repo.isEmpty ? over : repo] : here
        if let shown, shown.drawerId != nil { shown.closeDrawer() }
    }

    /// Shown: it refreshes only while true.
    func setActive(_ on: Bool) {
        isActive = on
        sync()
    }

    /// The list is showing, with or without a drawer over it.
    var showsList: Bool { scope.all && repo.isEmpty }

    /// The name of the repository shown; empty for the list.
    var repoName: String {
        guard scope.all else { return here.model.repoName }
        guard !repo.isEmpty else { return "" }
        return overview.repos.first { $0.root == repo }?.label ?? (repo as NSString).lastPathComponent
    }

    // MARK: - Going around

    /// The switch was clicked. All, with one repository's queue open, goes back to the list.
    func pick(all: Bool) {
        if all && scope.all { showList() } else { scope.set(all) }
    }

    func showList() {
        openings += 1
        close(repo)
        close(over)
        repo = ""
        over = ""
        sync()
    }

    /// `root`'s whole queue in the list's place.
    func showRepo(_ root: String) {
        guard scope.all, !root.isEmpty, root != repo else { return }
        showList()
        repo = root
        _ = panel(root)
        sync()
    }

    /// An entry of the list was clicked: a proposed plan is in its repository's
    /// queue, anything else has a drawer.
    private func open(_ root: String, _ entry: QueueNext.OverviewEntry) {
        list.notice = ""
        if entry.action == .plan { return showRepo(root) }
        openItem(root, entry.id, toAnswer: entry.action == .answer)
    }

    /// Opens the drawer of `root`'s item, or of accepted work's last phase, once
    /// that repository's queue is read: over the list, or in the queue shown.
    func openItem(_ root: String, _ id: String, toAnswer: Bool = false) {
        guard scope.all else { return }
        if repo != root {
            if over != root || !repo.isEmpty { showList() }
            over = root
        }
        openings += 1
        let mine = openings, panel = panel(root)
        sync()
        panel.model.whenRead { [weak self, weak panel] in
            guard let self, let panel, self.openings == mine else { return }
            if let item = panel.drawerTarget(id) {
                panel.openDrawer(item, toAnswer: toAnswer)
                if self.over == root { self.list.opened = (root, id) }
                return
            }
            let why = panel.model.error.isEmpty ? "That isn't open any more." : panel.model.error
            if self.over == root {
                self.close(root)
                self.over = ""
                self.sync()
                self.list.notice = why
            } else {
                panel.say(why, true)
            }
        }
    }

    /// Accepted work's button in the list, on a PR or not: its next step, in its own repository's
    /// queue. An update that must be confirmed is, in its drawer.
    private func runNext(_ root: String, _ entry: QueueNext.OverviewEntry) {
        if entry.next["action"]?.stringValue == "view_pr" { return viewPr(entry) }
        panel(root).runFromList(entry.id, shown: entry.next) { [weak self] in
            guard let self, self.showsList else { return false }
            self.openItem(root, entry.id)
            return true
        }
    }

    private func viewPr(_ entry: QueueNext.OverviewEntry) {
        if let url = URL(string: entry.url) { here.openURL(url) }
    }

    // MARK: - What shows

    private func makeList() -> QueueAllViewController {
        let list = QueueAllViewController(model: overview, inTab: inTab)
        list.onOpen = { [weak self] root, entry in self?.open(root, entry) }
        list.onOpenRepo = { [weak self] root in
            self?.list.notice = ""
            self?.showRepo(root)
        }
        list.onRunNext = { [weak self] root, entry in self?.runNext(root, entry) }
        list.onViewPr = { [weak self] entry in self?.viewPr(entry) }
        list.workingOn = { [weak self] root, entry in self?.opened[root]?.prWork(entry.id, hasPr: !entry.url.isEmpty) }
        list.onPlan = { [weak self] in self?.here.planWithAgent() }
        list.onAdd = { [weak self] in self?.here.addItem() }
        if inTab { list.makeScopeSwitch = { [weak self] in self?.makeSwitch(halves: $0) ?? NSView() } }
        return list
    }

    private func makeSwitch(halves: Bool) -> NSView {
        let s = QueueScopeSwitch(halves: halves)
        s.all = scope.all
        s.onPick = { [weak self] in self?.pick(all: $0) }
        return s
    }

    private func panel(_ root: String) -> QueuePanelViewController {
        if let panel = opened[root] { return panel }
        let model = QueuePanelModel(repository: root, send: here.model.send)
        model.now = here.model.now
        let panel = QueuePanelViewController(model: model, inTab: inTab)
        panel.delegate = delegate
        panel.openURL = here.openURL
        panel.onPrWork = { [weak self] in
            if let self, self.showsList { self.overview.showAgain() }
        }
        wire(panel)
        panel.onDrawerClosed = { [weak self] in
            guard let self, self.over == root else { return }
            self.openings += 1
            self.over = ""
            self.sync()
        }
        opened[root] = panel
        return panel
    }

    private func wire(_ panel: QueuePanelViewController) {
        // Its messages and its header's name come from its view, shown or not.
        _ = panel.view
        if inTab { panel.makeScopeSwitch = { [weak self] in self?.makeSwitch(halves: $0) ?? NSView() } }
        // Over the list, or gone from it, a panel's message is said there.
        panel.onNotice = { [weak self, weak panel] text in
            guard let self, self.scope.all, self.repo.isEmpty || panel !== self.opened[self.repo] else { return }
            self.list.notice = text
        }
    }

    private func close(_ root: String) {
        if let panel = opened[root], panel.drawerId != nil { panel.closeDrawer() }
    }

    private func scopeChanged() {
        // A panel that isn't shown keeps no drawer: it would hold the answer box
        // another one shows. What's typed stays with its question.
        if scope.all, here.drawerId != nil { here.closeDrawer() }
        list.notice = ""
        showList()
        here.rebuild()
    }

    private func overviewChanged() {
        let roots = Set(overview.repos.map(\.root))
        if !over.isEmpty, listed.contains(over), !roots.contains(over) { showList() }
        listed = roots
        list.rebuild()
        onHeaderInfoChanged?()
    }

    /// Puts what's to be shown in the view, and has only that refresh.
    private func sync() {
        let all = scope.all
        overview.active = isActive && all
        here.setActive(isActive && !all)
        for (root, panel) in opened { panel.setActive(isActive && all && (root == repo || root == over)) }
        list.opened = all && !over.isEmpty ? list.opened : nil
        onHeaderInfoChanged?()

        guard isViewLoaded else { return }
        var shown: [NSViewController] = []
        if !all {
            shown = [here]
        } else if let panel = opened[repo] {
            panel.isOverList = false
            shown = [panel]
        } else {
            shown = [list]
            if let panel = opened[over] {
                panel.isOverList = true
                shown.append(panel)
            }
        }
        for sub in view.subviews where !shown.contains(where: { $0.view === sub }) { sub.removeFromSuperview() }
        for child in shown where child.view.superview !== view {
            child.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child.view)
            NSLayoutConstraint.activate([
                child.view.topAnchor.constraint(equalTo: view.topAnchor),
                child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
        }
    }
}
