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
            return ["qrest": .object(Queue.overviewFact(unit, view: view, merged: merged, settled: merged))]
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
        let unasked = try fact(on(["url": .string(url)]))
        XCTAssertEqual(Queue.overviewFacts(unasked, keeping: known.facts), known.facts)
        let merged = try fact(on(["url": .string(url)]), merged: true)
        XCTAssertEqual(Queue.overviewFacts(merged, keeping: known.facts), merged)
        known.pr = { ["url": .string($0), "number": .number(7), "state": .string("CLOSED")] }
        XCTAssertEqual(counted(), 1)
        // Accepted again at another commit: what was known isn't about that.
        known.items[0].acceptedCommit = String(repeating: "b", count: 40)
        XCTAssertEqual(repo().unknown, ["qrest"])
    }
}
