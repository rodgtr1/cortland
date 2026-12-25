import CortlandProof
import Foundation

/// Provider-neutral permission intent. The persisted string remains tolerant so
/// configs written before Codex auto-review existed keep working: the old
/// `claude-auto` spelling now means the shared safety-reviewed mode.
public enum ApprovalMode: String, CaseIterable, Sendable {
    case ask
    case auto
    case review
    case bypass

    public init(configValue: String) {
        switch configValue.lowercased() {
        case "auto": self = .auto
        case "review", "claude-auto": self = .review
        case "bypass": self = .bypass
        default: self = .ask
        }
    }

    public var autoApprovesEdits: Bool { self != .ask }
}

public struct ApprovalConfig: Codable, Sendable {
    public var mode: String
    public var autoAllow: [String]
    public var alwaysAsk: [String]
    public var worktreeAutoApprove: Bool

    enum CodingKeys: String, CodingKey {
        case mode
        case autoAllow = "auto_allow"
        case alwaysAsk = "always_ask"
        case worktreeAutoApprove = "worktree_auto_approve"
    }

    public init(mode: String = "ask", autoAllow: [String] = [], alwaysAsk: [String] = [], worktreeAutoApprove: Bool = false) {
        self.mode = mode
        self.autoAllow = autoAllow
        self.alwaysAsk = alwaysAsk
        self.worktreeAutoApprove = worktreeAutoApprove
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = container.configValue(String.self, forKey: .mode) ?? mode
        autoAllow = container.configValue([String].self, forKey: .autoAllow) ?? autoAllow
        alwaysAsk = container.configValue([String].self, forKey: .alwaysAsk) ?? alwaysAsk
        worktreeAutoApprove = container.configValue(Bool.self, forKey: .worktreeAutoApprove) ?? worktreeAutoApprove
    }

    /// True when edits should be approved without a popup.
    public var autoApprove: Bool {
        ApprovalMode(configValue: mode).autoApprovesEdits
    }
}

/// What a user-granted "approve & remember" allowance covers. Each is one
/// pane's, for as long as the pane is open: cortlandd keeps it when the app
/// quits and keeps its sessions, and hands it to the next cortlandd.
public enum RememberScope: String, Sendable {
    case none       // This edit alone
    case file       // This exact file
    case folder     // This folder and everything under it
    case session    // Every edit in the pane

    public static func parse(_ text: String?) -> RememberScope? {
        guard let text, !text.isEmpty else { return RememberScope.none }
        switch text {
        case "none": return RememberScope.none
        case "file": return .file
        case "folder": return .folder
        case "session": return .session
        default: return nil
        }
    }
}

/// The outcome of a diff-approval decision: whether the edit was accepted, and
/// whether the user asked to remember the decision for similar future edits.
public struct ApprovalOutcome: Sendable {
    public let accepted: Bool
    public let remember: RememberScope

    public init(accepted: Bool, remember: RememberScope) {
        self.accepted = accepted
        self.remember = remember
    }

    public static let rejected = ApprovalOutcome(accepted: false, remember: .none)
}

/// Session-scoped allowances the user granted through "approve & remember".
/// In memory only; cortlandd's outlive the app (see `RememberScope`).
public struct SessionApprovals: Sendable {
    public var sessionWide = false
    public private(set) var files: Set<String> = []
    public private(set) var folders: [String] = []

    public init() {}

    public mutating func record(_ scope: RememberScope, path: String) {
        let canonicalPath = ApprovalPolicy.canonical(path)
        switch scope {
        case .none:
            break
        case .file:
            files.insert(canonicalPath)
        case .folder:
            folders.append((canonicalPath as NSString).deletingLastPathComponent)
        case .session:
            sessionWide = true
        }
    }

    public func allows(_ path: String) -> Bool {
        if sessionWide { return true }
        let canonicalPath = ApprovalPolicy.canonical(path)
        if files.contains(canonicalPath) { return true }
        return folders.contains { folder in
            canonicalPath == folder || canonicalPath.hasPrefix(folder + "/")
        }
    }
}

/// Decides whether an agent edit to a given path is approved silently or needs
/// human review. Precedence, highest first:
///   1. the pane's own proof folder, always allowed: it isn't the person's code
///   2. `always_ask` globs (fail closed on invalid patterns)
///   3. session "approve & remember" allowances
///   4. a sandboxed pane's workspace (`[sandbox] auto_approve`)
///   5. worktree-scoped auto-approve
///   6. `auto_allow` globs (ignore over-broad or invalid patterns)
///   7. the mode: full access allows any path, the Auto modes one inside the
///      pane's project (or a queue item's evidence folder), ask none
public enum ApprovalPolicy {
    public enum Decision: Equatable, Sendable { case ask(AskReason), allow }

