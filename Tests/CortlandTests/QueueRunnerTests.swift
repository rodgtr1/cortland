import CortlandCore
import Foundation
import XCTest

/// The queue runner's pure parts (mac-parity.md section 7, phase 2), as
/// Linux's queue.cpp has them: picking, branches, worker argv, timeouts,
/// idle clocks, resume argv, the runner's state, and a queue task's lead.
final class QueueRunnerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("queue-runner-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func item(_ id: String, _ state: QueueState = .ready, order: Int? = nil, after: [String] = []) -> QueueItem {
        var it = QueueItem(id: id)
        it.title = "Item \(id)"
        it.state = state
        it.order = order
        it.after = after
        return it
    }

    // MARK: - Evidence

    private func write(_ path: String, _ text: String = "x") throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func testEvidenceListsEveryFileSortedWithItsKindAndSize() throws {
        let q = dir.path
        let folder = Queue.evidenceDir(q, "qaaaa")
        try write(folder + "/b.png")
        try write(folder + "/a.log", "hello")
        try write(folder + "/sub/c.MP4")
        try write(folder + "/sub/deeper/d.Json")
        try write(folder + "/e.bin")
        let files = Queue.evidence(q, "qaaaa")
        XCTAssertEqual(files.map(\.name), ["a.log", "b.png", "e.bin", "sub/c.MP4", "sub/deeper/d.Json"])
        XCTAssertEqual(files.map(\.path), files.map { folder + "/" + $0.name })
        XCTAssertEqual(files.map(\.kind), ["text", "image", "file", "video", "text"])
        XCTAssertEqual(files.first?.size, 5)
        XCTAssertEqual(files.first?.json, .object(["path": .string(folder + "/a.log"), "name": .string("a.log"),
                                                   "kind": .string("text"), "size": .number(5)]))
    }

    func testEvidenceKindsByExtension() {
        for e in ["png", "jpg", "JPEG", "gif", "webp"] { XCTAssertEqual(Queue.evidenceKind("x.\(e)"), "image", e) }
        for e in ["mp4", "webm", "mkv", "MOV", "avi"] { XCTAssertEqual(Queue.evidenceKind("x.\(e)"), "video", e) }
        for e in ["txt", "md", "log", "json", "jsonl", "csv", "diff", "patch", "yaml", "yml", "toml", "xml", "SVG", "html", "HTM"] {
            XCTAssertEqual(Queue.evidenceKind("x.\(e)"), "text", e)
        }
        for n in ["x.pdf", "x", "x.tar.gz", ".png.bak"] { XCTAssertEqual(Queue.evidenceKind(n), "file", n) }
    }

    func test_evidenceMime_neverActive() {
        for (name, mime) in [
            ("a.png", "image/png"), ("a.JPG", "image/jpeg"), ("a.jpeg", "image/jpeg"), ("a.gif", "image/gif"), ("a.webp", "image/webp"),
            ("a.svg", "text/plain"), ("a.html", "text/plain"), ("a.HTM", "text/plain"), ("a.xml", "text/plain"), ("a.md", "text/plain"),
            ("a.jsonl", "text/plain"), ("a.webm", ""), ("a.bin", ""), ("a", ""),
        ] { XCTAssertEqual(Queue.evidenceMime(name), mime, name) }
    }

    /// Opened step by step, so a link put in place of the file, a folder on
    /// the way or the evidence folder itself after it was listed isn't followed.
    func test_evidenceReadFollowsNoLink() throws {
        let q = dir.path, folder = Queue.evidenceDir(q, "qaaaa"), outside = q + "/out", fm = FileManager.default
        try write(folder + "/a.txt", "a")
        try write(folder + "/more/b.txt", "b")
        try write(outside + "/b.txt", "secret")
        func read(_ name: String, _ id: String = "qaaaa") -> String {
            switch Queue.readEvidence(q, id, name) {
            case .success(let data): return String(decoding: data, as: UTF8.self)
            case .failure(let e): return "no: " + e.message
            }
        }
        let link = "no: it's gone, a link or behind one, or can't be opened"
        XCTAssertEqual(read("a.txt"), "a")
        XCTAssertEqual(read("more/b.txt"), "b")
        for bad in ["", ".", "..", "../qaaaa/a.txt", "more/../a.txt", "more//b.txt", "./a.txt", folder + "/a.txt", outside + "/b.txt",
                    "a.txt\0.png"] {
            XCTAssertEqual(read(bad), "no: not a name in the evidence folder", bad)
        }
        XCTAssertEqual(read("more"), "no: not a regular file")
        XCTAssertEqual(read("gone.txt"), link)
        XCTAssertEqual(read("b.txt", "../out"), "no: not an item id")

        // Swapped for links after a listing.
        XCTAssertEqual(Queue.evidence(q, "qaaaa").count, 2)
        try fm.removeItem(atPath: folder + "/a.txt")
        try fm.createSymbolicLink(atPath: folder + "/a.txt", withDestinationPath: outside + "/b.txt")
        XCTAssertEqual(read("a.txt"), link)
        try fm.removeItem(atPath: folder + "/more")
        try fm.createSymbolicLink(atPath: folder + "/more", withDestinationPath: outside)
        XCTAssertEqual(read("more/b.txt"), link)
        // A pipe: refused, without waiting for a writer.
        XCTAssertEqual(mkfifo(folder + "/pipe.txt", 0o600), 0)
        XCTAssertEqual(read("pipe.txt"), "no: not a regular file")
        try write(folder + "/over.txt", String(repeating: "x", count: Queue.maxEvidenceBytes + 1))
        XCTAssertEqual(read("over.txt"), "no: it's over 8 MiB, the most that can be read here")
        try fm.removeItem(atPath: folder)
        try fm.createSymbolicLink(atPath: folder, withDestinationPath: outside)
        XCTAssertEqual(read("b.txt"), "no: no evidence folder")
    }

    /// Only a video, by name and content, is given to be opened in another app.
    func testEvidenceVideoChecksAtOpen() throws {
        let q = dir.path, folder = Queue.evidenceDir(q, "qaaaa"), outside = q + "/out", fm = FileManager.default
        // A WebM (EBML header, doctype webm) and an MP4 (an ftyp box).
        let webm = Data([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01]) + Data("webm".utf8) + Data(count: 64)
        let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypmp42".utf8) + Data(count: 4) + Data("mp42isom".utf8) + Data(count: 64)
        func write(_ path: String, _ data: Data) throws {
            try self.write(path)
            try data.write(to: URL(fileURLWithPath: path))
        }
        func video(_ name: String, _ id: String = "qaaaa") -> String {
            switch Queue.evidenceVideo(q, id, name) {
            case .success(let path): return path
            case .failure(let e): return "no: " + e.message
            }
        }
        try write(folder + "/run.webm", webm)
        try write(folder + "/more/clip.mp4", mp4)
        XCTAssertEqual(video("run.webm"), folder + "/run.webm")
        XCTAssertEqual(video("more/clip.mp4"), folder + "/more/clip.mp4")

        // The other headers, under any video's name, and a video past readEvidence's limit.
        for type in ["moov", "mdat", "wide", "free", "skip"] {
            try write(folder + "/\(type).mov", Data([0, 0, 0, 8]) + Data(type.utf8))
            XCTAssertEqual(video("\(type).mov"), folder + "/\(type).mov")
        }
        try write(folder + "/avi.mp4", Data("RIFF".utf8) + Data([1, 2, 3, 4]) + Data("AVI LIST".utf8))
        XCTAssertEqual(video("avi.mp4"), folder + "/avi.mp4")
        try write(folder + "/long.mp4", mp4 + Data(count: Queue.maxEvidenceBytes))
        XCTAssertEqual(video("long.mp4"), folder + "/long.mp4")

        // Named a video, not one by its content; and the other way round.
        try write(folder + "/demo.mp4", Data("#!/bin/sh\necho hi\n".utf8))
        try write(folder + "/page.mp4", Data("<!DOCTYPE html><html><body>x</body></html>\n".utf8))
        try write(folder + "/empty.mp4", Data())
        try write(folder + "/sound.avi", Data("RIFF".utf8) + Data(count: 4) + Data("WAVEfmt ".utf8))
        for n in ["demo.mp4", "page.mp4", "empty.mp4", "sound.avi"] { XCTAssertEqual(video(n), "no: its content isn't a video", n) }
        try write(folder + "/run.command", mp4)
        XCTAssertEqual(video("run.command"), "no: not a video's name")

        // Out of the folder, by a link or by its name.
        let link = "no: it's gone, a link or behind one, or can't be opened"
        try write(outside + "/out.webm", webm)
        try fm.createSymbolicLink(atPath: folder + "/link.webm", withDestinationPath: outside + "/out.webm")
        try fm.createSymbolicLink(atPath: folder + "/up", withDestinationPath: outside)
        XCTAssertEqual(video("link.webm"), link)
        XCTAssertEqual(video("up/out.webm"), link)
        for bad in ["../../out/out.webm", "more/../run.webm", folder + "/run.webm", outside + "/out.webm"] {
            XCTAssertEqual(video(bad), "no: not a name in the evidence folder", bad)
        }
        // Deleted since it was listed.
        try fm.removeItem(atPath: folder + "/run.webm")
        XCTAssertEqual(video("run.webm"), link)
        // Another item's id, a bad one, and an evidence folder that is itself a link.
        try write(Queue.evidenceDir(q, "qbbbb") + "/other.txt", Data())
        XCTAssertEqual(video("more/clip.mp4", "qbbbb"), link)
        XCTAssertEqual(video("more/clip.mp4", "../reports/qaaaa"), "no: not an item id")
        try fm.createSymbolicLink(atPath: Queue.evidenceDir(q, "qcccc"), withDestinationPath: folder)
        XCTAssertEqual(video("more/clip.mp4", "qcccc"), "no: no evidence folder")
    }

    func testEvidenceStopsAt200AndTheCountDoesNot() throws {
        let q = dir.path
        let folder = Queue.evidenceDir(q, "qaaaa")
        for i in 0..<205 { try write(folder + String(format: "/f%03d.txt", i)) }
        let files = Queue.evidence(q, "qaaaa")
        XCTAssertEqual(files.count, 200)
        XCTAssertEqual(files.last?.name, "f199.txt")
        XCTAssertEqual(Queue.evidenceFiles(q, "qaaaa").count, 205)
    }

    func testEvidenceSkipsLinksAndALinkedFolderListsNothing() throws {
        let q = dir.path
        let outside = dir.appendingPathComponent("outside").path
        try write(outside + "/secret.txt")
        let folder = Queue.evidenceDir(q, "qaaaa")
        try write(folder + "/real.txt")
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: folder + "/link.txt", withDestinationPath: outside + "/secret.txt")
        try fm.createSymbolicLink(atPath: folder + "/linkdir", withDestinationPath: outside)
        XCTAssertEqual(Queue.evidence(q, "qaaaa").map(\.name), ["real.txt"])
        // A folder that is itself a link: nothing.
        try fm.createDirectory(atPath: q + "/reports", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: Queue.evidenceDir(q, "qbbbb"), withDestinationPath: outside)
        XCTAssertEqual(Queue.evidence(q, "qbbbb"), [])
        XCTAssertEqual(Queue.evidenceFiles(q, "qbbbb").count, 0)
    }

    func testEvidenceIsEmptyForAMissingFolderOrABadId() throws {
        let q = dir.path
        XCTAssertEqual(Queue.evidence(q, "qcccc"), [])
        try write(q + "/reports/x/a.txt")
        XCTAssertEqual(Queue.evidence(q, "x"), [], "not an item id")
        XCTAssertEqual(Queue.evidence(q, "../reports/x"), [])
        try write(q + "/reports/qdddd", "a file, not a folder")
        XCTAssertEqual(Queue.evidence(q, "qdddd"), [])
    }

    // MARK: - Picking

    func testPickNextTakesTheFirstReadyItemInPanelOrderFromTheDefaultBranch() {
        let items = [item("qaaaa", order: 2), item("qbbbb", order: 1), item("qcccc", .draft, order: 0)]
        let pick = Queue.pickNext(items, maxRunning: 2, isMerged: nil, defaultBranch: "main", tip: { $0 == "main" ? "abc" : "" })
        XCTAssertEqual(pick.id, "qbbbb")
        XCTAssertEqual(pick.base.kind, .defaultBranch)
        XCTAssertEqual(pick.base.branch, "main")
        XCTAssertEqual(pick.base.commit, "abc")
    }

    func testPickNextStartsNothingPastMaxRunning() {
        let items = [item("qaaaa", .running), item("qbbbb", .blocked), item("qcccc")]
        let full = Queue.pickNext(items, maxRunning: 2, isMerged: nil, defaultBranch: "main", tip: { _ in "abc" })
        XCTAssertEqual(full.id, "")
        XCTAssertEqual(full.waiting["qcccc"], "no free slot (2 running of 2)")
        let room = Queue.pickNext(items, maxRunning: 3, isMerged: nil, defaultBranch: "main", tip: { _ in "abc" })
        XCTAssertEqual(room.id, "qcccc")
        XCTAssertEqual(Queue.slotsHeld(items), 2)
    }

    func testAnItemAfterAnUnfinishedOneWaitsAndThePickMovesOn() {
        let items = [item("qaaaa", .running, order: 0), item("qbbbb", order: 1, after: ["qaaaa"]), item("qcccc", order: 2)]
        let pick = Queue.pickNext(items, maxRunning: 4, isMerged: nil, defaultBranch: "main", tip: { _ in "abc" })
        XCTAssertEqual(pick.id, "qcccc")
        XCTAssertNotNil(pick.waiting["qbbbb"])
    }

    // MARK: - Branches and the worker

    func testBranchIsQueueIdSlugAndCountsUpWhenTaken() {
        var it = item("q7k2m")
        it.title = "Sort results by updated_at!"
        XCTAssertEqual(Queue.slug(it.title), "sort-results-by-updated-at")
        XCTAssertEqual(Queue.slug("!!!"), "item")
        XCTAssertEqual(Queue.branchFor(it), "queue/q7k2m-sort-results-by-updated-at")
        let taken: Set = ["queue/q7k2m-sort-results-by-updated-at", "queue/q7k2m-sort-results-by-updated-at-2"]
        XCTAssertEqual(Queue.branchFor(it, taken: { taken.contains($0) }), "queue/q7k2m-sort-results-by-updated-at-3")
        XCTAssertEqual(Queue.slug(String(repeating: "abc ", count: 30)), "abc-abc-abc-abc-abc-abc-abc-abc-abc-abc-a", "stops at 40 characters, as Linux does")
    }

    func testWorkerArgvIsTheItemsWorkerElseTheDefaultSplitAsQtDoes() {
        var it = item("qaaaa")
        XCTAssertEqual(Queue.workerArgv(it, fallback: "claude --model opus"), ["claude", "--model", "opus"])
        it.worker = "codex --full-auto"
        XCTAssertEqual(Queue.workerArgv(it, fallback: "claude"), ["codex", "--full-auto"])
        XCTAssertEqual(Queue.splitCommand(#"a "b c" d"#), ["a", "b c", "d"])
        XCTAssertEqual(Queue.splitCommand(#"a "x"""y""#), ["a", #"x"y"#])
        XCTAssertEqual(Queue.workerArgv(item("qbbbb"), fallback: "   "), [])
    }

    func testTheTaskRequestCarriesTheGoalAndWhatItBuildsOn() {
        var it = item("qbbbb", after: ["qaaaa"])
        it.body = "Make the list sort."
        let dep = QueueHandoff(id: "qaaaa", title: "First", branch: "queue/qaaaa-first", file: "/q/qaaaa.md", report: "did it")
        let request = Queue.taskRequest(it, deps: [dep])
        XCTAssertTrue(request.contains("Make the list sort."), request)
        XCTAssertTrue(request.contains("qaaaa"), request)
        XCTAssertTrue(request.contains("queue/qaaaa-first"), request)
        XCTAssertFalse(Queue.workerPart(it, evidence: "/q/reports/qbbbb").isEmpty)
        XCTAssertFalse(Queue.workerDoneWhen(it).isEmpty)
    }

    func testTheWorkersBriefHasWhatTheSkillUsedToTellIt() {
        let part = Queue.workerPart(item("qbbbb"), evidence: "/q/reports/qbbbb")
        for s in ["If the sandbox denies something you need", "don't work around it: ask with cortland-ctl ask \"sandbox denied: ",
                  "a correction from the person overruling the lead replaces the lead's answer. If you're ",
                  "told to stop because your base changed, stop and commit nothing more",
                  "--distinct \"<why, naming each item>\"", "--uncertain \"<what you saw>\"",
                  "fixed on the default branch but not here, report that it needs bringing in"] {
            XCTAssertTrue(part.contains(s), "\(s) in \(part)")
        }
    }

    // MARK: - Timeouts count running time only

    func testTimeoutCountsOnlyTheRunsRunningTime() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var it = item("qaaaa")
        it.started = "2027-01-15T08:00:00Z"
        Queue.apply(&it, .start, now: start)
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 3599, defaultTimeout: "1h"), "")
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 3600, defaultTimeout: "1h"),
                       "timed out after 1h: the worker was stopped")
        // 30 minutes running, then an hour blocked: still 30 minutes in.
        Queue.apply(&it, .ask, reason: "a question", now: start + 1800)
        Queue.apply(&it, .answer, now: start + 5400)
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 5400 + 1799, defaultTimeout: "1h"), "")
        XCTAssertFalse(Queue.timeoutReason(it, now: start + 5400 + 1800, defaultTimeout: "1h").isEmpty)
        // The item's own timeout wins; off is off.
        it.timeout = "3h"
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 5400 + 1800, defaultTimeout: "1h"), "")
        it.timeout = ""
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 99_999, defaultTimeout: "0"), "")
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 99_999, defaultTimeout: "off"), "")
    }

    func testAWaitForHeavyChecksIsNotRunningTime() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var it = item("qaaaa")
        Queue.apply(&it, .start, now: start)
        // 10 minutes of work, then two hours in line for checks: 10 minutes in, still running.
        Queue.skipCheckWait(&it, from: start + 600, to: start + 600 + 7200)
        XCTAssertEqual(it.state, .running)
        XCTAssertEqual(Queue.runSeconds(it, now: start + 7800), 600)
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 7800, defaultTimeout: "1h"), "")
        // What it does from there (its checks running included) counts up to the hour.
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 7800 + 2999, defaultTimeout: "1h"), "")
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 7800 + 3000, defaultTimeout: "1h"),
                       "timed out after 1h: the worker was stopped")

        // Blocked for part of a wait: only what's in the current stretch is left out, once.
        Queue.apply(&it, .ask, reason: "a question", now: start + 7800)
        XCTAssertEqual(it.ranSecs, 600)
        Queue.skipCheckWait(&it, from: start + 7800, to: start + 8000)
        XCTAssertEqual(it.ranSecs, 600)
        Queue.apply(&it, .answer, now: start + 9000)
        Queue.skipCheckWait(&it, from: start + 7800, to: start + 9500)
        XCTAssertEqual(Queue.runSeconds(it, now: start + 9500), 600)
        XCTAssertEqual(Queue.runSeconds(it, now: start + 9600), 700)
        // A wait that ended before this stretch changes nothing.
        let since = it.runningSince
        Queue.skipCheckWait(&it, from: start + 100, to: start + 200)
        XCTAssertEqual(it.runningSince, since)
    }

    // MARK: - budget_usd

    func testBudgets() {
        var it = item("qaaaa", .running)
        XCTAssertNil(Queue.budgetUsd(it))
        for (text, usd) in [("10", 10), ("7.50", 7.5), ("$7.50", 7.5), (" $ 7.50 ", 7.5)] {
            it.budgetUsd = text
            XCTAssertEqual(Queue.budgetUsd(it), usd, text)
        }
        for bad in ["", " ", "$", "0", "$0.00", "-1", "$-1", "ten", "10 dollars", "nan", "inf", "0x10"] {
            it.budgetUsd = bad
            XCTAssertNil(Queue.budgetUsd(it), bad)
        }
    }

    func testBudgetStopsOnlyWhenReached() {
        var it = item("qaaaa", .running)
        XCTAssertEqual(Queue.overBudgetReason(it, costUsd: 1000), "", "no budget")
        it.budgetUsd = "10"
        XCTAssertEqual(Queue.overBudgetReason(it, costUsd: 9.99), "")
        XCTAssertEqual(Queue.overBudgetReason(it, costUsd: 10), "over budget: $10.00 of $10.00: the worker was stopped")
        XCTAssertEqual(Queue.overBudgetReason(it, costUsd: 10.42), "over budget: $10.42 of $10.00: the worker was stopped")
        // Blocked counts too; no other state does.
        for state in QueueState.allCases where state != .running {
            it.state = state
            XCTAssertEqual(Queue.overBudgetReason(it, costUsd: 10.42).isEmpty, state != .blocked, state.rawValue)
        }
    }

    func testAnAutomaticResumeRestartsTheClock() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var it = item("qaaaa")
        Queue.apply(&it, .start, now: start)
        it.timedOut = "1h"
        Queue.restartRun(&it, now: start + 7200)
        XCTAssertEqual(it.ranSecs, 0)
        XCTAssertEqual(it.timedOut, "")
        XCTAssertEqual(Queue.timeoutReason(it, now: start + 7200 + 3599, defaultTimeout: "1h"), "")
    }

    // MARK: - Idle: one nudge, then blocked

    func testIdleClockNudgesOnceThenBlocks() {
        var clock = QueueIdleClock()
        XCTAssertEqual(clock.due(10_000, limitSecs: 60), .nothing, "no turn ended yet")
        clock.turnEnded(1_000)
        XCTAssertEqual(clock.due(60_999, limitSecs: 60), .nothing)
        XCTAssertEqual(clock.due(61_000, limitSecs: 60), .nudge)
        clock.nudgedAt(61_000)
        XCTAssertEqual(clock.due(120_000, limitSecs: 60), .nothing)
        XCTAssertEqual(clock.due(121_000, limitSecs: 60), .block)
        // Working again stops the clock, but the nudge stays spent.
        clock.clear()
        XCTAssertEqual(clock.due(999_000, limitSecs: 60), .nothing)
        clock.turnEnded(1_000_000)
        XCTAssertEqual(clock.due(1_060_000, limitSecs: 60), .block)
        XCTAssertEqual(clock.due(1_060_000, limitSecs: 0), .nothing, "idle_timeout off")
    }

    func testIdleTimeoutSpans() {
        XCTAssertEqual(Queue.idleTimeoutSeconds("15m"), 900)
        XCTAssertEqual(Queue.idleTimeoutSeconds("90s"), 90)
        XCTAssertEqual(Queue.idleTimeoutSeconds("off"), 0)
        XCTAssertEqual(Queue.idleTimeoutSeconds("0"), 0)
        XCTAssertEqual(Queue.idleTimeoutSeconds("nonsense"), 900)
        XCTAssertEqual(Queue.idleBlockedReason("ab12"), "\(Queue.idleReason) in pane ab12")
        XCTAssertFalse(Queue.idleNudgeText(900).isEmpty)
    }

    func testAUsageLimitLineIsFound() {
        XCTAssertFalse(Queue.rateLimitLine("…\nClaude usage limit reached. Your limit will reset at 5pm.\n").isEmpty)
        XCTAssertEqual(Queue.rateLimitLine("all tests passed\n"), "")
        for denial in ["touch: /etc/x: Operation not permitted", "sandbox-exec: execvp() of 'x' failed",
                       "Sandbox: git(812) deny(1) file-write-create /etc/x", "Error: EACCES, open '/x'"] {
            XCTAssertEqual(Queue.sandboxDenialLine("one\n\(denial)\n\n> \n"), denial)
        }
        XCTAssertEqual(Queue.sandboxDenialLine("touch: /x: Operation not permi\ntted"), "touch: /x: Operation not permitted")
        XCTAssertEqual(Queue.sandboxDenialLine("all tests passed\n"), "")
        for nested in ["sandbox-exec: sandbox_apply: Operation not permitted\n\n> \n",
                       "sandbox-exec: sandbox_apply: Operation not permi\ntted\n",
                       "sandbox-exec: sandbox_apply: Operation not permitted\ntouch: /x: Operation not permitted\n"] {
            XCTAssertEqual(Queue.sandboxDenialLine(nested), Queue.nestedSandboxReason)
        }
        func found(_ reads: [String]) -> Bool {
            var scan = Queue.NestedSandboxScan()
            for read in reads { scan.read(Array(read.utf8)[...]) }
            return scan.found
        }
        let denial = "sandbox-exec: sandbox_apply: Operation not permitted\n"
        XCTAssertTrue(found([denial, "more"]))
        for cut in 1..<denial.count {
            XCTAssertTrue(found(["x\n" + denial.prefix(cut), String(denial.dropFirst(cut)), "more"]), "cut at \(cut)")
        }
        XCTAssertTrue(found(denial.map(String.init)), "a byte at a time")
        XCTAssertFalse(found(["touch: /x: Operation not permitted\n", "sandbox_apply: ", "x", "Operation not permitted"]))
    }

    func testANotLoggedInLineIsFound() {
        let box = "\n\n\u{256D}\u{2500}\u{2500}\u{256E}\n\u{2502} > \u{2502}\n\u{2570}\u{2500}\u{2500}\u{256F}\n  ? for shortcuts\n"
        for screen in ["> Do it\n  \u{23BF}  Not logged in \u{00B7} Please run /login",
                       "\u{23FA} Not logged in \u{00B7} Run /login",
                       "  \u{23BF}  Not logged in", "Please run /login", "Not logged in.",
                       "  \u{23BF}  Not\n     logged\n     in", "Please run\n/login", "Please run /lo\ngin",
                       "Please run /login \u{00B7} API Error: 401 authentication_error",
                       // Narrow rows: wrapped at a word, and through one.
                       "  \u{23BF}  Not logged\n     in \u{00B7} Please\n     run /login",
                       "  \u{23BF}  Not log\nged in \u{00B7} Plea\nse run /lo\ngin",
                       "\u{25A0} Your access token could not be refreshed. Please log out and sign in again.",
                       "  \u{23BF}  Login expired \u{00B7} Please run /login", "Login expired \u{00B7} Run /login to sign in again",
                       "Login reached its time limit \u{00B7} Please run /login", "OAuth token revoked \u{00B7} Please run /login",
                       "Session expired. Please run /login to sign in again.",
                       "Your session has expired. Please run /login to sign in again.",
                       "  \u{23BF}  Login exp\nired \u{00B7} Plea\nse run /login to\n sign in again",
                       "\u{25A0} Not logged in. Run `codex login` or set CODEX_API_KEY.",
                       "\u{25A0} Your authentication session could not be refreshed automatically. Please log out and sign in again.",
                       "not signed in; run 'agy login' to sign in",
                       "Error: authentication required. Run 'agy' to log in, then retry."] {
            XCTAssertFalse(Queue.loginLine(screen + box).isEmpty, screen)
        }
        XCTAssertEqual(Queue.loginLine("> Do it\n  Not logged in\n\u{256D}\u{2500}\u{256E}\n"), "Not logged in \u{256D}\u{2500}\u{256E}")
        XCTAssertEqual(Queue.loginLine("> Do it\n  Not logged in \u{00B7} Please\n  run /login\n\n> \n"),
                       "Not logged in \u{00B7} Please run /login")
        for screen in ["all tests passed", "I added a check for \"Not logged in \u{00B7} Please run /login\".",
                       "  42 +    print(\"Not logged in \u{00B7} Please run /login\")",
                       "+ Not logged in \u{00B7} Please run /login", "Not logged in to the registry, so I skipped the push.",
                       "I handle \"Login expired \u{00B7} Please run /login\" now.",
                       "+ Session expired. Please run /login to sign in again.", "Session expired. I signed in to the site again.",
                       "Login expired after an hour in the test, as it should.",
                       "Not logged in\nto the registry, so I skipped the push.", "Please run /login\nbefore you push."] {
            XCTAssertEqual(Queue.loginLine(screen + box), "", screen)
        }
        var it = QueueItem(id: "q1")
        it.state = .blocked
        for reason in [Queue.loginBlockedReason("ab12", claude: true), Queue.loginBlockedReason("ab12", claude: false),
                       Queue.loginStartReason] {
            it.reason = reason
            XCTAssertEqual(Queue.blockedKind(it), "login", reason)
        }
        XCTAssertEqual(Queue.loginBlockedReason("448", claude: true),
                       "Not logged in in pane 448: run /login there, then send it a message")
        it.reason = "Not logged in to the registry: which token should I use?"
        XCTAssertEqual(Queue.blockedKind(it), "question")
    }

    func testWhatLogsInASandboxedClaude() throws {
        let home = NSTemporaryDirectory() + "cortland-login-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        func has(_ env: [String] = []) -> Bool { Queue.sandboxedClaudeHasLogin(home: home, environment: env) }
        func write(_ text: String, _ file: String) throws {
            try text.write(toFile: home + "/.claude/" + file, atomically: true, encoding: .utf8)
        }
        XCTAssertFalse(has(), "no file")
        try write(#"{"mcpOAuth": {}}"#, ".credentials.json")
        XCTAssertFalse(has(), "a file with no Claude login")
        XCTAssertFalse(has(["ANTHROPIC_API_KEY=", "PATH=/usr/bin"]))
        XCTAssertFalse(has(["CLAUDE_CODE_USE_BEDROCK=1", "CLAUDE_CODE_USE_VERTEX=0"]), "a switch is no credential")
        for other in [#"{"mcpOAuth": {"claudeAiOauth": {}}}"#, #"{"note": "claudeAiOauth"}"#,
                      #"["claudeAiOauth"]"#, #"{"note": "a \" quote: {", "x": 1}"#] {
            try write(other, ".credentials.json")
            XCTAssertFalse(has(), other)
        }
        try write(#"{"note": "a \" quote: {", "claudeAiOauth" : {}}"#, ".credentials.json")
        XCTAssertTrue(has())
        try write("{}", ".credentials.json")
        for empty in [#"{"apiKeyHelper": ""}"#, #"{"env": {"ANTHROPIC_API_KEY": ""}}"#,
                      #"{"env": {"CLAUDE_CODE_USE_VERTEX": "0"}}"#, #"{"env": {"CLAUDE_CODE_USE_BEDROCK": "1"}}"#] {
            try write(empty, "settings.json")
            XCTAssertFalse(has(), empty)
        }
        XCTAssertTrue(has(["ANTHROPIC_API_KEY=test"]))
        try write(#"{"claudeAiOauth": {}}"#, ".credentials.json")
        XCTAssertTrue(has())
        XCTAssertFalse(has(["CLAUDE_CONFIG_DIR=\(home)/other"]), "it looks where Claude would")
        try write("{}", ".credentials.json")
        try write(#"{"apiKeyHelper": "print-key"}"#, "settings.json")
        XCTAssertTrue(has())
        try write(#"{"env": {"ANTHROPIC_API_KEY": "test"}}"#, "settings.json")
        XCTAssertTrue(has())
    }

    func testAnAPIErrorLineIsFound() {
        let screen = "  Messages in <cortland from=\"…\"> come from the lead\n\n"
            + "\u{2237} API Error: Can't reach the API server \u{2014} check your internet or DNS \n  (ENOTFOUND)\n"
            + "                                        ✔ Update installed\n❯ Send a message to try again\n"
        XCTAssertEqual(Queue.apiErrorLine(screen),
                       "API Error: Can't reach the API server \u{2014} check your internet or DNS (ENOTFOUND)")
        XCTAssertEqual(Queue.apiErrorLine("all tests passed\nthe API error handling looks right\n"), "")
        XCTAssertEqual(Queue.apiErrorLine("// API Error handling\nfunc retry() {}\n"), "", "a heading, not Claude's error")
        var it = QueueItem(id: "q1")
        it.state = .blocked
        it.reason = "\(Queue.apiErrorReason) ab12: API Error: 500"
        XCTAssertEqual(Queue.blockedKind(it), "api_error")
        it.reason = "API error handling: should retry be on?"
        XCTAssertEqual(Queue.blockedKind(it), "question", "a worker's own question")
    }

    // MARK: - auto_resume: in the worker's own conversation

    func testLaunchConversationOfEachAgent() {
        XCTAssertEqual(Queue.launchConversation(["claude", "--resume", "abc-123"]), "claude:abc-123")
        XCTAssertEqual(Queue.launchConversation(["/usr/local/bin/claude", "--session-id=abc-123"]), "claude:abc-123")
        XCTAssertEqual(Queue.launchConversation(["claude", "--resume", "abc", "--fork-session"]), "")
        XCTAssertEqual(Queue.launchConversation(["codex", "resume", "0199-aa"]), "codex:0199-aa")
        XCTAssertEqual(Queue.launchConversation(["agy", "--conversation", "c1"]), "agy:c1")
        XCTAssertEqual(Queue.launchConversation(["claude", "do the thing"]), "")
        XCTAssertEqual(Queue.launchConversation(["bash"]), "")
    }

    func testResumeArgvKeepsTheWorkersFlagsAndNamesTheConversation() {
        XCTAssertEqual(Queue.resumeArgv(["claude", "--model", "opus", "--resume", "old"], conversation: "claude:new",
                                        prompt: "go on"),
                       ["claude", "--model", "opus", "--resume", "new", "go on"])
        XCTAssertEqual(Queue.resumeArgv(["codex", "-m", "x"], conversation: "codex:c1", prompt: "go on"),
                       ["codex", "-m", "x", "resume", "c1", "go on"])
        XCTAssertEqual(Queue.resumeArgv(["agy", "--conversation=old"], conversation: "agy:c2", prompt: ""),
                       ["agy", "--conversation", "c2"])
        XCTAssertEqual(Queue.resumeArgv(["codex"], conversation: "claude:c3", prompt: "p"), ["claude", "--resume", "c3", "p"])
        XCTAssertEqual(Queue.resumeArgv(["claude"], conversation: "", prompt: "p"), [])
        XCTAssertEqual(Queue.resumeArgv(["claude"], conversation: "vim:x", prompt: "p"), [])
    }

    func testResumeIsForReviewOrBlockedWithItsWorktree() {
        var it = item("qaaaa", .running)
        it.workerConversation = "claude:abc"
        it.worktree = "/w"
        it.task = "tabcd"
        it.workerId = "tabcd.1"
        it.branch = "queue/qaaaa-item-qaaaa"
        XCTAssertFalse(Queue.resumeBlocker(it, worktreeExists: true).isEmpty)
        it.state = .review
        XCTAssertEqual(Queue.resumeBlocker(it, worktreeExists: true), "")
        XCTAssertFalse(Queue.resumeBlocker(it, worktreeExists: false).isEmpty)
        it.workerConversation = ""
        XCTAssertFalse(Queue.resumeBlocker(it, worktreeExists: true).isEmpty)
        XCTAssertEqual(Queue.goneReason("gone", autoResumes: 0), "gone")
        XCTAssertEqual(Queue.goneReason("gone", autoResumes: 2), "gone; resumed 2 times already")
    }

    // MARK: - The runner's state

    func testRunnerJsonAndTheRunnerStore() throws {
        let qdir = dir.appendingPathComponent("queue").path
        XCTAssertEqual(Queue.loadRunner(qdir), QueueRunnerState())
        XCTAssertNoThrow(try Queue.saveRunner(qdir, QueueRunnerState(on: true, paused: "")).get())
        XCTAssertEqual(Queue.loadRunner(qdir), QueueRunnerState(on: true))
        XCTAssertNoThrow(try Queue.saveRunner(qdir, QueueRunnerState(on: false, paused: "limit")).get())
        XCTAssertEqual(Queue.loadRunner(qdir), QueueRunnerState(on: false, paused: "limit"))

        let store = QueueRunnerStore(path: dir.appendingPathComponent("queue-runners.json").path)
        XCTAssertFalse(store.isStarted(root: "/r/one", daemon: "/s/a"))
        XCTAssertNoThrow(try store.setStarted(root: "/r/one", daemon: "/s/a", on: true).get())
        XCTAssertNoThrow(try store.setStarted(root: "/r/two", daemon: "/s/b", on: true).get())
        XCTAssertTrue(store.isStarted(root: "/r/one", daemon: "/s/a"))
        XCTAssertFalse(store.isStarted(root: "/r/one", daemon: "/s/b"), "another cortlandd's runner")
        XCTAssertEqual(store.roots(daemon: "/s/b"), ["/r/two"])
        XCTAssertNoThrow(try store.setStarted(root: "/r/one", daemon: "/s/a", on: false).get())
        XCTAssertEqual(store.roots(daemon: "/s/a"), [])
        let mode = try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    // MARK: - A queue task's lead is the queue

    func testAQueueTasksLeadRoundTripsAsQueueRoot() throws {
        let file = URL(fileURLWithPath: (dir.path as NSString).resolvingSymlinksInPath).appendingPathComponent("tabcd.md")
        var task = TaskBoard.Task(id: "tabcd", title: "Queue qaaaa: x", request: "do x", leadPane: TaskBoard.queueLead,
                                  file: file.path, created: Date())
        task.queueItem = "qaaaa"
        task.queueRoot = "/Users/me/repo"
        XCTAssertEqual(task.leadName, "queue:/Users/me/repo")
        let text = TaskBoard.render(task)
        XCTAssertTrue(text.contains("queue:/Users/me/repo"), text)
        try text.write(to: file, atomically: true, encoding: .utf8)
        let back = try XCTUnwrap(TaskBoard.loadFullTask(fromFile: file.path, expectedID: "tabcd"))
        XCTAssertEqual(back.queueRoot, "/Users/me/repo")
        XCTAssertEqual(back.leadPane, TaskBoard.queueLead)
        XCTAssertEqual(back.queueItem, "qaaaa")

        let pane = UUID()
        let plain = TaskBoard.Task(id: "tfghj", title: "t", request: "r", leadPane: pane, file: "", created: Date())
        XCTAssertEqual(plain.leadName, pane.uuidString.lowercased())
    }
}
