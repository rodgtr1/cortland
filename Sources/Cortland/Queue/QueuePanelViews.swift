import Cocoa
import CortlandCore
import CortlandDaemonProtocol

// Small views the queue panel and full-tab queue view are built from.

/// Named text styles for the Queue view, scaling cleanly between the narrow
/// sidebar and the wide full-tab layout.
enum QueueTextStyle {
    case title
    case body
    case secondary
    case heading

    func size(wide: Bool) -> CGFloat { SidebarText.size(baseSize(wide: wide)) }

    private func baseSize(wide: Bool) -> CGFloat {
        switch self {
        case .title: return wide ? 14 : 13
        case .body: return wide ? 13 : 12
        case .secondary: return wide ? 12 : 11
        case .heading: return wide ? 12 : 11
        }
    }

    var defaultWeight: NSFont.Weight {
        switch self {
        case .heading: return .semibold
        default: return .regular
        }
    }

    func font(wide: Bool, weight: NSFont.Weight? = nil) -> NSFont {
        NSFont.systemFont(ofSize: size(wide: wide), weight: weight ?? defaultWeight)
    }
}

/// Told when a queue button in it is pressed, and when it's let go.
@MainActor
protocol QueuePressHolder: AnyObject {
    func queuePress(_ on: Bool)
    /// The press became a drag.
    func queueDrag()
    /// What's over its rows: an open drawer.
    var queueCovers: [NSView] { get }
}

extension NSResponder {
    /// The nearest one up the responder chain: the queue panel, for a button in it.
    @MainActor var queuePressHolder: QueuePressHolder? {
        sequence(first: self, next: \.nextResponder).lazy.compactMap { $0 as? QueuePressHolder }.first
    }
}

/// The app's action button. It runs a closure, or a target and action.
final class QueueActionButton: NSButton {
    var onClick: (() -> Void)?
    private(set) var isPrimary = false
    private var isDanger = false
    private var fontSize: CGFloat = 12
    private var buttonControlSize: NSControl.ControlSize = .small
    /// In a sidebar panel: its sizes follow `[sidebar] font_size`.
    private var inSidebar = false
    /// The second click of a double click does nothing: each must be one of its own.
    var ignoresDoubleClicks = false
    private var textSize: CGFloat { inSidebar ? SidebarText.size(fontSize) : fontSize }
    private var bezelSize: NSControl.ControlSize { inSidebar ? SidebarText.controlSize(buttonControlSize, text: fontSize) : buttonControlSize }
    private var isRestyling = false
    private weak var pressHolder: QueuePressHolder?

    override var isEnabled: Bool { didSet { restyle() } }
    override var title: String { didSet { restyle() } }

    /// Colors live in the attributed title, so a new title or state needs them again,
    /// and so does a new sidebar text size.
    func restyle() {
        guard !isRestyling else { return }
        isRestyling = true
        defer { isRestyling = false }
        if isPrimary || isDanger {
            if isEnabled {
                AppTheme.styleButton(
                    self,
                    primary: isPrimary,
                    danger: isDanger,
                    fontSize: textSize,
                    controlSize: bezelSize
                )
            } else {
                bezelColor = nil
                controlSize = bezelSize
                font = NSFont.systemFont(ofSize: textSize, weight: .regular)
                attributedTitle = NSAttributedString(string: title, attributes: [
                    .font: NSFont.systemFont(ofSize: textSize, weight: .regular),
                    .foregroundColor: AppTheme.mutedText,
                ])
            }
        } else if isBordered {
            controlSize = bezelSize
            font = NSFont.systemFont(ofSize: textSize, weight: .regular)
        }
    }

