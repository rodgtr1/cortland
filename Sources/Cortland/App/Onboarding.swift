import Foundation

/// First-run setup: Welcome, Connect your agents, Start working. Linux's
/// Onboarding.qml without its desktop step (nothing on the Mac applies). The
/// model is here, apart from the window (OnboardingWindowController), so the
/// steps, the selection and what Connect does are testable.
final class OnboardingModel {
    typealias AgentID = AgentIntegrationInstaller.AgentID

    enum Step: Int, CaseIterable {
        case welcome, connect, start

        var title: String {
            switch self {
            case .welcome: return "Welcome to Cortland"
            case .connect: return "Connect your agents"
            case .start: return "Start working"
            }
        }
    }

    /// The overview on the Welcome page.
    static let overview: [(title: String, detail: String)] = [
        ("Connect your agents", "See which agents are here and, if you want, add Cortland's hooks to them."),
        ("Start working", "Open a project, recall a session, or start an agent.")
    ]

    private(set) var step: Step = .welcome
    /// Agents ticked to connect. Opens with nothing selected.
    private(set) var selected: Set<AgentID> = []
    /// What Connect did, by agent: nil error is success.
    private(set) var results: [AgentID: String?] = [:]
    private(set) var facts: [AgentConnection.Facts] = []

    /// Reads one agent's facts. Injectable for tests.
    var readFacts: (AgentID) -> AgentConnection.Facts
    /// Installs one agent's hooks and skills, returning skill errors.
    var install: (AgentID) throws -> [String]
    /// Records an install for Preferences > Agents.
    var log: AgentInstallLog

    init(
        readFacts: @escaping (AgentID) -> AgentConnection.Facts = { AgentConnection.facts($0) },
        install: @escaping (AgentID) throws -> [String] = {
            try AgentIntegrationInstaller.install($0, bundledDelegateSkill: AgentIntegrationInstaller.delegateSkillToInstall())
        },
        log: AgentInstallLog = AgentInstallLog()
    ) {
        self.readFacts = readFacts
        self.install = install
        self.log = log
        reloadAgents()
    }

    var stepLabel: String { "Step \(step.rawValue + 1) of \(Step.allCases.count)" }
    var isLastStep: Bool { step == Step.allCases.last }
    var canGoBack: Bool { step != .welcome }

    /// The main button: Get started, Next, Done.
    var primaryTitle: String {
        isLastStep ? "Done" : step == .welcome ? "Get started" : "Next"
    }

    var connectTitle: String {
        selected.count > 1 ? "Connect \(selected.count) agents" : "Connect"
    }

    /// True when Next/Done should close the setup.
    @discardableResult
    func next() -> Bool {
        guard let following = Step(rawValue: step.rawValue + 1) else { return true }
        step = following
        if step == .connect { reloadAgents() }
        return false
    }

    func back() {
        if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
    }

    /// Reads every agent again (Check again). Keeps selections that still apply.
    func reloadAgents() {
        facts = AgentIntegrationInstaller.AgentID.allCases.map(readFacts)
        selected = selected.filter { canSelect($0) }
    }

    func facts(for agent: AgentID) -> AgentConnection.Facts? {
        facts.first { $0.agent == agent }
    }

    /// Install needs the settings folder; one already connected has nothing to do.
    func canSelect(_ agent: AgentID) -> Bool {
        guard let f = facts(for: agent) else { return false }
        return f.detected && !f.installed
    }

    func setSelected(_ agent: AgentID, _ on: Bool) {
        if on && canSelect(agent) { selected.insert(agent) } else { selected.remove(agent) }
    }

    /// Connects the selected agents, in Preferences order; each one's outcome
    /// lands in `results` and the install log.
    func connectSelected(now: Date = Date()) {
        for agent in AgentIntegrationInstaller.AgentID.allCases where selected.contains(agent) {
            let record = log.install(agent, again: false, now: now) { try install(agent) }
            results[agent] = .some(record.error)
        }
        selected = []
        reloadAgents()
    }

    /// Whether no supported agent was found at all.
    var noAgentFound: Bool {
        facts.allSatisfy { !$0.onPath && !$0.detected && !$0.installed }
    }

    /// The Connect page's three facts for one agent, kept apart.
    static func factLines(_ f: AgentConnection.Facts) -> (cli: String, settings: String, hooks: String) {
        let cmd = AgentConnection.command(f.agent), dir = AgentConnection.configDirectory(f.agent)
        return (
            f.onPath ? "\(cmd) on PATH" : "No \(cmd) on PATH",
            f.detected ? "Settings in \(dir)" : "No \(dir) yet",
            f.installed ? "Hooks connected" : "Hooks not connected"
        )
    }

    /// The line under an agent's facts.
    func note(for agent: AgentID) -> String {
        guard let f = facts(for: agent) else { return "" }
        if let result = results[agent] {
            if let error = result { return "Couldn't connect \(agent.displayName): \(error)" }
            return "Connected. Agents started from now on report to Cortland; one already running picks it up "
                + "when restarted."
        }
        if f.state == .connected { return "Already connected; nothing to do. Preferences → Agents can reinstall it." }
        return AgentConnection.guidance(f) + (f.state == .missing ? " Skipping it is fine." : "")
    }

    /// Agents that can be started from the Start page: their command is on PATH.
    var startableAgents: [AgentID] { facts.filter(\.onPath).map(\.agent) }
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
