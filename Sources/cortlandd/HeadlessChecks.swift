import CortlandCore
import CortlandDaemonProtocol
import Foundation

/// The project's checks for sessions no window has as a pane: what the
/// window's `VerifyModel` does for its panes, here for the workers cortlandd
/// runs (docs/cortlandd.md, "Checks for Headless Workers"). The same
/// verify.toml rules and trust file as the window's (`Verify`), but nothing
/// here can ask: a fetched verify.toml without a saved "Always allow" waits
/// (`approval`) until a window saves an answer and says so (`recheckAnswers`).
///
/// A run is per checkout (`root`). `due` lists the workers whose reported
/// turns it is for: they all get its result, and a failure goes back to one
/// of them (the one whose turn started it, else another), as mail, at most
/// `max_auto_rounds` times in a row, when `headless_auto_send` is on.
///
/// Single-threaded: everything, the callbacks included, runs on cortlandd's
/// event loop. Processes and git go through `Environment`, so tests drive it
/// without one.
final class HeadlessChecks {
    struct Environment {
        /// config.toml's [verify] table.
        var globalTable: () -> VerifyConfig? = { nil }
        /// The trust file; empty for ~/.config/cortland/verify-trust.json.
        var trustPath = ""
        /// `git -C root <args>`, calling back on the loop; nil when it couldn't run.
        var git: (_ root: String, _ args: [String], _ next: @escaping (ProcessResult?) -> Void) -> Void = { _, _, next in
            next(nil)
        }
        /// `git -C root <args>` with `env` added, calling back on the loop.
        var gitEnv: (_ root: String, _ args: [String], _ env: [String: String],
                     _ next: @escaping (ProcessResult?) -> Void) -> Void = { _, _, _, next in next(nil) }
        /// Starts one check command (`sh -c`, in its own process group, with
        /// CORTLAND_LOCK_FD); its callbacks come on the loop, and the cancel
        /// it returns kills its group.
        /// The sandbox a root's commands run in: `pane`'s, or that of another
        /// sandboxed pane at work there. nil: none. Fails when they can't.
        var confine: (_ root: String, _ pane: String) -> Result<Verify.Confinement?, QueueError> = { _, _ in .success(nil) }
        var spawn: Verify.Spawner = { _, _, done in
            done(Verify.Ended(state: .failed, exitCode: -1, output: Data(), durationMs: 0))
            return {}
        }
        /// Runs the proxy of a check limited to listed hosts.
        var runProxy: Verify.ProxyRunner = { _ in {} }
        /// What the commands run with (NO_COLOR and CORTLAND_VERIFY are added).
        var commandEnvironment: () -> [String: String] = { [:] }
        /// Hands text to the agent in a pane; false when it can't take it.
        var sendToAgent: (_ pane: String, _ text: String) -> Bool = { _, _ in false }
        /// The pane's checks wait: it's a task's worker that hasn't reported.
        var holds: (_ pane: String) -> Bool = { _ in false }
        /// Runs `work` on the loop after what's running now.
        var later: (@escaping () -> Void) -> Void = { $0() }
        /// The working tree of a root as a tree id (`Verify.treeFingerprint`),
        /// calling back on the loop; nil when git can't tell.
        var fingerprint: (_ root: String, _ done: @escaping (String?) -> Void) -> Void = { _, done in done(nil) }
    }

    enum Status: String { case off, checking, untrusted, declined, error, idle, done }
    enum Trigger: String { case turn, control }

    /// What cortland-ctl verify gets, as the window's `VerifyModel.ControlReply`.
    enum Reply {
        case started(root: String)
        /// `reused`: nothing ran; these are the results of the last run,
        /// which passed on the same files with the same commands.
        case finished(root: String, status: String, checks: [Verify.CheckResult], reused: Bool, evidence: Verify.Evidence)
        case failed(String)
    }

    /// A pane's checks, for its inbox row: `{state, tries, root, trigger,
    /// reason}`. state: running, passed, fixing (failed and sent back),
    /// failed (nothing more is sent), approval (a fetched verify.toml waits for
    /// "Always allow"), error (they can't run: `reason`). `tries` counts the
    /// runs after turns, up to the one shown, since they last passed.
    struct PaneStatus: Equatable {
        var state: String
        var root: String
        var tries: Int
        var trigger: String
        var reason = ""
    }

