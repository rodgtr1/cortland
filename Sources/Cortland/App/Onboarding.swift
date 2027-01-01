import Foundation

/// First-run setup as a guided checklist, Linux's Onboarding.qml (PR #100):
/// Welcome says what's about to happen; Setup works down a short list, one
/// item at a time, so someone who has never seen Cortland can't miss a step:
///
///   1. Find your coding agents  (spins, then lists what it found)
///   2. Install their hooks      (an Install button per agent; each turns
///                                green, or is skipped)
///   3. You're set
///
/// then Make it yours / Start working. Nothing changes on disk until Install
/// is pressed. The model is here, apart from the window
/// (OnboardingWindowController, which owns the timers), so it's testable.
///
/// It never says whether an agent is signed in, and never runs an agent's CLI.
/// An agent installed but never run has no settings folder yet; Install
/// creates its settings file with the hooks in it.
final class OnboardingModel {
    typealias AgentID = AgentIntegrationInstaller.AgentID

    enum Step: Int, CaseIterable {
        case welcome, setup, start
    }

    /// The checklist's items, in order.
    enum Stage: Int, CaseIterable {
        case find, hooks, ready
    }

    /// A checklist item's mark, or an agent row's.
    enum Mark: Equatable {
        /// Not reached yet: an empty, dimmed ring.
        case pending
        /// Cortland is checking: a spinner. Only while it actually is.
        case running
        /// The person's turn: an accent ring with a dot.
        case active
        case done
        case skipped
        case error
    }

    /// An agent's row in Install their hooks.
    enum RowState: Equatable {
        /// Hooks in.
        case done
        case skipped
        /// This run's Install failed.
        case error
        /// Install is offered.
        case ready
    }

    /// The Welcome page's two numbered items.
    static let overview: [(title: String, detail: String)] = [
        ("Find your coding agents", "Claude Code, Codex, Pi and Antigravity."),
        ("Install their hooks", "So Cortland can show when each one is working, waiting for you, or done.")
    ]

    /// What Install changes, per agent (AgentIntegrationInstaller).
    func changes(_ agent: AgentID) -> String {
        let skills = "Cortland's skills (\(skillNames))"
        switch agent {
        case .claude: return "Adds hooks to ~/.claude/settings.json and \(skills) to ~/.claude/skills."
        case .codex:
            return "Adds hooks to ~/.codex/config.toml (turning on its hooks feature) and \(skills) to ~/.codex/skills."
        case .pi:
            return "Adds the extension ~/.pi/agent/extensions/cortland-status.ts and \(skills) to ~/.pi/agent/skills."
        case .agy: return "Adds hooks to ~/.gemini/config/hooks.json and \(skills) to ~/.gemini/config/skills."
        }
    }

    /// The skills Install adds: delegate and second-opinion only while
    /// `[skills]` has them on, and neither when config.toml can't be read.
    private var skillNames: String {
        let config = readConfig()
        var names = ["cortland-panes", "cortland-queue"]
        if !config.loadDidFail, config.skills?.delegate ?? true { names.append("delegate") }
        if !config.loadDidFail, config.skills?.secondOpinion ?? true { names.append("second-opinion") }
        return names.joined(separator: ", ")
    }

    /// Start offers the queue: not while `[queue]` is off, or in a remote window.
    var offersQueue: Bool { readConfig().queueEnabled && RemoteWindow.current == nil }

    private(set) var step: Step = .welcome
    private(set) var stage: Stage = .find
    /// An automatic check is spinning (the window's timer ends it).
    private(set) var checking = false
    /// The checklist starts the first time Setup is reached, not on Back.
    private(set) var started = false
    /// Agents the person passed over.
    private(set) var skipped: Set<AgentID> = []
    /// What this run's Install did, by agent: nil error is success.
    private(set) var results: [AgentID: String?] = [:]
    private(set) var facts: [AgentConnection.Facts] = []

    /// Reads one agent's facts. Injectable for tests.
    var readFacts: (AgentID) -> AgentConnection.Facts
    /// Installs one agent's hooks and skills, returning skill errors.
    var install: (AgentID) throws -> [String]
    /// Reads config.toml, for `[skills]` and `[queue]`. Injectable for tests.
    var readConfig: () -> Config
    /// Records an install for Preferences > Agents.
    var log: AgentInstallLog

