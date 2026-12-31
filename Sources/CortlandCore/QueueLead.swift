import CortlandDaemonProtocol
import Foundation

// The queue's lead and its questions, phase 4 (docs/queue.md in the Linux
// repository, "The lead", "Change the lead" and "Ask an agent"; src/queue.cpp
// there): where a worker's question goes, what the lead reads, its advice as
// the person's drawer shows it, and what an agent asked to draft the
// person's answer reads. The same texts as Linux, so the same skills work.

/// The lead's pane as cortlandd sees it when a question comes.
public struct QueueLeadPane: Equatable, Sendable {
    /// Its pane is open (and isn't the worker's own).
    public var live = false
    /// An agent runs in it.
    public var agent = false
    /// When it isn't live: the other live panes running an agent Cortland
    /// itself launched into the lead's recorded conversation; never a task's
    /// worker's or reviewer's pane.
    public var sameConversation: [String] = []

    public init(live: Bool = false, agent: Bool = false, sameConversation: [String] = []) {
        self.live = live
        self.agent = agent
        self.sameConversation = sameConversation
    }
}

/// Where a worker's question goes.
public struct QueueLeadRoute: Equatable, Sendable {
    public var toLead = false
    /// For you: why the lead wasn't asked (empty with no lead, or not a question).
    public var why = ""
    /// The lead's conversation is open in this other pane, the only one: the
    /// question goes there, and it's the lead from now on.
    public var movedTo = ""

    public init(toLead: Bool = false, why: String = "", movedTo: String = "") {
        self.toLead = toLead
        self.why = why
        self.movedTo = movedTo
    }
}

/// One earlier phase, for a drafting agent's brief.
public struct QueueDraftPhase: Equatable, Sendable {
    public var id: String
    public var title: String
    /// Its spec.
    public var spec: String
    /// Its worker's report, or empty.
    public var report: String

    public init(id: String, title: String, spec: String, report: String) {
        self.id = id
        self.title = title
        self.spec = spec
        self.report = report
    }
}

/// What an agent asked to draft the answer to a question that's yours reads.
public struct QueueDraftContext: Sendable {
    public var stackTitle = ""
    /// The text above the stack's first phase.
    public var stackIntro = ""
    /// The phases before this one, in order.
    public var earlier: [QueueDraftPhase] = []
    /// reports/<id>.answers.json.
    public var answers: [JSONValue] = []
    /// The worker's whole question.
    public var question = ""
    /// Why it's the person's (lead_note), if it says.
    public var why = ""

    public init() {}
}

/// What a pane leads in one repository's queue: its unfinished items. cortlandd
/// tells the window (`queueLeads`, `queue_leads`), never a pane.
public struct QueueLeadWork: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var id = ""
        public var title = ""
        public var state: QueueState = .draft
        /// Its question or verdict waits on the lead.
        public var asked = false
        /// Its run's task, and its worker's id there; empty before it starts.
        public var task = ""
        public var worker = ""
        /// Its stack, or the loose item it is or fixes, and that one's title.
        public var unit = ""
        public var unitTitle = ""
        public var inStack = false

        public init() {}
    }

    public var root: String
    public var pane: String
    /// How the lead's pane is named, as in the queue panel.
    public var label: String
    public var items: [Item]

    public init(root: String, pane: String, label: String, items: [Item]) {
        self.root = root
        self.pane = pane
        self.label = label
        self.items = items
    }

    public var json: JSONValue {
        .object(["root": .string(root), "pane": .string(pane), "label": .string(label), "items": .array(items.map { it in
            .object(["id": .string(it.id), "title": .string(it.title), "state": .string(it.state.rawValue),
                     "asked": .bool(it.asked), "task": .string(it.task), "worker": .string(it.worker),
                     "unit": .string(it.unit), "unit_title": .string(it.unitTitle), "in_stack": .bool(it.inStack)])
        })])
    }

    public init?(_ json: JSONValue) {
        guard let o = json.objectValue, let pane = o["pane"]?.stringValue, !pane.isEmpty else { return nil }
        self.init(root: o["root"]?.stringValue ?? "", pane: pane, label: o["label"]?.stringValue ?? "",
                  items: (o["items"]?.arrayValue ?? []).compactMap { value in
            guard let i = value.objectValue, let id = i["id"]?.stringValue,
                  let state = QueueState(name: i["state"]?.stringValue ?? "") else { return nil }
            var it = Item()
            it.id = id
            it.title = i["title"]?.stringValue ?? ""
            it.state = state
            it.asked = i["asked"]?.boolValue ?? false
            it.task = i["task"]?.stringValue ?? ""
            it.worker = i["worker"]?.stringValue ?? ""
            it.unit = i["unit"]?.stringValue ?? ""
            it.unitTitle = i["unit_title"]?.stringValue ?? ""
            it.inStack = i["in_stack"]?.boolValue ?? false
            return it
        })
    }
}

