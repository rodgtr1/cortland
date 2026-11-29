import Cocoa
import XCTest
@testable import Cortland

/// The Worktrees panel's merge feedback: progress and result text, the merge
/// check (what Stage all would commit), whether a drafted message still
/// applies, and commit-then-merge outcomes against temporary repositories.
@MainActor
final class WorktreeMergeFeedbackTests: XCTestCase {

    // MARK: - Text

    func testActivityNamesBothBranches() {
        XCTAssertEqual(
            WorktreeMergeFeedback.activity(branch: "feature/x", target: "main", committing: false),
            "Merging 'feature/x' into 'main'…"
        )
        XCTAssertEqual(
            WorktreeMergeFeedback.activity(branch: "feature/x", target: "main", committing: true),
            "Committing & merging 'feature/x'…"
        )
    }

    func testResultLinesSayWhichStepFailed() {
        func line(_ outcome: WorktreeMergeOutcome) -> String {
            WorktreeMergeFeedback.resultLine(outcome, branch: "x", target: "main")
        }
        XCTAssertEqual(line(.merged(output: "Fast-forward", committed: false)), "✓ Merged 'x' into 'main'")
        XCTAssertEqual(line(.merged(output: "", committed: true)), "✓ Committed & merged 'x' into 'main'")
        XCTAssertEqual(line(.mergeFailed(error: "CONFLICT")), "✗ Merge of 'x' into 'main' failed")
        XCTAssertEqual(line(.commitFailed(error: "nothing to commit")), "✗ Commit in 'x' failed; nothing was merged")
        XCTAssertEqual(
            line(.committedButMergeFailed(error: "CONFLICT")),
            "✗ Committed in 'x', but merging into 'main' failed"
        )
    }

    func testDetailIsGitsOutput() {
        XCTAssertEqual(WorktreeMergeFeedback.detail(.merged(output: "Fast-forward", committed: false)), "Fast-forward")
        XCTAssertEqual(WorktreeMergeFeedback.detail(.commitFailed(error: "boom")), "boom")
        XCTAssertEqual(WorktreeMergeFeedback.detail(.committedButMergeFailed(error: "CONFLICT")), "CONFLICT")
        XCTAssertTrue(WorktreeMergeOutcome.merged(output: "", committed: false).succeeded)
        XCTAssertFalse(WorktreeMergeOutcome.mergeFailed(error: "").succeeded)
    }

    func testCheckMessages() {
        func message(ahead: Int, uncommitted: Int) -> String {
            let check = WorktreeMergeCheck(ahead: ahead, uncommitted: uncommitted, files: [])
            return WorktreeMergeFeedback.checkMessage(check, branch: "x", target: "main")
        }
        XCTAssertEqual(
            message(ahead: 0, uncommitted: 2),
            "'x' has 2 uncommitted files and no new commits ahead of 'main'. Git merge only merges committed changes: commit them in 'x' first."
        )
        XCTAssertEqual(message(ahead: 0, uncommitted: 0), "Nothing to merge: 'x' has no new commits ahead of 'main'.")
        XCTAssertEqual(
            message(ahead: 1, uncommitted: 1),
            "This merges 1 commit from 'x' into 'main'. 'x' also has 1 uncommitted file that will not be included in the merge."
        )
        XCTAssertTrue(message(ahead: 3, uncommitted: 0).hasPrefix("This runs git merge x (3 commits) in the main checkout."))
        for text in [message(ahead: 0, uncommitted: 2), message(ahead: 3, uncommitted: 0)] {
            XCTAssertFalse(text.contains("\u{2014}") || text.contains("\u{2013}"), text)
        }
    }

    func testCheckCanMergeOnlyWithCommitsAhead() {
        XCTAssertFalse(WorktreeMergeCheck(ahead: 0, uncommitted: 4, files: []).canMerge)
        XCTAssertTrue(WorktreeMergeCheck(ahead: 1, uncommitted: 0, files: []).canMerge)
        XCTAssertTrue(WorktreeMergeCheck(ahead: 1, uncommitted: 3, files: ["a", "b"]).moreFiles)
        XCTAssertFalse(WorktreeMergeCheck(ahead: 1, uncommitted: 2, files: ["a", "b"]).moreFiles)
    }

    // MARK: - Stage all listing

    func testStageAllFilesKeepsStatusColumnAndCountsEveryLine() {
        let porcelain = " M Sources/a.swift\n?? .env\nA  new.txt\n"
        let all = WorktreeMergeFeedback.stageAllFiles(fromPorcelain: porcelain)
        XCTAssertEqual(all.files, [" M Sources/a.swift", "?? .env", "A  new.txt"])
        XCTAssertEqual(all.total, 3)

        let limited = WorktreeMergeFeedback.stageAllFiles(fromPorcelain: porcelain, limit: 2)
        XCTAssertEqual(limited.files, [" M Sources/a.swift", "?? .env"])
        XCTAssertEqual(limited.total, 3)

        XCTAssertEqual(WorktreeMergeFeedback.stageAllFiles(fromPorcelain: "").total, 0)
    }