    /// The rule that made an edit wait for review.
    public enum AskReason: Equatable, Sendable {
        case alwaysAsk
        /// The mode is Ask.
        case askMode
        /// An Auto mode, and the pane has no project.
        case noProject
        /// An Auto mode, and the file is outside the project folder of this name.
        case outsideProject(String)

        /// As the approval card says it. The Linux app has the same words.
        public var text: String {
            switch self {
            case .alwaysAsk: return "Matches an always_ask rule, so it is always reviewed."
            case .askMode: return "Approvals are set to Ask, so every edit is reviewed."
            case .noProject: return "This pane has no project, so every edit is reviewed."
            case .outsideProject(let name): return "Outside this pane's project, \(name)."
            }
        }

        /// What cortlandd sends the window, and the next cortlandd: a code and,
        /// outside a project, its name.
        public var code: String {
            switch self {
            case .alwaysAsk: return "always_ask"
            case .askMode: return "ask_mode"
            case .noProject: return "no_project"
            case .outsideProject: return "outside_project"
            }
        }

        public var projectName: String? {
            if case .outsideProject(let name) = self { return name }
            return nil
        }

        public init?(code: String?, projectName: String?) {
            switch code {
            case "always_ask": self = .alwaysAsk
            case "ask_mode": self = .askMode
            case "no_project": self = .noProject
            case "outside_project":
                guard let projectName else { return nil }
                self = .outsideProject(projectName)
            default: return nil
            }
        }
    }

    public static func decide(
        path: String,
        mode: ApprovalMode,
        autoAllow: [String],
        alwaysAsk: [String],
        session: SessionApprovals,
        sandboxRoot: String? = nil,
        workingRoot: String? = nil,
        worktreeAutoApprove: Bool = false,
        projectRoot: String? = nil,
        evidenceFolder: String? = nil,
        paneID: String? = nil
    ) -> Decision {
        let canonicalPath = canonical(path)
        if let paneID, isInProofFolder(canonicalPath, paneID: paneID) { return .allow }
        for pattern in alwaysAsk {
            switch globMatch(pattern, canonicalPath: canonicalPath) {
            case .match, .invalid:
                return .ask(.alwaysAsk)
            case .noMatch:
                continue
            }
        }
        if session.allows(canonicalPath) { return .allow }
        // The sandbox already keeps the agent to its workspace, so an edit
        // there is one it could make anyway.
        if let sandboxRoot, isPath(canonicalPath, withinRoot: canonical(sandboxRoot)) {
            return .allow
        }
        if worktreeAutoApprove, let workingRoot,
           isPath(canonicalPath, withinRoot: canonical(workingRoot)) {
            return .allow
        }
        for pattern in autoAllow {
            if isOverBroad(pattern) { continue }
            if globMatch(pattern, canonicalPath: canonicalPath) == .match { return .allow }
        }
        switch mode {
        case .ask:
            return .ask(.askMode)
        case .bypass:
            return .allow
        case .auto, .review:
            let roots = [projectRoot, evidenceFolder].compactMap { $0 }
            if roots.contains(where: { isPath(canonicalPath, withinRoot: canonical($0)) }) { return .allow }
            return .ask(projectRoot.map { .outsideProject(($0 as NSString).lastPathComponent) } ?? .noProject)
        }
    }

    /// Whether `canonicalPath` is in the pane's proof folder. The folder's own
    /// links aren't followed, so one replaced by a link to elsewhere allows
    /// nothing there.
    private static func isInProofFolder(_ canonicalPath: String, paneID: String) -> Bool {
        guard let folder = ProofFolder.relativePath(paneID: paneID) else { return false }
        return isPath(canonicalPath, withinRoot: canonical(ProofFolder.temporaryFolder) + "/" + folder)
    }

