import AppKit
import XCTest
@testable import Cortland

/// An agent state worked out on reopening a session shows, without alerting.
@MainActor
final class RecoveredAgentStateTests: XCTestCase {
    private final class Host: NotificationCoordinatorHost {
        func notificationTabTitle(forPane paneID: UUID) -> String? { "tab" }
        func focusPaneFromNotification(paneID: UUID) {}
        func showApprovalsFromNotification() {}
        func showQueueItemFromNotification(paneID: UUID?, root: String, item: String) {}
    }

    private let terminal = TerminalViewController(config: Config())

    func testNoDockBounce() throws {
        for state in [AgentState.ready, .done] {
            let pane = PaneModel()
            var alerts: [Bool] = []
            let token = NotificationCenter.default.addObserver(forName: .paneAgentStateChanged, object: pane, queue: nil) { note in
                nonisolated(unsafe) let note = note  // posted on the main thread
                MainActor.assumeIsolated { alerts.append(MainWindowController.alerts(note, to: state)) }
            }
            defer { NotificationCenter.default.removeObserver(token) }
            pane.terminalDidRecoverAgentState(terminal, state: state)
            pane.terminalDidDetectAgentState(terminal, state: state)
            XCTAssertEqual(alerts, [false, true])
        }
        XCTAssertFalse(MainWindowController.alerts(to: .working))
    }

    func testNoSystemNotification() {
        _ = NSApplication.shared
        var config = NotificationsConfig()
        config.enabled = true
        config.needsInput = true
        config.finished = true
        config.backgroundGraceSeconds = 0
        let host = Host()
        let coordinator = NotificationCoordinator(host: host, config: config)
        for (state, trigger) in [(AgentState.ready, NotificationTrigger.needsInput), (.done, .finished)] {
            let recovered = PaneModel(), live = PaneModel()
            recovered.terminalDidRecoverAgentState(terminal, state: state)
            XCTAssertNil(coordinator.delivered[recovered.id.uuidString])
            recovered.terminalDidDetectAgentState(terminal, state: state)
            XCTAssertNil(coordinator.delivered[recovered.id.uuidString], "it was so already")
            live.terminalDidDetectAgentState(terminal, state: state)
            XCTAssertEqual(coordinator.delivered[live.id.uuidString], trigger)
        }
    }
}
