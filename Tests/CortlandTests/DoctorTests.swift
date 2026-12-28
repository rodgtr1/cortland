import CortlandDaemonProtocol
import Darwin
import XCTest
@testable import Cortland

/// `cortland doctor` (Linux's doctor tests in docs/diagnostics.md): missing,
/// hung and silent tools and daemons get the right status in bounded time, a
/// failed probe reads unknown, secrets stay out, and the built binary opens
/// nothing and writes nothing to its home.
final class DoctorTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var home: URL!
    private var bin: URL!
    private var exeDir: URL!

    override func setUpWithError() throws {
        // A short root: Unix socket paths are limited to 104 bytes.
        // The test sandbox allows writes under /private/tmp/cortland*.
        root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("cortland-dr-\(UUID().uuidString.prefix(8))")
        home = root.appendingPathComponent("Users/jane.secret-name")
        bin = root.appendingPathComponent("bin")
        exeDir = root.appendingPathComponent("Cortland.app/Contents/MacOS")
        for dir in [home!, bin!, exeDir!] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private func script(_ name: String, _ body: String, in dir: URL? = nil) throws {
        let url = (dir ?? bin).appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func options(renderer: String? = nil) -> Doctor.Options {
        var o = Doctor.Options()
        o.home = home
        o.environment = ["HOME": home.path]
        o.bundleURL = root.appendingPathComponent("Cortland.app")
        o.executableDirectory = exeDir
        o.version = "0.15.0"
        o.buildNumber = "42"
        o.controlSocket = root.appendingPathComponent("c.sock").path
        o.daemonSocket = root.appendingPathComponent("d.sock").path
        o.searchPath = [bin.path]
        o.caskrooms = [root.appendingPathComponent("Caskroom").path]
        o.probeTimeoutMs = 400
        o.renderer = renderer
        return o
    }

    private func check(_ checks: [Doctor.Check], _ id: String) -> Doctor.Check? {
        checks.first { $0.id == id }
    }

    // MARK: - Allowlisting

    func testSafeTokenAllowsOnlyShortPlainTokens() {
        XCTAssertEqual(Doctor.safeToken("2.50.1"), "2.50.1")
        XCTAssertEqual(Doctor.safeToken("metal"), "metal")
        XCTAssertEqual(Doctor.safeToken("/Users/jane"), "unrecognized")
        XCTAssertEqual(Doctor.safeToken("a b"), "unrecognized")
        XCTAssertEqual(Doctor.safeToken(""), "unrecognized")
        XCTAssertEqual(Doctor.safeToken(String(repeating: "a", count: 65)), "unrecognized")
        XCTAssertEqual(Doctor.safeToken("x", fallback: "dev"), "x")
        XCTAssertEqual(Doctor.safeToken("", fallback: "dev"), "dev")
    }

    func testSafeBuildIdNeedsAVersionFirst() {
        XCTAssertEqual(Doctor.safeBuildId("0.14.0"), "0.14.0")
        XCTAssertEqual(Doctor.safeBuildId("0.14.0 (123)"), "0.14.0 (123)")
        XCTAssertEqual(Doctor.safeBuildId("1.0.0-rc.1+abc"), "1.0.0-rc.1+abc")
        // A key or a name is a plain token too.
        XCTAssertEqual(Doctor.safeBuildId("sk-ant-api03-SECRET"), "unrecognized")
        XCTAssertEqual(Doctor.safeBuildId("jane"), "unrecognized")
        XCTAssertEqual(Doctor.safeBuildId("dev"), "unrecognized")
        XCTAssertEqual(Doctor.safeBuildId("0.1 /Users/jane"), "unrecognized")
    }

    func testVersionAndBuildNumberAreVersionShaped() {
        XCTAssertEqual(Doctor.safeVersion("0.15.0"), "0.15.0")
        XCTAssertEqual(Doctor.safeVersion(nil), "dev")
        XCTAssertEqual(Doctor.safeVersion("jane"), "dev")
        XCTAssertEqual(Doctor.safeBuildNumber("42"), "42")
        XCTAssertEqual(Doctor.safeBuildNumber("2026.12.17"), "2026.12.17")
        XCTAssertEqual(Doctor.safeBuildNumber("sk-ant-api03-KEY"), "none")
    }

    func testInstallKind() throws {
        let caskroom = root.appendingPathComponent("Caskroom")
        XCTAssertEqual(Doctor.installKind(bundleURL: root.appendingPathComponent(".build/debug"), caskrooms: [caskroom.path]), .build)
        XCTAssertEqual(Doctor.installKind(bundleURL: root.appendingPathComponent("Cortland.app"), caskrooms: [caskroom.path]), .app)
        try fm.createDirectory(at: caskroom.appendingPathComponent("cortland"), withIntermediateDirectories: true)
        XCTAssertEqual(Doctor.installKind(bundleURL: root.appendingPathComponent("Cortland.app"), caskrooms: [caskroom.path]), .homebrew)
        XCTAssertEqual(Doctor.InstallKind.homebrew.detail, "Homebrew cask")
    }

    func testIsCommandIsExactlyDoctor() {
        XCTAssertTrue(Doctor.isCommand(["/Applications/Cortland.app/Contents/MacOS/Cortland", "doctor"]))
        XCTAssertFalse(Doctor.isCommand(["Cortland"]))
        XCTAssertFalse(Doctor.isCommand(["Cortland", "-e", "doctor"]))
        XCTAssertFalse(Doctor.isCommand(["Cortland", "doctor", "--json"]))
    }

    // MARK: - Format and exit code

    func testFormatLinesUpColumnsAndCounts() {
        let checks = [
            Doctor.Check(id: "a", label: "Short", status: .ok, detail: "fine"),
            Doctor.Check(id: "b", label: "Longer label", status: .fail, detail: "broken", remedy: "Fix it."),
            Doctor.Check(id: "c", label: "W", status: .warn, detail: "hmm")
        ]
        let text = Doctor.format(checks)
        XCTAssertEqual(text, """
        Cortland doctor (read-only; nothing was changed)

          ok           Short         fine
          FAIL         Longer label  broken
                                     -> Fix it.
          warn         W             hmm

        1 failed, 1 to look at. Safe to share: no paths, names, keys or logs are included.

        """)
        XCTAssertEqual(Doctor.exitCode(checks), 1)
        XCTAssertEqual(Doctor.exitCode(Array(checks.filter { $0.status != .fail })), 0)
    }

    // MARK: - Daemon rows

    func testDaemonRows() {
        let ours = "0.15.0 (42)"
        XCTAssertEqual(Doctor.daemonRunningCheck(.init(), ourBuild: ours).status, .unavailable)
        XCTAssertEqual(Doctor.daemonRunningCheck(.init(unreachable: true), ourBuild: ours).status, .fail)
        XCTAssertEqual(Doctor.daemonRunningCheck(.init(running: true), ourBuild: ours).detail,
                       "running but didn't complete the handshake")
        var legacy = Doctor.DaemonProbe(running: true, answered: true, protocolVersion: 1)
        XCTAssertEqual(Doctor.daemonRunningCheck(legacy, ourBuild: ours).status, .warn)
        legacy.protocolVersion = 2
        legacy.ok = true
        // No build id said: unknown, never "same build".
        XCTAssertEqual(Doctor.daemonRunningCheck(legacy, ourBuild: ours).status, .unknown)
        legacy.buildId = ours
        XCTAssertEqual(Doctor.daemonRunningCheck(legacy, ourBuild: ours).detail, "running, protocol v2, same build")
        legacy.buildId = "0.14.0"
        let other = Doctor.daemonRunningCheck(legacy, ourBuild: ours)
        XCTAssertEqual(other.status, .warn)
        XCTAssertEqual(other.detail, "running, protocol v2, a different build (0.14.0)")
        legacy.buildId = "sk-live-SECRET"
        XCTAssertFalse(Doctor.daemonRunningCheck(legacy, ourBuild: ours).detail.contains("SECRET"))
        XCTAssertTrue(Doctor.daemonRunningCheck(.init(unreachable: true), ourBuild: ours).remedy.contains("ends any sessions"))
    }

    func testNoDaemonIsUnavailable() {
        let checks = Doctor.run(options())
        XCTAssertEqual(check(checks, "daemon.running")?.status, .unavailable)
        XCTAssertEqual(check(checks, "window.control")?.status, .unavailable)
        XCTAssertEqual(check(checks, "daemon.binary")?.status, .fail)
    }

    func testASilentDaemonFailsInBoundedTime() throws {
        let path = root.appendingPathComponent("d.sock").path
        let fd = try listen(path)
        defer { close(fd) }
        let start = Date()
        let probe = Doctor.probeDaemon(path, timeoutMs: 300)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertTrue(probe.running)
        XCTAssertFalse(probe.answered)
        XCTAssertEqual(Doctor.daemonRunningCheck(probe, ourBuild: "1.0").status, .fail)
        XCTAssertTrue(Doctor.socketListening(path, timeoutMs: 300))
    }

    private func listen(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(Darwin.listen(fd, 4), 0)
        return fd
    }

    // MARK: - Tools

    func testMissingToolsFail() {
        let checks = Doctor.run(options())
        XCTAssertEqual(check(checks, "git")?.status, .fail)
        XCTAssertEqual(check(checks, "github.cli")?.status, .optional)
        XCTAssertEqual(Doctor.exitCode(checks), 1)
    }

    func testAHungGitIsUnknownInBoundedTime() throws {
        try script("git", "sleep 20")
        let start = Date()
        let checks = Doctor.run(options())
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(check(checks, "git")?.status, .unknown)
        XCTAssertEqual(check(checks, "git")?.detail, "found, but `git --version` didn't answer in time")
    }

    func testAFailingGitIsUnknownNotTimedOut() throws {
        try script("git", "echo /Users/jane/secret >&2; exit 3")
        let git = check(Doctor.run(options()), "git")
        XCTAssertEqual(git?.status, .unknown)
        XCTAssertEqual(git?.detail, "found, but `git --version` failed")
    }

    func testAWorkingGitAndGh() throws {
        try script("git", "echo 'git version 2.50.1 (Apple Git-155)'")
        try script("gh", "exit 0")
        let checks = Doctor.run(options())
        XCTAssertEqual(check(checks, "git")?.detail, "version 2.50.1")
        XCTAssertEqual(check(checks, "github.cli")?.status, .ok)
    }

    // MARK: - Agents

    func testAgentRowsKeepCLISettingsAndHooksApart() throws {
        try script("claude", "exit 0")
        try script("codex", "exit 0")
        try fm.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        XCTAssertEqual(check(Doctor.run(options()), "agent.codex.settings")?.status, .unavailable, "empty: made by Cortland, not by codex")
        try Data().write(to: home.appendingPathComponent(".codex/config.toml"))
        try fm.createDirectory(at: home.appendingPathComponent(".pi"), withIntermediateDirectories: true)
        let checks = Doctor.run(options())
        XCTAssertEqual(check(checks, "agent.claude.cli")?.status, .ok)
        XCTAssertEqual(check(checks, "agent.claude.settings")?.status, .unavailable)
        XCTAssertEqual(check(checks, "agent.claude.settings")?.remedy, "Run `claude` once so it creates its settings.")
        XCTAssertEqual(check(checks, "agent.claude.hooks")?.status, .optional)
        XCTAssertEqual(check(checks, "agent.codex.hooks")?.status, .warn)
        XCTAssertEqual(check(checks, "agent.pi.cli")?.status, .warn)
        XCTAssertEqual(check(checks, "agent.agy.cli")?.status, .optional)
        XCTAssertEqual(check(checks, "agent.helper")?.status, .optional)
    }

    func testHooksWithoutTheHelperFail() throws {
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try Data(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/x/cortland-agent-status done"}]}]}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude/settings.json"))
        let checks = Doctor.run(options())
        XCTAssertEqual(check(checks, "agent.helper")?.status, .fail)
        XCTAssertEqual(check(checks, "agent.claude.hooks")?.status, .warn, "skills missing")
        XCTAssertTrue(check(checks, "agent.claude.hooks")!.detail.contains("cortland-panes"))
        try script("cortland-agent-status", "exit 0", in: exeDir)
        XCTAssertEqual(check(Doctor.run(options()), "agent.helper")?.status, .warn, "telemetry missing")
        try script("cortland-telemetry", "exit 0", in: exeDir)
        XCTAssertEqual(check(Doctor.run(options()), "agent.helper")?.status, .ok)
    }

    func testAllowedHostsAreCheckedAndNeverNamed() throws {
        let folder = home.appendingPathComponent(".config/cortland")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        func row(_ config: String?) throws -> Doctor.Check {
            let file = folder.appendingPathComponent("config.toml")
            try? fm.removeItem(at: file)
            if let config { try Data(config.utf8).write(to: file) }
            let checks = Doctor.run(options())
            XCTAssertFalse(Doctor.format(checks).contains("secret"), Doctor.format(checks))
            XCTAssertEqual(check(checks, "sandbox.proxy")?.status, .ok)
            return try XCTUnwrap(check(checks, "sandbox.hosts"))
        }
        for config in [nil, "[sandbox]\nenabled = true\n"] {
            XCTAssertEqual(try row(config).detail, "not limited (no allow_hosts in config.toml)")
        }
        let profile = "[[sandbox.profile]]\npath = \"/w\"\nallow_hosts = "
        var got = try row("[sandbox]\nallow_hosts = [\"secret.test\"]\n\(profile)\"*.secret.test:8443\"\n")
        XCTAssertEqual(got.status, .ok)
        XCTAssertEqual(got.detail, "limited, 2 allow_hosts entries, all readable")
        got = try row("[sandbox]\nallow_hosts = []\n")
        XCTAssertEqual(got.detail, "limited to none (allow_hosts is empty)")
        got = try row("[sandbox]\nallow_hosts = [\"secret.test\"]\n\(profile)[\"https://secret.test\", \"10.0.0.1\"]\n")
        XCTAssertEqual(got.status, .warn)
        XCTAssertEqual(got.detail, "2 of 3 allow_hosts entries can't be read and allow nothing")
        for value in ["true", "[\"secret.test\", 3]"] {
            got = try row("[sandbox]\nallow_hosts = \(value)\n")
            XCTAssertEqual(got.status, .warn)
            XCTAssertEqual(got.detail, "an allow_hosts in config.toml isn't a list of names, so it allows nothing")
        }
        got = try row("[sandbox\nallow_hosts = [\"secret.test\"]\n")
        XCTAssertEqual(got.status, .warn)
        XCTAssertTrue(got.detail.hasPrefix("config.toml can't be read as TOML"), got.detail)
    }

    func testRendererIsUnknownFromATerminalAndNamedFromAWindow() {
        XCTAssertEqual(check(Doctor.run(options()), "display.renderer")?.status, .unknown)
        let named = check(Doctor.run(options(renderer: "coregraphics")), "display.renderer")
        XCTAssertEqual(named?.status, .ok)
        XCTAssertEqual(named?.detail, "coregraphics (in use by this window)")
        XCTAssertEqual(check(Doctor.run(options(renderer: "/Users/jane")), "display.renderer")?.detail,
                       "unrecognized (in use by this window)")
    }

    // MARK: - Redaction

    func testRedactsSecretsSeededEverywhere() throws {
        let secrets = ["sk-ant-api03-SEEDEDKEY", "jane.secret-name", root.path, "ghp_SEEDEDTOKEN", "/Users/"]
        try fm.createDirectory(at: home.appendingPathComponent(".config/cortland"), withIntermediateDirectories: true)
        try Data("[secret]\nkey = \"sk-ant-api03-SEEDEDKEY\"\n".utf8)
            .write(to: home.appendingPathComponent(".config/cortland/config.toml"))
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try Data(#"{"env":{"ANTHROPIC_API_KEY":"sk-ant-api03-SEEDEDKEY"}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude/settings.json"))
        try script("git", "echo 'git version ghp_SEEDEDTOKEN /Users/jane.secret-name'")
        try script("claude", "echo sk-ant-api03-SEEDEDKEY")
        var o = options()
        o.environment["ANTHROPIC_API_KEY"] = "sk-ant-api03-SEEDEDKEY"
        o.environment["CORTLAND_DAEMON_BUILD_ID"] = "ghp_SEEDEDTOKEN"
        o.version = "/Users/jane.secret-name"
        o.buildNumber = "sk-ant-api03-SEEDEDKEY"
        let report = Doctor.format(Doctor.run(o))
        for secret in secrets {
            XCTAssertFalse(report.contains(secret), "\(secret) reached the report:\n\(report)")
        }
        XCTAssertTrue(report.contains("version dev, build none"))
    }

    // MARK: - The built binary

    /// `Cortland doctor` from the build, with no window and a scratch home:
    /// it prints the report, opens nothing, and writes nothing to its home.
    func testDoctorHeadlessCommand() throws {
        let built = Bundle(for: DoctorTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cortland")
        guard fm.isExecutableFile(atPath: built.path) else {
            throw XCTSkip("Cortland isn't built beside the tests")
        }
        let p = Process()
        p.executableURL = built
        p.arguments = ["doctor"]
        p.environment = [
            "HOME": home.path,
            "PATH": bin.path,
            "CORTLAND_SOCKET_PATH": root.appendingPathComponent("c.sock").path,
            "CORTLAND_DAEMON_SOCKET": root.appendingPathComponent("d.sock").path
        ]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let start = Date()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("Cortland doctor (read-only; nothing was changed)\n"), text)
        XCTAssertTrue(text.contains("Safe to share"))
        XCTAssertFalse(text.contains(home.path))
        XCTAssertEqual(p.terminationStatus, text.contains("  FAIL  ") ? 1 : 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [], "nothing written to its home")
    }
}
