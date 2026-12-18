import Cocoa

/// The words the check views show, kept apart from the views so they can be
/// tested.
enum VerifySummary {
    enum Tone: Equatable { case success, failure, running, neutral }

    static func tone(_ state: Verify.State) -> Tone {
        switch state {
        case .passed: return .success
        case .failed, .timedOut, .waitTimedOut: return .failure
        case .running: return .running
        default: return .neutral
        }
    }

    static func glyph(_ state: Verify.State) -> String {
        switch state {
        case .passed: return "\u{2713}"
        case .failed, .timedOut, .waitTimedOut: return "\u{2717}"
        case .running: return "\u{25CF}"
        case .queued: return "\u{25CB}"
        case .cancelled: return "\u{2013}"
        }
    }

    /// How long a settled check took: "1.2s", "14s", "2m 5s", "timed out".
    static func duration(_ c: Verify.CheckResult) -> String {
        if c.state == .timedOut { return "timed out" }
        if c.state == .waitTimedOut { return "gave up waiting" }
        guard c.state == .passed || c.state == .failed else { return "" }
        let ms = c.durationMs
        if ms < 10_000 { return String(format: "%.1fs", Double(ms) / 1000) }
        if ms < 60_000 { return "\(Int((Double(ms) / 1000).rounded()))s" }
        return "\(ms / 60_000)m \(Int((Double(ms) / 1000).rounded()) % 60)s"
    }

    /// A check's state in words, for its tooltip and output header.
    static func detail(_ c: Verify.CheckResult, timeoutSeconds: Int) -> String {
        let secs = String(format: c.durationMs < 10_000 ? "%.1f" : "%.0f", Double(c.durationMs) / 1000)
        switch c.state {
        case .passed:
            return c.reason.isEmpty ? "passed in \(secs) s" : "passed in \(secs) s; \(c.reason)"
        case .failed:
            var text = c.exitCode >= 0 ? "failed with exit code \(c.exitCode) after \(secs) s" : "failed after \(secs) s"
            if !c.reason.isEmpty { text += "; \(c.reason)" }
            // Evidence, never a pass: it still failed.
            if Verify.intermittent(c) { text += "; \(c.replayTest) passed when run again alone: suspected intermittent" }
            return text
        case .timedOut: return c.reason.isEmpty ? "timed out after \(timeoutSeconds) s" : c.reason
        case .waitTimedOut: return c.reason.isEmpty ? "gave up waiting for a lock" : c.reason
        case .running: return "running"
        case .queued: return "waiting to run"
        case .cancelled: return "stopped: a newer turn restarted the checks"
        }
    }

    /// "All 2 passed", "1 of 2 failed", "Running 1 of 3…"; nil with no results.
    static func headline(_ s: VerifyModel.RootState) -> (text: String, tone: Tone)? {
        guard s.hasResults else { return nil }
        let total = s.checks.count
        if s.status == .running {
            let done = s.checks.filter { $0.state.isSettled }.count
            return ("Running \(min(done + 1, total)) of \(total)\u{2026}", .running)
        }
        if s.failed > 0 { return ("\(s.failed) of \(total) failed", .failure) }
        if s.allPassed { return (total == 1 ? "Passed" : "All \(total) passed", .success) }
        return ("\(s.passed) of \(total) passed", .neutral)
    }

    static func ago(_ date: Date?, now: Date) -> String {
        guard let date else { return "" }
        let s = max(0, Int(now.timeIntervalSince(date).rounded()))
        if s < 10 { return "just now" }
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86_400 { return "\(s / 3600)h ago" }
        return "\(s / 86_400)d ago"
    }

    /// "12s ago", "Out of date" or nothing (while running).
    static func when(_ s: VerifyModel.RootState, now: Date) -> String {
        if s.status == .running { return "" }
        if s.stale { return "Out of date" }
        return ago(s.finishedAt, now: now)
    }

    /// Why there are no results to show; empty when there are.
    /// The "Checks" label's tooltip: where the commands are defined, when
    /// they run, and that a click opens the file.
    static func definedTip(_ s: VerifyModel.RootState) -> String {
        let place: String
        if s.definedInRepo {
            place = s.inherited ? "the main checkout's .cortland/verify.toml" : "this repository's .cortland/verify.toml"
        } else {
            place = "[verify] in ~/.config/cortland/config.toml"
        }
        return "Defined in \(place). They run after each agent turn that changes files.\nClick to open it."
    }