    private final class Run {
        let commands: [Verify.Command]
        let seq: Int
        let created = Date()
        var cancelled = false
        /// The working tree is being fingerprinted: no command has started.
        var fingerprinting = true
        /// The working tree as the run began; nil when git couldn't tell.
        var tree: String?
        var evidence: Verify.Evidence
        let env: [String: String]
        var runner: Verify.CheckRunner?
        /// cortland-ctl verify without --wait, answered once it's known
        /// whether this run's commands start or a passing run is reused.
        var startWaiters: [(Reply) -> Void] = []
        /// Only its `narrow` check runs, decided against this base.
        let narrow: Verify.Narrowed?
        let narrowRules: [Verify.NarrowRule]
        /// The sandbox its commands run in; nil: none.
        let confinement: Verify.Confinement?

        init(commands: [Verify.Command], seq: Int, evidence: Verify.Evidence, env: [String: String],
             narrow: Verify.Narrowed?, narrowRules: [Verify.NarrowRule], confinement: Verify.Confinement?) {
            self.commands = commands
            self.seq = seq
            self.evidence = evidence
            self.env = env
            self.narrow = narrow
            self.narrowRules = narrowRules
            self.confinement = confinement
        }
    }

    private final class Root {
        let root: String
        let repository: String
        var fileRoot: String
        var settings = Verify.Settings()
        var status: Status = .off
        var reason = ""
        var fileHash = ""
        var localHash = ""
        var checkedHash = ""
        var checkingHash = ""
        // What waits for the provenance lookup.
        var pendingTurn = false
        var pendingControl: [() -> Void] = []
        var checks: [Verify.CheckResult] = []
        var checksTimeout = Verify.defaultTimeoutSeconds
        /// Whose turn started it (or asked for it).
        var pane: String?
        /// Workers whose reported turns the run, or what keeps it from
        /// starting, is for. Those in one checkout share it, `pane` among them.
        var due: [String] = []
        var trigger: Trigger = .control
        var changeSeq = 0
        var ranSeq = -1
        var run: Run?
        var waiters: [(Reply) -> Void] = []
        /// The last run, when all its checks passed (`Verify.PassedRun`).
        var lastPass: Verify.PassedRun?
        /// The checks shown are the last pass's, reused: nothing ran.
        var reused = false
        /// What the shown checks are for.
        var evidence = Verify.Evidence()
        /// Asked for while a narrowed run was going: started when it ends.
        var afterNarrow: [() -> Void] = []
        var note = ""

        init(root: String) {
            self.root = root
            repository = Verify.mainRepository(root)
            fileRoot = root
        }
    }

    private struct PaneResult {
        var passed: Bool
        /// Failed, and the agent was told.
        var sent = false
        var tries = 1
        var root: String
        var trigger: String
        /// `tries` before this result (passing resets it).
        var triesBefore = 0
    }

    var environment = Environment()
    /// Something a pane's status depends on changed.
    var onChange: (() -> Void)?

    private var roots: [String: Root] = [:]
    /// Panes whose checks wait for their report, and the root.
    private var held: [String: String] = [:]
    private var autoRounds: [String: Int] = [:]
    /// Runs after turns since the pane's checks last passed.
    private var tries: [String: Int] = [:]
    private var results: [String: PaneResult] = [:]
    /// Runs of a base's checks, by their disposable worktree (`runBaseline`).
    private var baselines: [String: Verify.BaselineRun] = [:]

    private var trust: Verify.TrustStore { Verify.TrustStore(path: environment.trustPath) }

    private func changed() { onChange?() }

