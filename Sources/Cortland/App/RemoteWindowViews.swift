import AppKit
import CortlandCore
import CortlandDaemonProtocol

/// Left of the tabs in a remote window: which host, and whether it's there.
final class RemoteHostPill: NSView {
    private let dot = NSView()
    private let label: NSTextField
    private(set) var isConnected = false
    var onReconnect: () -> Void = {}
    var onRemove: () -> Void = {}
    private var themeObserver: ThemeObserver?

    init(name: String) {
        label = NSTextField(labelWithString: name)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        // Over the tab bar's pull to the left; a long name still stops at the pill's widest.
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        addSubview(dot)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.menuButton)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "Reconnect Now", action: #selector(reconnectClicked), keyEquivalent: "").target = self
        self.menu = menu
        applyColors()
        themeObserver = ThemeObserver { [weak self] in self?.applyColors() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `canRemove`: whether the menu has Remove cortlandd.
    func show(_ state: RemoteWindow.State, canRemove: Bool = false) {
        isConnected = state == .connected
        // Not over a first connection, which has its own Try again.
        menu?.items.first?.isEnabled = switch state {
        case .connected, .reconnecting: true
        case .connecting, .installing, .removing, .failed, .paused: false
        }
        if let menu, canRemove != (menu.items.count > 1) {
            if canRemove {
                menu.addItem(withTitle: "Remove cortlandd from \(label.stringValue)…", action: #selector(removeClicked), keyEquivalent: "").target = self
            } else {
                menu.removeItem(at: 1)
            }
        }
        let status = switch state {
        case .connecting: "connecting"
        case .installing: "installing cortlandd"
        case .removing: "removing cortlandd"
        case .reconnecting: "reconnecting"
        case .connected: "connected"
        case .failed: "not connected"
        case .paused: "paused"
        }
        toolTip = "\(label.stringValue): \(status)"
        setAccessibilityLabel("Remote host \(label.stringValue), \(status)")
        applyColors()
    }

    @objc private func reconnectClicked() { onReconnect() }
    @objc private func removeClicked() { onRemove() }

    override func mouseDown(with event: NSEvent) { openMenu() }

    override func accessibilityPerformPress() -> Bool {
        openMenu()
        return true
    }

    private func openMenu() { menu?.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self) }

    private func applyColors() {
        layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        label.textColor = AppTheme.primaryText
        dot.layer?.backgroundColor = (isConnected ? AppTheme.success : AppTheme.error).cgColor
    }
}

/// Beside the host's name: how many windows are attached. Hidden with one.
final class RemoteWindowsPill: NSView {
    let label = NSTextField(labelWithString: "")
    private var themeObserver: ThemeObserver?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        isHidden = true
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        applyColors()
        themeObserver = ThemeObserver { [weak self] in self?.applyColors() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ others: OtherWindows) {
        isHidden = others.summary == nil
        label.stringValue = others.summary ?? ""
        toolTip = others.summary == nil ? nil : others.tooltip
        setAccessibilityLabel(others.summary.map { "\($0). \(others.tooltip)" })
    }

    private func applyColors() {
        layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        label.textColor = AppTheme.primaryText
    }
}

/// Under a terminal that another window sizes: which size, and whose.
final class TerminalSizeBadge: NSView {
    static let tip = "Another window set this terminal's size. Type here or focus this window to size it to this window."
    private let label = NSTextField(labelWithString: "")
    var text: String { label.stringValue }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        addSubview(label)
        toolTip = Self.tip
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// At the right of `width`, just under `bottom`, both the superview's.
    func show(_ text: String, under bottom: CGFloat, width: CGFloat) {
        label.stringValue = text
        label.textColor = AppTheme.mutedText
        layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        label.sizeToFit()
        let size = NSSize(width: min(label.frame.width + 10, max(0, width - 12)), height: label.frame.height + 2)
        label.frame.origin = NSPoint(x: 5, y: 1)
        frame = NSRect(x: width - 6 - size.width, y: max(0, bottom - 1 - size.height), width: size.width, height: size.height)
        isHidden = false
    }
}

/// Across the top of a remote window that has lost its host, or whose sessions
/// another window has.
final class RemoteDisconnectedBanner: NSView {
    var onReconnect: () -> Void = {}
    var onTakeBack: () -> Void = {}
    var onClose: () -> Void = {}

