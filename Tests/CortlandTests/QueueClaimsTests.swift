import CortlandCore
import CortlandDaemonProtocol
import XCTest

/// The list a report or a verdict carries (--claims), and what the briefs say
/// of it (cortland-linux's queue_tests: claimsAreParsed and those after it).
final class QueueClaimsTests: XCTestCase {
    private var dir = ""
    private let id = "q7k2m"

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "cortland-claims-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    /// What's right in the list is kept, and what isn't is left out and said.
    func test_claimsAreParsed() {
        func claim(_ what: String, _ result: String) -> String { "{\"result\":\"\(result)\",\"what\":\"\(what)\"}" }
        func claims(_ l: String...) -> String { "{\"claims\":[\(l.joined(separator: ","))]}" }
        func gaps(_ l: String) -> String { "{\"not_shown\":[\(l)]}" }
        let one = claim("bin/test", "9 passed"), x60 = String(repeating: "x", count: 60), x120 = x60 + x60
        let both = "{\"claims\":[\(one)],\"not_shown\":[\"never seen failing\"]}"
        let table: [(name: String, json: String, kept: String, problems: [String])] = [  // a part of each problem
            ("claims and gaps", both, both, []),
            ("nothing in it", "{\"claims\":[]}", "{}", []),
            ("not JSON", "ran the tests", "{}", ["it isn't JSON"]),
            ("empty", "", "{}", ["it isn't JSON"]),
            ("a list", "[\(one)]", "{}", ["it isn't an object"]),
            ("not lists", "{\"claims\":\"a\",\"not_shown\":{}}", "{}", ["\"claims\" isn't a list", "\"not_shown\" isn't a list"]),
            ("another key", "{\"claims\":[\(one)],\"checks\":\"pass\"}", claims(one), ["\"checks\" isn't one of its keys"]),
            ("no result", claims("{\"what\":\"a\"}", one), claims(one), ["claims 1: \"result\": it's missing"]),
            ("not text", claims("{\"what\":3,\"result\":\"a\"}", "7"), "{}",
             ["claims 1: \"what\": it's missing", "claims 2: \"what\": it's missing"]),
            ("five", claims(one, one, one, one, one), claims(one, one, one, one, one), []),
            ("too many", claims(one, one, one, one, one, claim("the sixth", "a")), claims(one, one, one, one, one),
             ["claims has 6, and only the first 5 are kept"]),
            ("too many gaps", gaps("\"a\",\"b\",\"c\",\"d\""), gaps("\"a\",\"b\",\"c\""), ["not_shown has 4, and only the first 3 are kept"]),
            ("as long as it may be", claims(claim(x60, x60)), claims(claim(x60, x60)), []),
            ("too long", claims(claim(x60, x60 + "x"), one), claims(one), ["claims 1: it's 121 characters, over 120"]),
            ("a gap too long", gaps("\"\(x120)x\""), "{}", ["not_shown 1: it's 121 characters"]),
            ("two lines", claims(claim("a\\nCortland ran", "b")), "{}", ["it's more than one line"]),
            ("two lines, as Windows ends them", claims(claim("a\\r\\nCortland ran", "b")), "{}", ["it's more than one line"]),
            ("characters that move text", claims(claim("a\\u202e\\u0007b\\t c", "d")), claims(claim("ab c", "d")), []),
            ("markup stays as it is", claims(claim("<b>a</b>", "[x](y)")), claims(claim("<b>a</b>", "[x](y)")), []),
        ]
        for c in table {
            let got = Queue.parseClaims("/none", id, c.json)
            XCTAssertEqual(got.kept.isEmpty ? "{}" : Queue.claimsText(got.kept), c.kept, c.name)
            XCTAssertEqual(got.problems.count, c.problems.count, "\(c.name): \(got.problems)")
            for (said, part) in zip(got.problems, c.problems) { XCTAssertTrue(said.contains(part), "\(c.name): \(said)") }
            var reply: [String: JSONValue] = [:]
            Queue.noteClaims(&reply, got)
            XCTAssertEqual(reply["claims_note"] != nil, !c.problems.isEmpty, c.name)
            XCTAssertEqual(reply["claims"]?.intValue,
                           ["claims", "not_shown"].reduce(0) { $0 + (got.kept[$1]?.arrayValue?.count ?? 0) }, c.name)
        }
    }

