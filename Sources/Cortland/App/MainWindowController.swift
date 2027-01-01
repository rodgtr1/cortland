import Cocoa
import SwiftTerm
// UserNotifications isn't Sendable-audited for strict concurrency yet, so import
// it @preconcurrency to downgrade its cross-actor Sendable diagnostics (e.g.
// capturing UNUserNotificationCenter in the authorization completion handler).
@preconcurrency import UserNotifications
import CortlandTelemetryCore
import CortlandDaemonProtocol

@_silgen_name("CGSDefaultConnectionForThread")
private func CGSDefaultConnectionForThread() -> UnsafeMutableRawPointer?

@_silgen_name("CGSSetWindowBackgroundBlurRadius")
private func CGSSetWindowBackgroundBlurRadius(
    _ connection: UnsafeMutableRawPointer?,
    _ windowNumber: Int,
    _ radius: Int32
) -> Int32

private final class MainWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown,
           event.clickCount == 2,
           isInTitlebarDoubleClickRegion(event.locationInWindow) {
            performConfiguredTitlebarDoubleClickAction()
            return
        }

        super.sendEvent(event)
    }

    private func isInTitlebarDoubleClickRegion(_ location: NSPoint) -> Bool {
        guard let contentView = contentView else { return false }

        if isPointOverStandardWindowButton(location) {
            return false
        }

        let titlebarHeight = contentView.safeAreaInsets.top
        guard titlebarHeight > 0 else { return false }

        let titlebarMinY = contentView.frame.maxY - titlebarHeight
        return location.y >= titlebarMinY && location.y <= contentView.frame.maxY
    }

    private func isPointOverStandardWindowButton(_ location: NSPoint) -> Bool {
        let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

        return buttonTypes.contains { buttonType in
            guard let button = standardWindowButton(buttonType), !button.isHidden else {
                return false
            }

            let buttonFrame = button.convert(button.bounds, to: nil).insetBy(dx: -8, dy: -8)
            return buttonFrame.contains(location)
        }
    }
}

extension NSWindow {
    func performConfiguredTitlebarDoubleClickAction() {
        if let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")?.lowercased() {
            switch action {
            case "minimize":
                if styleMask.contains(.miniaturizable) {
                    performMiniaturize(nil)
                }
            case "none":
                break
            default:
                if styleMask.contains(.resizable) {
                    performZoom(nil)
                }
            }
            return
        }

        if UserDefaults.standard.object(forKey: "AppleMiniaturizeOnDoubleClick") != nil,
           UserDefaults.standard.bool(forKey: "AppleMiniaturizeOnDoubleClick"),
           styleMask.contains(.miniaturizable) {
            performMiniaturize(nil)
            return
        }

        if styleMask.contains(.resizable) {
            performZoom(nil)
        }
    }
}

private final class TitlebarBackgroundView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performConfiguredTitlebarDoubleClickAction()
            return
        }

        window?.performDrag(with: event)
    }

    func applyTheme() {
        layer?.backgroundColor = Theme.shared.current.windowBackground.cgColor
        layer?.isOpaque = true
    }

    private func setupView() {
        wantsLayer = true
        applyTheme()
    }
}