    /// AppKit drops `bezelColor` when the window isn't key, which leaves the
    /// title's color on plain gray. An enabled primary draws its own fill.
    override func draw(_ dirtyRect: NSRect) {
        guard isPrimary, isEnabled else {
            super.draw(dirtyRect)
            return
        }
        // The accent the title's color was picked for, so the two always match.
        let accent = bezelColor ?? AppTheme.accent
        let fill = isHighlighted ? accent.blended(withFraction: 0.2, of: .black) : accent
        (fill ?? accent).setFill()
        // Fill where a gray button draws its bezel. Cortland links an SDK
        // that gives AppKit's older button design, whose frame reaches past
        // the bezel by the alignment insets, so filling the whole frame makes
        // this button bigger than its neighbors and off center. Layout can
        // also make the frame taller: keep the bezel's height, centered.
        let a = alignmentRectInsets
        let box = NSRect(x: bounds.minX + a.left, y: bounds.minY + (isFlipped ? a.top : a.bottom),
                         width: bounds.width - a.left - a.right, height: bounds.height - a.top - a.bottom)
        let natural = intrinsicContentSize.height
        let height = natural > 0 ? min(box.height, natural) : box.height
        let rect = NSRect(x: box.minX, y: box.midY - height / 2, width: box.width, height: height)
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        // The title centered on that fill. The cell's own placement follows
        // the native bezel's metrics, which leave it off center on this fill.
        let size = attributedTitle.size()
        attributedTitle.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    convenience init(_ title: String, primary: Bool = false, danger: Bool = false, fontSize: CGFloat = 12,
                     controlSize: NSControl.ControlSize = .small, inSidebar: Bool = false, target: AnyObject?, action: Selector?) {
        self.init(title: title, target: target, action: action)
        self.isPrimary = primary
        self.isDanger = danger
        self.fontSize = fontSize
        self.buttonControlSize = controlSize
        self.inSidebar = inSidebar
        AppTheme.styleButton(self, primary: primary, danger: danger, fontSize: textSize, controlSize: bezelSize)
    }

    convenience init(_ title: String, primary: Bool = false, danger: Bool = false, fontSize: CGFloat = 12,
                     controlSize: NSControl.ControlSize = .small, inSidebar: Bool = false, onClick: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.onClick = onClick
        self.isPrimary = primary
        self.isDanger = danger
        self.fontSize = fontSize
        self.buttonControlSize = controlSize
        self.inSidebar = inSidebar
        target = self
        action = #selector(clicked)
        AppTheme.styleButton(self, primary: primary, danger: danger, fontSize: textSize, controlSize: bezelSize)
        setAccessibilityLabel(title)
    }

    @objc private func clicked() {
        endPress()
        onClick?()
    }

    /// AppKit tracks the whole press in here: it returns once the button is let
    /// go and its action has run.
    override func mouseDown(with event: NSEvent) {
        if ignoresDoubleClicks, event.clickCount > 1 { return }
        if isEnabled {
            pressHolder = queuePressHolder
            pressHolder?.queuePress(true)
        }
        super.mouseDown(with: event)
        endPress()
    }

    /// A disabled button isn't tracked, and would pass the click on to the row
    /// under it: a double-click on Mark ready would open the item. So would one
    /// whose second click it ignores.
    override func mouseUp(with event: NSEvent) {
        if isEnabled, !(ignoresDoubleClicks && event.clickCount > 1) { super.mouseUp(with: event) }
    }

    private func endPress() {
        pressHolder?.queuePress(false)
        pressHolder = nil
    }
}

/// A rounded pill chip used for one-click choices in Proposed plans
/// (How hands-off, Review, Sandbox, Worker, Reviewer). Clamps and wraps
/// cleanly inside narrow sidebars.
final class QueuePillButton: NSView {
    let text: String
    let isSelected: Bool
    let fromAgent: Bool
    let unlisted: Bool
    var onClick: (() -> Void)?

    private let label = NSTextField(wrappingLabelWithString: "")
    private weak var pressHolder: QueuePressHolder?
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(
        _ text: String,
        selected: Bool = false,
        fromAgent: Bool = false,
        unlisted: Bool = false,
        wide: Bool = false,
        tip: String? = nil,
        onClick: @escaping () -> Void
    ) {
        self.text = text
        self.isSelected = selected
        self.fromAgent = fromAgent
        self.unlisted = unlisted
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        let attr = NSMutableAttributedString(string: text, attributes: [
            .font: unlisted
                ? NSFont.monospacedSystemFont(ofSize: QueueTextStyle.secondary.size(wide: wide), weight: selected ? .semibold : .regular)
                : QueueTextStyle.body.font(wide: wide, weight: selected ? .semibold : .regular),
            .foregroundColor: selected ? AppTheme.primaryText : AppTheme.secondaryText,
        ])
        if fromAgent {
            attr.append(NSAttributedString(string: " \u{2726}", attributes: [
                .font: QueueTextStyle.secondary.font(wide: wide, weight: .medium),
                .foregroundColor: AppTheme.accent,
            ]))
        }
        label.attributedStringValue = attr
        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.drawsBackground = false
        label.lineBreakMode = unlisted ? .byCharWrapping : .byWordWrapping
        label.maximumNumberOfLines = 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])

        if let tip, !tip.isEmpty {
            toolTip = tip
        } else if fromAgent {
            toolTip = "Suggested by the agent"
        }
        setAccessibilityRole(.button)
        setAccessibilityLabel(text)
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func applyStyle() {
        layer?.borderWidth = 1
        if isSelected {
            layer?.backgroundColor = AppTheme.accent.withAlphaComponent(0.18).cgColor
            layer?.borderColor = AppTheme.accent.cgColor
        } else if hovered {
            layer?.backgroundColor = AppTheme.buttonBackground.withAlphaComponent(0.85).cgColor
            layer?.borderColor = AppTheme.border.cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderColor = AppTheme.border.cgColor
        }
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.height / 2, SidebarText.size(13))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        applyStyle()
    }

    override func mouseDown(with event: NSEvent) {
        pressHolder = queuePressHolder
        pressHolder?.queuePress(true)
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        pressHolder?.queuePress(false)
        pressHolder = nil
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    func fittingSize(maxWidth: CGFloat) -> NSSize {
        let innerMax = max(20, maxWidth - 20)
        label.preferredMaxLayoutWidth = innerMax
        let ls = label.fittingSize
        let w = min(maxWidth, ceil(ls.width) + 20)
        let h = max(26, ceil(ls.height) + 8)
        return NSSize(width: w, height: h)
    }
}

/// A horizontal wrapping flow container (like QML's Flow) for chips, buttons,
/// and responsive card grids.
final class QueueFlowView: NSView {
    override var isFlipped: Bool { true }

    private let hSpacing: CGFloat
    private let vSpacing: CGFloat
    private var fixedItemWidth: CGFloat?
    private var lastLayoutWidth: CGFloat = -1
    private var computedHeight: CGFloat = 0

    /// Shows these, in this order; a view that's here already stays in place.
    func show(_ views: [NSView], fixedItemWidth: CGFloat) {
        self.fixedItemWidth = fixedItemWidth
        for v in views where v.superview !== self { v.translatesAutoresizingMaskIntoConstraints = true }
        subviews = views
        needsLayout = true
    }

