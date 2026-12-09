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
        /// nil when git can't tell. Called off the main thread.
        var fingerprint: @Sendable (String) -> String? = { Verify.treeFingerprint($0) }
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
        var index = -1
        var timedOut = false
        var process: VerifyProcess?
        var timer: Timer?
        var startedAt = Date()
        var cancelled = false
        /// The working tree is being fingerprinted: no command has started.
        var fingerprinting = true
        /// The working tree as the run began; nil when git couldn't tell.
        var tree: String?
        /// cortland-ctl verify without --wait, answered once it's known
        /// whether this run's commands start or a passing run is reused.
        var startWaiters: [(ControlReply) -> Void] = []
        /// A passing run on the same tree may answer for it.
        let reuse: Bool

        init(commands: [Verify.Command], seq: Int, reuse: Bool) {
            self.commands = commands
            self.seq = seq
            self.reuse = reuse
        }

        func stop() {
            cancelled = true
            timer?.invalidate()
            timer = nil
            process?.kill()
            process = nil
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
    private(set) var revision = 0
    /// Spawns run here, so the login shell's PATH lookup never blocks the
    /// main thread.
    private let spawnQueue = DispatchQueue(label: "com.cortland.verify.spawn")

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
            } else if file.settings.hasCommands && !file.settings.commands.isEmpty {
                r.fromFile = true
                r.fileCommands = file.settings.commands.map(\.command)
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
        s.stale = r.run == nil && r.ranSeq >= 0 && r.ranSeq < r.changeSeq
        s.finishedAt = r.finishedAt
        s.passed = r.checks.filter { $0.state == .passed }.count
        s.failed = r.checks.filter { $0.state.isFailure }.count
        s.timeoutSeconds = r.checksTimeout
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
    private func start(_ r: Root, pane: UUID?, trigger: Trigger, reuse: Bool = true) -> Bool {
        guard !r.settings.commands.isEmpty else { return false }
        let run = Run(commands: r.settings.commands, seq: r.changeSeq, reuse: reuse)
        r.reason = ""
        r.trigger = trigger
        if let pane { r.pane = pane }
        r.checksTimeout = r.settings.timeoutSeconds
        r.checks = run.commands.map { Verify.CheckResult(name: $0.name, command: $0.command) }
        r.reused = false
        r.run = run
        r.status = .running
        let root = r.root
        // The tree first, before any command can read a file: a pass is
        // only ever recorded for files as they were when it began.
        let fingerprint = environment.fingerprint
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tree = fingerprint(root)
            DispatchQueue.main.async { [weak self] in self?.began(root, run: run, tree: tree) }
        }
        return true
    }

    /// The run's tree is known: the last pass is its answer if it ran the
    /// same commands on the same tree; otherwise its commands start.
    private func began(_ root: String, run: Run, tree: String?) {
        guard let r = roots[root], r.run === run, !run.cancelled, run.fingerprinting else { return }
        run.fingerprinting = false
        let starters = run.startWaiters
        run.startWaiters = []
        if run.reuse, let last = r.lastPass, last.covers(commands: run.commands, tree: tree) {
            r.checks = last.checks
            r.reused = true
            r.waiters += starters
            return complete(r)
        }
        run.tree = tree
        r.lastPass = nil
        for s in starters { s(.started(root: root)) }
        startNext(root)
    }

    /// Kills every run's process group (the window is closing).
    func stopAll() {
        for r in roots.values where r.run != nil { cancel(r) }
    }

    private func cancel(_ r: Root) {
        guard let run = r.run else { return }
        run.stop()
        r.run = nil
        // A stopped run proves nothing about these files.
        if !run.fingerprinting { r.lastPass = nil }
        for i in r.checks.indices where !r.checks[i].state.isSettled {
            r.checks[i].state = .cancelled
        }
        r.status = r.checks.isEmpty ? .idle : .done
        let starters = run.startWaiters
        run.startWaiters = []
        for s in starters { s(.started(root: r.root)) }
    }

    private func startNext(_ root: String) {
        guard let r = roots[root], let run = r.run, run.process == nil, !run.cancelled, !run.fingerprinting else { return }
        let index = run.index + 1
        if index >= run.commands.count {
            complete(r)
            return
        }
        run.index = index
        run.timedOut = false
        r.checks[index].state = .running
        run.startedAt = Date()
        let command = run.commands[index].command
        let timeout = TimeInterval(r.settings.timeoutSeconds)
        spawnQueue.async { [weak self] in
            var env = ProcessInfo.processInfo.environment
            // A Finder-launched app has a bare PATH; the checks get the shell's.
            env["PATH"] = DocumentFormatter.shellSearchPath
            env["NO_COLOR"] = "1"
            env["CORTLAND_VERIFY"] = "1"
            let outcome = Result { try VerifyProcess(command: command, directory: root, environment: env) }
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    if case .success(let p) = outcome { p.kill() }
                    return
                }
                self.spawned(root: root, run: run, index: index, outcome: outcome, timeout: timeout)
            }
        }
        bump()
    }

    private func spawned(root: String, run: Run, index: Int, outcome: Result<VerifyProcess, Error>, timeout: TimeInterval) {
        let current = roots[root]?.run === run && !run.cancelled
        switch outcome {
        case .failure(let error):
            guard current else { return }
            finishCommand(root: root, run: run, index: index, state: .failed, exitCode: -1,
                          output: Data("Couldn't start: \(error)".utf8))
        case .success(let process):
            guard current else {
                process.kill()
                process.start { _, _ in }
                return
            }
            run.process = process
            run.timer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak run] _ in
                MainActor.assumeIsolated {
                    guard let run, run.process === process else { return }
                    run.timedOut = true
                    process.kill()
                }
            }
            process.start { [weak self] exitCode, output in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.roots[root]?.run === run, run.process === process else { return }
                    let state: Verify.State = run.timedOut ? .timedOut : exitCode == 0 ? .passed : .failed
                    self.finishCommand(root: root, run: run, index: index, state: state,
                                       exitCode: run.timedOut ? -1 : exitCode, output: output)
                }
            }
        }
    }

    private func finishCommand(root: String, run: Run, index: Int, state: Verify.State, exitCode: Int, output: Data) {
        guard let r = roots[root], r.run === run else { return }
        run.timer?.invalidate()
        run.timer = nil
        run.process = nil
        r.checks[index].state = state
        r.checks[index].exitCode = exitCode
        r.checks[index].durationMs = Int(Date().timeIntervalSince(run.startedAt) * 1000)
        r.checks[index].outputTail = Verify.tidyOutput(output)
        bump()
        DispatchQueue.main.async { [weak self] in self?.startNext(root) }
    }

    private func complete(_ r: Root) {
        let seq = r.run?.seq ?? r.changeSeq
        if !r.reused, let run = r.run {
            r.lastPass = Verify.PassedRun(tree: run.tree, commands: run.commands, checks: r.checks)
        }
        r.run = nil
        r.ranSeq = seq
        r.finishedAt = Date()
        r.status = .done
        let failed = r.checks.filter { $0.state.isFailure }.count
        if let pane = r.pane {
            paneResults[pane] = PaneChecks(state: failed > 0 ? .failed : .passed, failed: failed)
        }
        if failed == 0 {
            if let pane = r.pane { autoRounds[pane] = nil }
            r.note = ""
        } else if r.trigger == .turn, let pane = r.pane, r.settings.autoSend {
            let rounds = autoRounds[pane] ?? 0
            if Verify.shouldAutoSend(r.settings, roundsSoFar: rounds) {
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
                    return done(.failed("The checks couldn't start"))
                }
                bump()
            }
        }
        guard let r = roots[root], let run = r.run else { return done(.failed("The checks couldn't start")) }
        if wait { return r.waiters.append(done) }
        if run.fingerprinting { return run.startWaiters.append(done) }
        done(.started(root: root))
    }
}