    /// The project of a pane in `directory`: the root of the git checkout
    /// holding it (a linked worktree's own root), else the folder itself. The
    /// home folder and those above it are never a project, even with a `.git`:
    /// nil for a pane in one. Looks for `.git` and never runs git, since it's
    /// called for each edit.
    public static func projectRoot(from directory: String, home: String) -> String? {
        guard directory.hasPrefix("/") else { return nil }
        let folder = canonical(directory)
        let home = canonical(home)
        func isTooWide(_ path: String) -> Bool { path == "/" || isPath(home, withinRoot: path) }
        if isTooWide(folder) { return nil }
        var current = folder
        // Every folder above one that is too wide is too wide as well.
        while !isTooWide(current) {
            if FileManager.default.fileExists(atPath: (current as NSString).appendingPathComponent(".git")) {
                return current
            }
            current = (current as NSString).deletingLastPathComponent
        }
        return folder
    }

    public static func isAlwaysAsk(path: String, alwaysAsk: [String]) -> Bool {
        let canonicalPath = canonical(path)
        return alwaysAsk.contains { pattern in
            globMatch(pattern, canonicalPath: canonicalPath) != .noMatch
        }
    }

    public static func isOverBroad(_ pattern: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return true }
        let probes = [
            "/a",
            "/z/y/x/w.txt",
            "/Users/nobody/.env",
            "/etc/hosts",
        ]
        return probes.allSatisfy { globMatch(trimmed, canonicalPath: $0) == .match }
    }

    public static func isPath(_ path: String, withinRoot root: String) -> Bool {
        if path == root { return true }
        let boundary = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(boundary)
    }

    public static func canonical(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return expanded }
        if FileManager.default.fileExists(atPath: expanded) { return canonicalExisting(expanded) }
        // Foundation leaves the symlinks in a path that doesn't exist, so a new
        // file in a linked folder would keep the link's place. Resolve what does
        // exist, and add the rest.
        var existing = followingSymlinks(expanded)
        var missing: [String] = []
        while existing != "/", !FileManager.default.fileExists(atPath: existing) {
            missing.append((existing as NSString).lastPathComponent)
            existing = (existing as NSString).deletingLastPathComponent
        }
        return missing.reversed().reduce(canonicalExisting(existing)) {
            ($0 as NSString).appendingPathComponent($1)
        }
    }

    private static func canonicalExisting(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// `path` with each symlink followed and each `..` taken as the system
    /// would, whether or not the end of it exists.
    private static func followingSymlinks(_ path: String) -> String {
        var pending = Array((path as NSString).pathComponents.reversed())
        var current = "/"
        var links = 0
        while let part = pending.popLast() {
            if part == "/" || part == "." { continue }
            if part == ".." {
                current = (current as NSString).deletingLastPathComponent
                continue
            }
            let next = (current as NSString).appendingPathComponent(part)
            if links < 32, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                links += 1
                if target.hasPrefix("/") { current = "/" }
                pending.append(contentsOf: (target as NSString).pathComponents.reversed())
            } else {
                current = next
            }
        }
        return current
    }

    public static func glob(_ pattern: String, matches path: String) -> Bool {
        globMatch(pattern, canonicalPath: canonical(path)) == .match
    }

    public enum GlobResult: Sendable { case match, noMatch, invalid }

    public static func globMatch(_ pattern: String, canonicalPath path: String) -> GlobResult {
        guard !pattern.isEmpty else { return .noMatch }
        let expandedPattern = (pattern as NSString).expandingTildeInPath
        let anchored = expandedPattern.hasPrefix("/")
        let body = regexBody(expandedPattern)
        let prefix = anchored ? "^" : "(^|/)"
        guard let regex = try? NSRegularExpression(pattern: prefix + body + "$", options: [.caseInsensitive]) else {
            return .invalid
        }
        let range = NSRange(path.startIndex..., in: path)
        return regex.firstMatch(in: path, range: range) != nil ? .match : .noMatch
    }

    private static func regexBody(_ pattern: String) -> String {
        var result = ""
        let chars = Array(pattern)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "*":
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    let prevIsBoundary = (i == 0) || (chars[i - 1] == "/")
                    let afterIndex = i + 2
                    let nextIsBoundary = afterIndex >= chars.count || chars[afterIndex] == "/"
                    if prevIsBoundary && nextIsBoundary {
                        result += ".*"
                        i = afterIndex
                        if i < chars.count && chars[i] == "/" { i += 1 }
                        continue
                    }
                    result += "[^/]*"
                    i += 2
                    continue
                }
                result += "[^/]*"
            case "?":
                result += "[^/]"
            case ".", "(", ")", "+", "|", "^", "$", "{", "}", "[", "]", "\\":
                result += "\\" + String(c)
            default:
                result += String(c)
            }
            i += 1
        }
        return result
    }
}
