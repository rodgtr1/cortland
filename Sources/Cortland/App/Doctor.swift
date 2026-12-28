import CortlandCore
import CortlandDaemonProtocol
import Darwin
import Foundation
import TOMLKit

/// `cortland doctor`: a read-only health report, safe to paste into a bug
/// report. A port of Linux's src/doctor.cpp (docs/diagnostics.md). main.swift
/// answers it before NSApplication exists, so it works with no window and no
/// running Cortland. Preferences > About shows the same report and copies it.
///
/// What it never does: open a window, start cortlandd, run an agent CLI, write
/// settings or files, refresh hooks, touch the network or the clipboard. Every
/// probe is local and bounded by a timeout.
///
/// What it prints is an allowlist: each check has a fixed id and label, a
/// status, and a detail and remedy built only from fixed sentences plus values
/// that pass `safeToken` (versions, build ids, known names). Raw errors, paths,
/// user names, environment values, logs and pane text never reach the report.
nonisolated enum Doctor {
    enum Status: String, Equatable, Sendable {
        case ok, warn, fail, unavailable, unknown, optional

        /// As printed: FAIL stands out.
        var name: String { self == .fail ? "FAIL" : rawValue }
    }

    struct Check: Equatable, Sendable {
        var id: String
        var label: String
        var status: Status
        var detail: String
        var remedy: String = ""
    }

    /// How this copy was installed.
    enum InstallKind: String, Equatable, Sendable {
        /// A Cortland.app, from the release download or install.sh.
        case app
        /// A Cortland.app that Homebrew's cask put in place.
        case homebrew
        /// Run from a build directory (.build) or a copy made by hand.
        case build

        var detail: String {
            switch self {
            case .app: return "app bundle"
            case .homebrew: return "Homebrew cask"
            case .build: return "a build directory or a copy made by hand"
            }
        }
    }

    /// What the daemon said to Hello, or why it didn't.
    struct DaemonProbe: Equatable, Sendable {
        var running = false
        /// Something is at the socket path but it can't be reached.
        var unreachable = false
        /// It sent a HelloAck back.
        var answered = false
        var protocolVersion: UInt32 = 0
        var ok = false
        var buildId = ""
    }

    /// Defaults are the real ones; tests point them at scratch locations.
    struct Options: Sendable {
        var home: URL?
        var environment: [String: String] = ProcessInfo.processInfo.environment
        /// The app's bundle (for its version, build and install kind).
        var bundleURL: URL?
        var executableDirectory: URL?
        var version: String?
        var buildNumber: String?
        var controlSocket: String?
        var daemonSocket: String?
        /// Where agent commands, git and gh are looked for. Nil: the usual places.
        var searchPath: [String]?
        /// Homebrew's Caskroom folders to look for a `cortland` cask in.
        var caskrooms = ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"]
        var delegateEnabled = true
        var secondOpinionEnabled = true
        var probeTimeoutMs = 1500
        /// The renderer the window is using, or nil from a terminal.
        var renderer: String?
    }

    // MARK: - Allowlisting

    /// `value` when it is a short, plain token (letters, digits, . _ + -, at
    /// most 64 characters, starting with a letter or digit); `fallback` otherwise.
    static func safeToken(_ value: String, fallback: String = "unrecognized") -> String {
        value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$"#, options: .regularExpression) != nil
            ? value : fallback
    }

    /// A build id for the report: one that starts with a version, as every id
    /// `DaemonBuild.id` gives does ("0.14.0", or "0.14.0 (42)" with a bundle
    /// build number). A key or a name is a plain token too, and the id can come
    /// from the environment or another process.
    static func safeBuildId(_ value: String) -> String {
        let pattern = #"^[0-9]+\.[0-9]+[A-Za-z0-9._+-]{0,40}( \([A-Za-z0-9._+-]{1,20}\))?$"#
        return value.range(of: pattern, options: .regularExpression) != nil ? value : "unrecognized"
    }

    /// The app's version as the report shows it: version-shaped, else "dev".
    static func safeVersion(_ value: String?) -> String {
        let v = value ?? ""
        return v.range(of: #"^[0-9]+\.[0-9]+[A-Za-z0-9._+-]{0,30}$"#, options: .regularExpression) != nil ? v : "dev"
    }

    /// The bundle's build number (CFBundleVersion): digits and dots, else "none".
    /// A key or a name would pass `safeToken`.
    static func safeBuildNumber(_ value: String?) -> String {
        let v = value ?? ""
        return v.range(of: #"^[0-9][0-9.]{0,19}$"#, options: .regularExpression) != nil ? v : "none"
    }

    static func installKind(bundleURL: URL?, caskrooms: [String]) -> InstallKind {
        guard let bundleURL, bundleURL.pathExtension == "app" else { return .build }
        let fm = FileManager.default
        if caskrooms.contains(where: { fm.fileExists(atPath: ($0 as NSString).appendingPathComponent("cortland")) }) {
            return .homebrew
        }
        return .app
    }

    // MARK: - Running

    static func run(_ options: Options = Options()) -> [Check] {
        let env = options.environment
        let home = options.home
            ?? env["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        let bundleURL = options.bundleURL ?? Bundle.main.bundleURL
        let exeDir = options.executableDirectory ?? Bundle.main.executableURL?.deletingLastPathComponent()
        var search = options.searchPath ?? AgentConnection.defaultSearchPath(home: home, environment: env)
        if options.searchPath == nil, !search.contains("/usr/bin") { search.append("/usr/bin") }

        var out: [Check] = []
        appChecks(&out, options, bundleURL: bundleURL)
        configChecks(&out, home: home)
        sandboxChecks(&out, home: home)
        daemonChecks(&out, options, exeDir: exeDir)
        rendererCheck(&out, options.renderer)
        agentChecks(&out, home: home, search: search, exeDir: exeDir, delegateEnabled: options.delegateEnabled,
                    secondOpinionEnabled: options.secondOpinionEnabled)
        toolChecks(&out, search: search, timeoutMs: options.probeTimeoutMs)
        return out
    }

    static func appChecks(_ out: inout [Check], _ o: Options, bundleURL: URL) {
        let version = o.version ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = o.buildNumber ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        out.append(Check(
            id: "app.version", label: "Cortland", status: .ok,
            detail: "version \(safeVersion(version)), build \(safeBuildNumber(build))"
        ))
        out.append(Check(
            id: "app.install", label: "Install", status: .ok,
            detail: installKind(bundleURL: bundleURL, caskrooms: o.caskrooms).detail
        ))
    }

    static func configChecks(_ out: inout [Check], home: URL) {
        let path = home.appendingPathComponent(".config/cortland/config.toml").path
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: path, isDirectory: &isDir) {
            out.append(Check(id: "config.file", label: "Settings", status: .unavailable,
                             detail: "not created yet (the first launch creates it)"))
        } else if isDir.boolValue || !fm.isReadableFile(atPath: path) {
            out.append(Check(id: "config.file", label: "Settings", status: .fail,
                             detail: "config.toml exists but can't be read",
                             remedy: "Check the permissions of ~/.config/cortland/config.toml."))
        } else {
            out.append(Check(id: "config.file", label: "Settings", status: .ok, detail: "config.toml present"))
        }
    }

    /// `[sandbox] allow_hosts`, and the proxy that holds a pane to it. Counts only:
    /// the hosts are the person's to share.
    static func sandboxChecks(_ out: inout [Check], home: URL) {
        let path = home.appendingPathComponent(".config/cortland/config.toml").path
        let text = try? String(contentsOfFile: path, encoding: .utf8)
        let table = text.flatMap { try? TOMLTable(string: $0) }
        let sandbox = table?["sandbox"]?.table
        let profiles = (sandbox?["profile"]?.array).map { $0.compactMap(\.table) } ?? []
        let lists = ([sandbox?["allow_hosts"]] + profiles.map { $0["allow_hosts"] }).compactMap { $0 }
        var entries: [String] = [], unreadable = false
        for list in lists {
            // One host needs no list, as `SandboxConfig` reads it.
            let names = list.string.map { [$0] } ?? list.array?.compactMap(\.string) ?? []
            if list.string == nil, list.array?.count != names.count { unreadable = true }
            entries += names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let bad = AllowedHosts.parse(entries).errors.count

        func hosts(_ status: Status, _ detail: String, _ remedy: String = "") {
            out.append(Check(id: "sandbox.hosts", label: "Allowed hosts", status: status, detail: detail, remedy: remedy))
        }
        if table == nil, FileManager.default.fileExists(atPath: path) {
            hosts(.warn, "config.toml can't be read as TOML, nor allow_hosts in it: new panes may have no limit",
                  "Fix ~/.config/cortland/config.toml.")
        } else if lists.isEmpty {
            hosts(.ok, "not limited (no allow_hosts in config.toml)")
        } else if unreadable {
            hosts(.warn, "an allow_hosts in config.toml isn't a list of names, so it allows nothing",
                  "Write it as allow_hosts = [\"example.com\"].")
        } else if bad > 0 {
            hosts(.warn, "\(bad) of \(entries.count) allow_hosts entries can't be read and allow nothing",
                  "Use host names such as example.com, example.com:8443 or *.example.com. A new sandboxed pane names the bad ones.")
        } else {
            hosts(.ok, entries.isEmpty ? "limited to none (allow_hosts is empty)"
                : "limited, \(entries.count) allow_hosts entries, all readable")
        }

        // As a pane's starts: listening on this machine only, for a moment.
        let proxy = EgressProxy(hosts: AllowedHosts())
        let starts = (try? proxy.start()) != nil
        proxy.stop()
        out.append(starts
            ? Check(id: "sandbox.proxy", label: "Sandbox proxy", status: .ok, detail: "starts")
            : Check(id: "sandbox.proxy", label: "Sandbox proxy", status: lists.isEmpty ? .warn : .fail,
                    detail: "can't listen on this machine: panes limited by allow_hosts can't start",
                    remedy: "Close programs that have many files or connections open, then try again."))
    }

    static func daemonChecks(_ out: inout [Check], _ o: Options, exeDir: URL?) {
        let binary = exeDir?.appendingPathComponent("cortlandd").path
        if let binary, FileManager.default.isExecutableFile(atPath: binary) {
            out.append(Check(id: "daemon.binary", label: "cortlandd binary", status: .ok, detail: "found"))
        } else {
            out.append(Check(id: "daemon.binary", label: "cortlandd binary", status: .fail,
                             detail: "not found beside Cortland",
                             remedy: "Reinstall Cortland: cortlandd ships with it and keeps sessions running."))
        }

        let daemonSocket = o.daemonSocket ?? DaemonSocket.defaultPath(environment: o.environment)
        let controlSocket = o.controlSocket ?? DaemonSocket.defaultControlPath(environment: o.environment)
        let probe = probeDaemon(daemonSocket, timeoutMs: o.probeTimeoutMs)
        let ourBuild = DaemonBuild.id(environment: o.environment)
        out.append(daemonRunningCheck(probe, ourBuild: ourBuild))

        if socketListening(controlSocket, timeoutMs: o.probeTimeoutMs) {
            out.append(Check(id: "window.control", label: "Control socket", status: .ok,
                             detail: "listening (Cortland or cortlandd answers cortland-ctl)"))
        } else {
            out.append(Check(id: "window.control", label: "Control socket", status: .unavailable,
                             detail: "nothing listening (no Cortland running)"))
        }
    }

    /// The daemon.running row for what the probe found. Separate for tests.
    static func daemonRunningCheck(_ probe: DaemonProbe, ourBuild: String) -> Check {
        let version = "protocol v\(probe.protocolVersion)"
        let restart = "Quit Cortland, then run `pkill -x cortlandd` (this ends any sessions it is running) "
            + "and open Cortland again."
        func row(_ status: Status, _ detail: String, _ remedy: String = "") -> Check {
            Check(id: "daemon.running", label: "cortlandd", status: status, detail: detail, remedy: remedy)
        }
        if !probe.running {
            return probe.unreachable
                ? row(.fail, "its socket exists but can't be reached", restart)
                : row(.unavailable, "not running (it starts with the Cortland window)")
        }
        if !probe.answered { return row(.fail, "running but didn't complete the handshake", restart) }
        if probe.protocolVersion < 2 {
            return row(.warn, "running an older protocol (v1)",
                       "Open Cortland: it offers to upgrade cortlandd and keep or end its sessions.")
        }
        if !probe.ok { return row(.fail, "running but didn't complete the handshake", restart) }
        if probe.buildId.isEmpty { return row(.unknown, "running, \(version), but it didn't say which build it is") }
        if probe.buildId != ourBuild {
            return row(.warn, "running, \(version), a different build (\(safeBuildId(probe.buildId)))",
                       "Open Cortland: it replaces cortlandd with this build and keeps sessions.")
        }
        return row(.ok, "running, \(version), same build")
    }

    static func rendererCheck(_ out: inout [Check], _ renderer: String?) {
        if let renderer, !renderer.isEmpty {
            out.append(Check(id: "display.renderer", label: "Renderer", status: .ok,
                             detail: "\(safeToken(renderer)) (in use by this window)"))
        } else {
            out.append(Check(id: "display.renderer", label: "Renderer", status: .unknown,
                             detail: "chosen when a window opens"))
        }
    }

    static func agentChecks(_ out: inout [Check], home: URL, search: [String], exeDir: URL?, delegateEnabled: Bool,
                            secondOpinionEnabled: Bool = true) {
        var anyHooks = false
        for agent in AgentIntegrationInstaller.AgentID.allCases {
            let f = AgentConnection.facts(agent, home: home, searchPath: search, delegateEnabled: delegateEnabled,
                                          secondOpinionEnabled: secondOpinionEnabled)
            let name = agent.displayName, cmd = AgentConnection.command(agent), id = "agent.\(cmd)"
            anyHooks = anyHooks || f.installed

            if f.onPath {
                out.append(Check(id: "\(id).cli", label: "\(name) CLI", status: .ok, detail: "`\(cmd)` on PATH"))
            } else if f.detected || f.installed {
                out.append(Check(id: "\(id).cli", label: "\(name) CLI", status: .warn,
                                 detail: "`\(cmd)` not on PATH, but its settings are here",
                                 remedy: "Put `\(cmd)` on PATH, or remove its hooks in Preferences > Agents."))
            } else {
                out.append(Check(id: "\(id).cli", label: "\(name) CLI", status: .optional, detail: "not installed"))
            }

            if f.detected {
                out.append(Check(id: "\(id).settings", label: "\(name) settings", status: .ok,
                                 detail: "settings folder present"))
            } else if f.onPath {
                out.append(Check(id: "\(id).settings", label: "\(name) settings", status: .unavailable,
                                 detail: "no settings folder yet",
                                 remedy: "Run `\(cmd)` once so it creates its settings."))
            } else {
                out.append(Check(id: "\(id).settings", label: "\(name) settings", status: .optional, detail: "none"))
            }

            if f.installed && !f.skillsInstalled {
                out.append(Check(id: "\(id).hooks", label: "\(name) hooks", status: .warn,
                                 detail: "Cortland's hooks installed, skills missing (\(f.missingSkills.joined(separator: ", ")))",
                                 remedy: "Press Reinstall in Preferences > Agents to put them back."))
            } else if f.installed {
                out.append(Check(id: "\(id).hooks", label: "\(name) hooks", status: .ok,
                                 detail: "Cortland's hooks installed"))
            } else if f.onPath && f.detected {
                out.append(Check(id: "\(id).hooks", label: "\(name) hooks", status: .warn,
                                 detail: "not installed: pane status and approvals won't show",
                                 remedy: "Use Preferences > Agents to install them."))
            } else {
                out.append(Check(id: "\(id).hooks", label: "\(name) hooks", status: .optional, detail: "not installed"))
            }
        }

        // Installed hooks run the helpers that ship beside the app.
        let fm = FileManager.default
        let helper = exeDir.map { fm.isExecutableFile(atPath: $0.appendingPathComponent("cortland-agent-status").path) } ?? false
        let telemetry = exeDir.map { fm.isExecutableFile(atPath: $0.appendingPathComponent("cortland-telemetry").path) } ?? false
        if helper && anyHooks && !telemetry {
            out.append(Check(id: "agent.helper", label: "Hook helper", status: .warn,
                             detail: "cortland-telemetry is missing: token usage won't show",
                             remedy: "Reinstall Cortland: the helpers ship with it."))
        } else if helper {
            out.append(Check(id: "agent.helper", label: "Hook helper", status: .ok,
                             detail: "cortland-agent-status ships with this build"))
        } else if anyHooks {
            out.append(Check(id: "agent.helper", label: "Hook helper", status: .fail,
                             detail: "hooks are installed but cortland-agent-status is missing",
                             remedy: "Reinstall Cortland: the helpers ship with it."))
        } else {
            out.append(Check(id: "agent.helper", label: "Hook helper", status: .optional,
                             detail: "not found (no hooks use it)"))
        }
    }

    static func toolChecks(_ out: inout [Check], search: [String], timeoutMs: Int) {
        let git = find("git", in: search)
        if git == nil {
            out.append(Check(id: "git", label: "Git", status: .fail, detail: "not found on PATH",
                             remedy: "Install git: changes, worktrees and the queue need it."))
        } else {
            switch gitVersion(git!, timeoutMs: timeoutMs) {
            case .version(let v):
                out.append(Check(id: "git", label: "Git", status: .ok, detail: "version \(safeToken(v))"))
            case .timedOut:
                out.append(Check(id: "git", label: "Git", status: .unknown,
                                 detail: "found, but `git --version` didn't answer in time"))
            case .failed:
                out.append(Check(id: "git", label: "Git", status: .unknown,
                                 detail: "found, but `git --version` failed"))
            }
        }
        if find("gh", in: search) == nil {
            out.append(Check(id: "github.cli", label: "GitHub CLI", status: .optional,
                             detail: "not installed (pull request features need `gh`)"))
        } else {
            out.append(Check(id: "github.cli", label: "GitHub CLI", status: .ok,
                             detail: "`gh` on PATH (sign-in not checked)"))
        }
    }

    // MARK: - Output

    /// The report as plain text, one line per check, remedies indented below.
    static func format(_ checks: [Check]) -> String {
        let labelWidth = checks.map(\.label.count).max() ?? 0
        func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
        var text = "Cortland doctor (read-only; nothing was changed)\n\n"
        var fails = 0, warns = 0
        for c in checks {
            text += "  \(pad(c.status.name, 11))  \(pad(c.label, labelWidth))  \(c.detail)\n"
            if !c.remedy.isEmpty { text += "  \(pad("", 11))  \(pad("", labelWidth))  -> \(c.remedy)\n" }
            if c.status == .fail { fails += 1 }
            if c.status == .warn { warns += 1 }
        }
        text += "\n\(fails) failed, \(warns) to look at. Safe to share: no paths, names, keys or logs are included.\n"
        return text
    }

    /// 0 when nothing failed (warnings, unavailable, unknown and optional are
    /// fine), 1 when any check failed.
    static func exitCode(_ checks: [Check]) -> Int32 {
        checks.contains { $0.status == .fail } ? 1 : 0
    }

    /// `cortland doctor`, exactly: no other arguments. (`cortland -e doctor`
    /// still runs a program named doctor.)
    static func isCommand(_ arguments: [String]) -> Bool {
        Array(arguments.dropFirst()) == ["doctor"]
    }

    /// The whole command: runs, prints to stdout, returns the exit code.
    static func runCommand() -> Int32 {
        let checks = run()
        FileHandle.standardOutput.write(Data(format(checks).utf8))
        return exitCode(checks)
    }

    // MARK: - Probes

    static func find(_ program: String, in dirs: [String]) -> String? {
        let fm = FileManager.default
        return dirs.lazy.map { ($0 as NSString).appendingPathComponent(program) }.first { path in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue && fm.isExecutableFile(atPath: path)
        }
    }

    enum GitVersion: Equatable { case version(String), timedOut, failed }

    /// `git --version`, bounded, reading nothing from the person's git config.
    static func gitVersion(_ git: String, timeoutMs: Int) -> GitVersion {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: git)
        p.arguments = ["--version"]
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return .failed }
        if done.wait(timeout: .now() + .milliseconds(timeoutMs)) == .timedOut {
            p.terminate()
            _ = done.wait(timeout: .now() + .milliseconds(500))
            return .timedOut
        }
        guard p.terminationReason == .exit, p.terminationStatus == 0 else { return .failed }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile().prefix(200), as: UTF8.self)
        guard let r = text.range(of: #"^git version [0-9]+\.[0-9]+(\.[0-9]+)?"#, options: .regularExpression) else {
            return .version("unrecognized")
        }
        return .version(String(text[r].dropFirst("git version ".count)))
    }

    /// Hello to cortlandd on `path`, bounded. Never starts one.
    static func probeDaemon(_ path: String, timeoutMs: Int) -> DaemonProbe {
        var probe = DaemonProbe()
        let fd: Int32
        do {
            fd = try DaemonSocket.connect(path)
        } catch DaemonConnectError.system(let err) where err == ENOENT || err == ECONNREFUSED {
            return probe
        } catch {
            probe.unreachable = FileManager.default.fileExists(atPath: path)
            return probe
        }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        probe.running = true
        guard (try? HandoffIO.writeFrame(fd, DaemonMessage.hello(version: DaemonProtocol.protocolVersion).frame,
                                         timeoutMs: timeoutMs)) != nil,
              let frame = try? HandoffIO.readFrame(fd, timeoutMs: timeoutMs),
              case .helloAck(let ack)? = try? DaemonMessage(frame: frame) else {
            return probe
        }
        probe.answered = true
        probe.protocolVersion = ack.serverVersion
        probe.ok = ack.ok
        probe.buildId = ack.ok ? ack.text : ""
        return probe
    }

    /// Whether something accepts connections on a Unix socket, within
    /// `timeoutMs`. Connects and closes; sends nothing.
    static func socketListening(_ path: String, timeoutMs: Int) -> Bool {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        var rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        if rc != 0 && errno == EINPROGRESS {
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            rc = (poll(&p, 1, Int32(timeoutMs)) == 1
                  && getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == 0) ? 0 : -1
        }
        return rc == 0
    }
}