    static func statusText(_ s: VerifyModel.RootState) -> String {
        switch s.status {
        case .idle: return "Not run yet"
        case .checking: return "Checking where .cortland/verify.toml came from\u{2026}"
        case .untrusted:
            return s.asked ? "Waiting for your answer about .cortland/verify.toml" : "Not run: .cortland/verify.toml needs your OK"
        case .declined: return "Checks off for this repo"
        case .error: return s.reason
        default: return ""
        }
    }

    /// The Agents panel row's words after "N files changed".
    static func paneText(_ c: VerifyModel.PaneChecks) -> String {
        switch c.state {
        case .running: return "checks running"
        case .passed: return "checks passed"
        case .failed:
            return c.failed == 1 ? "1 check failed" : c.failed > 1 ? "\(c.failed) checks failed" : "checks failed"
        }
    }
}

extension VerifySummary.Tone {
    var color: NSColor {
        switch self {
        case .success: return AppTheme.success
        case .failure: return AppTheme.error
        case .running: return AppTheme.warning
        case .neutral: return AppTheme.mutedText
        }
    }

    /// Text on a tint: the tone itself on a dark theme, a deeper shade on a
    /// light one, where yellow and green on their own tint wash out.
    var ink: NSColor {
        Theme.shared.palette.isLight ? (color.blended(withFraction: 0.35, of: .black) ?? color) : color
    }
}

/// One check's result as a status pill: a rounded, softly tinted chip with a
/// glyph, the name and how long it took, so a row of them reads as results
/// rather than as choices. Green passed, red failed or timed out, amber
/// running (its dot pulses), neutral waiting or stopped.
final class CheckPillView: NSView {
    var onClick: (() -> Void)?
    private let glyphLabel = NSTextField(labelWithString: "")
    private let textLabel = NSTextField(labelWithString: "")
    private let fontSize: CGFloat
    private var tone: VerifySummary.Tone = .neutral
    private var isOpen = false
    private var isHovered = false
    private var tracking: NSTrackingArea?

