import Foundation

/// What `cortland-agent-status busy` prints when the prompt it was run for asks
/// for proof ("prove it"): a note that sends the agent to the `cortland-panes`
/// skill. Codex lists skills by name alone, so without the note it never opens
/// it. Claude Code and Codex both read this JSON from a UserPromptSubmit hook.
public enum ProofPromptHook {
    public static let note =
        "The person asked for proof. Use the cortland-panes skill to send a proof card with `cortland-ctl proof` "
        + "and \"want\": \"card\"; the skill has the format. " + ProofFolder.instruction

    /// The hook's stdout, or nil to print nothing. `taskStatus` asks Cortland
    /// for the calling pane's task (`task_status`), and only runs for a prompt
    /// that would otherwise get the note.
    public static func output(
        payload: [String: Any],
        paneID: String?,
        taskStatus: () -> [String: Any]?
    ) -> Data? {
        guard payload["hook_event_name"] as? String == "UserPromptSubmit",
              let paneID, !paneID.isEmpty,
              let prompt = payload["prompt"] as? String,
              personAsks(prompt),
              mayProve(taskStatus: taskStatus()) else { return nil }
        return try? JSONSerialization.data(withJSONObject: [
            "hookSpecificOutput": ["hookEventName": "UserPromptSubmit", "additionalContext": note]
        ])
    }

    /// Whether the person's own words in `prompt` ask for proof: not a worker's
    /// brief, a report Cortland typed, or a block that Cortland or Claude Code added.
    static func personAsks(_ prompt: String) -> Bool {
        // At the start and in what's left: a brief's first line can hold a tag,
        // and a block can come before what Cortland typed.
        func typed(_ text: String) -> Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
                .range(of: typedByCortland, options: .regularExpression) != nil
        }
        guard !typed(prompt), let text = ownWords(prompt), !typed(text) else { return false }
        return Proof.asksForProof(text)
    }

    /// `prompt` with a line break in place of each block that holds others'
    /// words, so the words around it don't join up. Nil when a block has an end
    /// and no start, or no end: whose words are whose can't be told.
    private static func ownWords(_ prompt: String) -> String? {
        var own = ""
        var rest = prompt[...]
        while let tag = rest.range(of: blockTag, options: .regularExpression) {
            let start = rest[tag]
            // The first end of its own kind: another kind's tag inside doesn't count.
            guard !start.hasPrefix("</"),
                  let end = rest[tag.upperBound...].range(of: "</\(start.dropFirst())>") else { return nil }
            own += rest[..<tag.lowerBound] + "\n"
            rest = rest[end.upperBound...]
        }
        return own + rest
    }

    /// The start or end tag of AgentMail.wrap's envelope, or of a block Claude
    /// Code adds. Only these exact names: `<cortland-panes>` is the person's text.
    private static let blockTag = #"</?(?:cortland|agent-message|task-notification|system-reminder)(?=[\s>]|$)"#

    /// How the prompts that Cortland types with no envelope begin, when they
    /// quote other text: a worker's brief (TaskBoard.brief), a proof card sent
    /// back (ProofCard.sendBackText, which asks for proof itself), failed
    /// checks (Verify.failurePrompt), and a pull request's failed CI and
    /// reviews (GitHubPR).
    private static let typedByCortland =
        #"^(You are worker .+ on task \S+, started by its lead agent in Cortland\."#
        + #"|Sent back from the proof card:"#
        + #"|This project's check failed after your changes\.|\d+ of this project's checks failed after your changes\."#
        + #"|CI checks failed on pull request #|Review feedback on pull request #)"#

    /// Whether the calling pane may send proof, from Cortland's answer to
    /// `task_status`. A queue item's worker or reviewer gets its task back, led
    /// by "queue:<root>"; a pane on no task gets an error. No answer: Cortland
    /// isn't there to take proof.
    static func mayProve(taskStatus: [String: Any]?) -> Bool {
        guard let taskStatus else { return false }
        let lead = (taskStatus["result"] as? [String: Any])?["lead"] as? String ?? ""
        return !lead.hasPrefix("queue:")
    }
}
