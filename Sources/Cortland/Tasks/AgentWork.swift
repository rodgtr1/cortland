import CortlandDaemonProtocol
import Foundation

/// What each pane's agent is doing and what it's for, as cortlandd says
/// (`agent_work`): on its row in the Agents panel, and in its tab's and its
/// header's tooltips.
@MainActor
enum AgentWork {
    /// {doing?, for?, worker?} by pane (`QueueNext.doingText`, `workForText`).
    private(set) static var byPane: [UUID: [String: JSONValue]] = [:]
    /// The tooltips have minutes in them, and nothing else says those went by.
    private static var clock: Timer?

    /// A snapshot's `agentWork`: every pane's. nil without cortlandd.
    static func load(_ panes: JSONValue?) {
        guard !byPane.isEmpty || panes?.objectValue?.isEmpty == false else { return }
        byPane = [:]
        apply(panes)
    }

    /// An event's `panes`: those that changed, `{}` for one with nothing any more.
    static func apply(_ panes: JSONValue?) {
        for (key, value) in panes?.objectValue ?? [:] {
            guard let paneID = UUID(uuidString: key) else { continue }
            byPane[paneID] = value.objectValue.flatMap { $0.isEmpty ? nil : $0 }
        }
        let timed = byPane.values.contains { $0["doing"] != nil || $0["worker"] != nil }
        if !timed {
            clock?.invalidate()
            clock = nil
        } else if clock == nil {
            clock = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
                NotificationCenter.default.post(name: .agentWorkChanged, object: nil)
            }
            clock?.tolerance = 5
        }
        NotificationCenter.default.post(name: .agentWorkChanged, object: nil)
    }

    /// For a tooltip, a line each: what the pane's agent is doing, and what
    /// it's for. Empty when neither is known.
    static func lines(_ paneID: UUID?, now: Date = Date()) -> String {
        guard let work = paneID.flatMap({ byPane[$0] }) else { return "" }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        return [QueueNext.doingText(work["doing"]?.objectValue ?? [:], nowMs: nowMs), QueueNext.workForText(work, nowMs: nowMs)]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
