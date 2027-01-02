import Cocoa

class EditorViewController: NSViewController {
    private var textView: CodeTextView!
    private var scrollView: NSScrollView!
    private var clipView: EditorClipView!
    /// Padding between the text and the ruler / right edge of the pane.
    static let textInset = NSSize(width: 16, height: 8)
    private var lineNumberRuler: LineNumberRulerView!
    private var syntaxHighlighter: SyntaxHighlighter!
    private var currentURL: URL?
    /// The encoding `openFile` decoded the file with. Saves write it back the
    /// same way rather than silently transcoding a legacy file to UTF-8.
    private var fileEncoding: String.Encoding = .utf8
    /// The file's modification date as of the last read or write. A different
    /// date on disk means something else — an agent, git, another editor —
    /// changed the file under us, so writing the whole buffer would revert it.
    /// `saveFile` confirms before it does.
    private var lastKnownModificationDate: Date?
    private var activeSearchTerm: String?
    private var pendingHighlightRange: NSRange?
    private var isProgrammaticLoad = false

    // Live reload: an FSEvents stream over the file's directory (the same
    // watcher git state uses). A clean buffer follows the file; a dirty one
    // gets the bar below and keeps its edits until the user picks.
    private var fileWatcher: RepositoryWatcher?
    private var liveReloadEnabled = true
    private var changeBar: NSView!
    private var changeBarLabel: NSTextField!
    private var changeBarHeight: NSLayoutConstraint!
    /// The on-disk date the user chose "Keep Mine" against, so the bar does
    /// not come straight back for a change they already answered. The
    /// save-time overwrite check still sees that change.
    private var dismissedExternalDate: Date?

    // Crash recovery: a private copy of the unsaved edits (EditorRecovery), and
    // the bar that offers what an earlier editor of the file left behind.
    /// The open file's real path and where this editor keeps its copy. Nil when
    /// its edits aren't kept: an image, or no file.
    private var recovery: (path: String, file: URL)?
    /// Edits made since the copy was last written or discarded.
    private var hasUnkeptEdits = false
    private var recoveryTimer: Timer?
    private var offeredRecovery: EditorRecovery.Found?
    private var recoveryBar: NSView!
    private var recoveryBarLabel: NSTextField!
    private var recoveryBarHeight: NSLayoutConstraint!
    /// Test hook: how long after an edit the copy is written.
    var _recoveryDelay: TimeInterval = 2

    // Markdown read mode: the rendered view sits over the editor and the
    // buffer stays the single source of truth for both.
    private var readerView: MarkdownReaderView!
    private var opensMarkdownInReadMode = false
    private var editorFontSize: CGFloat = 13
    private(set) var isReadMode = false

    // An image file shows as the picture, fitted to the pane, with the
    // Changes pane's caption, in place of the text. Nothing is ever saved.
    private var imagePane: NSView!
    private var imageView: NSImageView!
    private var imageCaptionLabel: NSTextField!
    private(set) var isShowingImage = false

    // A restored file that can't be opened: why, in place of the text. The
    // URL is kept so the pane is saved again, but nothing can be written to it.
    private var unopenedURL: URL?
    private var failurePane: NSView!
    private var failureLabel: NSTextField!

    // Format Document: the corner control, and a guard so a second request
    // while the formatter is still running does nothing.
    private var formatButton: NSButton!
    private var isFormatting = false
    /// The "add a Prettier config" suggestion shows once per launch, not on
    /// every format of a project that has chosen to go without one.
    private static var didSuggestPrettierConfig = false
    /// Test hook: the search path the formatter is looked up on, in place of
    /// the user's shell PATH.
    var _formatterSearchPath: String?
    /// The sandbox the formatter runs in, with `[sandbox]` from the config.
    var formatterConfinement = DocumentFormatter.Confinement()

    var isModified: Bool = false {
        didSet {
            updateTitle()

            // Notify about modified state change
            NotificationCenter.default.post(
                name: .editorModifiedStateChanged,
                object: self,
                userInfo: ["isModified": isModified]
            )
        }
    }

    /// Send Selection to Agent: the agents working in a repository, and
    /// delivery of a prompt to one of them. Set by the window.
    var agentsForRepository: ((String) -> [ChangesComments.Agent])?
    var sendToAgent: ((UUID, String) -> Bool)?
    private var selectionPromptPopover: NSPopover?

    var isEditorFocused: Bool {
        return textView.window?.firstResponder === textView || readerView?.isFocused == true
    }

    override func loadView() {
        Log.debug("📝 EditorViewController loadView() called", category: "editor")
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Log.debug("📝 EditorViewController viewDidLoad() called", category: "editor")
        setupTextView()
    }

    private func setupTextView() {
        Log.debug("📝 EditorViewController setupTextView() called", category: "editor")

        // Load config
        let config = Config.load()
        let editorConfig = config.editor ?? EditorConfig()
        liveReloadEnabled = editorConfig.liveReload
        opensMarkdownInReadMode = editorConfig.markdownReadMode
        editorFontSize = CGFloat(editorConfig.fontSize)
        formatterConfinement.config = config.sandbox ?? SandboxConfig()

        changeBar = makeChangeBar()
        view.addSubview(changeBar)
        recoveryBar = makeRecoveryBar()
        view.addSubview(recoveryBar)

        let wordWrap = config.editor?.wordWrap ?? true

        scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        // The clip view has to be swapped in before the document view is set.
        clipView = EditorClipView()
        clipView.pinsDocumentToVisibleWidth = wordWrap
        scrollView.contentView = clipView
        scrollView.hasVerticalScroller = true
        // With word wrap on there is nothing to scroll sideways to, and a
        // horizontal scroller only invites the clip view to drift.
        scrollView.hasHorizontalScroller = !wordWrap
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let textContainer = NSTextContainer()
        textContainer.widthTracksTextView = true
        textContainer.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(textContainer)

        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)
        textStorage.delegate = self

        textView = CodeTextView(frame: scrollView.contentView.bounds, textContainer: textContainer)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.font = Self.editorFont(for: config.editor ?? EditorConfig())
        textView.backgroundColor = AppTheme.windowBackground
        textView.textColor = AppTheme.primaryText
        textView.insertionPointColor = AppTheme.cursor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.onSendSelectionToAgent = { [weak self] in self?.sendSelectionToAgent() }
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        // Breathing room on the sides so wrapped text doesn't slide under the
        // scroller (and isn't jammed against the line-number ruler).
        textView.textContainerInset = Self.textInset

