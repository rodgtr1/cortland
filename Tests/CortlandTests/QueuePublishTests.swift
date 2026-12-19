import CortlandCore
import CortlandDaemonProtocol
import Foundation
import XCTest
@testable import Cortland

/// Publishing's decisions (mac-parity.md section 7, phase 6), as the Linux
/// tests have them (tests/queue_tests.cpp): what proves accepted work landed
/// (a squash merge included), gh's failures, git merge-tree's answer, merge
/// readiness for one pair of commits, the next step and its words for
/// cortland-ctl, and the landed-work audit.
final class QueuePublishTests: XCTestCase {
    private func sha(_ c: Character) -> String { String(repeating: c, count: 40) }

    private func done(_ id: String, branch: String) -> QueueItem {
        var it = QueueItem(id: id)
        it.title = id
        it.state = .done
        it.branch = branch
        return it
    }

    // MARK: - Landing (after_mode: merged)

    func testLandingNeedsProofOfTheAcceptedCommit() {
        let a = sha("a"), head = sha("b"), squash = sha("c"), main0 = sha("d"), main1 = sha("e"), old = sha("f")
        // a is in head; main1 has squash.
        var inside: Set<String> = [a + head, squash + main1]
        var f = QueueLandingFacts()
        f.defaultBranch = "main"
        f.target = main0
        f.contains = { x, y in inside.contains(x + y) }
        var d = done("qaaaa", branch: "queue/a")
        func why(_ f: QueueLandingFacts) -> String {
            let l = Queue.landing(d, facts: f)
            return l.landed ? "landed" : l.why
        }
        // No whole commit id recorded: never a branch's name in its place.
        for c in ["", "main", "aaaaaaa", a + "\n"] {
            d.acceptedCommit = c
            XCTAssertEqual(why(f), "no record of which commit of qaaaa was accepted: retry it")
        }
        d.acceptedCommit = a
        XCTAssertEqual(why(f), "waits for qaaaa (accepted aaaaaaa) to be merged into main")
        f.originTarget = head
        XCTAssertEqual(why(f), "qaaaa (accepted aaaaaaa) is merged on origin, not in your main yet: pull main")
        f.originTarget = ""
        var g = f  // ancestry, and the commit itself
        g.target = head
        XCTAssertTrue(Queue.landing(d, facts: g).landed)
        g.target = a
        XCTAssertTrue(Queue.landing(d, facts: g).landed)
        g.target = ""
        XCTAssertFalse(Queue.landing(d, facts: g).landed)
        g.target = head
        g.contains = nil
        XCTAssertFalse(Queue.landing(d, facts: g).landed)

        // Squashed: each piece of the proof missing in turn.
        f.prUrl = "https://github.com/o/r/pull/7"
        XCTAssertTrue(why(f).hasSuffix("asking GitHub about PR #7"), why(f))
        f.pr.asked = true
        f.pr.error = "no network"
        XCTAssertTrue(why(f).hasSuffix("couldn't ask GitHub about PR #7 (no network)"), why(f))
        let json = #"{"url":"https://github.com/o/r/pull/7","number":7,"state":"MERGED","headRefOid":"\#(head)","baseRefName":"main","mergeCommit":{"oid":"\#(squash)"}}"#
        f.pr = Queue.remotePrFromJSON(Data(json.utf8), at: 1)
        XCTAssertEqual(f.pr.mergeCommit, squash)
        XCTAssertEqual(why(f), "qaaaa (accepted aaaaaaa) is merged (PR #7), not in your main yet: pull main")
        f.target = main1
        XCTAssertEqual(why(f), "landed")
        let good = f
        func broken(_ change: (inout QueueRemotePr) -> Void) -> String {
            var b = good
            change(&b.pr)
            return why(b)
        }
        XCTAssertTrue(broken { $0.state = "OPEN" }.hasSuffix("PR #7 isn't merged yet"))
        XCTAssertTrue(broken { $0.state = "CLOSED" }.hasSuffix("PR #7 was closed without merging"))
        XCTAssertTrue(broken { $0.baseRefName = "queue/parent" }.hasSuffix("PR #7 was merged into queue/parent"))
        XCTAssertTrue(broken { $0.headRefOid = "" }.hasSuffix("GitHub didn't say which commits PR #7 merged"))
        XCTAssertTrue(broken { $0.mergeCommit = "" }.hasSuffix("GitHub didn't say which commits PR #7 merged"))
        XCTAssertTrue(broken { $0.number = 8 }.hasSuffix("GitHub's answer for PR #7 is another pull request"))
        // Merged at another revision: before the accepted one, or unknown here.
        XCTAssertTrue(broken { $0.headRefOid = old }.hasSuffix("PR #7 was merged at fffffff, without it"))
        var unknown = good
        unknown.contains = { x, y in y == head ? nil : inside.contains(x + y) }
        XCTAssertTrue(why(unknown).hasSuffix("which can't be compared here (fetch origin)"), why(unknown))
        inside = []
        XCTAssertFalse(Queue.landing(d, facts: good).landed)
    }