    // MARK: - Drafted message

    func testDraftAppliesOnlyToTheWorktreeItWasDraftedFor() {
        XCTAssertTrue(WorktreeMergeFeedback.draftApplies(draftedFor: "/r.worktrees/a", openDialogPath: "/r.worktrees/a"))
        XCTAssertTrue(WorktreeMergeFeedback.draftApplies(draftedFor: "/r.worktrees/a", openDialogPath: "/r.worktrees/a/"))
        XCTAssertFalse(WorktreeMergeFeedback.draftApplies(draftedFor: "/r.worktrees/a", openDialogPath: "/r.worktrees/b"))
        XCTAssertFalse(WorktreeMergeFeedback.draftApplies(draftedFor: "/r.worktrees/a", openDialogPath: nil))
    }

    func testTheMergeSpinnerShowsOnlyInTheRepositoryItRunsIn() {
        let running = "Merging feature into main…"
        XCTAssertEqual(WorktreesPanelViewController.shownActivity(running, startedIn: "/r", primaryRoot: "/r/"), running)
        XCTAssertNil(WorktreesPanelViewController.shownActivity(running, startedIn: "/r", primaryRoot: "/other"))
        XCTAssertNil(WorktreesPanelViewController.shownActivity(running, startedIn: "/r", primaryRoot: nil))
        XCTAssertNil(WorktreesPanelViewController.shownActivity(nil, startedIn: "/r", primaryRoot: "/r"))
    }

    func testADraftNeverOverwritesWhatThePersonTypedMeanwhile() {
        XCTAssertTrue(GitPanelViewController.draftMayFill(typedBefore: "", typedNow: ""))
        XCTAssertTrue(GitPanelViewController.draftMayFill(typedBefore: "wip", typedNow: "wip"))
        XCTAssertFalse(GitPanelViewController.draftMayFill(typedBefore: "", typedNow: "Fix the watcher"))
    }

    // MARK: - Real git (temporary repositories)


    @discardableResult
    private func git(_ args: [String], in directory: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = directory
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try p.run()
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    /// A repo on `main` with one commit, plus a `feature` worktree.
    private func makeRepoWithWorktree() throws -> (repo: URL, worktree: URL) {
        let fm = FileManager.default
        let repo = fm.temporaryDirectory.appendingPathComponent("wt-merge-\(UUID().uuidString)")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(atPath: repo.path + ".worktrees")
        }
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.email", "t@example.com"], in: repo)
        try git(["config", "user.name", "Test"], in: repo)
        try "line1\n".write(to: repo.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: repo)
        try git(["commit", "-qm", "init"], in: repo)
        let path = try WorktreeService().ensureWorktree(forBranch: "feature", directory: repo.path)
        return (repo, URL(fileURLWithPath: path))
    }

    // MARK: - Primary checkout

    func testPrimaryIsFirstNonBareEntryNotTheActiveLinkedWorktree() throws {
        let (repo, worktree) = try makeRepoWithWorktree()
        // The active root is the linked worktree, as `--show-toplevel` reports it.
        let listed = try WorktreeService().listWorktrees(repoRoot: worktree.path)
        let primary = try XCTUnwrap(WorktreesPanelViewController.primaryPath(in: listed))
        XCTAssertEqual(
            URL(fileURLWithPath: primary).resolvingSymlinksInPath().path,
            repo.resolvingSymlinksInPath().path
        )
    }

    func testPrimarySkipsBareEntries() {
        let bare = GitWorktree(path: "/r.git", branch: nil, head: nil, isDetached: false, isLocked: false, isBare: true)
        let main = GitWorktree(path: "/r", branch: "main", head: "a", isDetached: false, isLocked: false, isBare: false)
        let linked = GitWorktree(path: "/r-x", branch: "x", head: "b", isDetached: false, isLocked: false, isBare: false)
        XCTAssertEqual(WorktreesPanelViewController.primaryPath(in: [bare, main, linked]), "/r")
        XCTAssertNil(WorktreesPanelViewController.primaryPath(in: [bare]))
    }

    func testMessageSurvivesSwitchingWorktreesOfOneRepository() {
        XCTAssertTrue(WorktreesPanelViewController.sameRepository(messageRoot: "/r", primaryRoot: "/r/"))
        XCTAssertFalse(WorktreesPanelViewController.sameRepository(messageRoot: "/r", primaryRoot: "/other"))
        XCTAssertFalse(WorktreesPanelViewController.sameRepository(messageRoot: nil, primaryRoot: "/r"))
        XCTAssertFalse(WorktreesPanelViewController.sameRepository(messageRoot: "/r", primaryRoot: nil))
    }

