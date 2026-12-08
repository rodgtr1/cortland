import Foundation

/// Pure Foundation ANSI/OSC stripping and carriage-return collapsing for raw
/// terminal output streams. Shared by the window's `TerminalText` and
/// `cortlandd`'s headless worker exit reports.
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
}
