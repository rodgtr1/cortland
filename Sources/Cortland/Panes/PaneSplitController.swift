import Cocoa
import CortlandCore

protocol PaneSplitControllerDelegate: AnyObject {
    func paneSplitController(_ controller: PaneSplitController, didAddPane pane: PaneModel, at index: Int)
    func paneSplitController(_ controller: PaneSplitController, didActivatePane pane: PaneModel, at index: Int)
    func paneSplitController(_ controller: PaneSplitController, didClosePane pane: PaneModel, at index: Int)
    /// Asked before the pane's X button closes it; return false to veto. The
    /// window confirms when the pane holds an editor with unsaved edits. Closes
    /// that don't come from that button skip this: MCP `pane_close` is
    /// programmatic, and ⇧⌘W confirms for itself before calling in.
    func paneSplitController(_ controller: PaneSplitController, shouldClosePane pane: PaneModel) -> Bool
    /// A pane's header was clicked for a worker, a queue item or a lead.
    func paneSplitController(_ controller: PaneSplitController, goTo target: PaneTaskTag.Target)
}

extension PaneSplitControllerDelegate {
    func paneSplitController(_ controller: PaneSplitController, shouldClosePane pane: PaneModel) -> Bool { true }
    func paneSplitController(_ controller: PaneSplitController, goTo target: PaneTaskTag.Target) {}
}

class PaneSplitController: NSViewController {
    weak var delegate: PaneSplitControllerDelegate?

    private var rootSplitView: NSSplitView!
    private var panes: [PaneModel] = []
    private var activePaneIndex: Int = 0
    /// The config now, for the next pane opened: it can change while the tab is open.
    private let config: () -> Config
    /// The agent view's tab: one worker shown, nothing beside it.
    var takesNoSplits = false

    // Track which container view wraps each pane
    private var paneContainers: [PaneModel: NSView] = [:]
    private var paneCloseButtons: [PaneModel: PaneCloseButton] = [:]
    // The "#482 name" header each terminal pane gets in a split tab
    private var paneHeaders: [PaneModel: PaneHeader] = [:]
    // Track all split views we've created (for delegate management)
    private var allSplitViews: Set<NSSplitView> = []
    /// A restored tab's sizes, as shares of each split, kept until the view
    /// first has a size to share out: a tab restored in the background has
    /// none until it's shown. Then they're applied once and forgotten.
    private var pendingSizes: [NSSplitView: [Double]] = [:]

    init(config: @escaping () -> Config) {
        self.config = config
        super.init(nibName: nil, bundle: nil)
    }

