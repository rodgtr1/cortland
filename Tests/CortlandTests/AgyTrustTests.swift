import CortlandCore
import XCTest

final class AgyTrustTests: XCTestCase {
    private var home: String!

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "cortland-agytrust-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        AgyTrust.setHomeForTesting(home)
    }

    override func tearDown() {
        AgyTrust.setHomeForTesting("")
        try? FileManager.default.removeItem(atPath: home)
    }

    func testIsAgyCommand() {
        XCTAssertTrue(AgyTrust.isAgyCommand(["agy", "--model", "gemini-4-neon-medium", "-i"]))
        XCTAssertTrue(AgyTrust.isAgyCommand(["/usr/local/bin/agy", "-i"]))
        XCTAssertTrue(AgyTrust.isAgyCommand(["antigravity"]))
        XCTAssertFalse(AgyTrust.isAgyCommand(["claude", "--model", "opus"]))
        XCTAssertFalse(AgyTrust.isAgyCommand(["codex"]))
        XCTAssertFalse(AgyTrust.isAgyCommand([]))
    }

    func testAddAndRemoveTrustedPure() {
        var settings: [String: Any] = ["trustedWorkspaces": ["/repo/main", "/other/proj"], "theme": "dark"]
        XCTAssertEqual(AgyTrust.addTrusted(&settings, mainCheckout: "/repo/main", worktree: "/repo.worktrees/q1"), .added)
        XCTAssertEqual(settings["trustedWorkspaces"] as? [String], ["/repo/main", "/other/proj", "/repo.worktrees/q1"])
        XCTAssertEqual(settings["theme"] as? String, "dark")

        // Already present.
        XCTAssertEqual(AgyTrust.addTrusted(&settings, mainCheckout: "/repo/main", worktree: "/repo.worktrees/q1"), .alreadyThere)
        // Main not trusted.
        XCTAssertEqual(AgyTrust.addTrusted(&settings, mainCheckout: "/untrusted/main", worktree: "/untrusted/wt"), .mainNotTrusted)
        // Bad relative path.
        XCTAssertEqual(AgyTrust.addTrusted(&settings, mainCheckout: "relative", worktree: "/repo.worktrees/q2"), .badPath)
        // Missing list.
        var noList: [String: Any] = ["theme": "dark"]
        XCTAssertEqual(AgyTrust.addTrusted(&noList, mainCheckout: "/repo/main", worktree: "/repo.worktrees/q1"), .noList)

        // Remove only specified paths, keeping order.
        XCTAssertEqual(AgyTrust.removeTrusted(&settings, paths: ["/repo.worktrees/q1"]), 1)
        XCTAssertEqual(settings["trustedWorkspaces"] as? [String], ["/repo/main", "/other/proj"])
    }

    func testTrustWorktreeAndForgetGoneLeavesUserEntriesAlone() throws {
        let fm = FileManager.default
        let settingsFile = AgyTrust.settingsPath()
        try fm.createDirectory(atPath: (settingsFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)

        let mainDir = home + "/Repos/cortland"
        let wtLive = home + "/Repos/cortland.worktrees/q-live"
        let wtGone = home + "/Repos/cortland.worktrees/q-gone"
        let userGone = home + "/Repos/user-added-gone"
        try fm.createDirectory(atPath: mainDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: wtLive, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: wtGone, withIntermediateDirectories: true)

        let initial: [String: Any] = [
            "trustedWorkspaces": [mainDir, userGone],
            "otherKey": true,
        ]
        try JSONSerialization.data(withJSONObject: initial, options: .prettyPrinted)
            .write(to: URL(fileURLWithPath: settingsFile))

        var log = ""
        XCTAssertTrue(AgyTrust.trustWorktree(mainCheckout: mainDir, worktree: wtLive, log: &log))
        XCTAssertTrue(AgyTrust.trustWorktree(mainCheckout: mainDir, worktree: wtGone, log: &log))
        XCTAssertFalse(AgyTrust.trustWorktree(mainCheckout: home + "/untrusted", worktree: home + "/untrusted-wt", log: &log))

        func readTrusted() throws -> [String] {
            let data = try Data(contentsOf: URL(fileURLWithPath: settingsFile))
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(obj["otherKey"] as? Bool, true)
            return try XCTUnwrap(obj["trustedWorkspaces"] as? [String])
        }

        XCTAssertEqual(try readTrusted(), [mainDir, userGone, wtLive, wtGone])

        // Delete wtGone and run forgetGone: only wtGone is removed; mainDir, userGone, wtLive stay.
        try fm.removeItem(atPath: wtGone)
        log = ""
        AgyTrust.forgetGone(log: &log)
        XCTAssertEqual(try readTrusted(), [mainDir, userGone, wtLive])
        XCTAssertTrue(log.contains("untrusted"), log)
    }

    func testGitFileRuleIsOneFile() throws {
        XCTAssertEqual(AgyTrust.gitFileRule(worktree: "/r/a b/"), "read_file(/r/a b/.git)")
        for bad in ["", "r/a", "~/a", "/r/a*", "/r/a)b", "/r/(a", "/r/a\nb", "/r/a\r\nb", "/r/a\u{7f}b"] {
            XCTAssertNil(AgyTrust.gitFileRule(worktree: bad), bad)
        }

        let rule = try XCTUnwrap(AgyTrust.gitFileRule(worktree: "/r/a"))
        var settings: [String: Any] = [:]
        XCTAssertTrue(AgyTrust.addAllowRule(&settings, rule: rule))
        XCTAssertFalse(AgyTrust.addAllowRule(&settings, rule: rule))
        XCTAssertEqual(settings as NSDictionary, ["permissions": ["allow": [rule]]])
        XCTAssertEqual(AgyTrust.removeAllowRules(&settings, rules: ["read_file(/r/b/.git)"]), 0)
        XCTAssertEqual(AgyTrust.removeAllowRules(&settings, rules: [rule]), 1)
        XCTAssertEqual(settings as NSDictionary, ["permissions": ["allow": [String]()]])

        // Other keys and rules stay, whatever they are.
        var mixed: [String: Any] = ["permissions": ["deny": ["command(rm)"], "allow": ["command(ls)", 1] as [Any]] as [String: Any]]
        XCTAssertTrue(AgyTrust.addAllowRule(&mixed, rule: rule))
        XCTAssertEqual(mixed as NSDictionary,
                       ["permissions": ["deny": ["command(rm)"], "allow": ["command(ls)", 1, rule] as [Any]] as [String: Any]])

        // Not an object, or not a list: left as it was.
        for odd in ["x", NSNull(), ["allow": 1], ["allow": NSNull()]] as [Any] {
            var settings: [String: Any] = ["permissions": odd]
            XCTAssertFalse(AgyTrust.addAllowRule(&settings, rule: rule))
            XCTAssertEqual(AgyTrust.removeAllowRules(&settings, rules: [rule]), 0)
            XCTAssertEqual(settings as NSDictionary, ["permissions": odd])
        }
    }

    private func writeJSON(_ object: [String: Any], to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: URL(fileURLWithPath: path))
    }

    private func readJSON(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func trusted() throws -> [String]? {
        try readJSON(AgyTrust.settingsPath())["trustedWorkspaces"] as? [String]
    }

    private func allowed() throws -> [String]? {
        (try readJSON(AgyTrust.settingsPath())["permissions"] as? [String: Any])?["allow"] as? [String]
    }

    private func ledger() throws -> [[String: Any]] {
        try XCTUnwrap(readJSON(AgyTrust.ledgerPath())["entries"] as? [[String: Any]])
    }

    private func makeFolder(_ name: String) throws -> String {
        let path = home + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func testGitFileRuleGoesWithTheFolderAndThePersonsEntriesStay() throws {
        let fm = FileManager.default
        let main = try makeFolder("repo")
        let ours = try makeFolder("repo.worktrees/ours")
        let theirs = try makeFolder("repo.worktrees/theirs")
        let ownRule = try makeFolder("repo.worktrees/own-rule")
        let ctl = "command(cortland-ctl)"
        func rule(_ path: String) -> String { "read_file(\(path)/.git)" }
        // The person trusted `theirs`, and allowed `ownRule`'s .git.
        try writeJSON(["trustedWorkspaces": [main, theirs], "model": "Neon",
                       "permissions": ["allow": [ctl, rule(ownRule)], "deny": ["command(rm)"]]],
                      to: AgyTrust.settingsPath())

        var log = ""
        for _ in 0..<2 {
            for path in [ours, theirs, ownRule] {
                XCTAssertTrue(AgyTrust.trustWorktree(mainCheckout: main, worktree: path, log: &log), log)
            }
        }
        // An untrusted repository's worktree gets no rule.
        XCTAssertFalse(AgyTrust.trustWorktree(mainCheckout: home + "/other", worktree: home + "/other-wt", log: &log))
        XCTAssertEqual(try trusted(), [main, theirs, ours, ownRule])
        XCTAssertEqual(try allowed(), [ctl, rule(ownRule), rule(ours), rule(theirs)])

        let entries = try ledger()
        XCTAssertEqual(entries.map { $0["path"] as? String }, [ours, theirs, ownRule])
        XCTAssertEqual(entries.map { $0["rule"] as? String }, [rule(ours), rule(theirs), nil])
        XCTAssertEqual(entries.map { $0["trusted"] as? Bool }, [nil, false, nil])

        // Folders still there: nothing taken out.
        AgyTrust.forgetGone(log: &log)
        XCTAssertEqual(try trusted()?.count, 4)
        XCTAssertEqual(try allowed()?.count, 4)

        for path in [ours, theirs, ownRule] { try fm.removeItem(atPath: path) }
        AgyTrust.forgetGone(log: &log)
        XCTAssertEqual(try trusted(), [main, theirs])
        XCTAssertEqual(try allowed(), [ctl, rule(ownRule)])
        XCTAssertTrue(try ledger().isEmpty)
        let settings = try readJSON(AgyTrust.settingsPath())
        XCTAssertEqual(settings["model"] as? String, "Neon")
        XCTAssertEqual((settings["permissions"] as? [String: Any])?["deny"] as? [String], ["command(rm)"])
    }

    func testOddPermissionsStillTrustTheWorktree() throws {
        let main = try makeFolder("repo")
        let worktree = try makeFolder("repo.worktrees/a")
        try writeJSON(["trustedWorkspaces": [main], "permissions": "odd"], to: AgyTrust.settingsPath())
        var log = ""
        XCTAssertTrue(AgyTrust.trustWorktree(mainCheckout: main, worktree: worktree, log: &log), log)
        XCTAssertEqual(try trusted(), [main, worktree])
        XCTAssertEqual(try readJSON(AgyTrust.settingsPath())["permissions"] as? String, "odd")
        XCTAssertNil(try ledger().first?["rule"])
    }

    func testSettingsFileIsNeverMadeAndLeftAloneWhenItDoesNotParse() throws {
        let fm = FileManager.default
        let main = try makeFolder("repo")
        let worktree = try makeFolder("repo.worktrees/a")
        let path = AgyTrust.settingsPath()
        var log = ""
        XCTAssertFalse(AgyTrust.trustWorktree(mainCheckout: main, worktree: worktree, log: &log))
        XCTAssertFalse(fm.fileExists(atPath: path))

        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let broken = "{ \"trustedWorkspaces\": [\"\(main)\", "
        try broken.write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertFalse(AgyTrust.trustWorktree(mainCheckout: main, worktree: worktree, log: &log))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), broken)
        XCTAssertFalse(fm.fileExists(atPath: AgyTrust.ledgerPath()))
    }

    func testLedgerFromBeforeTheRuleStillWorks() throws {
        let main = try makeFolder("repo")
        let live = try makeFolder("repo.worktrees/live")
        let gone = home + "/repo.worktrees/gone"
        let goneRule = "read_file(\(gone)/.git)"
        // The old entry means the trust alone, so a rule for it is the person's.
        try writeJSON(["trustedWorkspaces": [main, live, gone], "permissions": ["allow": [goneRule]]],
                      to: AgyTrust.settingsPath())
        try writeJSON(["entries": [["path": live, "added": 1], ["path": gone, "added": 1]]], to: AgyTrust.ledgerPath())

        var log = ""
        AgyTrust.forgetGone(log: &log)
        XCTAssertEqual(try trusted(), [main, live])
        XCTAssertEqual(try allowed(), [goneRule])

        // One trusted by the older version gets its rule now, and both go later.
        XCTAssertTrue(AgyTrust.trustWorktree(mainCheckout: main, worktree: live, log: &log), log)
        XCTAssertEqual(try allowed(), [goneRule, "read_file(\(live)/.git)"])
        try FileManager.default.removeItem(atPath: live)
        AgyTrust.forgetGone(log: &log)
        XCTAssertEqual(try trusted(), [main])
        XCTAssertEqual(try allowed(), [goneRule])
    }
}
