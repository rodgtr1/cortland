import Foundation

/// How a Worktrees-panel merge (optionally preceded by Stage all + commit)
/// ended. `committed` on success says a commit was made first.
nonisolated enum WorktreeMergeOutcome: Equatable, Sendable {
    case merged(output: String, committed: Bool)
    case mergeFailed(error: String)
    /// Stage all or the commit failed, so nothing was merged.
    case commitFailed(error: String)
    /// The commit stays on the branch; only the merge needs redoing.
    case committedButMergeFailed(error: String)

    var succeeded: Bool {
        if case .merged = self { return true }
        return false
    }
}

/// The merge dialog's fresh read of a worktree: commits ahead of the target
/// and what Stage all would commit.
nonisolated struct WorktreeMergeCheck: Equatable, Sendable {
    let ahead: Int
    /// Every uncommitted path, counted from the same listing as `files`.
    let uncommitted: Int
    /// `git status --porcelain` lines, at most `WorktreeMergeFeedback.fileLimit`.
    let files: [String]

    var moreFiles: Bool { uncommitted > files.count }
    var canMerge: Bool { ahead > 0 }
}

/// Text for the Worktrees panel's merge progress, result, and dialog, kept
/// pure so tests can check it without AppKit or git.
nonisolated enum WorktreeMergeFeedback {
    static let fileLimit = 50

    /// The spinner's line while git runs.
    static func activity(branch: String, target: String, committing: Bool) -> String {
        committing
            ? "Committing & merging '\(branch)'…"
            : "Merging '\(branch)' into '\(target)'…"
    }

    /// The bold result line.
    static func resultLine(_ outcome: WorktreeMergeOutcome, branch: String, target: String) -> String {
        switch outcome {
        case .merged(_, let committed):
            return committed
                ? "✓ Committed & merged '\(branch)' into '\(target)'"
                : "✓ Merged '\(branch)' into '\(target)'"
        case .mergeFailed:
            return "✗ Merge of '\(branch)' into '\(target)' failed"
        case .commitFailed:
            return "✗ Commit in '\(branch)' failed; nothing was merged"
        case .committedButMergeFailed:
            return "✗ Committed in '\(branch)', but merging into '\(target)' failed"
        }
    }

    /// Git's own output, shown smaller beneath the result line.
    static func detail(_ outcome: WorktreeMergeOutcome) -> String {
        switch outcome {
        case .merged(let output, _): return output
        case .mergeFailed(let error), .commitFailed(let error), .committedButMergeFailed(let error): return error
        }
    }

    /// The merge dialog's explanation for a fresh check.
    static func checkMessage(_ check: WorktreeMergeCheck, branch: String, target: String) -> String {
        let commits = check.ahead == 1 ? "1 commit" : "\(check.ahead) commits"
        let files = check.uncommitted == 1 ? "1 uncommitted file" : "\(check.uncommitted) uncommitted files"
        if check.ahead == 0 && check.uncommitted > 0 {
            return "'\(branch)' has \(files) and no new commits ahead of '\(target)'. Git merge only merges committed changes: commit them in '\(branch)' first."
        }
        if check.ahead == 0 {
            return "Nothing to merge: '\(branch)' has no new commits ahead of '\(target)'."
        }
        if check.uncommitted > 0 {
            return "This merges \(commits) from '\(branch)' into '\(target)'. '\(branch)' also has \(files) that will not be included in the merge."
        }
        return "This runs git merge \(branch) (\(commits)) in the main checkout. It's refused if '\(target)' has uncommitted changes, and aborted (leaving '\(target)' clean) if the merge conflicts."
    }

    /// What Stage all would commit, from `git status --porcelain
    /// --untracked-files=all` output: every line counts, the first `limit`
    /// are listed. Lines keep their leading status column.
    static func stageAllFiles(fromPorcelain output: String, limit: Int = fileLimit) -> (files: [String], total: Int) {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        return (Array(lines.prefix(limit)), lines.count)
    }

    /// A drafted message fills the dialog only when it was drafted for the
    /// worktree the open dialog is about, never one opened since.
    static func draftApplies(draftedFor path: String, openDialogPath: String?) -> Bool {
        guard let openDialogPath else { return false }
        return URL(fileURLWithPath: path).standardizedFileURL.path
            == URL(fileURLWithPath: openDialogPath).standardizedFileURL.path
    }
}
