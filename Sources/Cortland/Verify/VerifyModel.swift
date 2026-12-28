import Foundation

extension Notification.Name {
    /// Any repository's checks changed: a run started or finished, a
    /// question came up or was answered, a note was set.
    static let verifyChecksChanged = Notification.Name("CortlandVerifyChecksChanged")
}

/// The checks of every repository root the window has seen: what runs, the
/// question about a fetched verify.toml, the results, and handing failures to
/// the agent. One run per root at a time; a turn finishing while one runs
/// cancels it (its process group killed) and starts again.
///
/// The question: when a repository's verify.toml came from a remote and has
/// no answer, the root joins a queue and `prompt` describes the first one;
/// the window shows it as a dialog, one at a time. It's asked when a turn
/// there finishes (unless dismissed this turn), and when Run Checks,
/// cortland-ctl verify or Review… needs it. The answers:
///   Allow once   - runs until the next turn finishes, then asks again.
///   Always allow - saved for this content; a change to the file asks again.
///   Don't run    - saved for this content: no checks, no question, until the
///                  file changes (Change… asks again).
///   Not now      - nothing runs, and it asks again when the next turn finishes.
final class VerifyModel {
    /// The window's model, for the views that show checks.
    static weak var shared: VerifyModel?

    struct PaneInfo {
        let id: UUID
        /// Its working directory.
        let directory: String
        let runsAgent: Bool
        let label: String
        /// The linked worktree the pane is in, nil when not in one.
        let worktree: String?

        init(id: UUID, directory: String, runsAgent: Bool, label: String, worktree: String? = nil) {
            self.id = id
            self.directory = directory
            self.runsAgent = runsAgent
            self.label = label
            self.worktree = worktree
        }
    }

    struct Environment {
        /// The [verify] table of config.toml.
        var globalTable: () -> VerifyConfig? = { nil }
        /// Every open pane.
        var panes: () -> [PaneInfo] = { [] }
        var sendToAgent: (UUID, String) -> Bool = { _, _ in false }
        var copyToClipboard: (String) -> Void = { _ in }
        /// Opens a file in the editor (where the checks are defined).
        var openFile: (String) -> Void = { _ in }
        /// The working tree of a root as a tree id (`Verify.treeFingerprint`);
        /// nil when git can't tell. Called off the main thread. Taken again
        /// (with the commit, `revision`) once the commands have run: a run
        /// during which either changed is stale (`Evidence.inputsChanged`).
        var fingerprint: @Sendable (String) -> String? = { Verify.treeFingerprint($0) }
        /// The commit checked out in a root ("" for none). Off the main thread.
        var revision: @Sendable (String) -> String = { root in
            var out = ""
            Verify.headRevision(git: Verify.syncGit(root, timeout: 10)) { out = $0 }
            return out
        }
        /// The sandbox a root's commands run in: `pane`'s, or that of another
        /// sandboxed pane at work there. nil: none. Fails when they can't.
        var confine: (_ root: String, _ pane: UUID?) -> Result<Verify.Confinement?, QueueError> = { _, _ in .success(nil) }
        /// Starts a command (`Verify.threadSpawner`); callbacks on the main thread.
        var spawn: Verify.Spawner = Verify.threadSpawner()
        /// What the commands run with: this process's environment with the
        /// shell's PATH, plus NO_COLOR and CORTLAND_VERIFY.
        var commandEnvironment: () -> [String: String] = {
            var env = ProcessInfo.processInfo.environment
            // A Finder-launched app has a bare PATH; the checks get the shell's.
            env["PATH"] = DocumentFormatter.shellSearchPath
            return env
        }
    }

    /// Runs `work` on the main thread after what's running now.
    private static let later: Verify.Later = { work in
        nonisolated(unsafe) let run = work
        DispatchQueue.main.async { run() }
    }

    /// "off" (nothing to run), "checking" (looking up, off the main thread,
    /// whether the repository's verify.toml was made here or fetched: nothing
    /// runs yet, and a turn, Run Checks or cortland-ctl verify meanwhile
    /// waits for it), "untrusted" (the repository's verify.toml waits for an
    /// answer), "declined" (Don't run), "error" (verify.toml doesn't parse),
    /// "idle" (never ran), "running" or "done".
    enum Status: String {
        case off, checking, untrusted, declined, error, idle, running, done
    }

    enum Trigger: String { case turn, manual, control }

    enum Source: String, Equatable { case none, file, config }

    /// A root's checks, as the views and cortland-ctl see them.
    struct RootState: Equatable {
        var root = ""
        var status: Status = .off
        var reason = ""
        /// What the repository's verify.toml would run.
        var commands: [String] = []
        var file = ""
        /// Command names that Run checks runs.
        var runs: [String] = []
        /// Where the commands come from: `.file`, `.config`, or `.none`.
        var source: Source = .none
        /// True when a worktree inherits `.cortland/verify.toml` from its main checkout.
        var inherited = false
        var checks: [Verify.CheckResult] = []
        var running = false
        /// A later turn changed files since these results.
        var stale = false
        var finishedAt: Date?
        var passed = 0
        var failed = 0
        var timeoutSeconds = Verify.defaultTimeoutSeconds
        var lockWaitSeconds = Verify.defaultLockWaitSeconds
        /// Of `failed`, what an agent can fix (not a wait for a lock that
        /// gave up, nor a suspected intermittent failure).
        var repairable = 0
        /// What the shown checks ran on (`Verify.Evidence`).
        var evidence = Verify.Evidence()
        /// Whose turn it was.
        var pane: UUID?
        var note = ""
        var remote = ""
        var hash = ""
        /// The question is up or queued.
        var asked = false
        var trigger: Trigger = .manual
        /// Nothing ran for these results: they're the last run's, which
        /// passed on the same files with the same commands.
        var reused = false
        /// The file the commands come from: the repository's (or main checkout's)
        /// .cortland/verify.toml when it lists them, else config.toml.
        var definedIn = ""

