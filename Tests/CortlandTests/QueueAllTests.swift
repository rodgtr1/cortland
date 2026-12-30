import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// The queue panel's This repo | All (docs/queue.md in the Linux repository,
/// "This repo and All"), under the names of cortland-linux's
/// tests/queue_ui_tests.cpp. cortlandd is a fake request function throughout.
@MainActor
final class QueueAllTests: XCTestCase {
    private typealias Object = [String: Any]
    private static let linux = "/r/cortland-linux", orchard = "/r/orchard-api", handbook = "/r/handbook"
    private static let pane = "11111111-2222-3333-4444-555555555555"

    /// Three repositories' queues, answered by `cwd` as cortlandd does.
    @MainActor
    private final class Daemon {
        var repos: [String: (items: [Object], stacks: [Object])] = [:]
        var proposals: [String: [Object]] = [:]
        var entries: [String: [Object]] = [:]
        var fails: [String: String] = [:]
        /// Actions whose answer waits for `release`.
        var held: Set<String> = []
        private var waiting: [() -> Void] = []
        private(set) var asked: [Object] = []

        func of(_ action: String) -> [Object] { asked.filter { $0["action"] as? String == action } }
        func release() {
            let all = waiting
            waiting = []
            all.forEach { $0() }
        }

        var send: QueuePanelModel.Send {
            { [self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    let action = request["action"] as? String ?? "", cwd = request["cwd"] as? String ?? ""
                    let answer = self.answer(action, cwd, request)
                    if self.held.contains(action) { self.waiting.append { reply(answer) } } else { reply(answer) }
                }
            }
        }

        private func answer(_ action: String, _ cwd: String, _ request: Object) -> Object {
            if let error = fails[action] { return ["ok": false, "error": error] }
            func ok(_ result: Object) -> Object { ["ok": true, "result": result] }
            switch action {
            case "queue_overview":
                let shown = entries.keys.sorted { ($0 as NSString).lastPathComponent < ($1 as NSString).lastPathComponent }
                    .filter { !entries[$0]!.isEmpty || !(proposals[$0] ?? []).isEmpty }
                let repos: [Object] = shown.map { root in
                    let needs = entries[root]!.filter { $0["needs"] != nil }.count + (proposals[root]?.count ?? 0)
                    return ["root": root, "label": (root as NSString).lastPathComponent, "items": entries[root]!, "needs_you": needs,
                            "proposals": (proposals[root] ?? []).map { ["id": $0["id"]!, "title": $0["title"]!] }]
                }
                return ok(["repos": repos, "needs_you": repos.reduce(0) { $0 + ($1["needs_you"] as! Int) }])
            case "queue_list":
                let of = repos[cwd] ?? ([], [])
                return ok(["root": cwd, "default_branch": "main", "items": of.items, "stacks": of.stacks,
                           "proposals": proposals[cwd] ?? [], "errors": []])
            case "queue_status": return ok(["running": true, "sandboxed": true, "gh": true, "max_running": 4, "busy": 1])
            case "queue_show":
                guard let item = repos[cwd]?.items.first(where: { $0["id"] as? String == request["id"] as? String }) else {
                    return ["ok": false, "error": "No such item in \(cwd)"]
                }
                return ok(["item": item])
            case "queue_template": return ok(["file": cwd + "/.cortland/queue/new.md"])
            default: return ok([:])
            }
        }
    }

