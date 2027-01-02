import Cocoa

/// The answer you write to one queue item's question, in its drawer. It keeps
/// its own text view, so the text, selection, undo and scroll position stay
/// while the drawer around it is rebuilt, closed or shows another item.
@MainActor
final class QueueAnswerBox: NSObject, NSTextViewDelegate {
    typealias Reply = QueueDraft.Reply

    /// What Use this draft replaced, for Put mine back.
    private struct Kept {
        var text: String
        var from: Reply?
        var isStale: Bool
        /// You wrote or edited it: not a draft as it came.
        var isWritten: Bool
    }

    let view = QueueAnswerBoxView()
    /// The panel whose drawer shows it: a view can only be in one.
    weak var panel: QueuePanelViewController?
    /// What it says about itself changed (not its text alone).
    var onChange: (() -> Void)?
    /// What was typed made it taller or shorter.
    var onResize: (() -> Void)?

    /// The draft it started from, edited or not.
    private(set) var from: Reply?
    /// The question it's for (`question_at`); nil until queue_show said.
    private(set) var question: String?
    /// Written for an earlier question.
    private(set) var isStale = false
    private(set) var isSending = false
    /// Why the last send or ask failed, said beside the buttons.
    var problem = ""

    /// Typed in, or emptied: no draft goes in by itself any more.
    private var isTouched = false
    /// Answered: no draft goes in for this question any more.
    private var isSent = false
    /// The drafts that had their chance to go in by themselves.
    private var seen: Set<String> = []
    private var replaced: [Kept] = []
    /// The draft a card showed when its Answer… was clicked, until queue_show has it.
    private var wanted: (question: String, key: String)?
    private let undo = UndoManager()
    private var isWriting = false

    override init() {
        super.init()
        view.textView.delegate = self
    }

    var textView: QueueAnswerTextView { view.textView }
    var text: String { textView.string }
    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canPutBack: Bool { !replaced.isEmpty }
    /// You wrote or edited what's in it.
    private var isWritten: Bool { !trimmed.isEmpty && text != from?.text }

    // MARK: - Its question and drafts

    /// What queue_show says now: a new question starts over, and a draft goes
    /// in once, if nothing was typed.
    func sync(question now: String, offers: [Reply]) {
        if question != now {
            if question != nil { startOver() }
            question = now
            seen = []
            isSent = false
        }
        takeWanted(offers)
        for o in offers where seen.insert(o.key).inserted {
            if !isTouched && !isSent && trimmed.isEmpty { write(o.text, from: o) }
        }
    }

    /// Another question: a draft as it came goes; what you wrote stays, for you to check.
    private func startOver() {
        problem = ""
        replaced = replaced.filter(\.isWritten).map { Kept(text: $0.text, from: nil, isStale: true, isWritten: true) }
        if isWritten {
            from = nil
            isStale = true
        } else if let mine = replaced.popLast() {
            write(mine.text, from: nil, isStale: true)
        } else {
            write("", from: nil)
            isTouched = false
        }
    }

    /// A card's Answer…: the draft it shows goes in, once queue_show has it,
    /// but never over what you wrote.
    func want(question: String, key: String) { wanted = (question, key) }

    private func takeWanted(_ offers: [Reply]) {
        guard let w = wanted else { return }
        guard w.question == question else { return wanted = nil }
        guard let o = offers.first(where: { $0.key == w.key }) else { return }
        wanted = nil
        if !isWritten && !isSent && from?.key != o.key { write(o.text, from: o) }
    }

    func use(_ o: Reply) {
        // An untouched draft is no loss once something of yours is kept.
        if isWritten || (!trimmed.isEmpty && replaced.isEmpty) {
            replaced.append(Kept(text: text, from: from, isStale: isStale, isWritten: isWritten))
        }
        write(o.text, from: o)
        isTouched = true
        wanted = nil
    }

    func putBack() {
        guard let k = replaced.popLast() else { return }
        write(k.text, from: k.from, isStale: k.isStale)
        isTouched = true
    }

    /// A draft was asked for: with nothing written, it may go in.
    func asked() {
        problem = ""
        if trimmed.isEmpty { isTouched = false }
    }

    // MARK: - Sending

    func startSending() {
        isSending = true
        problem = ""
    }

    /// cortlandd answered for the text sent for a question.
    func finishSending(_ sent: String, question asked: String?, ok: Bool, error: String) {
        isSending = false
        problem = error
        guard ok else { return }
        if question == asked { isSent = true }
        // Changed meanwhile, or by now another question's draft: it stays.
        guard trimmed == sent, question == asked || isStale else { return }
        write("", from: nil)
        isTouched = false
        replaced = []
        wanted = nil
    }

    // MARK: - Its text

