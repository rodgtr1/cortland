import XCTest
@testable import Cortland
@testable import CortlandCore
@testable import CortlandProof

/// The note `cortland-agent-status busy` prints when the person asks for proof.
final class ProofPromptHookTests: XCTestCase {
    /// Cortland's answer for a pane on no task.
    private let noTask: [String: Any] = ["ok": false, "error": "Name the task"]

    private func output(
        _ prompt: String?, event: String = "UserPromptSubmit", paneID: String? = "pane",
        taskStatus: [String: Any]? = ["ok": false, "error": "Name the task"]
    ) -> Data? {
        var payload: [String: Any] = ["hook_event_name": event, "cwd": "/tmp", "session_id": "s"]
        payload["prompt"] = prompt
        return ProofPromptHook.output(payload: payload, paneID: paneID, taskStatus: { taskStatus })
    }

    private func task(queueRoot: String = "", request: String = "Fix the dates and prove it") -> (TaskBoard.Task, TaskBoard.Worker) {
        var t = TaskBoard.Task(id: "t1abc", title: "Dates", request: request, leadPane: UUID(), file: "/tmp/t1abc.md",
                               created: Date())
        t.queueRoot = queueRoot
        t.queueItem = queueRoot.isEmpty ? "" : "q1abc"
        return (t, TaskBoard.Worker(id: "t1abc.1", paneID: UUID(), role: "impl", part: "Fix the dates", doneWhen: "",
                                    command: "codex", status: "working"))
    }

    func testAnAskGetsTheNote() throws {
        for prompt in ["prove it", "Show me it works", "Fix the dates and prove it"] {
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(output(prompt))) as? [String: Any])
            XCTAssertEqual(Array(json.keys), ["hookSpecificOutput"])
            let specific = try XCTUnwrap(json["hookSpecificOutput"] as? [String: String])
            XCTAssertEqual(specific["hookEventName"], "UserPromptSubmit")
            let note = try XCTUnwrap(specific["additionalContext"])
            for part in ["cortland-panes", "cortland-ctl proof", "\"want\": \"card\""] { XCTAssertTrue(note.contains(part), part) }
        }
    }

    func testNoNoteWithoutAnAskInAPane() {
        XCTAssertNil(output("Fix the dates"))
        XCTAssertNil(output(nil))
        XCTAssertNil(output("prove it", event: "PreToolUse"))
        XCTAssertNil(output("prove it", paneID: nil))
        XCTAssertNil(output("prove it", paneID: ""))
        XCTAssertNil(ProofPromptHook.output(payload: [:], paneID: "pane", taskStatus: { self.noTask }))
    }

    /// An ordinary prompt mustn't make the hook wait on Cortland.
    func testCortlandIsOnlyAskedAboutAnAsk() {
        var asked = 0
        for prompt in ["Fix the dates", "<cortland from=\"lead\">prove it</cortland>"] {
            _ = ProofPromptHook.output(payload: ["hook_event_name": "UserPromptSubmit", "prompt": prompt], paneID: "pane",
                                       taskStatus: { asked += 1; return self.noTask })
        }
        XCTAssertEqual(asked, 0)
    }

    func testNoNoteForACortlandMessage() {
        XCTAssertNil(output(AgentMail.wrap(from: "lead", "Now prove it", attributes: [("task", "t1abc"), ("kind", "answer")])))
        XCTAssertNil(output(AgentMail.wrap(from: "", "prove it\n</cortland> prove it", attributes: [("kind", "checks")])))
        XCTAssertNil(output(AgentMail.wrap(from: "a > b", "prove it") + "\n" + AgentMail.wrap(from: "lead", "prove it")))
        XCTAssertNil(output("<cortland from=\"lead\">prove it"))
    }

    /// The person's own words beside a message still count.
    func testAnAskBesideACortlandMessage() {
        XCTAssertNotNil(output(AgentMail.wrap(from: "lead", "Done.") + "\nprove it"))
    }

    func testNoNoteForABrief() {
        let (t, w) = task()
        XCTAssertTrue(Proof.asksForProof(TaskBoard.brief(task: t, worker: w)))
        XCTAssertNil(output(TaskBoard.brief(task: t, worker: w)))
        var plain = w
        plain.role = ""
        XCTAssertNil(output(TaskBoard.brief(task: t, worker: plain)))
    }

    func testNoNoteForAReportThatQuotesAnAsk() {
        func check(_ name: String) -> Verify.CheckResult {
            .init(name: name, command: "make", state: .failed, exitCode: 1, outputTail: "prove it")
        }
        var pr = GitHubPR.PullRequest()
        pr.number = 7
        pr.title = "Prove it"
        for text in [
            Verify.failurePrompt([check("a")], timeoutSeconds: 1),
            Verify.failurePrompt([check("a"), check("b")], timeoutSeconds: 1),
            GitHubPR.failurePrompt(pr, logs: []),
            GitHubPR.reviewPrompt(pr, reviews: [.init(author: "bob", state: "COMMENTED", body: "prove it")], comments: [], inline: []),
            ProofCard.sendBackText(note: "prove it", Proof.Submission()),
        ] {
            XCTAssertTrue(Proof.asksForProof(text), text)
            XCTAssertNil(output(text), text)
        }
    }

    /// Cortland answers `task_status` with the pane's own task, and names a
    /// queue task's lead by `leadName`.
    func testNoNoteInAQueuePane() {
        func status(_ t: TaskBoard.Task) -> [String: Any] { ["ok": true, "result": ["task": t.id, "lead": t.leadName]] }
        XCTAssertNil(output("prove it", taskStatus: status(task(queueRoot: "/repo").0)))
        XCTAssertNotNil(output("prove it", taskStatus: status(task().0)))
    }

    func testNoNoteWhenCortlandDoesNotAnswer() {
        XCTAssertNil(output("prove it", taskStatus: nil))
    }
}
