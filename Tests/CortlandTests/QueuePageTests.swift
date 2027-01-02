import AppKit
import CortlandCore
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// The full-width queue with every repository on it, and what the sidebar and
/// the rail say of the others (docs/queue.md in the Linux repository, "Every
/// repository on one page"), under the names of cortland-linux's
/// tests/queue_ui_tests.cpp. cortlandd is a fake request function throughout.
@MainActor
final class QueuePageTests: XCTestCase {
    private typealias Object = [String: Any]
    private static let linux = "/r/cortland-linux", orchard = "/r/orchard-api", handbook = "/r/handbook"
    private static let pane = "11111111-2222-3333-4444-555555555555"

    /// The repositories' queues, answered by `cwd` as cortlandd does.
    @MainActor
    private final class Daemon {
        struct Repo {
            var items: [Object] = []
            var stacks: [Object] = []
            var proposals: [Object] = []
            var status: Object = [:]
            var errors: [String] = []
        }
        var repos: [String: Repo] = [:]
        /// What it answers with an error, by action, or by repository for all of them.
        var fails: [String: String] = [:]
        /// Actions and repositories whose answers wait for `release`.
        var held: Set<String> = []
        private var waiting: [() -> Void] = []
        private(set) var asked: [Object] = []

        func of(_ action: String) -> [Object] { asked.filter { $0["action"] as? String == action } }
        /// The repositories an action was asked of.
        func roots(_ action: String) -> [String] { of(action).map { $0["cwd"] as? String ?? "" } }
        func release() {
            held = []
            let all = waiting
            waiting = []
            all.forEach { $0() }
        }

        var send: QueuePanelModel.Send {
            { [self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? "", cwd = request["cwd"] as? String ?? ""
                    let isHeld = self.held.contains(action) || self.held.contains(cwd)
                    if isHeld {
                        self.waiting.append { reply(self.answer(action, cwd, request)) }
                    } else {
                        reply(self.answer(action, cwd, request))
                    }
                }
            }
        }

        private func needs(_ r: Repo) -> Int {
            r.proposals.count + r.items.filter { ["blocked", "review", "stale"].contains($0["state"] as? String ?? "") }.count
        }
        private func isOpen(_ r: Repo) -> Bool {
            !r.proposals.isEmpty || !r.stacks.isEmpty || r.items.contains { $0["state"] as? String != "done" }
        }

        private func answer(_ action: String, _ cwd: String, _ request: Object) -> Object {
            if let error = fails[action] ?? fails[cwd] { return ["ok": false, "error": error] }
            func ok(_ result: Object) -> Object { ["ok": true, "result": result] }
            let repo = repos[cwd] ?? Repo()
            switch action {
            case "queue_overview":
                let all: [Object] = repos.filter { isOpen($0.value) }.sorted { $0.key < $1.key }
                    .map { ["root": $0.key, "label": ($0.key as NSString).lastPathComponent, "needs_you": needs($0.value)] }
                return ok(["repos": all, "needs_you": all.reduce(0) { $0 + ($1["needs_you"] as! Int) }])
            case "queue_list":
                return ok(["root": cwd, "default_branch": "main", "items": repo.items, "stacks": repo.stacks,
                           "proposals": repo.proposals, "errors": repo.errors])
            case "queue_status":
                let busy = repo.items.filter { ["running", "checking"].contains($0["state"] as? String ?? "") }.count
                return ok(["running": true, "sandboxed": true, "gh": true, "max_running": 4, "busy": busy, "retain_days": 14]
                    .merging(repo.status) { $1 })
            case "queue_show":
                guard let item = repo.items.first(where: { $0["id"] as? String == request["id"] as? String }) else {
                    return ["ok": false, "error": "No such item in \(cwd)"]
                }
                return ok(["item": item])
            case "queue_template": return ok(["file": cwd + "/.cortland/queue/new.md"])
            case "queue_start_fix": return ok(["existing": true, "pane": QueuePageTests.pane])
            default: return ok([:])
            }
        }
    }

