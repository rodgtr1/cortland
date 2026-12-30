import Cocoa
import CortlandCore

/// The Preferences > Remote pane: the switch for cortland-api, how it's doing,
/// and how to pair a device.
final class RemotePreferencesPane: NSViewController {
    /// Changes `[remote]` in config.toml, if asked to; what it then says.
    typealias Settings = (((inout RemoteConfig) -> Void)?) -> RemoteConfig

    private let agent: RemoteAgent
    private let settings: Settings
    private let enabledCheckbox = NSButton(checkboxWithTitle: "Enable remote API", target: nil, action: nil)
    private let statusLabel = PreferencesWindowController.wrappingLabel("", fontSize: 12, maxLines: 4, preferredWidth: 420)
    private let copyURLButton = NSButton(title: "Copy", target: nil, action: nil)
    private let loginsField = NSTextField()
    private let originsField = NSTextField()
    /// What the two fields were last filled with or saved as.
    private var shown = RemoteConfig()
    private let pairCommand: String
    private var timer: Timer?
    /// A test's own, so it leaves the person's clipboard alone.
    var pasteboard = NSPasteboard.general

    init(content: NSView, agent: RemoteAgent, settings: @escaping Settings) {
        self.agent = agent
        self.settings = settings
        pairCommand = Self.pairCommand(helper: agent.service.helper)
        super.init(nibName: nil, bundle: nil)
        layOut(PreferencesFormBuilder(container: content))
        showSettings()
        show()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func pairCommand(helper: String) -> String {
        AgentIntegrationInstaller.shellQuotedIfNeeded(helper) + " --print-token"
    }

    private func layOut(_ form: PreferencesFormBuilder) {
        func help(_ text: String) -> NSTextField {
            PreferencesWindowController.wrappingLabel(text, fontSize: 11, maxLines: 0, preferredWidth: 420)
        }
        enabledCheckbox.font = NSFont.systemFont(ofSize: 13)
        enabledCheckbox.target = self
        enabledCheckbox.action = #selector(enabledChanged(_:))
        copyURLButton.target = self
        copyURLButton.action = #selector(copyURL(_:))
        copyURLButton.bezelStyle = .rounded
        copyURLButton.setAccessibilityLabel("Copy the address")
        copyURLButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        statusLabel.isSelectable = true
        let status = NSStackView(views: [statusLabel, copyURLButton])
        status.orientation = .horizontal
        status.spacing = 8

        let command = PreferencesWindowController.wrappingLabel(pairCommand, fontSize: 11, maxLines: 0, preferredWidth: 510)
        // Between words, it would split "--print-token".
        command.lineBreakMode = .byCharWrapping
        command.isSelectable = true
        command.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let copyCommandButton = NSButton(title: "Copy", target: self, action: #selector(copyCommand(_:)))
        copyCommandButton.bezelStyle = .rounded
        copyCommandButton.setAccessibilityLabel("Copy the command")

        for (field, placeholder) in [(loginsField, "Empty = this machine's Tailscale owner"),
                                     (originsField, "e.g. https://homelab.example.ts.net")] {
            field.placeholderString = placeholder
            field.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            field.target = self
            field.action = #selector(listChanged(_:))
            // Leaving the field saves it too, as on Linux.
            field.cell?.sendsActionOnEndEditing = true
        }

        form.checkbox(enabledCheckbox, gapAbove: 30)
        form.fullWidth(help("Lets your other devices on Tailscale watch and drive Cortland. Off by default. Every command is logged to ~/Library/Logs/Cortland/api.log."), gapAbove: 6)
        form.fieldLabel("Status", gapAbove: 22)
        form.fullWidth(status, gapAbove: 6)
        form.fieldLabel("Pair a device", gapAbove: 22)
        form.fullWidth(help("Every request must carry this machine's API token as \"Authorization: Bearer <token>\". Run this in a terminal outside any sandbox to print it, then paste it into the app or script. It's kept in ~/Library/Application Support/Cortland/api-token, which no sandboxed pane can read. Requests from this machine itself are refused, token or not. Run it with --rotate-token instead of --print-token to unpair every device."), gapAbove: 6)
        form.fullWidth(command, gapAbove: 8)
        form.leadingControl(copyCommandButton, gapAbove: 6)
        form.fieldLabel("Allowed logins", gapAbove: 22)
        form.fullWidth(loginsField, gapAbove: 8)
        form.fullWidth(help("Comma-separated Tailscale logins allowed to send requests. Leave empty to allow only the desktop owner's Tailscale login."), gapAbove: 6)
        form.fieldLabel("Allowed origins", gapAbove: 22)
        form.fullWidth(originsField, gapAbove: 8)
        form.fullWidth(help("Comma-separated browser origins (for a PWA). Leave empty to refuse all browser Origin headers while still allowing curl and backend clients."), gapAbove: 6)
        form.fullWidth(help("Your Mac can't be reached while it's asleep."), gapAbove: 22)
        form.finish()
    }

    // MARK: - While it's open

    override func viewWillAppear() {
        super.viewWillAppear()
        agent.onChange = { [weak self] in self?.show() }
        agent.forgetFailure(unless: settings(nil).enabled)
        agent.refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.agent.refresh() }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        timer?.invalidate()
        timer = nil
    }

    private func show() {
        let state = agent.state
        if let unavailable = agent.service.unavailable {
            enabledCheckbox.isEnabled = false
            statusLabel.stringValue = unavailable
        } else if agent.isChanging {
            enabledCheckbox.isEnabled = false
            statusLabel.stringValue = enabledCheckbox.state == .on ? "Starting…" : "Turning off…"
        } else {
            enabledCheckbox.isEnabled = true
            if let state { enabledCheckbox.state = state.isOn ? .on : .off }
            statusLabel.stringValue = state?.line ?? "Checking…"
        }
        copyURLButton.isHidden = agent.isChanging || state?.url == nil
    }

    private func showSettings() {
        shown = settings(nil)
        enabledCheckbox.state = shown.enabled ? .on : .off
        loginsField.stringValue = shown.allowedLogins.joined(separator: ", ")
        originsField.stringValue = shown.allowedOrigins.joined(separator: ", ")
    }

    // MARK: - Actions

    @objc private func enabledChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard settings({ $0.enabled = enabled }).enabled == enabled else {
            sender.state = enabled ? .off : .on
            statusLabel.stringValue = "Couldn't save the change to config.toml"
            return
        }
        agent.apply(enabled) { [weak self] in
            // What's true, in the file too.
            guard let self, let isOn = agent.state?.isOn else { return }
            _ = settings { $0.enabled = isOn }
        }
    }

    @objc private func listChanged(_ sender: NSTextField) {
        let list = PreferencesWindowController.parseGlobs(sender.stringValue)
        let key = sender === loginsField ? \RemoteConfig.allowedLogins : \RemoteConfig.allowedOrigins
        // Only looked at: the file may have been edited since.
        guard list != shown[keyPath: key] else { return }
        shown[keyPath: key] = settings { $0[keyPath: key] = list }[keyPath: key]
    }

    @objc private func copyURL(_ sender: NSButton) {
        if let url = agent.state?.url { copy(url) }
    }

    @objc private func copyCommand(_ sender: NSButton) {
        copy(pairCommand)
    }

    private func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
