import Cocoa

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