    @MainActor
    private final class Spy: QueuePanelDelegate {
        var files: [String] = []
        var agents: [String] = []
        var panes: [UUID] = []
        func queuePanel(openFile path: String) { files.append(path) }
        func queuePanel(openDiff worktree: String, base: String) {}
        func queuePanel(goToPane paneID: UUID) { panes.append(paneID) }
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) { agents.append(directory) }
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool { true }
    }

    private var windows: [NSWindow] = []
    private var keep: [AnyObject] = []
    /// What's folded, for this test's pages.
    private let foldFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-folds-\(UUID().uuidString).json")
    private let clock = ISO8601DateFormatter().date(from: "2026-12-28T12:00:00Z")!

    override func tearDown() async throws {
        keep.forEach { ($0 as? QueuePageViewController)?.setActive(false) }
        keep.forEach { ($0 as? SidebarContainerView)?.setQueueEnabled(false) }
        windows.forEach { $0.orderOut(nil) }
        windows = []
        keep = []
        try? FileManager.default.removeItem(at: foldFile)
    }

    // MARK: - Sample work

    private func item(_ id: String, _ title: String, _ state: String, _ more: Object = [:]) -> Object {
        more.merging(["id": id, "title": title, "state": state]) { $1 }
    }

    private func daemon() -> Daemon {
        let d = Daemon()
        keep.append(d)
        func step(_ text: String, _ since: String, _ round: Int = 1) -> Object {
            ["step": ["text": text, "since": "2026-12-28T\(since):00Z", "began": "2026-12-28T\(since):00Z", "round": round] as Object]
        }
        let question: Object = ["blocked_kind": "question", "question": "Which separator?", "reason": "Which separator?",
                                "question_at": "2026-12-28T11:50:00Z", "pane": Self.pane]
        d.repos[Self.linux] = .init(items: [
            item("qtim1", "Queue drawer timeline", "running", step("Running tests", "11:56")),
            item("qsig1", "Sign-in message", "running", step("Fixing what the reviewer found", "11:40", 3)),
            item("qdra1", "Dark mode", "draft"),
            item("qpr01", "Release notes", "done"),
        ], stacks: [[
            "id": "qpr01", "title": "Release notes", "items": ["qpr01"], "loose": true,
            "ready": ["branch": "queue/qpr01", "base": "main", "exists": true,
                      "phases": [["id": "qpr01", "label": "Release notes", "accepted_by": "you"]]],
            "integration": ["unit": "qpr01", "kind": "loose", "title": "Release notes", "status": "published", "next_action": "none",
                            "accepted": ["commit": "f00dfeed"], "base": ["onto": "main"],
                            "pr": ["url": "https://example.invalid/pull/37", "number": 37, "state": "OPEN", "base": "main",
                                   "head": "f00dfeed", "branch": "queue/qpr01", "merge_state": "CLEAN", "mergeable": "MERGEABLE",
                                   "ci": ["state": "fail", "checks": [["name": "app-tests", "state": "fail"]]] as Object] as Object],
        ]])
        d.repos[Self.orchard] = .init(items: [
            item("qlim1", "Rate limits", "review", ["agent_review": "done", "verdict": "accept", "verdict_label": "Accept", "checks": "pass"]),
            item("qexp1", "Export as CSV", "blocked", question),
            item("qold1", "Request log", "done", ["finished": "2026-12-20T10:00:00Z"]),
        ])
        let titles = [("qone1", "Outline", "done"), ("qtwo1", "Write the first chapters", "running"), ("qthr1", "Diagrams", "draft")]
        d.repos[Self.handbook] = .init(items: titles.map { id, title, state in
            item(id, title, state, ["stack": "sbook"].merging(state == "running" ? step("Working", "11:48") : [:]) { $1 })
        } + [item("qold2", "Cover", "done", ["finished": "2026-12-22T10:00:00Z"]),
             item("qold3", "Title page", "done", ["finished": "2026-12-01T10:00:00Z"])],
        stacks: [["id": "sbook", "title": "Handbook", "items": titles.map(\.0)]])
        return d
    }

    private func plan(_ id: String, _ title: String) -> Object {
        ["id": id, "title": title, "hands_off": "signoff", "default_worker": "claude", "choices": ["claude --model opus"],
         "modes": [["key": "signoff", "label": "You sign off", "detail": "Each phase waits for you.", "review": "suggest"]],
         "pane_open": true, "pane_label": "#089", "phases": [["label": "1 · Read the file", "body": "Read it.", "done_when": "verify"]]]
    }

    // MARK: - The page

    private func open(_ d: Daemon, _ directory: String = linux, width: CGFloat = 1000, height: CGFloat = 900) -> (QueuePageViewController, Spy) {
        let page = QueuePageViewController(directory: directory, send: d.send, now: { [clock] in clock }, foldFile: foldFile), spy = Spy()
        page.overview.debounce = 0
        page.delegate = spy
        keep += [page, spy]
        page.setActive(true)
        show(page, size: NSSize(width: width, height: height))
        settle(page)
        return (page, spy)
    }

    private func show(_ vc: NSViewController, size: NSSize) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
    }

    private func settle(_ page: QueuePageViewController) {
        for repo in page.repos { repo.panel.model.debounce = 0 }
        settle(page.view)
    }
    private func settle(_ view: NSView) {
        // Turns of the run loop rather than time: one can be slow on a busy Mac.
        for _ in 0..<10 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.01)
        }
    }

    private func changed(_ page: QueuePageViewController, _ root: String) {
        NotificationCenter.default.post(name: .queueChanged, object: root)
        settle(page)
    }

    private func visible<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        /// In the order they show: a stack's subviews are in the order they were added.
        func all(_ view: NSView) -> [T] {
            let laid = (view as? NSStackView)?.arrangedSubviews ?? []
            let inside = laid + view.subviews.filter { v in !laid.contains { $0 === v } }
            return ((view as? T).map { [$0] } ?? []) + inside.flatMap(all)
        }
        return all(view).filter { !$0.isHiddenOrHasHiddenAncestor }
    }
    private func texts(_ view: NSView) -> [String] { visible(view, NSTextField.self).map(\.stringValue).filter { !$0.isEmpty } }
    private func named(_ view: NSView, _ id: String) -> [String] {
        visible(view, NSTextField.self).filter { $0.identifier?.rawValue == id }.map(\.stringValue)
    }
    private func sections(_ page: QueuePageViewController) -> [String] { named(page.view, "queueSectionName") }
    private func totals(_ page: QueuePageViewController) -> String { named(page.view, "queueTotals").first ?? "" }
    private func repo(_ page: QueuePageViewController, _ root: String) throws -> QueuePageViewController.Repo {
        try XCTUnwrap(page.repos.first { $0.root == root }, "\(root) isn't on the page")
    }
    private func section(_ page: QueuePageViewController, _ root: String) throws -> NSView {
        try XCTUnwrap(repo(page, root).panel.parts.section)
    }
    /// Every card as the page shows it.
    private func cards(_ page: QueuePageViewController) -> [NSView] {
        let all = page.repos.flatMap(\.panel.parts.cards).map(\.view)
        return (all.first?.superview?.subviews ?? []).filter { v in all.contains { $0 === v } }
    }
    private func card(_ page: QueuePageViewController, _ title: String) throws -> NSView {
        try XCTUnwrap(cards(page).first { visible($0, NSButton.self).contains { $0.title.hasSuffix(title) } || texts($0).contains(title) }, "no card \(title)")
    }
    private func button(_ view: NSView, _ title: String) throws -> QueueActionButton {
        try XCTUnwrap(visible(view, QueueActionButton.self).first { $0.title == title }, "no button \(title) in \(visible(view, QueueActionButton.self).map(\.title))")
    }
    private func press(_ page: QueuePageViewController, _ button: QueueActionButton) {
        button.onClick?()
        settle(page)
    }
    private func scroll(_ page: QueuePageViewController) throws -> NSScrollView {
        try XCTUnwrap(page.view.subviews.compactMap { $0 as? NSScrollView }.first)
    }

    private func save(_ view: NSView, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-page")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    // MARK: - The bar

    func test_pageShowsEveryRepository() throws {
        for width: CGFloat in [1000, 420] {
            let d = daemon()
            let (page, _) = open(d, width: width)
            XCTAssertEqual(sections(page), ["cortland-linux", "handbook", "orchard-api"])
            XCTAssertEqual(totals(page), "3 running · 2 need you")
            let first = cards(page).map { texts($0).first ?? "" }
            XCTAssertEqual(first.count, 3)
            XCTAssertTrue(first[0].hasPrefix("orchard-api · Review · "), "\(first)")
            XCTAssertTrue(first[1].hasPrefix("orchard-api · Blocked · "), "\(first)")
            XCTAssertTrue(first[2].hasPrefix("cortland-linux · "), "an open PR comes after what needs you: \(first)")
            for title in ["Rate limits", "Export as CSV", "Release notes"] { _ = try card(page, title) }
            for title in ["Accept", "Send back\u{2026}"] { _ = try button(card(page, "Rate limits"), title) }
            _ = try button(card(page, "Release notes"), "Fix with an agent")
            // Each section has its own runner and + Add, and its own work.
            for (root, line, work) in [(Self.linux, "2 running", "Sign-in message"), (Self.handbook, "1 running", "Handbook"),
                                       (Self.orchard, "0 running", "Rate limits")] {
                let s = try section(page, root)
                _ = try button(s, "Pause runner")
                _ = try button(s, "+ Add")
                XCTAssertTrue(texts(s).contains { $0.hasPrefix(line) }, "\(texts(s))")
                let said = texts(s) + visible(s, NSButton.self).map(\.title)
                XCTAssertTrue(said.contains { $0.hasSuffix(work) }, "\(said)")
                XCTAssertFalse(visible(s, NSButton.self).contains { $0.title == "Plan work with an agent" })
                XCTAssertEqual(s.frame.width, s.superview?.frame.width)
            }
            XCTAssertEqual(visible(page.view, NSView.self).filter { $0.identifier?.rawValue == "queueFullWidth-key" }.count, width > 620 ? 1 : 0)
            // A repository's name is on its cards, not in the title row.
            XCTAssertEqual(texts(page.view).filter { $0 == "Queue" }.count, 1)
            XCTAssertFalse(texts(page.view).contains { $0.contains("main") && $0.hasPrefix("cortland-linux ·") && !$0.contains("PR") })
        }
    }

    /// Two running, one waiting on you; and neither.
    /// What the sidebar has read shows at once, and the page's own refresh replaces it.
    func test_pageStartsWithWhatTheSidebarHas() throws {
        let d = daemon()
        let sidebar = QueuePanelModel(repository: Self.linux, send: d.send)
        keep.append(sidebar)
        sidebar.refresh()
        XCTAssertTrue(sidebar.loaded)
        d.held = ["queue_list"]
        let page = QueuePageViewController(directory: Self.linux, sidebar: sidebar, send: d.send, now: { [clock] in clock },
                                           foldFile: foldFile)
        keep.append(page)
        page.setActive(true)
        show(page, size: NSSize(width: 1000, height: 900))
        settle(page)
        let linux = try section(page, Self.linux)
        XCTAssertTrue(texts(linux).contains("Dark mode"), "\(texts(linux))")
        XCTAssertFalse(texts(linux).contains("Loading the queue\u{2026}"))
        // Another repository's isn't taken for it.
        XCTAssertTrue(texts(try section(page, Self.orchard)).contains("Loading the queue\u{2026}"))
        XCTAssertTrue(d.roots("queue_list").filter { $0 == Self.linux }.count >= 2, "the page still asks for itself")

        d.repos[Self.linux]?.items[2]["title"] = "Darker mode"
        d.release()
        settle(page)
        let after = texts(try section(page, Self.linux))
        XCTAssertTrue(after.contains("Darker mode") && !after.contains("Dark mode"), "\(after)")
    }

    func test_pageTotalsLeaveOutWhatIsNone() throws {
        let d = daemon()
        d.repos[Self.handbook] = nil
        d.repos[Self.orchard]!.items.removeFirst()
        let (page, _) = open(d)
        XCTAssertEqual(totals(page), "2 running · 1 needs you")
        d.repos[Self.linux]!.items = [item("qdra1", "Dark mode", "draft")]
        d.repos[Self.linux]!.stacks = []
        changed(page, Self.linux)
        XCTAssertEqual(totals(page), "1 needs you")
        d.repos[Self.orchard] = nil
        changed(page, Self.orchard)
        XCTAssertEqual(totals(page), "")
    }

    func test_pageShowsProposedPlans() throws {
        let d = daemon()
        d.repos[Self.orchard]!.proposals = [plan("pimp1", "Import from CSV")]
        d.repos[Self.handbook]!.proposals = [plan("pidx1", "An index")]
        let (page, _) = open(d)
        let shown = texts(page.view)
        XCTAssertTrue(shown.contains("PROPOSED PLANS"))
        let at = try ["handbook · Proposed plan · 1 item · from #089", "orchard-api · Proposed plan · 1 item · from #089"].map {
            try XCTUnwrap(shown.firstIndex(of: $0), "\($0) in \(shown)")
        }
        XCTAssertLessThan(at[0], at[1])
        XCTAssertLessThan(at[1], try XCTUnwrap(shown.firstIndex(of: "NEEDS YOU")))
        XCTAssertEqual(totals(page), "3 running · 4 need you")
        try press(page, button(XCTUnwrap(repo(page, Self.orchard).panel.parts.proposals.first), "Add to queue"))
        XCTAssertEqual(d.roots("queue_proposal_add"), [Self.orchard])
    }

    func test_pageActsInTheItemsOwnRepository() throws {
        let d = daemon()
        let (page, spy) = open(d, Self.linux)
        // As the focused pane changes, between each click and its answer.
        func click(_ view: NSView, _ title: String, _ action: String, holding: Bool = true) throws {
            if holding { d.held = [action] }
            try press(page, button(view, title))
            page.open(for: Self.handbook)
            settle(page)
            d.release()
            settle(page)
            page.open(for: Self.linux)
            settle(page)
        }
        try click(card(page, "Rate limits"), "Accept", "queue_accept")
        XCTAssertEqual(d.roots("queue_accept"), [Self.orchard])
        XCTAssertEqual(d.of("queue_accept").map { $0["id"] as? String }, ["qlim1"])

        let orchard = try repo(page, Self.orchard).panel
        orchard.askFeedback = { _, _, _, done in done("Use a token bucket.") }
        try click(card(page, "Rate limits"), "Send back\u{2026}", "queue_show")
        XCTAssertEqual(d.roots("queue_send_back"), [Self.orchard])

        try click(section(page, Self.orchard), "+ Add", "queue_template")
        XCTAssertEqual(d.roots("queue_template"), [Self.orchard])
        XCTAssertEqual(spy.files, [Self.orchard + "/.cortland/queue/new.md"])

        try click(section(page, Self.orchard), "Pause runner", "queue_stop")
        XCTAssertEqual(d.roots("queue_stop"), [Self.orchard])

        // A PR's next step, for the one that isn't first.
        page.open(for: Self.orchard)
        settle(page)
        try press(page, button(card(page, "Release notes"), "Fix with an agent"))
        XCTAssertEqual(d.roots("queue_start_fix"), [Self.linux])
        XCTAssertEqual(spy.panes, [UUID(uuidString: Self.pane)])

        try press(page, button(card(page, "Export as CSV"), "Answer\u{2026}"))
        XCTAssertEqual(orchard.drawerId, "qexp1")
        let box = try XCTUnwrap(orchard.answerBox)
        box.view.window?.makeFirstResponder(box.textView)
        box.textView.insertText("A comma", replacementRange: box.textView.selectedRange())
        orchard.sendAnswer()
        settle(page)
        XCTAssertEqual(d.of("pane_message").map { $0["pane_id"] as? String }, [Self.pane])
        // What failed is said with its repository's name.
        page.repos.forEach { $0.panel.closeDrawer() }
        d.fails["queue_accept"] = "The branch moved."
        try press(page, button(card(page, "Rate limits"), "Accept"))
        XCTAssertEqual(named(page.view, "queueNotice"), ["orchard-api: The branch moved."])
    }

    func test_pageKeepsADraftThroughUpdates() throws {
        let d = daemon()
        d.repos[Self.linux]!.items += (0..<30).map { item("qmo\($0)x", "More \($0)", "draft") }
        let (page, _) = open(d, height: 500)
        let scroll = try scroll(page)
        try press(page, button(card(page, "Export as CSV"), "Answer\u{2026}"))
        let orchard = try repo(page, Self.orchard).panel, box = try XCTUnwrap(orchard.answerBox), text = box.textView
        let window = try XCTUnwrap(page.view.window)
        XCTAssertTrue(window.firstResponder === text)
        text.insertText("A comma, or a tab", replacementRange: text.selectedRange())
        text.setSelectedRange(NSRange(location: 7, length: 0))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 150))
        settle(page)
        XCTAssertEqual(scroll.contentView.bounds.minY, 150)
        let mine = cards(page).filter { c in orchard.parts.cards.contains { $0.view === c } }, its = try section(page, Self.orchard)

        d.repos[Self.linux]!.items[1]["title"] = "Another sign-in message"
        changed(page, Self.linux)
        XCTAssertTrue(texts(page.view).contains("Another sign-in message"))
        XCTAssertEqual(text.string, "A comma, or a tab")
        XCTAssertEqual(text.selectedRange(), NSRange(location: 7, length: 0))
        XCTAssertTrue(window.firstResponder === text)
        XCTAssertEqual(orchard.drawerId, "qexp1")
        XCTAssertEqual(scroll.contentView.bounds.minY, 150)
        // Only what changed was made anew.
        XCTAssertTrue(try section(page, Self.orchard) === its)
        XCTAssertEqual(mine.count, 2)
        for c in mine { XCTAssertTrue(cards(page).contains { $0 === c }) }

        // Work that starts in a repository that wasn't there moves neither.
        d.repos["/r/api-docs"] = .init(items: [item("qnew1", "New work", "running")])
        changed(page, "/r/api-docs")
        XCTAssertEqual(sections(page), ["cortland-linux", "api-docs", "handbook", "orchard-api"])
        XCTAssertEqual(text.string, "A comma, or a tab")
        XCTAssertTrue(window.firstResponder === text)
        XCTAssertEqual(scroll.contentView.bounds.minY, 150)
        // Its own repository's last open work ends elsewhere: the drawer stays.
        d.repos[Self.orchard] = nil
        changed(page, Self.orchard)
        XCTAssertEqual(orchard.drawerId, "qexp1")
        XCTAssertTrue(sections(page).contains("orchard-api"))
        page.cancelOperation(nil)
        settle(page)
        XCTAssertFalse(sections(page).contains("orchard-api"))
    }

    /// While a button is held down nothing is made anew, in any repository.
    func test_pageRebuildsNothingUnderAPress() throws {
        let d = daemon()
        let (page, _) = open(d)
        let accept = try button(card(page, "Rate limits"), "Accept")
        XCTAssertTrue(accept.queuePressHolder === page)
        page.queuePress(true)
        d.repos[Self.linux]!.items[1]["title"] = "Another sign-in message"
        d.repos["/r/api-docs"] = .init(items: [item("qnew1", "New work", "running")])
        changed(page, "")
        XCTAssertFalse(texts(page.view).contains("Another sign-in message"))
        XCTAssertEqual(sections(page).count, 3)
        XCTAssertTrue(accept.window === page.view.window)
        page.queuePress(false)
        settle(page)
        XCTAssertTrue(texts(page.view).contains("Another sign-in message"))
        XCTAssertEqual(sections(page).count, 4)
    }

    func test_pageKeepsItsOrder() throws {
        let d = daemon()
        d.repos[Self.orchard] = nil
        // Opened for one with nothing open: it's first, with its + Add.
        let (page, spy) = open(d, Self.orchard)
        XCTAssertEqual(sections(page), ["orchard-api", "cortland-linux", "handbook"])
        try press(page, button(section(page, Self.orchard), "+ Add"))
        XCTAssertEqual(spy.files, [Self.orchard + "/.cortland/queue/new.md"])
        // Work starts in the last one, and ends in the one before it.
        d.repos[Self.handbook]!.items.append(item("qidx1", "Index", "blocked"))
        changed(page, Self.handbook)
        XCTAssertEqual(sections(page), ["orchard-api", "cortland-linux", "handbook"])
        d.repos[Self.linux] = nil
        changed(page, Self.linux)
        XCTAssertEqual(sections(page), ["orchard-api", "handbook"])
        // Opened again for another: that one is first, on the same page.
        page.open(for: Self.handbook)
        settle(page)
        XCTAssertEqual(sections(page), ["handbook"], "nothing is open in the other")
    }

    func test_pageTellsSameNamesApart() throws {
        let d = daemon()
        d.repos = ["/w/shop/api": .init(items: [item("qone1", "One", "review")]), "/w/bank/api": .init(items: [item("qtwo1", "Two", "review")])]
        let (page, _) = open(d, "/w/shop/api")
        XCTAssertEqual(sections(page), ["shop/api", "bank/api"])
        XCTAssertEqual(cards(page).map { (texts($0).first ?? "").components(separatedBy: " · ")[0] }, ["shop/api", "bank/api"])
        d.repos["/w/bank/api"] = nil
        changed(page, "/w/bank/api")
        XCTAssertEqual(sections(page), ["api"])
    }

    func test_pageShowsTheOthersWhenOneCantBeRead() throws {
        let d = daemon()
        d.fails[Self.handbook] = "Couldn't read the queue folder"
        d.held = [Self.orchard]
        d.repos[Self.linux]!.errors = ["qbad1.md: no title"]
        d.repos[Self.linux]!.status = ["paused_why": "Two failed in a row", "has_checks": false, "sandboxed": false]
        let (page, _) = open(d)
        XCTAssertEqual(sections(page), ["cortland-linux", "handbook", "orchard-api"])
        XCTAssertEqual(texts(try section(page, Self.handbook)), ["handbook", "Couldn't read the queue folder"])
        XCTAssertEqual(texts(try section(page, Self.orchard)), ["orchard-api", "Loading the queue\u{2026}"])
        let mine = texts(try section(page, Self.linux))
        for s in ["Two failed in a row", "No checks set up", QueuePanelViewController.sandboxNotice, "qbad1.md: no title", "Sign-in message"] {
            XCTAssertTrue(mine.contains(s), "\(s) in \(mine)")
        }
        _ = try card(page, "Release notes")
        d.release()
        settle(page)
        _ = try card(page, "Rate limits")
        // One that was read and can't be now says so, and stays.
        d.fails = [Self.orchard: "Couldn't read the queue folder"]
        changed(page, "")
        XCTAssertEqual(texts(try section(page, Self.orchard)), ["orchard-api", "Couldn't read the queue folder"])
        XCTAssertTrue(texts(try section(page, Self.handbook)).contains("Handbook"))

        // Which repositories there are can't be told: its own still works.
        let alone = daemon()
        alone.fails["queue_overview"] = "The queue is busy."
        let (other, _) = open(alone)
        XCTAssertEqual(named(other.view, "queueOverviewError"), ["Can't tell what's open in other repositories: The queue is busy."])
        XCTAssertEqual(sections(other), ["cortland-linux"])
        _ = try button(section(other, Self.linux), "+ Add")
        // Opened outside of a repository: said only with nothing else to show.
        let outside = daemon()
        outside.fails["/tmp/x"] = "Not in a git repository: /tmp/x"
        let (third, _) = open(outside, "/tmp/x")
        XCTAssertEqual(sections(third), ["cortland-linux", "handbook", "orchard-api"])
        outside.repos = [:]
        changed(third, "")
        XCTAssertTrue(texts(third.view).contains("Not in a git repository: /tmp/x"))
    }

    func test_pageHasOneListOfPastRuns() throws {
        let d = daemon()
        let (page, _) = open(d)
        XCTAssertFalse(texts(page.view).contains { $0.contains("Request log") })
        try press(page, button(page.view, "▸ Past runs (4)"))
        let runs = texts(page.view).filter { $0.contains(" · 2026-12-") }
        XCTAssertEqual(runs, ["handbook · Cover · 2026-12-22", "orchard-api · Request log · 2026-12-20", "handbook · Title page · 2026-12-01"])
        XCTAssertEqual(named(page.view, "queueRetention").count, 1)
        // Release notes too, accepted with no time: its card is still up, as in the sidebar.
        // One opens in its own repository.
        let run = try XCTUnwrap(visible(page.view, QueueActionButton.self).first { $0.title.contains("qold1") })
        press(page, run)
        XCTAssertEqual(try repo(page, Self.orchard).panel.drawerId, "qold1")
        XCTAssertTrue(try repo(page, Self.orchard).panel.drawerReadOnly)
        try press(page, button(page.view, "▾ Past runs (4)"))
        XCTAssertFalse(texts(page.view).contains { $0.contains(" · 2026-12-") })
    }

    func test_pageWithNothingOpen() throws {
        let d = daemon()
        d.repos = [:]
        let (page, spy) = open(d, Self.orchard)
        XCTAssertEqual(sections(page), ["orchard-api"])
        XCTAssertTrue(texts(page.view).contains("Nothing queued yet."))
        XCTAssertEqual(totals(page), "")
        try press(page, button(page.view, "Plan work with an agent"))
        try press(page, button(page.view, "+ Add item"))
        XCTAssertEqual(spy.agents, [Self.orchard])
        XCTAssertEqual(spy.files, [Self.orchard + "/.cortland/queue/new.md"])
        // Work somewhere else ends it.
        d.repos[Self.linux] = .init(items: [item("qnew1", "New work", "running")])
        changed(page, Self.linux)
        XCTAssertFalse(texts(page.view).contains("Nothing queued yet."))
        XCTAssertEqual(sections(page), ["orchard-api", "cortland-linux"])
        _ = try button(section(page, Self.orchard), "+ Add")
    }

    func test_hiddenPageReadsNothing() throws {
        let d = daemon()
        let (page, _) = open(d)
        let window = try XCTUnwrap(page.view.window)
        // Its tab is behind another, as TabController has it.
        window.contentViewController = nil
        page.view.removeFromSuperview()
        settle(page)
        let asked = d.asked.count
        d.repos[Self.linux]!.items[1]["title"] = "Another sign-in message"
        changed(page, Self.linux)
        XCTAssertEqual(d.asked.count, asked)
        window.contentViewController = page
        settle(page)
        XCTAssertTrue(texts(page.view).contains("Another sign-in message"))
        page.setActive(false)
        let then = d.asked.count
        changed(page, "")
        XCTAssertEqual(d.asked.count, then, "its tab is closed")
    }

    func test_pageOpensAnItemOfAnyRepository() throws {
        // The notification brings its item's repository and id to the window.
        final class Host: NotificationCoordinatorHost {
            var clicked: [String] = []
            func notificationTabTitle(forPane paneID: UUID) -> String? { nil }
            func focusPaneFromNotification(paneID: UUID) {}
            func showApprovalsFromNotification() {}
            func showQueueItemFromNotification(paneID: UUID?, root: String, item: String) { clicked = [root, item] }
        }
        _ = NSApplication.shared
        let host = Host(), coordinator = NotificationCoordinator(host: host, config: NotificationsConfig())
        coordinator.clicked(identifier: "queue:qexp1", queueRoot: Self.orchard, queueItem: "qexp1")
        XCTAssertEqual(host.clicked, [Self.orchard, "qexp1"])

        // From there on a notification and a pane's header go the same way.
        let d = daemon()
        let (page, _) = open(d)
        let sidebar = sidebar(d, Self.linux)
        func go(_ id: String, _ root: String) {
            sidebar.openQueueItem(id, root: root, showPanel: { XCTFail("it's elsewhere") }, openTab: { page.panel(for: root) })
            settle(page)
        }
        go(host.clicked[1], host.clicked[0])
        XCTAssertEqual(try repo(page, Self.orchard).panel.drawerId, "qexp1")
        XCTAssertEqual(sections(page), ["cortland-linux", "handbook", "orchard-api"], "in the order it had")
        go("qtwo1", Self.handbook)
        XCTAssertEqual(try repo(page, Self.handbook).panel.drawerId, "qtwo1")
        XCTAssertNil(try repo(page, Self.orchard).panel.drawerId, "one drawer at a time")
        // A stack, by its id.
        go("sbook", Self.handbook)
        XCTAssertNotNil(try repo(page, Self.handbook).panel.drawerId)
        // Gone by now, in a repository that isn't on the page.
        go("qgone", "/r/zebra")
        XCTAssertEqual(named(page.view, "queueNotice"), ["zebra: That isn't open any more."])
        XCTAssertEqual(sections(page), ["cortland-linux", "handbook", "orchard-api"])
        // One in the sidebar's repository opens there.
        var shown = 0
        sidebar.openQueueItem("qsig1", root: Self.linux, showPanel: { shown += 1 }, openTab: {
            XCTFail("no tab needed")
            return nil
        })
        settle(sidebar)
        XCTAssertEqual(shown, 1)
        XCTAssertEqual(sidebar._queueController?.drawerId, "qsig1")
    }

    func test_pageTakesClicksBesideTheDrawer() throws {
        let d = daemon()
        let (page, _) = open(d)
        let title = try XCTUnwrap(visible(card(page, "Rate limits"), QueuePressView.self).first { texts($0) == ["Rate limits"] })
        XCTAssertTrue(title.accessibilityPerformPress())
        settle(page)
        let panel = try repo(page, Self.orchard).panel, parent = try XCTUnwrap(page.view.superview)
        let back = try button(section(page, Self.linux), "Pause runner"), name = try XCTUnwrap(cards(page).first)
        _ = back
        let hit = try XCTUnwrap(page.view.hitTest(name.convert(NSPoint(x: 20, y: name.bounds.midY), to: parent)))
        XCTAssertTrue(hit.isDescendant(of: name), "\(hit)")
        let drawer = page.view.convert(NSPoint(x: page.view.bounds.maxX - 60, y: page.view.bounds.midY), to: parent)
        XCTAssertTrue(try XCTUnwrap(page.view.hitTest(drawer)).isDescendant(of: panel.view))
    }

    /// A closed tab leaves nothing behind that still asks cortlandd.
    func test_aClosedPageIsLetGo() throws {
        let d = daemon()
        weak var gone: QueuePageViewController?
        weak var its: QueuePanelViewController?
        try autoreleasepool {
            let (page, _) = open(d)
            gone = page
            try press(page, button(card(page, "Export as CSV"), "Answer\u{2026}"))
            its = try repo(page, Self.orchard).panel
            page.setActive(false)
            windows.forEach { $0.contentViewController = nil }
            windows = []
            keep = [d]
        }
        for _ in 0..<5 { autoreleasepool { settle(NSView()) } }
        XCTAssertNil(gone)
        XCTAssertNil(its)
    }

    // MARK: - Folded repositories

    /// A click where `view` is, through whatever is over it.
    private func click(_ page: QueuePageViewController, _ view: NSView) throws {
        view.scrollToVisible(view.bounds)
        let window = try XCTUnwrap(view.window), at = view.convert(NSPoint(x: min(30, view.bounds.midX), y: view.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let hit = try XCTUnwrap(page.view.hitTest(try XCTUnwrap(page.view.superview).convert(at, from: nil)))
        hit.mouseDown(with: try event(.leftMouseDown))
        hit.mouseUp(with: try event(.leftMouseUp))
        settle(page)
    }
    private func fold(_ page: QueuePageViewController, _ root: String) throws {
        try click(page, XCTUnwrap(visible(section(page, root), QueuePressView.self).first { $0.identifier?.rawValue == "queueFold" }))
    }
    private func foldAll(_ page: QueuePageViewController) -> QueueActionButton? {
        visible(page.view, QueueActionButton.self).first { $0.identifier?.rawValue == "queueFoldAll" }
    }
    private func foldedRoots(_ page: QueuePageViewController) -> [String] {
        page.repos.filter { !visible($0.panel.parts.section!, QueueSteps.self).isEmpty }.map(\.root)
    }
    private func rows(_ view: NSView) -> [QueuePressView] {
        visible(view, QueuePressView.self).filter { $0.identifier?.rawValue.hasPrefix("queueRow-") == true }
    }
    private func row(_ page: QueuePageViewController, _ root: String, _ id: String) throws -> QueuePressView {
        try XCTUnwrap(rows(section(page, root)).first { $0.identifier?.rawValue == "queueRow-\(id)" }, "no row \(id)")
    }
    /// Its dots as they show: "d" done, "o" hollow, else the role it's at.
    private func dots(_ row: NSView) -> [String] {
        visible(row, QueueDotView.self).sorted { $0.convert($0.bounds, to: row).minX < $1.convert($1.bounds, to: row).minX }
            .map { $0.role == "done" ? "d" : $0.role == "waiting" && $0.dot == "ring" ? "o" : $0.role }
    }
    private func columns(_ view: NSView, _ page: QueuePageViewController) -> [CGFloat] {
        visible(view, QueueDotView.self).map { $0.convert($0.bounds, to: page.view).midX.rounded() }.sorted()
    }

    func test_pageFoldsARepository() throws {
        for width: CGFloat in [1000, 620, 480, 300] {
            let d = daemon()
            d.repos[Self.linux]!.items[0]["title"] = "Queue drawer timeline, with a title that is much longer than any row has room for beside its steps, however wide"
            d.repos[Self.linux]!.items += [item("qfix1", "Shorter", "running", ["fix_of": "qsig1"]), item("qrea1", "Shorter names", "ready")]
            d.repos[Self.linux]!.status = ["has_checks": false]
            let (page, _) = open(d, width: width, height: 1300)
            // Open is the default.
            XCTAssertEqual(foldedRoots(page), [])
            let name = try XCTUnwrap(visible(section(page, Self.linux), QueuePressView.self).first)
            XCTAssertEqual(name.accessibilityLabel(), "Fold cortland-linux")
            XCTAssertEqual(name.accessibilityRole(), .button)
            try fold(page, Self.linux)

            XCTAssertEqual(page.view.bounds.width, width, "it pushes nothing wider")
            // Only that one, its runner, + Add and the no-checks note away with its tracks; the cards stay.
            XCTAssertEqual(foldedRoots(page), [Self.linux])
            let s = try section(page, Self.linux)
            XCTAssertEqual(visible(s, QueueActionButton.self).map(\.title), [])
            XCTAssertFalse(texts(s).contains("No checks set up"))
            _ = try button(section(page, Self.orchard), "+ Add")
            for title in ["Rate limits", "Export as CSV", "Release notes"] { _ = try card(page, title) }
            XCTAssertTrue(texts(s).contains("3 running"), "\(texts(s))")
            XCTAssertEqual(named(s, "queueFoldedDrafts"), ["1 draft"])
            XCTAssertEqual(rows(s).map { $0.identifier!.rawValue }, ["queueRow-qtim1", "queueRow-qsig1", "queueRow-qrea1", "queueRow-qpr01"])

            // Each row's words, dots and what VoiceOver hears.
            let timeline = try row(page, Self.linux, "qtim1"), sign = try row(page, Self.linux, "qsig1")
            XCTAssertEqual(dots(timeline), ["running", "o", "o", "o", "o"])
            XCTAssertEqual(visible(timeline, QueueDotView.self).filter(\.pulses).count, 1)
            XCTAssertEqual(dots(try row(page, Self.linux, "qrea1")), ["o", "o", "o", "o", "o"])
            XCTAssertEqual(dots(try row(page, Self.linux, "qpr01")), ["d", "d", "d", "d", "d"])
            XCTAssertEqual(named(try row(page, Self.linux, "qpr01"), "queueRowStatus"), ["PR #37 open"])
            let status = try XCTUnwrap(named(sign, "queueRowStatus").first)
            XCTAssertTrue(status.hasPrefix("Fixing what the reviewer found"), status)
            XCTAssertTrue(texts(sign).contains("1 fix open"))
            XCTAssertEqual(sign.accessibilityLabel(), "Sign-in message, \(status), step: Work")
            XCTAssertEqual(sign.accessibilityRole(), .button)
            XCTAssertEqual(try row(page, Self.linux, "qrea1").accessibilityLabel(), "Shorter names, Ready, not started")

            // A title that's cut is whole in the tooltip.
            let title = try XCTUnwrap(visible(timeline, NSTextField.self).first { $0.identifier?.rawValue == "queueRowTitle" })
            XCTAssertLessThan(title.frame.width, title.intrinsicContentSize.width)
            XCTAssertTrue(try XCTUnwrap(timeline.toolTip).contains("however wide"))

            // The steps are named once, over their dots, and nothing runs into them.
            let names = visible(s, QueueSteps.self).filter { $0.identifier?.rawValue == "queueStepNames" }
            XCTAssertEqual(names.count, 1)
            let labels = visible(names[0], NSTextField.self)
            XCTAssertEqual(labels.map(\.stringValue), ["Work", "Checks", "Review", "Accept", "PR"])
            let at = labels.map { $0.convert($0.bounds, to: page.view).midX.rounded() }
            for r in rows(s) {
                for (a, b) in zip(at, columns(r, page)) { XCTAssertEqual(a, b, accuracy: 1, "\(width)") }
                let steps = try XCTUnwrap(visible(r, QueueSteps.self).first), its = steps.convert(steps.bounds, to: r)
                XCTAssertLessThanOrEqual(its.maxX, r.bounds.maxX)
                for t in visible(r, NSTextField.self) { XCTAssertFalse(t.convert(t.bounds, to: r).intersects(its), "\(t.stringValue) at \(width)") }
                XCTAssertEqual(r.frame.width, r.superview?.frame.width)
            }

            // A stack with its phase, in the same columns.
            try fold(page, Self.handbook)
            let book = try row(page, Self.handbook, "sbook")
            XCTAssertTrue(texts(book).contains("2 of 3"))
            XCTAssertEqual(columns(book, page), columns(sign, page))
            XCTAssertTrue(try XCTUnwrap(book.accessibilityLabel()).hasPrefix("Handbook, 2 of 3, Working"))
            XCTAssertEqual(named(try section(page, Self.handbook), "queueFoldedDrafts"), [], "a later phase isn't a piece of its own")

            // And open again.
            try fold(page, Self.linux)
            XCTAssertEqual(foldedRoots(page), [Self.handbook])
            _ = try button(section(page, Self.linux), "+ Add")
            try fold(page, Self.handbook)
        }
    }

    /// What stops a repository's runner is said while it's folded.
    func test_foldedRepositorySaysWhatStopsIt() throws {
        let d = daemon()
        d.repos[Self.linux]!.items.append(item("qrea1", "Shorter names", "ready", ["startable": true]))
        d.repos[Self.linux]!.errors = ["qbad1.md: no title"]
        d.repos[Self.linux]!.status = ["running": false, "paused_why": "Two failed in a row", "has_checks": false, "sandboxed": false]
        let (page, _) = open(d)
        try fold(page, Self.linux)
        let said = texts(try section(page, Self.linux))
        for s in ["Runner paused · 1 ready", "Two failed in a row", QueuePanelViewController.sandboxNotice, "qbad1.md: no title", "Work"] {
            XCTAssertTrue(said.contains(s), "\(s) in \(said)")
        }
        XCTAssertFalse(said.contains("No checks set up"))
        d.fails[Self.linux] = "Couldn't read the queue folder"
        changed(page, Self.linux)
        XCTAssertEqual(texts(try section(page, Self.linux)), ["cortland-linux", "Couldn't read the queue folder"])
    }

    func test_pageFoldsAllAndRemembers() throws {
        let d = daemon(), all = [Self.linux, Self.handbook, Self.orchard]
        var (page, _) = open(d)
        XCTAssertEqual(foldAll(page)?.title, "Fold all")
        try fold(page, Self.handbook)
        XCTAssertEqual(foldAll(page)?.title, "Fold all", "not all yet")
        try press(page, XCTUnwrap(foldAll(page)))
        XCTAssertEqual(foldedRoots(page), all)
        XCTAssertEqual(foldAll(page)?.title, "Open all")
        XCTAssertEqual(cards(page).count, 3)
        XCTAssertEqual(dots(try row(page, Self.orchard, "qexp1")), ["blocked", "o", "o", "o", "o"])
        XCTAssertEqual(dots(try row(page, Self.orchard, "qlim1")), ["d", "d", "d", "review", "o"])
        try fold(page, Self.orchard)
        XCTAssertEqual(foldedRoots(page), [Self.linux, Self.handbook])

        // A page made anew, as after a restart: as they were, and a new one is open.
        func restart() {
            page.setActive(false)
            page = open(d).0
        }
        d.repos["/r/brand-new"] = .init(items: [item("qnew1", "First", "ready")])
        restart()
        XCTAssertEqual(foldedRoots(page), [Self.linux, Self.handbook])
        XCTAssertTrue(sections(page).contains("brand-new"))
        try press(page, XCTUnwrap(foldAll(page)))
        XCTAssertEqual(foldAll(page)?.title, "Open all")
        try press(page, XCTUnwrap(foldAll(page)))
        XCTAssertEqual(foldedRoots(page), [])
        restart()
        XCTAssertEqual(foldedRoots(page), [])

        // A broken file, or none: all open, and it's written again by the next fold.
        try fold(page, Self.linux)
        try Data("{".utf8).write(to: foldFile)
        restart()
        XCTAssertEqual(foldedRoots(page), [])
        XCTAssertEqual(named(page.view, "queueNotice"), [])
        try fold(page, Self.orchard)
        restart()
        XCTAssertEqual(foldedRoots(page), [Self.orchard])
        try FileManager.default.removeItem(at: foldFile)
        restart()
        XCTAssertEqual(foldedRoots(page), [])

        // With one repository there's nothing to fold all of.
        d.repos = [Self.linux: d.repos[Self.linux]!]
        restart()
        XCTAssertNil(foldAll(page))
        try fold(page, Self.linux)
        XCTAssertEqual(foldedRoots(page), [Self.linux])
        // Its last work ends: the empty state, with its buttons.
        d.repos = [:]
        changed(page, "")
        _ = try button(page.view, "+ Add item")
    }

    /// An accepted stack, whose phases only its card has.
    private func addGlossary(_ d: Daemon) {
        let phases = ["qgls1", "qgls2", "qgls3"]
        d.repos[Self.handbook]!.items += phases.map { item($0, "Glossary \($0)", "done", ["stack": "sgls1"]) }
        d.repos[Self.handbook]!.stacks.append(["id": "sgls1", "title": "Glossary", "items": phases, "ready": [
            "branch": "queue/qgls3", "base": "main", "exists": true, "phases": phases.map { ["id": $0, "label": $0] },
        ] as Object])
    }

    func test_foldedRowsActInTheirOwnRepository() throws {
        let d = daemon()
        // The same id in two repositories.
        d.repos[Self.linux]!.items.append(item("qlim1", "Another repository's", "running"))
        addGlossary(d)
        let (page, _) = open(d, height: 1200)
        try press(page, XCTUnwrap(foldAll(page)))
        try press(page, button(card(page, "Rate limits"), "Accept"))
        XCTAssertEqual(d.roots("queue_accept"), [Self.orchard])
        XCTAssertEqual(d.of("queue_accept").map { $0["id"] as? String }, ["qlim1"])
        func opens(_ id: String, _ root: String, _ target: String) throws {
            try click(page, row(page, root, id))
            XCTAssertEqual(page.repos.filter { $0.panel.drawerId != nil }.map(\.root), [root], id)
            XCTAssertEqual(try repo(page, root).panel.drawerId, target)
            XCTAssertEqual(d.of("queue_show").last?["cwd"] as? String, root)
            XCTAssertEqual(d.of("queue_show").last?["id"] as? String, target)
            XCTAssertTrue(foldedRoots(page).contains(root))
            page.cancelOperation(nil)
            settle(page)
        }
        try opens("qlim1", Self.orchard, "qlim1")
        try opens("qlim1", Self.linux, "qlim1")
        try opens("sbook", Self.handbook, "qtwo1")  // its current phase
        try opens("qpr01", Self.linux, "qpr01")
        // VoiceOver's press.
        XCTAssertTrue(try row(page, Self.orchard, "qexp1").accessibilityPerformPress())
        settle(page)
        XCTAssertEqual(try repo(page, Self.orchard).panel.drawerId, "qexp1")
    }

    /// An accepted stack's last phase, from its card and from its row.
    func test_acceptedWorkOpensItsLastPhase() throws {
        let d = daemon()
        addGlossary(d)
        let (page, _) = open(d, height: 1200)
        let handbook = try repo(page, Self.handbook).panel
        for folded in [false, true] {
            if folded { try fold(page, Self.handbook) }
            let title = try XCTUnwrap(visible(card(page, "Glossary"), QueueActionButton.self).first { $0.title.hasSuffix("Glossary") })
            press(page, title)
            XCTAssertEqual(handbook.drawerId, "qgls3")
            page.cancelOperation(nil)
            settle(page)
        }
        let its = try row(page, Self.handbook, "sgls1")
        XCTAssertEqual(named(its, "queueRowStatus"), ["Stack ready"])
        try click(page, its)
        XCTAssertEqual(handbook.drawerId, "qgls3")
    }

    func test_foldedRowsFollowTheirItems() throws {
        let d = daemon()
        d.repos[Self.linux]!.items.append(item("qrea1", "Shorter names", "ready"))
        let (page, _) = open(d)
        try press(page, XCTUnwrap(foldAll(page)))
        func now(_ says: Object, _ step: String = "") throws -> (dots: [String], status: String) {
            var it = item("qrea1", "Shorter names", "ready", says)
            it["state"] = says["state"]
            if !step.isEmpty { it["step"] = ["text": step, "since": "2026-12-28T11:57:00Z", "began": "2026-12-28T11:57:00Z", "round": 1] as Object }
            d.repos[Self.linux]!.items[4] = it
            changed(page, Self.linux)
            let its = try row(page, Self.linux, "qrea1")
            return (dots(its), named(its, "queueRowStatus").first ?? "")
        }
        XCTAssertEqual(dots(try row(page, Self.linux, "qrea1")), ["o", "o", "o", "o", "o"])
        var at = try now(["state": "running"], "Working")
        XCTAssertEqual(at.dots, ["running", "o", "o", "o", "o"])
        XCTAssertEqual(at.status, "Working · 3m")
        at = try now(["state": "checking"], "Running the checks")
        XCTAssertEqual(at.dots, ["d", "running", "o", "o", "o"])
        XCTAssertEqual(at.status, "Running the checks · 3m")
        at = try now(["state": "review", "checks": "pass", "agent_review": "reviewing"])
        XCTAssertEqual(at.dots, ["d", "d", "review", "o", "o"])
        at = try now(["state": "running", "review_round": 1])
        XCTAssertEqual(at.dots, ["running", "o", "o", "o", "o"])
        XCTAssertTrue(at.status.contains("round 2"), at.status)
        at = try now(["state": "review", "checks": "pass"], "Waiting for your review")
        XCTAssertEqual(at.dots, ["d", "d", "d", "review", "o"])
        XCTAssertTrue(at.status.hasSuffix("checks pass"), at.status)
        _ = try card(page, "Shorter names")
        // A stack goes on to its next phase.
        d.repos[Self.handbook]!.items[1]["state"] = "done"
        changed(page, Self.handbook)
        let book = try row(page, Self.handbook, "sbook")
        XCTAssertTrue(texts(book).contains("3 of 3"))
        XCTAssertEqual(dots(book), ["o", "o", "o", "o", "o"], "the next is a draft")
    }

    func test_foldingKeepsADraft() throws {
        let d = daemon()
        let (page, _) = open(d, width: 1200)
        try press(page, button(card(page, "Export as CSV"), "Answer\u{2026}"))
        let orchard = try repo(page, Self.orchard).panel, box = try XCTUnwrap(orchard.answerBox), text = box.textView
        let window = try XCTUnwrap(page.view.window)
        text.insertText("semi", replacementRange: text.selectedRange())
        func same(_ when: String) {
            XCTAssertEqual(orchard.drawerId, "qexp1", when)
            XCTAssertTrue(orchard.answerBox === box && text.window === window, when)
            XCTAssertEqual(text.string, "semi", when)
            XCTAssertEqual(text.selectedRange(), NSRange(location: 4, length: 0), when)
            XCTAssertTrue(window.firstResponder === text, when)
        }
        same("open")
        try fold(page, Self.orchard)
        XCTAssertEqual(foldedRoots(page), [Self.orchard])
        same("its own")
        try press(page, XCTUnwrap(foldAll(page)))
        XCTAssertEqual(foldedRoots(page).count, 3)
        same("all")
        try press(page, XCTUnwrap(foldAll(page)))
        XCTAssertEqual(foldedRoots(page), [])
        same("open again")
        text.insertText("colons", replacementRange: text.selectedRange())
        orchard.sendAnswer()
        settle(page)
        XCTAssertEqual(d.of("pane_message").map { $0["text"] as? String }, ["semicolons"])
    }

    // MARK: - A panel for each repository

    /// Where `view` is on the page, as Auto Layout sees it: a label's frame reaches past its text.
    private func place(_ view: NSView, _ page: QueuePageViewController) -> NSRect {
        view.convert(view.alignmentRect(forFrame: view.bounds), to: page.view)
    }
    private func element(_ view: NSView, _ id: String) -> NSView? { visible(view, NSView.self).first { $0.identifier?.rawValue == id } }
    /// The space between two places, the one above first; less than none when they overlap.
    private func gap(_ page: QueuePageViewController, _ above: NSRect, _ below: NSRect) -> CGFloat {
        page.view.isFlipped ? below.minY - above.maxY : above.minY - below.maxY
    }
    private func isCut(_ label: NSTextField) -> Bool {
        label.alignmentRect(forFrame: label.frame).width < label.intrinsicContentSize.width - 1
    }
    private func fill(_ view: NSView) -> NSColor? { view.layer?.backgroundColor.flatMap(NSColor.init(cgColor:)) }
    private func assertColor(_ a: NSColor?, _ b: NSColor, _ said: String, line: UInt = #line) {
        guard let a = a?.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return XCTFail("no color: \(said)", line: line) }
        for (x, y) in [(a.redComponent, b.redComponent), (a.greenComponent, b.greenComponent), (a.blueComponent, b.blueComponent),
                       (a.alphaComponent, b.alphaComponent)] { XCTAssertEqual(x, y, accuracy: 0.01, said, line: line) }
    }

    /// Three repositories, one folded, in each width and theme. The theme changes while the page shows.
    func test_pagePanelsForEachRepository() throws {
        defer { Theme.shared.setSelection("catppuccin-mocha") }
        for width: CGFloat in [1100, 640, 480, 300] {
            Theme.shared.setSelection("catppuccin-mocha")
            try? FileManager.default.removeItem(at: foldFile)
            let d = daemon()
            d.repos[Self.linux]!.items.append(item("qfix1", "Shorter", "running", ["fix_of": "qsig1"]))
            let (page, _) = open(d, width: width, height: width < 620 ? 2400 : 1500)
            try fold(page, Self.handbook)
            for theme in ["catppuccin-mocha", "catppuccin-latte", "catppuccin-mocha"] {
                Theme.shared.setSelection(theme)
                settle(page)
                let at = "\(theme) at \(width)"
                XCTAssertEqual(page.view.bounds.width, width, "it pushes nothing wider")
                XCTAssertEqual(sections(page), ["cortland-linux", "handbook", "orchard-api"])
                XCTAssertEqual(foldedRoots(page), [Self.handbook])
                let panels = try [Self.linux, Self.handbook, Self.orchard].map { try section(page, $0) }
                let pad: CGFloat = width >= 620 ? 18 : 12
                assertColor(fill(page.view), AppTheme.windowBackground, at)
                for p in panels {
                    let all = place(p, page)
                    XCTAssertEqual(p.layer?.cornerRadius, 14)
                    assertColor(fill(p), AppTheme.raisedBackground, at)
                    XCTAssertNotEqual(fill(p), fill(page.view))
                    XCTAssertTrue(all.minX > 0 && all.maxX < width, at)
                    // Its heading: the folder, then the name, larger and heavier than a track's title.
                    let name = try XCTUnwrap(element(p, "queueSectionName") as? NSTextField), font = try XCTUnwrap(name.font)
                    let folder = try XCTUnwrap(element(p, "queueSectionFolder") as? NSImageView)
                    XCTAssertNotNil(folder.image)
                    XCTAssertEqual(font.pointSize, SidebarText.size(20))
                    XCTAssertGreaterThan(font.pointSize, QueueTextStyle.title.size(wide: true))
                    XCTAssertEqual(font, NSFont.systemFont(ofSize: SidebarText.size(20), weight: .bold))
                    XCTAssertLessThanOrEqual(place(folder, page).maxX, place(name, page).minX)
                    XCTAssertFalse(isCut(name), "\(name.stringValue) \(at)")
                    assertColor(name.textColor, AppTheme.primaryText, at)
                    // All of it is inside the padding, whole, and nothing runs into anything else.
                    let inside = all.insetBy(dx: pad - 1, dy: pad - 1)
                    let labels = visible(p, NSTextField.self).filter { !$0.stringValue.isEmpty }
                    let shown: [NSView] = labels + visible(p, QueueActionButton.self) + [folder]
                    XCTAssertGreaterThan(shown.count, 4)
                    func says(_ v: NSView) -> String { (v as? NSTextField)?.stringValue ?? (v as? NSButton)?.title ?? "folder" }
                    for (i, a) in shown.enumerated() {
                        let box = place(a, page)
                        XCTAssertTrue(inside.contains(box), "\(says(a)) \(at): \(box) in \(inside)")
                        for b in shown[(i + 1)...] {
                            XCTAssertFalse(box.insetBy(dx: 1, dy: 1).intersects(place(b, page).insetBy(dx: 1, dy: 1)), "\(says(a)) / \(says(b)) \(at)")
                        }
                    }
                    for l in labels where l.lineBreakMode == .byWordWrapping {
                        let needs = try XCTUnwrap(l.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: l.frame.width, height: 10_000))
                        XCTAssertGreaterThanOrEqual(l.frame.height, needs.height - 1, "\(l.stringValue) \(at)")
                    }
                    XCTAssertEqual(all.width, place(panels[0], page).width)
                }
                for (a, b) in zip(panels, panels.dropFirst()) {
                    XCTAssertGreaterThanOrEqual(gap(page, place(a, page), place(b, page)), 1.5 * pad, at)
                }
                // The runner and + Add, on the heading's right where there's room.
                if width >= 620 {
                    let name = place(try XCTUnwrap(element(panels[0], "queueSectionName")), page), add = place(try button(panels[0], "+ Add"), page)
                    XCTAssertTrue(add.minY < name.maxY && add.maxY > name.minY)
                    XCTAssertEqual(place(panels[0], page).maxX - add.maxX, pad, accuracy: 1)
                }
                // The folded one is shorter.
                XCTAssertLessThan(panels[1].frame.height, panels[0].frame.height)
                XCTAssertEqual(visible(panels[1], QueueActionButton.self).count, 0)
                // Its rules step up; status colors are the theme's own, as they were.
                for p in panels {
                    let rules = visible(p, QueueDivider.self)
                    XCTAssertFalse(rules.isEmpty)
                    for rule in rules { assertColor(fill(rule), AppTheme.border, at) }
                }
                let status = try XCTUnwrap(visible(panels[1], NSTextField.self).first { $0.identifier?.rawValue == "queueRowStatus" })
                assertColor(status.textColor, AppTheme.accent, at)
                // The cards and the legend are on the page itself.
                let key = element(page.view, "queueFullWidth-key")
                XCTAssertEqual(key != nil, width >= 620)
                for out in cards(page) + [key].compactMap({ $0 }) {
                    for p in panels {
                        XCTAssertFalse(out.isDescendant(of: p))
                        XCTAssertFalse(place(out, page).intersects(place(p, page)), at)
                    }
                }
            }
        }
    }

    func test_pagePanelsLeavePastRunsOut() throws {
        let (page, _) = open(daemon(), height: 1500)
        let last = try section(page, Self.orchard)
        let closed = try button(page.view, "▸ Past runs (4)")
        XCTAssertGreaterThan(gap(page, place(last, page), place(closed, page)), 0)
        press(page, closed)
        let panel = try section(page, Self.orchard)  // made anew
        let runs = visible(page.view, NSTextField.self).filter { $0.stringValue.contains(" · 2026-12-") }
        XCTAssertEqual(runs.count, 3)
        for run in try runs + [button(page.view, "▾ Past runs (4)")] {
            XCTAssertGreaterThan(gap(page, place(panel, page), place(run, page)), 0)
            for repo in page.repos { XCTAssertFalse(run.isDescendant(of: repo.panel.parts.section!)) }
        }
    }

    /// One repository's section is as it was. With a second both have a panel, until that one goes.
    func test_pageWithOneRepositoryHasNoPanel() throws {
        let d = daemon(), handbook = d.repos[Self.handbook]!
        d.repos = [Self.linux: d.repos[Self.linux]!]
        for width: CGFloat in [1000, 420] {
            let (page, _) = open(d, width: width)
            func isPlain() throws -> Bool {
                let s = try section(page, Self.linux), name = try XCTUnwrap(element(s, "queueSectionName") as? NSTextField)
                let fold = try XCTUnwrap(element(s, "queueFold"))
                return fill(s) == nil && element(s, "queueSectionFolder") == nil && place(fold, page).minX == place(s, page).minX
                    && name.font == NSFont.systemFont(ofSize: SidebarText.size(16), weight: .semibold)
            }
            XCTAssertTrue(try isPlain())
            try fold(page, Self.linux)
            XCTAssertTrue(try isPlain(), "folded")
            try fold(page, Self.linux)
            d.repos[Self.handbook] = handbook
            changed(page, Self.handbook)
            XCTAssertEqual(sections(page).count, 2)
            XCTAssertFalse(try isPlain())
            XCTAssertNotNil(element(try section(page, Self.handbook), "queueSectionFolder"))
            settle(page)  // the new one's reads no longer wait either
            d.repos[Self.handbook] = nil
            changed(page, Self.handbook)
            XCTAssertEqual(sections(page).count, 1)
            XCTAssertTrue(try isPlain())
        }
    }

    func test_pageElidesALongName() throws {
        let long = "a-repository-whose-Name-goes-on-for-much-longer-than-any-heading-on-this-page-could-ever-have-room-to-show-whole-beside-its-runner"
        let root = "/r/" + long
        for width: CGFloat in [1100, 640, 480, 300] {
            for folded in [false, true] {
                try? FileManager.default.removeItem(at: foldFile)
                let d = daemon(), at = "\(width), folded: \(folded)"
                d.repos = [root: d.repos[Self.linux]!, Self.handbook: d.repos[Self.handbook]!]
                let (page, _) = open(d, root, width: width, height: 1500)
                if folded { try fold(page, root) }
                XCTAssertEqual(page.view.bounds.width, width, "it pushes nothing wider: \(at)")
                let s = try section(page, root), name = try XCTUnwrap(element(s, "queueSectionName") as? NSTextField)
                XCTAssertEqual(name.stringValue, long, "as its folder is written")
                XCTAssertTrue(isCut(name), at)
                XCTAssertEqual(name.lineBreakMode, .byTruncatingTail)
                XCTAssertGreaterThan(name.frame.width, 100, at)
                XCTAssertTrue(place(s, page).contains(place(name, page)), at)
                let others: [NSView] = visible(s, QueueActionButton.self) + visible(s, NSTextField.self).filter { $0 !== name && !$0.stringValue.isEmpty }
                for other in others { XCTAssertFalse(place(other, page).insetBy(dx: 1, dy: 1).intersects(place(name, page)), at) }
                if width >= 620, !folded {
                    let add = place(try button(s, "+ Add"), page), its = place(name, page)
                    XCTAssertTrue(add.minX > its.maxX && add.minY < its.maxY && add.maxY > its.minY, at)
                    let runs = try XCTUnwrap(visible(s, NSTextField.self).first { $0.stringValue.hasPrefix("2 running") })
                    XCTAssertFalse(isCut(runs), "the name gives way, not the runner")
                }
                // The part that folds is over the name, and both say the whole path.
                let fold = try XCTUnwrap(element(s, "queueFold"))
                XCTAssertTrue(name.isDescendant(of: fold))
                XCTAssertEqual(fold.toolTip, root)
                XCTAssertEqual(name.toolTip, root)
            }
        }
    }

    /// A page is laid out for a wide window before it has its size: that mustn't hold a narrow one open.
    func test_aWidePanelPushesNothingWider() throws {
        let (page, _) = open(daemon())
        let panel = try section(page, Self.linux), box = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 1000))
        _ = try button(panel, "Pause runner")
        panel.removeFromSuperview()
        panel.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(panel)
        // As firm as a window's size.
        let width = panel.widthAnchor.constraint(equalToConstant: 200)
        width.priority = .windowSizeStayPut
        width.isActive = true
        box.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.width, 200)
    }

    // MARK: - The sidebar and the badge

    private final class Badge: NSObject, SidebarContainerDelegate {
        var count = 0
        var pages: [String] = []
        func sidebarContainer(_ container: SidebarContainerView, queueAttentionChanged count: Int) { self.count = count }
        func sidebarContainer(_ container: SidebarContainerView, didRequestQueueTabFor repositoryPath: String) { pages.append(repositoryPath) }
        func sidebarContainer(_ container: SidebarContainerView, didOpenFile url: URL) {}
        func sidebarContainer(_ container: SidebarContainerView, didRequestUncommittedChangesFor repositoryPath: String, focusedFilePath: String?) {}
        func sidebarContainer(_ container: SidebarContainerView, didRequestBranchChangesFor repositoryPath: String, defaultBranch: String, focusedFilePath: String?) {}
        func sidebarContainer(_ container: SidebarContainerView, didRequestOpenFile filePath: String, atLine line: Int, highlighting searchTerm: String?) {}
        func sidebarContainerTabs(_ container: SidebarContainerView) -> [TabModel] { [] }
        func sidebarContainer(_ container: SidebarContainerView, didRequestSwitchToTab index: Int) {}
        func sidebarContainer(_ container: SidebarContainerView, didRequestFocusPane paneID: UUID) {}
        func sidebarContainer(_ container: SidebarContainerView, didRequestTurnChangesIn repositoryPath: String, followingPane paneID: UUID, focusedFilePath: String?) {}
        func sidebarContainer(_ container: SidebarContainerView, didRequestConnectCommand command: String) {}
        func sidebarContainer(_ container: SidebarContainerView, didRequestOpenWorktree path: String, command: [String]?) {}
        func sidebarContainer(_ container: SidebarContainerView, didRequestRetargetChanges repositoryPath: String) {}
    }

    private func sidebar(_ d: Daemon, _ folder: String, panel: SidebarPanel = .queue, _ badge: Badge = Badge()) -> SidebarContainerView {
        let sidebar = SidebarContainerView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        keep += [sidebar, badge]
        sidebar.delegate = badge
        sidebar.queueModel.send = d.send
        sidebar.queueOverview.send = d.send
        sidebar.queueModel.debounce = 0
        sidebar.queueOverview.debounce = 0
        sidebar.queueModel.now = { [clock] in clock }
        let holder = NSViewController()
        holder.view = sidebar
        show(holder, size: NSSize(width: 300, height: 700))
        sidebar.updateFileTree(path: folder, paneID: "")
        sidebar.setQueueEnabled(true)
        sidebar.setVisible(true)
        sidebar.showPanel(panel)
        settle(sidebar)
        return sidebar
    }

    private func others(_ sidebar: SidebarContainerView) -> QueueActionButton? {
        visible(sidebar, QueueActionButton.self).first { $0.identifier?.rawValue == "queueOthers" }
    }

    func test_sidebarSaysWhatOthersNeed() throws {
        let d = daemon(), badge = Badge()
        let sidebar = sidebar(d, Self.linux, badge)
        func change(_ root: String) {
            NotificationCenter.default.post(name: .queueChanged, object: root)
            settle(sidebar)
        }
        let line = try XCTUnwrap(others(sidebar))
        XCTAssertEqual(line.title, "2 need you in other repos")
        let place = line.convert(line.bounds, to: sidebar)
        XCTAssertLessThan(sidebar.isFlipped ? sidebar.bounds.maxY - place.maxY : place.minY, 12, "at the bottom: \(place)")
        XCTAssertGreaterThan(place.width, 100)
        XCTAssertFalse(texts(sidebar).contains("handbook"), "only its own repository's queue")
        line.onClick?()
        XCTAssertEqual(badge.pages, [Self.linux])

        // Its own aren't counted, also once it can't be read.
        d.repos[Self.linux]!.items.append(item("qrev1", "Tidy the logs", "review"))
        change(Self.linux)
        XCTAssertEqual(others(sidebar)?.title, "2 need you in other repos")
        d.fails["queue_list"] = "Couldn't read the queue folder"
        change(Self.linux)
        XCTAssertEqual(others(sidebar)?.title, "2 need you in other repos")
        d.fails = [:]

        d.repos[Self.orchard]!.items.removeFirst()
        change(Self.orchard)
        XCTAssertEqual(others(sidebar)?.title, "1 needs you in another repo")
        d.repos[Self.orchard]!.items.removeFirst()
        change(Self.orchard)
        XCTAssertNil(others(sidebar), "the last is dealt with")
        XCTAssertEqual(badge.count, 1)
        // From one that needs nothing, it's the other way around.
        sidebar.updateFileTree(path: Self.orchard, paneID: "")
        settle(sidebar)
        XCTAssertEqual(others(sidebar)?.title, "1 needs you in another repo")
    }

    func test_badgeCountsEveryRepository() throws {
        let d = daemon(), badge = Badge()
        let sidebar = sidebar(d, Self.linux, panel: .agents, badge)
        XCTAssertNil(sidebar._queueController, "never opened")
        XCTAssertEqual(badge.count, 2)
        d.repos[Self.handbook]!.items.append(item("qidx1", "Index", "blocked"))
        NotificationCenter.default.post(name: .queueChanged, object: Self.handbook)
        settle(sidebar)
        XCTAssertEqual(badge.count, 3)
        let asked = d.of("queue_list").count
        NotificationCenter.default.post(name: .queueChanged, object: Self.linux)
        settle(sidebar)
        XCTAssertEqual(d.of("queue_list").count, asked, "a hidden panel's own queue isn't read for it")
        sidebar.showPanel(.queue)
        settle(sidebar)
        XCTAssertEqual(badge.count, 3, "whichever repository shows")
    }

    // MARK: - Pictures

    func test_picturesOfThePageAndTheSidebar() throws {
        defer { Theme.shared.setSelection("catppuccin-mocha") }
        for theme in ["catppuccin-mocha", "catppuccin-latte"] {
            Theme.shared.setSelection(theme)
            let d = daemon()
            let (page, _) = open(d, height: 1050)
            let sidebar = sidebar(d, Self.linux)
            try save(page.view, "page-\(theme)")
            try save(sidebar, "sidebar-\(theme)")
            try press(page, button(card(page, "Export as CSV"), "Answer\u{2026}"))
            try save(page.view, "page-answer-\(theme)")
        }
    }

    func test_picturesOfFoldedRepositories() throws {
        defer { Theme.shared.setSelection("catppuccin-mocha") }
        for theme in ["catppuccin-mocha", "catppuccin-latte"] {
            Theme.shared.setSelection(theme)
            let d = daemon()
            d.repos[Self.linux]!.items[0]["state"] = "checking"
            d.repos[Self.linux]!.items.append(item("qfix1", "Shorter", "running", ["fix_of": "qsig1"]))
            addGlossary(d)
            try? FileManager.default.removeItem(at: foldFile)
            let (page, _) = open(d, Self.orchard, height: 1050)
            try fold(page, Self.linux)
            try fold(page, Self.handbook)
            try save(page.view, "fold-one-open-two-folded-\(theme)")
            try press(page, XCTUnwrap(foldAll(page)))
            try save(page.view, "fold-all-\(theme)")
            let (narrow, _) = open(d, Self.orchard, width: 420, height: 1400)
            XCTAssertEqual(narrow.view.bounds.width, 420)
            try save(narrow.view, "fold-narrow-\(theme)")
        }
    }

    /// Three repositories, one folded: the same page as its theme changes.
    func test_picturesOfThePanels() throws {
        defer { Theme.shared.setSelection("catppuccin-mocha") }
        Theme.shared.setSelection("catppuccin-mocha")
        let d = daemon()
        d.repos[Self.linux]!.items.append(item("qfix1", "Shorter", "running", ["fix_of": "qsig1"]))
        for (name, width, height) in [("panels", 1100, 1250), ("panels-narrow", 420, 1650)] as [(String, CGFloat, CGFloat)] {
            try? FileManager.default.removeItem(at: foldFile)
            let (page, _) = open(d, width: width, height: height)
            try fold(page, Self.orchard)
            for theme in ["catppuccin-mocha", "catppuccin-latte"] {
                Theme.shared.setSelection(theme)
                page.view.window?.appearance = NSAppearance(named: Theme.shared.palette.isLight ? .aqua : .darkAqua)
                settle(page)
                try save(page.view, "\(name)-\(theme)")
            }
        }
    }
}