class MainWindowController: NSWindowController {
    private static let sidebarWidthDefaultsKey = "sidebarWidth"
    // Cheap in-memory defaults just to satisfy the stored-property requirement;
    // `convenience init()` immediately overwrites this with the real Config.load()
    // result. (Initializing with Config.load() here would parse config.toml from
    // disk twice at startup and throw the first read away.)
    private var config: Config = Config()
    private var titlebarBackgroundView: TitlebarBackgroundView!
    /// Retained so ⌘K reuses one panel instead of stacking duplicates.
    private var keyboardShortcutsPanel: KeyboardShortcutsPanel?
    private var tabBarSpacerView: TitlebarBackgroundView!
    private var tabBarView: TabBarView!
    private var activityBarView: ActivityBarView!
    private var sidebarContainerView: SidebarContainerView!
    private var mainContentView: NSView!
    private var sidebarWidthConstraint: NSLayoutConstraint!
    private var sidebarResizeHandle: SidebarResizeHandle!
    private var sidebarPreferredWidth: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: MainWindowController.sidebarWidthDefaultsKey)
        return saved > 0 ? CGFloat(saved) : 240
    }()
    /// Owns the tab/pane tree, the per-tab split controllers, the tab lifecycle,
    /// and session save/restore. MWC reads it through the forwarders below and
    /// drives it for create/switch/close.
    private var tabController: TabController!
    private var tabs: [TabModel] { tabController.tabs }
    private var activeTabIndex: Int { tabController.activeTabIndex }
    private var currentPaneSplitController: PaneSplitController? { tabController.currentSplitController }
    private var quickOpenPanel: QuickOpenPanel?
    /// Retained so ⌃⇧S reuses one Session Recall panel instead of stacking
    /// duplicates, mirroring `quickOpenPanel`.
    private var sessionsPanel: SessionsPanel?
    /// Enabled extensions' `[[palette]]` entries, rebuilt on
    /// `.extensionsDidChange`.
    private(set) var extensionPaletteCommands: [ExtensionPaletteCommand] = []
    /// Carries out extension palette entries through the sidebar's shared
    /// action runners.
    private lazy var extensionPaletteCommandRunner = ExtensionPaletteCommandRunner(
        pickRow: { [weak self] title, rows, completion in
            guard let self, let window = self.window else { return }
            if self.extensionRowPicker == nil {
                self.extensionRowPicker = ExtensionRowPickerPanel()
            }
            self.extensionRowPicker?.show(relativeTo: window, title: title, rows: rows, onPick: completion)
        },
        performAction: { [weak self] installed, action, rowID in
            self?.sidebarContainerView.performExtensionAction(action, rowID: rowID, extensionID: installed.id)
        }
    )
    /// Retained so a pick-a-row palette command reuses one picker panel.
    private var extensionRowPicker: ExtensionRowPickerPanel?
    private var preferencesWindowController: PreferencesWindowController?
    private var onboardingWindowController: OnboardingWindowController?
    // Set on the main actor; removed in the nonisolated deinit at end-of-life.
    nonisolated(unsafe) private var keyEventMonitor: Any?
    nonisolated(unsafe) private var clickEventMonitor: Any?
    /// The last URL handed to the browser and when, so a single ⌘+click that
    /// two code paths both react to (SwiftTerm's own link handler and the shared
    /// mouse-up monitor) opens one tab, not two. Same URL inside the window is
    /// treated as the echo and dropped.
    private var lastOpenedURL: (url: URL, at: Date)?
    /// The same guard for editor opens: one ⌘+click on a file path must not
    /// stack two editor panes on the same file if both click paths react to it.
    private var lastOpenedFile: (path: String, at: Date)?
    private let keyboardCommandRouter = KeyboardCommandRouter()
    /// Owns the ⇧⌘P palette and the keyboard-command dispatch table; drives the
    /// behaviors back through the `PaletteCommandHost` conformance below.
    private var paletteCommandRegistry: PaletteCommandRegistry!
    /// Owns the worktrees-panel create/remove/open flows; the
    /// `SidebarContainerDelegate` worktree methods forward here.
    private var worktreeFlowController: WorktreeFlowController!
    private let configWatcher = ConfigWatcher()
    private var sessionSaveTimer: Timer?
    /// Owns IPC command translation and the hook diff-approval queue.
    private var automationCoordinator: AutomationCoordinator!
    /// Per-project checks after a turn that changed files (`VerifyModel`).
    private let verifyModel = VerifyModel()
    /// The question about a fetched verify.toml, while it's up.
    private var verifyDialog: VerifyTrustDialog?
    /// The Changes panel's pull request through gh (`PullRequestModel`).
    private let pullRequestModel = PullRequestModel()
    private lazy var sessionHandoffCoordinator = SessionHandoffCoordinator(host: self)
    /// Mirrors pane attention events to native macOS notifications (opt-in).
    private var notificationCoordinator: NotificationCoordinator!
    /// A remote window's.
    private var remotePill: RemoteHostPill?
    private var remoteWindowsPill: RemoteWindowsPill?
    private var remoteFailureView: RemoteFailureView?
    private var remoteBanner: RemoteDisconnectedBanner?
    /// What the host has to say, until there's a pane to show it in.
    private var hostNotices: [String] = []
    /// Per-session "auto-approve agent edits" toggle (menu-driven). Layered on
    /// top of the `[approval]` config mode; resets on relaunch.
    private var sessionAutoApproveEdits = false

    convenience init() {
        Log.debug("🏗️ Creating MainWindowController...", category: "app")

        let config = Config.load()
        Theme.shared.loadFromConfig(config)
        SidebarText.loadFromConfig(config)
        Log.debug("✅ Config loaded", category: "app")

        let window = MainWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        Log.debug("✅ NSWindow created", category: "app")

        window.title = RemoteWindow.current.map { "Cortland: \($0.name)" } ?? "Cortland"
        // A remote window's frame is its own, never the local window's.
        let frameName = RemoteWindow.current == nil ? "MainWindow" : "RemoteWindow"
        window.setFrameAutosaveName(frameName)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        window.alphaValue = 1.0
        window.hasShadow = true

        // Make window movable by background
        window.isMovableByWindowBackground = true

        // Restore the frame saved under the autosave name; only center on the
        // very first launch, when there's nothing to restore. (setFrameUsingName
        // returns false when no saved frame exists.)
        if !window.setFrameUsingName(frameName) {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        Log.debug("✅ Window configured", category: "app")

        self.init(window: window)
        self.config = config
        self.tabController = TabController(host: self)
        self.paletteCommandRegistry = PaletteCommandRegistry(host: self)
        self.worktreeFlowController = WorktreeFlowController(host: self)
        Log.debug("✅ WindowController initialized", category: "app")

        // Must run before setupUI(): pane environments snapshot AgentApprovalState
        // at spawn, and setupUI creates the initial tab. Synced any later, the
        // first pane launches agents without the approval flags (manual mode)
        // while every subsequent pane gets them.
        syncAgentAutoApprove()

        // Before the UI: the Changes panel follows it as soon as it exists.
        setupPullRequests()
        setupUI()
        Log.debug("✅ UI setup completed", category: "app")

        setupIPC()
        Log.debug("✅ IPC server started", category: "app")

        // Checks and the alarm read files, which are on the host in a remote window.
        if RemoteWindow.current == nil {
            setupVerify()
            RiskCenter.shared.setEnabled(config.alarmEnabled)
        }

        notificationCoordinator = NotificationCoordinator(
            host: self,
            config: config.notifications ?? NotificationsConfig()
        )

        setupConfigWatcher()
        setupSessionPersistence()
    }

    /// Reflects the effective auto-approve preference into each installed agent's
    /// own permission system so agents launched in panes stop prompting. Per-agent
    /// and best-effort — only affects future launches, so failures are logged, not
    /// surfaced. Called at launch (which also reverts a stale value left by last
    /// session's menu toggle) and whenever the state changes.
    private func syncAgentAutoApprove() {
        // Its host's agents run under the host's mode, and this Mac's files are the local window's.
        guard RemoteWindow.current == nil else { return }
        var resolvedMode = ApprovalMode(configValue: effectiveApprovalMode)
        AgentApprovalState.mode = resolvedMode
        AgentApprovalState.sandboxAutoApprove = config.sandbox?.autoApprove ?? true
        do {
            try AgentApprovalState.persistMode()
        } catch {
            // A stale permissive snapshot must never widen the direct-worker
            // path after a failed downgrade. persistMode fail-closes the file
            // before replacement; mirror that choice in process memory.
            resolvedMode = .ask
            AgentApprovalState.mode = .ask
            Log.error("Failed to persist agent approval mode; falling back to ask: \(error)", category: "app")
        }
        let mode = resolvedMode.rawValue
        // Scope Claude's permission mode to Cortland-launched sessions instead of
        // writing it into global settings: record the live value for new panes and
        // migrate away any managed defaultMode an older build left machine-wide.
        AgentApprovalState.claudePermissionMode =
            AgentIntegrationInstaller.claudePermissionMode(forApprovalMode: mode)
        do {
            try AgentIntegrationInstaller.clearManagedClaudeDefaultMode()
        } catch {
            Log.debug("Failed to clear legacy Claude defaultMode: \(error)", category: "app")
        }
        // Scope Codex's approval/sandbox flags to Cortland-launched sessions the
        // same way (per-session flags, not a global config.toml write), and
        // migrate away any managed keys an older build left machine-wide.
        AgentApprovalState.codexApprovalArgs =
            AgentIntegrationInstaller.codexApprovalFlags(forApprovalMode: mode)
        AgentApprovalState.agyApprovalArgs =
            AgentIntegrationInstaller.agyApprovalFlags(forApprovalMode: mode)
        do {
            try AgentIntegrationInstaller.clearManagedCodexAutoApprove()
        } catch {
            Log.debug("Failed to clear legacy Codex approval keys: \(error)", category: "app")
        }
    }

    /// Effective Cortland approval level (ask/auto/review/bypass):
    /// the persistent `[approval]` mode, but View ▸ Auto-approve Agent Edits forces
    /// at least "auto" for the session and never downgrades a configured "review" or
    /// "bypass" (both already auto-approve more than the toggle grants).
    private var effectiveApprovalMode: String {
        let configMode = ApprovalMode(configValue: config.approval?.mode ?? "ask")
        if configMode == .bypass || configMode == .review { return configMode.rawValue }
        if sessionAutoApproveEdits { return "auto" }
        return configMode.rawValue
    }

    /// Restores the on-disk approval-mode file back to the config's own mode on
    /// app quit so a per-session auto-approve toggle does not leak to windowless
    /// workers or shells after the app exits.
    func resetSessionApprovalModeForQuit(modeFileURL: URL = AgentApprovalState.modeFileURL) {
        guard RemoteWindow.current == nil else { return }
        sessionAutoApproveEdits = false
        AgentApprovalState.restoreConfigMode(config.approval?.mode ?? "ask", to: modeFileURL)
    }

    private func setupConfigWatcher() {
        configWatcher.onChange = { [weak self] in
            guard let self = self else { return }
            Log.debug("🔄 Config file changed on disk, reloading", category: "app")
            let newConfig = Config.load()
            // A save mid-edit can leave the file unparseable; Config.load() then
            // returns defaults. Keep the running config until it parses again.
            guard !newConfig.loadDidFail else {
                Log.error("Config file failed to parse; keeping the running config", category: "app")
                return
            }
            Theme.shared.loadFromConfig(newConfig)
            self.applyRuntimeConfig(newConfig)
            RemoteAgent.shared.apply(newConfig.remoteEnabled)
        }
        configWatcher.start()
    }

    private func setupSessionPersistence() {
        sessionSaveTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSession() }
        }

        if let window = window {
            // Become the window delegate so windowShouldClose can veto a close
            // that would kill running agents (see the NSWindowDelegate extension).
            window.delegate = self
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowWillClose),
                name: NSWindow.willCloseNotification,
                object: window
            )
        }
    }

    /// Panes whose agent is actively running or waiting on the user — the
    /// states whose work is lost by quitting. Drives the close confirmation.
    /// The panes quitting or closing the window would end: not the agent
    /// view's, whose worker runs on headless.
    private var closingPanes: [PaneModel] { tabs.filter { !$0.isAgentView }.flatMap(\.panes) }

    /// The workers cortlandd runs with no pane, the agent view's included.
    private var headlessWorkers: [HeadlessWorker] { automationCoordinator?.headless.running ?? [] }

    private var busyAgentPaneCount: Int {
        tabs.filter { !$0.isAgentView }.reduce(0) { count, tab in
            count + tab.panes.filter { $0.agentState == .working || $0.agentState == .ready }.count
        }
    }

    /// Editor panes among `panes` holding unsaved edits. Unlike a busy session,
    /// which the user can restart, these are work that only exists in the
    /// buffer — so every close path confirms them (mouse X included) and
    /// `behavior.confirm_close` doesn't gate them.
    private func modifiedEditors(in panes: [PaneModel]) -> [EditorViewController] {
        panes.compactMap { pane in
            guard let editor = pane.editorViewController, editor.isModified else { return nil }
            return editor
        }
    }

    /// Returns true when it is safe to close/quit: nothing would be lost, or the
    /// user confirmed via the alert. Returns false to abort the close. Called
    /// from both windowShouldClose (close button) and applicationShouldTerminate
    /// (⌘Q), so it covers everything every tab holds — busy agents and editor
    /// buffers with unsaved edits alike, in one alert. Sessions that can run on
    /// get an alert of their own, to keep or end them.
    func confirmCloseWithUnsavedWork() -> Bool {
        // A remote window only detaches: everything on the host runs on.
        if RemoteWindow.current != nil { return true }
        tabController.keepsSessionsOnQuit = nil
        let editors = modifiedEditors(in: tabs.flatMap(\.panes))
        if let keepOrEnd = keepOrEndConfirmation() {
            if let unsaved = CloseConfirmation.quit(busyPaneCount: 0, modifiedFileNames: editors.map(\.fileName)),
               !runConfirmation(unsaved, dirtyEditors: editors) { return false }
            return runKeepOrEnd(keepOrEnd)
        }
        guard let confirmation = CloseConfirmation.quit(
            busyPaneCount: busyAgentPaneCount,
            modifiedFileNames: editors.map(\.fileName),
            runningOn: CloseConfirmation.RunningOn(panes: closingPanes, headless: headlessWorkers, config: config)
        ) else { return true }

        return runConfirmation(confirmation, dirtyEditors: editors)
    }

    var keepsSessionsOnQuit: Bool { tabController.willKeepSessionsOnQuit }

    private func keepOrEndConfirmation() -> CloseConfirmation? {
        var runningOn = CloseConfirmation.RunningOn(panes: closingPanes, headless: headlessWorkers)
        runningOn?.queueLeadCount = closingPanes.filter {
            $0.terminalViewController?.canRunOnAfterQuit == true && automationCoordinator?.isActiveQueueLead($0) == true
        }.count
        return .quitKeepingOrEnding(runningOn: runningOn, confirmSessionClose: config.behavior.confirmClose)
    }

    /// `keep_running_on_quit` picks the default button.
    private func runKeepOrEnd(_ confirmation: CloseConfirmation) -> Bool {
        let alert = NSAlert()
        alert.messageText = confirmation.messageText
        alert.informativeText = confirmation.informativeText
        alert.alertStyle = .warning
        let keepFirst = config.sessions?.keepRunningOnQuit ?? true
        let titles = [confirmation.proceedButtonTitle, confirmation.endButtonTitle ?? ""]
        let buttons = (keepFirst ? titles : titles.reversed()).map { alert.addButton(withTitle: $0) }
        if keepFirst { buttons[1].hasDestructiveAction = true }
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: tabController.keepsSessionsOnQuit = keepFirst
        case .alertSecondButtonReturn: tabController.keepsSessionsOnQuit = !keepFirst
        default: return false
        }
        return true
    }

    /// Confirmation for keyboard-driven closes (⌘W tab, ⇧⌘W pane), so a stray
    /// keystroke can't silently kill sessions. Returns true when the close may
    /// proceed: nothing would be lost, or the user confirmed. `panes` is the set
    /// being closed, so busy agents and unsaved files there get called out.
    private func confirmKeyboardClose(target: String, panes: [PaneModel]) -> Bool {
        confirmClose(target: target, panes: panes, confirmSessionClose: config.behavior.confirmClose)
    }

    /// Confirmation for mouse-driven closes (a pane's or a tab's X). Sessions
    /// stay prompt-free here by design — a click on the X isn't a stray
    /// keystroke — but an unsaved editor buffer still prompts, on this path like
    /// every other.
    func didReopenDaemonSessions() {
        automationCoordinator?.refreshTaskViews()
        automationCoordinator?.syncWindowStateToDaemon()
    }

    /// Confirmation for mouse-driven closes (a pane's or a tab's X). Respects
    /// `behavior.confirm_close` for terminal/agent sessions, and always prompts
    /// for unsaved editor buffers.
    func confirmMouseClose(target: String, panes: [PaneModel]) -> Bool {
        confirmClose(target: target, panes: panes, confirmSessionClose: config.behavior.confirmClose)
    }

    private func confirmClose(target: String, panes: [PaneModel], confirmSessionClose: Bool) -> Bool {
        if target == "window", RemoteWindow.current != nil { return true }
        // Closing the window quits, so it asks what quitting does.
        if target == "window", keepOrEndConfirmation() != nil { return confirmCloseWithUnsavedWork() }
        let editors = modifiedEditors(in: panes)
        guard var confirmation = CloseConfirmation.close(
            target: target,
            terminalPaneCount: panes.filter { $0.paneType == .terminal }.count,
            busyPaneCount: panes.filter { $0.agentState == .working || $0.agentState == .ready }.count,
            modifiedFileNames: editors.map(\.fileName),
            confirmSessionClose: confirmSessionClose,
            // A window's leads can run on, so quitting has words of its own.
            leads: target == "window" ? nil : automationCoordinator?.leads(closing: panes)
        ) else { return true }

        // Closing the window quits.
        if target == "window", let runningOn = CloseConfirmation.RunningOn(panes: panes, config: config) {
            confirmation = .closeWindow(busyPaneCount: busyAgentPaneCount, modifiedFileNames: editors.map(\.fileName),
                                        runningOn: runningOn)
        }

        return runConfirmation(confirmation, dirtyEditors: editors)
    }

    /// Runs a `CloseConfirmation` as an alert and reports whether the close may
    /// proceed. When there are unsaved buffers the alert leads with Save, which
    /// saves each of them through the editor's own save path (so an
    /// external-change or encoding prompt still applies); a save the user
    /// cancels, or one that fails, aborts the close too. Closing without saving
    /// deletes the copies kept for recovery.
    private func runConfirmation(_ confirmation: CloseConfirmation, dirtyEditors: [EditorViewController]) -> Bool {
        Self.runConfirmation(confirmation, dirtyEditors: dirtyEditors) { $0.runModal() }
    }

    /// Internal for unit tests, which answer the alert without showing it.
    static func runConfirmation(
        _ confirmation: CloseConfirmation,
        dirtyEditors: [EditorViewController],
        answer: (NSAlert) -> NSApplication.ModalResponse
    ) -> Bool {
        let response = answer(alert(for: confirmation))
        guard confirmation.offersSave else { return response == .alertFirstButtonReturn }
        switch response {
        case .alertFirstButtonReturn:
            return dirtyEditors.allSatisfy { $0.saveFile() }
        case .alertThirdButtonReturn:
            dirtyEditors.forEach { $0.discardUnsavedEdits() }
            return true
        default:
            return false
        }
    }

    /// Internal for unit tests.
    static func alert(for confirmation: CloseConfirmation) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = confirmation.messageText
        alert.informativeText = confirmation.informativeText
        alert.alertStyle = .warning
        guard confirmation.offersSave else {
            let proceed = alert.addButton(withTitle: confirmation.proceedButtonTitle)
            let cancel = alert.addButton(withTitle: "Cancel")
            if confirmation.cancelIsDefault {
                proceed.keyEquivalent = ""
                cancel.keyEquivalent = "\r"
                // Return takes the place of Cancel's Escape, so an unseen button keeps that.
                let escape = NSButton(title: "", target: cancel, action: #selector(NSButton.performClick(_:)))
                escape.keyEquivalent = "\u{1B}"
                escape.isBordered = false
                escape.isTransparent = true
                escape.refusesFirstResponder = true
                escape.setAccessibilityElement(false)
                escape.frame = .zero
                alert.window.contentView?.addSubview(escape)
            }
            return alert
        }
        // Buttons lay out right to left in the order they're added, so this is
        // the standard macOS document alert: [Discard] [Cancel] [Save].
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: confirmation.proceedButtonTitle)
        return alert
    }

    @objc private func windowWillClose() {
        saveSession()

        // Don't strand hook processes blocked on approval: let the coordinator
        // cancel the visible sheet and resolve the queue.
        automationCoordinator?.prepareForWindowClose()
        verifyModel.stopAll()

        // Tie Preferences to the main window's lifecycle. Otherwise it's a
        // separate NSWindow that keeps the app alive (and visible) after the
        // main window closes, so applicationShouldTerminateAfterLastWindowClosed
        // never fires.
        preferencesWindowController?.close()
        preferencesWindowController = nil
    }

    private func setupUI() {
        guard let window = window else { return }

        window.contentView?.wantsLayer = true
        window.contentView?.layer?.backgroundColor = NSColor.clear.cgColor
        configureWindowBackgroundEffect()

        setupTitlebarBackground()
        setupTabBarSpacer()
        setupTabBar()
        setupActivityBar()
        setupSidebar()
        setupMainContent()

        layoutViews()
        if let remote = RemoteWindow.current { setupRemoteViews(remote) }

        // Create initial tab(s) after all views are set up
        tabController.restoreOrCreateInitialTab()
    }

    // MARK: - Session save/restore

    /// Forwards to the tab controller, which owns the tab/pane tree. Called from
    /// the autosave timer and windowWillClose.
    func saveSession() {
        tabController.saveSession()
    }

    /// Appends the session's cost roll-up to the JSONL history. Called once at
    /// app termination (see `applicationWillTerminate`).
    func recordSessionCosts() {
        tabController.recordSessionCosts()
    }

    /// Keeps the editors' last unsaved edits for recovery. Called once at app
    /// termination.
    func keepUnsavedEdits() {
        tabController.keepUnsavedEdits()
    }

    private func setupTitlebarBackground() {
        titlebarBackgroundView = TitlebarBackgroundView()
        titlebarBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        window?.contentView?.addSubview(titlebarBackgroundView)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(themeDidChange),
            name: .themeDidChange,
            object: nil
        )
    }

    private func setupTabBarSpacer() {
        tabBarSpacerView = TitlebarBackgroundView()
        tabBarSpacerView.translatesAutoresizingMaskIntoConstraints = false
        window?.contentView?.addSubview(tabBarSpacerView)
    }

    private func setupTabBar() {
        tabBarView = TabBarView()
        tabBarView.delegate = self
        tabBarView.translatesAutoresizingMaskIntoConstraints = false
        window?.contentView?.addSubview(tabBarView)
    }

    private func setupActivityBar() {
        activityBarView = ActivityBarView()
        activityBarView.delegate = self
        activityBarView.topInset = CGFloat(config.window.padding)
        activityBarView.translatesAutoresizingMaskIntoConstraints = false
        window?.contentView?.addSubview(activityBarView)
    }

    private func setupSidebar() {
        sidebarContainerView = SidebarContainerView()
        sidebarContainerView.delegate = self
        sidebarContainerView.setVisible(false)
        applyQueueEnabled()
        sidebarContainerView.translatesAutoresizingMaskIntoConstraints = false
        window?.contentView?.addSubview(sidebarContainerView)

        // Extension panels: take the current set now, then follow changes.
        extensionsDidChange()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(extensionsDidChange),
            name: .extensionsDidChange,
            object: ExtensionRegistry.shared
        )

        sidebarResizeHandle = SidebarResizeHandle()
        sidebarResizeHandle.isHidden = true
        sidebarResizeHandle.onDrag = { [weak self] delta in
            self?.resizeSidebar(by: delta)
        }
        sidebarResizeHandle.translatesAutoresizingMaskIntoConstraints = false
        window?.contentView?.addSubview(sidebarResizeHandle)
    }

    private func setupMainContent() {
        mainContentView = NSView()
        mainContentView.wantsLayer = true
        // Keep main content transparent so blur shows through terminal
        mainContentView.layer?.backgroundColor = NSColor.clear.cgColor
        mainContentView.layer?.isOpaque = false
        mainContentView.translatesAutoresizingMaskIntoConstraints = false
        window?.contentView?.addSubview(mainContentView)
        if let sidebarResizeHandle {
            window?.contentView?.addSubview(sidebarResizeHandle, positioned: .above, relativeTo: mainContentView)
        }
    }

    private func layoutViews() {
        guard let contentView = window?.contentView else { return }

        sidebarWidthConstraint = sidebarContainerView.widthAnchor.constraint(equalToConstant: 0)
        // A remote window's pill pushes the tabs along.
        let tabBarLeading = tabBarView.leadingAnchor.constraint(equalTo: mainContentView.leadingAnchor)
        tabBarLeading.priority = .defaultHigh - 50  // under the pill's own width

        NSLayoutConstraint.activate([
            // Fill the transparent native titlebar area with the app theme.
            titlebarBackgroundView.topAnchor.constraint(equalTo: contentView.topAnchor),
            titlebarBackgroundView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            titlebarBackgroundView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            titlebarBackgroundView.bottomAnchor.constraint(equalTo: contentView.safeAreaLayoutGuide.topAnchor),

            // Fill the left spacer next to the tab strip so the whole chrome band matches.
            tabBarSpacerView.topAnchor.constraint(equalTo: contentView.safeAreaLayoutGuide.topAnchor),
            tabBarSpacerView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tabBarSpacerView.trailingAnchor.constraint(equalTo: tabBarView.leadingAnchor),
            tabBarSpacerView.bottomAnchor.constraint(equalTo: tabBarView.bottomAnchor),

            // Keep tabs below the native titlebar/traffic-light safe area.
            tabBarView.topAnchor.constraint(equalTo: contentView.safeAreaLayoutGuide.topAnchor),
            tabBarLeading,
            tabBarView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            tabBarView.heightAnchor.constraint(equalToConstant: 36),

            // Activity bar starts below tab bar
            activityBarView.topAnchor.constraint(equalTo: tabBarView.bottomAnchor),
            activityBarView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            activityBarView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            activityBarView.widthAnchor.constraint(equalToConstant: 48),

            // Sidebar starts below tab bar, to the right of activity bar
            sidebarContainerView.topAnchor.constraint(equalTo: tabBarView.bottomAnchor),
            sidebarContainerView.leadingAnchor.constraint(equalTo: activityBarView.trailingAnchor),
            sidebarContainerView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            sidebarWidthConstraint,

            sidebarResizeHandle.topAnchor.constraint(equalTo: sidebarContainerView.topAnchor),
            sidebarResizeHandle.bottomAnchor.constraint(equalTo: sidebarContainerView.bottomAnchor),
            sidebarResizeHandle.centerXAnchor.constraint(equalTo: sidebarContainerView.trailingAnchor),
            sidebarResizeHandle.widthAnchor.constraint(equalToConstant: 8),

            // Main content starts below tab bar, to the right of sidebar
            mainContentView.topAnchor.constraint(equalTo: tabBarView.bottomAnchor),
            mainContentView.leadingAnchor.constraint(equalTo: sidebarContainerView.trailingAnchor),
            mainContentView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            mainContentView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])

        setupKeyboardShortcuts()
        setupCWDTracking()
    }

    @objc private func themeDidChange() {
        titlebarBackgroundView?.applyTheme()
        tabBarSpacerView?.applyTheme()
        configureWindowBackgroundEffect()
        // Repaint open terminals so a theme switch (or an Auto light/dark flip)
        // applies live rather than only to newly opened panes.
        for tab in tabs {
            for pane in tab.panes {
                pane.terminalViewController?.applyConfig(config)
                pane.editorViewController?.applyConfig(config)
            }
        }
    }

    func applyRuntimeConfig(_ newConfig: Config) {
        config = newConfig
        SidebarText.loadFromConfig(newConfig)
        applyQueueEnabled()
        window?.alphaValue = 1.0
        configureWindowBackgroundEffect()
        activityBarView?.topInset = CGFloat(newConfig.window.padding)
        sidebarContainerView?.setShowHiddenFiles(newConfig.editor?.showHiddenFiles ?? false)
        automationCoordinator?.setSessionTitles(newConfig.sessionTitles ?? SessionTitlesConfig())

        for tab in tabs {
            for pane in tab.panes {
                pane.terminalViewController?.applyConfig(newConfig)
                pane.editorViewController?.applyConfig(newConfig)
                pane.uncommittedChangesViewController?.applyConfig(newConfig)
            }
        }

        notificationCoordinator?.updateConfig(newConfig.notifications ?? NotificationsConfig())
        syncAgentAutoApprove()
        guard RemoteWindow.current == nil else { return }
        automationCoordinator?.notifyDaemonConfigReload()
        verifyModel.reloadAll()
        RiskCenter.shared.setEnabled(newConfig.alarmEnabled)
    }

    private func configureWindowBackgroundEffect() {
        guard let window else { return }

        if config.window.enableBlur {
            window.isOpaque = false
            window.backgroundColor = .white.withAlphaComponent(0.001)
            setBackgroundBlurRadius(20)
        } else {
            setBackgroundBlurRadius(0)
            window.isOpaque = true
            window.backgroundColor = AppTheme.windowBackground
        }
    }

    private func setBackgroundBlurRadius(_ radius: Int32) {
        guard let window else { return }
        _ = CGSSetWindowBackgroundBlurRadius(
            CGSDefaultConnectionForThread(),
            window.windowNumber,
            radius
        )
    }

    private func setupKeyboardShortcuts() {
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            // An open proof card has the keys: the shortcuts that go to a tab
            // still work from it.
            let fromCard = ProofCenter.shared.isCardWindow(event.window)
                && self.keyboardCommandRouter.command(for: event, tabCount: self.tabs.count)?.goesToTab == true
            guard event.window === self.window || fromCard else { return event }
            return self.handleKeyDown(event) ? nil : event
        }

        // A single window-wide click monitor, routed only to the active tab's
        // split controller. Previously every tab's controller installed its own
        // monitor, so a click was hit-tested against hidden tabs too and could
        // yank focus to whichever tab's panes happened to overlap the point.
        clickEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self = self, event.window === self.window else { return event }
            self.currentPaneSplitController?.activatePane(containing: event)
            return event
        }
    }

    deinit {
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
        }
        if let clickEventMonitor {
            NSEvent.removeMonitor(clickEventMonitor)
        }
    }

    private func setupCWDTracking() {
        // A risky change warning came or went: the badge counts it.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(riskWarningsChanged(_:)),
            name: .riskWarningsChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(terminalCWDChanged(_:)),
            name: .terminalCWDChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneDirtyStateChanged(_:)),
            name: .paneDirtyStateChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneTitleChanged(_:)),
            name: .paneTitleChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneCommandStatusChanged(_:)),
            name: .paneCommandStatusChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneOpenURLRequested(_:)),
            name: .paneOpenURLRequested,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneOpenFileRequested(_:)),
            name: .paneOpenFileRequested,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneAgentStateChanged(_:)),
            name: .paneAgentStateChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(pendingApprovalsChanged(_:)),
            name: .pendingApprovalsChanged,
            object: nil
        )

        // A failed command counts toward the Agents badge.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneCommandAttentionChanged),
            name: .paneCommandAttentionChanged,
            object: nil
        )

        // Shell prompt returned (OSC 133 D): re-check git root without cache.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paneCommandFinished(_:)),
            name: .paneCommandStatusChanged,
            object: nil
        )
    }

    @objc private func paneCommandAttentionChanged() {
        refreshAgentsBadge()
    }

    @objc private func paneCommandFinished(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel,
              let activeTab = tabs[safe: activeTabIndex],
              activeTab.activePane?.id == pane.id,
              let directory = pane.resolvedWorkingDirectory() else { return }
        sidebarContainerView.promptReturned(paneID: pane.id.uuidString, directory: directory)
    }

    @objc private func terminalCWDChanged(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let directory = userInfo["directory"] as? String else { return }

        var paneID: String?
        if let pane = notification.object as? PaneModel,
           let activeTab = tabs[safe: activeTabIndex] {
            guard activeTab.activePane?.id == pane.id else { return }
            paneID = pane.id.uuidString
        }

        // Update sidebar panels to show current active pane directory.
        sidebarContainerView.updateFileTree(path: directory, paneID: paneID)
    }

    @objc private func paneDirtyStateChanged(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel else { return }

        // Find the tab containing this pane and aggregate dirty state across all
        // its panes — a single pane going clean must not clear the tab's dot
        // while a sibling editor is still modified. The notification only serves
        // as the trigger. (Mirrors saveCurrentFile's aggregation.)
        for tab in tabs {
            if tab.panes.contains(where: { $0.id == pane.id }) {
                let isTabDirty = tab.panes.contains { $0.editorViewController?.isModified == true }
                // textDidChange fires this on every keystroke; only rebuild the
                // tab bar when the aggregate actually flips.
                if tab.isDirty != isTabDirty {
                    tab.isDirty = isTabDirty
                    updateTabBar()
                }
                break
            }
        }
    }

    @objc private func paneTitleChanged(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel else { return }

        // Find the tab containing this pane
        for tab in tabs {
            if tab.panes.contains(where: { $0.id == pane.id }) {
                // Only update if this is the active pane in the tab
                if tab.activePane?.id == pane.id {
                    tab.updateTitleFromActivePane()
                    updateTabBar()
                }
                break
            }
        }
    }

    @objc private func paneOpenFileRequested(_ notification: Notification) {
        guard let path = notification.userInfo?["path"] as? String else { return }
        if let last = lastOpenedFile, last.path == path, Date().timeIntervalSince(last.at) < 0.7 {
            return
        }
        lastOpenedFile = (path, Date())
        let line = notification.userInfo?["line"] as? Int
        openFileInEditor(URL(fileURLWithPath: path), atLine: line ?? 1, highlighting: nil)
    }

    @objc private func paneOpenURLRequested(_ notification: Notification) {
        guard let url = notification.userInfo?["url"] as? URL else { return }
        if let last = lastOpenedURL, last.url == url, Date().timeIntervalSince(last.at) < 0.7 {
            return
        }
        lastOpenedURL = (url, Date())
        guard TerminalLinkNormalizer.requiresOpenConfirmation(url) else {
            NSWorkspace.shared.open(url)
            return
        }
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Open this link?"
        alert.informativeText = "A program in this pane printed a link that opens in another app:\n\n\(url.absoluteString)"
        // Cancel goes first so Return dismisses rather than launches.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Open")
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @objc private func paneCommandStatusChanged(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel else { return }
        let status = notification.userInfo?["status"] as? TerminalCommandStatus

        for tab in tabs {
            if tab.panes.contains(where: { $0.id == pane.id }) {
                // A non-zero exit in a pane the user isn't looking at joins the
                // attention cycle; a zero exit clears any earlier mark. "Being
                // viewed" means the active pane of the active tab. Setting the
                // mark posts, so the agents panel refreshes on its own.
                if let status = status {
                    let viewed = tab.isActive && tab.activePane?.id == pane.id
                    pane.setFailedCommandAttention(
                        PaneModel.shouldMarkAttention(commandSucceeded: status.succeeded, paneIsBeingViewed: viewed)
                    )
                }

                // Only surface status from the pane the tab is showing as active.
                guard tab.activePane?.id == pane.id else { break }
                tab.lastCommandFailed = status.map { !$0.succeeded } ?? false
                tab.lastCommandTooltip = status.map { "Last command: \($0.summary)" }
                updateTabBar()
                break
            }
        }
    }

    @objc private func paneAgentStateChanged(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel,
              let state = notification.userInfo?["agentState"] as? AgentState else { return }
        if let previous = notification.userInfo?["previousAgentState"] as? AgentState {
            showChangesIfTurnChangedFiles(pane: pane, from: previous, to: state)
        }

        if let tab = tabs.first(where: { $0.panes.contains(where: { $0.id == pane.id }) }) {
            // PaneModel has already stored the new state. Aggregate all panes
            // so an idle sibling cannot mask one that is working or blocked.
            tab.updateAgentStateFromPanes()
            applyAgentState(tab.agentState, to: tab, alerting: Self.alerts(notification, to: tab.agentState))
        }
    }

    /// A change to `state` bounces the Dock icon.
    static func alerts(_ notification: Notification? = nil, to state: AgentState) -> Bool {
        notification?.userInfo?["recovered"] == nil && (state == .ready || state == .done)
    }

    /// Single path for agent state changes regardless of how they arrived
    /// (OSC termprop from the shell vs the IPC socket): updates the tab dot,
    /// the activity-bar badge, and alerts the user when input is needed.
    private func applyAgentState(_ state: AgentState, to tab: TabModel, alerting: Bool) {
        tab.agentState = state
        updateTabBar()
        refreshAgentsBadge()

        // Dock-bounce attention stays unconditional; the actual system
        // notification for ready/done is handled opt-in by NotificationCoordinator
        // (observing .paneAgentStateChanged), gated by the [notifications] config.
        if alerting {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    /// Updates the activity-bar badge with everything waiting on the user:
    /// agents that need input or whose command failed (not counting one held
    /// by an edit for review), plus edits queued for approval.
    func refreshAgentsBadge() {
        let pending = ApprovalQueue.shared.pending
        let headless = automationCoordinator?.headless
        let risky = RiskCenter.shared.panesNeedingYou()
        // One the agent view shows counts once.
        let waiting = AgentInbox.needsYou(panes: tabs.flatMap(\.panes), held: Set(pending.compactMap(\.paneID)),
                                          risky: risky.subtracting(headless?.paneIDs ?? []))
            + AgentInbox.headlessNeedsYou(headless?.all ?? [], risky: risky)
        activityBarView.updateAgentsBadge(count: waiting + pending.count)
    }

    @objc private func riskWarningsChanged(_ notification: Notification) {
        refreshAgentsBadge()
    }

    /// The last pending-approval count, so queue-change notifications can tell
    /// growth (ask for attention) from shrinkage (just refresh the badge).
    private var lastPendingApprovalCount = 0

    /// The approvals queue changed: sync the badge, and when a new edit landed,
    /// bounce the Dock icon the way a blocked agent does. Its notification is
    /// NotificationCoordinator's.
    @objc private func pendingApprovalsChanged(_ notification: Notification) {
        let pending = ApprovalQueue.shared.pending
        defer { lastPendingApprovalCount = pending.count }
        refreshAgentsBadge()

        guard pending.count > lastPendingApprovalCount else { return }
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// Forwards to the tab controller. Public entry point used by the menu,
    /// command palette, keyboard router, and AppDelegate. Returns false when
    /// a remote window's host is away.
    @discardableResult
    func createNewTab(workingDirectory: String? = nil, command: [String]? = nil) -> Bool {
        tabController.createNewTab(workingDirectory: workingDirectory, command: command, byUser: true)
    }

    private func updateTabBar() {
        tabBarView.updateTabs(tabs, activeIndex: activeTabIndex)
        automationCoordinator?.notifyDaemonTabTitles()
        tabController.hostLayoutsChanged()
    }

    func syncSidebarToActiveTab() {
        // Keep the agents panel's highlighted row on the active tab's agent.
        sidebarContainerView.refreshAgents()
        automationCoordinator?.notifyDaemonFocus(paneID: tabs[safe: activeTabIndex]?.activePane?.id)

        guard let directory = currentSidebarDirectoryForActiveTab() else { return }
        let paneID = tabs[safe: activeTabIndex]?.activePane?.id.uuidString
        sidebarContainerView.updateFileTree(path: directory, paneID: paneID)

        // Keep the file tree pointed at whatever the active tab is editing:
        // expand to and highlight that file, or clear the selection otherwise.
        if let editorPath = activeEditorFilePath() {
            sidebarContainerView.revealFile(URL(fileURLWithPath: editorPath))
        } else {
            sidebarContainerView.clearFileSelection()
        }
    }

    private func activeEditorFilePath() -> String? {
        guard let activeTab = tabs[safe: activeTabIndex] else { return nil }
        let editorPane =
            activeTab.activePane.flatMap { $0.paneType == .editor ? $0 : nil } ??
            activeTab.panes.first(where: { $0.paneType == .editor })
        return editorPane?.editorViewController?.filePath
    }

    private func currentSidebarDirectoryForActiveTab() -> String? {
        guard let activeTab = tabs[safe: activeTabIndex] else { return nil }

        if let activePaneDirectory = directoryForSidebar(from: activeTab.activePane) {
            return activePaneDirectory
        }

        return activeTab.panes.compactMap { directoryForSidebar(from: $0) }.first
    }

    private func directoryForSidebar(from pane: PaneModel?) -> String? {
        guard let pane = pane else { return nil }

        if let directory = pane.resolvedWorkingDirectory() {
            return directory
        }

        return nil
    }

    private func switchToTab(index: Int) {
        tabController.switchToTab(index: index, byUser: true)
    }

    private func closeTab(index: Int) {
        tabController.closeTab(index: index)
    }
}

extension KeyboardCommand {
    /// It shows another tab, or opens one.
    var goesToTab: Bool {
        switch self {
        case .cycleTabs, .selectTab, .newTab, .focusAgentAttention: return true
        default: return false
        }
    }
}

extension MainWindowController: TabBarDelegate {
    func tabBar(_ tabBar: TabBarView, didSelectTab index: Int) {
        switchToTab(index: index)
    }

    func tabBar(_ tabBar: TabBarView, didCloseTab index: Int) {
        // Mirror TabController.closeTab's last-tab guard so no confirmation
        // shows for a close that would be refused anyway.
        if tabs[safe: index]?.isAgentView == true {
            tabController.closeAgentView()
            return
        }
        guard tabs.count > 1, let tab = tabs[safe: index] else { return }
        guard confirmMouseClose(target: "tab", panes: tab.panes) else { return }
        closeTab(index: index)
    }

    func tabBar(_ tabBar: TabBarView, didMoveTab fromIndex: Int, to toIndex: Int) {
        tabController.moveTab(from: fromIndex, to: toIndex)
    }

    func tabBar(_ tabBar: TabBarView, didRenameTab index: Int, to title: String?) {
        guard let tab = tabs[safe: index] else { return }
        tab.customTitle = title
        updateTabBar()
    }

    func tabBar(_ tabBar: TabBarView, didRequestRenamePaneForTab index: Int) {
        guard let tab = tabs[safe: index] else { return }
        renamePane(in: tab)
    }

    /// Asks for a name for the tab's focused pane (the first terminal when the
    /// focused pane is an editor or changes pane), so cortland-ctl and agents
    /// can call it by name. Empty clears it. A name that breaks a rule says
    /// why and asks again.
    func renamePane(in tab: TabModel) {
        guard let pane = tab.activePane?.paneType == .terminal
                ? tab.activePane : tab.panes.first(where: { $0.paneType == .terminal }) else { return }
        var draft = pane.name ?? ""
        var problem: String?
        while true {
            let alert = NSAlert()
            alert.messageText = "Rename Pane #\(pane.shortID)"
            alert.informativeText = problem
                ?? "cortland-ctl and agents can call this pane by its name. Leave empty to clear it."
            alert.addButton(withTitle: "Rename")
            alert.addButton(withTitle: "Cancel")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            field.stringValue = draft
            field.placeholderString = "reviewer"
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            draft = field.stringValue
            guard let error = automationCoordinator?.renamePane(pane, to: draft) else { break }
            problem = error
        }
        updateTabBar()
    }

    var tabBarOffersSandbox: Bool { config.sandbox?.enabled == true }

    /// As Linux's tab menu: a split is of that tab's active pane, to the
    /// right. From a sandboxed pane, what opens keeps its workspace, and stays
    /// offline, or limited to its hosts, if it is.
    func tabBar(_ tabBar: TabBarView, didRequest open: SandboxedOpen, forTab index: Int) {
        if open != .tab { tabController.switchToTab(index: index, byUser: true) }
        let source = currentPaneSplitController?.activePane?.terminalViewController?.sandbox
        let choice = PaneSandboxChoice(sandboxed: true, allowNetwork: open == .offlineSplit ? false : nil, within: source)
        if open == .tab {
            tabController.createNewTab(sandbox: choice, byUser: true)
        } else {
            currentPaneSplitController?.splitPane(direction: .horizontal, sandbox: choice)
        }
    }

    func tabBar(_ tabBar: TabBarView, didRequestFreshSessionForTab index: Int) {
        if refusedRemotely(RemoteWindow.notAvailableText) { return }
        guard let tab = tabs[safe: index] else { return }
        sessionHandoffCoordinator.continueInFreshSession(tab: tab)
    }
}

extension MainWindowController: ActivityBarDelegate {
    func activityBar(_ activityBar: ActivityBarView, didSelectPanel panel: SidebarPanel) {
        showPanel(panel)
    }

    func activityBarDidToggleSidebar(_ activityBar: ActivityBarView) {
        toggleSidebar()
    }

    func activityBar(_ activityBar: ActivityBarView, didSelectExtensionPanel extensionID: String) {
        showExtensionPanel(extensionID)
    }
}

extension MainWindowController: SidebarContainerDelegate {
    /// Not the agent view's: its worker is listed as headless.
    func sidebarContainerTabs(_ container: SidebarContainerView) -> [TabModel] {
        tabs.filter { !$0.isAgentView }
    }

    func sidebarContainerDiffContextLines(_ container: SidebarContainerView) -> Int { diffContextLines }

    func sidebarContainerHeadless(_ container: SidebarContainerView) -> [AgentDashboardViewController.HeadlessEntry] {
        guard let coordinator = automationCoordinator else { return [] }
        let viewing = tabs[safe: activeTabIndex]?.isAgentView == true ? tabController.agentViewPane : nil
        let queueLeads = coordinator.desk.queueLeadOfWorker
        return coordinator.headless.all.map { worker in
            AgentDashboardViewController.HeadlessEntry(
                worker: worker,
                telemetry: coordinator.paneTelemetry[worker.paneID].map {
                    PaneTelemetry(paneID: worker.paneID, usage: $0, costUSD: $0.estimatedCostUSD(rates: telemetryRates))
                },
                viewing: worker.paneID == viewing,
                queueLead: queueLeads[worker.paneID]?.paneID
            )
        }
    }

    func sidebarContainer(_ container: SidebarContainerView, didOpenHeadless paneID: UUID, title: String, keep: Bool) {
        guard let worker = automationCoordinator?.headless[paneID] else { return }
        if keep {
            tabController.keepAsTab(worker, title: title)
        } else {
            tabController.showAgentView(worker, title: title)
        }
    }

    func sidebarContainer(_ container: SidebarContainerView, queueAttentionChanged count: Int) {
        activityBarView.updateQueueBadge(count: count)
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestStackTab title: String, panes: [UUID]) -> Bool {
        let workers = panes.compactMap { automationCoordinator?.headless[$0] }.filter { !$0.ended }
        return tabController.keepStackAsTab(workers, paneIDs: panes, title: title)
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestAgentIn directory: String, argv: [String], title: String) {
        guard createNewTab(workingDirectory: directory, command: argv) else { return }
        tabs[safe: activeTabIndex]?.customTitle = title
        reloadTabBar()
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestQueueTabFor repositoryPath: String) {
        openQueuePage(for: repositoryPath)
    }

    /// A click in a pane's header: a worker's or a lead's pane, or a queue item
    /// in the queue panel (on the full-width page, when the panel shows another repository's).
    func goTo(_ target: PaneTaskTag.Target) {
        switch target {
        case .pane(let id):
            automationRaiseAttention(paneID: id, approvals: false)
        case .queueItem(let id, let root):
            if refusedRemotely(RemoteWindow.notAvailableText) { return }
            openQueueItem(id, root: root)
        }
    }

    private func openQueueItem(_ id: String, root: String) {
        sidebarContainerView.openQueueItem(id, root: root, showPanel: { showPanel(.queue) }, openTab: {
            // A page that's open already keeps its order.
            (showQueuePage() ?? openQueuePage(for: root))?.panel(for: root)
        })
    }

    /// Goes to the window's queue tab; nil when none is open.
    private func showQueuePage() -> QueuePageViewController? {
        for (tabIndex, tab) in tabs.enumerated() {
            for pane in tab.panes where pane.paneType == .queue {
                switchToTab(index: tabIndex)
                automationSplitController(forTab: tab.id)?.focusPane(id: pane.id)
                return pane.queuePage
            }
        }
        return nil
    }

    /// The full-width queue with `repositoryPath` first: the tab that's open, or a new one.
    @discardableResult
    private func openQueuePage(for repositoryPath: String) -> QueuePageViewController? {
        if refusedRemotely(RemoteWindow.notAvailableText) { return nil }
        if let pane = tabs.lazy.flatMap(\.panes).first(where: { $0.paneType == .queue }) {
            pane.currentDirectory = repositoryPath
            pane.queuePage?.open(for: repositoryPath)
            return showQueuePage()
        }
        let pane = PaneFactory.queuePane(repositoryPath: repositoryPath, delegate: sidebarContainerView)
        openSinglePaneTab(pane: pane)
        return pane.queuePage
    }

    func sidebarContainerCloseAgentView(_ container: SidebarContainerView) -> Bool {
        guard tabController.agentView != nil else { return false }
        tabController.closeAgentView(keepFocus: true)
        return true
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestSwitchToTab index: Int) {
        switchToTab(index: index)
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestFocusPane paneID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.panes.contains(where: { $0.id == paneID }) }) else { return }
        let tabID = tabs[index].id
        switchToTab(index: index)
        automationSplitController(forTab: tabID)?.focusPane(id: paneID)
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestConnectCommand command: String) {
        createNewTab()
        // Send once the shell has actually drawn its prompt, rather than racing a
        // fixed 0.8s delay (which dropped the command on a slow shell and dawdled
        // on a fast one).
        let terminal = tabs[safe: activeTabIndex]?.activePane?.terminalViewController
        terminal?.sendOnShellReady(command)
    }

    // MARK: Changes panel worktree actions

    func sidebarContainer(_ container: SidebarContainerView, didRequestOpenWorktree path: String, command: [String]?) {
        if let command {
            createNewTab(workingDirectory: path, command: command)
        } else {
            worktreeFlowController.openWorktree(path: path)
        }
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestRetargetChanges repositoryPath: String) {
        guard let activeTab = tabs[safe: activeTabIndex] else { return }
        let clean = Verify.cleanPath(repositoryPath)
        let open = activeTab.panes.filter { $0.paneType == .uncommittedChanges && $0.uncommittedChangesViewController != nil }
        if open.contains(where: { Verify.cleanPath($0.uncommittedChangesViewController?.repositoryPath ?? "") == clean }) {
            return
        }
        var agentPaneID: UUID?
        for pane in activeTab.panes where pane.paneType == .terminal && pane.agentState != .idle {
            let cwd = pane.resolvedWorkingDirectory()
            if WorktreeFlowController.paneBelongsToWorktree(
                cwd: cwd,
                paneLinkedWorktree: cwd.flatMap { WorkspaceResolver.linkedWorktreeRoot(from: $0) },
                targetWorktree: clean
            ) {
                agentPaneID = pane.id
            }
        }
        for pane in open {
            if pane.uncommittedChangesViewController?.retarget(
                toRepositoryPath: repositoryPath,
                followedPaneID: agentPaneID
            ) == true {
                pane.currentDirectory = repositoryPath
                return
            }
        }
    }

    func sidebarContainer(_ container: SidebarContainerView, didOpenFile url: URL) {
        Log.debug("📂 Sidebar requested to open file: \(url.path)", category: "app")

        if config.editor?.fileOpenMode == "builtin" {
            openFileInEditor(url)
        } else {
            openFileInTerminalEditor(url)
        }
    }

    private func openFileInTerminalEditor(_ url: URL) {
        let editor = ProcessInfo.processInfo.environment["EDITOR"] ?? "nvim"
        // Single quotes keep `$(...)` and backticks in a file name literal.
        // $EDITOR stays unquoted since it may carry arguments.
        let command = "\(editor) \(TerminalDropPaths.quoted(url.path))"
        runCommandInActiveTerminal(command)
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestUncommittedChangesFor repositoryPath: String, focusedFilePath: String?) {
        openUncommittedChangesInNewTab(repositoryPath: repositoryPath, source: .uncommitted, focusedFilePath: focusedFilePath)
    }

    func sidebarContainer(
        _ container: SidebarContainerView,
        didRequestTurnChangesIn repositoryPath: String,
        followingPane paneID: UUID,
        focusedFilePath: String?
    ) {
        openUncommittedChangesInNewTab(
            repositoryPath: repositoryPath,
            source: .uncommitted,
            focusedFilePath: focusedFilePath,
            showingTurnOf: paneID
        )
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestBranchChangesFor repositoryPath: String, defaultBranch: String, focusedFilePath: String?) {
        openUncommittedChangesInNewTab(
            repositoryPath: repositoryPath,
            source: .branch(defaultBranch: defaultBranch),
            focusedFilePath: focusedFilePath
        )
    }

    func sidebarContainer(_ container: SidebarContainerView, didRequestOpenFile filePath: String, atLine line: Int, highlighting searchTerm: String?) {
        let url = URL(fileURLWithPath: filePath)
        openFileInEditor(url, atLine: line, highlighting: searchTerm)
    }

    private func openFileInEditor(_ url: URL) {
        openEditorPane(for: url)
    }

    private func openFileInEditor(_ url: URL, atLine line: Int) {
        openEditorPane(for: url, line: line)
    }

    private func openFileInEditor(_ url: URL, atLine line: Int, highlighting searchTerm: String?) {
        openEditorPane(for: url, line: line, searchTerm: searchTerm)
    }

    private func openEditorPane(for url: URL, line: Int? = nil, searchTerm: String? = nil, byUser: Bool = true) {
        if refusedRemotely() { return }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)

        guard exists && !isDirectory.boolValue else {
            Log.debug("Attempted to open directory or non-existent file: \(url.path)", category: "app")
            return
        }

        guard let currentTab = tabs[safe: activeTabIndex] else { return }

        let editorPane = PaneFactory.editorPane(
            for: url,
            line: line,
            searchTerm: searchTerm,
            agentsForRepository: { [weak self] repositoryPath in
                self?.reviewAgents(repositoryPath: repositoryPath) ?? []
            },
            sendToAgent: { [weak self] paneID, text in
                self?.sendReviewComments(text, toPane: paneID) ?? false
            }
        )
        // The agent view takes no splits: the file opens in a tab of its own.
        if currentTab.isAgentView {
            openSinglePaneTab(pane: editorPane, byUser: byUser)
            return
        }
        currentTab.addPane(editorPane)
        // Add into the existing split tree rather than rebuilding it flat, so a
        // nested layout (e.g. a 2×2 grid) survives opening the editor. addPane
        // activates the new pane, which syncs currentTab.activePaneIndex via the
        // didActivatePane delegate.
        currentPaneSplitController?.addPane(editorPane)

        updateTabBar()
        syncSidebarToActiveTab()
    }

    /// Switches to and focuses the open changes pane for the checkout, or
    /// opens one in a new tab. With `showingTurnOf`, the pane shows that
    /// agent pane's current turn (This turn, following it).
    private func openUncommittedChangesInNewTab(
        repositoryPath: String,
        source: ChangesSource,
        focusedFilePath: String?,
        showingTurnOf agentPaneID: UUID? = nil
    ) {
        if refusedRemotely() { return }
        if let location = changesPaneLocation(repositoryPath: repositoryPath, source: source) {
            let tab = tabs[location.tab]
            let pane = tab.panes[location.pane]
            switchToTab(index: location.tab)
            automationSplitController(forTab: tab.id)?.focusPane(id: pane.id)
            if let agentPaneID {
                pane.uncommittedChangesViewController?.showTurn(following: agentPaneID, focusedFilePath: focusedFilePath)
            } else {
                pane.uncommittedChangesViewController?.reload(focusedFilePath: focusedFilePath)
            }
            return
        }
        guard let agentPaneID else {
            openSinglePaneTab(pane: makeChangesPane(repositoryPath: repositoryPath, source: source, focusedFilePath: focusedFilePath))
            return
        }
        let pane = makeChangesPane(repositoryPath: repositoryPath, source: source, focusedFilePath: nil)
        pane.uncommittedChangesViewController?.showTurn(following: agentPaneID, focusedFilePath: focusedFilePath)
        openSinglePaneTab(pane: pane)
    }

    /// The open changes pane for a checkout and source, in any tab, alone or
    /// inside a split.
    private func changesPaneLocation(repositoryPath: String, source: ChangesSource) -> (tab: Int, pane: Int)? {
        ChangesSource.paneLocation(
            in: tabs.map { tab in
                tab.panes.map { pane in
                    pane.paneType == .uncommittedChanges
                        ? (pane.currentDirectory, pane.uncommittedChangesViewController?.source)
                        : (nil, nil)
                }
            },
            repositoryPath: repositoryPath,
            source: source
        )
    }

    /// A changes pane wired to open files, list and message agents, and ask
    /// an agent pane's state.
    private func makeChangesPane(repositoryPath: String, source: ChangesSource, focusedFilePath: String?) -> PaneModel {
        let pane = PaneFactory.uncommittedChangesPane(
            repositoryPath: repositoryPath,
            source: source,
            focusedFilePath: focusedFilePath,
            onOpenFile: { [weak self] filePath in
                self?.openFileInEditor(URL(fileURLWithPath: filePath))
            },
            agentsForRepository: { [weak self] repositoryPath in
                self?.reviewAgents(repositoryPath: repositoryPath) ?? []
            },
            sendToAgent: { [weak self] paneID, text in
                self?.sendReviewComments(text, toPane: paneID) ?? false
            },
            agentStateForPane: { [weak self] paneID in
                self?.tabs.lazy.flatMap(\.panes).first(where: { $0.id == paneID })?.agentState
            }
        )
        let changesPaneID = pane.id
        pane.uncommittedChangesViewController?.paneIDsInOwnTab = { [weak self] in
            Set(self?.tabs.first(where: { $0.panes.contains(where: { $0.id == changesPaneID }) })?.panes.map(\.id) ?? [])
        }
        pane.uncommittedChangesViewController?.applyConfig(config)
        return pane
    }

    /// After an agent pane finishes a turn: when that turn took a snapshot
    /// and changed files, runs the project's checks (`VerifyModel`; a task
    /// worker's once it has reported) and shows
    /// the turn in a changes pane per `[changes] show_on_agent_done` ("off"
    /// only keeps the pane from opening). The lookup and diff run on the
    /// snapshot queue, after the turn's own snapshot.
    private func showChangesIfTurnChangedFiles(pane: PaneModel, from previous: AgentState, to next: AgentState) {
        guard RemoteWindow.current == nil, next == .done, let cwd = pane.resolvedWorkingDirectory() else { return }
        let paneID = pane.id
        let turnStartedAt = pane.terminalViewController?.turnSnapshotRequestedAt
        // The agent view shows a headless worker, whose turns cortlandd scans.
        let scansRisk = !(tabController.agentViewPane == paneID && automationCoordinator?.daemonScansRisk == true)
        // It began while Cortland was closed, or before the pane was a tab.
        let takenUp = scansRisk ? RiskBaselines.shared.takeUp(paneID: paneID) : nil
        TurnSnapshotService.queue.async { [weak self] in
            let service = TurnSnapshotService.shared
            guard let root = GitService().repositoryRoot(from: cwd) else { return }
            let snapshot = try? TurnSnapshotService.finishedTurnToShow(
                from: previous,
                to: next,
                turnStartedAt: turnStartedAt,
                paneSnapshots: (try? service.list(repositoryRoot: root, paneID: paneID)) ?? [],
                changeCount: { try service.changesSinceSnapshot(commit: $0.commit, repositoryRoot: root).count }
            )
            // The risky change alarm's look at what the turn changed.
            let riskScan = !scansRisk ? nil : takenUp.map { RiskBaselines.shared.scanTurn(root: root, from: $0) }
                ?? snapshot.flatMap { RiskBaselines.shared.scanTurn(paneID: paneID, root: root, snapshot: $0) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let hold = self.automationCoordinator?.desk.holdsChecks(pane: paneID) ?? false
                // The agent view shows a headless worker, whose checks cortlandd runs.
                let checksElsewhere = self.tabController.agentViewPane == paneID
                    && self.automationCoordinator?.daemonRunsHeadlessChecks == true
                if !checksElsewhere && scansRisk { RiskCenter.shared.turnEnded(paneID: paneID, scan: riskScan) }
                guard !checksElsewhere else {
                    if snapshot != nil {
                        self.sidebarContainerView.refreshWorktreesIfVisible()
                        if (self.config.changes ?? ChangesConfig()).showOnAgentDoneSetting != .off {
                            self.showFinishedTurn(agentPaneID: paneID, repositoryPath: root)
                        }
                    }
                    return
                }
                guard snapshot != nil else {
                    if !hold { self.verifyModel.startHeld(pane: paneID) }
                    return
                }
                if hold {
                    self.verifyModel.turnHeld(pane: paneID, root: root)
                } else {
                    self.verifyModel.turnFinished(pane: paneID, root: root)
                }
                self.sidebarContainerView.refreshWorktreesIfVisible()
                if (self.config.changes ?? ChangesConfig()).showOnAgentDoneSetting != .off {
                    self.showFinishedTurn(agentPaneID: paneID, repositoryPath: root)
                }
            }
        }
    }

    // MARK: - Per-project checks

    private func setupVerify() {
        VerifyModel.shared = verifyModel
        verifyModel.environment = VerifyModel.Environment(
            globalTable: { [weak self] in self?.config.verify },
            panes: { [weak self] in self?.verifyPanes() ?? [] },
            sendToAgent: { [weak self] paneID, text in self?.sendReviewComments(text, toPane: paneID) ?? false },
            copyToClipboard: { text in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            },
            openFile: { [weak self] path in self?.openFileInEditor(URL(fileURLWithPath: path)) },
            confine: { [weak self] root, pane in
                self?.verifyConfinement(root: root, pane: pane) ?? .failure(QueueError("the window is closed"))
            }
        )
        // cortlandd may have a headless worker's checks waiting for the answer.
        verifyModel.onTrustAnswered = { [weak self] in self?.automationCoordinator?.notifyDaemonVerifyAnswered() }
        // An answer that couldn't be saved: said where it can't be missed.
        verifyModel.onTrustSaveFailed = { [weak self] _, message in
            guard let window = self?.window else { return }
            let alert = NSAlert()
            alert.messageText = "Couldn't Save Your Answer"
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(verifyChecksChanged), name: .verifyChecksChanged, object: verifyModel
        )
    }

    // MARK: - Pull requests

    private func setupPullRequests() {
        PullRequestModel.shared = pullRequestModel
        pullRequestModel.environment = PullRequestModel.Environment(
            agentPanes: { [weak self] in self?.pullRequestAgentPanes() ?? [] },
            // Where Send failures / review comments to agent goes first.
            focusedPane: { [weak self] in
                guard let self else { return nil }
                return self.tabs[safe: self.activeTabIndex]?.activePane?.id
            },
            sendToAgent: { [weak self] paneID, text in self?.sendReviewComments(text, toPane: paneID) ?? false },
            copyToClipboard: { text in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            },
            openURL: { url in
                if let u = URL(string: url) { NSWorkspace.shared.open(u) }
            }
        )
    }

    /// Every pane as a place a prompt can go, labelled as the review
    /// comments name it.
    private func pullRequestAgentPanes() -> [ChangesComments.AgentPane] {
        verifyPanes().map {
            ChangesComments.AgentPane(
                id: $0.id, label: $0.label, directory: $0.directory,
                runsAgent: $0.runsAgent, worktree: $0.worktree
            )
        }
    }

    /// Every terminal pane, for the checks: where it is, whether an agent
    /// runs there, and how failures sent to it name it.
    private func verifyPanes() -> [VerifyModel.PaneInfo] {
        tabs.flatMap { tab in
            tab.panes.enumerated().compactMap { index, pane -> VerifyModel.PaneInfo? in
                guard pane.paneType == .terminal else { return nil }
                let name = automationCoordinator?.paneTelemetry[pane.id]?.model.map(TelemetryFormat.shortModel) ?? "Agent"
                let place = tab.panes.count > 1 ? "\(tab.title) · pane \(index + 1)" : tab.title
                let dir = pane.resolvedWorkingDirectory() ?? pane.currentDirectory
                return VerifyModel.PaneInfo(
                    id: pane.id,
                    directory: dir,
                    runsAgent: pane.agentState != .idle && pane.terminalViewController.map { !$0.isAskingWithoutHook } == true,
                    label: "\(name) · \(place)",
                    worktree: WorkspaceResolver.linkedWorktreeRoot(from: dir)
                )
            }
        }
    }

    /// The sandbox the checks of `root` run in: a tab's, or a headless worker's.
    private func verifyConfinement(root: String, pane: UUID?) -> Result<Verify.Confinement?, QueueError> {
        var sandboxed = tabs.flatMap(\.panes).compactMap { pane in
            pane.terminalViewController?.sandbox.map {
                Verify.ConfinedPane(id: pane.id.uuidString, directory: pane.resolvedWorkingDirectory() ?? pane.currentDirectory,
                                    sandbox: $0)
            }
        }
        let headless = automationCoordinator?.headless.all ?? []
        sandboxed += headless.compactMap { worker in
            worker.sandbox.map { Verify.ConfinedPane(id: worker.paneID.uuidString, directory: worker.cwd, sandbox: $0) }
        }
        let own = pane.flatMap { id in
            TerminalViewController.sandboxes[id] ?? headless.first { $0.paneID == id }?.sandbox
        }
        return Verify.Confinement.of(
            root: root, own: own, panes: sandboxed, config: config.sandbox ?? SandboxConfig(),
            home: NSHomeDirectory(), controlSocketPath: TerminalViewController.socketPath,
            daemonSocketPath: DaemonPty.launcher?.socketPath ?? "")
    }

    /// Where the checks look for a pane's checkout: a sandboxed one's own
    /// workspace, since where it says it is may be anywhere.
    private func verifyDirectory(_ pane: PaneModel) -> String? {
        pane.terminalViewController?.sandbox.map(\.root) ?? pane.resolvedWorkingDirectory()
    }

    /// Shows the question about a fetched verify.toml, one at a time, and
    /// keeps the one that's up current.
    @objc private func verifyChecksChanged() {
        let wanted = verifyModel.prompt
        if let dialog = verifyDialog {
            guard dialog.prompt != wanted else { return }
            // Answered elsewhere, or the file changed: close it unanswered
            // and show what's wanted now.
            verifyDialog = nil
            dialog.close()
        }
        guard let wanted, let window else { return }
        let dialog = VerifyTrustDialog(prompt: wanted)
        verifyDialog = dialog
        dialog.present(on: window) { [weak self] answer in
            guard let self, self.verifyDialog === dialog else { return }
            self.verifyDialog = nil
            switch answer {
            case .allowAlways: self.verifyModel.allowAlways(wanted.root, hash: wanted.hash)
            case .allowOnce: self.verifyModel.allowOnce(wanted.root, hash: wanted.hash)
            case .deny: self.verifyModel.deny(wanted.root, hash: wanted.hash)
            case .notNow: self.verifyModel.dismiss(wanted.root)
            case .openFile:
                self.verifyModel.dismiss(wanted.root)
                self.openFileInEditor(URL(fileURLWithPath: wanted.file))
            }
        }
    }

    /// Never changes keyboard focus or the selected tab.
    private func showFinishedTurn(agentPaneID: UUID, repositoryPath: String) {
        guard let agentTabIndex = tabs.firstIndex(where: { $0.panes.contains(where: { $0.id == agentPaneID }) }) else { return }
        let agentTab = tabs[agentTabIndex]
        let existing = ChangesSource.finishedTurnPaneLocation(
            in: tabs.map { tab in
                tab.panes.map { pane in
                    pane.paneType == .uncommittedChanges
                        ? (pane.currentDirectory, pane.uncommittedChangesViewController?.source, pane.uncommittedChangesViewController?.followedPaneID)
                        : (nil, nil, nil)
                }
            },
            agentTab: agentTabIndex,
            agentPaneID: agentPaneID,
            repositoryPath: repositoryPath
        )
        let placement = ChangesShowOnAgentDone.placement(
            (config.changes ?? ChangesConfig()).showOnAgentDoneSetting,
            hasOpenPane: existing != nil,
            panesInAgentTab: agentTab.panes.count
        )
        switch placement {
        case .none:
            return
        case .reuse:
            guard let existing else { return }
            tabs[existing.tab].panes[existing.pane].uncommittedChangesViewController?.showTurn(following: agentPaneID)
        case .split:
            let pane = makeChangesPane(repositoryPath: repositoryPath, source: .uncommitted, focusedFilePath: nil)
            pane.uncommittedChangesViewController?.showTurn(following: agentPaneID)
            if automationSplitController(forTab: agentTab.id)?.splitPane(
                direction: .horizontal,
                targetPaneID: agentPaneID,
                focus: false,
                pane: pane
            ) == nil {
                openFinishedTurnInBackgroundTab(agentPaneID: agentPaneID, repositoryPath: repositoryPath)
            }
        case .tab:
            openFinishedTurnInBackgroundTab(agentPaneID: agentPaneID, repositoryPath: repositoryPath)
        }
    }

    private func openFinishedTurnInBackgroundTab(agentPaneID: UUID, repositoryPath: String) {
        let pane = makeChangesPane(repositoryPath: repositoryPath, source: .uncommitted, focusedFilePath: nil)
        pane.uncommittedChangesViewController?.showTurn(following: agentPaneID)
        openSinglePaneTab(pane: pane, activate: false)
    }

    /// Terminal panes running an agent (the `agent_list` notion) whose
    /// working directory is in the repository, for the changes pane's
    /// review comments. Labelled by model and tab, plus the pane's
    /// position when the tab is split.
    private func reviewAgents(repositoryPath: String) -> [ChangesComments.Agent] {
        let panes = tabs.flatMap { tab in
            tab.panes.enumerated().map { index, pane in
                let name = automationCoordinator?.paneTelemetry[pane.id]?.model.map(TelemetryFormat.shortModel) ?? "Agent"
                let place = tab.panes.count > 1 ? "\(tab.title) · pane \(index + 1)" : tab.title
                let dir = pane.resolvedWorkingDirectory()
                return ChangesComments.AgentPane(
                    id: pane.id,
                    label: "\(name) · \(place)",
                    directory: dir,
                    runsAgent: pane.paneType == .terminal && pane.agentState != .idle
                        && pane.terminalViewController.map { !$0.isAskingWithoutHook } == true,
                    worktree: dir.flatMap { WorkspaceResolver.linkedWorktreeRoot(from: $0) }
                )
            }
        }
        return ChangesComments.candidates(panes, repositoryPath: repositoryPath)
    }

    /// Delivers review comments to an agent pane without switching to it.
    private func sendReviewComments(_ text: String, toPane paneID: UUID) -> Bool {
        guard let terminal = tabs.lazy.flatMap(\.panes).first(where: { $0.id == paneID })?.terminalViewController else { return false }
        terminal.submit(pasting: text)
        return true
    }

    private func openSinglePaneTab(pane: PaneModel, activate: Bool = true, byUser: Bool = true) {
        let tab = TabModel()
        tab.panes = [pane]
        tab.activePaneIndex = 0
        tab.updateTitleFromActivePane()

        tabController.installTab(tab, activate: activate, byUser: byUser)
        if activate { syncSidebarToActiveTab() }
    }

    func showQuickOpen() {
        if refusedRemotely() { return }
        guard let window = window else { return }

        // Get current working directory from active terminal
        let currentWorkingDirectory: String
        if let activeTab = tabs[safe: activeTabIndex],
           let terminalPane = activeTab.panes.first(where: { $0.terminalViewController != nil }),
           let terminalVC = terminalPane.terminalViewController {
            currentWorkingDirectory = terminalVC.getCurrentWorkingDirectory()
        } else {
            currentWorkingDirectory = FileManager.default.currentDirectoryPath
        }

        // Create or reuse quick open panel
        if quickOpenPanel == nil {
            quickOpenPanel = QuickOpenPanel()
            quickOpenPanel?.quickOpenDelegate = self
        }

        quickOpenPanel?.show(relativeTo: window, workingDirectory: currentWorkingDirectory)
    }

    func showSessions() {
        if refusedRemotely(RemoteWindow.notAvailableText) { return }
        guard let window = window else { return }

        // Create or reuse the Session Recall panel.
        if sessionsPanel == nil {
            sessionsPanel = SessionsPanel()
            sessionsPanel?.sessionsDelegate = self
        }

        sessionsPanel?.show(relativeTo: window)
    }

    /// Opens Preferences on one tab ("agents", "about", …).
    func showPreferences(tab: String) {
        UserDefaults.standard.set(tab, forKey: PreferencesWindowController.selectedTabDefaultsKey)
        if let existing = preferencesWindowController, existing.window?.isVisible == true {
            existing.select(tab: tab)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        showPreferences()
    }

    /// First-run setup, opened again on request or shown on first launch.
    /// One window at a time; `[onboarding] done` is set when it closes.
    func showOnboarding() {
        if refusedRemotely(RemoteWindow.notAvailableText) { return }
        if let existing = onboardingWindowController, existing.window?.isVisible == true {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = OnboardingWindowController(mainWindowController: self)
        controller.onDismiss = { [weak self] _ in
            OnboardingState.setDone(true)
            self?.onboardingWindowController = nil
        }
        onboardingWindowController = controller
        controller.present()
    }

    func showPreferences() {
        // Reuse only a still-open window. The controller snapshots the config it
        // was built with, so once it has closed (or config reloaded from disk),
        // rebuild it from the current `config` rather than reopening a stale one.
        if let existing = preferencesWindowController, existing.window?.isVisible == true {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }

        let controller = PreferencesWindowController(config: config, mainWindowController: self)
        preferencesWindowController = controller
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// Opens config.toml as the Linux app does: in the built-in editor when
    /// that's how files open, else in a new tab running $EDITOR. Never typed
    /// into the active pane, which may be an agent's prompt.
    func openConfigFile() {
        if refusedRemotely(RemoteWindow.notAvailableText) { return }
        window?.makeKeyAndOrderFront(nil)
        let url = URL(fileURLWithPath: ("~/.config/cortland/config.toml" as NSString).expandingTildeInPath)
        if config.editor?.fileOpenMode == "builtin" {
            openEditorPane(for: url)
            return
        }
        // The tab's shell has the person's $EDITOR, which the app may not; the path rides as $0.
        createNewTab(workingDirectory: url.deletingLastPathComponent().path,
                     command: ["/bin/sh", "-c", "exec ${EDITOR:-nvim} \"$0\"", url.path])
    }

    func closeCurrentTab() {
        tabController.closeCurrentTab()
    }

    func saveCurrentFile() {
        guard let activeTab = tabs[safe: activeTabIndex] else { return }

        let editorPane =
            activeTab.panes.first { $0.editorViewController?.isEditorFocused == true } ??
            activeTab.activePane.flatMap { $0.paneType == .editor ? $0 : nil } ??
            currentPaneSplitController?.activePane.flatMap { $0.paneType == .editor ? $0 : nil }

        guard let pane = editorPane,
              let editor = pane.editorViewController else {
            Log.debug("💾 No active editor pane to save", category: "app")
            return
        }

        if editor.saveFile() {
            pane.updateTitleForEditor(fileName: editor.fileName)
            activeTab.isDirty = activeTab.panes.contains { $0.editorViewController?.isModified == true }
            activeTab.updateTitleFromActivePane()
            updateTabBar()
        }
    }

    func refreshFileTree() {
        sidebarContainerView.refreshFileTree()
    }

    func toggleMarkdownReadMode() {
        guard let activeTab = tabs[safe: activeTabIndex] else { return }
        let editorPane =
            activeTab.panes.first { $0.editorViewController?.isEditorFocused == true } ??
            activeTab.activePane.flatMap { $0.paneType == .editor ? $0 : nil } ??
            currentPaneSplitController?.activePane.flatMap { $0.paneType == .editor ? $0 : nil }
        editorPane?.editorViewController?.toggleReadMode()
    }

    func formatCurrentDocument() {
        guard let activeTab = tabs[safe: activeTabIndex] else { return }
        let editorPane =
            activeTab.panes.first { $0.editorViewController?.isEditorFocused == true } ??
            activeTab.activePane.flatMap { $0.paneType == .editor ? $0 : nil } ??
            currentPaneSplitController?.activePane.flatMap { $0.paneType == .editor ? $0 : nil }
        editorPane?.editorViewController?.formatDocument()
    }

    /// The editor pane Send Selection to Agent acts on, found the way Format
    /// Document finds its pane.
    private var selectionEditorPane: PaneModel? {
        guard let activeTab = tabs[safe: activeTabIndex] else { return nil }
        return activeTab.panes.first { $0.editorViewController?.isEditorFocused == true } ??
            activeTab.activePane.flatMap { $0.paneType == .editor ? $0 : nil } ??
            currentPaneSplitController?.activePane.flatMap { $0.paneType == .editor ? $0 : nil }
    }

    var canSendEditorSelection: Bool {
        selectionEditorPane?.editorViewController?.canSendSelectionToAgent == true
    }

    func sendEditorSelectionToAgent() {
        selectionEditorPane?.editorViewController?.sendSelectionToAgent()
    }

    /// Sends the command to the active tab's first terminal pane and returns
    /// that pane, so callers can track which pane ran the command.
    @discardableResult
    private func runCommandInActiveTerminal(_ command: String) -> PaneModel? {
        guard let activeTab = tabs[safe: activeTabIndex],
              let terminalPane = activeTab.panes.first(where: { $0.terminalViewController != nil }),
              let terminalVC = terminalPane.terminalViewController else {
            Log.error("❌ No terminal pane found in active tab!", category: "app")
            return nil
        }

        terminalVC.send(text: command + "\n")
        return terminalPane
    }

    private func setupIPC() {
        automationCoordinator = AutomationCoordinator(host: self)
        IPCServer.shared.delegate = automationCoordinator
        // Proof cards read the tasks and the panes' proofs, and give the agent Send it back.
        ProofCenter.shared.environment.tasks = { [weak self] in Array(self?.automationCoordinator?.desk.tasks.values ?? [:].values) }
        ProofCenter.shared.environment.paneProofs = { [weak self] in self?.automationCoordinator?.paneProofs ?? [:] }
        ProofCenter.shared.environment.sendToAgent = { [weak self] paneID, text in
            self?.sendReviewComments(text, toPane: paneID) ?? false
        }
        if let remote = RemoteWindow.current { return follow(remote) }
        automationCoordinator.setSessionTitles(config.sessionTitles ?? SessionTitlesConfig())

        if let launcher = DaemonPty.launcher {
            if attachDaemonControl(launcher) { return }
        }
        IPCServer.shared.start()
    }

    /// The window's control channel to cortlandd. False when it isn't there.
    private func attachDaemonControl(_ launcher: DaemonLauncher) -> Bool {
        let client = DaemonControlClient()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        guard client.attach(
            launcher: launcher,
            controlSocketPath: launcher.controlSocketPath,
            configPath: launcher.configPath,
            sessionAutoApprove: sessionAutoApproveEdits,
            windowEnv: TerminalViewController.defaultBaseEnvironment(),
            termProgramVersion: version,
            approvalModeFilePath: AgentApprovalState.modeFileURL.path,
            shimDirectoryPath: ShellIntegration.shimDirectoryURL.path,
            timeout: 2.0
        ) else {
            Log.info("DaemonControlClient fallback to in-process IPCServer: \(client.lastError ?? "unavailable")", category: "ipc")
            return false
        }
        automationCoordinator.attachDaemonControlClient(client) { [weak self, weak client] in
            if client?.daemonUpgrading == true {
                self?.reattachDaemonControl(launcher, until: Date() + 5)
            } else {
                IPCServer.shared.start()
            }
        }
        return true
    }

    /// A newer cortlandd took over (`--takeover`) and the old one closed the
    /// channel: the new one answers a moment later, so attach to it. Only with
    /// no daemon back in 5 s does the window serve the control socket itself.
    private func reattachDaemonControl(_ launcher: DaemonLauncher, until deadline: Date, delay: TimeInterval = 0.05) {
        // Never starts a daemon: the one taking over is about to answer.
        if DaemonSocket.isControlSocketAlive(launcher.socketPath), attachDaemonControl(launcher) { return }
        guard Date() < deadline else {
            Log.info("cortlandd did not come back; serving the control socket in-process", category: "ipc")
            IPCServer.shared.start()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.reattachDaemonControl(launcher, until: deadline, delay: min(delay * 2, 0.5))
        }
    }

    // MARK: - A remote window

    /// Says that this isn't there in a remote window. False in a local one.
    private func refusedRemotely(_ text: String? = nil) -> Bool {
        guard let remote = RemoteWindow.current else { return false }
        let tab = tabs[safe: activeTabIndex]
        (tab?.activePane?.terminalViewController ?? tab?.panes.lazy.compactMap(\.terminalViewController).first)?
            .setNotice(text ?? remote.filesText)
        return true
    }

    /// The host's name at the left of the tabs, what covers the panes until it
    /// has answered, and the banner for when it's away.
    private func setupRemoteViews(_ remote: RemoteWindow) {
        guard let contentView = window?.contentView else { return }
        let pill = RemoteHostPill(name: remote.name)
        let windowsPill = RemoteWindowsPill()
        let pills = NSStackView(views: [pill, windowsPill])
        pills.spacing = 6
        pills.translatesAutoresizingMaskIntoConstraints = false
        let failure = RemoteFailureView()
        let banner = RemoteDisconnectedBanner()
        pill.onReconnect = { [weak remote] in remote?.reconnectNow() }
        pill.onRemove = { [weak remote] in remote?.askToRemove() }
        banner.onReconnect = { [weak remote] in remote?.reconnectNow() }
        banner.onTakeBack = { [weak remote] in remote?.takeOver() }
        banner.onClose = { [weak self] in self?.window?.performClose(nil) }
        failure.onTakeOver = { [weak remote] in remote?.takeOver() }
        failure.onAlongside = { [weak remote] in remote?.attachAlongside() }
        failure.onInstall = { [weak remote] in remote?.install(always: $0) }
        failure.onSkipUpdate = { [weak remote] in remote?.connectWithoutUpdate() }
        failure.onRetry = { [weak remote] in remote?.connect() }
        failure.onClose = { [weak self] in self?.window?.performClose(nil) }
        contentView.addSubview(pills)
        contentView.addSubview(failure)
        contentView.addSubview(banner)
        NSLayoutConstraint.activate([
            pills.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 10),
            pills.centerYAnchor.constraint(equalTo: tabBarView.centerYAnchor),
            tabBarView.leadingAnchor.constraint(greaterThanOrEqualTo: pills.trailingAnchor, constant: 8),
            failure.topAnchor.constraint(equalTo: mainContentView.topAnchor),
            failure.leadingAnchor.constraint(equalTo: mainContentView.leadingAnchor),
            failure.trailingAnchor.constraint(equalTo: mainContentView.trailingAnchor),
            failure.bottomAnchor.constraint(equalTo: mainContentView.bottomAnchor),
            banner.topAnchor.constraint(equalTo: tabBarView.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])
        (remotePill, remoteWindowsPill, remoteFailureView, remoteBanner) = (pill, windowsPill, failure, banner)
        NotificationCenter.default.addObserver(self, selector: #selector(otherWindowsChanged), name: .otherWindowsChanged, object: nil)
        activityBarView.selectPanel(.agents)
        showRemoteState(remote)
    }

    @objc private func otherWindowsChanged() {
        if let remote = RemoteWindow.current { remoteWindowsPill?.show(remote.others) }
    }

    private func showRemoteState(_ remote: RemoteWindow) {
        remotePill?.show(remote.state, canRemove: remote.canRemove)
        remoteFailureView?.show(remote.state, host: remote)
        remoteBanner?.show(remote.state, host: remote)
        guard case .failed = remote.state else { return }
        window?.makeFirstResponder(remoteFailureView?.retry.isHidden == false ? remoteFailureView?.retry : nil)
    }

    private func follow(_ remote: RemoteWindow) {
        remote.attachRequest = { [weak self] in
            RemoteWindow.attachRequest(sessionAutoApprove: self?.sessionAutoApproveEdits ?? false)
        }
        remote.onStateChange = { [weak self, weak remote] in
            if let remote { self?.showRemoteState(remote) }
        }
        remote.drive(tabController, automationCoordinator) { [weak self] in self?.showHostNotices() }
        remote.onNotice = { [weak self, weak remote] text in
            self?.hostNotices.append(text)
            if remote?.isConnected == true { self?.showHostNotices() }
        }
        remote.onAskToRemove = { [weak self, weak remote] sessions, answer in
            guard let window = self?.window, let remote else { return answer(false) }
            Self.removalAlert(for: remote, sessions: sessions).beginSheetModal(for: window) { answer($0 == .alertSecondButtonReturn) }
        }
        remote.onRemoveFailed = { [weak self, weak remote] reason in
            guard let window = self?.window, let remote else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn't remove cortlandd from \(remote.name)."
            alert.informativeText = reason
            alert.beginSheetModal(for: window)
        }
        remote.onRemoved = { [weak self] in self?.window?.close() }
        remote.connect()
    }

    /// Cancel goes first, so that Return doesn't remove. Internal for unit tests.
    static func removalAlert(for remote: RemoteWindow, sessions: Int?) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = remote.removalTitle
        alert.informativeText = remote.removalText(sessions: sessions)
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        return alert
    }

    private func showHostNotices() {
        guard !hostNotices.isEmpty,
              let terminal = tabs[safe: activeTabIndex]?.panes.lazy.compactMap(\.terminalViewController).first else { return }
        terminal.setNotice(hostNotices.joined(separator: "\n"))
        hostNotices = []
    }

    /// Another launch for this host: come forward, with a new tab.
    func raiseRemoteWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        createNewTab()
    }

    func detachDaemonControlClient() {
        automationCoordinator?.detachDaemonControlClient()
    }
}

// MARK: - QuickOpenPanelDelegate
extension MainWindowController: QuickOpenPanelDelegate {
    func quickOpenPanel(_ panel: QuickOpenPanel, didSelectFile filePath: String) {
        let url = URL(fileURLWithPath: filePath)
        openFileInEditor(url)
    }
}

// MARK: - SessionsPanelDelegate
extension MainWindowController: SessionsPanelDelegate {
    func sessionsPanel(_ panel: SessionsPanel, didSelect record: SessionRecord) {
        // Still running here or headless: go to it rather than start a second copy.
        switch automationCoordinator?.runningSession(forLog: record.logPath) {
        case .pane(let paneID)?:
            if let index = tabs.firstIndex(where: { $0.panes.contains { $0.id == paneID } }) {
                let tabID = tabs[index].id
                switchToTab(index: index)
                automationSplitController(forTab: tabID)?.focusPane(id: paneID)
                return
            }
        case .headless(let paneID)?:
            if let worker = automationCoordinator?.headless[paneID] {
                tabController.showAgentView(worker, title: worker.name.isEmpty ? record.displayTitle : worker.name)
                return
            }
        case nil:
            break
        }
        // Resume in a NEW tab: the cwd goes via workingDirectory (not a `cd`),
        // and the resume ARGV via command: so the app's existing claude/codex
        // approval-flag injection applies. A nil cwd falls back to the active
        // pane's directory.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let why = record.whyNotResumable(sandbox: config.sandbox, home: home) {
            let alert = NSAlert()
            alert.messageText = "Can’t resume this session here yet"
            alert.informativeText = why
            alert.runModal()
            return
        }
        guard record.agent == .claude else {
            createNewTab(workingDirectory: record.cwd, command: record.resumeArgv)
            return
        }
        let sandbox = config.sandbox
        Task { [weak self] in
            let command = await record.claudeLaunchArgv(sandbox: sandbox)
            self?.createNewTab(workingDirectory: record.cwd, command: command)
        }
    }
}

extension MainWindowController {
    override func keyDown(with event: NSEvent) {
        if handleKeyDown(event) {
            return
        }

        super.keyDown(with: event)
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // When the GUI file editor has focus, let it own a few shortcuts that
        // otherwise route to panes/terminal: ⌘F (find bar), ⌘] / ⌘[ (indent /
        // outdent), ⇧⌘G (find previous, otherwise the Changes panel). The terminal
        // and nvim are not CodeTextViews, so they keep the default pane behavior.
        if window?.firstResponder is CodeTextView {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command,
               event.keyCode == 3 || event.keyCode == 30 || event.keyCode == 33 {
                return false
            }
            if flags == [.command, .shift], event.keyCode == 5 {
                return false
            }
        }

        guard let command = keyboardCommandRouter.command(for: event, tabCount: tabs.count) else {
            return false
        }

        // With the arcade disabled (the default), ⌃` falls through to the
        // terminal rather than being swallowed by a no-op command.
        if command == .toggleArcade && !isArcadeEnabled {
            return false
        }

        // ⌃⇧Q only while the queue is on; else it's the pane's keystroke.
        if command == .showPanel(.queue) && !config.queueEnabled {
            return false
        }

        // ⇧⌥F belongs to the file editor; anywhere else it is a keystroke for
        // the terminal.
        if command == .formatDocument && !(window?.firstResponder is CodeTextView) {
            return false
        }

        // ⌘L likewise: only while the file editor (in edit mode) has focus.
        if command == .sendSelectionToAgent && !(window?.firstResponder is CodeTextView) {
            return false
        }

        // With no edit waiting, the keystroke goes on to the pane.
        if case .resolveOldestEdit = command, ApprovalQueue.shared.pending.isEmpty {
            return false
        }

        // Cmd+V only intercepts when the pasteboard holds an image;
        // otherwise fall through to normal paste.
        if command == .pasteIntoTerminal {
            return pastePictureIfPossible()
        }

        paletteCommandRegistry.perform(command)
        return true
    }

    /// Keeps the keyboard toggle and the preferences setting in sync. Persists
    /// through a fresh load rather than this window's snapshot so the
    /// save can't revert external edits made since the last
    /// ConfigWatcher reload (same read-modify-write as Preferences'
    /// mutateConfig). When the on-disk file is broken, the toggle still
    /// applies to this window but save() refuses, so the user's file isn't
    /// clobbered with defaults.
    func toggleHiddenFiles() {
        if refusedRemotely() { return }
        var fresh = Config.load()
        if fresh.loadDidFail {
            fresh = config
            fresh.loadDidFail = true
        }
        if fresh.editor == nil {
            fresh.editor = EditorConfig()
        }
        let show = !(fresh.editor?.showHiddenFiles ?? false)
        fresh.editor?.showHiddenFiles = show
        sidebarContainerView.setShowHiddenFiles(show)
        config = fresh
        fresh.save()
    }

    /// Pastes a picture on the clipboard into the focused terminal. Returns
    /// true when handled.
    private func pastePictureIfPossible() -> Bool {
        // Only intercept when keyboard focus is really on the terminal;
        // otherwise Cmd+V belongs to the editor/find bar/sidebar field.
        guard let terminal = tabs[safe: activeTabIndex]?.activePane?.terminalViewController,
              terminal.isTerminalFocused else {
            return false
        }
        return terminal.pastePicture(from: .general)
    }

    /// Cmd+Shift+J: focuses the next pane wanting attention, in this tab or
    /// another: needs input, then a failed command, then finished, then
    /// working, never the current pane. Ordering lives in `AttentionOrder`.
    private func jumpToNextAttentionPane() {
        let lists = AttentionOrder.Lists(tabs.flatMap(\.panes))
        guard let next = AttentionOrder.next(
            ids: lists.ids, states: lists.states, failed: lists.failed,
            from: tabs[safe: activeTabIndex]?.activePane?.id, fromBar: false) else { return }
        sidebarContainer(sidebarContainerView, didRequestFocusPane: next)
    }

    func cycleTabs(forward: Bool) {
        guard tabs.count > 1 else { return }

        if forward {
            // Next tab
            let nextIndex = (activeTabIndex + 1) % tabs.count
            switchToTab(index: nextIndex)
        } else {
            // Previous tab
            let prevIndex = (activeTabIndex - 1 + tabs.count) % tabs.count
            switchToTab(index: prevIndex)
        }
    }

    func closeCurrentPane() {
        guard let tab = tabs[safe: activeTabIndex] else { return }
        // The agent view detaches; its worker runs on, headless.
        if tab.isAgentView {
            tabController.closeAgentView()
            return
        }

        if tab.panes.count > 1 {
            guard let pane = currentPaneSplitController?.activePane,
                  confirmKeyboardClose(target: "pane", panes: [pane]) else { return }
            currentPaneSplitController?.closeActivePane()
        } else if config.behavior.confirmClose {
            // ⇧⌘W on a tab's only pane falls through to closing the whole
            // window. One alert covers everything the window holds; close()
            // skips windowShouldClose so the busy-agent veto can't ask twice.
            guard confirmKeyboardClose(target: "window", panes: closingPanes) else { return }
            window?.close()
        } else {
            window?.performClose(nil)
        }
    }

    /// `[queue] enabled`: the rail's Queue icon, its badge and the panel follow it.
    func applyQueueEnabled() {
        guard sidebarContainerView != nil else { return }
        let changed = activityBarView?.queueEnabled != config.queueEnabled
        activityBarView?.queueEnabled = config.queueEnabled
        sidebarContainerView.setQueueEnabled(config.queueEnabled)
        if !config.queueEnabled { activityBarView?.selectPanel(sidebarContainerView.currentPanel) }
        // First-run setup offers the queue only while it's on.
        if changed { onboardingWindowController?.render() }
    }

    func toggleSidebar() {
        sidebarContainerView.toggleVisibility()
        updateSidebarLayout()
    }

    func togglePanel(_ panel: SidebarPanel) {
        if sidebarContainerView.visible && sidebarContainerView.currentExtensionPanelID == nil
            && sidebarContainerView.currentPanel == panel {
            sidebarContainerView.setVisible(false)
            updateSidebarLayout()
        } else {
            showPanel(panel)
        }
    }

    func showPanel(_ panel: SidebarPanel) {
        sidebarContainerView.showPanel(panel)
        activityBarView.selectPanel(panel)

        if sidebarContainerView.isHidden {
            sidebarContainerView.setVisible(true)
            updateSidebarLayout()
        }

        // Re-push the active pane's directory so a freshly opened panel
        // reflects the current terminal, not whatever it last saw.
        syncSidebarToActiveTab()
    }

    func showExtensionPanel(_ extensionID: String) {
        sidebarContainerView.showExtensionPanel(extensionID)
        activityBarView.selectExtensionPanel(extensionID)

        if sidebarContainerView.isHidden {
            sidebarContainerView.setVisible(true)
            updateSidebarLayout()
        }
    }

    /// Mirrors the enabled extensions' panels into the activity bar and sidebar.
    @objc private func extensionsDidChange() {
        let panels = InstalledExtension.panelExtensions(ExtensionRegistry.shared.extensions)
        activityBarView.setExtensionPanels(panels)
        sidebarContainerView.setExtensionPanels(panels)
        extensionPaletteCommands = ExtensionPaletteCommand.commands(for: ExtensionRegistry.shared.extensions)
    }

    func showKeyboardShortcuts() {
        if keyboardShortcutsPanel == nil {
            keyboardShortcutsPanel = KeyboardShortcutsPanel(
                contentRect: .zero,
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
        }
        keyboardShortcutsPanel?.makeKeyAndOrderFront(nil)
    }

    private func updateSidebarLayout() {
        sidebarWidthConstraint.constant = sidebarContainerView.visible ? sidebarPreferredWidth : 0
        sidebarResizeHandle.isHidden = !sidebarContainerView.visible
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    private func resizeSidebar(by delta: CGFloat) {
        guard sidebarContainerView.visible, let contentWidth = window?.contentView?.bounds.width else { return }

        let maximumWidth = max(180, min(600, contentWidth - 48 - 240))
        sidebarPreferredWidth = min(maximumWidth, max(180, sidebarPreferredWidth + delta))
        sidebarWidthConstraint.constant = sidebarPreferredWidth
        UserDefaults.standard.set(Double(sidebarPreferredWidth), forKey: Self.sidebarWidthDefaultsKey)
        window?.contentView?.layoutSubtreeIfNeeded()
    }

}

private final class SidebarResizeHandle: NSView {
    var onDrag: ((CGFloat) -> Void)?

    // The main window is movable by background, and a transparent view opts
    // into that by default — a drag here must only resize the sidebar, never
    // also drag the window along.
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        NSCursor.resizeLeftRight.push()
    }

    override func mouseDragged(with event: NSEvent) {
        onDrag?(event.deltaX)
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.pop()
    }
}

// MARK: - NSWindowDelegate
extension MainWindowController: NSWindowDelegate {
    /// Veto a close-button close while agents are working or an editor holds
    /// unsaved edits, so the window (and its PTYs) aren't torn down without a
    /// heads-up. ⌘Q is guarded separately in AppDelegate.applicationShouldTerminate.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmCloseWithUnsavedWork()
    }
}

// MARK: - TabHost
extension MainWindowController: TabHost {
    var tabContentView: NSView { mainContentView }
    var tabConfig: Config { config }

    func reloadTabBar() {
        updateTabBar()
    }

    func updateSidebarDirectory(_ path: String) {
        sidebarContainerView.updateFileTree(path: path)
    }

    func didKeepHeadlessWorker(_ paneID: UUID) {
        automationCoordinator?.headlessWorkerKept(paneID)
    }

    func agentViewDidChange() {
        NotificationCenter.default.post(name: .headlessWorkersChanged, object: nil)
    }

    func didRestoreEditor(_ editor: EditorViewController) {
        editor.agentsForRepository = { [weak self] repositoryPath in
            self?.reviewAgents(repositoryPath: repositoryPath) ?? []
        }
        editor.sendToAgent = { [weak self] paneID, text in
            self?.sendReviewComments(text, toPane: paneID) ?? false
        }
    }
    // syncSidebarToActiveTab() and refreshAgentsBadge() are defined on the
    // class above and satisfy the rest of TabHost.
}

// MARK: - AutomationHost
extension MainWindowController: AutomationHost {
    /// Not the agent view's: its pane only shows a headless worker for now.
    var automationTabs: [TabModel] { tabs.filter { !$0.isAgentView } }
    var activeAutomationTabID: UUID? { tabs[safe: activeTabIndex]?.id }
    var automationWindow: NSWindow? { window }

    /// Effective auto-approve: the session toggle OR the config mode.
    var shouldAutoApproveEdits: Bool {
        if let remote = RemoteWindow.current {
            return sessionAutoApproveEdits || ApprovalMode(configValue: remote.approvalMode ?? "ask") != .ask
        }
        return sessionAutoApproveEdits || (config.approval?.autoApprove ?? false)
    }

    /// The active approval config (defaults when the section is absent), used
    /// for the auto_allow / always_ask glob rules.
    var approvalConfig: ApprovalConfig {
        config.approval ?? ApprovalConfig()
    }

    /// Effective telemetry rate card: `[telemetry]` overrides merged over the
    /// built-in defaults.
    var telemetryRates: [String: TelemetryRate] {
        config.telemetry?.resolvedRates() ?? TelemetryRates.defaults
    }

    var diffContextLines: Int { config.diff.contextLines }

    func approvedSandboxWorkspace(forPane paneID: UUID?) -> String? {
        guard let paneID, config.sandbox?.autoApprove ?? true else { return nil }
        return tabs.lazy.flatMap(\.panes).first { $0.id == paneID }?.terminalViewController?.sandbox?.workspace
    }

    /// Working directory of the pane with `paneID`, searched across all tabs, or
    /// nil when it can't be found. Feeds worktree-scoped auto-approve.
    func workingDirectory(forPane paneID: UUID?) -> String? {
        guard let paneID else { return nil }
        for tab in tabs {
            if let pane = tab.panes.first(where: { $0.id == paneID }) {
                return pane.resolvedWorkingDirectory()
            }
        }
        return nil
    }

    /// Flips the per-session auto-approve toggle. Menu-driven. Updates the scoped
    /// Claude permission mode so the change reaches agents launched afterward in
    /// Cortland panes; the next relaunch re-syncs from the persistent `[approval]`
    /// mode.
    func toggleAutoApproveEdits() {
        sessionAutoApproveEdits.toggle()
        syncAgentAutoApprove()
        automationCoordinator?.notifyDaemonSessionAutoApprove(sessionAutoApproveEdits)
    }

    func automationSplitController(forTab tabID: UUID) -> PaneSplitController? {
        tabController.splitController(forTab: tabID)
    }

    func automationCreateNewTab(workingDirectory: String?) {
        tabController.createNewTab(workingDirectory: workingDirectory)
    }

    func automationCreateNewTab(workingDirectory: String?, sandbox: PaneSandboxChoice) {
        tabController.createNewTab(workingDirectory: workingDirectory, sandbox: sandbox)
    }

    func automationOpenBackgroundTab(title: String, workingDirectory: String, command: [String],
                                     sandbox: PaneSandboxChoice) -> (TabModel, PaneModel)? {
        tabController.openBackgroundTab(title: title, workingDirectory: workingDirectory, command: command, sandbox: sandbox)
    }

    func automationClosePane(_ pane: PaneModel) {
        tabController.closePanes([pane])
    }

    func automationRunChecks(paneID: UUID, wait: Bool, done: @escaping (VerifyModel.ControlReply) -> Void) {
        guard RemoteWindow.current == nil else { return done(.failed("Checks aren't available in a remote window")) }
        guard let cwd = tabs.lazy.flatMap(\.panes).first(where: { $0.id == paneID }).flatMap(verifyDirectory), !cwd.isEmpty else {
            done(.failed("That pane isn't in a git repository"))
            return
        }
        // Called back on the main thread only.
        nonisolated(unsafe) let done = done
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let root = GitService().repositoryRoot(from: cwd)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return done(.failed("Checks aren't available in this window")) }
                self.verifyModel.runForPane(paneID, root: root, wait: wait, done: done)
            }
        }
    }

    func automationVerifyForwarded(_ request: [String: JSONValue], answer reply: @escaping ([String: JSONValue]) -> Void) {
        // Called back on the main thread only.
        nonisolated(unsafe) let answer = reply
        let fail: @Sendable (String) -> Void = { why in answer(["ok": .bool(false), "error": .string(why)]) }
        guard RemoteWindow.current == nil else { return fail("checks aren't available in a remote window") }
        let ok: @Sendable (any Encodable) -> Void = { value in
            guard let data = try? JSONEncoder().encode(value),
                  let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return fail("couldn't encode the result") }
            answer(["ok": .bool(true), "result": json])
        }
        let action = request["action"]?.stringValue ?? ""
        let dir = request["dir"]?.stringValue ?? ""
        if action == "verify_baseline_stop" {
            let stopped = verifyModel.stopBaseline(dir, why: request["why"]?.stringValue ?? "stopped")
            return answer(["ok": .bool(true), "result": .object(["stopped": .bool(stopped)])])
        }
        let narrow = action == "verify_narrow_baseline" ? request["narrow"]?.stringValue ?? "" : ""
        if action == "verify_narrow_baseline" && narrow.isEmpty { return fail("no narrow check was named") }
        guard let paneID = (request["pane_id"]?.stringValue).flatMap(UUID.init(uuidString:)),
              let cwd = tabs.lazy.flatMap(\.panes).first(where: { $0.id == paneID }).flatMap(verifyDirectory), !cwd.isEmpty else {
            return fail("the worker's pane is gone")
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let root = GitService().repositoryRoot(from: cwd)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return fail("checks aren't available in this window") }
                if action == "verify_narrow" {
                    self.verifyModel.runNarrow(paneID, root: root, base: request["base"]?.stringValue ?? "") { reply in
                        let response = AutomationCoordinator.verifyResponse(reply)
                        guard response.ok, let result = response.result else { return fail(response.error ?? "the checks failed") }
                        ok(result)
                    }
                    return
                }
                self.verifyModel.runBaseline(root: root ?? "", dir: dir, through: request["through"]?.intValue ?? 0,
                                             narrow: narrow, pane: paneID) { outcome in
                    switch outcome {
                    case .failed(let why): fail(why)
                    case .ran(let result): ok(result)
                    }
                }
            }
        }
    }

    func automationOpenFile(_ url: URL) {
        openEditorPane(for: url, byUser: false)
    }

    func automationChecksReleased(paneID: UUID, checks: [String: JSONValue]) {
        // Kept as a tab: the pane is in a tab here already, attaching.
        guard RemoteWindow.current == nil, tabs.contains(where: { !$0.isAgentView && $0.panes.contains { $0.id == paneID } }) else { return }
        verifyModel.restorePane(
            paneID,
            root: checks["root"]?.stringValue ?? "",
            due: checks["due"]?.boolValue == true,
            held: checks["held"]?.boolValue == true,
            passed: checks["passed"]?.boolValue,
            rounds: checks["rounds"]?.intValue ?? 0
        )
    }

    func automationSetActiveTabAgentState(_ state: AgentState) {
        guard let tab = tabs[safe: activeTabIndex] else { return }
        applyAgentState(state, to: tab, alerting: Self.alerts(to: state))
    }

    func automationRaiseAttention(paneID: UUID?, approvals: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if let paneID {
            if tabs.contains(where: { !$0.isAgentView && $0.panes.contains { $0.id == paneID } }) {
                focusPaneFromNotification(paneID: paneID)
            } else if let worker = automationCoordinator?.headless[paneID] {
                // A worker with no pane.
                tabController.showAgentView(worker, title: worker.name.isEmpty
                    ? (worker.cwd as NSString).lastPathComponent : worker.name)
            }
        }
        if approvals { showPanel(.agents) }
    }
}

