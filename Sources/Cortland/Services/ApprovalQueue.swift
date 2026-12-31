import Foundation

/// One agent edit awaiting review: the hook's proposed old/new content for
/// `path`, the pane the edit hook ran in, and when it arrived.
struct PendingApproval {
    let id: UUID
    let paneID: UUID?
    let path: String
    let old: String
    let new: String
    let requestedAt: Date
    /// Whether `path` matched an `always_ask` rule. Those cards can only be
    /// answered once — `always_ask` outranks every "remember" grant in policy —
    /// so the card hides "Approve and remember…" rather than offer a silent no-op.
    let isAlwaysAsk: Bool
    /// Why policy asked. Nil from a cortlandd that doesn't say.
    var reason: ApprovalPolicy.AskReason? = nil
    /// Monotonic numeric id when this entry is parked in `cortlandd` (Step 2a).
    var daemonID: Int? = nil
    /// Local numeric id for in-process `approval_list`/`approval_resolve`.
    var localID: Int = 0
    /// True when the edit bodies exceeded the daemon control-channel frame limit
    /// and were omitted; the card explains this rather than rendering a misleading diff.
    var isTruncated: Bool = false
}

/// The live queue of hook edits awaiting review — the model behind the agents
/// panel's approvals section (F3). `DiffApprovalCoordinator` enqueues entries
/// and owns the policy around them; the UI resolves them through `resolve`.
/// Every mutation posts `.pendingApprovalsChanged`, so the sidebar list, the
/// activity-bar badge, and the dock-attention logic all track one source of
/// truth instead of each shadowing the queue.
///
/// MainActor-isolated (the module default): entries arrive from the IPC
/// delegate on the main thread and are resolved from UI actions.
final class ApprovalQueue {
    static let shared = ApprovalQueue()

    private(set) var pending: [PendingApproval] = []
    private var nextLocalID = 1

    /// When set, `cortlandd` owns parked approvals; resolving a daemon-backed
    /// entry forwards the decision via `WindowUpdate(kind: "approval_resolve")`.
    var daemonResolver: ((_ daemonID: Int, _ outcome: ApprovalOutcome) -> Void)? {
        didSet {
            if (oldValue == nil) != (daemonResolver == nil), pending.contains(where: { $0.daemonID != nil }) { notifyChanged() }
        }
    }

    /// False while the cortlandd that asked can't be reached.
    func canResolve(_ entry: PendingApproval) -> Bool { entry.daemonID == nil || daemonResolver != nil }

    /// Held hook responses, keyed by entry id. Kept out of `PendingApproval`
    /// so the UI can copy entries around freely without owning a closure that
    /// must fire exactly once.
    private var completions: [UUID: (ApprovalOutcome) -> Void] = [:]

    /// Replaces the daemon-backed entries with the latest list from `cortlandd`
    /// (preserving any local entries and keeping the existing `UUID` for each
    /// `daemonID` so open approval cards are not rebuilt on every push).
    func syncFromDaemon(_ entries: [PendingApproval]) {
        let localOnly = pending.filter { $0.daemonID == nil }
        var existingIDByDaemonID: [Int: UUID] = [:]
        for item in pending {
            if let did = item.daemonID {
                existingIDByDaemonID[did] = item.id
            }
        }
        let stabilized = entries.map { entry -> PendingApproval in
            guard let did = entry.daemonID, let existingID = existingIDByDaemonID[did] else {
                return entry
            }
            return PendingApproval(
                id: existingID,
                paneID: entry.paneID,
                path: entry.path,
                old: entry.old,
                new: entry.new,
                requestedAt: entry.requestedAt,
                isAlwaysAsk: entry.isAlwaysAsk,
                reason: entry.reason,
                daemonID: did,
                localID: entry.localID,
                isTruncated: entry.isTruncated
            )
        }
        pending = localOnly + stabilized
        notifyChanged()
    }

