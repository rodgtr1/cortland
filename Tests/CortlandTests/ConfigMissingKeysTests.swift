import XCTest
import TOMLKit
import CortlandCore
import CortlandTelemetryCore
@testable import Cortland

/// A section or key that config.toml leaves out means its default, as in the
/// Linux app, and so does a value of the wrong type. Broken TOML still fails
/// the file.
@MainActor
final class ConfigMissingKeysTests: XCTestCase {
    private var directory: URL!
    private var path: String { directory.appendingPathComponent("config.toml").path }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfg-missing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func load(_ text: String, line: UInt = #line) throws -> Config {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        let config = Config.load(from: path)
        XCTAssertFalse(config.loadDidFail, "didn't load:\n\(text)", line: line)
        return config
    }

    /// Every value of `config`, to compare two.
    private func written(_ config: Config) throws -> String {
        try TOMLEncoder().encode(config)
    }

    /// The defaults, without the sections that are nil when a file lacks them.
    private var requiredDefaults: Config {
        var config = Config()
        config.editor = nil
        config.sidebar = nil
        config.approval = nil
        config.telemetry = nil
        config.notifications = nil
        config.arcade = nil
        config.handoff = nil
        config.changes = nil
        config.skills = nil
        config.sessions = nil
        config.alarm = nil
        config.queue = nil
        config.sandbox = nil
        config.remote = nil
        return config
    }

    private typealias Key = (section: String, line: String, reset: (inout Config) -> Void)

