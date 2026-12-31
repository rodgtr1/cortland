import AppKit

/// Left of the tabs in a remote window: which host, and whether it's there.
final class RemoteHostPill: NSView {
    private let dot = NSView()
    private let label: NSTextField
    private(set) var isConnected = false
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
        setAccessibilityRole(.staticText)
        applyColors()
        themeObserver = ThemeObserver { [weak self] in self?.applyColors() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ state: RemoteWindow.State) {
        isConnected = state == .connected
        let status = switch state {
        case .connecting: "connecting"
        case .connected: "connected"
        case .failed: "not connected"
        }
        toolTip = "\(label.stringValue): \(status)"
        setAccessibilityLabel("Remote host \(label.stringValue), \(status)")
        applyColors()
    }

    private func applyColors() {
        layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        label.textColor = AppTheme.primaryText
        dot.layer?.backgroundColor = (isConnected ? AppTheme.success : AppTheme.error).cgColor
    }
}

/// Over a remote window's panes while it has no host.
final class RemoteFailureView: NSView {
    var onRetry: () -> Void = {}
    var onClose: () -> Void = {}

    let title = RemoteFailureView.label(size: 15, weight: .semibold)
    let detail = RemoteFailureView.label(size: 12)
    private(set) var retry: NSButton!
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
        close = NSButton(title: "Close window", target: self, action: #selector(closeClicked))
        buttons = NSStackView(views: [close, retry])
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
        case .connected:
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
            buttons.isHidden = false
            spinner.isHidden = true
            spinner.stopAnimation(nil)
        }
    }

    // The panes behind keep their last screen, and get no clicks.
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