    /// Clears all daemon-mirrored entries (e.g. when detaching from `cortlandd`).
    func clearDaemonEntries() {
        let before = pending.count
        pending.removeAll { $0.daemonID != nil }
        if pending.count != before {
            notifyChanged()
        }
    }

    /// Adds an entry to the back of the queue and returns its id. `completion`
    /// runs exactly once, when the entry is resolved by the user or by a drain —
    /// but not when it is `withdraw`n, which drops the held completion unfired.
    @discardableResult
    func enqueue(
        paneID: UUID?,
        path: String,
        old: String,
        new: String,
        isAlwaysAsk: Bool = false,
        reason: ApprovalPolicy.AskReason? = nil,
        completion: @escaping (ApprovalOutcome) -> Void
    ) -> UUID {
        let localID = nextLocalID
        nextLocalID += 1
        let entry = PendingApproval(
            id: UUID(),
            paneID: paneID,
            path: path,
            old: old,
            new: new,
            requestedAt: Date(),
            isAlwaysAsk: isAlwaysAsk,
            reason: reason,
            daemonID: nil,
            localID: localID
        )
        pending.append(entry)
        completions[entry.id] = completion
        notifyChanged()
        return entry.id
    }

    /// Resolves one entry and releases its held hook response. An unknown id
    /// is a no-op — a click racing a window-close drain must not double-fire.
    func resolve(id: UUID, outcome: ApprovalOutcome) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        if let daemonID = pending[index].daemonID {
            daemonResolver?(daemonID, outcome)
            return
        }
        guard let completion = completions.removeValue(forKey: id) else { return }
        pending.remove(at: index)
        completion(outcome)
        notifyChanged()
    }

    /// Accepts or rejects the edit that has waited longest, as its card's
    /// Approve (remembering nothing) or Reject would. False when none waits.
    @discardableResult
    func resolveOldest(accepted: Bool) -> Bool {
        guard let oldest = pending.min(by: { $0.requestedAt < $1.requestedAt }) else { return false }
        resolve(id: oldest.id, outcome: accepted ? ApprovalOutcome(accepted: true, remember: .none) : .rejected)
        return true
    }

    /// Resolves a local entry by its numeric `localID` (in-process `approval_resolve`).
    @discardableResult
    func resolve(localID: Int, outcome: ApprovalOutcome) -> Bool {
        guard let entry = pending.first(where: { $0.daemonID == nil && $0.localID == localID }) else { return false }
        resolve(id: entry.id, outcome: outcome)
        return true
    }

    /// Removes an entry whose hook client has vanished (the process died while
    /// its edit waited at the desk), dropping the held completion UNFIRED —
    /// there's no live socket left to answer, so replying would only write to a
    /// dead fd. Returns the removed entry so the caller can emit the withdrawn
    /// event, or nil if it was already resolved (a human answered in the same
    /// instant the client dropped).
    @discardableResult
    func withdraw(id: UUID) -> PendingApproval? {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = pending.remove(at: index)
        completions.removeValue(forKey: id)
        notifyChanged()
        return entry
    }

    /// Resolves every queued local entry through `decide` — the window-close drain.
    /// Daemon-backed entries (`daemonID != nil`) are NEVER drained on window close;
    /// they stay parked in `cortlandd`.
    func drainAll(_ decide: (PendingApproval) -> ApprovalOutcome) {
        let localEntries = pending.filter { $0.daemonID == nil }
        guard !localEntries.isEmpty else { return }
        let held = completions
        pending.removeAll { $0.daemonID == nil }
        completions.removeAll()
        for entry in localEntries {
            held[entry.id]?(decide(entry))
        }
        notifyChanged()
    }

    /// Pending entries for one pane — the per-pane badge count.
    func count(forPane paneID: UUID?) -> Int {
        pending.filter { $0.paneID == paneID }.count
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: .pendingApprovalsChanged, object: self)
    }
}
