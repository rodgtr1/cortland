import AppKit
@testable import Cortland
@testable import CortlandCore
import CortlandDaemonProtocol
import CryptoKit
import XCTest

/// Installing cortlandd on a host that has none, updating an older one, and
/// removing it, from a remote window. The host is a scratch home, and this Mac's shells with a few of Linux's tools.
@MainActor
final class RemoteInstallTests: XCTestCase {
    private let root = URL(fileURLWithPath: NSTemporaryDirectory() + "remote-install-\(UUID().uuidString.prefix(8))")
    private var home: URL { root.appendingPathComponent("home") }
    private var tools: URL { root.appendingPathComponent("tools") }
    private var tarball: URL { root.appendingPathComponent("cortlandd.tar.gz") }
    private var log: URL { root.appendingPathComponent("logs/remote-install.log") }
    private var cache: URL { root.appendingPathComponent("cache") }
    private let ssh = FakeSSH()
    private var installer = RemoteInstaller()
    private var bridge: RemoteBridgeStandIn!
    private var window: RemoteWindow!
    private let base = ".local/share/cortland/remote"

    /// What was downloaded, and what each download puts there.
    private final class Downloads: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        var answer: @Sendable (URL, ProcessStop) throws -> Void = { _, _ in }
        var asked: [URL] { lock.withLock { urls } }