extension Queue {
    /// Each open lead's unfinished items, in panel order. `leadPane` says which
    /// pane an item's questions go to, and its label; nil for no lead or a closed one.
    public static func leadWork(root: String, items: [QueueItem], stackTitle: (String) -> String,
                                leadPane: (QueueItem) -> (pane: String, label: String)?) -> [QueueLeadWork] {
        var out: [QueueLeadWork] = []
        for it in panelOrder(items) where it.state != .done && it.state != .dropped {
            guard let lead = leadPane(it) else { continue }
            var one = QueueLeadWork.Item()
            one.id = it.id
            one.title = it.title
            one.state = it.state
            one.asked = !it.leadAsked.isEmpty
            one.task = it.task
            one.worker = it.workerId
            let unit = unitIdOf(it, items)
            one.unit = unit.isEmpty ? it.id : unit
            one.inStack = isStackId(one.unit)
            one.unitTitle = one.inStack ? stackTitle(one.unit) : items.first { $0.id == one.unit }?.title ?? it.title
            if let at = out.firstIndex(where: { $0.pane == lead.pane }) {
                out[at].items.append(one)
            } else {
                out.append(QueueLeadWork(root: root, pane: lead.pane, label: lead.label, items: [one]))
            }
        }
        return out
    }

    // MARK: - Where a question goes

    /// What became of the message an item's unsent_note is about: "held"
    /// (never typed: it waits on the person) or "unconfirmed" (typed into the
    /// pane, and the agent wasn't seen to take it). Empty without a note.
    public static func unsentStage(_ note: String) -> String {
        if note.isEmpty { return "" }
        return note.hasPrefix("Waiting") ? "held" : "unconfirmed"
    }

    /// The question an unsent note is about is settled: the note goes.
    public static func clearUnsentQuestion(_ it: inout QueueItem) {
        if it.unsent == "question" { clearUnsent(&it) }
    }

    public static func clearUnsent(_ it: inout QueueItem) {
        it.unsent = ""
        it.unsentPane = ""
        it.unsentNote = ""
    }

    /// Where a blocked item's worker question goes. Only a question
    /// (blockedKind "question") goes to a lead; prompts, sandbox denials and
    /// usage limits are always yours.
    public static func routeQuestion(_ it: QueueItem, _ lead: QueueLeadPane) -> QueueLeadRoute {
        guard blockedKind(it) == "question" else { return QueueLeadRoute() }
        return routeToLead(it, lead)
    }

    /// Where what the item's lead may settle goes: to the lead, else to you with why.
    public static func routeToLead(_ it: QueueItem, _ lead: QueueLeadPane) -> QueueLeadRoute {
        if leadOf(it).isEmpty { return QueueLeadRoute() }
        if !lead.live {
            // Its conversation in one other pane: the lead moved there.
            if !it.leadConversation.isEmpty && lead.sameConversation.count == 1 {
                return QueueLeadRoute(toLead: true, movedTo: lead.sameConversation[0])
            }
            if !it.leadConversation.isEmpty && lead.sameConversation.count > 1 {
                return QueueLeadRoute(why: "Not asked the lead: its pane is closed, and \(lead.sameConversation.count) "
                    + "panes have its conversation")
            }
            return QueueLeadRoute(why: "Not asked the lead: its pane is closed")
        }
        if !lead.agent { return QueueLeadRoute(why: "Not asked the lead: no agent runs in its pane") }
        return QueueLeadRoute(toLead: true)
    }