// MARK: - NotificationCoordinatorHost
extension MainWindowController: NotificationCoordinatorHost {
    func notificationTabTitle(forPane paneID: UUID) -> String? {
        tabs.first(where: { $0.panes.contains(where: { $0.id == paneID }) })?.title
    }

    /// Click-to-focus: bring Cortland forward, select the tab, and focus the
    /// pane. This is the only place notifications activate the app — every other
    /// path deliberately avoids stealing focus.
    func focusPaneFromNotification(paneID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.panes.contains(where: { $0.id == paneID }) }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        let tabID = tabs[index].id
        switchToTab(index: index)
        automationSplitController(forTab: tabID)?.focusPane(id: paneID)
    }

    func showApprovalsFromNotification() {
        automationRaiseAttention(paneID: nil, approvals: true)
    }

    /// A worker that's gone by now has no pane to show: its item opens in the
    /// queue, wherever its repository's is.
    func showQueueItemFromNotification(paneID: UUID?, root: String, item: String) {
        if let paneID, notificationTabTitle(forPane: paneID) != nil || automationCoordinator?.headless[paneID] != nil {
            automationRaiseAttention(paneID: paneID, approvals: false)
            return
        }
        automationRaiseAttention(paneID: nil, approvals: false)
        if RemoteWindow.current != nil || root.isEmpty || item.isEmpty { return showPanel(.queue) }
        openQueueItem(item, root: root)
    }

    /// Check (and if never asked, request) notification permission, reporting
    /// the effective status back so Preferences can point the user at System
    /// Settings when Cortland is blocked there. Invoked from Preferences when a
    /// notification toggle is switched on, so any prompt appears on a user
    /// action rather than at launch.
    func ensureNotificationAuthorization(completion: @escaping @MainActor (UNAuthorizationStatus) -> Void) {
        notificationCoordinator?.ensureAuthorization(completion: completion)
    }
}

