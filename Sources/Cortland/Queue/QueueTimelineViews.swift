import Cocoa
import CortlandCore
import CortlandDaemonProtocol

// The drawer's timeline and its folded rows (docs/queue.md in the Linux
// repository, "The timeline"; src/QueueTimeline.qml and QueueFold.qml there).

/// One click target, whatever is in it. While it's pressed a refresh waits,
/// as with the panel's buttons. Without `onClick` its text can be selected.
final class QueuePressView: NSView {
    private let onClick: (() -> Void)?
    /// The pointer over it.
    var cursor = NSCursor.pointingHand
    private weak var pressHolder: QueuePressHolder?

    init(onClick: (() -> Void)?) {
        self.onClick = onClick
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(onClick == nil ? .staticText : .button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit == nil || onClick == nil ? hit : self
    }

    override func resetCursorRects() {
        if onClick != nil { addCursorRect(bounds, cursor: cursor) }
    }

    override func mouseDown(with event: NSEvent) {
        guard onClick != nil else { return super.mouseDown(with: event) }
        pressHolder = queuePressHolder
        pressHolder?.queuePress(true)
    }

    override func mouseUp(with event: NSEvent) {
        guard let onClick else { return super.mouseUp(with: event) }
        pressHolder?.queuePress(false)
        pressHolder = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return onClick != nil
    }
}

/// A step's mark, drawn: a filled circle with a check mark or a cross, a dot,
/// a ring, or a fold's chevron, all centered in a square of one size.
final class QueueStepMark: NSView {
    enum Kind: Equatable {
        case done, failed, now(NSColor), next, wait, fold(open: Bool)
    }

    /// Reduce Motion. Tests replace it.
    static var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    let kind: Kind
    private let side: CGFloat
    private let ring: Ring?

