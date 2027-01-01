@testable import Cortland
@testable import CortlandCore
import CortlandDaemonProtocol
import XCTest

/// Runs what ssh would run on the host in this Mac's shells, with a scratch
/// home and PATH.
final class FakeSSH: ProcessRunning, @unchecked Sendable {
    var calls: [[String]] = []
    var shell = "/bin/sh"
    var environment: [String: String] = [:]
    var fails: ProcessResult?
    /// Arrives at the host in place of what was sent.
    var arrives: URL?

    func run(executableURL: URL, arguments: [String], currentDirectoryURL: URL?, environment: [String: String]?) throws -> ProcessResult {
        try run(executableURL: executableURL, arguments: arguments, currentDirectoryURL: nil, environment: nil, timeout: 20, input: nil, stop: nil)
    }

    func run(executableURL: URL, arguments: [String], currentDirectoryURL: URL?, environment: [String: String]?,
             timeout: TimeInterval, input: FileHandle?, stop: ProcessStop?) throws -> ProcessResult {
        calls.append([executableURL.path] + arguments)
        if let fails { return fails }
        let input = try input.map { sent in try arrives.map(FileHandle.init(forReadingFrom:)) ?? sent }
        return try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: shell), arguments: ["-c", arguments.last ?? ""],
                                            currentDirectoryURL: nil, environment: self.environment, timeout: timeout,
                                            input: input, stop: stop)
    }
}

