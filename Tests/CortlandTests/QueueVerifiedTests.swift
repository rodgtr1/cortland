import AppKit
import CortlandCore
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// How work was verified, on the card, in the drawer and on a stack's card
/// (cortland-linux's queue_ui_tests, howItWasVerified and those after it).
/// cortlandd is a fake request function that says it as the real one does.
/// Each picture is saved in cortland-queue-verified under the temporary
/// folder, with the heights in heights.tsv.
@MainActor
final class QueueVerifiedTests: XCTestCase {
    private typealias Object = [String: JSONValue]

    @MainActor
    private final class Daemon {
        var items: [[String: Any]] = []
        var stacks: [[String: Any]] = []
        var shown: [String: Any] = [:]
        /// queue_show's of other items, by id.
        var others: [String: [String: Any]] = [:]
        private(set) var asked: [[String: Any]] = []

        var send: QueuePanelModel.Send {
            { [unowned self] request, reply in
                MainActor.assumeIsolated {
                    self.asked.append(request)
                    switch request["action"] as? String ?? "" {
                    case "queue_list":
                        reply(["ok": true, "result": ["root": "/r/repo", "items": self.items, "stacks": self.stacks,
                                                      "proposals": [] as [Any], "errors": [] as [Any]] as [String: Any]])
                    case "queue_status": reply(["ok": true, "result": ["running": true, "sandboxed": true, "gh": true]])
                    case "queue_show": reply(["ok": true, "result": ["item": self.others[request["id"] as? String ?? ""] ?? self.shown]])
                    default: reply(["ok": true, "result": [:] as [String: Any]])
                    }
                }
            }
        }
    }

    private var windows: [NSWindow] = []
    private var daemons: [Daemon] = []

    override func tearDown() async throws {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        daemons = []
    }

    // MARK: - An item

    private static let head = "5fb73d5c0a1b2c3d4e5f60718293a4b5c6d7e8f9"
    private static let model = "gemini-4-neon-medium"
    private static let signoff = "Accepted. Each step now says how long it took, and the running one counts up from its own start. I read the "
        + "diff against the spec, ran the suites it names on the branch, and tried the drawer at both widths. The times add up to the item's "
        + "own, also over a restart. No tests were removed or skipped. One small thing for later: the tooltip repeats the step's name."
    private static let report = "Done, and committed. Every step in the drawer now says how long it took.\n\n- The running step counts up.\n"
        + "- Earlier rounds fold into one row.\n\nChecks pass, and both files are in the evidence folder."

    /// In review, its checks passed and approved, as queue_show has it.
    private func approved(_ more: [String: Any] = [:], without: [String] = []) -> [String: Any] {
        let names = ["build", "app", "queue", "queueui", "panel"]
        let checks: [[String: Any]] = names.map { ["name": $0, "state": "passed", "output_tail": "\($0) ran\nok"] }
        let steps: [[String: Any]] = [["key": "1", "state": "done", "text": "Worker finished its work", "ms": 1_080_000],
                                      ["key": "2", "state": "done", "text": "Checks passed", "ms": 240_000],
                                      ["key": "3", "state": "done", "text": "Reviewer approved it", "ms": 190_000],
                                      ["key": "4", "state": "wait", "text": "Waiting for you", "ms": 60_000]]
        var o: [String: Any] = [
            "id": "qrev1", "title": "Say how long each step took", "state": "review", "checks": "pass", "worker": "claude --model opus",
            "checks_explain": ["status": "pass", "headline": "Checks pass", "cleared": true, "current": true,
                               "reason": "Every check passed on 5fb73d5c0a1b, the branch as it is."] as [String: Any],
            "verdict": "accept", "verdict_label": "approved", "verdict_text": Self.signoff, "review_model": Self.model, "review_round": 1,
            "review_head": Self.head, "diff": "+412 \u{2212}38", "branch": "queue/qrev1", "base": "main",
            "spec": "Show each step's time.\n\n## Done when\n\nThe checks pass, and each step says its time.", "report": Self.report,
            "reviews": [["round": 1, "verdict": "accept", "label": "approved", "text": Self.signoff, "by": "reviewer", "action": "for_you",
                         "review_model": Self.model] as [String: Any]],
            "checks_results": checks,
            "check_attempts": [["outcome": "pass", "checks": checks, "evidence": ["revision": Self.head]] as [String: Any]],
            "evidence": [["name": "before.txt", "path": "/tmp/none/before.txt", "kind": "text"], ["name": "after.txt", "path": "/tmp/none/after.txt", "kind": "text"]],
            "timeline": ["headline": "Ready for you", "steps": steps] as [String: Any],
        ]
        for k in without { o[k] = nil }
        return o.merging(more) { $1 }
    }

    private static let noReview = ["verdict", "verdict_label", "verdict_text", "review_model", "review_round", "review_head", "reviews"]

    private var failed: [String: Any] {
        approved(["checks": "fail", "checks_explain": [
            "status": "fail", "tone": "danger", "headline": "1 new failure against the base", "cleared": false, "current": true,
            "reason": "app: testTimes fails here and passes on the pinned base 4e5f60718293.",
            "next": ["action": "review", "text": "The automatic round is used: send it back with what to fix, or retry or drop it."],
        ] as [String: Any], "check_attempts": [["outcome": "fail", "checks": [["name": "build", "state": "passed"], ["name": "app", "state": "failed"]],
                                                "evidence": ["revision": Self.head]] as [String: Any]],
            "checks_results": [["name": "build", "state": "passed", "output_tail": "ok"], ["name": "app", "state": "failed", "output_tail": "testTimes failed"]]],
                 without: Self.noReview)
    }

    private func sentBack(_ text: String) -> [String: Any] {
        approved(["verdict": "send_back", "verdict_label": "send it back", "verdict_text": text, "review_round": 2,
                  "reviews": [["round": 1, "verdict": "send_back", "label": "send it back", "text": "The first round's.", "action": "sent_back", "review_model": Self.model],
                              ["round": 2, "verdict": "send_back", "label": "send it back", "text": text, "action": "for_you", "review_model": Self.model]] as [[String: Any]]])
    }

