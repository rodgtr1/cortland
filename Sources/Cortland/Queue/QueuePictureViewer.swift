import Cocoa
import ImageIO

/// An item's evidence pictures, one at a time and large, over the whole Cortland
/// window. It's a window of its own on top of that one, so no key or click
/// reaches what's behind it, and what had the keyboard there still has it after.
///
/// A sandboxed worker wrote the files: they're only decoded, here, by ImageIO.
@MainActor
final class QueuePictureViewer: NSWindow {
    struct Picture: Equatable {
        let path, name: String
    }

    /// A decoded picture and its own size in points; no image if it can't be read.
    struct Loaded {
        var image: CGImage?
        var size = NSSize.zero
    }

    private(set) var pictures: [Picture]
    private(set) var index: Int
    var onClose: (() -> Void)?

    /// By path: the picture shown and its two neighbours, at most.
    private(set) var loaded: [String: Loaded] = [:]
    private var loading: [String: Operation] = [:]
    /// One at a time, so one that's skipped is all that's ever decoded in vain.
    private let loader = OperationQueue()
    private var isOpen = true

    let nameLabel = NSTextField(labelWithString: "")
    let countLabel = NSTextField(labelWithString: "")
    let problemLabel = NSTextField(labelWithString: "This picture can't be shown.")
    let previousButton = QueuePictureViewer.button("chevron.left", "Previous picture")
    let nextButton = QueuePictureViewer.button("chevron.right", "Next picture")
    let closeButton = QueuePictureViewer.button("xmark", "Close")
    let scroll = NSScrollView()
    let pictureView = QueuePictureView()