    /// `size` is the filled circle's at 13 point text; the dots are 12 of its 20.
    init(_ kind: Kind, size: CGFloat = 20) {
        self.kind = kind
        side = SidebarText.size(size)
        if case .now(let color) = kind { ring = Ring(color) } else { ring = nil }
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
        setAccessibilityElement(false)
        if let ring {
            ring.frame = bounds
            ring.autoresizingMask = [.width, .height]
            addSubview(ring)
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(motionChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// From its middle to where it ends, for the line to the next one.
    var reach: CGFloat {
        switch kind {
        case .done, .failed, .now: return side / 2
        case .next, .wait, .fold: return side * 0.3
        }
    }

    // MARK: The pulse

    var isPulsing: Bool { ring?.layer?.animation(forKey: "pulse") != nil }

    @objc private func motionChanged() { pulse() }

    /// Only while it can be seen, and never with Reduce Motion.
    private func pulse() {
        guard let layer = ring?.layer else { return }
        guard window != nil, !isHiddenOrHasHiddenAncestor, !Self.reduceMotion() else {
            return layer.removeAnimation(forKey: "pulse")
        }
        guard !isPulsing else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1
        a.toValue = 0.25
        a.duration = 1.4
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // In step with the clock, so a rebuilt drawer goes on where it was.
        a.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: 2 * a.duration)
        layer.add(a, forKey: "pulse")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pulse()
    }

    override func viewDidHide() {
        super.viewDidHide()
        pulse()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        pulse()
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let mid = NSPoint(x: bounds.midX, y: bounds.midY)
        func circle(_ radius: CGFloat) -> NSBezierPath {
            NSBezierPath(ovalIn: NSRect(x: mid.x - radius, y: mid.y - radius, width: 2 * radius, height: 2 * radius))
        }
        /// Lines through points given as parts of the mark's size from its middle.
        func strokes(_ lines: [[(CGFloat, CGFloat)]], _ color: NSColor) {
            let path = NSBezierPath()
            path.lineWidth = side * 0.1
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            for line in lines {
                for (i, p) in line.enumerated() {
                    let at = NSPoint(x: mid.x + p.0 * side, y: mid.y + p.1 * side)
                    if i == 0 { path.move(to: at) } else { path.line(to: at) }
                }
            }
            color.setStroke()
            path.stroke()
        }
        switch kind {
        case .done:
            AppTheme.success.setFill()
            circle(side / 2).fill()
            strokes([[(-0.2, -0.01), (-0.06, -0.16), (0.21, 0.15)]], AppTheme.sidebarBackground)
        case .failed:
            AppTheme.error.setFill()
            circle(side / 2).fill()
            strokes([[(-0.15, -0.15), (0.15, 0.15)], [(-0.15, 0.15), (0.15, -0.15)]], AppTheme.sidebarBackground)
        case .now(let color):
            color.setFill()
            circle(side * 0.3).fill()
        case .wait:
            AppTheme.mutedText.setFill()
            circle(side * 0.3).fill()
        case .next:
            let ring = circle(side * 0.3 - 0.75)
            ring.lineWidth = 1.5
            AppTheme.mutedText.setStroke()
            ring.stroke()
        case .fold(let open):
            strokes([open ? [(-0.2, 0.1), (0, -0.1), (0.2, 0.1)] : [(-0.1, 0.2), (0.1, 0), (-0.1, -0.2)]], AppTheme.secondaryText)
        }
    }

    /// The soft ring around the dot of the step going on now.
    private final class Ring: NSView {
        private let color: NSColor

        init(_ color: NSColor) {
            self.color = color
            super.init(frame: .zero)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(ovalIn: bounds)
            // Not over the dot.
            path.append(NSBezierPath(ovalIn: bounds.insetBy(dx: bounds.width * 0.2, dy: bounds.height * 0.2)))
            path.windingRule = .evenOdd
            color.withAlphaComponent(0.32).setFill()
            path.fill()
        }
    }
}

/// An item's steps, from queue_show's `timeline`: what's done, sent back or
/// waited for, what goes on now, and what comes next, each with its time. One
/// with more to say opens on a click, and so does a fold of earlier rounds.
final class QueueStepsView: NSView {
    typealias Object = [String: JSONValue]

    /// The space from a mark to its text.
    static let textGap: CGFloat = 12

    /// The line under the step its worker is at: what it's doing.
    private var doingLine: ((Object, Date) -> Void)?

    /// `doing`: what its worker is doing as cortlandd last said it, over what
    /// `timeline` has; nil when it hasn't. `color`: the item's. `isOpen` and
    /// `toggle` take a step's key.
    init(timeline: Object, doing: Object? = nil, color: NSColor, wide: Bool, now: Date, isOpen: (String) -> Bool, toggle: @escaping (String) -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        var marks: [QueueStepMark] = []
        var rows: [NSView] = []
        func add(_ told: Object) {
            var step = told
            let isWorkers = step["state"]?.stringValue == "now" && step["worker"]?.boolValue == true
            if isWorkers, let doing { step["doing"] = .object(doing) }
            let key = step["key"]?.stringValue ?? ""
            let open = isOpen(key)
            let (row, mark, progress) = Self.row(step, now: timeline["now"]?.objectValue ?? [:], color: color, wide: wide, at: now,
                                                 open: open) { toggle(key) }
            if isWorkers {
                doingLine = { doing, at in
                    step["doing"] = .object(doing)
                    progress(step, at)
                }
            }
            row.identifier = NSUserInterfaceItemIdentifier("queueStep-\(key)")
            rows.append(row)
            marks.append(mark)
            guard open, step["state"]?.stringValue == "fold" else { return }
            (step["steps"]?.arrayValue ?? []).compactMap(\.objectValue).forEach(add)
        }
        (timeline["steps"]?.arrayValue ?? []).compactMap(\.objectValue).forEach(add)

        let stack = QueueUI.vstack(rows, spacing: SidebarText.size(16))
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ] + rows.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })

