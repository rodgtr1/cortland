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

    func testACacheReadPriceAndItsCommentsAreKept() throws {
        for price in ["0.5", "1", "\"cheap\""] {
            let text = handWritten.replacingOccurrences(
                of: "cache_read = 0.5\n", with: "# what I pay\ncache_read = \(price) # per million\n")
            XCTAssertEqual(try saving(text) { $0.font.size = 17 },
                           text.replacingOccurrences(of: "size = 13 # small screen", with: "size = 17 # small screen"), price)
        }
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

    /// `[session_titles]` is gone; a file that still has it keeps it.
    func testAnOldSessionTitlesSectionIsLeftAsItIs() throws {
        let old = handWritten + "\n[session_titles]\n# mine\nenabled = false\nollama_model = \"llama3:8b\"\n"
        let saved = try saving(old) { $0.font.size = 17 }
        XCTAssertEqual(saved, old.replacingOccurrences(of: "size = 13 # small screen", with: "size = 17 # small screen"))
        XCTAssertEqual(Config.load(from: path).font.size, 17)

        let fresh = directory.appendingPathComponent("fresh.toml").path
        _ = Config.load(from: fresh)
        XCTAssertFalse(try String(contentsOfFile: fresh, encoding: .utf8).contains("session_titles"))
    }

    func testAnUnsetKeyIsRemoved() throws {
        let withSize = handWritten.replacingOccurrences(of: "# font_size = 13\n", with: "font_size = 15\n")
        XCTAssertEqual(try saving(withSize) { $0.diff.fontSize = nil },
                       withSize.replacingOccurrences(of: "font_size = 15\n", with: ""))
    }

    func testListsAndStringsReadBack() throws {
        let saved = try saving(handWritten) {
            $0.shell.args = ["-i", #"a "b" \c]"#]
            $0.font.family = "Fira \"Code\" ü"
        }
        let reloaded = Config.load(from: path)
        XCTAssertEqual(reloaded.shell.args, ["-i", #"a "b" \c]"#])
        XCTAssertEqual(reloaded.font.family, "Fira \"Code\" ü")
        XCTAssertTrue(saved.contains("# login"))
        XCTAssertTrue(saved.contains("default_cwd = \"~\"\n\n[diff]"))
    }

    /// `handWritten` with an `[approval]` whose auto_allow is `list`, after
    /// Preferences sets the globs to `globs`; the list as it is then.
    private func savingGlobs(_ globs: [String], over list: String, line: UInt = #line) throws -> String {
        let start = handWritten + "\n[approval]\nauto_allow = "
        let end = " # globs\nalways_ask = []\n"
        let saved = try saving(start + list + end) { $0.approval?.autoAllow = globs }
        XCTAssertEqual(Config.load(from: path).approval?.autoAllow, globs, line: line)
        XCTAssertTrue(saved.hasPrefix(start) && saved.hasSuffix(end), saved, line: line)
        return String(saved.dropFirst(start.count).dropLast(end.count))
    }

    func testAListKeepsItsComments() throws {
        let list = """
        [
          # code
          "Sources/**", # the app
          'docs/**', # words

          # last
          "*.md" # notes
        ]
        """
        // Added at the end, in the middle and at the start.
        XCTAssertEqual(try savingGlobs(["Sources/**", "docs/**", "*.md", "a", "b"], over: list),
                       list.replacingOccurrences(of: "\"*.md\" # notes\n", with: "\"*.md\", # notes\n  \"a\",\n  \"b\"\n"))
        XCTAssertEqual(try savingGlobs(["Sources/**", "a", "docs/**", "*.md"], over: list),
                       list.replacingOccurrences(of: "# the app\n", with: "# the app\n  \"a\",\n"))
        XCTAssertEqual(try savingGlobs(["a", "Sources/**", "docs/**", "*.md"], over: list),
                       list.replacingOccurrences(of: "\"Sources/**\"", with: "\"a\",\n  \"Sources/**\""))
        // Changed.
        XCTAssertEqual(try savingGlobs(["Tests/**", "docs/**", "*.md"], over: list),
                       list.replacingOccurrences(of: "Sources", with: "Tests"))
        // Removed: the comments stay.
        XCTAssertEqual(try savingGlobs(["Sources/**", "*.md"], over: list),
                       list.replacingOccurrences(of: "'docs/**', ", with: ""))
        XCTAssertEqual(try savingGlobs(["Sources/**", "docs/**"], over: list),
                       list.replacingOccurrences(of: "'docs/**', ", with: "'docs/**'").replacingOccurrences(of: "\"*.md\" ", with: " "))
        let emptied = try savingGlobs([], over: list)
        for comment in ["# code", "# the app", "# words", "# last", "# notes"] {
            XCTAssertTrue(emptied.contains(comment), emptied)
        }
    }

    func testListsOnOneLineAndEmptyLists() throws {
        XCTAssertEqual(try savingGlobs(["a", "c"], over: #"["a", "b", "c"]"#), #"["a", "c"]"#)
        XCTAssertEqual(try savingGlobs(["a"], over: #"["a", "b", "c"]"#), #"["a"]"#)
        XCTAssertEqual(try savingGlobs(["a", "b"], over: #"["a"]"#), #"["a", "b"]"#)
        XCTAssertEqual(try savingGlobs(["b", "a"], over: #"["a"]"#), #"["b", "a"]"#)
        XCTAssertEqual(try savingGlobs(["a", "b"], over: "[]"), #"["a", "b"]"#)
        XCTAssertEqual(try savingGlobs([], over: #"["a"]"#), "[]")
        XCTAssertEqual(try savingGlobs(["a"], over: "[\n  # none yet\n]"), "[\n  # none yet\n  \"a\"\n]")
        XCTAssertEqual(try savingGlobs(["b"], over: "[\n  \"a\",\n  \"b\",\n]"), "[\n  \"b\",\n]")
    }

    /// Every edit between short lists, in each layout, reads back and keeps
    /// the comments.
    func testEveryShortListEditReadsBack() throws {
        let lists: [[String]] = [[], ["a"], ["b"], ["a", "b"], ["b", "a"], ["a", "a"], ["c", "a", "b"], ["a", "c", "b", "d"]]
        let layouts: [([String]) -> String] = [
            { "[" + $0.map { "\"\($0)\"" }.joined(separator: ", ") + "]" },
            { "[ # top\n" + $0.map { "  \"\($0)\", # one\n" }.joined() + "  # end\n]" },
            { "[\n" + $0.map { "\"\($0)\"" }.joined(separator: " # x, \"]\n  , ") + " # last\n]" },
        ]
        for old in lists {
            for new in lists {
                for layout in layouts {
                    let list = layout(old)
                    let saved = try savingGlobs(new, over: list)
                    XCTAssertEqual(saved.filter { $0 == "#" }.count, list.filter { $0 == "#" }.count, "\(list) to \(new): \(saved)")
                }
            }
        }
    }

    func testAnEmptyInlineTableGetsItsFirstKey() throws {
        for empty in ["{}", "{ }"] {
            let text = "editor = \(empty) # mine\n\n" + handWritten
            let saved = try saving(text) { $0.editor?.showHiddenFiles = true }
            XCTAssertEqual(saved, "editor = { show_hidden_files = true } # mine\n\n" + handWritten)
            XCTAssertEqual(Config.load(from: path).editor?.showHiddenFiles, true)
        }
    }

    func testAnEscapedKeyIsFoundAndKeepsItsSpelling() throws {
        let text = handWritten
            .replacingOccurrences(of: "[font]\nsize = 13", with: #"["f\u006Fnt"]"# + "\n" + #""s\u0069ze" = 13"#)
        XCTAssertTrue(text.contains(#""s\u0069ze" = 13"#))
        XCTAssertEqual(try saving(text) { $0.font.size = 17 },
                       text.replacingOccurrences(of: #""s\u0069ze" = 13"#, with: #""s\u0069ze" = 17"#))
        XCTAssertEqual(Config.load(from: path).font.size, 17)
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
