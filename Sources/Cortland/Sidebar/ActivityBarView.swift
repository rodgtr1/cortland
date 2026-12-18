import Cocoa

protocol ActivityBarDelegate: AnyObject {
    func activityBar(_ activityBar: ActivityBarView, didSelectPanel panel: SidebarPanel)
    func activityBarDidToggleSidebar(_ activityBar: ActivityBarView)
    /// An extension panel's icon was clicked while it was not selected.
    func activityBar(_ activityBar: ActivityBarView, didSelectExtensionPanel extensionID: String)
}

enum SidebarPanel: String, CaseIterable {
    case files = "Files"
    case agents = "Agents"
    case search = "Search"
    case changes = "Changes"
    /// The work queue (docs/queue.md): shown only while `[queue] enabled`.
    case queue = "Queue"

    /// Resolves a persisted or configured panel name (case-insensitive).
    /// Legacy "git" and "worktrees" names map to `.changes`.
    static func fromPersistedName(_ raw: String) -> SidebarPanel? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "files": return .files
        case "agents": return .agents
        case "search": return .search
        case "changes", "git", "worktrees": return .changes
        case "queue": return .queue
        default: return nil
        }
    }

    var icon: String {
        switch self {
        case .files: return "folder"
        case .changes: return "arrow.branch"
        case .search: return "magnifyingglass"
        case .agents: return "sparkles"
        case .queue: return "checklist"
        }
    }

    /// Tooltip shortcut hint, or "" when the panel has no key binding yet.
    var shortcut: String {
        switch self {
        case .files: return "⌘⇧E"
        case .changes: return "⌘⇧G"
        case .search: return "⌘⇧F"
        case .agents: return "⌘⇧A"
        case .queue: return "⌃⇧Q"
        }
    }

    /// The Codicon (VS Code icon font) name backing this panel's icon.
    var codiconName: String {
        switch self {
        case .files: return "folder"
        case .search: return "search"
        case .changes: return "source-control"
        case .agents: return "sparkle"
        case .queue: return "checklist"
        }
    }

    /// This panel's icon as a tinted template image. Returns nil to fall back
    /// to `icon` (an SF Symbol) for Agents.
    func customImage(pointSize: CGFloat) -> NSImage? {
        if self == .agents || self == .queue { return nil }
        return SidebarIcons.codicon(codiconName, pointSize: pointSize)
    }
}

class ActivityBarView: NSView {
    weak var delegate: ActivityBarDelegate?

