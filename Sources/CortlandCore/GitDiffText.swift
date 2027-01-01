import Foundation

/// Reads and writes the diff text git prints. The window and cortlandd share it.
public enum GitDiffText {
    /// Working-tree files this size or larger aren't slurped into memory to
    /// render a diff: they get a stub instead. Untracked/conflicted files are
    /// arbitrary user content (could be a multi-GB log or a binary blob).
    private static let maxDiffFileBytes = 1_000_000

    /// Parses `git diff --name-status` output: the path (a rename's or copy's
    /// destination) and the status letter, without its similarity score.
    public static func nameStatus(_ output: String) -> [(path: String, status: Character)] {
        output.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            // Rename/copy entries carry old + new paths; the destination is last.
            guard fields.count >= 2, let status = fields[0].first, let rawPath = fields.last else { return nil }
            return (unquoteGitPath(rawPath), status)
        }
    }

    public static func splitDiffByFile(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        var currentPath: String?
        var currentLines: [String] = []

        func flush() {
            if let path = currentPath, !currentLines.isEmpty {
                result[path, default: ""] += currentLines.joined(separator: "\n")
            }
            currentLines = []
        }

        for line in output.components(separatedBy: "\n") {
            if line.hasPrefix("diff --git ") {
                flush()
                currentPath = parsePathFromDiffHeader(line)
            }
            // Unmerged paths emit a bare "* Unmerged path <file>" line with no
            // diff --git header; skip it so it doesn't get appended to the
            // previous file's diff.
            if line.hasPrefix("* Unmerged path ") {
                continue
            }
            if currentPath != nil {
                currentLines.append(line)
            }
        }
        flush()
        return result
    }

    public static func parsePathFromDiffHeader(_ line: String) -> String? {
        // Quoted form: diff --git "a/pa\tth" "b/pa\tth". git C-quotes the header
        // path when it has special/non-ASCII bytes, so the extracted b-side must
        // be run back through unquoteGitPath: otherwise the key here stays
        // escaped while GitStatusEntry.path (already unquoted) does not, the
        // lookup in diffsByPath misses, and the file shows a bogus "No changes".
        if let quotedRange = line.range(of: "\"b/", options: .backwards) {
            let tail = line[quotedRange.upperBound...]
            if let closingQuote = tail.lastIndex(of: "\"") {
                return unquoteGitPath("\"" + tail[..<closingQuote] + "\"")
            }
        }
        // Plain form: diff --git a/path b/path
        if let plainRange = line.range(of: " b/", options: .backwards) {
            return String(line[plainRange.upperBound...])
        }
        return nil
    }

    /// Git quotes paths containing special characters in C style:
    /// `"name \"x\".txt"` with `\t`, `\n`, `\\`, `\"` and `\ooo` octal
    /// escapes encoding UTF-8 bytes.
    public static func unquoteGitPath(_ raw: String) -> String {
        guard raw.hasPrefix("\""), raw.hasSuffix("\""), raw.count >= 2 else { return raw }

        let inner = Array(raw.utf8.dropFirst().dropLast())
        var bytes: [UInt8] = []
        var i = 0
        while i < inner.count {
            let byte = inner[i]
            guard byte == UInt8(ascii: "\\"), i + 1 < inner.count else {
                bytes.append(byte)
                i += 1
                continue
            }

            let escape = inner[i + 1]
            switch escape {
            case UInt8(ascii: "t"):
                bytes.append(0x09)
                i += 2
            case UInt8(ascii: "n"):
                bytes.append(0x0A)
                i += 2
            case UInt8(ascii: "r"):
                bytes.append(0x0D)
                i += 2
            case UInt8(ascii: "0")...UInt8(ascii: "7"):
                var value = 0
                var digits = 0
                var j = i + 1
                while j < inner.count, digits < 3,
                      (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(inner[j]) {
                    value = value * 8 + Int(inner[j] - UInt8(ascii: "0"))
                    j += 1
                    digits += 1
                }
                bytes.append(UInt8(value & 0xFF))
                i = j
            default:
                // Covers \" and \\ along with anything unrecognized.
                bytes.append(escape)
                i += 2
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Reads a working-tree file for diffing, or nil when it's missing, too
    /// large, or looks binary (a NUL byte in the first 8KB): the caller then
    /// emits a stub rather than reading gigabytes or dumping binary garbage.
    public static func readableTextForDiff(atPath path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int,
           size > maxDiffFileBytes {
            return nil
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        if data.prefix(8000).contains(0) { return nil }   // NUL → treat as binary
        return String(data: data, encoding: .utf8)
    }

    /// A new file as git would diff it: every line added.
    public static func untrackedFileDiff(relativePath: String, repositoryRoot: String) -> String {
        let trimmedPath = relativePath.hasSuffix("/") ? String(relativePath.dropLast()) : relativePath
        let filePath = URL(fileURLWithPath: repositoryRoot).appendingPathComponent(trimmedPath).path

        // A fully-untracked directory (e.g. a nested git repo git won't recurse
        // into) arrives as a single "?? dir/" entry. There's no file to read, so
        // surface a note instead of throwing and falling back to a blank
        // "No changes" the user can't interpret.
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: filePath, isDirectory: &isDirectory),
           isDirectory.boolValue {
            var diffOutput = "diff --git a/\(trimmedPath) b/\(trimmedPath)\n"
            diffOutput += "new file\n"
            diffOutput += "--- /dev/null\n"
            diffOutput += "+++ b/\(trimmedPath)\n"
            diffOutput += "@@ -0,0 +1,1 @@\n"
            diffOutput += "+(untracked directory — likely a nested repository; open it to view its contents)\n"
            return diffOutput
        }

        guard let content = readableTextForDiff(atPath: filePath) else {
            var stub = "diff --git a/\(trimmedPath) b/\(trimmedPath)\n"
            stub += "new file\n"
            stub += "--- /dev/null\n"
            stub += "+++ b/\(trimmedPath)\n"
            stub += "@@ -0,0 +1,1 @@\n"
            stub += "+(file too large or binary to preview)\n"
            return stub
        }
        // Split on "\n" alone: `.newlines` treats CRLF as two breaks, which put
        // a blank added line after every line of a CRLF file.
        let lines = content.components(separatedBy: "\n").map { line in
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }

        var diffOutput = "diff --git a/\(trimmedPath) b/\(trimmedPath)\n"
        diffOutput += "new file\n"
        diffOutput += "--- /dev/null\n"
        diffOutput += "+++ b/\(trimmedPath)\n"
        diffOutput += "@@ -0,0 +1,\(lines.count) @@\n"
        for line in lines {
            diffOutput += "+\(line)\n"
        }

        return diffOutput
    }
}
