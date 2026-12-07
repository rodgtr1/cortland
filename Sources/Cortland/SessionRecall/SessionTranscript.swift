import Foundation
import CortlandTelemetryCore

/// Extracts a session log into an ordered, *display-oriented* transcript for the
/// read-only Session Recall preview ("see what was said without resuming it").
///
/// Where `SessionBodyText` flattens and lowercases every message into a search
/// blob, this preserves case and internal line breaks and keeps turns separate,
/// ordered, and role-tagged so the preview can render them like a conversation.
/// It shares the scanner's jsonl-reading approach (lossy UTF-8, skip malformed
/// lines) and the same "which fields carry human/agent prose vs. tool output"
/// judgement:
/// - INCLUDE: Claude `user`/`assistant` message text; Codex
///   `event_msg/user_message` + `agent_message`, `response_item/message`; and
///   the *command* of a tool/function call.
/// - EXCLUDE: all tool *outputs/results* — a preview of the conversation, not of
///   the command output that scrolled past.
///
/// A `nonisolated enum` of static methods (matching `SessionBodyText` /
/// `SessionLogScanner`) so it can parse off the main thread despite the module's
/// `@MainActor` default isolation. Extraction is uncapped — the whole point is
/// to read the entire session.
nonisolated enum SessionTranscript {
    /// Who authored a turn. `tool` is the agent invoking a command (the command
    /// itself, never its output).
    enum Role: Sendable {
        case user
        case assistant
        case tool
    }

    /// One rendered conversation turn: a role and its display text, with case and
    /// internal line breaks intact.
    struct Turn: Sendable {
        let role: Role
        let text: String
        /// Set by `tail` only.
        var date: Date?
    }

    /// Prefixes that mark an injected wrapper / continuation payload rather than a
    /// real human prompt. Kept in sync with `SessionLogScanner.wrapperPrefixes`
    /// (which is private) so the transcript starts at the real conversation, not
    /// at a resumed-session banner.
    private static let wrapperPrefixes = [
        "The following is the Codex agent history",
        "Caveat:",
        "[Request interrupted",
        "This session is being continued from a previous",
    ]

    /// Read a log file into ordered turns. Returns an empty array when the file
    /// can't be read; malformed jsonl lines are skipped without throwing. No cap,
    /// unless `isEnough` says the turns so far are all the caller needs: reading
    /// stops there, so a caller after the opening exchange doesn't read (or
    /// hold) the rest of a long log. The file is streamed a line at a time.
    static func turns(at url: URL, until isEnough: (([Turn]) -> Bool)? = nil) -> [Turn] {
        var turns: [Turn] = []
        // An agy transcript is all steps; they're emitted at the end, once
        // each step's latest sighting is known.
        var agySteps = AgySessionLog.LatestSteps()
        var sawStep = false
        func withSteps(_ turns: [Turn]) -> [Turn] {
            var all = turns
            for text in agySteps.texts {
                addProse(text.user, role: .user, into: &all)
                addProse(text.assistant, role: .assistant, into: &all)
                for tool in text.tools { addTool(tool, into: &all) }
            }
            return all
        }
        let opened = TranscriptLineReader.forEachLine(inFileAt: url.path) { line in
            // Decode lossily (invalid UTF-8 -> U+FFFD), matching the scanner's read.
            let trimmed = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any]
            else { return true }
            if AgySessionLog.isStep(object) {
                agySteps.add(object)
                sawStep = true
            } else {
                appendTurns(from: object, into: &turns)
            }
            guard let isEnough else { return true }
            return !isEnough(sawStep ? withSteps(turns) : turns)
        }
        guard opened else { return [] }
        return withSteps(turns)
    }

    /// A session's last few exchanges, oldest first: each thing the person
    /// asked and the last thing the agent said to it, with no tool calls. Reads
    /// back from the end of the log (at most 64 MiB) until it has them. Text
    /// past `maxChars` is cut with an ellipsis.
    static func tail(at url: URL, agent: SessionAgent, exchanges: Int = 4, maxChars: Int = 1000) -> [Turn] {
        func capped(_ text: String) -> String {
            guard text.count > maxChars else { return text }
            return text.prefix(maxChars).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        // Tool output is most of a log, and none of it is shown.
        let toolOutput = [Data("\"tool_result\"".utf8), Data("\"function_call_output\"".utf8)]
        var newestFirst: [Turn] = []
        var agySteps = Set<Int>()
        var prompts = 0
        SessionLogScanner.forEachLineFromEnd(at: url, maxBytes: 64 << 20) { line in
            if toolOutput.contains(where: { line.range(of: $0) != nil }) { return true }
            let decoded = Data(String(decoding: line, as: UTF8.self).utf8)
            guard let record = SessionLogScanner.jsonObject(from: decoded) else { return true }
            // agy may log a step again; the last sighting, met first here, counts.
            if let step = (record["step_index"] as? NSNumber)?.intValue, !agySteps.insert(step).inserted { return true }

            if let prompt = SessionLogScanner.typedPrompt(in: record, agent: agent) {
                let text = capped(prompt)
                // Codex logs each prompt twice, on two channels.
                if agent == .codex, newestFirst.last?.role == .user, newestFirst.last?.text == text { return true }
                newestFirst.append(Turn(role: .user, text: text, date: SessionLogScanner.date(of: record)))
                prompts += 1
                return prompts < exchanges
            }
            // An agent says many things on its way to an answer; the last one
            // before the next prompt is the one to show.
            if newestFirst.last?.role == .assistant || record["isSidechain"] as? Bool == true { return true }
            var found: [Turn] = []
            if AgySessionLog.isStep(record) {
                addProse(AgySessionLog.stepText(record).assistant, role: .assistant, into: &found)
            } else {
                appendTurns(from: record, into: &found)
            }
            let said = found.filter { $0.role == .assistant }.map(\.text)
            if !said.isEmpty {
                let text = capped(said.joined(separator: "\n\n"))
                newestFirst.append(Turn(role: .assistant, text: text, date: SessionLogScanner.date(of: record)))
            }
            return true
        }
        return newestFirst.reversed()
    }

    // MARK: - Per-line extraction

    private static func appendTurns(from object: [String: Any], into turns: inout [Turn]) {
        let type = object["type"] as? String

        // Claude: user/assistant turns carry a `message` dict with `content`.
        if type == "user" || type == "assistant",
           let message = object["message"] as? [String: Any] {
            let role: Role = type == "user" ? .user : .assistant
            collectContent(message["content"], role: role, into: &turns)
            return
        }

        // Pi: `message` records; only user and assistant roles are prose
        // (toolResult, bashExecution and system are output/noise).
        if type == "message", let message = object["message"] as? [String: Any] {
            switch message["role"] as? String {
            case "user": collectContent(message["content"], role: .user, into: &turns)
            case "assistant": collectContent(message["content"], role: .assistant, into: &turns)
            default: break
            }
            return
        }

        // Codex: everything hangs off a `payload`, keyed by its own type.
        if let payload = object["payload"] as? [String: Any] {
            switch payload["type"] as? String {
            case "user_message":
                if let message = payload["message"] as? String { addProse(message, role: .user, into: &turns) }
            case "agent_message":
                if let message = payload["message"] as? String { addProse(message, role: .assistant, into: &turns) }
            case "message":
                let role: Role = (payload["role"] as? String == "assistant") ? .assistant : .user
                collectContent(payload["content"], role: role, into: &turns)
            case "function_call":
                addFunctionCall(payload, into: &turns)
            default:
                break   // function_call_output, token_count, etc. — output/noise.
            }
        }
    }

    /// Pull turns out of a message `content` field (bare string or a list of
    /// parts). Only prose parts (`text`/`input_text`) and tool-call *inputs*
    /// (`tool_use`) contribute; `tool_result`, images and thinking are skipped so
    /// command output and internal reasoning never reach the preview.
    private static func collectContent(_ content: Any?, role: Role, into turns: inout [Turn]) {
        if let string = content as? String {
            addProse(string, role: role, into: &turns)
            return
        }
        guard let parts = content as? [Any] else { return }
        for part in parts {
            guard let part = part as? [String: Any] else { continue }
            switch part["type"] as? String {
            case "text", "input_text":
                if let text = part["text"] as? String { addProse(text, role: role, into: &turns) }
            case "tool_use":
                if let input = part["input"] as? [String: Any] { addToolUse(input, into: &turns) }
            case "toolCall":
                // Pi's tool call carries its input as `arguments`.
                if let input = part["arguments"] as? [String: Any] { addToolUse(input, into: &turns) }
            default:
                break   // tool_result, image, thinking, etc. — skipped.
            }
        }
    }

    /// The *command* a Claude tool call invoked (and its description), never the
    /// output. Covers the shell shape (`command` as a string or an argv array).
    private static func addToolUse(_ input: [String: Any], into turns: inout [Turn]) {
        var pieces: [String] = []
        if let command = input["command"] as? String {
            pieces.append(command)
        } else if let argv = input["command"] as? [Any] {
            pieces.append(argv.compactMap { $0 as? String }.joined(separator: " "))
        }
        if let description = input["description"] as? String { pieces.append(description) }
        addTool(pieces.joined(separator: "\n"), into: &turns)
    }

    /// The Codex function call: the tool name plus its arguments (the command),
    /// never the call output.
    private static func addFunctionCall(_ payload: [String: Any], into turns: inout [Turn]) {
        var pieces: [String] = []
        if let name = payload["name"] as? String { pieces.append(name) }
        if let arguments = payload["arguments"] as? String { pieces.append(arguments) }
        addTool(pieces.joined(separator: " "), into: &turns)
    }

    // MARK: - Turn assembly

    /// Append a prose turn, preserving case and internal line breaks but trimming
    /// surrounding whitespace. Empty turns are skipped; a user turn that is an
    /// injected wrapper (`<…>`, continuation banner) is dropped so the preview
    /// opens on the real conversation.
    private static func addProse(_ raw: String, role: Role, into turns: inout [Turn]) {
        if role == .user, isWrapper(raw) { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return }
        turns.append(Turn(role: role, text: text))
    }

    /// Append a tool turn (a command), trimming surrounding whitespace and
    /// skipping empties.
    private static func addTool(_ raw: String, into turns: inout [Turn]) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return }
        turns.append(Turn(role: .tool, text: text))
    }

    /// True if the candidate user text is injected noise, not a human prompt.
    /// Compared against the whitespace-collapsed text, case-sensitively, matching
    /// `SessionLogScanner.isWrapper`.
    private static func isWrapper(_ text: String) -> Bool {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if collapsed.isEmpty { return true }
        if collapsed.hasPrefix("<") { return true }
        return wrapperPrefixes.contains { collapsed.hasPrefix($0) }
    }
}
