import Cocoa

/// The agent view's bar, above its pane: what it shows, and the way to keep
/// it as a tab or close it.
final class AgentViewBar: NSView {
    static let height: CGFloat = 28

    var onKeep: () -> Void = {}
    var onClose: () -> Void = {}

    private let label: NSTextField
    private let divider = NSView()
    private(set) var keepButton: NSButton!
    private(set) var closeButton: NSButton!
    private var themeObserver: ThemeObserver?

    init(title: String) {
        label = NSTextField(labelWithString: "\(title) · no pane, shown here until you leave it")
        super.init(frame: .zero)
        wantsLayer = true
        label.font = NSFont.systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        keepButton = button("Keep as tab", #selector(keepClicked))
        closeButton = button("Close", #selector(closeClicked))
        let actions = NSStackView(views: [keepButton, closeButton])
        actions.spacing = 14
        actions.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        addSubview(actions)
        addSubview(divider)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            actions.centerYAnchor.constraint(equalTo: centerYAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1)
        ])
        applyThemeColors()
        themeObserver = ThemeObserver { [weak self] in self?.applyThemeColors() }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var text: String { label.stringValue }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.isBordered = false
        button.font = NSFont.systemFont(ofSize: 12)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    private func applyThemeColors() {
        layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        divider.layer?.backgroundColor = AppTheme.divider.cgColor
        label.textColor = AppTheme.mutedText
        for button in [keepButton, closeButton].compactMap({ $0 }) {
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: AppTheme.accent
            ])
        }
    }

    @objc private func keepClicked() { onKeep() }
    @objc private func closeClicked() { onClose() }
}
