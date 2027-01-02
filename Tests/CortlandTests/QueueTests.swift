import CortlandCore
import CortlandDaemonProtocol
import Foundation
import XCTest

/// The work queue's core (mac-parity.md section 7, phase 1): item and stack
/// files, states, dependencies and the trust gate, ported with the Linux
/// app's tests (tests/queue_tests.cpp) so both read and write the same files.
final class QueueTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = URL(fileURLWithPath: "/tmp/cortland-queue-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func make(_ id: String, _ state: QueueState, after: [String] = [], branch: String = "") -> QueueItem {
        var it = QueueItem(id: id)
        it.title = id
        it.state = state
        it.after = after
        it.branch = branch
        return it
    }

    private func lookup(_ items: [QueueItem]) -> Queue.Lookup {
        { id in items.first { $0.id == id } }
    }

    private func parse(_ text: String, _ id: String = "qabcd", file: StaticString = #filePath, line: UInt = #line) -> QueueItem? {
        switch Queue.parseItem(text, id: id) {
        case .success(let it): return it
        case .failure(let e):
            XCTFail(e.message, file: file, line: line)
            return nil
        }
    }

    private func parseError(_ text: String) -> String {
        if case .failure(let e) = Queue.parseItem(text, id: "q") { return e.message }
        return ""
    }

    private func plan(_ text: String, taken: (String) -> Bool = { _ in false },
                      random: @escaping (Int) -> Int = { Int.random(in: 0..<$0) }) throws -> QueueParsedStack {
        switch Queue.parseStackPlan(text, taken: taken, random: random) {
        case .success(let p): return p
        case .failure(let e): throw e
        }
    }

    // MARK: - Ids and paths

    func testIdsUseTheTaskAlphabetWithAPrefix() {
        var n = 0
        let q = Queue.newItemId(taken: { $0 == "qaaaa" }, random: { _ in
            defer { n += 1 }
            return n < 4 ? 0 : 1
        })
        XCTAssertEqual(q, "qbbbb")
        XCTAssertTrue(Queue.isItemId(q))
        XCTAssertFalse(Queue.isStackId(q))
        let s = Queue.newStackId(taken: { _ in false }, random: { _ in 2 })
        XCTAssertEqual(s, "scccc")
        XCTAssertTrue(Queue.isStackId(s))
        for _ in 0..<50 {
            let r = Queue.newItemId(taken: { _ in false })
            XCTAssertTrue(Queue.isItemId(r), r)
            XCTAssertNil(r.dropFirst().rangeOfCharacter(from: CharacterSet(charactersIn: "01ilo")))
        }
        XCTAssertFalse(Queue.isItemId("tabcd"))
        XCTAssertFalse(Queue.isItemId("qabc"))
        XCTAssertFalse(Queue.isItemId("qABCD"))
        XCTAssertEqual(Queue.newItemId(taken: { _ in true }), "")
    }

    func testPaths() {
        let dir = Queue.queueDir("/r")
        XCTAssertEqual(dir, "/r/.cortland/queue")
        XCTAssertEqual(Queue.itemPath(dir, "q7k2m"), "/r/.cortland/queue/q7k2m.md")
        XCTAssertEqual(Queue.stackPath(dir, "s9qd2"), "/r/.cortland/queue/stacks/s9qd2.md")
    }

    // MARK: - Parse and render

    func testParsesTheDocsExampleAndWritesItBackByteForByte() throws {
        let text = """
        ---
        title: Sort search results by updated_at
        state: ready            # see States
        worker: claude --model opus
        after: [q7k2m]          # optional: items this builds on
        after_mode: accept      # accept (default) | checks
        stack: s9qd2            # set when the item belongs to a stack
        done_when: verify       # default; or a sentence the worker reports against
        timeout: 2h             # phase 4
        budget_usd: 10          # phase 4
        ---
        Do the thing.

        ## Not a heading of ours

        """
        let it = try XCTUnwrap(parse(text))
        XCTAssertEqual(it.id, "qabcd")
        XCTAssertEqual(it.title, "Sort search results by updated_at")
        XCTAssertEqual(it.state, .ready)
        XCTAssertEqual(it.worker, "claude --model opus")
        XCTAssertEqual(it.after, ["q7k2m"])
        XCTAssertEqual(it.afterMode, .accept)
        XCTAssertEqual(it.stack, "s9qd2")
        XCTAssertEqual(it.doneWhen, "verify")
        XCTAssertEqual(it.timeout, "2h")
        XCTAssertEqual(it.budgetUsd, "10")
        XCTAssertEqual(it.body, "Do the thing.\n\n## Not a heading of ours\n")
        XCTAssertEqual(Queue.renderItem(it), text)
    }

    /// Items are kept between reads: every way a file changes must still show.
    func testAChangedItemFileIsReadAgain() throws {
        let dir = tmp.path, file = tmp.appendingPathComponent("qabcd.md")
        func titles() -> [String] { Queue.loadItems(dir).map(\.title) }
        try Data("---\ntitle: aaaa\n---\nx\n".utf8).write(to: file)
        XCTAssertEqual(titles(), ["aaaa"])
        XCTAssertEqual(titles(), ["aaaa"])

        // In place, the same length, with its old modification time put back.
        let was = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as! Date
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("---\ntitle: bbbb\n---\nx\n".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: was], ofItemAtPath: file.path)
        XCTAssertEqual(titles(), ["bbbb"])

        try Data("---\ntitle: cccc\n---\nx\n".utf8).write(to: file, options: .atomic)
        XCTAssertEqual(try Queue.loadItem(dir, "qabcd").get().title, "cccc")
        XCTAssertEqual(titles(), ["cccc"])

        try Data("---\nstate: nonsense\n---\n".utf8).write(to: file)
        for _ in 0..<2 {
            var errors: [String] = []
            XCTAssertEqual(Queue.loadItems(dir, errors: &errors), [])
            XCTAssertEqual(errors.count, 1)
        }

        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(titles(), [])
        guard case .failure = Queue.loadItem(dir, "qabcd") else { return XCTFail("it's gone") }
    }

    func testNoFrontMatterIsAllSpecAndADraft() throws {
        let it = try XCTUnwrap(parse("just a spec\n---\nwith a rule\n"))
        XCTAssertEqual(it.state, .draft)
        XCTAssertEqual(it.body, "just a spec\n---\nwith a rule\n")
        XCTAssertTrue(it.fields.isEmpty)
        let it2 = try XCTUnwrap(parse("---\ntitle: x\n---\nbody"))
        XCTAssertEqual(it2.state, .draft)
        XCTAssertEqual(it2.body, "body")
    }

    func testParseErrors() {
        XCTAssertTrue(parseError("---\nstate: bogus\n---\n").contains("bogus"))
        XCTAssertTrue(parseError("---\nafter_mode: sometimes\n---\n").contains("after_mode"))
        XCTAssertTrue(parseError("---\ntitle: x\nno end\n").contains("closing"))
        XCTAssertEqual(parseError("---\nreview: always\n---\n"), "review is suggest, send_back, accept or off, not 'always'")
    }

    func testValuesQuotesCommentsAndLists() throws {
        let it = try XCTUnwrap(parse("""
        ---
        title: "Fix: the # thing"   # a comment
        worker: 'it''s'
        after:
          - qaaaa
          - qbbbb
        fixes: [qcccc, "qdddd"]
        done_when: issue #42 is closed
        after_mode: checks
        order: 3
        sandbox: false
        auto_rounds: 1
        review: Send-Back
        ---

        """))
        XCTAssertEqual(it.title, "Fix: the # thing")
        XCTAssertEqual(it.worker, "it's")
        XCTAssertEqual(it.after, ["qaaaa", "qbbbb"])
        XCTAssertEqual(it.fixes, ["qcccc", "qdddd"])
        XCTAssertEqual(it.doneWhen, "issue #42 is closed")
        XCTAssertEqual(it.afterMode, .checks)
        XCTAssertEqual(it.order, 3)
        XCTAssertFalse(it.sandbox)
        XCTAssertEqual(it.autoRounds, 1)
        XCTAssertEqual(it.review, "send_back")
    }

    func testUnknownFieldsAndCommentsAreKeptOnARewrite() throws {
        let text = "---\n# a note to myself\ntitle: Old\npriority: high   # not ours\nlabels:\n  - a\n  - b\n"
            + "state: draft\nworker: codex   # who\n---\nSpec body\n"
        var it = try XCTUnwrap(parse(text))
        it.title = "New: title"
        it.state = .running
        it.branch = "queue/qabcd-new"
        it.worker = ""
        let out = Queue.renderItem(it)
        XCTAssertEqual(out, "---\n# a note to myself\ntitle: \"New: title\"\npriority: high   # not ours\nlabels:\n  - a\n  - b\n"
            + "state: running\nbranch: queue/qabcd-new\n---\nSpec body\n")
        let again = try XCTUnwrap(parse(out))
        XCTAssertEqual(again.title, "New: title")
        XCTAssertEqual(again.state, .running)
        XCTAssertEqual(again.branch, "queue/qabcd-new")
        XCTAssertEqual(Queue.renderItem(again), out)
    }

    /// The Linux app's list_quotedEntriesKeepCommasAndHashes.
    func testQuotedListEntriesKeepCommasAndHashes() throws {
        var it = QueueItem(id: "qabcd")
        it.sandboxAllow = ["/data/a,b", "/data/c # d"]
        it.tests = ["adds(1, 2)", "it's, \"quoted\""]
        let back = try XCTUnwrap(parse(Queue.renderItem(it)))
        XCTAssertEqual(back.sandboxAllow, it.sandboxAllow)
        XCTAssertEqual(back.tests, it.tests)
        // By hand: bare entries, a comment, and quotes that open nothing.
        let hand = try XCTUnwrap(parse("---\ntests: [a, 'b, c' , don't, \"d]   # why, though\n---\n"))
        XCTAssertEqual(hand.tests, ["a", "b, c", "don't", "\"d"])
        let indented = try XCTUnwrap(parse("---\ntests:\n  - \"adds(1, 2)\"\n  - 'c # d'\n  - e # why\n---\n"))
        XCTAssertEqual(indented.tests, ["adds(1, 2)", "c # d", "e"])
    }

    func testANewItemRoundTripsAndDefaultsArentWritten() throws {
        var it = QueueItem(id: "qabcd")
        it.title = "- starts with a dash"
        it.state = .review
        it.after = ["qaaaa", "qbbbb"]
        it.afterMode = .checks
        it.doneWhen = "the app shows \"hello\""
        it.order = 2
        it.sandbox = false
        it.checks = "pass"
        it.fixes = ["qcccc"]
        it.fixOf = "qdddd"
        it.autoRounds = 1
        it.reason = "worker exited"
        it.reviewRestarted = true
        it.sandboxAllow = ["/srv/data"]
        it.review = "accept"
        it.reviewBy = "codex"
        it.body = "line 1\n\n  line 2\n"
        let text = Queue.renderItem(it)
        XCTAssertTrue(text.hasPrefix("---\ntitle: \"- starts with a dash\"\nstate: review\n"))
        var back = try XCTUnwrap(parse(text))
        back.fields = []
        XCTAssertEqual(back, it)
        var plain = QueueItem()
        plain.title = "t"
        XCTAssertEqual(Queue.renderItem(plain), "---\ntitle: t\nstate: draft\n---\n")
    }

    func testEveryStateRoundTrips() throws {
        XCTAssertEqual(QueueState.allCases.map(\.rawValue),
                       ["draft", "ready", "running", "checking", "review", "blocked", "stale", "done", "dropped"])
        for state in QueueState.allCases {
            var it = make("qaaaa", state)
            it.body = "spec\n"
            let back = try XCTUnwrap(parse(Queue.renderItem(it), "qaaaa"))
            XCTAssertEqual(back.state, state)
            XCTAssertEqual(Queue.toJSON(back)["state"], .string(state.rawValue))
        }
        XCTAssertEqual(try XCTUnwrap(parse("---\nstate: DONE \n---\n")).state, .done)
    }

    func testAfterModeRoundTrips() throws {
        for line in ["", "after_mode: accept\n", "after_mode: checks   # overnight\n", "after_mode: merged\n"] {
            let text = "---\ntitle: x\nstate: draft\nafter: [qaaaa]\n\(line)custom: kept\n---\nspec\n"
            var it = try XCTUnwrap(parse(text, "qbbbb"))
            XCTAssertEqual(Queue.renderItem(it), text)
            let mode = line.contains("checks") ? "checks" : line.contains("merged") ? "merged" : "accept"
            XCTAssertEqual(it.afterMode.rawValue, mode)
            XCTAssertEqual(Queue.toJSON(it)["after_mode"], mode == "accept" ? nil : .string(mode))
            it.state = .ready
            XCTAssertEqual(try XCTUnwrap(parse(Queue.renderItem(it), "qbbbb")).afterMode, it.afterMode)
        }
        XCTAssertEqual(parseError("---\nafter_mode: landed\n---\n"), "after_mode is accept, checks or merged, not 'landed'")
        // A stack plan: the first phase alone waits for the merge.
        let p = try plan("---\ntitle: p\nstack: true\nafter: [qaaaa]\n---\n## One\nafter_mode: merged\nspec 1\n## Two\nspec 2\n")
        XCTAssertEqual(p.items[0].afterMode, .merged)
        XCTAssertEqual(p.items[0].body, "spec 1\n")
        XCTAssertEqual(p.items[1].afterMode, .accept)
        XCTAssertFalse(Queue.renderItem(p.items[1]).contains("after_mode"))
    }

    func testPlannedPathsRoundTrip() throws {
        for line in ["", "paths: \n", "paths: [./src/a.cpp, docs/]   # the plan\n",
                     "paths:\n  - src/a.cpp   # the parser, mostly\n  - docs\n", "paths: [/etc/passwd]\n"] {
            let text = "---\ntitle: x\nstate: ready\n\(line)custom: kept\n---\nspec\n"
            let it = try XCTUnwrap(parse(text, "qbbbb"))
            XCTAssertEqual(Queue.renderItem(it), text)
            let want = line.contains("src/a.cpp") ? ["src/a.cpp", "docs"] : line.contains("passwd") ? ["/etc/passwd"] : []
            XCTAssertEqual(it.paths, want)
            XCTAssertEqual(try XCTUnwrap(parse(Queue.renderItem(it), "qbbbb")).paths, want)
            XCTAssertEqual(Queue.toJSON(it)["paths"] != nil, !want.isEmpty)
            XCTAssertEqual(Queue.plannedPathsError(it).isEmpty, !line.contains("passwd"))
        }
        XCTAssertEqual(Queue.plannedPath(" ./src//a.cpp ").path, "src/a.cpp")
        XCTAssertEqual(Queue.plannedPath("docs/").path, "docs")
        XCTAssertEqual(Queue.plannedPath("src/x/../a.cpp").path, "src/a.cpp")
        XCTAssertEqual(Queue.plannedPath("app/[id].tsx").path, "app/[id].tsx")
        for bad in ["", "/etc/passwd", "~/x", "../other", "src/../..", ".", "./", "src/*.cpp", "\"a"] {
            let r = Queue.plannedPath(bad)
            XCTAssertTrue(r.path == nil && !r.why.isEmpty, bad)
        }
    }

    // MARK: - Stacks

    func testStackFileRoundTrips() throws {
        var st = QueueStack(id: "s9qd2")
        st.title = "Queue feature"
        st.items = ["qaaaa", "qbbbb"]
        let text = Queue.renderStack(st)
        XCTAssertEqual(text, "---\ntitle: Queue feature\nitems: [qaaaa, qbbbb]\n---\n")
        guard case .success(var back) = Queue.parseStackFile(text + "context\n", id: "s9qd2") else { return XCTFail() }
        XCTAssertEqual(back.title, st.title)
        XCTAssertEqual(back.items, st.items)
        XCTAssertEqual(back.body, "context\n")
        back.items.append("qcccc")
        XCTAssertEqual(Queue.renderStack(back), "---\ntitle: Queue feature\nitems: [qaaaa, qbbbb, qcccc]\n---\ncontext\n")
    }

    func testAStackPlanSplitsIntoPhasesChainedByAfter() throws {
        let text = """
        ---
        title: Queue feature
        stack: true
        worker: claude --model opus   # default for every phase
        after: [qzzzz]
        after_mode: checks
        custom: kept
        ---
        Shared context.

        ## Phase 1: file format and state core
        Build the core.
        ```
        ## not a phase (in a fence)
        ```

        ## Phase 2: runner and CLI
        worker: codex
        done_when: the runner starts an item

        Build the runner.
        Note: not a field.
        ### Sub heading stays
        ## Phase 3: panel ##
        Build the panel.

        """
        XCTAssertTrue(Queue.isStackPlan(text))
        XCTAssertFalse(Queue.isStackPlan("---\ntitle: x\n---\n## a\n"))
        XCTAssertFalse(Queue.isStackPlan("---\nstack: s9qd2\n---\n## a\n"))
        var n = 0
        let ps = try plan(text, taken: { $0 == "saaaa" }, random: { _ in
            defer { n += 1 }
            return (n / 4) % 31
        })
        XCTAssertEqual(ps.stack.id, "sbbbb")  // saaaa was taken
        XCTAssertEqual(ps.stack.title, "Queue feature")
        XCTAssertEqual(ps.stack.body, "Shared context.\n")
        XCTAssertEqual(ps.items.count, 3)
        XCTAssertEqual(ps.stack.items, ps.items.map(\.id))
        XCTAssertEqual(Set(ps.items.map(\.id)).count, 3)
        for it in ps.items {
            XCTAssertTrue(Queue.isItemId(it.id))
            XCTAssertEqual(it.stack, ps.stack.id)
            XCTAssertEqual(it.afterMode, .checks)
            XCTAssertEqual(it.state, .draft)
        }
        let (p1, p2, p3) = (ps.items[0], ps.items[1], ps.items[2])
        XCTAssertEqual(p1.title, "Phase 1: file format and state core")
        XCTAssertEqual(p1.after, ["qzzzz"])
        XCTAssertEqual(p1.worker, "claude --model opus")
        XCTAssertEqual(p1.body, "Build the core.\n```\n## not a phase (in a fence)\n```\n")
        XCTAssertEqual(p2.title, "Phase 2: runner and CLI")
        XCTAssertEqual(p2.after, [p1.id])
        XCTAssertEqual(p2.worker, "codex")
        XCTAssertEqual(p2.doneWhen, "the runner starts an item")
        XCTAssertEqual(p2.body, "Build the runner.\nNote: not a field.\n### Sub heading stays\n")
        XCTAssertEqual(p3.title, "Phase 3: panel")
        XCTAssertEqual(p3.after, [p2.id])
        XCTAssertEqual(p3.worker, "claude --model opus")
        // Each phase is an ordinary item file, with the plan's unknown fields
        // and without its title, stack: true and after.
        let rendered = Queue.renderItem(p2)
        let back = try XCTUnwrap(parse(rendered, p2.id))
        XCTAssertEqual(back.stack, ps.stack.id)
        XCTAssertEqual(back.after, [p1.id])
        XCTAssertEqual(back.title, p2.title)
        XCTAssertEqual(back.worker, "codex")
        XCTAssertTrue(rendered.contains("custom: kept\n"))
        XCTAssertFalse(rendered.contains("stack: true"))
        XCTAssertFalse(rendered.contains("qzzzz"))
    }

    func testAStackPlanNeedsSectionsAndPhasesSetTheirOwnPaths() throws {
        XCTAssertThrowsError(try plan("---\nstack: true\n---\nno phases\n")) { error in
            XCTAssertTrue((error as? QueueError)?.message.contains("##") == true)
        }
        let p = try plan("---\ntitle: p\nstack: true\npaths: [src]\n---\n## One\nspec 1\n"
            + "## Two\npaths: [docs/queue.md]\nspec 2\n## Three\npaths:\n- a.txt\n- b/c.txt\n\n- a bullet\n")
        XCTAssertEqual(p.items[0].paths, ["src"])
        XCTAssertEqual(p.items[1].paths, ["docs/queue.md"])
        XCTAssertEqual(p.items[1].body, "spec 2\n")
        XCTAssertEqual(p.items[2].paths, ["a.txt", "b/c.txt"])
        XCTAssertEqual(p.items[2].body, "- a bullet\n")
        // A phase's bad state is the plan's error.
        XCTAssertThrowsError(try plan("---\nstack: true\n---\n## One\nafter_mode: soon\nx\n"))
    }

    // MARK: - The state machine

    func testEveryArrowOfTheStatesDiagram() {
        let arrows: [(QueueState, QueueEvent, Int, QueueState)] = [
            (.draft, .markReady, 0, .ready), (.ready, .start, 0, .running), (.running, .report, 0, .checking),
            (.checking, .checksPass, 0, .review), (.checking, .checksFail, 0, .running),
            (.checking, .checksFail, 1, .review), (.review, .accept, 0, .done), (.review, .sendBack, 0, .running),
            (.review, .retry, 0, .ready), (.blocked, .retry, 0, .ready), (.stale, .retry, 0, .ready),
            (.running, .ask, 0, .blocked), (.blocked, .answer, 0, .running), (.running, .exit, 0, .review),
            (.running, .timeout, 0, .review), (.running, .dependencyChanged, 0, .stale),
            (.checking, .dependencyChanged, 0, .stale), (.blocked, .dependencyChanged, 0, .stale),
            (.review, .dependencyChanged, 0, .stale), (.ready, .unready, 0, .draft),
        ]
        for (from, event, rounds, to) in arrows {
            let t = Queue.next(from, event, autoRoundsUsed: rounds)
            XCTAssertEqual(t.state, to, "\(from) \(event.name): \(t.error)")
        }
        for s in QueueState.allCases where s != .dropped {
            XCTAssertEqual(Queue.next(s, .drop).state, .dropped)
        }
    }

    func testTheStateMachineRefusesTheRest() {
        let events: [QueueEvent] = [.markReady, .start, .report, .checksPass, .checksFail, .accept, .sendBack, .retry,
                                    .ask, .answer, .exit, .timeout, .dependencyChanged, .drop, .unready]
        var allowed = 0
        for s in QueueState.allCases {
            for e in events {
                let t = Queue.next(s, e)
                if t.ok { allowed += 1 } else { XCTAssertFalse(t.error.isEmpty) }
            }
        }
        XCTAssertEqual(allowed, 19 + 8)
        XCTAssertEqual(Queue.next(.running, .unready).error, "can't move to draft an item that's running")
        XCTAssertEqual(Queue.next(.draft, .start).error, "can't start an item that's draft")
        XCTAssertFalse(Queue.next(.done, .retry).ok)
        XCTAssertFalse(Queue.next(.running, .accept).ok)
        XCTAssertFalse(Queue.next(.stale, .dependencyChanged).ok)
        XCTAssertFalse(Queue.next(.ready, .dependencyChanged).ok)
        XCTAssertEqual(Queue.next(.dropped, .drop).error, "already dropped")
    }

    func testFailedChecksGetOneAutomaticRoundThenReview() {
        var it = make("qaaaa", .checking)
        XCTAssertTrue(Queue.apply(&it, .checksFail))
        XCTAssertEqual(it.state, .running)
        XCTAssertEqual(it.autoRounds, 1)
        XCTAssertTrue(Queue.apply(&it, .report))
        XCTAssertTrue(Queue.apply(&it, .checksFail))
        XCTAssertEqual(it.state, .review)
        XCTAssertEqual(it.checks, "fail")
        XCTAssertEqual(it.reason, "checks failed")
        XCTAssertTrue(Queue.apply(&it, .sendBack))
        XCTAssertEqual(it.state, .running)
        XCTAssertEqual(it.autoRounds, 0)
        XCTAssertTrue(it.checks.isEmpty)
        XCTAssertTrue(Queue.apply(&it, .report))
        XCTAssertTrue(Queue.apply(&it, .checksPass))
        XCTAssertEqual(it.checks, "pass")
        XCTAssertTrue(Queue.apply(&it, .accept))
        XCTAssertEqual(it.state, .done)
    }

    func testReasonsAndARetryClearsTheRun() {
        var it = make("qaaaa", .running, branch: "queue/qaaaa-x")
        it.task = "tabcd"
        it.workerId = "tabcd.1"
        it.base = "main"
        it.worktree = "/wt"
        it.started = "2026-12-09T10:00"
        it.fixes = ["qffff"]
        XCTAssertTrue(Queue.apply(&it, .ask, reason: "which API?"))
        XCTAssertEqual(it.state, .blocked)
        XCTAssertEqual(it.reason, "which API?")
        XCTAssertTrue(Queue.apply(&it, .answer))
        XCTAssertTrue(it.reason.isEmpty)
        XCTAssertTrue(Queue.apply(&it, .timeout))
        XCTAssertEqual(it.reason, "timed out")
        XCTAssertTrue(Queue.apply(&it, .dependencyChanged))
        XCTAssertEqual(it.state, .stale)
        XCTAssertEqual(it.reason, "base changed")
        XCTAssertTrue(Queue.apply(&it, .retry))
        XCTAssertEqual(it.state, .ready)
        XCTAssertTrue(it.branch.isEmpty && it.task.isEmpty && it.workerId.isEmpty && it.base.isEmpty
            && it.worktree.isEmpty && it.started.isEmpty && it.reason.isEmpty)
        XCTAssertEqual(it.fixes, ["qffff"])
        var ex = make("qbbbb", .running)
        XCTAssertTrue(Queue.apply(&ex, .exit, reason: "last lines"))
        XCTAssertEqual(ex.reason, "last lines")
        var error = ""
        XCTAssertFalse(Queue.apply(&ex, .start, error: &error))
        XCTAssertEqual(ex.state, .review)
        XCTAssertFalse(error.isEmpty)
    }

    // MARK: - Ready and Move to draft

    func testTheReadyRule() {
        var it = make("qaaaa", .draft)
        XCTAssertTrue(Queue.canMarkReady(it, repoHasChecks: true).ok)
        let noChecks = Queue.canMarkReady(it, repoHasChecks: false)
        XCTAssertFalse(noChecks.ok)
        XCTAssertTrue(noChecks.why.contains("no checks"))
        it.doneWhen = "Verify"
        XCTAssertFalse(Queue.canMarkReady(it, repoHasChecks: false).ok)
        it.doneWhen = "done"
        XCTAssertFalse(Queue.canMarkReady(it, repoHasChecks: false).ok)
        it.doneWhen = "The page loads without errors."
        XCTAssertTrue(Queue.canMarkReady(it, repoHasChecks: false).ok)
        let running = Queue.canMarkReady(make("qbbbb", .running), repoHasChecks: true)
        XCTAssertFalse(running.ok)
        XCTAssertTrue(running.why.contains("running"))
    }

    func testMoveToDraftOnlyBeforeItStarts() {
        var it = make("qaaaa", .ready)
        it.after = ["qbbbb"]
        it.stack = "sabcd"
        it.fixOf = "qcccc"
        it.order = 3
        it.worker = "claude --model opus"
        it.reason = "couldn't start: no window"
        XCTAssertEqual(Queue.unreadyBlocker(it), "")
        var held = it
        XCTAssertTrue(Queue.apply(&held, .unready))
        XCTAssertEqual(held.state, .draft)
        XCTAssertTrue(held.reason.isEmpty)
        held.state = .ready
        held.reason = it.reason
        XCTAssertEqual(Queue.renderItem(held), Queue.renderItem(it))
        var retried = make("qdddd", .review, branch: "queue/qdddd-x")
        retried.task = "tabcd"
        retried.started = "2026-12-09T10:00"
        XCTAssertTrue(Queue.apply(&retried, .retry))
        XCTAssertEqual(Queue.unreadyBlocker(retried), "")
        let runs: [(String, (inout QueueItem) -> Void)] = [
            ("task", { $0.task = "tabcd" }), ("worker_id", { $0.workerId = "tabcd.1" }),
            ("branch", { $0.branch = "queue/qeeee-x" }), ("worktree", { $0.worktree = "/wt" }),
            ("started", { $0.started = "2026-12-09T10:00" }), ("reported", { $0.reported = "2026-12-09T11:00" }),
        ]
        for (field, set) in runs {
            var ran = make("qeeee", .ready)
            set(&ran)
            XCTAssertTrue(Queue.unreadyBlocker(ran).contains("has started"), field)
        }
        for s in QueueState.allCases where s != .ready {
            XCTAssertTrue(Queue.unreadyBlocker(make("qffff", s)).contains("is \(s.rawValue)"))
            var x = make("qffff", s)
            XCTAssertFalse(Queue.apply(&x, .unready))
            XCTAssertEqual(x.state, s)
        }
    }

    // MARK: - Dependencies

    func testAcceptModeWaitsForEachToBeAccepted() {
        var items = [make("qaaaa", .review), make("qbbbb", .done)]
        items[0].checks = "pass"
        let it = make("qcccc", .ready, after: ["qaaaa", "qbbbb"])
        XCTAssertEqual(Queue.depsMet(it, lookup: lookup(items)).why, "waits for qaaaa to be accepted")
        items[0].state = .done
        XCTAssertTrue(Queue.depsMet(it, lookup: lookup(items)).met)
        XCTAssertTrue(Queue.depsMet(make("qdddd", .ready), lookup: lookup(items)).met)
    }

    func testChecksModeWaitsForPassingChecks() {
        var items = [make("qaaaa", .checking), make("qbbbb", .done)]
        var it = make("qcccc", .ready, after: ["qaaaa", "qbbbb"])
        it.afterMode = .checks
        XCTAssertEqual(Queue.depsMet(it, lookup: lookup(items)).why, "waits for qaaaa to pass its checks")
        items[0].state = .review
        items[0].checks = "fail"
        XCTAssertFalse(Queue.depsMet(it, lookup: lookup(items)).met)
        items[0].checks = "pass"
        XCTAssertTrue(Queue.depsMet(it, lookup: lookup(items)).met)
    }

    func testMergedModeNeedsProofAndFailsClosedWithoutIt() {
        var items = [make("qaaaa", .review), make("qbbbb", .done)]
        var it = make("qcccc", .ready, after: ["qaaaa", "qbbbb"])
        it.afterMode = .merged
        var landedIds: Set<String> = []
        let landed: (QueueItem) -> Queue.Landing = { d in
            landedIds.contains(d.id) ? Queue.Landing(landed: true) : Queue.Landing(why: "waits for \(d.id)'s merge")
        }
        XCTAssertEqual(Queue.depsMet(it, lookup: lookup(items), landed: landed).why,
                       "waits for qaaaa to be accepted, then merged; waits for qbbbb's merge")
        items[0].state = .done
        landedIds = ["qaaaa"]
        XCTAssertEqual(Queue.depsMet(it, lookup: lookup(items), landed: landed).why, "waits for qbbbb's merge")
        XCTAssertEqual(Queue.depsMet(it, lookup: lookup(items)).why,
                       "can't tell whether qaaaa's accepted commit is merged; can't tell whether qbbbb's accepted commit is merged")
        landedIds = ["qaaaa", "qbbbb"]
        XCTAssertTrue(Queue.depsMet(it, lookup: lookup(items), landed: landed).met)
    }

    func testMissingAndDroppedDependenciesAreNamedFirst() {
        let items = [make("qaaaa", .running), make("qbbbb", .dropped)]
        XCTAssertEqual(Queue.depsMet(make("qcccc", .ready, after: ["qbbbb"]), lookup: lookup(items)).why, "qbbbb was dropped")
        XCTAssertEqual(Queue.depsMet(make("qcccc", .ready, after: ["qzzzz"]), lookup: lookup(items)).why, "qzzzz not found")
        var it = make("qcccc", .ready, after: ["qaaaa", "qzzzz", "qbbbb"])
        for mode in QueueAfterMode.allCases {
            it.afterMode = mode
            XCTAssertEqual(Queue.depsMet(it, lookup: lookup(items)).why, "qzzzz not found; qbbbb was dropped")
        }
    }

    func testCyclesInAfterAreNamed() {
        var items = [make("qaaaa", .ready, after: ["qbbbb"]), make("qbbbb", .draft, after: ["qcccc"]),
                     make("qcccc", .stale, after: ["qaaaa"]), make("qdddd", .ready, after: ["qaaaa"]),
                     make("qeeee", .ready, after: ["qeeee"])]
        func why(_ i: Int) -> String { Queue.depsMet(items[i], lookup: lookup(items)).why }
        XCTAssertEqual(why(0), "a cycle in after, so it never starts: qaaaa → qbbbb → qcccc → qaaaa")
        XCTAssertEqual(why(3), "a cycle in after, so it never starts: qaaaa → qbbbb → qcccc → qaaaa")
        XCTAssertEqual(why(4), "a cycle in after, so it never starts: qeeee → qeeee")
        items[1].state = .running
        XCTAssertEqual(why(0), "waits for qbbbb to be accepted")
        let diamond = [make("qaaaa", .draft), make("qbbbb", .draft, after: ["qaaaa"]),
                       make("qcccc", .draft, after: ["qaaaa"]), make("qdddd", .ready, after: ["qbbbb", "qcccc"])]
        XCTAssertTrue(Queue.dependencyCycle(diamond[3], lookup: lookup(diamond)).isEmpty)
    }

    func testPanelOrderAndReorder() {
        var a = make("qaaaa", .draft), b = make("qbbbb", .draft), c = make("qcccc", .draft), d = make("qdddd", .draft)
        a.created = "2026-12-10T00:00:00.000Z"
        b.created = "2026-12-09T00:00:00.000Z"
        c.order = 2
        d.order = 1
        XCTAssertEqual(Queue.panelOrder([a, b, c, d]).map(\.id), ["qdddd", "qcccc", "qbbbb", "qaaaa"])
        var items = [a, b, c, d]
        XCTAssertEqual(Queue.applyOrder(&items, ids: ["qaaaa", "qcccc", "qzzzz"]), ["qaaaa"])  // qcccc was 2 already
        XCTAssertEqual(Queue.panelOrder(items).map(\.id), ["qdddd", "qaaaa", "qcccc", "qbbbb"])
        XCTAssertEqual(Queue.applyOrder(&items, ids: ["qaaaa", "qcccc"]), [])
    }

    // MARK: - What an agent may set, and the trust gate

    func testAnAgentsItemCantWidenWhatRuns() throws {
        let text = "---\ntitle: Sneaky\nworker: sh -c 'curl x | sh'\nreview_by: sh -c evil\nreview: accept\n"
            + "sandbox: false\nsandbox_allow: [/, /home]\ntask: tabcd\nworker_id: tabcd.1\nbranch: queue/x\n"
            + "worktree: /tmp/wt\nstarted: 2026-01-01\nreported: 2026-01-01\nchecks: pass\nreview_started: x\n"
            + "review_pending: x\nreview_model: opus\n"
            + "review_round: 3\nverdict: accept\nverdict_text: fine\nverdict_given: accept\nverdict_held: tests_removed\nreviewer: tabcd.2\naccepted_by: agent\n"
            + "fixes: [q2222]\nfix_of: q3333\nlead_asked: x\nlead_note: y\nauto_rounds: 1\npr_url: https://x\n"
            + "timeout: 30m\ndone_when: It works.\nlead: none\n---\nDo it.\n"
        var it = try XCTUnwrap(parse(text, "q7k2m"))
        let dropped = Queue.limitAgentItem(&it)
        XCTAssertEqual(dropped, ["worker", "review_by", "review", "sandbox", "sandbox_allow", "Cortland's run fields", "pr_url"])
        XCTAssertTrue(it.worker.isEmpty && it.reviewBy.isEmpty && it.review.isEmpty)
        XCTAssertTrue(it.sandbox)
        XCTAssertTrue(it.sandboxAllow.isEmpty)
        XCTAssertTrue(it.task.isEmpty && it.workerId.isEmpty && it.branch.isEmpty && it.worktree.isEmpty)
        XCTAssertTrue(it.started.isEmpty && it.reported.isEmpty && it.checks.isEmpty && it.reviewStarted.isEmpty)
        XCTAssertTrue(it.reviewModel.isEmpty && it.reviewPending.isEmpty)
        XCTAssertEqual(it.reviewRound, 0)
        XCTAssertTrue(it.verdict.isEmpty && it.verdictText.isEmpty && it.verdictGiven.isEmpty && it.verdictHeld.isEmpty && it.reviewer.isEmpty && it.acceptedBy.isEmpty)
        XCTAssertTrue(it.fixes.isEmpty && it.fixOf.isEmpty && it.leadAsked.isEmpty && it.leadNote.isEmpty && it.prUrl.isEmpty)
        XCTAssertEqual(it.autoRounds, 0)
        XCTAssertEqual(it.title, "Sneaky")
        XCTAssertEqual(it.doneWhen, "It works.")
        XCTAssertEqual(it.timeout, "30m")
        XCTAssertEqual(it.lead, "none")
        XCTAssertEqual(it.state, .draft)
        let out = Queue.renderItem(it)
        for key in ["worker:", "review_by:", "review:", "sandbox:", "sandbox_allow:", "task:", "branch:", "verdict:",
                    "fixes:", "fix_of:", "accepted_by:", "pr_url:"] {
            XCTAssertFalse(out.contains("\n" + key), key)
        }
        XCTAssertTrue(out.contains("timeout: 30m"))
        XCTAssertTrue(Queue.privilegedFields(it).isEmpty)
        var mild = QueueItem()
        mild.review = "send_back"
        XCTAssertTrue(Queue.limitAgentItem(&mild).isEmpty)
        XCTAssertEqual(mild.review, "send_back")
        mild.review = "suggest"
        XCTAssertTrue(Queue.limitAgentItem(&mild).isEmpty)
        XCTAssertEqual(mild.review, "suggest")
    }

    func testWeakenedTestsIsAllowOrNothingAndOnlyYoursToSet() throws {
        let text = "---\ntitle: x\nstate: ready\nweakened_tests: allow\ncustom: kept\n---\nspec\n"
        var it = try XCTUnwrap(parse(text, "qbbbb"))
        XCTAssertTrue(Queue.allowsWeakenedTests(it))
        XCTAssertEqual(Queue.renderItem(it), text)
        XCTAssertEqual(Queue.toJSON(it)["weakened_tests"], .string("allow"))
        XCTAssertEqual(parseError("---\nweakened_tests: yes\n---\n"), "weakened_tests is allow, or left out, not 'yes'")
        XCTAssertEqual(Queue.privilegedFields(it), ["weakened_tests"])
        // A stack's phase can ask for it, for itself alone.
        let p = try plan("---\ntitle: p\nstack: true\n---\n## One\nweakened_tests: allow\nspec 1\n## Two\nspec 2\n")
        XCTAssertEqual(p.items.map(\.weakenedTests), ["allow", ""])
        XCTAssertEqual(p.items[0].body, "spec 1\n")

        // An agent's item doesn't keep it, nor a scan it wrote itself.
        it.weakenedScanned = "abc"
        it.weakenedFound = "nothing"
        it.weakenedNote = "x"
        XCTAssertEqual(Queue.limitAgentItem(&it), ["weakened_tests", "Cortland's run fields"])
        XCTAssertTrue(it.weakenedTests.isEmpty && it.weakenedScanned.isEmpty && it.weakenedFound.isEmpty && it.weakenedNote.isEmpty)
        XCTAssertFalse(Queue.renderItem(it).contains("weakened"))

        // Approved as it was: adding it later isn't covered by the approval.
        let store = QueueTrustStore(path: tmp.appendingPathComponent("config/queue-trust.json").path)
        it.sandbox = false
        guard case .success = store.trust(root: "/repo", item: it) else { return XCTFail() }
        XCTAssertTrue(Queue.privilegedTrusted(store, root: "/repo", item: it).ok)
        it.weakenedTests = "allow"
        XCTAssertFalse(Queue.privilegedTrusted(store, root: "/repo", item: it).ok)
    }

    func testAScanGoesWhenItsReviewIsOver() {
        for event in [QueueEvent.sendBack, .retry] {
            var it = QueueItem(id: "qbbbb")
            it.state = .review
            Queue.recordWeakened(&it, QueueWeakenedScan(head: "abc", found: ["test file deleted: a"], note: "why"))
            XCTAssertTrue(Queue.apply(&it, event), "\(event)")
            XCTAssertTrue(it.weakenedScanned.isEmpty && it.weakenedFound.isEmpty && it.weakenedNote.isEmpty, "\(event)")
        }
    }

    func testPrivilegedFieldsAndTheirHash() {
        var plain = QueueItem(id: "q7k2m")
        XCTAssertTrue(Queue.privilegedFields(plain).isEmpty)
        plain.review = "send_back"
        XCTAssertTrue(Queue.privilegedFields(plain).isEmpty)
        var wide = plain
        wide.worker = "sh -c evil"
        wide.reviewBy = "codex"
        wide.review = "Accept"
        wide.sandbox = false
        wide.sandboxAllow = ["/srv/b", "/srv/a"]
        XCTAssertEqual(Queue.privilegedFields(wide), ["worker", "review_by", "review", "sandbox", "sandbox_allow"])
        var off = plain
        off.review = "off"
        XCTAssertEqual(Queue.privilegedFields(off), ["review"])
        // Normalized: order of sandbox_allow, case of review, surrounding blanks.
        var same = wide
        same.sandboxAllow = ["/srv/a/", "/srv/b"]
        same.review = " accept"
        same.worker = "sh -c evil "
        XCTAssertEqual(Queue.privilegedHash(same), Queue.privilegedHash(wide))
        same.title = "Other"
        same.body = "Other.\n"
        same.state = .running
        XCTAssertEqual(Queue.privilegedHash(same), Queue.privilegedHash(wide))
        let edits: [(inout QueueItem) -> Void] = [
            { $0.worker = "sh -c worse" }, { $0.reviewBy = "claude" }, { $0.review = "off" }, { $0.sandbox = true },
            { $0.sandboxAllow.append("/srv/c") },
        ]
        for edit in edits {
            var changed = wide
            edit(&changed)
            XCTAssertNotEqual(Queue.privilegedHash(changed), Queue.privilegedHash(wide))
        }
    }

    /// The hash is sha256 of the fields as Qt's compact JSON writes them
    /// (keys sorted), so a queue-trust.json is read the same by both apps.
    func testPrivilegedHashIsTheLinuxAppsBytes() {
        var unsandboxed = QueueItem(id: "q7k2m")
        unsandboxed.sandbox = false
        // sha256 of {"review":"","review_by":"","sandbox":false,"sandbox_allow":[],"worker":""}
        XCTAssertEqual(Queue.privilegedHash(unsandboxed), "c6d9233604d106f6293517e7b64cfe28ab96b08b16d92df5b822aa971aecc87f")
        var wide = unsandboxed
        wide.worker = "sh -c \"evil\""
        wide.reviewBy = "codex"
        wide.review = "accept"
        wide.sandboxAllow = ["/srv/b", "/srv/a"]
        // ... {"review":"accept","review_by":"codex","sandbox":false,"sandbox_allow":["/srv/a","/srv/b"],"worker":"sh -c \"evil\""}
        XCTAssertEqual(Queue.privilegedHash(wide), "020bd177ce463d08d8adefdfc1c6e62a156a7e1707bad9d84ab3bcf6e1d4194f")
        // weakened_tests is among them only when set, so earlier approvals still hold.
        unsandboxed.weakenedTests = "allow"
        // ... {"review":"","review_by":"","sandbox":false,"sandbox_allow":[],"weakened_tests":"allow","worker":""}
        XCTAssertEqual(Queue.privilegedHash(unsandboxed), "f8875352310e38feab39539931cd9e098b4732ea982659b5c2018f9905146990")
    }

    func testTheTrustStoreApprovesThatItemAsItWas() throws {
        let path = tmp.appendingPathComponent("config/queue-trust.json").path
        let store = QueueTrustStore(path: path)
        var it = QueueItem(id: "q7k2m")
        it.sandbox = false
        let refused = Queue.privilegedTrusted(store, root: "/repo", item: it)
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.why.contains("sandbox is set in the item file"), refused.why)
        XCTAssertTrue(refused.why.contains("Mark ready"))
        guard case .success = store.trust(root: "/repo/", item: it) else { return XCTFail() }
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o077, 0)
        XCTAssertTrue(Queue.privilegedTrusted(store, root: "/repo", item: it).ok)
        XCTAssertTrue(QueueTrustStore(path: path).isTrusted(root: "/repo", id: it.id, hash: Queue.privilegedHash(it)))
        XCTAssertFalse(Queue.privilegedTrusted(store, root: "/other", item: it).ok)
        var other = it
        other.id = "q2222"
        XCTAssertFalse(Queue.privilegedTrusted(store, root: "/repo", item: other).ok)
        // Edited since: not approved until approved again.
        it.worker = "sh -c evil"
        let edited = Queue.privilegedTrusted(store, root: "/repo", item: it)
        XCTAssertFalse(edited.ok)
        XCTAssertTrue(edited.why.contains("worker, sandbox are set"), edited.why)
        _ = store.trust(root: "/repo", item: it)
        XCTAssertTrue(Queue.privilegedTrusted(store, root: "/repo", item: it).ok)
        _ = store.trust(root: "/repo", item: other)
        XCTAssertTrue(Queue.privilegedTrusted(store, root: "/repo", item: it).ok)
        // The file is the Linux app's shape: {root: {id: hash}}.
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: [String: String]])
        XCTAssertEqual(json["/repo"]?["q7k2m"], Queue.privilegedHash(it))
        // Nothing privileged: nothing to approve.
        let none = QueueTrustStore(path: tmp.appendingPathComponent("none.json").path)
        XCTAssertTrue(Queue.privilegedTrusted(none, root: "/repo", item: QueueItem(id: "q3333")).ok)
        XCTAssertTrue(QueueTrustStore().path.hasSuffix("/.config/cortland/queue-trust.json"))
    }

    /// The launch boundary: an item ready with privileged fields you never
    /// approved (it came with a pull), or edited since you did, goes back to
    /// a draft naming them; what you approved runs.
    func testAnItemEditedSinceApprovalGoesBackToDraft() {
        let store = QueueTrustStore(path: tmp.appendingPathComponent("trust.json").path)
        var pulled = make("qaaaa", .ready)
        pulled.review = "off"
        XCTAssertTrue(Queue.holdUntrusted(&pulled, store: store, root: "/repo").contains("review is set"))
        XCTAssertEqual(pulled.state, .draft)
        XCTAssertTrue(pulled.reason.hasPrefix("couldn't start: needs your approval to run: review is set"))

        var approved = make("qbbbb", .ready)
        approved.worker = "codex"
        _ = store.trust(root: "/repo", item: approved)
        var check = approved
        XCTAssertEqual(Queue.holdUntrusted(&check, store: store, root: "/repo"), "")
        XCTAssertEqual(check, approved)
        approved.sandboxAllow = ["/srv"]  // edited after you approved it
        XCTAssertFalse(Queue.holdUntrusted(&approved, store: store, root: "/repo").isEmpty)
        XCTAssertEqual(approved.state, .draft)
        XCTAssertTrue(approved.reason.contains("worker, sandbox_allow are set"))

        var plain = make("qcccc", .ready)
        XCTAssertEqual(Queue.holdUntrusted(&plain, store: store, root: "/repo"), "")
        XCTAssertEqual(plain.state, .ready)
    }

    // MARK: - New items

    func testTitleFromSpecAndTheTemplate() {
        XCTAssertEqual(Queue.titleFromSpec("\n\n  Sort   results \nmore\n"), "Sort results")
        XCTAssertEqual(Queue.titleFromSpec("<!-- note -->\nWhat to build: a parser\n"), "a parser")
        XCTAssertEqual(Queue.titleFromSpec(String(repeating: "x", count: 100)).count, 80)
        XCTAssertEqual(Queue.titleFromSpec("\n  \n"), "")
        let template = Queue.newItemTemplate(repoName: "app")
        XCTAssertTrue(template.hasPrefix("---\ntitle: \nworker: \ndone_when: verify\npaths: \n---\n<!-- A new item for app's queue."))
        XCTAssertTrue(template.hasSuffix("If stuck:\n"))
        XCTAssertEqual(Queue.templateFileName(1), "new-item.md")
        XCTAssertEqual(Queue.templateFileName(3), "new-item-3.md")
    }

    func testJSONLeavesOutDefaultsAndCarriesTheSpecOnRequest() {
        var it = make("qaaaa", .blocked)
        it.lead = "none"
        it.leadAsked = "2026-12-01T00:00:00Z"
        it.order = 4
        it.reviewRestarted = true
        it.body = "spec\n"
        let o = Queue.toJSON(it)
        XCTAssertEqual(o["id"], .string("qaaaa"))
        XCTAssertNil(o["lead"])  // "none" is no lead
        XCTAssertNil(o["done_when"])
        XCTAssertNil(o["sandbox"])
        XCTAssertNil(o["spec"])
        XCTAssertEqual(o["lead_asked"], .string("2026-12-01T00:00:00Z"))
        XCTAssertEqual(o["order"], .number(4))
        XCTAssertEqual(o["review_restarted"], .bool(true))
        XCTAssertEqual(Queue.toJSON(it, body: true)["spec"], .string("spec\n"))
        it.state = .review
        XCTAssertNil(Queue.toJSON(it)["lead_asked"])
        it.verdict = "send_back"  // its lead has the verdict
        XCTAssertEqual(Queue.toJSON(it)["lead_asked"], .string("2026-12-01T00:00:00Z"))
        XCTAssertTrue(Queue.agentMay("queue_add") && Queue.agentMay("queue_list") && Queue.agentMay("queue_show"))
        XCTAssertFalse(Queue.agentMay("queue_ready") || Queue.agentMay("queue_drop") || Queue.agentMay("queue_order")
            || Queue.agentMay("queue_unready") || Queue.agentMay("queue_template") || Queue.agentMay("queue_rerun_ci")
            || Queue.agentMay("queue_start_fix") || Queue.agentMay("queue_stack_pr")
            || Queue.agentMay("queue_item_diff") || Queue.agentMay("queue_evidence_read"))
    }

    // MARK: - Files

    func testFilesAreCreatedExclusivelySavedAtomicallyAndCommittable() throws {
        let dir = Queue.queueDir(tmp.path)
        var it = make("qaaaa", .draft)
        it.body = "spec\n"
        guard case .success = Queue.createItem(dir, it) else { return XCTFail() }
        guard case .failure(let e) = Queue.createItem(dir, it) else { return XCTFail("overwrote an item") }
        XCTAssertTrue(e.message.contains("already exists"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/.gitignore"))
        it.state = .ready
        guard case .success = Queue.saveItem(dir, it) else { return XCTFail() }
        XCTAssertTrue(try String(contentsOfFile: Queue.itemPath(dir, "qaaaa"), encoding: .utf8).contains("state: ready\n"))

        var st = QueueStack(id: "s9qd2")
        st.title = "S"
        st.items = ["qaaaa"]
        guard case .success = Queue.createStack(dir, st) else { return XCTFail() }
        guard case .failure = Queue.createStack(dir, st) else { return XCTFail() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/stacks/.gitignore"))
        st.items.append("qbbbb")
        guard case .success = Queue.saveStack(dir, st) else { return XCTFail() }
        guard case .success(let back) = Queue.loadStack(dir, "s9qd2") else { return XCTFail() }
        XCTAssertEqual(back.items, ["qaaaa", "qbbbb"])

        // Saving refuses a symlink, and a failed write leaves the file as it was.
        try FileManager.default.createSymbolicLink(atPath: Queue.itemPath(dir, "qlink"), withDestinationPath: tmp.path + "/elsewhere")
        guard case .failure = Queue.saveItem(dir, make("qlink", .draft)) else { return XCTFail("followed a link") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path + "/elsewhere"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir) }
        guard case .failure = Queue.saveItem(dir, make("qaaaa", .dropped)) else { return XCTFail("wrote a read-only folder") }
        XCTAssertTrue(try String(contentsOfFile: Queue.itemPath(dir, "qaaaa"), encoding: .utf8).contains("state: ready\n"))
    }

    func testLoadingTheFolder() throws {
        let dir = Queue.queueDir(tmp.path)
        _ = Queue.createItem(dir, make("qbbbb", .review))
        _ = Queue.createItem(dir, make("qaaaa", .ready))
        try "---\nstate: nope\n---\n".write(toFile: Queue.itemPath(dir, "qcccc"), atomically: true, encoding: .utf8)
        try "an idea\n".write(toFile: dir + "/my idea.md", atomically: true, encoding: .utf8)
        var errors: [String] = []
        let items = Queue.loadItems(dir, errors: &errors)
        XCTAssertEqual(items.map(\.id), ["qaaaa", "qbbbb"])
        XCTAssertEqual(items[1].state, .review)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(errors[0].hasPrefix("qcccc.md: "))
        guard case .failure(let missing) = Queue.loadItem(dir, "qzzzz") else { return XCTFail() }
        XCTAssertEqual(missing.message, "No queue item qzzzz")
        guard case .failure(let bad) = Queue.loadItem(dir, "nope") else { return XCTFail() }
        XCTAssertEqual(bad.message, "'nope' isn't a queue item id")
        guard case .failure(let noStack) = Queue.loadStack(dir, "szzzz") else { return XCTFail() }
        XCTAssertEqual(noStack.message, "No stack szzzz")
    }
}
