import Foundation

/// Lines of the public `events` stream (docs/protocol.md §4) that cortlandd
/// builds, and which subscribers get them.
public enum ControlEvents {
    /// `{type: "queue", root, repo, needs?, at}`: a repository's queue changed
    /// (§4.3). `repo` is the root's folder name; `needs`, only when an item or
    /// stack just came to need the person; `at` in seconds, UTC. No `pane_id`,
    /// so a pane-filtered subscriber never gets it.
    public static func queue(root: String, needs: [String: JSONValue]? = nil, at date: Date = Date()) -> [String: JSONValue] {
        var event: [String: JSONValue] = [
            "type": .string("queue"),
            "root": .string(root),
            "repo": .string((root as NSString).lastPathComponent),
        ]
        if let needs, !needs.isEmpty { event["needs"] = .object(needs) }
        event["at"] = .string(date.formatted(Date.ISO8601FormatStyle()))
        return event
    }

    /// Whether a subscriber with these filters gets `event`: a type filter
    /// wants that type, and a pane filter that pane, so an event with no
    /// `pane_id` never reaches a pane-filtered subscriber.
    public static func matches(_ event: [String: JSONValue], paneFilter: String?, typeFilter: String?) -> Bool {
        if let typeFilter, !typeFilter.isEmpty, typeFilter != event["type"]?.stringValue ?? "" { return false }
        if let paneFilter, !paneFilter.isEmpty, paneFilter != event["pane_id"]?.stringValue ?? "" { return false }
        return true
    }
}
