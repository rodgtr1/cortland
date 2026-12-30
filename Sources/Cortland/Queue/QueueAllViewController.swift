import Cocoa
import CortlandDaemonProtocol

/// Every repository with open work: under each one's name its entries, a title
/// and one status line each, with Answer… or Review where it needs the person,
/// then what isn't moving yet in one line. At full width it's the same list
/// with more room.
final class QueueAllViewController: NSViewController, QueuePressHolder {
    typealias Repo = QueueNext.OverviewRepo
    typealias Entry = QueueNext.OverviewEntry

    let model: QueueOverviewModel
    let inTab: Bool
    /// An entry was clicked, or its button.
    var onOpen: ((_ root: String, _ entry: Entry) -> Void)?
    /// A repository's name was clicked, or its line of what isn't moving.
    var onOpenRepo: ((_ root: String) -> Void)?
    /// Accepted work's next step, on a PR or not, and an open PR's View PR.
    var onRunNext: ((String, QueueNext.OverviewEntry) -> Void)?
    var onViewPr: ((QueueNext.OverviewEntry) -> Void)?
    /// What a next step's button says while a click on it is at work, by repository; nil when none is.
    var workingOn: ((String, QueueNext.OverviewEntry) -> String?)?
    var onPlan: (() -> Void)?
    var onAdd: (() -> Void)?
    /// A tab's switch, for the list's own header; the sidebar has it in its own.
    var makeScopeSwitch: ((_ halves: Bool) -> NSView)?
    /// What an action from here came to, at the top.
    var notice = "" { didSet { if notice != oldValue { rebuild() } } }
    /// The entry whose drawer is open.
    var opened: (root: String, id: String)? { didSet { markOpened() } }

    private let scroll = NSScrollView()
    private let document = QueueFlippedView()
    private var content = NSStackView()
    private var rows: [QueueAllRow] = []
    private var builtFor: [Bool]?
    private var themeObserver: ThemeObserver?

    init(model: QueueOverviewModel, inTab: Bool) {
        self.model = model
        self.inTab = inTab
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        root.addSubview(scroll)
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        view = root
        themeObserver = ThemeObserver { [weak self] in self?.rebuild() }
        model.onFix = { [weak self] in self?.fixChanged($0) }
        rebuild()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if builtFor != shape { rebuild() }
    }

    func queuePress(_ on: Bool) { model.setHeld(on) }

    private var isWide: Bool {
        view.bounds.width > 0 ? view.bounds.width >= SidebarText.size(620) : inTab
    }

    private func margin(wide: Bool) -> CGFloat { wide ? 24 : 12 }

    /// What the width decides: the layout, and which entries have their button under the status.
    private var shape: [Bool] {
        let wide = isWide, width = view.bounds.width - 2 * margin(wide: wide)
        return [wide] + model.repos.flatMap { repo in
            repo.entries.map { e in
                let line = QueueNext.agentLine(e.next, live: model.fixAgent(repo.root, e.id))
                return QueueAllRow.stacks(e, width: width, wide: wide, hasLine: !line.isEmpty)
            }
        }
    }

    /// What a fix's agent is doing changed (nil: cortlandd went): its line
    /// changes in place, unless the button and the colors are others too.
    private func fixChanged(_ fix: (root: String, unit: String)?) {
        let follow = rows.filter { fix == nil || ($0.root == fix?.root && $0.entry.id == fix?.unit) }
            .allSatisfy { $0.follow(model.fixAgent($0.root, $0.entry.id)) }
        if !follow { model.showAgain() }
    }

