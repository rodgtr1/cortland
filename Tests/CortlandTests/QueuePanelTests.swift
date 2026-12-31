import AppKit
import CortlandCore
import CortlandDaemonProtocol
import UniformTypeIdentifiers
import XCTest
@testable import Cortland

/// mac-parity.md section 7, phase 7: proposed plans in core, the queue
/// panel's view (QueuePanel.view), its model (state, badge, live refresh),
/// the panel's actions and drawer, the rail's Queue icon and badge, and ⌃⇧Q.
@MainActor
final class QueuePanelTests: XCTestCase {
    typealias Object = [String: JSONValue]

    private var dir: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "cortland-qpanel-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
    }

    // MARK: - Proposals in core

    func testProposalIdsAndTheirFile() {
        var draws = [0, 0, 0, 0, 1, 1, 1, 1]
        let id = Queue.newProposalId(taken: { $0 == "paaaa" }, random: { _ in draws.removeFirst() })
        XCTAssertEqual(id, "pbbbb", "a taken id is drawn again")
        XCTAssertTrue(Queue.isProposalId("p7k2m"))
        for bad in ["q7k2m", "p7k2", "p7k2mm", "P7K2M", "p1k2m", "p0k2m"] { XCTAssertFalse(Queue.isProposalId(bad), bad) }
        XCTAssertEqual(Queue.proposalPath("/r/.cortland/queue", "p7k2m"), "/r/.cortland/queue/proposals/p7k2m.json")
    }

    func testSaveLoadListAndRemove() throws {
        let a = QueueProposal(id: "pbbbb", pane: "pane-1", text: "B plan", created: "2026-12-17T10:00:00.000Z")
        let b = QueueProposal(id: "paaaa", text: "A plan", created: "2026-12-17T09:00:00.000Z")
        let c = QueueProposal(id: "pcccc", text: "C plan", created: "2026-12-17T10:00:00.000Z")
        for p in [a, b, c] { XCTAssertNoThrow(try Queue.saveProposal(dir, p).get()) }
        let file = try String(contentsOfFile: Queue.proposalPath(dir, "pbbbb"), encoding: .utf8)
        XCTAssertEqual(file, "{\n  \"created\" : \"2026-12-17T10:00:00.000Z\",\n  \"id\" : \"pbbbb\",\n  \"pane\" : \"pane-1\",\n"
            + "  \"text\" : \"B plan\"\n}\n")
        XCTAssertEqual(try Queue.loadProposal(dir, "pbbbb").get(), a)
        // Oldest first, then by id.
        XCTAssertEqual(Queue.loadProposals(dir).map(\.id), ["paaaa", "pbbbb", "pcccc"])
        XCTAssertTrue(Queue.removeProposal(dir, "pbbbb"))
        XCTAssertFalse(Queue.removeProposal(dir, "pbbbb"))
        XCTAssertEqual(try? Queue.loadProposal(dir, "pbbbb").get(), nil)
        if case .failure(let e) = Queue.loadProposal(dir, "pbbbb") {
            XCTAssertEqual(e.message, "No proposed plan pbbbb (added, discarded or replaced already?)")
        }
        if case .failure(let e) = Queue.saveProposal(dir, QueueProposal(id: "nope", text: "x")) {
            XCTAssertEqual(e.message, "'nope' isn't a proposal id")
        } else {
            XCTFail("an id that isn't a proposal's is refused")
        }
        // An empty plan can't be read.
        XCTAssertNoThrow(try Queue.saveProposal(dir, QueueProposal(id: "pdddd", text: "  \n")).get())
        if case .failure(let e) = Queue.loadProposal(dir, "pdddd") {
            XCTAssertEqual(e.message, "Proposed plan pdddd can't be read")
        } else {
            XCTFail("an empty plan isn't a proposal")
        }
    }

    func testPreviewOfAStackPlan() throws {
        let text = "---\ntitle: Parser\nstack: true\n---\nIntro line.\n\n## Tokens\nworker: codex\nreview_by: claude\n"
            + "done_when: tokens pass\nTokenize.\n\n## Tree\nafter_mode: merged\nsandbox: false\nBuild it.\n"
        let p = try Queue.proposalPreview(QueueProposal(id: "paaaa", pane: "x", text: text, created: "c")).get()
        XCTAssertEqual(p["title"]?.stringValue, "Parser")
        XCTAssertEqual(p["stack"]?.boolValue, true)
        XCTAssertEqual(p["intro"]?.stringValue, "Intro line.\n")
        XCTAssertEqual(p["pane"]?.stringValue, "x")
        let phases = (p["phases"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(phases.map { $0["label"]?.stringValue }, ["1 · Tokens", "2 · Tree"])
        XCTAssertEqual(phases[0]["done_when"]?.stringValue, "tokens pass")
        XCTAssertEqual(phases[0]["suggested"]?.objectValue?["worker"]?.stringValue, "codex")
        XCTAssertEqual(phases[0]["suggested"]?.objectValue?["review_by"]?.stringValue, "claude")
        XCTAssertEqual(phases[1]["after_mode"]?.stringValue, "merged")
        XCTAssertEqual(phases[1]["suggested"]?.objectValue?["sandbox"]?.boolValue, false)
    }

    func testHandsOffModesChoicesAndThePlanningAgent() {
        XCTAssertEqual(Queue.handsOffModes().map(\.key), ["check", "signoff", "overnight"])
        let overnight = Queue.handsOffMode(" Overnight ")
        XCTAssertEqual(overnight?.review, .accept)
        XCTAssertEqual(overnight?.afterMode, .checks)
        XCTAssertEqual(overnight?.ready, true)
        XCTAssertEqual(Queue.handsOffMode("check")?.review, .suggest)
        XCTAssertEqual(Queue.handsOffMode("signoff")?.afterMode, .accept)
        XCTAssertNil(Queue.handsOffMode("lazy"))
        XCTAssertEqual(Queue.defaultHandsOff("accept"), "signoff")
        XCTAssertEqual(Queue.defaultHandsOff("suggest"), "check")
        XCTAssertEqual(Queue.defaultHandsOff(""), "check")
        XCTAssertEqual(Queue.agentChoices(), ["claude --model opus", "claude --model sonnet", "codex",
                                              "agy --model gemini-4-neon-medium -i"])
        XCTAssertEqual(Queue.agentChoices(installed: { $0 == "codex" }), ["codex"])
        let argv = Queue.planAgentArgv("claude --model opus")
        XCTAssertEqual(Array(argv.prefix(3)), ["claude", "--model", "opus"])
        XCTAssertEqual(argv.last, Queue.planBrief())
        XCTAssertTrue(Queue.planBrief().contains("cortland-ctl queue propose (not queue add)"))
        XCTAssertEqual(Queue.planAgentArgv("  ").first, "claude")
    }

    // MARK: - The tracks view

    private func item(_ id: String, _ state: String, title: String? = nil, stack: String = "", extra: Object = [:]) -> JSONValue {
        var o: Object = ["id": .string(id), "state": .string(state), "title": .string(title ?? id)]
        if !stack.isEmpty { o["stack"] = .string(stack) }
        for (k, v) in extra { o[k] = v }
        return .object(o)
    }

    private func stack(_ id: String, _ title: String, _ items: [String]) -> JSONValue {
        .object(["id": .string(id), "title": .string(title), "items": .array(items.map { .string($0) })])
    }

    func testTracksStationsDotsAndProgress() {
        let items = [
            item("q1", "done", title: "One", stack: "s1"),
            item("q2", "running", title: "Two", stack: "s1", extra: ["started": .string("2026-12-17T10:00:00Z")]),
            item("q3", "draft", title: "Three", stack: "s1"),
        ]
        let v = QueuePanel.view(items: items, stacks: [stack("s1", "Parser", ["q1", "q2", "q3"])],
                                nowMs: 1_797_502_200_000, defaultWorker: "claude")
        let tracks = (v["tracks"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(tracks.count, 1)
        let t = tracks[0]
        XCTAssertEqual(t["title"]?.stringValue, "Parser")
        XCTAssertEqual(t["done"]?.intValue, 1)
        XCTAssertEqual(t["total"]?.intValue, 3)
        let stations = (t["stations"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(stations.map { $0["id"]?.stringValue }, ["q1", "q2", "q3"])
        XCTAssertEqual(stations.map { $0["role"]?.stringValue }, ["done", "running", "draft"])
        XCTAssertEqual(stations.map { $0["dot"]?.stringValue }, ["filled", "filled", "dashed"])
        XCTAssertEqual(stations.map { $0["label"]?.stringValue }, ["1 · One", "2 · Two", "3 · Three"])
        XCTAssertEqual(v["needs"]?.arrayValue?.count, 0)
        XCTAssertEqual(v["counts"]?.objectValue?["running"]?.intValue, 1)
    }

    func testNeedsYouCardsComeInOrderAndCountOnTheBadge() {
        let items = [
            item("q1", "stale", title: "Stale one"),
            item("q2", "blocked", title: "Blocked one", extra: ["question": .string("Which?"), "pane": .string(UUID().uuidString)]),
            item("q3", "review", title: "Review one"),
        ]
        let v = QueuePanel.view(items: items, stacks: [], nowMs: 0)
        let needs = (v["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(needs.map { $0["role"]?.stringValue }, ["review", "blocked", "stale"])
        let counts = v["counts"]?.objectValue ?? [:]
        XCTAssertEqual(QueuePanel.attention(counts: counts, proposals: 2), 5)
        // Loose items: each a station.
        XCTAssertEqual((v["loose"]?.arrayValue ?? []).count, 3)
    }

    func testAReviewCardSaysWhatTestsAreWeakened() {
        let text = "Weakened tests: test file deleted: a.test.ts"
        let v = QueuePanel.view(items: [item("q1", "review", extra: ["weakened_text": .string(text)]), item("q2", "review")],
                                stacks: [], nowMs: 0)
        let needs = (v["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(needs.first { $0["id"]?.stringValue == "q1" }?["exceptions"], .array([.string(text)]))
        XCTAssertNil(needs.first { $0["id"]?.stringValue == "q2" }?["exceptions"])
    }

    func testAStackReadyForItsPRIsACardAndCounts() {
        let items = [item("q1", "done", title: "One", stack: "s1"), item("q2", "done", title: "Two", stack: "s1")]
        var st = stack("s1", "Parser", ["q1", "q2"]).objectValue!
        st["ready"] = .object(["branch": .string("queue/s1"), "commit": .string("abc"), "base": .string("main")])
        let v = QueuePanel.view(items: items, stacks: [.object(st)], nowMs: 0)
        let needs = (v["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(needs.first?["role"]?.stringValue, "stack_ready", "\(needs)")
        XCTAssertEqual(QueuePanel.attention(counts: v["counts"]?.objectValue ?? [:], proposals: 0), 1)
    }

    /// q1 and q2 are the unfinished stack Parser; q3, accepted, is a loose item with `integration`.
    private func acceptedLoose(base: String, _ integration: Object) -> (items: [JSONValue], stacks: [JSONValue]) {
        let ready: Object = ["branch": .string("queue/q3"), "commit": .string("abc"), "base": .string(base),
                             "phases": .array([.object(["id": .string("q3")])])]
        return ([item("q1", "done", title: "One", stack: "s1"), item("q2", "running", title: "Two", stack: "s1"),
                 item("q3", "done", title: "Use the parser")],
                [stack("s1", "Parser", ["q1", "q2"]),
                 .object(["id": .string("q3"), "title": .string("Use the parser"), "items": .array([.string("q3")]),
                          "loose": .bool(true), "ready": .object(ready), "integration": .object(integration)])])
    }

    private let waitingForParser: Object = [
        "status": .string("waiting"), "next_action": .string("wait"),
        "base": .object(["branch": .string("queue/q1"), "waits": .string("Waits for Parser to have a PR: this builds on it")]),
    ]

    func testAnAcceptedLooseItemWaitingForItsBaseIsAStationNotACard() throws {
        func view(_ base: String, _ integration: Object) -> Object {
            let q = acceptedLoose(base: base, integration)
            return QueuePanel.view(items: q.items, stacks: q.stacks, nowMs: 0)
        }
        func ids(_ v: Object, _ key: String) -> [String] {
            (v[key]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
        }
        func ready(_ v: Object) -> Int? { v["counts"]?.objectValue?["stack_ready"]?.intValue }

        let waiting = view("queue/q1", waitingForParser)
        XCTAssertEqual(ids(waiting, "needs"), [])
        XCTAssertEqual(ready(waiting), 0)
        XCTAssertEqual(QueuePanel.attention(counts: waiting["counts"]?.objectValue ?? [:], proposals: 0), 0)
        XCTAssertEqual(ids(waiting, "loose"), ["q3"])
        let station = try XCTUnwrap(waiting["loose"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(station["status"]?.stringValue, "Accepted · waits for Parser to have a PR: this builds on it")
        XCTAssertEqual(station["dot"]?.stringValue, "ring")
        XCTAssertEqual(ids(waiting, "past"), [], "it isn't over yet")

        // The base merged, and an item that was always on main: the card, as before.
        for base in ["queue/q1", "main"] {
            let v = view(base, ["status": .string("not_published"), "next_action": .string("open_pr"),
                                "base": .object(["branch": .string(base), "onto": .string("main")])])
            XCTAssertEqual(ids(v, "needs"), ["q3"], base)
            XCTAssertEqual(v["needs"]?.arrayValue?.first?.objectValue?["kind"]?.stringValue, "Ready for PR", base)
            XCTAssertEqual(ready(v), 1, base)
            XCTAssertEqual(ids(v, "loose"), [], base)
            XCTAssertEqual(ids(v, "past"), ["q3"], base)
        }

        // Its own PR merged into another branch waits too, and keeps its card.
        let elsewhere = view("queue/q1", [
            "status": .string("waiting"), "next_action": .string("wait"), "target": .object(["branch": .string("main")]),
            "pr": .object(["number": .number(7), "state": .string("MERGED"), "base": .string("queue/q1")]),
        ])
        XCTAssertEqual(ids(elsewhere, "needs"), ["q3"])
        XCTAssertEqual(ready(elsewhere), 1)
        XCTAssertEqual(ids(elsewhere, "loose"), [])
    }

    /// The waiting station as drawn, saved as waiting-<tab|sidebar>.png under the temporary folder.
    func testAnItemWaitingForItsBaseIsDrawnUnderLooseItems() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-waiting")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let q = acceptedLoose(base: "queue/q1", waitingForParser)
        for wide in [true, false] {
            let d = FakeDaemon()
            d.replies["queue_list"] = listReply(items: q.items.compactMap { $0.any as? [String: Any] },
                                                stacks: q.stacks.compactMap { $0.any as? [String: Any] })
            d.replies["queue_status"] = ["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]]
            let m = model(d)
            let vc = QueuePanelViewController(model: m, inTab: wide)
            vc.view.appearance = NSAppearance(named: .darkAqua)
            vc.view.frame = NSRect(x: 0, y: 0, width: wide ? 1000 : 300, height: 500)
            m.follow(directory: "/r/repo", paneId: "")
            m.refresh()
            for _ in 0..<3 { vc.view.layoutSubtreeIfNeeded() }
            let row = try XCTUnwrap(find(vc.view) { $0.identifier?.rawValue == "queueStation-q3" }, "wide \(wide)")
            XCTAssertTrue(texts(row).contains("q3 · Accepted · waits for Parser to have a PR: this builds on it"), "\(texts(row))")
            XCTAssertFalse(texts(vc.view).contains { $0.contains("Ready for PR") }, "wide \(wide)")

            vc.view.wantsLayer = true
            vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
            let rep = try XCTUnwrap(vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds))
            vc.view.effectiveAppearance.performAsCurrentDrawingAppearance { vc.view.cacheDisplay(in: vc.view.bounds, to: rep) }
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: folder.appendingPathComponent("waiting-\(wide ? "tab" : "sidebar").png"))
        }
    }

    /// The first line of each card whose stack or item has a PR has its number, and no other line repeats it.
    func testCardsAndStationsHaveTheirPRsNumber() throws {
        let url = JSONValue.string("https://github.com/o/r/pull/37")
        let pr: Object = ["pr_url": url, "pr_number": .number(37), "branch": .string("queue/s1"), "base": .string("main")]
        func first(_ items: [JSONValue], _ more: Object = [:]) throws -> Object {
            let st = try XCTUnwrap(stack("s1", "Parser", ["q1", "q2"]).objectValue).merging(more) { $1 }
            let v = QueuePanel.view(items: items, stacks: [.object(st)], nowMs: 0)
            return try XCTUnwrap(v["needs"]?.arrayValue?.first?.objectValue)
        }
        let accepted = [item("q1", "done", stack: "s1")]
        func says(_ c: Object) -> [String] { ["kind", "where", "meta"].map { c[$0]?.stringValue ?? "" } }

        XCTAssertEqual(says(try first(accepted, ["ready": .object(pr)])),
                       ["Stack ready", "s1 · PR #37 onto main", "0 phases accepted · PR opened, branch changed since"])
        let missing: Object = ["status": .string("outstanding"), "next_action": .string("push_to_pr"),
                               "pr": .object(["url": url, "number": .number(37), "state": .string("OPEN")]),
                               "outstanding": .array([.object(["id": .string("q1"), "in": .string("no")])])]
        XCTAssertEqual(says(try first(accepted, ["ready": .object(pr), "integration": .object(missing)])),
                       ["Stack ready", "s1 · PR #37 onto main", "0 phases accepted · PR is missing 1 accepted item"])
        let draft = Object(dictionaryLiteral: ("id", .string("q2")), ("state", .string("draft")), ("pending", .bool(true)))
        let held = pr.merging(["fixes": .array([.object(draft)]), "open_fixes": .number(1)]) { $1 }
        XCTAssertEqual(says(try first(accepted, ["held": .object(held)])),
                       ["Stack not ready", "s1 · PR #37 · a draft fix waits for you",
                        "0 phases accepted · 0 of 1 fix accepted · its PR stays as it is until then"])
        // A stack's item, by the PR its stack has recorded.
        for state in ["review", "blocked", "stale"] {
            let c = try first([item("q1", state, stack: "s1")], ["pr_url": url])
            XCTAssertEqual(c["where"]?.stringValue, "q1 · PR #37 · Parser", state)
        }
        // A loose item, by its own; none, nothing new.
        let v = QueuePanel.view(items: [item("q1", "review", extra: ["pr_url": url]), item("q2", "review")], stacks: [], nowMs: 0)
        for (key, field, want) in [("needs", "where", ["q1 · PR #37 · Loose item", "q2 · Loose item"]), ("loose", "pr_label", ["PR #37", nil])] {
            XCTAssertEqual(v[key]?.arrayValue?.map { $0.objectValue?[field]?.stringValue }, want, key)
        }
        XCTAssertEqual(says(try first(accepted, ["ready": .object(["base": .string("main")])])),
                       ["Stack ready", "s1 · one PR onto main", "0 phases accepted"])
    }

    func testFinishedRunsArePastNewestFirst() {
        let items = [
            item("q1", "done", title: "Old", extra: ["finished": .string("2026-12-01T10:00:00Z")]),
            item("q2", "done", title: "New", extra: ["finished": .string("2026-12-10T10:00:00Z")]),
        ]
        let v = QueuePanel.view(items: items, stacks: [], nowMs: 0)
        let past = (v["past"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertEqual(past.map { $0["title"]?.stringValue }, ["New", "Old"])
        XCTAssertEqual(v["counts"]?.objectValue?["past"]?.intValue, 2)
        XCTAssertEqual(v["tracks"]?.arrayValue?.count, 0)

        // Milliseconds or not; a tie keeps panel order; no time goes last, in panel order.
        let mixed = [
            item("q1", "done", title: "No time"),
            item("q2", "done", title: "Tie A", extra: ["finished": .string("2026-12-05T10:00:00Z")]),
            item("q3", "done", title: "Newest", extra: ["finished": .string("2026-12-05T10:00:00.500Z")]),
            item("q4", "done", title: "Tie B", extra: ["finished": .string("2026-12-05T10:00:00.000Z")]),
            item("q5", "done", title: "Not a time", extra: ["finished": .string("soon")]),
        ]
        let w = QueuePanel.view(items: mixed, stacks: [], nowMs: 0)
        XCTAssertEqual((w["past"]?.arrayValue ?? []).compactMap { $0.objectValue?["title"]?.stringValue },
                       ["Newest", "Tie A", "Tie B", "No time", "Not a time"])
    }

    // MARK: - The model

    /// A fake cortlandd: replies by action, and records what was asked.
    @MainActor
    private final class FakeDaemon {
        var replies: [String: [String: Any]] = [:]
        var asked: [[String: Any]] = []
        /// Takes queue_show's reply, to answer it later.
        var hold: (([String: Any], @escaping @MainActor ([String: Any]?) -> Void) -> Void)?
        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                self.asked.append(request)
                let action = request["action"] as? String ?? ""
                if action == "queue_show", let hold = self.hold { return hold(request, reply) }
                reply(self.replies[action] ?? ["ok": false, "error": "no reply for \(action)"])
                }
            }
        }
    }

    private func listReply(items: [[String: Any]], stacks: [[String: Any]] = [], proposals: [[String: Any]] = [],
                           root: String = "/r/repo") -> [String: Any] {
        ["ok": true, "result": ["root": root, "items": items, "stacks": stacks, "proposals": proposals, "errors": []]]
    }

    private func model(_ daemon: FakeDaemon) -> QueuePanelModel {
        let m = QueuePanelModel(send: daemon.send, observeEvents: false)
        m.debounce = 0
        return m
    }

    func testRefreshAsksAboutTheFocusedPanesRepoAndShapesTheView() {
        let d = FakeDaemon()
        d.replies["queue_list"] = listReply(items: [["id": "q1", "state": "review", "title": "R"]],
                                            proposals: [["id": "paaaa", "title": "Plan"]])
        d.replies["queue_status"] = ["ok": true, "result": ["running": true, "sandboxed": false, "default_worker": "codex"]]
        let m = model(d)
        var badges: [Int] = []
        m.onAttention = { badges.append($0) }
        m.follow(directory: "/r/repo/sub", paneId: "pane-1")
        m.refresh()
        XCTAssertEqual(d.asked.compactMap { $0["action"] as? String }, ["queue_list", "queue_status"])
        XCTAssertEqual(d.asked[0]["cwd"] as? String, "/r/repo/sub")
        XCTAssertEqual(d.asked[0]["pane_id"] as? String, "pane-1")
        XCTAssertNil(d.asked[1]["pane_id"])
        XCTAssertTrue(m.loaded)
        XCTAssertEqual(m.error, "")
        XCTAssertEqual(m.repoName, "repo")
        XCTAssertTrue(m.runnerOn)
        XCTAssertTrue(m.unsandboxed)
        XCTAssertEqual(m.defaultWorker, "codex")
        XCTAssertEqual(m.proposals.count, 1)
        XCTAssertEqual(m.attention, 2, "one review card and one proposal")
        XCTAssertEqual(badges, [2])
        XCTAssertFalse(m.isEmpty)
        XCTAssertEqual(m.planAgentArgv().first, "codex")
    }

    func testAFailedListEmptiesTheViewAndTheBadge() {
        let d = FakeDaemon()
        d.replies["queue_list"] = listReply(items: [["id": "q1", "state": "blocked", "title": "B"]])
        d.replies["queue_status"] = ["ok": true, "result": [:] as [String: Any]]
        let m = model(d)
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        XCTAssertEqual(m.attention, 1)
        d.replies["queue_list"] = ["ok": false, "error": "The queue is off ([queue] enabled = false)"]
        m.refresh()
        XCTAssertEqual(m.error, "The queue is off ([queue] enabled = false)")
        XCTAssertEqual(m.attention, 0)
        XCTAssertTrue(m.isEmpty)
        d.replies["queue_list"] = ["ok": false, "error": "Invalid arguments: no such folder"]
        m.refresh()
        XCTAssertEqual(m.error, "This pane's folder is gone. Focus a pane in a git repository to see its queue.")
        // No folder at all.
        let none = model(FakeDaemon())
        none.refresh()
        XCTAssertEqual(none.error, "Focus a pane in a git repository to see its queue.")
    }

    func testQueueEventsRefreshOnlyTheirRepoAndOnlyWhileShownOrCounting() {
        let d = FakeDaemon()
        d.replies["queue_list"] = listReply(items: [])
        d.replies["queue_status"] = ["ok": true, "result": [:] as [String: Any]]
        let m = model(d)
        m.follow(directory: "/r/repo", paneId: "")
        pump()
        XCTAssertEqual(d.asked.count, 0, "neither shown nor counting: nothing is asked")
        m.counting = true
        XCTAssertEqual(d.asked.count, 2, "counting refreshes what changed while it wasn't")
        m.queueEvent(root: "/elsewhere")
        pump()
        XCTAssertEqual(d.asked.count, 2)
        m.queueEvent(root: "/r/repo")
        m.queueEvent(root: "/r/repo")
        pump()
        XCTAssertEqual(d.asked.count, 4, "a burst of events is one refresh")
        m.queueEvent(root: "")
        pump()
        XCTAssertEqual(d.asked.count, 6)
        // Through the notification AutomationCoordinator posts.
        let live = QueuePanelModel(send: d.send)
        live.debounce = 0
        live.follow(directory: "/r/repo", paneId: "")
        live.active = true
        pump()
        let before = d.asked.count
        NotificationCenter.default.post(name: .queueChanged, object: "/r/repo")
        pump()
        XCTAssertEqual(d.asked.count, before + 2)
    }

    func testRequestsAddTheFolderAndRefreshOnSuccess() {
        let d = FakeDaemon()
        d.replies["queue_list"] = listReply(items: [])
        d.replies["queue_status"] = ["ok": true, "result": [:] as [String: Any]]
        d.replies["queue_ready"] = ["ok": true, "result": ["ready": ["q1"]]]
        let m = model(d)
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        pump()
        d.asked = []
        var result: (Bool, String)?
        m.request(["action": "queue_ready", "id": "q1"]) { ok, _, error in result = (ok, error) }
        XCTAssertEqual(result?.0, true)
        XCTAssertEqual(d.asked.first?["cwd"] as? String, "/r/repo")
        pump()
        XCTAssertEqual(d.asked.compactMap { $0["action"] as? String }, ["queue_ready", "queue_list", "queue_status"])
        m.request(["action": "queue_drop", "id": "q1"]) { ok, _, error in result = (ok, error) }
        XCTAssertEqual(result?.0, false)
        XCTAssertEqual(result?.1, "no reply for queue_drop")
    }

    func testStackWorkerPanesFollowTheStacksOrder() {
        let d = FakeDaemon()
        let a = UUID(), b = UUID()
        d.replies["queue_list"] = listReply(items: [
            ["id": "q1", "state": "running", "title": "One", "stack": "s1", "pane": b.uuidString],
            ["id": "q2", "state": "running", "title": "Two", "stack": "s1", "pane": a.uuidString],
            ["id": "q3", "state": "draft", "title": "Three", "stack": "s1"],
            ["id": "q4", "state": "running", "title": "Other", "pane": UUID().uuidString],
        ], stacks: [["id": "s1", "title": "S", "items": ["q2", "q1", "q3"]]])
        d.replies["queue_status"] = ["ok": true, "result": [:] as [String: Any]]
        let m = model(d)
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        XCTAssertEqual(m.stackItemIds("s1"), ["q2", "q1", "q3"])
        XCTAssertEqual(m.stackWorkerPanes("s1"), [a, b])
        XCTAssertEqual(m.stackWorkerPanes("nope"), [])
    }

    // MARK: - The panel

    private final class Spy: QueuePanelDelegate {
        var files: [String] = []
        var diffs: [(String, String)] = []
        var panes: [UUID] = []
        var agents: [(String, [String], String)] = []
        var stackTabs: [(String, [UUID])] = []
        func queuePanel(openFile path: String) { files.append(path) }
        func queuePanel(openDiff worktree: String, base: String) { diffs.append((worktree, base)) }
        func queuePanel(goToPane paneID: UUID) { panes.append(paneID) }
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) { agents.append((directory, argv, title)) }
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool {
            stackTabs.append((title, panes))
            return true
        }
    }

    private func panel(_ d: FakeDaemon, items: [[String: Any]], stacks: [[String: Any]] = [],
                       proposals: [[String: Any]] = [], status: [String: Any] = ["sandboxed": false],
                       root: String = "/r/repo") -> (QueuePanelViewController, Spy) {
        d.replies["queue_list"] = listReply(items: items, stacks: stacks, proposals: proposals, root: root)
        d.replies["queue_status"] = ["ok": true, "result": status]
        let m = model(d)
        let vc = QueuePanelViewController(model: m)
        // No test opens a real dialog: one that expects it sets its own answer.
        vc.askText = { title, _, _ in
            XCTFail("unexpected text dialog: \(title)")
            return nil
        }
        vc.askFeedback = { title, _, _, done in
            XCTFail("unexpected Send back sheet: \(title)")
            done(nil)
        }
        let spy = Spy()
        vc.delegate = spy
        _ = vc.view
        m.follow(directory: root, paneId: "")
        m.refresh()
        return (vc, spy)
    }

    private func texts(_ v: NSView) -> [String] {
        var out: [String] = []
        if let f = v as? NSTextField { out.append(f.stringValue) }
        if let b = v as? NSButton { out.append(b.title) }
        for s in v.subviews { out += texts(s) }
        return out
    }

    private func button(_ v: NSView, _ title: String) -> NSButton? {
        if let b = v as? NSButton, b.title == title { return b }
        for s in v.subviews { if let b = button(s, title) { return b } }
        return nil
    }

    func testThePanelSaysTheSandboxGapAndShowsEverySection() {
        let d = FakeDaemon()
        let paneId = UUID()
        let (vc, _) = panel(d, items: [
            ["id": "q1", "state": "review", "title": "Needs review"],
            ["id": "q2", "state": "running", "title": "Phase", "stack": "s1", "pane": paneId.uuidString],
            ["id": "q3", "state": "draft", "title": "Loose draft"],
            ["id": "q4", "state": "done", "title": "Finished", "finished": "2026-12-01T10:00:00Z"],
        ], stacks: [["id": "s1", "title": "Parser", "items": ["q2"]]],
           proposals: [["id": "paaaa", "title": "Proposed plan", "phases": [], "modes": Queue.handsOffJSON().map { $0.any },
                        "hands_off": "signoff", "choices": ["codex"], "default_worker": "claude", "pane_open": false]])
        let shown = texts(vc.view)
        XCTAssertTrue(shown.contains(QueuePanelViewController.sandboxNotice), "\(shown)")
        XCTAssertEqual(QueuePanelViewController.sandboxNotice,
                       "This Mac has no sandbox-exec, so sandboxed queue items can't start.")
        for s in ["Start runner", "Plan work with an agent", "Proposed plan", "Needs you", "Needs review",
                  "Tracks", "Parser", "Open tab", "Loose items", "Past runs (1)"].map({ $0 }) {
            XCTAssertTrue(shown.contains { $0.caseInsensitiveCompare(s) == .orderedSame || $0.hasSuffix(s) }, "\(s) in \(shown)")
        }
        XCTAssertEqual(button(vc.view, "Change\u{2026}")?.isEnabled, false, "its pane is closed")
        XCTAssertEqual(button(vc.view, "Open tab")?.isEnabled, true)
        // Past runs fold open.
        XCTAssertFalse(texts(vc.view).contains { $0.hasPrefix("Finished") })
        vc.togglePast()
        XCTAssertTrue(texts(vc.view).contains { $0.hasPrefix("Finished") })
    }

    /// Under Past runs once it's open, in the sidebar and the tab; saved as
    /// PNGs in the temporary folder.
    func testPastRunsSaysHowLongTheyAreKept() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-retention")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (days, text) in [(14, "Kept 14 days after they finish, then removed with their reports (branches stay)"),
                             (0, "Kept until you remove them ([queue] retain_days = 0)")] {
            for wide in [false, true] {
                let d = FakeDaemon()
                d.replies["queue_list"] = listReply(items: [
                    ["id": "q4", "state": "done", "title": "Add the export button", "finished": "2026-12-20T10:00:00Z"]], stacks: [])
                d.replies["queue_status"] = ["ok": true, "result": ["sandboxed": false, "retain_days": days] as [String: Any]]
                let m = model(d)
                let vc = QueuePanelViewController(model: m, inTab: wide)
                let size = NSSize(width: wide ? 1000 : 320, height: 300)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.contentViewController = vc
                window.setContentSize(size)
                defer { window.close() }
                m.follow(directory: "/r/repo", paneId: "")
                m.refresh()
                XCTAssertFalse(texts(vc.view).contains(text))
                vc.togglePast()
                XCTAssertTrue(texts(vc.view).contains(text), "\(texts(vc.view))")
                vc.view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date() + 0.1)
                vc.view.layoutSubtreeIfNeeded()
                vc.view.wantsLayer = true
                vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
                let rep = try XCTUnwrap(vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds))
                vc.view.effectiveAppearance.performAsCurrentDrawingAppearance { vc.view.cacheDisplay(in: vc.view.bounds, to: rep) }
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: folder.appendingPathComponent("past-runs-\(days)-\(wide ? "tab" : "sidebar").png"))
            }
        }
    }

    func testWithASandboxTheNoticeGoes() {
        let (vc, _) = panel(FakeDaemon(), items: [["id": "q1", "state": "draft", "title": "D"]], status: ["sandboxed": true])
        XCTAssertFalse(texts(vc.view).contains(QueuePanelViewController.sandboxNotice))
    }

    func testASandboxDenialOffersAFolderAndAnUnsandboxedRun() throws {
        let d = FakeDaemon()
        let reason = "sandbox denied: cat: /etc/hosts.d/secret: Operation not permitted"
        let it: [String: Any] = ["id": "q1", "state": "blocked", "title": "D", "reason": reason, "blocked_kind": "sandbox"]
        d.replies["queue_show"] = ["ok": true, "result": it.merging(["question": reason]) { $1 }]
        let (vc, _) = panel(d, items: [it], status: ["sandboxed": true])
        vc.openDrawer("q1")
        let shown = texts(vc.view)
        XCTAssertTrue(shown.contains("THE SANDBOX DENIED SOMETHING"), "\(shown)")
        var asked: [String] = []
        vc.askText = { _, _, initial in
            asked.append(initial)
            return "/srv/data"
        }
        try XCTUnwrap(button(vc.view, "Allow a folder\u{2026}")).performClick(nil)
        XCTAssertEqual(asked, ["/etc/hosts.d"])
        XCTAssertEqual(d.asked.last { $0["action"] as? String == "queue_allow" }?["path"] as? String, "/srv/data")
        try XCTUnwrap(button(vc.view, "Re-run unsandboxed")).performClick(nil)
        XCTAssertEqual(d.asked.last { $0["action"] as? String == "queue_retry" }?["unsandboxed"] as? Bool, true)
        // Blocked on anything else: neither.
        let d2 = FakeDaemon()
        let (other, _) = panel(d2, items: [["id": "q1", "state": "blocked", "title": "D", "reason": "idle without reporting",
                                                      "blocked_kind": "idle"]], status: ["sandboxed": true])
        other.openDrawer("q1")
        XCTAssertNil(button(other.view, "Re-run unsandboxed"))
    }

    func testAHostTheSandboxRefusedSaysHowToAllowIt() throws {
        let d = FakeDaemon()
        let pane = UUID()
        let line = #"allow_hosts = ["api.anthropic.com", "registry.npmjs.org"]"#
        var it: [String: Any] = [
            "id": "q1", "state": "blocked", "title": "D", "reason": "sandbox denied: registry.npmjs.org", "blocked_kind": "sandbox",
            "denied_host": "registry.npmjs.org", "network_mode": "listed", "pane": pane.uuidString.lowercased(),
            "refused_hosts": [["host": "registry.npmjs.org", "port": 443, "count": 2, "config_line": line, "config_table": "[sandbox]"]],
        ]
        d.replies["queue_show"] = ["ok": true, "result": ["item": it]]
        let (vc, _) = panel(d, items: [it], status: ["sandboxed": true])
        vc.openDrawer("q1")
        var shown = texts(vc.view)
        for text in ["THE SANDBOX REFUSED A HOST THE WORKER NEEDS", "The worker stopped at registry.npmjs.org.",
                     "registry.npmjs.org:443 \u{B7} refused 2 times", "To allow it, under [sandbox]:", line, "Copy",
                     "on, network: only listed hosts"] {
            XCTAssertTrue(shown.contains(text), "\(text): \(shown)")
        }
        XCTAssertEqual(shown.filter { $0 == line }.count, 1, "said once")
        XCTAssertNil(button(vc.view, "Allow a folder\u{2026}"))
        try XCTUnwrap(button(vc.view, "Run again")).performClick(nil)
        let retry = d.asked.last { $0["action"] as? String == "queue_retry" }
        XCTAssertEqual(retry?["id"] as? String, "q1")
        XCTAssertNil(retry?["unsandboxed"])
        try XCTUnwrap(button(vc.view, "Re-run unsandboxed")).performClick(nil)
        XCTAssertEqual(d.asked.last { $0["action"] as? String == "queue_retry" }?["unsandboxed"] as? Bool, true)

        // Still running, it only lists them, and follows its pane's.
        it["state"] = "running"
        for key in ["reason", "blocked_kind", "denied_host", "refused_hosts"] { it[key] = nil }
        d.replies["queue_show"] = ["ok": true, "result": ["item": it]]
        let (running, _) = panel(d, items: [it], status: ["sandboxed": true])
        running.openDrawer("q1")
        XCTAssertFalse(texts(running.view).contains("HOSTS ITS SANDBOX REFUSED"))
        it["refused_hosts"] = [["host": "10.0.0.1", "port": 80, "count": 1, "note": "An address can't be allowed, only a host name."]]
        d.replies["queue_show"] = ["ok": true, "result": ["item": it]]
        NotificationCenter.default.post(name: .paneSandboxChanged, object: pane)
        shown = texts(running.view)
        for text in ["HOSTS ITS SANDBOX REFUSED", "10.0.0.1:80 \u{B7} refused once", "An address can't be allowed, only a host name."] {
            XCTAssertTrue(shown.contains(text), "\(text): \(shown)")
        }
        XCTAssertNil(button(running.view, "Run again"))
    }

    /// Saved as login-<tab|sidebar>.png under the temporary folder.
    func testAWorkerThatIsNotLoggedInIsDrawnOnItsCard() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-login")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let items: [[String: Any]] = [
            ["id": "q1", "state": "blocked", "title": "Stopped on its first turn", "blocked_kind": "login",
             "reason": Queue.loginBlockedReason("448", claude: true), "pane": "1eca7ec9-6065-4c99-ba7b-4eeab1301071"],
            ["id": "q2", "state": "blocked", "title": "Never started", "blocked_kind": "login",
             "reason": Queue.loginStartReason],
            ["id": "q3", "state": "blocked", "title": "Couldn't resume", "blocked_kind": "login",
             "reason": Queue.loginStartReason, "worktree": "/r/repo.worktrees/q3"],
        ]
        for wide in [true, false] {
            let d = FakeDaemon()
            d.replies["queue_list"] = listReply(items: items, stacks: [])
            d.replies["queue_status"] = ["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]]
            let m = model(d)
            let vc = QueuePanelViewController(model: m, inTab: wide)
            vc.view.appearance = NSAppearance(named: .darkAqua)
            vc.view.frame = NSRect(x: 0, y: 0, width: wide ? 900 : 320, height: wide ? 600 : 800)
            m.follow(directory: "/r/repo", paneId: "")
            m.refresh()
            for _ in 0..<3 { vc.view.layoutSubtreeIfNeeded() }
            let shown = texts(vc.view)
            XCTAssertTrue(shown.contains { $0.contains("run /login there") }, "\(shown)")
            XCTAssertTrue(shown.contains { $0.contains("can't read the keychain") }, "\(shown)")
            XCTAssertNotNil(button(vc.view, "Answer\u{2026}"), "wide \(wide)")
            d.replies["queue_resume"] = ["ok": true, "result": [:] as [String: Any]]
            d.asked = []
            try XCTUnwrap(button(vc.view, "Resume"), "wide \(wide)").performClick(nil)
            XCTAssertEqual(d.asked.first?["id"] as? String, "q3")
            XCTAssertEqual(d.asked.first?["action"] as? String, "queue_resume")

            vc.view.wantsLayer = true
            vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
            let rep = try XCTUnwrap(vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds))
            vc.view.effectiveAppearance.performAsCurrentDrawingAppearance { vc.view.cacheDisplay(in: vc.view.bounds, to: rep) }
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: folder.appendingPathComponent("login-\(wide ? "tab" : "sidebar").png"))
        }
    }

    func testRunnerAddAndPlanWork() {
        let d = FakeDaemon()
        let (vc, spy) = panel(d, items: [["id": "q1", "state": "draft", "title": "D"]],
                              status: ["running": false, "default_worker": "claude --model opus"])
        d.replies["queue_start"] = ["ok": true, "result": [:] as [String: Any]]
        d.replies["queue_template"] = ["ok": true, "result": ["file": "/r/repo/.cortland/queue/new.md"]]
        d.asked = []
        button(vc.view, "Start runner")?.performClick(nil)
        XCTAssertEqual(d.asked.first?["action"] as? String, "queue_start")
        button(vc.view, "+ Add")?.performClick(nil)
        XCTAssertEqual(spy.files, ["/r/repo/.cortland/queue/new.md"])
        button(vc.view, "Plan work with an agent")?.performClick(nil)
        XCTAssertEqual(spy.agents.first?.0, "/r/repo")
        XCTAssertEqual(spy.agents.first?.1, Queue.planAgentArgv("claude --model opus"))
        XCTAssertEqual(spy.agents.first?.2, "Plan work")
    }

    func testProposalAddSendsTheModeAndWorkerChangeAndDiscard() {
        let d = FakeDaemon()
        let proposal: [String: Any] = [
            "id": "paaaa", "title": "Plan", "hands_off": "signoff", "default_worker": "claude", "pane_open": true,
            "modes": Queue.handsOffJSON().map { $0.any }, "choices": ["claude --model opus", "codex"],
            "phases": [["label": "1 · A", "suggested": ["worker": "codex"]], ["label": "2 · B", "suggested": ["worker": "codex"]]],
        ]
        let (vc, _) = panel(d, items: [], proposals: [proposal])
        let p = vc.model.proposals[0]
        XCTAssertEqual(vc.preselectedWorker(p), "codex", "the agent's suggestion, one of Cortland's")
        XCTAssertEqual(vc.proposalWorkerChoices(p).map(\.title),
                       ["[queue]'s default (claude)", "claude --model opus", "codex  ✦ suggested by the agent"])
        let req = vc.proposalAddRequest("paaaa")
        XCTAssertEqual(req["action"] as? String, "queue_proposal_add")
        XCTAssertEqual(req["id"] as? String, "paaaa")
        XCTAssertEqual(req["mode"] as? String, "signoff")
        XCTAssertEqual(req["review"] as? String, "accept")
        let reqPhases = req["phases"] as? [[String: String]]
        XCTAssertEqual(reqPhases, [["worker": "codex", "review_by": ""], ["worker": "codex", "review_by": ""]])
        // A suggestion Cortland doesn't list isn't preselected.
        var odd = p
        odd["phases"] = .array([.object(["suggested": .object(["worker": .string("sh -c evil")])])])
        XCTAssertEqual(vc.preselectedWorker(odd), "")
        XCTAssertEqual(vc.proposalWorkerChoices(odd).last?.title, "sh -c evil  ✦ suggested by the agent (not one of Cortland's)")

        d.replies["queue_proposal_add"] = ["ok": true, "result": ["stack": "s1", "items": ["q1", "q2"]]]
        d.replies["queue_proposal_change"] = ["ok": true, "result": ["sent": true]]
        d.replies["queue_proposal_discard"] = ["ok": true, "result": ["discarded": true]]
        d.asked = []
        button(vc.view, "Add to queue")?.performClick(nil)
        XCTAssertEqual(d.asked.first?["action"] as? String, "queue_proposal_add")
        XCTAssertEqual(vc.notice, "Added s1 to the queue.")
        vc.askText = { _, _, _ in "smaller please" }
        vc.changeProposal("paaaa")
        XCTAssertEqual(d.asked.last?["text"] as? String, "smaller please")
        XCTAssertEqual(vc.notice, "Sent to the planning agent.")
        vc.discardProposal("paaaa")
        XCTAssertEqual(d.asked.last?["action"] as? String, "queue_proposal_discard")
        XCTAssertEqual(d.asked.last?["id"] as? String, "paaaa")
    }

    func testNeedsYouActionsByRole() {
        let d = FakeDaemon()
        let pane = UUID()
        let (vc, spy) = panel(d, items: [
            ["id": "q1", "state": "review", "title": "R", "worktree": "/w/q1", "base": "main", "reviewer": "claude"],
            ["id": "q2", "state": "blocked", "title": "B", "question": "Which?", "pane": pane.uuidString],
            ["id": "q3", "state": "stale", "title": "S"],
        ])
        let needs = (vc.model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        func titles(_ role: String) -> [String] {
            vc.needsActions(needs.first { $0["role"]?.stringValue == role } ?? [:]).compactMap { ($0 as? NSButton)?.title }
        }
        XCTAssertEqual(titles("review"), ["Accept", "Send back\u{2026}", "Open diff", "Decide"])
        XCTAssertEqual(titles("blocked"), ["Answer\u{2026}", "Ask an agent", "Open", "Retry"])
        XCTAssertEqual(titles("stale"), ["Retry", "Drop"])

        d.replies["queue_accept"] = ["ok": true, "result": [:] as [String: Any]]
        d.replies["queue_send_back"] = ["ok": true, "result": [:] as [String: Any]]
        d.replies["pane_message"] = ["ok": true]
        d.asked = []
        button(vc.view, "Accept")?.performClick(nil)
        XCTAssertEqual(d.asked.last as NSDictionary?, ["action": "queue_accept", "id": "q1", "cwd": "/r/repo"] as NSDictionary)
        vc.askText = { _, _, _ in "Use the second" }
        vc.askFeedback = { _, _, _, done in done("Use the second") }
        vc.sendBack("q1")
        XCTAssertEqual(d.asked.last?["text"] as? String, "Use the second")
        vc.answer("q2", pane: pane.uuidString)
        XCTAssertEqual(d.asked.last as NSDictionary?,
                       ["action": "pane_message", "pane_id": pane.uuidString, "text": "Use the second"] as NSDictionary)
        button(vc.view, "Open")?.performClick(nil)
        XCTAssertEqual(spy.stackTabs.last?.0, "Queue · B")
        XCTAssertEqual(spy.stackTabs.last?.1, [pane])
        vc.askFeedback = { _, _, _, done in done(nil) }
        vc.sendBack("q1")
        XCTAssertEqual(d.asked.last?["action"] as? String, "queue_show", "cancelled: nothing sent")
    }

    func testATimedOutReviewItemHasResumeOnItsCardAndInItsDrawer() throws {
        let d = FakeDaemon()
        let timedOut: [String: Any] = ["id": "q1", "state": "review", "title": "Slow", "timed_out": "1h",
                                       "reason": "timed out after 1h: the worker was stopped"]
        let other: [String: Any] = ["id": "q2", "state": "review", "title": "Reported", "checks": "pass"]
        let (vc, _) = panel(d, items: [timedOut, other])
        let needs = (vc.model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        func buttons(_ id: String) throws -> [QueueActionButton] {
            let card = try XCTUnwrap(needs.first { $0["id"]?.stringValue == id })
            return vc.needsActions(card).compactMap { $0 as? QueueActionButton }
        }
        let resume: NSDictionary = ["action": "queue_resume", "id": "q1", "cwd": "/r/repo"]
        XCTAssertEqual(try buttons("q1").map(\.title), ["Resume", "Accept", "Send back\u{2026}"])
        XCTAssertEqual(try buttons("q1").filter(\.isPrimary).map(\.title), ["Resume"])
        XCTAssertEqual(try buttons("q2").map(\.title), ["Accept", "Send back\u{2026}"])
        XCTAssertEqual(try buttons("q2").filter(\.isPrimary).map(\.title), ["Accept"])

        // On the card: it sends queue_resume, and a refusal says why.
        let refusal = "q1's task t1 couldn't be read back: retry it instead"
        d.replies["queue_resume"] = ["ok": false, "error": refusal]
        d.asked = []
        try XCTUnwrap(button(vc.view, "Resume")).performClick(nil)
        XCTAssertEqual(d.asked.first as NSDictionary?, resume)
        XCTAssertEqual(vc.notice, refusal)

        // In the drawer.
        d.replies["queue_resume"] = ["ok": true, "result": ["id": "q1", "state": "running", "resumed": true]]
        d.replies["queue_show"] = ["ok": true, "result": ["item": timedOut]]
        vc.openDrawer("q1")
        XCTAssertEqual(vc.drawerActions(vc.drawerItem ?? [:]).map(\.title),
                       ["Resume", "Accept", "Send back\u{2026}", "Recheck", "Update", "Retry", "Drop"])
        d.asked = []
        try XCTUnwrap(vc.drawerActions(vc.drawerItem ?? [:]).first { $0.title == "Resume" }).run()
        XCTAssertEqual(d.asked.first as NSDictionary?, resume)
        d.replies["queue_show"] = ["ok": true, "result": ["item": other]]
        vc.openDrawer("q2")
        XCTAssertEqual(vc.drawerActions(vc.drawerItem ?? [:]).map(\.title),
                       ["Accept", "Send back\u{2026}", "Recheck", "Update", "Retry", "Drop"])
    }

    /// The card offers what its PR's entry in All does: Refresh, and a push at work.
    func testAStackReadyCardHasRefreshAndSaysAPushIsAtWork() throws {
        let d = FakeDaemon()
        func stack(_ view: [String: Any]) -> [String: Any] {
            ["id": "s2222", "title": "Parser", "items": ["q1"], "ready": ["branch": "queue/s2222", "commit": "abc", "base": "def"],
             "integration": ["unit": "s2222"].merging(view) { $1 }]
        }
        let pr: [String: Any] = ["url": "https://github.com/a/b/pull/7", "number": 7]
        for (view, title, on) in [(["status": "unknown", "next_action": "refresh", "pr": pr], "Refresh", true),
                                  (["status": "not_published", "next_action": "open_pr", "publishing": true], "Opening PR\u{2026}", false),
                                  (["status": "outstanding", "next_action": "push_to_pr", "publishing": true, "pr": pr],
                                   "Updating PR\u{2026}", false)] as [([String: Any], String, Bool)] {
            let (vc, _) = panel(d, items: [["id": "q1", "state": "done", "title": "One", "stack": "s2222"]], stacks: [stack(view)],
                                status: ["gh": true])
            let b = try XCTUnwrap(button(vc.view, title), title)
            XCTAssertEqual(b.isEnabled, on, title)
            guard on else { continue }
            d.asked = []
            b.performClick(nil)
            XCTAssertEqual(d.asked.first as NSDictionary?,
                           ["action": "queue_list", "stack": "s2222", "refresh": true, "cwd": "/r/repo"] as NSDictionary)
        }
    }

    func testAStackReadyCardPublishesWithWhatItShowed() {
        let d = FakeDaemon()
        let (vc, spy) = panel(d, items: [["id": "q1", "state": "done", "title": "One", "stack": "s1"]],
                              stacks: [["id": "s1", "title": "Parser", "items": ["q1"],
                                        "ready": ["branch": "queue/s1", "commit": "abc", "base": "def"]]],
                              status: ["gh": true])
        let needs = (vc.model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        let card = try? XCTUnwrap(needs.first { $0["role"]?.stringValue == "stack_ready" })
        let titles = vc.needsActions(card ?? [:]).compactMap { ($0 as? NSButton)?.title }
        XCTAssertTrue(titles.contains("Open diff") && titles.contains("Dismiss"), "\(titles)")
        d.replies["queue_stack_pr"] = ["ok": true, "result": ["branch": "queue/s1"]]
        d.replies["queue_stack_diff"] = ["ok": true, "result": ["worktree": "/w/s1", "base": "main"]]
        d.asked = []
        (vc.needsActions(card ?? [:]).first as? NSButton)?.performClick(nil)
        XCTAssertEqual(d.asked.first?["action"] as? String, "queue_stack_pr")
        XCTAssertEqual(d.asked.first?["expect_commit"] as? String, "abc")
        XCTAssertEqual(d.asked.first?["expect_base"] as? String, "def")
        vc.stackDiff("s1")
        XCTAssertEqual(spy.diffs.first?.0, "/w/s1")
        XCTAssertEqual(spy.diffs.first?.1, "main")
    }

    func testOpenTabGathersTheStacksWorkers() {
        let d = FakeDaemon()
        let a = UUID(), b = UUID(), r = UUID()
        let (vc, spy) = panel(d, items: [
            ["id": "q1", "state": "running", "title": "One", "stack": "s1", "pane": a.uuidString],
            ["id": "q2", "state": "review", "title": "Two", "stack": "s1", "pane": b.uuidString, "reviewer_pane": r.uuidString],
        ], stacks: [["id": "s1", "title": "Parser", "items": ["q1", "q2"]]])
        button(vc.view, "Open tab")?.performClick(nil)
        XCTAssertEqual(spy.stackTabs.first?.0, "Queue · Parser")
        XCTAssertEqual(spy.stackTabs.first?.1, [a, b, r])
        // An item's Open: its worker and its reviewer, in one tab.
        let q2 = vc.drawerActions(vc.model.itemsById["q2"] ?? [:])
        XCTAssertEqual(q2.filter { $0.title.hasPrefix("Go to") }.count, 0)
        q2.first { $0.title == "Open" }?.run()
        XCTAssertEqual(spy.stackTabs.last?.0, "Queue · Two")
        XCTAssertEqual(spy.stackTabs.last?.1, [b, r])
        vc.openItem("q9")
        vc.openItem("q3", ["id": .string("q3"), "title": .string("Three")])
        XCTAssertEqual(vc.notice, "No worker of Three is running.")
        vc.openStackTab("s9", title: "Nothing")
        XCTAssertEqual(vc.notice, "No worker of Nothing is running.")
    }

    // MARK: - Send back

    func testSendBackStartsFromTheReviewersReasons() {
        func item(_ verdict: String, _ extra: Object = [:]) -> Object {
            var o: Object = ["state": .string("review"), "verdict": .string(verdict), "verdict_text": .string("Cut"),
                             "review_round": .number(2)]
            for (k, v) in extra { o[k] = v }
            return o
        }
        func reviews(_ verdict: String, round: Double) -> JSONValue {
            .array([.object(["verdict": .string("send_back"), "round": .number(1), "text": .string("Old")]),
                    .object(["verdict": .string(verdict), "round": .number(round), "text": .string("Whole text")])])
        }
        XCTAssertEqual(Queue.sendBackText(item("send_back", ["reviews": reviews("send_back", round: 2)])), "Whole text")
        XCTAssertEqual(Queue.sendBackText(item("send_back", ["reviews": reviews("send_back", round: 1)])), "Cut", "another round's")
        XCTAssertEqual(Queue.sendBackText(item("send_back", ["reviews": reviews("accept", round: 2)])), "Cut", "another verdict's")
        XCTAssertEqual(Queue.sendBackText(item("send_back")), "Cut")
        let unsent: Object = ["reviews": reviews("send_back", round: 2), "unsent_feedback": .string("Mine")]
        XCTAssertEqual(Queue.sendBackText(item("send_back", unsent)), "Mine")
        XCTAssertEqual(Queue.sendBackText(item("accept", ["unsent_feedback": .string("Mine")])), "Mine")
        for v in ["accept", "follow_ups", "needs_you", ""] {
            XCTAssertEqual(Queue.sendBackText(item(v, ["reviews": reviews(v, round: 2)])), "", v)
        }
        for v in ["send_back", "needs_you"] { XCTAssertTrue(Queue.sendBackIsPrimary(v), v) }
        for v in ["accept", "follow_ups", ""] { XCTAssertFalse(Queue.sendBackIsPrimary(v), v) }
    }

    func testAVerdictWithItsLeadIsNoCardAndItsEscalationIsYourReviewCard() {
        let verdict: [String: Any] = ["round": 3, "action": "lead", "verdict": "send_back", "text": "Whole text"]
        var it: [String: Any] = ["id": "q1", "state": "review", "title": "Flag", "checks": "pass", "verdict": "send_back",
                                 "verdict_label": "send it back", "verdict_text": "Cut", "review_round": 3,
                                 "lead_asked": "2026-12-01T00:00:00.000Z"]
        let d = FakeDaemon()
        let (with, _) = panel(d, items: [it])
        XCTAssertEqual(with.model.view["needs"]?.arrayValue?.count, 0)
        XCTAssertEqual(with.model.view["counts"]?.objectValue?["with_lead"]?.intValue, 1)
        XCTAssertTrue(texts(with.view).contains("q1 · With its lead"), "\(texts(with.view))")

        it["lead_asked"] = nil
        it["lead_note"] = "The lead escalated: A product choice."
        let (vc, _) = panel(d, items: [it])
        XCTAssertTrue(texts(vc.view).contains("Lead: The lead escalated: A product choice."), "\(texts(vc.view))")
        XCTAssertTrue(texts(vc.view).contains("Cut"), "the reviewer's verdict stays")
        // The drawer has what the lead did, this round and before.
        it["reviews"] = [["round": 2, "action": "lead_sent_back", "text": "Only rename it."], verdict,
                         ["round": 3, "action": "lead_escalated", "text": "A product choice.", "reply": "Keep both."]]
        d.replies["queue_show"] = ["ok": true, "result": ["item": it]]
        vc.openDrawer("q1")
        press(vc, "How this was verified")
        button(vc.view.subviews.last!, "Read review")?.performClick(nil)
        let drawn = texts(vc.view.subviews.last!)
        XCTAssertTrue(drawn.contains("Lead, review 2: sent it back. Only rename it."), "\(drawn)")
        XCTAssertTrue(drawn.contains("Lead, review 3: left it to you. A product choice.\nFeedback it proposes: Keep both."), "\(drawn)")
        // Send back starts from what it proposes, marked as the lead's.
        var box: [String] = []
        vc.askFeedback = { _, message, initial, done in
            box = [message, initial]
            done(nil)
        }
        vc.sendBack("q1")
        XCTAssertEqual(box, ["What should the worker change? Proposed by the lead, not sent: edit it, then send.", "Keep both."])
        // With nothing proposed, from the reviewer's whole text.
        it["reviews"] = [verdict, ["round": 3, "action": "lead_escalated", "text": "A product choice."]]
        d.replies["queue_show"] = ["ok": true, "result": ["item": it]]
        vc.openDrawer("q1")
        vc.sendBack("q1")
        XCTAssertEqual(box, ["What should the worker change?", "Whole text"])
    }

    func testSendBackIsTheMainButtonWhenTheVerdictSaysSo() {
        let verdicts = ["send_back", "needs_you", "accept", "follow_ups", ""]
        var items: [[String: Any]] = verdicts.enumerated().map {
            ["id": "q\($0.offset)", "state": "review", "title": "R", "checks": "pass", "verdict": $0.element]
        }
        items.append(["id": "q9", "state": "review", "title": "Slow", "timed_out": "1h", "verdict": "send_back"])
        let d = FakeDaemon()
        let (vc, _) = panel(d, items: items)
        let needs = (vc.model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        func primaries(_ id: String) -> [String] {
            let card = needs.first { $0["id"]?.stringValue == id } ?? [:]
            return vc.needsActions(card).compactMap { $0 as? QueueActionButton }.filter(\.isPrimary).map(\.title)
        }
        let back = "Send back\u{2026}"
        for (i, want) in [back, back, "Accept", "Accept", "Accept"].enumerated() {
            XCTAssertEqual(primaries("q\(i)"), [want], verdicts[i])
        }
        XCTAssertEqual(primaries("q9"), ["Resume"])
        // In the drawer, no other button is a main one.
        for (id, want) in [("q0", [back]), ("q1", [back]), ("q2", []), ("q9", [])] {
            d.replies["queue_show"] = ["ok": true, "result": ["item": items.first { $0["id"] as? String == id }!]]
            vc.openDrawer(id)
            let drawn = [back, "Accept"].compactMap { button(vc.view.subviews.last!, $0) as? QueueActionButton }
            XCTAssertEqual(drawn.filter(\.isPrimary).map(\.title), want, id)
            vc.closeDrawer()
        }
    }

    func testSendBackReadsTheItemOnceThenOpensOneBox() throws {
        let d = FakeDaemon()
        let listed: [String: Any] = ["id": "q1", "state": "review", "title": "R", "verdict": "send_back",
                                     "verdict_text": "Cut", "review_round": 1]
        let (vc, _) = panel(d, items: [listed])
        var boxes: [String] = []
        var close: (@MainActor (String?) -> Void)?
        vc.askFeedback = { _, _, initial, done in
            boxes.append(initial)
            close = done
        }
        // A read that isn't back yet: the button is busy, and a second click does nothing.
        var answer: (@MainActor ([String: Any]?) -> Void)?
        d.hold = { answer = $1 }
        d.asked = []
        try XCTUnwrap(button(vc.view, "Send back\u{2026}")).performClick(nil)
        XCTAssertEqual(button(vc.view, "Send back\u{2026}")?.isEnabled, false)
        vc.sendBack("q1")
        XCTAssertEqual(d.asked.map { $0["action"] as? String }, ["queue_show"])
        XCTAssertEqual(boxes, [])
        let whole = listed.merging(["reviews": [["verdict": "send_back", "round": 1, "text": "Whole"]]]) { $1 }
        answer?(["ok": true, "result": ["item": whole]])
        vc.sendBack("q1")
        XCTAssertEqual(boxes, ["Whole"], "one box")
        // Cancel and an emptied box send nothing.
        d.hold = nil
        close?(nil)
        XCTAssertEqual(button(vc.view, "Send back\u{2026}")?.isEnabled, true)
        // The read fails: the box opens from the list's text.
        vc.sendBack("q1")
        XCTAssertEqual(boxes, ["Whole", "Cut"])
        close?("")
        XCTAssertFalse(d.asked.contains { $0["action"] as? String == "queue_send_back" })
        // The drawer has the item already: no second read.
        d.replies["queue_show"] = ["ok": true, "result": ["item": whole]]
        vc.openDrawer("q1")
        d.asked = []
        d.replies["queue_send_back"] = ["ok": true, "result": [:] as [String: Any]]
        vc.sendBack("q1")
        XCTAssertEqual(d.asked.count, 0)
        XCTAssertEqual(boxes.last, "Whole")
        close?("Edited")
        XCTAssertEqual(d.asked.first as NSDictionary?,
                       ["action": "queue_send_back", "id": "q1", "text": "Edited", "cwd": "/r/repo"] as NSDictionary)
    }

    func testSendBacksBoxWrapsAndScrolls() {
        let long = Array(repeating: "A paragraph of the reviewer's reasons.", count: 60).joined(separator: "\n\n")
        let (alert, text) = QueuePanelViewController.feedbackAlert("Send back q1", "What?", long)
        XCTAssertEqual(text.string, long)
        XCTAssertTrue(text.isEditable)
        XCTAssertNotNil(text.enclosingScrollView)
        XCTAssertEqual(alert.buttons.first?.keyEquivalentModifierMask, .command)
    }

    // MARK: - The drawer

    func testTheDrawerShowsTheRecordAndItsActionsByState() {
        let d = FakeDaemon()
        let pane = UUID()
        let wt = dir!
        let (vc, spy) = panel(d, items: [["id": "q1", "state": "review", "title": "R"]])
        d.replies["queue_show"] = ["ok": true, "result": ["item": [
            "id": "q1", "state": "review", "title": "R", "spec": "Do the thing.", "worktree": wt, "base": "main",
            "pane": pane.uuidString, "file": "/r/repo/.cortland/queue/q1.md", "checks": "fail",
            "checks_explain": ["headline": "Checks failed: tests"], "verdict": "changes", "verdict_label": "Changes requested",
            "verdict_text": "Missing a test.", "review_model": "claude", "question": "Which?",
            "answers": [["by": "lead", "kind": "answer", "text": "The first."]],
        ] as [String: Any]]]
        vc.openDrawer("q1")
        XCTAssertEqual(vc.drawerId, "q1")
        XCTAssertEqual(vc.drawerItem?["spec"]?.stringValue, "Do the thing.")
        for closed in ["Do the thing.", "claude: Changes requested", "Status"] { XCTAssertFalse(texts(vc.view).contains(closed), closed) }
        for row in ["Original request", "How this was verified"] { press(vc, row) }
        for link in ["Output", "Read review"] { button(vc.view.subviews.last!, link)?.performClick(nil) }
        let shown = texts(vc.view)
        for s in ["\u{2190} Back", "Do the thing.", "Checks failed: tests", "claude: Changes requested", "Missing a test.",
                  "Which?", "lead (answer): The first.", "The work is finished. Look it over, then accept it or say what to change.", "Read the full review", "Review"].map({ $0 }) {
            XCTAssertTrue(shown.contains { $0 == s || $0.hasPrefix(s) }, "\(s) in \(shown)")
        }
        let actions = vc.drawerActions(vc.drawerItem ?? [:]).map(\.title)
        XCTAssertEqual(actions, ["Accept", "Send back\u{2026}", "Recheck", "Update", "Retry", "Drop",
                                 "Open spec", "Open diff", "Open"])
        vc.drawerActions(vc.drawerItem ?? [:]).first { $0.title == "Open diff" }?.run()
        XCTAssertEqual(spy.diffs.first?.0, wt)
        vc.drawerActions(vc.drawerItem ?? [:]).first { $0.title == "Open spec" }?.run()
        XCTAssertEqual(spy.files, ["/r/repo/.cortland/queue/q1.md"])
        d.replies["queue_set_lead"] = ["ok": true, "result": [:] as [String: Any]]
        vc.askText = { _, _, _ in "none" }
        vc.setLead("q1")
        XCTAssertEqual(d.asked.last as NSDictionary?,
                       ["action": "queue_set_lead", "id": "q1", "pane": "none", "cwd": "/r/repo"] as NSDictionary)
        XCTAssertEqual(vc.drawerActions(["id": .string("q2"), "state": .string("draft")]).map(\.title), ["Mark ready", "Drop"])
        XCTAssertEqual(vc.drawerActions(["id": .string("q2"), "state": .string("ready"), "unready": .bool(true)]).map(\.title),
                       ["Move to draft", "Drop"])
        XCTAssertEqual(vc.drawerActions(["id": .string("q2"), "state": .string("stale")]).map(\.title), ["Retry", "Drop"])
        vc.closeDrawer()
        XCTAssertNil(vc.drawerId)
        XCTAssertTrue(texts(vc.view).contains("NEEDS YOU"))
        // From Past runs: read only.
        vc.openDrawer("q1", readOnly: true)
        XCTAssertEqual(vc.drawerActions(vc.drawerItem ?? [:]).count, 0)
    }

    func testTheCardAndTheDrawerShowWeakenedTests() {
        let d = FakeDaemon()
        let weakened = "Weakened tests: test file deleted: tests/test_sort.py; test skipped: tests/test_page.py:12"
        let verdict = "It weakens tests, so its verdict (approved) isn't acted on.\n\nChecked the diff: it does it."
        let it: [String: Any] = [
            "id": "q1", "state": "review", "title": "Sort the results", "spec": "Sort by date, newest first.", "base": "main",
            "branch": "queue/q1-sort-the-results", "checks": "pass", "verdict": "needs_you", "verdict_label": "needs you",
            "verdict_text": verdict, "review_model": "opus", "weakened_tests": "allow", "weakened_text": weakened,
        ]
        let (vc, _) = panel(d, items: [it])
        XCTAssertTrue(texts(vc.view).contains(weakened), "\(texts(vc.view))")
        d.replies["queue_show"] = ["ok": true, "result": ["item": it]]
        vc.openDrawer("q1")
        let shown = texts(vc.view)
        XCTAssertTrue(shown.contains(weakened), "\(shown)")
        XCTAssertTrue(shown.contains { $0.contains("weakened tests: an agent may accept them") }, "\(shown)")
    }

    // MARK: - Evidence in the drawer

    /// A small PNG of one color.
    private func png(_ path: String, _ color: NSColor, size: NSSize = NSSize(width: 640, height: 400)) throws {
        let image = NSImage(size: size, flipped: false) { r in
            color.setFill()
            r.fill()
            NSColor.white.setFill()
            NSRect(x: r.midX - 60, y: r.midY - 30, width: 120, height: 60).fill()
            return true
        }
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    private func evidenceItem(_ id: String, spec: String = "Show the evidence.") throws -> [String: Any] {
        let folder = dir + "/reports/\(id)"
        try png(folder + "/before.png", .systemBlue)
        try png(folder + "/after.png", .systemGreen)
        try "ok\n".write(toFile: folder + "/test-output.log", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: folder + "/notes", withIntermediateDirectories: true)
        try "{}".write(toFile: folder + "/notes/result.json", atomically: true, encoding: .utf8)
        let files: [[String: Any]] = [
            ["path": folder + "/after.png", "name": "after.png", "kind": "image", "size": 1],
            ["path": folder + "/before.png", "name": "before.png", "kind": "image", "size": 1],
            ["path": folder + "/notes/result.json", "name": "notes/result.json", "kind": "text", "size": 2],
            ["path": folder + "/test-output.log", "name": "test-output.log", "kind": "text", "size": 3],
        ]
        return ["id": id, "state": "done", "title": "Show evidence", "spec": spec, "report": "Done.", "evidence": files]
    }

    private func views<T: NSView>(_ v: NSView, _ type: T.Type) -> [T] {
        ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { views($0, type) }
    }

    /// Opens or closes the drawer's row with this name.
    private func press(_ vc: QueuePanelViewController, _ row: String) {
        let head = views(vc.view, QueueFoldRow.self).first { texts($0).first == row }.flatMap { views($0, QueuePressView.self).first }
        XCTAssertEqual(head?.accessibilityPerformPress(), true, row)
    }

    func testTheDrawerShowsEvidenceAsThumbnailsAndFileLinesAndOpensThem() throws {
        let d = FakeDaemon()
        let (vc, spy) = panel(d, items: [["id": "q1", "state": "done", "title": "Show evidence"]])
        vc.view.frame = NSRect(x: 0, y: 0, width: 420, height: 800)
        let it = try evidenceItem("q1")
        d.replies["queue_show"] = ["ok": true, "result": ["item": it]]
        vc.openDrawer("q1", readOnly: true)
        // Closed; then what the worker reported, with what's in it.
        XCTAssertFalse(texts(vc.view).contains("Worker reported"))
        press(vc, "How this was verified")
        XCTAssertTrue(texts(vc.view).contains("2 screenshots and 2 files, and its report"), "\(texts(vc.view))")
        XCTAssertTrue(views(vc.view, QueueEvidenceThumb.self).isEmpty)
        button(vc.view.subviews.last!, "Files")?.performClick(nil)
        vc.view.layoutSubtreeIfNeeded()
        let shown = texts(vc.view)

        let thumbs = views(vc.view, QueueEvidenceThumb.self)
        XCTAssertEqual(thumbs.map(\.path), [dir + "/reports/q1/after.png", dir + "/reports/q1/before.png"])
        XCTAssertEqual(thumbs.first?.toolTip, dir + "/reports/q1/after.png")
        XCTAssertEqual(thumbs.first?.frame.width, 120)
        XCTAssertTrue(shown.contains("after.png") && shown.contains("before.png"), "\(shown)")
        // Loaded off the main thread, scaled down.
        let deadline = Date() + 5
        while thumbs.contains(where: { $0.thumbnail == nil }) && Date() < deadline { pump() }
        for t in thumbs {
            let image = try XCTUnwrap(t.thumbnail, "\(t.path) never loaded")
            XCTAssertLessThanOrEqual(max(image.width, image.height), 480)
        }

        let lines = views(vc.view, NSButton.self).filter { $0.identifier?.rawValue == "queueEvidenceFile" }
        XCTAssertEqual(lines.map(\.title), ["notes/result.json", "test-output.log"])
        let font = try XCTUnwrap(lines.first?.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(font.isFixedPitch)
        XCTAssertEqual(font.pointSize, QueueTextStyle.body.size(wide: false))
        XCTAssertEqual(lines.first?.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, AppTheme.accent)

        // Text and images open in the editor.
        lines.last?.performClick(nil)
        thumbs.first?.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
                                                                         windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)))
        XCTAssertEqual(spy.files, [dir + "/reports/q1/test-output.log", dir + "/reports/q1/after.png"])
    }

    /// What a sandboxed worker saved never picks the app it opens in: only a
    /// real video leaves Cortland, for the app of its type.
    func testEvidenceOpensOnlyAVideoOutsideCortland() throws {
        let folder = Queue.evidenceDir(Queue.queueDir(dir), "qaaaa"), fm = FileManager.default
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let script = Data("#!/bin/sh\ntrue\n".utf8)
        let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypmp42".utf8) + Data(count: 4) + Data("mp42isom".utf8) + Data(count: 64)
        let inEditor = ["a.pdf", "demo", "demo.mp4", "run.command"]
        for (name, data) in [("a.pdf", Data("%PDF-1.4\n".utf8)), ("demo", script), ("demo.mp4", script), ("run.command", script), ("real.mp4", mp4)] {
            XCTAssertTrue(fm.createFile(atPath: folder + "/" + name, contents: data, attributes: [.posixPermissions: 0o755]), name)
        }
        let d = FakeDaemon()
        let (vc, spy) = panel(d, items: [["id": "qaaaa", "state": "done", "title": "Show evidence"]], root: dir)
        var opened: [(file: URL, app: URL)] = []
        vc.openFileInApp = { opened.append(($0, $1)) }
        let files = Queue.evidence(Queue.queueDir(dir), "qaaaa").map {
            ["path": $0.path, "name": $0.name, "kind": $0.kind, "size": $0.size] as [String: Any]
        }
        d.replies["queue_show"] = ["ok": true, "result": ["item": ["id": "qaaaa", "state": "done", "title": "Show evidence", "evidence": files]]]
        vc.openDrawer("qaaaa", readOnly: true)
        press(vc, "How this was verified")
        button(vc.view.subviews.last!, "Files")?.performClick(nil)
        func click(_ name: String) throws {
            let lines = views(vc.view, NSButton.self).filter { $0.identifier?.rawValue == "queueEvidenceFile" }
            try XCTUnwrap(lines.first { $0.title == name }, name).performClick(nil)
        }

        for name in inEditor { try click(name) }
        XCTAssertEqual(spy.files, inEditor.map { folder + "/" + $0 })
        XCTAssertTrue(opened.isEmpty, "\(opened)")

        let player = try XCTUnwrap(NSWorkspace.shared.urlForApplication(toOpen: UTType.mpeg4Movie))
        try click("real.mp4")
        XCTAssertEqual(opened.map(\.file.path), [folder + "/real.mp4"])
        XCTAssertEqual(opened.map(\.app), [player])

        // The same file, told by its own attribute to open in Terminal.
        let terminal = try XCTUnwrap(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal"))
        XCTAssertNotEqual(player, terminal)
        let openWith = try PropertyListSerialization.data(
            fromPropertyList: ["bundleidentifier": "com.apple.Terminal", "path": terminal.path, "version": 0] as [String: Any],
            format: .binary, options: 0)
        let set = openWith.withUnsafeBytes { setxattr(folder + "/real.mp4", "com.apple.LaunchServices.OpenWith", $0.baseAddress, $0.count, 0, 0) }
        XCTAssertEqual(set, 0, String(cString: strerror(errno)))
        XCTAssertEqual(NSWorkspace.shared.urlForApplication(toOpen: URL(fileURLWithPath: folder + "/real.mp4"))?.standardizedFileURL,
                       terminal.standardizedFileURL, "the attribute has no effect here, so the rest shows nothing")
        try click("real.mp4")
        XCTAssertEqual(opened.map(\.app), [player, player])
        XCTAssertEqual(spy.files.count, inEditor.count)
    }

    func testTheDrawerHasNoEvidenceSectionWithoutEvidence() {
        let d = FakeDaemon()
        let (vc, _) = panel(d, items: [["id": "q1", "state": "done", "title": "Plain"]])
        d.replies["queue_show"] = ["ok": true, "result": ["item": ["id": "q1", "state": "done", "title": "Plain", "report": "Done."]]]
        vc.openDrawer("q1")
        press(vc, "How this was verified")
        let shown = texts(vc.view)
        XCTAssertTrue(shown.contains("Its report"), "\(shown)")
        XCTAssertNotNil(button(vc.view, "Read report"))
        XCTAssertNil(button(vc.view, "Files"))
        XCTAssertTrue(views(vc.view, QueueEvidenceThumb.self).isEmpty)
        d.replies["queue_show"] = ["ok": true, "result": ["item": ["id": "q1", "state": "done", "title": "Plain", "evidence": [] as [Any]]]]
        vc.openDrawer("q1")
        XCTAssertTrue(texts(vc.view).contains("No report"))
        XCTAssertNil(button(vc.view, "Files"))
    }

    func testACardsEvidenceButtonOpensTheLatestPhaseWithEvidenceAtItsEvidence() throws {
        let d = FakeDaemon()
        let phases: [[String: Any]] = [["id": "q1", "evidence": 0], ["id": "q2", "evidence": 4], ["id": "q3", "evidence": 0]]
        let (vc, _) = panel(d, items: [["id": "q1", "state": "done", "title": "One", "stack": "s1"],
                                       ["id": "q2", "state": "done", "title": "Two", "stack": "s1"],
                                       ["id": "q3", "state": "done", "title": "Three", "stack": "s1"]],
                            stacks: [["id": "s1", "title": "Parser", "items": ["q1", "q2", "q3"],
                                      "ready": ["branch": "queue/s1", "commit": "abc", "base": "def", "phases": phases, "evidence": 4]]])
        vc.view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let needs = (vc.model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        let card = try XCTUnwrap(needs.first { $0["role"]?.stringValue == "stack_ready" })
        XCTAssertTrue(card["meta"]?.stringValue?.contains("4 evidence files") == true, "\(card)")
        XCTAssertEqual(vc.needsCardEvidenceId(card), "q2")
        let titles = vc.needsActions(card).compactMap { ($0 as? NSButton)?.title }
        XCTAssertEqual(titles, ["Open PR", "Copy branch", "Open diff", "Evidence", "Dismiss"])
        XCTAssertNotNil(button(vc.view, "Evidence"), "on the card")

        let long = Array(repeating: "A long spec line that pushes Evidence below the fold.", count: 40).joined(separator: "\n")
        d.replies["queue_show"] = ["ok": true, "result": ["item": try evidenceItem("q2", spec: long)]]
        button(vc.view, "Evidence")?.performClick(nil)
        XCTAssertEqual(vc.drawerId, "q2")
        let heading = try XCTUnwrap(views(vc.view, NSTextField.self).first { $0.stringValue == "Worker reported" })
        let scroll = try XCTUnwrap(heading.enclosingScrollView)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 100, "scrolled down to its files")
        XCTAssertNotNil(button(vc.view, "Hide files"))
        let visible = heading.convert(heading.bounds, to: scroll.contentView)
        XCTAssertTrue(scroll.contentView.bounds.contains(visible), "\(visible) in \(scroll.contentView.bounds)")

        // No evidence: no button; a held stack has it too.
        let none: Object = ["id": .string("s1"), "role": .string("stack_ready"),
                            "ready": .object(["phases": .array([.object(["id": .string("q1"), "evidence": .number(0)])])])]
        XCTAssertNil(vc.needsCardEvidenceId(none))
        XCTAssertFalse(vc.needsActions(none).contains { ($0 as? NSButton)?.title == "Evidence" })
        let held: Object = ["id": .string("s1"), "role": .string("stack_held"),
                            "held": .object(["phases": .array([.object(["id": .string("q3"), "evidence": .number(1)])])])]
        XCTAssertEqual(vc.needsActions(held).compactMap { ($0 as? NSButton)?.title }, ["Evidence"])
    }

    // MARK: - The rail, the sidebar and ⌃⇧Q

    func testControlShiftQTogglesTheQueuePanel() {
        let router = KeyboardCommandRouter()
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .shift], timestamp: 0,
                                     windowNumber: 0, context: nil, characters: "\u{11}", charactersIgnoringModifiers: "Q",
                                     isARepeat: false, keyCode: 12)!
        XCTAssertEqual(router.command(for: event, tabCount: 1), .showPanel(.queue))
        XCTAssertEqual(KeyboardCommand.showPanel(.queue).displayShortcut, "⌃⇧Q")
        // ⌘Q stays Quit, ⌃Q alone isn't the queue.
        for mods: NSEvent.ModifierFlags in [[.command], [.control], [.command, .shift]] {
            let other = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0,
                                         context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false,
                                         keyCode: 12)!
            XCTAssertNotEqual(router.command(for: other, tabCount: 1), .showPanel(.queue), "\(mods)")
        }
        XCTAssertEqual(SidebarPanel.fromPersistedName("queue"), .queue)
        XCTAssertEqual(SidebarPanel.queue.shortcut, "⌃⇧Q")
    }

    func testTheRailShowsTheQueueIconAndBadgeOnlyWhileTheQueueIsOn() {
        let bar = ActivityBarView(frame: NSRect(x: 0, y: 0, width: 44, height: 600))
        bar.queueEnabled = false
        bar.layoutSubtreeIfNeeded()
        bar.layout()
        XCTAssertFalse(bar._queueButtonShown)
        bar.updateQueueBadge(count: 3)
        XCTAssertNil(bar._queueBadgeText, "no badge while the queue is off")
        bar.queueEnabled = true
        bar.layout()
        XCTAssertTrue(bar._queueButtonShown)
        bar.updateQueueBadge(count: 3)
        XCTAssertEqual(bar._queueBadgeText, "3")
        bar.updateQueueBadge(count: 12)
        XCTAssertEqual(bar._queueBadgeText, "9+")
        bar.updateQueueBadge(count: 0)
        XCTAssertNil(bar._queueBadgeText)
        bar.updateQueueBadge(count: 1)
        bar.queueEnabled = false
        XCTAssertNil(bar._queueBadgeText, "turning the queue off takes the badge away")
    }

    func testTheSidebarMakesTheQueuePanelAndFallsBackToAgentsWhenTheQueueGoesOff() {
        let container = SidebarContainerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        container.setQueueEnabled(true)
        XCTAssertTrue(container.queueModel.counting)
        container.setVisible(true)
        container.showPanel(.queue)
        XCTAssertNotNil(container._queueController)
        XCTAssertTrue(container._queueController?.model === container.queueModel)
        XCTAssertTrue(container.queueModel.active)
        container.setQueueEnabled(false)
        XCTAssertEqual(container.currentPanel, .agents)
        XCTAssertFalse(container.queueModel.counting)
        XCTAssertFalse(container.queueModel.active)
    }

    func testQueueTabRendersWideHeaderAndMetroTracksAndPinnedDrawer() {
        let d = FakeDaemon()
        d.replies["queue_list"] = listReply(
            items: [
                ["id": "q1", "state": "done", "title": "One", "stack": "s1"],
                ["id": "q2", "state": "draft", "title": "Two", "stack": "s1", "file": "/r/repo/.cortland/queue/q2.md"],
            ],
            stacks: [["id": "s1", "title": "Parser", "items": ["q1", "q2"]]],
            proposals: [[
                "id": "paaaa", "title": "Full plan", "hands_off": "signoff", "default_worker": "claude",
                "default_reviewer": "agy --model gemini-4-neon-medium -i", "pane_open": true, "pane_label": "#089",
                "modes": Queue.handsOffJSON().map { $0.any },
                "choices": ["claude --model opus", "agy --model gemini-4-neon-medium -i"],
                "phases": [[
                    "label": "1 · Phase 1", "body": "Do the work.", "done_when": "verify",
                    "paths": ["Sources/Cortland/Queue/"],
                    "suggested": ["worker": "claude --model opus", "review_by": "agy --model gemini-4-neon-medium -i"],
                ]],
            ]]
        )
        d.replies["queue_status"] = ["ok": true, "result": ["running": false, "sandboxed": false, "max_running": 4]]
        let m = model(d)
        let vc = QueuePanelViewController(model: m, inTab: true)
        vc.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        let shown = texts(vc.view)
        XCTAssertTrue(shown.contains("Queue"), "\(shown)")
        XCTAssertTrue(shown.contains("Full plan"), "\(shown)")
        XCTAssertTrue(shown.contains("Do the work."), "\(shown)")
        XCTAssertTrue(shown.contains("Parser"), "\(shown)")
        XCTAssertEqual(vc.shortCommand("claude --model opus"), "opus")
        XCTAssertEqual(vc.shortCommand("agy --model gemini-4-neon-medium -i"), "gemini-4-neon-medium")
        // Ready-for-PR card targets latest phase.
        let readyCard: Object = [
            "id": .string("s1"), "role": .string("stack_ready"),
            "ready": .object(["phases": .array([.object(["id": .string("q1")]), .object(["id": .string("q2")])])]),
        ]
        XCTAssertEqual(vc.needsCardTargetId(readyCard), "q2")
        // Opening a draft item shows pinned Edit spec + Back controls.
        vc.openDrawer("q2")
        let drawerShown = texts(vc.view)
        XCTAssertTrue(drawerShown.contains("Edit spec"), "\(drawerShown)")
        XCTAssertTrue(drawerShown.contains("\u{2190} Back"), "\(drawerShown)")
    }

    // MARK: - Sections, one main action, the key, the sandbox line, messages

    /// A review card, a stack whose PR is open, a track and a loose item, as the full tab or the sidebar.
    private func structurePanel(_ d: FakeDaemon, wide: Bool, sandboxed: Bool = false,
                                verdict: String = "accept") -> QueuePanelViewController {
        d.replies["queue_list"] = listReply(items: [
            ["id": "q1", "state": "review", "title": "Needs review", "verdict": "accept", "verdict_text": "Looks right."],
            ["id": "q2", "state": "done", "title": "Accepted one", "stack": "s1"],
            ["id": "q3", "state": "running", "title": "Phase", "stack": "s2"],
            ["id": "q4", "state": "draft", "title": "Loose draft"],
        ], stacks: [
            ["id": "s1", "title": "Layout", "items": ["q2"],
             "ready": ["branch": "queue/s1", "commit": "abc", "base": "main",
                       "phases": [["id": "q2", "title": "Accepted one", "verdict": verdict,
                                   "verdict_text": "One.\n\nTwo.\nThree.\nFour."]]],
             "integration": ["status": "published", "next_action": "none",
                             "pr": ["url": "https://github.com/o/r/pull/12", "number": 12, "base": "main", "state": "OPEN"]]],
            ["id": "s2", "title": "Parser", "items": ["q3"]],
        ])
        d.replies["queue_status"] = ["ok": true, "result": ["running": true, "sandboxed": sandboxed, "gh": true]]
        let m = model(d)
        let vc = QueuePanelViewController(model: m, inTab: wide)
        vc.view.frame = NSRect(x: 0, y: 0, width: wide ? 1000 : 300, height: 900)
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        for _ in 0..<3 { vc.view.layoutSubtreeIfNeeded() }
        return vc
    }

    private func all(_ v: NSView, _ match: (NSView) -> Bool) -> [NSView] {
        (match(v) ? [v] : []) + v.subviews.flatMap { all($0, match) }
    }

    func testSectionHeadingsHaveARuleUnderThemAndMoreRoomBeforeThem() {
        for wide in [false, true] {
            let vc = structurePanel(FakeDaemon(), wide: wide)
            let content = vc.content
            let views = content.arrangedSubviews
            let heads = views.filter { $0.identifier?.rawValue.hasPrefix("queueFullWidth-section-") == true }
            let names = heads.compactMap { (($0 as? NSStackView)?.arrangedSubviews.first as? NSTextField)?.stringValue }
            XCTAssertEqual(names, wide ? ["NEEDS YOU", "TRACKS"] : ["NEEDS YOU", "TRACKS", "LOOSE ITEMS"], "wide: \(wide)")
            let itemGap = QueuePanelViewController.itemGap(wide: wide)
            let sectionGap = QueuePanelViewController.sectionGap(wide: wide)
            XCTAssertEqual(content.spacing, itemGap)
            XCTAssertGreaterThanOrEqual(sectionGap, 2 * itemGap - 4, "roughly twice the space inside a section")
            for head in heads {
                let parts = (head as? NSStackView)?.arrangedSubviews ?? []
                XCTAssertEqual(parts.count, 2)
                XCTAssertTrue(parts.last is QueueDivider, "a rule under the heading's text")
                XCTAssertEqual(parts.last?.frame.width ?? 0, head.frame.width, accuracy: 0.5, "the rule spans the section")
                XCTAssertGreaterThan(head.frame.width, 200)
                let before = views[views.firstIndex(of: head)! - 1]
                XCTAssertEqual(content.customSpacing(after: before), sectionGap, "wide: \(wide)")
            }
        }
    }

    func testEachCardHasAtMostOnePrimaryAndAnOpenPRsIsViewPR() {
        let d = FakeDaemon()
        let pane = UUID()
        let (vc, _) = panel(d, items: [
            ["id": "q1", "state": "review", "title": "R", "worktree": "/w/q1", "base": "main", "reviewer": "claude"],
            ["id": "q2", "state": "blocked", "title": "B", "pane": pane.uuidString],
            ["id": "q3", "state": "blocked", "title": "B2"],
            ["id": "q4", "state": "stale", "title": "S"],
            ["id": "q5", "state": "done", "title": "Open", "stack": "s1"],
            ["id": "q6", "state": "done", "title": "Ready", "stack": "s2"],
        ], stacks: [
            ["id": "s1", "title": "On a PR", "items": ["q5"], "ready": ["branch": "queue/s1", "commit": "abc", "base": "main"],
             "integration": ["status": "published", "next_action": "none",
                             "pr": ["url": "https://github.com/o/r/pull/12", "number": 12, "base": "main", "state": "OPEN"]]],
            ["id": "s2", "title": "No PR yet", "items": ["q6"], "ready": ["branch": "queue/s2", "commit": "def", "base": "main"]],
        ], status: ["sandboxed": false, "gh": true])
        let needs = (vc.model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
        func primaries(_ id: String) -> [String] {
            let card = needs.first { $0["id"]?.stringValue == id } ?? [:]
            return vc.needsActions(card).compactMap { $0 as? QueueActionButton }.filter(\.isPrimary).map(\.title)
        }
        XCTAssertEqual(primaries("q1"), ["Accept"])
        XCTAssertEqual(primaries("q2"), ["Answer\u{2026}"])
        XCTAssertEqual(primaries("q3"), ["Retry"], "no pane to answer in: Retry is its next step")
        XCTAssertEqual(primaries("q4"), ["Retry"])
        XCTAssertEqual(primaries("s1"), ["View PR"], "its PR is open: nothing else to do")
        XCTAssertEqual(primaries("s2"), ["Open PR"])
        // Every card as drawn has at most one.
        for card in all(vc.content, { $0.layer?.cornerRadius == 12 }) {
            let p = all(card) { ($0 as? QueueActionButton)?.isPrimary == true }
            XCTAssertLessThanOrEqual(p.count, 1, "\(texts(card))")
        }
    }

    func testAnAcceptedCardLeavesTheAgentsSignOffToTheDrawer() throws {
        for verdict in ["accept", "send_back", ""] {
            let vc = structurePanel(FakeDaemon(), wide: false, verdict: verdict)
            let card = try XCTUnwrap((vc.model.view["needs"]?.arrayValue ?? []).compactMap(\.objectValue)
                .first { $0["id"]?.stringValue == "s1" })
            XCTAssertNil(card["signoff"], verdict)
            XCTAssertNil(card["verdict"], verdict)
            XCTAssertNil(find(vc.content) { (($0 as? NSTextField)?.stringValue ?? "").hasPrefix("One.\nTwo.") }, verdict)
            XCTAssertEqual(all(vc.content) { ($0 as? NSTextField)?.stringValue == "Is this OK to accept?" }.count, 1,
                           "only the review card's: \(verdict)")
        }
    }

    func testTheKeyIsAFootnoteUnderARuleWithSmallerDots() throws {
        let vc = structurePanel(FakeDaemon(), wide: true)
        let views = vc.content.arrangedSubviews
        let key = try XCTUnwrap(views.first { $0.identifier?.rawValue == "queueFullWidth-key" } as? NSStackView)
        XCTAssertTrue(key.arrangedSubviews.first is QueueDivider)
        XCTAssertEqual(key.arrangedSubviews.first?.frame.width ?? 0, key.frame.width, accuracy: 0.5)
        let before = views[views.firstIndex(of: key)! - 1]
        XCTAssertEqual(vc.content.customSpacing(after: before), QueuePanelViewController.sectionGap(wide: true))
        XCTAssertGreaterThan(QueuePanelViewController.sectionGap(wide: true), vc.content.spacing, "more than between tracks")
        let dots = all(key) { $0 is QueueDotView }
        XCTAssertEqual(dots.count, 6)
        XCTAssertEqual(all(key) { $0 is QueueFixLinesView }.count, 1)
        XCTAssertEqual(texts(key).last, "fix")
        for dot in dots { XCTAssertEqual(dot.frame.width, 9) }
        let names = all(key) { $0 is NSTextField }.compactMap { $0 as? NSTextField }
        for n in names { XCTAssertEqual(n.font?.pointSize, QueueTextStyle.secondary.size(wide: true)) }
        XCTAssertNil(find(structurePanel(FakeDaemon(), wide: false).content) { $0.identifier?.rawValue == "queueFullWidth-key" },
                     "the sidebar has no key, as before")
    }

    func testTheSandboxNoticeIsOneQuietLine() throws {
        for wide in [false, true] {
            let vc = structurePanel(FakeDaemon(), wide: wide)
            let notice = try XCTUnwrap(find(vc.content) { $0.identifier?.rawValue == "queueSandboxNotice" } as? NSTextField)
            XCTAssertEqual(notice.stringValue, QueuePanelViewController.sandboxNotice)
            XCTAssertFalse(notice.cell?.wraps ?? true, "one line")
            XCTAssertEqual(notice.textColor, AppTheme.secondaryText)
            XCTAssertEqual(notice.font?.pointSize, QueueTextStyle.secondary.size(wide: wide))
            var up = notice.superview
            while let v = up, v !== vc.content {
                XCTAssertEqual(v.layer?.borderWidth ?? 0, 0, "not in a callout")
                up = v.superview
            }
            if wide {
                let views = vc.content.arrangedSubviews
                XCTAssertEqual(views.firstIndex(of: notice), 1, "right under the header")
            } else {
                let runner = try XCTUnwrap(notice.superview as? NSStackView)
                let i = try XCTUnwrap(runner.arrangedSubviews.firstIndex(of: notice))
                XCTAssertTrue(texts(runner.arrangedSubviews[i - 1]).contains { $0.contains("running") }, "under the runner's status")
            }
            XCTAssertNil(find(structurePanel(FakeDaemon(), wide: wide, sandboxed: true).content) {
                $0.identifier?.rawValue == "queueSandboxNotice"
            })
        }
    }

    func testAMessageGoesAfterItsDelayAndAnErrorStays() {
        let vc = structurePanel(FakeDaemon(), wide: false)
        vc.noticeLifetime = 0.1
        vc.say("Copied queue/s1", false)
        XCTAssertEqual(vc.notice, "Copied queue/s1")
        XCTAssertTrue(texts(vc.content).contains("Copied queue/s1"))
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(vc.notice, "")
        XCTAssertFalse(texts(vc.content).contains("Copied queue/s1"))

        // An error after a message: the message's timer doesn't take it.
        vc.say("Added q1 to the queue.", false)
        vc.say("It failed", true)
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(vc.notice, "It failed")
        XCTAssertTrue(texts(vc.content).contains("It failed"))
        // A newer message has its own time.
        vc.noticeLifetime = 0.2
        vc.say("First", false)
        RunLoop.main.run(until: Date() + 0.1)
        vc.say("Second", false)
        RunLoop.main.run(until: Date() + 0.15)
        XCTAssertEqual(vc.notice, "Second", "the first's timer leaves the second")
        RunLoop.main.run(until: Date() + 0.2)
        XCTAssertEqual(vc.notice, "")
    }

    // MARK: - Loose items' layout

    private func find(_ v: NSView, _ match: (NSView) -> Bool) -> NSView? {
        if match(v) { return v }
        for s in v.subviews { if let m = find(s, match) { return m } }
        return nil
    }

    /// Loose items: a draft, a ready one that can go back, a running one with an open and a done fix.
    private func loosePanel(_ d: FakeDaemon, width: CGFloat) -> QueuePanelViewController {
        d.replies["queue_list"] = listReply(items: [
            ["id": "q0", "state": "draft", "title": "Phase", "stack": "s1"],
            ["id": "q1", "state": "draft", "title": "Remember the width of the sidebar for each window after a restart"],
            ["id": "q2", "state": "ready", "title": "Short one", "unready": true],
            ["id": "q3", "state": "running", "title": "Parent"],
            ["id": "q4", "state": "draft", "title": "Open fix", "fix_of": "q3"],
            ["id": "q5", "state": "done", "title": "Done fix", "fix_of": "q3"],
        ], stacks: [["id": "s1", "title": "Parser", "items": ["q0"]]])
        d.replies["queue_status"] = ["ok": true, "result": ["running": true, "sandboxed": true]]
        let m = model(d)
        let vc = QueuePanelViewController(model: m, inTab: true)
        vc.view.frame = NSRect(x: 0, y: 0, width: width, height: 700)
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        // A flow view learns its height in one pass and its parent uses it in the next.
        for _ in 0..<3 { vc.view.layoutSubtreeIfNeeded() }
        return vc
    }

    /// The item's title, status and button as drawn, in its row's coordinates, y growing down.
    private func stationFrames(_ vc: QueuePanelViewController, _ id: String, button title: String) throws
        -> (title: NSRect, status: NSRect, button: NSRect) {
        let row = try XCTUnwrap(find(vc.view) { $0.identifier?.rawValue == "queueStation-\(id)" }, id)
        let item = try XCTUnwrap(((vc.model.view["loose"]?.arrayValue ?? []).compactMap(\.objectValue))
            .first { $0["id"]?.stringValue == id })
        func frame(_ v: NSView) -> NSRect {
            var r = row.convert(v.alignmentRect(forFrame: v.frame), from: v.superview)
            if !row.isFlipped { r.origin.y = row.bounds.height - r.maxY }
            return r
        }
        func field(_ key: String) throws -> NSRect {
            var text = try XCTUnwrap(item[key]?.stringValue)
            if key == "status" { text = "\(id) · \(text)" }
            return frame(try XCTUnwrap(find(row) { ($0 as? NSTextField)?.stringValue == text }, text))
        }
        return (try field("label"), try field("status"), frame(try XCTUnwrap(button(row, title), title)))
    }

    func testLooseItemsInTheFullTabPutTheButtonBelowTheStatus() throws {
        let d = FakeDaemon()
        let vc = loosePanel(d, width: 1000)
        for (id, title) in [("q1", "Mark ready"), ("q2", "Move to draft")] {
            let f = try stationFrames(vc, id, button: title)
            XCTAssertGreaterThanOrEqual(f.status.minY, f.title.maxY, id)
            XCTAssertGreaterThanOrEqual(f.button.minY, f.status.maxY, id)
            XCTAssertEqual(f.button.minX, f.title.minX, accuracy: 0.5, id)
        }
        let long = try stationFrames(vc, "q1", button: "Mark ready").title
        let short = try stationFrames(vc, "q2", button: "Move to draft").title
        XCTAssertGreaterThan(long.height, short.height * 1.5, "a long title wraps")

        // The left column names them, and counts open items and fixes only.
        let shown = texts(vc.view)
        XCTAssertTrue(shown.contains("Loose items"), "\(shown)")
        XCTAssertTrue(shown.contains("4 open"), "\(shown)")
        XCTAssertFalse(shown.contains("LOOSE ITEMS"), "\(shown)")
        XCTAssertNotNil(find(vc.view) { $0.identifier?.rawValue == "queueStation-q4" }, "its fix is still under it")
    }

    func testLooseItemsInTheSidebarPutTheButtonOnItsOwnLineInLineWithTheTitle() throws {
        let vc = loosePanel(FakeDaemon(), width: 280)
        for (id, title) in [("q1", "Mark ready"), ("q2", "Move to draft")] {
            let f = try stationFrames(vc, id, button: title)
            XCTAssertGreaterThanOrEqual(f.status.minY, f.title.maxY, id)
            XCTAssertGreaterThanOrEqual(f.button.minY, f.status.maxY, id)
            XCTAssertEqual(f.button.minX, f.title.minX, accuracy: 0.5, id)
        }
    }

    /// Ids are on the line under a station's title and on a stack's card, never in a title. Saved as
    /// queue-ids-<width>.png under the temporary folder.
    func testStationRowsAndStackCardsShowTheirIds() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-ids")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for width: CGFloat in [1000, 280] {
            let vc = structurePanel(FakeDaemon(), wide: width == 1000)
            vc.view.appearance = NSAppearance(named: .darkAqua)
            vc.view.frame = NSRect(x: 0, y: 0, width: width, height: 900)
            vc.view.layoutSubtreeIfNeeded()
            if width == 280 {
                button(vc.view, "\u{25B8} Parser")?.performClick(nil)
                vc.view.layoutSubtreeIfNeeded()
            }
            let row = try XCTUnwrap(find(vc.view) { $0.identifier?.rawValue == "queueStation-q3" }, "\(width)")
            let line = try XCTUnwrap(find(row) { ($0 as? NSTextField)?.stringValue.hasPrefix("q3 · ") == true }, "\(texts(row))")
            XCTAssertFalse(line.isHiddenOrHasHiddenAncestor)
            XCTAssertGreaterThan(line.frame.width, 0)
            XCTAssertTrue(texts(row).contains("1 · Phase"), "the title is as it was: \(texts(row))")
            let shown = texts(vc.view)
            XCTAssertTrue(shown.contains("PR #12 open · s1 · onto main"), "\(width): \(shown)")
            XCTAssertTrue(shown.contains("Layout"), "\(width): \(shown)")
            XCTAssertTrue(shown.contains { $0.hasPrefix("s2 · ") }, "the track, \(width): \(shown)")

            vc.view.wantsLayer = true
            vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
            let rep = try XCTUnwrap(vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds))
            vc.view.effectiveAppearance.performAsCurrentDrawingAppearance { vc.view.cacheDisplay(in: vc.view.bounds, to: rep) }
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: folder.appendingPathComponent("queue-ids-\(Int(width)).png"))
        }
    }

    // MARK: - Fix lines

    func testFixLinesConnectEachFixToWhatItFixes() {
        XCTAssertEqual(QueueFixLines.rows([]), [])
        XCTAssertEqual(QueueFixLines.rows([1]), [QueueFixLines(depth: 1)])
        XCTAssertEqual(QueueFixLines.rows([1, 2, 1]), [
            QueueFixLines(depth: 1, more: true, child: true),
            QueueFixLines(depth: 2, through: [1]),
            QueueFixLines(depth: 1),
        ])
        XCTAssertEqual(QueueFixLines.rows([1, 2, 3, 4]).map(\.depth), [1, 2, 3, 3], "three deep at most")
    }

    func testFixesHangOnLinesInTheFullTabAndTheSidebar() throws {
        for wide in [true, false] {
            let d = FakeDaemon()
            d.replies["queue_list"] = listReply(items: [
                ["id": "q1", "state": "done", "title": "Separate lock waits from execution timeouts", "stack": "s1"],
                ["id": "q2", "state": "draft", "title": "Coordinate heavy verification", "stack": "s1"],
                ["id": "q3", "state": "done", "title": "First fix with a title long enough to wrap", "stack": "s1", "fix_of": "q1"],
                ["id": "q4", "state": "running", "title": "Fix of the fix", "stack": "s1", "fix_of": "q3"],
                ["id": "q5", "state": "draft", "title": "Second fix", "stack": "s1", "fix_of": "q1"],
                ["id": "q6", "state": "running", "title": "Loose parent"],
                ["id": "q7", "state": "draft", "title": "Loose fix", "fix_of": "q6"],
            ], stacks: [["id": "s1", "title": "Reliability", "items": ["q1", "q3", "q4", "q5", "q2"]]])
            d.replies["queue_status"] = ["ok": true, "result": ["running": true, "sandboxed": true]]
            let m = model(d)
            let vc = QueuePanelViewController(model: m, inTab: wide)
            vc.view.frame = NSRect(x: 0, y: 0, width: wide ? 1000 : 300, height: 800)
            m.follow(directory: "/r/repo", paneId: "")
            m.refresh()
            if !wide { button(vc.view, "\u{25B8} Reliability")?.performClick(nil) }
            for _ in 0..<3 { vc.view.layoutSubtreeIfNeeded() }
            func row(_ id: String) throws -> NSView {
                try XCTUnwrap(find(vc.view) { $0.identifier?.rawValue == "queueStation-\(id)" }, "\(id) wide: \(wide)")
            }
            func lines(_ id: String) throws -> QueueFixLines {
                try XCTUnwrap(find(try row(id)) { $0 is QueueFixLinesView } as? QueueFixLinesView, id).lines
            }
            XCTAssertEqual(try lines("q3"), QueueFixLines(depth: 1, more: true, child: true))
            XCTAssertEqual(try lines("q4"), QueueFixLines(depth: 2, through: [1]))
            XCTAssertEqual(try lines("q5"), QueueFixLines(depth: 1))
            XCTAssertEqual(try lines("q7"), QueueFixLines(depth: 1))
            // The rows touch, so a line that runs on has no break.
            let a = try row("q3"), b = try row("q4")
            let fa = a.convert(a.bounds, to: vc.view), fb = b.convert(b.bounds, to: vc.view)
            XCTAssertEqual(vc.view.isFlipped ? fa.maxY : fa.minY, vc.view.isFlipped ? fb.minY : fb.maxY, accuracy: 0.5)
        }
    }

    func testClickingALooseItemOpensItsDetailsAndItsButtonDoesNot() throws {
        for width: CGFloat in [1000, 280] {
            let d = FakeDaemon()
            let vc = loosePanel(d, width: width)
            d.asked = []
            let row = try XCTUnwrap(find(vc.view) { $0.identifier?.rawValue == "queueStation-q1" })
            button(row, "Mark ready")?.performClick(nil)
            XCTAssertEqual(d.asked.first?["action"] as? String, "queue_ready")
            XCTAssertEqual(d.asked.first?["id"] as? String, "q1")
            XCTAssertNil(vc.drawerId)
            let again = try XCTUnwrap(find(vc.view) { $0.identifier?.rawValue == "queueStation-q1" })
            func up(_ count: Int) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: 0, context: nil, eventNumber: 0, clickCount: count, pressure: 0))
            }
            func waitOutDoubleClick() {
                RunLoop.main.run(until: Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.2))
            }
            // A double-click opens the item (nothing runs here), not its details.
            again.mouseUp(with: try up(1))
            again.mouseUp(with: try up(2))
            waitOutDoubleClick()
            XCTAssertNil(vc.drawerId)
            XCTAssertTrue(vc.notice.hasPrefix("No worker of"), vc.notice)
            // A single click opens its details, once the double-click interval is past.
            again.mouseUp(with: try up(1))
            XCTAssertNil(vc.drawerId)
            waitOutDoubleClick()
            XCTAssertEqual(vc.drawerId, "q1")
        }
    }

    func testRunningClockTicksInMemoryAndShowsRevisionRoundAfterSendBack() {
        let d = FakeDaemon()
        let start = ISO8601DateFormatter().date(from: "2026-12-17T09:46:40Z")!
        d.replies["queue_list"] = listReply(
            items: [[
                "id": "q1", "state": "running", "title": "Fix",
                "running_since": "2026-12-17T09:46:40Z",
                "review_round": 1,
            ]]
        )
        d.replies["queue_status"] = ["ok": true, "result": ["running": true]]
        let m = model(d)
        var nowTime = start.addingTimeInterval(180)
        m.now = { nowTime }
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        let askedBefore = d.asked.count
        let firstStatus = m.view["loose"]?.arrayValue?.first?.objectValue?["status"]?.stringValue
        XCTAssertEqual(firstStatus, "Revising (round 2) · 3m")
        // Advancing clock and ticking updates elapsed time without hitting cortlandd.
        nowTime = start.addingTimeInterval(360)
        m.tickClock()
        XCTAssertEqual(d.asked.count, askedBefore, "clock tick must not poll cortlandd")
        let secondStatus = m.view["loose"]?.arrayValue?.first?.objectValue?["status"]?.stringValue
        XCTAssertEqual(secondStatus, "Revising (round 2) · 6m")
    }

    func testNamedTextAndButtonSizesFollowWidth() {
        XCTAssertEqual(QueueTextStyle.title.size(wide: false), 13)
        XCTAssertEqual(QueueTextStyle.title.size(wide: true), 14)
        XCTAssertEqual(QueueTextStyle.body.size(wide: false), 12)
        XCTAssertEqual(QueueTextStyle.body.size(wide: true), 13)
        XCTAssertEqual(QueueTextStyle.secondary.size(wide: false), 11)
        XCTAssertEqual(QueueTextStyle.secondary.size(wide: true), 12)
        XCTAssertEqual(QueueTextStyle.heading.size(wide: false), 11)
        XCTAssertEqual(QueueTextStyle.heading.size(wide: true), 12)
        XCTAssertEqual(QueueTextStyle.heading.defaultWeight, .semibold)

        // QueueActionButton keeps its regular/13pt size across disable, re-enable and retitle.
        let wideBtn = QueueActionButton("Accept", primary: true, fontSize: 13, controlSize: .regular) {}
        XCTAssertEqual(wideBtn.controlSize, .regular)
        XCTAssertEqual(wideBtn.font?.pointSize, 13)
        wideBtn.isEnabled = false
        XCTAssertEqual(wideBtn.controlSize, .regular)
        XCTAssertEqual(wideBtn.font?.pointSize, 13)
        wideBtn.title = "Accepted"
        XCTAssertEqual(wideBtn.controlSize, .regular)
        XCTAssertEqual(wideBtn.font?.pointSize, 13)
        wideBtn.isEnabled = true
        XCTAssertEqual(wideBtn.controlSize, .regular)
        XCTAssertEqual(wideBtn.font?.pointSize, 13)

        // A narrow full tab uses sidebar sizes; a wide full tab uses full-tab sizes.
        let d = FakeDaemon()
        d.replies["queue_list"] = listReply(items: [["id": "q1", "state": "draft", "title": "Draft item"]])
        d.replies["queue_status"] = ["ok": true, "result": ["running": false, "sandboxed": false]]
        let m = model(d)
        let vc = QueuePanelViewController(model: m, inTab: true)
        vc.view.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        XCTAssertEqual(button(vc.view, "Start runner")?.controlSize, .small)
        XCTAssertEqual(button(vc.view, "Start runner")?.font?.pointSize, 12)

        vc.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        vc.rebuild()
        XCTAssertEqual(button(vc.view, "Start runner")?.controlSize, .regular)
        XCTAssertEqual(button(vc.view, "Start runner")?.font?.pointSize, 13)
    }

    func testDrawerFormatsFinishedDateAndFallsBackWhenUnparseable() {
        let tz = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_US_POSIX")
        let formatted = QueuePanelViewController.formatFinishedDate("2026-12-19T13:15:45Z", timeZone: tz, locale: locale)
        XCTAssertNotEqual(formatted, "2026-12-19T13:15:45Z")
        XCTAssertTrue(formatted.contains("2026"), formatted)
        XCTAssertTrue(formatted.contains("19"), formatted)

        // Fractional seconds also parse.
        let frac = QueuePanelViewController.formatFinishedDate("2026-12-19T13:15:45.500Z", timeZone: tz, locale: locale)
        XCTAssertEqual(frac, formatted)

        // Unparseable strings fall back verbatim; empty stays empty.
        XCTAssertEqual(QueuePanelViewController.formatFinishedDate("not-a-date", timeZone: tz, locale: locale), "not-a-date")
        XCTAssertEqual(QueuePanelViewController.formatFinishedDate("", timeZone: tz, locale: locale), "")

        // Drawer displays the formatted date in its metadata grid.
        let d = FakeDaemon()
        let rawFinished = "2026-12-19T13:15:45Z"
        let (vc, _) = panel(d, items: [["id": "q1", "state": "done", "title": "Finished item", "finished": rawFinished]])
        d.replies["queue_show"] = ["ok": true, "result": ["item": [
            "id": "q1", "state": "done", "title": "Finished item", "finished": rawFinished,
        ] as [String: Any]]]
        vc.openDrawer("q1", readOnly: true)
        let shown = texts(vc.view)
        let expectedLocal = QueuePanelViewController.formatFinishedDate(rawFinished)
        XCTAssertTrue(shown.contains("Finished"), "\(shown)")
        XCTAssertTrue(shown.contains(expectedLocal), "expected \(expectedLocal) in \(shown)")
        XCTAssertFalse(shown.contains(rawFinished), "raw ISO string should be formatted in \(shown)")
    }

    private func pump() {
        RunLoop.main.run(until: Date() + 0.05)
    }
}

private extension JSONValue {
    /// As JSONSerialization would give it.
    var any: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .array(let a): return a.map(\.any)
        case .object(let o): return o.mapValues(\.any)
        default: return NSNull()
        }
    }
}
