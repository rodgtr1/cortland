import Cocoa
import CortlandCore

/// Which repositories are folded on the full-width page, by root: kept in
/// queue-folded.json beside the window's session, so whether or not tabs are
/// restored. One that isn't in it is open.
enum QueueFoldStore {
    private struct Saved: Codable { var folded: [String] }

    static var defaultFileURL: URL {
        SessionStore.defaultFileURL.deletingLastPathComponent().appendingPathComponent("queue-folded.json")
    }

    /// Empty when it's missing or can't be read.
    static func load(from file: URL = defaultFileURL) -> Set<String> {
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return [] }
        return Set(saved.folded)
    }

    /// Folds or opens these, and leaves the others as the file has them now:
    /// another window may have written it.
    static func set(_ roots: [String], folded: Bool, in file: URL = defaultFileURL) {
        let before = load(from: file)
        let now = folded ? before.union(roots) : before.subtracting(roots)
        guard now != before else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Saved(folded: now.sorted())).write(to: file, options: .atomic)
        } catch {
            Log.error("failed to save the folded repositories: \(error)", category: "queue")
        }
    }
}

enum QueueFoldUI {
    /// A repository's name on the full-width page, with the chevron that folds it,
    /// and a folder on its panel. `path`: the whole of it, in the tooltip.
    static func name(_ name: NSTextField, path: String, folded: Bool, onPanel: Bool, onClick: @escaping () -> Void) -> QueuePressView {
        let head = QueuePressView(onClick: onClick)
        head.identifier = NSUserInterfaceItemIdentifier("queueFold")
        head.toolTip = path
        head.setAccessibilityLabel("\(folded ? "Open" : "Fold") \(name.stringValue)")
        head.setAccessibilityChildren([])
        let chevron = QueueStepMark(.fold(open: !folded), size: 16)
        for v in [chevron, name] {
            v.translatesAutoresizingMaskIntoConstraints = false
            head.addSubview(v)
        }
        NSLayoutConstraint.activate([
            chevron.leadingAnchor.constraint(equalTo: head.leadingAnchor),
            chevron.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            name.leadingAnchor.constraint(equalTo: head.leadingAnchor, constant: QueueSteps.indent + (onPanel ? SidebarText.size(27) : 0)),
            name.trailingAnchor.constraint(equalTo: head.trailingAnchor),
            name.topAnchor.constraint(equalTo: head.topAnchor),
            name.bottomAnchor.constraint(equalTo: head.bottomAnchor),
        ])
        if onPanel {
            let folder = NSImageView()
            folder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: SidebarText.size(15), weight: .medium))
            folder.contentTintColor = AppTheme.secondaryText
            folder.identifier = NSUserInterfaceItemIdentifier("queueSectionFolder")
            folder.translatesAutoresizingMaskIntoConstraints = false
            head.addSubview(folder)
            NSLayoutConstraint.activate([
                folder.leadingAnchor.constraint(equalTo: head.leadingAnchor, constant: QueueSteps.indent),
                folder.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            ])
        }
        return head
    }

    /// A piece of work in a folded repository: its title and status, and its steps.
    static func row(_ row: QueuePanel.FoldedRow, wide: Bool, lineColor: NSColor, onClick: @escaping () -> Void) -> QueuePressView {
        let view = QueuePressView(onClick: onClick)
        view.setAccessibilityLabel([row.title, row.place, row.status, row.step.map { "step: \($0.name)" } ?? "not started"]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        view.setAccessibilityChildren([])
        view.identifier = NSUserInterfaceItemIdentifier("queueRow-\(row.id)")
        view.toolTip = [row.title, row.phase, row.status].filter { !$0.isEmpty }.joined(separator: "\n")
        if !row.fixes.isEmpty { view.setAccessibilityHelp(row.fixes) }

        func line(_ text: String, _ style: QueueTextStyle, _ color: NSColor, weight: NSFont.Weight? = nil) -> NSTextField {
            let l = QueueUI.label(text, style: style, wide: wide, weight: weight, color: color, wraps: false)
            l.toolTip = nil  // the row's says it whole
            return l
        }
        let title = line(row.title, .body, AppTheme.primaryText, weight: .medium)
        title.identifier = NSUserInterfaceItemIdentifier("queueRowTitle")
        let place = line(row.place, .secondary, AppTheme.secondaryText)
        place.setContentCompressionResistancePriority(.required, for: .horizontal)
        let first = QueueUI.hstack(row.place.isEmpty ? [title] : [title, place], spacing: 10)
        first.alignment = .firstBaseline
        let status = line(row.status, .secondary, QueueDotView.color(role: row.role))
        status.identifier = NSUserInterfaceItemIdentifier("queueRowStatus")
        let text = QueueUI.vstack([first, status], spacing: 1)
        if !row.fixes.isEmpty { text.addArrangedSubview(line(row.fixes, .secondary, AppTheme.secondaryText)) }
        text.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(text)
        let steps = QueueSteps(at: row.step, role: row.role, dot: row.dot, lineColor: lineColor)
        steps.place(in: view, beside: wide)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: view.topAnchor, constant: 3),
            text.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: QueueSteps.indent),
        ])
        NSLayoutConstraint.activate(wide ? [
            text.trailingAnchor.constraint(lessThanOrEqualTo: steps.leadingAnchor, constant: -12),
            text.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3),
            steps.centerYAnchor.constraint(equalTo: first.centerYAnchor),
        ] : [
            text.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor),
            steps.topAnchor.constraint(equalTo: text.bottomAnchor, constant: 3),
            steps.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3),
        ])
        return view
    }
}

