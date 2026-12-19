import CortlandCore
import CortlandDaemonProtocol
import XCTest

/// Queue.overlaps, with the cases and expected strings of the Linux app's
/// tests/queue_tests.cpp (overlaps_planAndChanges, overlaps_orderFixesAndSettled).
final class QueueOverlapTests: XCTestCase {
    private func make(_ id: String, _ state: QueueState, after: [String] = []) -> QueueItem {
        var it = QueueItem(id: id)
        it.title = id
        it.state = state
        it.after = after
        return it
    }

    private func with(_ all: [String: [String: JSONValue]], _ id: String) -> [String] {
        (all[id]?["with"]?.arrayValue ?? []).map { v in
            let o = v.objectValue ?? [:]
            var line = o["id"]?.stringValue ?? ""
            for p in o["paths"]?.arrayValue ?? [] {
                let p = p.objectValue ?? [:]
                line += " " + (p["path"]?.stringValue ?? "") + ":" + (p["this"]?.stringValue ?? "") + "/"
                    + (p["other"]?.stringValue ?? "")
            }
            return line
        }
    }

    private func str(_ all: [String: [String: JSONValue]], _ id: String, _ key: String) -> String {
        all[id]?[key]?.stringValue ?? ""
    }

    func testPlanAndChanges() {
        var a = make("qaaaa", .ready), b = make("qbbbb", .running), c = make("qcccc", .review)
        let d = make("qdddd", .draft)
        a.paths = ["src/a.cpp", "docs"]
        b.paths = ["src/b.cpp"]
        c.paths = ["src/a.cpp"]  // planned, and not what it did
        var f = QueueOverlapFacts()
        f.defaultBranch = "main"
        f.changes["qbbbb"] = QueueItemChanges(read: true, files: ["docs/x.md", "src/a.cpp"])
        f.changes["qcccc"] = QueueItemChanges(read: true, files: ["docs/x.md"])
        var all = Queue.overlaps([a, b, c, d], facts: f)
        // A folder covers what's in it; a running item has both its plan and its changes.
        XCTAssertEqual(with(all, "qaaaa"), ["qbbbb docs/x.md:planned/changed src/a.cpp:planned/changed",
                                            "qcccc docs/x.md:planned/changed"])
        XCTAssertEqual(with(all, "qbbbb"), ["qaaaa docs/x.md:changed/planned src/a.cpp:changed/planned",
                                            "qcccc docs/x.md:changed/changed"])
        let first = all["qaaaa"]?["with"]?.arrayValue?.first?.objectValue ?? [:]
        XCTAssertEqual(first["text"]?.stringValue,
                       "qbbbb (qbbbb, running) touches docs/x.md (planned), src/a.cpp (planned) too")
        XCTAssertEqual(first["advice"]?.stringValue,
                       "Both can run. To run this after qbbbb instead, add after: [qbbbb] to it; otherwise merge one, "
                           + "then update the other onto main before merging it.")
        // Similar names aren't the same path, and a/b isn't in a/bc.
        var e = make("qeeee", .ready)
        e.paths = ["src/a.cp", "doc"]
        XCTAssertTrue(with(Queue.overlaps([a, e], facts: f), "qaaaa").isEmpty)

        // Unknown is said, for it and for the others; never "no overlap".
        XCTAssertEqual(str(all, "qdddd", "self_unknown"), "no planned paths")
        XCTAssertTrue(str(all, "qdddd", "summary").hasPrefix("Can't tell all it touches: no planned paths"))
        XCTAssertEqual(all["qaaaa"]?["unknown"], .array([.string("qdddd")]))
        XCTAssertEqual(str(all, "qaaaa", "summary"), "Can't tell for qdddd: not all they touch is known.")
        // At work with no plan: its changes count, and more may come.
        b.paths = []
        all = Queue.overlaps([a, b], facts: f)
        XCTAssertEqual(with(all, "qaaaa").count, 1)
        XCTAssertEqual(all["qaaaa"]?["unknown"], .array([.string("qbbbb")]))
        // Changes that couldn't be read, and a planned path that can't be used.
        f.changes["qbbbb"] = QueueItemChanges(read: false, files: [], error: "git failed")
        XCTAssertTrue(str(Queue.overlaps([a, b], facts: f), "qbbbb", "self_unknown").contains("couldn't be read (git failed)"))
        e.paths = ["../x"]
        XCTAssertTrue(str(Queue.overlaps([a, e], facts: f), "qeeee", "self_unknown").contains("outside the repository"))
        // Known on both sides with nothing shared: what was looked at, no more.
        e.paths = ["other"]
        XCTAssertEqual(str(Queue.overlaps([a, e], facts: f), "qeeee", "summary"),
                       "None found in what's planned and changed so far.")
        // Nothing to compare with: nothing said.
        XCTAssertTrue(Queue.overlaps([a], facts: f).isEmpty)
    }