    init(views: [NSView], hSpacing: CGFloat = 6, vSpacing: CGFloat = 6, fixedItemWidth: CGFloat? = nil) {
        self.hSpacing = hSpacing
        self.vSpacing = vSpacing
        self.fixedItemWidth = fixedItemWidth
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for v in views {
            v.translatesAutoresizingMaskIntoConstraints = true
            addSubview(v)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: max(0, computedHeight))
    }

    override func layout() {
        super.layout()
        let width = bounds.width > 0 ? bounds.width : 240
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for sub in subviews where !sub.isHidden {
            let size: NSSize
            if let fixed = fixedItemWidth {
                let itemW = min(fixed, width)
                sub.frame = NSRect(x: 0, y: 0, width: itemW, height: 10)
                sub.layoutSubtreeIfNeeded()
                let fit = sub.fittingSize
                size = NSSize(width: itemW, height: max(24, ceil(fit.height)))
            } else if let pill = sub as? QueuePillButton {
                size = pill.fittingSize(maxWidth: width)
            } else {
                let fit = sub.fittingSize
                size = NSSize(width: min(width, ceil(fit.width)), height: ceil(fit.height))
            }

            if x > 0 && x + size.width > width + 0.5 {
                x = 0
                y += rowHeight + vSpacing
                rowHeight = 0
            }
            sub.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            x += size.width + hSpacing
            rowHeight = max(rowHeight, size.height)
        }

        let newHeight = subviews.isEmpty ? 0 : y + rowHeight
        if abs(newHeight - computedHeight) > 0.5 || abs(width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = width
            computedHeight = newHeight
            invalidateIntrinsicContentSize()
        }
    }
}

/// Sleek thin rounded progress bar matching the Linux tracks view.
final class QueueProgressBar: NSView {
    var progress: Double {
        didSet { needsDisplay = true }
    }
    var fillColor: NSColor
    private let trackColor: NSColor

    init(progress: Double, fillColor: NSColor = AppTheme.success, trackColor: NSColor = AppTheme.border.withAlphaComponent(0.6),
         height: CGFloat = 3) {
        self.progress = min(max(progress, 0), 1)
        self.fillColor = fillColor
        self.trackColor = trackColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        trackColor.setFill()
        track.fill()

        guard progress > 0 else { return }
        let fillW = max(bounds.height, bounds.width * CGFloat(progress))
        let fillRect = NSRect(x: 0, y: 0, width: min(bounds.width, fillW), height: bounds.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        fillColor.setFill()
        fillPath.fill()
    }
}

/// 1px hairline divider.
final class QueueDivider: NSView {
    init(color: NSColor = AppTheme.border.withAlphaComponent(0.55)) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// What a fix's agent is doing, under what it's fixing: on its card, in its
/// drawer. Its time goes on by itself.
final class QueueAgentLine: NSView {
    typealias Object = [String: JSONValue]

    private let next: Object
    private var line: Object
    private let now: () -> Date
    private let label: NSTextField
    /// Its words or its time changed.
    var onText: (() -> Void)?
    nonisolated(unsafe) private var timer: Timer?

    var text: String { label.stringValue }

    /// `next`: the next step it's under. `live`: `QueueNext.agentLine`'s. nil with nothing to say.
    init?(_ next: Object, live: Object?, wide: Bool, now: @escaping () -> Date) {
        let line = QueueNext.agentLine(next, live: live)
        guard let tone = line["tone"]?.stringValue else { return nil }
        (self.next, self.line, self.now) = (next, line, now)
        label = QueueUI.label("", style: .secondary, wide: wide, weight: .medium, color: Self.color(tone: tone))
        label.isSelectable = false
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("queueAgentLine")
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        if tone == "run" {
            let dot = QueueDotView(dot: "filled", role: "running", size: 8, pulses: true)
            addSubview(dot)
            NSLayoutConstraint.activate([
                dot.leadingAnchor.constraint(equalTo: leadingAnchor),
                dot.centerYAnchor.constraint(equalTo: label.firstBaselineAnchor, constant: -SidebarText.size(4)),
                label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            ])
        } else {
            label.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
        }
        say()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { timer?.invalidate() }

    /// Shows what the agent does now; false when more than the words is another,
    /// so what it's in must be built anew.
    func follow(_ live: Object?) -> Bool {
        let new = QueueNext.agentLine(next, live: live)
        guard new["state"] == line["state"] else { return false }
        line = new
        say()
        return true
    }

    private func say() {
        let text = QueueNext.agentText(line, nowMs: Int64(now().timeIntervalSince1970 * 1000))
        guard text != label.stringValue else { return }
        label.stringValue = text
        onText?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = window == nil ? nil : Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.say() }
        }
    }

    /// A next step's tone, or an agent's line's.
    static func color(tone: String) -> NSColor {
        switch tone {
        case "run": return QueueDotView.color(role: "running")
        case "needs": return QueueDotView.color(role: "review")
        case "blocked": return QueueDotView.color(role: "blocked")
        case "done": return QueueDotView.color(role: "done")
        default: return AppTheme.secondaryText
        }
    }
}

/// How long a merge check has run and what to expect, counted here each second
/// without a rebuild of the panel.
final class QueueMergeProgress: NSView {
    private let merge: [String: JSONValue]
    private let now: () -> Date
    private let label: NSTextField
    nonisolated(unsafe) private var timer: Timer?

