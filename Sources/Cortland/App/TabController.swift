import AppKit
import CortlandCore
import CortlandDaemonProtocol
import CortlandTelemetryCore

/// The slice of the window controller `TabController` needs to host tabs: the
/// content area a tab's split-controller view is pinned into, the live config
/// for building new terminals/panes, and a handful of UI-refresh callbacks for
/// chrome that stays on MainWindowController (the tab bar, sidebar, agent
/// badge). MainWindowController stays the source of truth for window chrome;
/// `TabController` owns the tab/pane tree behind this seam, so the tab
/// lifecycle and session persistence can live outside the 1,700-line controller.
protocol TabHost: AnyObject {
    /// The content area a tab's split-controller view is pinned into.
    var tabContentView: NSView { get }
    /// Current config, read fresh so a live `[config]` reload reaches new panes.
    var tabConfig: Config { get }

    /// Repaint the tab bar after the tab set or active index changes.
    func reloadTabBar()
    /// Re-point the sidebar at the active tab's directory after a switch/restore.
    func syncSidebarToActiveTab()
    /// Refresh the activity-bar "agents waiting" badge after a close.
    func refreshAgentsBadge()
    /// Point the sidebar file tree at `path` (a pane reported its directory).
    func updateSidebarDirectory(_ path: String)
    /// Confirm a mouse-driven close of `panes` (a pane's X) before they're torn
    /// down; false vetoes it. Sessions don't prompt here, unsaved editors do.
    func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool
    /// Called after `reopenLostSessions` opens tabs for unattached daemon sessions.
    func didReopenDaemonSessions()
    /// A headless worker was kept in a tab: it has a pane now.
    func didKeepHeadlessWorker(_ paneID: UUID)
    /// The agent view opened or closed.
    func agentViewDidChange()
    /// An editor was restored: give it what Send Selection to Agent needs.
    func didRestoreEditor(_ editor: EditorViewController)
    /// A click in a pane's header, on a worker, a queue item or a lead.
    func goTo(_ target: PaneTaskTag.Target)
}

extension TabHost {
    func goTo(_ target: PaneTaskTag.Target) {}
    func didReopenDaemonSessions() {}
    func didKeepHeadlessWorker(_ paneID: UUID) {}
    func agentViewDidChange() {}
    func didRestoreEditor(_ editor: EditorViewController) {}
}

/// Owns the tab collection and its lifecycle — create / install / switch /
/// close / reorder, active-tab tracking, the per-tab `PaneSplitController`
/// hierarchy, and session save & restore. Also the `PaneSplitControllerDelegate`,
/// since it owns those controllers. Extracted from MainWindowController — see
/// `TabHost` for the seam back to it for window chrome.
final class TabController: NSObject {
    private weak var host: TabHost?

    /// All open tabs, in order. The active one is `tabs[activeTabIndex]`.
    private(set) var tabs: [TabModel] = []
    private(set) var activeTabIndex: Int = 0
    /// The split controller for the tab currently in the content view. Only the
    /// active tab's controller lives in the hierarchy at once.
    private(set) var currentSplitController: PaneSplitController?
    /// Maps tab IDs to their split controllers. Inactive tabs keep their
    /// controller (and its panes) alive here for re-attachment on the next switch.
    private var tabSplitControllers: [UUID: PaneSplitController] = [:]

    /// Last session state written, to skip identical autosave writes.
    private var lastSavedSession: SessionState?

    /// Whether this quit keeps sessions running, over `keep_running_on_quit`.
    var keepsSessionsOnQuit: Bool?

    private let sessionFile: URL

    /// Whose cards close when the person goes to a tab.
    var proofCenter = ProofCenter.shared

    /// What the agent view shows, and the tab to go back to when it closes
    /// while showing.
    private var agentViewWorker: (worker: HeadlessWorker, title: String)?
    private var agentViewReturnTab: UUID?
    /// The agent view's bar, above its pane while it shows.
    private var agentViewBar: AgentViewBar?

    init(host: TabHost, sessionFile: URL = SessionStore.defaultFileURL) {
        self.host = host
        self.sessionFile = sessionFile
        super.init()
    }

    // MARK: - A remote window's tabs

    /// Sends a `WindowUpdate` to a remote window's host. Set while attached.
    var sendToHost: (([String: JSONValue]) -> Void)? {
        didSet { sentLayouts = [:] }
    }
    /// What the host has of each tab, so that only a change is sent.
    private var sentLayouts: [UUID: [String: JSONValue]] = [:]
    private var layoutsPending = false

    /// Opens a tab for each of the host's sessions, or a first one when it has none.
    func openHostTabs(_ list: SessionList) {
        openTabs(HostTabs.reopened(list))
        if tabs.isEmpty { createNewTab() }
        host?.syncSidebarToActiveTab()
    }

    /// The window has its host again: each pane takes up its session, and one
    /// started meanwhile gets a tab, behind the one in front.
    func hostReturned(_ list: SessionList) {
        let panes = tabs.flatMap(\.panes)
        let sessions = Set(panes.compactMap { $0.terminalViewController?.savedSession?.id })
        let ids = Set(panes.map { $0.id.uuidString.lowercased() })
        panes.forEach { $0.terminalViewController?.hostReturned(list) }

        var new = list
        new.sessions.removeAll {
            sessions.contains($0.sessionId) || $0.meta?["paneId"]?.stringValue.map { ids.contains($0.lowercased()) } == true
        }
        // Another window's are only listed.
        if let remote = RemoteWindow.current, !remote.others.windows.isEmpty {
            remote.list(new.sessions.filter { $0.attached && $0.meta?["headless"]?.boolValue != true })
            new.sessions.removeAll(where: \.attached)
        }
        openTabs(HostTabs.reopened(new).map { group in
            var group = group
            if tabs.contains(where: { $0.id == group.id }) { group.id = nil }
            return group
        })
        if tabs.isEmpty { createNewTab() }
        hostLayoutsChanged()
    }

    /// Opens a session that another window started, in a tab of its own. False
    /// when there's no room for one.
    func openHere(_ session: SessionInfo) -> Bool {
        if let index = tabs.firstIndex(where: { $0.panes.contains { $0.terminalViewController?.savedSession?.id == session.sessionId } }) {
            switchToTab(index: index, byUser: true)
            return true
        }
        guard tabs.count < Limits.maxTabs else {
            NSSound.beep()
            return false
        }
        reopen(ReopenedTab(sessions: [session]), saved: [], activate: true)
        activeTab.map(restoreFocus)
        host?.syncSidebarToActiveTab()
        return true
    }

