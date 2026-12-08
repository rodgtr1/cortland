import Darwin
import Foundation

/// Messages between panes: one agent reporting to another, and Cortland
/// reporting a worker's exit to the pane that started it. Cortland, not the
/// sender, writes the envelope, so a message's `from` can be trusted:
///
///     <cortland from="reviewer">One leftover: plugins.astro:6 ...</cortland>
///
/// The receiving agent reads it as a report from another agent, not as the
/// person's own instruction. The same contract as Cortland for Linux
/// (docs/protocol.md 13.2).
public enum AgentMail {
    /// How a pane is named in an envelope: its name, else "#" and its short id.
    public static func label(name: String?, shortID: String) -> String {
        guard let name, !name.isEmpty else { return "#" + shortID }
        return name
    }

    /// The text as it goes inside an envelope: control and format characters
    /// other than newline and tab removed (CR becomes newline), anything that
    /// would open or close an envelope defused, and at most 16000 characters.
    public static func clean(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n", "\t":
                out.append(scalar)
            case "\r":
                out.append("\n")
            default:
                let category = scalar.properties.generalCategory
                if category == .control || category == .format { continue }
                out.append(scalar)
            }
        }
        // A sender can't open or close an envelope of its own: "<cortland" and
        // "</cortland" lose their angle bracket to a look-alike.
        var cleaned = String(out).replacingOccurrences(
            of: "<(/?)(cortland)", with: "‹$1$2", options: [.regularExpression, .caseInsensitive]
        )
        let max = 16_000
        if cleaned.count > max {
            cleaned = String(cleaned.prefix(max)) + "\n[… cut at 16000 characters]"
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `text` in an envelope from `from` (empty: Cortland itself, with no from
    /// attribute), with more attributes after it, e.g. task and kind. An
    /// attribute with an empty value is left out.
    public static func wrap(from: String, _ text: String, attributes: [(String, String)] = []) -> String {
        func attribute(_ value: String) -> String {
            clean(value).replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
        }
        var open = "<cortland"
        if !from.isEmpty { open += " from=\"\(attribute(from))\"" }
        for (key, value) in attributes where !value.isEmpty {
            open += " \(key)=\"\(attribute(value))\""
        }
        return open + ">" + clean(text) + "</cortland>"
    }

    /// The last `count` non-blank lines of a screen, trimmed and joined with
    /// " · ", at most `maxChars` characters (the start is cut, with "…").
    public static func lastLines(_ screen: String, count: Int = 3, maxChars: Int = 300) -> String {
        var kept: [String] = []
        for line in screen.components(separatedBy: "\n").reversed() where kept.count < count {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { kept.insert(trimmed, at: 0) }
        }
        let out = kept.joined(separator: " · ")
        guard out.count > maxChars else { return out }
        return "…" + String(out.suffix(maxChars - 1))
    }

    /// What Cortland tells a lead when its worker's program ends. A nil code
    /// means the program couldn't start or was ended by Cortland.
    public static func exitReport(exitCode: Int?, screen: String, readTarget: String) -> String {
        var head = exitCode.map { "exited \($0)." }
            ?? "ended without an exit code (it couldn't start, or was closed)."
        let tail = lastLines(screen)
        if !tail.isEmpty {
            head += " Last lines: " + tail
            if !tail.hasSuffix(".") { head += "." }
        }
        return head + " Read more: cortland-ctl pane read \(readTarget) --source recent"
    }

    /// The pane a process runs in: follow `parentOf` from `pid` up the process
    /// tree until reaching a pane's own process (`panePIDs`: pid to pane id).
    /// Nil when the process isn't inside any pane, or after 64 steps.
    public static func pane<ID>(forPID pid: pid_t, panePIDs: [pid_t: ID], parentOf: (pid_t) -> pid_t) -> ID? {
        var current = pid
        for _ in 0..<64 where current > 1 {
            if let pane = panePIDs[current] { return pane }
            current = parentOf(current)
        }
        return nil
    }

    /// A process's parent, from the kernel; 0 when unknown.
    public static func parentPID(of pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }
}
