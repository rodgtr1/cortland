import XCTest
import TOMLKit
@testable import CortlandCore
@testable import Cortland

/// The risky change alarm's ignore list (`RiskIgnoreStore`): its three scopes,
/// persistence and damaged files; the alarm (`RiskAlarm`) over real turns;
/// and `[alarm] enabled`.
final class RiskAlarmTests: XCTestCase {
    private var temps: [URL] = []

    override func tearDown() {
        for t in temps { try? FileManager.default.removeItem(at: t) }
        temps = []
        super.tearDown()
    }

    private func makeTemp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("risk-alarm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temps.append(url)
        return url.resolvingSymlinksInPath()
    }

    private func change(_ path: String, _ lines: [String], _ status: RiskChange.Status = .modified, start: Int = 10) -> RiskChange {
        RiskScanTests.change(path, lines, status, start: start)
    }

    private func fakeKey(_ prefix: String, _ length: Int, _ fill: Character = "a") -> String {
        RiskScanTests.fakeKey(prefix, length, fill)
    }

    private func makeRepo() throws -> String {
        let repo = try makeTemp().path
        try RiskScanTests.git(["init", "-q", "-b", "main"], in: repo)
        try RiskScanTests.write("one\n", "a.txt", in: repo)
        try RiskScanTests.git(["add", "-A"], in: repo)
        try RiskScanTests.git(["commit", "-q", "-m", "base"], in: repo)
        return repo
    }

    // MARK: - Ignore scopes