    /// `approved`, with what its worker and its reviewer say they ran, and four
    /// of its checks with nothing to run.
    private var withClaims: [String: Any] {
        var o = approved(["report_claims": [
            "claims": [["what": "bin/test daemon", "result": "674 passed", "file": "after.txt"],
                       ["what": "The drawer at 320 px", "result": "<b>nothing</b> cut off"]],
            "not_shown": ["the new failure message was never seen failing"]] as [String: Any]])
        var review = (o["reviews"] as? [[String: Any]])?.first ?? [:]
        review["claims"] = [["what": "The one new test, by itself", "result": "passed"],
                            ["what": "before.txt against after.txt", "result": "[only](x) the times differ", "file": "before.txt"]]
        review["not_shown"] = ["a restart in the middle of a step"]
        o["reviews"] = [review]
        let checks = (o["checks_results"] as? [[String: Any]] ?? []).enumerated().map { i, c in i == 0 ? c : c.merging(["unchanged": true]) { $1 } }
        o["checks_results"] = checks
        o["check_attempts"] = [["outcome": "pass", "checks": checks, "evidence": ["revision": Self.head]] as [String: Any]]
        return o
    }

    // MARK: - The panel

    private func panel(_ d: Daemon, wide: Bool, height: CGFloat = 1500) -> QueuePanelViewController {
        daemons.append(d)
        let m = QueuePanelModel(send: d.send, observeEvents: false)
        m.debounce = 0
        let vc = QueuePanelViewController(model: m, inTab: wide, boxes: QueueAnswerBoxes())
        let size = NSSize(width: wide ? 1000 : 320, height: height)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(size)
        windows.append(window)
        m.active = true
        m.follow(directory: "/r/repo", paneId: "")
        m.refresh()
        layOut(vc)
        return vc
    }

    private func layOut(_ vc: NSViewController) { for _ in 0..<4 { vc.view.layoutSubtreeIfNeeded() } }

    private func card(_ vc: QueuePanelViewController) throws -> NSView {
        try XCTUnwrap(SidebarPanelFixtures.all(vc.content, NSView.self).first { $0.layer?.cornerRadius == 12 })
    }

    private func drawer(_ vc: QueuePanelViewController) -> NSView { vc.view.subviews.last! }

    private func drawerContent(_ vc: QueuePanelViewController) throws -> NSView {
        let scroll = try XCTUnwrap(SidebarPanelFixtures.all(drawer(vc), NSScrollView.self).first { $0.documentView is QueueFlippedView })
        return try XCTUnwrap(scroll.documentView?.subviews.first { $0 is NSStackView })
    }

    // MARK: - Pictures

    private static let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-queue-verified")