        // From each mark to the next, however tall the step between them is.
        let gap = SidebarText.size(3)
        for (mark, next) in zip(marks, marks.dropFirst()) {
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = AppTheme.divider.cgColor
            line.identifier = NSUserInterfaceItemIdentifier("queueStepLine")
            line.translatesAutoresizingMaskIntoConstraints = false
            addSubview(line)
            NSLayoutConstraint.activate([
                line.widthAnchor.constraint(equalToConstant: 2),
                line.centerXAnchor.constraint(equalTo: mark.centerXAnchor),
                line.topAnchor.constraint(equalTo: mark.centerYAnchor, constant: mark.reach + gap),
                line.bottomAnchor.constraint(equalTo: next.centerYAnchor, constant: -(next.reach + gap)),
            ])
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Its worker does something else now, or no longer says (empty).
    func say(_ doing: Object, at: Date) { doingLine?(doing, at) }

    /// A step's row, its mark, and what puts its progress line in step with a
    /// newer `step`.
    private static func row(_ step: Object, now: Object, color: NSColor, wide: Bool, at: Date, open: Bool,
                            toggle: @escaping () -> Void) -> (NSView, QueueStepMark, (Object, Date) -> Void) {
        func str(_ k: String) -> String { step[k]?.stringValue ?? "" }
        let state = str("state"), body = str("body")
        let checks = (step["checks"]?.arrayValue ?? []).compactMap(\.objectValue)
        let opens = state == "fold" || !body.isEmpty || !checks.isEmpty

        let mark: QueueStepMark
        var tone = AppTheme.primaryText
        switch state {
        case "done": mark = QueueStepMark(.done)
        case "failed": mark = QueueStepMark(.failed)
        case "now": mark = QueueStepMark(.now(color))
        case "next":
            mark = QueueStepMark(.next)
            tone = AppTheme.mutedText
        case "fold":
            mark = QueueStepMark(.fold(open: open))
            tone = AppTheme.secondaryText
        default:
            mark = QueueStepMark(.wait)
            tone = AppTheme.secondaryText
        }

        let text = QueueUI.label(str("text"), style: .body, wide: wide, weight: state == "now" ? .semibold : nil, color: tone)
        let time = QueueUI.label(Queue.stepTime(of: step, at: at), style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false)
        time.identifier = NSUserInterfaceItemIdentifier("queueStepTime")
        time.setContentHuggingPriority(.required, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)

        var under: [NSTextField] = []
        let progress = QueueUI.label("", style: .secondary, wide: wide, color: AppTheme.secondaryText)
        progress.identifier = NSUserInterfaceItemIdentifier("queueStepProgress")
        under.append(progress)
        // Opened, all of it is there in its place.
        if !str("reason").isEmpty, !open || body.isEmpty {
            let reason = QueueUI.label(str("reason"), style: .secondary, wide: wide, color: AppTheme.secondaryText)
            reason.maximumNumberOfLines = 2
            reason.cell?.truncatesLastVisibleLine = true
            reason.identifier = NSUserInterfaceItemIdentifier("queueStepReason")
            under.append(reason)
        }

        let head = QueuePressView(onClick: opens ? toggle : nil)
        let words = QueueUI.vstack([text] + under, spacing: 3)
        for v in [mark, words, time] {
            v.translatesAutoresizingMaskIntoConstraints = false
            head.addSubview(v)
        }
        let font = QueueTextStyle.body.font(wide: wide)
        let bottom = head.bottomAnchor.constraint(equalTo: words.bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: head.leadingAnchor),
            mark.topAnchor.constraint(equalTo: head.topAnchor),
            // The mark's middle at the middle of the first line's capitals.
            text.firstBaselineAnchor.constraint(equalTo: mark.centerYAnchor, constant: font.capHeight / 2),
            time.firstBaselineAnchor.constraint(equalTo: text.firstBaselineAnchor),
            time.trailingAnchor.constraint(equalTo: head.trailingAnchor),
            words.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: textGap),
            words.trailingAnchor.constraint(equalTo: head.trailingAnchor),
            text.trailingAnchor.constraint(equalTo: time.leadingAnchor, constant: -10),
            head.bottomAnchor.constraint(greaterThanOrEqualTo: mark.bottomAnchor),
            head.bottomAnchor.constraint(greaterThanOrEqualTo: words.bottomAnchor),
            bottom,
        ] + under.dropFirst().map { $0.widthAnchor.constraint(equalTo: words.widthAnchor) })
        let when = state == "now" ? "now" : state == "next" ? "to come" : ""
        let spoken = [str("text"), when, time.stringValue]
        let progressWidth = progress.widthAnchor.constraint(equalTo: words.widthAnchor)
        let sayProgress = { [weak head] (step: Object, at: Date) in
            let line = Queue.stepProgress(step, now: now, at: at)
            progress.stringValue = line
            // Hidden, the stack leaves it out, and its width can't be tied to it.
            if line.isEmpty { progressWidth.isActive = false }
            progress.isHidden = line.isEmpty
            if !line.isEmpty { progressWidth.isActive = true }
            head?.setAccessibilityLabel((spoken + under.map(\.stringValue)).filter { !$0.isEmpty }.joined(separator: ", "))
        }
        sayProgress(step, at)
        if opens { head.setAccessibilityExpanded(open) }

