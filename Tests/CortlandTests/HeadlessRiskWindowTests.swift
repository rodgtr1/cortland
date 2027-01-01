import AppKit
import CortlandCore
import CortlandDaemonProtocol
import XCTest
@testable import Cortland

/// The window's side of cortlandd's risky change alarm: what it's told of a
/// worker with no pane, the worker's inbox row, and ignoring a warning.
@MainActor
final class HeadlessRiskWindowTests: XCTestCase {
    typealias D = AgentDashboardViewController

    private let pane = UUID()
    private var folder: URL!
    private var center: RiskCenter!
    private var list = HeadlessWorkers()
    private var sent: [[String: JSONValue]] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("risk-window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        center = RiskCenter(store: RiskIgnoreStore(path: folder.appendingPathComponent("ignores.json").path))
        center.connect { [weak self] in self?.sent.append($0) }
        list = HeadlessWorkers()
        sent = []
    }

    override func tearDown() async throws {
        RiskCenter.shared.disconnect()
        try? FileManager.default.removeItem(at: folder)
    }

    private var id: JSONValue { .string(pane.uuidString.lowercased()) }

    private func finding(_ rule: String, _ path: String, _ message: String, line: Int = 0) -> RiskFinding {
        var f = RiskScan.scan([RiskChange(path: path, status: .added, diff: "")]).findings.first
            ?? RiskScan.scan([RiskChange(path: "Jenkinsfile", status: .added, diff: "")]).findings[0]
        (f.rule, f.path, f.message, f.line, f.fingerprint) = (rule, path, message, line, rule + path)
        return f
    }

    /// `risk` as cortlandd tells it.
    private func risk(_ findings: [RiskFinding]) -> [String: JSONValue] {
        let from = RiskAlarm(store: RiskIgnoreStore(path: folder.appendingPathComponent("none.json").path))
        from.turnEnded(key: "s1", scan: RiskTurnScan(root: "/tmp/proj", commit: "c1", findings: findings))
        return from.save("s1") ?? [:]
    }

    private var stripe: RiskFinding { finding("secret-stripe", "pay.ts", "possible Stripe key in pay.ts:14", line: 14) }
    private var ci: RiskFinding { finding("ci-config", "Jenkinsfile", "CI file added: Jenkinsfile") }

    private func tell(_ event: [String: JSONValue], here: Set<UUID> = []) {
        _ = list.apply(event, here: here)
        center.apply(event, headless: list, here: here)
    }

    private func open() {
        tell(["kind": .string("session_opened"), "sessionId": .string("s1"), "paneId": id,
              "meta": .object(["paneId": id, "headless": .bool(true), "cwd": .string("/tmp/proj"), "name": .string("builder")])])
    }

    private func warn(_ findings: [RiskFinding], here: Set<UUID> = []) {
        tell(["kind": .string("risk_warnings"), "sessionId": .string("s1"), "paneId": id, "risk": .object(risk(findings))], here: here)
    }

    private var messages: [String] { center.warnings(paneID: pane).map(\.finding.message) }

    // MARK: - What cortlandd tells

    func testAnEventReplacesWhatWasKnown() {
        warn([stripe])
        XCTAssertEqual(messages, [], "not one of the list's")
        open()
        warn([stripe, ci])
        XCTAssertEqual(messages, [stripe.message, ci.message])
        XCTAssertEqual(center.summary(paneID: pane)?.more, 1)
        warn([ci])
        XCTAssertEqual(messages, [ci.message])
        tell(["kind": .string("session_closed"), "sessionId": .string("s1"), "paneId": id])
        XCTAssertEqual(messages, [])
    }

    func testTheRowStaysWhileCortlanddKeepsAnEndedWorker() {
        open()
        warn([stripe])
        tell(["kind": .string("session_exited"), "sessionId": .string("s1"), "paneId": id, "kept": .bool(true)])
        XCTAssertEqual(list[pane]?.ended, true)
        XCTAssertTrue(list.running.isEmpty, "not asked about at quit")
        XCTAssertEqual(messages, [stripe.message])
        // Its view's pane closing drops nothing.
        center.paneClosed(pane)
        XCTAssertEqual(messages, [stripe.message])
        tell(["kind": .string("session_exited"), "sessionId": .string("s1"), "paneId": id])
        XCTAssertNil(list[pane])
        XCTAssertEqual(messages, [])
    }

    func testTheAttachSnapshotCarriesThem() {
        func entry(kept: Bool) -> [String: JSONValue] {
            var entry: [String: JSONValue] = [
                "paneId": id, "headless": .bool(true), "exited": .bool(true),
                "meta": .object(["paneId": id, "headless": .bool(true)]), "risk": .object(risk([stripe])),
            ]
            if kept { entry["kept"] = .bool(true) }
            return ["s1": .object(entry)]
        }
        list.load(sessions: entry(kept: true), here: [])
        center.load(sessions: entry(kept: true), headless: list)
        XCTAssertEqual(list[pane]?.ended, true)
        XCTAssertEqual(messages, [stripe.message])
        list.load(sessions: entry(kept: false), here: [])
        center.load(sessions: entry(kept: false), headless: list)
        XCTAssertNil(list[pane])
        XCTAssertEqual(messages, [])
    }