    private var selectedPanel: SidebarPanel = .files
    /// Set while an extension panel's icon is the selected one; `selectedPanel`
    /// then holds the last built-in panel but is not highlighted.
    private(set) var selectedExtensionID: String?
    private var buttons: [NSButton] = []
    /// Extension panel icons, drawn after the built-in ones.
    private var extensionButtons: [NSButton] = []
    /// The extension ids behind `extensionButtons`, in the same order.
    private(set) var extensionPanelIDs: [String] = []
    private var agentsBadge: NSTextField?
    private var queueBadge: NSTextField?
    /// `[queue] enabled`: the Queue icon shows only while it's on.
    var queueEnabled = true {
        didSet {
            guard queueEnabled != oldValue else { return }
            if !queueEnabled { updateQueueBadge(count: 0) }
            needsLayout = true
        }
    }
    /// A one-pixel rule down the trailing edge, so the icon column reads as
    /// separate from the sidebar panel (or the terminal) beside it.
    private let trailingRule = NSView()
    private var themeObserver: ThemeObserver?
    private let buttonSize: CGFloat = 40
    private let buttonSpacing: CGFloat = 4
    var topInset: CGFloat = 8 {
        didSet {
            needsLayout = true
        }
    }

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
        trailingRule.wantsLayer = true
        trailingRule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(trailingRule)
        NSLayoutConstraint.activate([
            trailingRule.topAnchor.constraint(equalTo: topAnchor),
            trailingRule.bottomAnchor.constraint(equalTo: bottomAnchor),
            trailingRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            trailingRule.widthAnchor.constraint(equalToConstant: 1)
        ])
        applyBackground(enableBlur: true) // Default to blur enabled
        createActivityButtons()
        themeObserver = ThemeObserver { [weak self] in self?.applyThemeColors() }
    }

    private func applyThemeColors() {
        applyBackground(enableBlur: true)
        updateSelectedButton(panel: selectedPanel)
        agentsBadge?.layer?.backgroundColor = Theme.shared.current.red.cgColor
        queueBadge?.layer?.backgroundColor = Theme.shared.current.red.cgColor
    }

    func applyBackground(enableBlur: Bool) {
        // Activity bar is always opaque (no blur)
        let bgColor = Theme.shared.current.windowBackground
        layer?.backgroundColor = bgColor.cgColor
        layer?.isOpaque = true
        trailingRule.layer?.backgroundColor = Theme.shared.palette.surface0.cgColor
    }

    private func createActivityButtons() {
        let panels = SidebarPanel.allCases

        for (index, panel) in panels.enumerated() {
            let button = createActivityButton(for: panel, at: index)
            buttons.append(button)
            addSubview(button)
        }

        // Select Files panel by default
        updateSelectedButton(panel: .files)
    }

    private func createActivityButton(for panel: SidebarPanel, at index: Int) -> NSButton {
        // Position from top so icons line up with the terminal content below the tabs.
        let offsetFromTop = topInset + CGFloat(index) * (buttonSize + buttonSpacing) + buttonSpacing
        let y = bounds.height - offsetFromTop - buttonSize
        let x = (48 - buttonSize) / 2 // Center in 48px width

        let button = NSButton(frame: NSRect(x: x, y: y, width: buttonSize, height: buttonSize))
        button.bezelStyle = .circular
        button.isBordered = false
        button.wantsLayer = true

        // Prefer a bundled custom icon; otherwise fall back to the SF Symbol.
        // SF Symbols at pointSize 20 render a visibly larger box than a literal
        // 20pt image, so custom icons use a larger size to match their weight.
        if let custom = panel.customImage(pointSize: 24) {
            button.image = custom
        } else if let image = NSImage(systemSymbolName: panel.icon, accessibilityDescription: panel.rawValue) {
            // Tuned to visually match the 24pt Codicons next to it (SF Symbol
            // point size renders a larger box than an equivalent template image).
            let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)
            button.image = image.withSymbolConfiguration(config)
        } else {
            // Fallback to text if SF Symbol not available
            button.title = String(panel.rawValue.first ?? "?")
            button.font = NSFont.systemFont(ofSize: 16, weight: .medium)
        }

        button.target = self
        button.action = #selector(activityButtonClicked(_:))
        button.tag = index

        // Add tooltip (omit the parens when the panel has no shortcut yet)
        button.toolTip = panel.shortcut.isEmpty
            ? panel.rawValue
            : "\(panel.rawValue) (\(panel.shortcut))"

        // Style button
        styleButton(button, isSelected: false)

        return button
    }

    private func styleButton(_ button: NSButton, isSelected: Bool) {
        button.layer?.backgroundColor = NSColor.clear.cgColor
        button.layer?.borderWidth = 0
        button.layer?.borderColor = NSColor.clear.cgColor

        if isSelected {
            button.contentTintColor = Theme.shared.current.primaryText
        } else {
            button.contentTintColor = Theme.shared.current.secondaryText
        }

        button.layer?.cornerRadius = 0
    }

    @objc private func activityButtonClicked(_ sender: NSButton) {
        let panel = SidebarPanel.allCases[sender.tag]

        if selectedExtensionID == nil && selectedPanel == panel {
            // Toggle sidebar if same panel clicked
            delegate?.activityBarDidToggleSidebar(self)
        } else {
            // Switch to new panel
            selectedExtensionID = nil
            selectedPanel = panel
            updateSelectedButton(panel: panel)
            delegate?.activityBar(self, didSelectPanel: panel)
        }
    }

    private func updateSelectedButton(panel: SidebarPanel) {
        selectedPanel = panel

        for (index, button) in buttons.enumerated() {
            let isSelected = selectedExtensionID == nil && (index == SidebarPanel.allCases.firstIndex(of: panel))
            styleButton(button, isSelected: isSelected)
        }
        for (index, button) in extensionButtons.enumerated() {
            styleButton(button, isSelected: extensionPanelIDs[safe: index] == selectedExtensionID)
        }
    }

    func selectPanel(_ panel: SidebarPanel) {
        selectedExtensionID = nil
        updateSelectedButton(panel: panel)
    }

    // MARK: - Extension panels

    /// Highlights an extension panel's icon. Ignored for an id with no icon.
    func selectExtensionPanel(_ extensionID: String) {
        guard extensionPanelIDs.contains(extensionID) else { return }
        selectedExtensionID = extensionID
        updateSelectedButton(panel: selectedPanel)
    }

    /// Replaces the extension icons with one per entry, in order. Pass the
    /// result of `InstalledExtension.panelExtensions`. When the selected
    /// extension's icon goes away, Files becomes the selected icon.
    func setExtensionPanels(_ extensions: [InstalledExtension]) {
        let entries = extensions.compactMap { ext in ext.manifest.panel.map { (id: ext.id, panel: $0) } }

        extensionButtons.forEach { $0.removeFromSuperview() }
        extensionButtons = []
        extensionPanelIDs = entries.map(\.id)

        for (offset, entry) in entries.enumerated() {
            let button = NSButton(frame: .zero)
            button.bezelStyle = .circular
            button.isBordered = false
            button.wantsLayer = true
            if let fileImage = Self.extensionIconImage(at: entry.panel.iconURL) {
                button.image = fileImage
            } else {
                let image = NSImage(systemSymbolName: entry.panel.icon, accessibilityDescription: entry.panel.title)
                    ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: entry.panel.title)
                let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)
                button.image = image?.withSymbolConfiguration(config)
            }
            button.target = self
            button.action = #selector(extensionButtonClicked(_:))
            button.tag = offset
            button.toolTip = entry.panel.title
            extensionButtons.append(button)
            addSubview(button)
        }

        if let selected = selectedExtensionID, !extensionPanelIDs.contains(selected) {
            selectedExtensionID = nil
            selectedPanel = .files
        }
        updateSelectedButton(panel: selectedPanel)
        needsLayout = true
    }

    /// An extension's own icon file as a template image (tinted like the
    /// built-in icons), scaled to fit the icon box. Nil for no file or one
    /// that does not load, so the caller falls back to a symbol.
    static func extensionIconImage(at url: URL?, box: CGFloat = 24) -> NSImage? {
        guard let url, let image = NSImage(contentsOf: url),
              image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = box / max(image.size.width, image.size.height)
        image.size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.isTemplate = true
        return image
    }

    @objc private func extensionButtonClicked(_ sender: NSButton) {
        guard let id = extensionPanelIDs[safe: sender.tag] else { return }
        if selectedExtensionID == id {
            delegate?.activityBarDidToggleSidebar(self)
        } else {
            selectExtensionPanel(id)
            delegate?.activityBar(self, didSelectExtensionPanel: id)
        }
    }

    /// Test hook: the extension icons' tooltips, in order.
    var _extensionButtonToolTips: [String] { extensionButtons.map { $0.toolTip ?? "" } }

    /// Shows a count badge on the Agents icon for agents waiting for input.
    func updateAgentsBadge(count: Int) {
        guard count > 0 else {
            agentsBadge?.removeFromSuperview()
            agentsBadge = nil
            return
        }

        let badge: NSTextField
        if let existing = agentsBadge {
            badge = existing
        } else {
            badge = NSTextField(labelWithString: "")
            badge.font = NSFont.systemFont(ofSize: 9, weight: .bold)
            badge.textColor = .white
            badge.alignment = .center
            badge.wantsLayer = true
            badge.layer?.backgroundColor = Theme.shared.current.red.cgColor
            badge.layer?.cornerRadius = 7
            addSubview(badge)
            agentsBadge = badge
        }

        badge.stringValue = count > 9 ? "9+" : "\(count)"
        positionAgentsBadge()
    }

    private func positionAgentsBadge() {
        guard let badge = agentsBadge,
              let agentsIndex = SidebarPanel.allCases.firstIndex(of: .agents),
              let button = buttons[safe: agentsIndex] else { return }

        let size: CGFloat = 14
        badge.frame = NSRect(
            x: button.frame.maxX - size + 2,
            y: button.frame.maxY - size + 2,
            width: size,
            height: size
        )
    }

    /// Shows a count badge on the Queue icon: queue items that need you plus
    /// plans agents proposed (QueuePanel.attention).
    func updateQueueBadge(count: Int) {
        guard count > 0, queueEnabled else {
            queueBadge?.removeFromSuperview()
            queueBadge = nil
            return
        }
        let badge: NSTextField
        if let existing = queueBadge {
            badge = existing
        } else {
            badge = NSTextField(labelWithString: "")
            badge.font = NSFont.systemFont(ofSize: 9, weight: .bold)
            badge.textColor = .white
            badge.alignment = .center
            badge.wantsLayer = true
            badge.layer?.backgroundColor = Theme.shared.current.red.cgColor
            badge.layer?.cornerRadius = 7
            addSubview(badge)
            queueBadge = badge
        }
        badge.stringValue = count > 9 ? "9+" : "\(count)"
        positionQueueBadge()
    }

    /// Test hook: the Queue badge's text, nil when none shows.
    var _queueBadgeText: String? { queueBadge?.stringValue }
    /// Test hook: whether the Queue icon shows.
    var _queueButtonShown: Bool {
        guard let i = SidebarPanel.allCases.firstIndex(of: .queue), let b = buttons[safe: i] else { return false }
        return !b.isHidden
    }

    private func positionQueueBadge() {
        guard let badge = queueBadge, let index = SidebarPanel.allCases.firstIndex(of: .queue),
              let button = buttons[safe: index] else { return }
        let size: CGFloat = 14
        badge.frame = NSRect(x: button.frame.maxX - size + 2, y: button.frame.maxY - size + 2, width: size, height: size)
    }

    override func layout() {
        super.layout()

        if let i = SidebarPanel.allCases.firstIndex(of: .queue) { buttons[safe: i]?.isHidden = !queueEnabled }
        // Reposition buttons if view size changed
        for (index, button) in (buttons + extensionButtons).filter({ !$0.isHidden }).enumerated() {
            // Position from top so icons line up with the terminal content below the tabs.
            let offsetFromTop = topInset + CGFloat(index) * (buttonSize + buttonSpacing) + buttonSpacing
            let y = bounds.height - offsetFromTop - buttonSize
            let x = (bounds.width - buttonSize) / 2
            button.frame = NSRect(x: x, y: y, width: buttonSize, height: buttonSize)
        }

        positionAgentsBadge()
        positionQueueBadge()
    }
}
