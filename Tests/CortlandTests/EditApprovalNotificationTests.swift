import AppKit
import XCTest
@testable import Cortland

/// The notification for an agent's edit that waits for approval: when it goes
/// out, what it says beside the pane's "needs input", and what a click shows.
@MainActor
final class EditApprovalNotificationTests: XCTestCase {
    private final class Host: NotificationCoordinatorHost {
        var panes: Set<UUID> = []
        var clicks: [String] = []
        func notificationTabTitle(forPane paneID: UUID) -> String? { panes.contains(paneID) ? "tab" : nil }
        func focusPaneFromNotification(paneID: UUID) { clicks.append("pane \(paneID)") }
        func showApprovalsFromNotification() { clicks.append("approvals") }
        func showQueueItemFromNotification(paneID: UUID?, root: String, item: String) {}
    }

    private let terminal = TerminalViewController(config: Config())
    private let host = Host()
    private let queue = ApprovalQueue()

    private func coordinator(enabled: Bool = true, needsInput: Bool = true) -> NotificationCoordinator {
        _ = NSApplication.shared
        var config = NotificationsConfig()
        config.enabled = enabled
        config.needsInput = needsInput
        config.finished = true
        config.backgroundGraceSeconds = 0
        return NotificationCoordinator(host: host, config: config, approvals: queue)
    }

    private func pane() -> PaneModel {
        let pane = PaneModel()
        host.panes.insert(pane.id)
        return pane
    }

    @discardableResult
    private func edit(_ path: String, in paneID: UUID?) -> UUID {
        queue.enqueue(paneID: paneID, path: path, old: "", new: "x") { _ in }
    }

    private func set(_ pane: PaneModel, _ state: AgentState) {
        pane.terminalDidDetectAgentState(terminal, state: state)
    }

    private func editShown(_ file: String) -> NotificationCoordinator.Shown {
        .init(trigger: .needsInput, title: "Agent waiting for edit approval", body: file, isEdit: true)
    }

    func test_editApprovalNotificationFollowsTheSettings() {
        let off = coordinator(enabled: false), noNeedsInput = coordinator(needsInput: false), on = coordinator()

        // The edit first, then the agent's "needs input".
        let first = pane()
        edit("/repo/a.swift", in: first.id)
        XCTAssertEqual(on.shown, [first.id.uuidString: editShown("a.swift")])
        set(first, .ready)
        XCTAssertEqual(on.shown, [first.id.uuidString: editShown("a.swift")])

        // The other way around.
        let second = pane()
        set(second, .ready)
        XCTAssertEqual(on.shown[second.id.uuidString]?.title, "Agent waiting for input")
        edit("/repo/b.swift", in: second.id)
        XCTAssertEqual(on.shown, [first.id.uuidString: editShown("a.swift"), second.id.uuidString: editShown("b.swift")])
        XCTAssertEqual(off.shown, [:])
        XCTAssertEqual(noNeedsInput.shown, [:])

        // Another event in the pane doesn't take its place while the edit waits.
        set(second, .done)
        XCTAssertEqual(on.shown[second.id.uuidString], editShown("b.swift"))

        // The agent works again, and the pane closes.
        set(first, .working)
        XCTAssertEqual(on.shown, [second.id.uuidString: editShown("b.swift")])
        NotificationCenter.default.post(name: .paneDidClose, object: second)
        XCTAssertEqual(on.shown, [:])
    }

    func testAClickShowsThePaneOrTheAgentsPanel() {
        let coordinator = coordinator()
        let here = pane(), elsewhere = UUID()
        edit("/repo/a.swift", in: here.id)
        edit("/repo/b.swift", in: elsewhere)
        edit("/repo/c.swift", in: nil)
        XCTAssertEqual(coordinator.shown, [here.id.uuidString: editShown("a.swift"), elsewhere.uuidString: editShown("b.swift"),
                                           "edit": editShown("c.swift")])
        coordinator.clicked(identifier: here.id.uuidString, queueRoot: nil, isEdit: true)
        coordinator.clicked(identifier: elsewhere.uuidString, queueRoot: nil, isEdit: true)
        coordinator.clicked(identifier: "edit", queueRoot: nil, isEdit: true)
        XCTAssertEqual(host.clicks, ["pane \(here.id)", "approvals", "approvals"])
        XCTAssertEqual(coordinator.shown, [:])
    }

    func testGoneWhenThePersonComesBackOrNoEditWaits() {
        let coordinator = coordinator()
        // An agent with no pane here never says that it works again.
        let elsewhere = UUID()
        let one = edit("/repo/a.swift", in: elsewhere), two = edit("/repo/b.swift", in: elsewhere)
        XCTAssertEqual(coordinator.shown, [elsewhere.uuidString: editShown("b.swift")])
        queue.withdraw(id: one)
        XCTAssertEqual(coordinator.shown, [elsewhere.uuidString: editShown("b.swift")])
        queue.withdraw(id: two)
        XCTAssertEqual(coordinator.shown, [:])

        edit("/repo/c.swift", in: elsewhere)
        XCTAssertEqual(coordinator.shown.count, 1)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertEqual(coordinator.shown, [:])
    }
}
