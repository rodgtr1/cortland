import CortlandCore
import Foundation

// The folders sandboxed panes' Codex and agy use (SandboxCodex, SandboxAgy): what
// their conversations and logins need from outside the sandbox.

extension DaemonServer {
    private static let agentFoldersEveryMs = 60_000
    private static let agyRetryMs = 500

    /// A sandboxed pane's program has ended: its conversations are put where they're
    /// looked for outside. What else ran in its sandbox can take a moment longer.
    func sandboxEnded(_ sandbox: PaneLaunch.SandboxState, paneID: String) {
        if !Sandbox.ended(sandbox.rules, paneID: paneID) {
            agyLater.append((sandbox.rules, paneID, 4, now() + Self.agyRetryMs))
        }
    }

    /// From handleTimers.
    func agentFoldersTick() {
        let t = now()
        let due = agyLater.filter { $0.at <= t }
        agyLater.removeAll { $0.at <= t }
        for (rules, paneID, tries, _) in due where !Sandbox.showAgy(rules, paneID: paneID) && tries > 1 {
            agyLater.append((rules, paneID, tries - 1, now() + Self.agyRetryMs))
        }

        // At once, for what a crash left; then each minute.
        guard t >= agentFoldersAt, !agentFoldersBusy else { return }
        agentFoldersAt = t + Self.agentFoldersEveryMs
        agentFoldersBusy = true
        let home = daemonHomeDirectory(), environment = checkEnvironment()
        let running = sessions.values.filter { $0.exit == nil }.compactMap(\.sandbox) + dyingSandboxes.values.map(\.sandbox)
        let live = Set(running.map(\.root))
        inBackground({
            SandboxCodex.tidy(home: home, live: live)
            SandboxCodex.syncLogins(home: home)
            SandboxAgy.refresh(home: home)
            if live.contains(where: { SandboxCodex.used(home: home, workspace: $0) }) {
                CodexRenewal.renewIfDue(home: home, environment: environment) { DaemonLog.write($0) }
            }
        }, { [weak self] in self?.agentFoldersBusy = false })
    }

    func nextAgentFoldersTimeout() -> Int {
        let tick = agentFoldersBusy ? Self.agentFoldersEveryMs : agentFoldersAt - now()
        return min(tick, agyLater.map { $0.at - now() }.min() ?? tick)
    }
}
