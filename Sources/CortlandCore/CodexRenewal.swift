import Darwin
import Foundation

/// Has the person's own Codex renew their login, outside any sandbox, as the copies
/// in sandboxes can't be (`SandboxCodex`). As the Linux app's codexlogin.cpp.
///
/// Only the time decides when: the login in ~/.codex is about to expire, or has,
/// while a sandbox that uses Codex runs. Nothing a sandbox does or reports leads to
/// a renewal, so none can ask for one. One runs at a time, whatever the number of
/// workspaces or cortlandds, and one login is tried a few times only.
///
/// Codex starts in an empty folder of Cortland's (so no project's settings, hooks or
/// MCP servers are read), is asked for the renewal and nothing else, and is stopped
/// after it.
public enum CodexRenewal {
    struct Limits {
        var ahead: TimeInterval = 10 * 60  // how long before it expires
        var attempts = 3  // for one login
        var pause: TimeInterval = 5 * 60  // between any two; doubled after each failure
        /// Codex may be halfway through storing the new login, so this is far longer
        /// than it needs.
        var timeout: TimeInterval = 90
    }

    /// What's been tried, kept over restarts of cortlandd: how often for the login it
    /// last tried (known by a digest), and when.
    private struct Attempts: Codable {
        var login = ""
        var count = 0
        var lastAt: TimeInterval = 0
    }

    /// Renews the login if it's time, and waits for that: not for a main thread.
    /// - Parameters:
    ///   - environment: what to look for Codex and run it with.
    ///   - log: never gets anything of the login.
    public static func renewIfDue(home: String, environment: [String: String], log: (String) -> Void) {
        renewIfDue(home: home, environment: environment, limits: Limits(), log: log)
    }

    static func renewIfDue(home: String, environment: [String: String], limits: Limits, log: (String) -> Void) {
        let home = Sandbox.realPath(home), base = SandboxFolders.base(home: home), now = Date()
        func due(_ login: Data?) -> Date? {
            guard let login, let expires = SandboxCodex.expiry(login), expires.timeIntervalSince(now) <= limits.ahead,
                  SandboxCodex.loginForSandbox(login) != nil else { return nil }
            return expires
        }
        guard due(SandboxCodex.savedLogin(home: home)) != nil,
              let lock = SandboxFolders.lock(base + "/codex-renewal.lock", wait: false) else { return }
        defer { withExtendedLifetime(lock) {} }
        // Another cortlandd, or the person's own Codex, may have done it by now.
        guard let login = SandboxCodex.savedLogin(home: home), let expired = due(login),
              let object = try? JSONSerialization.jsonObject(with: login) as? [String: Any],
              (object["tokens"] as? [String: Any])?["refresh_token"] as? String ?? "" != "" else { return }

        let digest = SandboxFolders.digest(login), path = base + "/codex-renewal.json"
        let tried = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode(Attempts.self, from: $0) } ?? Attempts()
        let failed = tried.login == digest ? tried.count : 0
        let since = now.timeIntervalSince1970 - tried.lastAt
        guard failed < limits.attempts, since < 0 || since >= limits.pause * Double(1 << failed) else { return }
        // Noted before it starts: one that never ends well is counted too.
        guard let note = try? JSONEncoder().encode(Attempts(login: digest, count: failed + 1, lastAt: now.timeIntervalSince1970)),
              SandboxFolders.save(path, note) else { return }

        let folder = base + "/codex-renewal"
        SandboxSessions.makeFolder(folder)
        guard let codex = find("codex", environment, home: home), Sandbox.isFolder(folder) else {
            return log("Codex's login needs renewing, but codex wasn't found")
        }
        // Any of these keys would be used in place of the saved login.
        var env = environment.filter { !$0.key.hasPrefix("CORTLAND_") && !["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN"].contains($0.key) }
        env["HOME"] = home
        env["CODEX_HOME"] = home + "/.codex"
        env["PWD"] = folder
        log("Codex's login is about to expire: having codex renew it (try \(failed + 1) of \(limits.attempts))")
        if !run(codex, folder, env, timeout: limits.timeout) { log("renewing Codex's login took too long: stopped it") }
        let renewed = SandboxCodex.savedLogin(home: home).flatMap(SandboxCodex.expiry).map { $0 > expired } ?? false
        SandboxCodex.syncLogins(home: home)
        log(renewed ? "Codex's login was renewed" : "Codex's login wasn't renewed; signing in to Codex outside a sandbox fixes that")
    }

    /// The person's own `program`: never Cortland's shim, nor one named by a relative
    /// path entry, which would be looked for in whatever folder this runs in.
    static func find(_ program: String, _ environment: [String: String], home: String) -> String? {
        let shims = Sandbox.realPath(PaneLaunch.defaultShimDirectoryPath(home: home))
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") && Sandbox.realPath($0) != shims }
        return (path + [home + "/.local/bin", home + "/.local/share/mise/shims", "/opt/homebrew/bin", "/usr/local/bin"])
            .map { $0 + "/" + program }.first { FileManager.default.isExecutableFile(atPath: $0) && !Sandbox.isFolder($0) }
    }

    /// Asks Codex's app server to renew the login, and ends it. What it answers
    /// doesn't matter: what counts is what it saved. False when it had to be stopped.
    private static func run(_ codex: String, _ folder: String, _ environment: [String: String], timeout: TimeInterval) -> Bool {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: codex)
        process.arguments = ["--disable", "plugins", "--disable", "apps", "-c", "analytics.enabled=false", "-c", "mcp_servers={}", "app-server"]
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        // Writing to one that ended is then an error, not a signal.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard (try? process.run()) != nil else { return true }
        func send(_ line: String) { try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8)) }

        let deadline = Date().addingTimeInterval(timeout), out = output.fileHandleForReading.fileDescriptor
        send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"cortland","version":"1"}}}"#)
        var pending = Data(), answered = false
        while !answered, deadline.timeIntervalSinceNow > 0 {
            var ready = pollfd(fd: out, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, Int32(min(deadline.timeIntervalSinceNow, 1) * 1000) + 1) > 0 else { continue }
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            let count = read(out, &buffer, buffer.count)
            guard count > 0 else { break }
            pending.append(contentsOf: buffer[..<count])
            while let end = pending.firstIndex(of: 10) {
                let id = (try? JSONSerialization.jsonObject(with: pending[..<end]) as? [String: Any])?["id"] as? Int
                pending = Data(pending[(end + 1)...])
                if id == 1 {
                    send(#"{"method":"initialized"}"#)
                    send(#"{"id":2,"method":"account/read","params":{"refreshToken":true}}"#)
                } else if id == 2 {
                    answered = true
                }
            }
        }
        // It ends once nothing more can be asked.
        try? input.fileHandleForWriting.close()
        let inTime = ended.wait(timeout: .now() + max(deadline.timeIntervalSinceNow, answered ? 10 : 0)) == .success
        if !inTime {
            process.terminate()
            if ended.wait(timeout: .now() + 2) != .success { kill(process.processIdentifier, SIGKILL) }
        }
        return answered || inTime
    }
}
