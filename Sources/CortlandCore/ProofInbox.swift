import CortlandDaemonProtocol
import CortlandProof
import Foundation

/// How loudly the inbox shows a finished agent's work (cortland-linux
/// Automation::addProof): nothing, one line ("Fixed RSS dates · checks
/// passed"), or a proof card.
public enum ProofInbox {
    public struct Row: Equatable, Sendable {
        public var level: Proof.Level
        /// The inbox line.
        public var line: String
        /// What made it a card, for the row's tooltip.
        public var why: String
        /// What was sent, with the person's checklist (`asked`) from the task.
        public var proof: Proof.Submission
        /// The checkout, for Try it and Merge it.
        public var root: String
        /// For a card: "Proof ready" or "Proof ready: no proof sent".
        public var title = ""
        public var text = ""
        public var proofSent: Bool { !proof.summary.isEmpty }
    }

    /// A task's worker once it has reported (`worker` and `task`), or a pane
    /// on no task (`paneProof`, once its turn is `done`). `turnFiles` are the
    /// pane's turn's changed files (a worker's are its own `changed`).
    public static func row(task: TaskBoard.Task?, worker: TaskBoard.Worker?, paneProof: JSONObject?, paneDone: Bool,
                           turnFiles: [String], root: String, risky: Bool, checksText: String,
                           config: Proof.Config) -> Row? {
        var sent = Proof.Submission()
        var report = ""
        var sig = Proof.Signals()
        var asked: [String] = []
        var askedFrom = ""
        // The queue's workers and reviewers: no proof line or card. The queue
        // panel is where their work is checked, reviewed, accepted or sent back.
        if let task, TaskBoard.isQueueTask(task) { return nil }
        if let worker, let task {
            // A worker's part is finished once it has reported.
            guard !TaskBoard.atWork(worker), let changed = worker.changed else { return nil }
            sent = Proof.stored(worker.proof)
            sig.changed = changed
            sig.requestAsks = Proof.asksForProof(task.request) || Proof.asksForProof(worker.part)
            // What the person asked for, kept apart from what the agent lists.
            (asked, askedFrom) = Proof.askedFor(request: task.request, part: worker.part,
                                                soleWorker: task.workers.count == 1)
            let label = worker.label
            report = task.log.last(where: { $0.from == label && $0.kind == "report" })?.text ?? ""
        } else {
            // Any other pane: only what it sent, once its turn is over.
            guard let paneProof, !paneProof.isEmpty, paneDone else { return nil }
            sent = Proof.stored(paneProof)
            sig.changed = turnFiles
        }
        sig.hasProof = !sent.summary.isEmpty
        sig.agentWantsCard = sent.wantCard
        sent.asked = asked
        sent.askedFrom = askedFrom
        sig.risky = risky
        sig.config = config
        let d = Proof.decide(sig)
        if d.level == .nothing { return nil }
        var row = Row(level: d.level, line: Proof.line(sent, report: report, checks: checksText),
                      why: d.why.joined(separator: "; "), proof: sent, root: root)
        if d.level == .card {
            // Skipping proof doesn't lower the level: the card says none came,
            // over what the report and checks say.
            row.title = Proof.cardTitle(proofSent: sig.hasProof)
            row.text = sig.hasProof ? Proof.cardText(sent) : row.line
        }
        return row
    }

    /// Whether a pane on no task should be asked for proof now: its turn is
    /// over, it changed files that call for a card, and it sent none. Asked
    /// once per turn (the caller remembers the turn).
    public static func asksPane(turnFiles: [String], config: Proof.Config, hasProof: Bool) -> Bool {
        !hasProof && !Proof.cardsOff(turnFiles, config) && !Proof.cardFiles(turnFiles, config).isEmpty
    }
}
