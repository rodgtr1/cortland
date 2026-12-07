import Foundation

/// Which worktree the Changes panel shows: the focused pane's, until a row of
/// its list is clicked. That choice lasts until another pane gets focus, or the
/// focused pane moves to another worktree; its prompts and `cd`s inside the
/// worktree it was in don't end it.
///
/// The panel's git model (`GitStatusModel`) is the single source of truth for
/// which worktree that is (`repositoryPath`): the highlighted row, the files
/// and everything the panel does come from it, so they can't disagree.
final class ChangesSelection {
    private weak var git: GitStatusModel?
    private weak var worktrees: WorktreeModel?

    private var pane = ""
    private var directory = ""
    private var pickedRoot = ""

    var onPickedChange: (() -> Void)?

    /// A row was clicked, rather than following the focused pane.
    var picked: Bool { !pickedRoot.isEmpty }

    init(git: GitStatusModel, worktrees: WorktreeModel) {
        self.git = git
        self.worktrees = worktrees
    }

    /// Call when `WorktreeModel.onRemoved` fires: the removed worktree falls
    /// back to its main checkout, even for a pane still sitting in the deleted
    /// folder.
    func handleWorktreeRemoved(path: String, primary: String) {
        guard let git else { return }
        let cleanPath = Verify.cleanPath(path)
        if Verify.cleanPath(pickedRoot) == cleanPath || Verify.cleanPath(git.repositoryPath) == cleanPath {
            select(root: primary)
        }
    }

    /// Call when `WorktreeModel.onChange` fires: if the picked worktree was
    /// removed outside Cortland, fall back to the focused pane's directory.
    func handleWorktreesChanged() {
        guard !pickedRoot.isEmpty, let git, let worktrees, !worktrees.worktrees.isEmpty else { return }
        let cleanPicked = Verify.cleanPath(pickedRoot)
        if worktrees.worktrees.contains(where: { Verify.cleanPath($0.path) == cleanPicked }) {
            return
        }
        setPicked("")
        if !directory.isEmpty {
            git.setDirectory(directory)
        }
    }

    /// The focused pane and its working directory.
    func follow(paneID: String, directory newDirectory: String) {
        guard !newDirectory.isEmpty, let git else { return }
        let samePane = paneID == pane
        if samePane && newDirectory == directory { return }
        let was = worktreeOf(directory)
        pane = paneID
        directory = newDirectory
        if picked && samePane && !was.isEmpty && worktreeOf(newDirectory) == was {
            return
        }
        setPicked("")
        git.setDirectory(newDirectory)
    }

    /// The focused pane is back at its prompt: `git init`, `git switch` or `cd`
    /// may have changed what it's in.
    func promptReturned(paneID: String, directory newDirectory: String) {
        follow(paneID: paneID, directory: newDirectory)
        git?.onPromptReturned(directory: picked ? pickedRoot : newDirectory)
    }

    /// A row was clicked: `root` is its path in the list.
    func select(root: String) {
        guard !root.isEmpty, let git else { return }
        setPicked(root)
        git.showRepository(root)
    }

    /// The listed worktree `directory` is in: the deepest, since one may be
    /// kept inside another's folder. Empty when none.
    private func worktreeOf(_ dir: String) -> String {
        guard !dir.isEmpty, let worktrees else { return "" }
        let cleanDir = Verify.cleanPath(dir)
        var best = ""
        for item in worktrees.worktrees {
            let path = Verify.cleanPath(item.path)
            if (cleanDir == path || cleanDir.hasPrefix(path == "/" ? "/" : path + "/")) && path.count > best.count {
                best = path
            }
        }
        return best
    }

    private func setPicked(_ root: String) {
        if root == pickedRoot { return }
        pickedRoot = root
        onPickedChange?()
    }
}
