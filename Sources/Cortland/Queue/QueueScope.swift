import Cocoa

extension Notification.Name {
    /// The queue panels' This repo | All switch changed; `object` is its QueueScope.
    static let queueScopeChanged = Notification.Name("CortlandQueueScopeChanged")
}

/// Which queues the queue panels show: the focused pane's (This repo), or
/// every repository with open work (All). One for the sidebar and every queue
/// tab, kept as `[queue] all_repos` in config.toml.
@MainActor
final class QueueScope {
    /// Tests replace it.
    static var shared = QueueScope()

    private(set) var all = false
    private let configPath: String

    init(configPath: String = "~/.config/cortland/config.toml") { self.configPath = configPath }

    /// config.toml as it is now.
    func take(_ config: Config) { show(config.queueAllRepos) }

    /// The switch was clicked: shown at once, and saved in place.
    func set(_ on: Bool) {
        guard on != all else { return }
        var config = Config.load(from: configPath)
        if config.queue == nil { config.queue = QueueConfig() }
        config.queue?.allRepos = on
        config.save(to: configPath)
        show(on)
    }

    private func show(_ on: Bool) {
        guard on != all else { return }
        all = on
        NotificationCenter.default.post(name: .queueScopeChanged, object: self)
    }
}

/// "This repo | All" in a queue panel's header. In the sidebar it's two equal
/// halves of the width it's given, on one track; beside a tab's title it's as
/// wide as its labels.
final class QueueScopeSwitch: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("queueScope")

    var onPick: ((_ all: Bool) -> Void)?
    var all = false { didSet { style() } }
    private let halves: Bool
    private let here = Side("This repo", tip: "The focused pane's queue")
    private let every = Side("All", tip: "Every repository with open work")
    private lazy var height = heightAnchor.constraint(equalToConstant: 24)

    init(halves: Bool) {
        self.halves = halves
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("Queues shown")
        for side in [here, every] { addSubview(side) }
        here.onClick = { [weak self] in self?.onPick?(false) }
        every.onClick = { [weak self] in self?.onPick?(true) }
        NSLayoutConstraint.activate([
            height,
            here.leadingAnchor.constraint(equalTo: leadingAnchor),
            every.leadingAnchor.constraint(equalTo: here.trailingAnchor),
            every.trailingAnchor.constraint(equalTo: trailingAnchor),
        ] + [here, every].flatMap { [
            $0.topAnchor.constraint(equalTo: topAnchor),
            $0.bottomAnchor.constraint(equalTo: bottomAnchor),
        ] })
        NSLayoutConstraint.activate(halves ? [here.widthAnchor.constraint(equalTo: every.widthAnchor)] : [here.snug, every.snug])
        style()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The theme's colors and the sidebar's text size.
    func style() {
        let radius = SidebarText.size(5)
        height.constant = SidebarText.size(24)
        layer?.cornerRadius = radius
        layer?.backgroundColor = AppTheme.windowBackground.cgColor
        layer?.borderWidth = halves ? 0 : 1
        layer?.borderColor = AppTheme.divider.cgColor
        here.style(on: !all, radius: radius)
        every.style(on: all, radius: radius)
    }

    /// One of its two sides.
    final class Side: NSView {
        let title: String
        var onClick: (() -> Void)?
        private(set) var isOn = false
        private let label: NSTextField
        /// As wide as its label is when lit, so switching moves nothing.
        fileprivate lazy var snug = widthAnchor.constraint(equalToConstant: 0)
        private var hovered = false
        private var tracking: NSTrackingArea?
        private weak var pressHolder: QueuePressHolder?

        init(_ title: String, tip: String) {
            self.title = title
            label = NSTextField(labelWithString: title)
            super.init(frame: .zero)
            wantsLayer = true
            toolTip = tip
            translatesAutoresizingMaskIntoConstraints = false
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: centerXAnchor),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.radioButton)
            setAccessibilityLabel(title)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func style(on: Bool, radius: CGFloat) {
            isOn = on
            label.font = SidebarText.font(11, weight: on ? .medium : .regular)
            snug.constant = ceil((title as NSString).size(withAttributes: [.font: SidebarText.font(11, weight: .medium)]).width) + 20
            label.textColor = on ? AppTheme.primaryText : AppTheme.secondaryText
            layer?.cornerRadius = radius
            layer?.backgroundColor = on ? AppTheme.selection.cgColor : hovered ? AppTheme.buttonBackground.cgColor : NSColor.clear.cgColor
            setAccessibilityValue(on)
        }

        private func hover(_ on: Bool) {
            hovered = on
            style(on: isOn, radius: layer?.cornerRadius ?? 0)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { hover(true) }
        override func mouseExited(with event: NSEvent) { hover(false) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
        /// The label's clicks too.
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
        override func mouseDown(with event: NSEvent) {
            pressHolder = queuePressHolder
            pressHolder?.queuePress(true)
        }
        override func mouseUp(with event: NSEvent) {
            pressHolder?.queuePress(false)
            pressHolder = nil
            if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
        }
        override func accessibilityPerformPress() -> Bool {
            onClick?()
            return true
        }
    }
}
