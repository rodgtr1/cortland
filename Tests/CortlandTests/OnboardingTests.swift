import XCTest
@testable import Cortland

/// First-run setup: Welcome, the Setup checklist (find, hooks, ready), Make it
/// yours / Start working; when it shows; and `[onboarding] done` in config.toml.
@MainActor
final class OnboardingTests: XCTestCase {
    typealias Agent = AgentIntegrationInstaller.AgentID
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private var state: [Agent: AgentConnection.Facts] = [:]
    private var installed: [Agent] = []
    private var config = Config()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("onboarding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "onboarding-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        for agent in Agent.allCases {
            state[agent] = .init(agent: agent, executable: nil, detected: false, installed: false, missingSkills: [])
        }
        installed = []
        config = Config()
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func model(failing: Set<Agent> = []) -> OnboardingModel {
        OnboardingModel(
            readFacts: { [unowned self] in self.state[$0]! },
            install: { [unowned self] agent in
                struct Failed: LocalizedError { var errorDescription: String? { "settings.json is not a JSON object." } }
                if failing.contains(agent) { throw Failed() }
                self.installed.append(agent)
                self.state[agent]!.installed = true
                return []
            },
            readConfig: { [unowned self] in self.config },
            log: AgentInstallLog(defaults: defaults)
        )
    }

    // MARK: - Pages

    func testThreePagesInOrderWithTheirButtons() {
        let m = model()
        XCTAssertEqual(m.step, .welcome)
        XCTAssertEqual(m.stepLabel, "Step 1 of 3")
        XCTAssertEqual(m.primaryTitle(busy: false), "Get started")
        XCTAssertTrue(m.showsSkipSetup)
        XCTAssertFalse(m.canGoBack)

        XCTAssertTrue(m.goTo(.setup), "the checklist starts on first reaching Setup")
        XCTAssertEqual(m.setupHeading, "Setting up Cortland")
        m.back()
        XCTAssertFalse(m.goTo(.setup), "Back and forward doesn't start it again")

        m.goTo(.start)
        XCTAssertEqual(m.primaryTitle(busy: false), "Done")
        XCTAssertTrue(m.isLastStep)
        XCTAssertFalse(m.showsSkipSetup)
    }

    // MARK: - The checklist

    func testFindSpinsThenSaysWhatItFound() {
        let m = model()
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: false, installed: false, missingSkills: [])
        state[.agy] = .init(agent: .agy, executable: nil, detected: true, installed: false, missingSkills: [])
        m.goTo(.setup)
        XCTAssertEqual(m.mark(for: .find), .running)
        XCTAssertEqual(m.stageTitle(.find), "Looking for coding agents\u{2026}")
        XCTAssertEqual(m.mark(for: .hooks), .pending)
        XCTAssertEqual(m.primaryTitle(busy: true), "Checking\u{2026}")

        m.finishCheck()
        XCTAssertEqual(m.mark(for: .find), .active)
        XCTAssertEqual(m.stageTitle(.find), "Find your coding agents")
        XCTAssertEqual(m.findSummary.found, "Found Claude Code, Antigravity (Gemini).")
        XCTAssertEqual(m.findSummary.missing,
                       "Not installed: Codex, Pi. Install one any time and add its hooks from Preferences \u{2192} Agents.")
        m.advance()
        XCTAssertEqual(m.mark(for: .find), .done)
        XCTAssertEqual(m.mark(for: .hooks), .active, "the person's turn, not a spinner")
    }

    func testNoAgentsFoundMovesStraightThrough() {
        let m = model()
        m.goTo(.setup)
        m.finishCheck()
        XCTAssertEqual(m.findSummary.found, "No coding agents found. Cortland works as a plain terminal without one.")
        m.advance()
        XCTAssertTrue(m.hooksHandled, "nothing to install is finished")
    }

    func testHooksRowsInstallSkipAndRetry() {
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: true, installed: false, missingSkills: [])
        // Never run: no settings folder, but Install is offered.
        state[.codex] = .init(agent: .codex, executable: "/x/codex", detected: false, installed: false, missingSkills: [])
        state[.pi] = .init(agent: .pi, executable: "/x/pi", detected: true, installed: true, missingSkills: [])
        state[.agy] = .init(agent: .agy, executable: "/x/agy", detected: true, installed: false, missingSkills: [])
        let m = model(failing: [.agy])
        m.goTo(.setup)
        m.finishCheck()
        m.advance()

        XCTAssertEqual(m.rowState(.pi), .done)
        XCTAssertEqual(m.rowNote(.pi), "Hooks already installed.")
        XCTAssertEqual(m.rowState(.codex), .ready)
        XCTAssertEqual(m.rowNote(.codex), m.changes(.codex))
        XCTAssertEqual(m.connectable, [.claude, .codex, .agy])
        XCTAssertEqual(m.primaryTitle(busy: false), "Skip the rest")

