import Foundation
import Cocoa

nonisolated enum GitFileStatus: String, CaseIterable, Sendable {
    case modified = "M"
    case added = "A"
    case deleted = "D"
    case renamed = "R"
    case copied = "C"
    case unmerged = "U"
    case untracked = "?"
    case ignored = "!"
    case unmodified = " "

    var displayName: String {
        switch self {
        case .modified: return "Modified"
        case .added: return "Added"
        case .deleted: return "Deleted"
        case .renamed: return "Renamed"
        case .copied: return "Copied"
        case .unmerged: return "Conflict"
        case .untracked: return "Untracked"
        case .ignored: return "Ignored"
        case .unmodified: return ""
        }
    }

    // Reads the (main-actor) theme palette, so it stays main-isolated even
    // though the rest of the enum is nonisolated for background construction.
    @MainActor var color: NSColor {
        switch self {
        case .modified: return AppTheme.peach
        case .added: return AppTheme.success
        case .deleted: return AppTheme.error
        case .renamed: return AppTheme.accent
        case .copied: return AppTheme.accent
        case .unmerged: return AppTheme.warning
        case .untracked: return AppTheme.primaryText
        case .ignored: return AppTheme.mutedText
        case .unmodified: return AppTheme.primaryText
        }
    }
}

nonisolated struct GitFileItem: Sendable, Equatable {
    let path: String
    let filename: String
    let directory: String
    let stagedStatus: GitFileStatus
    let unstagedStatus: GitFileStatus
    let isStaged: Bool
    let isConflicted: Bool
    let isUntracked: Bool
    let isDirectory: Bool
    /// The source path of a rename or copy; nil for every other entry.
    let originalPath: String?

    init(path: String, stagedChar: Character, unstagedChar: Character, originalPath: String? = nil) {
        self.path = path
        self.originalPath = originalPath
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        if let slash = trimmed.lastIndex(of: "/") {
            self.directory = String(trimmed[..<slash])
            self.filename = String(trimmed[trimmed.index(after: slash)...])
        } else {
            self.directory = ""
            self.filename = trimmed
        }
        self.stagedStatus = GitFileStatus(rawValue: String(stagedChar)) ?? .unmodified
        self.unstagedStatus = GitFileStatus(rawValue: String(unstagedChar)) ?? .unmodified
        self.isConflicted = GitStatusEntry(path: path, stagedStatus: stagedChar, unstagedStatus: unstagedChar).isConflicted
        // A conflicted file isn't "staged" in any useful sense; the action
        // that makes sense for it is Stage, which marks it resolved.
        self.isStaged = !isConflicted && stagedChar != " " && stagedChar != "?"
        self.isUntracked = stagedChar == "?" && unstagedChar == "?"
        // git porcelain reports an untracked *directory* with a trailing slash
        // (e.g. "build/"). Discarding such an entry removes the whole subtree, so
        // the UI must warn accordingly rather than treating it as a single file.
        self.isDirectory = path.hasSuffix("/")
    }

    var displayStatus: GitFileStatus {
        if isConflicted {
            return .unmerged
        }
        if stagedStatus != .unmodified {
            return stagedStatus
        }
        return unstagedStatus
    }
}

/// One committed file changed vs the default branch, for the Changes panel's
/// read-only "Committed vs <default>" review section. Unlike GitFileItem it
/// carries a single status (from `git diff --name-status`), no staged/unstaged
/// split: these rows are never staged from the panel.
nonisolated struct GitBranchDiffItem: Sendable, Equatable {
    let path: String
    let filename: String
    let directory: String
    let status: GitFileStatus

    init(path: String, status: Character) {
        self.path = path
        if let slash = path.lastIndex(of: "/") {
            self.directory = String(path[..<slash])
            self.filename = String(path[path.index(after: slash)...])
        } else {
            self.directory = ""
            self.filename = path
        }
        self.status = GitFileStatus(rawValue: String(status)) ?? .modified
    }
}

class GitStatusModel {
    enum Operation: String, Equatable {
        case commit, pull, push, fetch, generate
    }