    /// A claim's file: a regular one inside the item's evidence folder, by its
    /// name there or its whole path; else the claim stands without it.
    func test_claimFilesAreEvidence() throws {
        let fm = FileManager.default, folder = Queue.evidenceDir(dir, id), other = Queue.evidenceDir(dir, "q9999")
        for d in [folder + "/more", other] { try fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
        for f in [folder + "/a.txt", folder + "/more/b.txt", other + "/c.txt", dir + "/secret.txt"] {
            XCTAssertTrue(fm.createFile(atPath: f, contents: Data()))
        }
        try fm.createSymbolicLink(atPath: folder + "/link.txt", withDestinationPath: dir + "/secret.txt")
        try fm.createSymbolicLink(atPath: folder + "/linkdir", withDestinationPath: other)
        XCTAssertEqual(mkfifo(folder + "/pipe", 0o600), 0)
        func parse(_ file: JSONValue) -> QueueClaims {
            let claim: [String: JSONValue] = ["what": .string("a"), "result": .string("b"), "file": file]
            return Queue.parseClaims(dir, id, Queue.claimsText(["claims": .array([.object(claim)])]))
        }
        for (file, name) in [("a.txt", "a.txt"), ("more/b.txt", "more/b.txt"), (folder + "/more/b.txt", "more/b.txt")] {
            let c = parse(.string(file))
            XCTAssertEqual(c.problems, [], file)
            XCTAssertEqual(c.kept["claims"]?.arrayValue?.first?.objectValue?["file"], .string(name))
        }
        let bad = ["link.txt", "linkdir/c.txt", "../q9999/c.txt", dir + "/secret.txt", folder + "/../q9999/c.txt", "more", "pipe", "gone.txt", ""]
        for file in bad.map(JSONValue.string) + [.number(4)] {
            let c = parse(file)
            XCTAssertEqual(c.kept, ["claims": .array([.object(["what": .string("a"), "result": .string("b")])])], "\(file)")
            XCTAssertTrue(c.problems.first?.hasPrefix("claims 1 is kept without its file") == true, "\(file): \(c.problems)")
        }
    }

    /// Kept on the item with the report they came with, and gone with it: sent
    /// back, resumed, retried, or its checks failed and it works on.
    func test_claimsGoWithTheirReport() throws {
        var it = QueueItem(id: id)
        it.title = "x"
        it.state = .checking
        it.reported = "2026-12-29T00:00:00Z"
        it.reportClaims = Queue.claimsText(["claims": .array([.object(["what": .string("a"), "result": .string("b: \"c\" # d")])])])
        try FileManager.default.createDirectory(atPath: (Queue.itemPath(dir, id) as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        guard case .success = Queue.saveItem(dir, it) else { return XCTFail("not saved") }
        XCTAssertEqual(try Queue.loadItem(dir, id).get().reportClaims, it.reportClaims)
        XCTAssertNil(Queue.toJSON(it)["report_claims"], "queue_show's alone")

        var failed = it
        XCTAssertTrue(Queue.apply(&failed, .checksFail))
        XCTAssertEqual(failed.state, .running)
        XCTAssertEqual(failed.reportClaims, "")
        XCTAssertTrue(Queue.apply(&it, .checksPass))
        XCTAssertFalse(it.reportClaims.isEmpty)
        for e in [QueueEvent.sendBack, .resume, .retry] {
            var x = it
            XCTAssertTrue(Queue.apply(&x, e), "\(e)")
            XCTAssertEqual(x.reportClaims, "", "\(e)")
        }
        // Not an agent's to set on an item it adds.
        XCTAssertTrue(Queue.limitAgentItem(&it).contains("Cortland's run fields"))
        XCTAssertEqual(it.reportClaims, "")
    }

    /// Both briefs give the list's one form, which parses as it's shown, and
    /// say that it isn't repeated in the text.
    func test_briefsAskForTheList() throws {
        let it = QueueItem(id: id)
        let worker = Queue.workerPart(it), reviewer = Queue.reviewerPart(it, checks: "all pass")
        for part in [worker, reviewer] {
            XCTAssertTrue(part.contains("--claims -"))
            XCTAssertTrue(part.contains("not in the text too"))
            let from = try XCTUnwrap(part.range(of: "{\"claims\""))
            let to = try XCTUnwrap(part.range(of: "]}", range: from.lowerBound..<part.endIndex))
            let form = String(part[from.lowerBound..<to.upperBound])
            XCTAssertTrue(form.contains(", \"file\": \"<evidence file, optional>\""), form)
            let c = Queue.parseClaims("", id, form.replacingOccurrences(of: ", \"file\": \"<evidence file, optional>\"", with: ""))
            XCTAssertEqual(c.problems, [])
            XCTAssertEqual(c.kept.count, 2)
        }
        XCTAssertTrue(reviewer.contains("a sign-off of at most two sentences"))
        XCTAssertTrue(worker.contains("Report what changed and what the person should know"))

        // Around them, the queue's agents aren't told to report in another way.
        var t = TaskBoard.Task(id: "t1abc", title: "x", request: "x", leadPane: UUID(), file: "/tmp/t1abc.md", created: Date())
        func ends(_ role: String) -> String {
            let w = TaskBoard.Worker(id: "t1abc.1", paneID: nil, role: role, part: "x", doneWhen: "", command: "claude", status: "working")
            return TaskBoard.brief(task: t, worker: w).components(separatedBy: "\n").first { $0.hasPrefix("When you finish") } ?? ""
        }
        XCTAssertTrue(ends("impl").hasPrefix("When you finish, report against \"done when\", each point met or not with evidence"))
        t.queueItem = id
        XCTAssertTrue(ends(id).hasPrefix("When you finish, report as your part says: cortland-ctl report \"<report>\"."))
        XCTAssertEqual(ends("reviewer"), "When you finish, give your verdict as your part says.")
    }
}