    private func holding(_ pane: String) -> Bool { environment.holds(pane) }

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
        r.fileHash = ""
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
                let answer = trust.answer(repository: r.repository, hash: file.hash)
                var trusted = answer == .allowed
                var checking = false
                if !trusted && answer == .none {
                    // Made here or fetched? Judged where the file lives, a git
                    // command at a time.
                    if r.checkedHash != file.hash {
                        checking = true
                        if r.checkingHash != file.hash {
                            r.checkingHash = file.hash
                            let hash = file.hash
                            let fileRoot = r.fileRoot
                            Verify.provenance(fileRoot, git: { [weak self] args, next in
                                guard let self else { return next(nil) }
                                self.environment.git(fileRoot, args, next)
                            }, done: { [weak self] p in
                                self?.checked(root: key, hash: hash, provenance: p)
                            })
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
                // No commands of its own: nothing in it runs anything.
                r.settings = Verify.merge(global: global, repo: file.settings, repoTable: file.table)
            }
        }
        // Workers are told by headless_auto_send; auto_send is for panes.
        r.settings.autoSend = r.settings.headlessAutoSend
        r.status = status ?? (r.settings.commands.isEmpty ? .off : r.checks.isEmpty ? .idle : .done)
        return r
    }

    /// The provenance lookup for `hash` ended: record it and do what waited.
    private func checked(root: String, hash: String, provenance p: Verify.Provenance) {
        // Called back from inside load() when git answers at once: finish that first.
        environment.later { [weak self] in
            guard let self, let r = self.roots[root], r.checkingHash == hash else { return }
            r.checkingHash = ""
            r.checkedHash = hash
            r.localHash = p.fetched ? "" : hash
            // Remembered, as the window does, so pushing it later doesn't make it ask.
            if !p.fetched { try? self.trust.allow(repository: r.repository, hash: hash) }
            if r.run != nil { return self.changed() }
            let now = self.load(root)
            if now.status != .checking {
                let turn = now.pendingTurn
                let control = now.pendingControl
                now.pendingTurn = false
                now.pendingControl = []
                if turn { self.afterTurn(now) }
                for c in control { c() }
            }
            self.changed()
        }
    }

    /// config.toml changed.
    func reloadAll() {
        for r in Array(roots.values) { load(r.root) }
        changed()
    }

    // MARK: - Turns

    /// What a finished turn does once the root's settings are known.
    private func afterTurn(_ r: Root) {
        switch r.status {
        case .idle, .done: start(r, pane: r.pane, trigger: .turn)
        case .checking: r.pendingTurn = true
        default: break
        }
        if r.run == nil && r.status != .checking { failWaiters(r) }
        // Nothing will run, so nothing is due.
        if r.status == .off || r.status == .declined { r.due = [] }
    }

    /// An agent's turn in `pane`, which ended at `endedAt`, changed files in
    /// `root`. A task's worker that hasn't reported is held until it has
    /// (`releaseHeld`). A run that started after the turn ended has its work
    /// in it already: that run is its run too.
    func turnFinished(pane: String, root rootIn: String, endedAt: Date = Date()) {
        guard !rootIn.isEmpty else { return }
        let root = Verify.cleanPath(rootIn)
        let covering = roots[root]?.run.map { $0.created > endedAt } ?? false
        if holding(pane) {
            held[pane] = root
            if !covering { load(root).changeSeq += 1 }
            changed()
            return
        }
        if covering, let r = roots[root] {
            held[pane] = nil
            if !r.due.contains(pane) { r.due.append(pane) }
            return changed()
        }
        checkTurn(pane: pane, root: root, changed: true)
    }

    private func checkTurn(pane: String, root: String, changed turnChanged: Bool) {
        held[pane] = nil
        // A run in progress tests code this turn has changed: start over.
        if let existing = roots[root], existing.run != nil { cancel(existing) }
        let r = load(root)
        if turnChanged { r.changeSeq += 1 }
        r.pane = pane
        r.due.removeAll { $0 == pane }
        r.due.append(pane)
        afterTurn(r)
        changed()
    }

