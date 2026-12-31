import CortlandDaemonProtocol
import Darwin
import Foundation

// The short list a worker's report or a reviewer's verdict can carry
// (cortland-ctl's --claims; cortland-linux's queue::parseClaims), as sent:
//   {"claims": [{"what", "result", "file"?}], "not_shown": ["…"]}
// What's wrong in it is said and left out; the report or verdict stands
// whatever it is.

public struct QueueClaims: Sendable {
    /// What's right in it, in the same form ([:] for nothing), `file` by its
    /// name in the item's evidence folder.
    public var kept: [String: JSONValue] = [:]
    /// What was left out, and why.
    public var problems: [String] = []

    public init(problems: [String] = []) { self.problems = problems }
}

extension Queue {
    public static let maxClaims = 5
    public static let maxGaps = 3
    /// A claim's what and result together, or a gap.
    public static let maxClaimChars = 120

    private struct ClaimProblem: Error { let text: String }

    /// One line of the list: its text, with nothing in it that changes how the
    /// line around it is drawn.
    private static func claimText(_ v: JSONValue?) throws -> String {
        let raw = trimmed(v?.stringValue ?? "")
        if raw.isEmpty { throw ClaimProblem(text: "it's missing, empty or not text") }
        if raw.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) { throw ClaimProblem(text: "it's more than one line") }
        var out = String.UnicodeScalarView()
        for c in raw.unicodeScalars {
            if c.properties.isWhitespace { out.append(" ") }
            else if ![.control, .format].contains(c.properties.generalCategory) { out.append(c) }
        }
        let text = String(out).split(separator: " ").joined(separator: " ")
        if text.isEmpty { throw ClaimProblem(text: "it's empty") }
        return text
    }

    /// `claims` as it was sent with item `id`'s report or verdict.
    public static func parseClaims(_ dir: String, _ id: String, _ claims: String) -> QueueClaims {
        var out = QueueClaims()
        let sent: JSONValue
        do {
            sent = try JSONDecoder().decode(JSONValue.self, from: Data(claims.utf8))
        } catch {
            var why = ""
            if case DecodingError.dataCorrupted(let context) = error {
                why = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String ?? ""
            }
            out.problems.append("it isn't JSON" + (why.isEmpty ? "" : " (\(why.hasSuffix(".") ? String(why.dropLast()) : why))"))
            return out
        }
        guard case .object(let o) = sent else {
            out.problems.append("it isn't an object with \"claims\" and \"not_shown\"")
            return out
        }
        for k in o.keys.sorted() where k != "claims" && k != "not_shown" {
            out.problems.append("\"\(k.prefix(40))\" isn't one of its keys (claims, not_shown)")
        }
        // The entries of one key, no more than `max`, each kept as `one` says.
        func each(_ key: String, _ max: Int, _ one: (JSONValue, String) throws -> JSONValue) {
            guard let v = o[key] else { return }
            guard case .array(let a) = v else { return out.problems.append("\"\(key)\" isn't a list") }
            var kept: [JSONValue] = []
            for (i, entry) in a.prefix(max).enumerated() {
                do {
                    kept.append(try one(entry, "\(key) \(i + 1)"))
                } catch {
                    out.problems.append("\(key) \(i + 1): \((error as? ClaimProblem)?.text ?? "")")
                }
            }
            if a.count > max { out.problems.append("\(key) has \(a.count), and only the first \(max) are kept") }
            if !kept.isEmpty { out.kept[key] = .array(kept) }
        }
        func checkLength(_ n: Int) throws {
            if n > maxClaimChars { throw ClaimProblem(text: "it's \(n) characters, over \(maxClaimChars)") }
        }
        each("claims", maxClaims) { v, which in
            let c = v.objectValue ?? [:]
            func part(_ key: String) throws -> String {
                do { return try claimText(c[key]) } catch let e as ClaimProblem { throw ClaimProblem(text: "\"\(key)\": \(e.text)") }
            }
            let what = try part("what"), result = try part("result")
            try checkLength(what.utf16.count + result.utf16.count)
            var good: [String: JSONValue] = ["what": .string(what), "result": .string(result)]
            if let f = c["file"], f != .null {
                // By its name in the folder, or its whole path there, as a report cites it.
                var name = f.stringValue ?? ""
                let top = evidenceDir(dir, id) + "/"
                if name.hasPrefix(top) { name = String(name.dropFirst(top.count)) }
                switch evidenceName(dir, id, name) {
                case .success(let found): good["file"] = .string(found)
                case .failure(let e): out.problems.append("\(which) is kept without its file (\(name.prefix(200))): \(e.message)")
                }
            }
            return .object(good)
        }
        each("not_shown", maxGaps) { v, _ in
            let gap = try claimText(v)
            try checkLength(gap.utf16.count)
            return .string(gap)
        }
        return out
    }

    /// What the reply to a report or verdict with a list says of it: `claims`
    /// (how many lines were kept) and, when some weren't, `claims_note`.
    public static func noteClaims(_ reply: inout [String: JSONValue], _ claims: QueueClaims) {
        let kept = ["claims", "not_shown"].reduce(0) { $0 + (claims.kept[$1]?.arrayValue?.count ?? 0) }
        reply["claims"] = .number(Double(kept))
        if !claims.problems.isEmpty {
            reply["claims_note"] = .string("Your text is in, but not all of the --claims list: "
                + "\(claims.problems.joined(separator: "; ")). Don't send it again.")
        }
    }

    /// The list as the item keeps it (`report_claims`); "" for nothing.
    public static func claimsText(_ kept: [String: JSONValue]) -> String {
        if kept.isEmpty { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(kept)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The list, as both briefs show it (parseClaims).
    static let claimsForm = "{\"claims\": [{\"what\": \"<command>\", \"result\": \"<outcome>\", \"file\": \"<evidence file, "
        + "optional>\"}], \"not_shown\": [\"<what you didn't show>\"]}: at most \(maxClaims) and \(maxGaps), a line "
        + "under \(maxClaimChars) characters each"

    /// The evidence file `name`, as evidenceFiles lists it: only a regular file
    /// inside the item's folder, with no link on the way.
    private static func evidenceName(_ dir: String, _ id: String, _ name: String) -> Result<String, QueueError> {
        func no(_ why: String) -> Result<String, QueueError> { .failure(QueueError(why)) }
        guard isItemId(id) else { return no("not an item id") }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.utf8.contains(0) }) {
            return no("not a name in the evidence folder")
        }
        guard let folder = SandboxSessions.openFolder(evidenceDir(dir, id)) else { return no("no evidence folder") }
        let gone = "it's gone, a link or behind one, or can't be opened"
        var at = folder
        for part in parts.dropLast() {
            guard let next = SandboxSessions.openFolder(part, in: at) else { return no(gone) }
            at = next
        }
        // O_NONBLOCK: a pipe put in the file's place mustn't hang the open.
        guard let file = SandboxSessions.Descriptor(openat(at.fd, parts.last ?? "", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)) else {
            return no(gone)
        }
        guard let info = file.info, info.st_mode & S_IFMT == S_IFREG else { return no("not a regular file") }
        // Where they are now: a folder on the way may have been moved out.
        guard let top = place(folder), let there = place(file), there.hasPrefix(top + "/") else {
            return no("outside the evidence folder")
        }
        return .success(String(there.dropFirst(top.count + 1)))
    }

    private static func place(_ held: SandboxSessions.Descriptor) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(held.fd, F_GETPATH, &buffer) == 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}