    init(_ pictures: [Picture], at index: Int, over window: NSWindow) {
        self.pictures = pictures
        self.index = index
        super.init(contentRect: window.frame, styleMask: Self.style(over: window), backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        isMovable = false
        animationBehavior = .none
        collectionBehavior = .fullScreenAuxiliary
        appearance = NSAppearance(named: .darkAqua)
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        alphaValue = window.alphaValue
        loader.maxConcurrentOperationCount = 1
        build()
        cover(window)

        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(windowBecameKey), name: NSWindow.didBecomeKeyNotification, object: window)
        // What a sheet asks must be in view, and it takes the keys.
        for name in [NSWindow.willBeginSheetNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(closeClicked), name: name, object: window)
        }
        window.addChildWindow(self, ordered: .above)
        makeKeyAndOrderFront(nil)
        show()
    }

    // MARK: - Over the window

    /// The same corners as the window it covers: round, but in full screen.
    private static func style(over window: NSWindow) -> NSWindow.StyleMask {
        window.styleMask.contains(.fullScreen) ? .borderless : [.titled, .fullSizeContentView]
    }

    private func cover(_ window: NSWindow) {
        let style = Self.style(over: window)
        if styleMask != style { styleMask = style }
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(type)?.isHidden = true }
        setFrame(window.frame, display: true)
        contentView?.layoutSubtreeIfNeeded()
        arrange()
    }

    @objc private func windowChanged(_ note: Notification) {
        if let window = note.object as? NSWindow { cover(window) }
    }

    /// Something brought the window behind to the front: the keys stay here.
    @objc private func windowBecameKey() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isOpen, self.parent?.isKeyWindow == true else { return }
            self.makeKey()
        }
    }

    override var canBecomeKey: Bool { true }

    /// Exactly over the window, also where that's partly off the screen.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func close() {
        guard isOpen else { return }
        isOpen = false
        loader.cancelAllOperations()
        // Another window may have the keys by now, such as Settings: it keeps them.
        let window = parent, hasKeys = isKeyWindow || NSApp.keyWindow == nil
        window?.removeChildWindow(self)
        super.close()
        if hasKeys { window?.makeKey() }
        onClose?()
    }

    // MARK: - Keys

    /// Every key ends here.
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown else { return super.sendEvent(event) }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return }
        switch event.keyCode {
        case 53: close()
        case 123: step(-1)
        case 124: step(1)
        default: break
        }
    }

    /// Nor does a shortcut get to the menu, but for Quit.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == .command, event.charactersIgnoringModifiers == "q" { return false }
        return !flags.isDisjoint(with: [.command, .control])
    }

    // MARK: - Which picture

    /// To the next (1) or the previous (-1), round at the ends.
    func step(_ by: Int) {
        guard pictures.count > 1 else { return }
        index = (index + by + pictures.count) % pictures.count
        pictureView.isFullSize = false
        show()
    }

    /// The item was read again: the same picture stays, among those it has now.
    func update(_ now: [Picture]) {
        guard now != pictures, let at = now.firstIndex(where: { $0.path == pictures[index].path }) else { return }
        pictures = now
        index = at
        show()
    }

    private func show() {
        let picture = pictures[index]
        nameLabel.stringValue = picture.name
        countLabel.stringValue = "\(index + 1) of \(pictures.count)"
        for v in [countLabel, previousButton, nextButton] { v.isHidden = pictures.count < 2 }
        load()
        showLoaded()
    }

    /// Whatever is decoded for the picture named above it: nothing until it is.
    private func showLoaded() {
        let picture = pictures[index], now = loaded[picture.path]
        problemLabel.isHidden = now == nil || now?.image != nil
        pictureView.picture = now ?? Loaded()
        pictureView.setAccessibilityLabel(picture.name)
        arrange()
    }

    private func load() {
        let count = pictures.count, shown = pictures[index].path
        let wanted = Set([index, (index + 1) % count, (index + count - 1) % count].map { pictures[$0].path })
        loaded = loaded.filter { wanted.contains($0.key) }
        for (path, work) in loading where !wanted.contains(path) {
            work.cancel()
            loading[path] = nil
        }
        for path in wanted where loaded[path] == nil && loading[path] == nil {
            let work = BlockOperation { [weak self] in
                let read = autoreleasepool { Self.read(path) }
                DispatchQueue.main.async { self?.didLoad(path, read) }
            }
            work.queuePriority = path == shown ? .high : .normal
            loading[path] = work
            loader.addOperation(work)
        }
        loading[shown]?.queuePriority = .high
    }

    private func didLoad(_ path: String, _ read: Loaded) {
        // Not in `loading`: it was passed by.
        guard isOpen, loading.removeValue(forKey: path) != nil else { return }
        loaded[path] = read
        if path == pictures[index].path { showLoaded() }
    }

    /// Decodes the whole picture, turned as its file says. One of more than 100
    /// million pixels is scaled down to that many, and still shows at its size.
    nonisolated static func read(_ path: String) -> Loaded {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (about[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (about[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, width > 0, height > 0
        else { return Loaded() }
        let side = max(width, height)
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(side * min(1, (100_000_000 / (width * height)).squareRoot())),
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return Loaded() }
        // A Retina Mac's screenshots say 144 dots per inch: two pixels to a point.
        let isRetina = (about[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue.rounded() == 144
        let scale = side / Double(max(image.width, image.height)) / (isRetina ? 2 : 1)
        return Loaded(image: image, size: NSSize(width: Double(image.width) * scale, height: Double(image.height) * scale))
    }

    // MARK: - What it's made of

    private static func button(_ symbol: String, _ name: String) -> NSButton {
        let b = QueuePictureButton()
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .semibold))
        b.imagePosition = .imageOnly
        b.isBordered = false
        b.refusesFirstResponder = true
        b.contentTintColor = .white
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        b.layer?.cornerRadius = 20
        b.toolTip = name
        b.setAccessibilityLabel(name)
        b.widthAnchor.constraint(equalToConstant: 40).isActive = true
        b.heightAnchor.constraint(equalToConstant: 40).isActive = true
        return b
    }

    private func build() {
        let backdrop = QueuePictureBackdrop()
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.88).cgColor
        backdrop.onClick = { [weak self] in self?.close() }
        contentView = backdrop

        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .white
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        countLabel.textColor = NSColor.white.withAlphaComponent(0.7)
        problemLabel.font = .systemFont(ofSize: 15)
        problemLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        let head = QueueUI.hstack([nameLabel, countLabel], spacing: 12)

        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = pictureView
        pictureView.onPicture = { [weak self] in
            guard let self else { return }
            self.pictureView.isFullSize.toggle()
            self.arrange()
            self.pictureView.scroll(.zero)
        }
        pictureView.onBackdrop = { [weak self] in self?.close() }

        for (b, action) in [(previousButton, #selector(previousClicked)), (nextButton, #selector(nextClicked)), (closeButton, #selector(closeClicked))] {
            b.target = self
            b.action = action
        }
        for v in [scroll, problemLabel, head, previousButton, nextButton, closeButton] {
            v.translatesAutoresizingMaskIntoConstraints = false
            backdrop.addSubview(v)
        }
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 12),
            closeButton.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -12),
            head.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            head.centerXAnchor.constraint(equalTo: backdrop.centerXAnchor),
            head.leadingAnchor.constraint(greaterThanOrEqualTo: backdrop.leadingAnchor, constant: 64),
            scroll.topAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: 12),
            scroll.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -24),
            scroll.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 64),
            scroll.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -64),
            problemLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            problemLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            previousButton.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 12),
            previousButton.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            nextButton.trailingAnchor.constraint(equalTo: closeButton.trailingAnchor),
            nextButton.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    /// The picture's view fills the room there is, or is as large as the picture at full size.
    private func arrange() {
        let room = scroll.contentSize, own = pictureView.isFullSize ? pictureView.picture.size : .zero
        pictureView.setFrameSize(NSSize(width: max(room.width, own.width), height: max(room.height, own.height)))
        pictureView.needsDisplay = true
    }

    @objc private func previousClicked() { step(-1) }
    @objc private func nextClicked() { step(1) }
    @objc private func closeClicked() { close() }
}

/// As large as its constraints say: AppKit would add room around it, and it'd be no circle.
private final class QueuePictureButton: NSButton {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
}

/// The dark behind everything: a click on it, or on a text over it, is `onClick`.
private final class QueuePictureBackdrop: NSView {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { onClick?() }
}

/// The picture in the middle of its view: fitted, or at its own size.
final class QueuePictureView: NSView {
    var picture = QueuePictureViewer.Loaded()
    var isFullSize = false
    var onPicture: (() -> Void)?
    var onBackdrop: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// Where the picture is; empty with none.
    var pictureRect: NSRect {
        let own = picture.size
        guard picture.image != nil, own.width > 0, own.height > 0 else { return .zero }
        let scale = isFullSize ? 1 : min(1, bounds.width / own.width, bounds.height / own.height)
        let size = NSSize(width: own.width * scale, height: own.height * scale)
        return NSRect(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
                      width: size.width, height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image = picture.image, let context = NSGraphicsContext.current?.cgContext else { return }
        let at = pictureRect
        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: at.minX, y: at.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: at.size))
        context.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if pictureRect.contains(convert(event.locationInWindow, from: nil)) { onPicture?() } else { onBackdrop?() }
    }
}
