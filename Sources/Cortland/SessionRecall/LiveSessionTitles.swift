import CortlandCore
import Foundation

/// Titles for the live agent sessions panes report (`report_telemetry` and
/// `reset_telemetry` carry `log_path` and `agent`), shown in the Agents panel.
/// Built on the Session Recall pieces: the cache, the scanner's `aiTitle`, the
/// transcript reader, and the local-only `SessionTitler`.
///
/// `nonisolated` so the IO half runs on a background queue despite the
/// module's `@MainActor` default isolation.
nonisolated enum LiveSessionTitles {
    /// What a session's title comes from, in order of preference.
    enum Source: Equatable, Sendable {
        /// A title Cortland already made and stored in the Session Recall cache.
        case cached(String)
        /// The agent's own title (Claude's `ai-title`, agy's summary).
        case agent(String)
        /// Ask the local model, from the opening exchange.
        case model(prompt: String, reply: String)
        /// No prompt yet (a brand-new log at SessionStart): ask again later.
        case nothingYet
    }

    /// How one titling attempt ended.
    enum Outcome: Equatable, Sendable {
        case titled(String)
        /// Nothing to title from yet; the session may be asked again.
        case nothingYet
        /// The model ran and gave nothing usable; the session is not asked again.
        case failed
    }

    /// The agent an IPC `agent` field names. Names the Mac doesn't know are
    /// nil, so the fields are ignored rather than an error.
    static func agent(named name: String?) -> SessionAgent? {
        switch name {
        case "claude": return .claude
        case "codex": return .codex
        case "agy": return .agy
        default: return nil
        }
    }

    /// Where `agent` writes its session logs under `home`.
    static func sessionRoot(for agent: SessionAgent, home: URL) -> URL {
        switch agent {
        case .claude: return home.appendingPathComponent(".claude/projects")
        case .codex: return home.appendingPathComponent(".codex/sessions")
        case .agy: return home.appendingPathComponent(".gemini/antigravity-cli")
        case .pi: return home.appendingPathComponent(".pi/agent/sessions")
        }
    }

    /// Whether `path` is a `.jsonl` log under `agent`'s session directory in
    /// `home`. See `canonicalAgentLog`.
    static func isAgentLog(_ path: String, agent: SessionAgent, home: URL) -> Bool {
        canonicalAgentLog(path, agent: agent, home: home) != nil
    }

    /// `path` with every symlink resolved, when it is a `.jsonl` log under
    /// `agent`'s session directory in `home`, or a sandboxed pane's for agy; nil otherwise. Guards a path a
    /// pane reports before Cortland reads it, and gives the spelling the
    /// Session Recall scan and cache use. The log may not be written yet at
    /// SessionStart; its directory must exist. A dangling symlink is refused,
    /// since its target could be created anywhere later.
    static func canonicalAgentLog(_ path: String, agent: SessionAgent, home: URL) -> String? {
        guard path.hasPrefix("/"), path.hasSuffix(".jsonl"), path.utf8.count <= 4096,
              !path.utf8.contains(0) else { return nil }
        let file = URL(fileURLWithPath: path)
        guard let dir = realPath(file.deletingLastPathComponent().path),
              case let roots = ([sessionRoot(for: agent, home: home).path] + (agent == .agy ? SandboxAgy.folders(home: home.path) : []))
                  .compactMap(realPath), !roots.isEmpty else { return nil }
        var info = stat()
        let resolved = lstat(path, &info) == 0
            ? realPath(path)
            : dir + "/" + file.lastPathComponent
        guard let resolved, roots.contains(where: { resolved.hasPrefix($0 + "/") }) else { return nil }
        return resolved
    }

    /// `realpath(3)`: every symlink resolved, or nil when the path is missing.
    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Picks a title's source: the cache first, then the agent's own title,
    /// then the local model when there is a prompt to work from.
    static func source(cachedTitle: String?, agentTitle: String?, prompt: String, reply: String) -> Source {
        if let cachedTitle, !cachedTitle.isEmpty { return .cached(cachedTitle) }
        let own = String((agentTitle ?? "").prefix(SessionTitler.maxTitleChars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return .agent(own) }
        if prompt.isEmpty { return .nothingYet }
        return .model(prompt: prompt, reply: reply)
    }

    /// The first genuine prompt and the agent's first prose reply after it.
    /// `SessionTranscript` already drops injected wrapper turns. Either is
    /// empty when the log doesn't have it yet.
    static func opening(of turns: [SessionTranscript.Turn]) -> (prompt: String, reply: String) {
        guard let first = turns.firstIndex(where: { $0.role == .user }) else { return ("", "") }
        let reply = turns[(first + 1)...].first { $0.role == .assistant }?.text ?? ""
        return (String(turns[first].text.prefix(SessionTitler.maxPromptChars)),
                String(reply.prefix(SessionTitler.maxReplyChars)))
    }

    /// The turns hold a prompt and a reply after it: enough for `opening`.
    static func hasOpening(_ turns: [SessionTranscript.Turn]) -> Bool {
        guard let first = turns.firstIndex(where: { $0.role == .user }) else { return false }
        return turns[(first + 1)...].contains { $0.role == .assistant }
    }

    /// Titles the session logged at `logPath`. Blocks (file reads, maybe an
    /// Ollama call); run it off the main thread. A title the model makes is
    /// stored in the cache, so neither this nor Session Recall makes it again.
    static func resolve(
        logPath: String,
        agent: SessionAgent,
        cacheURL: URL,
        titler: SessionTitler
    ) -> Outcome {
        let cached = SessionRecallCache.generatedTitle(forLogPath: logPath, cacheURL: cacheURL)
        let url = URL(fileURLWithPath: logPath)
        // Only read the transcript when the cache can't answer.
        let record = cached == nil
            ? SessionLogScanner.parse(SessionLogScanner.DiscoveredLog(url: url, agent: agent))
            : nil
        let exchange = cached == nil && record?.aiTitle == nil
            ? opening(of: SessionTranscript.turns(at: url, until: hasOpening))
            : (prompt: "", reply: "")
        switch source(cachedTitle: cached, agentTitle: record?.aiTitle, prompt: exchange.prompt, reply: exchange.reply) {
        case .cached(let title), .agent(let title):
            return .titled(title)
        case .nothingYet:
            return .nothingYet
        case .model(let prompt, let reply):
            guard let made = titler.title(forPrompt: prompt, reply: reply) else { return .failed }
            SessionRecallCache.storeGeneratedTitle(made, forLogPath: logPath, cacheURL: cacheURL, agent: agent)
            return .titled(made)
        }
    }
}

/// Titles live sessions in the background, one at a time (the model is
/// several GB), and each one once. A log with nothing to title yet may be
/// asked again; one the model failed on is not. State lives on the main
/// thread; only `resolve` runs on the queue.
final class LiveSessionTitleQueue {
    typealias Resolver = @Sendable (_ logPath: String, _ agent: SessionAgent) -> LiveSessionTitles.Outcome

    /// Called on the main thread when a session gets its title.
    var onTitled: ((_ logPath: String, _ title: String) -> Void)?

    private let resolver: Resolver
    /// Shared with Session Recall's titling: one Ollama call at a time.
    private let queue = SessionTitler.ollamaQueue
    private var inFlight: Set<String> = []
    private var finished: Set<String> = []
    private var titles: [String: String] = [:]

    init(resolver: @escaping Resolver) {
        self.resolver = resolver
    }

    /// Titles with the local Ollama only, storing what it makes in the
    /// Session Recall cache. An empty `ollamaModel` means the titler's default.
    convenience init(ollamaModel: String, cacheURL: URL = SessionRecallCache.defaultCacheURL()) {
        let model = ollamaModel.isEmpty ? SessionTitler.ollamaModel : ollamaModel
        let titler = SessionTitler(runner: { prompt in
            SessionTitler.runOllama(
                prompt: prompt,
                binary: SessionTitler.ollamaBinary,
                model: model,
                timeout: SessionTitler.ollamaTimeout
            )
        })
        self.init(resolver: { logPath, agent in
            LiveSessionTitles.resolve(logPath: logPath, agent: agent, cacheURL: cacheURL, titler: titler)
        })
    }

    /// The title found for `logPath`, or nil.
    func title(for logPath: String) -> String? {
        titles[logPath]
    }

    /// Asks for the title of the session logged at `logPath`; `onTitled`
    /// reports it later. A no-op for a log already titled, failed, or queued.
    func request(_ logPath: String, agent: SessionAgent) {
        guard titles[logPath] == nil, !finished.contains(logPath), !inFlight.contains(logPath) else { return }
        inFlight.insert(logPath)
        let resolver = self.resolver
        queue.async { [weak self] in
            let outcome = resolver(logPath, agent)
            DispatchQueue.main.async {
                self?.finish(logPath, outcome: outcome)
            }
        }
    }

    private func finish(_ logPath: String, outcome: LiveSessionTitles.Outcome) {
        inFlight.remove(logPath)
        switch outcome {
        case .nothingYet:
            return
        case .failed:
            finished.insert(logPath)
        case .titled(let title):
            finished.insert(logPath)
            titles[logPath] = title
            onTitled?(logPath, title)
        }
    }
}