        // Configure word wrap based on config (default to true if not set)
        textView.isVerticallyResizable = true
        if wordWrap {
            // Word wrap enabled: text wraps to view width
            textView.isHorizontallyResizable = false
            textView.textContainer?.widthTracksTextView = true
            textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        } else {
            // Word wrap disabled: allow horizontal scrolling
            textView.isHorizontallyResizable = true
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }

        scrollView.documentView = textView
        clipView.matchDocumentWidth()

        // The line-number gutter sits beside the scroll view rather than being
        // installed as its vertical ruler. On macOS 26 the scroll view no longer
        // reserves room for a ruler: it draws it over the first 50pt of the
        // clip view, hiding the start of every line.
        lineNumberRuler = LineNumberRulerView(scrollView: scrollView, orientation: .verticalRuler)
        lineNumberRuler.translatesAutoresizingMaskIntoConstraints = false
        lineNumberRuler.attach(to: textView)

        view.addSubview(lineNumberRuler)
        view.addSubview(scrollView)

        readerView = MarkdownReaderView(frame: .zero)
        readerView.translatesAutoresizingMaskIntoConstraints = false
        readerView.isHidden = true
        readerView.onEditRequested = { [weak self] in self?.setReadMode(false) }
        readerView.onOpenFile = { [weak self] url in self?.followLink(to: url) }
        view.addSubview(readerView)

        imagePane = makeImagePane()
        view.addSubview(imagePane)

        failurePane = makeFailurePane()
        view.addSubview(failurePane)

