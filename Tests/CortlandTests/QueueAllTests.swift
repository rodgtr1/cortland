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
        /// What the list knew of a PR before, by unit (queue_overview's `known`).
        var known: [String: Object] = [:]
        /// The list isn't told of a change: queue_overview answers as it last did.
        var quiet = false
        private var overview: Object = [:]
        /// What queue_stack_pr answers.
        var pushed: Object = [:]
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

        private func prs(_ root: String) -> [Object] {
            (repos[root]?.stacks ?? []).compactMap { s in
                guard let id = s["id"] as? String, let view = s["integration"] as? Object, let pr = view["pr"] else { return nil }
                var p: Object = ["id": id, "title": s["title"]!, "loose": s["loose"] ?? false, "pr": pr, "integration": view]
                p["known"] = known[id]
                return p
            }
        }

        /// Accepted work with no PR.
        private func ready(_ root: String) -> [Object] {
            (repos[root]?.stacks ?? []).compactMap { s in
                guard let view = s["integration"] as? Object, view["pr"] == nil else { return nil }
                return ["id": s["id"]!, "title": s["title"]!, "loose": s["loose"] ?? false, "text": "2 phases accepted", "integration": view]
            }
        }

        private func answer(_ action: String, _ cwd: String, _ request: Object) -> Object {
            if let error = fails[action] { return ["ok": false, "error": error] }
            func ok(_ result: Object) -> Object { ["ok": true, "result": result] }
            switch action {
            case "queue_overview":
                let shown = entries.keys.sorted { ($0 as NSString).lastPathComponent < ($1 as NSString).lastPathComponent }
                    .filter { !entries[$0]!.isEmpty || !(proposals[$0] ?? []).isEmpty || !prs($0).isEmpty }
                if quiet { return ok(overview) }
                let repos: [Object] = shown.map { root in
                    let needs = entries[root]!.filter { $0["needs"] != nil }.count + (proposals[root]?.count ?? 0) + ready(root).count
                    return ["root": root, "label": (root as NSString).lastPathComponent, "items": entries[root]!, "needs_you": needs, "prs": prs(root), "ready": ready(root),
                            "proposals": (proposals[root] ?? []).map { ["id": $0["id"]!, "title": $0["title"]!] }]
                }
                overview = ["repos": repos, "needs_you": repos.reduce(0) { $0 + ($1["needs_you"] as! Int) }]
                return ok(overview)
            case "queue_list":
                let of = repos[cwd] ?? ([], [])
                return ok(["root": cwd, "default_branch": "main", "items": of.items, "stacks": of.stacks,
                           "proposals": proposals[cwd] ?? [], "errors": []])
            case "queue_status": return ok(["running": true, "sandboxed": true, "gh": true, "max_running": 4, "busy": 1])
            case "queue_show":
                guard let item = repos[cwd]?.items.first(where: { $0["id"] as? String == request["id"] as? String }) else {
                    return ["ok": false, "error": "No such item in \(cwd)"]
                }
                let view = repos[cwd]?.stacks.first { ($0["items"] as? [String])?.contains(item["id"] as? String ?? "") == true }?["integration"]
                return ok(["item": view.map { item.merging(["integration": $0]) { $1 } } ?? item])
            case "queue_template": return ok(["file": cwd + "/.cortland/queue/new.md"])
            case "queue_stack_pr": return ok(pushed)
            case "queue_start_fix": return ok(["existing": true, "pane": QueueAllTests.pane])
            default: return ok([:])
            }
        }
    }

    /// An open PR of an accepted loose item, and what its view says beside that.
    private func addPr(_ d: Daemon, _ root: String, _ id: String, _ title: String, _ n: Int, _ says: Object = [:]) {
        d.repos[root]!.items.append(["id": id, "title": title, "state": "done"])
        d.repos[root]!.stacks.append([
            "id": id, "title": title, "items": [id], "loose": true,
            "ready": ["branch": "queue/" + id, "base": "main", "exists": true, "phases": [["id": id, "label": title, "accepted_by": "you"]]],
            "integration": ["unit": id, "kind": "loose", "title": title, "status": "published", "next_action": "none",
                            "accepted": ["commit": "f00dfeed"], "base": ["onto": "main"], "pr": Self.pr(n)].merging(says) { $1 },
        ])
    }

    /// A stack of two phases, both accepted, with no PR, and what its view says.
    private func addAccepted(_ d: Daemon, _ root: String, _ sid: String, _ title: String, _ says: Object = [:]) {
        let ids = ["q" + sid.dropFirst().prefix(3) + "2", "q" + sid.dropFirst().prefix(3) + "3"], names = ["Read the file", "Show the rows"]
        for (id, name) in zip(ids, names) { d.repos[root]!.items.append(["id": id, "title": name, "state": "done", "stack": sid]) }
        let phases = zip(ids, names).enumerated().map { i, of in ["id": of.0, "label": "\(i + 1) · \(of.1)", "accepted_by": "you"] }
        d.repos[root]!.stacks.append([
            "id": sid, "title": title, "items": ids, "ready": ["branch": "queue/x", "base": "main", "exists": true, "phases": phases],
            "integration": ["unit": sid, "kind": "stack", "title": title, "status": "not_published", "next_action": "open_pr",
                            "reason": "queue/x isn't on a PR yet", "base": ["onto": "main"],
                            "accepted": ["commit": "f00dfeed", "branch": "queue/x"]].merging(says) { $1 },
        ])
    }

    private static func pr(_ n: Int, _ check: String = "", _ state: String = "", _ more: Object = [:], stopped: String = "") -> Object {
        var o: Object = ["url": "https://example.invalid/pull/\(n)", "number": n, "state": "OPEN", "base": "main", "head": "f00dfeed",
                         "branch": "queue/x", "merge_state": "CLEAN", "mergeable": "MERGEABLE"]
        if !check.isEmpty {
            var c: Object = ["name": check, "state": state]
            if !stopped.isEmpty { c["stopped"] = stopped }
            o["ci"] = ["state": state, "checks": [c]]
        }
        return o.merging(more) { $1 }
    }

    /// Its view says this too from now on.
    private func say(_ d: Daemon, _ root: String, _ id: String, _ says: Object) {
        let i = d.repos[root]!.stacks.firstIndex { $0["id"] as? String == id }!
        d.repos[root]!.stacks[i]["integration"] = (d.repos[root]!.stacks[i]["integration"] as! Object).merging(says) { $1 }
    }

    private func changed(_ vc: QueueHostViewController, _ root: String) {
        NotificationCenter.default.post(name: .queueChanged, object: root)
        settle(vc.view)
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
    private func host(_ d: Daemon, wide: Bool = false, focus: String = linux, height: CGFloat = 520) -> (QueueHostViewController, Spy) {
        let model = QueuePanelModel(send: d.send, observeEvents: false)
        let overview = QueueOverviewModel(send: d.send)
        model.debounce = 0
        overview.debounce = 0
        model.now = { self.clock }
        overview.now = { self.clock }
        let vc = QueueHostViewController(model: model, overview: overview, inTab: wide), spy = Spy()
        vc.delegate = spy
        keep += [vc, spy]
        show(vc, size: NSSize(width: wide ? 1000 : 300, height: height))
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

    /// Each open PR is an entry with its card's headline and button, and View PR
    /// once; one that can't be asked about says what it last did, and when.
    func test_allHasEachOpenPr() throws {
        for wide in [false, true] {
            QueueScope.shared.set(true)
            let d = daemon()
            addPr(d, Self.linux, "qrel1", "Release notes", 37, ["pr": Self.pr(37, "app-tests", "fail")])
            addPr(d, Self.linux, "qkey1", "Shortcuts", 38, ["pr": Self.pr(38, "app-tests", "pending")])
            addPr(d, Self.orchard, "qlog1", "Request log", 12, ["pr": Self.pr(12, "build", "pass", ["merge_state": "BLOCKED"])])
            addPr(d, Self.orchard, "qkeys", "API keys", 13,
                  ["pr": Self.pr(13, "build", "pass", ["merge_state": "DIRTY", "mergeable": "CONFLICTING"])])
            addPr(d, Self.handbook, "qidx1", "New index", 5,
                  ["status": "unknown", "next_action": "refresh", "reason": "GitHub can't be asked", "pr": Self.pr(5)])
            d.known["qidx1"] = ["at": "2026-12-28T09:59:00Z", "integration": [
                "status": "published", "next_action": "none", "accepted": ["commit": "f00dfeed"], "base": ["onto": "main"],
                "pr": Self.pr(5, "spelling", "fail"),
            ]]
            let (vc, _) = host(d, wide: wide, height: 1000)
            var opened: [String] = []
            vc.here.openURL = { opened.append($0.absoluteString) }
            let want = [("qrel1", "PR #37 · Release notes", "CI failed · app-tests", ["Fix with an agent", "View PR"]),
                        ("qkey1", "PR #38 · Shortcuts", "CI running", ["View PR"]),
                        ("qlog1", "PR #12 · Request log", "All checks passed · GitHub blocks the merge", ["View PR"]),
                        ("qkeys", "PR #13 · API keys", "Conflict with main", ["Fix with an agent", "View PR"]),
                        ("qidx1", "PR #5 · New index", "CI failed · spelling", ["Refresh", "View PR"])]
            for (id, title, status, buttons) in want {
                let row = try row(vc, id)
                XCTAssertEqual(row.entry.title, title)
                XCTAssertEqual(row.entry.status, status)
                XCTAssertEqual(visible(row, NSButton.self).map(\.title), buttons)
                XCTAssertEqual(texts(row).contains("Last checked 2h ago"), id == "qidx1")
                if let checked = visible(row, NSTextField.self).first(where: { $0.stringValue.hasPrefix("Last checked") }) {
                    XCTAssertGreaterThanOrEqual(checked.frame.width, checked.intrinsicContentSize.width - 1, "cut short")
                }
                for part in visible(row, NSControl.self) {
                    let at = part.convert(part.bounds, to: row)
                    XCTAssertTrue(row.bounds.insetBy(dx: -1, dy: -1).contains(at), "\(title): \(part) at \(at) in \(row.bounds)")
                }
                // The status is all there.
                let label = try XCTUnwrap(visible(row, NSTextField.self).first { $0.stringValue == status })
                XCTAssertLessThanOrEqual(try XCTUnwrap(label.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 999)).height,
                                         label.frame.height + 1, title)
            }
            XCTAssertEqual(visible(vc.view, QueueAllRow.self).prefix(2).map(\.entry.id), ["qrel1", "qkey1"], "before the items")
            XCTAssertEqual(vc.overview.needsText, "2 need you", "a PR adds nothing")
            try save(vc.view, "all-prs-\(wide ? "wide" : "narrow")")

            try press(vc, button(row(vc, "qrel1"), "View PR"))
            try press(vc, button(row(vc, "qlog1"), "View PR"))
            XCTAssertEqual(opened, ["https://example.invalid/pull/37", "https://example.invalid/pull/12"])
            XCTAssertNil(vc.opened[Self.orchard], "looking at a PR reads no queue")
            // A click opens what its card opens.
            click(try row(vc, "qkeys"))
            settle(vc.view)
            XCTAssertEqual(vc.opened[Self.orchard]?.drawerId, "qkeys")
            vc.cancelOperation(nil)
            // Merged: the entry goes.
            d.repos[Self.handbook]!.stacks.removeLast()
            changed(vc, Self.handbook)
            XCTAssertFalse(visible(vc.view, QueueAllRow.self).contains { $0.entry.id == "qidx1" })
        }
    }

    /// Accepted work with no PR has its card's status and button: the fix is
    /// started in its own repository, then its agent is where to go.
    func test_allSaysAcceptedWorkAsItsCard() throws {
        for wide in [false, true] {
            QueueScope.shared.set(true)
            let d = daemon(), name = wide ? "wide" : "narrow", clash = "Conflict with main · 1 file"
            addAccepted(d, Self.orchard, "simp2", "Import from CSV", ["candidate": [
                "state": "conflict", "headline": clash, "action": "start_fix", "label": "Fix with an agent",
            ]])
            addAccepted(d, Self.handbook, "sgls2", "Glossary")
            addAccepted(d, Self.handbook, "sold2", "Old notes", ["status": "unknown", "next_action": "retry"])
            let (vc, spy) = host(d, wide: wide, height: 760)
            for (id, status, button) in [("simp2", clash, "Fix with an agent"), ("sgls2", "Accepted, ready for a PR", "Open PR"),
                                         ("sold2", "No record of what was accepted", "Review")] {
                let row = try row(vc, id)
                XCTAssertTrue(texts(row).contains(status), "\(texts(row))")
                XCTAssertEqual(visible(row, NSButton.self).map(\.title), [button])
                for part in visible(row, NSControl.self) {
                    let at = part.convert(part.bounds, to: row)
                    XCTAssertTrue(row.bounds.insetBy(dx: -1, dy: -1).contains(at), "\(id): \(part) at \(at) in \(row.bounds)")
                }
            }
            XCTAssertEqual(vc.overview.needsText, "5 need you")
            try save(vc.view, "all-conflict-\(name)")

            d.held = ["queue_start_fix"]
            try press(vc, button(row(vc, "simp2"), "Fix with an agent"))
            XCTAssertEqual(d.of("queue_list").last?["cwd"] as? String, Self.orchard, "read again first")
            XCTAssertEqual(d.of("queue_start_fix").map { $0["cwd"] as? String }, [Self.orchard])
            XCTAssertEqual(d.of("queue_start_fix").map { $0["id"] as? String }, ["simp2"])
            XCTAssertFalse(try button(row(vc, "simp2"), "Checking\u{2026}").isEnabled)
            d.release()
            settle(vc.view)
            d.held = []
            say(d, Self.orchard, "simp2", ["fix_pane": Self.pane])
            changed(vc, Self.orchard)
            XCTAssertTrue(texts(try row(vc, "simp2")).contains(clash))
            spy.panes = []
            try save(vc.view, "all-conflict-agent-\(name)")
            try press(vc, button(row(vc, "simp2"), "Go to agent"))
            XCTAssertEqual(spy.panes.map(\.uuidString), [Self.pane])
            XCTAssertEqual(d.of("queue_start_fix").count, 1)

            // Open PR, for the commit it's shown with.
            d.held = ["queue_stack_pr"]
            try press(vc, button(row(vc, "sgls2"), "Open PR"))
            let sent = try XCTUnwrap(d.of("queue_stack_pr").first)
            XCTAssertEqual([sent["cwd"], sent["id"], sent["expect_commit"], sent["expect_base"]].map { $0 as? String },
                           [Self.handbook, "sgls2", "f00dfeed", "main"])
            XCTAssertFalse(try button(row(vc, "sgls2"), "Opening PR\u{2026}").isEnabled)
            d.release()
            settle(vc.view)

            // It conflicts by now, which the list hasn't heard: nothing is done.
            d.quiet = true
            say(d, Self.handbook, "sgls2", ["candidate": ["state": "conflict", "headline": clash, "action": "start_fix",
                                                          "label": "Fix with an agent"]])
            try press(vc, button(row(vc, "sgls2"), "Open PR"))
            XCTAssertTrue(texts(vc.view).contains("Nothing was done, as it changed meanwhile: \(clash)"), "\(texts(vc.view))")
            XCTAssertEqual(d.of("queue_stack_pr").count, 1)
            // A click, and Review, open the drawer.
            click(try row(vc, "simp2"))
            settle(vc.view)
            XCTAssertEqual(vc.over, Self.orchard)
            XCTAssertNotNil(vc.opened[Self.orchard]?.drawerId)
            vc.cancelOperation(nil)
            try press(vc, button(row(vc, "sold2"), "Review"))
            XCTAssertNotNil(vc.opened[Self.handbook]?.drawerId)
        }
    }

    /// What a fix's agent is doing, under what it's fixing, in All, on its card
    /// and in its drawer. At work, nothing there asks for the person; else Go to
    /// agent is the filled button. It changes with nothing asked of cortlandd.
    func test_aFixsAgentSaysWhatItIsDoing() throws {
        func agent(_ state: String, _ text: String = "", _ since: String = "", ended: Bool = false) -> Object {
            var o: Object = ["state": state]
            if !text.isEmpty { o["text"] = text }
            if !since.isEmpty { o["since"] = "2026-12-28T\(since):00.000Z" }
            if ended { o["ended"] = true }
            return o
        }
        let checks = agent("working", "Running the checks", "11:56"), unknown = agent("unknown")
        let waiting = agent("waiting", "", "11:57", ended: true)
        let says: [(name: String, agent: Object, text: String, fills: Bool)] = [
            ("working", agent("working", "Working", "11:48"), "An agent is fixing it · Working · 12m", false),
            ("tests", agent("working", "Running tests", "11:59"), "An agent is fixing it · Running tests · 1m", false),
            ("checks", checks, "An agent is fixing it · Running the checks · 4m", false),
            ("slot", agent("working", "Waiting for a checks slot", "11:58"), "An agent is fixing it · Waiting for a checks slot · 2m", false),
            ("waiting", waiting, "The fix's agent is waiting for you · 3m", true),
            ("unknown", unknown, "An agent is open on this fix", true),
        ]
        let clash = "Conflict with main · 1 file"
        for wide in [false, true] {
            QueueScope.shared.set(true)
            let d = daemon(), size = wide ? "wide" : "narrow"
            addAccepted(d, Self.orchard, "simp2", "Import from CSV", [
                "candidate": ["state": "conflict", "headline": clash, "action": "start_fix", "label": "Fix with an agent"],
                "fix_pane": Self.pane, "fix_agent": unknown,
            ])
            addPr(d, Self.linux, "qrel1", "Release notes", 37,
                  ["pr": Self.pr(37, "app-tests", "fail"), "fix_pane": Self.pane, "fix_agent": checks])
            let (vc, _) = host(d, wide: wide, height: 900)
            /// As AutomationCoordinator posts cortlandd's event.
            func now(_ root: String, _ unit: String, _ agent: Object) {
                NotificationCenter.default.post(name: .queueDoingChanged, object: root,
                                                userInfo: ["unit": unit, "agent": QueuePanelModel.json(agent)])
                settle(vc.view)
            }
            func line(_ view: NSView) -> String? { visible(view, QueueAgentLine.self).first?.text }
            func pulses(_ view: NSView) -> Bool { visible(view, QueueDotView.self).contains(where: \.pulses) }

            XCTAssertEqual(line(try row(vc, "qrel1")), "An agent is fixing it · Running the checks · 4m")
            XCTAssertTrue(texts(try row(vc, "qrel1")).contains("CI failed · app-tests"))
            XCTAssertEqual(line(try row(vc, "simp2")), "An agent is open on this fix")
            var asked = d.asked.count
            for s in says {
                now(Self.orchard, "simp2", s.agent)
                let row = try row(vc, "simp2")
                XCTAssertEqual(line(row), s.text)
                XCTAssertEqual(try button(row, "Go to agent").isPrimary, s.fills, s.name)
                XCTAssertEqual(pulses(row), !s.fills, s.name)
                let status = try XCTUnwrap(visible(row, NSTextField.self).first { $0.stringValue == clash })
                XCTAssertEqual(status.textColor, s.fills ? AppTheme.warning : AppTheme.primaryText, s.name)
                XCTAssertEqual(visible(row, QueueDotView.self).first { !$0.pulses }?.role, s.fills ? "blocked" : "running", s.name)
                XCTAssertTrue(row.accessibilityLabel()?.contains(s.text) == true)
                for part in visible(row, NSControl.self) {
                    let at = part.convert(part.bounds, to: row)
                    XCTAssertTrue(row.bounds.insetBy(dx: -1, dy: -1).contains(at), "\(s.name): \(part) at \(at) in \(row.bounds)")
                }
                let label = try XCTUnwrap(visible(row, NSTextField.self).first { $0.stringValue == s.text })
                XCTAssertLessThanOrEqual(try XCTUnwrap(label.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 999)).height,
                                         label.frame.height + 1, "\(s.name) is cut short")
                try save(vc.view, "fix-agent-all-\(s.name)-\(size)")
            }
            // Only its words change: the row stays, and so does a press on it.
            let tests = says[1].agent
            now(Self.orchard, "simp2", tests)
            let kept = try row(vc, "simp2")
            now(Self.orchard, "simp2", checks)
            XCTAssertTrue(try row(vc, "simp2") === kept)
            XCTAssertEqual(line(kept), says[2].text)
            // A worker's isn't a fix's, and another repository's isn't this one's.
            NotificationCenter.default.post(name: .queueDoingChanged, object: Self.orchard, userInfo: ["id": "simp2", "doing": QueuePanelModel.json(tests)])
            now(Self.handbook, "simp2", waiting)
            XCTAssertEqual(line(try row(vc, "simp2")), says[2].text)
            now(Self.orchard, "simp2", [:])
            XCTAssertNil(line(try row(vc, "simp2")), "its pane closed")
            XCTAssertEqual(d.asked.count, asked, "nothing is read again")

            // Its card.
            click(try link(vc, "orchard-api"))
            settle(vc.view)
            let panel = try XCTUnwrap(vc.opened[Self.orchard])
            asked = d.asked.count
            /// The headline above the agent's line.
            func headline(_ view: NSView) -> NSTextField? {
                visible(view, NSTextField.self).last { $0.identifier?.rawValue == "queueNextHeadline" }
            }
            for s in says {
                now(Self.orchard, "simp2", s.agent)
                XCTAssertEqual(visible(panel.view, QueueAgentLine.self).map(\.text), [s.text])
                XCTAssertEqual(headline(panel.view)?.stringValue, clash)
                XCTAssertEqual(headline(panel.view)?.textColor, s.fills ? AppTheme.warning : AppTheme.primaryText, s.name)
                XCTAssertEqual(try button(panel.view, "Go to agent").isPrimary, s.fills, s.name)
                XCTAssertEqual(pulses(panel.view), !s.fills, s.name)
                XCTAssertEqual(visible(panel.view, QueueDotView.self).contains { $0.role == "stack_ready" }, s.fills, "\(s.name): its mark")
                try save(vc.view, "fix-agent-card-\(s.name)-\(size)")
            }
            // Then its drawer.
            panel.openDrawer(panel.needsCardTargetId(["id": .string("simp2"), "role": .string("stack_ready"),
                                                      "ready": .object(["phases": .array([.object(["id": .string("qimp3")])])])]))
            settle(vc.view)
            asked = d.asked.count
            for s in says {
                now(Self.orchard, "simp2", s.agent)
                // At full width its card is beside the drawer.
                XCTAssertEqual(Set(visible(panel.view, QueueAgentLine.self).map(\.text)), [s.text])
                let buttons = visible(panel.view, QueueActionButton.self).filter { $0.title == "Go to agent" }
                XCTAssertEqual(buttons.count, 2, "the card's and the drawer's")
                XCTAssertEqual(buttons.map(\.isPrimary), [s.fills, s.fills], s.name)
                XCTAssertEqual(headline(panel.view)?.textColor, s.fills ? AppTheme.warning : AppTheme.primaryText, s.name)
                try save(vc.view, "fix-agent-drawer-\(s.name)-\(size)")
            }
            XCTAssertEqual(d.asked.count, asked, "nothing is read again")

            // Commits, while it's still at it, then not.
            now(Self.orchard, "simp2", checks)
            say(d, Self.orchard, "simp2", ["candidate": [:] as Object, "status": "fix_commits",
                                           "fix": ["tip": "beef", "commits": 1, "text": "1 new commit from your fix"] as Object])
            changed(vc, Self.orchard)
            panel.model.refresh()
            settle(vc.view)
            let still = "The fix's agent is still working · Running the checks · 4m"
            XCTAssertEqual(visible(panel.view, QueueAgentLine.self).map(\.text), [still, still])
            XCTAssertEqual(headline(panel.view)?.stringValue, "1 new commit from your fix")
            let opens = visible(panel.view, QueueActionButton.self).filter { $0.title == "Open PR" }
            XCTAssertEqual(opens.map(\.isPrimary), [true, true])
            try save(vc.view, "fix-agent-drawer-commits-\(size)")
            now(Self.orchard, "simp2", agent("waiting", "", "11:57"))
            XCTAssertEqual(Set(visible(panel.view, QueueAgentLine.self).map(\.text)), ["The fix's agent is waiting for you · 3m"])
            now(Self.orchard, "simp2", waiting)
            XCTAssertEqual(visible(panel.view, QueueAgentLine.self).count, 0, "its turn ended")
            panel.closeDrawer()
            now(Self.orchard, "simp2", checks)
            try save(vc.view, "fix-agent-card-commits-\(size)")

            // cortlandd went, and what it said with it.
            vc.showList()
            settle(vc.view)
            XCTAssertEqual(line(try row(vc, "simp2")), still)
            NotificationCenter.default.post(name: .queueDoingChanged, object: nil)
            settle(vc.view)
            XCTAssertEqual(line(try row(vc, "simp2")), "An agent is open on this fix")
        }
    }

    /// Tests or a build a worker runs itself, as cortlandd has it in the item's
    /// step: on its row and card in its own queue, and in All, with the run's
    /// time. Then it's back to what the step was.
    func test_rowsSayWhenAWorkerRunsTests() throws {
        func run(_ d: Daemon, _ step: Object) {
            let i = d.repos[Self.linux]!.items.firstIndex { $0["id"] as? String == "qsig1" }!
            d.repos[Self.linux]!.items[i]["step"] = step
            let j = d.entries[Self.linux]!.firstIndex { $0["id"] as? String == "qsig1" }!
            d.entries[Self.linux]![j]["step"] = step
        }
        func step(_ text: String, _ since: String) -> Object {
            ["text": text, "since": "2026-12-28T\(since):00Z", "began": "2026-12-28T11:48:00Z", "round": 1]
        }
        let title = "Sign-in message"
        for wide in [false, true] {
            let size = wide ? "wide" : "narrow"
            QueueScope.shared.set(false)
            let d = daemon()
            run(d, step("Working", "11:48"))
            let (vc, _) = host(d, wide: wide)
            func here(_ text: String, _ name: String, _ line: UInt = #line) throws {
                let said = texts(vc.view).filter { $0.contains("Working") || $0.contains("Running tests") || $0.contains("Building") }
                XCTAssertFalse(said.isEmpty, line: line)
                // The sidebar's rows have a step's words without its time, whatever it is.
                let want = wide ? text : text.components(separatedBy: " · ")[0]
                XCTAssertTrue(said.allSatisfy { $0.contains(" · " + want) }, "\(size): \(said)", line: line)
                try save(vc.view, "worker-\(name)-here-\(size)")
            }
            func all(_ text: String, _ name: String, _ line: UInt = #line) throws {
                let row = try XCTUnwrap(visible(vc.view, QueueAllRow.self).first { $0.entry.title == title })
                XCTAssertEqual(row.entry.status, text, line: line)
                XCTAssertTrue(texts(row).contains(text), "\(size): \(texts(row))", line: line)
                try save(vc.view, "worker-\(name)-all-\(size)")
            }
            let says = [("tests", step("Running tests", "11:54"), "Running tests · 6m"), ("build", step("Building", "11:59"), "Building · 1m"),
                        ("working", step("Working", "11:48"), "Working · 12m")]
            try here("Working · 12m", "before")
            for (name, now, text) in says {
                run(d, now)
                vc.here.model.refresh()
                settle(vc.view)
                try here(text, name)
            }
            vc.pick(all: true)
            settle(vc.view)
            for (name, now, text) in says {
                run(d, now)
                changed(vc, Self.linux)
                try all(text, name)
            }
        }
    }

    /// Its button, in a repository that isn't the focused one: that queue is
    /// read again first, the action goes there, and only when it's still the one
    /// shown. An update over someone else's push is confirmed in the drawer.
    func test_allRunsAPrsNextStepInItsOwnRepository() throws {
        for wide in [false, true] {
            QueueScope.shared.set(true)
            let d = daemon(), name = wide ? "wide" : "narrow"
            addPr(d, Self.orchard, "qlog1", "Request log", 12, ["pr": Self.pr(12, "build", "fail", stopped: "cancelled")])
            let (vc, _) = host(d, wide: wide)
            d.held = ["queue_rerun_ci"]
            try press(vc, button(row(vc, "qlog1"), "Re-run CI"))
            XCTAssertEqual(d.of("queue_list").last?["cwd"] as? String, Self.orchard, "read again first")
            XCTAssertEqual(d.of("queue_rerun_ci").map { $0["cwd"] as? String }, [Self.orchard])
            XCTAssertEqual(d.of("queue_rerun_ci").map { $0["id"] as? String }, ["qlog1"])
            XCTAssertFalse(try button(row(vc, "qlog1"), "Re-running CI\u{2026}").isEnabled)
            d.release()
            settle(vc.view)
            XCTAssertTrue(try button(row(vc, "qlog1"), "Re-run CI").isEnabled)
            // Refused: said in the list.
            d.held = []
            d.fails["queue_rerun_ci"] = "GitHub refused: too old to re-run"
            try press(vc, button(row(vc, "qlog1"), "Re-run CI"))
            XCTAssertTrue(texts(vc.view).contains("GitHub refused: too old to re-run"))

            // It conflicts by now, which the list hasn't heard: nothing is done.
            d.quiet = true
            say(d, Self.orchard, "qlog1", ["pr": Self.pr(12, "build", "pass", ["mergeable": "CONFLICTING"])])
            try press(vc, button(row(vc, "qlog1"), "Re-run CI"))
            XCTAssertTrue(texts(vc.view).contains("Nothing was done, as it changed meanwhile: Conflict with main"), "\(texts(vc.view))")
            XCTAssertEqual(d.of("queue_rerun_ci").count, 2)
            XCTAssertEqual(d.of("queue_start_fix").count, 0)
            try save(vc.view, "all-pr-changed-\(name)")
            // Its queue can't be read: nothing is done either.
            d.fails["queue_list"] = "The queue is off."
            try press(vc, button(row(vc, "qlog1"), "Re-run CI"))
            XCTAssertTrue(texts(vc.view).contains("The queue is off."))
            XCTAssertEqual(d.of("queue_rerun_ci").count, 2)
            d.fails = [:]
            d.quiet = false

            // GitHub couldn't be asked: Refresh asks again, there.
            say(d, Self.orchard, "qlog1", ["status": "unknown", "next_action": "refresh"])
            changed(vc, Self.orchard)
            try press(vc, button(row(vc, "qlog1"), "Refresh"))
            let refreshed = d.asked.filter { $0["refresh"] as? Bool == true }
            XCTAssertEqual(refreshed.map { $0["cwd"] as? String }, [Self.orchard])
            XCTAssertEqual(refreshed.map { $0["id"] as? String }, ["qlog1"])

            // Someone else pushed: the preview, then Update PR in the drawer.
            say(d, Self.orchard, "qlog1", ["status": "outstanding", "next_action": "push_to_pr", "external_push": true, "pr": Self.pr(12),
                                               "outstanding": [["id": "qlog1", "kind": "phase", "title": "Request log", "in": "local"]]])
            changed(vc, Self.orchard)
            d.held = ["queue_stack_pr"]
            d.pushed = ["remote_head": "beefcafe", "commit": "f00dfeed", "pr_branch": "queue/qlog1"]
            focus(vc, Self.handbook)
            try press(vc, button(row(vc, "qlog1"), "Preview update"))
            let panel = try XCTUnwrap(vc.opened[Self.orchard])
            XCTAssertEqual(panel.drawerId, "qlog1")
            XCTAssertEqual(d.of("queue_stack_pr").count, 1)
            XCTAssertEqual(d.of("queue_stack_pr").last?["preview"] as? Bool, true)
            XCTAssertEqual(d.of("queue_stack_pr").last?["cwd"] as? String, Self.orchard)
            d.release()
            settle(vc.view)
            XCTAssertEqual(d.of("queue_stack_pr").count, 1, "nothing is pushed before it's confirmed")
            let drawer = try XCTUnwrap(visible(panel.view, QueueActionButton.self).last { $0.title == "Update PR" })
            XCTAssertTrue(texts(panel.view).contains("Update PR would move queue/qlog1 from beefcaf to f00dfee."), "\(texts(panel.view))")
            try save(vc.view, "all-pr-confirm-\(name)")
            press(vc, drawer)
            let sent = try XCTUnwrap(d.of("queue_stack_pr").last)
            XCTAssertEqual(d.of("queue_stack_pr").count, 2)
            XCTAssertNil(sent["preview"])
            XCTAssertEqual(sent["expect_remote"] as? String, "beefcafe")
            XCTAssertEqual(sent["expect_commit"] as? String, "f00dfeed")
            XCTAssertEqual(sent["cwd"] as? String, Self.orchard)
        }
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
