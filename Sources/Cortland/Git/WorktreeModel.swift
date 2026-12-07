import Foundation

/// The Changes panel's list of worktrees and worktree operations.
/// Which worktree is selected is `ChangesSelection`'s business; every operation
/// here takes the worktree path, branch, and primary checkout it was started
/// for, so moving the selection while a dialog is open or git is running never
/// acts on the wrong worktree or repository.
final class WorktreeModel {
    nonisolated struct Item: Equatable, Sendable {
        let path: String
        let branch: String
        let head: String
        let isDetached: Bool
        let isLocked: Bool
        let isPrimary: Bool
        let dirty: Bool
        let changed: Int
        let conflicted: Int
        let ahead: Int
        let name: String

        var summary: WorktreeStatusSummary {
            WorktreeStatusSummary(changed: changed, conflicted: conflicted)
        }
    }

    enum MessageKind: Equatable { case ok, error }

    var onChange: (() -> Void)?
    var onBusyChange: (() -> Void)?
    var onMessageChange: (() -> Void)?
    /// The worktree at `path` was removed; `primary` is its main checkout.
    var onRemoved: ((String, String) -> Void)?
    /// A merge landed for `(branch, path)`; the panel offers to remove it.
    var onMergeSucceeded: ((String, String) -> Void)?
    /// A worktree to open in a tab, running `agent` when non-none.
    var onOpenRequested: ((String, WorktreeAgent) -> Void)?

    private(set) var repositoryRoot = ""
    private(set) var worktrees: [Item] = []
    private(set) var activity = ""
    private(set) var message = ""
    private(set) var messageDetail = ""
    private(set) var messageKind: MessageKind?
    private(set) var isGeneratingMessage = false

    var busy: Bool { busyCount > 0 }

    /// The primary checkout's path: what a message's repository is known by,
    /// so it stays up while the panel moves between worktrees.
    var primaryPath: String {
        worktrees.first(where: \.isPrimary)?.path ?? repositoryRoot
    }

    private let gitService: GitService
    private let worktreeService: WorktreeService
    private let commitMessageGenerator = CommitMessageGenerator()
    private var directory = ""
    private var busyCount = 0
    private var refreshGeneration = 0
    private var messageRoot = ""

    init(gitService: GitService = GitService()) {
        self.gitService = gitService
        self.worktreeService = WorktreeService(git: gitService)
    }

    private func beginBusy(activity: String = "") {
        busyCount += 1
        if !activity.isEmpty { self.activity = activity }
        onBusyChange?()
    }

    private func endBusy() {
        busyCount = max(0, busyCount - 1)
        if busyCount == 0 { activity = "" }
        onBusyChange?()
    }

    func setMessage(_ text: String, root: String, kind: MessageKind? = nil, detail: String = "") {
        messageRoot = root
        if text == message && kind == messageKind && detail == messageDetail { return }
        message = text
        messageKind = kind
        messageDetail = detail
        onMessageChange?()
    }

    func clearMessage() {
        setMessage("", root: "")
    }

