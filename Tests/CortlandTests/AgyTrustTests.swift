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
}