    /// Fired on the main actor after a batch of state changes settles.
    var onChange: (() -> Void)?
    /// Fired when `operation` changes for the currently shown repository.
    var onOperationChange: (() -> Void)?
    /// Fired when a user operation (or failed stage/unstage/discard) finishes:
    /// `(title, success, output, root)`.
    var onOperationFinished: ((String, Bool, String, String) -> Void)?
    /// Fired when a commit succeeds in `root`, so the panel clears that worktree's draft.
    var onCommitted: ((String) -> Void)?
    /// Fired when commit message generation finishes: `(message, error, root)`.
    var onCommitMessageGenerated: ((String, String?, String) -> Void)?

    var files: [GitFileItem] = []
    /// Files committed on this branch vs the default branch (three-dot diff),
    /// shown in the panel's read-only "Committed vs <default>" section. Empty
    /// when HEAD is the default branch or detection failed.
    var branchDiffFiles: [GitBranchDiffItem] = []
    /// The default branch these committed changes are compared against (e.g.
    /// "main"), or empty when the section is hidden.
    var branchDiffBaseBranch: String = ""
    var currentBranch: String = ""
    var upstream: String = ""
    var aheadCount: Int = 0
    var behindCount: Int = 0
    var isClean: Bool = true
    var commitMessage: String = ""
    var isLoading: Bool = false
    var error: String?

    private var _directory: String = ""
    private var _repositoryPath: String = ""
    private var rootCache: [String: String] = [:]
    private var resolveGeneration: Int = 0

    // Fallback poll for changes FSEvents can't see (e.g. edits over NFS).
    private let fallbackRefreshInterval: TimeInterval = 30.0
    // How long to keep ignoring watcher events after an app-owned git mutation
    // finishes, so the mutation's own FSEvents don't trigger a redundant refresh.
    private let watcherSettleDelay: TimeInterval = 0.6
    // Set on the main actor; torn down in the nonisolated deinit at end-of-life.
    nonisolated(unsafe) private var refreshTimer: Timer?
    private let watcher = RepositoryWatcher(minimumInterval: 1.0)
    private let gitService: GitService
    /// Serializes git index mutations per repository root so concurrent clicks
    /// in one worktree never race on `.git/index.lock`, while operations in
    /// other worktrees (and slow network ops like pull/push/fetch) run freely.
    private var rootMutationQueues: [String: DispatchQueue] = [:]

    private func mutationQueue(for root: String) -> DispatchQueue {
        if let existing = rootMutationQueues[root] { return existing }
        let queue = DispatchQueue(label: "com.cortland.git.mutations.\(root)", qos: .userInitiated)
        rootMutationQueues[root] = queue
        return queue
    }
    private var refreshGeneration: Int = 0
    private var refreshInFlight = false
    private var refreshAgainWhenDone = false
    /// Long-running operation in progress, keyed by repository root.
    private var operations: [String: Operation] = [:]
    /// In-flight app-owned mutations, keyed by repository root.
    private var pendingMutations: [String: Int] = [:]
    private var watcherSuppressed: Bool = false
    private var unsuppressWork: DispatchWorkItem?
    private var isPanelVisible = true
    private(set) var isStale = false

    init(gitService: GitService = GitService()) {
        self.gitService = gitService
        watcher.onChange = { [weak self] in
            guard let self, !self.watcherSuppressed else { return }
            self.backgroundRefresh()
        }
    }

    /// A watcher or fallback-timer tick: refreshes while the panel is shown,
    /// otherwise remembers the model is behind.
    func backgroundRefresh() {
        guard isPanelVisible else {
            isStale = true
            return
        }
        refreshStatus()
    }

    /// Called by the panel whenever it may have been shown or hidden.
    func setPanelVisible(_ visible: Bool) {
        isPanelVisible = visible
        guard visible else { return }
        if isStale {
            refreshStatus()
        } else if _repositoryPath.isEmpty && !_directory.isEmpty {
            resolveDirectory(_directory, bypassCache: true)
        }
    }

    var repositoryPath: String { _repositoryPath }

    var operation: Operation? { operations[_repositoryPath] }

    var stagedCount: Int {
        files.reduce(0) { $0 + ($1.isStaged ? 1 : 0) }
    }

    var hasStagedChanges: Bool {
        files.contains { $0.isStaged }
    }

    private func notifyChanged() {
        onChange?()
    }

    private func setOperation(_ op: Operation?, for root: String) {
        guard operations[root] != op else { return }
        if let op {
            operations[root] = op
        } else {
            operations.removeValue(forKey: root)
        }
        if root == _repositoryPath {
            onOperationChange?()
        }
    }

