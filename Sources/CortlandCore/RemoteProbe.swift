import CortlandDaemonProtocol
import Foundation

/// Finds cortlandd on a host with one ssh command, which only reads (a smaller
/// `RemoteInstaller::probe` from cortland-linux).
public enum RemoteProbe {
    public enum Result: Equatable, Sendable {
        /// The host, with the `remoteBin` to run.
        case found(RemoteHost)
        /// ssh worked, and the host has no cortlandd where it should be.
        case notThere
        /// The host couldn't be asked; ssh's own text when it gave one.
        case sshFailed(String)
    }

    /// The host's `remote_bin` if it's set, else cortlandd on its PATH, else
    /// the one that Cortland installed there. Blocks.
    public static func findCortlandd(on host: RemoteHost, runner: ProcessRunning = ProcessRunner.shared,
                                     timeout: TimeInterval = 20) -> Result {
        if host.transport == "command" { return .found(host) }
        do {
            try host.checkSSH()
        } catch {
            return .sshFailed("\(error)")
        }
        let arguments = ["-n", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", host.host,
                         forAnyShell(script(remoteBin: host.remoteBin))]
        let result: ProcessResult
        do {
            result = try runner.run(executableURL: URL(fileURLWithPath: RemoteHost.ssh), arguments: arguments,
                                    currentDirectoryURL: nil, environment: nil, timeout: timeout)
        } catch {
            return .sshFailed("Couldn't start ssh: \(error.localizedDescription)")
        }
        // A login shell can write lines of its own before the answer.
        let answer = result.stdout.components(separatedBy: .newlines).last { $0.hasPrefix(marker) }
        guard result.succeeded, let answer else {
            let text = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .sshFailed(text.isEmpty ? "No answer from \(host.name) over SSH" : text)
        }
        let bin = String(answer.dropFirst(marker.count))
        if bin.isEmpty { return .notThere }
        var found = host
        found.remoteBin = bin
        return .found(found)
    }

    private static let marker = "CORTLANDD="

    static func script(remoteBin: String) -> String {
        if !remoteBin.isEmpty, remoteBin != "cortlandd" {
            return """
            if command -v '\(remoteBin)' >/dev/null 2>&1; then bin='\(remoteBin)'; else bin=; fi
            printf '\(marker)%s\\n' "$bin"
            """
        }
        return """
        managed="$HOME/.local/share/cortland/remote/current/cortlandd"
        if command -v cortlandd >/dev/null 2>&1; then bin=cortlandd; elif [ -x "$managed" ]; then bin=$managed; else bin=; fi
        printf '\(marker)%s\\n' "$bin"
        """
    }

    /// ssh hands its command to the person's login shell there, which may be
    /// fish or csh. So sh gets the script as base64, which every shell passes
    /// on as it is.
    static func forAnyShell(_ script: String) -> String {
        "sh -c 'eval \"$(printf %s \(Data(script.utf8).base64EncodedString()) | base64 -d)\"'"
    }
}
