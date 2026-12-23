import Foundation

/// Pure-Swift line diff used by `approval_list` so `cortlandd` never blocks its
/// kqueue loop spawning `/usr/bin/diff`.
public enum TextDiff {
    public struct Line: Codable, Equatable, Sendable {
        public let kind: String
        public let text: String
        public let oldLine: Int
        public let newLine: Int

        enum CodingKeys: String, CodingKey {
            case kind, text
            case oldLine = "old_line"
            case newLine = "new_line"
        }

        public init(kind: String, text: String, oldLine: Int, newLine: Int) {
            self.kind = kind
            self.text = text
            self.oldLine = oldLine
            self.newLine = newLine
        }
    }

    public struct Result: Equatable, Sendable {
        public let lines: [Line]
        public let added: Int
        public let removed: Int
    }

    /// `[diff] context_lines` as a diff can use it: not below 0, nor so large that adding it to a line number overflows.
    public static func contextLines(_ configured: Int) -> Int { min(max(configured, 0), 1_000_000) }

    public static func diff(old: String, new: String, context: Int = 3) -> Result {
        let context = contextLines(context)
        let oldLines = splitLines(old)
        let newLines = splitLines(new)

        var raw: [Line] = []
        let added: Int
        let removed: Int

        // Bound work so a large or dissimilar edit never stalls cortlandd's
        // single-threaded kqueue loop in quadratic CollectionDifference.
        if oldLines.count + newLines.count > 4_000 || oldLines.count * newLines.count > 200_000 {
            var prefix = 0
            while prefix < oldLines.count && prefix < newLines.count && oldLines[prefix] == newLines[prefix] {
                prefix += 1
            }
            var suffix = 0
            while suffix < (oldLines.count - prefix) && suffix < (newLines.count - prefix) &&
                    oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
                suffix += 1
            }
            let oldMidEnd = oldLines.count - suffix
            let newMidEnd = newLines.count - suffix
            removed = oldMidEnd - prefix
            added = newMidEnd - prefix
            if added == 0 && removed == 0 {
                return Result(lines: [], added: 0, removed: 0)
            }
            let maxEmit = 200
            let ctxStart = max(0, prefix - context)
            for i in ctxStart..<prefix {
                raw.append(Line(kind: "ctx", text: oldLines[i], oldLine: i + 1, newLine: i + 1))
            }
            for i in prefix..<min(oldMidEnd, prefix + maxEmit) {
                raw.append(Line(kind: "del", text: oldLines[i], oldLine: i + 1, newLine: 0))
            }
            for i in prefix..<min(newMidEnd, prefix + maxEmit) {
                raw.append(Line(kind: "add", text: newLines[i], oldLine: 0, newLine: i + 1))
            }
            let tailStart = oldLines.count - suffix
            let tailEnd = min(oldLines.count, tailStart + context)
            for k in 0..<(tailEnd - tailStart) {
                let oi = tailStart + k
                let ni = newLines.count - suffix + k
                raw.append(Line(kind: "ctx", text: oldLines[oi], oldLine: oi + 1, newLine: ni + 1))
            }
            let firstOld = raw.first(where: { $0.oldLine > 0 })?.oldLine ?? 1
            let firstNew = raw.first(where: { $0.newLine > 0 })?.newLine ?? 1
            let hunk = Line(
                kind: "hunk",
                text: "@@ -\(firstOld),\(removed) +\(firstNew),\(added) @@",
                oldLine: 0,
                newLine: 0
            )
            return Result(lines: [hunk] + raw, added: added, removed: removed)
        }

        let changes = newLines.difference(from: oldLines)
        var removedIndices = Set<Int>()
        var insertedIndices = Set<Int>()
        for change in changes {
            switch change {
            case .remove(let offset, _, _): removedIndices.insert(offset)
            case .insert(let offset, _, _): insertedIndices.insert(offset)
            }
        }

        raw.reserveCapacity(oldLines.count + insertedIndices.count)
        var oi = 0
        var ni = 0
        while oi < oldLines.count || ni < newLines.count {
            if oi < oldLines.count, removedIndices.contains(oi) {
                raw.append(Line(kind: "del", text: oldLines[oi], oldLine: oi + 1, newLine: 0))
                oi += 1
            } else if ni < newLines.count, insertedIndices.contains(ni) {
                raw.append(Line(kind: "add", text: newLines[ni], oldLine: 0, newLine: ni + 1))
                ni += 1
            } else if oi < oldLines.count, ni < newLines.count {
                raw.append(Line(kind: "ctx", text: oldLines[oi], oldLine: oi + 1, newLine: ni + 1))
                oi += 1
                ni += 1
            } else {
                break
            }
        }

        added = insertedIndices.count
        removed = removedIndices.count
        if added == 0 && removed == 0 {
            return Result(lines: [], added: 0, removed: 0)
        }

        var keep = [Bool](repeating: false, count: raw.count)
        for i in 0..<raw.count where raw[i].kind != "ctx" {
            let lo = max(0, i - context)
            let hi = min(raw.count - 1, i + context)
            for j in lo...hi { keep[j] = true }
        }

        var out: [Line] = []
        var i = 0
        while i < raw.count {
            if !keep[i] {
                i += 1
                continue
            }
            var j = i
            while j < raw.count && keep[j] { j += 1 }
            let slice = raw[i..<j]
            let firstOld = slice.first(where: { $0.oldLine > 0 })?.oldLine ?? 1
            let firstNew = slice.first(where: { $0.newLine > 0 })?.newLine ?? 1
            let countOld = slice.filter { $0.oldLine > 0 }.count
            let countNew = slice.filter { $0.newLine > 0 }.count
            out.append(Line(
                kind: "hunk",
                text: "@@ -\(firstOld),\(countOld) +\(firstNew),\(countNew) @@",
                oldLine: 0,
                newLine: 0
            ))
            out.append(contentsOf: slice)
            i = j
        }
        return Result(lines: out, added: added, removed: removed)
    }

    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines
    }
}
