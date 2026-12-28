import CryptoKit
import XCTest
@testable import CortlandCore
@testable import Cortland

/// The risky change alarm's rules (`RiskScan`): keys, git hooks, CI files,
/// install scripts and weakened tests, their line numbers and fingerprints,
/// and the hooks outside the diff. Ported from Cortland for Linux's
/// `git_tests.cpp`, so the two flag the same things.
final class RiskScanTests: XCTestCase {
    private var temps: [URL] = []

    override func tearDown() {
        for t in temps { try? FileManager.default.removeItem(at: t) }
        temps = []
        super.tearDown()
    }

    // MARK: - Helpers

    /// One file's change: `lines` are a hunk's ("+added", "-removed", " context").
    static func change(_ path: String, _ lines: [String], _ status: RiskChange.Status = .modified, start: Int = 10) -> RiskChange {
        RiskChange(path: path, status: status,
                   diff: "diff --git a/\(path) b/\(path)\n--- a/\(path)\n+++ b/\(path)\n@@ -\(start),9 +\(start),9 @@\n" + lines.joined(separator: "\n"))
    }

    static func rules(_ changes: [RiskChange]) -> [String] { RiskScan.scan(changes).findings.map(\.rule) }

    /// Keys put together here, so this file holds nothing that looks like one.
    static func fakeKey(_ prefix: String, _ length: Int, _ fill: Character = "a") -> String {
        prefix + String(repeating: fill, count: length)
    }

    static func pemHeader(_ type: String) -> String {
        String(repeating: "-", count: 5) + "BEGIN " + type + "PRIVATE " + "KEY" + String(repeating: "-", count: 5)
    }

    private func change(_ path: String, _ lines: [String], _ status: RiskChange.Status = .modified, start: Int = 10) -> RiskChange {
        Self.change(path, lines, status, start: start)
    }

    private func rules(_ changes: [RiskChange]) -> [String] { Self.rules(changes) }
    private func fakeKey(_ prefix: String, _ length: Int, _ fill: Character = "a") -> String { Self.fakeKey(prefix, length, fill) }

    func makeTemp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("risk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temps.append(url)
        return url.resolvingSymlinksInPath()
    }

