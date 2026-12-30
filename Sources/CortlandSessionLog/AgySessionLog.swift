import CortlandCore
import Foundation
import SQLite3

/// What Session Recall reads from agy's (Antigravity CLI's) own files, under
/// `~/.gemini/antigravity-cli` (protocol §7.5). A conversation's transcript is
/// `brain/<id>/.system_generated/logs/transcript_full.jsonl`, a line per step;
/// its cwd, agy's own title, and a subagent's parent live in
/// `conversation_summaries.db`, which agy writes and Cortland only reads.
public enum AgySessionLog {
    /// The transcript of conversation `id` under `root`.
    public static func transcriptURL(root: URL, conversationID id: String) -> URL {
        root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript_full.jsonl")
    }

    /// The root it's under.
    public static func root(ofTranscript url: URL) -> URL {
        (0..<5).reduce(url) { url, _ in url.deletingLastPathComponent() }
    }

    /// True for a line of an agy transcript (a step), whose shape is unlike
    /// Claude's and Codex's: a top-level `type` beside a `step_index`.
    public static func isStep(_ object: [String: Any]) -> Bool {
        object["step_index"] != nil
    }

    /// agy may write a step again as its status moves on (RUNNING, then
    /// DONE); each `step_index` counts once, as its latest sighting, in the
    /// order steps first appeared (as `AgyTranscriptParser` counts them). A
    /// step without an index counts every time.
    public struct LatestSteps {
        public private(set) var texts: [StepText] = []
        private var slots: [Int: Int] = [:]

        public init() {}

        public mutating func add(_ step: [String: Any]) {
            let text = AgySessionLog.stepText(step)
            if let index = (step["step_index"] as? NSNumber)?.intValue {
                if let slot = slots[index] {
                    texts[slot] = text
                    return
                }
                slots[index] = texts.count
            }
            texts.append(text)
        }
    }

    /// What the person typed in a USER_INPUT step: agy wraps it as
    /// `<USER_REQUEST>…</USER_REQUEST>` followed by metadata blocks, so this is
    /// the text between those tags, or the whole content when they're missing.
    public static func userText(_ content: String) -> String {
        guard let open = content.range(of: "<USER_REQUEST>") else { return content }
        let rest = content[open.upperBound...]
        guard let close = rest.range(of: "</USER_REQUEST>") else { return String(rest) }
        return String(rest[..<close.lowerBound])
    }

    /// What a step adds to search and the preview, by role: the typed prompt
    /// (USER_EXPLICIT input only), the model's reply, and each tool call as its
    /// name and command (or agy's one-line summary of it), never tool output.
    public struct StepText: Equatable {
        public var user = ""
        public var assistant = ""
        public var tools: [String] = []
    }

    public static func stepText(_ step: [String: Any]) -> StepText {
        var out = StepText()
        switch step["type"] as? String {
        case "USER_INPUT":
            if step["source"] as? String == "USER_EXPLICIT" {
                out.user = userText(step["content"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        case "PLANNER_RESPONSE":
            out.assistant = step["content"] as? String ?? ""
            for case let call as [String: Any] in step["tool_calls"] as? [Any] ?? [] {
                let args = call["args"] as? [String: Any] ?? [:]
                var pieces = [call["name"] as? String ?? ""]
                if let command = args["CommandLine"] as? String {
                    pieces.append(command)
                } else if let summary = args["toolSummary"] as? String {
                    pieces.append(summary)
                }
                out.tools.append(pieces.joined(separator: " ").trimmingCharacters(in: .whitespaces))
            }
        default:
            break
        }
        return out
    }

    /// What agy's conversation index says about one conversation.
    public struct Summary: Equatable {
        /// The first workspace, as a local path; nil when none is a file URL.
        public var cwd: String?
        /// agy's generated title; often empty.
        public var title: String
        /// The parent conversation of a subagent; empty for a root.
        public var parent: String

        public init(cwd: String?, title: String, parent: String) {
            self.cwd = cwd
            self.title = title
            self.parent = parent
        }
    }

    /// One row of `<root>/conversation_summaries.db`, opened read-only (agy may
    /// be writing it; WAL lets a reader in). Nil when the file or the row is
    /// missing or unreadable, and the session still lists without it.
    public static func summary(root: URL, conversationID: String) -> Summary? {
        let path = root.appendingPathComponent("conversation_summaries.db").path
        guard FileManager.default.isReadableFile(atPath: path) else { return nil }
        // A sandbox's is read as it stands, without the files SQLite keeps beside
        // it: those are the sandbox's too, and SQLite would open or make them.
        let sandboxed = SandboxAgy.workspace(of: path) != nil
        if sandboxed, !SandboxAgy.isPlainFile(path) { return nil }
        let name = sandboxed ? URL(fileURLWithPath: path).absoluteString + "?immutable=1" : path
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(name, &db, SQLITE_OPEN_READONLY | (sandboxed ? SQLITE_OPEN_URI : 0), nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 1000)

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT workspace_uris, title, parent_conversation_id FROM conversation_summaries "
            + "WHERE conversation_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        // SQLITE_TRANSIENT: SQLite copies the string before this call returns.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, conversationID, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }

        func column(_ index: Int32) -> String {
            sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
        }
        // workspace_uris is a JSON array of file:// URIs.
        let uris = (try? JSONSerialization.jsonObject(with: Data(column(0).utf8))) as? [Any] ?? []
        let cwd = uris.lazy
            .compactMap { ($0 as? String).flatMap(URL.init(string:)) }
            .first { $0.isFileURL }?
            .path
        let title = column(1).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return Summary(cwd: cwd, title: title, parent: column(2))
    }
}