    convenience init(config: Config) {
        self.init(config: { config })
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = NSView()
        setupSplitView()
        NotificationCenter.default.addObserver(
            self, selector: #selector(paneNameChanged(_:)), name: .paneNameChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(paneSandboxChanged(_:)), name: .paneSandboxChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(agentWorkChanged), name: .agentWorkChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(themeDidChange), name: .themeDidChange, object: nil
        )
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        applyPendingSizes()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func paneSandboxChanged(_ notification: Notification) {
        let paneID = notification.object as? UUID
        guard panes.contains(where: { $0.id == paneID || $0.terminalViewController === notification.object as AnyObject }) else { return }
        updatePaneHeaders()
    }

    /// The header colors follow the theme.
    @objc private func themeDidChange() {
        updatePaneHeaders()
    }

    /// A pane wrapped for a split that never made it into the view tree: its
    /// container, close button, and header go, and its shell is shut down.
    private func discardUninsertedPane(_ pane: PaneModel) {
        paneContainers.removeValue(forKey: pane)
        paneCloseButtons.removeValue(forKey: pane)
        paneHeaders.removeValue(forKey: pane)
        pane.shutdown()
    }

    @objc private func paneNameChanged(_ notification: Notification) {
        guard let pane = notification.object as? PaneModel, panes.contains(pane) else { return }
        updatePaneHeaders()
    }

    private func setupSplitView() {
        rootSplitView = createSplitView(isVertical: true)
        rootSplitView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(rootSplitView)

        NSLayoutConstraint.activate([
            rootSplitView.topAnchor.constraint(equalTo: view.topAnchor),
            rootSplitView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rootSplitView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rootSplitView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        // No initial pane here: every owner immediately calls
        // rebuildSplitView(for:) with the tab's real panes, and creating one
        // would spawn a shell that is discarded without being terminated.
    }

    private func createSplitView(isVertical: Bool) -> NSSplitView {
        let split = NSSplitView()
        split.isVertical = isVertical
        split.dividerStyle = .thin
        split.delegate = self
        allSplitViews.insert(split)
        return split
    }

    private func wrapPaneInContainer(_ pane: PaneModel, paneView: NSView) -> NSView {
        let container = ClickableContainerView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(paneView)

        let headerView = PaneHeaderView()
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.isHidden = true
        headerView.onGo = { [weak self] target in
            guard let self else { return }
            self.delegate?.paneSplitController(self, goTo: target)
        }
        container.addSubview(headerView)

        paneView.translatesAutoresizingMaskIntoConstraints = false
        let header = PaneHeader(
            view: headerView,
            paneBelowHeader: paneView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            paneAtTop: paneView.topAnchor.constraint(equalTo: container.topAnchor)
        )
        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: container.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            headerView.heightAnchor.constraint(equalToConstant: PaneHeaderView.height),
            header.paneAtTop,
            paneView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            paneView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            paneView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        let closeButton = PaneCloseButton()
        closeButton.pane = pane
        closeButton.target = self
        closeButton.action = #selector(closePaneButtonClicked(_:))
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(closeButton)

        // Over the terminal's corner normally; in the header when it shows.
        header.closeAtTop = closeButton.topAnchor.constraint(equalTo: container.topAnchor, constant: 8)
        header.closeInHeader = closeButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor)
        NSLayoutConstraint.activate([
            header.closeAtTop!,
            closeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22)
        ])

        // Set click handler to make this pane active when clicked
        container.onMouseDown = { [weak self] in
            guard let self = self else { return }
            if let index = self.panes.firstIndex(of: pane) {
                Log.debug("🖱️ Clicked on pane \(index), making it active", category: "panes")
                self.setActivePane(index: index)
            }
        }

        paneContainers[pane] = container
        paneCloseButtons[pane] = closeButton
        paneHeaders[pane] = header
        updatePaneCloseButtons()
        return container
    }

    @objc private func closePaneButtonClicked(_ sender: PaneCloseButton) {
        guard let pane = sender.pane,
              let index = panes.firstIndex(of: pane) else { return }

        setActivePane(index: index)
        guard delegate?.paneSplitController(self, shouldClosePane: pane) ?? true else { return }
        closePane(index: index)
    }

    private func updatePaneCloseButtons() {
        // Every path that adds or removes a pane lands here, and a pane's
        // header depends on the same thing its close button does.
        updatePaneHeaders()
        guard panes.count > 1 else {
            paneCloseButtons.values.forEach { $0.isHidden = true }
            return
        }

        // A terminal pane only needs a close button when it's one of several
        // terminals. When the split exists solely because the user opened an
        // editor/diff alongside the terminal, leave the terminal alone
        // and show the X on that opened pane instead.
        let terminalCount = panes.filter { $0.paneType == .terminal }.count
        for (pane, button) in paneCloseButtons {
            // Every pane with a close button also has a container (both maps are
            // populated together in wrapPaneInContainer), so the old
            // `paneContainers[pane] == nil` guard was always false.
            let shouldShow = pane.paneType == .terminal ? terminalCount > 1 : true
            button.isHidden = !shouldShow
        }
    }

    /// A split tab gives each terminal pane a header with its short id and
    /// name, so you can tell agents which pane you mean ("look at #482"). A
    /// tab with one pane shows its short id on the tab instead, unless that
    /// pane is sandboxed: the header is where it says so.
    private func updatePaneHeaders() {
        for (pane, header) in paneHeaders {
            let sandbox = pane.terminalViewController?.sandbox
            let show = pane.paneType == .terminal && (panes.count > 1 || pane.taskTag != nil || sandbox != nil)
            header.view.isHidden = !show
            header.paneAtTop.isActive = !show
            header.paneBelowHeader.isActive = show
            header.closeAtTop?.isActive = !show
            header.closeInHeader?.isActive = show
            guard show else { continue }
            header.view.update(
                shortID: pane.shortID,
                name: pane.name,
                fullID: pane.id.uuidString.lowercased(),
                task: pane.taskTag,
                sandbox: sandbox,
                refusals: TerminalViewController.refusals[pane.id] ?? Refusals()
            )
            header.view.work = AgentWork.lines(pane.id)
        }
    }

    @objc private func agentWorkChanged() {
        for (pane, header) in paneHeaders { header.view.work = AgentWork.lines(pane.id) }
    }

    private func findParentSplitView(for pane: PaneModel) -> NSSplitView? {
        guard let container = paneContainers[pane] else { return nil }
        return findSplitView(containing: container, in: rootSplitView)
    }

    /// Activates the pane under a left-click. The window-level monitor in
    /// MainWindowController calls this only on the active tab's controller, so
    /// hidden tabs can't claim clicks meant for the visible one.
    func activatePane(containing event: NSEvent) {
        guard event.window === view.window,
              let contentView = view.window?.contentView else { return }

        let pointInContent = contentView.convert(event.locationInWindow, from: nil)

        for (pane, container) in paneContainers {
            let pointInContainer = container.convert(pointInContent, from: contentView)
            guard container.bounds.contains(pointInContainer),
                  let index = panes.firstIndex(of: pane),
                  index != activePaneIndex else { continue }

            // This click's job is done — it picked the pane. Keep its mouse
            // reports out of the TUI inside, so activating a pane can't also
            // answer the prompt sitting under the pointer.
            pane.terminalViewController?.suppressMouseReportsForFocusClick()
            setActivePane(index: index)
            return
        }
    }

    private func findSplitView(containing view: NSView, in splitView: NSSplitView) -> NSSplitView? {
        if splitView.arrangedSubviews.contains(view) {
            return splitView
        }

        for subview in splitView.arrangedSubviews {
            if let nestedSplit = subview as? NSSplitView {
                if let found = findSplitView(containing: view, in: nestedSplit) {
                    return found
                }
            }
        }

        return nil
    }

    @discardableResult
    func splitPane(
        direction: SplitDirection,
        targetPaneID: UUID? = nil,
        initialDirectory: String? = nil,
        command: [String]? = nil,
        sandbox: PaneSandboxChoice = PaneSandboxChoice(),
        focus: Bool = true,
        pane prebuiltPane: PaneModel? = nil
    ) -> PaneModel? {
        guard !takesNoSplits, panes.count < Limits.maxPanesPerTab else { return nil }
        // Nothing starts while the host is away.
        if let remote = RemoteWindow.current, !remote.isConnected { return nil }
        let targetIndex: Int
        if let targetPaneID {
            guard let index = panes.firstIndex(where: { $0.id == targetPaneID }) else { return nil }
            targetIndex = index
        } else {
            guard activePaneIndex >= 0 && activePaneIndex < panes.count else { return nil }
            targetIndex = activePaneIndex
        }

        Log.debug("🔧 Splitting pane in \(direction) direction, current panes: \(panes.count)", category: "panes")

        let activePane = panes[targetIndex]
        guard let activePaneContainer = paneContainers[activePane],
              let parentSplit = findParentSplitView(for: activePane) else {
            Log.error("⚠️ Cannot find active pane container or parent split", category: "panes")
            return nil
        }

        Log.debug("🔧 Parent split isVertical: \(parentSplit.isVertical), arrangedSubviews: \(parentSplit.arrangedSubviews.count)", category: "panes")

        // Refuse before a shell starts when either resulting pane would be
        // under the minimum size.
        guard Self.splitKeepsMinimumSize(
            direction: direction,
            targetSize: activePaneContainer.bounds.size,
            parentSize: parentSplit.bounds.size,
            parentIsVertical: parentSplit.isVertical,
            siblingCount: parentSplit.arrangedSubviews.count,
            dividerThickness: parentSplit.dividerThickness
        ) else {
            Log.debug("🔧 Split refused: a pane would be under the minimum size", category: "panes")
            return nil
        }

        // Get the current directory from the active pane to use for the new terminal.
        let currentDirectory = initialDirectory ?? activePane.resolvedWorkingDirectory()
        Log.debug("🔧 Starting new pane in directory: \(currentDirectory ?? "home")", category: "panes")

        // A caller can hand in a pane it built (a changes pane); otherwise
        // the split starts a terminal.
        let newPane: PaneModel
        if let prebuiltPane {
            newPane = prebuiltPane
        } else {
            newPane = PaneModel()
            newPane.createTerminalViewController(
                config: config(),
                initialDirectory: currentDirectory,
                command: command,
                sandbox: sandbox
            )
        }

        // The model isn't mutated and didAddPane isn't fired until the pane is
        // actually inserted into the view hierarchy below. A bail before then
        // would otherwise leave a pane (with a live shell) in the model but
        // absent from any split view — a ghost pane. On every failure path the
        // freshly spawned shell must be shut down.
        guard let newPaneView = newPane.view else {
            Log.error("⚠️ New pane has no view!", category: "panes")
            newPane.shutdown()
            return nil
        }

        let newContainer = wrapPaneInContainer(newPane, paneView: newPaneView)
        addPaneBorder(to: newPaneView, isActive: false)

        let needsVerticalSplit = (direction == .vertical) // top/bottom
        let parentIsVertical = parentSplit.isVertical

        Log.debug("🔧 needsVerticalSplit: \(needsVerticalSplit), parentIsVertical: \(parentIsVertical)", category: "panes")

        // Check if we need to create a nested split view
        if (needsVerticalSplit && parentIsVertical) || (!needsVerticalSplit && !parentIsVertical) {
            // Parent orientation doesn't match - need nested split
            Log.debug("🔧 Creating nested split view (nested will be vertical: \(!needsVerticalSplit))", category: "panes")

            let nestedSplit = createSplitView(isVertical: !needsVerticalSplit)
            nestedSplit.translatesAutoresizingMaskIntoConstraints = false

            // Find the index of the active pane's container in parent
            guard let containerIndex = parentSplit.arrangedSubviews.firstIndex(of: activePaneContainer) else {
                Log.error("⚠️ Cannot find container index", category: "panes")
                discardUninsertedPane(newPane)
                return nil
            }

            Log.debug("🔧 Container index in parent: \(containerIndex)", category: "panes")
            Log.debug("🔧 Parent before removal has \(parentSplit.arrangedSubviews.count) subviews", category: "panes")

            // Remove active pane container from parent
            parentSplit.removeArrangedSubview(activePaneContainer)
            activePaneContainer.removeFromSuperview()

            Log.debug("🔧 Parent after removal has \(parentSplit.arrangedSubviews.count) subviews", category: "panes")

            // Add nested split at the same position
            parentSplit.insertArrangedSubview(nestedSplit, at: containerIndex)

            Log.debug("🔧 Parent after inserting nested split has \(parentSplit.arrangedSubviews.count) subviews", category: "panes")

            // Add both panes to the nested split
            nestedSplit.addArrangedSubview(activePaneContainer)
            nestedSplit.addArrangedSubview(newContainer)
            makePendingSizesEven(in: parentSplit)
            makePendingSizesEven(in: nestedSplit)

            Log.debug("🔧 Nested split now has \(nestedSplit.arrangedSubviews.count) subviews", category: "panes")
            Log.debug("🔧 Total pane count: \(panes.count)", category: "panes")

            // Set 50/50 split after layout
            DispatchQueue.main.async { [weak nestedSplit, weak parentSplit] in
                guard let split = nestedSplit else { return }
                SplitLayoutManager.setEvenSplit(in: split)

                // Also redistribute the parent split to ensure it maintains proper spacing
                if let parent = parentSplit {
                    Log.debug("🔧 Redistributing parent split after nested split creation", category: "panes")
                    SplitLayoutManager.distributeEvenly(in: parent)
                }
            }
        } else {
            // Parent orientation matches - add to existing split
            Log.debug("🔧 Adding to existing split view", category: "panes")

            guard let containerIndex = parentSplit.arrangedSubviews.firstIndex(of: activePaneContainer) else {
                Log.error("⚠️ Cannot find container index", category: "panes")
                discardUninsertedPane(newPane)
                return nil
            }

            Log.debug("🔧 Inserting at index \(containerIndex + 1)", category: "panes")

            // Insert new pane after the active pane
            parentSplit.insertArrangedSubview(newContainer, at: containerIndex + 1)
            makePendingSizesEven(in: parentSplit)

            Log.debug("🔧 Parent now has \(parentSplit.arrangedSubviews.count) subviews", category: "panes")

            // Redistribute space evenly after layout
            DispatchQueue.main.async { [weak parentSplit] in
                guard let split = parentSplit else { return }
                SplitLayoutManager.distributeEvenly(in: split)
            }
        }

        // Now that the pane is in the view hierarchy, commit it to the model and
        // notify the delegate — past every early-return guard, so there's no
        // window where the model holds a pane the view tree doesn't.
        panes.append(newPane)
        delegate?.paneSplitController(self, didAddPane: newPane, at: panes.count - 1)

        if focus {
            setActivePane(index: panes.count - 1)
        }
        updatePaneCloseButtons()
        return newPane
    }

    /// Whether splitting a pane of `targetSize` in `direction` leaves both
    /// resulting panes at least `Limits.minPaneWidth` x `Limits.minPaneHeight`
    /// along the split's axis. A split across the parent's orientation halves
    /// the target in a nested split; one along it shares the parent evenly
    /// among `siblingCount + 1` panes. An unlaid-out (zero) size passes.
    static func splitKeepsMinimumSize(
        direction: SplitDirection,
        targetSize: CGSize,
        parentSize: CGSize,
        parentIsVertical: Bool,
        siblingCount: Int,
        dividerThickness: CGFloat
    ) -> Bool {
        guard targetSize.width > 0, targetSize.height > 0 else { return true }
        let alongHeight = direction == .vertical
        let minimum = alongHeight ? Limits.minPaneHeight : Limits.minPaneWidth
        // A vertical NSSplitView lays panes side by side, so a left/right
        // split joins it and a top/bottom split nests.
        let nests = alongHeight == parentIsVertical
        let resulting: CGFloat
        if nests {
            let length = alongHeight ? targetSize.height : targetSize.width
            resulting = (length - dividerThickness) / 2
        } else {
            let length = alongHeight ? parentSize.height : parentSize.width
            let count = CGFloat(siblingCount + 1)
            resulting = (length - dividerThickness * CGFloat(siblingCount)) / count
        }
        return resulting >= minimum
    }

    func closePane(index: Int) {
        guard index >= 0 && index < panes.count && panes.count > 1 else { return }

        let pane = panes[index]
        guard let container = paneContainers[pane],
              let parentSplit = findParentSplitView(for: pane) else {
            Log.error("⚠️ Cannot find pane container or parent split", category: "panes")
            return
        }

        // Remove from parent split
        if let childIndex = parentSplit.arrangedSubviews.firstIndex(of: container) {
            pendingSizes[parentSplit]?.remove(at: childIndex)
        }
        parentSplit.removeArrangedSubview(container)
        container.removeFromSuperview()

        // Clean up tracking
        paneContainers.removeValue(forKey: pane)
        paneCloseButtons.removeValue(forKey: pane)
        paneHeaders.removeValue(forKey: pane)
        panes.remove(at: index)
        delegate?.paneSplitController(self, didClosePane: pane, at: index)

        // Clean up nested split views if needed
        cleanupEmptySplitViews()
        updatePaneCloseButtons()

        // Adjust active pane index
        if activePaneIndex >= panes.count {
            activePaneIndex = panes.count - 1
        } else if activePaneIndex > index {
            activePaneIndex -= 1
        }

        setActivePane(index: activePaneIndex)
    }

    private func cleanupEmptySplitViews() {
        cleanupSplitViewRecursive(rootSplitView)
    }

    private func cleanupSplitViewRecursive(_ splitView: NSSplitView) {
        // First, recursively clean up any nested splits
        for subview in splitView.arrangedSubviews {
            if let nestedSplit = subview as? NSSplitView {
                cleanupSplitViewRecursive(nestedSplit)
            }
        }

        // If this split (not root) has only one child, unwrap it
        if splitView != rootSplitView && splitView.arrangedSubviews.count == 1 {
            guard let onlyChild = splitView.arrangedSubviews.first,
                  let grandparent = splitView.superview as? NSSplitView,
                  let splitIndex = grandparent.arrangedSubviews.firstIndex(of: splitView) else {
                return
            }

            Log.debug("🧹 Unwrapping single-child split view", category: "panes")

            // Remove the child from this split
            splitView.removeArrangedSubview(onlyChild)
            onlyChild.removeFromSuperview()

            // Remove this split from grandparent
            grandparent.removeArrangedSubview(splitView)
            splitView.removeFromSuperview()

            // Add the child directly to grandparent at the same position
            grandparent.insertArrangedSubview(onlyChild, at: splitIndex)

            // Remove from tracking
            allSplitViews.remove(splitView)
            pendingSizes.removeValue(forKey: splitView)
        }
    }

    @discardableResult
    func closeActivePane() -> Bool {
        guard panes.count > 1 else { return false }
        closePane(index: activePaneIndex)
        return true
    }

    @discardableResult
    func closePane(id: UUID) -> Bool {
        guard let index = panes.firstIndex(where: { $0.id == id }), panes.count > 1 else {
            return false
        }
        closePane(index: index)
        return true
    }

    @discardableResult
    func focusPane(id: UUID) -> Bool {
        guard let index = panes.firstIndex(where: { $0.id == id }) else { return false }
        setActivePane(index: index)
        return true
    }

    func setActivePane(index: Int) {
        guard index >= 0 && index < panes.count else {
            Log.error("⚠️ setActivePane: invalid index \(index), pane count: \(panes.count)", category: "panes")
            return
        }

        Log.debug("🎯 setActivePane: changing from \(activePaneIndex) to \(index)", category: "panes")

        // Unfocus previous pane
        if activePaneIndex < panes.count {
            panes[activePaneIndex].unfocus()
            if let paneView = panes[activePaneIndex].view {
                Log.debug("🎯 Removing active border from pane \(activePaneIndex)", category: "panes")
                addPaneBorder(to: paneView, isActive: false)
            }
        }

        // Focus new pane
        activePaneIndex = index
        panes[activePaneIndex].focus()
        if let paneView = panes[activePaneIndex].view {
            Log.debug("🎯 Adding active border to pane \(index)", category: "panes")
            addPaneBorder(to: paneView, isActive: true)
        }

        delegate?.paneSplitController(self, didActivatePane: panes[activePaneIndex], at: activePaneIndex)
    }

    func focusNextPane() {
        guard panes.count > 1 else {
            Log.debug("⌨️ focusNextPane: only 1 pane, skipping", category: "panes")
            return
        }
        let nextIndex = (activePaneIndex + 1) % panes.count
        Log.debug("⌨️ focusNextPane: moving from \(activePaneIndex) to \(nextIndex)", category: "panes")
        setActivePane(index: nextIndex)
    }

    func focusPreviousPane() {
        guard panes.count > 1 else {
            Log.debug("⌨️ focusPreviousPane: only 1 pane, skipping", category: "panes")
            return
        }
        let prevIndex = (activePaneIndex - 1 + panes.count) % panes.count
        Log.debug("⌨️ focusPreviousPane: moving from \(activePaneIndex) to \(prevIndex)", category: "panes")
        setActivePane(index: prevIndex)
    }

    private func addPaneBorder(to view: NSView, isActive: Bool) {
        // Remove existing border
        let existingBorders = view.subviews.filter { $0.identifier?.rawValue == "paneBorder" }
        Log.debug("🖼️ addPaneBorder: removing \(existingBorders.count) existing borders, isActive: \(isActive)", category: "panes")
        existingBorders.forEach { $0.removeFromSuperview() }

        // Only add border if there are multiple panes
        guard panes.count > 1 else {
            Log.debug("🖼️ Only one pane, skipping border", category: "panes")
            return
        }

        // Add new border
        let borderView = NSView()
        borderView.identifier = NSUserInterfaceItemIdentifier("paneBorder")
        borderView.wantsLayer = true

        let borderColor = isActive ?
            AppTheme.accent :                 // Blue for active
            Theme.shared.palette.surface0     // Dim for inactive

        borderView.layer?.borderColor = borderColor.cgColor
        borderView.layer?.borderWidth = isActive ? 2 : 1
        borderView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(borderView)
        Log.debug("🖼️ Added \(isActive ? "active" : "inactive") border to view", category: "panes")

        NSLayoutConstraint.activate([
            borderView.topAnchor.constraint(equalTo: view.topAnchor),
            borderView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            borderView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            borderView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        // Send border to back
        view.addSubview(borderView, positioned: .below, relativeTo: nil)
    }

    func getActivePaneTerminal() -> TerminalViewController? {
        guard activePaneIndex >= 0 && activePaneIndex < panes.count else { return nil }
        return panes[activePaneIndex].terminalViewController
    }

    var paneCount: Int {
        return panes.count
    }

    var activePane: PaneModel? {
        guard activePaneIndex >= 0 && activePaneIndex < panes.count else { return nil }
        return panes[activePaneIndex]
    }

    var activePaneID: UUID? {
        activePane?.id
    }

    func rebuildSplitView(for tab: TabModel) {
        Log.debug("🔧 rebuildSplitView called with \(tab.panes.count) panes", category: "panes")

        // Clear all existing content
        for arrangedSubview in rootSplitView.arrangedSubviews {
            rootSplitView.removeArrangedSubview(arrangedSubview)
            arrangedSubview.removeFromSuperview()
        }

        // Clear all nested split views
        allSplitViews.removeAll()
        allSplitViews.insert(rootSplitView)
        paneContainers.removeAll()
        paneCloseButtons.removeAll()
        paneHeaders.removeAll()
        pendingSizes.removeAll()

        // Update panes reference
        self.panes = tab.panes
        self.activePaneIndex = tab.activePaneIndex

        // Wrap every pane, in the tab's order
        var containers: [(id: String, view: NSView)] = []
        for (index, pane) in panes.enumerated() {
            if let paneView = pane.view {
                Log.debug("🔧 Adding pane \(index) (\(pane.paneType)) to split view", category: "panes")
                let container = wrapPaneInContainer(pane, paneView: paneView)
                containers.append((pane.id.uuidString.lowercased(), container))
                addPaneBorder(to: paneView, isActive: index == activePaneIndex)
            } else {
                Log.error("⚠️ Pane \(index) (\(pane.paneType)) has no view!", category: "panes")
            }
        }

        // Arranged as a restored tab was, or else in a flat row
        let restored = tab.restoredLayout?.pruned(to: Set(containers.map(\.id)))
        tab.restoredLayout = nil
        if let restored {
            arrange(restored, containers: containers)
        } else {
            containers.forEach { rootSplitView.addArrangedSubview($0.view) }
        }

        Log.debug("🔧 Split view now has \(rootSplitView.arrangedSubviews.count) arranged subviews", category: "panes")
        updatePaneCloseButtons()

        // Give the panes their restored sizes, now or at the first layout, or
        // distribute evenly
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if restored == nil {
                SplitLayoutManager.distributeEvenly(in: self.rootSplitView)
            } else {
                self.view.layoutSubtreeIfNeeded()
                self.applyPendingSizes()
            }
        }

        // Focus the active pane
        if activePaneIndex < panes.count {
            panes[activePaneIndex].focus()
        }
    }

    /// How the panes are split now, nil with none. The root split is always a
    /// row, so a tab stacked at the top is a root with one child; a split with
    /// one child is given as that child.
    var layout: PaneLayout? {
        let ids = Dictionary(uniqueKeysWithValues: paneContainers.map { ($1, $0.id.uuidString.lowercased()) })
        func node(_ view: NSView) -> PaneLayout? {
            guard let split = view as? NSSplitView else { return ids[view].map(PaneLayout.pane) }
            let children = split.arrangedSubviews.compactMap(node)
            if children.count < 2 { return children.first }
            let sizes = pendingSizes[split] ?? split.arrangedSubviews.map {
                Double(split.isVertical ? $0.frame.width : $0.frame.height)
            }
            return .split(split.isVertical ? .row : .column, children: children,
                          sizes: PaneLayout.normalized(sizes, count: children.count))
        }
        return node(rootSplitView)
    }

    /// Builds the splits of `layout`, whose panes are all in `containers`.
    /// Any it doesn't name go at the end of the root row, then evenly sized.
    private func arrange(_ layout: PaneLayout, containers: [(id: String, view: NSView)]) {
        let views = Dictionary(uniqueKeysWithValues: containers.map { ($0.id, $0.view) })
        func fill(_ split: NSSplitView, with children: [PaneLayout], sizes: [Double]) {
            for child in children {
                switch child {
                case .pane(let id):
                    if let view = views[id] { split.addArrangedSubview(view) }
                case .split(let direction, let children, let sizes):
                    let nested = createSplitView(isVertical: direction == .row)
                    nested.translatesAutoresizingMaskIntoConstraints = false
                    split.addArrangedSubview(nested)
                    fill(nested, with: children, sizes: sizes)
                }
            }
            pendingSizes[split] = sizes
        }

        if case .split(.row, let children, let sizes) = layout {
            fill(rootSplitView, with: children, sizes: sizes)
        } else {
            fill(rootSplitView, with: [layout], sizes: [1])
        }
        let named = Set(layout.paneIDs)
        let others = containers.filter { !named.contains($0.id) }
        if !others.isEmpty {
            others.forEach { rootSplitView.addArrangedSubview($0.view) }
            makePendingSizesEven(in: rootSplitView)
        }
    }

    /// A pane was added to `split`. Before the restored sizes are applied it
    /// has no size to share out, so this keeps the even split for then.
    private func makePendingSizesEven(in split: NSSplitView) {
        guard !pendingSizes.isEmpty else { return }
        pendingSizes[split] = PaneLayout.evenSizes(split.arrangedSubviews.count)
    }

    private func applyPendingSizes() {
        guard !pendingSizes.isEmpty, view.bounds.width > 0, view.bounds.height > 0 else { return }
        let sizes = pendingSizes
        pendingSizes = [:]
        func apply(to split: NSSplitView) {
            if let shares = sizes[split] {
                SplitLayoutManager.distribute(shares, in: split, minimum: Self.minPaneSize)
            }
            split.arrangedSubviews.compactMap { $0 as? NSSplitView }.forEach(apply)
        }
        apply(to: rootSplitView)
    }

    /// Appends `pane` as a new arranged subview of the root split, leaving any
    /// existing nested split subtrees untouched — so opening an editor beside a
    /// 2×2 grid keeps the grid intact instead of flattening it (unlike
    /// rebuildSplitView, which discards the nested tree). The caller is
    /// responsible for having already appended `pane` to the tab's model.
    func addPane(_ pane: PaneModel) {
        guard let paneView = pane.view else {
            Log.error("⚠️ addPane: pane (\(pane.paneType)) has no view!", category: "panes")
            return
        }

        panes.append(pane)
        let container = wrapPaneInContainer(pane, paneView: paneView)
        rootSplitView.addArrangedSubview(container)
        makePendingSizesEven(in: rootSplitView)
        updatePaneCloseButtons()
        // setActivePane paints the active border on the new pane and clears the
        // old one; calling addPaneBorder(isActive:false) afterward would wrongly
        // overwrite that with an inactive border, so let setActivePane own it.
        setActivePane(index: panes.count - 1)

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            SplitLayoutManager.distributeEvenly(in: self.rootSplitView)
        }
    }
}

// MARK: - ClickableContainerView
class ClickableContainerView: NSView, NSGestureRecognizerDelegate {
    var onMouseDown: (() -> Void)?
    private var clickGestureRecognizer: NSClickGestureRecognizer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupGestureRecognizer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupGestureRecognizer()
    }