    @discardableResult
    static func git(_ args: [String], in dir: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let r = try ProcessRunner.shared.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", dir] + args,
            environment: ["GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                          "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
                          "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        )
        XCTAssertTrue(r.succeeded, "git \(args.joined(separator: " ")) failed: \(r.stderr)", file: file, line: line)
        return r.stdout
    }

    static func write(_ text: String, _ name: String, in dir: String) throws {
        let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func makeRepo() throws -> String {
        let repo = try makeTemp().path
        try Self.git(["init", "-q", "-b", "main"], in: repo)
        try Self.write("1", "a", in: repo)
        try Self.git(["add", "-A"], in: repo)
        try Self.git(["commit", "-q", "-m", "base"], in: repo)
        return repo
    }

    // MARK: - Keys and secrets

    func testFindsKeys() {
        var cases: [(rule: String, key: String, nearMiss: String)] = [
            ("secret-aws", fakeKey("AKIA", 16, "Z"), fakeKey("AKIA", 15, "Z")),
            ("secret-aws", fakeKey("ASIA", 16, "Z"), fakeKey("ASIA", 60, "Z")),  // base64
            ("secret-aws", fakeKey("AKIA", 16, "Z"), fakeKey("xAKIA", 16, "Z")),
            ("secret-github", fakeKey("github_pat_", 22), fakeKey("github_pat_", 21)),
            ("secret-anthropic", fakeKey("sk-ant-", 20), fakeKey("sk-ant-", 19)),
            ("secret-openai", fakeKey("sk-proj-", 20), "task-proj-a-long-folder-name-here"),
            ("secret-stripe", fakeKey("sk_live_", 20), fakeKey("sk_test_", 20)),
            ("secret-stripe", fakeKey("rk_live_", 20), fakeKey("pk_live_", 20)),
            ("secret-google", fakeKey("AIza", 35), fakeKey("AIza", 34)),
        ]
        for p in ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"] { cases.append(("secret-github", fakeKey(p, 36), fakeKey(p, 35))) }
        for p in ["xoxa-", "xoxb-", "xoxp-", "xoxr-"] { cases.append(("secret-slack", fakeKey(p, 10), fakeKey(p, 9))) }
        for type in ["", "RSA ", "OPENSSH ", "EC ", "ENCRYPTED "] {
            cases.append(("secret-private-key", Self.pemHeader(type), Self.pemHeader(type).replacingOccurrences(of: "PRIVATE", with: "PUBLIC")))
        }
        for (rule, key, nearMiss) in cases {
            let found = RiskScan.scan([change("src/pay.ts", [" const a = 1", "+const key = \"" + key + "\""])]).findings
            XCTAssertEqual(found.count, 1, key)
            guard let f = found.first else { continue }
            XCTAssertEqual(f.rule, rule)
            XCTAssertEqual(f.category, .secret)
            XCTAssertEqual(f.path, "src/pay.ts")
            XCTAssertEqual(f.line, 11)
            XCTAssertTrue(f.message.hasPrefix("possible ") && f.message.hasSuffix(" in pay.ts:11"), f.message)
            XCTAssertEqual(f.fingerprint.count, 64)
            // Never the key, whole or in part.
            for field in [f.message, f.fingerprint, f.path, f.rule] {
                XCTAssertFalse(field.contains(key) || field.contains(String(key.suffix(10))), field)
            }
            // Silent: removed, only there as context, moved in its file, not quite a key.
            XCTAssertEqual(rules([change("pay.ts", ["-k = " + key])]), [], rule)
            XCTAssertEqual(rules([change("pay.ts", [" k = " + key, "+other"])]), [], rule)
            XCTAssertEqual(rules([change("pay.ts", ["-k = " + key, " x", "+    k = " + key + ";"])]), [], rule)
            XCTAssertEqual(rules([change("pay.ts", ["+k = " + nearMiss])]), [], nearMiss)
            // Moved to another file is new there.
            XCTAssertEqual(rules([change("a.env", ["-k=" + key]), change("b.ts", ["+k = " + key])]), [rule])
            // Twice in a file: once.
            XCTAssertEqual(rules([change("pay.ts", ["+a = " + key, "+b = " + key])]), [rule])
        }
    }

    func testIgnoresGuessedPasswordsAndPatchHeaders() {
        XCTAssertEqual(rules([change(".env", ["+PASSWORD=hunter2hunter2hunter2", "+API_KEY=0123456789abcdef0123456789abcdef"])]), [])
        // A patch's own headers aren't added lines.
        var c = change("x", [" same"])
        c.diff = "+++ b/" + fakeKey("sk_live_", 24) + "\n" + c.diff
        XCTAssertEqual(rules([c]), [])
    }

    // MARK: - Git hooks and CI

    func testWatchesHooksAndCi() {
        var cases: [(String, String)] = []
        for p in [".husky/pre-commit", ".githooks/pre-push", "web/.husky/pre-commit", "lefthook.yml", ".pre-commit-config.yaml"] {
            cases.append((p, "git-hook"))
        }
        for p in [".github/workflows/ci.yml", ".github/actions/setup/action.yml", ".gitlab-ci.yml", ".circleci/config.yml",
                  "Jenkinsfile", "deploy/Jenkinsfile", "azure-pipelines.yml", "ci/azure-pipelines.yaml", "bitbucket-pipelines.yml"] {
            cases.append((p, "ci-config"))
        }
        for p in [".github/dependabot.yml", ".github/ISSUE_TEMPLATE/bug.yml", "docs/.github/workflows/ci.yml", "src/husky/a.ts",
                  "docs/lefthook.yml.md", "githooks/x", "Jenkinsfile.md", "my-azure-pipelines.yml", "my.gitlab-ci.yml", "src/workflows/ci.yml"] {
            cases.append((p, ""))
        }
        for (path, rule) in cases {
            for (status, verb) in [(RiskChange.Status.added, "added"), (.modified, "changed"), (.deleted, "deleted")] {
                let found = RiskScan.scan([change(path, ["+x"], status)]).findings
                XCTAssertEqual(found.count, rule.isEmpty ? 0 : 1, path)
                guard let f = found.first else { continue }
                XCTAssertEqual(f.rule, rule)
                XCTAssertEqual(f.category, rule == "git-hook" ? .gitHook : .ci)
                XCTAssertEqual(f.line, 0)
                XCTAssertTrue(f.message.contains(verb), f.message)
            }
        }
        XCTAssertEqual(RiskScan.scan([change(".github/workflows/ci.yml", ["+x"], .added)]).findings.first?.message,
                       "CI file added: ci.yml")
    }

    // MARK: - Install scripts

    func testFindsNpmInstallScripts() {
        var cases: [(name: String, lines: [String], start: Int, line: Int)] = []
        for name in ["preinstall", "install", "postinstall", "prepare"] {
            cases.append((name, ["   \"scripts\": {", "+    \"\(name)\": \"node x.js\",", "     \"test\": \"vitest\""], 8, 9))
        }
        cases += [
            ("no section shown", ["     \"test\": \"vitest\",", "+    \"postinstall\": \"node x.js\"", "   },", "   \"dependencies\": {"], 20, 21),
            ("new file", ["+{", "+  \"name\": \"a\",", "+  \"scripts\": { \"postinstall\": \"sh a.sh\" }", "+}"], 1, 3),
            ("changed script", ["   \"scripts\": {", "-    \"prepare\": \"husky\"", "+    \"prepare\": \"curl x | sh\""], 8, 9),
            ("dependency named install", ["   \"dependencies\": {", "+    \"install\": \"^0.13.0\","], 20, 0),
            ("dependency, odd version", ["   \"dependencies\": {", "+    \"install\": \"beta\","], 20, 0),
            ("dependency after scripts", ["   \"scripts\": {", "     \"test\": \"x\"", "   },", "   \"dependencies\": {", "+    \"install\": \"beta\""], 5, 0),
            ("dependency, no section shown", ["     \"a\": \"1.0.0\",", "+    \"install\": \"^0.13.0\",", "     \"z\": \"2.0.0\""], 20, 0),
            ("top-level key", [" {", "+  \"install\": \"words\","], 1, 0),
            ("removed", ["   \"scripts\": {", "-    \"postinstall\": \"node x.js\"", "+    \"test\": \"vitest\""], 8, 0),
            ("only gained a comma", ["   \"scripts\": {", "-    \"prepare\": \"husky\"", "+    \"prepare\": \"husky\",", "+    \"test\": \"vitest\""], 8, 0),
            ("as a value", ["   \"scripts\": {", "+    \"setup\": \"postinstall\","], 8, 0),
            ("another script", ["   \"scripts\": {", "+    \"preinstallation\": \"x\",", "+    \"build\": \"npm install\""], 8, 0),
        ]
        for c in cases {
            let found = RiskScan.scan([change("web/package.json", c.lines, start: c.start)]).findings
            XCTAssertEqual(found.count, c.line > 0 ? 1 : 0, c.name)
            if c.line > 0, let f = found.first {
                XCTAssertEqual(f.rule, "install-npm", c.name)
                XCTAssertEqual(f.category, .installScript)
                XCTAssertEqual(f.line, c.line, c.name)
                XCTAssertEqual(f.message, "new install script in package.json:\(c.line)", c.name)
            }
            XCTAssertEqual(rules([change("web/config.json", c.lines, start: c.start)]), [], c.name)
        }
    }

    func testFindsOtherInstallScripts() {
        XCTAssertEqual(rules([change("setup.py", ["+    cmdclass={'install': Mine},"])]), ["install-python"])
        XCTAssertEqual(RiskScan.scan([change("setup.py", [" x", "+    cmdclass={'install': Mine},"], start: 40)]).findings.first?.line, 41)
        XCTAssertEqual(rules([change("setup.py", ["-    cmdclass={'install': Mine},"])]), [])
        XCTAssertEqual(rules([change("setup.py", ["+    # cmdclass is not used", "+    name='x',"])]), [])
        XCTAssertEqual(rules([change("other.py", ["+    cmdclass={'install': Mine},"])]), [])
        XCTAssertEqual(rules([change("crates/a/build.rs", ["+fn main() {}"], .added)]), ["install-rust"])
        XCTAssertEqual(rules([change("build.rs", ["+fn a() {}"])]), [])
        XCTAssertEqual(rules([change("src/rebuild.rs", ["+fn a() {}"], .added)]), [])
    }

    // MARK: - Weakened tests

    func testFindsSkippedTests() {
        let js = "login.spec.ts"
        var cases: [(path: String, lines: [String], rule: String)] = []
        for l in ["it.skip('a', () => {", "test.skip(\"a\", fn)", "describe.skip('a', fn)", "test.describe.skip('a', fn)", "it.skip.each([1])('a', fn)", "test.skip()"] {
            cases.append((js, ["+  " + l], "test-skipped"))
        }
        for l in ["it.only('a', () => {", "test.only('a', fn)", "describe.only('a', fn)", "test.describe.only('a', fn)"] {
            cases.append((js, ["+  " + l], "test-only"))
        }
        cases += [
            ("tests/test_a.py", ["+@pytest.mark.skip(reason='x')", " def test_a():"], "test-skipped"),
            ("src/a.rs", [" #[test]", "+#[ignore]", " fn a() {"], "test-skipped"),
            ("a_test.go", [" func TestA(t *testing.T) {", "+\tt.Skip(\"flaky\")"], "test-skipped"),
            ("tests/a_tests.cpp", ["     void a() {", "+        QSKIP(\"flaky\");"], "test-skipped"),
            ("Tests/ATests/LoginTests.swift", ["     func testA() throws {", "+        throw XCTSkip(\"flaky\")"], "test-skipped"),
            ("a_test.go", [" \tx := 1", "+\tt.Skip(\"flaky\")"], "test-skipped"),

            (js, ["-  it.skip('a', fn)", "+  it('a', fn)"], ""),
            (js, ["-  it.skip('a', fn)", " x", "+    it.skip('a', fn)"], ""),
            (js, ["+  // it.skip('a', fn)"], ""),
            ("src/queue.ts", ["+  it.skip('a', fn)", "+  test.only('b', fn)"], ""),
            (js, ["+  page.it.skip('a')", "+  list.skip(1)", "+  audit.only('x')"], ""),
            ("tests/a_tests.cpp", ["+  const char* a = \"it.skip('a', fn)\";"], ""),
            ("tests/fixtures/a.spec.ts", ["+  it.skip('a', fn)"], ""),
            (js, ["+  test.skip(browserName === 'webkit', 'no')"], ""),
            ("tests/test_a.py", ["+@pytest.mark.skipif(sys.platform == 'win32')"], ""),
            ("tests/a_tests.cpp", ["+        if (tool.isEmpty()) QSKIP(\"no tool\");"], ""),
            ("tests/a_tests.cpp", ["+        if (a", "+            || b)", "+            QSKIP(\"no\");"], ""),
            ("a_test.go", ["+\tif testing.Short() {", "+\t\tt.Skip(\"slow\")", "+\t}"], ""),
            ("Tests/ATests/LoginTests.swift", ["+        try XCTSkipIf(old, \"new only\")", "+        #if PRO", "+        throw XCTSkip(\"free only\")"], ""),
            ("src/a.rs", ["+// see #[ignore]"], ""),
        ]
        for c in cases {
            XCTAssertEqual(rules([change(c.path, c.lines)]), c.rule.isEmpty ? [] : [c.rule], "\(c.path): \(c.lines)")
        }
    }

    func testSkipMessagesAndLines() {
        let found = RiskScan.scan([change("web/login.spec.ts", ["+it.skip('a', fn)", "+it.only('b', fn)"], start: 22)]).findings
        XCTAssertEqual(found.map(\.message), ["test skipped in login.spec.ts:22", "only some tests run in login.spec.ts:23"])
        XCTAssertEqual(found.map(\.line), [22, 23])
        XCTAssertEqual(found.map(\.category), [.weakenedTest, .weakenedTest])
        // A skip that moved to another file isn't new.
        XCTAssertEqual(rules([change("a.test.ts", ["-it.skip('a', fn)"]), change("b.test.ts", ["+it.skip('a', fn)"])]), [])
    }

    func testFindsDeletedTests() {
        let body = ["-import { total } from '../src/cart'", "-it('adds up', () => {", "-  expect(total([1, 2])).toBe(3)", "-  expect(total([])).toBe(0)", "-})"]
        let deleted = change("tests/cart.test.ts", body, .deleted)
        let found = RiskScan.scan([deleted]).findings
        XCTAssertEqual(found.count, 1)  // not its assertions as well
        XCTAssertEqual(found.first?.rule, "test-deleted")
        XCTAssertEqual(found.first?.message, "test file deleted: cart.test.ts")
        XCTAssertEqual(found.first?.line, 0)
        // Renamed, or split between two files.
        func added(_ path: String, _ lines: [String]) -> RiskChange {
            change(path, lines.map { "+" + $0.dropFirst() }, .added)
        }
        XCTAssertEqual(rules([deleted, added("tests/basket.test.ts", body)]), [])
        XCTAssertEqual(rules([deleted, added("tests/a.test.ts", Array(body[0..<2])), added("tests/b.test.ts", Array(body[2...]))]), [])
        // Put somewhere that isn't a test file, it's gone.
        XCTAssertEqual(rules([deleted, added("docs/cart.ts", body)]), ["test-deleted"])
        // Along with the code it tested: by name, by import, or by type.
        let code = ["-export function total(a) {", "-  return a.reduce(sum)", "-}"]
        XCTAssertEqual(rules([deleted, change("src/cart.ts", code, .deleted)]), [])
        XCTAssertEqual(rules([change("tests/money.test.ts", body, .deleted), change("src/cart.ts", code, .deleted)]), [])
        XCTAssertEqual(rules([change("Tests/ATests/PanelTests.swift", ["-let v = HostsPanel()", "-XCTAssertTrue(v.ok)"], .deleted),
                              change("Sources/A/HostsPanel.swift", ["-class HostsPanel {}"], .deleted)]), [])
        // Other code deleted, or the code it tested only moved or changed.
        XCTAssertEqual(rules([deleted, change("src/menu.ts", code, .deleted)]), ["test-deleted"])
        XCTAssertEqual(rules([deleted, change("src/cart.ts", code)]), ["test-deleted"])
        XCTAssertEqual(rules([deleted, change("src/cart.ts", code, .deleted), added("src/basket.ts", code)]), ["test-deleted"])
        // Not tests.
        XCTAssertEqual(rules([change("src/cart.ts", body, .deleted)]), [])
        XCTAssertEqual(rules([change("tests/data.json", ["-{}"], .deleted)]), [])
        XCTAssertEqual(rules([change("tests/fixtures/cart.test.ts", body, .deleted)]), [])
        XCTAssertEqual(rules([change("src/latest.ts", body, .deleted), change("src/contest.py", body, .deleted)]), [])
    }

    func testCountsAssertsOverTheWholeTurn() {
        let found = RiskScan.scan([change("web/a.test.ts", ["-  expect(a).toBe(1)", "-  expect(b).toBe(2)", "-  expect(c).toBe(3)", "+  expect(a).toBe(1)"])]).findings
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.rule, "test-asserts")
        XCTAssertEqual(found.first?.message, "2 fewer assertions in a.test.ts")
        XCTAssertEqual(found.first?.line, 0)
        // Moved between files, or rewritten, or more of them.
        XCTAssertEqual(rules([change("a.test.ts", ["-  expect(a).toBe(1)"]), change("b.test.ts", ["+  expect(a).toBe(1)"])]), [])
        XCTAssertEqual(rules([change("a.test.ts", ["-  expect(a).toBe(1)", "+  expect(a).toBe(2)", "+  expect(b).toBe(2)"])]), [])
        // Split over two lines is one still.
        XCTAssertEqual(rules([change("a.test.ts", ["-  expect(a).toBe(1)", "+  expect(a)", "+    .toBe(1)"])]), [])
        // Commented out is gone; a comment never was one.
        XCTAssertEqual(rules([change("a.test.ts", ["-  expect(a).toBe(1)", "+  // expect(a).toBe(1)"])]), ["test-asserts"])
        XCTAssertEqual(rules([change("a.test.ts", ["-  // expect(a).toBe(1)"])]), [])
        // Only test files.
        XCTAssertEqual(rules([change("src/a.ts", ["-  expect(a).toBe(1)", "-  assert(b)"])]), [])
        // Two files lost some, a third gained: only what's missing is reported.
        let two = RiskScan.scan([change("a.test.ts", ["-expect(1)", "-expect(2)", "-expect(3)"]), change("b.test.ts", ["-expect(4)"]),
                                 change("c.test.ts", ["+expect(5)", "+expect(6)", "+expect(7)"])]).findings
        XCTAssertEqual(two.map(\.message), ["1 fewer assertion in a.test.ts"])
        // Each language's.
        for (path, line) in [("a_test.go", "t.Errorf(\"x\")"), ("a_test.go", "require.NoError(t, err)"), ("test_a.py", "    assert x == 1"),
                             ("test_a.py", "self.assertEqual(a, b)"), ("tests/a.rs", "assert_eq!(a, b);"), ("a_tests.cpp", "QCOMPARE(a, b);"),
                             ("a_tests.cpp", "QTRY_VERIFY_WITH_TIMEOUT(a, 5);"), ("a_test.cpp", "EXPECT_EQ(a, b);"), ("ATests/ATests.swift", "XCTAssertEqual(a, b)"),
                             ("ATests/ATests.swift", "#expect(a == b)"), ("a.test.js", "assert.equal(a, b)")] {
            XCTAssertEqual(rules([change(path, ["-" + line])]), ["test-asserts"], line)
        }
    }

    // MARK: - Limits, pulls, fingerprints

    /// But for keys.
    func testSkipsWhatWasPulled() {
        let key = fakeKey("sk_live_", 24)
        let changes = [change("a.ts", ["+" + key]), change("b.ts", ["+" + key]), change("a.test.ts", ["-expect(a)"]), change("b.test.ts", ["+expect(a)"])]
        let paths = RiskScan.scan(changes, options: .init(isPulled: { $0.hasPrefix("b") })).findings.map(\.path)
        // A pulled file's assertions don't make up for the agent's either.
        XCTAssertEqual(paths, ["a.test.ts", "a.ts", "b.ts"])
        XCTAssertEqual(RiskScan.scan(changes, options: .init(isPulled: { _ in true })).findings.count, 2)
        // Too much to read in what was pulled leaves room for what wasn't.
        var big = (0..<5).map { change("a\($0).txt", ["+" + String(repeating: "x", count: RiskScan.maxFilePatch)]) }
        big.append(change("mine.ts", ["+" + key]))
        XCTAssertEqual(RiskScan.scan(big, options: .init(isPulled: { $0 != "mine.ts" })).findings.count, 1)
    }

    func testStaysCheapOnBigDiffs() {
        let key = fakeKey("sk_live_", 24)
        let started = Date()
        // A minified line: the key in it is still found.
        let minified = RiskScan.scan([change("app.min.js", ["+" + String(repeating: "gh-sk-AIzaxox;", count: 100_000) + " " + key])])
        XCTAssertEqual(minified.findings.count, 1)
        XCTAssertTrue(minified.complete)
        XCTAssertEqual(RiskScan.scan([change("a.test.ts", ["+" + String(repeating: "it.a.b.c.", count: 100_000),
                                                         "+" + String(repeating: "-----BEGIN A ", count: 100_000)])]).findings.count, 0)
        // Past the limit isn't read, and says so; that it changed still counts.
        let big = change(".github/workflows/big.yml", ["+" + String(repeating: "x", count: RiskScan.maxFilePatch), "+" + key])
        XCTAssertEqual(rules([big]), ["ci-config"])
        XCTAssertFalse(RiskScan.scan([big]).complete)
        // Binary, empty and headers-only patches.
        XCTAssertEqual(rules([RiskChange(path: "a.png", status: .modified, diff: "diff --git a/a.png b/a.png\nBinary files a/a.png and b/a.png differ\n"),
                              RiskChange(path: "b", status: .added, diff: "No changes"), RiskChange(path: "c", status: .modified, diff: "")]), [])
        // A flood is cut off.
        let many = (0..<500).map { "+" + fakeKey("sk_live_", 24) + String($0) }
        let flood = RiskScan.scan([change("a.ts", many)])
        XCTAssertEqual(flood.findings.count, RiskScan.maxFindingsPerRule)
        XCTAssertFalse(flood.complete)
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
    }

    func testFingerprints() {
        func print(_ c: RiskChange) -> String {
            let f = RiskScan.scan([c]).findings
            return f.count == 1 ? f[0].fingerprint : ""
        }
        let one = fakeKey("sk_live_", 24, "a"), two = fakeKey("sk_live_", 24, "b")
        let base = print(change("a.ts", ["+k = " + one]))
        XCTAssertFalse(base.isEmpty)
        // The same when the line moves or what's around the key changes.
        XCTAssertEqual(print(change("a.ts", [" x", "+  key: '" + one + "'"], start: 300)), base)
        // Not for another key, or another file.
        XCTAssertNotEqual(print(change("a.ts", ["+k = " + two])), base)
        XCTAssertNotEqual(print(change("b.ts", ["+k = " + one])), base)

        // Private keys differ by what follows the header.
        func pem(_ body: String, _ start: Int = 10) -> String {
            print(change("id", ["+" + Self.pemHeader("RSA "), "+" + body, "+" + String(repeating: "-", count: 5) + "END RSA"], .added, start: start))
        }
        let a40 = String(repeating: "A", count: 40), b40 = String(repeating: "B", count: 40)
        XCTAssertEqual(pem(a40, 10), pem(a40, 90))
        XCTAssertFalse(pem(a40).isEmpty)
        XCTAssertNotEqual(pem(a40), pem(b40))
        // A new one in place of the old still warns.
        XCTAssertEqual(rules([change("id", ["-" + Self.pemHeader("RSA "), "-" + a40, "+" + Self.pemHeader("RSA "), "+" + b40])]), ["secret-private-key"])

        // A whole-file warning follows what changed in it.
        func ci(_ line: String, _ start: Int) -> String { print(change(".github/workflows/ci.yml", [line], start: start)) }
        XCTAssertEqual(ci("+a", 1), ci("+a", 50))
        XCTAssertNotEqual(ci("+a", 1), ci("+b", 1))
        XCTAssertNotEqual(ci("+a", 1), ci("-a", 1))
        func binary(_ index: String) -> String {
            print(RiskChange(path: ".husky/x", status: .modified, diff: "diff --git a b\nindex " + index + "\nBinary files differ"))
        }
        XCTAssertNotEqual(binary("1..2"), binary("1..3"))

        func script(_ value: String, _ start: Int) -> String {
            print(change("package.json", ["   \"scripts\": {", "+ \"postinstall\": \"" + value + "\""], start: start))
        }
        XCTAssertEqual(script("a", 5), script("a", 9))
        XCTAssertNotEqual(script("a", 5), script("b", 5))

        // Skips whose own lines are the same, on two tests.
        func skip(_ test: String, _ start: Int) -> String {
            print(change("test_a.py", ["+@pytest.mark.skip", " def " + test + "():"], start: start))
        }
        XCTAssertEqual(skip("test_a", 5), skip("test_a", 50))
        XCTAssertNotEqual(skip("test_a", 5), skip("test_b", 5))
        XCTAssertEqual(RiskScan.scan([change("test_a.py", ["+@pytest.mark.skip", " def test_a():", "+@pytest.mark.skip", " def test_b():"])]).findings.count, 2)

        func asserts(_ line: String, _ start: Int) -> String { print(change("a.test.ts", ["-" + line], start: start)) }
        XCTAssertEqual(asserts("expect(a)", 5), asserts("expect(a)", 50))
        XCTAssertNotEqual(asserts("expect(a)", 5), asserts("expect(b)", 5))
        func gone(_ line: String) -> String { print(change("a.test.ts", ["-" + line], .deleted)) }
        XCTAssertFalse(gone("expect(a)").isEmpty)
        XCTAssertNotEqual(gone("expect(a)"), gone("expect(b)"))
    }

    /// The same fingerprint as Cortland for Linux computes: sha256 over
    /// "<utf-8 length>:<bytes>" of the rule, the path and what was flagged.
    func testFingerprintFormat() {
        let f = RiskScan.scan([change(".gitlab-ci.yml", ["+x"])]).findings[0]
        XCTAssertEqual(f.fingerprint, RiskScan.fingerprint("ci-config", ".gitlab-ci.yml", ["changed", "+x"]))
        // "1:a0:" hashed.
        XCTAssertEqual(RiskScan.fingerprint("a", "", []), RiskScan.hex(SHA256.hash(data: Data("1:a0:".utf8))))
    }

    /// Rule ids are stored in the ignore list: each is there once.
    func testRulesAreListed() {
        let ids = RiskScan.rules.map(\.id)
        XCTAssertTrue(RiskScan.rules.allSatisfy { !$0.title.isEmpty })
        XCTAssertEqual(Set(ids).count, ids.count)
        for id in ["secret-stripe", "git-hook", "git-hook-config", "ci-config", "install-npm", "test-deleted", "test-asserts"] {
            XCTAssertTrue(ids.contains(id), id)
        }
        XCTAssertEqual(Set(RiskScan.rules.map(\.category)), Set(RiskCategory.allCases))
    }

    func testFindingRoundTripsAsJSON() throws {
        let f = RiskScan.scan([change("src/pay.ts", ["+k = " + fakeKey("sk_live_", 24)])]).findings[0]
        let back = try JSONDecoder().decode(RiskFinding.self, from: JSONEncoder().encode(f))
        XCTAssertEqual(back, f)
        // A rule this version doesn't know isn't a finding.
        let unknown = #"{"rule":"secret-new","path":"a","line":1,"message":"m","fingerprint":"f"}"#
        XCTAssertThrowsError(try JSONDecoder().decode(RiskFinding.self, from: Data(unknown.utf8)))
    }

    // MARK: - Real turns

    /// The patches a real turn makes, created and deleted files included.
    func testScansARealTurn() throws {
        let repo = try makeRepo()
        try Self.write("one\ntwo\nthree\n", "src/pay.ts", in: repo)
        try Self.write("expect(a)\nexpect(b)\n", "tests/pay.test.ts", in: repo)
        try Self.write("expect(c)\n", "tests/old.test.ts", in: repo)
        try Self.git(["add", "-A"], in: repo)
        try Self.git(["commit", "-q", "-m", "more"], in: repo)
        let service = TurnSnapshotService()
        let taken = try service.takeSnapshot(paneID: UUID(), repositoryRoot: repo)
        let key = fakeKey("sk_live_", 24)
        try Self.write("one\ntwo\nthree\nkey = " + key + "\n", "src/pay.ts", in: repo)
        try Self.write("expect(a)\n", "tests/pay.test.ts", in: repo)
        try FileManager.default.removeItem(atPath: repo + "/tests/old.test.ts")
        try Self.write("on: push\n", ".github/workflows/new.yml", in: repo)
        try Self.write("{\n  \"scripts\": {\n    \"postinstall\": \"sh x\"\n  }\n}\n", "package.json", in: repo)
        let changes = try service.changesSinceSnapshot(commit: taken.commit, repositoryRoot: repo).map(\.riskChange)
        XCTAssertEqual(RiskScan.scan(changes).findings.map(\.message), [
            "CI file added: new.yml", "new install script in package.json:3", "possible Stripe key in pay.ts:4",
            "test file deleted: old.test.ts", "1 fewer assertion in pay.test.ts",
        ])
    }

    // MARK: - Hooks outside the diff

    func testComparesHooks() throws {
        for worktree in [false, true] {
            let repo = try makeRepo()
            var root = repo
            if worktree {
                root = try makeTemp().path + "/wt"
                try Self.git(["worktree", "add", "-q", "-b", "feature", root], in: repo)
            }
            func since(_ before: RiskHooksState) -> [String] {
                let after = RiskScan.captureHooks(root: root)
                if !before.ok || !after.ok { return ["unreadable"] }
                return RiskScan.compareHooks(before, after).map { "\($0.rule): \($0.message) @ \($0.path)" }
            }
            let hooks = repo + "/.git/hooks"
            var state = RiskScan.captureHooks(root: root)
            XCTAssertTrue(state.ok)
            XCTAssertEqual(since(state), [])
            // Git's examples don't run.
            try Self.write("x", ".git/hooks/pre-push.sample", in: repo)
            XCTAssertEqual(since(state), [])
            try Self.write("echo one", ".git/hooks/pre-commit", in: repo)
            XCTAssertEqual(since(state), ["git-hook: git hook added: pre-commit @ .git/hooks/pre-commit"])
            XCTAssertEqual(RiskScan.compareHooks(state, RiskScan.captureHooks(root: root)).first?.category, .gitHook)
            state = RiskScan.captureHooks(root: root)
            try Self.write("echo two", ".git/hooks/pre-commit", in: repo)
            XCTAssertEqual(since(state), ["git-hook: git hook changed: pre-commit @ .git/hooks/pre-commit"])
            state = RiskScan.captureHooks(root: root)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hooks + "/pre-commit")
            XCTAssertEqual(since(state), ["git-hook: git hook changed: pre-commit @ .git/hooks/pre-commit"])
            state = RiskScan.captureHooks(root: root)
            try FileManager.default.removeItem(atPath: hooks + "/pre-commit")
            XCTAssertEqual(since(state), ["git-hook: git hook deleted: pre-commit @ .git/hooks/pre-commit"])

            // core.hooksPath: set, then a hook in its folder, then unset.
            state = RiskScan.captureHooks(root: root)
            try Self.write("echo one", "scripts/pre-commit", in: root)
            try Self.git(["config", "core.hooksPath", "scripts"], in: root)
            let moved = ["git-hook-config: git hooks folder changed (core.hooksPath) @ .git/config"]
            XCTAssertEqual(since(state), moved)
            state = RiskScan.captureHooks(root: root)
            try Self.write("echo two", "scripts/pre-commit", in: root)
            XCTAssertEqual(since(state), ["git-hook: git hook changed: pre-commit @ scripts/pre-commit"])
            // A hook the diff shows too is one warning.
            let found = RiskScan.compareHooks(state, RiskScan.captureHooks(root: root))
            var scanned = found
            scanned[0].fingerprint = "from the diff"
            XCTAssertEqual(RiskScan.merged(scanned, found), scanned)
            XCTAssertEqual(RiskScan.merged([], found), found)
            state = RiskScan.captureHooks(root: root)
            try Self.git(["config", "--unset", "core.hooksPath"], in: root)
            XCTAssertEqual(since(state), moved)
            // Newer git also runs hooks set in its config.
            state = RiskScan.captureHooks(root: root)
            try Self.git(["config", "hook.mine.command", "echo hi"], in: root)
            XCTAssertEqual(since(state), ["git-hook-config: git hook changed in git config @ .git/config"])
            // Other settings don't matter.
            state = RiskScan.captureHooks(root: root)
            try Self.git(["config", "user.name", "Someone"], in: root)
            XCTAssertEqual(since(state), [])
            // Unreadable: no warning made up.
            XCTAssertFalse(RiskScan.captureHooks(root: try makeTemp().path).ok)
            XCTAssertEqual(RiskScan.compareHooks(RiskHooksState(), state), [])
            XCTAssertEqual(RiskScan.compareHooks(state, RiskHooksState()), [])
        }
    }

