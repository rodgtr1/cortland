import Cocoa

/// The window operations needed to open or focus a worktree checkout from the
/// Changes panel: the open tabs (searched to focus an existing terminal pane
/// in that checkout), focusing a matched pane, and opening a new tab there.
@MainActor
protocol WorktreeFlowHost: AnyObject {
    /// The open tabs, searched to focus a terminal pane already sitting in a checkout.
    var worktreeTabs: [TabModel] { get }
    func worktreeFocusPane(id: UUID)
    @discardableResult
    func worktreeCreateTab(workingDirectory: String?, command: [String]?) -> Bool
}

/// Resolves whether an open terminal pane already sits in a worktree checkout
/// and focuses it (or opens a new tab there).
@MainActor
final class WorktreeFlowController {
    private weak var host: WorktreeFlowHost?

    init(host: WorktreeFlowHost) {
        self.host = host
    }

    func openWorktree(path: String) {
        guard let host else { return }
        let cleanTarget = Verify.cleanPath(path)
        // Focus an existing non-worker terminal pane in that checkout if there
        // is one (excluding panes inside a nested linked worktree when opening
        // the enclosing checkout); else open a fresh terminal there.
        for tab in host.worktreeTabs {
            if let pane = tab.panes.first(where: { pane in
                guard pane.paneType == .terminal, !pane.isWorkerPane else { return false }
                let cwd = pane.resolvedWorkingDirectory()
                return Self.paneBelongsToWorktree(
                    cwd: cwd,
                    paneLinkedWorktree: cwd.flatMap { WorkspaceResolver.linkedWorktreeRoot(from: $0) },
                    targetWorktree: cleanTarget
                )
            }) {
                host.worktreeFocusPane(id: pane.id)
                return
            }
        }
        host.worktreeCreateTab(workingDirectory: path, command: nil)
    }

    /// True when a pane at `cwd` (whose own linked worktree, if any, is
    /// `paneLinkedWorktree`) belongs to `targetWorktree`. A pane in a nested
    /// worktree (e.g. `.claude/worktrees/x`) belongs to that worktree, not to
    /// the enclosing main checkout.
    nonisolated static func paneBelongsToWorktree(
        cwd: String?,
        paneLinkedWorktree: String?,
        targetWorktree: String
    ) -> Bool {
        guard let cwd, path(cwd, isWithin: targetWorktree) else { return false }
        if let nested = paneLinkedWorktree, !nested.isEmpty,
           !path(targetWorktree, isWithin: nested) {
            return false
        }
        return true
    }

    /// True when `candidate` is the worktree `path` or lives inside it.
    nonisolated private static func path(_ candidate: String?, isWithin path: String) -> Bool {
        guard let candidate else { return false }
        let base = URL(fileURLWithPath: path).standardizedFileURL.path
        let other = URL(fileURLWithPath: candidate).standardizedFileURL.path
        return other == base || other.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }
}