    /// Lists the worktrees of the repository containing `directory` (or the
    /// last directory if empty).
    func refresh(directory newDirectory: String = "") {
        if !newDirectory.isEmpty { directory = newDirectory }
        let dir = directory
        guard !dir.isEmpty else {
            repositoryRoot = ""
            worktrees = []
            if !message.isEmpty { clearMessage() }
            onChange?()
            return
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        let git = gitService
        let service = worktreeService

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var root = ""
            var items: [Item] = []
            if let resolved = git.repositoryRoot(from: dir) {
                root = resolved
                let infos = (try? service.listWorktrees(repoRoot: resolved)) ?? []
                let primaryBranch = infos.first(where: { !$0.isBare }).map { $0.branch ?? "HEAD" } ?? "HEAD"
                let aheadOf = service.commitsAheadOf(target: primaryBranch, repoRoot: resolved)
                var first = true
                for info in infos where !info.isBare {
                    let summary = try? git.statusSummary(repositoryRoot: info.path)
                    let branch = info.branch ?? ""
                    let ahead: Int
                    if first || branch.isEmpty {
                        ahead = 0
                    } else if let count = aheadOf[branch] {
                        ahead = count
                    } else {
                        ahead = service.commitsAhead(branch: branch, target: primaryBranch, repoRoot: resolved)
                    }
                    let headShort = info.head.map { String($0.prefix(8)) } ?? ""
                    items.append(Item(
                        path: info.path,
                        branch: branch,
                        head: headShort,
                        isDetached: info.isDetached,
                        isLocked: info.isLocked,
                        isPrimary: first,
                        dirty: summary.map { !$0.clean } ?? true,
                        changed: summary?.changed ?? 0,
                        conflicted: summary?.conflicted ?? 0,
                        ahead: ahead,
                        name: URL(fileURLWithPath: info.path).lastPathComponent
                    ))
                    first = false
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard generation == self.refreshGeneration else { return }
                    self.repositoryRoot = root
                    self.worktrees = items
                    if !self.message.isEmpty,
                       !Self.sameRepository(messageRoot: self.messageRoot, primaryRoot: self.primaryPath) {
                        self.clearMessage()
                    }
                    self.onChange?()
                }
            }
        }
    }

