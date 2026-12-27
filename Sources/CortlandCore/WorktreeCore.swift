import Foundation

/// One entry from `git worktree list --porcelain`.
public struct GitWorktree: Equatable, Sendable {
    public let path: String
    public let branch: String?
    public let head: String?
    public let isDetached: Bool
    public let isLocked: Bool
    public let isBare: Bool

    public init(path: String, branch: String?, head: String?, isDetached: Bool, isLocked: Bool, isBare: Bool) {
        self.path = path
        self.branch = branch
        self.head = head
        self.isDetached = isDetached
        self.isLocked = isLocked
        self.isBare = isBare
    }
}

public enum WorktreeError: Error, Equatable, Sendable {
    case notAGitRepository
    case noWorktreeForBranch(String)
    case gitFailed(String)
    case primaryHasUncommittedChanges
}

/// Core git worktree operations shared by the Mac app (`WorktreeService`) and
/// `cortlandd` so both enforce the exact same branch checks, removal safety,
/// `.worktreeinclude` copying, and error messages.
public struct WorktreeCore: Sendable {
    private let runner: ProcessRunning

    public init(runner: ProcessRunning = ProcessRunner.shared) {
        self.runner = runner
    }

    public func repositoryRoot(from path: String) -> String? {
        do {
            let result = try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["-C", path, "rev-parse", "--show-toplevel"]
            )
            guard result.succeeded else { return nil }
            let root = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return root.isEmpty ? nil : URL(fileURLWithPath: root).standardizedFileURL.path
        } catch {
            return nil
        }
    }

    private func runGit(repositoryRoot: String, arguments: [String]) throws -> ProcessResult {
        try runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            // core.fsmonitor names a program git runs: never one a
            // repository's config chose.
            arguments: ["-c", "core.fsmonitor=false", "-C", repositoryRoot] + arguments,
            currentDirectoryURL: URL(fileURLWithPath: repositoryRoot),
            environment: nil,
            timeout: ProcessRunner.defaultTimeout
        )
    }

    /// - Parameter sandboxWritable: a sandboxed agent can write the files at
    ///   `directory`. No hook runs, and nothing `.worktreeinclude` names is
    ///   copied, since a link there could lead out of the sandbox.
    public func ensureWorktree(forBranch branch: String, directory: String, sandboxWritable: Bool = false) throws -> String {
        guard Self.isValidBranchName(branch) else {
            throw WorktreeError.gitFailed("invalid branch name: \(branch)")
        }
        guard let repoRoot = repositoryRoot(from: directory) else {
            throw WorktreeError.notAGitRepository
        }

        let listing = try runGit(repositoryRoot: repoRoot, arguments: ["worktree", "list", "--porcelain"])
        if listing.succeeded,
           let existing = Self.worktreePath(forBranch: branch, inPorcelain: listing.stdout) {
            return existing
        }

        let path = Self.worktreePath(forBranch: branch, repoRoot: repoRoot)
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let exists = try runGit(
            repositoryRoot: repoRoot,
            arguments: ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]
        ).succeeded
        let arguments = (sandboxWritable ? ["-c", "core.hooksPath=/dev/null"] : []) + (exists
            ? ["worktree", "add", path, branch]
            : ["worktree", "add", "-b", branch, path])

        let result = try runGit(repositoryRoot: repoRoot, arguments: arguments)
        guard result.succeeded else {
            let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.gitFailed(message.isEmpty ? "git worktree add failed" : message)
        }

        if !sandboxWritable { copyIncludedFiles(repoRoot: repoRoot, into: path) }
        return path
    }

    private func copyIncludedFiles(repoRoot: String, into worktreePath: String) {
        let includeFile = URL(fileURLWithPath: repoRoot).appendingPathComponent(".worktreeinclude").path
        guard FileManager.default.fileExists(atPath: includeFile) else { return }

        let matched = untrackedFiles(repoRoot: repoRoot, excludeArgs: ["--exclude-from=\(includeFile)"])
        guard !matched.isEmpty else { return }

        let gitignored = Set(untrackedFiles(repoRoot: repoRoot, excludeArgs: ["--exclude-standard"]))
        Self.copyIncludedRelativePaths(matched: matched, gitignored: gitignored, repoRoot: repoRoot, into: worktreePath)
    }

    public static func copyIncludedRelativePaths(
        matched: [String],
        gitignored: Set<String>,
        repoRoot: String,
        into worktreePath: String
    ) {
        let sourceRoot = URL(fileURLWithPath: repoRoot)
        let destRoot = URL(fileURLWithPath: worktreePath)
        for relativePath in matched where gitignored.contains(relativePath) {
            let source = sourceRoot.appendingPathComponent(relativePath)
            let destination = destRoot.appendingPathComponent(relativePath)
            guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
            try? FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? FileManager.default.copyItem(at: source, to: destination)
        }
    }

    private func untrackedFiles(repoRoot: String, excludeArgs: [String]) -> [String] {
        guard let result = try? runGit(
            repositoryRoot: repoRoot,
            arguments: ["ls-files", "-z", "--others", "--ignored"] + excludeArgs
        ), result.succeeded else { return [] }
        return result.stdout.components(separatedBy: "\0").filter { !$0.isEmpty }
    }

    /// Removes the worktree registered for `branch` in the repo containing
    /// `directory`, and returns the path it removed. Refuses a dirty, locked,
    /// or primary worktree unless git itself allows it with `force`.
    public func removeWorktree(forBranch branch: String, directory: String, force: Bool = false) throws -> String {
        guard Self.isValidBranchName(branch) else {
            throw WorktreeError.gitFailed("invalid branch name: \(branch)")
        }
        guard let repoRoot = repositoryRoot(from: directory) else {
            throw WorktreeError.notAGitRepository
        }

        let listing = try runGit(repositoryRoot: repoRoot, arguments: ["worktree", "list", "--porcelain"])
        guard listing.succeeded else {
            throw WorktreeError.noWorktreeForBranch(branch)
        }
        let parsed = Self.parseWorktrees(porcelain: listing.stdout)
        guard let target = parsed.first(where: { $0.branch == branch }) else {
            throw WorktreeError.noWorktreeForBranch(branch)
        }
        let path = target.path
        let primaryRoot = parsed.first?.path ?? repoRoot
        let cleanTarget = Self.cleanPath(path)
        if let primary = parsed.first, Self.cleanPath(primary.path) == cleanTarget || target.isBare {
            throw WorktreeError.gitFailed("'\(path)' is a main working tree")
        }

        // Recheck right before removing with a fresh listing from the primary root:
        // the path must still hold `branch` and must not be the primary checkout.
        let fresh = try listWorktrees(repoRoot: primaryRoot)
        guard let confirmed = fresh.first(where: { Self.cleanPath($0.path) == cleanTarget && $0.branch == branch }) else {
            throw WorktreeError.gitFailed("'\(branch)' is no longer checked out in \(path).")
        }
        if let primary = fresh.first, Self.cleanPath(primary.path) == cleanTarget || confirmed.isBare {
            throw WorktreeError.gitFailed("'\(path)' is a main working tree")
        }

        var arguments = ["worktree", "remove"]
        if force { arguments.append("--force") }
        arguments.append(path)

        let result = try runGit(repositoryRoot: primaryRoot, arguments: arguments)
        guard result.succeeded else {
            let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.gitFailed(message.isEmpty ? "git worktree remove failed" : message)
        }
        return path
    }

    public func verifyWorktree(atPath worktreePath: String, branch: String, primaryRoot: String) throws {
        guard Self.isValidBranchName(branch) else {
            throw WorktreeError.gitFailed("invalid branch name: \(branch)")
        }
        let listed = try listWorktrees(repoRoot: primaryRoot)
        let wantPath = Self.cleanPath(worktreePath)
        guard listed.contains(where: { Self.cleanPath($0.path) == wantPath && $0.branch == branch }) else {
            throw WorktreeError.gitFailed("'\(branch)' is no longer checked out in \(worktreePath).")
        }
    }

    public func pruneWorktrees(directory: String) throws -> String {
        guard let repoRoot = repositoryRoot(from: directory) else {
            throw WorktreeError.notAGitRepository
        }
        let result = try runGit(repositoryRoot: repoRoot, arguments: ["worktree", "prune", "-v"])
        guard result.succeeded else {
            let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.gitFailed(message.isEmpty ? "git worktree prune failed" : message)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func listWorktrees(repoRoot: String) throws -> [GitWorktree] {
        let result = try runGit(repositoryRoot: repoRoot, arguments: ["worktree", "list", "--porcelain"])
        guard result.succeeded else { return [] }
        return Self.parseWorktrees(porcelain: result.stdout)
    }

    public static func cleanPath(_ path: String) -> String {
        var p = URL(fileURLWithPath: path).standardizedFileURL.path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    public static func parseWorktrees(porcelain output: String) -> [GitWorktree] {
        var worktrees: [GitWorktree] = []
        var path: String?
        var branch: String?
        var head: String?
        var isDetached = false
        var isLocked = false
        var isBare = false

        func flush() {
            if let path {
                worktrees.append(GitWorktree(
                    path: path, branch: branch, head: head,
                    isDetached: isDetached, isLocked: isLocked, isBare: isBare
                ))
            }
            path = nil; branch = nil; head = nil
            isDetached = false; isLocked = false; isBare = false
        }

        for line in output.components(separatedBy: "\n") {
            if line.hasPrefix("worktree ") {
                flush()
                path = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("HEAD ") {
                head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst("branch ".count))
                branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            } else if line == "detached" {
                isDetached = true
            } else if line == "bare" {
                isBare = true
            } else if line == "locked" || line.hasPrefix("locked ") {
                isLocked = true
            } else if line.isEmpty {
                flush()
            }
        }
        flush()
        return worktrees
    }

    public static func worktreePath(forBranch branch: String, repoRoot: String) -> String {
        let repoURL = URL(fileURLWithPath: repoRoot)
        let container = repoURL.deletingLastPathComponent()
            .appendingPathComponent("\(repoURL.lastPathComponent).worktrees")
        return container.appendingPathComponent(sanitize(branch)).path
    }

    public static func worktreePath(forBranch branch: String, inPorcelain output: String) -> String? {
        parseWorktrees(porcelain: output).first { $0.branch == branch }?.path
    }

    private static func sanitize(_ branch: String) -> String {
        branch.map { $0 == "/" ? "-" : $0 }.reduce(into: "") { $0.append($1) }
    }

    public static func isValidBranchName(_ branch: String) -> Bool {
        guard !branch.isEmpty, branch.count <= 255, !branch.hasPrefix("-") else { return false }
        if branch.hasPrefix("/") || branch.hasSuffix("/") || branch.contains("//") { return false }
        if branch.contains("..") { return false }
        let forbidden = branch.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar == " " || scalar == "\u{7F}" ||
            "~^:?*[\\".unicodeScalars.contains(scalar)
        }
        return !forbidden
    }

    public static func errorMessage(_ error: Error) -> String {
        switch error {
        case WorktreeError.notAGitRepository:
            return "Not a git repository \u{2014} worktree commands need a directory inside one"
        case WorktreeError.noWorktreeForBranch(let branch):
            return "No worktree registered for branch '\(branch)'"
        case WorktreeError.gitFailed(let message):
            return "git worktree failed: \(message)"
        default:
            return "Worktree operation failed: \(error.localizedDescription)"
        }
    }
}
