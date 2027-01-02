import XCTest
import AppKit
import CortlandCore
@testable import Cortland

/// Tests for the combined Changes panel: ChangesSelection, late lookups,
/// per-root operations and discard safety, merge/remove path+branch checks,
/// PR per-root behavior, nested worktree agents, and changes pane retarget.
@MainActor
final class ChangesPanelTests: XCTestCase {
    nonisolated(unsafe) private var tempDirs: [URL] = []

    override func tearDown() {
        for url in tempDirs {
            try? FileManager.default.removeItem(at: url)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cortland-changes-\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir.resolvingSymlinksInPath()
    }

    @discardableResult
    private func git(_ args: [String], in dir: String) throws -> String {
        var env = ProcessInfo.processInfo.environment
        if let first = args.first, ["status", "log", "rev-parse", "diff"].contains(first) {
            env["GIT_OPTIONAL_LOCKS"] = "0"
        }
        let result = try ProcessRunner.shared.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", dir] + args,
            currentDirectoryURL: URL(fileURLWithPath: dir),
            environment: env
        )
        guard result.succeeded else {
            throw NSError(domain: "ChangesPanelTests", code: Int(result.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")): \(result.stderr)"])
        }
        return result.stdout
    }

    private func write(_ content: String, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private struct WorktreeRig {
        let root: String
        let worktrees: [String: String]
        func at(_ branch: String) -> String { worktrees[branch]! }
    }

    private func makeWorktreeRig(branches: [String], prefix: String = "rig") throws -> WorktreeRig {
        let base = try makeTempDir(prefix)
        let repo = base.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.email", "test@example.com"], in: repo)
        try git(["config", "user.name", "Test"], in: repo)
        try write("base\n", to: repo + "/src/a.txt")
        try git(["add", "."], in: repo)
        try git(["commit", "-qm", "first"], in: repo)

        var map: [String: String] = [:]
        for branch in branches {
            let wt = base.appendingPathComponent("wt-\(branch)").path
            try git(["worktree", "add", "-q", "-b", branch, wt], in: repo)
            map[branch] = URL(fileURLWithPath: wt).resolvingSymlinksInPath().path
        }
        return WorktreeRig(root: URL(fileURLWithPath: repo).resolvingSymlinksInPath().path, worktrees: map)
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    // MARK: - SidebarPanel persisted name migration

    func testPersistedPanelNamesMapGitAndWorktreesToChanges() {
        XCTAssertEqual(SidebarPanel.fromPersistedName("git"), .changes)
        XCTAssertEqual(SidebarPanel.fromPersistedName("Git"), .changes)
        XCTAssertEqual(SidebarPanel.fromPersistedName("worktrees"), .changes)
        XCTAssertEqual(SidebarPanel.fromPersistedName("Worktrees"), .changes)
        XCTAssertEqual(SidebarPanel.fromPersistedName("changes"), .changes)
        XCTAssertEqual(SidebarPanel.fromPersistedName("files"), .files)
        XCTAssertNil(SidebarPanel.fromPersistedName("unknown"))
    }

    // MARK: - Selection rules

    func testSelectionMovesEveryModelToTheClickedWorktree() throws {
        let rig = try makeWorktreeRig(branches: ["one", "two"], prefix: "sel")
        try write("one\n", to: rig.at("one") + "/src/a.txt")

        let gitModel = GitStatusModel()
        let worktrees = WorktreeModel()
        let selection = ChangesSelection(git: gitModel, worktrees: worktrees)
        let prModel = PullRequestModel()
        gitModel.onChange = { prModel.setRepository(root: gitModel.repositoryPath, branch: gitModel.currentBranch) }
        worktrees.onChange = { selection.handleWorktreesChanged() }
        gitModel.setPanelVisible(true)

        // Follows focused pane until a row is clicked.
        selection.follow(paneID: "pane", directory: rig.root + "/src")
        worktrees.refresh(directory: rig.root + "/src")
        XCTAssertTrue(waitUntil { gitModel.currentBranch == "main" })
        XCTAssertTrue(waitUntil { worktrees.worktrees.count == 3 })
        XCTAssertFalse(selection.picked)

        // Clicking a row moves git & PR models immediately so row and files never disagree.
        selection.select(root: rig.at("one"))
        XCTAssertTrue(selection.picked)
        XCTAssertEqual(gitModel.repositoryPath, rig.at("one"))
        XCTAssertEqual(prModel.root, rig.at("one"))
        XCTAssertEqual(gitModel.files.count, 0)
        XCTAssertTrue(waitUntil { gitModel.files.count == 1 && gitModel.currentBranch == "one" })
        XCTAssertEqual(prModel.branch, "one")

        // Prompts and `cd` inside the same worktree keep the picked row.
        selection.promptReturned(paneID: "pane", directory: rig.root + "/src")
        selection.follow(paneID: "pane", directory: rig.root)
        selection.promptReturned(paneID: "pane", directory: rig.root)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(gitModel.repositoryPath, rig.at("one"))

        // Another pane getting focus ends the pick.
        selection.follow(paneID: "other", directory: rig.root)
        XCTAssertFalse(selection.picked)
        XCTAssertTrue(waitUntil { gitModel.repositoryPath == rig.root })

        // Same pane `cd`ing to another worktree ends the pick.
        selection.select(root: rig.at("one"))
        XCTAssertTrue(selection.picked)
        selection.follow(paneID: "other", directory: rig.at("two"))
        XCTAssertFalse(selection.picked)
        XCTAssertTrue(waitUntil { gitModel.repositoryPath == rig.at("two") })
        XCTAssertTrue(waitUntil { prModel.branch == "two" })
    }

    func testRemovingTheSelectedWorktreeShowsTheMainCheckout() throws {
        let rig = try makeWorktreeRig(branches: ["one"], prefix: "rem-sel")
        let gitModel = GitStatusModel()
        let worktrees = WorktreeModel()
        let selection = ChangesSelection(git: gitModel, worktrees: worktrees)
        worktrees.onRemoved = { path, primary in selection.handleWorktreeRemoved(path: path, primary: primary) }
        worktrees.onChange = { selection.handleWorktreesChanged() }
        gitModel.setPanelVisible(true)

        selection.follow(paneID: "pane", directory: rig.at("one"))
        worktrees.refresh(directory: rig.at("one"))
        XCTAssertTrue(waitUntil { gitModel.currentBranch == "one" })
        XCTAssertTrue(waitUntil { worktrees.worktrees.count == 2 })

        worktrees.remove(path: rig.at("one"), branch: "one", force: false, primary: rig.root)
        XCTAssertTrue(waitUntil { gitModel.repositoryPath == rig.root })
        XCTAssertTrue(waitUntil { worktrees.worktrees.count == 1 })

        // A prompt returned in the deleted folder does not empty the panel.
        selection.promptReturned(paneID: "pane", directory: rig.at("one"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(gitModel.repositoryPath, rig.root)
    }

    func testExternallyRemovedWorktreeReturnsToFocusedPane() throws {
        let rig = try makeWorktreeRig(branches: ["one"], prefix: "ext-rem")
        let gitModel = GitStatusModel()
        let worktrees = WorktreeModel()
        let selection = ChangesSelection(git: gitModel, worktrees: worktrees)
        worktrees.onChange = { selection.handleWorktreesChanged() }
        gitModel.setPanelVisible(true)

        selection.follow(paneID: "pane", directory: rig.root)
        worktrees.refresh(directory: rig.root)
        XCTAssertTrue(waitUntil { worktrees.worktrees.count == 2 && gitModel.repositoryPath == rig.root })

        selection.select(root: rig.at("one"))
        XCTAssertTrue(selection.picked)
        XCTAssertEqual(gitModel.repositoryPath, rig.at("one"))

        // Remove worktree outside Cortland, then refresh list.
        try git(["worktree", "remove", rig.at("one")], in: rig.root)
        worktrees.refresh(directory: rig.root)
        XCTAssertTrue(waitUntil { worktrees.worktrees.count == 1 })
        XCTAssertFalse(selection.picked)
        XCTAssertTrue(waitUntil { gitModel.repositoryPath == rig.root })
    }

    // MARK: - Late lookup after a click

    nonisolated private final class SlowLookupRunner: ProcessRunning, @unchecked Sendable {
        let lock = NSLock()
        var delayPredicate: @Sendable ([String]) -> TimeInterval
        var lookupFinished = false

        init(delayPredicate: @escaping @Sendable ([String]) -> TimeInterval) {
            self.delayPredicate = delayPredicate
        }

        func run(
            executableURL: URL,
            arguments: [String],
            currentDirectoryURL: URL?,
            environment: [String: String]?
        ) throws -> ProcessResult {
            try run(
                executableURL: executableURL,
                arguments: arguments,
                currentDirectoryURL: currentDirectoryURL,
                environment: environment,
                timeout: 30
            )
        }

        func run(
            executableURL: URL,
            arguments: [String],
            currentDirectoryURL: URL?,
            environment: [String: String]?,
            timeout: TimeInterval
        ) throws -> ProcessResult {
            let delay = delayPredicate(arguments)
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            let result = try ProcessRunner.shared.run(
                executableURL: executableURL,
                arguments: arguments,
                currentDirectoryURL: currentDirectoryURL,
                environment: environment,
                timeout: timeout
            )
            if arguments.contains("--show-toplevel") {
                lock.lock()
                lookupFinished = true
                lock.unlock()
            }
            return result
        }

        var didFinishLookup: Bool {
            lock.lock()
            defer { lock.unlock() }
            return lookupFinished
        }
    }

    func testSelectionOutlastsALookupInProgress() throws {
        let rig = try makeWorktreeRig(branches: ["one"], prefix: "late")
        let runner = SlowLookupRunner { args in
            args.contains("--show-toplevel") ? 0.25 : 0
        }
        let gitModel = GitStatusModel(gitService: GitService(runner: runner))
        let worktrees = WorktreeModel()
        let selection = ChangesSelection(git: gitModel, worktrees: worktrees)

        selection.follow(paneID: "pane", directory: rig.root)
        selection.select(root: rig.at("one"))

        XCTAssertTrue(waitUntil { runner.didFinishLookup })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(gitModel.repositoryPath, rig.at("one"))
    }

    // MARK: - Per-root operations and discard safety

    func testCommitWithNothingStagedSaysSo() throws {
        let rig = try makeWorktreeRig(branches: ["one", "two"], prefix: "unstaged")
        try write("edited\n", to: rig.at("one") + "/src/a.txt")
        try write("new\n", to: rig.at("two") + "/new.txt")

        let model = GitStatusModel()
        var outputs: [String] = []
        model.onOperationFinished = { _, ok, output, _ in
            XCTAssertFalse(ok)
            outputs.append(output)
        }

        // `one` has only a modified file, `two` only an untracked one: git words these differently.
        for branch in ["one", "two"] {
            model.showRepository(rig.at(branch))
            let before = outputs.count
            model.commit(message: "forgot to stage")
            XCTAssertTrue(waitUntil { outputs.count == before + 1 })
            XCTAssertEqual(outputs.last, GitStatusModel.nothingStagedMessage)
        }
    }

    func testPanelActionsStayInTheWorktreeTheyWereStartedFor() throws {
        let rig = try makeWorktreeRig(branches: ["one", "two"], prefix: "ops")
        for branch in ["one", "two"] {
            try write("edited\n", to: rig.at(branch) + "/src/a.txt")
            try write("new\n", to: rig.at(branch) + "/new.txt")
        }
        let twoStatusBefore = try git(["status", "--porcelain"], in: rig.at("two"))

        let runner = SlowLookupRunner { args in
            if args.contains("add") || args.contains("commit") || args.contains("push") { return 0.25 }
            return 0
        }
        let model = GitStatusModel(gitService: GitService(runner: runner))
        model.setPanelVisible(true)

        var committedRoots: [String] = []
        var finishedOps: [(title: String, ok: Bool, output: String, root: String)] = []
        model.onCommitted = { committedRoots.append($0) }
        model.onOperationFinished = { title, ok, output, root in finishedOps.append((title, ok, output, root)) }

        func show(_ branch: String) {
            model.showRepository(rig.at(branch))
            XCTAssertTrue(waitUntil { model.currentBranch == branch })
        }

        // Stage started on `one`, selection moves to `two` while running.
        show("one")
        model.stage(path: "src/a.txt")
        show("two")
        XCTAssertTrue(waitUntil { (try? self.git(["status", "--porcelain"], in: rig.at("one")))?.hasPrefix("M  src/a.txt") == true })
        XCTAssertEqual(model.stagedCount, 0)

        // Commit started on `one`, selection moves to `two`: busy state is per-root.
        show("one")
        XCTAssertTrue(waitUntil { model.stagedCount == 1 })
        model.commit(message: "in one")
        XCTAssertEqual(model.operation, .commit)
        model.showRepository(rig.at("two"))
        XCTAssertNil(model.operation)
        XCTAssertTrue(waitUntil { committedRoots.count == 1 })
        XCTAssertEqual(committedRoots.first, rig.at("one"))
        XCTAssertEqual(finishedOps.last?.root, rig.at("one"))
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], in: rig.at("one")).trimmingCharacters(in: .whitespacesAndNewlines), "in one")
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], in: rig.at("two")).trimmingCharacters(in: .whitespacesAndNewlines), "first")

        // Failed push reports with its original root even after moving away.
        show("one")
        model.push()
        show("two")
        XCTAssertTrue(waitUntil { finishedOps.count >= 2 && finishedOps.last?.title == "Push" })
        XCTAssertEqual(finishedOps.last?.ok, false)
        XCTAssertEqual(finishedOps.last?.root, rig.at("one"))

        // Explicit-root discard/stage/unstage for `one` while `two` is shown.
        try write("again\n", to: rig.at("one") + "/src/a.txt")
        model.discard(path: "src/a.txt", in: rig.at("one"))
        model.discard(path: "new.txt", in: rig.at("one"))
        XCTAssertTrue(waitUntil { (try? self.git(["status", "--porcelain"], in: rig.at("one")))?.isEmpty == true })
        XCTAssertEqual(try String(contentsOfFile: rig.at("one") + "/src/a.txt", encoding: .utf8), "edited\n")

        try write("x\n", to: rig.at("one") + "/more.txt")
        model.stage(path: "more.txt", in: rig.at("one"))
        XCTAssertTrue(waitUntil { (try? self.git(["status", "--porcelain"], in: rig.at("one"))) == "A  more.txt\n" })
        model.unstage(path: "more.txt", in: rig.at("one"))
        XCTAssertTrue(waitUntil { (try? self.git(["status", "--porcelain"], in: rig.at("one"))) == "?? more.txt\n" })

        // `two` was completely untouched.
        XCTAssertEqual(try git(["status", "--porcelain"], in: rig.at("two")), twoStatusBefore)
        XCTAssertEqual(try String(contentsOfFile: rig.at("two") + "/src/a.txt", encoding: .utf8), "edited\n")
    }

    // MARK: - Merge & Remove path+branch checks

    func testMergeAndRemoveStayInTheRepositoryTheyWereAskedAbout() throws {
        let asked = try makeWorktreeRig(branches: ["work"], prefix: "asked")
        let other = try makeWorktreeRig(branches: ["work"], prefix: "other")
        for rig in [asked, other] {
            try write("x\n", to: rig.at("work") + "/done.txt")
            try git(["add", "-A"], in: rig.at("work"))
            try git(["commit", "-qm", "done"], in: rig.at("work"))
        }

        let gitModel = GitStatusModel()
        let worktrees = WorktreeModel()
        let selection = ChangesSelection(git: gitModel, worktrees: worktrees)
        worktrees.onRemoved = { path, primary in selection.handleWorktreeRemoved(path: path, primary: primary) }
        selection.follow(paneID: "pane", directory: other.root)
        worktrees.refresh(directory: other.root)
        XCTAssertTrue(waitUntil { worktrees.worktrees.count == 2 && gitModel.repositoryPath == other.root })

        var mergedPaths: [String] = []
        worktrees.onMergeSucceeded = { _, path in mergedPaths.append(path) }
        worktrees.merge(path: asked.at("work"), branch: "work", primary: asked.root, target: "main")
        XCTAssertTrue(waitUntil { mergedPaths.count == 1 })
        XCTAssertEqual(mergedPaths[0], asked.at("work"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: asked.root + "/done.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.root + "/done.txt"))

        // Commit & merge on `asked` leaves `other`'s uncommitted file alone.
        try write("x\n", to: asked.at("work") + "/late.txt")
        try write("x\n", to: other.at("work") + "/late.txt")
        worktrees.commitAndMerge(path: asked.at("work"), branch: "work", message: "late", primary: asked.root, target: "main")
        XCTAssertTrue(waitUntil { mergedPaths.count == 2 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: asked.root + "/late.txt"))
        XCTAssertEqual(try git(["status", "--porcelain"], in: other.at("work")), "?? late.txt\n")

        // Remove on `asked` removes `asked`'s worktree and leaves `other` untouched.
        var removedPaths: [String] = []
        worktrees.onRemoved = { path, primary in
            removedPaths.append(path)
            selection.handleWorktreeRemoved(path: path, primary: primary)
        }
        worktrees.remove(path: asked.at("work"), branch: "work", force: false, primary: asked.root)
        XCTAssertTrue(waitUntil { removedPaths.count == 1 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: asked.at("work")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.at("work")))
        XCTAssertTrue(waitUntil { !worktrees.busy })
        XCTAssertEqual(gitModel.repositoryPath, other.root)

        // Path+branch check: worktree switched to another branch is refused.
        try git(["switch", "-q", "-c", "elsewhere"], in: other.at("work"))
        worktrees.remove(path: other.at("work"), branch: "work", force: true, primary: other.root)
        XCTAssertTrue(waitUntil { worktrees.message.contains("no longer checked out") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.at("work") + "/late.txt"))
    }

    // MARK: - PR per-root behavior

    nonisolated private final class FakeGHRunner: ProcessRunning, @unchecked Sendable {
        let lock = NSLock()
        var logLines: [String] = []
        var slowFailures = false

        func run(
            executableURL: URL,
            arguments: [String],
            currentDirectoryURL: URL?,
            environment: [String: String]?
        ) throws -> ProcessResult {
            try run(
                executableURL: executableURL,
                arguments: arguments,
                currentDirectoryURL: currentDirectoryURL,
                environment: environment,
                timeout: 30
            )
        }

        func run(
            executableURL: URL,
            arguments: [String],
            currentDirectoryURL: URL?,
            environment: [String: String]?,
            timeout: TimeInterval
        ) throws -> ProcessResult {
            if executableURL.lastPathComponent != "gh" {
                return try ProcessRunner.shared.run(
                    executableURL: executableURL,
                    arguments: arguments,
                    currentDirectoryURL: currentDirectoryURL,
                    environment: environment,
                    timeout: timeout
                )
            }
            let cwd = currentDirectoryURL?.resolvingSymlinksInPath().path ?? ""
            lock.lock()
            logLines.append("\(cwd)|\(arguments.joined(separator: " "))")
            let shouldDelay = slowFailures && arguments.first == "run"
            lock.unlock()
            if shouldDelay { Thread.sleep(forTimeInterval: 0.25) }

            let cmd = arguments.prefix(2).joined(separator: " ")
            switch cmd {
            case "auth status":
                return ProcessResult(terminationStatus: 0, stdout: "Logged in", stderr: "")
            case "repo view":
                return ProcessResult(
                    terminationStatus: 0,
                    stdout: #"{"url":"https://github.com/o/r","nameWithOwner":"o/r","defaultBranchRef":{"name":"main"}}"#,
                    stderr: ""
                )
            case "pr view":
                let json = #"{"number":7,"url":"https://github.com/o/r/pull/7","state":"OPEN","isDraft":false,"title":"Fix","baseRefName":"main","headRefName":"one","reviewDecision":"","statusCheckRollup":[{"__typename":"CheckRun","name":"build","workflowName":"CI","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/o/r/actions/runs/111/job/1","startedAt":"2026-01-01T00:00:00Z"}]}"#
                return ProcessResult(terminationStatus: 0, stdout: json, stderr: "")
            case "run view":
                return ProcessResult(terminationStatus: 0, stdout: "FAIL: broken test\n", stderr: "")
            case "pr create":
                return ProcessResult(terminationStatus: 0, stdout: "https://github.com/o/r/pull/8\n", stderr: "")
            default:
                return ProcessResult(terminationStatus: 0, stdout: "", stderr: "")
            }
        }

        var log: String {
            lock.lock()
            defer { lock.unlock() }
            return logLines.joined(separator: "\n")
        }
    }

    func testPullRequestActionsStayInTheWorktreeTheyWereStartedFor() throws {
        let rig = try makeWorktreeRig(branches: ["one", "two"], prefix: "pr")
        let origin = try makeTempDir("pr-origin").path
        try git(["init", "-q", "--bare", "-b", "main"], in: origin)
        try git(["remote", "add", "origin", origin], in: rig.root)
        try git(["push", "-q", "origin", "main"], in: rig.root)

        let fake = FakeGHRunner()
        fake.slowFailures = true
        let client = GitHubPR.Client(runner: fake, ghPath: { "/fake/gh" })
        let model = PullRequestModel(client: client)

        let oneAgent = UUID()
        let twoAgent = UUID()
        var focused: UUID? = oneAgent
        var sentTo: UUID?
        var handed: [(String, String)] = []
        var created: [(String, String)] = []
        var refreshCount = 0

        model.environment = PullRequestModel.Environment(
            agentPanes: {
                [
                    ChangesComments.AgentPane(id: twoAgent, label: "two", directory: rig.at("two"), runsAgent: true, worktree: rig.at("two")),
                    ChangesComments.AgentPane(id: oneAgent, label: "one", directory: rig.at("one"), runsAgent: true, worktree: rig.at("one"))
                ]
            },
            focusedPane: { focused },
            sendToAgent: { id, _ in sentTo = id; return true },
            copyToClipboard: { _ in },
            openURL: { _ in }
        )
        model.onRefreshed = { refreshCount += 1 }
        model.onHandedOff = { note, root in handed.append((note, root)) }
        model.onCreated = { url, root in created.append((url, root)) }

        model.setPanelVisible(true)
        model.setRepository(root: rig.at("one"), branch: "one")
        XCTAssertTrue(waitUntil { refreshCount >= 1 && model.state == .pullRequest })

        // Start sendFailures on `one`, then switch to `two` and focus `two`'s agent.
        model.sendFailuresToAgent()
        model.setRepository(root: rig.at("two"), branch: "two")
        focused = twoAgent
        XCTAssertNil(model.operation)
        XCTAssertTrue(waitUntil { handed.count == 1 })
        XCTAssertEqual(sentTo, oneAgent)
        XCTAssertEqual(handed[0].1, rig.at("one"))

        // Returning to `one` shows its cached PR immediately.
        XCTAssertTrue(waitUntil { model.state == .pullRequest })
        XCTAssertEqual(model.known[rig.at("one")]?.number, 7)
        model.setRepository(root: rig.at("one"), branch: "one")
        XCTAssertEqual(model.state, .pullRequest)
        XCTAssertEqual(model.pr?.number, 7)

        // Open PR confirmed for `one` while `two` is shown.
        model.setRepository(root: rig.at("two"), branch: "two")
        model.create(title: "Title", body: "Body", draft: false, root: rig.at("one"), base: "main")
        XCTAssertTrue(waitUntil(timeout: 15) { created.count == 1 })
        XCTAssertEqual(created[0].1, rig.at("one"))
        XCTAssertTrue(fake.log.contains("\(rig.at("one"))|pr create --head one"))
        XCTAssertTrue(try git(["branch", "--list", "one"], in: origin).contains("one"))
        XCTAssertTrue(try git(["branch", "--list", "two"], in: origin).isEmpty)
    }

    /// Every count has the same tooltip: a key, then the checks' names in gh's order.
    func testCheckCountsNameTheChecksOnHover() throws {
        let panels = try SidebarPanelFixtures()
        defer { panels.close() }
        func check(_ name: String, _ status: String, _ conclusion: String) -> String {
            #"{"__typename":"CheckRun","name":"\#(name)","workflowName":"CI","status":"\#(status)","conclusion":"\#(conclusion)"}"#
        }
        let panel = try panels.changes(prChecks: [
            check("build", "COMPLETED", "SUCCESS"), check("test", "COMPLETED", "FAILURE"),
            check("lint", "IN_PROGRESS", ""), check("docs", "COMPLETED", "SKIPPED"),
        ].joined(separator: ","))
        let tip = """
        \u{2713} passed   \u{2717} failed   \u{25CF} running

        \u{2713} build
        \u{2717} test
        \u{25CF} lint
        \u{2013} docs
        """
        XCTAssertEqual(PullRequestModel.shared?.checksTip, tip)

        // The section starts folded: click its header.
        let title = try XCTUnwrap(SidebarPanelFixtures.all(panel.view, NSTextField.self).first { $0.stringValue == "PR #7" })
        title.superview?.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: title.convert(NSPoint(x: 1, y: 1), to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: panel.view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        panels.settle(panel.view)
        // The row that starts with the pull request's state; the Checks section has pills too.
        let row = try XCTUnwrap(SidebarPanelFixtures.all(panel.view, FlowView.self)
            .first { ($0.subviews.first as? NSTextField)?.stringValue == "Open" })
        let pills = row.subviews.compactMap { $0 as? CheckPillView }
        XCTAssertEqual(pills.map(\.toolTip), [tip, tip, tip])
        try save(panel.view, "check-counts")
    }

    // MARK: - Nested worktree agents

    func testAgentsInANestedWorktreeBelongToIt() {
        let nested = "/repo/.claude/worktrees/x"
        let id = UUID()
        let panes = [
            ChangesComments.AgentPane(
                id: id,
                label: "Opus",
                directory: nested + "/src",
                runsAgent: true,
                worktree: nested
            )
        ]

        // Review comments & PR handoff exclude the nested agent from the main checkout.
        XCTAssertTrue(ChangesComments.candidates(panes, repositoryPath: "/repo").isEmpty)
        XCTAssertEqual(ChangesComments.candidates(panes, repositoryPath: nested).map(\.id), [id])
        XCTAssertNil(GitHubPR.pickAgentPane(panes, root: "/repo", focused: id))
        XCTAssertEqual(GitHubPR.pickAgentPane(panes, root: nested, focused: nil)?.id, id)

        // Worktree row mapping / go-to-pane also exclude it from the main checkout.
        XCTAssertFalse(WorktreeFlowController.paneBelongsToWorktree(
            cwd: nested + "/src", paneLinkedWorktree: nested, targetWorktree: "/repo"
        ))
        XCTAssertTrue(WorktreeFlowController.paneBelongsToWorktree(
            cwd: nested + "/src", paneLinkedWorktree: nested, targetWorktree: nested
        ))
    }

    // MARK: - Changes pane retarget

    func testChangesPaneMovesToAnotherWorktreeUnlessBlocked() throws {
        let rig = try makeWorktreeRig(branches: ["one", "two"], prefix: "retarget")
        try write("one\n", to: rig.at("one") + "/src/a.txt")
        try write("two\n", to: rig.at("two") + "/src/a.txt")
        try write("two\n", to: rig.at("two") + "/b.txt")

        let vc = UncommittedChangesViewController(repositoryPath: rig.at("one"))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = vc
        _ = vc.view
        XCTAssertTrue(waitUntil { vc._displayedSectionCount == 1 })

        // Unsent review comment blocks retarget.
        let comment = ChangesComments.Comment(
            id: UUID(), path: "src/a.txt", text: "hm", lines: [], location: nil, anchor: .pending
        )
        vc._setTestComments([comment])
        XCTAssertFalse(vc.retarget(toRepositoryPath: rig.at("two")))
        XCTAssertEqual(Verify.cleanPath(vc.repositoryPath), rig.at("one"))
        XCTAssertEqual(vc._displayedSectionCount, 1)
        vc._setTestComments([])

        // Open comment editor blocks retarget.
        vc._setTestCommentEditorOpen(true)
        XCTAssertFalse(vc.retarget(toRepositoryPath: rig.at("two")))
        XCTAssertEqual(Verify.cleanPath(vc.repositoryPath), rig.at("one"))
        vc._setTestCommentEditorOpen(false)

        // Rewind in progress blocks retarget.
        vc._setTestRewinding(true)
        XCTAssertFalse(vc.retarget(toRepositoryPath: rig.at("two")))
        XCTAssertEqual(Verify.cleanPath(vc.repositoryPath), rig.at("one"))
        vc._setTestRewinding(false)

        // Once clear, retarget clears the old worktree immediately and loads the new one.
        XCTAssertTrue(vc.retarget(toRepositoryPath: rig.at("two")))
        XCTAssertEqual(Verify.cleanPath(vc.repositoryPath), rig.at("two"))
        XCTAssertEqual(vc._displayedSectionCount, 0)
        XCTAssertTrue(waitUntil { vc._displayedSectionCount == 2 })
    }

    func testARemovedFolderSaysSoAndComesBack() throws {
        let rig = try makeWorktreeRig(branches: ["gone"], prefix: "gone")
        try write("changed\n", to: rig.at("gone") + "/src/a.txt")
        let vc = UncommittedChangesViewController(repositoryPath: rig.at("gone"))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = vc
        _ = vc.view
        XCTAssertTrue(waitUntil { vc._displayedSectionCount == 1 })

        // The worktree goes: no git error, the binding to its pane drops.
        vc.showTurn(following: UUID())
        try FileManager.default.removeItem(atPath: rig.at("gone"))
        vc.reload(focusedFilePath: nil)
        XCTAssertTrue(waitUntil { vc._isGone })
        XCTAssertNil(vc.followedPaneID)
        XCTAssertEqual(vc._displayedSectionCount, 0)

        // Recreated at the same path: it loads again.
        try FileManager.default.createDirectory(atPath: rig.at("gone") + "/src", withIntermediateDirectories: true)
        _ = try git(["init", "-q"], in: rig.at("gone"))
        try write("back\n", to: rig.at("gone") + "/src/a.txt")
        vc.reload(focusedFilePath: nil)
        XCTAssertTrue(waitUntil { !vc._isGone && vc._displayedSectionCount >= 1 })
    }

    func testShowingAFileLeavesThisTurn() throws {
        let rig = try makeWorktreeRig(branches: [], prefix: "scope")
        try write("changed\n", to: rig.root + "/src/a.txt")
        let vc = UncommittedChangesViewController(repositoryPath: rig.root)
        // A hidden pane doesn't refresh.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = vc
        XCTAssertTrue(waitUntil { vc._displayedSectionCount == 1 })

        // No turn was recorded, so This turn has no files.
        vc.showTurn(following: UUID())
        XCTAssertTrue(waitUntil { vc._displayedSectionCount == 0 })

        vc.reload(focusedFilePath: rig.root + "/src/a.txt")
        XCTAssertTrue(waitUntil(timeout: 3) { vc._displayedSectionCount == 1 })
    }

    func testPanelNamesAFileByItsFullPath() throws {
        let rig = try makeWorktreeRig(branches: [], prefix: "click")
        try write("changed\n", to: rig.root + "/src/a.txt")
        let panel = ChangesPanelViewController()
        let delegate = FileRequestRecorder()
        panel.delegate = delegate
        _ = panel.view
        panel.gitStatusModel.showRepository(rig.root)
        func tables(_ view: NSView) -> [NSTableView] {
            ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables)
        }
        func fileTable() -> NSTableView? {
            tables(panel.view).first { $0.numberOfColumns == 3 && $0.numberOfRows == 1 }
        }
        XCTAssertTrue(waitUntil { fileTable() != nil })
        let table = try XCTUnwrap(fileTable())
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let returnKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        table.keyDown(with: returnKey)
        XCTAssertEqual(delegate.uncommitted, [rig.root + "/src/a.txt"])
    }

    func testCommittedVsMainIsPinnedAboveTheCommitBox() throws {
        let rig = try makeWorktreeRig(branches: ["feat"], prefix: "pinned")
        let wt = rig.at("feat")
        for i in 0..<60 { try write("\(i)\n", to: wt + "/f\(i).txt") }
        try git(["add", "."], in: wt)
        try git(["commit", "-qm", "many"], in: wt)

        let panel = ChangesPanelViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentViewController = panel
        window.setContentSize(NSSize(width: 320, height: 700))
        panel.gitStatusModel.showRepository(wt)
        XCTAssertTrue(waitUntil { panel.gitStatusModel.branchDiffFiles.count == 60 })
        panel.view.layoutSubtreeIfNeeded()

        XCTAssertFalse(panel._committedOpen, "it starts closed")
        XCTAssertTrue(panel._committedIsPinned)
        XCTAssertEqual(panel._committedListHeight, 0)

        panel._toggleCommitted()
        panel.view.layoutSubtreeIfNeeded()
        let height = panel._committedListHeight
        XCTAssertGreaterThan(height, 0)
        XCTAssertLessThanOrEqual(height, panel._committedRoom / 2)
        XCTAssertTrue(panel._committedIsPinned)

        // Its own scrolling, kept across a refresh.
        panel._committedScrollY = 200
        XCTAssertEqual(panel._committedScrollY, 200, accuracy: 1)
        panel._refreshCommitted()
        panel.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel._committedScrollY, 200, accuracy: 1)
    }

    // MARK: - What git leaves out where a sandboxed agent works

    private let hooksNote = "A sandboxed agent works here, so Commit and Push run no git hooks. To run them, commit in a terminal."

    /// Keeps the person's own git config, and their list of sandboxed checkouts, out of it.
    private func useScratchGit() throws {
        let home = try makeTempDir("home").path
        let values: [String: String?] = ["HOME": home, "XDG_CONFIG_HOME": nil, "GIT_CONFIG_GLOBAL": nil, "GIT_CONFIG_NOSYSTEM": "1"]
        for (name, value) in values {
            let old = getenv(name).map { String(cString: $0) }
            addTeardownBlock { if let old { setenv(name, old, 1) } else { unsetenv(name) } }
            if let value { setenv(name, value, 1) } else { unsetenv(name) }
        }
        let oldPath = SandboxedCheckouts.path
        addTeardownBlock { SandboxedCheckouts.path = oldPath }
        SandboxedCheckouts.path = home + "/checkouts.json"
    }

    private func sandbox(_ checkout: String) throws {
        try SandboxedCheckouts.remember(checkout, rules: [Sandbox.Rule(path: checkout, mode: .readWrite)])
    }

    private func shownPanel(_ root: String) -> (ChangesPanelViewController, NSWindow) {
        let panel = ChangesPanelViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = panel
        window.setContentSize(NSSize(width: 320, height: 700))
        panel.gitStatusModel.showRepository(root)
        return (panel, window)
    }

    /// The labels on show that start "A sandboxed agent works", once a fresh status is in.
    private func notes(_ panel: ChangesPanelViewController) -> [NSTextField] {
        panel.gitStatusModel.refreshStatus(force: true)
        XCTAssertTrue(waitUntil { !panel.gitStatusModel.isLoading })
        return SidebarPanelFixtures.all(panel.view, NSTextField.self)
            .filter { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.hasPrefix("A sandboxed agent works") }
    }

    func test_hooksNoteInASandboxedCheckout() throws {
        try useScratchGit()
        let rig = try makeWorktreeRig(branches: ["agent", "plain"], prefix: "hooks")
        let ran = rig.root + "-ran", hook = "#!/bin/sh\necho \"$0\" >> '\(ran)'\n"
        let wt = rig.at("agent"), hooks = rig.root + "/.git/hooks"
        func put(_ path: String, mode: Int = 0o755) throws {
            try write(hook, to: path)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }
        try? FileManager.default.removeItem(atPath: hooks)
        try sandbox(wt)
        let (panel, window) = shownPanel(wt)
        defer { window.close() }
        func shown() -> [String] { notes(panel).map(\.stringValue) }

        // None that Commit or Push would run.
        XCTAssertEqual(shown(), [])
        try put(hooks + "/pre-commit.sample")
        try put(hooks + "/pre-commit", mode: 0o644)
        try put(hooks + "/post-checkout")
        XCTAssertEqual(shown(), [])

        // The default folder, which a worktree shares with its main checkout.
        for name in ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "pre-push"] {
            try put(hooks + "/" + name)
            XCTAssertEqual(shown(), [hooksNote], name)
            if name == "pre-push" { break }
            try FileManager.default.removeItem(atPath: hooks + "/" + name)
        }

        // It follows the checkout shown.
        panel.gitStatusModel.showRepository(rig.at("plain"))
        XCTAssertEqual(shown(), [])
        panel.gitStatusModel.showRepository(wt)
        XCTAssertEqual(shown(), [hooksNote])

        // core.hooksPath, from the top of the worktree, takes the default's place.
        try git(["config", "core.hooksPath", ".husky/_"], in: rig.root)
        XCTAssertEqual(shown(), [])
        try put(wt + "/.husky/_/commit-msg")
        XCTAssertEqual(shown(), [hooksNote])
        try FileManager.default.removeItem(atPath: wt + "/.husky")

        // One in git's config, on something Commit or Push does, and turned on.
        try git(["config", "hook.my.lint.command", "echo config >> '\(ran)'"], in: rig.root)
        try git(["config", "hook.my.lint.event", "post-checkout"], in: rig.root)
        XCTAssertEqual(shown(), [])
        try git(["config", "--add", "hook.my.lint.event", "pre-commit"], in: rig.root)
        XCTAssertEqual(shown(), [hooksNote])
        try git(["config", "hook.my.lint.enabled", "false"], in: rig.root)
        XCTAssertEqual(shown(), [])
        try git(["config", "hook.my.lint.enabled", "true"], in: rig.root)
        XCTAssertEqual(shown(), [hooksNote])

        // As it says: neither looking nor Commit runs one.
        try put(wt + "/.husky/_/pre-commit")
        try git(["add", "."], in: wt)
        var committed: Bool?
        panel.gitStatusModel.commit(message: "no hooks") { ok, _ in committed = ok }
        XCTAssertTrue(waitUntil { committed != nil })
        XCTAssertEqual(committed, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran), (try? String(contentsOfFile: ran, encoding: .utf8)) ?? "")
        // Where no sandboxed agent works, it does run.
        try git(["commit", "-q", "--allow-empty", "-m", "hooks"], in: rig.at("plain"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ran))
    }

    func test_filterNoteInTheChangesPanel() throws {
        try useScratchGit()
        let rig = try makeWorktreeRig(branches: ["agent", "plain"], prefix: "filter")
        for wt in rig.worktrees.values {
            try write("*.bin filter=mine\n", to: wt + "/.gitattributes")
            try write("one\n", to: wt + "/data.bin")
            try git(["add", "."], in: wt)
            try git(["commit", "-qm", "data"], in: wt)
            try write("two\n", to: wt + "/data.bin")
        }
        try git(["config", "filter.mine.clean", "cat"], in: rig.root)
        let wt = rig.at("agent")
        try sandbox(wt)
        let (panel, window) = shownPanel(wt)
        defer { window.close() }

        let line = "A sandboxed agent works in this checkout, so git's filters are off here, and a file that uses one (data.bin) "
            + "can show as changed when it isn't."
        XCTAssertEqual(notes(panel).map(\.stringValue), [line])
        XCTAssertEqual(notes(panel).map(\.stringValue), [line], "still once after a refresh")
        XCTAssertEqual(panel.gitStatusModel.files.map(\.path), ["data.bin"])

        // Both notes, whole, at the narrowest the sidebar goes and at its widest.
        let hook = rig.root + "/.git/hooks/pre-commit"
        try write("#!/bin/sh\n", to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        for width in [180, 600] as [CGFloat] {
            window.setContentSize(NSSize(width: width, height: 700))
            let labels = notes(panel)
            for _ in 0..<5 {
                panel.view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date() + 0.02)
            }
            XCTAssertEqual(panel.view.frame.width, width)
            XCTAssertEqual(Set(labels.map(\.stringValue)), [line, hooksNote])
            for label in labels {
                let needed = try XCTUnwrap(label.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10_000))
                XCTAssertGreaterThanOrEqual(label.bounds.height + 0.5, needed.height, "\(width): \(label.stringValue)")
                XCTAssertTrue(panel.view.bounds.contains(label.convert(label.bounds, to: panel.view)), "\(width): \(label.stringValue)")
            }
            try save(panel.view, "notes-\(Int(width))")
        }

        panel.gitStatusModel.showRepository(rig.at("plain"))
        XCTAssertEqual(notes(panel), [])
        XCTAssertEqual(panel.gitStatusModel.files.map(\.path), ["data.bin"])
    }

    private func save(_ view: NSView, _ name: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cortland-changes-notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    // MARK: - Review round 1 regression tests

    func testSlowPushDoesNotBlockStagingInAnotherWorktree() throws {
        let rig = try makeWorktreeRig(branches: ["one", "two"], prefix: "concurrent")
        try write("two\n", to: rig.at("two") + "/src/a.txt")

        let pushGate = DispatchSemaphore(value: 0)
        let pushStarted = DispatchSemaphore(value: 0)
        let runner = SlowLookupRunner { args in
            if args.contains("push") {
                pushStarted.signal()
                _ = pushGate.wait(timeout: .now() + 5)
            }
            return 0
        }
        defer { pushGate.signal() }

        let model = GitStatusModel(gitService: GitService(runner: runner))
        model.showRepository(rig.at("one"))
        XCTAssertTrue(waitUntil { model.currentBranch == "one" })
        model.push()
        XCTAssertEqual(pushStarted.wait(timeout: .now() + 5), .success)

        // While push is blocked in `one`, staging in `two` finishes immediately.
        model.stage(path: "src/a.txt", in: rig.at("two"))
        XCTAssertTrue(waitUntil(timeout: 3) {
            (try? self.git(["status", "--porcelain"], in: rig.at("two")))?.hasPrefix("M  src/a.txt") == true
        })
    }

    /// A clone with a commit of its own whose origin has another, both unpulled.
    private func makeDivergedClone(_ prefix: String) throws -> String {
        let rig = try makeWorktreeRig(branches: [], prefix: prefix)
        let clone = URL(fileURLWithPath: rig.root).deletingLastPathComponent().appendingPathComponent("clone").path
        try git(["clone", "-q", rig.root, clone], in: rig.root)
        try git(["config", "user.email", "test@example.com"], in: clone)
        try git(["config", "user.name", "Test"], in: clone)
        for (dir, name) in [(rig.root, "theirs"), (clone, "ours")] {
            try write(name, to: dir + "/\(name).txt")
            try git(["add", "."], in: dir)
            try git(["commit", "-qm", name], in: dir)
        }
        return clone
    }

    private func pull(in clone: String) -> (ok: Bool, text: String)? {
        let model = GitStatusModel()
        model.showRepository(clone)
        XCTAssertTrue(waitUntil { model.currentBranch == "main" })
        var result: (ok: Bool, text: String)?
        model.pull { result = ($0, $1 ?? "") }
        XCTAssertTrue(waitUntil { result != nil })
        return result
    }

    func testPullCombinesNewCommitsOnBothSides() throws {
        let clone = try makeDivergedClone("pull")
        try write("unsaved\n", to: clone + "/src/a.txt")
        let result = try XCTUnwrap(pull(in: clone))
        XCTAssertTrue(result.ok, result.text)
        let log = try git(["log", "--format=%s"], in: clone)
        XCTAssertTrue(log.contains("ours") && log.contains("theirs"), log)
        XCTAssertEqual(try String(contentsOfFile: clone + "/src/a.txt", encoding: .utf8), "unsaved\n")
    }

    func testPullFollowsGitConfig() throws {
        let rebasing = try makeDivergedClone("pull-rebase")
        try git(["config", "branch.main.rebase", "true"], in: rebasing)
        XCTAssertEqual(pull(in: rebasing)?.ok, true)
        XCTAssertEqual(try git(["log", "--format=%s"], in: rebasing), "ours\ntheirs\nfirst\n")

        let ffOnly = try makeDivergedClone("pull-ff")
        try git(["config", "pull.ff", "only"], in: ffOnly)
        XCTAssertEqual(pull(in: ffOnly)?.ok, false)
        XCTAssertEqual(try git(["log", "--format=%s"], in: ffOnly), "ours\nfirst\n")
    }

    func testDiscardChecksCurrentKindBeforeActing() throws {
        let rig = try makeWorktreeRig(branches: ["one"], prefix: "discard-kind")
        let root = rig.at("one")
        try write("fresh\n", to: root + "/fresh.txt")

        let model = GitStatusModel()
        model.showRepository(root)
        XCTAssertTrue(waitUntil { model.files.contains(where: { $0.path == "fresh.txt" }) })

        let item = try XCTUnwrap(model.files.first(where: { $0.path == "fresh.txt" }))
        let openedKind = GitStatusModel.discardKind(for: item)
        XCTAssertEqual(openedKind, .untrackedFile)

        // Before the user confirms, the file is staged (becomes .added instead of .untrackedFile).
        try git(["add", "fresh.txt"], in: root)

        var outcome: (Bool, String?)?
        model.discard(path: "fresh.txt", expectedKind: openedKind, in: root) { ok, err in
            outcome = (ok, err)
        }
        XCTAssertTrue(waitUntil { outcome != nil })
        XCTAssertEqual(outcome?.0, false)
        XCTAssertTrue(outcome?.1?.contains("changed") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/fresh.txt"))

        // With the current kind (.added), discard proceeds and removes it.
        outcome = nil
        model.discard(path: "fresh.txt", expectedKind: .added, in: root) { ok, err in
            outcome = (ok, err)
        }
        XCTAssertTrue(waitUntil { outcome != nil })
        XCTAssertEqual(outcome?.0, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/fresh.txt"))
    }

    func testWorktreeRefreshDoesNotMarkModelBusy() throws {
        let rig = try makeWorktreeRig(branches: ["one"], prefix: "refresh-busy")
        let runner = SlowLookupRunner { args in
            args.contains("worktree") ? 0.2 : 0
        }
        let model = WorktreeModel(gitService: GitService(runner: runner))
        model.refresh(directory: rig.root)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(waitUntil { model.worktrees.count == 2 })
        XCTAssertFalse(model.busy)
    }

    private final class FakeOpenHost: WorktreeFlowHost {
        var worktreeTabs: [TabModel]
        var focusedPaneIDs: [UUID] = []
        var createdTabs: [String?] = []
        init(tabs: [TabModel]) { self.worktreeTabs = tabs }
        func worktreeFocusPane(id: UUID) { focusedPaneIDs.append(id) }
        func worktreeCreateTab(workingDirectory: String?, command: [String]?) {
            createdTabs.append(workingDirectory)
        }
    }

    func testOpenWorktreeSkipsChangesAndWorkerPanesAndFocusesTerminalPane() throws {
        let rig = try makeWorktreeRig(branches: ["one"], prefix: "open-wt")
        let wtPath = rig.at("one")

        let changesPane = PaneModel()
        changesPane.paneType = .uncommittedChanges
        changesPane.currentDirectory = wtPath

        let workerPane = PaneModel()
        workerPane.paneType = .terminal
        workerPane.currentDirectory = wtPath
        workerPane.taskTag = PaneTaskTag(title: "t97q2.1", role: "impl", status: "working", tone: .active)

        let tabOnlyNonMatching = TabModel()
        tabOnlyNonMatching.panes = [changesPane, workerPane]

        let host1 = FakeOpenHost(tabs: [tabOnlyNonMatching])
        let flow1 = WorktreeFlowController(host: host1)
        flow1.openWorktree(path: wtPath)
        XCTAssertTrue(host1.focusedPaneIDs.isEmpty)
        XCTAssertEqual(host1.createdTabs, [wtPath])

        let userTerminal = PaneModel()
        userTerminal.paneType = .terminal
        userTerminal.currentDirectory = wtPath
        let tabWithUser = TabModel()
        tabWithUser.panes = [changesPane, userTerminal]

        let host2 = FakeOpenHost(tabs: [tabOnlyNonMatching, tabWithUser])
        let flow2 = WorktreeFlowController(host: host2)
        flow2.openWorktree(path: wtPath)
        XCTAssertEqual(host2.focusedPaneIDs, [userTerminal.id])
        XCTAssertTrue(host2.createdTabs.isEmpty)
    }
}

@MainActor private final class FileRequestRecorder: ChangesPanelDelegate {
    var uncommitted: [String?] = []
    func changesPanelTabs(_ panel: ChangesPanelViewController) -> [TabModel] { [] }
    func changesPanel(_ panel: ChangesPanelViewController, didRequestUncommittedChangesFor repositoryPath: String, focusedFilePath: String?) {
        uncommitted.append(focusedFilePath)
    }
    func changesPanel(_ panel: ChangesPanelViewController, didRequestBranchChangesFor repositoryPath: String, defaultBranch: String, focusedFilePath: String?) {}
    func changesPanel(_ panel: ChangesPanelViewController, didRequestOpenFile url: URL) {}
    func changesPanel(_ panel: ChangesPanelViewController, didRequestOpenWorktree path: String, command: [String]?) {}
    func changesPanel(_ panel: ChangesPanelViewController, didRequestRetargetChanges repositoryPath: String) {}
    func changesPanel(_ panel: ChangesPanelViewController, didUpdateTitle title: String) {}
}