        /// Whether `definedIn` is a `.cortland/verify.toml` file (own or inherited).
        var definedInRepo: Bool { source == .file || (!definedIn.isEmpty && definedIn == file) }

        var hasResults: Bool { (status == .running || status == .done) && !checks.isEmpty }
        var allPassed: Bool { status == .done && !checks.isEmpty && passed == checks.count }
    }

    /// The question to show: a repository's fetched verify.toml.
    struct Prompt: Equatable {
        let root: String
        let repoName: String
        let file: String
        let commands: [String]
        let remote: String
        let hash: String
        let declined: Bool
        let note: String
        /// For checks that run elsewhere (a headless worker's, in cortlandd):
        /// an answer is saved and nothing runs here, so there's no Allow once.
        var answerOnly = false
    }

    /// One pane's checks, for its Agents panel row.
    struct PaneChecks: Equatable {
        enum State: String { case running, passed, failed }
        let state: State
        let failed: Int
    }

    /// What cortland-ctl verify gets: the run's state, or why it can't run.
    enum ControlReply {
        case started(root: String)
        case finished(RootState)
        case failed(String)
    }

    private final class Run {
        let commands: [Verify.Command]
        let seq: Int
        var cancelled = false
        /// The working tree is being fingerprinted: no command has started.
        var fingerprinting = true
        /// Every command ran; the tree is being looked at again.
        var closing = false
        /// The working tree as the run began; nil when git couldn't tell.
        var tree: String?
        var evidence: Verify.Evidence
        let environment: [String: String]
        /// Runs the commands, once the tree is known.
        var runner: Verify.CheckRunner?
        /// cortland-ctl verify without --wait, answered once it's known
        /// whether this run's commands start or a passing run is reused.
        var startWaiters: [(ControlReply) -> Void] = []
        /// A passing run on the same tree may answer for it.
        let reuse: Bool
        /// Only its `narrow` check runs, decided against this base.
        let narrow: Verify.Narrowed?
        /// The rules it was decided with, to look again when it ends.
        let narrowRules: [Verify.NarrowRule]
        /// The sandbox its commands run in; nil: none.
        let confinement: Verify.Confinement?

        init(commands: [Verify.Command], seq: Int, reuse: Bool, evidence: Verify.Evidence, environment: [String: String],
             narrow: Verify.Narrowed?, narrowRules: [Verify.NarrowRule], confinement: Verify.Confinement?) {
            self.commands = commands
            self.seq = seq
            self.reuse = reuse
            self.evidence = evidence
            self.environment = environment
            self.narrow = narrow
            self.narrowRules = narrowRules
            self.confinement = confinement
        }

        func stop() {
            cancelled = true
            runner?.cancel()
        }
    }

    private final class Root {
        let root: String
        let repository: String
        var settings = Verify.Settings()
        var status: Status = .off
        var reason = ""
        /// The verify.toml content the status is for.
        var fileHash = ""
        /// For the prompt.
        var fileCommands: [String] = []
        var fromFile = false
        /// The checkout the verify.toml actually lives in (`Verify.repoFileRoot`).
        var fileRoot: String
        var remote = ""
        /// Allow once: until the next turn finishes.
        var onceHash = ""
        /// Not now: until the next turn finishes.
        var dismissedHash = ""
        /// Content found to be made here (provenance).
        var localHash = ""
        /// Content whose provenance was looked up.
        var checkedHash = ""
        /// Content whose provenance is being looked up.
        var checkingHash = ""
        // What waits for the lookup: a finished turn (its pane), Run Checks,
        // Review…, cortland-ctl verify calls.
        var pendingTurn = false
        var pendingTurnPane: UUID?
        var pendingRun = false
        var pendingReview = false
        var pendingControl: [() -> Void] = []
        /// Shown in the dialog (the file changed).
        var promptNote = ""
        /// The question is for checks that run elsewhere (`review(answerOnly:)`).
        var answerOnly = false
        var checks: [Verify.CheckResult] = []
        var checksTimeout = Verify.defaultTimeoutSeconds
        var pane: UUID?
        var trigger: Trigger = .manual
        /// Turns that changed files.
        var changeSeq = 0
        /// The changeSeq the shown checks are for.
        var ranSeq = -1
        var finishedAt: Date?
        var note = ""
        var run: Run?
        var waiters: [(ControlReply) -> Void] = []
        /// The last run, when all its checks passed (`Verify.PassedRun`).
        var lastPass: Verify.PassedRun?
        /// The checks shown are the last pass's, reused: nothing ran.
        var reused = false
        /// What the shown checks are for.
        var evidence = Verify.Evidence()
        /// Asked for while a narrowed run was going: started when it ends.
        var afterNarrow: [() -> Void] = []

        init(root: String) {
            self.root = root
            self.repository = Verify.mainRepository(root)
            self.fileRoot = root
        }
    }

    var environment = Environment()
    /// An answer couldn't be saved to the trust file: (root, message).
    var onTrustSaveFailed: ((String, String) -> Void)?
    /// An answer about a verify.toml is in the trust file: cortlandd may have
    /// checks waiting for it.
    var onTrustAnswered: (() -> Void)?

    private let trust: Verify.TrustStore
    private var roots: [String: Root] = [:]
    /// Consecutive automatic sends per pane.
    private var autoRounds: [UUID: Int] = [:]
    /// Panes of workers whose checks wait for their report, and the root.
    private var held: [UUID: String] = [:]
    private var paneResults: [UUID: PaneChecks] = [:]
    /// Roots waiting for an answer.
    private var askQueue: [String] = []
    /// Runs of a base's checks, by their disposable worktree (`runBaseline`).
    private var baselines: [String: Verify.BaselineRun] = [:]
    private(set) var revision = 0

    init(trustPath: String = "") {
        trust = Verify.TrustStore(path: trustPath)
    }

    private func bump() {
        revision += 1
        NotificationCenter.default.post(name: .verifyChecksChanged, object: self)
    }