// MARK: - PaletteCommandHost
extension MainWindowController: PaletteCommandHost {
    var paletteHostWindow: NSWindow? { window }

    func createNewTabFromCommand() {
        createNewTab()
    }

    func selectTab(index: Int) {
        switchToTab(index: index)
    }

    func closeActiveTab() {
        // The agent view detaches; its worker runs on, headless.
        if tabs[safe: activeTabIndex]?.isAgentView == true {
            tabController.closeAgentView()
            return
        }
        // Mirror TabController.closeTab's last-tab guard so no confirmation
        // shows for a close that would be refused anyway.
        guard tabs.count > 1, let tab = tabs[safe: activeTabIndex] else { return }
        guard confirmKeyboardClose(target: "tab", panes: tab.panes) else { return }
        closeTab(index: activeTabIndex)
    }

    func focusAgentAttentionTab() {
        jumpToNextAttentionPane()
    }

    func focusAgentInbox() {
        showPanel(.agents)
        sidebarContainerView.focusAgentInbox()
    }

    func splitActivePane(direction: SplitDirection) {
        currentPaneSplitController?.splitPane(direction: direction)
    }

    func focusAdjacentPane(forward: Bool) {
        forward ? currentPaneSplitController?.focusNextPane() : currentPaneSplitController?.focusPreviousPane()
    }