    func rebuild() {
        guard isViewLoaded else { return }
        let wide = isWide, shape = shape, at = scroll.contentView.bounds.origin
        builtFor = shape
        content.removeFromSuperview()
        rows = []
        let views = listViews(wide: wide, stacked: Array(shape.dropFirst()))
        content = QueueUI.vstack(views, spacing: wide ? 26 : 18)
        let side = margin(wide: wide)
        content.edgeInsets = NSEdgeInsets(top: wide ? 18 : 12, left: side, bottom: wide ? 24 : 16, right: side)
        content.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ] + views.map { $0.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -2 * side) })
        markOpened()
        // The list stays where it was scrolled to.
        if at.y > 0 {
            document.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: NSPoint(x: at.x, y: min(at.y, max(0, document.frame.height - scroll.contentView.bounds.height))))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func listViews(wide: Bool, stacked: [Bool]) -> [NSView] {
        var out: [NSView] = []
        if let makeScopeSwitch {
            let needs = QueueUI.label(model.needsText, style: .body, wide: true, color: AppTheme.accent, wraps: false)
            needs.identifier = NSUserInterfaceItemIdentifier("queueAllNeeds")
            if wide {
                let title = QueueUI.label("Queue", size: SidebarText.size(20), weight: .semibold, wraps: false)
                out.append(QueueUI.headerRow(QueueUI.hstack([title, makeScopeSwitch(false)], spacing: 14), needs))
            } else {
                out.append(makeScopeSwitch(true))
                if !model.needsText.isEmpty { out.append(needs) }
            }
        }
        for text in [notice, model.error] where !text.isEmpty {
            out.append(QueueUI.label(text, style: .body, wide: wide, color: AppTheme.secondaryText))
        }
        if !model.loaded {
            out.append(QueueUI.label("Loading the queues\u{2026}", style: .body, wide: wide, color: AppTheme.secondaryText))
        }
        var stacked = stacked[...]
        for repo in model.repos { out.append(repoView(repo, wide: wide, stacked: &stacked)) }
        if model.nothingOpen { out.append(emptyState(wide: wide)) }
        return out
    }

    private func repoView(_ repo: Repo, wide: Bool, stacked: inout ArraySlice<Bool>) -> NSView {
        let open = { [weak self] in self?.onOpenRepo?(repo.root) }
        let name = QueueAllLink(repo.label, font: .systemFont(ofSize: SidebarText.size(wide ? 15 : 13), weight: .semibold),
                                color: AppTheme.primaryText, onClick: { open() })
        name.identifier = NSUserInterfaceItemIdentifier("queueAllRepo-\(repo.root)")
        name.toolTip = "Open this repository's queue\n\(repo.root)"
        var views: [NSView] = [name]
        for e in repo.entries {
            let row = QueueAllRow(e, root: repo.root, wide: wide, stacked: stacked.popFirst() ?? false,
                                  fixAgent: model.fixAgent(repo.root, e.id), now: model.now,
                                  working: e.next.isEmpty ? nil : workingOn?(repo.root, e),
                                  onRunNext: { [weak self] in self?.onRunNext?(repo.root, e) },
                                  onViewPr: { [weak self] in self?.onViewPr?(e) },
                                  onClick: { [weak self] in self?.onOpen?(repo.root, e) })
            rows.append(row)
            views.append(row)
        }
        if !repo.idle.isEmpty {
            let idle = QueueAllLink(repo.idle, font: QueueTextStyle.secondary.font(wide: wide), color: AppTheme.secondaryText,
                                    inset: SidebarText.size(QueueAllRow.textX), onClick: { open() })
            idle.identifier = NSUserInterfaceItemIdentifier("queueAllIdle-\(repo.root)")
            idle.toolTip = "Open this repository's queue"
            views.append(idle)
        }
        let stack = QueueUI.vstack(views, spacing: wide ? 4 : 2)
        for v in views where v is QueueAllRow { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        for v in views where v is QueueAllLink { v.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true }
        return stack
    }

    /// Nothing open anywhere: the ways to add work, for the focused pane's repository.
    private func emptyState(wide: Bool) -> NSView {
        func button(_ title: String, primary: Bool, _ onClick: @escaping () -> Void) -> NSView {
            QueueActionButton(title, primary: primary, fontSize: wide ? 13 : 12, controlSize: wide ? .regular : .small,
                              inSidebar: true, onClick: onClick)
        }
        return QueueUI.vstack([
            QueueUI.label("Nothing is open in any repository.", style: .title, wide: wide, weight: .semibold),
            button("Plan work with an agent", primary: true) { [weak self] in self?.onPlan?() },
            button("+ Add item", primary: false) { [weak self] in self?.onAdd?() },
        ], spacing: 6)
    }

    private func markOpened() {
        for row in rows { row.isOpened = opened?.root == row.root && opened?.id == row.entry.id }
    }
}

/// An entry of the All list: a mark, its title, its status line, and at most
/// one button, beside the status or under it. Accepted work's is its card's
/// next step, with what its fix's agent is doing under the status. An open PR has View PR too, and says when it was last checked and
/// what went wrong. A click opens its drawer.
final class QueueAllRow: NSView {
    static let textX: CGFloat = 22

    let entry: QueueNext.OverviewEntry
    let root: String
    var isOpened = false { didSet { fill() } }
    private let onClick: () -> Void
    private let agentLine: QueueAgentLine?
    private var hovered = false
    private var tracking: NSTrackingArea?
    private weak var pressHolder: QueuePressHolder?

