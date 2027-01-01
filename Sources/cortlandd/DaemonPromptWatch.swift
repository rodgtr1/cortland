import CortlandCore
import Foundation

// A `gated` session works, but its agent may come to ask the person something
// that no hook reports: Codex when its automatic reviewer hands a request on,
// agy when a tool needs a permission. Only the screen shows it. A window
// watches the panes it shows (AgentStateDetector, which this matches) and
// says so with `gated_escalation`; cortlandd watches the rest.
extension DaemonServer {
    private static let promptWatchIntervalMs = 1500

    /// A headless worker is never one: the agent view shows it, but doesn't
    /// hear its hooks' reports.
    private func windowWatches(_ session: Session) -> Bool {
        windowClient != nil && session.client != nil && !session.isHeadless
    }

    /// From handleControlTimers: looks at the screens that are due.
    func watchGatedScreens(at t: Int) {
        let watched = sessions.values.filter {
            $0.gated && $0.agentState == .working && $0.exit == nil && !windowWatches($0)
        }
        guard !watched.isEmpty else {
            promptWatchAt = nil
            return
        }
        guard let due = promptWatchAt else {
            promptWatchAt = t + Self.promptWatchIntervalMs
            return
        }
        guard t >= due else { return }
        promptWatchAt = t + Self.promptWatchIntervalMs
        for session in watched {
            let prompts = promptsOnScreen(session)
            session.answeredPrompts.formIntersection(prompts)
            if !prompts.subtracting(session.answeredPrompts).isEmpty {
                transitionAgentState(session, to: .ready, hookAuthoritative: true)
            }
        }
    }

    private func promptsOnScreen(_ session: Session) -> Set<String> {
        let text = screen(of: session).visibleText(lineLimit: nil, markingSuggestions: false)
        return AgentPromptMarkers.lineAnchored(in: text.lowercased())
    }

    func agyMenuOpen(_ session: Session) -> Bool {
        promptsOnScreen(session).contains(AgentPromptMarkers.agyMenu)
    }

    /// Before the session goes on from a question: its text can stay on screen
    /// for another redraw, and isn't a new one. agy's menu doesn't stay.
    func notePromptsAnswered(_ session: Session) {
        session.answeredPrompts = session.gated && session.agentState == .ready && !windowWatches(session)
            ? promptsOnScreen(session).subtracting([AgentPromptMarkers.agyMenu]) : []
    }

    /// Whether a gated session's screen may show a question now. agy is gated
    /// for the rest of its turn, so for agy only an open menu counts.
    func gatedPromptMayBeOpen(_ session: Session) -> Bool {
        guard session.gated else { return false }
        let isAgy = session.reportedAgent == "agy" || AgyTrust.isAgyCommand(session.launchArgv)
        return !isAgy || agyMenuOpen(session)
    }
}