    init(
        readFacts: @escaping (AgentID) -> AgentConnection.Facts = { AgentConnection.facts($0) },
        install: @escaping (AgentID) throws -> [String] = {
            try AgentIntegrationInstaller.install(
                $0,
                bundledDelegateSkill: AgentIntegrationInstaller.delegateSkillToInstall(),
                bundledSecondOpinionSkill: AgentIntegrationInstaller.secondOpinionSkillToInstall()
            )
        },
        readConfig: @escaping () -> Config = { Config.load() },
        log: AgentInstallLog = AgentInstallLog()
    ) {
        self.readFacts = readFacts
        self.install = install
        self.readConfig = readConfig
        self.log = log
        reloadAgents()
    }

    var stepLabel: String { "Step \(step.rawValue + 1) of \(Step.allCases.count)" }
    var isLastStep: Bool { step == Step.allCases.last }
    var canGoBack: Bool { step != .welcome }
    var setupDone: Bool { stage == .ready }

    /// Skip setup shows on Welcome, and on Setup until it's done.
    var showsSkipSetup: Bool { step == .welcome || (step == .setup && !setupDone) }

    var setupHeading: String { setupDone ? "Cortland is set up" : "Setting up Cortland" }

    // MARK: - Pages

    /// To a page. Returns true when the checklist's first item just began,
    /// so the window starts its check timer.
    @discardableResult
    func goTo(_ target: Step) -> Bool {
        step = target
        guard step == .setup, !started else { return false }
        started = true
        return beginStage(.find)
    }

    func back() {
        if let previous = Step(rawValue: step.rawValue - 1) { goTo(previous) }
    }

    // MARK: - The checklist

    /// Starts an item. True when it is an automatic check (Find), which spins
    /// until `finishCheck`.
    @discardableResult
    func beginStage(_ s: Stage) -> Bool {
        stage = s
        checking = s == .find
        return checking
    }

    /// The window's check timer fired: read the disk, stop spinning.
    func finishCheck() {
        if stage == .find { reloadAgents() }
        checking = false
    }

    /// On from the current item; what's left undone in Install is skipped.
    func advance() {
        if stage == .hooks {
            for f in presentAgents where rowState(f.agent) != .done { skipped.insert(f.agent) }
        }
        if let following = Stage(rawValue: stage.rawValue + 1) { beginStage(following) }
    }

    func mark(for s: Stage) -> Mark {
        if s.rawValue < stage.rawValue || (s == stage && setupDone) { return .done }
        if s == stage { return checking ? .running : .active }
        return .pending
    }

    func stageTitle(_ s: Stage) -> String {
        switch s {
        case .find: return mark(for: .find) == .running ? "Looking for coding agents\u{2026}" : "Find your coding agents"
        case .hooks: return "Install their hooks"
        case .ready: return "You're set"
        }
    }

    /// Every agent row is installed or skipped: the item is finished, so the
    /// window moves the list on by itself.
    var hooksHandled: Bool {
        stage == .hooks && presentAgents.allSatisfy { [.done, .skipped].contains(rowState($0.agent)) }
    }

    /// The footer's way forward. `busy` is the window's: a check spins or the
    /// list is about to move on.
    func primaryTitle(busy: Bool) -> String {
        if isLastStep { return "Done" }
        if step == .welcome { return "Get started" }
        if setupDone { return "Next" }
        if busy { return "Checking\u{2026}" }
        if stage == .hooks { return hooksHandled ? "Continue" : "Skip the rest" }
        return "Continue"
    }

    // MARK: - Agents

    func reloadAgents() {
        facts = AgentID.allCases.map(readFacts)
    }

    func facts(for agent: AgentID) -> AgentConnection.Facts? {
        facts.first { $0.agent == agent }
    }

    /// Here in some form: CLI on PATH, settings folder, or hooks already in.
    var presentAgents: [AgentConnection.Facts] { facts.filter { $0.onPath || $0.detected || $0.installed } }
    var missingAgents: [AgentConnection.Facts] { facts.filter { !($0.onPath || $0.detected || $0.installed) } }

    func rowState(_ agent: AgentID) -> RowState {
        if facts(for: agent)?.installed == true { return .done }
        if skipped.contains(agent) { return .skipped }
        if case .some(.some) = results[agent] { return .error }
        return .ready
    }

