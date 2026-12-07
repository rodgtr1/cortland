import XCTest
@testable import Cortland

/// Pull requests through gh (`GitHubPR`, `PullRequestModel`): parsing of
/// recorded gh JSON (Tests/Fixtures/GitHub, the same files as the Linux
/// app's tests), check mapping, prompts, agent choice, drafts, and the model
/// driven by a fake gh against real repositories (a bare origin and a linked
/// worktree), with polling only while checks run and the panel shows.
@MainActor
final class GitHubPullRequestTests: XCTestCase {
    private nonisolated static var fixtures: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/GitHub")
    }

    private nonisolated static func fixture(_ name: String) -> Data {
        (try? Data(contentsOf: fixtures.appendingPathComponent(name))) ?? Data()
    }

    // MARK: - Parsing

    func testMapsCheckRunAndStatusStates() {
        typealias S = GitHubPR.CheckState
        XCTAssertEqual(GitHubPR.checkRunState(status: "COMPLETED", conclusion: "SUCCESS"), S.passed)
        for c in ["FAILURE", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE"] {
            XCTAssertEqual(GitHubPR.checkRunState(status: "COMPLETED", conclusion: c), S.failed, c)
        }
        XCTAssertEqual(GitHubPR.checkRunState(status: "COMPLETED", conclusion: "SKIPPED"), S.skipped)
        XCTAssertEqual(GitHubPR.checkRunState(status: "COMPLETED", conclusion: "NEUTRAL"), S.skipped)
        for s in ["IN_PROGRESS", "QUEUED", "WAITING"] {
            XCTAssertEqual(GitHubPR.checkRunState(status: s, conclusion: ""), S.pending, s)
        }
        XCTAssertEqual(GitHubPR.statusContextState("SUCCESS"), S.passed)
        XCTAssertEqual(GitHubPR.statusContextState("FAILURE"), S.failed)
        XCTAssertEqual(GitHubPR.statusContextState("ERROR"), S.failed)
        XCTAssertEqual(GitHubPR.statusContextState("PENDING"), S.pending)
        XCTAssertEqual(GitHubPR.statusContextState("EXPECTED"), S.pending)
    }

    func testReadsRunIdFromDetailsURL() {
        XCTAssertEqual(GitHubPR.runId(fromURL: "https://github.com/o/r/actions/runs/123456789/job/987654321"), 123_456_789)
        XCTAssertEqual(GitHubPR.runId(fromURL: "https://github.com/o/r/actions/runs/42"), 42)
        // A check run's own page and other CI services have no Actions run.
        XCTAssertEqual(GitHubPR.runId(fromURL: "https://github.com/o/r/runs/555"), 0)
        XCTAssertEqual(GitHubPR.runId(fromURL: "https://circleci.com/gh/o/r/77"), 0)
        XCTAssertEqual(GitHubPR.runId(fromURL: ""), 0)
    }

    func testParsesPullRequestWithMixedRollup() throws {
        let pr = try XCTUnwrap(GitHubPR.parsePullRequest(Self.fixture("pr-mixed.json")))
        XCTAssertEqual(pr.number, 7)
        XCTAssertEqual(pr.title, "Add PRs")
        XCTAssertEqual(pr.base, "main")
        XCTAssertEqual(pr.head, "feature")
        XCTAssertEqual(pr.reviewDecision, "CHANGES_REQUESTED")
        XCTAssertEqual(pr.displayState, "draft")
        XCTAssertTrue(pr.isOpen)
        // The lint re-run replaced the older failure.
        XCTAssertEqual(pr.checks.count, 6)
        XCTAssertEqual(pr.count(.passed), 2)
        XCTAssertEqual(pr.count(.failed), 2)
        XCTAssertEqual(pr.count(.pending), 1)
        XCTAssertEqual(pr.count(.skipped), 1)
        XCTAssertEqual(pr.checks[0].runId, 111)
        XCTAssertEqual(pr.checks[0].workflow, "CI")
        XCTAssertEqual(pr.checks[1].name, "lint")
        XCTAssertEqual(pr.checks[1].state, .passed)
        XCTAssertEqual(pr.checks[4].name, "ci/circleci")
        XCTAssertEqual(pr.checks[4].url, "https://circleci.com/gh/o/r/77")
        XCTAssertEqual(pr.checks[4].runId, 0)

        let merged = try XCTUnwrap(GitHubPR.parsePullRequest(Data(#"{"number": 1, "state": "MERGED", "isDraft": false}"#.utf8)))
        XCTAssertEqual(merged.displayState, "merged")
        XCTAssertFalse(merged.isOpen)
        XCTAssertTrue(merged.checks.isEmpty)
        XCTAssertEqual(GitHubPR.parsePullRequest(Data(#"{"number": 2, "state": "CLOSED"}"#.utf8))?.displayState, "closed")
        XCTAssertEqual(GitHubPR.parsePullRequest(Data(#"{"number": 2, "state": "OPEN"}"#.utf8))?.displayState, "open")
        XCTAssertNil(GitHubPR.parsePullRequest(Data("not json".utf8)))
        XCTAssertNil(GitHubPR.parsePullRequest(Data("[]".utf8)))
    }

    func testParsesRepoReviewsAndCreateOutput() throws {
        let repo = try XCTUnwrap(GitHubPR.parseRepoInfo(Self.fixture("repo-trunk.json")))
        XCTAssertEqual(repo.defaultBranch, "trunk")
        XCTAssertEqual(repo.nameWithOwner, "o/r")
        XCTAssertNil(GitHubPR.parseRepoInfo(Data("{}".utf8)))

        let top = Self.fixture("reviews-top.json")
        let reviews = GitHubPR.parseReviews(top)
        XCTAssertEqual(reviews.count, 2)
        XCTAssertEqual(reviews[0].author, "alice")
        XCTAssertEqual(reviews[0].state, "CHANGES_REQUESTED")
        XCTAssertEqual(GitHubPR.parseComments(top).count, 1)

        let inline = GitHubPR.parseInlineComments(Self.fixture("inline-two.json"))
        XCTAssertEqual(inline.count, 2)
        XCTAssertEqual(inline[0].line, 12)
        XCTAssertFalse(inline[0].outdated)
        XCTAssertEqual(inline[1].line, 5)
        XCTAssertTrue(inline[1].outdated)

        XCTAssertEqual(
            GitHubPR.url(fromCreateOutput: "\nCreating pull request for feature into main in o/r\n\nhttps://github.com/o/r/pull/8\n"),
            "https://github.com/o/r/pull/8"
        )
        XCTAssertEqual(GitHubPR.url(fromCreateOutput: "nothing"), "")
        XCTAssertTrue(GitHubPR.isNoPullRequest("no pull requests found for branch \"feature\"\n"))
        XCTAssertFalse(GitHubPR.isNoPullRequest("HTTP 502"))
        XCTAssertTrue(GitHubPR.isAuthFailure("To get started with GitHub CLI, please run:  gh auth login"))
        XCTAssertFalse(GitHubPR.isAuthFailure("no pull requests found"))
    }

    func testTidiesFailedLogTail() {
        var log = "build\tSet up job\t2026-12-01T10:00:00.1234567Z Starting\n"
        for i in 1...10 {
            log += "build\tRun tests\t2026-12-01T10:00:0\(i % 10).0000000Z \u{1b}[31mline \(i)\u{1b}[0m\n"
        }
        let all = GitHubPR.tidyFailedLog(log, maxLines: 0)
        XCTAssertTrue(all.hasPrefix("[build / Set up job]\nStarting\n[build / Run tests]\nline 1\n"), all)
        XCTAssertFalse(all.contains("\u{1b}"))
        XCTAssertFalse(all.contains("2026-12-01"))
        XCTAssertEqual(GitHubPR.tidyFailedLog(log, maxLines: 3), "line 8\nline 9\nline 10")
        // Output that is not in gh's column format passes through.
        XCTAssertEqual(GitHubPR.tidyFailedLog("plain\ntext\n\n", maxLines: 10), "plain\ntext")
    }

    // MARK: - Prompts, agent and draft

    func testBuildsFailureAndReviewPrompts() {
        var pr = GitHubPR.PullRequest()
        pr.number = 7
        pr.title = "Add PRs"
        pr.url = "https://github.com/o/r/pull/7"
        pr.checks = [
            .init(name: "build", workflow: "CI", state: .failed, url: "https://github.com/o/r/actions/runs/111/job/1", runId: 111),
            .init(name: "lint", workflow: "CI", state: .passed, url: "https://x", runId: 111),
            .init(name: "ci/circleci", workflow: "", state: .failed, url: "https://circleci.com/gh/o/r/77", runId: 0),
        ]
        let p = GitHubPR.failurePrompt(pr, logs: [.init(checkName: "build (CI)", runId: 111, log: "[build / Run tests]\nexpected 1, got 2")])
        XCTAssertTrue(p.hasPrefix("CI checks failed on pull request #7 \"Add PRs\" (https://github.com/o/r/pull/7)."))
        XCTAssertTrue(p.contains("- build (CI): https://github.com/o/r/actions/runs/111/job/1"))
        XCTAssertTrue(p.contains("- ci/circleci: https://circleci.com/gh/o/r/77"))
        XCTAssertFalse(p.contains("- lint"))
        XCTAssertTrue(p.contains("build (CI) (run 111)"))
        XCTAssertTrue(p.contains("expected 1, got 2"))

        XCTAssertEqual(GitHubPR.reviewPrompt(pr, reviews: [.init(author: "bob", state: "APPROVED", body: "")], comments: [], inline: []), "")
        let r = GitHubPR.reviewPrompt(
            pr,
            reviews: [.init(author: "alice", state: "CHANGES_REQUESTED", body: "Needs tests."), .init(author: "bob", state: "APPROVED", body: "")],
            comments: [.init(author: "carol", body: "Can you rename it?")],
            inline: [
                .init(author: "alice", path: "src/b.cpp", line: 3, outdated: false, body: "Typo"),
                .init(author: "alice", path: "src/a.cpp", line: 12, outdated: false, body: "Off by one"),
                .init(author: "bob", path: "src/a.cpp", line: 5, outdated: true, body: "Old note"),
            ]
        )
        XCTAssertTrue(r.hasPrefix("Review feedback on pull request #7"))
        XCTAssertTrue(r.contains("- alice (changes requested):\n  Needs tests."))
        XCTAssertFalse(r.contains("bob (approved)"))
        XCTAssertTrue(r.contains("- carol:\n  Can you rename it?"))
        // Inline comments by path, then line.
        let a5 = try? XCTUnwrap(r.range(of: "src/a.cpp:5 (bob, outdated)")).lowerBound
        let a12 = try? XCTUnwrap(r.range(of: "src/a.cpp:12 (alice)")).lowerBound
        let b3 = try? XCTUnwrap(r.range(of: "src/b.cpp:3 (alice)")).lowerBound
        XCTAssertTrue(a5! < a12! && a12! < b3!)
    }

    func testPicksAgentPaneAndDraft() {
        let shell = UUID(), other = UUID(), a1 = UUID(), a2 = UUID()
        let panes: [ChangesComments.AgentPane] = [
            .init(id: shell, label: "Shell", directory: "/repo", runsAgent: false),
            .init(id: other, label: "Opus · other", directory: "/elsewhere", runsAgent: true),
            .init(id: a1, label: "Opus · repo", directory: "/repo/sub", runsAgent: true),
            .init(id: a2, label: "Sonnet · repo", directory: "/repo", runsAgent: true),
        ]
        XCTAssertEqual(GitHubPR.pickAgentPane(panes, root: "/repo", focused: a2)?.id, a2)
        XCTAssertEqual(GitHubPR.pickAgentPane(panes, root: "/repo", focused: shell)?.id, a1)
        XCTAssertEqual(GitHubPR.pickAgentPane(panes, root: "/repo", focused: nil)?.id, a1)
        XCTAssertNil(GitHubPR.pickAgentPane(panes, root: "/rep", focused: a1))
        XCTAssertNil(GitHubPR.pickAgentPane(panes, root: "/nowhere", focused: other))

        XCTAssertEqual(GitHubPR.draft(subjectsOldestFirst: [], branch: "feature/x"), .init(title: "feature/x", body: ""))
        XCTAssertEqual(GitHubPR.draft(subjectsOldestFirst: ["Only commit"], branch: "b"), .init(title: "Only commit", body: ""))
        XCTAssertEqual(GitHubPR.draft(subjectsOldestFirst: ["First", "Second"], branch: "b"),
                       .init(title: "Second", body: "- First\n- Second"))
    }

    // MARK: - The model against a fake gh

    /// Answers gh calls from the fixtures as the Linux test's fake gh script
    /// does, logging "cwd|args"; runs git for real (no global config).
    private final class FakeGh: ProcessRunning, @unchecked Sendable {
        enum Mode { case normal, nopr, unauthed, closed }
        private let lock = NSLock()
        private var _mode = Mode.normal
        private var _log: [String] = []
        static let path = "/fake/bin/gh"

        var mode: Mode {
            get { lock.withLock { _mode } }
            set { lock.withLock { _mode = newValue } }
        }
        var log: [String] { lock.withLock { _log } }

        func run(executableURL: URL, arguments: [String], currentDirectoryURL: URL?, environment: [String: String]?) throws -> ProcessResult {
            guard executableURL.path == Self.path else {
                var env = environment ?? [:]
                env["GIT_CONFIG_GLOBAL"] = "/dev/null"
                return try ProcessRunner.shared.run(
                    executableURL: executableURL, arguments: arguments,
                    currentDirectoryURL: currentDirectoryURL, environment: env
                )
            }
            let args = arguments.joined(separator: " ")
            let mode = lock.withLock { () -> Mode in
                _log.append("\(currentDirectoryURL?.path ?? "")|\(args)")
                return _mode
            }
            func ok(_ name: String) -> ProcessResult {
                ProcessResult(terminationStatus: 0, stdout: String(decoding: GitHubPullRequestTests.fixture(name), as: UTF8.self), stderr: "")
            }
            func fail(_ err: String, _ code: Int32 = 1) -> ProcessResult { ProcessResult(terminationStatus: code, stdout: "", stderr: err) }
            if mode == .unauthed { return fail("To get started with GitHub CLI, please run:  gh auth login", 4) }
            switch true {
            case args == "auth status": return ProcessResult(terminationStatus: 0, stdout: "", stderr: "")
            case args.hasPrefix("repo view --json"): return ok("repo.json")
            case args.hasPrefix("pr view --json number"):
                if mode == .nopr { return fail("no pull requests found for branch \"feature\"") }
                if mode == .closed {
                    let closed = String(decoding: GitHubPullRequestTests.fixture("pr.json"), as: UTF8.self)
                        .replacingOccurrences(of: "\"OPEN\"", with: "\"CLOSED\"")
                    return ProcessResult(terminationStatus: 0, stdout: closed, stderr: "")
                }
                return ok("pr.json")
            case args == "run view 111 --log-failed": return ok("log.txt")
            case args == "pr view 7 --json reviews,comments": return ok("reviews.json")
            case args.hasPrefix("api repos/{owner}/{repo}/pulls/7/comments"): return ok("inline.json")
            case args.hasPrefix("pr create"):
                return ProcessResult(terminationStatus: 0, stdout: "Creating pull request\nhttps://github.com/o/r/pull/8\n", stderr: "")
            default: return fail("unexpected: \(args)", 2)
            }
        }
    }

    @discardableResult
    private nonisolated static func git(_ args: [String], in dir: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_AUTHOR_NAME"] = "Test"
        env["GIT_AUTHOR_EMAIL"] = "t@example.com"
        env["GIT_COMMITTER_NAME"] = "Test"
        env["GIT_COMMITTER_EMAIL"] = "t@example.com"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func refreshed(_ model: PullRequestModel, _ action: () -> Void) async {
        let e = expectation(description: "refreshed")
        e.assertForOverFulfill = false
        model.onRefreshed = { e.fulfill() }
        action()
        await fulfillment(of: [e], timeout: 20)
        model.onRefreshed = nil
    }

    /// Waits for any refresh in flight (create starts one) to land.
    private func settle(_ model: PullRequestModel) async {
        for _ in 0..<400 where model.inFlight {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(model.inFlight)
    }

    func testModelDrivesFakeGhFromWorktree() async throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("gh-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: temp) }
        // origin (bare) <- main repo; the PR branch lives in a linked worktree.
        let origin = temp + "/origin.git", repo = temp + "/repo", wt = temp + "/wt"
        try FileManager.default.createDirectory(atPath: origin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try Self.git(["init", "-q", "--bare", "-b", "main"], in: origin)
        try Self.git(["init", "-q", "-b", "main"], in: repo)
        try "a\n".write(toFile: repo + "/a.txt", atomically: true, encoding: .utf8)
        try Self.git(["add", "."], in: repo)
        try Self.git(["commit", "-qm", "initial"], in: repo)
        try Self.git(["remote", "add", "origin", origin], in: repo)
        try Self.git(["push", "-q", "-u", "origin", "main"], in: repo)
        try Self.git(["worktree", "add", "-q", "-b", "feature", wt], in: repo)
        try Self.git(["commit", "-q", "--allow-empty", "-m", "First change"], in: wt)
        try Self.git(["commit", "-q", "--allow-empty", "-m", "Second change"], in: wt)

        let fake = FakeGh()
        let model = PullRequestModel(client: GitHubPR.Client(
            runner: fake,
            ghPath: { FakeGh.path },
            searchPath: { "/usr/bin:/bin" }
        ))
        let shell = UUID(), mainAgent = UUID(), wtAgent = UUID()
        var sent: [(UUID, String)] = []
        var clipboard = ""
        var noAgents = false
        var focused: UUID?
        model.environment = PullRequestModel.Environment(
            agentPanes: {
                noAgents ? [] : [
                    .init(id: shell, label: "Shell", directory: wt, runsAgent: false),
                    .init(id: mainAgent, label: "Opus · main", directory: repo, runsAgent: true),
                    .init(id: wtAgent, label: "Opus · wt", directory: wt + "/src", runsAgent: true),
                ]
            },
            focusedPane: { focused },
            sendToAgent: { id, text in
                sent.append((id, text))
                return true
            },
            copyToClipboard: { clipboard = $0 }
        )

        // Hidden: only marked stale, nothing runs.
        model.setRepository(root: wt, branch: "feature")
        XCTAssertTrue(fake.log.isEmpty)
        XCTAssertEqual(model.state, .loading)

        await refreshed(model) { model.setPanelVisible(true) }
        XCTAssertEqual(model.state, .pullRequest)
        XCTAssertEqual(model.pr?.number, 7)
        XCTAssertEqual(model.failed, 1)
        XCTAssertEqual(model.pending, 1)
        XCTAssertEqual(model.passed, 1)
        XCTAssertEqual(model.defaultBranch, "main")
        // Checks run and the panel shows: polling, from 30 s, backing off.
        XCTAssertTrue(model.isPolling)
        XCTAssertEqual(model.nextPollInterval, 2 * PullRequestModel.pollInterval)
        model.setPanelVisible(false)
        XCTAssertFalse(model.isPolling)

        // Every gh call that depends on the repository ran in the worktree.
        for line in fake.log where !line.hasSuffix("|auth status") {
            XCTAssertEqual(line.components(separatedBy: "|").first, wt, line)
        }
        XCTAssertTrue(fake.log.contains(wt + "|pr view --json " + GitHubPR.prViewFields))

        // Send failures: the failed check, its log tail, to the worktree's agent.
        focused = mainAgent  // not in this worktree
        var notes: [String] = []
        func handoff(_ action: () -> Void) async {
            let e = expectation(description: "handed off")
            model.onHandedOff = { note, _ in notes.append(note); e.fulfill() }
            action()
            await fulfillment(of: [e], timeout: 20)
        }
        await handoff { model.sendFailuresToAgent() }
        XCTAssertEqual(sent.last?.0, wtAgent)
        XCTAssertTrue(sent.last?.1.contains("- build (CI): https://github.com/o/r/actions/runs/111/job/1") == true)
        XCTAssertTrue(sent.last?.1.contains("FAIL: widget_test expected 3") == true)
        XCTAssertTrue(notes.last?.contains("Opus · wt") == true)
        XCTAssertEqual(model.note, notes.last)

        await handoff { model.sendReviewCommentsToAgent() }
        XCTAssertTrue(sent.last?.1.contains("Rename foo.") == true)
        XCTAssertTrue(sent.last?.1.contains("src/a.cpp:4 (alice):\n  Off by one") == true)

        // No agent in the worktree: the prompt goes to the clipboard instead.
        noAgents = true
        let sentBefore = sent.count
        await handoff { model.sendFailuresToAgent() }
        XCTAssertEqual(sent.count, sentBefore)
        XCTAssertTrue(clipboard.contains("FAIL: widget_test expected 3"))
        XCTAssertTrue(notes.last?.contains("clipboard") == true)
        noAgents = false

        // Open PR: the draft from the branch's commits, then create, which
        // pushes the upstream-less branch first.
        let drafted = expectation(description: "draft")
        var draft: GitHubPR.Draft?
        model.onDraftReady = { d, _ in draft = d; drafted.fulfill() }
        model.prepareCreate()
        await fulfillment(of: [drafted], timeout: 20)
        XCTAssertEqual(draft, .init(title: "Second change", body: "- First change\n- Second change"))

        let created = expectation(description: "created")
        var createdURL = ""
        var createError = ""
        model.onCreated = { url, _ in createdURL = url; created.fulfill() }
        model.onCreateFailed = { err, _ in createError = err; created.fulfill() }
        model.create(title: "My PR", body: "Body text", draft: true)
        XCTAssertEqual(model.operation, .create)
        await fulfillment(of: [created], timeout: 60)
        XCTAssertEqual(createError, "")
        XCTAssertEqual(createdURL, "https://github.com/o/r/pull/8")
        XCTAssertTrue(fake.log.contains(wt + "|pr create --head feature --title My PR --body Body text --base main --draft"), "\(fake.log)")
        XCTAssertTrue(try Self.git(["branch", "--list", "feature"], in: origin).contains("feature"))

        // No PR for the branch: Open PR, no error, and no polling.
        fake.mode = .nopr
        await settle(model)
        model.setPanelVisible(true)
        await settle(model)
        await refreshed(model) { model.refresh() }
        XCTAssertEqual(model.state, .none)
        XCTAssertEqual(model.error, "")
        XCTAssertFalse(model.isPolling)

        // A closed PR: state only, and no polling though a check still runs.
        fake.mode = .closed
        await refreshed(model) { model.refresh() }
        XCTAssertEqual(model.state, .pullRequest)
        XCTAssertEqual(model.pr?.displayState, "closed")
        XCTAssertEqual(model.pending, 1)
        XCTAssertFalse(model.isPolling)

        // Logged out: the hint, nothing else.
        fake.mode = .unauthed
        await refreshed(model) { model.refresh() }
        XCTAssertEqual(model.state, .unauthenticated)
        XCTAssertEqual(model.hint, "Run gh auth login to open PRs")
        XCTAssertEqual(model.error, "")

        // After `gh auth login`, the next refresh re-checks and recovers.
        fake.mode = .normal
        await refreshed(model) { model.refresh() }
        XCTAssertEqual(model.state, .pullRequest)
        XCTAssertTrue(model.isPolling)

        // The default branch with no PR: nothing to offer.
        fake.mode = .nopr
        await refreshed(model) { model.setRepository(root: wt, branch: "main") }
        XCTAssertEqual(model.state, .defaultBranch)

        // Detached HEAD: hidden, and polling stops.
        model.setRepository(root: wt, branch: "(abc1234)")
        XCTAssertEqual(model.state, .hidden)
        XCTAssertFalse(model.isPolling)
    }

    /// A branch that tracks the base (`git checkout -b fix origin/main`) is
    /// pushed to its own name, even when push.default would send it to main.
    func testOpeningAPullRequestNeverPushesToTheBase() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("gh-base-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let origin = temp + "/origin.git", repo = temp + "/repo"
        try FileManager.default.createDirectory(atPath: origin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try Self.git(["init", "-q", "--bare", "-b", "main"], in: origin)
        try Self.git(["init", "-q", "-b", "main"], in: repo)
        try Self.git(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
        try Self.git(["remote", "add", "origin", origin], in: repo)
        try Self.git(["push", "-q", "-u", "origin", "main"], in: repo)
        let mainBefore = try Self.git(["rev-parse", "main"], in: origin)

        let fake = FakeGh()
        let client = GitHubPR.Client(runner: fake, ghPath: { FakeGh.path }, searchPath: { "/usr/bin:/bin" })
        for mode in ["simple", "upstream", "matching"] {
            let fix = "fix-" + mode
            try Self.git(["config", "push.default", mode], in: repo)
            try Self.git(["checkout", "-q", "-b", fix, "--track", "origin/main"], in: repo)
            // The second time, it tracks its own branch; new commits go there too.
            for message in ["one", "two"] {
                try Self.git(["commit", "-q", "--allow-empty", "-m", message], in: repo)
                let made = client.createPullRequest(root: repo, base: "main", title: "T", body: "B", draft: false)
                XCTAssertEqual(made.error, "", mode)
                XCTAssertEqual(fake.log.last, repo + "|pr create --head \(fix) --title T --body B --base main")
                XCTAssertEqual(try Self.git(["rev-parse", fix], in: origin), try Self.git(["rev-parse", "HEAD"], in: repo), mode)
                XCTAssertEqual(try Self.git(["rev-parse", "main"], in: origin), mainBefore, mode)
            }
        }

        // From a branch tracking a local one: pushed to origin, not to ".".
        try Self.git(["checkout", "-q", "-b", "local", "--track", "fix-simple"], in: repo)
        try Self.git(["commit", "-q", "--allow-empty", "-m", "local"], in: repo)
        XCTAssertEqual(client.createPullRequest(root: repo, base: "main", title: "T", body: "B", draft: false).error, "")
        XCTAssertEqual(try Self.git(["rev-parse", "local"], in: origin), try Self.git(["rev-parse", "HEAD"], in: repo))

        // From the base itself, named or looked up: refused, nothing pushed.
        try Self.git(["checkout", "-q", "main"], in: repo)
        try Self.git(["commit", "-q", "--allow-empty", "-m", "on main"], in: repo)
        let calls = fake.log.count
        for base in ["main", ""] {
            XCTAssertNotEqual(client.createPullRequest(root: repo, base: base, title: "T", body: "B", draft: false).error, "")
        }
        XCTAssertEqual(fake.log.count, calls)
        XCTAssertEqual(try Self.git(["rev-parse", "main"], in: origin), mainBefore)
    }

    func testMissingGhGivesTheInstallHint() async {
        let model = PullRequestModel(client: GitHubPR.Client(runner: FakeGh(), ghPath: { nil }, searchPath: { "" }))
        model.setRepository(root: "/tmp", branch: "feature")
        await refreshed(model) { model.setPanelVisible(true) }
        XCTAssertEqual(model.state, .missing)
        XCTAssertEqual(model.hint, "Install the GitHub CLI (gh) to open PRs")
        XCTAssertFalse(model.isPolling)
    }
}