    func jumpToPrompt(previous: Bool) {
        guard let terminal = tabs[safe: activeTabIndex]?.activePane?.terminalViewController else { return }
        if previous {
            terminal.scrollToPreviousPrompt()
        } else {
            terminal.scrollToNextPrompt()
        }
    }

    func findInActiveTerminal() {
        tabs[safe: activeTabIndex]?.activePane?.terminalViewController?.showFindBar()
    }

    var isQueueEnabled: Bool { config.queueEnabled }

    var isArcadeEnabled: Bool {
        config.arcade?.enabled ?? false
    }

    var paletteSkillRoots: [URL] {
        // The host's skills aren't this Mac's.
        if RemoteWindow.current != nil { return [] }
        let fileManager = FileManager.default
        var roots = [
            fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude/skills", isDirectory: true)
        ]
        // The workspace's own .claude/skills, found by walking up from the
        // terminal cwd, which may be a subdirectory of the repo. Stops at
        // $HOME so the user root can't be picked up twice.
        if let cwd = tabController.currentWorkingDirectoryForNewTerminal() {
            var directory = URL(fileURLWithPath: cwd).standardizedFileURL
            let home = fileManager.homeDirectoryForCurrentUser.standardizedFileURL.path
            while directory.path != "/" && directory.path != home {
                let candidate = directory.appendingPathComponent(".claude/skills", isDirectory: true)
                if fileManager.fileExists(atPath: candidate.path) {
                    roots.append(candidate)
                    break
                }
                directory = directory.deletingLastPathComponent()
            }
        }
        return roots
    }