    /// The item whose lead is the stack's: its first unfinished one, in the
    /// stack's order (Change lead leaves finished items' alone). nil once all are finished.
    public static func leadItem(of stack: QueueStack, items: [QueueItem]) -> QueueItem? {
        let mine = panelOrder(items).filter { $0.stack == stack.id }
        let listed = stack.items.compactMap { id in mine.first { $0.id == id } }
        return (listed + mine.filter { !stack.items.contains($0.id) }).first { $0.state != .done && $0.state != .dropped }
    }

    /// The note logged when the lead moves to another pane: "lead moved from
    /// pane <from> to pane <to>: <why>" ("same conversation" when the
    /// question followed it, "set by you" for queue_set_lead).
    public static func leadMovedText(_ from: String, _ to: String, why: String = "same conversation") -> String {
        "lead moved from pane \(from) to pane \(to): \(why)"
    }

    /// Why the lead's turn is over: it was asked a question or given a verdict more
    /// than `timeout` ("10m"; a bad value means 10m) ago. Empty while it may
    /// still answer.
    public static func leadTimeoutReason(_ it: QueueItem, now: Date, timeout: String) -> String {
        guard it.state == .blocked || leadHasVerdict(it), !it.leadAsked.isEmpty else { return "" }
        let parsed = durationSeconds(timeout)
        let limit = parsed ?? 600
        guard let asked = time(it.leadAsked), now.timeIntervalSince(asked) >= Double(limit) else { return "" }
        return "The lead didn't answer within \(parsed != nil ? trimmed(timeout) : "10m")"
    }

    // MARK: - A verdict that's the lead's to decide

    /// The lead has the item's send-back verdict, and it isn't yours yet.
    public static func leadHasVerdict(_ it: QueueItem) -> Bool {
        it.state == .review && QueueVerdict(name: it.verdict) == .send_back && !it.leadAsked.isEmpty
    }

    /// Whether a verdict may go to the item's lead before you: a send back past
    /// the automatic rounds, where the review mode lets an agent send back.
    public static func leadMayDecide(_ v: QueueVerdict, mode: QueueReviewMode, round: Int, maxRounds: Int) -> Bool {
        v == .send_back && (mode == .accept || mode == .send_back) && round > maxRounds
    }

    /// The lead's own send backs in this run, from its review history.
    public static func leadSendBacks(_ reviews: [JSONValue]) -> [String] {
        reviews.compactMap(\.objectValue).filter { $0["action"]?.stringValue == "lead_sent_back" }
            .map { $0["text"]?.stringValue ?? "" }
    }

    /// Why a verdict is yours once the lead has used its send backs, with its last note.
    public static func leadSendBacksUsed(_ sent: [String]) -> String {
        guard let last = sent.last else { return "" }
        return "The lead has sent it back \(sent.count == 1 ? "once" : "\(sent.count) times") already. Its last note: "
            + shortReason(last, max: leadNoteMax)
    }

    /// How much of the lead's text on a verdict its item keeps in lead_note.
    public static let leadNoteMax = 2000

    /// `note` (lead_note) with the lead's whole text from the item's reviews in
    /// place of the cut one it ends with.
    static func wholeLeadNote(_ note: String, _ reviews: [JSONValue]) -> String {
        guard let last = reviews.compactMap(\.objectValue).last(where: { $0["by"]?.stringValue == "lead" }) else { return note }
        let text = trimmed(last["text"]?.stringValue ?? ""), kept = shortReason(text, max: leadNoteMax)
        // The item keeps it on one line.
        for end in [kept, simplified(kept)] where kept != text && note.hasSuffix(end) { return note.dropLast(end.count) + text }
        return note
    }