    deinit {
        refreshTimer?.invalidate()
    }

    // MARK: - Following the selected worktree

    /// Follows the repository containing `directory` (the focused pane's
    /// working directory). Resolves off the main thread with a generation guard
    /// so a late lookup never overrides a click (`showRepository`).
    func setDirectory(_ directory: String) {
        guard !directory.isEmpty, directory != _directory else { return }
        _directory = directory
        resolveDirectory(directory, bypassCache: false)
    }

    /// Shows the checkout whose top folder is `root` (a worktree's path, as git
    /// lists it) immediately: nothing is left showing, or acting on, the last
    /// checkout while a lookup runs, and any in-flight lookup is dropped.
    func showRepository(_ root: String) {
        guard !root.isEmpty else { return }
        let clean = Verify.cleanPath(root)
        _directory = clean
        rootCache[clean] = clean
        resolveGeneration += 1
        rootResolved(clean)
    }

    /// Called when the focused pane returns to its shell prompt (OSC 133).
    /// Re-resolves without cache so `git init` or `cd` updates the panel.
    func onPromptReturned(directory: String = "") {
        let target = directory.isEmpty ? _directory : directory
        if !target.isEmpty && target != _directory {
            _directory = target
        }
        guard !_directory.isEmpty else { return }
        resolveDirectory(_directory, bypassCache: true)
    }

    /// Synchronous convenience used by existing tests and callers that already
    /// have a directory path and expect immediate root resolution.
    func setRepositoryPath(_ path: String) {
        _directory = path
        resolveGeneration += 1
        guard let repositoryRoot = WorkspaceResolver.cachedGitRoot(from: path) else {
            rootResolved("")
            return
        }
        let clean = Verify.cleanPath(repositoryRoot)
        rootCache[path] = clean
        rootResolved(clean)
    }

