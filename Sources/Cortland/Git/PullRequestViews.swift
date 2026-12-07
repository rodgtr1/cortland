import Cocoa

/// The Changes panel's Pull request section. Nothing for a repository gh can't
/// serve (not on GitHub, the default branch, detached HEAD); one hint line
/// when gh is missing or logged out; else Open PR…, or the PR with its
/// state, checks and review decision. A closed or merged PR shows its state
/// only. Follows `PullRequestModel.shared`.
final class PullRequestSectionView: NSView {
    private let column = NSStackView()
    private var collapsed: NSLayoutConstraint!
    private var columnBottom: NSLayoutConstraint!
    private var themeObserver: ThemeObserver?
    nonisolated(unsafe) private var noteTimer: Timer?
    private let fontSize: CGFloat = 11

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        column.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        collapsed = heightAnchor.constraint(equalToConstant: 0)
        columnBottom = column.bottomAnchor.constraint(equalTo: bottomAnchor)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild), name: .pullRequestChanged, object: nil)
        themeObserver = ThemeObserver { [weak self] in self?.rebuild() }
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        noteTimer?.invalidate()
    }

    private func label(_ text: String, color: NSColor, size: CGFloat? = nil, bold: Bool = false, wraps: Bool = false) -> NSTextField {
        let l = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: size ?? fontSize, weight: bold ? .semibold : .regular)
        l.textColor = color
        if !wraps { l.lineBreakMode = .byTruncatingTail }
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }

    private func button(_ title: String, action: Selector, enabled: Bool, tip: String) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = NSFont.systemFont(ofSize: fontSize)
        b.isEnabled = enabled
        b.toolTip = tip
        b.refusesFirstResponder = true
        return b
    }

    /// A count of checks as a tinted pill, in the checks' own look.
    private func countPill(_ state: Verify.State, count: Int, tip: String) -> NSView {
        CheckPillView(
            check: Verify.CheckResult(name: "", command: "", state: state),
            label: String(count),
            interactive: false,
            tip: tip
        )
    }

    private static func stateWord(_ s: String) -> (String, NSColor) {
        switch s {
        case "draft": return ("Draft", AppTheme.mutedText)
        case "merged": return ("Merged", Theme.shared.palette.mauve)
        case "closed": return ("Closed", AppTheme.error)
        default: return ("Open", AppTheme.success)
        }
    }

    private static func reviewWord(_ decision: String) -> (String, NSColor) {
        switch decision {
        case "APPROVED": return ("Approved", AppTheme.success)
        case "CHANGES_REQUESTED": return ("Changes requested", AppTheme.error)
        default: return ("Review required", AppTheme.mutedText)
        }
    }

    @objc private func rebuild() {
        column.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let model = PullRequestModel.shared else { return show(false) }
        let st = model.state
        let shown = [.missing, .unauthenticated, .none, .pullRequest, .error].contains(st)
        guard shown else { return show(false) }
        layer?.backgroundColor = AppTheme.sidebarBackground.cgColor

        var views: [NSView] = []
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = AppTheme.divider.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        views.append(label("PULL REQUEST", color: AppTheme.mutedText, bold: true))

        if !model.hint.isEmpty {
            views.append(label(model.hint, color: AppTheme.mutedText, size: 12, wraps: true))
        }
        if st == .error {
            let e = label(model.error, color: AppTheme.error)
            e.toolTip = model.error
            views.append(e)
        }
        if st == .none {
            views.append(button(model.operation == .create ? "Opening PR\u{2026}" : "Open PR\u{2026}",
                                action: #selector(openPRClicked), enabled: model.operation == nil,
                                tip: "Push this branch and open a pull request with gh"))
        }
        if st == .pullRequest, let pr = model.pr {
            // #N title: opens the PR in the browser.
            let title = NSButton(title: "#\(pr.number) \(pr.title)", target: self, action: #selector(openInBrowser))
            title.isBordered = false
            title.font = NSFont.systemFont(ofSize: 13)
            title.contentTintColor = AppTheme.primaryText
            title.alignment = .left
            title.lineBreakMode = .byTruncatingTail
            title.toolTip = "Open in browser: \(pr.url)"
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            views.append(title)

            // State · checks · review decision.
            var row: [NSView] = []
            let (word, color) = Self.stateWord(pr.displayState)
            row.append(label(word, color: color, bold: true))
            if pr.isOpen {
                if pr.checks.isEmpty {
                    row.append(label("No checks", color: AppTheme.mutedText))
                } else {
                    let key = "\u{2713} passed   \u{2717} failed   \u{25CF} running\n\n"
                    let list = pr.checks.map { c -> String in
                        let g: String
                        switch c.state {
                        case .passed: g = "\u{2713} "
                        case .failed: g = "\u{2717} "
                        case .pending: g = "\u{25CF} "
                        case .skipped: g = "\u{2013} "
                        }
                        return g + c.name
                    }.joined(separator: "\n")
                    if model.passed > 0 { row.append(countPill(.passed, count: model.passed, tip: key + list)) }
                    if model.failed > 0 { row.append(countPill(.failed, count: model.failed, tip: key + list)) }
                    if model.pending > 0 { row.append(countPill(.running, count: model.pending, tip: key + list)) }
                }
                if !pr.reviewDecision.isEmpty {
                    let (r, rc) = Self.reviewWord(pr.reviewDecision)
                    row.append(label(r, color: rc))
                }
            }
            let flow = FlowView()
            flow.setViews(row)
            flow.translatesAutoresizingMaskIntoConstraints = false
            views.append(flow)

            if pr.isOpen && model.failed > 0 {
                views.append(button(model.operation == .failures ? "Fetching Logs\u{2026}" : "Send Failures to Agent",
                                    action: #selector(sendFailures), enabled: model.operation == nil,
                                    tip: "Send the failed checks and the end of their Actions logs to the agent"))
            }
            if pr.isOpen {
                views.append(button(model.operation == .reviews ? "Fetching Comments\u{2026}" : "Send Review Comments to Agent",
                                    action: #selector(sendReviews), enabled: model.operation == nil,
                                    tip: "Send the reviews, inline comments and conversation to the agent"))
            }
        }
        if !model.note.isEmpty {
            views.append(label(model.note, color: AppTheme.mutedText, wraps: true))
            scheduleNoteClear()
        }

        column.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        for v in views {
            column.addArrangedSubview(v)
            v.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor, constant: -24).isActive = true
            if v is FlowView || (v as? NSTextField)?.maximumNumberOfLines == 0 {
                v.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -24).isActive = true
            }
        }
        show(true)
    }

    private func show(_ visible: Bool) {
        isHidden = !visible
        collapsed.isActive = !visible
        columnBottom.isActive = visible
    }

    /// The note goes after 8 s.
    private func scheduleNoteClear() {
        noteTimer?.invalidate()
        noteTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { _ in
            MainActor.assumeIsolated { PullRequestModel.shared?.clearNote() }
        }
    }

    @objc private func openPRClicked() {
        guard let window else { return }
        PullRequestDialog.present(on: window)
    }

    @objc private func openInBrowser() { PullRequestModel.shared?.openInBrowser() }
    @objc private func sendFailures() { PullRequestModel.shared?.sendFailuresToAgent() }
    @objc private func sendReviews() { PullRequestModel.shared?.sendReviewCommentsToAgent() }
}