    func testKeptAsATabItsWarningsAreTheWindows() {
        open()
        warn([stripe])
        list.remove(paneID: pane)
        center.keptHere(pane)
        XCTAssertEqual(messages, [stripe.message])
        // A scan that was under way: added to them.
        warn([ci], here: [pane])
        XCTAssertEqual(Set(messages), [stripe.message, ci.message])
        XCTAssertEqual(pushed, [stripe.message, ci.message], "cortlandd keeps them all")
        sent = []
        center.recheck(paneID: pane)
        XCTAssertTrue(sent.isEmpty, "cortlandd has nothing to look at")
    }

    // MARK: - This window's own panes

    /// What cortlandd was last sent of the pane's warnings; nil when nothing.
    private var pushed: Set<String>? {
        guard let last = sent.last(where: { $0["kind"]?.stringValue == "risk_warnings" }),
              last["sessionId"]?.stringValue == "s1", last["paneId"] == id else { return nil }
        return Set((last["risk"]?.objectValue?["warnings"]?.arrayValue ?? []).compactMap { $0.objectValue?["message"]?.stringValue })
    }

    private func load(_ findings: [RiskFinding]?) {
        var entry: [String: JSONValue] = ["paneId": id]
        if let findings { entry["risk"] = .object(risk(findings)) }
        center.load(sessions: ["s1": .object(entry)], headless: list)
    }

    private func turn(_ commit: String, _ findings: [RiskFinding]) {
        center.alarm.turnEnded(key: pane.uuidString, scan: RiskTurnScan(root: "/tmp/proj", commit: commit, findings: findings))
    }

    func testAPanesWarningsGoToCortlanddAndComeBack() {
        load([stripe])
        XCTAssertEqual(messages, [stripe.message])
        turn("c2", [ci])
        XCTAssertEqual(pushed, [stripe.message, ci.message])
        // Attached again: what this window found since is newer.
        center.disconnect()
        turn("c3", [finding("git-hook", "pre-push", "git hook added: pre-push")])
        center.connect { [weak self] in self?.sent.append($0) }
        sent = []
        load([stripe])
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(pushed?.count, 3)
        // Closed: gone here, and nothing more is said of it.
        sent = []
        center.paneClosed(pane)
        XCTAssertEqual(messages, [])
        XCTAssertTrue(sent.isEmpty)
    }

    /// Found before cortlandd answered: added to what it kept.
    func testTheFirstSnapshotIsAddedToWhatWasFound() {
        turn("c2", [ci])
        XCTAssertNil(pushed)
        load([stripe])
        XCTAssertEqual(Set(messages), [stripe.message, ci.message])
        XCTAssertEqual(pushed, [stripe.message, ci.message])
    }

    func testAPaneKeepsItsWarningsAfterItsProgramEnds() {
        tell(["kind": .string("session_opened"), "sessionId": .string("s0"), "paneId": id, "meta": .object(["paneId": id])], here: [pane])
        turn("c1", [ci])
        XCTAssertEqual(sent.last?["sessionId"]?.stringValue, "s0")
        for kind in ["session_exited", "session_closed"] {
            tell(["kind": .string(kind), "sessionId": .string("s0"), "paneId": id], here: [pane])
        }
        XCTAssertEqual(messages, [ci.message])
        sent = []
        turn("c2", [stripe])
        XCTAssertTrue(sent.isEmpty, "no session to keep them with")
        // Another program in the same pane.
        tell(["kind": .string("session_opened"), "sessionId": .string("s1"), "paneId": id, "meta": .object(["paneId": id])], here: [pane])
        XCTAssertEqual(pushed, [stripe.message, ci.message])
    }

    /// It may not be in a tab yet, but it's one cortlandd told of.
    func testAScanWithNothingAttachedIsAddedToAPanes() {
        load([stripe])
        warn([ci])
        XCTAssertEqual(Set(messages), [stripe.message, ci.message])
        XCTAssertEqual(pushed, [stripe.message, ci.message])
    }

