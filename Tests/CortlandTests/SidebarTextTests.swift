import Cocoa
import XCTest
@testable import Cortland

/// `[sidebar] font_size`: the setting, the sizes it gives, and the panels that
/// follow it. At 13 every panel keeps the sizes it always had.
@MainActor
final class SidebarTextTests: XCTestCase {
    private var panels: SidebarPanelFixtures!

    override func setUp() async throws {
        setSize(13)
        panels = try SidebarPanelFixtures()
    }

    override func tearDown() async throws {
        // The open panels follow this, and finish what it queued, before they close.
        setSize(13)
        try await Task.sleep(for: .milliseconds(300))
        panels.close()
        panels = nil
    }

    private func setSize(_ size: Double) {
        var config = Config()
        config.sidebar = SidebarConfig(fontSize: size)
        SidebarText.loadFromConfig(config)
    }

    // MARK: - The setting

    private func load(_ toml: String) throws -> Config {
        let path = panels.folder.appendingPathComponent("\(UUID().uuidString).toml").path
        Config().save(to: path)
        var text = try String(contentsOfFile: path, encoding: .utf8)
        let section = try XCTUnwrap(text.range(of: #"\[sidebar\]\n(?:[^\[]*)"#, options: .regularExpression))
        text.replaceSubrange(section, with: toml + "\n")
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        let config = Config.load(from: path)
        XCTAssertFalse(config.loadDidFail, toml)
        return config
    }

    func testDefaultsTo13() throws {
        XCTAssertEqual(Config().sidebarFontSize, 13)
        XCTAssertEqual(try load("").sidebarFontSize, 13, "no section")
        XCTAssertNil(try load("").sidebar)
        XCTAssertEqual(try load("[sidebar]").sidebarFontSize, 13, "no key")
        XCTAssertEqual(try load("[sidebar]\nfont_size = \"big\"").sidebarFontSize, 13, "not a number")
    }

    func testReadsWholeAndFractionalSizesAndClampsThem() throws {
        for (written, used) in [("16", 16), ("14.5", 14.5), ("10", 10), ("24", 24), ("4", 10), ("-3", 10), ("90", 24)] as [(String, Double)] {
            XCTAssertEqual(try load("[sidebar]\nfont_size = \(written)").sidebarFontSize, used, written)
        }
    }

    func testTheDefaultFileHasTheSettingAndASavedSizeReadsBack() throws {
        let path = panels.folder.appendingPathComponent("config.toml").path
        _ = Config.load(from: path)
        XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).contains("[sidebar]\n# font_size:"))
        var config = Config.load(from: path)
        XCTAssertFalse(config.loadDidFail)
        XCTAssertEqual(config.sidebar?.fontSize, 13)
        config.sidebar = SidebarConfig(fontSize: 17)
        config.save(to: path)
        XCTAssertEqual(Config.load(from: path).sidebarFontSize, 17)
    }

    func testPreferencesShowsTheSize() throws {
        var config = Config()
        config.sidebar = SidebarConfig(fontSize: 16)
        let preferences = PreferencesWindowController(config: config)
        let tabs = try XCTUnwrap(preferences.window?.contentViewController as? NSTabViewController)
        let editor = try XCTUnwrap(tabs.tabViewItems.first { $0.label == "Editor" }?.viewController?.view)
        let slider = try XCTUnwrap(SidebarPanelFixtures.all(editor, NSSlider.self).last)
        XCTAssertEqual([slider.minValue, slider.doubleValue, slider.maxValue], [10, 16, 24])
        XCTAssertNotNil(SidebarPanelFixtures.font(editor, "Sidebar Text Size:"))
        XCTAssertNotNil(SidebarPanelFixtures.font(editor, "16pt"))
        preferences.close()
    }

    // MARK: - The helper

