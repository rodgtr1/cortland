import XCTest
import TOMLKit
import CortlandCore
@testable import Cortland

/// The checks' evidence (mac-parity.md section 5, as cortland-linux's
/// verify.h): narrow rules, lock waits that don't count against the timeout,
/// the heavy-check permit, flaky-test replay, per-run provenance with a
/// tree that changed mid-run never a pass, and comparison with the base
/// commit in a throwaway worktree.
@MainActor
final class CheckEvidenceTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("evidence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        temp = URL(fileURLWithPath: Verify.cleanPath((temp.path as NSString).resolvingSymlinksInPath))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: - Helpers

    @discardableResult
    private func git(_ args: [String], in dir: URL) throws -> String {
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
        XCTAssertEqual(p.terminationStatus, 0, "git \(args.joined(separator: " "))")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeRepo(_ name: String) throws -> URL {
        let repo = temp.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.email", "t@example.com"], in: repo)
        try git(["config", "user.name", "Test"], in: repo)
        try write("a\n", "a.txt", in: repo)
        try git(["add", "."], in: repo)
        try git(["commit", "-qm", "init"], in: repo)
        return repo
    }

    private func write(_ text: String, _ path: String, in repo: URL, executable: Bool = false) throws {
        let url = repo.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
    }

    private func commit(_ repo: URL, _ message: String) throws -> String {
        try git(["add", "-A"], in: repo)
        try git(["commit", "-qm", message], in: repo)
        return try git(["rev-parse", "HEAD"], in: repo)
    }

    private func spin(_ what: String, timeout: TimeInterval = 20, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Runs `commands` with the window's spawner until they end.
    private func runChecks(_ commands: [Verify.Command], timeout: Int = 30, lockWait: Int = 30,
                           in dir: URL? = nil, sawWaiting: UnsafeMutablePointer<Bool>? = nil) -> [Verify.CheckResult] {
        let runner = Verify.CheckRunner(
            Verify.CheckRunner.Options(commands: commands, directory: (dir ?? temp).path,
                                       environment: ProcessInfo.processInfo.environment,
                                       timeoutSeconds: timeout, lockWaitSeconds: lockWait),
            spawn: Verify.threadSpawner(), later: { DispatchQueue.main.async(execute: $0) })
        var waited = false
        runner.onChange = { [unowned runner] in
            if runner.checks.contains(where: \.waiting) { waited = true }
        }
        runner.start()
        spin("the checks", timeout: 60) { runner.finished }
        sawWaiting?.pointee = waited
        return runner.checks
    }

    /// Said before the lines kept: `seq` prints more than those.
    func testANestedSandboxIsFoundInOutputThatIsntKept() throws {
        let denial = "echo 'sandbox-exec: sandbox_apply: Operation not permitted'; seq 1 \(Verify.tailLines + 1)"
        let checks = runChecks([Verify.Command(name: "box", command: denial + "; false"),
                                Verify.Command(name: "passes", command: denial), Verify.Command(name: "plain", command: "false")])
        XCTAssertFalse(checks[0].outputTail.contains("sandbox_apply"))
        // More than is kept as it's read, too.
        let long = runChecks([Verify.Command(name: "long", command: denial + "; yes | head -c \(Verify.maxOutputBytes * 2); false")])
        XCTAssertTrue(long[0].nestedSandbox)
        XCTAssertEqual(try json(Verify.CheckJSON(checks[0]))["nested_sandbox"] as? Bool, true)
        XCTAssertNil(try json(Verify.CheckJSON(checks[1]))["nested_sandbox"])
        XCTAssertNil(try json(Verify.CheckJSON(checks[2]))["nested_sandbox"])
    }

    /// A check that passed with nothing to run says so with its last line
    /// (Verify.unchangedMarker); one that failed, or ran something after, or
    /// only says it in passing, doesn't.
    func test_verifyKnowsAnUnchangedCheck() throws {
        let marker = "echo '\(Verify.unchangedMarker)'"
        let checks = runChecks(["echo git tests: skipped; \(marker); echo", "\(marker); echo 'ran: 5 passed'", "\(marker); exit 3",
                                "echo 'git tests: unchanged since they last passed, skipped'", "echo \"it said $(\(marker))\"", "true"]
            .enumerated().map { Verify.Command(name: "c\($0)", command: $1) })
        XCTAssertEqual(checks.count, 6)
        for (i, c) in checks.enumerated() {
            XCTAssertEqual(c.state, i == 2 ? .failed : .passed, "\(i)")
            XCTAssertEqual(try json(Verify.CheckJSON(c))["unchanged"] as? Bool, i == 0 ? true : nil, "\(i)")
        }
    }

    private func json(_ value: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    @MainActor private final class Rig {
        var global = VerifyConfig()
        var sent: [(UUID, String)] = []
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
                copyToClipboard: { _ in },
                openFile: { _ in }
            )
        }

        func verify(_ repo: URL) -> VerifyModel.ControlReply? {
            var reply: VerifyModel.ControlReply?
            model.runForPane(pane, root: repo.path, wait: true) { reply = $0 }
            let deadline = Date().addingTimeInterval(30)
            while reply == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return reply
        }
    }

    private func finished(_ reply: VerifyModel.ControlReply?, line: UInt = #line) -> VerifyModel.RootState? {
        guard case .finished(let s)? = reply else {
            XCTFail("not finished: \(String(describing: reply))", line: line)
            return nil
        }
        return s
    }

    // MARK: - verify.toml keys

    func testParsesNarrowTestsReplayAndLockWait() throws {
        let file = Verify.parseRepoFile(Data("""
        lock_wait_seconds = 120
        commands = [{ name = "unit", run = "make test", tests = " QTest ", replay = "make one" }, "make lint"]
        narrow = [
          { paths = ["docs", "site/"], check = "scripts/check-docs" },
          { paths = ["a/../b"], check = "scripts/x" },
          { paths = ["web"], check = "../escape" },
          { paths = [], check = "scripts/y" },
          { paths = ["web/"], check = "scripts/web.sh", name = "web" },
          "not a table",
        ]
        """.utf8))
        XCTAssertEqual(file.error, "")
        let s = file.settings
        XCTAssertEqual(s.commands.map(\.tests), ["qtest", ""])
        XCTAssertEqual(s.commands.map(\.replay), ["make one", ""])
        XCTAssertEqual(s.lockWaitSeconds, 120)
        XCTAssertEqual(s.narrow, [
            Verify.NarrowRule(name: "check-docs", paths: ["docs/", "site/"], check: "scripts/check-docs"),
            Verify.NarrowRule(name: "web", paths: ["web/"], check: "scripts/web.sh"),
        ])
        XCTAssertEqual(s.narrow.first?.command, Verify.Command(name: "check-docs", command: "./scripts/check-docs"))

        // Defaults and bounds.
        XCTAssertEqual(Verify.settings(from: VerifyConfig()).lockWaitSeconds, 1800)
        XCTAssertEqual(Verify.parseRepoFile(Data("lock_wait_seconds = 0\n".utf8)).settings.lockWaitSeconds, 1800)
        XCTAssertEqual(Verify.parseRepoFile(Data("lock_wait_seconds = 999999\n".utf8)).settings.lockWaitSeconds, 24 * 3600)
        // A bad narrow value is no rule, not a broken file.
        let bad = Verify.parseRepoFile(Data("commands = [\"true\"]\nnarrow = 3\n".utf8))
        XCTAssertEqual(bad.error, "")
        XCTAssertEqual(bad.settings.narrow, [])
        XCTAssertEqual(bad.settings.commands.count, 1)

        // The repository's file beats config.toml's lock budget only when it sets one; narrow is only the repository's.
        var global = Verify.settings(from: VerifyConfig(lockWaitSeconds: 60))
        global.narrow = [Verify.NarrowRule(name: "g", paths: ["g/"], check: "g")]
        let repo = Verify.parseRepoFile(Data("commands = [\"true\"]\n".utf8))
        let merged = Verify.merge(global: global, repo: repo.settings, repoTable: repo.table)
        XCTAssertEqual(merged.lockWaitSeconds, 60)
        XCTAssertEqual(merged.narrow, [])
        XCTAssertEqual(Verify.merge(global: global, repo: s, repoTable: file.table).lockWaitSeconds, 120)
    }

    // MARK: - Narrow selection

    func testNarrowForCoversOnlyAChangeInsideOneRulesFolders() throws {
        let repo = try makeRepo("narrow")
        try write("#!/bin/sh\necho docs ok\n", "scripts/check-docs", in: repo, executable: true)
        try write("#!/bin/sh\n", "scripts/plain", in: repo)
        try write("# Docs\n", "docs/a.md", in: repo)
        try write("narrow = [{ paths = [\"docs\"], check = \"scripts/check-docs\" }]\n", ".cortland/verify.toml", in: repo)
        let base = try commit(repo, "base")
        let rules = Verify.readRepoFile(repo.path).settings.narrow
        XCTAssertEqual(rules.count, 1)
        var rulesIn = rules
        func narrow(_ base: String = base, rules: [Verify.NarrowRule]? = nil, sandboxed: Bool = false) -> Verify.Narrowed {
            Verify.narrowFor(repo.path, base: base, rules: rules ?? rulesIn, fileRoot: repo.path, sandboxed: sandboxed)
        }

        XCTAssertEqual(narrow(rules: []).why, "its verify.toml narrows nothing")
        XCTAssertEqual(narrow("abc").why, "there's no pinned base commit")
        XCTAssertEqual(narrow().why, "nothing changed since the pinned base commit")

        // An edit in the files, then committed with an untracked one beside it.
        try write("# Docs, more\n", "docs/a.md", in: repo)
        var n = narrow()
        XCTAssertTrue(n.ok, n.why)
        XCTAssertEqual(n.rule, rules[0])
        XCTAssertEqual(n.files, 1)
        XCTAssertEqual(n.head, base)
        let head = try commit(repo, "docs")
        try write("new\n", "docs/b.md", in: repo)
        n = narrow()
        XCTAssertTrue(n.ok, n.why)
        XCTAssertEqual(n.head, head)
        XCTAssertEqual(n.files, 2)
        XCTAssertEqual(try json(n.json) as NSDictionary, [
            "base": base, "head": head, "check": "scripts/check-docs", "paths": ["docs/"], "files": 2,
        ] as NSDictionary)

        // Anything outside its folders.
        try write("int x;\n", "src/x.c", in: repo)
        XCTAssertEqual(narrow().why, "src/x.c is outside docs/")
        try FileManager.default.removeItem(at: repo.appendingPathComponent("src"))
        // The check itself, or the verify.toml.
        try write("#!/bin/sh\nexit 0\n", "scripts/check-docs", in: repo, executable: true)
        XCTAssertEqual(narrow().why, "scripts/check-docs is outside docs/")
        rulesIn = [Verify.NarrowRule(name: "d", paths: ["docs/", "scripts/"], check: "scripts/check-docs")]
        XCTAssertEqual(narrow().why, "it changes scripts/check-docs itself")
        rulesIn = rules
        try git(["checkout", "-q", "--", "scripts/check-docs"], in: repo)
        try write("narrow = []\n", ".cortland/verify.toml", in: repo)
        XCTAssertEqual(narrow().why, "its verify.toml isn't the pinned base's")
        try git(["checkout", "-q", "--", ".cortland/verify.toml"], in: repo)
        XCTAssertTrue(narrow().ok)
        // A link.
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("docs/link").path,
                                                   withDestinationPath: "/etc/hosts")
        XCTAssertEqual(narrow().why, "docs/link is a link or a nested repository")
        try FileManager.default.removeItem(at: repo.appendingPathComponent("docs/link"))
        // A nested repository added: part of the change, and for a sandboxed agent refused before a diff looks in it.
        try git(["update-index", "--add", "--cacheinfo", "160000,\(try git(["rev-parse", "HEAD"], in: repo)),docs/nested"], in: repo)
        XCTAssertEqual(narrow().why, "docs/nested is a link or a nested repository")
        XCTAssertEqual(narrow(sandboxed: true).why, "its index has a nested repository")
        try git(["update-index", "--force-remove", "docs/nested"], in: repo)
        // A check that isn't an executable file of the base.
        XCTAssertEqual(narrow(rules: [Verify.NarrowRule(name: "p", paths: ["docs/"], check: "scripts/plain")]).why,
                       "scripts/plain isn't an executable file of the pinned base commit")
        // A base the branch isn't made from.
        let tree = try git(["rev-parse", "HEAD^{tree}"], in: repo)
        let orphan = try git(["commit-tree", tree, "-m", "elsewhere"], in: repo)
        XCTAssertEqual(narrow(orphan).why, "its branch isn't made from the pinned base commit")
        // A verify.toml the base doesn't have, kept out of the change by .gitignore.
        try FileManager.default.removeItem(at: repo.appendingPathComponent(".cortland/verify.toml"))
        try write(".cortland/\n", ".gitignore", in: repo)
        let without = try commit(repo, "no verify.toml")
        try write("narrow = [{ paths = [\"docs\"], check = \"scripts/check-docs\" }]\n", ".cortland/verify.toml", in: repo)
        try write("# again\n", "docs/a.md", in: repo)
        XCTAssertEqual(Verify.narrowFor(repo.path, base: without, rules: rules, fileRoot: repo.path, sandboxed: false).why,
                       "its verify.toml isn't the pinned base's")
        // Read from another checkout (the main one's): it needn't be this base's.
        let elsewhere = Verify.narrowFor(repo.path, base: without, rules: rules, fileRoot: temp.appendingPathComponent("main").path,
                                         sandboxed: false)
        XCTAssertTrue(elsewhere.ok, elsewhere.why)
    }

    func testRunNarrowRunsOnlyTheCoveringCheckAndFullChecksWaitForIt() throws {
        let repo = try makeRepo("run-narrow")
        let log = temp.appendingPathComponent("log").path
        try write("#!/bin/sh\necho docs >> '\(log)'\nsleep 1\n", "scripts/check-docs", in: repo, executable: true)
        try write("""
        commands = [{ name = "full", run = "echo full >> '\(log)'" }]
        narrow = [{ paths = ["docs"], check = "scripts/check-docs" }]
        """, ".cortland/verify.toml", in: repo)
        let base = try commit(repo, "base")
        try write("# Docs\n", "docs/a.md", in: repo)
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        var narrowReply: VerifyModel.ControlReply?
        var fullReply: VerifyModel.ControlReply?
        rig.model.runNarrow(rig.pane, root: repo.path, base: base) { narrowReply = $0 }
        spin("the narrow run to start") { rig.model.isRunning(repo.path) }
        // Full checks asked for meanwhile wait for it, and run after it.
        rig.model.runForPane(rig.pane, root: repo.path, wait: true) { fullReply = $0 }
        spin("both") { narrowReply != nil && fullReply != nil }
        let n = try XCTUnwrap(finished(narrowReply))
        XCTAssertEqual(n.checks.map(\.name), ["check-docs"])
        XCTAssertEqual(n.checks.map(\.state), [.passed])
        XCTAssertEqual(n.evidence.narrow?.check, "scripts/check-docs")
        XCTAssertEqual(n.evidence.narrow?.base, base)
        XCTAssertFalse(n.evidence.inputsChanged)
        let f = try XCTUnwrap(finished(fullReply))
        XCTAssertEqual(f.checks.map(\.name), ["full"])
        XCTAssertNil(f.evidence.narrow)
        XCTAssertEqual(try String(contentsOfFile: log, encoding: .utf8), "docs\nfull\n")

        // Not covered: nothing runs, and the caller asks for the full checks.
        try write("x\n", "other.txt", in: repo)
        var refused: VerifyModel.ControlReply?
        rig.model.runNarrow(rig.pane, root: repo.path, base: base) { refused = $0 }
        spin("the refusal") { refused != nil }
        guard case .failed(let why)? = refused else { return XCTFail("\(String(describing: refused))") }
        XCTAssertEqual(why, "other.txt is outside docs/")
        XCTAssertEqual(try String(contentsOfFile: log, encoding: .utf8), "docs\nfull\n")
    }

    /// A submodule the base has already, and only docs changed: narrowed as
    /// ever, but never in a sandboxed agent's checkout.
    func testAnUnchangedSubmoduleStopsNarrowingOnlyForASandboxedAgent() throws {
        let repo = try makeRepo("narrow-submodule")
        try write("#!/bin/sh\n", "scripts/check-docs", in: repo, executable: true)
        try write("""
        commands = ["true"]
        narrow = [{ paths = ["docs"], check = "scripts/check-docs" }]
        """, ".cortland/verify.toml", in: repo)
        let first = try commit(repo, "first")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("vendor/lib"), withIntermediateDirectories: true)
        try git(["update-index", "--add", "--cacheinfo", "160000,\(first),vendor/lib"], in: repo)
        try git(["commit", "-qm", "submodule"], in: repo)
        let base = try git(["rev-parse", "HEAD"], in: repo)
        try write("# Docs\n", "docs/a.md", in: repo)
        try git(["add", "docs"], in: repo)
        try git(["commit", "-qm", "docs"], in: repo)

        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        func run() -> VerifyModel.ControlReply? {
            var reply: VerifyModel.ControlReply?
            rig.model.runNarrow(rig.pane, root: repo.path, base: base) { reply = $0 }
            spin("the narrow run") { reply != nil }
            return reply
        }
        let s = try XCTUnwrap(finished(run()))
        XCTAssertEqual(s.checks.map(\.name), ["check-docs"])
        XCTAssertFalse(s.evidence.inputsChanged, "looked at again at its end, it's still covered")

        let state = PaneLaunch.SandboxState(root: Sandbox.realPath(repo.path), allowNetwork: true, gitConfigProtected: true,
                                            rules: [Sandbox.Rule(path: "/", mode: .readWrite)])
        rig.model.environment.confine = { root, _ in
            Verify.Confinement.of(root: root, own: state, panes: [], config: SandboxConfig(), home: "/Users/nobody",
                                  controlSocketPath: "/c.sock", daemonSocketPath: "/d.sock")
        }
        guard case .failed(let why)? = run() else { return XCTFail("it was narrowed") }
        XCTAssertEqual(why, "its index has a nested repository")
        // One whose checks can't run is a sandboxed agent all the same.
        rig.model.environment.confine = { _, _ in .failure(QueueError("no")) }
        guard case .failed(let unknown)? = run() else { return XCTFail("it was narrowed") }
        XCTAssertEqual(unknown, "its index has a nested repository")
    }

    func testANarrowRunWhoseChangeGrowsMidRunIsStale() throws {
        let repo = try makeRepo("narrow-grows")
        // The check changes a file outside its folders while it runs.
        try write("#!/bin/sh\necho x > outside.txt\n", "scripts/check-docs", in: repo, executable: true)
        try write("""
        commands = ["true"]
        narrow = [{ paths = ["docs"], check = "scripts/check-docs" }]
        """, ".cortland/verify.toml", in: repo)
        let base = try commit(repo, "base")
        try write("# Docs\n", "docs/a.md", in: repo)
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        var reply: VerifyModel.ControlReply?
        rig.model.runNarrow(rig.pane, root: repo.path, base: base) { reply = $0 }
        spin("the narrow run") { reply != nil }
        let s = try XCTUnwrap(finished(reply))
        XCTAssertEqual(s.checks.map(\.state), [.passed])
        XCTAssertTrue(s.evidence.inputsChanged, "it no longer covers the change, and the tree changed")
        XCTAssertNil(rig.model.paneChecks[rig.pane], "a stale pass is no pass")
    }

    // MARK: - Lock waits

    func testLockLinesAndTheClock() {
        XCTAssertEqual(Verify.parseLockLine("waiting build lock\n"), Verify.LockEvent(kind: .waiting, lock: "build lock"))
        XCTAssertEqual(Verify.parseLockLine("acquired"), Verify.LockEvent(kind: .acquired))
        XCTAssertEqual(Verify.parseLockLine("waitingx"), Verify.LockEvent())
        XCTAssertEqual(Verify.parseLockLine("hello"), Verify.LockEvent())
        var buffer = Data("waiting a\nacq".utf8)
        XCTAssertEqual(Verify.takeLockLines(&buffer), [Verify.LockEvent(kind: .waiting, lock: "a")])
        buffer.append(Data("uired\n".utf8))
        XCTAssertEqual(Verify.takeLockLines(&buffer), [Verify.LockEvent(kind: .acquired)])
        buffer = Data(repeating: 0x61, count: 5000)
        XCTAssertEqual(Verify.takeLockLines(&buffer), [])
        XCTAssertTrue(buffer.isEmpty, "no newline in 4 KiB isn't the protocol")

        // 10 s to run, 60 s to wait. 3 s run, 20 s wait, 2 s run: 5 s left to run.
        var clock = Verify.LockClock(timeoutSeconds: 10, lockWaitSeconds: 60, now: 0)
        XCTAssertEqual(clock.deadline.at, 10_000)
        XCTAssertEqual(clock.deadline.expiry, .run)
        XCTAssertTrue(clock.apply(Verify.LockEvent(kind: .waiting, lock: "db"), now: 3000))
        XCTAssertTrue(clock.waiting)
        XCTAssertEqual(clock.deadline.at, 63_000)
        XCTAssertEqual(clock.deadline.expiry, .wait)
        XCTAssertFalse(clock.apply(Verify.LockEvent(kind: .waiting), now: 4000), "nested: already waiting")
        XCTAssertFalse(clock.apply(Verify.LockEvent(kind: .acquired), now: 5000))
        XCTAssertTrue(clock.apply(Verify.LockEvent(kind: .acquired), now: 23_000))
        XCTAssertEqual(clock.waitedMs(now: 23_000), 20_000)
        XCTAssertEqual(clock.deadline.at, 30_000)
        XCTAssertEqual(clock.deadline.expiry, .run)
        // A second wait has what's left of the budget.
        XCTAssertTrue(clock.apply(Verify.LockEvent(kind: .waiting), now: 25_000))
        XCTAssertEqual(clock.deadline.at, 65_000)
        XCTAssertEqual(clock.lockName, "db")
        clock.finish(now: 26_000)
        XCTAssertEqual(clock.waitedMs(now: 99_000), 21_000)
        XCTAssertFalse(clock.apply(Verify.LockEvent(kind: .acquired), now: 27_000), "acquired without a wait")
    }

    func testTimeSpentWaitingForALockDoesNotCountAgainstTheTimeout() throws {
        var saw = false
        // 1 s to run; it waits 2.5 s for a lock, then runs briefly.
        let checks = runChecks([Verify.Command(
            name: "build",
            command: "echo 'waiting build-lock' >&$CORTLAND_LOCK_FD; sleep 2.5; echo acquired >&$CORTLAND_LOCK_FD; echo built"
        )], timeout: 1, sawWaiting: &saw)
        let c = try XCTUnwrap(checks.first)
        XCTAssertEqual(c.state, .passed, c.outputTail)
        XCTAssertTrue(saw, "it showed as waiting")
        XCTAssertFalse(c.waiting)
        XCTAssertEqual(c.lockName, "build-lock")
        XCTAssertGreaterThanOrEqual(c.lockWaitMs, 2000)
        XCTAssertLessThan(c.durationMs - c.lockWaitMs, 1000)
        XCTAssertTrue(c.reason.hasPrefix("waited "), c.reason)
        XCTAssertTrue(c.reason.hasSuffix(" s for build-lock first"), c.reason)
        let j = try json(Verify.CheckJSON(c))
        XCTAssertEqual(j["lock"] as? String, "build-lock")
        XCTAssertEqual(j["lock_wait_ms"] as? Int, c.lockWaitMs)
        XCTAssertEqual(j["run_ms"] as? Int, c.durationMs - c.lockWaitMs)
        XCTAssertEqual(j["exit_kind"] as? String, "passed")

        // The fd is 10 or above, so a lock helper's `exec 9>` never takes it.
        let fd = runChecks([Verify.Command(name: "fd", command: "test \"$CORTLAND_LOCK_FD\" -ge 10 && echo >&$CORTLAND_LOCK_FD")])
        XCTAssertEqual(fd.first?.state, .passed, fd.first?.outputTail ?? "")
    }

    func testAWaitPastItsBudgetGivesUpAndTheRunTimeoutStillApplies() throws {
        let start = Date()
        let gaveUp = try XCTUnwrap(runChecks([Verify.Command(
            name: "db", command: "echo 'waiting db' >&$CORTLAND_LOCK_FD; sleep 30"
        )], timeout: 30, lockWait: 1).first)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertEqual(gaveUp.state, .waitTimedOut)
        XCTAssertTrue(gaveUp.state.isFailure)
        XCTAssertFalse(Verify.repairable(gaveUp), "a wait that gave up isn't the agent's to fix")
        XCTAssertEqual(gaveUp.exitCode, -1)
        XCTAssertTrue(gaveUp.reason.hasPrefix("gave up after waiting 1 s for db, which something else held (lock_wait_seconds = 1)"),
                      gaveUp.reason)
        XCTAssertEqual(gaveUp.replayNote, "it gave up waiting for a lock: nothing ran to replay")
        let j = try json(Verify.CheckJSON(gaveUp))
        XCTAssertEqual(j["state"] as? String, "wait_timed_out")
        XCTAssertEqual(j["exit_kind"] as? String, "wait_timeout")
        XCTAssertEqual(Verify.failurePrompt([gaveUp], timeoutSeconds: 30), "")

        // Not waiting: the run's own timeout.
        let slow = try XCTUnwrap(runChecks([Verify.Command(name: "slow", command: "sleep 30")], timeout: 1).first)
        XCTAssertEqual(slow.state, .timedOut)
        XCTAssertEqual(slow.reason, "timed out after 1 s")
        XCTAssertEqual(try json(Verify.CheckJSON(slow))["exit_kind"] as? String, "timeout")
    }

    // MARK: - Flaky-test replay

    func testAFailureWhoseReplayPassesIsSuspectedIntermittent() throws {
        let fail = "echo 'FAIL!  : Suite::flaky() Compared values are not the same'; exit 1"
        let flaky = try XCTUnwrap(runChecks([Verify.Command(
            name: "unit", command: fail, tests: "qtest",
            replay: "test \"$CORTLAND_REPLAY_TEST\" = Suite::flaky && echo replayed"
        )]).first)
        XCTAssertEqual(flaky.state, .failed, "it still failed")
        XCTAssertEqual(flaky.tests, ["Suite::flaky"])
        XCTAssertEqual(flaky.replayTest, "Suite::flaky")
        XCTAssertEqual(flaky.replayState, .passed)
        XCTAssertTrue(flaky.replayTail.contains("replayed"))
        XCTAssertTrue(Verify.intermittent(flaky))
        XCTAssertFalse(Verify.repairable(flaky))
        XCTAssertEqual(Verify.failurePrompt([flaky], timeoutSeconds: 30), "", "not sent to the agent")
        let j = try json(Verify.CheckJSON(flaky))
        XCTAssertEqual(j["intermittent"] as? Bool, true)
        XCTAssertEqual(j["tests"] as? [String], ["Suite::flaky"])
        let replay = try XCTUnwrap(j["replay"] as? [String: Any])
        XCTAssertEqual(replay["test"] as? String, "Suite::flaky")
        XCTAssertEqual(replay["state"] as? String, "passed")
        XCTAssertEqual(replay["exit_code"] as? Int, 0)
        XCTAssertNotNil(replay["duration_ms"])
        XCTAssertNotNil(replay["output_tail"])

        // Failing again alone: a real failure.
        let real = try XCTUnwrap(runChecks([Verify.Command(name: "unit", command: fail, tests: "qtest", replay: "exit 1")]).first)
        XCTAssertEqual(real.replayState, .failed)
        XCTAssertFalse(Verify.intermittent(real))
        XCTAssertTrue(Verify.repairable(real))
        XCTAssertNil(try json(Verify.CheckJSON(real))["intermittent"])
        XCTAssertFalse(Verify.failurePrompt([real], timeoutSeconds: 30).isEmpty)

        // What can't be replayed says why.
        let two = try XCTUnwrap(runChecks([Verify.Command(
            name: "unit", command: "echo 'FAIL!  : A::x()'; echo 'FAIL!  : A::y()'; exit 1", tests: "qtest", replay: "true"
        )]).first)
        XCTAssertEqual(two.tests, ["A::x", "A::y"])
        XCTAssertEqual(two.replayNote, "2 tests failed: a replay is for one suspected intermittent test")
        XCTAssertEqual(try json(Verify.CheckJSON(two))["replay_unavailable"] as? String, two.replayNote)
        let noFormat = try XCTUnwrap(runChecks([Verify.Command(name: "unit", command: fail, replay: "true")]).first)
        XCTAssertEqual(noFormat.replayNote, "its failing tests can't be read: its entry in the checks sets no `tests` format")
        let noReplay = try XCTUnwrap(runChecks([Verify.Command(name: "unit", command: fail, tests: "qtest")]).first)
        XCTAssertEqual(noReplay.replayNote, "its entry in the checks sets no `replay` command")
        // A name that isn't a plain identifier is never read.
        XCTAssertEqual(Verify.failingTests("FAIL!  : A::b$(rm)()\n", format: "qtest"), [])
        XCTAssertFalse(Verify.safeTestId("A::b;c"))
    }

    // MARK: - Provenance

    func testFingerprintsAndRedaction() throws {
        let a = Verify.environmentFingerprint(["PATH": "/bin", "LANG": "C", "SECRET_TOKEN": "abcdef", "HOME": "/x"])
        XCTAssertEqual(a.keys, ["PATH", "LANG"])
        XCTAssertEqual(a.fingerprint, Verify.environmentFingerprint(["PATH": "/bin", "LANG": "C", "HOME": "/y"]).fingerprint)
        XCTAssertNotEqual(a.fingerprint, Verify.environmentFingerprint(["PATH": "/usr/bin", "LANG": "C"]).fingerprint)
        let one = [Verify.Command(name: "t", command: "make")]
        let config = Verify.configFingerprint(one, timeoutSeconds: 600, lockWaitSeconds: 1800)
        XCTAssertNotEqual(config, Verify.configFingerprint(one, timeoutSeconds: 601, lockWaitSeconds: 1800))
        XCTAssertNotEqual(config, Verify.configFingerprint(one, timeoutSeconds: 600, lockWaitSeconds: 60))
        XCTAssertNotEqual(config, Verify.configFingerprint([Verify.Command(name: "t", command: "make", tests: "qtest")],
                                                           timeoutSeconds: 600, lockWaitSeconds: 1800))
        XCTAssertEqual(Verify.redact("token sk-123456 password=hunter22 Authorization: Bearer xyz",
                                     environment: ["API_TOKEN": "sk-123456"]),
                       "token [redacted] password=[redacted] Authorization: Bearer [redacted]")

        // The JSON: fields after the run only once known.
        var e = Verify.Evidence.starting(one, timeoutSeconds: 600, lockWaitSeconds: 1800, environment: ["PATH": "/bin"])
        e.revision = "r1"
        e.tree = "t1"
        XCTAssertEqual(Set(try json(e).keys), ["revision", "tree", "config", "environment", "environment_keys", "started_ms"])
        e.ended(tree: "t1", revision: "r1")
        XCTAssertFalse(e.inputsChanged)
        XCTAssertEqual(Set(try json(e).keys), ["revision", "tree", "config", "environment", "environment_keys", "started_ms",
                                               "revision_after", "tree_after"])
        e.ended(tree: "t2", revision: "r1")
        XCTAssertTrue(e.inputsChanged)
        XCTAssertEqual(try json(e)["inputs_changed"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(Verify.Evidence.self, from: JSONEncoder().encode(e)), e)

        // A run whose files changed is never kept as a pass.
        let passed = [Verify.CheckResult(name: "t", command: "make", state: .passed)]
        XCTAssertNil(Verify.PassedRun(tree: "t1", commands: one, checks: passed, evidence: e))
        // A pass answers only for the same commit, commands and environment.
        e.ended(tree: "t1", revision: "r1")
        let kept = try XCTUnwrap(Verify.PassedRun(tree: "t1", commands: one, checks: passed, evidence: e))
        XCTAssertTrue(kept.covers(commands: one, tree: "t1", evidence: e))
        var other = e
        other.revision = "r2"
        XCTAssertFalse(kept.covers(commands: one, tree: "t1", evidence: other))
        other = e
        other.environment = "else"
        XCTAssertFalse(kept.covers(commands: one, tree: "t1", evidence: other))
    }

    func testEachRunRecordsItsCommitTreeAndFingerprints() throws {
        let repo = try makeRepo("provenance")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.named(name: "t", run: "true")])
        let s = try XCTUnwrap(finished(rig.verify(repo)))
        XCTAssertEqual(s.evidence.revision, try git(["rev-parse", "HEAD"], in: repo))
        XCTAssertEqual(s.evidence.revisionAfter, s.evidence.revision)
        XCTAssertFalse(s.evidence.tree.isEmpty)
        XCTAssertEqual(s.evidence.treeAfter, s.evidence.tree)
        XCTAssertFalse(s.evidence.inputsChanged)
        XCTAssertEqual(s.evidence.config, Verify.configFingerprint([Verify.Command(name: "t", command: "true")],
                                                                   timeoutSeconds: s.timeoutSeconds,
                                                                   lockWaitSeconds: s.lockWaitSeconds))
        XCTAssertTrue(s.evidence.environmentKeys.contains("NO_COLOR"))
        XCTAssertTrue(s.evidence.environmentKeys.contains("CORTLAND_VERIFY"))
        let response = try json(AutomationCoordinator.verifyResponse(.finished(s)))
        let evidence = try XCTUnwrap((response["result"] as? [String: Any])?["evidence"] as? [String: Any])
        XCTAssertEqual(evidence["revision"] as? String, s.evidence.revision)

        // A new commit with the same files: the pass doesn't answer for it.
        try git(["commit", "-q", "--allow-empty", "-m", "empty"], in: repo)
        let again = try XCTUnwrap(finished(rig.verify(repo)))
        XCTAssertFalse(again.reused)
        XCTAssertEqual(again.evidence.tree, s.evidence.tree)
        XCTAssertNotEqual(again.evidence.revision, s.evidence.revision)
    }

    func testARunWhoseTreeChangedMidRunIsNeverAPass() throws {
        let repo = try makeRepo("mutates")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        // Writes into the checkout the first time only.
        rig.global = VerifyConfig(commands: [.named(name: "t", run: "test -f made.txt || echo x > made.txt")])
        let s = try XCTUnwrap(finished(rig.verify(repo)))
        XCTAssertEqual(s.checks.map(\.state), [.passed])
        XCTAssertTrue(s.evidence.inputsChanged)
        XCTAssertNotEqual(s.evidence.treeAfter, s.evidence.tree)
        XCTAssertFalse(s.evidence.treeAfter.isEmpty)
        XCTAssertTrue(s.stale)
        XCTAssertEqual(rig.model.state(for: repo.path).note,
                       "The files changed while the checks ran, so their results are stale and don't count as a pass. Run them again.")
        XCTAssertNil(rig.model.paneChecks[rig.pane], "no pass is recorded for the pane")
        XCTAssertEqual(try json(s.evidence)["inputs_changed"] as? Bool, true)

        // Nothing kept to reuse: it runs again, on files that now stay put, and passes.
        let again = try XCTUnwrap(finished(rig.verify(repo)))
        XCTAssertFalse(again.reused)
        XCTAssertFalse(again.evidence.inputsChanged)
        XCTAssertFalse(again.stale)
        XCTAssertEqual(rig.model.paneChecks[rig.pane]?.state, .passed)
        XCTAssertEqual(rig.model.state(for: repo.path).note, "")
        XCTAssertEqual(finished(rig.verify(repo))?.reused, true)
    }

    // MARK: - The heavy-check permit

    func testTheGateAllowsOneHeavyRunPerRepositoryAtATime() {
        var gate = CheckGate(limit: 1, maxWaitMs: 10_000)
        let a = gate.enter(repo: "/r", worktree: "/r/a", label: "A", joinRunning: true, nowMs: 0)
        XCTAssertTrue(a.granted)
        XCTAssertFalse(a.joined)
        let b = gate.enter(repo: "/r", worktree: "/r/b", label: "B", joinRunning: true, nowMs: 1000)
        XCTAssertFalse(b.granted)
        XCTAssertEqual(gate.position(b.ticket), 1)
        XCTAssertEqual(gate.reason(b.ticket, nowMs: 3000),
                       "waiting for heavy checks: 1 of 1 at once in r running (A); 1 of 1 in line, 2s so far, gives up after 10s")
        // Another repository doesn't wait for it.
        XCTAssertTrue(gate.enter(repo: "/s", worktree: "/s", label: "S", joinRunning: true, nowMs: 1000).granted)
        // Asked again in A's worktree: joins its run, or waits for one of its own.
        let joined = gate.enter(repo: "/r", worktree: "/r/a", label: "A", joinRunning: true, nowMs: 1500)
        XCTAssertEqual(joined.ticket, a.ticket)
        XCTAssertTrue(joined.granted)
        XCTAssertTrue(joined.joined)
        let again = gate.enter(repo: "/r", worktree: "/r/a", label: "A", joinRunning: false, nowMs: 1500)
        XCTAssertFalse(again.granted)
        XCTAssertEqual(gate.position(again.ticket), 2)
        XCTAssertEqual(gate.nextDeadline, 11_000)
        // A ends: B, first in line.
        XCTAssertEqual(gate.leave(a.ticket, nowMs: 4000), [b.ticket])
        XCTAssertEqual(gate.stats(repo: "/r").active, 1)
        XCTAssertEqual(gate.stats(repo: "/r").peak, 1)
        XCTAssertEqual(gate.leave(b.ticket, nowMs: 5000), [again.ticket])

        // Two at once, but never two in one worktree.
        var two = CheckGate(limit: 2, maxWaitMs: 0)
        let x = two.enter(repo: "/r", worktree: "/r/a", label: "x", joinRunning: false, nowMs: 0)
        let y = two.enter(repo: "/r", worktree: "/r/a", label: "y", joinRunning: false, nowMs: 0)
        let z = two.enter(repo: "/r", worktree: "/r/b", label: "z", joinRunning: false, nowMs: 0)
        XCTAssertTrue(x.granted)
        XCTAssertFalse(y.granted, "its worktree's earlier ticket still runs")
        XCTAssertTrue(z.granted, "a later one in another worktree goes past it")
        XCTAssertNil(two.nextDeadline, "check_wait off: nothing gives up")
        XCTAssertEqual(two.leave(x.ticket, nowMs: 1), [y.ticket])

        // check_wait: a waiting ticket gives up.
        var expired: [Int] = []
        XCTAssertEqual(gate.expire(nowMs: 9000, expired: &expired), [])
        XCTAssertEqual(expired, [])
        let w = gate.enter(repo: "/r", worktree: "/r/c", label: "C", joinRunning: true, nowMs: 9000)
        XCTAssertFalse(w.granted)
        _ = gate.expire(nowMs: 19_000, expired: &expired)
        XCTAssertEqual(expired, [w.ticket])
        XCTAssertNil(gate.ticket(w.ticket))
        XCTAssertEqual(gate.stats(repo: "/r").expired, 1)
    }

    func testWorktreesOfOneRepositoryShareItsIdentity() throws {
        let repo = try makeRepo("identity")
        let tree = temp.appendingPathComponent("identity-wt")
        try git(["worktree", "add", "-q", "--detach", tree.path], in: repo)
        let sub = repo.appendingPathComponent("deep/er")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        XCTAssertEqual(CheckGate.checkoutOf(sub.path), repo.path)
        XCTAssertEqual(CheckGate.repositoryIdentity(tree.path), CheckGate.repositoryIdentity(repo.path))
        XCTAssertNotEqual(CheckGate.repositoryIdentity(tree.path),
                          CheckGate.repositoryIdentity(try makeRepo("other").path))
    }

    // MARK: - Comparison with the base

    private func check(_ name: String, _ state: String, tests: [String]? = nil, exitKind: String? = nil,
                       intermittent: Bool = false, reason: String? = nil) -> Verify.CheckJSON {
        var c = Verify.CheckJSON(name: name, command: name, state: state, exitCode: state == "passed" ? 0 : 1,
                                 durationMs: 1, outputTail: "")
        c.tests = tests
        c.exitKind = exitKind ?? (state == "failed" ? "exit" : nil)
        c.reason = reason
        if intermittent {
            c.intermittent = true
            c.replay = .init(test: tests?.first ?? "", state: "passed", exitCode: 0, durationMs: 1, outputTail: "")
        }
        return c
    }

    private func baseResult(_ checks: [Verify.CheckJSON]) -> Verify.BaselineResult {
        var r = Verify.BaselineResult()
        r.checks = checks
        return r
    }

    func testCompareClassesEachFailure() throws {
        let sha = String(repeating: "a", count: 40)
        let item = [
            check("build", "passed"),
            check("unit", "failed", tests: ["A::x", "A::y"]),
            check("flaky", "failed", tests: ["B::z"], intermittent: true),
            check("lint", "failed"),
            check("slow", "timed_out"),
            check("locked", "wait_timed_out", reason: "gave up after waiting 1 s for db"),
            check("gone", "failed"),
        ]
        XCTAssertEqual(BaseComparison.baselineThrough(item), 7)
        XCTAssertEqual(BaseComparison.baselineThrough([check("a", "failed"), check("b", "passed")]), 1)
        XCTAssertEqual(BaseComparison.baselineThrough([check("a", "passed"), check("f", "failed", intermittent: true)]), 0)

        let base = baseResult([
            check("build", "passed"),
            check("unit", "failed", tests: ["A::x"], exitKind: "exit"),
            check("flaky", "passed"),
            check("lint", "passed"),
            check("slow", "cancelled"),
            check("locked", "passed"),
        ])
        let c = BaseComparison.compare(itemChecks: item, base: base, baseCommit: sha)
        XCTAssertEqual(c.state, "compared")
        XCTAssertEqual(c.base, base)
        let verdicts = c.failures.map { "\($0.label)=\($0.kind)" }
        XCTAssertEqual(verdicts, [
            "unit: A::x=baseline", "unit: A::y=regression", "flaky: B::z=intermittent", "lint=regression",
            "slow=unknown", "locked=environment", "gone=unknown",
        ])
        XCTAssertEqual(c.failures[0].why, "A::x fails on the base aaaaaaaaaaaa too")
        XCTAssertEqual(c.failures[1].why, "A::y passes on the base aaaaaaaaaaaa (its check fails there in other tests only)")
        XCTAssertEqual(c.failures[3].why, "lint passes on the base aaaaaaaaaaaa")
        XCTAssertEqual(c.failures[4].why, "slow didn't finish on the base aaaaaaaaaaaa (cancelled)")
        XCTAssertEqual(c.failures[5].why, "gave up after waiting 1 s for db")
        XCTAssertEqual(c.failures[6].why, "the base didn't run gone")
        XCTAssertTrue(c.hasRegression)
        XCTAssertEqual(c.labels("baseline"), ["unit: A::x"])
        let j = try json(c.failures[0])
        XCTAssertEqual(j["class"] as? String, "baseline")
        XCTAssertEqual(j["test"] as? String, "A::x")
        XCTAssertNil(try json(c.failures[3])["test"], "a whole check names no test")

        // Nothing compared: every failure the base could explain is unknown, with why.
        let none = BaseComparison.compare(itemChecks: item, base: base, baseCommit: sha, unknownWhy: "no base")
        XCTAssertEqual(none.state, "unknown")
        XCTAssertNil(none.base)
        XCTAssertEqual(none.failures.filter { $0.kind == "unknown" }.map(\.why), Array(repeating: "no base", count: 5))
        XCTAssertEqual(none.labels("intermittent"), ["flaky: B::z"])
        XCTAssertEqual(none.labels("environment"), ["locked"])
    }

    func testABaseRunCountsOnlyWhenItsInputsMatchTheItems() {
        let sha = String(repeating: "b", count: 40)
        var item = Verify.Evidence()
        item.config = "cfg"
        item.environment = "env"
        var good = Verify.BaselineResult()
        good.checks = [check("t", "passed")]
        good.evidence.revision = sha
        good.evidence.clean = true
        good.evidence.config = "cfg"
        good.evidence.environment = "env"
        func why(_ change: (inout Verify.BaselineResult) -> Void, through: Int = 1) -> String {
            var r = good
            change(&r)
            return BaseComparison.baselineIncomparable(itemEvidence: item, outcome: .ran(r), baseCommit: sha, through: through)
        }
        XCTAssertEqual(why { _ in }, "")
        XCTAssertEqual(BaseComparison.baselineIncomparable(itemEvidence: item, outcome: .failed("no window"), baseCommit: sha,
                                                           through: 1),
                       "the base's checks couldn't run: no window")
        XCTAssertEqual(why { $0.evidence.revision = "c" + sha.dropFirst() },
                       "the base's checks ran on cbbbbbbbbbbb, not the pinned base bbbbbbbbbbbb")
        XCTAssertEqual(why { $0.evidence.clean = false }, "the base's checkout had changes before its checks ran")
        XCTAssertEqual(why { $0.evidence.inputsChanged = true }, "the base's files changed while its checks ran")
        XCTAssertEqual(why { $0.evidence.config = "other" }, "the base ran other checks than the item's (their commands or limits differ)")
        XCTAssertEqual(why { $0.evidence.environment = "other" }, "the base's checks ran in another environment than the item's")
        XCTAssertEqual(why({ _ in }, through: 2), "the base's checks stopped before the ones that failed here")

        XCTAssertEqual(BaseComparison.baselineRefusal(baseCommit: "", uncommitted: [], evidence: item),
                       "no base commit was pinned when its branch was made, and the base branch as it is now isn't one")
        XCTAssertEqual(BaseComparison.baselineRefusal(baseCommit: sha, uncommitted: ["a", "b", "c", "d"], evidence: item),
                       "its checks ran with uncommitted changes (a, b, c and 1 more), so they weren't for a commit")
        XCTAssertEqual(BaseComparison.baselineRefusal(baseCommit: sha, uncommitted: [], evidence: Verify.Evidence()),
                       "what its checks ran isn't known (no fingerprint of their commands)")
        XCTAssertEqual(BaseComparison.baselineRefusal(baseCommit: sha, uncommitted: [], evidence: item), "")
    }

    /// The item's checks as run in its checkout, then the whole comparison:
    /// the base's checks in a throwaway worktree of the base commit.
    private func compareWithBase(_ repo: URL, base: String, rig: Rig) throws -> BaseComparison {
        let item = try XCTUnwrap(finished(rig.verify(repo)))
        XCTAssertEqual(item.failed, 1)
        var result: BaseComparison?
        let runs = temp.appendingPathComponent("runs")
        BaseComparison.run(
            itemChecks: item.checks.map(Verify.CheckJSON.init), itemEvidence: item.evidence, baseCommit: base,
            repository: repo.path, runsDir: runs.path,
            git: { dir, args, next in Verify.syncGit(dir)(args, [:], next) },
            runBaseline: { dir, through, done in
                rig.model.runBaseline(root: repo.path, dir: dir, through: through, done: done)
            }
        ) { result = $0 }
        spin("the base's checks") { result != nil }
        // The throwaway worktree is gone.
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? [], [])
        XCTAssertEqual(try git(["worktree", "list", "--porcelain"], in: repo).components(separatedBy: "worktree ").count, 2)
        return try XCTUnwrap(result)
    }

    func testAFailureTheBaseDoesNotHaveIsARegression() throws {
        let repo = try makeRepo("regression")
        try write("#!/bin/sh\ngrep -q good state.txt || { echo broken; exit 1; }\n", "check.sh", in: repo, executable: true)
        try write("good\n", "state.txt", in: repo)
        let base = try commit(repo, "base passes")
        try write("bad\n", "state.txt", in: repo)
        _ = try commit(repo, "item breaks it")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.named(name: "check", run: "./check.sh")])
        let c = try compareWithBase(repo, base: base, rig: rig)
        XCTAssertEqual(c.state, "compared", c.why)
        XCTAssertEqual(c.failures, [FailureVerdict(check: "check", test: "", kind: "regression",
                                                   why: "check passes on the base \(base.prefix(12))")])
        let b = try XCTUnwrap(c.base)
        XCTAssertEqual(b.passed, 1)
        XCTAssertEqual(b.evidence.revision, base)
        XCTAssertEqual(b.evidence.revisionAfter, base)
        XCTAssertEqual(b.evidence.clean, true)
        XCTAssertEqual(b.evidence.cleanAfter, true)
        XCTAssertNil(b.checks.first?.replay, "nothing is replayed on the base")
        let j = try json(b)
        XCTAssertEqual(j["status"] as? String, "done")
        XCTAssertEqual(Set((j["evidence"] as? [String: Any])?.keys.map { $0 } ?? []), [
            "revision", "tree", "config", "environment", "environment_keys", "started_ms", "revision_after", "clean",
            "clean_after", "sandboxed",
        ])
    }

    func testAFailureTheBaseHasTooIsBaseline() throws {
        let repo = try makeRepo("baseline")
        try write("#!/bin/sh\necho broken; exit 1\n", "check.sh", in: repo, executable: true)
        let base = try commit(repo, "base fails already")
        try write("more\n", "other.txt", in: repo)
        _ = try commit(repo, "item")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.named(name: "check", run: "./check.sh")])
        let c = try compareWithBase(repo, base: base, rig: rig)
        XCTAssertEqual(c.state, "compared", c.why)
        XCTAssertEqual(c.failures.map(\.kind), ["baseline"])
        XCTAssertFalse(c.hasRegression)
    }

    func testABaseRunThatCannotRunLeavesFailuresUnknown() throws {
        let repo = try makeRepo("unknown")
        try write("#!/bin/sh\nexit 1\n", "check.sh", in: repo, executable: true)
        let base = try commit(repo, "base")
        let rig = Rig(trustPath: temp.appendingPathComponent("trust.json").path, repo: repo)
        rig.global = VerifyConfig(commands: [.named(name: "check", run: "./check.sh")])
        let item = try XCTUnwrap(finished(rig.verify(repo)))
        var result: BaseComparison?
        BaseComparison.run(
            itemChecks: item.checks.map(Verify.CheckJSON.init), itemEvidence: item.evidence, baseCommit: base,
            repository: repo.path, runsDir: temp.appendingPathComponent("runs").path,
            git: { dir, args, next in Verify.syncGit(dir)(args, [:], next) },
            runBaseline: { _, _, done in done(.failed("No window attached")) }
        ) { result = $0 }
        spin("the comparison") { result != nil }
        XCTAssertEqual(result?.state, "unknown")
        XCTAssertEqual(result?.failures.map(\.kind), ["unknown"])
        XCTAssertEqual(result?.why, "the base's checks couldn't run: No window attached")

        // runBaseline refuses a folder that isn't a worktree.
        var outcome: Verify.BaselineOutcome?
        rig.model.runBaseline(root: repo.path, dir: temp.path, through: 1) { outcome = $0 }
        spin("the refusal") { outcome != nil }
        guard case .failed(let why)? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(why, "the base's checkout \(temp.path) isn't a worktree")
    }
}
