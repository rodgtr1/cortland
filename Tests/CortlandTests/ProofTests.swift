import CortlandCore
import CortlandDaemonProtocol
import CortlandProof
import Foundation
import XCTest

/// Proof (mac-parity 6b): parsing what `cortland-ctl proof` sends, when the
/// inbox shows a line or a card, how each part is judged, the card's verdict
/// and checklist, and what's kept on a task's worker.
final class ProofTests: XCTestCase {
    private func parse(_ json: String) throws -> Proof.Submission {
        try Proof.parse(Data(json.utf8))
    }

    private func parseError(_ json: String) -> String {
        do {
            _ = try parse(json)
            return ""
        } catch {
            return "\(error)"
        }
    }

    // MARK: - Parsing

    func testParsesSummaryPartsAndWantCard() throws {
        let p = try parse(#"""
        {"summary": "Fixed RSS dates", "want": "card",
         "parts": [{"asked": "dates in RFC 822", "proof": "the feed test", "kind": "test"},
                   {"asked": "feed builds", "kind": "command", "run": "make feed",
                    "expect": {"exit": 0, "contains": ["ok"], "lacks": "error"}},
                   {"asked": "settings save", "kind": "screenshot",
                    "steps": [{"open": "/settings"}, {"type": "Ada", "into": "#name"}, {"click": "text=Save"},
                              {"wait": 200}, {"reload": true}, {"expect": "#name", "value": "Ada"},
                              {"gone": ".error"}, {"shot": "Saved"}]}]}
        """#)
        XCTAssertEqual(p.summary, "Fixed RSS dates")
        XCTAssertTrue(p.wantCard)
        XCTAssertEqual(p.parts.count, 3)
        XCTAssertEqual(p.parts[0].kind, "test")
        XCTAssertFalse(p.parts[0].runs)
        XCTAssertTrue(p.parts[1].runs)
        XCTAssertEqual(p.parts[1].expect.contains, ["ok"])
        XCTAssertEqual(p.parts[1].expect.lacks, ["error"])
        XCTAssertTrue(p.parts[2].shoots)
        XCTAssertEqual(p.parts[2].steps.map(\.action), ["open", "type", "click", "wait", "reload", "expect", "gone", "shot"])
        XCTAssertNotNil(p.at)
    }

    func testRefusesWhatItCantUse() {
        XCTAssertNotEqual(parseError("not json"), "")
        XCTAssertTrue(parseError(#"{"parts": [{"asked": "a"}]}"#).contains("summary"))
        XCTAssertTrue(parseError(#"{"summary": "s", "parts": []}"#).contains("parts"))
        XCTAssertTrue(parseError(#"{"summary": "s", "parts": [{"proof": "x"}]}"#).contains("asked"))
        XCTAssertTrue(parseError(#"{"summary": "s", "parts": [{"asked": "a", "kind": "vibes"}]}"#).contains("kind"))
        XCTAssertTrue(parseError(#"{"summary": "s", "parts": [{"asked": "a", "kind": "note", "run": "ls"}]}"#)
            .contains("run"))
        XCTAssertTrue(parseError(#"{"summary": "s", "parts": [{"asked": "a", "kind": "note", "steps": [{"open": "/"}]}]}"#)
            .contains("steps"))
        XCTAssertTrue(parseError(#"{"summary": "s", "parts": [{"asked": "a", "kind": "test", "expect": {"exit": 0}}]}"#)
            .contains("expect"))
        XCTAssertTrue(parseError(#"{"summary": "s", "want": "everything", "parts": [{"asked": "a"}]}"#).contains("want"))
        let tooMany = (0...Proof.maxParts).map { _ in #"{"asked": "a"}"# }.joined(separator: ",")
        XCTAssertTrue(parseError(#"{"summary": "s", "parts": [\#(tooMany)]}"#).contains("\(Proof.maxParts)"))
    }

    func testAValueStepIsOnlyForAFormField() {
        func valueOn(_ selector: String) -> String {
            #"{"summary": "s", "parts": [{"asked": "a", "kind": "screenshot", "steps": [{"expect": "\#(selector)", "value": "v"}]}]}"#
        }
        for (selector, why) in [("li#first", #"li#first is a <li>; use "text""#), ("#list > LI.done", "a <li>"),
                                ("p, div", "a <p>"), ("form button", "a <button>"), ("li:has(input)", "a <li>")] {
            let error = parseError(valueOn(selector))
            XCTAssertTrue(error.contains(why), "\(selector): \(error)")
        }
        // A field, or what only the page can tell, is kept.
        for selector in ["#name", "input[name='a b']", "form select", "textarea.notes", "div input, select", ".x", "*",
                         "text=Name", "div [data-x='p, li']", "ul :is(input)"] {
            XCTAssertNoThrow(try parse(valueOn(selector)), selector)
        }
    }

    func testRoundTripsThroughStoredJSON() throws {
        var p = try parse(#"""
        {"summary": "s", "parts": [{"asked": "a", "kind": "command", "run": "sh greet.sh", "expect": {"contains": "hi"}}]}
        """#)
        _ = Proof.prepareCommands(&p, Proof.Config())
        Proof.applyRan(&p, [Proof.Ran(state: "passed", exitCode: 0, durationMs: 12, output: "hi\n")])
        let stored = Proof.toJSON(p)
        let back = Proof.stored(stored)
        XCTAssertEqual(back.summary, "s")
        XCTAssertEqual(back.parts.first?.ran.output, "hi\n")
        XCTAssertEqual(back.parts.first?.ran.state, "passed")
        XCTAssertEqual(Proof.storedAt(stored), p.atMs)
        XCTAssertEqual(Proof.evidence(back.parts[0]), .verified)
    }

    // MARK: - When it shows

    func testInterfaceGlobsIncludeMacAndWebFilesButNotPlainMarkdown() {
        for file in ["src/App.tsx", "site/index.astro", "docs/page.mdx", "styles/main.sass", "styles/x.less", "a/b.css",
                     "Views/Main.swift.html"] where !file.hasSuffix(".swift.html") {
            XCTAssertFalse(Proof.cardFiles([file], Proof.Config()).isEmpty, file)
        }
        XCTAssertTrue(Proof.cardFiles(["README.md"], Proof.Config()).isEmpty)
        XCTAssertTrue(Proof.cardFiles(["Sources/Core/Parser.swift"], Proof.Config()).isEmpty)
    }

    func testDecideNothingLineAndCard() {
        XCTAssertEqual(Proof.decide(Proof.Signals()).level, .nothing, "nothing changed, nothing sent")
        XCTAssertEqual(Proof.decide(Proof.Signals(hasProof: true)).level, .line, "nothing changed, but proof came")
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["lib/feed.py"])).level, .line)
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["src/App.tsx"])).level, .card)
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["lib/feed.py"], requestAsks: true)).level, .card)
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["lib/feed.py"], risky: true)).level, .card)
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["lib/feed.py"], hasProof: true, agentWantsCard: true)).level, .card)
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["lib/feed.py"], agentWantsCard: true)).level, .line,
                       "want: card counts only with proof")
        // [proof] always and never.
        let always = Proof.Config(always: ["lib/**"])
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["lib/feed.py"], config: always)).level, .card)
        let never = Proof.Config(never: ["src/**"])
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["src/App.tsx"], config: never)).level, .line)
        XCTAssertEqual(Proof.decide(Proof.Signals(changed: ["src/App.tsx"], config: never, risky: true)).level, .line,
                       "never turns cards off, even for the alarm")
        XCTAssertTrue(Proof.decide(Proof.Signals(changed: ["src/App.tsx"])).why.first?.contains("src/App.tsx") ?? false)
    }

    func testRequestAsksForProof() {
        XCTAssertTrue(Proof.asksForProof("Fix the dates and prove it"))
        XCTAssertTrue(Proof.asksForProof("show me it works"))
        XCTAssertTrue(Proof.asksForProof("Do it with proof please"))
        XCTAssertFalse(Proof.asksForProof("show me the logs"))
        XCTAssertFalse(Proof.asksForProof("Fix the dates"))
    }

    func testStartsTurnOnlyFromAHookReportedWorkingAfterDoneOrIdle() {
        XCTAssertTrue(Proof.startsTurn(previous: "done", next: "working", hookAuthoritative: true))
        XCTAssertTrue(Proof.startsTurn(previous: "idle", next: "working", hookAuthoritative: true))
        XCTAssertTrue(Proof.startsTurn(previous: "", next: "working", hookAuthoritative: true))
        XCTAssertFalse(Proof.startsTurn(previous: "ready", next: "working", hookAuthoritative: true))
        XCTAssertFalse(Proof.startsTurn(previous: "done", next: "working", hookAuthoritative: false))
    }

    func testLineAndCardTitle() throws {
        let p = try parse(#"{"summary": "Fixed RSS dates", "parts": [{"asked": "a"}]}"#)
        XCTAssertEqual(Proof.line(p, report: "", checks: "checks passed"), "Fixed RSS dates · checks passed")
        XCTAssertEqual(Proof.line(Proof.Submission(), report: "Did it.\nMore", checks: ""), "Did it.")
        XCTAssertEqual(Proof.cardTitle(proofSent: true), "Proof ready")
        XCTAssertFalse(Proof.cardTitle(proofSent: false).contains("\u{2014}"), "no em dash")
    }

    // MARK: - Judging parts

    func testEvidenceOfEachKindOfPart() throws {
        var p = try parse(#"""
        {"summary": "s", "parts": [
          {"asked": "word", "proof": "I tested it", "kind": "test"},
          {"asked": "none", "proof": "", "kind": "note"},
          {"asked": "checked", "kind": "command", "run": "sh check.sh", "expect": {"contains": "ok"}},
          {"asked": "unchecked", "kind": "command", "run": "sh check.sh"},
          {"asked": "broken", "kind": "command", "run": "false", "expect": {"exit": 0}}]}
        """#)
        let commands = Proof.prepareCommands(&p, Proof.Config())
        XCTAssertEqual(commands, ["sh check.sh", "sh check.sh", "false"])
        XCTAssertEqual(Proof.evidence(p.parts[2]), .pending)
        Proof.applyRan(&p, [Proof.Ran(state: "passed", exitCode: 0, output: "ok\n"),
                            Proof.Ran(state: "passed", exitCode: 0, output: "ok\n"),
                            Proof.Ran(state: "failed", exitCode: 1)])
        XCTAssertEqual(p.parts.map(Proof.evidence), [.reported, .unverified, .verified, .observed, .failed])
        XCTAssertEqual(Proof.evidenceText(.verified), "verified")
        XCTAssertEqual(Proof.evidenceText(.observed), "seen, not checked")
        let tally = ProofCard.tally(p)
        XCTAssertEqual(tally.total, 5)
        XCTAssertEqual(tally.verified, 1)
        XCTAssertEqual(tally.failed, 1)
    }

    func testAnExpectThatOnlyRepeatsTheCommandDoesntCount() throws {
        var p = try parse(#"""
        {"summary": "s", "parts": [{"asked": "a", "kind": "command", "run": "echo done", "expect": {"contains": "done"}}]}
        """#)
        _ = Proof.prepareCommands(&p, Proof.Config())
        Proof.applyRan(&p, [Proof.Ran(state: "passed", exitCode: 0, output: "done\n")])
        XCTAssertNotEqual(Proof.evidence(p.parts[0]), .verified, "the output only echoes the command")
        XCTAssertFalse(Proof.hints(p).isEmpty)
    }

    func testCommandLimitSkipsTheRest() throws {
        var p = try parse(#"""
        {"summary": "s", "parts": [
          {"asked": "a", "kind": "command", "run": "echo 1"},
          {"asked": "b", "kind": "command", "run": "echo 2"},
          {"asked": "c", "kind": "command", "run": "echo 3"}]}
        """#)
        let run = Proof.prepareCommands(&p, Proof.Config(maxCommands: 2))
        XCTAssertEqual(run.count, 2)
        XCTAssertEqual(Proof.skippedCommands(p), 1)
        XCTAssertEqual(p.parts[2].ran.state, "skipped")
    }

    func testWaitingAndAbandonedRuns() throws {
        var p = try parse(#"{"summary": "s", "parts": [{"asked": "a", "kind": "command", "run": "true"}]}"#)
        _ = Proof.prepareCommands(&p, Proof.Config())
        XCTAssertTrue(Proof.setWaiting(&p, true))
        XCTAssertEqual(p.parts[0].ran.state, "waiting")
        XCTAssertFalse(Proof.setWaiting(&p, true))
        XCTAssertTrue(Proof.setWaiting(&p, false))
        XCTAssertTrue(Proof.abandonRuns(&p))
        XCTAssertEqual(p.parts[0].ran.state, "error")
        XCTAssertEqual(p.parts[0].ran.note, Proof.restartedText)
        XCTAssertFalse(Proof.abandonRuns(&p))
    }

    func testScreenshotPartsNeedServeAndUrlAndAtMostFive() throws {
        let steps = #"[{"open": "/"}, {"expect": "h1", "text": "Hi"}]"#
        let parts = (0..<7).map { #"{"asked": "p\#($0)", "kind": "screenshot", "steps": \#(steps)}"# }.joined(separator: ",")
        var p = try parse(#"{"summary": "s", "parts": [\#(parts)]}"#)
        var q = p
        XCTAssertTrue(Proof.prepareShots(&q, Proof.Config()).isEmpty)
        XCTAssertTrue(q.parts.allSatisfy { $0.ran.state == "error" && $0.ran.note.contains("[proof] serve") })
        let shots = Proof.prepareShots(&p, Proof.Config(serve: "npm run dev", url: "http://127.0.0.1:4321"))
        XCTAssertEqual(shots.count, Proof.maxShotParts)
        XCTAssertEqual(p.site, "http://127.0.0.1:4321")
        XCTAssertEqual(p.parts.filter { $0.ran.state == "skipped" }.count, 2)
        Proof.refuseShots(&p, Proof.siteNotAllowedText)
        XCTAssertEqual(p.site, "")
        XCTAssertEqual(p.parts.filter { $0.ran.note == Proof.siteNotAllowedText }.count, Proof.maxShotParts)
    }

    func testScreenshotEvidenceFromCheckedSteps() throws {
        var p = try parse(#"""
        {"summary": "s", "parts": [
          {"asked": "checked", "kind": "screenshot", "steps": [{"open": "/"}, {"expect": "h1", "text": "Welcome"}]},
          {"asked": "shown", "kind": "screenshot", "steps": [{"open": "/"}, {"shot": "Home"}]}]}
        """#)
        _ = Proof.prepareShots(&p, Proof.Config(serve: "x", url: "http://127.0.0.1:1"))
        let shot = Proof.Shot(label: "Home", path: "/tmp/x.png", failure: false)
        Proof.applyShots(&p, [Proof.Ran(state: "passed", shots: [shot]), Proof.Ran(state: "passed", shots: [shot])])
        XCTAssertEqual(Proof.evidence(p.parts[0]), .verified)
        XCTAssertEqual(Proof.evidence(p.parts[1]), .observed)
        Proof.applyShots(&p, [])
        var failed = p
        failed.parts[0].ran = Proof.Ran(state: "failed", note: "expected h1 to show", failedStep: 1)
        XCTAssertEqual(Proof.evidence(failed.parts[0]), .failed)
    }

    // MARK: - Output

    func testCapOutputKeepsHeadAndTailWithinSixteenKB() {
        let head = Data(String(repeating: "h", count: 8 * 1024).utf8)
        let tail = Data(String(repeating: "t", count: 16 * 1024).utf8)
        let out = Proof.capOutput(head: head, tail: tail, dropped: 50_000)
        XCTAssertLessThanOrEqual(out.utf8.count, Proof.maxCommandOutput + 200)
        XCTAssertTrue(out.hasPrefix("hhhh"))
        XCTAssertTrue(out.hasSuffix("tttt"))
        XCTAssertTrue(Proof.outputCut(head: head, tail: tail, dropped: 50_000))
        XCTAssertEqual(Proof.keptOutput(head: head, tail: tail, dropped: 50_000).count, 2)
        let small = Proof.capOutput(head: Data("hi\n".utf8), tail: Data(), dropped: 0)
        XCTAssertEqual(small, "hi\n")
        XCTAssertFalse(Proof.outputCut(head: Data("hi\n".utf8), tail: Data(), dropped: 0))
    }

    func testExpectIsLookedForInHeadAndTailApartNeverAcrossTheCut() throws {
        var p = try parse(#"""
        {"summary": "s", "parts": [{"asked": "a", "kind": "command", "run": "make", "expect": {"contains": "headtail"}}]}
        """#)
        _ = Proof.prepareCommands(&p, Proof.Config())
        Proof.applyRan(&p, [Proof.Ran(state: "passed", exitCode: 0, output: "head[…]tail", cut: true, kept: ["xhead", "tailx"])])
        XCTAssertNotEqual(Proof.evidence(p.parts[0]), .verified, "never found across the cut")
        let assertion = Proof.assertions(p.parts[0]).first { $0.what.contains("headtail") }
        XCTAssertEqual(assertion?.state, "unknown")
    }

    // MARK: - The checklist

    func testAskedForAndCoverage() throws {
        let request = """
        Please:
        - Fix the RSS dates
        - Add a dark mode toggle
        """
        let (asked, from) = Proof.askedFor(request: request, part: "", soleWorker: true)
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(from, "request")
        var p = try parse(#"{"summary": "s", "parts": [{"asked": "Fix the RSS dates", "proof": "the test", "kind": "test"}]}"#)
        p.asked = asked
        p.askedFrom = from
        let list = ProofCard.askedList(p)
        XCTAssertEqual(list.map(\.state), ["weak", "missing"])
        let cover = ProofCard.coverage(p)
        XCTAssertTrue(cover.known)
        XCTAssertEqual(cover.missing, 1)
        let (none, noneFrom) = Proof.askedFor(request: "Just fix it", part: "", soleWorker: true)
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(noneFrom, "")
    }

    // MARK: - The card

    func testVerdicts() throws {
        var p = try parse(#"{"summary": "s", "parts": [{"asked": "a", "kind": "command", "run": "sh check.sh", "expect": {"contains": "ok"}}]}"#)
        _ = Proof.prepareCommands(&p, Proof.Config())
        Proof.applyRan(&p, [Proof.Ran(state: "passed", exitCode: 0, output: "ok\n")])
        let passed = ProofCard.Checks(state: "passed", passed: 3, total: 3)
        func verdict(_ c: ProofCard.Checks, risk: ProofCard.Risk = ProofCard.Risk(), cover: ProofCard.Coverage,
                     sent: Bool = true, _ q: Proof.Submission? = nil) -> ProofCard.Verdict {
            ProofCard.verdict(checks: c, risk: risk, tally: ProofCard.tally(q ?? p), coverage: cover, proofSent: sent)
        }
        let known = ProofCard.Coverage(known: true, asked: 1, missing: 0)
        let works = verdict(passed, cover: known)
        XCTAssertTrue(works.text.hasPrefix("Works. All 3 checks passed"), works.text)
        XCTAssertEqual(works.tone, "good")
        XCTAssertTrue(verdict(passed, cover: ProofCard.Coverage()).text.hasPrefix("Works as far as shown."))
        XCTAssertTrue(verdict(ProofCard.Checks(state: "failed", failed: 1, total: 3), cover: known).text
            .hasPrefix("Doesn't work. 1 of 3 checks failed"))
        XCTAssertTrue(verdict(ProofCard.Checks(state: "running"), cover: known).text.hasPrefix("Not checked yet."))
        let risky = verdict(passed, risk: ProofCard.Risk(count: 2, counts: true), cover: known)
        XCTAssertTrue(risky.text.hasPrefix("Needs a look."), risky.text)
        XCTAssertEqual(risky.tone, "bad")
        XCTAssertTrue(verdict(passed, cover: known, sent: false, Proof.Submission()).text.contains("no proof sent"))
        // Unknown coverage is said once, beside the verdict.
        let unknown = verdict(passed, cover: ProofCard.Coverage())
        XCTAssertFalse(unknown.text.lowercased().contains("coverage"), unknown.text)
        XCTAssertEqual(unknown.note, "Coverage unknown: the request has no single checklist.")
        XCTAssertEqual(works.note, "")
        for v in [works, risky] { XCTAssertFalse(v.text.contains("\u{2014}") || v.text.contains("\u{2013}")) }
    }

    /// What a lead reads of proof is "verified" only with a checklist, while
    /// the card without one still says "Works as far as shown.".
    func testProofResultsVerifiedOnlyWithAChecklist() throws {
        var p = try parse(#"""
        {"summary": "Fixed the feed", "parts": [
          {"asked": "dates in RFC 822", "kind": "command", "run": "./feed show 1",
           "expect": {"contains": ["Tue, 01 Dec 2026"]}},
          {"asked": "a --json flag", "kind": "command", "run": "./feed --json",
           "expect": {"exit": 0, "contains": ["{}"]}}]}
        """#)
        _ = Proof.prepareCommands(&p, Proof.Config())
        Proof.applyRan(&p, [Proof.Ran(state: "passed", exitCode: 0, output: "date: Tue, 01 Dec 2026 10:00:00 +0000"),
                            Proof.Ran(state: "passed", exitCode: 0, output: "{}")])
        XCTAssertEqual(p.parts.map(Proof.evidence), [.verified, .verified])
        func card() -> String {
            ProofCard.verdict(checks: ProofCard.Checks(state: "passed"), risk: ProofCard.Risk(),
                              tally: ProofCard.tally(p), coverage: ProofCard.coverage(p), proofSent: true).text
        }

        XCTAssertTrue(p.asked.isEmpty)
        var r = Proof.results(p)
        XCTAssertEqual(r["coverage"]?.stringValue, "unknown")
        XCTAssertEqual(r["outcome"]?.stringValue, "needs_a_look")
        XCTAssertEqual(r["counts"]?.objectValue?["verified"]?.doubleValue, 2)
        XCTAssertEqual(r["parts"]?.arrayValue?.map { $0.objectValue?["outcome"]?.stringValue }, ["verified", "verified"])
        XCTAssertEqual(card(), "Works as far as shown. Checks passed, no risky changes found, both parts verified.")

        p.asked = ["dates in RFC 822", "a --json flag"]
        p.askedFrom = "request"
        r = Proof.results(p)
        XCTAssertEqual(r["coverage"]?.stringValue, "known")
        XCTAssertEqual(r["outcome"]?.stringValue, "verified")
        XCTAssertEqual(r["counts"]?.objectValue?["missing"]?.doubleValue, 0)
        XCTAssertEqual(card(), "Works. Checks passed, no risky changes found, both parts verified.")
    }

    func testHeldExpectationsFoldOverTheOutput() throws {
        func item(_ expect: String, output: String) throws -> ProofCard.Item {
            var p = try parse(#"{"summary": "s", "parts": [{"asked": "a", "kind": "command", "run": "sh check.sh", "expect": \#(expect)}]}"#)
            _ = Proof.prepareCommands(&p, Proof.Config())
            Proof.applyRan(&p, [Proof.Ran(state: "passed", exitCode: 0, output: output)])
            return try XCTUnwrap(ProofCard.checklist(p).first)
        }
        let held = ProofCard.shownAssertions(try item(#"{"contains": ["ok"]}"#, output: "ok\n"))
        XCTAssertTrue(held.shown.isEmpty)
        XCTAssertEqual(held.folded, 2, "exit 0 and the text")

        let mixed = ProofCard.shownAssertions(try item(#"{"contains": ["ok", "missing"]}"#, output: "ok\n"))
        XCTAssertEqual(mixed.shown.map(\.state), ["failed"])
        XCTAssertEqual(mixed.folded, 2)

        // Held, but it proves nothing: still shown, with why.
        let echo = ProofCard.shownAssertions(try item(#"{"contains": ["check.sh"]}"#, output: "check.sh\n"))
        XCTAssertEqual(echo.shown.map(\.counts), [false])

        var unchecked = try item(#"{"contains": ["ok"]}"#, output: "ok\n")
        unchecked.assertions = ["unknown", "notRun", "pending"].map { Proof.Assertion(what: "x", state: $0) }
        XCTAssertEqual(ProofCard.shownAssertions(unchecked).shown.count, 3)

        // Nothing printed below them: all shown.
        let silent = ProofCard.shownAssertions(try item(#"{"exit": 0}"#, output: ""))
        XCTAssertEqual(silent.shown.map(\.state), ["held"])
        XCTAssertEqual(silent.folded, 0)
    }

    func testSiteHintWhenTheSiteCantStart() throws {
        let p = try parse(#"{"summary": "s", "parts": [{"asked": "a"}]}"#)
        let none = Proof.Config()
        for f in ["index.html", "a/b.css", "a.js", "a.ts", "a.jsx", "src/App.tsx", "a.vue", "a.svelte", "p/index.astro"] {
            XCTAssertNotNil(ProofCard.siteHint(changed: ["README.md", f], config: none, p), f)
        }
        XCTAssertNil(ProofCard.siteHint(changed: ["lib/feed.py", "README.md"], config: none, p))
        XCTAssertNil(ProofCard.siteHint(changed: [], config: none, p))
        let hint = try XCTUnwrap(ProofCard.siteHint(changed: ["a.css"], config: none, p))
        XCTAssertEqual(hint.title, "No screenshots: Cortland doesn't know how to start this site")
        for word in [".cortland/verify.toml", "[proof]", "serve", "url"] { XCTAssertTrue(hint.text.contains(word), word) }

        var config = Proof.Config()
        config.serve = "npm run dev"
        let urlOnly = try XCTUnwrap(ProofCard.siteHint(changed: ["a.css"], config: config, p))
        XCTAssertFalse(urlOnly.text.contains("serve to"), urlOnly.text)
        config.url = "http://localhost:3000"
        XCTAssertNil(ProofCard.siteHint(changed: ["a.css"], config: config, p), "set up")

        var shot = p
        shot.parts[0].ran.shots = [Proof.Shot(label: "Home", path: "/tmp/home.png")]
        XCTAssertNil(ProofCard.siteHint(changed: ["a.css"], config: none, shot), "it has screenshots")
    }

    func testEveryTextThatAsksForProofSaysWhatGoodProofIs() throws {
        let rules = ["Prove the outcome, not that you did the work: run what you changed and show what it does now.",
                     "If people use it in a browser, use screenshot steps with an expect.",
                     "If you changed a value, config or copy, show the new value and where it came from.",
                     "Every claim in the summary needs a part that supports it.",
                     "Searching the source (grep), git status or git diff --stat alone doesn't prove that anything works."]
        XCTAssertEqual(Proof.guidance, rules.joined(separator: " "))
        let t = task()
        XCTAssertTrue(TaskBoard.brief(task: t, worker: t.workers[0]).contains(Proof.guidance))
        let queued = task(queue: "q7")
        XCTAssertFalse(TaskBoard.brief(task: queued, worker: queued.workers[0]).contains(Proof.guidance),
                       "the queue takes no proof")
        XCTAssertTrue(Proof.askText.contains(Proof.guidance))
        XCTAssertTrue(Proof.askText.contains("only time"))
        // Typed into a terminal, which takes at most 1024 bytes of a line.
        for line in AgentMail.wrap(from: "", Proof.askText, attributes: [("kind", "proof")]).split(separator: "\n") {
            XCTAssertLessThan(line.utf8.count, 1024)
        }
        let skill = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".claude/skills/cortland-panes/SKILL.md")
        let text = try String(contentsOf: skill, encoding: .utf8).replacingOccurrences(of: "`", with: "")
        XCTAssertTrue(text.contains(ProofFolder.instruction.replacingOccurrences(of: "Pipe", with: "pipe")))
        // The skill lists the same rules as bullets.
        for rule in rules { XCTAssertTrue(text.contains("- " + rule), rule) }
    }

    func testChecklistItemsCarryWhatRan() throws {
        var p = try parse(#"""
        {"summary": "s", "parts": [{"asked": "builds", "kind": "command", "run": "make", "expect": {"exit": 0, "contains": "built"}},
                                   {"asked": "looks right", "proof": "I looked", "kind": "note"}]}
        """#)
        _ = Proof.prepareCommands(&p, Proof.Config())
        Proof.applyRan(&p, [Proof.Ran(state: "passed", exitCode: 0, output: "built\n")])
        let items = ProofCard.checklist(p)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].source, "cortland")
        XCTAssertEqual(items[0].run, "make")
        XCTAssertEqual(items[0].output, "built\n")
        XCTAssertEqual(items[1].source, "agent")
        XCTAssertEqual(items[1].evidence, .reported)
        XCTAssertEqual(ProofCard.unproven(p), 1)
    }

    func testRawFilesListTheProofAsSentThenOnlyPartsWithOutput() throws {
        // A path from the agent is never read: Cortland sets both.
        var p = try parse(#"""
        {"summary": "s", "sentFile": "/etc/hosts", "parts": [
            {"asked": "looks right", "proof": "I looked", "kind": "note"},
            {"asked": "builds", "kind": "command", "run": "make", "result": {"outputFile": "/etc/hosts"}},
            {"asked": "page", "kind": "screenshot", "steps": [{"open": "/"}]}]}
        """#)
        XCTAssertEqual(ProofCard.rawFiles(p), [])
        p.sentFile = "/files/proof.json"
        XCTAssertEqual(ProofCard.rawFiles(p), [.init(title: "The proof as sent", path: "/files/proof.json")])
        p.parts[1].ran.outputFile = "/files/command-1.txt"
        p.parts[2].ran.outputFile = "/files/page-errors-1.txt"
        XCTAssertEqual(ProofCard.rawFiles(Proof.stored(Proof.toJSON(p))), [
            .init(title: "The proof as sent", path: "/files/proof.json"),
            .init(title: "Part 2: full output", path: "/files/command-1.txt"),
            .init(title: "Part 3: page errors", path: "/files/page-errors-1.txt"),
        ])
    }

    func testSendBackTextListsWhatIsntVerifiedAndWhatWasLeftOut() throws {
        var p = try parse(#"{"summary": "s", "parts": [{"asked": "Fix the RSS dates", "proof": "", "kind": "note"}]}"#)
        p.asked = ["Fix the RSS dates", "Add a dark mode toggle"]
        let text = ProofCard.sendBackText(note: "The dates are still wrong", p)
        XCTAssertTrue(text.contains("The dates are still wrong"))
        XCTAssertTrue(text.contains("Not verified yet:"))
        XCTAssertTrue(text.contains("- Fix the RSS dates"))
        XCTAssertTrue(text.contains("Asked for, and no part shows it:"))
        XCTAssertTrue(text.contains("- Add a dark mode toggle"))
        XCTAssertTrue(text.contains("cortland-ctl proof"))
        XCTAssertTrue(text.contains(ProofFolder.instruction))
    }

    private func threeParts() throws -> Proof.Submission {
        var p = try parse(#"{"summary": "s", "parts": [{"asked": "Fix the RSS dates", "kind": "command", "run": "npm test", "expect": {"contains": "ok"}}, {"asked": "Add a toggle", "proof": "I looked", "kind": "note"}, {"asked": "Update the docs", "proof": "", "kind": "note"}]}"#)
        p.parts[0].ran = Proof.Ran(state: "passed", exitCode: 0, output: "ok")
        return p
    }

    private let sendBackEnd = "Fix it, then send proof again with cortland-ctl proof: give each command an \"expect\" and each screenshot part an \"expect\" step, so Cortland can check them. " + ProofFolder.instruction

    func testSendBackTextWithNoMarks() throws {
        XCTAssertEqual(ProofCard.sendBackText(note: " Dates are wrong ", try threeParts()), """
            Sent back from the proof card:
            Dates are wrong

            Not verified yet:
            - Add a toggle (the agent's word)
            - Update the docs

            \(sendBackEnd)
            """)
        XCTAssertEqual(ProofCard.feedback(note: " Dates are wrong ", try threeParts()), "Dates are wrong")
    }

    func testSendBackTextWithOnePartNotFine() throws {
        let marks = [0: ProofCard.PartMark(fine: false, note: " Off by\none ")]
        XCTAssertEqual(ProofCard.sendBackText(note: "", marks: marks, try threeParts()), """
            Sent back from the proof card:
            Marked not fine:
            - Part 1 (Fix the RSS dates): Off by one

            Not verified yet:
            - Add a toggle (the agent's word)
            - Update the docs

            \(sendBackEnd)
            """)
    }

    func testSendBackTextWithAMixOfMarksAndANote() throws {
        let marks = [0: ProofCard.PartMark(fine: false, note: "Off by one"), 1: .init(fine: true),
                     2: .init(fine: true, note: "Reads well")]
        let said = """
            Nearly there

            Marked not fine:
            - Part 1 (Fix the RSS dates): Off by one

            Marked fine:
            - Part 2 (Add a toggle)
            - Part 3 (Update the docs): Reads well
            """
        // Parts marked fine aren't asked for again as not verified.
        XCTAssertEqual(ProofCard.sendBackText(note: "Nearly there", marks: marks, try threeParts()),
                       "Sent back from the proof card:\n\(said)\n\n\(sendBackEnd)")
        XCTAssertEqual(ProofCard.feedback(note: "Nearly there", marks: marks, try threeParts()), said, "what a task's log gets")
    }

    func testBriefAndNudgeNameTheProofFolder() {
        XCTAssertTrue(ProofFolder.instruction.contains("$CORTLAND_PROOF_DIR"))
        let t = task()
        XCTAssertTrue(TaskBoard.brief(task: t, worker: t.workers[0]).contains(ProofFolder.instruction))
        XCTAssertTrue(Proof.askText.contains(ProofFolder.instruction))
    }

    func testMergeWay() {
        XCTAssertEqual(ProofCard.mergeWay(worker: true, linkedWorktree: true, branch: "fix"), .worktree)
        XCTAssertEqual(ProofCard.mergeWay(worker: true, linkedWorktree: false, branch: ""), .accept)
        XCTAssertEqual(ProofCard.mergeWay(worker: false, linkedWorktree: false, branch: ""), .none)
        XCTAssertEqual(ProofCard.mergeWay(worker: false, linkedWorktree: true, branch: ""), .none, "a detached worktree")
        XCTAssertTrue(ProofCard.mergeHint(.worktree, worker: "t1.1", branch: "fix").contains("accepts t1.1"))
    }

    // MARK: - [proof] in verify.toml

    func testProofConfigFromVerifyToml() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("proof-config-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".cortland"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        [verify]
        commands = ["true"]

        [proof]
        always = ["lib/**"]
        never = ["docs/**"]
        command_timeout = 30
        max_commands = 2
        serve = "python3 -m http.server 8765"
        url = "http://127.0.0.1:8765"
        serve_timeout = 20
        """.write(to: dir.appendingPathComponent(".cortland/verify.toml"), atomically: true, encoding: .utf8)
        let c = Verify.proofConfig(dir.path)
        XCTAssertEqual(c.always, ["lib/**"])
        XCTAssertEqual(c.never, ["docs/**"])
        XCTAssertEqual(c.commandTimeout, 30)
        XCTAssertEqual(c.maxCommands, 2)
        XCTAssertEqual(c.serve, "python3 -m http.server 8765")
        XCTAssertEqual(c.url, "http://127.0.0.1:8765")
        XCTAssertEqual(c.serveTimeout, 20)
        XCTAssertEqual(Verify.proofConfig(""), Proof.Config())
    }

    // MARK: - The task's worker

    private func task(request: String = "Fix the dates", queue: String = "") -> TaskBoard.Task {
        var t = TaskBoard.Task(id: "t1abc", title: "Dates", request: request, leadPane: UUID(), file: "/tmp/t1abc.md",
                               created: Date())
        t.workers = [TaskBoard.Worker(id: "t1abc.1", paneID: UUID(), role: "impl", part: "Fix the dates", doneWhen: "",
                                      command: "claude", status: "reported")]
        t.queueItem = queue
        return t
    }

    func testWorkerProofSurvivesTheTaskFile() throws {
        var t = task()
        t.workers[0].proof = Proof.toJSON(try parse(#"{"summary": "kept", "parts": [{"asked": "a"}]}"#))
        t.workers[0].proofAsked = true
        t.workers[0].changed = ["src/App.tsx"]
        t.queueItem = "q7"
        let data = try XCTUnwrap(TaskBoard.encodeJSON(t))
        let back = try XCTUnwrap(TaskBoard.decodeJSON(data))
        XCTAssertEqual(Proof.stored(back.workers[0].proof).summary, "kept")
        XCTAssertTrue(back.workers[0].proofAsked)
        XCTAssertEqual(back.workers[0].changed, ["src/App.tsx"])
        XCTAssertEqual(back.queueItem, "q7")
        // A file from before proof: no proof, nothing known about what changed.
        var plain = task()
        plain.workers[0].changed = nil
        let old = try XCTUnwrap(TaskBoard.decodeJSON(try XCTUnwrap(TaskBoard.encodeJSON(plain))))
        XCTAssertTrue(old.workers[0].proof.isEmpty)
        XCTAssertNil(old.workers[0].changed)
        XCTAssertEqual(old.queueItem, "")
    }

    func testSendBackAndFeedbackSetProofAside() throws {
        var w = task().workers[0]
        w.proof = Proof.toJSON(try parse(#"{"summary": "s", "parts": [{"asked": "a"}]}"#))
        var aside = w
        XCTAssertTrue(TaskBoard.feedbackSetsProofAside(&aside))
        XCTAssertTrue(aside.proof.isEmpty)
        var accepted = w
        accepted.status = "accepted"
        XCTAssertFalse(TaskBoard.feedbackSetsProofAside(&accepted), "feedback to an accepted worker keeps its proof")
        XCTAssertTrue(TaskBoard.sendBack(&accepted))
        XCTAssertEqual(accepted.status, "working")
        XCTAssertTrue(accepted.proof.isEmpty)
        var none = task().workers[0]
        XCTAssertFalse(TaskBoard.sendBack(&none))
        XCTAssertEqual(none.status, "working")
    }

    func testBriefAsksForProofExceptOnTheQueue() {
        let t = task()
        XCTAssertTrue(TaskBoard.brief(task: t, worker: t.workers[0]).contains("cortland-ctl proof"))
        let q = task(queue: "q1")
        XCTAssertFalse(TaskBoard.brief(task: q, worker: q.workers[0]).contains("cortland-ctl proof"))
        XCTAssertTrue(TaskBoard.isQueueTask(q))
        XCTAssertFalse(TaskBoard.isQueueTask(t))
    }

    // MARK: - The inbox

    func testInboxRowForAWorker() throws {
        var t = task()
        // Still at work, or what it changed not looked at yet: nothing.
        t.workers[0].status = "working"
        t.workers[0].changed = ["lib/feed.py"]
        XCTAssertNil(ProofInbox.row(task: t, worker: t.workers[0], paneProof: nil, paneDone: true, turnFiles: [], root: "",
                                    risky: false, checksText: "", config: Proof.Config()))
        t.workers[0].status = "reported"
        t.workers[0].changed = nil
        XCTAssertNil(ProofInbox.row(task: t, worker: t.workers[0], paneProof: nil, paneDone: true, turnFiles: [], root: "",
                                    risky: false, checksText: "", config: Proof.Config()))
        // Nothing changed and no proof: nothing.
        t.workers[0].changed = []
        XCTAssertNil(ProofInbox.row(task: t, worker: t.workers[0], paneProof: nil, paneDone: true, turnFiles: [], root: "",
                                    risky: false, checksText: "", config: Proof.Config()))
        // An ordinary change: one line, from the report.
        t.workers[0].changed = ["lib/feed.py"]
        t.log = [TaskBoard.Entry(at: Date(), from: t.workers[0].label, to: "lead", kind: "report", text: "Fixed RSS dates\nDetails")]
        let line = try XCTUnwrap(ProofInbox.row(task: t, worker: t.workers[0], paneProof: nil, paneDone: true, turnFiles: [],
                                                root: "", risky: false, checksText: "checks passed", config: Proof.Config()))
        XCTAssertEqual(line.level, .line)
        XCTAssertEqual(line.line, "Fixed RSS dates · checks passed")
        // Interface files: a card, even with no proof sent.
        t.workers[0].changed = ["src/App.tsx"]
        let card = try XCTUnwrap(ProofInbox.row(task: t, worker: t.workers[0], paneProof: nil, paneDone: true, turnFiles: [],
                                                root: "", risky: false, checksText: "", config: Proof.Config()))
        XCTAssertEqual(card.level, .card)
        XCTAssertEqual(card.title, Proof.cardTitle(proofSent: false))
        // The queue's workers: never.
        let q = { () -> TaskBoard.Task in var q = t; q.queueItem = "q1"; return q }()
        XCTAssertNil(ProofInbox.row(task: q, worker: q.workers[0], paneProof: nil, paneDone: true, turnFiles: [], root: "",
                                    risky: true, checksText: "", config: Proof.Config()))
    }

    func testInboxRowCarriesTheRequestsChecklist() throws {
        var t = task(request: "Please:\n- Fix the RSS dates\n- Add a dark mode toggle")
        t.workers = [t.workers[0]]
        t.workers[0].changed = ["lib/feed.py"]
        t.workers[0].proof = Proof.toJSON(try parse(#"{"summary": "s", "parts": [{"asked": "Fix the RSS dates"}]}"#))
        let row = try XCTUnwrap(ProofInbox.row(task: t, worker: t.workers[0], paneProof: nil, paneDone: true, turnFiles: [],
                                               root: "", risky: false, checksText: "", config: Proof.Config()))
        XCTAssertEqual(row.proof.asked.count, 2)
        XCTAssertEqual(row.proof.askedFrom, "request")
    }

    func testInboxRowForAPaneOnNoTask() throws {
        let proof = Proof.toJSON(try parse(#"{"summary": "Restyled the header", "parts": [{"asked": "a"}]}"#))
        XCTAssertNil(ProofInbox.row(task: nil, worker: nil, paneProof: proof, paneDone: false, turnFiles: ["src/a.css"],
                                    root: "", risky: false, checksText: "", config: Proof.Config()),
                     "only once its turn is over")
        XCTAssertNil(ProofInbox.row(task: nil, worker: nil, paneProof: nil, paneDone: true, turnFiles: ["src/a.css"],
                                    root: "", risky: false, checksText: "", config: Proof.Config()),
                     "a pane that sent nothing has no proof row")
        let row = try XCTUnwrap(ProofInbox.row(task: nil, worker: nil, paneProof: proof, paneDone: true,
                                               turnFiles: ["src/a.css"], root: "/r", risky: false, checksText: "",
                                               config: Proof.Config()))
        XCTAssertEqual(row.level, .card)
        XCTAssertEqual(row.title, "Proof ready")
        XCTAssertEqual(row.root, "/r")
        XCTAssertTrue(row.text.contains("Restyled the header"))
        let wanted = Proof.toJSON(try parse(#"{"summary": "Fixed RSS dates", "parts": [{"asked": "a"}], "want": "card"}"#))
        let wantedRow = try XCTUnwrap(ProofInbox.row(task: nil, worker: nil, paneProof: wanted, paneDone: true,
                                                     turnFiles: ["lib/feed.py"], root: "/r", risky: false,
                                                     checksText: "", config: Proof.Config()))
        XCTAssertEqual(wantedRow.level, .card)
        XCTAssertEqual(wantedRow.title, "Proof ready")
    }

    // MARK: - Steps and CDP messages

    func testSiteURLStaysOnTheSite() throws {
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:4321"))
        XCTAssertEqual(ProofSite.siteURL(base: base, path: "/settings?x=1")?.absoluteString, "http://127.0.0.1:4321/settings?x=1")
        XCTAssertEqual(ProofSite.siteURL(base: base, path: "")?.absoluteString, "http://127.0.0.1:4321/")
        XCTAssertNil(ProofSite.siteURL(base: base, path: "http://evil.example/"))
        XCTAssertNil(ProofSite.siteURL(base: base, path: "//evil.example/x"))
    }

    func testCDPMessagesAreNulTerminatedJSON() throws {
        let data = ProofSite.encodeMessage(id: 7, method: "Page.navigate", params: ["url": .string("http://x/")], session: "S1")
        XCTAssertEqual(data.last, 0)
        var buffer = data + Data(#"{"id":7,"result":{"frameId":"F"}}"#.utf8) + Data([0]) + Data(#"{"id":8"#.utf8)
        let messages = ProofSite.takeMessages(&buffer)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["method"]?.stringValue, "Page.navigate")
        XCTAssertEqual(messages[0]["sessionId"]?.stringValue, "S1")
        XCTAssertEqual(messages[1]["result"]?.objectValue?["frameId"]?.stringValue, "F")
        XCTAssertEqual(String(decoding: buffer, as: UTF8.self), #"{"id":8"#, "a partial message waits for the rest")
    }

    func testScriptsCarryTheirSelectorAsJSON() {
        let find = ProofSite.findScript(#"text="Save" </script>"#, mode: 2)
        XCTAssertTrue(find.contains(#""text=\"Save\" <\/script>""#) || find.contains(#"text=\"Save\""#), find.suffix(120).description)
        XCTAssertTrue(find.hasSuffix(", 2)"))
        let check = ProofSite.checkScript(Proof.Step(action: "expect", value: "#name", field: "Ada"))
        XCTAssertTrue(check.contains(#""value":"Ada""#))
        XCTAssertTrue(check.contains(#""gone":false"#))
    }

    func testFindBrowserHonorsTheEnvironment() throws {
        XCTAssertEqual(ProofSite.findBrowser(env: ["CORTLAND_PROOF_BROWSER": "none"]), "")
        XCTAssertEqual(ProofSite.findBrowser(env: ["CORTLAND_PROOF_BROWSER": "/bin/sh"]), "/bin/sh")
        XCTAssertEqual(ProofSite.findBrowser(env: ["CORTLAND_PROOF_BROWSER": "/nope/chrome"]), "")
        XCTAssertEqual(ProofSite.findBrowser(env: ["CORTLAND_PROOF_BROWSER": "sh", "PATH": "/usr/bin:/bin"]), "/bin/sh")
        let apps = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("apps-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: apps) }
        let brave = apps.appendingPathComponent("Brave Browser.app/Contents/MacOS/Brave Browser")
        try FileManager.default.createDirectory(at: brave.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: brave, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brave.path)
        XCTAssertEqual(ProofSite.findBrowser(env: ["PATH": "/nonexistent"], applications: [apps.path]), brave.path)
        XCTAssertEqual(ProofSite.findBrowser(env: ["PATH": "/nonexistent"], applications: ["/nonexistent"]), "")
    }
}
