import AppKit

/// The first-run setup window (OnboardingModel): a guided checklist, centered
/// over the main window, which it dims. Shown once on the launch after
/// config.toml is created; reopened from the command palette ("Show First-Run
/// Setup") or Preferences > General. Nothing changes on the machine unless
/// Install is pressed. Esc, or Skip setup, closes it at any point.
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    typealias AgentID = AgentIntegrationInstaller.AgentID

    let model: OnboardingModel
    private weak var mainWindowController: MainWindowController?
    /// Called once, when the window closes by any route. `finished` is true
    /// when the person reached the end (Done, or a way in on Start).
    var onDismiss: (_ finished: Bool) -> Void = { _ in }
    /// Opens the queue panel, once setup has closed.
    lazy var openQueuePanel: () -> Void = { [weak self] in self?.mainWindowController?.showPanel(.queue) }
    private var finished = false
    private let body = NSStackView()
    private let buttons = NSStackView()
    private let indicator = NSStackView()
    private let stepLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private var dimView: NSView?
    private var stageRows: [OnboardingModel.Stage: NSView] = [:]

    /// How long Find spins before it shows what it found (the read is
    /// instant; the pause is so the person sees it happen).
    var checkDelay: TimeInterval = 0.9
    private var checkTimer: Timer?
    private var advanceTimer: Timer?
    private var hooksDoneTimer: Timer?

    static let width: CGFloat = 760
    private static let margin: CGFloat = 28
    private var textWidth: CGFloat { Self.width - 2 * Self.margin }

    init(model: OnboardingModel = OnboardingModel(), mainWindowController: MainWindowController?) {
        self.model = model
        self.mainWindowController = mainWindowController
        let window = OnboardingPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 520),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.title = "Cortland Setup"
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        super.init(window: window)
        window.delegate = self
        window.onCancel = { [weak self] in self?.close() }
        buildFrame()
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Showing

    /// Dims the main window and shows the setup centered over it.
    func present() {
        if let main = mainWindowController?.window, let content = main.contentView {
            let dim = OnboardingDimView(frame: content.bounds)
            dim.autoresizingMask = [.width, .height]
            content.addSubview(dim, positioned: .above, relativeTo: nil)
            dimView = dim
            main.addChildWindow(window!, ordered: .above)
        }
        fitToContent()
        showWindow(nil)
        window?.makeKey()
    }

    private func buildFrame() {
        guard let window, let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        content.layer?.cornerRadius = 10
        content.layer?.borderWidth = 1
        content.layer?.borderColor = AppTheme.buttonBackground.cgColor
        content.layer?.masksToBounds = true

        indicator.orientation = .horizontal
        indicator.spacing = 6
        stepLabel.font = .systemFont(ofSize: 12)
        stepLabel.textColor = AppTheme.secondaryText
        let header = NSStackView(views: [indicator, NSView(), stepLabel])
        header.orientation = .horizontal
        header.translatesAutoresizingMaskIntoConstraints = false

        body.orientation = .vertical
        body.alignment = .leading
        body.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedStackHost()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(body)
        scroll.documentView = doc

        let rule = NSView()
        rule.wantsLayer = true
        rule.layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        rule.translatesAutoresizingMaskIntoConstraints = false

        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        [header, scroll, rule, buttons].forEach(content.addSubview)
        let m = Self.margin
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: m),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -m),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: m),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -m),
            scroll.bottomAnchor.constraint(equalTo: rule.topAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            body.topAnchor.constraint(equalTo: doc.topAnchor),
            body.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -24),
            rule.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1),
            buttons.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 14),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14)
        ])
    }

    /// As tall as the page needs (the checklist grows as it goes), up to the
    /// main window; centered over it.
    private func fitToContent() {
        guard let window else { return }
        body.layoutSubtreeIfNeeded()
        let needed = body.fittingSize.height + 24 + 20 + 22 + 14 + 1 + 62
        let area = mainWindowController?.window?.frame ?? window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1200, height: 900)
        let width = min(Self.width, area.width - 64)
        let height = min(area.height - 64, needed)
        window.setFrame(NSRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height),
                        display: true, animate: window.isVisible)
    }

    // MARK: - Pieces

    private func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                       color: NSColor = AppTheme.primaryText, width: CGFloat? = nil) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.isSelectable = false
        l.preferredMaxLayoutWidth = width ?? textWidth
        return l
    }

    private func heading(_ text: String) -> NSTextField { label(text, size: 20, weight: .semibold) }
    private func note(_ text: String, width: CGFloat? = nil) -> NSTextField {
        label(text, size: 12, color: AppTheme.secondaryText, width: width)
    }

    private func button(_ title: String, _ action: Selector, primary: Bool = false, tag: Int = 0) -> OnboardingButton {
        let b = OnboardingButton(title: title, primary: primary)
        b.target = self
        b.action = action
        b.tag = tag
        if primary { b.keyEquivalent = "\r" }
        return b
    }

    private func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = spacing
        return s
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = spacing
        return s
    }

    private var busy: Bool {
        model.step == .setup && (model.checking || advanceTimer != nil || hooksDoneTimer != nil)
    }

    // MARK: - Rendering

    /// Rebuilds the page for the current state.
    func render() {
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        indicator.arrangedSubviews.forEach { $0.removeFromSuperview() }
        stageRows = [:]

        for step in OnboardingModel.Step.allCases {
            let dot = OnboardingFillView(
                color: step.rawValue <= model.step.rawValue ? AppTheme.accent : AppTheme.selection, radius: 4)
            dot.widthAnchor.constraint(equalToConstant: step == model.step ? 22 : 8).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
            indicator.addArrangedSubview(dot)
        }
        stepLabel.stringValue = model.stepLabel

        switch model.step {
        case .welcome: renderWelcome()
        case .setup: renderSetup()
        case .start: renderStart()
        }

        if model.showsSkipSetup {
            let skip = button("Skip setup", #selector(skipSetup))
            skip.toolTip = "Close this with nothing changed (Esc)"
            buttons.addArrangedSubview(skip)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.addArrangedSubview(spacer)
        if model.canGoBack { buttons.addArrangedSubview(button("Back", #selector(back))) }
        let primary = button(model.primaryTitle(busy: busy), #selector(primary), primary: true)
        primary.isEnabled = !busy
        buttons.addArrangedSubview(primary)

        if window?.isVisible == true { fitToContent() }
        if model.step == .setup, let current = stageRows[model.stage] {
            body.layoutSubtreeIfNeeded()
            current.scrollToVisible(current.bounds)
        }
    }

    private func renderWelcome() {
        body.spacing = 14
        body.addArrangedSubview(heading("Welcome to Cortland"))
        body.addArrangedSubview(label(
            "A terminal for working with coding agents. It runs your shell as it is, and shows what each agent "
                + "is doing: working, waiting for you, or done."
        ))
        body.addArrangedSubview(label("Next, Cortland sets itself up with you:"))
        for (i, item) in OnboardingModel.overview.enumerated() {
            let number = OnboardingFillView(color: AppTheme.buttonBackground, radius: 12, text: "\(i + 1)")
            number.widthAnchor.constraint(equalToConstant: 24).isActive = true
            number.heightAnchor.constraint(equalToConstant: 24).isActive = true
            let text = column([label(item.title, size: 14, weight: .medium, width: textWidth - 36),
                               note(item.detail, width: textWidth - 36)], spacing: 1)
            let r = row([number, text], spacing: 12)
            r.alignment = .top
            body.addArrangedSubview(r)
        }
        body.addArrangedSubview(label("Nothing changes on your Mac until you press Install. It takes about a minute."))
        body.addArrangedSubview(note(
            "Skip setup leaves everything as it is. You can come back here any time from the command palette ("
                + (KeyboardCommand.commandPalette.displayShortcut ?? "") + ", \"Show First-Run Setup\") or "
                + "Preferences \u{2192} General."
        ))
    }

    private func renderSetup() {
        body.spacing = 6
        let h = heading(model.setupHeading)
        body.addArrangedSubview(h)
        body.setCustomSpacing(14, after: h)
        let inner = textWidth - 28 - 24 - 14
        for stage in OnboardingModel.Stage.allCases {
            let mark = model.mark(for: stage)
            var parts: [NSView] = [label(model.stageTitle(stage), size: 15, weight: .semibold, width: inner)]
            if mark != .pending && mark != .running {
                switch stage {
                case .find: parts.append(findResult(width: inner))
                case .hooks: parts.append(hooksBody(width: inner))
                case .ready:
                    parts.append(column([label("Press Next to start working.", width: inner),
                                         note("Next, make it look the way you want, and start working.", width: inner)],
                                        spacing: 2))
                }
            }
            let markView = OnboardingMarkView(mark: mark, size: 24)
            let content = row([markView, column(parts, spacing: 6)], spacing: 14)
            content.alignment = .top
            let current = stage == model.stage && !model.setupDone
            let box = OnboardingBoxView(
                fill: current ? AppTheme.sidebarBackground : .clear,
                border: current ? AppTheme.selection : .clear
            )
            box.embed(content, inset: 14)
            box.alphaValue = mark == .pending ? 0.45 : 1
            stageRows[stage] = box
            body.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
    }

    private func findResult(width: CGFloat) -> NSView {
        let summary = model.findSummary
        var views: [NSView] = [label(summary.found, width: width)]
        if let missing = summary.missing { views.append(note(missing, width: width)) }
        return column(views, spacing: 2)
    }

    private func hooksBody(width: CGFloat) -> NSView {
        var views: [NSView] = []
        let present = model.presentAgents
        if present.isEmpty {
            views.append(label(
                "Nothing to install. Install Claude Code, Codex, Pi or Antigravity whenever you like, then add its "
                    + "hooks from Preferences \u{2192} Agents.", width: width))
            return column(views, spacing: 8)
        }
        views.append(label(
            "Hooks let Cortland show what each agent is doing, and when it needs you. They go in the agent's own "
                + "settings, and do nothing while Cortland isn't running.", width: width))
        let all = AgentID.allCases
        for f in present {
            let state = model.rowState(f.agent)
            let tag = all.firstIndex(of: f.agent) ?? 0
            let rowMark: OnboardingModel.Mark = switch state {
            case .done: .done
            case .skipped: .skipped
            case .error: .error
            case .ready: .pending
            }
            let textWidth = width - 24 - 20 - 12 - 160
            let noteLabel = note(model.rowNote(f.agent), width: textWidth)
            if state == .done { noteLabel.textColor = AppTheme.success }
            if state == .error { noteLabel.textColor = AppTheme.error }
            let text = column([label(f.agent.displayName, size: 14, weight: .medium, width: textWidth), noteLabel],
                              spacing: 3)
            var parts: [NSView] = [OnboardingMarkView(mark: rowMark, size: 20), text]
            if state == .ready || state == .error {
                let spacer = NSView()
                spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
                parts.append(spacer)
                parts.append(button("Skip", #selector(skipAgent(_:)), tag: tag))
                parts.append(button(state == .error ? "Retry" : "Install", #selector(installAgent(_:)), primary: true,
                                    tag: tag))
                // Only the footer's way forward answers Return.
                (parts.last as? NSButton)?.keyEquivalent = ""
            }
            let content = row(parts, spacing: 12)
            let box = OnboardingBoxView(
                fill: state == .done ? AppTheme.success.withAlphaComponent(0.08) : AppTheme.windowBackground,
                border: state == .done ? AppTheme.success.withAlphaComponent(0.5)
                    : state == .ready ? AppTheme.accent : AppTheme.buttonBackground
            )
            box.embed(content, inset: 10, horizontal: 12)
            box.widthAnchor.constraint(equalToConstant: width).isActive = true
            views.append(box)
        }
        let connectable = model.connectable
        if connectable.count > 1 {
            views.append(button("Install all \(connectable.count)", #selector(installAll)))
        }
        views.append(note(
            "Your existing settings are kept; only Cortland's entries are added.", width: width))
        return column(views, spacing: 8)
    }

    private func renderStart() {
        body.spacing = 12
        body.addArrangedSubview(heading("Make it yours"))
        body.addArrangedSubview(label(
            "Cortland starts with plain defaults. Set the font, text size and spacing to your liking. Changes "
                + "apply as you make them; close Preferences to come back here."
        ))
        body.addArrangedSubview(row([
            button("Font and text size\u{2026}", #selector(openTerminalPreferences)),
            button("Window opacity and blur\u{2026}", #selector(openGeneralPreferences))
        ]))
        let zoom = [KeyboardCommand.zoomIn, .zoomOut, .zoomReset].compactMap(\.displayShortcut).joined(separator: "  ")
        let shortcuts: [(String, String)] = [
            (KeyboardCommand.preferences.displayShortcut ?? "\u{2318},",
             "Preferences: fonts, theme, padding, notifications and more"),
            (zoom, "Make the terminal text bigger, smaller, or reset it"),
            ("\u{2318}K", "Every keyboard shortcut"),
            (KeyboardCommand.commandPalette.displayShortcut ?? "", "The command palette: search for any action")
        ]
        let grid = NSGridView(views: shortcuts.map { keys, what in
            [OnboardingKeyCap(keys), note(what, width: textWidth - 160)]
        })
        grid.columnSpacing = 14
        grid.rowSpacing = 4
        grid.column(at: 0).xPlacement = .leading
        // Centered: a key cap has no baseline to line up, which makes each row taller.
        grid.rowAlignment = .none
        for i in 0..<grid.numberOfRows { grid.row(at: i).yPlacement = .center }
        body.addArrangedSubview(grid)

        let start = heading("Start working")
        body.addArrangedSubview(start)
        body.setCustomSpacing(10, after: grid)
        body.addArrangedSubview(label("Your terminal is ready behind this window. Pick a way in:"))
        var ways = [
            (button("Open a project\u{2026}", #selector(openProject)), "Pick a folder and open a terminal there."),
            (button("Recall a session\u{2026}", #selector(recallSession)),
             "Pick up an earlier agent conversation (" + (KeyboardCommand.showSessions.displayShortcut ?? "") + ").")
        ]
        if model.offersQueue {
            ways.append((button("Open the Queue\u{2026}", #selector(openQueue)),
                         "For bigger work (" + (KeyboardCommand.showPanel(.queue).displayShortcut ?? "")
                             + "): plan it with an agent. Each item is built in its own git worktree, checked, reviewed "
                             + "by a second model, then left for you to accept."))
        }
        // As wide as the widest, so the notes line up.
        let buttonWidth = ways.map { $0.0.intrinsicContentSize.width }.max() ?? 0
        for (way, what) in ways {
            way.widthAnchor.constraint(equalToConstant: buttonWidth).isActive = true
            way.setContentHuggingPriority(.defaultLow, for: .horizontal)
            body.addArrangedSubview(row([way, note(what, width: textWidth - buttonWidth - 10)], spacing: 10))
        }
        let agents = model.startableAgents
        if !agents.isEmpty {
            body.addArrangedSubview(label("Start an agent in a new tab", weight: .medium))
            let all = AgentID.allCases
            body.addArrangedSubview(row(agents.map {
                button($0.displayName, #selector(startAgent(_:)), tag: all.firstIndex(of: $0) ?? 0)
            }))
            body.addArrangedSubview(note(
                "It opens the agent's own prompt and sends nothing: no request is made until you type one."))
        }
    }

    // MARK: - The checklist's timing

    /// Starts Find's spin; when it ends, the result shows and the list moves on.
    private func startCheck() {
        checkTimer?.invalidate()
        checkTimer = Timer.scheduledTimer(withTimeInterval: checkDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.checkTimer = nil
                self.model.finishCheck()
                // Found it: on after a beat, so the tick shows.
                self.advanceTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.advanceTimer = nil
                        self.model.advance()
                        self.afterChange()
                    }
                }
                self.render()
            }
        }
    }

    /// After anything that changes the checklist: once every agent is
    /// installed or skipped, the list moves on by itself.
    private func afterChange() {
        if model.hooksHandled, hooksDoneTimer == nil {
            hooksDoneTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hooksDoneTimer = nil
                    if self.model.hooksHandled { self.model.advance() }
                    self.render()
                }
            }
        }
        render()
    }

    private func stopTimers() {
        [checkTimer, advanceTimer, hooksDoneTimer].forEach { $0?.invalidate() }
        checkTimer = nil
        advanceTimer = nil
        hooksDoneTimer = nil
    }

    // MARK: - Actions

    private func agent(forTag tag: Int) -> AgentID? {
        let all = AgentID.allCases
        return all.indices.contains(tag) ? all[tag] : nil
    }

    @objc private func installAgent(_ sender: NSButton) {
        guard let agent = agent(forTag: sender.tag) else { return }
        model.connect([agent])
        afterChange()
    }

    @objc private func installAll() {
        model.connect(model.connectable)
        afterChange()
    }

    @objc private func skipAgent(_ sender: NSButton) {
        guard let agent = agent(forTag: sender.tag) else { return }
        model.skip(agent)
        afterChange()
    }

    @objc private func openTerminalPreferences() { mainWindowController?.showPreferences(tab: "terminal") }
    @objc private func openGeneralPreferences() { mainWindowController?.showPreferences(tab: "general") }

    @objc private func skipSetup() { close() }

    @objc private func back() {
        stopTimers()
        model.back()
        render()
    }

    @objc private func primary() {
        if model.isLastStep {
            finish()
        } else if model.step == .setup && !model.setupDone {
            hooksDoneTimer?.invalidate()
            hooksDoneTimer = nil
            model.advance()
            afterChange()
        } else if let next = OnboardingModel.Step(rawValue: model.step.rawValue + 1) {
            scroll.contentView.scroll(to: .zero)
            if model.goTo(next) { startCheck() }
            render()
        }
    }

    private func finish() {
        finished = true
        close()
    }

    @objc private func openProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        finish()
        mainWindowController?.createNewTab(workingDirectory: url.path)
    }

    @objc private func recallSession() {
        finish()
        mainWindowController?.showSessions()
    }

    @objc private func openQueue() {
        finish()
        openQueuePanel()
    }

    @objc private func startAgent(_ sender: NSButton) {
        guard let agent = agent(forTag: sender.tag) else { return }
        finish()
        mainWindowController?.createNewTab(command: [AgentConnection.command(agent)])
    }

    func windowWillClose(_ notification: Notification) {
        stopTimers()
        if let window { window.parent?.removeChildWindow(window) }
        dimView?.removeFromSuperview()
        dimView = nil
        onDismiss(finished)
        onDismiss = { _ in }
    }
}

// MARK: - Views

/// A borderless window that takes the keyboard; Esc closes it.
private final class OnboardingPanel: NSWindow {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel() }
}

/// Black at 50% over the main window, in every theme. Takes the clicks.
private final class OnboardingDimView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) {}
}

/// Lays the page out from the top.
private final class FlippedStackHost: NSView {
    override var isFlipped: Bool { true }
}

/// A flat button: `primary` is filled with the theme's accent, with black or
/// white text, whichever reads on it.
final class OnboardingButton: NSButton {
    private let primary: Bool

    init(title: String, primary: Bool) {
        self.primary = primary
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 6
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isEnabled: Bool { didSet { refresh() } }

    override var intrinsicContentSize: NSSize {
        let size = attributedTitle.size()
        return NSSize(width: ceil(size.width) + 28, height: 30)
    }

    private func refresh() {
        let fill = primary ? (isEnabled ? AppTheme.accent : AppTheme.buttonBackground) : .clear
        let text = primary && isEnabled ? AppTheme.readableText(on: fill) : AppTheme.primaryText
        layer?.backgroundColor = fill.cgColor
        layer?.borderWidth = primary ? 0 : 1
        layer?.borderColor = AppTheme.buttonBackground.cgColor
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: primary ? .medium : .regular),
            .foregroundColor: text.withAlphaComponent(isEnabled ? 1 : 0.5)
        ])
        invalidateIntrinsicContentSize()
    }
}

/// A filled, rounded shape, optionally with centered text (the step dots,
/// the Welcome page's numbers).
private final class OnboardingFillView: NSView {
    init(color: NSColor, radius: CGFloat, text: String? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        if let text {
            let l = NSTextField(labelWithString: text)
            l.font = .systemFont(ofSize: 12)
            l.textColor = AppTheme.primaryText
            l.translatesAutoresizingMaskIntoConstraints = false
            addSubview(l)
            l.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
            l.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A rounded box with a border around one view.
private final class OnboardingBoxView: NSView {
    init(fill: NSColor, border: NSColor) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = border.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 8
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func embed(_ view: NSView, inset: CGFloat, horizontal: CGFloat? = nil) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        let h = horizontal ?? inset
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: h),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -h)
        ])
    }
}

/// A key cap for the shortcut table.
private final class OnboardingKeyCap: NSView {
    init(_ keys: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        layer?.cornerRadius = 4
        let l = NSTextField(labelWithString: keys)
        l.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        l.textColor = AppTheme.primaryText
        l.translatesAutoresizingMaskIntoConstraints = false
        addSubview(l)
        NSLayoutConstraint.activate([
            l.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            l.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            l.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A checklist mark: an empty ring (pending), an accent arc going round
/// (running: Cortland is working), an accent ring with a dot (active: the
/// person's turn), a green tick (done), a dash (skipped), a red ! (error).
final class OnboardingMarkView: NSView {
    let mark: OnboardingModel.Mark
    private let size: CGFloat
    private let arc = CAShapeLayer()

    init(mark: OnboardingModel.Mark, size: CGFloat) {
        self.mark = mark
        self.size = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
        wantsLayer = true
        if mark == .running {
            arc.frame = bounds
            arc.path = CGPath(ellipseIn: bounds.insetBy(dx: 1, dy: 1), transform: nil)
            arc.fillColor = nil
            arc.strokeColor = AppTheme.accent.cgColor
            arc.lineWidth = 2
            arc.lineCap = .round
            arc.strokeEnd = 0.375
            layer?.addSublayer(arc)
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = 0.9
            spin.repeatCount = .infinity
            arc.add(spin, forKey: "spin")
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("\(mark)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        switch mark {
        case .done, .error:
            (mark == .done ? AppTheme.success : AppTheme.error).setFill()
            NSBezierPath(ovalIn: bounds).fill()
        case .active:
            AppTheme.accent.setStroke()
            ring.lineWidth = 2
            ring.stroke()
            AppTheme.accent.setFill()
            let d = size * 0.36
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)).fill()
        case .running, .pending, .skipped:
            AppTheme.selection.setStroke()
            ring.lineWidth = 2
            ring.stroke()
        }
        let glyph = mark == .done ? "\u{2713}" : mark == .error ? "!" : mark == .skipped ? "\u{2212}" : ""
        guard !glyph.isEmpty else { return }
        let text = NSAttributedString(string: glyph, attributes: [
            .font: NSFont.boldSystemFont(ofSize: size >= 24 ? 14 : 12),
            .foregroundColor: mark == .skipped ? AppTheme.mutedText : AppTheme.headerBackground
        ])
        let s = text.size()
        text.draw(at: NSPoint(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2))
    }
}