    func create(branch rawBranch: String, agent: WorktreeAgent) {
        let branch = rawBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty else { return }
        let dir = repositoryRoot.isEmpty ? directory : repositoryRoot
        let root = primaryPath
        let service = worktreeService
        beginBusy(activity: "Creating '\(branch)'\u{2026}")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try service.ensureWorktree(forBranch: branch, directory: dir) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.endBusy()
                    switch result {
                    case .success(let path):
                        self.setMessage("", root: root)
                        self.onOpenRequested?(path, agent)
                        self.refresh()
                    case .failure(let error):
                        self.setMessage(Self.errorMessage(error), root: root, kind: .error)
                    }
                }
            }
        }
    }

    /// Removes the worktree at `path`, verifying it still has `branch` checked
    /// out, and running from `primary` (the main checkout).
    func remove(path: String, branch: String, force: Bool, primary: String) {
        let service = worktreeService
        beginBusy(activity: "Removing '\(branch)'\u{2026}")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try service.removeWorktree(atPath: path, branch: branch, primaryRoot: primary, force: force)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.endBusy()
                    switch result {
                    case .success:
                        // The folder the list was read from may have gone with it.
                        if Self.isWithin(self.directory, root: path) {
                            self.directory = primary
                        }
                        self.setMessage("", root: primary)
                        self.onRemoved?(path, primary)
                        self.refresh()
                    case .failure(let error):
                        self.setMessage(Self.errorMessage(error), root: primary, kind: .error)
                        self.refresh()
                    }
                }
            }
        }
    }

    /// Merges `branch` from `path` into `target` in `primary`.
    func merge(path: String, branch: String, primary: String, target: String) {
        setMessage("", root: primary)
        let service = worktreeService
        beginBusy(activity: WorktreeMergeFeedback.activity(branch: branch, target: target, committing: false))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: WorktreeMergeOutcome
            do {
                let output = try service.mergeWorktree(atPath: path, branch: branch, primaryRoot: primary)
                outcome = .merged(output: output, committed: false)
            } catch {
                outcome = .mergeFailed(error: Self.mergeErrorMessage(error))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.endBusy()
                    self.applyMergeOutcome(outcome, branch: branch, path: path, primary: primary, target: target)
                }
            }
        }
    }

    /// Stages all and commits in `path`, then merges `branch` into `target` in `primary`.
    func commitAndMerge(path: String, branch: String, message commitMsg: String, primary: String, target: String) {
        setMessage("", root: primary)
        let service = worktreeService
        beginBusy(activity: WorktreeMergeFeedback.activity(branch: branch, target: target, committing: true))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var committed = false
            let outcome: WorktreeMergeOutcome
            do {
                try service.verifyWorktree(atPath: path, branch: branch, primaryRoot: primary)
                try service.commitAll(worktreePath: path, message: commitMsg)
                committed = true
                let output = try service.mergeBranch(branch, intoPrimaryFrom: primary)
                outcome = .merged(output: output, committed: true)
            } catch {
                let msg = Self.mergeErrorMessage(error)
                outcome = committed ? .committedButMergeFailed(error: msg) : .commitFailed(error: msg)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.endBusy()
                    self.applyMergeOutcome(outcome, branch: branch, path: path, primary: primary, target: target)
                }
            }
        }
    }

    private func applyMergeOutcome(
        _ outcome: WorktreeMergeOutcome,
        branch: String,
        path: String,
        primary: String,
        target: String
    ) {
        if outcome.succeeded {
            setMessage(
                WorktreeMergeFeedback.resultLine(outcome, branch: branch, target: target),
                root: primary,
                kind: .ok,
                detail: WorktreeMergeFeedback.detail(outcome)
            )
            onMergeSucceeded?(branch, path)
        } else {
            setMessage(
                WorktreeMergeFeedback.resultLine(outcome, branch: branch, target: target),
                root: primary,
                kind: .error,
                detail: WorktreeMergeFeedback.detail(outcome)
            )
        }
        if !directory.isEmpty {
            refresh()
        }
    }

    func prune() {
        let dir = repositoryRoot.isEmpty ? directory : repositoryRoot
        let root = primaryPath
        let service = worktreeService
        beginBusy(activity: "Pruning\u{2026}")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try service.pruneWorktrees(directory: dir) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.endBusy()
                    switch result {
                    case .success(let output):
                        self.setMessage(output.isEmpty ? "Nothing to prune." : output, root: root, kind: .ok)
                    case .failure(let error):
                        self.setMessage(Self.errorMessage(error), root: root, kind: .error)
                    }
                    self.refresh()
                }
            }
        }
    }

    func removeCheck(
        path: String,
        branch: String,
        hasPane: Bool,
        target: String,
        completion: @escaping @MainActor (String, Bool, Bool) -> Void
    ) {
        let root = repositoryRoot.isEmpty ? directory : repositoryRoot
        let git = gitService
        let service = worktreeService
        DispatchQueue.global(qos: .userInitiated).async {
            let summary = try? git.statusSummary(repositoryRoot: path)
            let ahead = service.commitsAhead(branch: branch, target: target, repoRoot: root.isEmpty ? path : root)
            let decision = Self.removeDecision(name: branch, summary: summary, hasPane: hasPane, ahead: ahead, target: target)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    completion(decision.message, decision.force, decision.warn)
                }
            }
        }
    }

    func checkMerge(
        path: String,
        branch: String,
        target: String,
        completion: @escaping @MainActor (WorktreeMergeCheck) -> Void
    ) {
        let root = repositoryRoot.isEmpty ? directory : repositoryRoot
        let service = worktreeService
        DispatchQueue.global(qos: .userInitiated).async {
            let check = service.mergeCheck(worktreePath: path, branch: branch, target: target, repoRoot: root.isEmpty ? path : root)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    completion(check)
                }
            }
        }
    }

    func generateCommitMessage(
        for path: String,
        config: CommitMessageConfig,
        completion: @escaping @MainActor (String, Result<String, CommitMessageError>) -> Void
    ) {
        guard !isGeneratingMessage, !path.isEmpty else { return }
        isGeneratingMessage = true
        let generator = commitMessageGenerator
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = generator.generate(in: path, stagedOnly: false, config: config)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.isGeneratingMessage = false
                    completion(path, result)
                }
            }
        }
    }

    // MARK: - Pure helpers

    /// The primary checkout: the first non-bare worktree git lists.
    nonisolated static func primaryPath(in worktrees: [GitWorktree]) -> String? {
        worktrees.first(where: { !$0.isBare })?.path
    }

    /// Whether a message recorded for `messageRoot` still belongs to the
    /// repository whose primary checkout is `primaryRoot`.
    nonisolated static func sameRepository(messageRoot: String?, primaryRoot: String?) -> Bool {
        guard let messageRoot, let primaryRoot, !messageRoot.isEmpty, !primaryRoot.isEmpty else { return false }
        return Verify.cleanPath(messageRoot) == Verify.cleanPath(primaryRoot)
    }

    nonisolated static func isWithin(_ directory: String, root: String) -> Bool {
        let d = Verify.cleanPath(directory)
        let r = Verify.cleanPath(root)
        guard !d.isEmpty, !r.isEmpty else { return false }
        return d == r || d.hasPrefix(r == "/" ? "/" : r + "/")
    }

    /// The remove dialog's text, whether Remove forces, and whether the text
    /// warns (only then is the button "Remove Anyway").
    nonisolated static func removeDecision(
        name: String,
        summary: WorktreeStatusSummary?,
        hasPane: Bool,
        ahead: Int = 0,
        target: String = ""
    ) -> (message: String, force: Bool, warn: Bool) {
        let force = summary.map { !$0.clean } ?? true
        let message = removeMessage(name: name, summary: summary, hasPane: hasPane, ahead: ahead, target: target)
        return (message, force, force || hasPane)
    }

    private nonisolated static func removeMessage(
        name: String, summary: WorktreeStatusSummary?, hasPane: Bool, ahead: Int, target: String
    ) -> String {
        var kept = ""
        if ahead > 0, !target.isEmpty {
            kept = ahead == 1
                ? " The branch keeps its 1 commit not in \(target)."
                : " The branch keeps its \(ahead) commits not in \(target)."
        }
        return removeQuestion(name: name, summary: summary, hasPane: hasPane) + kept
    }

    private nonisolated static func removeQuestion(name: String, summary: WorktreeStatusSummary?, hasPane: Bool) -> String {
        guard let summary else {
            return "\(name)'s status could not be read. Removing it may delete local work."
        }
        var clauses: [String] = []
        if summary.changed > 0 { clauses.append("\(summary.changed) changed file\(summary.changed == 1 ? "" : "s")") }
        if summary.conflicted > 0 { clauses.append("\(summary.conflicted) conflicted") }
        if hasPane { clauses.append("an active agent pane") }
        if clauses.isEmpty {
            return "\(name) is clean. Remove its worktree?"
        }
        return "\(name) has \(joinClauses(clauses)). Removing it may delete local work."
    }

    private nonisolated static func joinClauses(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        case 2: return "\(parts[0]) and \(parts[1])"
        default: return parts.dropLast().joined(separator: ", ") + ", and " + parts.last!
        }
    }

    private nonisolated static func mergeErrorMessage(_ error: Error) -> String {
        if case WorktreeService.WorktreeError.gitFailed(let message) = error { return message }
        if case WorktreeService.WorktreeError.primaryHasUncommittedChanges = error {
            return "The main checkout has uncommitted changes; commit or stash them first."
        }
        if case WorktreeService.WorktreeError.notAGitRepository = error {
            return "Not a git repository."
        }
        return error.localizedDescription
    }

    private nonisolated static func errorMessage(_ error: Error) -> String {
        switch error {
        case WorktreeService.WorktreeError.notAGitRepository:
            return "Not a git repository: worktree commands need a directory inside one."
        case WorktreeService.WorktreeError.noWorktreeForBranch(let branch):
            return "No worktree registered for branch '\(branch)'."
        case WorktreeService.WorktreeError.primaryHasUncommittedChanges:
            return "The main checkout has uncommitted changes; commit or stash them first."
        case WorktreeService.WorktreeError.gitFailed(let message):
            return message
        default:
            return "Worktree operation failed: \(error.localizedDescription)"
        }
    }
}
