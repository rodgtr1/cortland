import CortlandCore
import CortlandDaemonProtocol
import Foundation
import XCTest

/// One repository in queue_overview, its text and the kept list, as
/// cortland-linux's tests/queue_tests.cpp has them, under the same names.
final class QueueOverviewTests: XCTestCase {
    private typealias Object = [String: JSONValue]
    private var dir: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "queue-overview-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    func test_overviewNamesAndText() throws {
        let l = Queue.repoLabels(["/w/a/api", "/w/b/api", "/w/web", "/x/b/api"])
        XCTAssertEqual(l, ["/w/a/api": "a/api", "/w/b/api": "w/b/api", "/x/b/api": "x/b/api", "/w/web": "web"])
        // One that's the whole end of another.
        XCTAssertEqual(Queue.repoLabels(["/api", "/w/api"]), ["/api": "/api", "/w/api": "w/api"])

        let now = Int64(try XCTUnwrap(Queue.time("2026-12-28T12:00:00Z")).timeIntervalSince1970 * 1000)
        let item: Object = [
            "id": .string("qone1"), "title": .string("Sign in"), "state": .string("blocked"),
            "stack": .object(["id": .string("sone1"), "title": .string("Accounts")]),
            "phase": .object(["number": .number(2), "total": .number(5)]),
            "step": .object(["text": .string("Needs your answer"), "since": .string("2026-12-28T11:50:00Z"),
                             "began": .string("2026-12-28T10:55:00Z"), "round": .number(1)]),
            "needs": .object(["kind": .string("question"), "text": .string("Which colour?")]),
            "pr": .object(["number": .number(37)]),
        ]
        let repo: Object = ["root": .string("/w/web"), "label": .string("web"), "needs_you": .number(1),
                            "runner": .object(["running": .bool(true)]), "items": .array([.object(item)])]
        XCTAssertEqual(QueueNext.overviewText(["repos": .array([.object(repo)])], nowMs: now),
                       "web · runner on · 1 needs you\n  /w/web\n  qone1  Sign in · Accounts, phase 2 of 5 · PR #37\n"
                           + "         Needs your answer · 10m (1h 05m in all)\n         Needs you: Which colour?\n")
        XCTAssertEqual(QueueNext.overviewText([:], nowMs: now), "Nothing is open in any repository's queue.\n")
    }

    /// The queue panel's All list: an entry per piece of work, a stack's at the
    /// phase that needs the person, else the one at work; the rest in one line.
    func test_overviewListHasAnEntryPerPieceOfWork() throws {
        let now = Int64(try XCTUnwrap(Queue.time("2026-12-28T12:00:00Z")).timeIntervalSince1970 * 1000)
        func item(_ id: String, _ state: String, _ more: Object = [:]) -> JSONValue {
            .object(more.merging(["id": .string(id), "title": .string("T " + id), "state": .string(state)]) { $1 })
        }
        func phase(_ n: Double, _ more: Object = [:]) -> Object {
            more.merging(["stack": .object(["id": .string("sone1"), "title": .string("Accounts")]),
                          "phase": .object(["number": .number(n), "total": .number(5)])]) { $1 }
        }
        func step(_ text: String, _ since: String, _ round: Double) -> Object {
            ["step": .object(["text": .string(text), "since": .string(since), "round": .number(round)])]
        }
        func needs(_ kind: String) -> Object { ["needs": .object(["kind": .string(kind), "text": .string("Which?")])] }
        var repo: Object = ["root": .string("/w/web"), "label": .string("web")]
        func list(_ items: [JSONValue]) throws -> QueueNext.OverviewRepo {
            repo["items"] = .array(items)
            return try XCTUnwrap(QueueNext.overviewList(["repos": .array([.object(repo)])], nowMs: now).first)
        }
        let tests = step("Running tests", "2026-12-28T10:44:00Z", 1)
        let third = step("Fixing what the reviewer found", "2026-12-28T11:44:00Z", 3)

        var r = try list([item("qrun1", "running", tests), item("qrun2", "running", third), item("qdra1", "draft"),
                          item("qrea1", "ready"), item("qrea2", "ready"), item("qled1", "blocked")])
        XCTAssertEqual(r.entries.map(\.id), ["qrun1", "qrun2", "qled1"])
        XCTAssertEqual(r.idle, "2 waiting · 1 draft")
        XCTAssertEqual(r.entries.map(\.status), ["Running tests · 1h 16m", "Fixing what the reviewer found · round 3", "With its lead"])
        XCTAssertEqual(r.entries.compactMap(\.action), [])
        // A stack: phase 2 runs, a fix of phase 1 asks you.
        r = try list([item("qpha2", "running", phase(2, tests)), item("qfix1", "blocked", phase(1, needs("question"))),
                      item("qpha3", "draft", phase(3)), item("qpha4", "ready", phase(4))])
        XCTAssertEqual(r.entries.map(\.id), ["qfix1"])
        let e = try XCTUnwrap(r.entries.first)
        XCTAssertEqual([e.count, e.stack, e.status], ["1 of 5", "Accounts", "Needs your answer"])
        XCTAssertEqual(e.action, .answer)
        XCTAssertEqual(e.role, .blocked)
        XCTAssertEqual(r.idle, "", "its entry stands for the rest")
        // None of it moves: its phases are counted.
        r = try list([item("qpha3", "draft", phase(3)), item("qpha4", "draft", phase(4))])
        XCTAssertEqual(r.entries, [])
        XCTAssertEqual(r.idle, "2 drafts")
        // A review, a changed base, accepted work and a plan.
        repo["ready"] = .array([.object(["id": .string("sdon1"), "title": .string("Done"), "text": .string("x")])])
        repo["proposals"] = .array([.object(["id": .string("p1"), "title": .string("A plan")])])
        r = try list([item("qrev1", "review", needs("review")), item("qsta1", "stale", needs("stale"))])
        XCTAssertEqual(r.entries.map(\.id), ["p1", "sdon1", "qrev1", "qsta1"])
        XCTAssertEqual(r.entries.map(\.action), [.plan, .review, .review, .review])
        XCTAssertEqual(QueueNext.overviewList([:], nowMs: now), [])
    }

    /// Each cortlandd's own, and the runners it had the first time only.
    func test_rootStoreIsPerCortlandd() throws {
        let runners = QueueRunnerStore(path: dir + "/s/queue-runners.json")
        try runners.setStarted(root: "/a", daemon: "/d1", on: true).get()
        try runners.setStarted(root: "/b", daemon: "/d2", on: true).get()
        let store = QueueRootStore(path: dir + "/s/queue-roots.json")
        XCTAssertEqual(store.roots(daemon: "/d1", runners: runners), ["/a": [:]])
        try store.set(root: "/a", daemon: "/d1", facts: nil).get()  // nothing open there after all
        XCTAssertEqual(store.roots(daemon: "/d1", runners: runners), [:])
        let facts: Object = ["qone1": .object(["key": .string("x")])]
        try store.set(root: "/c/", daemon: "/d2", facts: facts).get()
        XCTAssertEqual(store.roots(daemon: "/d2", runners: runners), ["/c": facts])
        XCTAssertEqual(store.roots(daemon: "/d1", runners: runners), [:])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? Int, 0o600)
    }

    /// Accepted work counts by what git and GitHub last said of it as it is.
    func test_overviewCountsAcceptedWorkByItsFacts() throws {
        var it = QueueItem(id: "qrest")
        it.title = "Rest"
        it.state = .done
        it.branch = "queue/one"
        it.acceptedCommit = String(repeating: "a", count: 40)
        try Queue.createItem(dir, it).get()
        var known = QueueOverviewIn()
        known.items = Queue.loadItems(dir)
        func repo() -> QueueOverviewRepo { Queue.overviewRepo(dir, known) }
        func counted() -> Int? { repo().json["needs_you"]?.intValue }
        func fact(_ view: Object, merged: Bool = false) throws -> Object {
            let unit = try XCTUnwrap(Queue.overviewUnits(dir, known.items).first)
            XCTAssertTrue(unit.ready.ready)
            return ["qrest": .object(Queue.overviewFact(unit, view: view, merged: merged, settled: merged,
                                                        was: known.facts["qrest"]?.objectValue ?? [:]))]
        }
        XCTAssertEqual(repo().unknown, ["qrest"])
        XCTAssertEqual(counted(), 0)
        let open: Object = ["unit": .string("qrest"), "status": .string("not_published"), "next_action": .string("open_pr")]
        known.facts = try fact(open)
        XCTAssertTrue(repo().open)
        XCTAssertEqual(counted(), 1)
        known.facts = try fact(open, merged: true)
        XCTAssertFalse(repo().open)
        XCTAssertEqual(counted(), 0)
        known.facts = try fact(["status": .string("waiting"), "next_action": .string("wait"),
                                "base": .object(["waits": .string("Waits")])])
        XCTAssertEqual(counted(), 0)
        // Its PR is open, then closed: yours again.
        let url = "https://github.com/a/b/pull/7"
        known.items[0].prUrl = url
        func on(_ pr: Object) -> Object { ["status": .string("published"), "next_action": .string("none"), "pr": .object(pr)] }
        known.facts = try fact(on(["url": .string(url), "number": .number(7), "state": .string("OPEN")]))
        XCTAssertEqual(counted(), 0)
        // A restarted cortlandd, with GitHub not asked yet, keeps what was known.
        let unasked: Object = ["status": .string("unknown"), "next_action": .string("refresh"), "pr": .object(["url": .string(url)])]
        let before = known.facts
        known.facts = try fact(unasked)
        XCTAssertEqual(counted(), 0)
        XCTAssertEqual(known.facts["qrest"]?.objectValue?["pr"], before["qrest"]?.objectValue?["pr"])
        XCTAssertEqual(known.facts["qrest"]?.objectValue?["status"], .string("published"))
        known.facts = try fact(unasked, merged: true)
        XCTAssertFalse(repo().open)
        known.facts = before
        known.pr = { ["url": .string($0), "number": .number(7), "state": .string("CLOSED")] }
        XCTAssertEqual(counted(), 1)
        // Accepted again at another commit: what was known isn't about that.
        known.items[0].acceptedCommit = String(repeating: "b", count: 40)
        XCTAssertEqual(repo().unknown, ["qrest"])
    }

    /// Accepted work with no open PR in the list of every repository: what its
    /// card says and offers, and what it always said while that isn't known.
    func test_overviewSaysAcceptedWorkAsItsCard() throws {
        let commit = String(repeating: "a", count: 40), fixed = String(repeating: "b", count: 40)
        var it = QueueItem(id: "qrest")
        it.title = "Release notes"
        it.state = .done
        it.branch = "queue/one"
        it.acceptedCommit = commit
        try Queue.createItem(dir, it).get()
        var known = QueueOverviewIn()
        known.items = Queue.loadItems(dir)
        let unit = try XCTUnwrap(Queue.overviewUnits(dir, known.items).first)
        func view(_ candidate: Object? = nil, _ more: Object = [:]) -> Object {
            var v: Object = ["unit": .string("qrest"), "kind": .string("loose"), "status": .string("not_published"),
                             "next_action": .string("open_pr"), "reason": .string("It isn't on a PR yet"),
                             "accepted": .object(["branch": .string("queue/one"), "commit": .string(commit)]),
                             "base": .object(["onto": .string("main")]), "evidence": .object(["age_secs": .number(3)])]
            if let candidate { v["candidate"] = .object(candidate) }
            return v.merging(more) { $1 }
        }
        var ready: Object = [:], needsYou = 0, text = ""
        func list(gh: Bool = true) throws -> QueueNext.OverviewEntry {
            let repo: Object = ["needs_you": .number(Double(needsYou)), "ready": .array([.object(ready)])]
            let all: Object = ["repos": .array([.object(repo)]), "gh": .bool(gh)]
            text = QueueNext.overviewText(all, nowMs: 0)
            return try XCTUnwrap(QueueNext.overviewList(all, nowMs: 0).first?.entries.first)
        }
        func entry(_ v: Object, gh: Bool = true, pane: String = "") throws -> QueueNext.OverviewEntry {
            known.facts = ["qrest": .object(Queue.overviewFact(unit, view: v, merged: false, settled: false))]
            let repo = Queue.overviewRepo(dir, known).json
            needsYou = repo["needs_you"]?.intValue ?? 0
            ready = try XCTUnwrap(repo["ready"]?.arrayValue?.first?.objectValue)
            if !pane.isEmpty {  // as cortlandd's answer has it
                ready["integration"] = .object(try XCTUnwrap(ready["integration"]?.objectValue).merging(["fix_pane": .string(pane)]) { $1 })
            }
            return try list(gh: gh)
        }
        func candidate(_ state: String, _ headline: String, _ action: String = "", _ label: String = "") -> Object {
            ["state": .string(state), "headline": .string(headline), "action": .string(action), "label": .string(label)]
        }
        let clash = candidate("conflict", "Conflict with main · 1 file", "start_fix", "Fix with an agent")

        var e = try entry(view(clash), gh: false)  // needs no gh
        XCTAssertEqual(e.status, "Conflict with main · 1 file")
        XCTAssertEqual(e.role, .blocked)
        XCTAssertEqual(e.next["label"], .string("Fix with an agent"))
        XCTAssertEqual(e.next["enabled"], .bool(true))
        XCTAssertNil(e.next["merge"])
        XCTAssertTrue(text.contains("Needs you: Conflict with main · 1 file\n"), text)
        XCTAssertEqual(needsYou, 1)
        XCTAssertNil(ready["integration"]?.objectValue?["evidence"])

        e = try entry(view(clash), pane: "p1")
        XCTAssertEqual(e.status, "Conflict with main · 1 file")
        XCTAssertEqual(e.next["label"], .string("Go to agent"))
        XCTAssertEqual(e.next["pane"], .string("p1"))
        XCTAssertEqual(needsYou, 1)

        // Nothing in the way, and nobody can tell: the same words.
        for c in [candidate("unchecked", "Merges cleanly"),
                  candidate("unknown", "Can't tell whether it merges into main", "refresh", "Refresh"), nil] {
            e = try entry(view(c))
            XCTAssertEqual(e.status, "Accepted, ready for a PR")
            XCTAssertEqual(e.role, .needs)
            XCTAssertEqual(e.next["label"], .string("Open PR"))
            XCTAssertEqual(e.next["expect_commit"], .string(commit))
            XCTAssertTrue(text.contains("Needs you: Accepted, ready for a PR\n"), text)
        }
        // The fix's commits, and a card with no button.
        e = try entry(view(nil, ["status": .string("fix_commits"),
                                 "fix": .object(["tip": .string(fixed), "text": .string("1 new commit from your fix")])]))
        XCTAssertEqual(e.status, "1 new commit from your fix")
        XCTAssertEqual(e.next["label"], .string("Open PR"))
        XCTAssertEqual(e.next["expect_commit"], .string(fixed))
        XCTAssertTrue(text.contains("Needs you: 1 new commit from your fix\n"), text)
        e = try entry(view(nil, ["status": .string("unknown"), "next_action": .string("retry")]))
        XCTAssertEqual(e.status, "No record of what was accepted")
        XCTAssertEqual(e.next, [:])
        XCTAssertEqual(e.action, .review)
        XCTAssertTrue(text.contains("Needs you: No record of what was accepted\n"), text)

        // An answer without the view, as from an older cortlandd.
        _ = try entry(view(clash))
        ready["integration"] = nil
        e = try list()
        XCTAssertEqual([e.id, e.title, e.status, e.tip, e.url, e.checked, e.count, e.stack],
                       ["qrest", "Release notes", "Accepted, ready for a PR", "", "", "", "", ""])
        XCTAssertEqual(e.role, .needs)
        XCTAssertEqual(e.action, .review)
        XCTAssertEqual(e.next, [:])
        XCTAssertTrue(text.contains("Needs you: \(ready["text"]?.stringValue ?? "?")\n"), text)

        // Its PR closed: as its card. A view from before that isn't used.
        let url = "https://github.com/a/b/pull/7"
        known.items[0].prUrl = url
        let on = try XCTUnwrap(Queue.overviewUnits(dir, known.items).first)
        func closed(_ status: String, _ state: String) throws -> Object {
            let pr: Object = ["url": .string(url), "number": .number(7), "state": .string(state)]
            let v: Object = ["unit": .string("qrest"), "status": .string(status), "next_action": .string("resolve"), "pr": .object(pr)]
            known.facts = ["qrest": .object(Queue.overviewFact(on, view: v, merged: false, settled: false))]
            return try XCTUnwrap(Queue.overviewRepo(dir, known).json["ready"]?.arrayValue?.first?.objectValue)
        }
        ready = try closed("closed", "CLOSED")
        e = try list()
        XCTAssertEqual(e.status, "PR #7 was closed without merging")
        XCTAssertEqual(e.next, [:])
        XCTAssertTrue(text.contains("Needs you: PR #7 was closed without merging\n"), text)
        known.pr = { ["url": .string($0), "number": .number(7), "state": .string("CLOSED")] }
        XCTAssertNil(try closed("published", "OPEN")["integration"])
    }

    /// An open PR in the list of every repository: what its view says, kept
    /// with its age while nobody can say more, and one entry for its stack.
    func test_overviewHasAnEntryPerOpenPr() throws {
        let commit = String(repeating: "a", count: 40), url = "https://github.com/a/b/pull/37"
        var it = QueueItem(id: "qrest")
        it.title = "Release notes"
        it.state = .done
        it.branch = "queue/one"
        it.acceptedCommit = commit
        it.prUrl = url
        try Queue.createItem(dir, it).get()
        var known = QueueOverviewIn()
        known.items = Queue.loadItems(dir)
        let unit = try XCTUnwrap(Queue.overviewUnits(dir, known.items).first)
        XCTAssertEqual(Queue.overviewRepo(dir, known).unknown, ["qrest"], "looked at first")

        let seen = Int64(try XCTUnwrap(Queue.time("2026-12-28T10:00:00Z")).timeIntervalSince1970 * 1000)
        let now = seen + 2 * 3600 * 1000 + 5000
        func pr(_ state: String) -> JSONValue {
            .object(["url": .string(url), "number": .number(37), "state": .string(state), "head": .string(commit),
                     "ci": .object(["state": .string("fail"),
                                    "checks": .array([.object(["name": .string("build"), "state": .string("fail")])])])])
        }
        func failed(_ state: String = "OPEN") -> Object {
            ["unit": .string("qrest"), "status": .string("published"), "next_action": .string("none"),
             "accepted": .object(["commit": .string(commit)]), "pr": pr(state)]
        }
        let lost: Object = ["unit": .string("qrest"), "status": .string("unknown"), "next_action": .string("refresh"),
                            "reason": .string("GitHub can't be asked"), "pr": .object(["url": .string(url)]),
                            "evidence": .object(["error": .string("gh: signed out")])]
        func overview() -> Object {
            var repo = Queue.overviewRepo(dir, known).json
            repo["root"] = .string("/w/web")
            repo["label"] = .string("web")
            return ["repos": .array([.object(repo)])]
        }
        func entries() -> [QueueNext.OverviewEntry] { QueueNext.overviewList(overview(), nowMs: now).first?.entries ?? [] }

        let one = Queue.overviewFact(unit, view: failed(), merged: false, settled: false, seenMs: seen)
        known.facts = ["qrest": .object(one)]
        XCTAssertTrue(Queue.overviewRepo(dir, known).open)
        XCTAssertEqual(overview()["repos"]?.arrayValue?.first?.objectValue?["needs_you"], .number(0))
        XCTAssertEqual(entries().count, 1)
        let e = try XCTUnwrap(entries().first)
        XCTAssertEqual([e.title, e.url, e.status, e.checked], ["PR #37 · Release notes", url, "CI failed · build", ""])
        XCTAssertEqual(e.action, .pr)

        // Nobody can be asked: the same status, its age, and the card's step.
        let two = Queue.overviewFact(unit, view: lost, merged: false, settled: false, was: one, seenMs: seen)
        known.facts = ["qrest": .object(two)]
        let stale = try XCTUnwrap(entries().first)
        XCTAssertEqual([stale.status, stale.checked], [e.status, "Last checked 2h ago"])
        XCTAssertEqual(stale.next["action"], .string("refresh"))
        XCTAssertTrue(stale.tip.contains("gh: signed out"), stale.tip)
        XCTAssertEqual(overview()["repos"]?.arrayValue?.first?.objectValue?["needs_you"], .number(0))
        // Again and again, and after a restart, when nobody asked yet.
        let three = Queue.overviewFact(unit, view: lost, merged: false, settled: false, was: two)
        XCTAssertEqual(three["known"], two["known"])
        XCTAssertEqual(three["next_action"], two["next_action"])
        let said = QueueNext.overviewText(overview(), nowMs: now)
        XCTAssertTrue(said.contains("  qrest  PR #37 · Release notes\n         CI failed · build · Last checked 2h ago\n"), said)
        // For other work than it was: nothing is known.
        var other = one
        other["key"] = .string("x")
        XCTAssertNil(Queue.overviewFact(unit, view: lost, merged: false, settled: false, was: other, seenMs: seen)["known"])

        // Merged, closed, or its card closed: no entry.
        known.facts = ["qrest": .object(Queue.overviewFact(unit, view: failed(), merged: true, settled: true, was: one, seenMs: seen))]
        XCTAssertFalse(Queue.overviewRepo(dir, known).open)
        known.facts = ["qrest": .object(Queue.overviewFact(unit, view: failed("CLOSED"), merged: false, settled: false, was: one, seenMs: seen))]
        XCTAssertNil(Queue.overviewRepo(dir, known).json["prs"])
        known.facts = ["qrest": .object(one)]
        known.items[0].prDismissed = unit.ready.branch
        XCTAssertNil(Queue.overviewRepo(dir, known).json["prs"])
    }
}
