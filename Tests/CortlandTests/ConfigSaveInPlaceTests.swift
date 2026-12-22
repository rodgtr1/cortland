import XCTest
@testable import Cortland

/// Saving one changed setting, as Preferences does (load, change, save),
/// leaves the rest of config.toml as it was.
@MainActor
final class ConfigSaveInPlaceTests: XCTestCase {
    private var directory: URL!
    private var path: String { directory.appendingPathComponent("config.toml").path }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfg-in-place-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private let handWritten = """
    # my settings
    [tasks]
    headless_workers = true

    [font]
    size = 13 # small screen
    family = "Menlo"
    bold_is_bright = true
    ligatures = "maybe"

    [cursor]
    shape = "block"
    blink = true

    [window]
    padding = 8
    opacity = 0.9
    enable_blur = true

    [shell]
    program = ""
    args = [
      "-l", # login
    ]
    default_cwd = "~"

    [diff]
    context_lines = 3
    # font_size = 13

    [behavior]

    [theme]

    [telemetry.rates."claude-x.1"]
    input = 5.0
    output = 25.0
    cache_read = 0.5

    [my_tool]
    note = '''
    [font]
    size = 99
    '''

    """

    /// Loads `text`, applies `change`, saves, and returns the file's new text.
    private func saving(_ text: String, _ change: (inout Config) -> Void) throws -> String {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        var config = Config.load(from: path)
        XCTAssertFalse(config.loadDidFail)
        change(&config)
        config.save(to: path)
        return try String(contentsOfFile: path, encoding: .utf8)
    }

    func testOnlyTheChangedValueChanges() throws {
        let saved = try saving(handWritten) { $0.font.size = 17 }
        // Comments, order, [tasks], cache_read, unknown keys and sections.
        XCTAssertEqual(saved, handWritten.replacingOccurrences(of: "size = 13 # small screen", with: "size = 17 # small screen"))
        XCTAssertTrue(saved.contains("[tasks]\nheadless_workers = true\n"))
        XCTAssertTrue(saved.contains("cache_read = 0.5\n"))
        XCTAssertEqual(Config.load(from: path).font.size, 17)
    }

    func testSavingNoChangeLeavesTheFileAlone() throws {
        XCTAssertEqual(try saving(handWritten) { _ in }, handWritten)
    }

    func testAKeyTheFileLacksGoesInItsSection() throws {
        XCTAssertEqual(try saving(handWritten) { $0.diff.fontSize = 15 },
                       handWritten.replacingOccurrences(of: "context_lines = 3\n", with: "context_lines = 3\nfont_size = 15\n"))
        XCTAssertEqual(try saving(handWritten) { $0.behavior.confirmClose = false },
                       handWritten.replacingOccurrences(of: "[behavior]\n", with: "[behavior]\nconfirm_close = false\n"))
    }

    func testASectionTheFileLacksIsAddedWithOnlyTheChangedKey() throws {
        let saved = try saving(handWritten) {
            $0.editor = EditorConfig()
            $0.editor?.wordWrap = false
        }
        XCTAssertEqual(saved, handWritten + "\n[editor]\nword_wrap = false\n")
        XCTAssertEqual(Config.load(from: path).editor?.wordWrap, false)
    }

    func testAnUnsetKeyIsRemoved() throws {
        let withSize = handWritten.replacingOccurrences(of: "# font_size = 13\n", with: "font_size = 15\n")
        XCTAssertEqual(try saving(withSize) { $0.diff.fontSize = nil },
                       withSize.replacingOccurrences(of: "font_size = 15\n", with: ""))
    }

    func testListsAndStringsAreReplacedWhole() throws {
        let saved = try saving(handWritten) {
            $0.shell.args = ["-i", #"a "b" \c]"#]
            $0.font.family = "Fira \"Code\" ü"
        }
        let reloaded = Config.load(from: path)
        XCTAssertEqual(reloaded.shell.args, ["-i", #"a "b" \c]"#])
        XCTAssertEqual(reloaded.font.family, "Fira \"Code\" ü")
        XCTAssertFalse(saved.contains("# login"))
        XCTAssertTrue(saved.contains("default_cwd = \"~\"\n\n[diff]"))
    }

    func testInlineAndDottedTables() throws {
        let text = """
        font = { family = "Menlo", size = 13, bold_is_bright = true }
        window.padding = 8
        window.opacity = 0.9
        window.enable_blur = true
        cursor = { shape = "block", blink = true }
        shell = { program = "", args = [], default_cwd = "~" }
        diff = { context_lines = 3 }
        theme = {name = "min-light"}
        behavior.confirm_close = true # ask

        [tasks]
        headless_workers = true
        """
        let saved = try saving(text) {
            $0.font.size = 17
            $0.window.padding = 4
            $0.diff.fontSize = 15
            $0.behavior.audibleBell = true
        }
        XCTAssertEqual(saved, text
            .replacingOccurrences(of: "size = 13", with: "size = 17")
            .replacingOccurrences(of: "padding = 8", with: "padding = 4")
            .replacingOccurrences(of: "context_lines = 3", with: "context_lines = 3, font_size = 15")
            .replacingOccurrences(of: "# ask\n", with: "# ask\nbehavior.audible_bell = true\n"))
    }

    func testWindowsLineEndingsSurvive() throws {
        let text = handWritten.replacingOccurrences(of: "\n", with: "\r\n")
        XCTAssertEqual(try saving(text) { $0.window.padding = 4 },
                       text.replacingOccurrences(of: "padding = 8", with: "padding = 4"))
    }

    func testTheDefaultFileKeepsItsComments() throws {
        _ = Config.load(from: path)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let saved = try saving(text) { $0.approval?.mode = "auto" }
        XCTAssertEqual(saved, text.replacingOccurrences(of: "\nmode = \"ask\"\n", with: "\nmode = \"auto\"\n"))
    }

    func testAFileThatFailedToLoadIsNotWritten() throws {
        let broken = "[tasks]\nheadless_workers = true\n[font\n"
        try broken.write(toFile: path, atomically: true, encoding: .utf8)
        var config = Config.load(from: path)
        XCTAssertTrue(config.loadDidFail)
        config.font.size = 17
        config.save(to: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), broken)

        // Nor one that broke after the config was loaded.
        Config().save(to: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), broken)
    }

    func testASymlinkedConfigStaysASymlink() throws {
        let target = directory.appendingPathComponent("dotfiles.toml").path
        try handWritten.write(toFile: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "dotfiles.toml")
        var config = Config.load(from: path)
        config.window.padding = 4
        config.save(to: path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: path), "dotfiles.toml")
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8),
                       handWritten.replacingOccurrences(of: "padding = 8", with: "padding = 4"))
    }
}