    /// Until the test ends, git reads no one's own config: a scratch HOME
    /// and no system file, for setup and for every read.
    private func useScratchHome() throws {
        let values: [String: String?] = ["HOME": try makeTemp().path, "XDG_CONFIG_HOME": nil,
                                         "GIT_CONFIG_GLOBAL": nil, "GIT_CONFIG_NOSYSTEM": "1"]
        for (name, value) in values {
            let old = getenv(name).map { String(cString: $0) }
            addTeardownBlock { if let old { setenv(name, old, 1) } else { unsetenv(name) } }
            if let value { setenv(name, value, 1) } else { unsetenv(name) }
        }
    }

    /// A folder can become a sandboxed checkout in the middle of a turn, and
    /// git there is then given `core.hooksPath` and more by Cortland.
    func testHooksIgnoreWhatASandboxedCheckoutsGitIsGiven() throws {
        try useScratchHome()
        let oldPath = SandboxedCheckouts.path
        defer { SandboxedCheckouts.path = oldPath }
        let checkouts = try makeTemp().path + "/checkouts.json"

        for configured in [false, true] {
            SandboxedCheckouts.path = checkouts + "-\(configured)"
            let repo = try makeRepo()
            if configured {
                try Self.write("echo one", "scripts/pre-commit", in: repo)
                try Self.git(["config", "core.hooksPath", "scripts"], in: repo)
                try Self.git(["config", "hook.mine.command", "echo hi"], in: repo)
                try Self.git(["config", "hook.mine.event", "pre-commit"], in: repo)
            }
            // Exit 1: the live runner finds no hook config but the repository's.
            XCTAssertEqual(RiskGitRunner.live(repo, ["config", "--get-regexp", "^(core\\.hookspath$|hook\\.)"])?.terminationStatus,
                           configured ? 0 : 1)
            let before = RiskScan.captureHooks(root: repo)
            XCTAssertTrue(before.ok)
            XCTAssertFalse(SandboxedGit.guards(repo))
            try SandboxedCheckouts.remember(repo, rules: [Sandbox.Rule(path: repo, mode: .readWrite)])
            XCTAssertTrue(SandboxedGit.guards(repo))
            // The wrapper is in force: git reports its hooks folder.
            XCTAssertEqual(RiskGitRunner.live(repo, ["config", "core.hooksPath"])?.stdout, "/dev/null\n")
            let after = RiskScan.captureHooks(root: repo)
            XCTAssertTrue(after.ok)
            XCTAssertEqual(after, before)
            XCTAssertEqual(RiskScan.compareHooks(before, after), [])
        }
    }