        func get(_ url: URL, _ file: URL, _ stop: ProcessStop) throws {
            lock.withLock { urls.append(url) }
            try answer(file, stop)
        }
    }
    private let downloads = Downloads()

    /// The protocol that the host's cortlandd speaks.
    private final class HostProtocol: @unchecked Sendable { var version = DaemonProtocol.protocolVersion }
    private let hostProtocol = HostProtocol()
    private var config: URL { root.appendingPathComponent("config.toml") }
    /// What the host's folder held when a cortlandd was told to take over.
    private var takeovers: URL { root.appendingPathComponent("takeovers") }
    /// The same when it was told to stop.
    private var stops: URL { root.appendingPathComponent("stops") }
    /// The host's /proc.
    private var processes: URL { root.appendingPathComponent("proc") }
    /// How often a window started its way to the host.
    private final class Connections: @unchecked Sendable { var count = 0 }
    private let connections = Connections()

    override func setUp() async throws {
        let daemon = LinuxDaemonStandIn { [hostProtocol] message in
            switch message {
            case .hello:
                [.helloAck(HelloAck(serverVersion: hostProtocol.version, ok: hostProtocol.version == DaemonProtocol.protocolVersion,
                                    text: LinuxDaemonStandIn.build))]
            case .windowAttach: [.windowAttachAck(WindowAttachAck(ok: true, ownsControlSocket: false, ownsTasks: true, snapshot: [:]))]
            case .list: [.sessionList(SessionList(sessions: [], tabLayouts: []))]
            default: LinuxDaemonStandIn.echo(message)
            }
        }
        bridge = try RemoteBridgeStandIn(serve: daemon.serve)

        try write("# mine\n", to: home.appendingPathComponent(".bashrc"))
        try write("keep", to: home.appendingPathComponent(".local/share/otherapp/keep.txt"))
        try tool("uname", "echo Linux x86_64")
        // macOS's mv has no -T; its -h is the same for a link.
        try tool("mv", #"[ "$1" = -Tf ] || exec /bin/mv "$@"; exec /bin/mv -fh "$3" "$4""#)
        ssh.environment = ["HOME": home.path, "PATH": tools.path + ":/usr/bin:/bin"]

        let sha256 = try pack(version: "9.8.7", into: tarball)
        let source = tarball
        downloads.answer = { file, _ in try FileManager.default.copyItem(at: source, to: file) }
        installer.package = RemotePackage(version: "9.8.7", buildId: "9.8.7-build", files: [
            .init(arch: "x86_64", name: "cortlandd-9.8.7-linux-x86_64.tar.gz", sha256: sha256, downloadBytes: 11_017_400, unpackedBytes: 1)
        ])
        installer.runner = ssh
        installer.download = { [downloads] in try downloads.get($0, $1, $2) }
        (installer.cache, installer.log) = (cache, log)
        installer.processes = processes.path
    }

    override func tearDown() async throws {
        window?.close()
        DaemonPty.launcher = nil
        bridge.close()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private func write(_ text: String, to file: URL, mode: Int = 0o644) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    private func tool(_ name: String, _ script: String) throws {
        try write("#!/bin/sh\n\(script)\n", to: tools.appendingPathComponent(name), mode: 0o755)
    }

    /// A cortlandd that answers the flags, and whose bridge is the stand-in.
    /// With TAKEOVER in the environment, that build answers after a takeover, or
    /// none for "fails". SESSIONS run in it, and with STOP it doesn't stop.
    private func cortlandd(_ version: String) -> String {
        """
        #!/bin/sh
        case "$1" in
        --version) echo "cortlandd \(version)" ;;
        --session-count) echo "${SESSIONS-0}" ;;
        --stop)
          echo $(ls "$HOME/\(base)") >> '\(stops.path)'
          [ -n "${STOP:-}" ] || rm -rf '\(processes.path)/4242' ;;
        --takeover-detached)
          echo \(version) $2 $(ls "$HOME/\(base)") >> '\(takeovers.path)'
          if [ "${TAKEOVER:-}" = fails ]; then echo 'cortlandd: timed out waiting for takeover' >&2; exit 1; fi
          echo "BUILD_ID=${TAKEOVER:-\(version)-build}" ;;
        --bridge) exec \(bridge.command.joined(separator: " ")) ;;
        esac

        """
    }

    /// Returns the tarball's SHA-256.
    private func pack(version: String, into file: URL) throws -> String {
        let folder = root.appendingPathComponent("pack-\(version)")
        try write(cortlandd(version), to: folder.appendingPathComponent("cortlandd"))
        try write("#!/bin/sh\n", to: folder.appendingPathComponent("cortland-ctl"))
        let tar = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
                                               arguments: ["-czf", file.path, "-C", folder.path, "cortlandd", "cortland-ctl"])
        XCTAssertTrue(tar.succeeded, tar.stderr)
        return SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    /// An earlier version, installed and working.
    private func installEarlier(_ version: String = "9.0.0") throws {
        try write(cortlandd(version), to: home.appendingPathComponent(base + "/\(version)/cortlandd"), mode: 0o755)
        let current = home.path + "/\(base)/current"
        try? FileManager.default.removeItem(atPath: current)
        try FileManager.default.createSymbolicLink(atPath: current, withDestinationPath: version)
    }

    /// Each path under `folder`, with its text, or where a link points.
    private func tree(_ folder: URL) throws -> [String: String] {
        var tree: [String: String] = [:]
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? [] {
            let full = folder.path + "/" + path
            tree[path] = (try? FileManager.default.destinationOfSymbolicLink(atPath: full)).map { "-> " + $0 }
                ?? (try? String(contentsOfFile: full, encoding: .utf8)) ?? ""
        }
        return tree
    }

    private func logged() throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: log.path) else { return [] }
        return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date() + 15
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertTrue(condition(), "\(what): \(window.state)", line: line)
    }

    /// Opens a window on the host and waits for what it says.
    @discardableResult
    private func open(remoteBin: String = "", alwaysUpdate: Bool = false, line: UInt = #line) -> RemoteWindow {
        window?.close()
        window = RemoteWindow(host: RemoteHost(name: "box", host: "alice@box", remoteBin: remoteBin, alwaysUpdate: alwaysUpdate))
        window.installer = installer
        window.configPath = config.path
        window.onNotice = { [unowned self] in notices.append($0) }
        // What ssh would run on the host, run here.
        let environment = ssh.environment.map { "\($0)=\($1)" }
        window.transportCommand = { [connections] host in
            connections.count += 1
            return ["/usr/bin/env"] + environment + ["/bin/sh", "-c", try XCTUnwrap(host.transportCommand().last)]
        }
        window.connect()
        waitUntil("it answers", line: line) { window.isConnected || failure != nil }
        return window
    }

    private var notices: [String] = []

    /// Opens a window that goes on with the older version there.
    private func openWithTheEarlierOne(line: UInt = #line) {
        open(line: line)
        XCTAssertTrue(isAskingToUpdate, line: line)
        window.connectWithoutUpdate()
        waitUntil("it connects with the older one", line: line) { window.isConnected }
    }

    private var isAskingToUpdate: Bool { if case .older = failure { true } else { false } }
    private var failure: RemoteWindow.Failure? { if case .failed(let failure) = window.state { failure } else { nil } }
    private var isAsking: Bool { if case .notThere = failure { true } else { false } }
    private var said: (title: String, detail: String) {
        failure.map { RemoteWindow.text(for: $0, host: window.host) } ?? ("", "")
    }

    private func installFails(line: UInt = #line) {
        window.install()
        waitUntil("it fails", line: line) { if case .installFailed = failure { true } else { false } }
        XCTAssertEqual(said.title, "Couldn't install cortlandd on box.", line: line)
    }

    // MARK: - Asking

    func testItAsksFirstAndClosingLeavesTheHostAsItWas() throws {
        let before = try tree(home)
        open()
        let view = RemoteFailureView()
        view.show(window.state, host: window)
        XCTAssertEqual(view.title.stringValue, "Keep your sessions running on box?")
        XCTAssertEqual(view.detail.stringValue, """
        Cortland needs a small helper there, called cortlandd. It keeps your terminals and agents running when you \
        close Cortland, lose Wi-Fi or shut your Mac.

        It goes in ~/.local/share/cortland/remote/ on box. It's a 10.5 MB download and needs no admin rights. \
        Nothing else there changes, and you can remove it any time.
        """)
        XCTAssertEqual([view.install, view.close, view.retry, view.takeOver, view.alongside].map(\.isHidden), [false, false, true, true, true])
        XCTAssertEqual([view.close.title, view.install.title], ["Close window", "Install and connect"])
        XCTAssertTrue(view.install.isPrimary)
        XCTAssertEqual(view.install.keyEquivalent, "", "only a click installs")

        XCTAssertTrue(view.package.isHidden)
        view.details.performClick(nil)
        XCTAssertFalse(view.package.isHidden)
        XCTAssertTrue(view.package.isSelectable)
        XCTAssertEqual(view.package.stringValue, """
        File: cortlandd-9.8.7-linux-x86_64.tar.gz
        From: https://github.com/rodgtr1/cortland-linux/releases/download/v9.8.7/cortlandd-9.8.7-linux-x86_64.tar.gz
        SHA-256: \(installer.package.files[0].sha256)
        Folder: ~/.local/share/cortland/remote/9.8.7 on box
        """)

        window.checkConnection()
        window.close()
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(ssh.calls.count, 1, "only the probe")
        XCTAssertEqual(downloads.asked, [])
        XCTAssertEqual(try tree(home), before)
        XCTAssertEqual(try logged().count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    func testOneThatIsThereIsUsedAndNothingIsOffered() throws {
        let set = home.appendingPathComponent("opt/cortlandd")
        open(remoteBin: set.path)
        XCTAssertEqual(failure, .noRemoteBin, "never an install over a remote_bin")
        window.install()
        XCTAssertEqual(failure, .noRemoteBin)
        try write(cortlandd("1.0.0"), to: set, mode: 0o755)
        open(remoteBin: set.path)
        XCTAssertTrue(window.isConnected)

        try tool("cortlandd", cortlandd("1.0.0"))
        open()
        XCTAssertTrue(window.isConnected)
        window.install()
        XCTAssertTrue(window.isConnected)
        XCTAssertEqual(downloads.asked, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path + "/" + base))
    }

    func testAnotherSystemOrHomeIsRefused() throws {
        for system in ["Darwin arm64", "Linux riscv64", "FreeBSD x86_64", "Linux"] {
            try tool("uname", "echo \(system)")
            open()
            XCTAssertEqual(failure, .cantInstall(system))
            window.install()
            XCTAssertEqual(failure, .cantInstall(system))
        }
        try tool("uname", "echo Linux x86_64")
        for home in ["", "/"] {
            ssh.environment["HOME"] = home
            open()
            XCTAssertEqual(failure, .ssh("Refusing to run with empty or root HOME"))
            // The install script by itself too.
            let offer = try XCTUnwrap(installer.offer(for: window.host, system: "Linux x86_64"))
            XCTAssertThrowsError(try installer.install(offer)) { XCTAssertEqual("\($0)", "Refusing to run with empty or root HOME") }
        }
    }

    func testThePinnedPackageCanBeOffered() throws {
        let host = RemoteHost(name: "box", host: "box")
        for file in RemotePackage.pinned.files {
            let offer = try XCTUnwrap(RemoteInstaller().offer(for: host, system: "Linux \(file.arch)"))
            XCTAssertEqual(offer.url.absoluteString, "https://github.com/rodgtr1/cortland-linux/releases/download/v1.1.1/\(file.name)")
        }
        for version in ["", ".1", "-1", "1..2", "1/2", "1'2", "1 2"] { XCTAssertFalse(RemotePackage.isValidVersion(version), version) }
        for name in ["../../.ssh/authorized_keys", "cortlandd-1-linux-x86_64.tar.gz.sh", "cortlandd-1/2-linux-x86_64.tar.gz"] {
            XCTAssertFalse(RemotePackage.isValidFileName(name), name)
        }
    }

    // MARK: - Installing

    func testInstallsConnectsAndChangesNothingElse() throws {
        let before = try tree(home)
        for shell in ["/bin/sh", "/bin/zsh", "/bin/csh"] {
            ssh.shell = shell
            open()
            XCTAssertTrue(isAsking, shell)
            var states: [RemoteWindow.State] = []
            window.onStateChange = { [unowned self] in states.append(window.state) }
            window.install()
            waitUntil("it connects with \(shell)") { window.isConnected }
            let steps: [RemoteInstaller.Step] = [.downloading, .checking, .copying, .starting]
            XCTAssertEqual(states, steps.map { .installing($0) } + [.connected], shell)

            var after = try tree(home)
            XCTAssertEqual(after.removeValue(forKey: base + "/current"), "-> 9.8.7")
            XCTAssertEqual(after.removeValue(forKey: base + "/9.8.7/cortlandd"), cortlandd("9.8.7"))
            XCTAssertNotNil(after.removeValue(forKey: base + "/9.8.7/cortland-ctl"))
            for folder in [".local/share/cortland", base, base + "/9.8.7"] { XCTAssertNotNil(after.removeValue(forKey: folder)) }
            XCTAssertEqual(after, before, shell)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: home.path + "/\(base)/current/cortlandd"))

            XCTAssertEqual(RemoteProbe.findCortlandd(on: window.host, runner: ssh), .found(
                RemoteHost(name: "box", host: "alice@box", remoteBin: home.path + "/\(base)/current/cortlandd"),
                managed: .init(version: "9.8.7", sessions: 0, system: "Linux x86_64")))
            try FileManager.default.removeItem(at: home.appendingPathComponent(".local/share/cortland"))
        }
        XCTAssertEqual(downloads.asked.count, 1, "it's kept")
        XCTAssertEqual(try tree(cache).keys.sorted(), ["cortlandd-9.8.7-linux-x86_64.tar.gz"])

        let entries = try logged()
        XCTAssertEqual(entries.count, 3, "one line each")
        XCTAssertNotNil(entries[0]["ts"])
        XCTAssertEqual(entries[0].filter { $0.key != "ts" } as NSDictionary, [
            "action": "install", "host": "box", "ok": true, "version": "9.8.7", "buildId": "9.8.7-build",
            "sha256": installer.package.files[0].sha256, "source": downloads.asked[0].absoluteString,
            "remotePath": "~/.local/share/cortland/remote/9.8.7",
        ] as NSDictionary)

        let upload = try XCTUnwrap(ssh.calls.first { !$0.contains("-n") })
        XCTAssertEqual(upload.dropLast(), ["/usr/bin/ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o",
                                           "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3", "--", "alice@box"])
    }

    func testTheCardWhileItWorks() throws {
        open()
        let view = RemoteFailureView()
        view.show(window.state, host: window)
        let lines: [(RemoteInstaller.Step, String)] = [
            (.downloading, "Downloading cortlandd…"), (.checking, "Checking the download…"),
            (.copying, "Copying it to box…"), (.starting, "Starting it…"),
        ]
        for (step, line) in lines {
            view.show(.installing(step), host: window)
            XCTAssertEqual(view.title.stringValue, line)
            XCTAssertEqual([view.detail, view.details, view.package, view.install, view.retry, view.takeOver, view.alongside].map(\.isHidden),
                           Array(repeating: true, count: 7))
            XCTAssertFalse(view.close.isHiddenOrHasHiddenAncestor)
        }
    }

    // MARK: - When it goes wrong

    func testADownloadThatFailsSaysSoAndTryAgainInstalls() throws {
        let works = downloads.answer
        downloads.answer = { _, _ in throw URLError(.notConnectedToInternet) }
        open()
        installFails()
        XCTAssertEqual(said.detail, "Couldn't download cortlandd. Check this Mac's internet connection.")
        let view = RemoteFailureView()
        view.show(window.state, host: window)
        XCTAssertEqual([view.retry, view.close, view.install, view.details].map(\.isHidden), [false, false, true, true])
        XCTAssertEqual(view.retry.title, "Try again")

        downloads.answer = works
        window.connect()
        waitUntil("Try again installs") { window.isConnected }
        XCTAssertEqual(try logged().map { $0["ok"] as? Bool }, [false, true])
        XCTAssertEqual(ssh.calls.count, 2, "the probe and the install")
    }

    func testAWrongFileOnThisMacIsNeverSent() throws {
        let before = try tree(home)
        downloads.answer = { file, _ in try Data("<html>Sign in to Wi-Fi</html>".utf8).write(to: file) }
        open()
        installFails()
        XCTAssertEqual(said.detail, "The download isn't the file Cortland expected, so it wasn't installed.")
        XCTAssertEqual(ssh.calls.count, 1, "only the probe")
        XCTAssertEqual(try tree(home), before)
        XCTAssertEqual(try tree(cache), [:], "it isn't kept")
        XCTAssertEqual(try logged().count, 1)

        // One kept from before that has changed since is downloaded again.
        let source = tarball
        downloads.answer = { file, _ in try FileManager.default.copyItem(at: source, to: file) }
        try write("changed", to: cache.appendingPathComponent(installer.package.files[0].name))
        window.connect()
        waitUntil("it installs") { window.isConnected }
        XCTAssertEqual(downloads.asked.count, 2)
    }

    func testAWrongFileOnTheHostIsNeitherUnpackedNorRun() throws {
        let other = root.appendingPathComponent("other.tar.gz"), ran = root.appendingPathComponent("ran")
        _ = try pack(version: "6.6.6", into: other)
        try tool("tar", "touch '\(ran.path)'; exec /usr/bin/tar \"$@\"")
        try installEarlier()
        let earlier = try tree(home)
        openWithTheEarlierOne()
        ssh.arrives = other
        let offer = try XCTUnwrap(installer.offer(for: window.host, system: "Linux x86_64"))
        XCTAssertThrowsError(try installer.install(offer)) {
            XCTAssertEqual("\($0)", "The download isn't the file Cortland expected, so it wasn't installed.")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path))
        XCTAssertEqual(try tree(home), earlier)
        let error = try XCTUnwrap(logged().first?["error"] as? String)
        XCTAssertTrue(error.contains("Remote SHA-256 mismatch"), error)
    }

    func testAHostThatCantCheckIsRefused() throws {
        for name in ["sh", "base64", "mkdir", "rm", "cat", "awk", "head"] {
            let path = try XCTUnwrap(["/bin/", "/usr/bin/"].map { $0 + name }.first(where: FileManager.default.isExecutableFile))
            try tool(name, "exec \(path) \"$@\"")
        }
        ssh.environment["PATH"] = tools.path
        let before = try tree(home)
        open()
        installFails()
        XCTAssertEqual(said.detail, "box has neither sha256sum nor shasum, so the download can't be checked there. "
            + "Install one of them on box, then try again.")
        XCTAssertEqual(try tree(home), before)
    }

    func testAFailureHalfwayKeepsTheEarlierVersionAndNoTemporaryFiles() throws {
        try installEarlier()
        let earlier = try tree(home)
        let offer = try XCTUnwrap(installer.offer(for: RemoteHost(name: "box", host: "box"), system: "Linux x86_64"))
        let mv = try String(contentsOf: tools.appendingPathComponent("mv"), encoding: .utf8)
        let failing: [(tool: String, script: String)] = [
            ("tar", "/usr/bin/tar \"$@\"; echo 'No space left on device' >&2; exit 2"),
            ("ln", "echo 'No space left on device' >&2; exit 1"),
            ("mv", "[ \"$1\" = -Tf ] || exec /bin/mv \"$@\"; echo 'No space left on device' >&2; exit 1"),
        ]
        for (name, script) in failing {
            try tool(name, script)
            XCTAssertThrowsError(try installer.install(offer), name) { XCTAssertEqual("\($0)", "No space left on device", name) }
            var after = try tree(home)
            // The new version may be there, but nothing points at it.
            for path in after.keys where path.hasPrefix(base + "/9.8.7") { after[path] = nil }
            XCTAssertEqual(after, earlier, name)
            openWithTheEarlierOne()
            try FileManager.default.removeItem(at: tools.appendingPathComponent(name))
        }

        // The last step fails twice more, each over the new version's folder.
        try tool("mv", "[ \"$1\" = -Tf ] || exec /bin/mv \"$@\"; exit 1")
        for _ in 1...2 { XCTAssertThrowsError(try installer.install(offer)) }
        XCTAssertEqual(try tree(home).keys.filter { $0.contains("remote/.") }, [])
        XCTAssertEqual(try tree(home)[base + "/current"], "-> 9.0.0")
        openWithTheEarlierOne()

        try write(mv, to: tools.appendingPathComponent("mv"), mode: 0o755)
        XCTAssertNoThrow(try installer.install(offer))
        XCTAssertEqual(try tree(home)[base + "/current"], "-> 9.8.7")
        XCTAssertEqual(try tree(home).keys.filter { $0.contains("remote/.") }, [])
    }

    func testTheSameVersionIsPutBackWhenTheNewFolderCantTakeItsPlace() throws {
        let offer = try XCTUnwrap(installer.offer(for: RemoteHost(name: "box", host: "box"), system: "Linux x86_64"))
        _ = try installer.install(offer)
        try write("this one", to: home.appendingPathComponent(base + "/9.8.7/mark"))
        let installed = try tree(home)
        try tool("mv", "case \"$2\" in */.extract.*) echo 'mv: no' >&2; exit 1 ;; esac; exec /bin/mv \"$@\"")
        XCTAssertThrowsError(try installer.install(offer)) { XCTAssertEqual("\($0)", "mv: no") }
        XCTAssertEqual(try tree(home), installed)
        open()
        XCTAssertTrue(window.isConnected)
    }

    func testTheHostsEnvironmentNamesNothingToDelete() throws {
        ssh.environment["OLD"] = home.appendingPathComponent(".local/share/otherapp").path
        ssh.environment["DEST"] = home.path
        let before = try tree(home)
        ssh.arrives = root.appendingPathComponent("empty")
        try write("", to: root.appendingPathComponent("empty"))
        let offer = try XCTUnwrap(installer.offer(for: RemoteHost(name: "box", host: "box"), system: "Linux x86_64"))
        XCTAssertThrowsError(try installer.install(offer))
        var after = try tree(home)
        for folder in [".local/share/cortland", base] { after[folder] = nil }
        XCTAssertEqual(after, before)
    }

    func testSSHsOwnWordsAreShown() throws {
        open()
        ssh.fails = ProcessResult(terminationStatus: 255, stdout: "", stderr: "Connection closed by 10.0.0.4 port 22\r\n")
        installFails()
        XCTAssertEqual(said.detail, "Connection closed by 10.0.0.4 port 22")
    }

    func testClosingWhileItWorksStopsIt() throws {
        let before = try tree(home)
        downloads.answer = { _, stop in
            let deadline = Date() + 10
            while !stop.isStopped, Date() < deadline { usleep(10_000) }
            throw URLError(.cancelled)
        }
        open()
        window.install()
        waitUntil("it downloads") { downloads.asked.count == 1 }
        XCTAssertEqual(window.state, .installing(.downloading))
        let start = Date()
        window.stopInstalling()
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertEqual(try logged().map { $0["ok"] as? Bool }, [false])
        window.close()
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(ssh.calls.count, 1)
        XCTAssertEqual(try tree(home), before)
        XCTAssertEqual(try tree(cache), [:])
    }

    // MARK: - Updating

    func testVersionsCompareByNumber() {
        for (older, newer) in [("1.9.0", "1.10.0"), ("1.1.0", "1.1.1"), ("1.1.1", "2"), ("1.1", "1.1.1")] {
            XCTAssertTrue(RemotePackage.isOlder(older, than: newer), older)
            XCTAssertFalse(RemotePackage.isOlder(newer, than: older), newer)
        }
        for (a, b) in [("1.1.1", "1.1.1"), ("1.1", "1.1.0"), ("", "1.1.1"), ("1.0.0-rc1", "1.1.1"), ("1..0", "1.1.1"), ("dev", "1.1.1"),
                       ("+1.0", "1.1.1"), ("99999999999999999999", "1.1.1")] {
            XCTAssertFalse(RemotePackage.isOlder(a, than: b), a)
            XCTAssertFalse(RemotePackage.isOlder(b, than: a), a)
        }
    }

    func testAnOlderOneAsksAndNotNowChangesNothing() throws {
        try installEarlier()
        let before = try tree(home)
        open()
        let view = RemoteFailureView()
        view.show(window.state, host: window)
        XCTAssertEqual(view.title.stringValue, "Update cortlandd on box?")
        XCTAssertEqual(view.detail.stringValue, "box has 9.0.0, and this Cortland comes with 9.8.7. "
            + "Your sessions and agents there keep running during the update.")
        XCTAssertEqual(view.always.title, "Always update on this host")
        XCTAssertEqual(view.always.state, .off)
        XCTAssertEqual([view.skipUpdate.title, view.install.title], ["Not now", "Update"])
        XCTAssertEqual([view.always, view.skipUpdate, view.install, view.close, view.retry, view.takeOver, view.alongside, view.details, view.package]
            .map(\.isHidden), [false, false, false, true, true, true, true, true, true])
        XCTAssertTrue(view.install.isPrimary)
        XCTAssertEqual([view.install.keyEquivalent, view.skipUpdate.keyEquivalent], ["", ""], "only a click updates")

        view.onSkipUpdate = { [unowned self] in window.connectWithoutUpdate() }
        view.skipUpdate.performClick(nil)
        waitUntil("it connects") { window.isConnected }
        window.reconnectNow()
        waitUntil("it's back") { window.isConnected }
        XCTAssertEqual(try tree(home), before)
        XCTAssertEqual(downloads.asked, [])
        XCTAssertEqual(try logged().count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))

        open()
        XCTAssertTrue(isAskingToUpdate, "the next window asks again")
    }

    func testTheSameANewerOrAnUnreadableVersionConnects() throws {
        for version in ["9.8.7", "9.10.0", "10.0.0", "dev", "9.0.0-rc1"] {
            try installEarlier(version)
            let before = try tree(home)
            open(alwaysUpdate: true)
            XCTAssertTrue(window.isConnected, version)
            window.connectWithoutUpdate()
            window.install()
            XCTAssertTrue(window.isConnected, version)
            XCTAssertEqual(try tree(home), before, version)
        }
        XCTAssertEqual(downloads.asked, [])
        XCTAssertEqual(notices, [])
    }

    func testAnUpdateHandsOverBeforeItDeletesTheOlderVersions() throws {
        for shell in ["/bin/sh", "/bin/zsh", "/bin/csh", "/bin/dash"] {
            ssh.shell = shell == "/bin/dash" ? "/bin/sh" : shell
            // What runs the script on Debian and Ubuntu.
            if shell == "/bin/dash" { try tool("sh", "exec /bin/dash \"$@\"") }
            try? FileManager.default.removeItem(at: home.appendingPathComponent(base))
            try? FileManager.default.removeItem(at: takeovers)
            for version in ["8.10.0", "9.10.0", "9.0.0"] { try installEarlier(version) }
            for kept in ["shell/cortland.bash", "notes/keep.txt", "9.0.0-mine/keep.txt"] {
                try write("keep", to: home.appendingPathComponent(base + "/" + kept))
            }
            open()
            var states: [RemoteWindow.State] = []
            window.onStateChange = { [unowned self] in states.append(window.state) }
            window.install()
            waitUntil("it connects with \(shell)") { window.isConnected }
            XCTAssertEqual(states.last, .connected)
            XCTAssertTrue(states.contains(.installing(.copying)) && states.contains(.installing(.starting)))

            XCTAssertEqual(try String(contentsOf: takeovers, encoding: .utf8),
                           "9.8.7 --remote-managed 8.10.0 9.0.0 9.0.0-mine 9.10.0 9.8.7 current notes shell\n", "once, with all still there")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path + "/" + base).sorted(),
                           ["9.0.0-mine", "9.10.0", "9.8.7", "current", "notes", "shell"], "a newer version stays too")
            XCTAssertEqual(try tree(home)[base + "/current"], "-> 9.8.7")
            XCTAssertEqual(try tree(home)[base + "/shell/cortland.bash"], "keep")
        }
        let entry = try XCTUnwrap(logged().first)
        XCTAssertEqual([entry["action"], entry["fromVersion"], entry["version"]] as? [String], ["update", "9.0.0", "9.8.7"])
        XCTAssertEqual(entry["ok"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path), "the box wasn't checked")
    }

    func testAnUpdateThatFailsLeavesTheOlderOneAndCanGoOnWithIt() throws {
        try installEarlier()
        let earlier = try tree(home)
        let failing = [
            ("fails", "cortlandd: timed out waiting for takeover\nThe new cortlandd couldn't take over the sessions, so the older one goes on."),
            ("other-build", "cortlandd answered with build other-build after the update, not 9.8.7-build."),
        ]
        for (takeover, reason) in failing {
            open()
            ssh.environment["TAKEOVER"] = takeover
            window.install()
            waitUntil("it fails") { if case .installFailed = failure { true } else { false } }
            XCTAssertEqual(said.title, "Couldn't update cortlandd on box.")
            XCTAssertEqual(said.detail, reason)
            var after = try tree(home)
            for path in after.keys where path.hasPrefix(base + "/9.8.7") { after[path] = nil }
            XCTAssertEqual(after, earlier, "the older version, `current` and no temporary files")

            let view = RemoteFailureView()
            view.show(window.state, host: window)
            XCTAssertEqual([view.retry.title, view.skipUpdate.title], ["Try again", "Connect anyway"])
            XCTAssertEqual([view.retry, view.skipUpdate, view.install, view.always, view.close].map(\.isHidden), [false, false, true, true, true])
            window.connectWithoutUpdate()
            waitUntil("it connects anyway") { window.isConnected }
            ssh.environment["TAKEOVER"] = nil
        }
        XCTAssertEqual(try logged().map { $0["ok"] as? Bool }, [false, false])

        open()
        ssh.environment["TAKEOVER"] = "fails"
        window.install()
        waitUntil("it fails") { if case .installFailed = failure { true } else { false } }
        ssh.environment["TAKEOVER"] = nil
        window.connect()
        waitUntil("Try again updates") { window.isConnected }
        XCTAssertEqual(try tree(home)[base + "/current"], "-> 9.8.7")
        XCTAssertNil(try tree(home)[base + "/9.0.0"])
    }

    func testAlwaysUpdateIsSavedAndUpdatesWithoutAsking() throws {
        try installEarlier()
        open()
        let view = RemoteFailureView()
        view.onInstall = { [unowned self] in window.install(always: $0) }
        view.show(window.state, host: window)
        view.always.performClick(nil)
        view.install.performClick(nil)
        waitUntil("it updates") { window.isConnected }
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), """
        [[remote.hosts]]
        name = "box"
        host = "alice@box"
        always_update = true

        """)

        try installEarlier()
        window.close()
        window = nil
        var asked = false
        let host = RemoteHost.resolve("box", configured: try XCTUnwrap(RemoteConfig.load(config.path)).hosts)
        XCTAssertTrue(host.alwaysUpdate)
        open(alwaysUpdate: host.alwaysUpdate)
        window.onStateChange = { [unowned self] in asked = asked || failure != nil }
        waitUntil("it connects") { window.isConnected }
        XCTAssertFalse(asked)
        XCTAssertEqual(try tree(home)[base + "/current"], "-> 9.8.7")
        XCTAssertEqual(notices, [])
    }

    func testAFileThatCantBeSavedSaysSoAndTheUpdateGoesOn() throws {
        try installEarlier()
        try write("[remote\n", to: config)
        open()
        window.install(always: true)
        waitUntil("it updates") { window.isConnected }
        XCTAssertEqual(notices, ["Couldn't save \u{201C}Always update on this host\u{201D} in config.toml."])
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "[remote\n")
    }

    func testAlwaysUpdateLeavesTheRestOfTheFile() throws {
        let box = RemoteHost(name: "box", host: "alice@box")
        let cases = [
            // In its own entry, after its last key.
            ("# top\n[[remote.hosts]] # one\nhost = \"other\"\n\n[[remote.hosts]]\nname = 'box' # mine\nhost = \"alice@box\" # ssh\n# end\n\n[font]\nsize = 13 # big\n",
             "# top\n[[remote.hosts]] # one\nhost = \"other\"\n\n[[remote.hosts]]\nname = 'box' # mine\nhost = \"alice@box\" # ssh\nalways_update = true\n# end\n\n[font]\nsize = 13 # big\n"),
            ("[[remote.hosts]]\nalways_update = false # for now\nname = \"box\"\nhost = \"alice@box\"\n",
             "[[remote.hosts]]\nalways_update = true # for now\nname = \"box\"\nhost = \"alice@box\"\n"),
            ("[remote]\nhosts = [{ host = \"other\" }, { name = \"box\", host = \"alice@box\" }] # all\n",
             "[remote]\nhosts = [{ host = \"other\" }, { name = \"box\", host = \"alice@box\", always_update = true }] # all\n"),
            // One that the file doesn't have.
            ("# mine\n[remote]\nenabled = false\n\n[[remote.hosts]]\nhost = \"other\"\n",
             "# mine\n[remote]\nenabled = false\n\n[[remote.hosts]]\nhost = \"other\"\n\n[[remote.hosts]]\nname = \"box\"\nhost = \"alice@box\"\nalways_update = true\n"),
            ("[remote]\nhosts = [{ host = \"other\" }]\n",
             "[remote]\nhosts = [{ host = \"other\" }, { name = \"box\", host = \"alice@box\", always_update = true }]\n"),
            ("[remote]\nhosts = []\n", "[remote]\nhosts = [{ name = \"box\", host = \"alice@box\", always_update = true }]\n"),
        ]
        for (before, after) in cases {
            try write(before, to: config)
            for _ in 1...2 {
                XCTAssertTrue(Config.setAlwaysUpdate(on: box, in: config.path), before)
                XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), after)
            }
            let hosts = try XCTUnwrap(RemoteConfig.load(config.path)).hosts
            XCTAssertEqual(RemoteHost.resolve("box", configured: hosts).alwaysUpdate, true)
            XCTAssertEqual(hosts.filter(\.alwaysUpdate).count, 1)
        }

        // A dotfiles link stays a link.
        let real = root.appendingPathComponent("dotfiles.toml")
        try write("# real\n", to: real)
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createSymbolicLink(atPath: config.path, withDestinationPath: real.path)
        XCTAssertTrue(Config.setAlwaysUpdate(on: box, in: config.path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: config.path), real.path)
        XCTAssertTrue(try String(contentsOf: real, encoding: .utf8).hasPrefix("# real\n\n[[remote.hosts]]\n"))
    }

    func testAReconnectNeverUpdates() throws {
        try installEarlier("9.8.7")
        open(alwaysUpdate: true)
        XCTAssertTrue(window.isConnected)
        try installEarlier()
        let before = try tree(home), calls = ssh.calls.count
        var states: [RemoteWindow.State] = []
        window.onStateChange = { [unowned self] in states.append(window.state) }
        for again in [window.reconnectNow, window.connect] {
            again()
            waitUntil("it's back") { window.isConnected }
        }
        window.install()
        XCTAssertEqual(states, [.reconnecting(nil), .connected, .reconnecting(nil), .connected])
        XCTAssertEqual(ssh.calls.count, calls, "it isn't even asked")
        XCTAssertEqual(try tree(home), before)
    }

    func testAPackagesIsNeverTouched() throws {
        let notice = "box's cortlandd is 9.0.0 and comes from a package. Update it with that machine's package manager."
        try installEarlier()
        try tool("cortlandd", cortlandd("9.0.0"))
        let before = try tree(home)
        open(alwaysUpdate: true)
        XCTAssertTrue(window.isConnected)
        XCTAssertEqual(notices, [notice])
        window.reconnectNow()
        waitUntil("it's back") { window.isConnected }
        XCTAssertEqual(notices, [notice], "once")

        // One that `remote_bin` names, too.
        open(remoteBin: tools.path + "/cortlandd", alwaysUpdate: true)
        XCTAssertTrue(window.isConnected)
        XCTAssertEqual(notices, [notice, notice])
        for version in ["9.8.7", "9.10.0", "dev"] {
            try tool("cortlandd", cortlandd(version))
            open(alwaysUpdate: true)
            XCTAssertTrue(window.isConnected)
        }
        XCTAssertEqual(notices.count, 2)
        // Cortland's own isn't a package's.
        open(remoteBin: home.path + "/\(base)/current/cortlandd", alwaysUpdate: true)
        XCTAssertTrue(window.isConnected)
        XCTAssertEqual(notices.count, 2)
        XCTAssertEqual(try tree(home), before)
        XCTAssertEqual(downloads.asked, [])
    }

    func testAnotherProtocolOffersTheUpdate() throws {
        try installEarlier()
        hostProtocol.version = 1
        open()
        XCTAssertTrue(isAskingToUpdate)
        window.connectWithoutUpdate()
        waitUntil("it can't") { if case .otherProtocol = failure { true } else { false } }
        let view = RemoteFailureView()
        view.show(window.state, host: window)
        XCTAssertEqual(view.title.stringValue, "box runs cortlandd protocol 1; this Cortland needs 2.")
        XCTAssertEqual(view.detail.stringValue, "box has 9.0.0, and this Cortland comes with 9.8.7. "
            + "Your sessions and agents there keep running during the update.")
        XCTAssertEqual([view.install, view.close, view.always, view.skipUpdate, view.details].map(\.isHidden), [false, false, false, true, true])
        XCTAssertEqual(view.install.title, "Update")
        hostProtocol.version = DaemonProtocol.protocolVersion
        window.install()
        waitUntil("it updates") { window.isConnected }
        XCTAssertEqual(try tree(home)[base + "/current"], "-> 9.8.7")

        hostProtocol.version = 1
        open()
        XCTAssertEqual(failure, .otherProtocol(1), "nothing newer to offer")
        XCTAssertEqual(said.detail, "Update Cortland on box.")
    }

    // MARK: - Removing

    /// The pinned version, running, with a window's bridge beside it.
    private func installRunning() throws {
        try installEarlier("9.8.7")
        let bin = try XCTUnwrap(realpath(home.path + "/\(base)/current/cortlandd", nil).map { path in
            defer { free(path) }
            return String(cString: path)
        })
        for (pid, arguments) in [("4242", ["--socket", "s", "--remote-managed"]), ("4343", ["--bridge", "--remote-managed"])] {
            try? FileManager.default.removeItem(at: processes.appendingPathComponent(pid))
            try write(([bin] + arguments).map { $0 + "\0" }.joined(), to: processes.appendingPathComponent(pid + "/cmdline"))
            try FileManager.default.createSymbolicLink(atPath: processes.path + "/\(pid)/exe", withDestinationPath: bin)
        }
        try? FileManager.default.removeItem(at: stops)
    }

    private var asked: [Int?] = []
    private var problems: [String] = []
    private var removals = 0

    /// Chooses Remove, and answers the question.
    private func askToRemove(_ answer: Bool, line: UInt = #line) {
        let before = asked.count
        window.onAskToRemove = { [unowned self] sessions, reply in
            asked.append(sessions)
            reply(answer)
        }
        window.onRemoveFailed = { [unowned self] in problems.append($0) }
        window.onRemoved = { [unowned self] in removals += 1 }
        XCTAssertTrue(window.canRemove, line: line)
        window.askToRemove()
        waitUntil("it asks", line: line) { asked.count > before }
    }

    func testRemoveAsksWithTheHostsCountAndCancelChangesNothing() throws {
        try installRunning()
        let before = try tree(home)
        open()
        var states: [RemoteWindow.State] = []
        window.onStateChange = { [unowned self] in states.append(window.state) }
        let connected = connections.count
        for count in ["3", "1", "0", "", "cortlandd: no"] {
            ssh.environment["SESSIONS"] = count
            askToRemove(false)
        }
        XCTAssertEqual(asked, [3, 1, 0, nil, nil])
        XCTAssertEqual(states, [])
        XCTAssertEqual(connections.count, connected)
        XCTAssertEqual(try tree(home), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stops.path))
        XCTAssertEqual(try logged().count, 0)

        let then = "\n\nIt deletes ~/.local/share/cortland/remote/ on box and nothing else."
        XCTAssertEqual([3, 1, 0, nil].map(window.removalText), [
            "This stops the 3 sessions running there, and any agents in them. You can't undo that." + then,
            "This stops the session running there, and any agent in it. You can't undo that." + then,
            "Nothing is running there." + then,
            "This stops every session running there, and any agents in them. You can't undo that." + then,
        ])
        let alert = MainWindowController.removalAlert(for: window, sessions: 3)
        XCTAssertEqual(alert.messageText, "Remove cortlandd from box?")
        XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Remove"])
        XCTAssertEqual(alert.buttons.map(\.hasDestructiveAction), [false, true])
        alert.layout()
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "", "Return doesn't remove")
    }

    func testRemoveStopsItThenDeletesOnlyItsFolder() throws {
        let before = try tree(home)
        for (count, shell) in ["/bin/sh", "/bin/zsh", "/bin/csh", "/bin/dash"].enumerated() {
            ssh.shell = shell == "/bin/dash" ? "/bin/sh" : shell
            if shell == "/bin/dash" { try tool("sh", "exec /bin/dash \"$@\"") }
            try installRunning()
            try write("keep", to: home.appendingPathComponent(base + "/shell/cortland.bash"))
            let beside = home.appendingPathComponent(".local/share/cortland/mine.txt")
            let hasFileBeside = count == 0
            if hasFileBeside { try write("keep", to: beside) }
            open()
            askToRemove(true)
            waitUntil("it's removed with \(shell)") { removals == count + 1 }

            XCTAssertEqual(try String(contentsOf: stops, encoding: .utf8), "9.8.7 current shell\n", "once, with all still there")
            var after = try tree(home)
            if hasFileBeside {
                XCTAssertEqual(after.removeValue(forKey: ".local/share/cortland/mine.txt"), "keep")
                XCTAssertNotNil(after.removeValue(forKey: ".local/share/cortland"))
                try FileManager.default.removeItem(at: beside.deletingLastPathComponent())
            }
            XCTAssertEqual(after, before, shell)

            // Nothing connects any more.
            let (calls, connected) = (ssh.calls.count, connections.count)
            for again in [window.reconnectNow, window.connect, window.checkConnection, window.askToRemove] { again() }
            RunLoop.main.run(until: Date() + 0.2)
            XCTAssertEqual([ssh.calls.count, connections.count], [calls, connected])
            XCTAssertFalse(window.canRemove)
        }
        XCTAssertEqual(problems, [])
        let entries = try logged()
        XCTAssertEqual(entries.count, 4, "one line each")
        XCTAssertNotNil(entries[0]["ts"])
        XCTAssertEqual(entries[0].filter { $0.key != "ts" } as NSDictionary, [
            "action": "uninstall", "host": "box", "ok": true, "version": "9.8.7", "remotePath": "~/.local/share/cortland/remote",
        ] as NSDictionary)
    }

    func testOneThatWontStopKeepsItsFolderAndTheWindowConnectsAgain() throws {
        try tool("sleep", "exit 0")
        try installRunning()
        let before = try tree(home)
        open()
        ssh.environment["STOP"] = "fails"
        var states: [RemoteWindow.State] = []
        window.onStateChange = { [unowned self] in states.append(window.state) }
        askToRemove(true)
        waitUntil("it fails") { problems.count == 1 }
        XCTAssertEqual(problems, ["cortlandd didn't stop, so nothing was deleted."])
        waitUntil("it connects again") { window.isConnected }
        XCTAssertEqual(states, [.removing, .reconnecting(nil), .connected])
        XCTAssertEqual(try tree(home), before)
        XCTAssertEqual(removals, 0)
        let entry = try XCTUnwrap(logged().first)
        XCTAssertEqual([entry["action"], entry["error"]] as? [String], ["uninstall", "cortlandd didn't stop, so nothing was deleted."])
        XCTAssertEqual(try logged().count, 1)

        ssh.environment["STOP"] = nil
        askToRemove(true)
        waitUntil("it can be tried again") { removals == 1 }
    }

    func testNothingConnectsWhileItsRemoved() throws {
        try installRunning()
        let gate = root.appendingPathComponent("gate")
        try tool("rm", "case \"$*\" in *share/cortland/remote) while [ ! -e '\(gate.path)' ]; do /bin/sleep 0.05; done ;; esac; exec /bin/rm \"$@\"")
        open()
        window.retryDelays = [0.05]
        let works = window.transportCommand
        window.transportCommand = { [connections] _ in
            connections.count += 1
            return ["/usr/bin/false"]
        }
        window.reconnectNow()
        let tried = connections.count
        waitUntil("it goes on trying") { connections.count > tried + 2 }
        window.transportCommand = works
        askToRemove(true)
        XCTAssertEqual(window.state, .removing)
        // One that was starting then has been refused by now.
        RunLoop.main.run(until: Date() + 0.2)
        let connected = connections.count
        for again in [window.reconnectNow, window.connect, window.checkConnection, window.askToRemove, window.takeOver, window.connectWithoutUpdate] { again() }
        window.install()
        RunLoop.main.run(until: Date() + 0.4)
        XCTAssertEqual(window.state, .removing)
        XCTAssertEqual(connections.count, connected)
        let view = RemoteFailureView()
        view.show(window.state, host: window)
        XCTAssertEqual(view.title.stringValue, "Removing cortlandd from box…")
        XCTAssertTrue(view.close.isHiddenOrHasHiddenAncestor)
        try write("", to: gate)
        waitUntil("it's removed") { removals == 1 }
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(connections.count, connected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path + "/" + base))
    }

    func testAFailedRemovalPutsBackACardOrAPause() throws {
        try installRunning()
        try installEarlier()
        open()
        XCTAssertTrue(isAskingToUpdate)
        let card = window.state
        let works = ssh.environment
        try tool("rm", "case \"$*\" in *share/cortland/remote) echo 'rm: Permission denied' >&2; exit 1 ;; esac; exec /bin/rm \"$@\"")
        askToRemove(true)
        waitUntil("it fails") { problems == ["rm: Permission denied"] }
        XCTAssertEqual(window.state, card)

        try installEarlier("9.8.7")
        open()
        window.displaced(by: "desk")
        let pause = window.state
        askToRemove(true)
        waitUntil("it fails again") { problems.count == 2 }
        XCTAssertEqual(window.state, pause)

        // The host can't be asked: nothing is removed, or logged.
        let lines = try logged().count
        ssh.fails = ProcessResult(terminationStatus: 255, stdout: "", stderr: "Connection refused\n")
        window.askToRemove()
        waitUntil("it says why") { problems.last == "Connection refused" }
        XCTAssertEqual(window.state, pause)
        XCTAssertEqual(try logged().count, lines)
        XCTAssertEqual(ssh.environment, works)
    }

    func testOnlyCortlandsOwnHasRemove() throws {
        func titles() -> [String] {
            let pill = RemoteHostPill(name: "box")
            pill.show(.connected, canRemove: true)
            pill.show(window.state, canRemove: window.canRemove)
            RemoteWindow.current = window
            defer { RemoteWindow.current = nil }
            let palette = PaletteCommandRegistry(host: PaletteHost()).paletteActions().map(\.title)
            return (pill.menu?.items.map(\.title) ?? []) + palette.filter { $0.hasPrefix("Remove cortlandd") }
        }
        let remove = "Remove cortlandd from box…"
        try installRunning()
        open()
        XCTAssertEqual(titles(), ["Reconnect Now", remove, remove])
        let pill = RemoteHostPill(name: "box")
        var clicks = 0
        pill.onRemove = { clicks += 1 }
        pill.show(window.state, canRemove: true)
        pill.menu?.performActionForItem(at: 1)
        XCTAssertEqual(clicks, 1)

        // A package's that has come since is what runs there now.
        try tool("cortlandd", cortlandd("9.8.7"))
        let before = try tree(home)
        window.onRemoveFailed = { [unowned self] in problems.append($0) }
        window.askToRemove()
        waitUntil("it says so") { problems == ["box no longer runs the cortlandd that Cortland installed."] }

        open()
        XCTAssertTrue(window.isConnected)
        XCTAssertEqual(titles(), ["Reconnect Now"])
        for bin in [tools.path + "/cortlandd", home.path + "/\(base)/current/cortlandd"] {
            open(remoteBin: bin)
            XCTAssertTrue(window.isConnected)
            XCTAssertEqual(titles(), ["Reconnect Now"])
            let calls = ssh.calls.count
            window.askToRemove()
            XCTAssertEqual(ssh.calls.count, calls)
        }
        XCTAssertEqual(try tree(home), before)

        // One that has just been installed has it.
        try FileManager.default.removeItem(at: tools.appendingPathComponent("cortlandd"))
        try FileManager.default.removeItem(at: home.appendingPathComponent(base))
        open()
        XCTAssertEqual(titles(), ["Reconnect Now"])
        window.install()
        waitUntil("it installs") { window.isConnected }
        XCTAssertEqual(titles(), ["Reconnect Now", remove, remove])
    }

    func testRemovalRefusesAnEmptyOrRootHome() throws {
        try installRunning()
        let before = try tree(home)
        for home in ["", "/"] {
            ssh.environment["HOME"] = home
            XCTAssertThrowsError(try installer.remove(.init(version: "9.8.7"), from: RemoteHost(name: "box", host: "box"))) {
                XCTAssertEqual("\($0)", "Refusing to run with empty or root HOME")
            }
        }
        XCTAssertEqual(try tree(home), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stops.path))
        XCTAssertEqual(try logged().map { $0["ok"] as? Bool }, [false, false])
    }

    func testAProgramIsStoppedFromAnotherThread() throws {
        let stop = ProcessStop(), start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { stop.stop() }
        let sleep = URL(fileURLWithPath: "/bin/sleep")
        let result = try ProcessRunner.shared.run(executableURL: sleep, arguments: ["30"], currentDirectoryURL: nil,
                                                  environment: nil, timeout: 30, input: nil, stop: stop)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertThrowsError(try ProcessRunner.shared.run(executableURL: sleep, arguments: ["30"], currentDirectoryURL: nil,
                                                          environment: nil, timeout: 30, input: nil, stop: stop))
    }
}