    func testATurnThatBeginsIsToldOnlyOfItsOwnPanes() {
        var baseline = RiskBaseline()
        baseline.commit = "c1"
        let at = Date(timeIntervalSince1970: 1_798_000_000.5)
        center.turnStarted(paneID: pane, at: at, baseline: baseline)
        XCTAssertTrue(sent.isEmpty, "no session")
        load(nil)
        center.turnStarted(paneID: pane, at: at, baseline: baseline)
        XCTAssertEqual(sent.last, ["kind": .string("risk_turn"), "sessionId": .string("s1"), "turn": .object([
            "state": .string("working"), "startedAtMs": .number(1_798_000_000_500), "baseline": RiskJSON.encode(baseline),
        ])])
        // A worker with no pane is cortlandd's.
        open()
        sent = []
        center.turnStarted(paneID: pane, at: at, baseline: baseline)
        XCTAssertTrue(sent.isEmpty)
    }

    func testAReleasedTurnIsTakenUpOnce() {
        var baseline = RiskBaseline()
        baseline.commit = "c1"
        let released: [String: JSONValue] = ["kind": .string("turn_released"), "sessionId": .string("s1"), "paneId": id,
                                             "baseline": RiskJSON.encode(baseline)]
        tell(released, here: [pane])
        XCTAssertEqual(RiskBaselines.shared.takeUp(paneID: pane), baseline)
        XCTAssertNil(RiskBaselines.shared.takeUp(paneID: pane))
        // Nothing connects a remote window, or one whose cortlandd lacks the alarm.
        center.disconnect()
        tell(released, here: [pane])
        XCTAssertNil(RiskBaselines.shared.takeUp(paneID: pane))
    }

    func testNothingIsSentWithTheAlarmOff() {
        load([stripe])
        sent = []
        center.alarm.setEnabled(false)
        XCTAssertTrue(sent.isEmpty)
        center.alarm.setEnabled(true)
        XCTAssertEqual(pushed, [stripe.message])
    }

    // MARK: - Ignoring

    func testIgnoringAsksCortlanddAndWaitsForItsAnswer() {
        open()
        warn([stripe, ci])
        var answers: [String?] = []
        center.ignore(paneID: pane, fingerprint: stripe.fingerprint, scope: .file) { answers.append($0) }
        XCTAssertEqual(sent.last?["kind"]?.stringValue, "risk_ignore")
        XCTAssertEqual(sent.last?["sessionId"]?.stringValue, "s1")
        XCTAssertEqual(sent.last?["id"]?.stringValue, stripe.fingerprint)
        XCTAssertEqual(sent.last?["scope"]?.stringValue, "file")
        XCTAssertTrue(answers.isEmpty)
        XCTAssertEqual(messages.count, 2, "there until it's saved")
        let request = sent.last?["request"] ?? .null
        tell(["kind": .string("risk_answer"), "request": request, "error": .string("disk full")])
        XCTAssertEqual(answers, ["disk full"])
        XCTAssertEqual(messages.count, 2)
        center.ignore(paneID: pane, fingerprint: stripe.fingerprint, scope: .file) { answers.append($0) }
        warn([ci])
        tell(["kind": .string("risk_answer"), "request": sent.last?["request"] ?? .null])
        XCTAssertEqual(answers, ["disk full", nil])
        XCTAssertEqual(messages, [ci.message])
        center.recheck(paneID: pane)
        XCTAssertEqual(sent.last, ["kind": .string("risk_recheck"), "sessionId": .string("s1")])
    }

    func testIgnoringSaysWhenNoAnswerComes() {
        open()
        warn([stripe])
        center.answerTimeout = 0.1
        var answers: [String?] = []
        center.ignore(paneID: pane, fingerprint: stripe.fingerprint, scope: .warning) { answers.append($0) }
        RunLoop.main.run(until: Date() + 0.4)
        XCTAssertEqual(answers.count, 1)
        XCTAssertNotNil(answers.first ?? nil)
        XCTAssertEqual(messages, [stripe.message])
        // The connection goes first: said once.
        center.answerTimeout = 8
        center.ignore(paneID: pane, fingerprint: stripe.fingerprint, scope: .warning) { answers.append($0) }
        center.disconnect()
        XCTAssertEqual(answers.count, 2)
        XCTAssertNotNil(answers.last ?? nil)
    }

    func testIgnoringAPanesOwnTellsCortlandd() throws {
        center.turnEnded(paneID: pane, scan: RiskTurnScan(root: folder.path, commit: "c1", findings: [ci]))
        var answers: [String?] = []
        center.ignore(paneID: pane, fingerprint: ci.fingerprint, scope: .warning) { answers.append($0) }
        XCTAssertEqual(answers, [nil])
        XCTAssertEqual(messages, [])
        XCTAssertEqual(sent.last, ["kind": .string("risk_ignores_changed")])
        let kept = try XCTUnwrap(center.ignored().0.first)
        sent = []
        XCTAssertNil(center.removeIgnored(repository: kept.repository, id: kept.ignore.id))
        XCTAssertEqual(sent, [["kind": .string("risk_ignores_changed")]])
    }