    var text: String { label.stringValue }

    /// `merge`: a next step's. nil when none waits or runs.
    init?(_ merge: [String: JSONValue], wide: Bool, now: @escaping () -> Date) {
        (self.merge, self.now) = (merge, now)
        label = QueueUI.label("", style: .secondary, wide: wide, color: AppTheme.secondaryText)
        label.isSelectable = false
        super.init(frame: .zero)
        say()
        if text.isEmpty { return nil }
        translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor), label.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor), label.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { timer?.invalidate() }

    private func say() {
        label.stringValue = QueueNext.mergeProgress(merge, nowMs: Int64(now().timeIntervalSince1970 * 1000))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = window == nil ? nil : Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.say() }
        }
    }
}

/// A station's dot on a track: filled (done, running), halo (needs you),
/// ring (waiting, ready) or dashed (draft), as docs/queue.md draws them.
final class QueueDotView: NSView {
    let dot: String
    let role: String
    /// Fades in and out while shown (work under way); still under Reduce Motion.
    let pulses: Bool
    var onClick: (() -> Void)?

    /// `size` is the dot's at 13 point text; it grows with the text beside it.
    init(dot: String, role: String, size: CGFloat = 12, pulses: Bool = false) {
        let size = SidebarText.size(size)
        self.dot = dot
        self.role = role
        self.pulses = pulses
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
        setAccessibilityRole(.button)
        if pulses { wantsLayer = true }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard pulses, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.35
        pulse.duration = 0.9
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        layer?.add(pulse, forKey: "pulse")
    }

    static func color(role: String) -> NSColor {
        switch role {
        case "done": return AppTheme.success
        case "running": return AppTheme.accent
        case "review", "stack_ready", "stack_held": return AppTheme.accent
        case "blocked", "stale": return AppTheme.warning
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
            color.withAlphaComponent(0.7).setStroke()
            path.lineWidth = 1.0
            path.lineCapStyle = .round
            path.setLineDash([1.5, 2.2], count: 2, phase: 0)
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

/// "Lead: ● Plan search work · idle": a queue lead's pane, which a click goes
/// to. Its state follows the pane's by itself, without a rebuild of the panel.
final class QueueLeadLine: NSView {
    static let tip = "Go to the lead: this stack's workers ask it first"

    private let pane: UUID
    private let state: (UUID) -> AgentState?
    private let onClick: () -> Void
    private let name: NSTextField
    private let dot: NSTextField
    private let status: NSTextField
    private weak var pressHolder: QueuePressHolder?

    init(pane: UUID, label: String, wide: Bool, state: @escaping (UUID) -> AgentState?, onClick: @escaping () -> Void) {
        self.pane = pane
        self.state = state
        self.onClick = onClick
        func text(_ s: String) -> NSTextField {
            let l = QueueUI.label(s, style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false)
            l.toolTip = nil
            return l
        }
        let lead = text("Lead:")
        name = text(label)
        status = text("")
        dot = QueueUI.label("\u{25CF}", size: SidebarText.size(8), wraps: false)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for l in [lead, dot, status] { l.setContentCompressionResistancePriority(.required, for: .horizontal) }
        let row = QueueUI.hstack([lead, dot, name, status], spacing: 4)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        toolTip = Self.tip
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        showState()
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged(_:)), name: .paneAgentStateChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func stateChanged(_ n: Notification) {
        if (n.object as? PaneModel)?.id == pane { showState() }
    }

    private func showState() {
        let bucket = state(pane).map { AgentInbox.bucket(state: $0, approvalWaiting: false, commandFailed: false) }
        dot.textColor = AgentDashboardViewController.bucketColor(bucket ?? .quiet)
        status.stringValue = bucket.map { "\u{B7} " + AgentDashboardViewController.bucketWord($0).lowercased() } ?? ""
        status.isHidden = bucket == nil
        setAccessibilityLabel(["Lead: \(name.stringValue)", status.stringValue].filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// The whole line is the target, its labels included.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func mouseDown(with event: NSEvent) {
        pressHolder = queuePressHolder
        pressHolder?.queuePress(true)
    }

    override func mouseUp(with event: NSEvent) {
        pressHolder?.queuePress(false)
        pressHolder = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}

/// A new lead on its way ("New lead · reading the discussion and 3 items · 20s"),
/// which a click goes to once its pane is open. While its agent needs you, it's
/// the lead's own line, so that isn't hidden behind "reading".
final class QueueNewLeadLine: NSView {
    /// Nil until its pane is open.
    private let pane: UUID?
    private let state: (UUID) -> AgentState?
    private let onClick: () -> Void
    private let text: () -> String
    private let label: NSTextField
    private let words = NSView()
    private let lead: QueueLeadLine?
    private weak var pressHolder: QueuePressHolder?
    nonisolated(unsafe) private var timer: Timer?

    /// `starting`: lead_pane's; `name`: its pane's label.
    init(_ starting: [String: JSONValue], pane: UUID?, name: String, wide: Bool, now: @escaping () -> Date,
         state: @escaping (UUID) -> AgentState?, onClick: @escaping () -> Void) {
        self.pane = pane
        self.state = state
        self.onClick = onClick
        text = {
            guard pane != nil else { return "New lead \u{B7} gathering the discussion\u{2026}" }
            let count = starting["items"]?.intValue ?? 0
            let items = count == 1 ? "1 item" : "\(count) items"
            let what = starting["discussion"]?.boolValue == true ? "the discussion and \(items)" : items
            let time = Queue.clockTime(starting["since"]?.stringValue ?? "")
                .map { AgentDashboardViewController.elapsedString(since: $0, now: now()) } ?? ""
            return ["New lead", "reading \(what)", time].filter { !$0.isEmpty }.joined(separator: " \u{B7} ")
        }
        label = QueueUI.label("", style: .secondary, wide: wide, color: AppTheme.secondaryText)
        label.isSelectable = false
        lead = pane.map { QueueLeadLine(pane: $0, label: name, wide: wide, state: state, onClick: onClick) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let dot = QueueDotView(dot: "filled", role: "running", size: 8, pulses: true)
        label.translatesAutoresizingMaskIntoConstraints = false
        words.addSubview(dot)
        words.addSubview(label)
        let rows = QueueUI.vstack([words] + [lead].compactMap { $0 }, spacing: 0)
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: topAnchor),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor),
            words.widthAnchor.constraint(equalTo: rows.widthAnchor),
            dot.leadingAnchor.constraint(equalTo: words.leadingAnchor),
            dot.centerYAnchor.constraint(equalTo: label.firstBaselineAnchor, constant: -SidebarText.size(4)),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: words.trailingAnchor),
            label.topAnchor.constraint(equalTo: words.topAnchor),
            label.bottomAnchor.constraint(equalTo: words.bottomAnchor),
        ])
        lead?.widthAnchor.constraint(lessThanOrEqualTo: rows.widthAnchor).isActive = true
        words.setAccessibilityElement(true)
        words.setAccessibilityRole(pane == nil ? .staticText : .button)
        say()
        showState()
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged(_:)), name: .paneAgentStateChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { timer?.invalidate() }

    @objc private func stateChanged(_ n: Notification) {
        if (n.object as? PaneModel)?.id == pane { showState() }
    }

    private func showState() {
        let needsYou = pane.flatMap(state) == .ready
        lead?.isHidden = !needsYou
        words.isHidden = needsYou
    }

    private func say() {
        let said = text()
        guard said != label.stringValue else { return }
        label.stringValue = said
        words.setAccessibilityLabel(said)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = window == nil || pane == nil ? nil : Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.say() }
        }
    }

    /// Where the words are, not beside them.
    private var target: NSRect {
        let size = label.cell?.cellSize(forBounds: label.bounds) ?? label.bounds.size
        return pane == nil || words.isHidden ? .zero
            : convert(NSRect(x: 0, y: 0, width: min(label.frame.minX + size.width, words.bounds.width), height: words.bounds.height), from: words)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let lead, !lead.isHidden { return super.hitTest(point) }
        return target.contains(convert(point, from: superview)) ? self : nil
    }

    override func resetCursorRects() { addCursorRect(target, cursor: .pointingHand) }

    override func mouseDown(with event: NSEvent) {
        pressHolder = queuePressHolder
        pressHolder?.queuePress(true)
    }

    override func mouseUp(with event: NSEvent) {
        pressHolder?.queuePress(false)
        pressHolder = nil
        if target.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard pane != nil else { return false }
        onClick()
        return true
    }
}