    let label = NSTextField(wrappingLabelWithString: "")
    /// What ssh says the person has to see to, or why taking back failed.
    let note = NSTextField(wrappingLabelWithString: "")
    private(set) var reconnect: NSButton!
    private(set) var takeBack: NSButton!
    private(set) var close: NSButton!
    private var isPaused = false
    private let line = NSView()
    private var themeObserver: ThemeObserver?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        isHidden = true
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.isSelectable = false
        note.font = .systemFont(ofSize: 11)
        note.maximumNumberOfLines = 6
        for text in [label, note] { text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        reconnect = NSButton(title: "Reconnect Now", target: self, action: #selector(reconnectClicked))
        takeBack = NSButton(title: "Take back here", target: self, action: #selector(takeBackClicked))
        close = NSButton(title: "Close window", target: self, action: #selector(closeClicked))
        let buttons = NSStackView(views: [reconnect, takeBack, close])
        for button in [reconnect!, takeBack!, close!] {
            button.controlSize = .small
            button.refusesFirstResponder = true
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let texts = NSStackView(views: [label, note])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 3
        line.wantsLayer = true
        for view in [texts, buttons, line] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            texts.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            texts.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            texts.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -12),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            buttons.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 1)
        ])
        applyColors()
        themeObserver = ThemeObserver { [weak self] in self?.applyColors() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ state: RemoteWindow.State, host: RemoteWindow) {
        let problem: String?
        switch state {
        case .connecting, .installing, .removing, .connected, .failed:
            return isHidden = true
        case .reconnecting(let text):
            isPaused = false
            label.stringValue = host.disconnectedText
            problem = text
        case .paused(let pause):
            isPaused = true
            label.stringValue = host.text(for: pause)
            problem = pause.problem
            takeBack.isHidden = pause.by == nil
            takeBack.isEnabled = !pause.isTakingBack
            takeBack.title = pause.isTakingBack ? "Taking back…" : "Take back here"
        }
        reconnect.isHidden = isPaused
        if !isPaused { takeBack.isHidden = true }
        close.isHidden = !isPaused
        note.stringValue = problem ?? ""
        note.isHidden = problem == nil
        applyColors()
        isHidden = false
    }

    // What's under it gets no clicks.
    override func mouseDown(with event: NSEvent) {}

    private func applyColors() {
        layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        line.layer?.backgroundColor = (isPaused ? AppTheme.warning : AppTheme.error).cgColor
        label.textColor = AppTheme.primaryText
        note.textColor = AppTheme.primaryText
    }

    @objc private func reconnectClicked() { onReconnect() }
    @objc private func takeBackClicked() { onTakeBack() }
    @objc private func closeClicked() { onClose() }
}

/// Over a remote window's panes until it has first connected, and while
/// cortlandd is removed.
final class RemoteFailureView: NSView {
    var onRetry: () -> Void = {}
    var onTakeOver: () -> Void = {}
    var onAlongside: () -> Void = {}
    /// Whether the box to always update is checked.
    var onInstall: (Bool) -> Void = { _ in }
    var onSkipUpdate: () -> Void = {}
    var onClose: () -> Void = {}

