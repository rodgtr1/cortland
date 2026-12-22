import AppKit
import CortlandDaemonProtocol
import XCTest
@testable import Cortland
@testable import CortlandCore

/// A PR whose checks failed, or that GitHub cancelled or never started: what its recorded
/// answers come to, the next step, and the card. Re-run CI itself is in
/// QueuePublishDaemonTests.
@MainActor
final class QueueRerunTests: XCTestCase {
    // What GitHub answered on 2026-12-21 for a job it had no Mac for.
    nonisolated static func job(labels: String = #"["macos-26"]"#, steps: String = "[]") -> String {
        #"{"id":42,"status":"completed","conclusion":"cancelled","steps":\#(steps),"labels":\#(labels),"runner_id":0,"runner_name":""}"#
    }
    nonisolated static let notAcquired = #"""
    [{"path":".github","annotation_level":"failure","title":"",
      "message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]
    """#
    nonisolated static let cancelledByHand = #"""
    [{"path":".github","annotation_level":"failure","title":"","message":"The run was canceled by @someone."}]
    """#

    private func reason(_ job: String, _ notes: String) -> QueueStopReason {
        Queue.stopReason(job: Data(job.utf8), annotations: Data(notes.utf8))
    }

    private func check(_ name: String, _ conclusion: String, id: Int, started: String = "2026-12-21T10:00:00Z") -> JSONValue {
        .object(["__typename": .string("CheckRun"), "name": .string(name), "workflowName": .string("CI"),
                 "status": .string(conclusion.isEmpty ? "QUEUED" : "COMPLETED"), "conclusion": .string(conclusion),
                 "startedAt": .string(started), "detailsUrl": .string(url(id))])
    }

    private func url(_ id: Int) -> String { "https://github.com/o/r/actions/runs/7/job/\(id)" }

    private func pr(_ rollup: [JSONValue], _ reasons: [Int: QueueStopReason] = [:]) -> QueueRemotePr {
        var p = QueueRemotePr()
        p.ok = true
        p.state = "OPEN"
        (p.checkList, p.checks) = Queue.prChecksFrom(rollup)
        p.checkList = Queue.withStopReasons(p.checkList, Dictionary(uniqueKeysWithValues: reasons.map { (url($0), $1) }))
        return p
    }

    private func view(_ p: QueueRemotePr) -> [String: JSONValue] {
        ["unit": .string("sabcd"), "kind": .string("stack"), "title": .string("Parser"), "status": .string("published"),
         "reason": .string("PR #7 has everything accepted"), "next_action": .string("none"), "outstanding": .array([]),
         "accepted": .object(["item": .string("q1"), "branch": .string("queue/q1"), "commit": .string("fffffff1")]),
         "base": .object(["branch": .string("main"), "onto": .string("main")]),
         "pr": .object(["url": .string("https://github.com/o/r/pull/7"), "number": .number(7), "branch": .string("queue/q1"),
                        "state": .string("OPEN"), "base": .string("main"), "head": .string("fffffff1"),
                        "ci": .object(["state": .string(p.checks), "checks": .array(p.checkList)])])]
    }

    private func next(_ p: QueueRemotePr, gh: Bool = true) -> [String: String] {
        let n = QueueNext.nextStep(view(p), gh: gh)
        return Dictionary(uniqueKeysWithValues: ["headline", "note", "action", "label", "problem"].map { ($0, n[$0]?.stringValue ?? "") })
    }

    private let neverStarted = "Your tests never started. Nothing is wrong with the code."

    // MARK: - The reason

    func testNoRunnerNamesTheSystemFromTheJobsLabels() {
        for (labels, system) in [(#"["macos-26"]"#, "macOS"), (#"["ubuntu-latest"]"#, "Linux"), (#"["windows-2025"]"#, "Windows"),
                                 (#"["self-hosted","Linux","ARM64"]"#, "Linux"), (#"["big-box"]"#, ""), ("[]", ""),
                                 (#"["macos-26","ubuntu-latest"]"#, "")] {
            let r = reason(Self.job(labels: labels), Self.notAcquired)
            XCTAssertEqual(r, QueueStopReason(noRunner: true, system: system), labels)
            let n = next(pr([check("test", "CANCELLED", id: 42)], [42: r]))
            XCTAssertEqual(n["headline"], "GitHub couldn't find a \(system.isEmpty ? "" : system + " ")runner")
            XCTAssertEqual(n["note"], neverStarted)
            XCTAssertEqual(n["action"], "rerun_ci")
            XCTAssertEqual(n["label"], "Re-run CI")
        }
    }

    func testAnyOtherReasonOrNoneToReadSaysOnlyThatItWasCancelled() {
        let ran = #"[{"name":"Set up job","status":"completed","conclusion":"success","number":1}]"#
        for (job, notes) in [(Self.job(), Self.cancelledByHand), (Self.job(), "[]"), (Self.job(), "Not Found"), ("", Self.notAcquired),
                             (Self.job(steps: ran), Self.notAcquired), (#"{"message":"Not Found"}"#, Self.notAcquired)] {
            let r = reason(job, notes)
            XCTAssertEqual(r, QueueStopReason(), notes)
            for conclusion in ["CANCELLED", "STARTUP_FAILURE"] {
                let n = next(pr([check("test", conclusion, id: 42)], [42: r]))
                XCTAssertEqual(n["headline"], "CI was cancelled · test")
                XCTAssertEqual(n["note"], "")
                XCTAssertEqual(n["action"], "rerun_ci")
            }
        }
        XCTAssertEqual(next(pr([check("a", "CANCELLED", id: 1), check("b", "CANCELLED", id: 2)]))["headline"], "CI was cancelled · a +1")
    }

    func testACancelledJobBesideOneWithNoRunnerIsntCalledNeverStarted() {
        let p = pr([check("mac", "CANCELLED", id: 1), check("linux", "CANCELLED", id: 2)],
                   [1: QueueStopReason(noRunner: true, system: "macOS"), 2: QueueStopReason()])
        XCTAssertEqual(next(p)["headline"], "GitHub couldn't find a macOS runner")
        XCTAssertEqual(next(p)["note"], "Also cancelled: linux")
    }

    func testAFailedCheckWinsOverACancelledOne() {
        let p = pr([check("mac", "CANCELLED", id: 1), check("lint", "FAILURE", id: 2)],
                   [1: QueueStopReason(noRunner: true, system: "macOS")])
        XCTAssertEqual(next(p)["headline"], "CI failed · lint")
        XCTAssertEqual(next(p)["action"], "start_fix")
        XCTAssertEqual(p.checkList.first?.objectValue?["name"]?.stringValue, "lint")
        for conclusion in ["TIMED_OUT", "ACTION_REQUIRED"] {
            XCTAssertEqual(next(pr([check("mac", conclusion, id: 1)]))["action"], "start_fix", conclusion)
        }
    }

    // MARK: - Re-run

    func testACheckThatWasReRunCountsAsItIsNow() {
        let old = check("test", "CANCELLED", id: 42)
        XCTAssertEqual(next(pr([old, check("test", "SUCCESS", id: 43, started: "2026-12-21T11:00:00Z")]))["headline"],
                       "All checks passed · Ready to merge")
        // Queued again: it has no start yet, in either order.
        for started in ["", "0001-01-01T00:00:00Z"] {
            let queued = check("test", "", id: 43, started: started)
            XCTAssertEqual(next(pr([old, queued]))["headline"], "CI running")
            XCTAssertEqual(next(pr([queued, old]))["headline"], "CI running")
        }
    }

    func testAReRunJobWaitsAndARefusedOneSaysWhy() {
        let p = pr([check("test", "CANCELLED", id: 42), check("lint", "SUCCESS", id: 1)], [42: QueueStopReason(noRunner: true, system: "macOS")])
        XCTAssertEqual(next(Queue.withReruns(p, [url(42): QueueRerun(at: 1)]))["headline"], "CI running")
        let refused = Queue.withReruns(p, [url(42): QueueRerun(at: 1, error: "This workflow run cannot be retried")])
        XCTAssertEqual(next(refused)["headline"], "GitHub couldn't find a macOS runner")
        XCTAssertEqual(next(refused)["problem"], "Re-run CI failed: This workflow run cannot be retried")
        // The job it was re-run as, cancelled too: said afresh.
        let again = pr([check("test", "CANCELLED", id: 43)])
        XCTAssertEqual(Queue.withReruns(again, [url(42): QueueRerun(at: 1)]), again)
    }

    func testAFailedCheckOffersTheFixThenAReRun() {
        let failed = pr([check("test", "FAILURE", id: 42)])
        func also(_ p: QueueRemotePr, gh: Bool = true) -> [String: JSONValue]? {
            QueueNext.nextStep(view(p), gh: gh)["also"]?.objectValue
        }
        XCTAssertEqual(next(failed)["action"], "start_fix")
        XCTAssertEqual(also(failed), ["action": .string("rerun_ci"), "label": .string("Re-run CI"), "enabled": .bool(true)])
        XCTAssertEqual(also(failed, gh: false)?["enabled"], .bool(false))
        XCTAssertTrue(QueueNext.integrationText(view(failed))
            .contains("Next:      Fix with an agent or Re-run CI, from its card in the Queue panel"))
        XCTAssertNil(also(pr([check("test", "CANCELLED", id: 42)])), "a stopped check has only Re-run CI")

        let waiting = Queue.withReruns(failed, [url(42): QueueRerun(at: 1)])
        XCTAssertEqual(next(waiting)["headline"], "CI running")
        XCTAssertNil(also(waiting))
        let refused = Queue.withReruns(failed, [url(42): QueueRerun(at: 1, error: "This workflow run cannot be retried")])
        XCTAssertEqual(refused.checkList.first?.objectValue?["rerun_error"], .string("This workflow run cannot be retried"))
        XCTAssertEqual(next(refused)["headline"], "CI failed · test")
        XCTAssertEqual(also(refused)?["problem"], .string("Re-run CI failed: This workflow run cannot be retried"))
        XCTAssertTrue(QueueNext.integrationText(view(refused)).contains("Re-run CI failed: This workflow run cannot be retried"))
        // A check that passed keeps its result.
        let passed = pr([check("test", "SUCCESS", id: 42)])
        XCTAssertEqual(Queue.withReruns(passed, [url(42): QueueRerun(at: 1)]), passed)
    }

    func testRefusalIsGitHubsMessage() {
        for text in ["failed to rerun: run 7 cannot be rerun; This workflow run cannot be retried\n",
                     "failed to rerun: HTTP 403: This workflow run cannot be retried (https://api.github.com/repos/o/r/actions/runs/7)\n",
                     "This workflow run cannot be retried"] {
            XCTAssertEqual(Queue.rerunRefusal(text), "This workflow run cannot be retried")
        }
        XCTAssertEqual(Queue.rerunRefusal(""), "gh failed")
    }

    func testCortlandCtlSaysWhatTheCardSays() {
        let p = Queue.withReruns(pr([check("test", "CANCELLED", id: 42)], [42: QueueStopReason(noRunner: true, system: "macOS")]),
                                 [url(42): QueueRerun(at: 1, error: "This workflow run cannot be retried")])
        let text = QueueNext.integrationText(view(p))
        XCTAssertTrue(text.hasPrefix("Parser (stack sabcd): GitHub couldn't find a macOS runner\n"), text)
        for line in [neverStarted, "Re-run CI failed: This workflow run cannot be retried", "- test: no macOS runner found",
                     "Next:      Re-run CI, from its card in the Queue panel"] {
            XCTAssertTrue(text.contains(line), text)
        }
    }

    // MARK: - The card

    /// The card in the sidebar and the full tab, at two text sizes: what it
    /// says, whole, and its button's request. At 13 each is saved as a PNG in
    /// the temporary folder.
    func testTheCardSaysWhatHappenedAndOffersReRunCI() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-rerun")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { setSize(13) }
        let mac = pr([check("test", "CANCELLED", id: 42)], [42: QueueStopReason(noRunner: true, system: "macOS")])
        let states: [(String, QueueRemotePr, [String])] = [
            ("no-macos-runner", mac, ["GitHub couldn't find a macOS runner", neverStarted]),
            ("rerun-refused", Queue.withReruns(mac, [url(42): QueueRerun(at: 1, error: "This workflow run cannot be retried")]),
             ["GitHub couldn't find a macOS runner", neverStarted, "Re-run CI failed: This workflow run cannot be retried"]),
            ("cancelled", pr([check("test", "CANCELLED", id: 42)]), ["CI was cancelled · test"]),
        ]
        for size in [13, 24] as [Double] {
            setSize(size)
            for (name, p, says) in states {
                for wide in [false, true] {
                    var asked: [[String: Any]] = []
                    let vc = try panel(view(p), wide: wide) { asked.append($0) }
                    let labels = SidebarPanelFixtures.all(vc.view, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }
                    for text in says { XCTAssertEqual(labels.filter { $0.stringValue == text }.count, 1, "\(name): \(text)") }
                    XCTAssertFalse(labels.contains { $0.stringValue.contains("CI failed ·") })
                    for l in labels {
                        let needs = l.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: l.bounds.width, height: 10_000)).height ?? 0
                        XCTAssertGreaterThanOrEqual(l.frame.height + 1, needs, "\(size): \(l.stringValue)")
                    }
                    let buttons = SidebarPanelFixtures.all(vc.view, NSButton.self)
                    XCTAssertFalse(buttons.contains { $0.title == "Fix with an agent" })
                    let rerun = try XCTUnwrap(buttons.first { $0.title == "Re-run CI" })
                    if size == 13 { try save(vc.view, to: folder.appendingPathComponent("\(name)-\(wide ? "tab" : "sidebar").png")) }
                    XCTAssertFalse(asked.contains { $0["action"] as? String == "queue_rerun_ci" }, "only when it's clicked")
                    rerun.performClick(nil)
                    XCTAssertEqual(asked.filter { $0["action"] as? String == "queue_rerun_ci" } as NSArray,
                                   [["action": "queue_rerun_ci", "id": "sabcd", "cwd": "/r/repo"]] as NSArray)
                }
            }
        }
    }

    /// A failed check's card, saved the same way: the fix first, then Re-run CI, and why GitHub refused.
    func testAFailedChecksCardOffersTheFixThenReRunCI() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-rerun")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { setSize(13) }
        setSize(13)
        let failed = pr([check("test", "FAILURE", id: 42)])
        let refused = Queue.withReruns(failed, [url(42): QueueRerun(at: 1, error: "This workflow run cannot be retried")])
        for (name, p) in [("failed", failed), ("failed-rerun-refused", refused)] {
            for wide in [false, true] {
                var asked: [[String: Any]] = []
                let vc = try panel(view(p), wide: wide) { asked.append($0) }
                let buttons = SidebarPanelFixtures.all(vc.view, NSButton.self)
                let titles = buttons.map(\.title)
                let fix = try XCTUnwrap(titles.firstIndex(of: "Fix with an agent"))
                XCTAssertEqual(titles[fix + 1], "Re-run CI", "\(titles)")
                let says = SidebarPanelFixtures.all(vc.view, NSTextField.self).map(\.stringValue)
                XCTAssertEqual(says.contains("Re-run CI failed: This workflow run cannot be retried"), name != "failed", "\(says)")
                try save(vc.view, to: folder.appendingPathComponent("\(name)-\(wide ? "tab" : "sidebar").png"))
                buttons[fix + 1].performClick(nil)
                XCTAssertEqual(asked.filter { $0["action"] as? String == "queue_rerun_ci" } as NSArray,
                               [["action": "queue_rerun_ci", "id": "sabcd", "cwd": "/r/repo"]] as NSArray)
                XCTAssertFalse(asked.contains { $0["action"] as? String == "queue_start_fix" })
            }
        }
    }

    /// Update branch is beside the card's other action only when GitHub says the PR is behind, and gone
    /// without gh. Saved the same way, with GitHub's refusal and while it's under way.
    func testUpdateBranchIsOfferedOnlyWhenThePrIsBehind() throws {
        func behind(_ p: QueueRemotePr, state: String = "BEHIND", _ more: [String: JSONValue] = [:]) -> [String: JSONValue] {
            var v = view(p)
            var o = v["pr"]?.objectValue ?? [:]
            o["merge_state"] = .string(state)
            for (k, x) in more { o[k] = x }
            v["pr"] = .object(o)
            return v
        }
        let passed = pr([check("test", "SUCCESS", id: 42)]), failed = pr([check("test", "FAILURE", id: 42)])
        for state in ["CLEAN", "BLOCKED", "DIRTY", "UNSTABLE", "UNKNOWN", ""] {
            XCTAssertNil(QueueNext.nextStep(behind(passed, state: state))["update"], state)
        }
        XCTAssertNil(QueueNext.nextStep(behind(passed), gh: false)["update"])
        XCTAssertEqual(QueueNext.nextStep(behind(passed))["update"]?.objectValue?["enabled"], .bool(true))
        var fixing = behind(failed)
        fixing["fix_pane"] = .string("p")
        XCTAssertNil(QueueNext.nextStep(fixing)["update"], "an agent's fix is under way")
        XCTAssertEqual(Queue.updateRefusal("gh: merge conflict between base and head (HTTP 422)\n"), "merge conflict between base and head")

        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-rerun")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { setSize(13) }
        setSize(13)
        let problem = "Update branch failed: merge conflict between base and head"
        let cards: [(String, [String: JSONValue], [String])] = [
            ("behind-ci-passed", behind(passed), ["View PR", "Update branch"]),
            ("behind-ci-failed", behind(failed), ["Fix with an agent", "Re-run CI", "Update branch", "View PR"]),
            ("behind-refused", behind(passed, ["update_error": .string("merge conflict between base and head")]), ["View PR", "Update branch"]),
            ("behind-updating", behind(passed, ["updating": .bool(true)]), ["View PR", "Updating branch\u{2026}"]),
            ("not-behind", behind(passed, state: "CLEAN"), ["View PR", "Copy branch"]),
        ]
        for (name, v, titles) in cards {
            for wide in [false, true] {
                var asked: [[String: Any]] = []
                let vc = try panel(v, wide: wide) { asked.append($0) }
                let buttons = SidebarPanelFixtures.all(vc.view, NSButton.self)
                let first = try XCTUnwrap(buttons.firstIndex { $0.title == titles[0] })
                XCTAssertEqual(buttons[first...].prefix(titles.count).map(\.title), titles, name)
                let says = SidebarPanelFixtures.all(vc.view, NSTextField.self).map(\.stringValue)
                XCTAssertEqual(says.contains(problem), name == "behind-refused", "\(says)")
                try save(vc.view, to: folder.appendingPathComponent("\(name)-\(wide ? "tab" : "sidebar").png"))
                func sent() -> NSArray { asked.filter { $0["action"] as? String == "queue_update_branch" } as NSArray }
                XCTAssertEqual(sent().count, 0, "only when it's clicked")
                XCTAssertEqual(buttons.first { $0.title == "Updating branch\u{2026}" }?.isEnabled ?? false, false)
                guard let update = buttons.first(where: { $0.title == "Update branch" }) else { continue }
                update.performClick(nil)
                XCTAssertEqual(sent(), [["action": "queue_update_branch", "id": "sabcd", "cwd": "/r/repo"]] as NSArray)
            }
        }
    }

    /// The PR's number is on the card's first line, once, whether its CI failed or is running, and on
    /// each station row of a stack with a PR. Saved the same way.
    func testThePRsNumberIsOnItsCardAndItsStations() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-rerun")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { setSize(13) }
        setSize(13)
        func labels(_ vc: QueuePanelViewController) -> [String] {
            SidebarPanelFixtures.all(vc.view, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        }
        let cards = [("pr-ci-failed", pr([check("test", "FAILURE", id: 42)]), "1 phase accepted · CI failed · test"),
                     ("pr-ci-running", pr([check("test", "", id: 42)]), "CI running"),
                     ("pr-ci-passed", pr([check("test", "SUCCESS", id: 42)]), "1 phase accepted · All checks passed · Ready to merge")]
        for wide in [false, true] {
            let layout = wide ? "tab" : "sidebar"
            for (name, p, says) in cards {
                let vc = try panel(view(p), wide: wide) { _ in }
                let shown = labels(vc)
                XCTAssertTrue(shown.contains("PR #7 open · sabcd · onto main"), "\(name): \(shown)")
                XCTAssertTrue(shown.contains(says), "\(name): \(shown)")
                XCTAssertEqual(shown.filter { $0.contains("#7") }.count, 1, "\(name): \(shown)")
                try save(vc.view, to: folder.appendingPathComponent("\(name)-\(layout).png"))
            }
            // A phase still to do: the stack has stations, and no card for its PR.
            let draft: [String: Any] = ["id": "q2", "state": "draft", "title": "Parse the body", "stack": "sabcd"]
            let vc = try panel(view(pr([])), wide: wide, open: draft) { _ in }
            if !wide {
                let toggle = SidebarPanelFixtures.all(vc.view, NSButton.self).first { $0.title.hasSuffix(" Parser") }
                try XCTUnwrap(toggle).performClick(nil)
                vc.view.layoutSubtreeIfNeeded()
            }
            let shown = labels(vc)
            XCTAssertTrue(shown.contains("q1 · PR #7 · Done"), "\(shown)")
            XCTAssertTrue(shown.contains("q2 · PR #7 · Draft"), "\(shown)")
            try save(vc.view, to: folder.appendingPathComponent("pr-stations-\(layout).png"))
        }
    }

    private var windows: [NSWindow] = []

    private func setSize(_ size: Double) {
        var config = Config()
        config.sidebar = SidebarConfig(fontSize: size)
        SidebarText.loadFromConfig(config)
    }

    private func panel(_ integration: [String: JSONValue], wide: Bool, open: [String: Any]? = nil,
                       asked: @escaping ([String: Any]) -> Void) throws -> QueuePanelViewController {
        var stack: [String: JSONValue] = [
            "id": .string("sabcd"), "title": .string("Parser"), "integration": .object(integration),
            "ready": .object(["branch": .string("queue/q1"), "commit": .string("fffffff1"), "base": .string("main"),
                              "phases": .array([.object(["id": .string("q1"), "title": .string("Parse the header")])])]),
        ]
        if open != nil { stack["ready"] = nil }
        let shown = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONValue.object(stack)))
        let items = [["id": "q1", "state": "done", "title": "Parse the header", "stack": "sabcd"]] + (open.map { [$0] } ?? [])
        let model = QueuePanelModel(send: { request, reply in
            MainActor.assumeIsolated {
                asked(request)
                switch request["action"] as? String {
                case "queue_list":
                    reply(["ok": true, "result": ["root": "/r/repo", "items": items, "stacks": [shown], "proposals": [],
                                                  "errors": []] as [String: Any]])
                case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                default: reply(["ok": true, "result": [:] as [String: Any]])
                }
            }
        }, observeEvents: false)
        model.debounce = 0
        let vc = QueuePanelViewController(model: model, inTab: wide)
        let size = NSSize(width: wide ? 1000 : 320, height: wide ? 460 : 520)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        model.active = true
        model.follow(directory: "/r/repo", paneId: "")
        model.refresh()
        for _ in 0..<5 {
            vc.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
        return vc
    }

    private func save(_ view: NSView, to file: URL) throws {
        view.wantsLayer = true
        view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
    }
}
