import AppKit

/// The first-run setup window (OnboardingModel). Shown once on the launch after
/// config.toml is created; reopened from the command palette ("Show First-Run
/// Setup") or Preferences > General. Nothing changes on the machine unless
/// Connect is pressed.
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    let model: OnboardingModel
    private weak var mainWindowController: MainWindowController?
    /// Called once, when the window closes by any route. `finished` is true
    /// when Done closed it.
    var onDismiss: (_ finished: Bool) -> Void = { _ in }
    private var finished = false
    private let body = NSStackView()
    private let buttons = NSStackView()
    private var agentChecks: [AgentIntegrationInstaller.AgentID: NSButton] = [:]

    init(model: OnboardingModel = OnboardingModel(), mainWindowController: MainWindowController?) {
        self.model = model
        self.mainWindowController = mainWindowController
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Cortland Setup"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildFrame()
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildFrame() {
        guard let content = window?.contentView else { return }
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 10
        body.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedStackHost()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(body)
        scroll.documentView = doc

        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)
        content.addSubview(buttons)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            scroll.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -16),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            body.topAnchor.constraint(equalTo: doc.topAnchor),
            body.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)
        ])
    }

    // MARK: - Rendering

    private func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                       secondary: Bool = false) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = secondary ? .secondaryLabelColor : .labelColor
        l.preferredMaxLayoutWidth = 540
        return l
    }

    private func button(_ title: String, _ action: Selector, primary: Bool = false) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        if primary { b.keyEquivalent = "\r" }
        return b
    }

    /// Rebuilds the page for the current step.
    func render() {
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        agentChecks = [:]
        body.addArrangedSubview(label(model.stepLabel, size: 11, secondary: true))
        body.addArrangedSubview(label(model.step.title, size: 20, weight: .semibold))
        switch model.step {
        case .welcome: renderWelcome()
        case .connect: renderConnect()
        case .start: renderStart()
        }

        if !model.isLastStep { buttons.addArrangedSubview(button("Skip setup", #selector(skip))) }
        if model.step == .connect {
            let connect = button(model.connectTitle, #selector(connectSelected))
            connect.isEnabled = !model.selected.isEmpty
            buttons.addArrangedSubview(connect)
            buttons.addArrangedSubview(button("Check again", #selector(checkAgain)))
            buttons.addArrangedSubview(button("Agent preferences…", #selector(openAgentPreferences)))
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.addArrangedSubview(spacer)
        if model.canGoBack { buttons.addArrangedSubview(button("Back", #selector(back))) }
        buttons.addArrangedSubview(button(model.primaryTitle, #selector(primary), primary: true))
    }

    private func renderWelcome() {
        body.addArrangedSubview(label(
            "A terminal for working with coding agents. It runs your shell as it is, and shows what each agent "
                + "is doing: working, waiting for you, or done."
        ))
        body.addArrangedSubview(label(
            "This takes a minute. Nothing changes on your Mac unless you choose it on the next pages."
        ))
        for (i, item) in OnboardingModel.overview.enumerated() {
            body.addArrangedSubview(label("\(i + 1). \(item.title)", weight: .medium))
            body.addArrangedSubview(label(item.detail, size: 12, secondary: true))
        }
        body.addArrangedSubview(label(
            "Skip setup leaves everything as it is and gives you a terminal. You can come back here any time from "
                + "the command palette (\"Show First-Run Setup\") or Preferences → General.",
            size: 12, secondary: true
        ))
    }

    private func renderConnect() {
        body.addArrangedSubview(label(
            "Connecting adds Cortland's hooks to an agent's own settings, so its state, context use and cost show "
                + "up live, and its file edits can go through Cortland for review. The hooks do nothing while "
                + "Cortland isn't running."
        ))
        body.addArrangedSubview(label(
            "Cortland looks for three things without running anything: the agent's command on PATH, its settings "
                + "folder, and Cortland's hooks in that folder. Whether you're signed in is up to the agent: it "
                + "asks when you start it.",
            size: 12, secondary: true
        ))
        for agent in AgentIntegrationInstaller.AgentID.allCases {
            guard let f = model.facts(for: agent) else { continue }
            let check = NSButton(checkboxWithTitle: agent.displayName, target: self, action: #selector(toggleAgent(_:)))
            check.tag = AgentIntegrationInstaller.AgentID.allCases.firstIndex(of: agent) ?? 0
            check.font = .systemFont(ofSize: 13, weight: .medium)
            check.state = model.selected.contains(agent) ? .on : .off
            check.isEnabled = model.canSelect(agent)
            check.setAccessibilityLabel("Connect \(agent.displayName)")
            agentChecks[agent] = check
            body.addArrangedSubview(check)
            let lines = OnboardingModel.factLines(f)
            for line in [lines.cli, lines.settings, lines.hooks] {
                body.addArrangedSubview(label("    " + line, size: 12, secondary: true))
            }
            let note = label("    " + model.note(for: agent), size: 12)
            if case .some(.some) = model.results[agent] { note.textColor = .systemRed }
            body.addArrangedSubview(note)
        }
        if model.noAgentFound {
            body.addArrangedSubview(label(
                "No supported agent was found. Cortland works as a plain terminal without one; install Claude Code, "
                    + "Codex, Pi or Antigravity whenever you like, then come back here or to Preferences → Agents."
            ))
        }
        body.addArrangedSubview(label(
            "Existing settings are kept; only Cortland's entries are added. Connect also installs the "
                + "cortland-panes and cortland-queue skills (and delegate, unless it's turned off).",
            size: 12, secondary: true
        ))
    }

    private func renderStart() {
        body.addArrangedSubview(label("Your terminal is ready behind this window. A few ways in:"))
        body.addArrangedSubview(button("Open a project…", #selector(openProject)))
        body.addArrangedSubview(label("Pick a folder and open a terminal there.", size: 12, secondary: true))
        body.addArrangedSubview(button("Recall a session…", #selector(recallSession)))
        body.addArrangedSubview(label("Pick up an earlier agent conversation.", size: 12, secondary: true))
        let agents = model.startableAgents
        if !agents.isEmpty {
            body.addArrangedSubview(label("Start an agent in a new tab", weight: .medium))
            let row = NSStackView()
            row.spacing = 8
            for agent in agents {
                let b = button(agent.displayName, #selector(startAgent(_:)))
                b.tag = AgentIntegrationInstaller.AgentID.allCases.firstIndex(of: agent) ?? 0
                row.addArrangedSubview(b)
            }
            body.addArrangedSubview(row)
            body.addArrangedSubview(label(
                "It opens the agent's own prompt and sends nothing: no request is made until you type one.",
                size: 12, secondary: true
            ))
        }
    }

    // MARK: - Actions

    private func agent(forTag tag: Int) -> AgentIntegrationInstaller.AgentID? {
        let all = AgentIntegrationInstaller.AgentID.allCases
        return all.indices.contains(tag) ? all[tag] : nil
    }

    @objc private func toggleAgent(_ sender: NSButton) {
        guard let agent = agent(forTag: sender.tag) else { return }
        model.setSelected(agent, sender.state == .on)
        render()
    }

    @objc private func connectSelected() {
        model.connectSelected()
        render()
    }

    @objc private func checkAgain() {
        model.reloadAgents()
        render()
    }

    @objc private func openAgentPreferences() {
        mainWindowController?.showPreferences(tab: "agents")
    }

    @objc private func skip() { close() }

    @objc private func back() {
        model.back()
        render()
    }

    @objc private func primary() {
        if model.next() {
            finished = true
            close()
        } else {
            render()
        }
    }

    @objc private func openProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = mainWindowController?.createNewTab(workingDirectory: url.path)
        close()
    }

    @objc private func recallSession() {
        close()
        mainWindowController?.showSessions()
    }

    @objc private func startAgent(_ sender: NSButton) {
        guard let agent = agent(forTag: sender.tag) else { return }
        _ = mainWindowController?.createNewTab(command: [AgentConnection.command(agent)])
    }

    func windowWillClose(_ notification: Notification) {
        onDismiss(finished)
        onDismiss = { _ in }
    }
}

/// Lays the page out from the top.
private final class FlippedStackHost: NSView {
    override var isFlipped: Bool { true }
}