    /// Without `risk_alarm`, or in a remote window, nothing connects it.
    func testNothingIsTakenOrSentWithoutTheCapability() {
        center.disconnect()
        open()
        warn([stripe])
        XCTAssertEqual(messages, [])
        center.recheck(paneID: pane)
        XCTAssertTrue(sent.isEmpty)
    }

    // MARK: - The row and the badge

    private func worker(_ name: String, _ state: AgentState, minutesAgo: Double) -> HeadlessWorker {
        var w = HeadlessWorker(paneID: UUID(), sessionID: name, cwd: "/tmp/orchard")
        w.name = name
        w.state = state
        w.stateChangedAt = Date(timeIntervalSinceNow: -60 * minutesAgo)
        return w
    }

    func testAWorkerWithAWarningMovesUpAndCounts() {
        let plain = worker("plain", .done, minutesAgo: 9), risky = worker("risky", .done, minutesAgo: 1)
        let weak = worker("weak", .done, minutesAgo: 1)
        let summary = RiskRowSummary(text: stripe.message, more: 2, counts: true)
        let rows = AgentInbox.sort(D.rows(tabs: [], held: [], files: TurnChangedFilesStore(),
                                          headless: [plain, weak, risky].map { D.HeadlessEntry(worker: $0, viewing: false) },
                                          risks: [risky.paneID: summary,
                                                  weak.paneID: RiskRowSummary(text: "tests weakened", more: 0, counts: false)]))
        XCTAssertEqual(rows.first?.paneID, risky.paneID)
        XCTAssertEqual(rows.first?.risk, summary)
        XCTAssertEqual(D.riskText(summary), "⚠ possible Stripe key in pay.ts:14  ·  +2 more")
        XCTAssertGreaterThan(D.rowHeight(rows[0]), D.rowHeight(rows.first { $0.paneID == plain.paneID }!))
        XCTAssertEqual(AgentInbox.headlessNeedsYou([plain, weak, risky]), 0)
        XCTAssertEqual(AgentInbox.headlessNeedsYou([plain, weak, risky], risky: [risky.paneID]), 1)
    }

    private final class Host: AgentDashboardDelegate {
        var headless: [D.HeadlessEntry] = []
        func agentDashboardTabs(_ dashboard: D) -> [TabModel] { [] }
        func agentDashboardHeadless(_ dashboard: D) -> [D.HeadlessEntry] { headless }
        func agentDashboard(_ dashboard: D, didSelectPane paneID: UUID) {}
        func agentDashboard(_ dashboard: D, didRequestTurnChangesIn repositoryPath: String, followingPane paneID: UUID,
                            focusedFilePath: String?) {}
        func agentDashboard(_ dashboard: D, showRiskyChangeIn root: String, path: String, line: Int, followingPane paneID: UUID) {}
    }

    /// The panel as drawn, saved to a temporary folder to look at.
    func testThePanelShowsTheWarningLine() throws {
        let risky = worker("Add checkout", .done, minutesAgo: 4)
        let paneID = JSONValue.string(risky.paneID.uuidString.lowercased())
        list.load(sessions: ["w1": .object(["paneId": paneID, "headless": .bool(true),
                                            "meta": .object(["paneId": paneID, "headless": .bool(true)])])], here: [])
        RiskCenter.shared.connect { _ in }
        RiskCenter.shared.apply(["kind": .string("risk_warnings"), "sessionId": .string("w1"), "paneId": paneID,
                                 "risk": .object(risk([stripe, ci, finding("git-hook", "pre-push", "git hook added: pre-push")]))],
                                headless: list, here: [])
        let host = Host(), vc = D()
        host.headless = [worker("Write the docs", .working, minutesAgo: 2), risky, worker("Tidy up", .done, minutesAgo: 9)]
            .map { D.HeadlessEntry(worker: $0) }
        vc.delegate = host
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = vc
        window.setContentSize(NSSize(width: 340, height: 300))
        vc.reload()
        try save(vc.view, "row")
        let texts = labels(vc.view)
        XCTAssertTrue(texts.contains("⚠ possible Stripe key in pay.ts:14  ·  +2 more"), "\(texts)")

        let panel = RiskWarningsPanel(paneID: risky.paneID, agentName: "Add checkout")
        panel.show(over: window)
        let shown = try XCTUnwrap(window.childWindows?.first?.contentView)
        window.childWindows?.first?.appearance = NSAppearance(named: .darkAqua)
        try save(shown, "panel")
        XCTAssertTrue(labels(shown).contains { $0.contains("git hook added: pre-push") }, "\(labels(shown))")
        panel.close()
        window.close()
    }

    private func labels(_ view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
    }

    private func save(_ view: NSView, _ name: String) throws {
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.02)
        }
        view.wantsLayer = true
        if view.layer?.backgroundColor == nil { view.layer?.backgroundColor = AppTheme.sidebarBackground.cgColor }
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-headless-risk")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent(name + ".png"))
    }
}