/// Text with a button beside it, or under it where both don't fit on a line.
final class QueueTextWithButton: NSView {
    override var isFlipped: Bool { true }

    private let text: NSTextField
    private let button: NSView
    /// The button is at the right edge, not right after the text.
    private let atEnd: Bool
    private var height: CGFloat = 0

    init(_ text: NSTextField, button: NSView, atEnd: Bool = false) {
        self.text = text
        self.button = button
        self.atEnd = atEnd
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for v in [text, button] {
            v.translatesAutoresizingMaskIntoConstraints = true
            addSubview(v)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: height) }

    override func layout() {
        super.layout()
        guard bounds.width > 0, let cell = text.cell else { return }
        func size(_ width: CGFloat) -> NSSize {
            let s = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000))
            return NSSize(width: ceil(s.width), height: ceil(s.height))
        }
        // A label's frame reaches past its text at both ends: its text lines up with what's around it.
        let inset = text.alignmentRectInsets, ends = inset.left + inset.right
        let b = button.fittingSize, line = size(10_000), gap: CGFloat = 6
        let new: CGFloat
        if line.width - ends + gap + b.width <= bounds.width {
            new = max(line.height, b.height)
            text.frame = NSRect(x: -inset.left, y: (new - line.height) / 2, width: line.width, height: line.height)
            button.frame = NSRect(x: atEnd ? bounds.width - b.width : line.width - ends + gap, y: (new - b.height) / 2, width: b.width, height: b.height)
        } else {
            let h = size(bounds.width + ends).height
            text.frame = NSRect(x: -inset.left, y: 0, width: bounds.width + ends, height: h)
            button.frame = NSRect(x: 0, y: h + 4, width: min(b.width, bounds.width), height: b.height)
            new = h + 4 + b.height
        }
        if abs(new - height) > 0.5 {
            height = new
            invalidateIntrinsicContentSize()
        }
    }
}

/// A panel's own view: over the full-width page only its drawer takes clicks,
/// and the rest go to the page under it.
final class QueuePanelRootView: NSView {
    var passesClicks = false
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return passesClicks && hit === self ? nil : hit
    }
}

/// A flipped stack's document view, so the panel scrolls from the top.
final class QueueFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A clickable row (a station, a past run): a closure on click.
/// A row's click and double-click. A single click opens the drawer, which
/// covers the row, so with a double-click to tell apart it waits out the
/// double-click interval first.
struct QueueClicks {
    private var pending: DispatchWorkItem?