    func testMergeCheckCountsCommitsAheadAndListsWhatStageAllCommits() throws {
        let (_, worktree) = try makeRepoWithWorktree()
        let service = WorktreeService()

        var check = service.mergeCheck(worktreePath: worktree.path, branch: "feature", target: "main", repoRoot: worktree.path)
        XCTAssertEqual(check, WorktreeMergeCheck(ahead: 0, uncommitted: 0, files: []))

        try "two\n".write(to: worktree.appendingPathComponent("two.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: worktree)
        try git(["commit", "-qm", "two"], in: worktree)
        // An untracked file in a new folder is listed by itself, not as the folder.
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("build"), withIntermediateDirectories: true)
        try "x".write(to: worktree.appendingPathComponent("build/out.o"), atomically: true, encoding: .utf8)
        try "changed\n".write(to: worktree.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)

        check = service.mergeCheck(worktreePath: worktree.path, branch: "feature", target: "main", repoRoot: worktree.path)
        XCTAssertEqual(check.ahead, 1)
        XCTAssertEqual(check.uncommitted, 2)
        XCTAssertEqual(Set(check.files), [" M file.txt", "?? build/out.o"])
    }

    func testCommitAllStagesEverythingAndRefusesAnEmptyMessage() throws {
        let (_, worktree) = try makeRepoWithWorktree()
        let service = WorktreeService()
        XCTAssertThrowsError(try service.commitAll(worktreePath: worktree.path, message: "  "))

        try "new\n".write(to: worktree.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try service.commitAll(worktreePath: worktree.path, message: "Add new file")
        XCTAssertTrue(try git(["status", "--porcelain"], in: worktree).isEmpty)
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], in: worktree).trimmingCharacters(in: .whitespacesAndNewlines), "Add new file")
    }

    // MARK: - Flow outcomes

    private final class FakeHost: WorktreeFlowHost {
        let directory: String
        var refreshes = 0
        init(directory: String) { self.directory = directory }
        var worktreeWindow: NSWindow? { nil }
        var worktreeTabs: [TabModel] { [] }
        func worktreeWorkingDirectory() -> String? { directory }
        func worktreeSwitchToTab(index: Int) {}
        func worktreeCreateTab(workingDirectory: String?, command: [String]?) -> Bool { true }
        func worktreeRefreshPanel() { refreshes += 1 }
    }

    private func merge(
        host: FakeHost, worktree: URL, commitMessage: String?
    ) -> WorktreeMergeOutcome? {
        let flow = WorktreeFlowController(host: host)
        let done = expectation(description: "merge finished")
        var result: WorktreeMergeOutcome?
        flow.mergeWorktree(branch: "feature", worktreePath: worktree.path, commitMessage: commitMessage) { outcome in
            result = outcome
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        return result
    }

    func testCommitThenMergeSucceeds() throws {
        let (repo, worktree) = try makeRepoWithWorktree()
        try "feature\n".write(to: worktree.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
        let host = FakeHost(directory: repo.path)

        let outcome = try XCTUnwrap(merge(host: host, worktree: worktree, commitMessage: "Add feature"))
        guard case .merged(_, let committed) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(committed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("feature.txt").path))
        XCTAssertEqual(host.refreshes, 1)
    }

    func testCommitFailureMergesNothing() throws {
        let (repo, worktree) = try makeRepoWithWorktree()
        // Nothing to commit: the commit step fails.
        let outcome = try XCTUnwrap(merge(host: FakeHost(directory: repo.path), worktree: worktree, commitMessage: "Empty"))
        guard case .commitFailed(let error) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertFalse(error.isEmpty)
    }

    func testCommittedButMergeConflicts() throws {
        let (repo, worktree) = try makeRepoWithWorktree()
        try "main side\n".write(to: repo.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try git(["commit", "-qam", "main edit"], in: repo)
        try "feature side\n".write(to: worktree.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)

        let outcome = try XCTUnwrap(merge(host: FakeHost(directory: repo.path), worktree: worktree, commitMessage: "Feature edit"))
        guard case .committedButMergeFailed(let error) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(error.contains("CONFLICT"), error)
        // The commit stays on the branch and main is left clean.
        XCTAssertEqual(try git(["log", "-1", "--format=%s", "feature"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines), "Feature edit")
        XCTAssertTrue(try git(["status", "--porcelain"], in: repo).isEmpty)
    }

    func testPlainMergeFailureIsAMergeFailure() throws {
        let (repo, worktree) = try makeRepoWithWorktree()
        // A dirty primary refuses the merge before git runs it.
        try "dirty\n".write(to: repo.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        let outcome = try XCTUnwrap(merge(host: FakeHost(directory: repo.path), worktree: worktree, commitMessage: nil))
        guard case .mergeFailed(let error) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(error.contains("uncommitted changes"), error)
    }
}