    private func setupGestureRecognizer() {
        let clickRecognizer = NSClickGestureRecognizer(target: self, action: #selector(handleClick(_:)))
        clickRecognizer.delaysPrimaryMouseButtonEvents = false
        clickRecognizer.delegate = self
        self.addGestureRecognizer(clickRecognizer)
        self.clickGestureRecognizer = clickRecognizer
    }

    // Activation runs solely through the click gesture recognizer. It fires even
    // when the click lands on the pane's content subview (which fills the
    // container and would otherwise swallow mouseDown), so a separate mouseDown
    // override only double-fired setActivePane without covering any new case.
    @objc private func handleClick(_ recognizer: NSClickGestureRecognizer) {
        onMouseDown?()
    }

    // The recognizer spans the whole container, so it also sees clicks that
    // land on any control inside the pane (the close button, the diff view's
    // Open File and conflict buttons). It recognizes on mouse-up and AppKit
    // then withholds that mouse-up from the control, so a button highlights
    // but its action never fires. Bow out when the click starts on a control,
    // activating the pane directly since the recognizer won't fire for it.
    func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldAttemptToRecognizeWith event: NSEvent
    ) -> Bool {
        guard let superview else { return true }
        var view = hitTest(superview.convert(event.locationInWindow, from: nil))
        while let current = view, current !== self {
            if current is NSControl {
                onMouseDown?()
                return false
            }
            view = current.superview
        }
        return true
    }
}

