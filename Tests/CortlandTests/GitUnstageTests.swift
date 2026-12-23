import XCTest
@testable import Cortland

/// Unstaging against a real temp repo, before and after its first commit (no
/// HEAD to reset to until then).
@MainActor
final class GitUnstageTests: XCTestCase {
    private nonisolated(unsafe) var repo: URL!

    override func setUpWithError() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("sk-unstage-\(UUID().uuidString)")
        self.repo = repo
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"])
        try git(["config", "user.email", "t@example.com"])
        try git(["config", "user.name", "Test"])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: repo)
    }

    @discardableResult
    private nonisolated func git(_ args: [String]) throws -> String {
        let result = try GitService().run(repositoryRoot: repo.path, arguments: args)
        XCTAssertTrue(result.succeeded, result.stderr)
        return result.stdout
    }

    private func write(_ text: String) throws {
        try text.write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
    }

    private func status() throws -> String {
        try git(["status", "--porcelain"])
    }

    /// Runs a model operation and waits for git's status to reach `expected`.
    private func expect(_ expected: String, after operation: (GitStatusModel) -> Void) throws {
        let model = GitStatusModel()
        model.setRepositoryPath(repo.path)
        operation(model)
        let reached = XCTNSPredicateExpectation(
            predicate: NSPredicate { [repo] _, _ in
                (try? GitService().run(repositoryRoot: repo!.path, arguments: ["status", "--porcelain"]))?.stdout == expected
            },
            object: nil
        )
        wait(for: [reached], timeout: 10)
    }

    func testStageUnstageAndUnbornHead() throws {
        try write("one\n")
        try git(["add", "--", "new.txt"])
        try expect("?? new.txt\n") { $0.unstage(path: "new.txt") }
        try git(["add", "."])
        try expect("?? new.txt\n") { $0.unstageAllFiles() }

        try git(["add", "."])
        try git(["commit", "-qm", "init"])
        try write("two\n")
        try git(["add", "--", "new.txt"])
        XCTAssertEqual(try status(), "M  new.txt\n")
        try expect(" M new.txt\n") { $0.unstage(path: "new.txt") }
        try git(["add", "."])
        try expect(" M new.txt\n") { $0.unstageAllFiles() }
    }

    func testUnbornHeadUnstagesAFileEditedSinceStaging() throws {
        try write("one\n")
        try git(["add", "--", "new.txt"])
        try write("two\n")
        XCTAssertTrue(try GitService().unstage(path: "new.txt", repositoryRoot: repo.path))
        XCTAssertEqual(try status(), "?? new.txt\n")
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("new.txt"), encoding: .utf8), "two\n")
    }
}