        formatButton = NSButton(title: "Format", target: self, action: #selector(formatTapped))
        formatButton.bezelStyle = .inline
        formatButton.isBordered = false
        formatButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        formatButton.toolTip = "Format Document (\(KeyboardCommand.formatDocument.displayShortcut ?? ""))"
        formatButton.translatesAutoresizingMaskIntoConstraints = false
        // A filled chip, so the label stays readable over a long first line.
        formatButton.wantsLayer = true
        formatButton.layer?.cornerRadius = 5
        formatButton.isHidden = true
        view.addSubview(formatButton)
        styleFormatButton()

        changeBarHeight = changeBar.heightAnchor.constraint(equalToConstant: 0)
        recoveryBarHeight = recoveryBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            changeBar.topAnchor.constraint(equalTo: view.topAnchor),
            changeBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            changeBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            changeBarHeight,
            recoveryBar.topAnchor.constraint(equalTo: changeBar.bottomAnchor),
            recoveryBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            recoveryBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            recoveryBarHeight,
            lineNumberRuler.topAnchor.constraint(equalTo: recoveryBar.bottomAnchor),
            lineNumberRuler.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            lineNumberRuler.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            lineNumberRuler.widthAnchor.constraint(equalToConstant: lineNumberRuler.ruleThickness),
            scrollView.topAnchor.constraint(equalTo: recoveryBar.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: lineNumberRuler.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            readerView.topAnchor.constraint(equalTo: recoveryBar.bottomAnchor),
            readerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            readerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            readerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            imagePane.topAnchor.constraint(equalTo: recoveryBar.bottomAnchor),
            imagePane.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imagePane.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            imagePane.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            failurePane.topAnchor.constraint(equalTo: recoveryBar.bottomAnchor),
            failurePane.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            failurePane.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            failurePane.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            formatButton.topAnchor.constraint(equalTo: recoveryBar.bottomAnchor, constant: 8),
            // Clear of the pane's close button, which sits in this corner.
            formatButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -38),
            formatButton.heightAnchor.constraint(equalToConstant: 22)
        ])

        // Initialize syntax highlighter
        syntaxHighlighter = SyntaxHighlighter(textView: textView)

        // Add text change notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(textDidChange),
            name: NSText.didChangeNotification,
            object: textView
        )
    }

    /// The editor font: the configured family if set and installed,
    /// otherwise the system monospaced font.
    static func editorFont(for editorConfig: EditorConfig) -> NSFont {
        let size = CGFloat(editorConfig.fontSize)
        let family = editorConfig.fontFamily.trimmingCharacters(in: .whitespaces)
        if !family.isEmpty {
            if let font = NSFont(name: family, size: size) {
                return font
            }
            Log.error("Editor font '\(family)' not found; falling back to system mono", category: "editor")
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func applyConfig(_ config: Config) {
        guard isViewLoaded else { return }

        let editorConfig = config.editor ?? EditorConfig()
        let font = Self.editorFont(for: editorConfig)
        Log.debug("applyConfig: font=\(font.fontName) size=\(editorConfig.fontSize) wrap=\(editorConfig.wordWrap)", category: "editor")
        textView.font = font
        editorFontSize = CGFloat(editorConfig.fontSize)
        formatterConfinement.config = config.sandbox ?? SandboxConfig()

        liveReloadEnabled = editorConfig.liveReload
        if liveReloadEnabled, fileWatcher == nil, let url = currentURL {
            startWatching(url)
        } else if !liveReloadEnabled {
            stopWatching()
            hideChangeBar()
        }

        opensMarkdownInReadMode = editorConfig.markdownReadMode

        textView.isHorizontallyResizable = !editorConfig.wordWrap
        textView.textContainer?.widthTracksTextView = editorConfig.wordWrap
        textView.textContainer?.containerSize = NSSize(
            width: editorConfig.wordWrap ? 0 : CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        clipView.pinsDocumentToVisibleWidth = editorConfig.wordWrap
        scrollView.hasHorizontalScroller = !editorConfig.wordWrap

        // Re-apply theme colors live (applyConfig is invoked on theme change).
        textView.backgroundColor = AppTheme.windowBackground
        textView.textColor = AppTheme.primaryText
        textView.insertionPointColor = AppTheme.cursor
        let ext = syntaxHighlighter?.fileExtension ?? ""
        syntaxHighlighter = SyntaxHighlighter(textView: textView)
        syntaxHighlighter.fileExtension = ext
        syntaxHighlighter.highlightSyntax()

        readerView.applyTheme()
        styleImagePane()
        styleFailurePane()
        styleChangeBar()
        styleRecoveryBar()
        styleFormatButton()
        if isReadMode {
            renderReader(preserveScroll: true)
        }

        refreshLayout()
    }

    /// Force the text view to regenerate glyph layout and redraw. NSTextView
    /// drops its laid-out glyphs when its enclosing view is hidden (tab switch)
    /// or when the font changes, and doesn't always regenerate them on its own —
    /// which leaves the editor looking empty. Call this when the editor becomes
    /// visible again or after a font change.
    func refreshLayout() {
        guard isViewLoaded,
              let textView = textView,
              let scrollView = scrollView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        // When word wrap is on, the container width tracks the text view width
        // but only recomputes on a resize. A font change resets the width to 0,
        // so without this every line wraps to zero width and the text vanishes
        // until the window is resized. Restore it to the visible width here,
        // using the same formula NSTextView applies when it tracks the width,
        // so a later resize doesn't change where lines wrap.
        if textContainer.widthTracksTextView {
            let visibleWidth = scrollView.contentView.bounds.width
            if visibleWidth > 0 {
                if textView.frame.width != visibleWidth {
                    textView.setFrameSize(NSSize(width: visibleWidth, height: textView.frame.height))
                }
                textContainer.containerSize = NSSize(
                    width: max(0, visibleWidth - 2 * textView.textContainerInset.width),
                    height: CGFloat.greatestFiniteMagnitude
                )
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollView.contentView.bounds.origin.y))
            }
        }

        let fullRange = NSRange(location: 0, length: (textView.string as NSString).length)
        layoutManager.invalidateLayout(forCharacterRange: fullRange, actualCharacterRange: nil)
        layoutManager.ensureLayout(for: textContainer)
        textView.needsLayout = true
        textView.needsDisplay = true
        lineNumberRuler?.needsDisplay = true
        readerView?.needsLayout = true
    }

    /// Test hook: the editor's text view, so a test can type into it and drive
    /// the real path (text view → storage delegate → highlighter) rather than
    /// simulating the pieces.
    var _textView: NSTextView? { textView }

    @objc private func textDidChange() {
        isModified = true
        editsNeedKeeping()
        // Trigger syntax highlighting after a small delay to avoid performance issues
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(updateSyntaxHighlighting), object: nil)
        perform(#selector(updateSyntaxHighlighting), with: nil, afterDelay: 0.3)
    }

    @objc private func updateSyntaxHighlighting() {
        // Only re-highlight the paragraphs that actually changed since the
        // last pass, not the whole document.
        let dirtyRange = pendingHighlightRange
        pendingHighlightRange = nil
        syntaxHighlighter.highlightSyntax(in: dirtyRange)
        applySearchHighlights(in: dirtyRange)
    }

    func openFile(_ url: URL, showsFailureInPane: Bool = false) {
        func fail(_ message: String) {
            if showsFailureInPane { showFailure(message, for: url) } else { showError(message) }
        }
        Log.debug("📝 EditorViewController openFile() called with: \(url.path)", category: "editor")
        // An image shows as the picture, at any size. SVG is text to edit.
        if url.pathExtension.lowercased() != "svg", let image = ImagePreview.load(path: url.path) {
            showImage(image, at: url)
            return
        }

        // Check file size limit
        if Limits.isFileTooLarge(path: url.path) {
            fail("File is too large to open (max \(Limits.maxFileSize / 1024 / 1024)MB)")
            return
        }

        // Check if binary file
        if Limits.isBinaryFile(path: url.path) {
            fail("Cannot open binary file")
            return
        }

        do {
            let (content, encoding) = try Self.read(contentsOf: url)
            releaseRecovery()
            isProgrammaticLoad = true
            textView.string = content
            isProgrammaticLoad = false
            textView.undoManager?.removeAllActions()
            pendingHighlightRange = nil
            currentURL = url
            fileEncoding = encoding
            lastKnownModificationDate = Self.modificationDate(of: url)
            dismissedExternalDate = nil
            hideChangeBar()
            isModified = false
            updateTitle()
            isShowingImage = false
            imagePane.isHidden = true

            // Pick the line-comment style for ⌘/ based on the file type.
            textView.commentPrefix = CodeTextView.commentPrefix(forExtension: url.pathExtension.lowercased())

            // Update syntax highlighter with file extension
            if let highlighter = syntaxHighlighter {
                highlighter.fileExtension = url.pathExtension.lowercased()
                highlighter.highlightSyntax()
                applySearchHighlights()
            }

            // Markdown opens for reading only when config asks for it;
            // otherwise it lands in the editor and ⇧⌘M renders it.
            setReadMode(opensMarkdownInReadMode, preserveScroll: false)
            startWatching(url)
            claimRecovery(for: url)
        } catch {
            Log.error("Failed to open \(url.path): \(error.localizedDescription)", category: "editor")
            fail("Failed to open file: \(error.localizedDescription)")
        }
    }

    private func makeFailurePane() -> NSView {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pane.wantsLayer = true
        pane.isHidden = true

        failureLabel = NSTextField(wrappingLabelWithString: "")
        failureLabel.font = NSFont.systemFont(ofSize: 13)
        failureLabel.alignment = .center
        failureLabel.translatesAutoresizingMaskIntoConstraints = false
        failureLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pane.addSubview(failureLabel)
        NSLayoutConstraint.activate([
            failureLabel.centerXAnchor.constraint(equalTo: pane.centerXAnchor),
            failureLabel.centerYAnchor.constraint(equalTo: pane.centerYAnchor),
            failureLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            failureLabel.leadingAnchor.constraint(greaterThanOrEqualTo: pane.leadingAnchor, constant: 20)
        ])
        styleFailurePane(pane)
        return pane
    }

    private func styleFailurePane(_ pane: NSView? = nil) {
        (pane ?? failurePane)?.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        failureLabel?.textColor = AppTheme.mutedText
    }

    private func showFailure(_ message: String, for url: URL) {
        unopenedURL = url
        let exists = FileManager.default.fileExists(atPath: url.path)
        failureLabel.stringValue = exists ? "\(message)\n\(url.path)" : "This file no longer exists:\n\(url.path)"
        failurePane.isHidden = false
        textView.isEditable = false
        scrollView.isHidden = true
        lineNumberRuler.isHidden = true
    }

    /// Test hook: why the file couldn't be opened, when the pane says so.
    var _failureText: String? { failurePane.isHidden ? nil : failureLabel.stringValue }

    @discardableResult
    func saveFile() -> Bool {
        guard !isShowingImage, unopenedURL == nil else { return false }
        guard let url = currentURL else {
            return saveAsFile()
        }

        guard confirmExternalChange(at: url),
              let encoding = resolvedWriteEncoding() else {
            return false
        }
        return write(to: url, encoding: encoding)
    }

    @discardableResult
    func saveAsFile() -> Bool {
        guard !isShowingImage, unopenedURL == nil else { return false }
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.plainText]
        savePanel.canCreateDirectories = true

        if let url = currentURL {
            savePanel.directoryURL = url.deletingLastPathComponent()
            savePanel.nameFieldStringValue = url.lastPathComponent
        }

        // The panel confirms an overwrite itself, so there's no external-change
        // check here: the user picked this destination just now.
        guard savePanel.runModal() == .OK,
              let url = savePanel.url,
              let encoding = resolvedWriteEncoding(),
              write(to: url, encoding: encoding) else {
            return false
        }

        currentURL = url
        updateTitle()
        releaseRecovery()
        claimRecovery(for: url)
        return true
    }

    /// Writes the buffer to `url` and records the modification date it lands
    /// with, so the next save's external-change check compares against what we
    /// just wrote rather than what we opened.
    private func write(to url: URL, encoding: String.Encoding) -> Bool {
        do {
            try Self.write(textView.string, to: url, encoding: encoding)
            fileEncoding = encoding
            lastKnownModificationDate = Self.modificationDate(of: url)
            dismissedExternalDate = nil
            hideChangeBar()
            isModified = false
            removeRecovery()
            return true
        } catch {
            Log.error("Failed to save \(url.path): \(error.localizedDescription)", category: "editor")
            showError("Failed to save file: \(error.localizedDescription)")
            return false
        }
    }

    /// Guards a save against clobbering an edit made behind our back — an agent
    /// rewriting the file we have open is routine here, and the whole-buffer
    /// write would silently revert it. Returns false to abort the save.
    private func confirmExternalChange(at url: URL) -> Bool {
        guard Self.fileChangedExternally(recorded: lastKnownModificationDate,
                                         current: Self.modificationDate(of: url)) else { return true }

        let alert = NSAlert()
        alert.messageText = "\(url.lastPathComponent) changed on disk"
        alert.informativeText = "Something else modified this file after you opened it. "
            + "Saving replaces those changes with what's in the editor. "
            + "Cancel to keep them, then reopen the file to see them."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Overwrite")
        alert.addButton(withTitle: "Cancel")
        return _answerExternalChange(alert) == .alertFirstButtonReturn
    }

    /// Test hook: answers the alert above without showing it.
    var _answerExternalChange: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }

    /// The encoding this save should use: the one the file was opened with,
    /// unless the buffer has since grown characters it can't represent (an emoji
    /// typed into a Latin-1 file), in which case the user is asked before the
    /// file is converted to UTF-8. Nil when they cancel.
    private func resolvedWriteEncoding() -> String.Encoding? {
        let encoding = Self.encodingForWrite(text: textView.string, fileEncoding: fileEncoding)
        guard encoding != fileEncoding else { return encoding }

        let alert = NSAlert()
        alert.messageText = "Save \(fileName) as UTF-8?"
        alert.informativeText = "This file was opened as \(String.localizedName(of: fileEncoding)), "
            + "and some of the text in it can't be written in that encoding. "
            + "Saving converts the file to UTF-8."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save as UTF-8")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .utf8 : nil
    }

    /// Reads `url`, reporting the encoding it decoded with so a later save can
    /// write the file back the way it was found. Falls back to a lossless 8-bit
    /// read for legacy files Cocoa can't sniff, rather than failing the open.
    static func read(contentsOf url: URL) throws -> (text: String, encoding: String.Encoding) {
        var used = String.Encoding.utf8
        if let text = try? String(contentsOf: url, usedEncoding: &used) {
            return (text, used)
        }

        let data = try Data(contentsOf: url)
        if let text = String(data: data, encoding: .utf8) {
            return (text, .utf8)
        }
        guard let text = String(data: data, encoding: .isoLatin1) else {
            throw CocoaError(.fileReadUnknownStringEncoding)
        }
        return (text, .isoLatin1)
    }

    /// Writes `text` to `url`, resolving a symlink to its target first (the same
    /// helper config saves use). An atomic write is a temp file plus a rename,
    /// which would otherwise replace the link with a regular file and leave the
    /// real file — the one in the dotfiles repo, or wherever it's stowed from —
    /// holding stale content.
    static func write(_ text: String, to url: URL, encoding: String.Encoding) throws {
        try text.write(to: Config.resolvingSymlinkForWrite(url), atomically: true, encoding: encoding)
    }

    /// The encoding a save should use for `text`: the file's own, unless it can
    /// no longer represent what's in the buffer — then UTF-8.
    static func encodingForWrite(text: String, fileEncoding: String.Encoding) -> String.Encoding {
        text.canBeConverted(to: fileEncoding) ? fileEncoding : .utf8
    }

    /// Whether the file moved out from under us since `recorded` was taken. A
    /// missing date on either side means there's nothing to compare (never
    /// tracked, or the file is gone and the save recreates it).
    static func fileChangedExternally(recorded: Date?, current: Date?) -> Bool {
        guard let recorded = recorded, let current = current else { return false }
        // Modification dates round-trip through a Double, so compare with a hair
        // of tolerance rather than exactly.
        return abs(current.timeIntervalSince(recorded)) > 0.001
    }

    /// The modification date of the file `url` really points at — symlinks
    /// resolved, since that's where a save lands.
    static func modificationDate(of url: URL) -> Date? {
        let path = url.resolvingSymlinksInPath().path
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return attributes?[.modificationDate] as? Date
    }

    private func updateTitle() {
        let filename = currentURL?.lastPathComponent ?? "Untitled"
        let prefix = isModified ? "● " : ""
        view.window?.title = "\(prefix)\(filename) - Cortland"
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Error"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    var fileName: String {
        return (currentURL ?? unopenedURL)?.lastPathComponent ?? "Untitled"
    }

    var filePath: String? {
        return currentURL?.path
    }

    /// The file the session reopens this pane on, even one that couldn't be opened.
    var sessionPath: String? {
        return (currentURL ?? unopenedURL)?.path
    }

    func navigateToLine(_ line: Int) {
        // A line number is an editor concept; a search hit or quick-open
        // target lands in the editor even if the file opened for reading.
        if isReadMode {
            setReadMode(false)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  let textView = self.textView else { return }

            guard line > 0 else { return }

            // Walk lines in UTF-16 units so the offset matches what NSTextView
            // consumes; String.count (grapheme clusters) drifts on emoji/CJK and
            // would land the caret on the wrong line.
            let content = textView.string as NSString
            var location = 0
            var currentLine = 1
            while currentLine < line && location < content.length {
                let lineRange = content.lineRange(for: NSRange(location: location, length: 0))
                location = NSMaxRange(lineRange)
                currentLine += 1
            }
            // The walk can run off the end and still satisfy currentLine ==
            // line: on a file without a trailing newline, line lastLine+1
            // "exists" as location == length. A real line starts where
            // lineRange says it does — for a phantom line past the end,
            // lineRange snaps back to the start of the actual last line.
            guard currentLine == line,
                  content.lineRange(for: NSRange(location: location, length: 0)).location == location
            else { return }

            // Set the selection to the beginning of the target line
            let range = NSRange(location: location, length: 0)
            textView.setSelectedRange(range)

            // Scroll to make the line visible
            textView.scrollRangeToVisible(range)

            // Focus the text view
            textView.window?.makeFirstResponder(textView)
        }
    }

    func highlightOccurrences(of searchTerm: String) {
        activeSearchTerm = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        applySearchHighlights()
    }

    private func applySearchHighlights(in dirtyRange: NSRange? = nil) {
        guard let textView,
              let textStorage = textView.textStorage else { return }

        let content = textView.string as NSString
        let fullRange = NSRange(location: 0, length: content.length)
        let scanRange: NSRange
        if let dirtyRange = dirtyRange {
            scanRange = content.paragraphRange(for: NSIntersectionRange(dirtyRange, fullRange))
        } else {
            scanRange = fullRange
        }
        textStorage.removeAttribute(.backgroundColor, range: scanRange)

        guard let searchTerm = activeSearchTerm,
              !searchTerm.isEmpty else { return }

        var searchRange = scanRange
        let highlightColor = AppTheme.warning.withAlphaComponent(0.35)

        while searchRange.length > 0 {
            let foundRange = content.range(
                of: searchTerm,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchRange
            )

            guard foundRange.location != NSNotFound else { break }

            textStorage.addAttribute(.backgroundColor, value: highlightColor, range: foundRange)

            let nextLocation = foundRange.location + max(foundRange.length, 1)
            guard nextLocation < NSMaxRange(scanRange) else { break }
            searchRange = NSRange(location: nextLocation, length: NSMaxRange(scanRange) - nextLocation)
        }
    }

    func focusEditor() {
        if isReadMode {
            readerView.focus()
        } else {
            textView.window?.makeFirstResponder(textView)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Markdown read mode

    /// Whether this file can be shown rendered: a Markdown file.
    var canUseReadMode: Bool {
        guard let url = currentURL else { return false }
        return MarkdownRenderer.isMarkdown(extension: url.pathExtension)
    }

    /// ⇧⌘M. No-op for files that cannot render, so the shortcut never
    /// hides a source file behind an empty reader.
    func toggleReadMode() {
        guard canUseReadMode else { return }
        setReadMode(!isReadMode)
    }

    /// Switches between the reader and the editor. The buffer is always what
    /// the reader renders, so unsaved edits show up when switching to read.
    func setReadMode(_ on: Bool, preserveScroll: Bool = true) {
        let wasReadMode = isReadMode
        isReadMode = on && canUseReadMode
        if isReadMode {
            renderReader(preserveScroll: preserveScroll && wasReadMode)
        }
        readerView.isHidden = !isReadMode
        scrollView.isHidden = isReadMode
        lineNumberRuler.isHidden = isReadMode
        formatButton.isHidden = !canFormatDocument
        if view.window != nil, wasReadMode != isReadMode || !isReadMode {
            focusEditor()
        }
        if !isReadMode {
            refreshLayout()
        }
    }

    private func renderReader(preserveScroll: Bool) {
        let codeFont = textView.font ?? NSFont.monospacedSystemFont(ofSize: editorFontSize, weight: .regular)
        let style = MarkdownRenderer.Style.current(bodySize: editorFontSize + 2, codeFont: codeFont)
        let rendered = MarkdownRenderer.render(
            textView.string,
            baseURL: currentURL?.deletingLastPathComponent(),
            style: style
        )
        readerView.setContent(rendered, preserveScroll: preserveScroll)
    }

    /// A link in the reader that points at a local file: open it in this
    /// pane, like following a link in a wiki. Not while the buffer holds
    /// unsaved edits, since opening replaces the buffer.
    private func followLink(to url: URL) {
        guard !isModified else {
            NSSound.beep()
            return
        }
        openFile(url)
        NotificationCenter.default.post(name: .editorFileChanged, object: self)
    }

    /// Test hook: the rendered reader text (nil while in the editor).
    var _readerText: NSAttributedString? { isReadMode ? readerView._renderedText : nil }

    // MARK: - Format Document

    /// Whether Format Document applies: a file type with a known formatter,
    /// shown in the editor rather than the Markdown reader.
    var canFormatDocument: Bool {
        guard !isReadMode, let url = currentURL else { return false }
        return !DocumentFormatter.tools(forExtension: url.pathExtension.lowercased()).isEmpty
    }

    /// ⇧⌥F, the Format control, or the palette. Pipes the buffer through the
    /// project's formatter off the main thread and applies the result as one
    /// undoable edit. The file is not saved.
    func formatDocument() {
        guard canFormatDocument, !isFormatting, let url = currentURL else { return }
        let original = textView.string
        let searchPath = _formatterSearchPath, confinement = formatterConfinement
        isFormatting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let path = searchPath ?? DocumentFormatter.shellSearchPath
            let outcome = DocumentFormatter.format(original, fileURL: url, searchPath: path, confinement: confinement)
            var configMissing = false
            if case .formatted = outcome {
                configMissing = DocumentFormatter.prettierConfigMissing(for: url, searchPath: path, confinement: confinement)
            }
            DispatchQueue.main.async { [weak self] in
                self?.finishFormatting(outcome, original: original, url: url)
                if configMissing {
                    self?.suggestPrettierConfig()
                }
            }
        }
    }

    private func finishFormatting(_ outcome: DocumentFormatter.Outcome, original: String, url: URL) {
        isFormatting = false
        switch outcome {
        case .noFormatter(let tools):
            showError("No formatter found for .\(url.pathExtension) files. "
                + "Install \(tools.joined(separator: " or ")) in the project or on your PATH.")
        case .failed(let message):
            showError("Formatting failed:\n\(message)")
        case .formatted(let formatted):
            // The result describes the text that was sent. If the buffer moved
            // on while the formatter ran (typing, a live reload, another
            // file), applying it would discard those changes.
            guard currentURL == url, textView.string == original, formatted != original else { return }

            let edit = DocumentFormatter.minimalEdit(from: original, to: formatted)
            let caret = textView.selectedRange().location
            guard textView.shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
            textView.textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
            textView.didChangeText()

            // Keep the caret on the text it was on: untouched before the edit,
            // shifted with the text after it, clamped inside it.
            let replacementLength = (edit.replacement as NSString).length
            let newCaret: Int
            if caret <= edit.range.location {
                newCaret = caret
            } else if caret >= NSMaxRange(edit.range) {
                newCaret = caret + replacementLength - edit.range.length
            } else {
                newCaret = edit.range.location + min(caret - edit.range.location, replacementLength)
            }
            textView.setSelectedRange(NSRange(location: newCaret, length: 0))
        }
    }

    /// Prettier ran with no config file anywhere above the file, so the result
    /// is its built-in style rather than anything the user chose. Say so, and
    /// say where a config goes.
    private func suggestPrettierConfig() {
        guard !Self.didSuggestPrettierConfig else { return }
        Self.didSuggestPrettierConfig = true

        let alert = NSAlert()
        alert.messageText = "No Prettier config found"
        alert.informativeText = "\(fileName) was formatted with Prettier's built-in defaults. "
            + "To set your own style, add a .prettierrc file to the project root, "
            + "or to your home folder to cover every project that has none."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @objc private func formatTapped() {
        formatDocument()
    }

    private func styleFormatButton() {
        formatButton?.contentTintColor = AppTheme.mutedText
        formatButton?.layer?.backgroundColor = AppTheme.windowBackground.withAlphaComponent(0.9).cgColor
    }

    // MARK: - Send Selection to Agent

    /// Whether Send Selection to Agent applies: a file shown in the editor
    /// rather than the Markdown reader.
    var canSendSelectionToAgent: Bool {
        currentURL != nil && EditorSelectionPrompt.applies(isEditorPane: true, isReadMode: isReadMode)
    }

    /// ⌘L, the context menu, or the palette. Resolves the file's repository
    /// off the main thread, then asks for an instruction in a popover at the
    /// selection.
    func sendSelectionToAgent() {
        guard canSendSelectionToAgent, let url = currentURL else { return }
        let text = textView.string
        let selection = textView.selectedRange()
        let lines = EditorSelectionPrompt.lineRange(in: text, selection: selection)
        let quoted = EditorSelectionPrompt.lines(in: text, range: lines)
        let isDirty = isModified
        let directory = url.deletingLastPathComponent().path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let root = GitService().repositoryRoot(from: directory)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentURL == url, self.canSendSelectionToAgent else { return }
                self.showSelectionPrompt(
                    reference: EditorSelectionPrompt.reference(filePath: url.path, repositoryRoot: root, lines: lines),
                    quoted: quoted,
                    isDirty: isDirty,
                    repositoryRoot: root,
                    selection: selection
                )
            }
        }
    }

    private func showSelectionPrompt(reference: String, quoted: [String], isDirty: Bool, repositoryRoot: String?, selection: NSRange) {
        selectionPromptPopover?.close()
        let length = (textView.string as NSString).length
        let location = min(selection.location, length)
        let anchorRange = NSRange(location: location, length: min(selection.length, length - location))
        guard let anchor = selectionAnchorRect(anchorRange) else { return }

        let agentsForRepository = self.agentsForRepository
        let editor = EditorSelectionPromptEditor(reference: reference, agents: {
            guard let repositoryRoot else { return [] }
            return agentsForRepository?(repositoryRoot) ?? []
        })
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = editor
        editor.onCancel = { [weak self, weak popover] in
            popover?.close()
            self?.restoreFocus(selection: selection)
        }
        editor.onDeliver = { [weak self, weak popover] agent, instruction in
            let message = EditorSelectionPrompt.message(instruction: instruction, reference: reference, lines: quoted, isDirty: isDirty)
            if let agent {
                guard self?.sendToAgent?(agent.id, message) == true else { return false }
            } else {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(message, forType: .string)
            }
            popover?.close()
            self?.restoreFocus(selection: selection)
            return true
        }
        selectionPromptPopover = popover
        popover.show(relativeTo: anchor, of: textView, preferredEdge: .maxY)
    }

    private func restoreFocus(selection: NSRange) {
        let length = (textView.string as NSString).length
        let location = min(selection.location, length)
        textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        textView.window?.makeFirstResponder(textView)
    }

    /// The selected lines' rect in the text view, clipped to what is on
    /// screen so the popover sits next to the code.
    private func selectionAnchorRect(_ selection: NSRange) -> NSRect? {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return nil }
        let lines = (textView.string as NSString).lineRange(for: selection)
        let glyphs = layoutManager.glyphRange(forCharacterRange: lines, actualCharacterRange: nil)
        var rect = glyphs.length > 0
            ? layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
            : layoutManager.extraLineFragmentRect
        if rect.isEmpty, layoutManager.numberOfGlyphs > 0 {
            let glyph = min(glyphs.location, layoutManager.numberOfGlyphs - 1)
            rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        let origin = textView.textContainerOrigin
        rect = rect.offsetBy(dx: origin.x, dy: origin.y)
        rect.size.width = max(rect.width, 1)
        rect.size.height = max(rect.height, 1)
        var visible = rect.intersection(textView.visibleRect)
        if visible.isEmpty {
            textView.scrollRangeToVisible(selection)
            visible = rect.intersection(textView.visibleRect)
        }
        return visible.isEmpty ? rect : visible
    }

    // MARK: - Live reload

    private func makeImagePane() -> NSView {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pane.wantsLayer = true
        pane.isHidden = true

        imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyDown
        imageView.imageAlignment = .alignCenter
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        pane.addSubview(imageView)

        imageCaptionLabel = NSTextField(labelWithString: "")
        imageCaptionLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        imageCaptionLabel.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(imageCaptionLabel)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: pane.topAnchor, constant: 16),
            imageView.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 16),
            imageView.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -16),
            imageCaptionLabel.topAnchor.constraint(equalTo: imageView.bottomAnchor, constant: 8),
            imageCaptionLabel.centerXAnchor.constraint(equalTo: pane.centerXAnchor),
            imageCaptionLabel.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -12)
        ])
        styleImagePane(pane)
        return pane
    }

    private func styleImagePane(_ pane: NSView? = nil) {
        (pane ?? imagePane)?.layer?.backgroundColor = AppTheme.windowBackground.cgColor
        imageCaptionLabel?.textColor = AppTheme.mutedText
    }

    /// Shows `image` (the file at `url`) in place of the text: centered,
    /// shrunk to fit, captioned. The buffer is emptied and never saved; the
    /// watcher refreshes the picture when the file is rewritten.
    private func showImage(_ image: NSImage, at url: URL) {
        releaseRecovery()
        isProgrammaticLoad = true
        textView.string = ""
        isProgrammaticLoad = false
        textView.undoManager?.removeAllActions()
        pendingHighlightRange = nil
        currentURL = url
        lastKnownModificationDate = Self.modificationDate(of: url)
        dismissedExternalDate = nil
        hideChangeBar()
        isModified = false
        updateTitle()
        syntaxHighlighter?.fileExtension = url.pathExtension.lowercased()

        isShowingImage = true
        imageView.image = image
        imageCaptionLabel.stringValue = ImagePreview.caption(path: url.path, image: image)
        setReadMode(false, preserveScroll: false)
        scrollView.isHidden = true
        lineNumberRuler.isHidden = true
        formatButton.isHidden = true
        imagePane.isHidden = false
        startWatching(url)
    }

    /// Test hooks: the picture shown and its caption, nil when showing text.
    var _imageCaption: String? { isShowingImage ? imageCaptionLabel.stringValue : nil }
    var _image: NSImage? { isShowingImage ? imageView.image : nil }

    private func startWatching(_ url: URL) {
        stopWatching()
        guard liveReloadEnabled else { return }
        let directory = url.resolvingSymlinksInPath().deletingLastPathComponent().path
        let watcher = RepositoryWatcher(debounce: 0.15, latency: 0.2)
        watcher.onChange = { [weak self] in self?.checkForExternalChange() }
        watcher.start(root: directory)
        fileWatcher = watcher
    }

    private func stopWatching() {
        fileWatcher?.stop()
        fileWatcher = nil
    }

    /// The watcher fired for something in the file's directory. Only our
    /// file's modification date decides whether anything happens, so an
    /// agent writing sibling files costs one stat each burst.
    private func checkForExternalChange() {
        guard let url = currentURL else { return }
        let current = Self.modificationDate(of: url)
        guard Self.fileChangedExternally(recorded: lastKnownModificationDate, current: current) else { return }

        if isModified {
            if let current, let dismissed = dismissedExternalDate,
               !Self.fileChangedExternally(recorded: dismissed, current: current) {
                return
            }
            showChangeBar()
        } else {
            reloadFromDisk()
        }
    }

    /// Replaces the buffer with the file as it is now, keeping the caret and
    /// scroll position (or the bottom, if that is where the user was, so an
    /// appended note keeps scrolling with them). Unsaved edits are gone: the
    /// callers are the clean-buffer path and the explicit Reload button.
    func reloadFromDisk() {
        guard let url = currentURL else { return }
        if isShowingImage {
            // Rewritten on disk: the new picture. One that no longer decodes keeps the last.
            if let image = ImagePreview.load(path: url.path) { showImage(image, at: url) }
            return
        }
        do {
            let (content, encoding) = try Self.read(contentsOf: url)
            let selection = textView.selectedRange()
            let clip = scrollView.contentView
            let previousOrigin = clip.bounds.origin
            let wasAtBottom = textView.frame.height - clip.bounds.maxY < 4

            isProgrammaticLoad = true
            textView.string = content
            isProgrammaticLoad = false
            textView.undoManager?.removeAllActions()
            pendingHighlightRange = nil
            fileEncoding = encoding
            lastKnownModificationDate = Self.modificationDate(of: url)
            dismissedExternalDate = nil
            hideChangeBar()
            isModified = false

            syntaxHighlighter?.highlightSyntax()
            applySearchHighlights()

            let length = (textView.string as NSString).length
            let location = min(selection.location, length)
            textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
            if let layoutManager = textView.layoutManager, let container = textView.textContainer {
                layoutManager.ensureLayout(for: container)
            }
            if wasAtBottom {
                textView.scrollToEndOfDocument(nil)
            } else {
                let maxY = max(0, textView.frame.height - clip.bounds.height)
                clip.scroll(to: NSPoint(x: previousOrigin.x, y: min(previousOrigin.y, maxY)))
                scrollView.reflectScrolledClipView(clip)
            }

            if isReadMode {
                renderReader(preserveScroll: true)
            }
            removeRecovery()
            findRecovery()
        } catch {
            Log.error("Failed to reload \(url.path): \(error.localizedDescription)", category: "editor")
        }
    }

    /// Test hook: whether the "changed on disk" bar is up.
    var isShowingExternalChangeBar: Bool { changeBarHeight.constant > 0 }

    private func makeChangeBar() -> NSView {
        changeBarLabel = NSTextField(labelWithString: "")
        return makeBar(
            label: changeBarLabel,
            first: NSButton(title: "Reload", target: self, action: #selector(reloadTapped)),
            second: NSButton(title: "Keep Mine", target: self, action: #selector(keepTapped))
        )
    }

    /// A bar across the top of the editor: a question and its two answers.
    private func makeBar(label: NSTextField, first: NSButton, second: NSButton) -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.isHidden = true

        label.font = NSFont.systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false

        for button in [first, second] {
            AppTheme.styleButton(button)
            button.translatesAutoresizingMaskIntoConstraints = false
        }
        first.keyEquivalent = ""

        bar.addSubview(label)
        bar.addSubview(first)
        bar.addSubview(second)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: first.leadingAnchor, constant: -12),
            second.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            second.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            first.trailingAnchor.constraint(equalTo: second.leadingAnchor, constant: -6),
            first.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])
        return bar
    }

    private func styleChangeBar() {
        changeBar?.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        changeBarLabel?.textColor = AppTheme.primaryText
    }

    private func showChangeBar() {
        styleChangeBar()
        changeBarLabel.stringValue = "\(fileName) changed on disk. Reload it, or keep your unsaved edits?"
        changeBar.isHidden = false
        changeBarHeight.constant = 32
        view.needsLayout = true
    }

    private func hideChangeBar() {
        guard let changeBar, !changeBar.isHidden else { return }
        changeBar.isHidden = true
        changeBarHeight.constant = 0
        view.needsLayout = true
    }

    @objc private func reloadTapped() {
        reloadFromDisk()
    }

    @objc private func keepTapped() {
        if let url = currentURL {
            dismissedExternalDate = Self.modificationDate(of: url)
        }
        hideChangeBar()
    }

    // MARK: - Crash recovery

    /// Keeps this file's edits from now on, and offers those left behind.
    private func claimRecovery(for url: URL) {
        recovery = EditorRecovery.realPath(of: url).map { ($0, EditorRecovery.claim($0)) }
        findRecovery()
    }

    /// Not restarted by each edit, so steady typing is written as it goes.
    private func editsNeedKeeping() {
        guard recovery != nil else { return }
        hasUnkeptEdits = true
        guard recoveryTimer == nil else { return }
        let timer = Timer(timeInterval: _recoveryDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeRecovery() }
        }
        // Under an alert or a menu too.
        RunLoop.main.add(timer, forMode: .common)
        recoveryTimer = timer
    }

    private func settleRecovery() {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        hasUnkeptEdits = false
    }

    private func recoveryCopy(of path: String) -> EditorRecovery.Copy {
        EditorRecovery.Copy(path: path, base: lastKnownModificationDate, savedAt: Date(), text: textView.string)
    }

    private func writeRecovery() {
        if let recovery, hasUnkeptEdits {
            EditorRecovery.write(recoveryCopy(of: recovery.path), to: recovery.file)
        }
        settleRecovery()
    }

    private func removeRecovery() {
        settleRecovery()
        if let recovery { EditorRecovery.remove(recovery.file) }
    }

    /// This editor is done with its file. Unsaved edits that nobody discarded
    /// stay on disk, for the next editor of it to offer.
    private func releaseRecovery() {
        writeRecovery()
        if let recovery { EditorRecovery.release(recovery.file) }
        recovery = nil
        offerRecovery(nil)
    }

    /// The pane is closing.
    func shutdown() {
        releaseRecovery()
    }

    /// Cortland is quitting: writes the last edits and waits for them.
    func keepUnsavedEdits() {
        writeRecovery()
        EditorRecovery.flush()
    }

    /// The person is closing the editor without saving: its edits aren't kept,
    /// unless the close is cancelled and more are made.
    func discardUnsavedEdits() {
        removeRecovery()
    }

    /// Offers the newest edits left for this file. Those the file has by now
    /// are of no use, and go.
    private func findRecovery() {
        guard let recovery, FileManager.default.isWritableFile(atPath: recovery.path) else { return offerRecovery(nil) }
        for found in EditorRecovery.orphans(of: recovery.path) {
            if isModified || !bufferMatches(found.copy.text) { return offerRecovery(found) }
            EditorRecovery.remove(found.file)
        }
        offerRecovery(nil)
    }

    /// Unit for unit: Swift's == takes differently composed accents for the same.
    private func bufferMatches(_ text: String) -> Bool {
        (textView.string as NSString).isEqual(to: text)
    }

    private func offerRecovery(_ found: EditorRecovery.Found?) {
        offeredRecovery = found
        if let found {
            styleRecoveryBar()
            let date = DateFormatter.localizedString(from: found.copy.savedAt, dateStyle: .short, timeStyle: .short)
            recoveryBarLabel.stringValue = "Recover unsaved edits from \(date)?"
        }
        recoveryBar.isHidden = found == nil
        recoveryBarHeight.constant = found == nil ? 0 : 32
        view.needsLayout = true
    }

    private func makeRecoveryBar() -> NSView {
        recoveryBarLabel = NSTextField(labelWithString: "")
        let recover = NSButton(title: "Recover", target: self, action: #selector(recoverTapped))
        recover.toolTip = "Put them in the editor, unsaved"
        let discard = NSButton(title: "Discard", target: self, action: #selector(discardRecoveryTapped))
        discard.toolTip = "Delete them and keep the file as it is"
        return makeBar(label: recoveryBarLabel, first: recover, second: discard)
    }

    private func styleRecoveryBar() {
        recoveryBar?.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        recoveryBarLabel?.textColor = AppTheme.primaryText
    }

    /// Test hook: the bar's question, nil when it isn't up.
    var _recoveryQuestion: String? { recoveryBar.isHidden ? nil : recoveryBarLabel.stringValue }

    /// Puts the edits found in the buffer, unsaved, as one undo step. When the
    /// file has changed since they were made, that counts as a change on disk.
    @objc func recoverTapped() {
        guard let found = offeredRecovery, let recovery else { return }
        if !bufferMatches(found.copy.text) {
            let edit = DocumentFormatter.minimalEdit(from: textView.string, to: found.copy.text)
            textView.breakUndoCoalescing()
            guard textView.shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
            textView.textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
            textView.didChangeText()
            textView.breakUndoCoalescing()
        }
        offerRecovery(nil)

        if isModified {
            let changed = Self.fileChangedExternally(recorded: found.copy.base, current: lastKnownModificationDate)
            if changed {
                lastKnownModificationDate = found.copy.base
                dismissedExternalDate = nil
            }
            // The one found goes only once this editor's own has the same text.
            if EditorRecovery.writeNow(recoveryCopy(of: recovery.path), to: recovery.file) {
                settleRecovery()
                EditorRecovery.remove(found.file)
            }
            if changed, liveReloadEnabled { showChangeBar() }
        } else {
            EditorRecovery.remove(found.file) // saved since, by hand
        }
        if isReadMode { renderReader(preserveScroll: true) }
    }

    @objc func discardRecoveryTapped() {
        guard let found = offeredRecovery else { return }
        EditorRecovery.remove(found.file)
        findRecovery() // an older one
    }
}

extension EditorViewController: NSTextStorageDelegate {
    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters), !isProgrammaticLoad else { return }
        // The highlighter needs the shape of the edit, not just the range it
        // dirtied: that is what lets tree-sitter reuse its tree and report which
        // regions further down the file the edit re-parsed.
        syntaxHighlighter?.noteEdit(editedRange: editedRange, changeInLength: delta)
        if let pending = pendingHighlightRange {
            pendingHighlightRange = NSUnionRange(pending, editedRange)
        } else {
            pendingHighlightRange = editedRange
        }
    }
}