    private func openTabs(_ groups: [ReopenedTab]) {
        let room = max(0, Limits.maxTabs - tabs.count)
        if groups.count > room {
            Log.error("\(groups.count - room) of the host's tabs not reopened: too many tabs", category: "app")
        }
        for group in groups.prefix(room) {
            reopen(group, saved: [], activate: tabs.isEmpty)
            // Each goes right after the active one, so step along.
            if let last = tabs.indices.last, last > activeTabIndex { moveTab(from: activeTabIndex + 1, to: last) }
        }
    }

    /// Tells the host how its tabs are laid out, once the changes settle.
    @objc func hostLayoutsChanged() {
        guard sendToHost != nil, !layoutsPending else { return }
        layoutsPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.layoutsPending = false
            self?.sendHostLayouts()
        }
    }

    private func sendHostLayouts() {
        guard let sendToHost else { return }
        func send(_ id: UUID, _ layout: [String: JSONValue]) {
            sendToHost(["kind": .string("tab_layout"), "tabId": .string(id.uuidString.lowercased()), "layout": .object(layout)])
        }
        // The agent view's session isn't a tab's: it stays headless.
        let shown = tabs.filter { !$0.isAgentView }
        for id in sentLayouts.keys where !shown.contains(where: { $0.id == id }) {
            sentLayouts[id] = nil
            send(id, [:])
        }
        for tab in shown {
            let layout = HostTabs.layout(of: tab, split: tabSplitControllers[tab.id]?.layout)
            guard layout != sentLayouts[tab.id] ?? [:] else { continue }
            sentLayouts[tab.id] = layout.isEmpty ? nil : layout
            send(tab.id, layout)
        }
    }

    /// The active tab, or nil if there are none.
    var activeTab: TabModel? { tabs[safe: activeTabIndex] }

    /// The split controller for `id`, alive whether or not the tab is on screen.
    func splitController(forTab id: UUID) -> PaneSplitController? {
        tabSplitControllers[id]
    }

    private var config: Config { host?.tabConfig ?? Config.load() }

    // MARK: - Initial tab / new tabs

    /// At launch: restore the saved session when enabled, else open one tab.
    func restoreOrCreateInitialTab() {
        // At once, as a crash would leave a session that isn't saved out of reach.
        NotificationCenter.default.addObserver(
            self, selector: #selector(terminalSessionStarted), name: .terminalSessionStarted, object: nil
        )
        DaemonPty.quitPlan = { [weak self] in self?.prepareToQuit() ?? DaemonPty.QuitPlan(keepRunning: true) }
        // A remote window's tabs come from its host, once it's connected.
        if RemoteWindow.current != nil {
            NotificationCenter.default.addObserver(
                self, selector: #selector(hostLayoutsChanged), name: NSSplitView.didResizeSubviewsNotification, object: nil
            )
            return
        }

        let restores = config.behavior.restoreSession
        // Read now, as the first tab's session writes a new one.
        let session = restores || DaemonPty.launcher != nil ? SessionStore.load(from: sessionFile) : nil
        if restores, let session {
            restoreSession(session)
        } else {
            createNewTab()
        }
        reopenLostSessions(saved: session?.tabs ?? [])
        noticeUnreplacedDaemon()
    }

    /// When the running cortlandd is an older build this one couldn't take
    /// over from, the window says so: its sessions, and every newer command,
    /// stay on that build until they end.
    private func noticeUnreplacedDaemon() {
        guard let launcher = DaemonPty.launcher else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let found = launcher.unreplacedDaemon(), let notice = Self.unreplacedDaemonNoticeText(found) else { return }
            if case .failed(let why) = found { Log.error("cortlandd takeover failed: \(why)", category: "app") }
            if case .legacy = found { Log.error("an older cortlandd (protocol v1) is running", category: "app") }
            DispatchQueue.main.async {
                guard let window = self?.host?.tabContentView.window else { return }
                let alert = NSAlert()
                alert.messageText = "Cortland Isn't Fully Updated Yet"
                alert.informativeText = notice
                alert.addButton(withTitle: "OK")
                alert.beginSheetModal(for: window)
            }
        }
    }

    /// The notice for a running cortlandd this build couldn't replace, nil
    /// when it was replaced or there was none.
    nonisolated static func unreplacedDaemonNoticeText(_ found: DaemonLauncher.Upgrade) -> String? {
        switch found {
        case .legacy:
            return "An older cortlandd from a previous install is still running. Quit Cortland and choose "
                + "Quit and End Sessions to switch (that ends its sessions)."
        case .failed:
            return "Your sessions run on an older cortlandd that couldn't hand them over, so newer features "
                + "won't work. Quit Cortland and choose Quit and End Sessions to finish the update (that ends them)."
        case .notRunning, .current, .upgraded:
            return nil
        }
    }

    @discardableResult
    func createNewTab(workingDirectory: String? = nil, command: [String]? = nil,
                      sandbox: PaneSandboxChoice = PaneSandboxChoice(), byUser: Bool = false) -> Bool {
        // Nothing starts while the host is away.
        if let remote = RemoteWindow.current, !remote.isConnected { return false }
        var startDirectory = workingDirectory ?? currentWorkingDirectoryForNewTerminal()
        // A host's first tab starts in its home.
        if startDirectory == nil, RemoteWindow.current == nil {
            startDirectory = PaneLaunch.configuredDirectory(
                config.shell.defaultCwd, home: FileManager.default.homeDirectoryForCurrentUser.path)
        }

        let tab = TabModel()
        if let firstPane = tab.panes.first {
            firstPane.createTerminalViewController(config: config, initialDirectory: startDirectory, command: command,
                                                   sandbox: sandbox)
        }

        return installTab(tab, byUser: byUser)
    }

    /// A tab running `command`, added behind the one in front. Nil when the tab cap refused it.
    func openBackgroundTab(title: String, workingDirectory: String, command: [String], sandbox: PaneSandboxChoice) -> (TabModel, PaneModel)? {
        let tab = TabModel()
        guard let pane = tab.panes.first else { return nil }
        pane.createTerminalViewController(config: config, initialDirectory: workingDirectory, command: command, sandbox: sandbox)
        tab.customTitle = title
        return installTab(tab, activate: false) ? (tab, pane) : nil
    }

    /// Shared plumbing for adding a fully-built tab: detaches the current tab,
    /// inserts the new one just after the active tab, activates it, and installs
    /// its split controller into the content view. Used by new-tab, session
    /// restore, and single-pane (diff/changes) tabs so they can't drift apart.
    /// (Restore installs tabs one at a time with each becoming active, so
    /// insert-after-active preserves the saved order there.)
    ///
    /// Returns false when the tab cap refuses the tab, so callers can surface
    /// the failure (IPC must not report ok on a tab that never opened).
    @discardableResult
    /// `activate: false` adds the tab after the active one without switching
    /// to it, so focus and the visible tab stay as they are. `byUser`: see
    /// `switchToTab`.
    func installTab(_ tab: TabModel, activate: Bool = true, byUser: Bool = false) -> Bool {
        // Enforce the tab cap on every live creation path, not just restore.
        // The tab's panes may already have spawned shells, so tear them down
        // rather than leak them (mirrors closeTab's shutdown).
        guard tabs.count < Limits.maxTabs else {
            Log.error("⚠️ Tab limit (\(Limits.maxTabs)) reached; not opening another tab", category: "app")
            NSSound.beep()
            for pane in tab.panes {
                pane.shutdown()
            }
            return false
        }

        if byUser && activate { proofCenter.closeAllCards() }

        let insertIndex = tabs.isEmpty ? 0 : min(activeTabIndex + 1, tabs.count)
        // With no tabs at all there is nothing else to keep showing.
        if !activate && !tabs.isEmpty {
            tab.isActive = false
            tabs.insert(tab, at: insertIndex)
            let paneSplitController = PaneSplitController(config: { [weak self] in self?.config ?? Config() })
            paneSplitController.takesNoSplits = tab.isAgentView
            paneSplitController.delegate = self
            tabSplitControllers[tab.id] = paneSplitController
            _ = paneSplitController.view  // load it
            // A host's pane starts at the size it will have.
            if RemoteWindow.current != nil, let content = host?.tabContentView {
                content.superview?.layoutSubtreeIfNeeded()
                paneSplitController.view.frame = content.bounds
            }
            // Detached, so the pane focus at the end of the rebuild has no
            // window to take.
            paneSplitController.rebuildSplitView(for: tab)
            if RemoteWindow.current != nil { paneSplitController.view.layoutSubtreeIfNeeded() }
            host?.reloadTabBar()
            return true
        }

        if let currentController = currentSplitController {
            detachController(currentController)
        }
        if let activeTab = tabs[safe: activeTabIndex] {
            activeTab.isActive = false
        }

        tab.isActive = true
        tabs.insert(tab, at: insertIndex)
        activeTabIndex = insertIndex

        let paneSplitController = PaneSplitController(config: { [weak self] in self?.config ?? Config() })
        paneSplitController.takesNoSplits = tab.isAgentView
        paneSplitController.delegate = self
        currentSplitController = paneSplitController
        tabSplitControllers[tab.id] = paneSplitController

        attachController(paneSplitController)
        paneSplitController.rebuildSplitView(for: tab)

        host?.reloadTabBar()
        leaveAgentViewIfHidden()
        return true
    }

    /// The directory a new terminal should start in: the active pane's working
    /// directory, else the first sibling pane that has one.
    func currentWorkingDirectoryForNewTerminal() -> String? {
        guard let activeTab = tabs[safe: activeTabIndex] else { return nil }

        if let activePaneDirectory = activeTab.activePane?.resolvedWorkingDirectory() {
            return activePaneDirectory
        }

        return activeTab.panes.compactMap { $0.resolvedWorkingDirectory() }.first
    }

    // MARK: - Switch / close / reorder

    /// `byUser`: the person asked for this tab, so the proof cards over the
    /// window close, even when it's the tab already shown. What an agent or
    /// Cortland does to the tabs leaves them open.
    func switchToTab(index: Int, byUser: Bool = false) {
        guard index >= 0 && index < tabs.count else { return }
        if byUser { proofCenter.closeAllCards() }
        guard index != activeTabIndex else { return } // Already on this tab

        Log.debug("🔄 Switching from tab \(activeTabIndex) to tab \(index)", category: "app")

        // Detach current tab's split controller
        if let currentController = currentSplitController {
            detachController(currentController)
        }

        // Update active state
        tabs[activeTabIndex].isActive = false
        activeTabIndex = index
        tabs[activeTabIndex].isActive = true

        // Attach the split controller for the new tab
        let newTab = tabs[index]
        // The user is now looking at this tab's active pane: drop any
        // failed-command attention mark on it.
        newTab.activePane?.setFailedCommandAttention(false)
        if let newController = tabSplitControllers[newTab.id] {
            currentSplitController = newController
            attachController(newController)
            refreshEditorsOnShow(for: newTab)
            restoreFocus(for: newTab)
        } else {
            Log.error("⚠️ No split controller found for tab \(index)", category: "app")
        }

        host?.reloadTabBar()
        host?.syncSidebarToActiveTab()
        leaveAgentViewIfHidden()
    }

    func closeCurrentTab() {
        closeTab(index: activeTabIndex)
    }

    func closeTab(index: Int) {
        // The agent view's tab detaches; its worker runs on, headless.
        if tabs[safe: index]?.isAgentView == true {
            closeAgentView()
            return
        }
        guard index >= 0 && index < tabs.count && tabs.count > 1 else { return }

        let tabToClose = tabs[index]

        // Capture this tab's spend before it's dropped: the termination roll-up
        // only sees tabs still open, so a closed agent's cost would be lost.
        let costs = Self.tabCosts(for: tabToClose)
        if !costs.isEmpty, RemoteWindow.current == nil {
            SessionCostStore.append(SessionCostRecord(timestamp: Date(), tabs: costs))
        }

        // Kill every pane's shell before the models are dropped; nothing else
        // terminates them and orphaned shells outlive the tab otherwise.
        for pane in tabToClose.panes {
            pane.shutdown()
        }

        // Remove and cleanup the split controller for this tab
        if let controller = tabSplitControllers[tabToClose.id] {
            controller.view.removeFromSuperview()
            tabSplitControllers.removeValue(forKey: tabToClose.id)
        }

        tabs.remove(at: index)

        // Adjust active index
        if activeTabIndex >= tabs.count {
            activeTabIndex = tabs.count - 1
        } else if activeTabIndex > index {
            activeTabIndex -= 1
        }

        // Switch to the new active tab. Closing the active tab drops the only
        // tab whose isActive was true, so mark the survivor active — otherwise
        // no tab is active and the agents dashboard loses its row highlight
        // until the user switches tabs by hand.
        tabs[activeTabIndex].isActive = true
        let newTab = tabs[activeTabIndex]
        // The survivor is now the viewed tab; clear its active pane's mark.
        newTab.activePane?.setFailedCommandAttention(false)
        if let newController = tabSplitControllers[newTab.id] {
            currentSplitController = newController
            attachController(newController)
            refreshEditorsOnShow(for: newTab)
            restoreFocus(for: newTab)
        }

        host?.reloadTabBar()
        host?.syncSidebarToActiveTab()
        host?.refreshAgentsBadge()
    }

    func moveTab(from fromIndex: Int, to toIndex: Int) {
        guard fromIndex != toIndex,
              fromIndex >= 0, fromIndex < tabs.count,
              toIndex >= 0, toIndex < tabs.count else {
            host?.reloadTabBar()
            return
        }

        let activeTab = tabs[safe: activeTabIndex]
        let tab = tabs.remove(at: fromIndex)
        tabs.insert(tab, at: toIndex)

        if let activeTab = activeTab, let newActiveIndex = tabs.firstIndex(where: { $0.id == activeTab.id }) {
            activeTabIndex = newActiveIndex
        }
        host?.reloadTabBar()
    }

    // MARK: - Content-view attach/detach

    /// Adds a tab's split controller view into the content area, pinned to all
    /// edges. Only the active tab's controller lives in the hierarchy at once,
    /// so hidden tabs can't receive clicks, hit-tests, or relayout work.
    private func attachController(_ controller: PaneSplitController) {
        guard let contentView = host?.tabContentView else { return }
        guard controller.view.superview !== contentView else { return }
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(controller.view)
        // The agent view's bar sits above its pane.
        var top = contentView.topAnchor
        if let bar = agentViewBar, controller.takesNoSplits {
            bar.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.topAnchor.constraint(equalTo: contentView.topAnchor),
                bar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
            ])
            top = bar.bottomAnchor
        }
        NSLayoutConstraint.activate([
            controller.view.topAnchor.constraint(equalTo: top),
            controller.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            controller.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }

    /// Removes an inactive tab's view from the hierarchy (its constraints to the
    /// content view go with it). The controller and its panes stay alive in
    /// `tabSplitControllers` for re-attachment on the next switch.
    private func detachController(_ controller: PaneSplitController) {
        controller.view.removeFromSuperview()
        if controller.takesNoSplits { agentViewBar?.removeFromSuperview() }
    }

    /// Restores first responder to the shown tab's active pane after a switch,
    /// since detaching the previous tab's view drops the window's responder.
    private func restoreFocus(for tab: TabModel) {
        DispatchQueue.main.async {
            tab.activePane?.focus()
        }
    }

    /// After a tab's view is re-attached, its editors need to regenerate their
    /// glyph layout — NSTextView leaves them blank otherwise. Deferred to the
    /// next runloop so the view has its restored frame before we lay out.
    private func refreshEditorsOnShow(for tab: TabModel) {
        DispatchQueue.main.async {
            for pane in tab.panes {
                pane.editorViewController?.refreshLayout()
            }
        }
    }

    // MARK: - Session save / restore

    @objc private func terminalSessionStarted() {
        saveSession()
        hostLayoutsChanged()
    }

    /// Saves the session. Writes even an unchanged session: another copy of the app
    /// may have written its own since.
    private func prepareToQuit() -> DaemonPty.QuitPlan {
        lastSavedSession = nil
        saveSession()
        // Kept, the agent view's worker runs on headless; ended, KillAll ends it.
        for tab in tabs where tab.isAgentView { tab.panes.forEach { $0.detach() } }
        return DaemonPty.QuitPlan(keepRunning: willKeepSessionsOnQuit)
    }

    /// The person's answer on quitting, else `keep_running_on_quit`.
    var willKeepSessionsOnQuit: Bool {
        keepsSessionsOnQuit ?? config.sessions?.keepRunningOnQuit ?? true
    }

    // MARK: - Sessions in cortlandd

    /// The cortlandd sessions panes have, or will try for again.
    private var claimedSessions: Set<String> {
        Set(tabs.flatMap(\.panes).compactMap { $0.terminalViewController?.savedSession?.id })
    }

    /// Opens the sessions that no pane and no client has. Those that shared a
    /// tab (cortlandd keeps each one's tab id) come back in one tab, split as
    /// before; every other one gets a tab of its own. `saved` remembers more
    /// about some than cortlandd does: their tab's pane order, active pane,
    /// title and split layout.
    func reopenLostSessions(saved: [SessionTabState] = []) {
        guard let launcher = DaemonPty.launcher else { return }
        let claimedBefore = claimedSessions
        DaemonConnection.ask(.list, through: .local(launcher)) { [weak self] answer in
            guard let self, case .sessionList(let list)? = answer else { return }
            let claimed = claimedBefore.union(claimedSessions)
            // A worker started with no pane stays without one until asked for.
            let lost = list.sessions.filter {
                !$0.attached && !claimed.contains($0.sessionId) && $0.meta?["headless"]?.boolValue != true
            }
            let groups = Self.reopenedTabs(lost, saved: saved)
            // A tab over the limit would be closed, and its sessions ended.
            let room = max(0, Limits.maxTabs - tabs.count)
            if groups.count > room {
                let left = groups.dropFirst(room).reduce(0) { $0 + $1.sessions.count }
                Log.error("\(left) running sessions not reopened: too many tabs", category: "app")
            }
            // Each goes right after the active tab, so the last goes first.
            for group in groups.prefix(room).reversed() {
                reopen(group, saved: saved.flatMap(\.panes))
            }
            if let notice = Self.reopenedNoticeText(groups.prefix(room).reduce(0) { $0 + $1.sessions.count }) {
                activeTab?.activePane?.terminalViewController?.setNotice(notice)
            }
            if !lost.isEmpty {
                saveSession()
                host?.didReopenDaemonSessions()
            }
        }
    }

    /// The notice for the pane in front when lost sessions reopen, nil for none.
    static func reopenedNoticeText(_ count: Int) -> String? {
        if count <= 0 { return nil }
        return count == 1 ? "1 session was reopened" : "\(count) sessions were reopened"
    }

    /// A tab of lost sessions to reopen: in pane order, with the index of
    /// its active pane, its custom title and how its panes were split.
    struct ReopenedTab: Equatable {
        var sessions: [SessionInfo]
        var activeIndex = 0
        var customTitle: String?
        var tree: PaneLayout?
        /// The id its host knows it by, in a remote window.
        var id: UUID?
    }

    /// `lost` grouped into tabs: those with the same tab id in cortlandd
    /// share one, in the order `saved` had them (others after, as listed),
    /// with its active pane, title and split layout; the rest one to a tab.
    /// Tabs keep the order their first session is listed in.
    static func reopenedTabs(_ lost: [SessionInfo], saved: [SessionTabState]) -> [ReopenedTab] {
        func tabID(_ session: SessionInfo) -> String? {
            guard case .string(let id)? = session.meta?["tabId"], !id.isEmpty else { return nil }
            return id
        }
        var keys: [String] = []
        var grouped: [String: [SessionInfo]] = [:]
        for session in lost {
            let key = tabID(session).map { "tab:" + $0 } ?? "session:" + session.sessionId
            if grouped[key] == nil { keys.append(key) }
            grouped[key, default: []].append(session)
        }
        return keys.flatMap { key -> [ReopenedTab] in
            var sessions = grouped[key] ?? []
            let ids = Set(sessions.map(\.sessionId))
            let savedTab = saved.first { $0.panes.contains { $0.session.map { ids.contains($0.id) } == true } }
            let order = savedTab?.panes.compactMap(\.session?.id) ?? []
            sessions = sessions.enumerated().sorted { a, b in
                let ia = order.firstIndex(of: a.element.sessionId) ?? order.count + a.offset
                let ib = order.firstIndex(of: b.element.sessionId) ?? order.count + b.offset
                return ia < ib
            }.map(\.element)
            // An editor has no session: with one active, the terminal before it is.
            let active = savedTab.flatMap { tab in
                let terminals = tab.panes.map { $0.type == "terminal" }
                let index = savedActivePaneIndex(kept: terminals, activePaneIndex: tab.activePaneIndex)
                return tab.panes.filter { $0.type == "terminal" }[safe: index]?.session?.id
            }
            // A tab holds so many panes; the rest get tabs of their own.
            let kept = Array(sessions.prefix(Limits.maxPanesPerTab))
            let keptIDs = Set(kept.map(\.sessionId))
            let paneIDs = (savedTab?.panes ?? []).filter { $0.session.map { keptIDs.contains($0.id) } == true }.compactMap(\.id)
            let first = ReopenedTab(
                sessions: kept,
                activeIndex: active.flatMap { id in kept.firstIndex { $0.sessionId == id } } ?? 0,
                customTitle: savedTab?.customTitle,
                tree: savedTab?.tree?.pruned(to: Set(paneIDs))
            )
            return [first] + sessions.dropFirst(Limits.maxPanesPerTab).map { ReopenedTab(sessions: [$0]) }
        }
    }

    private func reopen(_ group: ReopenedTab, saved: [SessionPaneState], activate: Bool = false) {
        let tab = TabModel(id: group.id ?? UUID(), createInitialPane: false)
        for session in group.sessions {
            tab.panes.append(reopenedPane(session, saved: saved.first { $0.session?.id == session.sessionId }, in: tab))
        }
        tab.activePaneIndex = min(max(0, group.activeIndex), tab.panes.count - 1)
        tab.customTitle = group.customTitle
        tab.restoredLayout = group.tree
        tab.updateTitleFromActivePane()
        installTab(tab, activate: activate)
    }

    private func reopenedPane(_ session: SessionInfo, saved: SessionPaneState?, in tab: TabModel) -> PaneModel {
        func text(_ key: String) -> String? {
            guard case .string(let text)? = session.meta?[key], !text.isEmpty else { return nil }
            return text
        }
        var isCommand = text("command") != nil
        if case .array(let argv)? = session.meta?["argv"], !argv.isEmpty { isCommand = true }

        // Its agent's hooks use the pane id it was started with.
        let pane = PaneModel(id: UUID(uuidString: text("paneId") ?? session.sessionId))
        pane.name = restoredPaneName(saved?.name ?? text("name"), among: tab.panes)
        pane.createTerminalViewController(
            config: config,
            initialDirectory: Self.validatedRestoredDirectory(session.cwd),
            sandbox: PaneSandboxChoice(running: PaneLaunch.SandboxState(meta: session.meta ?? [:])),
            session: SavedSession(id: session.sessionId, command: isCommand ? true : nil,
                                  agentState: saved?.session?.agentState, hooks: saved?.session?.hooks)
        )
        // Something else has it now, or it's gone.
        pane.terminalViewController?.onReopenFailed = { [weak self, weak pane] in
            if let pane { self?.closePanes([pane]) }
        }
        return pane
    }

    // MARK: - The agent view

    /// The agent view's tab, while it's open.
    var agentView: TabModel? { tabs.first { $0.isAgentView } }

    /// The worker the agent view shows.
    var agentViewPane: UUID? { agentViewWorker?.worker.paneID }

    /// A tab holding a pane attached to `worker`'s session, titled `title`.
    private func headlessWorkerTab(_ worker: HeadlessWorker, title: String, keepHeadless: Bool, takeOver: Bool) -> TabModel {
        let pane = PaneModel(id: worker.paneID)
        pane.createTerminalViewController(
            config: config,
            initialDirectory: Self.validatedRestoredDirectory(worker.cwd),
            sandbox: PaneSandboxChoice(running: worker.sandbox),
            session: SavedSession(id: worker.sessionID, command: worker.isCommand ? true : nil),
            keepHeadless: keepHeadless,
            takeOver: takeOver
        )
        let tab = TabModel(createInitialPane: false)
        tab.panes = [pane]
        tab.customTitle = title.isEmpty ? nil : title
        return tab
    }

    /// The agent view: a headless worker shown at full size in a tab of its
    /// own, a real terminal attached to its session (keepHeadless), until you
    /// leave it (another tab or inbox row, Close, or Esc in the inbox). Then
    /// it detaches and the worker goes on with no pane, still in the inbox and
    /// not reopened at launch. One at a time; it is never saved, takes no
    /// splits and doesn't count at quit. `title` is its inbox row's.
    func showAgentView(_ worker: HeadlessWorker, title: String) {
        if let view = agentView, agentViewPane == worker.paneID,
           let index = tabs.firstIndex(where: { $0 === view }) {
            switchToTab(index: index, byUser: true)
            restoreFocus(for: view)
            return
        }
        let back = agentView != nil ? agentViewReturnTab : activeTab?.id
        closeAgentView(keepFocus: true)
        let tab = headlessWorkerTab(worker, title: title, keepHeadless: true, takeOver: false)
        tab.isAgentView = true
        // Gone, or another window has it: the view closes again.
        tab.panes.first?.terminalViewController?.onReopenFailed = { [weak self, weak tab] in
            if let tab, tab.isAgentView { self?.closeAgentView() }
        }
        agentViewWorker = (worker, title)
        agentViewReturnTab = back
        let bar = AgentViewBar(title: title)
        bar.onKeep = { [weak self] in self?.keepAgentViewAsTab() }
        bar.onClose = { [weak self] in self?.closeAgentView() }
        agentViewBar = bar
        guard installTab(tab, byUser: true) else {
            agentViewWorker = nil
            agentViewReturnTab = nil
            agentViewBar = nil
            return
        }
        restoreFocus(for: tab)
        host?.agentViewDidChange()
    }

    /// Closes the agent view: its pane detaches and its worker goes on
    /// headless. Shown, it gives way to the tab it was opened from;
    /// `keepFocus` leaves the keys where they are (Esc in the inbox).
    func closeAgentView(keepFocus: Bool = false) {
        guard let index = tabs.firstIndex(where: \.isAgentView) else { return }
        let tab = tabs[index]
        let showing = index == activeTabIndex
        let back = showing ? agentViewReturnTab : activeTab?.id
        agentViewWorker = nil
        agentViewReturnTab = nil
        tab.panes.forEach { $0.detach() }
        tab.isAgentView = false
        if let controller = tabSplitControllers.removeValue(forKey: tab.id) {
            controller.view.removeFromSuperview()
            if currentSplitController === controller { currentSplitController = nil }
        }
        agentViewBar?.removeFromSuperview()
        agentViewBar = nil
        tabs.remove(at: index)

        if tabs.isEmpty {
            activeTabIndex = 0
            createNewTab()
        } else if showing {
            let target = back.flatMap { id in tabs.firstIndex { $0.id == id } } ?? min(index, tabs.count - 1)
            activeTabIndex = target
            let shown = tabs[target]
            shown.isActive = true
            shown.activePane?.setFailedCommandAttention(false)
            if let controller = tabSplitControllers[shown.id] {
                currentSplitController = controller
                attachController(controller)
                refreshEditorsOnShow(for: shown)
                if !keepFocus { restoreFocus(for: shown) }
            }
        } else if activeTabIndex > index {
            activeTabIndex -= 1
        }
        host?.reloadTabBar()
        host?.syncSidebarToActiveTab()
        host?.refreshAgentsBadge()
        host?.agentViewDidChange()
    }

    /// Showing another tab closes the agent view.
    private func leaveAgentViewIfHidden() {
        guard let view = agentView, activeTab !== view else { return }
        closeAgentView()
    }

    /// Keeps the agent view's worker in an ordinary tab.
    func keepAgentViewAsTab() {
        guard let shown = agentViewWorker else { return }
        keepAsTab(shown.worker, title: shown.title)
    }

    /// Keeps a headless worker in a tab of its own, an ordinary pane from
    /// then on: attached without keepHeadless, so cortlandd no longer counts
    /// it headless. From the agent view, that view gives way to the tab.
    func keepAsTab(_ worker: HeadlessWorker, title: String) {
        let fromView = agentViewPane == worker.paneID
        if fromView { closeAgentView(keepFocus: true) }
        // The view's connection may not have let go yet.
        let tab = headlessWorkerTab(worker, title: title, keepHeadless: false, takeOver: fromView)
        tab.panes.first?.terminalViewController?.onReopenFailed = { [weak self, weak tab] in
            if let tab { self?.closePanes(tab.panes) }
        }
        guard installTab(tab, byUser: true) else { return }
        restoreFocus(for: tab)
        saveSession()
        host?.didKeepHeadlessWorker(worker.paneID)
    }

    /// A queue stack's tab (docs/queue.md, "Where workers live"): its
    /// headless workers together in one ordinary tab, `Queue · <stack title>`.
    /// A worker already in a tab stays there; with none left headless, the
    /// tab holding the first of `paneIDs` is shown. False when none is open.
    @discardableResult
    func keepStackAsTab(_ workers: [HeadlessWorker], paneIDs: [UUID], title: String) -> Bool {
        let headless = workers.filter { w in !tabs.contains { !$0.isAgentView && $0.panes.contains { $0.id == w.paneID } } }
        guard !headless.isEmpty else {
            guard let index = tabs.firstIndex(where: { t in !t.isAgentView && t.panes.contains { paneIDs.contains($0.id) } })
            else { return false }
            switchToTab(index: index, byUser: true)
            return true
        }
        if headless.contains(where: { $0.paneID == agentViewPane }) { closeAgentView(keepFocus: true) }
        let tab = TabModel(createInitialPane: false)
        for worker in headless {
            let pane = PaneModel(id: worker.paneID)
            pane.createTerminalViewController(
                config: config,
                initialDirectory: Self.validatedRestoredDirectory(worker.cwd),
                sandbox: PaneSandboxChoice(running: worker.sandbox),
                session: SavedSession(id: worker.sessionID, command: worker.isCommand ? true : nil),
                keepHeadless: false,
                takeOver: false
            )
            tab.panes.append(pane)
        }
        tab.customTitle = title
        for pane in tab.panes {
            pane.terminalViewController?.onReopenFailed = { [weak self, weak pane] in
                if let pane { self?.closePanes([pane]) }
            }
        }
        guard installTab(tab, byUser: true) else { return false }
        restoreFocus(for: tab)
        saveSession()
        for worker in headless { host?.didKeepHeadlessWorker(worker.paneID) }
        return true
    }

    /// Ends every session in cortlandd and closes the panes that had them.
    /// `confirm` is asked first, with how many there are; `report` is told why
    /// nothing was stopped.
    func stopAllSessions(confirm: @escaping (Int) -> Bool, report: @escaping (String) -> Void) {
        guard let link = DaemonPty.link else { return }
        DaemonConnection.ask(.list, through: link) { [weak self] answer in
            guard case .sessionList(let list)? = answer else {
                return report("Cortland couldn't reach cortlandd, so nothing was stopped.")
            }
            guard !list.sessions.isEmpty else { return report("No sessions are running in cortlandd.") }
            guard confirm(list.sessions.count), self != nil else { return }
            DaemonConnection.ask(.killAll, through: link) { [weak self] answer in
                guard case .ack(let ack)? = answer, ack.ok else {
                    return report("cortlandd didn't answer, so sessions may still be running.")
                }
                // One still starting may have had its session ended too.
                guard let self else { return }
                closePanes(tabs.flatMap(\.panes).filter {
                    $0.terminalViewController.map { $0.daemonSessionID != nil || $0.runsInDaemon } == true
                })
            }
        }
    }

    /// Closes panes without asking. If that leaves no tab, opens one.
    func closePanes(_ panes: [PaneModel]) {
        let shown = activeTab?.id
        for tab in tabs {
            let closing = tab.panes.filter(panes.contains)
            if closing.count == tab.panes.count {
                if tabs.count == 1 { createNewTab() }
                guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { continue }
                closeTab(index: index)
            } else {
                closing.forEach { tabSplitControllers[tab.id]?.closePane(id: $0.id) }
            }
        }
        // Closing a pane in another tab shows that tab.
        if let index = tabs.firstIndex(where: { $0.id == shown }) { switchToTab(index: index) }
    }

    func saveSession() {
        guard RemoteWindow.current == nil else { return }
        // The agent view's session isn't a tab's: it stays headless.
        let saved = tabs.filter { !$0.isAgentView }
        guard !saved.isEmpty else { return }
        let active = activeTab.flatMap { tab in saved.firstIndex { $0 === tab } }
            ?? agentViewReturnTab.flatMap { id in saved.firstIndex { $0.id == id } }
            ?? 0

        let tabStates: [SessionTabState] = saved.map { tab in
            let states: [SessionPaneState?] = tab.panes.map { pane in
                switch pane.paneType {
                case .terminal:
                    return SessionPaneState(
                        type: "terminal",
                        cwd: pane.resolvedWorkingDirectory(),
                        url: nil,
                        id: pane.id.uuidString.lowercased(),
                        name: pane.name,
                        session: pane.terminalViewController?.savedSession,
                        sandbox: pane.terminalViewController?.sandbox
                    )
                case .editor:
                    guard let path = pane.editorViewController?.sessionPath else { return nil }
                    return SessionPaneState(type: "editor", cwd: nil, url: path, id: pane.id.uuidString.lowercased())
                case .uncommittedChanges, .queue:
                    // Transient views; don't recreate them on relaunch.
                    return nil
                }
            }
            let panes = states.compactMap { $0 }
            let tree = tabSplitControllers[tab.id]?.layout?.pruned(to: Set(panes.compactMap(\.id)))?.rounded
            return SessionTabState(
                panes: panes,
                activePaneIndex: Self.savedActivePaneIndex(kept: states.map { $0 != nil }, activePaneIndex: tab.activePaneIndex),
                customTitle: tab.customTitle,
                tree: panes.count > 1 ? tree : nil
            )
        }

        let state = SessionState(tabs: tabStates, activeTabIndex: active)
        guard state != lastSavedSession else { return }
        lastSavedSession = state
        SessionStore.save(state, to: sessionFile)
    }

    // MARK: - Session cost history

    /// A tab's telemetry as cost entries — one per billed pane, each priced at
    /// its own model (a split tab can run different models side by side), with
    /// pane-suffixed titles when there's more than one. Empty when the tab
    /// never billed a turn. Falls back to the tab-level primary usage for a
    /// tab whose per-pane list hasn't populated.
    private static func tabCosts(for tab: TabModel) -> [SessionTabCost] {
        let billed = tab.paneTelemetries.filter { $0.usage.assistantResponses > 0 }
        guard !billed.isEmpty else {
            guard let usage = tab.telemetry, usage.assistantResponses > 0 else { return [] }
            return [SessionTabCost(
                title: tab.title,
                model: usage.model,
                tokens: usage.totalTokens,
                costUSD: tab.telemetryCostUSD
            )]
        }
        return billed.map { pane in
            var title = tab.title
            if billed.count > 1, let index = tab.panes.firstIndex(where: { $0.id == pane.paneID }) {
                title += " · pane \(index + 1)"
            }
            return SessionTabCost(
                title: title,
                model: pane.usage.model,
                tokens: pane.usage.totalTokens,
                costUSD: pane.costUSD
            )
        }
    }

    /// Appends one cost record covering every still-open tab that billed
    /// telemetry this session. Called at app termination; a no-op when nothing
    /// billed.
    func recordSessionCosts() {
        let entries = tabs.filter { !$0.isAgentView }.flatMap(Self.tabCosts(for:))
        guard !entries.isEmpty, RemoteWindow.current == nil else { return }
        SessionCostStore.append(SessionCostRecord(timestamp: Date(), tabs: entries))
    }

    private func restoreSession(_ session: SessionState) {
        let restorable = session.tabs.filter { !$0.panes.isEmpty }
        guard !restorable.isEmpty else {
            createNewTab()
            return
        }

        Log.debug("📦 Restoring session with \(restorable.count) tab(s)", category: "app")
        for tabState in restorable.prefix(Limits.maxTabs) {
            restoreTab(from: tabState)
        }

        // activeTabIndex was saved against the full tab list, but tabs with
        // only changes or queue panes serialize to empty panes and are
        // filtered out above, which shifts every later index down. Map the
        // saved index onto the restored (filtered) list so we activate the tab
        // the user actually left active.
        let restorableActiveIndex: Int
        if session.tabs.indices.contains(session.activeTabIndex),
           !session.tabs[session.activeTabIndex].panes.isEmpty {
            restorableActiveIndex = session.tabs[..<session.activeTabIndex].filter { !$0.panes.isEmpty }.count
        } else {
            restorableActiveIndex = 0
        }
        let targetIndex = min(max(0, restorableActiveIndex), tabs.count - 1)
        if targetIndex != activeTabIndex {
            switchToTab(index: targetIndex)
        }
        // Point the sidebar at the restored tab's directory right away.
        host?.syncSidebarToActiveTab()
    }

    /// The active pane's index among the panes a session saves (`kept`, one
    /// flag per pane in order; terminals and editors are kept). A dropped
    /// active pane (a changes or queue pane) maps to the kept pane before it,
    /// or the first.
    static func savedActivePaneIndex(kept: [Bool], activePaneIndex: Int) -> Int {
        let before = kept.prefix(max(0, activePaneIndex)).filter { $0 }.count
        let activeIsKept = kept.indices.contains(activePaneIndex) && kept[activePaneIndex]
        let keptCount = kept.filter { $0 }.count
        return max(0, min(activeIsKept ? before : before - 1, keptCount - 1))
    }

    private func restoreTab(from state: SessionTabState) {
        let tab = TabModel(createInitialPane: false)
        tab.customTitle = state.customTitle
        tab.restoredLayout = state.tree

        for paneState in state.panes.prefix(Limits.maxPanesPerTab) {
            let pane = PaneModel(id: paneState.id.flatMap(UUID.init(uuidString:)))
            if paneState.type == "editor", let path = paneState.url {
                pane.createEditorViewController(for: URL(fileURLWithPath: path), restoring: true)
                // Its folder may be gone too; new terminals start in this one.
                pane.currentDirectory = Self.validatedRestoredDirectory(pane.currentDirectory) ?? ""
                if let editor = pane.editorViewController { host?.didRestoreEditor(editor) }
                tab.panes.append(pane)
                continue
            }
            pane.name = restoredPaneName(paneState.name, among: tab.panes)
            // Only trust a restored cwd that still exists and is a directory;
            // otherwise fall back to the default start directory.
            pane.createTerminalViewController(config: config,
                                              initialDirectory: Self.validatedRestoredDirectory(paneState.cwd),
                                              sandbox: PaneSandboxChoice(running: paneState.sandbox),
                                              session: paneState.session)
            tab.panes.append(pane)
        }
        tab.activePaneIndex = min(max(0, state.activePaneIndex), tab.panes.count - 1)
        tab.updateTitleFromActivePane()

        installTab(tab)
    }

    /// A saved name is restored only if it still passes the naming rules and
    /// no pane restored before it in this window took it; otherwise the pane
    /// comes back unnamed.
    private func restoredPaneName(_ saved: String?, among tabPanes: [PaneModel]) -> String? {
        guard let saved, case .success(let name) = PaneNames.normalized(saved), !name.isEmpty else { return nil }
        let others = (tabs.flatMap(\.panes) + tabPanes).compactMap(\.name)
        return others.contains { $0.caseInsensitiveCompare(name) == .orderedSame } ? nil : name
    }

    /// A restored cwd is only trusted when it still exists and is a directory;
    /// otherwise we return nil so the terminal falls back to the default start
    /// directory. Guards against a tampered/stale session.json launching a pane
    /// at an arbitrary path.
    static func validatedRestoredDirectory(_ path: String?) -> String? {
        guard let path, path.hasPrefix("/") else { return nil }
        // A folder on the host, which checks it.
        if RemoteWindow.current != nil { return path }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return path
    }
}