    /// Rows that offer Install (Install all's count; a failed row offers Retry).
    var connectable: [AgentID] {
        presentAgents.map(\.agent).filter { rowState($0) == .ready }
    }

    /// Installs these agents, in Preferences order; each outcome lands in
    /// `results` and the install log.
    func connect(_ agents: [AgentID], now: Date = Date()) {
        for agent in AgentID.allCases where agents.contains(agent) {
            let record = log.install(agent, again: false, now: now) { try install(agent) }
            results[agent] = .some(record.error)
        }
        reloadAgents()
    }

    func skip(_ agent: AgentID) { skipped.insert(agent) }

    /// The Find item's result: what was found, and what wasn't.
    var findSummary: (found: String, missing: String?) {
        let found = presentAgents.map(\.agent.displayName), missing = missingAgents.map(\.agent.displayName)
        return (
            found.isEmpty ? "No coding agents found. Cortland works as a plain terminal without one."
                : "Found \(found.joined(separator: ", ")).",
            missing.isEmpty ? nil
                : "Not installed: \(missing.joined(separator: ", ")). Install one any time and add its hooks from "
                    + "Preferences \u{2192} Agents."
        )
    }

    /// The line under an agent's name in Install their hooks.
    func rowNote(_ agent: AgentID) -> String {
        switch rowState(agent) {
        case .done:
            if case .some(.none) = results[agent] {
                return "Hooks installed. Sessions started from now on report to Cortland."
            }
            return "Hooks already installed."
        case .skipped: return "Skipped. Install its hooks later from Preferences \u{2192} Agents."
        case .error:
            if case .some(.some(let error)) = results[agent], !error.isEmpty { return error }
            return "Couldn't install hooks for \(agent.displayName)."
        case .ready: return changes(agent)
        }
    }

    /// Start offers these: on PATH, or with a settings folder (an install
    /// that isn't on Cortland's PATH but is in the shell's).
    var startableAgents: [AgentID] { facts.filter { $0.onPath || $0.detected }.map(\.agent) }
}

/// `[onboarding] done` in config.toml, edited as text so the commented
/// default file keeps its comments (Config.save rewrites the whole file).
nonisolated enum OnboardingState {
    static let defaultPath = NSString(string: "~/.config/cortland/config.toml").expandingTildeInPath

    /// What a launch does about first-run setup.
    enum Decision: Equatable {
        case show
        /// Cortland was set up here before (its hooks are in): mark it done.
        case markDone
        case nothing
    }

    /// Linux's maybeShowOnboarding: shown only while `done` is false, never
    /// over an existing integration.
    static func decide(done: Bool?, anyHooksInstalled: Bool) -> Decision {
        guard done == false else { return .nothing }
        return anyHooksInstalled ? .markDone : .show
    }

    /// The `done` value in the file's `[onboarding]` section, or nil.
    static func done(path: String = defaultPath) -> Bool? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var inSection = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inSection = line == "[onboarding]"; continue }
            guard inSection else { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "done" {
                let value = parts[1].split(separator: "#").first.map { $0.trimmingCharacters(in: .whitespaces) }
                if value == "true" { return true }
                if value == "false" { return false }
            }
        }
        return nil
    }

    /// Sets `[onboarding] done`, changing that line (or adding the section)
    /// and nothing else. Writes through a symlink. False when it can't write.
    @discardableResult
    static func setDone(_ value: Bool, path: String = defaultPath) -> Bool {
        let url = URL(fileURLWithPath: path)
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var lines = text.components(separatedBy: "\n")
        var inSection = false, sectionLine: Int?, replaced = false
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inSection = line == "[onboarding]"
                if inSection { sectionLine = i }
                continue
            }
            if inSection, line.hasPrefix("done"),
               line.dropFirst(4).trimmingCharacters(in: .whitespaces).hasPrefix("=") {
                lines[i] = "done = \(value)"
                replaced = true
                break
            }
        }
        if !replaced {
            if let sectionLine {
                lines.insert("done = \(value)", at: sectionLine + 1)
            } else {
                while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
                lines += lines.isEmpty ? ["[onboarding]", "done = \(value)", ""] : ["", "[onboarding]", "done = \(value)", ""]
            }
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try lines.joined(separator: "\n").write(to: Config.resolvingSymlinkForWrite(url), atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}
