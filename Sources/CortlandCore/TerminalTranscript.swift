import Foundation

/// Pure Foundation ANSI/OSC stripping and carriage-return collapsing for raw
/// terminal output streams. Shared by the window's `TerminalText` and
/// `cortlandd`'s reads of panes no window shows.
public enum TerminalTranscript {
    public static let ansiEscapeRegex: NSRegularExpression? =
        try? NSRegularExpression(pattern: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]")

    public static let oscEscapeRegex: NSRegularExpression? =
        try? NSRegularExpression(pattern: "\u{001B}\\][^\u{0007}\u{001B}]*(?:\u{0007}|\u{001B}\\\\)")

    public static func stripANSIEscapes(_ output: String) -> String {
        guard let regex = ansiEscapeRegex else { return output }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        return regex.stringByReplacingMatches(in: output, range: range, withTemplate: "")
    }

    public static func stripOSCSequences(_ output: String) -> String {
        guard let regex = oscEscapeRegex else { return output }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        return regex.stringByReplacingMatches(in: output, range: range, withTemplate: "")
    }

    public static func lastLines(of text: String, limit lineLimit: Int?) -> String {
        guard let lineLimit, lineLimit > 0 else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(lineLimit)
            .joined(separator: "\n")
    }

    public static func collapseCarriageReturns(_ text: String) -> String {
        guard text.unicodeScalars.contains("\r") else { return text }
        var result = ""
        result.reserveCapacity(text.unicodeScalars.count)
        var frame = ""
        var lastDrawn = ""
        func endLine() {
            result += frame.isEmpty ? lastDrawn : frame
            frame = ""
            lastDrawn = ""
        }
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n":
                endLine()
                result.unicodeScalars.append(scalar)
            case "\r":
                if !frame.isEmpty { lastDrawn = frame }
                frame = ""
            default:
                frame.unicodeScalars.append(scalar)
            }
        }
        endLine()
        return result
    }

    public static func transcript(_ raw: String, limit lineLimit: Int?) -> String {
        let stripped = stripOSCSequences(stripANSIEscapes(raw))
        return lastLines(of: collapseCarriageReturns(stripped), limit: lineLimit)
    }

    /// Caps a dump of the terminal's interpreted line buffer (scrollback +
    /// screen). The rows carry no escape sequences (the emulator consumed them),
    /// so this only drops the blank rows the screen keeps below the cursor, which
    /// would otherwise eat the line budget, and applies the cap.
    public static func transcript(screen: String, limit lineLimit: Int?) -> String {
        var rows = trimmedRows(of: screen)
        if let lineLimit, lineLimit > 0 {
            rows = rows.suffix(lineLimit)
        }
        return rows.joined(separator: "\n")
    }

    /// A buffer dump split into rows with the trailing blank ones dropped: the
    /// rows a screen pads below the cursor, which carry no output and would
    /// otherwise spend the whole line budget.
    private static func trimmedRows(of screen: String) -> ArraySlice<Substring> {
        var rows = screen.split(separator: "\n", omittingEmptySubsequences: false)[...]
        while let last = rows.last, last.allSatisfy(\.isWhitespace) {
            rows = rows.dropLast()
        }
        return rows
    }

    /// A full read of a pane whose foreground program is on the alternate screen
    /// (an agent CLI, vim, lazygit): the main screen's retained scrollback
    /// (everything printed before the TUI took over) followed by the current
    /// interpreted alternate-screen frame.
    ///
    /// Both halves come from the emulator, so both are already free of the
    /// cursor-positioning repaints that make the raw byte stream unreadable here.
    /// The cap is applied last, over the joined text, so a tight `--lines` budget
    /// spends itself on the frame the user is actually looking at and drops the
    /// older scrollback above it.
    public static func transcript(scrollback: String?, frame: String, limit lineLimit: Int?) -> String {
        var rows = scrollback.map { Array(trimmedRows(of: $0)) } ?? []
        rows.append(contentsOf: trimmedRows(of: frame))
        if let lineLimit, lineLimit > 0 {
            rows = Array(rows.suffix(lineLimit))
        }
        return rows.joined(separator: "\n")
    }

    /// Parses a `"<generation>:<offset>"` cursor, returning the byte offset only
    /// when the generation half matches `generation` (a cursor from a prior
    /// shell reads as stale). Nil on any mismatch or malformed token.
    public static func parseRecentCursor(_ token: String, generation: Int) -> Int? {
        let parts = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let tokenGeneration = Int(parts[0]), tokenGeneration == generation,
              let offset = Int(parts[1]), offset >= 0 else { return nil }
        return offset
    }
}