    func sendToActiveTerminal(text: String, submit: Bool) {
        guard let terminal = tabs[safe: activeTabIndex]?.activePane?.terminalViewController else { return }
        terminal.send(text: text)
        guard submit else { return }
        // Same two-step delivery as `cortland-ctl run` (handlePaneRun): agent
        // TUIs treat a burst of stdin as a paste and swallow an Enter carried
        // in the same chunk, so it goes as its own keypress once that settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
            _ = terminal.send(key: "enter")
        }
    }

    func runExtensionPaletteCommand(_ command: ExtensionPaletteCommand) {
        extensionPaletteCommandRunner.run(command)
    }

    func continueActiveTabInFreshSession() {
        if refusedRemotely(RemoteWindow.notAvailableText) { return }
        guard let tab = tabs[safe: activeTabIndex] else { return }
        sessionHandoffCoordinator.continueInFreshSession(tab: tab)
    }

    func stopAllSessions() {
        tabController.stopAllSessions(
            confirm: { [weak self] in self?.runConfirmation(.stopAllSessions(count: $0, host: RemoteWindow.current?.name), dirtyEditors: []) ?? false },
            report: { message in
                let alert = NSAlert()
                alert.messageText = message
                alert.runModal()
            }
        )
    }

    var remoteHosts: [String] { RemoteWindow.palette(configured: config.remote?.hosts ?? []) }

    func connectToRemoteHost(_ name: String) {
        do {
            try RemoteWindow.launch(name)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't open a window on \(name)"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    func renameActivePane() {
        guard let tab = tabs[safe: activeTabIndex] else { return }
        renamePane(in: tab)
    }
}

