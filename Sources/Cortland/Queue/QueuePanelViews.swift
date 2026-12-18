import Cocoa
import CortlandCore
import CortlandDaemonProtocol

// Small views the queue panel is built from.

/// A button that runs a closure.
final class QueueActionButton: NSButton {
    var onClick: (() -> Void)?

    convenience init(_ title: String, primary: Bool = false, onClick: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.onClick = onClick
        target = self
        action = #selector(clicked)
        bezelStyle = .rounded
        controlSize = .small
        font = NSFont.systemFont(ofSize: 12)
        if primary {
            bezelColor = AppTheme.accent
            // The accent is light in dark themes, so the default white title
            // washes out; the window background contrasts in every theme.
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: AppTheme.windowBackground,
            ])
        }
        setAccessibilityLabel(title)
    }

    @objc private func clicked() { onClick?() }
}

/// A station's dot on a track: filled (done, running), halo (needs you),
/// ring (waiting, ready) or dashed (draft), as docs/queue.md draws them.
final class QueueDotView: NSView {
    let dot: String
    let role: String
    var onClick: (() -> Void)?

    init(dot: String, role: String, size: CGFloat = 12) {
        self.dot = dot
        self.role = role
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func color(role: String) -> NSColor {
        switch role {
        case "done": return AppTheme.success
        case "running": return AppTheme.accent
        case "review", "blocked", "stale": return AppTheme.warning
        case "dropped": return AppTheme.mutedText
        default: return AppTheme.secondaryText
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(ovalIn: rect)
        let color = Self.color(role: role)
        path.lineWidth = 1.5
        switch dot {
        case "filled":
            color.setFill()
            path.fill()
        case "halo":
            color.withAlphaComponent(0.35).setFill()
            path.fill()
            color.setStroke()
            path.stroke()
        case "dashed":
            color.setStroke()
            path.setLineDash([2, 2], count: 2, phase: 0)
            path.stroke()
        default:
            color.setStroke()
            path.stroke()
        }
    }

    override func mouseUp(with event: NSEvent) { onClick?() }
    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

/// A flipped stack's document view, so the panel scrolls from the top.
final class QueueFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A clickable row (a station, a past run): a closure on click.
final class QueueClickRow: NSStackView {
    var onClick: (() -> Void)?
    override func mouseUp(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseUp(with: event) }
    }
}

enum QueueUI {
    static func label(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .regular,
                      color: NSColor = AppTheme.primaryText, wraps: Bool = true) -> NSTextField {
        let l = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.isSelectable = wraps
        if wraps { l.preferredMaxLayoutWidth = 220 }
        l.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        l.toolTip = text.count > 40 ? text : nil
        return l
    }

    static func heading(_ text: String, tip: String = "") -> NSTextField {
        let l = label(text.uppercased(), size: 10, weight: .semibold, color: AppTheme.secondaryText, wraps: false)
        if !tip.isEmpty { l.toolTip = tip }
        return l
    }

    static func vstack(_ views: [NSView], spacing: CGFloat = 4) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = spacing
        return s
    }

    static func hstack(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = spacing
        return s
    }

    /// A card: a box with a faint background around its content.
    static func card(_ content: NSView, tone: NSColor? = nil) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.backgroundColor = AppTheme.buttonBackground.withAlphaComponent(0.6).cgColor
        if let tone {
            box.layer?.borderColor = tone.cgColor
            box.layer?.borderWidth = 1
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            content.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -8),
        ])
        return box
    }

    /// Buttons that wrap onto a second row when the sidebar is narrow.
    static func buttons(_ buttons: [NSView]) -> NSView {
        guard buttons.count > 3 else { return hstack(buttons, spacing: 4) }
        return vstack([hstack(Array(buttons.prefix(3)), spacing: 4), hstack(Array(buttons.dropFirst(3)), spacing: 4)])
    }
}
