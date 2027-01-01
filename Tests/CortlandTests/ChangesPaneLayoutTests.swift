import AppKit
import XCTest
@testable import Cortland

/// Hosts the real changes pane offscreen and checks where its content sits
/// in the scroll view: at the top when it is short, and at the right place
/// on a first display and across a live refresh when it is tall.
final class ChangesPaneLayoutTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChangesPaneLayoutTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Fails the pane's own load, however late it lands, which leaves the
    /// sections the test displays in place.
    private struct NoGit: ProcessRunning {
        func run(executableURL: URL, arguments: [String], currentDirectoryURL: URL?, environment: [String: String]?) throws -> ProcessResult {
            throw CocoaError(.fileNoSuchFile)
        }
    }

    private func makePane(focusedFilePath: String? = nil) -> UncommittedChangesViewController {
        let pane = UncommittedChangesViewController(repositoryPath: directory.path, focusedFilePath: focusedFilePath,
                                                    gitService: GitService(runner: NoGit()))
        pane.view.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        pane.view.layoutSubtreeIfNeeded()
        return pane
    }

    private func settle(_ pane: UncommittedChangesViewController) {
        pane.view.layoutSubtreeIfNeeded()
        pane.view.layoutSubtreeIfNeeded()
    }

    private func scrollView(_ pane: UncommittedChangesViewController) -> NSScrollView {
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(pane.view)!
    }

    private func stack(_ pane: UncommittedChangesViewController) -> NSStackView {
        scrollView(pane).documentView!.subviews.compactMap { $0 as? NSStackView }.first!
    }

    /// The top of the visible area, in document coordinates measured down
    /// from the document's top.
    private func visibleTop(_ pane: UncommittedChangesViewController) -> CGFloat {
        let scroll = scrollView(pane)
        let clip = scroll.contentView.bounds
        let document = scroll.documentView!
        return document.isFlipped ? clip.minY : document.bounds.height - clip.maxY
    }

    /// A subview's top edge as a distance below the top of the visible area.
    private func offsetFromVisibleTop(_ view: NSView, in pane: UncommittedChangesViewController) -> CGFloat {
        let scroll = scrollView(pane)
        let clipView = scroll.contentView
        let frame = view.convert(view.bounds, to: clipView)
        let top = clipView.isFlipped ? frame.minY : frame.maxY
        return clipView.isFlipped ? top - clipView.bounds.minY : clipView.bounds.maxY - top
    }

    private func sectionView(_ path: String, in pane: UncommittedChangesViewController) -> NSView {
        let id = section(path).absolutePath(repositoryPath: directory.path)
        return stack(pane).arrangedSubviews.first { $0.identifier?.rawValue == id }!
    }

    private func section(_ path: String, lines: Int = 1) -> ChangeSection {
        let body = (0..<lines).map { "+line \($0)" }.joined(separator: "\n")
        return ChangeSection(
            relativePath: path,
            diff: "@@ -0,0 +1,\(lines) @@\n\(body)",
            isConflicted: false,
            status: .modified
        )
    }

    private func tallSections() -> [ChangeSection] {
        (0..<8).map { section("file\($0).swift", lines: 30) }
    }

    func testShortContentSitsAtTheTop() {
        let pane = makePane()
        pane.display([section("only.swift")])
        settle(pane)

        let inset = stack(pane).edgeInsets.top
        XCTAssertEqual(offsetFromVisibleTop(sectionView("only.swift", in: pane), in: pane), inset, accuracy: 1)
    }

    func testPlaceholderMessageSitsAtTheTop() {
        let pane = makePane()
        settle(pane)

        // The load is still running, so the pane shows its loading message.
        let views = stack(pane).arrangedSubviews
        XCTAssertEqual(views.count, 1)
        let label = try? XCTUnwrap(views.first as? NSTextField)
        XCTAssertEqual(label?.stringValue, "Loading changes...")
        XCTAssertEqual(offsetFromVisibleTop(views[0], in: pane), stack(pane).edgeInsets.top, accuracy: 1)
    }

    func testNoChangesMessageSitsAtTheTop() {
        let pane = makePane()
        pane.display([])
        settle(pane)

        let views = stack(pane).arrangedSubviews
        XCTAssertEqual((views.first as? NSTextField)?.stringValue, "No changes")
        XCTAssertEqual(offsetFromVisibleTop(views[0], in: pane), stack(pane).edgeInsets.top, accuracy: 1)
    }

    func testTallFirstDisplayWithoutFocusStartsAtTheTop() {
        let pane = makePane()
        pane.display(tallSections())
        settle(pane)

        let scroll = scrollView(pane)
        XCTAssertGreaterThan(scroll.documentView!.bounds.height, scroll.contentView.bounds.height * 2)
        XCTAssertEqual(visibleTop(pane), 0, accuracy: 0.5)
    }

    func testTallFirstDisplayScrollsTheFocusedFileToTheTop() {
        let pane = makePane(focusedFilePath: section("file3.swift").absolutePath(repositoryPath: directory.path))
        pane.display(tallSections())
        settle(pane)
        // The focus scroll waits for the next runloop pass.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertGreaterThan(visibleTop(pane), 0)
        let offset = offsetFromVisibleTop(sectionView("file3.swift", in: pane), in: pane)
        XCTAssertEqual(offset, 10, accuracy: 1)
    }

    func testRefreshAboveTheReaderKeepsTheirPlace() {
        let pane = makePane()
        var sections = tallSections()
        pane.display(sections)
        settle(pane)

        let scroll = scrollView(pane)
        let target = sectionView("file4.swift", in: pane)
        let targetTop = target.convert(target.bounds, to: scroll.documentView!).minY
        scroll.contentView.scroll(to: NSPoint(x: 0, y: targetTop + 40))
        scroll.reflectScrolledClipView(scroll.contentView)
        let before = offsetFromVisibleTop(target, in: pane)

        // A file above the reader grows by twenty lines.
        sections[1] = section("file1.swift", lines: 50)
        pane.display(sections)
        settle(pane)

        XCTAssertEqual(offsetFromVisibleTop(sectionView("file4.swift", in: pane), in: pane), before, accuracy: 1)
        XCTAssertGreaterThan(visibleTop(pane), targetTop + 40)
    }

    /// A new pane lays out at a sliver of width before its real one. The
    /// scope control must not be squeezed then: a compressed segmented
    /// control kept its segments crushed into a sliver after it had room
    /// again, until a click relaid them out.
    @MainActor func testScopeControlKeepsItsWidthInANarrowPane() {
        let pane = UncommittedChangesViewController(repositoryPath: directory.path, gitService: GitService(runner: NoGit()))
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        pane.view.translatesAutoresizingMaskIntoConstraints = true
        host.addSubview(pane.view)
        func segments(_ view: NSView) -> [NSSegmentedControl] {
            (view as? NSSegmentedControl).map { [$0] } ?? view.subviews.flatMap(segments)
        }
        for width in [0.0, 200, 700] {
            pane.view.frame = NSRect(x: 0, y: 0, width: width, height: 300)
            pane.view.layoutSubtreeIfNeeded()
            guard let control = segments(pane.view).first else { return XCTFail("no scope control") }
            XCTAssertEqual(control.frame.width, control.intrinsicContentSize.width, accuracy: 0.5, "pane width \(width)")
        }
    }

    /// A refresh that changes the sections (a scope switch, a live update)
    /// lays out only the scroll view's document, never the controller's
    /// root view. The wrapped diffs must still grow to their full height
    /// there, or their tails are clipped and the pane cannot scroll to them.
    func testRefreshInAWindowSizesWrappedDiffsToTheirContent() {
        let pane = UncommittedChangesViewController(repositoryPath: directory.path, gitService: GitService(runner: NoGit()))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        pane.display([section("only.swift")])
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let longLine = String(repeating: "wrap ", count: 80)
        let wrapped = (0..<4).map { index in
            ChangeSection(
                relativePath: "file\(index).swift",
                diff: "@@ -0,0 +1,20 @@\n" + (0..<20).map { "+\($0) \(longLine)" }.joined(separator: "\n"),
                isConflicted: false,
                status: .modified
            )
        }
        func textViews(_ view: NSView) -> [NSTextView] {
            (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        func fits(_ textView: NSTextView) -> Bool {
            textView.layoutManager!.ensureLayout(for: textView.textContainer!)
            return textView.frame.height >= textView.layoutManager!.usedRect(for: textView.textContainer!).height
        }
        pane.display(wrapped)
        // The window's own layout pass only; no forced layout of the pane. It
        // comes when the run loop gets to it, later on a busy Mac.
        let deadline = Date().addingTimeInterval(5)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        } while !(textViews(stack(pane)).count == 4 && textViews(stack(pane)).allSatisfy(fits)) && Date() < deadline

        let diffs = textViews(stack(pane))
        XCTAssertEqual(diffs.count, 4)
        for textView in diffs {
            let layoutManager = textView.layoutManager!
            layoutManager.ensureLayout(for: textView.textContainer!)
            let used = layoutManager.usedRect(for: textView.textContainer!).height
            XCTAssertGreaterThanOrEqual(textView.frame.height, used)
        }
        window.close()
    }

    /// A pane squeezed to a sliver (a split divider dragged shut, a pane being
    /// opened or closed) must not size its diffs to the wrapped layout: a few
    /// points of width puts one glyph on each line, and growing the diffs to
    /// that height once fed a layout loop that ran the app out of memory.
    func testSliverWidthPaneKeepsDiffHeightsBounded() {
        let pane = UncommittedChangesViewController(repositoryPath: directory.path, gitService: GitService(runner: NoGit()))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        // A plain host, so the pane can be narrower than the window allows.
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        window.contentView = host
        pane.view.translatesAutoresizingMaskIntoConstraints = true
        pane.view.frame = host.bounds
        host.addSubview(pane.view)
        pane.display([section("only.swift")])
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let longLine = String(repeating: "wrap ", count: 80)
        let wrapped = (0..<4).map { index in
            ChangeSection(
                relativePath: "file\(index).swift",
                diff: "@@ -0,0 +1,20 @@\n" + (0..<20).map { "+\($0) \(longLine)" }.joined(separator: "\n"),
                isConflicted: false,
                status: .modified
            )
        }
        pane.display(wrapped)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        func textViews(_ view: NSView) -> [NSTextView] {
            (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        let wideHeights = textViews(stack(pane)).map { $0.frame.height }
        XCTAssertEqual(wideHeights.count, 4)

        // Squeeze the pane through the degenerate widths, then refresh there.
        for width in [120, 60, 40, 30, 24, 12, 0] as [CGFloat] {
            pane.view.setFrameSize(NSSize(width: width, height: 500))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        pane.display(wrapped)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        // At the wide width each diff wraps a 400-character line a few times;
        // one glyph per line would be over a hundred times taller.
        let ceiling = (wideHeights.max() ?? 0) * 10
        for textView in textViews(stack(pane)) {
            XCTAssertLessThan(textView.frame.height, ceiling)
        }

        // The document's width has exactly one solution at every pane width.
        // A lower bound alone let layout pick a new width after each height
        // fit, which re-wrapped the diffs and changed their heights again.
        XCTAssertFalse(scrollView(pane).documentView!.hasAmbiguousLayout)
        XCTAssertFalse(stack(pane).hasAmbiguousLayout)

        // Widening again sizes the diffs to their content as before.
        pane.view.setFrameSize(NSSize(width: 600, height: 500))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        for textView in textViews(stack(pane)) {
            let layoutManager = textView.layoutManager!
            layoutManager.ensureLayout(for: textView.textContainer!)
            let used = layoutManager.usedRect(for: textView.textContainer!).height
            XCTAssertGreaterThanOrEqual(textView.frame.height, used)
            // And the diffs fill the pane rather than an arbitrary width.
            XCTAssertGreaterThan(textView.frame.width, 500)
        }
        XCTAssertFalse(scrollView(pane).documentView!.hasAmbiguousLayout)
        window.close()
    }
}
