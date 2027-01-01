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
    /// TOML. A list keeps its comments and the items that are still in it. A
    /// missing key goes after the last one in its section, and a missing
    /// section at the end of the file.
    mutating func set(_ path: [String], to value: String) {
        let layout = Layout(bytes)
        if let entry = layout.entries.first(where: { $0.path == path }) {
            if entry.items != nil, let items = Self.items(of: value) {
                setItems(items, at: path)
            } else {
                bytes.replaceSubrange(entry.value, with: Array(value.utf8))
            }
            return
        }
        let section = Array(path.dropLast())
        if let empty = layout.entries.first(where: { $0.path == section }) {
            // `editor = {}`; one with keys in it has a sibling, below.
            if !layout.entries.contains(where: { $0.path.count > section.count && $0.path.starts(with: section) }) {
                bytes.replaceSubrange(empty.value, with: Array("{ \(Self.key(path.suffix(1))) = \(value) }".utf8))
                return
            }
        }
        if let sibling = layout.entries.last(where: {
            $0.path.count > section.count && $0.path.starts(with: section) && $0.table.count < path.count
        }) {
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

    /// Adds a table to the `[[array]]` at `path`: `values` are its keys, with
    /// what they're set to written as TOML.
    mutating func append(_ values: [(key: String, value: String)], to path: [String]) {
        let lines = values.map { "\(Self.key([$0.key])) = \($0.value)" }
        if let entry = Layout(bytes).entries.first(where: { $0.path == path }), let items = entry.items {
            // `hosts = [{ … }]` can't have a `[[remote.hosts]]` too.
            insertItems(["{ \(lines.joined(separator: ", ")) }"], before: items.count, of: items, in: entry.value)
            return
        }
        if let last = bytes.last {
            bytes += Array((last == UInt8(ascii: "\n") ? "\n" : "\n\n").utf8)
        }
        bytes += Array(("[[\(Self.key(path[...]))]]\n" + lines.joined(separator: "\n") + "\n").utf8)
    }

    /// Removes the line that sets `path`.
    mutating func remove(_ path: [String]) {
        guard let entry = Layout(bytes).entries.first(where: { $0.path == path }), !entry.inline else { return }
        let start = bytes[..<entry.start].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
        let end = bytes[entry.value.upperBound...].firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? bytes.count
        bytes.removeSubrange(start..<end)
    }

    /// Makes the list at `path` hold `new`. Items in both stay where they are,
    /// a changed one is replaced where it was, and comments are never removed.
    private mutating func setItems(_ new: [String], at path: [String]) {
        guard let entry = Layout(bytes).entries.first(where: { $0.path == path }), let old = entry.items else { return }
        let difference = new.map(Self.canonical).difference(from: old.map { Self.canonical(text(in: $0.range)) })
        var removed: Set<Int> = [], inserted: Set<Int> = []
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        // Each run of old items that a run of new ones takes the place of.
        var runs: [(old: Range<Int>, new: Range<Int>)] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            let start = (i, j)
            while removed.contains(i) { i += 1 }
            while inserted.contains(j) { j += 1 }
            if start != (i, j) { runs.append((start.0..<i, start.1..<j)) }
            i += 1
            j += 1
        }
        // From the end, so the places still to edit don't move.
        for run in runs.reversed() {
            let shared = min(run.old.count, run.new.count)
            for index in run.old.dropFirst(shared).reversed() { removeItem(old[index]) }
            let added = Array(new[run.new.dropFirst(shared)])
            if !added.isEmpty {
                insertItems(added, before: run.old.lowerBound + shared, of: old, in: entry.value)
            }
            for (index, item) in zip(run.old, run.new).reversed() {
                bytes.replaceSubrange(old[index].range, with: Array(new[item].utf8))
            }
        }
        // No comma after the last item unless there was one.
        if old.last?.comma == nil, let last = Layout(bytes).entries.first(where: { $0.path == path })?.items?.last,
           let comma = last.comma {
            bytes.removeSubrange(comma..<endOfSpaces(from: comma + 1))
        }
    }

    /// Removes an item and its comma, and its line if that leaves it empty.
    private mutating func removeItem(_ item: Layout.Item) {
        if let comma = item.comma { bytes.removeSubrange(comma..<endOfSpaces(from: comma + 1)) }
        bytes.removeSubrange(item.range)
        let start = startOfLine(item.range.lowerBound)
        guard let newline = bytes[item.range.lowerBound...].firstIndex(of: UInt8(ascii: "\n")),
              bytes[start..<newline].allSatisfy({ " \t\r".utf8.contains($0) }) else { return }
        bytes.removeSubrange(start...newline)
    }

    /// Adds items so they come before `old[index]`, or last. Below an item
    /// that has a line to itself, they get lines too.
    private mutating func insertItems(_ items: [String], before index: Int, of old: [Layout.Item], in list: Range<Int>) {
        if index > 0 {
            let previous = old[index - 1]
            let end = previous.range.upperBound
            let next = index < old.count ? old[index].range.lowerBound : list.upperBound - 1
            if let indent = indentation(before: previous.range.lowerBound),
               let newline = bytes[end...].firstIndex(of: UInt8(ascii: "\n")), newline < next, (previous.comma ?? end) < newline {
                let lines = items.map { indent + $0 }.joined(separator: ",\n") + (previous.comma == nil ? "\n" : ",\n")
                bytes.insert(contentsOf: Array(lines.utf8), at: newline + 1)
                if previous.comma == nil { bytes.insert(UInt8(ascii: ","), at: end) }
            } else {
                bytes.insert(contentsOf: Array(items.map { ", " + $0 }.joined().utf8), at: end)
            }
        } else if let first = old.first {
            let start = first.range.lowerBound
            let separator = indentation(before: start).map { ",\n" + $0 } ?? ", "
            bytes.insert(contentsOf: Array(items.map { $0 + separator }.joined().utf8), at: start)
        } else {
            let bracket = list.upperBound - 1
            if let indent = indentation(before: bracket) {
                let lines = items.map { "\(indent)  \($0),\n" }.joined()
                bytes.insert(contentsOf: Array(lines.utf8), at: startOfLine(bracket))
            } else {
                bytes.insert(contentsOf: Array(items.joined(separator: ", ").utf8), at: bracket)
            }
        }
    }

    private func text(in range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self)
    }

    private func startOfLine(_ index: Int) -> Int {
        bytes[..<index].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
    }

    private func endOfSpaces(from index: Int) -> Int {
        bytes[index...].firstIndex { !" \t".utf8.contains($0) } ?? bytes.count
    }

    /// The spaces before `index`, if nothing else is before it on its line.
    private func indentation(before index: Int) -> String? {
        let start = startOfLine(index)
        guard bytes[start..<index].allSatisfy({ " \t".utf8.contains($0) }) else { return nil }
        return text(in: start..<index)
    }

    /// The items of a list written as TOML; nil if it isn't a list.
    private static func items(of value: String) -> [String]? {
        let edit = ConfigFileEdit("v = \(value)")
        return Layout(edit.bytes).entries.last?.items?.map { edit.text(in: $0.range) }
    }

    /// One spelling per value, so 'a' and "a" compare equal.
    private static func canonical(_ value: String) -> String {
        (try? TOMLTable(string: "v = \(value)"))?.convert(options: [.allowUnicodeStrings]) ?? value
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

/// Where each section header and value is in the text of a TOML file. A table
/// in an array has its index in its path: `remote.hosts.0.name`.
private struct Layout {
    struct Entry {
        var path: [String]
        /// The table its key is written relative to.
        var table: [String]
        var start: Int
        var value: Range<Int>
        /// Inside `{ … }`.
        var inline: Bool
        /// What's in it, for a list.
        var items: [Item]?
    }

    struct Item {
        var range: Range<Int>
        /// Where the comma after it is.
        var comma: Int?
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
        var table: [String] = [], counts: [[String]: Int] = [:]
        while true {
            skip(" \t\r\n")
            guard i < bytes.count else { return }
            if at("[") {
                let isArray = at("[[")
                i += isArray ? 2 : 1
                guard var path = readKey() else { return }
                i += isArray ? 2 : 1
                if isArray {
                    let index = counts[path, default: 0]
                    counts[path] = index + 1
                    path.append(String(index))
                }
                table = path
                headers.append((path, i))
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
                let written = String(decoding: bytes[start..<i], as: UTF8.self)
                // TOMLKit reads the escapes in a "quoted" key.
                let hasEscapes = written.hasPrefix("\"") && written.contains("\\")
                let decoded = hasEscapes ? (try? TOMLTable(string: "\(written) = 0"))?.keys.first : nil
                path.append(decoded ?? String(written.dropFirst().dropLast()))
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
        var items: [Item]?
        if at("[") {
            guard let read = readItems(path: path) else { return false }
            items = read
        } else {
            guard skipValue(path: path) else { return false }
        }
        if let path, let table {
            entries.append(Entry(path: path, table: table, start: start, value: valueStart..<i, inline: inline, items: items))
        }
        return true
    }

    /// Moves past a value, recording what's in an inline table at `path`.
    private mutating func skipValue(path: [String]?) -> Bool {
        if at("\"") || at("'") {
            skipString()
        } else if at("[") {
            return readItems(path: nil) != nil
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

    /// Reads `[a, b]` at `path`; nil if it doesn't end.
    private mutating func readItems(path: [String]?) -> [Item]? {
        var items: [Item] = []
        i += 1
        while true {
            skip(" \t\r\n")
            guard i < bytes.count else { return nil }
            if at("]") {
                i += 1
                return items
            }
            if at(",") {
                if !items.isEmpty { items[items.count - 1].comma = i }
                i += 1
                continue
            }
            let start = i
            guard skipValue(path: path.map { $0 + [String(items.count)] }) else { return nil }
            items.append(Item(range: start..<i, comma: nil))
        }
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