/// A pane's header and the constraints that switch between showing it (the
/// pane below it, the close button inside it) and not.
private final class PaneHeader {
    let view: PaneHeaderView
    let paneBelowHeader: NSLayoutConstraint
    let paneAtTop: NSLayoutConstraint
    var closeAtTop: NSLayoutConstraint?
    var closeInHeader: NSLayoutConstraint?

    init(view: PaneHeaderView, paneBelowHeader: NSLayoutConstraint, paneAtTop: NSLayoutConstraint) {
        self.view = view
        self.paneBelowHeader = paneBelowHeader
        self.paneAtTop = paneAtTop
    }
}

/// "#482  reviewer" above a pane in a split tab, and a task pane's id, role,
/// and status ("#482  tk3f9.2  reviewer   working"). Hover shows what its agent
/// is doing and what it's for, and the full id over the short one, or anywhere
/// when neither is known; a click focuses the pane, as anywhere in it. A lead's status opens a menu of
/// what it leads, and a queue worker's "led by …" goes to its lead.
final class PaneHeaderView: NSView {
    static let height: CGFloat = 24
    private static let popoverMaxHeight: CGFloat = 480

    var onGo: ((PaneTaskTag.Target) -> Void)?
    /// Shows a menu under a view. Tests replace it.
    var popUp: (NSMenu, NSView) -> Void = { menu, anchor in
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + 4 : -4), in: anchor)
    }

    private let label = NSTextField(labelWithString: "")
    private let ledByLabel = PaneHeaderLink(labelWithString: "")
    private let statusLabel = PaneHeaderLink(labelWithString: "")
    /// "Sandboxed · listed hosts · 2 refused". A click shows what that means, and
    /// the hosts it was refused.
    private let sandboxBadge = LinkLabelButton(title: "", target: nil, action: nil)
    private(set) var sandboxPopover: NSPopover?
    private var refusals = Refusals()
    private var sandboxInfo = ""
    private var idTip = ""
    private var idWidth: CGFloat = 0
    /// What the pane's agent is doing and what it's for (`AgentWork.lines`).
    var work = "" {
        didSet { if work != oldValue { showTooltips() } }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.shared.palette.mantle.cgColor
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.maximumNumberOfLines = 1
        ledByLabel.font = NSFont.systemFont(ofSize: 11)
        ledByLabel.lineBreakMode = .byTruncatingTail
        // Cut before the pane's own name and role.
        ledByLabel.setContentCompressionResistancePriority(.defaultHigh - 1, for: .horizontal)
        let leading = NSStackView(views: [label, ledByLabel])
        leading.spacing = 6
        leading.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leading)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        sandboxBadge.isBordered = false
        sandboxBadge.target = self
        sandboxBadge.action = #selector(toggleSandboxInfo)
        sandboxBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        // A stack, so a hidden or empty one takes no room.
        let trailing = NSStackView(views: [sandboxBadge, statusLabel])
        trailing.spacing = 8
        trailing.setHuggingPriority(.required, for: .horizontal)
        trailing.translatesAutoresizingMaskIntoConstraints = false
        addSubview(trailing)
        NSLayoutConstraint.activate([
            leading.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            leading.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -8),
            leading.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -38),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(shortID: String, name: String?, fullID: String, task: PaneTaskTag? = nil,
                sandbox: PaneLaunch.SandboxState? = nil, refusals: Refusals = Refusals()) {
        self.refusals = refusals
        let text = NSMutableAttributedString(string: "#\(shortID)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: AppTheme.mutedText
        ])
        if let title = [task?.title, name].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            text.append(NSAttributedString(string: "  \(title)", attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: AppTheme.primaryText
            ]))
        }
        if let role = task?.role, !role.isEmpty {
            text.append(NSAttributedString(string: "  \(role)", attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: AppTheme.mutedText
            ]))
        }
        label.attributedStringValue = text
        statusLabel.stringValue = task?.status ?? ""
        statusLabel.isHidden = statusLabel.stringValue.isEmpty
        let leads = task?.leads ?? []
        statusLabel.toolTip = leads.isEmpty ? nil : "Show what this pane leads"
        statusLabel.onClick = leads.isEmpty ? nil : { [weak self] in self?.showMenu(of: leads) }
        ledByLabel.stringValue = task?.ledBy.map { "led by \($0.label)" } ?? ""
        ledByLabel.isHidden = task?.ledBy == nil
        ledByLabel.textColor = AppTheme.mutedText
        ledByLabel.toolTip = task?.ledBy.map { "Go to the lead: \($0.label)" }
        ledByLabel.onClick = task?.ledBy.map { lead in { [weak self] in self?.onGo?(.pane(lead.paneID)) } }
        sandboxBadge.isHidden = sandbox == nil
        sandboxBadge.attributedTitle = NSAttributedString(
            string: sandbox.map { Self.sandboxLabel($0, refusals) } ?? "",
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: Theme.shared.current.blue
            ])
        sandboxInfo = sandbox.map(Self.sandboxAbout) ?? ""
        sandboxBadge.toolTip = sandbox == nil ? nil
            : sandboxInfo + (refusals.hosts.isEmpty ? "" : "\nClick to see the hosts it was refused.")
        statusLabel.textColor = task.map { Self.color(for: $0.tone) } ?? AppTheme.mutedText
        idWidth = ceil(NSAttributedString(string: "#\(shortID)", attributes: text.attributes(at: 0, effectiveRange: nil)).size().width)
        idTip = "Pane id \(fullID)"
        showTooltips()
        layer?.backgroundColor = Theme.shared.palette.mantle.cgColor
    }

    private func showTooltips() {
        let tip = work.isEmpty ? idTip : work
        if toolTip != tip { toolTip = tip }
        label.removeAllToolTips()
        // The short id keeps its own.
        if !work.isEmpty {
            label.addToolTip(NSRect(x: 0, y: 0, width: idWidth, height: Self.height), owner: self, userData: nil)
        }
    }

    /// How far its network goes, and how many hosts it was refused.
    static func sandboxLabel(_ sandbox: PaneLaunch.SandboxState, _ refusals: Refusals) -> String {
        "Sandboxed · " + (!sandbox.allowNetwork ? "offline" : sandbox.hosts == nil ? "open network" : "listed hosts")
            + (refusals.hosts.isEmpty ? "" : " · \(refusals.hosts.count) refused")
    }

    /// Where a sandboxed pane can write, what it can read, and its network.
    static func sandboxAbout(_ sandbox: PaneLaunch.SandboxState) -> String {
        let network = if !sandbox.allowNetwork {
            "offline."
        } else if let hosts = sandbox.hosts {
            hosts.isEmpty ? "listed hosts. It can reach no host: allow_hosts is empty."
                : "listed hosts. It can reach only: \(hosts.joined(separator: ", "))."
        } else {
            "open. It can reach any host, and this machine's localhost."
        }
        return "Runs in a sandbox: writes only in \(sandbox.workspace.map { $0 + ", " } ?? "")temporary folders, "
            + "caches, agents' folders and any extra_rw folders. Can't read the keychain or folders such as ~/.ssh, "
            + "but can read the rest of your files, agent logins included.\n"
            + "Network: " + network
    }

    @objc private func toggleSandboxInfo() {
        if let sandboxPopover, sandboxPopover.isShown { return sandboxPopover.close() }
        let text = NSTextField(wrappingLabelWithString: sandboxInfo)
        text.font = NSFont.systemFont(ofSize: 12)
        text.preferredMaxLayoutWidth = 380
        let stack = NSStackView(views: [text])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        if !refusals.hosts.isEmpty {
            stack.setCustomSpacing(14, after: text)
            let heading = NSTextField(labelWithString: "Hosts it was refused")
            heading.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
            stack.addArrangedSubview(heading)
            let list = RefusedHostsView(refusals, fontSize: 12)
            stack.addArrangedSubview(list)
            list.widthAnchor.constraint(equalToConstant: 380).isActive = true
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = FlippedView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            text.widthAnchor.constraint(equalToConstant: 380)
        ])
        let size = content.fittingSize
        let controller = NSViewController()
        controller.view = content
        controller.preferredContentSize = size
        if size.height > Self.popoverMaxHeight {  // up to 50 hosts
            content.frame.size = size
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.documentView = content
            controller.view = scroll
            controller.preferredContentSize = NSSize(width: size.width, height: Self.popoverMaxHeight)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        sandboxPopover = popover
        popover.show(relativeTo: sandboxBadge.bounds, of: sandboxBadge, preferredEdge: .maxY)
    }

    private func showMenu(of leads: [PaneTaskTag.Led]) {
        let menu = NSMenu()
        for led in leads {
            let item = NSMenuItem(title: "\(led.title) · \(led.state)", action: #selector(goToLed(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = led.target
            menu.addItem(item)
        }
        popUp(menu, statusLabel)
    }

    @objc private func goToLed(_ item: NSMenuItem) {
        if let target = item.representedObject as? PaneTaskTag.Target { onGo?(target) }
    }
}

