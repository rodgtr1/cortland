import Cocoa
import CortlandCore
import XCTest
@testable import Cortland
@testable import cortland_api

/// Stands in for launchd: loads a plist, runs a real server with a stand-in for
/// Tailscale as its cortland-api, and answers `launchctl` as macOS 27's does.
final class FakeLaunchd: @unchecked Sendable {
    private let lock = NSLock()
    private let home: String
    /// Set only before it's turned on.
    var port = freePort()
    let tailscale = FakeTailscale()

    private var _calls: [String] = []
    private var _started: [String] = []
    private var _failing: [String: String] = [:]
    private var _build = "1"
    private var program: String?
    private var pid: Int32 = 40_000
    private var isRunning = false
    private var ended = "(never exited)"
    /// How many more looks find the job after bootout.
    private var lingering = 0
    @MainActor private var server: ApiServer?

    init(home: String) { self.home = home }

    /// Each subcommand but `print`.
    var calls: [String] { lock.withLock { _calls } }
    /// The program and build of each process started.
    var started: [String] { lock.withLock { _started } }
    /// What each subcommand fails with.
    var failing: [String: String] {
        get { lock.withLock { _failing } }
        set { lock.withLock { _failing = newValue } }
    }
    /// The build of the app that's on disk now.
    var build: String {
        get { lock.withLock { _build } }
        set { lock.withLock { _build = newValue } }
    }
    var isLoaded: Bool { lock.withLock { program != nil } }

    var run: @Sendable ([String]) -> (status: Int32, output: String) {
        { [self] arguments in lock.withLock { answer(arguments) } }
    }

    private func answer(_ arguments: [String]) -> (status: Int32, output: String) {
        let service = "gui/\(getuid())/app.cortland.terminal.api"
        if arguments[0] != "print" { _calls.append(arguments[0]) }
        if let message = _failing[arguments[0]] { return (5, message + "\nTry re-running the command as root for richer errors.\n") }
        switch arguments[0] {
        case "print":
            XCTAssertEqual(arguments, ["print", service])
            if lingering > 0 {
                lingering -= 1
                if lingering == 0 { program = nil }
            }
            guard program != nil else { return (113, "Bad request.\nCould not find service\n") }
            let process = isRunning ? "\tpid = \(pid)\n" : ""
            return (0, "\(service) = {\n\tstate = running\n\tnested = {\n\t\tpid = 1\n\t}\n\(process)\tlast exit code = \(ended)\n}\n")
        case "bootstrap":
            XCTAssertEqual(Array(arguments.dropLast()), ["bootstrap", "gui/\(getuid())"])
            guard program == nil else { return (5, "Bootstrap failed: 5: Input/output error\n") }
            let plist = NSDictionary(contentsOfFile: arguments[2])
            XCTAssertEqual(plist?["RunAtLoad"] as? Bool, true)
            XCTAssertEqual(plist?["KeepAlive"] as? Bool, true)
            XCTAssertGreaterThan(plist?["ThrottleInterval"] as? Int ?? 0, 0)
            program = (plist?["ProgramArguments"] as? [String])?.first
            start()
            return (0, "")
        case "bootout":
            XCTAssertEqual(arguments, ["bootout", service])
            guard program != nil else { return (3, "Boot-out failed: 3: No such process\n") }
            stop()
            lingering = 3
            return (EINPROGRESS, "Boot-out failed: 36: Operation now in progress\n")
        default:
            XCTFail("launchctl \(arguments)")
            return (1, "")
        }
    }

    private func start() {
        (pid, isRunning) = (pid + 1, true)
        _started.append("\(program ?? "") \(_build)")
        let (pid, build, home, port, tailscale) = (pid, _build, home, port, tailscale)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                var options = ServerOptions(home: home, environment: ["HOME": home])
                options.tailscale = tailscale.run
                options.endpoint = { _ in ("127.0.0.1", port) }
                options.lookInterval = 0.05
                options.report = { RemoteReport(pid: pid, build: build, state: $0).write(RemoteReport.path(home: home)) }
                let server = ApiServer(options)
                XCTAssertTrue(server.start())
                self.server = server
            }
        }
    }

    private func stop() {
        isRunning = false
        DispatchQueue.main.async { MainActor.assumeIsolated { self.stopServer() } }
    }

    @MainActor func stopServer() {
        server?.stop()
        server = nil
    }

    /// The process ends, and launchd waits before the next.
    func die(_ how: String) {
        lock.withLock {
            ended = how
            stop()
        }
    }
}

