import CortlandDaemonProtocol
import Foundation

/// Finds cortlandd on a host with one ssh command, which only reads (a smaller
/// `RemoteInstaller::probe` from cortland-linux).
public enum RemoteProbe {
    public enum Result: Equatable, Sendable {
        /// The host, with the `remoteBin` to run; and what that is, when it's
        /// the one that Cortland installed. For another, `package` is its version.
        case found(RemoteHost, managed: Managed?, package: String? = nil)
        /// ssh worked, and the host has no cortlandd where it should be. With
        /// its `uname -sm`.
        case notThere(system: String)
        /// The host couldn't be asked; ssh's own text when it gave one.
        case sshFailed(String)
    }

    /// The cortlandd in ~/.local/share/cortland/remote/. Nil for what it didn't say.
    public struct Managed: Equatable, Sendable {
        public var version: String?
        /// How many sessions run in it.
        public var sessions: Int?
        /// The host's `uname -sm`.
        public var system: String

        public init(version: String? = nil, sessions: Int? = nil, system: String = "") {
            (self.version, self.sessions, self.system) = (version, sessions, system)
        }
    }

    /// The host's `remote_bin` if it's set, else cortlandd on its PATH, else
    /// the one that Cortland installed there. Blocks.
    public static func findCortlandd(on host: RemoteHost, runner: ProcessRunning = ProcessRunner.shared,
                                     timeout: TimeInterval = 20, stop: ProcessStop? = nil) -> Result {
        if host.transport == "command" { return .found(host, managed: nil) }
        do {
            try host.checkSSH()
        } catch {
            return .sshFailed("\(error)")
        }
        let arguments = ["-n", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", host.host,
                         forAnyShell(script(remoteBin: host.namesRemoteBin ? host.remoteBin : nil))]
        let result: ProcessResult
        do {
            result = try runner.run(executableURL: URL(fileURLWithPath: RemoteHost.ssh), arguments: arguments,
                                    currentDirectoryURL: nil, environment: nil, timeout: timeout, input: nil, stop: stop)
        } catch {
            return .sshFailed("Couldn't start ssh: \(error.localizedDescription)")
        }
        // A login shell can write lines of its own before the answer.
        let lines = result.stdout.components(separatedBy: .newlines)
        func answer(_ key: String) -> String? {
            lines.last { $0.hasPrefix(key + "=") }.map { $0.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces) }
        }
        guard result.succeeded, let bin = answer("CORTLANDD") else {
            let text = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .sshFailed(text.isEmpty ? "No answer from \(host.name) over SSH" : text)
        }
        if bin.isEmpty { return .notThere(system: answer("CORTLANDD_SYSTEM") ?? "") }
        var found = host
        found.remoteBin = bin
        // "cortlandd 1.1.1"
        let version = answer("CORTLANDD_VERSION")?.split(separator: " ").last.map(String.init)
            .flatMap { RemotePackage.isValidVersion($0) ? $0 : nil }
        guard answer("CORTLANDD_MANAGED") == "1" else { return .found(found, managed: nil, package: version) }
        return .found(found, managed: Managed(version: version, sessions: answer("CORTLANDD_SESSIONS").flatMap(Int.init),
                                              system: answer("CORTLANDD_SYSTEM") ?? ""))
    }

    /// The last line is the cortlandd to run, or nothing after the `=`.
    static func script(remoteBin: String?) -> String {
        let start = """
        [ -n "${HOME:-}" ] && [ "$HOME" != "/" ] || { echo 'Refusing to run with empty or root HOME' >&2; exit 11; }
        printf 'CORTLANDD_SYSTEM=%s\\n' "$(uname -sm 2>/dev/null || true)"

        """
        if let remoteBin {
            return start + """
            if command -v '\(remoteBin)' >/dev/null 2>&1; then
              bin='\(remoteBin)'
              printf 'CORTLANDD_VERSION=%s\\n' "$("$bin" --version 2>/dev/null | head -n1 || true)"
            else bin=; fi
            printf 'CORTLANDD=%s\\n' "$bin"
            """
        }
        return start + """
        managed="$HOME/.local/share/cortland/remote/current/cortlandd"
        if command -v cortlandd >/dev/null 2>&1; then
          bin=cortlandd
          printf 'CORTLANDD_VERSION=%s\\n' "$("$bin" --version 2>/dev/null | head -n1 || true)"
        elif [ -x "$managed" ]; then
          bin=$managed
          printf 'CORTLANDD_MANAGED=1\\n'
          printf 'CORTLANDD_VERSION=%s\\n' "$("$managed" --version 2>/dev/null | head -n1 || true)"
          printf 'CORTLANDD_SESSIONS=%s\\n' "$("$managed" --session-count 2>/dev/null | head -n1 || true)"
        else bin=; fi
        printf 'CORTLANDD=%s\\n' "$bin"
        """
    }

    /// ssh hands its command to the person's login shell there, which may be
    /// fish or csh. So sh gets the script as base64, which every shell passes
    /// on as it is.
    static func forAnyShell(_ script: String) -> String {
        "sh -c 'eval \"$(printf %s \(Data(script.utf8).base64EncodedString()) | base64 -d)\"'"
    }
}