// MARK: - PaneSplitControllerDelegate

extension TabController: PaneSplitControllerDelegate {
    func paneSplitController(_ controller: PaneSplitController, didAddPane pane: PaneModel, at index: Int) {
        guard let tab = tabs.first(where: { tabSplitControllers[$0.id] === controller }) else { return }

        if !tab.panes.contains(where: { $0.id == pane.id }) {
            tab.panes.append(pane)
        }
        host?.reloadTabBar()
    }

    func paneSplitController(_ controller: PaneSplitController, didActivatePane pane: PaneModel, at index: Int) {
        guard let tabIndex = tabs.firstIndex(where: { tabSplitControllers[$0.id] === controller }) else { return }
        let tab = tabs[tabIndex]

        tab.activePaneIndex = index
        hostLayoutsChanged()
        // The user just brought this pane forward: acknowledge any failed-command
        // attention on it. (switchToTab clears too, but only fires on a tab
        // change, not on selecting a sibling pane within the current tab.)
        pane.setFailedCommandAttention(false)
        if tabIndex != activeTabIndex {
            switchToTab(index: tabIndex)
        }
        if let directory = pane.resolvedWorkingDirectory() {
            host?.updateSidebarDirectory(directory)
        }
    }

    func paneSplitController(_ controller: PaneSplitController, shouldClosePane pane: PaneModel) -> Bool {
        host?.confirmMouseClose(target: "pane", panes: [pane]) ?? true
    }

