import CortlandCore
import CortlandDaemonProtocol
import Foundation

/// The launchd user agent that runs the app's cortland-api at login, again if
/// it dies, and with Cortland quit. These calls block, so never on the main
/// thread; `RemoteAgent` makes them.
nonisolated struct RemoteService: Sendable {
    struct Failure: Error, Equatable {
        var why: String
        init(_ why: String) { self.why = why }
    }

    /// What launchd says of the agent it has loaded.
    struct Job: Equatable {
        /// Nil between tries.
        var pid: Int32?
        /// How it last ended, if not well.
        var ended: String?
    }

    static let label = RemoteReport.agent

    var home: String
    /// The cortland-api beside the app's executable.
    var helper: String
    /// This app's `DaemonBuild.id`.
    var build: String
    /// Why this Cortland can't have the agent, if it can't.
    var unavailable: String?
    /// Runs `launchctl` with these arguments: its exit status, and what it said.
    var launchctl: @Sendable ([String]) -> (status: Int32, output: String)

    private var domain: String { "gui/\(getuid())" }
    var plistPath: String { home + "/Library/LaunchAgents/\(Self.label).plist" }

    static func current() -> RemoteService {
        let folder = Bundle.main.executableURL?.deletingLastPathComponent().path ?? ""
        let home = NSHomeDirectory()
        // NSHomeDirectory() doesn't follow $HOME, which a development build is given.
        let given = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home
        let accountHome = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? home
        return RemoteService(
            home: home,
            helper: folder + "/cortland-api",
            build: DaemonBuild.id(environment: [:]),
            unavailable: unavailable(folder: folder, homes: [home, given], accountHome: accountHome),
            launchctl: runLaunchctl
        )
    }

    static func unavailable(folder: String, homes: [String], accountHome: String) -> String? {
        if !folder.hasSuffix(".app/Contents/MacOS") || !FileManager.default.isExecutableFile(atPath: folder + "/cortland-api") {
            return "This is a development build, run from outside Cortland.app, so it can't start the remote API"
        }
        // launchd has one such agent for the whole account: the real home's.
        func real(_ path: String) -> URL { URL(fileURLWithPath: path).resolvingSymlinksInPath() }
        if homes.contains(where: { real($0) != real(accountHome) }) {
            return "This Cortland uses another home folder, so it can't start the remote API"
        }
        return nil
    }

    private static let runLaunchctl: @Sendable ([String]) -> (status: Int32, output: String) = { arguments in
        do {
            let result = try ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/bin/launchctl"), arguments: arguments,
                                                      currentDirectoryURL: nil, environment: nil, timeout: 30)
            return (result.terminationStatus, result.succeeded ? result.stdout : result.stderr)
        } catch {
            return (-1, "launchctl can't be run")
        }
    }

    // MARK: - What's there

    /// Nil if launchd hasn't loaded it.
    func job() throws -> Job? {
        let (status, output) = launchctl(["print", "\(domain)/\(Self.label)"])
        if status == 113 { return nil }  // "Could not find service"
        guard status == 0 else { throw Self.failure(status, output) }
        // The agent's own lines have one tab; what's nested has more.
        func value(_ name: String) -> String? {
            output.components(separatedBy: "\n").first { $0.hasPrefix("\t\(name) = ") }.map { String($0.dropFirst(name.count + 4)) }
        }
        var job = Job(pid: value("pid").flatMap { Int32($0) })
        if let signal = value("last terminating signal") {
            job.ended = signal
        } else if let code = value("last exit code"), code != "0", code.first?.isNumber == true {
            job.ended = "exit code \(code)"
        }
        return job
    }

    var report: RemoteReport? { RemoteReport.read(RemoteReport.path(home: home)) }

    private var plist: [String: Any] {
        [
            "Label": Self.label,
            "ProgramArguments": [helper],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 10,
            // Killed if it hasn't stopped by then, so turning it off can wait for that.
            "ExitTimeOut": 5,
            // Shown as Cortland in System Settings > Login Items.
            "AssociatedBundleIdentifiers": ["app.cortland.terminal"],
        ]
    }

    // MARK: - On and off

    /// Loads the agent, or loads it again if its plist isn't this app's, or, at
    /// `launching`, if another build is running.
    func turnOn(launching: Bool) throws {
        let job = try job()
        if let job, NSDictionary(contentsOfFile: plistPath)?.isEqual(to: plist) == true, !(launching && isOldBuild(job)) { return }
        if job != nil { try unload() }
        do {
            let url = URL(fileURLWithPath: plistPath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try AtomicFile.replace(url, with: data, permissions: 0o644)
        } catch {
            throw Failure("can't write \(plistPath): \(error.localizedDescription)")
        }
        let (status, output) = launchctl(["bootstrap", domain, plistPath])
        guard status != 0 else { return }
        // Left there, it would start at the next login all the same.
        try? FileManager.default.removeItem(atPath: plistPath)
        throw Self.failure(status, output)
    }

    func turnOff() throws {
        if try job() != nil { try unload() }
        do {
            try FileManager.default.removeItem(atPath: plistPath)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            throw Failure("can't remove \(plistPath): \(error.localizedDescription)")
        }
    }

    /// Returns once its process has gone.
    private func unload() throws {
        let (status, output) = launchctl(["bootout", "\(domain)/\(Self.label)"])
        let deadline = Date() + 10
        while try job() != nil {
            guard status == 0 || status == EINPROGRESS else { throw Self.failure(status, output) }
            guard Date() < deadline else { throw Failure("cortland-api didn't stop") }
            usleep(50_000)
        }
    }

    /// One with no process yet will start as the build that's there now.
    private func isOldBuild(_ job: Job) -> Bool {
        guard let pid = job.pid else { return false }
        // It may have only just started, at login.
        let deadline = Date() + 2
        while Date() < deadline {
            if let report, report.pid == pid { return report.build != build }
            usleep(50_000)
        }
        return true
    }

    private static func failure(_ status: Int32, _ output: String) -> Failure {
        let line = output.split(separator: "\n").first.map(String.init) ?? ""
        return Failure(line.isEmpty ? "launchctl failed (\(status))" : "launchctl: \(line)")
    }
}