    /// Every key of the seven sections, none at its default, and what puts it
    /// back to the default.
    private let keys: [Key] = [
        ("theme", #"name = "min-light""#, { $0.theme.name = ThemeConfig().name }),
        ("font", #"family = "Monaco""#, { $0.font.family = FontConfig().family }),
        ("font", "size = 21", { $0.font.size = FontConfig().size }),
        ("font", "bold_is_bright = false", { $0.font.boldIsBright = FontConfig().boldIsBright }),
        ("cursor", #"shape = "ibeam""#, { $0.cursor.shape = CursorConfig().shape }),
        ("cursor", "blink = false", { $0.cursor.blink = CursorConfig().blink }),
        ("window", "padding = 3", { $0.window.padding = WindowConfig().padding }),
        ("window", "opacity = 0.5", { $0.window.opacity = WindowConfig().opacity }),
        ("window", "enable_blur = false", { $0.window.enableBlur = WindowConfig().enableBlur }),
        ("behavior", "scrollback_lines = 77", { $0.behavior.scrollbackLines = BehaviorConfig().scrollbackLines }),
        ("shell", #"program = "/bin/bash""#, { $0.shell.program = ShellConfig().program }),
        ("shell", #"args = ["-l"]"#, { $0.shell.args = ShellConfig().args }),
        ("shell", #"default_cwd = "/tmp""#, { $0.shell.defaultCwd = ShellConfig().defaultCwd }),
        ("shell", "integration = false", { $0.shell.integration = ShellConfig().integration }),
        ("diff", "context_lines = 9", { $0.diff.contextLines = DiffConfig().contextLines }),
        ("diff", "font_size = 17", { $0.diff.fontSize = DiffConfig().fontSize }),
    ]

    private let sections = ["theme", "font", "cursor", "window", "behavior", "shell", "diff"]

    private func text(_ keys: [Key], sections: [String]) -> String {
        sections.map { section in
            (["[\(section)]"] + keys.filter { $0.section == section }.map(\.line)).joined(separator: "\n") + "\n"
        }.joined(separator: "\n")
    }

    // MARK: - What's left out

    func testAnEmptyFileIsTheDefaults() throws {
        XCTAssertEqual(try written(load("")), try written(requiredDefaults))
        XCTAssertNil(Config.load(from: path).onboarding, "no [onboarding] is an existing install")
    }

    func testEachMissingSectionIsItsDefault() throws {
        for missing in sections {
            var expected = try load(text(keys, sections: sections))
            for key in keys where key.section == missing { key.reset(&expected) }
            let config = try load(text(keys, sections: sections.filter { $0 != missing }))
            XCTAssertEqual(try written(config), try written(expected), "without [\(missing)]")
        }
    }

    func testEachMissingKeyIsItsDefaultAndTheOthersAreKept() throws {
        let full = try load(text(keys, sections: sections))
        for (index, key) in keys.enumerated() {
            var expected = full
            key.reset(&expected)
            XCTAssertNotEqual(try written(expected), try written(full), "\(key.line) is the default, so it tests nothing")
            var kept = keys
            kept.remove(at: index)
            XCTAssertEqual(try written(load(text(kept, sections: sections))), try written(expected),
                           "without [\(key.section)] \(key.line)")
        }
    }

    func testAFileWithOnlyAFontSize() throws {
        var expected = requiredDefaults
        expected.font.size = 16
        XCTAssertEqual(try written(load("[font]\nsize = 16\n")), try written(expected))
    }

    /// `Config` reads its sections one by one, so none may be forgotten.
    func testEverySectionIsRead() throws {
        var config = Config()
        config.verify = VerifyConfig()
        config.verify?.timeoutSeconds = 5
        config.onboarding = OnboardingConfig(done: true)
        config.handoff = HandoffConfig(prompt: "Stop.")
        XCTAssertEqual(try written(load(written(config))), try written(config))
    }

    func testATelemetryRateStillNeedsInputAndOutput() throws {
        let config = try load("[telemetry.rates.\"acme-1\"]\ninput = 2.0\n[font]\nsize = 21\n")
        XCTAssertEqual(config.telemetry?.rates.isEmpty, true)
        XCTAssertEqual(config.font.size, 21)
    }

    func testTheRemoteAPIIsOffUnlessTheFileSaysSo() throws {
        XCTAssertFalse(Config().remoteEnabled)
        XCTAssertFalse(try load("").remoteEnabled)
        XCTAssertEqual(try load("[remote]\n").remote, RemoteConfig())
        var expected = RemoteConfig()
        expected.enabled = true
        XCTAssertEqual(try load("[remote]\nenabled = true\n").remote, expected)
        expected = RemoteConfig()
        expected.allowedLogins = ["alice@example.com"]
        XCTAssertEqual(try load("[remote]\nallowed_logins = [\"alice@example.com\"]\n").remote, expected)
        expected.allowedOrigins = ["https://pwa.tailnet.ts.net"]
        expected.enabled = true
        var config = Config()
        config.remote = expected
        XCTAssertEqual(try load(written(config)).remote, expected)

        // The file Cortland writes the first time.
        try FileManager.default.removeItem(atPath: path)
        _ = Config.load(from: path)
        XCTAssertEqual(Config.load(from: path).remote, RemoteConfig())
        XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).contains("[remote]"))
    }

    // MARK: - Values the Linux app writes

    func testAWholeNumberIsAnOpacity() throws {
        XCTAssertEqual(try load("[window]\nopacity = 1\n").window.opacity, 1)
        XCTAssertEqual(try load("[window]\nopacity = 0\n").window.opacity, 0)
        XCTAssertEqual(try load("[window]\nopacity = 0.75\n").window.opacity, 0.75)
    }

    func testAWholeNumberIsATelemetryRate() throws {
        let rate = try load("[telemetry.rates.\"acme-1\"]\ninput = 4\noutput = 20\n").telemetry?.rates["acme-1"]
        XCTAssertEqual(rate?.input, 4)
        XCTAssertEqual(rate?.output, 20)
    }

    func testAnUnknownThemeIsTheDefaultTheme() throws {
        let selection = Theme.shared.selection
        defer { Theme.shared.setSelection(selection) }
        Theme.shared.setSelection("min-light")
        Theme.shared.loadFromConfig(try load("[theme]\nname = \"omarchy\"\n"))
        XCTAssertEqual(Theme.shared.definition.name, ThemeConfig().name)
    }

    func testAnEmptyFontFamilyIsAMonospacedFont() throws {
        let config = try load("[font]\nfamily = \"\"\nsize = 16\n")
        let font = TerminalViewController(config: config).terminalFont(for: config)
        XCTAssertTrue(font.isFixedPitch, font.fontName)
        XCTAssertEqual(font.pointSize, 16 * FontZoom.shared.scale, accuracy: 0.001)
    }

    func testTheLinuxDefaultFileLoads() throws {
        let config = try load(linuxDefaultFile)
        XCTAssertEqual(config.theme.name, "omarchy")
        XCTAssertEqual(config.font.family, "")
        XCTAssertFalse(config.font.boldIsBright)
        XCTAssertEqual(config.window.padding, 14)
        XCTAssertEqual(config.window.opacity, 1)
        XCTAssertEqual(config.window.enableBlur, WindowConfig().enableBlur, "not in the Linux file")
        XCTAssertEqual(config.editor?.liveReload, true)
        XCTAssertNil(config.onboarding)
    }

    // MARK: - Saving

    func testSavingOneChangeToAShortFileAddsOnlyThatKey() throws {
        func saving(_ text: String, _ change: (inout Config) -> Void) throws -> String {
            var config = try load(text)
            change(&config)
            config.save(to: path)
            return try String(contentsOfFile: path, encoding: .utf8)
        }
        let short = "# mine\n[font]\nsize = 16\n"
        XCTAssertEqual(try saving(short) { _ in }, short)
        XCTAssertEqual(try saving(short) { $0.font.size = 18 }, "# mine\n[font]\nsize = 18\n")
        XCTAssertEqual(try saving(short) { $0.font.family = "Monaco" }, short + "family = \"Monaco\"\n")
        XCTAssertEqual(try saving(short) { $0.window.padding = 4 }, short + "\n[window]\npadding = 4\n")
        XCTAssertEqual(try saving("") { $0.cursor.blink = false }, "[cursor]\nblink = false\n")
        XCTAssertEqual(try saving("[window]\nopacity = 1\n") { $0.window.padding = 4 },
                       "[window]\nopacity = 1\npadding = 4\n")
    }

    // MARK: - Values of the wrong type

    /// Loads `text`, which has wrong types in it, and checks that isn't a
    /// failed load.
    private func loadWrong(_ text: String, line: UInt = #line) throws -> Config {
        let config = try load(text, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".bak"), "backed up:\n\(text)", line: line)
        return config
    }

    func testAKeyOfTheWrongTypeIsItsDefaultAndTheOthersAreKept() throws {
        // The text, and what it loads as beside the defaults.
        let cases: [(text: String, set: (inout Config) -> Void)] = [
            ("[font]\nsize = \"big\"\nfamily = \"Monaco\"\n", { $0.font.family = "Monaco" }),
            ("[font]\nsize = true\nfamily = \"Monaco\"\n", { $0.font.family = "Monaco" }),
            ("[font]\nsize = 2024-01-01\nfamily = \"Monaco\"\n", { $0.font.family = "Monaco" }),
            ("[font]\nsize = inf\nfamily = \"Monaco\"\n", { $0.font.family = "Monaco" }),
            ("[font]\nfamily = 3\nsize = 21\n", { $0.font.size = 21 }),
            ("[window]\npadding = 10.7\nopacity = 0.5\n", { $0.window.padding = 10; $0.window.opacity = 0.5 }),
            ("[cursor]\nblink = \"yes\"\nshape = \"ibeam\"\n", { $0.cursor.shape = "ibeam" }),
            ("[cursor]\nblink = 0\nshape = \"ibeam\"\n", { $0.cursor.shape = "ibeam" }),
            ("[window]\nopacity = \"half\"\npadding = 3\n", { $0.window.padding = 3 }),
            ("[window]\nopacity = true\npadding = 3\n", { $0.window.padding = 3 }),
            ("[window]\nopacity = 1\npadding = 3\n", { $0.window.opacity = 1; $0.window.padding = 3 }),
            ("[shell]\nargs = \"-l\"\nprogram = \"/bin/bash\"\n", { $0.shell.program = "/bin/bash" }),
            ("[shell]\nargs = [\"-l\", 3]\nprogram = \"/bin/bash\"\n",
             { $0.shell.args = ["-l"]; $0.shell.program = "/bin/bash" }),
            ("[shell]\nargs = [2024-01-01, \"-l\", [\"x\"]]\n", { $0.shell.args = ["-l"] }),
            ("[diff]\ncontext_lines = \"3\"\nfont_size = 17\n", { $0.diff.fontSize = 17 }),
            ("font = 13\n[cursor]\nblink = false\n", { $0.cursor.blink = false }),
            ("editor = 13\n[cursor]\nblink = false\n", { $0.cursor.blink = false }),
            ("[editor]\nword_wrap = \"yes\"\nfont_size = 17\n",
             { $0.editor = EditorConfig(); $0.editor?.fontSize = 17 }),
            ("[approval]\nmode = 3\nauto_allow = [\"a\", 1]\nalways_ask = \"b\"\nworktree_auto_approve = true\n",
             { $0.approval = ApprovalConfig(autoAllow: ["a"], worktreeAutoApprove: true) }),
            ("[verify]\ntimeout_seconds = 10.7\nauto_send = \"yes\"\nmax_auto_rounds = 5\n",
             { $0.verify = VerifyConfig(timeoutSeconds: 10, maxAutoRounds: 5) }),
            ("[remote]\nenabled = \"yes\"\nallowed_logins = [\"a\", 1]\nallowed_origins = \"b\"\n",
             { $0.remote = RemoteConfig(); $0.remote?.allowedLogins = ["a"] }),
            ("[onboarding]\ndone = \"yes\"\n[font]\nsize = 21\n",
             { $0.onboarding = OnboardingConfig(); $0.font.size = 21 }),
        ]
        for (text, set) in cases {
            var expected = requiredDefaults
            set(&expected)
            XCTAssertEqual(try written(loadWrong(text)), try written(expected), text)
        }
    }

    /// Every section and every key, given a type none of them takes.
    func testNoKeyOfTheWrongTypeFailsTheFile() throws {
        var full = Config()
        full.diff.fontSize = 17
        full.handoff = HandoffConfig(prompt: "Stop.")
        full.onboarding = OnboardingConfig(done: true)
        full.verify = VerifyConfig(commands: [], timeoutSeconds: 5, autoSend: true, headlessAutoSend: true,
                                   maxAutoRounds: 1, lockWaitSeconds: 5, narrow: [])
        full.queue?.maxRunning = 3
        full.queue?.heavyChecks = 1
        full.queue?.checkWait = "10m"
        full.queue?.worker = "codex"
        full.queue?.reviewer = "codex"
        full.queue?.review = "off"
        full.queue?.leadTimeout = "1m"
        full.queue?.idleTimeout = "1m"
        full.queue?.timeout = "1m"
        full.queue?.retainDays = 1
        full.queue?.autoResume = 1
        full.queue?.maxReviewRounds = 1
        full.queue?.followups = "ask"
        full.sandbox?.profiles = [SandboxConfig.Profile(path: "~/Repos/site")]
        let table = try TOMLTable(string: written(full))
        for section in table.keys {
            // [font] itself is what's changed, so the kept key is elsewhere.
            let kept = section == "cursor" ? "[window]\npadding = 3\n" : "[cursor]\nblink = false\n"
            func check(_ text: String, _ path: [String]) throws {
                let config = try loadWrong(text + kept)
                XCTAssertTrue(section == "cursor" ? config.window.padding == 3 : !config.cursor.blink, text)
                XCTAssertEqual(try Config.decode(text).ignored.map(\.path), [path], text)
            }
            try check("\(section) = 2024-01-01\n", [section])
            for key in try XCTUnwrap(table[section]?.table).keys {
                try check("[\(section)]\n\(key) = 2024-01-01\n", [section, key])
            }
        }
    }

    func testATelemetryRateOfTheWrongTypeKeepsTheBuiltInOne() throws {
        let telemetry = try XCTUnwrap(loadWrong("""
        [telemetry.rates."acme-1"]
        input = 4
        output = 20.5
        [telemetry.rates."claude-opus-4-8"]
        input = "3"
        output = 1
        """).telemetry)
        XCTAssertEqual(Array(telemetry.rates.keys), ["acme-1"])
        let rates = telemetry.resolvedRates()
        XCTAssertEqual(rates["acme-1"], TelemetryRate(inputPerMTok: 4, outputPerMTok: 20.5))
        XCTAssertNotNil(rates["claude-opus-4-8"])
        XCTAssertEqual(rates["claude-opus-4-8"], TelemetryRates.defaults["claude-opus-4-8"])
    }

    func testEachIgnoredKeyIsLoggedOnce() throws {
        func messages(_ text: String) throws -> [String] { try Config.decode(text).ignored.map(\.message) }
        XCTAssertEqual(try messages("[font]\nsize = \"big\"\nfamily = \"Monaco\"\n"),
                       ["config: ignoring [font] size: expected an integer"])
        XCTAssertEqual(try messages("font = 13\n[cursor]\nblink = \"yes\"\n[telemetry.rates.acme]\ninput = 1\n"), [
            "config: ignoring [font]: expected a table",
            "config: ignoring [cursor] blink: expected true or false",
            "config: ignoring [telemetry.rates] acme: expected an input and an output price, both numbers",
        ])
        XCTAssertEqual(try messages("[window]\npadding = 10.7\nopacity = 1\n"), [])
        XCTAssertEqual(try messages("[queue]\ntimeout = 600\ncheck_wait = false\nlead_timeout = \"5m\"\n"), [],
                       "cortlandd reads these")
        XCTAssertEqual(try messages(linuxDefaultFile), [])
    }

    /// A repository's verify.toml shares `VerifyConfig`, and reads as before.
    func testVerifyTomlStillIgnoresADecimalAndTakesAnyCommandsAsSet() {
        let table = Verify.parseRepoFile(Data("timeout_seconds = 10.7\ncommands = \"make\"\nauto_send = 1\n".utf8)).table
        XCTAssertEqual(table, VerifyConfig(commands: []))
    }

    func testSavingLeavesAKeyOfTheWrongTypeUnlessItWasChanged() throws {
        func saving(_ text: String, _ change: (inout Config) -> Void) throws -> String {
            var config = try loadWrong(text)
            change(&config)
            config.save(to: path)
            return try String(contentsOfFile: path, encoding: .utf8)
        }
        XCTAssertEqual(try saving("[font]\nsize = 16\n\n[cursor]\nblink = \"yes\"\n") { $0.font.size = 42 },
                       "[font]\nsize = 42\n\n[cursor]\nblink = \"yes\"\n")
        XCTAssertEqual(try saving("[cursor]\nblink = \"yes\"\n") { $0.font.size = 42 },
                       "[cursor]\nblink = \"yes\"\n\n[font]\nsize = 42\n")
        XCTAssertEqual(try saving("[cursor]\nblink = \"yes\"\n") { $0.cursor.blink = false }, "[cursor]\nblink = false\n")
        XCTAssertEqual(try saving("[shell]\nargs = [\"-l\", 3]\n") { $0.shell.program = "/bin/bash" },
                       "[shell]\nargs = [\"-l\", 3]\nprogram = \"/bin/bash\"\n")
        XCTAssertEqual(try saving("[shell]\nargs = \"-l\"\n") { $0.shell.args = ["-i"] }, "[shell]\nargs = [ \"-i\" ]\n")
        XCTAssertEqual(try saving("[window]\npadding = 10.7\n") { $0.window.enableBlur = false },
                       "[window]\npadding = 10.7\nenable_blur = false\n")
        XCTAssertEqual(try saving("font = 13\n") { $0.font.size = 42 }, "font = { size = 42 }\n")
    }

    // MARK: - What still fails

    func testBrokenTOMLStillFails() throws {
        let text = "[font\nsize = 16\n"
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        var config = Config.load(from: path)
        XCTAssertTrue(config.loadDidFail)
        XCTAssertEqual(try? String(contentsOfFile: path + ".bak", encoding: .utf8), text)
        config.font.size = 42
        config.save(to: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), text)
    }

    // MARK: - The Linux app's default file

    /// `Config::defaultText()` in cortland-linux's src/config.cpp.
    private let linuxDefaultFile = #"""
    # Cortland configuration: ~/.config/cortland/config.toml
    #
    # Every key is listed with its default value. Changes apply live, without a
    # restart. A file that fails to parse is ignored until it parses again, so a
    # half-saved edit never resets your settings. The schema matches Cortland on
    # macOS, so the same file works on both; keys that only apply to one
    # platform are ignored on the other.

    [theme]
    # name: "omarchy" follows the current Omarchy theme live (colors.toml).
    #   Without Omarchy, Cortland uses Tokyo Night.
    name = "omarchy"

    [font]
    # family: any monospace font; "" uses the system monospace font (Omarchy
    #   points it at the font picked with omarchy-font-set).
    family = ""
    # size: points.
    size = 13
    # bold_is_bright: true | false. Bold text uses bright palette colors.
    bold_is_bright = false

    [cursor]
    # shape: "block" | "ibeam" | "underline". Programs can still change it.
    shape = "block"
    # blink: true | false
    blink = true

    [window]
    # padding: pixels of inset around the terminal content.
    padding = 14
    # opacity: 0.1 to 1.0. Omarchy's Hyprland rules already make windows
    #   translucent, so 1.0 avoids applying it twice.
    opacity = 1.0
    # ui_scale: 0.75 to 2.0. The size of the rail, sidebar, tabs, dialogs, and
    #   changes pane, leaving the terminal's text as [font] size sets it.
    #   Linux only (macOS has its own text size setting).
    ui_scale = 1.0
    # agent_avatars: true | false. Off by default. A small character at the
    #   start of each pane header (task panes and panes in split tabs) that shows
    #   the agent's state: working, needs you, done, failed, or idle, and pops
    #   out over the pane for a moment when it turns to needs you, done, or
    #   failed. It moves only while the window is active.
    agent_avatars = false

    [sidebar]
    # font_size: points for the text in the sidebar panels (Files, Search, Git,
    #   Agents, Worktrees); their smaller text and rows follow in proportion.
    #   Linux only.
    font_size = 13

    [behavior]
    # scrollback_lines: integer; -1 for unlimited.
    scrollback_lines = 10000
    # allow_hyperlinks: true | false. Ctrl+click opens links.
    allow_hyperlinks = true
    # clipboard_write: true | false. Lets programs copy to the clipboard (OSC 52).
    clipboard_write = true
    # restore_session: true | false. Reopens every tab, split, and directory from
    #   last time, including idle shells. Off by default: sessions kept running
    #   when you quit (agents, servers) come back on their own either way.
    restore_session = false
    # confirm_close: true | false. Asks before quitting or closing a tab or pane
    #   that is running something other than the shell.
    confirm_close = true
    # scroll_on_output: true | false. Jumps to the bottom when new output
    #   arrives while you're scrolled back.
    scroll_on_output = false
    # scroll_on_keystroke: true | false. Jumps to the bottom when you type.
    scroll_on_keystroke = true
    # mouse_autohide: true | false. Hides the pointer while typing in a pane.
    mouse_autohide = true
    # audible_bell: true | false. Plays the sound theme's bell on the terminal
    #   bell (through libcanberra, else PipeWire or PulseAudio).
    audible_bell = false

    [shell]
    # program: shell path; "" uses $SHELL.
    program = ""
    # args: array of strings passed to the shell, e.g. ["-l"].
    args = []
    # default_cwd: starting directory for new tabs; "~" is home.
    default_cwd = "~"
    # integration: true | false. Loads Cortland's shell integration into bash and
    #   zsh when a pane starts (working directory, prompt and command marks, and
    #   the claude/codex approval-mode wrappers) without editing your rc files.
    integration = true

    [diff]
    # context_lines: unchanged lines shown around each change.
    context_lines = 3
    # font_size: points for the changes pane's diff text; unset follows
    #   [editor] font_size.
    # font_size = 13

    [editor]
    # font_size: points for the built-in editor.
    font_size = 13
    # show_hidden_files: true | false. Shows hidden and gitignored files, dimmed,
    #   in the Files panel.
    show_hidden_files = false
    # file_open_mode: "terminal" | "builtin". Where files from the Files, Search,
    #   and Changes panels, quick open, and Ctrl+click open: $EDITOR in a new tab, or
    #   Cortland's own editor in a split beside the current pane.
    file_open_mode = "terminal"
    # font_family: the built-in editor's font. Empty uses the terminal's font.
    font_family = ""
    # word_wrap: true | false. Wraps long lines in the built-in editor.
    word_wrap = true
    # live_reload: true | false. Reloads an open file when something else (an
    #   agent, git, another editor) changes it. A file with unsaved edits asks
    #   first: Reload, or Keep Mine.
    live_reload = true
    # markdown_read_mode: true | false. Opens Markdown files rendered for reading.
    #   Either way, Ctrl+Shift+M switches between reading and editing.
    markdown_read_mode = false

    [changes]
    # show_on_agent_done: "split" | "tab" | "off". What happens when an agent
    #   finishes a turn that changed files.
    show_on_agent_done = "split"

    [verify]
    # Checks Cortland runs after an agent's turn that changed files, shown at the
    # top of the changes pane: each command runs through `sh -c` in the repository
    # (or worktree) root, one after another. Entries are a shell string, named
    # after its first word, or a table naming it:
    #   commands = ["cargo test", { name = "lint", run = "cargo clippy -- -D warnings" }]
    # A repository can set the same keys in .cortland/verify.toml (at the top
    # level or under [verify]); its commands replace these for that repository.
    # A file made on this machine runs as it is; one that came from the
    # repository's remote (a clone or pull) runs only after you allow it, and
    # Cortland asks again whenever it changes.
    commands = []
    # timeout_seconds: how long one command may run before it's stopped.
    timeout_seconds = 600
    # auto_send: hand failures to the agent whose turn it was without asking, at
    # most max_auto_rounds times in a row (reset when the checks pass).
    auto_send = false
    # headless_auto_send: the same for a task's worker with no pane, whose checks
    # run in the background (auto_send doesn't apply to it).
    headless_auto_send = true
    max_auto_rounds = 2

    [alarm]
    # enabled: look through what each agent turn changed for leaked keys, edited git
    # hooks and CI files, new install scripts and weakened tests, and say so on the
    # agent's row in the Agents panel. It only warns. A project can't change this.
    enabled = true

    [approval]
    # mode: "ask" | "auto" | "review" | "bypass". See the Mac README; applies to
    #   the next agent started in a pane.
    mode = "ask"
    auto_allow = []
    always_ask = []
    worktree_auto_approve = false

    [sandbox]
    # Sandboxed panes (Linux only; needs bubblewrap, the `bwrap` command). A
    # sandboxed pane's shell and agents see the system read-only, the pane's
    # repository or worktree read-write, and an empty home holding only shell
    # startup files and agent state (~/.claude, ~/.codex, ...): never ~/.ssh,
    # ~/.aws, ~/.gnupg, or the rest of home.
    # enabled: true | false. New panes start sandboxed.
    enabled = false
    # auto_approve: true | false. Agent edits inside a sandboxed pane's workspace
    #   are approved without review (always_ask still asks), and agents started
    #   there begin in auto mode.
    auto_approve = true
    # allow_network: true | false. Sandboxed panes keep network access.
    allow_network = true
    # extra_rw, extra_ro: more paths to mount read-write or read-only, e.g.
    #   ["~/notes"]. ~ is your home; paths that don't exist are skipped.
    extra_rw = []
    extra_ro = []
    # env: environment variables passed in. Only an allowlist (PATH, HOME, LANG,
    #   TERM, ...) gets into a sandbox, so tokens in your environment stay out;
    #   name any an agent needs, e.g. ["ANTHROPIC_API_KEY"].
    env = []
    # Per-repository settings: a [[sandbox.profile]] for a path applies to
    # sandboxed panes in that repository and its worktrees (the longest matching
    # path wins). It adds extra_rw, extra_ro and env, and allow_network = false
    # keeps its panes offline. Example:
    #   [[sandbox.profile]]
    #   path = "~/Repos/site"
    #   extra_ro = ["~/Repos/shared-assets"]
    #   env = ["NETLIFY_AUTH_TOKEN"]
    #   allow_network = true

    [telemetry]
    # Prices (USD per million tokens) for the Agents panel's cost column. The
    # built-in card covers current Claude models; add an entry only to override a
    # price or add a model. Keys match a model id or its prefix. cache_read is
    # optional (otherwise 0.1x input); cache writes are 1.25x/2x input. Example:
    #   [telemetry.rates."claude-opus-5-5"]
    #   input = 4.0
    #   output = 20.0
    #   cache_read = 0.20

    [handoff]
    # "Continue in Fresh Session" (right-click a tab) asks the agent to write a
    # handoff file to .cortland/handoffs/ in the pane's directory, then opens a
    # fresh session of the same CLI that reads it. prompt replaces the request;
    # {path} in it becomes the file's path.
    # prompt = "Summarize where we are into {path}."

    [notifications]
    # Desktop notifications when an agent needs you or finishes. Off by default.
    enabled = false
    needs_input = false
    finished = false
    command_failed = false
    long_running_command = false
    long_running_threshold_seconds = 30
    background_grace_seconds = 0

    [remote]
    # Remote HTTP API (cortland-api, Linux only), published through Tailscale Serve.
    # Off by default. allowed_logins empty = the desktop's own Tailscale login.
    # allowed_origins: browser origins (e.g. "https://homelab.example.ts.net").
    enabled = false
    allowed_logins = []
    allowed_origins = []

    [skills]
    # Optional skills Cortland installs alongside cortland-panes for each
    # integrated agent.
    # delegate: hand a task to a worker agent in a split pane and review it. On by
    # default; it costs nothing until you ask for it. Set false to remove the
    # copies Cortland installed.
    delegate = true

    [tasks]
    # headless_workers: start `cortland-ctl task spawn` workers with no pane. They
    # run in cortlandd and are listed in the Agents inbox, where Enter opens one in
    # a pane. --headless and --pane on task spawn override this per worker.
    headless_workers = false

    [sessions]
    # Persistent terminal sessions (cortlandd). When true, quitting Cortland leaves
    # shells and agents running in cortlandd and reattaches them on the next launch.
    # Set to false to stop all sessions when quitting.
    keep_running_on_quit = true
    """#
}
