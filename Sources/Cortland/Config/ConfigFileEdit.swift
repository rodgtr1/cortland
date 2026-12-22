import Foundation
import TOMLKit

/// Edits single values in the text of a TOML file and leaves the rest as it
/// was. Only for text that already parses: it finds where each value is and
/// doesn't check the syntax.
struct ConfigFileEdit {
    private var bytes: [UInt8]

    var text: String { String(decoding: bytes, as: UTF8.self) }

    init(_ text: String) {
        bytes = Array(text.utf8)
    }

    /// Sets the value at `path` (section, then key) to `value`, written as
    /// TOML. A missing key goes after the last one in its section, and a
    /// missing section at the end of the file.
    mutating func set(_ path: [String], to value: String) {
        let layout = Layout(bytes)
        if let entry = layout.entries.first(where: { $0.path == path }) {
            bytes.replaceSubrange(entry.value, with: Array(value.utf8))
            return
        }
        let section = Array(path.dropLast())
        if let sibling = layout.entries.last(where: { $0.path.dropLast() == path.dropLast() }) {
            // Relative to the sibling's own table, so `font.size = 13` at the
            // top of the file gets a `font.family` beside it.
            let line = "\(Self.key(path.dropFirst(sibling.table.count))) = \(value)"
            if sibling.inline {
                bytes.insert(contentsOf: Array(", \(line)".utf8), at: sibling.value.upperBound)
            } else {
                insertLine(line, after: sibling.value.upperBound)
            }
        } else if let header = layout.headers.first(where: { $0.path == section }) {
            insertLine("\(Self.key(path.suffix(1))) = \(value)", after: header.end)
        } else {
            if let last = bytes.last {
                bytes += Array((last == UInt8(ascii: "\n") ? "\n" : "\n\n").utf8)
            }
            bytes += Array("[\(Self.key(section[...]))]\n\(Self.key(path.suffix(1))) = \(value)\n".utf8)
        }
    }

    /// Removes the line that sets `path`.
    mutating func remove(_ path: [String]) {
        guard let entry = Layout(bytes).entries.first(where: { $0.path == path }), !entry.inline else { return }
        let start = bytes[..<entry.start].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
        let end = bytes[entry.value.upperBound...].firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? bytes.count
        bytes.removeSubrange(start..<end)
    }

    /// Adds `line` below the line that `index` is on.
    private mutating func insertLine(_ line: String, after index: Int) {
        if let newline = bytes[index...].firstIndex(of: UInt8(ascii: "\n")) {
            bytes.insert(contentsOf: Array("\(line)\n".utf8), at: newline + 1)
        } else {
            bytes += Array("\n\(line)\n".utf8)
        }
    }

    /// A dotted key, with quotes around the parts that need them.
    private static func key(_ path: ArraySlice<String>) -> String {
        path.map { part in
            if !part.isEmpty, part.utf8.allSatisfy(Layout.isBareKeyByte) { return part }
            return "\"" + part.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }.joined(separator: ".")
    }
}

/// Where each section header and value is in the text of a TOML file.
private struct Layout {
    struct Entry {
        var path: [String]
        /// The table its key is written relative to.
        var table: [String]
        var start: Int
        var value: Range<Int>
        /// Inside `{ … }`.
        var inline: Bool
    }

    private(set) var entries: [Entry] = []
    private(set) var headers: [(path: [String], end: Int)] = []
    private let bytes: [UInt8]
    private var i = 0

    static func isBareKeyByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
        // Nil under a `[[header]]`: its values have no single path.
        var table: [String]? = []
        while true {
            skip(" \t\r\n")
            guard i < bytes.count else { return }
            if at("[") {
                let isArray = at("[[")
                i += isArray ? 2 : 1
                guard let path = readKey() else { return }
                i += isArray ? 2 : 1
                table = isArray ? nil : path
                if !isArray { headers.append((path, i)) }
            } else {
                guard readEntry(in: table, inline: false) else { return }
            }
        }
    }

    private func at(_ token: String) -> Bool {
        bytes[min(i, bytes.count)...].starts(with: token.utf8)
    }

    /// Skips any of `characters`, and comments.
    private mutating func skip(_ characters: String) {
        while i < bytes.count {
            if at("#") {
                while i < bytes.count, !at("\n") { i += 1 }
            } else if characters.utf8.contains(bytes[i]) {
                i += 1
            } else {
                return
            }
        }
    }

    /// Reads `a."b".c`; nil if there's no key here.
    private mutating func readKey() -> [String]? {
        var path: [String] = []
        while true {
            skip(" \t")
            let start = i
            if at("\"") || at("'") {
                skipString()
                guard i - start >= 2 else { return nil }
                path.append(String(decoding: bytes[(start + 1)..<(i - 1)], as: UTF8.self))
            } else {
                while i < bytes.count, Self.isBareKeyByte(bytes[i]) { i += 1 }
                guard i > start else { return nil }
                path.append(String(decoding: bytes[start..<i], as: UTF8.self))
            }
            skip(" \t")
            guard at(".") else { return path }
            i += 1
        }
    }

    /// Reads `key = value`; false if there isn't one here.
    private mutating func readEntry(in table: [String]?, inline: Bool) -> Bool {
        let start = i
        guard let key = readKey(), at("=") else { return false }
        i += 1
        skip(" \t")
        let path = table.map { $0 + key }
        let valueStart = i
        guard skipValue(path: path) else { return false }
        if let path, let table {
            entries.append(Entry(path: path, table: table, start: start, value: valueStart..<i, inline: inline))
        }
        return true
    }

    /// Moves past a value, recording what's in an inline table at `path`.
    private mutating func skipValue(path: [String]?) -> Bool {
        if at("\"") || at("'") {
            skipString()
        } else if at("[") {
            i += 1
            while true {
                skip(" \t\r\n,")
                guard i < bytes.count else { return false }
                if at("]") { break }
                guard skipValue(path: nil) else { return false }
            }
            i += 1
        } else if at("{") {
            i += 1
            while true {
                skip(" \t\r\n,")
                guard i < bytes.count else { return false }
                if at("}") { break }
                guard readEntry(in: path, inline: true) else { return false }
            }
            i += 1
        } else {
            let start = i
            while i < bytes.count, !",]}#\r\n".utf8.contains(bytes[i]) { i += 1 }
            while i > start, bytes[i - 1] == UInt8(ascii: " ") || bytes[i - 1] == UInt8(ascii: "\t") { i -= 1 }
            return i > start
        }
        return true
    }

    private mutating func skipString() {
        let quote = at("\"") ? "\"" : "'"
        let isMultiline = at(String(repeating: quote, count: 3))
        let end = isMultiline ? String(repeating: quote, count: 3) : quote
        i += end.utf8.count
        while i < bytes.count, !at(end) {
            i += quote == "\"" && at("\\") ? 2 : 1
        }
        i = min(i + end.utf8.count, bytes.count)
        // A multi-line string can end with up to two quotes of its own.
        if isMultiline {
            for _ in 0..<2 where at(quote) { i += 1 }
        }
    }
}