    /// `working`: what a next step's button says while a click on it is at work.
    /// `fixAgent`: what its fix's agent is at, newer than `entry`.
    init(_ entry: QueueNext.OverviewEntry, root: String, wide: Bool, stacked: Bool,
         fixAgent: [String: JSONValue]? = nil, now: @escaping () -> Date = Date.init, working: String? = nil,
         onRunNext: @escaping () -> Void = {}, onViewPr: @escaping () -> Void = {}, onClick: @escaping () -> Void) {
        self.entry = entry
        self.root = root
        self.onClick = onClick
        let atWork = QueueNext.agentAtWork(QueueNext.agentLine(entry.next, live: fixAgent), entry.next)
        agentLine = QueueAgentLine(entry.next, live: fixAgent, wide: wide, now: now)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("queueAllEntry-\(root)-\(entry.id)")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        nameForAccessibility()
        agentLine?.onText = { [weak self] in self?.nameForAccessibility() }
        setAccessibilityChildren(nil)

        let hasStep = !entry.next.isEmpty
        let role = Self.dotRole(atWork ? .running : entry.role)
        let tone = QueueDotView.color(role: role)
        let mark: NSView
        if entry.action == .answer {
            mark = QueueUI.label("?", style: .body, wide: wide, weight: .bold, color: tone, wraps: false)
        } else {
            mark = QueueDotView(dot: "filled", role: role, size: 10)
        }
        let title = QueueUI.label(entry.title, style: .body, wide: wide, weight: .medium)
        title.isSelectable = false
        title.maximumNumberOfLines = 2
        title.cell?.truncatesLastVisibleLine = true
        title.toolTip = entry.stack.isEmpty ? entry.title : "\(entry.title)\nIn \(entry.stack)"
        let count = QueueUI.label(entry.count, style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.isHidden = entry.count.isEmpty
        let status = QueueUI.label(entry.status, style: .secondary, wide: wide,
                                   color: atWork ? AppTheme.primaryText : entry.action == nil ? AppTheme.secondaryText : tone,
                                   wraps: hasStep)
        status.toolTip = [entry.status, entry.tip].filter { !$0.isEmpty }.joined(separator: "\n")
        if hasStep {
            // Whole: "All checks passed" alone isn't "GitHub blocks the merge".
            status.isSelectable = false
            status.maximumNumberOfLines = 2
            status.cell?.truncatesLastVisibleLine = true
        }
        let checked = QueueUI.label(entry.checked, style: .secondary, wide: wide, color: AppTheme.secondaryText, wraps: false)
        checked.identifier = NSUserInterfaceItemIdentifier("queueAllChecked")
        let lines = QueueUI.vstack([status] + [agentLine].compactMap { $0 } + (entry.checked.isEmpty ? [] : [checked]), spacing: 1)
        let actions = Self.buttons(entry, wide: wide, atWork: atWork, working: working, onRunNext: onRunNext, onViewPr: onViewPr, onClick: onClick)
        let buttons: NSView? = actions.isEmpty ? nil : stacked ? QueueUI.buttons(actions) : QueueUI.hstack(actions, spacing: 6)
        if hasStep { setAccessibilityChildren(actions) }
        let problems = [entry.next, entry.next["also"]?.objectValue, entry.next["update"]?.objectValue]
            .compactMap { $0?["problem"]?.stringValue }
        let problem = QueueUI.label(problems.joined(separator: "\n"), style: .secondary, wide: wide, color: AppTheme.warning)
        problem.isSelectable = false

        for v in [mark, title, count, lines] + [buttons].compactMap({ $0 }) + (problems.isEmpty ? [] : [problem]) {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let x = SidebarText.size(Self.textX)
        let snug = count.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 6)
        snug.priority = .defaultHigh
        title.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let titleEnd = entry.count.isEmpty ? title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6)
            : count.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6)
        NSLayoutConstraint.activate([
            mark.centerXAnchor.constraint(equalTo: leadingAnchor, constant: x / 2),
            mark.centerYAnchor.constraint(equalTo: title.firstBaselineAnchor, constant: -SidebarText.size(wide ? 4.5 : 4)),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: x),
            snug, titleEnd,
            count.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 6),
            count.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            lines.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            lines.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
        ])
        // The status and the buttons: as high as the higher one.
        let low = NSLayoutGuide()
        addLayoutGuide(low)
        let snugLow = low.heightAnchor.constraint(equalToConstant: 0)
        snugLow.priority = .fittingSizeCompression
        NSLayoutConstraint.activate([
            low.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1), snugLow,
            lines.topAnchor.constraint(greaterThanOrEqualTo: low.topAnchor),
            lines.bottomAnchor.constraint(lessThanOrEqualTo: low.bottomAnchor),
        ])
        if problems.isEmpty {
            low.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4).isActive = true
        } else {
            NSLayoutConstraint.activate([
                problem.topAnchor.constraint(equalTo: low.bottomAnchor, constant: 3),
                problem.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                problem.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
                problem.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            ])
        }
        guard let buttons else {
            lines.topAnchor.constraint(equalTo: low.topAnchor).isActive = true
            return
        }
        for b in actions { b.setContentCompressionResistancePriority(.required, for: .horizontal) }
        NSLayoutConstraint.activate(stacked ? [
            lines.topAnchor.constraint(equalTo: low.topAnchor),
            buttons.topAnchor.constraint(equalTo: lines.bottomAnchor, constant: 4),
            buttons.bottomAnchor.constraint(equalTo: low.bottomAnchor),
            buttons.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ] : [
            buttons.topAnchor.constraint(greaterThanOrEqualTo: low.topAnchor),
            buttons.bottomAnchor.constraint(lessThanOrEqualTo: low.bottomAnchor),
            buttons.centerYAnchor.constraint(equalTo: low.centerYAnchor),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            lines.centerYAnchor.constraint(equalTo: low.centerYAnchor),
            lines.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -8),
        ])
    }

    private func nameForAccessibility() {
        setAccessibilityLabel([entry.title, entry.count, entry.status, agentLine?.text ?? "", entry.checked]
            .filter { !$0.isEmpty }.joined(separator: ", "))
    }

    /// `QueueAgentLine.follow`; true too when there's no line to show, as before.
    func follow(_ fixAgent: [String: JSONValue]?) -> Bool {
        agentLine?.follow(fixAgent) ?? QueueNext.agentLine(entry.next, live: fixAgent).isEmpty
    }

    private static func dotRole(_ role: QueueNext.OverviewEntry.Role) -> String {
        switch role {
        case .needs: return "review"
        case .blocked: return "blocked"
        case .running: return "running"
        case .done: return "done"
        case .sub: return ""
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func buttons(_ entry: QueueNext.OverviewEntry, wide: Bool, atWork: Bool = false, working: String? = nil, onRunNext: @escaping () -> Void = {},
                                onViewPr: @escaping () -> Void = {}, onClick: @escaping () -> Void = {}) -> [NSButton] {
        func button(_ title: String, primary: Bool, _ onClick: @escaping () -> Void) -> NSButton {
            QueueActionButton(title, primary: primary, fontSize: wide ? 13 : 12, controlSize: wide ? .regular : .small,
                              inSidebar: true, onClick: onClick)
        }
        guard let action = entry.action else { return [] }
        if !entry.next.isEmpty {
            var out: [NSButton] = []
            let label = entry.next["label"]?.stringValue ?? "", views = entry.next["action"]?.stringValue == "view_pr"
            if !label.isEmpty, !views {
                let b = button(working ?? label, primary: !atWork, onRunNext)
                b.isEnabled = working == nil && entry.next["enabled"]?.boolValue == true
                out.append(b)
            }
            if !entry.url.isEmpty { out.append(button("View PR", primary: false, onViewPr)) }
            return out
        }
        let b = button(action == .answer ? "Answer\u{2026}" : "Review", primary: true, onClick)
        if entry.role == .blocked {
            b.bezelColor = AppTheme.warning
            let text = NSMutableAttributedString(attributedString: b.attributedTitle)
            text.addAttribute(.foregroundColor, value: AppTheme.readableText(on: AppTheme.warning), range: NSRange(location: 0, length: text.length))
            b.attributedTitle = text
        }
        return [b]
    }

    /// The buttons go under the status where beside it would leave that too
    /// little room: sooner when there's a line on a fix's agent.
    static func stacks(_ entry: QueueNext.OverviewEntry, width: CGFloat, wide: Bool, hasLine: Bool) -> Bool {
        let buttons = buttons(entry, wide: wide)
        guard width > 0, !buttons.isEmpty else { return false }
        func long(_ text: String) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: QueueTextStyle.secondary.font(wide: wide)]).width) + 4
        }
        let room = width - SidebarText.size(textX) - 14
            - buttons.reduce(CGFloat(6 * (buttons.count - 1))) { $0 + $1.intrinsicContentSize.width }
        // The status may wrap or be cut short; how old it is may not.
        return room < min(long(entry.status), SidebarText.size(hasLine ? 130 : 90)) || (!entry.checked.isEmpty && room < long(entry.checked))
    }

    private func fill() {
        layer?.backgroundColor = (isOpened || hovered ? AppTheme.buttonBackground : .clear).cgColor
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
        fill()
    }
    override func mouseExited(with event: NSEvent) {
        hovered = false
        fill()
    }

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

/// A line of the All list that opens its repository's queue.
final class QueueAllLink: NSView {
    let label: NSTextField
    private let color: NSColor
    private let onClick: () -> Void
    private var tracking: NSTrackingArea?
    private weak var pressHolder: QueuePressHolder?

    init(_ text: String, font: NSFont, color: NSColor, inset: CGFloat = 0, onClick: @escaping () -> Void) {
        label = NSTextField(labelWithString: text)
        self.color = color
        self.onClick = onClick
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(text)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { label.textColor = AppTheme.accent }
    override func mouseExited(with event: NSEvent) { label.textColor = color }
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