    func paneSplitController(_ controller: PaneSplitController, goTo target: PaneTaskTag.Target) {
        host?.goTo(target)
    }

    func paneSplitController(_ controller: PaneSplitController, didClosePane pane: PaneModel, at index: Int) {
        guard let tab = tabs.first(where: { tabSplitControllers[$0.id] === controller }) else { return }
        // The agent view's pane detaches; its worker runs on, headless.
        if tab.isAgentView {
            closeAgentView()
            return
        }

        pane.shutdown()

        if index < tab.panes.count, tab.panes[index].id == pane.id {
            tab.panes.remove(at: index)
        } else if let paneIndex = tab.panes.firstIndex(of: pane) {
            tab.panes.remove(at: paneIndex)
        }

        if tab.activePaneIndex >= tab.panes.count {
            tab.activePaneIndex = max(tab.panes.count - 1, 0)
        } else if tab.activePaneIndex > index {
            tab.activePaneIndex -= 1
        }

        tab.updateTitleFromActivePane()
        tab.updateAgentStateFromPanes()
        // Re-aggregate dirty state now that the pane is gone: the
        // notification-based aggregation can't fire for a closed pane (it's
        // already out of tab.panes), so closing the only modified editor
        // would otherwise leave the dirty dot lit forever.
        tab.isDirty = tab.panes.contains { $0.editorViewController?.isModified == true }
        host?.reloadTabBar()
    }
}
