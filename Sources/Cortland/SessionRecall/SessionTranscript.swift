import Foundation

nonisolated extension SessionTranscript {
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
            let said = turns(in: record).filter { $0.role == .assistant }.map(\.text)
            if !said.isEmpty {
                let text = capped(said.joined(separator: "\n\n"))
                newestFirst.append(Turn(role: .assistant, text: text, date: SessionLogScanner.date(of: record)))
            }
            return true
        }
        return newestFirst.reversed()
    }
}
