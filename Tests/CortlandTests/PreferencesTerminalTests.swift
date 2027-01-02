import Cocoa
import XCTest
@testable import Cortland

/// Preferences > Terminal: `[cursor] shape` and `blink`, and `[behavior] scrollback_lines`.
/// Preferences > General: the theme and the arcade, which had pages of their own.
@MainActor
final class PreferencesTerminalTests: XCTestCase {
    /// Counts what Preferences applies to the open panes.
    private final class Main: MainWindowController {
        var applied: [Config] = []
        override func applyRuntimeConfig(_ newConfig: Config) { applied.append(newConfig) }
    }

    private struct Controls {
        let shape: NSPopUpButton
        let blink: NSButton
        let scrollback: NSTextField
    }

    private let text = """
    [cursor]
    # mine
    shape = "Beam"
    blink = false

    [behavior]
    scrollback_lines = 5000 # enough
    audible_bell = true

    """
    private var path = ""
    private var main: Main!
    private var savedTab: String?
    private var savedTheme = ""

    override func setUp() async throws {
        path = NSTemporaryDirectory() + "preferences-terminal-\(UUID().uuidString).toml"
        main = Main(window: nil)
        savedTab = UserDefaults.standard.string(forKey: PreferencesWindowController.selectedTabDefaultsKey)
        savedTheme = Theme.shared.selection
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: path)
        main = nil
        UserDefaults.standard.set(savedTab, forKey: PreferencesWindowController.selectedTabDefaultsKey)
        if Theme.shared.selection != savedTheme { Theme.shared.setSelection(savedTheme) }
    }

    private func file() throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

    private func open(_ text: String) throws -> PreferencesWindowController {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        let preferences = PreferencesWindowController(config: Config.load(from: path), mainWindowController: main)
        preferences.configPath = path
        return preferences
    }

    private func page(_ label: String, _ preferences: PreferencesWindowController) throws -> NSView {
        let tabs = try XCTUnwrap(preferences.window?.contentViewController as? NSTabViewController)
        return try XCTUnwrap(tabs.tabViewItems.first { $0.label == label }?.viewController?.view)
    }

    private func controls(_ preferences: PreferencesWindowController) throws -> Controls {
        let view = try page("Terminal", preferences)
        return Controls(
            shape: try XCTUnwrap(SidebarPanelFixtures.all(view, NSPopUpButton.self).first { $0.itemTitles == ["Block", "Bar", "Underline"] }),
            blink: try XCTUnwrap(SidebarPanelFixtures.all(view, NSButton.self).first { $0.title == "Blink" }),
            scrollback: try XCTUnwrap(SidebarPanelFixtures.all(view, NSTextField.self).first { $0.isEditable })
        )
    }

    private func pick(_ title: String, in popup: NSPopUpButton) {
        popup.selectItem(withTitle: title)
        popup.sendAction(popup.action, to: popup.target)
    }

    // MARK: - Terminal

    func testEachShowsTheConfigsValue() throws {
        func shown(_ config: Config) throws -> [String?] {
            let preferences = PreferencesWindowController(config: config)
            defer { preferences.close() }
            let c = try controls(preferences)
            return [c.shape.titleOfSelectedItem, c.blink.state == .on ? "on" : "off", c.scrollback.stringValue]
        }
        XCTAssertEqual(try shown(Config()), ["Block", "on", "10000"], "defaults")
        for (shape, title) in [("block", "Block"), ("ibeam", "Bar"), ("underline", "Underline"), ("Beam", "Block")] {
            var config = Config()
            config.cursor.shape = shape
            config.cursor.blink = false
            config.behavior.scrollbackLines = -1
            XCTAssertEqual(try shown(config), [title, "off", "-1"], shape)
        }
    }

    func testAChangedOneIsWrittenAppliedAndTheOtherKeysStay() throws {
        let preferences = try open(text)
        defer { preferences.close() }
        let c = try controls(preferences)
        XCTAssertEqual(try file(), text, "opening Preferences writes nothing")

        c.blink.performClick(nil)
        var expected = text.replacingOccurrences(of: "blink = false", with: "blink = true")
        XCTAssertEqual(try file(), expected, "an unknown shape stays until one is picked")
        XCTAssertEqual(main.applied.last?.cursor.blink, true)

        c.scrollback.stringValue = "20000"
        c.scrollback.sendAction(c.scrollback.action, to: c.scrollback.target)
        expected = expected.replacingOccurrences(of: "5000", with: "20000")
        XCTAssertEqual(try file(), expected)
        XCTAssertEqual(main.applied.last?.behavior.scrollbackLines, 20000)

        for (title, value) in [("Block", "block"), ("Bar", "ibeam"), ("Underline", "underline")] {
            pick(title, in: c.shape)
            XCTAssertEqual(try file(), expected.replacingOccurrences(of: "Beam", with: value))
            XCTAssertEqual(main.applied.last?.cursor.shape, value)
        }
        XCTAssertEqual(main.applied.count, 5)
    }

    func testScrollbackTakesWholeNumbersFromMinusOne() throws {
        for (typed, lines) in [("-1", -1), ("-5", -1), (" 300 ", 300), ("0", 0)] {
            let preferences = try open(text)
            defer { preferences.close() }
            let field = try controls(preferences).scrollback
            field.stringValue = typed
            field.sendAction(field.action, to: field.target)
            XCTAssertEqual(field.stringValue, "\(lines)", typed)
            XCTAssertEqual(try file(), text.replacingOccurrences(of: "5000", with: "\(lines)"), typed)
            XCTAssertEqual(main.applied.last?.behavior.scrollbackLines, lines, typed)
        }
    }

    func testScrollbackPutsBackWhatIsNotAWholeNumber() throws {
        let preferences = try open(text)
        defer { preferences.close() }
        let field = try controls(preferences).scrollback
        for typed in ["abc", "", "12.5", "10k"] {
            field.stringValue = typed
            field.sendAction(field.action, to: field.target)
            XCTAssertEqual(field.stringValue, "5000", typed)
        }
        XCTAssertEqual(try file(), text)
        XCTAssertTrue(main.applied.isEmpty)
    }

    func testTheSameScrollbackIsNotSavedOrAppliedAgain() throws {
        let preferences = try open(text)
        defer { preferences.close() }
        let c = try controls(preferences)
        // Changed in the file since: leaving the untouched field mustn't undo it,
        // even after another control has read the file again.
        let edited = text.replacingOccurrences(of: "5000", with: "90000")
        try edited.write(toFile: path, atomically: true, encoding: .utf8)
        c.blink.performClick(nil)
        let expected = edited.replacingOccurrences(of: "blink = false", with: "blink = true")
        main.applied = []
        c.scrollback.sendAction(c.scrollback.action, to: c.scrollback.target)
        XCTAssertEqual(try file(), expected)
        XCTAssertTrue(main.applied.isEmpty)
    }

    /// Types into the field as a person does, through the window's field editor.
    private func type(_ typed: String, in preferences: PreferencesWindowController) throws -> NSTextView {
        preferences.select(tab: "terminal")
        let field = try controls(preferences).scrollback
        XCTAssertEqual(preferences.window?.makeFirstResponder(field), true)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        for character in typed { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
        XCTAssertEqual(field.stringValue, typed)
        XCTAssertEqual(try file(), text, "nothing is saved while typing")
        XCTAssertTrue(main.applied.isEmpty, "or applied")
        return editor
    }

    func testScrollbackIsSavedWhenTheFieldIsLeftOrReturnIsPressed() throws {
        let leave: [(String, (PreferencesWindowController, NSTextView) -> Void)] = [
            ("Return", { $1.insertNewline(nil) }),
            ("Tab", { $1.insertTab(nil) }),
            ("focus", { preferences, _ in preferences.window?.makeFirstResponder(nil) }),
            ("another page", { preferences, _ in preferences.select(tab: "general") }),
            ("closing", { preferences, _ in preferences.close() })
        ]
        for (how, act) in leave {
            main.applied = []
            let preferences = try open(text)
            defer { preferences.close() }
            act(preferences, try type("12000", in: preferences))
            XCTAssertEqual(try file(), text.replacingOccurrences(of: "5000", with: "12000"), how)
            XCTAssertEqual(main.applied.map(\.behavior.scrollbackLines), [12000], how)
        }
    }

    func testShellIntegrationIsACheckbox() throws {
        let text = "[shell]\n# mine\nargs = [\"-l\"]\n"
        let preferences = try open(text)
        defer { preferences.close() }
        let view = try page("Terminal", preferences)
        let box = try XCTUnwrap(SidebarPanelFixtures.all(view, NSButton.self)
            .first { $0.title == "Load Cortland's shell integration into bash and zsh" })
        XCTAssertEqual(box.state, .on, "the default")
        XCTAssertTrue(SidebarPanelFixtures.all(view, NSTextField.self).contains { $0.stringValue == "Shell integration" })
        box.performClick(nil)
        XCTAssertEqual(try file(), text + "integration = false\n")
        XCTAssertEqual(main.applied.last?.shell.integration, false)
        XCTAssertEqual(Config.load(from: path).shell.integration, false)

        let help = PreferencesWindowController.shellIntegrationHelp(oldLine: false)
        XCTAssertTrue(help.hasSuffix("Applies to new panes."))
        XCTAssertEqual(PreferencesWindowController.shellIntegrationHelp(oldLine: true),
                       help + " The line for it in ~/.zshrc isn't needed now. You can delete it.")
    }

    // MARK: - General

    func testTheThemeAndTheArcadeAreOnGeneral() throws {
        let text = "[theme]\n# mine\nname = \"catppuccin-mocha\"\n\n[arcade]\nenabled = false\n"
        let preferences = try open(text)
        defer { preferences.close() }
        let general = try page("General", preferences)
        general.layoutSubtreeIfNeeded()
        let form = try XCTUnwrap((general as? NSScrollView)?.documentView)
        let labels = form.subviews.compactMap { $0 as? NSTextField }.sorted { $0.frame.minY < $1.frame.minY }.map(\.stringValue)
        XCTAssertEqual(labels.first, "Color Theme:")
        XCTAssertEqual(labels.dropLast().last, "Arcade:")

        let theme = try XCTUnwrap(SidebarPanelFixtures.all(general, NSPopUpButton.self).first)
        XCTAssertEqual(theme.indexOfSelectedItem, Theme.shared.available.firstIndex { $0.name == "catppuccin-mocha" })
        let latte = try XCTUnwrap(Theme.shared.available.firstIndex { $0.name == "catppuccin-latte" })
        theme.selectItem(at: latte)
        theme.sendAction(theme.action, to: theme.target)
        XCTAssertEqual(Theme.shared.selection, "catppuccin-latte")
        var expected = text.replacingOccurrences(of: "mocha", with: "latte")
        XCTAssertEqual(try file(), expected)

        let arcade = try XCTUnwrap(SidebarPanelFixtures.all(general, NSButton.self).first { $0.title.hasPrefix("Enable the arcade") })
        XCTAssertEqual(arcade.state, .off)
        arcade.performClick(nil)
        expected = expected.replacingOccurrences(of: "false", with: "true")
        XCTAssertEqual(try file(), expected)
    }

    func testARememberedPageThatIsGoneOpensGeneral() throws {
        for saved in ["appearance", "extras"] {
            UserDefaults.standard.set(saved, forKey: PreferencesWindowController.selectedTabDefaultsKey)
            let preferences = PreferencesWindowController(config: Config())
            defer { preferences.close() }
            let tabs = try XCTUnwrap(preferences.window?.contentViewController as? NSTabViewController)
            XCTAssertEqual(tabs.tabViewItems[tabs.selectedTabViewItemIndex].label, "General", saved)
            XCTAssertEqual(preferences.window?.title, "General", saved)
        }
    }

    func testPicturesOfGeneralAndTerminal() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-preferences-terminal")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for tab in ["general", "terminal"] {
            let preferences = PreferencesWindowController(config: Config())
            defer { preferences.close() }
            let window = try XCTUnwrap(preferences.window)
            window.appearance = NSAppearance(named: .darkAqua)
            // Tall enough to show the whole page.
            let size = NSSize(width: PreferencesWindowController.paneSize.width, height: 720)
            let tabs = try XCTUnwrap(window.contentViewController as? NSTabViewController)
            tabs.tabViewItems.forEach { $0.viewController?.preferredContentSize = size }
            preferences.select(tab: tab)
            window.setContentSize(size)
            window.layoutIfNeeded()
            let frame = try XCTUnwrap(window.contentView?.superview)
            let rep = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
            frame.effectiveAppearance.performAsCurrentDrawingAppearance { frame.cacheDisplay(in: frame.bounds, to: rep) }
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(tab).png"))
        }
    }
}
