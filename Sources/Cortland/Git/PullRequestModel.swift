import Cocoa

extension Notification.Name {
    /// The pull request model changed: a refresh landed, or an operation
    /// started or ended.
    static let pullRequestChanged = Notification.Name("CortlandPullRequestChanged")
}

/// The Changes panel's Pull request section (and the changes pane's PR button):
/// the PR for the selected worktree's branch, its checks, and handing CI
/// failures or review comments to an agent.
///
/// One `gh pr view --json` per refresh. What it learned about a worktree is
/// remembered per root so returning to a worktree shows its PR immediately.
/// Every operation keeps the root it was started for, whatever is shown when
/// it finishes, and callbacks carry that root.
final class PullRequestModel: NSObject {
    /// The window's model, for the views.
    static weak var shared: PullRequestModel?

    /// hidden (no repo, detached HEAD), missing (no gh), unauthenticated,
    /// notGitHub, defaultBranch, loading, none (no PR yet), pullRequest, error.
    enum State: String { case hidden, missing, unauthenticated, notGitHub, defaultBranch, loading, none, pullRequest, error }

    /// What runs in the background, if anything.
    enum Operation: String { case create, prepare, failures, reviews }

    struct KnownPR: Equatable {
        let number: Int
        let branch: String
    }

    struct Environment {
        var agentPanes: () -> [ChangesComments.AgentPane] = { [] }
        var focusedPane: () -> UUID? = { nil }
        var sendToAgent: (UUID, String) -> Bool = { _, _ in false }
        var copyToClipboard: (String) -> Void = { _ in }
        var openURL: (String) -> Void = { _ in }
    }

    static let pollInterval: TimeInterval = 30
    static let maxPollInterval: TimeInterval = 120
    static let freshInterval: TimeInterval = 60

    var environment = Environment()
    let client: GitHubPR.Client

    private(set) var root = ""
    private(set) var branch = ""
    private(set) var panelVisible = false
    private(set) var inFlight = false
    private(set) var snapshot = GitHubPR.Snapshot()
    private var availability: GitHubPR.Availability = .unknown
    private var repo: GitHubPR.RepoInfo?
    /// The root `repo` belongs to.
    private var repoRoot = ""
    private var stale = false
    private var againWhenDone = false
    private var recheckAvailability = true
    private var generation = 0
    private var lastRefresh: Date?
    nonisolated(unsafe) private var pollTimer: Timer?
    private(set) var nextPollInterval: TimeInterval = PullRequestModel.pollInterval

    /// Per-root busy operation, so switching worktrees never hides or blocks another root's work.
    private var operations: [String: Operation] = [:]

    private struct Known {
        var branch: String
        var snapshot: GitHubPR.Snapshot
        var repo: GitHubPR.RepoInfo?
        var fetched: Date?
    }
    private var knownByRoot: [String: Known] = [:]

    /// The dialog's answers, each carrying the root it was started for.
    var onDraftReady: ((GitHubPR.Draft, String) -> Void)?
    var onCreated: ((String, String) -> Void)?
    var onCreateFailed: ((String, String) -> Void)?
    /// A refresh landed (tests wait on it).
    var onRefreshed: (() -> Void)?
    /// A Send finished: `(note, root)`.
    var onHandedOff: ((String, String) -> Void)?

