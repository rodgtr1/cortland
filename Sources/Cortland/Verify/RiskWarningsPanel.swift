import Cocoa
import CortlandCore

/// The risky changes an agent made (`RiskCenter`), opened from its row's
/// warning line in the Agents panel: what each is and where, Show change,
/// and Ignore (this one, this rule in this file, this rule in this project).
/// It closes once none are left. As Cortland for Linux's `RiskDialog.qml`.
@MainActor
final class RiskWarningsPanel: NSObject, NSWindowDelegate {
    let paneID: UUID
    let agentName: String
    /// Show change on one warning.
    var onShowChange: ((RiskWarning) -> Void)?
    var onClose: (() -> Void)?

    private let panel: NSPanel
    private let list = NSStackView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    /// The warnings as listed, by row, for the buttons' tags.
    private var shown: [RiskWarning] = []

    init(paneID: UUID, agentName: String) {
        self.paneID = paneID
        self.agentName = agentName
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 320),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        super.init()
        panel.title = agentName.isEmpty ? "Risky changes" : "Risky changes by \(agentName)"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.delegate = self
        build()
        NotificationCenter.default.addObserver(self, selector: #selector(warningsChanged), name: .riskWarningsChanged, object: nil)
    }

    /// Lists the warnings over `window`, and looks again for ones undone.
    func show(over window: NSWindow) {
        reload()
        guard !shown.isEmpty else { return }
        RiskCenter.shared.recheck(paneID: paneID)
        let frame = window.frame
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        panel.parent?.removeChildWindow(panel)
        onClose?()
    }

    // MARK: - Views

    private func build() {
        let content = NSView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 10
        list.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false

        errorLabel.textColor = AppTheme.error
        errorLabel.font = NSFont.systemFont(ofSize: 12)
        errorLabel.isHidden = true
        let note = NSTextField(wrappingLabelWithString:
            "Cortland only warns: nothing was blocked, and the agent wasn't told. Preferences ▸ Agents lists what you ignore.")
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        let closeButton = NSButton(title: "Close", target: self, action: #selector(closeClicked))
        closeButton.keyEquivalent = "\u{1b}"
        AppTheme.styleButton(closeButton)

        for v in [scroll, errorLabel, note, closeButton] as [NSView] {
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
            errorLabel.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            errorLabel.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            errorLabel.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            note.topAnchor.constraint(equalTo: errorLabel.bottomAnchor, constant: 8),
            note.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -12),
            closeButton.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            closeButton.centerYAnchor.constraint(equalTo: note.centerYAnchor),
            note.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
    }

    @objc private func warningsChanged() {
        reload()
        if shown.isEmpty { panel.close() }
    }

    private func reload() {
        shown = RiskCenter.shared.warnings(paneID: paneID)
        for v in list.arrangedSubviews {
            list.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        for (i, w) in shown.enumerated() {
            let row = makeRow(w, tag: i)
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    /// Show change opens a file in the checkout: not one in .git, nor one
    /// outside the repository.
    static func showsChange(_ w: RiskWarning) -> Bool {
        !w.finding.path.hasPrefix(".git/") && !w.finding.path.hasPrefix("/")
    }

    /// "src/pay.ts:14", or the path for a warning about the whole file.
    static func location(_ w: RiskWarning) -> String {
        w.finding.line > 0 ? "\(w.finding.path):\(w.finding.line)" : w.finding.path
    }

    private func makeRow(_ w: RiskWarning, tag: Int) -> NSView {
        let message = NSTextField(wrappingLabelWithString: w.finding.message)
        message.textColor = w.countsAsNeedingYou ? AppTheme.error : AppTheme.warning
        message.font = NSFont.systemFont(ofSize: 13)
        let location = NSTextField(labelWithString: Self.location(w))
        location.font = NSFont.systemFont(ofSize: 11)
        location.textColor = .secondaryLabelColor
        location.lineBreakMode = .byTruncatingMiddle
        location.toolTip = (w.root as NSString).appendingPathComponent(w.finding.path)
            + (RiskCenter.shared.fromLastTurn(paneID: paneID, w) ? "\nFound in its last turn" : "")
        let text = NSStackView(views: [message, location])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let show = NSButton(title: "Show change", target: self, action: #selector(showChangeClicked(_:)))
        AppTheme.styleButton(show)
        show.tag = tag
        show.isHidden = !Self.showsChange(w)

        let ignore = NSPopUpButton(frame: .zero, pullsDown: true)
        ignore.controlSize = .small
        ignore.font = NSFont.systemFont(ofSize: 12)
        ignore.addItem(withTitle: "Ignore")
        for (title, scope) in [("Ignore this one", RiskScope.warning), ("Ignore this rule in this file", .file),
                               ("Ignore this rule in this project", .project)] {
            ignore.addItem(withTitle: title)
            ignore.lastItem?.representedObject = scope.rawValue
            ignore.lastItem?.tag = tag
            ignore.lastItem?.target = self
            ignore.lastItem?.action = #selector(ignoreChosen(_:))
        }

        let row = NSStackView(views: [text, show, ignore])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        for b in [show, ignore] as [NSView] { b.setContentHuggingPriority(.required, for: .horizontal) }
        return row
    }

    @objc private func showChangeClicked(_ sender: NSButton) {
        guard shown.indices.contains(sender.tag) else { return }
        onShowChange?(shown[sender.tag])
    }

    @objc private func ignoreChosen(_ sender: NSMenuItem) {
        guard shown.indices.contains(sender.tag),
              let scope = (sender.representedObject as? String).flatMap(RiskScope.init(rawValue:)) else { return }
        RiskCenter.shared.ignore(paneID: paneID, fingerprint: shown[sender.tag].finding.fingerprint, scope: scope) { [weak self] error in
            self?.errorLabel.stringValue = error.map { "Couldn't ignore it: \($0)" } ?? ""
            self?.errorLabel.isHidden = error == nil
        }
    }

    @objc private func closeClicked() {
        panel.close()
    }
}

/// Lays out its subviews from the top, for a scroll view's document.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
