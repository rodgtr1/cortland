import Foundation

/// What `cortland-ctl ask` and `report` print once Cortland answers. A worker
/// that saw nothing on success couldn't tell it worked and sent it again, so
/// stdout always says what happened to it. A message that reached only the
/// task file (the lead's pane is gone, or at a shell prompt) adds a warning
/// on stderr; one queued for a lead with no agent taking messages yet
/// arrives later, so it gets no warning.
public enum TaskMessageReply {
    public static func lines(command: String, result: [String: Any]?) -> (out: String?, err: String?) {
        let asking = command == "ask"
        if result?["delivered"] as? Bool == false {
            if result?["queued"] as? Bool == true {
                return ("Queued for the lead: it arrives once an agent there can take it."
                        + (asking ? " The answer arrives in your input." : ""), nil)
            }
            return ("Saved in the task file.",
                    "warning: the lead's pane isn't taking messages; the \(asking ? "question" : "report") is only in the task file")
        }
        // The queue runner's note ("Cortland's queue has your report…").
        return (asking ? "Sent to the lead. The answer arrives in your input." : "Sent to the lead.",
                (result?["note"] as? String).map { "warning: \($0)" })
    }
}