    init(client: GitHubPR.Client = GitHubPR.Client()) {
        self.client = client
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(appBecameActive), name: NSApplication.didBecomeActiveNotification, object: nil
        )
    }

    deinit {
        pollTimer?.invalidate()
    }

    @objc private func appBecameActive() {
        if panelVisible { ensureFresh() }
    }

    private func changed() {
        NotificationCenter.default.post(name: .pullRequestChanged, object: self)
    }

    // MARK: - What the views show

    var operation: Operation? { operations[root] }
    func operation(for worktreeRoot: String) -> Operation? { operations[Verify.cleanPath(worktreeRoot)] }

    var pr: GitHubPR.PullRequest? { snapshot.pr }
    var defaultBranch: String { repo?.defaultBranch ?? "" }
    var error: String { snapshot.error }
    var passed: Int { pr?.count(.passed) ?? 0 }
    var failed: Int { pr?.count(.failed) ?? 0 }
    var pending: Int { pr?.count(.pending) ?? 0 }
    /// The tooltip of the check counts: a key, then each check by name.
    var checksTip: String {
        let list = (pr?.checks ?? []).map { check -> String in
            switch check.state {
            case .passed: return "\u{2713} " + check.name
            case .failed: return "\u{2717} " + check.name
            case .pending: return "\u{25CF} " + check.name
            case .skipped: return "\u{2013} " + check.name
            }
        }
        return "\u{2713} passed   \u{2717} failed   \u{25CF} running\n\n" + list.joined(separator: "\n")
    }
    var isPolling: Bool { pollTimer != nil }

    /// Pull requests seen so far, keyed by clean worktree root.
    var known: [String: KnownPR] {
        var out: [String: KnownPR] = [:]
        for (key, entry) in knownByRoot {
            if let pr = entry.snapshot.pr {
                out[key] = KnownPR(number: pr.number, branch: entry.branch)
            }
        }
        return out
    }

    func knownPR(for worktreeRoot: String) -> KnownPR? {
        let key = Verify.cleanPath(worktreeRoot)
        guard let entry = knownByRoot[key], let pr = entry.snapshot.pr else { return nil }
        return KnownPR(number: pr.number, branch: entry.branch)
    }

    private var isHiddenBranch: Bool {
        root.isEmpty || branch.isEmpty || branch.hasPrefix("(") || branch == "unknown"
    }

    var state: State {
        if isHiddenBranch { return .hidden }
        switch availability {
        case .missing: return .missing
        case .unauthenticated: return .unauthenticated
        case .unknown: return .loading
        case .ready: break
        }
        if !snapshot.isGitHub { return inFlight && repo == nil ? .loading : .notGitHub }
        if snapshot.pr != nil { return .pullRequest }
        if !snapshot.error.isEmpty { return .error }
        if let repo, branch == repo.defaultBranch { return .defaultBranch }
        return .none
    }

    /// The one line when gh is missing or logged out.
    var hint: String {
        switch state {
        case .missing: return "Install the GitHub CLI (gh) to open PRs"
        case .unauthenticated: return "Run gh auth login to open PRs"
        default: return ""
        }
    }

    /// Whether `path` is the repository this model follows.
    func follows(_ path: String) -> Bool {
        !root.isEmpty && Verify.cleanPath(path) == Verify.cleanPath(root)
    }

    // MARK: - Inputs

    private func remember() {
        guard !root.isEmpty else { return }
        knownByRoot[root] = Known(branch: branch, snapshot: snapshot, repo: repo, fetched: lastRefresh)
    }

    /// `worktreeRoot`'s pull request may have changed (a push or PR creation
    /// there): fetched again now if it is the one shown, else when it next is.
    func invalidate(root worktreeRoot: String) {
        let key = Verify.cleanPath(worktreeRoot)
        if var entry = knownByRoot[key] {
            entry.fetched = nil
            knownByRoot[key] = entry
        }
        if key == root {
            refresh()
        }
    }

    /// Follows the Changes panel's repository and branch. A worktree seen
    /// before shows what it showed then immediately, and fetches again only
    /// when that is stale or old.
    func setRepository(root rawRoot: String, branch newBranch: String) {
        let newRoot = rawRoot.isEmpty ? "" : Verify.cleanPath(rawRoot)
        guard newRoot != root || newBranch != branch else { return }
        let newRootChosen = newRoot != root
        root = newRoot
        branch = newBranch
        generation += 1
        snapshot = GitHubPR.Snapshot()
        if newRootChosen {
            repo = nil
            repoRoot = ""
        } else {
            snapshot.isGitHub = repo != nil
        }
        stopPolling()
        lastRefresh = nil
        stale = true

        if let known = knownByRoot[newRoot], known.branch == newBranch, !newBranch.isEmpty {
            snapshot = known.snapshot
            repo = known.repo
            repoRoot = known.repo != nil ? newRoot : ""
            lastRefresh = known.fetched
            stale = lastRefresh == nil
            schedulePoll(previousPending: pending)
        }
        changed()
        if panelVisible { ensureFresh() }
    }

    func setPanelVisible(_ visible: Bool) {
        guard visible != panelVisible else { return }
        panelVisible = visible
        if !visible { stopPolling() }
        changed()
        if visible { ensureFresh() }
    }

    /// Refreshes when stale or older than a minute (the changes pane calls
    /// this when it shows).
    func ensureFresh() {
        guard state != .hidden else { return }
        let old = lastRefresh.map { Date().timeIntervalSince($0) > Self.freshInterval } ?? true
        if stale || old || availability != .ready { refresh() }
    }

    /// Refreshes now; also re-checks gh's install and login when it wasn't ready.
    func refresh() {
        guard !isHiddenBranch else { return }
        if inFlight {
            againWhenDone = true
            return
        }
        stale = false
        inFlight = true
        let known: GitHubPR.Availability = availability == .ready && !recheckAvailability ? availability : .unknown
        recheckAvailability = false
        generation += 1
        let generation = generation
        let root = root
        let knownRepo = repoRoot == root ? repo : nil
        let client = client
        changed()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let s = client.fetch(root: root, known: known, knownRepo: knownRepo)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.inFlight = false
                    if generation == self.generation { self.apply(s) }
                    if self.againWhenDone {
                        self.againWhenDone = false
                        self.refresh()
                    } else {
                        self.changed()
                    }
                    self.onRefreshed?()
                }
            }
        }
    }

    private func apply(_ s: GitHubPR.Snapshot) {
        let previousPending = pending
        availability = s.availability
        if s.availability != .ready { recheckAvailability = true }
        if let r = s.repo {
            repo = r
            repoRoot = root
        }
        snapshot = s
        lastRefresh = Date()
        if s.availability == .ready && s.error.isEmpty { remember() }
        schedulePoll(previousPending: previousPending)
        changed()
    }

    // MARK: - Polling

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        nextPollInterval = Self.pollInterval
    }

    /// Only an open PR with checks still running is worth polling, and only
    /// on screen. A closed or merged PR's leftover runs don't matter any more.
    private func schedulePoll(previousPending: Int) {
        guard let pr, pr.isOpen, pending > 0, panelVisible else { return stopPolling() }
        if pending != previousPending { nextPollInterval = Self.pollInterval }
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: nextPollInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pollTimer = nil
                if self.panelVisible { self.refresh() }
            }
        }
        nextPollInterval = min(nextPollInterval * 2, Self.maxPollInterval)
    }

    // MARK: - Actions (per-root safe)

    func openInBrowser() {
        let u = pr?.url ?? repo?.url ?? ""
        if !u.isEmpty { environment.openURL(u) }
    }

    private func setOperation(_ op: Operation?, for worktreeRoot: String) {
        guard operations[worktreeRoot] != op else { return }
        if let op {
            operations[worktreeRoot] = op
        } else {
            operations.removeValue(forKey: worktreeRoot)
        }
        changed()
    }

    /// Builds the Open PR dialog's title and body; `onDraftReady` answers with `(draft, root)`.
    func prepareCreate() {
        guard !root.isEmpty, operations[root] == nil else { return }
        let targetRoot = root
        setOperation(.prepare, for: targetRoot)
        let (base, branch, client) = (defaultBranch, branch, client)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let d = client.draftFor(root: targetRoot, base: base, branch: branch)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.setOperation(nil, for: targetRoot)
                    self.onDraftReady?(d, targetRoot)
                }
            }
        }
    }

    /// Creates a PR in `explicitRoot` (or the shown root when nil) against
    /// `explicitBase` (or `defaultBranch` when nil).
    func create(
        title: String,
        body: String,
        draft: Bool,
        root explicitRoot: String? = nil,
        base explicitBase: String? = nil
    ) {
        let targetRoot: String
        let targetBase: String
        if let explicitRoot, !explicitRoot.isEmpty {
            targetRoot = Verify.cleanPath(explicitRoot)
            targetBase = explicitBase ?? ""
        } else {
            targetRoot = root
            targetBase = explicitBase ?? defaultBranch
        }
        guard !targetRoot.isEmpty else { return }
        if let existing = operations[targetRoot] {
            if existing != .create {
                onCreateFailed?("Still busy with this branch. Try again in a moment.", targetRoot)
            }
            return
        }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else {
            onCreateFailed?("A pull request needs a title.", targetRoot)
            return
        }
        setOperation(.create, for: targetRoot)
        let client = client
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = client.createPullRequest(root: targetRoot, base: targetBase, title: t, body: body, draft: draft)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.setOperation(nil, for: targetRoot)
                    if r.error.isEmpty {
                        self.onCreated?(r.url, targetRoot)
                    } else {
                        self.onCreateFailed?(r.error, targetRoot)
                    }
                    if targetRoot == self.root { self.stale = true }
                    self.invalidate(root: targetRoot)
                }
            }
        }
    }

    /// Delivers a prompt to an agent in `targetRoot` (the worktree it was
    /// started for, even when another worktree is shown by now).
    private func deliver(_ text: String, what: String, root targetRoot: String) {
        let panes = environment.agentPanes()
        if let target = GitHubPR.pickAgentPane(panes, root: targetRoot, focused: environment.focusedPane()),
           environment.sendToAgent(target.id, text) {
            onHandedOff?("Sent \(what) to \(target.label.isEmpty ? "the agent" : target.label).", targetRoot)
            return
        }
        environment.copyToClipboard(text)
        onHandedOff?("No agent is running in this repository, so \(what) were copied to the clipboard.", targetRoot)
    }

    func sendFailuresToAgent() {
        guard let pr, failed > 0, operations[root] == nil else { return }
        let targetRoot = root
        setOperation(.failures, for: targetRoot)
        let client = client
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let prompt = client.fetchFailurePrompt(root: targetRoot, pr: pr)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.setOperation(nil, for: targetRoot)
                    self.deliver(prompt, what: "the CI failures", root: targetRoot)
                }
            }
        }
    }

    func sendReviewCommentsToAgent() {
        guard let pr, operations[root] == nil else { return }
        let targetRoot = root
        setOperation(.reviews, for: targetRoot)
        let client = client
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = client.fetchReviewPrompt(root: targetRoot, pr: pr)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.setOperation(nil, for: targetRoot)
                    if !r.error.isEmpty {
                        self.onHandedOff?(r.error, targetRoot)
                    } else if r.prompt.isEmpty {
                        self.onHandedOff?("This pull request has no review comments yet.", targetRoot)
                    } else {
                        self.deliver(r.prompt, what: "the review comments", root: targetRoot)
                    }
                }
            }
        }
    }
}
