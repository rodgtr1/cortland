import Cocoa
import XCTest
@testable import Cortland

/// Preferences > Agents > Work queue: `[queue] enabled`.
@MainActor
final class PreferencesQueueTests: XCTestCase {
    private let title = "Run queued specs as agent tasks, checked and reviewed by another model"

    private func agentsTab(_ preferences: PreferencesWindowController) throws -> NSView {
        let tabs = try XCTUnwrap(preferences.window?.contentViewController as? NSTabViewController)
        return try XCTUnwrap(tabs.tabViewItems.first { $0.label == "Agents" }?.viewController?.view)
    }

    private func checkbox(_ config: Config) throws -> NSButton.StateValue {
        let preferences = PreferencesWindowController(config: config)
        defer { preferences.close() }
        let buttons = SidebarPanelFixtures.all(try agentsTab(preferences), NSButton.self)
        return try XCTUnwrap(buttons.first { $0.title == title }).state
    }

    func testPreferencesShowsTheQueueSetting() throws {
        var config = Config()
        XCTAssertEqual(try checkbox(config), .on, "default")
        config.queue = nil
        XCTAssertEqual(try checkbox(config), .on, "no section")
        config.queue = QueueConfig(enabled: false)
        XCTAssertEqual(try checkbox(config), .off)
    }

    func testSwitchingKeepsTheOtherQueueKeys() {
        var config = Config()
        var queue = QueueConfig()
        queue.maxRunning = 4
        queue.retainDays = 0
        config.queue = queue
        PreferencesWindowController.settingQueueEnabled(false, in: &config)
        XCTAssertFalse(config.queueEnabled)
        PreferencesWindowController.settingQueueEnabled(true, in: &config)
        XCTAssertEqual(config.queue, queue)

        config.queue = nil
        PreferencesWindowController.settingQueueEnabled(false, in: &config)
        XCTAssertEqual(config.queue, QueueConfig(enabled: false))
    }
}
