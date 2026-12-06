import Cocoa

extension Notification.Name {
    /// The pull request model changed: a refresh landed, an operation started
    /// or ended, or a note was set.
    static let pullRequestChanged = Notification.Name("CortlandPullRequestChanged")
}

/// The Git panel's Pull request section (and the changes pane's PR button):
/// the PR for the Git panel's repository and branch, its checks, and handing
/// CI failures or review comments to an agent.
///
/// One `gh pr view --json` per refresh. It refreshes when the repository or
/// branch changes while the panel shows, when the panel is shown, after a
/// push or commit, and when the app becomes active; it polls only while
/// checks run on an open PR and the panel is visible (30 s, backing off to
/// 2 min).
final class PullRequestModel: NSObject {
    /// The window's model, for the views.
    static weak var shared: PullRequestModel?

    /// hidden (no repo, detached HEAD), missing (no gh), unauthenticated,
    /// notGitHub, defaultBranch, loading, none (no PR yet), pullRequest, error.
    enum State: String { case hidden, missing, unauthenticated, notGitHub, defaultBranch, loading, none, pullRequest, error }

    /// What runs in the background, if anything.
    enum Operation: String { case create, prepare, failures, reviews }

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
    private(set) var operation: Operation?
    /// Where the last Send went, for a line under the buttons.
    private(set) var note = ""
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

    /// The dialog's answers.
    var onDraftReady: ((GitHubPR.Draft) -> Void)?
    var onCreated: ((String) -> Void)?
    var onCreateFailed: ((String) -> Void)?
    /// A refresh landed (tests wait on it).
    var onRefreshed: (() -> Void)?
    /// A Send finished: the note.
    var onHandedOff: ((String) -> Void)?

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

    var pr: GitHubPR.PullRequest? { snapshot.pr }
    var defaultBranch: String { repo?.defaultBranch ?? "" }
    var error: String { snapshot.error }
    var passed: Int { pr?.count(.passed) ?? 0 }
    var failed: Int { pr?.count(.failed) ?? 0 }
    var pending: Int { pr?.count(.pending) ?? 0 }
    var isPolling: Bool { pollTimer != nil }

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

    /// Follows the Git panel's repository and branch. A change refreshes when
    /// the panel shows, else marks the model stale.
    func setRepository(root newRoot: String, branch newBranch: String) {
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
        note = ""
        stopPolling()
        lastRefresh = nil
        stale = true
        changed()
        if panelVisible { refresh() }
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
        DispatchQueue.global(qos: .userInitiated).async {
            let s = client.fetch(root: root, known: known, knownRepo: knownRepo)
            DispatchQueue.main.async {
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

    // MARK: - Actions

    func openInBrowser() {
        let u = pr?.url ?? repo?.url ?? ""
        if !u.isEmpty { environment.openURL(u) }
    }

    private func setOperation(_ op: Operation?) {
        guard op != operation else { return }
        operation = op
        changed()
    }

    /// Builds the Open PR dialog's title and body; `onDraftReady` answers.
    func prepareCreate() {
        guard !root.isEmpty, operation == nil else { return }
        setOperation(.prepare)
        let (root, base, branch, client) = (root, defaultBranch, branch, client)
        DispatchQueue.global(qos: .userInitiated).async {
            let d = client.draftFor(root: root, base: base, branch: branch)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.setOperation(nil)
                    self.onDraftReady?(d)
                }
            }
        }
    }

    func create(title: String, body: String, draft: Bool) {
        guard !root.isEmpty, operation == nil else { return }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else {
            onCreateFailed?("A pull request needs a title.")
            return
        }
        setOperation(.create)
        let (root, base, client) = (root, defaultBranch, client)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = client.createPullRequest(root: root, base: base, title: t, body: body, draft: draft)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.setOperation(nil)
                    if r.error.isEmpty { self.onCreated?(r.url) } else { self.onCreateFailed?(r.error) }
                    if root == self.root {
                        self.stale = true
                        self.refresh()
                    }
                }
            }
        }
    }

    private func handedOff(_ text: String) {
        note = text
        changed()
        onHandedOff?(text)
    }

    /// Clears the note (the view does after a while).
    func clearNote() {
        guard !note.isEmpty else { return }
        note = ""
        changed()
    }

    private func deliver(_ text: String, what: String) {
        let panes = environment.agentPanes()
        if let target = GitHubPR.pickAgentPane(panes, root: root, focused: environment.focusedPane()),
           environment.sendToAgent(target.id, text) {
            handedOff("Sent \(what) to \(target.label.isEmpty ? "the agent" : target.label).")
            return
        }
        environment.copyToClipboard(text)
        handedOff("No agent is running in this repository, so \(what) were copied to the clipboard.")
    }

    func sendFailuresToAgent() {
        guard let pr, failed > 0, operation == nil else { return }
        setOperation(.failures)
        let (root, client) = (root, client)
        DispatchQueue.global(qos: .userInitiated).async {
            let prompt = client.fetchFailurePrompt(root: root, pr: pr)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.setOperation(nil)
                    if root == self.root { self.deliver(prompt, what: "the CI failures") }
                }
            }
        }
    }

    func sendReviewCommentsToAgent() {
        guard let pr, operation == nil else { return }
        setOperation(.reviews)
        let (root, client) = (root, client)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = client.fetchReviewPrompt(root: root, pr: pr)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.setOperation(nil)
                    guard root == self.root else { return }
                    if !r.error.isEmpty {
                        self.handedOff(r.error)
                    } else if r.prompt.isEmpty {
                        self.handedOff("This pull request has no review comments yet.")
                    } else {
                        self.deliver(r.prompt, what: "the review comments")
                    }
                }
            }
        }
    }
}
