import Foundation

/// Pane names and short ids, and finding a pane by either. Every control-socket
/// request that targets a pane takes a pane id, or in its place a short id
/// ("482", "#482"), a pane's name, or a single-pane tab's title. The same
/// contract as Cortland for Linux (docs/protocol.md §13.1 there).
nonisolated enum PaneNames {
    struct Pane: Equatable {
        /// The pane's UUID, lowercase.
        let id: String
        /// Empty when unnamed.
        var name: String = ""
        var tabID: String = ""
        /// The title the tab bar shows.
        var tabTitle: String = ""
        /// A task worker's id ("tk3f9.2"), checked before short ids and names.
        var alias: String = ""
    }

    /// The short id people use for a pane, without the "#": the last 3
    /// characters of its id, longer only when another id in `allIDs` ends the
    /// same way.
    static func shortID(_ id: String, allIDs: [String]) -> String {
        let lower = id.lowercased()
        let others = allIDs.map { $0.lowercased() }.filter { $0 != lower }
        var length = 3
        while length < lower.count {
            let tail = String(lower.suffix(length))
            if !others.contains(where: { $0.hasSuffix(tail) }) { return tail }
            length += 1
        }
        return lower
    }

    /// A new pane id: a random UUID whose last 3 characters are digits that no
    /// id in `taken` ends with, so its short id is 3 digits and unique ("482").
    static func newPaneID(taken: [String]) -> UUID {
        let takenLower = taken.map { $0.lowercased() }
        var id = UUID()
        // About 1 in 4 UUIDs ends in three digits; with at most a few dozen
        // panes open nearly every one of those is free. The cap only guards the
        // loop; shortID lengthens a short id that ends up shared.
        for _ in 0..<400 {
            id = UUID()
            let tail = String(id.uuidString.lowercased().suffix(3))
            guard tail.allSatisfy({ $0.isASCII && $0.isNumber }) else { continue }
            if !takenLower.contains(where: { $0.hasSuffix(tail) }) { return id }
        }
        return id
    }

    enum NameError: Error, Equatable {
        case tooLong, controlCharacters, looksLikeID, looksLikeShortID

        var message: String {
            switch self {
            case .tooLong: return "Pane names are at most 64 characters"
            case .controlCharacters: return "Pane names can't contain control characters"
            case .looksLikeID: return "A pane name can't look like a pane id"
            case .looksLikeShortID: return "A pane name can't look like a short pane id (\"#482\")"
            }
        }
    }

    /// A name as it will be stored: trimmed, at most 64 characters, no control
    /// or format characters, not shaped like a pane id or a short id. An empty
    /// result clears the name.
    static func normalized(_ raw: String) -> Result<String, NameError> {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count > 64 { return .failure(.tooLong) }
        let disallowed = CharacterSet.controlCharacters.union(.illegalCharacters)
        if name.unicodeScalars.contains(where: {
            disallowed.contains($0) || $0.properties.generalCategory == .format
        }) {
            return .failure(.controlCharacters)
        }
        if UUID(uuidString: name) != nil { return .failure(.looksLikeID) }
        if looksLikeShortID(name) { return .failure(.looksLikeShortID) }
        return .success(name)
    }

    /// The pane other than `exceptID` already named `name` (ignoring case).
    static func holder(of name: String, in panes: [Pane], except exceptID: String? = nil) -> String? {
        guard !name.isEmpty else { return nil }
        return panes.first { $0.id != exceptID && same($0.name, name) }?.id
    }

    /// The pane `target` refers to, in this order:
    ///   1. a pane id (any case);
    ///   2. a task worker's id ("tk3f9.2"), ignoring case;
    ///   3. a short id, with or without its "#";
    ///   4. a pane's name, ignoring case;
    ///   5. a tab's title, ignoring case, when that tab has exactly one pane.
    /// A short id and a name that pick different panes is an error, not a guess.
    /// Short ids are computed against `allIDs` when given (the app passes
    /// every live pane, the set its UI uses), else against `panes`.
    static func resolve(_ target: String, in panes: [Pane], allIDs: [String]? = nil) -> Result<String, ResolveError> {
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .failure(ResolveError("No pane given")) }

        if let uuid = UUID(uuidString: t) {
            let id = uuid.uuidString.lowercased()
            return panes.contains { $0.id == id } ? .success(id) : .failure(ResolveError("Pane not found"))
        }

        if let worker = panes.first(where: { !$0.alias.isEmpty && same($0.alias, t) }) {
            return .success(worker.id)
        }

        let allIDs = allIDs ?? panes.map(\.id)
        let hashed = t.hasPrefix("#")
        let bare = hashed ? String(t.dropFirst()) : t
        let byShortID = bare.isEmpty ? nil : panes.last { same(shortID($0.id, allIDs: allIDs), bare) }?.id
        if hashed {
            if let byShortID { return .success(byShortID) }
            return .failure(ResolveError("No pane has the short id \(t)"))
        }

        // Names are unique, but check anyway rather than pick one silently.
        let named = panes.filter { same($0.name, t) }
        if let byShortID {
            if named.isEmpty || (named.count == 1 && named[0].id == byShortID) { return .success(byShortID) }
            return .failure(ResolveError(
                "\"\(t)\" is both pane #\(t)'s short id and another pane's name; use #\(t) for the first or the full id"))
        }
        if named.count == 1 { return .success(named[0].id) }
        if named.count > 1 {
            return .failure(ResolveError(
                "Several panes are named \"\(t)\": \(named.map(\.id).joined(separator: ", "))"))
        }

        var tabs: [String] = []  // matching tab ids, in pane order
        for pane in panes where same(pane.tabTitle, t) && !tabs.contains(pane.tabID) {
            tabs.append(pane.tabID)
        }
        if tabs.count > 1 {
            return .failure(ResolveError("Several tabs are titled \"\(t)\"; name a pane or use its id"))
        }
        if let tab = tabs.first {
            let inTab = panes.filter { $0.tabID == tab }
            if inTab.count == 1 { return .success(inTab[0].id) }
            let choices = inTab.map { describe($0, allIDs: allIDs) }.joined(separator: ", ")
            return .failure(ResolveError(
                "Tab \"\(t)\" has \(inTab.count) panes; use a pane's name or id: \(choices)"))
        }
        return .failure(ResolveError("No pane or tab named \"\(t)\""))
    }

    struct ResolveError: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    // MARK: - Private

    private static func same(_ a: String, _ b: String) -> Bool {
        a.caseInsensitiveCompare(b) == .orderedSame
    }

    private static func looksLikeShortID(_ s: String) -> Bool {
        if s.hasPrefix("#") {
            let hex = s.dropFirst()
            return (3...12).contains(hex.count) && hex.allSatisfy { $0.isASCII && $0.isHexDigit }
        }
        return (3...12).contains(s.count) && s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// "reviewer (#482)" or just "#482", for listing candidates in an error.
    private static func describe(_ pane: Pane, allIDs: [String]) -> String {
        let tag = "#" + shortID(pane.id, allIDs: allIDs)
        return pane.name.isEmpty ? tag : "\(pane.name) (\(tag))"
    }
}
