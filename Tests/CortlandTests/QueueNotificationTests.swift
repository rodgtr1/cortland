import AppKit
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandTelemetryCore
import XCTest
@testable import Cortland

/// The notification for a queue item that needs the person: its wording, what
/// it's keyed by, when it goes out, and what a click shows.
@MainActor
final class QueueNotificationTests: XCTestCase {
    private final class Host: NotificationCoordinatorHost, AutomationHost {
        var shown: [String] = []
        func notificationTabTitle(forPane paneID: UUID) -> String? { nil }
        func focusPaneFromNotification(paneID: UUID) { shown.append("pane \(paneID)") }
        func showApprovalsFromNotification() {}
        func showQueueItemFromNotification(paneID: UUID?, root: String, item: String) {
            shown.append("queue item \(paneID?.uuidString ?? "-") \(root) \(item)")
        }

        var automationTabs: [TabModel] { [] }
        var activeAutomationTabID: UUID? { nil }
        var telemetryRates: [String: TelemetryRate] { [:] }
        func automationSplitController(forTab tabID: UUID) -> PaneSplitController? { nil }
        func automationCreateNewTab(workingDirectory: String?) {}
        func automationOpenFile(_ url: URL) {}
        func automationSetActiveTabAgentState(_ state: AgentState) {}
        var shouldAutoApproveEdits: Bool { false }
        var approvalConfig: ApprovalConfig { ApprovalConfig() }
        var automationWindow: NSWindow? { nil }
        func workingDirectory(forPane paneID: UUID?) -> String? { nil }
    }

    private let host = Host()
    private let pane = UUID()

    private func needs(kind: String? = nil, state: String = "blocked", pane: String? = nil) -> [String: JSONValue] {
        var o: [String: JSONValue] = ["id": .string("q1abc"), "title": .string("Add a flag"), "state": .string(state),
                                      "reason": .string("Which name?"), "repo": .string("app")]
        if let kind { o["kind"] = .string(kind) }
        if let pane { o["pane"] = .string(pane) }
        return o
    }

    private func notifications(enabled: Bool = true, needsInput: Bool = true) -> NotificationCoordinator {
        _ = NSApplication.shared
        var config = NotificationsConfig()
        config.enabled = enabled
        config.needsInput = needsInput
        config.backgroundGraceSeconds = 60  // needs-input doesn't wait it out
        return NotificationCoordinator(host: host, config: config)
    }

    /// cortlandd's event, through the app's handler for it.
    private func send(_ needs: [String: JSONValue]?) {
        var event: [String: JSONValue] = ["kind": .string("queue"), "root": .string("/repo/app")]
        if let needs { event["needs"] = .object(needs) }
        AutomationCoordinator(host: host).handleDaemonStateEvent(event)
    }

    func testTitleAndBody() throws {
        let cases: [(kind: String?, state: String, title: String)] = [
            ("question", "blocked", "Queue: q1abc asks you"),
            ("review", "review", "Queue: q1abc is yours to review"),
            ("reviewer_prompt", "review", "Queue: q1abc's reviewer waits at a prompt"),
            (nil, "stale", "Queue: q1abc is stale"),
            (nil, "review", "Queue: q1abc was stopped"),
            ("exit", "review", "Queue: q1abc was stopped"),
            ("prompt", "blocked", "Queue: q1abc needs you"),
            ("limit", "blocked", "Queue: q1abc needs you"),
            (nil, "blocked", "Queue: q1abc needs you"),
        ]
        for c in cases {
            let need = try XCTUnwrap(QueueNeed(needs(kind: c.kind, state: c.state)))
            XCTAssertEqual(need.title, c.title)
            XCTAssertEqual(need.body, "Add a flag\nWhich name?")
        }
    }

    func testKeyedByTheWorkersPaneElseTheItem() {
        let coordinator = notifications()
        send(needs(kind: "question", pane: pane.uuidString.lowercased()))
        XCTAssertEqual(coordinator.delivered, [pane.uuidString: .needsInput])
        send(needs(kind: "review", state: "review"))
        XCTAssertEqual(coordinator.delivered, [pane.uuidString: .needsInput, "queue:q1abc": .needsInput])
    }

    func testReadyForAPRIsNamedByItsTitleAndKeyedByItsId() throws {
        func ready(_ kind: String, id: String, prUrl: String? = nil) -> [String: JSONValue] {
            var o: [String: JSONValue] = ["kind": .string(kind), "id": .string(id), "title": .string("Search"),
                                          "state": .string("done"), "reason": .string("Accepted.")]
            if let prUrl { o["pr_url"] = .string(prUrl) }
            return o
        }
        let cases: [(needs: [String: JSONValue], title: String, identifier: String)] = [
            (ready("stack_ready", id: "s1abc"), "Queue: stack Search is ready for a PR", "queue:s1abc"),
            (ready("loose_ready", id: "q1abc", prUrl: ""), "Queue: Search is ready for a PR", "queue:q1abc"),
            (ready("loose_ready", id: "q1abc", prUrl: "https://github.com/o/r/pull/56"),
             "Queue: Search has a fix to push to its PR", "queue:q1abc"),
        ]
        for c in cases {
            let need = try XCTUnwrap(QueueNeed(c.needs))
            XCTAssertEqual(need.title, c.title)
            XCTAssertEqual(need.body, "Accepted.")
            XCTAssertEqual(need.identifier, c.identifier)
        }
        let coordinator = notifications()
        send(cases[0].needs)
        XCTAssertEqual(coordinator.delivered, ["queue:s1abc": .needsInput])
    }

    func testAQueueThatOnlyChangedSaysNothing() {
        let coordinator = notifications()
        send(nil)
        XCTAssertEqual(coordinator.delivered, [:])
    }

    func testTheSettingsTurnItOff() {
        let off = notifications(enabled: false), noNeedsInput = notifications(needsInput: false)
        send(needs(kind: "question"))
        XCTAssertEqual(off.delivered, [:])
        XCTAssertEqual(noNeedsInput.delivered, [:])
    }

    func testWithdrawnWhenThePersonComesBack() {
        let coordinator = notifications()
        send(needs(kind: "question", pane: pane.uuidString))
        send(needs(kind: "review"))
        XCTAssertEqual(coordinator.delivered.count, 2)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertEqual(coordinator.delivered, [:])
    }

    func testAClickShowsThePaneOrTheQueue() {
        let coordinator = notifications()
        send(needs(kind: "question", pane: pane.uuidString))
        coordinator.clicked(identifier: pane.uuidString, queueRoot: "/repo/app", queueItem: "q1abc")
        coordinator.clicked(identifier: "queue:q1abc", queueRoot: "/repo/app", queueItem: "q1abc")
        coordinator.clicked(identifier: pane.uuidString, queueRoot: nil)
        XCTAssertEqual(host.shown, ["queue item \(pane) /repo/app q1abc", "queue item - /repo/app q1abc", "pane \(pane)"])
        XCTAssertEqual(coordinator.delivered, [:])
    }
}
