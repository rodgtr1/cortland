import XCTest
@testable import Cortland

/// The three facts per agent (CLI on PATH, settings folder, hooks), the
/// skills an integration should have, the guidance, and what Install and
/// Reinstall report. Temp home, temp PATH: nothing real is looked at.
@MainActor
final class AgentConnectionTests: XCTestCase {
    typealias Agent = AgentIntegrationInstaller.AgentID
    private let fm = FileManager.default
    private var root: URL!
    private var home: URL!
    private var bin: URL!
    private var helpers: URL!
    private var skills: [String: URL] = [:]

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("agent-facts-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        bin = root.appendingPathComponent("bin")
        helpers = root.appendingPathComponent("Cortland.app/Contents/MacOS")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: helpers, withIntermediateDirectories: true)
        for helper in ["cortland-agent-status", "cortland-telemetry"] {
            try executable(helpers.appendingPathComponent(helper))
        }
        for name in ["cortland-panes", "cortland-queue", "delegate", "second-opinion"] {
            let dir = root.appendingPathComponent("skills/\(name)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("# \(name)\n".utf8).write(to: dir.appendingPathComponent("SKILL.md"))
            skills[name] = dir
        }
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private func executable(_ url: URL) throws {
        try Data("#!/bin/sh\n".utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func facts(_ agent: Agent, delegate: Bool = true, secondOpinion: Bool = true) -> AgentConnection.Facts {
        AgentConnection.facts(agent, home: home, searchPath: [bin.path], delegateEnabled: delegate,
                              secondOpinionEnabled: secondOpinion)
    }

    private func install(_ agent: Agent) throws {
        try AgentIntegrationInstaller.install(
            agent, home: home, helperDirectory: helpers,
            bundledSkill: skills["cortland-panes"], bundledQueueSkill: skills["cortland-queue"],
            bundledDelegateSkill: skills["delegate"], bundledSecondOpinionSkill: skills["second-opinion"]
        )
    }

    // MARK: - The three facts

    func testNothingThereIsMissing() {
        for agent in Agent.allCases {
            let f = facts(agent)
            XCTAssertFalse(f.onPath)
            XCTAssertFalse(f.detected)
            XCTAssertFalse(f.installed)
            XCTAssertEqual(f.state, .missing, "\(agent)")
        }
        XCTAssertEqual(AgentConnection.factsLine(facts(.claude)), "No claude on PATH  ·  No ~/.claude  ·  No hooks")
    }

    func testCLIOnPathWithoutSettingsIsNeverLaunched() throws {
        try executable(bin.appendingPathComponent("codex"))
        let f = facts(.codex)
        XCTAssertEqual(f.executable, bin.appendingPathComponent("codex").path)
        XCTAssertFalse(f.detected)
        XCTAssertEqual(f.state, .neverLaunched)
        XCTAssertTrue(AgentConnection.guidance(f).hasSuffix("Install creates its settings file with Cortland's hooks in it."))
        XCTAssertEqual(AgentConnection.factsLine(f), "codex on PATH  ·  ~/.codex not created yet (made on first run)  ·  No hooks")
    }

    func testANonExecutableOrDirectoryIsNotOnPath() throws {
        try Data("x".utf8).write(to: bin.appendingPathComponent("claude"))
        try fm.createDirectory(at: bin.appendingPathComponent("pi"), withIntermediateDirectories: true)
        XCTAssertFalse(facts(.claude).onPath)
        XCTAssertFalse(facts(.pi).onPath)
    }

    func testCLIAndSettingsIsReady() throws {
        try executable(bin.appendingPathComponent("claude"))
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let f = facts(.claude)
        XCTAssertEqual(f.state, .ready)
        XCTAssertEqual(AgentConnection.factsLine(f), "claude on PATH  ·  ~/.claude found  ·  No hooks")
        XCTAssertEqual(AgentConnection.guidance(f), "Found claude and its settings in ~/.claude. Installing adds Cortland's hooks there.")
    }

    func testSettingsWithoutCLIIsStale() throws {
        let folder = home.appendingPathComponent(".gemini/antigravity-cli")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(facts(.agy).state, .missing, "empty: made by Cortland for a sandboxed pane")
        try Data().write(to: folder.appendingPathComponent("settings.json"))
        let f = facts(.agy)
        XCTAssertTrue(f.detected)
        XCTAssertEqual(f.state, .stale)
        XCTAssertTrue(AgentConnection.guidance(f).hasPrefix("~/.gemini/antigravity-cli exists, but there's no agy command on PATH"))
    }

    func testGeminiAloneIsNotAntigravity() throws {
        try fm.createDirectory(at: home.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        XCTAssertFalse(facts(.agy).detected)
    }

    func testInstalledHooksWithCLIAreConnectedAndSkillsAreChecked() throws {
        try executable(bin.appendingPathComponent("claude"))
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try install(.claude)
        var f = facts(.claude)
        XCTAssertTrue(f.installed)
        XCTAssertEqual(f.state, .connected)
        XCTAssertEqual(f.missingSkills, [])
        XCTAssertEqual(AgentConnection.factsLine(f), "claude on PATH  ·  ~/.claude found  ·  Hooks installed  ·  Skills installed")
        XCTAssertNil(AgentConnection.missingSkillsLine(f))

        // A deleted skill is listed by name, and Reinstall is the way back.
        try fm.removeItem(at: home.appendingPathComponent(".claude/skills/cortland-queue"))
        f = facts(.claude)
        XCTAssertEqual(f.missingSkills, ["cortland-queue"])
        XCTAssertTrue(AgentConnection.factsLine(f).hasSuffix("Skills missing"))
        XCTAssertEqual(AgentConnection.missingSkillsLine(f), "Missing skills: cortland-queue. Reinstall adds them.")
    }

    func testDelegateCountsOnlyWhenEnabled() throws {
        try fm.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try install(.codex)
        try fm.removeItem(at: home.appendingPathComponent(".codex/skills/delegate"))
        XCTAssertEqual(facts(.codex, delegate: true).missingSkills, ["delegate"])
        XCTAssertEqual(facts(.codex, delegate: false).missingSkills, [])
        XCTAssertEqual(AgentConnection.expectedSkills(delegateEnabled: false, secondOpinionEnabled: false),
                       ["cortland-panes", "cortland-queue"])
    }

    func testSecondOpinionCountsOnlyWhenEnabled() throws {
        try fm.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try install(.codex)
        try fm.removeItem(at: home.appendingPathComponent(".codex/skills/second-opinion"))
        XCTAssertEqual(facts(.codex, secondOpinion: true).missingSkills, ["second-opinion"])
        XCTAssertEqual(facts(.codex, secondOpinion: false).missingSkills, [])
        XCTAssertEqual(AgentConnection.expectedSkills(delegateEnabled: true),
                       ["cortland-panes", "cortland-queue", "delegate", "second-opinion"])
    }

    func testALinkedSkillCounts() throws {
        try fm.createDirectory(at: home.appendingPathComponent(".pi/agent"), withIntermediateDirectories: true)
        try install(.pi)
        let skill = home.appendingPathComponent(".pi/agent/skills/cortland-panes")
        let mine = root.appendingPathComponent("mine")
        try fm.moveItem(at: skill, to: mine)
        try fm.createSymbolicLink(at: skill, withDestinationURL: mine)
        XCTAssertEqual(facts(.pi).missingSkills, [])
    }

    func testMissingSkillsAreNotListedBeforeHooks() throws {
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let f = facts(.claude)
        XCTAssertEqual(f.missingSkills.count, 4)
        XCTAssertNil(AgentConnection.missingSkillsLine(f))
        XCTAssertFalse(AgentConnection.factsLine(f).contains("Skills"))
    }

    func testDefaultSearchPathAddsTheUsualPlacesOnce() {
        let dirs = AgentConnection.defaultSearchPath(home: home, environment: ["PATH": "/usr/bin:/opt/homebrew/bin"])
        XCTAssertEqual(dirs.first, "/usr/bin")
        XCTAssertEqual(dirs.filter { $0 == "/opt/homebrew/bin" }.count, 1)
        XCTAssertTrue(dirs.contains(home.path + "/.local/bin"))
    }

    // MARK: - Install results

    func testInstallResultSaysWhatAndWhen() throws {
        let at = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9, minute: 5, second: 7)))
        let installed = AgentConnection.installResult(.init(again: false, error: nil, skillErrors: [], at: at), now: at)
        XCTAssertEqual(installed, .init(ok: true, text: "Installed at 09:05:07. Hooks and skills are up to date."))
        let again = AgentConnection.installResult(.init(again: true, error: nil, skillErrors: [], at: at), now: at)
        XCTAssertEqual(again.text, "Reinstalled at 09:05:07. Hooks and skills are up to date.")
        let later = at.addingTimeInterval(3 * 86_400)
        XCTAssertEqual(AgentConnection.installResult(.init(again: true, error: nil, skillErrors: [], at: at), now: later).text,
                       "Reinstalled at 2026-12-17 09:05. Hooks and skills are up to date.")
        let failed = AgentConnection.installResult(.init(again: true, error: "boom", skillErrors: [], at: at), now: at)
        XCTAssertEqual(failed, .init(ok: false, text: "Reinstall failed: boom"))
        let partial = AgentConnection.installResult(.init(again: false, error: nil, skillErrors: ["delegate: denied"], at: at), now: at)
        XCTAssertEqual(partial, .init(ok: false, text: "The hooks are installed, but not every skill: delegate: denied"))
    }

    func testInstallLogKeepsTheLastResultPerAgent() throws {
        let suite = "agent-install-log-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = AgentInstallLog(defaults: defaults)
        let at = Date(timeIntervalSince1970: 1_800_000_000)

        log.install(.claude, again: false, now: at) { [] }
        struct Boom: LocalizedError { var errorDescription: String? { "can't write settings" } }
        log.install(.codex, again: true, now: at) { throw Boom() }

        // A fresh reader (a reopened Preferences) sees the same.
        let reread = AgentInstallLog(defaults: defaults)
        XCTAssertEqual(reread.record(for: .claude), .init(again: false, error: nil, skillErrors: [], at: at))
        XCTAssertEqual(reread.record(for: .codex)?.error, "can't write settings")
        XCTAssertNil(reread.record(for: .pi))
        reread.set(nil, for: .claude)
        XCTAssertNil(log.record(for: .claude))
        XCTAssertNotNil(log.record(for: .codex))
    }

    func testInstallReturnsSkillErrorsWithoutFailingTheHooks() throws {
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        // A file where the skills folder should be: the skill can't be written.
        try Data("x".utf8).write(to: home.appendingPathComponent(".claude/skills"))
        let errors = try AgentIntegrationInstaller.install(
            .claude, home: home, helperDirectory: helpers,
            bundledSkill: skills["cortland-panes"], bundledQueueSkill: skills["cortland-queue"]
        )
        XCTAssertFalse(errors.isEmpty)
        XCTAssertTrue(errors[0].hasPrefix("cortland-panes: "), errors[0])
        XCTAssertTrue(AgentIntegrationInstaller.integrationInstalled(.claude, home: home))
    }
}