    /// One thing the lead did with a verdict, as the drawer's Agent review row
    /// says it; empty for any other entry of the review history.
    public static func leadReviewText(_ review: [String: JSONValue]) -> String {
        let did: String
        switch review["action"]?.stringValue ?? "" {
        case "lead_sent_back": did = "sent it back"
        case "lead_accepted": did = "accepted it"
        case "lead_escalated": did = "left it to you"
        default: return ""
        }
        var out = "Lead, review \(review["round"]?.intValue ?? 0): \(did). \(review["text"]?.stringValue ?? "")"
        if let why = review["why"]?.stringValue, !why.isEmpty { out += "\nNot delivered: \(why)" }
        if let reply = review["reply"]?.stringValue, !reply.isEmpty { out += "\nFeedback it proposes: \(reply)" }
        return out
    }

    /// What the lead reads of a verdict: the item, the reviewer's whole
    /// verdict, the rounds before it (`earlier`: the review history, and the
    /// person's own send backs as `person_sent_back`), the worker's report,
    /// where to read the diff, and how to reply. `key` goes in each command.
    public static func leadVerdict(_ it: QueueItem, verdict: String, earlier: [JSONValue], report: String, reportPath: String,
                                   key: String, mayAccept: Bool) -> String {
        var out = "\(it.id)'s reviewer would send it back again (queue item \(it.id), \"\(it.title)\"; you're its lead). "
            + "This is review \(it.reviewRound), and Cortland sends no more back by itself, so it's yours to decide.\n\n"
            + "The reviewer's verdict: send it back.\n\n\(trimmed(verdict))\n"
        if !earlier.isEmpty { out += "\nThe rounds before it:\n" }
        for v in earlier {
            let r = v.objectValue ?? [:]
            let round = r["round"]?.intValue ?? 0
            let text = draftCut(r["text"]?.stringValue ?? "", 4000)
            switch r["action"]?.stringValue ?? "" {
            case "person_sent_back": out += "\nThe person sent it back: \(text)\n"
            case "lead_sent_back": out += "\nYou sent it back (review \(round)): \(text)\n"
            case "lead_escalated": out += "\nYou escalated it (review \(round)): \(text)\n"
            case "stopped": out += "\nReview \(round): the person stopped the reviewer and decided without it.\n"
            case let action:
                let done = action == "sent_back" ? "sent back to the worker" : action == "lead" ? "it came to the lead"
                    : "it went to the person"
                out += "\nReview \(round), \(verdictLabel(r["verdict"]?.stringValue ?? "")) (\(done)): \(text)\n"
            }
        }
        let said = trimmed(report)
        out += "\nThe worker's report:\n\n\(said.isEmpty ? "(none)" : draftCut(said, 12000))\n"
        if said.count > 12000 { out += "(whole in \(reportPath))\n" }
        out += "\nThe diff: branch \(it.branch), in the worktree \(it.worktree)"
        if !it.baseCommit.isEmpty { out += " (git -C \(it.worktree) diff \(it.baseCommit)..HEAD)" }
        out += ". Read it and change nothing there.\n\nReply once, from this pane:\n"
            + "cortland-ctl queue send-back \(it.id) --for \(key) \"<what the worker changes>\"\n"
            + "cortland-ctl queue accept \(it.id) --for \(key) \"<why it's done>\""
            + (mayAccept ? "\n" : "  (refused on this item: accepting it is the person's)\n")
            + "cortland-ctl queue escalate \(it.id) --for \(key) \"<why it's the person's>\" --reply \"<feedback you propose>\"\n\n"
            + "Escalate a change of scope, a product choice and anything you'd be guessing at."
        return out
    }

    // MARK: - What the lead reads

    /// What the lead reads: the item, the spec's title, the worker's whole
    /// question, what to answer and what to escalate, and how to reply.
    /// `key` (questionKey) goes in the commands it's given, so a late reply
    /// can't land on the next question.
    public static func leadQuestion(_ it: QueueItem, question: String, key: String = "") -> String {
        let forIt = key.isEmpty ? "" : " --for " + key
        return "\(it.id)'s worker asks (queue item \(it.id), \"\(it.title)\"; you added it, so you're its lead):\n\n"
            + "\(trimmed(question))\n\n"
            + "Answer what your plan and what you know of the work settle: cortland-ctl queue answer \(it.id)\(forIt) "
            + "\"<answer>\" (it goes to the worker, and the person sees it on the item). Escalate scope changes, "
            + "product choices and anything the plan doesn't settle: cortland-ctl queue escalate \(it.id)\(forIt) \"<why>\" "
            + "--reply \"<the reply you propose>\" (the question goes to the person with your whole note: each "
            + "decision it needs and what you recommend; put long evidence last, after a line \"Background:\". "
            + "--reply is optional: a short answer, written to the worker and covering every question it asked, for "
            + "the person to edit and send; leave it out when you recommend nothing). Don't answer from a guess. The queue never "
            + "merges: earlier phases of a stack are on the branch this one stacks on."
    }