    private func resolveDirectory(_ directory: String, bypassCache: Bool) {
        guard !directory.isEmpty else { return }
        if !bypassCache, let cached = rootCache[directory] {
            resolveGeneration += 1
            rootResolved(cached)
            return
        }
        resolveGeneration += 1
        let generation = resolveGeneration
        let service = gitService
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let root = service.repositoryRoot(from: directory).map(Verify.cleanPath) ?? ""
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !root.isEmpty {
                        self.rootCache[directory] = root
                    } else {
                        self.rootCache.removeValue(forKey: directory)
                    }
                    if generation == self.resolveGeneration {
                        self.rootResolved(root)
                    }
                }
            }
        }
    }

    private func rootResolved(_ root: String) {
        guard root != _repositoryPath else { return }
        _repositoryPath = root
        refreshGeneration += 1
        currentBranch = ""
        upstream = ""
        aheadCount = 0
        behindCount = 0
        files = []
        branchDiffFiles = []
        branchDiffBaseBranch = ""
        isClean = true
        error = nil
        isStale = false
        stopAutoRefresh()
        unsuppressWork?.cancel()
        unsuppressWork = nil
        watcherSuppressed = (pendingMutations[root] ?? 0) > 0

        if !root.isEmpty {
            startAutoRefresh()
            var watchPaths = [root]
            let linkedGitDir = Self.linkedWorktreeGitDir(forRoot: root)
            if let linkedGitDir {
                watchPaths.append(linkedGitDir)
            }
            let status = GitWatchFilter.statusFilter(root: root, linkedGitDir: linkedGitDir)
            watcher.start(paths: watchPaths, filter: status.filter, onFire: status.onFire)
            refreshStatus(force: true)
        } else {
            isLoading = false
        }
        notifyChanged()
        onOperationChange?()
    }

    /// The repository's git directory: `<root>/.git` when that is a directory,
    /// else the linked worktree's resolved pointer; nil when neither resolves.
    nonisolated static func gitDirectory(forRoot root: String) -> String? {
        let dotGit = URL(fileURLWithPath: root).appendingPathComponent(".git").path
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory), isDirectory.boolValue {
            return dotGit
        }
        return linkedWorktreeGitDir(forRoot: root)
    }

    /// For a linked worktree whose root `.git` is a *file*, the resolved git
    /// directory it points at (`<mainrepo>/.git/worktrees/<name>`); nil for a
    /// normal repo whose `.git` is a directory.
    nonisolated static func linkedWorktreeGitDir(forRoot root: String) -> String? {
        let dotGit = URL(fileURLWithPath: root).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let contents = try? String(contentsOf: dotGit, encoding: .utf8),
              let pointer = RepositoryWatcher.gitdirPointer(fromGitFileContents: contents) else {
            return nil
        }
        if pointer.hasPrefix("/") { return pointer }
        return URL(fileURLWithPath: root).appendingPathComponent(pointer).standardizedFileURL.path
    }

    func refreshStatus(force: Bool = false) {
        if _repositoryPath.isEmpty {
            if !_directory.isEmpty {
                resolveDirectory(_directory, bypassCache: true)
            }
            return
        }
        guard force || !isLoading else { return }
        isStale = false

        if refreshInFlight {
            refreshAgainWhenDone = true
            return
        }

        refreshInFlight = true
        isLoading = true
        error = nil
        refreshGeneration += 1
        let generation = refreshGeneration
        let repositoryPath = _repositoryPath

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let branch = self.getCurrentBranch(repositoryRoot: repositoryPath)
            let statusItems = self.getGitStatus(repositoryRoot: repositoryPath)
            let counts = self.getAheadBehindCounts(repositoryRoot: repositoryPath)
            let upstreamName = self.getUpstream(repositoryRoot: repositoryPath)
            let branchDiff = self.getBranchDiff(repositoryRoot: repositoryPath, currentBranch: branch)

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.refreshInFlight = false
                    defer {
                        if self.refreshAgainWhenDone {
                            self.refreshAgainWhenDone = false
                            self.refreshStatus(force: true)
                        }
                    }

                    guard self.refreshGeneration == generation,
                          self._repositoryPath == repositoryPath else { return }

                    self.currentBranch = branch
                    self.upstream = upstreamName
                    self.aheadCount = counts.ahead
                    self.behindCount = counts.behind
                    self.branchDiffBaseBranch = branchDiff.baseBranch
                    self.branchDiffFiles = branchDiff.files
                    if let statusItems {
                        self.files = statusItems
                        self.isClean = statusItems.isEmpty
                    }
                    self.isLoading = false
                    self.notifyChanged()
                }
            }
        }
    }

    private func startAutoRefresh() {
        stopAutoRefresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: fallbackRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.backgroundRefresh() }
        }
    }

    private func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        watcher.stop()
    }

    private nonisolated func getCurrentBranch(repositoryRoot: String) -> String {
        do {
            return try gitService.currentBranch(repositoryRoot: repositoryRoot)
        } catch {
            return "unknown"
        }
    }

    private nonisolated func getUpstream(repositoryRoot: String) -> String {
        guard let r = try? gitService.run(
            repositoryRoot: repositoryRoot,
            arguments: ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"],
            allowOptionalLocks: false
        ), r.succeeded else { return "" }
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated func getAheadBehindCounts(repositoryRoot: String) -> (ahead: Int, behind: Int) {
        ((try? gitService.aheadBehindCounts(repositoryRoot: repositoryRoot)) ?? nil) ?? (ahead: 0, behind: 0)
    }

    private nonisolated func getBranchDiff(
        repositoryRoot: String,
        currentBranch: String
    ) -> (baseBranch: String, files: [GitBranchDiffItem]) {
        guard let baseBranch = try? gitService.defaultBranch(repositoryRoot: repositoryRoot),
              baseBranch != currentBranch else {
            return ("", [])
        }
        let entries = (try? gitService.changedFilesAgainstDefaultBranch(
            repositoryRoot: repositoryRoot, defaultBranch: baseBranch
        )) ?? []
        let items = Self.sortedByPath(
            entries.map { GitBranchDiffItem(path: $0.path, status: $0.status) },
            path: \.path
        )
        return (items.isEmpty ? "" : baseBranch, items)
    }

    /// Orders the panel's file lists by full relative path, so files group by
    /// directory and same-named files in different directories stay apart.
    nonisolated static func sortedByPath<Item>(_ items: [Item], path: KeyPath<Item, String>) -> [Item] {
        items.sorted { $0[keyPath: path] < $1[keyPath: path] }
    }

    /// Returns nil on a git failure (distinct from an empty array, which means a
    /// genuinely clean tree) so the caller can keep the last-known file list
    /// instead of flashing the panel to "Working tree clean" on a transient error.
    private nonisolated func getGitStatus(repositoryRoot: String) -> [GitFileItem]? {
        do {
            return Self.sortedByPath(
                try gitService.status(repositoryRoot: repositoryRoot)
                    .map {
                        GitFileItem(
                            path: $0.path, stagedChar: $0.stagedStatus, unstagedChar: $0.unstagedStatus,
                            originalPath: $0.originalPath
                        )
                    },
                path: \.path
            )
        } catch WorktreeService.WorktreeError.gitFailed(_) {
            // git ran and exited non-zero (no repository at this path, or its
            // root was just deleted): the panel has always shown that as clean.
            return []
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.error = "Failed to get git status: \(message)" }
            }
        }

        return nil
    }

    /// Normalizes carriage-return progress rewrites in git's output.
    nonisolated static func displayOutput(_ output: String) -> String {
        output
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { rawLine -> String in
                var line = String(rawLine)
                if line.hasSuffix("\r") { line.removeLast() }
                if let cr = line.lastIndex(of: "\r") {
                    return String(line[line.index(after: cr)...])
                }
                return line
            }
            .joined(separator: "\n")
    }

    // MARK: - Git Operations (all per-root safe)

    func stageFile(_ file: GitFileItem, in root: String? = nil) {
        stage(path: file.path, in: root)
    }

    func stage(path: String, in explicitRoot: String? = nil) {
        let root = resolvedRoot(explicitRoot)
        guard !root.isEmpty else { return }
        executeGitCommand(["add", "--", path], in: root, title: "Stage") { [weak self] success in
            guard let self, root == self._repositoryPath else { return }
            if success {
                self.applyOptimisticStaging(to: path, staged: true)
                self.refreshStatus(force: true)
            }
        }
    }

    func unstageFile(_ file: GitFileItem, in root: String? = nil) {
        unstage(path: file.path, in: root)
    }

    func unstage(path: String, in explicitRoot: String? = nil) {
        let root = resolvedRoot(explicitRoot)
        guard !root.isEmpty else { return }
        executeGitCommand(["reset", "HEAD", "--", path], in: root, title: "Unstage") { [weak self] success in
            guard let self, root == self._repositoryPath else { return }
            if success {
                self.applyOptimisticStaging(to: path, staged: false)
                self.refreshStatus(force: true)
            }
        }
    }

    private func applyOptimisticStaging(to path: String, staged: Bool) {
        guard let index = files.firstIndex(where: { $0.path == path }) else { return }
        guard let chars = Self.optimisticStatusChars(for: files[index], staged: staged) else { return }

        files[index] = GitFileItem(
            path: path, stagedChar: chars.staged, unstagedChar: chars.unstaged,
            originalPath: files[index].originalPath
        )
        notifyChanged()
    }

    nonisolated static func optimisticStatusChars(
        for file: GitFileItem,
        staged: Bool
    ) -> (staged: Character, unstaged: Character)? {
        guard !file.isConflicted else { return nil }

        if staged {
            let stagedChar: Character
            switch file.unstagedStatus {
            case .untracked: stagedChar = "A"
            case .unmodified: stagedChar = statusChar(file.stagedStatus)
            default: stagedChar = statusChar(file.unstagedStatus)
            }
            return (stagedChar, " ")
        }

        if file.stagedStatus == .added {
            return ("?", "?")
        }
        let unstagedChar: Character
        switch file.stagedStatus {
        case .unmodified: unstagedChar = statusChar(file.unstagedStatus)
        default: unstagedChar = statusChar(file.stagedStatus)
        }
        return (" ", unstagedChar)
    }

    private nonisolated static func statusChar(_ status: GitFileStatus) -> Character {
        status.rawValue.first ?? " "
    }

    func stageAllFiles(in explicitRoot: String? = nil) {
        let root = resolvedRoot(explicitRoot)
        guard !root.isEmpty else { return }
        executeGitCommand(["add", "."], in: root, title: "Stage") { [weak self] success in
            guard let self, success, root == self._repositoryPath else { return }
            self.refreshStatus(force: true)
        }
    }

    func unstageAllFiles(in explicitRoot: String? = nil) {
        let root = resolvedRoot(explicitRoot)
        guard !root.isEmpty else { return }
        executeGitCommand(["reset", "HEAD"], in: root, title: "Unstage") { [weak self] success in
            guard let self, success, root == self._repositoryPath else { return }
            self.refreshStatus(force: true)
        }
    }

    nonisolated static let nothingStagedMessage = "No files are staged. Stage the files you want to include, then commit again."

    /// Whether a failed `git commit`'s stdout says there were changes but none staged.
    private nonisolated static func isNothingStaged(_ output: String) -> Bool {
        output.contains("no changes added to commit") || output.contains("nothing added to commit")
    }

    func commit(message: String, completion: (@MainActor (Bool, String?) -> Void)? = nil) {
        let root = _repositoryPath
        guard !root.isEmpty, operations[root] == nil else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onOperationFinished?("Commit", false, "Commit message cannot be empty", root)
            completion?(false, "Commit message cannot be empty")
            return
        }

        setOperation(.commit, for: root)
        executeGitCommandWithOutput(["commit", "-m", trimmed], in: root, timeout: Self.userOperationTimeout) { [weak self] success, output, errorOutput in
            guard let self else { return }
            self.setOperation(nil, for: root)
            if success {
                if root == self._repositoryPath {
                    self.commitMessage = ""
                    self.notifyChanged()
                    self.refreshStatus(force: true)
                }
                self.onCommitted?(root)
                let text = Self.displayOutput(output ?? "")
                self.onOperationFinished?("Commit", true, text, root)
                completion?(true, nil)
            } else {
                let err = Self.isNothingStaged(output ?? "")
                    ? Self.nothingStagedMessage
                    : Self.displayOutput(errorOutput?.isEmpty == false ? errorOutput! : (output ?? "Failed to commit changes"))
                self.onOperationFinished?("Commit", false, err, root)
                completion?(false, err)
            }
        }
    }

    /// Generates a commit message for the currently shown worktree, tracking
    /// busy state per root and reporting `root` when done so a late result
    /// fills the right worktree's draft.
    func generateCommitMessage(
        config: CommitMessageConfig,
        generator: CommitMessageGenerator = CommitMessageGenerator()
    ) {
        let root = _repositoryPath
        guard !root.isEmpty, operations[root] == nil else { return }
        let stagedOnly = hasStagedChanges
        setOperation(.generate, for: root)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = generator.generate(in: root, stagedOnly: stagedOnly, config: config)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.setOperation(nil, for: root)
                    switch result {
                    case .success(let message):
                        self.onCommitMessageGenerated?(message, nil, root)
                    case .failure(let error):
                        self.onCommitMessageGenerated?("", error.message, root)
                    }
                }
            }
        }
    }

    /// Discards changes to `file` in `explicitRoot` (or the shown repository
    /// when nil). Safe even if the user switched worktrees while a confirmation
    /// dialog was open.
    func discardChanges(
        _ file: GitFileItem,
        in explicitRoot: String? = nil,
        completion: (@MainActor (Bool, String?) -> Void)? = nil
    ) {
        let root = resolvedRoot(explicitRoot)
        guard !root.isEmpty else {
            completion?(false, "No repository selected")
            return
        }
        let commands = Self.discardCommands(for: file)
        runDiscardCommands(commands, in: root, completion: completion)
    }

    nonisolated enum DiscardKind: Equatable, Sendable {
        case untrackedDirectory
        case untrackedFile
        case added
        case tracked
    }

    nonisolated static func discardKind(for file: GitFileItem) -> DiscardKind {
        if file.unstagedStatus == .untracked {
            return file.isDirectory ? .untrackedDirectory : .untrackedFile
        }
        if file.stagedStatus == .added {
            return .added
        }
        return .tracked
    }

    /// Discards `path` in `explicitRoot` (or the shown repository when nil).
    /// Always re-reads the file's current status from `explicitRoot` right
    /// before running git; when `expectedKind` is supplied and the file has
    /// changed kind since the confirmation dialog opened, does nothing and
    /// reports that it changed.
    func discard(
        path: String,
        expectedKind: DiscardKind? = nil,
        in explicitRoot: String? = nil,
        completion: (@MainActor (Bool, String?) -> Void)? = nil
    ) {
        let root = resolvedRoot(explicitRoot)
        guard !root.isEmpty else {
            completion?(false, "No repository selected")
            return
        }
        let service = gitService
        let queue = mutationQueue(for: root)
        beginAppMutation(for: root)
        queue.async { [weak self] in
            let outcome: (Bool, String?)
            do {
                let entries = try service.status(repositoryRoot: root)
                if let entry = entries.first(where: { $0.path == path }) {
                    let item = GitFileItem(
                        path: entry.path, stagedChar: entry.stagedStatus,
                        unstagedChar: entry.unstagedStatus, originalPath: entry.originalPath
                    )
                    if let expectedKind, Self.discardKind(for: item) != expectedKind {
                        outcome = (false, "'\(path)' changed since the dialog opened. Nothing was discarded.")
                    } else {
                        let cmds = Self.discardCommands(for: item)
                        var failed: String?
                        for args in cmds {
                            let res = try service.run(repositoryRoot: root, arguments: args)
                            if !res.succeeded {
                                failed = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                                if failed?.isEmpty == true { failed = "Failed to discard changes" }
                                break
                            }
                        }
                        outcome = (failed == nil, failed)
                    }
                } else if expectedKind != nil {
                    outcome = (false, "'\(path)' changed since the dialog opened. Nothing was discarded.")
                } else {
                    outcome = (true, nil)
                }
            } catch {
                outcome = (false, error.localizedDescription)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.endAppMutation(for: root)
                    if !outcome.0 {
                        self.onOperationFinished?("Discard", false, outcome.1 ?? "Failed to discard changes", root)
                    } else if root == self._repositoryPath {
                        self.refreshStatus(force: true)
                    }
                    completion?(outcome.0, outcome.1)
                }
            }
        }
    }

    private nonisolated static func discardCommands(for file: GitFileItem) -> [[String]] {
        if file.unstagedStatus == .untracked {
            return [["clean", "-fd", "--", file.path]]
        } else if file.stagedStatus == .added {
            return [["rm", "-f", "--", file.path]]
        } else if (file.stagedStatus == .renamed || file.stagedStatus == .copied), let source = file.originalPath {
            var cmds = [["rm", "-f", "--", file.path]]
            if file.stagedStatus == .renamed {
                cmds.append(["checkout", "HEAD", "--", source])
            }
            return cmds
        } else if file.isStaged {
            return [["checkout", "HEAD", "--", file.path]]
        } else {
            return [["checkout", "--", file.path]]
        }
    }

    private func runDiscardCommands(
        _ commands: [[String]],
        in root: String,
        completion: (@MainActor (Bool, String?) -> Void)?
    ) {
        guard let first = commands.first else {
            if root == _repositoryPath { refreshStatus(force: true) }
            completion?(true, nil)
            return
        }
        let rest = Array(commands.dropFirst())
        executeGitCommandWithOutput(first, in: root) { [weak self] success, _, errorOutput in
            guard let self else {
                completion?(false, "Failed to discard changes")
                return
            }
            guard success else {
                let err = errorOutput ?? "Failed to discard changes"
                self.onOperationFinished?("Discard", false, err, root)
                completion?(false, err)
                return
            }
            if rest.isEmpty {
                if root == self._repositoryPath { self.refreshStatus(force: true) }
                completion?(true, nil)
            } else {
                self.runDiscardCommands(rest, in: root, completion: completion)
            }
        }
    }

    func pull(completion: (@MainActor (Bool, String?) -> Void)? = nil) {
        let root = _repositoryPath
        guard !root.isEmpty, operations[root] == nil else { return }
        // With new commits on both sides, git refuses to pull unless it's told
        // whether to merge or rebase. Merge when the person's config doesn't say.
        let branchKey = "branch.\(currentBranch).rebase"
        executeGitCommandWithOutput(
            ["config", "--get-regexp", #"^(pull\.(rebase|ff)|branch\..*\.rebase)$"#], in: root, serializeInRoot: false
        ) { [weak self] _, output, _ in
            guard let self else { return }
            let configured = (output ?? "").split(separator: "\n").contains {
                $0.hasPrefix("pull.") || $0.hasPrefix(branchKey + " ")
            }
            self.runUserOperation(.pull, title: "Pull", arguments: configured ? ["pull"] : ["pull", "--no-rebase"],
                                  in: root, completion: completion)
        }
    }

    func push(completion: (@MainActor (Bool, String?) -> Void)? = nil) {
        runUserOperation(.push, title: "Push", arguments: ["push"], completion: completion)
    }

    func fetch(completion: (@MainActor (Bool, String?) -> Void)? = nil) {
        runUserOperation(.fetch, title: "Fetch", arguments: ["fetch"], completion: completion)
    }

    private func runUserOperation(
        _ op: Operation,
        title: String,
        arguments: [String],
        in explicitRoot: String? = nil,
        completion: (@MainActor (Bool, String?) -> Void)?
    ) {
        let root = explicitRoot ?? _repositoryPath
        guard !root.isEmpty, operations[root] == nil else { return }
        setOperation(op, for: root)
        // Network operations (pull/push/fetch) can take minutes; run them
        // outside the per-root index mutation queue so staging/committing in
        // other worktrees (or this one) is not blocked behind a slow remote.
        executeGitCommandWithOutput(
            arguments, in: root, timeout: Self.userOperationTimeout, serializeInRoot: false
        ) { [weak self] success, output, errorOutput in
            guard let self else { return }
            self.setOperation(nil, for: root)
            if success {
                if root == self._repositoryPath { self.refreshStatus(force: true) }
                let text = Self.displayOutput(output ?? "")
                self.onOperationFinished?(title, true, text, root)
                completion?(true, text)
            } else {
                let err = Self.displayOutput(errorOutput?.isEmpty == false ? errorOutput! : (output ?? "Failed to \(title.lowercased())"))
                self.onOperationFinished?(title, false, err, root)
                completion?(false, err)
            }
        }
    }

    private func resolvedRoot(_ explicitRoot: String?) -> String {
        if let explicitRoot, !explicitRoot.isEmpty {
            return Verify.cleanPath(explicitRoot)
        }
        return _repositoryPath
    }

    private static let userOperationTimeout: TimeInterval = 30 * 60

    private func executeGitCommand(
        _ arguments: [String],
        in repoPath: String,
        title: String,
        timeout: TimeInterval = ProcessRunner.defaultTimeout,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let service = gitService
        let queue = mutationQueue(for: repoPath)
        beginAppMutation(for: repoPath)
        queue.async { [weak self] in
            do {
                let result = try service.run(repositoryRoot: repoPath, arguments: arguments, timeout: timeout)
                let success = result.succeeded
                let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.endAppMutation(for: repoPath)
                        if !success {
                            self.onOperationFinished?(title, false, err.isEmpty ? "git \(title.lowercased()) failed" : err, repoPath)
                        }
                        completion(success)
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.endAppMutation(for: repoPath)
                        if repoPath == self._repositoryPath {
                            self.error = "Failed to execute git command: \(message)"
                        }
                        self.onOperationFinished?(title, false, message, repoPath)
                        completion(false)
                    }
                }
            }
        }
    }

    private func executeGitCommandWithOutput(
        _ arguments: [String],
        in repoPath: String,
        timeout: TimeInterval = ProcessRunner.defaultTimeout,
        serializeInRoot: Bool = true,
        completion: @escaping @MainActor (Bool, String?, String?) -> Void
    ) {
        let service = gitService
        let queue = serializeInRoot ? mutationQueue(for: repoPath) : DispatchQueue.global(qos: .userInitiated)
        beginAppMutation(for: repoPath)
        queue.async { [weak self] in
            do {
                let result = try service.run(repositoryRoot: repoPath, arguments: arguments, timeout: timeout)
                let success = result.succeeded
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.endAppMutation(for: repoPath)
                        completion(success, result.stdout, result.stderr)
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.endAppMutation(for: repoPath)
                        if repoPath == self?._repositoryPath {
                            self?.error = "Failed to execute git command: \(message)"
                        }
                        completion(false, nil, message)
                    }
                }
            }
        }
    }

    // MARK: - App-owned mutation suppression (per root)

    private func beginAppMutation(for root: String) {
        pendingMutations[root, default: 0] += 1
        guard root == _repositoryPath else { return }
        watcherSuppressed = true
        unsuppressWork?.cancel()
        unsuppressWork = nil
    }

    private func endAppMutation(for root: String) {
        let left = max(0, (pendingMutations[root] ?? 1) - 1)
        if left > 0 {
            pendingMutations[root] = left
        } else {
            pendingMutations.removeValue(forKey: root)
        }
        guard left == 0, root == _repositoryPath else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.watcherSuppressed = false }
        }
        unsuppressWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + watcherSettleDelay, execute: work)
    }
}
