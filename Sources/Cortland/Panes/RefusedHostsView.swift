import AppKit
import CortlandCore

/// The hosts a sandbox refused, each with the allow_hosts line that would allow
/// it, to copy (Linux's src/RefusedHosts.qml): in the pane label's popup and the
/// queue drawer. Only the person can add one, in config.toml.
final class RefusedHostsView: NSStackView {
    /// Where Copy puts a line.
    static var clipboard = NSPasteboard.general

    static let footer = "Each line takes the place of the allow_hosts line there now, in ~/.config/cortland/config.toml. "
        + "It counts for panes started after that, not this one. A host you allow can receive anything the agent can read."

    init(_ refusals: Refusals, fontSize: CGFloat) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4
        translatesAutoresizingMaskIntoConstraints = false
        func add(_ view: NSView, after gap: CGFloat = 4) {
            if let last = arrangedSubviews.last { setCustomSpacing(gap, after: last) }
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        func text(_ string: String, _ color: NSColor = AppTheme.secondaryText, size: CGFloat = fontSize - 1,
                  weight: NSFont.Weight = .regular) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: string)
            label.font = .systemFont(ofSize: size, weight: weight)
            label.textColor = color
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return label
        }
        for host in refusals.hosts {
            add(text(Self.title(host), AppTheme.primaryText, size: fontSize, weight: .medium), after: 12)
            switch host.remedy {
            case .note(let note): add(text(note))
            case .line(let line, let table):
                add(text("To allow it, under \(table):"))
                add(LineBox(line, fontSize: fontSize - 1))
            }
        }
        if refusals.dropped > 0 { add(text("Refusals of other hosts, before these: \(refusals.dropped)"), after: 12) }
        if refusals.hosts.contains(where: { if case .line = $0.remedy { true } else { false } }) {
            add(text(Self.footer), after: 12)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// "example.com:443 · refused 3 times".
    static func title(_ host: RefusedHost) -> String {
        (host.name.contains(":") ? "[\(host.name)]" : host.name) + ":\(host.port) · refused "
            + (host.count == 1 ? "once" : "\(host.count) times")
    }

    /// The line, whole, and Copy.
    private final class LineBox: NSView {
        private let line: String
        private let fontSize: CGFloat
        private let button = LinkLabelButton(title: "Copy", target: nil, action: nil)

        init(_ line: String, fontSize: CGFloat) {
            self.line = line
            self.fontSize = fontSize
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = 5
            layer?.backgroundColor = AppTheme.divider.withAlphaComponent(0.5).cgColor
            let text = NSTextField(wrappingLabelWithString: line)
            text.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
            text.textColor = AppTheme.primaryText
            text.lineBreakMode = .byCharWrapping
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.isBordered = false
            button.target = self
            button.action = #selector(copyLine)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.setContentHuggingPriority(.required, for: .horizontal)
            setTitle("Copy")
            for view in [text, button] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                text.topAnchor.constraint(equalTo: topAnchor, constant: 6),
                text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
                text.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -8),
                button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                button.firstBaselineAnchor.constraint(equalTo: text.firstBaselineAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        private func setTitle(_ title: String) {
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .medium), .foregroundColor: AppTheme.accent,
            ])
        }

        @objc private func copyLine() {
            RefusedHostsView.clipboard.clearContents()
            RefusedHostsView.clipboard.setString(line, forType: .string)
            setTitle("Copied")
        }
    }
}
