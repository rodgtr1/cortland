import Cocoa
@preconcurrency import UserNotifications

class PreferencesWindowController: NSWindowController {
    private var config: Config
    private weak var mainWindowController: MainWindowController?

    // UI Elements
    private var contentView: NSView!
    private var tabViewController: PreferencesTabViewController!
    private var themeObserver: ThemeObserver?

    /// One size for every pane. Each tab's view controller reports this as its
    /// preferredContentSize, so switching tabs never resizes the window — the
    /// old NSTabView let wide panes (Approvals, Notifications) grow the window
    /// on selection while seven top tabs truncated their labels.
    static let paneSize = NSSize(width: 560, height: 500)
    static let selectedTabDefaultsKey = "PreferencesSelectedTab"

    // General Tab
    private var themePopup: NSPopUpButton!
    private var opacitySlider: NSSlider!
    private var opacityLabel: NSTextField!
    private var blurCheckbox: NSButton!
    private var restoreSessionCheckbox: NSButton!
    private var confirmCloseCheckbox: NSButton!
    private var rawConfigButton: NSButton!
    private var arcadeEnabledCheckbox: NSButton!

    // Terminal Tab
    private var fontFamilyPopup: NSPopUpButton!
    private var fontSizeSlider: NSSlider!
    private var fontSizeLabel: NSTextField!
    private var boldIsBrightCheckbox: NSButton!
    private var paddingSlider: NSSlider!
    private var paddingLabel: NSTextField!
    private var cursorShapePopup: NSPopUpButton!
    private var cursorBlinkCheckbox: NSButton!
    private var scrollbackField: NSTextField!
    /// What the scrollback field showed before any typing.
    private var shownScrollback = 0
    private var shellIntegrationStatusLabel: NSTextField!
    private var shellIntegrationButton: NSButton!

    // Editor Tab
    private var fileOpenModePopup: NSPopUpButton!
    private var editorFontFamilyPopup: NSPopUpButton!
    private var editorFontSizeSlider: NSSlider!
    private var editorFontSizeLabel: NSTextField!
    private var diffFontSizeSlider: NSSlider!
    private var diffFontSizeLabel: NSTextField!
    private var sidebarFontSizeSlider: NSSlider!
    private var sidebarFontSizeLabel: NSTextField!
    private var wordWrapCheckbox: NSButton!
    private var liveReloadCheckbox: NSButton!
    private var markdownReadModeCheckbox: NSButton!
    private var showHiddenFilesCheckbox: NSButton!
    /// Preferences > Agents, per agent: the three facts, missing skills,
    /// what to do, and what the last Install or Reinstall did.
    private var agentFactsLabels: [AgentIntegrationInstaller.AgentID: NSTextField] = [:]
    private var agentMissingSkillsLabels: [AgentIntegrationInstaller.AgentID: NSTextField] = [:]
    private var agentGuidanceLabels: [AgentIntegrationInstaller.AgentID: NSTextField] = [:]
    private var agentResultLabels: [AgentIntegrationInstaller.AgentID: NSTextField] = [:]
    private var agentInstallButtons: [AgentIntegrationInstaller.AgentID: NSButton] = [:]
    private var agentRemoveButtons: [AgentIntegrationInstaller.AgentID: NSButton] = [:]
    var agentInstallLog = AgentInstallLog()

    // About Tab
    let diagnostics = Diagnostics()
    private var aboutVersionLabel: NSTextField!
    private var aboutInstallLabel: NSTextField!
    private var aboutRendererLabel: NSTextField!
    /// The report as a table, one row per check (Linux's About).
    private var aboutReportRows: NSStackView!
    private var aboutCopyButton: NSButton!
    private var aboutRefreshButton: NSButton!
    private var aboutSummaryLabel: NSTextField!
    private var aboutCopiedLabel: NSTextField!
    private var showChangesOnAgentDonePopup: NSPopUpButton!
    private var delegateSkillCheckbox: NSButton!
    private var delegateSkillUserCopyLabel: NSTextField!
    private var secondOpinionSkillCheckbox: NSButton!
    private var secondOpinionSkillUserCopyLabel: NSTextField!
    /// `[alarm] enabled`, and the warnings ignored (`RiskCenter`).
    private var alarmEnabledCheckbox: NSButton!
    private var queueEnabledCheckbox: NSButton!
    private var queueMaxRunningTitle: NSTextField!
    private var queueMaxRunningSlider: NSSlider!
    private var queueMaxRunningLabel: NSTextField!
    private var queueReviewTitle: NSTextField!
    private var queueReviewPopup: NSPopUpButton!
    private var sandboxEnabledCheckbox: NSButton!
    private var sandboxAutoApproveCheckbox: NSButton!
    private var sandboxNetworkCheckbox: NSButton!
    /// Where a changed setting is saved. A test points it elsewhere.
    var configPath = "~/.config/cortland/config.toml"
    private var riskIgnoredHeading: NSTextField!
    private var riskIgnoredError: NSTextField!
    private let riskIgnoredStack = NSStackView()

    // Approvals Tab
    private var approvalModePopup: NSPopUpButton!
    private var autoAllowField: NSTextField!
    private var alwaysAskField: NSTextField!
    private var worktreeAutoApproveCheckbox: NSButton!

    // Notifications Tab
    private var notificationsEnabledCheckbox: NSButton!
    private var notifyNeedsInputCheckbox: NSButton!
    private var notifyFinishedCheckbox: NSButton!
    private var notifyCommandFailedCheckbox: NSButton!
    private var notifyLongCommandCheckbox: NSButton!
    private var longCommandThresholdField: NSTextField!
    private var backgroundGraceField: NSTextField!

    private let remoteAgent: RemoteAgent

    init(config: Config, mainWindowController: MainWindowController? = nil, remoteAgent: RemoteAgent = .shared) {
        self.config = config
        self.remoteAgent = remoteAgent
        self.mainWindowController = mainWindowController

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )

        super.init(window: window)

        setupWindow()
        setupUI()
        loadCurrentSettings()

        themeObserver = ThemeObserver { [weak self] in self?.applyThemeColors() }
        NotificationCenter.default.addObserver(self, selector: #selector(hostApprovalModeChanged), name: .hostApprovalModeChanged, object: nil)
    }

    /// Re-theme the Preferences window itself when the theme changes (e.g. the
    /// user picks a theme from the General tab while this window is open).
    private func applyThemeColors() {
        window?.backgroundColor = AppTheme.windowBackground
        contentView?.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        // Default every label to primary, then restore the secondary value
        // labels. Recolor per pane (not just contentView) because the tab
        // controller detaches unselected panes from the view hierarchy.
        for item in tabViewController.tabViewItems {
            guard let paneView = item.viewController?.view else { continue }
            paneView.wantsLayer = true
            paneView.layer?.backgroundColor = AppTheme.windowBackground.cgColor
            repaintBackgrounds(in: paneView)
            recolorLabels(in: paneView, color: AppTheme.primaryText)
        }
        [opacityLabel, fontSizeLabel, editorFontSizeLabel, diffFontSizeLabel, sidebarFontSizeLabel, queueMaxRunningLabel,
         shellIntegrationStatusLabel].forEach {
            $0?.textColor = AppTheme.secondaryText
        }
        agentFactsLabels.values.forEach { $0.textColor = AppTheme.secondaryText }
        // The guidance, missing-skills and result lines carry their own colours.
        updateAgentIntegrationStatuses()
    }

    /// Repaint the container backgrounds a live theme switch would otherwise
    /// miss. Each pane is a scroll view whose own `backgroundColor`, clip view,
    /// and flipped document view were coloured once at setup — recolouring only
    /// the pane's outer layer left that scrolled area showing the old theme (a
    /// white body under a dark toolbar). Walks the whole subtree so nested
    /// scroll views repaint too.
    private func repaintBackgrounds(in view: NSView) {
        if let scroll = view as? NSScrollView {
            scroll.backgroundColor = AppTheme.windowBackground
            scroll.layer?.backgroundColor = AppTheme.windowBackground.cgColor
            scroll.contentView.backgroundColor = AppTheme.windowBackground
            scroll.documentView?.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        }
        for sub in view.subviews {
            repaintBackgrounds(in: sub)
        }
    }

    private func recolorLabels(in view: NSView?, color: NSColor) {
        guard let view else { return }
        for sub in view.subviews {
            if let label = sub as? NSTextField, !label.isEditable, !label.drawsBackground {
                label.textColor = color
            }
            recolorLabels(in: sub, color: color)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupWindow() {
        guard let window = window else { return }

        window.title = "Preferences"
        window.delegate = self
        window.titlebarAppearsTransparent = false
        // Fixed width so the toolbar tabs and panes always fit; only the
        // height resizes (taller content scrolls either way).
        window.minSize = NSSize(width: Self.paneSize.width, height: 420)
        window.maxSize = NSSize(width: Self.paneSize.width, height: 1200)
        window.isMovableByWindowBackground = true
        window.backgroundColor = AppTheme.windowBackground
    }

    private func setupUI() {
        guard let window = window else { return }

        setupTabView()
        setupGeneralTab()
        setupTerminalTab()
        setupEditorTab()
        setupAgentsTab()
        setupApprovalsTab()
        setupNotificationsTab()
        setupRemoteTab()
        setupAboutTab()
        tabViewController.onSelect = { [weak self] identifier in
            if identifier == "about" { self?.refreshDiagnostics() }
        }

        window.contentViewController = tabViewController
        contentView = tabViewController.view
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = AppTheme.windowBackground.cgColor

        // Reopen on the tab the user last had selected, then size and center
        // (contentViewController assignment above may have resized the frame).
        if let saved = UserDefaults.standard.string(forKey: Self.selectedTabDefaultsKey),
           let index = tabViewController.tabViewItems.firstIndex(where: { $0.identifier as? String == saved }) {
            tabViewController.selectedTabViewItemIndex = index
        }
        window.setContentSize(Self.paneSize)
        window.center()
        window.title = tabViewController.tabViewItems[safe: tabViewController.selectedTabViewItemIndex]?.label ?? "Preferences"
        if tabViewController.tabViewItems[safe: tabViewController.selectedTabViewItemIndex]?.identifier as? String == "about" {
            refreshDiagnostics()
        }
    }

    /// Selects a tab by identifier ("agents", "about", …).
    func select(tab identifier: String) {
        guard let index = tabViewController.tabViewItems.firstIndex(where: { $0.identifier as? String == identifier }) else {
            return
        }
        tabViewController.selectedTabViewItemIndex = index
    }

    private func setupTabView() {
        tabViewController = PreferencesTabViewController()
        // Toolbar-style tabs (icon + label, like System Settings): they never
        // truncate the way seven-plus segmented top tabs did at this width.
        tabViewController.tabStyle = .toolbar
    }

    /// A themed pane whose content scrolls when it's taller than the tab area.
    /// Returns the scroll view (which becomes the tab's view) and the flipped
    /// document view the form builder lays out into. The document view is pinned
    /// to the scroll view's content width so it only ever scrolls vertically; its
    /// height comes from the form's `finish()` bottom constraint, so tall panes
    /// (e.g. Approvals, Notifications) become reachable instead of clipping.
    private func makeScrollingPane() -> (scroll: NSScrollView, content: NSView) {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = true
        scrollView.backgroundColor = AppTheme.windowBackground
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.wantsLayer = true
        scrollView.layer?.backgroundColor = AppTheme.windowBackground.cgColor

        let content = FlippedView()
        content.wantsLayer = true
        content.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = content

        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            content.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])
        return (scrollView, content)
    }