/// `[[remote.hosts]]`, ~/.ssh/config, the ssh command, and finding cortlandd.
@MainActor
final class RemoteHostTests: XCTestCase {
    private let home = NSTemporaryDirectory() + "remote-host-\(UUID().uuidString.prefix(8))"
    private var path: String { home + "/config.toml" }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(atPath: home + "/.ssh/config.d", withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: home) }

    private func write(_ text: String, to file: String) throws {
        try text.write(toFile: home + "/" + file, atomically: true, encoding: .utf8)
    }

    private func message(_ body: () throws -> Void) -> String {
        do { try body() } catch { return "\(error)" }
        return ""
    }

    // MARK: - Names and the command

    func testHostNamesThatCouldBeAnythingElseAreRefused() {
        for host in ["buildbox", "alice@buildbox.local", "10.0.0.4", "my_box-2"] {
            XCTAssertTrue(RemoteHost.isValidRemoteHost(host), host)
        }
        for host in ["", "-oProxyCommand=id", "alice@-oProxyCommand=id", "-l@box", "host;rm -rf /", "host;id", "a b", "a\nb", "a'b", "a\"b",
                     "a@b@c", "@box", "alice@", "$(id)", "a`id`", "bóx", "box/x", "ssh://box"] {
            XCTAssertFalse(RemoteHost.isValidRemoteHost(host), host)
            XCTAssertThrowsError(try RemoteHost(name: "x", host: host).transportCommand(), host)
        }
        XCTAssertTrue(SSHHosts.isPlausibleHost("box.local"))
        XCTAssertFalse(SSHHosts.isPlausibleHost("alice@box"))
        XCTAssertTrue(RemoteHost.isValidRemoteBin("/usr/local/bin/cortlandd"))
        for bin in ["", "cortlandd; id", "-x", "~/cortlandd", "a b", "$HOME/cortlandd"] {
            XCTAssertFalse(RemoteHost.isValidRemoteBin(bin), bin)
        }
    }

    func testTheCommand() throws {
        let start = ["/usr/bin/ssh", "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                     "-o", "ConnectTimeout=10", "--", "alice@box"]
        var host = RemoteHost(name: "box", host: "alice@box")
        XCTAssertEqual(try host.transportCommand(), start + ["cortlandd --bridge"])
        host.remoteBin = "/opt/cortlandd"
        XCTAssertEqual(try host.transportCommand(), start + ["/opt/cortlandd --bridge"])
        host.remoteBin = "/home/alice/.local/share/cortland/remote/current/cortlandd"
        XCTAssertEqual(try host.transportCommand(), start + [host.remoteBin + " --bridge --remote-managed"])
        host.remoteBin = "cortlandd; id"
        XCTAssertEqual(message { _ = try host.transportCommand() }, "Invalid remote_bin path: cortlandd; id")

        XCTAssertEqual(try RemoteHost(name: "x", transport: "command", command: ["relay", "a b"]).transportCommand(), ["relay", "a b"])
        XCTAssertThrowsError(try RemoteHost(name: "x", transport: "command").transportCommand())
        XCTAssertThrowsError(try RemoteHost(name: "x", transport: "telnet", host: "box").transportCommand())
    }

    // MARK: - config.toml

    private let hosts = """
    [[remote.hosts]] # the big one
    name = "beeworker"
    host = "alice@beeworker.local"
    remote_bin = "/opt/cortlandd"
    always_update = true
    color = "red"

    [[remote.hosts]]
    host = "box"

    [[remote.hosts]]
    name = "relay"
    transport = "Command"
    command = ["relay", "--to", "box"]

    """

    private let parsed = [
        RemoteHost(name: "beeworker", host: "alice@beeworker.local", remoteBin: "/opt/cortlandd", alwaysUpdate: true),
        RemoteHost(name: "box", host: "box"),
        RemoteHost(name: "relay", transport: "command", command: ["relay", "--to", "box"]),
    ]

    func testHostsParseBesideTheRemoteAPIsKeys() throws {
        try write("[remote]\nenabled = true\nallowed_logins = [\"alice@example.com\"]\n\n" + hosts, to: "config.toml")
        let remote = try XCTUnwrap(Config.load(from: path).remote)
        XCTAssertTrue(remote.enabled)
        XCTAssertEqual(remote.allowedLogins, ["alice@example.com"])
        XCTAssertEqual(remote.hosts, parsed)
        XCTAssertEqual(RemoteConfig.load(path), remote, "cortland-api reads the same")
    }

    func testAHostThatNamesNothingIsLeftOut() throws {
        try write("""
        [remote]
        enabled = true
        hosts = [3, { name = "none" }, { host = "box", remote_bin = 3 }, { transport = "command" }]
        """, to: "config.toml")
        let remote = try XCTUnwrap(Config.load(from: path).remote)
        XCTAssertTrue(remote.enabled)
        XCTAssertEqual(remote.hosts, [RemoteHost(name: "box", host: "box")])
        XCTAssertEqual(RemoteConfig.load(path), remote)

        try write("[remote]\nenabled = true\nhosts = \"box\"\n", to: "config.toml")
        XCTAssertEqual(Config.load(from: path).remote?.hosts, [])
        XCTAssertEqual(Config.load(from: path).remote?.enabled, true)
    }

    func testASaveKeepsTheHosts() throws {
        // `[remote]` before the hosts, after them, and not there at all.
        for text in ["[remote]\nenabled = false\n\n" + hosts, hosts + "\n[remote]\nenabled = false\n", hosts] {
            try write(text, to: "config.toml")
            var config = Config.load(from: path)
            config.font.size = 21
            config.save(to: path)
            config = Config.load(from: path)
            config.remote?.enabled = true
            config.save(to: path)

            let saved = Config.load(from: path)
            XCTAssertEqual(saved.font.size, 21, text)
            XCTAssertEqual(saved.remote?.enabled, true, text)
            XCTAssertEqual(saved.remote?.hosts, parsed, text)
            XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).contains(hosts), "as they were written")
        }
    }

    func testANewFileHasRoomForHosts() throws {
        var config = Config()
        config.save(to: path)
        try write(String(contentsOfFile: path, encoding: .utf8) + "\n" + hosts, to: "config.toml")
        XCTAssertEqual(Config.load(from: path).remote?.hosts, parsed)

        try FileManager.default.removeItem(atPath: path)
        config.remote?.hosts = parsed
        config.save(to: path)
        XCTAssertEqual(Config.load(from: path).remote?.hosts, parsed)
    }

    // MARK: - ~/.ssh/config

    func testSSHConfigHostsWithIncludes() throws {
        try write("""
        Include config.d/*.conf
        # Host commented
        Host box box2 *.example !not
          HostName=10.0.0.4
          User alice
          User bob
        Match host other
          User carol
        Host work
          hostname work.example.com
        Include ~/more config.d/none
        """, to: ".ssh/config")
        try write("Host first\r\n  User dave\r\n", to: ".ssh/config.d/a.conf")
        try write("Host box\n  User eve\n", to: ".ssh/config.d/b.conf")
        try write("Host more\nInclude ~/more\n", to: "more")
        XCTAssertEqual(SSHHosts.load(home: home), [
            .init(alias: "first", user: "dave"),
            .init(alias: "box", user: "eve"),
            .init(alias: "box2", hostName: "10.0.0.4", user: "alice"),
            .init(alias: "work", hostName: "work.example.com"),
            .init(alias: "more"),
        ])
        XCTAssertEqual(SSHHosts.load(home: home + "/none"), [])
    }

    func testANameIsAConfiguredHostThenAnAliasThenItself() throws {
        try write("Host work box\n", to: ".ssh/config")
        func resolve(_ name: String) -> RemoteHost { RemoteHost.resolve(name, configured: parsed, home: home) }
        XCTAssertEqual(resolve(" beeworker "), parsed[0])
        XCTAssertEqual(resolve("alice@beeworker.local"), parsed[0])
        XCTAssertEqual(resolve("box"), parsed[1])
        XCTAssertEqual(resolve("relay"), parsed[2])
        XCTAssertEqual(resolve("work"), RemoteHost(name: "work", host: "work"))
        XCTAssertEqual(resolve("bob@10.0.0.9"), RemoteHost(name: "bob@10.0.0.9", host: "bob@10.0.0.9"))
        XCTAssertThrowsError(try resolve("-oProxyCommand=id").transportCommand())
    }

    // MARK: - Finding cortlandd

    private func install(_ file: String) throws -> String {
        let path = home + "/" + file
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        return path
    }

    func testFindsCortlanddWhereItShouldBe() throws {
        let ssh = FakeSSH()
        ssh.environment = ["HOME": home, "PATH": home + "/bin:/usr/bin:/bin"]
        var host = RemoteHost(name: "box", host: "alice@box")
        func find() -> RemoteProbe.Result { RemoteProbe.findCortlandd(on: host, runner: ssh) }
        func found(_ bin: String, managed: RemoteProbe.Managed? = nil) -> RemoteProbe.Result {
            var host = host
            host.remoteBin = bin
            return .found(host, managed: managed)
        }
        let system = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/uname"), arguments: ["-sm"]).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let before = try FileManager.default.subpathsOfDirectory(atPath: home)
        for shell in ["/bin/sh", "/bin/zsh", "/bin/csh"] {
            ssh.shell = shell
            XCTAssertEqual(find(), .notThere(system: system), shell)
        }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: home), before, "it writes nothing")
        XCTAssertEqual(ssh.calls.count, 3, "one command each")
        XCTAssertEqual(ssh.calls[0].dropLast(), ["/usr/bin/ssh", "-n", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", "alice@box"])

        let managed = try install(".local/share/cortland/remote/current/cortlandd")
        for shell in ["/bin/sh", "/bin/zsh", "/bin/csh"] {
            ssh.shell = shell
            XCTAssertEqual(find(), found(managed, managed: .init(system: system)), shell)
        }
        try "#!/bin/sh\n[ $1 = --version ] && echo cortlandd 1.0.9\n[ $1 = --session-count ] && echo 3\n"
            .write(toFile: managed, atomically: false, encoding: .utf8)
        ssh.calls = []
        for shell in ["/bin/sh", "/bin/zsh", "/bin/csh"] {
            ssh.shell = shell
            XCTAssertEqual(find(), found(managed, managed: .init(version: "1.0.9", sessions: 3, system: system)), shell)
        }
        XCTAssertEqual(ssh.calls.count, 3, "still one command each")
        _ = try install("bin/cortlandd")
        XCTAssertEqual(find(), found("cortlandd"), "PATH comes first")

        // One that's set is the only one looked for.
        host.remoteBin = home + "/opt/cortlandd"
        XCTAssertEqual(find(), .notThere(system: system))
        XCTAssertEqual(try install("opt/cortlandd"), host.remoteBin)
        XCTAssertEqual(find(), found(host.remoteBin))
    }

    func testSSHThatFailsIsntNotThere() {
        let ssh = FakeSSH()
        let host = RemoteHost(name: "box", host: "box")
        ssh.fails = ProcessResult(terminationStatus: 255, stdout: "", stderr: "Host key verification failed.\r\n")
        XCTAssertEqual(RemoteProbe.findCortlandd(on: host, runner: ssh), .sshFailed("Host key verification failed."))
        ssh.fails = ProcessResult(terminationStatus: 15, stdout: "", stderr: "")
        XCTAssertEqual(RemoteProbe.findCortlandd(on: host, runner: ssh), .sshFailed("No answer from box over SSH"))
        ssh.fails = ProcessResult(terminationStatus: 0, stdout: "This account is not available.\n", stderr: "")
        XCTAssertEqual(RemoteProbe.findCortlandd(on: host, runner: ssh), .sshFailed("No answer from box over SSH"))
        ssh.fails = ProcessResult(terminationStatus: 0, stdout: "Welcome!\nCORTLANDD=\n", stderr: "banner")
        XCTAssertEqual(RemoteProbe.findCortlandd(on: host, runner: ssh), .notThere(system: ""))

        ssh.calls = []
        XCTAssertEqual(RemoteProbe.findCortlandd(on: RemoteHost(name: "x", host: "-oProxyCommand=id"), runner: ssh),
                       .sshFailed("Invalid remote host name: -oProxyCommand=id"))
        let relay = RemoteHost(name: "relay", transport: "command", command: ["relay"])
        XCTAssertEqual(RemoteProbe.findCortlandd(on: relay, runner: ssh), .found(relay, managed: nil))
        XCTAssertEqual(ssh.calls, [], "neither runs ssh")
    }
}
