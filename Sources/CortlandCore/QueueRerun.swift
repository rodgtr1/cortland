import CortlandDaemonProtocol
import Foundation

// A PR's checks that GitHub cancelled or couldn't start: why, as far as
// GitHub says, and what came of Re-run CI. Such a check keeps the state
// "fail" (an older window knows no other), with `stopped` beside it:
// "no_runner", with `runner` when the job's labels name a system, or
// "cancelled".

/// Why GitHub stopped a check's job.
public struct QueueStopReason: Equatable, Sendable {
    public var noRunner = false
    /// macOS | Linux | Windows, from the job's labels; empty when they don't say.
    public var system = ""
    public init(noRunner: Bool = false, system: String = "") {
        self.noRunner = noRunner
        self.system = system
    }
}

/// What came of asking GitHub to re-run a job: `error` is why it refused.
public struct QueueRerun: Equatable, Sendable {
    public var at: Int64
    public var error: String
    public init(at: Int64, error: String = "") {
        self.at = at
        self.error = error
    }
}

/// What came of asking GitHub to update the PR's branch when it was at `head`:
/// `error` is why it refused.
public struct QueueBranchUpdate: Equatable, Sendable {
    public var at: Int64
    public var head: String
    public var error: String
    public init(at: Int64, head: String, error: String = "") {
        self.at = at
        self.head = head
        self.error = error
    }
}

extension Queue {
    private static func jstr(_ o: [String: JSONValue], _ k: String) -> String { o[k]?.stringValue ?? "" }

    /// How long a job that was re-run counts as waiting while GitHub still
    /// answers with its old result.
    public static let rerunSettlingMs: Int64 = 5 * 60 * 1000

    /// The reason, from the job (actions/jobs/<id>) and its annotations
    /// (check-runs/<id>/annotations). No runner only when an annotation says
    /// so and no step ran.
    public static func stopReason(job: Data, annotations: Data) -> QueueStopReason {
        guard let j = (try? JSONDecoder().decode(JSONValue.self, from: job))?.objectValue,
              let steps = j["steps"]?.arrayValue, steps.isEmpty,
              let notes = (try? JSONDecoder().decode(JSONValue.self, from: annotations))?.arrayValue,
              notes.contains(where: { jstr($0.objectValue ?? [:], "message").lowercased().contains("job was not acquired by runner") })
        else { return QueueStopReason() }
        var systems: Set<String> = []
        for label in (j["labels"]?.arrayValue ?? []).compactMap({ $0.stringValue?.lowercased() }) {
            if label.hasPrefix("macos") { systems.insert("macOS") }
            if label.hasPrefix("ubuntu") || label.hasPrefix("linux") { systems.insert("Linux") }
            if label.hasPrefix("windows") { systems.insert("Windows") }
        }
        return QueueStopReason(noRunner: true, system: systems.count == 1 ? systems.first! : "")
    }

    /// Whether this check was cancelled or couldn't start.
    public static func isStopped(_ check: JSONValue) -> Bool {
        !jstr(check.objectValue ?? [:], "stopped").isEmpty
    }

    /// The checks with the reasons found, by check URL.
    public static func withStopReasons(_ checks: [JSONValue], _ reasons: [String: QueueStopReason]) -> [JSONValue] {
        checks.map { v in
            guard isStopped(v), var c = v.objectValue, let r = reasons[jstr(c, "url")], r.noRunner else { return v }
            c["stopped"] = .string("no_runner")
            if !r.system.isEmpty { c["runner"] = .string(r.system) }
            c["summary"] = .string("no \(r.system.isEmpty ? "" : r.system + " ")runner found")
            return .object(c)
        }
    }

    /// The PR with what came of Re-run CI, by check URL: a job GitHub agreed
    /// to re-run waits, one it refused says why.
    public static func withReruns(_ pr: QueueRemotePr, _ reruns: [String: QueueRerun]) -> QueueRemotePr {
        if reruns.isEmpty { return pr }
        var pr = pr
        pr.checkList = pr.checkList.map { v in
            guard var c = v.objectValue, jstr(c, "state") == "fail", let r = reruns[jstr(c, "url")] else { return v }
            if r.error.isEmpty {
                for k in ["stopped", "runner"] { c[k] = nil }
                c["state"] = .string("pending")
                c["summary"] = .string("waiting")
            } else {
                c["rerun_error"] = .string(r.error)
            }
            return .object(c)
        }
        if pr.checks == "fail" {
            let states = pr.checkList.map { jstr($0.objectValue ?? [:], "state") }
            if !states.contains("fail") { pr.checks = states.contains("pending") ? "pending" : "pass" }
        }
        return pr
    }

    /// The PR with what came of Update branch, while its head is still the one it was asked at.
    public static func withBranchUpdate(_ pr: QueueRemotePr, _ update: QueueBranchUpdate?) -> QueueRemotePr {
        guard let update, update.head == pr.headRefOid else { return pr }
        var pr = pr
        pr.updating = update.error.isEmpty
        pr.updateError = update.error
        return pr
    }

    /// GitHub's message in gh api's failure ("gh: <message> (HTTP 422)").
    public static func updateRefusal(_ output: String) -> String {
        let line = output.split(separator: "\n").map { trimmed(String($0)) }.first { !$0.isEmpty } ?? ""
        let why = line.replacingOccurrences(of: "^gh:\\s*", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s*\\(HTTP \\d+\\)$", with: "", options: .regularExpression)
        return why.isEmpty ? "gh failed" : why
    }

    /// GitHub's message in gh run rerun's failure ("failed to rerun: run 7
    /// cannot be rerun; <message>").
    public static func rerunRefusal(_ output: String) -> String {
        var line = output.split(separator: "\n").map { trimmed(String($0)) }.first { !$0.isEmpty } ?? ""
        if let r = line.range(of: "cannot be rerun; ") { line = String(line[r.upperBound...]) }
        line = line.replacingOccurrences(of: "^failed to rerun:\\s*", with: "", options: .regularExpression)
            .replacingOccurrences(of: "^HTTP \\d+:\\s*", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s*\\(https://\\S+\\)$", with: "", options: .regularExpression)
        return line.isEmpty ? "gh failed" : line
    }
}
