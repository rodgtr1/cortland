import Cocoa
import CortlandCore
import CortlandDaemonProtocol
import CortlandIPCCore
import CortlandProof

/// The window's side of proof (mac-parity 6b; cortland-linux Automation's
/// addProof and ProofCard): how loudly each finished agent's work shows in
/// the Agents panel (ProofInbox), the proof cards, and the cards kept after
/// their pane closed (until dismissed).
@MainActor
final class ProofCenter {
    static let shared = ProofCenter()

    struct Environment {
        /// The tasks the window knows (cortlandd's, mirrored).
        var tasks: () -> [TaskBoard.Task] = { [] }
        /// What panes on no task sent.
        var paneProofs: () -> [UUID: JSONObject] = { [:] }
        /// Pastes text to the agent in a pane here; false when it isn't here.
        var sendToAgent: (UUID, String) -> Bool = { _, _ in false }
        /// One control-socket request, as the person; the reply on the main actor.
        var request: ([String: Any], @escaping @MainActor @Sendable ([String: Any]?) -> Void) -> Void = { request, reply in
            // Across threads as JSON bytes, which are Sendable.
            let data = try? JSONSerialization.data(withJSONObject: request)
            DispatchQueue.global(qos: .userInitiated).async {
                var answer: Data?
                if let data, let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let a = CortlandIPCClient().send(r) {
                    answer = try? JSONSerialization.data(withJSONObject: a)
                }
                DispatchQueue.main.async {
                    reply(answer.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
                }
            }
        }
        var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    }

    var environment = Environment()

    /// A card whose pane has closed: what it showed, until dismissed.
    struct Kept: Equatable {
        let paneID: UUID
        let agent: String
        var row: ProofInbox.Row
        let worker: String
        /// The task it was a worker on; nil for a plain pane.
        var task: KeptTask? = nil
        /// The tab the pane was in; "" for a worker with no pane.
        var tab = ""
        var closedAt = Date()
    }

    /// A kept card's task as it was when the pane closed: cortlandd drops a
    /// finished task.
    struct KeptTask: Equatable {
        let id: String
        let title: String
        let leadPane: UUID
        /// The worker's role, else its id.
        let role: String

        /// "impl · Mac agent inbox".
        var label: String { "\(role) · \(title.isEmpty ? id : title)" }
    }

    private(set) var kept: [Kept] = []
    /// What each pane's row showed at the last reload.
    private var rows: [UUID: (agent: String, row: ProofInbox.Row, worker: String, task: KeptTask?, tab: String)] = [:]
    private(set) var cards: [UUID: ProofCardPanel] = [:]
    /// "Send it back" notes typed on a card that closed before they were
    /// sent, by pane.
    private(set) var drafts: [UUID: String] = [:]
    /// Marks on a card's parts, kept as `drafts` are.
    private(set) var markDrafts: [UUID: ProofCard.Marks] = [:]
    /// The files each pane's proof is about, for the card's setup hint.
    private var changed: [UUID: [String]] = [:]
    /// `[proof]` settings by checkout, read again when the file changes.
    private var configs: [String: (stamp: Date?, config: Proof.Config)] = [:]

    func config(_ root: String) -> Proof.Config {
        guard !root.isEmpty, RemoteWindow.current == nil else { return Proof.Config() }
        let file = (root as NSString).appendingPathComponent(".cortland/verify.toml")
        let stamp = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
        if let cached = configs[root], cached.stamp == stamp { return cached.config }
        let c = Verify.proofConfig(root)
        configs[root] = (stamp, c)
        return c
    }

    // MARK: - The rows

    /// What one pane's inbox row shows of its proof.
    func row(paneID: UUID, paneDone: Bool, turnFiles: [String], root: String, risky: Bool,
             checksText: String) -> ProofInbox.Row? {
        let tasks = environment.tasks()
        var task: TaskBoard.Task?
        var worker: TaskBoard.Worker?
        for t in tasks {
            if let i = t.workerIndex(pane: paneID) {
                task = t
                worker = t.workers[i]
                break
            }
        }
        let paneProof = worker == nil ? environment.paneProofs()[paneID] : nil
        if worker == nil && paneProof == nil { return nil }
        if let worker, worker.changed == nil || TaskBoard.atWork(worker) { return nil }
        let row = ProofInbox.row(task: task, worker: worker, paneProof: paneProof, paneDone: paneDone,
                                 turnFiles: turnFiles, root: root, risky: risky, checksText: checksText,
                                 config: config(root))
        // A new turn's files aren't what the last proof was about.
        if row != nil { changed[paneID] = worker?.changed ?? turnFiles }
        return row
    }

