import AppKit

/// Left of the tabs in a remote window: which host, and whether it's there.
final class RemoteHostPill: NSView {
    private let dot = NSView()
    private let label: NSTextField
    private(set) var isConnected = false
    var onReconnect: () -> Void = {}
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

    func show(_ state: RemoteWindow.State) {
        isConnected = state == .connected
        // Not over a first connection, which has its own Try again.
        menu?.items.first?.isEnabled = switch state {
        case .connected, .reconnecting: true
        case .connecting, .failed, .paused: false
        }
        let status = switch state {
        case .connecting: "connecting"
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
        case .connecting, .connected, .failed:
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

/// Over a remote window's panes until it has first connected.
final class RemoteFailureView: NSView {
    var onRetry: () -> Void = {}
    var onTakeOver: () -> Void = {}
    var onClose: () -> Void = {}

    let title = RemoteFailureView.label(size: 15, weight: .semibold)
    let detail = RemoteFailureView.label(size: 12)
    private(set) var retry: NSButton!
    private(set) var takeOver: NSButton!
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
        buttons = NSStackView(views: [close, retry, takeOver])
        detail.isSelectable = true
        spinner.style = .spinning
        spinner.controlSize = .small
        let stack = NSStackView(views: [spinner, title, detail, buttons])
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
            isHidden = false
            title.stringValue = "Connecting to \(host.name)…"
            detail.isHidden = true
            buttons.isHidden = true
            spinner.isHidden = false
            spinner.startAnimation(nil)
        case .failed(let failure):
            isHidden = false
            let text = RemoteWindow.text(for: failure, host: host.host)
            title.stringValue = text.title
            detail.stringValue = text.detail
            detail.isHidden = text.detail.isEmpty
            let (isTaken, canTakeOver) = switch failure {
            case .alreadyAttached(let label): (true, label != nil)
            default: (false, false)
            }
            retry.isHidden = isTaken
            takeOver.isHidden = !canTakeOver
            close.title = canTakeOver ? "Cancel" : "Close window"
            buttons.isHidden = false
            spinner.isHidden = true
            spinner.stopAnimation(nil)
        }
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
        detail.textColor = AppTheme.mutedText
    }

    @objc private func retryClicked() { onRetry() }
    @objc private func takeOverClicked() { onTakeOver() }
    @objc private func closeClicked() { onClose() }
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