    /// False when it isn't a click it handles.
    mutating func mouseUp(_ event: NSEvent, single: (() -> Void)?, double: (() -> Void)?) -> Bool {
        guard let double else {
            single?()
            return single != nil
        }
        pending?.cancel()
        pending = nil
        if event.clickCount >= 2 {
            double()
        } else if let single {
            let work = DispatchWorkItem(block: single)
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
        }
        return true
    }
}

final class QueueClickRow: NSStackView {
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    private var clicks = QueueClicks()
    override func mouseUp(with event: NSEvent) {
        if !clicks.mouseUp(event, single: onClick, double: onDoubleClick) { super.mouseUp(with: event) }
    }

    /// Indents a fix's row to its depth and draws the lines to what it fixes.
    func addFixLines(_ lines: QueueFixLines, dot: NSView, dotSize: CGFloat, x0: CGFloat, step: CGFloat) {
        edgeInsets = NSEdgeInsets(top: 6, left: x0 + CGFloat(lines.depth) * step - dotSize / 2, bottom: 0, right: 0)
        let view = QueueFixLinesView(lines, x0: x0, step: step, dot: dot)
        addSubview(view, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
}

/// A clickable card/box wrapper.
final class QueueClickBox: NSView {
    var onClick: (() -> Void)?
    override func mouseUp(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseUp(with: event) }
    }
}

/// Which dashed lines a fix's row draws, so a fix always connects to what it fixes.
struct QueueFixLines: Equatable {
    /// 1 for a fix of the phase, 2 for a fix of that fix; 3 at most.
    var depth: Int
    /// Another fix at this depth follows: the line runs on past this row.
    var more = false
    /// Shallower depths whose lines run past this row.
    var through: [Int] = []
    /// The next row is a fix of this one: a line starts at this row's dot.
    var child = false

    /// The lines for a flattened list of fixes, from their depths.
    static func rows(_ fixDepths: [Int]) -> [QueueFixLines] {
        let depths = fixDepths.map { min(3, max(1, $0)) }
        func goesOn(_ i: Int, _ depth: Int) -> Bool {
            depths[(i + 1)...].first { $0 <= depth } == depth
        }
        return depths.indices.map { i in
            QueueFixLines(depth: depths[i], more: goesOn(i, depths[i]), through: (1..<depths[i]).filter { goesOn(i, $0) },
                          child: i + 1 < depths.count && depths[i + 1] > depths[i])
        }
    }
}

/// The dashed lines beside a fix's row, or with no `dot`, the key's sample corner.
final class QueueFixLinesView: NSView {
    let lines: QueueFixLines
    private let x0: CGFloat
    private let step: CGFloat
    private weak var dot: NSView?

    /// `x0`: the middle of the phase's dot. `step`: from one depth to the next.
    init(_ lines: QueueFixLines, x0: CGFloat, step: CGFloat, dot: NSView?) {
        self.lines = lines
        self.x0 = x0
        self.step = step
        self.dot = dot
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    // Clicks go to the row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let gap: CGFloat = dot == nil ? 0 : 6  // room left around the dot
        let dotY = dot.map { convert($0.bounds, from: $0).midY } ?? bounds.height - 1
        func x(_ depth: Int) -> CGFloat { x0 + CGFloat(depth - 1) * step }
        AppTheme.mutedText.setStroke()
        func stroke(_ path: NSBezierPath) {
            path.lineWidth = 1.5
            path.setLineDash([3, 3], count: 2, phase: 0)
            path.stroke()
        }
        func down(_ depth: Int, from y: CGFloat) {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: x(depth), y: y))
            path.line(to: NSPoint(x: x(depth), y: bounds.height))
            stroke(path)
        }
        for depth in lines.through { down(depth, from: 0) }
        if lines.more { down(lines.depth, from: 0) }
        if lines.child { down(lines.depth + 1, from: dotY + gap) }

        let left = x(lines.depth), right = left + step - gap
        let radius = min(8, right - left, dotY)
        let corner = NSBezierPath()
        // With a line running on, only the turn off it.
        corner.move(to: NSPoint(x: left, y: lines.more ? dotY - radius : 0))
        corner.line(to: NSPoint(x: left, y: dotY - radius))
        corner.appendArc(from: NSPoint(x: left, y: dotY), to: NSPoint(x: left + radius, y: dotY), radius: radius)
        corner.line(to: NSPoint(x: right, y: dotY))
        stroke(corner)
    }
}

/// Horizontal metro-line station row used in the wide Tracks view and
/// Proposal Preview track diagram.
final class QueueMetroStationView: NSView {
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    private var clicks = QueueClicks()
    /// Its dot and the line on to the next.
    let rail = NSView()
    let titleField: NSTextField