        guard open, state != "fold", opens else { return (head, mark, sayProgress) }
        var more: [NSView] = checks.map { checkRow($0, wide: wide) }
        if !body.isEmpty { more.append(QueueUI.markdown(body, wide: wide)) }
        let inside = QueueUI.vstack(more, spacing: 6)
        inside.identifier = NSUserInterfaceItemIdentifier("queueStepBody")
        inside.edgeInsets = NSEdgeInsets(top: 0, left: SidebarText.size(20) + textGap, bottom: 0, right: 0)
        let all = QueueUI.vstack([head, inside], spacing: 6)
        NSLayoutConstraint.activate([head, inside].map { $0.widthAnchor.constraint(equalTo: all.widthAnchor) }
            + more.map { $0.widthAnchor.constraint(equalTo: inside.widthAnchor, constant: -inside.edgeInsets.left) })
        return (all, mark, sayProgress)
    }

    /// One check of a step: whether it passed, its name and its own time.
    private static func checkRow(_ check: Object, wide: Bool) -> NSView {
        let state = check["state"]?.stringValue ?? "", passed = state == "passed"
        var name = check["name"]?.stringValue ?? ""
        if !passed && state != "failed" && !state.isEmpty { name += " · " + state.replacingOccurrences(of: "_", with: " ") }
        let label = QueueUI.label(name, style: .secondary, wide: wide, color: passed ? AppTheme.secondaryText : AppTheme.error)
        let time = QueueUI.label(check["ms"]?.int64Value.map(QueueExplain.durationText) ?? "", style: .secondary, wide: wide,
                                 color: AppTheme.secondaryText, wraps: false)
        time.setContentHuggingPriority(.required, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = QueueUI.hstack([QueueStepMark(passed ? .done : .failed, size: 12), label, time], spacing: 6)
        row.distribution = .fill
        return row
    }
}

/// A part of the drawer in one row, its name and a few words of what's in it,
/// that opens on a click. The words are at the right edge, or under the name
/// when both don't fit. A thin line is above it.
final class QueueFoldRow: NSView {
    private let name, words: NSTextField
    private let head: QueuePressView
    /// Where the name starts: after the chevron and a gap. Its frame isn't set
    /// yet when the row first lays out.
    private static let chevronSize: CGFloat = 16, nameX = chevronSize + 6
    private var beside: [NSLayoutConstraint] = [], below: [NSLayoutConstraint] = []

