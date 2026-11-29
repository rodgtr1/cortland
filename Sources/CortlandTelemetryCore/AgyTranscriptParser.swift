import Foundation

/// Parses an agy (Antigravity CLI) transcript,
/// `~/.gemini/antigravity-cli/brain/<conversation>/.system_generated/logs/transcript_full.jsonl`,
/// into the shared `TranscriptUsage`. The file is a line per step. Each model
/// call is a `PLANNER_RESPONSE` step carrying `model`, `input_tokens` (fresh),
/// `cache_read_tokens`, and `output_tokens`; a typed prompt is a `USER_INPUT`
/// step with `source` `USER_EXPLICIT`.
///
/// A step written again (its status moving on) keeps its `step_index`: a
/// prompt counts once, and a model call's latest usage replaces what it
/// counted before. A step without an index can't be matched up and counts
/// every time.
public enum AgyTranscriptParser {
    public static func aggregate<S: StringProtocol>(jsonl: S) -> TranscriptUsage {
        var acc = Accumulator()
        for rawLine in jsonl.split(separator: "\n", omittingEmptySubsequences: true) {
            ingest(Data(rawLine.utf8), into: &acc)
        }
        return acc.usage
    }

    /// Aggregates the transcript at `path`, or nil if it can't be read.
    public static func aggregate(contentsOfFile path: String) -> TranscriptUsage? {
        var acc = Accumulator()
        guard TranscriptLineReader.forEachLine(inFileAt: path, { ingest($0, into: &acc) })
        else { return nil }
        return acc.usage
    }

    private struct StepUsage {
        var input = 0, output = 0, cacheRead = 0
    }

    private struct Accumulator {
        var usage = TranscriptUsage()
        /// Prompt steps already counted.
        var seenPrompts = Set<Int>()
        /// Each model call's usage by step, so a rewrite replaces it.
        var stepUsage: [Int: StepUsage] = [:]
    }

    private static func ingest(_ lineData: Data, into acc: inout Accumulator) {
        guard let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { return }
        let step = (object["step_index"] as? NSNumber).map { Int($0.doubleValue.rounded()) }
        let type = object["type"] as? String

        // USER_EXPLICIT is what the person typed; other sources are injected.
        if type == "USER_INPUT" {
            if let step, acc.seenPrompts.contains(step) { return }
            guard object["source"] as? String == "USER_EXPLICIT" else { return }
            if let step { acc.seenPrompts.insert(step) }
            acc.usage.userPrompts += 1
            return
        }

        // `is NSNumber`, not `!= nil`: a JSON null decodes to NSNull, which is
        // a step with no usage, not a billed call.
        guard type == "PLANNER_RESPONSE", object["input_tokens"] is NSNumber else { return }
        let now = StepUsage(
            input: int(object["input_tokens"]),
            output: int(object["output_tokens"]),
            cacheRead: int(object["cache_read_tokens"])
        )
        if let step, let before = acc.stepUsage[step] {
            acc.usage.inputTokens -= before.input
            acc.usage.outputTokens -= before.output
            acc.usage.cacheReadTokens -= before.cacheRead
        } else {
            acc.usage.assistantResponses += 1
        }
        if let step { acc.stepUsage[step] = now }
        if let model = object["model"] as? String, !model.isEmpty { acc.usage.model = model }
        acc.usage.inputTokens += now.input
        acc.usage.outputTokens += now.output
        acc.usage.cacheReadTokens += now.cacheRead
        // The last call's full input footprint is the context size.
        acc.usage.contextTokens = now.input + now.cacheRead
    }

    // Round via doubleValue so float-encoded integers don't truncate, as the
    // other parsers do.
    private static func int(_ value: Any?) -> Int {
        guard let number = value as? NSNumber else { return 0 }
        return Int(number.doubleValue.rounded())
    }
}
