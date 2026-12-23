import XCTest
@testable import Cortland

/// Preferences > Agents > Remove…: a preview first, then only what Cortland
/// wrote goes. The person's own hooks, settings, skills and symlinks stay, and
/// anything Cortland can't account for makes it refuse, changing nothing.
/// Every test installs for real into a temp home with a temp "bundle".
@MainActor
final class AgentIntegrationRemovalTests: XCTestCase {
    typealias Agent = AgentIntegrationInstaller.AgentID
    private let fm = FileManager.default
    private var root: URL!
    private var home: URL!
    private var helpers: URL!
    private var skills: [String: URL] = [:]

    private var claudeSettings: URL { home.appendingPathComponent(".claude/settings.json") }
    private var codexConfig: URL { home.appendingPathComponent(".codex/config.toml") }
    private var piExtension: URL { home.appendingPathComponent(".pi/agent/extensions/cortland-status.ts") }
    private var agyHooks: URL { home.appendingPathComponent(".gemini/config/hooks.json") }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("removal-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        // A space in the bundle path: install quotes the helper, and removal
        // must still recognise it.
        helpers = root.appendingPathComponent("Cortland Dev.app/Contents/MacOS")
        try fm.createDirectory(at: helpers, withIntermediateDirectories: true)
        for helper in ["cortland-agent-status", "cortland-telemetry"] {
            let url = helpers.appendingPathComponent(helper)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        for name in ["cortland-panes", "cortland-queue", "delegate", "second-opinion"] {
            let dir = root.appendingPathComponent("Cortland Dev.app/Contents/Resources/skills/\(name)")
            try fm.createDirectory(at: dir.appendingPathComponent("agents"), withIntermediateDirectories: true)
            try Data("# \(name)\n".utf8).write(to: dir.appendingPathComponent("SKILL.md"))
            try Data("name: \(name)\n".utf8).write(to: dir.appendingPathComponent("agents/openai.yaml"))
            skills[name] = dir
        }
        for dir in [".claude", ".codex", ".pi/agent", ".gemini/antigravity-cli"] {
            try fm.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    // MARK: - Helpers

    private func install(_ agent: Agent) throws {
        let errors = try AgentIntegrationInstaller.install(
            agent, home: home, helperDirectory: helpers,
            bundledSkill: skills["cortland-panes"], bundledQueueSkill: skills["cortland-queue"],
            bundledDelegateSkill: skills["delegate"], bundledSecondOpinionSkill: skills["second-opinion"]
        )
        XCTAssertEqual(errors, [])
    }

    private func plan(_ agent: Agent) -> AgentIntegrationRemoval.Plan {
        AgentIntegrationRemoval.plan(agent, home: home, bundledSkills: skills)
    }

    private func remove(_ agent: Agent) -> String? {
        AgentIntegrationRemoval.remove(agent, home: home, bundledSkills: skills)
    }

    private func skillDir(_ agent: Agent, _ name: String) -> URL {
        AgentIntegrationInstaller.skillRoot(for: agent, home: home).appendingPathComponent(name)
    }

    /// Every file under home with its bytes, to prove nothing changed.
    private func snapshot() -> [String: Data] {
        var out: [String: Data] = [:]
        let walker = fm.enumerator(atPath: home.path)
        while let rel = walker?.nextObject() as? String {
            let url = home.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                out[rel] = (try? Data(contentsOf: url)) ?? Data()
            } else {
                out[rel] = Data("<dir>".utf8)
            }
        }
        return out
    }

    private func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func commands(_ settings: [String: Any], _ event: String) -> [String] {
        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        return (hooks[event] as? [[String: Any]] ?? []).flatMap {
            ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
        }
    }

    // MARK: - Signatures

    func testHelperSignatureReadsBareAndQuotedPaths() {
        XCTAssertEqual(AgentIntegrationRemoval.helperSignature("/a/b/cortland-agent-status busy"), "cortland-agent-status busy")
        XCTAssertEqual(AgentIntegrationRemoval.helperSignature("'/a b/cortland-telemetry' codex"), "cortland-telemetry codex")
        XCTAssertEqual(AgentIntegrationRemoval.helperSignature("/a/cortland-telemetry"), "cortland-telemetry")
        XCTAssertNil(AgentIntegrationRemoval.helperSignature("/a/my-tool busy"))
        XCTAssertNil(AgentIntegrationRemoval.helperSignature("sh -c '/a/cortland-agent-status busy'"))
    }

    func testOwnedHooksAreExactlyWhatInstallWrites() {
        XCTAssertTrue(AgentIntegrationRemoval.isOwnedHook(.claude, event: "Stop", command: "/x/cortland-agent-status done"))
        XCTAssertTrue(AgentIntegrationRemoval.isOwnedHook(.claude, event: "PreToolUse", command: "/x/cortland-agent-status edit-gate"))
        XCTAssertFalse(AgentIntegrationRemoval.isOwnedHook(.claude, event: "Stop", command: "/x/cortland-agent-status busy"))
        XCTAssertFalse(AgentIntegrationRemoval.isOwnedHook(.codex, event: "PreToolUse", command: "/x/cortland-agent-status edit-gate"))
        XCTAssertTrue(AgentIntegrationRemoval.isOwnedHook(.codex, event: "Stop", command: "/x/cortland-telemetry codex"))
        // A pre-rename helper is Cortland's on any event.
        XCTAssertTrue(AgentIntegrationRemoval.isOwnedHook(.claude, event: "Whatever", command: "/old/sidekick-agent-status busy"))
    }

    // MARK: - Nothing to remove

    func testNothingInstalledIsNotRemovable() {
        for agent in Agent.allCases {
            let p = plan(agent)
            XCTAssertNil(p.error, "\(agent)")
            XCTAssertEqual(p.changes, [], "\(agent)")
            XCTAssertFalse(p.removable, "\(agent)")
        }
    }

    // MARK: - Claude

    func testPreviewListsChangesAndKeepsAndChangesNothing() throws {
        try install(.claude)
        let before = snapshot()
        let p = plan(.claude)
        XCTAssertTrue(p.ok)
        XCTAssertTrue(p.removable)
        XCTAssertEqual(p.changes.count, 2)
        XCTAssertTrue(p.changes[0].hasPrefix("Remove Cortland's "), p.changes[0])
        XCTAssertTrue(p.changes[0].contains("~/.claude/settings.json"))
        XCTAssertTrue(p.changes[0].contains("PreToolUse"))
        XCTAssertEqual(p.changes[1], "Delete Cortland's skills from ~/.claude/skills: cortland-panes, cortland-queue, delegate, second-opinion")
        XCTAssertTrue(p.keeps.contains("Your other settings in ~/.claude/settings.json"))
        XCTAssertTrue(p.keeps.last!.hasPrefix("The helpers"))
        // Previewing (and cancelling) writes nothing.
        XCTAssertEqual(snapshot(), before)
    }

    func testRemoveClaudeKeepsUsersHooksAndSettings() throws {
        try fm.createDirectory(at: claudeSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        {"model": "opus", "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}],
         "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/local/bin/guard"}]}]}}
        """#.utf8).write(to: claudeSettings)
        try install(.claude)
        XCTAssertTrue(AgentIntegrationInstaller.integrationInstalled(.claude, home: home))

        let p = plan(.claude)
        XCTAssertTrue(p.keeps.contains("Your other settings in ~/.claude/settings.json, and your 2 other hooks"), "\(p.keeps)")
        XCTAssertNil(remove(.claude))

        let settings = try json(claudeSettings)
        XCTAssertEqual(settings["model"] as? String, "opus")
        XCTAssertEqual(commands(settings, "Stop"), ["say done"])
        XCTAssertEqual(commands(settings, "PreToolUse"), ["/usr/local/bin/guard"])
        XCTAssertFalse(String(decoding: try Data(contentsOf: claudeSettings), as: UTF8.self).contains("cortland-"))
        XCTAssertFalse(AgentIntegrationInstaller.integrationInstalled(.claude, home: home))
        for name in ["cortland-panes", "cortland-queue", "delegate", "second-opinion"] {
            XCTAssertFalse(fm.fileExists(atPath: skillDir(.claude, name).path), name)
        }
        // The launch reconcile leaves it alone from now on.
        let outcomes = AgentIntegrationInstaller.reconcile(home: home, helperDirectory: helpers, agents: [.claude],
                                                           bundledSkill: skills["cortland-panes"])
        XCTAssertEqual(outcomes[.claude], .notInstalled)
        XCTAssertFalse(AgentIntegrationInstaller.integrationInstalled(.claude, home: home))
        // Nothing left: Remove… is no longer offered.
        XCTAssertFalse(plan(.claude).removable)
    }

    func testRemovingOnlyCortlandsHooksDropsTheHooksKey() throws {
        try install(.claude)
        XCTAssertNil(remove(.claude))
        let settings = try json(claudeSettings)
        XCTAssertNil(settings["hooks"])
    }

    func testRefusesWhenAHelperRunsInAWayCortlandDidNotWrite() throws {
        try install(.claude)
        var settings = try json(claudeSettings)
        var hooks = settings["hooks"] as! [String: Any]
        hooks["UserPromptSubmit"] = [["hooks": [["type": "command",
                                                 "command": "\(helpers.path)/cortland-agent-status busy --verbose"]]]]
        settings["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: settings).write(to: claudeSettings)
        let before = snapshot()

        let p = plan(.claude)
        XCTAssertFalse(p.ok)
        XCTAssertTrue(p.removable, "Remove… stays offered so it can say why")
        XCTAssertTrue(p.error!.contains("hooks.UserPromptSubmit"), p.error!)
        XCTAssertTrue(p.error!.contains("nothing was changed"))
        XCTAssertEqual(p.keeps, [])
        XCTAssertNotNil(remove(.claude))
        XCTAssertEqual(snapshot(), before)
    }

    func testRefusesOnInvalidJSON() throws {
        try install(.claude)
        try Data("{ not json".utf8).write(to: claudeSettings)
        let before = snapshot()
        XCTAssertTrue(plan(.claude).error!.contains("isn't a valid JSON object"))
        XCTAssertNotNil(remove(.claude))
        XCTAssertEqual(snapshot(), before)
    }

    func testSymlinkedSettingsAreEditedThroughTheLink() throws {
        try install(.claude)
        let dotfiles = root.appendingPathComponent("dotfiles/settings.json")
        try fm.createDirectory(at: dotfiles.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: claudeSettings, to: dotfiles)
        try fm.createSymbolicLink(at: claudeSettings, withDestinationURL: dotfiles)

        let p = plan(.claude)
        XCTAssertTrue(p.keeps.contains { $0.hasPrefix("~/.claude/settings.json stays a link to ") }, "\(p.keeps)")
        XCTAssertNil(remove(.claude))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: claudeSettings.path), dotfiles.path)
        XCTAssertFalse(String(decoding: try Data(contentsOf: dotfiles), as: UTF8.self).contains("cortland-agent-status"))
    }

    // MARK: - Skills

    func testUserSkillsLinksAndEditedCopiesStay() throws {
        try install(.claude)
        // An edited bundled skill, a linked one, and an unmarked delegate.
        try Data("my notes\n".utf8).write(to: skillDir(.claude, "cortland-panes").appendingPathComponent("NOTES.md"))
        let mine = root.appendingPathComponent("my-queue-skill")
        try fm.moveItem(at: skillDir(.claude, "cortland-queue"), to: mine)
        try fm.createSymbolicLink(at: skillDir(.claude, "cortland-queue"), withDestinationURL: mine)
        try fm.removeItem(at: skillDir(.claude, "delegate").appendingPathComponent(InstalledSkillRefresher.managedMarker))
        try fm.removeItem(at: skillDir(.claude, "second-opinion").appendingPathComponent(InstalledSkillRefresher.managedMarker))

        let p = plan(.claude)
        XCTAssertEqual(p.skillDirs, [])
        XCTAssertFalse(p.changes.contains { $0.hasPrefix("Delete Cortland's skills") })
        XCTAssertTrue(p.keeps.contains("~/.claude/skills/cortland-panes: it has files Cortland didn't write"), "\(p.keeps)")
        XCTAssertTrue(p.keeps.contains("~/.claude/skills/cortland-queue: a link you made"))
        XCTAssertTrue(p.keeps.contains("~/.claude/skills/delegate: your own copy"))
        XCTAssertTrue(p.keeps.contains("~/.claude/skills/second-opinion: your own copy"))

        XCTAssertNil(remove(.claude))
        XCTAssertTrue(fm.fileExists(atPath: skillDir(.claude, "cortland-panes").appendingPathComponent("NOTES.md").path))
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: skillDir(.claude, "cortland-queue").path))
        XCTAssertTrue(fm.fileExists(atPath: mine.appendingPathComponent("SKILL.md").path))
        XCTAssertTrue(fm.fileExists(atPath: skillDir(.claude, "delegate").appendingPathComponent("SKILL.md").path))
        XCTAssertTrue(fm.fileExists(atPath: skillDir(.claude, "second-opinion").appendingPathComponent("SKILL.md").path))
    }

    func testAModifiedSkillFileKeepsTheDirectory() throws {
        try install(.codex)
        try Data("# edited\n".utf8).write(to: skillDir(.codex, "cortland-queue").appendingPathComponent("SKILL.md"))
        XCTAssertNil(remove(.codex))
        XCTAssertFalse(fm.fileExists(atPath: skillDir(.codex, "cortland-panes").path))
        XCTAssertTrue(fm.fileExists(atPath: skillDir(.codex, "cortland-queue").path))
    }

    // MARK: - Codex

    func testRemoveCodexKeepsUsersHooksAndFeatures() throws {
        try fm.createDirectory(at: codexConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        model = "o3"

        [[hooks.Stop]]
        [[hooks.Stop.hooks]]
        type = "command"
        command = "say finished"
        """.utf8).write(to: codexConfig)
        try install(.codex)
        let installed = try String(contentsOf: codexConfig, encoding: .utf8)
        XCTAssertTrue(installed.contains("cortland-agent-status"))

        let p = plan(.codex)
        XCTAssertTrue(p.ok, p.error ?? "")
        XCTAssertTrue(p.changes[0].contains("~/.codex/config.toml"))
        XCTAssertTrue(p.keeps.contains { $0.contains("[features] hooks = true") })
        XCTAssertNil(remove(.codex))

        let after = try String(contentsOf: codexConfig, encoding: .utf8)
        XCTAssertFalse(after.contains("cortland-"))
        XCTAssertTrue(after.contains("model = \"o3\""))
        XCTAssertTrue(after.contains("command = \"say finished\""))
        XCTAssertEqual(installed.contains("[features]"), after.contains("[features]"))
        XCTAssertFalse(AgentIntegrationInstaller.integrationInstalled(.codex, home: home))
    }

    func testCodexRefusesOnAStrayHelperLine() throws {
        try install(.codex)
        try (try String(contentsOf: codexConfig, encoding: .utf8)
             + "\n[mcp]\nnote = \"runs cortland-telemetry by hand\"\n").write(to: codexConfig, atomically: true, encoding: .utf8)
        let before = snapshot()
        let p = plan(.codex)
        XCTAssertNotNil(p.error)
        XCTAssertTrue(p.error!.contains("~/.codex/config.toml"))
        XCTAssertNotNil(remove(.codex))
        XCTAssertEqual(snapshot(), before)
    }

    // MARK: - Pi

    func testRemovePiDeletesItsExtensionOnly() throws {
        let other = piExtension.deletingLastPathComponent().appendingPathComponent("mine.ts")
        try fm.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("// mine\n".utf8).write(to: other)
        try install(.pi)
        XCTAssertEqual(plan(.pi).changes.first, "Delete Cortland's Pi extension, ~/.pi/agent/extensions/cortland-status.ts")
        XCTAssertNil(remove(.pi))
        XCTAssertFalse(fm.fileExists(atPath: piExtension.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        XCTAssertFalse(AgentIntegrationInstaller.integrationInstalled(.pi, home: home))
    }

    func testPiRefusesAChangedExtension() throws {
        try install(.pi)
        try (try String(contentsOf: piExtension, encoding: .utf8) + "\n// my tweak\n")
            .write(to: piExtension, atomically: true, encoding: .utf8)
        let before = snapshot()
        XCTAssertTrue(plan(.pi).error!.contains("doesn't look like the extension Cortland writes"))
        XCTAssertNotNil(remove(.pi))
        XCTAssertEqual(snapshot(), before)
    }

    func testPiRefusesALinkedExtension() throws {
        try install(.pi)
        let target = root.appendingPathComponent("pi-ext.ts")
        try fm.moveItem(at: piExtension, to: target)
        try fm.createSymbolicLink(at: piExtension, withDestinationURL: target)
        XCTAssertTrue(plan(.pi).error!.contains("is a link to"))
        XCTAssertNotNil(remove(.pi))
        XCTAssertTrue(fm.fileExists(atPath: target.path))
    }

    // MARK: - Antigravity

    func testRemoveAgyKeepsOtherHookSets() throws {
        try fm.createDirectory(at: agyHooks.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"mine": {"Stop": [{"type": "command", "command": "say bye"}]}}"#.utf8).write(to: agyHooks)
        try install(.agy)
        let p = plan(.agy)
        XCTAssertTrue(p.ok, p.error ?? "")
        XCTAssertEqual(p.changes.first, "Remove Cortland's \"cortland\" hook set from ~/.gemini/config/hooks.json")
        XCTAssertTrue(p.keeps.contains("Your other hook sets in ~/.gemini/config/hooks.json (mine)"))
        XCTAssertNil(remove(.agy))
        let file = try json(agyHooks)
        XCTAssertNil(file["cortland"])
        XCTAssertNotNil(file["mine"])
        XCTAssertFalse(AgentIntegrationInstaller.integrationInstalled(.agy, home: home))
    }

    func testAgyRefusesAChangedSet() throws {
        try install(.agy)
        var file = try json(agyHooks)
        var set = file["cortland"] as! [String: Any]
        set["PreCompress"] = [["type": "command", "command": "say hi"]]
        file["cortland"] = set
        try JSONSerialization.data(withJSONObject: file).write(to: agyHooks)
        let before = snapshot()
        XCTAssertTrue(plan(.agy).error!.contains("differs from the installed template"))
        XCTAssertNotNil(remove(.agy))
        XCTAssertEqual(snapshot(), before)
    }

    func testAgyRefusesWhenAnotherSetRunsAHelper() throws {
        try install(.agy)
        var file = try json(agyHooks)
        file["mine"] = ["Stop": [["type": "command", "command": "\(helpers.path)/cortland-agent-status done"]]]
        try JSONSerialization.data(withJSONObject: file).write(to: agyHooks)
        XCTAssertTrue(plan(.agy).error!.contains("The mine hook set"))
        XCTAssertNotNil(remove(.agy))
        XCTAssertNotNil(try json(agyHooks)["cortland"])
    }

    // MARK: - Preferences preview text

    func testPreferencesPreviewSaysWhatItWillChangeAndKeep() throws {
        try install(.claude)
        let text = PreferencesWindowController.removalPreview(plan(.claude), name: "Claude Code")
        XCTAssertTrue(text.canRemove)
        XCTAssertEqual(text.title, "Removing Claude Code's integration will:")
        XCTAssertTrue(text.body.contains("–  Remove Cortland's"))
        XCTAssertTrue(text.body.contains("\n\nIt keeps:\n–  "))
    }

    func testPreferencesPreviewOffersNoRemoveWhenItWouldRefuse() throws {
        try install(.pi)
        try Data("// changed\n".utf8).write(to: piExtension)
        let text = PreferencesWindowController.removalPreview(plan(.pi), name: "Pi")
        XCTAssertFalse(text.canRemove)
        XCTAssertEqual(text.title, "Can't remove Pi's integration safely")
        XCTAssertTrue(text.body.contains("nothing was changed"))
    }
}