    init(
        dot: String,
        role: String,
        label: String,
        status: String,
        showConnector: Bool,
        connectorDone: Bool,
        fixes: [(id: String, dot: String, role: String, label: String, status: String, depth: Int, onClick: (() -> Void)?)],
        actionButton: NSView? = nil,
        wide: Bool = true,
        lineColor: NSColor = AppTheme.border,
        onClick: (() -> Void)? = nil
    ) {
        self.onClick = onClick
        titleField = QueueUI.label(label, style: .body, wide: wide, weight: .medium, color: AppTheme.primaryText, wraps: true)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let dotView = QueueDotView(dot: dot, role: role, size: 11)
        dotView.onClick = onClick

        let lineView = NSView()
        lineView.wantsLayer = true
        lineView.layer?.backgroundColor = (connectorDone ? AppTheme.success.withAlphaComponent(0.7) : lineColor).cgColor
        lineView.translatesAutoresizingMaskIntoConstraints = false
        lineView.isHidden = !showConnector

        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.addSubview(dotView)
        rail.addSubview(lineView)
        NSLayoutConstraint.activate([
            rail.heightAnchor.constraint(equalToConstant: SidebarText.size(14)),
            dotView.leadingAnchor.constraint(equalTo: rail.leadingAnchor),
            dotView.centerYAnchor.constraint(equalTo: rail.centerYAnchor),
            lineView.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            lineView.trailingAnchor.constraint(equalTo: rail.trailingAnchor, constant: -4),
            lineView.centerYAnchor.constraint(equalTo: rail.centerYAnchor),
            lineView.heightAnchor.constraint(equalToConstant: 1.5),
        ])

        titleField.isSelectable = false
        let statusColor: NSColor = {
            switch role {
            case "done": return AppTheme.success
            case "running": return AppTheme.accent
            case "review": return AppTheme.accent
            case "blocked", "stale": return AppTheme.warning
            default: return AppTheme.secondaryText
            }
        }()
        let statusField = QueueUI.label(status, style: .secondary, wide: wide, color: statusColor, wraps: true)
        statusField.isSelectable = false

        var stackItems: [NSView] = [rail, titleField, statusField]
        if let actionButton { stackItems.append(actionButton) }

        var fixRows: [NSView] = []
        for (fix, lines) in zip(fixes, QueueFixLines.rows(fixes.map(\.depth))) {
            let fDot = QueueDotView(dot: fix.dot, role: fix.role, size: 8)
            fDot.onClick = fix.onClick
            let fTitle = QueueUI.label(fix.label, style: .body, wide: wide, weight: .regular, color: AppTheme.primaryText, wraps: true)
            fTitle.isSelectable = false
            let fStatus = QueueUI.label(fix.status, style: .secondary, wide: wide, color: QueueDotView.color(role: fix.role), wraps: true)
            fStatus.isSelectable = false
            let fText = QueueUI.vstack([fTitle, fStatus], spacing: 1)
            // Level with the title's first line.
            let dotBox = QueueUI.vstack([fDot])
            dotBox.edgeInsets = NSEdgeInsets(top: 4.5, left: 0, bottom: 0, right: 0)
            let fRow = QueueClickRow(views: [dotBox, fText])
            fRow.orientation = .horizontal
            fRow.alignment = .top
            fRow.spacing = 6
            fRow.addFixLines(lines, dot: fDot, dotSize: 8, x0: 5.5, step: 18)
            fRow.onClick = fix.onClick
            fRow.identifier = NSUserInterfaceItemIdentifier("queueStation-\(fix.id)")
            fixRows.append(fRow)
        }
        // No space between the rows, so their lines meet.
        if !fixRows.isEmpty { stackItems.append(QueueUI.vstack(fixRows, spacing: 0)) }

        let col = QueueUI.vstack(stackItems, spacing: 4)
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: topAnchor),
            col.bottomAnchor.constraint(equalTo: bottomAnchor),
            col.leadingAnchor.constraint(equalTo: leadingAnchor),
            col.trailingAnchor.constraint(equalTo: trailingAnchor),
            rail.widthAnchor.constraint(equalTo: col.widthAnchor),
            titleField.widthAnchor.constraint(equalTo: col.widthAnchor),
            statusField.widthAnchor.constraint(equalTo: col.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseUp(with event: NSEvent) {
        if !clicks.mouseUp(event, single: onClick, double: onDoubleClick) { super.mouseUp(with: event) }
    }
}

/// An evidence image in the drawer: a 120 by 80 thumbnail, cropped to fill, with
/// its name under it. The image loads off the main thread, scaled down.
final class QueueEvidenceThumb: NSView {
    let path: String
    var onClick: (() -> Void)?
    /// The scaled-down image, once loaded.
    private(set) var thumbnail: CGImage?
    private let imageBox = NSView()

    init(path: String, name: String, wide: Bool) {
        self.path = path
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("queueEvidenceImage")
        toolTip = path
        imageBox.translatesAutoresizingMaskIntoConstraints = false
        imageBox.wantsLayer = true
        imageBox.layer?.cornerRadius = 6
        imageBox.layer?.masksToBounds = true
        imageBox.layer?.borderWidth = 1
        imageBox.layer?.borderColor = AppTheme.border.cgColor
        imageBox.layer?.backgroundColor = AppTheme.buttonBackground.cgColor
        imageBox.layer?.contentsGravity = .resizeAspectFill
        let caption = QueueUI.label(name, style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false)
        caption.lineBreakMode = .byTruncatingMiddle
        caption.toolTip = path
        caption.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageBox)
        addSubview(caption)
        let width = imageBox.widthAnchor.constraint(equalToConstant: 120)
        width.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            width,
            imageBox.heightAnchor.constraint(equalToConstant: 80),
            imageBox.topAnchor.constraint(equalTo: topAnchor),
            imageBox.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            caption.topAnchor.constraint(equalTo: imageBox.bottomAnchor, constant: 4),
            caption.leadingAnchor.constraint(equalTo: leadingAnchor),
            caption.trailingAnchor.constraint(equalTo: trailingAnchor),
            caption.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        load()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// At most 480 pixels on its longer side: enough to fill 120 by 80 at 2x once cropped.
    private func load() {
        let url = URL(fileURLWithPath: path)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
            ] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.thumbnail = image
                self.imageBox.layer?.contents = image
            }
        }
    }

    // The whole thumbnail, caption included, is one click target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func mouseUp(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseUp(with: event) }
    }
}

