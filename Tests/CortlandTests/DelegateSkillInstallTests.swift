import XCTest
@testable import Cortland

/// The delegate skill (`[skills] delegate`, on by default, Preferences → Agents).
/// Cortland marks each copy it installs with `.cortland-installed` and only
/// ever updates or removes marked copies, so a user's own `delegate` skill
/// (an unmarked directory or a symlink) is never touched.
///
/// Every test works in a temp directory; the real skills roots are never used.
final class DelegateSkillInstallTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var bundled: URL!
    private var claudeRoot: URL!
    private var codexRoot: URL!

    private var marker: String { InstalledSkillRefresher.managedMarker }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("sk-delegate-\(UUID().uuidString)")
        bundled = root.appendingPathComponent("Cortland.app/Contents/Resources/skills/delegate")
        claudeRoot = root.appendingPathComponent("home/.claude/skills")
        codexRoot = root.appendingPathComponent("home/.codex/skills")
        try write("# delegate v2\n", to: bundled.appendingPathComponent("SKILL.md"))
        try write("name: v2\n", to: bundled.appendingPathComponent("agents/openai.yaml"))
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

    private func delegate(in skillsRoot: URL) -> URL {
        skillsRoot.appendingPathComponent("delegate")
    }

    @discardableResult
    private func set(_ enabled: Bool, roots: [URL]? = nil) -> [String: Error] {
        InstalledSkillRefresher.setDelegateSkill(
            enabled: enabled,
            installRoots: roots ?? [claudeRoot, codexRoot],
            bundledSkillDirectory: bundled
        )
    }

    @MainActor
    func testOnByDefaultInConfig() {
        XCTAssertTrue(Config().skills?.delegate ?? false)
        XCTAssertTrue(SkillsConfig().delegate)
    }

    func testTurningOnInstallsAMarkedCopyInEveryRoot() throws {
        XCTAssertTrue(set(true).isEmpty)
        for skillsRoot in [claudeRoot!, codexRoot!] {
            let dir = delegate(in: skillsRoot)
            XCTAssertEqual(try contents(of: dir.appendingPathComponent("SKILL.md")), "# delegate v2\n")
            XCTAssertEqual(try contents(of: dir.appendingPathComponent("agents/openai.yaml")), "name: v2\n")
            XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(marker).path))
        }
    }

    func testTurningOffRemovesMarkedCopies() throws {
        set(true)
        XCTAssertTrue(set(false).isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: delegate(in: claudeRoot).path))
        XCTAssertFalse(fm.fileExists(atPath: delegate(in: codexRoot).path))
        // The skills roots themselves stay.
        XCTAssertTrue(fm.fileExists(atPath: claudeRoot.path))
    }

    func testOnlyMarkedCopiesAreRemoved() throws {
        // The user's own delegate in Claude's root, no marker.
        let theirs = delegate(in: claudeRoot)
        try write("# my delegate\n", to: theirs.appendingPathComponent("SKILL.md"))

        set(true)
        XCTAssertEqual(try contents(of: theirs.appendingPathComponent("SKILL.md")), "# my delegate\n",
                       "an unmarked copy is never overwritten")
        XCTAssertFalse(fm.fileExists(atPath: theirs.appendingPathComponent(marker).path))
        XCTAssertTrue(fm.fileExists(atPath: delegate(in: codexRoot).appendingPathComponent(marker).path))

        set(false)
        XCTAssertEqual(try contents(of: theirs.appendingPathComponent("SKILL.md")), "# my delegate\n",
                       "an unmarked copy is never removed")
        XCTAssertFalse(fm.fileExists(atPath: delegate(in: codexRoot).path))
        XCTAssertEqual(
            InstalledSkillRefresher.userDelegateRoots(installRoots: [claudeRoot, codexRoot]).map(\.path),
            [claudeRoot.path]
        )
    }

    func testIntegratedRootsAreThoseWithCortlandPanes() throws {
        try write("# panes\n", to: claudeRoot.appendingPathComponent("cortland-panes/SKILL.md"))
        let roots = InstalledSkillRefresher.integratedRoots(installRoots: [claudeRoot, codexRoot])
        XCTAssertEqual(roots.map(\.path), [claudeRoot.path])
        set(true, roots: roots)
        XCTAssertTrue(fm.fileExists(atPath: delegate(in: claudeRoot).appendingPathComponent("SKILL.md").path))
        XCTAssertFalse(fm.fileExists(atPath: codexRoot.path))
    }

    func testSymlinkIsSkipped() throws {
        let checkout = root.appendingPathComponent("their-delegate")
        try write("# theirs\n", to: checkout.appendingPathComponent("SKILL.md"))
        try fm.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        let link = delegate(in: codexRoot)
        try fm.createSymbolicLink(at: link, withDestinationURL: checkout)

        set(true)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), checkout.path)
        XCTAssertFalse(fm.fileExists(atPath: checkout.appendingPathComponent(marker).path))
        XCTAssertEqual(try contents(of: checkout.appendingPathComponent("SKILL.md")), "# theirs\n")

        set(false)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), checkout.path)
        XCTAssertEqual(try contents(of: checkout.appendingPathComponent("SKILL.md")), "# theirs\n")
        XCTAssertEqual(
            InstalledSkillRefresher.userDelegateRoots(installRoots: [claudeRoot, codexRoot]).map(\.path),
            [codexRoot.path]
        )
        XCTAssertEqual(
            InstalledSkillRefresher.refresh(
                bundledSkillDirectory: bundled, installRoots: [codexRoot],
                skillName: InstalledSkillRefresher.delegateSkillName, requiresMarker: true
            )[codexRoot.path],
            .skippedSymlink
        )
    }

    func testRefreshUpdatesAStaleMarkedCopy() throws {
        set(true, roots: [claudeRoot])
        let dir = delegate(in: claudeRoot)
        try write("# delegate v1\n", to: dir.appendingPathComponent("SKILL.md"))
        try fm.removeItem(at: dir.appendingPathComponent("agents/openai.yaml"))

        let outcome = InstalledSkillRefresher.refresh(
            bundledSkillDirectory: bundled, installRoots: [claudeRoot],
            skillName: InstalledSkillRefresher.delegateSkillName, requiresMarker: true
        )[claudeRoot.path]

        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(try contents(of: dir.appendingPathComponent("SKILL.md")), "# delegate v2\n")
        XCTAssertEqual(try contents(of: dir.appendingPathComponent("agents/openai.yaml")), "name: v2\n")
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(marker).path))
    }

    func testRefreshLeavesUnmarkedCopyAndNeverCreatesOne() throws {
        let theirs = delegate(in: claudeRoot)
        try write("# my delegate\n", to: theirs.appendingPathComponent("SKILL.md"))

        let outcomes = InstalledSkillRefresher.refresh(
            bundledSkillDirectory: bundled, installRoots: [claudeRoot, codexRoot],
            skillName: InstalledSkillRefresher.delegateSkillName, requiresMarker: true
        )

        XCTAssertEqual(outcomes[claudeRoot.path], .skippedUnmarked)
        XCTAssertEqual(outcomes[codexRoot.path], .notInstalled)
        XCTAssertEqual(try contents(of: theirs.appendingPathComponent("SKILL.md")), "# my delegate\n")
        XCTAssertFalse(fm.fileExists(atPath: delegate(in: codexRoot).path))
    }

    func testCortlandPanesRefreshIgnoresTheMarker() throws {
        // cortland-panes keeps its old rules: an unmarked install is refreshed.
        let panesBundled = root.appendingPathComponent("Cortland.app/Contents/Resources/skills/cortland-panes")
        try write("# panes v2\n", to: panesBundled.appendingPathComponent("SKILL.md"))
        let installed = claudeRoot.appendingPathComponent("cortland-panes")
        try write("# panes v1\n", to: installed.appendingPathComponent("SKILL.md"))

        let outcome = InstalledSkillRefresher.refresh(
            bundledSkillDirectory: panesBundled, installRoots: [claudeRoot]
        )[claudeRoot.path]

        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(try contents(of: installed.appendingPathComponent("SKILL.md")), "# panes v2\n")
    }
}