    /// An explicit order, direct or through others, is never second-guessed;
    /// two fixes after the same item have none between them, nor does a late
    /// fix and unrelated work. Merged and dropped work is out.
    func testOrderFixesAndSettled() {
        var a = make("qaaaa", .done), b = make("qbbbb", .draft, after: ["qaaaa"]), c = make("qcccc", .ready, after: ["qbbbb"])
        var fix = make("qffff", .ready, after: ["qaaaa"]), other = make("qoooo", .running), gone = make("qgggg", .dropped)
        fix.fixOf = "qaaaa"
        a.paths = ["x.txt"]; b.paths = ["x.txt"]; c.paths = ["x.txt"]
        fix.paths = ["x.txt"]; other.paths = ["x.txt"]; gone.paths = ["x.txt"]
        var f = QueueOverlapFacts()
        f.changes["qaaaa"] = QueueItemChanges(read: true, files: ["x.txt"])
        f.changes["qoooo"] = QueueItemChanges(read: true, files: ["x.txt"])
        let items = [a, b, c, fix, other, gone]
        func ids(_ id: String) -> String {
            let all = Queue.overlaps(items, facts: f)
            return (all[id]?["with"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }.sorted()
                .joined(separator: " ")
        }
        XCTAssertEqual(ids("qaaaa"), "qoooo")
        XCTAssertEqual(ids("qcccc"), "qffff qoooo")
        XCTAssertEqual(ids("qffff"), "qbbbb qcccc qoooo")
        XCTAssertEqual(ids("qoooo"), "qaaaa qbbbb qcccc qffff")
        f.settled = ["qaaaa"]
        XCTAssertEqual(ids("qoooo"), "qbbbb qcccc qffff")
        XCTAssertEqual(ids("qaaaa"), "")
        // Only planned on one side: named "(planned)".
        let pair = Queue.overlaps([fix, other], facts: f)["qffff"]?["with"]?.arrayValue?.first?.objectValue ?? [:]
        XCTAssertEqual(pair["files"]?.stringValue, "x.txt (planned)")
        XCTAssertEqual(pair["advice"]?.stringValue,
                       "Both can run. To run this after qoooo instead, add after: [qoooo] to it; otherwise merge one, "
                           + "then update the other onto the default branch before merging it.")
    }

    /// More than three shared paths: three named, "and N more"; past twenty
    /// in `paths`, `more`.
    func testManyPathsAreCut() {
        var a = make("qaaaa", .ready), b = make("qbbbb", .ready)
        a.paths = ["src"]
        b.paths = (0..<25).map { String(format: "src/f%02d.txt", $0) }
        let all = Queue.overlaps([a, b], facts: QueueOverlapFacts())
        let w = all["qaaaa"]?["with"]?.arrayValue?.first?.objectValue ?? [:]
        XCTAssertEqual(w["files"]?.stringValue,
                       "src/f00.txt (planned), src/f01.txt (planned), src/f02.txt (planned) and 22 more")
        XCTAssertEqual(w["paths"]?.arrayValue?.count, 20)
        XCTAssertEqual(w["more"], .number(5))
        XCTAssertEqual(w["advice"]?.stringValue,
                       "Both can run. To run this after qbbbb instead, add after: [qbbbb] to it; otherwise merge one, "
                           + "then update the other onto the default branch before merging it.")
    }
}
