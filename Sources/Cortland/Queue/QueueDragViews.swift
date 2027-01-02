import Carbon.HIToolbox
import Cocoa

// Drag to change the queue's order (docs/queue.md in the Linux repository): a
// stack or a loose item, up or down among its kind. Nothing shows that it can
// be done but the pointer.

/// The rows of one kind in one repository, in the order they show: a row lands among these.
@MainActor
final class QueueDragLane {
    private struct Weak { weak var row: QueueDragRow? }
    private var all: [Weak] = []
    /// What's behind the rows, for the one being dragged.
    let background: NSColor
    /// The row `key` goes before the row `before`, or last when that's empty. False when it stays.
    let onMove: (_ key: String, _ before: String) -> Bool

    init(background: NSColor, onMove: @escaping (_ key: String, _ before: String) -> Bool) {
        self.background = background
        self.onMove = onMove
    }

    var rows: [QueueDragRow] { all.compactMap(\.row) }
    fileprivate func add(_ row: QueueDragRow) { all.append(Weak(row: row)) }

    /// Loose items in the full tab are side by side, and wrap.
    fileprivate func isGrid(in document: NSView) -> Bool {
        Set(rows.map { $0.convert($0.bounds, to: document).minX.rounded() }).count > 1
    }

    /// Where a row let go at `p` lands: before the row at `index`, or last. And the line that shows it.
    fileprivate func landing(at p: NSPoint, in document: NSView) -> (index: Int, line: NSRect) {
        let frames = rows.map { $0.convert($0.bounds, to: document) }
        guard let first = frames.first, let last = frames.last else { return (0, .zero) }
        guard isGrid(in: document) else {
            let index = frames.firstIndex { p.y < $0.midY } ?? frames.count
            let y = index == 0 ? first.minY - 4 : index == frames.count ? last.maxY + 4 : (frames[index - 1].maxY + frames[index].minY) / 2
            return (index, NSRect(x: first.minX, y: y - 1, width: first.width, height: 2))
        }
        func bottom(_ f: NSRect) -> CGFloat { frames.filter { abs($0.minY - f.minY) < 1 }.map(\.maxY).max() ?? f.maxY }
        // The first on a later line, or past the pointer on its line.
        let index = frames.firstIndex { p.y < $0.minY - 8 || (p.y < bottom($0) + 8 && p.x < $0.midX) } ?? frames.count
        let beside = index < frames.count ? frames[index] : last
        let x = index < frames.count ? beside.minX - 8 : min(beside.maxX + 6, document.bounds.maxX - 2)
        return (index, NSRect(x: x, y: beside.minY, width: 2, height: bottom(beside) - beside.minY))
    }
}

