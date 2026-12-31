import Foundation
import Cocoa

class PaneModel: Identifiable, Hashable {
    let id: UUID

    /// The user's (or an agent's) name for this pane, accepted wherever a pane
    /// id is. Nil when unnamed. Unique across the window; set through
    /// `AutomationCoordinator.renamePane`, which checks the rules.
    var name: String? {
        didSet {
            guard name != oldValue else { return }
            NotificationCenter.default.post(name: .paneNameChanged, object: self)
        }
    }

    /// The task line in this pane's header ("tk3f9.2 reviewer · working") when
    /// it's a task's worker or lead. Set by the worker desk.
    var taskTag: PaneTaskTag? {
        didSet {
            guard taskTag != oldValue else { return }
            NotificationCenter.default.post(name: .paneNameChanged, object: self)
        }
    }

    /// True when this pane hosts a task worker (e.g. "t97q2.1"), not the lead
    /// or an ordinary user terminal.
    var isWorkerPane: Bool {
        taskTag.map { TaskBoard.isWorkerID($0.title) } ?? false
    }

    /// Every pane alive in the app, so a new pane's id can avoid the short ids
    /// already in use. Weak, so a closed pane drops out once released.
    private static let livePanes = NSHashTable<PaneModel>.weakObjects()

    /// Ids of every live pane, lowercase. The one set every short id is
    /// computed against, by the UI and by IPC alike, so a closing pane that
    /// is still retained can't make the two disagree.
    static var liveIDs: [String] {
        livePanes.allObjects.map { $0.id.uuidString.lowercased() }
    }

    /// The short id of the pane with `id`, without the "#" ("482"): the last
    /// 3 characters of its id, longer only if another live pane's id ends the
    /// same way.
    static func shortID(for id: UUID) -> String {
        PaneNames.shortID(id.uuidString, allIDs: liveIDs)
    }

    /// The agent state of the live pane with `id`; nil when this window has no such pane.
    static func agentState(of id: UUID) -> AgentState? {
        livePanes.allObjects.first { $0.id == id }?.agentState
    }

    /// What people call this pane; see `shortID(for:)`.
    var shortID: String {
        Self.shortID(for: id)
    }
    var isFocused: Bool = false
    var title: String = ""
    var currentDirectory: String = ""
    var gitBranch: String?
    /// True when `currentDirectory` sits inside a linked git worktree (never the
    /// primary checkout). Drives the muted worktree glyph in the tab bar.
    var isInWorktree: Bool = false
    var agentState: AgentState = .idle {
        didSet {
            if agentState != .idle, agentStartedAt == nil { agentStartedAt = Date() }
        }
    }
    var agentStateChangedAt = Date()
    /// When an agent first reported a state here: the Agents panel's "time
    /// running". Nil until then.
    private(set) var agentStartedAt: Date?
    /// What the agent session running here is about, for the Agents panel.
    /// Set by AutomationCoordinator; nil when the pane has no titled session.
    var sessionTitle: String?

    /// True when a command in this pane exited non-zero while the pane was NOT
    /// being viewed (a background tab, or an unfocused split). It rides the same
    /// passive attention surfaces an agent's `ready` state uses: the agents-panel
    /// row highlight and the ⇧⌘J attention cycle. Cleared when the user visits
    /// the pane, or when the next command in it exits zero.
    var failedCommandAttention: Bool = false
    var failedCommandAttentionChangedAt = Date()

    /// Whether a finished command should leave this pane attention-worthy. A
    /// clean exit never does; a failure does only when the pane is out of view,
    /// since a failure in the pane the user is already looking at needs no mark.
    /// Pure so the decision is unit-testable without a live window.
    static func shouldMarkAttention(commandSucceeded: Bool, paneIsBeingViewed: Bool) -> Bool {
        !commandSucceeded && !paneIsBeingViewed
    }