    /// The worker in `pane` reported and its turn ended: the checks its
    /// earlier turns held, unless a run since covers them (then that run's
    /// result is its result too).
    func releaseHeld(pane: String) {
        // Told about failures, it ended a turn without changing anything:
        // that's where they stand.
        if var result = results[pane], result.sent, held[pane] == nil {
            if !(roots[result.root]?.due.contains(pane) ?? false) {
                result.sent = false
                results[pane] = result
                changed()
            }
        }
        guard let root = held[pane], !holding(pane) else { return }
        held[pane] = nil
        guard let r = roots[root] else { return }
        if (r.run?.seq ?? r.ranSeq) < r.changeSeq { return checkTurn(pane: pane, root: root, changed: false) }
        // A run covers the change already: another worker's, or one that was
        // asked for, which becomes this turn's.
        if r.run != nil {
            if r.due.isEmpty {
                r.pane = pane
                r.trigger = .turn
            }
            if !r.due.contains(pane) { r.due.append(pane) }
            return changed()
        }
        var failed = false
        for c in r.checks {
            // Cancelled since: those aren't the results of that run.
            if c.state != .passed && !c.state.isFailure { return checkTurn(pane: pane, root: root, changed: false) }
            if c.state != .passed { failed = true }
        }
        // Its failures went to whoever's turn started it, unless they're gone.
        let send = r.trigger != .turn || r.pane == nil
        if send {
            // It was recorded as asked for: the count goes on from before it.
            if let was = results[pane], was.root == root, was.trigger != Trigger.turn.rawValue, was.triesBefore > 0 {
                tries[pane] = was.triesBefore
            }
            r.pane = pane
            r.trigger = .turn
        }
        settle(r, panes: [pane], failed: failed, send: send)
        changed()
    }

    // MARK: - Runs