    /// `view` as drawn, down to `height`, and that height in heights.tsv.
    private func shot(_ view: NSView, _ vc: QueuePanelViewController, _ name: String, height: CGFloat) throws {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        vc.view.wantsLayer = true
        vc.view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor
        let rep = try XCTUnwrap(vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds))
        vc.view.effectiveAppearance.performAsCurrentDrawingAppearance { vc.view.cacheDisplay(in: vc.view.bounds, to: rep) }
        var at = view.convert(view.bounds, to: vc.view)
        let scale = CGFloat(rep.pixelsWide) / vc.view.bounds.width
        // The panel isn't flipped; a picture is.
        at = NSRect(x: at.minX * scale, y: (vc.view.bounds.height - at.maxY) * scale, width: at.width * scale, height: height * scale)
        let whole = try XCTUnwrap(rep.cgImage), all = CGRect(x: 0, y: 0, width: whole.width, height: whole.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: whole.width, height: whole.height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(whole, in: all)
        context.scaleBy(x: scale, y: scale)
        // cacheDisplay leaves out a layer's image: a plain layer like each thumbnail's draws it.
        for thumb in SidebarPanelFixtures.all(view, QueueEvidenceThumb.self) {
            guard let box = thumb.subviews.first, let from = box.layer else { continue }
            let at = box.convert(box.bounds, to: vc.view), layer = CALayer()
            layer.frame = CGRect(origin: .zero, size: at.size)
            layer.contents = thumb.thumbnail
            layer.contentsGravity = from.contentsGravity
            layer.masksToBounds = from.masksToBounds
            layer.cornerRadius = from.cornerRadius
            layer.borderWidth = from.borderWidth
            layer.borderColor = from.borderColor
            context.saveGState()
            context.translateBy(x: at.minX, y: at.minY)
            layer.render(in: context)
            context.restoreGState()
        }
        let image = try XCTUnwrap(context.makeImage()?.cropping(to: at))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: Self.folder.appendingPathComponent("\(name).png"))
        let file = Self.folder.appendingPathComponent("heights.tsv")
        let was = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").filter { !$0.hasPrefix(name + "\t") }
        try (was + ["\(name)\t\(Int(height.rounded()))"]).joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)
    }

    /// Three accepted phases, the second with uncommitted changes left behind.
    private var stackItems: [QueueItem] {
        (1...3).map { n in
            var it = QueueItem()
            it.id = "qph\(n)a"
            it.title = ["Phase 1: Keep each step's start", "Phase 2: Say how long each step took", "Phase 3: Fold earlier rounds"][n - 1]
            it.state = .done
            it.stack = "sone1"
            it.checks = "pass"
            it.verdict = "accept"
            it.verdictText = Self.signoff
            it.reviewModel = Self.model
            it.acceptedBy = "you"
            it.branch = "queue/qph\(n)a"
            if n == 2 { it.worktreeNote = Queue.uncommittedNote }
            return it
        }
    }

    func testPictures() throws {
        for wide in [false, true] {
            let at = wide ? "full" : "sidebar"
            for (name, item) in [("approved", approved()), ("sent-back", sentBack("The time is lost over a restart.\n\nKeep it on the item.")),
                                 ("failed", failed), ("no-checks", approved(["checks": "none"], without: ["checks_explain", "checks_results", "check_attempts"]))] {
                let d = Daemon()
                d.items = [listed(item)]
                d.shown = whole(item)
                let vc = panel(d, wide: wide)
                let c = try card(vc)
                try shot(c, vc, "card-\(name)-\(at)", height: c.frame.height)
                vc.openDrawer("qrev1")
                layOut(vc)
                try shot(drawer(vc), vc, "drawer-\(name)-\(at)", height: try drawerContent(vc).frame.height + 38)
                try toggle(vc)
                try shot(drawer(vc), vc, "drawer-\(name)-open-\(at)", height: try drawerContent(vc).frame.height + 38)
                for part in ["checks", "review", "evidence", "report"] where link(vc, part) != nil { try press(vc, part) }
                try shot(drawer(vc), vc, "drawer-\(name)-all-open-\(at)", height: min(1500, try drawerContent(vc).frame.height + 38))
            }
            let d = Daemon()
            d.items = stackItems.map { Self.any(Queue.toJSON($0)) }
            d.stacks = [["id": "sone1", "title": "Step times", "items": stackItems.map(\.id), "ready": ready()]]
            let vc = panel(d, wide: wide)
            let c = try card(vc)
            try shot(c, vc, "stack-\(at)", height: c.frame.height)
        }
    }

    private func ready() -> [String: Any] {
        var r = QueueStackReady()
        r.branch = "queue/qph3a"
        r.base = "main"
        r.phases = stackItems.map(\.id)
        return Self.any(Queue.stackReadyJSON(r, items: stackItems))
    }

    private static func any(_ o: Object) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(o))) as? [String: Any] ?? [:]
    }

    // MARK: - As cortlandd says it

    private static func object(_ o: [String: Any]) -> Object {
        (try? JSONDecoder().decode(Object.self, from: JSONSerialization.data(withJSONObject: o))) ?? [:]
    }

    private static func verified(_ item: [String: Any], whole: Bool) -> [String: Any] {
        let o = object(item)
        return any(Queue.verification(o, last: o["check_attempts"]?.arrayValue?.last?.objectValue ?? [:], reviewMode: "suggest", whole: whole))
    }

    /// As queue_list has it: without what it would have to read.
    private func listed(_ item: [String: Any]) -> [String: Any] {
        var o = item
        o["verification"] = Self.verified(item, whole: false)
        o["ask"] = Self.asked(item)
        for k in ["report", "reviews", "evidence", "checks_results", "check_attempts", "spec", "timeline", "report_claims"] { o[k] = nil }
        return o
    }

    private func whole(_ item: [String: Any]) -> [String: Any] {
        var o = item
        o["verification"] = Self.verified(item, whole: true)
        o["ask"] = Self.asked(item)
        return o
    }

    private static func asked(_ item: [String: Any]) -> [String: Any]? {
        let o = object(item), files = o["evidence"]?.arrayValue ?? []
        let ask = Queue.reviewAsk(o, reviews: o["reviews"]?.arrayValue ?? [],
                                  pictures: files.filter { $0.objectValue?["kind"]?.stringValue == "image" }.count)
        return ask.isEmpty ? nil : any(ask)
    }

    // MARK: - Looking at it

    private func labels(_ v: NSView) -> [String] { SidebarPanelFixtures.all(v, NSTextField.self).map(\.stringValue).filter { !$0.isEmpty } }

    private func named(_ v: NSView, _ id: String) -> NSView? {
        SidebarPanelFixtures.all(v, NSView.self).first { $0.identifier?.rawValue == id }
    }

    private func row(_ vc: QueuePanelViewController) throws -> QueueFoldRow {
        try XCTUnwrap(named(drawer(vc), "queueDrawerFold-verified") as? QueueFoldRow)
    }

    private func toggle(_ vc: QueuePanelViewController) throws {
        XCTAssertEqual(try SidebarPanelFixtures.all(row(vc), QueuePressView.self).first?.accessibilityPerformPress(), true)
        layOut(vc)
    }

    private func link(_ vc: QueuePanelViewController, _ part: String) -> NSButton? {
        named(drawer(vc), "queueVerifiedOpen-\(part)") as? NSButton
    }

    private func press(_ vc: QueuePanelViewController, _ part: String) throws {
        try XCTUnwrap(link(vc, part), part).performClick(nil)
        layOut(vc)
    }

    private func opened(_ vc: QueuePanelViewController, _ part: String) -> NSView? { named(drawer(vc), "queueVerifiedContent-\(part)") }

    private func open(_ item: [String: Any], wide: Bool, height: CGFloat = 1500, readOnly: Bool = false) -> QueuePanelViewController {
        let d = Daemon()
        d.items = [listed(item)]
        d.shown = whole(item)
        let vc = panel(d, wide: wide, height: height)
        vc.openDrawer("qrev1", readOnly: readOnly)
        layOut(vc)
        return vc
    }

    private func color(_ text: String, in v: NSView) -> NSColor? {
        SidebarPanelFixtures.all(v, NSTextField.self).first { $0.stringValue == text }?.textColor
    }

    // MARK: - Each case, on the card and in the drawer

    private struct Case {
        let name: String, item: [String: Any]
        let meta: String        // the card's line
        let closed: String      // the row's summary
        let exceptions: [String]
        let callout: [String]   // the drawer's, as the card's
    }

    func test_howItWasVerified() throws {
        let ok = "Is this OK to accept?", more = "Read the full review"
        let approvedIt = [ok, "The work is finished and the reviewer approved it. Look over the changes, then accept it or say what to change.", more]
        let unreviewed = [ok, "The work is finished. Look it over, then accept it or say what to change."]
        let rest = "+412 \u{2212}38 · opus"
        let cases = [
            Case(name: "accepted", item: approved(), meta: "5 checks passed · reviewed by Neon · \(rest)",
                 closed: "5 checks passed · reviewed by Neon · 2 files", exceptions: [], callout: approvedIt),
            Case(name: "sent back", item: sentBack("Handle <b>none</b>."), meta: "5 checks passed · reviewed by Neon · \(rest)",
                 closed: "5 checks passed · reviewed by Neon · 2 files", exceptions: [], callout: ["Agent says send it back", "Handle <b>none</b>."]),
            Case(name: "left to you", item: approved(["verdict": "needs_you", "verdict_label": "needs you", "verdict_text": "Is this the default?", "verdict_given": "needs_you"], without: ["reviews"]),
                 meta: "5 checks passed · \(rest)", closed: "5 checks passed · 2 files", exceptions: [],
                 callout: [ok, "The work is finished, but the reviewer wants you to decide:", "Is this the default?"]),
            Case(name: "failed checks", item: failed, meta: "1 new failure against the base · \(rest)", closed: "2 files",
                 exceptions: ["1 new failure against the base"], callout: []),
            Case(name: "no checks", item: approved(["checks": "none"], without: ["checks_explain", "checks_results", "check_attempts"]),
                 meta: "No checks in this repo · reviewed by Neon · \(rest)", closed: "reviewed by Neon · 2 files",
                 exceptions: ["No checks in this repo"], callout: approvedIt),
            Case(name: "no reviewer", item: approved(without: Self.noReview), meta: "5 checks passed · \(rest)", closed: "5 checks passed · 2 files",
                 exceptions: ["Not reviewed by an agent"], callout: unreviewed),
            Case(name: "why no reviewer", item: approved(["reason": "no agent review: review_by changed"], without: Self.noReview),
                 meta: "5 checks passed · \(rest)", closed: "5 checks passed · 2 files", exceptions: ["No agent review: review_by changed"], callout: unreviewed),
            Case(name: "weakened tests", item: approved(["weakened_text": "Weakened tests: [a](b) skipped"]),
                 meta: "5 checks passed · reviewed by Neon · \(rest)", closed: "5 checks passed · reviewed by Neon · 2 files",
                 exceptions: ["Weakened tests: [a](b) skipped"], callout: approvedIt),
            Case(name: "uncommitted", item: approved(["uncommitted": ["a.txt"]]), meta: "5 checks passed · reviewed by Neon · \(rest)",
                 closed: "5 checks passed · reviewed by Neon · 2 files", exceptions: ["Uncommitted, so not on the branch: a.txt"], callout: approvedIt),
        ]
        for wide in [false, true] {
            for c in cases {
                let at = "\(c.name), wide \(wide)"
                let vc = open(c.item, wide: wide)
                let hasMeta = c.meta.hasPrefix(c.exceptions.first ?? "-")
                let onCard = labels(try card(vc))
                XCTAssertTrue(onCard.contains(c.meta), "\(at): \(onCard)")
                for s in c.callout { XCTAssertTrue(onCard.contains(s), "\(at): \(onCard)") }
                for e in c.exceptions {
                    XCTAssertEqual(onCard.filter { $0.contains(e) }.count, 1, "\(at), once on the card: \(onCard)")
                    if !hasMeta { XCTAssertEqual(color(e, in: try card(vc)), AppTheme.warning, at) }
                }
                XCTAssertFalse(onCard.contains(Self.signoff), at)

                // Closed: the exceptions and what's to act on in view, the rest behind the row.
                let shown = labels(drawer(vc))
                XCTAssertEqual(labels(try row(vc)), ["How this was verified", c.closed], at)
                XCTAssertEqual((named(drawer(vc), "queueFullWidth-queueDrawerAsk")).map(labels) ?? [], c.callout, at)
                for e in c.exceptions {
                    XCTAssertEqual(shown.filter { $0.contains(e) }.count, 1, "\(at), once in the drawer: \(shown)")
                    XCTAssertEqual(color(e, in: drawer(vc)), c.name == "failed checks" ? AppTheme.error : AppTheme.warning, at)
                    let said = try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueDrawerExceptions")), steps = try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueSteps"))
                    XCTAssertGreaterThan(said.frame.minY, steps.frame.maxY - 1, "above the steps: \(at)")
                }
                let why = "app: testTimes fails here and passes on the pinned base 4e5f60718293.\nNext: The automatic round is used: "
                    + "send it back with what to fix, or retry or drop it."
                XCTAssertEqual(shown.contains(why), c.name == "failed checks", at)
                for gone in ["Report", "Evidence", "Agent review", "Checks", "TESTS", "Not reviewed"] { XCTAssertFalse(shown.contains(gone), "\(gone), \(at)") }
                XCTAssertFalse(shown.contains { $0.hasPrefix("Reviewed by") }, at)

                // Open: who did what, the summary gone, and each exception still said once.
                try toggle(vc)
                XCTAssertEqual(labels(try row(vc)).first, "How this was verified")
                XCTAssertFalse(labels(try row(vc)).contains(c.closed), at)
                for e in c.exceptions { XCTAssertEqual(labels(drawer(vc)).filter { $0.contains(e) }.count, 1, at) }
            }
        }
        // Open, as the row reads.
        let vc = open(approved(), wide: true)
        try toggle(vc)
        XCTAssertEqual(labels(try row(vc)), ["How this was verified", "Cortland ran", "\u{2713}", "5 checks passed", "Reviewer", "\u{2713}",
                                             "\(Self.model) approved 5fb73d5", "Worker reported", "\u{2022}", "2 files, and its report"])
        XCTAssertEqual(SidebarPanelFixtures.all(try row(vc), NSButton.self).map(\.title), ["Output", "Read review", "Files", "Read report"])

        // A summary that nearly fits beside the row's name goes under it, on one line and inside the row.
        for wide in [false, true] {
            let vc = open(approved(["checks": "none"], without: ["checks_explain", "checks_results", "check_attempts"]), wide: wide)
            let row = try row(vc), texts = SidebarPanelFixtures.all(row, NSTextField.self).filter { !$0.stringValue.isEmpty }
            XCTAssertEqual(texts.map(\.stringValue), ["How this was verified", "reviewed by Neon · 2 files"])
            let name = texts[0].convert(texts[0].bounds, to: row), words = texts[1].convert(texts[1].bounds, to: row)
            let head = try XCTUnwrap(SidebarPanelFixtures.all(row, QueuePressView.self).first), at = head.convert(head.bounds, to: row)
            XCTAssertEqual(words.height, try XCTUnwrap(texts[1].cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000)).height,
                           accuracy: 1, "one line, wide \(wide)")
            XCTAssertGreaterThanOrEqual(words.minY, at.minY + SidebarText.size(9) - 1, "wide \(wide)")
            if !wide {
                XCTAssertLessThanOrEqual(words.maxY, name.minY + 1, "under the name")
                XCTAssertEqual(words.minX, name.minX, accuracy: 1)
            }
        }

        // Being reviewed: not yours yet, so no card, and nothing to know.
        let reviewing = open(approved(["agent_review": "reviewing"], without: ["verdict", "verdict_label", "verdict_text", "reviews"]), wide: false)
        XCTAssertEqual(reviewing.model.view["needs"]?.arrayValue?.count, 0)
        XCTAssertEqual(labels(try row(reviewing)), ["How this was verified", "5 checks passed · Neon reviewing\u{2026} · 2 files"])
        XCTAssertNil(named(drawer(reviewing), "queueFullWidth-queueDrawerExceptions"))
        XCTAssertNil(named(drawer(reviewing), "queueFullWidth-queueDrawerAsk"))
    }

    // MARK: - What you're asked

    /// `n` pictures the worker left, as queue_show lists them.
    private func pictures(_ n: Int) throws -> [[String: Any]] {
        let folder = Self.folder.appendingPathComponent("left-by-the-worker")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let colors: [NSColor] = [.systemTeal, .systemOrange, .systemPurple, .systemGreen]
        return try (0..<n).map { i in
            let image = NSImage(size: NSSize(width: 240, height: 160), flipped: false) { rect in
                colors[i % 4].setFill()
                rect.fill()
                NSColor.white.withAlphaComponent(0.8).setFill()
                for row in 0...i { NSBezierPath(roundedRect: NSRect(x: 20, y: 120 - row * 30, width: 200 - row * 30, height: 18), xRadius: 4, yRadius: 4).fill() }
                return true
            }
            let file = folder.appendingPathComponent("shot-\(i + 1).png")
            let rep = try XCTUnwrap(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
            return ["name": file.lastPathComponent, "path": file.path, "kind": "image"]
        }
    }

    /// Approved, but Cortland held it: its change removes tests.
    private func testsRemoved(_ more: [String: Any] = [:]) -> [String: Any] {
        let found = "Weakened tests: file deleted: test_sort.py"
        let text = "It weakens tests, so its verdict (approved) isn't acted on.\n\n\(Self.signoff)\n\n\(found)"
        let steps: [[String: Any]] = [["key": "1", "state": "done", "text": "Worker finished its work", "ms": 1_080_000],
                                      ["key": "3", "state": "done", "text": "Reviewer approved it", "ms": 190_000],
                                      ["key": "4", "state": "wait", "text": "Waiting for you", "ms": 725_000]]
        return approved(["verdict": "needs_you", "verdict_label": "needs you", "verdict_given": "accept", "verdict_held": "tests_removed",
                         "timeline": ["headline": "Ready for you", "steps": steps] as [String: Any],
                         "verdict_text": text, "weakened_text": found,
                         "step": ["text": "Waiting for you to decide", "round": 1, "since": ISO8601DateFormatter().string(from: Date() - 725),
                                  "began": ISO8601DateFormatter().string(from: Date() - 7200)] as [String: Any],
                         "reviews": [["round": 1, "verdict": "needs_you", "label": "needs you", "text": text, "said": Self.signoff,
                                      "action": "for_you", "not_acted_on": true, "review_model": Self.model] as [String: Any]]]).merging(more) { $1 }
    }

    private func thumbs(_ v: NSView) -> [NSView] { SidebarPanelFixtures.all(v, QueueEvidenceThumb.self) }

    /// Presses the text that says `text`.
    private func pressText(_ text: String, in v: NSView, _ vc: QueuePanelViewController) throws {
        let press = SidebarPanelFixtures.all(v, QueuePressView.self).first { labels($0) == [text] }
        XCTAssertTrue(try XCTUnwrap(press, "\(text) in \(labels(v))").accessibilityPerformPress())
        layOut(vc)
    }

    /// The texts in `v` that don't show whole.
    private func cutOff(_ v: NSView) -> [String] {
        SidebarPanelFixtures.all(v, NSTextField.self).filter { l in
            guard !l.stringValue.isEmpty, !l.isHiddenOrHasHiddenAncestor, let cell = l.cell else { return false }
            let box = l.frame
            return cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: box.width, height: 10_000)).height > box.height + 1
                || cell.lineBreakMode == .byTruncatingTail && cell.cellSize.width > box.width + 1
        }.map(\.stringValue)
    }

    private static let lookAt = "The work is finished and the reviewer approved it. Look at the pictures, then accept it or say what to change."
    private static let removed = "Why you: it removes some of the project's automatic tests, so an agent can't accept it alone."

    func test_aReviewAsksYou() throws {
        let item = testsRemoved(["evidence": try pictures(4)])
        for wide in [false, true] {
            let at = "wide \(wide)", d = Daemon()
            d.items = [listed(item)]
            d.shown = whole(item)
            let vc = panel(d, wide: wide)

            // The card: what to do, how many pictures, and why it's you.
            let c = try card(vc), said = labels(c)
            XCTAssertEqual(try labels(XCTUnwrap(named(c, "queueFullWidth-queueCardAsk"))),
                           ["Does this look right to you?", Self.lookAt, "4 pictures to look at", Self.removed, "Read the full review"], at)
            XCTAssertEqual((named(c, "queueCardStatus") as? NSTextField)?.stringValue, "Waiting for you · 12m", at)
            XCTAssertEqual(thumbs(c).count, 0, at)
            XCTAssertFalse(said.contains { $0.contains("test_sort.py") || $0.contains("Agent approved") || $0.contains("left the call") }, "\(said)")
            XCTAssertEqual(cutOff(c), [], at)
            let name = at == "wide true" ? "full" : "sidebar"
            try shot(c, vc, "ask-card-\(name)", height: c.frame.height)

            // Its count opens the drawer, with the pictures there, once.
            try pressText("4 pictures to look at", in: c, vc)
            XCTAssertEqual(vc.drawerId, "qrev1")
            let ask = try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueDrawerAsk"))
            XCTAssertEqual(thumbs(ask).count, 4, at)
            XCTAssertEqual(thumbs(drawer(vc)).count, 4, at)
            XCTAssertEqual(labels(ask).filter { !$0.hasPrefix("shot-") },
                           ["Does this look right to you?", Self.lookAt, Self.removed, "Read the full review"], at)
            func top(_ v: NSView) -> CGFloat { -v.convert(v.bounds, to: drawer(vc)).maxY }
            let order = try ["queueAsk-headline", "queueAsk-todo", "queueAsk-pictures", "queueAsk-why", "queueText-ask"]
                .map { top(try XCTUnwrap(named(ask, $0), $0)) }
            XCTAssertEqual(order, order.sorted(), at)
            XCTAssertEqual((named(drawer(vc), "queueDrawerHeadline") as? NSTextField)?.stringValue, "Waiting for you · 12m", at)
            XCTAssertEqual(cutOff(ask).filter { !$0.hasPrefix("shot-") }, [], at)
            // A refresh builds the drawer anew: the ones it has now.
            func loading() -> Bool { thumbs(drawer(vc)).contains { ($0 as? QueueEvidenceThumb)?.thumbnail == nil } }
            let deadline = Date() + 10
            while loading() && Date() < deadline { RunLoop.main.run(until: Date() + 0.05) }
            XCTAssertFalse(loading(), "each picture shows, \(at)")
            layOut(vc)
            try shot(drawer(vc), vc, "ask-drawer-\(name)", height: min(1500, try drawerContent(vc).frame.height + 38))

            // The files' link goes to them: they aren't in the drawer twice.
            try toggle(vc)
            try press(vc, "evidence")
            XCTAssertEqual(thumbs(drawer(vc)).count, 4, at)
            XCTAssertNil(opened(vc, "evidence"), at)
        }

        // A text beside the pictures is still under How this was verified.
        let mixed = open(testsRemoved(["evidence": try pictures(1) + [["name": "log.txt", "path": "/tmp/none/log.txt", "kind": "text"]]]), wide: false)
        XCTAssertTrue(labels(try card(mixed)).contains("1 picture to look at"))
        try toggle(mixed)
        try press(mixed, "evidence")
        XCTAssertEqual(thumbs(drawer(mixed)).count, 1)
        XCTAssertEqual(SidebarPanelFixtures.all(try XCTUnwrap(opened(mixed, "evidence")), NSButton.self).map(\.title), ["log.txt"])
    }

    func test_aReviewThatSaysSendItBack() throws {
        for wide in [false, true] {
            let at = "wide \(wide)", item = sentBack("Keep it on the item.").merging(["evidence": try pictures(2)]) { $1 }
            let vc = open(item, wide: wide)
            for (where_, box) in [("card", try named(card(vc), "queueFullWidth-queueCardAsk")), ("drawer", named(drawer(vc), "queueFullWidth-queueDrawerAsk"))] {
                XCTAssertEqual(labels(try XCTUnwrap(box, where_)), ["Agent says send it back", "Keep it on the item."], "\(where_), \(at)")
            }
            // Its pictures stay where they were.
            XCTAssertEqual(thumbs(drawer(vc)).count, 0, at)
            try toggle(vc)
            try press(vc, "evidence")
            XCTAssertEqual(try thumbs(XCTUnwrap(opened(vc, "evidence"))).count, 2, at)
        }
    }

    func test_aLongReviewOpensWholeBesideADraft() throws {
        let words = (1...160).map { "Point \($0) of it." }.joined(separator: " "), end = "Point 160 of it."
        let note = "The lead escalated: " + words
        let long: [String: Any] = ["verdict": "needs_you", "verdict_label": "needs you", "verdict_given": "needs_you", "verdict_text": words,
                                   "lead_note": note,
                                   "reviews": [["round": 1, "verdict": "needs_you", "label": "needs you", "text": words, "action": "for_you"] as [String: Any]]]
        let question: [String: Any] = ["id": "qask1", "title": "Pick a color", "state": "blocked", "blocked_kind": "question", "reason": "Which?",
                                       "question_at": "t1", "pane": "3F2504E0-4F89-41D3-9A0C-0305E82C3301"]
        for wide in [false, true] {
            let at = "wide \(wide)", d = Daemon(), item = approved(long)
            d.items = [listed(item), question]
            d.shown = whole(item)
            d.others = ["qask1": question]
            let vc = panel(d, wide: wide)
            func reviewCard() throws -> NSView {
                try XCTUnwrap(SidebarPanelFixtures.all(vc.content, NSView.self)
                    .first { $0.layer?.cornerRadius == 12 && labels($0).contains("Say how long each step took") })
            }
            func ends(_ v: NSView) -> Int { labels(v).filter { $0.hasSuffix(end) }.count }
            func draft() -> String? { vc.answerBox?.textView.string }

            // Beside a draft in the drawer, on the card.
            vc.openDrawer("qask1")
            layOut(vc)
            try XCTUnwrap(vc.answerBox).textView.insertText("Green, I th", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(ends(try reviewCard()), 0, at)
            XCTAssertEqual(cutOff(try reviewCard()), [], at)
            try pressText("Read the full review", in: reviewCard(), vc)
            XCTAssertEqual(ends(try reviewCard()), 1, at)
            XCTAssertEqual(cutOff(try reviewCard()), [], at)
            try pressText("Read the full note", in: reviewCard(), vc)
            XCTAssertEqual(ends(try reviewCard()), 2, at)
            XCTAssertEqual(draft(), "Green, I th", at)
            vc.model.refresh()
            layOut(vc)
            XCTAssertEqual(ends(try reviewCard()), 2, "a refresh keeps them open, \(at)")
            for _ in 0..<2 { try pressText("Show less", in: reviewCard(), vc) }
            XCTAssertEqual(ends(try reviewCard()), 0, at)
            XCTAssertEqual(draft(), "Green, I th", at)

            // In its own drawer.
            vc.openDrawer("qrev1")
            layOut(vc)
            XCTAssertEqual(ends(drawer(vc)), 0, at)
            try pressText("Read the full review", in: drawer(vc), vc)
            try pressText("Read the full note", in: drawer(vc), vc)
            XCTAssertEqual(ends(drawer(vc)), 2, at)
            vc.model.refresh()
            layOut(vc)
            XCTAssertEqual(ends(drawer(vc)), 2, at)
            for _ in 0..<2 { try pressText("Show less", in: drawer(vc), vc) }
            XCTAssertEqual(ends(drawer(vc)), 0, at)

            vc.openDrawer("qask1")
            layOut(vc)
            XCTAssertEqual(draft(), "Green, I th", at)
        }
        // Feedback to send back is cut on the card alone, and opens there.
        let vc = open(sentBack(words), wide: false)
        XCTAssertFalse(labels(try card(vc)).contains { $0.hasSuffix(end) })
        try pressText("Read the full review", in: card(vc), vc)
        XCTAssertTrue(labels(try card(vc)).contains { $0.hasSuffix(end) })
        XCTAssertTrue(labels(drawer(vc)).contains { $0.hasSuffix(end) })
    }

    /// Nothing on a narrow card is cut off, a long title and request's name too.
    func test_aNarrowReviewIsWhole() throws {
        let title = "Say how long each step of a run took, also after Cortland was restarted in the middle of it"
        for held in ["tests_removed", "tests_unchecked", "files_changed", "other_checkout"] {
            let vc = open(testsRemoved(["title": title, "verdict_held": held, "evidence": try pictures(4)]), wide: false)
            XCTAssertTrue(labels(try card(vc)).contains(title))
            XCTAssertTrue(labels(try card(vc)).contains { $0.hasPrefix("Why you: ") }, held)
            XCTAssertEqual(cutOff(try card(vc)), [], held)
            XCTAssertEqual(cutOff(try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueDrawerAsk"))).filter { !$0.hasPrefix("shot-") }, [], held)
        }
    }

    func test_aReviewIsAcceptedAndSentBackAsBefore() throws {
        let item = testsRemoved(), d = Daemon()
        d.items = [listed(item)]
        d.shown = whole(item)
        let vc = panel(d, wide: false)
        vc.askFeedback = { _, _, _, reply in reply("Keep the test.") }
        func click(_ title: String) throws {
            try XCTUnwrap(SidebarPanelFixtures.all(card(vc), NSButton.self).first { $0.title == title }, title).performClick(nil)
            layOut(vc)
        }
        try click("Send back\u{2026}")
        let back = try XCTUnwrap(d.asked.first { $0["action"] as? String == "queue_send_back" })
        XCTAssertEqual([back["id"] as? String, back["text"] as? String], ["qrev1", "Keep the test."])
        try click("Accept")
        XCTAssertEqual(d.asked.filter { $0["action"] as? String == "queue_accept" }.map { $0["id"] as? String }, ["qrev1"])
    }

    // MARK: - The links

    func test_verifiedLinksOpenWhatTheyName() throws {
        let names = [("checks", "Output", "Hide output"), ("review", "Read review", "Hide review"), ("evidence", "Files", "Hide files"),
                     ("report", "Read report", "Hide report")]
        for wide in [false, true] {
            for (part, title, hide) in names {
                // Two clicks from the drawer: the row, then its link.
                let vc = open(sentBack("Whole feedback."), wide: wide, height: 330)
                try toggle(vc)
                XCTAssertEqual(link(vc, part)?.title, title)
                XCTAssertNil(opened(vc, part))
                try press(vc, part)
                let content = try XCTUnwrap(opened(vc, part), part)
                XCTAssertEqual(link(vc, part)?.title, hide)
                for (other, _, _) in names where other != part { XCTAssertNil(opened(vc, other), "\(other) with \(part)") }

                // Right under its line, and scrolled into view.
                let line = try XCTUnwrap(sequence(first: try XCTUnwrap(link(vc, part)) as NSView, next: \.superview).first { $0 is QueueVerifiedLine })
                let siblings = try XCTUnwrap(line.superview as? NSStackView).arrangedSubviews
                XCTAssertTrue(siblings[try XCTUnwrap(siblings.firstIndex(of: line)) + 1] === content, part)
                let clip = try XCTUnwrap(content.enclosingScrollView).contentView
                XCTAssertGreaterThan(clip.bounds.minY, 0, part)
                let at = content.convert(content.bounds, to: clip)
                XCTAssertTrue(at.minY >= clip.bounds.minY - 1 && at.minY < clip.bounds.maxY, "\(part): \(at) in \(clip.bounds)")
                XCTAssertTrue(at.maxY <= clip.bounds.maxY + 1 || at.height > clip.bounds.height - 60, "\(part): \(at) in \(clip.bounds)")

                let said = labels(content), titles = SidebarPanelFixtures.all(content, NSButton.self).map(\.title)
                switch part {
                case "checks":
                    for check in ["build", "app", "queue", "queueui", "panel"] {
                        XCTAssertTrue(said.contains("\(check) · passed") && said.contains("\(check) ran\nok"), "\(said)")
                    }
                case "review":
                    XCTAssertEqual(said, ["Review 1 (\(Self.model)) · send it back · sent back by itself", "The first round's.",
                                          "Review 2 (\(Self.model)) · send it back · left for you", "Whole feedback."])
                case "evidence": XCTAssertEqual(titles, ["before.txt", "after.txt"])
                default: XCTAssertTrue(said.contains { $0.hasPrefix("Done, and committed.") }, "\(said)")
                }

                // A refresh keeps it open; the link again hides it.
                vc.model.refresh()
                layOut(vc)
                XCTAssertNotNil(opened(vc, part))
                try press(vc, part)
                XCTAssertNil(opened(vc, part))
                XCTAssertEqual(link(vc, part)?.title, title)
            }
        }
        // Why the checks failed is with them while they're open, not twice.
        let vc = open(failed, wide: false)
        func whys() -> Int { labels(drawer(vc)).filter { $0.hasPrefix("app: testTimes fails here") }.count }
        XCTAssertEqual(whys(), 1)
        try toggle(vc)
        XCTAssertEqual(whys(), 1)
        try press(vc, "checks")
        XCTAssertEqual(whys(), 1)
        XCTAssertTrue(labels(try XCTUnwrap(opened(vc, "checks"))).contains("testTimes failed"))
    }

    @MainActor
    private final class Opened: NSObject, QueuePanelDelegate {
        var files: [String] = []
        func queuePanel(openFile path: String) { files.append(path) }
        func queuePanel(openDiff worktree: String, base: String) {}
        func queuePanel(goToPane paneID: UUID) {}
        func queuePanel(openAgentIn directory: String, argv: [String], title: String) {}
        func queuePanel(openStackTab title: String, panes: [UUID]) -> Bool { false }
    }

    /// What the worker and the reviewer say they ran: lines in their own groups
    /// once it's open, as they wrote them, and nothing more while it's closed. A
    /// file one names opens as evidence does, while it's still there.
    func test_verifiedSaysWhatTheyRan() throws {
        for wide in [false, true] {
            let at = wide ? "full" : "sidebar", plain = open(approved(), wide: wide), vc = open(withClaims, wide: wide)
            let opened = Opened()
            vc.delegate = opened
            // Closed, it's as tall as without a list or a skipped check.
            XCTAssertEqual(try labels(row(vc)), ["How this was verified", "5 checks passed · reviewed by Neon · 2 files"])
            XCTAssertEqual(try drawerContent(vc).frame.height, try drawerContent(plain).frame.height)
            XCTAssertEqual(try card(vc).frame.height, try card(plain).frame.height)
            try shot(drawer(vc), vc, "claims-closed-\(at)", height: try drawerContent(vc).frame.height + 38)

            try toggle(vc)
            func lines(_ by: String) throws -> [String] { labels(try XCTUnwrap(named(drawer(vc), "queueVerified-\(by)"), by)) }
            XCTAssertEqual(try lines("cortland"), ["Cortland ran", "\u{2713}", "5 checks passed, 4 unchanged since last pass"])
            XCTAssertEqual(try lines("reviewer"), ["Reviewer", "\u{2713}", "\(Self.model) approved 5fb73d5", "\u{2022}", "The one new test, by itself: passed",
                                                   "\u{2022}", "before.txt against after.txt: [only](x) the times differ"])
            XCTAssertEqual(try lines("worker"), ["Worker reported", "\u{2022}", "2 files, and its report", "\u{2022}", "bin/test daemon: 674 passed",
                                                 "\u{2022}", "The drawer at 320 px: <b>nothing</b> cut off"])
            XCTAssertEqual(try lines("not_shown"), ["Not shown", "\u{2022}", "Worker: the new failure message was never seen failing",
                                                    "\u{2022}", "Reviewer: a restart in the middle of a step"])
            try shot(drawer(vc), vc, "claims-open-\(at)", height: try drawerContent(vc).frame.height + 38)

            for (n, file) in ["before.txt", "after.txt"].enumerated() {
                XCTAssertEqual(link(vc, "file:\(file)")?.title, "Open")
                try press(vc, "file:\(file)")
                XCTAssertEqual(opened.files.count, n + 1)
                XCTAssertEqual(opened.files.last, "/tmp/none/\(file)")
            }
            try press(vc, "checks")
            let output = labels(try XCTUnwrap(self.opened(vc, "checks")))
            XCTAssertTrue(output.contains("build · passed") && output.contains("queueui · unchanged"), "\(output)")
            try shot(drawer(vc), vc, "claims-open-output-\(at)", height: min(1500, try drawerContent(vc).frame.height + 38))

            // Its file gone since: the line stays, with nothing to open.
            let gone = open(withClaims.merging(["evidence": [] as [Any]]) { $1 }, wide: wide)
            try toggle(gone)
            XCTAssertTrue(try labels(row(gone)).contains("bin/test daemon: 674 passed"))
            XCTAssertNil(link(gone, "file:after.txt"))
        }
    }

    // MARK: - Past runs, and items with less to say

    func test_verifiedInPastRuns() throws {
        let item = approved(["state": "done", "accepted_by": "you", "reviewed_commit": Self.head, "checks_explain": [
            "status": "pass", "headline": "Checks passed on an earlier commit", "reason": "Moved.", "cleared": false, "current": false,
            "next": ["action": "recheck", "label": "Recheck"]] as [String: Any]])
        for wide in [false, true] {
            let vc = open(item, wide: wide, readOnly: true)
            XCTAssertEqual(labels(try row(vc)), ["How this was verified", "reviewed by Neon · 2 files"])
            let exceptions = try XCTUnwrap(named(drawer(vc), "queueFullWidth-queueDrawerExceptions"))
            XCTAssertEqual(labels(exceptions), ["Checks passed on an earlier commit", "Commits since 5fb73d5 are from a fix, not reviewed"], "and no next step")
            XCTAssertNil(named(drawer(vc), "queueFullWidth-queueDrawerVerdict"))
            try toggle(vc)
            XCTAssertTrue(labels(try row(vc)).contains("5 checks passed on 5fb73d5"))
            for part in ["checks", "review", "evidence", "report"] {
                try press(vc, part)
                XCTAssertNotNil(opened(vc, part), part)
            }
            XCTAssertTrue(labels(try XCTUnwrap(opened(vc, "review"))).contains(Self.signoff))
            let buttons = SidebarPanelFixtures.all(drawer(vc), NSButton.self).map(\.title)
            XCTAssertFalse(buttons.contains("Recheck") || buttons.contains("Accept"), "\(buttons)")
        }
    }

    func test_verifiedWithLessToSay() throws {
        // From an older cortlandd, which doesn't say how it was verified.
        func old(_ item: [String: Any], wide: Bool) -> QueuePanelViewController {
            let d = Daemon()
            d.items = [item]
            d.shown = item
            let vc = panel(d, wide: wide)
            vc.openDrawer("qrev1")
            layOut(vc)
            return vc
        }
        for wide in [false, true] {
            // Everything still opens; only the summary is missing.
            var vc = old(approved(["weakened_text": "Weakened tests: a skipped"]), wide: wide)
            XCTAssertTrue(labels(try card(vc)).contains("Checks passed · reviewed by Neon · +412 \u{2212}38 · opus"))
            XCTAssertEqual(labels(try row(vc)), ["How this was verified"])
            XCTAssertTrue(labels(drawer(vc)).contains("Weakened tests: a skipped"))
            try toggle(vc)
            for part in ["checks", "review", "evidence", "report"] {
                try press(vc, part)
                XCTAssertNotNil(opened(vc, part), part)
            }
            // No checks, with an empty list of exceptions, and with none at all.
            for told in [["summary": "", "exceptions": [] as [Any]], [:]] as [[String: Any]] {
                vc = old(["id": "qrev1", "title": "R", "state": "review", "checks": "none", "verification": told], wide: wide)
                XCTAssertTrue(labels(try card(vc)).contains { $0.hasPrefix("No checks in this repo") })
                XCTAssertNil(named(drawer(vc), "queueDrawerFold-verified"))
            }
            // Finished long ago: no review, then no report either.
            vc = old(["id": "qrev1", "title": "R", "state": "done", "checks": "pass", "report": "Did it."], wide: wide)
            XCTAssertNil(named(drawer(vc), "queueFullWidth-queueDrawerExceptions"))
            try toggle(vc)
            XCTAssertEqual(SidebarPanelFixtures.all(try row(vc), NSButton.self).map(\.title), ["Output", "Read report"])
            vc = open(["id": "qrev1", "title": "R", "state": "done", "checks": "pass", "accepted_by": "you"], wide: wide)
            XCTAssertEqual(labels(try row(vc)), ["How this was verified", "Checks passed"])
            try toggle(vc)
            XCTAssertTrue(labels(try row(vc)).contains("No report"))
            // Its review's text, from before each was kept.
            vc = open(approved(without: ["reviews"]), wide: wide)
            try toggle(vc)
            try press(vc, "review")
            XCTAssertEqual(labels(try XCTUnwrap(opened(vc, "review"))), ["\(Self.model): approved", Self.signoff])
            // Nothing was done yet: no row.
            vc = open(["id": "qrev1", "title": "R", "state": "draft", "spec": "Do it."], wide: wide)
            XCTAssertNil(named(drawer(vc), "queueDrawerFold-verified"))
        }
    }

    // MARK: - A stack's card

    func test_stackReadySaysItsExceptions() throws {
        func card(_ ready: [String: Any], wide: Bool) throws -> [String] {
            let d = Daemon()
            d.items = stackItems.map { Self.any(Queue.toJSON($0)) }
            d.stacks = [["id": "sone1", "title": "Step times", "items": stackItems.map(\.id), "ready": ready]]
            return labels(try self.card(panel(d, wide: wide)))
        }
        func ready(_ change: (inout [QueueItem]) -> Void) -> [String: Any] {
            var items = stackItems
            change(&items)
            var r = QueueStackReady()
            r.phases = items.map(\.id)
            return Self.any(Queue.stackReadyJSON(r, items: items, reviewMode: "suggest"))
        }
        for wide in [false, true] {
            var said = try card(ready { $0[1].reviewedCommit = Self.head }, wide: wide)
            XCTAssertEqual(said.suffix(2), ["Phase 2: Commits since 5fb73d5 are from a fix, not reviewed", "Phase 2: Uncommitted changes left in its worktree"])
            XCTAssertTrue(said.contains("3 phases accepted"), "its line doesn't count them again: \(said)")
            XCTAssertFalse(said.contains { $0.contains("Agent approved it") || $0.contains("Accepted. Each step") }, "\(said)")
            // One that every phase has is said once.
            said = try card(ready { items in for i in items.indices { items[i].checks = "none" } }, wide: wide)
            XCTAssertEqual(said.suffix(2), ["No checks in this repo", "Phase 2: Uncommitted changes left in its worktree"])
            // From an older cortlandd, whose phases have none.
            var old = ready { _ in }
            old["phases"] = stackItems.map { ["id": $0.id] }
            said = try card(old, wide: wide)
            XCTAssertEqual(said.last, "Phase 2 · Say how long each step took: uncommitted changes")
        }
    }
}
