import Foundation

/// `cortland-ctl status`: the app's `status_summary` as one line of
/// Waybar-style JSON, the shape Waybar's custom modules read (Linux's
/// tools/barstatus.cpp, byte for byte).
///
///   text      "●1 ◐2": needing you (an agent waiting for input or an edit
///             waiting for review), then working; empty when neither
///   alt/class "attention" | "working" | "done" | "idle" | "off"
///   tooltip   one line per agent and the waiting edits
///   working, attention, ready, done, failed, approvals: the counts
public enum BarStatus {
    /// `summary` is status_summary's result; ignored with `running` false,
    /// when Cortland isn't running.
    public static func render(summary: [String: Any], running: Bool) -> [String: Any] {
        guard running else {
            return ["text": "", "alt": "off", "class": "off", "tooltip": "Cortland isn't running",
                    "working": 0, "attention": 0, "ready": 0, "done": 0, "failed": 0, "approvals": 0]
        }
        func count(_ key: String) -> Int { (summary[key] as? NSNumber)?.intValue ?? 0 }
        let working = count("working")
        let ready = count("ready")
        let done = count("done")
        let failed = count("failed")
        let approvals = count("approvals")
        let attention = ready + approvals

        var text: [String] = []
        if attention > 0 { text.append("●\(attention)") }
        if working > 0 { text.append("◐\(working)") }

        let state = attention > 0 ? "attention" : working > 0 ? "working" : done > 0 ? "done" : "idle"

        // Needs you first, then working, then finished.
        var lines: [String] = []
        if approvals > 0 {
            lines.append(approvals == 1 ? "1 edit waiting for review" : "\(approvals) edits waiting for review")
        }
        let agents = summary["agents"] as? [[String: Any]] ?? []
        let label = ["ready": "Needs you", "working": "Working", "done": "Finished"]
        for s in ["ready", "working", "done"] {
            for a in agents where a["state"] as? String == s {
                var who = a["name"] as? String ?? ""
                if who.isEmpty { who = a["tab"] as? String ?? "" }
                if who.isEmpty { who = "Agent" }
                var line = "\(label[s]!): \(who)"
                if let agent = a["agent"] as? String { line += " (\(agent))" }
                line += " · " + elapsed(Int64((a["since_s"] as? NSNumber)?.doubleValue ?? 0))
                lines.append(line)
            }
        }
        if failed > 0 { lines.append(failed == 1 ? "1 failed command" : "\(failed) failed commands") }
        if lines.isEmpty { lines.append("No agents running") }

        return ["text": text.joined(separator: " "), "alt": state, "class": state,
                "tooltip": lines.joined(separator: "\n"),
                "working": working, "attention": attention, "ready": ready, "done": done,
                "failed": failed, "approvals": approvals]
    }

    /// One compact line, keys sorted as Qt writes them, ending in "\n".
    public static func line(_ status: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: status,
                                                     options: [.sortedKeys, .withoutEscapingSlashes]),
              let string = String(data: data, encoding: .utf8) else { return "{}\n" }
        return string + "\n"
    }

    static func elapsed(_ s: Int64) -> String {
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }
}

/// What cortland-ctl says for an `Unknown command: …` from a Cortland older
/// than itself (it was installed over one still running). Nil when the error
/// is anything else, this cortland-ctl doesn't know its own build, or both
/// builds are the same (Linux's ipc::staleServerError).
public enum StaleServer {
    public static func error(_ error: String, runningBuild: String, ownBuild: String) -> String? {
        let prefix = "Unknown command: "
        guard error.hasPrefix(prefix), !ownBuild.isEmpty, runningBuild != ownBuild else { return nil }
        let action = error.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        let running = runningBuild.isEmpty ? "an older build" : "build \(runningBuild)"
        return "The running Cortland (\(running)) is older than this cortland-ctl (build \(ownBuild)) and doesn't know \(action). "
            + "Restart Cortland (quit it and open it again) to run the version you installed."
    }
}
