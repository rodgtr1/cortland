import CortlandCore
import Foundation
import XCTest

/// Finished runs older than [queue] retain_days, as Linux's queue_tests.cpp
/// has them (pastRuns_prunable, pastRuns_pruneQueueRemovesFiles): which go,
/// and which files go with them.
final class QueueRetentionTests: XCTestCase {
    private var root: URL!
    private var dir: String!
    private let now = Date(timeIntervalSince1970: 1_797_076_800)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-retention-\(UUID().uuidString.prefix(8))")
        dir = root.appendingPathComponent("repo/.cortland/queue").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        chmod(dir + "/reports/qgane", 0o755)
        try? FileManager.default.removeItem(at: root)
    }

    private func item(_ id: String, _ state: QueueState, _ daysAgo: Double?, stack: String = "") -> QueueItem {
        var it = QueueItem(id: id)
        it.title = "Item \(id)"
        it.state = state
        it.stack = stack
        if let daysAgo { it.finished = Queue.now(at: now.addingTimeInterval(-daysAgo * 86_400)) }
        return it
    }

    private func save(_ it: QueueItem) throws { try Queue.createItem(dir, it).get() }

    private func saveStack(_ id: String, _ items: [String]) throws {
        var st = QueueStack(id: id)
        st.title = "Stack \(id)"
        st.items = items
        try Queue.createStack(dir, st).get()
    }

    private func write(_ rel: String) throws {
        let path = dir + "/" + rel
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "x".write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Something is there, a link that points nowhere included.
    private func exists(_ rel: String) -> Bool {
        var st = stat()
        return lstat(rel.hasPrefix("/") ? rel : dir + "/" + rel, &st) == 0
    }

    private func prune(_ days: Int = 90) -> (gone: QueuePrunable, errors: [String]) {
        var errors: [String] = []
        let gone = Queue.pruneQueue(dir, now: now, retainDays: days, errors: &errors)
        return (gone, errors)
    }

    // MARK: - Which runs go

    func testPrunable() {
        var after = item("qafte", .ready, nil)
        after.after = ["qdep1"]
        var fix = item("qfix1", .draft, nil)
        fix.fixOf = "qown1"
        var bad = item("qbadt", .done, nil)
        bad.finished = "a while ago"
        let items = [
            item("qold1", .done, 100), item("qold2", .dropped, 91), item("qnew1", .done, 10),
            item("qnofn", .done, nil), bad, item("qopen", .review, 100),
            item("qsa01", .done, 120, stack: "saold"), item("qsa02", .done, 95, stack: "saold"),
            item("qsb01", .done, 200, stack: "sbmix"), item("qsb02", .done, 5, stack: "sbmix"),
            item("qsc01", .done, 200, stack: "scopn"), item("qsc02", .running, nil, stack: "scopn"),
            item("qdep1", .done, 300), after, item("qown1", .done, 300), fix,
        ]
        let p = Queue.prunable(items, now: now, retainDays: 90)
        XCTAssertEqual(p.items.sorted(), ["qold1", "qold2", "qsa01", "qsa02"])
        XCTAssertEqual(p.stacks, ["saold"])
        XCTAssertEqual(Queue.prunable(items, now: now, retainDays: 0), QueuePrunable())
        XCTAssertEqual(Queue.prunable(items, now: now, retainDays: -5), QueuePrunable())
        XCTAssertEqual(Queue.prunable(items, now: now, retainDays: 94).items.sorted(), ["qold1", "qsa01", "qsa02"])
        XCTAssertEqual(Queue.prunable(items, now: now, retainDays: 110).items, [])
        XCTAssertEqual(Queue.prunable(items, now: now, retainDays: 36500).items, [])
    }

    func testMoreThanThatManyDaysAgo() {
        XCTAssertEqual(Queue.prunable([item("qedge", .done, 14)], now: now, retainDays: 14).items, [])
        XCTAssertEqual(Queue.prunable([item("qedge", .done, 14.001)], now: now, retainDays: 14).items, ["qedge"])
    }

    func testARunAKeptItemNamesStaysAndWhatItNamesInTurn() {
        let fields: [(String, WritableKeyPath<QueueItem, [String]>)] =
            [("after", \.after), ("fixes", \.fixes), ("followups", \.followups)]
        for (name, field) in fields {
            var b = item("qcha2", .done, 400, stack: "schai")
            b[keyPath: field] = ["qcha1"]
            var c = item("qcha3", .done, 1)
            c[keyPath: field] = ["qcha4"]
            var chain = [item("qcha1", .done, 400), b, item("qcha4", .done, 400, stack: "schai"), c]
            XCTAssertEqual(Queue.prunable(chain, now: now, retainDays: 90), QueuePrunable(), name)
            chain[3].finished = Queue.now(at: now.addingTimeInterval(-400 * 86_400))
            XCTAssertEqual(Queue.prunable(chain, now: now, retainDays: 90).items.count, 4, name)
        }
    }

    func testAnIdThatStartsAnothersIsNotIt() {
        var open = item("qopen", .ready, nil)
        open.after = ["qabc"]
        XCTAssertEqual(Queue.prunable([item("qab", .done, 100), item("qabc", .done, 100), open], now: now, retainDays: 90).items,
                       ["qab"])
    }

    func testAtMostOnceAnHour() {
        XCTAssertTrue(Queue.pruneDue(last: nil, now: 5))
        XCTAssertFalse(Queue.pruneDue(last: 5, now: 5))
        XCTAssertFalse(Queue.pruneDue(last: 5, now: 5 + 3_599_999))
        XCTAssertTrue(Queue.pruneDue(last: 5, now: 5 + 3_600_000))
    }

    // MARK: - Which files go

    func testPruneQueueRemovesFiles() throws {
        try save(item("qgane", .done, 100))
        let gone = ["reports/qgane.md", "reports/qgane.checks.json", "reports/qgane.reviews.json",
                    "reports/qgane/shot.png", "reports/qgane.draft/brief.md", "reports/qsg22.md"]
        try gone.forEach(write)
        // Names that only start like it, and files that aren't its reports.
        let kept = ["reports/qganex.md", "reports/qganex/shot.png", "reports/qgane-notes.md", "reports/qgan.md",
                    "reports/qkeep.md", "reports/qkeep/shot.png", "qgane.txt", "runner.json", "notes.md"]
        try kept.forEach(write)
        try save(item("qkeep", .done, 1))
        try saveStack("sgane", ["qsg22", "qsg23"])
        try save(item("qsg22", .done, 100, stack: "sgane"))
        try save(item("qsg23", .dropped, 100, stack: "sgane"))
        try saveStack("skeep", ["qsk22", "qsk23"])
        try save(item("qsk22", .done, 100, stack: "skeep"))
        try save(item("qsk23", .done, 1, stack: "skeep"))

        XCTAssertEqual(prune(0).gone, QueuePrunable())
        XCTAssertTrue(exists("qgane.md"))

        let r = prune()
        XCTAssertEqual(r.errors, [])
        XCTAssertEqual(r.gone.items, ["qgane", "qsg22", "qsg23"])
        XCTAssertEqual(r.gone.stacks, ["sgane"])
        for path in gone + ["qgane.md", "qsg22.md", "qsg23.md", "stacks/sgane.md", "reports/qgane", "reports/qgane.draft"] {
            XCTAssertFalse(exists(path), path)
        }
        for path in kept + ["qkeep.md", "qsk22.md", "qsk23.md", "stacks/skeep.md"] { XCTAssertTrue(exists(path), path) }
    }

    func testALinkIsRemovedAsALink() throws {
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let file = outside.appendingPathComponent("mine.txt").path
        try "mine".write(toFile: file, atomically: true, encoding: .utf8)
        try save(item("qgane", .done, 100))
        try save(item("qlink", .done, 100))
        try write("reports/qgane/shot.png")
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: dir + "/reports/qgane/out", withDestinationPath: outside.path)
        try fm.createSymbolicLink(atPath: dir + "/reports/qgane.log", withDestinationPath: file)
        try fm.createSymbolicLink(atPath: dir + "/reports/qgane.lost", withDestinationPath: "/nowhere")
        try fm.createSymbolicLink(atPath: dir + "/reports/qlink", withDestinationPath: outside.path)

        let r = prune()
        XCTAssertEqual(r.errors, [])
        XCTAssertEqual(r.gone.items, ["qgane", "qlink"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir + "/reports"), [])
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "mine")
    }

    func testALinkedReportsFolderIsNotFollowed() throws {
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "mine".write(to: outside.appendingPathComponent("qgane.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dir + "/reports", withDestinationPath: outside.path)
        try save(item("qgane", .done, 100))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["qgane.md"], "no journal through the link")
        let r = prune()
        XCTAssertEqual(r.gone, QueuePrunable())
        XCTAssertEqual(r.errors, ["nothing removed: \(dir!)/reports is a link"])
        XCTAssertTrue(exists("qgane.md"))
        XCTAssertTrue(exists(outside.path + "/qgane.md"))
    }

    func testAStackNameThatIsNoIdRemovesNoFile() throws {
        let outside = root.appendingPathComponent("repo/README.md").path
        try "mine".write(toFile: outside, atomically: true, encoding: .utf8)
        try save(item("qgane", .done, 100, stack: "../../../README"))
        let r = prune()
        XCTAssertEqual(r.gone.items, ["qgane"])
        XCTAssertEqual(r.gone.stacks, [])
        XCTAssertTrue(exists(outside))
    }

    func testAReportThatCannotGoKeepsItsItemAndStack() throws {
        try saveStack("sgane", ["qgane", "qgan2"])
        try save(item("qgane", .done, 100, stack: "sgane"))
        try save(item("qgan2", .done, 100, stack: "sgane"))
        try write("reports/qgane/shot.png")
        chmod(dir + "/reports/qgane", 0o555)
        var r = prune()
        XCTAssertEqual(r.gone.items, ["qgan2"])
        XCTAssertEqual(r.gone.stacks, [])
        XCTAssertEqual(r.errors, ["couldn't remove \(dir!)/reports/qgane"])
        XCTAssertTrue(exists("qgane.md"))
        XCTAssertTrue(exists("stacks/sgane.md"))

        chmod(dir + "/reports/qgane", 0o755)
        r = prune()
        XCTAssertEqual(r.errors, [])
        XCTAssertEqual(r.gone.items, ["qgane"])
        XCTAssertEqual(r.gone.stacks, ["sgane"])
        XCTAssertFalse(exists("stacks/sgane.md"))
    }

    func testAnItemThatCannotBeReadKeepsEverything() throws {
        try save(item("qgane", .done, 100))
        try save(item("qbad2", .ready, nil))
        chmod(dir + "/qbad2.md", 0)
        var unread: [String] = []
        _ = Queue.loadItems(dir, errors: &unread)
        XCTAssertEqual(unread.count, 1, "the file must be unreadable for this test to say anything")
        let r = prune()
        XCTAssertEqual(r.gone, QueuePrunable())
        XCTAssertEqual(r.errors.count, 1)
        XCTAssertTrue(exists("qgane.md"))
    }
}
