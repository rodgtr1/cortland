import XCTest
@testable import Cortland

/// Self-healing the helper binaries in `~/.local/bin` on app launch.
///
/// `scripts/install-agent-status-hooks` copies `cortland-agent-status` there
/// once and writes hooks naming that absolute path;
/// nothing ever updated them again, so an app upgrade left the hooks running
/// weeks-old binaries — silently, because a hook that can't reach Cortland exits
/// 0 rather than disturb the agent.
///
/// Every test here works in a temp directory. The real `~/.local/bin` and
/// `~/.claude/settings.json` are never touched.
final class InstalledHelperRefreshTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var bundleDirectory: URL!
    private var installDirectory: URL!

    private let helper = "cortland-agent-status"

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("sk-helpers-\(UUID().uuidString)")
        bundleDirectory = root.appendingPathComponent("Cortland.app/Contents/MacOS")
        installDirectory = root.appendingPathComponent("local/bin")
        try fm.createDirectory(at: bundleDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: installDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    // MARK: - Helpers

    @discardableResult
    private func writeBundled(_ contents: String, named name: String? = nil) throws -> URL {
        let url = bundleDirectory.appendingPathComponent(name ?? helper)
        try Data(contents.utf8).write(to: url)
        return url
    }

    @discardableResult
    private func writeInstalled(_ contents: String, permissions: Int = 0o755, named name: String? = nil) throws -> URL {
        let url = installDirectory.appendingPathComponent(name ?? helper)
        try Data(contents.utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        return url
    }

    private func refresh(_ helpers: [String]? = nil) -> [String: InstalledHelperRefresher.Outcome] {
        InstalledHelperRefresher.refresh(
            bundleDirectory: bundleDirectory,
            installDirectory: installDirectory,
            helpers: helpers ?? [helper]
        )
    }

    private func contents(of url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    private func permissions(of url: URL) throws -> Int {
        let attributes = try fm.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    // MARK: - Differs → replaced

    func testStaleHelperIsReplacedWithTheBundledCopy() throws {
        try writeBundled("v2-current-build")
        let installed = try writeInstalled("v1-ten-days-stale")

        XCTAssertEqual(refresh()[helper], .refreshed)
        XCTAssertEqual(try contents(of: installed), "v2-current-build")
    }

    func testRefreshedHelperStaysExecutable() throws {
        // The hooks exec this path. A refreshed copy that lost its +x would turn
        // a stale-status bug into a no-status-at-all bug.
        try writeBundled("v2-current-build")
        let installed = try writeInstalled("v1-stale", permissions: 0o755)

        XCTAssertEqual(refresh()[helper], .refreshed)
        XCTAssertEqual(try permissions(of: installed), 0o755)
    }

    func testReplacementIsAtomicAndLeavesNoTempFilesBehind() throws {
        // The swap is a rename(2) over the destination, so a hook firing mid-
        // replace execs either the old inode or the new one — never a partial
        // binary. Observable here as: same path (not a new one), no leftovers.
        try writeBundled("v2-current-build")
        let installed = try writeInstalled("v1-stale")

        XCTAssertEqual(refresh()[helper], .refreshed)

        let entries = try fm.contentsOfDirectory(atPath: installDirectory.path)
        XCTAssertEqual(entries, [helper], "The temp file must be renamed into place, not left alongside")
        XCTAssertTrue(fm.isExecutableFile(atPath: installed.path))
    }

    // MARK: - Same → untouched

    func testIdenticalHelperIsLeftAlone() throws {
        try writeBundled("same-bytes")
        let installed = try writeInstalled("same-bytes")
        let before = try fm.attributesOfItem(atPath: installed.path)[.modificationDate] as? Date

        XCTAssertEqual(refresh()[helper], .upToDate)

        let after = try fm.attributesOfItem(atPath: installed.path)[.modificationDate] as? Date
        XCTAssertEqual(before, after, "An up-to-date helper must not be rewritten")
    }

    func testContentNotTimestampDecides() throws {
        // The installed copy is *newer* than the bundled one and still gets
        // replaced: the app that is launching is the source of truth for its own
        // hook protocol, so a downgrade has to roll the helper back too.
        let bundled = try writeBundled("this-builds-helper")
        let installed = try writeInstalled("some-other-helper")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: bundled.path)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: installed.path)

        XCTAssertEqual(refresh()[helper], .refreshed)
        XCTAssertEqual(try contents(of: installed), "this-builds-helper")
    }

    // MARK: - Absent → not created

    func testAbsentHelperIsNotCreated() throws {
        // No installed copy means the user never ran the installer. Creating one
        // would start managing a directory they never opted into.
        try writeBundled("v2-current-build")

        XCTAssertEqual(refresh()[helper], .notInstalled)
        XCTAssertFalse(fm.fileExists(atPath: installDirectory.appendingPathComponent(helper).path))
    }

    func testHelperMissingFromTheBundleIsNotTouched() throws {
        let installed = try writeInstalled("whatever-the-user-has")

        XCTAssertEqual(refresh()[helper], .notBundled)
        XCTAssertEqual(try contents(of: installed), "whatever-the-user-has")
    }

    func testSymlinkedHelperIsLeftAlone() throws {
        // `install -m 0755` writes a regular file, so a symlink here is the
        // user's own wiring — following it would write outside ~/.local/bin.
        try writeBundled("v2-current-build")
        let target = root.appendingPathComponent("their-own-build")
        try Data("their-own-build".utf8).write(to: target)
        try fm.createSymbolicLink(
            at: installDirectory.appendingPathComponent(helper),
            withDestinationURL: target
        )

        XCTAssertEqual(refresh()[helper], .skippedSymlink)
        XCTAssertEqual(try contents(of: target), "their-own-build")
    }

    // MARK: - Scope

    func testOnlyTheInstallerOwnedHelpersAreManaged() throws {
        // cortland-ctl and cortland-telemetry ship in the bundle but the
        // installer never copies them to ~/.local/bin, so a file of that name
        // there is not ours to replace.
        XCTAssertEqual(InstalledHelperRefresher.managedHelpers, ["cortland-agent-status"])

        try writeBundled("bundled-ctl", named: "cortland-ctl")
        let foreign = try writeInstalled("the-users-own-ctl", named: "cortland-ctl")

        _ = InstalledHelperRefresher.refresh(
            bundleDirectory: bundleDirectory,
            installDirectory: installDirectory
        )
        XCTAssertEqual(try contents(of: foreign), "the-users-own-ctl")
    }

    func testEachHelperIsRefreshedIndependently() throws {
        try writeBundled("status-v2", named: "cortland-agent-status")
        try writeBundled("other-v2", named: "other-helper")
        let status = try writeInstalled("status-v1", named: "cortland-agent-status")
        // other-helper was never installed; that must not stop the status helper
        // from being refreshed.

        let outcomes = refresh(["cortland-agent-status", "other-helper"])
        XCTAssertEqual(outcomes["cortland-agent-status"], .refreshed)
        XCTAssertEqual(outcomes["other-helper"], .notInstalled)
        XCTAssertEqual(try contents(of: status), "status-v2")
        XCTAssertFalse(fm.fileExists(atPath: installDirectory.appendingPathComponent("other-helper").path))
    }

    // MARK: - Retired helpers (cortland-mcp)

    private let retired = "cortland-mcp"

    private var appBundle: URL { root.appendingPathComponent("Cortland.app") }

    private func removeRetired() -> InstalledHelperRefresher.RetiredOutcome? {
        InstalledHelperRefresher.removeRetired(
            bundleURL: appBundle,
            bundleDirectory: bundleDirectory,
            installDirectory: installDirectory
        )[retired]
    }

    private var retiredPath: URL { installDirectory.appendingPathComponent(retired) }

    private func exists(_ url: URL) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)) != nil
    }

    func testCortlandMCPIsRetired() {
        XCTAssertEqual(InstalledHelperRefresher.retiredHelpers, ["cortland-mcp"])
        XCTAssertFalse(InstalledHelperRefresher.managedHelpers.contains("cortland-mcp"))
    }

    func testRetiredHelperNotInstalledIsLeftAlone() {
        XCTAssertEqual(removeRetired(), .notInstalled)
    }

    func testLinkIntoTheAppIsRemovedEvenWhenTheAppNoLongerShipsIt() throws {
        // The usual case after an update: the link points at the bundle's old
        // copy, which this build no longer has, so it dangles.
        try fm.createSymbolicLink(
            at: retiredPath,
            withDestinationURL: bundleDirectory.appendingPathComponent(retired)
        )

        XCTAssertEqual(removeRetired(), .removed)
        XCTAssertFalse(exists(retiredPath))
    }

    func testRelativeLinkIntoTheAppIsRemoved() throws {
        try writeBundled("mcp", named: retired)
        try fm.createSymbolicLink(
            atPath: retiredPath.path,
            withDestinationPath: "../../Cortland.app/Contents/MacOS/\(retired)"
        )

        XCTAssertEqual(removeRetired(), .removed)
        XCTAssertFalse(exists(retiredPath))
        XCTAssertTrue(exists(bundleDirectory.appendingPathComponent(retired)), "the link goes, not what it points at")
    }

    func testLinkOutsideTheAppIsKept() throws {
        let theirs = root.appendingPathComponent("my-mcp")
        try Data("their own server".utf8).write(to: theirs)
        try fm.createSymbolicLink(at: retiredPath, withDestinationURL: theirs)

        XCTAssertEqual(removeRetired(), .kept)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: retiredPath.path), theirs.path)
        XCTAssertEqual(try contents(of: theirs), "their own server")
    }

    func testLinkToASiblingOfTheAppWithAMatchingPrefixIsKept() throws {
        // "Cortland.app-old/..." starts with "Cortland.app" but is not inside it.
        let sibling = root.appendingPathComponent("Cortland.app-old/\(retired)")
        try fm.createDirectory(at: sibling.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: sibling)
        try fm.createSymbolicLink(at: retiredPath, withDestinationURL: sibling)

        XCTAssertEqual(removeRetired(), .kept)
        XCTAssertTrue(exists(retiredPath))
    }

    func testPlainFileWithNothingToCompareWithIsKept() throws {
        // This build ships no cortland-mcp, so a plain file can't be shown to be
        // Cortland's, even one an older build's installer wrote.
        try writeInstalled("#!/bin/sh\n# my own mcp server\n", named: retired)

        XCTAssertEqual(removeRetired(), .kept)
        XCTAssertEqual(try contents(of: retiredPath), "#!/bin/sh\n# my own mcp server\n")
    }

    func testPlainFileIdenticalToABundledCopyIsRemoved() throws {
        try writeBundled("mcp-build", named: retired)
        try writeInstalled("mcp-build", named: retired)

        XCTAssertEqual(removeRetired(), .removed)
        XCTAssertFalse(exists(retiredPath))
        XCTAssertTrue(exists(bundleDirectory.appendingPathComponent(retired)))
    }

    func testPlainFileDifferentFromTheBundledCopyIsKept() throws {
        try writeBundled("mcp-build", named: retired)
        try writeInstalled("their-own-mcp", named: retired)

        XCTAssertEqual(removeRetired(), .kept)
        XCTAssertEqual(try contents(of: retiredPath), "their-own-mcp")
    }

    func testRetiredCleanupLeavesManagedHelpersAlone() throws {
        let status = try writeInstalled("status", named: "cortland-agent-status")
        try fm.createSymbolicLink(
            at: retiredPath,
            withDestinationURL: bundleDirectory.appendingPathComponent(retired)
        )

        XCTAssertEqual(removeRetired(), .removed)
        XCTAssertEqual(try contents(of: status), "status")
    }

    func testMissingInstallDirectoryIsNotCreated() throws {
        // Never ran the installer at all: no ~/.local/bin to manage.
        try fm.removeItem(at: installDirectory)
        try writeBundled("v2-current-build")

        XCTAssertEqual(refresh()[helper], .notInstalled)
        XCTAssertFalse(fm.fileExists(atPath: installDirectory.path))
    }

    func testXCTestRunIsNotTreatedAsAnInstalledApp() throws {
        // The launch path self-heals only from a real .app (see the type's
        // comment on dev builds) — so nothing in this suite could reach the
        // user's ~/.local/bin even if it called refreshOnLaunch().
        XCTAssertFalse(InstalledHelperRefresher.isRunningFromAppBundle)
    }
}
