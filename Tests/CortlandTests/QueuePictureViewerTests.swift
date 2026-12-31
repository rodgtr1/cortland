import AppKit
import CortlandCore
import XCTest
@testable import Cortland

/// The queue drawer's pictures, large over the window (QueuePictureViewer).
/// Every window here is unseen. Pictures of it are saved in
/// cortland-queue-pictures under the temporary folder.
@MainActor
final class QueuePictureViewerTests: XCTestCase {
    private final class Spy: QueuePanelDelegate {
        var files: [String] = []
        func queuePanel(openFile path: String) { files.append(path) }
        func queuePanel(openDiff worktree: String, base: String) {}
        func queuePanel(goToPane paneID: UUID) {}
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) {}
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool { true }
    }

    /// Counts how often it's given the keyboard.
    private final class Host: NSWindow {
        var givenKeys = 0
        override func makeKey() {
            givenKeys += 1
            super.makeKey()
        }
    }

    /// queue_show's items, by id.
    private var items: [String: [String: Any]] = [:]
    private var folder = URL(fileURLWithPath: "/")
    private var windows: [Host] = []
    private var spy = Spy()

    override func setUp() async throws {
        _ = NSApplication.shared
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pictures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        items = [:]
        Theme.shared.setSelection("catppuccin-mocha")
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - An item with pictures

    /// A page of `width` by `height` pixels, with lines like text and its edges marked.
    private func picture(_ name: String, _ width: Int, _ height: Int, _ color: NSColor = .systemTeal, dpi: Int = 72) throws -> [String: Any] {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        color.setFill()
        NSRect(x: 0, y: height - 60, width: width, height: 60).fill()
        NSRect(x: 0, y: 0, width: width, height: 20).fill()
        for (i, y) in stride(from: height - 100, to: 40, by: -28).enumerated() {
            NSAttributedString(string: "Line \(i + 1) of \(name)", attributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.black])
                .draw(at: NSPoint(x: 24, y: y))
        }
        NSGraphicsContext.restoreGraphicsState()
        rep.size = NSSize(width: width * 72 / dpi, height: height * 72 / dpi)
        let file = folder.appendingPathComponent(name)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
        return ["name": name, "path": file.path, "kind": "image"]
    }

    private func pictures(_ n: Int) throws -> [[String: Any]] { try (1...n).map { try picture("shot-\($0).png", 240, 160) } }

    private func file(_ name: String, _ kind: String, _ data: Data = Data("ok\n".utf8)) throws -> [String: Any] {
        let at = folder.appendingPathComponent(name)
        try data.write(to: at)
        return ["name": name, "path": at.path, "kind": kind]
    }

    /// A review that's yours: its pictures are at the top of its drawer.
    private func item(_ id: String, _ evidence: [[String: Any]], claims: [String] = []) -> [String: Any] {
        let claimed = claims.map { ["what": "Looked at \($0)", "result": "fine", "file": $0] }
        return ["id": id, "state": "review", "title": "Item \(id)", "checks": "pass", "verdict": "needs_you", "verdict_label": "needs you",
                "verdict_text": "Look at it.", "spec": "Do it.", "report": "Done.", "evidence": evidence,
                "report_claims": ["claims": claimed, "not_shown": [] as [Any]] as [String: Any],
                "ask": ["kind": "look", "headline": "Does this look right to you?", "todo": "Look at the pictures.", "pictures": 1] as [String: Any],
                "reviews": [["round": 1, "verdict": "needs_you", "label": "needs you", "text": "Look at it.", "action": "for_you"] as [String: Any]]]
    }

    private func panel(_ shown: [String: Any]..., size: NSSize = NSSize(width: 1100, height: 760)) -> QueuePanelViewController {
        for it in shown { items[it["id"] as? String ?? ""] = it }
        let m = QueuePanelModel(send: { [unowned self] request, reply in
            MainActor.assumeIsolated {
                switch request["action"] as? String ?? "" {
                case "queue_list":
                    let list = self.items.values.map { it in it.filter { ["id", "state", "title"].contains($0.key) } }
                    reply(["ok": true, "result": ["root": "/r/repo", "items": list, "stacks": [] as [Any], "proposals": [] as [Any],
                                                  "errors": [] as [Any]] as [String: Any]])
                case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                case "queue_show": reply(["ok": true, "result": ["item": self.items[request["id"] as? String ?? ""] ?? [:]]])
                default: reply(["ok": true, "result": [:] as [String: Any]])
                }
            }
        }, observeEvents: false)
        m.debounce = 0
        let vc = QueuePanelViewController(model: m, inTab: true, boxes: QueueAnswerBoxes())
        vc.delegate = spy
        let window = Host(contentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        window.contentView = content
        vc.view.frame = content.bounds
        vc.view.autoresizingMask = [.width, .height]
        content.addSubview(vc.view)
        // What has the keyboard: a terminal, say.
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        content.addSubview(text, positioned: .below, relativeTo: vc.view)
        windows.append(window)
        window.orderFrontUnseen()
        window.makeFirstResponder(text)
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        vc.openDrawer(shown[0]["id"] as? String ?? "")
        layOut(vc)
        return vc
    }

    // MARK: - Using it

    private func layOut(_ vc: NSViewController) { for _ in 0..<4 { vc.view.layoutSubtreeIfNeeded() } }

    private func pump(until done: () -> Bool = { false }, for time: TimeInterval = 10) {
        let end = Date() + time
        while !done(), Date() < end { RunLoop.main.run(until: Date() + 0.01) }
    }

    /// A click on whatever the window has at that point, its title bar included.
    /// The tests' app is never active, so no window here is the key one, and
    /// one that isn't would take a click sent to it as only a click to the front.
    private func click(_ v: NSView, at point: NSPoint? = nil, line: UInt = #line) throws {
        let window = try XCTUnwrap(v.window)
        let at = v.convert(point ?? NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
        let hit = try XCTUnwrap(window.contentView?.superview?.hitTest(at), line: line)
        XCTAssertTrue(hit === v, "\(hit) is over it", line: line)
        if let button = hit as? NSButton { return button.performClick(nil) }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            if type == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
        }
    }

    private static let left: UInt16 = 123, right: UInt16 = 124, esc: UInt16 = 53

    private func key(_ code: UInt16, _ text: String = "", _ flags: NSEvent.ModifierFlags = [], _ window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                                       isARepeat: false, keyCode: code))
    }

    private func press(_ code: UInt16, _ viewer: QueuePictureViewer) throws {
        viewer.sendEvent(try key(code, "", [.numericPad, .function], viewer))
    }

    private func thumbs(_ vc: QueuePanelViewController) -> [QueueEvidenceThumb] { SidebarPanelFixtures.all(vc.view, QueueEvidenceThumb.self) }

    private func open(_ vc: QueuePanelViewController, _ n: Int) throws -> QueuePictureViewer {
        try click(try XCTUnwrap(thumbs(vc)[safe: n - 1]))
        let viewer = try XCTUnwrap(vc.viewer)
        waitForPicture(viewer)
        return viewer
    }

    private func waitForPicture(_ viewer: QueuePictureViewer, _ line: UInt = #line) {
        let path = viewer.pictures[viewer.index].path
        pump(until: { viewer.loaded[path] != nil })
        XCTAssertNotNil(viewer.loaded[path], line: line)
        viewer.contentView?.layoutSubtreeIfNeeded()
    }

    /// What it says it shows: "shot-3.png, 3 of 6".
    private func said(_ viewer: QueuePictureViewer) -> String {
        ([viewer.nameLabel, viewer.countLabel].filter { !$0.isHidden }).map(\.stringValue).joined(separator: ", ")
    }

    private func pressRow(_ vc: QueuePanelViewController, _ row: String) {
        let head = SidebarPanelFixtures.all(vc.view, QueueFoldRow.self)
            .first { SidebarPanelFixtures.all($0, NSTextField.self).first?.stringValue == row }
            .flatMap { SidebarPanelFixtures.all($0, QueuePressView.self).first }
        XCTAssertEqual(head?.accessibilityPerformPress(), true, row)
        layOut(vc)
    }

    private func openLink(_ vc: QueuePanelViewController, _ name: String) throws {
        try XCTUnwrap(SidebarPanelFixtures.all(vc.view, NSButton.self)
            .first { $0.identifier?.rawValue == "queueVerifiedOpen-file:\(name)" }, name).performClick(nil)
    }

    // MARK: - The bar

    func test_aClickOpensThatPictureAmongAllOfTheItems() throws {
        let log = try file("a.log", "text")
        let vc = panel(item("q1", [log] + (try pictures(6)), claims: ["shot-5.png"]))
        let host = windows[0]
        XCTAssertEqual(thumbs(vc).count, 6)
        let viewer = try open(vc, 3)
        XCTAssertEqual(said(viewer), "shot-3.png, 3 of 6")
        XCTAssertEqual(viewer.frame, host.frame, "all of the window")
        XCTAssertTrue(viewer.parent === host)
        XCTAssertEqual(viewer.pictureView.pictureRect.size, NSSize(width: 240, height: 160), "never enlarged")
        XCTAssertEqual(viewer.pictures.map(\.name), (1...6).map { "shot-\($0).png" })
        for (b, name) in [(viewer.previousButton, "Previous picture"), (viewer.nextButton, "Next picture"), (viewer.closeButton, "Close")] {
            XCTAssertEqual(b.toolTip, name)
            XCTAssertEqual(b.frame.size, NSSize(width: 40, height: 40), "a circle")
            XCTAssertEqual(b.accessibilityLabel(), name)
        }
        host.setFrame(NSRect(x: 60, y: 60, width: 900, height: 700), display: false)
        XCTAssertEqual(viewer.frame, host.frame, "it follows the window")
        viewer.close()
        XCTAssertNil(vc.viewer)

        pressRow(vc, "How this was verified")
        try openLink(vc, "shot-5.png")
        XCTAssertEqual(said(try XCTUnwrap(vc.viewer)), "shot-5.png, 5 of 6")
        XCTAssertEqual(spy.files, [])
    }

    func test_keysAndButtonsGoRound() throws {
        let vc = panel(item("q1", try pictures(3))), viewer = try open(vc, 1)
        for want in ["2", "3", "1"] {
            try press(Self.right, viewer)
            XCTAssertEqual(said(viewer), "shot-\(want).png, \(want) of 3")
        }
        for want in ["3", "2", "1"] {
            try press(Self.left, viewer)
            XCTAssertEqual(said(viewer), "shot-\(want).png, \(want) of 3")
        }
        for want in ["2", "3", "1"] {
            try click(viewer.nextButton)
            XCTAssertEqual(said(viewer), "shot-\(want).png, \(want) of 3")
        }
        for want in ["3", "2", "1"] {
            try click(viewer.previousButton)
            XCTAssertEqual(said(viewer), "shot-\(want).png, \(want) of 3")
        }
    }

    func test_onePictureHasNoArrowsAndNoCount() throws {
        let vc = panel(item("q1", try pictures(1))), viewer = try open(vc, 1)
        XCTAssertTrue(viewer.previousButton.isHidden && viewer.nextButton.isHidden && viewer.countLabel.isHidden)
        XCTAssertFalse(viewer.closeButton.isHidden)
        try press(Self.right, viewer)
        XCTAssertEqual(said(viewer), "shot-1.png")
        XCTAssertNotNil(viewer.pictureView.picture.image)
    }

    func test_escTheButtonAndTheBackdropCloseOnlyTheViewer() throws {
        let vc = panel(item("q1", try pictures(2)), size: NSSize(width: 1100, height: 300)), host = windows[0]
        let had = try XCTUnwrap(host.firstResponder as? NSTextView)
        let scroll = try XCTUnwrap(thumbs(vc).first?.enclosingScrollView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 20))
        let at = scroll.contentView.bounds.origin
        let ways: [(String, (QueuePictureViewer) throws -> Void)] = [
            ("Esc", { try self.press(Self.esc, $0) }),
            ("the button", { try self.click($0.closeButton) }),
            ("the backdrop beside the picture", { try self.click($0.pictureView, at: NSPoint(x: 5, y: 5)) }),
            ("the backdrop at the edge", { try self.click(try XCTUnwrap($0.contentView), at: NSPoint(x: 8, y: 8)) }),
        ]
        for (way, close) in ways {
            let viewer = try open(vc, 1)
            let given = host.givenKeys
            try close(viewer)
            XCTAssertNil(vc.viewer, way)
            XCTAssertFalse(viewer.isVisible, way)
            XCTAssertEqual(host.childWindows ?? [], [], way)
            XCTAssertEqual(vc.drawerId, "q1", way)
            XCTAssertEqual(host.givenKeys, given + 1, "\(way): the window has the keys again")
            XCTAssertTrue(host.firstResponder === had, way)
            XCTAssertEqual(scroll.contentView.bounds.origin, at, way)
        }
        XCTAssertEqual(had.string, "")
    }

    func test_keysStayInTheViewer() throws {
        let vc = panel(item("q1", try pictures(2))), host = windows[0], viewer = try open(vc, 1)
        let text = try XCTUnwrap(host.firstResponder as? NSTextView)
        viewer.sendEvent(try key(0, "a", [], viewer))
        XCTAssertEqual(text.string, "")
        XCTAssertTrue(viewer.performKeyEquivalent(with: try key(13, "w", .command, viewer)), "no shortcut gets to the menu")
        XCTAssertFalse(viewer.performKeyEquivalent(with: try key(12, "q", .command, viewer)), "Quit does")
    }

    func test_aPictureThatCantBeReadSaysSo() throws {
        let good = try pictures(2), bad = try file("shot-1b.png", "image", Data("not a picture".utf8))
        let gone: [String: Any] = ["name": "shot-1c.png", "path": folder.appendingPathComponent("shot-1c.png").path, "kind": "image"]
        let vc = panel(item("q1", [good[0], bad, gone, good[1]])), viewer = try open(vc, 1)
        XCTAssertTrue(viewer.problemLabel.isHidden)
        for name in ["shot-1b.png", "shot-1c.png"] {
            try press(Self.right, viewer)
            waitForPicture(viewer)
            XCTAssertEqual(viewer.nameLabel.stringValue, name)
            XCTAssertFalse(viewer.problemLabel.isHidden)
            XCTAssertEqual(viewer.problemLabel.stringValue, "This picture can't be shown.")
            XCTAssertNil(viewer.pictureView.picture.image)
        }
        try press(Self.right, viewer)
        waitForPicture(viewer)
        XCTAssertEqual(said(viewer), "shot-2.png, 4 of 4")
        XCTAssertTrue(viewer.problemLabel.isHidden)
        XCTAssertNotNil(viewer.pictureView.picture.image)
    }

    func test_onlyPicturesOpenInTheViewer() throws {
        let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypmp42".utf8) + Data(count: 4) + Data("mp42isom".utf8) + Data(count: 64)
        // A real video is looked up in the item's own evidence folder.
        let root = folder.path, evidence = Queue.evidenceDir(Queue.queueDir(root), "qaaaa")
        try FileManager.default.createDirectory(atPath: evidence, withIntermediateDirectories: true)
        try mp4.write(to: URL(fileURLWithPath: evidence + "/real.mp4"))
        let files = [try file("run.log", "text"), ["name": "real.mp4", "path": evidence + "/real.mp4", "kind": "video"]] + (try pictures(2))
        let vc = panel(item("qaaaa", files, claims: ["run.log", "shot-2.png"]))
        var opened: [String] = []
        vc.openFileInApp = { file, _ in opened.append(file.path) }
        pressRow(vc, "How this was verified")
        try openLink(vc, "run.log")
        XCTAssertEqual(spy.files, [folder.path + "/run.log"])
        XCTAssertNil(vc.viewer)
        // This panel's root isn't the folder's, so a video there goes to the editor, as before;
        // QueuePanelTests.testEvidenceOpensOnlyAVideoOutsideCortland has one that plays.
        vc.openEvidence(evidence + "/real.mp4", name: "real.mp4")
        XCTAssertEqual(spy.files.last, evidence + "/real.mp4")
        XCTAssertNil(vc.viewer)

        try openLink(vc, "shot-2.png")
        XCTAssertNotNil(vc.viewer)
        vc.viewer?.close()
        _ = try open(vc, 1)
        XCTAssertEqual(spy.files.count, 2, "no picture in the editor")
        XCTAssertEqual(opened, [], "nor in another app")
    }

    func test_aRefreshKeepsThePictureAndAnotherItemClosesIt() throws {
        let some = try pictures(4)
        let vc = panel(item("q1", Array(some[1...])), item("q2", [try picture("other.png", 100, 100)]))
        let viewer = try open(vc, 2)
        XCTAssertEqual(said(viewer), "shot-3.png, 2 of 3")
        try click(viewer.pictureView)
        XCTAssertTrue(viewer.pictureView.isFullSize)
        // The worker left one more.
        items["q1"] = item("q1", some)
        vc.model.refresh()
        pump(until: { self.said(viewer) == "shot-3.png, 3 of 4" })
        XCTAssertEqual(said(viewer), "shot-3.png, 3 of 4")
        XCTAssertTrue(vc.viewer === viewer && viewer.isVisible)
        XCTAssertTrue(viewer.pictureView.isFullSize)
        XCTAssertNotNil(viewer.pictureView.picture.image)
        // Its picture isn't listed any more: it stays.
        items["q1"] = item("q1", [some[0]])
        vc.model.refresh()
        pump(for: 0.2)
        XCTAssertEqual(said(viewer), "shot-3.png, 3 of 4")

        vc.openDrawer("q2")
        XCTAssertNil(vc.viewer)
        XCTAssertFalse(viewer.isVisible)
        layOut(vc)
        XCTAssertEqual(try open(vc, 1).pictures.map(\.name), ["other.png"])
        vc.closeDrawer()
        XCTAssertNil(vc.viewer, "the drawer closed")
    }

    func test_itClosesWithWhatItCameFrom() throws {
        let vc = panel(item("q1", try pictures(2))), host = windows[0]
        _ = try open(vc, 1)
        vc.view.isHidden = true
        pump(until: { vc.viewer == nil }, for: 2)
        XCTAssertNil(vc.viewer, "its tab isn't shown any more")
        vc.view.isHidden = false
        _ = try open(vc, 1)
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: host)
        XCTAssertNil(vc.viewer, "a sheet asks something")
        _ = try open(vc, 1)
        vc.view.removeFromSuperview()
        pump(until: { vc.viewer == nil }, for: 2)
        XCTAssertNil(vc.viewer, "its tab closed")
    }

    // MARK: - Rules

    func test_goingFastNeverShowsAnotherPictureUnderAName() throws {
        // Each has a width of its own.
        let some = try (1...9).map { try picture("wide-\($0).png", 1000 + $0, 1500) }
        let vc = panel(item("q1", some)), viewer = try open(vc, 1)
        var looks = 0
        func look() {
            looks += 1
            XCTAssertLessThanOrEqual(viewer.loaded.count, 3)
            guard let image = viewer.pictureView.picture.image else { return }
            XCTAssertEqual("wide-\(image.width - 1000).png", viewer.nameLabel.stringValue)
        }
        for i in 0..<60 {
            try press(i % 7 == 0 ? Self.left : Self.right, viewer)
            look()
            RunLoop.main.run(until: Date() + Double(i % 4) * 0.004)
            look()
        }
        pump(until: { look(); return viewer.loaded.count == 3 })
        let at = viewer.index
        XCTAssertEqual(Set(viewer.loaded.keys), Set([at, (at + 1) % 9, (at + 8) % 9].map { viewer.pictures[$0].path }))
        XCTAssertNotNil(viewer.pictureView.picture.image)
        XCTAssertGreaterThan(looks, 120)
    }

    func test_fittedAndFullSizeInBothThemes() throws {
        let wide = try picture("wide.png", 2400, 900, .systemPurple), tall = try picture("tall.png", 900, 5000, .systemOrange)
        let retina = try picture("retina.png", 800, 400, dpi: 144)
        for theme in ["catppuccin-latte", "catppuccin-mocha"] {
            Theme.shared.setSelection(theme)
            let vc = panel(item("q1", [wide, tall, retina])), viewer = try open(vc, 1)
            let host = try XCTUnwrap(viewer.parent), room = viewer.scroll.contentSize, view = viewer.pictureView
            pump(until: { self.thumbs(vc).allSatisfy { $0.thumbnail != nil } })

            XCTAssertEqual(view.pictureRect.width, room.width, accuracy: 1)
            XCTAssertEqual(view.pictureRect.width / view.pictureRect.height, 2400.0 / 900, accuracy: 0.01)
            try shot(host, viewer, "wide-fitted-\(theme)")

            try press(Self.right, viewer)
            waitForPicture(viewer)
            XCTAssertEqual(view.pictureRect.height, room.height, accuracy: 1)
            XCTAssertEqual(view.pictureRect.width / view.pictureRect.height, 900.0 / 5000, accuracy: 0.01)
            try shot(host, viewer, "tall-fitted-\(theme)")

            try click(view)
            XCTAssertEqual(view.pictureRect.size, NSSize(width: 900, height: 5000))
            XCTAssertEqual(view.visibleRect.minY, 0, "from its top")
            view.scroll(NSPoint(x: 0, y: 1200))
            XCTAssertEqual(view.visibleRect.minY, 1200)
            view.scroll(.zero)
            try shot(host, viewer, "tall-full-size-\(theme)")
            try click(view, at: NSPoint(x: view.visibleRect.midX, y: view.visibleRect.midY))
            XCTAssertEqual(view.pictureRect.height, room.height, accuracy: 1, "fitted again")

            // Each starts fitted, and a Retina screenshot is as large as what it's of.
            try click(view)
            try press(Self.right, viewer)
            waitForPicture(viewer)
            XCTAssertFalse(view.isFullSize)
            XCTAssertEqual(view.pictureRect.size, NSSize(width: 400, height: 200))
            viewer.close()
        }
    }

    /// The window with the viewer over it, as drawn.
    private func shot(_ host: NSWindow, _ viewer: QueuePictureViewer, _ name: String) throws {
        let all = NSImage(size: host.frame.size)
        for window in [host, viewer] {
            let view = try XCTUnwrap(window.contentView)
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
            all.addRepresentation(rep)
        }
        let whole = NSImage(size: host.frame.size, flipped: false) { rect in
            AppTheme.windowBackground.setFill()
            rect.fill()
            for (i, rep) in all.representations.enumerated() {
                rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                guard i == 0, let content = host.contentView else { continue }
                // cacheDisplay leaves out a layer's image.
                for thumb in SidebarPanelFixtures.all(content, QueueEvidenceThumb.self) {
                    guard let box = thumb.subviews.first, let image = thumb.thumbnail else { continue }
                    let at = box.convert(box.bounds, to: nil), size = NSSize(width: image.width, height: image.height)
                    let scale = max(at.width / size.width, at.height / size.height)
                    let from = NSSize(width: at.width / scale, height: at.height / scale)
                    NSImage(cgImage: image, size: size).draw(in: at, from: NSRect(x: (size.width - from.width) / 2, y: (size.height - from.height) / 2,
                                                                                  width: from.width, height: from.height), operation: .sourceOver, fraction: 1)
                }
            }
            return true
        }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-pictures")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = try XCTUnwrap(whole.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent("\(name).png"))
    }
}