/// A stack or a loose item that can be dragged, by its `handles` or anywhere on
/// it. Its clicks go where they did, and its buttons keep theirs.
final class QueueDragRow: NSView {
    /// How far a press moves before it's a drag: the system's.
    static let dragDistance: CGFloat = {
        var size = CGSize.zero
        let status = HIMouseTrackingGetParameters(OSType(kMouseParamsDragInitiation), nil, &size)
        return status == noErr && size.width > 0 ? size.width : 4
    }()
    /// The mouse button is down. Tests replace it.
    static var buttonIsDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }

    let key: String
    private let handles: [NSView]
    /// A button it can be dragged by too; a click on it is still its own.
    private let button: NSButton?
    private let lane: QueueDragLane

    private enum Press {
        case down(on: NSView, at: NSPoint)
        case dragging(QueueDragMotion)
        /// Cancelled: the button is still down.
        case over
    }
    private var press: Press?
    private weak var pressHolder: QueuePressHolder?

    /// `handles`: what it's dragged by; none for all of it. `speaks`: what
    /// VoiceOver stops at, which gets Move up and Move down. `fills`: `content`
    /// is as wide as the row.
    init(_ key: String, _ content: NSView, handles: [NSView] = [], button: NSButton? = nil, speaks: NSView, fills: Bool = true,
         in lane: QueueDragLane) {
        self.key = key
        self.handles = handles
        self.button = button
        self.lane = lane
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            fills ? content.trailingAnchor.constraint(equalTo: trailingAnchor)
                : content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        lane.add(self)
        speaks.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Move up") { [weak self] in self?.move(by: -1) ?? false },
            NSAccessibilityCustomAction(name: "Move down") { [weak self] in self?.move(by: 1) ?? false },
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func move(by step: Int) -> Bool {
        let rows = lane.rows
        guard let at = rows.firstIndex(where: { $0 === self }), rows.indices.contains(at + step) else { return false }
        let before = step < 0 ? at - 1 : at + 2
        return lane.onMove(key, before < rows.count ? rows[before].key : "")
    }

    // MARK: - What it's dragged by

    /// Keeps its own presses.
    private func isControl(_ v: NSView) -> Bool {
        v !== button && (v is NSButton || v is QueueLeadLine || v is QueueNewLeadLine || (v as? NSTextField)?.isSelectable == true)
    }

    /// Whether a press on `hit` can drag the row.
    private func isHandle(_ hit: NSView) -> Bool {
        for v in sequence(first: hit, next: \.superview) {
            if isControl(v) { return false }
            if handles.contains(where: { $0 === v }) { return true }
            if v === self { return handles.isEmpty }
        }
        return false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit.map(isHandle) == true ? self : hit
    }

    /// Where the pointer is an open hand.
    var handleRects: [NSRect] {
        func controls(_ v: NSView) -> [NSView] {
            v.isHidden ? [] : isControl(v) ? [v] : v.subviews.flatMap(controls)
        }
        let areas = handles.isEmpty ? [self] : handles
        let without = areas.flatMap(controls) + (queuePressHolder?.queueCovers ?? [])
        return areas.flatMap { area in
            // Empty (and not finite) once it's scrolled out of view.
            without.reduce([area.convert(area.bounds, to: self).intersection(visibleRect)].filter { !$0.isEmpty }) { rects, v in
                let cut = v.convert(v.bounds, to: self)
                return rects.flatMap { Self.subtract(cut, from: $0) }
            }
        }
    }

    private static func subtract(_ cut: NSRect, from r: NSRect) -> [NSRect] {
        let c = r.intersection(cut)
        guard !c.isEmpty else { return r.isEmpty ? [] : [r] }
        return [
            NSRect(x: r.minX, y: r.minY, width: r.width, height: c.minY - r.minY),
            NSRect(x: r.minX, y: c.maxY, width: r.width, height: r.maxY - c.maxY),
            NSRect(x: r.minX, y: c.minY, width: c.minX - r.minX, height: c.height),
            NSRect(x: c.maxX, y: c.minY, width: r.maxX - c.maxX, height: c.height),
        ].filter { !$0.isEmpty }
    }

    override func resetCursorRects() { handleRects.forEach { addCursorRect($0, cursor: .openHand) } }

    // MARK: - The press

    // The main window is movable by its background.
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let superview, let hit = super.hitTest(superview.convert(event.locationInWindow, from: nil)), isHandle(hit) else {
            return super.mouseDown(with: event)
        }
        press = .down(on: hit, at: event.locationInWindow)
        pressHolder = queuePressHolder
        pressHolder?.queuePress(true)
    }

    override func mouseDragged(with event: NSEvent) {
        let at = event.locationInWindow
        switch press {
        case .down(_, let start):
            guard hypot(at.x - start.x, at.y - start.y) >= Self.dragDistance else { return }
            guard let motion = QueueDragMotion(self, in: lane, from: start, onCancel: { [weak self] in self?.cancelDrag() }) else {
                return cancelDrag()
            }
            pressHolder?.queueDrag()
            press = .dragging(motion)
            motion.move(to: at)
        case .dragging(let motion): motion.move(to: at)
        case .over: break
        case nil: super.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let was = press
        press = nil
        switch was {
        case .down(let hit, _):
            letGo()
            if let button, hit === button {
                if button.bounds.contains(button.convert(event.locationInWindow, from: nil)) { button.sendAction(button.action, to: button.target) }
            } else if hit === self {
                super.mouseUp(with: event)
            } else {
                hit.mouseUp(with: event)
            }
        case .dragging(let motion):
            motion.move(to: event.locationInWindow)
            let to = motion.landing, rows = lane.rows
            motion.end()
            if let from = rows.firstIndex(where: { $0 === self }), to != from, to != from + 1 {
                _ = lane.onMove(key, to < rows.count ? rows[to].key : "")
            }
            letGo()
        case .over: break
        case nil: super.mouseUp(with: event)
        }
    }

    private func letGo() {
        pressHolder?.queuePress(false)
        pressHolder = nil
    }

    private func cancelDrag() {
        if case .dragging(let motion) = press { motion.end() }
        press = .over
        letGo()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, press != nil { cancelDrag() }
    }
}