    /// `label` replaces the check's own name and time (the collapsed "All 2
    /// checks passed" pill); `chevron` follows the text.
    init(check: Verify.CheckResult, label: String? = nil, chevron: String = "", open: Bool = false,
         interactive: Bool, fontSize: CGFloat = 11, tip: String?) {
        self.fontSize = fontSize
        super.init(frame: .zero)
        wantsLayer = true
        tone = VerifySummary.tone(check.state)
        isOpen = open
        toolTip = tip
        if !interactive { onClick = nil }

        glyphLabel.stringValue = VerifySummary.glyph(check.state)
        glyphLabel.font = NSFont.systemFont(ofSize: check.state == .running ? fontSize - 2 : fontSize, weight: .bold)
        glyphLabel.wantsLayer = true
        let text = NSMutableAttributedString(
            string: label ?? check.name,
            attributes: [.font: NSFont.systemFont(ofSize: fontSize, weight: .medium)]
        )
        let tinted = tone != .neutral
        let ink = tinted ? tone.ink : AppTheme.secondaryText
        text.addAttribute(.foregroundColor, value: ink, range: NSRange(location: 0, length: text.length))
        let time = label == nil ? VerifySummary.duration(check) : ""
        if !time.isEmpty {
            text.append(NSAttributedString(string: " " + time, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize - 1, weight: .regular),
                .foregroundColor: tinted ? ink.withAlphaComponent(0.8) : AppTheme.mutedText,
            ]))
        }
        if !chevron.isEmpty {
            text.append(NSAttributedString(string: " " + chevron, attributes: [
                .font: NSFont.systemFont(ofSize: (fontSize * 0.75).rounded()),
                .foregroundColor: tinted ? ink : AppTheme.mutedText,
            ]))
        }
        textLabel.attributedStringValue = text
        glyphLabel.textColor = ink

        let row = NSStackView(views: [glyphLabel, textLabel])
        row.orientation = .horizontal
        row.spacing = (fontSize * 0.4).rounded()
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let height = (fontSize * 1.9).rounded()
        NSLayoutConstraint.activate([
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: (fontSize * 0.8).rounded()),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(fontSize * 0.8).rounded()),
            heightAnchor.constraint(equalToConstant: height),
        ])
        layer?.cornerRadius = height / 2
        self.interactive = interactive
        updateBackground()
        if check.state == .running { pulse() }
    }

    private var interactive = false

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func pulse() {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 1
        animation.toValue = 0.25
        animation.duration = 0.6
        animation.autoreverses = true
        animation.repeatCount = .infinity
        glyphLabel.layer?.add(animation, forKey: "pulse")
    }

    private func updateBackground() {
        let alpha: CGFloat = isOpen ? 0.34 : interactive && isHovered ? 0.28 : 0.18
        if tone != .neutral {
            layer?.backgroundColor = tone.color.withAlphaComponent(alpha).cgColor
        } else {
            layer?.backgroundColor = (isOpen || (interactive && isHovered) ? AppTheme.buttonBackgroundHover : AppTheme.buttonBackground).cgColor
        }
        layer?.borderWidth = isOpen ? 1 : 0
        layer?.borderColor = tone.color.withAlphaComponent(0.7).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard interactive else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .cursorUpdate], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateBackground()
    }

    override func cursorUpdate(with event: NSEvent) {
        if interactive { NSCursor.pointingHand.set() } else { super.cursorUpdate(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        guard interactive else { return super.mouseDown(with: event) }
        onClick?()
    }
}

/// Lays its subviews out left to right, wrapping onto the next line, each
/// line's views centred on it.
final class FlowView: NSView {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 4

    override var isFlipped: Bool { true }

    func setViews(_ views: [NSView]) {
        subviews.forEach { $0.removeFromSuperview() }
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func arrange(width: CGFloat, apply: Bool) -> CGFloat {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var line: [(NSView, NSSize)] = []
        var lineHeight: CGFloat = 0
        func place() {
            guard apply else { return }
            var lx: CGFloat = 0
            for (view, size) in line {
                view.frame = NSRect(x: lx, y: y + (lineHeight - size.height) / 2, width: size.width, height: size.height)
                lx += size.width + spacing
            }
        }
        for view in subviews where !view.isHidden {
            var size = view.fittingSize
            size.width = min(size.width, max(width, 1))
            if !line.isEmpty && x + size.width > width {
                place()
                y += lineHeight + lineSpacing
                x = 0
                line = []
                lineHeight = 0
            }
            line.append((view, size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        place()
        return line.isEmpty && y == 0 ? 0 : y + lineHeight
    }

    private var lastWidth: CGFloat = -1

    override func layout() {
        super.layout()
        _ = arrange(width: bounds.width, apply: true)
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: arrange(width: bounds.width > 0 ? bounds.width : 400, apply: false))
    }
}

/// A repository's checks: the changes pane's Checks bar (one row of a summary
/// and pills with the actions on the right, a note, and the clicked check's
/// output), or the Changes panel's Checks section (a compact column). Hidden
/// when the repository has nothing to run. Follows `VerifyModel.shared`.
final class ChecksView: NSView {
    enum Style { case changesPane, gitPanel }

    private let style: Style
    private(set) var root = ""
    private var state = VerifyModel.RootState()
    /// The check whose output shows below the row (changes pane).
    private var expanded: Int?
    /// Every check passed: the row folds into one green pill until opened.
    private var showAll = false
    private var lastStatus: VerifyModel.Status = .off

    private let content = NSStackView()
    private let flow = FlowView()
    private let buttons = NSStackView()
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let noteRow = NSStackView()
    private let outputHeader = NSTextField(labelWithString: "")
    private let outputText = NSTextView()
    private let outputScroll = NSScrollView()
    private let outputBox = NSStackView()
    private var outputHeight: NSLayoutConstraint!
    private var collapsed: NSLayoutConstraint!
    private var contentBottom: NSLayoutConstraint!
    nonisolated(unsafe) private var ageTimer: Timer?
    private var themeObserver: ThemeObserver?
    private let fontSize: CGFloat = 11

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setup()
        NotificationCenter.default.addObserver(self, selector: #selector(modelChanged), name: .verifyChecksChanged, object: nil)
        themeObserver = ThemeObserver { [weak self] in self?.rebuild(force: true) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        ageTimer?.invalidate()
    }

    private func setup() {
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = style == .gitPanel ? 4 : 0
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)

        buttons.orientation = .horizontal
        buttons.spacing = 6
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)

        noteLabel.font = NSFont.systemFont(ofSize: fontSize)
        noteLabel.maximumNumberOfLines = style == .gitPanel ? 0 : 1
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noteRow.orientation = .horizontal
        noteRow.spacing = 6
        noteRow.addArrangedSubview(noteLabel)
        if style == .changesPane {
            let close = NSButton(title: "\u{00D7}", target: self, action: #selector(clearNote))
            close.isBordered = false
            close.toolTip = "Dismiss"
            noteRow.addArrangedSubview(close)
        }

        outputHeader.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        outputHeader.lineBreakMode = .byTruncatingTail
        outputHeader.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        outputText.isEditable = false
        outputText.isSelectable = true
        outputText.drawsBackground = false
        outputText.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        outputText.isVerticallyResizable = true
        outputText.textContainer?.widthTracksTextView = true
        outputText.autoresizingMask = [.width]
        outputScroll.documentView = outputText
        outputScroll.hasVerticalScroller = true
        outputScroll.autohidesScrollers = true
        outputScroll.drawsBackground = false
        outputScroll.borderType = .noBorder
        outputHeight = outputScroll.heightAnchor.constraint(equalToConstant: 120)
        outputHeight.isActive = true
        outputBox.orientation = .vertical
        outputBox.alignment = .leading
        outputBox.spacing = 6
        outputBox.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        outputBox.wantsLayer = true
        outputBox.addArrangedSubview(outputHeader)
        outputBox.addArrangedSubview(outputScroll)
        outputHeader.widthAnchor.constraint(equalTo: outputBox.widthAnchor, constant: -24).isActive = true
        outputScroll.widthAnchor.constraint(equalTo: outputBox.widthAnchor, constant: -24).isActive = true

        let inset: CGFloat = 12
        contentBottom = content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: style == .gitPanel ? -8 : 0)
        collapsed = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: style == .gitPanel ? 8 : 0),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        _ = inset
        rebuild()
    }

    /// The repository shown; refreshes its settings (a verify.toml added or
    /// edited changes what runs).
    func setRoot(_ newRoot: String) {
        if newRoot != root {
            root = newRoot
            expanded = nil
            showAll = false
        }
        if !root.isEmpty { VerifyModel.shared?.refresh(root) }
        rebuild()
    }

    @objc private func modelChanged() {
        rebuild()
    }

    @objc private func clearNote() {
        VerifyModel.shared?.clearNote(root)
    }

    @objc private func runClicked() {
        VerifyModel.shared?.run(root)
    }

    @objc private func reviewClicked() {
        VerifyModel.shared?.review(root)
    }

    @objc private func sendClicked() {
        VerifyModel.shared?.sendFailures(root)
    }

    @objc private func definitionClicked() {
        VerifyModel.shared?.openDefinition(root)
    }

    /// "Checks", as a quiet link to the file the checks are defined in.
    private func definitionLink() -> NSButton {
        let link = LinkLabelButton(title: "", target: self, action: #selector(definitionClicked))
        link.isBordered = false
        link.attributedTitle = NSAttributedString(string: "Checks", attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: AppTheme.primaryText,
        ])
        link.toolTip = VerifySummary.definedTip(state)
        link.refusesFirstResponder = true
        return link
    }

    private func button(_ title: String, action: Selector, primary: Bool = false, tip: String) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = NSFont.systemFont(ofSize: fontSize)
        b.toolTip = tip
        b.refusesFirstResponder = true
        if primary {
            b.keyEquivalent = ""
            b.bezelColor = AppTheme.accent
        }
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }

    private func label(_ text: String, color: NSColor, bold: Bool = false) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: fontSize, weight: bold ? .semibold : .regular)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    /// What the view last showed, so an unchanged state isn't rebuilt.
    private var built: (VerifyModel.RootState, Int?, Bool, String)?

    private func rebuild(force: Bool = false) {
        guard let model = VerifyModel.shared, !root.isEmpty else { return show(false) }
        state = model.state(for: root)
        guard state.status != .off else {
            built = nil
            return show(false)
        }
        let key = (state, expanded, showAll, VerifySummary.when(state, now: Date()))
        if !force, let built, built == key { return }
        built = key
        if state.status == .running && lastStatus != .running { showAll = false }
        lastStatus = state.status
        if let e = expanded, e >= state.checks.count { expanded = nil }

        layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let allPassed = state.allPassed
        let isCollapsed = style == .changesPane && allPassed && !showAll
        let when = VerifySummary.when(state, now: Date())

        // The summary and pills, or why there are none.
        var items: [NSView] = []
        if style == .changesPane {
            items.append(definitionLink())
        }
        if isCollapsed {
            let pill = CheckPillView(
                check: Verify.CheckResult(name: "", command: "", state: .passed),
                label: (state.checks.count == 1 ? "Check passed" : "All \(state.checks.count) checks passed")
                    + (when.isEmpty ? "" : "  \u{00B7}  " + when),
                chevron: "\u{25BC}",
                interactive: true,
                tip: "Show each check"
            )
            pill.onClick = { [weak self] in
                self?.showAll = true
                self?.rebuild()
            }
            items.append(pill)
        } else {
            if let headline = VerifySummary.headline(state) {
                let text = NSMutableAttributedString(string: headline.text, attributes: [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: headline.tone == .neutral ? AppTheme.mutedText : headline.tone.ink,
                ])
                if !when.isEmpty {
                    text.append(NSAttributedString(string: "  \u{00B7}  ", attributes: [
                        .font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: AppTheme.mutedText,
                    ]))
                    text.append(NSAttributedString(string: when, attributes: [
                        .font: NSFont.systemFont(ofSize: fontSize),
                        .foregroundColor: state.stale ? VerifySummary.Tone.running.ink : AppTheme.mutedText,
                    ]))
                }
                let summary = NSTextField(labelWithAttributedString: text)
                items.append(summary)
            }
            if state.hasResults {
                for (index, check) in state.checks.enumerated() {
                    let interactive = style == .changesPane
                    let open = interactive && expanded == index
                    var tip = check.command + "\n" + VerifySummary.detail(check, timeoutSeconds: state.timeoutSeconds)
                    if interactive && check.state.isSettled {
                        tip += open ? "\nClick to hide its output" : "\nClick to show its output"
                    } else if !interactive {
                        tip = check.command + "\nThe changes pane shows its output."
                    }
                    let pill = CheckPillView(
                        check: check,
                        chevron: interactive && check.state.isFailure ? (open ? "\u{25B2}" : "\u{25BC}") : "",
                        open: open,
                        interactive: interactive,
                        tip: tip
                    )
                    pill.alphaValue = state.stale ? 0.7 : 1
                    pill.onClick = { [weak self] in
                        guard let self else { return }
                        self.expanded = self.expanded == index ? nil : index
                        self.rebuild()
                    }
                    items.append(pill)
                }
            }
            if style == .changesPane && allPassed && showAll {
                let fold = NSButton(title: "\u{25B2}", target: self, action: #selector(foldClicked))
                fold.isBordered = false
                fold.font = NSFont.systemFont(ofSize: 8)
                fold.toolTip = "Fold into one pill"
                items.append(fold)
            }
            let status = VerifySummary.statusText(state)
            if !state.hasResults && !status.isEmpty {
                let why = label(style == .changesPane ? status.prefix(1).lowercased() + status.dropFirst() : status,
                                color: state.status == .error ? AppTheme.error : AppTheme.mutedText)
                why.toolTip = status
                items.append(why)
            }
        }
        flow.setViews(items)

        // The actions.
        var actions: [NSButton] = []
        if style == .changesPane && state.status == .done && state.failed > 0 {
            actions.append(button("Send Failures to Agent", action: #selector(sendClicked), primary: true,
                                  tip: "Send each failed command, its exit code and the end of its output to the agent"))
        }
        if state.status == .untrusted || state.status == .declined {
            actions.append(button(state.status == .declined ? "Change\u{2026}" : "Review\u{2026}", action: #selector(reviewClicked),
                                  tip: "Show what this repo's .cortland/verify.toml runs, and choose whether it may"))
        } else if state.status != .error && state.status != .checking {
            let run = button(state.status == .running ? "Running\u{2026}" : "Run Checks", action: #selector(runClicked),
                             tip: "Run this project's checks now")
            run.isEnabled = state.status != .running
            actions.append(run)
        }
        if style == .gitPanel && state.status == .done && state.failed > 0 {
            actions.insert(button("Send Failures", action: #selector(sendClicked), primary: true,
                                  tip: "Send each failed command, its exit code and the end of its output to the agent"), at: 0)
        }
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        actions.forEach { buttons.addArrangedSubview($0) }

        noteLabel.stringValue = state.note
        noteLabel.textColor = AppTheme.mutedText

        switch style {
        case .changesPane: layoutBar()
        case .gitPanel: layoutSection()
        }
        show(true)
        scheduleAgeTick()
    }

    @objc private func foldClicked() {
        showAll = false
        expanded = nil
        rebuild()
    }

    private func layoutBar() {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        flow.translatesAutoresizingMaskIntoConstraints = false
        buttons.translatesAutoresizingMaskIntoConstraints = false
        let rule = NSView()
        rule.wantsLayer = true
        rule.layer?.backgroundColor = AppTheme.divider.cgColor
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.isHidden = buttons.arrangedSubviews.isEmpty
        row.addSubview(flow)
        row.addSubview(rule)
        row.addSubview(buttons)
        content.addArrangedSubview(row)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: content.widthAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            flow.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
            flow.topAnchor.constraint(equalTo: row.topAnchor, constant: 5),
            flow.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -5),
            flow.trailingAnchor.constraint(equalTo: rule.leadingAnchor, constant: -8),
            rule.widthAnchor.constraint(equalToConstant: 1),
            rule.heightAnchor.constraint(equalToConstant: 18),
            rule.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            rule.trailingAnchor.constraint(equalTo: buttons.leadingAnchor, constant: -8),
            buttons.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            buttons.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])

        if !state.note.isEmpty {
            noteRow.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 4, right: 12)
            content.addArrangedSubview(noteRow)
            noteRow.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }

        if let index = expanded, state.checks.indices.contains(index), !(state.allPassed && !showAll) {
            let check = state.checks[index]
            outputHeader.stringValue = check.command + "  \u{00B7}  " + VerifySummary.detail(check, timeoutSeconds: state.timeoutSeconds)
            outputHeader.textColor = VerifySummary.tone(check.state).color
            outputText.string = check.outputTail.isEmpty ? "(no output)" : check.outputTail
            outputText.textColor = AppTheme.primaryText
            outputBox.layer?.backgroundColor = DiffColors.background.cgColor
            let lines = CGFloat(max(1, outputText.string.components(separatedBy: "\n").count))
            outputHeight.constant = min(lines * (fontSize + 4) + 4, 220)
            content.addArrangedSubview(outputBox)
            outputBox.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
            // The end of the output is what matters: start there.
            DispatchQueue.main.async { [weak self] in self?.outputText.scrollToEndOfDocument(nil) }
        }

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = AppTheme.divider.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        content.addArrangedSubview(divider)
        NSLayoutConstraint.activate([
            divider.heightAnchor.constraint(equalToConstant: 1),
            divider.widthAnchor.constraint(equalTo: content.widthAnchor),
        ])
    }

    private func layoutSection() {
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = AppTheme.divider.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        content.addArrangedSubview(divider)
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        divider.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true

        let header = label("CHECKS", color: AppTheme.mutedText, bold: true)
        let column = NSStackView(views: [header, flow])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        if !state.note.isEmpty { column.addArrangedSubview(noteRow) }
        if !buttons.arrangedSubviews.isEmpty { column.addArrangedSubview(buttons) }
        column.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 0, right: 12)
        column.translatesAutoresizingMaskIntoConstraints = false
        content.addArrangedSubview(column)
        column.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        flow.translatesAutoresizingMaskIntoConstraints = false
        flow.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -24).isActive = true
        noteLabel.preferredMaxLayoutWidth = max(100, bounds.width - 24)
    }

    private func show(_ visible: Bool) {
        isHidden = !visible
        collapsed.isActive = !visible
        contentBottom.isActive = visible
        if !visible {
            ageTimer?.invalidate()
            ageTimer = nil
        }
    }

    /// Keeps "12s ago" current while shown.
    private func scheduleAgeTick() {
        let wanted = state.finishedAt != nil && state.status == .done && !state.stale
        if wanted && ageTimer == nil {
            ageTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.window != nil else { return }
                    self.rebuild()
                }
            }
        } else if !wanted {
            ageTimer?.invalidate()
            ageTimer = nil
        }
    }
}

