import Foundation

/// Pane names and short ids, and finding a pane by either. Every control-socket
/// request that targets a pane takes a pane id, or in its place a short id
/// ("482", "#482"), a pane's name, or a single-pane tab's title.
public enum PaneNames {
    public struct Pane: Equatable, Sendable {
        public let id: String
        public var name: String
        public var tabID: String
        public var tabTitle: String
        public var alias: String

        public init(id: String, name: String = "", tabID: String = "", tabTitle: String = "", alias: String = "") {
            self.id = id
            self.name = name
            self.tabID = tabID
            self.tabTitle = tabTitle
            self.alias = alias
        }
    }

    public static func shortID(_ id: String, allIDs: [String]) -> String {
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

    public static func newPaneID(taken: [String]) -> UUID {
        let takenLower = taken.map { $0.lowercased() }
        var id = UUID()
        for _ in 0..<400 {
            id = UUID()
            let tail = String(id.uuidString.lowercased().suffix(3))
            guard tail.allSatisfy({ $0.isASCII && $0.isNumber }) else { continue }
            if !takenLower.contains(where: { $0.hasSuffix(tail) }) { return id }
        }
        return id
    }

    public enum NameError: Error, Equatable, Sendable {
        case tooLong, controlCharacters, looksLikeID, looksLikeShortID

        public var message: String {
            switch self {
            case .tooLong: return "Pane names are at most 64 characters"
            case .controlCharacters: return "Pane names can't contain control characters"
            case .looksLikeID: return "A pane name can't look like a pane id"
            case .looksLikeShortID: return "A pane name can't look like a short pane id (\"#482\")"
            }
        }
    }

    public static func normalized(_ raw: String) -> Result<String, NameError> {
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

    public static func holder(of name: String, in panes: [Pane], except exceptID: String? = nil) -> String? {
        guard !name.isEmpty else { return nil }
        return panes.first { $0.id != exceptID && same($0.name, name) }?.id
    }

    public static func resolve(_ target: String, in panes: [Pane], allIDs: [String]? = nil) -> Result<String, ResolveError> {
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

        var tabs: [String] = []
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

    public struct ResolveError: Error, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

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

    private static func describe(_ pane: Pane, allIDs: [String]) -> String {
        let tag = "#" + shortID(pane.id, allIDs: allIDs)
        return pane.name.isEmpty ? tag : "\(pane.name) (\(tag))"
    }
}
