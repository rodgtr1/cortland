import Cocoa
import CortlandCore
import CortlandDaemonProtocol
import CortlandProof

/// A proof card (cortland-linux ProofCard and ProofCardView.qml), opened from
/// an Agents panel row's proof line. Top to bottom: the summary, the verdict
/// from the checks, the risky change alarm and how each part was judged,
/// what the person asked for (when the request had a checklist), each part
/// the agent listed with what Cortland ran, its judgment, and the person's own
/// mark (fine or not, with a note, for Send it back), links to the raw
/// files (the proof as sent, each part's whole output), then Merge it,
/// Try it, Run again and Send it back. It closes when the agent starts
/// another turn (the proof was for the one before). When the pane closes it
/// stays until dismissed, `stale`: the actions off, but for Run again.
@MainActor
final class ProofCardPanel: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    let paneID: UUID
    var onClose: (() -> Void)?

    private weak var center: ProofCenter?
    let panel: NSPanel
    private let list = NSStackView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    let noteField = NSTextField()
    let mergeButton = QueueActionButton("Merge it", primary: true, target: nil, action: nil)
    private let tryButton = NSButton(title: "Try it", target: nil, action: nil)
    let againButton = NSButton(title: "Run again", target: nil, action: nil)
    private let sendBackButton = NSButton(title: "Send it back", target: nil, action: nil)
    private let dismissButton = NSButton(title: "Dismiss", target: nil, action: nil)

    /// What the person marked, and each part's controls for it, by part.
    private(set) var marks = ProofCard.Marks()
    private(set) var markControls: [NSSegmentedControl] = []
    private(set) var markNotes: [NSTextField] = []

    private(set) var stale = false
    private var agent = ""
    private var worker = ""
    private var row: ProofInbox.Row?
    private var mergeWay: ProofCard.MergeWay = .none
    private var branch = ""
    /// Try it: "", "starting" or "running".
    private(set) var tryState = ""
    private var busy = false
    private var runningAgain = false

    init(paneID: UUID, center: ProofCenter) {
        self.paneID = paneID
        self.center = center
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        build()
        noteField.stringValue = center.drafts[paneID] ?? ""
        marks = center.markDrafts[paneID] ?? marks
    }

    func show(over window: NSWindow?) {
        if let window, panel.parent == nil {
            let frame = window.frame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
            window.addChildWindow(panel, ordered: .above)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func close() { panel.close() }

    func windowWillClose(_ notification: Notification) {
        // Its site stops with it.
        stopTry()
        center?.keepDraft(paneID, noteField.stringValue, marks)
        panel.parent?.removeChildWindow(panel)
        onClose?()
    }

    // MARK: - What it shows

    func load(agent: String, row: ProofInbox.Row, worker: String, stale: Bool) {
        let first = self.row == nil
        self.agent = agent
        self.worker = worker
        if stale && !self.stale { stopTry() }
        self.stale = stale
        if !first, self.row == row { return updateButtons() }
        self.row = row
        if marks.atMs != row.proof.atMs { marks = ProofCard.Marks(atMs: row.proof.atMs) }
        panel.title = (row.title.isEmpty ? Proof.cardTitle(proofSent: row.proofSent) : row.title)
            + (agent.isEmpty ? "" : " · \(agent)")
        if first { lookAtCheckout() }
        rebuild()
    }

    private func build() {
        let content = NSView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        list.translatesAutoresizingMaskIntoConstraints = false
        let document = ProofFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document

        messageLabel.font = NSFont.systemFont(ofSize: 12)
        messageLabel.isHidden = true
        noteField.placeholderString = "What to fix (Send it back)"
        mergeButton.target = self
        mergeButton.action = #selector(mergeClicked)
        tryButton.target = self
        tryButton.action = #selector(tryClicked)
        againButton.target = self
        againButton.action = #selector(againClicked)
        againButton.toolTip = "Runs this proof's commands and screenshots again in the agent's checkout as it is now"
        sendBackButton.target = self
        sendBackButton.action = #selector(sendBackClicked)
        dismissButton.target = self
        dismissButton.action = #selector(dismissClicked)
        let closeButton = NSButton(title: "Close", target: self, action: #selector(closeClicked))
        closeButton.keyEquivalent = "\u{1b}"
        for b in [tryButton, againButton, sendBackButton, dismissButton, closeButton] { AppTheme.styleButton(b) }
        let buttons = NSStackView(views: [mergeButton, tryButton, againButton, noteField, sendBackButton, dismissButton, closeButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        noteField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for v in [scroll, messageLabel, buttons] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            messageLabel.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            messageLabel.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            messageLabel.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: messageLabel.bottomAnchor, constant: 8),
            buttons.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
    }

    private func text(_ s: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor = .labelColor,
                      mono: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: s)
        field.font = mono ? NSFont.monospacedSystemFont(ofSize: size - 1, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = true
        return field
    }

    static func toneColor(_ tone: String) -> NSColor {
        switch tone {
        case "good": return AppTheme.success
        case "bad": return AppTheme.error
        case "warn": return AppTheme.warning
        default: return .secondaryLabelColor
        }
    }

    static func evidenceColor(_ e: Proof.Evidence) -> NSColor {
        switch e {
        case .verified: return AppTheme.success
        case .failed: return AppTheme.error
        case .blocked, .pending, .observed: return AppTheme.warning
        case .reported, .unverified: return .secondaryLabelColor
        }
    }

    /// The checks the card judges by, from the row's checks line.
    static func checks(_ text: String) -> ProofCard.Checks {
        let t = text.lowercased()
        var c = ProofCard.Checks()
        if t.isEmpty { return c }
        if t.contains("failed") { c.state = "failed" }
        else if t.contains("running") { c.state = "running" }
        else if t.contains("passed") { c.state = "passed" }
        else if t.contains("approv") { c.state = "approval" }
        else if t.contains("can't run") || t.contains("error") { c.state = "error" }
        return c
    }

    /// A part's Fine and Not fine, and its note once it's marked.
    private func markRow(_ i: Int) -> NSView {
        let control = NSSegmentedControl(labels: ["Fine", "Not fine"], trackingMode: .selectAny, target: self,
                                         action: #selector(markClicked(_:)))
        control.controlSize = .small
        control.font = NSFont.systemFont(ofSize: 11)
        control.tag = i
        control.toolTip = "Send it back tells the agent; click again to clear"
        control.setAccessibilityLabel("Part \(i + 1)")
        control.setContentHuggingPriority(.required, for: .horizontal)
        let note = NSTextField()
        note.controlSize = .small
        note.font = NSFont.systemFont(ofSize: 11)
        note.placeholderString = "Note on part \(i + 1) (optional)"
        note.stringValue = marks.parts[i]?.note ?? ""
        note.tag = i
        note.delegate = self
        note.setContentHuggingPriority(.defaultLow, for: .horizontal)
        markControls.append(control)
        markNotes.append(note)
        showMark(i)
        let line = NSStackView(views: [control, note])
        line.orientation = .horizontal
        line.spacing = 8
        return line
    }

    private func showMark(_ i: Int) {
        let mark = marks.parts[i]
        markControls[i].setSelected(mark?.fine == true, forSegment: 0)
        markControls[i].setSelected(mark?.fine == false, forSegment: 1)
        markNotes[i].isHidden = mark == nil
    }

    @objc private func markClicked(_ sender: NSSegmentedControl) {
        let i = sender.tag
        let fine = sender.isSelected(forSegment: 0), wrong = sender.isSelected(forSegment: 1)
        if !fine && !wrong {
            marks.parts[i] = nil
        } else {
            // Both: the one just clicked is the one it wasn't.
            let now = fine && wrong ? !(marks.parts[i]?.fine ?? false) : fine
            marks.parts[i] = ProofCard.PartMark(fine: now, note: markNotes[i].stringValue)
        }
        showMark(i)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        marks.parts[field.tag]?.note = field.stringValue
    }

    private func rebuild() {
        // The checks can finish while a part's note is being typed.
        let typing = markNotes.first { $0.currentEditor() != nil }.map { ($0.tag, $0.currentEditor()?.selectedRange) }
        markControls = []
        markNotes = []
        defer {
            if let (i, selection) = typing, markNotes.indices.contains(i), !markNotes[i].isHidden {
                panel.makeFirstResponder(markNotes[i])
                if let selection { markNotes[i].currentEditor()?.selectedRange = selection }
            }
        }
        for v in list.arrangedSubviews {
            list.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let row else { return }
        func add(_ v: NSView, after spacing: CGFloat? = nil) {
            list.addArrangedSubview(v)
            v.widthAnchor.constraint(lessThanOrEqualTo: list.widthAnchor).isActive = true
            if let spacing { list.setCustomSpacing(spacing, after: v) }
        }
        let p = row.proof
        if stale {
            add(text("The agent's pane has closed. This is the last proof it sent.", color: .secondaryLabelColor))
        }
        add(text(p.summary.isEmpty ? "No proof sent." : p.summary, size: 14, weight: .semibold))
        let risk = RiskCenter.shared.summary(paneID: paneID)
        let verdict = ProofCard.verdict(checks: Self.checks(checksText(row)),
                                        risk: ProofCard.Risk(count: risk?.total ?? 0, counts: risk?.counts ?? false),
                                        tally: ProofCard.tally(p), coverage: ProofCard.coverage(p), proofSent: row.proofSent)
        add(text(verdict.text, weight: .medium, color: Self.toneColor(verdict.tone)))
        if !verdict.note.isEmpty { add(text(verdict.note, size: 11, color: .secondaryLabelColor)) }
        if !row.why.isEmpty { add(text("Shown because " + row.why + ".", size: 11, color: .secondaryLabelColor)) }
        if let risk { add(text("Risky changes: " + risk.text + (risk.more > 0 ? " (and \(risk.more) more)" : ""), size: 11,
                               color: risk.counts ? AppTheme.error : AppTheme.warning)) }

        // Read now, not from the center's cache: it may have just been set up.
        if !row.root.isEmpty, let hint = ProofCard.siteHint(changed: center?.changedFiles(paneID) ?? [],
                                                            config: Verify.proofConfig(row.root), p) {
            add(text(hint.title, weight: .medium, color: AppTheme.warning), after: 2)
            add(text(hint.text, size: 11, color: .secondaryLabelColor))
        }

        let asked = ProofCard.askedList(p)
        if !asked.isEmpty {
            add(text(p.askedFrom == "part" ? "What this worker's part asked for" : "What you asked for",
                     weight: .semibold), after: 4)
            for a in asked {
                let mark = a.state == "verified" ? "✓" : a.state == "weak" ? "~" : "✗"
                let color = a.state == "verified" ? AppTheme.success : a.state == "weak" ? AppTheme.warning : AppTheme.error
                let parts = a.parts.isEmpty ? "no part shows it" : "part " + a.parts.map { String($0 + 1) }.joined(separator: ", ")
                add(text("\(mark) \(a.asked)  (\(parts))", size: 12, color: color))
            }
        }

        let items = ProofCard.checklist(p)
        if !items.isEmpty { add(text("Parts", weight: .semibold), after: 4) }
        for (i, item) in items.enumerated() {
            let head = NSMutableAttributedString(string: "\(i + 1). \(item.asked)  ", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor])
            head.append(NSAttributedString(string: item.evidenceText, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: Self.evidenceColor(item.evidence)]))
            let headField = text("")
            headField.attributedStringValue = head
            add(headField)
            let source = item.source == "cortland" ? "Cortland ran it" : "the agent says"
            if !item.proof.isEmpty { add(text("\(item.kind) · \(source): \(item.proof)", size: 11, color: .secondaryLabelColor)) }
            if !item.run.isEmpty {
                var ran = "$ \(item.run)"
                if !item.status.isEmpty { ran += "  →  \(item.status)" }
                add(text(ran, size: 12, mono: true))
            }
            for step in item.steps { add(text("  " + step, size: 11, color: .secondaryLabelColor, mono: true)) }
            let expected = ProofCard.shownAssertions(item)
            if expected.folded > 0 {
                add(text("  ✓ \(expected.folded) expected result\(expected.folded == 1 ? "" : "s") held", size: 11, color: AppTheme.success))
            }
            for a in expected.shown {
                let color: NSColor = a.state == "held" ? AppTheme.success : a.state == "failed" ? AppTheme.error : .secondaryLabelColor
                var line = "  \(a.state == "held" ? "✓" : a.state == "failed" ? "✗" : "·") \(a.what)"
                if !a.counts && !a.why.isEmpty { line += " (doesn't count: \(a.why))" }
                add(text(line, size: 11, color: color))
            }
            if !item.error.isEmpty { add(text(item.error, size: 11, color: AppTheme.error)) }
            if !item.output.isEmpty {
                let out = text(item.output, size: 11, color: .secondaryLabelColor, mono: true)
                out.maximumNumberOfLines = 30
                add(out)
            }
            if !item.shots.isEmpty {
                let shots = NSStackView()
                shots.orientation = .horizontal
                shots.spacing = 8
                for shot in item.shots {
                    let button = NSButton(title: "", target: self, action: #selector(openShot(_:)))
                    // A remote window's are on its host.
                    if RemoteWindow.current == nil { button.image = NSImage(contentsOfFile: shot.path) }
                    button.imageScaling = .scaleProportionallyDown
                    button.bezelStyle = .shadowlessSquare
                    button.isBordered = false
                    button.toolTip = (shot.failure ? "Failed: " : "") + shot.label + "\n" + shot.path
                    button.identifier = NSUserInterfaceItemIdentifier(shot.path)
                    button.translatesAutoresizingMaskIntoConstraints = false
                    button.widthAnchor.constraint(equalToConstant: 200).isActive = true
                    button.heightAnchor.constraint(equalToConstant: 125).isActive = true
                    let label = text(shot.label, size: 10, color: shot.failure ? AppTheme.error : .secondaryLabelColor)
                    let column = NSStackView(views: [button, label])
                    column.orientation = .vertical
                    column.alignment = .leading
                    shots.addArrangedSubview(column)
                }
                add(shots)
            }
            let line = markRow(i)
            add(line)
            // Room for the field's border, which the scroll view would cut.
            line.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -4).isActive = true
            list.setCustomSpacing(12, after: list.arrangedSubviews.last ?? headField)
        }

        let files = ProofCard.rawFiles(p)
        if !files.isEmpty { add(text("Raw files", size: 11, weight: .medium, color: .secondaryLabelColor), after: 2) }
        for file in files {
            let link = LinkLabelButton(title: "", target: self, action: #selector(openRawFile(_:)))
            link.isBordered = false
            link.attributedTitle = NSAttributedString(string: file.title, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.linkColor])
            link.toolTip = file.path
            link.identifier = NSUserInterfaceItemIdentifier(file.path)
            add(link, after: 2)
        }
        updateButtons()
    }

    private func checksText(_ row: ProofInbox.Row) -> String {
        // The line ends with the checks: "Fixed RSS dates · checks passed".
        guard let dot = row.line.range(of: " · ", options: .backwards) else { return "" }
        return String(row.line[dot.upperBound...])
    }

    private func updateButtons() {
        let isKept = center?.isKept(paneID) ?? false
        mergeButton.isHidden = mergeWay == .none
        mergeButton.isEnabled = !stale && !busy
        mergeButton.toolTip = ProofCard.mergeHint(mergeWay, worker: worker, branch: branch)
        let site = !(row?.proof.site.isEmpty ?? true)
        tryButton.isEnabled = !stale && !busy && !runningAgain && site && tryState != "starting"
        tryButton.title = tryState == "running" ? "Stop" : tryState == "starting" ? "Starting…" : "Try it"
        tryButton.toolTip = site ? "Starts the site in the agent's checkout and opens it in your browser"
            : "No [proof] serve and url in .cortland/verify.toml"
        againButton.isHidden = !(row?.proof.parts.contains { $0.runs || $0.shoots } ?? false)
        againButton.isEnabled = !busy && !runningAgain && tryState.isEmpty && !(row?.root.isEmpty ?? true)
        againButton.title = runningAgain ? "Running…" : "Run again"
        sendBackButton.isEnabled = !stale && !busy
        dismissButton.isHidden = !isKept
    }

    private func say(_ message: String, error: Bool) {
        messageLabel.stringValue = message
        messageLabel.textColor = error ? AppTheme.error : .secondaryLabelColor
        messageLabel.isHidden = message.isEmpty
    }

    /// The checkout: a linked worktree, and its branch, for Merge it.
    private func lookAtCheckout() {
        guard let root = row?.root, !root.isEmpty else { return }
        let isWorker = !worker.isEmpty
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            func git(_ args: [String]) -> String {
                let r = try? ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: SandboxedGit.executable),
                                                      arguments: ["-C", root] + args)
                return (r?.stdout ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let gitDir = git(["rev-parse", "--absolute-git-dir"])
            let common = git(["rev-parse", "--path-format=absolute", "--git-common-dir"])
            var branch = git(["symbolic-ref", "--short", "-q", "HEAD"])
            let linked = !gitDir.isEmpty && !common.isEmpty && gitDir != common
            if !linked { branch = "" }
            DispatchQueue.main.async {
                guard let self else { return }
                self.branch = branch
                self.mergeWay = ProofCard.mergeWay(worker: isWorker, linkedWorktree: linked, branch: branch)
                self.updateButtons()
            }
        }
    }

    // MARK: - Actions

    @objc private func closeClicked() { panel.close() }

    @objc private func dismissClicked() {
        center?.dismissKept(paneID)
    }

    @objc private func openShot(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        if let remote = RemoteWindow.current { return say(remote.filesText, error: true) }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    /// They're removed after two weeks (ProofSite.pruneShots), so one may be gone.
    @objc private func openRawFile(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        if let remote = RemoteWindow.current { return say(remote.filesText, error: true) }
        guard FileManager.default.fileExists(atPath: path) else {
            return say("That file is gone: Cortland keeps a proof's files for two weeks.", error: true)
        }
        center?.environment.openURL(URL(fileURLWithPath: path))
    }

    private func request(_ r: [String: Any], _ reply: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        (center?.environment.request ?? { _, done in done(nil) })(r, reply)
    }

    private static func failure(_ answer: [String: Any]?) -> String? {
        guard let answer else { return "Cortland didn't answer" }
        return answer["ok"] as? Bool == true ? nil : (answer["error"] as? String ?? "It didn't work")
    }

    @objc private func mergeClicked() {
        guard let row, !stale else { return }
        let pane = paneID.uuidString.lowercased()
        let accept: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !self.worker.isEmpty else { return }
            self.busy = true
            self.updateButtons()
            self.request(["action": "task_accept", "pane_id": pane, "text": "Accepted from the proof card."]) { [weak self] answer in
                guard let self else { return }
                self.busy = false
                if let why = Self.failure(answer) { self.say(why, error: true) } else { self.say("Accepted \(self.worker).", error: false) }
                self.updateButtons()
            }
        }
        switch mergeWay {
        case .none:
            return
        case .accept:
            accept()
        case .worktree:
            let alert = NSAlert()
            alert.messageText = "Merge '\(branch)'?"
            alert.informativeText = ProofCard.mergeHint(.worktree, worker: worker, branch: branch)
            alert.addButton(withTitle: "Merge")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let root = row.root
            let branch = self.branch
            let primary = Verify.mainRepository(root)
            busy = true
            updateButtons()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var error = ""
                do {
                    _ = try WorktreeService().mergeWorktree(atPath: root, branch: branch, primaryRoot: primary)
                } catch let e {
                    error = "\(e)"
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.busy = false
                    if !error.isEmpty {
                        self.say("The merge didn't work: \(error)", error: true)
                        self.updateButtons()
                        return
                    }
                    self.say("Merged '\(branch)'.", error: false)
                    self.updateButtons()
                    accept()
                }
            }
        }
    }

    @objc private func tryClicked() {
        guard !stale else { return }
        let pane = paneID.uuidString.lowercased()
        if tryState == "running" { return stopTry() }
        tryState = "starting"
        say("Starting the site…", error: false)
        updateButtons()
        request(["action": "task_proof_try", "pane_id": pane]) { [weak self] answer in
            guard let self, self.tryState == "starting" else { return }
            if let why = Self.failure(answer) {
                self.tryState = ""
                self.say(why, error: true)
            } else if let url = (answer?["result"] as? [String: Any])?["url"] as? String, let u = URL(string: url) {
                self.tryState = "running"
                self.say("The site runs at \(url) until you stop it or close the card.", error: false)
                self.center?.environment.openURL(u)
            }
            self.updateButtons()
        }
    }

    /// New results for the proof shown (ProofCenter.ranAgain).
    func show(_ proof: Proof.Submission) {
        row?.proof = proof
        rebuild()
    }

    /// Works once the pane has closed too: for a proof that failed for a reason
    /// the agent can't fix, such as a site that couldn't start.
    @objc func againClicked() {
        guard let row, !runningAgain else { return }
        runningAgain = true
        say("Running this proof again…", error: false)
        updateButtons()
        // Not the last results: they're replaced, and can be long.
        var sent = row.proof
        for i in sent.parts.indices { sent.parts[i].ran = Proof.Ran() }
        guard let data = try? JSONEncoder().encode(JSONValue.object(Proof.toJSON(sent))),
              let proof = try? JSONSerialization.jsonObject(with: data) else { return }
        let center = self.center
        let paneID = self.paneID
        request(["action": "task_proof_again", "pane_id": paneID.uuidString.lowercased(), "root": row.root,
                 "proof": proof]) { [weak self] answer in
            var why = Self.failure(answer)
            if why == nil {
                if let o = (answer?["result"] as? [String: Any])?["proof"],
                   let data = try? JSONSerialization.data(withJSONObject: o),
                   case .object(let stored)? = try? JSONDecoder().decode(JSONValue.self, from: data) {
                    // The card may have closed meanwhile: it opens with these.
                    center?.ranAgain(paneID, Proof.stored(stored))
                } else {
                    why = "Cortland's answer made no sense"
                }
            }
            guard let self else { return }
            self.runningAgain = false
            if let why {
                self.say(why, error: true)
            } else {
                let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
                self.say("Run again at \(time), in the checkout as it is now.", error: false)
            }
            self.updateButtons()
        }
    }

    private func stopTry() {
        guard !tryState.isEmpty else { return }
        tryState = ""
        request(["action": "task_proof_try", "pane_id": paneID.uuidString.lowercased(), "stop": true]) { _ in }
        if panel.isVisible { updateButtons() }
    }

    /// `note` and `sent` were sent: cleared, unless edited since.
    func noteSent(_ note: String, _ sent: ProofCard.Marks) {
        let before = marks
        marks.forget(sent)
        if marks != before { rebuild() }
        if noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) == note { noteField.stringValue = "" }
    }

    @objc func sendBackClicked() {
        guard let row, !stale else { return }
        let note = noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let marks = self.marks
        guard !note.isEmpty || marks.parts.values.contains(where: { !$0.fine }) else {
            say("Say what to fix first, or mark a part not fine.", error: true)
            return
        }
        let text = ProofCard.sendBackText(note: note, marks: marks.parts, row.proof)
        let feedback = ProofCard.feedback(note: note, marks: marks.parts, row.proof)
        let pane = paneID.uuidString.lowercased()
        // Given to the agent as review comments are; a worker's task records it.
        let center = self.center
        let paneID = self.paneID
        let pasted = center?.environment.sendToAgent(paneID, text) ?? false
        let done: @MainActor @Sendable ([String: Any]?) -> Void = { [weak self] answer in
            // The card may have closed meanwhile, keeping the note as a draft.
            if Self.failure(answer) == nil { center?.noteSent(paneID, note, marks) }
            guard let self else { return }
            self.busy = false
            if let why = Self.failure(answer) {
                self.say(why, error: true)
            } else {
                self.say("Sent back.", error: false)
            }
            self.updateButtons()
        }
        busy = true
        updateButtons()
        if !worker.isEmpty && pasted {
            request(["action": "task_send_back", "pane_id": pane, "text": feedback], done)
        } else if pasted {
            done(["ok": true])
        } else {
            request(["action": "pane_message", "pane_id": pane, "text": text], done)
        }
    }
}

private final class ProofFlippedView: NSView {
    override var isFlipped: Bool { true }
}