    /// A short name for the question asked at `questionAt` (ISO with ms):
    /// what queue answer and escalate --for take. Its milliseconds since the
    /// epoch in base 36, as Linux gives it. Empty for a bad time.
    public static func questionKey(_ questionAt: String) -> String {
        guard let at = time(questionAt) else { return "" }
        let ms = Int64((at.timeIntervalSince1970 * 1000).rounded())
        return String(ms, radix: 36)
    }

    /// The lead's escalation of the question asked at `questionAt` (the task
    /// log's time, ISO with ms), from the item's answers: {text (its advice,
    /// whole), background? (what follows a line "Background:"), reply? (what
    /// it proposes you send), at}. Empty when that question has none: an
    /// earlier question's escalation never stands in.
    public static func leadAdvice(_ answers: [JSONValue], questionAt: String) -> [String: JSONValue] {
        guard let asked = time(questionAt) else { return [:] }
        for v in answers.reversed() {
            let a = v.objectValue ?? [:]
            guard a["kind"]?.stringValue == "escalate" else { continue }
            let at = a["at"]?.stringValue ?? ""
            // One logged before question_at was: the question open then is
            // this one if it was asked first (`at` has whole seconds).
            let of = a["question_at"]?.stringValue ?? ""
            let same: Bool
            if of.isEmpty {
                let atSecs = time(at).map { floor($0.timeIntervalSince1970) } ?? -1
                same = atSecs >= floor(asked.timeIntervalSince1970)
            } else {
                same = of == questionAt
            }
            if !same { return [:] }
            var text = trimmed(a["text"]?.stringValue ?? "")
            var background = ""
            // Only after some advice: a note that is all background shows whole.
            if let mark = try? NSRegularExpression(
                pattern: #"^[ \t]*(?:#+[ \t]*)?(?:\*\*)?Background:?(?:\*\*)?:?[ \t]*$"#,
                options: [.anchorsMatchLines, .caseInsensitive]),
               let m = mark.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(m.range, in: text), !trimmed(String(text[..<r.lowerBound])).isEmpty {
                background = trimmed(String(text[r.upperBound...]))
                text = trimmed(String(text[..<r.lowerBound]))
            }
            var out: [String: JSONValue] = ["text": .string(text), "at": .string(at)]
            if !background.isEmpty { out["background"] = .string(background) }
            let reply = trimmed(a["reply"]?.stringValue ?? "")
            if !reply.isEmpty { out["reply"] = .string(reply) }
            return out
        }
        return [:]
    }

    /// What the worker gets when you overrule the lead's answer.
    public static func overruleText(_ correction: String) -> String {
        "Correction from the person, overruling the lead: \(trimmed(correction))"
    }

    // MARK: - Ask an agent: a draft of your answer

    static func draftCut(_ text: String, _ max: Int) -> String {
        let t = trimmed(text)
        return t.count > max ? String(t.prefix(max)) + "\n[… cut]" : t
    }