    @MainActor
    private final class Spy: QueuePanelDelegate {
        var files: [String] = []
        var agents: [String] = []
        func queuePanel(openFile path: String) { files.append(path) }
        func queuePanel(openDiff worktree: String, base: String) {}
        func queuePanel(goToPane paneID: UUID) {}
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) { agents.append(directory) }
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool { true }
    }

    private var windows: [NSWindow] = []
    private var keep: [AnyObject] = []
    private var configPath = ""
    private let clock = ISO8601DateFormatter().date(from: "2026-12-28T12:00:00Z")!

    override func setUp() async throws {
        configPath = NSTemporaryDirectory() + "queue-all-\(UUID().uuidString).toml"
        try "[queue]\nenabled = true\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        QueueScope.shared = QueueScope(configPath: configPath)
    }

    override func tearDown() async throws {
        // A panel a test's own closures still hold asks for nothing more.
        keep.forEach { ($0 as? QueueHostViewController)?.setActive(false) }
        keep.forEach { ($0 as? SidebarContainerView)?.setQueueEnabled(false) }
        windows.forEach { $0.orderOut(nil) }
        windows = []
        keep = []
        QueueScope.shared = QueueScope()
        try? FileManager.default.removeItem(atPath: configPath)
    }

    private func daemon() -> Daemon {
        let d = Daemon()
        keep.append(d)
        func step(_ text: String, _ since: String, _ round: Int = 1) -> Object {
            ["text": text, "since": "2026-12-28T\(since):00Z", "began": "2026-12-28T\(since):00Z", "round": round]
        }
        func item(_ id: String, _ title: String, _ state: String, _ more: Object = [:]) -> Object {
            more.merging(["id": id, "title": title, "state": state]) { $1 }
        }
        let linux = [
            item("qtim1", "Queue drawer timeline", "checking", ["step": step("Running the checks", "11:56")]),
            item("qsig1", "Sign-in message", "running", ["step": step("Fixing what the reviewer found", "11:40", 3)]),
            item("qrea1", "Tidy the logs", "ready"), item("qrea2", "Faster start", "ready"), item("qrea3", "New icon", "ready"),
            item("qdra1", "Dark mode", "draft"),
        ]
        let question: Object = ["blocked_kind": "question", "question": "Which separator?", "reason": "Which separator?",
                                "question_at": "2026-12-28T11:50:00Z", "pane": QueueAllTests.pane]
        let orchard = [
            item("qexp1", "Export as CSV", "blocked", question),
            item("qlim1", "Rate limits", "review", ["agent_review": "done", "verdict": "accept", "verdict_label": "Accept", "checks": "pass"]),
        ]
        let titles = ["Outline", "Write the first chapters", "Diagrams", "Index", "Proofread"]
        let ids = ["qone1", "qtwo1", "qthr1", "qfou1", "qfiv1"]
        let states = ["done", "running", "draft", "draft", "draft"]
        let book = zip(ids, zip(titles, states)).map { id, of in
            item(id, of.0, of.1, ["stack": "sbook"].merging(id == "qtwo1" ? ["step": step("Working", "11:48")] : [:]) { $1 })
        }
        d.repos = [
            QueueAllTests.linux: (linux, []), QueueAllTests.orchard: (orchard, []),
            QueueAllTests.handbook: (book, [["id": "sbook", "title": "Handbook", "items": ids]]),
        ]
        d.entries = [
            QueueAllTests.linux: linux,
            QueueAllTests.orchard: [
                orchard[0].merging(["needs": ["kind": "question", "text": "Which separator?"]]) { $1 },
                orchard[1].merging(["needs": ["kind": "review", "text": "Approved"]]) { $1 },
            ],
            QueueAllTests.handbook: book.enumerated().dropFirst().map { i, it in
                it.merging(["stack": ["id": "sbook", "title": "Handbook"], "phase": ["number": i + 1, "total": 5]]) { $1 }
            },
        ]
        return d
    }

    /// The panel on `focus`'s queue, All on or off as the switch is.
    private func host(_ d: Daemon, wide: Bool = false, focus: String = linux) -> (QueueHostViewController, Spy) {
        let model = QueuePanelModel(send: d.send, observeEvents: false)
        let overview = QueueOverviewModel(send: d.send)
        model.debounce = 0
        overview.debounce = 0
        model.now = { self.clock }
        overview.now = { self.clock }
        let vc = QueueHostViewController(model: model, overview: overview, inTab: wide), spy = Spy()
        vc.delegate = spy
        keep += [vc, spy]
        show(vc, size: NSSize(width: wide ? 1000 : 300, height: 520))
        model.follow(directory: focus, paneId: "")
        vc.setActive(true)
        settle(vc.view)
        return (vc, spy)
    }

    private func show(_ vc: NSViewController, size: NSSize) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
    }

    private func settle(_ view: NSView) {
        for _ in 0..<4 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
    }

    private func focus(_ vc: QueueHostViewController, _ root: String) {
        vc.here.model.follow(directory: root, paneId: UUID().uuidString)
        settle(vc.view)
    }

    private func visible<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        SidebarPanelFixtures.all(view, type).filter { !$0.isHiddenOrHasHiddenAncestor }
    }
    private func texts(_ view: NSView) -> [String] { visible(view, NSTextField.self).map(\.stringValue).filter { !$0.isEmpty } }
    private func row(_ vc: QueueHostViewController, _ id: String) throws -> QueueAllRow {
        try XCTUnwrap(visible(vc.view, QueueAllRow.self).first { $0.entry.id == id }, "no entry \(id)")
    }
    private func link(_ vc: QueueHostViewController, _ text: String) throws -> QueueAllLink {
        try XCTUnwrap(visible(vc.view, QueueAllLink.self).first { $0.label.stringValue == text }, "no line \(text)")
    }
    private func button(_ view: NSView, _ title: String) throws -> QueueActionButton {
        try XCTUnwrap(visible(view, QueueActionButton.self).first { $0.title == title }, "no button \(title)")
    }
    private func click(_ view: NSView) { XCTAssertTrue(view.accessibilityPerformPress()) }
    private func press(_ vc: QueueHostViewController, _ button: QueueActionButton) {
        button.onClick?()
        settle(vc.view)
    }

    private func save(_ view: NSView, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-all")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        view.wantsLayer = true
        if view.layer?.backgroundColor == nil { view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor }
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    // MARK: - The bar

    func test_allListsEveryRepository() throws {
        for wide in [false, true] {
            QueueScope.shared.set(false)
            let d = daemon()
            let (vc, _) = host(d, wide: wide)
            XCTAssertEqual(d.of("queue_overview").count, 0, "This repo asks for its own queue only")
            XCTAssertEqual(vc.repoName, "cortland-linux")
            vc.pick(all: true)
            settle(vc.view)
            XCTAssertEqual(visible(vc.view, QueueAllLink.self).map(\.label.stringValue),
                           ["cortland-linux", "3 waiting · 1 draft", "handbook", "orchard-api"])
            let rows = visible(vc.view, QueueAllRow.self)
            XCTAssertEqual(rows.map(\.entry.title), ["Queue drawer timeline", "Sign-in message", "Write the first chapters",
                                                     "Export as CSV", "Rate limits"])
            XCTAssertEqual(rows.map(\.entry.status), ["Running the checks · 4m", "Fixing what the reviewer found · round 3",
                                                      "Working · 12m", "Needs your answer", "Needs your review"])
            XCTAssertEqual(rows.map { visible($0, NSButton.self).map(\.title) }, [[], [], [], ["Answer\u{2026}"], ["Review"]])
            XCTAssertTrue(texts(rows[2]).contains("2 of 5"))
            for row in rows {
                XCTAssertGreaterThan(row.frame.height, 20)
                for part in row.subviews where !part.isHidden {
                    XCTAssertTrue(row.bounds.insetBy(dx: -1, dy: -1).contains(part.frame), "\(row.entry.title): \(part.frame) in \(row.bounds)")
                }
            }
            XCTAssertEqual(vc.repoName, "")
            XCTAssertEqual(vc.overview.needsText, "2 need you")
            if wide {
                XCTAssertTrue(texts(vc.view).contains("2 need you"))
                XCTAssertEqual(visible(vc.view, QueueScopeSwitch.self).map(\.all), [true])
            }
            try save(vc.view, "all-content-\(wide ? "wide" : "narrow")")

            // A repository's queue in the list's place, and back.
            click(try link(vc, "3 waiting · 1 draft"))
            settle(vc.view)
            XCTAssertEqual(vc.repo, Self.linux)
            XCTAssertEqual(vc.repoName, "cortland-linux")
            XCTAssertTrue(visible(vc.view, QueueAllRow.self).isEmpty)
            XCTAssertTrue(texts(vc.view).contains("Tidy the logs"))
            if wide { XCTAssertEqual(visible(vc.view, QueueScopeSwitch.self).map(\.all), [true], "All stays lit") }
            vc.pick(all: true)
            settle(vc.view)
            XCTAssertEqual(visible(vc.view, QueueAllRow.self).count, 5)
            vc.pick(all: false)
            settle(vc.view)
            XCTAssertEqual(vc.repoName, "cortland-linux")
            XCTAssertTrue(vc.here.view.superview === vc.view)
        }
    }

    func test_allActsInTheItemsOwnRepository() throws {
        for wide in [false, true] {
            QueueScope.shared.set(true)
            let d = daemon()
            let (vc, _) = host(d, wide: wide)
            try press(vc, button(row(vc, "qexp1"), "Answer\u{2026}"))
            let panel = try XCTUnwrap(vc.opened[Self.orchard])
            XCTAssertEqual(panel.drawerId, "qexp1")
            focus(vc, Self.handbook)
            let box = try XCTUnwrap(panel.answerBox)
            box.textView.string = "Semicolons"
            focus(vc, Self.linux)
            panel.sendAnswer()
            settle(vc.view)
            let sent = try XCTUnwrap(d.of("pane_message").first)
            XCTAssertEqual(d.of("pane_message").count, 1)
            XCTAssertEqual(sent["pane_id"] as? String, Self.pane)
            XCTAssertEqual(sent["text"] as? String, "Semicolons")

            // A review, sent back with the focus elsewhere before its sheet is closed, then accepted.
            try press(vc, button(row(vc, "qlim1"), "Review"))
            XCTAssertEqual(panel.drawerId, "qlim1")
            var close: ((String?) -> Void)?
            panel.askFeedback = { _, _, _, done in close = done }
            panel.sendBack("qlim1", in: Self.orchard)
            focus(vc, Self.handbook)
            try XCTUnwrap(close)("Not yet")
            settle(vc.view)
            XCTAssertEqual(d.of("queue_send_back").map { $0["cwd"] as? String }, [Self.orchard])
            focus(vc, Self.linux)
            try press(vc, button(panel.view, "Accept"))
            XCTAssertEqual(d.of("queue_accept").map { $0["cwd"] as? String }, [Self.orchard])
            XCTAssertEqual(d.of("queue_accept").map { $0["id"] as? String }, ["qlim1"])
            for r in d.asked where ["qexp1", "qlim1"].contains(r["id"] as? String ?? "") {
                XCTAssertEqual(r["cwd"] as? String, Self.orchard, "\(r)")
            }
        }
    }

    /// This repo: the focus moves on while an action's dialog or answer is out.
    func test_thisRepoActsInTheRepositoryOfWhatWasClicked() throws {
        let d = daemon()
        let (vc, _) = host(d, focus: Self.orchard)
        let here = vc.here
        here.say = { _, _ in }
        here.askText = { [unowned here] _, _, _ in
            here.model.follow(directory: Self.linux, paneId: "")
            here.model.refresh()
            return "Smaller"
        }
        here.changeProposal("p1")
        XCTAssertEqual(here.model.root, Self.linux)
        XCTAssertEqual(d.of("queue_proposal_change").map { $0["cwd"] as? String }, [Self.orchard])
        // The queue shown is still the last one's while the next one's is read.
        d.held = ["queue_list"]
        focus(vc, Self.handbook)
        XCTAssertEqual(here.model.root, Self.linux)
        here.act("queue_accept", "qtim1")
        here.act("queue_ready", "qdra1")
        here.publish(["action": "queue_stack_pr", "id": "qtim1"])
        here.assignLead("qtim1", pane: "none")
        for action in ["queue_accept", "queue_ready", "queue_stack_pr", "queue_set_lead"] {
            XCTAssertEqual(d.of(action).map { $0["cwd"] as? String }, [Self.linux], action)
        }
        here.addItem()
        XCTAssertEqual(d.of("queue_template").map { $0["cwd"] as? String }, [Self.handbook], "adding is for the focused pane's")
    }

    func test_allSitsStillAsTheFocusChanges() throws {
        QueueScope.shared.set(true)
        let d = daemon()
        d.entries[Self.linux]! += (0..<12).map { ["id": "qmor\($0)", "title": "More \($0)", "state": "running"] }
        let (vc, _) = host(d)
        let scroll = try XCTUnwrap(visible(vc.list.view, NSScrollView.self).first)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        settle(vc.view)
        XCTAssertEqual(scroll.contentView.bounds.minY, 120)
        let before = visible(vc.view, QueueAllRow.self).map(ObjectIdentifier.init), asked = d.of("queue_overview").count
        for root in [Self.orchard, Self.handbook, Self.linux] { focus(vc, root) }
        XCTAssertEqual(visible(vc.view, QueueAllRow.self).map(ObjectIdentifier.init), before)
        XCTAssertEqual(scroll.contentView.bounds.minY, 120)
        XCTAssertEqual(d.of("queue_overview").count, asked, "the focus asks for nothing")
        // A change elsewhere rebuilds the list where it is.
        d.entries[Self.orchard]![0]["title"] = "Export as TSV"
        vc.overview.scheduleRefresh()
        settle(vc.view)
        XCTAssertTrue(texts(vc.view).contains("Export as TSV"))
        XCTAssertEqual(scroll.contentView.bounds.minY, 120)

        // The drawer over it stays, and so does one repository's queue.
        click(try row(vc, "qlim1"))
        settle(vc.view)
        focus(vc, Self.handbook)
        XCTAssertEqual(vc.over, Self.orchard)
        XCTAssertEqual(vc.opened[Self.orchard]?.drawerId, "qlim1")
        vc.cancelOperation(nil)
        settle(vc.view)
        XCTAssertEqual(vc.over, "")
        XCTAssertEqual(scroll.contentView.bounds.minY, 120)
        click(try link(vc, "orchard-api"))
        settle(vc.view)
        focus(vc, Self.linux)
        XCTAssertEqual(vc.repo, Self.orchard)
        XCTAssertEqual(vc.repoName, "orchard-api")
        XCTAssertEqual(vc.opened[Self.orchard]?.model.root, Self.orchard)
        // Esc closes its drawer, and leaves its queue.
        vc.openItem(Self.orchard, "qlim1")
        XCTAssertEqual(vc.opened[Self.orchard]?.drawerId, "qlim1")
        vc.cancelOperation(nil)
        XCTAssertNil(vc.opened[Self.orchard]?.drawerId)
        XCTAssertEqual(vc.repo, Self.orchard)
        // This repo follows the focus again.
        vc.pick(all: false)
        settle(vc.view)
        XCTAssertEqual(vc.repoName, "cortland-linux")
    }

    func test_allDropsARepositoryWithNothingOpen() throws {
        QueueScope.shared.set(true)
        let d = daemon()
        let (vc, _) = host(d)
        click(try row(vc, "qlim1"))
        settle(vc.view)
        XCTAssertEqual(vc.over, Self.orchard)
        d.entries[Self.orchard] = []
        NotificationCenter.default.post(name: .queueChanged, object: Self.orchard)
        settle(vc.view)
        XCTAssertFalse(texts(vc.view).contains("orchard-api"))
        XCTAssertEqual(vc.over, "")
        XCTAssertNil(vc.opened[Self.orchard]?.drawerId)
        XCTAssertEqual(vc.overview.needsText, "")
        // cortlandd doesn't answer: the list stays, and says so.
        d.fails["queue_overview"] = "The queue is off."
        vc.overview.scheduleRefresh()
        settle(vc.view)
        XCTAssertTrue(texts(vc.view).contains("The queue is off."))
        XCTAssertEqual(visible(vc.view, QueueAllRow.self).count, 3)
    }

    func test_allWithNothingOpen() throws {
        QueueScope.shared.set(true)
        let d = daemon()
        d.entries = [:]
        let (vc, spy) = host(d, focus: Self.linux)
        XCTAssertEqual(texts(vc.view), ["Nothing is open in any repository."])
        focus(vc, Self.orchard)
        try press(vc, button(vc.view, "Plan work with an agent"))
        try press(vc, button(vc.view, "+ Add item"))
        XCTAssertEqual(spy.agents, [Self.orchard])
        XCTAssertEqual(d.of("queue_template").map { $0["cwd"] as? String }, [Self.orchard])
        XCTAssertEqual(spy.files, [Self.orchard + "/.cortland/queue/new.md"])
        // Why it couldn't is said in the list.
        d.fails["queue_template"] = "Not a git repository."
        try press(vc, button(vc.view, "+ Add item"))
        XCTAssertTrue(texts(vc.view).contains("Not a git repository."))
    }

    func test_allIsKeptAfterARestart() throws {
        let d = daemon()
        let (sidebar, _) = host(d)
        let (tab, _) = host(d, wide: true)
        for on in [true, false] {
            sidebar.pick(all: on)
            settle(sidebar.view)
            settle(tab.view)
            XCTAssertEqual(tab.showsList, on, "the tab shares the switch")
            let again = QueueScope(configPath: configPath)
            again.take(Config.load(from: configPath))
            XCTAssertEqual(again.all, on)
        }
    }

    func test_addItemWhileHiddenIsForTheFocusedPane() throws {
        QueueScope.shared.set(true)
        let d = daemon()
        let (vc, spy) = host(d)
        click(try link(vc, "orchard-api"))
        settle(vc.view)
        vc.setActive(false)
        focus(vc, Self.handbook)
        vc.here.addItem()
        QueueScope.shared.set(false)
        focus(vc, Self.linux)
        vc.here.addItem()
        XCTAssertEqual(d.of("queue_template").map { $0["cwd"] as? String }, [Self.handbook, Self.linux])
        XCTAssertEqual(spy.files.count, 2)
    }

    // MARK: - Around the list

    /// A closed tab leaves nothing behind that still asks cortlandd.
    func test_aClosedPanelIsLetGo() throws {
        let d = daemon()
        weak var gone: QueueHostViewController?
        weak var its: QueuePanelViewController?
        try autoreleasepool {
            let (vc, _) = host(d, wide: true)
            gone = vc
            vc.pick(all: true)
            settle(vc.view)
            try press(vc, button(row(vc, "qexp1"), "Answer\u{2026}"))
            its = vc.opened[Self.orchard]
            XCTAssertNotNil(its)
            click(try link(vc, "handbook"))
            settle(vc.view)
            vc.setActive(false)
            windows.forEach { $0.contentViewController = nil }
            windows = []
            keep = [d]
        }
        for _ in 0..<5 { autoreleasepool { settle(NSView()) } }
        XCTAssertNil(gone)
        XCTAssertNil(its)
    }

    /// What an action came to is said, though its panel is under the list or gone from it.
    func test_aFailureIsSaidInTheList() throws {
        QueueScope.shared.set(true)
        let d = daemon()
        let (vc, _) = host(d, wide: true)
        try press(vc, button(row(vc, "qlim1"), "Review"))
        d.fails["queue_accept"] = "The branch moved."
        d.held = ["queue_accept"]
        try press(vc, button(XCTUnwrap(vc.opened[Self.orchard]).view, "Accept"))
        vc.cancelOperation(nil)
        d.release()
        settle(vc.view)
        XCTAssertTrue(texts(vc.view).contains("The branch moved."))
        // An entry that went between the list and the click.
        d.repos[Self.linux] = ([], [])
        click(try row(vc, "qtim1"))
        settle(vc.view)
        XCTAssertTrue(texts(vc.view).contains("That isn't open any more."))
        XCTAssertEqual(vc.over, "")
    }

    /// At full width the list beside the drawer still takes clicks.
    func test_theListTakesClicksBesideTheDrawer() throws {
        QueueScope.shared.set(true)
        let d = daemon()
        let (vc, _) = host(d, wide: true)
        click(try row(vc, "qlim1"))
        settle(vc.view)
        let other = try row(vc, "qtim1")
        let at = other.convert(NSPoint(x: 40, y: other.bounds.midY), to: vc.view.superview)
        let hit = try XCTUnwrap(vc.view.hitTest(at))
        XCTAssertTrue(hit.isDescendant(of: other), "\(hit)")
        let drawer = vc.view.convert(NSPoint(x: vc.view.bounds.maxX - 60, y: vc.view.bounds.midY), to: vc.view.superview)
        XCTAssertTrue(try XCTUnwrap(vc.view.hitTest(drawer)).isDescendant(of: XCTUnwrap(vc.opened[Self.orchard]).view))
    }

    /// The switch's row under the title, the same in both modes; the badge follows the mode.
    func test_theSidebarsHeaderAndBadge() throws {
        final class Badge: NSObject, SidebarContainerDelegate {
            var count = 0
            func sidebarContainer(_ container: SidebarContainerView, queueAttentionChanged count: Int) { self.count = count }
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
        let d = daemon(), badge = Badge()
        let long = "/r/a-repository-with-quite-a-long-name-of-its-own"
        d.repos[long] = ([], [])
        let sidebar = SidebarContainerView(frame: NSRect(x: 0, y: 0, width: 300, height: 520))
        keep += [sidebar, badge]
        sidebar.delegate = badge
        sidebar.queueModel.send = d.send
        sidebar.queueOverview.send = d.send
        sidebar.queueModel.now = { self.clock }
        sidebar.queueOverview.now = { self.clock }
        let holder = NSViewController()
        holder.view = sidebar
        show(holder, size: NSSize(width: 300, height: 520))
        sidebar.updateFileTree(path: Self.linux, paneID: "")
        sidebar.setQueueEnabled(true)
        sidebar.setVisible(true)
        sidebar.showPanel(.queue)
        func wait(_ what: String, _ condition: () -> Bool) {
            let deadline = Date() + 5
            while !condition() && Date() < deadline { settle(sidebar) }
            XCTAssertTrue(condition(), what)
        }
        wait("This repo's queue") { sidebar.queueModel.root == Self.linux }
        settle(sidebar)
        let zwitch = try XCTUnwrap(visible(sidebar, QueueScopeSwitch.self).first), was = zwitch.frame
        let host = try XCTUnwrap(sidebar.queueHost), body = host.view.frame, bodyIn = host.view.superview?.frame
        XCTAssertEqual(zwitch.frame.width, 276, "the panel's width, with the header's side margins")
        XCTAssertEqual(zwitch.frame.height, 24)
        let sides = visible(zwitch, QueueScopeSwitch.Side.self)
        XCTAssertEqual(sides.map(\.frame.width), [138, 138])
        XCTAssertEqual(sides.map(\.isOn), [true, false])
        XCTAssertEqual(badge.count, 0)
        XCTAssertTrue(texts(sidebar).contains("cortland-linux"))
        try save(sidebar, "sidebar-this-repo")

        click(sides[1])
        wait("the badge counts every repository") { badge.count == 2 }
        settle(sidebar)
        XCTAssertEqual(sides.map(\.isOn), [false, true])
        XCTAssertTrue(texts(sidebar).contains("2 need you"))
        XCTAssertEqual(zwitch.frame, was)
        XCTAssertEqual(host.view.frame, body)
        XCTAssertEqual(host.view.superview?.frame, bodyIn)
        try save(sidebar, "sidebar-all")
        click(try row(host, "qexp1"))
        wait("its drawer") { host.opened[Self.orchard]?.drawerId == "qexp1" }
        settle(sidebar)
        try save(sidebar, "sidebar-all-answer")
        host.cancelOperation(nil)
        click(try link(host, "orchard-api"))
        wait("its queue") { host.opened[Self.orchard]?.model.root == Self.orchard }
        settle(sidebar)
        XCTAssertFalse(texts(sidebar).contains("2 need you"))
        XCTAssertEqual(sides.map(\.isOn), [false, true], "All stays lit")
        try save(sidebar, "sidebar-all-one-repo")
        // A queue item's header goes to it here, whichever repository it's in.
        sidebar.openQueueItem("qtwo1", root: Self.handbook, showPanel: {}, openTab: {
            XCTFail("no tab needed")
            return nil
        })
        wait("the item's drawer") { host.opened[Self.handbook]?.drawerId == "qtwo1" }

        click(sides[0])
        sidebar.updateFileTree(path: long, paneID: "")
        wait("This repo follows the focus") { sidebar.queueModel.root == long }
        settle(sidebar)
        XCTAssertEqual(badge.count, 0)
        let name = try XCTUnwrap(visible(sidebar, NSTextField.self).first { $0.stringValue == "a-repository-with-quite-a-long-name-of-its-own" })
        XCTAssertEqual(name.lineBreakMode, .byTruncatingMiddle)
        XCTAssertEqual(name.toolTip, name.stringValue)
        XCTAssertLessThan(name.frame.maxX, 300 - 28)
        sidebar.showPanel(.agents)
        settle(sidebar)
        XCTAssertTrue(visible(sidebar, QueueScopeSwitch.self).isEmpty)
    }

    /// The whole panel at full width, for the evidence.
    func test_fullWidthPictures() throws {
        let d = daemon()
        let (vc, _) = host(d, wide: true)
        try save(vc.view, "wide-this-repo")
        let zwitch = try XCTUnwrap(visible(vc.view, QueueScopeSwitch.self).first)
        let was = zwitch.convert(zwitch.bounds, to: vc.view)
        vc.pick(all: true)
        settle(vc.view)
        let now = try XCTUnwrap(visible(vc.view, QueueScopeSwitch.self).first)
        XCTAssertEqual(now.convert(now.bounds, to: vc.view), was, "switching moves nothing")
        try save(vc.view, "wide-all")
        try press(vc, button(row(vc, "qlim1"), "Review"))
        try save(vc.view, "wide-all-review")
    }
}
