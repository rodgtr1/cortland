import CortlandCore
import Foundation
import CortlandTelemetryCore

/// Reads local Claude Code, Codex CLI, agy, and Pi session logs into unified
/// `SessionRecord` values. Pure `Foundation`, no persistence — this is the
/// parsing foundation of the Session Recall feature (find & resume a past
/// agent session).
///
/// Ported faithfully from the Phase 0 Python prototype
/// (`scripts/session-recall-scan.py`) and pinned by the golden fixtures under
/// `Tests/Fixtures/SessionRecall/`. It is a `nonisolated enum` of static
/// methods (matching `CodexTranscriptParser`) so scanning can run off the main
/// thread despite the module's `@MainActor` default isolation.
nonisolated enum SessionLogScanner {
    /// Read at most this many lines per file while hunting for cwd + timestamp
    /// + the first genuine human prompt. Mirrors the prototype's cap; the data
    /// we need is almost always in the first handful of lines.
    private static let maxLinesPerFile = 2000

    /// Ceiling on one jsonl record, 4 MiB. Agent logs inline whole file reads
    /// and command output, so a handful of tool-result records can be tens of
    /// MB each — and a log written without newlines is one record the size of
    /// the file. A scan visits every session log on the machine, so the cap has
    /// to bound a single record too, not just their number. Records past it are
    /// skipped rather than parsed: half a JSON record is not a record. What
    /// this scan is looking for (cwd, timestamp, the first human prompt,
    /// Claude's ai-title) is far below the ceiling; the worst case is a session
    /// whose opening prompt is megabytes long showing "(no prompt found)".
    static let maxBytesPerLine = 4 << 20

    /// How far back from the end of a log to look for the last human prompt,
    /// 8 MiB. Reading stops at the first one found, so most logs cost far less;
    /// a prompt followed by more output than this is missed, and the session is
    /// then dated by its log's mtime.
    static let maxTailBytes = 8 << 20
    private static let tailChunkBytes = 256 << 10

    /// Prefixes that mark an injected wrapper / system / tooling payload rather
    /// than a real human prompt. Compared case-sensitively against the
    /// collapsed candidate text.
    private static let wrapperPrefixes = [
        "The following is the Codex agent history",
        "Caveat:",
        "[Request interrupted",
        "This session is being continued from a previous",
    ]

    // MARK: - Public API

    /// Parse a single Claude session file into a record, or nil if unreadable.
    static func parseClaudeSession(at url: URL, fileManager: FileManager = .default) -> SessionRecord? {
        let sessionID = url.deletingPathExtension().lastPathComponent
        var cwd: String?
        var timestamp: Date?
        var title: String?
        var aiTitle: String?

        // Folded as the file streams, so only the four fields above are
        // retained — never the records they came from.
        let opened = forEachRecord(at: url) { record in
            let type = record["type"] as? String
            if cwd == nil, let value = record["cwd"] as? String {
                cwd = value
            }
            if timestamp == nil {
                timestamp = parseTimestamp(record["timestamp"])
            }
            // Claude writes its own AI-generated title into an `ai-title` line;
            // capture it separately. It may appear after the first user turn,
            // so we can't stop once cwd/timestamp/title are all found.
            if aiTitle == nil, type == "ai-title", let raw = record["aiTitle"] as? String {
                let collapsed = collapse(raw)
                aiTitle = collapsed.isEmpty ? nil : collapsed
            }
            if title == nil, type == "user", let message = record["message"] as? [String: Any],
               message["role"] as? String == "user" {
                let candidate = collapse(textFromContent(message["content"]))
                if !candidate.isEmpty, !isWrapper(candidate) {
                    title = candidate
                }
            }
            return true   // read the whole window: ai-title can come last.
        }
        guard opened else { return nil }

        // cwd is authoritative ONLY from the in-record field. The encoded
        // project dir name is lossy (a literal '-' in a segment is
        // indistinguishable from an encoded '/'), so it is never decoded.
        if timestamp == nil {
            timestamp = fileModificationDate(of: url, fileManager: fileManager)
        }

        return makeRecord(
            agent: .claude,
            cwd: cwd,
            sessionID: sessionID,
            resumeID: sessionID,
            timestamp: timestamp,
            title: title,
            aiTitle: aiTitle,
            logPath: url.path
        )
    }

    /// Parse a single Codex rollout file into a record, or nil if unreadable.
    static func parseCodexRollout(at url: URL, fileManager: FileManager = .default) -> SessionRecord? {
        var cwd: String?
        var timestamp: Date?
        var title: String?
        var sessionID: String?
        var rolloutID: String?
        var threadSource: String?

        let opened = forEachRecord(at: url) { record in
            let type = record["type"] as? String
            let payload = record["payload"] as? [String: Any]

            if type == "session_meta", let payload {
                if let value = payload["cwd"] as? String { cwd = value }
                if let value = payload["session_id"] as? String { sessionID = value }
                if let value = payload["id"] as? String { rolloutID = value }
                if let value = payload["thread_source"] as? String { threadSource = value }
                if timestamp == nil {
                    timestamp = parseTimestamp(payload["timestamp"]) ?? parseTimestamp(record["timestamp"])
                }
            }

            if timestamp == nil {
                timestamp = parseTimestamp(record["timestamp"])
            }

            // Codex carries the human prompt on TWO channels: response_item/
            // message (content parts) and event_msg/user_message (a plain
            // `message` string). Read both, or real sessions get mislabeled.
            if title == nil, type == "response_item" || type == "event_msg", let payload {
                let payloadType = payload["type"] as? String
                var candidate = ""
                if payloadType == "message", payload["role"] as? String == "user" {
                    candidate = collapse(textFromContent(payload["content"]))
                } else if payloadType == "user_message", let message = payload["message"] as? String {
                    candidate = collapse(message)
                }
                if !candidate.isEmpty, !isWrapper(candidate) {
                    title = candidate
                }
            }

            // Codex has no ai-title line, so everything wanted is in hand and
            // the rest of the window can go unread.
            return !(cwd != nil && timestamp != nil && title != nil)
        }
        guard opened else { return nil }

        // Root vs subagent: Codex writes one rollout per thread. The root thread
        // has `thread_source == "user"` (or, equivalently, its rollout `id`
        // equals the `session_id`); child/subagent threads set `thread_source ==
        // "subagent"` and a distinct id. Computed from the RAW session_meta
        // values before the id fallbacks below, so a subagent is never mistaken
        // for a root. Absent a session_meta the values are nil and this is false;
        // such orphan rollouts keep a unique sessionID and survive dedupe anyway.
        let isRootThread = threadSource == "user"
            || (rolloutID != nil && sessionID != nil && rolloutID == sessionID)

        // Resume id: prefer the rollout uuid from session_meta; fall back to
        // the uuid embedded in the filename (rollout-<ts>-<uuid>.jsonl).
        if rolloutID == nil {
            let stem = url.deletingPathExtension().lastPathComponent
            let parts = stem.split(separator: "-")
            rolloutID = parts.count >= 5 ? parts.suffix(5).joined(separator: "-") : stem
        }
        let resumeID = rolloutID ?? url.deletingPathExtension().lastPathComponent
        if sessionID == nil {
            sessionID = resumeID
        }
        if timestamp == nil {
            timestamp = fileModificationDate(of: url, fileManager: fileManager)
        }

        return makeRecord(
            agent: .codex,
            cwd: cwd,
            sessionID: sessionID ?? resumeID,
            resumeID: resumeID,
            timestamp: timestamp,
            title: title,
            aiTitle: nil,
            logPath: url.path,
            isRootThread: isRootThread
        )
    }

    /// Parse one agy conversation's transcript,
    /// `<root>/brain/<id>/.system_generated/logs/transcript_full.jsonl`, or nil
    /// if unreadable. The first USER_EXPLICIT input (unwrapped from
    /// `<USER_REQUEST>`) is the title and the first `created_at` the time. The
    /// transcript has no cwd, so it, agy's own title, and a subagent's parent
    /// come from the conversation index (`AgySessionLog.summary`).
    static func parseAgyTranscript(at url: URL, fileManager: FileManager = .default) -> SessionRecord? {
        let conversationDir = url.deletingLastPathComponent()   // logs
            .deletingLastPathComponent()                        // .system_generated
            .deletingLastPathComponent()                        // <id>
        let conversationID = conversationDir.lastPathComponent
        let root = conversationDir.deletingLastPathComponent().deletingLastPathComponent()
        var timestamp: Date?
        var title: String?

        let opened = forEachRecord(at: url) { step in
            if timestamp == nil { timestamp = parseTimestamp(step["created_at"]) }
            // USER_EXPLICIT is typed; other sources are injected.
            if title == nil, step["type"] as? String == "USER_INPUT",
               step["source"] as? String == "USER_EXPLICIT" {
                let candidate = collapse(AgySessionLog.userText(step["content"] as? String ?? ""))
                if !isWrapper(candidate) { title = candidate }
            }
            return !(timestamp != nil && title != nil)
        }
        guard opened else { return nil }
        if timestamp == nil {
            timestamp = fileModificationDate(of: url, fileManager: fileManager)
        }

        let summary = AgySessionLog.summary(root: root, conversationID: conversationID)
        // A subagent's conversation joins its parent's session, so
        // dedupeSessions keeps the parent's row.
        let parent = summary?.parent ?? ""
        let agentTitle = summary?.title ?? ""
        return makeRecord(
            agent: .agy,
            // A sandboxed pane's, whose folder is kept for its workspace.
            cwd: summary?.cwd ?? SandboxAgy.workspace(of: url.path).flatMap { $0.isEmpty ? nil : $0 },
            sessionID: parent.isEmpty ? conversationID : parent,
            resumeID: conversationID,
            timestamp: timestamp,
            title: title,
            aiTitle: agentTitle.isEmpty ? nil : agentTitle,
            logPath: url.path,
            isRootThread: parent.isEmpty
        )
    }

    /// Parse one Pi session, `<root>/--<encoded-cwd>--/<timestamp>_<id>.jsonl`,
    /// or nil if unreadable. The opening `session` record carries the id, cwd and
    /// start time; the first `message` with role `user` is the title. A name set
    /// with `/name` or `--name` arrives as a `session_info` record, possibly late
    /// and more than once, so the last one wins and plays the role of Claude's
    /// `aiTitle`.
    static func parsePiSession(at url: URL, fileManager: FileManager = .default) -> SessionRecord? {
        var sessionID: String?
        var cwd: String?
        var timestamp: Date?
        var title: String?
        var name: String?

        let opened = forEachRecord(at: url) { record in
            let type = record["type"] as? String
            if type == "session" {
                if sessionID == nil, let value = record["id"] as? String, !value.isEmpty { sessionID = value }
                if cwd == nil, let value = record["cwd"] as? String { cwd = value }
            }
            if timestamp == nil {
                timestamp = parseTimestamp(record["timestamp"])
            }
            if type == "session_info", let raw = record["name"] as? String {
                let collapsed = collapse(raw)
                name = collapsed.isEmpty ? nil : collapsed
            }
            if title == nil, type == "message", let message = record["message"] as? [String: Any],
               message["role"] as? String == "user" {
                let candidate = collapse(textFromContent(message["content"]))
                if !candidate.isEmpty, !isWrapper(candidate) {
                    title = candidate
                }
            }
            return true   // read the whole window: a session_info name can come last.
        }
        guard opened else { return nil }

        // Fall back to the id in the filename (<timestamp>_<id>.jsonl).
        let stem = url.deletingPathExtension().lastPathComponent
        let resumeID = sessionID ?? stem.split(separator: "_").last.map(String.init) ?? stem
        if timestamp == nil {
            timestamp = fileModificationDate(of: url, fileManager: fileManager)
        }

        return makeRecord(
            agent: .pi,
            cwd: cwd,
            sessionID: resumeID,
            resumeID: resumeID,
            timestamp: timestamp,
            title: title,
            aiTitle: name,
            logPath: url.path
        )
    }

    /// One discovered log file paired with the agent that wrote it, so callers
    /// can decide *whether* to parse it (e.g. the incremental cache compares
    /// mtimes) before dispatching to the right parser.
    nonisolated struct DiscoveredLog: Sendable, Equatable {
        let url: URL
        let agent: SessionAgent
    }

    /// Scan a Claude projects root and a Codex sessions root into a combined
    /// list of records. Roots are explicit `URL`s so tests can point at a
    /// fixture tree; missing roots contribute nothing.
    static func scan(
        claudeProjectsRoot: URL,
        codexSessionsRoot: URL,
        agyRoot: URL? = nil,
        agySandboxes: [URL] = [],
        piSessionsRoot: URL? = nil,
        fileManager: FileManager = .default
    ) -> [SessionRecord] {
        discoverLogs(
            claudeProjectsRoot: claudeProjectsRoot,
            codexSessionsRoot: codexSessionsRoot,
            agyRoot: agyRoot,
            agySandboxes: agySandboxes,
            piSessionsRoot: piSessionsRoot,
            fileManager: fileManager
        ).compactMap { parse($0, fileManager: fileManager) }
    }

    /// Enumerate every Claude + Codex log file under the two roots without
    /// parsing them. Split out from `scan` so the cache can stat each file and
    /// re-parse only the ones whose mtime changed. Order is Claude-then-Codex,
    /// matching the pre-split `scan`, then every agy conversation under
    /// `agyRoot` (`~/.gemini/antigravity-cli`) when one is given,
    /// the same for the folders of sandboxed panes, `agySandboxes`, then every Pi
    /// session under `piSessionsRoot` (`~/.pi/agent/sessions`) when one is given.
    static func discoverLogs(
        claudeProjectsRoot: URL,
        codexSessionsRoot: URL,
        agyRoot: URL? = nil,
        agySandboxes: [URL] = [],
        piSessionsRoot: URL? = nil,
        fileManager: FileManager = .default
    ) -> [DiscoveredLog] {
        var logs: [DiscoveredLog] = []
        logs += discoverClaudeLogs(claudeProjectsRoot, fileManager: fileManager)
            .map { DiscoveredLog(url: $0, agent: .claude) }
        logs += discoverCodexLogs(codexSessionsRoot, fileManager: fileManager)
            .map { DiscoveredLog(url: $0, agent: .codex) }
        if let agyRoot {
            // It has links to sandboxed panes' while none runs: those are read where they are.
            logs += discoverAgyLogs(agyRoot, fileManager: fileManager)
                .filter { SandboxAgy.workspace(of: Sandbox.realPath($0.path)) == nil }
                .map { DiscoveredLog(url: $0, agent: .agy) }
        }
        for root in agySandboxes {
            logs += discoverAgyLogs(root, fileManager: fileManager)
                .filter { SandboxAgy.isPlainFile($0.path) }
                .map { DiscoveredLog(url: $0, agent: .agy) }
        }
        if let piSessionsRoot {
            // Same layout as Claude's: one folder per working directory, one
            // jsonl per session.
            logs += discoverClaudeLogs(piSessionsRoot, fileManager: fileManager)
                .map { DiscoveredLog(url: $0, agent: .pi) }
        }
        return logs
    }

    /// Parse a single discovered log with the parser its agent demands.
    static func parse(_ log: DiscoveredLog, fileManager: FileManager = .default) -> SessionRecord? {
        switch log.agent {
        case .claude: return parseClaudeSession(at: log.url, fileManager: fileManager)
        case .codex: return parseCodexRollout(at: log.url, fileManager: fileManager)
        case .agy: return parseAgyTranscript(at: log.url, fileManager: fileManager)
        case .pi: return parsePiSession(at: log.url, fileManager: fileManager)
        }
    }

    /// Convenience that scans the real `~/.claude/projects` and
    /// `~/.codex/sessions` roots.
    static func scanDefaultRoots(fileManager: FileManager = .default) -> [SessionRecord] {
        let home = fileManager.homeDirectoryForCurrentUser
        return scan(
            claudeProjectsRoot: home.appendingPathComponent(".claude/projects"),
            codexSessionsRoot: home.appendingPathComponent(".codex/sessions"),
            agyRoot: home.appendingPathComponent(".gemini/antigravity-cli"),
            agySandboxes: SandboxAgy.folders(home: home.path).map { URL(fileURLWithPath: $0) },
            piSessionsRoot: home.appendingPathComponent(".pi/agent/sessions"),
            fileManager: fileManager
        )
    }

    // MARK: - Directory walking

    private static func discoverClaudeLogs(_ root: URL, fileManager: FileManager) -> [URL] {
        guard let projectDirs = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        var urls: [URL] = []
        for project in projectDirs {
            guard (try? project.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let files = try? fileManager.contentsOfDirectory(
                      at: project, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                  ) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                urls.append(file)
            }
        }
        return urls
    }

    /// The transcript sits under a hidden directory, so it is named outright
    /// rather than listed.
    private static func discoverAgyLogs(_ root: URL, fileManager: FileManager) -> [URL] {
        guard let ids = try? fileManager.contentsOfDirectory(
            atPath: root.appendingPathComponent("brain").path
        ) else { return [] }
        return ids.sorted().filter { !$0.hasPrefix(".") }.compactMap { id in
            let url = AgySessionLog.transcriptURL(root: root, conversationID: id)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { return nil }
            return url
        }
    }

    private static func discoverCodexLogs(_ root: URL, fileManager: FileManager) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }

        var urls: [URL] = []
        for case let file as URL in enumerator {
            let name = file.lastPathComponent
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { continue }
            urls.append(file)
        }
        return urls
    }

    // MARK: - Record assembly

    private static func makeRecord(
        agent: SessionAgent,
        cwd: String?,
        sessionID: String,
        resumeID: String,
        timestamp: Date?,
        title: String?,
        aiTitle: String?,
        logPath: String,
        isRootThread: Bool = true
    ) -> SessionRecord {
        let verb: String
        switch agent {
        case .claude: verb = "claude --resume"
        case .codex: verb = "codex resume"
        case .agy: verb = "agy --conversation"
        case .pi: verb = "pi --session"
        }
        let resumeCommand: String
        if let cwd, !cwd.isEmpty {
            resumeCommand = "cd \(cwd) && \(verb) \(resumeID)"
        } else {
            // cwd unknown (unrecoverable): the user must cd there themselves.
            resumeCommand = "\(verb) \(resumeID)"
        }
        let url = URL(fileURLWithPath: logPath)
        let last = lastPrompt(at: url, agent: agent)
        return SessionRecord(
            agent: agent,
            cwd: cwd,
            repo: repo(from: cwd),
            sessionID: sessionID,
            resumeID: resumeID,
            timestamp: timestamp,
            title: String((title ?? "(no prompt found)").prefix(100)),
            aiTitle: aiTitle,
            resumeCommand: resumeCommand,
            logPath: logPath,
            isRootThread: isRootThread,
            lastPrompt: last.map { String($0.text.prefix(300)) },
            lastActivity: last?.date ?? fileModificationDate(of: url, fileManager: .default)
        )
    }

    // MARK: - Last prompt

    /// The last thing the person asked, and when, read backward from the end of
    /// the log a chunk at a time.
    private static func lastPrompt(at url: URL, agent: SessionAgent) -> (text: String, date: Date?)? {
        // Cheap test that spares most lines a JSON parse.
        let marker = Data((agent == .agy ? "USER_EXPLICIT" : "user").utf8)
        let queuedMarker = Data("queued_command".utf8)
        var found: (text: String, date: Date?)?
        forEachLineFromEnd(at: url, maxBytes: maxTailBytes) { line in
            guard line.range(of: marker) != nil || line.range(of: queuedMarker) != nil,
                  let record = jsonObject(from: line),
                  let text = typedPrompt(in: record, agent: agent) else { return true }
            found = (collapse(text), date(of: record))
            return false
        }
        return found
    }

    /// Hands a log's lines to `handle`, last line first, until it returns false
    /// or `maxBytes` have been read. Lines past `maxBytesPerLine` are skipped.
    static func forEachLineFromEnd(at url: URL, maxBytes: Int, _ handle: (Data) -> Bool) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return }
        let floor = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        var offset = size
        // The start of a line whose beginning is in an earlier chunk.
        var carry = Data()

        while offset > floor {
            let start = max(floor, offset > UInt64(tailChunkBytes) ? offset - UInt64(tailChunkBytes) : 0)
            let goOn = autoreleasepool { () -> Bool in
                guard (try? file.seek(toOffset: start)) != nil,
                      let chunk = try? file.read(upToCount: Int(offset - start)), !chunk.isEmpty
                else { return false }
                var lines = (chunk + carry).split(separator: 0x0A, omittingEmptySubsequences: false)
                // The first line is whole only at the start of the file.
                carry = start > 0 ? Data(lines.removeFirst()) : Data()
                for line in lines.reversed() where line.count <= maxBytesPerLine {
                    if !handle(line) { return false }
                }
                return true
            }
            guard goOn else { return }
            offset = start
        }
    }

    /// What a log record says the person typed, line breaks kept, or nil when
    /// the record is something else (or an injected wrapper).
    static func typedPrompt(in record: [String: Any], agent: SessionAgent) -> String? {
        let text = humanPrompt(in: record, agent: agent)
        let collapsed = collapse(text)
        guard !isWrapper(collapsed), !collapsed.hasPrefix("# AGENTS.md instructions") else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func date(of record: [String: Any]) -> Date? {
        parseTimestamp(record["timestamp"] ?? record["created_at"])
    }

    /// The text a log record says the person typed, or "" when the
    /// record is something else (a tool result, a skill body, a subagent's turn).
    private static func humanPrompt(in record: [String: Any], agent: SessionAgent) -> String {
        var text = ""
        switch agent {
        case .claude:
            // A prompt typed while Claude works is logged as a queued_command
            // attachment instead of a user record.
            let attachment = record["attachment"] as? [String: Any]
            let source = attachment ?? record
            let origin = (source["origin"] as? [String: Any])?["kind"] as? String
            guard source["isMeta"] as? Bool != true,
                  record["isSidechain"] as? Bool != true,
                  origin == nil || origin == "human" else { return "" }
            if let attachment {
                guard attachment["type"] as? String == "queued_command",
                      attachment["commandMode"] as? String == "prompt" else { return "" }
                text = textFromContent(attachment["prompt"])
            } else if record["type"] as? String == "user",
                      let message = record["message"] as? [String: Any],
                      message["role"] as? String == "user" {
                let parts = message["content"] as? [[String: Any]] ?? []
                guard !parts.contains(where: { $0["type"] as? String == "tool_result" }) else { return "" }
                text = textFromContent(message["content"])
            }
        case .codex:
            guard let payload = record["payload"] as? [String: Any] else { return "" }
            if payload["type"] as? String == "message", payload["role"] as? String == "user" {
                text = textFromContent(payload["content"])
            } else if payload["type"] as? String == "user_message" {
                text = payload["message"] as? String ?? ""
            }
        case .agy:
            if record["type"] as? String == "USER_INPUT", record["source"] as? String == "USER_EXPLICIT" {
                text = AgySessionLog.userText(record["content"] as? String ?? "")
            }
        case .pi:
            if record["type"] as? String == "message", let message = record["message"] as? [String: Any],
               message["role"] as? String == "user" {
                text = textFromContent(message["content"])
            }
        }
        // Pasted text and images arrive in tags of their own, which would make
        // the prompt look like a wrapper.
        return text.replacingOccurrences(
            of: #"</?(pasted_content|image)\b[^>]*>"#, with: " ", options: .regularExpression
        )
    }

    // MARK: - Parsing helpers

    /// Collapse all whitespace/newlines to single spaces and strip.
    private static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// True if the candidate title text is injected noise, not a human prompt.
    private static func isWrapper(_ text: String) -> Bool {
        if text.isEmpty { return true }
        if text.hasPrefix("<") { return true }
        return wrapperPrefixes.contains { text.hasPrefix($0) }
    }

    /// Pull human-authored text out of a message `content` field. Handles both
    /// a bare string and a list of parts; only text-bearing parts (`text` for
    /// Claude, `input_text` for Codex) contribute, so tool results, tool uses,
    /// and images never become a title.
    private static func textFromContent(_ content: Any?) -> String {
        if let string = content as? String {
            return string
        }
        if let parts = content as? [Any] {
            var pieces: [String] = []
            for part in parts {
                guard let part = part as? [String: Any] else { continue }
                let type = part["type"] as? String
                if type == "text" || type == "input_text", let text = part["text"] as? String {
                    pieces.append(text)
                }
            }
            return pieces.joined(separator: "\n")
        }
        return ""
    }

    /// Parse an ISO8601 timestamp (accepting a trailing `Z` and optional
    /// fractional seconds) into a `Date`.
    private static func parseTimestamp(_ value: Any?) -> Date? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: trimmed) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }

    /// Last path component of `cwd` (trailing slashes trimmed), or nil.
    private static func repo(from cwd: String?) -> String? {
        guard var trimmed = cwd else { return nil }
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.split(separator: "/").last.map(String.init)
    }

    private static func fileModificationDate(of url: URL, fileManager: FileManager) -> Date? {
        (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    /// Stream a jsonl file's top-level objects through `handle`, newest line
    /// last, stopping at `maxLinesPerFile` or when `handle` returns false.
    /// Returns false only when the file can't be opened.
    ///
    /// Each record is handed over and then dropped, so a scan holds one record
    /// at a time rather than 2,000 of them: the caller folds what it needs into
    /// a few fields. Reading is chunked and capped per line as well as per
    /// file (`maxBytesPerLine`), so a live 400 MB transcript — or one written
    /// as a single record — costs a bounded read, not its own size in memory.
    /// A scan walks every session log on the machine, which is what makes the
    /// difference between a scan and an out-of-memory scan.
    ///
    /// Blank and malformed lines are skipped without throwing, and so is any
    /// record too long for the ceiling: a record cut in half parses as garbage
    /// at best and as a misleading half-record at worst.
    private static func forEachRecord(at url: URL, _ handle: ([String: Any]) -> Bool) -> Bool {
        var seen = 0
        return TranscriptLineReader.forEachLine(
            inFileAt: url.path,
            maxLineBytes: maxBytesPerLine
        ) { line, _, wasTruncated in
            seen += 1
            if !wasTruncated, let object = jsonObject(from: line), !handle(object) {
                return false
            }
            return seen < maxLinesPerFile
        }
    }

    /// One jsonl line's bytes into a top-level object, or nil when the line is
    /// blank or malformed. Whitespace-only lines are skipped without a parse
    /// attempt, matching the old string-trimming read. Shared with
    /// `SessionBodyText`, which streams the same files for deep search.
    static func jsonObject(from line: Data) -> [String: Any]? {
        let trimmed = trimmingASCIIWhitespace(line)
        guard !trimmed.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: trimmed) as? [String: Any]
    }

    /// Strip leading/trailing spaces, tabs, and carriage returns from a line's
    /// bytes (a CRLF file leaves a `\r` behind after the newline split).
    static func trimmingASCIIWhitespace(_ data: Data) -> Data {
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D || $0 == 0x0A }
        guard let first = data.firstIndex(where: { !isSpace($0) }),
              let last = data.lastIndex(where: { !isSpace($0) })
        else { return Data() }
        return data.subdata(in: first..<(last + 1))
    }
}