    /// The answers so far, one entry each: who, what, and what it answered.
    static func answersText(_ answers: [JSONValue]) -> String {
        var out = ""
        for v in answers {
            let a = v.objectValue ?? [:]
            let kind = a["kind"]?.stringValue ?? ""
            let by = a["by"]?.stringValue ?? ""
            let text = simplified(a["text"]?.stringValue ?? "")
            if text.isEmpty || kind == "lead_moved" { continue }
            let who: String
            if kind == "answer" && by == "you" {
                let drafted = a["drafted_by"]?.stringValue ?? ""
                who = drafted.isEmpty ? "The person answered" : "The person answered (drafted by \(drafted))"
            } else if kind == "answer" {
                who = "The lead answered"
            } else if kind == "escalate" {
                who = "The lead handed it to the person"
            } else if kind == "overrule" {
                who = "The person overruled the lead"
            } else {
                who = "Cortland"
            }
            out += "- \(who): \(draftCut(text, 2000))\n"
            let reply = simplified(a["reply"]?.stringValue ?? "")
            if !reply.isEmpty { out += "  (the lead's proposed reply, not sent: \(draftCut(reply, 2000)))\n" }
            let q = simplified(a["question"]?.stringValue ?? "")
            if !q.isEmpty { out += "  (asked: \(shortReason(q, max: 300)))\n" }
        }
        return out
    }

    /// How to reply, the same for the lead and a new pane (the last lines of each).
    public static func draftHowToReply(_ id: String) -> String {
        "Read the code if you need to. Change nothing: no edits, commits, checkouts, merges or pushes, and "
            + "leave no new files. Don't message the worker, and don't cortland-ctl ask or report.\n"
            + "Then reply exactly once, with one of:\n"
            + "  cortland-ctl queue draft \(id) \"<the answer>\" --why \"<one or two lines: what settles it>\"\n"
            + "  cortland-ctl queue draft \(id) --yours \"<why only the person can decide, and the trade-off>\"\n"
            + "Your draft goes into the person's answer box, not to the worker: they read it, edit it and send "
            + "it. Draft an answer when the spec, the earlier phases, the answers so far or the code settle it. "
            + "Say it's theirs (--yours) for a change of scope, a product choice, or anything you'd be guessing "
            + "at, and name the trade-off so they can decide quickly."
    }

    /// The brief for a new agent pane: the stack's intro, the item's spec,
    /// the earlier phases' specs and reports, the answers so far, the
    /// question, and how to reply.
    public static func draftBrief(_ it: QueueItem, _ c: QueueDraftContext) -> String {
        let title = it.title.isEmpty ? it.id : it.title
        var out = "Draft the answer to a question from the worker on queue item \(it.id) (\"\(title)\"), for the person to "
            + "send. The question is theirs to answer"
        out += trimmed(c.why).isEmpty ? "." : " (\(trimmed(c.why)))."
        out += " They asked you from the queue panel (Ask an agent). You are neither the item's worker nor its lead; "
            + "this worktree is the item's branch, as its worker has it now.\n"
        if !trimmed(c.stackTitle).isEmpty || !trimmed(c.stackIntro).isEmpty {
            out += "\n## The stack: \(trimmed(c.stackTitle))\n\n"
            out += trimmed(c.stackIntro).isEmpty ? "(no intro)\n" : draftCut(c.stackIntro, 8000) + "\n"
        }
        if !c.earlier.isEmpty {
            out += "\n## The earlier phases\n"
            for p in c.earlier {
                out += "\n### \(p.id): \(p.title.isEmpty ? p.id : p.title)\n\nSpec:\n\(draftCut(p.spec, 6000))\n"
                out += trimmed(p.report).isEmpty ? "\nReport: none\n" : "\nReport:\n\(draftCut(p.report, 4000))\n"
            }
        }
        out += "\n## This item: \(title)\n\n\(draftCut(it.body, 12000))\n"
        let answers = answersText(c.answers)
        out += "\n## Answers so far\n\n\(answers.isEmpty ? "None.\n" : answers)"
        out += "\n## The worker's question\n\n\(draftCut(c.question, 12000))\n"
        out += "\nWhere the worker proposes an answer of its own in the question, weigh it: it's often right, and "
            + "saying so is a draft.\n"
        out += "\n## What to do\n\n" + draftHowToReply(it.id) + " Your pane closes once your draft is in.\n"
        return out
    }