/// The question about a repository's .cortland/verify.toml that came from
/// its remote: which commands it would run, where it came from, and Always
/// allow for this repo / Allow once / Don't run. Not now (Escape) answers
/// nothing: no checks run, and the question comes back when the next turn in
/// that repository finishes, or from Review… in the changes pane or the Git
/// panel.
final class VerifyTrustDialog {
    enum Answer { case allowAlways, allowOnce, deny, notNow, openFile }

    let prompt: VerifyModel.Prompt
    private let alert = NSAlert()
    private weak var window: NSWindow?
    private var closedByCaller = false
    private var openFileChosen = false

    init(prompt: VerifyModel.Prompt) {
        self.prompt = prompt
    }

    func present(on window: NSWindow, answered: @escaping (Answer) -> Void) {
        self.window = window
        alert.messageText = "Run this repository's checks?"
        alert.informativeText = "\u{201C}\(prompt.repoName)\u{201D} has a .cortland/verify.toml file. It lists commands Cortland runs after each agent turn that changes files, to test the agent's work:"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Always Allow for This Repo")
        // For a headless worker's checks, which cortlandd runs: nothing runs
        // here, so there's nothing to allow once.
        if !prompt.answerOnly { alert.addButton(withTitle: "Allow Once") }
        alert.addButton(withTitle: "Don't Run")
        let notNow = alert.addButton(withTitle: "Not Now")
        notNow.keyEquivalent = "\u{1b}"
        alert.accessoryView = accessory()
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, !self.closedByCaller else { return }
            if self.openFileChosen { return answered(.openFile) }
            switch response {
            case .alertFirstButtonReturn: answered(.allowAlways)
            case .alertSecondButtonReturn: answered(self.prompt.answerOnly ? .deny : .allowOnce)
            case .alertThirdButtonReturn: answered(self.prompt.answerOnly ? .notNow : .deny)
            default: answered(.notNow)
            }
        }
    }

    /// Closes it without an answer (it was answered elsewhere, or the file
    /// changed and a new question replaces it).
    func close() {
        closedByCaller = true
        if let window, alert.window.isVisible {
            window.endSheet(alert.window)
        }
    }

    private func accessory() -> NSView {
        let width: CGFloat = 420
        let commands = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        commands.string = prompt.commands.joined(separator: "\n")
        commands.isEditable = false
        commands.isSelectable = true
        commands.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        commands.textContainerInset = NSSize(width: 4, height: 4)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        scroll.documentView = commands
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let lineHeight = NSLayoutManager().defaultLineHeight(for: commands.font!)
        let height = min(160, CGFloat(max(1, prompt.commands.count)) * lineHeight + 12)

        var origin = prompt.declined
            ? "Checks are off for this repository: you chose Don't Run for this version of the file. "
            : ""
        origin += "This file came with the repository from \(prompt.remote.isEmpty ? "its remote" : prompt.remote), so nothing has run yet. The commands run as you, on this machine. If the file changes, Cortland asks again."
        let originLabel = NSTextField(wrappingLabelWithString: origin)
        originLabel.font = NSFont.systemFont(ofSize: 11)
        originLabel.preferredMaxLayoutWidth = width

        let views: NSMutableArray = [scroll, originLabel]
        if !prompt.note.isEmpty {
            let note = NSTextField(wrappingLabelWithString: prompt.note)
            note.font = NSFont.systemFont(ofSize: 11)
            note.textColor = .systemOrange
            note.preferredMaxLayoutWidth = width
            views.add(note)
        }
        let open = NSButton(title: "Open File", target: self, action: #selector(openFile))
        open.isBordered = false
        open.contentTintColor = .linkColor
        open.toolTip = "Opens \(prompt.file) in the editor. Nothing runs until you answer: Review\u{2026} in the changes pane or the Changes panel asks again."
        views.add(open)

        let stack = NSStackView(views: views.compactMap { $0 as? NSView })
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: width),
            scroll.heightAnchor.constraint(equalToConstant: height),
            stack.widthAnchor.constraint(equalToConstant: width),
        ])
        stack.frame = NSRect(origin: .zero, size: NSSize(width: width, height: stack.fittingSize.height))
        stack.translatesAutoresizingMaskIntoConstraints = true
        return stack
    }

    @objc private func openFile() {
        openFileChosen = true
        if let window { window.endSheet(alert.window) }
    }
}

/// A borderless button that reads as a label and shows the pointing hand.
final class LinkLabelButton: NSButton {
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}
