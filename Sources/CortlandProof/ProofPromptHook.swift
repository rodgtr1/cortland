import Foundation

/// What `cortland-agent-status busy` prints when the prompt it was run for asks
/// for proof ("prove it"): a note that sends the agent to the `cortland-panes`
/// skill. Codex lists skills by name alone, so without the note it never opens
/// it. Claude Code and Codex both read this JSON from a UserPromptSubmit hook.
public enum ProofPromptHook {
    public static let note =
        "The person asked for proof. Use the cortland-panes skill to send a proof card with `cortland-ctl proof` "
        + "and \"want\": \"card\"; the skill has the format."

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
    /// brief, a report Cortland typed, or a message in a `<cortland …>` envelope.
    static func personAsks(_ prompt: String) -> Bool {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.range(of: typedByCortland, options: .regularExpression) != nil { return false }
        let own = text.replacingOccurrences(of: envelope, with: "\n", options: .regularExpression)
        // An envelope with no end: whose words are whose can't be told.
        if own.contains("<cortland") { return false }
        return Proof.asksForProof(own)
    }

    /// AgentMail.wrap's envelope. Nothing inside can open or close another.
    private static let envelope = #"<cortland(?: [a-z_]+="[^"]*")*>[\s\S]*?</cortland>"#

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