    /// What the lead reads when asked to draft (it knows the plan): the item,
    /// the answers so far, the question, and how to reply.
    public static func draftAskLead(_ it: QueueItem, _ c: QueueDraftContext) -> String {
        var out = "The person asks you, the stack's lead, to draft their answer to the worker's question on "
            + "queue item \(it.id) (\"\(it.title.isEmpty ? it.id : it.title)\"). It's theirs now"
        out += trimmed(c.why).isEmpty ? "." : " (\(trimmed(c.why)))."
        out += " This isn't queue answer: your draft goes to them, not to the worker.\n"
        let answers = answersText(c.answers)
        if !answers.isEmpty { out += "\nAnswers so far:\n\(answers)" }
        out += "\nThe worker's question:\n\n\(draftCut(c.question, 12000))\n\n"
        out += draftHowToReply(it.id)
        return out
    }

    /// The prompt a new drafting pane starts with: read `briefPath`, then reply.
    public static func draftPrompt(_ id: String, briefPath: String) -> String {
        "Read \(briefPath) whole: it's your brief. You draft the answer to the question queue item \(id)'s worker asked, "
            + "for the person to send. Change nothing (no edits, commits, checkouts), and reply exactly once, with "
            + "cortland-ctl queue draft \(id) \"<the answer>\" --why \"<one or two lines>\", or cortland-ctl queue "
            + "draft \(id) --yours \"<why only the person can decide, and the trade-off>\"."
    }

    // MARK: - The draft request's file

    /// reports/<id>.draft.json: the person's Ask an agent request and, once
    /// in, its draft.
    public static func draftPath(_ dir: String, _ id: String) -> String {
        (reportPath(dir, id) as NSString).deletingPathExtension + ".draft.json"
    }

    /// reports/<id>.draft/: the brief of a pane Cortland opened to draft.
    public static func draftDir(_ dir: String, _ id: String) -> String {
        (reportPath(dir, id) as NSString).deletingPathExtension + ".draft"
    }

    /// A draft request whose draft is in (an answer, or "it's yours").
    public static func draftIsIn(_ d: [String: JSONValue]) -> Bool {
        d["text"] != nil || d["yours"] != nil
    }

    public static func readDraft(_ dir: String, _ id: String) -> [String: JSONValue] {
        guard let data = FileManager.default.contents(atPath: draftPath(dir, id)),
              let v = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [:] }
        return v.objectValue ?? [:]
    }

    @discardableResult
    public static func writeDraft(_ dir: String, _ id: String, _ d: [String: JSONValue]) -> Bool {
        let path = draftPath(dir, id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(JSONValue.object(d)) else { return false }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        return (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }

    /// reports/<id>.answers.json: what was answered and done for the item, oldest first.
    public static func answersPath(_ dir: String, _ id: String) -> String {
        (reportPath(dir, id) as NSString).deletingPathExtension + ".answers.json"
    }

    public static func readAnswers(_ dir: String, _ id: String) -> [JSONValue] {
        guard let data = FileManager.default.contents(atPath: answersPath(dir, id)),
              let v = try? JSONDecoder().decode([JSONValue].self, from: data) else { return [] }
        return v
    }
}

extension AgentMail {
    /// The pane as Cortland sees it just before typing mail into it.
    public struct Gate: Sendable {
        /// An agent runs there.
        public var agent = false
        /// Its input box may hold text nobody sent: the person's own, or
        /// earlier mail nobody confirmed.
        public var draft = false
        /// Milliseconds since the person last pressed a key there; -1 never.
        public var msSinceInput = -1

        public init(agent: Bool = false, draft: Bool = false, msSinceInput: Int = -1) {
            self.agent = agent
            self.draft = draft
            self.msSinceInput = msSinceInput
        }
    }

    /// Why mail waits now (empty: it may be typed), and whether it waits on
    /// the person (`human`) rather than on the agent.
    public struct Hold: Equatable, Sendable {
        public var why = ""
        public var human = false

        public init(why: String = "", human: Bool = false) {
            self.why = why
            self.human = human
        }
    }

    /// Mail is never typed over the person's unsent text, while they type,
    /// or into anything but an agent.
    public static func hold(_ g: Gate) -> Hold {
        if !g.agent { return Hold(why: "no agent runs there") }
        if g.draft { return Hold(why: "its input box may hold text nobody sent", human: true) }
        if g.msSinceInput >= 0 && g.msSinceInput < 1500 { return Hold(why: "someone is typing there", human: true) }
        return Hold()
    }
}