    // MARK: - gh and git, read

    func testGhFailureIsItsTellingLine() {
        XCTAssertEqual(Queue.ghFailure("\nCreating pull request for x into y in o/r\n\npull request create failed: GraphQL: "
            + "Head sha can't be blank, Base sha can't be blank, No commits between main and x, "
            + "Base ref must be a branch (createPullRequest)\n"), "No commits between main and x")
        XCTAssertEqual(Queue.ghFailure("Warning: 2 uncommitted changes\nHTTP 401: Bad credentials\nmore\n"), "HTTP 401: Bad credentials")
        XCTAssertTrue(Queue.ghFailure("\n\n").isEmpty)
    }

    func testCompareUrlForAPullRequest() {
        XCTAssertEqual(Queue.compareUrl("https://github.com/o/r", base: "main", branch: "queue/qaaaa-a b"),
                       "https://github.com/o/r/compare/main...queue/qaaaa-a%20b?expand=1")
        XCTAssertEqual(Queue.compareUrl("https://github.com/o/r.git/", base: "main", branch: "x"),
                       "https://github.com/o/r/compare/main...x?expand=1")
        XCTAssertTrue(Queue.compareUrl("git@github.com:o/r.git", base: "main", branch: "x").isEmpty)
        XCTAssertTrue(Queue.compareUrl("https://github.com/o/r", base: "", branch: "x").isEmpty)
    }

