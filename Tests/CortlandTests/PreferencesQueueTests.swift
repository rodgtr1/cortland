import Cocoa
import XCTest
@testable import Cortland

/// Preferences > Agents > Work queue: `[queue] enabled`, `max_running` and `review`.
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

    // MARK: - Items at once, and after the verdict

    private struct Controls {
        let checkbox: NSButton
        let slider: NSSlider
        let count: NSTextField
        let review: NSPopUpButton
    }

    private func controls(_ preferences: PreferencesWindowController) throws -> Controls {
        let tab = try agentsTab(preferences)
        let sliders = SidebarPanelFixtures.all(tab, NSSlider.self)
        XCTAssertEqual(sliders.count, 1)
        let slider = try XCTUnwrap(sliders.first)
        tab.layoutSubtreeIfNeeded()
        return Controls(
            checkbox: try XCTUnwrap(SidebarPanelFixtures.all(tab, NSButton.self).first { $0.title == title }),
            slider: slider,
            count: try XCTUnwrap(SidebarPanelFixtures.all(tab, NSTextField.self).first {
                $0.superview === slider.superview && abs($0.frame.minY - slider.frame.minY) < 12 && $0.frame.minX > slider.frame.maxX
            }),
            review: try XCTUnwrap(SidebarPanelFixtures.all(tab, NSPopUpButton.self).first {
                $0.itemTitles.contains("Off: no reviewer")
            })
        )
    }

    private func shown(maxRunning: Int?, review: String?) throws -> (count: Int, label: String, review: String?) {
        var config = Config()
        config.queue?.maxRunning = maxRunning
        config.queue?.review = review
        let preferences = PreferencesWindowController(config: config)
        defer { preferences.close() }
        let c = try controls(preferences)
        return (c.slider.integerValue, c.count.stringValue, c.review.titleOfSelectedItem)
    }

    func testBothControlsShowTheConfigsValues() throws {
        for (set, count) in [(nil, 2), (5, 5), (0, 1), (-3, 1), (40, 16)] as [(Int?, Int)] {
            let s = try shown(maxRunning: set, review: nil)
            XCTAssertEqual(s.count, count)
            XCTAssertEqual(s.label, "\(count)")
        }
        for (set, title) in [(nil, "Show it to me; I decide"), ("suggest", "Show it to me; I decide"),
                             ("send_back", "Send work back; I accept"), ("Send-Back", "Send work back; I accept"),
                             ("accept", "Send work back and accept it"), ("off", "Off: no reviewer"),
                             ("whatever", "Show it to me; I decide")] as [(String?, String)] {
            XCTAssertEqual(try shown(maxRunning: nil, review: set).review, title, set ?? "unset")
        }
    }

    func testAChangedOneIsWrittenAndTheOtherKeysStay() throws {
        let path = NSTemporaryDirectory() + "preferences-queue-\(UUID().uuidString).toml"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let text = "[queue]\n# mine\nmax_running = 40\nworker = \"codex\"\nreview = \"Send-Back\"\nretain_days = 0\n"
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        func file() throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

        let preferences = PreferencesWindowController(config: Config.load(from: path))
        preferences.configPath = path
        defer { preferences.close() }
        let c = try controls(preferences)
        XCTAssertEqual(try file(), text, "opening Preferences writes nothing")

        c.slider.integerValue = 5
        c.slider.sendAction(c.slider.action, to: c.slider.target)
        XCTAssertEqual(c.count.stringValue, "5")
        var expected = text.replacingOccurrences(of: "max_running = 40", with: "max_running = 5")
        XCTAssertEqual(try file(), expected)

        c.review.selectItem(withTitle: "Send work back and accept it")
        c.review.sendAction(c.review.action, to: c.review.target)
        expected = expected.replacingOccurrences(of: "\"Send-Back\"", with: "\"accept\"")
        XCTAssertEqual(try file(), expected)
    }

    func testBothAreDisabledWhileTheQueueIsOff() throws {
        let path = NSTemporaryDirectory() + "preferences-queue-\(UUID().uuidString).toml"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try "[queue]\nenabled = false\n".write(toFile: path, atomically: true, encoding: .utf8)
        let preferences = PreferencesWindowController(config: Config.load(from: path))
        preferences.configPath = path
        defer { preferences.close() }
        let c = try controls(preferences)
        XCTAssertFalse(c.slider.isEnabled)
        XCTAssertFalse(c.review.isEnabled)
        XCTAssertLessThan(c.count.alphaValue, 1, "dimmed")

        c.checkbox.performClick(nil)
        XCTAssertTrue(c.slider.isEnabled)
        XCTAssertTrue(c.review.isEnabled)
        XCTAssertEqual(c.count.alphaValue, 1)
        c.checkbox.performClick(nil)
        XCTAssertFalse(c.slider.isEnabled)
        XCTAssertFalse(c.review.isEnabled)
    }
}
