import Darwin
import Foundation

/// How much of what a warning flags is ignored.
public enum RiskScope: String, Sendable, CaseIterable {
    /// This finding, until what it flags changes.
    case warning
    /// This rule in this file.
    case file
    /// This rule anywhere in the repository.
    case project
}

/// One thing the person chose to ignore.
public struct RiskIgnore: Equatable, Sendable {
    /// For `RiskIgnoreStore.remove`.
    public var id: String
    public var scope: RiskScope
    public var rule: String
    /// Empty for `.project`.
    public var path: String
    /// Only for `.warning`.
    public var fingerprint: String
    /// "possible Stripe key in pay.ts:14"
    public var label: String
    public var at: Date

    /// What ignoring `finding` at `scope` stores. Its id is the same however
    /// often it's made, so adding it twice keeps one.
    public init(finding f: RiskFinding, scope: RiskScope, at: Date = Date()) {
        self.scope = scope
        rule = f.rule
        path = scope == .project ? "" : f.path
        fingerprint = scope == .warning ? f.fingerprint : ""
        id = String(RiskScan.fingerprint(rule, path, [scope.rawValue, fingerprint]).prefix(16))
        let title = RiskScan.rules.first { $0.id == f.rule }?.title ?? f.rule
        switch scope {
        case .warning: label = f.message
        case .file: label = "Any “\(title)” warning in \(f.path)"
        case .project: label = "Any “\(title)” warning in this project"
        }
        // Whole seconds, as the file keeps it.
        self.at = Date(timeIntervalSince1970: at.timeIntervalSince1970.rounded(.down))
    }

    init?(json o: [String: Any]) {
        guard let id = o["id"] as? String, !id.isEmpty,
              let scope = (o["scope"] as? String).flatMap(RiskScope.init(rawValue:)),
              let rule = o["rule"] as? String, !rule.isEmpty else { return nil }
        self.id = id
        self.scope = scope
        self.rule = rule
        path = o["path"] as? String ?? ""
        fingerprint = o["fingerprint"] as? String ?? ""
        label = o["label"] as? String ?? ""
        at = (o["at"] as? String).flatMap { RiskIgnore.dateFormat.date(from: $0) } ?? .distantPast
        if scope != .project && path.isEmpty { return nil }
        if scope == .warning && fingerprint.isEmpty { return nil }
    }

    var json: [String: Any] {
        var o: [String: Any] = ["id": id, "scope": scope.rawValue, "rule": rule, "label": label, "at": Self.dateFormat.string(from: at)]
        if scope != .project { o["path"] = path }
        if scope == .warning { o["fingerprint"] = fingerprint }
        return o
    }

    /// Whether it ignores `f`.
    public func covers(_ f: RiskFinding) -> Bool {
        guard rule == f.rule else { return false }
        switch scope {
        case .warning: return fingerprint == f.fingerprint
        case .file: return path == f.path
        case .project: return true
        }
    }

    /// "2026-12-17T12:00:00Z", as Cortland for Linux writes it.
    nonisolated(unsafe) static let dateFormat: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}

/// What the person chose to ignore, by main repository
/// (`Verify.mainRepository`), so worktrees share it. Kept outside the project,
/// where no file in it can silence the alarm: `~/.config/cortland/risk-ignores.json`,
/// in Cortland for Linux's format
/// (`{"version": 1, "repositories": {repository: [ignore, ...]}}`).
///
/// A file that can't be read ignores nothing, and is left as it is: changes to
/// it fail until the person fixes or deletes it.
public final class RiskIgnoreStore: Sendable {
    public let path: String

    /// Empty: `defaultPath`.
    public init(path: String = "") {
        self.path = path.isEmpty ? Self.defaultPath : path
    }

