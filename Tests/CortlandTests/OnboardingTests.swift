import XCTest
@testable import Cortland

/// First-run setup: Welcome, Connect your agents (CLI, settings folder and
/// hooks shown separately), Start working; when it shows; and `[onboarding]
/// done` in config.toml.
@MainActor
final class OnboardingTests: XCTestCase {
    typealias Agent = AgentIntegrationInstaller.AgentID
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private var state: [Agent: AgentConnection.Facts] = [:]
    private var installed: [Agent] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("onboarding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "onboarding-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        for agent in Agent.allCases {
            state[agent] = .init(agent: agent, executable: nil, detected: false, installed: false, missingSkills: [])
        }
        installed = []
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
            log: AgentInstallLog(defaults: defaults)
        )
    }

    // MARK: - Steps

    func testThreeStepsInOrderWithTheirButtons() {
        let m = model()
        XCTAssertEqual(OnboardingModel.Step.allCases.map(\.title), ["Welcome to Cortland", "Connect your agents", "Start working"])
        XCTAssertEqual(m.step, .welcome)
        XCTAssertEqual(m.stepLabel, "Step 1 of 3")
        XCTAssertEqual(m.primaryTitle, "Get started")
        XCTAssertFalse(m.canGoBack)

        XCTAssertFalse(m.next())
        XCTAssertEqual(m.step, .connect)
        XCTAssertEqual(m.primaryTitle, "Next")
        XCTAssertTrue(m.canGoBack)

        XCTAssertFalse(m.next())
        XCTAssertEqual(m.step, .start)
        XCTAssertEqual(m.primaryTitle, "Done")
        XCTAssertTrue(m.isLastStep)
        XCTAssertTrue(m.next(), "Done closes the setup")

        m.back()
        XCTAssertEqual(m.step, .connect)
    }

    // MARK: - Connect

    func testConnectShowsTheThreeFactsSeparately() {
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: true, installed: false, missingSkills: [])
        state[.codex] = .init(agent: .codex, executable: "/x/codex", detected: false, installed: false, missingSkills: [])
        state[.agy] = .init(agent: .agy, executable: nil, detected: true, installed: true, missingSkills: [])
        let m = model()
        let claude = OnboardingModel.factLines(m.facts(for: .claude)!)
        XCTAssertEqual(claude.cli, "claude on PATH")
        XCTAssertEqual(claude.settings, "Settings in ~/.claude")
        XCTAssertEqual(claude.hooks, "Hooks not connected")
        let codex = OnboardingModel.factLines(m.facts(for: .codex)!)
        XCTAssertEqual(codex.settings, "No ~/.codex yet")
        let agy = OnboardingModel.factLines(m.facts(for: .agy)!)
        XCTAssertEqual(agy.cli, "No agy on PATH")
        XCTAssertEqual(agy.settings, "Settings in ~/.gemini/antigravity-cli")
        XCTAssertEqual(agy.hooks, "Hooks connected")
        XCTAssertTrue(m.note(for: .codex).contains("Run codex once"))
        XCTAssertTrue(m.note(for: .pi).hasSuffix("Skipping it is fine."))
    }

    func testOpensWithNothingSelectedAndOnlyReadyAgentsSelectable() {
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: true, installed: false, missingSkills: [])
        state[.codex] = .init(agent: .codex, executable: "/x/codex", detected: true, installed: true, missingSkills: [])
        state[.pi] = .init(agent: .pi, executable: "/x/pi", detected: false, installed: false, missingSkills: [])
        let m = model()
        XCTAssertEqual(m.selected, [])
        XCTAssertTrue(m.canSelect(.claude))
        XCTAssertFalse(m.canSelect(.codex), "already connected")
        XCTAssertFalse(m.canSelect(.pi), "Install needs the settings folder")
        m.setSelected(.pi, true)
        m.setSelected(.codex, true)
        XCTAssertEqual(m.selected, [])
        XCTAssertEqual(m.note(for: .codex), "Already connected; nothing to do. Preferences → Agents can reinstall it.")
    }

    func testConnectInstallsOnlyTheSelectedAndRecordsIt() {
        for agent in [Agent.claude, .codex, .pi] {
            state[agent] = .init(agent: agent, executable: "/x/\(agent)", detected: true, installed: false, missingSkills: [])
        }
        let m = model()
        m.setSelected(.claude, true)
        XCTAssertEqual(m.connectTitle, "Connect")
        m.setSelected(.pi, true)
        XCTAssertEqual(m.connectTitle, "Connect 2 agents")

        m.connectSelected(now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(installed, [.claude, .pi])
        XCTAssertEqual(m.selected, [])
        XCTAssertTrue(m.facts(for: .claude)!.installed, "facts are read again")
        XCTAssertTrue(m.note(for: .claude).hasPrefix("Connected."))
        XCTAssertFalse(m.note(for: .codex).hasPrefix("Connected."))
        // Preferences > Agents sees what first run did.
        XCTAssertEqual(AgentInstallLog(defaults: defaults).record(for: .pi)?.again, false)
        XCTAssertNil(AgentInstallLog(defaults: defaults).record(for: .codex))
    }

    func testAFailedConnectSaysWhy() {
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: true, installed: false, missingSkills: [])
        let m = model(failing: [.claude])
        m.setSelected(.claude, true)
        m.connectSelected()
        XCTAssertEqual(m.note(for: .claude), "Couldn't connect Claude Code: settings.json is not a JSON object.")
        XCTAssertEqual(AgentInstallLog(defaults: defaults).record(for: .claude)?.error, "settings.json is not a JSON object.")
    }

    func testCheckAgainReadsTheFactsAgain() {
        let m = model()
        XCTAssertTrue(m.noAgentFound)
        state[.codex] = .init(agent: .codex, executable: "/x/codex", detected: true, installed: false, missingSkills: [])
        XCTAssertTrue(m.noAgentFound)
        m.reloadAgents()
        XCTAssertFalse(m.noAgentFound)
        XCTAssertTrue(m.canSelect(.codex))
    }

    func testStartOffersAgentsWhoseCommandIsOnPath() {
        state[.claude] = .init(agent: .claude, executable: "/x/claude", detected: false, installed: false, missingSkills: [])
        state[.agy] = .init(agent: .agy, executable: "/x/agy", detected: true, installed: true, missingSkills: [])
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

    func testWindowRendersEachStep() throws {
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
        m.next()
        controller.render()
        let connect = texts()
        XCTAssertTrue(connect.contains("Connect your agents"))
        XCTAssertTrue(connect.contains("    claude on PATH"))
        XCTAssertTrue(connect.contains("    Settings in ~/.claude"))
        XCTAssertTrue(connect.contains("    Hooks not connected"))
        XCTAssertTrue(connect.contains("Check again"))
        m.next()
        controller.render()
        XCTAssertTrue(texts().contains("Start working"))
        XCTAssertTrue(texts().contains("Done"))
        XCTAssertFalse(texts().contains("Skip setup"))
        controller.close()
        XCTAssertEqual(dismissed, false, "closing without Done isn't finishing")
    }
}