    /// Wrap a built pane view in a tab and append it. Call order here (in
    /// setupUI) is the visible tab order. Every pane reports the same
    /// preferredContentSize so tab switches never resize the window.
    private func addTab(_ view: NSView, identifier: String, label: String, symbol: String, controller: NSViewController = NSViewController()) {
        let paneController = controller
        paneController.view = view
        paneController.preferredContentSize = Self.paneSize
        let item = NSTabViewItem(viewController: paneController)
        item.identifier = identifier
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        tabViewController.addTabViewItem(item)
    }

    /// The right-aligned monospaced value label paired with a slider.
    private static func valueLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        label.textColor = AppTheme.secondaryText
        label.alignment = .right
        return label
    }

    /// A secondary wrapping help/status label. `preferredWidth` opts into the
    /// low horizontal compression resistance the wide help blurbs need.
    static func wrappingLabel(_ text: String, fontSize: CGFloat, maxLines: Int, preferredWidth: CGFloat? = nil) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: fontSize)
        label.textColor = AppTheme.secondaryText
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = maxLines
        if let preferredWidth {
            label.preferredMaxLayoutWidth = preferredWidth
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        return label
    }

    private func setupGeneralTab() {
        let (generalView, generalContent) = makeScrollingPane()
        let form = PreferencesFormBuilder(container: generalContent)

        themePopup = NSPopUpButton()
        themePopup.addItems(withTitles: themeMenuTitles)
        themePopup.target = self
        themePopup.action = #selector(themeChanged(_:))

        opacitySlider = NSSlider()
        opacitySlider.minValue = 0.3
        opacitySlider.maxValue = 1.0
        opacitySlider.numberOfTickMarks = 8
        opacitySlider.allowsTickMarkValuesOnly = false
        opacitySlider.target = self
        opacitySlider.action = #selector(opacitySliderChanged(_:))

        opacityLabel = Self.valueLabel("100%")

        blurCheckbox = NSButton(checkboxWithTitle: "Enable background blur", target: self, action: #selector(blurCheckboxChanged(_:)))
        blurCheckbox.font = NSFont.systemFont(ofSize: 13)

        restoreSessionCheckbox = NSButton(
            checkboxWithTitle: "Reopen all previous tabs on launch, idle shells too (sessions kept running come back either way)",
            target: self,
            action: #selector(restoreSessionChanged(_:))
        )
        restoreSessionCheckbox.font = NSFont.systemFont(ofSize: 13)

        confirmCloseCheckbox = NSButton(
            checkboxWithTitle: "Confirm before closing tabs and panes",
            target: self,
            action: #selector(confirmCloseChanged(_:))
        )
        confirmCloseCheckbox.font = NSFont.systemFont(ofSize: 13)

        rawConfigButton = NSButton(title: "View/Edit Raw Config...", target: self, action: #selector(rawConfigButtonClicked(_:)))
        rawConfigButton.bezelStyle = .rounded

        arcadeEnabledCheckbox = NSButton(
            checkboxWithTitle: "Enable the arcade panel (⌃`)",
            target: self,
            action: #selector(arcadeEnabledChanged(_:))
        )
        arcadeEnabledCheckbox.font = NSFont.systemFont(ofSize: 13)

        let arcadeBlurb = Self.wrappingLabel(
            "Mini-games in a floating panel for the dead time while agents run. ⌃` toggles it; hiding pauses the game, and boards and best scores survive relaunches. While disabled, the shortcut passes through to the terminal.",
            fontSize: 12,
            maxLines: 4,
            preferredWidth: 420
        )

        form.fieldLabel("Color Theme:", gapAbove: 30)
        form.leadingControl(themePopup, gapAbove: 10, width: 200)
        form.fieldLabel("Window Opacity:", gapAbove: 30)
        form.sliderRow(opacitySlider, valueLabel: opacityLabel, gapAbove: 10)
        form.checkbox(blurCheckbox, gapAbove: 20)
        form.checkbox(restoreSessionCheckbox, gapAbove: 12)
        form.checkbox(confirmCloseCheckbox, gapAbove: 12)
        form.fieldLabel("Raw Config File:", gapAbove: 30)
        form.leadingControl(rawConfigButton, gapAbove: 10)
        let onboardingButton = NSButton(title: "Show first-run setup…", target: self, action: #selector(showOnboardingClicked(_:)))
        onboardingButton.bezelStyle = .rounded
        form.fieldLabel("First-Run Setup:", gapAbove: 30)
        form.leadingControl(onboardingButton, gapAbove: 10)
        form.fieldLabel("Arcade:", gapAbove: 30)
        form.checkbox(arcadeEnabledCheckbox, gapAbove: 10)
        form.fullWidth(arcadeBlurb, gapAbove: 6)
        form.finish()

        addTab(generalView, identifier: "general", label: "General", symbol: "gearshape")
    }

    private func setupTerminalTab() {
        let (terminalView, terminalContent) = makeScrollingPane()
        let form = PreferencesFormBuilder(container: terminalContent)

        fontFamilyPopup = NSPopUpButton()
        fontFamilyPopup.addItems(withTitles: terminalFontFamilies())
        fontFamilyPopup.target = self
        fontFamilyPopup.action = #selector(fontFamilyChanged(_:))

        fontSizeSlider = NSSlider()
        fontSizeSlider.minValue = 8
        fontSizeSlider.maxValue = 24
        fontSizeSlider.numberOfTickMarks = 17
        fontSizeSlider.allowsTickMarkValuesOnly = true
        fontSizeSlider.target = self
        fontSizeSlider.action = #selector(fontSizeSliderChanged(_:))

        fontSizeLabel = Self.valueLabel("13pt")

        boldIsBrightCheckbox = NSButton(
            checkboxWithTitle: "Use bright colors for bold text",
            target: self,
            action: #selector(boldIsBrightChanged(_:))
        )
        boldIsBrightCheckbox.font = NSFont.systemFont(ofSize: 13)

        paddingSlider = NSSlider()
        paddingSlider.minValue = 0
        paddingSlider.maxValue = 24
        paddingSlider.numberOfTickMarks = 13
        paddingSlider.allowsTickMarkValuesOnly = true
        paddingSlider.target = self
        paddingSlider.action = #selector(paddingSliderChanged(_:))

        paddingLabel = Self.valueLabel("8px")

        cursorShapePopup = NSPopUpButton()
        cursorShapePopup.addItems(withTitles: Self.cursorShapeOptions.map(\.title))
        cursorShapePopup.target = self
        cursorShapePopup.action = #selector(cursorShapeChanged(_:))

        cursorBlinkCheckbox = NSButton(checkboxWithTitle: "Blink", target: self, action: #selector(cursorBlinkChanged(_:)))
        cursorBlinkCheckbox.font = NSFont.systemFont(ofSize: 13)

        scrollbackField = Self.numberField(target: self, action: #selector(scrollbackChanged(_:)))
        // On its own a field made in code sends its action only for Return.
        scrollbackField.cell?.sendsActionOnEndEditing = true
        scrollbackField.widthAnchor.constraint(equalToConstant: 80).isActive = true
        let scrollbackUnit = NSTextField(labelWithString: "lines (-1 for unlimited)")
        scrollbackUnit.font = NSFont.systemFont(ofSize: 13)
        scrollbackUnit.textColor = AppTheme.primaryText
        let scrollbackRow = NSStackView(views: [scrollbackField, scrollbackUnit])
        scrollbackRow.orientation = .horizontal
        scrollbackRow.alignment = .firstBaseline

        shellIntegrationStatusLabel = Self.wrappingLabel("", fontSize: 12, maxLines: 3)

        shellIntegrationButton = NSButton(
            title: "Install for zsh…",
            target: self,
            action: #selector(installShellIntegrationClicked(_:))
        )
        shellIntegrationButton.bezelStyle = .rounded

        form.fieldLabel("Font Family:", gapAbove: 30)
        form.leadingControl(fontFamilyPopup, gapAbove: 10, width: 200)
        form.fieldLabel("Font Size:", gapAbove: 30)
        form.sliderRow(fontSizeSlider, valueLabel: fontSizeLabel, gapAbove: 10)
        form.checkbox(boldIsBrightCheckbox, gapAbove: 24)
        form.fieldLabel("Content Padding:", gapAbove: 24)
        form.sliderRow(paddingSlider, valueLabel: paddingLabel, gapAbove: 10)
        form.fieldLabel("Cursor:", gapAbove: 30)
        form.leadingControl(cursorShapePopup, gapAbove: 10, width: 200)
        form.checkbox(cursorBlinkCheckbox, gapAbove: 10)
        form.fieldLabel("Scrollback:", gapAbove: 30)
        form.leadingControl(scrollbackRow, gapAbove: 10)
        form.fieldLabel("Shell Integration:", gapAbove: 30)
        form.fullWidth(shellIntegrationStatusLabel, gapAbove: 6)
        form.leadingControl(shellIntegrationButton, gapAbove: 10)
        form.finish()

        addTab(terminalView, identifier: "terminal", label: "Terminal", symbol: "terminal")
    }

    private func setupAgentsTab() {
        let (agentsView, agentsContent) = makeScrollingPane()
        let form = PreferencesFormBuilder(container: agentsContent)

        let blurbLabel = Self.wrappingLabel(
            "Hooks let an agent report Working / Needs input / Done, context and cost to Cortland. Each row shows three separate facts: the command on PATH, the settings folder, and Cortland's hooks there. Nothing here runs the agent or checks sign-in.",
            fontSize: 12,
            maxLines: 4,
            preferredWidth: 480
        )
        form.fullWidth(blurbLabel, gapAbove: 20)

        for (index, agent) in AgentIntegrationInstaller.AgentID.allCases.enumerated() {
            let factsLabel = Self.wrappingLabel("", fontSize: 12, maxLines: 2, preferredWidth: 300)

            let installButton = NSButton(
                title: "Install",
                target: self,
                action: #selector(installAgentIntegrationClicked(_:))
            )
            installButton.bezelStyle = .rounded
            installButton.tag = index
            // Shows a preview first; nothing changes until its Remove.
            let removeButton = NSButton(title: "Remove…", target: self, action: #selector(removeAgentIntegrationClicked(_:)))
            removeButton.bezelStyle = .rounded
            removeButton.tag = index
            let buttons = NSStackView(views: [installButton, removeButton])
            buttons.orientation = .horizontal
            buttons.spacing = 6

            form.agentRow(name: agent.displayName, statusLabel: factsLabel, button: buttons, gapAbove: 22)
            let missing = Self.wrappingLabel("", fontSize: 11, maxLines: 2, preferredWidth: 480)
            missing.textColor = AppTheme.warning
            let guidance = Self.wrappingLabel("", fontSize: 11, maxLines: 4, preferredWidth: 480)
            let result = Self.wrappingLabel("", fontSize: 11, maxLines: 3, preferredWidth: 480)
            form.fullWidth(missing, gapAbove: 2)
            form.fullWidth(guidance, gapAbove: 2)
            form.fullWidth(result, gapAbove: 2)

            agentFactsLabels[agent] = factsLabel
            agentMissingSkillsLabels[agent] = missing
            agentGuidanceLabels[agent] = guidance
            agentResultLabels[agent] = result
            agentInstallButtons[agent] = installButton
            agentRemoveButtons[agent] = removeButton
        }

        updateAgentIntegrationStatuses()

        delegateSkillCheckbox = NSButton(
            checkboxWithTitle: "Delegate skill: hand a task to a worker agent and review it",
            target: self,
            action: #selector(delegateSkillChanged(_:))
        )
        delegateSkillCheckbox.font = NSFont.systemFont(ofSize: 13)
        let delegateSkillHelp = Self.wrappingLabel(
            "Installed with each agent integration. Only runs when you ask; each delegation starts a second agent session and uses tokens. Turn off to remove it.",
            fontSize: 11,
            maxLines: 4,
            preferredWidth: 420
        )
        delegateSkillUserCopyLabel = Self.wrappingLabel("", fontSize: 11, maxLines: 3, preferredWidth: 420)

        secondOpinionSkillCheckbox = NSButton(
            checkboxWithTitle: "Second-opinion skill: have another agent review a conclusion",
            target: self,
            action: #selector(secondOpinionSkillChanged(_:))
        )
        secondOpinionSkillCheckbox.font = NSFont.systemFont(ofSize: 13)
        let secondOpinionSkillHelp = Self.wrappingLabel(
            "Installed with each agent integration. Only runs when you ask; each review starts a second agent session and uses tokens. Turn off to remove it.",
            fontSize: 11,
            maxLines: 4,
            preferredWidth: 420
        )
        secondOpinionSkillUserCopyLabel = Self.wrappingLabel("", fontSize: 11, maxLines: 3, preferredWidth: 420)

        form.fieldLabel("Skills", gapAbove: 30)
        form.checkbox(delegateSkillCheckbox, gapAbove: 10)
        form.fullWidth(delegateSkillHelp, gapAbove: 6)
        form.fullWidth(delegateSkillUserCopyLabel, gapAbove: 4)
        form.checkbox(secondOpinionSkillCheckbox, gapAbove: 14)
        form.fullWidth(secondOpinionSkillHelp, gapAbove: 6)
        form.fullWidth(secondOpinionSkillUserCopyLabel, gapAbove: 4)
        updateDelegateSkillUserCopyLabel()

        queueEnabledCheckbox = NSButton(
            checkboxWithTitle: "Run queued specs as agent tasks, checked and reviewed by another model",
            target: self,
            action: #selector(queueEnabledChanged(_:))
        )
        queueEnabledCheckbox.font = NSFont.systemFont(ofSize: 13)
        let queueHelp = Self.wrappingLabel(
            "Queue items live in .cortland/queue/ in each repository. Nothing is merged or pushed automatically. Uncheck to hide the queue panel.",
            fontSize: 11,
            maxLines: 4,
            preferredWidth: 420
        )

        queueMaxRunningSlider = NSSlider()
        queueMaxRunningSlider.minValue = 1
        queueMaxRunningSlider.maxValue = 16
        queueMaxRunningSlider.numberOfTickMarks = 16
        queueMaxRunningSlider.allowsTickMarkValuesOnly = true
        queueMaxRunningSlider.target = self
        queueMaxRunningSlider.action = #selector(queueMaxRunningChanged(_:))

        queueMaxRunningLabel = Self.valueLabel("2")

        queueReviewPopup = NSPopUpButton()
        queueReviewPopup.addItems(withTitles: Self.queueReviewOptions.map(\.title))
        queueReviewPopup.target = self
        queueReviewPopup.action = #selector(queueReviewChanged(_:))

        let queueReviewHelp = Self.wrappingLabel(
            "An item's own review: setting wins. An accepted item still isn't merged. The worker, reviewer, timeouts and more are [queue] keys in config.toml.",
            fontSize: 11,
            maxLines: 4,
            preferredWidth: 420
        )

        form.fieldLabel("Work queue", gapAbove: 30)
        form.checkbox(queueEnabledCheckbox, gapAbove: 10)
        form.fullWidth(queueHelp, gapAbove: 6)
        queueMaxRunningTitle = form.fieldLabel("Items worked on at once, per repository", gapAbove: 14)
        form.sliderRow(queueMaxRunningSlider, valueLabel: queueMaxRunningLabel, gapAbove: 10)
        queueReviewTitle = form.fieldLabel("After the reviewer's verdict", gapAbove: 14)
        form.leadingControl(queueReviewPopup, gapAbove: 10, width: 280)
        form.fullWidth(queueReviewHelp, gapAbove: 6)
        // Settings of the queue above, not sections of their own.
        [queueMaxRunningTitle, queueReviewTitle].forEach { $0?.font = NSFont.systemFont(ofSize: 13) }

        sandboxEnabledCheckbox = NSButton(
            checkboxWithTitle: "Sandbox new panes by default",
            target: self,
            action: #selector(sandboxEnabledChanged(_:))
        )
        sandboxEnabledCheckbox.font = NSFont.systemFont(ofSize: 13)
        let sandboxHelp = Self.wrappingLabel(
            "New tabs and splits start sandboxed. Queue workers are sandboxed either way, unless their item says not to. A sandboxed pane writes only its repository or worktree (outside a repository, the folder it starts in), temporary folders, caches, agent state and any extra_rw folders. It can't read the keychain or folders such as ~/.ssh and ~/.aws, but it can read the rest of your files, including agent logins and transcripts, shell startup files and .env files.",
            fontSize: 11,
            maxLines: 8,
            preferredWidth: 420
        )
        sandboxAutoApproveCheckbox = NSButton(
            checkboxWithTitle: "Auto-approve edits in sandboxed panes",
            target: self,
            action: #selector(sandboxAutoApproveChanged(_:))
        )
        sandboxAutoApproveCheckbox.font = NSFont.systemFont(ofSize: 13)
        let sandboxAutoApproveHelp = Self.wrappingLabel(
            "Agent edits inside a sandboxed pane's workspace apply without asking, and agents started there begin in Auto. Always Ask still asks.",
            fontSize: 11,
            maxLines: 3,
            preferredWidth: 420
        )
        sandboxNetworkCheckbox = NSButton(
            checkboxWithTitle: "Allow network in sandboxed panes",
            target: self,
            action: #selector(sandboxNetworkChanged(_:))
        )
        sandboxNetworkCheckbox.font = NSFont.systemFont(ofSize: 13)
        let sandboxNetworkHelp = Self.wrappingLabel(
            "Agents need the network to reach their model. Turn off to open new sandboxed panes offline, or limit them to the hosts you list with allow_hosts under [sandbox] in config.toml.",
            fontSize: 11,
            maxLines: 3,
            preferredWidth: 420
        )

        form.fieldLabel("Sandbox", gapAbove: 30)
        form.checkbox(sandboxEnabledCheckbox, gapAbove: 10)
        form.fullWidth(sandboxHelp, gapAbove: 6)
        form.checkbox(sandboxAutoApproveCheckbox, gapAbove: 14)
        form.fullWidth(sandboxAutoApproveHelp, gapAbove: 6)
        form.checkbox(sandboxNetworkCheckbox, gapAbove: 14)
        form.fullWidth(sandboxNetworkHelp, gapAbove: 6)

        showChangesOnAgentDonePopup = NSPopUpButton()
        showChangesOnAgentDonePopup.addItems(withTitles: Self.showChangesOnAgentDoneOptions.map(\.title))
        showChangesOnAgentDonePopup.target = self
        showChangesOnAgentDonePopup.action = #selector(showChangesOnAgentDoneChanged(_:))

        let showChangesHelp = Self.wrappingLabel(
            "The changes pane never takes keyboard focus. Needs an agent with Cortland's hooks installed (above). A changes pane already open for the same checkout is reused.",
            fontSize: 11,
            maxLines: 4,
            preferredWidth: 420
        )

        form.fieldLabel("When an agent finishes a turn that changed files:", gapAbove: 30)
        form.leadingControl(showChangesOnAgentDonePopup, gapAbove: 10, width: 280)
        form.fullWidth(showChangesHelp, gapAbove: 6)

        alarmEnabledCheckbox = NSButton(
            checkboxWithTitle: "Warn about risky changes an agent makes",
            target: self,
            action: #selector(alarmEnabledChanged(_:))
        )
        alarmEnabledCheckbox.font = NSFont.systemFont(ofSize: 13)
        let alarmHelp = Self.wrappingLabel(
            "After each turn, Cortland looks through what changed for leaked keys, edited git hooks and CI files, new install scripts and weakened tests, and says so on the agent's row in the Agents panel. Fixed rules on this computer, no AI. It only warns.",
            fontSize: 11,
            maxLines: 5,
            preferredWidth: 420
        )
        riskIgnoredHeading = NSTextField(labelWithString: "Ignored warnings")
        riskIgnoredHeading.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        riskIgnoredHeading.textColor = AppTheme.primaryText
        riskIgnoredError = Self.wrappingLabel("", fontSize: 11, maxLines: 4, preferredWidth: 420)
        riskIgnoredError.textColor = AppTheme.error
        riskIgnoredStack.orientation = .vertical
        riskIgnoredStack.alignment = .leading
        riskIgnoredStack.spacing = 8

        form.fieldLabel("Risky changes", gapAbove: 30)
        form.checkbox(alarmEnabledCheckbox, gapAbove: 10)
        form.fullWidth(alarmHelp, gapAbove: 6)
        form.fullWidth(riskIgnoredHeading, gapAbove: 14)
        form.fullWidth(riskIgnoredError, gapAbove: 4)
        form.fullWidth(riskIgnoredStack, gapAbove: 6)
        form.finish()
        reloadRiskIgnores()
        NotificationCenter.default.addObserver(
            self, selector: #selector(riskWarningsChanged), name: .riskWarningsChanged, object: nil
        )

        addTab(agentsView, identifier: "agents", label: "Agents", symbol: "sparkles")
    }

    private func setupApprovalsTab() {
        let (approvalsView, approvalsContent) = makeScrollingPane()
        let form = PreferencesFormBuilder(container: approvalsContent)

        approvalModePopup = NSPopUpButton()
        approvalModePopup.addItems(withTitles: [
            "Ask before changes",
            "Auto-approve edits inside the workspace",
            "Auto inside the workspace (safety-reviewed)",
            "Full access (no prompts, no sandbox)"
        ])
        approvalModePopup.target = self
        approvalModePopup.action = #selector(approvalModeChanged(_:))

        let modeHelp = Self.wrappingLabel(
            "Controls Claude and Codex with matching intent. Ask gates edits. Both Auto modes auto-approve work inside the project directory only (Codex: workspace-write with on-request approval) — anything that reaches outside it still prompts, including Cortland's own pane-control socket at ~/.config/cortland/cortland.sock, which lives outside the workspace, so cortland-ctl can ask once per session. In safety-reviewed Auto, file edits outside the project come to you, and other boundary requests go to the agent's own reviewer (Codex sends it all of them). Full access removes the sandbox and the prompts with it. Applies to the next agent launched, including in an open pane; running sessions keep their current permissions. To turn on workspace-edit auto for this session only, choose View > Auto-approve Agent Edits.",
            fontSize: 11,
            maxLines: 12,
            preferredWidth: 420
        )

        autoAllowField = NSTextField()
        autoAllowField.placeholderString = "Sources/**, docs/**"
        autoAllowField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        autoAllowField.target = self
        autoAllowField.action = #selector(autoAllowChanged(_:))

        let autoAllowHelp = Self.wrappingLabel(
            "Approval-desk rule for Claude and Pi edits. Codex does not expose auto-applied edits to Cortland's diff desk.",
            fontSize: 11,
            maxLines: 3,
            preferredWidth: 420
        )

        alwaysAskField = NSTextField()
        alwaysAskField.placeholderString = ".env, **/secrets/**, *.pem"
        alwaysAskField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        alwaysAskField.target = self
        alwaysAskField.action = #selector(alwaysAskChanged(_:))

        let alwaysAskHelp = Self.wrappingLabel(
            "Approval-desk rule for Claude and Pi. Highest precedence there, but it cannot override Codex's own sandbox/reviewer.",
            fontSize: 11,
            maxLines: 3,
            preferredWidth: 420
        )

        worktreeAutoApproveCheckbox = NSButton(
            checkboxWithTitle: "Auto-approve edits inside registered worktrees",
            target: self,
            action: #selector(worktreeAutoApproveChanged(_:))
        )
        worktreeAutoApproveCheckbox.font = NSFont.systemFont(ofSize: 13)

        let worktreeAutoApproveHelp = Self.wrappingLabel(
            "For Claude and Pi's approval desk: edits inside the pane's registered worktree apply automatically. Codex workspace scope already follows the directory it launches in.",
            fontSize: 11,
            maxLines: 4,
            preferredWidth: 420
        )

        form.fieldLabel("Agent Permissions:", gapAbove: 30)
        form.leadingControl(approvalModePopup, gapAbove: 10, width: 240)
        form.fullWidth(modeHelp, gapAbove: 6)
        form.fieldLabel("Always Allow (comma-separated globs):", gapAbove: 22)
        form.fullWidth(autoAllowField, gapAbove: 8)
        form.fullWidth(autoAllowHelp, gapAbove: 6)
        form.fieldLabel("Always Ask (comma-separated globs):", gapAbove: 22)
        form.fullWidth(alwaysAskField, gapAbove: 8)
        form.fullWidth(alwaysAskHelp, gapAbove: 6)
        form.checkbox(worktreeAutoApproveCheckbox, gapAbove: 22)
        form.fullWidth(worktreeAutoApproveHelp, gapAbove: 6)
        form.finish()

        addTab(approvalsView, identifier: "approvals", label: "Approvals", symbol: "checkmark.shield")
    }

    private func setupNotificationsTab() {
        let (notificationsView, notificationsContent) = makeScrollingPane()
        let form = PreferencesFormBuilder(container: notificationsContent)

        notificationsEnabledCheckbox = NSButton(
            checkboxWithTitle: "Enable macOS notifications",
            target: self,
            action: #selector(notificationsEnabledChanged(_:))
        )
        notificationsEnabledCheckbox.font = NSFont.systemFont(ofSize: 13)

        let masterHelp = Self.wrappingLabel(
            "Off by default. Cortland only notifies when it's not the active app, never steals focus, and plays no sound (leave quiet hours to macOS Focus). Clicking a notification opens that tab and pane. You'll be asked for permission the first time you turn one of these on.",
            fontSize: 11,
            maxLines: 6,
            preferredWidth: 420
        )

        notifyNeedsInputCheckbox = NSButton(
            checkboxWithTitle: "Agent needs input",
            target: self,
            action: #selector(notifyNeedsInputChanged(_:))
        )
        notifyNeedsInputCheckbox.font = NSFont.systemFont(ofSize: 13)

        notifyFinishedCheckbox = NSButton(
            checkboxWithTitle: "Agent finished",
            target: self,
            action: #selector(notifyFinishedChanged(_:))
        )
        notifyFinishedCheckbox.font = NSFont.systemFont(ofSize: 13)

        notifyCommandFailedCheckbox = NSButton(
            checkboxWithTitle: "Command failed (in a pane you weren't viewing)",
            target: self,
            action: #selector(notifyCommandFailedChanged(_:))
        )
        notifyCommandFailedCheckbox.font = NSFont.systemFont(ofSize: 13)

        notifyLongCommandCheckbox = NSButton(
            checkboxWithTitle: "Long-running command finished",
            target: self,
            action: #selector(notifyLongCommandChanged(_:))
        )
        notifyLongCommandCheckbox.font = NSFont.systemFont(ofSize: 13)

        longCommandThresholdField = Self.numberField(target: self, action: #selector(longCommandThresholdChanged(_:)))
        backgroundGraceField = Self.numberField(target: self, action: #selector(backgroundGraceChanged(_:)))

        let thresholdHelp = Self.wrappingLabel(
            "Seconds a command must run to count as long-running.",
            fontSize: 11,
            maxLines: 2,
            preferredWidth: 420
        )
        let graceHelp = Self.wrappingLabel(
            "Seconds Cortland must be in the background before completion and failure notifications fire (a quick tab-away won't ping). \"Agent needs input\" ignores this and fires as soon as Cortland is inactive.",
            fontSize: 11,
            maxLines: 4,
            preferredWidth: 420
        )

        form.checkbox(notificationsEnabledCheckbox, gapAbove: 30)
        form.fullWidth(masterHelp, gapAbove: 6)
        form.fieldLabel("Notify me when:", gapAbove: 24)
        form.checkbox(notifyNeedsInputCheckbox, gapAbove: 10)
        form.checkbox(notifyFinishedCheckbox, gapAbove: 10)
        form.checkbox(notifyCommandFailedCheckbox, gapAbove: 10)
        form.checkbox(notifyLongCommandCheckbox, gapAbove: 10)
        form.fieldLabel("Long-running threshold (seconds):", gapAbove: 24)
        form.leadingControl(longCommandThresholdField, gapAbove: 8, width: 80)
        form.fullWidth(thresholdHelp, gapAbove: 6)
        form.fieldLabel("Background grace (seconds):", gapAbove: 22)
        form.leadingControl(backgroundGraceField, gapAbove: 8, width: 80)
        form.fullWidth(graceHelp, gapAbove: 6)
        form.finish()

        addTab(notificationsView, identifier: "notifications", label: "Notifications", symbol: "bell")
    }

    /// A small right-aligned numeric text field for integer preferences.
    private static func numberField(target: AnyObject, action: Selector) -> NSTextField {
        let field = NSTextField()
        field.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        field.alignment = .right
        field.target = target
        field.action = action
        return field
    }

    // Theme picker model: every available theme, then an "Auto" entry that
    // follows the macOS light/dark setting. Index aligns with themeMenuTitles.
    private var themeSelectionNames: [String] {
        Theme.shared.available.map { $0.name } + [Theme.autoSelection]
    }

    private var themeMenuTitles: [String] {
        Theme.shared.available.map { def in
            def.displayName + (def.appearance == .light ? " (Light)" : " (Dark)")
        } + ["Auto (Follow System)"]
    }

    private func setupEditorTab() {
        let (editorView, editorContent) = makeScrollingPane()
        let form = PreferencesFormBuilder(container: editorContent)

        fileOpenModePopup = NSPopUpButton()
        fileOpenModePopup.addItems(withTitles: ["Terminal Editor", "Built-in Editor"])
        fileOpenModePopup.target = self
        fileOpenModePopup.action = #selector(fileOpenModeChanged(_:))

        editorFontFamilyPopup = NSPopUpButton()
        editorFontFamilyPopup.addItem(withTitle: Self.systemDefaultFontTitle)
        editorFontFamilyPopup.addItems(withTitles: terminalFontFamilies())
        editorFontFamilyPopup.target = self
        editorFontFamilyPopup.action = #selector(editorFontFamilyChanged(_:))

        editorFontSizeSlider = NSSlider()
        editorFontSizeSlider.minValue = 8
        editorFontSizeSlider.maxValue = 32
        editorFontSizeSlider.numberOfTickMarks = 25
        editorFontSizeSlider.allowsTickMarkValuesOnly = true
        editorFontSizeSlider.target = self
        editorFontSizeSlider.action = #selector(editorFontSizeChanged(_:))

        editorFontSizeLabel = Self.valueLabel("13pt")

        diffFontSizeSlider = NSSlider()
        diffFontSizeSlider.minValue = 8
        diffFontSizeSlider.maxValue = 32
        diffFontSizeSlider.numberOfTickMarks = 25
        diffFontSizeSlider.allowsTickMarkValuesOnly = true
        diffFontSizeSlider.target = self
        diffFontSizeSlider.action = #selector(diffFontSizeChanged(_:))

        diffFontSizeLabel = Self.valueLabel("13pt")

        sidebarFontSizeSlider = NSSlider()
        sidebarFontSizeSlider.minValue = SidebarConfig.minFontSize
        sidebarFontSizeSlider.maxValue = SidebarConfig.maxFontSize
        sidebarFontSizeSlider.numberOfTickMarks = 15
        sidebarFontSizeSlider.allowsTickMarkValuesOnly = true
        sidebarFontSizeSlider.target = self
        sidebarFontSizeSlider.action = #selector(sidebarFontSizeChanged(_:))

        sidebarFontSizeLabel = Self.valueLabel("13pt")

        wordWrapCheckbox = NSButton(checkboxWithTitle: "Wrap long lines", target: self, action: #selector(wordWrapChanged(_:)))
        wordWrapCheckbox.font = NSFont.systemFont(ofSize: 13)

        showHiddenFilesCheckbox = NSButton(
            checkboxWithTitle: "Show hidden files in file tree (dimmed)",
            target: self,
            action: #selector(showHiddenFilesChanged(_:))
        )
        showHiddenFilesCheckbox.font = NSFont.systemFont(ofSize: 13)

        liveReloadCheckbox = NSButton(
            checkboxWithTitle: "Reload open files when they change on disk (unsaved edits are never discarded without asking)",
            target: self,
            action: #selector(liveReloadChanged(_:))
        )
        liveReloadCheckbox.font = NSFont.systemFont(ofSize: 13)

        markdownReadModeCheckbox = NSButton(
            checkboxWithTitle: "Open Markdown files in read mode (⇧⌘M switches to the editor and back)",
            target: self,
            action: #selector(markdownReadModeChanged(_:))
        )
        markdownReadModeCheckbox.font = NSFont.systemFont(ofSize: 13)

        form.fieldLabel("File Tree Opens:", gapAbove: 30)
        form.leadingControl(fileOpenModePopup, gapAbove: 10, width: 200)
        form.fieldLabel("Font Family:", gapAbove: 24)
        form.leadingControl(editorFontFamilyPopup, gapAbove: 10, width: 200)
        form.fieldLabel("Text Size:", gapAbove: 24)
        form.sliderRow(editorFontSizeSlider, valueLabel: editorFontSizeLabel, gapAbove: 10)
        form.fieldLabel("Diff Font Size:", gapAbove: 24)
        form.sliderRow(diffFontSizeSlider, valueLabel: diffFontSizeLabel, gapAbove: 10)
        form.fieldLabel("Sidebar Text Size:", gapAbove: 24)
        form.sliderRow(sidebarFontSizeSlider, valueLabel: sidebarFontSizeLabel, gapAbove: 10)
        form.checkbox(wordWrapCheckbox, gapAbove: 24)
        form.checkbox(showHiddenFilesCheckbox, gapAbove: 12)
        form.checkbox(liveReloadCheckbox, gapAbove: 12)
        form.checkbox(markdownReadModeCheckbox, gapAbove: 12)
        form.finish()

        addTab(editorView, identifier: "editor", label: "Editor", symbol: "square.and.pencil")
    }

    /// `RemotePreferencesPane` keeps its status current while it's shown.
    private func setupRemoteTab() {
        let (remoteView, remoteContent) = makeScrollingPane()
        let pane = RemotePreferencesPane(content: remoteContent, agent: remoteAgent) { [weak self] change in
            guard let self else { return RemoteConfig() }
            guard let change else { return config.remote ?? RemoteConfig() }
            mutateConfig {
                var remote = $0.remote ?? RemoteConfig()
                change(&remote)
                $0.remote = remote
            }
            // From the file: saving can fail.
            return Config.load(from: configPath).remote ?? RemoteConfig()
        }
        addTab(remoteView, identifier: "remote", label: "Remote", symbol: "globe", controller: pane)
    }

    /// Build, install kind and renderer, and the `cortland doctor` report
    /// with Copy diagnostics (Linux's About page).
    private func setupAboutTab() {
        let (aboutView, aboutContent) = makeScrollingPane()
        let form = PreferencesFormBuilder(container: aboutContent)

        aboutVersionLabel = NSTextField(labelWithString: diagnostics.versionLine)
        aboutVersionLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        aboutInstallLabel = Self.wrappingLabel(diagnostics.installLine, fontSize: 12, maxLines: 2, preferredWidth: 480)
        aboutRendererLabel = Self.wrappingLabel(diagnostics.rendererLine, fontSize: 12, maxLines: 2, preferredWidth: 480)
        let cliHelp = Self.wrappingLabel(
            "In a terminal, Cortland --version prints the version, and Cortland doctor prints the report below.",
            fontSize: 11, maxLines: 2, preferredWidth: 480
        )
        let reportHelp = Self.wrappingLabel(
            "A read-only report of what Cortland can see: versions, what's installed, and whether cortlandd answers. It leaves out paths, user names, keys, settings and pane text, so it's safe to paste into a bug report. Nothing is sent anywhere; Copy diagnostics puts the same report, as Cortland doctor's plain text, on the clipboard.",
            fontSize: 11, maxLines: 5, preferredWidth: 480
        )

        // As tall as it needs; the page scrolls, not the table.
        let reportBox = NSView()
        reportBox.wantsLayer = true
        reportBox.layer?.borderWidth = 1
        reportBox.layer?.borderColor = AppTheme.buttonBackground.cgColor
        reportBox.layer?.cornerRadius = 6
        reportBox.setAccessibilityElement(true)
        reportBox.setAccessibilityRole(.group)
        reportBox.setAccessibilityLabel("Diagnostics report")
        aboutReportRows = NSStackView()
        aboutReportRows.orientation = .vertical
        aboutReportRows.alignment = .leading
        aboutReportRows.spacing = 7
        aboutReportRows.translatesAutoresizingMaskIntoConstraints = false
        reportBox.addSubview(aboutReportRows)
        NSLayoutConstraint.activate([
            aboutReportRows.topAnchor.constraint(equalTo: reportBox.topAnchor, constant: 12),
            aboutReportRows.bottomAnchor.constraint(equalTo: reportBox.bottomAnchor, constant: -12),
            aboutReportRows.leadingAnchor.constraint(equalTo: reportBox.leadingAnchor, constant: 14),
            aboutReportRows.trailingAnchor.constraint(equalTo: reportBox.trailingAnchor, constant: -14)
        ])

        aboutCopyButton = NSButton(title: "Copy diagnostics", target: self, action: #selector(copyDiagnosticsClicked(_:)))
        aboutCopyButton.bezelStyle = .rounded
        aboutRefreshButton = NSButton(title: "Check again", target: self, action: #selector(refreshDiagnosticsClicked(_:)))
        aboutRefreshButton.bezelStyle = .rounded
        aboutSummaryLabel = NSTextField(labelWithString: "")
        aboutSummaryLabel.font = NSFont.systemFont(ofSize: 12)
        aboutSummaryLabel.textColor = AppTheme.secondaryText
        let buttonRow = NSStackView(views: [aboutCopyButton, aboutRefreshButton, aboutSummaryLabel])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        aboutCopiedLabel = Self.wrappingLabel("", fontSize: 11, maxLines: 2, preferredWidth: 480)

        form.fieldLabel("Build", gapAbove: 30)
        form.fullWidth(aboutVersionLabel, gapAbove: 8)
        form.fullWidth(aboutInstallLabel, gapAbove: 4)
        form.fullWidth(aboutRendererLabel, gapAbove: 4)
        form.fullWidth(cliHelp, gapAbove: 6)
        form.fieldLabel("Diagnostics", gapAbove: 24)
        form.fullWidth(reportHelp, gapAbove: 6)
        form.fullWidth(reportBox, gapAbove: 8)
        form.leadingControl(buttonRow, gapAbove: 8)
        form.fullWidth(aboutCopiedLabel, gapAbove: 4)
        form.finish()

        diagnostics.onChange = { [weak self] in self?.updateAboutTab() }
        updateAboutTab()
        addTab(aboutView, identifier: "about", label: "About", symbol: "info.circle")
    }

    /// Runs the report once per visit to About (it ignores a refresh while
    /// one is running), never in the background.
    private func refreshDiagnostics() {
        aboutCopiedLabel?.stringValue = ""
        diagnostics.refresh(window: mainWindowController?.window)
    }

    private func updateAboutTab() {
        aboutRendererLabel.stringValue = diagnostics.rendererLine
        fillReportTable()
        // Not while a run may replace the text shown.
        aboutCopyButton.isEnabled = !diagnostics.report.isEmpty && !diagnostics.running
        aboutRefreshButton.isEnabled = !diagnostics.running
        aboutRefreshButton.title = diagnostics.running ? "Checking…" : "Check again"
        aboutSummaryLabel.stringValue = diagnostics.running || diagnostics.report.isEmpty ? "" : diagnostics.summary
    }

    /// One row per check: a status pill, the check, its detail, and the
    /// remedy under it in the status's color.
    private func fillReportTable() {
        aboutReportRows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let width = Self.paneSize.width - 40 - 28
        guard !diagnostics.checks.isEmpty else {
            let waiting = Self.wrappingLabel(diagnostics.running ? "Checking…" : "", fontSize: 12, maxLines: 1)
            waiting.textColor = AppTheme.secondaryText
            aboutReportRows.addArrangedSubview(waiting)
            return
        }
        let pillWidth: CGFloat = 72, nameWidth: CGFloat = 140, gap: CGFloat = 10
        let detailWidth = width - pillWidth - nameWidth - 2 * gap
        for check in diagnostics.checks {
            let tone: NSColor = switch check.status {
            case .ok: AppTheme.success
            case .warn: AppTheme.warning
            case .fail: AppTheme.error
            case .unavailable, .unknown, .optional: AppTheme.mutedText
            }
            let pillText = NSTextField(labelWithString: check.status == .fail ? "failed" : check.status.rawValue)
            pillText.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            pillText.textColor = tone
            pillText.alignment = .center
            pillText.translatesAutoresizingMaskIntoConstraints = false
            let pill = NSView()
            pill.wantsLayer = true
            pill.layer?.backgroundColor = tone.withAlphaComponent(0.16).cgColor
            pill.layer?.cornerRadius = 4
            pill.addSubview(pillText)
            NSLayoutConstraint.activate([
                pill.widthAnchor.constraint(equalToConstant: pillWidth),
                pillText.topAnchor.constraint(equalTo: pill.topAnchor, constant: 2),
                pillText.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -2),
                pillText.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 4),
                pillText.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -4)
            ])

            let name = Self.wrappingLabel(check.label, fontSize: 12, maxLines: 0, preferredWidth: nameWidth)
            name.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            name.textColor = AppTheme.primaryText
            name.widthAnchor.constraint(equalToConstant: nameWidth).isActive = true

            let detail = Self.wrappingLabel(check.detail, fontSize: 12, maxLines: 0, preferredWidth: detailWidth)
            detail.textColor = AppTheme.primaryText
            detail.isSelectable = true
            var lines: [NSView] = [detail]
            if !check.remedy.isEmpty {
                let remedy = Self.wrappingLabel("→ " + check.remedy, fontSize: 12, maxLines: 0, preferredWidth: detailWidth)
                remedy.textColor = tone
                remedy.isSelectable = true
                lines.append(remedy)
            }
            let detailColumn = NSStackView(views: lines)
            detailColumn.orientation = .vertical
            detailColumn.alignment = .leading
            detailColumn.spacing = 2
            detailColumn.widthAnchor.constraint(equalToConstant: detailWidth).isActive = true

            let row = NSStackView(views: [pill, name, detailColumn])
            row.orientation = .horizontal
            row.alignment = .top
            row.spacing = gap
            aboutReportRows.addArrangedSubview(row)
        }
    }

    @objc private func copyDiagnosticsClicked(_ sender: NSButton) {
        aboutCopiedLabel.stringValue = diagnostics.copyFeedback(copied: diagnostics.copy())
    }

    @objc private func refreshDiagnosticsClicked(_ sender: NSButton) {
        refreshDiagnostics()
    }

    private func loadCurrentSettings() {
        // Load opacity
        opacitySlider.doubleValue = config.window.opacity
        updateOpacityLabel()

        // Load blur setting
        blurCheckbox.state = config.window.enableBlur ? .on : .off

        // Load session-restore setting
        restoreSessionCheckbox.state = config.behavior.restoreSession ? .on : .off

        // Load close-confirmation setting
        confirmCloseCheckbox.state = config.behavior.confirmClose ? .on : .off

        // Load font family. If the configured font isn't in the list, add it
        // so the popup always reflects what's actually in use.
        let currentFont = config.font.family
        if fontFamilyPopup.item(withTitle: currentFont) == nil {
            fontFamilyPopup.addItem(withTitle: currentFont)
        }
        fontFamilyPopup.selectItem(withTitle: currentFont)

        // Load font size
        fontSizeSlider.doubleValue = Double(config.font.size)
        updateFontSizeLabel()

        // Load bold-is-bright and padding
        boldIsBrightCheckbox.state = config.font.boldIsBright ? .on : .off
        paddingSlider.doubleValue = Double(config.window.padding)
        updatePaddingLabel()

        // Load cursor and scrollback. An unknown shape is drawn as a block.
        cursorShapePopup.selectItem(at: Self.cursorShapeOptions.firstIndex { $0.value == config.cursor.shape } ?? 0)
        cursorBlinkCheckbox.state = config.cursor.blink ? .on : .off
        showScrollback()

        let editorConfig = config.editor ?? EditorConfig()
        fileOpenModePopup.selectItem(at: editorConfig.fileOpenMode == "builtin" ? 1 : 0)

        // Editor font family. Empty means system default; an unknown family is
        // added so the popup reflects what's actually configured.
        let editorFamily = editorConfig.fontFamily.trimmingCharacters(in: .whitespaces)
        if editorFamily.isEmpty {
            editorFontFamilyPopup.selectItem(withTitle: Self.systemDefaultFontTitle)
        } else {
            if editorFontFamilyPopup.item(withTitle: editorFamily) == nil {
                editorFontFamilyPopup.addItem(withTitle: editorFamily)
            }
            editorFontFamilyPopup.selectItem(withTitle: editorFamily)
        }

        editorFontSizeSlider.doubleValue = Double(editorConfig.fontSize)
        updateEditorFontSizeLabel()
        // Unset follows the editor, so show the size the diff actually uses.
        diffFontSizeSlider.doubleValue = Double(config.diff.fontSize ?? editorConfig.fontSize)
        updateDiffFontSizeLabel()
        sidebarFontSizeSlider.doubleValue = config.sidebarFontSize
        updateSidebarFontSizeLabel()
        wordWrapCheckbox.state = editorConfig.wordWrap ? .on : .off
        showHiddenFilesCheckbox.state = editorConfig.showHiddenFiles ? .on : .off
        liveReloadCheckbox.state = editorConfig.liveReload ? .on : .off
        markdownReadModeCheckbox.state = editorConfig.markdownReadMode ? .on : .off

        // Select the active theme (or "Auto") in the theme popup
        if let themeIndex = themeSelectionNames.firstIndex(of: config.theme.name) {
            themePopup.selectItem(at: themeIndex)
        } else {
            themePopup.selectItem(at: 0)
        }

        // Load approval settings (defaults when the section is absent).
        let approval = config.approval ?? ApprovalConfig()
        approvalModePopup.selectItem(at: Self.approvalModeIndex(RemoteWindow.current?.approvalMode ?? approval.mode))
        autoAllowField.stringValue = approval.autoAllow.joined(separator: ", ")
        alwaysAskField.stringValue = approval.alwaysAsk.joined(separator: ", ")
        worktreeAutoApproveCheckbox.state = approval.worktreeAutoApprove ? .on : .off

        delegateSkillCheckbox.state = (config.skills?.delegate ?? true) ? .on : .off
        secondOpinionSkillCheckbox.state = (config.skills?.secondOpinion ?? true) ? .on : .off

        queueEnabledCheckbox.state = config.queueEnabled ? .on : .off
        // The slider keeps a value outside 1 to 16 at its nearest end.
        queueMaxRunningSlider.integerValue = config.queue?.maxRunning ?? 2
        updateQueueMaxRunningLabel()
        queueReviewPopup.selectItem(at: Self.queueReviewIndex(config.queue?.review))
        updateQueueControlsEnabled()
        let sandbox = config.sandbox ?? SandboxConfig()
        sandboxEnabledCheckbox.state = sandbox.enabled ? .on : .off
        sandboxAutoApproveCheckbox.state = sandbox.autoApprove ? .on : .off
        sandboxNetworkCheckbox.state = sandbox.allowNetwork ? .on : .off
        alarmEnabledCheckbox.state = config.alarmEnabled ? .on : .off
        reloadRiskIgnores()

        // Load changes-pane settings (defaults when the section is absent).
        showChangesOnAgentDonePopup.selectItem(at: Self.showChangesOnAgentDoneIndex(config.changes?.showOnAgentDone))

        // Load notification settings (defaults when the section is absent).
        let notifications = config.notifications ?? NotificationsConfig()
        notificationsEnabledCheckbox.state = notifications.enabled ? .on : .off
        notifyNeedsInputCheckbox.state = notifications.needsInput ? .on : .off
        notifyFinishedCheckbox.state = notifications.finished ? .on : .off
        notifyCommandFailedCheckbox.state = notifications.commandFailed ? .on : .off
        notifyLongCommandCheckbox.state = notifications.longRunningCommand ? .on : .off
        longCommandThresholdField.integerValue = notifications.longRunningThresholdSeconds
        backgroundGraceField.integerValue = notifications.backgroundGraceSeconds
        updateNotificationControlsEnabled()

        // Load the arcade setting (default when the section is absent).
        arcadeEnabledCheckbox.state = (config.arcade?.enabled ?? false) ? .on : .off

        updateShellIntegrationStatus()
    }

    /// Grey out the per-trigger toggles and numeric fields while the master
    /// switch is off, so the dependency is obvious.
    private func updateNotificationControlsEnabled() {
        let on = notificationsEnabledCheckbox.state == .on
        [notifyNeedsInputCheckbox, notifyFinishedCheckbox, notifyCommandFailedCheckbox,
         notifyLongCommandCheckbox].forEach { $0?.isEnabled = on }
        [longCommandThresholdField, backgroundGraceField].forEach { $0?.isEnabled = on }
    }

    /// The queue's other settings are off and dimmed while it is.
    private func updateQueueControlsEnabled() {
        let on = queueEnabledCheckbox.state == .on
        queueMaxRunningSlider.isEnabled = on
        queueReviewPopup.isEnabled = on
        [queueMaxRunningTitle, queueMaxRunningSlider, queueMaxRunningLabel, queueReviewTitle].forEach { $0?.alphaValue = on ? 1 : 0.5 }
    }

    private func updateShellIntegrationStatus() {
        if ShellIntegration.isInstalledInZshrc() {
            shellIntegrationStatusLabel.stringValue =
                "Installed in ~/.zshrc — prompt marks, exit-code indicators, and instant cwd tracking are active in new shells."
            shellIntegrationButton.isEnabled = false
            shellIntegrationButton.title = "Installed ✓"
        } else {
            shellIntegrationStatusLabel.stringValue =
                "Adds prompt navigation (⌘↑/⌘↓), failed-command indicators, and instant cwd tracking. Installs one line into ~/.zshrc."
            shellIntegrationButton.isEnabled = true
            shellIntegrationButton.title = "Install for zsh…"
        }
    }

    // MARK: - Actions

    @objc private func opacitySliderChanged(_ sender: NSSlider) {
        let opacity = sender.doubleValue
        mutateConfig { $0.window.opacity = opacity }
        updateOpacityLabel()
        applyOpacityChange()
    }

    @objc private func themeChanged(_ sender: NSPopUpButton) {
        let names = themeSelectionNames
        let index = sender.indexOfSelectedItem
        guard index >= 0 && index < names.count else { return }
        mutateConfig { $0.theme.name = names[index] }
        // Posts .themeDidChange, which every window observes to repaint live
        // (chrome + open terminals) and sets the matching NSApp appearance.
        Theme.shared.setSelection(names[index])
    }

    @objc private func blurCheckboxChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig { $0.window.enableBlur = enabled }
        showRestartAlert()
    }

    @objc private func restoreSessionChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig { $0.behavior.restoreSession = enabled }
    }

    @objc private func alarmEnabledChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig {
            if $0.alarm == nil { $0.alarm = AlarmConfig() }
            $0.alarm?.enabled = enabled
        }
        mainWindowController?.applyRuntimeConfig(config)
    }

    /// Writes the choice into `config`, adding a `[queue]` section only if
    /// absent so its other keys stay.
    static func settingQueueEnabled(_ enabled: Bool, in config: inout Config) {
        if config.queue == nil {
            config.queue = QueueConfig()
        }
        config.queue?.enabled = enabled
    }

    @objc private func queueEnabledChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig { Self.settingQueueEnabled(enabled, in: &$0) }
        updateQueueControlsEnabled()
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func queueMaxRunningChanged(_ sender: NSSlider) {
        let count = sender.integerValue
        mutateConfig {
            if $0.queue == nil { $0.queue = QueueConfig() }
            $0.queue?.maxRunning = count
        }
        updateQueueMaxRunningLabel()
        mainWindowController?.applyRuntimeConfig(config)
    }

    /// `[queue] review` choices in popup order.
    private static let queueReviewOptions: [(title: String, value: QueueReviewMode)] = [
        ("Show it to me; I decide", .suggest),
        ("Send work back; I accept", .send_back),
        ("Send work back and accept it", .accept),
        ("Off: no reviewer", .off)
    ]

    /// The popup item for a stored value, in any spelling the queue accepts.
    /// Unknown or missing values select the default, `suggest`.
    private static func queueReviewIndex(_ configValue: String?) -> Int {
        let mode = configValue.flatMap(QueueReviewMode.init(name:)) ?? .suggest
        return queueReviewOptions.firstIndex { $0.value == mode } ?? 0
    }

    @objc private func queueReviewChanged(_ sender: NSPopUpButton) {
        let mode = Self.queueReviewOptions[safe: sender.indexOfSelectedItem]?.value ?? .suggest
        mutateConfig {
            if $0.queue == nil { $0.queue = QueueConfig() }
            $0.queue?.review = mode.rawValue
        }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func sandboxEnabledChanged(_ sender: NSButton) {
        setSandbox(\.enabled, to: sender.state == .on)
    }

    @objc private func sandboxAutoApproveChanged(_ sender: NSButton) {
        setSandbox(\.autoApprove, to: sender.state == .on)
    }

    @objc private func sandboxNetworkChanged(_ sender: NSButton) {
        setSandbox(\.allowNetwork, to: sender.state == .on)
    }

    /// Adds a `[sandbox]` section only if absent, so its other keys stay.
    private func setSandbox(_ key: WritableKeyPath<SandboxConfig, Bool>, to value: Bool) {
        mutateConfig {
            var sandbox = $0.sandbox ?? SandboxConfig()
            sandbox[keyPath: key] = value
            $0.sandbox = sandbox
        }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func riskWarningsChanged() {
        reloadRiskIgnores()
    }

    /// Lists what the risky change alarm ignores, newest first, each with
    /// Remove; or why the list can't be read.
    private func reloadRiskIgnores(error removeError: String? = nil) {
        let (list, readError) = RiskCenter.shared.ignored()
        for v in riskIgnoredStack.arrangedSubviews {
            riskIgnoredStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        riskIgnoredIDs = list.map { ($0.repository, $0.ignore.id) }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        for (index, entry) in list.enumerated() {
            let label = NSTextField(wrappingLabelWithString: entry.ignore.label)
            label.font = NSFont.systemFont(ofSize: 12)
            label.textColor = AppTheme.primaryText
            label.preferredMaxLayoutWidth = 340
            let detail = NSTextField(labelWithString: (entry.repository as NSString).lastPathComponent + " · " + formatter.string(from: entry.ignore.at))
            detail.font = NSFont.systemFont(ofSize: 11)
            detail.textColor = AppTheme.secondaryText
            detail.toolTip = entry.repository
            detail.lineBreakMode = .byTruncatingTail
            let text = NSStackView(views: [label, detail])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 1
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let remove = NSButton(title: "Remove", target: self, action: #selector(removeRiskIgnoreClicked(_:)))
            remove.bezelStyle = .rounded
            remove.tag = index
            remove.setAccessibilityLabel("Stop ignoring: \(entry.ignore.label)")
            remove.setContentHuggingPriority(.required, for: .horizontal)
            let row = NSStackView(views: [text, remove])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            riskIgnoredStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: riskIgnoredStack.widthAnchor).isActive = true
        }
        let error = removeError ?? readError ?? ""
        riskIgnoredError.stringValue = error
        riskIgnoredError.isHidden = error.isEmpty
        riskIgnoredHeading.isHidden = list.isEmpty && error.isEmpty
        riskIgnoredStack.isHidden = list.isEmpty
    }

    /// Each Remove button's ignore, by tag.
    private var riskIgnoredIDs: [(repository: String, id: String)] = []

    @objc private func removeRiskIgnoreClicked(_ sender: NSButton) {
        guard riskIgnoredIDs.indices.contains(sender.tag) else { return }
        let entry = riskIgnoredIDs[sender.tag]
        let error = RiskCenter.shared.removeIgnored(repository: entry.repository, id: entry.id)
        reloadRiskIgnores(error: error)
    }

    @objc private func arcadeEnabledChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig {
            if $0.arcade == nil {
                $0.arcade = ArcadeConfig()
            }
            $0.arcade?.enabled = enabled
        }
    }

    @objc private func confirmCloseChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig { $0.behavior.confirmClose = enabled }
    }

    /// Popup title meaning "no family configured — use the system mono font".
    private static let systemDefaultFontTitle = "System Default"

    /// Font families suitable for the terminal: every installed fixed-pitch
    /// family, plus families whose name marks them as coding/Nerd fonts (the
    /// non-"Mono" Nerd Font variants report a proportional trait but are still
    /// usable), plus a few common names. Sorted and de-duplicated.
    private func terminalFontFamilies() -> [String] {
        let manager = NSFontManager.shared
        let fixedPitch = UInt(NSFontTraitMask.fixedPitchFontMask.rawValue)
        let nameHints = ["mono", "nerd", "code", "consol", "courier"]

        var families = Set<String>(["JetBrains Mono", "SF Mono", "Monaco", "Menlo"])

        for family in manager.availableFontFamilies {
            let lower = family.lowercased()
            if nameHints.contains(where: lower.contains) {
                families.insert(family)
                continue
            }
            if let members = manager.availableMembers(ofFontFamily: family),
               members.contains(where: { ($0.count > 3 ? ($0[3] as? UInt ?? 0) : 0) & fixedPitch != 0 }) {
                families.insert(family)
            }
        }

        return families.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    @objc private func fontFamilyChanged(_ sender: NSPopUpButton) {
        if let selectedTitle = sender.selectedItem?.title {
            mutateConfig { $0.font.family = selectedTitle }
            applyFontChanges()
        }
    }

    @objc private func fontSizeSliderChanged(_ sender: NSSlider) {
        let size = Int(sender.doubleValue)
        mutateConfig { $0.font.size = size }
        updateFontSizeLabel()
        applyFontChanges()
    }

    @objc private func boldIsBrightChanged(_ sender: NSButton) {
        let on = sender.state == .on
        mutateConfig { $0.font.boldIsBright = on }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func paddingSliderChanged(_ sender: NSSlider) {
        let padding = Int(sender.doubleValue)
        mutateConfig { $0.window.padding = padding }
        updatePaddingLabel()
        mainWindowController?.applyRuntimeConfig(config)
    }

    /// `[cursor] shape` choices in popup order.
    private static let cursorShapeOptions: [(title: String, value: String)] = [
        ("Block", "block"),
        ("Bar", "ibeam"),
        ("Underline", "underline")
    ]

    @objc private func cursorShapeChanged(_ sender: NSPopUpButton) {
        guard let shape = Self.cursorShapeOptions[safe: sender.indexOfSelectedItem]?.value else { return }
        mutateConfig { $0.cursor.shape = shape }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func cursorBlinkChanged(_ sender: NSButton) {
        let on = sender.state == .on
        mutateConfig { $0.cursor.blink = on }
        mainWindowController?.applyRuntimeConfig(config)
    }

    /// Sent when the field is left or Return is pressed, changed or not. A
    /// smaller value drops lines from every open pane, so only a number the
    /// person changed is saved and applied.
    @objc private func scrollbackChanged(_ sender: NSTextField) {
        let typed = Int(sender.stringValue.trimmingCharacters(in: .whitespaces))
        guard let typed, typed != shownScrollback else {
            sender.stringValue = String(shownScrollback)
            return
        }
        mutateConfig { $0.behavior.scrollbackLines = max(-1, typed) }
        showScrollback()
        mainWindowController?.applyRuntimeConfig(config)
    }

    private func showScrollback() {
        shownScrollback = config.behavior.scrollbackLines
        scrollbackField.stringValue = String(shownScrollback)
    }

    @objc private func fileOpenModeChanged(_ sender: NSPopUpButton) {
        let mode = sender.indexOfSelectedItem == 1 ? "builtin" : "terminal"
        mutateConfig { Self.ensuringEditor(&$0); $0.editor?.fileOpenMode = mode }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func editorFontSizeChanged(_ sender: NSSlider) {
        let size = Int(sender.doubleValue)
        mutateConfig { Self.ensuringEditor(&$0); $0.editor?.fontSize = size }
        updateEditorFontSizeLabel()
        // An unset diff size follows the editor, so its slider does too.
        if config.diff.fontSize == nil {
            diffFontSizeSlider.doubleValue = Double(size)
            updateDiffFontSizeLabel()
        }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func diffFontSizeChanged(_ sender: NSSlider) {
        let size = Int(sender.doubleValue)
        mutateConfig { $0.diff.fontSize = size }
        updateDiffFontSizeLabel()
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func sidebarFontSizeChanged(_ sender: NSSlider) {
        let size = sender.doubleValue
        mutateConfig { $0.sidebar = SidebarConfig(fontSize: size) }
        updateSidebarFontSizeLabel()
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func editorFontFamilyChanged(_ sender: NSPopUpButton) {
        let title = sender.selectedItem?.title ?? Self.systemDefaultFontTitle
        let family = (title == Self.systemDefaultFontTitle) ? "" : title
        mutateConfig { Self.ensuringEditor(&$0); $0.editor?.fontFamily = family }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func wordWrapChanged(_ sender: NSButton) {
        let on = sender.state == .on
        mutateConfig { Self.ensuringEditor(&$0); $0.editor?.wordWrap = on }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func showHiddenFilesChanged(_ sender: NSButton) {
        let on = sender.state == .on
        mutateConfig { Self.ensuringEditor(&$0); $0.editor?.showHiddenFiles = on }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func liveReloadChanged(_ sender: NSButton) {
        let on = sender.state == .on
        mutateConfig { Self.ensuringEditor(&$0); $0.editor?.liveReload = on }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func markdownReadModeChanged(_ sender: NSButton) {
        let on = sender.state == .on
        mutateConfig { Self.ensuringEditor(&$0); $0.editor?.markdownReadMode = on }
        mainWindowController?.applyRuntimeConfig(config)
    }

    /// Approval mode strings indexed to match the popup item order.
    private static let approvalModes = ApprovalMode.allCases.map(\.rawValue)

    private static func approvalModeIndex(_ mode: String) -> Int {
        approvalModes.firstIndex(of: ApprovalMode(configValue: mode).rawValue) ?? 0
    }

    /// Perhaps from another window on the host.
    @objc private func hostApprovalModeChanged() {
        guard let mode = RemoteWindow.current?.approvalMode else { return }
        approvalModePopup.selectItem(at: Self.approvalModeIndex(mode))
    }

    @objc private func approvalModeChanged(_ sender: NSPopUpButton) {
        let mode = Self.approvalModes[safe: sender.indexOfSelectedItem] ?? "ask"
        // The host's agents run under the host's mode, not this Mac's.
        if let remote = RemoteWindow.current {
            let sandboxed = PaneLaunch.sandboxApprovalMode(ApprovalMode(configValue: mode),
                                                           autoApprove: config.sandbox?.autoApprove ?? true)
            return remote.setApprovalMode(mode, sandboxMode: sandboxed.rawValue)
        }
        mutateConfig { Self.ensuringApproval(&$0); $0.approval?.mode = mode }
        mainWindowController?.applyRuntimeConfig(config)
    }

    /// `[changes] show_on_agent_done` choices in popup order.
    static let showChangesOnAgentDoneOptions: [(title: String, value: ChangesShowOnAgentDone)] = [
        ("Show the changes beside the agent", .split),
        ("Show the changes in a background tab", .tab),
        ("Do nothing", .off)
    ]

    /// The popup item for a stored value. Unknown or missing values select
    /// the default, `split`, matching `ChangesShowOnAgentDone(configValue:)`.
    static func showChangesOnAgentDoneIndex(_ configValue: String?) -> Int {
        let setting = ChangesShowOnAgentDone(configValue: configValue)
        return showChangesOnAgentDoneOptions.firstIndex { $0.value == setting } ?? 0
    }

    /// Writes the choice into `config`, adding a `[changes]` section if absent.
    static func settingShowChangesOnAgentDone(_ value: ChangesShowOnAgentDone, in config: inout Config) {
        if config.changes == nil {
            config.changes = ChangesConfig()
        }
        config.changes?.showOnAgentDone = value.rawValue
    }

    @objc private func showChangesOnAgentDoneChanged(_ sender: NSPopUpButton) {
        let value = Self.showChangesOnAgentDoneOptions[safe: sender.indexOfSelectedItem]?.value ?? .split
        mutateConfig { Self.settingShowChangesOnAgentDone(value, in: &$0) }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func autoAllowChanged(_ sender: NSTextField) {
        let globs = Self.parseGlobs(sender.stringValue)
        mutateConfig { Self.ensuringApproval(&$0); $0.approval?.autoAllow = globs }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func alwaysAskChanged(_ sender: NSTextField) {
        let globs = Self.parseGlobs(sender.stringValue)
        mutateConfig { Self.ensuringApproval(&$0); $0.approval?.alwaysAsk = globs }
        mainWindowController?.applyRuntimeConfig(config)
    }

    @objc private func worktreeAutoApproveChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig { Self.ensuringApproval(&$0); $0.approval?.worktreeAutoApprove = enabled }
        mainWindowController?.applyRuntimeConfig(config)
    }

    // MARK: - Notifications

    @objc private func notificationsEnabledChanged(_ sender: NSButton) {
        applyNotificationChange { $0.enabled = sender.state == .on }
        updateNotificationControlsEnabled()
    }

    @objc private func notifyNeedsInputChanged(_ sender: NSButton) {
        applyNotificationChange { $0.needsInput = sender.state == .on }
    }

    @objc private func notifyFinishedChanged(_ sender: NSButton) {
        applyNotificationChange { $0.finished = sender.state == .on }
    }

    @objc private func notifyCommandFailedChanged(_ sender: NSButton) {
        applyNotificationChange { $0.commandFailed = sender.state == .on }
    }

    @objc private func notifyLongCommandChanged(_ sender: NSButton) {
        applyNotificationChange { $0.longRunningCommand = sender.state == .on }
    }

    @objc private func longCommandThresholdChanged(_ sender: NSTextField) {
        let seconds = max(1, sender.integerValue)
        sender.integerValue = seconds
        applyNotificationChange { $0.longRunningThresholdSeconds = seconds }
    }

    @objc private func backgroundGraceChanged(_ sender: NSTextField) {
        let seconds = max(0, sender.integerValue)
        sender.integerValue = seconds
        applyNotificationChange { $0.backgroundGraceSeconds = seconds }
    }

    /// Persist a notification-config edit, push it to the running coordinator,
    /// and — if the change leaves at least one trigger active — verify the app
    /// can actually deliver: prompt if macOS has never asked, or point the user
    /// at System Settings if Cortland is blocked there. Checking only here (a
    /// user toggling a setting) keeps us from ever prompting at launch.
    private func applyNotificationChange(_ apply: (inout NotificationsConfig) -> Void) {
        mutateConfig {
            Self.ensuringNotifications(&$0)
            var n = $0.notifications ?? NotificationsConfig()
            apply(&n)
            $0.notifications = n
        }
        mainWindowController?.applyRuntimeConfig(config)
        if config.notifications?.anyTriggerActive == true {
            mainWindowController?.ensureNotificationAuthorization { [weak self] status in
                if status == .denied { self?.showNotificationsDeniedAlert() }
            }
        }
    }

    /// Cortland's notifications are switched off at the system level, so the
    /// toggles the user just enabled can't deliver anything. Say so once per
    /// Preferences session and offer the jump to the right System Settings pane.
    private var didWarnNotificationsDenied = false
    private func showNotificationsDeniedAlert() {
        guard !didWarnNotificationsDenied else { return }
        didWarnNotificationsDenied = true

        let alert = NSAlert()
        alert.messageText = "Notifications are off in System Settings"
        alert.informativeText = "macOS is blocking Cortland's notifications, so the alerts you just enabled won't appear. Allow them under System Settings > Notifications > Cortland."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        let openSettings = {
            let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
            NSWorkspace.shared.open(url)
        }
        if let window {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { openSettings() }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            openSettings()
        }
    }

    private static func ensuringNotifications(_ config: inout Config) {
        if config.notifications == nil {
            config.notifications = NotificationsConfig()
        }
    }

    /// Split a comma-separated glob list into trimmed, non-empty patterns.
    static func parseGlobs(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    @objc private func installShellIntegrationClicked(_ sender: NSButton) {
        ShellIntegration.installScripts()

        let alert = NSAlert()
        do {
            let added = try ShellIntegration.installInZshrc()
            alert.messageText = added ? "Shell Integration Installed" : "Already Installed"
            alert.informativeText = added
                ? "Added one line to ~/.zshrc. Open a new tab (or run `source ~/.zshrc`) to activate it. For bash, source ~/.config/cortland/shell-integration/cortland.bash from your ~/.bashrc."
                : "~/.zshrc already sources the Cortland shell integration."
            alert.alertStyle = .informational
        } catch {
            alert.messageText = "Installation Failed"
            alert.informativeText = "Could not modify ~/.zshrc: \(error.localizedDescription)"
            alert.alertStyle = .warning
        }
        alert.addButton(withTitle: "OK")
        alert.runModal()
        updateShellIntegrationStatus()
    }

    private func updateAgentIntegrationStatuses() {
        let delegateOn = config.skills?.delegate ?? true
        let secondOpinionOn = config.skills?.secondOpinion ?? true
        for agent in AgentIntegrationInstaller.AgentID.allCases {
            let f = AgentConnection.facts(agent, delegateEnabled: delegateOn, secondOpinionEnabled: secondOpinionOn)
            agentFactsLabels[agent]?.stringValue = AgentConnection.factsLine(f)

            let missing = AgentConnection.missingSkillsLine(f)
            agentMissingSkillsLabels[agent]?.stringValue = missing ?? ""
            agentMissingSkillsLabels[agent]?.isHidden = missing == nil

            var guidance = f.state == .connected ? "" : AgentConnection.guidance(f)
            if f.detected, AgentIntegrationInstaller.status(of: agent) == .helperMissing {
                guidance += (guidance.isEmpty ? "" : " ") + AgentIntegrationInstaller.Status.helperMissing.description
            }
            agentGuidanceLabels[agent]?.stringValue = guidance
            agentGuidanceLabels[agent]?.textColor = f.state == .stale ? AppTheme.warning : AppTheme.secondaryText
            agentGuidanceLabels[agent]?.isHidden = guidance.isEmpty

            let result = agentInstallLog.record(for: agent).map { AgentConnection.installResult($0) }
            agentResultLabels[agent]?.stringValue = result?.text ?? ""
            agentResultLabels[agent]?.textColor = result?.ok == false ? AppTheme.error : AppTheme.success
            agentResultLabels[agent]?.isHidden = result == nil

            let button = agentInstallButtons[agent]
            button?.title = f.installed ? "Reinstall" : "Install"
            // Install creates the settings file for an agent that hasn't run yet;
            // Reinstall stays offered while the hooks are in.
            button?.isEnabled = f.detected || f.onPath || f.installed
            agentRemoveButtons[agent]?.isHidden = !AgentIntegrationRemoval.plan(agent).removable
        }
    }

    /// What Remove…'s preview says: a title, the body, and whether its Remove
    /// button is offered. Changes nothing.
    static func removalPreview(_ plan: AgentIntegrationRemoval.Plan, name: String) -> (title: String, body: String, canRemove: Bool) {
        if let error = plan.error {
            return ("Can't remove \(name)'s integration safely", error, false)
        }
        guard !plan.changes.isEmpty else {
            return ("Nothing of Cortland's is left for \(name).", plan.keeps.map { "–  \($0)" }.joined(separator: "\n"), false)
        }
        var body = plan.changes.map { "–  \($0)" }.joined(separator: "\n")
        if !plan.keeps.isEmpty {
            body += "\n\nIt keeps:\n" + plan.keeps.map { "–  \($0)" }.joined(separator: "\n")
        }
        return ("Removing \(name)'s integration will:", body, true)
    }

    @objc private func removeAgentIntegrationClicked(_ sender: NSButton) {
        let agents = AgentIntegrationInstaller.AgentID.allCases
        guard agents.indices.contains(sender.tag) else { return }
        let agent = agents[sender.tag]
        let preview = Self.removalPreview(AgentIntegrationRemoval.plan(agent), name: agent.displayName)
        let alert = NSAlert()
        alert.messageText = preview.title
        alert.informativeText = preview.body
        alert.alertStyle = preview.canRemove ? .informational : .warning
        if preview.canRemove {
            let remove = alert.addButton(withTitle: "Remove")
            remove.hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.addButton(withTitle: "OK")
        }
        guard alert.runModal() == .alertFirstButtonReturn, preview.canRemove else { return }
        // Planned again from the files as they are now, refusing on the same
        // terms the preview shows.
        if let error = AgentIntegrationRemoval.remove(agent) {
            let failed = NSAlert()
            failed.messageText = "Couldn't remove \(agent.displayName)'s integration"
            failed.informativeText = error
            failed.alertStyle = .warning
            failed.addButton(withTitle: "OK")
            failed.runModal()
        } else {
            agentInstallLog.set(nil, for: agent)
        }
        updateAgentIntegrationStatuses()
    }

    @objc private func showOnboardingClicked(_ sender: NSButton) {
        mainWindowController?.showOnboarding()
    }

    /// `[skills] delegate`. On installs the bundled skill, marked, into every
    /// skills root; off removes only marked copies. A user's own copy (unmarked
    /// or a symlink) is never touched.
    @objc private func delegateSkillChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig {
            if $0.skills == nil { $0.skills = SkillsConfig() }
            $0.skills?.delegate = enabled
        }
        setOptionalSkill(InstalledSkillRefresher.delegateSkillName, enabled: enabled)
    }

    /// `[skills] second-opinion`, by the same rules as delegate.
    @objc private func secondOpinionSkillChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        mutateConfig {
            if $0.skills == nil { $0.skills = SkillsConfig() }
            $0.skills?.secondOpinion = enabled
        }
        setOptionalSkill(InstalledSkillRefresher.secondOpinionSkillName, enabled: enabled)
    }

    private func setOptionalSkill(_ name: String, enabled: Bool) {
        let errors = InstalledSkillRefresher.setDelegateSkill(
            enabled: enabled,
            installRoots: enabled
                ? InstalledSkillRefresher.integratedRoots(installRoots: InstalledSkillRefresher.defaultInstallRoots())
                : InstalledSkillRefresher.defaultInstallRoots(),
            bundledSkillDirectory: InstalledSkillRefresher.bundledSkillDirectory(named: name),
            skillName: name
        )
        updateDelegateSkillUserCopyLabel()
        guard !errors.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = enabled ? "Couldn't install the \(name) skill" : "Couldn't remove the \(name) skill"
        alert.informativeText = errors.sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value.localizedDescription)" }
            .joined(separator: "\n")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Updates the "your own copy" line under each optional skill.
    private func updateDelegateSkillUserCopyLabel() {
        for (name, label) in [(InstalledSkillRefresher.delegateSkillName, delegateSkillUserCopyLabel),
                              (InstalledSkillRefresher.secondOpinionSkillName, secondOpinionSkillUserCopyLabel)] {
            guard let label else { continue }
            let userRoots = Set(InstalledSkillRefresher.userDelegateRoots(
                installRoots: InstalledSkillRefresher.defaultInstallRoots(),
                skillName: name
            ).map(\.path))
            let names = AgentIntegrationInstaller.AgentID.allCases
                .filter { userRoots.contains(AgentIntegrationInstaller.skillRoot(for: $0).path) }
                .map(\.displayName)
            label.stringValue = names.isEmpty
                ? ""
                : "Your own copy is installed (\(names.joined(separator: ", "))); Cortland leaves it alone."
            label.isHidden = names.isEmpty
        }
    }

    @objc private func installAgentIntegrationClicked(_ sender: NSButton) {
        let agents = AgentIntegrationInstaller.AgentID.allCases
        guard sender.tag >= 0 && sender.tag < agents.count else { return }
        let agent = agents[sender.tag]
        // The row says what happened and when (Linux's installAgent).
        agentInstallLog.install(agent, again: AgentIntegrationInstaller.integrationInstalled(agent)) {
            try AgentIntegrationInstaller.install(
                agent,
                bundledDelegateSkill: AgentIntegrationInstaller.delegateSkillToInstall(),
                bundledSecondOpinionSkill: AgentIntegrationInstaller.secondOpinionSkillToInstall()
            )
        }
        updateAgentIntegrationStatuses()
    }

    @objc private func rawConfigButtonClicked(_ sender: NSButton) {
        // Every control already persists on change, so there's nothing pending to
        // flush; writing our snapshot here would clobber on-disk edits. Loading
        // just recreates a default when the file is missing, without overwriting
        // an existing (or broken) one, so "Edit raw config" always opens a file.
        _ = Config.load()
        mainWindowController?.openConfigFile()
    }

    /// Set once we've warned the user that on-disk config is broken, so a
    /// stream of control changes doesn't stack a modal per click.
    private var didWarnBrokenConfig = false

    /// Apply a single-field change on top of the *latest* on-disk config, then
    /// persist and refresh our snapshot. Re-reading before writing means each
    /// control only rewrites the field the user just touched — concurrent
    /// external edits (or a ConfigWatcher reload) to *other* fields survive
    /// instead of being clobbered by this window's stale whole-file snapshot
    /// (M4). If the on-disk file failed to parse, nothing is written and the
    /// running config is left as-is, so a broken config isn't overwritten with
    /// defaults (M3); the user is told once why the change didn't stick.
    private func mutateConfig(_ apply: (inout Config) -> Void) {
        var fresh = Config.load(from: configPath)
        guard !fresh.loadDidFail else {
            warnBrokenConfigOnce()
            return
        }
        apply(&fresh)
        config = fresh
        fresh.save(to: configPath)
    }

    private func warnBrokenConfigOnce() {
        guard !didWarnBrokenConfig else { return }
        didWarnBrokenConfig = true
        let alert = NSAlert()
        alert.messageText = "Couldn't save your change"
        alert.informativeText =
            "~/.config/cortland/config.toml can't be parsed, so Cortland won't overwrite it and lose your existing settings. Fix or remove that file (a backup is at config.toml.bak), then try again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func ensuringEditor(_ config: inout Config) {
        if config.editor == nil {
            config.editor = EditorConfig()
        }
    }

    private static func ensuringApproval(_ config: inout Config) {
        if config.approval == nil {
            config.approval = ApprovalConfig()
        }
    }

    private func updateOpacityLabel() {
        let percentage = Int(opacitySlider.doubleValue * 100)
        opacityLabel.stringValue = "\(percentage)%"
    }

    private func updateFontSizeLabel() {
        let size = Int(fontSizeSlider.doubleValue)
        fontSizeLabel.stringValue = "\(size)pt"
    }

    private func updatePaddingLabel() {
        paddingLabel.stringValue = "\(Int(paddingSlider.doubleValue))px"
    }

    private func updateEditorFontSizeLabel() {
        editorFontSizeLabel.stringValue = "\(Int(editorFontSizeSlider.doubleValue))pt"
    }

    private func updateDiffFontSizeLabel() {
        diffFontSizeLabel.stringValue = "\(Int(diffFontSizeSlider.doubleValue))pt"
    }

    private func updateQueueMaxRunningLabel() {
        queueMaxRunningLabel.stringValue = "\(queueMaxRunningSlider.integerValue)"
    }

    private func updateSidebarFontSizeLabel() {
        sidebarFontSizeLabel.stringValue = String(format: "%gpt", sidebarFontSizeSlider.doubleValue)
    }

    private func applyOpacityChange() {
        mainWindowController?.applyRuntimeConfig(config)
    }

    private func applyFontChanges() {
        // This would need to be implemented to update existing terminals
        // For now, changes will apply to new terminals
        Log.debug("Font changed to \(config.font.family) \(config.font.size)pt", category: "app")
    }

    private func showRestartAlert() {
        let alert = NSAlert()
        alert.messageText = "Restart Required"
        alert.informativeText = "Please restart Cortland for the blur setting to take effect."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    override func windowDidLoad() {
        super.windowDidLoad()
    }
}

/// A top-origin container so scroll-view content lays out from the top down
/// and scrolls naturally toward the bottom.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - NSWindowDelegate
extension PreferencesWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // Closing leaves the scrollback field too, so what's typed there is saved.
        window?.makeFirstResponder(nil)
        // Nothing else to flush: every control persists its own field on change
        // via mutateConfig. Writing the whole snapshot here would clobber any
        // external edits made while this window was open (M4).
    }
}

/// Toolbar-style tab controller that titles the window after the selected
/// tab (System Settings behavior) and remembers the selection so Preferences
/// reopens where the user left it.
private final class PreferencesTabViewController: NSTabViewController {
    /// Called with the identifier of each tab the user selects.
    var onSelect: (String) -> Void = { _ in }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let tabViewItem else { return }
        view.window?.title = tabViewItem.label
        if let identifier = tabViewItem.identifier as? String {
            UserDefaults.standard.set(identifier, forKey: PreferencesWindowController.selectedTabDefaultsKey)
            onSelect(identifier)
        }
    }
}
