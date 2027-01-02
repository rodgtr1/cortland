import Foundation
import XCTest
@testable import cortlandd

/// Which accepted commits are merged, asked of git together (QI.learnMerged).
final class QueueMergedTests: XCTestCase {
    private var repo = ""

    override func setUpWithError() throws {
        repo = NSTemporaryDirectory() + "cortland-merged-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try GitTrap.git(repo, "init", "-q", "-b", "main")
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: repo) }

    private func commit(_ message: String) throws -> String {
        try GitTrap.git(repo, "commit", "-q", "--allow-empty", "-m", message)
        return try GitTrap.git(repo, "rev-parse", "HEAD")
    }

    func testEachCommitsAnswerIsGits() throws {
        let merged = try (1...4).map { try commit("merged \($0)") }
        try GitTrap.git(repo, "checkout", "-qb", "item")
        let apart = try commit("not merged")
        try GitTrap.git(repo, "checkout", "-q", "main")
        let target = try commit("later")
        let missing = String(repeating: "a", count: 40)

        let cache = IntegrationCache()
        QI.learnMerged(repo, merged + [apart, target, missing, "", "--all"], target: target, cache: cache)
        func known(_ c: String) -> Bool? { cache.ancestry[[repo, c, target].joined(separator: "\n")] }
        func stays(_ c: String) -> Bool? { cache.ancestry[[repo, "merged", c].joined(separator: "\n")] }
        for c in merged + [target] {
            XCTAssertEqual(known(c), true)
            XCTAssertEqual(stays(c), true)
        }
        XCTAssertEqual(known(apart), false)
        XCTAssertNil(stays(apart), "it may be merged later")
        XCTAssertEqual(cache.ancestry.count, 2 * (merged.count + 1) + 1, "nothing of what isn't here")

        // Merged since: asked again for the new target.
        try GitTrap.git(repo, "merge", "-q", "--no-ff", "-m", "merge", "item")
        let moved = try GitTrap.git(repo, "rev-parse", "main")
        let more = try ["x", "y"].map { name in
            try GitTrap.git(repo, "checkout", "-qb", name, apart)
            return try commit(name)
        }
        QI.learnMerged(repo, [apart] + more, target: moved, cache: cache)
        XCTAssertEqual(stays(apart), true)
        for c in more { XCTAssertEqual(cache.ancestry[[repo, c, moved].joined(separator: "\n")], false) }
    }
}
