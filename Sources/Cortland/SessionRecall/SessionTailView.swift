import Cocoa

/// The selected session's last few exchanges, shown beside the Session Recall
/// list, the newest at the bottom. Only ever shown: the keyboard stays with the
/// search field.
final class SessionTailView: NSView {
    private let textView = NSTextView()
    private let scrollView = NSScrollView()

    private static let readQueue = DispatchQueue(label: "app.cortland.session-recall.tail", qos: .userInitiated)
    /// Arrowing past rows doesn't read each one's log.
    private static let loadDelay: TimeInterval = 0.1
    private var pendingRead: DispatchWorkItem?
    /// What's on screen or on its way there.
    private var shownPath: String?
    private var shownActivity: Date?
    /// Bumped on every `show`, so a slower read can't land on a newer one.
    private var generation = 0

    private static let ageFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6

        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Show `record`'s last exchanges, or nothing.
    func show(_ record: SessionRecord?) {
        guard record?.logPath != shownPath || record?.activityDate != shownActivity else { return }
        layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        // Nothing rather than another session's words while it loads.
        if record?.logPath != shownPath { setPlaceholder(record == nil ? "" : "Loading…") }
        shownPath = record?.logPath
        shownActivity = record?.activityDate
        generation += 1
        pendingRead?.cancel()
        guard let record else { return }

        let request = generation
        let url = URL(fileURLWithPath: record.logPath)
        let agent = record.agent
        let work = DispatchWorkItem { @Sendable [weak self] in
            let turns = SessionTranscript.tail(at: url, agent: agent)
            DispatchQueue.main.async {
                guard let self, request == self.generation else { return }
                self.render(turns, agent: agent)
            }
        }
        pendingRead = work
        Self.readQueue.asyncAfter(deadline: .now() + Self.loadDelay, execute: work)
    }

    /// The next `show` reads the log again, even for the same session.
    func invalidate() {
        pendingRead?.cancel()
        generation += 1
        shownPath = nil
        shownActivity = nil
    }

    private func render(_ turns: [SessionTranscript.Turn], agent: SessionAgent) {
        guard !turns.isEmpty else { return setPlaceholder("Nothing in this session to show.") }
        let text = NSMutableAttributedString()
        for (index, turn) in turns.enumerated() {
            if index > 0 { text.append(NSAttributedString(string: "\n\n")) }
            var header = SessionPreviewPanel.header(for: turn.role, agent: agent)
            if let date = turn.date {
                header += " · " + Self.ageFormatter.localizedString(for: date, relativeTo: Date())
            }
            text.append(NSAttributedString(string: header + "\n", attributes: [
                .font: NSFont.boldSystemFont(ofSize: 11),
                .foregroundColor: SessionPreviewPanel.headerColor(for: turn.role)
            ]))
            text.append(NSAttributedString(string: turn.text, attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: AppTheme.primaryText
            ]))
        }
        textView.textStorage?.setAttributedString(text)
        scrollToEnd()
    }

    private func setPlaceholder(_ message: String) {
        textView.textStorage?.setAttributedString(NSAttributedString(string: message, attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: AppTheme.mutedText
        ]))
    }

    func scrollToEnd() {
        layoutSubtreeIfNeeded()
        if let container = textView.textContainer { textView.layoutManager?.ensureLayout(for: container) }
        textView.scrollToEndOfDocument(nil)
    }
}