enum QueueUI {
    static func label(_ text: String, style: QueueTextStyle = .body, wide: Bool = false,
                      weight: NSFont.Weight? = nil, color: NSColor = AppTheme.primaryText,
                      wraps: Bool = true) -> NSTextField {
        label(text, size: style.size(wide: wide), weight: weight ?? style.defaultWeight, color: color, wraps: wraps)
    }

    static func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = AppTheme.primaryText, wraps: Bool = true) -> NSTextField {
        let l = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.isSelectable = wraps
        l.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        l.toolTip = text.count > 40 ? text : nil
        return l
    }

    /// Text that's a click target and wraps, where a button's title would be cut off.
    static func pressable(_ text: String, style: QueueTextStyle, wide: Bool, weight: NSFont.Weight? = nil,
                          color: NSColor = AppTheme.primaryText, onClick: @escaping () -> Void) -> QueuePressView {
        let press = QueuePressView(onClick: onClick), l = label(text, style: style, wide: wide, weight: weight, color: color)
        l.isSelectable = false
        l.toolTip = nil
        l.translatesAutoresizingMaskIntoConstraints = false
        press.addSubview(l)
        NSLayoutConstraint.activate([
            l.topAnchor.constraint(equalTo: press.topAnchor), l.bottomAnchor.constraint(equalTo: press.bottomAnchor),
            l.leadingAnchor.constraint(equalTo: press.leadingAnchor), l.trailingAnchor.constraint(equalTo: press.trailingAnchor),
        ])
        press.setAccessibilityLabel(text)
        return press
    }

    /// An agent's Markdown, as the editor's read mode renders it, with every
    /// line break kept: agents write them to be seen.
    static func markdown(_ text: String, wide: Bool, color: NSColor = AppTheme.primaryText) -> NSTextField {
        let size = QueueTextStyle.body.size(wide: wide)
        var style = MarkdownRenderer.Style.current(bodySize: size, codeFont: .monospacedSystemFont(ofSize: size, weight: .regular))
        style.textColor = color
        var inFence = false
        let source = text.components(separatedBy: "\n").map { line in
            let start = line.trimmingCharacters(in: .whitespaces)
            if start.hasPrefix("```") || start.hasPrefix("~~~") {
                inFence.toggle()
                return line
            }
            return inFence ? line : line + "  "
        }.joined(separator: "\n")
        let shown = NSMutableAttributedString(attributedString: MarkdownRenderer.render(source, baseURL: nil, style: style))
        // A break inside a paragraph (it has the text's font; one between
        // paragraphs has none) doesn't start another, with its spacing and indent.
        for i in 0..<shown.length where (shown.string as NSString).character(at: i) == 10 {
            let has = shown.attributes(at: i, effectiveRange: nil)
            if has[.font] != nil && has[MarkdownRenderer.lineFillColor] == nil {
                shown.replaceCharacters(in: NSRange(location: i, length: 1), with: "\u{2028}")
            }
        }
        let l = label("", style: .body, wide: wide, color: color)
        // Without it, selecting the text drops its styles.
        l.allowsEditingTextAttributes = true
        l.attributedStringValue = shown
        return l
    }

    static func heading(_ text: String, wide: Bool = false, tip: String = "") -> NSTextField {
        let l = label(text.uppercased(), style: .heading, wide: wide, color: AppTheme.secondaryText, wraps: false)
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

    /// A card: a box with a subtle background and optional accent border around its content.
    static func card(_ content: NSView, tone: NSColor? = nil, padding: CGFloat = 12, cornerRadius: CGFloat = 10) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = cornerRadius
        box.layer?.backgroundColor = AppTheme.buttonBackground.withAlphaComponent(0.45).cgColor
        if let tone {
            box.layer?.borderColor = tone.withAlphaComponent(0.55).cgColor
            box.layer?.borderWidth = 1
        } else {
            box.layer?.borderColor = AppTheme.border.withAlphaComponent(0.6).cgColor
            box.layer?.borderWidth = 1
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: padding),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -padding),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: padding),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -padding),
        ])
        return box
    }

    /// A tinted inner callout box (e.g. "Agent approved it" in review cards).
    static func callout(_ content: NSView, tone: NSColor) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        box.layer?.backgroundColor = tone.withAlphaComponent(0.10).cgColor
        box.layer?.borderColor = tone.withAlphaComponent(0.45).cgColor
        box.layer?.borderWidth = 1
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
        ])
        return box
    }

    /// A tab's title row: `left` and `right` at its ends.
    static func headerRow(_ left: NSView, _ right: NSView) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        left.translatesAutoresizingMaskIntoConstraints = false
        right.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(left)
        row.addSubview(right)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            left.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            right.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            left.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -12),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            left.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            left.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
            right.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            right.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
        ])
        return row
    }

    /// Wrapping button row.
    static func buttons(_ buttons: [NSView]) -> NSView {
        QueueFlowView(views: buttons, hSpacing: 6, vSpacing: 6)
    }
}