/// Text in a pane's header that a click does something with, while it has an `onClick`.
final class PaneHeaderLink: NSTextField {
    var onClick: (() -> Void)? {
        didSet {
            setAccessibilityRole(onClick == nil ? .staticText : .button)
            window?.invalidateCursorRects(for: self)
        }
    }

    override func resetCursorRects() {
        if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {
        if onClick == nil { super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let onClick else { return super.mouseUp(with: event) }
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return onClick != nil
    }
}

/// The popup's text, from the top when it scrolls.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

extension PaneHeaderView: NSViewToolTipOwner {
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        idTip
    }

    /// Working is yellow, waiting on the lead or reported is blue, accepted or
    /// exited 0 is green, and a failure or a worker that needs you is red.
    static func color(for tone: TaskTone) -> NSColor {
        let theme = Theme.shared.current
        switch tone {
        case .quiet: return AppTheme.mutedText
        case .active: return theme.yellow
        case .waiting: return theme.blue
        case .good: return theme.green
        case .bad, .attention: return theme.red
        }
    }
}

final class PaneCloseButton: NSButton {
    weak var pane: PaneModel?

    init() {
        super.init(frame: .zero)
        title = ""
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Pane")
        imagePosition = .imageOnly
        bezelStyle = .rounded
        isBordered = false
        contentTintColor = AppTheme.primaryText
        toolTip = "Close Pane"
        wantsLayer = true
        layer?.backgroundColor = Theme.shared.palette.surface0.withAlphaComponent(0.9).cgColor
        layer?.cornerRadius = 5
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // The terminal underneath claims an I-beam cursor for its whole surface;
    // without an explicit rect the X inherits it and reads as dead UI.
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

// MARK: - NSSplitViewDelegate
extension PaneSplitController: NSSplitViewDelegate {
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        return false // Don't allow collapsing panes
    }

    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        return true // Allow all panes to resize
    }