    override func layout() {
        super.layout()
        guard bounds.width > 0, let line = words.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000)) else { return }
        let fits = words.stringValue.isEmpty || Self.nameX + name.intrinsicContentSize.width + 12 + ceil(line.width) <= bounds.width
        guard fits == below.first?.isActive else { return }
        NSLayoutConstraint.deactivate(fits ? below : beside)
        NSLayoutConstraint.activate(fits ? beside : below)
        super.layout()
    }

    init(_ title: String, summary: String, open: Bool, content: [NSView], wide: Bool, toggle: @escaping () -> Void) {
        name = QueueUI.label(title, style: .body, wide: wide, weight: .semibold, color: AppTheme.secondaryText, wraps: false)
        name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        words = QueueUI.label(open ? "" : summary, style: .secondary, wide: wide, color: AppTheme.secondaryText)
        words.toolTip = nil
        head = QueuePressView(onClick: toggle)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let divider = QueueDivider()
        let chevron = QueueStepMark(.fold(open: open), size: Self.chevronSize)
        head.setAccessibilityLabel([title, open ? "" : summary].filter { !$0.isEmpty }.joined(separator: ", "))
        head.setAccessibilityExpanded(open)
        for v in [chevron, name, words] {
            v.translatesAutoresizingMaskIntoConstraints = false
            head.addSubview(v)
        }
        let body = QueueUI.vstack(open ? content : [], spacing: 8)
        body.translatesAutoresizingMaskIntoConstraints = false
        for v in [divider, head, body] { addSubview(v) }
        NSLayoutConstraint.activate([
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            head.topAnchor.constraint(equalTo: divider.bottomAnchor),
            head.leadingAnchor.constraint(equalTo: leadingAnchor),
            head.trailingAnchor.constraint(equalTo: trailingAnchor),
            chevron.leadingAnchor.constraint(equalTo: head.leadingAnchor),
            chevron.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            name.leadingAnchor.constraint(equalTo: head.leadingAnchor, constant: Self.nameX),
            name.topAnchor.constraint(equalTo: head.topAnchor, constant: SidebarText.size(9)),
            body.topAnchor.constraint(equalTo: head.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: leadingAnchor),
            body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor, constant: open ? -SidebarText.size(14) : 0),
        ] + (open ? content : []).map { $0.widthAnchor.constraint(equalTo: body.widthAnchor) })
        if !open { body.heightAnchor.constraint(equalToConstant: 0).isActive = true }
        beside = [
            name.bottomAnchor.constraint(equalTo: head.bottomAnchor, constant: -SidebarText.size(9)),
            words.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 12),
            words.trailingAnchor.constraint(equalTo: head.trailingAnchor),
            words.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
        ]
        below = [
            words.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            words.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            words.trailingAnchor.constraint(equalTo: head.trailingAnchor),
            words.bottomAnchor.constraint(equalTo: head.bottomAnchor, constant: -SidebarText.size(9)),
        ]
        NSLayoutConstraint.activate(beside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A line of "How this was verified": its mark, its text, and the links to what
/// it's about at the right edge, or under the text when both don't fit.
final class QueueVerifiedLine: NSView {
    init(mark: String, text: String, links: [NSView], wide: Bool) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let (glyph, color): (String, NSColor) = switch mark {
        case "ok": ("\u{2713}", AppTheme.success)
        case "bad": ("\u{2715}", AppTheme.error)
        case "ask": ("?", AppTheme.warning)
        default: ("\u{2022}", AppTheme.secondaryText)
        }
        let sign = QueueUI.label(glyph, style: .body, wide: wide, weight: .semibold, color: color, wraps: false)
        let said = QueueUI.label(text, style: .body, wide: wide)
        let row = QueueUI.hstack(links, spacing: 12)
        // Its frame is set by hand, and is nothing until the first layout.
        for o in [NSLayoutConstraint.Orientation.horizontal, .vertical] { row.setClippingResistancePriority(.defaultLow, for: o) }
        let line = links.isEmpty ? said : QueueTextWithButton(said, button: row, atEnd: true)
        for v in [sign, line] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            sign.leadingAnchor.constraint(equalTo: leadingAnchor),
            sign.topAnchor.constraint(equalTo: topAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarText.size(18)),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.topAnchor.constraint(equalTo: topAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