/// Preferences > Remote, and the launchd agent behind its switch.
@MainActor
final class RemoteAgentTests: XCTestCase {
    private var home = ""
    private var launchd: FakeLaunchd!
    private var agent: RemoteAgent!
    private var preferences: PreferencesWindowController?
    private var remotePage: RemotePreferencesPane?
    private var configPath: String { home + "/config.toml" }
    private var plist: String { home + "/Library/LaunchAgents/app.cortland.terminal.api.plist" }
    private let app = "/Applications/Cortland.app/Contents/MacOS/cortland-api"
    private let url = "http://mac.tailnet.ts.net:8443"

    override func setUp() async throws {
        home = NSTemporaryDirectory() + "remote-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        try write("")
        launchd = FakeLaunchd(home: home)
        launchd.tailscale.status = Self.up()
        agent = launch(app, build: "1")
    }

    override func tearDown() async throws {
        preferences?.close()
        launchd.stopServer()
        try? FileManager.default.removeItem(atPath: home)
    }

    // MARK: - Helpers

    private static func up() -> FakeTailscale.Reply {
        .success(Data(#"{"BackendState":"Running","Self":{"UserID":7,"DNSName":"mac.tailnet.ts.net.","TailscaleIPs":["100.64.0.5"]},"User":{}}"#.utf8))
    }

    /// Cortland, as it starts from that path.
    private func launch(_ helper: String, build: String) -> RemoteAgent {
        launchd.build = build
        return RemoteAgent(RemoteService(home: home, helper: helper, build: build, launchctl: launchd.run))
    }

    private func write(_ config: String) throws { try config.write(toFile: configPath, atomically: true, encoding: .utf8) }
    private func readConfig() throws -> String { try String(contentsOfFile: configPath, encoding: .utf8) }
    private var program: String? { (NSDictionary(contentsOfFile: plist)?["ProgramArguments"] as? [String])?.first }
    private var isListening: Bool { ApiClient(port: launchd.port).map { $0.hangUp() } != nil }

    private func eventually(_ what: String, line: UInt = #line, _ isTrue: () -> Bool) async {
        let deadline = Date() + 10
        while !isTrue() {
            guard Date() < deadline else { return XCTFail("never: \(what); \(String(describing: agent.state))", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func apply(_ enabled: Bool, launching: Bool = false, line: UInt = #line) async {
        agent.apply(enabled, launching: launching)
        await eventually("done", line: line) { !agent.isChanging }
    }

    private func shows(_ text: String, line: UInt = #line) async {
        await eventually(text, line: line) {
            agent.refresh()
            return !agent.isChanging && agent.state?.line == text
        }
    }

    /// The Remote page, open.
    private func openPage() throws -> NSView {
        let preferences = PreferencesWindowController(config: Config.load(from: configPath), remoteAgent: agent)
        preferences.configPath = configPath
        self.preferences = preferences
        let tabs = try XCTUnwrap(preferences.window?.contentViewController as? NSTabViewController)
        let page = try XCTUnwrap(tabs.tabViewItems.first { $0.label == "Remote" }?.viewController)
        remotePage = page as? RemotePreferencesPane
        page.viewWillAppear()
        addTeardownBlock { @MainActor in page.viewWillDisappear() }
        return page.view
    }

    private func enable(_ page: NSView) throws -> NSButton {
        try XCTUnwrap(SidebarPanelFixtures.all(page, NSButton.self).first { $0.title == "Enable remote API" })
    }

    private func says(_ page: NSView, _ text: String) -> Bool {
        SidebarPanelFixtures.all(page, NSTextField.self).contains { $0.stringValue == text }
    }

    // MARK: - On and off

    func testOnOffAndOnAgain() async throws {
        let other = home + "/Library/LaunchAgents/com.example.other.plist"
        try FileManager.default.createDirectory(atPath: (other as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "theirs".write(toFile: other, atomically: true, encoding: .utf8)

        let page = try openPage(), checkbox = try enable(page)
        await eventually("off") { says(page, "Off") }
        XCTAssertEqual(checkbox.state, .off)
        for _ in 1...2 {
            checkbox.performClick(nil)
            XCTAssertFalse(checkbox.isEnabled, "while it changes")
            await eventually("running") { says(page, "Running at \(url)") }
            XCTAssertEqual(checkbox.state, .on)
            XCTAssertTrue(checkbox.isEnabled)
            XCTAssertTrue(Config.load(from: configPath).remoteEnabled)
            XCTAssertEqual(program, app)
            XCTAssertTrue(isListening)

            checkbox.performClick(nil)
            await eventually("off") { says(page, "Off") }
            XCTAssertEqual(checkbox.state, .off)
            XCTAssertFalse(Config.load(from: configPath).remoteEnabled)
            XCTAssertFalse(launchd.isLoaded)
            XCTAssertFalse(FileManager.default.fileExists(atPath: plist))
            await eventually("nothing listens") { !isListening }
        }
        XCTAssertEqual(launchd.calls, ["bootstrap", "bootout", "bootstrap", "bootout"])
        XCTAssertEqual(try String(contentsOfFile: other, encoding: .utf8), "theirs")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: (other as NSString).deletingLastPathComponent), ["com.example.other.plist"])
    }

    func testOffWhileTailscaleIsStopped() async throws {
        launchd.tailscale.status = FakeTailscale.stopped
        await apply(true)
        await shows("Waiting for Tailscale: open the Tailscale app and connect")
        XCTAssertEqual(agent.state?.isOn, true)
        XCTAssertFalse(isListening)
        await apply(false)
        XCTAssertEqual(agent.state, RemoteState(isOn: false, line: "Off"))
        XCTAssertFalse(launchd.isLoaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist))

        launchd.tailscale.status = Self.up()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(isListening)
    }

    /// What Cortland does each time it loads config.toml.
    func testTheConfigEditedByHand() async throws {
        func load(_ text: String) async throws {
            try write(text)
            await apply(Config.load(from: configPath).remoteEnabled)
        }
        try await load("[font]\nsize = 13\n")
        XCTAssertEqual(launchd.calls, [])
        try await load("[remote]\nenabled = true\n")
        await shows("Running at \(url)")
        try await load("[remote]\nenabled = true\nallowed_logins = [\"alice@example.com\"]\n")
        XCTAssertEqual(launchd.calls, ["bootstrap"], "it's on already")
        try await load("[remote]\nenabled = false\n")
        XCTAssertEqual(launchd.calls, ["bootstrap", "bootout"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist))
        try await load("")
        XCTAssertEqual(launchd.calls, ["bootstrap", "bootout"])
    }

    func testAnEditWhileItsChangingCountsLast() async {
        agent.apply(true)
        agent.apply(true)
        agent.apply(false)
        await eventually("off again") { !agent.isChanging && !launchd.isLoaded && launchd.calls.count == 2 }
        XCTAssertEqual(launchd.calls, ["bootstrap", "bootout"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist))
    }

    // MARK: - At launch

    func testTheAppMoved() async {
        await apply(true, launching: true)
        await shows("Running at \(url)")
        let moved = "/Users/me/My Apps/Cortland.app/Contents/MacOS/cortland-api"
        agent = launch(moved, build: "1")
        await apply(true, launching: true)
        await shows("Running at \(url)")
        XCTAssertEqual(program, moved)
        XCTAssertEqual(launchd.started, [app + " 1", moved + " 1"])
    }

    func testTheAppUpdated() async {
        await apply(true, launching: true)
        await shows("Running at \(url)")
        agent = launch(app, build: "2")
        await apply(true, launching: true)
        await shows("Running at \(url)")
        XCTAssertEqual(launchd.started, [app + " 1", app + " 2"])

        // Not again, at the next launch or load of the config.
        agent = launch(app, build: "2")
        await apply(true, launching: true)
        await apply(true)
        XCTAssertEqual(launchd.started, [app + " 1", app + " 2"])
        XCTAssertEqual(launchd.calls, ["bootstrap", "bootout", "bootstrap"])
    }

    func testTurnedOffWhileCortlandWasQuit() async throws {
        await apply(true)
        agent = launch(app, build: "1")
        await apply(false, launching: true)
        XCTAssertFalse(launchd.isLoaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist))
    }

    func testAnAgentUnloadedElsewhereIsLoadedAgain() async {
        await apply(true)
        _ = launchd.run(["bootout", "gui/\(getuid())/app.cortland.terminal.api"])
        await shows("Off")
        XCTAssertEqual(agent.state?.isOn, false)
        await apply(true, launching: true)
        await shows("Running at \(url)")
    }

    // MARK: - launchctl failing

    func testTurningItOnFails() async throws {
        let page = try openPage(), checkbox = try enable(page)
        await eventually("off") { says(page, "Off") }
        for failing in [["bootstrap": "Bootstrap failed: 5: Input/output error"],
                        ["print": "Bootstrap failed: 5: Input/output error"]] {
            launchd.failing = failing
            checkbox.performClick(nil)
            let line = "Couldn't start: launchctl: Bootstrap failed: 5: Input/output error"
            await eventually("fails") { !agent.isChanging && says(page, line) }
            XCTAssertEqual(checkbox.state, .off)
            XCTAssertTrue(checkbox.isEnabled)
            XCTAssertFalse(Config.load(from: configPath).remoteEnabled)
            XCTAssertFalse(launchd.isLoaded)
            XCTAssertFalse(FileManager.default.fileExists(atPath: plist))
            // Cortland then loads the config it changed.
            await apply(false)
            if failing["print"] == nil { XCTAssertTrue(says(page, line), "it stays") }
        }

        launchd.failing = [:]
        checkbox.performClick(nil)
        await eventually("running") { says(page, "Running at \(url)") }
        XCTAssertEqual(checkbox.state, .on)
        XCTAssertTrue(Config.load(from: configPath).remoteEnabled)
    }

    func testTurningItOffFails() async throws {
        await apply(true)
        try write("[remote]\nenabled = true\n")
        let page = try openPage(), checkbox = try enable(page)
        await eventually("running") { says(page, "Running at \(url)") }
        launchd.failing = ["bootout": "Boot-out failed: 1: Operation not permitted"]
        checkbox.performClick(nil)
        await eventually("fails") { says(page, "Couldn't turn off: launchctl: Boot-out failed: 1: Operation not permitted") }
        XCTAssertEqual(checkbox.state, .on)
        XCTAssertTrue(Config.load(from: configPath).remoteEnabled)
        XCTAssertTrue(launchd.isLoaded)
        XCTAssertTrue(isListening)
        XCTAssertEqual(program, app, "its file is left")

        launchd.failing = [:]
        checkbox.performClick(nil)
        await eventually("off") { says(page, "Off") }
        XCTAssertEqual(checkbox.state, .off)
        XCTAssertFalse(launchd.isLoaded)
    }

    /// At launch, the config still says what the person wants.
    func testAFailureAtLaunchLeavesTheConfig() async throws {
        try write("[remote]\nenabled = true\n")
        launchd.failing = ["bootstrap": "Bootstrap failed: 5: Input/output error"]
        await apply(true, launching: true)
        let page = try openPage(), checkbox = try enable(page)
        await eventually("says so") { says(page, "Couldn't start: launchctl: Bootstrap failed: 5: Input/output error") }
        XCTAssertEqual(checkbox.state, .off)
        XCTAssertEqual(try readConfig(), "[remote]\nenabled = true\n")
    }

    // MARK: - The status line

    func testEachStatusLine() async throws {
        XCTAssertNil(agent.state)
        await shows("Off")
        launchd.tailscale.status = .failure(.notInstalled)
        await apply(true)
        await shows("Tailscale isn't installed")
        XCTAssertEqual(agent.state?.isOn, true)
        launchd.tailscale.status = FakeTailscale.stopped
        await shows("Waiting for Tailscale: open the Tailscale app and connect")
        launchd.tailscale.status = Self.up()
        await shows("Running at \(url)")
        XCTAssertEqual(agent.state?.url, url)
        // No name: MagicDNS is off.
        launchd.tailscale.status = FakeTailscale.up()
        await shows("Running at http://100.64.0.5:8443")
        launchd.die("1")
        await shows("Couldn't start: cortland-api stopped (exit code 1)")
        XCTAssertNil(agent.state?.url)
        RemoteReport(pid: 1, build: "1", state: .failed(why: "can't read or create the token")).write(RemoteReport.path(home: home))
        await shows("Couldn't start: can't read or create the token")
    }

    func testThePortIsTaken() async throws {
        let (port, taken) = listenOnLoopback()
        defer { close(taken) }
        launchd.port = port
        await apply(true)
        await shows("Couldn't start: port \(port) is taken")
        XCTAssertEqual(agent.state?.isOn, true, "it tries again")
    }

    func testAReportFromAnotherProcessIsNotShown() {
        let report = RemoteReport(pid: 7, build: "1", state: .running(url: url))
        XCTAssertEqual(RemoteState(job: .init(pid: 8), report: report), RemoteState(isOn: true, line: "Starting…"))
        XCTAssertEqual(RemoteState(job: .init(), report: report), RemoteState(isOn: true, line: "Starting…"))
        XCTAssertEqual(RemoteState(job: nil, report: report), RemoteState(isOn: false, line: "Off"))
    }

    // MARK: - The page

    func testCopyingTheAddressAndThePairingCommand() async throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("cortland-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let helper = "/Users/me/My Apps/Cortland.app/Contents/MacOS/cortland-api"
        agent = launch(helper, build: "1")
        let page = try openPage(), checkbox = try enable(page)
        remotePage?.pasteboard = pasteboard
        let command = "'\(helper)' --print-token"
        XCTAssertTrue(says(page, command))
        XCTAssertEqual(RemotePreferencesPane.pairCommand(helper: app), app + " --print-token")
        let copies = SidebarPanelFixtures.all(page, NSButton.self).filter { $0.title == "Copy" }
        XCTAssertEqual(copies.map(\.isHidden), [true, false])
        copies[1].performClick(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), command)

        checkbox.performClick(nil)
        await eventually("running") { says(page, "Running at \(url)") }
        XCTAssertFalse(copies[0].isHidden)
        copies[0].performClick(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), url)
    }

    func testTheListsAreSaved() throws {
        try write("[remote]\nallowed_logins = [\"alice@example.com\"]\n# mine\nbundle_dir = \"/x\"\n")
        let page = try openPage()
        let fields = SidebarPanelFixtures.all(page, NSTextField.self).filter(\.isEditable)
        XCTAssertEqual(fields.map(\.stringValue), ["alice@example.com", ""])
        XCTAssertEqual(fields.map(\.placeholderString), ["Empty = this machine's Tailscale owner", "e.g. https://homelab.example.ts.net"])

        // Left as it was, it doesn't undo an edit of the file.
        try write("[remote]\nallowed_logins = [\"bob@example.com\"]\n# mine\nbundle_dir = \"/x\"\n")
        fields[0].sendAction(fields[0].action, to: fields[0].target)
        XCTAssertEqual(Config.load(from: configPath).remote?.allowedLogins, ["bob@example.com"])

        fields[0].stringValue = "alice@example.com, carol@example.com"
        fields[0].sendAction(fields[0].action, to: fields[0].target)
        fields[1].stringValue = "https://pwa.tailnet.ts.net"
        fields[1].sendAction(fields[1].action, to: fields[1].target)
        let remote = try XCTUnwrap(Config.load(from: configPath).remote)
        XCTAssertEqual(remote.allowedLogins, ["alice@example.com", "carol@example.com"])
        XCTAssertEqual(remote.allowedOrigins, ["https://pwa.tailnet.ts.net"])
        XCTAssertEqual(RemoteConfig.load(configPath), remote, "cortland-api reads the same")
        XCTAssertTrue(try readConfig().contains("# mine\nbundle_dir = \"/x\"\n"))
    }

    // MARK: - Where it can't

    func testADevelopmentBuildNeverInstallsIt() async throws {
        let why = "This is a development build, run from outside Cortland.app, so it can't start the remote API"
        XCTAssertEqual(RemoteService.current().unavailable, why, "these tests are one")
        let folder = home + "/Cortland.app/Contents/MacOS"
        XCTAssertEqual(RemoteService.unavailable(folder: folder, homes: [home, home], accountHome: home), why, "no helper")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder + "/cortland-api", contents: nil, attributes: [.posixPermissions: 0o755])
        XCTAssertNil(RemoteService.unavailable(folder: folder, homes: [home, home], accountHome: home))
        XCTAssertEqual(RemoteService.unavailable(folder: folder, homes: [home, "/Users/me"], accountHome: "/Users/me"),
                       "This Cortland uses another home folder, so it can't start the remote API")

        var service = agent.service
        service.unavailable = why
        service.launchctl = { arguments in
            XCTFail("launchctl \(arguments)")
            return (1, "")
        }
        agent = RemoteAgent(service)
        agent.apply(true, launching: true)
        agent.apply(false)
        let page = try openPage()
        XCTAssertTrue(says(page, why))
        XCTAssertFalse(try enable(page).isEnabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist))
    }
}