    /// Minimum width/height for a single pane.
    static let minPaneSize: CGFloat = 100

    /// The per-pane reservation, scaled down when the split is too narrow to
    /// give every pane the full minimum. Without the scaling, min (leading ×
    /// 100) can exceed max (total − trailing × 100) for any split narrower
    /// than paneCount × 100pt, and NSSplitView's behavior on an inverted
    /// min/max range is undefined.
    private func paneReservation(in splitView: NSSplitView) -> CGFloat {
        let totalSize = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        let paneCount = max(1, splitView.arrangedSubviews.count)
        return min(Self.minPaneSize, totalSize / CGFloat(paneCount))
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        // Reserve minPaneSize for every pane on the leading side of this divider,
        // not just one — otherwise dragging a later divider left can squeeze the
        // earlier panes below the minimum.
        let leadingPanes = CGFloat(dividerIndex + 1)
        return max(proposedMinimumPosition, leadingPanes * paneReservation(in: splitView))
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        let totalSize = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        // Reserve minPaneSize for every pane on the trailing side of this divider.
        // With 3+ panes, reserving for only one lets divider 0 crush the rest.
        let trailingPanes = CGFloat(splitView.arrangedSubviews.count - (dividerIndex + 1))
        return min(proposedMaximumPosition, totalSize - trailingPanes * paneReservation(in: splitView))
    }
}
