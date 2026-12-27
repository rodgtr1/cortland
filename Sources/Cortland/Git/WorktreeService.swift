import Foundation

/// Agent a new worktree can be launched with from the create form. `argv` is
/// the command typed into the new pane, or nil for a plain terminal.
nonisolated enum WorktreeAgent: String, CaseIterable, Sendable {
    case none = "a shell"
    case claude = "claude"
    case codex = "codex"
    case pi = "pi"

    var argv: [String]? {
        switch self {
        case .none: return nil
        case .claude: return ["claude"]
        case .codex: return ["codex"]
        case .pi: return ["pi"]
        }
    }
}

nonisolated struct WorktreeService: Sendable {
    typealias WorktreeError = CortlandCore.WorktreeError

    private let git: GitService
    private let core: WorktreeCore

    init(git: GitService = GitService()) {
        self.git = git
        self.core = WorktreeCore(runner: git.runner)
    }

    func ensureWorktree(forBranch branch: String, directory: String, sandboxWritable: Bool = false) throws -> String {
        try core.ensureWorktree(forBranch: branch, directory: directory, sandboxWritable: sandboxWritable)
    }

    func removeWorktree(forBranch branch: String, directory: String, force: Bool = false) throws -> String {
        try core.removeWorktree(forBranch: branch, directory: directory, force: force)
    }

    func verifyWorktree(atPath worktreePath: String, branch: String, primaryRoot: String) throws {
        try core.verifyWorktree(atPath: worktreePath, branch: branch, primaryRoot: primaryRoot)
    }

    /// Removes the worktree at `worktreePath` after verifying it still has
    /// `branch` checked out, running from `primaryRoot` so the removal never
    /// depends on the folder being deleted.
    @discardableResult
    func removeWorktree(
        atPath worktreePath: String,
        branch: String,
        primaryRoot: String,
        force: Bool = false
    ) throws -> String {
        try verifyWorktree(atPath: worktreePath, branch: branch, primaryRoot: primaryRoot)
        return try removeWorktree(forBranch: branch, directory: primaryRoot, force: force)
    }

    /// Merges `branch` from `worktreePath` into `primaryRoot`, verifying first
    /// that `worktreePath` still has `branch` checked out.
    @discardableResult
    func mergeWorktree(atPath worktreePath: String, branch: String, primaryRoot: String) throws -> String {
        try verifyWorktree(atPath: worktreePath, branch: branch, primaryRoot: primaryRoot)
        return try mergeBranch(branch, intoPrimaryFrom: primaryRoot)
    }

    /// Merges `branch` into the repository's primary checkout, run entirely in
    /// the primary root (never a linked worktree). Resolving the primary from
    /// `directory` means the caller can pass any path inside the repo family —
    /// including the worktree being merged. Guards:
    ///
    /// - Refuses when the primary tree is dirty (`git status --porcelain`
    ///   non-empty) with `.primaryHasUncommittedChanges`, before touching HEAD.
    /// - On a failed merge (conflicts), runs `git merge --abort` in the primary
    ///   root so it's left clean, then throws `.gitFailed` carrying git's output
    ///   so the user can resolve manually.
    ///
    /// Returns git's summary of the merge ("Fast-forward", "Already up to
    /// date.", ...) for the caller to show; `--no-stat` keeps it to that.
    @discardableResult
    func mergeBranch(_ branch: String, intoPrimaryFrom directory: String) throws -> String {
        guard Self.isValidBranchName(branch) else {
            throw WorktreeError.gitFailed("invalid branch name: \(branch)")
        }
        guard let repoRoot = git.repositoryRoot(from: directory) else {
            throw WorktreeError.notAGitRepository
        }

        // The primary checkout is the first (non-bare) entry git lists; the
        // merge must land there even when `directory` is a linked worktree.
        let listing = try git.run(repositoryRoot: repoRoot, arguments: ["worktree", "list", "--porcelain"])
        guard listing.succeeded,
              let primaryRoot = Self.parseWorktrees(porcelain: listing.stdout).first(where: { !$0.isBare })?.path else {
            throw WorktreeError.notAGitRepository
        }

        let status = try git.run(repositoryRoot: primaryRoot, arguments: GitService.statusArguments(["--porcelain"]))
        guard status.succeeded else {
            throw WorktreeError.gitFailed("unable to read status of the primary checkout")
        }
        guard status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let filters = SandboxedGit.filterNote(status.stderr)
            throw filters.isEmpty ? WorktreeError.primaryHasUncommittedChanges
                : WorktreeError.gitFailed("The main checkout has uncommitted changes. \(filters)")
        }

        let result = try git.run(repositoryRoot: primaryRoot, arguments: ["merge", "--no-stat", branch])
        guard result.succeeded else {
            // Leave the primary tree clean: undo the half-applied merge so the
            // user isn't dropped into a conflicted main they didn't ask for.
            _ = try? git.run(repositoryRoot: primaryRoot, arguments: ["merge", "--abort"])
            let combined = (result.stdout + "\n" + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.gitFailed(combined.isEmpty ? "git merge failed" : combined)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A fresh read for the merge dialog: commits `branch` has ahead of
    /// `target`, and what Stage all would commit in `worktreePath`.
    func mergeCheck(worktreePath: String, branch: String, target: String, repoRoot: String) -> WorktreeMergeCheck {
        let ahead = commitsAhead(branch: branch, target: target, repoRoot: repoRoot)
        var listing = (files: [String](), total: 0)
        if let status = try? git.run(repositoryRoot: worktreePath, arguments: GitService.statusArguments(["--porcelain", "--untracked-files=all"])),
           status.succeeded {
            listing = WorktreeMergeFeedback.stageAllFiles(fromPorcelain: status.stdout)
        }
        return WorktreeMergeCheck(ahead: ahead, uncommitted: listing.total, files: listing.files)
    }

    /// Commits on `branch` that `target` doesn't have; 0 when either is
    /// empty, they're the same, or git fails.
    func commitsAhead(branch: String, target: String, repoRoot: String) -> Int {
        guard !target.isEmpty, !branch.isEmpty, target != branch,
              !target.hasPrefix("-"), !branch.hasPrefix("-"),
              let count = try? git.run(repositoryRoot: repoRoot, arguments: ["rev-list", "--count", "\(target)..\(branch)"]),
              count.succeeded else { return 0 }
        return Int(count.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// `commitsAhead` for every local branch at once, keyed by branch name;
    /// empty on older git without `ahead-behind`, where callers fall back to
    /// `commitsAhead`.
    func commitsAheadOf(target: String, repoRoot: String) -> [String: Int] {
        guard !target.isEmpty, !target.hasPrefix("-"),
              let result = try? git.run(
                repositoryRoot: repoRoot,
                arguments: ["for-each-ref", "--format=%(refname:short)%00%(ahead-behind:\(target))", "refs/heads"]
              ),
              result.succeeded else { return [:] }
        var out: [String: Int] = [:]
        for line in result.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let aheadStr = parts[1].split(separator: " ", maxSplits: 1).first
            if let aheadStr, let ahead = Int(aheadStr) {
                out[String(parts[0])] = ahead
            }
        }
        return out
    }

    /// Stage all (`git add -A`) and commit in `worktreePath`, returning git's
    /// commit summary. Throws `.gitFailed` with git's output.
    @discardableResult
    func commitAll(worktreePath: String, message: String) throws -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw WorktreeError.gitFailed("Commit message cannot be empty.") }
        let add = try git.run(repositoryRoot: worktreePath, arguments: ["add", "-A"])
        guard add.succeeded else {
            let output = add.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.gitFailed(output.isEmpty ? "git add failed" : output)
        }
        let commit = try git.run(repositoryRoot: worktreePath, arguments: ["commit", "-m", trimmed])
        guard commit.succeeded else {
            let output = (commit.stdout + "\n" + commit.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.gitFailed(output.isEmpty ? "git commit failed" : output)
        }
        return commit.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func pruneWorktrees(directory: String) throws -> String {
        try core.pruneWorktrees(directory: directory)
    }

    func listWorktrees(repoRoot: String) throws -> [GitWorktree] {
        try core.listWorktrees(repoRoot: repoRoot)
    }

    static func parseWorktrees(porcelain output: String) -> [GitWorktree] {
        WorktreeCore.parseWorktrees(porcelain: output)
    }

    static func worktreePath(forBranch branch: String, repoRoot: String) -> String {
        WorktreeCore.worktreePath(forBranch: branch, repoRoot: repoRoot)
    }

    static func worktreePath(forBranch branch: String, inPorcelain output: String) -> String? {
        WorktreeCore.worktreePath(forBranch: branch, inPorcelain: output)
    }

    static func isValidBranchName(_ branch: String) -> Bool {
        WorktreeCore.isValidBranchName(branch)
    }
}