    func testSizesScaleAndRoundToTheNearestHalfPoint() {
        for base in [9, 10, 11, 12, 13, 15, 17, 18, 20, 22, 64] as [CGFloat] {
            XCTAssertEqual(SidebarText.size(base), base, "13 changes nothing")
        }
        setSize(16)
        // 11.08, 12.31, 13.54, 14.77, 16, 18.46
        XCTAssertEqual([9, 10, 11, 12, 13, 15].map(SidebarText.size), [11, 12.5, 13.5, 15, 16, 18.5])
        XCTAssertEqual(SidebarText.font(11, weight: .semibold), .systemFont(ofSize: 13.5, weight: .semibold))
        XCTAssertEqual(SidebarText.mono(12), .monospacedSystemFont(ofSize: 15, weight: .regular))
        XCTAssertEqual(SidebarText.monoDigits(10), .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular))
        setSize(10)
        // 7.69, 8.46, 9.23, 10
        XCTAssertEqual([10, 11, 12, 13].map(SidebarText.size), [7.5, 8.5, 9, 10])
    }

    func testAControlGrowsOnceItNoLongerHoldsItsText() {
        XCTAssertEqual(SidebarText.controlSize(.small, text: 12), .small)
        XCTAssertEqual(SidebarText.controlSize(.regular, text: 13), .regular)
        setSize(10)
        XCTAssertEqual(SidebarText.controlSize(.regular, text: 13), .regular)
        setSize(16)
        XCTAssertEqual(SidebarText.controlSize(.small, text: 12), .regular)
        XCTAssertEqual(SidebarText.controlSize(.regular, text: 13), .regular)
        setSize(18)
        XCTAssertEqual(SidebarText.controlSize(.regular, text: 13), .large)
    }

    // MARK: - The panels

    private func everyPanel() throws -> [(name: String, view: NSView, sample: [String: CGFloat])] {
        [
            ("Files", try panels.files().view, ["Sources": 13, "Package.swift": 13]),
            ("Search", try panels.search().view, ["1 file, 2 matches": 11, "main.swift": 12, "let alpha = 1": 11]),
            ("Agents", panels.agents().view, ["Sidebar lead": 13, "cortland \u{2387} main": 11, "impl": 12]),
            ("Changes", try panels.changes().view,
             ["WORKTREES": 10, "other": 12, "clean": 11, "M": 11, "Pull": 12, "1 of 2 failed": 11, "Run checks": 12, "0 staged": 11]),
            ("Queue", panels.queue().view, ["NEEDS YOU": 11, "Accept": 12, "Loose draft": 12, "q4 · Draft": 11]),
            ("Queue tab", panels.queue(inTab: true).view, ["Queue": 20, "Accept": 13, "Loose draft": 13, "q4 · Draft": 12]),
        ]
    }

    func testAt13ThePanelsKeepTheirSizesAndAConfigChangeResizesThemWhileOpen() throws {
        let open = try everyPanel()
        for panel in open {
            for (text, size) in panel.sample {
                XCTAssertEqual(SidebarPanelFixtures.font(panel.view, text)?.pointSize, size, "\(panel.name): \(text)")
            }
        }
        for size in [16, 13] as [Double] {
            setSize(size)
            for panel in open {
                panels.settle(panel.view)
                for (text, base) in panel.sample {
                    let expected = (base * CGFloat(size) / 13 * 2).rounded() / 2
                    XCTAssertEqual(SidebarPanelFixtures.font(panel.view, text)?.pointSize, expected, "\(panel.name) at \(size): \(text)")
                }
            }
        }
    }

    /// Every label is as tall as its text and inside what holds it.
    func testNothingIsClippedAtAnySize() throws {
        for size in [10, 13, 16, 20, 24] as [Double] {
            setSize(size)
            for panel in try everyPanel() {
                for label in SidebarPanelFixtures.all(panel.view, NSTextField.self)
                where !label.stringValue.isEmpty && !label.isHiddenOrHasHiddenAncestor {
                    let what = "\(panel.name) at \(size): \(label.stringValue)"
                    // A search field's cell counts its bezel, which overhangs its frame at 13 too.
                    let needs = label is NSSearchField
                        ? try XCTUnwrap(label.font).boundingRectForFont.height
                        : label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)).height ?? 0
                    XCTAssertGreaterThanOrEqual(label.frame.height + 1, needs, what)
                    if let row = sequence(first: label as NSView, next: \.superview).first(where: { $0 is NSTableRowView }) {
                        let frame = label.convert(label.bounds, to: row)
                        XCTAssertTrue(frame.minY >= -1 && frame.maxY <= row.bounds.height + 1, "\(what) \(frame) in \(row.bounds)")
                    }
                }
            }
        }
    }
}
