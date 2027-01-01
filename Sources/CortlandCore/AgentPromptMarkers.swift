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
        // agy's folder trust prompt, likewise.
        "do you trust the contents of this project?",
        // Codex
        "allow command?",
        "press enter to confirm or esc to cancel",
        "enter to submit answer",
        "enter to submit all",
    ]

    public static let interactivePermissionPrompt = "interactive permission prompt"

    /// An agy menu (a permission, a question), found by its layout: the
    /// question's words differ with what it asks for. agy redraws it away once
    /// it's answered, so one on screen is open, never left over.
    public static let agyMenu = "agy menu"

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

    /// The same markers, but each must START a line of `output` (lowercased,
    /// its escapes stripped) once the chrome a TUI frames its dialogs in is
    /// trimmed. Also agy's menu, which only a screen's layout shows.
    ///
    /// An agent renders a prompt at the start of its own line; text that merely
    /// CONTAINS a marker is text ABOUT the marker: a quoted literal
    /// (`"allow command?",`), a diff line (`+    "allow command?"`), a grep hit.
    /// This very file holds the markers as literals, so a pane reading it is the
    /// worst case: the loose match would call that a question to the human.
    public static func lineAnchored(in output: String) -> Set<String> {
        // A cell nothing was written to, which a cursor move skipped, reads as NUL.
        let lines = output.replacingOccurrences(of: "\0", with: " ")
            .split(separator: "\n", omittingEmptySubsequences: false).map(trimmingChrome)
        func anyLineStarts(with prefix: String) -> Bool {
            lines.contains { $0.hasPrefix(prefix) }
        }
        var matched = Set(markers.filter(anyLineStarts))
        if anyLineStarts(with: "do you want to") && anyLineStarts(with: "1. yes") {
            matched.insert(interactivePermissionPrompt)
        }
        // Its key hints, its footer, and a first choice, selected or not.
        if anyLineStarts(with: "↑/↓ navigate"), anyLineStarts(with: "esc to cancel"),
           anyLineStarts(with: "1. ") || anyLineStarts(with: "> 1. ") {
            matched.insert(agyMenu)
        }
        return matched
    }

    /// Drops what a TUI puts to the LEFT of a prompt on its own line:
    /// indentation and the box-drawing verticals its dialogs are framed in.
    /// Nothing else: every other leading character is content that tells a
    /// marker being ASKED from a marker being mentioned. Quoting and diff
    /// punctuation (`"`, `+`, `-`, `>`) is the obvious case; so are the bullet
    /// Codex renders transcript items with (`• Allow command?`), the ASCII pipe
    /// a Markdown table row starts with (`| Allow command? |`), and `❯`.
    private static func trimmingChrome(_ line: Substring) -> Substring {
        let chrome: Set<Character> = [" ", "\t", "│", "┃", "║", "▌", "▏", "▎", "▍"]
        return line.drop { chrome.contains($0) }
    }
}
