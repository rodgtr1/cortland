import CortlandCore
import CortlandDaemonProtocol
import XCTest

/// The queue's checks and review, phase 3, as pure functions (QueueReview.swift,
/// QueueExplain.swift): what the worker and the reviewer are told, how a
/// verdict is decided, the attempts and base results kept, and why an item's
/// checks came to what they did.
final class QueueReviewTests: XCTestCase {
    private var dir: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "cortland-qreview-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func check(_ name: String, _ state: String, exit: Int = 1, tail: String = "", tests: [String]? = nil) -> Verify.CheckJSON {
        var c = Verify.CheckJSON(name: name, command: "./\(name)", state: state, exitCode: exit, durationMs: 10, outputTail: tail)
        c.tests = tests
        return c
    }

    // MARK: - Verdicts and review modes

    func testVerdictNamesAndLabels() {
        XCTAssertEqual(QueueVerdict(name: "follow-ups"), .follow_ups)
        XCTAssertEqual(QueueVerdict(name: " Send_Back "), .send_back)
        XCTAssertNil(QueueVerdict(name: "approve"))
        XCTAssertEqual(Queue.verdictLabel("accept"), "approved")
        XCTAssertEqual(Queue.verdictLabel("follow_ups"), "approved with follow-ups")
        XCTAssertEqual(Queue.verdictLabel("send_back"), "send it back")
        XCTAssertEqual(Queue.verdictLabel("needs_you"), "needs you")
        XCTAssertEqual(Queue.verdictLabel(""), "")
    }

    func testReviewModeComesFromTheItemThenConfigThenSuggest() {
        var it = QueueItem(id: "q1")
        XCTAssertEqual(Queue.reviewModeOf(it, configured: ""), .suggest)
        XCTAssertEqual(Queue.reviewModeOf(it, configured: "send-back"), .send_back)
        it.review = "off"
        XCTAssertEqual(Queue.reviewModeOf(it, configured: "accept"), .off)
    }

    func testDecideReviewGoesOnlyAsFarAsTheModeLets() {
        XCTAssertEqual(Queue.decideReview(.accept, mode: .suggest, round: 1, maxRounds: 2).action, .forYou)
        XCTAssertEqual(Queue.decideReview(.accept, mode: .suggest, round: 1, maxRounds: 2).why,
                       "the reviewer would accept it; accepting is yours")
        XCTAssertEqual(Queue.decideReview(.follow_ups, mode: .accept, round: 1, maxRounds: 2).action, .accept)
        XCTAssertEqual(Queue.decideReview(.send_back, mode: .suggest, round: 1, maxRounds: 2).why,
                       "the reviewer would send it back; its feedback is in Send back")
        XCTAssertEqual(Queue.decideReview(.send_back, mode: .send_back, round: 2, maxRounds: 2).action, .sendBack)
        XCTAssertEqual(Queue.decideReview(.send_back, mode: .accept, round: 3, maxRounds: 2).why,
                       "sent back 2 times already; the next round is yours")
        XCTAssertEqual(Queue.decideReview(.send_back, mode: .accept, round: 2, maxRounds: 1).why,
                       "sent back once already; the next round is yours")
        XCTAssertEqual(Queue.decideReview(.needs_you, mode: .accept, round: 1, maxRounds: 2).why,
                       "the reviewer leaves this one to you")
    }

    func testOnlyASendBackPastTheAutomaticRoundsMayGoToTheLead() {
        for mode in [QueueReviewMode.accept, .send_back] {
            XCTAssertTrue(Queue.leadMayDecide(.send_back, mode: mode, round: 3, maxRounds: 2))
            XCTAssertFalse(Queue.leadMayDecide(.send_back, mode: mode, round: 2, maxRounds: 2))
            for v in [QueueVerdict.accept, .follow_ups, .needs_you] {
                XCTAssertFalse(Queue.leadMayDecide(v, mode: mode, round: 3, maxRounds: 2))
            }
        }
        for mode in [QueueReviewMode.suggest, .off] {
            XCTAssertFalse(Queue.leadMayDecide(.send_back, mode: mode, round: 3, maxRounds: 2))
        }
    }

    // MARK: - Weakened tests

    func testAnAcceptIsHeldForYouWhileSomethingHoldsIt() {
        let held = "Weakened tests: test file deleted: a.test.ts"
        for v in [QueueVerdict.accept, .follow_ups] {
            XCTAssertEqual(Queue.decideReview(v, mode: .accept, round: 1, maxRounds: 2, held: held), QueueReviewDecision(.forYou, held))
            XCTAssertEqual(Queue.decideReview(v, mode: .accept, round: 1, maxRounds: 2, held: "").action, .accept)
        }
        // Yours or the worker's already: as without it.
        XCTAssertEqual(Queue.decideReview(.send_back, mode: .accept, round: 1, maxRounds: 2, held: held).action, .sendBack)
        XCTAssertEqual(Queue.decideReview(.needs_you, mode: .accept, round: 1, maxRounds: 2, held: held).why,
                       "the reviewer leaves this one to you")
    }

    func testWhatHoldsAnAccept() {
        var it = QueueItem(id: "q1")
        XCTAssertEqual(Queue.weakenedHold(it, commit: "abc"),
                       "Couldn't check it for weakened tests: the commit reviewed wasn't scanned")
        Queue.recordWeakened(&it, QueueWeakenedScan(head: "abc"))
        XCTAssertEqual(Queue.weakenedHold(it, commit: "abc"), "")
        XCTAssertFalse(Queue.weakenedHold(it, commit: "def").isEmpty, "a commit made since")
        XCTAssertFalse(Queue.weakenedHold(it, commit: "").isEmpty)
        Queue.recordWeakened(&it, QueueWeakenedScan(head: "abc", found: (1...52).map { "t\($0)" }, note: "git\n failed"))
        XCTAssertTrue(Queue.weakenedHold(it, commit: "abc").hasPrefix("Weakened tests: t1; t2; "))
        XCTAssertTrue(Queue.weakenedHold(it, commit: "abc")
            .hasSuffix("t50; and 2 more. Couldn't check all of it for weakened tests: git failed"))
        XCTAssertEqual(Queue.toJSON(it)["weakened_text"], .string(Queue.weakenedText(it)))
    }

    func testTheReviewersBriefSaysWhatTheScanFound() {
        var it = QueueItem(id: "q7k2m")
        func part() -> String { Queue.reviewerPart(it, checks: "", evidence: "/e") }
        XCTAssertFalse(part().contains("eakened tests"), "not scanned: nothing to say")
        Queue.recordWeakened(&it, QueueWeakenedScan(head: "abc"))
        XCTAssertTrue(part().contains("Cortland's scan found none."))
        Queue.recordWeakened(&it, QueueWeakenedScan(head: "abc", found: ["test file deleted: a.test.ts"]))
        XCTAssertTrue(part().contains("Weakened tests: test file deleted: a.test.ts. Look at this yourself"), part())
        it.weakenedTests = "allow"
        XCTAssertTrue(part().contains("The spec allows weakened tests (weakened_tests: allow)"), part())
    }

    @discardableResult
    private func git(_ args: String...) throws -> String {
        let r = try XCTUnwrap(RiskGitRunner.live(dir, ["-c", "user.name=T", "-c", "user.email=t@example.com"] + args))
        XCTAssertTrue(r.succeeded, "\(args): \(r.stderr)")
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Commits `files` (nil deletes one) and returns the commit.
    private func commit(_ files: [String: String?]) throws -> String {
        for (path, text) in files {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(path)
            if let text {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            } else {
                try FileManager.default.removeItem(at: url)
            }
        }
        try git("add", "-A")
        try git("commit", "-q", "-m", "x")
        return try git("rev-parse", "HEAD")
    }

    private static let pyTest = "import pytest\n\n\ndef test_sorts():\n    assert sort([2, 1]) == [1, 2]\n"

    func testScanFindsDeletedAndSkippedTestsInTheWholeDiff() throws {
        try git("init", "-q", "-b", "main")
        let base = try commit(["tests/test_a.py": Self.pyTest, "tests/test_b.py": Self.pyTest, "tests/t\u{e9}st_c.py": Self.pyTest,
                               "sort.py": "x = 1\n"])
        let skipped = Self.pyTest.replacingOccurrences(of: "def test", with: "@pytest.mark.skip\ndef test")
        _ = try commit(["tests/test_a.py": nil])
        // Not the last commit alone.
        let head = try commit(["tests/test_b.py": skipped, "tests/t\u{e9}st_c.py": skipped, "sort.py": "x = 2\n"])
        let scan = Queue.scanWeakened(dir, base: base, head: head)
        XCTAssertEqual(scan.note, "")
        XCTAssertEqual([scan.base, scan.head], [base, head])
        XCTAssertEqual(scan.found.count, 3, "\(scan.found)")
        XCTAssertTrue(scan.found.contains { $0.contains("deleted") && $0.contains("tests/test_a.py") }, "\(scan.found)")
        XCTAssertTrue(scan.found.contains { $0.contains("skipped") && $0.contains("tests/test_b.py") }, "\(scan.found)")
        XCTAssertTrue(scan.found.contains { $0.contains("skipped") && $0.contains("tests/t\u{e9}st_c.py") }, "\(scan.found)")
    }

    /// The branch's own .gitattributes can't hide a test as binary.
    func testScanGoesByTheMainCheckoutsAttributes() throws {
        try git("init", "-q", "-b", "main")
        let base = try commit(["tests/test_a.py": Self.pyTest])
        try git("checkout", "-q", "-b", "work")
        let head = try commit([".gitattributes": "*.py binary\n",
                               "tests/test_a.py": Self.pyTest.replacingOccurrences(of: "def test", with: "@pytest.mark.skip\ndef test")])
        try git("checkout", "-q", "main")
        let scan = Queue.scanWeakened(dir, base: base, head: head)
        XCTAssertEqual(scan.note, "")
        XCTAssertEqual(scan.found.count, 1, "\(scan.found)")
    }

    func testACleanChangeScansClean() throws {
        try git("init", "-q", "-b", "main")
        let base = try commit(["tests/test_a.py": Self.pyTest, "sort.py": "x = 1\n"])
        let head = try commit(["tests/test_a.py": Self.pyTest + "\n\ndef test_more():\n    assert sort([]) == []\n", "sort.py": "x = 2\n"])
        XCTAssertEqual(Queue.scanWeakened(dir, base: base, head: head), QueueWeakenedScan(base: base, head: head))
        XCTAssertEqual(Queue.scanWeakened(dir, base: base, head: base).note, "", "nothing changed")
    }

    func testAScanThatCannotReadTheChangeSaysSo() throws {
        try git("init", "-q", "-b", "main")
        let base = try commit(["tests/test_a.py": Self.pyTest])
        let head = try commit(["tests/test_a.py": Self.pyTest + "\u{0}"])
        XCTAssertEqual(Queue.scanWeakened(dir, base: base, head: head).note, "git doesn't show what changed in tests/test_a.py")
        XCTAssertEqual(Queue.scanWeakened(dir, base: base, head: "").note, "its branch has no commit to read")
        XCTAssertEqual(Queue.scanWeakened(dir, base: "", head: head).note, "no base commit was pinned when its branch was made")
        let gone = String(repeating: "1", count: 40)
        XCTAssertTrue(Queue.scanWeakened(dir, base: gone, head: head).note.hasPrefix("its base commit 111111111111 can't be read ("))
        XCTAssertTrue(Queue.scanWeakened(dir, base: base, head: gone).note.hasPrefix("its changes since \(base.prefix(12)) can't be read ("))
        let none = Queue.scanWeakened(dir, base: base, head: head) { _, _ in nil }
        XCTAssertEqual(none.note, "its base commit \(base.prefix(12)) can't be read (git failed)")
    }

    func testReviewingAndReviewerStarted() {
        var it = QueueItem(id: "q1")
        it.state = .review
        XCTAssertFalse(Queue.reviewing(it))
        it.reviewPending = "2026-01-01T00:00:00.000Z"
        XCTAssertTrue(Queue.reviewing(it))
        XCTAssertFalse(Queue.reviewerStarted(it), "pending isn't started")
        it.reviewStarted = "2026-01-01T00:00:01.000Z"
        XCTAssertTrue(Queue.reviewerStarted(it))
        it.verdict = "accept"
        XCTAssertFalse(Queue.reviewing(it))
        XCTAssertFalse(Queue.reviewerStarted(it))
    }

    func testItemJSONHasTheVerdictLabelAndAgentReview() {
        var it = QueueItem(id: "q1")
        it.state = .review
        it.reviewStarted = "2026-01-01T00:00:01.000Z"
        XCTAssertEqual(Queue.toJSON(it)["agent_review"], .string("reviewing"))
        it.verdict = "send_back"
        let o = Queue.toJSON(it)
        XCTAssertNil(o["agent_review"])
        XCTAssertEqual(o["verdict_label"], .string("send it back"))
    }

    // MARK: - The reviewer

    func testDefaultReviewerIsAnotherFamilyWhenOneIsInstalled() {
        let none: (String) -> Bool = { _ in false }
        XCTAssertEqual(Queue.defaultReviewer("claude --model sonnet", installed: none), "claude --model opus")
        XCTAssertEqual(Queue.defaultReviewer("claude", installed: { $0 == "agy" }), "agy --model gemini-4-neon-medium -i")
        XCTAssertEqual(Queue.defaultReviewer("claude", installed: { $0 == "codex" }), "codex")
        XCTAssertEqual(Queue.defaultReviewer("/usr/local/bin/codex -m x", installed: { $0 == "claude" }), "claude --model opus")
        XCTAssertEqual(Queue.defaultReviewer("codex", installed: { $0 == "agy" }), "agy --model gemini-4-neon-medium -i")
        XCTAssertEqual(Queue.defaultReviewer("agy -i", installed: { $0 == "codex" }), "codex")
        XCTAssertEqual(Queue.defaultReviewer("gemini", installed: none), "claude --model opus")
    }

    func testReviewerArgvPrefersTheItemThenConfig() {
        var it = QueueItem(id: "q1")
        XCTAssertEqual(Queue.reviewerArgv(it, configured: "/bin/rev --x a", workerCommand: "claude"),
                       ["/bin/rev", "--x", "a"])
        it.reviewBy = "codex -m o3"
        XCTAssertEqual(Queue.reviewerArgv(it, configured: "/bin/rev", workerCommand: "claude"), ["codex", "-m", "o3"])
        XCTAssertEqual(Queue.reviewerModel(["codex", "-m", "o3"]), "o3")
        XCTAssertEqual(Queue.reviewerModel(["/opt/bin/reviewer"]), "reviewer")
        XCTAssertEqual(Queue.shortWorker("claude --model=opus"), "opus")
    }

    func testReviewerPartNamesTheBranchVerdictsAndReadOnlyRule() {
        var it = QueueItem(id: "q7k2m")
        it.branch = "queue/q7k2m-x"
        it.base = "main"
        let part = Queue.reviewerPart(it, checks: "the repository's checks passed (true)", evidence: "/e")
        XCTAssertTrue(part.contains("git diff main...queue/q7k2m-x"), part)
        XCTAssertTrue(part.contains("Checks: the repository's checks passed (true)"))
        XCTAssertTrue(part.contains("Don't change anything: no edits, commits, checkouts, merges or pushes."))
        XCTAssertTrue(part.contains("cortland-ctl queue verdict q7k2m <verdict> \"<text>\""))
        XCTAssertTrue(part.contains("Evidence: the worker's screenshots"))
        XCTAssertTrue(part.contains("Ask what happens right after the changed step, and when it's quick with what's built, "
            + "try the situation the person described, through to the end, not only the part that changed (leave no "
            + "files or processes behind, and never touch the person's running Cortland)."))
        XCTAssertTrue(part.contains("List what you tried, or that you only read it: trying nothing is no "
            + "reason for send_back or needs_you."))
        XCTAssertTrue(part.contains("what's wrong, where, and what done looks like. Its first sentence stands alone, as the "
            + "item's timeline shows it as why it went back: short and plain, what goes wrong for whoever uses it, for "
            + "someone who hasn't read the code (no file names, functions or line numbers: they come after it).\n"))
        XCTAssertEqual(Queue.reviewerDoneWhen(it), "You gave one verdict for q7k2m with cortland-ctl queue verdict.")
    }

    func testReviewerChangeSaysWhatMoved() {
        XCTAssertEqual(Queue.reviewerChange(headBefore: "a", headNow: "a", treeBefore: "clean", treeNow: "clean",
                                            newCommits: 0, files: []), "")
        XCTAssertEqual(Queue.reviewerChange(headBefore: "a", headNow: "b", treeBefore: "clean", treeNow: "clean",
                                            newCommits: 1, files: []),
                       "the reviewer changed the worktree (1 new commit)")
        XCTAssertEqual(Queue.reviewerChange(headBefore: "a", headNow: "a", treeBefore: "clean", treeNow: "x",
                                            newCommits: 0, files: ["a", "b", "c", "d", "e", "f", "g"]),
                       "the reviewer changed the worktree (modified: a, b, c, d, e, 2 more)")
    }

    func testTreeHashIsCleanForNoFilesAndChangesWithThem() {
        XCTAssertEqual(Queue.treeHash([:]), "clean")
        let one = Queue.treeHash(["a.txt": "?? 0a"])
        XCTAssertEqual(one.count, 16)
        XCTAssertNotEqual(one, Queue.treeHash(["a.txt": "?? 0b"]))
    }

    func testPorcelainEntriesReadRenamesOnce() {
        let out = "?? new.txt\0R  to.txt\0from.txt\0 M edited.txt\0"
        let e = Queue.porcelainEntries(out)
        XCTAssertEqual(e.map(\.path), ["new.txt", "to.txt", "edited.txt"])
        XCTAssertEqual(e.map(\.xy), ["??", "R ", " M"])
    }

    func testFollowupsAreFixesMadeSinceTheReviewStarted() {
        var it = QueueItem(id: "q1")
        it.reviewStarted = "2026-01-01T00:00:10.000Z"
        it.fixes = ["q2", "q3"]
        var old = QueueItem(id: "q2")
        old.created = "2026-01-01T00:00:05.000Z"
        var new = QueueItem(id: "q3")
        new.created = "2026-01-01T00:00:11.000Z"
        let all = [old, new]
        XCTAssertEqual(Queue.followupsOf(it) { id in all.first { $0.id == id } }, ["q3"])
    }

    // MARK: - What the worker is told

    func testFailureAndUncommittedMessages() {
        let m = Queue.failureMessage("test: failed (exit 1)", tail: "boom")
        XCTAssertEqual(m, "The checks failed after your report:\ntest: failed (exit 1)\n\nLast output:\nboom\n\n"
            + "Fix it, commit, and report again with cortland-ctl report.")
        XCTAssertEqual(Queue.uncommittedMessage(["a.txt"]), "You left uncommitted changes: a.txt. Commit them, or delete "
            + "them if they're scratch, then report again with cortland-ctl report.")
        XCTAssertEqual(Queue.uncommittedList((1...22).map { "f\($0)" }).hasSuffix(" and 2 more"), true)
    }

    func testChecksOutcomeSplitsWhoseFailuresTheyAre() {
        var flaky = check("unit", "failed")
        flaky.intermittent = true
        flaky.replay = Verify.CheckJSON.Replay(test: "T.testA", state: "passed", exitCode: 0, durationMs: 1, outputTail: "")
        var lock = check("lint", "wait_timed_out")
        lock.reason = "gave up waiting for the build lock"
        let o = Queue.checksOutcome([check("build", "passed", exit: 0), check("test", "failed", tail: "FAIL"), flaky, lock])
        XCTAssertEqual(o.failed, ["test: failed (exit 1)"])
        XCTAssertEqual(o.waited, ["lint: gave up waiting for the build lock"])
        XCTAssertEqual(o.intermittent.count, 1)
        XCTAssertTrue(o.tail.contains("FAIL"))
        XCTAssertFalse(o.nothingToFix)
        XCTAssertTrue(Queue.checksOutcome([flaky, lock]).nothingToFix)
    }

    func testRegressionTailKeepsOnlyTheNewFailuresLines() {
        let c = check("test", "failed", tail: "A(x) failed\nLoc: here\nB(y) failed\nother", tests: ["A", "B"])
        var cmp = BaseComparison()
        cmp.failures = [FailureVerdict(check: "test", test: "A", kind: "regression", why: ""),
                        FailureVerdict(check: "test", test: "B", kind: "baseline", why: "")]
        XCTAssertEqual(Queue.regressionTail([c], cmp), "A(x) failed\nLoc: here\n")
    }

    // MARK: - Kept beside the report

    func testAttemptsAreNumberedBoundedAndKeepTheFirst() {
        var it = QueueItem(id: "q1")
        it.reported = "r"
        let big = String(repeating: "x", count: Queue.attemptOutputBytes + 10)
        let resp: [String: JSONValue] = ["ok": .bool(true), "result": .object([
            "checks": .array([.object(["name": .string("t"), "output_tail": .string(big)])]),
            "evidence": .object(["revision": .string("abc")]),
        ])]
        let a = Queue.checkAttempt(it, response: resp, waitedMs: 5, outcome: "fail")
        let c = a["checks"]?.arrayValue?.first?.objectValue ?? [:]
        XCTAssertEqual(c["output_cut"], .bool(true))
        XCTAssertEqual(c["output_tail"]?.stringValue?.utf8.count, Queue.attemptOutputBytes)
        XCTAssertEqual(a["wait_ms"]?.intValue, 5)
        XCTAssertEqual(Queue.checkAttempt(it, response: ["ok": .bool(false), "error": .string("no")], waitedMs: 0,
                                          outcome: "couldnt_run")["error"], .string("no"))

        for i in 0..<(Queue.maxAttempts + 2) {
            XCTAssertEqual(Queue.appendAttempt(dir, "q1", ["outcome": .string("o\(i)")]), "")
            XCTAssertEqual(Queue.lastAttempt(dir, "q1").last["outcome"], .string("o\(i)"))
        }
        let all = Queue.loadAttempts(dir, "q1")
        XCTAssertEqual(all.count, Queue.maxAttempts)
        XCTAssertEqual(all.first?["n"]?.intValue, 1, "the first is kept")
        XCTAssertEqual(all.last?["n"]?.intValue, Queue.maxAttempts + 2)
        XCTAssertEqual(Queue.lastAttempt(dir, "q1").count, Queue.maxAttempts)
    }

    func testBaselineCacheNeedsTheKeyAndEnoughChecks() {
        let key = BaseComparison.baselineKey(baseCommit: "abc", config: "c", environment: "e", sandboxed: false)
        var r = Verify.BaselineResult()
        r.checks = [check("test", "passed", exit: 0)]
        XCTAssertTrue(Queue.saveBaseline(dir, key: key, through: 1, result: r))
        XCTAssertEqual(Queue.loadBaseline(dir, key: key, through: 1)?.checks.first?.name, "test")
        XCTAssertNil(Queue.loadBaseline(dir, key: key, through: 2), "it ran fewer checks than asked")
        XCTAssertNil(Queue.loadBaseline(dir, key: "../x", through: 1))
    }

    func testReviewsAndBaseUpdatesRoundTrip() {
        XCTAssertTrue(Queue.writeReviews(dir, "q1", [.object(["round": .number(1), "label": .string("stopped")])]))
        XCTAssertEqual(Queue.readReviews(dir, "q1").first?.objectValue?["label"], .string("stopped"))
        XCTAssertEqual(Queue.appendBaseUpdate(dir, "q1", ["outcome": .string("updated")]), "")
        XCTAssertEqual(Queue.loadBaseUpdates(dir, "q1").first?["outcome"], .string("updated"))
        XCTAssertNotNil(Queue.loadBaseUpdates(dir, "q1").first?["at"])
    }

    // MARK: - Why: checks_explain

    private func item(_ state: String, checks: String = "", extra: [String: JSONValue] = [:]) -> [String: JSONValue] {
        var o: [String: JSONValue] = ["id": .string("q1"), "state": .string(state), "checks": .string(checks),
                                      "base_commit": .string("1111111111111111")]
        for (k, v) in extra { o[k] = v }
        return o
    }

    func testExplainWaitingForAWindowAndForATurn() {
        let held = QueueExplain.checksExplain(item: item("checking", extra: ["waits_for_window": .bool(true)]), last: [:],
                                              attempts: 0, facts: [:])
        XCTAssertEqual(held["headline"], .string("Checks wait for a window"))
        XCTAssertEqual(held["status"], .string("waiting"))
        let turn = QueueExplain.checksExplain(item: item("checking", extra: ["waiting": .string("2nd in line")]), last: [:],
                                              attempts: 0, facts: [:])
        XCTAssertEqual(turn["reason"], .string("2nd in line."))
    }

    func testExplainAPassAndARegression() {
        let last: [String: JSONValue] = ["n": .number(1), "outcome": .string("pass"), "wait_ms": .number(0),
                                         "evidence": .object(["revision": .string("aaaa")]),
                                         "checks": .array([.object(["name": .string("t"), "state": .string("passed"),
                                                                    "duration_ms": .number(2000)])])]
        let pass = QueueExplain.checksExplain(item: item("review", checks: "pass"), last: last, attempts: 1,
                                              facts: ["head": .string("aaaa")])
        XCTAssertEqual(pass["headline"], .string("Checks pass"))
        XCTAssertEqual(pass["cleared"], .bool(true))
        XCTAssertEqual(pass["timing"]?.objectValue?["text"], .string("waited 0ms for its turn · ran 2s"))

        var fail = last
        fail["outcome"] = .string("fail")
        fail["baseline"] = .object(["failures": .array([.object(["check": .string("t"), "test": .string("T.a"),
                                                                 "class": .string("regression"),
                                                                 "why": .string("t passes on the base 111")])])])
        let e = QueueExplain.checksExplain(item: item("review", checks: "fail"), last: fail, attempts: 1, facts: [:])
        XCTAssertEqual(e["headline"], .string("1 new failure against the base"))
        XCTAssertEqual(e["next"]?.objectValue?["action"], .string("review"))
        let text = QueueExplain.checksExplainText(id: "q1", e)
        XCTAssertTrue(text.hasPrefix("q1 · 1 new failure against the base\n"), text)
        XCTAssertTrue(text.contains("    [regression] t: T.a \u{2014} t passes on the base 111\n"), text)
    }

    /// box couldn't start its own sandbox and wasn't sent; unit was.
    func testExplainANestedSandboxBesideARegression() {
        let last: [String: JSONValue] = [
            "n": .number(1), "outcome": .string("fail"),
            "baseline": .object(["failures": .array(["box", "unit"].map {
                .object(["check": .string($0), "class": .string("regression"), "why": .string("\($0) passes on the base")])
            })]),
            "nested_sandbox": .object(["checks": .array([.string("box")]), "why": .string("Its own sandbox.")]),
        ]
        for (state, next) in [("running", "The worker has unit (its automatic round)."),
                              ("review", "The automatic round is used: send it back with what to fix, or retry or drop it.")] {
            let e = QueueExplain.checksExplain(item: item(state, checks: "fail"), last: last, attempts: 1, facts: [:])
            XCTAssertEqual(e["headline"], .string("1 new failure against the base, and a tool couldn't start its own sandbox"))
            XCTAssertEqual(e["reason"], .string("unit fails here and passes on the pinned base 111111111111. "
                + "Not sent, for your decision: box. Its own sandbox."))
            XCTAssertEqual(e["next"]?.objectValue?["text"], .string(next + " Yours (box): turn that tool's sandbox off, "
                + "or retry it unsandboxed."))
            let whys = (e["failures"]?.arrayValue ?? []).compactMap { $0.objectValue?["why"]?.stringValue }
            XCTAssertEqual(whys, ["kept for you, not sent: Its own sandbox.", "unit passes on the base"])
            XCTAssertEqual(e["counts"]?.objectValue?["regression"], .number(2), "the comparison is kept")
        }
    }

    func testExplainOffersAnUpdateOnlyWhenItCanHelp() {
        let last: [String: JSONValue] = ["n": .number(1), "outcome": .string("not_new"),
                                         "baseline": .object(["failures": .array([.object([
                                             "check": .string("t"), "class": .string("baseline"),
                                             "why": .string("t fails on the base too")])])])]
        let up: JSONValue = .object(["branch": .string("main"), "commit": .string("2222"), "ahead": .number(1),
                                     "contains_base": .bool(true)])
        var facts: [String: JSONValue] = ["head": .string("hhhh"), "worktree": .bool(true), "dirty": .array([]),
                                          "worker_pane": .bool(true), "upstream": up, "builds_on": .array([])]
        let e = QueueExplain.checksExplain(item: item("review", checks: "fail"), last: last, attempts: 1, facts: facts)
        let u = e["update"]?.objectValue ?? [:]
        XCTAssertEqual(u["offered"], .bool(true))
        XCTAssertEqual(u["enabled"], .bool(true))
        XCTAssertEqual(u["expect_head"], .string("hhhh"))
        XCTAssertEqual(u["expect_onto"], .string("2222"))
        XCTAssertEqual(e["next"]?.objectValue?["action"], .string("update_recheck"))
        XCTAssertTrue(QueueExplain.checksExplainText(id: "q1", e).contains("(cortland-ctl queue update q1)"))

        facts["dirty"] = .array([.string("x.txt")])
        let dirty = QueueExplain.checksExplain(item: item("review", checks: "fail"), last: last, attempts: 1, facts: facts)
        XCTAssertEqual(dirty["update"]?.objectValue?["enabled"], .bool(false))
        XCTAssertEqual(dirty["recheck"]?.objectValue?["safe"], .bool(false))
        XCTAssertTrue(QueueExplain.checksExplainText(id: "q1", dirty).contains("Not now: its worktree has uncommitted changes"))
    }

    func testDurationText() {
        XCTAssertEqual(QueueExplain.durationText(350), "350ms")
        XCTAssertEqual(QueueExplain.durationText(51_000), "51s")
        XCTAssertEqual(QueueExplain.durationText(125_000), "2m 5s")
        XCTAssertEqual(QueueExplain.durationText(3_660_000), "1h 1m")
    }
}