/// What Preferences > Remote shows.
struct RemoteState: Equatable {
    /// The agent is loaded.
    var isOn: Bool
    var line: String
    /// The address, while it's running.
    var url: String?

    init(isOn: Bool, line: String, url: String? = nil) {
        (self.isOn, self.line, self.url) = (isOn, line, url)
    }

    init(job: RemoteService.Job?, report: RemoteReport?) {
        guard let job else {
            self.init(isOn: false, line: "Off")
            return
        }
        self.init(isOn: true, line: "Starting…")
        if let pid = job.pid {
            guard let report, report.pid == pid else { return }
            switch report.state {
            case .starting: break
            case .running(let url): (line, self.url) = ("Running at \(url)", url)
            case .tailscaleStopped: line = "Waiting for Tailscale: open the Tailscale app and connect"
            case .tailscaleMissing: line = "Tailscale isn't installed"
            case .failed(let why): line = "Couldn't start: \(why)"
            }
        } else if case .failed(let why) = report?.state {
            line = "Couldn't start: \(why)"
        } else if let ended = job.ended {
            line = "Couldn't start: cortland-api stopped (\(ended))"
        }
    }
}

/// Keeps the agent as `[remote] enabled` says, and knows how it's doing.
final class RemoteAgent {
    static let shared = RemoteAgent(.current())

    let service: RemoteService
    /// Nil until launchd has been asked.
    private(set) var state: RemoteState?
    private(set) var isChanging = false
    var onChange: () -> Void = {}

    /// The last change that failed, and which way it went.
    private var failure: (enabled: Bool, why: String)?
    /// What the config said while a change was being made.
    private var next: Bool?
    private var isLooking = false
    private let queue = DispatchQueue(label: "app.cortland.remote-agent", qos: .userInitiated)

    init(_ service: RemoteService) {
        self.service = service
    }

    /// Turns it on or off, if it isn't already. `failed` hears if that fails,
    /// once `state` says what's true.
    func apply(_ enabled: Bool, launching: Bool = false, failed: @escaping @MainActor @Sendable () -> Void = {}) {
        // The local window looks after it.
        guard service.unavailable == nil, RemoteWindow.current == nil else { return }
        guard !isChanging else {
            next = enabled
            return
        }
        isChanging = true
        onChange()
        queue.async { [service] in
            let result = Result { try enabled ? service.turnOn(launching: launching) : service.turnOff() }
            let job = Result { try service.job() }, report = service.report
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.changed(enabled, result, job, report, failed) }
            }
        }
    }

    private func changed(_ enabled: Bool, _ result: Result<Void, any Error>, _ job: Result<RemoteService.Job?, any Error>,
                         _ report: RemoteReport?, _ failed: () -> Void) {
        isChanging = false
        switch result {
        case .success:
            // It stays if this only put the config back to what's true.
            if failure?.enabled == enabled || state?.isOn != enabled { failure = nil }
        case .failure(let error):
            let why = Self.why(error)
            Log.error("Remote API: couldn't turn it \(enabled ? "on" : "off"): \(why)", category: "remote")
            failure = (enabled, why)
        }
        show(job, report, otherwise: !enabled)
        if case .failure = result { failed() }
        onChange()
        let wanted = next
        next = nil
        if let wanted, wanted != enabled { apply(wanted) }
    }

    /// Asks launchd and reads the helper's report again.
    func refresh() {
        guard service.unavailable == nil, !isChanging, !isLooking else { return }
        isLooking = true
        queue.async { [service] in
            let job = Result { try service.job() }, report = service.report
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.isLooking = false
                    // Asked before a change that's being made now.
                    guard !self.isChanging else { return }
                    self.show(job, report, otherwise: false)
                    self.onChange()
                }
            }
        }
    }

    private static func why(_ error: any Error) -> String {
        (error as? RemoteService.Failure)?.why ?? error.localizedDescription
    }

    /// Forgets a failed change that nobody wants any more.
    func forgetFailure(unless enabled: Bool) {
        if failure?.enabled != enabled { failure = nil }
    }

    /// `otherwise` is whether it's on if launchd never said.
    private func show(_ job: Result<RemoteService.Job?, any Error>, _ report: RemoteReport?, otherwise: Bool) {
        var shown: RemoteState
        switch job {
        case .success(let job):
            shown = RemoteState(job: job, report: report)
        case .failure(let error):
            shown = RemoteState(isOn: state?.isOn ?? otherwise, line: "Couldn't check: \(Self.why(error))")
        }
        if let failure {
            shown.line = "Couldn't \(failure.enabled ? "start" : "turn off"): \(failure.why)"
            shown.url = nil
        }
        state = shown
    }
}
