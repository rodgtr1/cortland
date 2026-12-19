import Foundation

/// A permission or approval prompt with numbered choices, read off a pane's
/// visible screen for `agent_summary`'s `question` (Linux's agentquestion.cpp).
public struct AgentQuestion: Equatable, Sendable {
    public struct Choice: Equatable, Sendable {
        public let key: String
        public let label: String
        public init(key: String, label: String) {
            self.key = key
            self.label = label
        }
    }

    /// The question line(s).
    public let text: String
    /// The context being approved (a command, its description), or "".
    public let detail: String
    public let choices: [Choice]

    /// Conservative: nil unless the screen clearly shows a prompt above a
    /// contiguous 1, 2, … choice block with one cursor-marked selection.
    public static func parse(_ visibleText: String) -> AgentQuestion? {
        guard !visibleText.isEmpty else { return nil }
        // By UTF-16 unit, so a "\r\n" (one Character) still ends a line.
        let lines = visibleText.components(separatedBy: "\n").map(cleanLine)
        let parsed = lines.map { parseChoiceLine($0.text) }

        let maxFooterLines = 6
        var bestStart = -1
        var bestEnd = -1
        var i = 0
        while i < parsed.count {
            guard let first = parsed[i], first.number == 1 else { i += 1; continue }
            var j = i + 1
            while j < parsed.count, let next = parsed[j], next.number == (j - i) + 1 { j += 1 }
            if j - i >= 2 {
                let cursors = (i..<j).filter { parsed[$0]!.hasCursor }.count
                let nonEmptyBelow = lines[j...].filter { !$0.text.isEmpty }.count
                if cursors == 1, nonEmptyBelow <= maxFooterLines {
                    bestStart = i
                    bestEnd = j
                }
            }
            i = j
        }
        guard bestStart >= 0 else { return nil }

        // Must have non-empty prompt content above the choice block (within 3 blank lines).
        var lastContent = bestStart - 1
        var blankGap = 0
        while lastContent >= 0, !lines[lastContent].horizontalBorder, lines[lastContent].text.isEmpty {
            lastContent -= 1
            blankGap += 1
        }
        guard lastContent >= 0, !lines[lastContent].horizontalBorder, blankGap <= 3 else { return nil }

        let maxPromptLines = 6
        let maxDetailLines = 12

        // Upward from `lastContent` (stopping at a horizontal border or after
        // maxDetailLines + 2 lines), the nearest question line ending in '?'.
        var qEnd = -1
        var k = lastContent
        while k >= 0, lastContent - k <= maxDetailLines + 2 {
            if lines[k].horizontalBorder { break }
            if lines[k].text.hasSuffix("?") {
                qEnd = k
                break
            }
            k -= 1
        }

        var questionText = ""
        var detailText = ""
        if qEnd >= 0 {
            // The contiguous non-empty question paragraph ending at qEnd.
            var qLines: [String] = []
            var qStart = qEnd
            while qStart >= 0, !lines[qStart].horizontalBorder, !lines[qStart].text.isEmpty, qLines.count < maxPromptLines {
                qLines.append(lines[qStart].text)
                qStart -= 1
            }
            qStart += 1
            questionText = qLines.reversed().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

            // Detail between the question and the choices (Codex's layout).
            var between: [String] = []
            for m in (qEnd + 1)..<bestStart {
                if lines[m].horizontalBorder { break }
                between.append(lines[m].text)
            }
            detailText = formatDetail(between, maxLines: maxDetailLines)

            // The question sits right on the choices (Claude Code's layout): the
            // context block above it, stopping at a horizontal border, a double
            // blank gap, or after maxDetailLines lines.
            if detailText.isEmpty {
                var d = qStart - 1
                var leadBlank = 0
                while d >= 0, !lines[d].horizontalBorder, lines[d].text.isEmpty {
                    d -= 1
                    leadBlank += 1
                }
                if d >= 0, !lines[d].horizontalBorder, leadBlank <= 2 {
                    var above: [String] = []
                    var prevBlank = false
                    while d >= 0 {
                        defer { d -= 1 }
                        if lines[d].horizontalBorder { break }
                        if lines[d].text.isEmpty {
                            if !prevBlank, above.count < maxDetailLines { above.append("") }
                            prevBlank = true
                            continue
                        }
                        prevBlank = false
                        if above.count >= maxDetailLines { break }
                        above.append(lines[d].text)
                    }
                    while above.last?.isEmpty == true { above.removeLast() }
                    detailText = formatDetail(above.reversed(), maxLines: maxDetailLines)
                }
            }
        } else {
            // The prompt above the choices doesn't end with '?': only the
            // nearest contiguous non-empty paragraph, as text, no detail.
            var promptLines: [String] = []
            var m = lastContent
            while m >= 0, !lines[m].horizontalBorder, !lines[m].text.isEmpty, promptLines.count < maxPromptLines {
                promptLines.append(lines[m].text)
                m -= 1
            }
            questionText = promptLines.reversed().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !questionText.isEmpty else { return nil }
        let choices = (bestStart..<bestEnd).map { Choice(key: String(parsed[$0]!.number), label: parsed[$0]!.label) }
        return AgentQuestion(text: questionText, detail: detailText, choices: choices)
    }

    // MARK: - Lines

    private struct ScreenLine {
        var text = ""
        var horizontalBorder = false
    }

    private struct ParsedChoice {
        let number: Int
        let hasCursor: Bool
        let label: String
    }

    private static func isBoxDrawing(_ c: Character) -> Bool {
        guard let u = c.unicodeScalars.first?.value, c.unicodeScalars.count == 1 else { return false }
        return (0x2500...0x257F).contains(u)
    }

    private static func isHorizontalRule(_ c: Character) -> Bool {
        guard let u = c.unicodeScalars.first?.value, c.unicodeScalars.count == 1 else { return false }
        return [0x2500, 0x2501, 0x2550, 0x2504, 0x2505, 0x2508, 0x2509].contains(u)  // ─ ━ ═ ┄ ┅ ┈ ┉
    }

    private static func isCursorGlyph(_ c: Character) -> Bool {
        c == "\u{276F}" || c == "\u{203A}" || c == ">"  // ❯ › >
    }

    private static func cleanLine(_ raw: String) -> ScreenLine {
        var line = raw
        if line.hasSuffix("\r") { line.removeLast() }
        line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return ScreenLine() }

        let chars = Array(line)
        var onlyBorders = true
        var ruleChars = 0
        for c in chars {
            if isHorizontalRule(c) { ruleChars += 1 }
            if !c.isWhitespace, !isBoxDrawing(c) {
                onlyBorders = false
                break
            }
        }
        if onlyBorders { return ScreenLine(text: "", horizontalBorder: ruleChars >= 3) }

        var start = 0
        while start < chars.count, isBoxDrawing(chars[start]) || chars[start].isWhitespace { start += 1 }
        var end = chars.count
        while end > start, isBoxDrawing(chars[end - 1]) || chars[end - 1].isWhitespace { end -= 1 }
        return ScreenLine(text: String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseChoiceLine(_ line: String) -> ParsedChoice? {
        let chars = Array(line)
        guard !chars.isEmpty else { return nil }
        var i = 0
        var hasCursor = false
        if isCursorGlyph(chars[i]) {
            hasCursor = true
            i += 1
            while i < chars.count, chars[i].isWhitespace { i += 1 }
        }
        guard i + 2 < chars.count,
              let digit = chars[i].asciiValue, (UInt8(ascii: "1")...UInt8(ascii: "9")).contains(digit),
              chars[i + 1] == ".", chars[i + 2].isWhitespace else { return nil }
        let label = String(chars[(i + 2)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        return ParsedChoice(number: Int(digit - UInt8(ascii: "0")), hasCursor: hasCursor, label: label)
    }

    /// Collapses consecutive blank lines to one, trims leading and trailing
    /// blanks, and keeps at most `maxLines` lines.
    private static func formatDetail<S: Sequence>(_ raw: S, maxLines: Int) -> String where S.Element == String {
        var out: [String] = []
        var prevBlank = true
        for s in raw {
            if s.isEmpty {
                if !prevBlank {
                    out.append("")
                    prevBlank = true
                }
                continue
            }
            out.append(s)
            prevBlank = false
        }
        while out.last?.isEmpty == true { out.removeLast() }
        if out.count > maxLines {
            out = Array(out.prefix(maxLines))
            while out.last?.isEmpty == true { out.removeLast() }
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