    let title = RemoteFailureView.label(size: 15, weight: .semibold)
    let detail = RemoteFailureView.label(size: 12)
    /// Opens `package`: what would be installed, and from where.
    private(set) var details: NSButton!
    let package = RemoteFailureView.label(size: 11)
    let always = NSButton(checkboxWithTitle: "Always update on this host", target: nil, action: nil)
    private(set) var retry: NSButton!
    private(set) var takeOver: NSButton!
    private(set) var alongside: NSButton!
    private(set) var install: QueueActionButton!
    /// Connects with the older cortlandd.
    private(set) var skipUpdate: NSButton!
    private(set) var close: NSButton!
    private let card = NSView()
    private let spinner = NSProgressIndicator()
    private var buttons: NSStackView!
    private var themeObserver: ThemeObserver?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        retry = NSButton(title: "Try again", target: self, action: #selector(retryClicked))
        retry.keyEquivalent = "\r"
        // No key: only a click takes over.
        takeOver = NSButton(title: "Take over here", target: self, action: #selector(takeOverClicked))
        takeOver.refusesFirstResponder = true
        close = NSButton(title: "Close window", target: self, action: #selector(closeClicked))
        alongside = NSButton(title: "Attach alongside", target: self, action: #selector(alongsideClicked))
        alongside.refusesFirstResponder = true
        // Only a click installs.
        install = QueueActionButton("Install and connect", primary: true, fontSize: 13, controlSize: .regular,
                                    target: self, action: #selector(installClicked))
        install.refusesFirstResponder = true
        skipUpdate = NSButton(title: "Not now", target: self, action: #selector(skipUpdateClicked))
        skipUpdate.refusesFirstResponder = true
        always.refusesFirstResponder = true
        details = NSButton(title: "Details", target: self, action: #selector(detailsClicked))
        details.isBordered = false
        details.imagePosition = .imageLeading
        details.setAccessibilityRole(.disclosureTriangle)
        buttons = NSStackView(views: [close, skipUpdate, retry, alongside, takeOver, install])
        detail.isSelectable = true
        package.isSelectable = true
        package.alignment = .left
        package.lineBreakMode = .byCharWrapping
        spinner.style = .spinning
        spinner.controlSize = .small
        let stack = NSStackView(views: [spinner, title, detail, details, package, always, buttons])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.borderWidth = 1
        card.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        addSubview(card)
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            card.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24)
        ])
        applyColors()
        themeObserver = ThemeObserver { [weak self] in self?.applyColors() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ state: RemoteWindow.State, host: RemoteWindow) {
        switch state {
        case .connected, .reconnecting, .paused:
            isHidden = true
        case .connecting:
            showProgress("Connecting to \(host.name)…")
            buttons.isHidden = true
        case .removing:
            showProgress("Removing cortlandd from \(host.name)…")
            buttons.isHidden = true
        case .installing(let step):
            showProgress(host.text(for: step))
            for button in [skipUpdate, retry, takeOver, alongside, install] { button?.isHidden = true }
            close.isHidden = false
            close.title = "Close window"
            buttons.isHidden = false
        case .failed(let failure):
            isHidden = false
            let text = RemoteWindow.text(for: failure, host: host.host)
            title.stringValue = text.title
            detail.stringValue = text.detail
            detail.isHidden = text.detail.isEmpty
            let (isTaken, canTakeOver, canShare) = switch failure {
            case .alreadyAttached(by: let label, alongside: let alongside): (true, label != nil, label != nil && alongside)
            default: (false, false, false)
            }
            let offer = failure.offer, isUpdate = offer?.from != nil
            install.isHidden = offer == nil
            install.title = isUpdate ? "Update" : "Install and connect"
            always.isHidden = !isUpdate
            always.state = .off
            let isOlder: Bool, updateFailed: Bool
            switch failure {
            case .older: (isOlder, updateFailed) = (true, false)
            case .installFailed(_, let failed): (isOlder, updateFailed) = (false, failed.from != nil)
            default: (isOlder, updateFailed) = (false, false)
            }
            skipUpdate.isHidden = !isOlder && !updateFailed
            skipUpdate.title = updateFailed ? "Connect anyway" : "Not now"
            close.isHidden = !skipUpdate.isHidden
            details.isHidden = offer == nil || isUpdate
            package.stringValue = offer.map {
                "File: \($0.file.name)\nFrom: \($0.url.absoluteString)\nSHA-256: \($0.file.sha256)\nFolder: \($0.folder) on \(host.name)"
            } ?? ""
            openDetails(false)
            applyColors()
            retry.isHidden = isTaken || offer != nil
            takeOver.isHidden = !canTakeOver
            alongside.isHidden = !canShare
            close.title = canTakeOver ? "Cancel" : "Close window"
            buttons.isHidden = false
            spinner.isHidden = true
            spinner.stopAnimation(nil)
        }
    }

    private func showProgress(_ text: String) {
        isHidden = false
        title.stringValue = text
        for view in [detail, details, package, always] as [NSView] { view.isHidden = true }
        spinner.isHidden = false
        spinner.startAnimation(nil)
    }

    private func openDetails(_ open: Bool) {
        package.isHidden = !open
        details.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        details.setAccessibilityExpanded(open)
    }

    // What's behind gets no clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { isHidden ? nil : super.hitTest(point) ?? self }
    override func mouseDown(with event: NSEvent) {}

    private static func label(size: CGFloat, weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = .systemFont(ofSize: size, weight: weight)
        label.alignment = .center
        label.preferredMaxLayoutWidth = 440
        label.isSelectable = false
        return label
    }

    private func applyColors() {
        layer?.backgroundColor = AppTheme.windowBackground.withAlphaComponent(0.6).cgColor
        card.layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        card.layer?.borderColor = AppTheme.border.cgColor
        title.textColor = AppTheme.primaryText
        // What the person agrees to has to be easy to read.
        detail.textColor = install.isHidden ? AppTheme.mutedText : AppTheme.primaryText
        package.textColor = AppTheme.primaryText
        details.contentTintColor = AppTheme.primaryText
        always.attributedTitle = NSAttributedString(string: always.title, attributes: [
            .foregroundColor: AppTheme.primaryText, .font: NSFont.systemFont(ofSize: 12)
        ])
        install.restyle()
    }

    @objc private func retryClicked() { onRetry() }
    @objc private func takeOverClicked() { onTakeOver() }
    @objc private func alongsideClicked() { onAlongside() }
    @objc private func installClicked() { onInstall(always.state == .on) }
    @objc private func skipUpdateClicked() { onSkipUpdate() }
    @objc private func detailsClicked() { openDetails(package.isHidden) }
    @objc private func closeClicked() { onClose() }
}

/// In the Agents panel: what other windows opened, each with Open here. No
/// height with none.
final class OpenedElsewhereView: NSStackView {
    private(set) var sessions: [SessionInfo] = []

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ sessions: [SessionInfo]) {
        guard sessions != self.sessions else { return }
        self.sessions = sessions
        rebuild()
    }

    func rebuild() {
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        edgeInsets = sessions.isEmpty ? NSEdgeInsets() : NSEdgeInsets(top: 10, left: 0, bottom: 6, right: 0)
        guard !sessions.isEmpty else { return }
        let header = NSTextField(labelWithString: "OPEN IN ANOTHER WINDOW")
        header.font = SidebarText.font(10, weight: .semibold)
        header.textColor = AppTheme.secondaryText
        addArrangedSubview(header)
        for session in sessions {
            let name = NSTextField(labelWithString: OtherWindows.title(of: session))
            name.font = SidebarText.font(12)
            name.textColor = AppTheme.primaryText
            name.lineBreakMode = .byTruncatingTail
            name.toolTip = session.cwd
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let open = NSButton(title: "Open here", target: self, action: #selector(openClicked(_:)))
            open.identifier = NSUserInterfaceItemIdentifier(session.sessionId)
            open.controlSize = .small
            open.font = SidebarText.font(11)
            open.setAccessibilityLabel("Open \(name.stringValue) here")
            let row = NSStackView(views: [name, open])
            row.distribution = .fill
            addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
    }

    @objc private func openClicked(_ sender: NSButton) {
        if let id = sender.identifier?.rawValue { RemoteWindow.current?.openHere(id) }
    }
}

/// In place of a panel that can't show a host's files or sessions.
final class RemoteUnavailableViewController: NSViewController {
    private let text: String

    init(text: String) {
        self.text = text
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = SidebarText.font(12)
        label.textColor = AppTheme.mutedText
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        ])
    }
}
