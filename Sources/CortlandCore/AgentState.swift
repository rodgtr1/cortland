import Foundation

public enum AgentState: String, Codable, CaseIterable, Sendable {
    case idle       // No agent activity
    case working    // Agent is processing
    case ready      // Agent is ready for input (waiting for user)
    case done       // Agent finished the last run

    /// Higher values require more immediate attention. Used to aggregate
    /// per-pane state into the tab indicator without one idle pane masking a
    /// working or blocked sibling.
    public var priority: Int {
        switch self {
        case .idle: return 0
        case .done: return 1
        case .working: return 2
        case .ready: return 3
        }
    }
}

/// Shared status-token and prompt-answer classification used by both the window's
/// `AgentStateDetector` and `cortlandd`'s per-session state tracker.
public enum AgentStatusTokens {
    /// Maps a raw OSC 666 or `agent_status` hook token to an `AgentState`;
    /// nil for unknown tokens.
    public static func state(fromStatus status: String) -> AgentState? {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "busy", "working", "running":
            return .working
        case "ready", "prompt", "waiting", "needs-user", "needs_user":
            return .ready
        case "done", "finished", "complete":
            return .done
        case "idle", "clear", "reset":
            return .idle
        case "gated":
            return .working
        default:
            return nil
        }
    }

    public static func isGated(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "gated"
    }

    /// Whether an input chunk plausibly answers an interactive agent prompt:
    /// Enter (CR/LF) or a bare option digit ('1'-'9').
    public static func isPromptAnswerKey(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard let last = bytes.last else { return false }
        if last == 0x0D || last == 0x0A { return true }
        return bytes.count == 1 && (0x31...0x39).contains(last)
    }
}