        m.connect([.claude, .agy], now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(installed, [.claude])
        XCTAssertEqual(m.rowState(.claude), .done)
        XCTAssertEqual(m.rowNote(.claude), "Hooks installed. Sessions started from now on report to Cortland.")
        XCTAssertEqual(m.rowState(.agy), .error)
        XCTAssertEqual(m.rowNote(.agy), "settings.json is not a JSON object.")
        XCTAssertEqual(m.connectable, [.codex], "Install all counts rows still at Install")
        // Preferences > Agents sees what first run did.
        XCTAssertEqual(AgentInstallLog(defaults: defaults).record(for: .claude)?.again, false)

        m.skip(.codex)
        XCTAssertEqual(m.rowNote(.codex), "Skipped. Install its hooks later from Preferences \u{2192} Agents.")
        XCTAssertFalse(m.hooksHandled, "agy's failure is still open")
        m.skip(.agy)
        XCTAssertTrue(m.hooksHandled)
        XCTAssertEqual(m.primaryTitle(busy: false), "Continue")

        m.advance()
        XCTAssertTrue(m.setupDone)
        XCTAssertEqual(m.mark(for: .ready), .done)
        XCTAssertEqual(m.setupHeading, "Cortland is set up")
        XCTAssertEqual(m.primaryTitle(busy: false), "Next")
        XCTAssertFalse(m.showsSkipSetup)
    }

    func testEachAgentsLineNamesTheSkillsInstallAdds() {
        let m = model()
        func lines(_ skills: String) -> [Agent: String] {
            [.claude: "Adds hooks to ~/.claude/settings.json and Cortland's skills (\(skills)) to ~/.claude/skills.",
             .codex: "Adds hooks to ~/.codex/config.toml (turning on its hooks feature) and Cortland's skills (\(skills)) to ~/.codex/skills.",
             .pi: "Adds the extension ~/.pi/agent/extensions/cortland-status.ts and Cortland's skills (\(skills)) to ~/.pi/agent/skills.",
             .agy: "Adds hooks to ~/.gemini/config/hooks.json and Cortland's skills (\(skills)) to ~/.gemini/config/skills."]
        }
        func shown() -> [Agent: String] {
            Dictionary(uniqueKeysWithValues: Agent.allCases.map { ($0, m.changes($0)) })
        }
        XCTAssertEqual(shown(), lines("cortland-panes, cortland-queue, delegate, second-opinion"))
        config.skills = SkillsConfig(secondOpinion: false)
        XCTAssertEqual(shown(), lines("cortland-panes, cortland-queue, delegate"))
        config.skills = SkillsConfig(delegate: false)
        XCTAssertEqual(shown(), lines("cortland-panes, cortland-queue, second-opinion"))
    }