    @discardableResult
    private func start(_ r: Root, pane: String?, trigger: Trigger, narrow: Verify.Narrowed? = nil) -> Bool {
        guard !r.settings.commands.isEmpty else { return false }
        let confinement: Verify.Confinement?
        switch environment.confine(r.root, pane ?? r.pane ?? "") {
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
        let run = Run(commands: commands, seq: r.changeSeq, evidence: evidence, env: env, narrow: narrow,
                      narrowRules: r.settings.narrow, confinement: confinement)
        r.reason = ""
        r.trigger = trigger
        if let pane { r.pane = pane }
        r.checksTimeout = r.settings.timeoutSeconds
        r.checks = run.commands.map { Verify.CheckResult(name: $0.name, command: $0.command) }
        r.reused = false
        r.run = run
        r.evidence = evidence
        let root = r.root
        // The tree and commit first, before any command can read a file: a
        // pass is only ever recorded for files as they were when it began.
        environment.later { [weak self, weak run] in
            guard let self, let run, !run.cancelled else { return }
            if run.confinement != nil { return self.began(root, run: run, tree: nil, revision: "") }
            self.identify(root) { [weak self, weak run] tree, revision in
                guard let self, let run else { return }
                self.environment.later { [weak self] in self?.began(root, run: run, tree: tree, revision: revision) }
            }
        }
        return true
    }

    /// The working tree (`fingerprint`) and the commit checked out in `root`.
    /// Never for a sandboxed run (VerifySandbox.swift).
    private func identify(_ root: String, _ done: @escaping (String?, String) -> Void) {
        environment.fingerprint(root) { [weak self] tree in
            guard let self else { return }
            Verify.headRevision(git: { [weak self] args, env, next in
                guard let self else { return next(nil) }
                self.environment.gitEnv(root, args, env, next)
            }) { revision in done(tree, revision) }
        }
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
        if let last = r.lastPass, last.covers(commands: run.commands, tree: tree, evidence: run.evidence) {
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
            Verify.CheckRunner.Options(commands: run.commands, directory: root, environment: run.env,
                                       timeoutSeconds: r.settings.timeoutSeconds,
                                       lockWaitSeconds: r.settings.lockWaitSeconds),
            spawn: run.confinement?.spawner(environment.spawn, later: environment.later, runProxy: environment.runProxy)
                ?? environment.spawn,
            later: environment.later)
        runner.onChange = { [weak self, weak run, weak runner] in
            guard let self, let run, let runner, self.roots[root]?.run === run else { return }
            self.roots[root]?.checks = runner.checks
            self.changed()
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
        let identified = run.tree != nil
        let narrowed = { [weak self] in
            guard let self, let r = self.roots[root], r.run === run, !run.cancelled else { return }
            guard let narrow = run.narrow else { return self.complete(r) }
            self.narrowFor(root, base: narrow.base, rules: run.narrowRules, fileRoot: r.fileRoot,
                           sandboxed: run.confinement != nil) { [weak self] again in
                guard let self, let r = self.roots[root], r.run === run, !run.cancelled else { return }
                // Its one check says nothing about a change it no longer covers.
                if !again.ok || again.head != narrow.head || again.rule != narrow.rule { run.evidence.inputsChanged = true }
                self.complete(r)
            }
        }
        guard identified else { return narrowed() }
        identify(root) { [weak self] tree, revision in
            guard let self, self.roots[root]?.run === run, !run.cancelled else { return }
            run.evidence.ended(tree: tree ?? "", revision: revision)
            narrowed()
        }
    }

    private func narrowFor(_ root: String, base: String, rules: [Verify.NarrowRule], fileRoot: String, sandboxed: Bool,
                           done: @escaping (Verify.Narrowed) -> Void) {
        Verify.narrowFor(root, base: base, rules: rules, fileRoot: fileRoot, sandboxed: sandboxed, git: { [weak self] args, env, next in
            guard let self else { return next(nil) }
            self.environment.gitEnv(root, args, env, next)
        }, done: done)
    }

    private func cancel(_ r: Root) {
        guard let run = r.run else { return }
        run.cancelled = true
        run.runner?.cancel()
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

    /// What waited for a narrowed run to end starts, later on the loop.
    private func startAfterNarrow(_ r: Root) {
        let next = r.afterNarrow
        r.afterNarrow = []
        for n in next { environment.later(n) }
    }

    static let staleNote = "The files changed while the checks ran, so their results are stale and don't count as a pass. Run them again."

    private func complete(_ r: Root) {
        let run = r.run
        let seq = run?.seq ?? r.changeSeq
        if !r.reused, let run { r.evidence = run.evidence }
        let failed = r.checks.contains { $0.state.isFailure }
        // A pass is kept for the next run on the same files; a failure keeps
        // nothing, and nor does a run whose files changed under it.
        if !r.reused, let run, !failed {
            r.lastPass = Verify.PassedRun(tree: run.tree, commands: run.commands, checks: r.checks, evidence: r.evidence)
        }
        r.run = nil
        startAfterNarrow(r)
        r.ranSeq = seq
        r.status = .done
        if !failed && r.evidence.inputsChanged { r.note = Self.staleNote }
        completeHeadless(r, failed: failed)
        let waiters = r.waiters
        r.waiters = []
        for w in waiters {
            w(.finished(root: r.root, status: r.status.rawValue, checks: r.checks, reused: r.reused, evidence: r.evidence))
        }
        changed()
    }

    private func completeHeadless(_ r: Root, failed: Bool) {
        let due = r.due
        r.due = []
        if let pane = r.pane, !due.contains(pane) {
            // Asked for, by or for a worker no turn of which waits for it.
            r.trigger = .control
            if failed || !r.evidence.inputsChanged { record(r, pane: pane, failed: failed) }
        }
        if due.isEmpty { return }
        r.trigger = .turn
        var panes: [String] = []
        for pane in due {
            if failed && holding(pane) {
                // It got feedback while this ran, so it's at work again: a
                // failure now says nothing about what it will report.
                held[pane] = r.root
                results[pane] = nil
            } else {
                panes.append(pane)
            }
        }
        if panes.count < due.count { r.changeSeq += 1 }
        if panes.isEmpty { return }
        if !(r.pane.map(panes.contains) ?? false) { r.pane = panes.last }
        settle(r, panes: panes, failed: failed, send: true)
    }

    private func record(_ r: Root, pane: String, failed: Bool) {
        let count = tries[pane] ?? 0
        results[pane] = PaneResult(passed: !failed, tries: max(1, count), root: r.root, trigger: r.trigger.rawValue,
                                   triesBefore: count)
        if failed { return }
        autoRounds[pane] = nil
        tries[pane] = nil
    }

    /// A turn's result for these workers; with `send`, r.pane is told.
    private func settle(_ r: Root, panes: [String], failed: Bool, send: Bool) {
        // Its files changed while it ran: no pass for anyone.
        if !failed && r.evidence.inputsChanged { return }
        for pane in panes {
            tries[pane, default: 0] += 1
            record(r, pane: pane, failed: failed)
        }
        if failed {
            if send { autoSend(r) }
            return
        }
        r.note = ""
        // The checkout passes, with the earlier work in it of those whose own
        // checks failed (and who haven't gone back to work).
        for (pane, was) in results {
            guard !was.passed, was.root == r.root, was.trigger == Trigger.turn.rawValue, held[pane] == nil,
                  !holding(pane) else { continue }
            tries[pane, default: 0] += 1
            record(r, pane: pane, failed: false)
        }
    }

    /// Hands a turn's failures to r.pane, within the round limit.
    private func autoSend(_ r: Root) {
        guard r.settings.autoSend, let pane = r.pane else { return }
        let rounds = autoRounds[pane] ?? 0
        guard Verify.shouldAutoSend(r.settings, roundsSoFar: rounds) else { return }
        let text = Verify.failurePrompt(r.checks, timeoutSeconds: r.checksTimeout)
        guard !text.isEmpty, environment.sendToAgent(pane, text) else { return }
        autoRounds[pane] = rounds + 1
        results[pane]?.sent = true
    }

    private func failWaiters(_ r: Root) {
        let waiters = r.waiters
        r.waiters = []
        let why = r.reason.isEmpty ? "The checks stopped before finishing (status: \(r.status.rawValue))" : r.reason
        for w in waiters { w(.failed(why)) }
    }

    // MARK: - cortland-ctl verify

    /// Runs the checks for a pane's root. A run in progress is joined. When
    /// the last run passed and neither the working tree nor the commands
    /// changed since it began, its result is the answer and nothing runs
    /// (`began`). `done` gets `.started` without `wait` once the commands
    /// start, or `.finished` when the run ends or a pass is reused.
    func runForPane(_ pane: String, root rootIn: String, wait: Bool, done: @escaping (Reply) -> Void) {
        guard !rootIn.isEmpty else { return done(.failed("That pane isn't in a git repository")) }
        let root = Verify.cleanPath(rootIn)
        if let existing = roots[root], let run = existing.run, run.narrow != nil {
            // That run is one check, not these: they start when it ends.
            var done = done
            if !wait {
                done(.started(root: root))
                done = { _ in }
            }
            existing.afterNarrow.append { [weak self] in self?.runForPane(pane, root: root, wait: wait, done: done) }
            return
        }
        if roots[root]?.run == nil {
            let r = load(root)
            switch r.status {
            case .checking:
                // Answered once the lookup ends, as if asked then.
                r.pendingControl.append { [weak self] in self?.runForPane(pane, root: root, wait: wait, done: done) }
                return
            case .untrusted:
                return done(.failed("This repository's .cortland/verify.toml came from its remote and hasn't been allowed: answer the question from the worker's row in Cortland's Agents panel (Always allow) first"))
            case .declined:
                return done(.failed("Checks are off for this repository (Don't run was chosen for its .cortland/verify.toml): change that from the changes pane"))
            case .error:
                return done(.failed(r.reason))
            case .off:
                return done(.failed("No checks for this repository: set [verify] commands in config.toml or the repository's .cortland/verify.toml"))
            case .idle, .done:
                guard start(r, pane: pane, trigger: .control) else {
                    changed()
                    return done(.failed(r.status == .error ? r.reason : "The checks couldn't start"))
                }
                changed()
            }
        }
        guard let r = roots[root] else { return done(.failed("The checks couldn't start")) }
        guard let run = r.run else {
            // Answered already: a pass reused at once.
            return done(.finished(root: root, status: r.status.rawValue, checks: r.checks, reused: r.reused,
                                  evidence: r.evidence))
        }
        if wait { return r.waiters.append(done) }
        if run.fingerprinting { return run.startWaiters.append(done) }
        done(.started(root: root))
    }

    // MARK: - Status

    func status(pane: String) -> PaneStatus? {
        guard !pane.isEmpty else { return nil }
        let count = tries[pane] ?? 0
        for r in roots.values.sorted(by: { $0.root < $1.root }) {
            let due = r.due.contains(pane)
            if r.run != nil && (due || r.pane == pane) {
                return PaneStatus(state: "running", root: r.root, tries: count + 1,
                                  trigger: (due ? Trigger.turn : Trigger.control).rawValue)
            }
            guard due, r.run == nil else { continue }
            if r.status == .untrusted { return PaneStatus(state: "approval", root: r.root, tries: count, trigger: "turn") }
            if r.status == .error {
                return PaneStatus(state: "error", root: r.root, tries: count, trigger: "turn", reason: r.reason)
            }
        }
        guard let result = results[pane] else { return nil }
        return PaneStatus(state: result.passed ? "passed" : result.sent ? "fixing" : "failed", root: result.root,
                          tries: result.tries, trigger: result.trigger)
    }

    /// How far the pane's checks that run now are: {passed, failed, total};
    /// empty when none run.
    func progress(pane: String) -> [String: JSONValue] {
        guard let r = roots.values.first(where: { $0.run?.runner != nil && ($0.pane == pane || $0.due.contains(pane)) }) else {
            return [:]
        }
        return ["passed": .number(Double(r.checks.filter { $0.state == .passed }.count)),
                "failed": .number(Double(r.checks.filter(\.state.isFailure).count)),
                "total": .number(Double(r.checks.count))]
    }

    /// A run is due for the pane (or waits for something before it can be).
    func isDue(pane: String) -> Bool {
        if let root = held[pane], roots[root]?.status != .declined { return true }
        return roots.values.contains { r in
            r.due.contains(pane) && (r.run != nil || r.pendingTurn || r.status == .untrusted || r.status == .error)
        }
    }

    /// A run, or something waiting for one to start.
    var busy: Bool {
        !baselines.isEmpty || roots.values.contains { $0.run != nil || $0.pendingTurn || !$0.pendingControl.isEmpty }
    }

    // MARK: - Lifetime

    /// The pane is gone, or isn't cortlandd's to check any more: what waited
    /// for it is dropped, and its run stopped unless it's for others too.
    func paneClosed(_ pane: String) {
        held[pane] = nil
        autoRounds[pane] = nil
        tries[pane] = nil
        results[pane] = nil
        for r in roots.values {
            // Others' checks go on without it.
            r.due.removeAll { $0 == pane }
            guard r.pane == pane else { continue }
            r.pane = r.due.last
            if r.pane != nil { continue }
            if r.pendingTurn && r.due.isEmpty { r.pendingTurn = false }
            guard r.run != nil else { continue }
            cancel(r)
            failWaiters(r)
        }
        changed()
    }

    /// The pane's checks as a queue item's, narrowed (`Verify.narrowFor`
    /// against `base`, its pinned commit): the one `narrow` check runs
    /// instead of the commands, and `done` gets what runForPane gives with
    /// `wait`. Nothing runs, and `done` gets `.failed`, whenever the change
    /// isn't shown to be covered now; the caller then asks for the full
    /// checks. It's looked at again when the check ends: no longer covered,
    /// or on another commit, the result is stale (`Evidence.inputsChanged`).
    /// Full checks asked for meanwhile run after it, not joined to it.
    func runNarrow(_ pane: String, root rootIn: String, base: String, done: @escaping (Reply) -> Void) {
        guard !rootIn.isEmpty else { return done(.failed("That pane isn't in a git repository")) }
        let root = Verify.cleanPath(rootIn)
        let again = { [weak self] in self?.runNarrow(pane, root: root, base: base, done: done) ?? () }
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
        let sandboxed = Verify.Confinement.applies(environment.confine(root, pane))
        narrowFor(root, base: base, rules: rules, fileRoot: r.fileRoot, sandboxed: sandboxed) { [weak self] got in
            guard let self else { return }
            guard got.ok else { return done(.failed(got.why)) }
            if self.roots[root]?.run != nil { return again() }  // started meanwhile
            let r = self.load(root)
            guard r.status == .idle || r.status == .done, r.settings.narrow == rules else {
                return done(.failed("its verify.toml changed"))
            }
            guard self.start(r, pane: pane, trigger: .control, narrow: got) else {
                self.changed()
                return done(.failed(r.status == .error ? r.reason : "The checks couldn't start"))
            }
            r.waiters.append(done)
            self.changed()
        }
    }

    /// A queue item's checks, run once more on its pinned base commit
    /// (`BaseComparison`), in `dir`: a disposable detached worktree of that
    /// commit, which the caller made and removes. What runs is what `root`
    /// (the item's checkout) runs, only when that may run, its first
    /// `through` commands (or the `narrow` rule's check), with the checks'
    /// environment, timeout and lock budget. Nothing is replayed, reused,
    /// kept or sent. A newer call for the same `dir` replaces this one.
    /// `pane`: whose checks these repeat, in its sandbox if it has one.
    /// `confinement`: the sandbox they run in when they're no pane's.
    func runBaseline(root rootIn: String, dir dirIn: String, through: Int, narrow: String = "", pane: String = "",
                     confinement given: Verify.Confinement? = nil,
                     done: @escaping (Verify.BaselineOutcome) -> Void) {
        let dir = Verify.cleanPath(dirIn)
        let fail = { [weak self] (why: String) in
            guard let self else { return done(.failed(why)) }
            self.environment.later { done(.failed(why)) }
        }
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
        var confinement = given
        if !pane.isEmpty {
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
            spawn: confinement?.spawner(environment.spawn, later: environment.later, runProxy: environment.runProxy) ?? environment.spawn,
            git: { [weak self] args, env, next in
                guard let self else { return next(nil) }
                self.environment.gitEnv(dir, args, env, next)
            }, later: environment.later)
        baselines[dir] = run
        run.start { [weak self, weak run] outcome in
            if let self, let run, self.baselines[dir] === run { self.baselines[dir] = nil }
            done(outcome)
        }
    }

    /// Stops the base run in `dir`: its `done` gets `why`. False when none ran.
    @discardableResult
    func stopBaseline(_ dirIn: String, why: String) -> Bool {
        guard let run = baselines.removeValue(forKey: Verify.cleanPath(dirIn)) else { return false }
        run.stop(why)
        return true
    }

    func runningBaseline(_ dir: String) -> Bool { baselines[Verify.cleanPath(dir)] != nil }

    /// Checks are running in `root`: a proof's commands there wait for them.
    func running(root: String) -> Bool { roots[Verify.cleanPath(root)]?.run != nil }

    /// Stops every run (cortlandd is ending); `why` answers whoever waits.
    func stopAll(_ why: String) {
        for b in Array(baselines.values) { b.stop(why) }
        baselines = [:]
        for r in roots.values {
            cancel(r)
            r.pendingTurn = false
            r.pendingControl = []
            r.due = []
            r.reason = why
            failWaiters(r)
        }
        held = [:]
    }

    /// A window saved an answer about a fetched verify.toml: what waited for
    /// it runs, or after "Don't run" is dropped. The message itself grants
    /// nothing: the trust file is read again.
    func recheckAnswers() {
        for known in Array(roots.values) {
            if known.run != nil || known.pendingTurn { continue }
            if known.due.isEmpty && !held.values.contains(known.root) { continue }
            let r = load(known.root)
            if r.status == .declined { r.due = [] }  // nothing will run, and it's been answered
            if r.due.isEmpty { continue }
            if r.status != .idle && r.status != .done && r.status != .checking { continue }
            let due = r.due
            r.due = []
            for pane in due {
                if holding(pane) { held[pane] = r.root } else { r.due.append(pane) }
            }
            if r.due.isEmpty { continue }
            if !(r.pane.map(r.due.contains) ?? false) { r.pane = r.due.last }
            afterTurn(r)
        }
        changed()
    }

    /// What's known about a pane's checks, for a window that keeps the
    /// session as a tab (`checks_released`): its result, its counts, and
    /// whether a run was due and in which root.
    func savePane(_ pane: String) -> [String: Any] {
        var out: [String: Any] = [:]
        var root = held[pane] ?? ""
        // Held for a file that was declined, it comes to nothing.
        if let r = roots[root], r.status == .declined { root = "" }
        if !root.isEmpty {
            out["due"] = true
            out["held"] = true
        }
        if out["held"] == nil {
            for r in roots.values where r.due.contains(pane) {
                guard r.run != nil || r.pendingTurn || r.status == .untrusted || r.status == .error else { continue }
                root = r.root
                out["due"] = true
                if r.pane == pane { out["starter"] = true }
            }
        }
        if let result = results[pane] {
            out["passed"] = result.passed
            out["sent"] = result.sent
            out["resultTries"] = result.tries
            out["trigger"] = result.trigger
            if root.isEmpty { root = result.root }
        }
        if let n = autoRounds[pane], n > 0 { out["rounds"] = n }
        if let n = tries[pane], n > 0 { out["tries"] = n }
        if !out.isEmpty { out["root"] = root }
        return out
    }

    // For tests.
    func autoRounds(pane: String) -> Int { autoRounds[pane] ?? 0 }
}
