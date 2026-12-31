import CortlandCore
import CortlandDaemonProtocol
import Foundation
import XCTest

/// The queue's lead and its questions, the pure parts (mac-parity.md section
/// 7, phase 4), as Linux's queue.cpp and agentmail.cpp have them: where a
/// question goes, what the lead reads, its advice, what a drafting agent
/// reads, and when mail may be typed into a pane.
final class QueueLeadTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("queue-lead-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func blocked(lead: String = "11111111-2222-3333-4444-555555555555", reason: String = "Which colour?",
                         conversation: String = "claude:abc") -> QueueItem {
        var it = QueueItem(id: "qab23")
        it.title = "Button"
        it.state = .blocked
        it.reason = reason
        it.lead = lead
        it.leadConversation = conversation
        return it
    }

    // MARK: - Where a question goes

    func testAQuestionGoesToALiveLeadRunningAnAgent() {
        XCTAssertEqual(Queue.routeQuestion(blocked(), QueueLeadPane(live: true, agent: true)), QueueLeadRoute(toLead: true))
    }

    func testNoAgentInTheLeadsPaneMakesItYours() {
        XCTAssertEqual(Queue.routeQuestion(blocked(), QueueLeadPane(live: true, agent: false)),
                       QueueLeadRoute(why: "Not asked the lead: no agent runs in its pane"))
    }

    func testAClosedLeadFollowsItsConversationIntoTheOnlyPaneThatHasIt() {
        let route = Queue.routeQuestion(blocked(), QueueLeadPane(sameConversation: ["new-pane"]))
        XCTAssertEqual(route, QueueLeadRoute(toLead: true, movedTo: "new-pane"))
    }

    func testAClosedLeadWithTwoPanesInItsConversationIsYours() {
        let route = Queue.routeQuestion(blocked(), QueueLeadPane(sameConversation: ["a", "b"]))
        XCTAssertEqual(route.why, "Not asked the lead: its pane is closed, and 2 panes have its conversation")
        XCTAssertFalse(route.toLead)
    }

    func testAClosedLeadWithNoConversationIsYoursEvenIfAPaneMatches() {
        let route = Queue.routeQuestion(blocked(conversation: ""), QueueLeadPane(sameConversation: ["a"]))
        XCTAssertEqual(route, QueueLeadRoute(why: "Not asked the lead: its pane is closed"))
    }

    func testNoLeadOrNotAQuestionNeverGoesToTheLead() {
        XCTAssertEqual(Queue.routeQuestion(blocked(lead: ""), QueueLeadPane(live: true, agent: true)), QueueLeadRoute())
        XCTAssertEqual(Queue.routeQuestion(blocked(lead: "none"), QueueLeadPane(live: true, agent: true)), QueueLeadRoute())
        // Prompts, sandbox denials, usage limits and API errors are always yours.
        for reason in [Queue.promptReason + " in pane abc", "sandbox denied: /etc", Queue.limitReason + ": x",
                       Queue.idleReason] {
            XCTAssertEqual(Queue.routeQuestion(blocked(reason: reason), QueueLeadPane(live: true, agent: true)),
                           QueueLeadRoute(), reason)
        }
        var running = blocked()
        running.state = .running
        XCTAssertEqual(Queue.routeQuestion(running, QueueLeadPane(live: true, agent: true)), QueueLeadRoute())
    }

    // MARK: - A stack's lead

    func testAStacksLeadIsItsFirstUnfinishedItems() {
        func item(_ id: String, _ state: QueueState, stack: String = "sab23", order: Int? = nil) -> QueueItem {
            var it = QueueItem(id: id)
            (it.state, it.stack, it.order) = (state, stack, order)
            return it
        }
        var stack = QueueStack(id: "sab23")
        stack.items = ["qaaaa", "qbbbb", "qcccc"]
        let items = [item("qzzzz", .running, stack: "sother", order: 1), item("qcccc", .draft, order: 2),
                     item("qbbbb", .running, order: 3), item("qaaaa", .done, order: 4)]
        XCTAssertEqual(Queue.leadItem(of: stack, items: items)?.id, "qbbbb", "the stack's order, past the finished one")
        stack.items = ["qaaaa"]
        XCTAssertEqual(Queue.leadItem(of: stack, items: items)?.id, "qcccc", "one it doesn't list, in panel order")
        XCTAssertNil(Queue.leadItem(of: stack, items: [item("qaaaa", .done), item("qbbbb", .dropped)]))
    }

    func testLeadMovedText() {
        XCTAssertEqual(Queue.leadMovedText("aaa", "bbb"), "lead moved from pane aaa to pane bbb: same conversation")
        XCTAssertEqual(Queue.leadMovedText("aaa", "none", why: "set by you"), "lead moved from pane aaa to pane none: set by you")
    }

    func testLeadTimeout() {
        var it = blocked()
        let asked = Date(timeIntervalSince1970: 1_800_000_000)
        it.leadAsked = Queue.now(ms: true, at: asked)
        XCTAssertEqual(Queue.leadTimeoutReason(it, now: asked.addingTimeInterval(599), timeout: "10m"), "")
        XCTAssertEqual(Queue.leadTimeoutReason(it, now: asked.addingTimeInterval(600), timeout: "10m"),
                       "The lead didn't answer within 10m")
        XCTAssertEqual(Queue.leadTimeoutReason(it, now: asked.addingTimeInterval(2), timeout: "2s"),
                       "The lead didn't answer within 2s")
        // A bad value means 10m.
        XCTAssertEqual(Queue.leadTimeoutReason(it, now: asked.addingTimeInterval(60), timeout: "soon"), "")
        XCTAssertEqual(Queue.leadTimeoutReason(it, now: asked.addingTimeInterval(600), timeout: "soon"),
                       "The lead didn't answer within 10m")
        // Not asked of the lead: nothing to time.
        it.leadAsked = ""
        XCTAssertEqual(Queue.leadTimeoutReason(it, now: asked.addingTimeInterval(9999), timeout: "1s"), "")
    }

    func testUnsentStage() {
        XCTAssertEqual(Queue.unsentStage(""), "")
        XCTAssertEqual(Queue.unsentStage("Waiting to type the feedback to the worker into pane abc: x. It hasn't been typed yet."),
                       "held")
        XCTAssertEqual(Queue.unsentStage("Cortland couldn't confirm the question to the lead was sent: x."), "unconfirmed")
    }

    // MARK: - What the lead reads

    func testQuestionKeyIsItsMillisecondsInBase36AsLinuxGivesIt() {
        XCTAssertEqual(Queue.questionKey("2026-12-17T15:26:19.252Z"), "mxrpp6k4")
        XCTAssertEqual(Queue.questionKey("not a time"), "")
    }

    func testTheLeadsQuestionNamesTheItemTheQuestionAndBothCommandsWithItsKey() {
        let text = Queue.leadQuestion(blocked(), question: "  Which colour should the button be?  ", key: "mxrpp6k4")
        XCTAssertTrue(text.hasPrefix("qab23's worker asks (queue item qab23, \"Button\"; you added it, so you're its lead):\n\n"
            + "Which colour should the button be?\n\n"))
        XCTAssertTrue(text.contains("cortland-ctl queue answer qab23 --for mxrpp6k4 \"<answer>\""))
        XCTAssertTrue(text.contains("cortland-ctl queue escalate qab23 --for mxrpp6k4 \"<why>\" --reply \"<the reply you propose>\""))
        XCTAssertTrue(text.contains("after a line \"Background:\""))
        // An older skill's reply (no key): no --for.
        let bare = Queue.leadQuestion(blocked(), question: "Q?")
        XCTAssertTrue(bare.contains("cortland-ctl queue answer qab23 \"<answer>\""))
        XCTAssertFalse(bare.contains("--for"))
    }

    func testOverruleText() {
        XCTAssertEqual(Queue.overruleText("  Use green.  "), "Correction from the person, overruling the lead: Use green.")
    }

    // MARK: - The lead's advice

    private func escalation(_ text: String, at: String, questionAt: String? = nil, reply: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["by": .string("lead"), "kind": .string("escalate"), "text": .string(text),
                                      "at": .string(at)]
        if let questionAt { o["question_at"] = .string(questionAt) }
        if let reply { o["reply"] = .string(reply) }
        return .object(o)
    }

    func testAdviceIsTheEscalationOfThisQuestionWithItsBackgroundAndReplyApart() {
        let q = "2026-12-17T10:00:00.500Z"
        let answers: [JSONValue] = [
            escalation("Pick blue: it matches the brand.\n\n**Background:**\nThe style guide says so.\nMore.",
                       at: "2026-12-17T10:00:05Z", questionAt: q, reply: "  Use blue.  "),
        ]
        let advice = Queue.leadAdvice(answers, questionAt: q)
        XCTAssertEqual(advice["text"]?.stringValue, "Pick blue: it matches the brand.")
        XCTAssertEqual(advice["background"]?.stringValue, "The style guide says so.\nMore.")
        XCTAssertEqual(advice["reply"]?.stringValue, "Use blue.")
        XCTAssertEqual(advice["at"]?.stringValue, "2026-12-17T10:00:05Z")
    }

    func testAnEarlierQuestionsEscalationNeverStandsInEvenForTheSameWords() {
        let answers: [JSONValue] = [escalation("Blue.", at: "2026-12-17T10:00:05Z", questionAt: "2026-12-17T10:00:00.500Z")]
        XCTAssertTrue(Queue.leadAdvice(answers, questionAt: "2026-12-17T10:01:00.000Z").isEmpty)
        // Only the latest escalation counts: an older one behind a newer question's isn't looked at.
        XCTAssertTrue(Queue.leadAdvice([], questionAt: "2026-12-17T10:01:00.000Z").isEmpty)
        XCTAssertTrue(Queue.leadAdvice(answers, questionAt: "bad").isEmpty)
    }

    func testAnEscalationWithoutQuestionAtCountsWhenLoggedAfterTheQuestion() {
        let answers: [JSONValue] = [escalation("Blue.", at: "2026-12-17T10:00:00Z")]
        XCTAssertEqual(Queue.leadAdvice(answers, questionAt: "2026-12-17T10:00:00.900Z")["text"]?.stringValue, "Blue.")
        XCTAssertTrue(Queue.leadAdvice(answers, questionAt: "2026-12-17T10:00:01.000Z").isEmpty)
    }

    func testANoteThatIsAllBackgroundShowsWhole() {
        let q = "2026-12-17T10:00:00.500Z"
        let advice = Queue.leadAdvice([escalation("Background:\nOnly this.", at: "2026-12-17T10:00:05Z", questionAt: q)],
                                      questionAt: q)
        XCTAssertEqual(advice["text"]?.stringValue, "Background:\nOnly this.")
        XCTAssertNil(advice["background"])
        XCTAssertNil(advice["reply"])
    }

    // MARK: - Ask an agent

    private func context() -> QueueDraftContext {
        var c = QueueDraftContext()
        c.stackTitle = "Buttons"
        c.stackIntro = "Make the buttons consistent."
        c.earlier = [QueueDraftPhase(id: "qaa22", title: "Phase 1", spec: "Do the first.", report: "Did it.")]
        c.answers = [
            .object(["by": .string("lead"), "kind": .string("answer"), "text": .string("Use the brand blue."),
                     "question": .string("Which blue?")]),
            .object(["by": .string("Cortland"), "kind": .string("lead_moved"), "text": .string("lead moved")]),
            .object(["by": .string("lead"), "kind": .string("escalate"), "text": .string("Yours."),
                     "reply": .string("Try green.")]),
            .object(["by": .string("you"), "kind": .string("answer"), "text": .string("Green."),
                     "drafted_by": .string("opus")]),
        ]
        c.question = "Which colour should the button be? I'd say blue."
        c.why = "The lead escalated: product choice"
        return c
    }

    func testTheDraftBriefHasTheStackTheEarlierPhasesTheAnswersTheQuestionAndHowToReply() {
        var it = blocked()
        it.body = "Restyle the button."
        let brief = Queue.draftBrief(it, context())
        XCTAssertTrue(brief.hasPrefix("Draft the answer to a question from the worker on queue item qab23 (\"Button\"), for the "
            + "person to send. The question is theirs to answer (The lead escalated: product choice)."))
        for part in ["## The stack: Buttons\n\nMake the buttons consistent.", "### qaa22: Phase 1\n\nSpec:\nDo the first.",
                     "Report:\nDid it.", "## This item: Button\n\nRestyle the button.",
                     "- The lead answered: Use the brand blue.\n  (asked: Which blue?)",
                     "- The lead handed it to the person: Yours.\n  (the lead's proposed reply, not sent: Try green.)",
                     "- The person answered (drafted by opus): Green.",
                     "## The worker's question\n\nWhich colour should the button be? I'd say blue.",
                     "cortland-ctl queue draft qab23 \"<the answer>\" --why", "cortland-ctl queue draft qab23 --yours",
                     "Your pane closes once your draft is in."] {
            XCTAssertTrue(brief.contains(part), part)
        }
        XCTAssertFalse(brief.contains("lead moved"), "a move isn't an answer")
    }

    func testTheLeadsDraftRequestSaysItIsntQueueAnswer() {
        let text = Queue.draftAskLead(blocked(), context())
        XCTAssertTrue(text.hasPrefix("The person asks you, the stack's lead, to draft their answer to the worker's question on "
            + "queue item qab23 (\"Button\"). It's theirs now (The lead escalated: product choice). This isn't queue answer: "
            + "your draft goes to them, not to the worker.\n"))
        XCTAssertTrue(text.contains("Answers so far:\n- The lead answered"))
        XCTAssertTrue(text.hasSuffix(Queue.draftHowToReply("qab23")))
        XCTAssertTrue(Queue.draftPrompt("qab23", briefPath: "/x/brief.md").hasPrefix("Read /x/brief.md whole: it's your brief."))
    }

    func testTheDraftFileRoundTripsAndSaysWhenItsIn() {
        let qdir = dir.path
        XCTAssertTrue(Queue.readDraft(qdir, "qab23").isEmpty)
        let record: [String: JSONValue] = ["task": .string("tk"), "question_at": .string("x"), "by": .string("lead")]
        XCTAssertTrue(Queue.writeDraft(qdir, "qab23", record))
        XCTAssertEqual(Queue.readDraft(qdir, "qab23"), record)
        XCTAssertFalse(Queue.draftIsIn(record))
        XCTAssertTrue(Queue.draftIsIn(["text": .string("Blue.")]))
        XCTAssertTrue(Queue.draftIsIn(["yours": .string("Product choice.")]))
        XCTAssertTrue(Queue.draftPath(qdir, "qab23").hasSuffix("/reports/qab23.draft.json"))
        XCTAssertTrue(Queue.draftDir(qdir, "qab23").hasSuffix("/reports/qab23.draft"))
        XCTAssertTrue(Queue.answersPath(qdir, "qab23").hasSuffix("/reports/qab23.answers.json"))
    }

    // MARK: - Mail and the person's unsent text

    func testMailWaitsForThePersonsTextAndTyping() {
        XCTAssertEqual(AgentMail.hold(AgentMail.Gate(agent: false)), AgentMail.Hold(why: "no agent runs there"))
        XCTAssertEqual(AgentMail.hold(AgentMail.Gate(agent: true, draft: true)),
                       AgentMail.Hold(why: "its input box may hold text nobody sent", human: true))
        XCTAssertEqual(AgentMail.hold(AgentMail.Gate(agent: true, msSinceInput: 200)),
                       AgentMail.Hold(why: "someone is typing there", human: true))
        XCTAssertEqual(AgentMail.hold(AgentMail.Gate(agent: true, msSinceInput: 1500)), AgentMail.Hold())
        XCTAssertEqual(AgentMail.hold(AgentMail.Gate(agent: true)), AgentMail.Hold())
    }

    /// An Unsent card goes with what it's about: a question once it's settled,
    /// an answer or feedback once the item moves on.
    func testAnUnsentNoteEndsWithItsCause() {
        func blocked(_ unsent: String) -> QueueItem {
            var it = QueueItem(id: "qaaaa")
            it.state = .running
            XCTAssertTrue(Queue.apply(&it, .ask, reason: "Which colour?"))
            it.unsent = unsent
            it.unsentPane = "p"
            it.unsentNote = "Cortland couldn't confirm it"
            return it
        }
        for event in [QueueEvent.answer, .retry, .drop, .dependencyChanged, .resume] {
            var it = blocked("question")
            XCTAssertTrue(Queue.apply(&it, event))
            XCTAssertEqual([it.unsent, it.unsentPane, it.unsentNote], ["", "", ""], event.name)
        }
        var it = blocked("answer")
        XCTAssertTrue(Queue.apply(&it, .answer))
        XCTAssertEqual(it.unsent, "answer", "the worker may still not have it")
        XCTAssertTrue(Queue.apply(&it, .report))
        XCTAssertEqual([it.unsent, it.unsentPane, it.unsentNote], ["", "", ""])
    }

    /// Mail left in an input box (cortlandd's MailLeftover): only sending or
    /// clearing the box ends it, never typing or deleting a few characters.
    func testMailLeftInTheBoxIsThereUntilThePersonSendsOrClearsIt() {
        for clearing: [UInt8] in [[0x0D], [0x03], [0x15], [0x1B]] {
            var box = TypedInput()
            box.markUnknown()
            box.handle(ArraySlice(Array("abc".utf8)))
            box.handle([0x7F])
            box.handle([0x7F])
            box.handle([0x7F])
            box.handle([0x7F])
            XCTAssertFalse(box.isEmpty, "backspacing doesn't prove the box is empty")
            box.handle(ArraySlice(clearing))
            XCTAssertTrue(box.isEmpty, "\(clearing)")
        }
    }

    /// Which keys count as text that may have come into the box since the
    /// person looked at it: when in doubt, it may have.
    func testWhichKeysMayBringTextIntoTheBox() {
        let may = ["a", "é", "ls\r", "\u{1B}[200~hi\u{1B}[201~", "\t", "\u{0A}", "\u{10}", "\u{12}", "\u{16}", "\u{19}", "\u{1B}y",
                   "\u{1B}[A", "\u{1B}OB", "\u{1B}[97u", "\u{1B}[97;2u", "\u{1B}[121;5u", "\u{1B}[13;2u", "\u{1B}[57400u", "\u{1B}[99~"]
        for keys in may { XCTAssertTrue(TypedInput.mayAddText(ArraySlice(keys.utf8)), keys.debugDescription) }
        let not = ["\r", "\u{03}", "\u{15}", "\u{17}", "\u{1B}", "\u{7F}", "\u{7F}\u{7F}", "\u{08}", "\u{01}", "\u{1B}[D", "\u{1B}OC",
                   "\u{1B}[1;5D", "\u{1B}[3~", "\u{1B}[Z", "\u{1B}b", "\u{1B}\u{7F}", "\u{1B}[I", "\u{1B}[<0;1;1M", "\u{1B}[13u",
                   "\u{1B}[27u", "\u{1B}[127;5u", "\u{1B}[117;5u", "\u{1B}[97;1:3u", "\u{1B}[57441u", ""]
        for keys in not { XCTAssertFalse(TypedInput.mayAddText(ArraySlice(keys.utf8)), keys.debugDescription) }
    }
}
