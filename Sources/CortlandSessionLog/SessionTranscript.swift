import CortlandTelemetryCore
import Foundation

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
/// `discussion` reads the same logs for a queue's new lead. Extraction is uncapped — the whole point is
/// to read the entire session.
public enum SessionTranscript {
    /// Who authored a turn. `tool` is the agent invoking a command (the command
    /// itself, never its output).
    public enum Role: Sendable {
        case user
        case assistant
        case tool
    }

    /// One rendered conversation turn: a role and its display text, with case and
    /// internal line breaks intact.
    public struct Turn: Sendable {
        public let role: Role
        public let text: String
        /// Set by `tail` and `discussion` only.
        public var date: Date?

        public init(role: Role, text: String, date: Date? = nil) {
            self.role = role
            self.text = text
            self.date = date
        }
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
    public static func turns(at url: URL, until isEnough: (([Turn]) -> Bool)? = nil) -> [Turn] {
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

    // MARK: - Per-line extraction

    /// What one record of a log says, as `turns` has it.
    public static func turns(in record: [String: Any]) -> [Turn] { turns(in: record, whole: false) }

    /// - Parameter whole: for a new lead (`discussion`), not the preview.
    private static func turns(in record: [String: Any], whole: Bool) -> [Turn] {
        var found: [Turn] = []
        if AgySessionLog.isStep(record) {
            let text = AgySessionLog.stepText(record)
            addProse(text.user, role: .user, whole: whole, into: &found)
            addProse(text.assistant, role: .assistant, whole: whole, into: &found)
            for tool in text.tools { addTool(tool, into: &found) }
        } else {
            appendTurns(from: record, whole: whole, into: &found)
        }
        return found
    }

    private static func appendTurns(from object: [String: Any], whole: Bool = false, into turns: inout [Turn]) {
        let type = object["type"] as? String

        // Claude: user/assistant turns carry a `message` dict with `content`.
        if type == "user" || type == "assistant",
           let message = object["message"] as? [String: Any] {
            let role: Role = type == "user" ? .user : .assistant
            collectContent(message["content"], role: role, whole: whole, into: &turns)
            return
        }

        // Pi: `message` records; only user and assistant roles are prose
        // (toolResult, bashExecution and system are output/noise).
        if type == "message", let message = object["message"] as? [String: Any] {
            switch message["role"] as? String {
            case "user": collectContent(message["content"], role: .user, whole: whole, into: &turns)
            case "assistant": collectContent(message["content"], role: .assistant, whole: whole, into: &turns)
            default: break
            }
            return
        }

        // Codex: everything hangs off a `payload`, keyed by its own type.
        if let payload = object["payload"] as? [String: Any] {
            switch payload["type"] as? String {
            case "user_message":
                if let message = payload["message"] as? String { addProse(message, role: .user, whole: whole, into: &turns) }
            case "agent_message":
                if let message = payload["message"] as? String { addProse(message, role: .assistant, whole: whole, into: &turns) }
            case "message":
                let role: Role = (payload["role"] as? String == "assistant") ? .assistant : .user
                collectContent(payload["content"], role: role, whole: whole, into: &turns)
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
    private static func collectContent(_ content: Any?, role: Role, whole: Bool, into turns: inout [Turn]) {
        if let string = content as? String {
            addProse(string, role: role, whole: whole, into: &turns)
            return
        }
        guard let parts = content as? [Any] else { return }
        for part in parts {
            guard let part = part as? [String: Any] else { continue }
            switch part["type"] as? String {
            case "text", "input_text":
                if let text = part["text"] as? String { addProse(text, role: role, whole: whole, into: &turns) }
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
    /// opens on the real conversation. A new lead's text (`whole`) keeps those
    /// that are part of what was said.
    private static func addProse(_ raw: String, role: Role, whole: Bool = false, into turns: inout [Turn]) {
        if role == .user, isWrapper(raw), !(whole && isMessage(raw)) { return }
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

    /// Messages that start like a wrapper but are part of what was said: a
    /// worker's question or a reviewer's verdict, and what the person pasted.
    private static func isMessage(_ text: String) -> Bool {
        text.range(of: #"^\s*<(cortland|\\?pasted_content)\b"#, options: .regularExpression) != nil
    }

    // MARK: - A new lead's text

    /// What was said in a conversation, in order, for a queue's new lead: with
    /// the messages sent while the agent was busy, workers' questions and pasted
    /// text, which the preview leaves out, and without tool calls, subagents'
    /// lines, text Claude put in itself, and its summary of what's all here.
    public static func discussion(at url: URL) -> [Turn] {
        // By record: agy may write a step again, and its latest sighting counts.
        var said: [[Turn]] = []
        var steps: [Int: Int] = [:]
        TranscriptLineReader.forEachLine(inFileAt: url.path) { line in
            autoreleasepool {
                // Decoded lossily, as `turns` does.
                guard let record = SessionLogScanner.jsonObject(from: Data(String(decoding: line, as: UTF8.self).utf8)),
                      !["isSidechain", "isMeta", "isCompactSummary"].contains(where: { record[$0] as? Bool == true })
                else { return }
                let payload = record["payload"] as? [String: Any]
                var found: [Turn] = []
                if record["type"] as? String == "attachment" {
                    // Sent while Claude was working: logged as this alone.
                    guard let attachment = record["attachment"] as? [String: Any],
                          attachment["type"] as? String == "queued_command", attachment["isMeta"] as? Bool != true else { return }
                    collectContent(attachment["prompt"], role: .user, whole: true, into: &found)
                } else if payload?["role"] as? String != "developer" {
                    found = turns(in: record, whole: true)
                }
                found.removeAll { $0.role == .tool }
                let date = found.isEmpty ? nil : SessionLogScanner.date(of: record)
                for i in found.indices { found[i].date = date }
                if AgySessionLog.isStep(record), let step = (record["step_index"] as? NSNumber)?.intValue {
                    if let slot = steps[step] {
                        said[slot] = found
                        return
                    }
                    steps[step] = said.count
                    said.append(found)
                    return
                }
                // Codex logs each prompt twice, on two channels.
                if payload != nil, let last = said.last?.last, last.role == .user {
                    found.removeAll { $0.role == .user && $0.text == last.text }
                }
                if !found.isEmpty { said.append(found) }
            }
        }
        return said.flatMap { $0 }
    }

    /// The turns as the text a new lead reads.
    public static func discussionText(_ turns: [Turn], agent: SessionAgent) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = " · yyyy-MM-dd HH:mm 'UTC'"
        let name = switch agent {
        case .claude: "Claude"
        case .codex: "Codex"
        case .agy: "Antigravity"
        case .pi: "Pi"
        }
        return turns.map { turn in
            let who = turn.role == .assistant ? name : turn.text.hasPrefix("<cortland") ? "Cortland" : "The person"
            return "## \(who)\(turn.date.map(format.string(from:)) ?? "")\n\n\(turn.text)\n\n"
        }.joined()
    }

    /// `text` with its middle left out when it's over `first` + `last` characters.
    public static func cutMiddle(_ text: String, first: Int, last: Int) -> String {
        let out = text.count - first - last
        guard out > 0 else { return text }
        return text.prefix(first) + "\n\n[… \(out) characters left out here …]\n\n" + text.suffix(last)
    }
}