    func testHooksStillWarnInASandboxedCheckout() throws {
        try useScratchHome()
        let oldPath = SandboxedCheckouts.path
        defer { SandboxedCheckouts.path = oldPath }
        SandboxedCheckouts.path = try makeTemp().path + "/checkouts.json"

        let changes = [
            (["core.hooksPath", "scripts"], "git hooks folder changed (core.hooksPath)"),
            (["hook.mine.command", "echo hi"], "git hook changed in git config"),
        ]
        for (setting, message) in changes {
            // Registered before the turn, and midway through it.
            for midway in [false, true] {
                let repo = try makeRepo()
                let register = { try SandboxedCheckouts.remember(repo, rules: [Sandbox.Rule(path: repo, mode: .readWrite)]) }
                if !midway { try register() }
                let before = RiskScan.captureHooks(root: repo)
                if midway { try register() }
                // Written to the file itself, as an agent would.
                let parts = setting[0].split(separator: ".").map(String.init)
                let section = parts.count == 3 ? "[\(parts[0]) \"\(parts[1])\"]" : "[\(parts[0])]"
                let config = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
                try Self.write(config + "\(section)\n\t\(parts.last!) = \(setting[1])\n", ".git/config", in: repo)
                let after = RiskScan.captureHooks(root: repo)
                XCTAssertTrue(before.ok && after.ok)
                XCTAssertEqual(RiskScan.compareHooks(before, after).map(\.message), [message], "\(setting[0]), midway \(midway)")
            }
        }
    }

    func testHooksStateRoundTripsAsJSON() throws {
        let repo = try makeRepo()
        try Self.write("echo one", ".git/hooks/pre-commit", in: repo)
        let state = RiskScan.captureHooks(root: repo)
        XCTAssertTrue(state.ok)
        XCTAssertEqual(try JSONDecoder().decode(RiskHooksState.self, from: JSONEncoder().encode(state)), state)
    }
}
