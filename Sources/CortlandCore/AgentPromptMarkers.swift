import Foundation

/// The phrases an agent asks the person a question with, shared by the
/// window's `AgentStateDetector` and cortlandd, which reads them for a session
/// before its hooks report.
public enum AgentPromptMarkers {
    // Claude Code: specific dialog/prompt phrases only.
    // "esc to cancel" alone is intentionally excluded: it appears in the
    // normal running-spinner footer ("Running... (esc to cancel)") and
    // causes constant Working/NeedsInput flicker when the poller reads it.
    // "tab to add additional instructions" is also excluded: it is the
    // normal input footer Claude renders after Stop, not a request that is
    // blocking an active run.
    public static let markers = [
        "do you want to proceed?",
        "do you want to continue?",
        "don't ask again",
        // Claude Code's folder trust prompt, which comes before its hooks
        // start (the second is how older versions asked).
        "is this a project you created or one you trust?",
        "do you trust the files in this folder?",
        // Codex
        "allow command?",
        "press enter to confirm or esc to cancel",
        "enter to submit answer",
        "enter to submit all",
    ]

    public static let interactivePermissionPrompt = "interactive permission prompt"

    /// Each marker with its whitespace taken out.
    private static let squeezedMarkers = markers.map { ($0, squeeze($0)) }

    private static func squeeze(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }

    /// The markers in `output`, which is lowercased with its escapes
    /// stripped. Claude draws its trust prompt with cursor moves between the
    /// words rather than spaces, so stripped output reads
    /// "isthisaprojectyoucreated…": a marker matches with or without its
    /// whitespace.
    public static func matching(in output: String) -> Set<String> {
        let squeezed = squeeze(output)
        var matched = Set(squeezedMarkers.filter { output.contains($0.0) || squeezed.contains($0.1) }.map(\.0))
        // Modern Claude Code inline permission prompt: "Do you want to <verb>…?"
        // above a numbered menu ("1. Yes  2. …  3. No"). Require BOTH halves so
        // the broad "do you want to" stem can't trip on ordinary prose. (Hooked
        // sessions get this authoritatively via PermissionRequest; this is the
        // fallback for un-integrated ones.)
        if output.contains("do you want to") && output.contains("1. yes") {
            matched.insert(interactivePermissionPrompt)
        }
        return matched
    }
}
