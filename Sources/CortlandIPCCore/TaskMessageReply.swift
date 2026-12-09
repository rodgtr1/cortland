import Foundation

/// What `cortland-ctl ask` and `report` print once Cortland answers. A worker
/// that saw nothing on success couldn't tell it worked and sent it again, so
/// success says so on stdout; a message that reached only the task file says
/// that on stderr instead.
public enum TaskMessageReply {
    public static func lines(command: String, result: [String: Any]?) -> (out: String?, err: String?) {
        let asking = command == "ask"
        if result?["delivered"] as? Bool == false {
            return (nil, "warning: the lead's pane isn't taking messages; the \(asking ? "question" : "report") is only in the task file")
        }
        return (asking ? "Sent to the lead. The answer arrives in your input." : "Sent to the lead.", nil)
    }
}