/// Open PR: title and body prefilled from the branch's commits, a Draft box,
/// and Create, which pushes the branch when needed and runs `gh pr create`.
/// Shared by the Changes panel and the changes pane. It stays open until gh
/// answers, and shows gh's error when it fails.
final class PullRequestDialog: NSObject, NSTextFieldDelegate {
    private static var current: PullRequestDialog?

    private let sheet: NSPanel
    private weak var parent: NSWindow?
    private let targetRoot: String
    private let targetBase: String
    private let titleField = NSTextField()
    private let bodyView = NSTextView()
    private let draftBox = NSButton(checkboxWithTitle: "Draft", target: nil, action: nil)
    private let failureLabel = NSTextField(wrappingLabelWithString: "")
    private let createButton = NSButton(title: "Create", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var waitingForDraft = true

    static func present(on window: NSWindow) {
        guard current == nil, let model = PullRequestModel.shared else { return }
        let dialog = PullRequestDialog(model: model)
        current = dialog
        dialog.parent = window
        window.beginSheet(dialog.sheet)
        model.prepareCreate()
    }

    private init(model: PullRequestModel) {
        sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360), styleMask: [.titled], backing: .buffered, defer: true)
        targetRoot = model.root
        targetBase = model.defaultBranch
        super.init()
        build(model)
        model.onDraftReady = { [weak self] d, root in
            guard let self, self.waitingForDraft, root == self.targetRoot else { return }
            self.waitingForDraft = false
            if self.titleField.stringValue.isEmpty { self.titleField.stringValue = d.title }
            if self.bodyView.string.isEmpty { self.bodyView.string = d.body }
            self.updateButtons()
        }
        model.onCreated = { [weak self] _, root in
            guard let self, root == self.targetRoot else { return }
            self.close()
        }
        model.onCreateFailed = { [weak self] error, root in
            guard let self, root == self.targetRoot else { return }
            self.failureLabel.stringValue = error
            self.failureLabel.isHidden = false
            self.updateButtons()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(modelChanged), name: .pullRequestChanged, object: model)
    }

    private func build(_ model: PullRequestModel) {
        let heading = NSTextField(labelWithString: model.defaultBranch.isEmpty
            ? "Open pull request" : "Open pull request into \(model.defaultBranch)")
        heading.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let branch = NSTextField(labelWithString: "Branch \(model.branch)")
        branch.font = NSFont.systemFont(ofSize: 12)
        branch.textColor = .secondaryLabelColor

        let titleLabel = NSTextField(labelWithString: "Title")
        titleLabel.font = NSFont.systemFont(ofSize: 12)
        titleField.placeholderString = "What this pull request does"
        titleField.delegate = self

        let bodyLabel = NSTextField(labelWithString: "Description")
        bodyLabel.font = NSFont.systemFont(ofSize: 12)
        bodyView.isRichText = false
        bodyView.font = NSFont.systemFont(ofSize: 13)
        bodyView.isAutomaticQuoteSubstitutionEnabled = false
        bodyView.isAutomaticDashSubstitutionEnabled = false
        bodyView.textContainerInset = NSSize(width: 4, height: 4)
        bodyView.isVerticallyResizable = true
        bodyView.autoresizingMask = [.width]
        bodyView.textContainer?.widthTracksTextView = true
        let bodyScroll = NSScrollView()
        bodyScroll.documentView = bodyView
        bodyScroll.hasVerticalScroller = true
        bodyScroll.borderType = .bezelBorder
        bodyScroll.translatesAutoresizingMaskIntoConstraints = false
        let bodyHint = NSTextField(labelWithString: "Optional. Shown as the pull request's body on GitHub.")
        bodyHint.font = NSFont.systemFont(ofSize: 11)
        bodyHint.textColor = .secondaryLabelColor

        failureLabel.textColor = .systemRed
        failureLabel.font = NSFont.systemFont(ofSize: 12)
        failureLabel.isHidden = true
        failureLabel.preferredMaxLayoutWidth = 480

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"
        createButton.target = self
        createButton.action = #selector(createClicked)
        createButton.keyEquivalent = "\r"
        let buttons = NSStackView()
        buttons.setViews([cancelButton, createButton], in: .trailing)
        buttons.spacing = 8

        let stack = NSStackView(views: [heading, branch, titleLabel, titleField, bodyLabel, bodyScroll, bodyHint, draftBox, failureLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(10, after: branch)
        stack.setCustomSpacing(10, after: titleField)
        stack.setCustomSpacing(12, after: failureLabel)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        sheet.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 520),
            titleField.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            bodyScroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            bodyScroll.heightAnchor.constraint(equalToConstant: 160),
            failureLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        sheet.initialFirstResponder = titleField
        updateButtons()
    }

    private var busy: Bool { PullRequestModel.shared?.operation(for: targetRoot) == .create }

    private func updateButtons() {
        let busy = busy
        createButton.title = busy ? "Creating\u{2026}" : "Create"
        createButton.isEnabled = !busy && !titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        cancelButton.isEnabled = !busy
        titleField.isEnabled = !busy
        bodyView.isEditable = !busy
        draftBox.isEnabled = !busy
    }

    func controlTextDidChange(_ obj: Notification) { updateButtons() }

    @objc private func modelChanged() { updateButtons() }

    @objc private func cancelClicked() { close() }

    @objc private func createClicked() {
        guard !busy else { return }
        failureLabel.isHidden = true
        PullRequestModel.shared?.create(
            title: titleField.stringValue,
            body: bodyView.string,
            draft: draftBox.state == .on,
            root: targetRoot,
            base: targetBase
        )
    }

    private func close() {
        NotificationCenter.default.removeObserver(self)
        if let model = PullRequestModel.shared {
            model.onDraftReady = nil
            model.onCreated = nil
            model.onCreateFailed = nil
        }
        parent?.endSheet(sheet)
        sheet.orderOut(nil)
        Self.current = nil
    }
}