    /// The Agents panel reloaded: `now` is each pane's row (nil: none), and
    /// `live` the panes still here, and `tabs` their tabs' titles. A card-level row whose pane went is kept;
    /// an open card is refreshed, or closes when its proof went (a new turn
    /// began, it was sent back).
    func reloaded(_ now: [UUID: (agent: String, row: ProofInbox.Row?, worker: String)], live: Set<UUID>,
                  tabs: [UUID: String] = [:]) {
        for (pane, was) in rows where !live.contains(pane) && was.row.level == .card {
            if !kept.contains(where: { $0.paneID == pane }) {
                kept.append(Kept(paneID: pane, agent: was.agent, row: was.row, worker: was.worker, task: was.task, tab: was.tab))
            }
        }
        rows = [:]
        let tasks = environment.tasks()
        for (pane, entry) in now {
            guard let row = entry.row else { continue }
            var task: KeptTask?
            if let t = tasks.first(where: { $0.workerIndex(pane: pane) != nil }), let i = t.workerIndex(pane: pane) {
                let worker = t.workers[i]
                task = KeptTask(id: t.id, title: t.title, leadPane: t.leadPane, role: worker.role.isEmpty ? worker.id : worker.role)
            }
            rows[pane] = (entry.agent, row, entry.worker, task, tabs[pane] ?? "")
        }
        for (pane, card) in cards {
            if let entry = rows[pane] {
                card.load(agent: entry.agent, row: entry.row, worker: entry.worker, stale: false)
            } else if let k = kept.first(where: { $0.paneID == pane }) {
                card.load(agent: k.agent, row: k.row, worker: k.worker, stale: true)
            } else {
                card.close()
            }
        }
        changed = changed.filter { live.contains($0.key) || isKept($0.key) || cards[$0.key] != nil }
    }

    func dismissKept(_ paneID: UUID) {
        kept.removeAll { $0.paneID == paneID }
        cards[paneID]?.close()
        drafts[paneID] = nil
        markDrafts[paneID] = nil
        NotificationCenter.default.post(name: .paneProofsChanged, object: nil)
    }

    // MARK: - Cards

    func showCard(paneID: UUID, over window: NSWindow?) {
        let card: ProofCardPanel
        if let open = cards[paneID] {
            card = open
        } else {
            card = ProofCardPanel(paneID: paneID, center: self)
            card.onClose = { [weak self] in self?.cards[paneID] = nil }
            cards[paneID] = card
        }
        if let entry = rows[paneID] {
            card.load(agent: entry.agent, row: entry.row, worker: entry.worker, stale: false)
        } else if let k = kept.first(where: { $0.paneID == paneID }) {
            card.load(agent: k.agent, row: k.row, worker: k.worker, stale: true)
        } else {
            return card.close()
        }
        card.show(over: window)
    }

    /// The person went to a tab or pane: the cards would cover it.
    func closeAllCards() {
        for card in Array(cards.values) { card.close() }
    }

    func isCardWindow(_ window: NSWindow?) -> Bool {
        window != nil && cards.values.contains { $0.panel === window }
    }

    /// A card's proof was run again: its new results, also for when the card
    /// is opened next.
    func ranAgain(_ paneID: UUID, _ proof: Proof.Submission) {
        rows[paneID]?.row.proof = proof
        if let i = kept.firstIndex(where: { $0.paneID == paneID }) { kept[i].row.proof = proof }
        cards[paneID]?.show(proof)
    }

    func changedFiles(_ paneID: UUID) -> [String] { changed[paneID] ?? [] }

    func keepDraft(_ paneID: UUID, _ note: String, _ marks: ProofCard.Marks) {
        drafts[paneID] = note.isEmpty ? nil : note
        markDrafts[paneID] = marks.parts.isEmpty ? nil : marks
    }

    /// `note` and `marks` reached the agent: forgotten, unless edited since.
    func noteSent(_ paneID: UUID, _ note: String, _ marks: ProofCard.Marks) {
        markDrafts[paneID]?.forget(marks)
        if markDrafts[paneID]?.parts.isEmpty == true { markDrafts[paneID] = nil }
        if drafts[paneID]?.trimmingCharacters(in: .whitespacesAndNewlines) == note { drafts[paneID] = nil }
        cards[paneID]?.noteSent(note, marks)
    }

    var isKept: (UUID) -> Bool { { [weak self] pane in self?.kept.contains(where: { $0.paneID == pane }) ?? false } }
}