// MARK: - SessionHandoffHost
extension MainWindowController: SessionHandoffHost {
    var handoffWindow: NSWindow? { window }
    var handoffTabs: [TabModel] { tabs }
    var handoffConfig: HandoffConfig? { config.handoff }

    func handoffTelemetryModel(forPane paneID: UUID) -> String? {
        automationCoordinator?.paneTelemetry[paneID]?.model
    }

    func handoffReportedAgent(forPane paneID: UUID) -> SessionAgent? {
        automationCoordinator?.paneReportedAgent[paneID]
    }

    func handoffOpenTab(workingDirectory: String, command: [String], customTitle: String?) {
        guard createNewTab(workingDirectory: workingDirectory, command: command) else { return }
        if let customTitle, let tab = tabs[safe: activeTabIndex] {
            tab.customTitle = customTitle
            updateTabBar()
        }
    }

    func handoffFocusPane(id: UUID) {
        focusPaneFromNotification(paneID: id)
    }
}

// MARK: - WorktreeFlowHost
extension MainWindowController: WorktreeFlowHost {
    var worktreeTabs: [TabModel] { tabs }

    func worktreeFocusPane(id: UUID) {
        focusPaneFromNotification(paneID: id)
    }

    func worktreeCreateTab(workingDirectory: String?, command: [String]?) {
        createNewTab(workingDirectory: workingDirectory, command: command)
    }
}

extension NSColor {
    convenience init?(hex: String) {
        var hexString = hex
        if hexString.hasPrefix("#") {
            hexString = String(hexString.dropFirst())
        }

        guard hexString.count == 6,
              let hexInt = Int(hexString, radix: 16) else {
            return nil
        }

        let r = CGFloat((hexInt >> 16) & 0xFF) / 255.0
        let g = CGFloat((hexInt >> 8) & 0xFF) / 255.0
        let b = CGFloat(hexInt & 0xFF) / 255.0

        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        return indices.contains(index) ? self[index] : nil
    }
}