    func isRunning(_ root: String) -> Bool {
        roots[Verify.cleanPath(root)]?.run != nil
    }

    func autoRounds(pane: UUID) -> Int { autoRounds[pane] ?? 0 }

    /// Each pane's checks, for the Agents panel; panes whose turn hasn't been
    /// checked aren't in it.
    var paneChecks: [UUID: PaneChecks] {
        var out = paneResults
        for r in roots.values {
            if r.run != nil, let pane = r.pane { out[pane] = PaneChecks(state: .running, failed: 0) }
        }
        return out
    }

    // MARK: - Loading

    @discardableResult
    private func load(_ rootIn: String) -> Root {
        let key = Verify.cleanPath(rootIn)
        let r: Root
        if let existing = roots[key] {
            r = existing
        } else {
            r = Root(root: key)
            roots[key] = r
        }
        if r.run != nil { return r }  // settings stay as the run started with them

        r.reason = ""
        r.fromFile = false
        r.fileRoot = key
        r.fileHash = ""
        r.fileCommands = []
        let global = Verify.settings(from: environment.globalTable() ?? VerifyConfig())
        r.fileRoot = Verify.repoFileRoot(key, repository: r.repository)
        let file = Verify.readRepoFile(r.fileRoot)
        r.settings = global
        var status: Status?
        if file.exists {
            r.fileHash = file.hash
            if !file.error.isEmpty {
                status = .error
                r.reason = ".cortland/verify.toml: \(file.error)"
                r.settings = Verify.Settings()
            } else if (file.settings.hasCommands && !file.settings.commands.isEmpty) || !file.settings.narrow.isEmpty {
                // Its commands, or its narrow checks: either runs only once it's allowed.
                r.fromFile = file.settings.hasCommands && !file.settings.commands.isEmpty
                r.fileCommands = file.settings.commands.map(\.command)
                    + file.settings.narrow.map { "\($0.command.command)    # narrow: alone, for a change only in \($0.paths.joined(separator: ", "))" }
                let answer = trust.answer(repository: r.repository, hash: file.hash)
                var trusted = answer == .allowed || r.onceHash == file.hash
                var checking = false
                if !trusted && answer == .none {
                    // Made here or fetched (Verify.provenance)? Judged where
                    // the file actually lives (`r.fileRoot`), off the main thread.
                    if r.checkedHash != file.hash {
                        checking = true
                        if r.checkingHash != file.hash {
                            r.checkingHash = file.hash
                            let hash = file.hash
                            let provenanceRoot = r.fileRoot
                            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                                let p = Verify.provenance(provenanceRoot)
                                DispatchQueue.main.async { [weak self] in
                                    self?.checked(root: key, hash: hash, provenance: p)
                                }
                            }
                        }
                    }
                    trusted = !checking && r.localHash == file.hash
                }
                if trusted {
                    r.settings = Verify.merge(global: global, repo: file.settings, repoTable: file.table)
                } else {
                    status = checking ? .checking : answer == .denied ? .declined : .untrusted
                    r.settings = Verify.Settings()
                }
            } else {
                // No commands of its own (or an explicit empty list): nothing
                // in it runs anything, so it applies without asking.
                r.settings = Verify.merge(global: global, repo: file.settings, repoTable: file.table)
            }
        }
        r.status = status ?? (r.settings.commands.isEmpty ? .off : r.checks.isEmpty ? .idle : .done)
        // Answered (here, or the file changed): no question.
        if r.status != .untrusted && r.status != .declined {
            askQueue.removeAll { $0 == r.root }
            r.promptNote = ""
        }
        return r
    }

    /// Re-reads a root's settings (a changes pane or the Changes panel shows it).
    func refresh(_ root: String) {
        guard !root.isEmpty else { return }
        let before = roots[Verify.cleanPath(root)].map { state(of: $0) }
        let after = state(of: load(root))
        // Views call this on every repository change: say so only when
        // something did.
        if before != after { bump() }
    }

    /// Re-reads every root's settings (config.toml changed).
    func reloadAll() {
        for r in Array(roots.values) { load(r.root) }
        bump()
    }

    func state(for root: String) -> RootState {
        guard !root.isEmpty else { return RootState() }
        let key = Verify.cleanPath(root)
        let r = roots[key] ?? load(key)
        return state(of: r)
    }

    private func state(of r: Root) -> RootState {
        var s = RootState()
        s.root = r.root
        s.status = r.run != nil ? .running : r.status
        s.reason = r.reason
        s.commands = r.fileCommands
        s.file = Verify.repoFilePath(r.fileRoot)
        s.runs = r.settings.commands.map(\.name)
        s.source = (r.fromFile || r.status == .error) ? .file : (s.runs.isEmpty ? .none : .config)
        s.inherited = s.source == .file && Verify.cleanPath(r.fileRoot) != Verify.cleanPath(r.root)
        s.checks = r.checks
        s.running = r.run != nil
        // Files changed since it ran, or while it ran.
        s.stale = r.run == nil && ((r.ranSeq >= 0 && r.ranSeq < r.changeSeq) || r.evidence.inputsChanged)
        s.finishedAt = r.finishedAt
        s.passed = r.checks.filter { $0.state == .passed }.count
        s.failed = r.checks.filter { $0.state.isFailure }.count
        s.repairable = r.checks.filter { Verify.repairable($0) }.count
        s.timeoutSeconds = r.checksTimeout
        s.lockWaitSeconds = r.settings.lockWaitSeconds
        s.evidence = r.evidence
        s.pane = r.pane
        s.note = r.note
        s.remote = r.remote
        s.hash = r.fileHash
        s.asked = askQueue.contains(r.root)
        s.trigger = r.trigger
        s.reused = r.reused
        switch s.source {
        case .file: s.definedIn = s.file
        case .config: s.definedIn = Verify.globalConfigPath
        case .none: s.definedIn = ""
        }
        return s
    }

    /// Opens the file a root's checks are defined in.
    func openDefinition(_ rootIn: String) {
        let s = state(for: rootIn)
        if !s.definedIn.isEmpty { environment.openFile(s.definedIn) }
    }

    /// The question to show now; nil when nothing waits for an answer.
    var prompt: Prompt? {
        for root in askQueue {
            guard let r = roots[root], r.status == .untrusted || r.status == .declined else { continue }
            let name = (r.repository as NSString).lastPathComponent
            return Prompt(
                root: r.root,
                repoName: name.isEmpty ? r.repository : name,
                file: Verify.repoFilePath(r.fileRoot),
                commands: r.fileCommands,
                remote: r.remote,
                hash: r.fileHash,
                declined: r.status == .declined,
                note: r.promptNote,
                answerOnly: r.answerOnly
            )
        }
        return nil
    }

    private func ask(_ r: Root) {
        if !askQueue.contains(r.root) { askQueue.append(r.root) }
    }

    /// The provenance lookup for `hash` ended: record it and do what waited.
    private func checked(root: String, hash: String, provenance p: Verify.Provenance) {
        guard let r = roots[root], r.checkingHash == hash else { return }
        r.checkingHash = ""
        r.checkedHash = hash
        r.localHash = p.fetched ? "" : hash
        r.remote = p.remote
        // Remembered, so pushing it later doesn't make it ask. A failed save
        // only means looking again next session.
        if !p.fetched { try? trust.allow(repository: r.repository, hash: hash) }
        if r.run != nil {  // a run of other content started meanwhile; it reloads later
            bump()
            return
        }
        let now = load(root)
        // If the file changed meanwhile, load() started another lookup: what
        // waits keeps waiting for that one.
        if now.status != .checking {
            let turn = now.pendingTurn
            let turnPane = now.pendingTurnPane
            let runNow = now.pendingRun
            let review = now.pendingReview
            let control = now.pendingControl
            now.pendingTurn = false
            now.pendingTurnPane = nil
            now.pendingRun = false
            now.pendingReview = false
            now.pendingControl = []
            if turn {
                afterTurn(now, pane: turnPane)
            } else if runNow {
                run(root)
            }
            if review && (now.status == .untrusted || now.status == .declined) { ask(now) }
            for c in control { c() }
        }
        bump()
    }

    // MARK: - Turns and runs

    /// What a finished turn does once the root's settings are known.
    private func afterTurn(_ r: Root, pane: UUID?) {
        r.answerOnly = false
        switch r.status {
        case .idle, .done: start(r, pane: pane, trigger: .turn)
        case .untrusted: if r.dismissedHash != r.fileHash { ask(r) }
        case .checking:
            r.pendingTurn = true
            r.pendingTurnPane = pane
        default: break
        }
        if r.run == nil && r.status != .checking { failWaiters(r) }
    }

    /// An agent's turn in `pane` changed files in `root`.
    func turnFinished(pane: UUID, root rootIn: String) {
        guard !rootIn.isEmpty else { return }
        let root = Verify.cleanPath(rootIn)
        held[pane] = nil
        // A run in progress tests code this turn has changed: start over.
        if let existing = roots[root] {
            if existing.run != nil { cancel(existing) }
            // Allow once and Not now last until the next turn.
            existing.onceHash = ""
            existing.dismissedHash = ""
        }
        let r = load(root)
        r.changeSeq += 1
        r.pane = pane
        afterTurn(r, pane: pane)
        bump()
    }

    /// A task worker's turn in `pane` changed files in `root`, and it hasn't
    /// reported yet: its checks wait for that (`startHeld`), so they don't
    /// contend with the builds it's still running.
    func turnHeld(pane: UUID, root rootIn: String) {
        guard !rootIn.isEmpty else { return }
        let root = Verify.cleanPath(rootIn)
        let running = roots[root].flatMap { $0.run == nil ? nil : $0 }
        (running ?? load(root)).changeSeq += 1
        held[pane] = root
        bump()
    }

    /// The worker in `pane` reported and its turn ended: the checks its
    /// earlier turns held, unless a run since covers them.
    func startHeld(pane: UUID) {
        guard let root = held.removeValue(forKey: pane), let r = roots[root],
              (r.run?.seq ?? r.ranSeq) < r.changeSeq else { return }
        turnFinished(pane: pane, root: root)
    }

    private func failWaiters(_ r: Root) {
        let waiters = r.waiters
        r.waiters = []
        let why = r.reason.isEmpty ? "The checks stopped before finishing (status: \(r.status.rawValue))" : r.reason
        for w in waiters { w(.failed(why)) }
    }

    /// Run checks now (the button). False when they can't run (the status says why).
    @discardableResult
    func run(_ rootIn: String) -> Bool {
        guard !rootIn.isEmpty else { return false }
        let root = Verify.cleanPath(rootIn)
        if let existing = roots[root], existing.run != nil { cancel(existing) }
        let r = load(root)
        r.answerOnly = false
        var started = false
        switch r.status {
        // Asked for by the person: it runs, even on files that passed.
        case .idle, .done: started = start(r, pane: r.pane, trigger: .manual, reuse: false)
        case .untrusted: ask(r)  // asked for: the question comes back
        case .checking: r.pendingRun = true
        default: break
        }
        if r.run == nil && r.status != .checking { failWaiters(r) }
        bump()
        return started
    }

    /// The root the dialog answered, still showing `hash`; nil (and the
    /// question updated) when the file changed since.
    private func answering(_ rootIn: String, hash: String) -> Root? {
        guard let r = roots[Verify.cleanPath(rootIn)], r.run == nil else { return nil }
        // Decide only about what the dialog showed: if the file changed
        // since, show the new content instead.
        let now = Verify.readRepoFile(Verify.repoFileRoot(r.root, repository: r.repository))
        if hash.isEmpty || now.hash != hash || r.fileHash != hash {
            load(r.root)
            let note = "The file changed while this was open. This is its new content."
            if r.status == .checking {
                r.pendingReview = true
                r.promptNote = note
            } else if r.status == .untrusted || r.status == .declined {
                ask(r)
                r.promptNote = note
            }
            bump()
            return nil
        }
        askQueue.removeAll { $0 == r.root }
        r.promptNote = ""
        return r
    }

    func allowOnce(_ root: String, hash: String) {
        guard let r = answering(root, hash: hash) else { return }
        if r.answerOnly {  // nothing here to run once
            r.answerOnly = false
            return bump()
        }
        r.onceHash = hash
        r.dismissedHash = ""
        load(r.root)
        // The turn that asked is still waiting for its checks.
        if r.status == .idle || r.status == .done {
            start(r, pane: r.pane, trigger: r.changeSeq > 0 ? .turn : .manual)
        }
        bump()
    }

    func allowAlways(_ root: String, hash: String) {
        guard let r = answering(root, hash: hash) else { return }
        if r.answerOnly {
            r.answerOnly = false
            do {
                try trust.allow(repository: r.repository, hash: hash)
                onTrustAnswered?()
            } catch {
                onTrustSaveFailed?(r.root, "Couldn't save \u{201C}Always allow\u{201D} (\(error)), so the checks still wait.")
            }
            load(r.root)
            return bump()
        }
        do {
            try trust.allow(repository: r.repository, hash: hash)
            onTrustAnswered?()
        } catch {
            // Runs now anyway, as Allow once, and says so where it's seen.
            r.onceHash = hash
            r.note = "Couldn't save \u{201C}Always allow\u{201D} (\(error)), so it applies until the next turn and Cortland will ask again."
            onTrustSaveFailed?(r.root, r.note)
        }
        r.dismissedHash = ""
        load(r.root)
        if r.status == .idle || r.status == .done {
            start(r, pane: r.pane, trigger: r.changeSeq > 0 ? .turn : .manual)
        }
        bump()
    }

    func deny(_ root: String, hash: String) {
        guard let r = answering(root, hash: hash) else { return }
        r.onceHash = ""
        r.answerOnly = false
        do {
            try trust.deny(repository: r.repository, hash: hash)
            onTrustAnswered?()
        } catch {
            r.dismissedHash = hash
            r.note = "Couldn't save \u{201C}Don't run\u{201D} (\(error)): nothing runs, but Cortland will ask again after the next turn."
            onTrustSaveFailed?(r.root, r.note)
        }
        load(r.root)
        failWaiters(r)
        bump()
    }

    /// Not now: nothing runs; asked again when the next turn finishes.
    func dismiss(_ rootIn: String) {
        guard let r = roots[Verify.cleanPath(rootIn)] else { return }
        askQueue.removeAll { $0 == r.root }
        r.promptNote = ""
        if r.status == .untrusted { r.dismissedHash = r.fileHash }
        bump()
    }

    /// Shows the question again (Review… / Change…). `answerOnly`: for
    /// checks that run elsewhere (a headless worker's, in cortlandd), so an
    /// answer is saved and nothing runs here.
    func review(_ rootIn: String, answerOnly: Bool = false) {
        guard !rootIn.isEmpty else { return }
        let root = Verify.cleanPath(rootIn)
        if roots[root]?.run != nil { return }
        let r = load(root)
        if r.status == .untrusted || r.status == .declined {
            ask(r)
        } else if r.status == .checking {
            r.pendingReview = true
        } else if answerOnly {
            onTrustAnswered?()  // it has its answer
        }
        r.answerOnly = answerOnly
        bump()
    }

    /// A headless worker was kept as a tab: what cortlandd knew about its
    /// checks (`checks_released`) is this window's now, and a run that was
    /// due happens here. Nothing changes if this window already knows of a
    /// newer turn's checks there.
    func restorePane(_ pane: UUID, root rootIn: String, due: Bool, held isHeld: Bool, passed: Bool?, rounds: Int) {
        guard paneChecks[pane] == nil, held[pane] == nil else { return }
        if rounds > 0 { autoRounds[pane] = rounds }
        if let passed { paneResults[pane] = PaneChecks(state: passed ? .passed : .failed, failed: passed ? 0 : 1) }
        bump()
        guard due, !rootIn.isEmpty else { return }
        // Held until it reports and the turn it does that in ends.
        if isHeld { turnHeld(pane: pane, root: rootIn) } else { turnFinished(pane: pane, root: rootIn) }
    }

    func clearNote(_ rootIn: String) {
        guard let r = roots[Verify.cleanPath(rootIn)], !r.note.isEmpty else { return }
        r.note = ""
        bump()
    }

    @discardableResult
    private func start(_ r: Root, pane: UUID?, trigger: Trigger, reuse: Bool = true,
                       narrow: Verify.Narrowed? = nil) -> Bool {
        guard !r.settings.commands.isEmpty else { return false }
        let confinement: Verify.Confinement?
        switch environment.confine(r.root, pane ?? r.pane) {
        case .success(let c): confinement = c
        case .failure(let e):
            r.status = .error
            r.reason = e.message
            return false
        }
        let commands = narrow.map { [$0.rule.command] } ?? r.settings.commands
        var env = environment.commandEnvironment()
        env["NO_COLOR"] = "1"
        env["CORTLAND_VERIFY"] = "1"
        if let confinement { env = confinement.environment(env) }
        var evidence = Verify.Evidence.starting(commands, timeoutSeconds: r.settings.timeoutSeconds,
                                                lockWaitSeconds: r.settings.lockWaitSeconds, environment: env)
        evidence.narrow = narrow?.json
        let run = Run(commands: commands, seq: r.changeSeq, reuse: reuse, evidence: evidence, environment: env,
                      narrow: narrow, narrowRules: r.settings.narrow, confinement: confinement)
        r.reason = ""
        r.trigger = trigger
        if let pane { r.pane = pane }
        r.checksTimeout = r.settings.timeoutSeconds
        r.checks = run.commands.map { Verify.CheckResult(name: $0.name, command: $0.command) }
        r.reused = false
        r.run = run
        r.evidence = evidence
        r.status = .running
        let root = r.root
        // The tree and commit first, before any command can read a file: a
        // pass is only ever recorded for files as they were when it began.
        // Never for a sandboxed run (VerifySandbox.swift).
        if confinement != nil {
            DispatchQueue.main.async { [weak self] in self?.began(root, run: run, tree: nil, revision: "") }
            return true
        }
        let fingerprint = environment.fingerprint
        let revision = environment.revision
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tree = fingerprint(root)
            let commit = revision(root)
            DispatchQueue.main.async { [weak self] in self?.began(root, run: run, tree: tree, revision: commit) }
        }
        return true
    }

    /// The run's tree is known: the last pass is its answer if it ran the
    /// same commands on the same tree, commit and environment; otherwise its
    /// commands start.
    private func began(_ root: String, run: Run, tree: String?, revision: String) {
        guard let r = roots[root], r.run === run, !run.cancelled, run.fingerprinting else { return }
        run.fingerprinting = false
        run.evidence.tree = tree ?? ""
        run.evidence.revision = revision
        r.evidence = run.evidence
        let starters = run.startWaiters
        run.startWaiters = []
        if run.reuse, let last = r.lastPass, last.covers(commands: run.commands, tree: tree, evidence: run.evidence) {
            r.checks = last.checks
            r.evidence = last.evidence
            r.evidence.narrow = run.evidence.narrow
            r.reused = true
            r.waiters += starters
            return complete(r)
        }
        run.tree = tree
        r.lastPass = nil
        for s in starters { s(.started(root: root)) }
        let runner = Verify.CheckRunner(
            Verify.CheckRunner.Options(commands: run.commands, directory: root, environment: run.environment,
                                       timeoutSeconds: r.settings.timeoutSeconds,
                                       lockWaitSeconds: r.settings.lockWaitSeconds),
            spawn: run.confinement?.spawner(environment.spawn, later: Self.later, runProxy: EgressLoop.runOnMain) ?? environment.spawn,
            later: Self.later)
        runner.onChange = { [weak self, weak run, weak runner] in
            guard let self, let run, let runner, self.roots[root]?.run === run else { return }
            self.roots[root]?.checks = runner.checks
            self.bump()
        }
        runner.onFinish = { [weak self, weak run] in
            guard let self, let run else { return }
            self.finishRun(root, run: run)
        }
        run.runner = runner
        runner.start()
    }

    /// Every command ran: the tree, the commit and (for a narrowed run) what
    /// the change covers are looked at again, then `complete`.
    private func finishRun(_ root: String, run: Run) {
        guard let r = roots[root], r.run === run, let runner = run.runner else { return }
        r.checks = runner.checks
        let identify = run.tree != nil
        guard identify || run.narrow != nil else { return complete(r) }
        run.closing = true
        let fingerprint = environment.fingerprint
        let revision = environment.revision
        let narrow = run.narrow
        let rules = run.narrowRules
        let fileRoot = r.fileRoot
        let sandboxed = run.confinement != nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tree = identify ? fingerprint(root) : nil
            let commit = identify ? revision(root) : ""
            let again = narrow.map {
                Verify.narrowFor(root, base: $0.base, rules: rules, fileRoot: fileRoot, sandboxed: sandboxed)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let r = self.roots[root], r.run === run, !run.cancelled else { return }
                if identify { run.evidence.ended(tree: tree ?? "", revision: commit) }
                // Its one check says nothing about a change it no longer covers.
                if let narrow, let again, !again.ok || again.head != narrow.head || again.rule != narrow.rule {
                    run.evidence.inputsChanged = true
                }
                self.complete(r)
            }
        }
    }

    /// Kills every run's process group (the window is closing).
    func stopAll() {
        for r in roots.values where r.run != nil { cancel(r) }
        for b in Array(baselines.values) { b.stop("the window is closing") }
        baselines = [:]
    }

    private func cancel(_ r: Root) {
        guard let run = r.run else { return }
        run.stop()
        r.run = nil
        startAfterNarrow(r)
        // A stopped run proves nothing about these files.
        if !run.fingerprinting { r.lastPass = nil }
        if let runner = run.runner { r.checks = runner.checks }
        for i in r.checks.indices where !r.checks[i].state.isSettled {
            r.checks[i].state = .cancelled
            r.checks[i].waiting = false
        }
        r.status = r.checks.isEmpty ? .idle : .done
        let starters = run.startWaiters
        run.startWaiters = []
        for s in starters { s(.started(root: r.root)) }
    }

    private static let staleNote = "The files changed while the checks ran, so their results are stale and don't count as a pass. Run them again."

    private func complete(_ r: Root) {
        let run = r.run
        let seq = run?.seq ?? r.changeSeq
        if !r.reused, let run { r.evidence = run.evidence }
        let failed = r.checks.filter { $0.state.isFailure }.count
        // A pass is kept for the next run on the same files; a failure keeps
        // nothing, and nor does a run whose files changed under it.
        if !r.reused, let run, failed == 0 {
            r.lastPass = Verify.PassedRun(tree: run.tree, commands: run.commands, checks: r.checks, evidence: r.evidence)
        }
        r.run = nil
        startAfterNarrow(r)
        r.ranSeq = seq
        r.finishedAt = Date()
        r.status = .done
        let changedUnder = r.evidence.inputsChanged
        // A pass on files that changed under it is a pass for neither version.
        if let pane = r.pane, failed > 0 || !changedUnder {
            paneResults[pane] = PaneChecks(state: failed > 0 ? .failed : .passed, failed: failed)
        }
        if failed == 0 {
            if changedUnder {
                r.note = Self.staleNote
            } else {
                if let pane = r.pane { autoRounds[pane] = nil }
                r.note = ""
            }
        } else if r.trigger == .turn, let pane = r.pane, r.settings.autoSend {
            let rounds = autoRounds[pane] ?? 0
            if changedUnder {
                // They're about neither version: nothing to fix, and no round used up.
                r.note = "The files changed while the checks ran, so their results are stale; nothing was sent to the agent. Run them again."
            } else if !r.checks.contains(where: { Verify.repairable($0) }) {
                // Nothing in the code to fix.
            } else if Verify.shouldAutoSend(r.settings, roundsSoFar: rounds) {
                autoRounds[pane] = rounds + 1
                deliver(r, automatic: true)
            } else {
                let n = r.settings.maxAutoRounds
                r.note = "Checks failed again after \(n) automatic round\(n == 1 ? "" : "s"); send them yourself when you're ready."
            }
        }
        let snapshot = state(of: r)
        let waiters = r.waiters
        r.waiters = []
        for w in waiters { w(.finished(snapshot)) }
        bump()
    }

    /// What waited for a narrowed run to end starts, later on the main thread.
    private func startAfterNarrow(_ r: Root) {
        let next = r.afterNarrow
        r.afterNarrow = []
        for n in next {
            nonisolated(unsafe) let run = n
            DispatchQueue.main.async { run() }
        }
    }

    @discardableResult
    private func deliver(_ r: Root, automatic: Bool) -> UUID? {
        let text = Verify.failurePrompt(r.checks, timeoutSeconds: r.checksTimeout)
        if text.isEmpty { return nil }
        // The agent whose turn it was, else any agent in this checkout.
        let panes = environment.panes()
        var targets = panes.filter { $0.id == r.pane && $0.runsAgent }
        targets += panes.filter { pane in
            guard pane.id != r.pane, pane.runsAgent, Self.isInside(pane.directory, root: r.root) else { return false }
            if let wt = pane.worktree, !wt.isEmpty, !Self.isInside(r.root, root: wt) { return false }
            return true
        }
        for p in targets where environment.sendToAgent(p.id, text) {
            let who = p.label.isEmpty ? "the agent" : p.label
            if automatic {
                let round = r.pane.flatMap { autoRounds[$0] } ?? 0
                r.note = "Sent the failures to \(who) automatically (round \(round) of \(r.settings.maxAutoRounds))."
            } else {
                r.note = "Sent the failures to \(who)."
            }
            return p.id
        }
        if automatic {
            r.note = "Checks failed, and no agent is running here to send them to."
        } else {
            environment.copyToClipboard(text)
            r.note = "No agent is running in this repository, so the failures were copied to the clipboard."
        }
        return nil
    }

    static func isInside(_ directory: String, root: String) -> Bool {
        let d = Verify.cleanPath(directory)
        return !d.isEmpty && (d == root || d.hasPrefix(root + "/"))
    }

    /// Send failures to agent.
    func sendFailures(_ rootIn: String) {
        guard let r = roots[Verify.cleanPath(rootIn)], r.run == nil else { return }
        deliver(r, automatic: false)
        bump()
    }

    // MARK: - cortland-ctl verify

    /// Runs the checks for a pane's root (`root` nil: the pane isn't in a git
    /// repository). A run in progress is joined. When the last run passed
    /// and neither the working tree nor the commands changed since it began,
    /// its result is the answer and nothing runs (`began`). `done` gets
    /// `.started` without `wait` once the commands start, or `.finished` when
    /// the run ends or a pass is reused.
    func runForPane(_ paneID: UUID, root rootIn: String?, wait: Bool, done: @escaping (ControlReply) -> Void) {
        guard let rootIn, !rootIn.isEmpty else { return done(.failed("That pane isn't in a git repository")) }
        let root = Verify.cleanPath(rootIn)
        if let existing = roots[root], let run = existing.run, run.narrow != nil {
            // That run is one check, not these: they start when it ends.
            var done = done
            if !wait {
                done(.started(root: root))
                done = { _ in }
            }
            existing.afterNarrow.append { [weak self] in self?.runForPane(paneID, root: root, wait: wait, done: done) }
            return
        }
        if roots[root]?.run == nil {
            let r = load(root)
            switch r.status {
            case .checking:
                // Answered once the lookup ends, as if asked then.
                r.pendingControl.append { [weak self] in
                    self?.runForPane(paneID, root: root, wait: wait, done: done)
                }
                return
            case .untrusted:
                ask(r)
                bump()
                return done(.failed("This repository's .cortland/verify.toml came from its remote and hasn't been allowed: answer the question in Cortland's window (Allow once or Always allow) first"))
            case .declined:
                return done(.failed("Checks are off for this repository (Don't run was chosen for its .cortland/verify.toml): change that from the changes pane"))
            case .error:
                return done(.failed(r.reason))
            case .off:
                return done(.failed("No checks for this repository: set [verify] commands in config.toml or the repository's .cortland/verify.toml"))
            default:
                guard start(r, pane: paneID, trigger: .control) else {
                    bump()
                    return done(.failed(r.status == .error ? r.reason : "The checks couldn't start"))
                }
                bump()
            }
        }
        guard let r = roots[root], let run = r.run else { return done(.failed("The checks couldn't start")) }
        if wait { return r.waiters.append(done) }
        if run.fingerprinting { return run.startWaiters.append(done) }
        done(.started(root: root))
    }

    /// The pane's checks as a queue item's, narrowed (`Verify.narrowFor`
    /// against `base`, its pinned commit): the one `narrow` check runs instead
    /// of the commands, and `done` gets what runForPane gives with `wait`.
    /// Nothing runs, and `done` gets `.failed`, whenever the change isn't
    /// shown to be covered now; the caller then asks for the full checks.
    /// It's looked at again when the check ends: no longer covered, or on
    /// another commit, the result is stale (`Evidence.inputsChanged`). Full
    /// checks asked for meanwhile (runForPane) run after it, not joined to it.
    func runNarrow(_ paneID: UUID, root rootIn: String?, base: String, done: @escaping (ControlReply) -> Void) {
        guard let rootIn, !rootIn.isEmpty else { return done(.failed("That pane isn't in a git repository")) }
        let root = Verify.cleanPath(rootIn)
        let again = { [weak self] in self?.runNarrow(paneID, root: root, base: base, done: done) ?? () }
        if let existing = roots[root], let run = existing.run {
            if run.narrow == nil { return done(.failed("its full checks are running")) }
            existing.afterNarrow.append(again)
            return
        }
        let r = load(root)
        if r.status == .checking {
            r.pendingControl.append(again)
            return
        }
        guard r.status == .idle || r.status == .done else {
            return done(.failed("its checks can't run (status: \(r.status.rawValue))"))
        }
        let rules = r.settings.narrow
        let fileRoot = r.fileRoot
        let sandboxed = Verify.Confinement.applies(environment.confine(root, paneID))
        // Called back on the main thread only.
        nonisolated(unsafe) let done = done
        nonisolated(unsafe) let retry = again
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let got = Verify.narrowFor(root, base: base, rules: rules, fileRoot: fileRoot, sandboxed: sandboxed)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard got.ok else { return done(.failed(got.why)) }
                if self.roots[root]?.run != nil { return retry() }  // started meanwhile
                let r = self.load(root)
                guard (r.status == .idle || r.status == .done), r.settings.narrow == rules else {
                    return done(.failed("its verify.toml changed"))
                }
                guard self.start(r, pane: paneID, trigger: .control, narrow: got) else {
                    self.bump()
                    return done(.failed(r.status == .error ? r.reason : "The checks couldn't start"))
                }
                r.waiters.append(done)
                self.bump()
            }
        }
    }

    /// A queue item's checks, run once more on its pinned base commit, to
    /// tell a new failure from one the base has too (`BaseComparison`).
    /// `dir` is a disposable detached worktree of that commit, which the
    /// caller made and removes. What runs is what `root` (the item's
    /// checkout) runs: config.toml's [verify], and its verify.toml only when
    /// that may run (untrusted, declined or still being looked up: nothing
    /// runs and `done` gets why), its first `through` commands in order,
    /// with the checks' environment, timeout and lock budget. Nothing is
    /// replayed, reused, kept or sent to anyone. `narrow`: the item's failure
    /// was that `narrow` rule's check, so it's what runs there too. A newer
    /// call for the same `dir` replaces this one, which gets an error.
    /// `pane`: whose checks these repeat, in its sandbox if it has one.
    func runBaseline(root rootIn: String, dir dirIn: String, through: Int, narrow: String = "", pane: UUID? = nil,
                     done: @escaping (Verify.BaselineOutcome) -> Void) {
        let dir = Verify.cleanPath(dirIn)
        let fail = { (why: String) in DispatchQueue.main.async { done(.failed(why)) } }
        stopBaseline(dir, why: "a newer run of the base's checks replaced it")
        guard !rootIn.isEmpty else { return fail("the worker's pane isn't in a git repository") }
        var isDirectory: ObjCBool = false
        let dotGit = (dir as NSString).appendingPathComponent(".git")
        guard !dir.isEmpty, FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory), isDirectory.boolValue,
              FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return fail("the base's checkout \(dir) isn't a worktree")
        }
        let r = load(rootIn)
        switch r.status {
        case .checking: return fail("whether its .cortland/verify.toml may run is still being looked up")
        case .untrusted: return fail("its .cortland/verify.toml came from the repository's remote and hasn't been allowed")
        case .declined: return fail("its .cortland/verify.toml is declined (Don't run)")
        case .error: return fail(r.reason)
        default: break
        }
        var commands = r.settings.commands
        if !narrow.isEmpty { commands = r.settings.narrow.first { $0.check == narrow }.map { [$0.command] } ?? [] }
        guard !commands.isEmpty else { return fail("there are no checks to run") }
        var env = environment.commandEnvironment()
        env["NO_COLOR"] = "1"
        env["CORTLAND_VERIFY"] = "1"
        var confinement: Verify.Confinement?
        if let pane {
            switch environment.confine(r.root, pane) {
            case .success(let c): confinement = c?.opening(dir)
            case .failure(let e): return fail(e.message)
            }
        }
        if let confinement {
            env = confinement.environment(env)
            do { try SandboxedCheckouts.remember(dir, rules: confinement.rules) } catch { return fail("\(error)") }
        }
        let run = Verify.BaselineRun(
            directory: dir, commands: commands, through: through, timeoutSeconds: r.settings.timeoutSeconds,
            lockWaitSeconds: r.settings.lockWaitSeconds, environment: env, sandboxed: confinement != nil,
            spawn: confinement?.spawner(environment.spawn, later: Self.later, runProxy: EgressLoop.runOnMain) ?? environment.spawn,
            git: Self.backgroundGit(dir), later: Self.later)
        baselines[dir] = run
        run.start { [weak self, weak run] outcome in
            if let self, let run, self.baselines[dir] === run { self.baselines[dir] = nil }
            done(outcome)
        }
    }

    /// Stops the base run in `dir`: its `done` gets `why`. False when none ran.
    @discardableResult
    func stopBaseline(_ dirIn: String, why: String) -> Bool {
        let dir = Verify.cleanPath(dirIn)
        guard let run = baselines.removeValue(forKey: dir) else { return false }
        run.stop(why)
        return true
    }

    func runningBaseline(_ dir: String) -> Bool { baselines[Verify.cleanPath(dir)] != nil }

    /// git in `dir`, off the main thread, answered on it.
    private static func backgroundGit(_ dir: String) -> Verify.GitEnvStep {
        { args, env, reply in
            // Called back on the main thread only.
            nonisolated(unsafe) let next = reply
            DispatchQueue.global(qos: .userInitiated).async {
                var out: ProcessResult?
                Verify.syncGit(dir)(args, env) { out = $0 }
                let result = out
                DispatchQueue.main.async { next(result) }
            }
        }
    }
}