    func testIgnoreScopes() throws {
        let store = RiskIgnoreStore(path: try makeTemp().path + "/cortland/risk-ignores.json")
        let one = fakeKey("sk_live_", 24, "a"), two = fakeKey("sk_live_", 24, "b")
        func at(_ path: String, _ key: String, _ start: Int = 10) -> RiskFinding {
            RiskScan.scan([change(path, ["+k = " + key], start: start)]).findings[0]
        }
        let a = at("src/a.ts", one), moved = at("src/a.ts", one, 80), changed = at("src/a.ts", two), b = at("src/b.ts", one)
        let ci = RiskScan.scan([change(".github/workflows/ci.yml", ["+x"])]).findings[0]
        let all = [a, moved, changed, b, ci]
        var error: String? = "stale"
        XCTAssertEqual(store.filter(repository: "/repo", all, error: &error), all)
        XCTAssertNil(error)

        // This warning: still when it moves, not for another key or file.
        let added = try store.add(repository: "/repo", finding: a, scope: .warning)
        XCTAssertEqual(store.filter(repository: "/repo", all), [changed, b, ci])
        XCTAssertEqual(store.filter(repository: "/repo/", all).count, 3)  // the same folder
        XCTAssertEqual(store.filter(repository: "/other", all), all)  // another project
        XCTAssertEqual(added.label, "possible Stripe key in a.ts:10")
        XCTAssertLessThan(abs(added.at.timeIntervalSinceNow), 60)
        // Again (as it moved): still one entry. Another store reads it.
        try store.add(repository: "/repo", finding: moved, scope: .warning)
        XCTAssertEqual(try RiskIgnoreStore(path: store.path).list(repository: "/repo").count, 1)
        // Undo.
        try store.remove(repository: "/repo", id: added.id)
        XCTAssertEqual(store.filter(repository: "/repo", all), all)
        XCTAssertEqual(try store.list(repository: "/repo").count, 0)
        try store.remove(repository: "/repo", id: added.id)  // already gone

        // This rule in this file.
        var file = try store.add(repository: "/repo", finding: a, scope: .file)
        XCTAssertEqual(store.filter(repository: "/repo", all), [b, ci])
        XCTAssertTrue(file.label.contains("possible Stripe key") && file.label.contains("src/a.ts"), file.label)
        try store.remove(repository: "/repo", id: file.id)

        // This rule in this project.
        let project = try store.add(repository: "/repo", finding: a, scope: .project)
        XCTAssertEqual(store.filter(repository: "/repo", all), [ci])
        XCTAssertTrue(project.label.contains("this project"), project.label)
        XCTAssertEqual(store.filter(repository: "/repo", [RiskScan.scan([change("deep/other.ts", ["+k = " + two])]).findings[0]]), [])

        // The three are apart: undoing one leaves the others.
        try store.add(repository: "/repo", finding: a, scope: .warning)
        file = try store.add(repository: "/repo", finding: a, scope: .file)
        XCTAssertEqual(try store.list(repository: "/repo").count, 3)
        XCTAssertEqual(Set(try store.list(repository: "/repo").map(\.scope)), Set(RiskScope.allCases))
        try store.remove(repository: "/repo", id: project.id)
        XCTAssertEqual(store.filter(repository: "/repo", all), [b, ci])
        try store.remove(repository: "/repo", id: file.id)
        XCTAssertEqual(store.filter(repository: "/repo", all), [changed, b, ci])

        // No key in the file; only its owner reads it.
        let bytes = try String(contentsOfFile: store.path, encoding: .utf8)
        XCTAssertTrue(bytes.contains("secret-stripe"))
        XCTAssertFalse(bytes.contains(String(one.suffix(10))) || bytes.contains("_live_"))
        let mode = (try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(mode & 0o077, 0)
        XCTAssertThrowsError(try store.add(repository: "", finding: a, scope: .warning))
    }

    /// The file is Cortland for Linux's: version 1, entries by repository,
    /// with only what each scope needs.
    func testIgnoreFileFormat() throws {
        let store = RiskIgnoreStore(path: try makeTemp().path + "/risk-ignores.json")
        let f = RiskScan.scan([change("src/a.ts", ["+k = " + fakeKey("sk_live_", 24)])]).findings[0]
        try store.add(repository: "/repo", finding: f, scope: .warning)
        try store.add(repository: "/repo", finding: f, scope: .file)
        try store.add(repository: "/repo", finding: f, scope: .project)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: store.path))) as? [String: Any])
        XCTAssertEqual(doc["version"] as? Int, 1)
        let entries = try XCTUnwrap((doc["repositories"] as? [String: Any])?["/repo"] as? [[String: Any]])
        XCTAssertEqual(entries.map { $0["scope"] as? String }, ["warning", "file", "project"])
        XCTAssertEqual(entries[0]["fingerprint"] as? String, f.fingerprint)
        XCTAssertEqual(entries[0]["path"] as? String, "src/a.ts")
        XCTAssertNil(entries[1]["fingerprint"])
        XCTAssertEqual(entries[1]["path"] as? String, "src/a.ts")
        XCTAssertNil(entries[2]["path"])
        XCTAssertNil(entries[2]["fingerprint"])
        for e in entries {
            XCTAssertEqual(e["rule"] as? String, "secret-stripe")
            XCTAssertEqual((e["id"] as? String)?.count, 16)
            XCTAssertTrue((e["at"] as? String)?.hasSuffix("Z") == true)
        }
        // A file Linux wrote is read the same.
        let linux = #"{"version": 1, "repositories": {"/repo": [{"id": "abc", "scope": "project", "rule": "ci-config", "label": "Any", "at": "2026-01-02T03:04:05Z"}]}}"#
        try linux.write(toFile: store.path, atomically: true, encoding: .utf8)
        let ci = RiskScan.scan([change(".gitlab-ci.yml", ["+x"])]).findings
        XCTAssertEqual(store.filter(repository: "/repo", ci), [])
        XCTAssertEqual(try store.all().first?.ignore.at, ISO8601DateFormatter().date(from: "2026-01-02T03:04:05Z"))
    }

    func testIgnoresAreSharedByWorktrees() throws {
        let repo = try makeRepo()
        let wt = try makeTemp().path + "/wt"
        try RiskScanTests.git(["worktree", "add", "-q", "-b", "feature", wt], in: repo)
        let store = RiskIgnoreStore(path: try makeTemp().path + "/risk-ignores.json")
        let found = RiskScan.scan([change(".gitlab-ci.yml", ["+x"])]).findings
        let added = try store.add(repository: Verify.mainRepository(wt), finding: found[0], scope: .warning)
        XCTAssertEqual(store.filter(repository: Verify.mainRepository(repo), found).count, 0)
        try store.remove(repository: Verify.mainRepository(repo), id: added.id)
        XCTAssertEqual(store.filter(repository: Verify.mainRepository(wt), found), found)
        // Nothing went in the project.
        XCTAssertEqual(try RiskScanTests.git(["status", "--porcelain"], in: repo), "")
    }

    func testDamagedIgnoreStore() throws {
        let damaged: [String] = [
            "",
            "{\"version\": 1, \"repositories\": {\"/repo\": [",
            "[1, 2]",
            "{\"version\": 2, \"repositories\": {}}",
            "{\"version\": 1, \"repositories\": {\"/repo\": true}}",
            "{\"version\": 1, \"repositories\": {\"/repo\": [{\"id\": \"x\", \"scope\": \"everything\", \"rule\": \"ci-config\"}]}}",
            // Good entries don't count either, in a file with a bad one.
            "{\"version\": 1, \"repositories\": {\"/repo\": [{\"id\": \"x\", \"scope\": \"project\", \"rule\": \"ci-config\"}], \"/other\": [3]}}",
        ]
        for bytes in damaged {
            let store = RiskIgnoreStore(path: try makeTemp().path + "/risk-ignores.json")
            try bytes.write(toFile: store.path, atomically: true, encoding: .utf8)
            let found = RiskScan.scan([change(".gitlab-ci.yml", ["+x"])]).findings
            var error: String?
            XCTAssertEqual(store.filter(repository: "/repo", found, error: &error), found, bytes)
            XCTAssertTrue(error?.contains(store.path) == true, error ?? "no error")
            XCTAssertThrowsError(try store.list(repository: "/repo"))
            // Left as it is.
            XCTAssertThrowsError(try store.add(repository: "/repo", finding: found[0], scope: .project)) { e in
                XCTAssertTrue(String(describing: e).contains(store.path))
            }
            XCTAssertThrowsError(try store.remove(repository: "/repo", id: "x"))
            XCTAssertEqual(try String(contentsOfFile: store.path, encoding: .utf8), bytes)
            // Deleting it starts over.
            try FileManager.default.removeItem(atPath: store.path)
            try store.add(repository: "/repo", finding: found[0], scope: .project)
            XCTAssertEqual(store.filter(repository: "/repo", found).count, 0)
        }
    }

    func testIgnoreStorePaths() throws {
        let found = RiskScan.scan([change(".gitlab-ci.yml", ["+x"])]).findings
        let state = try makeTemp().path
        // Can't be written: says why.
        FileManager.default.createFile(atPath: state + "/blocker", contents: Data())
        XCTAssertThrowsError(try RiskIgnoreStore(path: state + "/blocker/x/risk-ignores.json").add(repository: "/repo", finding: found[0], scope: .file)) { e in
            XCTAssertTrue(String(describing: e).contains("blocker"), String(describing: e))
        }
        // Beside the config, never in a project.
        XCTAssertEqual(RiskIgnoreStore().path, NSHomeDirectory() + "/.config/cortland/risk-ignores.json")
    }

    // MARK: - The alarm

    /// A pane's turns in a real repository: a snapshot at the start, the
    /// alarm told at the end.
    private struct Rig {
        let repo: String
        let alarm: RiskAlarm
        let key = "pane-1"

        /// Runs one turn that does `work`, and looks at older warnings again.
        func turn(_ work: () throws -> Void) throws {
            let service = TurnSnapshotService()
            let snapshot = try service.takeSnapshot(paneID: UUID(), repositoryRoot: repo)
            var baseline = RiskTurn.captureBaseline(root: repo)
            baseline.commit = snapshot.commit
            try work()
            let changes = try service.changesSinceSnapshot(commit: snapshot.commit, repositoryRoot: repo).map(\.riskChange)
            let scan = RiskTurn.scanTurn(root: repo, commit: snapshot.commit, head: snapshot.head ?? "", baseline: baseline, changes: changes)
            alarm.turnEnded(key: key, scan: scan)
            recheck(except: snapshot.commit)
        }

        func recheck(except: String = "") {
            var groups = alarm.rechecks(for: key, except: except)
            for i in groups.indices {
                groups[i].run(changesSince: { commit, root in
                    (try? TurnSnapshotService().changesSinceSnapshot(commit: commit, repositoryRoot: root))?.map(\.riskChange)
                })
            }
            alarm.apply(groups)
        }

        var messages: [String] { alarm.shown(key).map(\.finding.message) }
    }

    private func rig() throws -> Rig {
        Rig(repo: try makeRepo(), alarm: RiskAlarm(store: RiskIgnoreStore(path: try makeTemp().path + "/ignores.json")))
    }

    func testAlarmWarnsUntilUndone() throws {
        let r = try rig()
        var changed: [String] = []
        r.alarm.onChange = { changed.append($0) }
        // An ordinary turn shows nothing.
        try r.turn { try RiskScanTests.write("two\n", "a.txt", in: r.repo) }
        XCTAssertEqual(r.messages, [])
        XCTAssertEqual(changed, [])

        let key = fakeKey("sk_live_", 24)
        let repo = r.repo
        try r.turn { try RiskScanTests.write("a\nconst k = \"" + key + "\"\n", "src/pay.ts", in: repo) }
        XCTAssertEqual(r.messages, ["possible Stripe key in pay.ts:2"])
        XCTAssertEqual(r.alarm.shown(r.key).first?.finding.line, 2)
        XCTAssertEqual(r.alarm.shown(r.key).first?.repository, Verify.mainRepository(repo))
        XCTAssertTrue(r.alarm.fromLastTurn(r.key, r.alarm.shown(r.key)[0]))
        XCTAssertEqual(changed, [r.key])

        // The next turn leaves it; it's no longer from the last turn.
        try r.turn { try RiskScanTests.write("three\n", "a.txt", in: repo) }
        XCTAssertEqual(r.messages, ["possible Stripe key in pay.ts:2"])
        XCTAssertFalse(r.alarm.fromLastTurn(r.key, r.alarm.shown(r.key)[0]))
        // Moved down a line: it follows.
        try RiskScanTests.write("a\nb\nconst k = \"" + key + "\"\n", "src/pay.ts", in: repo)
        r.recheck()
        XCTAssertEqual(r.messages, ["possible Stripe key in pay.ts:3"])
        // Taken out before anything was committed: gone.
        try RiskScanTests.write("a\n", "src/pay.ts", in: repo)
        r.recheck()
        XCTAssertEqual(r.messages, [])

        // Off shows nothing, but keeps what's known.
        try r.turn { try RiskScanTests.write("on: push\n", ".gitlab-ci.yml", in: repo) }
        XCTAssertEqual(r.messages, ["CI file added: .gitlab-ci.yml"])
        r.alarm.setEnabled(false)
        XCTAssertEqual(r.messages, [])
        r.alarm.setEnabled(true)
        XCTAssertEqual(r.messages, ["CI file added: .gitlab-ci.yml"])
    }

    func testAlarmIgnoresAndUndoes() throws {
        let r = try rig()
        let key = fakeKey("AKIA", 16, "Z")
        let repo = r.repo
        try r.turn {
            try RiskScanTests.write(key + "\n" + fakeKey("AKIA", 16, "Q") + "\n", "a/one.txt", in: repo)
            try RiskScanTests.write(key, "b/two.txt", in: repo)
            try RiskScanTests.write("it.only('x', f)\n", "a.test.ts", in: repo)
        }
        XCTAssertEqual(r.messages.count, 4)
        // Most serious first, and weakened tests last.
        XCTAssertEqual(r.messages.first, "possible AWS key in one.txt:1")
        XCTAssertEqual(r.messages.last, "only some tests run in a.test.ts:1")
        XCTAssertTrue(r.alarm.shown(r.key).first!.countsAsNeedingYou)
        XCTAssertFalse(r.alarm.shown(r.key).last!.countsAsNeedingYou)

        func ignoreFirst(_ scope: RiskScope) throws {
            try r.alarm.ignore(key: r.key, fingerprint: r.alarm.shown(r.key)[0].finding.fingerprint, scope: scope)
        }
        try ignoreFirst(.warning)
        XCTAssertEqual(r.messages.count, 3)
        XCTAssertEqual(r.messages.first, "possible AWS key in one.txt:2")
        try ignoreFirst(.file)
        XCTAssertEqual(r.messages, ["possible AWS key in two.txt:1", "only some tests run in a.test.ts:1"])
        try ignoreFirst(.project)
        XCTAssertEqual(r.messages, ["only some tests run in a.test.ts:1"])
        XCTAssertFalse(r.alarm.shown(r.key).contains(where: \.countsAsNeedingYou))

        // Persisted: a new alarm over the same store hides them too.
        let again = RiskAlarm(store: RiskIgnoreStore(path: r.alarm.store.path))
        XCTAssertEqual(try again.store.list(repository: Verify.mainRepository(repo)).count, 3)

        // Listed newest first; removing one brings its warning back.
        let listed = r.alarm.ignores()
        XCTAssertNil(listed.error)
        XCTAssertEqual(listed.list.count, 3)
        XCTAssertTrue(listed.list.allSatisfy { $0.repository == Verify.mainRepository(repo) })
        let projectWide = try XCTUnwrap(listed.list.first { $0.ignore.scope == .project })
        try r.alarm.removeIgnore(repository: projectWide.repository, id: projectWide.ignore.id)
        XCTAssertEqual(r.alarm.ignores().list.count, 2)
        XCTAssertEqual(r.messages.count, 2)

        // A damaged store: everything warns, ignoring fails and says why.
        XCTAssertFalse(try String(contentsOfFile: r.alarm.store.path, encoding: .utf8).contains(key))
        try "{ broken".write(toFile: r.alarm.store.path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ignoreFirst(.warning)) { e in
            XCTAssertTrue(String(describing: e).contains("couldn't read"))
        }
        XCTAssertEqual(r.messages.count, 2)
        r.alarm.refilter()
        XCTAssertEqual(r.messages.count, 4)
        XCTAssertTrue(r.alarm.ignores().list.isEmpty)
        XCTAssertTrue(r.alarm.ignores().error?.contains("couldn't read") == true)
        // A warning that isn't there any more.
        XCTAssertThrowsError(try r.alarm.ignore(key: r.key, fingerprint: "gone", scope: .warning))
    }

    /// An agent can make its own work look pulled, which doesn't hide a key.
    func testAlarmFindsAKeyInAForgedPull() throws {
        let r = try rig()
        let repo = r.repo
        try r.turn {
            try RiskScanTests.write(self.fakeKey("ghp_", 36), "leak.txt", in: repo)
            try RiskScanTests.git(["add", "leak.txt"], in: repo)
            let tree = try RiskScanTests.git(["write-tree"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
            let commit = try RiskScanTests.git(["commit-tree", "-p", "HEAD", "-m", "x", tree], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
            try RiskScanTests.git(["fetch", "-q", ".", commit + ":refs/remotes/origin/forged"], in: repo)
            try RiskScanTests.git(["reset", "-q", "--hard", commit], in: repo)
        }
        XCTAssertEqual(r.messages, ["possible GitHub token in leak.txt:1"])
    }

    /// A fix's agent commits what it does, in a worktree on the PR's branch:
    /// that's looked at as anything else is.
    func testAlarmFindsWhatAFixCommitsInItsWorktree() throws {
        let main = try makeRepo()
        let tree = try makeTemp().path + "/fix"
        try RiskScanTests.git(["worktree", "add", "-q", "-b", "queue/q1", tree], in: main)
        let r = Rig(repo: tree, alarm: RiskAlarm(store: RiskIgnoreStore(path: try makeTemp().path + "/ignores.json")))
        try r.turn {
            try RiskScanTests.write("on: push\n", ".gitlab-ci.yml", in: tree)
            try RiskScanTests.git(["add", "-A"], in: tree)
            try RiskScanTests.git(["commit", "-q", "-m", "Fix CI"], in: tree)
        }
        XCTAssertEqual(r.messages, ["CI file added: .gitlab-ci.yml"])
    }

    /// What a real pull brought isn't the agent's: no warning for its CI file.
    func testAlarmSkipsWhatWasPulled() throws {
        let r = try rig()
        let repo = r.repo
        let upstream = try makeTemp().path + "/up"
        try RiskScanTests.git(["clone", "-q", repo, upstream], in: repo)
        try RiskScanTests.git(["remote", "add", "origin", upstream], in: repo)
        try RiskScanTests.git(["fetch", "-q", "origin"], in: repo)
        try RiskScanTests.write("on: push\n", ".gitlab-ci.yml", in: upstream)
        try RiskScanTests.git(["add", "-A"], in: upstream)
        try RiskScanTests.git(["commit", "-q", "-m", "ci"], in: upstream)
        try r.turn {
            try RiskScanTests.git(["pull", "-q", "--ff-only", "origin", "main"], in: repo)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/.gitlab-ci.yml"))
        XCTAssertEqual(r.messages, [])
    }

    func testAlarmWatchesHooksOutsideTheDiff() throws {
        let r = try rig()
        let repo = r.repo
        try r.turn { try RiskScanTests.write("echo hi", ".git/hooks/pre-commit", in: repo) }
        XCTAssertEqual(r.messages, ["git hook added: pre-commit"])
        XCTAssertEqual(r.alarm.shown(r.key).first?.finding.path, ".git/hooks/pre-commit")
        // Taken out again: gone.
        try FileManager.default.removeItem(atPath: repo + "/.git/hooks/pre-commit")
        r.recheck()
        XCTAssertEqual(r.messages, [])
    }

    // MARK: - The Agents inbox

    func testRiskMovesAFinishedAgentUp() {
        XCTAssertEqual(AgentInbox.withRisk(.done, counts: true), .failed)
        XCTAssertEqual(AgentInbox.withRisk(.quiet, counts: true), .failed)
        XCTAssertEqual(AgentInbox.withRisk(.done, counts: false), .done)
        // It doesn't outrank asking or an edit waiting, or move a working agent.
        XCTAssertEqual(AgentInbox.withRisk(.asking, counts: true), .asking)
        XCTAssertEqual(AgentInbox.withRisk(.approval, counts: true), .approval)
        XCTAssertEqual(AgentInbox.withRisk(.working, counts: true), .working)
    }

    @MainActor func testRiskSummaryForARow() throws {
        let r = try rig()
        let repo = r.repo
        try r.turn {
            try RiskScanTests.write("it.only('x', f)\n", "a.test.ts", in: repo)
            try RiskScanTests.write(self.fakeKey("AKIA", 16, "Z") + "\n", "one.txt", in: repo)
        }
        let summary = try XCTUnwrap(RiskCenter.summary(r.alarm.shown(r.key)))
        XCTAssertEqual(summary, RiskRowSummary(text: "possible AWS key in one.txt:1", more: 1, counts: true))
        XCTAssertEqual(summary.total, 2)
        XCTAssertNil(RiskCenter.summary([]))
        // Weakened tests alone don't need the person.
        try r.alarm.ignore(key: r.key, fingerprint: r.alarm.shown(r.key)[0].finding.fingerprint, scope: .warning)
        XCTAssertEqual(RiskCenter.summary(r.alarm.shown(r.key)),
                       RiskRowSummary(text: "only some tests run in a.test.ts:1", more: 0, counts: false))
    }

    @MainActor func testAgentRowCarriesItsRiskyChanges() {
        let tab = TabModel(createInitialPane: false)
        let pane = PaneModel()
        tab.addPane(pane)
        pane.agentState = .done
        let risk = RiskRowSummary(text: "possible Stripe key in pay.ts:14", more: 2, counts: true)
        var rows = AgentDashboardViewController.rows(tabs: [tab], held: [], files: TurnChangedFilesStore(), risks: [pane.id: risk])
        XCTAssertEqual(rows.first?.risk, risk)
        // Moved up, and its status still says done.
        XCTAssertEqual(rows.first?.bucket, .failed)
        XCTAssertEqual(rows.first?.statusBucket, .done)
        XCTAssertTrue(AgentDashboardViewController.statusText(rows[0]).hasPrefix("Done"))
        XCTAssertEqual(AgentDashboardViewController.riskText(risk), "⚠ possible Stripe key in pay.ts:14  ·  +2 more")
        // The warning line adds to the row's height.
        var plain = rows[0]
        plain.risk = nil
        XCTAssertGreaterThan(AgentDashboardViewController.rowHeight(rows[0]), AgentDashboardViewController.rowHeight(plain))
        // Weakened tests only: flagged, not moved.
        let weak = RiskRowSummary(text: "test skipped in a.test.ts:3", more: 0, counts: false)
        rows = AgentDashboardViewController.rows(tabs: [tab], held: [], files: TurnChangedFilesStore(), risks: [pane.id: weak])
        XCTAssertEqual(rows.first?.bucket, .done)
        XCTAssertNil(rows.first?.statusBucket)
        XCTAssertEqual(AgentDashboardViewController.riskText(weak), "⚠ test skipped in a.test.ts:3")
        // The badge counts a warning that needs the person.
        XCTAssertEqual(AgentInbox.needsYou(panes: [pane], held: []), 0)
        XCTAssertEqual(AgentInbox.needsYou(panes: [pane], held: [], risky: [pane.id]), 1)
    }

    /// Show change goes to the checkout's file: not .git's.
    @MainActor func testShowChangeIsOfferedForFilesInTheCheckout() throws {
        func warning(_ path: String, _ line: Int) -> RiskWarning {
            RiskWarning(finding: RiskFinding(rule: "git-hook", category: .gitHook, path: path, line: line, message: "m", fingerprint: "f"),
                        root: "/repo", repository: "/repo", commit: "c", head: "h", headMoves: 0)
        }
        XCTAssertTrue(RiskWarningsPanel.showsChange(warning(".husky/pre-commit", 0)))
        XCTAssertFalse(RiskWarningsPanel.showsChange(warning(".git/hooks/pre-commit", 0)))
        XCTAssertFalse(RiskWarningsPanel.showsChange(warning("/elsewhere/hooks/x", 0)))
        XCTAssertEqual(RiskWarningsPanel.location(warning("src/pay.ts", 14)), "src/pay.ts:14")
        XCTAssertEqual(RiskWarningsPanel.location(warning("src/pay.ts", 0)), "src/pay.ts")
    }

    // MARK: - [alarm] enabled

    @MainActor func testAlarmConfig() throws {
        XCTAssertTrue(Config().alarm?.enabled ?? false)
        XCTAssertTrue(AlarmConfig().enabled)
        func parse(_ toml: String) throws -> Config {
            var c = Config()
            c.alarm = nil
            let base = try TOMLEncoder().encode(c).description
            return try TOMLDecoder().decode(Config.self, from: TOMLTable(string: base + "\n" + toml))
        }
        XCTAssertFalse(try parse("[alarm]\nenabled = false").alarm?.enabled ?? true)
        XCTAssertTrue(try parse("[alarm]\nenabled = true").alarm?.enabled ?? false)
        // Missing section or key: on, as on Linux.
        XCTAssertTrue(try parse("").alarmEnabled)
        XCTAssertTrue(try parse("[alarm]").alarmEnabled)
        XCTAssertFalse(try parse("[alarm]\nenabled = false").alarmEnabled)
        // Written back as [alarm] enabled.
        var config = Config()
        config.alarm = AlarmConfig(enabled: false)
        let toml = try TOMLEncoder().encode(config).description
        XCTAssertTrue(toml.contains("[alarm]"), toml)
        XCTAssertTrue(toml.contains("enabled = false"), toml)
    }
}