    private func write(_ text: String, from: Reply?, isStale: Bool = false) {
        isWriting = true
        if textView.hasMarkedText() {
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
        }
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        textView.scroll(.zero)
        textView.needsDisplay = true
        isWriting = false
        // Its steps are about the text that was there.
        undo.removeAllActions()
        self.from = from
        self.isStale = isStale
        view.fit()
    }

    func textDidChange(_ notification: Notification) {
        guard !isWriting else { return }
        isTouched = true
        wanted = nil
        if view.fit() { onResize?() }
        // Emptied: what you write next is yours, not the draft's.
        if trimmed.isEmpty && (from != nil || isStale) {
            from = nil
            isStale = false
            onChange?()
        }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }
}

/// The answer boxes by repository and item, until Cortland quits, and the
/// open boxes of a correction that overrules the lead's answer.
@MainActor
final class QueueAnswerBoxes {
    static let shared = QueueAnswerBoxes()
    private var boxes: [String: QueueAnswerBox] = [:]
    private var corrections: [String: QueueAnswerBox] = [:]

    /// The item's correction, while its box is open.
    func correction(root: String, id: String) -> QueueAnswerBox? { corrections["\(root)\n\(id)"] }

    func openCorrection(root: String, id: String) -> QueueAnswerBox {
        if let b = correction(root: root, id: id) { return b }
        let b = QueueAnswerBox()
        b.textView.placeholder = "Your correction: the worker gets it as overruling the lead\u{2026}"
        b.textView.setAccessibilityLabel("Your correction")
        corrections["\(root)\n\(id)"] = b
        return b
    }

    func closeCorrection(root: String, id: String) { corrections["\(root)\n\(id)"] = nil }

    func box(root: String, id: String) -> QueueAnswerBox {
        let key = "\(root)\n\(id)"
        if let b = boxes[key] { return b }
        let b = QueueAnswerBox()
        boxes[key] = b
        return b
    }
}

/// The box itself: as tall as its text, up to a limit, then it scrolls.
final class QueueAnswerBoxView: NSView {
    let textView = QueueAnswerTextView(usingTextLayoutManager: false)
    private let scroll = QueueAnswerScrollView()
    private lazy var height = heightAnchor.constraint(equalToConstant: SidebarText.size(64))

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1

        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.drawsBackground = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 4, height: 7)
        textView.setAccessibilityLabel("Your answer")
        textView.setAccessibilityPlaceholderValue(textView.placeholder)

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = textView
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            height,
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The theme's colors and the sidebar's text size.
    func style(wide: Bool) {
        layer?.backgroundColor = AppTheme.windowBackground.cgColor
        layer?.borderColor = AppTheme.border.cgColor
        let font = QueueTextStyle.body.font(wide: wide)
        if textView.font != font { textView.font = font }
        if textView.textColor != AppTheme.primaryText { textView.textColor = AppTheme.primaryText }
        textView.insertionPointColor = AppTheme.primaryText
        fit()
    }

    /// Takes the height its text needs; whether that changed it.
    @discardableResult
    func fit() -> Bool {
        guard let manager = textView.layoutManager, let container = textView.textContainer else { return false }
        manager.ensureLayout(for: container)
        let needs = ceil(manager.usedRect(for: container).height) + 2 * textView.textContainerInset.height + 2
        let new = min(max(needs, SidebarText.size(64)), SidebarText.size(220))
        guard abs(new - height.constant) > 0.5 else { return false }
        height.constant = new
        return true
    }

    override func layout() {
        super.layout()
        fit()
    }
}

/// Passes the wheel on to the drawer while all of the text shows.
private final class QueueAnswerScrollView: NSScrollView {
    /// Always over the text. One beside it narrows the text, which changes the
    /// height the box takes from it, which hides or shows the scroller again:
    /// layout never settles, and AppKit ends the app.
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    override func scrollWheel(with event: NSEvent) {
        if (documentView?.frame.height ?? 0) > contentView.bounds.height + 1 {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

/// Return is a new line, ⌘Return sends and Esc closes the drawer.
final class QueueAnswerTextView: NSTextView {
    var placeholder = "Type the answer the worker gets\u{2026}" {
        didSet { setAccessibilityPlaceholderValue(placeholder) }
    }

    var onSend: (() -> Void)?
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let keys = event.charactersIgnoringModifiers
        if window?.firstResponder === self, !hasMarkedText(), keys == "\r" || keys == "\u{3}",
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
            onSend?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let font else { return }
        let x = textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0)
        let y = textContainerOrigin.y
        NSAttributedString(string: placeholder, attributes: [.font: font, .foregroundColor: AppTheme.mutedText])
            .draw(in: NSRect(x: x, y: y, width: max(0, bounds.width - 2 * x), height: max(0, bounds.height - y)))
    }
}