    func testSkipTheRestSkipsWhatIsOpen() {
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: true, installed: false, missingSkills: [])
        let m = model()
        m.goTo(.setup)
        m.finishCheck()
        m.advance()
        m.advance()
        XCTAssertEqual(m.rowState(.claude), .skipped)
        XCTAssertTrue(m.setupDone)
        XCTAssertEqual(installed, [])
    }

    func testStartOffersAgentsOnPathOrWithSettings() {
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: false, installed: false, missingSkills: [])
        state[.agy] = .init(agent: .agy, executable: nil, detected: true, installed: true, missingSkills: [])
        XCTAssertEqual(model().startableAgents, [.claude, .agy])
    }

    // MARK: - When it shows

    func testShownOnlyWhileDoneIsFalseAndNeverOverAnIntegration() {
        XCTAssertEqual(OnboardingState.decide(done: false, anyHooksInstalled: false), .show)
        XCTAssertEqual(OnboardingState.decide(done: false, anyHooksInstalled: true), .markDone)
        XCTAssertEqual(OnboardingState.decide(done: true, anyHooksInstalled: false), .nothing)
        XCTAssertEqual(OnboardingState.decide(done: nil, anyHooksInstalled: false), .nothing,
                       "an existing config without the key is an existing user")
    }

    // MARK: - [onboarding] done

    func testSetDoneAddsTheSectionAndKeepsComments() throws {
        let path = root.appendingPathComponent("config.toml").path
        try "# my comment\n[font]\nfamily = \"Menlo\"\nsize = 13\n".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertNil(OnboardingState.done(path: path))

        XCTAssertTrue(OnboardingState.setDone(false, path: path))
        XCTAssertEqual(OnboardingState.done(path: path), false)
        XCTAssertTrue(OnboardingState.setDone(true, path: path))
        XCTAssertEqual(OnboardingState.done(path: path), true)

        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("# my comment\n[font]\nfamily = \"Menlo\"\nsize = 13\n"))
        XCTAssertEqual(text.components(separatedBy: "[onboarding]").count, 2, "one section")
        XCTAssertEqual(text.components(separatedBy: "done = ").count, 2, "one key")
    }

    func testTheConfigStillLoadsWithTheSection() throws {
        let path = root.appendingPathComponent("config.toml").path
        Config().save(to: path)
        OnboardingState.setDone(false, path: path)
        let config = Config.load(from: path)
        XCTAssertFalse(config.loadDidFail)
        XCTAssertEqual(config.onboarding?.done, false)
        // Saving from Preferences keeps the key.
        config.save(to: path)
        XCTAssertEqual(OnboardingState.done(path: path), false)
    }

    func testDoneIsReadOnlyFromItsOwnSection() throws {
        let path = root.appendingPathComponent("config.toml").path
        try "[other]\ndone = false\n".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertNil(OnboardingState.done(path: path))
        OnboardingState.setDone(true, path: path)
        XCTAssertEqual(OnboardingState.done(path: path), true)
        XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).hasPrefix("[other]\ndone = false\n"))
    }

    func testSetDoneWritesThroughASymlink() throws {
        let target = root.appendingPathComponent("dotfiles/config.toml")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "[font]\n".write(to: target, atomically: true, encoding: .utf8)
        let link = root.appendingPathComponent("config.toml")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        OnboardingState.setDone(false, path: link.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertEqual(OnboardingState.done(path: target.path), false)
    }

    // MARK: - The window

    func testWindowRendersEachPage() throws {
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: true, installed: false, missingSkills: [])
        let m = model()
        let controller = OnboardingWindowController(model: m, mainWindowController: nil)
        var dismissed: Bool?
        controller.onDismiss = { dismissed = $0 }
        func texts() -> [String] {
            var out: [String] = []
            func walk(_ v: NSView) {
                if let t = v as? NSTextField { out.append(t.stringValue) }
                if let b = v as? NSButton { out.append(b.title) }
                v.subviews.forEach(walk)
            }
            walk(controller.window!.contentView!)
            return out
        }
        XCTAssertTrue(texts().contains("Welcome to Cortland"))
        XCTAssertTrue(texts().contains("Get started"))
        XCTAssertTrue(texts().contains("Skip setup"))
        m.goTo(.setup)
        controller.render()
        XCTAssertTrue(texts().contains("Looking for coding agents\u{2026}"))
        XCTAssertTrue(texts().contains("Checking\u{2026}"))
        m.finishCheck()
        m.advance()
        controller.render()
        let setup = texts()
        XCTAssertTrue(setup.contains("Claude Code"))
        XCTAssertTrue(setup.contains("Install"))
        XCTAssertTrue(setup.contains(m.changes(.claude)))
        XCTAssertTrue(setup.contains("Skip the rest"))
        m.goTo(.start)
        controller.render()
        XCTAssertTrue(texts().contains("Make it yours"))
        XCTAssertTrue(texts().contains("Start working"))
        XCTAssertTrue(texts().contains("Done"))
        XCTAssertFalse(texts().contains("Skip setup"))
        controller.close()
        XCTAssertEqual(dismissed, false, "closing without Done isn't finishing")
    }

    private func views<T: NSView>(_ controller: OnboardingWindowController, _ type: T.Type) throws -> [T] {
        SidebarPanelFixtures.all(try XCTUnwrap(controller.window?.contentView), type)
    }

    func testTheLastPageOffersTheQueueUnlessItIsOff() throws {
        let m = model()
        let controller = OnboardingWindowController(model: m, mainWindowController: nil)
        defer { controller.close() }
        m.goTo(.start)
        let note = "For bigger work (\u{2303}\u{21E7}Q): plan it with an agent. Each item is built in its own git worktree, "
            + "checked, reviewed by a second model, then left for you to accept."
        func shown() throws -> (button: Bool, note: Bool) {
            controller.render()
            return (try views(controller, NSButton.self).contains { $0.title == "Open the Queue\u{2026}" },
                    try views(controller, NSTextField.self).contains { $0.stringValue == note })
        }
        var s = try shown()
        XCTAssertTrue(s.button)
        XCTAssertTrue(s.note)
        // The three buttons are the same width, so their notes line up.
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let widths = try views(controller, NSButton.self)
            .filter { ["Open a project\u{2026}", "Recall a session\u{2026}", "Open the Queue\u{2026}"].contains($0.title) }
            .map(\.frame.width)
        XCTAssertEqual(widths.count, 3)
        XCTAssertEqual(Set(widths).count, 1, "\(widths)")

        config.queue = QueueConfig(enabled: false)
        s = try shown()
        XCTAssertFalse(s.button)
        XCTAssertFalse(s.note)
    }

    func testOpenTheQueueFinishesSetupThenOpensThePanel() throws {
        let m = model()
        let controller = OnboardingWindowController(model: m, mainWindowController: nil)
        var events: [String] = []
        controller.onDismiss = { events.append("dismissed, finished \($0)") }
        controller.openQueuePanel = { events.append("queue panel") }
        m.goTo(.start)
        controller.render()
        try XCTUnwrap(try views(controller, NSButton.self).first { $0.title == "Open the Queue\u{2026}" }).performClick(nil)
        XCTAssertEqual(events, ["dismissed, finished true", "queue panel"])
    }

    func testPrimaryTextReadsOnTheAccent() {
        XCTAssertEqual(AppTheme.readableText(on: NSColor(srgbRed: 0.54, green: 0.71, blue: 0.98, alpha: 1)), .black,
                       "a light accent gets black text")
        XCTAssertEqual(AppTheme.readableText(on: NSColor(srgbRed: 0.12, green: 0.4, blue: 0.96, alpha: 1)), .white)
    }
}