    /// Sets the failed-command attention mark and, on an actual change, posts so
    /// the passive attention surfaces refresh. Returns whether it changed.
    @discardableResult
    func setFailedCommandAttention(_ value: Bool) -> Bool {
        guard failedCommandAttention != value else { return false }
        failedCommandAttention = value
        failedCommandAttentionChangedAt = Date()
        NotificationCenter.default.post(name: .paneCommandAttentionChanged, object: self)
        return true
    }

    static func == (lhs: PaneModel, rhs: PaneModel) -> Bool {
        return lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    var terminalViewController: TerminalViewController?
    var editorViewController: EditorViewController?
    var uncommittedChangesViewController: UncommittedChangesViewController?
    var queueHost: QueueHostViewController?
    var queuePanelViewController: QueuePanelViewController? { queueHost?.here }
    var view: NSView?
    var paneType: PaneType = .terminal
    // Set on the main actor; read once in the nonisolated deinit at end-of-life.
    nonisolated(unsafe) private var editorDirtyStateObserver: NSObjectProtocol?
    nonisolated(unsafe) private var editorFileObserver: NSObjectProtocol?

    enum PaneType {
        case terminal
        case editor
        case uncommittedChanges
        case queue
    }

    /// `id` restores a pane saved in the session; it is ignored when another
    /// live pane already has it. A new pane gets an id ending in 3 digits no
    /// live pane's id ends with, so its short id is 3 digits and unique.
    init(id restoredID: UUID? = nil) {
        let taken = Self.liveIDs
        if let restoredID, !taken.contains(restoredID.uuidString.lowercased()) {
            self.id = restoredID
        } else {
            self.id = PaneNames.newPaneID(taken: taken)
        }
        self.isFocused = false
        Self.livePanes.add(self)
    }

    func createTerminalViewController(
        config: Config,
        initialDirectory: String? = nil,
        command: [String]? = nil,
        sandbox: PaneSandboxChoice = PaneSandboxChoice(),
        session: SavedSession? = nil,
        keepHeadless: Bool = false,
        takeOver: Bool = false
    ) {
        let terminalVC = TerminalViewController(
            config: config,
            initialDirectory: initialDirectory,
            paneID: id,
            command: command,
            sandbox: sandbox,
            session: session,
            name: name,
            keepHeadless: keepHeadless,
            takeOver: takeOver
        )
        terminalVC.delegate = self
        self.terminalViewController = terminalVC
        self.view = terminalVC.view
        self.paneType = .terminal
    }

    /// `restoring`: a file that can't be opened says why in the pane, not in an alert.
    func createEditorViewController(for url: URL, restoring: Bool = false) {
        Log.debug("🪟 PaneModel creating editor for: \(url.path)", category: "panes")
        let editorVC = EditorViewController()
        self.editorViewController = editorVC
        self.currentDirectory = url.deletingLastPathComponent().path

        // Ensure view is loaded by accessing it
        Log.debug("🪟 Accessing editor view...", category: "panes")
        _ = editorVC.view

        self.view = editorVC.view
        self.paneType = .editor
        Log.debug("🪟 Editor view set, view size: \(editorVC.view.bounds)", category: "panes")

        // Open the file
        Log.debug("🪟 Opening file in editor...", category: "panes")
        editorVC.openFile(url, showsFailureInPane: restoring)

        // Update title based on filename
        updateTitleForEditor(fileName: editorVC.fileName)

        // Observe editor dirty state changes
        observeEditorDirtyState(editorVC)
        Log.debug("🪟 Editor pane setup complete", category: "panes")
    }

    private func observeEditorDirtyState(_ editorVC: EditorViewController) {
        if let existingObserver = editorDirtyStateObserver {
            NotificationCenter.default.removeObserver(existingObserver)
        }
        editorDirtyStateObserver = NotificationCenter.default.addObserver(
            forName: .editorModifiedStateChanged,
            object: editorVC,
            queue: .main
        ) { [weak self] notification in
            if let isModified = notification.userInfo?["isModified"] as? Bool {
                // Notify the tab about dirty state change
                NotificationCenter.default.post(
                    name: .paneDirtyStateChanged,
                    object: self,
                    userInfo: ["isDirty": isModified]
                )
            }
        }

        if let existingObserver = editorFileObserver {
            NotificationCenter.default.removeObserver(existingObserver)
        }
        // Read mode navigates between notes by link; the pane and tab titles
        // follow the file the editor now shows.
        editorFileObserver = NotificationCenter.default.addObserver(
            forName: .editorFileChanged,
            object: editorVC,
            queue: .main
        ) { [weak self, weak editorVC] _ in
            guard let self, let editorVC else { return }
            MainActor.assumeIsolated {
                self.updateTitleForEditor(fileName: editorVC.fileName)
                NotificationCenter.default.post(
                    name: .paneTitleChanged,
                    object: self,
                    userInfo: ["title": self.title]
                )
            }
        }
    }

    func createUncommittedChangesViewController(
        repositoryPath: String,
        source: ChangesSource = .uncommitted,
        focusedFilePath: String? = nil,
        onOpenFile: ((String) -> Void)? = nil,
        agentsForRepository: ((String) -> [ChangesComments.Agent])? = nil,
        sendToAgent: ((UUID, String) -> Bool)? = nil,
        agentStateForPane: ((UUID) -> AgentState?)? = nil
    ) {
        let changesVC = UncommittedChangesViewController(
            repositoryPath: repositoryPath,
            source: source,
            focusedFilePath: focusedFilePath
        )
        changesVC.onOpenFile = onOpenFile
        changesVC.agentsForRepository = agentsForRepository
        changesVC.sendToAgent = sendToAgent
        changesVC.agentStateForPane = agentStateForPane
        self.uncommittedChangesViewController = changesVC
        self.currentDirectory = repositoryPath

        _ = changesVC.view

        self.view = changesVC.view
        self.paneType = .uncommittedChanges
        self.title = source.tabTitle
    }

    func createQueueViewController(
        repositoryPath: String,
        delegate: QueuePanelDelegate?
    ) {
        let model = QueuePanelModel()
        model.follow(directory: repositoryPath, paneId: "")
        let queueVC = QueueHostViewController(model: model, overview: QueueOverviewModel(), inTab: true)
        queueVC.delegate = delegate
        queueVC.setActive(true)
        self.queueHost = queueVC
        self.currentDirectory = repositoryPath

        _ = queueVC.view

        self.view = queueVC.view
        self.paneType = .queue
        let repoName = URL(fileURLWithPath: repositoryPath).lastPathComponent
        self.title = Self.queueTitle(queueVC, repoName: repoName)
        queueVC.onHeaderInfoChanged = { [weak self, weak queueVC] in
            guard let self, let queueVC else { return }
            let title = Self.queueTitle(queueVC, repoName: repoName)
            guard title != self.title else { return }
            self.title = title
            NotificationCenter.default.post(name: .paneTitleChanged, object: self, userInfo: ["title": title])
        }
    }

    /// A queue tab's: its repository, the one opened from the All list, or none for the list.
    private static func queueTitle(_ host: QueueHostViewController, repoName: String) -> String {
        let name = host.scope.all ? host.repoName : repoName
        return name.isEmpty ? "Queue" : "Queue · \(name)"
    }

    func updateTitleForEditor(fileName: String) {
        title = fileName
    }

    func updateTitle(directory: String, branch: String?) {
        let dirName = URL(fileURLWithPath: directory).lastPathComponent

        if let branch = branch, !branch.isEmpty {
            title = "\(dirName) (\(branch))"
        } else {
            title = dirName
        }

        // Only re-resolve on an actual directory change; the shell reports a
        // title on every prompt, and most of those stay in the same directory.
        if directory != currentDirectory {
            isInWorktree = RemoteWindow.current == nil && WorkspaceResolver.linkedWorktreeRoot(from: directory) != nil
        }
        currentDirectory = directory
        gitBranch = branch

        // Notify that the pane title has changed
        NotificationCenter.default.post(
            name: .paneTitleChanged,
            object: self,
            userInfo: ["title": title]
        )
    }

    func resolvedWorkingDirectory() -> String? {
        if !currentDirectory.isEmpty {
            return currentDirectory
        }

        if let directory = terminalViewController?.getCurrentWorkingDirectory(),
           !directory.isEmpty,
           directory != "~" {
            return directory
        }

        return nil
    }

    /// End-of-life teardown: kills the terminal pane's shell. Called from the
    /// tab controller's close paths rather than deinit, which is nonisolated
    /// and can't touch the main-actor view controller.
    func shutdown() {
        terminalViewController?.terminateProcess()
        queueHost?.setActive(false)
        NotificationCenter.default.post(name: .paneDidClose, object: self)
    }

    /// End-of-life teardown that leaves the pane's cortlandd session running:
    /// the agent view's, whose worker goes on headless. No `paneDidClose`, as
    /// the worker is still open. Its id is free again at once, for the tab
    /// that keeps the worker.
    func detach() {
        terminalViewController?.detachProcess()
        Self.livePanes.remove(self)
    }

    func focus() {
        isFocused = true

        switch paneType {
        case .terminal:
            terminalViewController?.focusTerminal()
        case .editor:
            editorViewController?.focusEditor()
        case .uncommittedChanges:
            uncommittedChangesViewController?.view.window?.makeFirstResponder(uncommittedChangesViewController?.view)
        case .queue:
            queueHost?.view.window?.makeFirstResponder(queueHost?.view)
        }
    }

    func unfocus() {
        isFocused = false
    }

    deinit {
        if let observer = editorDirtyStateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = editorFileObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

extension PaneModel: TerminalViewControllerDelegate {
    func terminalDidUpdateTitle(_ terminal: TerminalViewController, directory: String, branch: String?) {
        updateTitle(directory: directory, branch: branch)

        // Notify about CWD change
        NotificationCenter.default.post(
            name: .terminalCWDChanged,
            object: self,
            userInfo: ["directory": directory, "branch": branch as Any]
        )
    }

    func terminalDidDetectAgentState(_ terminal: TerminalViewController, state: AgentState) {
        let previous = agentState
        if agentState != state {
            agentState = state
            agentStateChangedAt = Date()
        }
        NotificationCenter.default.post(
            name: .paneAgentStateChanged,
            object: self,
            userInfo: ["agentState": state, "previousAgentState": previous]
        )
    }

    func terminalDidRecoverAgentState(_ terminal: TerminalViewController, state: AgentState) {
        agentState = state
        agentStateChangedAt = Date()
        NotificationCenter.default.post(
            name: .paneAgentStateChanged,
            object: self,
            userInfo: ["agentState": state, "recovered": true]
        )
    }

    func terminalRequestsOpenFile(_ terminal: TerminalViewController, path: String, line: Int?) {
        var userInfo: [String: Any] = ["path": path]
        if let line = line {
            userInfo["line"] = line
        }
        NotificationCenter.default.post(
            name: .paneOpenFileRequested,
            object: self,
            userInfo: userInfo
        )
    }

    func terminalRequestsOpenURL(_ terminal: TerminalViewController, url: URL) {
        NotificationCenter.default.post(
            name: .paneOpenURLRequested,
            object: self,
            userInfo: ["url": url]
        )
    }

    func terminalDidUpdateCommandStatus(_ terminal: TerminalViewController, status: TerminalCommandStatus?) {
        var userInfo: [String: Any] = [:]
        if let status = status {
            userInfo["status"] = status
        }
        NotificationCenter.default.post(
            name: .paneCommandStatusChanged,
            object: self,
            userInfo: userInfo
        )
    }
}