/// A drag under way: a picture of the row that follows the pointer, the line
/// where it would land, and the list scrolling when it's held near an end.
@MainActor
private final class QueueDragMotion {
    private(set) var landing = 0

    private let row: QueueDragRow
    private let lane: QueueDragLane
    private let window: NSWindow
    private let scroll: NSScrollView
    private let document: NSView
    private let picture = NSImageView()
    private let line = NSView()
    /// Where it was pressed, in the document, and in the window where the pointer is now.
    private let start: NSPoint
    private var pointer: NSPoint
    private let origin: NSPoint
    private let onCancel: () -> Void
    private var timer: Timer?
    private var escape: Any?
    /// How many turns of the timer the button has been up, with no release seen.
    private var turnsUp = 0

    private static let turn: TimeInterval = 1.0 / 60

    init?(_ row: QueueDragRow, in lane: QueueDragLane, from start: NSPoint, onCancel: @escaping () -> Void) {
        guard let window = row.window, let scroll = row.enclosingScrollView, let document = scroll.documentView,
              let rep = row.bitmapImageRepForCachingDisplay(in: row.bounds) else { return nil }
        self.row = row
        self.lane = lane
        self.window = window
        self.scroll = scroll
        self.document = document
        self.onCancel = onCancel
        self.start = document.convert(start, from: nil)
        pointer = start
        let frame = row.convert(row.bounds, to: document)
        origin = frame.origin

        row.cacheDisplay(in: row.bounds, to: rep)
        let image = NSImage(size: row.bounds.size)
        image.addRepresentation(rep)
        picture.image = image
        picture.imageScaling = .scaleNone
        picture.frame = frame
        picture.wantsLayer = true
        picture.layer?.backgroundColor = lane.background.cgColor
        picture.layer?.cornerRadius = 4
        picture.identifier = NSUserInterfaceItemIdentifier("queueDragged")
        line.wantsLayer = true
        line.layer?.backgroundColor = AppTheme.accent.cgColor
        line.identifier = NSUserInterfaceItemIdentifier("queueDropLine")
        line.isHidden = true
        for v in [picture, line] {
            v.setAccessibilityElement(false)
            document.addSubview(v)
        }
        row.alphaValue = 0.35

        window.disableCursorRects()
        NSCursor.closedHand.set()
        escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == UInt16(kVK_Escape) else { return event }
            MainActor.assumeIsolated { onCancel() }
            return nil
        }
        let timer = Timer(timeInterval: Self.turn, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func move(to pointer: NSPoint) {
        self.pointer = pointer
        NSCursor.closedHand.set()
        let at = document.convert(pointer, from: nil)
        picture.setFrameOrigin(NSPoint(x: origin.x + (lane.isGrid(in: document) ? at.x - start.x : 0), y: origin.y + at.y - start.y))
        let to = lane.landing(at: at, in: document)
        landing = to.index
        line.frame = to.line
        let from = lane.rows.firstIndex { $0 === row } ?? -1
        line.isHidden = landing == from || landing == from + 1
    }

    /// Takes everything back out.
    func end() {
        timer?.invalidate()
        escape.map(NSEvent.removeMonitor)
        (timer, escape) = (nil, nil)
        picture.removeFromSuperview()
        line.removeFromSuperview()
        row.alphaValue = 1
        window.enableCursorRects()
        window.resetCursorRects()
    }

    private func tick() {
        // A release that never came, as when another app took it, must not hold the
        // panel for good. One still on its way comes sooner than this.
        turnsUp = QueueDragRow.buttonIsDown() ? 0 : turnsUp + 1
        if turnsUp > 60 { return onCancel() }

        let clip = scroll.contentView, y = clip.convert(pointer, from: nil).y
        let edge = min(32, clip.bounds.height / 4)
        let up = edge - (y - clip.bounds.minY), down = edge - (clip.bounds.maxY - y)
        guard max(up, down) > 0 else { return }
        let by = min(12, max(up, down) / 3) * (up > 0 ? -1 : 1)
        let to = min(max(0, clip.bounds.minY + by), max(0, document.frame.height - clip.bounds.height))
        guard to != clip.bounds.minY else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: to))
        scroll.reflectScrolledClipView(clip)
        move(to: pointer)
    }
}