    public static var defaultPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".config/cortland/risk-ignores.json")
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case message(String)
        public var description: String {
            switch self { case .message(let m): return m }
        }
    }

    /// Adds an ignore for `finding`, or finds the same one already there.
    /// Adding what's there succeeds.
    @discardableResult
    public func add(repository: String, finding: RiskFinding, scope: RiskScope) throws(Failure) -> RiskIgnore {
        let entry = RiskIgnore(finding: finding, scope: scope)
        var result = entry
        try change(repository: repository) { entries in
            if let there = entries.first(where: { $0.id == entry.id }) {
                result = there
                return
            }
            entries.append(entry)
        }
        return result
    }

    /// Removing what isn't there succeeds.
    public func remove(repository: String, id: String) throws(Failure) {
        try change(repository: repository) { entries in entries.removeAll { $0.id == id } }
    }

    public func list(repository: String) throws(Failure) -> [RiskIgnore] {
        let all = try load()
        return Self.entries(all[Verify.cleanPath(repository)])
    }

    /// Every repository's, newest first.
    public func all() throws(Failure) -> [(repository: String, ignore: RiskIgnore)] {
        let repositories = try load()
        var out: [(repository: String, ignore: RiskIgnore)] = []
        for repository in repositories.keys.sorted() {
            for i in Self.entries(repositories[repository]) { out.append((repository, i)) }
        }
        return out.enumerated().sorted { a, b in
            a.element.ignore.at != b.element.ignore.at ? a.element.ignore.at > b.element.ignore.at : a.offset < b.offset
        }.map(\.element)
    }

    /// The findings that aren't ignored. A file that can't be read ignores
    /// nothing; `error` then says why.
    public func filter(repository: String, _ findings: [RiskFinding], error: inout String?) -> [RiskFinding] {
        error = nil
        let entries: [RiskIgnore]
        do {
            entries = try list(repository: repository)
        } catch let failure {
            error = failure.description
            return findings
        }
        return findings.filter { f in !entries.contains { $0.covers(f) } }
    }

    public func filter(repository: String, _ findings: [RiskFinding]) -> [RiskFinding] {
        var error: String?
        return filter(repository: repository, findings, error: &error)
    }

    // MARK: - The file

    private static func entries(_ value: Any?) -> [RiskIgnore] {
        ((value as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap(RiskIgnore.init(json:)) }
    }

    /// The file's repositories. Anything but this version's format is an
    /// error, not an empty list: writing it back would lose what's there.
    private func load() throws(Failure) -> [String: Any] {
        func fail(_ why: String) -> Failure { .message("couldn't read \(path): \(why)") }
        let fm = FileManager.default
        let isLink = (try? fm.destinationOfSymbolicLink(atPath: path)) != nil
        guard let data = fm.contents(atPath: path) else {
            if !fm.fileExists(atPath: path) && !isLink { return [:] }
            throw fail("it can't be opened")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw fail("it isn't valid JSON")
        }
        guard let doc = parsed as? [String: Any], (doc["version"] as? NSNumber)?.intValue == 1,
              let repositories = doc["repositories"] as? [String: Any] else {
            throw fail("not a list of ignored warnings this version knows")
        }
        for entries in repositories.values {
            guard let list = entries as? [Any] else { throw fail("a project's list is damaged") }
            for e in list where (e as? [String: Any]).flatMap(RiskIgnore.init(json:)) == nil {
                throw fail("an entry is damaged")
            }
        }
        return repositories
    }

    private func change(repository: String, _ edit: (inout [RiskIgnore]) -> Void) throws(Failure) {
        guard !repository.isEmpty else { throw .message("no project to ignore it in") }
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            throw .message("couldn't create the folder \(dir)")
        }
        // Two windows adding at once keep both.
        let lock = open(path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw .message("couldn't lock \(path)") }
        defer { close(lock) }
        var locked = false
        for _ in 0..<300 {
            if flock(lock, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
            usleep(10_000)
        }
        guard locked else { throw .message("couldn't lock \(path)") }
        defer { flock(lock, LOCK_UN) }

        var all = try load()
        let key = Verify.cleanPath(repository)
        let before = Self.entries(all[key])
        var entries = before
        edit(&entries)
        if entries == before { return }
        if entries.isEmpty { all[key] = nil } else { all[key] = entries.map(\.json) }

        let doc: [String: Any] = ["version": 1, "repositories": all]
        do {
            let data = try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])
            try AtomicFile.replace(URL(fileURLWithPath: path), with: data, permissions: 0o600)
        } catch {
            throw .message("couldn't write \(path): \(error.localizedDescription)")
        }
    }
}