    func testPrChecksAndRemotePrFromGh() {
        let rollup = #"""
        {"url":"https://github.com/o/r/pull/3","number":3,"state":"OPEN","headRefName":"queue/qa","headRefOid":"h",
         "baseRefName":"main","isCrossRepository":false,"mergeCommit":null,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN",
         "statusCheckRollup":[
          {"__typename":"CheckRun","name":"build","workflowName":"CI","status":"COMPLETED","conclusion":"SUCCESS",
           "startedAt":"2026-01-01T00:00:00Z","detailsUrl":"https://github.com/o/r/actions/runs/1/job/1"},
          {"__typename":"CheckRun","name":"build","workflowName":"CI","status":"COMPLETED","conclusion":"FAILURE",
           "startedAt":"2026-01-02T00:00:00Z","detailsUrl":"https://github.com/o/r/actions/runs/2/job/2"},
          {"__typename":"StatusContext","context":"lint","state":"PENDING","targetUrl":"https://ci.example/1"}]}
        """#
        let p = Queue.remotePrFromJSON(Data(rollup.utf8), at: 5)
        XCTAssertTrue(p.ok && p.isOpen)
        XCTAssertEqual(p.number, 3)
        XCTAssertEqual(p.mergeState, "CLEAN")
        // The check that ran again counts only as it last did; failed ones first.
        XCTAssertEqual(p.checks, "fail")
        XCTAssertEqual(p.checkList.count, 2)
        XCTAssertEqual(p.checkList.first?.objectValue?["state"]?.stringValue, "fail")
        XCTAssertEqual(p.checkList.first?.objectValue?["url"]?.stringValue, "https://github.com/o/r/actions/runs/2/job/2")
        XCTAssertEqual(p.checkList.last?.objectValue?["state"]?.stringValue, "pending")
        XCTAssertFalse(Queue.remotePrFromJSON(Data("no".utf8), at: 1).ok)
        // A pending check is asked about within a minute; else about 5.
        XCTAssertLessThanOrEqual(Queue.prRefreshMs(p, young: false, jitter: 1), 60_000)
        var settled = p
        settled.checkList = []
        XCTAssertGreaterThan(Queue.prRefreshMs(settled, young: false, jitter: 0), 4 * 60_000)
        let heads = Queue.remoteHeadsFrom("aaa\trefs/heads/main\nbbb\trefs/heads/queue/qa\nccc\tHEAD\n", at: 1)
        XCTAssertEqual(heads.heads, ["main": "aaa", "queue/qa": "bbb"])
    }

    func testMergeTrialReadsGit() {
        func z(_ parts: [String]) -> String { parts.joined(separator: "\0") }
        var t = Queue.mergeTrialFrom(z(["7ree", ""]), exitCode: 0, err: "")
        XCTAssertTrue(t.ok && t.clean)
        XCTAssertEqual(t.tree, "7ree")
        t = Queue.mergeTrialFrom(z(["7ree", "tools/daemoncontrol.cpp", "gone.txt", "odd.bin", "", "1", "docs/queue.md", "Auto-merging",
                                    "Auto-merging docs/queue.md\n", "1", "tools/daemoncontrol.cpp", "Auto-merging",
                                    "Auto-merging tools/daemoncontrol.cpp\n", "1", "tools/daemoncontrol.cpp", "CONFLICT (contents)",
                                    "CONFLICT (content): Merge conflict in tools/daemoncontrol.cpp\n", "1", "gone.txt",
                                    "CONFLICT (modify/delete)", "CONFLICT (modify/delete): gone.txt deleted in a\n", "1", "odd.bin",
                                    "CONFLICT (something new)", "CONFLICT (something new): odd.bin\n", ""]),
                                 exitCode: 1, err: "")
        XCTAssertTrue(t.ok && !t.clean)
        XCTAssertTrue(t.tree.isEmpty)
        XCTAssertEqual(t.files.count, 3)
        XCTAssertEqual(Queue.conflictLine(t.files[0].objectValue ?? [:], targetBranch: "main"),
                       "tools/daemoncontrol.cpp: both changed the same lines")
        XCTAssertEqual(t.files[1].objectValue?["why"]?.stringValue, "one changed it, the other deleted it")
        XCTAssertEqual(t.files[2].objectValue?["why"]?.stringValue, "CONFLICT (something new): odd.bin")
        var f = t.files[0].objectValue ?? [:]
        f["target"] = .array([.string("9d497a9 Merge #62"), .string("42aa83e Move to draft")])
        f["accepted"] = .array([.string("437bc26 Unsent cards")])
        XCTAssertEqual(Queue.conflictLine(f, targetBranch: "main"),
                       "tools/daemoncontrol.cpp: both changed the same lines · main: 9d497a9 Merge #62, 42aa83e Move to draft · "
                       + "accepted: 437bc26 Unsent cards")
        // An old git, or a commit that isn't here: never clean, never a conflict.
        t = Queue.mergeTrialFrom("", exitCode: 128, err: "fatal: not something we can merge\nmore")
        XCTAssertTrue(!t.ok && !t.clean && t.files.isEmpty)
        XCTAssertEqual(t.error, "fatal: not something we can merge")
        XCTAssertFalse(Queue.mergeTrialFrom("partial", exitCode: -1, err: "").ok)
    }

    // MARK: - Merge readiness

    func testCandidateOutcomeNeedsTheExactCommit() {
        func resp(_ states: [String], _ ev: [String: JSONValue] = [:]) -> [String: JSONValue] {
            var e: [String: JSONValue] = ["revision": .string("c0"), "revision_after": .string("c0"), "clean": .bool(true),
                                          "clean_after": .bool(true)]
            for (k, v) in ev { e[k] = v }
            let checks: [JSONValue] = states.enumerated().map { .object(["name": .string("n\($0.offset)"), "state": .string($0.element)]) }
            return ["ok": .bool(true), "result": .object(["checks": .array(checks), "evidence": .object(e)])]
        }
        var r = Queue.candidateOutcome(commit: "c0", response: resp(["passed", "passed"]))
        XCTAssertEqual(r.outcome, "passed")
        XCTAssertTrue(r.why.isEmpty)
        r = Queue.candidateOutcome(commit: "c0", response: resp(["passed", "failed", "timed_out"]))
        XCTAssertEqual(r.outcome, "failed")
        XCTAssertEqual(r.why, "n1, n2 didn't pass")
        XCTAssertEqual(Queue.candidateOutcome(commit: "c0", response: resp([])).outcome, "error")
        XCTAssertEqual(Queue.candidateOutcome(commit: "c1", response: resp(["passed"])).outcome, "error")
        XCTAssertEqual(Queue.candidateOutcome(commit: "", response: resp(["passed"], ["revision": .string(""),
                                                                                     "revision_after": .string("")])).outcome, "error")
        XCTAssertEqual(Queue.candidateOutcome(commit: "c0", response: resp(["passed"], ["revision_after": .string("c2")])).outcome, "error")
        XCTAssertEqual(Queue.candidateOutcome(commit: "c0", response: resp(["passed"], ["clean": .bool(false)])).outcome, "error")
        XCTAssertEqual(Queue.candidateOutcome(commit: "c0", response: resp(["passed"], ["clean_after": .bool(false)])).outcome, "error")
        XCTAssertEqual(Queue.candidateOutcome(commit: "c0", response: resp(["passed"], ["inputs_changed": .bool(true)])).outcome, "error")
        r = Queue.candidateOutcome(commit: "c0", response: ["ok": .bool(false), "error": .string("untrusted")])
        XCTAssertEqual(r.outcome, "error")
        XCTAssertEqual(r.why, "untrusted")
    }

    func testCandidateViewIsForOnePairOfCommits() {
        var f = QueueCandidateFacts()
        f.branch = "queue/qa-x"
        f.head = "aaaaaaa1"
        f.branchTip = "aaaaaaa1"
        f.targetBranch = "main"
        f.target = "bbbbbbb1"
        f.targetHere = true
        f.fresh = true
        f.trial.ok = true
        f.trial.clean = true
        func state(_ f: QueueCandidateFacts) -> String {
            let v = Queue.candidateView(f)
            // Never ready under another name.
            if (v["ready"]?.boolValue ?? false) != (v["state"]?.stringValue == "ready") { return "ready and state disagree" }
            return (v["state"]?.stringValue ?? "") + "/" + (v["action"]?.stringValue ?? "")
        }
        XCTAssertEqual(state(f), "unchecked/check")
        XCTAssertEqual(Queue.candidateView(f)["label"]?.stringValue, "Check with main")
        f.last = ["head": .string(f.head), "target": .string(f.target), "outcome": .string("passed"), "commit": .string("c0"),
                  "at": .string("then")]
        XCTAssertEqual(state(f), "ready/")
        XCTAssertEqual(Queue.candidateView(f)["headline"]?.stringValue, "Ready to merge into main")
        var o = f
        o.fresh = false
        XCTAssertEqual(state(o), "passed/refresh")
        o = f
        o.headOnPr = false
        XCTAssertEqual(state(o), "passed/")
        XCTAssertTrue((Queue.candidateView(o)["reason"]?.stringValue ?? "").contains("the PR doesn't have the accepted commit yet"))
        o = f
        o.branchTip = "aaaaaaa9"
        XCTAssertEqual(state(o), "unknown/refresh")
        o.branchTip = ""  // its branch deleted: the accepted commit stands
        XCTAssertEqual(state(o), "ready/")
        o = f
        o.targetHere = false
        XCTAssertEqual(state(o), "unknown/refresh")
        XCTAssertTrue((Queue.candidateView(o)["reason"]?.stringValue ?? "").contains("git fetch origin"))
        o = f
        o.trial.ok = false
        XCTAssertEqual(state(o), "unknown/refresh")
        // main moved: the pass is for another pair, and says so.
        f.target = "bbbbbbb2"
        XCTAssertEqual(state(f), "unchecked/check")
        XCTAssertEqual(Queue.candidateView(f)["outdated"]?.objectValue?["moved"]?.stringValue, "target")
        // A conflict: Fix conflicts, with each file's line.
        f.trial.clean = false
        f.trial.files = [.object(["path": .string("a.txt"), "why": .string("both changed the same lines")])]
        XCTAssertEqual(state(f), "conflict/fix_conflicts")
        XCTAssertEqual(Queue.candidateView(f)["files"]?.arrayValue?.first?.objectValue?["line"]?.stringValue,
                       "a.txt: both changed the same lines")
        f.hasOrigin = false
        XCTAssertEqual(state(f), "conflict/")
        // Running: Stop checking.
        f.trial.clean = true
        f.trial.files = []
        f.running = ["head": .string(f.head), "target": .string(f.target), "state": .string("checking")]
        XCTAssertEqual(state(f), "checking/cancel")
    }

    func testFixSpecsSayWhatToDo() {
        let spec = Queue.conflictFixSpec(title: "Parser", targetBranch: "main", target: sha("a"), head: sha("b"),
                                         files: ["src/a.swift", "README.md"])
        XCTAssertTrue(spec.contains("src/a.swift"), spec)
        XCTAssertTrue(spec.contains("main"), spec)
        let repair = Queue.repairPrSpec(title: "Parser", prUrl: "https://github.com/o/r/pull/7", branch: "queue/qa",
                                        commit: sha("c"), target: "release", failed: [.object(["name": .string("build"), "summary": .string("failed"),
                                                                            "log": .string("error: boom")])])
        XCTAssertTrue(repair.contains("build"), repair)
        XCTAssertTrue(repair.contains("error: boom"), repair)
        XCTAssertTrue(repair.contains("https://github.com/o/r/pull/7"), repair)
        // Whether the PR's target already fixed it comes before any diagnosis.
        let first = repair.range(of: "1. First see whether `origin/release` already fixed it")
        let diagnose = repair.range(of: "2. Find the cause")
        XCTAssertNotNil(first, repair)
        XCTAssertNotNil(diagnose, repair)
        if let first, let diagnose {
            XCTAssertTrue(repair[first.lowerBound..<diagnose.lowerBound].contains("stop here"), repair)
        }
        let long = (1...500).map { "line \($0)" }.joined(separator: "\n")
        let excerpt = Queue.failedLogExcerpt(long)
        XCTAssertTrue(excerpt.contains("line 500"))
        XCTAssertFalse(excerpt.contains("line 1\n"))
    }

    // MARK: - The next step

    func testNextStepFromIntegration() {
        func view(_ status: String, _ next: String, _ more: [String: JSONValue] = [:]) -> [String: JSONValue] {
            var v: [String: JSONValue] = [
                "unit": .string("sabcd"), "kind": .string("stack"), "title": .string("Parser"), "status": .string(status),
                "reason": .string("the reason"), "next_action": .string(next),
                "accepted": .object(["item": .string("qf"), "branch": .string("queue/qf-fix"), "commit": .string("fffffff1")]),
                "base": .object(["branch": .string("main"), "onto": .string("main")]),
                "outstanding": .array([.object(["id": .string("qf"), "kind": .string("fix"), "title": .string("Cover it"),
                                                "state": .string("done"), "in": .string("no")])]),
            ]
            for (k, x) in more { v[k] = x }
            return v
        }
        let pr: JSONValue = .object(["url": .string("https://github.com/o/r/pull/7"), "number": .number(7),
                                     "branch": .string("queue/qa-x"), "state": .string("OPEN"), "base": .string("main")])

        // An open PR without the late fix: Update PR, pinned to what it showed.
        var n = QueueNext.nextStep(view("outstanding", "push_to_pr", ["pr": pr]))
        XCTAssertEqual(n["action"]?.stringValue, "push_to_pr")
        XCTAssertEqual(n["label"]?.stringValue, "Update PR")
        XCTAssertEqual(n["enabled"]?.boolValue, true)
        XCTAssertEqual(n["headline"]?.stringValue, "PR #7 is missing 1 accepted item")
        XCTAssertEqual(n["expect_commit"]?.stringValue, "fffffff1")
        XCTAssertEqual(n["expect_base"]?.stringValue, "main")
        XCTAssertEqual(n["pr"]?.objectValue?["label"]?.stringValue, "PR #7")
        XCTAssertEqual(n["remains"]?.arrayValue?.first?.objectValue?["line"]?.stringValue, "qf · Cover it (fix): not on the PR")
        XCTAssertEqual(n["tone"]?.stringValue, "needs")
        // Without gh: the same step, disabled, saying why.
        n = QueueNext.nextStep(view("outstanding", "push_to_pr", ["pr": pr]), gh: false)
        XCTAssertEqual(n["enabled"]?.boolValue, false)
        XCTAssertTrue((n["note"]?.stringValue ?? "").contains("GitHub CLI"))
        // Someone else pushed: preview first.
        n = QueueNext.nextStep(view("outstanding", "push_to_pr", ["pr": pr, "external_push": .bool(true)]))
        XCTAssertEqual(n["action"]?.stringValue, "preview_push")
        XCTAssertEqual(n["label"]?.stringValue, "Preview update")

        // No PR yet: Open PR onto where the view says it goes.
        n = QueueNext.nextStep(view("not_published", "open_pr",
                                    ["base": .object(["branch": .string("queue/qz"), "onto": .string("queue/qz")])]))
        XCTAssertEqual(n["action"]?.stringValue, "open_pr")
        XCTAssertEqual(n["expect_base"]?.stringValue, "queue/qz")
        XCTAssertEqual(n["headline"]?.stringValue, "Not on a PR yet · onto queue/qz")

        // Changed outside Cortland, closed, merged without the fix, no record: no button, and why.
        for (status, next, headline) in [("diverged", "resolve", "PR #7 changed outside Cortland"),
                                         ("closed", "resolve", "PR #7 was closed without merging"),
                                         ("outstanding", "open_new_pr", "PR #7 merged without 1 accepted item"),
                                         ("unknown", "retry", "No record of what was accepted"),
                                         ("unknown", "resolve", "Unknown: this repository can't tell")] {
            n = QueueNext.nextStep(view(status, next, ["pr": pr]))
            XCTAssertEqual(n["action"]?.stringValue, next)
            XCTAssertEqual(n["label"]?.stringValue ?? "", "")
            XCTAssertEqual(n["enabled"]?.boolValue, false)
            XCTAssertFalse((n["note"]?.stringValue ?? "").isEmpty)
            XCTAssertEqual(n["headline"]?.stringValue, headline)
            XCTAssertEqual(n["tone"]?.stringValue, "blocked")
        }
        // Being published: nothing to click. A failure its caller never heard shows with its try.
        n = QueueNext.nextStep(view("not_published", "open_pr", ["publishing": .bool(true)]))
        XCTAssertEqual(n["action"]?.stringValue, "publishing")
        XCTAssertEqual(n["label"]?.stringValue, "Opening PR\u{2026}")
        n = QueueNext.nextStep(view("not_published", "open_pr", ["publish_error": .string("rejected")]))
        XCTAssertEqual(n["problem"]?.stringValue, "The last try failed: rejected")
        n = QueueNext.nextStep(view("published", "none", ["pr": pr, "outstanding": .array([])]))
        XCTAssertEqual(n["action"]?.stringValue, "view_pr")
        XCTAssertEqual(n["view_url"]?.stringValue, "https://github.com/o/r/pull/7")
        XCTAssertEqual(n["tone"]?.stringValue, "done")
        // CI under way on the accepted commit: active work, not muted text.
        var ciPr = pr.objectValue ?? [:]
        ciPr["head"] = .string("fffffff1")
        ciPr["ci"] = .object(["state": .string("pending")])
        n = QueueNext.nextStep(view("published", "none", ["pr": .object(ciPr), "outstanding": .array([])]))
        XCTAssertEqual(n["headline"]?.stringValue, "CI running")
        XCTAssertEqual(n["tone"]?.stringValue, "run")
        XCTAssertEqual(n["action"]?.stringValue, "view_pr")
        // CI failed: Repair PR, with a note only when the target moved since.
        ciPr["base"] = .string("release")
        ciPr["ci"] = .object(["state": .string("fail"), "checks": .array([
            .object(["name": .string("build"), "state": .string("fail")])])])
        ciPr["merge_state"] = .string("BLOCKED")
        n = QueueNext.nextStep(view("published", "none", ["pr": .object(ciPr), "outstanding": .array([])]))
        XCTAssertEqual(n["action"]?.stringValue, "repair_pr")
        XCTAssertNil(n["note"])
        ciPr["merge_state"] = .string("BEHIND")
        let behind = view("published", "none", ["pr": .object(ciPr), "outstanding": .array([])])
        n = QueueNext.nextStep(behind)
        XCTAssertEqual(n["action"]?.stringValue, "repair_pr")
        XCTAssertEqual(n["enabled"]?.boolValue, true)
        let note = "release has moved since this run and may have fixed it already: try updating PR #7's branch from release first"
        XCTAssertEqual(n["note"]?.stringValue, note)
        XCTAssertTrue(QueueNext.integrationText(behind).contains(note))
        n = QueueNext.nextStep(view("merged", "none", ["pr": pr, "outstanding": .array([])]))
        XCTAssertEqual(n["headline"]?.stringValue, "Merged")

        // In words, for cortland-ctl.
        let text = QueueNext.integrationText(view("outstanding", "push_to_pr", [
            "pr": pr, "remote_head": .string("aaaaaaa9"), "published": .object(["commit": .string("aaaaaaa9")]),
            "evidence": .object(["state": .string("fresh"), "age_secs": .number(4)])]))
        XCTAssertTrue(text.hasPrefix("Parser (stack sabcd): PR #7 is missing 1 accepted item\n"), text)
        XCTAssertTrue(text.contains("  Status:    outstanding\n"), text)
        XCTAssertTrue(text.contains("  PR:        #7 https://github.com/o/r/pull/7 (head queue/qa-x, onto main, open)\n"), text)
        XCTAssertTrue(text.contains("  Accepted:  queue/qf-fix at fffffff (qf)\n"), text)
        XCTAssertTrue(text.contains("  Origin:    queue/qa-x is at aaaaaaa\n"), text)
        XCTAssertTrue(text.contains("  Remains:   qf · Cover it (fix): not on the PR\n"), text)
        XCTAssertTrue(text.contains("  Why:       the reason\n"), text)
        XCTAssertTrue(text.contains("  Next:      Update PR, from its card in the Queue panel"), text)
        XCTAssertTrue(text.contains("  Evidence:  fresh, checked 4 s ago\n"), text)
        XCTAssertTrue(QueueNext.integrationText(view("unknown", "refresh", ["pr": pr]))
            .contains("  Next:      Refresh: cortland-ctl queue integration sabcd --refresh\n"))
    }

    /// Clicking a Ready for PR or held card opens its latest phase (held
    /// cards keep theirs under "held"), or a loose item itself.
    @MainActor
    func testReadyAndHeldCardsOpenTheirLatestPhase() {
        let vc = QueuePanelViewController(model: QueuePanelModel(send: { _, _ in }, observeEvents: false))
        let phases: JSONValue = .object(["phases": .array([.object(["id": .string("q1")]), .object(["id": .string("q2")])])])
        for (role, key) in [("stack_ready", "ready"), ("stack_held", "held")] {
            XCTAssertEqual(vc.needsCardTargetId(["id": .string("s1"), "role": .string(role), key: phases]), "q2", role)
            XCTAssertEqual(vc.needsCardTargetId(["id": .string("q5"), "role": .string(role), "loose": .bool(true)]), "q5", role)
        }
        XCTAssertEqual(vc.needsCardTargetId(["id": .string("q7"), "role": .string("review")]), "q7")
    }

    // MARK: - Landed work

    func testLandedAuditClassifiesEvidence() {
        let c = sha("c"), target = sha("a"), head = sha("b"), merge = sha("d")
        let url = "https://github.com/o/r/pull/7"
        let now: Int64 = 10_000_000
        var one = done("qonee", branch: "queue/qonee")
        one.acceptedCommit = c
        one.prUrl = url
        one.prBranch = "queue/qonee"
        var inside: Set<String> = []  // a + b: a is in b
        var gone: Set<String> = []  // not in this repository
        func facts() -> QueueAuditFacts {
            var f = QueueAuditFacts()
            f.localDefault = "main"
            f.defaultBranch = "main"
            f.heads.asked = true
            f.heads.ok = true
            f.heads.at = now
            f.now = now
            f.heads.heads["main"] = target
            f.targetAfter = target
            f.targetHere = true
            f.contains = { a, b in gone.contains(a) || gone.contains(b) ? nil : inside.contains(a + b) }
            var p = QueueRemotePr()
            p.asked = true
            p.ok = true
            p.at = now
            p.url = url
            p.number = 7
            p.state = "MERGED"
            p.headRefName = "queue/qonee"
            p.headRefOid = head
            p.baseRefName = "main"
            p.mergeCommit = merge
            f.prs[url] = p
            return f
        }
        func check(_ f: QueueAuditFacts, _ want: String, _ result: String, line: UInt = #line) {
            let a = Queue.audit("", items: [one], facts: f)
            XCTAssertEqual(a["accepted"]?.arrayValue?.first?.objectValue?["status"]?.stringValue, want, line: line)
            XCTAssertEqual(a["outcome"]?.stringValue, result, line: line)
            XCTAssertEqual(a["all_clear"]?.boolValue ?? false, result == "all_clear", line: line)
        }
        func pr(_ change: (inout QueueRemotePr) -> Void) -> QueueAuditFacts {
            var f = facts()
            change(&f.prs[url]!)
            return f
        }
        func with(_ change: (inout QueueAuditFacts) -> Void) -> QueueAuditFacts {
            var f = facts()
            change(&f)
            return f
        }
        // A squash: the PR's head had it, and main has the commit it became.
        inside = [c + head, merge + target]
        check(facts(), "landed", "all_clear")
        XCTAssertEqual(Queue.audit("", items: [one], facts: facts())["accepted"]?.arrayValue?.first?.objectValue?["how"]?.stringValue, "pr")
        check(pr { $0.headRefName = "other" }, "unverifiable", "unverified")
        check(pr { $0.crossRepository = true }, "unverifiable", "unverified")
        check(pr { $0.number = 8 }, "unverifiable", "unverified")
        check(pr { $0.mergeCommit = "" }, "unverifiable", "unverified")
        check(pr { $0.ok = false; $0.error = "gh failed" }, "unknown", "unverified")
        check(pr { $0.asked = false }, "unknown", "unverified")
        check(pr { $0.state = "OPEN" }, "absent", "outstanding")
        check(pr { $0.state = "CLOSED" }, "absent", "outstanding")
        // Merged there, but main doesn't have that merge; or into another branch.
        inside = [c + head]
        check(facts(), "unverifiable", "unverified")
        check(pr { $0.baseRefName = "queue/parent" }, "absent", "outstanding")
        inside = [merge + target]
        gone = [head]
        check(facts(), "unknown", "unverified")
        gone = []

        // In main's own history, whatever GitHub says; but only as origin is now.
        inside = [c + target]
        check(facts(), "landed", "all_clear")
        check(pr { $0.ok = false }, "landed", "all_clear")
        check(with { $0.heads.ok = false; $0.heads.error = "no route" }, "unknown", "unverified")
        check(with { $0.heads.at = 1 }, "unknown", "unverified")
        check(with { $0.targetHere = false }, "unknown", "unverified")
        check(with { $0.targetAfter = merge }, "landed", "unverified")
        check(with { $0.queueMoved = true }, "landed", "unverified")
        check(with { $0.errors = ["qbadd.md: bad state"] }, "landed", "unverified")

        // Not there, and no PR recorded.
        inside = []
        one.prUrl = ""
        check(facts(), "no_record", "unverified")
        check(with { $0.copied = { _, _ in true } }, "unverifiable", "unverified")
        check(with { $0.shallow = true }, "unknown", "unverified")
        one.acceptedCommit = "main"  // a name isn't a commit
        check(facts(), "unverifiable", "unverified")
        XCTAssertEqual(Queue.audit("", items: [], facts: facts())["all_clear"]?.boolValue ?? false, false)
        XCTAssertFalse(QueueNext.auditText(Queue.audit("", items: [one], facts: facts())).isEmpty)
    }
}
