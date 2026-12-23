import XCTest
@testable import Cortland

/// The skills Cortland ships (cortland-panes, delegate, cortland-queue,
/// second-opinion), matching Linux: their text is Linux's `src/agents/`
/// verbatim, cortland-queue goes wherever cortland-panes does (install and
/// launch refresh), delegate follows `[skills] delegate` and second-opinion
/// `[skills] second-opinion`.
///
/// Every file test works in a temp directory; the real skills roots are never used.
@MainActor
final class BundledSkillsTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var home: URL!
    private var helpers: URL!
    private var bundledPanes: URL!
    private var bundledQueue: URL!
    private var bundledDelegate: URL!
    private var bundledSecondOpinion: URL!
    private var claudeRoot: URL!
    private var codexRoot: URL!

    private static let skillNames = ["cortland-panes", "delegate", "cortland-queue", "second-opinion"]

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("sk-bundled-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        helpers = root.appendingPathComponent("Cortland.app/Contents/MacOS")
        let skills = root.appendingPathComponent("Cortland.app/Contents/Resources/skills")
        bundledPanes = skills.appendingPathComponent("cortland-panes")
        bundledQueue = skills.appendingPathComponent("cortland-queue")
        bundledDelegate = skills.appendingPathComponent("delegate")
        bundledSecondOpinion = skills.appendingPathComponent("second-opinion")
        claudeRoot = home.appendingPathComponent(".claude/skills")
        codexRoot = home.appendingPathComponent(".codex/skills")
        for helper in ["cortland-agent-status", "cortland-telemetry"] {
            let url = helpers.appendingPathComponent(helper)
            try write("#!/bin/sh\n", to: url)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try write("# panes v2\n", to: bundledPanes.appendingPathComponent("SKILL.md"))
        try write("name: panes\n", to: bundledPanes.appendingPathComponent("agents/openai.yaml"))
        try write("# queue v2\n", to: bundledQueue.appendingPathComponent("SKILL.md"))
        try write("name: queue\n", to: bundledQueue.appendingPathComponent("agents/openai.yaml"))
        try write("# delegate v2\n", to: bundledDelegate.appendingPathComponent("SKILL.md"))
        try write("name: delegate\n", to: bundledDelegate.appendingPathComponent("agents/openai.yaml"))
        try write("# second-opinion v2\n", to: bundledSecondOpinion.appendingPathComponent("SKILL.md"))
        try write("name: second-opinion\n", to: bundledSecondOpinion.appendingPathComponent("agents/openai.yaml"))
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private func write(_ contents: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    private func contents(of url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    private func queue(in skillsRoot: URL) -> URL {
        skillsRoot.appendingPathComponent(InstalledSkillRefresher.queueSkillName)
    }

    // MARK: - Bundling

    /// Each skill's source in this repo is what build-app.sh bundles, and is
    /// Linux's copy byte for byte. Skipped when the Linux checkout isn't beside
    /// this one (CI).
    func testSkillSourcesMatchLinuxVerbatim() throws {
        let linuxAgents = Self.repoRoot.deletingLastPathComponent()
            .appendingPathComponent("cortland-linux/src/agents")
        guard fm.fileExists(atPath: linuxAgents.path) else {
            throw XCTSkip("no ../cortland-linux checkout to compare against")
        }
        for name in Self.skillNames {
            for file in InstalledSkillRefresher.managedFiles {
                let mac = Self.repoRoot.appendingPathComponent(".claude/skills/\(name)/\(file)")
                let linux = linuxAgents.appendingPathComponent("\(name)/\(file)")
                XCTAssertEqual(try Data(contentsOf: mac), try Data(contentsOf: linux), "\(name)/\(file)")
            }
        }
    }

    func testEverySkillSourceExistsAndNamesItself() throws {
        for name in Self.skillNames {
            let dir = Self.repoRoot.appendingPathComponent(".claude/skills/\(name)")
            for file in InstalledSkillRefresher.managedFiles {
                XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(file).path), "\(name)/\(file)")
            }
            let skill = try contents(of: dir.appendingPathComponent("SKILL.md"))
            XCTAssertTrue(skill.hasPrefix("---\nname: \(name)\n"), "\(name)/SKILL.md frontmatter")
        }
    }

    /// Agents see only the description until they open the skill, and Claude
    /// Code cuts it short when the person has many skills.
    func testPanesSkillDescriptionOpensWithAskingForProof() throws {
        let file = Self.repoRoot.appendingPathComponent(".claude/skills/cortland-panes/SKILL.md")
        let prefix = "description: "
        let line = try XCTUnwrap(contents(of: file).components(separatedBy: "\n").first { $0.hasPrefix(prefix) })
        let start = line.dropFirst(prefix.count).prefix(150)
        for s in ["\"prove it\"", "\"show me it works\""] {
            XCTAssertTrue(start.contains(s), s)
        }
    }

    /// Planners, leads and drafters load cortland-queue; workers and reviewers
    /// have their briefs (Queue.workerPart, Queue.reviewerPart).
    func testQueueSkillIsForPlannersLeadsAndDraftersOnly() throws {
        let dir = Self.repoRoot.appendingPathComponent(".claude/skills/cortland-queue")
        let skill = try contents(of: dir.appendingPathComponent("SKILL.md"))
        let description = try XCTUnwrap(skill.components(separatedBy: "\n").first { $0.hasPrefix("description: ") })
        for s in ["Plan work with an agent", "kind=\"question\"", "kind=\"draft\"",
                  "Queue workers and reviewers don't need it, as their briefs carry their instructions."] {
            XCTAssertTrue(description.contains(s), s)
        }
        for s in ["Do queue item q", "Review queue item q", "## Working on a queue item", "## Does it belong on this stack?",
                  "## Is it known already?", "## Reviewing"] {
            XCTAssertFalse(skill.contains(s), s)
        }
        for s in ["## Planning work with the person", "## You'll be asked: the stack's lead", "## Asked to draft an answer"] {
            XCTAssertTrue(skill.contains(s), s)
        }
        XCTAssertEqual(try fm.subpathsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".md") }, ["SKILL.md"])
    }

    func testTheRepoHasItsNotesForAgents() throws {
        XCTAssertEqual(try contents(of: Self.repoRoot.appendingPathComponent("CLAUDE.md")), "@AGENTS.md\n")
        let notes = try contents(of: Self.repoRoot.appendingPathComponent("AGENTS.md"))
        for s in ["swift build", "./build-app.sh", ".cortland/test", "CORTLAND_SOCKET_PATH", ".claude/skills/"] {
            XCTAssertTrue(notes.contains(s), s)
        }
    }

    func testBuildAppBundlesEverySkill() throws {
        let script = try contents(of: Self.repoRoot.appendingPathComponent("build-app.sh"))
        for name in Self.skillNames {
            XCTAssertTrue(script.contains("\".claude/skills/\(name)\""), "build-app.sh copies \(name)")
            XCTAssertTrue(script.contains("Contents/Resources/skills/\(name)\""), "build-app.sh bundles \(name)")
        }
    }

    func testSourceInstallerInstallsQueueBesidePanes() throws {
        let script = try contents(of: Self.repoRoot.appendingPathComponent("scripts/install-agent-status-hooks"))
        XCTAssertTrue(script.contains("/.claude/skills/cortland-queue\""))
        XCTAssertTrue(script.contains("\"${skill_root}/cortland-queue/SKILL.md\""))
        XCTAssertTrue(script.contains("\"${skill_root}/cortland-queue/agents/openai.yaml\""))
    }

    // MARK: - Install

    func testInstallingAnIntegrationInstallsPanesQueueDelegateAndSecondOpinion() throws {
        try AgentIntegrationInstaller.install(
            .claude, home: home, helperDirectory: helpers,
            bundledSkill: bundledPanes, bundledQueueSkill: bundledQueue, bundledDelegateSkill: bundledDelegate,
            bundledSecondOpinionSkill: bundledSecondOpinion
        )
        XCTAssertEqual(try contents(of: claudeRoot.appendingPathComponent("cortland-panes/SKILL.md")), "# panes v2\n")
        XCTAssertEqual(try contents(of: queue(in: claudeRoot).appendingPathComponent("SKILL.md")), "# queue v2\n")
        XCTAssertEqual(
            try contents(of: queue(in: claudeRoot).appendingPathComponent("agents/openai.yaml")), "name: queue\n"
        )
        XCTAssertEqual(try contents(of: claudeRoot.appendingPathComponent("delegate/SKILL.md")), "# delegate v2\n")
        let secondOpinion = claudeRoot.appendingPathComponent("second-opinion")
        XCTAssertEqual(try contents(of: secondOpinion.appendingPathComponent("SKILL.md")), "# second-opinion v2\n")
        XCTAssertTrue(fm.fileExists(atPath: secondOpinion.appendingPathComponent(InstalledSkillRefresher.managedMarker).path))
        // Only Claude was installed.
        XCTAssertFalse(fm.fileExists(atPath: codexRoot.path))
    }

    func testInstallingWithDelegateOffInstallsQueueButNotDelegate() throws {
        // `delegateSkillToInstall()` returns nil when [skills] delegate is off.
        try AgentIntegrationInstaller.install(
            .claude, home: home, helperDirectory: helpers,
            bundledSkill: bundledPanes, bundledQueueSkill: bundledQueue, bundledDelegateSkill: nil
        )
        XCTAssertTrue(fm.fileExists(atPath: queue(in: claudeRoot).appendingPathComponent("SKILL.md").path))
        XCTAssertFalse(fm.fileExists(atPath: claudeRoot.appendingPathComponent("delegate").path))
    }

    func testInstallLeavesASymlinkedQueueAlone() throws {
        let checkout = root.appendingPathComponent("their-queue")
        try write("# theirs\n", to: checkout.appendingPathComponent("SKILL.md"))
        try fm.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: queue(in: claudeRoot), withDestinationURL: checkout)

        try InstalledSkillRefresher.install(
            into: claudeRoot, bundledSkillDirectory: bundledPanes, bundledQueueSkillDirectory: bundledQueue
        )
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: queue(in: claudeRoot).path), checkout.path)
        XCTAssertEqual(try contents(of: checkout.appendingPathComponent("SKILL.md")), "# theirs\n")
        XCTAssertEqual(try contents(of: claudeRoot.appendingPathComponent("cortland-panes/SKILL.md")), "# panes v2\n")
    }

    // MARK: - Launch refresh

    func testQueueSyncInstallsAndRefreshesOnlyBesidePanes() throws {
        // Claude has an integration made before the queue skill shipped; Codex
        // has an older queue copy; Pi was never set up.
        let piRoot = home.appendingPathComponent(".pi/agent/skills")
        try write("# panes\n", to: claudeRoot.appendingPathComponent("cortland-panes/SKILL.md"))
        try write("# panes\n", to: codexRoot.appendingPathComponent("cortland-panes/SKILL.md"))
        try write("# queue v1\n", to: queue(in: codexRoot).appendingPathComponent("SKILL.md"))

        let outcomes = InstalledSkillRefresher.syncQueueSkill(
            bundledSkillDirectory: bundledQueue, installRoots: [claudeRoot, codexRoot, piRoot]
        )

        XCTAssertEqual(outcomes[claudeRoot.path], .refreshed)
        XCTAssertEqual(outcomes[codexRoot.path], .refreshed)
        XCTAssertEqual(outcomes[piRoot.path], .notInstalled)
        for skillsRoot in [claudeRoot!, codexRoot!] {
            XCTAssertEqual(try contents(of: queue(in: skillsRoot).appendingPathComponent("SKILL.md")), "# queue v2\n")
            XCTAssertEqual(
                try contents(of: queue(in: skillsRoot).appendingPathComponent("agents/openai.yaml")), "name: queue\n"
            )
        }
        XCTAssertFalse(fm.fileExists(atPath: piRoot.path), "no skills folder for an agent that isn't set up")

        let again = InstalledSkillRefresher.syncQueueSkill(
            bundledSkillDirectory: bundledQueue, installRoots: [claudeRoot]
        )
        XCTAssertEqual(again[claudeRoot.path], .upToDate)
    }

    func testQueueSyncSkipsSymlinks() throws {
        // A symlinked cortland-panes is the user's checkout: Cortland adds nothing beside it.
        let panesCheckout = root.appendingPathComponent("their-panes")
        try write("# theirs\n", to: panesCheckout.appendingPathComponent("SKILL.md"))
        try fm.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: claudeRoot.appendingPathComponent("cortland-panes"), withDestinationURL: panesCheckout
        )
        // A symlinked cortland-queue is theirs too.
        let queueCheckout = root.appendingPathComponent("their-queue")
        try write("# their queue\n", to: queueCheckout.appendingPathComponent("SKILL.md"))
        try write("# panes\n", to: codexRoot.appendingPathComponent("cortland-panes/SKILL.md"))
        try fm.createSymbolicLink(at: queue(in: codexRoot), withDestinationURL: queueCheckout)

        let outcomes = InstalledSkillRefresher.syncQueueSkill(
            bundledSkillDirectory: bundledQueue, installRoots: [claudeRoot, codexRoot]
        )

        XCTAssertEqual(outcomes[claudeRoot.path], .skippedSymlink)
        XCTAssertEqual(outcomes[codexRoot.path], .skippedSymlink)
        XCTAssertFalse(fm.fileExists(atPath: queue(in: claudeRoot).path))
        XCTAssertEqual(try contents(of: queueCheckout.appendingPathComponent("SKILL.md")), "# their queue\n")
    }

    // MARK: - [skills] delegate

    func testSkillsDelegateConfigKey() throws {
        let path = root.appendingPathComponent("config/config.toml").path
        // A missing file is written from the default template: delegate on.
        _ = Config.load(from: path)
        let template = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(template.contains("[skills]\n"))
        XCTAssertTrue(template.contains("\ndelegate = true\n"))
        let defaults = Config.load(from: path)
        XCTAssertFalse(defaults.loadDidFail)
        XCTAssertEqual(defaults.skills?.delegate, true)

        try template.replacingOccurrences(of: "\ndelegate = true\n", with: "\ndelegate = false\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        let off = Config.load(from: path)
        XCTAssertFalse(off.loadDidFail)
        XCTAssertEqual(off.skills?.delegate, false)

        // Absent: on, as on Linux.
        XCTAssertTrue(SkillsConfig().delegate)
    }

    func testDelegateOffRemovesOnlyDelegateNotQueueOrPanes() throws {
        try InstalledSkillRefresher.install(
            into: claudeRoot, bundledSkillDirectory: bundledPanes, bundledQueueSkillDirectory: bundledQueue
        )
        InstalledSkillRefresher.setDelegateSkill(
            enabled: true, installRoots: [claudeRoot], bundledSkillDirectory: bundledDelegate
        )
        XCTAssertTrue(fm.fileExists(atPath: claudeRoot.appendingPathComponent("delegate/SKILL.md").path))

        InstalledSkillRefresher.setDelegateSkill(enabled: false, installRoots: [claudeRoot], bundledSkillDirectory: nil)

        XCTAssertFalse(fm.fileExists(atPath: claudeRoot.appendingPathComponent("delegate").path))
        XCTAssertTrue(fm.fileExists(atPath: claudeRoot.appendingPathComponent("cortland-panes/SKILL.md").path))
        XCTAssertTrue(fm.fileExists(atPath: queue(in: claudeRoot).appendingPathComponent("SKILL.md").path))
    }

    // MARK: - [skills] second-opinion

    func testSkillsSecondOpinionConfigKey() throws {
        let path = root.appendingPathComponent("config/config.toml").path
        _ = Config.load(from: path)
        let template = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(template.contains("\nsecond-opinion = true\n"))
        XCTAssertEqual(Config.load(from: path).skills?.secondOpinion, true)

        try template.replacingOccurrences(of: "\nsecond-opinion = true\n", with: "\nsecond-opinion = false\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        let off = Config.load(from: path)
        XCTAssertFalse(off.loadDidFail)
        XCTAssertEqual(off.skills?.secondOpinion, false)
        XCTAssertEqual(off.skills?.delegate, true)

        XCTAssertTrue(SkillsConfig().secondOpinion)
    }

    func testSecondOpinionOffRemovesOnlyMarkedSecondOpinion() throws {
        try InstalledSkillRefresher.install(
            into: claudeRoot, bundledSkillDirectory: bundledPanes, bundledQueueSkillDirectory: bundledQueue
        )
        InstalledSkillRefresher.setDelegateSkill(
            enabled: true, installRoots: [claudeRoot], bundledSkillDirectory: bundledDelegate
        )
        // The user's own second-opinion in Codex's root, no marker.
        let theirs = codexRoot.appendingPathComponent("second-opinion")
        try write("# mine\n", to: theirs.appendingPathComponent("SKILL.md"))
        let name = InstalledSkillRefresher.secondOpinionSkillName
        InstalledSkillRefresher.setDelegateSkill(
            enabled: true, installRoots: [claudeRoot, codexRoot], bundledSkillDirectory: bundledSecondOpinion,
            skillName: name
        )
        XCTAssertEqual(try contents(of: claudeRoot.appendingPathComponent("second-opinion/SKILL.md")), "# second-opinion v2\n")
        XCTAssertEqual(try contents(of: theirs.appendingPathComponent("SKILL.md")), "# mine\n")
        XCTAssertEqual(
            InstalledSkillRefresher.userDelegateRoots(installRoots: [claudeRoot, codexRoot], skillName: name).map(\.path),
            [codexRoot.path]
        )

        InstalledSkillRefresher.setDelegateSkill(
            enabled: false, installRoots: [claudeRoot, codexRoot], bundledSkillDirectory: nil, skillName: name
        )

        XCTAssertFalse(fm.fileExists(atPath: claudeRoot.appendingPathComponent("second-opinion").path))
        XCTAssertEqual(try contents(of: theirs.appendingPathComponent("SKILL.md")), "# mine\n")
        XCTAssertTrue(fm.fileExists(atPath: claudeRoot.appendingPathComponent("delegate/SKILL.md").path))
        XCTAssertTrue(fm.fileExists(atPath: queue(in: claudeRoot).appendingPathComponent("SKILL.md").path))
    }
}