/// The five steps' columns: their names, or an item's dots. They line up down
/// the page, as every section is as wide as the page.
final class QueueSteps: NSView {
    /// Where a folded repository's rows start, under its name.
    static var indent: CGFloat { SidebarText.size(18) }
    private static var columnWidth: CGFloat { SidebarText.size(68) }

    /// The steps' names.
    convenience init() {
        self.init(QueuePanel.WorkStep.allCases.map {
            QueueUI.label($0.name, size: SidebarText.size(11), color: AppTheme.secondaryText, wraps: false)
        })
        identifier = NSUserInterfaceItemIdentifier("queueStepNames")
    }

    /// Those done, the one it's at with the item's own dot, and the rest hollow.
    convenience init(at step: QueuePanel.WorkStep?, role: String, dot: String, lineColor: NSColor) {
        let at = step?.rawValue ?? -1
        let dots = QueuePanel.WorkStep.allCases.map { s in
            s.rawValue < at ? QueueDotView(dot: "filled", role: "done", size: 10)
                : s.rawValue == at ? QueueDotView(dot: dot, role: role, size: 10, pulses: role == "running")
                : QueueDotView(dot: "ring", role: "waiting", size: 10)
        }
        self.init(dots)
        for (i, (a, b)) in zip(dots, dots.dropFirst()).enumerated() {
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = (i < at ? AppTheme.success.withAlphaComponent(0.7) : lineColor).cgColor
            line.translatesAutoresizingMaskIntoConstraints = false
            addSubview(line)
            NSLayoutConstraint.activate([
                line.leadingAnchor.constraint(equalTo: a.trailingAnchor, constant: 3),
                line.trailingAnchor.constraint(equalTo: b.leadingAnchor, constant: -3),
                line.centerYAnchor.constraint(equalTo: centerYAnchor),
                line.heightAnchor.constraint(equalToConstant: 1.5),
            ])
        }
    }

    /// Each in the middle of its column.
    private init(_ marks: [NSView]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: SidebarText.size(16)).isActive = true
        for (i, mark) in marks.enumerated() {
            mark.translatesAutoresizingMaskIntoConstraints = false
            addSubview(mark)
            mark.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
            NSLayoutConstraint(item: mark, attribute: .centerX, relatedBy: .equal, toItem: self, attribute: .trailing,
                               multiplier: (CGFloat(i) + 0.5) / CGFloat(marks.count), constant: 0).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Puts it in `row`: `beside` a title, or under it, where there's no room beside.
    func place(in row: NSView, beside: Bool) {
        row.addSubview(self)
        let width = widthAnchor.constraint(equalToConstant: 5 * Self.columnWidth)
        let start = leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: beside ? SidebarText.size(480) : Self.indent)
        // A narrow page has narrower columns; a wide one starts them no further right than this.
        // Neither may push the window or its pane wider.
        start.priority = beside ? .init(480) : .required
        width.priority = .init(485)
        NSLayoutConstraint.activate([width, start, trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor)])
    }
}
